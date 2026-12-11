//! The Agent Garrett model, as this server's turns reach it.
//!
//! Chat turns, scheduled tasks and swarm workers all speak chat-completions to a base URL with a bearer.
//! The hosted model takes the account's sign-in token, which lasts an hour and is replaced on renewal, so
//! a token handed to a long run would stop working partway through. Instead every turn is pointed at
//! this server's own relay (`PATH`) with a per-boot bearer, and the relay attaches the live sign-in token
//! to each request as it passes it on. The tools a turn calls still run on this computer; only the model
//! request leaves it, and it goes to the Agent Garrett service, where it is metered against the account.
//!
//! The relay passes the request body through unchanged and returns the service's answer whole (a streamed
//! answer arrives in one piece).

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const cf_oauth = @import("cf_oauth.zig");
const garrett_oauth = @import("garrett_oauth.zig");
const llm = @import("../worker/llm.zig");
const threads = @import("../threads.zig");
const builtin = @import("builtin");
const App = http.App;

/// The model every turn runs on.
pub const MODEL = "cyber-general-1";
/// The relay's route prefix on this server; a base URL carrying it is the relay.
pub const PATH = "/api/v1/garrett/model";
const KEY_PREFIX = "gm";
const STATUS_MARK = "#garrett-http#";
/// The service gives a model request up to two minutes, and may wait for capacity before that.
const MAX_TIME_S: u32 = 300;
const ANSWER_MAX: usize = 8 << 20;

var secret_mtx: std.Io.Mutex = .init;
var secret: [32]u8 = undefined;
var secret_set = false;

fn bootSecret(io: std.Io) []const u8 {
    secret_mtx.lockUncancelable(io);
    defer secret_mtx.unlock(io);
    if (!secret_set) {
        var raw: [16]u8 = undefined;
        io.random(&raw);
        secret = std.fmt.bytesToHex(raw, .lower);
        secret_set = true;
    }
    return &secret;
}

pub const Resolved = struct { base: []const u8, key: []const u8, model: []const u8 };

/// Where a turn of `uid` sends its model requests, `arena`'s. Null on a server that is not the Agent
/// Garrett app (a test's App), which keeps the provider the caller named.
pub fn resolve(app: *App, uid: u64, arena: std.mem.Allocator) ?Resolved {
    if (!app.membership_gate or app.serve_port == 0) return null;
    const base = std.fmt.allocPrint(arena, "http://127.0.0.1:{d}" ++ PATH ++ "/v1", .{app.serve_port}) catch return null;
    const key = std.fmt.allocPrint(arena, KEY_PREFIX ++ "{d}-{s}", .{ uid, bootSecret(app.io) }) catch return null;
    return .{ .base = base, .key = key, .model = MODEL };
}

/// Whether `base_url` is this relay. It is a loopback address but not a model running on this computer.
pub fn isRelay(base_url: []const u8) bool {
    return std.mem.indexOf(u8, base_url, PATH) != null;
}

/// The user a relay bearer names, when it carries this boot's secret.
fn callerOf(io: std.Io, bearer: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, bearer, KEY_PREFIX)) return null;
    const rest = bearer[KEY_PREFIX.len..];
    const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
    const uid = std.fmt.parseInt(u64, rest[0..dash], 10) catch return null;
    const got = rest[dash + 1 ..];
    const want = bootSecret(io);
    if (got.len != want.len) return null;
    var diff: u8 = 0;
    for (got, want) |g, w| diff |= g ^ w;
    return if (diff == 0) uid else null;
}

/// The service's chat-completions URL, from the MCP endpoint beside it (`…/desktop/mcp` → `…/desktop/v1/…`).
fn upstream(a: std.mem.Allocator, mcp_url: []const u8) ?[]u8 {
    if (!std.mem.endsWith(u8, mcp_url, "/mcp")) return null;
    return std.fmt.allocPrint(a, "{s}/v1/chat/completions", .{mcp_url[0 .. mcp_url.len - "/mcp".len]}) catch null;
}

const Answer = struct { status: u16, body: []const u8 };

/// Split curl's output into the service's body and the status `-w` appended after it.
fn splitAnswer(raw: []const u8) ?Answer {
    const at = std.mem.lastIndexOf(u8, raw, STATUS_MARK) orelse return null;
    const status = std.fmt.parseInt(u16, raw[at + STATUS_MARK.len ..], 10) catch return null;
    if (status < 100 or status > 599) return null;
    return .{ .status = status, .body = raw[0..at] };
}

fn refuse(res: *httpz.Response, status: u16, comptime message: []const u8) void {
    res.status = status;
    res.body = "{\"error\":{\"message\":\"" ++ message ++ "\",\"type\":\"garrett_model_error\"}}";
}

const SIGNED_OUT = "{\"error\":{\"message\":\"Sign in to Agent Garrett in Settings to use the model.\",\"type\":\"" ++ llm.ACCOUNT_STOP ++ "\",\"code\":\"401\"}}";

test "a signed-out refusal carries the mark that stops the turn" {
    try std.testing.expectEqualStrings("Sign in to Agent Garrett in Settings to use the model.", llm.accountStopMessage(SIGNED_OUT).?);
}

/// POST /api/v1/garrett/model/v1/chat/completions
pub fn relay(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    res.content_type = .JSON;
    const auth = req.header("authorization") orelse "";
    const bearer = if (std.mem.startsWith(u8, auth, "Bearer ")) auth["Bearer ".len..] else "";
    const uid = callerOf(app.io, bearer) orelse return refuse(res, 401, "This address takes only this app's own model requests.");
    const body = req.body() orelse return refuse(res, 400, "Expected a request body.");

    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Signed out ends only when the user signs in: marked like an account refusal, so the turn stops at once
    // with this sentence in place of the retry ladder.
    const creds = garrett_oauth.credsFor(app, uid, a) orelse {
        res.status = 401;
        res.body = SIGNED_OUT;
        return;
    };
    const url = upstream(a, creds.mcp_url) orelse return refuse(res, 502, "Agent Garrett could not be reached.");
    if (std.mem.indexOf(u8, body, "\"stream\":true") != null) return relayStream(app, res, url, creds.token, body);
    const raw = cf_oauth.curl(.{
        .gpa = app.gpa,
        .io = app.io,
        .scratch = app.data,
        .body_prefix = ".garrettmodel-body-",
        .max_time_s = MAX_TIME_S,
        .stdout_limit = ANSWER_MAX,
        .extra = &.{ "-w", STATUS_MARK ++ "%{http_code}" },
    }, "POST", url, body, creds.token, "application/json") orelse return refuse(res, 502, "Agent Garrett could not be reached.");
    defer app.gpa.free(raw);
    const answer = splitAnswer(raw) orelse return refuse(res, 502, "Agent Garrett could not be reached.");
    if (answer.status == 0 or answer.body.len == 0) return refuse(res, 502, "Agent Garrett could not be reached.");
    res.status = answer.status;
    // 402 (no active plan) and an allowance 429 (allowance and credits spent) end only when the account changes:
    // mark them so the caller stops at once and shows the service's sentence. Any other failure is retried,
    // and that includes a 429 that says the model is busy or the minute's request limit was reached.
    if (accountRefusal(answer.status, answer.body)) {
        res.body = try std.fmt.allocPrint(res.arena, "{{\"error\":{{\"message\":\"{s}\",\"type\":\"" ++ llm.ACCOUNT_STOP ++ "\",\"code\":\"{d}\"}}}}", .{ serviceMessage(answer.body), answer.status });
        return;
    }
    if (std.mem.startsWith(u8, answer.body, "data:")) res.content_type = .EVENTS;
    res.body = try res.arena.dupe(u8, answer.body);
}

// ---- a streamed answer, passed on as it arrives ----
// curl writes the service's event stream to a file of this call's own; a second thread follows that file and
// writes each new piece to the caller. Only an answer that begins as an event stream is passed on: a refusal
// reaches the caller as an empty stream, which the model client answers by asking again without streaming, and
// that request returns the refusal with its real status.

const Streamed = struct {
    app: *App,
    url: []u8,
    token: []u8,
    body: []u8,
    sink: []u8,
    done: std.atomic.Value(bool) = .init(false),

    fn destroy(c: *Streamed) void {
        const gpa = c.app.gpa;
        std.Io.Dir.cwd().deleteFile(c.app.io, c.sink) catch {};
        gpa.free(c.url);
        std.crypto.secureZero(u8, c.token);
        gpa.free(c.token);
        gpa.free(c.body);
        gpa.free(c.sink);
        gpa.destroy(c);
    }
};

fn relayStream(app: *App, res: *httpz.Response, url: []const u8, token: []const u8, body: []const u8) !void {
    const gpa = app.gpa;
    var raw: [8]u8 = undefined;
    app.io.random(&raw);
    const c = try gpa.create(Streamed);
    errdefer gpa.destroy(c);
    const sink = try std.fmt.allocPrint(gpa, "{s}/.garrettmodel-sse-{s}", .{ app.data, std.fmt.bytesToHex(raw, .lower) });
    errdefer gpa.free(sink);
    const url_c = try gpa.dupe(u8, url);
    errdefer gpa.free(url_c);
    const token_c = try gpa.dupe(u8, token);
    errdefer gpa.free(token_c);
    const body_c = try gpa.dupe(u8, body);
    errdefer gpa.free(body_c);
    c.* = .{ .app = app, .url = url_c, .token = token_c, .body = body_c, .sink = sink };
    const fetcher = threads.spawn("garrett-model", fetchStream, .{c}) catch return refuse(res, 502, "Agent Garrett could not be reached.");
    fetcher.detach();
    res.startEventStream(c, followStream) catch |e| {
        // the fetch thread still owns a reference: let it finish, then free on a thread of its own
        if (threads.spawn("garrett-model-end", waitAndDestroy, .{c})) |t| t.detach() else |_| {}
        return e;
    };
}

fn fetchStream(c: *Streamed) void {
    defer c.done.store(true, .release);
    const out = cf_oauth.curl(.{
        .gpa = c.app.gpa,
        .io = c.app.io,
        .scratch = c.app.data,
        .body_prefix = ".garrettmodel-body-",
        .max_time_s = MAX_TIME_S,
        .stdout_limit = 4096,
        .extra = &.{ "-N", "-o", c.sink, "-w", STATUS_MARK ++ "%{http_code}" },
    }, "POST", c.url, c.body, c.token, "application/json") orelse return;
    c.app.gpa.free(out);
}

const sleepMs = if (builtin.os.tag == .windows)
    struct {
        extern "kernel32" fn Sleep(ms: u32) callconv(.c) void;
    }.Sleep
else {};

/// These loops run on raw threads, where io.sleep throws on Windows: sleep through the OS there.
fn nap(io_: std.Io, ms: u32) void {
    if (builtin.os.tag == .windows) sleepMs(ms) else io_.sleep(.{ .nanoseconds = @as(u64, ms) * std.time.ns_per_ms }, .awake) catch {};
}

fn waitAndDestroy(c: *Streamed) void {
    while (!c.done.load(.acquire)) nap(c.app.io, 50);
    c.destroy();
}

fn followStream(c: *Streamed, stream: std.Io.net.Stream) void {
    const io_ = c.app.io;
    defer {
        stream.close(io_);
        while (!c.done.load(.acquire)) nap(io_, 50);
        c.destroy();
    }
    var wbuf: [8192]u8 = undefined;
    var writer = stream.writer(io_, &wbuf);
    const w = &writer.interface;
    var sent: usize = 0;
    var is_events = false;
    while (true) {
        const finished = c.done.load(.acquire); // read BEFORE the file: the last bytes are then never missed
        const size: usize = if (std.Io.Dir.cwd().statFile(io_, c.sink, .{})) |st| @intCast(st.size) else |_| 0;
        if (size > sent) {
            const data = std.Io.Dir.cwd().readFileAlloc(io_, c.sink, c.app.gpa, .limited(ANSWER_MAX)) catch "";
            defer if (data.len > 0) c.app.gpa.free(data);
            if (!is_events and data.len >= 5) is_events = std.mem.startsWith(u8, data, "data:");
            if (is_events and data.len > sent) {
                w.writeAll(data[sent..]) catch return;
                w.flush() catch return;
                sent = data.len;
            } else if (!is_events and data.len >= 5) return; // not an event stream: an empty answer, see above
        }
        if (finished) return;
        nap(io_, 25);
    }
}

/// Whether the service's answer is one only the account can end. A 429 is one when it names an allowance (the
/// service's own rule for its `model_allowance` code); a busy model or a per-minute limit clears by waiting.
fn accountRefusal(status: u16, body: []const u8) bool {
    if (status == 402) return true;
    if (status != 429) return false;
    return std.ascii.indexOfIgnoreCase(body, "allowance") != null;
}

test "an allowance refusal stops the turn; a busy model or a minute limit is left to the retry ladder" {
    try std.testing.expect(accountRefusal(402, "{\"error\":\"The desktop app requires a paid subscription.\"}"));
    try std.testing.expect(accountRefusal(429, "{\"error\":{\"message\":\"The hosted model request allowance is reached for today.\",\"type\":\"garrett_model_error\",\"code\":\"model_allowance\"}}"));
    try std.testing.expect(accountRefusal(429, "{\"error\":\"Your monthly MCP request allowance is used.\"}"));
    try std.testing.expect(!accountRefusal(429, "{\"error\":{\"message\":\"The chat model stayed at capacity for this whole reply window.\",\"type\":\"garrett_model_error\",\"code\":\"model_busy\"}}"));
    try std.testing.expect(!accountRefusal(429, "{\"error\":\"MCP request limit reached. Retry after the current minute resets.\"}"));
    try std.testing.expect(!accountRefusal(500, "{\"error\":\"allowance\"}"));
}

/// The `message` of the service's error body, when it is a plain string that needs no unescaping.
fn serviceMessage(body: []const u8) []const u8 {
    // Two shapes: the relay's {"error":{"message":"..."}} and the service's plain {"error":"..."}.
    const nested = "\"message\":\"";
    const key: []const u8 = if (std.mem.indexOf(u8, body, nested) != null) nested else "\"error\":\"";
    const at = std.mem.indexOf(u8, body, key) orelse return "";
    const val = body[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, val, '"') orelse return "";
    if (std.mem.indexOfScalar(u8, val[0..end], '\\') != null) return "";
    return val[0..@min(end, 300)];
}

test "the service's refusal sentence is read from its error body" {
    try std.testing.expectEqualStrings("Choose a plan.", serviceMessage("{\"error\":{\"message\":\"Choose a plan.\",\"type\":\"garrett_model_error\"}}"));
    try std.testing.expectEqualStrings("Choose a plan.", serviceMessage("{\"error\":\"Choose a plan.\"}"));
    try std.testing.expectEqualStrings("", serviceMessage("<html>"));
}

test "a relay bearer names its user only with this boot's secret" {
    const io = std.testing.io;
    var buf: [80]u8 = undefined;
    const good = try std.fmt.bufPrint(&buf, "gm7-{s}", .{bootSecret(io)});
    try std.testing.expectEqual(@as(?u64, 7), callerOf(io, good));
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, "gm7-00000000000000000000000000000000"));
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, "gm7-"));
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, "gmx-abc"));
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, "nlk_something"));
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, ""));
}

test "the model address sits beside the MCP endpoint, and the status is split from the answer" {
    const a = std.testing.allocator;
    const url = upstream(a, "https://api.garrettstimpson.ca/desktop/mcp").?;
    defer a.free(url);
    try std.testing.expectEqualStrings("https://api.garrettstimpson.ca/desktop/v1/chat/completions", url);
    try std.testing.expect(upstream(a, "https://api.garrettstimpson.ca/elsewhere") == null);

    const ok = splitAnswer("{\"id\":\"x\"}" ++ STATUS_MARK ++ "200").?;
    try std.testing.expectEqual(@as(u16, 200), ok.status);
    try std.testing.expectEqualStrings("{\"id\":\"x\"}", ok.body);
    const out = splitAnswer("{\"error\":{}}" ++ STATUS_MARK ++ "429").?;
    try std.testing.expectEqual(@as(u16, 429), out.status);
    try std.testing.expect(splitAnswer("no status here") == null);
    try std.testing.expect(splitAnswer("x" ++ STATUS_MARK ++ "abc") == null);

    try std.testing.expect(isRelay("http://127.0.0.1:8787/api/v1/garrett/model/v1"));
    try std.testing.expect(!isRelay("http://127.0.0.1:11434/v1"));
}
