//! garrett_account.zig — the signed-in Agent Garrett account, as the web dashboard shows it.
//!
//! The service's `garrett_account` tool answers the plan and what it allows, the hosted model allowance and
//! credits, the workspace, and where billing is managed. This reads it with the sign-in's token and serves a
//! flat copy to the desk:
//!
//!   GET /api/v1/garrett/account[?refresh=1]
//!
//! Nothing here is the app's own: the plan names and prices are the service's price list, read each time, and
//! `member` is the service's own plan id (max, or the operator's admin). The desk shows these and decides
//! what a membership opens (desk/src/garrett.zig); buying and changing a plan happen in the dashboard.
//!
//! The answer is kept for FRESH_S so the desk's poll is not one service call each. No copy is written to disk.

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const garrett = @import("../worker/garrett.zig"); // rpc: the one MCP call
const garrett_oauth = @import("garrett_oauth.zig");
const App = http.App;

const FRESH_S: i64 = 60;

/// The account, flattened. Every string is a slice of the buffers below it.
pub const Account = struct {
    ok: bool = false,
    plan: []const u8 = "",
    plan_name: []const u8 = "",
    member: bool = false,
    active: bool = false,
    agent_active: bool = false,
    chat_active: bool = false,
    email: []const u8 = "",
    workspace: []const u8 = "",
    access_until: i64 = 0,
    cancel: bool = false,
    saved_chats: i64 = -1,
    day_on: bool = false,
    day_used: i64 = 0,
    day_limit: i64 = -1,
    day_remaining: i64 = -1,
    day_reset: i64 = 0,
    month_on: bool = false,
    month_limit: i64 = 0,
    month_used: i64 = 0,
    month_remaining: i64 = 0,
    month_reset: i64 = 0,
    wallet: i64 = -1,
    pack_credits: i64 = 0,
    pack_cents: i64 = 0,
    pack_currency: []const u8 = "",
    agent_name: []const u8 = "",
    agent_cents: i64 = 0,
    max_name: []const u8 = "",
    max_cents: i64 = 0,
    url_billing: []const u8 = "",
    url_chat: []const u8 = "",
    url_dashboard: []const u8 = "",
};

fn nowS(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

fn obj(v: std.json.Value, key: []const u8) std.json.Value {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}

fn str(v: std.json.Value, key: []const u8) []const u8 {
    const got = obj(v, key);
    return if (got == .string) got.string else "";
}

fn flag(v: std.json.Value, key: []const u8) bool {
    const got = obj(v, key);
    return got == .bool and got.bool;
}

/// A count, or `absent` when the service sent null (no limit) or nothing.
fn int(v: std.json.Value, key: []const u8, absent: i64) i64 {
    return switch (obj(v, key)) {
        .integer => |n| n,
        .float => |f| if (f >= 0 and f < 9.0e15) @intFromFloat(f) else absent,
        else => absent,
    };
}

/// The service's answer (the tool's structured result), flattened. Strings point into `v`.
pub fn flatten(v: std.json.Value) Account {
    var a: Account = .{ .ok = true };
    const billing = obj(v, "billing");
    a.plan = str(billing, "plan");
    a.active = flag(billing, "active");
    a.agent_active = flag(billing, "agent_active");
    a.chat_active = flag(billing, "chat_active");
    a.access_until = int(billing, "access_until", 0);
    a.cancel = flag(billing, "cancel_at_period_end");
    a.saved_chats = int(billing, "saved_chats", -1);
    a.member = std.mem.eql(u8, a.plan, "max") or std.mem.eql(u8, a.plan, "admin");
    a.email = str(v, "email");
    a.workspace = str(obj(v, "workspace"), "label");

    const plans = obj(v, "plans");
    a.plan_name = str(obj(plans, a.plan), "name");
    a.agent_name = str(obj(plans, "agent"), "name");
    a.agent_cents = int(obj(plans, "agent"), "amount_cad", 0);
    a.max_name = str(obj(plans, "max"), "name");
    a.max_cents = int(obj(plans, "max"), "amount_cad", 0);

    const allowance = obj(v, "model_allowance");
    if (flag(allowance, "available")) {
        a.day_on = true;
        a.day_used = int(allowance, "used", 0);
        a.day_limit = int(allowance, "limit", -1);
        a.day_remaining = int(allowance, "remaining", -1);
        a.day_reset = int(allowance, "reset_at", 0);
    }
    const month = obj(allowance, "resources");
    if (flag(month, "enabled")) {
        a.month_on = true;
        a.month_limit = int(month, "limit", 0);
        a.month_used = int(month, "used", 0);
        a.month_remaining = int(month, "remaining", 0);
        a.month_reset = int(month, "reset_at", 0);
        // The app spends AI credits only. Where the service breaks the month down, count that part alone:
        // its total also holds hosted-compute credits, which would read as credits left after AI ran out.
        const ai = obj(obj(month, "buckets"), "ai");
        if (obj(ai, "limit") == .integer) {
            a.month_limit = int(ai, "limit", 0);
            a.month_used = int(ai, "used", 0);
            a.month_remaining = int(ai, "remaining", 0);
        }
    }
    const credits = obj(allowance, "credits");
    a.wallet = int(credits, "balance", -1);
    const offer = obj(credits, "offer");
    a.pack_credits = int(offer, "credits", 0);
    a.pack_cents = int(offer, "amount", 0);
    a.pack_currency = str(offer, "currency");

    const links = obj(v, "links");
    a.url_billing = str(links, "billing");
    a.url_chat = str(links, "chat");
    a.url_dashboard = str(links, "dashboard");
    return a;
}

/// The flat JSON the desk reads. `signed_in` false means there is no account to show.
pub fn render(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), signed_in: bool, a: Account, checked_at: i64) !void {
    try out.print(gpa, "{{\"ok\":true,\"signed_in\":{},\"known\":{},\"plan\":", .{ signed_in, a.ok });
    try http.jstr(gpa, out, a.plan);
    try out.appendSlice(gpa, ",\"plan_name\":");
    try http.jstr(gpa, out, a.plan_name);
    try out.print(gpa, ",\"member\":{},\"active\":{},\"agent_active\":{},\"chat_active\":{},\"email\":", .{ a.member, a.active, a.agent_active, a.chat_active });
    try http.jstr(gpa, out, a.email);
    try out.appendSlice(gpa, ",\"workspace\":");
    try http.jstr(gpa, out, a.workspace);
    try out.print(gpa, ",\"access_until\":{d},\"cancel\":{},\"saved_chats\":{d}", .{ a.access_until, a.cancel, a.saved_chats });
    try out.print(gpa, ",\"day_on\":{},\"day_used\":{d},\"day_limit\":{d},\"day_remaining\":{d},\"day_reset\":{d}", .{ a.day_on, a.day_used, a.day_limit, a.day_remaining, a.day_reset });
    try out.print(gpa, ",\"month_on\":{},\"month_limit\":{d},\"month_used\":{d},\"month_remaining\":{d},\"month_reset\":{d}", .{ a.month_on, a.month_limit, a.month_used, a.month_remaining, a.month_reset });
    try out.print(gpa, ",\"wallet\":{d},\"pack_credits\":{d},\"pack_cents\":{d},\"pack_currency\":", .{ a.wallet, a.pack_credits, a.pack_cents });
    try http.jstr(gpa, out, a.pack_currency);
    try out.appendSlice(gpa, ",\"agent_name\":");
    try http.jstr(gpa, out, a.agent_name);
    try out.print(gpa, ",\"agent_cents\":{d},\"max_name\":", .{a.agent_cents});
    try http.jstr(gpa, out, a.max_name);
    try out.print(gpa, ",\"max_cents\":{d},\"url_billing\":", .{a.max_cents});
    try http.jstr(gpa, out, a.url_billing);
    try out.appendSlice(gpa, ",\"url_chat\":");
    try http.jstr(gpa, out, a.url_chat);
    try out.appendSlice(gpa, ",\"url_dashboard\":");
    try http.jstr(gpa, out, a.url_dashboard);
    try out.print(gpa, ",\"checked_at\":{d}}}", .{checked_at});
}

// ------------------------------------------------------------------------------ the kept answer

var kept_mtx: std.Io.Mutex = .init;
var kept_uid: u64 = 0;
var kept_at: i64 = 0;
var kept_len: usize = 0;
var kept: [4096]u8 = undefined;

fn keptFor(io: std.Io, uid: u64, out: *[4096]u8) ?[]const u8 {
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    if (kept_len == 0 or kept_uid != uid or nowS(io) - kept_at >= FRESH_S) return null;
    @memcpy(out[0..kept_len], kept[0..kept_len]);
    return out[0..kept_len];
}

fn keep(io: std.Io, uid: u64, body: []const u8, member: bool) void {
    if (body.len > kept.len) return;
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    last_uid = uid;
    last_member = member;
    @memcpy(kept[0..body.len], body);
    kept_len = body.len;
    kept_uid = uid;
    kept_at = nowS(io);
}

/// Forget the kept answer (a sign-out, or a sign-in as someone else).
pub fn forget(io: std.Io) void {
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    kept_len = 0;
    last_member = null;
}

// ------------------------------------------------------------------------------ the membership, server side
//
// The desk hides the membership's tabs, but the routes behind them are reachable without the desk (the
// command line, a script, a chat's cast tool). So the server asks the same question before it starts a swarm
// or a tater-tot. The answer is the service's: the kept account while it is fresh, else a new read. When the
// service cannot be reached, the last answer it gave during this run stands; with none, nothing starts.

var last_uid: u64 = 0;
var last_member: ?bool = null;

pub const Standing = enum { member, not_member, signed_out, unknown };

/// What the last answer for `uid` said, kept answer or not; null when the service has not answered for them.
fn lastStanding(io: std.Io, uid: u64, fresh_only: bool) ?bool {
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    if (last_uid != uid) return null;
    if (fresh_only and (kept_len == 0 or kept_uid != uid or nowS(io) - kept_at >= FRESH_S)) return null;
    return last_member;
}

pub fn standing(app: *App, uid: u64) Standing {
    if (lastStanding(app.io, uid, true)) |m| return if (m) .member else .not_member;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const creds = garrett_oauth.credsFor(app, uid, a) orelse return .signed_out;
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    if (garrett.rpc(c, "tools/call", "{\"name\":\"garrett_account\",\"arguments\":{}}")) |raw| {
        defer app.gpa.free(raw);
        if (structured(a, raw)) |v| {
            const acct = flatten(v);
            var out: std.ArrayListUnmanaged(u8) = .empty;
            if (render(a, &out, true, acct, nowS(app.io))) |_| keep(app.io, uid, out.items, acct.member) else |_| {}
            return if (acct.member) .member else .not_member;
        }
    }
    if (lastStanding(app.io, uid, false)) |m| return if (m) .member else .not_member;
    return .unknown;
}

/// Why `s` does not start a swarm or a tater-tot; null when it does.
pub fn refusal(s: Standing) ?[]const u8 {
    return switch (s) {
        .member => null,
        .not_member => "Swarms are part of the top Agent Garrett membership. See plans in Settings.",
        .signed_out => "Sign in to Agent Garrett to use swarms.",
        .unknown => "Your Agent Garrett plan could not be checked. Check your connection and try again.",
    };
}

/// The gate itself: null when the server may start the work for `uid`.
pub fn gate(app: *App, uid: u64) ?[]const u8 {
    if (!app.membership_gate) return null;
    return refusal(standing(app, uid));
}

/// GET /api/v1/garrett/account: the signed-in account, from the service or the kept answer.
pub fn account(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    const q = try req.query();
    const refresh = std.mem.eql(u8, q.get("refresh") orelse "0", "1");
    var kb: [4096]u8 = undefined;
    if (!refresh) if (keptFor(app.io, u.id, &kb)) |body| {
        res.body = try res.arena.dupe(u8, body);
        return;
    };
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const creds = garrett_oauth.credsFor(app, u.id, a) orelse {
        try render(a, &out, false, .{}, nowS(app.io));
        res.body = try res.arena.dupe(u8, out.items);
        return;
    };
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    var acct: Account = .{};
    if (garrett.rpc(c, "tools/call", "{\"name\":\"garrett_account\",\"arguments\":{}}")) |raw| {
        defer app.gpa.free(raw);
        if (structured(a, raw)) |v| acct = flatten(v);
    }
    try render(a, &out, true, acct, nowS(app.io));
    // Only an answer the service gave is kept: an unreachable service is asked again on the next poll.
    if (acct.ok) keep(app.io, u.id, out.items, acct.member);
    res.body = try res.arena.dupe(u8, out.items);
}

/// The `structuredContent` of an MCP tools/call answer, copied into `a`; null for an error answer.
fn structured(a: std.mem.Allocator, raw: []const u8) ?std.json.Value {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always }) catch return null;
    const result = obj(root, "result");
    if (flag(result, "isError")) return null;
    const value = obj(result, "structuredContent");
    return if (value == .object) value else null;
}

// ------------------------------------------------------------------------------ the account's setup switches
//
//   GET  /api/v1/garrett/settings                     read them
//   POST /api/v1/garrett/settings {mode|weekly_summary|email_alerts}   change one or more, then read
//
// The service's `garrett_account_settings` tool does both and applies the account's own rules. The alert
// address, monitoring and billing are not offered by it: those stay in the dashboard.

/// The switches, flattened. Strings point into the parsed answer.
pub const Settings = struct {
    known: bool = false,
    access: bool = false,
    mode: []const u8 = "",
    weekly: bool = false,
    alerts: bool = false,
    alerts_confirmed: bool = false,
    alerts_address: []const u8 = "",
    err: []const u8 = "",
    note: []const u8 = "",
};

fn firstStr(v: std.json.Value, key: []const u8) []const u8 {
    const got = obj(v, key);
    if (got != .array or got.array.items.len == 0) return "";
    return if (got.array.items[0] == .string) got.array.items[0].string else "";
}

/// A tools/call answer for the settings tool: its structured result whether or not a change was refused
/// (a refusal still carries the switches as they are, and why).
pub fn flattenSettings(a: std.mem.Allocator, raw: []const u8) Settings {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always }) catch return .{};
    const v = obj(obj(root, "result"), "structuredContent");
    if (v != .object or obj(v, "alerts") != .object) return .{};
    const alerts = obj(v, "alerts");
    return .{ .known = true, .access = flag(v, "protection_access"), .mode = str(v, "mode"), .weekly = flag(v, "weekly_summary"), .alerts = flag(alerts, "enabled"), .alerts_confirmed = flag(alerts, "confirmed"), .alerts_address = str(alerts, "address"), .err = firstStr(v, "errors"), .note = firstStr(v, "notes") };
}

pub fn renderSettings(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: Settings) !void {
    try out.print(gpa, "{{\"ok\":true,\"set_known\":{},\"set_access\":{},\"set_weekly\":{},\"set_alerts\":{},\"set_alerts_confirmed\":{},\"set_mode\":", .{ s.known, s.access, s.weekly, s.alerts, s.alerts_confirmed });
    try http.jstr(gpa, out, s.mode);
    try out.appendSlice(gpa, ",\"set_alerts_address\":");
    try http.jstr(gpa, out, s.alerts_address);
    try out.appendSlice(gpa, ",\"set_err\":");
    try http.jstr(gpa, out, s.err);
    try out.appendSlice(gpa, ",\"set_note\":");
    try http.jstr(gpa, out, s.note);
    try out.append(gpa, '}');
}

/// GET or POST /api/v1/garrett/settings.
pub fn settings(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var args: std.ArrayListUnmanaged(u8) = .empty;
    try args.append(a, '{');
    if (req.method == .POST) {
        const Body = struct { mode: ?[]const u8 = null, weekly_summary: ?bool = null, email_alerts: ?bool = null };
        const b = (req.json(Body) catch return http.badReq(res, "malformed JSON body")) orelse return http.badReq(res, "bad body");
        if (b.mode) |m| {
            if (!std.mem.eql(u8, m, "auto") and !std.mem.eql(u8, m, "manual")) return http.badReq(res, "mode is auto or manual");
            try args.print(a, "\"mode\":\"{s}\"", .{m});
        }
        if (b.weekly_summary) |w| try args.print(a, "{s}\"weekly_summary\":{}", .{ if (args.items.len > 1) "," else "", w });
        if (b.email_alerts) |e| try args.print(a, "{s}\"email_alerts\":{}", .{ if (args.items.len > 1) "," else "", e });
        if (args.items.len == 1) return http.badReq(res, "nothing to change");
    }
    try args.append(a, '}');
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var got: Settings = .{};
    if (garrett_oauth.credsFor(app, u.id, a)) |creds| {
        const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
        const params = try std.fmt.allocPrint(a, "{{\"name\":\"garrett_account_settings\",\"arguments\":{s}}}", .{args.items});
        if (garrett.rpc(c, "tools/call", params)) |raw| {
            defer app.gpa.free(raw);
            got = flattenSettings(a, raw);
        }
    }
    try renderSettings(a, &out, got);
    res.body = try res.arena.dupe(u8, out.items);
}

/// Where a billing link may point: the Agent Garrett site, or Stripe's own checkout and billing pages.
pub fn billingUrlAllowed(url: []const u8) bool {
    for ([_][]const u8{ "https://agent.garrettstimpson.ca/", "https://checkout.stripe.com/", "https://billing.stripe.com/" }) |origin| {
        if (std.mem.startsWith(u8, url, origin)) return true;
    }
    return false;
}

/// POST /api/v1/garrett/billing {"intent":"credits"|"plan"|"manage","plan":"max"}: the link the owner opens
/// to buy a credit pack, change plan or manage billing. The service answers a Stripe-hosted page where it
/// can, else its dashboard's billing panel with the reason. Asking for the link charges and changes nothing:
/// the owner confirms on the page it opens.
pub fn billingLink(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    const Body = struct { intent: []const u8 = "", plan: []const u8 = "" };
    const b = (req.json(Body) catch return http.badReq(res, "malformed JSON body")) orelse return http.badReq(res, "bad body");
    const is_plan = std.mem.eql(u8, b.intent, "plan");
    if (!is_plan and !std.mem.eql(u8, b.intent, "credits") and !std.mem.eql(u8, b.intent, "manage")) return http.badReq(res, "intent is credits, plan or manage");
    var plan_ok = false;
    for ([_][]const u8{ "chat", "agent", "security", "max" }) |p| {
        if (std.mem.eql(u8, b.plan, p)) plan_ok = true;
    }
    if (is_plan and !plan_ok) return http.badReq(res, "choose a plan");
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const creds = garrett_oauth.credsFor(app, u.id, a) orelse return res.json(.{ .ok = false, .err = "Sign in to Agent Garrett first." }, .{});
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    const params = if (is_plan)
        try std.fmt.allocPrint(a, "{{\"name\":\"garrett_billing_link\",\"arguments\":{{\"intent\":\"plan\",\"plan\":\"{s}\"}}}}", .{b.plan})
    else
        try std.fmt.allocPrint(a, "{{\"name\":\"garrett_billing_link\",\"arguments\":{{\"intent\":\"{s}\"}}}}", .{b.intent});
    const raw = garrett.rpc(c, "tools/call", params) orelse return res.json(.{ .ok = false, .err = "Agent Garrett could not be reached." }, .{});
    defer app.gpa.free(raw);
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always }) catch return res.json(.{ .ok = false, .err = "Agent Garrett sent an answer this app could not read." }, .{});
    const v = obj(obj(root, "result"), "structuredContent");
    const url = str(v, "url");
    if (v != .object or !billingUrlAllowed(url)) return res.json(.{ .ok = false, .err = "Agent Garrett did not return a billing page. Open the dashboard to manage billing." }, .{});
    // A purchase or plan change is about to happen in the browser: the kept account answer is read again after it.
    forget(app.io);
    return res.json(.{ .ok = true, .url = url, .hosted = flag(v, "hosted"), .reason = str(v, "reason") }, .{});
}

// ------------------------------------------------------------------------------ tests

test "a billing link opens only the Agent Garrett site or Stripe's own pages" {
    try std.testing.expect(billingUrlAllowed("https://checkout.stripe.com/c/pay/cs_test_x"));
    try std.testing.expect(billingUrlAllowed("https://billing.stripe.com/p/session/x"));
    try std.testing.expect(billingUrlAllowed("https://agent.garrettstimpson.ca/dashboard#billing-panel"));
    try std.testing.expect(!billingUrlAllowed("https://checkout.stripe.com.evil.example/x"));
    try std.testing.expect(!billingUrlAllowed("http://checkout.stripe.com/x"));
    try std.testing.expect(!billingUrlAllowed(""));
}

test "only a membership starts a swarm or a tater-tot, and the last answer stands for its own user only" {
    const io = std.testing.io;
    forget(io);
    try std.testing.expect(refusal(.member) == null);
    for ([_]Standing{ .not_member, .signed_out, .unknown }) |s| try std.testing.expect(refusal(s) != null);
    try std.testing.expect(lastStanding(io, 7, false) == null);
    keep(io, 7, "{}", true);
    try std.testing.expectEqual(@as(?bool, true), lastStanding(io, 7, true));
    try std.testing.expect(lastStanding(io, 8, false) == null);
    keep(io, 7, "{}", false);
    try std.testing.expectEqual(@as(?bool, false), lastStanding(io, 7, false));
    forget(io);
    try std.testing.expect(lastStanding(io, 7, false) == null);
}

const tt = std.testing;

test "the month's count is the AI part alone where the service breaks it down" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = "{\"billing\":{\"plan\":\"agent\",\"active\":true},\"model_allowance\":{\"available\":true,\"resources\":{\"enabled\":true,\"limit\":1060,\"used\":1000,\"remaining\":60,\"buckets\":{\"ai\":{\"limit\":1000,\"used\":1000,\"remaining\":0},\"runtime\":{\"limit\":60,\"used\":0,\"remaining\":60}}}}}";
    const acct = flatten(try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{}));
    try std.testing.expect(acct.month_on);
    try std.testing.expectEqual(@as(i64, 1000), acct.month_limit);
    try std.testing.expectEqual(@as(i64, 0), acct.month_remaining);
}

const SAMPLE =
    \\{"email":"owner@example.com",
    \\ "billing":{"plan":"agent","active":true,"agent_active":true,"chat_active":true,"access_until":1800000000,"cancel_at_period_end":false,"saved_chats":3,"daily_model_calls":60},
    \\ "plans":{"chat":{"name":"Chat","amount_cad":299},"agent":{"name":"Agent","amount_cad":499},"security":{"name":"Security","amount_cad":1337},"max":{"name":"Max","amount_cad":3500}},
    \\ "model_allowance":{"available":true,"reset_at":1700086400,"used":12,"limit":60,"remaining":48,
    \\   "resources":{"enabled":true,"limit":100,"used":40,"remaining":60,"reset_at":1701388800},
    \\   "credits":{"balance":250,"free":0,"purchased":250,"offer":{"credits":1000,"amount":500,"currency":"cad"}}},
    \\ "workspace":{"id":"w1","label":"My instance","status":"ready"},
    \\ "links":{"dashboard":"https://agent.garrettstimpson.ca/dashboard","billing":"https://agent.garrettstimpson.ca/dashboard#billing-panel","chat":"https://agent.garrettstimpson.ca/chat"}}
;

test "the account flattens to what the desk shows, with the service's own names and prices" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const acct = flatten(try std.json.parseFromSliceLeaky(std.json.Value, a, SAMPLE, .{}));
    try tt.expect(acct.ok and acct.active and acct.agent_active and !acct.member);
    try tt.expectEqualStrings("agent", acct.plan);
    try tt.expectEqualStrings("Agent", acct.plan_name);
    try tt.expectEqual(@as(i64, 499), acct.agent_cents);
    try tt.expectEqual(@as(i64, 3500), acct.max_cents);
    try tt.expectEqualStrings("Max", acct.max_name);
    try tt.expectEqual(@as(i64, 48), acct.day_remaining);
    try tt.expectEqual(@as(i64, 60), acct.month_remaining);
    try tt.expectEqual(@as(i64, 250), acct.wallet);
    try tt.expectEqual(@as(i64, 1000), acct.pack_credits);
    try tt.expectEqual(@as(i64, 500), acct.pack_cents);
    try tt.expectEqualStrings("My instance", acct.workspace);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    try render(a, &out, true, acct, 7);
    const back = try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{});
    try tt.expectEqualStrings("https://agent.garrettstimpson.ca/dashboard#billing-panel", str(back, "url_billing"));
    try tt.expect(flag(back, "signed_in") and flag(back, "known") and !flag(back, "member"));
    try tt.expectEqual(@as(i64, 7), int(back, "checked_at", 0));
}

test "membership is the service's Max plan or its operator, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ .{ "max", true }, .{ "admin", true }, .{ "agent", false }, .{ "security", false }, .{ "chat", false }, .{ "none", false }, .{ "", false } }) |case| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"billing\":{\"plan\":\"" ++ case[0] ++ "\"}}", .{});
        try tt.expectEqual(case[1], flatten(v).member);
    }
}

test "an account with no limits and no allowance report reads as unlimited and unknown, not as zero left" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"billing\":{\"plan\":\"admin\",\"active\":true,\"saved_chats\":null},\"model_allowance\":{\"available\":true,\"used\":3,\"limit\":null,\"remaining\":null}}", .{});
    const acct = flatten(v);
    try tt.expect(acct.day_on and !acct.month_on);
    try tt.expectEqual(@as(i64, -1), acct.day_limit);
    try tt.expectEqual(@as(i64, -1), acct.day_remaining);
    try tt.expectEqual(@as(i64, -1), acct.saved_chats);
    try tt.expectEqual(@as(i64, -1), acct.wallet);
    const none = flatten(try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"billing\":{\"plan\":\"none\"},\"model_allowance\":{\"available\":false}}", .{}));
    try tt.expect(!none.day_on and !none.active);
}

test "an error answer from the service is not an account" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expect(structured(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"error\":\"x\"},\"isError\":true}}") == null);
    try tt.expect(structured(a, "{\"error\":\"MCP access requires a paid plan\"}") == null);
    try tt.expect(structured(a, "not json") == null);
}

test "the setup switches flatten, and a refused change still carries them with the reason" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = flattenSettings(a, "{\"result\":{\"structuredContent\":{\"ok\":true,\"errors\":[],\"notes\":[\"Auto setup started.\"],\"protection_access\":true,\"mode\":\"auto\",\"weekly_summary\":true,\"alerts\":{\"enabled\":true,\"confirmed\":false,\"address\":\"o***@example.com\"}},\"isError\":false}}");
    try tt.expect(ok.known and ok.access and ok.weekly and ok.alerts and !ok.alerts_confirmed);
    try tt.expectEqualStrings("auto", ok.mode);
    try tt.expectEqualStrings("o***@example.com", ok.alerts_address);
    try tt.expectEqualStrings("Auto setup started.", ok.note);
    const refused = flattenSettings(a, "{\"result\":{\"structuredContent\":{\"ok\":false,\"errors\":[\"A paid plan is needed.\"],\"notes\":[],\"protection_access\":false,\"mode\":null,\"weekly_summary\":false,\"alerts\":{\"enabled\":false,\"confirmed\":false,\"address\":null}},\"isError\":true}}");
    try tt.expect(refused.known and !refused.access);
    try tt.expectEqualStrings("", refused.mode);
    try tt.expectEqualStrings("A paid plan is needed.", refused.err);
    try tt.expect(!flattenSettings(a, "{\"error\":\"payment required\"}").known);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try renderSettings(a, &out, ok);
    const back = try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{});
    try tt.expect(flag(back, "set_known") and flag(back, "set_weekly"));
    try tt.expectEqualStrings("auto", str(back, "set_mode"));
}
