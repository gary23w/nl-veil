//! Garrett dashboard handoff: accept a key or the copied MCP configuration.
//! The desktop never needs the user's Cloudflare or Stripe credentials.
const std = @import("std");
pub const dashboard = "https://agent.garrettstimpson.ca/dashboard";
pub const logs = "https://agent.garrettstimpson.ca/logs";
/// The service's plans, on its dashboard.
pub const plans = "https://agent.garrettstimpson.ca/dashboard#choose-plan";
const service = "https://agent.garrettstimpson.ca/";

/// Where a billing page may open: the Agent Garrett site, or Stripe's own checkout and billing pages.
pub fn billingUrl(url: []const u8) bool {
    for ([_][]const u8{ "https://agent.garrettstimpson.ca/", "https://checkout.stripe.com/", "https://billing.stripe.com/" }) |origin| {
        if (std.mem.startsWith(u8, url, origin)) return true;
    }
    return false;
}
/// The name the window, the tray and the notifications wear.
pub const product = "Agent Garrett";

/// What the Models page asks of the user before it offers a model provider.
pub const Gate = enum {
    /// Model providers (the Cloudflare login among them) are offered.
    open,
    /// Only the Agent Garrett sign-in is offered.
    sign_in,
};

/// The sign-in policy: the Agent Garrett account comes first for everyone. `garrett_signed_in`: a
/// verified dashboard key is saved for this user. `cloudflare_connected` is taken so the policy can be
/// read in one place, and does not open the gate: a Cloudflare login alone is not an account here.
pub fn gate(garrett_signed_in: bool, cloudflare_connected: bool) Gate {
    _ = cloudflare_connected;
    return if (garrett_signed_in) .open else .sign_in;
}
test "the Models page asks for the Agent Garrett sign-in until a key is saved, Cloudflare login or not" {
    try std.testing.expectEqual(Gate.sign_in, gate(false, false));
    try std.testing.expectEqual(Gate.sign_in, gate(false, true));
    try std.testing.expectEqual(Gate.open, gate(true, false));
    try std.testing.expectEqual(Gate.open, gate(true, true));
}
pub fn validKey(key: []const u8) bool {
    if (key.len != 68 or !std.mem.startsWith(u8, key, "gtt_")) return false;
    for (key[4..]) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return false;
    return true;
}
pub fn copiedKey(a: std.mem.Allocator, text: []const u8) ?[]u8 {
    if (text.len > 8192) return null;
    const value = std.mem.trim(u8, text, " \t\r\n");
    if (validKey(value)) return a.dupe(u8, value) catch null;
    const p = std.json.parseFromSlice(std.json.Value, a, value, .{}) catch return null;
    defer p.deinit();
    if (p.value != .object) return null;
    const servers = p.value.object.get("mcpServers") orelse return null;
    if (servers != .object) return null;
    const agent = servers.object.get("agent-garrett") orelse return null;
    if (agent != .object) return null;
    const headers = agent.object.get("headers") orelse return null;
    if (headers != .object) return null;
    const auth = headers.object.get("Authorization") orelse return null;
    if (auth != .string or !std.mem.startsWith(u8, auth.string, "Bearer ")) return null;
    const key = auth.string[7..];
    if (!validKey(key)) return null;
    // Only the key is handed to the fixed Garrett service; pasted URLs cannot
    // turn onboarding into an arbitrary destination for a credential.
    return a.dupe(u8, key) catch null;
}
test "dashboard handoff accepts real key shape and copied MCP config; rejects placeholders" {
    const a = std.testing.allocator;
    const key = "gtt_" ++ "a" ** 64;
    const raw = copiedKey(a, " \n" ++ key ++ "\r\n").?;
    defer a.free(raw);
    try std.testing.expectEqualStrings(key, raw);
    const config = "{\"mcpServers\":{\"agent-garrett\":{\"url\":\"https://agent.garrettstimpson.ca/mcp\",\"headers\":{\"Authorization\":\"Bearer " ++ key ++ "\"}}}}";
    const copied = copiedKey(a, config).?;
    defer a.free(copied);
    try std.testing.expectEqualStrings(key, copied);
    for ([_][]const u8{ "YOUR_GARRETT_API_KEY", "gtt_short", "Bearer " ++ key, "{\"mcpServers\":{\"other\":{}}}", key ++ "\r\nX: injected", "gtt_" ++ "A" ** 64 }) |bad| try std.testing.expect(copiedKey(a, bad) == null);
}

/// A short text kept by value (the store hands snapshots across threads).
pub fn Text(comptime n: usize) type {
    return struct {
        buf: [n]u8 = undefined,
        len: usize = 0,
        pub fn set(self: *@This(), s: []const u8) void {
            self.len = @min(s.len, n);
            @memcpy(self.buf[0..self.len], s[0..self.len]);
        }
        pub fn str(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

/// The signed-in account as the local server reports it (GET /api/v1/garrett/account): the plan, what is
/// left of its allowances, and the service's own names and prices. -1 in a count means "no limit" or "not
/// reported", never zero.
pub const Account = struct {
    known: bool = false,
    member: bool = false,
    active: bool = false,
    agent_active: bool = false,
    cancel: bool = false,
    access_until: i64 = 0,
    day_on: bool = false,
    day_used: i64 = 0,
    day_limit: i64 = -1,
    day_remaining: i64 = -1,
    month_on: bool = false,
    month_limit: i64 = 0,
    month_used: i64 = 0,
    month_remaining: i64 = 0,
    wallet: i64 = -1,
    pack_credits: i64 = 0,
    pack_cents: i64 = 0,
    agent_cents: i64 = 0,
    max_cents: i64 = 0,
    plan: Text(16) = .{},
    plan_name: Text(32) = .{},
    agent_name: Text(32) = .{},
    max_name: Text(32) = .{},
    email: Text(96) = .{},
    workspace: Text(64) = .{},
    url_billing: Text(160) = .{},
    url_chat: Text(160) = .{},
    /// The account's setup switches (GET /api/v1/garrett/settings), kept beside the plan.
    set: Switches = .{},

    const Wire = struct {
        known: bool = false,
        member: bool = false,
        active: bool = false,
        agent_active: bool = false,
        cancel: bool = false,
        access_until: i64 = 0,
        day_on: bool = false,
        day_used: i64 = 0,
        day_limit: i64 = -1,
        day_remaining: i64 = -1,
        month_on: bool = false,
        month_limit: i64 = 0,
        month_used: i64 = 0,
        month_remaining: i64 = 0,
        wallet: i64 = -1,
        pack_credits: i64 = 0,
        pack_cents: i64 = 0,
        agent_cents: i64 = 0,
        max_cents: i64 = 0,
        plan: []const u8 = "",
        plan_name: []const u8 = "",
        agent_name: []const u8 = "",
        max_name: []const u8 = "",
        email: []const u8 = "",
        workspace: []const u8 = "",
        url_billing: []const u8 = "",
        url_chat: []const u8 = "",
    };

    /// The server's answer, or an unknown account when it cannot be read.
    pub fn parse(gpa: std.mem.Allocator, body: []const u8) Account {
        const p = std.json.parseFromSlice(Wire, gpa, body, .{ .ignore_unknown_fields = true }) catch return .{};
        defer p.deinit();
        const w = p.value;
        var a: Account = .{ .known = w.known, .member = w.member, .active = w.active, .agent_active = w.agent_active, .cancel = w.cancel, .access_until = w.access_until, .day_on = w.day_on, .day_used = w.day_used, .day_limit = w.day_limit, .day_remaining = w.day_remaining, .month_on = w.month_on, .month_limit = w.month_limit, .month_used = w.month_used, .month_remaining = w.month_remaining, .wallet = w.wallet, .pack_credits = w.pack_credits, .pack_cents = w.pack_cents, .agent_cents = w.agent_cents, .max_cents = w.max_cents };
        a.plan.set(w.plan);
        a.plan_name.set(w.plan_name);
        a.agent_name.set(w.agent_name);
        a.max_name.set(w.max_name);
        a.email.set(w.email);
        a.workspace.set(w.workspace);
        // Only the service's own pages are opened from here.
        if (std.mem.startsWith(u8, w.url_billing, "https://agent.garrettstimpson.ca/")) a.url_billing.set(w.url_billing);
        if (std.mem.startsWith(u8, w.url_chat, "https://agent.garrettstimpson.ca/")) a.url_chat.set(w.url_chat);
        return a;
    }

    /// Whether hosted work can run right now: the plan is active and neither allowance is spent with no
    /// purchased credits to fall back on.
    pub fn canSpend(a: *const Account) bool {
        if (!a.known or !a.active) return false;
        if (a.wallet > 0) return true;
        if (a.day_on and a.day_remaining == 0) return false;
        if (a.month_on and a.month_remaining <= 0) return false;
        return true;
    }

    /// How close the account is to its limit: the colour of the usage counter.
    pub const Level = enum { fine, low, out };
    /// What is left of the allowance that runs out first to show: the month's credits where the plan has
    /// them, else today's requests. `limit` 0 means there is nothing to draw a bar against.
    pub const Usage = struct { level: Level, left: i64, limit: i64, monthly: bool };

    pub fn usage(a: *const Account) ?Usage {
        if (!a.known or !a.active) return null;
        var u: Usage = if (a.month_on)
            .{ .level = .fine, .left = @max(a.month_remaining, 0), .limit = @max(a.month_limit, 0), .monthly = true }
        else if (a.day_on and a.day_limit >= 0)
            .{ .level = .fine, .left = @max(a.day_remaining, 0), .limit = a.day_limit, .monthly = false }
        else
            return null;
        if (!a.canSpend()) u.level = .out else if (u.limit > 0 and u.left * 5 <= u.limit) u.level = .low;
        return u;
    }

    /// The usage counter's one line, or null while the account is unread or has no limit to count.
    pub fn usageLine(a: *const Account, buf: []u8) ?[]const u8 {
        if (!a.known) return null;
        if (!a.active) return "No active plan";
        if (!a.canSpend()) return if (a.day_on and a.day_remaining == 0 and !(a.month_on and a.month_remaining <= 0)) "Today's requests are used up" else "Out of credits";
        const u = a.usage() orelse return null;
        if (!u.monthly) return std.fmt.bufPrint(buf, "{d} of {d} requests left today", .{ u.left, u.limit }) catch null;
        if (a.wallet > 0) return std.fmt.bufPrint(buf, "{d} of {d} credits left + {d} bought", .{ u.left, u.limit, a.wallet }) catch null;
        return std.fmt.bufPrint(buf, "{d} of {d} credits left", .{ u.left, u.limit }) catch null;
    }
};

/// The account's setup switches as the service reports them. `err` is why the last change was refused.
pub const Switches = struct {
    known: bool = false,
    access: bool = false,
    auto: bool = false,
    mode_set: bool = false,
    weekly: bool = false,
    alerts: bool = false,
    alerts_confirmed: bool = false,
    alerts_address: Text(96) = .{},
    err: Text(200) = .{},
    note: Text(200) = .{},

    const Wire = struct { set_known: bool = false, set_access: bool = false, set_weekly: bool = false, set_alerts: bool = false, set_alerts_confirmed: bool = false, set_mode: []const u8 = "", set_alerts_address: []const u8 = "", set_err: []const u8 = "", set_note: []const u8 = "" };

    pub fn parse(gpa: std.mem.Allocator, body: []const u8) Switches {
        const p = std.json.parseFromSlice(Wire, gpa, body, .{ .ignore_unknown_fields = true }) catch return .{};
        defer p.deinit();
        const w = p.value;
        var s: Switches = .{ .known = w.set_known, .access = w.set_access, .auto = std.mem.eql(u8, w.set_mode, "auto"), .mode_set = w.set_mode.len > 0, .weekly = w.set_weekly, .alerts = w.set_alerts, .alerts_confirmed = w.set_alerts_confirmed };
        s.alerts_address.set(w.set_alerts_address);
        s.err.set(w.set_err);
        s.note.set(w.set_note);
        return s;
    }
};

test "the setup switches parse, and no saved mode is neither Auto nor chosen" {
    const s = Switches.parse(std.testing.allocator, "{\"ok\":true,\"set_known\":true,\"set_access\":true,\"set_weekly\":true,\"set_alerts\":false,\"set_mode\":\"auto\",\"set_alerts_address\":\"o***@example.com\",\"set_err\":\"\",\"set_note\":\"\"}");
    try std.testing.expect(s.known and s.access and s.auto and s.mode_set and s.weekly and !s.alerts);
    try std.testing.expectEqualStrings("o***@example.com", s.alerts_address.str());
    const none = Switches.parse(std.testing.allocator, "{\"set_known\":true,\"set_mode\":\"\"}");
    try std.testing.expect(none.known and !none.auto and !none.mode_set);
    try std.testing.expect(!Switches.parse(std.testing.allocator, "nope").known);
}

// ------------------------------------------------------------------------------ Sentinel
//
// Sentinel is the service's agent for a computer. The wording below is the web dashboard's own (its Sentinel
// panel): the choice of what Sentinel does, what each choice means, and the consent the owner gives.

/// The consent this wording covers. An account asked for another version is sent to the dashboard.
pub const sentinel_consent_version = "garrett-sentinel-install-v1";
pub const sentinel_choice = "What Sentinel does about a hostile program";
pub const sentinel_consent = "I own or manage the computers I will run this on, and I authorize Sentinel to watch their running programs and connections and to act as chosen above.";

pub const SentinelMode = struct { id: []const u8, label: [:0]const u8, about: []const u8 };
/// In the dashboard's order; the first is its default.
pub const sentinel_modes = [_]SentinelMode{
    .{ .id = "pause", .label = "Pause it and ask me (recommended)", .about = "Sentinel freezes the program and everything it started, and tells you. It stays frozen until you stop it or let it continue here. Freezing is reversible." },
    .{ .id = "decide", .label = "Pause it and use AI-assisted response (Sentinel AI)", .about = "Sentinel freezes the program, then AI judges it: it ends the program only when it is highly confident; otherwise it stays frozen until you decide here. The AI never lets a frozen program continue. Included with Sentinel AI." },
    .{ .id = "kill", .label = "End it at once", .about = "Sentinel ends the program and everything it started at once, then tells you. This cannot be undone: a false alarm ends a legitimate program. Mark a program as yours and Sentinel leaves it alone." },
    .{ .id = "report", .label = "Only report it", .about = "Sentinel only tells you. Nothing is paused or stopped." },
};

/// Sentinel for the signed-in account, as the local server reports it (GET /api/v1/garrett/sentinel).
/// `read`: an answer arrived. `known`: the service answered it. -1 devices: not reported.
pub const Sentinel = struct {
    read: bool = false,
    known: bool = false,
    sentinel_ai: bool = false,
    install_active: bool = false,
    consent_ok: bool = false,
    devices: i64 = -1,
    agent_version: Text(24) = .{},
    manage_url: Text(160) = .{},
    err: Text(240) = .{},

    const Wire = struct { known: bool = false, sentinel_ai: bool = false, install_active: bool = false, devices: i64 = -1, consent_version: []const u8 = "", agent_version: []const u8 = "", manage_url: []const u8 = "", err: []const u8 = "" };

    pub fn parse(gpa: std.mem.Allocator, body: []const u8) Sentinel {
        const p = std.json.parseFromSlice(Wire, gpa, body, .{ .ignore_unknown_fields = true }) catch return .{};
        defer p.deinit();
        const w = p.value;
        var s: Sentinel = .{ .read = true, .known = w.known, .sentinel_ai = w.sentinel_ai, .install_active = w.install_active, .consent_ok = std.mem.eql(u8, w.consent_version, sentinel_consent_version), .devices = w.devices };
        s.agent_version.set(w.agent_version);
        // Only the service's own pages are opened from here.
        if (std.mem.startsWith(u8, w.manage_url, service) and w.manage_url.len <= 160) s.manage_url.set(w.manage_url);
        s.err.set(w.err);
        return s;
    }
};

/// One "Protect this computer" press, from the press to its outcome.
pub const SentinelRun = struct {
    pub const State = enum { idle, busy, started, paste, failed };
    state: State = .idle,
    /// Counts outcomes, so the screen can tell a new one from the one it already showed.
    gen: u32 = 0,
    /// Seconds the install command still worked for when the outcome arrived.
    left_s: i64 = 0,
    notice: Text(480) = .{},
    err: Text(240) = .{},
    /// The command to paste into a terminal (macOS and Linux). It carries the one-hour key.
    unix: Text(1024) = .{},

    pub fn wipe(r: *SentinelRun) void {
        std.crypto.secureZero(u8, &r.unix.buf);
        r.unix.len = 0;
    }
};

// The sentinel this app runs on this computer (the local server's config/sentinel_local.zig). The choices are
// the three its agent takes without a service; the judge is this app.
pub const local_modes = [_]SentinelMode{
    .{ .id = "pause", .label = "Pause it and ask me", .about = "The sentinel freezes the program and everything it started. It stays frozen until you end it or let it continue here, or until the sentinel is turned off. Freezing is reversible." },
    .{ .id = "kill", .label = "End it at once", .about = "The sentinel ends the program and everything it started at once. This cannot be undone: a false alarm ends a legitimate program." },
    .{ .id = "report", .label = "Only report it", .about = "The sentinel only lists it here. Nothing is paused or stopped." },
};
pub const local_about = "This app runs the sentinel agent as its own program, as you. It watches the programs you can see and keeps its cases here. Closing the app stops it and lets anything it paused continue.";
pub const local_consent = "I own or manage this computer, and I authorize the sentinel to watch its running programs and connections and to act as chosen above.";
pub const local_judge = "Let the model judge a paused program";
pub const local_judge_about = "The model this app's chats use reads the case. It ends the program only when it is highly confident; otherwise the program stays paused until you decide here. It never lets a paused program continue.";

/// The sentinel on this computer, as the local server reports it (GET /api/v1/garrett/sentinel/local).
pub const LocalSentinel = struct {
    pub const ROWS = 8;
    pub const Row = struct {
        at: i64 = 0,
        paused: bool = false,
        key: Text(32) = .{},
        name: Text(48) = .{},
        level: Text(12) = .{},
        verdict: Text(8) = .{},
        by: Text(8) = .{},
        signals: Text(120) = .{},
        summary: Text(200) = .{},

        /// Whether the program is frozen and nobody has ended it or let it continue: the owner's to decide.
        pub fn waiting(r: *const Row) bool {
            const v = r.verdict.str();
            return r.paused and !std.mem.eql(u8, v, "stop") and !std.mem.eql(u8, v, "release") and !std.mem.eql(u8, v, "trust");
        }
    };
    read: bool = false,
    found: bool = false,
    running: bool = false,
    want_on: bool = false,
    judge: bool = false,
    model_ready: bool = false,
    mode: Text(8) = .{},
    version: Text(24) = .{},
    err: Text(200) = .{},
    judge_err: Text(200) = .{},
    rows: [ROWS]Row = [_]Row{.{}} ** ROWS,
    n: usize = 0,

    const WireCase = struct { at: i64 = 0, paused: bool = false, key: []const u8 = "", name: []const u8 = "", level: []const u8 = "", verdict: []const u8 = "", by: []const u8 = "", summary: []const u8 = "", signals: []const []const u8 = &.{} };
    const Wire = struct { ok: bool = false, found: bool = false, running: bool = false, want_on: bool = false, judge: bool = false, model_ready: bool = false, mode: []const u8 = "", version: []const u8 = "", err: []const u8 = "", judge_err: []const u8 = "", cases: []const WireCase = &.{} };

    /// The newest ROWS cases are kept, as the server lists them (newest first).
    pub fn parse(gpa: std.mem.Allocator, body: []const u8) LocalSentinel {
        const p = std.json.parseFromSlice(Wire, gpa, body, .{ .ignore_unknown_fields = true }) catch return .{};
        defer p.deinit();
        const w = p.value;
        if (!w.ok) return .{};
        var s: LocalSentinel = .{ .read = true, .found = w.found, .running = w.running, .want_on = w.want_on, .judge = w.judge, .model_ready = w.model_ready };
        s.mode.set(w.mode);
        s.version.set(w.version);
        s.err.set(w.err);
        s.judge_err.set(w.judge_err);
        for (w.cases) |c| {
            if (s.n == ROWS) break;
            if (c.key.len != 32) continue;
            const r = &s.rows[s.n];
            r.* = .{ .at = c.at, .paused = c.paused };
            r.key.set(c.key);
            r.name.set(c.name);
            r.level.set(c.level);
            r.verdict.set(c.verdict);
            r.by.set(c.by);
            r.summary.set(c.summary);
            var sig: [120]u8 = undefined;
            var n: usize = 0;
            for (c.signals) |id| {
                const sep: []const u8 = if (n > 0) ", " else "";
                if (n + sep.len + id.len > sig.len) break;
                @memcpy(sig[n..][0..sep.len], sep);
                @memcpy(sig[n + sep.len ..][0..id.len], id);
                n += sep.len + id.len;
            }
            r.signals.set(sig[0..n]);
            s.n += 1;
        }
        return s;
    }
};

test "the sentinel on this computer parses, with its newest cases and who is waiting on the owner" {
    const a = std.testing.allocator;
    const k = "0123456789abcdef0123456789abcdef";
    const s = LocalSentinel.parse(a, "{\"ok\":true,\"found\":true,\"running\":true,\"want_on\":true,\"judge\":true,\"model_ready\":true,\"mode\":\"pause\",\"bin\":\"/usr/lib/garrett/garrett-agent\",\"version\":\"1.9.3\",\"err\":\"\",\"judge_err\":\"\",\"cases\":[" ++
        "{\"at\":120,\"paused\":true,\"key\":\"" ++ k ++ "\",\"level\":\"hostile\",\"name\":\"sh\",\"path\":\"/bin/sh\",\"parent\":\"nginx\",\"signals\":[\"web_shell\",\"download_and_run\"],\"verdict\":\"hold\",\"by\":\"judge\",\"confidence\":\"low\",\"summary\":\"Unclear.\"}," ++
        "{\"at\":110,\"paused\":true,\"key\":\"" ++ k ++ "\",\"name\":\"x\",\"signals\":[],\"verdict\":\"release\",\"by\":\"owner\"}," ++
        "{\"at\":100,\"paused\":false,\"key\":\"short\",\"name\":\"y\"}]}");
    try std.testing.expect(s.read and s.found and s.running and s.want_on and s.judge and s.model_ready);
    try std.testing.expectEqualStrings("pause", s.mode.str());
    try std.testing.expectEqualStrings("1.9.3", s.version.str());
    try std.testing.expectEqual(@as(usize, 2), s.n);
    try std.testing.expectEqualStrings("web_shell, download_and_run", s.rows[0].signals.str());
    try std.testing.expectEqualStrings("Unclear.", s.rows[0].summary.str());
    try std.testing.expect(s.rows[0].waiting());
    try std.testing.expect(!s.rows[1].waiting());
    try std.testing.expect(!LocalSentinel.parse(a, "not json").read);
    try std.testing.expect(!LocalSentinel.parse(a, "{\"ok\":false,\"err\":\"unauthorized\"}").read);
    try std.testing.expectEqualStrings("pause", local_modes[0].id);
}

/// The local server's answer to an install request (POST /api/v1/garrett/sentinel/install).
pub const SentinelInstall = struct {
    ok: bool = false,
    expires_at: i64 = 0,
    err: []const u8 = "",
    notice: []const u8 = "",
    windows: []const u8 = "",
    unix: []const u8 = "",
};

/// The arguments the system PowerShell is started with to run `command` as administrator: no profile, the
/// window left open on the result, and the command as one double-quoted argument. Null when the command
/// could not be passed that way whole (a double quote, a control or non-ASCII byte, or no room).
pub fn sentinelElevatedArgs(buf: []u8, command: []const u8) ?[]const u8 {
    if (command.len == 0) return null;
    for (command) |c| if (c == '"' or c < 0x20 or c >= 0x7f) return null;
    // A backslash before the closing quote would escape it.
    if (command[command.len - 1] == '\\') return null;
    return std.fmt.bufPrint(buf, "-NoProfile -NoExit -Command \"{s}\"", .{command}) catch null;
}

test "Sentinel status parses, and only the service's own manage page is kept" {
    const a = std.testing.allocator;
    const s = Sentinel.parse(a, "{\"ok\":true,\"signed_in\":true,\"known\":true,\"sentinel_ai\":true,\"install_active\":false,\"install_expires\":0,\"devices\":2,\"install_mode\":\"\",\"consent_version\":\"garrett-sentinel-install-v1\",\"agent_version\":\"1.9.3\",\"manage_url\":\"https://agent.garrettstimpson.ca/dashboard\",\"err\":\"\"}");
    try std.testing.expect(s.read and s.known and s.sentinel_ai and s.consent_ok and !s.install_active);
    try std.testing.expectEqual(@as(i64, 2), s.devices);
    try std.testing.expectEqualStrings("1.9.3", s.agent_version.str());
    try std.testing.expectEqualStrings("https://agent.garrettstimpson.ca/dashboard", s.manage_url.str());
    const other = Sentinel.parse(a, "{\"known\":true,\"sentinel_ai\":false,\"consent_version\":\"garrett-sentinel-install-v2\",\"manage_url\":\"https://agent.garrettstimpson.ca.evil.example/dashboard\"}");
    try std.testing.expect(other.read and other.known and !other.sentinel_ai and !other.consent_ok);
    try std.testing.expectEqual(@as(i64, -1), other.devices);
    try std.testing.expectEqualStrings("", other.manage_url.str());
    const refused = Sentinel.parse(a, "{\"known\":false,\"err\":\"Agent Garrett could not be reached.\"}");
    try std.testing.expect(refused.read and !refused.known);
    try std.testing.expectEqualStrings("Agent Garrett could not be reached.", refused.err.str());
    try std.testing.expect(!Sentinel.parse(a, "not json").read);
}

test "the four Sentinel modes are the service's, with pause first" {
    try std.testing.expectEqualStrings("pause", sentinel_modes[0].id);
    for ([_][]const u8{ "report", "pause", "decide", "kill" }) |want| {
        var found = false;
        for (sentinel_modes) |m| {
            if (std.mem.eql(u8, m.id, want)) found = true;
        }
        try std.testing.expect(found);
    }
}

test "the elevated PowerShell takes the command as one quoted argument, or not at all" {
    var b: [256]u8 = undefined;
    try std.testing.expectEqualStrings("-NoProfile -NoExit -Command \"$p='x'; & { Write-Output $p }\"", sentinelElevatedArgs(&b, "$p='x'; & { Write-Output $p }").?);
    for ([_][]const u8{ "", "Write-Output \"x\"", "a\nb", "a\tb", "caf\xc3\xa9", "dir C:\\" }) |bad| try std.testing.expect(sentinelElevatedArgs(&b, bad) == null);
    var small: [8]u8 = undefined;
    try std.testing.expect(sentinelElevatedArgs(&small, "Write-Output 1") == null);
}

test "an install answer parses with its commands whole, and a spent run forgets its command" {
    const a = std.testing.allocator;
    const p = try std.json.parseFromSlice(SentinelInstall, a, "{\"ok\":true,\"expires_at\":1800003600,\"mode\":\"pause\",\"notice\":\"Keep it private.\",\"windows\":\"& { 'a' }\",\"unix\":\"printf %s \\\"$b\\\"\"}", .{ .ignore_unknown_fields = true });
    defer p.deinit();
    try std.testing.expect(p.value.ok);
    try std.testing.expectEqualStrings("printf %s \"$b\"", p.value.unix);
    try std.testing.expectEqualStrings("& { 'a' }", p.value.windows);
    var run: SentinelRun = .{};
    run.unix.set(p.value.unix);
    run.wipe();
    try std.testing.expectEqual(@as(usize, 0), run.unix.len);
    for (run.unix.buf[0..16]) |c| try std.testing.expectEqual(@as(u8, 0), c);
}

/// What the membership opens. Chat, tasks, the dashboard and Settings are every plan's.
pub const Feature = enum { swarm, hub };

/// The membership rule: these are the top plan's. An account that could not be read opens nothing, so a
/// network fault never opens what the plan does not.
pub fn opens(a: *const Account, feature: Feature) bool {
    _ = feature;
    return a.known and a.member;
}

/// "$4.99" from 499.
pub fn money(buf: []u8, cents: i64) []const u8 {
    if (cents <= 0) return "";
    return std.fmt.bufPrint(buf, "${d}.{d:0>2}", .{ @divTrunc(cents, 100), @as(u64, @intCast(@mod(cents, 100))) }) catch "";
}

test "the account parses, keeps unlimited apart from zero, and opens only the service's own links" {
    const body =
        \\{"ok":true,"signed_in":true,"known":true,"plan":"agent","plan_name":"Agent","member":false,"active":true,"agent_active":true,
        \\ "email":"owner@example.com","workspace":"My instance","day_on":true,"day_used":12,"day_limit":60,"day_remaining":48,
        \\ "month_on":true,"month_limit":100,"month_used":40,"month_remaining":60,"wallet":250,"pack_credits":1000,"pack_cents":500,
        \\ "agent_name":"Agent","agent_cents":499,"max_name":"Max","max_cents":3500,
        \\ "url_billing":"https://agent.garrettstimpson.ca/dashboard#billing-panel","url_chat":"https://evil.example/chat","extra":1}
    ;
    const a = Account.parse(std.testing.allocator, body);
    try std.testing.expect(a.known and a.active and !a.member);
    try std.testing.expectEqualStrings("Agent", a.plan_name.str());
    try std.testing.expectEqual(@as(i64, 48), a.day_remaining);
    try std.testing.expectEqualStrings("https://agent.garrettstimpson.ca/dashboard#billing-panel", a.url_billing.str());
    try std.testing.expectEqualStrings("", a.url_chat.str());
    try std.testing.expect(!Account.parse(std.testing.allocator, "not json").known);
    const open_ended = Account.parse(std.testing.allocator, "{\"known\":true,\"active\":true}");
    try std.testing.expectEqual(@as(i64, -1), open_ended.day_limit);
    try std.testing.expectEqual(@as(i64, -1), open_ended.wallet);
}

test "the membership opens swarm and the hub, and an unread account opens nothing" {
    var a: Account = .{};
    for ([_]Feature{ .swarm, .hub }) |f| try std.testing.expect(!opens(&a, f));
    a.member = true; // claimed, but never read from the service
    try std.testing.expect(!opens(&a, .swarm));
    a.known = true;
    for ([_]Feature{ .swarm, .hub }) |f| try std.testing.expect(opens(&a, f));
    a.member = false;
    try std.testing.expect(!opens(&a, .hub));
}

test "the usage counter reads the month's credits, warns when low and says when it is out" {
    var buf: [96]u8 = undefined;
    var a: Account = .{};
    try std.testing.expect(a.usageLine(&buf) == null); // not read yet
    a.known = true;
    try std.testing.expectEqualStrings("No active plan", a.usageLine(&buf).?);
    a.active = true;
    try std.testing.expect(a.usageLine(&buf) == null); // no limit reported: nothing to count
    a.month_on = true;
    a.month_limit = 1000;
    a.month_remaining = 412;
    try std.testing.expectEqualStrings("412 of 1000 credits left", a.usageLine(&buf).?);
    try std.testing.expectEqual(Account.Level.fine, a.usage().?.level);
    a.month_remaining = 200;
    try std.testing.expectEqual(Account.Level.low, a.usage().?.level);
    a.wallet = 50;
    try std.testing.expectEqualStrings("200 of 1000 credits left + 50 bought", a.usageLine(&buf).?);
    a.wallet = 0;
    a.month_remaining = 0;
    try std.testing.expectEqualStrings("Out of credits", a.usageLine(&buf).?);
    try std.testing.expectEqual(Account.Level.out, a.usage().?.level);
    // credits remain but today's requests are spent
    a.month_remaining = 300;
    a.day_on = true;
    a.day_limit = 60;
    a.day_remaining = 0;
    try std.testing.expectEqualStrings("Today's requests are used up", a.usageLine(&buf).?);
    // a plan with only a daily limit counts requests
    a.month_on = false;
    a.day_remaining = 48;
    try std.testing.expectEqualStrings("48 of 60 requests left today", a.usageLine(&buf).?);
}

test "hosted work stops when an allowance is spent, unless purchased credits remain" {
    var a: Account = .{ .known = true, .active = true, .day_on = true, .day_remaining = 5, .month_on = true, .month_remaining = 10 };
    try std.testing.expect(a.canSpend());
    a.day_remaining = 0;
    try std.testing.expect(!a.canSpend());
    a.wallet = 100;
    try std.testing.expect(a.canSpend());
    a.wallet = 0;
    a.day_remaining = -1; // no daily limit
    a.month_remaining = 0;
    try std.testing.expect(!a.canSpend());
    a.month_on = false;
    try std.testing.expect(a.canSpend());
    a.active = false;
    try std.testing.expect(!a.canSpend());
}

test "money prints cents as dollars" {
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("$4.99", money(&b, 499));
    try std.testing.expectEqualStrings("$35.00", money(&b, 3500));
    try std.testing.expectEqualStrings("$5.05", money(&b, 505));
    try std.testing.expectEqualStrings("", money(&b, 0));
}
