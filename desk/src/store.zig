//! store.zig — the single source of truth shared between the UI thread (raylib, draw + input) and the
//! poller thread (io, filesystem + net). Every field behind one lock; the UI copies what it needs under
//! lock and never blocks on io, the poller writes under lock and never touches raylib. This hard split
//! keeps raylib single-threaded (its requirement) while the machine's state is read off-thread.

const std = @import("std");
const scan = @import("scan.zig");
const tots = @import("tots.zig");
const harness = @import("harness.zig");
const log = @import("log.zig");
const term = @import("term.zig");

/// A tiny io-free spinlock. std.Thread.Mutex is gone in this Zig and std.Io.Mutex needs an io handle the
/// UI thread doesn't carry. Critical sections here are microscopic (copying a few small fixed arrays under
/// lock), contention is trivial (poller ~1Hz vs UI 60fps), so a spinlock is the right primitive.
const SpinLock = struct {
    held: std.atomic.Value(bool) = .init(false),
    pub fn lock(s: *SpinLock) void {
        while (s.held.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    pub fn unlock(s: *SpinLock) void {
        s.held.store(false, .release);
    }
};

pub const Tab = enum { dashboard, chat, swarm, tots, hub, scheduled, settings }; // deploy = the Swarm tab's inner form

pub const CmdKind = enum { none, select, say, set_goal, stop, deploy, delete, open_folder, refresh_now, open_file, sched_create, sched_update, sched_toggle, sched_delete, sched_run, oauth_cf_login, oauth_cf_logout, open_url, builtin_pull, builtin_cancel, builtin_import, builtin_remove, builtin_check, dataset_start, dataset_stop, cf_tunnel_on, cf_tunnel_off, lineage_accept, lineage_reject, tot_select, tot_deploy, tot_command, tot_config, tot_delete, tot_pad_write, tot_open_folder, tot_pad_clear, tot_limit, tot_select_run, tot_delete_run, garrett_deploy, garrett_connect, garrett_remove, harness_queue, harness_cancel, harness_select, harness_local, harness_chat_select, harness_push, harness_send, harness_deploy };

/// A UI→poller command. Fixed-size, copied by value into the ring, so no cross-thread allocation.
pub const Command = struct {
    kind: CmdKind = .none,
    id: [96]u8 = [_]u8{0} ** 96, // swarm path relative to data dir ("name" or "u1/<hexid>")
    id_len: u8 = 0,
    text: [3200]u8 = [_]u8{0} ** 3200, // holds the full deploy-body JSON, not just a goal line
    text_len: u16 = 0,

    pub fn idStr(c: *const Command) []const u8 {
        return c.id[0..c.id_len];
    }
    pub fn textStr(c: *const Command) []const u8 {
        return c.text[0..c.text_len];
    }
};

/// The roster rows showing "deleting...": one mark per run whose ✕ queued a delete (Store.deleting). The UI thread
/// marks a run in the same lock that queues its delete (Store.pushDelete), and only the poller ends a mark. A delete
/// that does not land (server unreachable, unauthorized, not tracking the run, a local remove that failed, refused)
/// ends it at once, so the row is back and clickable on the next frame. A delete that landed keeps it until the first
/// roster walk after it (walked), which publishes the roster without the row in the same lock, so a deleted row
/// never shows again without its mark. A delete still waiting in the command ring keeps its mark whatever the roster
/// shows. The marks were once the UI's own and only a roster without the row ended one, so a failed delete left its
/// row "deleting..." and unclickable until the desk restarted.
pub const Deleting = struct {
    // One slot per roster row: the old UI-side set held 16, and the 17th ✕ went unmarked.
    ids: [scan.MAX_SWARMS][96]u8 = undefined, // 96 = scan.SwarmSummary.id = Command.id
    lens: [scan.MAX_SWARMS]u8 = [_]u8{0} ** scan.MAX_SWARMS,
    landed: [scan.MAX_SWARMS]bool = [_]bool{false} ** scan.MAX_SWARMS,
    n: usize = 0,

    /// What a walk found of the runs whose delete had landed: how many it still listed (the delete answered, but the
    /// run is still on disk), and the first one's id.
    pub const Leftover = struct {
        n: usize = 0,
        id: [96]u8 = undefined,
        id_len: u8 = 0,

        pub fn idStr(l: *const Leftover) []const u8 {
            return l.id[0..l.id_len];
        }
    };

    pub fn has(d: *const Deleting, id: []const u8) bool {
        return d.find(id) != null;
    }

    fn find(d: *const Deleting, id: []const u8) ?usize {
        for (0..d.n) |i| {
            if (std.mem.eql(u8, d.ids[i][0..d.lens[i]], id)) return i;
        }
        return null;
    }

    /// Mark `id`. false when it is already marked, every slot is taken, or it is empty or wider than a roster id (a
    /// clipped mark would never match its row).
    pub fn mark(d: *Deleting, id: []const u8) bool {
        if (id.len == 0 or id.len > d.ids[0].len or d.n == d.ids.len or d.find(id) != null) return false;
        @memcpy(d.ids[d.n][0..id.len], id);
        d.lens[d.n] = @intCast(id.len);
        d.landed[d.n] = false;
        d.n += 1;
        return true;
    }

    /// The delete of `id` returned: a landing keeps the mark for the next walk, anything else ends it now.
    pub fn done(d: *Deleting, id: []const u8, landed: bool) void {
        const i = d.find(id) orelse return;
        if (landed) d.landed[i] = true else d.remove(i);
    }

    /// A roster walk is being published as `rows`: end the mark of every delete that landed before it. A mark whose
    /// delete has not returned stays, whether or not the walk listed its row.
    pub fn walked(d: *Deleting, rows: []const scan.SwarmSummary) Leftover {
        var left: Leftover = .{};
        var i: usize = 0;
        while (i < d.n) {
            if (!d.landed[i]) {
                i += 1;
                continue;
            }
            const id = d.ids[i][0..d.lens[i]];
            for (rows) |*r| {
                if (!std.mem.eql(u8, r.idStr(), id)) continue;
                if (left.n == 0) {
                    @memcpy(left.id[0..id.len], id);
                    left.id_len = d.lens[i];
                }
                left.n += 1;
                break;
            }
            d.remove(i); // slot i now holds the last mark, which the loop checks next
        }
        return left;
    }

    fn remove(d: *Deleting, i: usize) void {
        d.n -= 1;
        if (i == d.n) return;
        d.ids[i] = d.ids[d.n];
        d.lens[i] = d.lens[d.n];
        d.landed[i] = d.landed[d.n];
    }
};

fn testRow(id: []const u8) scan.SwarmSummary {
    var r: scan.SwarmSummary = .{};
    @memcpy(r.id[0..id.len], id);
    r.id_len = @intCast(id.len);
    return r;
}

test "a deleting mark ends when its delete fails, or at the first walk after it lands, and never while it is queued" {
    var d: Deleting = .{};
    try std.testing.expect(d.mark("u1/aaaa"));
    try std.testing.expect(d.mark("u1/bbbb"));
    try std.testing.expect(d.mark("cli-run"));
    try std.testing.expect(d.mark("u1/_chat/builds/c1"));

    // A delete that failed hands its row back at once, with no walk in between.
    d.done("u1/aaaa", false);
    try std.testing.expect(!d.has("u1/aaaa"));
    try std.testing.expect(d.has("u1/bbbb") and d.has("cli-run") and d.has("u1/_chat/builds/c1"));

    // A delete that landed keeps its mark while the published roster still lists its row: no flash of the normal row.
    d.done("cli-run", true);
    d.done("u1/_chat/builds/c1", true);
    try std.testing.expect(d.has("cli-run") and d.has("u1/_chat/builds/c1"));

    // The walk after the landings. It no longer lists cli-run, but still lists the chat cast (answered, still on
    // disk), and it lost u1/bbbb's row, whose delete is still queued.
    const rows = [_]scan.SwarmSummary{ testRow("u1/_chat/builds/c1"), testRow("u1/cccc") };
    const left = d.walked(&rows);
    try std.testing.expect(!d.has("cli-run"));
    try std.testing.expect(!d.has("u1/_chat/builds/c1"));
    try std.testing.expect(d.has("u1/bbbb")); // a queued delete keeps its mark whatever the roster shows
    try std.testing.expectEqual(@as(usize, 1), d.n);
    try std.testing.expectEqual(@as(usize, 1), left.n);
    try std.testing.expectEqualStrings("u1/_chat/builds/c1", left.idStr());

    // A walk with nothing landed ends nothing. A report for a run that has no mark (a refused delete) changes nothing.
    try std.testing.expectEqual(@as(usize, 0), d.walked(&rows).n);
    d.done("proj/run1", false);
    d.done("proj/run1", true);
    try std.testing.expect(d.has("u1/bbbb"));
    try std.testing.expectEqual(@as(usize, 1), d.n);

    // Its delete lands; a walk that lists nothing (a data dir that would not open) still ends the mark.
    d.done("u1/bbbb", true);
    try std.testing.expectEqual(@as(usize, 0), d.walked(&.{}).n);
    try std.testing.expectEqual(@as(usize, 0), d.n);
}

test "every roster row can be marked deleting, and a mark that could never match its row is refused" {
    var d: Deleting = .{};
    var nb: [16]u8 = undefined;
    for (0..scan.MAX_SWARMS) |i| {
        try std.testing.expect(d.mark(try std.fmt.bufPrint(&nb, "u1/{x:0>8}", .{i})));
    }
    try std.testing.expect(d.has("u1/00000000") and d.has(try std.fmt.bufPrint(&nb, "u1/{x:0>8}", .{scan.MAX_SWARMS - 1})));
    try std.testing.expect(!d.mark("u1/one-more")); // every slot is taken
    d.done("u1/00000005", false);
    try std.testing.expect(d.mark("u1/one-more")); // and a failed delete's slot is free again
    try std.testing.expect(d.has("u1/00000006")); // the swap-remove kept its neighbours
    try std.testing.expect(!d.mark("u1/one-more")); // already marked

    var e: Deleting = .{};
    const widest = "u1/_chat/builds/" ++ ("c" ** 80); // a roster id fills all 96 bytes
    try std.testing.expectEqual(@as(usize, 96), widest.len);
    try std.testing.expect(e.mark(widest));
    try std.testing.expect(e.has(widest));
    try std.testing.expect(!e.mark(widest ++ "c")); // 97 bytes: no row has that id, and clipped it would name another run
    try std.testing.expect(!e.mark(""));
}

test "a delete's mark and its command enter the Store together, or neither does" {
    const gpa = std.testing.allocator;
    const s = try gpa.create(Store); // Store is far too big for a test stack frame
    defer gpa.destroy(s);
    s.* = .{};

    // A full ring drops the command, so the mark must not go in: nothing would ever end it.
    for (0..CMD_RING - 1) |_| s.pushCmd(mkCmd(.refresh_now, "", ""));
    s.pushDelete("u1/aaaa", true);
    try std.testing.expect(!s.deleting.has("u1/aaaa"));

    // Room for one: the command and its mark go in together.
    _ = s.popCmd().?;
    s.pushDelete("u1/aaaa", true);
    try std.testing.expect(s.deleting.has("u1/aaaa"));
    var last: ?Command = null;
    while (s.popCmd()) |c| last = c;
    try std.testing.expectEqual(CmdKind.delete, last.?.kind);
    try std.testing.expectEqualStrings("u1/aaaa", last.?.idStr());

    // A refused route is queued (its notice comes from the poller) but never marked.
    s.pushDelete("proj/run1", false);
    try std.testing.expect(!s.deleting.has("proj/run1"));
    try std.testing.expectEqualStrings("proj/run1", s.popCmd().?.idStr());

    // A mark that cannot go in queues no delete either.
    s.pushDelete("u1/aaaa", true); // already marked
    try std.testing.expect(s.popCmd() == null);
    try std.testing.expectEqual(@as(usize, 1), s.deleting.n);
}

test "a Garrett key is not dropped silently and its queued copy is cleared after delivery" {
    const a = std.testing.allocator;
    const s = try a.create(Store);
    defer a.destroy(s);
    s.* = .{};
    const key = "gtt_" ++ "a" ** 64;
    try std.testing.expect(s.pushGarrettConnect(key));
    const c = s.popCmd().?;
    try std.testing.expectEqualStrings(key, c.textStr());
    try std.testing.expectEqual(CmdKind.garrett_connect, c.kind);
    for (s.cmds[0].text) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    for (0..CMD_RING - 1) |_| s.pushCmd(mkCmd(.refresh_now, "", ""));
    try std.testing.expect(!s.pushGarrettConnect(key));
}

/// A poller→UI notification. Shown as an in-app toast AND handed to the OS tray (tray.zig).
pub const Notif = struct {
    title: [64]u8 = [_]u8{0} ** 64,
    title_len: u8 = 0,
    body: [180]u8 = [_]u8{0} ** 180,
    body_len: u8 = 0,
    accent: u8 = 0, // 0 info / 1 good / 2 warn — maps to a palette color in the UI
    born_s: f64 = 0, // getTime() when raised, for the auto-dismiss fade
    fresh: bool = false, // not yet delivered to the OS tray

    pub fn titleStr(n: *const Notif) []const u8 {
        return n.title[0..n.title_len];
    }
    pub fn bodyStr(n: *const Notif) []const u8 {
        return n.body[0..n.body_len];
    }
};

/// One overridable provider role (thinking / prompting) in the model trio. Mirrors the base chat_* fields.
/// An unset role (`set` false or a blank model) falls back to the base/coding provider — see resolveProviderFor
/// in chat.zig. The api key is NOT persisted here: like the base chat_key it lives in the OS secret store keyed
/// by the (kind,byok) provider slug, and loadKey copies it into `key`/`key_len` in memory at startup + on save.
pub const RoleCfg = struct {
    set: bool = false, // has the user configured this role? false ⇒ inherit the base/coding provider
    kind: u8 = 0, // 0 local (Ollama) / 1 BYOK (catalog provider) / 2 custom URL — same encoding as chat_kind
    byok: u8 = 0, // catalog.providers index when kind==1
    base: [192]u8 = [_]u8{0} ** 192, // custom endpoint (OpenAI-compatible /v1 root)
    base_len: u8 = 0,
    model: [96]u8 = [_]u8{0} ** 96,
    model_len: u8 = 0,
    cf_account: [64]u8 = [_]u8{0} ** 64,
    cf_account_len: u8 = 0,
    key: [192]u8 = [_]u8{0} ** 192, // in-memory only (from secrets.zig); never written to settings.json
    key_len: u8 = 0,

    pub fn baseStr(r: *const RoleCfg) []const u8 {
        return r.base[0..r.base_len];
    }
    pub fn modelStr(r: *const RoleCfg) []const u8 {
        return r.model[0..r.model_len];
    }
    pub fn keyStr(r: *const RoleCfg) []const u8 {
        return r.key[0..r.key_len];
    }
    pub fn cfAccountStr(r: *const RoleCfg) []const u8 {
        return r.cf_account[0..r.cf_account_len];
    }
};

pub const Settings = struct {
    data_dir: [512]u8 = [_]u8{0} ** 512,
    data_dir_len: u16 = 0,
    port: u16 = 8787,
    // The veil server this desk drives. Empty = the local loopback default (the zero-config primary mode);
    // a non-empty value (IP literal or DNS name) points every server call — poller, deploy, server chat —
    // at a remote veil. Persisted with the settings.
    host: [64]u8 = [_]u8{0} ** 64,
    host_len: u8 = 0,
    // The server target was pinned for this run by the launcher (main.zig AttachTarget): src/main.zig found the data
    // dir already served by another veil and handed that server's port down, so this desk drives THAT server,
    // whatever a persisted settings.json names. While set, the chat thread's loader leaves port and host alone and
    // its saver writes the file's own target back rather than this one. The Settings tab's Apply clears it: a
    // target the user typed is theirs to persist. Never written to settings.json.
    target_pinned: bool = false,
    token: [128]u8 = [_]u8{0} ** 128,
    token_len: u8 = 0,
    token_manual: bool = false, // user pasted+saved a token → don't auto-sync over it
    notify: bool = true,
    theme: u8 = 1, // LEGACY 0 dark / 1 light / 2 matrix — kept only to migrate a pre-workspace settings file
    // The active theme's id (e.g. "dark", "matrix", or a user theme's slug). This SUPERSEDES `theme`: the
    // desk now cycles the whole theme workspace (builtins + user-authored <data>/themes/*.lua), so a fixed
    // u8 can't name a user theme. Empty ⇒ fall back to idForLegacyInt(theme) at load.
    theme_id: [24]u8 = [_]u8{0} ** 24,
    theme_id_len: u8 = 0,

    // --- chat model provider (Settings tab writes, chat thread reads; persisted to .veil-desk) ---
    chat_kind: u8 = 0, // 0 local (Ollama) / 1 BYOK (catalog provider) / 2 custom URL
    chat_byok: u8 = 0, // catalog.providers index when chat_kind==1
    chat_base: [192]u8 = [_]u8{0} ** 192, // custom endpoint (OpenAI-compatible /v1 root)
    chat_base_len: u8 = 0,
    chat_model: [96]u8 = [_]u8{0} ** 96,
    chat_model_len: u8 = 0,
    chat_key: [192]u8 = [_]u8{0} ** 192, // in-memory only; persisted via secrets.zig, never plaintext
    chat_key_len: u8 = 0,
    cf_account: [64]u8 = [_]u8{0} ** 64, // Cloudflare account id — built into the Workers AI base_url (not a secret)
    cf_account_len: u8 = 0,
    // MODEL TRIO: the base chat_* fields above ARE the "coding" model (and, when unified, the model for all
    // three roles). When chat_unified is false, chat_think / chat_prompt override the "thinking" (planning +
    // context housekeeping) and "prompting" (auto-loop self-prompt-back) roles. Default unified = today's
    // single-model behavior; an old settings.json (no trio keys) loads as unified with both roles unset.
    chat_unified: bool = true,
    chat_think: RoleCfg = .{},
    chat_prompt: RoleCfg = .{},
    // CLOUDFLARE DEFAULT (Settings > Models): chat on Workers AI through the Cloudflare login with one model for
    // every role, and no provider, account or key fields to fill. 0 = not decided yet (on when the chat already
    // runs on Workers AI as one model), 1 = on, 2 = off (a custom setup). A Cloudflare login made in this desk
    // turns it on. Persisted as "cf_default".
    cf_default: u8 = 0,
    // chat pane collapse state (persisted with the chat settings)
    chat_left_open: bool = true,
    chat_right_open: bool = true,
    // chat pane widths — user drag-resizable, persisted (defaults match CHAT_LEFT_W/CHAT_RIGHT_W in main.zig)
    chat_left_w: u16 = 230,
    chat_right_w: u16 = 320,
    // Micro-console height, drag-resizable on the horizontal grip above it. It used to be a hardcoded
    // min(280, 42% of the pane) with no way to change it, which is what made the shell unusable: a terminal
    // you cannot make taller than 280px, in a column you cannot widen past 560px, is a peephole.
    chat_con_h: u16 = 280,
    use_garrett: bool = false,
    shell_always_allow: bool = false, // "Bypass" chosen once → the veil's RUN: shell commands skip the approval prompt
    // SPEED MODE (default ON): the chat BUILDS projects itself with its file tools, and casts are quick
    // research sub-agents capped at 2 minutes. OFF = the autonomy posture: the chat may deploy long
    // set-and-forget hiveminds (the original swarm design) for builds and deep work.
    speed_mode: bool = true,
    // DYSLEXIA MODE (default off): swap the proportional UI font for OpenDyslexic (bundled, SIL OFL) —
    // heavy-bottomed letterforms many dyslexic readers find easier to track. The render loop hot-swaps
    // the font atlas whenever this differs from what's applied, so the toggle needs no restart.
    dyslexia: bool = false,
    // TEXT SIZE (percent, 90|100|112|125) and WEIGHT — the rest of the typography customization. Size is
    // draw-time scaling (no atlas rebuild); weight swaps to the face's Bold file like dyslexia swaps face.
    font_scale: u8 = 100,
    font_bold: bool = false,
    // NARRATOR (default off): the app SPEAKS — replies and alerts are read aloud through the OS's own
    // text-to-speech (Windows SAPI / macOS say / espeak), so visually impaired users can operate the app
    // through the chat + their ears with ZERO audio code bundled in this client. Voice input rides the
    // OS dictation layer (Win+H types into the focused input) for the same reason.
    narrator: bool = false,
    // CHAT ENGINE: default LOCAL. Interactive chat runs IN THE DESK (in-process, no poll round-trip), so the
    // AI's tools execute in the client's environment on this machine — not the server's buried sandbox. When ON,
    // a send instead routes to the SERVER-side chat turn (POST /api/v1/chat/convs/:id/messages, rendered by
    // polling /events). Scheduled tasks always run server-side regardless of this — the desk may be closed.
    server_chat: bool = true, // default ON: the brain runs server-side and delegates tools to this client's harness
    // BROWSER WINDOW (default off = headless): when the AI drives a web browser on this machine, show the
    // browser window instead of running it hidden. Persisted, and mirrored to a small prefs file the local
    // browser daemon reads so the next browser session opens in the chosen mode without a restart.
    browser_headful: bool = false,
    // FAST MODE (default OFF = advanced reasoning). Advanced is the veil looking before it plans — a
    // recon pass that grounds the plan in what is actually on disk — and checking mid-task whether the
    // work is still aimed at the goal. Both cost an extra model call. Fast mode skips them for a quicker,
    // cheaper turn, and is sent per-message so it can be flipped without restarting anything.
    fast_reasoning: bool = false,
    // Opt-in tool tree (NL_TOOL_MAP=1), sent per message so toggling needs no server restart.
    tool_map: bool = false,
    // Clef mode: the turn's yes/no decisions go to Cloudflare's Clef model first, on the user's Cloudflare login.
    // ON by default (NL_CLEF=0 seeds it off): it does nothing until the user is logged in to Cloudflare, so logging
    // in is what turns it on. Sent per message so toggling needs no server restart.
    clef: bool = true,
    // MESH SYNC (default on): this desk's shared settings (meshsync.zig lists them) are kept level with the user's
    // other veils through their harness. It does nothing until the user is logged in to Cloudflare and a harness
    // answers. Persisted as "mesh_sync".
    mesh_sync: bool = true,

    pub fn dataDir(s: *const Settings) []const u8 {
        return s.data_dir[0..s.data_dir_len];
    }
    pub fn themeId(s: *const Settings) []const u8 {
        return s.theme_id[0..s.theme_id_len];
    }
    pub fn hostStr(s: *const Settings) []const u8 {
        return s.host[0..s.host_len];
    }

    /// Point this desk at `port` on `host` (empty = the local loopback) and pin the target for the run: the
    /// settings.json loader then keeps its hands off both (chat.zig loadSettings). The launcher's seam, not the UI's.
    pub fn pinTarget(s: *Settings, port: u16, host: []const u8) void {
        s.port = port;
        const n = @min(host.len, s.host.len);
        @memcpy(s.host[0..n], host[0..n]);
        s.host_len = @intCast(n);
        s.target_pinned = true;
    }
    /// Is the Cloudflare default in force? Decided either way it is what the user chose; not decided yet, it is on
    /// for a chat that already runs on Workers AI (`workers_ai_idx` in the catalog) as one model.
    pub fn cfDefaultOn(s: *const Settings, workers_ai_idx: u8) bool {
        return switch (s.cf_default) {
            1 => true,
            2 => false,
            else => s.chat_kind == 1 and s.chat_byok == workers_ai_idx and s.chat_unified,
        };
    }
    pub fn tokenStr(s: *const Settings) []const u8 {
        return s.token[0..s.token_len];
    }
    pub fn chatBase(s: *const Settings) []const u8 {
        return s.chat_base[0..s.chat_base_len];
    }
    pub fn chatModel(s: *const Settings) []const u8 {
        return s.chat_model[0..s.chat_model_len];
    }
    pub fn chatKey(s: *const Settings) []const u8 {
        return s.chat_key[0..s.chat_key_len];
    }
    pub fn cfAccount(s: *const Settings) []const u8 {
        return s.cf_account[0..s.cf_account_len];
    }

    // ---- MODEL TRIO role accessors: role 0 = base/coding (the chat_* fields), 1 = thinking, 2 = prompting ----
    pub fn kindFor(s: *const Settings, role: u8) u8 {
        return switch (role) {
            1 => s.chat_think.kind,
            2 => s.chat_prompt.kind,
            else => s.chat_kind,
        };
    }
    pub fn byokFor(s: *const Settings, role: u8) u8 {
        return switch (role) {
            1 => s.chat_think.byok,
            2 => s.chat_prompt.byok,
            else => s.chat_byok,
        };
    }
    pub fn modelStrFor(s: *const Settings, role: u8) []const u8 {
        return switch (role) {
            1 => s.chat_think.modelStr(),
            2 => s.chat_prompt.modelStr(),
            else => s.chatModel(),
        };
    }
    pub fn keyLenFor(s: *const Settings, role: u8) usize {
        return switch (role) {
            1 => s.chat_think.key_len,
            2 => s.chat_prompt.key_len,
            else => s.chat_key_len,
        };
    }
    /// Set a role's provider kind, marking an override role (1/2) as configured (`set`).
    pub fn setKindFor(s: *Settings, role: u8, v: u8) void {
        switch (role) {
            1 => {
                s.chat_think.kind = v;
                s.chat_think.set = true;
            },
            2 => {
                s.chat_prompt.kind = v;
                s.chat_prompt.set = true;
            },
            else => s.chat_kind = v,
        }
    }
    pub fn setByokFor(s: *Settings, role: u8, v: u8) void {
        switch (role) {
            1 => {
                s.chat_think.byok = v;
                s.chat_think.set = true;
            },
            2 => {
                s.chat_prompt.byok = v;
                s.chat_prompt.set = true;
            },
            else => s.chat_byok = v,
        }
    }
    pub fn setModelFor(s: *Settings, role: u8, m: []const u8) void {
        switch (role) {
            1 => {
                const n = @min(m.len, s.chat_think.model.len);
                @memcpy(s.chat_think.model[0..n], m[0..n]);
                s.chat_think.model_len = @intCast(n);
                s.chat_think.set = true;
            },
            2 => {
                const n = @min(m.len, s.chat_prompt.model.len);
                @memcpy(s.chat_prompt.model[0..n], m[0..n]);
                s.chat_prompt.model_len = @intCast(n);
                s.chat_prompt.set = true;
            },
            else => {
                const n = @min(m.len, s.chat_model.len);
                @memcpy(s.chat_model[0..n], m[0..n]);
                s.chat_model_len = @intCast(n);
            },
        }
    }
    /// Whether an override role (1=thinking, 2=prompting) has its own config. Role 0 (base/coding) is always
    /// "set". An unset override role inherits the coding provider (resolveProviderFor falls back).
    pub fn roleSet(s: *const Settings, role: u8) bool {
        return switch (role) {
            1 => s.chat_think.set,
            2 => s.chat_prompt.set,
            else => true,
        };
    }
};

// ------------------------------------------------------------------------------------ chat state

// 128, up from 64: the ring is the user's ONLY scrollback (the renderer draws from it), and an agentic turn
// mints tool notes and thoughts fast enough that 64 evicted the conversation's start mid-session — the
// reported "my chat slowly disappears" bug. RAM cost ~13KB/slot (ChatMsg), so doubling buys real scrollback
// for ~830KB. The full transcript additionally survives on disk in the append-only <conv>.hist archive
// (chat.zig persistArchiveMsg) — eviction now trims only what is RENDERED, never what is KEPT.
pub const MAX_CHAT_MSGS = 128;
pub const MAX_CONVS = 32;
pub const MAX_CASTS = 6;
pub const CAST_TAIL = 40;
pub const STREAM_CAP = 16384; // in-flight reply buffer — UI-side snapshot buffers MUST use this same constant
pub const MAX_OLLAMA_MODELS = 48;
pub const METRIC_RING = 120; // performance samples for the chat Metrics tab. 120, not 60: the server path now
//                              records one sample per LLM CALL (a trio turn is several), so a 60-slot ring held
//                              only a handful of turns and a per-model breakdown had almost nothing to average.
pub const MAX_METRIC_MODELS = 8; // distinct models the ring can attribute samples to (a trio, plus headroom for
//                                  a mid-session model change and the same id served by two providers)
pub const METRIC_MODEL_NONE: u8 = 0xFF; // TurnMetric.model sentinel — this sample carries NO model identity
pub const METRIC_ROLE_NONE: u8 = 0xFF; // TurnMetric.role sentinel — the role field was ABSENT, or carried a name
//                                        this build does not know. Deliberately distinct from 0 (coding):
//                                        folding an unrecognised role into coding would silently mis-attribute
//                                        every call routed to a role added to the server's enum after this desk
//                                        shipped, and adding an enum tag is exactly the kind of change made here.
pub const METRIC_KIND_SERVER: u8 = 0xFF; // MetricModel.prov_kind sentinel — the SERVER resolved the provider,
//                                          not this client, so no local kind/byok pair describes it
pub const METRIC_MODEL_NAME_MAX = 96; // MetricModel.name capacity. Named so internMetricModel's LOOKUP key and
//                                       its STORED key are cut to the same length — see internMetricModel.

/// One model the metric ring attributes samples to. INTERNED rather than embedded in every sample: a u8 index
/// costs 1 byte in each of the METRIC_RING slots, where a 96-byte name inline would cost ~11KB inside the
/// fixed-size, always-resident Store — for what is at most a handful of distinct models. Keyed by (name,
/// provider) so the same model id served locally and server-side stays two honest rows instead of one blended
/// average.
pub const MetricModel = struct {
    name: [METRIC_MODEL_NAME_MAX]u8 = [_]u8{0} ** METRIC_MODEL_NAME_MAX,
    name_len: u8 = 0,
    prov_kind: u8 = 0, // 0 local (Ollama) / 1 BYOK catalog / 2 custom URL / METRIC_KIND_SERVER
    prov_byok: u8 = 0, // catalog.providers index when prov_kind == 1
    pub fn nameStr(m: *const MetricModel) []const u8 {
        return m.name[0..m.name_len];
    }
};

/// One completed LLM call's performance sample — the raw material for the Metrics tab's live graphs.
pub const TurnMetric = struct {
    first_byte_ms: u32 = 0, // ms to the first token — MEANINGLESS unless `streamed`; see below
    total_ms: u32 = 0, // wall-clock for the whole call
    out_chars: u32 = 0, // characters produced (a ~4x proxy for output tokens)
    tok_per_s: f32 = 0, // approx output tokens/sec (out_chars/4 over the generation window)
    tools: u16 = 0, // tool calls fired on this turn
    // Turn tag = @intFromEnum(chat.Turn), which has NO explicit tag values: 0 idle / 1 user / 2 collect /
    // 3 tool_follow / 4 reflect / 5 loop_infer / 6 consolidate. (The old comment here started at "0 user" and
    // was off by one against that enum — anything decoding it named the wrong turn kind.)
    kind: u8 = 0,
    model: u8 = METRIC_MODEL_NONE, // index into Store.metric_models, or METRIC_MODEL_NONE when unattributed
    role: u8 = 0, // the trio role this call was routed to: 0 coding / 1 thinking / 2 prompting, or
    //               METRIC_ROLE_NONE when the frame named a role this build does not recognise
    ok: bool = true, // completed vs errored
    // Did this call actually STREAM? Only then is first_byte_ms a real time-to-first-byte. Exactly one call per
    // server-side inference (the "chat" call, via completeStream) streams; the others go through blocking
    // llm.complete and report fb_ms == ms — total call time wearing a first-byte label. Consumers MUST NOT mix
    // the two: a non-streamed sample still counts toward calls / tok-s / success / call-time, and is EXCLUDED
    // from the first-byte average and the first-byte chart. DEFAULTS FALSE, which is also how a frame from an
    // older server (no "streamed" field) must be read — we cannot vouch for that number, so we don't publish it.
    streamed: bool = false,
};

/// One locally-installed Ollama model name (from GET /api/tags), for the Settings model dropdown.
pub const OllamaModel = struct {
    name: [96]u8 = [_]u8{0} ** 96,
    name_len: u8 = 0,
    pub fn nameStr(m: *const OllamaModel) []const u8 {
        return m.name[0..m.name_len];
    }
};

/// .thought is the veil's reasoning trace — rendered EXPANDED when it arrives (collapsible per row, and the
/// collapse sticks) and EXCLUDED from the prompt history (the model must never re-read its own prior reasoning
/// as answer text). Persisted as "r":3.
pub const ChatRole = enum(u8) { user, veil, cast_note, thought };

/// One chat message of the ACTIVE conversation. Fixed-size like everything else in the Store; the chat
/// thread owns the full history on disk, this is the render copy.
pub const ChatMsg = struct {
    role: ChatRole = .user,
    // STABLE IDENTITY for UI state that must outlive a row's POSITION. The message array shifts under the UI:
    // a reasoning trace is inserted BEFORE the answer it produced (insertMsgBefore) and the 64-slot ring evicts
    // from the front — both renumber every row after the edit. Expand/collapse keyed by index therefore snapped
    // shut (or jumped to a different block) mid-turn; keyed by uid it survives. 0 = no identity assigned.
    uid: u32 = 0,
    text: [12288]u8 = [_]u8{0} ** 12288, // 12K: long LLM answers (reasoning + tables/code) need the headroom
    text_len: u16 = 0,
    img: [512]u8 = [_]u8{0} ** 512, // SOURCE path of an image attached to this message (user bubble); persisted so it re-renders on load
    img_len: u16 = 0,

    pub fn textStr(m: *const ChatMsg) []const u8 {
        return m.text[0..m.text_len];
    }
    pub fn imgStr(m: *const ChatMsg) []const u8 {
        return m.img[0..m.img_len];
    }
};

pub const ConvRow = struct {
    // 64: the server conv-id ceiling (safeSeg). 32 TRUNCATED scheduled_* run ids (34-39 chars) in the list, so
    // selecting one loaded an empty chat and deleting one deleted a nonexistent id — "cannot delete" live bug.
    id: [64]u8 = [_]u8{0} ** 64, // file basename under .veil-desk/chats (no extension)
    id_len: u8 = 0,
    title: [64]u8 = [_]u8{0} ** 64,
    title_len: u8 = 0,
    mtime_s: i64 = 0,

    pub fn idStr(c: *const ConvRow) []const u8 {
        return c.id[0..c.id_len];
    }
    pub fn titleStr(c: *const ConvRow) []const u8 {
        return c.title[0..c.title_len];
    }
};

pub const CastStatus = enum(u8) { deploying, running, collecting, finishing, done, failed };

/// One swarm cast fired from the chat, for the right-hand activity pane.
pub const CastRow = struct {
    run: [96]u8 = [_]u8{0} ** 96, // rel path under data ("u1/<hex>") once resolved; hex id before that
    run_len: u8 = 0,
    goal: [120]u8 = [_]u8{0} ** 120,
    goal_len: u8 = 0,
    status: CastStatus = .deploying,
    round: i64 = 0,
    pct: i32 = -1,
    last: [180]u8 = [_]u8{0} ** 180, // most recent act line
    last_len: u8 = 0,

    pub fn runStr(c: *const CastRow) []const u8 {
        return c.run[0..c.run_len];
    }
    pub fn goalStr(c: *const CastRow) []const u8 {
        return c.goal[0..c.goal_len];
    }
    pub fn lastStr(c: *const CastRow) []const u8 {
        return c.last[0..c.last_len];
    }
};

pub const PlanStatus = enum(u8) { pending, active, done };

/// One subtask of the ACTIVE conversation's server plan-board ({conv}/plan.jsonl), for the right-hand activity
/// pane's checklist. Chat thread writes (watchPlan), UI reads — the same one-writer/one-reader discipline as casts.
pub const PlanRow = struct {
    text: [160]u8 = [_]u8{0} ** 160,
    text_len: u8 = 0,
    route: [12]u8 = [_]u8{0} ** 12, // "hive" | "research" | "inline"
    route_len: u8 = 0,
    status: PlanStatus = .pending,

    pub fn textStr(p: *const PlanRow) []const u8 {
        return p.text[0..p.text_len];
    }
    pub fn routeStr(p: *const PlanRow) []const u8 {
        return p.route[0..p.route_len];
    }
};
pub const MAX_PLAN = 32; // == the server plan-board's MAX_TASKS cap

/// One TASK: a program the veil started on this machine and is waiting on — the delegated tool the chat thread
/// is running (or has queued) for a server turn. The right pane's Tasks tab lists these with their elapsed time
/// and a Cancel, so a long wait (a poll, a build, a script) is visible and stoppable without stopping the whole
/// turn. Chat thread writes (publishTasks, every tick while one runs), UI reads — the casts/plan discipline.
pub const TaskRow = struct {
    id: [160]u8 = [_]u8{0} ** 160, // the server's tool call id — what a cancel names
    id_len: u8 = 0,
    tool: [64]u8 = [_]u8{0} ** 64,
    tool_len: u8 = 0,
    detail: [120]u8 = [_]u8{0} ** 120, // what it is doing, from its args (a poll's target, a script's first line)
    detail_len: u8 = 0,
    elapsed_s: i64 = 0, // seconds since launch (0 while queued)
    queued: bool = false, // waiting its turn behind the running one
    foreground: bool = true, // belongs to the conversation on screen (false: a background chat's turn)

    pub fn idStr(r: *const TaskRow) []const u8 {
        return r.id[0..r.id_len];
    }
    pub fn toolStr(r: *const TaskRow) []const u8 {
        return r.tool[0..r.tool_len];
    }
    pub fn detailStr(r: *const TaskRow) []const u8 {
        return r.detail[0..r.detail_len];
    }
};
pub const MAX_TASKS = 32; // the chat thread's running delegated tools (MAX_DELEG, 8) + its queue (DELEG_Q, 24)

pub const MAX_SCHED = 32;
pub const MAX_CF_MODELS = 64; // live Workers AI models fetched from the connected Cloudflare account

/// One task (poller writes from GET /api/v1/sched; the Tasks tab reads). Raw schedule fields are kept —
/// the UI composes the human summary ("every 30m" / "daily 09:00") at draw time, so the row never goes
/// stale against a clock the poller doesn't re-publish. prompt/details are FULL-fidelity (the Field cap,
/// 1200 bytes) because the edit form must round-trip them verbatim — a clipped preview would silently
/// truncate the task on the first save. Draw code snapshots the slim SchedRowView, never whole rows.
pub const SchedRow = struct {
    id: [64]u8 = [_]u8{0} ** 64,
    id_len: u8 = 0,
    name: [64]u8 = [_]u8{0} ** 64,
    name_len: u8 = 0,
    kind: u8 = 0, // 0 once / 1 every / 2 daily — mirrors the task's "kind"
    at: i64 = 0, // epoch of the one-shot run (kind once)
    every_min: u32 = 0, // interval minutes (kind every)
    hm: [8]u8 = [_]u8{0} ** 8, // "HH:MM" (kind daily)
    hm_len: u8 = 0,
    enabled: bool = true,
    next_due: i64 = 0,
    last_run: i64 = 0,
    runs: u32 = 0,
    last_conv: [64]u8 = [_]u8{0} ** 64, // the newest scheduled_* conversation this task produced
    last_conv_len: u8 = 0,
    prompt: [1200]u8 = [_]u8{0} ** 1200, // the FULL prompt (edit round-trip; rows draw a clipped preview)
    prompt_len: u16 = 0,
    details: [1200]u8 = [_]u8{0} ** 1200, // full key-details block, same reason
    details_len: u16 = 0,
    base_url: [192]u8 = [_]u8{0} ** 192, // per-task provider override ("" = server resolves its default)
    base_url_len: u8 = 0,
    model: [96]u8 = [_]u8{0} ** 96,
    model_len: u8 = 0,
    recent: [340]u8 = [_]u8{0} ** 340, // run HISTORY: comma-joined conv ids, newest first (server caps at 5)
    recent_len: u16 = 0,

    pub fn idStr(s: *const SchedRow) []const u8 {
        return s.id[0..s.id_len];
    }
    pub fn nameStr(s: *const SchedRow) []const u8 {
        return s.name[0..s.name_len];
    }
    pub fn hmStr(s: *const SchedRow) []const u8 {
        return s.hm[0..s.hm_len];
    }
    pub fn lastConvStr(s: *const SchedRow) []const u8 {
        return s.last_conv[0..s.last_conv_len];
    }
    pub fn promptStr(s: *const SchedRow) []const u8 {
        return s.prompt[0..s.prompt_len];
    }
    pub fn detailsStr(s: *const SchedRow) []const u8 {
        return s.details[0..s.details_len];
    }
    pub fn baseUrlStr(s: *const SchedRow) []const u8 {
        return s.base_url[0..s.base_url_len];
    }
    pub fn modelStr(s: *const SchedRow) []const u8 {
        return s.model[0..s.model_len];
    }
    pub fn recentStr(s: *const SchedRow) []const u8 {
        return s.recent[0..s.recent_len];
    }
};

/// What the task LIST rows actually draw — a slim per-row snapshot (~0.5KB vs the ~3KB full SchedRow), so
/// the draw functions' copy-out-under-lock pattern stays cheap on the render thread's stack now that
/// SchedRow carries full-fidelity prompt/details for the edit form.
pub const SchedRowView = struct {
    id: [64]u8 = [_]u8{0} ** 64,
    id_len: u8 = 0,
    name: [64]u8 = [_]u8{0} ** 64,
    name_len: u8 = 0,
    kind: u8 = 0,
    at: i64 = 0,
    every_min: u32 = 0,
    hm: [8]u8 = [_]u8{0} ** 8,
    hm_len: u8 = 0,
    enabled: bool = true,
    next_due: i64 = 0,
    runs: u32 = 0,
    last_conv: [64]u8 = [_]u8{0} ** 64,
    last_conv_len: u8 = 0,
    prompt: [96]u8 = [_]u8{0} ** 96, // clipped preview for the row subtitle
    prompt_len: u8 = 0,

    pub fn of(r: *const SchedRow) SchedRowView {
        var v = SchedRowView{
            .id = r.id,
            .id_len = r.id_len,
            .name = r.name,
            .name_len = r.name_len,
            .kind = r.kind,
            .at = r.at,
            .every_min = r.every_min,
            .hm = r.hm,
            .hm_len = r.hm_len,
            .enabled = r.enabled,
            .next_due = r.next_due,
            .runs = r.runs,
            .last_conv = r.last_conv,
            .last_conv_len = r.last_conv_len,
        };
        const pn: usize = @min(r.prompt_len, v.prompt.len);
        @memcpy(v.prompt[0..pn], r.prompt[0..pn]);
        v.prompt_len = @intCast(pn);
        return v;
    }
    pub fn idStr(s: *const SchedRowView) []const u8 {
        return s.id[0..s.id_len];
    }
    pub fn nameStr(s: *const SchedRowView) []const u8 {
        return s.name[0..s.name_len];
    }
    pub fn hmStr(s: *const SchedRowView) []const u8 {
        return s.hm[0..s.hm_len];
    }
    pub fn lastConvStr(s: *const SchedRowView) []const u8 {
        return s.last_conv[0..s.last_conv_len];
    }
    pub fn promptStr(s: *const SchedRowView) []const u8 {
        return s.prompt[0..s.prompt_len];
    }
};

test "SchedRowView.of clips the full prompt to a preview and carries every draw field" {
    var full = SchedRow{};
    @memcpy(full.id[0..7], "task-01");
    full.id_len = 7;
    @memcpy(full.name[0..5], "probe");
    full.name_len = 5;
    full.kind = 1;
    full.every_min = 30;
    full.enabled = false;
    full.next_due = 12345;
    full.runs = 7;
    @memcpy(full.last_conv[0..10], "scheduled_");
    full.last_conv_len = 10;
    // a prompt longer than the 96-byte preview window must CLIP, never overflow or drop the row
    for (0..300) |i| full.prompt[i] = 'p';
    full.prompt_len = 300;
    const v = SchedRowView.of(&full);
    try std.testing.expectEqualStrings("task-01", v.idStr());
    try std.testing.expectEqualStrings("probe", v.nameStr());
    try std.testing.expectEqual(@as(u8, 1), v.kind);
    try std.testing.expectEqual(@as(u32, 30), v.every_min);
    try std.testing.expectEqual(false, v.enabled);
    try std.testing.expectEqual(@as(i64, 12345), v.next_due);
    try std.testing.expectEqual(@as(u32, 7), v.runs);
    try std.testing.expectEqualStrings("scheduled_", v.lastConvStr());
    try std.testing.expectEqual(@as(usize, 96), v.promptStr().len);
}

// --- LLM usage metrics (poller writes from GET /api/v1/metrics/llm; the Dashboard reads) ---

pub const MAX_LLM_MODELS = 16;
pub const LLM_DAYS = 14; // mirrors the server's aggregation window (worker/metrics.zig DAYS)

/// One (model, provider-host) usage aggregate — everything the Dashboard's breakdown table shows.
pub const LlmModelRow = struct {
    model: [96]u8 = [_]u8{0} ** 96,
    model_len: u8 = 0,
    base: [96]u8 = [_]u8{0} ** 96, // provider HOST only (never a path, never a key)
    base_len: u8 = 0,
    calls: u64 = 0,
    tin: u64 = 0,
    tout: u64 = 0,
    secs: u64 = 0, // summed wall seconds of the turns — tout/secs = observed generation speed
    last_ts: i64 = 0,

    pub fn modelStr(s: *const LlmModelRow) []const u8 {
        return s.model[0..s.model_len];
    }
    pub fn baseStr(s: *const LlmModelRow) []const u8 {
        return s.base[0..s.base_len];
    }
};

/// One local day of activity (the 14-day bars). `day` = local epoch-day from the server.
pub const LlmDay = struct { day: i64 = 0, tin: u64 = 0, tout: u64 = 0, calls: u64 = 0 };

pub const ChatCmdKind = enum { none, send, steer_turn, new_conv, branch_conv, select_conv, rename_conv, delete_conv, stop_cast, save_settings, save_key, console_run, console_cancel, loop_kick, stop_turn, chat_open_file, chat_open_folder, forget_mem, console_approve, console_deny, prop_accept, prop_reject, set_github_pat, set_github_user, task_cancel };

// ---- SUB-CHAT id convention (LOCAL TWIN of the server's chat/paths.zig branchParts/branchRoot — kept
// verbatim so the two mappings can never drift). A sub-chat's conv id is "<parent>__s<N>" (N = 1..5):
// it shares the parent's build tree server-side and its memory scope is a family child. The desk shows
// sub-chats as TABS inside the primary chat, never as top-level rail rows.
pub const MAX_BRANCHES: u8 = 5;
pub const BranchConvParts = struct { parent: []const u8, n: u8 };
pub fn branchConvParts(conv: []const u8) ?BranchConvParts {
    const mark = std.mem.lastIndexOf(u8, conv, "__s") orelse return null;
    if (mark == 0) return null;
    const digits = conv[mark + 3 ..];
    if (digits.len != 1 or digits[0] < '1' or digits[0] > '0' + MAX_BRANCHES) return null;
    return .{ .parent = conv[0..mark], .n = digits[0] - '0' };
}
pub fn branchConvRoot(conv: []const u8) []const u8 {
    return if (branchConvParts(conv)) |bp| bp.parent else conv;
}

// ---- THE FAMILY VIEW (NL_FAMILY_VIEW in the desk's environment, default ON): the server's GET
// /api/v1/chat/convs/:id/family, polled by the poller while a chat is on screen. The server names every member by its
// conv id and the slot comes from branchConvParts above, so the desk parses no grammar of its own.
pub const FAMILY_MAX: usize = 1 + MAX_BRANCHES;
/// A member's status as the server words it (src/worker/chat/family.zig Status). `none` = no reading yet.
pub const FamStatus = enum(u8) { none, running, finished, failed, interrupted, empty, unknown };

/// The server's status word as a FamStatus; a word the desk does not know reads `unknown`, never a guess.
pub fn famStatusOf(word: []const u8) FamStatus {
    inline for (.{ .running, .finished, .failed, .interrupted, .empty, .unknown }) |st| {
        if (std.mem.eql(u8, word, @tagName(st))) return st;
    }
    return .unknown;
}

/// One member of the on-screen family, as the last poll read it.
pub const FamMember = struct {
    conv: [64]u8 = undefined,
    conv_len: u8 = 0,
    status: FamStatus = .none,
    title: [80]u8 = undefined, // the server clips a title to 80 bytes (family.TITLE_MAX)
    title_len: u8 = 0,
    answer: [240]u8 = undefined, // a tooltip's share of the server's 500-byte answer
    answer_len: u8 = 0,

    pub fn convStr(m: *const FamMember) []const u8 {
        return m.conv[0..m.conv_len];
    }
    pub fn titleStr(m: *const FamMember) []const u8 {
        return m.title[0..m.title_len];
    }
    pub fn answerStr(m: *const FamMember) []const u8 {
        return m.answer[0..m.answer_len];
    }
};

/// The newest family ledger records the desk keeps (the server's NL_FAMILY_MSG; the route sends up to 20).
pub const FAMILY_LOG_MAX: usize = 8;

/// One family ledger record as the route sent it: who wrote to whom, of what kind, and the head of what it said.
pub const FamLog = struct {
    seq: u64 = 0,
    kind: [12]u8 = undefined,
    kind_len: u8 = 0,
    from: [64]u8 = undefined,
    from_len: u8 = 0,
    to: [64]u8 = undefined,
    to_len: u8 = 0,
    text: [160]u8 = undefined,
    text_len: u8 = 0,
    /// a done record's status was "failed"
    failed: bool = false,

    pub fn kindStr(l: *const FamLog) []const u8 {
        return l.kind[0..l.kind_len];
    }
    pub fn fromStr(l: *const FamLog) []const u8 {
        return l.from[0..l.from_len];
    }
    pub fn toStr(l: *const FamLog) []const u8 {
        return l.to[0..l.to_len];
    }
    pub fn textStr(l: *const FamLog) []const u8 {
        return l.text[0..l.text_len];
    }
};

/// NL_FAMILY_VIEW read the way the server reads every family flag (src/worker/chat/family.zig flagOn): on when set,
/// non-empty, not starting with '0' and not "off". A desk twin, because the desk does not link the server's
/// family.zig; its test lists the server test's cases one for one.
pub fn familyFlagOn(value: ?[]const u8) bool {
    const v = value orelse return false;
    return v.len > 0 and v[0] != '0' and !std.ascii.eqlIgnoreCase(v, "off");
}

/// One durable memory the chat AI keeps for the user (a key, login, preference, fact). The value lives in
/// neuron-db (the chat's local hippocampus, used for relevance recall) mirrored to memories.jsonl for display.
/// This is a LOCAL, single-user store — secrets are fine to hold in plaintext here per the user's direction.
pub const MemRow = struct {
    cat: [24]u8 = [_]u8{0} ** 24, // one-word category: key / login / preference / fact
    cat_len: u8 = 0,
    text: [280]u8 = [_]u8{0} ** 280, // the remembered content
    text_len: u16 = 0,
    pub fn catStr(m: *const MemRow) []const u8 {
        return m.cat[0..m.cat_len];
    }
    pub fn textStr(m: *const MemRow) []const u8 {
        return m.text[0..m.text_len];
    }
};

/// A learning proposal awaiting HUMAN review (the background judge writes these into quarantine
/// "-proposed" neuron scopes, never into the live ones; accepting promotes, rejecting discards).
pub const PropRow = struct {
    scope: u8 = 0, // 0 = playbook (operational lesson), 1 = skill (procedure), 2 = user (working model)
    text: [420]u8 = [_]u8{0} ** 420, // proposal text incl. its "| evidence: ..." grounding tail
    text_len: u16 = 0,
    pub fn textStr(p: *const PropRow) []const u8 {
        return p.text[0..p.text_len];
    }
};

/// A SWARM LINEAGE's quarantined proposal (the end-of-run judge's lesson/skill, or a mined habit), read from the
/// server's /api/v1/lineages/<id>/proposals. Unlike PropRow (the desk chat's own brain, decided on the chat
/// thread) these are decided by the poller over HTTP, and the server matches the EXACT stored text — so `text`
/// holds a whole judge line (<= 600 chars + its evidence tail), never a clipped one.
pub const LinPropRow = struct {
    lineage: [64]u8 = [_]u8{0} ** 64, // the lineage slug (the server's _lineage/<slug> dir name)
    lineage_len: u8 = 0,
    scope: [24]u8 = [_]u8{0} ** 24, // lessons-proposed / skills-proposed / habits-proposed
    scope_len: u8 = 0,
    kind: u8 = 0, // 0 = lesson, 1 = skill, 2 = habit, 3 = fact
    text: [900]u8 = [_]u8{0} ** 900,
    text_len: u16 = 0,
    pub fn lineageStr(p: *const LinPropRow) []const u8 {
        return p.lineage[0..p.lineage_len];
    }
    pub fn scopeStr(p: *const LinPropRow) []const u8 {
        return p.scope[0..p.scope_len];
    }
    pub fn textStr(p: *const LinPropRow) []const u8 {
        return p.text[0..p.text_len];
    }
};
pub const MAX_LIN_PROPS = 16;

/// One swarm LINEAGE as the server reports it (/api/v1/lineages + /api/v1/lineages/<id>): what it has learned, what
/// waits for review, and its newest casts oldest-first, so the Lineages view can show whether it is getting better.
pub const LINEAGE_HIST = 24;
pub const LineageRow = struct {
    id: [64]u8 = [_]u8{0} ** 64,
    id_len: u8 = 0,
    lessons: u32 = 0,
    facts: u32 = 0,
    skills: u32 = 0,
    playbook: u32 = 0,
    pending: u32 = 0,
    rejected: u32 = 0,
    casts: u32 = 0, // every cast on record (the history below keeps the newest LINEAGE_HIST)
    hist_n: u8 = 0,
    hist_pct: [LINEAGE_HIST]u8 = [_]u8{0} ** LINEAGE_HIST, // engine best round score per cast
    hist_rounds: [LINEAGE_HIST]u16 = [_]u16{0} ** LINEAGE_HIST,
    hist_tok_k: [LINEAGE_HIST]u32 = [_]u32{0} ** LINEAGE_HIST, // input tokens per cast, thousands
    hist_prop: [LINEAGE_HIST]u8 = [_]u8{0} ** LINEAGE_HIST, // proposals the cast added for review
    last_t: i64 = 0, // unix seconds of the newest cast (0 = none yet)
    pub fn idStr(r: *const LineageRow) []const u8 {
        return r.id[0..r.id_len];
    }
};
pub const MAX_LINEAGES = 16;

/// A UI→chat-thread command; same copy-by-value ring discipline as Command.
pub const ChatCommand = struct {
    kind: ChatCmdKind = .none,
    id: [96]u8 = [_]u8{0} ** 96, // conversation id or cast run rel-path
    id_len: u8 = 0,
    text: [4096]u8 = [_]u8{0} ** 4096, // message text (up to the large-model input budget) / new title / api key
    text_len: u16 = 0,
    // Optional image attachment for a .send: the SOURCE file PATH (base64 is too big for this ring's buffers and
    // textures are GL-thread-only, so the chat thread reads + encodes the file from this path). Empty = none.
    attach_path: [512]u8 = [_]u8{0} ** 512,
    attach_path_len: u16 = 0,

    pub fn idStr(c: *const ChatCommand) []const u8 {
        return c.id[0..c.id_len];
    }
    pub fn textStr(c: *const ChatCommand) []const u8 {
        return c.text[0..c.text_len];
    }
    pub fn attachStr(c: *const ChatCommand) []const u8 {
        return c.attach_path[0..c.attach_path_len];
    }
};

const CMD_RING = 32;
const NOTIF_RING = 8;
const CHAT_CMD_RING = 8;

pub const Store = struct {
    mu: SpinLock = .{},

    // --- server / fleet (poller writes) ---
    server_online: bool = false,
    // True once the chat thread finished loadSettings (whether or not a settings file existed) — the
    // Settings tab seeds its editable host/port fields from persisted values exactly once, gated on this
    // so a first render can't capture pre-load defaults.
    settings_loaded: bool = false,
    server_version: [16]u8 = [_]u8{0} ** 16,
    server_version_len: u8 = 0,
    fleet_swarms: i32 = 0,
    fleet_live: i32 = 0,
    fleet_minds: i32 = 0,
    fleet_headroom: i32 = 0,
    last_refresh_s: i64 = 0,

    // --- roster (poller writes) ---
    swarms: [scan.MAX_SWARMS]scan.SwarmSummary = undefined,
    swarm_count: usize = 0,
    deleting: Deleting = .{}, // rows showing "deleting...": the UI marks one with its delete, the poller ends it

    // --- selected swarm detail (poller writes when selection set) ---
    selected: [96]u8 = [_]u8{0} ** 96,
    selected_len: u8 = 0,
    events: [scan.MAX_LOG]scan.Ev = undefined,
    event_count: usize = 0,
    metrics: scan.Metrics = .{},

    // --- selected swarm's built files (poller writes; Files tab reads) ---
    files: [scan.MAX_FILES]scan.FileRow = undefined,
    file_count: usize = 0,
    sel_file: [128]u8 = [_]u8{0} ** 128, // which file the Files viewer is showing (rel to work/)
    sel_file_len: u8 = 0,
    file_content: [1 << 14]u8 = undefined, // up to 16KB of the selected file, for the viewer
    file_content_len: usize = 0,
    file_content_trunc: bool = false,
    sel_config: scan.SwarmConfig = .{}, // the selected swarm's manifest + blueprint (Details tab: the exact
    //                                     prompt + configuration the run was given)

    // --- settings (UI writes, poller reads) ---
    settings: Settings = .{},

    // --- locally-installed Ollama models (chat thread writes from /api/tags; Settings reads) ---
    ollama_models: [MAX_OLLAMA_MODELS]OllamaModel = undefined,
    ollama_model_count: usize = 0,

    // --- judge proposals awaiting review (chat thread writes; Memory pane reads) ---
    chat_props: [12]PropRow = undefined,
    chat_prop_count: usize = 0,

    // --- swarm-lineage proposals awaiting review (poller writes; the Swarm tab's Lineages view reads) ---
    lin_props: [MAX_LIN_PROPS]LinPropRow = undefined,
    lin_prop_count: usize = 0,
    // --- swarm lineages + their cast history (poller writes; the Swarm tab's Lineages view reads) ---
    lineages: [MAX_LINEAGES]LineageRow = undefined,
    lineage_count: usize = 0,
    lineages_seen: bool = false, // at least one listing landed (distinguishes "none yet" from "not asked yet")

    // --- chat (chat thread writes, UI reads; UI writes the command ring) ---
    convs: [MAX_CONVS]ConvRow = undefined,
    conv_count: usize = 0,
    conv_active: [64]u8 = [_]u8{0} ** 64, // 64 = the conv-id ceiling (a scheduled_* run id is 34-39 chars)
    conv_active_len: u8 = 0,
    msgs: [MAX_CHAT_MSGS]ChatMsg = undefined,
    msg_count: usize = 0,
    msg_uid_next: u32 = 1, // monotonic ChatMsg.uid source (see ChatMsg.uid); never hands out 0
    stream_text: [STREAM_CAP]u8 = undefined, // the in-flight assistant reply, grown as deltas land (16K: don't clip long answers)
    stream_len: usize = 0,
    stream_reason: [4096]u8 = undefined, // the in-flight reasoning (thinking), shown live line-by-line
    stream_reason_len: usize = 0,
    stream_draft: bool = false, // the in-flight content is a PRE-FINAL draft (a self-check will follow / is
    //                             running) — the UI renders it as thinking, never as a delivered answer
    chat_busy: bool = false, // a model turn is in flight (Send disabled)
    chat_loop: bool = false, // full-auto: the AI writes + sends its own next message until DONE or the cap (runtime only)
    chat_server_turn: bool = false, // a SERVER-side chat turn is currently in flight (mirror of Chat.sc_active) —
    //                                 the input row reads this to enable "type + Enter = steer the running turn"
    chat_loop_afk: bool = false, // THIRD TIER (double-click the toggle): the loop NEVER backs itself out —
    //                              DONE, failures, caps, cast pauses, and questions all reset their budget
    //                              instead of stopping; runs until the user clicks it off or hits Stop
    //                              (runtime only; afk implies chat_loop armed)
    // GOAL MODE as the server reports it (`goal` frames, src/worker/chat/goal.zig): while a goal turn is running the
    // status row shows these in place of the auto-loop label (chat thread writes, UI reads).
    chat_goal_live: bool = false,
    chat_goal_iter: u32 = 0,
    chat_goal_improved: u32 = 0,
    goto_conv: [64]u8 = undefined, // POLLER→RENDER hand-off: open this conversation in Chat (a run-now's minted
    goto_conv_len: u8 = 0, //         scheduled_* conv); the render loop consumes it once per set
    chat_status: [96]u8 = [_]u8{0} ** 96, // "thinking…" / "casting…" / "watching r3 42%"
    /// Heartbeats (nap.zig): the nap.nowMs reading up to which each worker is accounted for - its last
    /// tick, or the end of a request ceiling it declared before a call that may block. Only the worker writes
    /// its own; the UI reads chat_beat_ms for the chat status line and poll_beat_ms for the titlebar, so a wedged
    /// worker shows as "silent for Ns" instead of a frozen status. 0 = not started.
    chat_beat_ms: std.atomic.Value(i64) = .init(0),
    poll_beat_ms: std.atomic.Value(i64) = .init(0),
    chat_status_len: u8 = 0,
    // Chat FILES inner tab — files produced inside THIS chat's own build dir ({conv}/work). The chat worker scans
    // + publishes here (mirrors the swarm-file viewer's `files` channel, but scoped to the conversation).
    chat_files: [scan.MAX_FILES]scan.FileRow = undefined,
    chat_file_count: usize = 0,
    chat_sel_file: [128]u8 = [_]u8{0} ** 128,
    chat_sel_file_len: usize = 0,
    chat_file_content: [1 << 14]u8 = undefined, // up to 16KB of the selected file, for the viewer
    chat_file_content_len: usize = 0,
    chat_file_content_trunc: bool = false,
    // Chat MEMORY tab — durable things the AI remembers for the user (keys, logins, preferences, facts). The chat
    // worker publishes these from memories.jsonl; neuron-db holds the same facts for relevance recall into prompts.
    chat_mem: [128]MemRow = undefined,
    chat_mem_count: usize = 0,
    // Micro-console (below Swarm activity): two independent shell sessions — "You" (the user drives it) and
    // "Veil" (the AI drives it via RUN:). Each keeps a scrollback ring the chat worker appends command output to.
    console_you: [16384]u8 = undefined,
    console_you_len: usize = 0,
    console_ai: [16384]u8 = undefined,
    console_ai_len: usize = 0,
    console_busy_you: bool = false,
    console_busy_ai: bool = false,
    console_show_veil: bool = false, // one-shot: the AI ran a RUN: — the UI flips to the Veil tab, then clears it
    // Command-approval gate: a veil RUN: shell command PARKS here awaiting the user's Approve / Bypass(always) /
    // Deny. The chat thread sets console_pending + the command; the Veil tab renders the buttons; the choice
    // rides back as a console_approve/console_deny ChatCommand. (Bypass persists via Settings.shell_always_allow.)
    console_pending: bool = false,
    console_pending_cmd: [1024]u8 = undefined,
    console_pending_len: usize = 0,
    // The You shell's CURRENT DIRECTORY (chat thread resolves + writes; the console UI shows it as the prompt).
    console_cwd: [400]u8 = undefined,
    console_cwd_len: usize = 0,
    // The console pane's width in terminal columns (the UI measures + writes it; 0 = not drawn yet). The chat
    // thread formats PowerShell output and shortens prompt paths to it, as a shell sizes itself to its terminal.
    console_cols: u16 = 0,
    // The You tab's shell and the home directory `~` stands for (the chat thread finds them in the user's
    // environment and writes them; the UI draws the prompt, the typed line and Tab completion to match).
    console_shell: term.Shell = term.default_shell,
    console_home: [400]u8 = undefined,
    console_home_len: usize = 0,
    casts: [MAX_CASTS]CastRow = undefined,
    cast_count: usize = 0,
    cast_tail: [CAST_TAIL]scan.Ev = undefined, // live event tail of the newest active cast
    cast_tail_count: usize = 0,
    plan: [MAX_PLAN]PlanRow = undefined, // the ACTIVE conv's plan-board checklist (chat watchPlan writes, UI reads)
    plan_count: usize = 0,
    tasks: [MAX_TASKS]TaskRow = undefined, // the delegated tools running/queued on this machine (chat publishTasks writes, UI reads)
    task_count: usize = 0,
    // per-call chat performance ring (chat worker appends, Metrics tab reads)
    turn_metrics: [METRIC_RING]TurnMetric = undefined,
    turn_metric_count: usize = 0, // total samples recorded (may exceed the ring; @min with METRIC_RING to iterate)
    // Interned model identities the ring's samples point at (TurnMetric.model). Append-only for the process's
    // life — the table is tiny and a retired model's block simply stops gaining samples and ages out of the ring.
    metric_models: [MAX_METRIC_MODELS]MetricModel = [_]MetricModel{.{}} ** MAX_METRIC_MODELS,
    metric_model_count: usize = 0,

    // --- LLM usage metrics (poller writes from GET /api/v1/metrics/llm; Dashboard reads) ---
    llm_models: [MAX_LLM_MODELS]LlmModelRow = undefined,
    llm_model_count: usize = 0,
    llm_days: [LLM_DAYS]LlmDay = [_]LlmDay{.{}} ** LLM_DAYS, // oldest first, [LLM_DAYS-1] = today
    llm_tot_calls: u64 = 0,
    llm_tot_in: u64 = 0,
    llm_tot_out: u64 = 0,
    llm_tot_secs: u64 = 0,
    llm_seen: bool = false, // first successful metrics fetch landed ("no usage yet" vs "loading")

    // --- scheduled tasks (poller writes from GET /api/v1/sched; Scheduled tab reads) ---
    sched_rows: [MAX_SCHED]SchedRow = undefined,
    sched_count: usize = 0,
    sched_seen: bool = false, // the first successful list fetch landed ("loading…" vs "no tasks yet")
    sched_denied: bool = false, // the list GET came back 401/403 — the tab shows "admin token required"
    // Task-payload hand-off: the full create/update JSON (three 1200-byte form fields, worst-case 2x
    // escaped) outgrows Command.text, so the UI writes it HERE under lock and pushes a bare .sched_create
    // or .sched_update (id in Command.id); the poller copies + clears it when it drains that command. One
    // slot — a second submit before the poller wakes (sub-second) overwrites the first, same drop-tolerant
    // discipline as the command ring itself.
    sched_create_json: [8192]u8 = undefined,
    sched_create_len: usize = 0,

    // --- Cloudflare OAuth login state (poller writes from GET /oauth/cloudflare/status; Settings tab reads) ---
    cf_oauth_seen: bool = false, //       a status fetch has landed at least once
    cf_oauth_configured: bool = false, // the server has an OAuth client_id (else the login button is inert)
    cf_oauth_connected: bool = false, //  this user has a stored Cloudflare credential
    cf_oauth_pending: bool = false, //    a login was started; waiting for the browser callback to complete
    cf_oauth_account: [64]u8 = undefined, // the connected account id (for display)
    cf_oauth_account_len: usize = 0,
    cf_oauth_name: [96]u8 = undefined, // "signed in as": the user's name, else the account's display name
    cf_oauth_name_len: usize = 0,
    // Why the browser login cannot finish on this server, when it cannot (the server moved off the port its OAuth
    // redirect names, src/main.zig); the Settings login row shows it in place of the button. Empty otherwise.
    cf_oauth_blocked: [320]u8 = undefined,
    cf_oauth_blocked_len: usize = 0,
    // Set by the poller EXACTLY on the pending→connected transition (a login this session landing);
    // the UI thread consumes it once per frame loop: defaults the chat onto Workers AI + toasts.
    // Never set on a mere boot with an existing connection — that would override a user's later choice.
    cf_just_connected: bool = false,
    // Live Workers AI model list, fetched from the connected account (the catalog changes fast). The model
    // dropdown uses these for the Cloudflare provider when non-empty; empty → catalog defaults.
    cf_models: [MAX_CF_MODELS][96]u8 = undefined,
    cf_model_lens: [MAX_CF_MODELS]u8 = undefined,
    cf_model_count: usize = 0,
    // --- R2 backup status (poller writes from GET /oauth/cloudflare/r2 while connected; the chat profile
    // card and the Dashboard read). A snapshot, not a log: bucket present?, a pass running?, when the
    // last clean pass finished (0 = never), how many files are mirrored, and the API's own error text.
    cf_r2_seen: bool = false,
    cf_r2_bucket_ok: bool = false,
    cf_r2_busy: bool = false,
    cf_r2_last_ok: i64 = 0,
    cf_r2_files: u64 = 0,
    cf_r2_err: [96]u8 = undefined,
    cf_r2_err_len: usize = 0,
    // --- Cloudflare Tunnel (poller writes from GET /oauth/cloudflare/tunnel; the Settings card reads).
    // The switch position the server reports, whether cloudflared has a registered connection, whether a
    // flip is in flight, whether THIS login may flip it (server owner), the public URL, and the last error.
    cf_tun_seen: bool = false,
    cf_tun_on: bool = false,
    cf_tun_live: bool = false,
    cf_tun_busy: bool = false,
    cf_tun_admin: bool = false,
    cf_tun_access: bool = false,
    cf_tun_published: bool = false,
    cf_tun_use_domain: bool = false,
    cf_tun_want_host: [128]u8 = undefined,
    cf_tun_want_host_len: usize = 0,
    cf_tun_state: [24]u8 = undefined,
    cf_tun_state_len: usize = 0,
    cf_tun_url: [200]u8 = undefined,
    cf_tun_url_len: usize = 0,
    cf_tun_err: [160]u8 = undefined,
    cf_tun_err_len: usize = 0,
    // --- Agent Garrett (the poller writes from GET /api/v1/tots/garrett while connected; the Settings card, the
    // tot and swarm deploy forms and the chat composer read): deployed or not, its address, a deploy or removal in
    // flight, and the last refusal in the server's words.
    garrett_managed: bool = false,
    garrett_tools: usize = 0,
    garrett_seen: bool = false,
    garrett_deployed: bool = false,
    garrett_busy: bool = false,
    garrett_building: bool = false,
    garrett_ready: bool = false,
    garrett_url: [200]u8 = undefined,
    garrett_url_len: usize = 0,
    garrett_err: [200]u8 = undefined,
    garrett_err_len: usize = 0,

    // --- Tots (tots.zig): the poller writes from GET /api/v1/tots, the selected tot's events and the shared
    // scratchpad, and ONLY while the Tots tab is being drawn - each poll is a call into the user's Cloudflare
    // account. The tab raises tots_watch every frame; the poller reads and lowers it every tick.
    tots_watch: bool = false,
    // --- the web harness (harness.zig): the user's veil-web Worker, as GET /api/v1/harness and its jobs and schedules
    // report it. Polled ONLY while the Tasks tab's Web harness view draws (it raises harness_watch each frame; the
    // poller reads and lowers it): each poll is a call into the user's Cloudflare account.
    harness_watch: bool = false,
    harness_seen: bool = false, //   a status fetch has landed at least once
    harness_denied: bool = false, // the server refused this login (the harness routes are admin-gated)
    harness_busy: bool = false, //   a job is being queued
    harness_deploying: bool = false, // the harness is being put into the user's account (it can take half a minute)
    harness: harness.Status = .{},
    harness_jobs: [harness.MAX_JOBS]harness.Job = undefined, // newest first
    harness_job_n: usize = 0,
    harness_nodes: [harness.MAX_NODES]harness.Node = undefined, // the mesh: every veil of the account
    harness_node_n: usize = 0,
    harness_scheds: [harness.MAX_SCHED]harness.Sched = undefined,
    harness_sched_n: usize = 0,
    harness_sel: [harness.ID_MAX]u8 = [_]u8{0} ** harness.ID_MAX, // the job whose result is shown
    harness_sel_len: u8 = 0,
    harness_detail: harness.Detail = .{}, // that job whole, once fetched (its id says whose it is)
    harness_convs: [harness.MAX_CONVS]harness.Conv = undefined, // the chats the harness keeps, newest first
    harness_conv_n: usize = 0,
    harness_chat_sel: [harness.CONV_ID_MAX]u8 = [_]u8{0} ** harness.CONV_ID_MAX, // the chat whose transcript is shown (a job or a chat, never both)
    harness_chat_sel_len: u8 = 0,
    harness_chat: harness.Chat = .{}, // that chat, once fetched (its id says whose it is)
    // --- the FAMILY VIEW (NL_FAMILY_VIEW, read from the desk's environment once before the threads start; off, nothing
    // below ever moves). The chat view raises family_watch every frame it draws; the poller reads and lowers it each
    // tick and polls the ON-SCREEN family only, so other families' sub-chats still finish without a notice. A local
    // delete evicts its member at once and bumps family_gen, and a poll begun before that bump is discarded.
    family_on: bool = false,
    family_watch: bool = false,
    family_root: [64]u8 = undefined,
    family_root_len: u8 = 0,
    family: [FAMILY_MAX]FamMember = @splat(.{}),
    family_n: u8 = 0,
    family_gen: u32 = 0,
    family_log: [FAMILY_LOG_MAX]FamLog = @splat(.{}), // the family ledger's newest records, oldest first (server NL_FAMILY_MSG)
    family_log_n: u8 = 0,
    tots_seen: bool = false, //   a roster fetch has landed at least once
    tots_denied: bool = false, // the server refused this login (tots are admin-gated)
    tots_busy: bool = false, //   a deployment is in flight (the first one uploads the runtime: up to a minute)
    tots: tots.Roster = .{},
    tot_sel: [tots.NAME_MAX]u8 = [_]u8{0} ** tots.NAME_MAX, // the tot whose console is shown
    tot_sel_len: u8 = 0,
    // ...and WHICH deployment of it: a name deployed again is another run with its own console, like a new chat
    tot_sel_leaf: [tots.LEAF_MAX]u8 = [_]u8{0} ** tots.LEAF_MAX,
    tot_sel_leaf_len: u8 = 0,
    tot_sel_past: bool = false, // the run has ended (deleted, failed): its console is read from its folder here
    tot_sel_gen: u32 = 0, // bumped whenever the console starts over, so the tab drops rows it had opened
    tot_runs: [tots.MAX_RUNS]tots.RunRow = undefined, // every deployment the server keeps a folder for, newest first
    tot_runs_n: usize = 0,
    tot_events: [scan.MAX_LOG]tots.Ev = undefined,
    tot_event_count: usize = 0,
    tot_event_seq: u64 = 0, // newest event seq held for tot_sel
    tot_pad: [tots.MAX_PAD]tots.PadRow = undefined,
    tot_pad_count: usize = 0,
    // The deploy form's JSON (a goal and a charter outgrow Command.text once escaped): parked here under lock,
    // consumed and cleared by the poller - the sched_create_json discipline.
    tot_deploy_json: [6144]u8 = undefined,
    tot_deploy_len: usize = 0,

    // --- built-in model status (poller writes from GET /api/v1/models/builtin; Settings tab reads) ---
    // One snapshot of the server's own engine: whether the binary carries it (-Dbuiltin), whether the
    // weights are on disk, and any transfer in flight. Bytes come pre-reduced to MB — the UI never
    // needs finer, and u32 MB cannot overflow for any model that fits a disk.
    bi_seen: bool = false, //          a status fetch has landed at least once
    bi_compiled: bool = false, //      the server binary carries the engine
    bi_has_weights: bool = false, //   a serving gguf is on the server's disk
    bi_state: [16]u8 = undefined, //   absent|resolving|downloading|verifying|importing|cold|ready|failed|cancelled|idle
    bi_state_len: u8 = 0,
    bi_pct: u8 = 0,
    bi_done_mb: u32 = 0,
    bi_total_mb: u32 = 0,
    bi_params_b: u32 = 0,
    bi_arch: [24]u8 = undefined,
    bi_arch_len: u8 = 0,
    bi_gpu: [64]u8 = undefined, // the accelerator the runtime can see ("" = none)
    bi_gpu_len: u8 = 0,
    bi_gpu_layers: u32 = 0, // where the offload fit landed (0 = CPU serving)
    bi_tps10: u32 = 0, // measured decode rate, tenths of a token/s (0 = not measured yet)
    bi_err: [160]u8 = undefined,
    bi_err_len: u8 = 0,
    // the update lane (never|checking|current|update|failed) + what a pull would install
    bi_upd_state: [10]u8 = undefined,
    bi_upd_state_len: u8 = 0,
    bi_upd_file: [64]u8 = undefined,
    bi_upd_file_len: u8 = 0,
    bi_upd_mb: u32 = 0,

    // --- training-set capture (poller writes from GET /api/v1/dataset; Settings reads) ---
    ds_seen: bool = false,
    ds_recording: bool = false,
    ds_id: [40]u8 = undefined,
    ds_id_len: u8 = 0,
    ds_calls: u64 = 0,
    ds_examples: u64 = 0,
    ds_tools: u64 = 0,
    ds_sets: u32 = 0, // how many sets exist on disk

    // --- command ring (UI writes head, poller reads tail) ---
    cmds: [CMD_RING]Command = undefined,
    cmd_head: usize = 0,
    cmd_tail: usize = 0,

    // --- chat command ring (UI writes head, chat thread reads tail) ---
    chat_cmds: [CHAT_CMD_RING]ChatCommand = undefined,
    chat_cmd_head: usize = 0,
    chat_cmd_tail: usize = 0,

    // --- notification ring (poller writes, UI reads/renders + tray-delivers) ---
    notifs: [NOTIF_RING]Notif = undefined,
    notif_head: usize = 0,
    notif_count: usize = 0,

    // --- narrator utterance queue (any thread pushes; the poller speaks via the OS TTS) ---
    narr_q: [NARR_RING][NARR_TEXT]u8 = undefined,
    narr_lens: [NARR_RING]u16 = [_]u16{0} ** NARR_RING,
    narr_head: usize = 0,
    narr_count: usize = 0,

    pub fn lock(s: *Store) void {
        s.mu.lock();
    }
    pub fn unlock(s: *Store) void {
        s.mu.unlock();
    }

    /// Hand out the next ChatMsg.uid. CALLER MUST HOLD THE LOCK (every call site already writes msgs under it).
    /// Wraps past 0, which is the "no identity" sentinel a default-initialized ChatMsg carries.
    pub fn nextMsgUid(s: *Store) u32 {
        const id = s.msg_uid_next;
        s.msg_uid_next = if (id == std.math.maxInt(u32)) 1 else id + 1;
        return id;
    }

    /// Set the persisted active-theme id. CALLER MUST HOLD THE LOCK (the SpinLock is non-reentrant) — the
    /// titlebar wraps this in lock/unlock. Truncates to the field's 24-byte capacity.
    pub fn setThemeId(s: *Store, id: []const u8) void {
        const n = @min(id.len, s.settings.theme_id.len);
        @memcpy(s.settings.theme_id[0..n], id[0..n]);
        s.settings.theme_id_len = @intCast(n);
    }

    /// UI thread: enqueue a command for the poller. Drops silently if the ring is full (poller is ~1s
    /// behind at worst; a dropped duplicate say/refresh is harmless).
    pub fn pushCmd(s: *Store, c: Command) void {
        log.trace("store.pushCmd kind={t} id={s}", .{ c.kind, c.idStr() });
        s.lock();
        defer s.unlock();
        _ = s.pushCmdLocked(c);
    }

    fn pushCmdLocked(s: *Store, c: Command) bool {
        if ((s.cmd_head + 1) % CMD_RING == s.cmd_tail) {
            log.trace("store.pushCmd DROPPED (ring full)", .{});
            return false;
        }
        s.cmds[s.cmd_head] = c;
        s.cmd_head = (s.cmd_head + 1) % CMD_RING;
        return true;
    }

    /// UI thread: queue a delete of roster run `id`, and when `mark`, mark its row "deleting..." (Deleting). The mark
    /// and the command go in under one lock or neither does: a mark whose command a full ring dropped would never end.
    pub fn pushDelete(s: *Store, id: []const u8, mark: bool) void {
        log.trace("store.pushDelete id={s} mark={}", .{ id, mark });
        const c = mkCmd(.delete, id, "");
        s.lock();
        defer s.unlock();
        if (mark and !s.deleting.mark(id)) {
            log.trace("store.pushDelete DROPPED (unmarkable)", .{});
            return;
        }
        if (!s.pushCmdLocked(c) and mark) s.deleting.done(id, false);
    }

    /// Poller thread: the delete of `id` returned, and `landed` says whether it removed the run. Ends the row's mark
    /// unless it landed; the next roster walk ends a landed one (Deleting).
    pub fn deleteDone(s: *Store, id: []const u8, landed: bool) void {
        log.trace("store.deleteDone id={s} landed={}", .{ id, landed });
        s.lock();
        defer s.unlock();
        s.deleting.done(id, landed);
    }

    /// Poller thread: pop the next command, or null. Caller must hold no lock (this takes it).
    pub fn pushGarrettConnect(s: *Store, key: []const u8) bool {
        s.lock();
        defer s.unlock();
        return s.pushCmdLocked(mkCmd(.garrett_connect, "", key));
    }

    pub fn popCmd(s: *Store) ?Command {
        s.lock();
        defer s.unlock();
        if (s.cmd_tail == s.cmd_head) return null;
        const c = s.cmds[s.cmd_tail];
        if (c.kind == .garrett_connect) std.crypto.secureZero(u8, &s.cmds[s.cmd_tail].text);
        s.cmd_tail = (s.cmd_tail + 1) % CMD_RING;
        log.trace("store.popCmd kind={t} id={s}", .{ c.kind, c.idStr() });
        return c;
    }

    /// UI thread: enqueue a command for the chat thread. Same drop-when-full discipline as pushCmd.
    pub fn pushChatCmd(s: *Store, c: ChatCommand) void {
        log.trace("store.pushChatCmd kind={t} id={s}", .{ c.kind, c.idStr() });
        s.lock();
        defer s.unlock();
        if ((s.chat_cmd_head + 1) % CHAT_CMD_RING == s.chat_cmd_tail) {
            log.trace("store.pushChatCmd DROPPED (ring full)", .{});
            return;
        }
        s.chat_cmds[s.chat_cmd_head] = c;
        s.chat_cmd_head = (s.chat_cmd_head + 1) % CHAT_CMD_RING;
    }

    /// Record one completed LLM call's performance sample (chat worker → Metrics tab), interning `model` together
    /// with the provider identity that served it so the Metrics tab can break the ring down PER MODEL. An empty
    /// `model` records an UNATTRIBUTED sample — the tab shows those in their own bucket rather than crediting
    /// them to a model that may not have produced them.
    pub fn pushMetric(s: *Store, m0: TurnMetric, model: []const u8, prov_kind: u8, prov_byok: u8) void {
        log.trace("store.pushMetric kind={d} role={d} ok={} first_byte_ms={d} total_ms={d} tools={d} model={s}", .{ m0.kind, m0.role, m0.ok, m0.first_byte_ms, m0.total_ms, m0.tools, model });
        s.lock();
        defer s.unlock();
        var m = m0;
        m.model = s.internMetricModel(model, prov_kind, prov_byok);
        s.turn_metrics[s.turn_metric_count % METRIC_RING] = m;
        s.turn_metric_count += 1;
    }

    /// Intern one (model name, provider) pair into the metric model table, returning its index. CALLER MUST HOLD
    /// THE LOCK (pushMetric does). Returns METRIC_MODEL_NONE for an empty name or a full table — an unattributed
    /// sample is honest; silently folding a 9th model's numbers into another model's block is not.
    ///
    /// LOOKUP AND STORE USE THE SAME KEY. The row can only hold the first `MetricModel.name` bytes of a name, so
    /// the search compares against the TRUNCATED key too. Comparing the stored (truncated) row against the
    /// caller's FULL name — the previous behavior — meant an over-long name never matched the row it had just
    /// written: every call appended another row until the table filled, after which every sample for that model
    /// went unattributed. pushMetric is pub and promises no length precondition, so this must hold for any input.
    /// The cost of truncating the key is that two names agreeing in their first 96 bytes share one row; that is a
    /// far better failure than a model losing its identity outright.
    fn internMetricModel(s: *Store, name: []const u8, prov_kind: u8, prov_byok: u8) u8 {
        if (name.len == 0) return METRIC_MODEL_NONE;
        const key = name[0..@min(name.len, METRIC_MODEL_NAME_MAX)];
        var i: usize = 0;
        while (i < s.metric_model_count) : (i += 1) {
            const e = &s.metric_models[i];
            if (e.prov_kind == prov_kind and e.prov_byok == prov_byok and std.mem.eql(u8, e.nameStr(), key)) return @intCast(i);
        }
        if (s.metric_model_count >= MAX_METRIC_MODELS) return METRIC_MODEL_NONE;
        const idx = s.metric_model_count;
        const e = &s.metric_models[idx];
        @memcpy(e.name[0..key.len], key);
        e.name_len = @intCast(key.len);
        e.prov_kind = prov_kind;
        e.prov_byok = prov_byok;
        s.metric_model_count += 1;
        return @intCast(idx);
    }

    /// Append `text` to a console scrollback (ai=Veil console, else You). Keeps the newest ~half on overflow.
    pub fn consoleAppend(s: *Store, ai: bool, text: []const u8) void {
        log.trace("store.consoleAppend ai={} len={d}", .{ ai, text.len });
        s.lock();
        defer s.unlock();
        const buf = if (ai) &s.console_ai else &s.console_you;
        const lenp = if (ai) &s.console_ai_len else &s.console_you_len;
        if (lenp.* + text.len > buf.len) {
            const keep = buf.len / 2;
            const from = if (lenp.* > keep) lenp.* - keep else 0;
            std.mem.copyForwards(u8, buf[0..], buf[from..lenp.*]);
            lenp.* -= from;
        }
        const n = @min(text.len, buf.len - lenp.*);
        @memcpy(buf[lenp.* .. lenp.* + n], text[0..n]);
        lenp.* += n;
    }

    /// End the scrollback's current line unless it is already at a line start (trailing colour codes don't
    /// count as text), so a prompt or a note never glues onto output that lacked a final newline.
    pub fn consoleFreshLine(s: *Store, ai: bool) void {
        s.lock();
        const buf = if (ai) s.console_ai[0..s.console_ai_len] else s.console_you[0..s.console_you_len];
        const fresh = term.endsAtLineStart(buf);
        s.unlock();
        if (!fresh) s.consoleAppend(ai, "\n");
    }

    /// Wipe a console scrollback (the You shell's `clear`/`cls` builtin; ai=Veil kept for symmetry).
    pub fn consoleClear(s: *Store, ai: bool) void {
        s.lock();
        defer s.unlock();
        if (ai) s.console_ai_len = 0 else s.console_you_len = 0;
    }

    /// Publish the You shell's current directory (chat thread resolves it; the console UI shows the prompt).
    pub fn consoleSetShell(s: *Store, shell: term.Shell, home: []const u8) void {
        s.lock();
        defer s.unlock();
        s.console_shell = shell;
        s.console_home_len = @min(home.len, s.console_home.len);
        @memcpy(s.console_home[0..s.console_home_len], home[0..s.console_home_len]);
    }

    pub fn consoleSetCwd(s: *Store, cwd: []const u8) void {
        s.lock();
        defer s.unlock();
        const n = @min(cwd.len, s.console_cwd.len);
        @memcpy(s.console_cwd[0..n], cwd[0..n]);
        s.console_cwd_len = n;
    }

    /// Chat thread: pop the next chat command, or null.
    pub fn popChatCmd(s: *Store) ?ChatCommand {
        s.lock();
        defer s.unlock();
        if (s.chat_cmd_tail == s.chat_cmd_head) return null;
        const c = s.chat_cmds[s.chat_cmd_tail];
        s.chat_cmd_tail = (s.chat_cmd_tail + 1) % CHAT_CMD_RING;
        log.trace("store.popChatCmd kind={t} id={s}", .{ c.kind, c.idStr() });
        return c;
    }

    /// Chat thread, after a local delete of `conv`: drop it from the family view NOW, so its tab does not linger to be
    /// selected and minted again over the deleted conversation's memory, and void any family poll already in flight.
    /// A deleted primary takes its whole family with it.
    pub fn familyEvict(s: *Store, conv: []const u8) void {
        s.lock();
        defer s.unlock();
        s.family_gen +%= 1;
        if (branchConvParts(conv) == null and std.mem.eql(u8, s.family_root[0..s.family_root_len], conv)) {
            s.family_n = 0;
            s.family_log_n = 0;
            return;
        }
        var w: u8 = 0;
        for (s.family[0..s.family_n]) |m| {
            if (std.mem.eql(u8, m.convStr(), conv)) continue;
            s.family[w] = m;
            w += 1;
        }
        s.family_n = w;
    }

    /// Does the server's family view list `conv` as a member? (A sub-chat the 32-row conv mirror dropped is still one.)
    pub fn familyHas(s: *Store, conv: []const u8) bool {
        s.lock();
        defer s.unlock();
        if (!s.family_on) return false;
        for (s.family[0..s.family_n]) |*m| {
            if (std.mem.eql(u8, m.convStr(), conv)) return true;
        }
        return false;
    }

    /// Poller thread: raise a notification. Overwrites the oldest when full.
    pub fn pushNotif(s: *Store, title: []const u8, body: []const u8, accent: u8) void {
        log.trace("store.pushNotif title={s} accent={d}", .{ title, accent });
        s.lock();
        defer s.unlock();
        var n: Notif = .{ .accent = accent, .fresh = true };
        const tl = @min(title.len, n.title.len);
        @memcpy(n.title[0..tl], title[0..tl]);
        n.title_len = @intCast(tl);
        const bl = @min(body.len, n.body.len);
        @memcpy(n.body[0..bl], body[0..bl]);
        n.body_len = @intCast(bl);
        const idx = (s.notif_head + s.notif_count) % NOTIF_RING;
        if (s.notif_count < NOTIF_RING) {
            s.notifs[idx] = n;
            s.notif_count += 1;
        } else {
            s.notifs[s.notif_head] = n;
            s.notif_head = (s.notif_head + 1) % NOTIF_RING;
        }
        // narrator: every toast is also an utterance ("Task updated. news.") — the audible app surface
        var nb: [NARR_TEXT]u8 = undefined;
        const spoken = std.fmt.bufPrint(&nb, "{s}. {s}", .{ title, body }) catch title;
        s.narrPushLocked(spoken);
    }

    /// Queue one narrator utterance (spoken by the poller through the OS TTS). Thread-safe; drops the
    /// OLDEST when full — narration must track the present, not replay a backlog.
    pub fn pushNarr(s: *Store, text: []const u8) void {
        s.lock();
        defer s.unlock();
        s.narrPushLocked(text);
    }

    fn narrPushLocked(s: *Store, text: []const u8) void {
        if (!s.settings.narrator or text.len == 0) return;
        if (s.narr_count >= NARR_RING) { // full → drop the oldest
            s.narr_head = (s.narr_head + 1) % NARR_RING;
            s.narr_count -= 1;
        }
        const idx = (s.narr_head + s.narr_count) % NARR_RING;
        const n = @min(text.len, NARR_TEXT);
        @memcpy(s.narr_q[idx][0..n], text[0..n]);
        s.narr_lens[idx] = @intCast(n);
        s.narr_count += 1;
    }

    /// Pop the next utterance into `out`; 0 = queue empty.
    pub fn popNarr(s: *Store, out: *[NARR_TEXT]u8) usize {
        s.lock();
        defer s.unlock();
        if (s.narr_count == 0) return 0;
        const n = s.narr_lens[s.narr_head];
        @memcpy(out[0..n], s.narr_q[s.narr_head][0..n]);
        s.narr_head = (s.narr_head + 1) % NARR_RING;
        s.narr_count -= 1;
        return n;
    }
};

pub const NARR_RING = 4; // pending utterances — small on purpose (see drop-oldest above)
pub const NARR_TEXT = 440; // one utterance's byte cap (~30s of speech)

pub fn mkCmd(kind: CmdKind, id: []const u8, text: []const u8) Command {
    log.trace("store.mkCmd kind={t} id={s} text_len={d}", .{ kind, id, text.len });
    var c: Command = .{ .kind = kind };
    const il = @min(id.len, c.id.len);
    @memcpy(c.id[0..il], id[0..il]);
    c.id_len = @intCast(il);
    const tl = @min(text.len, c.text.len);
    @memcpy(c.text[0..tl], text[0..tl]);
    c.text_len = @intCast(tl);
    return c;
}

pub fn mkChatCmd(kind: ChatCmdKind, id: []const u8, text: []const u8) ChatCommand {
    log.trace("store.mkChatCmd kind={t} id={s} text_len={d}", .{ kind, id, text.len });
    var c: ChatCommand = .{ .kind = kind };
    const il = @min(id.len, c.id.len);
    @memcpy(c.id[0..il], id[0..il]);
    c.id_len = @intCast(il);
    const tl = @min(text.len, c.text.len);
    @memcpy(c.text[0..tl], text[0..tl]);
    c.text_len = @intCast(tl);
    return c;
}

test "pushMetric interns per (model, provider) and leaves a nameless sample unattributed" {
    const s = std.testing.allocator.create(Store) catch unreachable; // Store is far too big for a test stack frame
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    s.pushMetric(.{ .tok_per_s = 10, .role = 0 }, "gpt-oss:20b", 0, 0);
    s.pushMetric(.{ .tok_per_s = 20, .role = 1 }, "llama3.1:8b", 0, 0);
    s.pushMetric(.{ .tok_per_s = 30, .role = 0 }, "gpt-oss:20b", 0, 0); // same pair → same index
    s.pushMetric(.{ .tok_per_s = 40, .role = 2 }, "gpt-oss:20b", 1, 3); // same NAME, other provider → new row
    s.pushMetric(.{ .tok_per_s = 50 }, "", 0, 0); // no identity → unattributed, never credited to a model
    try std.testing.expectEqual(@as(usize, 3), s.metric_model_count);
    try std.testing.expectEqual(@as(u8, 0), s.turn_metrics[0].model);
    try std.testing.expectEqual(@as(u8, 1), s.turn_metrics[1].model);
    try std.testing.expectEqual(@as(u8, 0), s.turn_metrics[2].model);
    try std.testing.expectEqual(@as(u8, 2), s.turn_metrics[3].model);
    try std.testing.expectEqual(METRIC_MODEL_NONE, s.turn_metrics[4].model);
    try std.testing.expectEqualStrings("gpt-oss:20b", s.metric_models[0].nameStr());
    try std.testing.expectEqual(@as(u8, 1), s.metric_models[2].prov_kind);
    try std.testing.expectEqual(@as(u8, 3), s.metric_models[2].prov_byok);
    try std.testing.expectEqual(@as(usize, 5), s.turn_metric_count);
}

test "the metric model table never folds an overflow model into another model's block" {
    const s = std.testing.allocator.create(Store) catch unreachable;
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    var nb: [8]u8 = undefined;
    for (0..MAX_METRIC_MODELS + 2) |i| {
        const nm = std.fmt.bufPrint(&nb, "m{d}", .{i}) catch unreachable;
        s.pushMetric(.{}, nm, 0, 0);
    }
    try std.testing.expectEqual(@as(usize, MAX_METRIC_MODELS), s.metric_model_count);
    try std.testing.expectEqual(METRIC_MODEL_NONE, s.turn_metrics[MAX_METRIC_MODELS].model);
    try std.testing.expectEqual(METRIC_MODEL_NONE, s.turn_metrics[MAX_METRIC_MODELS + 1].model);
}

test "a name longer than the row still matches ITSELF (lookup and store use the same truncated key)" {
    const s = std.testing.allocator.create(Store) catch unreachable;
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    // pushMetric is pub and states no length precondition. Before the fix this name was STORED truncated but
    // LOOKED UP in full, so it never matched its own row: each call appended another until the table filled and
    // every later sample fell out unattributed.
    var long: [METRIC_MODEL_NAME_MAX + 40]u8 = undefined;
    @memset(&long, 'x');
    for (0..12) |_| s.pushMetric(.{}, long[0..], 0, 0);
    try std.testing.expectEqual(@as(usize, 1), s.metric_model_count);
    try std.testing.expectEqual(@as(usize, 12), s.turn_metric_count);
    for (0..12) |i| try std.testing.expectEqual(@as(u8, 0), s.turn_metrics[i].model);
    try std.testing.expectEqual(@as(u8, METRIC_MODEL_NAME_MAX), s.metric_models[0].name_len);
    // and a genuinely different long name is still its own row
    long[0] = 'y';
    s.pushMetric(.{}, long[0..], 0, 0);
    try std.testing.expectEqual(@as(usize, 2), s.metric_model_count);
}

test "TurnMetric.streamed defaults FALSE so an older server's sample is never read as a real first-byte" {
    const s = std.testing.allocator.create(Store) catch unreachable;
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    s.pushMetric(.{ .first_byte_ms = 900, .total_ms = 900 }, "m", 0, 0); // no `streamed` given → not streamed
    try std.testing.expectEqual(false, s.turn_metrics[0].streamed);
    s.pushMetric(.{ .first_byte_ms = 120, .total_ms = 900, .streamed = true }, "m", 0, 0);
    try std.testing.expectEqual(true, s.turn_metrics[1].streamed);
}

test "the family flag reads as the server's family flags do, status words map one for one, and a local delete evicts at once" {
    // the server test's cases (src/worker/chat/family.zig), one for one
    try std.testing.expect(!familyFlagOn(null));
    for ([_][]const u8{ "", "0", "00", "0x", "off", "OFF", "Off" }) |v| try std.testing.expect(!familyFlagOn(v));
    for ([_][]const u8{ "1", "on", "yes", "true", "2", "false" }) |v| try std.testing.expect(familyFlagOn(v));
    for ([_]FamStatus{ .running, .finished, .failed, .interrupted, .empty, .unknown }) |st| try std.testing.expectEqual(st, famStatusOf(@tagName(st)));
    try std.testing.expectEqual(FamStatus.unknown, famStatusOf("exploded"));
    try std.testing.expectEqual(FamStatus.unknown, famStatusOf(""));

    const s = std.testing.allocator.create(Store) catch unreachable;
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    s.family_on = true;
    const root = "c42";
    @memcpy(s.family_root[0..root.len], root);
    s.family_root_len = root.len;
    for ([_][]const u8{ "c42", "c42__s1", "c42__s3" }, 0..) |id, i| {
        @memcpy(s.family[i].conv[0..id.len], id);
        s.family[i].conv_len = @intCast(id.len);
        s.family[i].status = .finished;
    }
    s.family_n = 3;
    try std.testing.expect(s.familyHas("c42__s3"));
    s.familyEvict("c42__s3");
    try std.testing.expectEqual(@as(u8, 2), s.family_n);
    try std.testing.expect(!s.familyHas("c42__s3"));
    try std.testing.expect(s.familyHas("c42__s1"));
    try std.testing.expectEqual(@as(u32, 1), s.family_gen);
    // a deleted primary takes the whole family with it
    s.familyEvict("c42");
    try std.testing.expectEqual(@as(u8, 0), s.family_n);
    try std.testing.expectEqual(@as(u32, 2), s.family_gen);
    // with the flag off nothing is a member, whatever the rows say
    s.family_n = 1;
    s.family_on = false;
    try std.testing.expect(!s.familyHas("c42"));
}
