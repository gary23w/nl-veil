//! garrett_chats.zig — the Agent Garrett web app's saved chats, mirrored into this app's conversation list.
//!
//! A signed-in user's web chats live in their workspace on the service. With the sign-in's token this reads
//! them (the service's `garrett_chat_list` and `garrett_chat_get` tools) and writes each one as an ordinary
//! conversation under the user's data, `_chat/convs/web-{chat id}/messages.jsonl`: the same folder and line
//! format a chat started here has, so the conversation list and the desk show it with no code of their own.
//!
//! ONE WAY, AND APPEND ONLY. The service has no way to accept a conversation written elsewhere, so nothing
//! here goes up. Coming down, a message is appended once (`.web_sync` beside the log remembers which), and
//! the log is never rewritten: whatever was added to the conversation on this computer stays.
//!
//! A pass runs right after a sign-in and then at most every EVERY_S, off the status poll (kick).

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const vthread = @import("../threads.zig"); // every thread: small Windows stack commit + a name
const garrett = @import("../worker/garrett.zig"); // rpc: the one MCP call
const garrett_oauth = @import("garrett_oauth.zig");
const chat_engine = @import("../worker/chat/engine.zig"); // endTurn: a cloud turn holds the conversation's turn slot
const App = http.App;

const EVERY_S: i64 = 300;
/// The newest chats one pass reads (the service lists newest first).
const MAX_CHATS = 25;
const SEEN_FILE = ".web_sync";

var running: std.atomic.Value(bool) = .init(false);
var last_s: std.atomic.Value(i64) = .init(0);

const Job = struct { app: *App, uid: u64 };

fn nowS(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

/// Start a pass in the background unless one is running or (without `now`) one ran inside EVERY_S.
pub fn kick(app: *App, uid: u64, now: bool) void {
    const t = nowS(app.io);
    if (!now and t - last_s.load(.monotonic) < EVERY_S) return;
    if (running.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
    last_s.store(t, .monotonic);
    const job = app.gpa.create(Job) catch {
        running.store(false, .release);
        return;
    };
    job.* = .{ .app = app, .uid = uid };
    if (vthread.spawn("garrett-chats", thread, .{job})) |th| th.detach() else |_| {
        app.gpa.destroy(job);
        running.store(false, .release);
    }
}

fn thread(job: *Job) void {
    defer running.store(false, .release);
    const app = job.app;
    const uid = job.uid;
    app.gpa.destroy(job);
    pass(app, uid);
}

fn pass(app: *App, uid: u64) void {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const creds = garrett_oauth.credsFor(app, uid, a) orelse return;
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    const listed = toolCall(c, a, "garrett_chat_list", "{}") orelse return;
    const chats = arrayOf(listed, "chats") orelse return;
    for (chats, 0..) |chat, i| {
        if (i >= MAX_CHATS) break;
        const id = strOf(chat, "id");
        if (!validChatId(id)) continue;
        const args = std.fmt.allocPrint(a, "{{\"chat_id\":\"{s}\"}}", .{id}) catch return;
        const history = toolCall(c, a, "garrett_chat_get", args) orelse continue;
        const messages = arrayOf(history, "messages") orelse continue;
        mirror(app, uid, a, id, messages);
    }
}

/// One of the service's tools, answered: its structured result, or null (unreachable, refused, an error).
fn toolCall(c: garrett.Ctx, a: std.mem.Allocator, tool: []const u8, args_json: []const u8) ?std.json.Value {
    const params = std.fmt.allocPrint(a, "{{\"name\":\"{s}\",\"arguments\":{s}}}", .{ tool, args_json }) catch return null;
    const raw = garrett.rpc(c, "tools/call", params) orelse return null;
    defer c.gpa.free(raw);
    return structured(a, raw);
}

/// The `structuredContent` of an MCP tools/call answer, copied into `a`; null for an error answer.
fn structured(a: std.mem.Allocator, raw: []const u8) ?std.json.Value {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always }) catch return null;
    if (root != .object) return null;
    const result = root.object.get("result") orelse return null;
    if (result != .object) return null;
    if (result.object.get("isError")) |e| if (e == .bool and e.bool) return null;
    const value = result.object.get("structuredContent") orelse return null;
    return if (value == .object) value else null;
}

fn arrayOf(v: std.json.Value, key: []const u8) ?[]const std.json.Value {
    if (v != .object) return null;
    const got = v.object.get(key) orelse return null;
    return if (got == .array) got.array.items else null;
}

fn strOf(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const got = v.object.get(key) orelse return "";
    return if (got == .string) got.string else "";
}

fn intOf(v: std.json.Value, key: []const u8) i64 {
    if (v != .object) return 0;
    const got = v.object.get(key) orelse return 0;
    return switch (got) {
        .integer => |n| n,
        .float => |f| if (f > 0 and f < 9.0e15) @intFromFloat(f) else 0,
        else => 0,
    };
}

/// A chat id as the service issues it (a UUID): it becomes a folder name, so nothing else is admitted.
fn validChatId(id: []const u8) bool {
    if (id.len != 36) return false;
    for (id) |ch| if (!(ch == '-' or std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f'))) return false;
    return true;
}

/// A message's key in SEEN_FILE: the turn id and the role (a turn's prompt and its reply share the id).
/// Only a key made of plain id characters is kept, since the file is one key per line.
fn keyOf(buf: *[96]u8, m: std.json.Value) ?[]const u8 {
    const id = strOf(m, "id");
    const role = strOf(m, "role");
    if (id.len == 0 or id.len > 80) return null;
    for (id) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return null;
    return std.fmt.bufPrint(buf, "{s}:{s}", .{ id, if (std.mem.eql(u8, role, "user")) "u" else "a" }) catch null;
}

fn seenHas(seen: []const u8, key: []const u8) bool {
    var it = std.mem.splitScalar(u8, seen, '\n');
    while (it.next()) |line| if (std.mem.eql(u8, line, key)) return true;
    return false;
}

/// The conversation lines and SEEN_FILE keys for the messages of `messages` not yet in `seen`. A reply that
/// is still being written (no text, or a state that is not final) is left for a later pass.
fn render(gpa: std.mem.Allocator, messages: []const std.json.Value, seen: []const u8, lines: *std.ArrayListUnmanaged(u8), keys: *std.ArrayListUnmanaged(u8), now: i64) !void {
    for (messages) |m| {
        const role = strOf(m, "role");
        const is_user = std.mem.eql(u8, role, "user");
        if (!is_user and !std.mem.eql(u8, role, "assistant")) continue;
        const text = std.mem.trim(u8, strOf(m, "text"), " \r\n\t");
        if (text.len == 0) continue;
        if (!is_user) {
            const state = strOf(m, "state");
            const final = std.mem.eql(u8, state, "complete") or std.mem.eql(u8, state, "error") or std.mem.eql(u8, state, "cancelled");
            if (!final) continue;
        }
        var kb: [96]u8 = undefined;
        const key = keyOf(&kb, m) orelse continue;
        if (seenHas(seen, key) or seenHas(keys.items, key)) continue;
        var at = intOf(m, "at");
        if (at > 100_000_000_000) at = @divTrunc(at, 1000); // milliseconds
        if (at <= 0) at = now;
        try lines.appendSlice(gpa, if (is_user) "{\"role\":\"user\",\"content\":" else "{\"role\":\"assistant\",\"content\":");
        try http.jstr(gpa, lines, text);
        try lines.print(gpa, ",\"kind\":\"{s}\",\"ts\":{d}}}\n", .{ if (is_user) "user" else "veil", at });
        try keys.appendSlice(gpa, key);
        try keys.append(gpa, '\n');
    }
}

var mirror_mtx: std.Io.Mutex = .init; // a pass and a cloud turn may land the same chat at once

fn mirror(app: *App, uid: u64, a: std.mem.Allocator, id: []const u8, messages: []const std.json.Value) void {
    mirror_mtx.lockUncancelable(app.io);
    defer mirror_mtx.unlock(app.io);
    const dir = std.fmt.allocPrint(a, "{s}/u{d}/_chat/convs/web-{s}", .{ app.data, uid, id }) catch return;
    const seen_path = std.fmt.allocPrint(a, "{s}/" ++ SEEN_FILE, .{dir}) catch return;
    const log_path = std.fmt.allocPrint(a, "{s}/messages.jsonl", .{dir}) catch return;
    const seen = std.Io.Dir.cwd().readFileAlloc(app.io, seen_path, a, .limited(4 << 20)) catch "";
    var lines: std.ArrayListUnmanaged(u8) = .empty;
    var keys: std.ArrayListUnmanaged(u8) = .empty;
    render(a, messages, seen, &lines, &keys, nowS(app.io)) catch return;
    if (lines.items.len == 0) return;
    _ = std.Io.Dir.cwd().createDirPathStatus(app.io, dir, .default_dir) catch return;
    // The log first: a pass cut between the two writes repeats these messages next time, and never loses them.
    http.appendFile(app.io, app.gpa, log_path, lines.items) catch return;
    http.appendFile(app.io, app.gpa, seen_path, keys.items) catch {};
}

// ------------------------------------------------------------------------------ a turn in the cloud
//
// A message typed into a mirrored web chat is that chat's next prompt: it goes to the service
// (garrett_chat_send), which runs it with the account's hosted model, tools and allowance, exactly as the web
// app would. The reply is read back (garrett_chat_get) and lands in the conversation through the same mirror,
// so the web app and this computer show one history. The desk follows the turn on the conversation's
// events.jsonl, with the frames a local turn writes.
//
// STOP. The desk and the CLI stop a turn by writing `{"op":"stop"}` to the conversation's control.jsonl
// (POST .../control), as they do for a local turn. A cloud turn reads that file between polls and, on a stop,
// cancels the turn on the service (garrett_chat_stop), which also stops a reply mid-way. Until it did, a
// Stop here ended nothing: the service kept writing, and this conversation stayed busy (409) for up to
// WAIT_MAX_S. A steer is passed over: the service has no way to add words to a reply it is writing.

const POLL_MS: u64 = 2000; // the service's own poll_after_ms
const WAIT_MAX_S: i64 = 900;
/// The service's limit on one prompt.
pub const MESSAGE_MAX = 4000;

/// The service's chat id when `conv` is a mirrored web chat.
pub fn webChat(conv: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, conv, "web-")) return null;
    return if (validChatId(conv[4..])) conv[4..] else null;
}

/// A fresh version-4 UUID, the request id the service asks for.
fn uuid(io: std.Io, out: *[36]u8) void {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    raw[6] = (raw[6] & 0x0f) | 0x40;
    raw[8] = (raw[8] & 0x3f) | 0x80;
    const hex = "0123456789abcdef";
    var at: usize = 0;
    for (raw, 0..) |byte, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            out[at] = '-';
            at += 1;
        }
        out[at] = hex[byte >> 4];
        out[at + 1] = hex[byte & 0x0f];
        at += 2;
    }
}

const Send = struct { app: *App, uid: u64, conv: [64]u8, conv_len: usize, text: []u8, ctrl_at: u64 };

/// Run `text` as the next prompt of the web chat `conv`, in the background. The caller holds the
/// conversation's turn slot; this releases it and then writes the turn's `done`.
pub fn spawnSend(app: *App, uid: u64, conv: []const u8, text: []const u8) void {
    // Measured here, before the caller answers 202: any Stop pressed after that lands past this offset.
    const ctrl_at = controlSize(app, uid, conv);
    const job = app.gpa.create(Send) catch return finish(app, uid, conv, "out of memory");
    const copy = app.gpa.dupe(u8, text) catch {
        app.gpa.destroy(job);
        return finish(app, uid, conv, "out of memory");
    };
    job.* = .{ .app = app, .uid = uid, .conv = undefined, .conv_len = @min(conv.len, 64), .text = copy, .ctrl_at = ctrl_at };
    @memcpy(job.conv[0..job.conv_len], conv[0..job.conv_len]);
    if (vthread.spawn("garrett-send", sendThread, .{job})) |th| th.detach() else |_| {
        app.gpa.free(copy);
        app.gpa.destroy(job);
        finish(app, uid, conv, "could not start the turn");
    }
}

fn sendThread(job: *Send) void {
    const app = job.app;
    const uid = job.uid;
    var cb: [64]u8 = undefined;
    const conv = cb[0..job.conv_len];
    @memcpy(conv, job.conv[0..job.conv_len]);
    const text = job.text;
    const ctrl_at = job.ctrl_at;
    app.gpa.destroy(job);
    defer app.gpa.free(text);
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    finish(app, uid, conv, sendTurn(app, uid, conv, text, ctrl_at, arena.allocator()));
}

/// The conversation's control.jsonl, where POST .../control writes the user's Stop.
fn controlPath(a: std.mem.Allocator, app: *App, uid: u64, conv: []const u8) ?[]u8 {
    return std.fmt.allocPrint(a, "{s}/u{d}/_chat/convs/{s}/control.jsonl", .{ app.data, uid, conv }) catch null;
}

/// How long that file is now; 0 when there is none yet.
fn controlSize(app: *App, uid: u64, conv: []const u8) u64 {
    const path = controlPath(app.gpa, app, uid, conv) orelse return 0;
    defer app.gpa.free(path);
    const st = std.Io.Dir.cwd().statFile(app.io, path, .{}) catch return 0;
    return st.size;
}

/// Was Stop pressed since `cursor.*`? Reads only the control lines written after it and moves the cursor past
/// every whole line read, so each poll reads only what is new (a line still being written waits for the next
/// one). Any read error answers no: a hiccup on this file never ends a turn.
fn stopSince(io: std.Io, gpa: std.mem.Allocator, path: []const u8, cursor: *u64) bool {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer f.close(io);
    const size = f.length(io) catch return false;
    if (size <= cursor.*) return false;
    const buf = gpa.alloc(u8, @intCast(@min(size - cursor.*, 64 << 10))) catch return false;
    defer gpa.free(buf);
    const n = f.readPositionalAll(io, buf, cursor.*) catch return false;
    const whole = if (std.mem.lastIndexOfScalar(u8, buf[0..n], '\n')) |nl| nl + 1 else 0;
    cursor.* += whole;
    return std.mem.indexOf(u8, buf[0..whole], "\"op\":\"stop\"") != null;
}

/// How following a turn on the service ended.
const Followed = union(enum) {
    /// The service is done with it: its last receipt (complete, error or cancelled).
    settled: std.json.Value,
    /// The user pressed Stop. True when the service took the cancel (garrett_chat_stop answered, at the first
    /// try or the one retry).
    stopped: bool,
    /// Still queued or running after WAIT_MAX_S.
    waited_out,
    /// garrett_chat_get failed 15 times in a row.
    lost,
};

/// Follow the turn garrett_chat_send took (`first`, its receipt) until it settles, polling garrett_chat_get with
/// `poll` every `poll_ms`. Before each wait it looks for the user's Stop in `ctrl_path` past `ctrl_at`, and on
/// one cancels the turn on the service.
/// Where a followed turn's progress is shown: the conversation whose events.jsonl the desk reads.
const Report = struct { app: *App, uid: u64, conv: []const u8 };

/// What a pending turn is doing, in one line for the desk, from the `progress` the service sends with a queued
/// or running receipt: how many of the account's earlier turns it waits behind (the service runs one at a
/// time), else the tool it called last. Null when the receipt says neither.
fn progressLine(receipt: std.json.Value, buf: []u8) ?[]const u8 {
    if (receipt != .object) return null;
    const progress = receipt.object.get("progress") orelse return null;
    const ahead = intOf(progress, "queue_ahead");
    if (ahead > 0) return std.fmt.bufPrint(buf, "Waiting for {d} earlier chat{s} on your account to finish", .{ ahead, if (ahead == 1) "" else "s" }) catch null;
    const calls = arrayOf(progress, "tool_calls") orelse return null;
    if (calls.len == 0) return null;
    const last = calls[calls.len - 1];
    const name = strOf(last, "name");
    if (name.len == 0 or name.len > 64) return null;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.') return null;
    const in_hand = std.mem.eql(u8, strOf(last, "state"), "running");
    return std.fmt.bufPrint(buf, "Step {d}: {s} {s}", .{ calls.len, if (in_hand) "running" else "finished", name }) catch null;
}

fn follow(c: garrett.Ctx, a: std.mem.Allocator, first: std.json.Value, poll: []const u8, ctrl_path: []const u8, ctrl_at: u64, poll_ms: u64, report: ?Report) Followed {
    var receipt = first;
    var shown_buf: [160]u8 = undefined;
    var shown: []const u8 = "";
    var ctrl = ctrl_at;
    const began = nowS(c.io);
    var misses: usize = 0;
    while (true) {
        const state = strOf(receipt, "state");
        if (!std.mem.eql(u8, state, "queued") and !std.mem.eql(u8, state, "running")) return .{ .settled = receipt };
        if (stopSince(c.io, c.gpa, ctrl_path, &ctrl)) {
            // A cancel that went unconfirmed is tried once more; after that the turn is handed back either way.
            const cancelled = toolCall(c, a, "garrett_chat_stop", poll) != null or toolCall(c, a, "garrett_chat_stop", poll) != null;
            return .{ .stopped = cancelled };
        }
        if (nowS(c.io) - began > WAIT_MAX_S) return .waited_out;
        chat_engine.sleepMsRaw(c.io, poll_ms);
        if (toolCall(c, a, "garrett_chat_get", poll)) |next| {
            receipt = next;
            misses = 0;
            // Say what the turn is doing, once per change: waiting behind another chat, or the tool in hand.
            if (report) |r| {
                var line_buf: [160]u8 = undefined;
                if (progressLine(receipt, &line_buf)) |line| {
                    if (!std.mem.eql(u8, line, shown)) {
                        event(r.app, r.uid, r.conv, "status", "text", line, "");
                        @memcpy(shown_buf[0..line.len], line);
                        shown = shown_buf[0..line.len];
                    }
                }
            }
        } else {
            misses += 1;
            if (misses >= 15) return .lost;
        }
    }
}

/// Bring the chat's whole history down into the conversation (the mirror) and hand it back.
fn land(app: *App, uid: u64, c: garrett.Ctx, a: std.mem.Allocator, chat: []const u8) []const std.json.Value {
    const history_args = std.fmt.allocPrint(a, "{{\"chat_id\":\"{s}\"}}", .{chat}) catch return &.{};
    const history = toolCall(c, a, "garrett_chat_get", history_args);
    const messages: []const std.json.Value = if (history) |h| arrayOf(h, "messages") orelse &.{} else &.{};
    mirror(app, uid, a, chat, messages);
    return messages;
}

fn event(app: *App, uid: u64, conv: []const u8, kind: []const u8, field: []const u8, value: []const u8, role: []const u8) void {
    var ev: std.ArrayListUnmanaged(u8) = .empty;
    defer ev.deinit(app.gpa);
    ev.print(app.gpa, "{{\"kind\":\"{s}\"", .{kind}) catch return;
    if (role.len > 0) ev.print(app.gpa, ",\"role\":\"{s}\"", .{role}) catch return;
    ev.print(app.gpa, ",\"{s}\":", .{field}) catch return;
    http.jstr(app.gpa, &ev, value) catch return;
    ev.appendSlice(app.gpa, "}\n") catch return;
    const path = std.fmt.allocPrint(app.gpa, "{s}/u{d}/_chat/convs/{s}/events.jsonl", .{ app.data, uid, conv }) catch return;
    defer app.gpa.free(path);
    http.appendFile(app.io, app.gpa, path, ev.items) catch {};
}

/// End the turn: the error, if any, then the slot, then `done` (which promises the next turn is accepted).
fn finish(app: *App, uid: u64, conv: []const u8, err: ?[]const u8) void {
    if (err) |e| event(app, uid, conv, "error", "err", e, "");
    chat_engine.endTurn(app.io, conv);
    const path = std.fmt.allocPrint(app.gpa, "{s}/u{d}/_chat/convs/{s}/events.jsonl", .{ app.data, uid, conv }) catch return;
    defer app.gpa.free(path);
    http.appendFile(app.io, app.gpa, path, "{\"kind\":\"done\"}\n") catch {};
}

/// The reply to the prompt `request`: the assistant message that carries its id, else the last one.
fn replyOf(messages: []const std.json.Value, request: []const u8) []const u8 {
    var last: []const u8 = "";
    for (messages) |m| {
        if (!std.mem.eql(u8, strOf(m, "role"), "assistant")) continue;
        const text = std.mem.trim(u8, strOf(m, "text"), " \r\n\t");
        if (text.len == 0) continue;
        if (std.mem.eql(u8, strOf(m, "id"), request)) return text;
        last = text;
    }
    return last;
}

const REFUSED = "Agent Garrett did not take the message. Check your plan and credits in Settings, then try again.";
const STOP_UNCONFIRMED = "Stopped here, but Agent Garrett did not confirm the stop. If it finishes the reply, the reply will appear here when the chat next syncs.";

/// The turn itself. Null when the reply landed, or when the user stopped it and the service took the cancel;
/// otherwise what to tell the user. `ctrl_at`: where this turn starts reading control.jsonl for a Stop.
fn sendTurn(app: *App, uid: u64, conv: []const u8, text: []const u8, ctrl_at: u64, a: std.mem.Allocator) ?[]const u8 {
    const chat = webChat(conv) orelse return "this is not a web chat";
    event(app, uid, conv, "message", "content", text, "user");
    if (text.len > MESSAGE_MAX) return "A message to a web chat can be up to 4,000 characters.";
    const creds = garrett_oauth.credsFor(app, uid, a) orelse return "Agent Garrett is not signed in. Sign in from Settings, then try again.";
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    var id: [36]u8 = undefined;
    uuid(app.io, &id);
    var args: std.ArrayListUnmanaged(u8) = .empty;
    args.print(a, "{{\"chat_id\":\"{s}\",\"request_id\":\"{s}\",\"message\":", .{ chat, id }) catch return "out of memory";
    http.jstr(a, &args, text) catch return "out of memory";
    args.append(a, '}') catch return "out of memory";
    event(app, uid, conv, "status", "text", "Agent Garrett is working on it", "");
    const sent = toolCall(c, a, "garrett_chat_send", args.items) orelse return REFUSED;
    const poll = std.fmt.allocPrint(a, "{{\"chat_id\":\"{s}\",\"request_id\":\"{s}\"}}", .{ chat, id }) catch return "out of memory";
    const ctrl_path = controlPath(a, app, uid, conv) orelse return "out of memory";
    const receipt = switch (follow(c, a, sent, poll, ctrl_path, ctrl_at, POLL_MS, .{ .app = app, .uid = uid, .conv = conv })) {
        .settled => |r| r,
        .waited_out => return "Agent Garrett is still working. The reply will appear here when the chat next syncs.",
        .lost => return "Lost contact with Agent Garrett. The reply will appear here when the chat next syncs.",
        .stopped => |confirmed| {
            _ = land(app, uid, c, a, chat); // the prompt is kept here too, as the web app keeps it
            if (confirmed) return null; // the desk has already shown "(stopped)"
            // Unconfirmed even after follow()'s retry: hand the conversation back anyway. The service may still
            // be writing that reply, and since it runs an account's turns one at a time, the next message may
            // wait behind it there.
            return STOP_UNCONFIRMED;
        },
    };
    const messages = land(app, uid, c, a, chat);
    if (!std.mem.eql(u8, strOf(receipt, "state"), "complete")) {
        const why = strOf(receipt, "error");
        return if (why.len > 0) (a.dupe(u8, why) catch REFUSED) else "Agent Garrett stopped before it replied.";
    }
    const reply = replyOf(messages, &id);
    if (reply.len == 0) return "Agent Garrett replied, but the reply could not be read. Open the chat in the web app.";
    event(app, uid, conv, "message", "content", reply, "assistant");
    return null;
}

/// POST /api/v1/garrett/chats: start a new chat on the account. It exists in the web app at once, and here
/// as the conversation `web-{id}`.
pub fn create(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const creds = garrett_oauth.credsFor(app, u.id, a) orelse {
        res.status = 401;
        return res.json(.{ .ok = false, .err = "Agent Garrett is not signed in." }, .{});
    };
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    var id: [36]u8 = undefined;
    uuid(app.io, &id);
    const args = try std.fmt.allocPrint(a, "{{\"request_id\":\"{s}\",\"title\":\"New chat\"}}", .{id});
    const made = toolCall(c, a, "garrett_chat_create", args);
    const chat = if (made) |m| strOf(m, "id") else "";
    if (!validChatId(chat)) {
        res.status = 502;
        return res.json(.{ .ok = false, .err = "Agent Garrett did not start a new chat. Your plan's saved chats may be full." }, .{});
    }
    const dir = try std.fmt.allocPrint(a, "{s}/u{d}/_chat/convs/web-{s}", .{ app.data, u.id, chat });
    _ = std.Io.Dir.cwd().createDirPathStatus(app.io, dir, .default_dir) catch return http.serverErr(res, "could not save the new chat");
    const conv = try std.fmt.allocPrint(res.arena, "web-{s}", .{chat});
    try res.json(.{ .ok = true, .conv = conv }, .{});
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

test "a tools/call answer yields its structured result, and an error answer yields nothing" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = structured(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[],\"structuredContent\":{\"chats\":[{\"id\":\"01234567-89ab-cdef-0123-456789abcdef\",\"label\":\"Notes\"}]},\"isError\":false}}").?;
    const chats = arrayOf(ok, "chats").?;
    try tt.expectEqual(@as(usize, 1), chats.len);
    try tt.expectEqualStrings("01234567-89ab-cdef-0123-456789abcdef", strOf(chats[0], "id"));
    try tt.expect(structured(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"error\":\"Chat not found\",\"status\":404},\"isError\":true}}") == null);
    try tt.expect(structured(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"bad\"}}") == null);
    try tt.expect(structured(a, "<html>gateway error</html>") == null);
}

test "only a chat id shaped like the service's becomes a folder name" {
    try tt.expect(validChatId("01234567-89ab-cdef-0123-456789abcdef"));
    for ([_][]const u8{ "", "../../../../etc/passwd-0123456789012345", "01234567-89AB-cdef-0123-456789abcdef", "01234567-89ab-cdef-0123-456789abcde", "01234567/89ab-cdef-0123-456789abcdef" }) |bad| try tt.expect(!validChatId(bad));
}

test "messages come down once, in order, and an unfinished reply waits" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const history =
        \\{"messages":[
        \\ {"id":"t1","role":"user","text":"What changed in the \"release\"?","state":"accepted","at":1700000000},
        \\ {"id":"t1","role":"assistant","text":"Two things.\nBoth small.","state":"complete","at":1700000005000},
        \\ {"id":"t2","role":"user","text":"And the second?","state":"accepted","at":1700000100},
        \\ {"id":"t2","role":"assistant","text":"Still wri","state":"running","at":1700000101},
        \\ {"id":"t3","role":"tool","text":"ignored","at":1},
        \\ {"id":"bad id","role":"user","text":"no key, no line","at":2}
        \\]}
    ;
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, history, .{});
    const messages = arrayOf(v, "messages").?;
    var lines: std.ArrayListUnmanaged(u8) = .empty;
    var keys: std.ArrayListUnmanaged(u8) = .empty;
    try render(a, messages, "", &lines, &keys, 42);
    try tt.expectEqualStrings(
        "{\"role\":\"user\",\"content\":\"What changed in the \\\"release\\\"?\",\"kind\":\"user\",\"ts\":1700000000}\n" ++
            "{\"role\":\"assistant\",\"content\":\"Two things.\\nBoth small.\",\"kind\":\"veil\",\"ts\":1700000005}\n" ++
            "{\"role\":\"user\",\"content\":\"And the second?\",\"kind\":\"user\",\"ts\":1700000100}\n",
        lines.items,
    );
    try tt.expectEqualStrings("t1:u\nt1:a\nt2:u\n", keys.items);

    // The next pass: the reply has finished. Only it comes down.
    const later = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"messages\":[{\"id\":\"t1\",\"role\":\"user\",\"text\":\"x\",\"at\":1},{\"id\":\"t2\",\"role\":\"assistant\",\"text\":\"Still writing, done.\",\"state\":\"complete\"}]}", .{});
    var lines2: std.ArrayListUnmanaged(u8) = .empty;
    var keys2: std.ArrayListUnmanaged(u8) = .empty;
    try render(a, arrayOf(later, "messages").?, keys.items, &lines2, &keys2, 42);
    try tt.expectEqualStrings("{\"role\":\"assistant\",\"content\":\"Still writing, done.\",\"kind\":\"veil\",\"ts\":42}\n", lines2.items);
    try tt.expectEqualStrings("t2:a\n", keys2.items);
}

test "only a mirrored web chat is sent to the cloud" {
    try tt.expectEqualStrings("01234567-89ab-cdef-0123-456789abcdef", webChat("web-01234567-89ab-cdef-0123-456789abcdef").?);
    try tt.expect(webChat("01234567-89ab-cdef-0123-456789abcdef") == null);
    try tt.expect(webChat("web-../../etc") == null);
    try tt.expect(webChat("web-01234567-89ab-cdef-0123-456789abcdef__s1") == null);
}

test "a request id is a version-4 UUID the service's chat-id rule also admits" {
    var a: [36]u8 = undefined;
    var b: [36]u8 = undefined;
    uuid(tt.io, &a);
    uuid(tt.io, &b);
    try tt.expect(validChatId(&a) and validChatId(&b));
    try tt.expectEqual(@as(u8, '4'), a[14]);
    try tt.expect(a[19] == '8' or a[19] == '9' or a[19] == 'a' or a[19] == 'b');
    try tt.expect(!std.mem.eql(u8, &a, &b));
}

test "a Stop counts only past the cursor, and a line still being written waits" {
    const gpa = tt.allocator;
    const io = tt.io;
    const dir = "zig-garrett-chats-ctl-tmp";
    _ = std.Io.Dir.cwd().createDirPathStatus(io, dir, .default_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const path = dir ++ "/control.jsonl";
    var at: u64 = 0;
    try tt.expect(!stopSince(io, gpa, path, &at)); // no file yet
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"op\":\"stop\"}\n" });
    at = 14; // that Stop was written before this turn began
    try tt.expect(!stopSince(io, gpa, path, &at));
    try http.appendFile(io, gpa, path, "{\"op\":\"steer\",\"text\":\"??\"}\n");
    try tt.expect(!stopSince(io, gpa, path, &at)); // a steer is passed over, and read past
    try tt.expectEqual(@as(u64, 14 + 27), at);
    try http.appendFile(io, gpa, path, "{\"op\":\"st");
    try tt.expect(!stopSince(io, gpa, path, &at));
    try tt.expectEqual(@as(u64, 14 + 27), at); // the half line is left for the next read
    try http.appendFile(io, gpa, path, "op\"}\n");
    try tt.expect(stopSince(io, gpa, path, &at));
    try tt.expect(!stopSince(io, gpa, path, &at)); // and counted once
}

fn curlRuns(gpa: std.mem.Allocator, io: std.Io) bool {
    const r = std.process.run(gpa, io, .{ .argv = &.{ "curl", "--version" }, .stdout_limit = .limited(16 << 10) }) catch return false;
    gpa.free(r.stdout);
    gpa.free(r.stderr);
    return r.term == .exited and r.term.exited == 0;
}

test "a Stop pressed during a cloud turn cancels it on the service; an older Stop does not; a refused cancel is retried once, then said" {
    const fakehttp = @import("../worker/fakehttp.zig");
    const gpa = tt.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    if (!curlRuns(gpa, io)) return error.SkipZigTest;
    const w = fakehttp.wire;
    const scratch = "zig-garrett-chats-follow-tmp";
    _ = std.Io.Dir.cwd().createDirPathStatus(io, scratch, .default_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
    const ctl = scratch ++ "/control.jsonl";
    const stop_line = "{\"op\":\"stop\"}\n";
    const poll = "{\"chat_id\":\"01234567-89ab-cdef-0123-456789abcdef\",\"request_id\":\"24bfff52-3c18-4f3f-8670-04e65dd708e4\"}";
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const in_flight = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"id\":\"24bfff52-3c18-4f3f-8670-04e65dd708e4\",\"state\":\"running\"}", .{});
    const is_stop = &[_][]const u8{"\"name\":\"garrett_chat_stop\""};
    const is_get = &[_][]const u8{"\"name\":\"garrett_chat_get\""};

    { // Stop pressed after the turn began: one call, the cancel, naming this turn
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ctl, .data = stop_line });
        const routes = [_]fakehttp.Route{
            .{ .method = "POST", .path = "/mcp", .has = is_stop, .reply = w("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"id\":\"24bfff52-3c18-4f3f-8670-04e65dd708e4\",\"state\":\"cancelled\"},\"isError\":false}}") },
        };
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, w("{}"));
        var ub: [64]u8 = undefined;
        const c: garrett.Ctx = .{ .gpa = gpa, .io = io, .scratch = scratch, .url = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/mcp", .{srv.port}), .token = "garrett-bearer-token-24chars" };
        const got = follow(c, a, in_flight, poll, ctl, 0, 10, null);
        srv.stop();
        try tt.expectEqual(true, got.stopped);
        try tt.expectEqual(@as(usize, 1), srv.call_count);
        try tt.expect(std.mem.indexOf(u8, srv.request(), "\"request_id\":\"24bfff52-3c18-4f3f-8670-04e65dd708e4\"") != null);
    }
    { // a Stop from before the turn began is not this turn's: it polls on to the reply, and cancels nothing
        const routes = [_]fakehttp.Route{
            .{ .method = "POST", .path = "/mcp", .has = is_stop, .reply = w("{}") },
            .{ .method = "POST", .path = "/mcp", .has = is_get, .reply = w("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"id\":\"24bfff52-3c18-4f3f-8670-04e65dd708e4\",\"state\":\"complete\"},\"isError\":false}}") },
        };
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, w("{}"));
        var ub: [64]u8 = undefined;
        const c: garrett.Ctx = .{ .gpa = gpa, .io = io, .scratch = scratch, .url = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/mcp", .{srv.port}), .token = "garrett-bearer-token-24chars" };
        const got = follow(c, a, in_flight, poll, ctl, stop_line.len, 10, null);
        srv.stop();
        try tt.expectEqualStrings("complete", strOf(got.settled, "state"));
        try tt.expectEqual(@as(u32, 0), srv.used[0]);
        try tt.expectEqual(@as(u32, 1), srv.used[1]);
    }
    const refused = w("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"error\":\"Research work not found in this chat.\",\"status\":404},\"isError\":true}}");
    { // the service refuses the cancel twice: tried once more, then the turn ends here, told it was not confirmed
        try http.appendFile(io, gpa, ctl, stop_line);
        const routes = [_]fakehttp.Route{
            .{ .method = "POST", .path = "/mcp", .has = is_stop, .reply = refused },
        };
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, w("{}"));
        var ub: [64]u8 = undefined;
        const c: garrett.Ctx = .{ .gpa = gpa, .io = io, .scratch = scratch, .url = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/mcp", .{srv.port}), .token = "garrett-bearer-token-24chars" };
        const got = follow(c, a, in_flight, poll, ctl, stop_line.len, 10, null);
        srv.stop();
        try tt.expectEqual(false, got.stopped);
        try tt.expectEqual(@as(usize, 2), srv.call_count);
    }
    { // the first cancel meets a blip and the retry is taken: a confirmed stop, in two calls
        const routes = [_]fakehttp.Route{
            .{ .method = "POST", .path = "/mcp", .has = is_stop, .reply = refused, .times = 1 },
            .{ .method = "POST", .path = "/mcp", .has = is_stop, .reply = w("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"id\":\"24bfff52-3c18-4f3f-8670-04e65dd708e4\",\"state\":\"cancelled\"},\"isError\":false}}") },
        };
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, w("{}"));
        var ub: [64]u8 = undefined;
        const c: garrett.Ctx = .{ .gpa = gpa, .io = io, .scratch = scratch, .url = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/mcp", .{srv.port}), .token = "garrett-bearer-token-24chars" };
        const got = follow(c, a, in_flight, poll, ctl, stop_line.len, 10, null);
        srv.stop();
        try tt.expectEqual(true, got.stopped);
        try tt.expectEqual(@as(usize, 2), srv.call_count);
    }
}

test "the reply is the assistant message of this request, not an older one" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"messages":[{"id":"r1","role":"user","text":"one"},{"id":"r1","role":"assistant","text":"first"},
        \\ {"id":"r2","role":"user","text":"two"},{"id":"r2","role":"assistant","text":"second"},{"id":"r3","role":"assistant","text":" "}]}
    , .{});
    const messages = arrayOf(v, "messages").?;
    try tt.expectEqualStrings("first", replyOf(messages, "r1"));
    try tt.expectEqualStrings("second", replyOf(messages, "missing"));
    try tt.expectEqualStrings("", replyOf(&.{}, "r1"));
}

test "a pending turn's progress reads as one line: the wait behind another chat, else the tool in hand" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [160]u8 = undefined;
    const parse = struct {
        fn of(al: std.mem.Allocator, raw: []const u8) std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, al, raw, .{}) catch unreachable;
        }
    }.of;
    try tt.expect(progressLine(parse(a, "{\"state\":\"running\"}"), &buf) == null);
    try tt.expect(progressLine(parse(a, "{\"progress\":{\"queue_ahead\":0,\"tool_calls\":[]}}"), &buf) == null);
    try tt.expectEqualStrings("Waiting for 1 earlier chat on your account to finish", progressLine(parse(a, "{\"progress\":{\"queue_ahead\":1,\"tool_calls\":[]}}"), &buf).?);
    try tt.expectEqualStrings("Waiting for 2 earlier chats on your account to finish", progressLine(parse(a, "{\"progress\":{\"queue_ahead\":2,\"tool_calls\":[{\"name\":\"fetch_url\",\"state\":\"running\"}]}}"), &buf).?);
    try tt.expectEqualStrings("Step 2: running fetch_url", progressLine(parse(a, "{\"progress\":{\"queue_ahead\":0,\"tool_calls\":[{\"name\":\"github_osint\",\"state\":\"error\"},{\"name\":\"fetch_url\",\"state\":\"running\"}]}}"), &buf).?);
    try tt.expectEqualStrings("Step 1: finished github_osint", progressLine(parse(a, "{\"progress\":{\"queue_ahead\":0,\"tool_calls\":[{\"name\":\"github_osint\",\"state\":\"complete\"}]}}"), &buf).?);
    // A name that is not a plain tool name is never put on screen.
    try tt.expect(progressLine(parse(a, "{\"progress\":{\"queue_ahead\":0,\"tool_calls\":[{\"name\":\"x\\ny\",\"state\":\"running\"}]}}"), &buf) == null);
}
