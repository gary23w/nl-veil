//! garrett_oauth.zig — "Sign in with Agent Garrett": the app's own login, in the browser.
//!
//! Agent Garrett runs an OAuth 2.1 server for its desktop app
//! (`{ISSUER}`: register, authorize, token, revoke; PKCE S256, public clients, loopback redirects). This file
//! is this app's client of it:
//!
//!   start     POST /api/v1/oauth/garrett/start     registers this install as a client (its one redirect is
//!             this server's loopback callback), and answers the authorize URL the desk opens in the browser.
//!             The person signs in there, with whatever sign-in their account uses, and approves.
//!   callback  GET  /api/v1/oauth/garrett/callback  the browser comes back with a code; it is exchanged for
//!             an access token (an hour) and a refresh token, sealed in the key vault under the user.
//!
//! No key is typed or pasted anywhere. The access token is what the Agent Garrett tool belt sends
//! (credsFor, read by cf_garrett.managedFor), refreshed here when it is about to run out; the refresh token
//! rotates on every use, so a refresh is claimed by one thread and the others wait for what it stored.
//! Signing out (forget) revokes the grant on the service, best effort, and drops the sealed bundle.

const std = @import("std");
const builtin = @import("builtin");
const httpz = @import("httpz");
const bu = @import("../worker/browser/util.zig"); // sleepMs: a raw-thread sleep, no Io park
const http = @import("../gateway/http.zig");
const cf_oauth = @import("cf_oauth.zig"); // the one curl transport, and the PKCE and encoding helpers
const cf_garrett = @import("cf_garrett.zig");
const garrett_account = @import("garrett_account.zig"); // its kept answer is dropped on sign-in and sign-out
const garrett_chats = @import("garrett_chats.zig"); // the web app's chats, mirrored down after a sign-in
const App = http.App;

/// The authorization server, as its metadata names it (/.well-known/oauth-authorization-server/oauth/desktop).
pub const ISSUER = "https://agent.garrettstimpson.ca/oauth/desktop";
/// The resource the tokens are for: the MCP endpoint, as its own metadata names it.
pub const RESOURCE = "https://api.garrettstimpson.ca/desktop/mcp";
const SCOPE = "mcp:use";
/// Vault slot of the sealed bundle. Its `account_id` field holds the client id this install registered.
pub const PROVIDER = "garrett-oauth";
const CLIENT_NAME = "Agent Garrett desktop";
/// Refresh when the access token is within this many seconds of running out.
const REFRESH_SKEW_S: i64 = 120;
const REFRESH_WAIT_MS: u32 = 20_000;

fn nowS(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

// ------------------------------------------------------------------------------ the flows in flight

const Pending = struct {
    state: [48]u8 = undefined,
    state_len: usize = 0,
    verifier: [64]u8 = undefined,
    verifier_len: usize = 0,
    client: [48]u8 = undefined,
    client_len: usize = 0,
    uid: u64 = 0,
    created_s: i64 = 0,
};
const PENDING_TTL_S: i64 = 600; // the service keeps an authorization request for ten minutes
var pending_mtx: std.Io.Mutex = .init;
var pending: [8]Pending = @splat(.{});

fn storePending(io: std.Io, state: []const u8, verifier: []const u8, client: []const u8, uid: u64) void {
    pending_mtx.lockUncancelable(io);
    defer pending_mtx.unlock(io);
    const now = nowS(io);
    var slot: usize = 0;
    var oldest: i64 = std.math.maxInt(i64);
    for (&pending, 0..) |*p, i| {
        if (p.state_len == 0 or now - p.created_s > PENDING_TTL_S) {
            slot = i;
            break;
        }
        if (p.created_s < oldest) {
            oldest = p.created_s;
            slot = i;
        }
    }
    var p = &pending[slot];
    p.* = .{};
    p.state_len = @min(state.len, p.state.len);
    @memcpy(p.state[0..p.state_len], state[0..p.state_len]);
    p.verifier_len = @min(verifier.len, p.verifier.len);
    @memcpy(p.verifier[0..p.verifier_len], verifier[0..p.verifier_len]);
    p.client_len = @min(client.len, p.client.len);
    @memcpy(p.client[0..p.client_len], client[0..p.client_len]);
    p.uid = uid;
    p.created_s = now;
}

/// The flow `state` names, once: a second callback with the same state finds nothing.
fn takePending(io: std.Io, state: []const u8) ?Pending {
    pending_mtx.lockUncancelable(io);
    defer pending_mtx.unlock(io);
    const now = nowS(io);
    for (&pending) |*p| {
        if (p.state_len == 0) continue;
        if (now - p.created_s > PENDING_TTL_S) {
            p.* = .{};
            continue;
        }
        if (std.mem.eql(u8, p.state[0..p.state_len], state)) {
            const got = p.*;
            p.* = .{};
            return got;
        }
    }
    return null;
}

// ------------------------------------------------------------------------------ what the service says

/// A client id as the service issues it: "gpc_" and a UUID.
fn validClient(id: []const u8) bool {
    if (id.len != 40 or !std.mem.startsWith(u8, id, "gpc_")) return false;
    for (id[4..]) |c| if (!(c == '-' or std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

/// A token as the service issues it: the prefix and 64 lowercase hex digits.
fn validToken(comptime prefix: []const u8, t: []const u8) bool {
    if (t.len != prefix.len + 64 or !std.mem.startsWith(u8, t, prefix)) return false;
    for (t[prefix.len..]) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

fn call(app: *App, url: []const u8, body: []const u8, content_type: []const u8) ?[]u8 {
    return cf_oauth.curl(.{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .body_prefix = ".cfoauth-body-", .max_time_s = 30, .stdout_limit = 1 << 20 }, "POST", url, body, "", content_type);
}

/// Register this install as a client whose one redirect is this server's callback. The id is `a`'s.
fn register(app: *App, a: std.mem.Allocator) ?[]const u8 {
    const body = std.fmt.allocPrint(a, "{{\"client_name\":\"" ++ CLIENT_NAME ++ "\",\"redirect_uris\":[\"{s}\"],\"token_endpoint_auth_method\":\"none\",\"grant_types\":[\"authorization_code\",\"refresh_token\"],\"response_types\":[\"code\"],\"scope\":\"" ++ SCOPE ++ "\"}}", .{app.garrett_oauth_redirect}) catch return null;
    const url = std.fmt.allocPrint(a, "{s}/register", .{app.garrett_oauth_issuer}) catch return null;
    const raw = call(app, url, body, "application/json") orelse return null;
    defer app.gpa.free(raw);
    const Reply = struct { client_id: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Reply, app.gpa, raw, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (!validClient(parsed.value.client_id)) return null;
    return a.dupe(u8, parsed.value.client_id) catch null;
}

const Tokens = struct { access: []const u8, refresh: []const u8, expires_at: i64 };

/// The token endpoint: a code and its verifier, or a refresh token, for a new pair. Both are `a`'s.
fn exchange(app: *App, a: std.mem.Allocator, client: []const u8, code: []const u8, verifier: []const u8, refresh: []const u8) ?Tokens {
    const gpa = app.gpa;
    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, body.items);
        body.deinit(gpa);
    }
    body.appendSlice(gpa, if (refresh.len > 0) "grant_type=refresh_token" else "grant_type=authorization_code") catch return null;
    body.appendSlice(gpa, "&client_id=") catch return null;
    cf_oauth.pctEncode(gpa, &body, client) catch return null;
    body.appendSlice(gpa, "&resource=") catch return null;
    cf_oauth.pctEncode(gpa, &body, RESOURCE) catch return null;
    if (refresh.len > 0) {
        body.appendSlice(gpa, "&refresh_token=") catch return null;
        cf_oauth.pctEncode(gpa, &body, refresh) catch return null;
    } else {
        body.appendSlice(gpa, "&code=") catch return null;
        cf_oauth.pctEncode(gpa, &body, code) catch return null;
        body.appendSlice(gpa, "&code_verifier=") catch return null;
        cf_oauth.pctEncode(gpa, &body, verifier) catch return null;
        body.appendSlice(gpa, "&redirect_uri=") catch return null;
        cf_oauth.pctEncode(gpa, &body, app.garrett_oauth_redirect) catch return null;
    }
    const url = std.fmt.allocPrint(a, "{s}/token", .{app.garrett_oauth_issuer}) catch return null;
    const raw = call(app, url, body.items, "application/x-www-form-urlencoded") orelse return null;
    defer {
        std.crypto.secureZero(u8, raw);
        gpa.free(raw);
    }
    const Reply = struct { access_token: []const u8 = "", refresh_token: []const u8 = "", expires_in: i64 = 0 };
    const parsed = std.json.parseFromSlice(Reply, gpa, raw, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const v = parsed.value;
    if (!validToken("gto_", v.access_token) or !validToken("gtr_", v.refresh_token)) return null;
    return .{
        .access = a.dupe(u8, v.access_token) catch return null,
        .refresh = a.dupe(u8, v.refresh_token) catch return null,
        .expires_at = nowS(app.io) + (if (v.expires_in > 0) v.expires_in else 3600),
    };
}

/// The URL the browser opens: the service's authorize page, for this client, flow and challenge.
fn authorizeUrl(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), issuer: []const u8, client: []const u8, redirect: []const u8, state: []const u8, challenge: []const u8) !void {
    try out.appendSlice(gpa, issuer);
    try out.appendSlice(gpa, "/authorize?response_type=code&client_id=");
    try cf_oauth.pctEncode(gpa, out, client);
    try out.appendSlice(gpa, "&redirect_uri=");
    try cf_oauth.pctEncode(gpa, out, redirect);
    try out.appendSlice(gpa, "&resource=");
    try cf_oauth.pctEncode(gpa, out, RESOURCE);
    try out.appendSlice(gpa, "&scope=");
    try cf_oauth.pctEncode(gpa, out, SCOPE);
    try out.appendSlice(gpa, "&state=");
    try cf_oauth.pctEncode(gpa, out, state);
    try out.appendSlice(gpa, "&code_challenge=");
    try cf_oauth.pctEncode(gpa, out, challenge);
    try out.appendSlice(gpa, "&code_challenge_method=S256");
}

// ------------------------------------------------------------------------------ the routes

/// POST /api/v1/oauth/garrett/start: register, remember the flow, answer the URL to open.
pub fn start(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const client = register(app, a) orelse {
        res.status = 502;
        try res.json(.{ .ok = false, .err = "Agent Garrett did not answer the sign-in request. Check your connection and try again." }, .{});
        return;
    };
    var vbuf: [64]u8 = undefined;
    const verifier = vbuf[0..cf_oauth.randToken(app.io, 32, &vbuf)];
    var chal: [43]u8 = undefined;
    cf_oauth.pkceChallenge(verifier, &chal);
    var sbuf: [48]u8 = undefined;
    const state = sbuf[0..cf_oauth.randToken(app.io, 24, &sbuf)];
    storePending(app.io, state, verifier, client, u.id);

    var url: std.ArrayListUnmanaged(u8) = .empty;
    defer url.deinit(app.gpa);
    try authorizeUrl(app.gpa, &url, app.garrett_oauth_issuer, client, app.garrett_oauth_redirect, state, &chal);
    res.content_type = .JSON;
    res.body = try std.fmt.allocPrint(res.arena, "{{\"ok\":true,\"authorize_url\":\"{s}\"}}", .{url.items});
}

/// GET /api/v1/oauth/garrett/callback?code&state: the browser, back from the service. Public: the state is
/// what ties it to a flow this server started and to the user who started it.
pub fn callback(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const q = try req.query();
    const state = q.get("state") orelse "";
    if (q.get("error")) |e| {
        if (state.len > 0) _ = takePending(app.io, state);
        return page(res, false, if (std.mem.eql(u8, e, "access_denied")) "The sign-in was cancelled." else "Agent Garrett refused the sign-in.");
    }
    const code = q.get("code") orelse "";
    if (code.len == 0 or state.len == 0) return page(res, false, "The sign-in reply was incomplete.");
    const flow = takePending(app.io, state) orelse return page(res, false, "This sign-in expired or was already used. Start again from the app.");

    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const tok = exchange(app, a, flow.client[0..flow.client_len], code, flow.verifier[0..flow.verifier_len], "") orelse
        return page(res, false, "Agent Garrett did not complete the sign-in. Start again from the app.");
    app.vault.putOAuth(flow.uid, PROVIDER, tok.access, tok.refresh, tok.expires_at, flow.client[0..flow.client_len], RESOURCE) catch
        return page(res, false, "The sign-in could not be saved on this computer.");
    garrett_account.forget(app.io);
    garrett_chats.kick(app, flow.uid, true);
    return page(res, true, "You can close this tab and return to the app.");
}

fn page(res: *httpz.Response, ok: bool, detail: []const u8) !void {
    res.content_type = .HTML;
    res.status = if (ok) 200 else 400;
    const title = if (ok) "Signed in to Agent Garrett" else "Sign-in did not finish";
    res.body = try std.fmt.allocPrint(res.arena,
        \\<!doctype html><meta charset="utf-8"><title>{s}</title>
        \\<link rel="icon" type="image/png" href="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAACXElEQVR42u1Wy3LbMAzEAqQoW3GcNO2p/f9P66mnthNbFoHtIXb8GFuSMz11iiMfALHALijy3yYM849qNpJQhQECRnhfJ2/ZLNdtah5agcIEFAlRoHRt7trhtf8LabafHszsNGuFisjq5an7vBYRwU0kdBrEpOLi7u8rFFFTsxR9zaUc1j4awErm4BdvrLUyIiJYfdS/pBHcYQBhZvV1J7z0QaFXpwcUDN4XQB8bg7IPCQ59LyJqdpoCKWT4MCClEe+321RxcHN+GgCgqmoGUyFzW8L4+uPnnW3Kt1JCUwLAE3xIRoS7x1BJEeGi65ZfVkO/i8HvblBrs9r1R2Cd0O638qKUryss0h1Mbp4XcPFtJSnBIBlxvETBtwKBfN9RhR4CQMEas8n13OWc36FXVTO7yAaALtKECtza8Or7Up/gDkhqG5i+5WElAfigFuWuif6yaAwymNoMU4Rok+rr7iPik7qmWbYQAPvWxHm10qJpX7pZbXIJWUnleWm0uukpx/7cRzlYVKczr1t60Dl7OBjK4yLn5soWoKo5N81e3URE8qpN6zI+Vs4ysEWOrdc6XCcfKSJNaZaPKxFGeHjEps6GSKHJYnRIkRyGgcFu9ZC70v/a3FEDZFXRqBN0VzMh+80mp1yeut3vzdwAmlVcjnS9WiTAVGutJHfbPuUUwnH26mn69AmiA6i1HvQCsfPUzGcyMans7wcAUDhse+EEk9NxADjHRt9+7xgg5fwmUBd6fqMGACCczRgexNXM0NrIB8nOMOB9ihIRdGrJvh3m1OD+byEgIqjUbPLP2h85DTBWuWZd8gAAAABJRU5ErkJggg==">
        \\<div style="font:16px/1.6 'JetBrains Mono','Cascadia Code','Courier New',monospace;max-width:34rem;margin:16vh auto;padding:0 1rem;color:#111">
        \\<h2>{s}</h2><p>{s}</p></div>
    , .{ title, title, cf_oauth.htmlEsc(res.arena, detail) });
}

// ------------------------------------------------------------------------------ the token, for the belt

var refreshing: std.atomic.Value(bool) = .init(false);

/// Whether this user holds a sign-in (a sealed bundle with a refresh token), without touching the network.
pub fn signedIn(app: *App, uid: u64) bool {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const b = app.vault.resolveOAuth(uid, PROVIDER, arena.allocator()) orelse return false;
    return b.refresh_token.len > 0;
}

/// The MCP endpoint and a live access token for it, both `a`'s; null when the user is not signed in, or
/// the sign-in has run out and could not be renewed.
pub fn credsFor(app: *App, uid: u64, a: std.mem.Allocator) ?cf_garrett.Creds {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const sa = arena.allocator();
    var b = app.vault.resolveOAuth(uid, PROVIDER, sa) orelse return null;
    if (b.refresh_token.len == 0) return null;
    if (nowS(app.io) + REFRESH_SKEW_S >= b.expires_at) {
        if (refreshing.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
            // Another thread is renewing: the refresh token it holds is spent the moment it is used, so wait
            // for what that thread stores instead of sending the same one twice.
            var waited: u32 = 0;
            while (refreshing.load(.acquire) and waited < REFRESH_WAIT_MS) : (waited += 100) bu.sleepMs(100);
            b = app.vault.resolveOAuth(uid, PROVIDER, sa) orelse return null;
        } else {
            defer refreshing.store(false, .release);
            b = app.vault.resolveOAuth(uid, PROVIDER, sa) orelse return null;
            if (nowS(app.io) + REFRESH_SKEW_S >= b.expires_at) {
                if (exchange(app, sa, b.account_id, "", "", b.refresh_token)) |fresh| {
                    app.vault.putOAuth(uid, PROVIDER, fresh.access, fresh.refresh, fresh.expires_at, b.account_id, RESOURCE) catch {};
                    b.key = fresh.access;
                    b.expires_at = fresh.expires_at;
                }
            }
        }
        if (nowS(app.io) >= b.expires_at) return null;
    }
    const token = a.dupe(u8, b.key) catch return null;
    const url = a.dupe(u8, app.garrett_mcp_url) catch {
        a.free(token);
        return null;
    };
    return .{ .mcp_url = url, .token = token };
}

/// Sign out: revoke the grant on the service (best effort) and drop the sealed bundle.
pub fn forget(app: *App, uid: u64) void {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (app.vault.resolveOAuth(uid, PROVIDER, a)) |b| {
        if (b.refresh_token.len > 0 and validClient(b.account_id)) revoke: {
            var body: std.ArrayListUnmanaged(u8) = .empty;
            defer {
                std.crypto.secureZero(u8, body.items);
                body.deinit(app.gpa);
            }
            body.appendSlice(app.gpa, "client_id=") catch break :revoke;
            cf_oauth.pctEncode(app.gpa, &body, b.account_id) catch break :revoke;
            body.appendSlice(app.gpa, "&token=") catch break :revoke;
            cf_oauth.pctEncode(app.gpa, &body, b.refresh_token) catch break :revoke;
            const url = std.fmt.allocPrint(a, "{s}/revoke", .{app.garrett_oauth_issuer}) catch break :revoke;
            if (call(app, url, body.items, "application/x-www-form-urlencoded")) |raw| app.gpa.free(raw);
        }
    }
    app.vault.del(uid, PROVIDER);
    garrett_account.forget(app.io);
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

test "ids and tokens are admitted only in the shape the service issues" {
    try tt.expect(validClient("gpc_01234567-89ab-cdef-0123-456789abcdef"));
    for ([_][]const u8{ "", "gpc_", "gpc_01234567-89ab-cdef-0123-456789abcdeg", "xpc_01234567-89ab-cdef-0123-456789abcdef", "gpc_01234567-89AB-cdef-0123-456789abcdef", "gpc_01234567-89ab-cdef-0123-456789abcdef\"" }) |bad| try tt.expect(!validClient(bad));
    try tt.expect(validToken("gto_", "gto_" ++ "a1" ** 32));
    try tt.expect(validToken("gtr_", "gtr_" ++ "0f" ** 32));
    for ([_][]const u8{ "gto_" ++ "a1" ** 31, "gtr_" ++ "a1" ** 32, "gto_" ++ "A1" ** 32, "gto_" ++ "a1" ** 31 ++ "\r\n" }) |bad| try tt.expect(!validToken("gto_", bad));
}

test "the authorize URL names this client, its callback, the MCP resource and the S256 challenge" {
    var url: std.ArrayListUnmanaged(u8) = .empty;
    defer url.deinit(tt.allocator);
    try authorizeUrl(tt.allocator, &url, ISSUER, "gpc_01234567-89ab-cdef-0123-456789abcdef", "http://127.0.0.1:8787/api/v1/oauth/garrett/callback", "st-1", "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM");
    try tt.expectEqualStrings(ISSUER ++ "/authorize?response_type=code&client_id=gpc_01234567-89ab-cdef-0123-456789abcdef" ++
        "&redirect_uri=http%3A%2F%2F127.0.0.1%3A8787%2Fapi%2Fv1%2Foauth%2Fgarrett%2Fcallback" ++
        "&resource=https%3A%2F%2Fapi.garrettstimpson.ca%2Fdesktop%2Fmcp&scope=mcp%3Ause&state=st-1" ++
        "&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256", url.items);
}

test "a pending flow is found once by its state, and never by another" {
    var threaded = std.Io.Threaded.init(tt.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    storePending(io, "state-a", "verifier-a", "gpc_01234567-89ab-cdef-0123-456789abcdef", 7);
    try tt.expect(takePending(io, "state-b") == null);
    const got = takePending(io, "state-a").?;
    try tt.expectEqual(@as(u64, 7), got.uid);
    try tt.expectEqualStrings("verifier-a", got.verifier[0..got.verifier_len]);
    try tt.expectEqualStrings("gpc_01234567-89ab-cdef-0123-456789abcdef", got.client[0..got.client_len]);
    try tt.expect(takePending(io, "state-a") == null);
}
