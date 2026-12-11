//! Garrett dashboard handoff: accept a key or the copied MCP configuration.
//! The desktop never needs the user's Cloudflare or Stripe credentials.
const std = @import("std");
pub const dashboard = "https://agent.garrettstimpson.ca/dashboard";
pub const logs = "https://agent.garrettstimpson.ca/logs";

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

/// What the membership opens. Chat, tasks, the dashboard and Settings are every plan's.
pub const Feature = enum { swarm, tots, hub };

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

test "the membership opens swarm, taters and the hub, and an unread account opens nothing" {
    var a: Account = .{};
    for ([_]Feature{ .swarm, .tots, .hub }) |f| try std.testing.expect(!opens(&a, f));
    a.member = true; // claimed, but never read from the service
    try std.testing.expect(!opens(&a, .swarm));
    a.known = true;
    for ([_]Feature{ .swarm, .tots, .hub }) |f| try std.testing.expect(opens(&a, f));
    a.member = false;
    try std.testing.expect(!opens(&a, .tots));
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
