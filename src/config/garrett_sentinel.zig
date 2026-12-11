//! garrett_sentinel.zig — Sentinel for the signed-in Agent Garrett account.
//!
//! Sentinel is the service's agent for a computer: it is installed there with one command that carries a
//! one-hour key. The web dashboard creates that command; these two routes let the desk do the same with the
//! sign-in's token:
//!
//!   GET  /api/v1/garrett/sentinel            what the account has (the service's `garrett_sentinel` tool)
//!   POST /api/v1/garrett/sentinel/install    {"mode":"report|pause|decide|kill","consent":true}
//!                                            (the service's `garrett_sentinel_install` tool)
//!
//! The install answer is checked before anything is built from it: the key and both installer hashes are 64
//! lowercase hex, the mode is the one that was asked for, and the origin is this app's own service origin
//! (the host its sign-in is configured for). Every value that reaches a command line therefore has a fixed
//! alphabet. The two commands are then built here, byte for byte as the dashboard builds them
//! (public/environments.js, sentinelInstallCommands), with the installer hashes the service sent.
//!
//! Nothing is installed from here: the desk runs the Windows command in an elevated PowerShell, or shows the
//! other one to paste into a terminal. Nothing is kept: the key lives one hour and is shown once.

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const garrett = @import("../worker/garrett.zig"); // rpc: the one MCP call
const garrett_oauth = @import("garrett_oauth.zig");
const App = http.App;

/// The consent the service asks for with an install command, and the only one this app's wording covers.
pub const CONSENT_VERSION = "garrett-sentinel-install-v1";
pub const MODES = [_][]const u8{ "report", "pause", "decide", "kill" };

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

fn int(v: std.json.Value, key: []const u8, absent: i64) i64 {
    return switch (obj(v, key)) {
        .integer => |n| n,
        .float => |f| if (f >= 0 and f < 9.0e15) @intFromFloat(f) else absent,
        else => absent,
    };
}

pub fn modeOk(mode: []const u8) bool {
    for (MODES) |m| {
        if (std.mem.eql(u8, m, mode)) return true;
    }
    return false;
}

/// 64 lowercase hex characters: the install key and the installer hashes.
pub fn hex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

/// The service origin this app is configured for: scheme and host of the sign-in issuer, and only when it is
/// `https://` followed by lowercase letters, digits, dots and hyphens (the dashboard's own rule for the
/// origin it puts in a command). Null for anything else.
pub fn serviceOrigin(issuer: []const u8) ?[]const u8 {
    const scheme = "https://";
    if (!std.mem.startsWith(u8, issuer, scheme)) return null;
    const end = std.mem.indexOfScalarPos(u8, issuer, scheme.len, '/') orelse issuer.len;
    if (end == scheme.len) return null;
    for (issuer[scheme.len..end]) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '.' or c == '-')) return null;
    }
    return issuer[0..end];
}

/// Whether `url` is a page of the service at `origin`.
pub fn onOrigin(url: []const u8, origin: []const u8) bool {
    return origin.len > 0 and url.len > origin.len and std.mem.startsWith(u8, url, origin) and url[origin.len] == '/';
}

/// Why a tools/call answer is an error, in the service's words; null when it is not one.
pub fn toolError(root: std.json.Value) ?[]const u8 {
    const e = obj(root, "error");
    if (e == .string and e.string.len > 0) return e.string;
    if (e == .object) {
        const m = str(e, "message");
        return if (m.len > 0) m else "Agent Garrett refused the request.";
    }
    const result = obj(root, "result");
    if (!flag(result, "isError")) return null;
    const sc = obj(result, "structuredContent");
    if (str(sc, "error").len > 0) return str(sc, "error");
    if (str(sc, "message").len > 0) return str(sc, "message");
    const content = obj(result, "content");
    if (content == .array) for (content.array.items) |item| {
        if (str(item, "text").len > 0) return str(item, "text");
    };
    return "Agent Garrett refused the request.";
}

// ------------------------------------------------------------------------------ what the account has

/// The `garrett_sentinel` answer, flattened. Strings point into the parsed answer. -1 devices: not reported.
pub const Status = struct {
    known: bool = false,
    sentinel_ai: bool = false,
    install_active: bool = false,
    install_mode: []const u8 = "",
    install_expires: i64 = 0,
    consent_version: []const u8 = "",
    agent_version: []const u8 = "",
    devices: i64 = -1,
    manage_url: []const u8 = "",
    err: []const u8 = "",
};

/// `origin` is this app's service origin: a manage link anywhere else is dropped.
pub fn flattenStatus(v: std.json.Value, origin: []const u8) Status {
    if (v != .object) return .{};
    var s: Status = .{ .known = true, .sentinel_ai = flag(v, "sentinel_ai") };
    const pending = obj(v, "install");
    if (flag(pending, "active") and modeOk(str(pending, "mode"))) {
        s.install_active = true;
        s.install_mode = str(pending, "mode");
        s.install_expires = int(pending, "expires_at", 0);
    }
    s.consent_version = str(v, "consent_version");
    s.agent_version = str(v, "agent_version");
    s.devices = int(v, "devices_watched", -1);
    if (onOrigin(str(v, "manage_url"), origin)) s.manage_url = str(v, "manage_url");
    return s;
}

/// The flat JSON the desk reads. `signed_in` false means there is no account to show.
pub fn renderStatus(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), signed_in: bool, s: Status) !void {
    try out.print(gpa, "{{\"ok\":true,\"signed_in\":{},\"known\":{},\"sentinel_ai\":{},\"install_active\":{},\"install_expires\":{d},\"devices\":{d},\"install_mode\":", .{ signed_in, s.known, s.sentinel_ai, s.install_active, s.install_expires, s.devices });
    try http.jstr(gpa, out, s.install_mode);
    try out.appendSlice(gpa, ",\"consent_version\":");
    try http.jstr(gpa, out, s.consent_version);
    try out.appendSlice(gpa, ",\"agent_version\":");
    try http.jstr(gpa, out, s.agent_version);
    try out.appendSlice(gpa, ",\"manage_url\":");
    try http.jstr(gpa, out, s.manage_url);
    try out.appendSlice(gpa, ",\"err\":");
    try http.jstr(gpa, out, s.err);
    try out.append(gpa, '}');
}

/// A raw tools/call answer for `garrett_sentinel`, as a Status: the structured result, or why there is none.
pub fn readStatus(a: std.mem.Allocator, raw: []const u8, origin: []const u8) Status {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always }) catch return .{ .err = "Agent Garrett sent an answer this app could not read." };
    if (toolError(root)) |why| return .{ .err = why };
    const s = flattenStatus(obj(obj(root, "result"), "structuredContent"), origin);
    return if (s.known) s else .{ .err = "Agent Garrett sent an answer this app could not read." };
}

/// GET /api/v1/garrett/sentinel
pub fn status(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const creds = garrett_oauth.credsFor(app, u.id, a) orelse {
        try renderStatus(a, &out, false, .{});
        res.body = try res.arena.dupe(u8, out.items);
        return;
    };
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    var s: Status = .{ .err = "Agent Garrett could not be reached." };
    if (garrett.rpc(c, "tools/call", "{\"name\":\"garrett_sentinel\",\"arguments\":{}}")) |raw| {
        defer app.gpa.free(raw);
        s = readStatus(a, raw, serviceOrigin(app.garrett_oauth_issuer) orelse "");
        try renderStatus(a, &out, true, s);
    } else try renderStatus(a, &out, true, s);
    res.body = try res.arena.dupe(u8, out.items);
}

// ------------------------------------------------------------------------------ the install command

/// A checked `garrett_sentinel_install` answer. Strings point into the parsed answer.
pub const Install = struct {
    key: []const u8,
    mode: []const u8,
    origin: []const u8,
    expires_at: i64,
    sha_windows: []const u8,
    sha_unix: []const u8,
    notice: []const u8,
};

pub const InstallError = error{ BadKey, BadMode, BadSha, BadOrigin };

/// The structured result, accepted only when every value that reaches a command line is exactly what it must
/// be. `origin` is this app's service origin and `asked` the mode the owner chose: an answer naming another
/// origin or another mode is refused.
pub fn checkInstall(v: std.json.Value, origin: []const u8, asked: []const u8) InstallError!Install {
    const got: Install = .{
        .key = str(v, "key"),
        .mode = str(v, "mode"),
        .origin = str(v, "origin"),
        .expires_at = int(v, "expires_at", 0),
        .sha_windows = str(obj(v, "bootstrap_sha"), "windows"),
        .sha_unix = str(obj(v, "bootstrap_sha"), "unix"),
        .notice = str(v, "notice"),
    };
    if (!hex64(got.key)) return error.BadKey;
    if (!modeOk(got.mode) or !modeOk(asked) or !std.mem.eql(u8, got.mode, asked)) return error.BadMode;
    if (!hex64(got.sha_windows) or !hex64(got.sha_unix)) return error.BadSha;
    const mine = serviceOrigin(origin) orelse return error.BadOrigin;
    if (mine.len != origin.len or !std.mem.eql(u8, got.origin, origin)) return error.BadOrigin;
    return got;
}

/// The command for Linux and macOS, as the dashboard builds it.
pub fn unixCommand(gpa: std.mem.Allocator, i: Install) ![]u8 {
    return std.mem.concat(gpa, u8, &.{
        "( b=$(curl -fsSL ",
        i.origin,
        "/sentinel-install.sh && printf .) && b=${b%?} && h=$(printf %s \"$b\" | if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi) && [ \"${h%% *}\" = \"",
        i.sha_unix,
        "\" ] && printf %s \"$b\" | sudo /bin/sh -s -- --server ",
        i.origin,
        " --key ",
        i.key,
        " --mode ",
        i.mode,
        " )",
    });
}

/// The command for Windows PowerShell, as the dashboard builds it.
pub fn windowsCommand(gpa: std.mem.Allocator, i: Install) ![]u8 {
    return std.mem.concat(gpa, u8, &.{
        "$p=Join-Path $env:TEMP ('garrett-'+[Guid]::NewGuid().ToString('N')+'.ps1'); try { Invoke-WebRequest -UseBasicParsing -Uri '",
        i.origin,
        "/sentinel-install.ps1' -OutFile $p; $b=[IO.File]::ReadAllBytes($p); $sha=[Security.Cryptography.SHA256]::Create(); try { $h=([BitConverter]::ToString($sha.ComputeHash($b))).Replace('-','').ToLowerInvariant() } finally { $sha.Dispose() }; if ($h -cne '",
        i.sha_windows,
        "') { throw 'The Garrett installer changed. Stop here.' }; & ([ScriptBlock]::Create([Text.Encoding]::UTF8.GetString($b))) -Server '",
        i.origin,
        "' -Key '",
        i.key,
        "' -Mode '",
        i.mode,
        "' } finally { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }",
    });
}

fn refuse(res: *httpz.Response, why: []const u8) !void {
    return res.json(.{ .ok = false, .err = why }, .{});
}

/// POST /api/v1/garrett/sentinel/install {"mode":"...","consent":true}: ask the service for a one-hour
/// install key and answer the two ready commands. The owner's consent is required here as it is there.
pub fn install(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    const Body = struct { mode: []const u8 = "", consent: bool = false };
    const b = (req.json(Body) catch return http.badReq(res, "malformed JSON body")) orelse return http.badReq(res, "bad body");
    if (!modeOk(b.mode)) return http.badReq(res, "mode is report, pause, decide or kill");
    if (!b.consent) return http.badReq(res, "consent is required");
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const origin = serviceOrigin(app.garrett_oauth_issuer) orelse return refuse(res, "This app is not set up for an Agent Garrett service that Sentinel can be installed from.");
    const creds = garrett_oauth.credsFor(app, u.id, a) orelse return refuse(res, "Sign in to Agent Garrett first.");
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    const params = try std.mem.concat(a, u8, &.{ "{\"name\":\"garrett_sentinel_install\",\"arguments\":{\"consent\":true,\"consent_version\":\"", CONSENT_VERSION, "\",\"mode\":\"", b.mode, "\"}}" });
    const raw = garrett.rpc(c, "tools/call", params) orelse return refuse(res, "Agent Garrett could not be reached.");
    defer {
        std.crypto.secureZero(u8, raw); // it carries the install key
        app.gpa.free(raw);
    }
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always }) catch return refuse(res, "Agent Garrett sent an answer this app could not read.");
    if (toolError(root)) |why| return refuse(res, why);
    const got = checkInstall(obj(obj(root, "result"), "structuredContent"), origin, b.mode) catch
        return refuse(res, "Agent Garrett sent an install command this app could not verify. Nothing was run. Try again, or use the dashboard.");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.print(a, "{{\"ok\":true,\"expires_at\":{d},\"mode\":", .{got.expires_at});
    try http.jstr(a, &out, got.mode);
    try out.appendSlice(a, ",\"notice\":");
    try http.jstr(a, &out, got.notice);
    try out.appendSlice(a, ",\"windows\":");
    try http.jstr(a, &out, try windowsCommand(a, got));
    try out.appendSlice(a, ",\"unix\":");
    try http.jstr(a, &out, try unixCommand(a, got));
    try out.append(a, '}');
    res.body = try res.arena.dupe(u8, out.items);
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

const ORIGIN = "https://agent.example.test";
const KEY = "ab" ** 32;
const SHA_W = "2" ** 64;
const SHA_U = "1" ** 64;

fn installJson(a: std.mem.Allocator, key: []const u8, mode: []const u8, origin: []const u8, sha_w: []const u8, sha_u: []const u8) !std.json.Value {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(a, "{\"key\":");
    try http.jstr(a, &out, key);
    try out.appendSlice(a, ",\"mode\":");
    try http.jstr(a, &out, mode);
    try out.appendSlice(a, ",\"origin\":");
    try http.jstr(a, &out, origin);
    try out.appendSlice(a, ",\"expires_at\":1800003600,\"bootstrap_sha\":{\"windows\":");
    try http.jstr(a, &out, sha_w);
    try out.appendSlice(a, ",\"unix\":");
    try http.jstr(a, &out, sha_u);
    try out.appendSlice(a, "},\"notice\":\"Run the command on a computer you own or manage.\"}");
    return std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{});
}

test "the two commands are byte for byte what the dashboard builds" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try checkInstall(try installJson(a, KEY, "pause", ORIGIN, SHA_W, SHA_U), ORIGIN, "pause");
    try tt.expectEqual(@as(i64, 1800003600), got.expires_at);
    // Produced by the dashboard's own sentinelInstallCommands for these inputs.
    const unix =
        \\( b=$(curl -fsSL https://agent.example.test/sentinel-install.sh && printf .) && b=${b%?} && h=$(printf %s "$b" | if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi) && [ "${h%% *}" = "1111111111111111111111111111111111111111111111111111111111111111" ] && printf %s "$b" | sudo /bin/sh -s -- --server https://agent.example.test --key abababababababababababababababababababababababababababababababab --mode pause )
    ;
    const windows =
        \\$p=Join-Path $env:TEMP ('garrett-'+[Guid]::NewGuid().ToString('N')+'.ps1'); try { Invoke-WebRequest -UseBasicParsing -Uri 'https://agent.example.test/sentinel-install.ps1' -OutFile $p; $b=[IO.File]::ReadAllBytes($p); $sha=[Security.Cryptography.SHA256]::Create(); try { $h=([BitConverter]::ToString($sha.ComputeHash($b))).Replace('-','').ToLowerInvariant() } finally { $sha.Dispose() }; if ($h -cne '2222222222222222222222222222222222222222222222222222222222222222') { throw 'The Garrett installer changed. Stop here.' }; & ([ScriptBlock]::Create([Text.Encoding]::UTF8.GetString($b))) -Server 'https://agent.example.test' -Key 'abababababababababababababababababababababababababababababababab' -Mode 'pause' } finally { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
    ;
    try tt.expectEqualStrings(unix, try unixCommand(a, got));
    try tt.expectEqualStrings(windows, try windowsCommand(a, got));
    try tt.expectEqual(@as(usize, 441), unix.len);
    try tt.expectEqual(@as(usize, 786), windows.len);
    // The desk passes the Windows command inside one double-quoted argument.
    try tt.expect(std.mem.indexOfScalar(u8, try windowsCommand(a, got), '"') == null);
}

test "an install answer is refused unless the key, mode, hashes and origin are exactly right" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (MODES) |m| _ = try checkInstall(try installJson(a, KEY, m, ORIGIN, SHA_W, SHA_U), ORIGIN, m);

    for ([_][]const u8{ "", "ab", "AB" ** 32, "ab" ** 31 ++ "ag", "ab" ** 32 ++ "a", "ab" ** 31 ++ "';", "ab" ** 31 ++ "$(", "ab" ** 31 ++ " a", "ab" ** 31 ++ "\na" }) |bad|
        try tt.expectError(error.BadKey, checkInstall(try installJson(a, bad, "pause", ORIGIN, SHA_W, SHA_U), ORIGIN, "pause"));

    for ([_][]const u8{ "", "Pause", "pause ", "pause; reboot", "pause' -x '", "watch", "kill|sh" }) |bad|
        try tt.expectError(error.BadMode, checkInstall(try installJson(a, KEY, bad, ORIGIN, SHA_W, SHA_U), ORIGIN, "pause"));
    // A valid mode that is not the one the owner chose.
    try tt.expectError(error.BadMode, checkInstall(try installJson(a, KEY, "kill", ORIGIN, SHA_W, SHA_U), ORIGIN, "pause"));

    for ([_][]const u8{ "", "2" ** 63, "2" ** 65, "F" ** 64, "2" ** 63 ++ "'", "2" ** 62 ++ "\" ", "2" ** 60 ++ "`id`" }) |bad| {
        try tt.expectError(error.BadSha, checkInstall(try installJson(a, KEY, "pause", ORIGIN, bad, SHA_U), ORIGIN, "pause"));
        try tt.expectError(error.BadSha, checkInstall(try installJson(a, KEY, "pause", ORIGIN, SHA_W, bad), ORIGIN, "pause"));
    }

    for ([_][]const u8{ "", "https://evil.example.test", "https://agent.example.test.evil.example", "https://agent.example.test/", "https://agent.example.test/x", "http://agent.example.test", "https://agent.example.test;id", "https://agent.example.test' -x '", "https://agent.example.test && id", "https://AGENT.example.test", "https://agent.example.test:8443" }) |bad|
        try tt.expectError(error.BadOrigin, checkInstall(try installJson(a, KEY, "pause", bad, SHA_W, SHA_U), ORIGIN, "pause"));
    // An origin this app could not have been configured with is never trusted, even when the answer agrees.
    for ([_][]const u8{ "http://127.0.0.1:8787", "https://agent.example.test;id", "https://agent.example.test/" }) |bad|
        try tt.expectError(error.BadOrigin, checkInstall(try installJson(a, KEY, "pause", bad, SHA_W, SHA_U), bad, "pause"));

    try tt.expectError(error.BadKey, checkInstall(.null, ORIGIN, "pause"));
    try tt.expectError(error.BadSha, checkInstall(try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"key\":\"" ++ KEY ++ "\",\"mode\":\"pause\",\"origin\":\"" ++ ORIGIN ++ "\"}", .{}), ORIGIN, "pause"));
}

test "the service origin is the sign-in issuer's scheme and host, and only a plain https host" {
    try tt.expectEqualStrings("https://agent.example.test", serviceOrigin("https://agent.example.test/oauth/desktop").?);
    try tt.expectEqualStrings("https://agent.example.test", serviceOrigin("https://agent.example.test").?);
    for ([_][]const u8{ "", "https://", "https:///x", "http://agent.example.test/oauth", "https://agent.example.test:8443/oauth", "https://user@agent.example.test/", "https://Agent.example.test/", "https://agent.example.test;x/" }) |bad|
        try tt.expect(serviceOrigin(bad) == null);
    try tt.expect(onOrigin("https://agent.example.test/dashboard", ORIGIN));
    try tt.expect(!onOrigin("https://agent.example.test.evil.example/dashboard", ORIGIN));
    try tt.expect(!onOrigin("https://agent.example.test", ORIGIN));
    try tt.expect(!onOrigin("https://agent.example.test/dashboard", ""));
}

test "the Sentinel status flattens, and a manage link off the service is dropped" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const on = readStatus(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"sentinel_ai\":true,\"install\":{\"active\":true,\"mode\":\"pause\",\"created_at\":1800000000,\"expires_at\":1800003600},\"consent_version\":\"garrett-sentinel-install-v1\",\"modes\":[\"report\",\"pause\",\"decide\",\"kill\"],\"agent_version\":\"1.9.3\",\"devices_watched\":2,\"manage_url\":\"https://agent.example.test/dashboard\"},\"isError\":false}}", ORIGIN);
    try tt.expect(on.known and on.sentinel_ai and on.install_active);
    try tt.expectEqualStrings("pause", on.install_mode);
    try tt.expectEqual(@as(i64, 1800003600), on.install_expires);
    try tt.expectEqualStrings(CONSENT_VERSION, on.consent_version);
    try tt.expectEqualStrings("1.9.3", on.agent_version);
    try tt.expectEqual(@as(i64, 2), on.devices);
    try tt.expectEqualStrings("https://agent.example.test/dashboard", on.manage_url);

    const off = readStatus(a, "{\"result\":{\"structuredContent\":{\"sentinel_ai\":false,\"install\":{\"active\":false},\"consent_version\":\"garrett-sentinel-install-v1\",\"agent_version\":null,\"devices_watched\":null,\"manage_url\":\"https://evil.example.test/dashboard\"}}}", ORIGIN);
    try tt.expect(off.known and !off.sentinel_ai and !off.install_active);
    try tt.expectEqual(@as(i64, -1), off.devices);
    try tt.expectEqualStrings("", off.agent_version);
    try tt.expectEqualStrings("", off.manage_url);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    try renderStatus(a, &out, true, on);
    const back = try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{});
    try tt.expect(flag(back, "signed_in") and flag(back, "known") and flag(back, "sentinel_ai") and flag(back, "install_active"));
    try tt.expectEqual(@as(i64, 2), int(back, "devices", -1));
    try tt.expectEqualStrings("https://agent.example.test/dashboard", str(back, "manage_url"));
    out.clearRetainingCapacity();
    try renderStatus(a, &out, false, .{});
    const signed_out = try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{});
    try tt.expect(!flag(signed_out, "signed_in") and !flag(signed_out, "known"));
}

test "a refused tool call answers the service's own message" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const P = struct {
        fn parse(al: std.mem.Allocator, s: []const u8) std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, al, s, .{}) catch .null;
        }
    };
    try tt.expectEqualStrings("Letting AI judge a paused program is part of the Sentinel AI plan.", toolError(P.parse(a, "{\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Letting AI judge a paused program is part of the Sentinel AI plan.\"}],\"isError\":true}}")).?);
    try tt.expectEqualStrings("plan needed", toolError(P.parse(a, "{\"result\":{\"structuredContent\":{\"error\":\"plan needed\"},\"isError\":true}}")).?);
    try tt.expectEqualStrings("Unknown tool", toolError(P.parse(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"Unknown tool\"}}")).?);
    try tt.expectEqualStrings("payment required", toolError(P.parse(a, "{\"error\":\"payment required\"}")).?);
    try tt.expect(toolError(P.parse(a, "{\"result\":{\"structuredContent\":{\"sentinel_ai\":true},\"isError\":false}}")) == null);
    const refused = readStatus(a, "{\"error\":{\"message\":\"Unknown tool\"}}", ORIGIN);
    try tt.expect(!refused.known);
    try tt.expectEqualStrings("Unknown tool", refused.err);
    try tt.expect(!readStatus(a, "not json", ORIGIN).known);
    try tt.expect(!readStatus(a, "{\"result\":{}}", ORIGIN).known);
}
