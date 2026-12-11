//! poller.zig — the background worker. Owns the std.Io handle and does ALL io: probe the server, scan the
//! run dirs, tail the selected swarm, drain UI commands (control writes + deploy), and raise notifications
//! on state transitions. Publishes everything into the mutex-guarded Store. Runs ~1Hz; the UI thread reads
//! the Store at 60fps and never blocks. This is the only thread that may call io — the UI only calls raylib.

const std = @import("std");
const builtin = @import("builtin");
const nap = @import("nap.zig");
const Io = std.Io;
const store_mod = @import("store.zig");
const scan = @import("scan.zig");
const netcli = @import("netcli.zig");
const garrett_account = @import("garrett.zig"); // Account.parse
const tots = @import("tots.zig");
const harness = @import("harness.zig");
const meshsync = @import("meshsync.zig"); // the shared settings: what travels and the take/give decision
const log = @import("log.zig");

const Store = store_mod.Store;

const win_shell = if (builtin.os.tag == .windows) struct {
    extern "shell32" fn ShellExecuteW(hwnd: ?*anyopaque, op: [*:0]const u16, file: [*:0]const u16, params: ?[*:0]const u16, dir: ?[*:0]const u16, show: c_int) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetSystemDirectoryW(buf: [*]u16, len: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
} else struct {};

/// Run a PowerShell command as administrator on Windows: the system's own PowerShell (by its full path in
/// the system directory, never a search), started through the shell's "runas" verb so Windows shows its
/// administrator prompt, in a visible window that stays open on the result. Null when it was started; else
/// why not. The command line is wiped here once the shell has it.
fn runElevated(command: []const u8) ?[]const u8 {
    if (builtin.os.tag != .windows) return "This is only done on Windows.";
    var ab: [2048]u8 = undefined;
    defer std.crypto.secureZero(u8, &ab);
    const args = garrett_account.sentinelElevatedArgs(&ab, command) orelse return "The install command could not be passed to PowerShell. Nothing was run.";
    var wargs: [2049]u16 = undefined;
    defer std.crypto.secureZero(u16, &wargs);
    for (args, 0..) |ch, i| wargs[i] = ch; // ASCII, checked by sentinelElevatedArgs
    wargs[args.len] = 0;
    var exe: [400]u16 = undefined;
    const n = win_shell.GetSystemDirectoryW(&exe, 260);
    if (n == 0 or n >= 260) return "Windows PowerShell could not be found. Nothing was run.";
    const tail = "\\WindowsPowerShell\\v1.0\\powershell.exe";
    for (tail, 0..) |ch, i| exe[n + i] = ch;
    exe[n + tail.len] = 0;
    const runas = [_:0]u16{ 'r', 'u', 'n', 'a', 's' };
    const SW_SHOWNORMAL = 1;
    const rc = @intFromPtr(win_shell.ShellExecuteW(null, &runas, @ptrCast(&exe), @ptrCast(&wargs), null, SW_SHOWNORMAL));
    if (rc > 32) return null;
    // 1223: the owner answered No at the administrator prompt.
    if (win_shell.GetLastError() == 1223 or rc == 5) return "The administrator prompt was not accepted. Nothing was installed.";
    return "The administrator PowerShell window could not be opened. Nothing was installed.";
}

pub const Poller = struct {
    io: Io,
    gpa: std.mem.Allocator,
    store: *Store,
    stop: std.atomic.Value(bool) = .init(false),
    log_buf: std.ArrayListUnmanaged(u8) = .empty,

    // transition memory for notifications (poller-local, no lock needed)
    prev_online: bool = false,
    prev_online_set: bool = false,
    miss_streak: u8 = 0, // consecutive failed fleet polls — debounces the online/offline flap
    // events.jsonl re-read cache: skip the (up to 8MB) read+2-pass-parse when the file hasn't grown since the
    // last tick. During a cast the file grows, but only in bursts — between bursts (most ticks) this is a no-op,
    // which is what stops the desktop from pegging a core re-parsing a multi-MB log every second.
    ev_cache_size: u64 = 0,
    ev_cache_sel: [96]u8 = undefined, // = Store.selected capacity
    ev_cache_sel_len: usize = 0,
    ev_cache_n: usize = 0,
    ev_cache_metrics: scan.Metrics = .{},
    prev_live_ids: [scan.MAX_SWARMS][96]u8 = undefined, // = scan.SwarmSummary.id capacity: a clamped copy never matches its own id
    prev_live_lens: [scan.MAX_SWARMS]u8 = [_]u8{0} ** scan.MAX_SWARMS,
    prev_live_n: usize = 0,
    prev_stopped_marked: [scan.MAX_SWARMS]bool = [_]bool{false} ** scan.MAX_SWARMS,
    prev_sel_pct: [scan.MAX_SWARMS]i32 = [_]i32{-1} ** scan.MAX_SWARMS,

    // scratch (poller-owned)
    swarm_scratch: [scan.MAX_SWARMS]scan.SwarmSummary = undefined,
    ev_scratch: [scan.MAX_LOG]scan.Ev = undefined,
    file_scratch: [scan.MAX_FILES]scan.FileRow = undefined,
    fc_scratch: [1 << 14]u8 = undefined, // selected-file content read buffer
    cfg_scratch: scan.SwarmConfig = .{}, // selected swarm's manifest+blueprint (Details tab)

    // server-poll throttle: the roster/tail are read from the FILESYSTEM every ~1s (free), but the
    // server-hitting checks (serverOnline + GET /fleet) only need to run every few seconds — a fresh
    // connection every second is needless load on a small local server. Carry the last counters between.
    last_fleet_s: i64 = 0,
    // scheduled-task list throttle, same shape as last_fleet_s. Reset to 0 after any sched mutation so
    // the list reflects it on the very next tick instead of up to SCHED_EVERY_S later.
    last_sched_s: i64 = 0,
    sched_scratch: [store_mod.MAX_SCHED]store_mod.SchedRow = undefined,
    last_llm_s: i64 = 0, // LLM-usage metrics poll throttle (Dashboard aggregates move slowly)
    last_lin_s: i64 = 0, // swarm-lineage proposal poll throttle (0 = next tick; a keep/drop resets it)
    lin_scratch: [store_mod.MAX_LIN_PROPS]store_mod.LinPropRow = undefined,
    lineage_scratch: [store_mod.MAX_LINEAGES]store_mod.LineageRow = undefined,
    // idle-churn gates: the roster walk + the selected swarm's Details/Files sub-scans ran EVERY second
    // forever; these cache the last result so an idle desk touches the filesystem every 5-10s instead.
    last_roster_s: i64 = 0, // last full data-dir roster walk (0 = force next tick; deploy/delete reset it)
    roster_cache_n: usize = 0, // rows currently valid in swarm_scratch
    roster_any_live: bool = false, // last walk saw a live swarm → keep walking per-tick
    last_subscan_s: i64 = 0, // last Details/Files sub-scan of the selected swarm
    file_cache_n: usize = 0, // published counts for skipped sub-scan ticks (scratch buffers keep the data)
    fc_cache_len: usize = 0,
    fc_cache_trunc: bool = false,
    last_key_s: i64 = 0, // .desktop_key re-read gate once a token is held
    narr_until_s: i64 = 0, // estimated end of the current utterance — the next waits (no overlapping voices)
    last_cf_s: i64 = 0, // Cloudflare OAuth status poll throttle (reset to 0 to poll on the next tick)
    last_cfm_s: i64 = 0, // Cloudflare live-models fetch throttle (only while connected; 0 = fetch next tick)
    last_r2_s: i64 = 0, // R2 backup snapshot throttle (only while connected; the card's "backed up 2m ago")
    last_tun_s: i64 = 0, // Cloudflare Tunnel snapshot throttle (3s while a flip is in flight, else 15s)
    last_switches_s: i64 = 0, // the account's setup switches were last read (every 5 min, or on Refresh)
    last_gar_s: i64 = 0, // Security tools snapshot throttle (only while connected; 3s while a deploy is in flight, else 20s)
    last_tots_s: i64 = 0, // tot roster throttle (only while the Tots tab is drawn; 0 = poll next tick)
    last_har_s: i64 = 0, // web harness throttle (only while its view is drawn; 0 = poll next tick)
    last_har_convs_s: i64 = 0, // its chat list, asked less often than its queue
    last_mesh_sync_s: i64 = 0, // the shared-settings pass (meshsync.zig), whatever tab is drawn
    har_jobs_scratch: [harness.MAX_JOBS]harness.Job = undefined,
    last_tot_ev_s: i64 = 0, // the selected tot's event tail
    last_tot_pad_s: i64 = 0, // the shared scratchpad
    last_ds_s: i64 = 0, // training-set capture poll throttle (fast while recording so counts climb live)
    last_fam_s: i64 = 0, // family view poll throttle (only while a chat is on screen and NL_FAMILY_VIEW is on)
    fam_seen: FamSeen = .{}, // the family finish notices' one seen map (poller-local)
    fam_scratch: [store_mod.FAMILY_MAX]store_mod.FamMember = undefined,
    fam_log_scratch: [store_mod.FAMILY_LOG_MAX]store_mod.FamLog = undefined,

    // notification de-dup state (poller-local)
    grad_warned: bool = false,
    stopped_ids: [scan.MAX_SWARMS][96]u8 = undefined, // full id width, as prev_live_ids
    stopped_lens: [scan.MAX_SWARMS]u8 = [_]u8{0} ** scan.MAX_SWARMS,
    stopped_n: usize = 0,

    pub fn run(self: *Poller) void {
        log.trace("poller.run starting", .{});
        nap.adopt(&self.store.poll_beat_ms); // this thread's heartbeat; the titlebar reads it (nap.zig)
        defer nap.adopt(null);
        while (!self.stop.load(.monotonic)) {
            nap.beat();
            self.syncHost();
            self.drainCommands();
            self.refresh();
            // ~1s cadence, but wake early to service commands responsively (10x100ms polls of the stop flag)
            var i: u8 = 0;
            while (i < 10 and !self.stop.load(.monotonic)) : (i += 1) {
                nap.ms(100); // NOT io.sleep: see nap.zig
                nap.beat();
                if (self.hasPendingCmd()) break;
            }
        }
    }

    fn hasPendingCmd(self: *Poller) bool {
        self.store.lock();
        defer self.store.unlock();
        return self.store.cmd_tail != self.store.cmd_head;
    }

    fn dataDir(self: *Poller, buf: []u8) []const u8 {
        self.store.lock();
        defer self.store.unlock();
        const d = self.store.settings.dataDir();
        const n = @min(d.len, buf.len);
        @memcpy(buf[0..n], d[0..n]);
        return buf[0..n];
    }

    fn port(self: *Poller) u16 {
        self.store.lock();
        defer self.store.unlock();
        return self.store.settings.port;
    }

    /// Re-point netcli at the Settings server host once per cycle: a Save in the Settings tab (or a
    /// persisted remote target loading on the chat thread) takes effect within a tick, without threading
    /// a host through every netcli caller. Copy under lock, release before the module call.
    fn syncHost(self: *Poller) void {
        var hb: [64]u8 = undefined;
        var hn: usize = 0;
        {
            self.store.lock();
            defer self.store.unlock();
            const h = self.store.settings.hostStr();
            hn = @min(h.len, hb.len);
            @memcpy(hb[0..hn], h[0..hn]);
        }
        netcli.setHost(hb[0..hn]);
    }

    fn drainCommands(self: *Poller) void {
        var dbuf: [512]u8 = undefined;
        const dd = self.dataDir(&dbuf);
        while (self.store.popCmd()) |command| {
            var c = command;
            defer if (c.kind == .garrett_connect) std.crypto.secureZero(u8, &c.text);
            log.trace("poller.drainCommands kind={t} id={s}", .{ c.kind, c.idStr() });
            switch (c.kind) {
                .none, .refresh_now => {},
                .select => self.setSelected(c.idStr()),
                .say => self.doControl(dd, c.idStr(), "say", c.textStr(), ""),
                .set_goal => self.doControl(dd, c.idStr(), "set_goal", "", c.textStr()),
                .stop => self.doControl(dd, c.idStr(), "stop", "", ""),
                .deploy => self.doDeploy(c.textStr()),
                .delete => self.doDelete(dd, c.idStr()),
                .open_folder => self.doOpenFolder(dd, c.idStr()),
                .open_file => self.setSelFile(c.textStr()),
                .sched_create => self.doSchedCreate(),
                .sched_update => self.doSchedUpdate(c.idStr()),
                .sched_toggle => self.doSchedToggle(c.idStr(), c.textStr()),
                .sched_delete => self.doSchedDelete(c.idStr()),
                .sched_run => self.doSchedRun(c.idStr()),
                .oauth_cf_login => self.doOauthCfLogin(),
                .oauth_cf_logout => self.doOauthCfLogout(),
                .cf_tunnel_on => self.doCfTunnel(true, std.mem.eql(u8, c.idStr(), "domain"), c.textStr()),
                .cf_tunnel_off => self.doCfTunnel(false, false, ""),
                .garrett_deploy => self.openUrl("https://agent.garrettstimpson.ca/dashboard"),
                .garrett_connect => self.doGarrett(c.textStr()),
                .garrett_login => self.doGarrettLogin(),
                .garrett_account => self.refreshAccount(true),
                .garrett_setting => self.doGarrettSetting(c.idStr(), c.textStr()),
                .garrett_new_chat => self.doGarrettNewChat(),
                .garrett_billing => self.doGarrettBilling(c.idStr(), c.textStr()),
                .garrett_sentinel => self.refreshSentinel(),
                .garrett_sentinel_install => self.doSentinelInstall(c.idStr()),
                .garrett_remove => self.doGarrett(null),
                // a "live ↗" on a Cloudflare deploy chip: the URL rides Command.text, the browser opens it
                .open_url => if (std.mem.startsWith(u8, c.textStr(), "https://")) self.openUrl(c.textStr()),
                .dataset_start => self.doDataset(true, c.textStr()),
                .dataset_stop => self.doDataset(false, ""),
                .lineage_accept => self.doLineageDecide(c.idStr(), c.textStr(), true),
                .lineage_reject => self.doLineageDecide(c.idStr(), c.textStr(), false),
                .tot_select => {
                    self.store.lock();
                    defer self.store.unlock();
                    self.setTotSelLocked(c.idStr(), c.textStr(), false);
                },
                .tot_deploy => self.doTotDeploy(),
                .harness_queue => self.doHarnessQueue(c.idStr(), c.textStr()),
                .harness_cancel => self.doHarnessCancel(c.idStr()),
                .harness_select => self.doHarnessSelect(c.idStr()),
                .harness_local => self.doHarnessLocal(std.mem.eql(u8, c.textStr(), "1")),
                .harness_chat_select => self.doHarnessChatSelect(c.idStr()),
                .harness_push => self.doHarnessPush(c.idStr()),
                .harness_send => self.doHarnessSend(c.idStr(), c.textStr()),
                .harness_deploy => self.doHarnessDeploy(),
                .tot_command => self.doTotCommand(c.idStr(), c.textStr()),
                .tot_config => self.doTotPost(c.idStr(), "config", c.textStr()),
                .tot_delete => self.doTotDelete(c.idStr()),
                .tot_delete_run => self.doTotDeleteRun(c.idStr()),
                .tot_pad_write => self.doTotPadWrite(c.textStr()),
                .tot_open_folder => self.doOpenTotFolder(dd, c.textStr()),
                .tot_pad_clear => self.doTotPadClear(),
                .tot_limit => self.doTotLimit(c.textStr()),
                .tot_select_run => {
                    self.store.lock();
                    defer self.store.unlock();
                    self.setTotSelLocked(c.idStr(), c.textStr(), true);
                },
            }
        }
    }

    /// Snapshot the bearer token under the store lock into `tbuf` (the doDeploy/doDelete pattern, shared).
    fn tokenSnap(self: *Poller, tbuf: *[128]u8) []const u8 {
        self.store.lock();
        defer self.store.unlock();
        const t = self.store.settings.tokenStr();
        const n = @min(t.len, tbuf.len);
        @memcpy(tbuf[0..n], t[0..n]);
        return tbuf[0..n];
    }

    /// Shared failure reporting for the sched verbs: null → unreachable, 401/403 → admin-gated, else rejected.
    /// Returns true when the response says the mutation landed (2xx).
    fn schedRespOk(self: *Poller, resp: ?netcli.Resp, what: []const u8) bool {
        const r = resp orelse {
            self.store.pushNotif("Task failed", "server unreachable - is it running?", 2);
            return false;
        };
        defer if (r.body.len > 0) self.gpa.free(r.body);
        if (r.status >= 200 and r.status < 300) return true;
        if (r.status == 401 or r.status == 403) {
            self.store.pushNotif("Task unauthorized", "admin only - set the admin token in Settings", 2);
        } else {
            self.store.pushNotif("Task rejected", what, 2);
        }
        return false;
    }

    /// POST the create JSON the UI parked in the store's hand-off slot (it outgrows Command.text).
    fn doSchedCreate(self: *Poller) void {
        var body: [8192]u8 = undefined;
        var blen: usize = 0;
        {
            self.store.lock();
            defer self.store.unlock();
            blen = @min(self.store.sched_create_len, body.len);
            @memcpy(body[0..blen], self.store.sched_create_json[0..blen]);
            self.store.sched_create_len = 0; // consumed — a stale slot must never re-post
        }
        log.trace("poller.doSchedCreate body_len={d}", .{blen});
        if (blen == 0) return; // ring replayed an already-consumed create — nothing to send
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        if (self.schedRespOk(netcli.schedCreate(self.io, self.gpa, self.port(), tok, body[0..blen]), "task")) {
            self.store.pushNotif("Task scheduled", "the server accepted the task", 1);
            self.last_sched_s = 0; // show the new row on the very next refresh tick
        }
    }

    /// POST the edit JSON the UI parked in the same hand-off slot to /api/v1/sched/:id — a partial update;
    /// absent fields keep their stored value (which is how a blank key field means "keep the stored key").
    fn doSchedUpdate(self: *Poller, id: []const u8) void {
        var body: [8192]u8 = undefined;
        var blen: usize = 0;
        {
            self.store.lock();
            defer self.store.unlock();
            blen = @min(self.store.sched_create_len, body.len);
            @memcpy(body[0..blen], self.store.sched_create_json[0..blen]);
            self.store.sched_create_len = 0; // consumed — a stale slot must never re-post
        }
        log.trace("poller.doSchedUpdate id={s} body_len={d}", .{ id, blen });
        if (id.len == 0 or blen == 0) return; // ring replayed an already-consumed update — nothing to send
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        if (self.schedRespOk(netcli.schedUpdate(self.io, self.gpa, self.port(), tok, id, body[0..blen]), id)) {
            self.store.pushNotif("Task updated", id, 1);
            self.last_sched_s = 0; // show the edited row on the very next refresh tick
        }
    }

    /// Toggle a task's enabled flag. `state` is the DESIRED state ("1"/"0") the checkbox click computed.
    fn doSchedToggle(self: *Poller, id: []const u8, state: []const u8) void {
        log.trace("poller.doSchedToggle id={s} state={s}", .{ id, state });
        if (id.len == 0) return;
        const on = std.mem.eql(u8, state, "1");
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const body = if (on) "{\"enabled\":true}" else "{\"enabled\":false}";
        if (self.schedRespOk(netcli.schedUpdate(self.io, self.gpa, self.port(), tok, id, body), id)) self.last_sched_s = 0;
    }

    fn doSchedDelete(self: *Poller, id: []const u8) void {
        log.trace("poller.doSchedDelete id={s}", .{id});
        if (id.len == 0) return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        // IDEMPOTENT delete: a 404 means the task is ALREADY gone (double-click, or the row outlived a delete
        // that landed) — that is success, not "rejected". The old handling notified failure AND skipped the
        // list refresh, so the ghost row sat there looking undeletable.
        const resp = netcli.schedDelete(self.io, self.gpa, self.port(), tok, id) orelse {
            self.store.pushNotif("Task failed", "server unreachable - is it running?", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if ((resp.status >= 200 and resp.status < 300) or resp.status == 404) {
            self.store.pushNotif("Task deleted", id, 1);
        } else if (resp.status == 401 or resp.status == 403) {
            self.store.pushNotif("Task unauthorized", "admin only - set the admin token in Settings", 2);
        } else {
            self.store.pushNotif("Delete rejected", id, 2);
        }
        self.last_sched_s = 0; // ALWAYS re-list after a delete attempt — the row must reflect the server truth
    }

    /// Fire one task immediately; the reply carries the scheduled_* conversation it spawned.
    fn doSchedRun(self: *Poller, id: []const u8) void {
        log.trace("poller.doSchedRun id={s}", .{id});
        if (id.len == 0) return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.schedRun(self.io, self.gpa, self.port(), tok, id) orelse {
            self.store.pushNotif("Task failed", "server unreachable - is it running?", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status >= 200 and resp.status < 300) {
            const conv = jstr(resp.body, "conv") orelse "";
            self.store.pushNotif("Run started", if (conv.len > 0) conv else id, 1);
            // OPEN the run: park the conv id in the store hand-off; the render thread consumes it, selects the
            // conversation in Chat, and switches tabs — so "run now" visibly RUNS instead of just toasting.
            if (conv.len > 0) {
                self.store.lock();
                const cn = @min(conv.len, self.store.goto_conv.len);
                @memcpy(self.store.goto_conv[0..cn], conv[0..cn]);
                self.store.goto_conv_len = @intCast(cn);
                self.store.unlock();
            }
            self.last_sched_s = 0; // pick up runs/last_conv promptly
        } else if (resp.status == 401 or resp.status == 403) {
            self.store.pushNotif("Task unauthorized", "admin only - set the admin token in Settings", 2);
        } else if (resp.status == 409) {
            // the run is ALREADY going — open THAT conversation (the 409 body carries its id) so the click
            // lands the user inside the live run instead of reading as "the scheduler is broken"
            self.store.pushNotif("Already running", "opening the run that's in progress", 1);
            if (jstr(resp.body, "conv")) |running| {
                if (running.len > 0) {
                    self.store.lock();
                    const cn = @min(running.len, self.store.goto_conv.len);
                    @memcpy(self.store.goto_conv[0..cn], running[0..cn]);
                    self.store.goto_conv_len = @intCast(cn);
                    self.store.unlock();
                }
            }
        } else {
            const err = jstr(resp.body, "err") orelse "";
            self.store.pushNotif("Run rejected", if (err.len > 0) err else id, 2);
        }
    }

    fn setSelected(self: *Poller, id: []const u8) void {
        log.trace("poller.setSelected id={s}", .{id});
        self.store.lock();
        defer self.store.unlock();
        const n = @min(id.len, self.store.selected.len);
        @memcpy(self.store.selected[0..n], id[0..n]);
        self.store.selected_len = @intCast(n);
        self.store.event_count = 0; // force a fresh tail on next refresh
        // clear the previous swarm's file view so it doesn't bleed across selections
        self.store.file_count = 0;
        self.store.sel_file_len = 0;
        self.store.file_content_len = 0;
    }

    /// Files tab: remember which file the viewer is showing; refresh() re-reads it each pass so a live
    /// build's file updates as it grows.
    fn setSelFile(self: *Poller, sub: []const u8) void {
        log.trace("poller.setSelFile sub={s}", .{sub});
        self.store.lock();
        defer self.store.unlock();
        const n = @min(sub.len, self.store.sel_file.len);
        @memcpy(self.store.sel_file[0..n], sub[0..n]);
        self.store.sel_file_len = @intCast(n);
        self.store.file_content_len = 0; // force a re-read next refresh
    }

    fn doControl(self: *Poller, dd: []const u8, id: []const u8, op: []const u8, text: []const u8, goal: []const u8) void {
        log.trace("poller.doControl id={s} op={s} text_len={d} goal_len={d}", .{ id, op, text.len, goal.len });
        if (id.len == 0) return;
        var jb: std.ArrayListUnmanaged(u8) = .empty;
        defer jb.deinit(self.gpa);
        jb.appendSlice(self.gpa, "{\"op\":\"") catch return;
        jb.appendSlice(self.gpa, op) catch return;
        jb.append(self.gpa, '"') catch return;
        if (text.len > 0) {
            jb.appendSlice(self.gpa, ",\"to\":\"all\",\"text\":\"") catch return;
            appendEsc(&jb, self.gpa, text);
            jb.append(self.gpa, '"') catch return;
        }
        if (goal.len > 0) {
            jb.appendSlice(self.gpa, ",\"goal\":\"") catch return;
            appendEsc(&jb, self.gpa, goal);
            jb.append(self.gpa, '"') catch return;
        }
        jb.append(self.gpa, '}') catch return;
        const ok = scan.writeControl(self.io, self.gpa, dd, id, jb.items);
        if (ok and std.mem.eql(u8, op, "stop")) self.store.pushNotif("Stop sent", id, 2);
        if (!ok) self.store.pushNotif("Control failed", id, 2);
    }

    fn doDeploy(self: *Poller, body: []const u8) void {
        log.trace("poller.doDeploy body_len={d}", .{body.len});
        self.last_roster_s = 0; // the new swarm must appear on the very next roster walk
        // `body` is the complete DeployReq JSON built by the UI (Deploy form). Post it verbatim.
        if (body.len == 0) {
            log.err("deploy: EMPTY body (submitDeploy built nothing — buffer overflow or bad state)", .{});
            return;
        }
        var tbuf: [128]u8 = undefined;
        var tlen: usize = 0;
        {
            self.store.lock();
            const t = self.store.settings.tokenStr();
            tlen = @min(t.len, tbuf.len);
            @memcpy(tbuf[0..tlen], t[0..tlen]);
            self.store.unlock();
        }
        log.info("deploy: POST body={d}b token={d}b port={d}", .{ body.len, tlen, self.port() });
        log.dbg("deploy body: {s}", .{body[0..@min(body.len, 200)]});
        const resp = netcli.deploy(self.io, self.gpa, self.port(), tbuf[0..tlen], body) orelse {
            log.err("deploy: netcli returned NO RESPONSE (client/connect failed)", .{});
            self.store.pushNotif("Deploy failed", "server unreachable — is it running?", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        log.info("deploy: status={d} resp={s}", .{ resp.status, resp.body[0..@min(resp.body.len, 160)] });
        if (resp.status == 200 or resp.status == 201) {
            self.store.pushNotif("Swarm deploying", "the server accepted the deploy", 1);
        } else if (resp.status == 401 or resp.status == 403) {
            self.store.pushNotif("Deploy unauthorized", "set an API token in Settings", 2);
        } else {
            self.store.pushNotif("Deploy rejected", "server returned an error", 2);
        }
    }

    /// Delete a swarm. `rel` is the roster id, its run dir relative to data ("name", "u1/<hexid>", a conversation's
    /// build root). scan.deleteRoute decides how. A server run goes through DELETE /api/v1/swarms/<id>, so the
    /// worker is stopped and its run removed, with an id the server resolves back to exactly this run dir: a
    /// scheduled run's conversation, never its stamp, which every task that ran that minute shares. A run no server
    /// id resolves to is refused with a notice. A flat CLI run is removed by deleting exactly its own dir. Only ever
    /// the one dir the user picked — never a sweep. The row's "deleting..." mark (store.Deleting) ends here unless
    /// the delete landed, so every other return hands the row back on the UI's next frame; the roster walk after a
    /// landing ends that one (refresh).
    fn doDelete(self: *Poller, dd: []const u8, rel: []const u8) void {
        log.trace("poller.doDelete rel={s}", .{rel});
        var landed = false;
        defer self.store.deleteDone(rel, landed);
        if (rel.len == 0) return;
        self.last_roster_s = 0; // drop the row on the very next roster walk
        var ib: [96]u8 = undefined;
        const route = scan.deleteRoute(rel, &ib);
        if (route == .refused) {
            log.info("delete {s} refused: no server id resolves to this run dir", .{rel});
            self.store.pushNotif("Delete refused", "the server can't address this run - use Stop, or remove its folder by hand", 2);
            return;
        }
        if (route == .server) {
            // server swarm → API delete (stops + removes)
            const id = route.server;
            var tbuf: [128]u8 = undefined;
            var tlen: usize = 0;
            {
                self.store.lock();
                const t = self.store.settings.tokenStr();
                tlen = @min(t.len, tbuf.len);
                @memcpy(tbuf[0..tlen], t[0..tlen]);
                self.store.unlock();
            }
            const resp = netcli.delete(self.io, self.gpa, self.port(), tbuf[0..tlen], id);
            log.info("delete {s} id={s} status={d} token={d}b", .{ rel, id, if (resp) |r| r.status else 0, tlen });
            if (resp) |r| {
                defer if (r.body.len > 0) self.gpa.free(r.body);
                if (r.status == 200 or r.status == 204) {
                    self.store.pushNotif("Deleted", rel, 1);
                    landed = true;
                    return;
                }
                if (r.status == 401 or r.status == 403) {
                    self.store.pushNotif("Delete unauthorized", "set an API token in Settings", 2);
                    return;
                }
                if (r.status == 404) {
                    self.store.pushNotif("Delete failed", "the server is not tracking this run - use Stop", 2);
                    return;
                }
            }
            self.store.pushNotif("Delete failed", rel, 2);
        } else {
            // flat CLI run → remove exactly this dir
            const path = std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ dd, rel }) catch return;
            defer self.gpa.free(path);
            Io.Dir.cwd().deleteTree(self.io, path) catch {
                self.store.pushNotif("Delete failed", rel, 2);
                return;
            };
            self.store.pushNotif("Deleted", rel, 1);
            landed = true;
        }
    }

    /// Keep the API token in sync with <data>/.desktop_key each poll — the server may (re)write it AFTER
    /// the desktop started or rotate it, and a stale token silently rejects deploy + delete. Skips if the
    /// user manually saved their own token.
    fn syncDesktopKey(self: *Poller, dd: []const u8) void {
        log.trace("poller.syncDesktopKey dd={s}", .{dd});
        var have_token = false;
        {
            self.store.lock();
            const manual = self.store.settings.token_manual;
            have_token = self.store.settings.token_len > 0;
            self.store.unlock();
            if (manual) return;
        }
        // First boot polls every tick so pairing lands instantly; once a token is held, a rotated key
        // still syncs within 10s — no need to re-read the file every second forever.
        if (have_token) {
            const now_s: i64 = @intCast(@divTrunc(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_s));
            if (now_s - self.last_key_s < 10) return;
            self.last_key_s = now_s;
        }
        const path = std.fmt.allocPrint(self.gpa, "{s}/.desktop_key", .{dd}) catch return;
        defer self.gpa.free(path);
        const data = Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(256)) catch return;
        defer self.gpa.free(data);
        const key = std.mem.trim(u8, data, " \r\n\t");
        if (key.len == 0) return;
        self.store.lock();
        defer self.store.unlock();
        if (!std.mem.eql(u8, self.store.settings.tokenStr(), key)) {
            const n = @min(key.len, self.store.settings.token.len);
            @memcpy(self.store.settings.token[0..n], key[0..n]);
            self.store.settings.token_len = @intCast(n);
            log.info("token synced from .desktop_key ({d} chars, prefix {s})", .{ key.len, key[0..@min(key.len, 8)] });
        }
    }

    /// NARRATOR: speak the next queued utterance through the OS's OWN text-to-speech — Windows SAPI via a
    /// spawned PowerShell one-liner, macOS `say`, Linux `espeak` (best-effort). The utterance rides a FILE,
    /// never argv, so model/notification text has zero quoting or injection surface. Overlap is prevented
    /// by a duration estimate (~14 chars/sec): the next utterance waits until the current one should have
    /// finished. This is the whole audio stack — the client bundles NO speech code; the OS carries it.
    fn pumpNarration(self: *Poller, dd: []const u8, now_s: i64) void {
        if (now_s < self.narr_until_s) return;
        var ub: [store_mod.NARR_TEXT]u8 = undefined;
        const n = self.store.popNarr(&ub);
        if (n == 0) return;
        const path = std.fmt.allocPrint(self.gpa, "{s}/.veil-desk/narr.txt", .{dd}) catch return;
        defer self.gpa.free(path);
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = ub[0..n] }) catch return;
        switch (builtin.os.tag) {
            .windows => {
                // the file path is embedded in a single-quoted PS string; ' doubled per PS quoting rules
                var cmd: [900]u8 = undefined;
                var w = std.Io.Writer.fixed(&cmd);
                w.writeAll("Add-Type -AssemblyName System.Speech; (New-Object System.Speech.Synthesis.SpeechSynthesizer).Speak([IO.File]::ReadAllText('") catch return;
                for (path) |c| {
                    if (c == '\'') w.writeAll("''") catch return else w.writeByte(c) catch return;
                }
                w.writeAll("'))") catch return;
                const argv: []const []const u8 = &.{ "powershell", "-NoProfile", "-WindowStyle", "Hidden", "-Command", w.buffered() };
                _ = std.process.spawn(self.io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch {};
            },
            .macos => {
                _ = std.process.spawn(self.io, .{ .argv = &.{ "say", "-f", path }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch {};
            },
            else => {
                _ = std.process.spawn(self.io, .{ .argv = &.{ "espeak", "-f", path }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch {};
            },
        }
        self.narr_until_s = now_s + 1 + @as(i64, @intCast(n / 14)); // ~14 spoken chars/sec + spawn slack
    }

    /// Open the data dir — or, with `rel` set, a specific run's folder (its work/ tree when one exists,
    /// the run dir otherwise) — in the OS file browser (best-effort). Set the child's cwd to the target
    /// and open "." — sidesteps resolving to an absolute path (getCwd is gone in this Zig). `rel` comes
    /// from the roster's own ids; ".."-bearing strings are refused so the affordance can't wander.
    fn doOpenFolder(self: *Poller, dd: []const u8, rel: []const u8) void {
        log.trace("poller.doOpenFolder dd={s} rel={s}", .{ dd, rel });
        var target: []const u8 = dd;
        var tb: [640]u8 = undefined;
        if (rel.len > 0 and std.mem.indexOf(u8, rel, "..") == null) {
            const work = std.fmt.bufPrint(&tb, "{s}/{s}/work", .{ dd, rel }) catch dd;
            if (Io.Dir.cwd().access(self.io, work, .{})) |_| {
                target = work;
            } else |_| {
                target = std.fmt.bufPrint(&tb, "{s}/{s}", .{ dd, rel }) catch dd;
            }
        }
        const argv: []const []const u8 = switch (builtin.os.tag) {
            .windows => &.{ "explorer.exe", "." },
            .macos => &.{ "open", "." },
            else => &.{ "xdg-open", "." },
        };
        _ = std.process.spawn(self.io, .{ .argv = argv, .cwd = .{ .path = target }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch {};
    }

    /// Append any new log lines to <data>/veil-desk.log — APPEND-ONLY (positioned write at end, the
    /// http.appendFile idiom). The old shape rewrote the ENTIRE accumulated buffer (up to 512KB) on every
    /// tick that produced a line; with trace defaulting on, that was a ~0.5MB disk write EVERY SECOND into
    /// a cloud-synced data dir — the desk, the sync client, and Defender all burned CPU on it around the
    /// clock. Now a flush writes only the NEW lines (typically <1KB), and a 1MB ceiling rotates the file
    /// by rewriting it with just those fresh lines (old diagnostics age out; the F12 overlay still has the
    /// in-memory ring).
    fn flushLog(self: *Poller, dd: []const u8) void {
        var lb: [128]log.Line = undefined;
        const n = log.drain(&lb);
        if (n == 0) return;
        self.log_buf.clearRetainingCapacity(); // reused as the per-flush format scratch, NOT an accumulator
        for (lb[0..n]) |ln| {
            const hh: u64 = @intCast(@mod(@divTrunc(ln.t_s, 3600), 24));
            const mm: u64 = @intCast(@mod(@divTrunc(ln.t_s, 60), 60));
            const ss: u64 = @intCast(@mod(ln.t_s, 60));
            const s = std.fmt.allocPrint(self.gpa, "{d:0>2}:{d:0>2}:{d:0>2} {s} {s}\n", .{ hh, mm, ss, log.levelTag(ln.level), ln.str() }) catch continue;
            defer self.gpa.free(s);
            self.log_buf.appendSlice(self.gpa, s) catch {};
        }
        if (self.log_buf.items.len == 0) return;
        const p = std.fmt.allocPrint(self.gpa, "{s}/veil-desk.log", .{dd}) catch return;
        defer self.gpa.free(p);
        const dir = Io.Dir.cwd();
        _ = dir.createDirPathStatus(self.io, dd, .default_dir) catch {}; // a fresh data dir must not eat the log
        // end-of-file from statFile, NEVER a fresh handle's length (returns 0 on Windows/Io and would
        // clobber the head); only FileNotFound legitimately means offset 0. Same rules as http.appendFile.
        const end: u64 = if (dir.statFile(self.io, p, .{})) |st| st.size else |e| switch (e) {
            error.FileNotFound => 0,
            else => return, // transient stat trouble (AV window): drop this flush, never clobber
        };
        if (end > 1024 * 1024) {
            // rotate: start the file over with just this flush's lines
            dir.writeFile(self.io, .{ .sub_path = p, .data = self.log_buf.items }) catch {};
            return;
        }
        const f = dir.createFile(self.io, p, .{ .truncate = false }) catch return;
        defer f.close(self.io);
        f.writePositionalAll(self.io, self.log_buf.items, end) catch {};
    }

    fn refresh(self: *Poller) void {
        log.trace("poller.refresh tick", .{});
        var dbuf: [512]u8 = undefined;
        const dd = self.dataDir(&dbuf);
        const now_ns = Io.Timestamp.now(self.io, .real).nanoseconds;
        const now_s: i64 = @intCast(@divTrunc(now_ns, std.time.ns_per_s));
        log.setClock(now_s);

        self.syncDesktopKey(dd);
        self.flushLog(dd);
        self.pumpNarration(dd, now_s);

        // 1) server liveness + fleet counters — THROTTLED to every ~5s (see last_fleet_s). Between polls we
        // carry the previous values so the dashboard counters stay put instead of flickering to 0/offline.
        const FLEET_EVERY_S: i64 = 5;
        const OFFLINE_AFTER: u8 = 2; // consecutive missed polls before declaring offline (~10s) — debounces the flap
        var online: bool = undefined;
        var fs: i32 = 0;
        var fl: i32 = 0;
        var fm: i32 = 0;
        var fh: i32 = 0;
        var ver: [16]u8 = [_]u8{0} ** 16;
        var ver_len: u8 = 0;
        if (now_s - self.last_fleet_s >= FLEET_EVERY_S) {
            self.last_fleet_s = now_s;
            // Liveness comes from the fleet GET itself — do NOT do a separate raw TCP probe. A
            // connect-and-close with no request left the server half-open (CLOSE_WAIT) with a worker thread
            // spinning on the dead socket, pinning CPU cores. The fleet curl sends a real request with
            // `Connection: close`, so the server closes cleanly.
            var raw_ok = false;
            if (netcli.fleet(self.io, self.gpa, self.port())) |resp| {
                raw_ok = true;
                defer if (resp.body.len > 0) self.gpa.free(resp.body);
                fs = jint(resp.body, "swarms");
                fl = jint(resp.body, "live_swarms");
                fm = jint(resp.body, "live_minds");
                fh = jint(resp.body, "headroom");
                if (jstr(resp.body, "version")) |v| {
                    const n = @min(v.len, ver.len);
                    @memcpy(ver[0..n], v[0..n]);
                    ver_len = @intCast(n);
                }
            }
            // Debounce: ONE wedged/slow poll (curl timeout while a cast pegs the CPU) must not flip the
            // dashboard offline — that toggle IS the flapping the user sees. Go offline only after
            // OFFLINE_AFTER consecutive misses; go online again on the first success.
            if (raw_ok) {
                self.miss_streak = 0;
                online = true;
            } else {
                if (self.miss_streak < OFFLINE_AFTER) self.miss_streak += 1; // caps at OFFLINE_AFTER (no overflow)
                if (self.miss_streak >= OFFLINE_AFTER) {
                    online = false;
                } else {
                    // within the grace window: hold the last-known online + counters instead of zeroing them
                    self.store.lock();
                    online = self.store.server_online;
                    fs = self.store.fleet_swarms;
                    fl = self.store.fleet_live;
                    fm = self.store.fleet_minds;
                    fh = self.store.fleet_headroom;
                    self.store.unlock();
                }
            }
        } else {
            // between polls: carry the last-known server state forward
            self.store.lock();
            online = self.store.server_online;
            fs = self.store.fleet_swarms;
            fl = self.store.fleet_live;
            fm = self.store.fleet_minds;
            fh = self.store.fleet_headroom;
            self.store.unlock();
        }

        // 1b) scheduled tasks — same few-second throttle as the fleet poll (one extra GET beside it, never
        // per-tick). A mutation resets last_sched_s so its effect shows on the next tick.
        const SCHED_EVERY_S: i64 = 5;
        if (online and now_s - self.last_sched_s >= SCHED_EVERY_S) {
            self.last_sched_s = now_s;
            self.refreshSched();
        }

        // 1b'') swarm-lineage proposals awaiting review (Swarm tab > Lineages). Slow: they only appear when a cast ends,
        // and each lineage listed costs the server a few neuron subprocesses.
        if (online and now_s - self.last_lin_s >= 30) {
            self.last_lin_s = now_s;
            self.refreshLineageProps();
        }

        // 1b') LLM usage metrics for the Dashboard — a slower cadence (the aggregates only move when a turn
        // finishes, and the server re-reads its whole metrics file per GET).
        if (online and now_s - self.last_llm_s >= 12) {
            self.last_llm_s = now_s;
            self.refreshLlm();
        }

        // 1c) Cloudflare OAuth login status — one more cheap GET on the same cadence (faster while a login is
        // pending so "connected" appears promptly after the browser grant).
        {
            self.store.lock();
            const pending = self.store.cf_oauth_pending;
            const connected = self.store.cf_oauth_connected;
            self.store.unlock();
            const cf_every: i64 = if (pending) 2 else 6;
            if (online and now_s - self.last_cf_s >= cf_every) {
                self.last_cf_s = now_s;
                self.refreshCfOAuth();
            }
            // live model list — only while connected, refreshed ~every 60s (the catalog changes fast but not
            // second-to-second). last_cfm_s starts at 0, so the first connected tick fetches immediately.
            if (online and connected and now_s - self.last_cfm_s >= 60) {
                self.last_cfm_s = now_s;
                self.refreshCfModels();
            }
            // R2 backup snapshot — the profile card's second line. 20s: a pass runs at most every 15 min,
            // so this is about catching "backing up…" while it is true, not about freshness of the totals.
            if (online and connected and now_s - self.last_r2_s >= 20) {
                self.last_r2_s = now_s;
                self.refreshCfR2();
            }
            // Cloudflare Tunnel snapshot — 3s while a switch flip is in flight (the URL appears within
            // seconds of provisioning), 15s otherwise.
            if (online and connected) {
                const tun_busy = blk: {
                    self.store.lock();
                    defer self.store.unlock();
                    break :blk self.store.cf_tun_busy;
                };
                const tun_every: i64 = if (tun_busy) 3 else 15;
                if (now_s - self.last_tun_s >= tun_every) {
                    self.last_tun_s = now_s;
                    self.refreshCfTunnel();
                }
            }
            // Dashboard keys work without a separate Cloudflare login in NL-Veil.
            if (online) {
                // Security tools snapshot — what the Settings card and every "use Security tools" box wait on. 20s;
                // 3s while a deploy or removal is in flight, so the card moves as soon as the server answers.
                const gar_busy = blk: {
                    self.store.lock();
                    defer self.store.unlock();
                    break :blk self.store.garrett_busy or self.store.garrett_login_pending;
                };
                const gar_every: i64 = if (gar_busy) 3 else 20;
                if (now_s - self.last_gar_s >= gar_every) {
                    self.last_gar_s = now_s;
                    self.refreshGarrett();
                    self.refreshAccount(false);
                }
            }
        }

        // 1c') Tots - polled ONLY while the Tots tab is on screen (the tab raises tots_watch each frame): every
        // poll is a call into the user's Cloudflare account, and a desk left on another tab must cost nothing.
        {
            const watched = blk: {
                self.store.lock();
                defer self.store.unlock();
                const w = self.store.tots_watch;
                self.store.tots_watch = false;
                break :blk w;
            };
            if (online and watched) {
                if (now_s - self.last_tots_s >= 8) {
                    self.last_tots_s = now_s;
                    self.refreshTots();
                }
                if (now_s - self.last_tot_ev_s >= 3) {
                    self.last_tot_ev_s = now_s;
                    self.refreshTotEvents();
                }
                if (now_s - self.last_tot_pad_s >= 20) {
                    self.last_tot_pad_s = now_s;
                    self.refreshTotPad();
                }
            }
        }

        // 1c+) The web harness - polled ONLY while the Tasks tab's Web harness view is on screen (it raises
        // harness_watch each frame), for the same reason as the tots: every poll is a call into the user's account.
        {
            const watched = blk: {
                self.store.lock();
                defer self.store.unlock();
                const w = self.store.harness_watch;
                self.store.harness_watch = false;
                break :blk w;
            };
            if (online and watched and now_s - self.last_har_s >= HARNESS_EVERY_S) {
                self.last_har_s = now_s;
                self.refreshHarness();
                if (now_s - self.last_har_convs_s >= HARNESS_CONVS_EVERY_S) {
                    self.last_har_convs_s = now_s;
                    self.refreshHarnessConvs();
                }
            }
        }

        // 1c++) Shared settings: kept level with the user's other veils through their harness, whatever tab is
        // drawn. The server answers a login with no Cloudflare connection without calling anything.
        if (online and now_s - self.last_mesh_sync_s >= MESH_SYNC_EVERY_S) {
            self.last_mesh_sync_s = now_s;
            self.syncSettings();
        }

        // 1c'') THE FAMILY VIEW (NL_FAMILY_VIEW): the ON-SCREEN family only (the chat view raises family_watch each frame
        // it draws), every FAMILY_EVERY_S. Nothing here polls any other family, so their sub-chats still finish silently.
        self.familyTick(online, now_s);

        // 1e) training-set capture — 3s while a set is open so the captured counts visibly climb,
        // 15s otherwise (it is a static "no set recording" the rest of the time).
        {
            self.store.lock();
            const rec = self.store.ds_recording;
            const seen = self.store.ds_seen;
            self.store.unlock();
            const ds_every: i64 = if (rec or !seen) 3 else 15;
            if (online and now_s - self.last_ds_s >= ds_every) {
                self.last_ds_s = now_s;
                self.refreshDataset();
            }
        }

        // 2) roster — a data-dir walk + per-swarm summary reads. Per-tick ONLY while something is live
        // (a cast's progress/finish must show within a second); idle, the walk drops to every 5s. A deploy
        // or delete resets last_roster_s so its effect shows on the very next tick.
        var nsw = self.roster_cache_n;
        var walked = false; // this tick publishes a fresh walk, not the cached rows
        if (self.roster_any_live or now_s - self.last_roster_s >= 5) {
            self.last_roster_s = now_s;
            walked = true;
            nsw = scan.listSwarms(self.io, self.gpa, dd, &self.swarm_scratch, now_s, 45);
            self.roster_cache_n = nsw;
            self.roster_any_live = false;
            for (self.swarm_scratch[0..nsw]) |*sw| {
                if (sw.live) {
                    self.roster_any_live = true;
                    break;
                }
            }
        }

        // 3) selected swarm tail
        var selbuf: [96]u8 = undefined; // = Store.selected capacity; a [64] here panicked on a wider selection
        var sel_len: usize = 0;
        {
            self.store.lock();
            sel_len = @min(self.store.selected_len, selbuf.len);
            @memcpy(selbuf[0..sel_len], self.store.selected[0..sel_len]);
            self.store.unlock();
        }
        var ev_n: usize = 0;
        var metrics: scan.Metrics = .{};
        var file_n: usize = 0;
        var fc_len: usize = 0;
        var fc_trunc = false;
        if (sel_len > 0) {
            var quiet = false; // selection unchanged AND events.jsonl hasn't grown since last tick
            const ep = std.fmt.allocPrint(self.gpa, "{s}/{s}/events.jsonl", .{ dd, selbuf[0..sel_len] }) catch "";
            if (ep.len > 0) {
                defer self.gpa.free(ep);
                const cur_size: u64 = if (Io.Dir.cwd().statFile(self.io, ep, .{})) |st| st.size else |_| 0;
                const same_sel = self.ev_cache_sel_len == sel_len and std.mem.eql(u8, self.ev_cache_sel[0..self.ev_cache_sel_len], selbuf[0..sel_len]);
                if (same_sel and cur_size == self.ev_cache_size and cur_size > 0) {
                    // unchanged since last tick — reuse the parsed ring (still in ev_scratch) + metrics
                    ev_n = self.ev_cache_n;
                    metrics = self.ev_cache_metrics;
                    quiet = true;
                } else {
                    ev_n = scan.tailEvents(self.io, self.gpa, ep, &self.ev_scratch, &metrics);
                    self.ev_cache_size = cur_size;
                    @memcpy(self.ev_cache_sel[0..sel_len], selbuf[0..sel_len]);
                    self.ev_cache_sel_len = sel_len;
                    self.ev_cache_n = ev_n;
                    self.ev_cache_metrics = metrics;
                }
            }
            // Details/Files sub-scans (manifest+blueprint reads, a work-tree walk, the open file's re-read):
            // per-tick while the run is MOVING (events growing / selection fresh), every 10s once it's quiet —
            // an idle desk was re-walking a whole built project tree every second, forever, for nothing.
            if (!quiet or now_s - self.last_subscan_s >= 10) {
                self.last_subscan_s = now_s;
                scan.readSwarmConfig(self.io, self.gpa, dd, selbuf[0..sel_len], &self.cfg_scratch);
                file_n = scan.listWorkFiles(self.io, self.gpa, dd, selbuf[0..sel_len], &self.file_scratch);
                var selfile: [128]u8 = undefined;
                var selfile_len: usize = 0;
                {
                    self.store.lock();
                    selfile_len = self.store.sel_file_len;
                    @memcpy(selfile[0..selfile_len], self.store.sel_file[0..selfile_len]);
                    self.store.unlock();
                }
                if (selfile_len > 0)
                    fc_len = scan.readWorkFile(self.io, self.gpa, dd, selbuf[0..sel_len], selfile[0..selfile_len], &self.fc_scratch, &fc_trunc);
                self.file_cache_n = file_n;
                self.fc_cache_len = fc_len;
                self.fc_cache_trunc = fc_trunc;
            } else {
                // scratch buffers still hold the last sub-scan's data — republish the cached view
                file_n = self.file_cache_n;
                fc_len = self.fc_cache_len;
                fc_trunc = self.fc_cache_trunc;
            }
        }

        // 4) publish under lock
        var leftover: store_mod.Deleting.Leftover = .{};
        {
            self.store.lock();
            self.store.server_online = online;
            self.store.fleet_swarms = fs;
            self.store.fleet_live = fl;
            self.store.fleet_minds = fm;
            self.store.fleet_headroom = fh;
            if (ver_len > 0) {
                @memcpy(self.store.server_version[0..ver_len], ver[0..ver_len]);
                self.store.server_version_len = ver_len;
            }
            @memcpy(self.store.swarms[0..nsw], self.swarm_scratch[0..nsw]);
            self.store.swarm_count = nsw;
            // A walk ends the "deleting..." mark of every delete that landed before it, in the lock that publishes
            // what the walk found: a deleted row and its mark leave together, never the mark first.
            if (walked) leftover = self.store.deleting.walked(self.swarm_scratch[0..nsw]);
            if (sel_len > 0) {
                @memcpy(self.store.events[0..ev_n], self.ev_scratch[0..ev_n]);
                self.store.event_count = ev_n;
                self.store.metrics = metrics;
                @memcpy(self.store.files[0..file_n], self.file_scratch[0..file_n]);
                self.store.file_count = file_n;
                @memcpy(self.store.file_content[0..fc_len], self.fc_scratch[0..fc_len]);
                self.store.file_content_len = fc_len;
                self.store.file_content_trunc = fc_trunc;
                self.store.sel_config = self.cfg_scratch;
            }
            self.store.last_refresh_s = now_s;
            self.store.unlock();
        }
        // A delete that answered but left its run on disk: the walk still lists it, and its row is back.
        if (leftover.n > 0) {
            var lb: [160]u8 = undefined;
            const what = if (leftover.n == 1)
                std.fmt.bufPrint(&lb, "{s} is still on disk", .{leftover.idStr()})
            else
                std.fmt.bufPrint(&lb, "{s} and {d} more are still on disk", .{ leftover.idStr(), leftover.n - 1 });
            self.store.pushNotif("Delete incomplete", what catch leftover.idStr(), 2);
        }

        // 5) notifications on transitions (poller-local memory, so no lock)
        self.notifyTransitions(online, self.swarm_scratch[0..nsw], selbuf[0..sel_len], metrics);
    }

    // ------------------------------------------------------------------------------------ the web harness

    /// GET /api/v1/harness, then its jobs and schedules when a harness answered -> the Store, under one lock. An
    /// unreachable server keeps what was shown; 401/403 marks the view denied so it can say why it is empty.
    fn refreshHarness(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessStatus(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status == 401 or resp.status == 403) {
            self.store.lock();
            defer self.store.unlock();
            self.store.harness_denied = true;
            self.store.harness_seen = true;
            self.store.harness = .{};
            self.store.harness_job_n = 0;
            self.store.harness_sched_n = 0;
            return;
        }
        if (resp.status != 200) return;
        var st: harness.Status = .{};
        if (!harness.parseStatus(self.gpa, resp.body, &st)) return;
        var jobs_n: ?usize = null;
        var scheds: [harness.MAX_SCHED]harness.Sched = undefined;
        var scheds_n: ?usize = null;
        var nodes: [harness.MAX_NODES]harness.Node = undefined;
        var nodes_n: ?usize = null;
        if (st.reachable) {
            if (netcli.harnessJobs(self.io, self.gpa, self.port(), tok)) |r| {
                defer if (r.body.len > 0) self.gpa.free(r.body);
                if (r.status == 200) jobs_n = harness.parseJobs(self.gpa, r.body, &self.har_jobs_scratch);
            }
            if (netcli.harnessSchedules(self.io, self.gpa, self.port(), tok)) |r| {
                defer if (r.body.len > 0) self.gpa.free(r.body);
                if (r.status == 200) scheds_n = harness.parseScheds(self.gpa, r.body, &scheds);
            }
            // the mesh; an older harness has no such list and the rows stay empty
            if (netcli.harnessNodes(self.io, self.gpa, self.port(), tok)) |r| {
                defer if (r.body.len > 0) self.gpa.free(r.body);
                nodes_n = if (r.status == 200) harness.parseNodes(self.gpa, r.body, &nodes) else 0;
            }
        }
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.harness = st;
            self.store.harness_seen = true;
            self.store.harness_denied = false;
            if (!st.reachable) self.store.harness_node_n = 0;
            if (nodes_n) |n| {
                @memcpy(self.store.harness_nodes[0..n], nodes[0..n]);
                self.store.harness_node_n = n;
            }
            // A list that did not answer this once keeps the rows it showed last; a login that is gone shows none.
            if (!st.connected) {
                self.store.harness_job_n = 0;
                self.store.harness_sched_n = 0;
            }
            if (jobs_n) |n| {
                @memcpy(self.store.harness_jobs[0..n], self.har_jobs_scratch[0..n]);
                self.store.harness_job_n = n;
            }
            if (scheds_n) |n| {
                @memcpy(self.store.harness_scheds[0..n], scheds[0..n]);
                self.store.harness_sched_n = n;
            }
        }
        if (st.reachable) self.refreshHarnessDetail();
    }

    /// The selected job whole: fetched when it is not held yet, and again while it has not ended. A job the harness
    /// no longer has drops the selection.
    fn refreshHarnessDetail(self: *Poller) void {
        var idb: [harness.ID_MAX]u8 = undefined;
        var id_n: usize = 0;
        {
            self.store.lock();
            defer self.store.unlock();
            id_n = self.store.harness_sel_len;
            @memcpy(idb[0..id_n], self.store.harness_sel[0..id_n]);
            const d = &self.store.harness_detail;
            if (id_n > 0 and std.mem.eql(u8, d.idStr(), idb[0..id_n]) and !harness.activeState(d.stateStr())) return;
        }
        if (id_n == 0) return;
        const id = idb[0..id_n];
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessJob(self.io, self.gpa, self.port(), tok, "GET", id) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        var d: harness.Detail = .{};
        const got = resp.status == 200 and harness.parseJob(self.gpa, resp.body, &d);
        self.store.lock();
        defer self.store.unlock();
        if (!std.mem.eql(u8, self.store.harness_sel[0..self.store.harness_sel_len], id)) return; // another row was picked meanwhile
        if (got) {
            self.store.harness_detail = d;
        } else if (resp.status == 400) {
            self.store.harness_sel_len = 0; // the harness has no such job (deleted, or dropped as the oldest)
            self.store.harness_detail = .{};
        }
    }

    /// What a harness call's failure reads as. True when the reply says it landed.
    fn harnessRespOk(self: *Poller, resp: ?netcli.Resp, what: []const u8) bool {
        const r = resp orelse {
            self.store.pushNotif(what, "server unreachable - is it running?", 2);
            return false;
        };
        if (r.status >= 200 and r.status < 300) return true;
        var eb: [200]u8 = undefined;
        const err = valueForKey(r.body, "err", &eb);
        self.store.pushNotif(what, if (r.status == 401 or r.status == 403) "admin only - set the admin token in Settings" else if (err.len > 0) err else "the server refused", 2);
        return false;
    }

    /// Queue a job on the harness: `task` as typed, `model` a Workers AI id or "" for the server's default.
    fn doHarnessQueue(self: *Poller, model: []const u8, task: []const u8) void {
        if (task.len == 0) return;
        var bb: [harness.TASK_MAX * 6 + 320]u8 = undefined; // every byte of a task as a \u00XX escape still fits
        const body = harness.queueBody(&bb, task, model) orelse {
            self.store.pushNotif("Job not queued", "the task is too long", 2);
            return;
        };
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.harness_busy = true;
        }
        defer {
            self.store.lock();
            self.store.harness_busy = false;
            self.store.unlock();
        }
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessQueue(self.io, self.gpa, self.port(), tok, body);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.harnessRespOk(resp, "Job not queued")) return;
        self.store.pushNotif("Job queued", "the harness has it", 1);
        self.last_har_s = 0; // the new row shows on the next tick
    }

    /// Put the harness into the user's own Cloudflare account (the server does it with the login it holds), then
    /// read the status again. One at a time: a second press while one runs is dropped.
    fn doHarnessDeploy(self: *Poller) void {
        {
            self.store.lock();
            defer self.store.unlock();
            if (self.store.harness_deploying) return;
            self.store.harness_deploying = true;
        }
        defer {
            self.store.lock();
            self.store.harness_deploying = false;
            self.store.unlock();
        }
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessDeploy(self.io, self.gpa, self.port(), tok);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.harnessRespOk(resp, "Runtime not deployed")) return;
        const body = resp.?.body;
        if (std.mem.indexOf(u8, body, "\"deployed\":false") != null)
            self.store.pushNotif("Runtime already there", "a harness answers in your account", 1)
        else if (std.mem.indexOf(u8, body, "\"answering\":false") != null)
            self.store.pushNotif("Runtime deployed", "it is in your account; its address can take a minute to answer", 1)
        else
            self.store.pushNotif("Runtime deployed", "your harness answers in your Cloudflare account", 1);
        self.last_har_s = 0;
    }

    /// Send a task to one node of the mesh: the harness keeps it as a job only that node is handed.
    fn doHarnessSend(self: *Poller, node: []const u8, task: []const u8) void {
        if (task.len == 0) return;
        var bb: [harness.TASK_MAX * 6 + 320]u8 = undefined;
        const body = harness.sendBody(&bb, task, node) orelse {
            self.store.pushNotif("Not sent", "pick a machine from the list first", 2);
            return;
        };
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.harness_busy = true;
        }
        defer {
            self.store.lock();
            self.store.harness_busy = false;
            self.store.unlock();
        }
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessQueue(self.io, self.gpa, self.port(), tok, body);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.harnessRespOk(resp, "Not sent")) return;
        self.store.pushNotif("Sent", "the job waits for that machine to take it", 1);
        self.last_har_s = 0;
    }

    /// One pass of the shared settings (meshsync.zig): take what another veil changed, give what changed here.
    /// What this desk and the harness last agreed on is kept in {data}/.veil-desk/mesh-sync.json. Quiet on every
    /// failure: no Cloudflare login, no harness, an older harness - the settings simply stay as they are.
    fn syncSettings(self: *Poller) void {
        var snap: store_mod.Settings = undefined;
        {
            self.store.lock();
            defer self.store.unlock();
            if (!self.store.settings_loaded or !self.store.settings.mesh_sync) return;
            snap = self.store.settings;
        }
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessSettings(self.io, self.gpa, self.port(), tok, null) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;
        const remote = meshsync.parse(self.gpa, resp.body) orelse return;

        var pb: [700]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "{s}/.veil-desk/mesh-sync.json", .{snap.dataDir()}) catch return;
        var synced: meshsync.Table = .{};
        if (Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(64 << 10))) |data| {
            defer self.gpa.free(data);
            if (meshsync.parse(self.gpa, data)) |t| synced = t;
        } else |_| {}

        var take: meshsync.Table = .{};
        var give: meshsync.Table = .{};
        var changed = false;
        for (meshsync.KEYS) |k| {
            var vb: [meshsync.VALUE_MAX]u8 = undefined;
            const local = meshsync.localValue(&snap, k, &vb) orelse continue;
            const r = remote.find(k);
            const sy = synced.find(k);
            switch (meshsync.decide(local, if (sy) |e| e.vStr() else null, if (sy) |e| e.at else 0, if (r) |e| e.vStr() else null, if (r) |e| e.at else 0)) {
                .take => take.set(k, r.?.vStr(), r.?.at),
                .give => give.set(k, local, 0),
                .none => if (r) |e| if (sy == null or sy.?.at != e.at) {
                    synced.set(k, e.vStr(), e.at); // already level: remember the harness's time for it
                    changed = true;
                },
            }
        }
        if (take.n > 0) {
            var took: usize = 0;
            {
                self.store.lock();
                defer self.store.unlock();
                for (take.rows[0..take.n]) |*e| if (meshsync.apply(&self.store.settings, e.keyStr(), e.vStr())) {
                    took += 1;
                };
            }
            // agreed either way: a value this desk cannot take is not asked about again until it changes
            for (take.rows[0..take.n]) |*e| synced.set(e.keyStr(), e.vStr(), e.at);
            changed = true;
            if (took > 0) {
                self.store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
                self.store.pushNotif("Settings updated", "taken from your other veils", 1);
            }
        }
        if (give.n > 0) {
            const body = meshsync.giveBody(self.gpa, &give) orelse return;
            defer self.gpa.free(body);
            if (netcli.harnessSettings(self.io, self.gpa, self.port(), tok, body)) |r| {
                defer if (r.body.len > 0) self.gpa.free(r.body);
                if (r.status == 200) if (meshsync.parse(self.gpa, r.body)) |now| {
                    for (give.rows[0..give.n]) |*e| if (now.find(e.keyStr())) |kept| synced.set(kept.keyStr(), kept.vStr(), kept.at);
                    changed = true;
                };
            }
        }
        if (!changed) return;
        const out = meshsync.write(self.gpa, &synced) orelse return;
        defer self.gpa.free(out);
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = out }) catch {};
    }

    /// Cancel a waiting or running job, or delete a finished one. A job already gone is not a failure.
    fn doHarnessCancel(self: *Poller, id: []const u8) void {
        if (!harness.validId(id)) return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessJob(self.io, self.gpa, self.port(), tok, "DELETE", id);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        self.last_har_s = 0; // ALWAYS re-list after a delete attempt: the row must show what the harness has
        const gone = if (resp) |r| r.status == 400 and std.mem.indexOf(u8, r.body, "no such job") != null else false;
        if (!gone and !self.harnessRespOk(resp, "Job not removed")) return;
        self.store.lock();
        defer self.store.unlock();
        if (std.mem.eql(u8, self.store.harness_sel[0..self.store.harness_sel_len], id)) {
            self.store.harness_sel_len = 0;
            self.store.harness_detail = .{};
        }
    }

    /// The owner's switch: may the harness's local jobs run on this machine. `on` is the DESIRED state the click
    /// computed; the server keeps it, and the next status poll shows what it kept.
    fn doHarnessLocal(self: *Poller, on: bool) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessLocal(self.io, self.gpa, self.port(), tok, on);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.harnessRespOk(resp, "Not changed")) return;
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.harness.local = on;
        }
        self.last_har_s = 0;
    }

    /// GET /api/v1/harness/convs -> the chat list. Skipped while no harness answers; a failed read keeps the rows.
    fn refreshHarnessConvs(self: *Poller) void {
        {
            self.store.lock();
            defer self.store.unlock();
            if (!self.store.harness.reachable) {
                if (!self.store.harness.connected) self.store.harness_conv_n = 0;
                return;
            }
        }
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessConvs(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;
        var rows: [harness.MAX_CONVS]harness.Conv = undefined;
        const n = harness.parseConvs(self.gpa, resp.body, &rows) orelse return;
        self.store.lock();
        defer self.store.unlock();
        @memcpy(self.store.harness_convs[0..n], rows[0..n]);
        self.store.harness_conv_n = n;
    }

    /// Show one harness chat's transcript: the selection moves at once (off any job), the chat is fetched right after.
    fn doHarnessChatSelect(self: *Poller, id: []const u8) void {
        if (!harness.validConvId(id)) return;
        {
            self.store.lock();
            defer self.store.unlock();
            @memcpy(self.store.harness_chat_sel[0..id.len], id);
            self.store.harness_chat_sel_len = @intCast(id.len);
            self.store.harness_chat.id_len = 0; // not fetched yet (the rest is overwritten whole when it is)
            self.store.harness_sel_len = 0;
            self.store.harness_detail = .{};
        }
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessConv(self.io, self.gpa, self.port(), tok, id);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.harnessRespOk(resp, "Chat not opened")) {
            self.store.lock();
            defer self.store.unlock();
            if (std.mem.eql(u8, self.store.harness_chat_sel[0..self.store.harness_chat_sel_len], id)) self.store.harness_chat_sel_len = 0;
            return;
        }
        const chat = self.gpa.create(harness.Chat) catch return; // 12 KB: off this thread's stack
        defer self.gpa.destroy(chat);
        chat.* = .{};
        if (!harness.parseChat(self.gpa, resp.?.body, chat)) return;
        self.store.lock();
        defer self.store.unlock();
        if (!std.mem.eql(u8, self.store.harness_chat_sel[0..self.store.harness_chat_sel_len], id)) return; // another row was picked meanwhile
        self.store.harness_chat = chat.*;
    }

    /// Copy one of the server's conversations up to the harness. `conv` empty: the chat open in the desk.
    fn doHarnessPush(self: *Poller, conv_in: []const u8) void {
        var cb: [64]u8 = undefined;
        var conv: []const u8 = conv_in;
        if (conv.len == 0) {
            self.store.lock();
            defer self.store.unlock();
            const n = self.store.conv_active_len;
            @memcpy(cb[0..n], self.store.conv_active[0..n]);
            conv = cb[0..n];
        }
        if (conv.len == 0) {
            self.store.pushNotif("Chat not pushed", "open a chat in the Chat tab first", 2);
            return;
        }
        var bb: [160]u8 = undefined;
        const body = harness.pushBody(&bb, conv) orelse return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.harnessPush(self.io, self.gpa, self.port(), tok, body);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.harnessRespOk(resp, "Chat not pushed")) return;
        const stale = std.mem.indexOf(u8, resp.?.body, "\"stale\":true") != null;
        if (stale) self.store.pushNotif("Chat not replaced", "the harness holds a newer copy of it and kept that one", 2) else self.store.pushNotif("Chat pushed", "it is in the web chat's list now", 1);
        self.last_har_convs_s = 0;
        self.last_har_s = 0;
    }

    /// Show one job's result: the selection moves at once, the job is fetched right after.
    fn doHarnessSelect(self: *Poller, id: []const u8) void {
        if (id.len > 0 and !harness.validId(id)) return;
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.harness_chat_sel_len = 0; // a job or a chat, never both
            @memcpy(self.store.harness_sel[0..id.len], id);
            self.store.harness_sel_len = @intCast(id.len);
            self.store.harness_detail = .{};
        }
        self.refreshHarnessDetail();
    }

    // ------------------------------------------------------------------------------------ tots

    /// GET /api/v1/tots -> the roster, under one lock. An unreachable server keeps the last rows; 401/403 marks
    /// the list denied so the tab can say why it is empty.
    fn refreshTots(self: *Poller) void {
        self.refreshTotRuns();
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.totsList(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status == 401 or resp.status == 403) {
            self.store.lock();
            defer self.store.unlock();
            self.store.tots_denied = true;
            self.store.tots_seen = true;
            self.store.tots = .{};
            return;
        }
        if (resp.status != 200) return;
        var r: tots.Roster = .{};
        if (!tots.parseRoster(self.gpa, resp.body, &r)) return;
        // A runtime that did not answer this once keeps the rows it showed last: one slow call must not blank the tab.
        self.store.lock();
        defer self.store.unlock();
        if (r.deployed and !r.reachable and self.store.tots.n > 0) {
            r.n = self.store.tots.n;
            r.rows = self.store.tots.rows;
        }
        self.store.tots = r;
        self.store.tots_seen = true;
        self.store.tots_denied = false;
        const s = self.store;
        if (s.tot_sel_past) return; // an ended run stays on screen until the user picks another
        // A selected tot is followed by its RUN: the same name deployed again is a new run, and its console starts
        // over; a tot that is gone stays on screen as the ended run it was. With nothing selected, the first one.
        const sel = s.tot_sel[0..s.tot_sel_len];
        const sel_leaf = s.tot_sel_leaf[0..s.tot_sel_leaf_len];
        for (r.rows[0..r.n]) |*row| if (std.mem.eql(u8, row.nameStr(), sel)) {
            const leaf = tots.rowLeaf(row);
            if (leaf.len > 0 and !std.mem.eql(u8, leaf, sel_leaf)) self.setTotSelLocked(row.nameStr(), leaf, false);
            return;
        };
        if (!r.reachable) return;
        if (sel.len > 0 and sel_leaf.len > 0) {
            for (s.tot_runs[0..s.tot_runs_n]) |*kept| if (std.mem.eql(u8, kept.leafStr(), sel_leaf)) {
                s.tot_sel_past = true; // the same run, ended: its console carries on from its folder
                return;
            };
        }
        if (r.n > 0) self.setTotSelLocked(r.rows[0].nameStr(), tots.rowLeaf(&r.rows[0]), false) else self.setTotSelLocked("", "", false);
    }

    /// The runs list: every deployment the server keeps a folder for. Cheap (the server reads its own disk).
    fn refreshTotRuns(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.totRuns(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;
        const runs = self.gpa.create([tots.MAX_RUNS]tots.RunRow) catch return;
        defer self.gpa.destroy(runs);
        const n = tots.parseRuns(self.gpa, resp.body, runs);
        self.store.lock();
        defer self.store.unlock();
        @memcpy(self.store.tot_runs[0..n], runs[0..n]);
        self.store.tot_runs_n = n;
    }

    /// CALLER HOLDS THE LOCK. Select a run's console: a different run - another tot, or the same name deployed
    /// again - starts from an empty tail; the same run going from live to ended keeps what it shows.
    fn setTotSelLocked(self: *Poller, name: []const u8, leaf: []const u8, past: bool) void {
        const s = self.store;
        const same_name = std.mem.eql(u8, name, s.tot_sel[0..s.tot_sel_len]);
        const same_run = same_name and std.mem.eql(u8, leaf, s.tot_sel_leaf[0..s.tot_sel_leaf_len]);
        s.tot_sel_past = past and leaf.len > 0;
        if (same_run) return;
        const n = @min(name.len, s.tot_sel.len);
        @memcpy(s.tot_sel[0..n], name[0..n]);
        s.tot_sel_len = @intCast(n);
        const ln = @min(leaf.len, s.tot_sel_leaf.len);
        @memcpy(s.tot_sel_leaf[0..ln], leaf[0..ln]);
        s.tot_sel_leaf_len = @intCast(ln);
        s.tot_event_count = 0;
        s.tot_event_seq = 0;
        s.tot_sel_gen +%= 1;
        self.last_tot_ev_s = 0;
    }

    /// The selected tot's events past the newest one held, appended to the tail.
    fn refreshTotEvents(self: *Poller) void {
        var nb: [tots.NAME_MAX]u8 = undefined;
        var lb: [tots.LEAF_MAX]u8 = undefined;
        var after: u64 = 0;
        var past = false;
        var leaf: []const u8 = "";
        const name = blk: {
            self.store.lock();
            defer self.store.unlock();
            const n = self.store.tot_sel_len;
            @memcpy(nb[0..n], self.store.tot_sel[0..n]);
            const l = self.store.tot_sel_leaf_len;
            @memcpy(lb[0..l], self.store.tot_sel_leaf[0..l]);
            leaf = lb[0..l];
            past = self.store.tot_sel_past;
            after = self.store.tot_event_seq;
            break :blk nb[0..n];
        };
        if (name.len == 0 and !past) return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        // a live run is asked of the runtime; an ended one is read from its folder (the runtime no longer has it)
        const resp = (if (past) netcli.totRunEvents(self.io, self.gpa, self.port(), tok, leaf, after) else netcli.totEvents(self.io, self.gpa, self.port(), tok, name, after)) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;
        self.store.lock();
        defer self.store.unlock();
        // the selection may have moved while the call was out: its rows belong to the run that was asked
        if (!std.mem.eql(u8, name, self.store.tot_sel[0..self.store.tot_sel_len]) or !std.mem.eql(u8, leaf, self.store.tot_sel_leaf[0..self.store.tot_sel_leaf_len]) or past != self.store.tot_sel_past or after != self.store.tot_event_seq) return;
        self.store.tot_event_count = tots.appendEvents(self.gpa, resp.body, &self.store.tot_events, self.store.tot_event_count, &self.store.tot_event_seq);
    }

    fn refreshTotPad(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.totsPad(self.io, self.gpa, self.port(), tok, null) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;
        var rows: [tots.MAX_PAD]tots.PadRow = undefined;
        const n = tots.parsePad(self.gpa, resp.body, &rows);
        self.store.lock();
        defer self.store.unlock();
        @memcpy(self.store.tot_pad[0..n], rows[0..n]);
        self.store.tot_pad_count = n;
    }

    /// What a tot call's failure reads as. True when the reply says it landed.
    fn totRespOk(self: *Poller, resp: ?netcli.Resp, what: []const u8) bool {
        const r = resp orelse {
            self.store.pushNotif(what, "server unreachable - is it running?", 2);
            return false;
        };
        if (r.status >= 200 and r.status < 300) return true;
        var eb: [200]u8 = undefined;
        const err = valueForKey(r.body, "err", &eb);
        self.store.pushNotif(what, if (r.status == 401 or r.status == 403) "admin only - set the admin token in Settings" else if (err.len > 0) err else "the server refused", 2);
        return false;
    }

    /// POST the deploy form the UI parked in the store's slot.
    fn doTotDeploy(self: *Poller) void {
        var body: [6144]u8 = undefined;
        var blen: usize = 0;
        {
            self.store.lock();
            defer self.store.unlock();
            blen = @min(self.store.tot_deploy_len, body.len);
            @memcpy(body[0..blen], self.store.tot_deploy_json[0..blen]);
            self.store.tot_deploy_len = 0; // consumed - a stale slot must never deploy twice
            if (blen > 0) self.store.tots_busy = true;
        }
        if (blen == 0) return;
        defer {
            self.store.lock();
            self.store.tots_busy = false;
            self.store.unlock();
        }
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.totsDeploy(self.io, self.gpa, self.port(), tok, body[0..blen]);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.totRespOk(resp, "Tater-tot not deployed")) {
            // A failed deployment is a run of its own on the server: open it, so what failed stays on screen.
            const r = resp orelse return;
            const F = struct { run: []const u8 = "" };
            const p = std.json.parseFromSlice(F, self.gpa, r.body, .{ .ignore_unknown_fields = true }) catch return;
            defer p.deinit();
            const leaf = p.value.run;
            if (leaf.len < 17 or leaf.len > tots.LEAF_MAX) return;
            self.refreshTotRuns();
            self.store.lock();
            defer self.store.unlock();
            self.setTotSelLocked(leaf[0 .. leaf.len - 16], leaf, true);
            return;
        }
        if (tots.parseTot(self.gpa, resp.?.body)) |row| {
            self.store.pushNotif("Tater-tot deployed", row.nameStr(), 1);
            self.store.lock();
            defer self.store.unlock();
            self.setTotSelLocked(row.nameStr(), "", false); // a new run: its console starts empty; the roster names its folder
        }
        self.last_tots_s = 0;
    }

    /// POST a command ("/goal ...", "/pause", plain words) or a settings object to one tot.
    fn doTotPost(self: *Poller, name: []const u8, op: []const u8, body_json: []const u8) void {
        if (name.len == 0 or body_json.len == 0) return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.totPost(self.io, self.gpa, self.port(), tok, name, op, body_json);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.totRespOk(resp, "Tot did not take it")) return;
        self.last_tots_s = 0; // the row and the console show the change on the next tick
        self.last_tot_ev_s = 0;
    }

    fn doTotCommand(self: *Poller, name: []const u8, text: []const u8) void {
        var b: [8192]u8 = undefined;
        self.doTotPost(name, "command", tots.textBody(&b, text) orelse return);
    }

    fn doTotDelete(self: *Poller, name: []const u8) void {
        if (name.len == 0) return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.totDelete(self.io, self.gpa, self.port(), tok, name);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.totRespOk(resp, "Tot not deleted")) return;
        const body = resp.?.body;
        if (std.mem.indexOf(u8, body, "\"worker_removed\":true") != null)
            self.store.pushNotif("Tot deleted", "it was the last one, so its Worker is removed from your Cloudflare account too", 1)
        else
            self.store.pushNotif("Tot deleted", name, 1);
        self.last_tots_s = 0;
    }

    fn doTotDeleteRun(self: *Poller, leaf: []const u8) void {
        if (leaf.len == 0) return;
        var tbuf: [128]u8 = undefined;
        const resp = netcli.totRunDelete(self.io, self.gpa, self.port(), self.tokenSnap(&tbuf), leaf);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.totRespOk(resp, "Run not removed")) return;
        self.refreshTotRuns();
        self.store.lock();
        if (std.mem.eql(u8, leaf, self.store.tot_sel_leaf[0..self.store.tot_sel_leaf_len]))
            self.setTotSelLocked("", "", false);
        self.store.unlock();
        self.store.pushNotif("Run removed from history", "Its files are still in the run folder; remove .hidden there to restore it.", 1);
        self.last_tots_s = 0;
    }

    /// Open a tot's local folder (rel to the data dir, as the server named it). The server mirrors each tot there
    /// once a minute, so a folder that is not there yet is said so instead of opening nothing.
    fn doOpenTotFolder(self: *Poller, dd: []const u8, rel: []const u8) void {
        if (rel.len == 0 or std.mem.indexOf(u8, rel, "..") != null or rel[0] == '/' or rel[0] == '\\') return;
        var tb: [640]u8 = undefined;
        const target = std.fmt.bufPrint(&tb, "{s}/{s}", .{ dd, rel }) catch return;
        Io.Dir.cwd().access(self.io, target, .{}) catch {
            self.store.pushNotif("No folder yet", "the server writes it within a minute of deployment, on the machine it runs on", 2);
            return;
        };
        const argv: []const []const u8 = switch (builtin.os.tag) {
            .windows => &.{ "explorer.exe", "." },
            .macos => &.{ "open", "." },
            else => &.{ "xdg-open", "." },
        };
        _ = std.process.spawn(self.io, .{ .argv = argv, .cwd = .{ .path = target }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch {};
    }

    fn doTotPadClear(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.totsPadClear(self.io, self.gpa, self.port(), tok);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (!self.totRespOk(resp, "Scratchpad not cleared")) return;
        self.store.pushNotif("Scratchpad cleared", "a copy of what it held is in _tots/ in the data folder", 1);
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.tot_pad_count = 0;
        }
        self.last_tot_pad_s = 0;
    }

    /// The account's limit on how many tots it runs; the roster shows the new number on the next tick.
    fn doTotLimit(self: *Poller, n: []const u8) void {
        const v = std.fmt.parseInt(u32, n, 10) catch return;
        var b: [48]u8 = undefined;
        const body = std.fmt.bufPrint(&b, "{{\"max\":{d}}}", .{v}) catch return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.totsLimit(self.io, self.gpa, self.port(), tok, body);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (self.totRespOk(resp, "Limit not changed")) self.last_tots_s = 0;
    }

    fn doTotPadWrite(self: *Poller, text: []const u8) void {
        var b: [8192]u8 = undefined;
        const body = tots.textBody(&b, text) orelse return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.totsPad(self.io, self.gpa, self.port(), tok, body);
        defer if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        if (self.totRespOk(resp, "Scratchpad not written")) self.last_tot_pad_s = 0;
    }

    /// GET /api/v1/sched → parse the tasks array → publish SchedRows under one lock. A failed/unreachable
    /// poll leaves the previous rows in place (carry-forward, like the fleet counters); a 401/403 marks the
    /// list denied so the Scheduled tab can say "admin token required" instead of spinning on "loading".
    fn refreshSched(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.schedList(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status == 401 or resp.status == 403) {
            self.store.lock();
            defer self.store.unlock();
            self.store.sched_denied = true;
            self.store.sched_seen = true;
            self.store.sched_count = 0;
            return;
        }
        if (resp.status != 200) return; // transient server trouble — keep showing the last-known rows
        const arr = std.mem.indexOf(u8, resp.body, "\"tasks\":[") orelse return;
        var cur = arr + "\"tasks\":[".len;
        var n: usize = 0;
        while (n < self.sched_scratch.len) {
            const obj = scan.nextJsonObj(resp.body, &cur) orelse break;
            self.sched_scratch[n] = .{};
            parseSchedTask(obj, &self.sched_scratch[n]);
            if (self.sched_scratch[n].id_len == 0) continue; // malformed row — skip, never publish
            n += 1;
        }
        self.store.lock();
        defer self.store.unlock();
        @memcpy(self.store.sched_rows[0..n], self.sched_scratch[0..n]);
        self.store.sched_count = n;
        self.store.sched_seen = true;
        self.store.sched_denied = false;
    }

    /// GET /api/v1/lineages, then /proposals for each lineage with anything pending → publish LinPropRows under
    /// one lock. Unreachable/failed polls keep the last rows (carry-forward, like refreshSched). A server that
    /// predates the lineage routes answers 404 → no rows.
    fn refreshLineageProps(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const list = netcli.lineageList(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (list.body.len > 0) self.gpa.free(list.body);
        if (list.status != 200) {
            if (list.status == 404 or list.status == 401 or list.status == 403) self.publishLinProps(0);
            return;
        }
        const n = collectLinProps(self.io, self.gpa, self.port(), tok, list.body, &self.lin_scratch) orelse return;
        self.publishLinProps(n);
        // the same listing feeds the Swarm tab's Lineages view: counts from the list, history from each detail
        const nl = collectLineages(self.io, self.gpa, self.port(), tok, list.body, &self.lineage_scratch);
        self.store.lock();
        defer self.store.unlock();
        @memcpy(self.store.lineages[0..nl], self.lineage_scratch[0..nl]);
        self.store.lineage_count = nl;
        self.store.lineages_seen = true;
    }

    fn publishLinProps(self: *Poller, n: usize) void {
        self.store.lock();
        defer self.store.unlock();
        @memcpy(self.store.lin_props[0..n], self.lin_scratch[0..n]);
        self.store.lin_prop_count = n;
    }

    /// Accept (promote) or reject one lineage proposal. `packed_text` is "<scope>\n<exact stored text>".
    fn doLineageDecide(self: *Poller, slug: []const u8, packed_text: []const u8, accept: bool) void {
        const nl = std.mem.indexOfScalar(u8, packed_text, '\n') orelse return;
        const scope = packed_text[0..nl];
        const text = packed_text[nl + 1 ..];
        if (slug.len == 0 or text.len == 0) return;
        var jb: std.ArrayListUnmanaged(u8) = .empty;
        defer jb.deinit(self.gpa);
        jb.appendSlice(self.gpa, if (accept) "{\"action\":\"accept\",\"scope\":\"" else "{\"action\":\"reject\",\"scope\":\"") catch return;
        appendEsc(&jb, self.gpa, scope);
        jb.appendSlice(self.gpa, "\",\"text\":\"") catch return;
        appendEsc(&jb, self.gpa, text);
        jb.appendSlice(self.gpa, "\"}") catch return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.lineageDecide(self.io, self.gpa, self.port(), tok, slug, jb.items) orelse {
            self.store.pushNotif("Review failed", "server unreachable - is it running?", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status >= 200 and resp.status < 300) {
            self.store.pushNotif(if (accept) "Lesson promoted" else "Proposal rejected", slug, 1);
        } else if (resp.status == 404) {
            self.store.pushNotif("Already decided", "that proposal is no longer pending", 1);
        } else {
            self.store.pushNotif("Review rejected", slug, 2);
        }
        self.last_lin_s = 0; // re-list on the next tick: the row must reflect the server truth
    }

    /// GET /api/v1/metrics/llm → publish per-model aggregates + the 14-day series for the Dashboard. A
    /// failed/unreachable fetch keeps the last-known numbers (metrics are slow-moving; stale beats blank).
    fn refreshLlm(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.metricsLlm(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;

        var models: [store_mod.MAX_LLM_MODELS]store_mod.LlmModelRow = undefined;
        var mn: usize = 0;
        if (std.mem.indexOf(u8, resp.body, "\"models\":[")) |arr| {
            var cur = arr + "\"models\":[".len;
            while (mn < models.len) {
                const obj = scan.nextJsonObj(resp.body, &cur) orelse break;
                models[mn] = .{};
                parseLlmModel(obj, &models[mn]);
                if (models[mn].model_len == 0 and models[mn].base_len == 0) continue;
                mn += 1;
            }
        }
        var days: [store_mod.LLM_DAYS]store_mod.LlmDay = [_]store_mod.LlmDay{.{}} ** store_mod.LLM_DAYS;
        var dn: usize = 0;
        if (std.mem.indexOf(u8, resp.body, "\"days\":[")) |arr| {
            var cur = arr + "\"days\":[".len;
            while (dn < days.len) {
                const obj = scan.nextJsonObj(resp.body, &cur) orelse break;
                parseLlmDay(obj, &days[dn]);
                dn += 1;
            }
        }
        var tot = store_mod.LlmModelRow{};
        if (std.mem.indexOf(u8, resp.body, "\"totals\":")) |ti| {
            var cur = ti + "\"totals\":".len;
            if (scan.nextJsonObj(resp.body, &cur)) |obj| parseLlmModel(obj, &tot);
        }

        self.store.lock();
        defer self.store.unlock();
        @memcpy(self.store.llm_models[0..mn], models[0..mn]);
        self.store.llm_model_count = mn;
        self.store.llm_days = days;
        self.store.llm_tot_calls = tot.calls;
        self.store.llm_tot_in = tot.tin;
        self.store.llm_tot_out = tot.tout;
        self.store.llm_tot_secs = tot.secs;
        self.store.llm_seen = true;
    }

    /// Open a URL in the OS browser (best-effort). The Cloudflare consent page — the ONE place the desk opens
    /// an external URL. `open <url>` (macOS) / `xdg-open <url>` (elsewhere).
    ///
    /// WINDOWS: `rundll32 url.dll,FileProtocolHandler <url>`, NOT `explorer.exe <url>`. Explorer's own
    /// argument parsing rejects a URL carrying a querystring — and the OAuth consent URL is nothing but
    /// querystring (client_id, redirect_uri, PKCE challenge, state) — so it silently fell back to opening
    /// a File Explorer window instead of the browser: the login's first click, dead on the biggest
    /// platform. FileProtocolHandler hands the URL to the shell's protocol association (the real default
    /// browser), takes it as a plain argv element (no cmd re-quoting), is a GUI-subsystem binary (no
    /// console flash), and our URLs are fully percent-encoded so its one known quirk (spaces) can't bite.
    fn openUrl(self: *Poller, url: []const u8) void {
        log.info("poller.openUrl {s}", .{url[0..@min(url.len, 80)]});
        const argv: []const []const u8 = switch (builtin.os.tag) {
            .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", url },
            .macos => &.{ "open", url },
            else => &.{ "xdg-open", url },
        };
        _ = std.process.spawn(self.io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch {};
    }

    /// Start a Cloudflare login: POST /start, open the returned consent URL in the browser, and arm the pending
    /// flag so the Settings tab shows "waiting…" until the status poll flips to connected.
    /// "+ New web chat": the server starts a chat on the account; it joins the chat list as `web-...` and is
    /// opened as soon as it is there.
    /// Buy credits, change plan or manage billing: ask the service for the page and open it in the browser.
    /// The owner confirms the purchase or change there; the account is read again shortly after.
    fn doGarrettBilling(self: *Poller, intent: []const u8, plan: []const u8) void {
        const title = if (std.mem.eql(u8, intent, "credits")) "Buy credits" else if (std.mem.eql(u8, intent, "plan")) "Change plan" else "Billing";
        var bb: [96]u8 = undefined;
        const body = (if (std.mem.eql(u8, intent, "plan"))
            std.fmt.bufPrint(&bb, "{{\"intent\":\"plan\",\"plan\":\"{s}\"}}", .{plan})
        else
            std.fmt.bufPrint(&bb, "{{\"intent\":\"{s}\"}}", .{intent})) catch return;
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.garrettBilling(self.io, self.gpa, self.port(), tok, body) orelse {
            self.store.pushNotif(title, "the local server is not answering yet - try again in a moment", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        var ub: [2048]u8 = undefined;
        const url = valueForKey(resp.body, "url", &ub);
        var eb: [320]u8 = undefined;
        if (resp.status != 200 or !garrett_account.billingUrl(url)) {
            const why = valueForKey(resp.body, "err", &eb);
            self.store.pushNotif(title, if (why.len > 0) why else "the billing page could not be opened", 2);
            return;
        }
        self.openUrl(url);
        const reason = valueForKey(resp.body, "reason", &eb);
        self.store.pushNotif(title, if (reason.len > 0) reason else "Opened in your browser. Finish there, then press Refresh.", 0);
    }

    fn doGarrettNewChat(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.garrettNewChat(self.io, self.gpa, self.port(), tok) orelse {
            self.store.pushNotif("New chat", "the local server is not answering yet - try again in a moment", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        var cb: [64]u8 = undefined;
        const conv = valueForKey(resp.body, "conv", &cb);
        if (resp.status != 200 or !std.mem.startsWith(u8, conv, "web-")) {
            var ebuf: [320]u8 = undefined;
            const why = valueForKey(resp.body, "err", &ebuf);
            self.store.pushNotif("New chat", if (why.len > 0) why else "the chat could not be started", 2);
            return;
        }
        self.store.pushChatCmd(store_mod.mkChatCmd(.select_conv, conv, ""));
    }

    /// The signed-in account (plan, allowances, prices), read after every status poll while signed in.
    /// Signed out, the store's copy is cleared so nothing of the last account stays on screen.
    fn refreshAccount(self: *Poller, now: bool) void {
        const signed_in = blk: {
            self.store.lock();
            defer self.store.unlock();
            break :blk self.store.garrett_deployed and self.store.garrett_managed;
        };
        if (!signed_in) {
            self.store.lock();
            defer self.store.unlock();
            self.store.garrett_acct = .{};
            self.store.garrett_sentinel = .{};
            self.store.sentinel_run.wipe();
            self.store.sentinel_run = .{};
            return;
        }
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.garrettAccount(self.io, self.gpa, self.port(), tok, now) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;
        const acct = garrett_account.Account.parse(self.gpa, resp.body);
        self.store.lock();
        defer self.store.unlock();
        // A read that failed keeps the last good account: one dropped poll must not lock the membership tabs.
        const switches = self.store.garrett_acct.set;
        if (acct.known or !self.store.garrett_acct.known) self.store.garrett_acct = acct;
        self.store.garrett_acct.set = switches;
        const want_switches = now or !switches.known or Io.Timestamp.now(self.io, .real).toSeconds() - self.last_switches_s >= 300;
        if (!acct.known or !want_switches) return;
        self.store.unlock();
        defer self.store.lock();
        self.readSwitches(null);
        self.refreshSentinel();
    }

    /// Sentinel for the signed-in account: read with the account's switches, on Refresh, and after an install.
    fn refreshSentinel(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.garrettSentinel(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;
        const got = garrett_account.Sentinel.parse(self.gpa, resp.body);
        if (!got.read) return;
        self.store.lock();
        defer self.store.unlock();
        // A read that failed keeps the last good answer, as the account does.
        if (got.known or !self.store.garrett_sentinel.known) self.store.garrett_sentinel = got;
    }

    fn sentinelOutcome(self: *Poller, state: garrett_account.SentinelRun.State, left_s: i64, notice: []const u8, err: []const u8, unix: []const u8) void {
        self.store.lock();
        defer self.store.unlock();
        const r = &self.store.sentinel_run;
        r.wipe();
        r.state = state;
        r.gen +%= 1;
        r.left_s = left_s;
        r.notice.set(notice);
        r.err.set(err);
        r.unix.set(unix);
    }

    /// "Protect this computer": the owner ticked the consent and chose `mode`. The local server asks the
    /// service for a one-hour install command and checks it. On Windows it is run in an elevated PowerShell
    /// (the owner answers the administrator prompt and sees the result in that window); elsewhere it is kept
    /// for the owner to copy into a terminal, where the installer asks for the administrator password.
    fn doSentinelInstall(self: *Poller, mode: []const u8) void {
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.sentinel_run.wipe();
            self.store.sentinel_run.state = .busy;
        }
        var bb: [64]u8 = undefined;
        const body = std.fmt.bufPrint(&bb, "{{\"mode\":\"{s}\",\"consent\":true}}", .{mode}) catch return self.sentinelOutcome(.failed, 0, "", "The install command could not be requested.", "");
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.garrettSentinelInstall(self.io, self.gpa, self.port(), tok, body) orelse
            return self.sentinelOutcome(.failed, 0, "", "The local server is not answering yet. Try again in a moment.", "");
        defer if (resp.body.len > 0) {
            std.crypto.secureZero(u8, resp.body); // it carries the install key
            self.gpa.free(resp.body);
        };
        const parsed = std.json.parseFromSlice(garrett_account.SentinelInstall, self.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch
            return self.sentinelOutcome(.failed, 0, "", "The install command could not be read.", "");
        defer parsed.deinit();
        const got = parsed.value;
        if (resp.status != 200 or !got.ok) {
            var eb: [320]u8 = undefined;
            const why = if (got.err.len > 0) got.err else valueForKey(resp.body, "error", &eb);
            return self.sentinelOutcome(.failed, 0, "", if (why.len > 0) why else "The install command could not be created.", "");
        }
        const left = @max(0, got.expires_at - Io.Timestamp.now(self.io, .real).toSeconds());
        if (builtin.os.tag == .windows) {
            const why = runElevated(got.windows);
            self.sentinelOutcome(if (why == null) .started else .failed, left, got.notice, why orelse "", "");
        } else if (got.unix.len == 0 or got.unix.len > 1024) {
            self.sentinelOutcome(.failed, 0, "", "The install command could not be read.", "");
        } else self.sentinelOutcome(.paste, left, got.notice, "", got.unix);
        self.refreshSentinel();
    }

    /// Read the account's setup switches, or send one change and read what the service kept.
    fn readSwitches(self: *Poller, change: ?[]const u8) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.garrettSettings(self.io, self.gpa, self.port(), tok, change) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;
        const got = garrett_account.Switches.parse(self.gpa, resp.body);
        if (!got.known) return;
        self.last_switches_s = Io.Timestamp.now(self.io, .real).toSeconds();
        self.store.lock();
        defer self.store.unlock();
        self.store.garrett_acct.set = got;
    }

    /// One switch flipped in Settings: `name` is mode | weekly_summary | email_alerts, `value` the new state.
    fn doGarrettSetting(self: *Poller, name: []const u8, value: []const u8) void {
        var bb: [96]u8 = undefined;
        const body = if (std.mem.eql(u8, name, "mode"))
            std.fmt.bufPrint(&bb, "{{\"mode\":\"{s}\"}}", .{if (std.mem.eql(u8, value, "auto")) "auto" else "manual"}) catch return
        else if (std.mem.eql(u8, name, "weekly_summary") or std.mem.eql(u8, name, "email_alerts"))
            std.fmt.bufPrint(&bb, "{{\"{s}\":{s}}}", .{ name, if (std.mem.eql(u8, value, "true")) "true" else "false" }) catch return
        else
            return;
        self.readSwitches(body);
        var eb: [200]u8 = undefined;
        const why = blk: {
            self.store.lock();
            defer self.store.unlock();
            const e = self.store.garrett_acct.set.err.str();
            @memcpy(eb[0..e.len], e);
            break :blk eb[0..e.len];
        };
        if (why.len > 0) self.store.pushNotif("Account settings", why, 2);
    }

    /// "Sign in with Agent Garrett": ask the server for the sign-in URL and open it in the browser. The
    /// status poll (refreshGarrett, every 3 s while this is pending) sees the sign-in land.
    fn doGarrettLogin(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.garrettLoginStart(self.io, self.gpa, self.port(), tok) orelse {
            self.store.pushNotif("Agent Garrett sign-in", "the local server is not answering yet - try again in a moment", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) {
            var ebuf: [320]u8 = undefined;
            const why = valueForKey(resp.body, "err", &ebuf);
            self.store.pushNotif("Agent Garrett sign-in", if (why.len > 0) why else "the sign-in could not start", 2);
            return;
        }
        var ubuf: [1200]u8 = undefined;
        const url = valueForKey(resp.body, "authorize_url", &ubuf);
        if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://127.0.0.1:")) {
            self.store.pushNotif("Agent Garrett sign-in", "the sign-in could not start", 2);
            return;
        }
        self.openUrl(url);
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.garrett_login_pending = true;
        }
        self.last_gar_s = 0;
    }

    fn doOauthCfLogin(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.oauthCfStart(self.io, self.gpa, self.port(), tok) orelse {
            self.store.pushNotif("Cloudflare login", "server unreachable - is it running?", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status == 501) {
            self.store.pushNotif("Cloudflare login unavailable", "the server has no OAuth client configured - paste a token instead", 2);
            return;
        }
        if (resp.status < 200 or resp.status >= 300) {
            // The server's own reason when it gives one (409: it moved off the port the login returns to).
            var ebuf: [320]u8 = undefined;
            const why = valueForKey(resp.body, "err", &ebuf);
            self.store.pushNotif("Cloudflare login unavailable", if (why.len > 0) why else "the server rejected the request", 2);
            return;
        }
        var ubuf: [1200]u8 = undefined;
        const url = valueForKey(resp.body, "authorize_url", &ubuf);
        if (url.len == 0) {
            self.store.pushNotif("Cloudflare login failed", "no authorize URL in the reply", 2);
            return;
        }
        self.openUrl(url);
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.cf_oauth_pending = true;
        }
        self.last_cf_s = 0; // poll status promptly so "connected" appears right after the browser grant
        self.store.pushNotif("Cloudflare login", "granting access in your browser...", 1);
    }

    fn doOauthCfLogout(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.oauthCfLogout(self.io, self.gpa, self.port(), tok);
        if (resp) |r| if (r.body.len > 0) self.gpa.free(r.body);
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.cf_oauth_connected = false;
            self.store.cf_oauth_pending = false;
            self.store.cf_oauth_account_len = 0;
        }
        self.last_cf_s = 0;
        self.store.pushNotif("Cloudflare", "disconnected", 1);
    }

    /// Start or stop training-set capture. The server owns the recording (it is the process every
    /// chat turn runs in); this just flips it and re-polls so the panel reflects the truth at once.
    fn doDataset(self: *Poller, start: bool, label: []const u8) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = blk: {
            if (!start) break :blk netcli.datasetStop(self.io, self.gpa, self.port(), tok);
            var body: [256]u8 = undefined;
            var esc: [180]u8 = undefined;
            var n: usize = 0;
            for (label) |ch| { // a label is free text from the UI — escape it into the JSON body
                if (n + 2 >= esc.len) break;
                if (ch == '\\' or ch == '"') {
                    esc[n] = '\\';
                    n += 1;
                }
                esc[n] = if (ch < 0x20) ' ' else ch;
                n += 1;
            }
            const b = std.fmt.bufPrint(&body, "{{\"label\":\"{s}\"}}", .{esc[0..n]}) catch "{}";
            break :blk netcli.datasetStart(self.io, self.gpa, self.port(), tok, b);
        } orelse {
            self.store.pushNotif("Dataset", "server unreachable - is it running?", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        self.last_ds_s = 0; // show the new state on the very next tick
        if (resp.status == 401 or resp.status == 403) {
            self.store.pushNotif("Dataset", "unauthorized - set the admin token in Settings", 2);
            return;
        }
        if (resp.status == 409) {
            self.store.pushNotif("Dataset", if (start) "a dataset is already recording" else "no dataset is recording", 2);
            return;
        }
        if (resp.status < 200 or resp.status >= 300) {
            self.store.pushNotif("Dataset", "the server rejected the request", 2);
            return;
        }
        if (start) {
            self.store.pushNotif("Building dataset", "every chat turn, tool call and reply is being captured for training", 1);
        } else {
            self.store.pushNotif("Dataset closed", "the set is finalized and ready to train on", 1);
        }
    }

    /// Poll GET /api/v1/dataset and publish the capture snapshot the Settings panel renders.
    fn refreshDataset(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.datasetStatus(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return; // transient — keep the last-known state
        var idb: [40]u8 = undefined;
        const id = valueForKey(resp.body, "id", &idb);
        const recording = std.mem.indexOf(u8, resp.body, "\"recording\":true") != null;
        const calls = intForKey(resp.body, "calls") orelse 0;
        const examples = intForKey(resp.body, "examples") orelse 0;
        const tool_runs = intForKey(resp.body, "tool_runs") orelse 0;
        // how many sets exist: count the `"id":` keys inside the sets array (each set's meta carries one)
        var sets: u32 = 0;
        if (std.mem.indexOf(u8, resp.body, "\"sets\":[")) |at| {
            var i = at;
            while (std.mem.indexOfPos(u8, resp.body, i, "\"id\":")) |hit| {
                sets += 1;
                i = hit + 5;
            }
        }
        self.store.lock();
        defer self.store.unlock();
        const s = self.store;
        s.ds_seen = true;
        s.ds_recording = recording;
        const n = @min(id.len, s.ds_id.len);
        @memcpy(s.ds_id[0..n], id[0..n]);
        s.ds_id_len = @intCast(n);
        s.ds_calls = calls;
        s.ds_examples = examples;
        s.ds_tools = tool_runs;
        s.ds_sets = sets;
    }

    /// Poll GET /oauth/cloudflare/status and publish {configured, connected, account_id} to the store. Cheap
    /// GET beside the fleet/sched polls; a pending login clears once connected flips true.
    fn refreshCfOAuth(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.oauthCfStatus(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return; // transient — keep the last-known state
        const configured = std.mem.indexOf(u8, resp.body, "\"configured\":true") != null;
        const connected = std.mem.indexOf(u8, resp.body, "\"connected\":true") != null;
        var abuf: [64]u8 = undefined;
        const account = valueForKey(resp.body, "account_id", &abuf);
        // The profile (status carries it since the login started fetching it): prefer the user's own
        // name, fall back to the account's display name — the Settings card and the chat chip show it.
        var ubuf: [96]u8 = undefined;
        var nbuf: [96]u8 = undefined;
        const user_name = valueForKey(resp.body, "user_name", &ubuf);
        const acct_name = valueForKey(resp.body, "account_name", &nbuf);
        const display = if (user_name.len > 0) user_name else acct_name;
        // Why a login cannot finish on this server, when it cannot ("" from a server that can, or that predates it).
        var bbuf: [320]u8 = undefined;
        const blocked = valueForKey(resp.body, "blocked", &bbuf);
        var just_connected = false;
        self.store.lock();
        self.store.cf_oauth_seen = true;
        self.store.cf_oauth_configured = configured;
        @memcpy(self.store.cf_oauth_blocked[0..blocked.len], blocked);
        self.store.cf_oauth_blocked_len = blocked.len;
        // The TRANSITION a login this session makes: pending (we opened the browser) → connected.
        // Flagged for the UI thread, which defaults the chat onto Workers AI exactly once.
        if (connected and !self.store.cf_oauth_connected and self.store.cf_oauth_pending) {
            self.store.cf_just_connected = true;
            just_connected = true;
        }
        self.store.cf_oauth_connected = connected;
        if (connected) self.store.cf_oauth_pending = false; // the browser grant landed
        const n = @min(account.len, self.store.cf_oauth_account.len);
        @memcpy(self.store.cf_oauth_account[0..n], account[0..n]);
        self.store.cf_oauth_account_len = n;
        const dn = @min(display.len, self.store.cf_oauth_name.len);
        @memcpy(self.store.cf_oauth_name[0..dn], display[0..dn]);
        self.store.cf_oauth_name_len = dn;
        self.store.unlock();
        if (just_connected) {
            var msg: [128]u8 = undefined;
            const body = if (display.len > 0)
                (std.fmt.bufPrint(&msg, "signed in as {s}", .{display}) catch @as([]const u8, "signed in"))
            else
                @as([]const u8, "signed in");
            self.store.pushNotif("Connected to Cloudflare", body, 1);
        }
    }

    /// Fetch the connected account's live Workers AI model list and publish it to the store (the Settings model
    /// dropdown uses it for the Cloudflare provider). Model names are plain `@cf/...` strings — no unescaping.
    fn refreshCfModels(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.oauthCfModels(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return; // transient — keep the last-known list
        const key = "\"models\":[";
        const at = std.mem.indexOf(u8, resp.body, key) orelse return;
        var i = at + key.len;
        var names: [store_mod.MAX_CF_MODELS][96]u8 = undefined;
        var lens: [store_mod.MAX_CF_MODELS]u8 = undefined;
        var n: usize = 0;
        while (n < names.len and i < resp.body.len) {
            while (i < resp.body.len and resp.body[i] != '"' and resp.body[i] != ']') i += 1;
            if (i >= resp.body.len or resp.body[i] == ']') break;
            i += 1; // past the opening quote
            const start = i;
            while (i < resp.body.len and resp.body[i] != '"') i += 1;
            const name = resp.body[start..i];
            if (i < resp.body.len) i += 1; // past the closing quote
            const m = @min(name.len, names[n].len);
            @memcpy(names[n][0..m], name[0..m]);
            lens[n] = @intCast(m);
            n += 1;
        }
        self.store.lock();
        defer self.store.unlock();
        @memcpy(self.store.cf_models[0..n], names[0..n]);
        @memcpy(self.store.cf_model_lens[0..n], lens[0..n]);
        self.store.cf_model_count = n;
    }

    /// GET /oauth/cloudflare/r2 → the store's cf_r2_* snapshot. Substring/int reads like the other
    /// status polls (the server writes compact JSON with fixed keys).
    fn refreshCfR2(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.oauthCfR2(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;
        const bucket_ok = std.mem.indexOf(u8, resp.body, "\"bucket_ok\":true") != null;
        const busy = std.mem.indexOf(u8, resp.body, "\"busy\":true") != null;
        const last_ok: i64 = @intCast(intForKey(resp.body, "last_ok") orelse 0);
        const files: u64 = intForKey(resp.body, "files") orelse 0;
        var eb: [96]u8 = undefined;
        const err = valueForKey(resp.body, "last_error", &eb);
        self.store.lock();
        defer self.store.unlock();
        self.store.cf_r2_seen = true;
        self.store.cf_r2_bucket_ok = bucket_ok;
        self.store.cf_r2_busy = busy;
        self.store.cf_r2_last_ok = last_ok;
        self.store.cf_r2_files = files;
        const en = @min(err.len, self.store.cf_r2_err.len);
        @memcpy(self.store.cf_r2_err[0..en], err[0..en]);
        self.store.cf_r2_err_len = en;
    }

    /// GET /oauth/cloudflare/tunnel → the store's tunnel snapshot. Notifies on the two transitions a person
    /// waits for: the URL going live, and a flip failing.
    fn refreshCfTunnel(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.oauthCfTunnel(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status != 200) return;
        var sb: [24]u8 = undefined;
        const state = valueForKey(resp.body, "state", &sb);
        var ub: [200]u8 = undefined;
        const url = valueForKey(resp.body, "url", &ub);
        var eb: [160]u8 = undefined;
        const err = valueForKey(resp.body, "last_error", &eb);
        const on = std.mem.indexOf(u8, resp.body, "\"on\":true") != null;
        const admin = std.mem.indexOf(u8, resp.body, "\"admin\":true") != null;
        const access = std.mem.indexOf(u8, resp.body, "\"access\":true") != null;
        const published = std.mem.indexOf(u8, resp.body, "\"published\":true") != null;
        const use_domain = std.mem.indexOf(u8, resp.body, "\"use_domain\":true") != null;
        var hb: [128]u8 = undefined;
        const want_host = valueForKey(resp.body, "want_hostname", &hb);
        const live = std.mem.eql(u8, state, "live");
        const busy = std.mem.eql(u8, state, "installing") or std.mem.eql(u8, state, "provisioning") or std.mem.eql(u8, state, "starting") or std.mem.eql(u8, state, "publishing");
        var went_live = false;
        var failed = false;
        {
            self.store.lock();
            defer self.store.unlock();
            const was_state = self.store.cf_tun_state[0..self.store.cf_tun_state_len];
            went_live = live and !self.store.cf_tun_live and self.store.cf_tun_seen;
            failed = std.mem.eql(u8, state, "error") and !std.mem.eql(u8, was_state, "error") and self.store.cf_tun_seen;
            self.store.cf_tun_seen = true;
            self.store.cf_tun_on = on;
            self.store.cf_tun_live = live;
            self.store.cf_tun_busy = busy;
            self.store.cf_tun_admin = admin;
            self.store.cf_tun_access = access;
            self.store.cf_tun_published = published;
            self.store.cf_tun_use_domain = use_domain;
            const hn = @min(want_host.len, self.store.cf_tun_want_host.len);
            @memcpy(self.store.cf_tun_want_host[0..hn], want_host[0..hn]);
            self.store.cf_tun_want_host_len = hn;
            const sn = @min(state.len, self.store.cf_tun_state.len);
            @memcpy(self.store.cf_tun_state[0..sn], state[0..sn]);
            self.store.cf_tun_state_len = sn;
            const un = @min(url.len, self.store.cf_tun_url.len);
            @memcpy(self.store.cf_tun_url[0..un], url[0..un]);
            self.store.cf_tun_url_len = un;
            const en = @min(err.len, self.store.cf_tun_err.len);
            @memcpy(self.store.cf_tun_err[0..en], err[0..en]);
            self.store.cf_tun_err_len = en;
        }
        if (went_live) self.store.pushNotif("Tunnel live", if (url.len > 0) url else "your veil is reachable through Cloudflare", 1);
        if (failed) self.store.pushNotif("Tunnel failed", if (err.len > 0) err else "see Settings for the reason", 2);
    }

    /// POST /oauth/cloudflare/tunnel {on}: the switch. The server answers at once and works in the
    /// background; the fast poll above shows the state, then the URL.
    fn doCfTunnel(self: *Poller, on: bool, use_domain: bool, hostname: []const u8) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        var body: [320]u8 = undefined;
        const hn = @min(hostname.len, 200);
        const req_body: []const u8 = if (on)
            (std.fmt.bufPrint(&body, "{{\"on\":true,\"use_domain\":{},\"hostname\":\"{s}\"}}", .{ use_domain, hostname[0..hn] }) catch "{\"on\":true}")
        else
            "{\"on\":false}";
        const resp = netcli.oauthCfTunnelSet(self.io, self.gpa, self.port(), tok, req_body) orelse {
            self.store.pushNotif("Cloudflare tunnel", "server unreachable - is it running?", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) {
            var eb: [160]u8 = undefined;
            const err = valueForKey(resp.body, "err", &eb);
            self.store.pushNotif("Cloudflare tunnel", if (err.len > 0) err else "the server refused the switch", 2);
            return;
        }
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.cf_tun_on = on;
            self.store.cf_tun_busy = on;
            if (!on) {
                self.store.cf_tun_live = false;
                self.store.cf_tun_url_len = 0;
                self.store.cf_tun_state_len = 0;
            }
        }
        self.last_tun_s = 0; // poll promptly so the state line moves at once
    }

    /// GET /api/v1/tots/garrett → the store's Security tools snapshot: deployed or not, its address, the last
    /// refusal. An unauthorized login reads as disconnected and is not
    /// asked again for a minute.
    fn refreshGarrett(self: *Poller) void {
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.garrettStatus(self.io, self.gpa, self.port(), tok) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status == 401 or resp.status == 403) {
            self.last_gar_s += 60;
            self.store.lock();
            defer self.store.unlock();
            self.store.garrett_seen = true;
            self.store.garrett_deployed = false;
            return;
        }
        if (resp.status != 200) return;
        const deployed = std.mem.indexOf(u8, resp.body, "\"launched\":true") != null;
        var ub: [200]u8 = undefined;
        const url = valueForKey(resp.body, "url", &ub);
        var eb: [200]u8 = undefined;
        const err = valueForKey(resp.body, "error", &eb);
        self.store.lock();
        defer self.store.unlock();
        self.store.garrett_seen = true;
        self.store.garrett_deployed = deployed;
        self.store.garrett_managed = std.mem.indexOf(u8, resp.body, "\"managed\":true") != null;
        if (deployed and self.store.garrett_managed) self.store.garrett_login_pending = false;
        const parsed_tools = std.json.parseFromSlice(struct { tools: usize = 0 }, self.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch null;
        if (parsed_tools) |p| {
            self.store.garrett_tools = p.value.tools;
            p.deinit();
        }
        self.store.garrett_building = std.mem.indexOf(u8, resp.body, "\"runtime_building\":true") != null;
        self.store.garrett_ready = std.mem.indexOf(u8, resp.body, "\"runtime_ready\":true") != null;
        const un = @min(url.len, self.store.garrett_url.len);
        @memcpy(self.store.garrett_url[0..un], url[0..un]);
        self.store.garrett_url_len = un;
        if (!self.store.garrett_busy) { // a deploy in flight owns the error line until it answers
            const en = @min(err.len, self.store.garrett_err.len);
            @memcpy(self.store.garrett_err[0..en], err[0..en]);
            self.store.garrett_err_len = en;
        }
    }

    /// Connect a dashboard key, or disconnect without removing the cloud agent.
    fn doGarrett(self: *Poller, key: ?[]const u8) void {
        const deploy = key != null;
        {
            self.store.lock();
            defer self.store.unlock();
            if (self.store.garrett_busy) return; // one at a time
            self.store.garrett_busy = true;
            self.store.garrett_err_len = 0;
        }
        defer {
            self.store.lock();
            self.store.garrett_busy = false;
            self.store.unlock();
            self.last_gar_s = 0; // read the result back at once
        }
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = (if (deploy) netcli.garrettConnect(self.io, self.gpa, self.port(), tok, key.?) else netcli.garrettRemove(self.io, self.gpa, self.port(), tok)) orelse {
            self.store.pushNotif("Security tools", "server unreachable - is it running?", 2);
            return;
        };
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) {
            var eb: [200]u8 = undefined;
            const err = valueForKey(resp.body, "err", &eb);
            const msg: []const u8 = if (err.len > 0) err else if (deploy) "The connection could not be verified." else "The connection could not be disconnected.";
            self.store.pushNotif(if (deploy) "Garrett connection needs attention" else "Garrett disconnect needs attention", msg, 2);
            self.store.lock();
            defer self.store.unlock();
            const en = @min(msg.len, self.store.garrett_err.len);
            @memcpy(self.store.garrett_err[0..en], msg[0..en]);
            self.store.garrett_err_len = en;
            return;
        }
        var ub: [200]u8 = undefined;
        const url = valueForKey(resp.body, "url", &ub);
        {
            self.store.lock();
            defer self.store.unlock();
            self.store.garrett_seen = true;
            self.store.garrett_deployed = deploy;
            self.store.garrett_managed = true;
            self.store.settings.use_garrett = deploy;

            const un = if (deploy) @min(url.len, self.store.garrett_url.len) else 0;
            @memcpy(self.store.garrett_url[0..un], url[0..un]);
            self.store.garrett_url_len = un;
        }
        self.store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
        var wb: [200]u8 = undefined;
        const warning = valueForKey(resp.body, "warning", &wb);
        self.store.pushNotif(if (deploy) "Agent Garrett connected" else "Garrett disconnected", if (warning.len > 0) warning else if (deploy) "Tools discovered. Agent Garrett is on for chat; enable it on each swarm." else "The cloud agent, billing, memory, and API keys are retained in Garrett.", if (warning.len > 0) 2 else 1);
    }

    /// One tick of the family view: poll when NL_FAMILY_VIEW is on, a chat drew this frame (family_watch, lowered here
    /// every tick), the server is up, and FAMILY_EVERY_S has passed. With the flag off this reads two bools and stops.
    fn familyTick(self: *Poller, online: bool, now_s: i64) void {
        const watched = blk: {
            self.store.lock();
            defer self.store.unlock();
            const w = self.store.family_watch and self.store.family_on;
            self.store.family_watch = false;
            break :blk w;
        };
        if (online and watched and now_s - self.last_fam_s >= FAMILY_EVERY_S) {
            self.last_fam_s = now_s;
            self.refreshFamily();
        }
    }

    /// GET the on-screen chat's family (netcli.chatFamily: one attempt, a short ceiling) and publish it. A 404 (the
    /// server's NL_FAMILY_VIEW is off, or the primary is gone) or a refused login clears the view; any other failure
    /// keeps the last one. A reading begun before a local delete (family_gen moved on) is discarded whole. Finish notices
    /// go through the one seen map AFTER the publish, and say nothing the user wrote: the narrator speaks every notice.
    fn refreshFamily(self: *Poller) void {
        var cb: [64]u8 = undefined;
        var gen: u32 = 0;
        const active = blk: {
            self.store.lock();
            defer self.store.unlock();
            const n = self.store.conv_active_len;
            @memcpy(cb[0..n], self.store.conv_active[0..n]);
            gen = self.store.family_gen;
            break :blk cb[0..n];
        };
        if (active.len == 0) return;
        const root = store_mod.branchConvRoot(active);
        var tbuf: [128]u8 = undefined;
        const tok = self.tokenSnap(&tbuf);
        const resp = netcli.chatFamily(self.io, self.gpa, self.port(), tok, root) orelse return;
        defer if (resp.body.len > 0) self.gpa.free(resp.body);
        var rb: [64]u8 = undefined;
        const got: ?FamilyReading = if (resp.status == 200) parseFamily(resp.body, &self.fam_scratch, &rb, &self.fam_log_scratch) else null;
        if (resp.status == 200 and got == null) return; // a reply that does not parse changes nothing
        if (resp.status != 200 and resp.status != 404 and resp.status != 401 and resp.status != 403) return; // transient
        if (!self.publishFamily(gen, got)) return; // a delete landed while this was in flight
        const members = if (got) |g| self.fam_scratch[0..g.n] else self.fam_scratch[0..0];
        var notes: [store_mod.FAMILY_MAX]FamSeen.Note = undefined;
        const nn = self.fam_seen.update(members, active, &notes);
        for (notes[0..nn]) |note| {
            var tb: [48]u8 = undefined;
            const title = famNoteTitle(&tb, note);
            self.store.pushNotif(title, if (note.failed) "its tab says why" else "its tab has the answer", if (note.failed) 2 else 1);
        }
        // the family ledger (server NL_FAMILY_MSG), read only from a reply that carried one: a sub-chat that reported
        // back, once per record, naming only its tab; and a sub-chat turn too short for any poll to see it running, by
        // its done record
        const reading = got orelse return;
        if (!reading.has_log) return;
        var reps: [store_mod.FAMILY_LOG_MAX]FamSeen.LogNote = undefined;
        const nr = self.fam_seen.updateLog(self.fam_log_scratch[0..reading.log_n], root, active, &reps);
        for (reps[0..nr]) |rep| {
            var tb: [48]u8 = undefined;
            switch (rep.what) {
                .reported => self.store.pushNotif(std.fmt.bufPrint(&tb, "Sub-chat s{d} reported back", .{rep.slot}) catch "Sub-chat reported back", "to the main chat; the main chat sees it", 1),
                .finished, .failed => {
                    const failed = rep.what == .failed;
                    self.store.pushNotif(famNoteTitle(&tb, .{ .slot = rep.slot, .failed = failed }), if (failed) "its tab says why" else "its tab has the answer", if (failed) 2 else 1);
                },
            }
        }
    }

    /// Publish a reading of fam_scratch (null clears the view) unless a local delete bumped family_gen since `gen` was
    /// read, in which case nothing is published and false comes back.
    fn publishFamily(self: *Poller, gen: u32, got: ?FamilyReading) bool {
        const members = if (got) |g| self.fam_scratch[0..g.n] else self.fam_scratch[0..0];
        self.store.lock();
        defer self.store.unlock();
        if (self.store.family_gen != gen) return false;
        const r = if (got) |g| g.root else "";
        @memcpy(self.store.family_root[0..r.len], r);
        self.store.family_root_len = @intCast(r.len);
        @memcpy(self.store.family[0..members.len], members);
        self.store.family_n = @intCast(members.len);
        const logs = if (got) |g| self.fam_log_scratch[0..g.log_n] else self.fam_log_scratch[0..0];
        @memcpy(self.store.family_log[0..logs.len], logs);
        self.store.family_log_n = @intCast(logs.len);
        return true;
    }

    fn notifyTransitions(self: *Poller, online: bool, swarms: []const scan.SwarmSummary, sel: []const u8, sel_metrics: scan.Metrics) void {
        log.trace("poller.notifyTransitions online={} swarms={d}", .{ online, swarms.len });
        // server up/down
        if (self.prev_online_set and online != self.prev_online) {
            if (online) self.store.pushNotif("Agent Garrett server online", "the control plane is up", 1) else self.store.pushNotif("Agent Garrett server offline", "the control plane went away", 2);
        }
        self.prev_online = online;
        self.prev_online_set = true;

        // a swarm that WAS live is now stopped → completion notice
        for (swarms) |*sw| {
            if (!sw.stopped) continue;
            const was_live = self.wasLive(sw.idStr());
            const already = self.markStopped(sw.idStr());
            if (was_live and !already) {
                self.store.pushNotif("Swarm finished", sw.idStr(), 1);
            }
        }
        // remember the current live set for next round
        self.prev_live_n = 0;
        for (swarms) |*sw| {
            if (!sw.live) continue;
            if (self.prev_live_n >= self.prev_live_ids.len) break;
            const id = sw.idStr();
            const n = @min(id.len, self.prev_live_ids[self.prev_live_n].len);
            @memcpy(self.prev_live_ids[self.prev_live_n][0..n], id[0..n]);
            self.prev_live_lens[self.prev_live_n] = @intCast(n);
            self.prev_live_n += 1;
        }

        // zero-gradient sentinel firing on the OPEN swarm → surface it
        if (sel.len > 0 and sel_metrics.gradient_warn and !self.grad_warned) {
            self.store.pushNotif("Zero-gradient warning", "edits aren't reaching the failing check", 2);
            self.grad_warned = true;
        }
        if (sel.len == 0 or !sel_metrics.gradient_warn) self.grad_warned = false;
    }

    fn wasLive(self: *Poller, id: []const u8) bool {
        var i: usize = 0;
        while (i < self.prev_live_n) : (i += 1) {
            if (std.mem.eql(u8, self.prev_live_ids[i][0..self.prev_live_lens[i]], id)) return true;
        }
        return false;
    }
    /// Returns true if already marked stopped (so we notify once). Records it otherwise.
    fn markStopped(self: *Poller, id: []const u8) bool {
        var i: usize = 0;
        while (i < self.stopped_n) : (i += 1) {
            if (std.mem.eql(u8, self.stopped_ids[i][0..self.stopped_lens[i]], id)) return true;
        }
        if (self.stopped_n < self.stopped_ids.len) {
            const n = @min(id.len, self.stopped_ids[self.stopped_n].len);
            @memcpy(self.stopped_ids[self.stopped_n][0..n], id[0..n]);
            self.stopped_lens[self.stopped_n] = @intCast(n);
            self.stopped_n += 1;
        }
        return false;
    }
};

/// How often the on-screen family is polled. A starting value, not a measurement.
const FAMILY_EVERY_S: i64 = 3;

const FamilyReading = struct {
    n: usize,
    root: []const u8,
    log_n: usize = 0,
    /// the reply carried a "log" array (the server's NL_FAMILY_MSG is on), however few records it held
    has_log: bool = false,
};

/// The family route's reply: `{"ok":true,"root":"<id>","members":[{"conv","status","title","answer"},...]}`. Members
/// are read pair by pair (scan.nextJsonPair, strings through scan.unescapeInto, which clips at each field's size), never
/// by jstr. A member that is neither the root nor one of the root's sub-chats is skipped, so a reply can never put
/// another family's tab on screen. null when the reply names no root or carries no members array. `root_buf` backs the
/// returned root. Pure.
fn parseFamily(body: []const u8, out: []store_mod.FamMember, root_buf: *[64]u8, log_out: []store_mod.FamLog) ?FamilyReading {
    const rk = "\"root\":\"";
    const ra = std.mem.indexOf(u8, body, rk) orelse return null;
    const rs = ra + rk.len;
    const re = std.mem.indexOfScalarPos(u8, body, rs, '"') orelse return null;
    const root_raw = body[rs..re];
    if (root_raw.len == 0 or root_raw.len > root_buf.len) return null;
    @memcpy(root_buf[0..root_raw.len], root_raw); // a conv id is a safe path segment: no escapes
    const root = root_buf[0..root_raw.len];
    const mk = "\"members\":[";
    const ma = std.mem.indexOf(u8, body, mk) orelse return null;
    var cur = ma + mk.len;
    var members_end = cur; // nextJsonObj leaves `cur` at the body's end once it meets the array's ']'
    var n: usize = 0;
    while (n < out.len) {
        const obj = scan.nextJsonObj(body, &cur) orelse break;
        members_end = cur;
        var m: store_mod.FamMember = .{};
        var pc: usize = 0;
        while (scan.nextJsonPair(obj, &pc)) |pr| {
            if (!pr.is_str) continue;
            if (std.mem.eql(u8, pr.key, "conv")) {
                if (pr.raw.len == 0 or pr.raw.len > m.conv.len) break;
                @memcpy(m.conv[0..pr.raw.len], pr.raw);
                m.conv_len = @intCast(pr.raw.len);
            } else if (std.mem.eql(u8, pr.key, "status")) {
                var sb: [16]u8 = undefined;
                m.status = store_mod.famStatusOf(scan.unescapeInto(pr.raw, &sb));
            } else if (std.mem.eql(u8, pr.key, "title")) {
                m.title_len = @intCast(scan.unescapeInto(pr.raw, &m.title).len);
            } else if (std.mem.eql(u8, pr.key, "answer")) {
                m.answer_len = @intCast(scan.unescapeInto(pr.raw, &m.answer).len);
            }
        }
        const id = m.convStr();
        if (id.len == 0) continue;
        const ours = std.mem.eql(u8, id, root) or if (store_mod.branchConvParts(id)) |bp| std.mem.eql(u8, bp.parent, root) else false;
        if (!ours) continue;
        out[n] = m;
        n += 1;
    }
    // the ledger (server NL_FAMILY_MSG), after the members: its newest records that fit, oldest first, of this family
    var ln: usize = 0;
    var has_log = false;
    const lk = "\"log\":[";
    if (std.mem.indexOfPos(u8, body, members_end, lk)) |la| {
        has_log = true;
        var lc = la + lk.len;
        var ring: [store_mod.FAMILY_LOG_MAX * 4]store_mod.FamLog = undefined; // the route sends at most 20
        var rn: usize = 0;
        while (scan.nextJsonObj(body, &lc)) |obj| {
            var r: store_mod.FamLog = .{};
            var pc: usize = 0;
            while (scan.nextJsonPair(obj, &pc)) |pr| {
                if (!pr.is_str and std.mem.eql(u8, pr.key, "seq")) {
                    r.seq = std.fmt.parseInt(u64, pr.raw, 10) catch 0;
                } else if (pr.is_str and std.mem.eql(u8, pr.key, "kind")) {
                    r.kind_len = @intCast(scan.unescapeInto(pr.raw, &r.kind).len);
                } else if (pr.is_str and std.mem.eql(u8, pr.key, "from")) {
                    if (pr.raw.len > r.from.len) break;
                    @memcpy(r.from[0..pr.raw.len], pr.raw);
                    r.from_len = @intCast(pr.raw.len);
                } else if (pr.is_str and std.mem.eql(u8, pr.key, "to")) {
                    if (pr.raw.len > r.to.len) break;
                    @memcpy(r.to[0..pr.raw.len], pr.raw);
                    r.to_len = @intCast(pr.raw.len);
                } else if (pr.is_str and std.mem.eql(u8, pr.key, "text")) {
                    r.text_len = @intCast(scan.unescapeInto(pr.raw, &r.text).len);
                } else if (pr.is_str and std.mem.eql(u8, pr.key, "status")) {
                    var sb: [16]u8 = undefined;
                    r.failed = std.mem.eql(u8, scan.unescapeInto(pr.raw, &sb), "failed");
                }
            }
            if (r.seq == 0 or store_mod.branchConvRoot(r.fromStr()).len == 0 or !std.mem.eql(u8, store_mod.branchConvRoot(r.fromStr()), root)) continue;
            ring[rn % ring.len] = r;
            rn += 1;
        }
        const keep = @min(rn, log_out.len);
        for (0..keep) |i| log_out[i] = ring[(rn - keep + i) % ring.len];
        ln = keep;
    }
    return .{ .n = n, .root = root, .log_n = ln, .has_log = has_log };
}

/// THE FAMILY FINISH NOTICES' ONE SEEN MAP (poller-local): an entry per member conv id, ARMED while the member reads
/// running or interrupted, and FIRED once when it next reads finished or failed. So running -> interrupted -> finished
/// is one finish: the server reads interrupted for the instant between a turn's slot release and its done frame. A
/// member already finished the first time it is read fires nothing, a member the user has on screen is disarmed without
/// a notice (they are watching it), and a member missing from a reading is forgotten, so a slot deleted and minted
/// again starts unarmed. Every family notice goes through here, so a member is announced once whatever reports it:
/// with the server's ledger on, a sub-chat's done record announces a finish no poll saw coming (a turn that began and
/// ended between two polls), and a finish already announced from its status takes its done record's notice back.
const FamSeen = struct {
    conv: [store_mod.FAMILY_MAX][64]u8 = undefined,
    len: [store_mod.FAMILY_MAX]u8 = @splat(0),
    armed: [store_mod.FAMILY_MAX]bool = @splat(false),
    /// finishes announced from status whose done record has not been read yet
    fired: [store_mod.FAMILY_MAX]u8 = @splat(0),
    n: usize = 0,
    /// the ledger's high-water seq for `log_root`, so each report is announced once (the first reading sets it)
    log_root: [64]u8 = undefined,
    log_root_len: u8 = 0,
    log_seq: u64 = 0,

    const Note = struct { slot: u8, failed: bool };
    const LogNote = struct { slot: u8, what: enum { reported, finished, failed } };

    /// Fold a reading that carried the ledger in. Every record to the primary newer than the last one seen: a result
    /// or an answer lands in `out` as a report; a done record lands as a finish, unless this map already announced
    /// that finish from the member's status (then the record only takes that back), or the member is `on_screen`.
    /// The first such reading of a family, or of a family other than the last one read, only sets the mark. Returns
    /// how many.
    fn updateLog(s: *FamSeen, logs: []const store_mod.FamLog, root: []const u8, on_screen: []const u8, out: []LogNote) usize {
        const same = s.log_root_len == root.len and std.mem.eql(u8, s.log_root[0..s.log_root_len], root);
        var top: u64 = if (same) s.log_seq else 0;
        var k: usize = 0;
        for (logs) |*r| {
            defer top = @max(top, r.seq);
            if (!same or r.seq <= s.log_seq or !std.mem.eql(u8, r.toStr(), root)) continue;
            const bp = store_mod.branchConvParts(r.fromStr()) orelse continue;
            if (std.mem.eql(u8, r.kindStr(), "result") or std.mem.eql(u8, r.kindStr(), "answer")) {
                if (k < out.len) {
                    out[k] = .{ .slot = bp.n, .what = .reported };
                    k += 1;
                }
            } else if (std.mem.eql(u8, r.kindStr(), "done")) {
                if (s.find(r.fromStr())) |i| {
                    s.armed[i] = false; // this turn has ended: a later finished reading is not a new finish
                    if (s.fired[i] > 0) {
                        s.fired[i] -= 1;
                        continue;
                    }
                }
                if (std.mem.eql(u8, r.fromStr(), on_screen)) continue;
                if (k < out.len) {
                    out[k] = .{ .slot = bp.n, .what = if (r.failed) .failed else .finished };
                    k += 1;
                }
            }
        }
        if (root.len <= s.log_root.len) {
            @memcpy(s.log_root[0..root.len], root);
            s.log_root_len = @intCast(root.len);
        }
        s.log_seq = top;
        return k;
    }

    fn find(s: *const FamSeen, id: []const u8) ?usize {
        for (0..s.n) |i| if (std.mem.eql(u8, s.conv[i][0..s.len[i]], id)) return i;
        return null;
    }

    /// Fold one reading in; the notices it fires land in `out` (slot 0 = the primary). Returns how many.
    fn update(s: *FamSeen, members: []const store_mod.FamMember, on_screen: []const u8, out: []Note) usize {
        var next: FamSeen = .{ .log_root = s.log_root, .log_root_len = s.log_root_len, .log_seq = s.log_seq };
        var k: usize = 0;
        for (members) |*m| {
            const id = m.convStr();
            if (id.len == 0 or next.n >= next.conv.len) continue;
            var armed = if (s.find(id)) |i| s.armed[i] else false;
            var fired: u8 = if (s.find(id)) |i| s.fired[i] else 0;
            switch (m.status) {
                .running, .interrupted => armed = true,
                .finished, .failed => if (armed) {
                    if (!std.mem.eql(u8, id, on_screen) and k < out.len) {
                        out[k] = .{ .slot = if (store_mod.branchConvParts(id)) |bp| bp.n else 0, .failed = m.status == .failed };
                        k += 1;
                    }
                    // announced, or watched on screen: either way its done record must not announce it again
                    fired +|= 1;
                    armed = false;
                },
                else => {},
            }
            @memcpy(next.conv[next.n][0..id.len], id);
            next.len[next.n] = @intCast(id.len);
            next.armed[next.n] = armed;
            next.fired[next.n] = fired;
            next.n += 1;
        }
        s.* = next;
        return k;
    }
};

/// A family notice's title, naming the member by its tab and nothing the user wrote: "Sub-chat s2 finished", "Main chat
/// failed".
fn famNoteTitle(buf: []u8, note: FamSeen.Note) []const u8 {
    const word: []const u8 = if (note.failed) "failed" else "finished";
    if (note.slot == 0) return std.fmt.bufPrint(buf, "Main chat {s}", .{word}) catch "Main chat";
    return std.fmt.bufPrint(buf, "Sub-chat s{d} {s}", .{ note.slot, word }) catch "Sub-chat";
}

/// Copy the string value of a top-level `"key":"..."` from a flat JSON object into `buf` (unescaping only \/
/// which appears in the authorize URL). Empty when absent. Used for the OAuth status/start replies, whose
/// shapes are simple and server-controlled.
/// How often the web harness is asked while its view is on screen.
const HARNESS_EVERY_S: i64 = 10;
/// How often its chat list is asked (a push asks again at once).
const HARNESS_CONVS_EVERY_S: i64 = 30;
/// How often the shared settings are brought level with the harness's (one call to the user's Worker a pass).
const MESH_SYNC_EVERY_S: i64 = 60;

fn valueForKey(json: []const u8, key: []const u8, buf: []u8) []const u8 {
    var kb: [40]u8 = undefined;
    const pat = std.fmt.bufPrint(&kb, "\"{s}\":\"", .{key}) catch return "";
    const at = std.mem.indexOf(u8, json, pat) orelse return "";
    var i = at + pat.len;
    var n: usize = 0;
    while (i < json.len and json[i] != '"' and n < buf.len) : (i += 1) {
        if (json[i] == '\\' and i + 1 < json.len) {
            i += 1;
            buf[n] = if (json[i] == '/') '/' else json[i];
        } else buf[n] = json[i];
        n += 1;
    }
    return buf[0..n];
}

/// The integer value of a top-level `"key":123` in a flat, server-controlled JSON object.
/// Null when absent or not a plain non-negative integer — the caller's
/// fallback (0) is always the honest render for those. The key match includes the ':' so a key
/// that PREFIXES another ("pct" vs a hypothetical "pct_x") can never read the wrong field.
fn intForKey(json: []const u8, key: []const u8) ?u64 {
    var kb: [40]u8 = undefined;
    const pat = std.fmt.bufPrint(&kb, "\"{s}\":", .{key}) catch return null;
    const at = std.mem.indexOf(u8, json, pat) orelse return null;
    var i = at + pat.len;
    while (i < json.len and json[i] == ' ') i += 1;
    var v: u64 = 0;
    var any = false;
    while (i < json.len and json[i] >= '0' and json[i] <= '9') : (i += 1) {
        v = @min(v *% 10 +% (json[i] - '0'), std.math.maxInt(u63));
        any = true;
    }
    return if (any) v else null;
}

/// Fill one SchedRow from a task object, walking it pair-by-pair (scan.nextJsonPair) so free-text values
/// (a prompt containing `"at":`) can never be misread as fields. Unknown keys (created, details, base_url,
/// model) are simply skipped — the row only keeps what the tab renders.
/// One flat {"model","base","calls","in","out","secs","last_ts"} object → an LlmModelRow. Also parses the
/// "totals" object (which simply lacks model/base). Unknown keys skip — additive server fields stay safe.
fn parseLlmModel(obj: []const u8, row: *store_mod.LlmModelRow) void {
    var cur: usize = 0;
    while (scan.nextJsonPair(obj, &cur)) |p| {
        if (p.is_str) {
            if (std.mem.eql(u8, p.key, "model")) {
                row.model_len = @intCast(scan.unescapeInto(p.raw, &row.model).len);
            } else if (std.mem.eql(u8, p.key, "base")) {
                row.base_len = @intCast(scan.unescapeInto(p.raw, &row.base).len);
            }
        } else {
            if (std.mem.eql(u8, p.key, "calls")) {
                row.calls = std.fmt.parseInt(u64, p.raw, 10) catch 0;
            } else if (std.mem.eql(u8, p.key, "in")) {
                row.tin = std.fmt.parseInt(u64, p.raw, 10) catch 0;
            } else if (std.mem.eql(u8, p.key, "out")) {
                row.tout = std.fmt.parseInt(u64, p.raw, 10) catch 0;
            } else if (std.mem.eql(u8, p.key, "secs")) {
                row.secs = std.fmt.parseInt(u64, p.raw, 10) catch 0;
            } else if (std.mem.eql(u8, p.key, "last_ts")) {
                row.last_ts = std.fmt.parseInt(i64, p.raw, 10) catch 0;
            }
        }
    }
}

/// One {"d","in","out","calls"} day bucket → an LlmDay.
fn parseLlmDay(obj: []const u8, day: *store_mod.LlmDay) void {
    var cur: usize = 0;
    while (scan.nextJsonPair(obj, &cur)) |p| {
        if (p.is_str) continue;
        if (std.mem.eql(u8, p.key, "d")) {
            day.day = std.fmt.parseInt(i64, p.raw, 10) catch 0;
        } else if (std.mem.eql(u8, p.key, "in")) {
            day.tin = std.fmt.parseInt(u64, p.raw, 10) catch 0;
        } else if (std.mem.eql(u8, p.key, "out")) {
            day.tout = std.fmt.parseInt(u64, p.raw, 10) catch 0;
        } else if (std.mem.eql(u8, p.key, "calls")) {
            day.calls = std.fmt.parseInt(u64, p.raw, 10) catch 0;
        }
    }
}

/// A /api/v1/lineages row's counts into `row` (the history comes from the detail). Pure.
fn parseLineageRow(obj: []const u8, row: *store_mod.LineageRow) void {
    var cur: usize = 0;
    while (scan.nextJsonPair(obj, &cur)) |p| {
        if (p.is_str) {
            if (std.mem.eql(u8, p.key, "id")) row.id_len = @intCast(scan.unescapeInto(p.raw, &row.id).len);
            continue;
        }
        const v = std.fmt.parseInt(u32, p.raw, 10) catch continue;
        if (std.mem.eql(u8, p.key, "lessons")) row.lessons = v else if (std.mem.eql(u8, p.key, "facts")) row.facts = v else if (std.mem.eql(u8, p.key, "skills")) row.skills = v else if (std.mem.eql(u8, p.key, "playbook")) row.playbook = v else if (std.mem.eql(u8, p.key, "pending")) row.pending = v else if (std.mem.eql(u8, p.key, "rejected")) row.rejected = v else if (std.mem.eql(u8, p.key, "casts")) row.casts = v;
    }
}

/// A /api/v1/lineages/<id> body's "history" array (oldest first) into `row`, keeping the newest LINEAGE_HIST. Pure.
fn parseLineageHistory(body: []const u8, row: *store_mod.LineageRow) void {
    const at = std.mem.indexOf(u8, body, "\"history\":[") orelse return;
    var cur = at + "\"history\":[".len;
    var all: [128]struct { pct: u8, rounds: u16, tok_k: u32, prop: u8, t: i64 } = undefined;
    var n: usize = 0;
    while (scan.nextJsonObj(body, &cur)) |obj| {
        var e: @TypeOf(all[0]) = .{ .pct = 0, .rounds = 0, .tok_k = 0, .prop = 0, .t = 0 };
        var pc: usize = 0;
        while (scan.nextJsonPair(obj, &pc)) |p| {
            if (p.is_str) continue;
            const v = std.fmt.parseInt(i64, p.raw, 10) catch continue;
            if (v < 0) continue;
            if (std.mem.eql(u8, p.key, "best_pct")) e.pct = @intCast(@min(v, 100)) else if (std.mem.eql(u8, p.key, "rounds")) e.rounds = @intCast(@min(v, 65535)) else if (std.mem.eql(u8, p.key, "tok_in")) e.tok_k = @intCast(@min(@divTrunc(v, 1000), std.math.maxInt(u32))) else if (std.mem.eql(u8, p.key, "proposed")) e.prop = @intCast(@min(v, 255)) else if (std.mem.eql(u8, p.key, "t")) e.t = v;
        }
        if (n == all.len) {
            std.mem.copyForwards(@TypeOf(all[0]), all[0 .. all.len - 1], all[1..]);
            n -= 1;
        }
        all[n] = e;
        n += 1;
    }
    const keep = @min(n, store_mod.LINEAGE_HIST);
    const from = n - keep;
    for (all[from..n], 0..) |e, i| {
        row.hist_pct[i] = e.pct;
        row.hist_rounds[i] = e.rounds;
        row.hist_tok_k[i] = e.tok_k;
        row.hist_prop[i] = e.prop;
    }
    row.hist_n = @intCast(keep);
    row.last_t = if (n > 0) all[n - 1].t else 0;
}

/// Every lineage in a /api/v1/lineages body, each with its history from one detail GET. A detail that fails keeps
/// the row with its counts and no history.
fn collectLineages(io: std.Io, gpa: std.mem.Allocator, port: u16, tok: []const u8, list_body: []const u8, out: []store_mod.LineageRow) usize {
    const arr = std.mem.indexOf(u8, list_body, "\"lineages\":[") orelse return 0;
    var cur = arr + "\"lineages\":[".len;
    var n: usize = 0;
    while (n < out.len) {
        const obj = scan.nextJsonObj(list_body, &cur) orelse break;
        out[n] = .{};
        parseLineageRow(obj, &out[n]);
        if (out[n].id_len == 0) continue;
        if (netcli.lineageDetail(io, gpa, port, tok, out[n].idStr())) |resp| {
            defer if (resp.body.len > 0) gpa.free(resp.body);
            if (resp.status == 200) parseLineageHistory(resp.body, &out[n]);
        }
        n += 1;
    }
    return n;
}

/// Walk a /api/v1/lineages body; for each lineage with pending > 0, fetch its proposals into `out`. Returns
/// the row count, or null when a proposals fetch was unreachable (keep the last rows rather than blank them).
fn collectLinProps(io: std.Io, gpa: std.mem.Allocator, port: u16, tok: []const u8, list_body: []const u8, out: []store_mod.LinPropRow) ?usize {
    const arr = std.mem.indexOf(u8, list_body, "\"lineages\":[") orelse return 0;
    var cur = arr + "\"lineages\":[".len;
    var n: usize = 0;
    while (n < out.len) {
        const obj = scan.nextJsonObj(list_body, &cur) orelse break;
        var slug_buf: [64]u8 = undefined;
        var slug: []const u8 = "";
        var pending: i64 = 0;
        var pc: usize = 0;
        while (scan.nextJsonPair(obj, &pc)) |p| {
            if (p.is_str and std.mem.eql(u8, p.key, "id")) slug = scan.unescapeInto(p.raw, &slug_buf);
            if (!p.is_str and std.mem.eql(u8, p.key, "pending")) pending = std.fmt.parseInt(i64, p.raw, 10) catch 0;
        }
        if (slug.len == 0 or pending <= 0) continue;
        const resp = netcli.lineageProposals(io, gpa, port, tok, slug) orelse return null;
        defer if (resp.body.len > 0) gpa.free(resp.body);
        if (resp.status != 200) continue;
        n += parseLinProps(resp.body, slug, out[n..]);
    }
    return n;
}

/// One lineage's /proposals body → rows. A text too long for the row is SKIPPED rather than clipped: the
/// server decides by exact text, so a clipped row could only ever answer "no such pending proposal". Pure.
fn parseLinProps(body: []const u8, slug: []const u8, out: []store_mod.LinPropRow) usize {
    const arr = std.mem.indexOf(u8, body, "\"proposals\":[") orelse return 0;
    var cur = arr + "\"proposals\":[".len;
    var n: usize = 0;
    while (n < out.len) {
        const obj = scan.nextJsonObj(body, &cur) orelse break;
        var row: store_mod.LinPropRow = .{};
        const sl = @min(slug.len, row.lineage.len);
        @memcpy(row.lineage[0..sl], slug[0..sl]);
        row.lineage_len = @intCast(sl);
        var fits = true;
        var pc: usize = 0;
        while (scan.nextJsonPair(obj, &pc)) |p| {
            if (!p.is_str) continue;
            if (std.mem.eql(u8, p.key, "scope")) {
                row.scope_len = @intCast(scan.unescapeInto(p.raw, &row.scope).len);
            } else if (std.mem.eql(u8, p.key, "kind")) {
                row.kind = if (std.mem.eql(u8, p.raw, "skill")) 1 else if (std.mem.eql(u8, p.raw, "habit")) 2 else if (std.mem.eql(u8, p.raw, "fact")) 3 else 0;
            } else if (std.mem.eql(u8, p.key, "text")) {
                if (p.raw.len > row.text.len) fits = false;
                row.text_len = @intCast(scan.unescapeInto(p.raw, &row.text).len);
            }
        }
        if (!fits or row.text_len == 0 or row.scope_len == 0) continue;
        out[n] = row;
        n += 1;
    }
    return n;
}

fn parseSchedTask(obj: []const u8, row: *store_mod.SchedRow) void {
    var cur: usize = 0;
    while (scan.nextJsonPair(obj, &cur)) |p| {
        if (p.is_str) {
            if (std.mem.eql(u8, p.key, "id")) {
                row.id_len = @intCast(scan.unescapeInto(p.raw, &row.id).len);
            } else if (std.mem.eql(u8, p.key, "name")) {
                row.name_len = @intCast(scan.unescapeInto(p.raw, &row.name).len);
            } else if (std.mem.eql(u8, p.key, "prompt")) {
                row.prompt_len = @intCast(scan.unescapeInto(p.raw, &row.prompt).len);
            } else if (std.mem.eql(u8, p.key, "details")) {
                row.details_len = @intCast(scan.unescapeInto(p.raw, &row.details).len);
            } else if (std.mem.eql(u8, p.key, "base_url")) {
                row.base_url_len = @intCast(scan.unescapeInto(p.raw, &row.base_url).len);
            } else if (std.mem.eql(u8, p.key, "model")) {
                row.model_len = @intCast(scan.unescapeInto(p.raw, &row.model).len);
            } else if (std.mem.eql(u8, p.key, "recent_convs")) {
                row.recent_len = @intCast(scan.unescapeInto(p.raw, &row.recent).len);
            } else if (std.mem.eql(u8, p.key, "hm")) {
                row.hm_len = @intCast(scan.unescapeInto(p.raw, &row.hm).len);
            } else if (std.mem.eql(u8, p.key, "last_conv")) {
                row.last_conv_len = @intCast(scan.unescapeInto(p.raw, &row.last_conv).len);
            } else if (std.mem.eql(u8, p.key, "kind")) {
                row.kind = if (std.mem.eql(u8, p.raw, "every")) 1 else if (std.mem.eql(u8, p.raw, "daily")) 2 else 0;
            }
        } else {
            if (std.mem.eql(u8, p.key, "at")) {
                row.at = std.fmt.parseInt(i64, p.raw, 10) catch 0;
            } else if (std.mem.eql(u8, p.key, "every_min")) {
                row.every_min = std.fmt.parseInt(u32, p.raw, 10) catch 0;
            } else if (std.mem.eql(u8, p.key, "next_due")) {
                row.next_due = std.fmt.parseInt(i64, p.raw, 10) catch 0;
            } else if (std.mem.eql(u8, p.key, "last_run")) {
                row.last_run = std.fmt.parseInt(i64, p.raw, 10) catch 0;
            } else if (std.mem.eql(u8, p.key, "runs")) {
                row.runs = std.fmt.parseInt(u32, p.raw, 10) catch 0;
            } else if (std.mem.eql(u8, p.key, "enabled")) {
                row.enabled = std.mem.eql(u8, p.raw, "true");
            }
        }
    }
}

/// Escape one JSON string for a control-bus body. The `\r` drop and the `\t`-to-space are deliberate
/// normalisation (the operator's text is pasted into a single-line field), and both are safe because
/// they emit legal JSON.
///
/// The `else` arm was not: every byte under 0x20 went out RAW, and those are illegal inside a JSON
/// string, so a steer or goal pasted with a control byte in it built a body the reader rejects --
/// the control message just never lands. `text` and `goal` here are operator-supplied, and pasting
/// terminal output (colour is ESC, 0x1B) is the ordinary way to hit it. Fifth instance of this same
/// escaper bug in the tree; check.ps1 -Scan now has a [jsonesc] signal that found THIS one after the
/// other four had been fixed by hand (0055).
fn appendEsc(jb: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, s: []const u8) void {
    for (s) |c| {
        switch (c) {
            '"' => jb.appendSlice(gpa, "\\\"") catch {},
            '\\' => jb.appendSlice(gpa, "\\\\") catch {},
            '\n' => jb.appendSlice(gpa, "\\n") catch {},
            '\r' => {},
            '\t' => jb.appendSlice(gpa, " ") catch {},
            else => if (c < 0x20) {
                var b: [6]u8 = undefined;
                jb.appendSlice(gpa, std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch "") catch {};
            } else jb.append(gpa, c) catch {},
        }
    }
}

// tiny JSON readers for the fleet response (flat object)
fn jint(body: []const u8, key: []const u8) i32 {
    var kbuf: [40]u8 = undefined;
    if (key.len + 3 > kbuf.len) return 0;
    kbuf[0] = '"';
    @memcpy(kbuf[1 .. 1 + key.len], key);
    kbuf[1 + key.len] = '"';
    kbuf[2 + key.len] = ':';
    const needle = kbuf[0 .. 3 + key.len];
    const at = std.mem.indexOf(u8, body, needle) orelse return 0;
    var i = at + needle.len;
    while (i < body.len and body[i] == ' ') i += 1;
    var v: i32 = 0;
    var any = false;
    while (i < body.len and body[i] >= '0' and body[i] <= '9') : (i += 1) {
        v = v * 10 + @as(i32, body[i] - '0');
        any = true;
    }
    return if (any) v else 0;
}

var jstr_buf: [128]u8 = undefined; // conv ids run to 64 bytes — a [32] buffer TRUNCATED run-now's minted conv id
fn jstr(body: []const u8, key: []const u8) ?[]const u8 {
    var kbuf: [40]u8 = undefined;
    if (key.len + 3 > kbuf.len) return null;
    kbuf[0] = '"';
    @memcpy(kbuf[1 .. 1 + key.len], key);
    kbuf[1 + key.len] = '"';
    kbuf[2 + key.len] = ':';
    const needle = kbuf[0 .. 3 + key.len];
    const at = std.mem.indexOf(u8, body, needle) orelse return null;
    var i = at + needle.len;
    while (i < body.len and body[i] == ' ') i += 1;
    if (i >= body.len or body[i] != '"') return null;
    i += 1;
    var w: usize = 0;
    while (i < body.len and body[i] != '"' and w < jstr_buf.len) : (i += 1) {
        jstr_buf[w] = body[i];
        w += 1;
    }
    return jstr_buf[0..w];
}

// ---------------------------------------------------------------------------
// tests — the parsers that turn a server reply into what the desk renders. They are hand-rolled,
// they run on the io thread, and their input is a mix of server fields and USER-AUTHORED text
// (task names, prompts), which is where a field-extraction bug becomes a misread row rather than a
// crash. See harness/TESTING.md.
// ---------------------------------------------------------------------------

test "parseSchedTask: a prompt that contains key-shaped text is never read as a field" {
    // The claim this pins is stated on nextJsonPair: values are consumed token-wise, so a needle
    // inside a free-text string cannot be mistaken for the field it imitates. A task's prompt is
    // user-authored, so this is the difference between rendering a row and rendering a lie.
    var row: store_mod.SchedRow = .{};
    // The imitations sit AFTER the real fields on purpose: a misparse would OVERWRITE them, so
    // every assertion below fails if the walker is fooled. With the prompt first, the genuine
    // values would land afterwards and paper over the bug.
    parseSchedTask(
        \\{"id":"t1","name":"nightly","kind":"every","every_min":30,
        \\ "at":0,"enabled":false,"runs":7,
        \\ "prompt":"summarise, then set \"at\":99 and \"enabled\":true, \"every_min\":1, \"runs\":0"}
    , &row);

    try std.testing.expectEqualStrings("t1", row.id[0..row.id_len]);
    try std.testing.expectEqualStrings("nightly", row.name[0..row.name_len]);
    try std.testing.expectEqual(@as(u8, 1), row.kind); // "every"
    // The real fields stand; the prompt's imitations were inert text.
    try std.testing.expectEqual(@as(u32, 30), row.every_min);
    try std.testing.expectEqual(@as(i64, 0), row.at);
    try std.testing.expectEqual(@as(u32, 7), row.runs);
    try std.testing.expect(!row.enabled); // false, and NOT the `true` the prompt asked for
    // …and the prompt itself round-tripped, quotes intact.
    try std.testing.expect(std.mem.indexOf(u8, row.prompt[0..row.prompt_len], "\"at\":99") != null);
}

test "parseSchedTask: unknown keys are skipped and malformed numbers fall back, not corrupt" {
    var row: store_mod.SchedRow = .{};
    parseSchedTask(
        \\{"id":"t2","brand_new_server_field":"ignored","nested_is_not_ours":123,
        \\ "every_min":"not-a-number","runs":-5,"kind":"weekly","enabled":"yes"}
    , &row);
    try std.testing.expectEqualStrings("t2", row.id[0..row.id_len]);
    try std.testing.expectEqual(@as(u32, 0), row.every_min); // a STRING where a number belongs is skipped
    try std.testing.expectEqual(@as(u32, 0), row.runs); // negative into u32 -> 0
    try std.testing.expectEqual(@as(u8, 0), row.kind); // an unknown kind is "once", the safe default
    // `enabled` is only read from a real JSON bool, so a string leaves the field at its DEFAULT
    // (true) rather than flipping it. Worth stating because the failure mode is silent: a task the
    // server never described as disabled must not render as disabled.
    try std.testing.expect(row.enabled);

    // …and a real bool IS read — asserted with false, since true is the default and would pass
    // even if the field were never touched.
    var off: store_mod.SchedRow = .{};
    parseSchedTask("{\"id\":\"t3\",\"enabled\":false,\"runs\":4}", &off);
    try std.testing.expect(!off.enabled);
    try std.testing.expectEqual(@as(u32, 4), off.runs);
}

test "parseLlmModel: additive server fields stay safe, and the numbers it does read are exact" {
    var row: store_mod.LlmModelRow = .{};
    parseLlmModel(
        \\{"model":"kimi-k3","base":"api.moonshot.ai","calls":3,"in":92214,"out":1204,
        \\ "cached":43980,"secs":18,"last_ts":1750000000,"future_field":"whatever"}
    , &row);
    try std.testing.expectEqualStrings("kimi-k3", row.model[0..row.model_len]);
    try std.testing.expectEqualStrings("api.moonshot.ai", row.base[0..row.base_len]);
    try std.testing.expectEqual(@as(u64, 3), row.calls);
    try std.testing.expectEqual(@as(u64, 92214), row.tin);
    try std.testing.expectEqual(@as(u64, 1204), row.tout);
    try std.testing.expectEqual(@as(u64, 18), row.secs);
    try std.testing.expectEqual(@as(i64, 1750000000), row.last_ts);

    // The totals object is the same shape minus model/base — it must not inherit the previous row.
    var totals: store_mod.LlmModelRow = .{};
    parseLlmModel("{\"calls\":9,\"in\":1,\"out\":2,\"secs\":3}", &totals);
    try std.testing.expectEqual(@as(u8, 0), totals.model_len);
    try std.testing.expectEqual(@as(u64, 9), totals.calls);
}

test "valueForKey: escapes, a missing key, and the buffer ceiling" {
    var buf: [64]u8 = undefined;
    const src =
        \\{"authorize_url":"https:\/\/cf.example\/oauth?a=1&b=2","account_id":"abc123"}
    ;
    // \/ is unescaped to /, which is what makes the URL usable.
    try std.testing.expectEqualStrings("https://cf.example/oauth?a=1&b=2", valueForKey(src, "authorize_url", &buf));
    try std.testing.expectEqualStrings("abc123", valueForKey(src, "account_id", &buf));
    try std.testing.expectEqualStrings("", valueForKey(src, "nope", &buf));
    try std.testing.expectEqualStrings("", valueForKey("", "account_id", &buf));

    // A value longer than the caller's buffer is TRUNCATED, never overrun — the two real call sites
    // pass fixed stack buffers.
    var tiny: [4]u8 = undefined;
    try std.testing.expectEqualStrings("abc1", valueForKey(src, "account_id", &tiny));

    // WHY an indexOf search is safe here, which is not obvious and is worth pinning: the needle is
    // `"account_id":"`, and a literal quote inside a JSON string MUST be escaped — so a value that
    // imitates the key reads as `\"account_id\":\"`, which does not match. A well-formed document
    // therefore cannot hide the needle inside a string, and the real field wins.
    const imitation =
        \\{"note":"say \"account_id\":\"stolen\" out loud","account_id":"real"}
    ;
    try std.testing.expectEqualStrings("real", valueForKey(imitation, "account_id", &buf));

    // The corollary, equally worth stating: that guarantee is only as good as the input being
    // well-formed. Hand-built JSON with an unescaped quote CAN be fooled, which is why this stays
    // pointed at Cloudflare's own replies and scan.nextJsonPair handles user-authored text.
    const malformed = "{\"note\":\"raw \"account_id\":\"stolen\" quote\",\"account_id\":\"real\"}";
    try std.testing.expectEqualStrings("stolen", valueForKey(malformed, "account_id", &buf));
}

test "intForKey: exact reads, key-prefix immunity, and honest nulls for absent or non-numeric values" {
    const body = "{\"ok\":true,\"pct\":43,\"bytes_done\":3273465856,\"bytes_total\":7381381728,\"params_b\":12,\"port\":8908,\"file\":\"x.gguf\"}";
    try std.testing.expectEqual(@as(u64, 43), intForKey(body, "pct").?);
    try std.testing.expectEqual(@as(u64, 3273465856), intForKey(body, "bytes_done").?);
    try std.testing.expectEqual(@as(u64, 7381381728), intForKey(body, "bytes_total").?);
    try std.testing.expectEqual(@as(u64, 8908), intForKey(body, "port").?);
    // absent key, and a key whose value is a string, both read as "no number" — never 0-as-fact
    try std.testing.expect(intForKey(body, "missing") == null);
    try std.testing.expect(intForKey(body, "file") == null);
    // the ':' in the pattern means "pct" can never match inside a longer key's name
    const tricky = "{\"pct_target\":99,\"pct\":7}";
    try std.testing.expectEqual(@as(u64, 7), intForKey(tricky, "pct").?);
}

test "a steer pasted with a control byte still builds a control body the reader accepts" {
    // appendEsc feeds writeControl, whose body is parsed downstream. Bytes under 0x20 are illegal
    // inside a JSON string, so before the fix an operator pasting terminal output (colour is ESC,
    // 0x1B) built a body that was rejected and a steer that simply never landed.
    const gpa = std.testing.allocator;
    var jb: std.ArrayListUnmanaged(u8) = .empty;
    defer jb.deinit(gpa);

    const steer = "stop \x1b[31mnow\x1b[0m\x01 please";
    try jb.appendSlice(gpa, "{\"op\":\"steer\",\"text\":\"");
    appendEsc(&jb, gpa, steer);
    try jb.appendSlice(gpa, "\"}");

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, jb.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(steer, parsed.value.object.get("text").?.string);

    // The two DELIBERATE normalisations survive the fix: \r is dropped and \t becomes a space, both
    // of which stay legal JSON. Asserted so a later "just escape everything" edit is a visible
    // choice rather than an accident.
    jb.clearRetainingCapacity();
    try jb.appendSlice(gpa, "{\"text\":\"");
    appendEsc(&jb, gpa, "a\r\nb\tc");
    try jb.appendSlice(gpa, "\"}");
    const p2 = try std.json.parseFromSlice(std.json.Value, gpa, jb.items, .{});
    defer p2.deinit();
    try std.testing.expectEqualStrings("a\nb c", p2.value.object.get("text").?.string);
}

test "a delete no server id can reach is refused with a notice and touches nothing, and a CLI run is removed where it lies" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dd = "zig-delete-route-tmp";
    Io.Dir.cwd().deleteTree(io, dd) catch {};
    defer Io.Dir.cwd().deleteTree(io, dd) catch {};
    // A run outside any account dir, where the server never writes, so no id it resolves reaches it (the id rules are
    // scan.zig's); and two flat CLI runs, one of them deleted.
    for ([_][]const u8{ dd ++ "/proj/run1", dd ++ "/cli-run", dd ++ "/cli-run-2" }) |run| {
        _ = try Io.Dir.cwd().createDirPathStatus(io, run, .default_dir);
        var eb: [96]u8 = undefined;
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&eb, "{s}/events.jsonl", .{run}), .data = "{\"kind\":\"round\",\"round\":1}\n" });
    }
    const s = try gpa.create(Store); // Store is far too big for a test stack frame
    defer gpa.destroy(s);
    s.* = .{};
    s.settings.narrator = false; // a notice also queues speech
    s.settings.port = 1; // a request that slipped through meets a closed loopback port, never a veil server
    const p = try gpa.create(Poller);
    defer gpa.destroy(p);
    p.* = .{ .io = io, .gpa = gpa, .store = s };
    defer p.log_buf.deinit(gpa);

    p.doDelete(dd, "proj/run1");
    p.doDelete(dd, "cli-run");
    {
        s.lock();
        defer s.unlock();
        try std.testing.expectEqual(@as(usize, 2), s.notif_count);
        const refused = &s.notifs[s.notif_head % s.notifs.len];
        try std.testing.expectEqualStrings("Delete refused", refused.titleStr());
        try std.testing.expect(std.mem.indexOf(u8, refused.bodyStr(), "Stop") != null); // it says what still works
        try std.testing.expectEqualStrings("Deleted", s.notifs[(s.notif_head + 1) % s.notifs.len].titleStr());
    }
    // the refused run is untouched; the CLI run's dir is gone and its neighbour is not
    _ = try Io.Dir.cwd().statFile(io, dd ++ "/proj/run1/events.jsonl", .{});
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, dd ++ "/cli-run/events.jsonl", .{}));
    _ = try Io.Dir.cwd().statFile(io, dd ++ "/cli-run-2/events.jsonl", .{});
}

test "a failed delete gives its row back at once, and a landed one stays deleting until the walk that drops its row" {
    // The bug this pins: the "deleting..." marks were the UI's own, and only a roster without the row ended one. A
    // delete that failed (server unreachable, 401/403, 404, a local remove that failed) left its row in the roster, so
    // the row stayed "deleting...", with no x and no click, until the desk restarted.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dd = "zig-delete-mark-tmp";
    Io.Dir.cwd().deleteTree(io, dd) catch {};
    defer Io.Dir.cwd().deleteTree(io, dd) catch {};
    const ev = "{\"kind\":\"round\",\"round\":1}\n";
    // a server deploy's run and two flat CLI runs
    for ([_][]const u8{ dd ++ "/u1/0123abcd", dd ++ "/cli-run", dd ++ "/cli-run-2" }) |run| {
        _ = try Io.Dir.cwd().createDirPathStatus(io, run, .default_dir);
        var eb: [96]u8 = undefined;
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&eb, "{s}/events.jsonl", .{run}), .data = ev });
    }
    const s = try gpa.create(Store); // Store is far too big for a test stack frame
    defer gpa.destroy(s);
    s.* = .{};
    @memcpy(s.settings.data_dir[0..dd.len], dd);
    s.settings.data_dir_len = dd.len;
    s.settings.narrator = false; // a notice also queues speech, and the next tick would hand it to the OS TTS
    s.settings.port = 1; // the server delete meets a closed loopback port: unreachable, never a veil server
    const p = try gpa.create(Poller);
    defer gpa.destroy(p);
    p.* = .{ .io = io, .gpa = gpa, .store = s };
    defer p.log_buf.deinit(gpa);
    // The ticks stay on the filesystem: the fleet GET reads as polled an hour from now, and the server reads as
    // offline, which gates every other request.
    p.last_fleet_s = Io.Timestamp.now(io, .real).toSeconds() + 3600;

    p.refresh();
    try std.testing.expectEqual(@as(usize, 3), s.swarm_count);

    // the x on every row, as drawRoster queues it, then the poller's drain
    for ([_][]const u8{ "u1/0123abcd", "cli-run", "cli-run-2" }) |id| s.pushDelete(id, true);
    try std.testing.expectEqual(@as(usize, 3), s.deleting.n);
    p.drainCommands();
    // cli-run-2's delete landed, yet its run is back on disk before the next walk: a server that answered 200 and
    // left the run behind (its remove kept failing, or it resolved another run dir)
    _ = try Io.Dir.cwd().createDirPathStatus(io, dd ++ "/cli-run-2", .default_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dd ++ "/cli-run-2/events.jsonl", .data = ev });
    {
        s.lock();
        defer s.unlock();
        // nothing listens on port 1: that delete failed, and its row is back before any walk
        try std.testing.expect(!s.deleting.has("u1/0123abcd"));
        // both CLI deletes landed, and the published roster still lists their rows: so do their marks (no flash)
        try std.testing.expect(s.deleting.has("cli-run") and s.deleting.has("cli-run-2"));
        try std.testing.expectEqual(@as(usize, 3), s.swarm_count);
    }

    // A tick that republishes the cached rows, without a walk, ends no mark: those rows predate the deletes.
    p.last_roster_s = Io.Timestamp.now(io, .real).toSeconds() + 3600;
    p.roster_any_live = false;
    p.refresh();
    try std.testing.expectEqual(@as(usize, 3), s.swarm_count);
    try std.testing.expect(s.deleting.has("cli-run") and s.deleting.has("cli-run-2"));

    // The walk: cli-run is gone, and its mark leaves in the same publish; cli-run-2 is still listed, so its row is back.
    p.last_roster_s = 0;
    p.refresh();
    s.lock();
    defer s.unlock();
    try std.testing.expectEqual(@as(usize, 2), s.swarm_count);
    for (s.swarms[0..s.swarm_count]) |*sw| try std.testing.expect(!std.mem.eql(u8, sw.idStr(), "cli-run"));
    try std.testing.expectEqual(@as(usize, 0), s.deleting.n);
    const want = [_][]const u8{ "Delete failed", "Deleted", "Deleted", "Delete incomplete" };
    try std.testing.expectEqual(want.len, s.notif_count);
    for (want, 0..) |title, i| try std.testing.expectEqualStrings(title, s.notifs[(s.notif_head + i) % s.notifs.len].titleStr());
    try std.testing.expectEqualStrings("cli-run-2 is still on disk", s.notifs[(s.notif_head + 3) % s.notifs.len].bodyStr());
}

test "a run whose id is wider than 64 bytes is selected, tailed from its own dir, and announced finished once" {
    // A roster id, the selection and a command id are all 96 bytes wide, but refresh copied the selection
    // into [64]u8 buffers (selbuf, ev_cache_sel): a ReleaseSafe bounds panic on this thread the first tick
    // after such a run was selected. The live and stopped memories were [64]u8 too, clamped, so a wide id
    // never matched its own copy: its finished notice was lost and stopped_ids gained a duplicate per tick.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dd = "zig-wideid-tmp";
    Io.Dir.cwd().deleteTree(io, dd) catch {};
    defer Io.Dir.cwd().deleteTree(io, dd) catch {};

    // A chat cast's run dir under a 64-byte conversation id, the longest the server's safeSeg accepts.
    // listSwarms builds the 80-byte roster id from the real directory; the test only names what it expects.
    const want = "u1/_chat/builds/" ++ ("c" ** 64);
    try std.testing.expect(want.len > 64);
    const ev_path = dd ++ "/" ++ want ++ "/events.jsonl";
    const ev_lines = "{\"kind\":\"round\",\"round\":1}\n{\"kind\":\"score\",\"round\":1,\"passed\":1,\"total\":2,\"pct\":50}\n";
    _ = try Io.Dir.cwd().createDirPathStatus(io, dd ++ "/" ++ want, .default_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ev_path, .data = ev_lines });

    const s = try gpa.create(Store); // Store is far too big for a test stack frame
    defer gpa.destroy(s);
    s.* = .{};
    @memcpy(s.settings.data_dir[0..dd.len], dd);
    s.settings.data_dir_len = dd.len;
    s.settings.narrator = false; // a notice also queues speech, and the next tick would hand it to the OS TTS
    const p = try gpa.create(Poller);
    defer gpa.destroy(p);
    p.* = .{ .io = io, .gpa = gpa, .store = s };
    defer p.log_buf.deinit(gpa);
    // Every tick stays on the filesystem: the fleet GET reads as polled an hour from now, so none comes due
    // mid-test, and the server reads as offline, which gates every other request. A veil server running on
    // this machine is never contacted.
    p.last_fleet_s = Io.Timestamp.now(io, .real).toSeconds() + 3600;

    // tick 1: the roster walk finds the run, live, before anything is selected
    p.refresh();
    try std.testing.expectEqual(@as(usize, 1), s.swarm_count);
    try std.testing.expectEqualStrings(want, s.swarms[0].idStr());
    try std.testing.expect(s.swarms[0].live);

    // tick 2: select it as a roster click or autoSelect does, then tail it
    s.pushCmd(store_mod.mkCmd(.select, want, ""));
    p.drainCommands();
    p.refresh();
    try std.testing.expectEqualStrings(want, s.selected[0..s.selected_len]);
    try std.testing.expectEqual(@as(usize, 2), s.event_count); // read from THIS run's events.jsonl, not a cut path
    try std.testing.expectEqual(@as(i32, 50), s.metrics.pct);
    try std.testing.expectEqualStrings(want, p.ev_cache_sel[0..p.ev_cache_sel_len]); // so a quiet tick reuses the parse

    // ticks 3 and 4: the run stops, then stays stopped
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ev_path, .data = ev_lines ++ "{\"kind\":\"stopped\",\"reason\":\"done\"}\n" });
    p.refresh();
    p.refresh();
    var finished: usize = 0;
    {
        s.lock();
        defer s.unlock();
        var i: usize = 0;
        while (i < s.notif_count) : (i += 1) {
            const n = &s.notifs[(s.notif_head + i) % s.notifs.len];
            if (!std.mem.eql(u8, n.titleStr(), "Swarm finished")) continue;
            finished += 1;
            try std.testing.expectEqualStrings(want, n.bodyStr());
        }
    }
    try std.testing.expectEqual(@as(usize, 1), finished);
    try std.testing.expectEqual(@as(usize, 1), p.stopped_n); // recorded once, not once per stopped tick
    // and the ticks really stayed off the network: the fleet GET neither counted a miss nor adopted a success
    try std.testing.expect(p.miss_streak == 0 and !s.server_online);
}

test "parseLinProps: rows carry the lineage, scope, kind and the exact unescaped text; an oversize text is skipped, never clipped" {
    var out: [4]store_mod.LinPropRow = undefined;
    var big: [1200]u8 = undefined;
    @memset(&big, 'x');
    var bb: [1600]u8 = undefined;
    const body = try std.fmt.bufPrint(&bb,
        \\{{"proposals":[{{"scope":"lessons-proposed","kind":"lesson","text":"Quote \"exactly\" before rounding | evidence: rows 3-5"}},{{"scope":"skills-proposed","kind":"skill","text":"{s}"}},{{"scope":"habits-proposed","kind":"habit","text":"habit: read_file>edit_file (a mind ran this sequence 3x this run) | evidence: recurring successful tool sequence"}}]}}
    , .{big[0..]});
    const n = parseLinProps(body, "proj", &out);
    try std.testing.expectEqual(@as(usize, 2), n); // the 1200-byte skill could only ever be refused by the server
    try std.testing.expectEqualStrings("proj", out[0].lineageStr());
    try std.testing.expectEqualStrings("lessons-proposed", out[0].scopeStr());
    try std.testing.expectEqual(@as(u8, 0), out[0].kind);
    try std.testing.expectEqualStrings("Quote \"exactly\" before rounding | evidence: rows 3-5", out[0].textStr());
    try std.testing.expectEqual(@as(u8, 2), out[1].kind);
    try std.testing.expectEqualStrings("habits-proposed", out[1].scopeStr());
    // a server without the route (or with nothing pending) yields no rows
    try std.testing.expectEqual(@as(usize, 0), parseLinProps("{\"ok\":false,\"err\":\"not found\"}", "proj", &out));
}

test "a lineage keep posts the exact proposal to the server, notifies, and re-lists on the next tick" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const OK_BODY = "{\"ok\":true,\"outcome\":\"accepted\"}";
    const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ OK_BODY.len, OK_BODY });
    var sv: @import("llm.zig").Standin = undefined;
    try sv.start(io, reply, false);
    defer sv.stop();

    const s = try gpa.create(Store);
    defer gpa.destroy(s);
    s.* = .{};
    s.settings.narrator = false;
    s.settings.port = sv.port;
    const tok = "nlk_desk-lineage-test-token-not-a-real-credential";
    @memcpy(s.settings.token[0..tok.len], tok);
    s.settings.token_len = tok.len;
    const p = try gpa.create(Poller);
    defer gpa.destroy(p);
    p.* = .{ .io = io, .gpa = gpa, .store = s };
    defer p.log_buf.deinit(gpa);
    p.last_lin_s = 12345;

    s.pushCmd(store_mod.mkCmd(.lineage_accept, "proj", "lessons-proposed\nQuote \"exactly\" before rounding | evidence: rows 3-5"));
    p.drainCommands();
    try sv.awaitSeen(1);
    const req = sv.request();
    try std.testing.expect(std.mem.startsWith(u8, req, "POST /api/v1/lineages/proj/proposals "));
    try std.testing.expect(std.mem.indexOf(u8, req, "Bearer " ++ tok) != null);
    // the body the server decides by: exact text, quotes escaped, action and scope named
    const at = std.mem.indexOf(u8, req, "{\"action\"") orelse return error.NoBody;
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, req[at..], .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("accept", parsed.value.object.get("action").?.string);
    try std.testing.expectEqualStrings("lessons-proposed", parsed.value.object.get("scope").?.string);
    try std.testing.expectEqualStrings("Quote \"exactly\" before rounding | evidence: rows 3-5", parsed.value.object.get("text").?.string);
    {
        s.lock();
        defer s.unlock();
        try std.testing.expectEqual(@as(usize, 1), s.notif_count);
        try std.testing.expectEqualStrings("Lesson promoted", s.notifs[s.notif_head % s.notifs.len].titleStr());
    }
    try std.testing.expectEqual(@as(i64, 0), p.last_lin_s);
}

test "lineage rows: counts from the list, the newest history from the detail, a torn row skipped" {
    var row: store_mod.LineageRow = .{};
    parseLineageRow("{\"id\":\"acme\",\"lessons\":4,\"skills\":2,\"playbook\":1,\"pending\":3,\"rejected\":1,\"casts\":30}", &row);
    try std.testing.expectEqualStrings("acme", row.idStr());
    try std.testing.expectEqual(@as(u32, 4), row.lessons);
    try std.testing.expectEqual(@as(u32, 3), row.pending);
    try std.testing.expectEqual(@as(u32, 30), row.casts);

    // 30 casts: the row keeps the newest LINEAGE_HIST, oldest first
    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    try body.appendSlice(std.testing.allocator, "{\"id\":\"acme\",\"history\":[");
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        if (i > 0) try body.append(std.testing.allocator, ',');
        var b: [200]u8 = undefined;
        try body.appendSlice(std.testing.allocator, try std.fmt.bufPrint(&b, "{{\"t\":{d},\"run\":\"r\",\"rounds\":{d},\"best_pct\":{d},\"tok_in\":{d},\"proposed\":1}}", .{ 1000 + i, i, 70 + i, (i + 1) * 1000 }));
    }
    try body.appendSlice(std.testing.allocator, "]}");
    parseLineageHistory(body.items, &row);
    try std.testing.expectEqual(@as(u8, store_mod.LINEAGE_HIST), row.hist_n);
    try std.testing.expectEqual(@as(u8, 70 + 6), row.hist_pct[0]); // cast 6 is the oldest kept of 30
    try std.testing.expectEqual(@as(u8, 99), row.hist_pct[store_mod.LINEAGE_HIST - 1]);
    try std.testing.expectEqual(@as(u32, 30), row.hist_tok_k[store_mod.LINEAGE_HIST - 1]);
    try std.testing.expectEqual(@as(i64, 1029), row.last_t);

    // no history yet: nothing changes, nothing panics
    var fresh: store_mod.LineageRow = .{};
    parseLineageHistory("{\"id\":\"x\",\"history\":[]}", &fresh);
    try std.testing.expectEqual(@as(u8, 0), fresh.hist_n);
    parseLineageHistory("{\"ok\":false}", &fresh);
    try std.testing.expectEqual(@as(u8, 0), fresh.hist_n);
}

test "removing a saved run calls the history route and clears that run's console" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const body = "{\"ok\":true,\"runs\":[],\"files_preserved\":true}";
    const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
    var sv: @import("llm.zig").Standin = undefined;
    try sv.start(io, reply, false);
    defer sv.stop();
    const s = try gpa.create(Store);
    defer gpa.destroy(s);
    s.* = .{};
    s.settings.port = sv.port;
    const p = try gpa.create(Poller);
    defer gpa.destroy(p);
    p.* = .{ .io = io, .gpa = gpa, .store = s };
    defer p.log_buf.deinit(gpa);
    const leaf = "Gary-20261002-090000";
    p.setTotSelLocked("Gary", leaf, true);
    s.tot_event_count = 2;
    s.tot_event_seq = 7;
    s.pushCmd(store_mod.mkCmd(.tot_delete_run, leaf, ""));
    p.drainCommands();
    try sv.awaitSeen(2); // remove, then reload saved runs
    try std.testing.expect(std.mem.startsWith(u8, sv.request(), "DELETE /api/v1/tots/runs/" ++ leaf ++ " "));
    try std.testing.expectEqual(@as(u8, 0), s.tot_sel_leaf_len);
    try std.testing.expectEqual(@as(usize, 0), s.tot_event_count);
    try std.testing.expectEqual(@as(u64, 0), s.tot_event_seq);
}

fn harnessTestPoller(gpa: std.mem.Allocator, io: std.Io, s: *Store, port_: u16) !*Poller {
    s.* = .{};
    s.settings.narrator = false;
    s.settings.port = port_;
    const tok = "nlk_desk-harness-test-token-not-a-real-credential";
    @memcpy(s.settings.token[0..tok.len], tok);
    s.settings.token_len = tok.len;
    const p = try gpa.create(Poller);
    p.* = .{ .io = io, .gpa = gpa, .store = s };
    return p;
}

test "a job queued from the desk is posted to the harness route as the exact task, and the queue is asked again at once" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const OK_BODY = "{\"ok\":true,\"id\":\"mabc13\",\"position\":1}";
    const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ OK_BODY.len, OK_BODY });
    var sv: @import("llm.zig").Standin = undefined;
    try sv.start(io, reply, false);
    defer sv.stop();
    const s = try gpa.create(Store);
    defer gpa.destroy(s);
    const p = try harnessTestPoller(gpa, io, s, sv.port);
    defer gpa.destroy(p);
    defer p.log_buf.deinit(gpa);
    p.last_har_s = 12345;

    const task = "read the \"tide\" tables\nthen say when high tide is";
    s.pushCmd(store_mod.mkCmd(.harness_queue, "", task));
    p.drainCommands();
    try sv.awaitSeen(1);
    const req = sv.request();
    try std.testing.expect(std.mem.startsWith(u8, req, "POST /api/v1/harness/jobs "));
    try std.testing.expect(std.mem.indexOf(u8, req, "Bearer nlk_desk-harness-test-token") != null);
    const at = std.mem.indexOf(u8, req, "{\"task\"") orelse return error.NoBody;
    const parsed = try std.json.parseFromSlice(struct { task: []const u8 }, gpa, req[at..], .{}); // strict: no model named, so none is sent
    defer parsed.deinit();
    try std.testing.expectEqualStrings(task, parsed.value.task);
    try std.testing.expectEqual(@as(i64, 0), p.last_har_s);
    try std.testing.expect(!s.harness_busy);
    try std.testing.expectEqual(@as(usize, 1), s.notif_count); // "Job queued"
}

test "the desk's switch for harness jobs on this machine posts the state that was asked for and shows it at once" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const OK_BODY = "{\"ok\":true,\"local\":true}";
    const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ OK_BODY.len, OK_BODY });
    var sv: @import("llm.zig").Standin = undefined;
    try sv.start(io, reply, false);
    defer sv.stop();
    const s = try gpa.create(Store);
    defer gpa.destroy(s);
    const p = try harnessTestPoller(gpa, io, s, sv.port);
    defer gpa.destroy(p);
    defer p.log_buf.deinit(gpa);
    p.last_har_s = 12345;
    s.pushCmd(store_mod.mkCmd(.harness_local, "", "1"));
    p.drainCommands();
    try sv.awaitSeen(1);
    const req = sv.request();
    try std.testing.expect(std.mem.startsWith(u8, req, "POST /api/v1/harness/local "));
    try std.testing.expect(std.mem.endsWith(u8, req, "{\"on\":true}"));
    try std.testing.expect(s.harness.local);
    try std.testing.expectEqual(@as(i64, 0), p.last_har_s);
    try std.testing.expectEqual(@as(usize, 0), s.notif_count);
}

test "the chat open in the desk is pushed to the harness route by its id, and a harness chat picked in the desk is read as a transcript" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    {
        const OK_BODY = "{\"ok\":true,\"id\":\"d0123456789abcdef0123\",\"msgs\":2,\"stale\":false}";
        const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ OK_BODY.len, OK_BODY });
        var sv: @import("llm.zig").Standin = undefined;
        try sv.start(io, reply, false);
        defer sv.stop();
        const s = try gpa.create(Store);
        defer gpa.destroy(s);
        const p = try harnessTestPoller(gpa, io, s, sv.port);
        defer gpa.destroy(p);
        defer p.log_buf.deinit(gpa);
        p.last_har_convs_s = 12345;
        s.pushCmd(store_mod.mkCmd(.harness_push, "", "")); // no chat is open: nothing is sent
        p.drainCommands();
        try std.testing.expectEqual(@as(usize, 1), s.notif_count);
        try std.testing.expectEqual(@as(i64, 12345), p.last_har_convs_s);
        const conv = "c6acfeae2";
        @memcpy(s.conv_active[0..conv.len], conv);
        s.conv_active_len = conv.len;
        s.pushCmd(store_mod.mkCmd(.harness_push, "", ""));
        p.drainCommands();
        try sv.awaitSeen(1);
        const req = sv.request();
        try std.testing.expect(std.mem.startsWith(u8, req, "POST /api/v1/harness/convs "));
        try std.testing.expect(std.mem.endsWith(u8, req, "{\"conv\":\"c6acfeae2\"}"));
        try std.testing.expectEqual(@as(i64, 0), p.last_har_convs_s); // the list is asked again at once
        try std.testing.expectEqual(@as(usize, 2), s.notif_count);
    }
    {
        const CHAT = "{\"ok\":true,\"conv\":{\"id\":\"mabc1234\",\"title\":\"Tide times\",\"at\":5,\"msgs\":[{\"role\":\"user\",\"content\":\"when is high tide?\"},{\"role\":\"assistant\",\"content\":\"At 04:10.\"}],\"files\":{}}}";
        const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ CHAT.len, CHAT });
        var sv: @import("llm.zig").Standin = undefined;
        try sv.start(io, reply, false);
        defer sv.stop();
        const s = try gpa.create(Store);
        defer gpa.destroy(s);
        const p = try harnessTestPoller(gpa, io, s, sv.port);
        defer gpa.destroy(p);
        defer p.log_buf.deinit(gpa);
        @memcpy(s.harness_sel[0..6], "mabc01"); // a job was selected: picking a chat lets go of it
        s.harness_sel_len = 6;
        s.pushCmd(store_mod.mkCmd(.harness_chat_select, "mabc1234", ""));
        p.drainCommands();
        try sv.awaitSeen(1);
        try std.testing.expect(std.mem.startsWith(u8, sv.request(), "GET /api/v1/harness/convs/mabc1234 "));
        try std.testing.expectEqual(@as(u8, 0), s.harness_sel_len);
        try std.testing.expectEqualStrings("mabc1234", s.harness_chat.idStr());
        try std.testing.expectEqualStrings("You:\nwhen is high tide?\n\nVeil:\nAt 04:10.", s.harness_chat.textStr());
    }
}

test "a harness job picked in the desk is fetched whole; one the harness refuses to queue says why in the harness's words" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    {
        const JOB = "{\"ok\":true,\"job\":{\"id\":\"mabc01\",\"task\":\"read the tide tables\",\"model\":\"@cf/x/y\",\"state\":\"done\",\"rounds\":[],\"files\":{},\"result\":\"High tide is at 04:10.\",\"error\":\"\",\"calls\":2}}";
        const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ JOB.len, JOB });
        var sv: @import("llm.zig").Standin = undefined;
        try sv.start(io, reply, false);
        defer sv.stop();
        const s = try gpa.create(Store);
        defer gpa.destroy(s);
        const p = try harnessTestPoller(gpa, io, s, sv.port);
        defer gpa.destroy(p);
        defer p.log_buf.deinit(gpa);
        s.pushCmd(store_mod.mkCmd(.harness_select, "mabc01", ""));
        s.pushCmd(store_mod.mkCmd(.harness_select, "../x", "")); // not an id the server takes: ignored, the selection stays
        p.drainCommands();
        try sv.awaitSeen(1);
        try std.testing.expect(std.mem.startsWith(u8, sv.request(), "GET /api/v1/harness/jobs/mabc01 "));
        try std.testing.expectEqualStrings("mabc01", s.harness_sel[0..s.harness_sel_len]);
        try std.testing.expectEqualStrings("mabc01", s.harness_detail.idStr());
        try std.testing.expectEqualStrings("High tide is at 04:10.", s.harness_detail.textStr());
        // it has ended: the next tick does not fetch it again
        p.refreshHarnessDetail();
        try std.testing.expectEqual(@as(u32, 1), sv.seen.load(.acquire));
    }
    {
        const FULL = "{\"ok\":false,\"err\":\"the queue is full (16 jobs waiting); a job joins when one starts\"}";
        const reply = std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ FULL.len, FULL });
        var sv: @import("llm.zig").Standin = undefined;
        try sv.start(io, reply, false);
        defer sv.stop();
        const s = try gpa.create(Store);
        defer gpa.destroy(s);
        const p = try harnessTestPoller(gpa, io, s, sv.port);
        defer gpa.destroy(p);
        defer p.log_buf.deinit(gpa);
        p.last_har_s = 12345;
        s.pushCmd(store_mod.mkCmd(.harness_queue, "@cf/x/y", "one more"));
        p.drainCommands();
        try sv.awaitSeen(1);
        try std.testing.expect(std.mem.indexOf(u8, sv.request(), "{\"task\":\"one more\",\"model\":\"@cf/x/y\"}") != null);
        try std.testing.expectEqual(@as(usize, 1), s.notif_count);
        try std.testing.expect(std.mem.startsWith(u8, s.notifs[0].bodyStr(), "the queue is full"));
        try std.testing.expectEqual(@as(i64, 12345), p.last_har_s); // nothing changed up there
    }
}

test "a message for a tot is posted to that tot as the exact text, and the roster and its console are asked again at once" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const OK_BODY = "{\"ok\":true,\"reply\":\"Gary reads this at its next iteration.\",\"tot\":{\"name\":\"Gary\",\"state\":\"working\"}}";
    const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ OK_BODY.len, OK_BODY });
    var sv: @import("llm.zig").Standin = undefined;
    try sv.start(io, reply, false);
    defer sv.stop();

    const s = try gpa.create(Store);
    defer gpa.destroy(s);
    s.* = .{};
    s.settings.narrator = false;
    s.settings.port = sv.port;
    const tok = "nlk_desk-tot-test-token-not-a-real-credential";
    @memcpy(s.settings.token[0..tok.len], tok);
    s.settings.token_len = tok.len;
    const p = try gpa.create(Poller);
    defer gpa.destroy(p);
    p.* = .{ .io = io, .gpa = gpa, .store = s };
    defer p.log_buf.deinit(gpa);
    p.last_tots_s = 12345;
    p.last_tot_ev_s = 12345;

    const text = "/goal map \"every\" harbour\n--forever";
    s.pushCmd(store_mod.mkCmd(.tot_command, "Gary", text));
    p.drainCommands();
    try sv.awaitSeen(1);
    const req = sv.request();
    try std.testing.expect(std.mem.startsWith(u8, req, "POST /api/v1/tots/Gary/command "));
    try std.testing.expect(std.mem.indexOf(u8, req, "Bearer " ++ tok) != null);
    const at = std.mem.indexOf(u8, req, "{\"text\"") orelse return error.NoBody;
    const parsed = try std.json.parseFromSlice(struct { text: []const u8 }, gpa, req[at..], .{}); // strict: one field, as the server's parser demands
    defer parsed.deinit();
    try std.testing.expectEqualStrings(text, parsed.value.text);
    try std.testing.expectEqual(@as(i64, 0), p.last_tots_s);
    try std.testing.expectEqual(@as(i64, 0), p.last_tot_ev_s);
    try std.testing.expectEqual(@as(usize, 0), s.notif_count); // a command that landed raises no toast

    // selecting another tot starts its console from nothing; selecting the same one keeps the tail
    s.tot_event_count = 7;
    s.tot_event_seq = 99;
    s.pushCmd(store_mod.mkCmd(.tot_select, "Gary", ""));
    p.drainCommands();
    try std.testing.expectEqualStrings("Gary", s.tot_sel[0..s.tot_sel_len]);
    try std.testing.expectEqual(@as(usize, 0), s.tot_event_count);
    s.tot_event_count = 7;
    s.tot_event_seq = 99;
    s.pushCmd(store_mod.mkCmd(.tot_select, "Gary", ""));
    p.drainCommands();
    try std.testing.expectEqual(@as(usize, 7), s.tot_event_count);
    try std.testing.expectEqual(@as(u64, 99), s.tot_event_seq);
}

test "a tater-tot's console follows its run: the same name deployed again starts over, the same run ending keeps what it shows" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const s = try gpa.create(Store); // Store is far too big for a test stack frame
    defer gpa.destroy(s);
    s.* = .{};
    const p = try gpa.create(Poller);
    defer gpa.destroy(p);
    p.* = .{ .io = threaded.io(), .gpa = gpa, .store = s };
    defer p.log_buf.deinit(gpa);

    // Gary's first run, with events on screen
    p.setTotSelLocked("Gary", "Gary-20261002-090000", false);
    const gen0 = s.tot_sel_gen;
    s.tot_event_count = 5;
    s.tot_event_seq = 120;
    // the same run again (a roster refresh): nothing changes
    p.setTotSelLocked("Gary", "Gary-20261002-090000", false);
    try std.testing.expectEqual(@as(u64, 120), s.tot_event_seq);
    // deleted: the same run, now ended - its console stays, and the rest is read from its folder
    p.setTotSelLocked("Gary", "Gary-20261002-090000", true);
    try std.testing.expect(s.tot_sel_past);
    try std.testing.expectEqual(@as(usize, 5), s.tot_event_count);
    try std.testing.expectEqual(gen0, s.tot_sel_gen);
    // Gary deployed again: another run, an empty console that asks from the start (the old seq would hide it all)
    p.setTotSelLocked("Gary", "Gary-20261002-101500", false);
    try std.testing.expect(!s.tot_sel_past);
    try std.testing.expectEqual(@as(usize, 0), s.tot_event_count);
    try std.testing.expectEqual(@as(u64, 0), s.tot_event_seq);
    try std.testing.expect(s.tot_sel_gen != gen0);
    try std.testing.expectEqualStrings("Gary-20261002-101500", s.tot_sel_leaf[0..s.tot_sel_leaf_len]);
    // a failed deployment's run (no live name behind it) is selected as ended
    p.setTotSelLocked("Ada", "Ada-20261002-102000", true);
    try std.testing.expect(s.tot_sel_past);
    // an ended selection with no run to read is not one
    p.setTotSelLocked("", "", true);
    try std.testing.expect(!s.tot_sel_past);
}

test "the family reply parses pair by pair: escapes undone, fields clipped, another family's member refused" {
    var out: [store_mod.FAMILY_MAX]store_mod.FamMember = undefined;
    var rb: [64]u8 = undefined;
    var lg: [store_mod.FAMILY_LOG_MAX]store_mod.FamLog = undefined;
    const body =
        \\{"ok":true,"root":"c42","members":[{"conv":"c42","status":"finished","title":"Map \"the\" charts","answer":"line one\nline two"},{"conv":"c42__s2","status":"running","title":"","answer":""},{"conv":"c99__s1","status":"failed","title":"not ours","answer":""},{"conv":"c42__s3","status":"exploded","title":"a title with \"answer\":\"bait\" in it","answer":""}]}
    ;
    const got = parseFamily(body, &out, &rb, &lg).?;
    try std.testing.expectEqualStrings("c42", got.root);
    try std.testing.expectEqual(@as(usize, 3), got.n); // c99__s1 belongs to another family
    try std.testing.expectEqualStrings("c42", out[0].convStr());
    try std.testing.expectEqual(store_mod.FamStatus.finished, out[0].status);
    try std.testing.expectEqualStrings("Map \"the\" charts", out[0].titleStr());
    try std.testing.expectEqualStrings("line one\nline two", out[0].answerStr());
    try std.testing.expectEqualStrings("c42__s2", out[1].convStr());
    try std.testing.expectEqual(store_mod.FamStatus.running, out[1].status);
    // a key-shaped needle inside a title is text, not a field; a status word the desk does not know reads unknown
    try std.testing.expectEqualStrings("c42__s3", out[2].convStr());
    try std.testing.expectEqualStrings("a title with \"answer\":\"bait\" in it", out[2].titleStr());
    try std.testing.expectEqualStrings("", out[2].answerStr());
    try std.testing.expectEqual(store_mod.FamStatus.unknown, out[2].status);
    // an answer longer than the row is clipped, never overrun
    var big: [700]u8 = undefined;
    @memset(&big, 'y');
    var bb: [900]u8 = undefined;
    const long = try std.fmt.bufPrint(&bb, "{{\"ok\":true,\"root\":\"c42\",\"members\":[{{\"conv\":\"c42\",\"status\":\"finished\",\"title\":\"t\",\"answer\":\"{s}\"}}]}}", .{big[0..]});
    const g2 = parseFamily(long, &out, &rb, &lg).?;
    try std.testing.expectEqual(@as(usize, 1), g2.n);
    try std.testing.expectEqual(@as(usize, out[0].answer.len), out[0].answerStr().len);
    // no root, no members: no reading
    try std.testing.expect(parseFamily("{\"ok\":false,\"err\":\"not found\"}", &out, &rb, &lg) == null);
    try std.testing.expect(parseFamily("{\"ok\":true,\"root\":\"c42\"}", &out, &rb, &lg) == null);
}

fn famRow(id: []const u8, st: store_mod.FamStatus) store_mod.FamMember {
    var m: store_mod.FamMember = .{ .status = st };
    @memcpy(m.conv[0..id.len], id);
    m.conv_len = @intCast(id.len);
    return m;
}

test "the family seen map: one notice per finish, running then interrupted then finished is one, nothing for what was already done" {
    var seen: FamSeen = .{};
    var notes: [store_mod.FAMILY_MAX]FamSeen.Note = undefined;
    // first reading: s1 already finished (no notice), s2 running (armed), s3 interrupted (armed)
    try std.testing.expectEqual(@as(usize, 0), seen.update(&.{ famRow("c42", .finished), famRow("c42__s1", .finished), famRow("c42__s2", .running), famRow("c42__s3", .interrupted) }, "c42", &notes));
    // s2 passes through interrupted (a turn's slot released before its done frame): still no notice
    try std.testing.expectEqual(@as(usize, 0), seen.update(&.{ famRow("c42", .finished), famRow("c42__s1", .finished), famRow("c42__s2", .interrupted), famRow("c42__s3", .interrupted) }, "c42", &notes));
    // s2 finishes, s3 fails: one notice each
    try std.testing.expectEqual(@as(usize, 2), seen.update(&.{ famRow("c42", .finished), famRow("c42__s1", .finished), famRow("c42__s2", .finished), famRow("c42__s3", .failed) }, "c42", &notes));
    try std.testing.expectEqual(FamSeen.Note{ .slot = 2, .failed = false }, notes[0]);
    try std.testing.expectEqual(FamSeen.Note{ .slot = 3, .failed = true }, notes[1]);
    // the same reading again: nothing more
    try std.testing.expectEqual(@as(usize, 0), seen.update(&.{ famRow("c42", .finished), famRow("c42__s1", .finished), famRow("c42__s2", .finished), famRow("c42__s3", .failed) }, "c42", &notes));
    // the member on screen finishes: disarmed without a notice (the user is watching it)
    _ = seen.update(&.{ famRow("c42", .running), famRow("c42__s1", .running) }, "c42__s1", &notes);
    try std.testing.expectEqual(@as(usize, 1), seen.update(&.{ famRow("c42", .finished), famRow("c42__s1", .finished) }, "c42__s1", &notes));
    try std.testing.expectEqual(FamSeen.Note{ .slot = 0, .failed = false }, notes[0]); // the primary is slot 0
    // a member deleted between readings is forgotten: minted again and found finished, it fires nothing
    _ = seen.update(&.{ famRow("c42", .finished), famRow("c42__s4", .running) }, "c42", &notes);
    _ = seen.update(&.{famRow("c42", .finished)}, "c42", &notes);
    try std.testing.expectEqual(@as(usize, 0), seen.update(&.{ famRow("c42", .finished), famRow("c42__s4", .finished) }, "c42", &notes));
    var tb: [48]u8 = undefined;
    try std.testing.expectEqualStrings("Sub-chat s2 finished", famNoteTitle(&tb, .{ .slot = 2, .failed = false }));
    try std.testing.expectEqualStrings("Main chat failed", famNoteTitle(&tb, .{ .slot = 0, .failed = true }));
}

fn famReply(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
}

test "the family poll: one GET of the on-screen family, published, one notice per finish that speaks no user text, a 404 clears it" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const s = try gpa.create(Store);
    defer gpa.destroy(s);
    s.* = .{};
    s.settings.narrator = true; // read the speech queue, never pumped to the OS here: the poller's tick is not run
    const tok = "nlk_desk-family-test-token-not-a-real-credential";
    @memcpy(s.settings.token[0..tok.len], tok);
    s.settings.token_len = tok.len;
    s.family_on = true;
    const active = "c42__s1";
    @memcpy(s.conv_active[0..active.len], active);
    s.conv_active_len = active.len;
    const p = try gpa.create(Poller);
    defer gpa.destroy(p);
    p.* = .{ .io = io, .gpa = gpa, .store = s };
    defer p.log_buf.deinit(gpa);

    const RUNNING = famReply(
        \\{"ok":true,"root":"c42","members":[{"conv":"c42","status":"finished","title":"Map the charts","answer":"Charted the quay."},{"conv":"c42__s1","status":"finished","title":"","answer":""},{"conv":"c42__s2","status":"running","title":"Sound \"the\" channel","answer":""}]}
    );
    const DONE = famReply(
        \\{"ok":true,"root":"c42","members":[{"conv":"c42","status":"finished","title":"Map the charts","answer":"Charted the quay."},{"conv":"c42__s1","status":"finished","title":"","answer":""},{"conv":"c42__s2","status":"finished","title":"Sound \"the\" channel","answer":"The channel is 12 m deep."}]}
    );
    {
        var sv: @import("llm.zig").Standin = undefined;
        try sv.start(io, RUNNING, false);
        defer sv.stop();
        s.settings.port = sv.port;
        p.refreshFamily();
        try std.testing.expectEqual(@as(u32, 1), sv.seen.load(.acquire)); // one attempt
        const req = sv.request();
        try std.testing.expect(std.mem.startsWith(u8, req, "GET /api/v1/chat/convs/c42/family ")); // the root, asked from a sub-chat
        try std.testing.expect(std.mem.indexOf(u8, req, "Bearer " ++ tok) != null);
    }
    {
        s.lock();
        defer s.unlock();
        try std.testing.expectEqualStrings("c42", s.family_root[0..s.family_root_len]);
        try std.testing.expectEqual(@as(u8, 3), s.family_n);
        try std.testing.expectEqualStrings("Sound \"the\" channel", s.family[2].titleStr());
        try std.testing.expectEqual(store_mod.FamStatus.running, s.family[2].status);
        try std.testing.expectEqual(@as(usize, 0), s.notif_count);
    }
    for (0..2) |_| {
        var sv: @import("llm.zig").Standin = undefined;
        try sv.start(io, DONE, false);
        defer sv.stop();
        s.settings.port = sv.port;
        p.refreshFamily();
    }
    {
        s.lock();
        defer s.unlock();
        try std.testing.expectEqual(@as(usize, 1), s.notif_count); // twice read finished, once announced
        const n = s.notifs[s.notif_head % s.notifs.len];
        try std.testing.expectEqualStrings("Sub-chat s2 finished", n.titleStr());
        try std.testing.expectEqualStrings("its tab has the answer", n.bodyStr());
        try std.testing.expectEqual(@as(usize, 1), s.narr_count);
        const spoken = s.narr_q[s.narr_head][0..s.narr_lens[s.narr_head]];
        try std.testing.expectEqualStrings("Sub-chat s2 finished. its tab has the answer", spoken);
        try std.testing.expect(std.mem.indexOf(u8, spoken, "channel") == null); // nothing the user wrote is read aloud
        try std.testing.expectEqualStrings("The channel is 12 m deep.", s.family[2].answerStr());
    }
    // a reading begun before a local delete is discarded whole
    {
        const gen = s.family_gen;
        s.familyEvict("c42__s2");
        try std.testing.expect(!p.publishFamily(gen, .{ .n = 3, .root = "c42" }));
        s.lock();
        defer s.unlock();
        try std.testing.expectEqual(@as(u8, 2), s.family_n);
    }
    // the server's flag off (404): the view clears
    {
        var sv: @import("llm.zig").Standin = undefined;
        const NF = "{\"ok\":false,\"err\":\"not found\"}";
        try sv.start(io, std.fmt.comptimePrint("HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ NF.len, NF }), false);
        defer sv.stop();
        s.settings.port = sv.port;
        p.refreshFamily();
        s.lock();
        defer s.unlock();
        try std.testing.expectEqual(@as(u8, 0), s.family_n);
    }
    // back with the ledger on: the first reading that carries a log only sets the mark, so a report written while the
    // desk could not read is not news; the next new one is, once
    const LOGGED = famReply(
        \\{"ok":true,"root":"c42","members":[{"conv":"c42","status":"finished","title":"","answer":""},{"conv":"c42__s1","status":"finished","title":"","answer":""}],"log":[{"seq":3,"kind":"result","from":"c42__s1","to":"c42","text":"x","re":0,"status":""}]}
    );
    const LOGGED2 = famReply(
        \\{"ok":true,"root":"c42","members":[{"conv":"c42","status":"finished","title":"","answer":""},{"conv":"c42__s1","status":"finished","title":"","answer":""}],"log":[{"seq":3,"kind":"result","from":"c42__s1","to":"c42","text":"x","re":0,"status":""},{"seq":4,"kind":"result","from":"c42__s1","to":"c42","text":"y","re":0,"status":""}]}
    );
    const before = s.notif_count;
    for ([_][]const u8{ LOGGED, LOGGED2 }) |reply| {
        var sv: @import("llm.zig").Standin = undefined;
        try sv.start(io, reply, false);
        defer sv.stop();
        s.settings.port = sv.port;
        p.refreshFamily();
    }
    {
        s.lock();
        defer s.unlock();
        try std.testing.expectEqual(before + 1, s.notif_count);
        try std.testing.expectEqualStrings("Sub-chat s1 reported back", s.notifs[(s.notif_head + s.notif_count - 1) % s.notifs.len].titleStr());
    }
}

test "the family tick asks nothing while NL_FAMILY_VIEW is off, or while no chat drew" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var sv: @import("llm.zig").Standin = undefined;
    try sv.start(io, famReply("{\"ok\":true,\"root\":\"c42\",\"members\":[]}"), false);
    defer sv.stop();
    const s = try gpa.create(Store);
    defer gpa.destroy(s);
    s.* = .{};
    s.settings.narrator = false;
    s.settings.port = sv.port;
    const active = "c42";
    @memcpy(s.conv_active[0..active.len], active);
    s.conv_active_len = active.len;
    const p = try gpa.create(Poller);
    defer gpa.destroy(p);
    p.* = .{ .io = io, .gpa = gpa, .store = s };
    defer p.log_buf.deinit(gpa);
    // the flag off: a drawn chat asks nothing
    s.family_watch = true;
    p.familyTick(true, 1000);
    try std.testing.expectEqual(@as(u32, 0), sv.seen.load(.acquire));
    try std.testing.expect(!s.family_watch); // lowered every tick, so a stale raise never polls later
    // the flag on, but no chat drew this frame: still nothing
    s.family_on = true;
    p.familyTick(true, 1000);
    try std.testing.expectEqual(@as(u32, 0), sv.seen.load(.acquire));
    // the server down: nothing
    s.family_watch = true;
    p.familyTick(false, 1000);
    try std.testing.expectEqual(@as(u32, 0), sv.seen.load(.acquire));
    // on, drawn and up: one poll, then none until FAMILY_EVERY_S has passed
    s.family_watch = true;
    p.familyTick(true, 1000);
    try std.testing.expectEqual(@as(u32, 1), sv.seen.load(.acquire));
    s.family_watch = true;
    p.familyTick(true, 1000 + FAMILY_EVERY_S - 1);
    try std.testing.expectEqual(@as(u32, 1), sv.seen.load(.acquire));
}

test "the family ledger on the desk: the newest records of this family, a report announced once by its tab, a finish once whichever reports it" {
    var out: [store_mod.FAMILY_MAX]store_mod.FamMember = undefined;
    var rb: [64]u8 = undefined;
    var lg: [store_mod.FAMILY_LOG_MAX]store_mod.FamLog = undefined;
    const body =
        \\{"ok":true,"root":"c42","members":[{"conv":"c42","status":"finished","title":"","answer":""},{"conv":"c42__s1","status":"finished","title":"","answer":""}],"log":[{"seq":1,"kind":"question","from":"c42","to":"c42__s1","text":"How \"deep\"?","re":0,"status":""},{"seq":2,"kind":"answer","from":"c42__s1","to":"c42","text":"12 m.","re":1,"status":""},{"seq":3,"kind":"result","from":"c99__s1","to":"c99","text":"another family","re":0,"status":""},{"seq":4,"kind":"done","from":"c42__s1","to":"c42","text":"The channel is 12 m deep.","re":0,"status":"failed"}]}
    ;
    const got = parseFamily(body, &out, &rb, &lg).?;
    try std.testing.expectEqual(@as(usize, 2), got.n);
    try std.testing.expect(got.has_log);
    try std.testing.expectEqual(@as(usize, 3), got.log_n); // the other family's record is not this family's
    try std.testing.expectEqual(@as(u64, 1), lg[0].seq);
    try std.testing.expectEqualStrings("How \"deep\"?", lg[0].textStr());
    try std.testing.expectEqualStrings("answer", lg[1].kindStr());
    try std.testing.expectEqualStrings("c42__s1", lg[1].fromStr());
    try std.testing.expectEqualStrings("c42", lg[1].toStr());
    try std.testing.expectEqual(@as(u64, 4), lg[2].seq);
    try std.testing.expect(lg[2].failed and !lg[1].failed);
    // a reply with no "log" (the server's ledger off) says so, however its members read
    var lg2: [store_mod.FAMILY_LOG_MAX]store_mod.FamLog = undefined;
    const bare = parseFamily("{\"ok\":true,\"root\":\"c42\",\"members\":[{\"conv\":\"c42\",\"status\":\"finished\",\"title\":\"\",\"answer\":\"\"}]}", &out, &rb, &lg2).?;
    try std.testing.expect(!bare.has_log);
    _ = parseFamily(body, &out, &rb, &lg).?;
    // the first reading only sets the mark
    var seen: FamSeen = .{};
    var reps: [store_mod.FAMILY_LOG_MAX]FamSeen.LogNote = undefined;
    try std.testing.expectEqual(@as(usize, 0), seen.updateLog(lg[0..got.log_n], "c42", "", &reps));
    // a new result from s2, then s2's done record: a turn no poll saw running, so its done record announces the finish
    var more = lg;
    more[3] = testFamLog(5, "result", "c42__s2", "c42", false);
    more[4] = testFamLog(6, "done", "c42__s2", "c42", false);
    try std.testing.expectEqual(@as(usize, 2), seen.updateLog(more[0..5], "c42", "", &reps));
    try std.testing.expectEqual(@as(u8, 2), reps[0].slot);
    try std.testing.expect(reps[0].what == .reported);
    try std.testing.expect(reps[1].slot == 2 and reps[1].what == .finished);
    try std.testing.expectEqual(@as(usize, 0), seen.updateLog(more[0..5], "c42", "", &reps)); // read again: nothing
    // the member seen map keeps the ledger's mark across its own updates
    var notes: [store_mod.FAMILY_MAX]FamSeen.Note = undefined;
    _ = seen.update(out[0..got.n], "c42", &notes);
    try std.testing.expectEqual(@as(u64, 6), seen.log_seq);
    // s1 seen running, then finished: announced from its status once; its done record then announces nothing
    var m1: [2]store_mod.FamMember = .{ out[0], out[1] };
    m1[1].status = .running;
    try std.testing.expectEqual(@as(usize, 0), seen.update(&m1, "c42", &notes));
    m1[1].status = .finished;
    try std.testing.expectEqual(@as(usize, 1), seen.update(&m1, "c42", &notes));
    more[5] = testFamLog(7, "done", "c42__s1", "c42", false);
    try std.testing.expectEqual(@as(usize, 0), seen.updateLog(more[0..6], "c42", "", &reps));
    // a done record read BEFORE the status reads finished: announced from the record, and the later finished reading
    // fires nothing (the record disarmed it)
    m1[1].status = .running;
    _ = seen.update(&m1, "c42", &notes);
    more[6] = testFamLog(8, "done", "c42__s1", "c42", true);
    try std.testing.expectEqual(@as(usize, 1), seen.updateLog(more[0..7], "c42", "", &reps));
    try std.testing.expect(reps[0].slot == 1 and reps[0].what == .failed);
    m1[1].status = .failed;
    try std.testing.expectEqual(@as(usize, 0), seen.update(&m1, "c42", &notes));
    // the member on screen: its done record announces nothing
    more[7] = testFamLog(9, "done", "c42__s2", "c42", false);
    try std.testing.expectEqual(@as(usize, 0), seen.updateLog(more[0..8], "c42", "c42__s2", &reps));
    // another family read: only its mark is set, nothing of the first family is announced
    try std.testing.expectEqual(@as(usize, 0), seen.updateLog(more[0..8], "c77", "", &reps));
}

fn testFamLog(seq: u64, kind: []const u8, from: []const u8, to: []const u8, failed: bool) store_mod.FamLog {
    var r: store_mod.FamLog = .{ .seq = seq, .failed = failed };
    @memcpy(r.kind[0..kind.len], kind);
    r.kind_len = @intCast(kind.len);
    @memcpy(r.from[0..from.len], from);
    r.from_len = @intCast(from.len);
    @memcpy(r.to[0..to.len], to);
    r.to_len = @intCast(to.len);
    return r;
}
