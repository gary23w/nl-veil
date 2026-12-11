//! The Agent Garrett connection of one login, as the Settings card reads and changes it:
//!   GET    /api/v1/garrett/connection   connected or not, and how many tools the service listed
//!   POST   /api/v1/garrett/connection   {"api_key":"gtt_..."}: verify a dashboard key and save it sealed
//!   DELETE /api/v1/garrett/connection   disconnect: drop the browser sign-in and the saved key
//! The connection itself (the browser sign-in or the sealed key) is kept by cf_garrett.zig and garrett_oauth.zig.
const std = @import("std");
const builtin = @import("builtin");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const security_runtime = @import("../worker/garrett.zig");
const garrett_oauth = @import("garrett_oauth.zig");
const garrett_chats = @import("garrett_chats.zig");
const cf_garrett = @import("cf_garrett.zig");
const App = http.App;
const badReq = http.badReq;

pub fn status(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const managed = cf_garrett.managedFor(app, u.id, a);
    const paired = managed.present and managed.creds != null;
    if (paired and garrett_oauth.signedIn(app, u.id)) garrett_chats.kick(app, u.id, false);
    try res.json(.{ .ok = true, .managed = true, .legacy = false, .launched = paired, .url = if (paired) cf_garrett.MCP_URL else "", .mcp_url = if (paired) cf_garrett.MCP_URL else "", .status = if (paired) "connected" else "disconnected", .runtime_phase = if (paired) "connected" else "none", .runtime_ready = paired, .runtime_building = false, .tools = managed.tools, .checked_at = managed.checked_at, .cloud_sync_pending = false, .@"error" = "", .dashboard = cf_garrett.DASHBOARD }, .{});
}

/// POST verifies and saves a dashboard API key for the signed-in user.
pub fn connect(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Body = struct { api_key: []const u8 = "" };
    const body = std.json.parseFromSliceLeaky(Body, a, req.body() orelse "{}", .{}) catch return badReq(res, "Paste the API key generated in your Garrett dashboard.");
    const key = std.mem.trim(u8, body.api_key, " \r\n\t");
    if (!cf_garrett.validKey(key)) return badReq(res, "Open the Garrett dashboard, activate Trial or Agent, deploy your agent, and paste its gtt_ API key here.");
    const url: []const u8 = if (builtin.is_test) test_mcp_url orelse cf_garrett.MCP_URL else cf_garrett.MCP_URL;
    const checked = security_runtime.checkConnection(.{ .gpa = a, .io = app.io, .scratch = app.data, .url = url, .token = key });
    if (!checked.ok) return badReq(res, "Garrett could not verify this key. Check your plan, ready agent, and API key in the dashboard, then retry. Your existing connection is unchanged.");
    cf_garrett.saveManaged(app, u.id, key, checked.tools) catch return badReq(res, "Could not save the connection securely. Your existing connection is unchanged.");
    try res.json(.{ .ok = true, .managed = true, .url = cf_garrett.MCP_URL, .tools = checked.tools, .warning = "", .cloud_sync_pending = false }, .{});
}
pub var test_mcp_url: if (builtin.is_test) ?[]const u8 else void = if (builtin.is_test) null else {};

/// DELETE disconnects this app; the account and its hosted agent are untouched.
pub fn disconnect(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    garrett_oauth.forget(app, u.id); // the browser sign-in, when there is one: revoked and dropped
    cf_garrett.saveManaged(app, u.id, "", 0) catch return badReq(res, "Could not save the local disconnect. Retry.");
    try res.json(.{ .ok = true, .removed = true, .disconnected = true, .cloud_agent_retained = true, .warning = "" }, .{});
}

const tt = std.testing;
const fakehttp = @import("../worker/fakehttp.zig"); // TEST ONLY: the stand-in service

fn curlRuns(gpa: std.mem.Allocator, io: std.Io) bool {
    const r = std.process.run(gpa, io, .{ .argv = &.{ "curl", "--version" }, .stdout_limit = .limited(16 << 10) }) catch return false;
    gpa.free(r.stdout);
    gpa.free(r.stderr);
    return r.term == .exited and r.term.exited == 0;
}

test "connecting a dashboard key checks it with the service, keeps a good key when a new one is refused, and disconnects" {
    const a = tt.allocator;
    var threaded = std.Io.Threaded.init(a, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(a, io, "zig-garrett-connection-tmp");
    defer ta.deinit();
    if (!curlRuns(a, io)) return error.SkipZigTest;
    try ta.auth.register("garrett-owner@example.test", "correct horse battery");
    const token = try ta.auth.login("garrett-owner@example.test", "correct horse battery");
    defer a.free(token);
    const cookie = try std.fmt.allocPrint(a, http.COOKIE ++ "={s}", .{token});
    defer a.free(cookie);
    const user = ta.auth.whoami(token).?;
    const init_reply = fakehttp.wire("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-03-26\",\"serverInfo\":{\"name\":\"Garrett\",\"version\":\"1\"},\"capabilities\":{\"tools\":{}}}}");
    const tools_reply = fakehttp.wire("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"dns_records\"},{\"name\":\"gary_list_tasks\"}]}}");
    const refused = fakehttp.wire("{\"error\":\"This key is revoked\"}");
    const routes = [_]fakehttp.Route{ .{ .method = "POST", .path = "/mcp", .reply = init_reply, .times = 1 }, .{ .method = "POST", .path = "/mcp", .reply = tools_reply, .times = 1 } };
    var srv: fakehttp.Server = undefined;
    try srv.startRouted(io, &routes, refused);
    var running = true;
    defer if (running) srv.stop();
    var ub: [80]u8 = undefined;
    test_mcp_url = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/mcp", .{srv.port});
    defer test_mcp_url = null;
    const key = "gtt_" ++ "c" ** 64;
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", cookie);
        web.json(.{ .api_key = key });
        try connect(&ta.app, web.req, web.res);
        try web.expectStatus(200);
        try tt.expect(std.mem.indexOf(u8, web.res.body, key) == null);
    }
    try tt.expect(cf_garrett.connected(&ta.app, user.id, a));
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", cookie);
        web.json(.{ .api_key = "gtt_" ++ "d" ** 64 });
        try connect(&ta.app, web.req, web.res);
        try web.expectStatus(400);
    }
    const still = cf_garrett.credsFor(&ta.app, user.id, a).?;
    defer a.free(still.mcp_url);
    defer a.free(still.token);
    try tt.expectEqualStrings(key, still.token);
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", cookie);
        try status(&ta.app, web.req, web.res);
        try web.expectStatus(200);
        try tt.expect(std.mem.indexOf(u8, web.res.body, key) == null);
    }
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", cookie);
        try disconnect(&ta.app, web.req, web.res);
        try web.expectStatus(200);
    }
    try tt.expect(!cf_garrett.connected(&ta.app, user.id, a));
    srv.stop();
    running = false;
    try tt.expectEqual(@as(usize, 3), srv.countCalls("POST", "/mcp"));
    const wire = srv.request();
    try tt.expect(std.mem.indexOf(u8, wire, "Authorization: Bearer " ++ key) != null);
    try tt.expect(std.mem.indexOf(u8, wire, "initialize") != null);
}
