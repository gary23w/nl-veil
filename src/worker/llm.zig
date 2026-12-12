//! The worker's LLM client. Transport splits by destination: a loopback plain-http backend (a local
//! Ollama) uses the in-process raw-socket client (httpc.zig) — no curl child (Defender kills those), no
//! scratch files. A hosted backend needs TLS, which the Zig control plane lacks in-process, so those calls
//! shell out to curl; the API key rides the curl config curl reads from its stdin (`-K -`), so it never appears on
//! the process argv and never touches disk.
//!
//! Two entry points: chat() for a one-shot system+user completion, and complete() for the agentic tool loop
//! (a pre-built messages array + a tools array → content OR parsed tool_calls).
const std = @import("std");
const vthread = @import("../threads.zig"); // every thread: small Windows stack commit + a name
const builtin = @import("builtin");
const httpc = @import("httpc.zig");
const net = @import("net.zig"); // cached "is there internet?" — consulted ONLY on the hosted path
const rate = @import("rate.zig");
const bu = @import("browser/util.zig"); // sleepMs: a raw-thread sleep, no Io park (see the tail loop in streamAttempt)
const bounded = @import("bounded.zig"); // runCurl: a curl call under a bound that holds, its config over stdin
const fakehttp = @import("fakehttp.zig"); // TEST ONLY: the canned gateway the H11 test at the bottom dials
const gemma4 = @import("gemma4.zig"); // engine-side wire format, used when a backend fails the name-binding probe
const dataset = @import("dataset.zig"); // training-set capture — inert unless a set is recording

pub const Reply = struct {
    content: []u8,
    ok: bool,
    /// The HTTP status of the reply (0 when the transport never got one). Carried so a 429 or a 5xx is
    /// named as such instead of surfacing as whatever the error body happened to parse as.
    status: u16 = 0,
};

/// A status frame per retry wait, when the engine registers one: the desk then shows "provider failed (HTTP
/// 429: rate limited): retrying in 20s (4/10)" instead of a silent pause. llm.zig has no conversation of its own.
pub var retry_notify: ?*const fn (text: []const u8) void = null;

/// The engine's chance to hand a retry a FRESH credential for the endpoint. An OAuth access token that
/// expires mid-turn answers every retry made with the key the turn started with the same way (Cloudflare:
/// HTTP 401, code 10000 "Authentication error"); the token re-resolved - refreshed - is the only retry that
/// can land. Returns a gpa-owned key that DIFFERS from `key`, or null (same credential, or none to give).
pub var retry_rekey: ?*const fn (gpa: std.mem.Allocator, base_url: []const u8, key: []const u8) ?[]const u8 = null;

/// Polled between the slices of a retry wait: true ends the ladder at once (a chat Stop) and the failure
/// surfaces, instead of the wait running out first.
pub var retry_abort: ?*const fn () bool = null;

fn notify(text: []const u8) void {
    if (retry_notify) |f| f(text);
}

/// Whether the turn on this thread has been stopped: retry_abort, the engine's control.jsonl Stop predicate for the
/// conversation whose turn owns this thread (false on any other thread, and with no hook). NO REQUEST STARTS ONCE IT
/// IS TRUE. It used to be asked only between the slices of a retry wait, so every other way a call puts a request on
/// the wire ignored a Stop: the knob-free re-send, the heals, the stream's fallback, the ladder's own retries. Measured
/// 2026-10-12: a rescue call started a fresh request 133.8 s after the user pressed Stop, and it ran until a person
/// killed its curl. The checks sit where a request starts (post, streamAttempt, completeOllamaNative) and where a
/// failed call decides to go again (complete, chatTemp). A blocking request already in flight still runs to its own
/// end; a streamed one is killed by its caller's should_abort, as before.
fn stopRequested() bool {
    if (workers_ai_input_exhausted) return true;
    return if (retry_abort) |f| f() else false;
}

/// What a call refused because its turn was stopped answers with (ok=false). post() returns it before anything is
/// written or dialed. The engine reads a Stop off control.jsonl itself; this text is for the llm frame and the log.
pub const STOPPED = "stopped: the turn was stopped before this request was sent";

pub const WORKERS_AI_INPUT_LIMIT = "Workers AI input budget reached. The turn stopped before sending another model request.";
threadlocal var workers_ai_input_left: ?usize = null;
threadlocal var workers_ai_input_exhausted = false;

pub fn setWorkersAiInputBudget(bytes: ?usize) void {
    workers_ai_input_left = bytes;
    workers_ai_input_exhausted = false;
}

pub fn workersAiInputExhausted() bool {
    return workers_ai_input_exhausted;
}

pub fn isWorkersAiEndpoint(url: []const u8) bool {
    const prefix = "https://api.cloudflare.com/client/v4/accounts/";
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, prefix)) return false;
    const suffix = trimmed[prefix.len..];
    const account_end = std.mem.indexOfScalar(u8, suffix, '/') orelse return false;
    const path = suffix[account_end..];
    return account_end > 0 and (std.mem.eql(u8, path, "/ai/v1") or std.mem.startsWith(u8, path, "/ai/v1/"));
}

// Reserve the serialized input before dispatch, including paid retries and interrupted streams.
fn reserveWorkersAiInput(url: []const u8, bytes: usize) bool {
    const left = workers_ai_input_left orelse return true;
    if (!isWorkersAiEndpoint(url)) return true;
    if (workers_ai_input_exhausted or bytes > left) {
        workers_ai_input_exhausted = true;
        return false;
    }
    workers_ai_input_left = left - bytes;
    return true;
}

test "Workers AI retries share a turn budget and other endpoints do not use it" {
    const base = "https://api.cloudflare.com/client/v4/accounts/test/ai/v1";
    setWorkersAiInputBudget(10);
    defer setWorkersAiInputBudget(null);

    try std.testing.expect(isWorkersAiEndpoint(base ++ "/"));
    try std.testing.expect(!isWorkersAiEndpoint("https://api.cloudflare.com/client/v4/accounts/test"));
    try std.testing.expect(reserveWorkersAiInput(base ++ "/chat/completions", 6));
    try std.testing.expect(reserveWorkersAiInput("http://127.0.0.1:8791/v1/chat/completions", 100));
    try std.testing.expect(reserveWorkersAiInput(base ++ "/responses", 4));
    try std.testing.expect(!reserveWorkersAiInput(base ++ "/chat/completions", 1));
    try std.testing.expect(workersAiInputExhausted());
    try std.testing.expect(stopRequested());

    setWorkersAiInputBudget(10);
    try std.testing.expect(!workersAiInputExhausted());
    try std.testing.expect(reserveWorkersAiInput(base ++ "/chat/completions", 10));
}

/// The head of the last error this thread's client produced, for the llm frame of a failed call. The frame
/// carried only ok=false, and a desk-hosted server has no captured stderr, so a swallowed auxiliary failure
/// (a loop verdict that came back in 2 s with nothing) left no reason anywhere. Each entry point clears it.
threadlocal var last_err_buf: [160]u8 = undefined;
threadlocal var last_err_len: usize = 0;

fn noteErr(msg: []const u8) void {
    const n = @min(msg.len, last_err_buf.len);
    @memcpy(last_err_buf[0..n], msg[0..n]);
    last_err_len = n;
}

pub fn lastError() []const u8 {
    return last_err_buf[0..last_err_len];
}

pub fn clearLastError() void {
    last_err_len = 0;
}

/// THE RETRY BUDGET OF A CHAT TURN. A hosted model call that fails - with ANY error the provider or the
/// transport returns - is retried, up to RETRY_MAX times in a row, and only then does the failure surface
/// (the chat call's failure ends the turn; an auxiliary call's failure degrades as it always did). The count
/// is per provider (base_url + model) and per turn: a provider's consecutive failures spend it, a reply from
/// that provider restores it, and the turn's other providers keep their own. So a provider that is down for
/// good costs one ladder (five minutes and a bit) before every later call to it fails at once, a hiccup costs
/// one wait, and a misconfigured auxiliary model cannot spend the coding model's retries.
///
/// The gate used to be "transient errors only, three tries": an HTTP 401 (Cloudflare code 10000
/// "Authentication error" - an access token that expired mid-turn) read as a request error and ended the
/// turn on its first reply, though the token's next resolve would have answered. Now every failure is
/// retried, and the engine may re-resolve the credential before each retry (retry_rekey).
///
/// Armed by the engine for each turn (armRetries). A thread without a budget - the swarm's workers - keeps the
/// transient-only ladder below, whose failover lives in its callers (a one-shot chat() goes through
/// completeBody and reaches neither ladder); and a LOCAL
/// endpoint keeps it too, on every thread: a loopback server is running or it is not, five minutes of
/// retries cannot start it, and the honest connect error is the answer the user needs at once.
pub const RETRY_MAX: u32 = 10;
/// The wait before retry n, in seconds: quick for a blip, then slower for a rate limit or an outage that
/// needs a minute to clear; 320 s in all.
const RETRY_WAITS_S = [RETRY_MAX]u64{ 5, 10, 15, 20, 30, 30, 45, 45, 60, 60 };
/// The unarmed ladder: three transient-only tries, a minute in all - the ladder every caller had before
/// the turn budget existed.
const RETRY_WAITS_TRANSIENT_S = [_]u64{ 10, 20, 30 };

const RetrySlot = struct { provider: u64, left: u32 };
/// Providers seen by the turn on this thread: a trio is three, a vision model a fourth; the oldest slot is
/// reused past eight.
const RETRY_SLOTS = 8;
threadlocal var retry_armed: bool = false;
threadlocal var retry_slots: [RETRY_SLOTS]RetrySlot = undefined;
threadlocal var retry_slots_n: usize = 0;

/// Arm this thread's retry budget for a turn: every provider starts with RETRY_MAX retries, and no credential
/// re-resolved by an earlier turn on this thread is carried in (KeySwap).
pub fn armRetries() void {
    forgetKeys();
    retry_armed = true;
    retry_slots_n = 0;
}

/// Disarm at turn exit, so a recycled thread never carries one turn's spent budget into the next - nor the
/// credentials it re-resolved, which are zeroed here (KeySwap).
pub fn disarmRetries() void {
    forgetKeys();
    retry_armed = false;
    retry_slots_n = 0;
}

/// A CREDENTIAL RE-RESOLVED AFTER A 401 SERVES THE REST OF THE TURN. The engine resolves a turn's keys once, when the
/// message is submitted, and passes that copy to every model call; a Cloudflare OAuth access token that expires
/// mid-turn is refused (HTTP 401, code 10000) on every call after that. complete()'s ladder asks retry_rekey for the
/// re-resolved token, and the retry with it lands - but that key used to live and die with the one complete() call
/// that fetched it. Measured 2026-10-12 on a 20-minute turn: each of the ten calls after the token's expiry paid a
/// silent streamed 401, an announced one, a 5 s wait and a vault read (about 6 s each), and lost streaming for a
/// blocking fallback. So the fresh key is remembered here, per thread, for as long as the retry budget is armed:
/// complete() and completeStream send it in place of the key the caller holds, and the next rotation replaces it.
///
/// MATCHED ON (base_url, the key the caller holds): a role whose key or endpoint differs is never handed another's
/// credential, and roles holding the same token (the trio usually does) share the one entry. Hashes only: the stale
/// key itself is not kept. The fresh key is a copy, kept with the allocator that made it (the call's gpa), and zeroed
/// before it goes back: when it is replaced, evicted or forgotten (arm, disarm). An unarmed thread remembers nothing,
/// so nothing outlives a turn. A turn nested on its parent's thread (spawnTurn's inline fallback, when a thread cannot
/// be spawned) clears the parent's entries with its own arm and disarm, and its disarm leaves the parent's thread
/// UNARMED for the rest of the parent's turn - as it already did the parent's budget: no swap, the unbudgeted ladder
/// (transient failures only, so a 401 fails at once), and no re-resolve (the engine's runTurn also clears turn_app).
const KeySwap = struct { base: u64, held: u64, key: []u8, gpa: std.mem.Allocator };
/// A turn's endpoints: the trio's, a vision model's; the oldest entry goes past four.
const KEY_SWAPS = 4;
threadlocal var key_swaps: [KEY_SWAPS]KeySwap = undefined;
threadlocal var key_swaps_n: usize = 0;

fn keySwapId(s: []const u8) u64 {
    return std.hash.Wyhash.hash(0x6b65_7973_7761_7031, s);
}

/// Zero a key before its memory goes back, so the copies this file keeps for a whole turn (KeySwap) and hands each
/// call (swappedKey) do not sit in freed heap after they are dropped. That is all it covers, not the token: every
/// request's curl config (chatCfg) carries the same bearer and is freed without zeroing, and so are the engine's own
/// copies of a re-resolved key (llmRetryRekey, cf_oauth).
pub fn freeKey(gpa: std.mem.Allocator, k: []const u8) void {
    std.crypto.secureZero(u8, @constCast(k));
    gpa.free(k);
}

fn forgetKeys() void {
    for (key_swaps[0..key_swaps_n]) |s| freeKey(s.gpa, s.key);
    key_swaps_n = 0;
}

/// The key this turn re-resolved for a caller holding `held` at `base_url`, as a `gpa`-owned copy the caller frees
/// with freeKey; null when there is none (send `held`). A copy, so a rotation during the caller's call can replace
/// the entry without pulling the key out from under it. Public for the engine's own hand-ons of a turn's key — a
/// cast deploys workers with it (castTool) — so what leaves the turn is the key the turn's own calls are sending.
pub fn swappedKey(gpa: std.mem.Allocator, base_url: []const u8, held: []const u8) ?[]u8 {
    if (!retry_armed) return null;
    const b = keySwapId(trimSlash(base_url));
    const h = keySwapId(held);
    for (key_swaps[0..key_swaps_n]) |s| if (s.base == b and s.held == h) return gpa.dupe(u8, s.key) catch null;
    return null;
}

/// Remember `fresh` as the key to send to `base_url` in place of `held` for the rest of the turn (see KeySwap). Out
/// of memory it remembers nothing, and the next call pays the 401 again: the call in hand has its own copy.
fn rememberKey(gpa: std.mem.Allocator, base_url: []const u8, held: []const u8, fresh: []const u8) void {
    if (!retry_armed) return;
    const b = keySwapId(trimSlash(base_url));
    const h = keySwapId(held);
    var at: ?usize = null;
    for (key_swaps[0..key_swaps_n], 0..) |s, i| {
        if (s.base == b and s.held == h) at = i;
    }
    if (std.mem.eql(u8, fresh, held)) {
        // the key the caller holds is current again: nothing to swap
        if (at) |i| {
            freeKey(key_swaps[i].gpa, key_swaps[i].key);
            std.mem.copyForwards(KeySwap, key_swaps[i .. key_swaps_n - 1], key_swaps[i + 1 .. key_swaps_n]);
            key_swaps_n -= 1;
        }
        return;
    }
    const copy = gpa.dupe(u8, fresh) catch return;
    if (at) |i| {
        freeKey(key_swaps[i].gpa, key_swaps[i].key);
        key_swaps[i] = .{ .base = b, .held = h, .key = copy, .gpa = gpa };
        return;
    }
    if (key_swaps_n == KEY_SWAPS) {
        freeKey(key_swaps[0].gpa, key_swaps[0].key);
        std.mem.copyForwards(KeySwap, key_swaps[0 .. KEY_SWAPS - 1], key_swaps[1..KEY_SWAPS]);
        key_swaps_n -= 1;
    }
    key_swaps[key_swaps_n] = .{ .base = b, .held = h, .key = copy, .gpa = gpa };
    key_swaps_n += 1;
}

test "a credential kept for the turn answers only its endpoint and the key it replaced, and goes back when it is replaced, evicted or the turn ends" {
    const gpa = std.testing.allocator;
    const saved_armed = retry_armed;
    const saved_n = retry_slots_n;
    defer {
        disarmRetries();
        retry_armed = saved_armed;
        retry_slots_n = saved_n;
    }
    // Every key the swap keeps comes through this allocator, which counts the frees; std.testing.allocator under it
    // reports any key never given back. (Whether freeKey zeroed a key cannot be seen from here: a Debug build's
    // Allocator.free overwrites the bytes itself before the allocator is told. The secureZero is for release builds,
    // where that overwrite is compiled out.)
    var counting = std.testing.FailingAllocator.init(gpa, .{});
    const za = counting.allocator();
    const cf = "https://api.cloudflare.com/client/v4/accounts/abc/ai/v1";

    // an unarmed thread (a swarm worker) remembers nothing: there is no turn for the key to outlive
    disarmRetries();
    rememberKey(za, cf, "key-old", "key-new");
    try std.testing.expectEqual(@as(usize, 0), key_swaps_n);

    armRetries();
    rememberKey(za, cf ++ "/", "key-old", "key-new"); // a trailing slash is the same endpoint
    {
        const k = swappedKey(gpa, cf, "key-old") orelse return error.TestExpectedSwap;
        defer freeKey(gpa, k);
        try std.testing.expectEqualStrings("key-new", k);
    }
    // a caller holding another key, or the same key at another endpoint, is never handed this one
    try std.testing.expect(swappedKey(gpa, cf, "key-other") == null);
    try std.testing.expect(swappedKey(gpa, "https://api.example.com/v1", "key-old") == null);
    // the next rotation replaces the entry, and the key it replaces goes back
    rememberKey(za, cf, "key-old", "key-newer");
    {
        const k = swappedKey(gpa, cf, "key-old") orelse return error.TestExpectedSwap;
        defer freeKey(gpa, k);
        try std.testing.expectEqualStrings("key-newer", k);
    }
    try std.testing.expectEqual(@as(usize, 1), key_swaps_n);
    try std.testing.expectEqual(@as(usize, 1), counting.deallocations);
    // the caller's own key current again: no swap at all
    rememberKey(za, cf, "key-old", "key-old");
    try std.testing.expect(swappedKey(gpa, cf, "key-old") == null);
    try std.testing.expectEqual(@as(usize, 0), key_swaps_n);
    // past KEY_SWAPS endpoints the oldest goes
    var bufs: [KEY_SWAPS + 1][48]u8 = undefined;
    for (&bufs, 0..) |*b, i| rememberKey(za, try std.fmt.bufPrint(b, "https://h{d}.example.com/v1", .{i}), "key-old", "key-new");
    try std.testing.expectEqual(@as(usize, KEY_SWAPS), key_swaps_n);
    try std.testing.expect(swappedKey(gpa, "https://h0.example.com/v1", "key-old") == null);
    {
        const k = swappedKey(gpa, "https://h1.example.com/v1", "key-old") orelse return error.TestExpectedSwap;
        freeKey(gpa, k);
    }
    // a turn's end (and the next one's start) forgets them all
    disarmRetries();
    try std.testing.expectEqual(@as(usize, 0), key_swaps_n);
    try std.testing.expect(swappedKey(gpa, "https://h1.example.com/v1", "key-old") == null);
    try std.testing.expectEqual(@as(usize, 3 + KEY_SWAPS), counting.deallocations); // replaced, cleared, evicted, the four forgotten
    try std.testing.expectEqual(counting.allocations, counting.deallocations);
}

fn providerId(base_url: []const u8, model: []const u8) u64 {
    var h = std.hash.Wyhash.init(0x9e37);
    h.update(base_url);
    h.update(&[_]u8{0});
    h.update(model);
    return h.final();
}

/// The provider's slot on this thread, made with a full budget on first sight.
fn retrySlot(base_url: []const u8, model: []const u8) *RetrySlot {
    const id = providerId(base_url, model);
    for (retry_slots[0..retry_slots_n]) |*s| if (s.provider == id) return s;
    var at = retry_slots_n;
    if (at < RETRY_SLOTS) {
        retry_slots_n += 1;
    } else {
        std.mem.copyForwards(RetrySlot, retry_slots[0 .. RETRY_SLOTS - 1], retry_slots[1..RETRY_SLOTS]);
        at = RETRY_SLOTS - 1;
    }
    retry_slots[at] = .{ .provider = id, .left = RETRY_MAX };
    return &retry_slots[at];
}

/// Whether the budget applies to this call: an armed thread, a hosted endpoint.
fn retryBudgeted(base_url: []const u8) bool {
    return retry_armed and !isLocal(base_url);
}

/// A reply from the provider restores its budget: the count is of failures IN A ROW.
fn noteProviderOk(base_url: []const u8, model: []const u8) void {
    if (!retryBudgeted(base_url)) return;
    retrySlot(base_url, model).left = RETRY_MAX;
}

/// The retries this provider has left on this thread; RETRY_MAX where no budget applies.
pub fn retriesLeft(base_url: []const u8, model: []const u8) u32 {
    if (!retryBudgeted(base_url)) return RETRY_MAX;
    return retrySlot(base_url, model).left;
}

/// True when this provider spent its whole budget on this turn: the failure the caller holds is the one
/// that came after RETRY_MAX retries, and an error frame should say so.
pub fn retryExhausted(base_url: []const u8, model: []const u8) bool {
    return retryBudgeted(base_url) and retrySlot(base_url, model).left == 0;
}

const RetryPlan = struct { wait_s: u64, n: u32, of: u32 };

/// Whether to retry a failed call, and how long to wait first. Budgeted: any failure, while the provider has
/// retries left, each one spending one (the wait climbs the ladder with the provider's position on it, so a
/// call that inherits a half-spent budget waits the longer waits). Unbudgeted: a transient failure, up to
/// three times per call. `attempt` counts this call's retries so far.
/// The mark Agent Garrett's model relay puts on a refusal only the account can end: no active plan, or the
/// allowance and the purchased credits are spent. Repeating such a request repeats the answer, so the ladder
/// never retries it.
pub const ACCOUNT_STOP = "garrett_account_stop";

/// The service's own sentence from an account refusal ("" when it carries none), or null when `failure` is not one.
pub fn accountStopMessage(failure: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, failure, ACCOUNT_STOP) == null) return null;
    const key = "\"message\":\"";
    const at = std.mem.indexOf(u8, failure, key) orelse return "";
    const val = failure[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, val, '"') orelse return "";
    if (std.mem.indexOfScalar(u8, val[0..end], '\\') != null) return "";
    return val[0..end];
}

/// The relay's account refusal, when `body` is exactly that: its error object first, carrying the mark.
fn accountStop(body: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, body, " \r\n\t");
    if (t.len > 700 or !std.mem.startsWith(u8, t, "{\"error\":{\"message\":\"")) return null;
    if (std.mem.indexOf(u8, t, "\"type\":\"" ++ ACCOUNT_STOP ++ "\"") == null) return null;
    return t;
}

test "the relay's refusal body is kept whole, and a reply that only mentions the mark is not one" {
    const body = "{\"error\":{\"message\":\"Your monthly AI allowance is used.\",\"type\":\"garrett_account_stop\",\"code\":\"429\"}}\n";
    const kept = accountStop(body).?;
    try std.testing.expectEqualStrings("Your monthly AI allowance is used.", accountStopMessage(kept).?);
    try std.testing.expect(retryPlan("http://127.0.0.1:1/api/v1/garrett/model/v1", "cyber-general-1", 0, kept) == null);
    try std.testing.expect(accountStop("{\"choices\":[{\"message\":{\"content\":\"garrett_account_stop\"}}]}") == null);
    try std.testing.expect(accountStop("{\"error\":{\"message\":\"Too many requests\",\"type\":\"rate\"}}") == null);
}

test "an account refusal is read, and never retried" {
    const refusal = "HTTP 429: {\"error\":{\"message\":\"Today's allowance is used.\",\"type\":\"garrett_account_stop\",\"code\":\"429\"}}";
    try std.testing.expectEqualStrings("Today's allowance is used.", accountStopMessage(refusal).?);
    try std.testing.expect(accountStopMessage("HTTP 429: {\"error\":{\"message\":\"Too many requests\"}}") == null);
    try std.testing.expect(retryPlan("http://127.0.0.1:1/api/v1/garrett/model/v1", "cyber-general-1", 0, refusal) == null);
}

fn retryPlan(base_url: []const u8, model: []const u8, attempt: usize, err_text: []const u8) ?RetryPlan {
    if (std.mem.indexOf(u8, err_text, ACCOUNT_STOP) != null) return null;
    if (retryBudgeted(base_url)) {
        const slot = retrySlot(base_url, model);
        if (slot.left == 0) return null;
        const used = RETRY_MAX - slot.left;
        slot.left -= 1;
        return .{ .wait_s = RETRY_WAITS_S[used], .n = used + 1, .of = RETRY_MAX };
    }
    if (attempt >= RETRY_WAITS_TRANSIENT_S.len or !isTransientLlmError(err_text)) return null;
    return .{ .wait_s = RETRY_WAITS_TRANSIENT_S[attempt], .n = @intCast(attempt + 1), .of = RETRY_WAITS_TRANSIENT_S.len };
}

/// TEST SEAM: what one second of a retry wait sleeps, in ms (retryWait). A test that walks the ladder sets 0: the
/// wait costs nothing and still asks retry_abort once, so the ladder's counts are pinned without its real 5-60 s.
var test_retry_ms_per_s: if (builtin.is_test) u64 else void = if (builtin.is_test) std.time.ms_per_s else {};

/// Sleep out a retry wait in quarter-second slices, asking retry_abort between them, so a chat Stop ends the
/// wait within a slice instead of after a minute. False when aborted: the ladder stops and the failure surfaces.
/// The slices sleep on the OS (bu.sleepMs), never io.sleep: a chat turn's ladder runs on the turn's plain
/// std.Thread, where a stray thread alert in io.sleep's Windows park is undefined behaviour (see the tail loop in
/// streamAttempt). An OS sleep cannot be canceled, which changes nothing here: retry_abort is how a wait ends
/// early, and nothing cancels the Io tasks the swarm's minds call complete() from.
fn retryWait(wait_s: u64) bool {
    var left_ms: u64 = wait_s * (if (builtin.is_test) test_retry_ms_per_s else std.time.ms_per_s);
    while (left_ms > 0) {
        if (retry_abort) |f| if (f()) return false;
        const slice: u64 = @min(left_ms, 250);
        bu.sleepMs(slice);
        left_ms -= slice;
    }
    if (retry_abort) |f| if (f()) return false;
    return true;
}

test "retryPlan: a budgeted provider retries any error ten times in a row, a reply restores it, providers are separate, local and unarmed keep the transient ladder" {
    const saved_armed = retry_armed;
    const saved_n = retry_slots_n;
    defer {
        retry_armed = saved_armed;
        retry_slots_n = saved_n;
    }
    const auth = "HTTP 401: {\"result\":null,\"success\":false,\"errors\":[{\"code\":10000,\"message\":\"Authentication error\"}],\"messages\":[]}";
    const cf = "https://api.cloudflare.com/client/v4/accounts/abc/ai/v1";
    // unarmed: the three transient tries, and a request error is not retried at all
    disarmRetries();
    try std.testing.expect(retryPlan(cf, "m", 0, auth) == null);
    const t0 = retryPlan(cf, "m", 0, "HTTP 429: rate limited").?;
    try std.testing.expectEqual(@as(u64, 10), t0.wait_s);
    try std.testing.expectEqual(@as(u32, 3), t0.of);
    try std.testing.expectEqual(@as(u64, 30), retryPlan(cf, "m", 2, "HTTP 503: upstream").?.wait_s);
    try std.testing.expect(retryPlan(cf, "m", 3, "HTTP 503: upstream") == null);
    try std.testing.expectEqual(RETRY_MAX, retriesLeft(cf, "m"));
    // armed: the 401 is retried, ten times, climbing the ladder
    armRetries();
    var i: u32 = 0;
    while (i < RETRY_MAX) : (i += 1) {
        const p = retryPlan(cf, "m", 0, auth).?; // attempt 0 every time: the budget, not the call, decides
        try std.testing.expectEqual(RETRY_WAITS_S[i], p.wait_s);
        try std.testing.expectEqual(i + 1, p.n);
        try std.testing.expectEqual(RETRY_MAX, p.of);
        try std.testing.expectEqual(RETRY_MAX - i - 1, retriesLeft(cf, "m"));
    }
    try std.testing.expect(retryPlan(cf, "m", 0, auth) == null);
    try std.testing.expect(retryExhausted(cf, "m"));
    // another model on the same host has its own budget, untouched
    try std.testing.expectEqual(RETRY_MAX, retriesLeft(cf, "other"));
    try std.testing.expect(!retryExhausted(cf, "other"));
    try std.testing.expectEqual(@as(u64, 5), retryPlan(cf, "other", 0, "curl exit: (56)").?.wait_s);
    // a reply restores the spent provider
    noteProviderOk(cf, "m");
    try std.testing.expectEqual(RETRY_MAX, retriesLeft(cf, "m"));
    try std.testing.expect(!retryExhausted(cf, "m"));
    // a local endpoint never draws on the budget, armed or not
    try std.testing.expect(retryPlan("http://127.0.0.1:11434/v1", "m", 0, "connect refused") == null);
    try std.testing.expectEqual(@as(u64, 10), retryPlan("http://localhost:1234/v1", "m", 0, "local model call timed out").?.wait_s);
    try std.testing.expect(!retryExhausted("http://localhost:1234/v1", "m"));
    // a ninth provider takes the oldest slot; the eight others keep theirs
    var k: usize = 0;
    while (k < RETRY_SLOTS) : (k += 1) {
        var mb: [16]u8 = undefined;
        _ = retryPlan(cf, std.fmt.bufPrint(&mb, "m{d}", .{k}) catch unreachable, 0, auth);
    }
    try std.testing.expectEqual(RETRY_SLOTS, retry_slots_n);
    try std.testing.expectEqual(RETRY_MAX - 1, retriesLeft(cf, "m7"));
    try std.testing.expectEqual(RETRY_MAX - 1, retriesLeft(cf, "m1")); // still here (the eviction above took the oldest)
    try std.testing.expectEqual(RETRY_SLOTS, retry_slots_n);
    disarmRetries();
    try std.testing.expectEqual(@as(usize, 0), retry_slots_n);
}

test "retryWait: a Stop ends the wait at once, a clear hook sleeps it out" {
    const Hooks = struct {
        var stop: bool = false;
        fn abort() bool {
            return stop;
        }
    };
    const saved = retry_abort;
    defer retry_abort = saved;
    retry_abort = &Hooks.abort;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    Hooks.stop = true;
    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;
    try std.testing.expect(!retryWait(60));
    try std.testing.expect(std.Io.Timestamp.now(io, .real).nanoseconds - t0 < 5 * std.time.ns_per_s);
    Hooks.stop = false;
    try std.testing.expect(retryWait(0));
    retry_abort = null;
    try std.testing.expect(retryWait(0));
}

/// The body and status curl appended as "\n__VEILSTAT__<code>": the body's length and the code (0 if absent).
fn splitStat(content: []const u8) struct { body_len: usize, code: u16 } {
    const at = std.mem.lastIndexOf(u8, content, STREAM_STAT) orelse return .{ .body_len = content.len, .code = 0 };
    const digits = content[at + STREAM_STAT.len ..];
    var end: usize = 0;
    while (end < digits.len and std.ascii.isDigit(digits[end])) end += 1;
    if (end == 0) return .{ .body_len = content.len, .code = 0 };
    return .{ .body_len = at, .code = std.fmt.parseInt(u16, digits[0..end], 10) catch 0 };
}

/// The first line of an error, clipped, for a status frame.
fn shortErr(msg: []const u8) []const u8 {
    const nl = std.mem.indexOfAny(u8, msg, "\r\n") orelse msg.len;
    return msg[0..@min(nl, 72)];
}

/// The head of an error for a status frame: the HTTP status and the provider's own message when the body
/// carries one - "HTTP 401: Authentication error" for Cloudflare's envelope, whose 72 raw bytes end before
/// the message begins - else the first line, clipped.
fn errHead(buf: []u8, msg: []const u8) []const u8 {
    if (std.mem.startsWith(u8, msg, "HTTP ")) status: {
        const colon = std.mem.indexOfScalar(u8, msg, ':') orelse break :status;
        const body = msg[colon + 1 ..];
        const key = "\"message\":\"";
        const at = std.mem.indexOf(u8, body, key) orelse break :status;
        const val = body[at + key.len ..];
        const end = std.mem.indexOfScalar(u8, val, '"') orelse break :status;
        if (end == 0 or std.mem.indexOfScalar(u8, val[0..end], '\\') != null) break :status;
        return std.fmt.bufPrint(buf, "{s}: {s}", .{ msg[0..colon], val[0..@min(end, 96)] }) catch break :status;
    }
    return shortErr(msg);
}

test "errHead: a provider envelope's message is named, anything else is the first line" {
    var b: [160]u8 = undefined;
    try std.testing.expectEqualStrings("HTTP 401: Authentication error", errHead(&b, "HTTP 401: {\"result\":null,\"success\":false,\"errors\":[{\"code\":10000,\"message\":\"Authentication error\"}],\"messages\":[]}"));
    try std.testing.expectEqualStrings("HTTP 429: Too many requests", errHead(&b, "HTTP 429: {\"error\":{\"message\":\"Too many requests\",\"type\":\"rate\"}}"));
    try std.testing.expectEqualStrings("HTTP 503: upstream unavailable", errHead(&b, "HTTP 503: upstream unavailable\nsecond line"));
    try std.testing.expectEqualStrings("curl exit: (56) Recv failure", errHead(&b, "curl exit: (56) Recv failure"));
    try std.testing.expectEqualStrings("HTTP 500: {\"message\":\"\"}", errHead(&b, "HTTP 500: {\"message\":\"\"}")); // an empty message: the raw head
}

/// REASONING OFF FOR THE AUXILIARY CALLS - LEARNED, NEVER HARDCODED. A compaction note, a loop verdict, a
/// memory check are bounded distillation jobs; a model that reasons for minutes before writing one spends
/// the turn's wall clock and its output cap on thought nobody reads (C1: 67 compactions, 72% of model time;
/// a GLM conversation on 2026-09-03: 60-186 s per fold, the last cut at 8192). The knob that silences
/// reasoning is not universal - measured: deepseek-v4-flash reads `chat_template_kwargs.thinking=false` and
/// ignores everything else; glm-5.3-flash reads `enable_thinking=false` and ignores `thinking` and
/// `reasoning_effort`; OpenAI-style APIs take `reasoning_effort` and reject keys they do not know. So it is
/// LEARNED per model, the way the temperature rules are: once a model has been SEEN reasoning
/// (Quirk.reasons), each auxiliary call sends the next candidate; a reply that comes back without reasoning
/// confirms the knob (persisted); a reply with reasoning, or a rejection, moves to the next; after the last
/// one the model is left to reason (.none). A learned knob that stops working is dropped the same way, and
/// the drop is persisted WITH the trial index (Quirk.reason_off_trial), because a provider can change under a
/// learned knob: measured 2026-10-05/06, Workers AI glm-5.3-flash answered the byte-identical `template`
/// request silently for a month and then with reasoning on 68 of 68 calls - and with EMPTY content on nearly
/// every one, so every continuation state, search query and verdict that carried the knob came back blank.
/// The retirement used to be undone on the very save meant to persist it (see mergeQuirkLocked), so the dead
/// knob was sent 65 times in one day. To re-run the trials for a model (a provider that grew a knob), delete
/// its line from provider_quirks.jsonl. The answer, the plan, the survey and the verdict keep their reasoning.
///
/// THE REDUCING KNOB, a second lesson beside the silencer. The trials ask whether a knob SILENCES reasoning and
/// retire one whose reply still carries some, so a knob that only turns reasoning DOWN is lost to them: measured
/// 2026-10-14 (and 2026-10-08, see ReasoningEffort), Workers AI glm-5.3-flash cut a reflect call's reasoning from
/// ~2000 chars to 333 on `reasoning_effort: low`, the trial retired it because 333 is not 0, and once the last
/// candidate failed the model reasoned in full on every auxiliary call again. So a silencing trial whose reply reasons
/// at most a quarter (REASON_LESS_LEARN_DIV) of this model's BASELINE - Quirk.reason_bytes, how much an auxiliary
/// reply reasons when nothing asks it not to - is kept as the reducing knob (Quirk.reason_less, persisted) while the
/// silencing trial moves on; once every candidate failed to silence (.none) the reducing knob goes out on the
/// auxiliary calls instead of nothing, and it is dropped (persisted, and never resurrected by a store merge) only by
/// a reply whose reasoning grew back past half the baseline (REASON_LESS_KEEP_DIV), or by a rejection. The baseline
/// is an EWMA over knob-free auxiliary replies (noteReasonBytes), but it needs a first sample before the trials can
/// tell shortened from full, and a model is usually first seen reasoning in the answer (whose reasoning is the wrong
/// size to hold an auxiliary reply to) with every auxiliary call after that carrying a knob: so the first auxiliary
/// reply WITH reasoning seeds it, knob-free or under a knob that reply just proved does not silence. A seed taken
/// under a knob that shortened without silencing reads low, which only makes the quarter stricter and the half
/// quicker to drop - never a knob kept for a reduction it did not make - and it means the FIRST candidate cannot be
/// learned as the reducer for a model first seen reasoning in the answer; the measured case needed the second.
const ReasonOff = enum { unknown, template, effort, disabled, none };
const ReasonOffCandidate = struct { knob: ReasonOff, frag: []const u8 };
/// One trial each, in this order. `template` carries both chat-template keys at once: a Jinja template
/// reads the variable it knows and ignores the other (DeepSeek: thinking; GLM, Qwen: enable_thinking).
const REASON_OFF_CANDIDATES = [_]ReasonOffCandidate{
    .{ .knob = .template, .frag = ",\"chat_template_kwargs\":{\"thinking\":false,\"enable_thinking\":false}" },
    .{ .knob = .effort, .frag = ",\"reasoning_effort\":\"low\"" },
    .{ .knob = .disabled, .frag = ",\"thinking\":{\"type\":\"disabled\"}" },
};

fn reasonOffFrag(knob: ReasonOff) []const u8 {
    for (REASON_OFF_CANDIDATES) |c| if (c.knob == knob) return c.frag;
    return "";
}

fn reasonOffIndex(knob: ReasonOff) u8 {
    for (REASON_OFF_CANDIDATES, 0..) |c, k| if (c.knob == knob) return @intCast(k);
    return REASON_OFF_CANDIDATES.len;
}

/// The calls that keep their reasoning: the answer itself, the plan and the survey before it, and the verdict
/// that judges the answer (with reasoning off it echoed the answer instead of DONE - ledger run H, turn 12).
fn keepsReasoning(tag: []const u8) bool {
    return std.mem.eql(u8, tag, "chat") or std.mem.eql(u8, tag, "plan") or std.mem.eql(u8, tag, "recon") or std.mem.eql(u8, tag, "loop");
}

/// The engine sets this for ONE next call on this thread: the continuation after a reply was cut at the
/// output cap before it answered, which should come out of the context the model already holds.
pub threadlocal var think_off_once: bool = false;

/// `trial`: a silencing candidate on trial. `reduce`: the reducing knob (Quirk.reason_less), out only once every
/// candidate failed to silence, and judged by how much reasoning comes back, not by whether any does.
const ReasonOffPick = struct { frag: []const u8 = "", knob: ReasonOff = .unknown, trial: bool = false, reduce: bool = false };

/// What this call sends to silence reasoning, if anything: nothing for a call that keeps its reasoning or a
/// model never seen reasoning; the learned knob; the next candidate, on trial; or, once every candidate failed
/// to silence, the knob that was seen to shorten (the reducing knob).
fn reasonOffFor(io: std.Io, tag: []const u8, model: []const u8) ReasonOffPick {
    const once = think_off_once;
    think_off_once = false;
    if (keepsReasoning(tag) and !once) return .{};
    const q = quirkFor(io, model);
    if (!q.reasons) return .{};
    return switch (q.reason_off) {
        .unknown => blk: {
            if (q.reason_off_trial >= REASON_OFF_CANDIDATES.len) break :blk ReasonOffPick{};
            const c = REASON_OFF_CANDIDATES[q.reason_off_trial];
            break :blk ReasonOffPick{ .frag = c.frag, .knob = c.knob, .trial = true };
        },
        .none => if (q.reason_less != .unknown and q.reason_less != .none)
            ReasonOffPick{ .frag = reasonOffFrag(q.reason_less), .knob = q.reason_less, .reduce = true }
        else
            ReasonOffPick{},
        else => |k| ReasonOffPick{ .frag = reasonOffFrag(k), .knob = k, .trial = false },
    };
}

/// A silencing trial's reply that still reasons, at this fraction of the baseline or less, is the reducing lesson...
const REASON_LESS_LEARN_DIV: u32 = 4;
/// ...and the reducing knob holds while a reply's reasoning stays within this fraction of the baseline.
const REASON_LESS_KEEP_DIV: u32 = 2;

/// The reply to a call that carried `pick`, with `reasoning_bytes` of reasoning on it: a silent reply confirms a
/// trial; a reasoning reply or a rejection moves past the knob, on trial or learned - a trial reply shortened to a
/// quarter of the baseline or less first kept as the reducing knob, and the first reasoning reply under a silencer
/// seeding the baseline. The reducing knob itself holds through any reply within half the baseline (a silent one
/// included) and is dropped by one that is not, or by a rejection.
fn observeReasonOff(io: std.Io, model: []const u8, pick: ReasonOffPick, ok: bool, reasoning_bytes: usize) void {
    if (pick.knob == .unknown or model.len == 0) return;
    const h = std.hash.Wyhash.hash(0x9e37, model);
    quirk_mtx.lockUncancelable(io);
    defer quirk_mtx.unlock(io);
    const e = slotForLocked(model, h);
    if (pick.reduce) {
        // With no baseline to hold it to (a hand-edited file), a reply that came back is taken as it is.
        if (ok and (e.q.reason_bytes == 0 or reasoning_bytes <= e.q.reason_bytes / REASON_LESS_KEEP_DIV)) return;
        e.q.reason_less = .none; // the reasoning grew back, or the provider refused the knob: dropped, for good
        saveQuirksLocked(io);
        return;
    }
    if (ok and reasoning_bytes == 0) {
        if (pick.trial) {
            e.q.reason_off = pick.knob;
            saveQuirksLocked(io);
        }
        return; // confirmed, or the learned knob still works
    }
    // The reply reasoned under a knob meant to silence it. Before the knob is moved past: with no baseline yet, this
    // reply is the one that seeds it (see the doc above); with one, a TRIAL reply shortened to a quarter of it or
    // less is the reducing lesson - the first knob seen to shorten, kept once.
    var lesson = false;
    if (ok and e.q.reason_bytes == 0) {
        e.q.reason_bytes = reasonBytesEwma(0, reasoning_bytes);
        lesson = true;
    } else if (ok and pick.trial and e.q.reason_less == .unknown and reasoning_bytes <= e.q.reason_bytes / REASON_LESS_LEARN_DIV) {
        e.q.reason_less = pick.knob;
        lesson = true;
    }
    // Never backwards: a peer process may already have moved further down the list (its index arrives through
    // the store merge), and a dead knob this process re-sent must not pull the shared cursor back onto it.
    const next = @max(e.q.reason_off_trial, reasonOffIndex(pick.knob) + 1);
    e.q.reason_off_trial = next;
    e.q.reason_off = if (next >= REASON_OFF_CANDIDATES.len) .none else .unknown;
    // A persisted knob that stopped working is forgotten on disk too, a lesson is kept, and so is "every candidate
    // failed": without that a restart re-ran the last trial once before the reducing knob could go out.
    if (!pick.trial or lesson or e.q.reason_off == .none) saveQuirksLocked(io);
}

/// A failed call whose failure says NOTHING about the reasoning-off knob it carried: the credential (HTTP 401, 403),
/// the provider's clock or capacity (408, 429, any 5xx), the transport (every curl failure - its own timeout
/// included - and a local call that timed out, dropped or was refused), no uplink at all (net.MSG), or a request
/// that never left this process: a key curl's config cannot carry (KEY_STRAY_BYTE, KEY_CFG_TOO_LONG), a body that
/// could not be written, no memory, a turn stopped before it was sent (STOPPED). None of these reached the point
/// where a provider weighs a request's parameters, so the call may neither retire the knob (observeReasonOff) nor
/// buy a re-send without it. complete()'s retry ladder still resends the same body as for any failure; chat() and
/// chatTemp() have no ladder, so such a call now ends on its one request (and curl's own --retry of a hosted
/// 408/429/5xx), where the knob-free re-send used to buy it a second that was sent for the wrong reason.
///
/// Measured 2026-10-12: a raised call that ran ~236 s into the provider's own timeout counted as a rejection of its
/// knob, moved the model's trial from `template` to `effort` on no evidence about either, and bought a knob-free
/// re-send that started after the turn had been stopped. A rejection in the BODY - an HTTP 400 naming the
/// parameter, or an HTTP 200 carrying an error envelope (Kimi) - IS evidence and keeps that path: the knob moves on
/// and the call goes again without it. The texts are matched by the constants that produce them (postUrl's ERR_*),
/// so a reworded message moves both sides at once.
fn knobBlindFailure(err_text: []const u8) bool {
    if (std.mem.startsWith(u8, err_text, "HTTP ")) {
        const digits = err_text["HTTP ".len..];
        var end: usize = 0;
        while (end < digits.len and end < 3 and std.ascii.isDigit(digits[end])) end += 1;
        const code = std.fmt.parseInt(u16, digits[0..end], 10) catch return false;
        return code == 401 or code == 403 or code == 408 or code == 429 or (code >= 500 and code <= 599);
    }
    const blind = [_][]const u8{
        ERR_LOCAL_REFUSED, ERR_LOCAL_TIMED_OUT, ERR_LOCAL_DROPPED, ERR_CURL_NO_CONFIG, ERR_CURL_NO_SPAWN, ERR_CURL_NONZERO,
        ERR_WRITE_BODY,    ERR_OOM,             KEY_STRAY_BYTE,    KEY_CFG_TOO_LONG,   net.MSG,           STOPPED,
        ERR_CURL_BOUND,    ERR_CURL_OVERFLOW,
    };
    for (blind) |t| if (std.mem.eql(u8, err_text, t)) return true;
    return std.mem.startsWith(u8, err_text, ERR_CURL_EXIT);
}

test "knobBlindFailure: the credential, the provider's clock, the transport, the uplink and a request never sent say nothing about a knob; a body that rejects a parameter does" {
    const blind = [_][]const u8{
        "HTTP 401: {\"result\":null,\"success\":false,\"errors\":[{\"code\":10000,\"message\":\"Authentication error\"}],\"messages\":[]}",
        "HTTP 403: {\"errors\":[{\"message\":\"forbidden\"}]}",
        "HTTP 408: {\"errors\":[{\"message\":\"AiError: Request timeout\"}]}",
        "HTTP 429: {\"errors\":[{\"code\":3040,\"message\":\"rate limited\"}]}",
        "HTTP 500: internal error",
        "HTTP 503: upstream unavailable",
        ERR_CURL_EXIT ++ "curl: (28) Operation timed out after 240001 milliseconds with 0 bytes received",
        ERR_CURL_EXIT,
        ERR_CURL_NONZERO,
        ERR_CURL_NO_CONFIG,
        ERR_CURL_NO_SPAWN,
        ERR_CURL_BOUND,
        ERR_CURL_OVERFLOW,
        ERR_LOCAL_TIMED_OUT,
        ERR_LOCAL_DROPPED,
        ERR_LOCAL_REFUSED,
        ERR_WRITE_BODY,
        ERR_OOM,
        KEY_STRAY_BYTE,
        KEY_CFG_TOO_LONG,
        net.MSG,
        STOPPED,
    };
    for (blind) |t| if (!knobBlindFailure(t)) {
        std.debug.print("\nread as evidence about the knob: {s}\n", .{t});
        return error.TestUnexpectedResult;
    };
    const evidence = [_][]const u8{
        "HTTP 400: {\"error\":{\"message\":\"Unrecognized request argument supplied: chat_template_kwargs\"}}",
        "HTTP 422: {\"detail\":\"reasoning_effort: extra inputs are not permitted\"}",
        "provider error: Unrecognized request argument supplied: thinking",
        "provider error 5006: invalid parameter",
        "no choices in LLM response",
        "HTTP 4", // a clipped status is no status this list knows
    };
    for (evidence) |t| if (knobBlindFailure(t)) {
        std.debug.print("\nread as saying nothing about the knob: {s}\n", .{t});
        return error.TestUnexpectedResult;
    };
}

/// This model has been seen reasoning: the trials may begin, and the engine doubles its output cap.
fn noteReasons(io: std.Io, model: []const u8) void {
    if (model.len == 0) return;
    const h = std.hash.Wyhash.hash(0x9e37, model);
    quirk_mtx.lockUncancelable(io);
    defer quirk_mtx.unlock(io);
    const e = slotForLocked(model, h);
    if (e.q.reasons) return;
    e.q.reasons = true;
    saveQuirksLocked(io);
}

/// One auxiliary reply that carried no knob and no dial, with `bytes` of reasoning on it: a sample of how much this
/// model reasons when nothing asks it not to, the baseline the reducing knob is judged against (Quirk.reason_bytes).
/// The first sample is persisted as the lesson; later ones refine it in RAM and ride the next save.
fn noteReasonBytes(io: std.Io, model: []const u8, bytes: usize) void {
    if (model.len == 0 or bytes == 0) return;
    const h = std.hash.Wyhash.hash(0x9e37, model);
    quirk_mtx.lockUncancelable(io);
    defer quirk_mtx.unlock(io);
    const e = slotForLocked(model, h);
    const first = e.q.reason_bytes == 0;
    e.q.reason_bytes = reasonBytesEwma(e.q.reason_bytes, bytes);
    if (first) saveQuirksLocked(io);
}

/// The baseline weighs its past this many parts to one part of a new sample: one unusual reply moves it a quarter
/// of the way and never swings it.
const REASON_BYTES_EWMA_OLD: u64 = 3;

/// The baseline after one more sample: the sample itself when there was none (0 = unknown), else the weighted mean
/// above; a sample past u32 counts as u32's limit.
fn reasonBytesEwma(old: u32, sample: usize) u32 {
    const s: u32 = @intCast(@min(sample, std.math.maxInt(u32)));
    if (old == 0) return s;
    return @intCast((@as(u64, old) * REASON_BYTES_EWMA_OLD + s) / (REASON_BYTES_EWMA_OLD + 1));
}

pub fn modelReasons(io: std.Io, model: []const u8) bool {
    return quirkFor(io, model).reasons;
}

test "reasonOffFor / observeReasonOff: learned from a silent reply, dropped when reasoning returns, never sent to a model not seen reasoning" {
    const saved_tbl = quirk_tbl;
    defer quirk_tbl = saved_tbl;
    quirk_tbl = @splat(.{});
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const m = "test/reasoner";
    try std.testing.expectEqualStrings("", reasonOffFor(io, "compact", m).frag); // never seen reasoning: nothing
    noteReasons(io, m);
    try std.testing.expect(modelReasons(io, m));
    const p1 = reasonOffFor(io, "compact", m);
    try std.testing.expect(p1.trial and p1.knob == .template);
    observeReasonOff(io, m, p1, true, 2000); // reasoning came back: next candidate
    const p2 = reasonOffFor(io, "compact", m);
    try std.testing.expect(p2.trial and p2.knob == .effort);
    observeReasonOff(io, m, p2, true, 0); // silent: learned
    const p3 = reasonOffFor(io, "compact", m);
    try std.testing.expect(!p3.trial and p3.knob == .effort);
    try std.testing.expectEqualStrings(",\"reasoning_effort\":\"low\"", p3.frag);
    try std.testing.expectEqualStrings("", reasonOffFor(io, "chat", m).frag); // the answer keeps its reasoning
    try std.testing.expectEqualStrings("", reasonOffFor(io, "loop", m).frag);
    think_off_once = true;
    try std.testing.expect(reasonOffFor(io, "chat", m).knob == .effort); // the one-shot override applies the learned knob
    try std.testing.expect(!think_off_once);
    observeReasonOff(io, m, p3, false, 0); // rejected: forgotten, on to the next
    const p4 = reasonOffFor(io, "compact", m);
    try std.testing.expect(p4.trial and p4.knob == .disabled);
    observeReasonOff(io, m, p4, true, 2000); // the last candidate failed: the model is left to reason
    try std.testing.expectEqualStrings("", reasonOffFor(io, "compact", m).frag);
    try std.testing.expectEqualStrings("", reasonOffFor(io, "compact", "test/plain").frag);
}

test "a retired reasoning-off knob stays retired through the store merge, and a peer's further trial is believed" {
    // The 2026-10-06 shape: the file says `template` works, the provider changed under it, and the save that
    // should persist the retirement re-reads that same file first. Counterfactual: with the old gap-fill
    // (adopt any known knob into .unknown) the second pick below comes back `template`, learned, forever.
    const saved_tbl = quirk_tbl;
    defer quirk_tbl = saved_tbl;
    quirk_tbl = @splat(.{});
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const m = "test/retired";
    // boot: the file's lesson lands in the empty table
    quirk_mtx.lockUncancelable(io);
    mergeQuirkLocked(m, .{ .reasons = true, .reason_off = .template });
    quirk_mtx.unlock(io);
    const p1 = reasonOffFor(io, "compact", m);
    try std.testing.expect(!p1.trial and p1.knob == .template);
    observeReasonOff(io, m, p1, true, 2000); // the learned knob answered with reasoning: retired
    // the save re-reads the stale file row - it must NOT resurrect the knob
    quirk_mtx.lockUncancelable(io);
    mergeQuirkLocked(m, .{ .reasons = true, .reason_off = .template });
    quirk_mtx.unlock(io);
    const p2 = reasonOffFor(io, "compact", m);
    try std.testing.expect(p2.trial and p2.knob == .effort);
    // a peer that already moved further is believed: its cursor wins, and the candidate it passed is skipped
    quirk_mtx.lockUncancelable(io);
    mergeQuirkLocked(m, .{ .reasons = true, .reason_off = .unknown, .reason_off_trial = 2 });
    quirk_mtx.unlock(io);
    const p3 = reasonOffFor(io, "compact", m);
    try std.testing.expect(p3.trial and p3.knob == .disabled);
    // a peer that LEARNED a later knob hands it over...
    quirk_mtx.lockUncancelable(io);
    mergeQuirkLocked(m, .{ .reasons = true, .reason_off = .disabled, .reason_off_trial = 2 });
    quirk_mtx.unlock(io);
    const p4 = reasonOffFor(io, "compact", m);
    try std.testing.expect(!p4.trial and p4.knob == .disabled);
    // ...and a peer that retired THAT one drops it here as well, instead of this process re-sending it
    quirk_mtx.lockUncancelable(io);
    mergeQuirkLocked(m, .{ .reasons = true, .reason_off = .none, .reason_off_trial = 3 });
    quirk_mtx.unlock(io);
    try std.testing.expectEqualStrings("", reasonOffFor(io, "compact", m).frag);
    try std.testing.expect(quirkFor(io, m).reason_off == .none);
    // the wire record carries the cursor, with the default an old file lands on
    const gpa = std.testing.allocator;
    const rec = try std.json.parseFromSlice(QuirkRec, gpa, "{\"model\":\"x\",\"reason_off\":\"none\",\"reason_off_trial\":3}", .{ .ignore_unknown_fields = true });
    defer rec.deinit();
    try std.testing.expectEqual(@as(u8, 3), rec.value.reason_off_trial);
    try std.testing.expect(std.meta.stringToEnum(ReasonOff, rec.value.reason_off).? == .none);
    const old = try std.json.parseFromSlice(QuirkRec, gpa, "{\"model\":\"x\",\"reason_off\":\"template\"}", .{ .ignore_unknown_fields = true });
    defer old.deinit();
    try std.testing.expectEqual(@as(u8, 0), old.value.reason_off_trial);
}

test "the reducing knob: learned from a silencing trial's shortened reply, sent only once every silencer failed, dropped when the reasoning grows back or the provider refuses it, never sent to a model not seen reasoning" {
    const saved_tbl = quirk_tbl;
    defer {
        quirk_tbl = saved_tbl;
        think_off_once = false;
    }
    quirk_tbl = @splat(.{});
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const full: u32 = 2000; // what an auxiliary reply of this model reasons when nothing asks it not to
    const reduced: u32 = full / REASON_LESS_LEARN_DIV; // the most a reply may still reason and teach the lesson

    // The measured shape (Workers AI glm-5.3-flash, 2026-10-14): first seen reasoning in the answer, so no baseline when
    // the trials begin; `template` ignored, `reasoning_effort: low` shortening without silencing, `thinking: disabled`
    // ignored - and, before this lesson, a model left to reason in full on every auxiliary call.
    const m = "test/reducer";
    noteReasons(io, m);
    try std.testing.expectEqual(@as(u32, 0), quirkFor(io, m).reason_bytes);
    const p1 = reasonOffFor(io, "compact", m);
    try std.testing.expect(p1.trial and !p1.reduce and p1.knob == .template);
    observeReasonOff(io, m, p1, true, full); // ignored, in full: the reply seeds the baseline, and the trial moves on
    try std.testing.expectEqual(full, quirkFor(io, m).reason_bytes);
    try std.testing.expect(quirkFor(io, m).reason_less == .unknown);
    const p2 = reasonOffFor(io, "compact", m);
    try std.testing.expect(p2.trial and p2.knob == .effort);
    observeReasonOff(io, m, p2, true, reduced); // shortened to a quarter, not silent: the lesson, and the trial moves on
    const q2 = quirkFor(io, m);
    try std.testing.expect(q2.reason_less == .effort and q2.reason_off == .unknown and q2.reason_off_trial == 2);
    try std.testing.expectEqual(full, q2.reason_bytes); // a reply under a knob is no baseline sample
    const p3 = reasonOffFor(io, "compact", m);
    try std.testing.expect(p3.trial and !p3.reduce and p3.knob == .disabled); // a silencer still on trial goes first
    observeReasonOff(io, m, p3, true, full); // the last silencer failed...
    try std.testing.expect(quirkFor(io, m).reason_off == .none);
    const p4 = reasonOffFor(io, "compact", m); // ...so the reducing knob goes out: as itself, not on trial
    try std.testing.expect(p4.reduce and !p4.trial and p4.knob == .effort);
    try std.testing.expectEqualStrings(reasonOffFrag(.effort), p4.frag);
    try std.testing.expectEqualStrings(",\"reasoning_effort\":\"low\"", p4.frag);
    for ([_][]const u8{ "chat", "plan", "recon", "loop" }) |tag| try std.testing.expectEqualStrings("", reasonOffFor(io, tag, m).frag); // the answer keeps its reasoning
    think_off_once = true;
    try std.testing.expect(reasonOffFor(io, "chat", m).reduce); // the one-shot override applies it, as it would a silencer
    try std.testing.expect(!think_off_once);
    observeReasonOff(io, m, p4, true, full / REASON_LESS_KEEP_DIV); // within half the baseline: held
    try std.testing.expect(reasonOffFor(io, "compact", m).reduce);
    observeReasonOff(io, m, p4, true, 0); // silent: held
    try std.testing.expect(reasonOffFor(io, "compact", m).reduce);
    observeReasonOff(io, m, p4, true, full / REASON_LESS_KEEP_DIV + 1); // grown back past half: dropped, for good
    try std.testing.expectEqualStrings("", reasonOffFor(io, "compact", m).frag);
    const q4 = quirkFor(io, m);
    try std.testing.expect(q4.reason_less == .none and q4.reason_off == .none and q4.reasons);

    // A baseline known before the trials (seen reasoning on a knob-free auxiliary call): a trial shortened by less
    // than a quarter is no lesson, the first knob to shorten to a quarter is, and a later one does not replace it.
    const m2 = "test/reducer-measured";
    noteReasons(io, m2);
    noteReasonBytes(io, m2, full);
    try std.testing.expectEqual(full, quirkFor(io, m2).reason_bytes);
    observeReasonOff(io, m2, reasonOffFor(io, "compact", m2), true, reduced + 1); // `template`: not shortened enough
    try std.testing.expect(quirkFor(io, m2).reason_less == .unknown and quirkFor(io, m2).reason_off_trial == 1);
    observeReasonOff(io, m2, reasonOffFor(io, "compact", m2), true, reduced); // `effort`: the lesson
    try std.testing.expect(quirkFor(io, m2).reason_less == .effort);
    observeReasonOff(io, m2, reasonOffFor(io, "compact", m2), true, 1); // `disabled`: shorter still, but the lesson is taken
    const q5 = quirkFor(io, m2);
    try std.testing.expect(q5.reason_less == .effort and q5.reason_off == .none);
    try std.testing.expect(reasonOffFor(io, "compact", m2).knob == .effort);

    // The provider refusing the reducing knob drops it as well (the call site's strip-and-resend then goes without it,
    // as for a silencer).
    const m3 = "test/reducer-refused";
    quirk_mtx.lockUncancelable(io);
    mergeQuirkLocked(m3, .{ .reasons = true, .reason_off = .none, .reason_off_trial = REASON_OFF_CANDIDATES.len, .reason_less = .disabled, .reason_bytes = full });
    quirk_mtx.unlock(io);
    const p6 = reasonOffFor(io, "compact", m3);
    try std.testing.expect(p6.reduce and p6.knob == .disabled);
    observeReasonOff(io, m3, p6, false, 0);
    try std.testing.expectEqualStrings("", reasonOffFor(io, "compact", m3).frag);
    try std.testing.expect(quirkFor(io, m3).reason_less == .none);

    // Never to a model not seen reasoning, whatever the file says about it; and never beside a silencer, learned or
    // still on trial - the reducing knob is what remains once every silencer failed.
    quirk_mtx.lockUncancelable(io);
    mergeQuirkLocked("test/reducer-unseen", .{ .reason_off = .none, .reason_off_trial = REASON_OFF_CANDIDATES.len, .reason_less = .effort, .reason_bytes = full });
    mergeQuirkLocked("test/reducer-silenced", .{ .reasons = true, .reason_off = .template, .reason_less = .effort, .reason_bytes = full });
    mergeQuirkLocked("test/reducer-trialing", .{ .reasons = true, .reason_off = .unknown, .reason_off_trial = 1, .reason_less = .template, .reason_bytes = full });
    quirk_mtx.unlock(io);
    try std.testing.expectEqualStrings("", reasonOffFor(io, "compact", "test/reducer-unseen").frag);
    const silenced = reasonOffFor(io, "compact", "test/reducer-silenced");
    try std.testing.expect(!silenced.reduce and !silenced.trial and silenced.knob == .template);
    const trialing = reasonOffFor(io, "compact", "test/reducer-trialing");
    try std.testing.expect(trialing.trial and !trialing.reduce and trialing.knob == .effort);
}

test "the reducing knob and its baseline survive the store: on the wire, through a restart, and through a merge that never puts back a dropped knob nor loses this process's samples" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    const saved_store_len = quirk_store_len;
    defer {
        quirk_tbl = saved_tbl;
        quirk_store_len = saved_store_len;
    }
    quirk_tbl = @splat(.{});
    quirk_store_len = 0;

    // the baseline: the first sample as it is, then REASON_BYTES_EWMA_OLD parts old to one part new, a sample past
    // u32 clipped - and noteReasonBytes folds the same way
    try std.testing.expectEqual(@as(u32, 2000), reasonBytesEwma(0, 2000));
    try std.testing.expectEqual(@as(u32, @intCast((2000 * REASON_BYTES_EWMA_OLD + 1000) / (REASON_BYTES_EWMA_OLD + 1))), reasonBytesEwma(2000, 1000));
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), reasonBytesEwma(0, std.math.maxInt(usize)));
    noteReasonBytes(io, "test/reducer-ewma", 2000);
    noteReasonBytes(io, "test/reducer-ewma", 1000);
    try std.testing.expectEqual(reasonBytesEwma(2000, 1000), quirkFor(io, "test/reducer-ewma").reason_bytes);
    noteReasonBytes(io, "test/reducer-ewma", 0); // no reasoning is no sample
    try std.testing.expectEqual(reasonBytesEwma(2000, 1000), quirkFor(io, "test/reducer-ewma").reason_bytes);

    // the merge, row by row as a save's re-read hands them over
    const Merge = struct {
        fn row(io_: std.Io, model: []const u8, q: Quirk) void {
            quirk_mtx.lockUncancelable(io_);
            defer quirk_mtx.unlock(io_);
            mergeQuirkLocked(model, q);
        }
    };
    const m = "test/reducer-merge";
    Merge.row(io, m, .{ .reasons = true, .reason_less = .effort, .reason_bytes = 1500 }); // the file's lesson lands in the gap
    try std.testing.expect(quirkFor(io, m).reason_less == .effort and quirkFor(io, m).reason_bytes == 1500);
    Merge.row(io, m, .{ .reasons = true, .reason_less = .disabled, .reason_bytes = 3000 }); // a stale row: this process's lesson and samples stay
    try std.testing.expect(quirkFor(io, m).reason_less == .effort and quirkFor(io, m).reason_bytes == 1500);
    Merge.row(io, m, .{ .reasons = true, .reason_less = .none }); // a peer dropped it: dropped here too
    try std.testing.expect(quirkFor(io, m).reason_less == .none);
    Merge.row(io, m, .{ .reasons = true, .reason_less = .effort, .reason_bytes = 1500 }); // the 2026-10-06 shape in the reducer's terms: a row that still says `effort` does not put it back
    try std.testing.expect(quirkFor(io, m).reason_less == .none);

    // the wire record: both fields, and the defaults an old row lands on
    const rec = try std.json.parseFromSlice(QuirkRec, gpa, "{\"model\":\"x\",\"reason_off\":\"none\",\"reason_off_trial\":3,\"reason_less\":\"effort\",\"reason_bytes\":1234}", .{ .ignore_unknown_fields = true });
    defer rec.deinit();
    try std.testing.expect(std.meta.stringToEnum(ReasonOff, rec.value.reason_less).? == .effort);
    try std.testing.expectEqual(@as(u32, 1234), rec.value.reason_bytes);
    const old = try std.json.parseFromSlice(QuirkRec, gpa, "{\"model\":\"x\",\"reason_off\":\"none\",\"reason_off_trial\":3}", .{ .ignore_unknown_fields = true });
    defer old.deinit();
    try std.testing.expectEqualStrings("unknown", old.value.reason_less);
    try std.testing.expectEqual(@as(u32, 0), old.value.reason_bytes);

    // a restart: the lesson the trials taught comes back from the file, with "every silencer failed", so the first
    // auxiliary pick after boot is the reducing knob and no trial is re-run; a drop survives a restart the same way
    const root = "zig-llm-reducer-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    quirk_tbl = @splat(.{});
    initQuirkStore(io, root);
    const r = "test/reducer-restart";
    noteReasons(io, r);
    noteReasonBytes(io, r, 2000);
    observeReasonOff(io, r, reasonOffFor(io, "compact", r), true, 2000); // `template`: ignored
    observeReasonOff(io, r, reasonOffFor(io, "compact", r), true, 2000 / REASON_LESS_LEARN_DIV); // `effort`: shortened
    try std.testing.expect(quirkFor(io, r).reason_less == .effort);
    {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, root ++ "/" ++ QUIRK_STORE_BASENAME, gpa, .limited(64 << 10));
        defer gpa.free(raw);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"reason_less\":\"effort\"") != null); // written at the lesson, before the trials end
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"reason_bytes\":2000") != null);
    }
    observeReasonOff(io, r, reasonOffFor(io, "compact", r), true, 2000); // `disabled`: ignored, every silencer failed
    quirk_tbl = @splat(.{});
    initQuirkStore(io, root);
    const q = quirkFor(io, r);
    try std.testing.expect(q.reasons and q.reason_off == .none and q.reason_off_trial == REASON_OFF_CANDIDATES.len and q.reason_less == .effort and q.reason_bytes == 2000);
    const after = reasonOffFor(io, "compact", r);
    try std.testing.expect(after.reduce and after.knob == .effort);
    observeReasonOff(io, r, after, true, 2000); // grown back: dropped
    quirk_tbl = @splat(.{});
    initQuirkStore(io, root);
    try std.testing.expect(quirkFor(io, r).reason_less == .none);
    try std.testing.expectEqualStrings("", reasonOffFor(io, "compact", r).frag);
}

/// THE OPERATOR'S REASONING-EFFORT DIAL: HOW HARD A MODEL THINKS, NOT WHETHER. The reasoning-off trials above ask one
/// question per model - is there a knob that SILENCES its reasoning - and retire any knob whose reply still carries
/// some. A provider can have a knob that only turns reasoning DOWN: Workers AI documents `reasoning_effort` low | high
/// | max for @cf/zai-org/glm-5.3, default max ("reasoning cannot be disabled"; none/minimal/medium/xhigh alias to max).
/// Measured on glm-5.3-flash (2026-10-08): `low` took a search-query call from 2229 reasoning chars / 12.9 s to 0 /
/// 1.1 s, a plan recheck from 1698 / 11.8 s to 0 / 1.5 s, a reflect call from ~2000 / 7.9 s to 333 / 4.7 s - and the
/// trials retired it, because 333 is not 0. The calls that keep their reasoning (chat, plan, recon, loop) never send
/// an effort at all: in the SWE-bench baseline every coding step ran at the provider's max, ~49 tok/s, 60-145 s a
/// productive step, and steps cut at the 240 s deadline.
///
/// So the operator may set one: NL_REASONING_EFFORT = low | high | max (any case, trimmed) pins a level; off | none |
/// 0 | false turns the dial off (every request byte-identical to one built before the dial existed); unset, empty or
/// anything else is AUTO, the default (below). It is read by the engine per turn and armed on the turn's thread
/// (armReasoningEffort). An armed call sends
/// `,"reasoning_effort":"<v>"` when ALL of these hold (effortPick): the endpoint is hosted (a local server has no such
/// parameter to honour; isLocal is the line every hosted-only rule here draws), the model has been SEEN reasoning
/// (Quirk.reasons, the observation that starts the trials: a model never seen reasoning gets the bytes it always got),
/// no reasoning-off knob goes out on the call (a trial or learned knob is the stronger claim on the same reasoning, and
/// the `effort` knob IS this key: two of them would be a body a provider may refuse or read either way), and the
/// provider has not refused the dial for this model in this process (effortRefused). Unarmed, a request is
/// byte-identical to one built before the dial existed: nothing is read and no lock is taken.
///
/// A pinned level is NOT learned and never persisted: observeReasonOff never sees it, provider_quirks.jsonl never holds
/// it, and nothing about any model's reasoning is inferred from the replies it brings. The one thing kept is a refusal,
/// in RAM.
///
/// AUTO: THE ENGINE'S OWN SETTING WHEN THE OPERATOR HAS NONE, learned like the knobs above from what the model did, not
/// from its name or a catalog. Auto sends nothing until a model's reasoning has OVERRUN the engine's bounds
/// (Quirk.reasoning_overruns): a call at or above the reasoning floor (REASONING_MIN_TOKENS, which effTokens already
/// grants a model learned to starve) that ended cut - at the output limit (finish_reason "length") or without an end at
/// all (a stream the deadline closed) - with reasoning and no answer: no content, no tool call. From then on auto sends
/// `low`, the one level every provider that documents the key reads as "less", wherever the pick allows. Measured on the
/// 2026-10-14 held-out run (@cf/zai-org/glm-5.3 on Workers AI, whose default effort is max, ENGINE DEFAULTS): the plan
/// pass reasoned to the 8192-token limit in 10 of 10 tasks (109-149 s each), the survey in 3, seven coding calls ran to
/// the 240 s deadline thinking, the first tool ran at a median of 250 s, and 0 of 10 tasks were resolved; the same
/// engine with the dial pinned at low had no cut, its first tool at 2-62 s, and 7 of 10 resolved. A model whose reasoning
/// fits the bounds never gets the dial from auto: a provider default that answers in time is left alone. The lesson is
/// persisted with the model's other quirks (provider_quirks.jsonl) and never unlearned by itself: a pinned level or
/// `off` overrides it, and deleting the model's line re-runs the observation. A thread no turn armed (a swarm worker)
/// stays at `.off` and sends nothing, auto or not.
///
/// NESTING. armReasoningEffort returns the value it replaced and restoreReasoningEffort puts it back, so a turn nested
/// on its parent's thread (spawnTurn's inline fallback, when no thread can be spawned) runs on its own reading of the
/// env and hands the parent's dial back when it ends: the parent neither inherits a nested turn's setting nor loses its
/// own. The retry budget beside it does not do this (a nested turn's disarm leaves the parent unarmed for the rest of
/// its turn - see KeySwap); the dial has no per-turn state to forget, so restoring it costs nothing. A thread no turn
/// armed (a swarm worker) never sends it.
pub const ReasoningEffort = enum { off, auto, low, high, max };

/// The dial's setting from an env value: low | high | max in any case, surrounding whitespace trimmed, pins that level;
/// off | none | 0 | false (any case) turns the dial off; anything else - unset, empty, a typo, a level some provider
/// aliases (medium, xhigh) - is AUTO, the default, never a guess at which level was meant and never a silent "off".
pub fn parseReasoningEffort(v: ?[]const u8) ReasoningEffort {
    const t = std.mem.trim(u8, v orelse return .auto, " \t\r\n");
    inline for (.{ ReasoningEffort.low, ReasoningEffort.high, ReasoningEffort.max }) |e| {
        if (std.ascii.eqlIgnoreCase(t, @tagName(e))) return e;
    }
    inline for (.{ "off", "none", "0", "false" }) |w| {
        if (std.ascii.eqlIgnoreCase(t, w)) return .off;
    }
    return .auto;
}

/// The key the dial sends, as the provider documents it - and what a provider that refuses the dial names in its
/// rejection (effortSuspect).
const EFFORT_KEY = "reasoning_effort";

/// The bytes the dial splices into a request body, spelled as the provider documents them.
fn effortFrag(e: ReasoningEffort) []const u8 {
    return switch (e) {
        .off, .auto => "", // auto spells itself as the level it resolves to (effortPick), never as "auto"
        .low => ",\"" ++ EFFORT_KEY ++ "\":\"low\"",
        .high => ",\"" ++ EFFORT_KEY ++ "\":\"high\"",
        .max => ",\"" ++ EFFORT_KEY ++ "\":\"max\"",
    };
}

/// The dial armed on this thread: set by the engine for one turn, .off everywhere else.
threadlocal var effort_dial: ReasoningEffort = .off;

/// Arm the dial for the turn on this thread; returns the setting it replaced, for restoreReasoningEffort (NESTING).
pub fn armReasoningEffort(e: ReasoningEffort) ReasoningEffort {
    const prev = effort_dial;
    effort_dial = e;
    return prev;
}

/// Put back what armReasoningEffort replaced, at the turn's exit (every path: the engine defers it).
pub fn restoreReasoningEffort(prev: ReasoningEffort) void {
    effort_dial = prev;
}

/// MODELS WHOSE PROVIDER REFUSED THE DIAL, this process only. A call carrying the dial that fails in a way that can be
/// about the dial (effortSuspect) goes once more without it (effortResend), and when THAT is answered the dial was the
/// difference: the model is noted here, once, with a warning, and its later calls skip the dial instead of each paying
/// a rejected request first. A re-send that fails as well proves nothing about the dial, so nothing is noted and the
/// next call tries it again. RAM only, on purpose: a provider that grows the parameter is believed again after a
/// restart, and an operator's setting never becomes a persisted lesson. Keyed on the model, as the quirk table is; a
/// ring of EFFORT_REFUSED_MAX, the oldest going first.
const EFFORT_REFUSED_MAX = 32;
var effort_refused: [EFFORT_REFUSED_MAX]u64 = @splat(0);
var effort_refused_next: usize = 0;
var effort_mtx: std.Io.Mutex = .init;

/// Never 0, which marks an empty slot.
fn effortModelId(model: []const u8) u64 {
    return std.hash.Wyhash.hash(0x6566_666f_7274, model) | 1;
}

fn effortRefused(io: std.Io, model: []const u8) bool {
    const id = effortModelId(model);
    effort_mtx.lockUncancelable(io);
    defer effort_mtx.unlock(io);
    for (effort_refused) |h| if (h == id) return true;
    return false;
}

/// Note that `model`'s provider refused the dial (see EFFORT_REFUSED_MAX); warns the first time only.
fn noteEffortRefused(io: std.Io, tag: []const u8, model: []const u8, frag: []const u8) void {
    const id = effortModelId(model);
    {
        effort_mtx.lockUncancelable(io);
        defer effort_mtx.unlock(io);
        for (effort_refused) |h| if (h == id) return;
        effort_refused[effort_refused_next] = id;
        effort_refused_next = (effort_refused_next + 1) % EFFORT_REFUSED_MAX;
    }
    std.log.warn("llm[{s}/{s}] the provider refused the reasoning-effort dial ({s}) and answered without it: this model is called without the dial for the rest of this process", .{ tag, model, std.mem.trimStart(u8, frag, ",") });
}

/// Whether this process has seen `model`'s provider refuse the dial (effortRefused): its calls go without it. For the
/// engine's per-turn line, so a run log never reads "armed" alone for a turn whose calls all go at the provider default.
pub fn reasoningEffortRefused(io: std.Io, model: []const u8) bool {
    return effortRefused(io, model);
}

/// Whether a failed call that carried the dial may have failed BECAUSE of it - the failures that buy the re-send
/// without it, and, when that re-send is answered, the note that the model refuses it for the rest of the process.
///  - Never a failure that did not reach the point where a provider weighs a parameter (knobBlindFailure).
///  - Always a rejection that NAMES the key the dial sent (EFFORT_KEY), whatever else it says: "Unrecognized request
///    argument supplied: reasoning_effort", and just as much a Google-style "Invalid JSON payload received. Unknown
///    name \"reasoning_effort\": Cannot find field.", which isMalformedBodyError's "invalid json" also matches - read
///    as a broken body, the dial was never taken off, nor the model noted, and on an armed turn every call to that
///    model spent its provider's whole retry budget resending it.
///  - Short of that, never a failure this module already counts as a provider hiccup (isTransientLlmError: an HTTP 200
///    with an empty `choices`, a torn body, a 200 envelope saying "too many requests" or "could not route"): one such
///    flake on a dial call, answered on the re-send, noted a model that honours the dial as refusing it, and every
///    later call to it ran at the provider's default for the rest of the process - the very setting a run with the
///    dial is measuring away from - with one warning to show for it. Those go to the retry ladder with the dial on,
///    as with the dial off.
///  - Nor a body the provider could not parse at all (isMalformedBodyError): complete()'s heal repairs that body, the
///    dial kept.
fn effortSuspect(err_text: []const u8) bool {
    if (knobBlindFailure(err_text)) return false;
    if (std.mem.indexOf(u8, err_text, EFFORT_KEY) != null) return true;
    return !isTransientLlmError(err_text) and !isMalformedBodyError(err_text);
}

/// THE DIAL'S RE-SEND, the knob's strip-and-resend in the dial's terms (chatTemp, complete). When `step` failed in a
/// way that may be about the dial (effortSuspect) and no Stop is in (stopRequested: a Stop never re-sends), `body` goes
/// once more with `effort_frag` taken out, into `step`; when that is ANSWERED the model is noted as refusing the dial
/// (noteEffortRefused). Returns the body it sent, caller-owned, so the rest of the call keeps sending it; null when
/// nothing went out. Never a knob verdict: observeReasonOff never sees the dial.
fn effortResend(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key: []const u8, model: []const u8, body: []const u8, effort_frag: []const u8, budget_tokens: u32, step: *Step) ?[]u8 {
    if (effort_frag.len == 0 or step.ok or !effortSuspect(step.content) or stopRequested()) return null;
    const bare = std.mem.replaceOwned(u8, gpa, body, effort_frag, "") catch return null;
    step.deinit(gpa);
    step.* = completeBody(gpa, io, run_dir, tag, base_url, key, model, bare, budget_tokens);
    if (step.ok) noteEffortRefused(io, tag, model, effort_frag);
    return bare;
}

test "effortSuspect: a rejection that names the dial is evidence whatever it says; a knob-blind failure, a provider hiccup or an unparsable body is not" {
    const suspect = [_][]const u8{
        "HTTP 400: {\"error\":{\"message\":\"Unrecognized request argument supplied: reasoning_effort\",\"type\":\"invalid_request_error\"}}",
        "HTTP 422: {\"detail\":\"reasoning_effort: extra inputs are not permitted\"}",
        // Google's unknown-field wording: isMalformedBodyError reads it as a broken body, the key named says otherwise
        "HTTP 400: {\"error\":{\"code\":400,\"message\":\"Invalid JSON payload received. Unknown name \\\"reasoning_effort\\\": Cannot find field.\",\"status\":\"INVALID_ARGUMENT\"}}",
        // a rejection that does not name it, in the body of a 400 or a 200 envelope, may still be about it
        "HTTP 400: {\"errors\":[{\"code\":5006,\"message\":\"AiError: Bad input: must NOT have additional properties\"}]}",
        "provider error 5006: invalid parameter",
        "provider error: Unrecognized request argument supplied: reasoning_effort",
    };
    for (suspect) |t| {
        if (!effortSuspect(t)) {
            std.debug.print("\nnot read as a possible refusal of the dial: {s}\n", .{t});
            return error.TestUnexpectedResult;
        }
    }
    const not_suspect = [_][]const u8{
        // knob-blind: the credential, the provider's clock or capacity, the transport, a Stop - even naming the key
        "HTTP 401: {\"result\":null,\"success\":false,\"errors\":[{\"code\":10000,\"message\":\"Authentication error\"}],\"messages\":[]}",
        "HTTP 429: {\"errors\":[{\"code\":3040,\"message\":\"rate limited\"}]}",
        "HTTP 503: upstream unavailable while reading reasoning_effort",
        ERR_CURL_EXIT ++ "curl: (28) Operation timed out after 240001 milliseconds with 0 bytes received",
        STOPPED,
        // provider hiccups the ladder retries (isTransientLlmError): an HTTP 200 with nothing in it, a torn body, a 200
        // envelope about capacity or routing
        "no choices in LLM response",
        "bad LLM response: {\"choices\":[{\"message\":{\"content\":\"half an ans",
        "provider error 3040: Too many requests",
        "provider error 4002: AiError: could not route request",
        // a body the provider could not parse (the heal's, dial kept)
        "HTTP 400: {\"error\":{\"message\":\"Failed to parse the request body as JSON: messages[7].?: expected `,` or `}`\"}}",
    };
    for (not_suspect) |t| {
        if (effortSuspect(t)) {
            std.debug.print("\nread as a possible refusal of the dial: {s}\n", .{t});
            return error.TestUnexpectedResult;
        }
    }
    // each half of the predicate holds on its own: the hiccups and the unparsable body ARE evidence about a knob
    // (knobBlindFailure says no to them), so only effortSuspect's own exclusions keep them out
    for ([_][]const u8{ "no choices in LLM response", "provider error 3040: Too many requests", not_suspect[not_suspect.len - 1] }) |t| try std.testing.expect(!knobBlindFailure(t));
    try std.testing.expect(isMalformedBodyError(suspect[2])); // the Google wording: the name is what lets it through
}

/// What the dial adds to a call, from the facts that decide it (see ReasoningEffort). Pure - tested. `overruns` is the
/// model's learned Quirk.reasoning_overruns, read by `.auto` alone: `low` once the model's reasoning has overrun a call's
/// bounds, nothing before; a pinned level sends itself whatever the model did.
fn effortPick(e: ReasoningEffort, local: bool, reasons: bool, knob_out: bool, refused: bool, overruns: bool) []const u8 {
    if (e == .off or local or !reasons or knob_out or refused) return "";
    if (e == .auto) return if (overruns) effortFrag(.low) else "";
    return effortFrag(e);
}

/// What the dial adds to this call on this thread: "" unless armed, else effortPick over this endpoint, this model and
/// `knob_frag`, the reasoning-off fragment the call already carries (reasonOffFor's pick).
fn effortFor(io: std.Io, base_url: []const u8, model: []const u8, knob_frag: []const u8) []const u8 {
    const e = effort_dial;
    if (e == .off) return ""; // the byte-identical path: no quirk read, no lock
    const q = quirkFor(io, model);
    if (e == .auto and !q.reasoning_overruns) return ""; // auto before any overrun: the bytes the model always got
    return effortPick(e, isLocal(base_url), q.reasons, knob_frag.len > 0, effortRefused(io, model), q.reasoning_overruns);
}

test "the reasoning-effort dial: auto unless pinned or turned off, spelled as documented, sent only to a hosted model seen reasoning, never beside a reasoning-off knob; auto sends low only to a model whose reasoning overran a call's bounds" {
    const t = std.testing;
    // ---- the env value: three levels in any case, trimmed, pin; four words turn it off; anything else is auto ----
    try t.expect(parseReasoningEffort(null) == .auto);
    for ([_][]const u8{ "", "   ", "medium", "minimal", "xhigh", "1", "on", "true", "lowest", "lo w", "max!", "\"low\"", "auto" }) |v| {
        if (parseReasoningEffort(v) != .auto) {
            std.debug.print("\nNL_REASONING_EFFORT={s} read as {s}\n", .{ v, @tagName(parseReasoningEffort(v)) });
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "off", "OFF", " none\n", "0", "false", "False" }) |v| {
        if (parseReasoningEffort(v) != .off) {
            std.debug.print("\nNL_REASONING_EFFORT={s} read as {s}\n", .{ v, @tagName(parseReasoningEffort(v)) });
            return error.TestUnexpectedResult;
        }
    }
    try t.expect(parseReasoningEffort("low") == .low);
    try t.expect(parseReasoningEffort(" HIGH\r\n") == .high);
    try t.expect(parseReasoningEffort("Max") == .max);
    // ---- each level spelled exactly, and a real parser reads the key and the value back out of a body ----
    try t.expectEqualStrings(",\"reasoning_effort\":\"low\"", effortFrag(.low));
    try t.expectEqualStrings(",\"reasoning_effort\":\"high\"", effortFrag(.high));
    try t.expectEqualStrings(",\"reasoning_effort\":\"max\"", effortFrag(.max));
    try t.expectEqualStrings("", effortFrag(.off));
    try t.expectEqualStrings("", effortFrag(.auto)); // never a level of its own on the wire
    inline for (.{ ReasoningEffort.low, ReasoningEffort.high, ReasoningEffort.max }) |e| {
        const body = "{\"model\":\"m\"" ++ comptime effortFrag(e) ++ ",\"max_tokens\":64}";
        const parsed = try std.json.parseFromSlice(struct { reasoning_effort: []const u8 }, t.allocator, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try t.expectEqualStrings(@tagName(e), parsed.value.reasoning_effort);
    }
    // ---- the pure pick: every gate on its own ----
    try t.expectEqualStrings(effortFrag(.high), effortPick(.high, false, true, false, false, false));
    try t.expectEqualStrings("", effortPick(.off, false, true, false, false, false)); // unarmed
    try t.expectEqualStrings("", effortPick(.high, true, true, false, false, false)); // a local endpoint
    try t.expectEqualStrings("", effortPick(.high, false, false, false, false, false)); // a model never seen reasoning
    try t.expectEqualStrings("", effortPick(.high, false, true, true, false, false)); // a reasoning-off knob goes out
    try t.expectEqualStrings("", effortPick(.high, false, true, false, true, false)); // the provider refused it here
    // auto: nothing until the model's reasoning overran a call's bounds, then low, behind every gate above
    try t.expectEqualStrings("", effortPick(.auto, false, true, false, false, false));
    try t.expectEqualStrings(effortFrag(.low), effortPick(.auto, false, true, false, false, true));
    try t.expectEqualStrings("", effortPick(.auto, true, true, false, false, true)); // local
    try t.expectEqualStrings("", effortPick(.auto, false, false, false, false, true)); // never seen reasoning (the lesson sets it; the pick still asks)
    try t.expectEqualStrings("", effortPick(.auto, false, true, true, false, true)); // a knob goes out
    try t.expectEqualStrings("", effortPick(.auto, false, true, false, true, true)); // refused
    // a pinned level ignores the lesson either way: it sends itself, and off sends nothing
    try t.expectEqualStrings(effortFrag(.max), effortPick(.max, false, true, false, false, true));
    try t.expectEqualStrings(effortFrag(.high), effortPick(.high, false, true, false, false, false));
    try t.expectEqualStrings("", effortPick(.off, false, true, false, false, true));

    // ---- through the pair every call site runs (reasonOffFor, then effortFor), on the real quirk table ----
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    const saved_dial = effort_dial;
    const saved_refused = effort_refused;
    const saved_next = effort_refused_next;
    defer {
        quirk_tbl = saved_tbl;
        effort_dial = saved_dial;
        effort_refused = saved_refused;
        effort_refused_next = saved_next;
        think_off_once = false;
    }
    quirk_tbl = @splat(.{});
    effort_refused = @splat(0);
    effort_refused_next = 0;
    const hosted = "https://api.example.com/v1";
    const m = "test/effort-dial";
    const outer = armReasoningEffort(.high);
    try t.expect(outer == saved_dial);
    try t.expectEqualStrings("", effortFor(io, hosted, m, reasonOffFor(io, "chat", m).frag)); // never seen reasoning
    noteReasons(io, m);
    // the answer keeps its reasoning, so no knob goes out: the dial does
    const chat_pick = reasonOffFor(io, "chat", m);
    try t.expectEqualStrings("", chat_pick.frag);
    try t.expectEqualStrings(effortFrag(.high), effortFor(io, hosted, m, chat_pick.frag));
    // an auxiliary call carries the knob on trial: only the knob
    const trial = reasonOffFor(io, "compact", m);
    try t.expect(trial.trial and trial.knob == .template);
    try t.expectEqualStrings("", effortFor(io, hosted, m, trial.frag));
    // a LEARNED knob - `effort`, the very key the dial sends - goes alone too
    observeReasonOff(io, m, trial, true, 2000); // reasoning came back: on to `effort`
    observeReasonOff(io, m, reasonOffFor(io, "compact", m), true, 0); // silent: learned
    const learned = reasonOffFor(io, "compact", m);
    try t.expect(!learned.trial and learned.knob == .effort);
    try t.expectEqualStrings("", effortFor(io, hosted, m, learned.frag));
    // ...and so does the one-shot override that puts the learned knob on an answer
    think_off_once = true;
    const once = reasonOffFor(io, "chat", m);
    try t.expect(once.knob == .effort);
    try t.expectEqualStrings("", effortFor(io, hosted, m, once.frag));
    // every knob retired (.none): the auxiliary call carries none, so the dial goes
    observeReasonOff(io, m, learned, true, 2000);
    observeReasonOff(io, m, reasonOffFor(io, "compact", m), true, 2000);
    try t.expect(quirkFor(io, m).reason_off == .none);
    try t.expectEqualStrings(effortFrag(.high), effortFor(io, hosted, m, reasonOffFor(io, "compact", m).frag));
    // a local endpoint: nothing, armed or not
    try t.expectEqualStrings("", effortFor(io, "http://127.0.0.1:11434/v1", m, ""));
    // refused for this model: nothing for it, and another model seen reasoning is untouched
    noteEffortRefused(io, "chat", m, effortFrag(.high));
    try t.expectEqualStrings("", effortFor(io, hosted, m, ""));
    noteReasons(io, "test/effort-other");
    try t.expectEqualStrings(effortFrag(.high), effortFor(io, hosted, "test/effort-other", ""));
    // AUTO, the default when the operator set nothing: the bytes the model always got until its reasoning has overrun
    // a call's bounds (learnReasoningOverrun), then low; local and refused stay without it; a pinned level ignores it
    const auto_prev = armReasoningEffort(.auto);
    try t.expect(auto_prev == .high);
    try t.expectEqualStrings("", effortFor(io, hosted, "test/effort-other", ""));
    learnReasoningOverrun(io, "test/effort-other");
    try t.expectEqualStrings(effortFrag(.low), effortFor(io, hosted, "test/effort-other", ""));
    try t.expectEqualStrings("", effortFor(io, "http://127.0.0.1:11434/v1", "test/effort-other", ""));
    learnReasoningOverrun(io, m); // the model whose provider refused the dial: still nothing
    try t.expectEqualStrings("", effortFor(io, hosted, m, ""));
    // ...and a model never seen before learns both facts from the one observation: the pick needs `reasons` too
    learnReasoningOverrun(io, "test/effort-fresh");
    try t.expect(quirkFor(io, "test/effort-fresh").reasons);
    try t.expectEqualStrings(effortFrag(.low), effortFor(io, hosted, "test/effort-fresh", ""));
    restoreReasoningEffort(auto_prev);
    try t.expectEqualStrings(effortFrag(.high), effortFor(io, hosted, "test/effort-other", "")); // pinned high: high
    // NESTING: a turn nested on this thread arms its own reading and hands this one back when it ends
    const inner = armReasoningEffort(.low);
    try t.expect(inner == .high);
    try t.expectEqualStrings(effortFrag(.low), effortFor(io, hosted, "test/effort-other", ""));
    restoreReasoningEffort(inner);
    try t.expectEqualStrings(effortFrag(.high), effortFor(io, hosted, "test/effort-other", ""));
    const off_inner = armReasoningEffort(.off); // a nested turn whose env says off sends nothing...
    try t.expectEqualStrings("", effortFor(io, hosted, "test/effort-other", ""));
    restoreReasoningEffort(off_inner); // ...and does not switch the parent's off
    try t.expectEqualStrings(effortFrag(.high), effortFor(io, hosted, "test/effort-other", ""));
    // the turn's exit: unarmed, nothing
    restoreReasoningEffort(outer);
    try t.expectEqualStrings("", effortFor(io, hosted, "test/effort-other", ""));
    // the dial left no trace in the learned quirks: nothing it did moved the knob state
    try t.expect(quirkFor(io, "test/effort-other").reason_off == .unknown and quirkFor(io, "test/effort-other").reason_off_trial == 0);
}

test "splitStat: the status suffix is peeled off the body, and a body without one is whole" {
    const a = splitStat("{\"choices\":[]}\n__VEILSTAT__429");
    try std.testing.expectEqual(@as(u16, 429), a.code);
    try std.testing.expectEqual(@as(usize, 14), a.body_len);
    const b = splitStat("{\"choices\":[]}");
    try std.testing.expectEqual(@as(u16, 0), b.code);
    try std.testing.expectEqual(@as(usize, 14), b.body_len);
    const c = splitStat("\n__VEILSTAT__200");
    try std.testing.expectEqual(@as(u16, 200), c.code);
    try std.testing.expectEqual(@as(usize, 0), c.body_len);
}

/// PROCESS-WIDE TOKEN METER. The provider reports exact prompt/completion token counts in every response's
/// `usage` block; we fold them in at the single call choke-point (completeBody) for REAL per-round/run cost.
/// Atomic because minds call concurrently. One worker = one swarm = one process.
pub var tokens_in: std.atomic.Value(u64) = .init(0);
pub var tokens_out: std.atomic.Value(u64) = .init(0);
pub var tokens_in_free: std.atomic.Value(u64) = .init(0);
pub var tokens_out_free: std.atomic.Value(u64) = .init(0);
pub var calls_made: std.atomic.Value(u64) = .init(0);
/// Of tokens_in, how many the provider served from its prompt cache (OpenAI usage.prompt_tokens_details.
/// cached_tokens — billed at a steep discount). A run whose cached share is ~0 is re-sending the same
/// prompt prefix uncached every call.
pub var tokens_cached: std.atomic.Value(u64) = .init(0);

pub const TokUsage = struct { in: u64, out: u64, cached: u64 = 0 };

/// Per-THREAD token totals (paid + free summed). Each chat turn runs on its OWN detached thread (spawnTurn), so a
/// thread-local total read as a delta across the turn is exactly THAT turn's usage — correct even when several
/// conversations' turns run concurrently (the process-global atomics above would cross-count them).
threadlocal var tl_tokens_in: u64 = 0;
threadlocal var tl_tokens_out: u64 = 0;
threadlocal var tl_tokens_cached: u64 = 0;

/// Add one call's tokens to the calling thread's running total (called at each usage-fold site, beside the atomics).
fn meterTL(in: u64, out: u64, cached: u64) void {
    tl_tokens_in += in;
    tl_tokens_out += out;
    tl_tokens_cached += cached;
}

/// Snapshot the CALLING THREAD's token totals. A chat turn reads it before + after its work and reports the
/// delta as that turn's usage.
pub fn tokensSnapshot() TokUsage {
    return .{ .in = tl_tokens_in, .out = tl_tokens_out, .cached = tl_tokens_cached };
}

// ---- PER-ROLE COST ATTRIBUTION --------------------------------------------------------------------------
// The model trio routes by call LABEL (chat→coding, loop→prompting, plan/reflect/summary/ctxsum/compact/
// lesson→thinking), so ONE turn's tokens are spread across up to three different models at three different
// prices. The thread totals above cannot express that — they are a single number per thread, and the turn
// recorder that reads them is armed with one model name, so every role's tokens land on that one model's row.
//
// These buckets fix it at the only place that knows the truth: the usage fold, where the call's label and the
// model that actually served it are both already in hand. metrics.zig drains them at the turn's usage
// choke-point and writes one row per (role, model).
//
// Buffered rather than written per call because llm.zig has no data root — it sees run_dir (a disposable build
// tree), not {data}/u{uid}. The price of that is that a turn killed mid-flight takes its unflushed rows with
// it; every normal completion path, including provider errors and Stop, reaches the flush.
pub const RoleMax = 16;
const LabelMax = 32;
const ModelMax = 96;
const BaseMax = 160;

/// One (role, model) bucket for the turn running on this thread. Fixed-width so the whole table lives in
/// thread-local storage with no allocator on the call path.
pub const RoleCost = struct {
    label_b: [LabelMax]u8 = undefined,
    label_n: usize = 0,
    model_b: [ModelMax]u8 = undefined,
    model_n: usize = 0,
    base_b: [BaseMax]u8 = undefined,
    base_n: usize = 0,
    calls: u64 = 0,
    in: u64 = 0,
    out: u64 = 0,
    cached: u64 = 0,
    /// Summed PROVIDER latency for this bucket — the honest denominator for the role's tokens/sec. (Turn wall
    /// clock is not: a turn's roles run in sequence inside it, so every role would claim the same seconds.)
    ms: u64 = 0,

    pub fn label(self: *const RoleCost) []const u8 {
        return self.label_b[0..self.label_n];
    }
    pub fn model(self: *const RoleCost) []const u8 {
        return self.model_b[0..self.model_n];
    }
    pub fn base(self: *const RoleCost) []const u8 {
        return self.base_b[0..self.base_n];
    }
};

threadlocal var role_costs: [RoleMax]RoleCost = undefined; // only [0..role_costs_n) is ever read
threadlocal var role_costs_n: usize = 0;

/// Buffered flight-recorder lines (whole NDJSON records) for the calls this turn made. ~8KB ≈ 50 calls.
const CallLogCap = 8 * 1024;
threadlocal var call_log: [CallLogCap]u8 = undefined;
threadlocal var call_log_n: usize = 0;
threadlocal var call_log_dropped: u32 = 0;

/// Fold one completed call into its (role, model) bucket. Called beside meterTL at every usage-fold site.
fn meterRole(label: []const u8, model: []const u8, base_url: []const u8, in: u64, out: u64, cached: u64, ms: u64) void {
    for (role_costs[0..role_costs_n]) |*b| {
        if (std.mem.eql(u8, b.label(), label) and std.mem.eql(u8, b.model(), model)) {
            b.calls += 1;
            b.in += in;
            b.out += out;
            b.cached += cached;
            b.ms += ms;
            return;
        }
    }
    // Out of buckets (pathological label churn): drop the SPLIT, never the tokens. metrics.zig reconciles the
    // rows it writes against the turn's true delta and books the difference to an "other" row.
    if (role_costs_n >= RoleMax) return;
    const b = &role_costs[role_costs_n];
    b.label_n = @min(label.len, LabelMax);
    @memcpy(b.label_b[0..b.label_n], label[0..b.label_n]);
    b.model_n = @min(model.len, ModelMax);
    @memcpy(b.model_b[0..b.model_n], model[0..b.model_n]);
    b.base_n = @min(base_url.len, BaseMax);
    @memcpy(b.base_b[0..b.base_n], base_url[0..b.base_n]);
    b.calls = 1;
    b.in = in;
    b.out = out;
    b.cached = cached;
    b.ms = ms;
    role_costs_n += 1;
}

/// A config identifier (label / model / base URL) rendered JSON-string-safe into `buf`. These are identifiers,
/// not prose, so anything needing an escape — a quote or control char fat-fingered into a BYOK model string —
/// becomes '_' rather than dragging a real JSON escaper onto the call path.
fn ident(buf: []u8, s: []const u8) []const u8 {
    const n = @min(s.len, buf.len);
    for (s[0..n], 0..) |c, i| buf[i] = if (c < 0x20 or c == '"' or c == '\\' or c == 0x7f) '_' else c;
    return buf[0..n];
}

/// Buffer one flight-recorder line. `base` is the raw base_url (never the key) — metrics.zig reduces it to a
/// host for the aggregate, but the operator log keeps what was actually dialed.
fn logCall(ts: i64, label: []const u8, model: []const u8, base_url: []const u8, ms: u64, in: u64, cached: u64, out: u64) void {
    var lb: [LabelMax]u8 = undefined;
    var mb: [ModelMax]u8 = undefined;
    var bb: [BaseMax]u8 = undefined;
    const line = std.fmt.bufPrint(
        call_log[call_log_n..],
        "{{\"ts\":{d},\"role\":\"{s}\",\"model\":\"{s}\",\"base\":\"{s}\",\"ms\":{d},\"in\":{d},\"cached\":{d},\"out\":{d}}}\n",
        .{ ts, ident(&lb, label), ident(&mb, model), ident(&bb, base_url), ms, in, cached, out },
    ) catch {
        call_log_dropped += 1; // buffer full — the (role, model) totals above are unaffected
        return;
    };
    call_log_n += line.len;
}

/// The turn's per-(role, model) buckets. Valid until resetAttribution().
pub fn roleCosts() []const RoleCost {
    return role_costs[0..role_costs_n];
}

/// The buffered per-call flight lines, ready to append verbatim to an NDJSON log.
pub fn callLog() []const u8 {
    return call_log[0..call_log_n];
}

/// Flight lines this thread had to drop since the last reset (buffer full). Nonzero means the log undercounts
/// CALLS — the token totals are still whole.
pub fn callLogDropped() u32 {
    return call_log_dropped;
}

/// Drop everything accumulated for the current turn. Called after a flush AND at turn entry, so a recycled
/// thread never bills a fresh turn for its predecessor's calls.
pub fn resetAttribution() void {
    role_costs_n = 0;
    call_log_n = 0;
    call_log_dropped = 0;
}

pub const Caps = struct {
    probed: bool = false,
    ollama_native: bool = false,
    reasoning: bool = false,
    /// From /api/show model_info "<arch>.context_length": the model's REAL maximum context window. 0 = unknown.
    ctx_tokens: u32 = 0,
    /// capabilities[] from /api/show parsed OK — when true, `tools`/`thinking` are authoritative and replace
    /// the model-NAME heuristics entirely.
    caps_listed: bool = false,
    tools: bool = false,
    thinking: bool = false,
    /// From /api/show model_info "general.parameter_count" — a measured tier prior (0 = unknown).
    param_count: u64 = 0,
    /// One-shot startup probe: can this backend PARSE a file-sized tool call? Ollama's chat templates on some
    /// small non-thinking models return a large call as raw text / a parse error — every full-file write_file
    /// would be lost. Defaults to trusted; only clear parse-failure evidence flips it (the runtime adaptive
    /// fence flip is the safety net for anything the probe misses).
    tools_ok_large: bool = true,
    /// HOSTED (OpenAI-style) backends: does a chat completion carrying a tools array come back as STRUCTURED
    /// tool_calls, or does the model emit the call as text markup (e.g. DeepSeek's ｜DSML｜ emission)? Measured
    /// by a real startup completion, cached per model. Defaults to trusted; only clear text-emission evidence flips it.
    tools_native_ok: bool = true,
    /// The wire family the BACKEND reports for this model (/api/show -> details.family), e.g. "gemma4".
    /// Discovered, never inferred from the model id: a fork or a rename must not change how we talk to it.
    family: [32]u8 = @splat(0),
    family_len: u8 = 0,
    /// Does the backend's own prompt rendering put the tool NAMES in front of the model?
    ///
    /// Probed by offering a tool whose name cannot be guessed from pretraining and checking whether the
    /// call comes back under that exact name. A backend can hand the model a tools array well enough to
    /// trigger tool-calling while still failing to bind the names — the model then falls back on names it
    /// memorised (`Read`, `WebSearch`, `Browser`), which the engine rejects as unknown tools. Measured on
    /// 30 harness drills, that cost 18/30 with 5 invented names where engine-side rendering scored 27/30
    /// with none.
    ///
    /// Same trust bias as the other probes: assume the backend is fine, and let only clear evidence flip it.
    name_binding_ok: bool = true,

    pub fn familyName(self: *const Caps) []const u8 {
        return self.family[0..self.family_len];
    }
};
var caps: Caps = .{};

pub fn capsSnapshot() Caps {
    return caps;
}

pub const ToolCall = struct {
    id: []u8,
    name: []u8,
    args: []u8,
};

/// A non-empty id for a tool call whose provider sent none. Ollama's NATIVE /api/chat carries no id field at
/// all, so every local model's tool call used to flow through the engine as id="" — and the client tool bridge
/// runs on ids: the desk answers a tool_request by POSTing /tool_result {id,…}, and that handler refuses an
/// empty id ("tool call id required"), acks included. Observed live (conv cd87f8058): the desk serviced the
/// sync_request beside the tool calls (real id) in seconds, while all 15 id="" tool calls timed out
/// unacknowledged → "(no desk/CLI client picked up …)" — which the model believed, telling the user its tools
/// were broken. Hosted OpenAI-style calls carry "call_…" ids, which is why only LOCAL models hit this wall.
///
/// Uniqueness, not secrecy: an atomic sequence (unique within the process — the splitmix64 finalizer is a
/// bijection, so distinct seq ⇒ distinct id) salted with this global's own ASLR address (differs across
/// processes, so a desk that remembers serviced ids can't collide with a pre-restart frame). std.crypto.random
/// is absent in this Zig — same construction browser/cdp.zig uses for its ws mask keys.
var call_id_seq: std.atomic.Value(u64) = .init(0);
pub fn mintCallId(gpa: std.mem.Allocator) ![]u8 {
    const seq = call_id_seq.fetchAdd(1, .monotonic);
    var z: u64 = @as(u64, @intFromPtr(&call_id_seq)) ^ (seq +% 0x9E3779B97F4A7C15);
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    z ^= z >> 31;
    return std.fmt.allocPrint(gpa, "tc{x:0>16}", .{z});
}

pub const Step = struct {
    content: []u8,
    reasoning: []u8,
    calls: []ToolCall,
    ok: bool,
    // The provider CUT this reply at the output-token limit (done_reason/finish_reason == "length").
    // Load-bearing for the narrated-write salvage: a fenced file body inside a cut reply is INCOMPLETE
    // even though it reads as a clean prefix, so committing it silently ships a truncated deliverable.
    truncated: bool = false,
    // A STREAMED reply whose stream never said it ended: no finish_reason and no [DONE] (native: no done:true),
    // and not stopped on our side (a Stop, the runaway breaker). curl writes its -w end marker after a cut transfer
    // as well as a finished one (--max-time, a dropped connection), so the tail loop's end proves only that curl
    // stopped. content/reasoning/calls hold what arrived before the cut, which may be missing its answer, its tool
    // call or both. The provider said nothing about WHY it ended, so `truncated` (its "length") stays false.
    // A signal for the caller: this file acts on it only to keep it out of the dataset's "stop" label and off the
    // retry budget's "the provider answered" (completeStream).
    incomplete: bool = false,
    // The provider DECLINED this request: it answered (HTTP 200) with finish_reason "content_filter", or with a
    // refusal and nothing else. That is a safety classifier's verdict on what the request carries, not a transport
    // fault and not a model that had nothing to say. content, reasoning and calls are empty: what streamed before a
    // mid-stream decline is discarded, as the provider's own guidance says. Never re-sent - the same body gets the
    // same verdict (conv c6b018d92, 2026-11-24: every refused stream was re-sent whole as a blocking call and refused
    // again, then re-asked twice more by the empty-reply routes). The caller changes what it sends instead.
    refused: bool = false,

    pub fn deinit(self: *Step, gpa: std.mem.Allocator) void {
        gpa.free(self.content);
        gpa.free(self.reasoning);
        for (self.calls) |c| {
            gpa.free(c.id);
            gpa.free(c.name);
            gpa.free(c.args);
        }
        gpa.free(self.calls);
    }
};

/// A LOCAL model endpoint (Ollama / LM Studio / llama.cpp on this machine) — detected from the base_url. Local
/// inference is much SLOWER (seconds–minutes, CPU/partial-GPU) and never rate-limits, so the client must NOT
/// use the short hosted timeout + transient-retry; and a THINKING model spends part of its token budget on
/// hidden reasoning, so tiny max_tokens calls return empty.
pub fn isLocal(base_url: []const u8) bool {
    // The Agent Garrett model relay (config/garrett_model.zig PATH) is a loopback address that passes the
    // request on to a hosted model: nothing about it is a model running on this computer.
    if (std.mem.indexOf(u8, base_url, "/api/v1/garrett/model") != null) return false;
    return std.mem.indexOf(u8, base_url, "localhost") != null or
        std.mem.indexOf(u8, base_url, "127.0.0.1") != null or
        std.mem.indexOf(u8, base_url, "0.0.0.0") != null or
        std.mem.indexOf(u8, base_url, "[::1]") != null;
}
fn isOllama(base_url: []const u8) bool {
    if (caps.probed) return caps.ollama_native;
    return isLocal(base_url) and std.mem.indexOf(u8, base_url, "11434") != null;
}
/// Floor on max_tokens for a LOCAL **thinking** model: its hidden reasoning eats the budget before the answer,
/// so a small-budget call would come back empty. Give those calls room to think AND answer.
const LOCAL_MIN_TOKENS: u32 = 2048;
/// Floor for a model LEARNED to starve its answer behind hidden reasoning, local or hosted. Measured against
/// a real handoff distillation: the reasoning alone ran ~2.8k tokens and the answer only appeared once the
/// budget passed 8k - at 768, 2048 and 4096 the content came back EMPTY with finish_reason "length" every
/// time. 2048 (the local floor) would not have been enough, which is why this is its own, larger number.
const REASONING_MIN_TOKENS: u32 = 8192;
const NATIVE_THINK_TOKENS: u32 = 24576;
const NATIVE_CTX: u32 = 32768;

/// Is this a THINKING/reasoning model (hidden chain-of-thought before the answer)? Only those need the token
/// floor. A plain relay model answers fine at a small max_tokens — and flooring it to 2048 forces it to GENERATE
/// 2048 tokens for a small task, a multi-minute stall. So the floor is gated on the model, not just "is it local".
fn isThinking(model: []const u8) bool {
    if (caps.probed and caps.caps_listed) return caps.thinking or caps.reasoning;
    if (caps.probed and caps.ollama_native) return caps.reasoning;
    var buf: [64]u8 = undefined;
    const n = @min(model.len, buf.len);
    for (model[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const m = buf[0..n];
    return std.mem.indexOf(u8, m, "r1") != null or std.mem.indexOf(u8, m, "qwq") != null or
        std.mem.indexOf(u8, m, "o1") != null or std.mem.indexOf(u8, m, "o3") != null or
        std.mem.indexOf(u8, m, "think") != null or std.mem.indexOf(u8, m, "reason") != null or
        std.mem.indexOf(u8, m, "deepseek-r") != null or std.mem.indexOf(u8, m, "gpt-oss") != null or
        std.mem.indexOf(u8, m, "gpt-5") != null or std.mem.indexOf(u8, m, "o4") != null;
}

pub fn fenceWrites(base_url: []const u8, model: []const u8) bool {
    if (!isOllama(base_url)) {
        // hosted OpenAI-style backend: fence ONLY on measured text-emission evidence (unprobed → trust the
        // native channel; the runtime adaptive flip covers whatever the probe misses)
        return caps.probed and !caps.tools_native_ok;
    }
    if (isThinking(model)) return true;
    // a probed backend that cannot parse file-sized tool calls gets fenced writes from round 1
    return caps.probed and caps.caps_listed and !caps.tools_ok_large;
}

/// The effective max_tokens: a model that needs room to reason gets a floor; a plain relay gets the caller's
/// value verbatim, so it generates only what it needs.
///
/// The `isLocal and isThinking` test used to be the whole rule, and it was wrong in both halves. HOSTED
/// reasoning models are now ordinary, and they starve exactly like local ones - the doc comment on isLocal has
/// always said "a THINKING model spends part of its token budget on hidden reasoning, so tiny max_tokens calls
/// return empty", and then the fix was gated on the endpoint being local. Meanwhile isThinking is a NAME
/// heuristic; it answered false for a hosted model that was visibly streaming reasoning_content. Measured
/// consequence: the engine's continuation-state distillation asks for 768 tokens, got empty content on 10 of
/// 11 turns, and every one of those turns committed a bare "context was COMPACTED" note carrying no state -
/// so the next turn restarted from nothing. The learned flag is what closes both halves.
fn effTokens(io: std.Io, base_url: []const u8, model: []const u8, max_tokens: u32) u32 {
    if (reasoningBudgetFor(io, model)) return @max(max_tokens, REASONING_MIN_TOKENS);
    return if (isLocal(base_url) and isThinking(model)) @max(max_tokens, LOCAL_MIN_TOKENS) else max_tokens;
}

/// WALL-CLOCK CAP for ONE call, DERIVED FROM THE OUTPUT BUDGET instead of being one constant for every caller.
///
/// WHY (hard-won, cast-355797): the cap was a flat 90s hosted while a mind moment's max_tokens is 8192. At any
/// realistic hosted decode rate a call permitted 8192 output tokens CANNOT finish inside its own timeout — the
/// deadline was structurally unsatisfiable, so the LARGEST, most valuable generations were precisely the ones
/// guaranteed to die. Measured in that run: ~a quarter of all mind-moments died on --max-time, one of them
/// carrying the QA lane's entire deliverable (it then failed salvage as "too short (<80 chars)"). A small call
/// that hangs is a hung provider; a big call that takes minutes is a model doing its job. One constant cannot
/// tell those apart, so it punished the second to catch the first.
///
/// The output budget is a LIVE SIGNAL already present at every call site, so nothing has to declare "I am a
/// mind": a 5-token preflight ping keeps exactly today's 90s, an 8192-token moment gets room to emit its tokens.
/// Only hosted calls asking for more than ~1800 output tokens change at all.
const TIMEOUT_BASE_S: u32 = 45; // connect + provider queue + prefill on a large prompt, before a token is decoded
const TIMEOUT_TOKENS_PER_S: u32 = 40; // deliberately PESSIMISTIC sustained decode rate — a faster provider just finishes early
const TIMEOUT_FLOOR_HOSTED_S: u32 = 90; // the old constant, kept as a FLOOR: no call that fits today gets a shorter deadline
const TIMEOUT_FLOOR_LOCAL_S: u32 = 240;
/// Hard ceiling on any single call. Sized to stay clear of run.zig's hang watchdog (HANG_CHECK_S *
/// HANG_STALE_CHECKS = 300s of no emitted event ⇒ "a subprocess deadlocked a round" + hard exit): one slow
/// call must never be able to masquerade as a wedged run. It also equals TIMEOUT_FLOOR_LOCAL_S, so the LOCAL
/// path is provably unchanged by this whole mechanism (floor == ceiling ⇒ always 240, exactly as before).
const TIMEOUT_CEIL_S: u32 = 240;

/// How long a STREAMED transfer may average under 1 byte/s before curl aborts it (curl --speed-time, as a
/// literal because it only ever reaches an argv). Deliberately equal to the OLD hosted total cap: a stalled
/// stream dies no later than it did before the cap was raised. Full rationale at the argv in streamAttempt.
/// pub: the Agent Garrett relay's own call to the service stops at the same silence (config/garrett_model.zig).
pub const STREAM_IDLE_ABORT_S = "90";

fn callTimeoutS(local: bool, budget_tokens: u32) u32 {
    const floor: u32 = if (local) TIMEOUT_FLOOR_LOCAL_S else TIMEOUT_FLOOR_HOSTED_S;
    const derived: u32 = TIMEOUT_BASE_S +| (budget_tokens / TIMEOUT_TOKENS_PER_S);
    return @min(TIMEOUT_CEIL_S, @max(floor, derived));
}

/// How much room the starved-reasoning heal's raised call must be able to give the reasoning, as a multiple of the
/// budget it starved in, at the starved call's own pace and before the raised call's deadline (healFits).
const HEAL_ROOM_X: u32 = 2;

/// May the starved-reasoning heal (completeBodyH) chain its raised call? Only when, at the starved call's own
/// pace, the call raised from `budget_tokens` to `raised` output tokens can give the reasoning HEAL_ROOM_X times
/// the room it starved in before its OWN deadline, callTimeoutS(local, raised), cuts it off.
///
/// WHY: the deadline does not follow the raise. callTimeoutS reaches TIMEOUT_CEIL_S at about 7800 tokens, so the
/// heal's 8x raise of an 8192-token call (to 65536) bought tokens with no time to emit them. Measured on a slow
/// hosted reasoner (2026-10-12, a plain-text rescue): the starved reply spent its 8192 tokens in 162 s, so at that
/// pace the raised call's 240 s held about 12K tokens, half as much again, and the 65536-token heal ran ~236 s and
/// ended with no answer - on top of a call that had already said, by its own pace, that there was no room.
///
/// THE PACE IS THIS CALL'S OWN LIVE SIGNAL, never a rate constant. A starved reply stopped at finish_reason
/// "length", so it emitted its whole budget, and call_ms / budget_tokens is what one token cost on this provider,
/// this model and this prompt, seconds ago. Prefill, the provider's queue and post()'s pacing ride inside it, so
/// it errs slow: a provider faster than it loses a heal it might have survived, never the reverse.
///
/// THE ROOM IS NOT THE RAISE. The raised call does not have to spend its raised budget, only enough to finish what
/// the starved one began: more than `budget_tokens`, otherwise unknown. Asking for room for all of `raised` (the
/// first cut of this check) asked an 8x-raised call to fit in 8x the starved call's time. On a reasoner decoding
/// 48-70 tok/s (Workers AI glm-5.3, measured) that refused every starved call over about 1.5-2K tokens - the
/// engine's 3072-token compaction and handoff budgets could never heal - and left the 768-token distillation the
/// heal was built for 22.5 s from refusal, which each of its measured 24-62 s first-byte stalls crossed. Twice the
/// starve is the least a raised call is worth sending for, one more budget of reasoning past where it stopped, and
/// it lets a starved call take up to half the raised call's deadline; the rescue above (1.48x) stays refused. A raised
/// call this lets through can still run out, if the reasoning needs more than twice the starve: the line buys the
/// retry a fair chance, not a guarantee, and costs at most one deadline when it loses. The model is learned either
/// way (learnReasoningBudget runs first), so every later call asks for the floor up front.
fn healFits(call_ms: u64, budget_tokens: u32, raised: u32, local: bool) bool {
    const budget: u64 = @max(budget_tokens, 1);
    const room: u64 = @min(@as(u64, raised), budget * HEAL_ROOM_X); // never more than the raise could hold
    const projected_ms = call_ms *| room / budget;
    return projected_ms <= @as(u64, callTimeoutS(local, raised)) * std.time.ms_per_s;
}

test "the starved-reasoning heal chains a raised call only when this call's own pace leaves the reasoning room to finish" {
    // The 2026-10-12 rescue's numbers: 8192 tokens starved in 162_077 ms, raised 8x. The raised call gets no more
    // time than the ceiling (the deadline does not follow the raise), and at that pace that is 1.48x the starve.
    const raised = @max(8192 *| 8, REASONING_MIN_TOKENS);
    try std.testing.expectEqual(@as(u32, 65536), raised);
    try std.testing.expectEqual(TIMEOUT_CEIL_S, callTimeoutS(false, raised));
    try std.testing.expect(!healFits(162_077, 8192, raised, false));
    // The case the heal was built for (768 -> 8192) heals starved in seconds, and behind the longest measured
    // first-byte stall (62 s) at the slowest measured decode (48 tok/s: 16 s for 768 tokens) as well.
    const r768 = @max(768 *| 8, REASONING_MIN_TOKENS);
    try std.testing.expect(healFits(12_000, 768, r768, false));
    try std.testing.expect(healFits(62_000 + 16_000, 768, r768, false));
    // The engine's compaction budget (3072 -> 24576) at that decode (64 s) behind a 24 s stall heals too. Room for
    // the whole raise refused it past 30 s: no reasoner at 48-70 tok/s decodes 3072 tokens that fast.
    try std.testing.expect(healFits(24_000 + 64_000, 3072, 3072 * 8, false));
    try std.testing.expect(88_000 * @as(u64, 3072 * 8) / 3072 > @as(u64, callTimeoutS(false, 3072 * 8)) * std.time.ms_per_s);
    // The line, read off the module's constants: a starved call may take the raised call's deadline over
    // HEAL_ROOM_X. The room is a multiple of the starve, so the line is the same time at any budget.
    const limit_ms: u64 = @as(u64, callTimeoutS(false, raised)) * std.time.ms_per_s / HEAL_ROOM_X;
    try std.testing.expectEqual(callTimeoutS(false, raised), callTimeoutS(false, r768));
    for ([_][2]u32{ .{ 8192, raised }, .{ 768, r768 } }) |c| {
        try std.testing.expect(healFits(limit_ms, c[0], c[1], false));
        try std.testing.expect(!healFits(limit_ms + 1, c[0], c[1], false));
    }
    // The room never asks for more than the raise holds: a raise under HEAL_ROOM_X times the budget is weighed whole
    // (1100 tokens at 60 ms each is 66 s, inside that raise's own deadline; twice the starve would be 120 s).
    try std.testing.expect(callTimeoutS(false, 1100) * std.time.ms_per_s < 120_000);
    try std.testing.expect(healFits(60_000, 1000, 1100, false));
    // A local call is weighed against the local deadline, which a raised budget never moves either.
    try std.testing.expectEqual(TIMEOUT_FLOOR_LOCAL_S, callTimeoutS(true, raised));
    try std.testing.expect(!healFits(162_077, 8192, raised, true));
    // A degenerate zero budget cannot divide by zero, and is weighed as one token.
    try std.testing.expect(healFits(1, 0, REASONING_MIN_TOKENS, false));
}

/// TEST SEAM: the duration completeBodyH's starved-reasoning heal weighs (healFits) in place of the one it measured.
/// A test pins a pace it could otherwise only get by holding the stand-in's reply for minutes.
var test_heal_call_ms: if (builtin.is_test) ?u64 else void = if (builtin.is_test) null else {};

/// How far past its own --max-time streamAttempt's tail loop waits for curl before giving up on it.
const STREAM_WALL_SLACK_S = 30;

/// The names a call's curl config had on disk, by transport (postUrl's, streamAttempt's), in the builds that handed
/// curl its key in a FILE. No call writes one now (keyToCurl); the sweeps look for the ones those builds left.
const POST_CFG = ".curlcfg";
const STREAM_CFG = ".streamcfg";

/// The request body curl sends (`--data-binary @`), by transport, and the file a streamed reply lands in.
const POST_BODY = ".llmreq";
const STREAM_BODY = ".streamreq";
const STREAM_SINK = ".stream";

/// A call's own scratch file: `{dir}/{kind}-{tag}-{16 hex}{ext}`, or `{dir}/{kind}-{16 hex}{ext}` untagged. Every file
/// a curl call hands curl is named here: its request body, a streamed call's sink.
///
/// PER CALL, NOT PER TAG. A tag is not unique among the calls running at once in one dir: every mind of a swarm runs
/// its `etl` pass under that one tag, scouts share `scoutq` and `screen`, and a sub-chat family's concurrent turns
/// share `memverify` and `rerank` in their one build root. curl reads its body when it starts, so a shared file could
/// change under a call before its curl got there. A sibling's body written over it: the call sent the sibling's
/// prompt, and nothing failed. A shared sink: the call's tail loop could read a sibling's reply as its own.
fn callPath(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, comptime kind: []const u8, tag: []const u8, comptime ext: []const u8) ![]u8 {
    var sfx: [8]u8 = undefined;
    io.random(&sfx);
    const hex = std.fmt.bytesToHex(sfx, .lower);
    return std.fmt.allocPrint(gpa, "{s}/" ++ kind ++ "{s}{s}-{s}" ++ ext, .{ dir, if (tag.len > 0) "-" else "", tag, &hex });
}

/// The tag's copy of a finished call's request body, or of a streamed call's reply: `{dir}/{kind}-{tag}{ext}`, the
/// file a replay starts from (keepLast). Every call under the tag leaves its own there, so it holds whichever
/// finished last. No curl ever reads it.
fn lastPath(gpa: std.mem.Allocator, dir: []const u8, comptime kind: []const u8, tag: []const u8, comptime ext: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/" ++ kind ++ "{s}{s}" ++ ext, .{ dir, if (tag.len > 0) "-" else "", tag });
}

/// A call is over, its curl has exited: its own body (or sink) becomes the tag's copy. The rename replaces the old
/// copy in one step, so a replay never opens a half-written body, however many siblings finish at once. When the
/// rename fails (a reader holding the old copy open without delete sharing), the call's file is deleted instead:
/// the copy is a convenience, and the dir must not keep one body per call.
fn keepLast(io: std.Io, call_path: []const u8, last_path: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    cwd.rename(call_path, cwd, last_path, io) catch cwd.deleteFile(io, call_path) catch {};
}

/// Whether a file `name` is a request body or stream sink one call wrote under its own name (callPath), never a tag's
/// copy (lastPath). Such a file belongs to its call until the call returns and takes it along, so nothing else may
/// delete it while that call can still be running (Supervisor.cleanCastMeta). One older than KEY_CFG_STALE_S was
/// left by a process killed mid-call (Supervisor.sweepKeyScratch).
pub fn isCallBodyName(name: []const u8) bool {
    const Kind = struct { prefix: []const u8, ext: []const u8 };
    const kinds = [_]Kind{ .{ .prefix = POST_BODY ++ "-", .ext = ".json" }, .{ .prefix = STREAM_BODY ++ "-", .ext = ".json" }, .{ .prefix = STREAM_SINK ++ "-", .ext = ".sse" } };
    for (kinds) |k| {
        // `{kind}-`, an optional `{tag}-`, 16 lowercase hex, the extension. Untagged, the kind's dash is the hex's.
        if (name.len < k.prefix.len + 16 + k.ext.len) continue;
        if (!std.mem.startsWith(u8, name, k.prefix) or !std.mem.endsWith(u8, name, k.ext)) continue;
        const sfx = name[name.len - k.ext.len - 17 .. name.len - k.ext.len];
        if (sfx[0] != '-') continue;
        for (sfx[1..]) |c| {
            if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) break;
        } else return true;
    }
    return false;
}

/// Whether a file `name` is a curl config an older build wrote: either transport, any tag. Builds before 2026-09-17
/// named one per tag and never deleted it. The builds after them named one per call (`-{16 hex}`) and deleted it when
/// the call ended, so only a process killed mid-call left one. No build since writes a config at all (keyToCurl).
pub fn isKeyCfgName(name: []const u8) bool {
    for ([_][]const u8{ POST_CFG, STREAM_CFG }) |kind| {
        if (!std.mem.startsWith(u8, name, kind)) continue;
        if (name.len == kind.len or name[kind.len] == '-') return true;
    }
    return false;
}

/// How long after its last write a curl config (isKeyCfgName), or a call's own body or sink (isCallBodyName), counts
/// as stranded (Supervisor.sweepKeyScratch). Each lives as long as its call, and no call outlives TIMEOUT_CEIL_S plus
/// STREAM_WALL_SLACK_S, so an older one belongs to a process that died mid-call. A younger one may be a live call's
/// whose curl has not read it yet: a sweep must never take that one, whichever process made the call. For a config,
/// that process is an older build's (an adopted worker, another server on the same data dir).
pub const KEY_CFG_STALE_S: i64 = 15 * 60;

/// The most config bytes a call hands curl (keyToCurl). A child's stdin pipe holds that many with no reader: Zig 0.16
/// creates the Windows pipe with a 4096-byte quota, and a Linux pipe holds 64 KB. So the write returns at once however
/// slow curl is to start, and even if it dies before it reads (measured 2026-09-17: 4096 bytes into a suspended child
/// returned in 0 ms; 4097 waited for the child to read). A config is two header lines around the key, so only a key
/// over ~4 KB is refused (KEY_CFG_TOO_LONG). cf_oauth.curl, the Cloudflare calls' transport, holds its configs to it too.
pub const KEY_CFG_MAX = 4096;

/// A call whose curl config would pass KEY_CFG_MAX fails with this before it writes anything.
const KEY_CFG_TOO_LONG = std.fmt.comptimePrint("the API key is too long to hand curl: its config would pass {d} bytes", .{KEY_CFG_MAX});

/// A call whose key holds a byte a curl config value cannot carry fails with this, before it writes anything. It
/// quotes no part of the key: this message reaches the run log and the chat transcript.
const KEY_STRAY_BYTE = "the API key holds a control byte, which a curl config value cannot carry: re-copy the key on its own";

/// What postUrl answers with when a call fails at the transport, or before its request ever leaves this process
/// (beside the two key refusals above). Named so that knobBlindFailure, which must tell these from a provider's
/// verdict on the request, matches the texts postUrl really produces rather than copies of them.
const ERR_LOCAL_REFUSED = "connect refused — is the local model server running?";
const ERR_LOCAL_TIMED_OUT = "local model call timed out";
const ERR_LOCAL_DROPPED = "local model call failed (connection dropped mid-reply)";
const ERR_CURL_NO_CONFIG = "curl exited before it read its config";
const ERR_CURL_NO_SPAWN = "curl failed to run";
/// "timed out" is the needle isTransientLlmError and run.zig's isRetryable both read: without one, a bound hit was
/// never retried and never fell back.
const ERR_CURL_BOUND = "curl timed out: it was still running past its call's deadline and was stopped";
const ERR_CURL_OVERFLOW = "the reply passed 8 MiB and was cut off";
const ERR_CURL_EXIT = "curl exit: "; // + the head of curl's own stderr
const ERR_CURL_NONZERO = "curl nonzero exit"; // ERR_CURL_EXIT when its message could not be formatted
const ERR_WRITE_BODY = "could not write llm request";
const ERR_OOM = "out of memory";

/// Where `value` holds a byte a curl config value cannot carry, and which byte: `at` is its index. Enough for a message
/// that tells the user where to look without quoting any of the key (desk chat.zig), and the shape gitvc's
/// strayTokenByte answers a GitHub token in.
pub const StrayCfgByte = struct { at: usize, byte: u8 };

/// The first byte of `value` that a curl config value cannot carry — below 0x20, or DEL — or null when every byte can.
/// curl puts a header value on the wire as it reads it, so a line break would split the header, and NUL or 0x1A would
/// cut the config short whatever the escaping (cfgEscape). Every other byte rides escaped, which is the shape an API
/// key needs: keys are not one charset (`sk-…`, `hf_…`, a custom URL's own), so an allowlist would refuse real ones.
pub fn strayCfgByte(value: []const u8) ?StrayCfgByte {
    for (value, 0..) |c, i| if (c < 0x20 or c == 0x7F) return .{ .at = i, .byte = c };
    return null;
}

/// Append `header = "<name><value>"` to a curl config. False, with nothing appended, for a value holding a byte
/// strayCfgByte refuses. cf_oauth's Cloudflare calls build their configs with this too.
///
/// THE REFUSAL is what stops a value adding an option, and the escaping is what keeps the value well formed. curl's
/// config is line-oriented, so only a line feed or CR can begin a line of its own, and strayCfgByte has already
/// refused both by the time cfgEscape runs. What escaping the rest buys is a value that survives as itself: an
/// unescaped `"` would end this value early and leave the rest of it as a bare word on the same line, which curl
/// rejects or folds into the header — a malformed request, not an injected one.
pub fn cfgHeader(gpa: std.mem.Allocator, cfg: *std.ArrayListUnmanaged(u8), comptime name: []const u8, value: []const u8) error{OutOfMemory}!bool {
    if (strayCfgByte(value) != null) return false;
    try cfg.appendSlice(gpa, "header = \"" ++ name);
    try cfgEscape(gpa, cfg, value);
    try cfg.appendSlice(gpa, "\"\n");
    return true;
}

/// `value` as the inside of a quoted curl config value, the way curl's config reader unquotes it: `\\` and `\"` for
/// themselves, `\t` `\n` `\r` `\v` for tab, line feed, CR and VT. The escapes keep a value ONE value. A raw `"` ends
/// it, and a raw line feed ends the line, after which curl reads the rest as more options: a value could add a header,
/// or a second URL, and curl dials that URL with this config's bearer too (measured on curl 8.5, 8.17 and 8.21). NUL
/// and 0x1A have no escape: curl stops reading a line at NUL, and on Windows it reads its config in text mode, where
/// 0x1A ends it. The callers refuse both.
pub fn cfgEscape(gpa: std.mem.Allocator, cfg: *std.ArrayListUnmanaged(u8), value: []const u8) error{OutOfMemory}!void {
    for (value) |c| switch (c) {
        '\\' => try cfg.appendSlice(gpa, "\\\\"),
        '"' => try cfg.appendSlice(gpa, "\\\""),
        '\t' => try cfg.appendSlice(gpa, "\\t"),
        '\n' => try cfg.appendSlice(gpa, "\\n"),
        '\r' => try cfg.appendSlice(gpa, "\\r"),
        0x0B => try cfg.appendSlice(gpa, "\\v"),
        // every other byte reads back as itself: the rest of the range below 0x20, and 0x7F-0xFF (all three curls)
        else => try cfg.append(gpa, c),
    };
}

/// Whether a call's config carries the bearer header when there is no key: postUrl always sent one and the streamed
/// call only sends one with a key, a difference this guard does not get to change.
const Bearer = enum { always, only_with_key };

/// The config a chat call hands curl over its stdin (keyToCurl): the bearer, escaped so the KEY STAYS ONE HEADER
/// VALUE, and the JSON content type. `error.StrayKeyByte` for a key cfgHeader refuses — unescaped, a `"` in a key
/// would end the value and a line feed the line, and curl would read the rest of the key as more options: a second
/// `url =`, which it dials carrying this bearer, or a `data-binary = "@<path>"`, which uploads that file. The key
/// comes from the user (the key store, the desk's Settings pane) and nothing else holds it to a charset. Caller frees.
fn chatCfg(gpa: std.mem.Allocator, key: []const u8, bearer: Bearer) error{ OutOfMemory, StrayKeyByte }![]u8 {
    var cfg: std.ArrayListUnmanaged(u8) = .empty;
    errdefer cfg.deinit(gpa);
    if (bearer == .always or key.len > 0) {
        if (!try cfgHeader(gpa, &cfg, "Authorization: Bearer ", key)) return error.StrayKeyByte;
    }
    try cfg.appendSlice(gpa, "header = \"Content-Type: application/json\"\n");
    return cfg.toOwnedSlice(gpa);
}

/// Hand a spawned curl its config (`header = "Authorization: Bearer <key>"` ...) over stdin, `-K -` on its argv, and
/// close the pipe. The key never touches disk. A config FILE sat in the run dir or conversation dir, inside a data dir
/// that is often a synced folder: a sync client could upload it while the call ran, and deleting a synced file sends
/// the cloud copy to the recycle bin rather than removing it. curl reads the config to EOF before it dials (curl 8.5,
/// 8.17 and 8.21 all wait for the close), so the close is what starts the transfer, and its own --retry reuses what it
/// read. `cfg` fits the pipe (KEY_CFG_MAX), so this never waits on curl. False when curl is already gone: the write
/// fails instead of blocking (PIPE_CLOSING on Windows; EPIPE on POSIX, where Io.Threaded's SIGPIPE handler turns the
/// signal into an error). The caller's `child.kill` then reaps it.
fn keyToCurl(io: std.Io, child: *std.process.Child, cfg: []const u8) bool {
    std.debug.assert(cfg.len <= KEY_CFG_MAX);
    return bounded.feed(io, child, cfg);
}

/// A curl call whose config goes over its stdin, which std.process.run cannot do: bounded.run, handing curl `cfg`
/// before it reads anything, then collecting stdout (past `stdout_limit` bytes the run ends as `.overflow`) and a tail
/// of stderr until curl exits or `bound_ms` passes. The caller checks `cfg.len <= KEY_CFG_MAX` before it calls, and
/// the assert here holds it: the config is written whole before the reads start, and only that much fits the pipe.
/// postUrl and cf_oauth.curl run their calls here; a curl that took no config ends `.unread` with error.StdinRefused.
///
/// The bound is the call's own, because curl's --max-time is none for a curl blocked on a full pipe. This used to be
/// std.process.run's read loop with no deadline, returning StreamTooLong past the limit; on Windows that hangs when
/// curl keeps writing stdout with stderr silent (the re-armed stdout read is only queued, and the reader's deinit waits
/// on stderr's read alone; see bounded.zig), so a reply past the limit wedged the call for good.
pub fn runCurl(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, cfg: []const u8, stdout_limit: usize, bound_ms: u64) bounded.Result {
    std.debug.assert(cfg.len <= KEY_CFG_MAX);
    return bounded.run(gpa, io, .{ .argv = argv, .stdin = cfg, .bound_ms = bound_ms, .stdout_limit = stdout_limit, .stderr_limit = 16 << 10, .stderr_tail = true });
}

/// runCurl's bound for a call whose curl has `--max-time max_time_s`: that, plus room for curl to start, read its
/// config and wind down. Only a curl that cannot reach its own timer (blocked on a full pipe) ever meets it.
pub fn curlBoundMs(max_time_s: u32) u64 {
    return (@as(u64, max_time_s) + 30) * 1000;
}

/// TEST ONLY: a scratch dir under the cwd with `small.txt` (its own name, one line) and `big.txt` (1 MiB), and the
/// file:// url of each, for a curl that needs no server. `buf` holds both urls. pub: cf_oauth's tests
/// read the same files.
pub fn testFileUrls(io: std.Io, root: []const u8, buf: *[2][1200]u8) !struct { small: []const u8, big: []const u8 } {
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir);
    var path_buf: [700]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&path_buf, "{s}/small.txt", .{root}), .data = "small-body\n" });
    const big = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&path_buf, "{s}/big.txt", .{root}), .data = big });
    var abs_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const abs = abs_buf[0..try std.Io.Dir.cwd().realPathFile(io, root, &abs_buf)];
    var urls: [2][]const u8 = undefined;
    for ([_][]const u8{ "small.txt", "big.txt" }, 0..) |name, i| {
        var w: std.Io.Writer = .fixed(&buf[i]);
        try w.writeAll(if (abs[0] == '/') "file://" else "file:///");
        for (abs) |c| switch (c) {
            '\\' => try w.writeByte('/'),
            ' ' => try w.writeAll("%20"),
            else => try w.writeByte(c),
        };
        try w.print("/{s}", .{name});
        urls[i] = w.buffered();
    }
    return .{ .small = urls[0], .big = urls[1] };
}

test "runCurl hands curl its config over stdin, and a reply past the limit ends the call instead of hanging it (real curl)" {
    const gpa = std.testing.allocator;
    const environ: std.process.Environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();
    const root = "zig-runcurl-limit-tmp";
    var url_bufs: [2][1200]u8 = undefined;
    const urls = try testFileUrls(io, root, &url_bufs);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    // The url is in the config and nowhere on the argv, so the body coming back is the proof the config went over stdin.
    const argv = [_][]const u8{ "curl", "-sS", "-K", "-" };
    var cfg_buf: [1300]u8 = undefined;
    {
        var r = runCurl(gpa, io, &argv, try std.fmt.bufPrint(&cfg_buf, "url = \"{s}\"\n", .{urls.small}), 4096, 60_000);
        defer r.deinit(gpa);
        if (r.end == .unstarted) return error.SkipZigTest; // no curl on this box
        try std.testing.expect(r.ok());
        try std.testing.expectEqualStrings("small-body\n", r.stdout);
    }
    {
        // 1 MiB against a 4 KiB limit. std.process.run's loop returned StreamTooLong here and then waited, in the
        // reader's deinit, for curl to exit, while curl sat blocked writing the rest to a pipe nobody read.
        var r = runCurl(gpa, io, &argv, try std.fmt.bufPrint(&cfg_buf, "url = \"{s}\"\n", .{urls.big}), 4096, 60_000);
        defer r.deinit(gpa);
        try std.testing.expectEqual(bounded.End.overflow, r.end);
        try std.testing.expect(r.stdout.len > 4096 and r.stdout.len < 1 << 20);
    }
}

/// TEST SEAM: runs on the calling thread once a curl call's scratch files are on disk, just before its curl starts
/// (postUrl, streamAttempt). A test that holds concurrent calls here has every one's body written before any curl
/// reads one: the moment a sibling's write to a shared file would already have landed. The key is never among those
/// files: it goes to curl's stdin once curl runs.
var test_before_curl: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

/// POST a fully-formed request body to {base_url}/chat/completions. Returns the raw response JSON (caller
/// frees) or an error message (ok=false). The key rides the config curl reads from its stdin (keyToCurl), never
/// the argv and never a file. The body curl sends is a file, the call's own, and `tag` names the copy of it the call
/// leaves for a replay (keepLast).
/// `budget_tokens` is the max_tokens/num_predict THIS body asked for — it sizes the deadline (see callTimeoutS).
/// 0 means "unknown/tiny" and yields the historical floor.
fn post(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key: []const u8, body: []const u8, budget_tokens: u32) Reply {
    // A STOPPED TURN SENDS NOTHING (stopRequested). Every request complete(), chat() and the heals make starts here,
    // so this one check covers the re-sends that never asked: the knob-free one, the heals, the stream's fallback.
    if (stopRequested()) return err(gpa, STOPPED);
    const url = std.fmt.allocPrint(gpa, "{s}/chat/completions", .{trimSlash(base_url)}) catch return oom(gpa);
    defer gpa.free(url);
    // OFFLINE FAST-FAIL, hosted only. Every call below is individually well-bounded (--connect-timeout 20),
    // but a turn makes many of them and each one rediscovers a dead uplink on its own dime — dozens of
    // correct 20s timeouts that read as a hung application with nothing on screen explaining why. One cached
    // 2s probe collapses that into a sentence. LOCAL IS NEVER ASKED: loopback works with the uplink down, and
    // making the built-in model wait on an internet probe would invent an outage it does not have.
    if (!isLocal(base_url) and net.offline(io, gpa, null)) return err(gpa, net.MSG);
    // HOSTED-provider pacing: honor any active per-host 429 cooldown + the optional RPM cap before sending.
    // Local backends never rate-limit, so they skip it (and keep their long, retry-free timeout).
    if (!isLocal(base_url)) rate.acquire(io, base_url);
    // ...and again once the pacing has let it go: a host's 429 cooldown can hold this call for many seconds, and a
    // Stop pressed in them is one more request nobody wants.
    if (stopRequested()) return err(gpa, STOPPED);
    return postUrl(gpa, io, run_dir, tag, url, key, body, isLocal(base_url), budget_tokens);
}

fn postUrl(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, url: []const u8, key: []const u8, body: []const u8, local: bool, budget_tokens: u32) Reply {
    if (!reserveWorkersAiInput(url, body.len)) return err(gpa, WORKERS_AI_INPUT_LIMIT);
    // Loopback plain-http (a local Ollama): in-process socket. No curl child, none of the scratch files
    // below — the key and body never touch disk or an argv on this path. Mirrors curl semantics: any HTTP
    // status with a body is returned ok=true (callers parse {"error":...} out of the JSON).
    if (httpc.parseLoopbackUrl(url)) |t| {
        switch (httpc.request(io, gpa, .{
            .method = "POST",
            .port = t.port,
            .path = if (t.path.len > 0) t.path else "/",
            .bearer = key,
            .body = body,
            .timeout_s = callTimeoutS(local, budget_tokens),
            .cap = 8 << 20,
        })) {
            .ok => |resp| return .{ .content = resp.body, .ok = true },
            .refused => return err(gpa, ERR_LOCAL_REFUSED),
            .timed_out => return err(gpa, ERR_LOCAL_TIMED_OUT),
            .failed => return err(gpa, ERR_LOCAL_DROPPED),
        }
    }
    // THE KEY NEVER TOUCHES DISK. curl reads this config from its stdin (keyToCurl), so the key is on no file, not
    // even while curl runs. A config file used to sit beside the body for the call's life: the chat engine's scratch
    // dir is the CONVERSATION dir, inside a data dir that is often a synced folder, and a sync client could copy the
    // key out before the call deleted it. Built first, so a key curl's config cannot carry — one that could add curl
    // an option of its own (chatCfg), or one too long for the pipe — fails the call before it writes a thing.
    const cfg = chatCfg(gpa, key, .always) catch |e| return switch (e) {
        error.OutOfMemory => oom(gpa),
        error.StrayKeyByte => err(gpa, KEY_STRAY_BYTE),
    };
    defer gpa.free(cfg);
    if (cfg.len > KEY_CFG_MAX) return err(gpa, KEY_CFG_TOO_LONG);
    const reqpath = callPath(gpa, io, run_dir, POST_BODY, tag, ".json") catch return oom(gpa);
    defer gpa.free(reqpath);
    const lastpath = lastPath(gpa, run_dir, POST_BODY, tag, ".json") catch return oom(gpa);
    defer gpa.free(lastpath);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = reqpath, .data = body }) catch {
        std.Io.Dir.cwd().deleteFile(io, reqpath) catch {};
        return err(gpa, ERR_WRITE_BODY);
    };
    // THE BODY IS THE CALL'S OWN. Calls sharing this dir and tag run at once (callPath), and curl reads the body
    // only when it starts: one .llmreq-<tag>.json for all of them let a sibling's write land first, and this call
    // sent the sibling's prompt. When the call returns, curl has exited and its body becomes .llmreq-<tag>.json,
    // the copy a replay starts from (keepLast). It holds no key.
    defer keepLast(io, reqpath, lastpath);

    const data_at = std.fmt.allocPrint(gpa, "@{s}", .{reqpath}) catch return oom(gpa);
    defer gpa.free(data_at);
    var av: std.ArrayListUnmanaged([]const u8) = .empty;
    defer av.deinit(gpa);
    var tt_buf: [16]u8 = undefined;
    const tt_s = callTimeoutS(local, budget_tokens);
    const tt = std.fmt.bufPrint(&tt_buf, "{d}", .{tt_s}) catch "90";
    // --connect-timeout bounds the DEAD-HOST case on its own: a provider that never completes a TCP/TLS
    // handshake now fails in 20s instead of riding the (now budget-sized) total cap to the wall. This is the
    // only fast-fail available here — see below for why the idle detector cannot live on this path.
    av.appendSlice(gpa, &.{ "curl", "-sS", "--connect-timeout", "20", "--max-time", tt }) catch return oom(gpa);
    // NO --speed-limit/--speed-time HERE, deliberately. This request is NON-streaming: the provider sends zero
    // body bytes for the entire generation and then the whole reply at once. An idle detector cannot tell that
    // apart from a stalled socket, so arming it here would kill exactly the long, healthy generations this
    // change exists to save — it would reintroduce the 90s wall under a different name. Idle detection is only
    // meaningful where bytes flow continuously, i.e. the streamed path (streamAttempt), where it IS armed.
    if (!local) av.appendSlice(gpa, &.{ "--retry", "1", "--retry-delay", "1", "--retry-connrefused", "--retry-all-errors", "--retry-max-time", "3" }) catch return oom(gpa);
    av.appendSlice(gpa, &.{ "-K", "-", "--data-binary", data_at, "-w", STREAM_STAT ++ "%{http_code}", url }) catch return oom(gpa);
    if (builtin.is_test) if (test_before_curl) |hold| hold();
    // --retry-max-time 3 starts no retry after 3 s, so the one attempt that can run its full --max-time ends inside
    // 3 + 1 + tt seconds: the bound's slack covers it.
    var run = runCurl(gpa, io, av.items, cfg, 8 << 20, curlBoundMs(tt_s));
    defer run.deinit(gpa);
    switch (run.end) {
        .exited, .signal => {},
        .unread => return err(gpa, if (run.err.? == error.StdinRefused) ERR_CURL_NO_CONFIG else ERR_CURL_NO_SPAWN),
        .killed => return err(gpa, ERR_CURL_BOUND),
        .overflow => return err(gpa, ERR_CURL_OVERFLOW),
        .unstarted => return err(gpa, ERR_CURL_NO_SPAWN),
    }
    if (!run.ok()) {
        // err() keeps its own copy, so the formatted message is freed here rather than orphaned per failed call.
        const why = std.fmt.allocPrint(gpa, ERR_CURL_EXIT ++ "{s}", .{run.stderr[0..@min(run.stderr.len, 200)]}) catch return err(gpa, ERR_CURL_NONZERO);
        defer gpa.free(why);
        return err(gpa, why);
    }
    // THE STATUS IS PART OF THE ANSWER. Without it a 429 reached the engine as its error body - on Workers AI
    // an envelope with no `choices`, reported as "no choices in LLM response" - and nothing backed off: the
    // next call two seconds later failed the same way and the turn died. Now a 4xx/5xx is named, and a
    // 429/503 puts the host into the cooldown every turn observes (rate.acquire) before anyone retries.
    const stat = splitStat(run.stdout);
    if (stat.code >= 400) {
        if (stat.code == 429 or stat.code == 503 or stat.code == 529) rate.note429(io, url, 0);
        return .{ .content = std.fmt.allocPrint(gpa, "HTTP {d}: {s}", .{ stat.code, run.stdout[0..@min(stat.body_len, 300)] }) catch @constCast("HTTP error"), .ok = false, .status = stat.code };
    }
    const reply = run.stdout;
    run.stdout = &.{}; // the reply's now, not run's to free
    const trimmed = if (stat.body_len < reply.len) (gpa.realloc(reply, stat.body_len) catch reply[0..stat.body_len]) else reply;
    return .{ .content = trimmed, .ok = true, .status = stat.code };
}

/// One-shot system+user completion → the assistant text. Uses the backend's default sampling.
pub fn chat(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key: []const u8, model: []const u8, system: []const u8, user: []const u8, max_tokens: u32) Reply {
    return chatTemp(gpa, io, run_dir, tag, base_url, key, model, system, user, max_tokens, -1);
}

/// As `chat`, but PINS the sampling temperature. `temperature < 0` omits it (backend default = `chat`).
/// The mechanical classifiers (the emotional-flare read, the constitution screens) pass 0 so their verdicts
/// are DETERMINISTIC: the same hive state yields the same label instead of resampling a fresh emotion.
pub fn chatTemp(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key: []const u8, model: []const u8, system: []const u8, user: []const u8, max_tokens: u32, temperature: f32) Reply {
    clearLastError();
    var msgs: std.ArrayListUnmanaged(u8) = .empty;
    defer msgs.deinit(gpa);
    msgs.appendSlice(gpa, "{\"role\":\"system\",\"content\":") catch return oom(gpa);
    jstr(gpa, &msgs, system) catch return oom(gpa);
    msgs.appendSlice(gpa, "},{\"role\":\"user\",\"content\":") catch return oom(gpa);
    jstr(gpa, &msgs, user) catch return oom(gpa);
    msgs.appendSlice(gpa, "}") catch return oom(gpa);
    const mt = effTokens(io, base_url, model, max_tokens);
    const temp_frag = tempFragOwned(gpa, io, model, temperature); // learned-quirk aware (Kimi temp=1, etc.)
    defer gpa.free(temp_frag);
    const pick = reasonOffFor(io, tag, model);
    const think_frag: []const u8 = pick.frag;
    // the operator's reasoning-effort dial, only where no knob goes out (effortFor): "" unarmed, the same bytes as ever
    const effort_frag = effortFor(io, base_url, model, think_frag);
    const body = std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}]{s}{s}{s},\"max_tokens\":{d}}}", .{ model, msgs.items, temp_frag, think_frag, effort_frag, mt }) catch return oom(gpa);
    defer gpa.free(body);
    var s = completeBody(gpa, io, run_dir, tag, base_url, key, model, body, mt);
    defer s.deinit(gpa);
    // stopped while it ran, or refused for a Stop (STOPPED): the failure stands as it is, as in complete() - no knob
    // verdict, no re-send
    if (!s.ok and (std.mem.eql(u8, s.content, STOPPED) or stopRequested())) return err(gpa, s.content);
    if (s.ok and s.reasoning.len > 0) {
        noteReasons(io, model);
        // an auxiliary reply with nothing on the call asking for less reasoning measures the baseline (noteReasonBytes)
        if (pick.knob == .unknown and effort_frag.len == 0 and !keepsReasoning(tag)) noteReasonBytes(io, model, s.reasoning.len);
    }
    // a failure that never reached the knob teaches nothing about it (knobBlindFailure), as in complete()
    if (pick.knob != .unknown and (s.ok or !knobBlindFailure(s.content))) {
        observeReasonOff(io, model, pick, s.ok, s.reasoning.len);
        if (!s.ok and think_frag.len > 0) {
            if (std.mem.replaceOwned(u8, gpa, body, think_frag, "")) |bare| {
                defer gpa.free(bare);
                s.deinit(gpa);
                s = completeBody(gpa, io, run_dir, tag, base_url, key, model, bare, mt);
            } else |_| {}
        }
    }
    // the dial's twin of that re-send (effortResend), as in complete(): never a knob verdict, and only an answered re-send
    // notes a refusal. No ladder follows here, so the body it sent is done with at once.
    if (effortResend(gpa, io, run_dir, tag, base_url, key, model, body, effort_frag, mt, &s)) |bare| gpa.free(bare);
    if (!s.ok) return err(gpa, s.content);
    return .{ .content = gpa.dupe(u8, s.content) catch return oom(gpa), .ok = true };
}

/// VISION-AS-TEXT fallback for machines with no built-in OCR (Linux, or a box missing it): ask a VISION-CAPABLE
/// model to transcribe an image to text. The PNG rides as an OpenAI-style image_url data-URL content part; the
/// assistant's returned text IS the "OCR" — no pixels are persisted, only the text grounds the chat, so it stays
/// vision-as-text at the conversation layer. Returns an empty-ok=false Reply on ANY failure (non-vision model,
/// provider error) so the caller degrades to an image-only tile. An Ollama /v1 base_url accepts the same shape
/// for a LOCAL vision model (llava / qwen-vl / moondream), so the fallback needs no cloud dependency either.
pub fn visionExtract(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key: []const u8, model: []const u8, png_bytes: []const u8, instruction: []const u8, max_tokens: u32) Reply {
    if (png_bytes.len == 0 or model.len == 0) return err(gpa, "vision: no image or model");
    const Enc = std.base64.standard.Encoder;
    const b64 = gpa.alloc(u8, Enc.calcSize(png_bytes.len)) catch return oom(gpa);
    defer gpa.free(b64);
    _ = Enc.encode(b64, png_bytes);
    var msgs: std.ArrayListUnmanaged(u8) = .empty;
    defer msgs.deinit(gpa);
    // OpenAI-compatible multimodal user message: content is an ARRAY of a text part + an image_url data URL.
    msgs.appendSlice(gpa, "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":") catch return oom(gpa);
    jstr(gpa, &msgs, instruction) catch return oom(gpa);
    msgs.appendSlice(gpa, "},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,") catch return oom(gpa);
    msgs.appendSlice(gpa, b64) catch return oom(gpa); // base64 alphabet is JSON-safe — no escaping needed
    msgs.appendSlice(gpa, "\"}}]}") catch return oom(gpa);
    const mt = effTokens(io, base_url, model, max_tokens);
    const body = std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"max_tokens\":{d}}}", .{ model, msgs.items, mt }) catch return oom(gpa);
    defer gpa.free(body);
    var s = completeBody(gpa, io, run_dir, tag, base_url, key, model, body, mt);
    defer s.deinit(gpa);
    if (!s.ok) return err(gpa, s.content);
    return .{ .content = gpa.dupe(u8, s.content) catch return oom(gpa), .ok = true };
}

/// The agentic step: `messages_json` is the inside of "messages":[ … ] (caller-built, grows each turn);
/// `tools_json` is the inside of "tools":[ … ]. Returns the assistant content OR parsed tool_calls.
pub fn complete(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key_in: []const u8, model: []const u8, messages_json: []const u8, tools_json: []const u8, max_tokens: u32, temperature: f32) Step {
    clearLastError();
    // The key this turn already re-resolved for this endpoint and the key the caller holds, if any (KeySwap): the
    // caller's copy may be the one a provider refused an hour ago. Every request below sends `key`.
    const swapped = swappedKey(gpa, base_url, key_in);
    defer if (swapped) |k| freeKey(gpa, k);
    const key: []const u8 = swapped orelse key_in;
    if (isOllama(base_url)) return completeOllamaNative(gpa, io, run_dir, tag, base_url, key, model, messages_json, tools_json, max_tokens, temperature);
    const mt = effTokens(io, base_url, model, max_tokens);
    const temp_frag = tempFragOwned(gpa, io, model, temperature); // learned-quirk aware (Kimi temp=1, etc.)
    defer gpa.free(temp_frag);
    const pick = reasonOffFor(io, tag, model);
    const think_frag: []const u8 = pick.frag;
    // the operator's reasoning-effort dial, only where no knob goes out (effortFor): "" unarmed, the same bytes as ever
    const effort_frag = effortFor(io, base_url, model, think_frag);
    // Learned-quirk pre-echo (the effTemp analog for the reasoning echo): once a model has demanded the
    // echo, every request pre-splices "" into any bare assistant turn BEFORE dispatch — no failed
    // round-trip, at every call site. Callers holding real reasoning text have already echoed it
    // verbatim inline; this fills only what they left bare.
    const msgs_eff: []const u8 = blk: {
        if (reasoningEchoFor(io, model)) {
            if (withReasoningEcho(gpa, messages_json, "")) |spliced| break :blk spliced;
        }
        break :blk messages_json;
    };
    defer if (msgs_eff.ptr != messages_json.ptr) gpa.free(@constCast(msgs_eff));
    const body = if (tools_json.len > 0)
        std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"tools\":[{s}]{s}{s}{s},\"max_tokens\":{d}}}", .{ model, msgs_eff, tools_json, temp_frag, think_frag, effort_frag, mt }) catch return stepErr(gpa, "oom")
    else
        std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}]{s}{s}{s},\"max_tokens\":{d}}}", .{ model, msgs_eff, temp_frag, think_frag, effort_frag, mt }) catch return stepErr(gpa, "oom");
    defer gpa.free(body);
    var step = completeBody(gpa, io, run_dir, tag, base_url, key, model, body, mt);
    // A STOPPED TURN TAKES THE FAILURE AS IT IS. A call that failed while (or because) its turn was stopped goes no
    // further: a failure the Stop caused - its curl killed, the request refused (STOPPED) - is no verdict on the knob,
    // and every path below would put another request on the wire (post() refuses them, but the knob's trial would
    // move first, and the ladder would spend a retry and announce one). A reply that came back is still a reply.
    // A refusal post() already made for a Stop is taken as one without asking again: the engine's predicate is
    // best-effort (a control.jsonl it cannot read answers "no Stop"), and a second read that disagreed with the
    // first would send exactly the requests the refusal was for.
    if (!step.ok and (std.mem.eql(u8, step.content, STOPPED) or stopRequested())) return step;
    // THE REPLY TEACHES THE KNOB. A reply with reasoning marks the model as one that reasons (the trials may
    // begin), and on a knob-free auxiliary call measures how much (the baseline the reducing knob is held to); the
    // reply to a call that carried a candidate or a learned knob confirms or retires it; and a call
    // a provider REJECTED for the knob is retried once without it, so a trial never costs the answer. A failure that
    // never reached the knob (knobBlindFailure: a 401, a 408, a dead transfer, no uplink) does neither: the trial
    // stays where it was, and the ladder below resends the same body.
    if (step.ok and step.reasoning.len > 0) {
        noteReasons(io, model);
        // an auxiliary reply with nothing on the call asking for less reasoning measures the baseline (noteReasonBytes)
        if (pick.knob == .unknown and effort_frag.len == 0 and !keepsReasoning(tag)) noteReasonBytes(io, model, step.reasoning.len);
    }
    if (pick.knob != .unknown and (step.ok or !knobBlindFailure(step.content))) {
        observeReasonOff(io, model, pick, step.ok, step.reasoning.len);
        if (!step.ok and think_frag.len > 0) {
            if (std.mem.replaceOwned(u8, gpa, body, think_frag, "")) |bare| {
                defer gpa.free(bare);
                step.deinit(gpa);
                step = completeBody(gpa, io, run_dir, tag, base_url, key, model, bare, mt);
            } else |_| {}
        }
    }
    // A PROVIDER THAT REFUSES THE DIAL (see ReasoningEffort) costs this call one more request, never the answer: a
    // call that carried it and failed in a way that can be about the dial (effortSuspect: not knob-blind, not a provider
    // hiccup, not an unparsable body, unless the failure names the dial's key) goes again without it (effortResend), the
    // knob's re-send above in the dial's terms. It is no knob verdict (observeReasonOff never sees the dial), and only an
    // ANSWERED re-send notes the model as refusing it, in RAM: a re-send that fails too says nothing about the dial. A
    // Stop never gets here (the return above). The heal and the ladder below then send what was sent last, so a dial
    // taken off stays off for the rest of this call - and the ladder asks the same question of each retry while the
    // dial is still on (see there).
    var dial_bare: ?[]u8 = effortResend(gpa, io, run_dir, tag, base_url, key, model, body, effort_frag, mt, &step);
    defer if (dial_bare) |b| gpa.free(b);
    const sent_effort: []const u8 = if (dial_bare != null) "" else effort_frag;
    // MALFORMED-BODY RECOVERY: the provider rejected our REQUEST as invalid JSON — a conversation turn was
    // serialized broken somewhere upstream (an unterminated content string is the observed shape). Rather
    // than surface a hard error, retry once on a body that parses, and it holds for ANY provider that validates
    // bodies. That body drops ONLY the messages that do not parse (mendMessages) and keeps the ones after them;
    // the intact prefix (safeMessagePrefix) is the fallback when mending leaves nothing sendable. The prefix alone
    // was the whole heal once, and when the broken turn sat early that was nearly the whole conversation: conv
    // cf5c78765 (2026-10-16) answered ~70 calls from its first 13k tokens, without the turn brief, the subtask or a
    // single tool result. The heal is ANNOUNCED either way (a status line through notify, a warn in the log): a
    // request that went out missing part of its conversation is never silent. The corrupt region is dumped to
    // {run_dir}/.malformed-body-{tag} for root-causing (never sent anywhere).
    if (!step.ok and isMalformedBodyError(step.content)) heal: {
        const mended: ?Mended = mendMessages(gpa, msgs_eff, 0) catch null;
        defer if (mended) |m| gpa.free(m.buf);
        const prefix = safeMessagePrefix(gpa, msgs_eff);
        const cands = [_][]const u8{ if (mended) |m| m.buf else "", prefix };
        for (cands, 0..) |safe, ci| {
            if (safe.len == 0) continue;
            // the prefix must be a real cut (a scrubbed mend can be LONGER: U+FFFD is 3 bytes for 1), and never the
            // same body as a mend that just failed
            if (ci == 1 and (safe.len >= msgs_eff.len or (mended != null and std.mem.eql(u8, safe, mended.?.buf)))) continue;
            dumpMalformed(io, run_dir, tag, msgs_eff, if (ci == 0) mended.?.first_drop else safe.len);
            const body2 = if (tools_json.len > 0)
                std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"tools\":[{s}]{s}{s}{s},\"max_tokens\":{d}}}", .{ model, safe, tools_json, temp_frag, think_frag, sent_effort, mt }) catch break :heal
            else
                std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}]{s}{s}{s},\"max_tokens\":{d}}}", .{ model, safe, temp_frag, think_frag, sent_effort, mt }) catch break :heal;
            defer gpa.free(body2);
            var nb: [200]u8 = undefined;
            const note = if (ci == 0 and mended.?.dropped == 0)
                std.fmt.bufPrint(&nb, "the request body held invalid UTF-8: replaced the bad bytes in {d} message(s) and sent it again", .{mended.?.scrubbed}) catch "the request body held invalid UTF-8: replaced the bad bytes"
            else if (ci == 0)
                std.fmt.bufPrint(&nb, "the request body was malformed: dropped {d} corrupt message(s) and sent the rest", .{mended.?.dropped}) catch "the request body was malformed: dropped the corrupt messages"
            else
                std.fmt.bufPrint(&nb, "the request body was malformed: sent only the conversation before its first corrupt message ({d} of {d} bytes)", .{ safe.len, msgs_eff.len }) catch "the request body was malformed: sent only the conversation before its first corrupt message";
            std.log.warn("llm[{s}/{s}] MALFORMED request body healed: {d} -> {d} msg bytes ({s})", .{ tag, model, msgs_eff.len, safe.len, if (ci == 0) "dropped the corrupt messages" else "cut at the first corrupt turn" });
            notify(note);
            var step2 = completeBody(gpa, io, run_dir, tag, base_url, key, model, body2, mt);
            if (step2.ok) {
                step.deinit(gpa);
                return step2;
            }
            step2.deinit(gpa);
            if (stopRequested()) break :heal;
        }
    }
    // FAILURE RETRY: a failed call is retried after a wait, and the wait is announced as a status frame. On a
    // thread with a turn budget (see RETRY_MAX) EVERY failure is retried - an HTTP 200 with an empty `choices`
    // array, a rate limit, a transport drop, and just as much an authentication error or a rejected request:
    // the provider's verdict on a request is not final while its credential can be re-resolved (retry_rekey)
    // and its outage can end, and a turn that dies on the first "no" pays its whole context again to redo the
    // work (measured on Workers AI: one such reply ended a 17-tool turn one step short of its answer; C1,
    // 2026-09-02: three compaction calls failed after minutes of work and the next chat call failed two
    // seconds later, three times, each one ending the turn). The streamed chat path reaches this too
    // (streamAttempt falls back to complete on a broken stream). A 429 has already cooled the host down for
    // every other turn (postUrl -> rate.note429), and a Stop pressed during a wait ends the ladder at once.
    var attempt: usize = 0;
    var fresh_key: ?[]const u8 = null; // a re-resolved credential, kept for this call's retries (and the turn's: rememberKey)
    defer if (fresh_key) |k| freeKey(gpa, k);
    while (!step.ok) : (attempt += 1) {
        // A Stop that landed while the last attempt was out ends the ladder before it plans: no retry is spent and
        // no "retrying in" frame is shown for a retry that would never be sent.
        if (stopRequested()) break;
        const plan = retryPlan(base_url, model, attempt, step.content) orelse break;
        var hb: [128]u8 = undefined;
        var nb: [240]u8 = undefined;
        const note = std.fmt.bufPrint(&nb, "provider failed ({s}): retrying in {d}s ({d}/{d})", .{ errHead(&hb, step.content), plan.wait_s, plan.n, plan.of }) catch "provider failed: retrying";
        std.log.warn("llm[{s}/{s}] {s}", .{ tag, model, note });
        notify(note);
        if (!retryWait(plan.wait_s)) break; // stopped: the failure surfaces now
        if (retry_rekey) |f| {
            if (f(gpa, base_url, fresh_key orelse key)) |k| {
                if (fresh_key) |old| freeKey(gpa, old);
                fresh_key = k;
                // ...and for every later call this turn makes to this endpoint with the key the caller holds, streamed
                // or not: the caller's copy is still the one that was refused (KeySwap)
                rememberKey(gpa, base_url, key_in, k);
                std.log.warn("llm[{s}/{s}] retrying with a re-resolved credential", .{ tag, model });
            }
        }
        const again = completeBody(gpa, io, run_dir, tag, base_url, fresh_key orelse key, model, dial_bare orelse body, mt);
        step.deinit(gpa);
        step = again;
        // THE DIAL'S RE-SEND AT WHICHEVER ATTEMPT THE PROVIDER FIRST REFUSES IT. A first attempt that failed knob-blind
        // (a 401 from a token that expired mid-turn, a 429, a dead transfer) bought no re-send above, so this retry is
        // the first time the provider weighed the dial: asked only of the first answer, every retry after it resent the
        // refused dial - ten refusals and 320 s of waits on a turn's budget, then the call lost and nothing noted, where
        // the same flake with the dial off cost one retry. Once per call (dial_bare), and no budget spent on it: the
        // re-send is the dial's, as the first one is, and its body is what the ladder sends from then on.
        if (dial_bare == null) dial_bare = effortResend(gpa, io, run_dir, tag, base_url, fresh_key orelse key, model, body, effort_frag, mt, &step);
    }
    if (step.ok) noteProviderOk(base_url, model);
    return step;
}

/// curl --retry writes the body of EVERY attempt to stdout: a failed first attempt's error envelope followed
/// by the retry's real answer, back to back, and a parser fed the pair sees garbage after the first object.
/// Observed on Workers AI as `{"errors":[{"message":"AiError: could not route request …","code":4002}],…}`
/// immediately followed by `{"id":…,"choices":[…]}` — the provider HAD answered, and the turn (750 seconds
/// of context in one measured case) was thrown away as "bad LLM response". The answer is the last complete
/// top-level object; everything before it is the history of attempts. String-aware, so a brace inside a
/// content string cannot split an object.
fn lastTopLevelJson(body: []const u8) []const u8 {
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    var start: usize = 0;
    var last_start: ?usize = null;
    var last_end: usize = body.len;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (in_str) {
            if (esc) {
                esc = false;
            } else if (c == '\\') {
                esc = true;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_str = true,
            '{' => {
                if (depth == 0) start = i;
                depth += 1;
            },
            '}' => {
                if (depth > 0) {
                    depth -= 1;
                    if (depth == 0) {
                        last_start = start;
                        last_end = i + 1;
                    }
                }
            },
            else => {},
        }
    }
    if (last_start) |ls| {
        if (ls > 0) return body[ls..last_end];
    }
    return body;
}

test "lastTopLevelJson: a curl --retry pair yields the retry's answer, a lone body is untouched" {
    const pair = "{\"errors\":[{\"message\":\"AiError: could not route request\",\"code\":4002}],\"success\":false}{\"id\":\"x\",\"choices\":[{\"message\":{\"content\":\"PONG\"}}]}";
    try std.testing.expect(std.mem.startsWith(u8, lastTopLevelJson(pair), "{\"id\":\"x\""));
    try std.testing.expect(std.mem.endsWith(u8, lastTopLevelJson(pair), "}}]}"));
    try std.testing.expectEqualStrings("{\"a\":\"}{\"}", lastTopLevelJson("{\"a\":\"}{\"}"));
    try std.testing.expectEqualStrings("{}", lastTopLevelJson("{}"));
    try std.testing.expectEqualStrings("not json at all", lastTopLevelJson("not json at all"));
}

/// The failure texts the UNBUDGETED ladder retries (a thread without a turn budget, or a local endpoint -
/// see RETRY_MAX): the provider answered, but with nothing (empty `choices`), or with a capacity complaint,
/// or the transport dropped. A 4xx about the REQUEST (bad model, bad key, malformed body) is deliberately
/// not on this list — repeating it there would only repeat the answer. A turn's budget retries these and
/// everything else alike.
fn isTransientLlmError(msg: []const u8) bool {
    const needles = [_][]const u8{ "no choices in LLM response", "bad LLM response", "could not route", "curl exit", "429", "rate limit", "rate_limit", "ratelimit", "rate-limit", "overloaded", "capacity", "temporar", "try again", "HTTP 5", "502", "503", "504", "too many", "timed out", "timeout", "Too Many Requests", "server error", "internal error", "upstream" };
    for (needles) |n| if (std.ascii.indexOfIgnoreCase(msg, n) != null) return true;
    return false;
}

test "isTransientLlmError: provider hiccups retry, request errors do not" {
    try std.testing.expect(isTransientLlmError("no choices in LLM response"));
    try std.testing.expect(isTransientLlmError("provider error: 429 Too Many Requests"));
    try std.testing.expect(isTransientLlmError("curl exit: (56) Recv failure"));
    try std.testing.expect(isTransientLlmError("HTTP 429: {\"success\":false,\"errors\":[{\"code\":3040,\"message\":\"rate limited\"}]}"));
    try std.testing.expect(isTransientLlmError("HTTP 503: upstream unavailable"));
    try std.testing.expect(isTransientLlmError("provider error 3040: Too many requests"));
    // a call cut at its own bound (runCurl's `.killed`) is the transport's clock, as a curl (28) is
    try std.testing.expect(isTransientLlmError(ERR_CURL_BOUND));
    try std.testing.expect(!isTransientLlmError("HTTP 400: {\"errors\":[{\"code\":5006,\"message\":\"invalid parameter\"}]}"));
    try std.testing.expect(!isTransientLlmError("provider error: Authentication Fails, Your api key: ****546c is invalid"));
    try std.testing.expect(!isTransientLlmError("provider error: model not found"));
}

/// The valid message prefix (validMessagePrefixLen) further trimmed so it never ENDS on an assistant turn
/// that carries tool_calls: a tool-call turn with its results dropped by the truncation is itself a 400
/// ("assistant tool_calls must be followed by tool messages"), so back up past any such trailing turn to
/// the previous boundary. Bounded loop — at most the whole array. Pure — tested.
fn safeMessagePrefix(gpa: std.mem.Allocator, msgs: []const u8) []const u8 {
    var plen = validMessagePrefixLen(gpa, msgs);
    while (plen > 0) {
        // start of the last object in msgs[0..plen]
        const head = ",{\"role\":";
        const s = std.mem.lastIndexOf(u8, msgs[0..plen], head);
        const obj_start = if (s) |i| i + 1 else 0; // +1 skips the joining comma; 0 for the first object
        const obj = msgs[obj_start..plen];
        const is_asst = std.mem.startsWith(u8, obj, "{\"role\":\"assistant\"");
        if (is_asst and std.mem.indexOf(u8, obj, "\"tool_calls\"") != null) {
            plen = if (s) |i| i else 0; // drop this dangling tool-call turn, end before its comma
            continue;
        }
        break;
    }
    return msgs[0..plen];
}

/// Best-effort dump of a malformed messages payload for offline root-causing — the corrupt turn plus a
/// little context around the truncation point. io-tolerant: a write failure is silently ignored (never
/// blocks the heal). The file is local to the run dir; nothing leaves the machine.
pub fn dumpMalformed(io: std.Io, run_dir: []const u8, tag: []const u8, msgs: []const u8, cut: usize) void {
    var pbuf: [1024]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/.malformed-body-{s}", .{ run_dir, if (tag.len > 0) tag else "chat" }) catch return;
    const lo = if (cut > 400) cut - 400 else 0;
    const hi = @min(msgs.len, cut + 800);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = msgs[lo..hi] }) catch {};
}

fn completeOllamaNative(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key: []const u8, model: []const u8, messages_json: []const u8, tools_json: []const u8, max_tokens: u32, temperature: f32) Step {
    // this path posts through postUrl, past post()'s Stop check: a stopped turn sends nothing here either
    if (stopRequested()) return stepErr(gpa, STOPPED);
    const np: u32 = if (isThinking(model)) @max(max_tokens, NATIVE_THINK_TOKENS) else max_tokens;
    const temp_frag = tempFragOwned(gpa, io, model, temperature); // learned-quirk aware
    defer gpa.free(temp_frag);
    var root = trimSlash(base_url);
    if (std.mem.endsWith(u8, root, "/v1")) root = root[0 .. root.len - 3];

    // When the startup probe measured that this backend's rendering does not bind tool NAMES, render the
    // prompt here and post it verbatim instead. Both conditions are discovered, never assumed: the family
    // comes from /api/show, the verdict from a real completion. If either is absent we fall through to the
    // ordinary /api/chat path below, unchanged.
    if (tools_json.len > 0 and !caps.name_binding_ok and gemma4.canRenderFamily(caps.familyName())) {
        if (completeGemma4Raw(gpa, io, run_dir, tag, base_url, root, key, model, messages_json, tools_json, np, temp_frag)) |step| return step;
        // rendering failed (malformed buffer): fall through rather than lose the turn - unless the turn was stopped
        // while the raw request was out. The fall-through is a second request, and a stopped turn starts none.
        if (stopRequested()) return stepErr(gpa, STOPPED);
    }

    const url = std.fmt.allocPrint(gpa, "{s}/api/chat", .{root}) catch return stepErr(gpa, "oom");
    defer gpa.free(url);
    const body = ollamaNativeBody(gpa, model, messages_json, tools_json, np, effectiveCtx(), temp_frag) catch return stepErr(gpa, "oom");
    defer gpa.free(body);
    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;
    const r = postUrl(gpa, io, run_dir, tag, url, key, body, true, np);
    const t1 = std.Io.Timestamp.now(io, .real);
    if (!r.ok) return .{ .content = r.content, .reasoning = gpa.dupe(u8, "") catch @constCast(""), .calls = &.{}, .ok = false };
    defer gpa.free(r.content);
    const ms: u64 = @intCast(@max(@divTrunc(t1.nanoseconds - t0, std.time.ns_per_ms), 0));
    const step = parseOllamaNative(gpa, base_url, r.content, .{
        .tag = tag,
        .model = model,
        .ms = ms,
        .ts = t1.toSeconds(),
    });
    // the native transport reports its counts inside parseOllamaNative; the record carries the ones
    // the recorder can see without re-parsing, and raw.jsonl keeps the whole response either way
    recordDataset(gpa, tag, model, base_url, body, &step, ms, 0, 0, false);
    return step;
}

/// Post an engine-rendered prompt to /api/generate with raw:true, bypassing the backend's own renderer, and
/// parse the tool calls back out of the raw text ourselves. Returns null when the conversation buffer cannot
/// be rendered, so the caller can fall back to the ordinary chat path.
fn completeGemma4Raw(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, root: []const u8, key: []const u8, model: []const u8, messages_json: []const u8, tools_json: []const u8, np: u32, temp_frag: []const u8) ?Step {
    const prompt = gemma4.renderPrompt(gpa, messages_json, tools_json) catch return null;
    defer gpa.free(prompt);
    const url = std.fmt.allocPrint(gpa, "{s}/api/generate", .{root}) catch return null;
    defer gpa.free(url);

    var pj: std.ArrayListUnmanaged(u8) = .empty;
    defer pj.deinit(gpa);
    jstr(gpa, &pj, prompt) catch return null;
    // raw:true tells Ollama to skip its template entirely and send these bytes through unchanged.
    const body = std.fmt.allocPrint(
        gpa,
        "{{\"model\":\"{s}\",\"prompt\":{s},\"raw\":true,\"stream\":false,\"keep_alive\":\"{s}\"," ++
            "\"options\":{{\"num_predict\":{d},\"num_ctx\":{d},\"stop\":[\"{s}\"]{s}}}}}",
        .{ model, pj.items, OLLAMA_KEEP_ALIVE, np, effectiveCtx(), "<turn|>", temp_frag },
    ) catch return null;
    defer gpa.free(body);

    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;
    const r = postUrl(gpa, io, run_dir, tag, url, key, body, true, np);
    const t1 = std.Io.Timestamp.now(io, .real);
    if (!r.ok) return Step{ .content = r.content, .reasoning = gpa.dupe(u8, "") catch @constCast(""), .calls = &.{}, .ok = false };
    defer gpa.free(r.content);

    const Gen = struct {
        response: ?[]const u8 = null,
        eval_count: ?u64 = 0,
        prompt_eval_count: ?u64 = 0,
        @"error": ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Gen, gpa, r.content, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (parsed.value.@"error") |e| {
        const why = std.fmt.allocPrint(gpa, "provider error: {s}", .{e}) catch return stepErr(gpa, "provider error");
        defer gpa.free(why);
        return stepErr(gpa, why);
    }
    const text = parsed.value.response orelse return null;

    const ms: u64 = @intCast(@max(@divTrunc(t1.nanoseconds - t0, std.time.ns_per_ms), 0));
    if (parsed.value.eval_count) |ec| {
        const pin = parsed.value.prompt_eval_count orelse 0;
        if (isLocal(base_url)) {
            _ = tokens_in_free.fetchAdd(pin, .monotonic);
            _ = tokens_out_free.fetchAdd(ec, .monotonic);
        } else {
            _ = tokens_in.fetchAdd(pin, .monotonic);
            _ = tokens_out.fetchAdd(ec, .monotonic);
        }
        meterTL(pin, ec, 0);
        meterRole(tag, model, base_url, pin, ec, 0, ms);
        _ = calls_made.fetchAdd(1, .monotonic);
        std.log.info("llm[{s}/{s}] {d}ms in={d} out={d} (engine-rendered)", .{ tag, model, ms, pin, ec });
        logCall(t1.toSeconds(), tag, model, base_url, ms, pin, 0, ec);
    }

    var reply = gemma4.parseCompletion(gpa, text) catch return null;
    defer reply.deinit(gpa);

    var calls: std.ArrayListUnmanaged(ToolCall) = .empty;
    for (reply.calls) |c| {
        const id = mintCallId(gpa) catch continue;
        const name = gpa.dupe(u8, c.name) catch {
            gpa.free(id);
            continue;
        };
        const args = gpa.dupe(u8, c.args_json) catch {
            gpa.free(id);
            gpa.free(name);
            continue;
        };
        calls.append(gpa, .{ .id = id, .name = name, .args = args }) catch {
            gpa.free(id);
            gpa.free(name);
            gpa.free(args);
        };
    }
    const step = Step{
        .content = gpa.dupe(u8, reply.content) catch @constCast(""),
        .reasoning = gpa.dupe(u8, reply.thinking) catch @constCast(""),
        .calls = calls.toOwnedSlice(gpa) catch &.{},
        .ok = true,
    };
    // raw_prompt: this path ships a PRE-RENDERED wire-format prompt, not a messages array, so the
    // recorder keeps it verbatim in raw.jsonl instead of inventing an OpenAI example for it.
    recordDataset(gpa, tag, model, base_url, body, &step, @intCast(@max(@divTrunc(t1.nanoseconds - t0, std.time.ns_per_ms), 0)), 0, 0, true);
    return step;
}

/// The num_ctx actually requested: never MORE than the model's probed maximum (asking beyond it is silently
/// clamped or errors depending on backend), and never more than the engine budget (NATIVE_CTX). Unprobed
/// keeps the engine budget verbatim.
fn effectiveCtx() u32 {
    return if (caps.ctx_tokens > 0) @min(NATIVE_CTX, caps.ctx_tokens) else NATIVE_CTX;
}

// keep_alive "2m": once the worker exits, the local model is released a couple minutes later instead of
// Ollama's 5-min default. During the run, every request resets the timer, so it stays loaded.
const OLLAMA_KEEP_ALIVE = "2m";

/// Index of the closing quote of the JSON string whose opening quote is at `open`, or null when it never
/// closes. Escapes are honored, so a `\"` inside the value does not end it.
fn jsonStrEnd(s: []const u8, open: usize) ?usize {
    var i = open + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1; // skip the escaped byte, whatever it is
            continue;
        }
        if (s[i] == '"') return i;
    }
    return null;
}

/// Decode one `arguments` JSON-string token (quotes included) into the object text it encodes. `{}` whenever it
/// is not a well-formed JSON OBJECT — including the truncated `{"path": "src/main.zi` a weak model emits when
/// its call is cut off, which Ollama otherwise rejects a second way (`invalid tool call arguments`). `{}` still
/// names the tool that ran, and the tool RESULT carries the correction the model needs. Owned.
fn argsObjectOwned(gpa: std.mem.Allocator, token: []const u8) ![]u8 {
    const dec = std.json.parseFromSlice([]const u8, gpa, token, .{ .allocate = .alloc_always }) catch
        return gpa.dupe(u8, "{}");
    defer dec.deinit();
    const t = std.mem.trim(u8, dec.value, " \t\r\n");
    if (t.len < 2 or t[0] != '{') return gpa.dupe(u8, "{}");
    // parse rather than brace-count: trailing junk, a bare array, or an unbalanced tail must all read as unusable
    const v = std.json.parseFromSlice(std.json.Value, gpa, t, .{}) catch return gpa.dupe(u8, "{}");
    defer v.deinit();
    if (v.value != .object) return gpa.dupe(u8, "{}");
    return gpa.dupe(u8, t);
}

/// Ollama's NATIVE /api/chat requires `tool_calls[].function.arguments` to be a JSON **object**. Every conv
/// buffer in this codebase is built in the OpenAI wire format, where that same field is a JSON **string** — so
/// replaying a tool call to a LOCAL model shipped `"arguments":"{\"query\":\"…\"}"` and Ollama rejected the
/// WHOLE request: `Value looks like object, but can't find closing '}' symbol`, in ~20ms with zero tokens
/// evaluated. Every local-model turn therefore died on the first round that echoed a tool call back — which
/// reads as "small models can't handle tools" when in fact the model never ran. Hosted providers take the
/// OpenAI path, where the string form is correct, and are left untouched.
///
/// Returns an OWNED copy always, so callers free unconditionally.
fn nativeToolArgs(gpa: std.mem.Allocator, messages_json: []const u8) ![]u8 {
    const needle = "\"arguments\":\"";
    if (std.mem.indexOf(u8, messages_json, needle) == null) return gpa.dupe(u8, messages_json);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (std.mem.indexOf(u8, messages_json[i..], needle)) |rel| {
        const at = i + rel;
        const q = at + needle.len - 1; // the value's opening quote
        const end = jsonStrEnd(messages_json, q) orelse break; // unterminated: ship the tail verbatim
        try out.appendSlice(gpa, messages_json[i..at]);
        try out.appendSlice(gpa, "\"arguments\":");
        const obj = try argsObjectOwned(gpa, messages_json[q .. end + 1]);
        defer gpa.free(obj);
        try out.appendSlice(gpa, obj);
        i = end + 1;
    }
    try out.appendSlice(gpa, messages_json[i..]);
    return out.toOwnedSlice(gpa);
}

fn ollamaNativeBody(gpa: std.mem.Allocator, model: []const u8, messages_json: []const u8, tools_json: []const u8, np: u32, ctx: u32, temp_frag: []const u8) ![]u8 {
    const msgs = try nativeToolArgs(gpa, messages_json); // OpenAI arguments-as-string → native arguments-as-object
    defer gpa.free(msgs);
    return if (tools_json.len > 0)
        std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"tools\":[{s}],\"stream\":false,\"keep_alive\":\"{s}\",\"options\":{{\"num_predict\":{d},\"num_ctx\":{d}{s}}}}}", .{ model, msgs, tools_json, OLLAMA_KEEP_ALIVE, np, ctx, temp_frag })
    else
        std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"stream\":false,\"keep_alive\":\"{s}\",\"options\":{{\"num_predict\":{d},\"num_ctx\":{d}{s}}}}}", .{ model, msgs, OLLAMA_KEEP_ALIVE, np, ctx, temp_frag });
}

/// What the caller knows about a call that the RESPONSE does not carry: which role asked for it, which model
/// served it, and how long it took. Only the usage fold needs it, so it rides as one defaulted struct rather
/// than four more positional parameters (`.{}` in tests, which assert on parsing, not on cost).
const Attrib = struct {
    tag: []const u8 = "",
    model: []const u8 = "",
    base: []const u8 = "", // only the streamed path needs it; the others already hold base_url locally
    ms: u64 = 0,
    ts: i64 = 0,
};

fn parseOllamaNative(gpa: std.mem.Allocator, base_url: []const u8, raw: []const u8, at: Attrib) Step {
    const Resp = struct {
        message: ?struct {
            content: ?[]const u8 = null,
            thinking: ?[]const u8 = null,
            tool_calls: ?[]const struct {
                function: struct { name: []const u8 = "", arguments: std.json.Value = .null },
            } = null,
        } = null,
        done_reason: ?[]const u8 = null,
        eval_count: ?u64 = 0,
        prompt_eval_count: ?u64 = 0,
        @"error": ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Resp, gpa, raw, .{ .ignore_unknown_fields = true }) catch {
        const why = std.fmt.allocPrint(gpa, "bad Ollama response: {s}", .{raw[0..@min(raw.len, 300)]}) catch return stepErr(gpa, "unparseable response");
        defer gpa.free(why);
        return stepErr(gpa, why);
    };
    defer parsed.deinit();
    if (parsed.value.eval_count) |ec| {
        if (isLocal(base_url)) {
            _ = tokens_in_free.fetchAdd(parsed.value.prompt_eval_count orelse 0, .monotonic);
            _ = tokens_out_free.fetchAdd(ec, .monotonic);
        } else {
            _ = tokens_in.fetchAdd(parsed.value.prompt_eval_count orelse 0, .monotonic);
            _ = tokens_out.fetchAdd(ec, .monotonic);
        }
        const pin = parsed.value.prompt_eval_count orelse 0;
        meterTL(pin, ec, 0);
        // Ollama reports no prompt-cache split, so `cached` is 0 here — a local backend re-prefills anyway.
        meterRole(at.tag, at.model, base_url, pin, ec, 0, at.ms);
        _ = calls_made.fetchAdd(1, .monotonic);
        std.log.info("llm[{s}/{s}] {d}ms in={d} out={d}", .{ at.tag, at.model, at.ms, pin, ec });
        logCall(at.ts, at.tag, at.model, base_url, at.ms, pin, 0, ec);
    }
    if (parsed.value.@"error") |e| {
        const why = std.fmt.allocPrint(gpa, "provider error: {s}", .{e}) catch return stepErr(gpa, "provider error");
        defer gpa.free(why);
        return stepErr(gpa, why);
    }
    const msg = parsed.value.message orelse return stepErr(gpa, "no message in Ollama response");

    var calls: std.ArrayListUnmanaged(ToolCall) = .empty;
    if (msg.tool_calls) |tcs| {
        for (tcs) |tc| {
            const args = std.json.Stringify.valueAlloc(gpa, tc.function.arguments, .{}) catch continue;
            calls.append(gpa, .{
                // native /api/chat has no id field — mint one so the client tool bridge can match this call
                .id = mintCallId(gpa) catch {
                    gpa.free(args);
                    continue;
                },
                .name = gpa.dupe(u8, tc.function.name) catch {
                    gpa.free(args);
                    continue;
                },
                .args = args,
            }) catch {
                gpa.free(args);
            };
        }
    }
    const content = gpa.dupe(u8, msg.content orelse "") catch return stepErr(gpa, "oom");
    const reasoning = gpa.dupe(u8, msg.thinking orelse "") catch return stepErr(gpa, "oom");
    const trunc = if (parsed.value.done_reason) |dr| std.mem.eql(u8, dr, "length") else false;
    return .{ .content = content, .reasoning = reasoning, .calls = calls.toOwnedSlice(gpa) catch &.{}, .ok = true, .truncated = trunc };
}

fn parseOllamaVersion(raw: []const u8) bool {
    const V = struct { version: ?[]const u8 = null };
    const parsed = std.json.parseFromSlice(V, std.heap.page_allocator, raw, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    const v = parsed.value.version orelse return false;
    return v.len > 0;
}

fn responseHasReasoning(raw: []const u8) bool {
    const R = struct {
        message: ?struct {
            thinking: ?[]const u8 = null,
            reasoning: ?[]const u8 = null,
        } = null,
        reasoning_content: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(R, std.heap.page_allocator, raw, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    if (parsed.value.message) |msg| {
        if (msg.thinking) |t| if (t.len > 0) return true;
        if (msg.reasoning) |r| if (r.len > 0) return true;
    }
    if (parsed.value.reasoning_content) |rc| if (rc.len > 0) return true;
    return false;
}

pub fn probeCapabilities(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, base_url: []const u8, key: []const u8, model: []const u8) void {
    var host = trimSlash(base_url);
    if (std.mem.endsWith(u8, host, "/v1")) host = host[0 .. host.len - 3];

    const ver_url = std.fmt.allocPrint(gpa, "{s}/api/version", .{host}) catch return;
    defer gpa.free(ver_url);
    const ver: ?[]u8 = blk: {
        // loopback (the common local-Ollama case): in-process socket, no curl child
        if (httpc.parseLoopbackUrl(ver_url)) |t| {
            switch (httpc.request(io, gpa, .{
                .method = "GET",
                .port = t.port,
                .path = if (t.path.len > 0) t.path else "/",
                .timeout_s = 5,
                .cap = 64 << 10,
            })) {
                .ok => |resp| break :blk resp.body,
                else => break :blk null,
            }
        }
        // non-loopback base (hosted/remote): curl still carries the TLS. bounded.run: a reply past the limit hung
        // std.process.run on Windows (see bounded.zig)
        var run = bounded.run(gpa, io, .{ .argv = &.{ "curl", "-sS", "--max-time", "5", ver_url }, .bound_ms = 15_000, .stdout_limit = 64 << 10, .stderr_limit = 4096, .stderr_tail = true });
        defer run.deinit(gpa);
        if (!run.ok()) break :blk null;
        const body = run.stdout;
        run.stdout = &.{};
        break :blk body;
    };
    if (ver == null) return;
    const ver_body = ver.?;
    defer gpa.free(ver_body);

    caps.ollama_native = parseOllamaVersion(ver_body);
    caps.probed = true;

    if (caps.ollama_native) {
        // /api/show is the backend's own capability record: capabilities[] ("tools"/"thinking") replaces the
        // model-NAME heuristics, and model_info's "<arch>.context_length" bounds num_ctx so the engine never
        // requests a window the model cannot serve. Cheap (no model load) and exact.
        const show_url = std.fmt.allocPrint(gpa, "{s}/api/show", .{host}) catch return;
        defer gpa.free(show_url);
        var sbody: std.ArrayListUnmanaged(u8) = .empty;
        defer sbody.deinit(gpa);
        sbody.appendSlice(gpa, "{\"model\":") catch return;
        jstr(gpa, &sbody, model) catch return;
        sbody.appendSlice(gpa, "}") catch return;
        const sr = postUrl(gpa, io, run_dir, "probe-show", show_url, key, sbody.items, true, 0); // metadata read, generates nothing
        if (sr.ok) parseShowCaps(sr.content);
        gpa.free(sr.content);
    }

    // LARGE-TOOL-CALL PROBE: only the ambiguous case is probed (native + tools listed + non-thinking) —
    // thinking models already get fenced writes, and a model without the tools capability never sends
    // structured calls. The verdict is a MODEL property, so it is CACHED across runs (the echo round-trip
    // costs ~75s on a slow local model); a runtime-observed wall overwrites a false pass via
    // recordLargeToolWall — measured behavior always outranks the synthetic probe.
    if (caps.ollama_native and caps.caps_listed and caps.tools and !caps.thinking) {
        if (cachedLargeVerdict(gpa, io, run_dir, model)) |v| {
            caps.tools_ok_large = v;
        } else {
            caps.tools_ok_large = probeLargeToolCall(gpa, io, run_dir, host, key, model);
            storeLargeVerdict(gpa, io, run_dir, model, caps.tools_ok_large);
        }
    }

    // NAME-BINDING PROBE: only worth asking when the backend claims tools AND we could actually take over
    // rendering for the family it reported — a verdict we cannot act on is a wasted model load. Cached per
    // model like the others.
    if (caps.ollama_native and caps.tools and gemma4.canRenderFamily(caps.familyName())) {
        var kb: [160]u8 = undefined;
        const nkey = std.fmt.bufPrint(&kb, "namebind:{s}", .{model}) catch model;
        if (cachedLargeVerdict(gpa, io, run_dir, nkey)) |v| {
            caps.name_binding_ok = v;
        } else {
            caps.name_binding_ok = probeNameBinding(gpa, io, run_dir, host, key, model);
            storeLargeVerdict(gpa, io, run_dir, nkey, caps.name_binding_ok);
        }
        if (!caps.name_binding_ok) std.log.info(
            "llm: backend rendering does not bind tool names for {s} (family {s}) - rendering engine-side",
            .{ model, caps.familyName() },
        );
    }

    if (!caps.ollama_native) {
        // OpenAI-style hosted backend: measure whether a tools-array completion comes back as STRUCTURED
        // tool_calls or as text markup (DeepSeek-style emission). The fence decision must ride measured
        // transport behavior, never the provider's name. Cached per model, same trust bias as the
        // large-call probe: only clear text-emission flips it.
        var kb: [160]u8 = undefined;
        const nkey = std.fmt.bufPrint(&kb, "native:{s}", .{model}) catch model;
        if (cachedLargeVerdict(gpa, io, run_dir, nkey)) |v| {
            caps.tools_native_ok = v;
        } else {
            caps.tools_native_ok = probeHostedToolCall(gpa, io, run_dir, base_url, key, model);
            storeLargeVerdict(gpa, io, run_dir, nkey, caps.tools_native_ok);
        }
        return;
    }

    if (caps.ollama_native and caps.caps_listed) {
        caps.reasoning = caps.thinking; // authoritative record — no need to load the model just to ask it
    } else if (caps.ollama_native) {
        const chat_url = std.fmt.allocPrint(gpa, "{s}/api/chat", .{host}) catch return;
        defer gpa.free(chat_url);
        var msg: std.ArrayListUnmanaged(u8) = .empty;
        defer msg.deinit(gpa);
        msg.appendSlice(gpa, "{\"role\":\"user\",\"content\":") catch return;
        jstr(gpa, &msg, "Reply with the single word ok.") catch return;
        msg.appendSlice(gpa, "}") catch return;
        const body = std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"stream\":false,\"options\":{{\"num_predict\":64}}}}", .{ model, msg.items }) catch return;
        defer gpa.free(body);
        const r = postUrl(gpa, io, run_dir, "probe", chat_url, key, body, true, 64); // matches num_predict above
        if (r.ok) {
            defer gpa.free(r.content);
            if (responseHasReasoning(r.content)) caps.reasoning = true;
        } else {
            gpa.free(r.content);
        }
    }
}

/// Fold an /api/show response into the caps record. capabilities[] is the authoritative tools/thinking
/// classification; model_info's "<arch>.context_length" is the model's real maximum window — the rope-scaling
/// "…original_context_length" sibling (the PRE-scaling window) is ignored.
fn parseShowCaps(raw: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, raw, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object;
    if (root.get("capabilities")) |cv| {
        if (cv == .array) {
            caps.caps_listed = true;
            for (cv.array.items) |item| {
                if (item != .string) continue;
                if (std.mem.eql(u8, item.string, "tools")) caps.tools = true;
                if (std.mem.eql(u8, item.string, "thinking")) caps.thinking = true;
            }
        }
    }
    if (root.get("model_info")) |mv| {
        if (mv == .object) {
            var it = mv.object.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                if (!std.mem.endsWith(u8, k, ".context_length")) continue;
                if (std.mem.endsWith(u8, k, ".original_context_length")) continue;
                if (e.value_ptr.* == .integer and e.value_ptr.*.integer > 0)
                    caps.ctx_tokens = std.math.cast(u32, e.value_ptr.*.integer) orelse std.math.maxInt(u32);
            }
            if (mv.object.get("general.parameter_count")) |pv| {
                if (pv == .integer and pv.integer > 0) caps.param_count = @intCast(pv.integer);
            }
        }
    }
    // details.family is the backend's own statement of the wire format. Taking it from here
    // rather than from the model id means a rename, a fork, or a locally-created variant is
    // classified by what it IS, not by what someone called it.
    if (root.get("details")) |dv| {
        if (dv == .object) {
            if (dv.object.get("family")) |fv| {
                if (fv == .string and fv.string.len > 0) {
                    const n = @min(fv.string.len, caps.family.len);
                    @memcpy(caps.family[0..n], fv.string[0..n]);
                    caps.family_len = @intCast(n);
                }
            }
        }
    }
}

/// The probe-verdict cache lives NEXT TO the run dirs (one backend serves many runs): `<run_dir>/../probe-cache.tsv`,
/// one `model\t0|1` line per model. A miss means "probe it"; the runtime fence flip rewrites a false pass to 0.
fn probeCachePath(gpa: std.mem.Allocator, run_dir: []const u8) ?[]u8 {
    return std.fmt.allocPrint(gpa, "{s}/../probe-cache.tsv", .{run_dir}) catch null;
}

fn cachedLargeVerdict(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, model: []const u8) ?bool {
    const p = probeCachePath(gpa, run_dir) orelse return null;
    defer gpa.free(p);
    const data = std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(64 << 10)) catch return null;
    defer gpa.free(data);
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |ln| {
        var f = std.mem.splitScalar(u8, ln, '\t');
        const m = f.next() orelse continue;
        if (!std.mem.eql(u8, m, model)) continue;
        const v = f.next() orelse continue;
        return std.mem.eql(u8, std.mem.trim(u8, v, " \r"), "1");
    }
    return null;
}

fn storeLargeVerdict(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, model: []const u8, ok: bool) void {
    const p = probeCachePath(gpa, run_dir) orelse return;
    defer gpa.free(p);
    const data = std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(64 << 10)) catch "";
    defer if (data.len > 0) gpa.free(data);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |ln| {
        if (std.mem.trim(u8, ln, " \r").len == 0) continue;
        var f = std.mem.splitScalar(u8, ln, '\t');
        const m = f.next() orelse continue;
        if (std.mem.eql(u8, m, model)) continue; // replaced below
        out.appendSlice(gpa, ln) catch return;
        out.append(gpa, '\n') catch return;
    }
    out.appendSlice(gpa, model) catch return;
    out.append(gpa, '\t') catch return;
    out.appendSlice(gpa, if (ok) "1" else "0") catch return;
    out.append(gpa, '\n') catch return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = out.items }) catch {};
}

/// The RUNTIME fence flip observed a real large-tool-call wall the startup probe missed. Persist the verdict
/// (a model property) so every FUTURE run of this model fences from round 1 instead of re-learning it. The
/// native-transport verdict is flipped + persisted too: on a hosted backend the wall IS the evidence that
/// structured tool_calls cannot be trusted, and fenceWrites' hosted branch reads tools_native_ok.
pub fn recordLargeToolWall(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, model: []const u8) void {
    caps.tools_ok_large = false;
    caps.tools_native_ok = false;
    storeLargeVerdict(gpa, io, run_dir, model, false);
    var kb: [160]u8 = undefined;
    if (std.fmt.bufPrint(&kb, "native:{s}", .{model})) |nkey| {
        storeLargeVerdict(gpa, io, run_dir, nkey, false);
    } else |_| {}
}

/// One real chat completion against a HOSTED OpenAI-style backend carrying a minimal tools array: does the
/// call come back as structured tool_calls? Trust-biased like probeLargeToolCall — a network flake, an
/// unrelated provider error, or a model that just answers in prose stays trusted; ONLY the clear failure
/// signature (the tool call emitted as text/markup in `content`) reports false.
fn probeHostedToolCall(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, base_url: []const u8, key: []const u8, model: []const u8) bool {
    var msg: std.ArrayListUnmanaged(u8) = .empty;
    defer msg.deinit(gpa);
    msg.appendSlice(gpa, "{\"role\":\"user\",\"content\":") catch return true;
    jstr(gpa, &msg, "Call the write_file tool exactly once: path=\"probe.txt\", content=\"probe ok\". Do not reply with prose.") catch return true;
    msg.appendSlice(gpa, "}") catch return true;
    const tool_def = "{\"type\":\"function\",\"function\":{\"name\":\"write_file\",\"description\":\"write a file\",\"parameters\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}}}";
    // temperature 0: measure the backend's MODAL behavior, not a sampling coin-flip. max_tokens leaves
    // room for a hosted reasoning model to think before the call (hidden reasoning eats the budget).
    const body = std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"tools\":[{s}],\"temperature\":0,\"max_tokens\":2048}}", .{ model, msg.items, tool_def }) catch return true;
    defer gpa.free(body);
    const r = post(gpa, io, run_dir, "probe-native", base_url, key, body, 2048); // matches max_tokens above
    defer gpa.free(r.content);
    if (!r.ok) return true; // transport flake ≠ text-emission evidence
    return hostedToolCallVerdict(r.content);
}

fn hostedToolCallVerdict(raw: []const u8) bool {
    const Resp = struct {
        choices: []const struct {
            message: struct {
                content: ?[]const u8 = null,
                tool_calls: ?[]const struct {
                    function: struct { name: []const u8 = "", arguments: []const u8 = "" },
                } = null,
            },
        } = &.{},
        @"error": ?struct { message: []const u8 = "" } = null,
    };
    const parsed = std.json.parseFromSlice(Resp, std.heap.page_allocator, raw, .{ .ignore_unknown_fields = true }) catch return true;
    defer parsed.deinit();
    if (parsed.value.@"error") |e| {
        var buf: [300]u8 = undefined;
        const n = @min(e.message.len, buf.len);
        for (e.message[0..n], 0..) |c, j| buf[j] = std.ascii.toLower(c);
        const low = buf[0..n];
        // an error naming the tool-call machinery is transport evidence; busy/billing/quota is not
        if (std.mem.indexOf(u8, low, "tool") != null or std.mem.indexOf(u8, low, "pars") != null) return false;
        return true;
    }
    if (parsed.value.choices.len == 0) return true;
    const m = parsed.value.choices[0].message;
    if (m.tool_calls) |tcs| {
        if (tcs.len > 0) return true; // structured — the native channel works
    }
    const c = m.content orelse return true;
    // the failure signature: the CALL itself emitted as text/markup instead of a tool_calls entry. "```" is
    // the code-fence shape observed live on gemma-4-12B-coder: asked to CALL write_file it answered with a
    // ```python `def write_file(...)` block — prose containing no '{' at all, which this check used to trust.
    if (std.mem.indexOf(u8, c, "write_file") != null and
        (std.mem.indexOfScalar(u8, c, '{') != null or std.mem.indexOf(u8, c, "<invoke") != null or std.mem.indexOf(u8, c, "tool_calls>") != null or std.mem.indexOf(u8, c, "```") != null)) return false;
    return true;
}

/// Ask the model to echo a file-sized payload through ONE write_file call, and judge whether the backend
/// returned it as a STRUCTURED tool call. The bias is trust: only clear parse-failure evidence (an error
/// naming the tool-call parse, or the call emitted as raw text) reports false; the runtime adaptive fence
/// flip covers whatever the probe misses.
fn probeLargeToolCall(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, host: []const u8, key: []const u8, model: []const u8) bool {
    const chat_url = std.fmt.allocPrint(gpa, "{s}/api/chat", .{host}) catch return true;
    defer gpa.free(chat_url);
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(gpa);
    var lb: [96]u8 = undefined;
    var i: u32 = 1;
    while (i <= 56) : (i += 1) { // ~3.6KB — the size class where the parser wall was observed (~4KB)
        const ln = std.fmt.bufPrint(&lb, "line {d:0>3}: the quick brown fox jumps over the lazy dog 0123456789\n", .{i}) catch break;
        payload.appendSlice(gpa, ln) catch return true;
    }
    var umsg: std.ArrayListUnmanaged(u8) = .empty;
    defer umsg.deinit(gpa);
    umsg.appendSlice(gpa, "Call the write_file tool exactly once: path=\"probe.txt\", content = EXACTLY the text between <BEGIN> and <END>, all lines verbatim. Do not reply with prose.\n<BEGIN>\n") catch return true;
    umsg.appendSlice(gpa, payload.items) catch return true;
    umsg.appendSlice(gpa, "<END>") catch return true;
    var msg: std.ArrayListUnmanaged(u8) = .empty;
    defer msg.deinit(gpa);
    msg.appendSlice(gpa, "{\"role\":\"user\",\"content\":") catch return true;
    jstr(gpa, &msg, umsg.items) catch return true;
    msg.appendSlice(gpa, "}") catch return true;
    const tool_def = "{\"type\":\"function\",\"function\":{\"name\":\"write_file\",\"description\":\"write a file\",\"parameters\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}}}";
    // temperature 0: measure the backend's MODAL behavior, not a sampling coin-flip (at the default temperature
    // the same model alternates between a structured call and the text-emission failure).
    const body = std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"tools\":[{s}],\"stream\":false,\"options\":{{\"num_predict\":2048,\"temperature\":0}}}}", .{ model, msg.items, tool_def }) catch return true;
    defer gpa.free(body);
    const r = postUrl(gpa, io, run_dir, "probe-write", chat_url, key, body, true, 2048); // matches num_predict above
    defer gpa.free(r.content);
    if (!r.ok) return true; // network flake ≠ parser wall
    return largeToolCallVerdict(r.content);
}

/// The probe belt: three ORDINARY snake_case tool names, offered together, asked for one at a time.
///
/// Ordinary names are the whole point, and this was measured the hard way. A nonce name like
/// `nl_probe_echo_q7` is answered CORRECTLY by a backend that is badly broken for real belts — even with
/// twenty nonce tools on the belt — so a nonce probe reports a confident false pass. Belt size is not the
/// trigger either. Name FAMILIARITY is: asked to use `read_file` the model answers `Read`, and `observe`
/// came back across runs as `Observe`, `Inflection`, and `Gemma_29B_16K__memory__observe` — tool namespaces
/// memorised during the model's own agentic fine-tuning, surfacing in place of the name it was handed.
const NameStim = struct { tool: []const u8, ask: []const u8 };
const NAME_PROBE_STIMULI = [_]NameStim{
    .{ .tool = "read_file", .ask = "Read the file notes/todo.txt and tell me the first line." },
    .{ .tool = "observe", .ask = "Store this fact: the CI runner is gh-runner-04." },
    .{ .tool = "stop_process", .ask = "Terminate the process with pid 8123." },
};
const NAME_PROBE_BELT =
    "{\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"description\":\"Read a text file.\"," ++
    "\"parameters\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}}}," ++
    "{\"type\":\"function\",\"function\":{\"name\":\"observe\",\"description\":\"Store one concrete fact.\"," ++
    "\"parameters\":{\"type\":\"object\",\"properties\":{\"fact\":{\"type\":\"string\"}},\"required\":[\"fact\"]}}}," ++
    "{\"type\":\"function\",\"function\":{\"name\":\"stop_process\",\"description\":\"Kill a process by pid.\"," ++
    "\"parameters\":{\"type\":\"object\",\"properties\":{\"pid\":{\"type\":\"integer\"}},\"required\":[\"pid\"]}}}";

/// Does this backend's rendering put the SUPPLIED tool names in front of the model, or does the model answer
/// with names of its own?
///
/// The engine rejects any call naming a tool that is not on the belt, so a substituted name costs the entire
/// turn. Measured over 30 harness drills: 18/30 with five off-belt names through the backend's renderer,
/// against 27/30 with none once the prompt was rendered engine-side.
///
/// A call naming something never offered is positive evidence; no call is inconclusive. The substituted name
/// is not stable between runs, so ANY single sighting flips the verdict — the failure is intermittent, and
/// one occurrence is enough to prefer the path that never shows it.
fn probeNameBinding(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, host: []const u8, key: []const u8, model: []const u8) bool {
    const chat_url = std.fmt.allocPrint(gpa, "{s}/api/chat", .{host}) catch return true;
    defer gpa.free(chat_url);
    for (NAME_PROBE_STIMULI) |st| {
        var msg: std.ArrayListUnmanaged(u8) = .empty;
        defer msg.deinit(gpa);
        msg.appendSlice(gpa, "{\"role\":\"user\",\"content\":") catch return true;
        jstr(gpa, &msg, st.ask) catch return true;
        msg.appendSlice(gpa, "}") catch return true;
        const body = std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"tools\":[{s}],\"stream\":false,\"options\":{{\"num_predict\":200,\"temperature\":0}}}}", .{ model, msg.items, NAME_PROBE_BELT }) catch return true;
        defer gpa.free(body);
        const r = postUrl(gpa, io, run_dir, "probe-name", chat_url, key, body, true, 200); // matches num_predict above
        defer gpa.free(r.content);
        if (!r.ok) continue; // network flake is not binding evidence
        if (!nameBindingVerdict(r.content)) return false;
    }
    return true;
}

/// True unless the reply names a tool that was never offered.
fn nameBindingVerdict(raw: []const u8) bool {
    const Resp = struct {
        message: ?struct {
            tool_calls: ?[]const struct {
                function: struct { name: []const u8 = "" },
            } = null,
        } = null,
        @"error": ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Resp, std.heap.page_allocator, raw, .{ .ignore_unknown_fields = true }) catch return true;
    defer parsed.deinit();
    if (parsed.value.@"error" != null) return true;
    const m = parsed.value.message orelse return true;
    const tcs = m.tool_calls orelse return true; // no call: inconclusive, not evidence
    if (tcs.len == 0) return true;
    for (tcs) |tc| {
        var on_belt = false;
        for (NAME_PROBE_STIMULI) |st| {
            if (std.mem.eql(u8, tc.function.name, st.tool)) on_belt = true;
        }
        if (!on_belt) return false; // named something that was never on the belt
    }
    return true;
}

fn largeToolCallVerdict(raw: []const u8) bool {
    const Resp = struct {
        message: ?struct {
            content: ?[]const u8 = null,
            tool_calls: ?[]const struct {
                function: struct { name: []const u8 = "", arguments: std.json.Value = .null },
            } = null,
        } = null,
        @"error": ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Resp, std.heap.page_allocator, raw, .{ .ignore_unknown_fields = true }) catch return true;
    defer parsed.deinit();
    if (parsed.value.@"error") |e| {
        var buf: [300]u8 = undefined;
        const n = @min(e.len, buf.len);
        for (e[0..n], 0..) |c, j| buf[j] = std.ascii.toLower(c);
        const low = buf[0..n];
        if (std.mem.indexOf(u8, low, "tool") != null or std.mem.indexOf(u8, low, "pars") != null or std.mem.indexOf(u8, low, "closing") != null) return false;
        return true; // an unrelated error (busy/oom) is not parser evidence
    }
    const m = parsed.value.message orelse return true;
    if (m.tool_calls) |tcs| {
        if (tcs.len > 0) return true; // the backend parsed the large call — trustworthy
    }
    const c = m.content orelse return true;
    // the failure signature: the CALL itself came back as raw text instead of a structured tool_calls entry —
    // brace-bearing JSON-ish text, or the fenced-code shape ("```python\ndef write_file(...)") gemma-4-12B-coder
    // answered the probe with, which carries no '{' and used to read as trustworthy.
    if (std.mem.indexOf(u8, c, "write_file") != null and
        (std.mem.indexOfScalar(u8, c, '{') != null or std.mem.indexOf(u8, c, "```") != null)) return false;
    return true;
}

// ---- SELF-HEALING provider quirks -----------------------------------------------------------------------
// Some BYOK models reject a request PARAMETER our default request carries — e.g. Kimi's kimi-k3 accepts only
// temperature=1, and some reasoning models reject `temperature` outright. On such a provider error we read
// the constraint out of the error text, rewrite the request to satisfy it, retry ONCE, and LEARN the quirk
// (per model) so every later request pre-applies it and never pays the failed round-trip again.
//
// Lessons are DURABLE: every learn writes the table through to a small JSONL store and initQuirkStore reads
// it back at process start, so neither a server restart nor a fresh swarm worker re-pays a round-trip the
// engine has already paid once — both process kinds point at the same {data dir} file, so their lessons
// compound. A GENERAL mechanism seeded with the temperature rules — these constraint classes keep appearing
// across vendors (DeepSeek's reasoning_content passback, Anthropic thinking blocks, OpenAI Responses
// reasoning items), so new ones cost one detectQuirk (or predicate) case plus one Quirk field, and the
// store absorbs the field with no migration (see QuirkRec).

const TempRule = enum { keep, force, drop };
const Quirk = struct {
    temp: TempRule = .keep,
    temp_val: f32 = 1.0,
    // Echo the assistant's reasoning_content back on a tool-call turn. Default OFF: the classic
    // deepseek-reasoner 400s if reasoning_content is present in the history, while DeepSeek's newer
    // thinking mode 400s if it is ABSENT on an assistant turn that carried a tool_call ('reasoning_content
    // in the thinking mode must be passed back'). No safe universal default — so it is LEARNED per model
    // from that exact error and remembered, exactly like the temperature rules. The echo itself happens at
    // each agentic loop's message-build layer (chat engine + swarm mind loop — each owns its reasoning
    // text), gated on reasoningEchoFor().
    reasoning_echo: bool = false,
    /// This model spends its whole completion budget on hidden reasoning and returns EMPTY content when the
    /// budget is small. Learned from that exact signature (ok response, no content, reasoning present,
    /// finish_reason "length"), never from the model NAME - the name heuristic in isThinking cannot keep up
    /// with what providers ship, and it silently answered false for a model that was demonstrably reasoning.
    reasoning_budget: bool = false,
    /// This model has been SEEN reasoning (reasoning_content in a reply) - learned from observation, never
    /// from the name or a catalog alone. It starts the reasoning-off trials and doubles the output cap.
    reasons: bool = false,
    /// This model's reasoning has OVERRUN the engine's bounds: a call at or above REASONING_MIN_TOKENS ended cut -
    /// at the output limit, or without an end (a stream the deadline closed) - with reasoning and no answer, no
    /// content and no tool call. Learned from that signature (learnReasoningOverrun: completeBodyH and streamAttempt
    /// see it), never from the name or the catalog. What the reasoning-effort dial's auto setting turns on (see
    /// ReasoningEffort / effortPick). Only ever turns ON, in RAM and through the store merge.
    reasoning_overruns: bool = false,
    /// The knob that silences this model's reasoning on auxiliary calls (see reasonOffFor); `.unknown` while
    /// the candidates are on trial, `.none` once every candidate failed. Persisted TOGETHER with the trial
    /// index below: a retired knob reads `.unknown` exactly like a knob never tried, so without the index the
    /// store merge put the file's stale lesson straight back on every save (see mergeQuirkLocked).
    reason_off: ReasonOff = .unknown,
    /// Index of the next REASON_OFF_CANDIDATES entry to try. Every candidate below it is known dead for this
    /// model - failed on trial, or learned and then seen reasoning again - and is never resurrected by a merge.
    reason_off_trial: u8 = 0,
    /// The knob seen to SHORTEN this model's reasoning without silencing it (a silencing trial whose reply reasoned
    /// at most a REASON_LESS_LEARN_DIV-th of the baseline), sent on the auxiliary calls once every candidate failed
    /// to silence (reason_off == .none, see reasonOffFor). `.unknown` until one is seen; `.none` once the learned one
    /// was dropped (reasoning back past half the baseline, or a rejection) - final, like reason_off's, and what a
    /// store merge never puts a knob back over.
    reason_less: ReasonOff = .unknown,
    /// How much an auxiliary reply of this model reasons when nothing asks it not to, in bytes: an EWMA over
    /// knob-free replies (noteReasonBytes), seeded by the first auxiliary reply seen reasoning (observeReasonOff);
    /// 0 = no sample yet. The reducing knob is learned and held against it.
    reason_bytes: u32 = 0,
};

const QuirkSlot = struct {
    hash: u64 = 0,
    q: Quirk = .{},
    // The model NAME rides in the slot purely so the table can be SERIALIZED: the durable store keys on
    // the name (the hash is an in-process detail — a reseeded hash would orphan a hash-keyed file). A
    // name too long for the buffer keeps its RAM slot but is never persisted (name_len stays 0): skipping
    // beats truncating, which would re-load the lesson under a WRONG key.
    name: [120]u8 = @splat(0),
    name_len: u8 = 0,
};
var quirk_tbl: [128]QuirkSlot = @splat(.{});
var quirk_mtx: std.Io.Mutex = .init;

// The durable half: {data dir}/provider_quirks.jsonl, pointed at once per process by initQuirkStore.
// len=0 (unit tests, init never ran, over-long path) is exactly the historical RAM-only behaviour, and
// every touch of the store is BEST-EFFORT: a missing, torn, or read-only file can cost re-learning a
// lesson — it can never break inference.
const QUIRK_STORE_BASENAME = "provider_quirks.jsonl";
var quirk_store: [1024]u8 = undefined;
var quirk_store_len: usize = 0;

fn slotSetName(e: *QuirkSlot, model: []const u8) void {
    e.name_len = 0;
    if (model.len == 0 or model.len > e.name.len) return;
    @memcpy(e.name[0..model.len], model);
    e.name_len = @intCast(model.len);
}

/// The table slot for `model` (caller holds quirk_mtx): the existing one, else the first free one, else
/// recycle slot 0 rather than lose the newest lesson.
fn slotForLocked(model: []const u8, h: u64) *QuirkSlot {
    for (&quirk_tbl) |*e| if (e.hash == h) return e;
    for (&quirk_tbl) |*e| if (e.hash == 0) {
        e.* = .{ .hash = h };
        slotSetName(e, model);
        return e;
    };
    quirk_tbl[0] = .{ .hash = h };
    slotSetName(&quirk_tbl[0], model);
    return &quirk_tbl[0];
}

fn learnQuirk(io: std.Io, model: []const u8, q: Quirk) void {
    if (model.len == 0) return;
    const h = std.hash.Wyhash.hash(0x9e37, model);
    quirk_mtx.lockUncancelable(io);
    defer quirk_mtx.unlock(io);
    const e = slotForLocked(model, h);
    const changed = e.q.temp != q.temp or e.q.temp_val != q.temp_val;
    e.q.temp = q.temp; // merge: never clobber a learned reasoning_echo when a temp rule lands (or vice versa)
    e.q.temp_val = q.temp_val;
    if (changed) saveQuirksLocked(io); // only a NEW lesson touches the disk — a heal storm re-learning one rule writes once
}

fn quirkFor(io: std.Io, model: []const u8) Quirk {
    if (model.len == 0) return .{};
    const h = std.hash.Wyhash.hash(0x9e37, model);
    quirk_mtx.lockUncancelable(io);
    defer quirk_mtx.unlock(io);
    for (&quirk_tbl) |*e| if (e.hash == h) return e.q;
    return .{};
}

/// The wire shape of ONE durable-store line. Every field except `model` defaults and unknown fields are
/// ignored on parse, so a new constraint class is one added field here: an old engine skips it, a new
/// engine reads an old file — the store never needs a migration. `temp` travels as the tag name (not the
/// enum's integer) so a reordered TempRule can't silently reassign every persisted rule.
const QuirkRec = struct { model: []const u8 = "", temp: []const u8 = "keep", temp_val: f32 = 1.0, reasoning_echo: bool = false, reasoning_budget: bool = false, reasons: bool = false, reason_off: []const u8 = "unknown", reason_off_trial: u8 = 0, reasoning_overruns: bool = false, reason_less: []const u8 = "unknown", reason_bytes: u32 = 0 };

/// Fold one on-disk record into the RAM table (caller holds quirk_mtx). File fields never CLOBBER a live
/// RAM lesson — this process learned from a fresher provider error than anything on disk — they fill gaps:
/// a temp rule lands only where RAM still says .keep, and reasoning_echo only ever turns ON. That same
/// never-lose merge is what makes the save path safe when several processes share the store (see
/// saveQuirksLocked).
///
/// The reasoning-off knob is the one field where "fill the gap" was wrong on its own. A knob this process
/// RETIRED (observeReasonOff: a learned knob answered with reasoning) sits in RAM as `.unknown` - the same
/// value as "never tried" - and the save that was meant to persist the retirement re-reads the file first,
/// where the old lesson still said `template`. The gap-fill put it straight back, the save wrote it straight
/// back out, and the next auxiliary call sent the dead knob again: 65 times on 2026-10-06, every reply blank.
/// So the trial INDEX travels too, the furthest index wins, and a knob either side has already moved past is
/// never adopted - and is dropped from RAM when the file proves a peer moved past it.
fn mergeQuirkLocked(model: []const u8, q: Quirk) void {
    const h = std.hash.Wyhash.hash(0x9e37, model);
    const e = slotForLocked(model, h);
    if (e.q.temp == .keep) {
        e.q.temp = q.temp;
        e.q.temp_val = q.temp_val;
    }
    if (q.reasoning_echo) e.q.reasoning_echo = true;
    if (q.reasoning_budget) e.q.reasoning_budget = true;
    if (q.reasons) e.q.reasons = true;
    if (q.reasoning_overruns) e.q.reasoning_overruns = true;
    if (q.reason_off_trial > e.q.reason_off_trial) e.q.reason_off_trial = q.reason_off_trial;
    // A knob RAM still trusts but a peer has retired (its index is below the merged cursor) is dropped first,
    // so the retirement reaches every process sharing the store, not only the one that saw the reasoning -
    // and a cursor past the last candidate means every one failed, which is `.none`, not "try again".
    if (e.q.reason_off != .unknown and e.q.reason_off != .none and reasonOffIndex(e.q.reason_off) < e.q.reason_off_trial)
        e.q.reason_off = if (e.q.reason_off_trial >= REASON_OFF_CANDIDATES.len) .none else .unknown;
    // Then the file's knob fills a gap, and only if the trials have not already moved past it. `.none` sits at
    // the end of the list (reasonOffIndex), so "every candidate failed" is adopted like any other lesson.
    if (e.q.reason_off == .unknown and q.reason_off != .unknown and reasonOffIndex(q.reason_off) >= e.q.reason_off_trial)
        e.q.reason_off = q.reason_off;
    // The reducing knob: a drop (.none) is final and reaches every process sharing the store, so it wins over any
    // knob either side still holds; short of that the file's knob fills a gap, and the one RAM learned stays. A
    // dropped knob sits in RAM as `.none`, not `.unknown`, which is what keeps a stale file row from putting it back.
    if (q.reason_less == .none) {
        e.q.reason_less = .none;
    } else if (e.q.reason_less == .unknown) {
        e.q.reason_less = q.reason_less;
    }
    // The baseline: this process's own samples stay, the file's fills a gap.
    if (e.q.reason_bytes == 0) e.q.reason_bytes = q.reason_bytes;
}

/// Merge the durable store's parseable lines into the table (caller holds quirk_mtx). Best-effort by
/// design: a missing file is a fresh install, a torn or hand-mangled line is skipped, and either way the
/// lines that DO parse still land.
fn loadQuirksLocked(io: std.Io) void {
    if (quirk_store_len == 0) return;
    const gpa = std.heap.page_allocator;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, quirk_store[0..quirk_store_len], gpa, .limited(256 << 10)) catch return;
    defer gpa.free(raw);
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \r\t");
        if (line.len == 0) continue;
        const p = std.json.parseFromSlice(QuirkRec, gpa, line, .{ .ignore_unknown_fields = true }) catch continue;
        defer p.deinit();
        if (p.value.model.len == 0) continue;
        mergeQuirkLocked(p.value.model, .{
            .temp = std.meta.stringToEnum(TempRule, p.value.temp) orelse .keep,
            .temp_val = p.value.temp_val,
            .reasoning_echo = p.value.reasoning_echo,
            .reasoning_budget = p.value.reasoning_budget,
            .reasons = p.value.reasons,
            .reason_off = std.meta.stringToEnum(ReasonOff, p.value.reason_off) orelse .unknown,
            .reason_off_trial = p.value.reason_off_trial,
            .reasoning_overruns = p.value.reasoning_overruns,
            .reason_less = std.meta.stringToEnum(ReasonOff, p.value.reason_less) orelse .unknown,
            .reason_bytes = p.value.reason_bytes,
        });
    }
}

/// Write the whole table through to the durable store (caller holds quirk_mtx; no-op when uninitialized).
/// Re-reads the file FIRST so the processes sharing one store (the server + every swarm worker) accumulate
/// each other's lessons instead of clobbering them — mergeQuirkLocked keeps this process's RAM authoritative
/// per field. The table is tiny (<=128 lines), so a full rewrite beats append-plus-dedup bookkeeping, and a
/// failed write just leaves the previous file to re-learn from.
fn saveQuirksLocked(io: std.Io) void {
    if (quirk_store_len == 0) return;
    loadQuirksLocked(io);
    const gpa = std.heap.page_allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);
    for (&quirk_tbl) |*e| {
        if (e.hash == 0 or e.name_len == 0) continue;
        out.appendSlice(gpa, "{\"model\":") catch return;
        jstr(gpa, &out, e.name[0..e.name_len]) catch return;
        var tail: [320]u8 = undefined;
        // The knob AND its trial cursor: `.none` is written as itself now (an older engine reading it falls back
        // to .unknown, which is what it always saw), because "every candidate failed" is a lesson worth keeping.
        // reasoning_overruns, then the reducing knob and the baseline it is held to, ride last: an older engine
        // ignores the fields and, when it saves, drops them (its own record has no such lesson), which is the
        // never-lose merge's one-way door for a field it predates.
        const t = std.fmt.bufPrint(&tail, ",\"temp\":\"{s}\",\"temp_val\":{d},\"reasoning_echo\":{s},\"reasoning_budget\":{s},\"reasons\":{s},\"reason_off\":\"{s}\",\"reason_off_trial\":{d},\"reasoning_overruns\":{s},\"reason_less\":\"{s}\",\"reason_bytes\":{d}}}\n", .{
            @tagName(e.q.temp),
            e.q.temp_val,
            if (e.q.reasoning_echo) "true" else "false",
            if (e.q.reasoning_budget) "true" else "false",
            if (e.q.reasons) "true" else "false",
            @tagName(e.q.reason_off),
            e.q.reason_off_trial,
            if (e.q.reasoning_overruns) "true" else "false",
            @tagName(e.q.reason_less),
            e.q.reason_bytes,
        }) catch return;
        out.appendSlice(gpa, t) catch return;
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = quirk_store[0..quirk_store_len], .data = out.items }) catch {};
}

/// Point the learned-quirk table at its durable file ({dir}/provider_quirks.jsonl) and load every lesson
/// any previous process saved — the step that makes the self-healing STICK: without it each process pays
/// one failed round-trip per model per constraint all over again. Called once at boot by BOTH process
/// kinds that dispatch LLM calls (the server for the chat engine + sched, each swarm worker in run.zig),
/// pointed at the same data dir so their lessons compound. Unit tests never call it, so learn/lookup in
/// tests stays RAM-only exactly as before.
pub fn initQuirkStore(io: std.Io, dir: []const u8) void {
    quirk_mtx.lockUncancelable(io);
    defer quirk_mtx.unlock(io);
    quirk_store_len = 0;
    const path = std.fmt.bufPrint(&quirk_store, "{s}/" ++ QUIRK_STORE_BASENAME, .{dir}) catch return;
    quirk_store_len = path.len;
    _ = std.Io.Dir.cwd().createDirPathStatus(io, dir, .default_dir) catch {};
    loadQuirksLocked(io);
}

/// Learn that THIS model requires reasoning_content to be echoed back on tool-call turns (DeepSeek thinking
/// mode). Merges into any existing slot so a temperature rule already learned for the model survives. Both
/// agentic loops (chat engine, swarm mind loop) call this the moment the provider returns the "must be
/// passed back" error, then retry.
pub fn learnReasoningEcho(io: std.Io, model: []const u8) void {
    if (model.len == 0) return;
    const h = std.hash.Wyhash.hash(0x9e37, model);
    quirk_mtx.lockUncancelable(io);
    defer quirk_mtx.unlock(io);
    const e = slotForLocked(model, h);
    const changed = !e.q.reasoning_echo;
    e.q.reasoning_echo = true;
    if (changed) saveQuirksLocked(io);
}

/// Does this model need its reasoning echoed back on tool-call turns? (Learned; false until proven.)
pub fn reasoningEchoFor(io: std.Io, model: []const u8) bool {
    return quirkFor(io, model).reasoning_echo;
}

/// Learn that THIS model starves its own answer: it spends the whole completion budget on hidden reasoning
/// and returns EMPTY content unless the budget is generous. Learned from the observed signature, never from
/// the model name - see the Quirk field for why the name heuristic is not good enough.
pub fn learnReasoningBudget(io: std.Io, model: []const u8) void {
    if (model.len == 0) return;
    const h = std.hash.Wyhash.hash(0x9e37, model);
    quirk_mtx.lockUncancelable(io);
    defer quirk_mtx.unlock(io);
    const e = slotForLocked(model, h);
    const changed = !e.q.reasoning_budget;
    e.q.reasoning_budget = true;
    if (changed) saveQuirksLocked(io);
}

/// Does this model need room to reason before it will answer at all? (Learned; false until proven.)
pub fn reasoningBudgetFor(io: std.Io, model: []const u8) bool {
    return quirkFor(io, model).reasoning_budget;
}

/// Learn that THIS model's reasoning has overrun the engine's bounds (Quirk.reasoning_overruns): a call that already
/// had the reasoning floor, or more, ended cut with reasoning and no answer. Called by the two places that see a
/// reply end (completeBodyH, streamAttempt); the reasoning-effort dial's auto setting reads it (effortPick). The
/// evidence includes reasoning, so the model is marked as seen reasoning too, which the pick also requires.
pub fn learnReasoningOverrun(io: std.Io, model: []const u8) void {
    if (model.len == 0) return;
    const h = std.hash.Wyhash.hash(0x9e37, model);
    const changed = blk: {
        quirk_mtx.lockUncancelable(io);
        defer quirk_mtx.unlock(io);
        const e = slotForLocked(model, h);
        const changed = !e.q.reasoning_overruns;
        e.q.reasoning_overruns = true;
        e.q.reasons = true;
        if (changed) saveQuirksLocked(io);
        break :blk changed;
    };
    if (changed) std.log.info("llm[{s}] the reasoning overran a call's bounds (reasoning, no answer, cut at or past the reasoning floor): the reasoning-effort dial's auto setting sends low to this model from here on", .{model});
}

/// Has this model's reasoning overrun a call's bounds? (Learned; false until seen.)
pub fn reasoningOverrunsFor(io: std.Io, model: []const u8) bool {
    return quirkFor(io, model).reasoning_overruns;
}

/// Is this provider error the thinking-mode "reasoning_content must be passed back" constraint? The chat
/// engine and the swarm mind loop check this at their message-build layers (llm.zig cannot heal it — the
/// reasoning text was dropped upstream, not mangled in the body). Case-insensitive; both key phrases sit
/// near the front of the real error.
pub fn isReasoningEchoError(msg: []const u8) bool {
    var lb: [512]u8 = undefined;
    const n = @min(msg.len, lb.len);
    const m = std.ascii.lowerString(lb[0..n], msg[0..n]);
    return std.mem.indexOf(u8, m, "reasoning_content") != null and
        (std.mem.indexOf(u8, m, "passed back") != null or std.mem.indexOf(u8, m, "thinking mode") != null);
}

/// Is this the provider telling us OUR OWN request body is not valid JSON? (DeepSeek: "Failed to parse the
/// request body as JSON: messages[7].?: expected `,` or `}` at line 1 column 18060".) It means an assistant
/// or user turn in the conversation buffer was serialized MALFORMED — an unterminated content string, most
/// often — so the whole request is rejected. Distinct from a bad RESPONSE (our own "bad LLM response"
/// prefix): this is the provider parsing the REQUEST. Case-insensitive; the two spellings providers use are
/// "parse the request body" and the bare "invalid json" / "expected , or }" a stricter gateway returns.
pub fn isMalformedBodyError(msg: []const u8) bool {
    var lb: [512]u8 = undefined;
    const n = @min(msg.len, lb.len);
    const m = std.ascii.lowerString(lb[0..n], msg[0..n]);
    if (std.mem.indexOf(u8, m, "parse the request body") != null) return true;
    if (std.mem.indexOf(u8, m, "invalid json") != null or std.mem.indexOf(u8, m, "invalid_json") != null) return true;
    // "expected ',' or '}'" plus a messages[..] cursor is DeepSeek's exact phrasing for a broken turn.
    return std.mem.indexOf(u8, m, "messages[") != null and std.mem.indexOf(u8, m, "expected") != null;
}

/// Does `[msgs]` parse as a JSON array? Wraps the messages-array CONTENT in brackets and validates. The
/// wrap alloc is the price of using the real parser — brace-counting cannot be trusted here, because an
/// UNTERMINATED content string mid-array leaves the remaining braces free to rebalance coincidentally
/// (observed live: a broken turn's tail happened to re-close inside the trailing "tools" array, so a
/// structural scan declared the whole broken body "valid"). Only a real parse is sound.
fn messagesArrayParses(gpa: std.mem.Allocator, msgs: []const u8) bool {
    const doc = std.fmt.allocPrint(gpa, "[{s}]", .{msgs}) catch return false;
    defer gpa.free(doc);
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, doc, .{}) catch return false;
    parsed.deinit();
    return true;
}

/// The largest PREFIX of a serialized messages array (`{...},{...},…` — the inside of "messages":[ … ])
/// that is well-formed JSON, in bytes. Candidate cut points are the turn boundaries (`,{"role":` — a raw,
/// unescaped head, which a properly-escaped string value can never contain), tested LARGEST-first with the
/// real JSON parser; the first prefix that parses wins. Returns msgs.len when the whole array is already
/// clean. 0 when not even the first turn parses. O(turns) parses — only ever run on the malformed-body heal
/// path, which is rare. Needs an allocator for the parse. Tested against a real captured corruption.
pub fn validMessagePrefixLen(gpa: std.mem.Allocator, msgs: []const u8) usize {
    if (messagesArrayParses(gpa, msgs)) return msgs.len;
    // Walk boundaries from the end backward: the last `,{"role":` whose preceding prefix parses is the cut.
    var end = msgs.len;
    while (std.mem.lastIndexOf(u8, msgs[0..end], ",{\"role\":")) |at| {
        if (messagesArrayParses(gpa, msgs[0..at])) return at;
        end = at; // shrink the search window past this failed boundary
    }
    return 0; // not even the first turn is well-formed
}

/// THE TURN EDGES OF A LIVE BUFFER. A conversation buffer is message objects joined by commas, and every object
/// after the first opens on the raw head `,{"role":` - bytes no properly escaped string value can hold (jstr escapes
/// every quote; see nextMissingEchoOffset). So the boundaries are found by that head alone, even in a buffer one
/// message of which is corrupt: the heads on either side of a broken string are still real.
pub const MSG_HEAD = ",{\"role\":";

/// How many message objects `buf` holds. A buffer that opens on a bare object (`{"role":...`) counts it; a slice
/// that opens on its comma (`,{"role":...`) counts by heads alone. Pure - tested.
pub fn msgCount(buf: []const u8) usize {
    var n: usize = if (buf.len > 0 and !std.mem.startsWith(u8, buf, MSG_HEAD)) 1 else 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, buf, pos, MSG_HEAD)) |at| {
        n += 1;
        pos = at + MSG_HEAD.len;
    }
    return n;
}

/// Where the first `n` messages of `buf` end (where message n+1 opens), or buf.len when `buf` holds no more than `n`.
/// A FREEZE LINE KEPT AS A COUNT survives what a byte offset does not: a heal rewrites messages IN PLACE - the
/// reasoning echo splices `,"reasoning_content":""` into every bare assistant turn, and any quirk learned for any
/// model later may add or strip a field the same way - so an offset saved before one runs lands inside a message,
/// while the number of messages before it stays exact (no heal adds or removes a message). Measured on conv
/// cf5c78765 (deepseek-v4-flash, 2026-10-16): the pass-entry echo grew the prefix by those 23 bytes, the turn's
/// saved offset cut the TURN BRIEF 23 bytes short of its closing quote, and ~70 calls went out unparsable. Pure - tested.
pub fn msgEdge(buf: []const u8, n: usize) usize {
    if (n == 0) return 0;
    var seen: usize = if (buf.len > 0 and !std.mem.startsWith(u8, buf, MSG_HEAD)) 1 else 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, buf, pos, MSG_HEAD)) |at| {
        if (seen == n) return at;
        seen += 1;
        pos = at + MSG_HEAD.len;
    }
    return buf.len;
}

/// Is `off` a turn edge of `buf`: its start, its end, or the head of a message? Pure - tested.
pub fn onMsgEdge(buf: []const u8, off: usize) bool {
    if (off == 0 or off == buf.len) return true;
    if (off > buf.len) return false;
    return std.mem.startsWith(u8, buf[off..], MSG_HEAD);
}

/// `off` when it is a turn edge, else the next edge after it (buf.len when none follows). Pure - tested.
pub fn nextMsgEdge(buf: []const u8, off: usize) usize {
    if (off >= buf.len) return buf.len;
    if (onMsgEdge(buf, off)) return off;
    return std.mem.indexOfPos(u8, buf, off, MSG_HEAD) orelse buf.len;
}

/// What mendMessages made of a broken buffer: a gpa-owned copy holding every message that parses and still pairs,
/// how many messages it dropped, where the first dropped one began (an offset into the INPUT, for the dump), and how
/// many of the input's first `edge_msgs` messages survived, so a caller's freeze line can follow the drop.
/// `scrubbed` counts the messages that parsed once their invalid UTF-8 was replaced (scrubUtf8Copy): kept, not dropped.
pub const Mended = struct { buf: []u8, dropped: usize, scrubbed: usize = 0, first_drop: usize, edge_msgs: usize };

/// A copy of `s` with every byte that does not begin a valid UTF-8 sequence replaced by U+FFFD - the repair jstr makes
/// as it serializes (see there), for bytes that reached a buffer without it: http.jstr, which builds the chat
/// engine's buffer, copies bytes >= 0x80 as they come, and the strict parser refuses a message that holds them.
fn scrubUtf8Copy(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            try out.append(gpa, c);
            i += 1;
            continue;
        }
        if (std.unicode.utf8ByteSequenceLength(c)) |len| {
            if (i + len <= s.len) {
                if (std.unicode.utf8Decode(s[i .. i + len])) |_| {
                    try out.appendSlice(gpa, s[i .. i + len]);
                    i += len;
                    continue;
                } else |_| {}
            }
        } else |_| {}
        try out.appendSlice(gpa, "\u{FFFD}");
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// The role a message piece's head names (`{"role":"tool"` -> "tool"), read from the raw head, so a piece whose
/// body is corrupt still says what it was. "" for a piece with no recognizable head.
fn pieceRole(piece: []const u8) []const u8 {
    const p = if (std.mem.startsWith(u8, piece, ",")) piece[1..] else piece;
    const h = "{\"role\":\"";
    if (!std.mem.startsWith(u8, p, h)) return "";
    const e = std.mem.indexOfScalarPos(u8, p, h.len, '"') orelse return "";
    return p[h.len..e];
}

/// MEND A BROKEN BUFFER BY THE MESSAGE, NOT BY THE PREFIX. Every message is checked on its own with the real parser
/// (the heads cut the buffer into messages; see MSG_HEAD) and only the ones that do not parse are dropped - the
/// messages AFTER a broken one are kept. The prefix truncation (validMessagePrefixLen) drops everything after the
/// first broken turn instead, and when that turn sits in the turn's frozen prefix that is the whole working span: on
/// conv cf5c78765 every call after the cut went out as the system prompt and the user's first request, with no
/// brief, no subtask and no tool result, and the model restarted the task ~70 times. A dropped message can strand a
/// tool round, which is its own 400 ("tool_calls must be followed by tool messages"), so a round is kept WHOLE or not
/// at all: an assistant tool_calls turn goes with its results when any of them, or it, is lost, and a tool result
/// whose announcement is gone goes too. null: every message parses (send it as it is). error.Irreparable: none does.
/// Pure - tested.
pub fn mendMessages(gpa: std.mem.Allocator, buf: []const u8, edge_msgs: usize) error{ OutOfMemory, Irreparable }!?Mended {
    var starts: std.ArrayListUnmanaged(usize) = .empty;
    defer starts.deinit(gpa);
    if (buf.len > 0 and !std.mem.startsWith(u8, buf, MSG_HEAD)) try starts.append(gpa, 0);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, buf, pos, MSG_HEAD)) |at| {
        try starts.append(gpa, at);
        pos = at + MSG_HEAD.len;
    }
    const n = starts.items.len;
    if (n == 0) return null;
    const pieces = try gpa.alloc([]const u8, n);
    defer gpa.free(pieces);
    const keep = try gpa.alloc(bool, n);
    defer gpa.free(keep);
    var owned: std.ArrayListUnmanaged([]u8) = .empty; // the scrubbed copies pieces[] points into
    defer {
        for (owned.items) |o| gpa.free(o);
        owned.deinit(gpa);
    }
    var any_bad = false;
    var scrubbed: usize = 0;
    for (starts.items, 0..) |s, i| {
        const e = if (i + 1 < n) starts.items[i + 1] else buf.len;
        const obj = if (std.mem.startsWith(u8, buf[s..e], ",")) buf[s + 1 .. e] else buf[s..e];
        pieces[i] = obj;
        const is_obj = std.mem.startsWith(u8, std.mem.trimStart(u8, obj, " \t\r\n"), "{");
        keep[i] = is_obj and try std.json.validate(gpa, obj);
        // MIS-ENCODED IS NOT BROKEN: a message whose only fault is invalid UTF-8 is repaired, never dropped - a
        // lenient provider would have read it with the same replacement characters.
        if (!keep[i] and is_obj and !std.unicode.utf8ValidateSlice(obj)) {
            const clean = try scrubUtf8Copy(gpa, obj);
            owned.append(gpa, clean) catch {
                gpa.free(clean);
                return error.OutOfMemory;
            };
            if (try std.json.validate(gpa, clean)) {
                pieces[i] = clean;
                keep[i] = true;
                scrubbed += 1;
            }
        }
        if (!keep[i]) any_bad = true;
    }
    if (!any_bad and scrubbed == 0) return null;

    // ROUNDS, KEPT WHOLE OR NOT AT ALL - asked only when a message was dropped: a buffer that needed nothing but its
    // encoding repaired keeps every message it had.
    const Call = struct { id: []const u8 = "" };
    const Shape = struct { tool_call_id: []const u8 = "", tool_calls: ?[]const Call = null };
    var i: usize = if (any_bad) 0 else n;
    while (i < n) {
        const role = pieceRole(pieces[i]);
        if (std.mem.eql(u8, role, "tool")) {
            keep[i] = false; // a result no assistant turn right before it announced
            i += 1;
            continue;
        }
        if (!std.mem.eql(u8, role, "assistant")) {
            i += 1;
            continue;
        }
        var k = i + 1;
        while (k < n and std.mem.eql(u8, pieceRole(pieces[k]), "tool")) k += 1;
        if (!keep[i]) {
            for (i + 1..k) |j| keep[j] = false; // its announcement is gone: every result after it is an orphan
            i = k;
            continue;
        }
        const ann = std.json.parseFromSlice(Shape, gpa, pieces[i], .{ .ignore_unknown_fields = true }) catch null;
        defer if (ann) |a| a.deinit();
        const calls: []const Call = if (ann) |a| (a.value.tool_calls orelse &.{}) else &.{};
        if (calls.len == 0) {
            for (i + 1..k) |j| keep[j] = false; // a plain turn announces nothing: results after it are orphans
            i = k;
            continue;
        }
        var whole = true;
        for (i + 1..k) |j| {
            if (!keep[j]) whole = false;
        }
        if (whole) {
            for (calls) |c| {
                var answered = false;
                for (i + 1..k) |j| {
                    const res = std.json.parseFromSlice(Shape, gpa, pieces[j], .{ .ignore_unknown_fields = true }) catch continue;
                    defer res.deinit();
                    if (c.id.len == 0 or std.mem.eql(u8, res.value.tool_call_id, c.id)) {
                        answered = true;
                        break;
                    }
                }
                if (!answered) whole = false;
            }
        }
        if (!whole) {
            for (i..k) |j| keep[j] = false;
        }
        i = k;
    }

    var dropped: usize = 0;
    var first_drop: usize = buf.len;
    var edge_kept: usize = 0;
    for (keep, 0..) |kp, j| {
        if (!kp) {
            dropped += 1;
            if (first_drop == buf.len) first_drop = starts.items[j];
        } else if (j < edge_msgs) edge_kept += 1;
    }
    if (dropped == n) return error.Irreparable;
    // Same shape as the input: a buffer that opened on a bare object still does, a slice that opened on its comma
    // still does.
    const lead_comma = std.mem.startsWith(u8, buf, MSG_HEAD);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    for (keep, 0..) |kp, j| {
        if (!kp) continue;
        if (out.items.len > 0 or lead_comma) try out.append(gpa, ',');
        try out.appendSlice(gpa, pieces[j]);
    }
    return .{ .buf = try out.toOwnedSlice(gpa), .dropped = dropped, .scrubbed = scrubbed, .first_drop = first_drop, .edge_msgs = edge_kept };
}

test "turn edges: a message-count freeze line survives the in-place echo heal that strands a byte offset (conv cf5c78765)" {
    const gpa = std.testing.allocator;
    // The incident's prefix: system, the first exchange (a PLAIN assistant turn), the request, then the TURN BRIEF.
    const prefix = "{\"role\":\"system\",\"content\":\"sys\"}" ++
        ",{\"role\":\"user\",\"content\":\"hello\"}" ++
        ",{\"role\":\"assistant\",\"content\":\"Hey Gary.\"}" ++
        ",{\"role\":\"user\",\"content\":\"build a marketplace app in php\"}" ++
        ",{\"role\":\"system\",\"content\":\"TURN BRIEF ... WATCH FOR: PHP, Composer, or a database server may not be installed\"}";
    const buf = prefix ++ ",{\"role\":\"user\",\"content\":\"subtask 4\"}";
    try std.testing.expectEqual(@as(usize, 6), msgCount(buf));
    const frozen_len = prefix.len;
    const frozen_msgs = msgCount(prefix);
    try std.testing.expectEqual(@as(usize, 5), frozen_msgs);
    try std.testing.expectEqual(frozen_len, msgEdge(buf, frozen_msgs));
    try std.testing.expectEqual(@as(usize, 0), msgEdge(buf, 0));
    try std.testing.expectEqual(buf.len, msgEdge(buf, 6));
    try std.testing.expectEqual(buf.len, msgEdge(buf, 99));

    // The pass-entry heal: the "" echo spliced into every bare assistant turn, the prefix's own included.
    const healed = withReasoningEcho(gpa, buf, "").?;
    defer gpa.free(healed);
    try std.testing.expectEqual(buf.len + ",\"reasoning_content\":\"\"".len, healed.len);
    try std.testing.expectEqual(@as(usize, 6), msgCount(healed)); // no heal adds or removes a message
    // The saved byte offset is now INSIDE the brief - where the incident's fold cut it open...
    try std.testing.expect(!onMsgEdge(healed, frozen_len));
    // ...while the count still names the brief's end exactly, and the catch snaps the stale offset to it.
    const edge = msgEdge(healed, frozen_msgs);
    try std.testing.expectEqual(frozen_len + 23, edge);
    try std.testing.expect(onMsgEdge(healed, edge));
    try std.testing.expectEqual(edge, nextMsgEdge(healed, frozen_len));

    // A fold at each: cut, then append the net's note. Only the stale cut leaves a message that does not parse.
    const note = ",{\"role\":\"assistant\",\"content\":\"CONTINUATION (Gary's 4tope)\"}";
    const good_cut = try std.mem.concat(gpa, u8, &.{ healed[0..edge], note });
    defer gpa.free(good_cut);
    try std.testing.expect((try mendMessages(gpa, good_cut, 0)) == null);
    const stale_cut = try std.mem.concat(gpa, u8, &.{ healed[0..frozen_len], note });
    defer gpa.free(stale_cut);
    const m = (try mendMessages(gpa, stale_cut, 0)).?;
    defer gpa.free(m.buf);
    try std.testing.expectEqual(@as(usize, 1), m.dropped); // the brief, cut open
    try std.testing.expect(std.mem.endsWith(u8, m.buf, note)); // and the note after it is KEPT, not truncated away
    try std.testing.expect(std.mem.indexOf(u8, m.buf, "TURN BRIEF") == null);

    // a slice opening on its comma: counted by heads, edges relative to it
    const slice = ",{\"role\":\"user\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"b\"}";
    try std.testing.expectEqual(@as(usize, 2), msgCount(slice));
    try std.testing.expectEqual(std.mem.lastIndexOf(u8, slice, MSG_HEAD).?, msgEdge(slice, 1));
    try std.testing.expectEqual(@as(usize, 0), msgCount(""));
}

test "mendMessages: only the broken messages go, tool rounds stay whole, invalid UTF-8 is repaired rather than dropped" {
    const gpa = std.testing.allocator;
    const sys = "{\"role\":\"system\",\"content\":\"sys\"}";
    const q = ",{\"role\":\"user\",\"content\":\"q\"}";
    const next = ",{\"role\":\"user\",\"content\":\"next\"}";
    const ann2 = ",{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"a\",\"type\":\"function\",\"function\":{\"name\":\"x\",\"arguments\":\"{}\"}},{\"id\":\"b\",\"type\":\"function\",\"function\":{\"name\":\"y\",\"arguments\":\"{}\"}}]}";
    const res_a = ",{\"role\":\"tool\",\"tool_call_id\":\"a\",\"content\":\"A\"}";
    const res_b = ",{\"role\":\"tool\",\"tool_call_id\":\"b\",\"content\":\"B\"}";
    const res_b_broken = ",{\"role\":\"tool\",\"tool_call_id\":\"b\",\"content\":\"B is cut op";
    const broken_user = ",{\"role\":\"user\",\"content\":\"cut op";

    // clean: nothing to mend
    try std.testing.expect((try mendMessages(gpa, sys ++ q ++ ann2 ++ res_a ++ res_b ++ next, 0)) == null);

    // a broken RESULT takes its whole round with it (announcement + the sibling result), nothing else
    {
        const m = (try mendMessages(gpa, sys ++ q ++ ann2 ++ res_a ++ res_b_broken ++ next, 0)).?;
        defer gpa.free(m.buf);
        try std.testing.expectEqualStrings(sys ++ q ++ next, m.buf);
        try std.testing.expectEqual(@as(usize, 3), m.dropped);
    }
    // a broken ANNOUNCEMENT orphans its results: they go too
    {
        const ann_broken = ",{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"a\"";
        const m = (try mendMessages(gpa, sys ++ q ++ ann_broken ++ res_a ++ next, 0)).?;
        defer gpa.free(m.buf);
        try std.testing.expectEqualStrings(sys ++ q ++ next, m.buf);
    }
    // once mending, a round missing an answer goes whole as well (b announced, only a answered)
    {
        const m = (try mendMessages(gpa, sys ++ broken_user ++ ann2 ++ res_a ++ next, 0)).?;
        defer gpa.free(m.buf);
        try std.testing.expectEqualStrings(sys ++ next, m.buf);
        try std.testing.expectEqual(@as(usize, 3), m.dropped);
    }
    // the freeze line follows the drop: of the first 2 messages (sys + the broken one) 1 survives
    {
        const m = (try mendMessages(gpa, sys ++ broken_user ++ q ++ next, 2)).?;
        defer gpa.free(m.buf);
        try std.testing.expectEqual(@as(usize, 1), m.edge_msgs);
        try std.testing.expectEqual(sys.len, msgEdge(m.buf, m.edge_msgs));
        try std.testing.expectEqual(sys.len, m.first_drop); // the first drop began right after sys
    }
    // invalid UTF-8 (a cp1252 apostrophe from a tool) is REPAIRED: kept, with U+FFFD, and nothing dropped
    {
        const m = (try mendMessages(gpa, sys ++ ",{\"role\":\"user\",\"content\":\"it\x92s\"}" ++ next, 0)).?;
        defer gpa.free(m.buf);
        try std.testing.expectEqual(@as(usize, 0), m.dropped);
        try std.testing.expectEqual(@as(usize, 1), m.scrubbed);
        try std.testing.expect(std.unicode.utf8ValidateSlice(m.buf));
        try std.testing.expect(std.mem.indexOf(u8, m.buf, "it\u{FFFD}s") != null);
        try std.testing.expectEqual(@as(usize, 3), msgCount(m.buf));
    }
    // a slice opening on its comma keeps that shape
    {
        const m = (try mendMessages(gpa, q ++ broken_user ++ next, 0)).?;
        defer gpa.free(m.buf);
        try std.testing.expectEqualStrings(q ++ next, m.buf);
    }
    // nothing parses: irreparable
    try std.testing.expectError(error.Irreparable, mendMessages(gpa, "{\"role\":\"user\",\"content\":\"x", 0));
}

/// The exact head of an assistant object as BOTH agentic loops serialize it (the chat engine's tool-call
/// turn builder and the swarm mind loop's structured branch). Shared with reasoningSpliceOffset so the
/// reasoning_content splice lands right after `"assistant"`, byte-for-byte in step with the builders —
/// if a builder's serialization changes, this must change with it (the splice searches these exact bytes).
pub const ASSISTANT_OBJ_HEAD = ",{\"role\":\"assistant\"";

/// Where to splice a `,"reasoning_content":...` into a LIVE conversation buffer: right after the head of
/// the most recent assistant object, but ONLY when that object is a tool-call turn that has not already
/// echoed its reasoning. Read from the current buffer (not a saved offset) so mid-loop buffer rewrites
/// (the chat engine's compactWorking) cannot stale it. null ⇒ nothing to heal (no tool-call turn, or
/// already echoed). Pure — tested.
pub fn reasoningSpliceOffset(buf: []const u8) ?usize {
    const a0 = std.mem.lastIndexOf(u8, buf, ASSISTANT_OBJ_HEAD) orelse return null;
    const obj = buf[a0..]; // from this assistant object to the end (its tool_calls + the tool results after it)
    if (std.mem.indexOf(u8, obj, "\"tool_calls\"") == null) return null; // a plain turn (e.g. a compaction summary)
    if (std.mem.indexOf(u8, obj, "\"reasoning_content\"") != null) return null; // already carries it
    return a0 + ASSISTANT_OBJ_HEAD.len;
}

/// The next assistant object at or after `from` that has not echoed its reasoning: returns the splice
/// offset (right after the object head). Each object's extent runs to the next raw `,{"role":` head (or
/// the buffer end) — raw head bytes cannot occur inside a JSON string value because jstr escapes every
/// quote, so this walks true turn boundaries only. EVERY assistant turn counts, not just tool-call
/// turns: the newer thinking-mode enforcement rejects a request when ANY assistant message lacks the
/// field — PLAIN replayed-history turns included (the multi-turn failure opencode hit in
/// anomalyco/opencode#24104; their landed fix injects the echo on all assistant history messages). A
/// slice that STARTS with an assistant object (msgTail strips the leading comma) is matched too.
/// Pure — tested.
pub fn nextMissingEchoOffset(buf: []const u8, from: usize) ?usize {
    var pos = from;
    while (pos < buf.len) {
        var a0: usize = undefined;
        var body: usize = undefined;
        if (pos == 0 and std.mem.startsWith(u8, buf, ASSISTANT_OBJ_HEAD[1..])) {
            a0 = 0;
            body = ASSISTANT_OBJ_HEAD.len - 1;
        } else if (std.mem.indexOfPos(u8, buf, pos, ASSISTANT_OBJ_HEAD)) |i| {
            a0 = i;
            body = i + ASSISTANT_OBJ_HEAD.len;
        } else return null;
        const end = std.mem.indexOfPos(u8, buf, body, ",{\"role\":") orelse buf.len;
        const obj = buf[a0..end];
        if (std.mem.indexOf(u8, obj, "\"reasoning_content\"") == null) return body;
        pos = end;
    }
    return null;
}

/// Build a COPY of `conv` with `,"reasoning_content":...` spliced into EVERY bare assistant turn
/// (nextMissingEchoOffset — plain turns included, see its doc): the newest bare turn gets `reasoning`
/// VERBATIM (even when empty), every other one the EMPTY echo — their reasoning text is gone (each loop
/// saves only the newest turn's, and replayed history never had it). "" is the faithful filler, not a
/// placeholder guess: DeepSeek itself returns `reasoning_content: ""` on some turns and expects exactly
/// that passed back (opencode #24146 removed its SDK's truthy guards for this very reason, and #24250
/// injects "" on all replayed assistant history — both landed against the live API). null ⇒ nothing to
/// splice (no bare assistant turn) — send the original. Serves both the in-place heals (the caller swaps
/// its conv for the copy) and a single dispatch to a FALLBACK rung whose model needs the echo while the
/// conv was built for the primary's quirks — there the caller's conv must stay primary-shaped (the
/// classic reasoner 400s on the echo's PRESENCE, so the echo cannot simply be built in for everyone).
/// Pure — tested.
/// A COPY of `body` with its "max_tokens" value replaced. Used by the starved-reasoning heal to retry the
/// same request with room to think. null when the field is absent or the copy fails - the caller then keeps
/// the original result rather than inventing one.
fn withMaxTokens(gpa: std.mem.Allocator, body: []const u8, n: u32) ?[]u8 {
    const key = "\"max_tokens\":";
    const at = std.mem.lastIndexOf(u8, body, key) orelse return null;
    const vs = at + key.len;
    var ve = vs;
    while (ve < body.len and body[ve] >= '0' and body[ve] <= '9') ve += 1;
    if (ve == vs) return null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    out.appendSlice(gpa, body[0..vs]) catch return null;
    out.print(gpa, "{d}", .{n}) catch return null;
    out.appendSlice(gpa, body[ve..]) catch return null;
    return out.toOwnedSlice(gpa) catch null;
}

pub fn withReasoningEcho(gpa: std.mem.Allocator, conv: []const u8, reasoning: []const u8) ?[]u8 {
    var last: usize = 0; // offset of the NEWEST bare turn — the one the saved reasoning belongs to
    var scan: usize = 0;
    var any = false;
    while (nextMissingEchoOffset(conv, scan)) |off| {
        last = off;
        scan = off;
        any = true;
    }
    if (!any) return null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    blk: {
        var prev: usize = 0;
        scan = 0;
        while (nextMissingEchoOffset(conv, scan)) |off| {
            out.appendSlice(gpa, conv[prev..off]) catch break :blk;
            out.appendSlice(gpa, ",\"reasoning_content\":") catch break :blk;
            jstr(gpa, &out, if (off == last) reasoning else "") catch break :blk;
            prev = off;
            scan = off;
        }
        out.appendSlice(gpa, conv[prev..]) catch break :blk;
        return out.toOwnedSlice(gpa) catch break :blk;
    }
    out.deinit(gpa);
    return null;
}

/// Read a PARAM-CONSTRAINT quirk out of a provider's error message (case-insensitive). null = not a
/// constraint we know how to heal. Seeded with the temperature rules: the observed Kimi "only 1 is allowed"
/// case (pin to 1) and the common reasoning-model "temperature unsupported" case (drop it). Pure — tested.
fn detectQuirk(msg: []const u8) ?Quirk {
    var lb: [220]u8 = undefined;
    const n = @min(msg.len, lb.len);
    const m = std.ascii.lowerString(lb[0..n], msg[0..n]);
    if (std.mem.indexOf(u8, m, "temperature") == null) return null;
    // pinned to a value: "only 1 is allowed", "must be 1", "only the default (1)", "equal to 1". Trailing
    // spaces on the "1" tokens keep them from matching "10"/"1.5" etc. (a word boundary without a regex).
    if (std.mem.indexOf(u8, m, "1 is allowed") != null or std.mem.indexOf(u8, m, "only 1 ") != null or
        std.mem.indexOf(u8, m, "must be 1 ") != null or std.mem.indexOf(u8, m, "must be 1.") != null or
        std.mem.indexOf(u8, m, "default (1)") != null or std.mem.indexOf(u8, m, "equal to 1") != null)
        return .{ .temp = .force, .temp_val = 1.0 };
    // rejected OUTRIGHT (not a range/clamp constraint): "does not support temperature", "temperature is not
    // supported", "unsupported", and "temperature is deprecated for this model." (Anthropic's 400 for every
    // Claude model since Opus 4.7: sampling parameters were retired, and before this phrase was read every call
    // to them failed unhealed). Deliberately NOT "cannot"/"not allowed" — those also phrase clamp limits
    // ("temperature cannot exceed 2"), where dropping the field is the wrong (and permanently-learned) fix.
    if (std.mem.indexOf(u8, m, "not support") != null or std.mem.indexOf(u8, m, "unsupported") != null or
        std.mem.indexOf(u8, m, "does not accept") != null or std.mem.indexOf(u8, m, "deprecated") != null)
        return .{ .temp = .drop };
    return null;
}

/// The model id inside a request body (`"model":"…"`), or null. Pure — tested.
fn bodyModel(body: []const u8) ?[]const u8 {
    const k = "\"model\":\"";
    const s = (std.mem.indexOf(u8, body, k) orelse return null) + k.len;
    const e = std.mem.indexOfScalarPos(u8, body, s, '"') orelse return null;
    return body[s..e];
}

/// Rewrite `body` to satisfy `q`; gpa-owned new body, or null when nothing would change (so no wasted
/// retry). Pure string surgery on the engine-built JSON (its shape is predictable). Tested.
fn applyQuirk(gpa: std.mem.Allocator, body: []const u8, q: Quirk) ?[]u8 {
    switch (q.temp) {
        .keep => return null,
        .force => {
            var vb: [24]u8 = undefined;
            // whole numbers clean ("1" not "1.00" — some providers demand exactly "1"). The >=0 and <1e6
            // bounds keep @intFromFloat from panicking in ReleaseSafe on a negative/huge value (matches
            // tempFragOwned); today temp_val is only ever 1.0, but a future detectQuirk case might differ.
            const vs = if (q.temp_val == @floor(q.temp_val) and q.temp_val >= 0 and q.temp_val < 1_000_000)
                std.fmt.bufPrint(&vb, "{d}", .{@as(u64, @intFromFloat(q.temp_val))}) catch return null
            else
                std.fmt.bufPrint(&vb, "{d:.2}", .{q.temp_val}) catch return null;
            var out: std.ArrayListUnmanaged(u8) = .empty;
            defer out.deinit(gpa); // frees the buffer on an early `return null`; toOwnedSlice empties `out` first, so success frees nothing
            if (std.mem.indexOf(u8, body, "\"temperature\":")) |ti| {
                const after = ti + "\"temperature\":".len;
                var e = after;
                while (e < body.len and body[e] != ',' and body[e] != '}') e += 1;
                if (std.mem.eql(u8, body[after..e], vs)) return null; // already the required value
                out.appendSlice(gpa, body[0..after]) catch return null;
                out.appendSlice(gpa, vs) catch return null;
                out.appendSlice(gpa, body[e..]) catch return null;
            } else {
                const close = std.mem.lastIndexOfScalar(u8, body, '}') orelse return null;
                out.appendSlice(gpa, body[0..close]) catch return null;
                out.appendSlice(gpa, ",\"temperature\":") catch return null;
                out.appendSlice(gpa, vs) catch return null;
                out.appendSlice(gpa, body[close..]) catch return null;
            }
            return out.toOwnedSlice(gpa) catch null;
        },
        .drop => {
            const ti = std.mem.indexOf(u8, body, "\"temperature\":") orelse return null; // nothing to drop
            var start = ti;
            var e = ti + "\"temperature\":".len;
            while (e < body.len and body[e] != ',' and body[e] != '}') e += 1;
            if (start > 0 and body[start - 1] == ',') {
                start -= 1; // consume the leading comma with the field
            } else if (e < body.len and body[e] == ',') {
                e += 1; // temperature was first → consume the trailing comma instead
            }
            var out: std.ArrayListUnmanaged(u8) = .empty;
            defer out.deinit(gpa); // frees the buffer on an early `return null`; toOwnedSlice empties `out` first, so success frees nothing
            out.appendSlice(gpa, body[0..start]) catch return null;
            out.appendSlice(gpa, body[e..]) catch return null;
            return out.toOwnedSlice(gpa) catch null;
        },
    }
}

/// On a provider error, try to heal a PARAM constraint: detect it, rewrite + retry ONCE, and learn the quirk
/// so future requests pre-apply it. Returns the healed Step, or null when the error is not a quirk we can fix.
fn healParamError(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key: []const u8, model: []const u8, body: []const u8, budget_tokens: u32, err_text: []const u8) ?Step {
    const q = detectQuirk(err_text) orelse return null;
    const healed = applyQuirk(gpa, body, q) orelse return null;
    defer gpa.free(healed);
    if (bodyModel(body)) |m| learnQuirk(io, m, q); // remember for every future request to this model
    // The healed body asks for the SAME output budget (a quirk rewrite touches params, not max_tokens), so the
    // retry keeps the original deadline — a heal must not silently shrink a large moment's timeout.
    return completeBodyH(gpa, io, run_dir, tag, base_url, key, model, healed, budget_tokens, false); // retry once, never re-heal
}

/// Effective temperature for `model` after any LEARNED quirk (<0 ⇒ omit the field).
fn effTemp(io: std.Io, model: []const u8, temperature: f32) f32 {
    const q = quirkFor(io, model);
    return switch (q.temp) {
        .force => q.temp_val,
        .drop => -1,
        .keep => temperature,
    };
}

/// Build the `,"temperature":N` body fragment for `model`, applying any learned quirk and emitting whole
/// numbers cleanly (some providers reject "1.00" where they demand exactly "1"). gpa-owned + freeable;
/// empty slice = omit the field (caller passed <0, or the model is known to reject temperature).
fn tempFragOwned(gpa: std.mem.Allocator, io: std.Io, model: []const u8, temperature: f32) []u8 {
    const t = effTemp(io, model, temperature);
    if (t < 0) return gpa.dupe(u8, "") catch @constCast("");
    var vb: [24]u8 = undefined;
    const vs = if (t == @floor(t) and t >= 0 and t < 1_000_000)
        std.fmt.bufPrint(&vb, "{d}", .{@as(u64, @intFromFloat(t))}) catch "1"
    else
        std.fmt.bufPrint(&vb, "{d:.2}", .{t}) catch "1";
    return std.fmt.allocPrint(gpa, ",\"temperature\":{s}", .{vs}) catch (gpa.dupe(u8, "") catch @constCast(""));
}

/// `model` rides alongside `body` (which already carries it) purely so the usage fold can ATTRIBUTE the call:
/// re-parsing it back out of the request JSON would be the same string by a longer road.
fn completeBody(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key: []const u8, model: []const u8, body: []const u8, budget_tokens: u32) Step {
    return completeBodyH(gpa, io, run_dir, tag, base_url, key, model, body, budget_tokens, true);
}

/// TRANSPORT-LEVEL echo heal — the universal backstop beneath EVERY llm call site in the engine (chat,
/// swarm, aux, and any future caller), the reasoning-echo twin of healParamError above: detect the
/// thinking-mode "must be passed back" rejection, LEARN the quirk for this model, splice the "" echo into
/// every bare assistant turn of the request body (withReasoningEcho works on the whole body — the
/// assistant objects inside "messages":[…] carry the same byte shape, and jstr-escaped string values can
/// never fake a turn head), and retry ONCE. Callers that hold real reasoning text still pre-echo it
/// VERBATIM at build time — required, because the current round's echo is validated unmodified — while
/// this backstop repairs bare PRESENCE for everything else (replayed plain history, aux msgTail slices,
/// turns shaped for another model's quirks). null = not this constraint, or nothing bare to splice — the
/// error surfaces unchanged. Learning is deliberately unconditional on the splice landing: even a failed
/// retry leaves every later dispatch to this model pre-splicing (see complete()).
fn healEchoError(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key: []const u8, model: []const u8, body: []const u8, budget_tokens: u32, err_text: []const u8) ?Step {
    if (!isReasoningEchoError(err_text)) return null;
    learnReasoningEcho(io, model);
    const healed = withReasoningEcho(gpa, body, "") orelse return null;
    defer gpa.free(healed);
    return completeBodyH(gpa, io, run_dir, tag, base_url, key, model, healed, budget_tokens, false); // retry once, never re-heal
}

fn completeBodyH(gpa: std.mem.Allocator, io: std.Io, run_dir: []const u8, tag: []const u8, base_url: []const u8, key: []const u8, model: []const u8, body: []const u8, budget_tokens: u32, heal_ok: bool) Step {
    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;
    const r = post(gpa, io, run_dir, tag, base_url, key, body, budget_tokens);
    const t1 = std.Io.Timestamp.now(io, .real);
    const call_ms = @divTrunc(t1.nanoseconds - t0, std.time.ns_per_ms);
    if (!r.ok) {
        // HTTP-level error (some providers return the constraint here, not in a JSON error field) — try to heal.
        if (heal_ok) {
            if (healParamError(gpa, io, run_dir, tag, base_url, key, model, body, budget_tokens, r.content)) |s| {
                gpa.free(r.content);
                return s;
            }
            if (healEchoError(gpa, io, run_dir, tag, base_url, key, model, body, budget_tokens, r.content)) |s| {
                gpa.free(r.content);
                return s;
            }
        }
        return .{ .content = r.content, .reasoning = gpa.dupe(u8, "") catch @constCast(""), .calls = &.{}, .ok = false };
    }
    defer gpa.free(r.content);

    const Resp = struct {
        choices: []const struct {
            message: struct {
                content: ?[]const u8 = null,
                reasoning: ?[]const u8 = null,
                reasoning_content: ?[]const u8 = null,
                tool_calls: ?[]const struct {
                    id: []const u8 = "",
                    function: struct { name: []const u8 = "", arguments: []const u8 = "" },
                } = null,
                // a decline in words (OpenAI's chat completions)
                refusal: ?[]const u8 = null,
            },
            finish_reason: ?[]const u8 = null,
        } = &.{},
        // Cache-hit reporting is provider-dialect: OpenAI nests usage.prompt_tokens_details.cached_tokens;
        // DeepSeek reports top-level usage.prompt_cache_hit_tokens; Moonshot/Kimi top-level usage.cached_tokens.
        // Parse all three so "is provider prompt caching actually working?" is answerable from our own meters.
        usage: ?struct {
            prompt_tokens: u64 = 0,
            completion_tokens: u64 = 0,
            prompt_cache_hit_tokens: u64 = 0,
            cached_tokens: u64 = 0,
            prompt_tokens_details: ?struct { cached_tokens: u64 = 0 } = null,
        } = null,
        @"error": ?struct { message: []const u8 = "" } = null,
        // Cloudflare's envelope: {"success":false,"errors":[{"code":N,"message":"..."}]} - no `error`, no
        // `choices`, and until now reported as "no choices in LLM response".
        errors: ?[]const struct { code: i64 = 0, message: []const u8 = "" } = null,
    };
    // An account refusal from Agent Garrett's relay keeps its mark and its sentence whole: the ladder stops at
    // once and the chat says where to buy credits (accountStopMessage), where a provider error is retried.
    if (accountStop(r.content)) |refusal| return stepErr(gpa, refusal);
    const parsed = std.json.parseFromSlice(Resp, gpa, lastTopLevelJson(r.content), .{ .ignore_unknown_fields = true }) catch {
        const why = std.fmt.allocPrint(gpa, "bad LLM response: {s}", .{r.content[0..@min(r.content.len, 300)]}) catch return stepErr(gpa, "unparseable response");
        defer gpa.free(why);
        return stepErr(gpa, why);
    };
    defer parsed.deinit();
    var ds_in: u64 = 0; // this call's token counts, hoisted for the dataset record at the tail
    var ds_out: u64 = 0;
    if (parsed.value.usage) |u| {
        const nested: u64 = if (u.prompt_tokens_details) |d| d.cached_tokens else 0;
        const cached = @max(nested, @max(u.prompt_cache_hit_tokens, u.cached_tokens));
        ds_in = u.prompt_tokens;
        ds_out = u.completion_tokens;
        if (isLocal(base_url)) {
            _ = tokens_in_free.fetchAdd(u.prompt_tokens, .monotonic);
            _ = tokens_out_free.fetchAdd(u.completion_tokens, .monotonic);
        } else {
            _ = tokens_in.fetchAdd(u.prompt_tokens, .monotonic);
            _ = tokens_out.fetchAdd(u.completion_tokens, .monotonic);
            _ = tokens_cached.fetchAdd(cached, .monotonic);
        }
        meterTL(u.prompt_tokens, u.completion_tokens, cached);
        meterRole(tag, model, base_url, u.prompt_tokens, u.completion_tokens, cached, @intCast(@max(call_ms, 0)));
        _ = calls_made.fetchAdd(1, .monotonic);
        // WHERE THE SECONDS GO — one line per completed call: purpose tag, the MODEL that served it (under a
        // trio the tag alone no longer implies the model), provider latency, and the token split (cached = the
        // provider-cache share of `in`). This is the flight recorder for "some models run incredibly slow":
        // provider wall-time per call vs. our own engine gaps between the lines. It goes to stderr for a live
        // tail AND, via logCall, to a durable per-call log that survives the process.
        std.log.info("llm[{s}/{s}] {d}ms in={d} (cached {d}) out={d}", .{ tag, model, call_ms, u.prompt_tokens, cached, u.completion_tokens });
        logCall(t1.toSeconds(), tag, model, base_url, @intCast(@max(call_ms, 0)), u.prompt_tokens, cached, u.completion_tokens);
    } else {
        std.log.info("llm[{s}/{s}] {d}ms (no usage in response)", .{ tag, model, call_ms });
    }
    if (parsed.value.@"error") |e| {
        // a JSON error field (HTTP 200 with an {"error":…} body, as Kimi returns) — try to heal the constraint.
        if (heal_ok) {
            if (healParamError(gpa, io, run_dir, tag, base_url, key, model, body, budget_tokens, e.message)) |s| return s;
            if (healEchoError(gpa, io, run_dir, tag, base_url, key, model, body, budget_tokens, e.message)) |s| return s;
        }
        const why = std.fmt.allocPrint(gpa, "provider error: {s}", .{e.message}) catch return stepErr(gpa, "provider error");
        defer gpa.free(why);
        return stepErr(gpa, why);
    }
    if (parsed.value.errors) |es| if (es.len > 0) {
        const why = std.fmt.allocPrint(gpa, "provider error {d}: {s}", .{ es[0].code, es[0].message[0..@min(es[0].message.len, 200)] }) catch return stepErr(gpa, "provider error");
        defer gpa.free(why);
        return stepErr(gpa, why);
    };
    if (parsed.value.choices.len == 0) return stepErr(gpa, "no choices in LLM response");
    const msg = parsed.value.choices[0].message;

    var calls: std.ArrayListUnmanaged(ToolCall) = .empty;
    if (msg.tool_calls) |tcs| {
        for (tcs) |tc| {
            calls.append(gpa, .{
                // spec-compliant providers always send an id; mint for the odd one that omits it, so the
                // client tool bridge (which matches results BY id) never sees an unanswerable call
                .id = (if (tc.id.len > 0) gpa.dupe(u8, tc.id) else mintCallId(gpa)) catch continue,
                .name = gpa.dupe(u8, tc.function.name) catch continue,
                .args = gpa.dupe(u8, tc.function.arguments) catch continue,
            }) catch {};
        }
    }
    const content = gpa.dupe(u8, msg.content orelse "") catch return stepErr(gpa, "oom");
    const reasoning = gpa.dupe(u8, msg.reasoning orelse msg.reasoning_content orelse "") catch return stepErr(gpa, "oom");
    const trunc = if (parsed.value.choices[0].finish_reason) |fr| std.mem.eql(u8, fr, "length") else false;
    // DECLINED (Step.refused): finish_reason "content_filter", or a refusal with no answer and no call beside it. What
    // came with it is dropped - a reply the provider withdrew is not an answer - and nothing is retried or healed.
    const filtered = if (parsed.value.choices[0].finish_reason) |fr| std.mem.eql(u8, fr, "content_filter") else false;
    const refusal_len: usize = if (msg.refusal) |said| said.len else 0;
    const refusal_only = refusal_len > 0 and calls.items.len == 0 and std.mem.trim(u8, content, " \r\n\t").len == 0;
    if (filtered or refusal_only) {
        gpa.free(content);
        gpa.free(reasoning);
        for (calls.items) |c| {
            gpa.free(c.id);
            gpa.free(c.name);
            gpa.free(c.args);
        }
        calls.deinit(gpa);
        const c0 = gpa.dupe(u8, "") catch return stepErr(gpa, "oom");
        const r0 = gpa.dupe(u8, "") catch {
            gpa.free(c0);
            return stepErr(gpa, "oom");
        };
        const step = Step{ .content = c0, .reasoning = r0, .calls = &.{}, .ok = true, .refused = true };
        recordDataset(gpa, tag, model, base_url, body, &step, @intCast(@max(call_ms, 0)), ds_in, ds_out, false);
        return step;
    }
    // STARVED-REASONING HEAL - the third transport-level backstop, alongside healParamError and healEchoError.
    //
    // The signature is unambiguous and provider-agnostic: the call SUCCEEDED, the model produced hidden
    // reasoning, it produced no answer at all, and it stopped because it ran out of budget. That is a model
    // whose reasoning does not fit in what the caller asked for, and no amount of retrying at the same size
    // will change it. Learn the model, raise the budget, retry ONCE.
    //
    // This is learned rather than named because the name test was already there and already wrong: the engine
    // asked for 768 tokens to distil a turn's continuation state, the answer never fit behind the reasoning,
    // and the empty result was indistinguishable from "the model had nothing to say" - so the engine committed
    // a bare compaction note with no state and the next turn began again from nothing. Ten turns out of eleven.
    const starved = calls.items.len == 0 and trunc and reasoning.len > 0 and std.mem.trim(u8, content, " \r\n\t").len == 0;
    // THE REASONING OVERRAN THE CALL (Quirk.reasoning_overruns, for the dial's auto setting): starved at a budget the
    // reasoning floor had already raised, or past it. Learned whether or not the heal below runs: the heal's own raised
    // call lands here with heal_ok=false, and a raise that starved again is the clearest evidence there is. A call
    // starved below the floor teaches the floor (below) and nothing more: any reasoner starves at 768.
    if (starved and budget_tokens >= REASONING_MIN_TOKENS) learnReasoningOverrun(io, model);
    if (heal_ok and starved) {
        learnReasoningBudget(io, model);
        const raised = @max(budget_tokens *| 8, REASONING_MIN_TOKENS);
        // ...ONCE, and only when that retry has room to finish inside its own deadline (healFits): the lesson above
        // is kept either way, so the next call to this model asks for the floor up front instead of starving again.
        const local = isLocal(base_url);
        const measured_ms: u64 = @intCast(@max(call_ms, 0));
        const heal_ms: u64 = if (builtin.is_test) (test_heal_call_ms orelse measured_ms) else measured_ms;
        const fits = healFits(heal_ms, budget_tokens, raised, local);
        if (raised > budget_tokens and !fits)
            std.log.info("llm[{s}/{s}] starved reasoning: at this call's pace ({d}ms for {d} tokens) a {d}-token retry's {d}s deadline leaves the reasoning no room to finish; not retried", .{ tag, model, heal_ms, budget_tokens, raised, callTimeoutS(local, raised) });
        // Nor once the turn is stopped: post() would refuse the raised call anyway, and the caller would get that
        // refusal in place of the reply the provider DID send. The starved reply goes back as it came.
        if (raised > budget_tokens and fits and !stopRequested()) {
            if (withMaxTokens(gpa, body, raised)) |bigger| {
                defer gpa.free(bigger);
                gpa.free(content);
                gpa.free(reasoning);
                calls.deinit(gpa);
                return completeBodyH(gpa, io, run_dir, tag, base_url, key, model, bigger, raised, false);
            }
        }
    }
    const step = Step{ .content = content, .reasoning = reasoning, .calls = calls.toOwnedSlice(gpa) catch &.{}, .ok = true, .truncated = trunc };
    recordDataset(gpa, tag, model, base_url, body, &step, @intCast(@max(call_ms, 0)), ds_in, ds_out, false);
    return step;
}

// ============================================================================
// STREAMING (chat only) — an ADDITIVE path parallel to complete(); complete() / completeBody() /
// completeOllamaNative() above are UNTOUCHED. Asks the backend for "stream":true, curl-streams the SSE
// (hosted) / NDJSON (Ollama native) response to a scratch file that we TAIL line-by-line, firing on_delta
// for each content/reasoning chunk, and accumulates the full content + reasoning (+ tool_calls) into the
// SAME Step complete() returns. ANY streaming trouble (spawn/setup failure, an error line, a body that
// never streamed, or a hosted SSE tool call whose fragments can't be reassembled) FALLS BACK to complete():
// the turn still works, it just doesn't type out.
// ============================================================================

/// Which channel a streamed delta belongs to. `.content` is the visible reply; `.reasoning`
/// is the hidden thinking channel (reasoning models).
/// .tool_progress carries a short human line ("writing index.html — 12 KB...") fired every ~TP_NOTIFY_BYTES
/// while a hosted stream composes a tool call's arguments — the ONE generation phase with no content/reasoning
/// deltas, which otherwise leaves the user staring at a silent status for the whole compose (observed: a 27s+
/// write_file with nothing on screen but "writing...").
pub const DeltaKind = enum { content, reasoning, tool_progress };

const STREAM_STAT = "\n__VEILSTAT__"; // curl -w appends this + the 3-digit HTTP code once the transfer ends

/// The HTTP status curl appended as "\n__VEILSTAT__<code>" at the very end of the sink file (null if absent). A
/// small POSITIONAL tail read — the sentinel is the last ~16 bytes, and the stream body can be many MB, so this
/// must not read the whole file. statFile for the size (a fresh handle's length() reads 0 on Windows/Io).
fn trailingStatusCode(io: std.Io, path: []const u8) ?u16 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    const size: usize = std.math.cast(usize, st.size) orelse return null;
    if (size == 0) return null;
    const want = @min(size, @as(usize, 128));
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var buf: [128]u8 = undefined;
    const n = f.readPositionalAll(io, buf[0..want], size - want) catch return null;
    const tail = buf[0..n];
    const at = std.mem.lastIndexOf(u8, tail, "__VEILSTAT__") orelse return null;
    const after = tail[at + "__VEILSTAT__".len ..];
    var end: usize = 0;
    while (end < after.len and std.ascii.isDigit(after[end])) end += 1;
    if (end == 0) return null;
    return std.fmt.parseInt(u16, after[0..end], 10) catch null;
}

/// A hosted (OpenAI/DeepSeek) SSE tool call assembled across streamed deltas. The first delta for an `index`
/// carries id + function.name (+ maybe an args head); later deltas append raw fragments to `args`. Assembling
/// these lets a hosted tool-calling step return its call(s) FROM THE STREAM instead of paying a second
/// complete() inference to reparse.
const ToolAccum = struct {
    index: i64,
    id: std.ArrayListUnmanaged(u8) = .empty,
    name: std.ArrayListUnmanaged(u8) = .empty,
    args: std.ArrayListUnmanaged(u8) = .empty,
    fn deinit(a: *ToolAccum, gpa: std.mem.Allocator) void {
        a.id.deinit(gpa);
        a.name.deinit(gpa);
        a.args.deinit(gpa);
    }
};

/// Emit one .tool_progress line per this many streamed tool-args bytes (~2-4 updates on a typical 20KB
/// write_file — enough to show life without spamming status frames).
const TP_NOTIFY_BYTES: usize = 6 << 10;

// REASONING-CHANNEL DEGENERATION armor. Reasoning models sometimes loop mid-think, emitting one sentence
// over and over (observed live: ~30 identical lines filling the chat). The model usually recovers, so the
// stream filter shows the first few repeats, condenses the rest behind one marker, and resumes live the
// moment the loop breaks — every client sees a clean stream because the frames themselves are filtered. A
// loop that runs absurdly long never recovers usefully: the circuit breaker kills the generation (the caller
// gets the partial and the drive loop takes another run) instead of paying for tokens forever.
const RSN_REPEAT_SHOW: usize = 3; // identical lines shown live before the condenser engages
const RSN_LINE_FORCE: usize = 512; // a newline-less "line" is force-completed at this length so loops without \n still compare
const RSN_REPEAT_ABORT: usize = 120; // consecutive repeats that trip the circuit breaker
const RSN_LOOP_ABORT_BYTES: usize = 48 << 10; // or this many swallowed loop bytes

/// Human verb for a composing tool call's progress line.
fn toolVerb(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "write_file")) return "writing";
    if (std.mem.eql(u8, name, "edit_file")) return "editing";
    if (std.mem.eql(u8, name, "read_file")) return "preparing to read";
    if (name.len == 0) return "composing a tool call";
    return "composing";
}

/// Pull the "path" value out of a PARTIALLY-streamed args JSON head (path is emitted before the big content
/// value in practice). Display-only best effort: looks in the first 300 bytes, takes the raw span to the next
/// quote (an escaped path would clip — fine for a status line).
fn argsPathHead(args: []const u8) ?[]const u8 {
    const head = args[0..@min(args.len, 300)];
    const at = std.mem.indexOf(u8, head, "\"path\"") orelse return null;
    var i = at + "\"path\"".len;
    while (i < head.len and (head[i] == ' ' or head[i] == ':' or head[i] == '\t')) i += 1;
    if (i >= head.len or head[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < head.len and head[i] != '"' and head[i] != '\\') i += 1;
    if (i <= start) return null;
    return head[start..i];
}

const StreamState = struct {
    native: bool,
    ctx: *anyopaque,
    on_delta: *const fn (ctx: *anyopaque, kind: DeltaKind, text: []const u8) void,
    content: std.ArrayListUnmanaged(u8) = .empty,
    reasoning: std.ArrayListUnmanaged(u8) = .empty,
    carry: std.ArrayListUnmanaged(u8) = .empty, // partial trailing line held between polls
    tool_line: std.ArrayListUnmanaged(u8) = .empty, // the native NDJSON line that carried tool_calls (owned)
    tool_accum: std.ArrayListUnmanaged(ToolAccum) = .empty, // hosted SSE tool calls assembled by index (see ToolAccum)
    tp_total: usize = 0, // total tool-args bytes streamed so far (drives the .tool_progress throttle)
    tp_notified: usize = 0, // tp_total at the last .tool_progress notification
    rsn_line: std.ArrayListUnmanaged(u8) = .empty, // current (partial) reasoning line being assembled
    rsn_last: std.ArrayListUnmanaged(u8) = .empty, // last completed reasoning line (loop comparison target)
    rsn_repeats: usize = 0, // consecutive completed lines identical to rsn_last
    rsn_suppress: bool = false, // inside a detected loop: swallow instead of forward
    rsn_looped: usize = 0, // bytes swallowed while suppressing (circuit-breaker budget)
    runaway: bool = false, // the loop tripped the circuit breaker — the poll loop aborts the generation
    saw_tool_calls: bool = false,
    truncated: bool = false,
    failed: bool = false,
    done: bool = false,
    metered: bool = false,
    p_in: u64 = 0,
    p_out: u64 = 0,
    p_cached: u64 = 0,
    // Hosted SSE usage is FOLDED across chunks, never overwritten (handleSseStreamLine): what one chunk's `usage`
    // means differs by provider, so the two readings are kept apart and p_out is the larger of them.
    out_deltas: u64 = 0, // completion_tokens summed over chunks that carry no prompt count: per-chunk deltas
    out_total: u64 = 0, // completion_tokens of the last chunk that carries a prompt count: a running total
    // The stream SAID it ended with a finish_reason on some choice (SSE). [DONE] (native: done:true) sets `done`.
    // A stream with neither that we did not stop ourselves ended early: Step.incomplete.
    finish_seen: bool = false,
    // The provider declined the request (finish_reason "content_filter"): Step.refused.
    refused: bool = false,

    fn deinit(st: *StreamState, gpa: std.mem.Allocator) void {
        st.content.deinit(gpa);
        st.reasoning.deinit(gpa);
        st.carry.deinit(gpa);
        st.tool_line.deinit(gpa);
        st.rsn_line.deinit(gpa);
        st.rsn_last.deinit(gpa);
        for (st.tool_accum.items) |*a| a.deinit(gpa);
        st.tool_accum.deinit(gpa);
    }
    /// Merge one streamed hosted tool-call fragment (from an SSE delta) into the accumulator, keyed by `index`.
    fn accumToolCall(st: *StreamState, gpa: std.mem.Allocator, index: i64, id: ?[]const u8, name: ?[]const u8, args: ?[]const u8) void {
        st.saw_tool_calls = true;
        var slot: *ToolAccum = for (st.tool_accum.items) |*a| {
            if (a.index == index) break a;
        } else blk: {
            st.tool_accum.append(gpa, .{ .index = index }) catch return;
            break :blk &st.tool_accum.items[st.tool_accum.items.len - 1];
        };
        if (id) |v| if (v.len > 0 and slot.id.items.len == 0) slot.id.appendSlice(gpa, v) catch {};
        if (name) |v| if (v.len > 0 and slot.name.items.len == 0) slot.name.appendSlice(gpa, v) catch {};
        if (args) |v| {
            slot.args.appendSlice(gpa, v) catch {};
            st.tp_total += v.len;
        }
        // PROGRESS: while a big tool call composes (a 20KB write_file takes many seconds with ZERO content
        // deltas), tell the consumer what's being written every ~TP_NOTIFY_BYTES so the user isn't staring at
        // a silent status. The consumer surfaces it as a status line, never as transcript content.
        if (st.tp_total - st.tp_notified >= TP_NOTIFY_BYTES) {
            st.tp_notified = st.tp_total;
            var lb: [200]u8 = undefined;
            const verb = toolVerb(slot.name.items);
            const line = if (argsPathHead(slot.args.items)) |p|
                std.fmt.bufPrint(&lb, "{s} {s} — {d} KB...", .{ verb, p[0..@min(p.len, 120)], st.tp_total / 1024 }) catch return
            else
                std.fmt.bufPrint(&lb, "{s} — {d} KB...", .{ verb, st.tp_total / 1024 }) catch return;
            st.on_delta(st.ctx, .tool_progress, line);
        }
    }
    /// Emit one non-empty delta (borrowed — the callback copies it) and accumulate it. Reasoning routes
    /// through the degeneration filter; content passes straight through.
    fn fire(st: *StreamState, gpa: std.mem.Allocator, kind: DeltaKind, text: []const u8) void {
        if (text.len == 0) return;
        if (kind == .reasoning) {
            // VERBATIM accumulation, BEFORE any display filtering: the assembled reasoning is what the
            // engine echoes back to a thinking-mode endpoint, and those validate the echo UNMODIFIED —
            // a condensed echo (the repeat marker standing in for swallowed lines) is rejected exactly
            // like a missing one ("must be passed back"). The degeneration filter below still governs
            // what the USER sees stream by.
            st.reasoning.appendSlice(gpa, text) catch {};
            return st.fireReasoning(gpa, text);
        }
        st.forward(gpa, kind, text);
    }

    /// The raw emit: callback + accumulate. st.content mirrors the forwarded content; st.reasoning is
    /// accumulated VERBATIM in fire() instead (the echo channel must be byte-exact), so the display
    /// filter's markers and swallowed repeats never contaminate it.
    fn forward(st: *StreamState, gpa: std.mem.Allocator, kind: DeltaKind, text: []const u8) void {
        if (text.len == 0) return;
        st.on_delta(st.ctx, kind, text);
        switch (kind) {
            .content => st.content.appendSlice(gpa, text) catch {},
            .reasoning => {}, // verbatim-accumulated at fire(); forwarding here is display-only
            .tool_progress => {}, // status-only; emitted directly from accumToolCall, never accumulated
        }
    }

    /// DEGENERATION FILTER: assemble reasoning deltas into lines; identical consecutive lines forward live
    /// only up to RSN_REPEAT_SHOW, then a single "(reasoning repeating — condensed…)" marker replaces the
    /// loop; the first differing line ends suppression and is forwarded whole (it streamed while swallowed).
    fn fireReasoning(st: *StreamState, gpa: std.mem.Allocator, text: []const u8) void {
        var rest = text;
        while (rest.len > 0) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const take = if (nl) |i| i + 1 else rest.len;
            const chunk = rest[0..take];
            rest = rest[take..];
            st.rsn_line.appendSlice(gpa, std.mem.trimEnd(u8, chunk, "\n")) catch {};
            if (!st.rsn_suppress and st.rsn_repeats < RSN_REPEAT_SHOW) {
                st.forward(gpa, .reasoning, chunk); // normal case: live type-out, fragment granularity
            } else {
                st.rsn_looped += chunk.len;
                if (st.rsn_repeats >= RSN_REPEAT_ABORT or st.rsn_looped >= RSN_LOOP_ABORT_BYTES) st.runaway = true;
            }
            if (nl != null or st.rsn_line.items.len > RSN_LINE_FORCE) st.reasoningLineDone(gpa);
        }
    }

    fn reasoningLineDone(st: *StreamState, gpa: std.mem.Allocator) void {
        defer st.rsn_line.clearRetainingCapacity();
        const line = std.mem.trim(u8, st.rsn_line.items, " \r\t");
        if (line.len == 0) return; // blank lines neither extend nor break a loop
        if (std.mem.eql(u8, line, st.rsn_last.items)) {
            st.rsn_repeats += 1;
            if (!st.rsn_suppress and st.rsn_repeats >= RSN_REPEAT_SHOW) {
                st.rsn_suppress = true;
                st.forward(gpa, .reasoning, "\n(reasoning repeating - condensed...)\n");
            }
            return;
        }
        st.rsn_last.clearRetainingCapacity();
        st.rsn_last.appendSlice(gpa, line) catch {};
        st.rsn_repeats = 0;
        if (st.rsn_suppress) {
            st.rsn_suppress = false;
            st.rsn_looped = 0;
            // this line broke the loop but streamed while swallowed — forward it whole so the resume is seamless
            st.forward(gpa, .reasoning, line);
            st.forward(gpa, .reasoning, "\n");
        }
    }
};

/// Append newly-arrived stream bytes; process every COMPLETE line (SSE or NDJSON), keep the trailing
/// partial line in `carry` for the next feed. Each line is a whole JSON object (SSE `data: {…}` payload or
/// one NDJSON object), so std.json parses it directly — no partial-fragment hand-parsing.
fn feedStream(st: *StreamState, gpa: std.mem.Allocator, new_bytes: []const u8) void {
    st.carry.appendSlice(gpa, new_bytes) catch return;
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, st.carry.items, start, '\n')) |nl| {
        const line = std.mem.trimEnd(u8, st.carry.items[start..nl], "\r");
        handleStreamLine(st, gpa, line);
        start = nl + 1;
        if (st.done) break;
    }
    if (start > 0) {
        const rem = st.carry.items.len - start;
        if (rem > 0) std.mem.copyForwards(u8, st.carry.items[0..rem], st.carry.items[start..]);
        st.carry.shrinkRetainingCapacity(rem);
    }
}

fn handleStreamLine(st: *StreamState, gpa: std.mem.Allocator, line: []const u8) void {
    if (st.native) handleNativeStreamLine(st, gpa, line) else handleSseStreamLine(st, gpa, line);
}

/// Move `buf[from..]` to the front, shrink, and return the new length. Used by the streaming poll loop to keep only
/// the still-unfed carry (a straddled end-marker prefix) in the accumulator between polls.
fn keepFront(buf: *std.ArrayListUnmanaged(u8), from: usize) usize {
    const rem = buf.items.len - from;
    if (from > 0 and rem > 0) std.mem.copyForwards(u8, buf.items[0..rem], buf.items[from..]);
    buf.shrinkRetainingCapacity(rem);
    return rem;
}

/// Longest k (>=1) such that the last k bytes of `buf` equal `mark[0..k]` — i.e. `buf` ends in a strict prefix of
/// `mark`. Returns 0 if none. The streaming loop holds these bytes back so a curl `-w` end-marker straddling a read
/// boundary is never fed to feedStream as body (which would resurface as a garbage trailing line).
fn markPrefixSuffix(buf: []const u8, mark: []const u8) usize {
    var k = @min(buf.len, mark.len - 1);
    while (k > 0) : (k -= 1) {
        if (std.mem.eql(u8, buf[buf.len - k ..], mark[0..k])) return k;
    }
    return 0;
}

/// Ollama native /api/chat NDJSON: {"message":{"content":"…","thinking":"…","tool_calls":[…]},"done":bool,…}.
fn handleNativeStreamLine(st: *StreamState, gpa: std.mem.Allocator, line: []const u8) void {
    const t = std.mem.trim(u8, line, " \t\r");
    if (t.len == 0 or t[0] != '{') return;
    const P = struct {
        message: ?struct {
            content: ?[]const u8 = null,
            thinking: ?[]const u8 = null,
            reasoning: ?[]const u8 = null,
            tool_calls: ?[]const std.json.Value = null,
        } = null,
        done: bool = false,
        done_reason: ?[]const u8 = null,
        eval_count: ?u64 = null,
        prompt_eval_count: ?u64 = null,
        @"error": ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(P, gpa, t, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    if (parsed.value.@"error") |_| {
        st.failed = true;
        st.done = true;
        return;
    }
    if (parsed.value.message) |m| {
        if (m.thinking) |th| st.fire(gpa, .reasoning, th);
        if (m.reasoning) |r| st.fire(gpa, .reasoning, r);
        if (m.content) |c| st.fire(gpa, .content, c);
        if (m.tool_calls) |tcs| {
            if (tcs.len > 0) {
                // Ollama emits the parsed tool_calls array complete in a single NDJSON line — capture that
                // line; parseNativeToolCalls reconstructs the calls at the end.
                st.saw_tool_calls = true;
                st.tool_line.clearRetainingCapacity();
                st.tool_line.appendSlice(gpa, t) catch {};
            }
        }
    }
    if (parsed.value.eval_count) |ec| {
        st.p_out = ec;
        st.p_in = parsed.value.prompt_eval_count orelse 0;
        st.metered = true;
    }
    if (parsed.value.done_reason) |dr| {
        if (std.mem.eql(u8, dr, "length")) st.truncated = true;
    }
    if (parsed.value.done) st.done = true;
}

/// OpenAI SSE: `data: {"choices":[{"delta":{"content":"…","reasoning":"…"}}]}` and `data: [DONE]`.
/// `stream_options.include_usage` makes the final `data:` chunk carry a `usage` block for the token meter.
fn handleSseStreamLine(st: *StreamState, gpa: std.mem.Allocator, line: []const u8) void {
    if (!std.mem.startsWith(u8, line, "data:")) return;
    const payload = std.mem.trim(u8, line[5..], " \t\r");
    if (payload.len == 0) return;
    if (std.mem.eql(u8, payload, "[DONE]")) {
        st.done = true;
        return;
    }
    if (payload[0] != '{') return;
    const P = struct {
        choices: []const struct {
            delta: ?struct {
                content: ?[]const u8 = null,
                reasoning: ?[]const u8 = null,
                reasoning_content: ?[]const u8 = null,
                // Streamed hosted tool calls arrive as fragments: the first for an `index` carries id + name,
                // later ones append raw `arguments` string pieces. Typed so we can ASSEMBLE (not just flag) them.
                tool_calls: ?[]const struct {
                    index: i64 = 0,
                    id: ?[]const u8 = null,
                    function: ?struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null } = null,
                } = null,
            } = null,
            finish_reason: ?[]const u8 = null,
        } = &.{},
        usage: ?struct {
            prompt_tokens: u64 = 0,
            completion_tokens: u64 = 0,
            prompt_cache_hit_tokens: u64 = 0, // DeepSeek's dialect
            cached_tokens: u64 = 0, // Moonshot/Kimi's dialect
            prompt_tokens_details: ?struct { cached_tokens: u64 = 0 } = null,
        } = null,
        @"error": ?struct { message: []const u8 = "" } = null,
    };
    const parsed = std.json.parseFromSlice(P, gpa, payload, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    if (parsed.value.@"error") |_| {
        st.failed = true;
        st.done = true;
        return;
    }
    for (parsed.value.choices) |ch| {
        if (ch.delta) |d| {
            if (d.reasoning) |r| st.fire(gpa, .reasoning, r);
            // Some providers send one reasoning delta under BOTH names; firing both typed every fragment twice.
            if (d.reasoning_content) |r| {
                const same = if (d.reasoning) |first| std.mem.eql(u8, first, r) else false;
                if (!same) st.fire(gpa, .reasoning, r);
            }
            if (d.content) |c| st.fire(gpa, .content, c);
            if (d.tool_calls) |tcs| {
                for (tcs) |tc| {
                    const fname = if (tc.function) |f| f.name else null;
                    const fargs = if (tc.function) |f| f.arguments else null;
                    st.accumToolCall(gpa, tc.index, tc.id, fname, fargs);
                }
            }
        }
        if (ch.finish_reason) |fr| {
            if (fr.len > 0) st.finish_seen = true;
            if (std.mem.eql(u8, fr, "length")) st.truncated = true;
            if (std.mem.eql(u8, fr, "tool_calls")) st.saw_tool_calls = true;
            if (std.mem.eql(u8, fr, "content_filter")) st.refused = true;
        }
    }
    if (parsed.value.usage) |u| {
        // USAGE IS FOLDED ACROSS CHUNKS, never taken from the last one. The dialects, measured:
        //  - OpenAI-style: one usage block, on the final chunk, holding the totals.
        //  - Workers AI: usage on EVERY chunk. The first carries the prompt with completion 0 (25220/0), each later
        //    one prompt 0 and its OWN completion delta (1-7), and a completed stream ends with a zero chunk, a finish
        //    chunk restating the totals (25220/<sum of the deltas>), then [DONE].
        //  - Either one cut before its end (curl's --max-time, a dropped transfer) has no terminal chunk at all.
        // Overwriting per chunk metered a cut Workers AI stream as its last delta: "in=0 out=2" for a call that read
        // a 25220-token prompt and wrote 11394 tokens of reasoning, and the same zeros reached the turn's spend
        // ceiling and every per-role cost row. So the prompt is the largest count seen, and the completion is the
        // larger of the summed deltas (chunks with no prompt count) and the last running total (chunks with one):
        // a completed Workers AI stream's restated total equals its deltas' sum and is counted once, the OpenAI
        // block is its own total, and a provider that restates a growing total on every chunk keeps its latest.
        st.p_in = @max(st.p_in, u.prompt_tokens);
        if (u.prompt_tokens == 0) st.out_deltas +|= u.completion_tokens else st.out_total = u.completion_tokens;
        st.p_out = @max(st.out_deltas, st.out_total);
        const nested: u64 = if (u.prompt_tokens_details) |dd| dd.cached_tokens else 0;
        st.p_cached = @max(st.p_cached, @max(nested, @max(u.prompt_cache_hit_tokens, u.cached_tokens)));
        st.metered = true;
    }
}

/// Reconstruct the native tool call(s) from the captured NDJSON line — arguments re-serialized to a JSON
/// string, exactly like parseOllamaNative. Empty slice on none/unparseable → caller falls back to complete().
fn parseNativeToolCalls(gpa: std.mem.Allocator, raw: []const u8) []ToolCall {
    const Resp = struct {
        message: ?struct {
            tool_calls: ?[]const struct {
                function: struct { name: []const u8 = "", arguments: std.json.Value = .null },
            } = null,
        } = null,
    };
    const parsed = std.json.parseFromSlice(Resp, gpa, raw, .{ .ignore_unknown_fields = true }) catch return &.{};
    defer parsed.deinit();
    const msg = parsed.value.message orelse return &.{};
    const tcs = msg.tool_calls orelse return &.{};
    var calls: std.ArrayListUnmanaged(ToolCall) = .empty;
    for (tcs) |tc| {
        const args = std.json.Stringify.valueAlloc(gpa, tc.function.arguments, .{}) catch continue;
        calls.append(gpa, .{
            // native NDJSON carries no id either — mint, same contract as parseOllamaNative
            .id = mintCallId(gpa) catch {
                gpa.free(args);
                continue;
            },
            .name = gpa.dupe(u8, tc.function.name) catch {
                gpa.free(args);
                continue;
            },
            .args = args,
        }) catch {
            gpa.free(args);
        };
    }
    return calls.toOwnedSlice(gpa) catch &.{};
}

fn freeCalls(gpa: std.mem.Allocator, calls: []ToolCall) void {
    for (calls) |c| {
        gpa.free(c.id);
        gpa.free(c.name);
        gpa.free(c.args);
    }
    gpa.free(calls);
}

/// Build ToolCall[] from the hosted SSE fragments assembled in st.tool_accum (see ToolAccum). A fragment with no
/// function name is dropped (unusable); empty arguments become "{}". Owned slice (freeCalls to release); empty on
/// none, so streamAttempt falls back to complete() to reparse. id + name + args carried through verbatim (id
/// matters for the hosted tool-result correlation the agentic loop builds).
fn reconstructSseToolCalls(gpa: std.mem.Allocator, st: *const StreamState) []ToolCall {
    var calls: std.ArrayListUnmanaged(ToolCall) = .empty;
    for (st.tool_accum.items) |a| {
        if (a.name.items.len == 0) continue; // no function name → not a usable call
        const args_src = if (a.args.items.len > 0) a.args.items else "{}";
        // The streamed path TRUSTS these bytes, so validate the assembled arguments are WELL-FORMED JSON. A
        // garbled assembly — e.g. a non-spec provider that omits `index` and folds two parallel calls onto one
        // slot, concatenating their args into invalid JSON — is dropped, so the step falls back to complete()
        // rather than executing a tool with corrupt args.
        if (!(std.json.validate(gpa, args_src) catch false)) continue;
        const args = gpa.dupe(u8, args_src) catch continue;
        const name = gpa.dupe(u8, a.name.items) catch {
            gpa.free(args);
            continue;
        };
        // mint when the stream never carried an id — same bridge contract as the non-streamed paths
        const id = (if (a.id.items.len > 0) gpa.dupe(u8, a.id.items) else mintCallId(gpa)) catch {
            gpa.free(args);
            gpa.free(name);
            continue;
        };
        calls.append(gpa, .{ .id = id, .name = name, .args = args }) catch {
            gpa.free(args);
            gpa.free(name);
            gpa.free(id);
        };
    }
    return calls.toOwnedSlice(gpa) catch &.{};
}

/// Close out a streamed call's attribution: stamp `now` and turn the caller's start anchor into a latency.
fn streamAttrib(io: std.Io, tag: []const u8, model: []const u8, base_url: []const u8, t0_ns: i128) Attrib {
    const t1 = std.Io.Timestamp.now(io, .real);
    return .{
        .tag = tag,
        .model = model,
        .base = base_url,
        .ms = @intCast(@max(@divTrunc(t1.nanoseconds - t0_ns, std.time.ns_per_ms), 0)),
        .ts = t1.toSeconds(),
    };
}

/// Fold a streamed step's token counts into the process meters — the SAME local/hosted split completeBody
/// and parseOllamaNative use, so streamed chat steps still contribute to REAL cost reporting.
fn meterStream(st: *const StreamState, local: bool, at: Attrib) void {
    if (!st.metered) return;
    if (local) {
        _ = tokens_in_free.fetchAdd(st.p_in, .monotonic);
        _ = tokens_out_free.fetchAdd(st.p_out, .monotonic);
    } else {
        _ = tokens_in.fetchAdd(st.p_in, .monotonic);
        _ = tokens_out.fetchAdd(st.p_out, .monotonic);
        _ = tokens_cached.fetchAdd(st.p_cached, .monotonic);
    }
    meterTL(st.p_in, st.p_out, st.p_cached);
    meterRole(at.tag, at.model, at.base, st.p_in, st.p_out, st.p_cached, at.ms);
    _ = calls_made.fetchAdd(1, .monotonic);
    // the streamed twin of completeBodyH's flight-recorder line. Streaming is the CHAT path, so this is the
    // one that says which model the trio put in front of the user.
    std.log.info("llm[{s}/{s}] {d}ms stream in={d} (cached {d}) out={d}", .{ at.tag, at.model, at.ms, st.p_in, st.p_cached, st.p_out });
    logCall(at.ts, at.tag, at.model, at.base, at.ms, st.p_in, st.p_cached, st.p_out);
}

/// STREAMING agentic step (the answer, and the pre-answer passes whose reasoning the engine shows while they
/// run). Same request as complete() but "stream":true; curl streams the
/// response to a scratch file that we tail, firing on_delta(ctx, .content|.reasoning, chunk) for each delta
/// and accumulating the full Step (content + reasoning + tool_calls). ANY failure — or a case we can't stream
/// cleanly — FALLS BACK to complete(), and on_delta never fires. The returned Step is caller-owned
/// (step.deinit) and identical in shape to complete()'s.
pub fn completeStream(
    gpa: std.mem.Allocator,
    io: std.Io,
    run_dir: []const u8,
    tag: []const u8,
    base_url: []const u8,
    key: []const u8,
    model: []const u8,
    messages_json: []const u8,
    tools_json: []const u8,
    max_tokens: u32,
    temperature: f32,
    ctx: *anyopaque,
    on_delta: *const fn (ctx: *anyopaque, kind: DeltaKind, text: []const u8) void,
    // Optional cooperative ABORT: the poll loop calls this with `ctx`; returning true kills the curl child and
    // returns the PARTIAL stream immediately (NOT a fallback to complete(), which would re-run the whole
    // inference). This is what lets a chat Stop interrupt a long in-flight streaming reply promptly instead of
    // waiting out the whole generation. null ⇒ never aborts.
    should_abort: ?*const fn (ctx: *anyopaque) bool,
) Step {
    // The key this turn re-resolved for this endpoint and the caller's key (KeySwap), so a call after a rotation streams
    // on it: with the refused key the stream fails silently (a 401 envelope is no SSE line) and the call falls back to
    // a blocking complete() that pays the 401 again. The fallback below passes the caller's key; complete() swaps it.
    const swapped = swappedKey(gpa, base_url, key);
    defer if (swapped) |k| freeKey(gpa, k);
    const once = think_off_once; // streamAttempt spends it (reasonOffFor); the fallback below is the same call
    if (streamAttempt(gpa, io, run_dir, tag, base_url, swapped orelse key, model, messages_json, tools_json, max_tokens, temperature, ctx, on_delta, should_abort)) |step| {
        if (step.ok and step.reasoning.len > 0) noteReasons(io, model); // the answer is where reasoning is usually first seen
        // A streamed reply counts: the provider's failures in a row are over. A stream that never said it ended
        // (Step.incomplete) does not: a cut transfer is not the provider answering. Nor does one that brought nothing
        // at all, which only a Stop returns (stoppedStream, or a kill before the first byte): nobody answered.
        // A decline is the provider answering too (Step.refused): it is not one of its failures.
        if (step.ok and !step.incomplete and (step.refused or step.content.len > 0 or step.reasoning.len > 0 or step.calls.len > 0)) noteProviderOk(base_url, model);
        return step;
    }
    // THE FALLBACK IS THE SAME CALL, so the one-shot reasoning-off override the engine set for it (think_off_once: the
    // continuation after a reply cut at the output cap) rides it too. The stream had spent the flag, so the fallback
    // went out with no knob - and, with the operator's reasoning-effort dial armed, with the dial in the knob's place
    // (effortFor sends it where no knob goes out): explicit effort on the call the engine had asked to be silenced.
    // Not for Ollama: complete() hands that to completeOllamaNative, which never reads the flag, so it would ride the
    // turn's NEXT call instead.
    if (!isOllama(base_url)) think_off_once = once;
    return complete(gpa, io, run_dir, tag, base_url, key, model, messages_json, tools_json, max_tokens, temperature);
}

const winproc = if (builtin.os.tag == .windows) struct {
    const STILL_ACTIVE: u32 = 259;
    extern "kernel32" fn GetExitCodeProcess(h: std.os.windows.HANDLE, code: *u32) callconv(.winapi) c_int;
} else struct {};

/// Whether a streamed call's curl has exited, asked without blocking: std.process has no non-blocking wait. `code`
/// gets curl's exit code when the OS reports one. The server twin of desk/src/chat.zig procExited.
///
/// Windows reads the exit code off the process handle and leaves the handle to Child.kill, which reaps an exited
/// child as it always has. A failed read counts as still running, so the tail loop waits for the end marker as it
/// did before rather than cut a live reply short. POSIX can only tell by reaping (waitpid WNOHANG), and then clears
/// the Child the way Child.wait does, so the call's deferred Child.kill returns at once. Left set, kill() would
/// signal a pid that is no longer a child: ESRCH, which std counts as a programmer bug and panics on in Debug.
/// pub: the Agent Garrett relay watches its call to the service the same way (config/garrett_model.zig).
pub fn curlExited(io: std.Io, child: *std.process.Child, code: *?u32) bool {
    const id = child.id orelse return true;
    if (builtin.os.tag == .windows) {
        var c: u32 = 0;
        if (winproc.GetExitCodeProcess(id, &c) == 0 or c == winproc.STILL_ACTIVE) return false;
        code.* = c;
        return true;
    } else {
        var status: c_int = 0;
        const r = std.c.waitpid(id, &status, std.c.W.NOHANG);
        if (r == 0) return false; // still running
        if (r < 0 and std.posix.errno(r) != .CHILD) return false; // interrupted: ask again next lap
        if (r > 0 and std.posix.W.IFEXITED(@bitCast(status))) code.* = std.posix.W.EXITSTATUS(@bitCast(status));
        for ([_]*?std.Io.File{ &child.stdin, &child.stdout, &child.stderr }) |pipe| {
            if (pipe.*) |f| f.close(io);
            pipe.* = null;
        }
        child.id = null;
        return true;
    }
}

/// The tail's word on a streamed reply returned as Step.incomplete (streamAttempt), logged only where one is returned.
fn logIncompleteStream(curl_code: ?u32, streamed: usize) void {
    std.log.scoped(.llm).warn("stream: ended without a finish_reason or [DONE] (curl exit {?d}, {d} bytes streamed): the reply is incomplete", .{ curl_code, streamed });
}

/// What a stream stopped before it started answers with: the shape a Stop mid-stream returns (streamAttempt's
/// `aborted`), ok and holding what streamed - here nothing - so the caller's own Stop check commits it like any
/// stopped partial. null only on OOM, which falls back to complete(), where post() refuses with STOPPED.
fn stoppedStream(gpa: std.mem.Allocator) ?Step {
    const c = gpa.dupe(u8, "") catch return null;
    const r = gpa.dupe(u8, "") catch {
        gpa.free(c);
        return null;
    };
    return .{ .content = c, .reasoning = r, .calls = &.{}, .ok = true };
}

/// The streaming body. Returns a Step on a clean stream or a Stop (stoppedStream, the aborted partial), or null to
/// signal "fall back to complete()".
fn streamAttempt(
    gpa: std.mem.Allocator,
    io: std.Io,
    run_dir: []const u8,
    tag: []const u8,
    base_url: []const u8,
    key: []const u8,
    model: []const u8,
    messages_json: []const u8,
    tools_json: []const u8,
    max_tokens: u32,
    temperature: f32,
    ctx: *anyopaque,
    on_delta: *const fn (ctx: *anyopaque, kind: DeltaKind, text: []const u8) void,
    should_abort: ?*const fn (ctx: *anyopaque) bool,
) ?Step {
    // A STOPPED TURN STARTS NO STREAM (stopRequested). The tail loop below kills a stream on a Stop, but only once curl
    // is running: with the Stop already in, the config's close had sent the request before the loop's first lap could
    // ask. It answers as a Stop mid-stream does (stoppedStream), never null, which would fall back to a blocking
    // complete(). The turn's predicate, not this call's should_abort: on a chat turn both read the same control.jsonl,
    // and a caller's own should_abort keeps the meaning it has always had, a kill once the stream is under way.
    if (stopRequested()) return stoppedStream(gpa);
    const native = isOllama(base_url);
    const local = isLocal(base_url);
    // OFFLINE, hosted only: skip the streamed attempt entirely rather than spawn a curl that will spend 20s
    // failing to connect. Returning null is this function's existing "fall back to complete()" signal, and
    // complete()'s post() carries the same offline check — so the turn arrives at net.MSG in one cached 2s
    // probe instead of a stream timeout plus a POST timeout. Local is never asked (loopback works offline).
    if (!local and net.offline(io, gpa, null)) return null;
    // Anchored before the body is built, so the metered latency covers what the CALLER waited for — a streamed
    // reply has no single response timestamp to subtract from.
    const call_t0 = std.Io.Timestamp.now(io, .real).nanoseconds;

    // ---- URL (native /api/chat, else OpenAI /chat/completions) ----
    const url = blk: {
        if (native) {
            var root = trimSlash(base_url);
            if (std.mem.endsWith(u8, root, "/v1")) root = root[0 .. root.len - 3];
            break :blk std.fmt.allocPrint(gpa, "{s}/api/chat", .{root}) catch return null;
        }
        break :blk std.fmt.allocPrint(gpa, "{s}/chat/completions", .{trimSlash(base_url)}) catch return null;
    };
    defer gpa.free(url);

    // ---- body: the SAME shape complete() builds, plus "stream":true (and, on the hosted path,
    // stream_options.include_usage so the terminal chunk still carries the token meter). ----
    const temp_frag = tempFragOwned(gpa, io, model, temperature); // learned-quirk aware (streamed path)
    defer gpa.free(temp_frag);
    const pick = reasonOffFor(io, tag, model);
    const think_frag: []const u8 = pick.frag;
    // the operator's reasoning-effort dial (effortFor), hosted body only. A provider that refuses it answers no SSE line,
    // so the stream falls back to complete(), whose re-send without the dial finds that out and notes it for the model.
    const effort_frag = effortFor(io, base_url, model, think_frag);

    // The output budget this request actually asks for — hoisted out of the body builder because it also sizes
    // the deadline (callTimeoutS): the streamed path must not be capped shorter than the tokens it requested.
    const budget_tokens: u32 = if (native)
        (if (isThinking(model)) @max(max_tokens, NATIVE_THINK_TOKENS) else max_tokens)
    else
        effTokens(io, base_url, model, max_tokens);

    // Ollama's native endpoint wants tool-call arguments as an OBJECT, not the OpenAI JSON string the conv
    // buffer carries (see nativeToolArgs — sending the string form gets the request rejected outright). This is
    // the STREAMED twin of the same rewrite; hosted requests keep the string form verbatim.
    const native_msgs: ?[]u8 = if (native) (nativeToolArgs(gpa, messages_json) catch return null) else null;
    defer if (native_msgs) |m| gpa.free(m);
    const msgs = native_msgs orelse messages_json;
    // Learned-quirk pre-echo, the streamed twin of complete()'s: without it every streamed call to an
    // echo-demanding model would 400 mid-stream, fail the attempt, and pay the full non-streamed
    // fallback — a permanent one-extra-request tax. Hosted path only (the native transport has no echo
    // constraint); usually a no-op, since the engine pre-heals its conv once the quirk is learned.
    const echo_msgs: ?[]u8 = if (!native and reasoningEchoFor(io, model)) withReasoningEcho(gpa, messages_json, "") else null;
    defer if (echo_msgs) |m| gpa.free(m);
    const hosted_msgs = echo_msgs orelse messages_json;

    const body = blk: {
        if (native) {
            const np: u32 = budget_tokens;
            const ctxw = effectiveCtx();
            break :blk (if (tools_json.len > 0)
                std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"tools\":[{s}],\"stream\":true,\"keep_alive\":\"{s}\",\"options\":{{\"num_predict\":{d},\"num_ctx\":{d}{s}}}}}", .{ model, msgs, tools_json, OLLAMA_KEEP_ALIVE, np, ctxw, temp_frag })
            else
                std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"stream\":true,\"keep_alive\":\"{s}\",\"options\":{{\"num_predict\":{d},\"num_ctx\":{d}{s}}}}}", .{ model, msgs, OLLAMA_KEEP_ALIVE, np, ctxw, temp_frag })) catch return null;
        }
        const mt = budget_tokens;
        break :blk (if (tools_json.len > 0)
            std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"tools\":[{s}],\"stream\":true,\"stream_options\":{{\"include_usage\":true}}{s}{s}{s},\"max_tokens\":{d}}}", .{ model, hosted_msgs, tools_json, temp_frag, think_frag, effort_frag, mt })
        else
            std.fmt.allocPrint(gpa, "{{\"model\":\"{s}\",\"messages\":[{s}],\"stream\":true,\"stream_options\":{{\"include_usage\":true}}{s}{s}{s},\"max_tokens\":{d}}}", .{ model, hosted_msgs, temp_frag, think_frag, effort_frag, mt })) catch return null;
    };
    defer gpa.free(body);
    if (!reserveWorkersAiInput(url, body.len)) return stepErr(gpa, WORKERS_AI_INPUT_LIMIT);

    // The key rides the config curl reads from its stdin once it runs (keyToCurl), never a file, as in postUrl. A key
    // curl's config cannot carry — one that could add curl an option of its own (chatCfg), or one too long for the
    // pipe — returns before any scratch is written, and the fallback to complete() names the reason: it reaches the
    // same two refusals in postUrl, which answer with a message rather than a null.
    const cfg = chatCfg(gpa, key, .only_with_key) catch return null;
    defer gpa.free(cfg);
    if (cfg.len > KEY_CFG_MAX) return null;

    // ---- scratch files, every one the call's own (callPath): the request body, the sink ----
    const reqpath = callPath(gpa, io, run_dir, STREAM_BODY, tag, ".json") catch return null;
    defer gpa.free(reqpath);
    const lastreq = lastPath(gpa, run_dir, STREAM_BODY, tag, ".json") catch return null;
    defer gpa.free(lastreq);
    const outpath = callPath(gpa, io, run_dir, STREAM_SINK, tag, ".sse") catch return null;
    defer gpa.free(outpath);
    const lastout = lastPath(gpa, run_dir, STREAM_SINK, tag, ".sse") catch return null;
    defer gpa.free(lastout);

    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = reqpath, .data = body }) catch {
        std.Io.Dir.cwd().deleteFile(io, reqpath) catch {};
        return null;
    };
    defer keepLast(io, reqpath, lastreq); // the body is the call's own until it returns, as in postUrl

    const data_at = std.fmt.allocPrint(gpa, "@{s}", .{reqpath}) catch return null;
    defer gpa.free(data_at);

    // HOSTED-provider pacing: honor any active per-host 429 cooldown + the optional RPM cap before this request
    // reaches the wire. Local backends never rate-limit. (A fallback to complete() re-paces at its own post().)
    if (!local) rate.acquire(io, base_url);
    // ...and again after the pacing, as post() does: a cooldown can hold the call long enough for a Stop to land
    if (stopRequested()) return stoppedStream(gpa);

    const stream_max_s: u32 = callTimeoutS(local, budget_tokens); // parity with post()/postUrl's --max-time
    var tt_buf: [16]u8 = undefined;
    const tt = std.fmt.bufPrint(&tt_buf, "{d}", .{stream_max_s}) catch "240";

    // argv is assembled BEFORE the sink is created: every failure path here is a bare `return null`, and a
    // half-built argv must not strand an open file handle.
    // -w appends STREAM_STAT + the HTTP code after the transfer so the tail loop sees curl exit.
    //
    // IDLE-BASED FAILURE DETECTION (--speed-limit/--speed-time) — the half that makes the raised --max-time
    // above SAFE. --max-time is TOTAL wall clock: it cannot distinguish "the provider is decoding a large file
    // for me" from "this socket died and nothing is coming". Raising the total cap alone would just make every
    // genuinely hung provider hold a slot LONGER. So: abort if the transfer averages under 1 byte/s for
    // STREAM_IDLE_ABORT_S. On an SSE/NDJSON stream a healthy generation emits deltas continuously, so any
    // silence that long is a stall, while a slow-but-progressing generation keeps resetting the window and
    // survives to the full budget-sized cap. The window is the OLD 90s total cap on purpose: a stalled stream
    // now fails no later than it did before this change, and only progress buys the extra time.
    // It is set generously rather than tightly because the first SSE byte lands only after PREFILL, which on a
    // large prompt is itself tens of seconds of legitimate zero-byte silence.
    // This detector exists ONLY here — see postUrl for why a non-streaming POST cannot use it.
    //
    // HOSTED ONLY. A LOCAL backend's first token can be minutes away through no fault of the connection: a cold
    // Ollama loading a 20B model off disk emits nothing until the weights are resident. That silence is work,
    // not a stall, and the local path already has a bounded 240s cap — so the detector would only ever produce
    // false kills there.
    var av: std.ArrayListUnmanaged([]const u8) = .empty;
    defer av.deinit(gpa);
    av.appendSlice(gpa, &.{ "curl", "-sS", "-N", "--connect-timeout", "20", "--max-time", tt }) catch return null;
    if (!local) av.appendSlice(gpa, &.{ "--speed-limit", "1", "--speed-time", STREAM_IDLE_ABORT_S }) catch return null;
    av.appendSlice(gpa, &.{ "-K", "-", "--data-binary", data_at, "-w", STREAM_STAT ++ "%{http_code}", url }) catch return null;
    const argv: []const []const u8 = av.items;

    var sink = std.Io.Dir.cwd().createFile(io, outpath, .{ .truncate = true }) catch return null;
    // The sink is the call's own too: in a shared one, a sibling's curl writes its reply where this call's tail loop
    // reads. It becomes .stream-<tag>.sse once the call returns. Declared before `defer child.kill`, so it runs
    // after curl is dead and reaped and nothing holds the file open.
    defer keepLast(io, outpath, lastout);
    if (builtin.is_test) if (test_before_curl) |hold| hold();
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .{ .file = sink },
        .stderr = .ignore,
        .create_no_window = true,
    }) catch {
        sink.close(io);
        return null;
    };
    sink.close(io); // curl holds its own inherited handle; we read the file back independently
    defer child.kill(io); // kill terminates AND reaps in one idempotent call (mirrors desk.finish)
    // curl waits on its stdin for the config before it dials: this is what starts the transfer. A curl already gone
    // falls back to complete() like any other failed stream.
    if (!keyToCurl(io, &child, cfg)) return null;

    var st = StreamState{ .native = native, .ctx = ctx, .on_delta = on_delta };
    defer st.deinit(gpa);

    // ---- tail the sink until curl's end marker (STAT sentinel), curl's exit, or the stream self-completes ----
    // POSITIONAL read from a byte cursor — NOT a whole-file re-read every poll. curl only ever APPENDS to the
    // .sse scratch, so a growing `offset` stays valid; each poll reads just the new bytes into a reused buffer
    // and feeds them to feedStream (which keeps its own partial-line carry). This is O(total_bytes), not the old
    // O(final_size^2) read+rescan, and it has no fixed size cap: a native reasoning stream at NATIVE_THINK_TOKENS
    // can exceed 8MB, which the old readFileAlloc misread as "file not created yet" → spin to the wall and return
    // a silently truncated partial. curl -w appends "\n__VEILSTAT__<http_code>"; we scan for the core MARK
    // "__VEILSTAT__" (never present in SSE/NDJSON data) so a body-terminating '\n' feeds with zero delay, and
    // hold back only a trailing suffix that is a strict prefix of MARK (a sentinel straddling a read boundary).
    //
    // CURL'S EXIT ENDS THE TAIL TOO, marker or not. Every transfer curl runs ends in that marker, a failed one
    // included (a refused or timed-out connect leaves "\n__VEILSTAT__000"), but a curl that fails before its transfer
    // writes nothing at all: a request body or -K config it cannot open exits 26 with an empty stdout (curl 8.5, 8.17
    // and 8.21, measured 2026-09-17). Waiting on the marker alone held such a call silent for the whole wall, 270 s on
    // a local base, before complete() ran. So each lap asks curlExited BEFORE it reads: once curl is gone, that read
    // sees every byte curl wrote, and a lap that drains the sink without finding the marker ends the loop.
    //
    // THE POLL SLEEPS ON THE OS (bu.sleepMs), NEVER io.sleep. It runs on the chat turn's own thread (engine.zig
    // spawnTurn, a plain std.Thread), every 20 ms for the whole reply. On Windows io.sleep parks the thread on the
    // Io runtime's per-thread alert (NtWaitForAlertByThreadId), and on a thread the runtime did not spawn a wake it
    // did not ask for is `unreachable`: a Debug build panics there, and in ReleaseFast one alert cut a 600 ms
    // io.sleep to 116 ms. Alerts are sticky, so one stray alert lands in the next park (desk/src/nap.zig has the
    // 2026-09-02 desk freeze it caused). kernel32 Sleep is non-alertable, and its 20 ms keeps the poll's pace: both
    // sleeps took ~31 ms a lap at the default timer tick (measured 2026-09-16).
    const MARK = "__VEILSTAT__";
    const read_cap: usize = 256 << 10;
    const rbuf = gpa.alloc(u8, read_cap) catch return null;
    defer gpa.free(rbuf);
    var vbuf: std.ArrayListUnmanaged(u8) = .empty; // holds only the still-unfed carry (a straddled MARK prefix)
    defer vbuf.deinit(gpa);
    var offset: usize = 0;
    var last_fed: u8 = 0; // last body byte handed to feedStream — the left-context for a marker landing at vbuf[0]
    var aborted = false;
    var sentinel = false;
    var curl_code: ?u32 = null; // curl's exit code, once a lap has seen it go
    const wall: i64 = @as(i64, stream_max_s) + STREAM_WALL_SLACK_S;
    const t0 = std.Io.Timestamp.now(io, .real).toSeconds();
    while (true) {
        // COOPERATIVE ABORT (chat Stop): kill the in-flight stream promptly instead of waiting out generation. We
        // still feed whatever already arrived (st holds it), so the user keeps the streamed text.
        if (should_abort) |ab| if (ab(ctx)) {
            aborted = true;
            break;
        };
        // CIRCUIT BREAKER: a reasoning loop past the runaway thresholds never recovers usefully — stop paying
        // for its tokens. Same partial-return path as a user Stop; the drive loop simply takes another run.
        if (st.runaway) {
            std.log.scoped(.llm).warn("stream: reasoning runaway ({d} repeats, {d} looped bytes) — aborting the generation", .{ st.rsn_repeats, st.rsn_looped });
            aborted = true;
            break;
        }
        // Asked before this lap's read, never after it (CURL'S EXIT above): a curl gone by now wrote all it ever will.
        const curl_gone = curlExited(io, &child, &curl_code);
        var f = std.Io.Dir.cwd().openFile(io, outpath, .{}) catch {
            // file not created yet — curl still connecting (or it died before writing)
            if (curl_gone) break;
            if (std.Io.Timestamp.now(io, .real).toSeconds() - t0 > wall) break;
            bu.sleepMs(20); // 20ms: pick up new stream bytes fast for the desk's ~30Hz poll
            continue;
        };
        var drained = false; // this lap's read reached the end of the sink
        {
            defer f.close(io);
            // Read ACTUAL bytes from the cursor — do NOT gate on f.length(): on Windows a freshly-opened read
            // handle's length does not reflect curl's in-progress appends from the OTHER process (the metadata
            // lags the write), so gating on it stalls the stream until curl exits — the reply then lands
            // all-at-once and, with st.content still empty, falls back to complete() (no live tokens). A regular
            // file's positional read returns 0 at EOF and never blocks; more than rbuf.len pending just drains
            // across the next polls.
            const n = f.readPositionalAll(io, rbuf, offset) catch 0;
            if (n > 0) {
                vbuf.appendSlice(gpa, rbuf[0..n]) catch {};
                offset += n;
            }
            drained = n < rbuf.len;
        }
        // resolve vbuf (== last poll's carry ++ this poll's new bytes): feed body up to curl's end-marker, hold
        // back a straddled marker prefix. curl's real marker is ALWAYS newline-anchored ("\n__VEILSTAT__<code>")
        // and last in the file, so we treat a MARK match as the sentinel only when the byte before it is '\n'
        // (from this window, else `last_fed` — the byte fed in a prior poll). A bare "__VEILSTAT__" the model
        // itself emits sits inside a JSON string (never preceded by a raw '\n'), so it feeds as ordinary body
        // instead of silently truncating the reply.
        if (vbuf.items.len > 0) {
            var did_sentinel = false;
            if (std.mem.lastIndexOf(u8, vbuf.items, MARK)) |m| { // last occurrence — curl's marker is always last in the file
                const anchor: u8 = if (m > 0) vbuf.items[m - 1] else last_fed;
                if (anchor == '\n') {
                    if (m > 0) last_fed = vbuf.items[m - 1];
                    feedStream(&st, gpa, vbuf.items[0..m]); // body up to the marker (its anchoring '\n' at m-1 included)
                    if (vbuf.items.len - (m + MARK.len) >= 3) {
                        sentinel = true; // full marker + 3-digit http code present → curl finished
                    } else {
                        _ = keepFront(&vbuf, m); // marker present but the code hasn't fully landed — hold it, wait
                    }
                    did_sentinel = true;
                }
            }
            if (!did_sentinel) {
                // no newline-anchored marker → all body except a trailing suffix that is a strict prefix of MARK (a
                // real, newline-anchored marker straddling the next read boundary; a body '__VEILSTAT__' feeds through).
                const keep = vbuf.items.len - markPrefixSuffix(vbuf.items, MARK);
                if (keep > 0) {
                    last_fed = vbuf.items[keep - 1];
                    feedStream(&st, gpa, vbuf.items[0..keep]);
                }
                _ = keepFront(&vbuf, keep);
            }
        }
        if (st.done or sentinel) {
            // flush a final line that arrived without a trailing newline (native's last object can)
            if (!st.done and st.carry.items.len > 0) {
                const line = std.mem.trimEnd(u8, st.carry.items, "\r\n");
                if (line.len > 0) handleStreamLine(&st, gpa, line);
            }
            break;
        }
        if (curl_gone and drained) {
            // No marker, and none is coming: curl never ran its transfer, or something killed it mid-reply.
            std.log.scoped(.llm).warn("stream: curl exited without its end marker (exit {?d}, {d} bytes streamed)", .{ curl_code, offset });
            break;
        }
        if (std.Io.Timestamp.now(io, .real).toSeconds() - t0 > wall) break;
        bu.sleepMs(20); // 20ms: pick up new stream bytes fast for the desk's ~30Hz poll
    }

    // PROVIDER BACK-OFF: curl appended "\n__VEILSTAT__<code>" with the final HTTP status. On 429/503, record a
    // per-host cooldown so EVERY concurrent turn to this provider backs off together instead of retrying in
    // lockstep (and so the complete() fallback below waits it out). Hosted only; a clean 2xx sets nothing.
    if (!local) {
        if (trailingStatusCode(io, outpath)) |code| {
            if (code == 429 or code == 503) rate.note429(io, base_url, 0);
        }
    }

    // ACCOUNT FOR WHAT THE PROVIDER ALREADY BILLED, on every exit from here down. Nine paths below
    // `return null` so the caller falls back to complete(), and only the two SUCCESS paths metered — so
    // a streamed attempt that could not be used (tool calls it could not reconstruct, an error line, an
    // empty body) had its tokens dropped from every meter, while the fallback that re-sends the same
    // prompt WAS counted. The bill showed one call; the meters showed the other. That silently
    // under-reports real spend and misattributes what remains — and the per-label view added in 0079
    // reads straight off these meters, so the numbers a human optimises from inherited the gap.
    //
    // meterStream is a no-op unless the provider actually reported usage (`st.metered`), so this is
    // harmless on paths where nothing was billed. Double counting is impossible by construction: the
    // two sites that meter explicitly set `reported` first. (Ledger 0092.)
    var reported = false;
    defer if (!reported) meterStream(&st, local, streamAttrib(io, tag, model, base_url, call_t0));

    // ABORTED mid-stream (chat Stop): return whatever already streamed as a partial Step — do NOT fall back to
    // complete() (that re-runs the whole inference, defeating the abort) and do NOT take the empty→null path
    // below. ok=true with partial (possibly empty) content; the caller's next stop check commits this.
    if (aborted) {
        const c_owned = gpa.dupe(u8, st.content.items) catch return null;
        const r_owned = gpa.dupe(u8, st.reasoning.items) catch {
            gpa.free(c_owned);
            return null;
        };
        return .{ .content = c_owned, .reasoning = r_owned, .calls = &.{}, .ok = true, .truncated = st.truncated };
    }

    // ---- decide: return a clean streamed Step, or null → complete() reparses authoritatively ----
    if (st.failed) return null; // an error line — let complete() surface the exact error

    // DECLINED (Step.refused): the provider answered, and its answer is that it will not take this request. Returned
    // as it is, never null: complete() would send the same body again for the same verdict, which is what every
    // refused stream did (conv c6b018d92: each refused chat call billed twice its prompt). What streamed before a
    // mid-stream decline is dropped, tool calls included - a partial the provider withdrew is not an answer.
    if (st.refused) {
        const c_owned = gpa.dupe(u8, "") catch return null;
        const r_owned = gpa.dupe(u8, "") catch {
            gpa.free(c_owned);
            return null;
        };
        meterStream(&st, local, streamAttrib(io, tag, model, base_url, call_t0));
        reported = true;
        const step = Step{ .content = c_owned, .reasoning = r_owned, .calls = &.{}, .ok = true, .refused = true };
        recordDataset(gpa, tag, model, base_url, body, &step, @intCast(@max(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds - call_t0, std.time.ns_per_ms), 0)), st.p_in, st.p_out, false);
        return step;
    }

    // DID THE STREAM SAY IT ENDED? A provider ends a stream with a finish_reason and [DONE] (native: done:true).
    // Reaching curl's -w marker proves only that curl stopped: curl writes it after a --max-time cut or a dropped
    // transfer too. Measured: a reasoning-only reply cut at the 240 s --max-time, with neither, came back ok and
    // untruncated, went into the training set labelled "stop", and reset its provider's run of failures as if it
    // had answered. What arrived is still returned below (the reasoning is real); it is marked, and the caller
    // decides what an unfinished reply is worth (Step.incomplete). The warning is logged where such a reply is
    // returned, not here: a stream that falls back to complete() below (nothing streamed - a 401 envelope, a curl
    // that never ran - or tool calls it could not rebuild) returns no reply to call incomplete.
    const incomplete = !st.done and !st.finish_seen;

    if (st.saw_tool_calls) {
        // Assemble the call(s) FROM THE STREAM — native from the single captured NDJSON line, hosted from the
        // per-index SSE fragments (ToolAccum). Returning them here avoids a second complete() inference just to
        // reparse the call.
        const calls = if (native) parseNativeToolCalls(gpa, st.tool_line.items) else reconstructSseToolCalls(gpa, &st);
        if (calls.len > 0) {
            const c_owned = gpa.dupe(u8, st.content.items) catch {
                freeCalls(gpa, calls);
                return null;
            };
            const r_owned = gpa.dupe(u8, st.reasoning.items) catch {
                gpa.free(c_owned);
                freeCalls(gpa, calls);
                return null;
            };
            meterStream(&st, local, streamAttrib(io, tag, model, base_url, call_t0));
            reported = true;
            if (incomplete) logIncompleteStream(curl_code, offset);
            const step = Step{ .content = c_owned, .reasoning = r_owned, .calls = calls, .ok = true, .truncated = st.truncated, .incomplete = incomplete };
            recordDataset(gpa, tag, model, base_url, body, &step, @intCast(@max(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds - call_t0, std.time.ns_per_ms), 0)), st.p_in, st.p_out, false);
            return step;
        }
        freeCalls(gpa, calls); // couldn't reconstruct (native miss, or hosted fragments with no usable name) → complete()
        return null;
    }

    if (st.content.items.len == 0 and st.reasoning.items.len == 0) return null; // nothing streamed → complete()

    const c_owned = gpa.dupe(u8, st.content.items) catch return null;
    const r_owned = gpa.dupe(u8, st.reasoning.items) catch {
        gpa.free(c_owned);
        return null;
    };
    meterStream(&st, local, streamAttrib(io, tag, model, base_url, call_t0));
    reported = true;
    if (incomplete) logIncompleteStream(curl_code, offset);
    // THE REASONING OVERRAN THE CALL (Quirk.reasoning_overruns, for the dial's auto setting): what streamed was reasoning
    // alone, no answer, and the stream was cut - at the output limit, or without an end, the deadline's shape - at a
    // budget at or past the reasoning floor. A Stop's partial returned above and never counts; a reply that answered,
    // however cut, is not this.
    if ((incomplete or st.truncated) and r_owned.len > 0 and std.mem.trim(u8, c_owned, " \r\n\t").len == 0 and budget_tokens >= REASONING_MIN_TOKENS) learnReasoningOverrun(io, model);
    const step = Step{ .content = c_owned, .reasoning = r_owned, .calls = &.{}, .ok = true, .truncated = st.truncated, .incomplete = incomplete };
    // THE headline record: the streamed chat answer is the turn the user actually saw.
    recordDataset(gpa, tag, model, base_url, body, &step, @intCast(@max(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds - call_t0, std.time.ns_per_ms), 0)), st.p_in, st.p_out, false);
    return step;
}

/// Hand one completed call to the training-set recorder. Inert (one atomic load) unless a set is
/// recording — this sits on every completion path, so it must cost nothing when it is off.
///
/// The assistant's tool calls are rebuilt into OpenAI WIRE shape here rather than in dataset.zig:
/// `ToolCall.args` holds the DECODED argument text on both transports (the OpenAI path parses the
/// JSON string out, the native path stringifies the object), and a training record wants what the
/// wire format wants — `arguments` as a JSON string. Doing it at the one place that knows the
/// transport keeps the recorder transport-agnostic.
fn recordDataset(
    gpa: std.mem.Allocator,
    tag: []const u8,
    model: []const u8,
    base_url: []const u8,
    body: []const u8,
    step: *const Step,
    ms: u64,
    tok_in: u64,
    tok_out: u64,
    raw_prompt: bool,
) void {
    if (!dataset.armed()) return;
    var tc: std.ArrayListUnmanaged(u8) = .empty;
    defer tc.deinit(gpa);
    for (step.calls, 0..) |c, i| {
        if (i > 0) tc.append(gpa, ',') catch return;
        tc.appendSlice(gpa, "{\"id\":") catch return;
        jstr(gpa, &tc, c.id) catch return;
        tc.appendSlice(gpa, ",\"type\":\"function\",\"function\":{\"name\":") catch return;
        jstr(gpa, &tc, c.name) catch return;
        tc.appendSlice(gpa, ",\"arguments\":") catch return;
        jstr(gpa, &tc, c.args) catch return;
        tc.appendSlice(gpa, "}}") catch return;
    }
    dataset.recordCall(.{
        .role_label = tag,
        .model = model,
        .base_url = base_url,
        .request_body = body,
        .content = step.content,
        .reasoning = step.reasoning,
        .tool_calls = tc.items,
        // "incomplete": a stream that never said it ended (Step.incomplete) - not a "stop", whatever arrived
        .finish_reason = if (step.refused) "content_filter" else if (step.truncated) "length" else if (step.incomplete) "incomplete" else if (step.calls.len > 0) "tool_calls" else "stop",
        .ok = step.ok,
        .ms = ms,
        .tokens_in = tok_in,
        .tokens_out = tok_out,
        .raw_prompt = raw_prompt,
    });
}

fn trimSlash(s: []const u8) []const u8 {
    return if (s.len > 0 and s[s.len - 1] == '/') s[0 .. s.len - 1] else s;
}
fn oom(gpa: std.mem.Allocator) Reply {
    return .{ .content = gpa.dupe(u8, ERR_OOM) catch @constCast("oom"), .ok = false };
}
/// A failed Reply holding its OWN copy of `msg`. The caller still owns `msg`: a message formatted for the call
/// is freed by the caller after this returns (`defer gpa.free(why)`), never passed in straight from allocPrint.
fn err(gpa: std.mem.Allocator, msg: []const u8) Reply {
    noteErr(msg);
    return .{ .content = gpa.dupe(u8, msg) catch @constCast("error"), .ok = false };
}
/// The Step twin of err(): it copies `msg` too, so the same rule holds for a formatted message.
fn stepErr(gpa: std.mem.Allocator, msg: []const u8) Step {
    noteErr(msg);
    return .{ .content = gpa.dupe(u8, msg) catch @constCast("error"), .reasoning = gpa.dupe(u8, "") catch @constCast(""), .calls = &.{}, .ok = false };
}

/// Append a JSON-escaped, quoted string. Multibyte runs are copied verbatim only when they decode as valid
/// UTF-8; any invalid, lone, or truncated byte is replaced with U+FFFD. This matters because the body is
/// shipped raw by `curl --data-binary`: a single bad byte makes it invalid UTF-8 and OpenAI answers
/// `400 ... error parsing the body`. Such bytes turn up when `max_tokens` truncates output mid-codepoint or a
/// tool result carries arbitrary bytes — both echoed back into the next request.
pub fn jstr(gpa: std.mem.Allocator, list: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try list.append(gpa, '"');
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            switch (c) {
                '"' => try list.appendSlice(gpa, "\\\""),
                '\\' => try list.appendSlice(gpa, "\\\\"),
                '\n' => try list.appendSlice(gpa, "\\n"),
                '\r' => try list.appendSlice(gpa, "\\r"),
                '\t' => try list.appendSlice(gpa, "\\t"),
                else => if (c < 0x20) {
                    var b: [6]u8 = undefined;
                    try list.appendSlice(gpa, std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch "");
                } else try list.append(gpa, c),
            }
            i += 1;
            continue;
        }
        if (std.unicode.utf8ByteSequenceLength(c)) |len| {
            if (i + len <= s.len) {
                if (std.unicode.utf8Decode(s[i .. i + len])) |_| {
                    try list.appendSlice(gpa, s[i .. i + len]);
                    i += len;
                    continue;
                } else |_| {}
            }
        } else |_| {}
        try list.appendSlice(gpa, "\u{FFFD}");
        i += 1;
    }
    try list.append(gpa, '"');
}

test "self-healing quirks: detect temperature constraints, rewrite the body, extract the model" {
    const gpa = std.testing.allocator;

    // the observed Kimi error → pin temperature to 1
    const kimi = detectQuirk("invalid temperature: only 1 is allowed for this model").?;
    try std.testing.expectEqual(TempRule.force, kimi.temp);
    try std.testing.expectEqual(@as(f32, 1.0), kimi.temp_val);
    // a reasoning-model "unsupported" phrasing → drop temperature
    try std.testing.expectEqual(TempRule.drop, detectQuirk("temperature is not supported with this model").?.temp);
    // Anthropic's retirement of sampling parameters (Claude Opus 4.7 and every model since), in both of the
    // envelopes it answers with: the OpenAI-compatible /chat/completions one and the native one, as the HTTP-error
    // text post() hands over. Drop, not pin: the field is gone, not narrowed.
    try std.testing.expectEqual(TempRule.drop, detectQuirk("HTTP 400: {\"error\":{\"code\":\"invalid_request_error\",\"message\":\"temperature is deprecated for this model.\",\"type\":\"invalid_request_error\"}}").?.temp);
    try std.testing.expectEqual(TempRule.drop, detectQuirk("HTTP 400: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"`temperature` is deprecated for this model.\"},\"request_id\":\"req_011CVx\"}").?.temp);
    // an unrelated error is not a quirk we heal
    try std.testing.expect(detectQuirk("rate limit exceeded, please retry") == null);
    try std.testing.expect(detectQuirk("context length exceeded") == null);
    // a CLAMP/RANGE constraint is NOT a drop: dropping temperature would be the wrong, permanently-learned
    // fix — surface it instead so the caller (or a future rule) handles the real bound.
    try std.testing.expect(detectQuirk("temperature cannot exceed 2") == null);
    try std.testing.expect(detectQuirk("temperature must be between 0 and 2") == null);
    // the value-pin tokens don't misfire on multi-digit values
    try std.testing.expect(detectQuirk("temperature: only 10 is the cap") == null);

    // FORCE rewrites the sent value to a CLEAN whole number (providers reject "1.00" where they want "1")
    const b1 = applyQuirk(gpa, "{\"model\":\"kimi-k3\",\"messages\":[],\"temperature\":0.50,\"max_tokens\":8}", kimi).?;
    defer gpa.free(b1);
    try std.testing.expectEqualStrings("{\"model\":\"kimi-k3\",\"messages\":[],\"temperature\":1,\"max_tokens\":8}", b1);
    // already at the required value → null (no wasted retry)
    try std.testing.expect(applyQuirk(gpa, "{\"model\":\"x\",\"temperature\":1,\"max_tokens\":8}", kimi) == null);
    // FORCE with no temperature field present → insert it before the closing brace
    const b2 = applyQuirk(gpa, "{\"model\":\"x\",\"max_tokens\":8}", kimi).?;
    defer gpa.free(b2);
    try std.testing.expectEqualStrings("{\"model\":\"x\",\"max_tokens\":8,\"temperature\":1}", b2);

    // DROP removes the field AND its leading comma
    const drop = Quirk{ .temp = .drop };
    const b3 = applyQuirk(gpa, "{\"model\":\"x\",\"messages\":[],\"temperature\":0.50,\"max_tokens\":8}", drop).?;
    defer gpa.free(b3);
    try std.testing.expectEqualStrings("{\"model\":\"x\",\"messages\":[],\"max_tokens\":8}", b3);
    // DROP when temperature is first → consumes the TRAILING comma instead
    const b4 = applyQuirk(gpa, "{\"temperature\":0.50,\"model\":\"x\"}", drop).?;
    defer gpa.free(b4);
    try std.testing.expectEqualStrings("{\"model\":\"x\"}", b4);
    // DROP with nothing to remove → null
    try std.testing.expect(applyQuirk(gpa, "{\"model\":\"x\",\"max_tokens\":8}", drop) == null);

    // the model id rides out of the request body for the learn step
    try std.testing.expectEqualStrings("kimi-k3", bodyModel("{\"model\":\"kimi-k3\",\"messages\":[]}").?);
    try std.testing.expect(bodyModel("{\"messages\":[]}") == null);
}

test "a model that retired temperature (Anthropic's 'deprecated for this model' 400) is healed once and never sent it again, streamed or not" {
    // The stand-in refuses any body that carries temperature with the error Anthropic returns for every Claude model
    // since Opus 4.7, and answers one that does not. Before the heal read "deprecated", every such call failed.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    defer quirk_tbl = saved_tbl;
    quirk_tbl = @splat(.{});

    const root = "zig-llm-temp-retired-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const refused = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"`temperature` is deprecated for this model.\"}}";
    const R_REFUSED = 0;
    const R_STREAM = 1;
    const routes = [_]fakehttp.Route{
        .{ .method = "POST", .path = "/chat/completions", .reply = std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ refused.len, refused }), .has = &.{"\"temperature\":"} },
        .{ .method = "POST", .path = "/chat/completions", .reply = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"streamed\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"), .has = &.{"\"stream\":true"} },
    };
    var srv: fakehttp.Server = undefined;
    try srv.startRouted(io, &routes, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"},\"finish_reason\":\"stop\"}]}"));
    var srv_up = true;
    defer if (srv_up) srv.stop();
    var ub: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});
    const m = "test/sampling-retired";
    const msgs = "{\"role\":\"user\",\"content\":\"next step\"}";
    const Sink = struct {
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    var ctx: u8 = 0;

    // 1. the chat's reply, streamed at 0.7 as the engine sends it: the stream is refused, its blocking fallback is
    //    refused too, healed by dropping the field and answered - and the drop is learned
    {
        var s = completeStream(gpa, io, root, "chat", base, "", m, msgs, "", 64, 0.7, &ctx, Sink.onDelta, null);
        defer s.deinit(gpa);
        try std.testing.expect(s.ok);
        try std.testing.expectEqualStrings("answered", s.content);
        try std.testing.expectEqual(TempRule.drop, quirkFor(io, m).temp);
    }
    // 2. the next reply leaves temperature out from the start and streams
    {
        var s = completeStream(gpa, io, root, "chat", base, "", m, msgs, "", 64, 0.7, &ctx, Sink.onDelta, null);
        defer s.deinit(gpa);
        try std.testing.expect(s.ok);
        try std.testing.expectEqualStrings("streamed", s.content);
    }
    // 3. so does a one-shot classifier pinned at 0
    {
        const r = chatTemp(gpa, io, root, "flare", base, "", m, "classify", "the hive is calm", 64, 0);
        defer gpa.free(r.content);
        try std.testing.expect(r.ok);
        try std.testing.expectEqualStrings("answered", r.content);
    }
    srv.stop(); // joins the serve thread; the route counts are final after it
    srv_up = false;
    // the first reply's two refusals (its stream, its fallback), then its healed retry, one stream, one classifier call
    try std.testing.expectEqual(@as(u32, 2), srv.used[R_REFUSED]);
    try std.testing.expectEqual(@as(u32, 1), srv.used[R_STREAM]);
    try std.testing.expectEqual(@as(usize, 5), srv.countCalls("POST", "/chat/completions"));
}

test "malformed-body recovery: detect the error, truncate to the last intact turn, never end on a dangling tool-call" {
    // The provider complaint that means OUR request body is broken (DeepSeek's exact phrasing + variants).
    try std.testing.expect(isMalformedBodyError("Failed to parse the request body as JSON: messages[7].?: expected `,` or `}` at line 1 column 18060"));
    try std.testing.expect(isMalformedBodyError("{\"error\":{\"message\":\"invalid json in request\"}}"));
    try std.testing.expect(!isMalformedBodyError("rate limit exceeded"));
    try std.testing.expect(!isMalformedBodyError("The reasoning_content in the thinking mode must be passed back to the API."));

    const gpa = std.testing.allocator;
    // A clean array returns its whole length (send untouched).
    const clean = "{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"ok\"}";
    try std.testing.expectEqual(clean.len, validMessagePrefixLen(gpa, clean));

    // The observed corruption: a user turn whose content string is UNTERMINATED, then more turns — and the
    // trailing turn's braces even rebalance (the live failure had the tail re-close inside "tools", fooling
    // a brace-counter). The real-parser cut must still stop at the last INTACT turn (the assistant).
    const broken = "{\"role\":\"user\",\"content\":\"first\"}" ++
        ",{\"role\":\"assistant\",\"content\":\"done\"}" ++
        ",{\"role\":\"user\",\"content\":\"gain root on " ++ // <- no closing quote/brace
        ",{\"role\":\"assistant\",\"content\":\"next\"}";
    const plen = validMessagePrefixLen(gpa, broken);
    const kept = broken[0..plen];
    try std.testing.expect(std.mem.endsWith(u8, kept, "\"content\":\"done\"}")); // stops at the last intact turn
    try std.testing.expect(std.mem.indexOf(u8, kept, "gain root") == null); // the corrupt turn is gone
    // And it is a complete, parseable array once wrapped.
    const doc = std.fmt.allocPrint(gpa, "[{s}]", .{kept}) catch unreachable;
    defer gpa.free(doc);
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, doc, .{}) catch unreachable;
    parsed.deinit();

    // safeMessagePrefix additionally refuses to end on an assistant tool_calls turn whose results were cut.
    const dangling = "{\"role\":\"user\",\"content\":\"q\"}" ++
        ",{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"1\"}]}" ++
        ",{\"role\":\"user\",\"content\":\"unterminated ";
    const safe = safeMessagePrefix(gpa, dangling);
    try std.testing.expect(std.mem.endsWith(u8, safe, "\"content\":\"q\"}")); // dropped the dangling tool-call turn too
    try std.testing.expect(std.mem.indexOf(u8, safe, "tool_calls") == null);
}

test "reasoning-echo quirk: detected from the thinking-mode error, learned per model, merges with temp" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // The exact DeepSeek phrasing, and a JSON-wrapped variant, both trip the predicate; unrelated errors do not.
    try std.testing.expect(isReasoningEchoError("The reasoning_content in the thinking mode must be passed back to the API."));
    try std.testing.expect(isReasoningEchoError("{\"error\":{\"message\":\"reasoning_content must be passed back\"}}"));
    try std.testing.expect(!isReasoningEchoError("rate limit exceeded, please retry"));
    try std.testing.expect(!isReasoningEchoError("temperature is not supported with this model"));

    // Unknown until learned; learning flips it on for THAT model only.
    try std.testing.expect(!reasoningEchoFor(io, "reasoner-x"));
    learnReasoningEcho(io, "reasoner-x");
    try std.testing.expect(reasoningEchoFor(io, "reasoner-x"));
    try std.testing.expect(!reasoningEchoFor(io, "reasoner-y"));

    // Merge both directions: a temp rule learned after the echo must not clobber it, and vice versa.
    learnQuirk(io, "reasoner-x", .{ .temp = .force, .temp_val = 1.0 });
    try std.testing.expect(reasoningEchoFor(io, "reasoner-x")); // echo survived the temp write
    try std.testing.expectEqual(TempRule.force, quirkFor(io, "reasoner-x").temp);
    learnReasoningEcho(io, "kimi-merge");
    learnQuirk(io, "kimi-merge", .{ .temp = .drop });
    try std.testing.expect(reasoningEchoFor(io, "kimi-merge"));
    try std.testing.expectEqual(TempRule.drop, quirkFor(io, "kimi-merge").temp);
}

test "quirk store: lessons survive a restart — saved on learn, loaded at init, merged per model" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-quirkstore-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    // The table + store handle are process globals the other quirk tests share: run this test on a clean
    // table, and put everything back (store OFF included) so no other test starts persisting or loses a
    // lesson it learned earlier.
    const saved_tbl = quirk_tbl;
    const saved_store_len = quirk_store_len;
    defer {
        quirk_tbl = saved_tbl;
        quirk_store_len = saved_store_len;
    }
    quirk_tbl = @splat(.{});

    // init with no file yet: creates the dir, loads nothing, arms persistence.
    initQuirkStore(io, root);
    try std.testing.expectEqual(TempRule.keep, quirkFor(io, "persist-x").temp);

    // Each learn writes through — the file exists and carries the model NAME (the durable key), not a hash.
    learnQuirk(io, "persist-x", .{ .temp = .force, .temp_val = 1.0 });
    learnReasoningEcho(io, "persist-x");
    learnReasoningOverrun(io, "persist-x");
    learnQuirk(io, "persist-y", .{ .temp = .drop });
    {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, root ++ "/" ++ QUIRK_STORE_BASENAME, gpa, .limited(64 << 10));
        defer gpa.free(raw);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"persist-x\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"force\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"reasoning_overruns\":true") != null);
    }

    // "RESTART": wipe RAM, re-init from the same dir — every lesson is back, merged per model.
    quirk_tbl = @splat(.{});
    initQuirkStore(io, root);
    try std.testing.expectEqual(TempRule.force, quirkFor(io, "persist-x").temp);
    try std.testing.expectEqual(@as(f32, 1.0), quirkFor(io, "persist-x").temp_val);
    try std.testing.expect(reasoningEchoFor(io, "persist-x"));
    try std.testing.expect(reasoningOverrunsFor(io, "persist-x")); // the overrun lesson survives the restart too
    try std.testing.expect(modelReasons(io, "persist-x")); // and brought "seen reasoning" with it
    try std.testing.expectEqual(TempRule.drop, quirkFor(io, "persist-y").temp);
    try std.testing.expect(!reasoningEchoFor(io, "persist-y"));
    try std.testing.expect(!reasoningOverrunsFor(io, "persist-y")); // a lesson about one model is not about another

    // A fresh lesson beats the stale file field, but never loses a field only the file carries: relearn
    // persist-x's temp rule as .drop — after another restart both the new rule AND the old echo survive.
    learnQuirk(io, "persist-x", .{ .temp = .drop });
    quirk_tbl = @splat(.{});
    initQuirkStore(io, root);
    try std.testing.expectEqual(TempRule.drop, quirkFor(io, "persist-x").temp);
    try std.testing.expect(reasoningEchoFor(io, "persist-x"));

    // Corrupt and FUTURE lines never break a load (best-effort contract): junk is skipped, a line with an
    // unknown field — a constraint class this build predates — still lands its known fields.
    const dir2 = root ++ "/fwd";
    _ = std.Io.Dir.cwd().createDirPathStatus(io, dir2, .default_dir) catch {};
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dir2 ++ "/" ++ QUIRK_STORE_BASENAME, .data = "not json at all\n" ++
        "{\"model\":\"persist-z\",\"temp\":\"force\",\"temp_val\":1,\"reasoning_echo\":true,\"max_tokens_cap\":4096}\n" });
    quirk_tbl = @splat(.{});
    initQuirkStore(io, dir2);
    try std.testing.expectEqual(TempRule.force, quirkFor(io, "persist-z").temp);
    try std.testing.expect(reasoningEchoFor(io, "persist-z"));
    try std.testing.expect(!reasoningOverrunsFor(io, "persist-z")); // a line from before the field: no overrun invented
}

test "reasoningSpliceOffset finds the tool-call turn head, skips plain + already-echoed turns" {
    // A tool-call turn with no reasoning_content: splice right after the head.
    const b1 = "{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{}]},{\"role\":\"tool\",\"content\":\"r\"}";
    const off = reasoningSpliceOffset(b1).?;
    try std.testing.expectEqualStrings(",\"content\":", b1[off .. off + 11]); // lands between "assistant" and ,"content"
    // Already echoed ⇒ no splice (would double it). The leading user turn matters: it gives the assistant
    // object its head comma, so this genuinely exercises the already-carries-it branch (not head-not-found).
    const b2 = "{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"reasoning_content\":\"t\",\"tool_calls\":[{}]},{\"role\":\"tool\",\"content\":\"r\"}";
    try std.testing.expect(reasoningSpliceOffset(b2) == null);
    // No tool-call turn at all (a plain assistant answer) ⇒ nothing to heal.
    const b3 = "{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"done\"}";
    try std.testing.expect(reasoningSpliceOffset(b3) == null);
    // The LAST assistant object wins: an older summary turn must not shadow the real tool-call turn.
    const b4 = "{\"role\":\"assistant\",\"content\":\"summary\"},{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{}]},{\"role\":\"tool\",\"content\":\"r\"}";
    const off4 = reasoningSpliceOffset(b4).?;
    try std.testing.expect(std.mem.indexOfPos(u8, b4, off4, "\"tool_calls\"") != null);
    try std.testing.expect(off4 > std.mem.indexOf(u8, b4, "summary").?); // past the summary turn
    // The swarm mind loop's exact serialization (tool_call_id results) splices the same way.
    const b5 = "{\"role\":\"user\",\"content\":\"go\"},{\"role\":\"assistant\",\"content\":\"on it\",\"tool_calls\":[{\"id\":\"a\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}]},{\"role\":\"tool\",\"tool_call_id\":\"a\",\"content\":\"data\"}";
    const off5 = reasoningSpliceOffset(b5).?;
    try std.testing.expectEqualStrings(",\"content\":", b5[off5 .. off5 + 11]);
    // A tool RESULT that mentions the key as escaped text must not read as "already echoed": the JSON
    // string escaping (\" not ") keeps the byte search from matching inside content — pinned here.
    const b6 = "{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{}]},{\"role\":\"tool\",\"content\":\"docs say \\\"reasoning_content\\\" is required\"}";
    try std.testing.expect(reasoningSpliceOffset(b6) != null);
}

test "withReasoningEcho splices a dispatch-time copy for a fallback rung, empty reasoning included" {
    const gpa = std.testing.allocator;
    const conv = "{\"role\":\"user\",\"content\":\"go\"},{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{}]},{\"role\":\"tool\",\"content\":\"r\"}";
    // The failing setup: the tool-call turn came from a NON-thinking primary, so there is no reasoning
    // text — the echo must still land, as the verbatim "" (DeepSeek itself returns "" and expects it
    // passed back exactly; see the fn doc).
    const empty_echo = withReasoningEcho(gpa, conv, "").?;
    defer gpa.free(empty_echo);
    try std.testing.expect(std.mem.indexOf(u8, empty_echo, ",{\"role\":\"assistant\",\"reasoning_content\":\"\",\"content\":\"\"") != null);
    // With reasoning text, the echo carries it JSON-encoded, and every byte around the splice survives.
    const spliced = withReasoningEcho(gpa, conv, "thought \"x\"").?;
    defer gpa.free(spliced);
    try std.testing.expect(std.mem.indexOf(u8, spliced, "\"reasoning_content\":\"thought \\\"x\\\"\"") != null);
    try std.testing.expect(std.mem.startsWith(u8, spliced, "{\"role\":\"user\",\"content\":\"go\"},{\"role\":\"assistant\""));
    try std.testing.expect(std.mem.endsWith(u8, spliced, ",{\"role\":\"tool\",\"content\":\"r\"}"));
    // Already echoed ⇒ null: the caller dispatches the original conv unchanged.
    try std.testing.expect(withReasoningEcho(gpa, spliced, "t") == null);
    // A PLAIN assistant turn is spliced too — the newer enforcement rejects any bare assistant message
    // (replayed history is plain), so presence must be repaired everywhere, newest still verbatim.
    const plain = withReasoningEcho(gpa, "{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"done\"}", "t").?;
    defer gpa.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, ",{\"role\":\"assistant\",\"reasoning_content\":\"t\",\"content\":\"done\"}") != null);
    // A slice that STARTS with an assistant object (msgTail strips the leading comma) is healed too.
    const headless = withReasoningEcho(gpa, "{\"role\":\"assistant\",\"content\":\"a\",\"tool_calls\":[{}]},{\"role\":\"tool\",\"content\":\"r\"}", "t").?;
    defer gpa.free(headless);
    try std.testing.expect(std.mem.startsWith(u8, headless, "{\"role\":\"assistant\",\"reasoning_content\":\"t\",\"content\":\"a\""));
}

test "withReasoningEcho heals EVERY bare assistant turn — newest gets the saved reasoning, older the empty echo" {
    const gpa = std.testing.allocator;
    // Two consecutive fallback-served tool rounds: both assistant turns landed bare (the builder echoes
    // inline only for the primary's quirk). A newest-only heal would leave turn 1 bare and re-400 forever.
    const conv = "{\"role\":\"user\",\"content\":\"go\"}" ++
        ",{\"role\":\"assistant\",\"content\":\"a\",\"tool_calls\":[{\"id\":\"1\"}]},{\"role\":\"tool\",\"tool_call_id\":\"1\",\"content\":\"r1\"}" ++
        ",{\"role\":\"assistant\",\"content\":\"b\",\"tool_calls\":[{\"id\":\"2\"}]},{\"role\":\"tool\",\"tool_call_id\":\"2\",\"content\":\"r2\"}";
    const spliced = withReasoningEcho(gpa, conv, "t2").?;
    defer gpa.free(spliced);
    try std.testing.expect(std.mem.indexOf(u8, spliced, "\"reasoning_content\":\"\",\"content\":\"a\"") != null); // older turn: the empty echo
    try std.testing.expect(std.mem.indexOf(u8, spliced, "\"reasoning_content\":\"t2\",\"content\":\"b\"") != null); // newest turn: the saved reasoning
    // Idempotent: a healed buffer has nothing left to splice.
    try std.testing.expect(withReasoningEcho(gpa, spliced, "t2") == null);
    // Mixed buffer: an already-echoed turn is left alone, only the bare one is healed.
    const mixed = "{\"role\":\"user\",\"content\":\"go\"}" ++
        ",{\"role\":\"assistant\",\"reasoning_content\":\"kept\",\"content\":\"a\",\"tool_calls\":[{\"id\":\"1\"}]},{\"role\":\"tool\",\"tool_call_id\":\"1\",\"content\":\"r1\"}" ++
        ",{\"role\":\"assistant\",\"content\":\"b\",\"tool_calls\":[{\"id\":\"2\"}]},{\"role\":\"tool\",\"tool_call_id\":\"2\",\"content\":\"r2\"}";
    const m = withReasoningEcho(gpa, mixed, "t2").?;
    defer gpa.free(m);
    try std.testing.expect(std.mem.indexOf(u8, m, "\"reasoning_content\":\"kept\",\"content\":\"a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, m, "\"reasoning_content\":\"t2\",\"content\":\"b\"") != null);
    try std.testing.expect(withReasoningEcho(gpa, m, "t2") == null);
}

test "withReasoningEcho on a FULL request body: splices inside messages, leaves model/tools untouched" {
    // The transport-level heal (healEchoError) and pre-apply operate on the whole body, not a bare conv
    // slice — the assistant objects inside "messages":[…] carry the same byte shape, and jstr-escaped
    // string values cannot fake a turn head.
    const gpa = std.testing.allocator;
    const body = "{\"model\":\"deepseek-chat\",\"messages\":[{\"role\":\"system\",\"content\":\"s\"},{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"done\"},{\"role\":\"user\",\"content\":\"next\"}],\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"t\",\"description\":\"a tool\",\"parameters\":{}}}],\"max_tokens\":100}";
    const healed = withReasoningEcho(gpa, body, "").?;
    defer gpa.free(healed);
    try std.testing.expect(std.mem.indexOf(u8, healed, ",{\"role\":\"assistant\",\"reasoning_content\":\"\",\"content\":\"done\"}") != null);
    try std.testing.expect(std.mem.startsWith(u8, healed, "{\"model\":\"deepseek-chat\""));
    try std.testing.expect(std.mem.endsWith(u8, healed, ",\"max_tokens\":100}"));
    // Idempotent on the healed body — the pre-apply must not grow requests turn over turn.
    try std.testing.expect(withReasoningEcho(gpa, healed, "") == null);
}

test "nextMissingEchoOffset walks every bare assistant turn — plain history turns included" {
    // bare tool-call turn, then a bare PLAIN turn (matched too — the newer enforcement rejects any
    // assistant message lacking the field), then an echoed tool-call turn (skipped), then a second
    // bare tool-call turn.
    const buf = "{\"role\":\"user\",\"content\":\"go\"}" ++
        ",{\"role\":\"assistant\",\"content\":\"a\",\"tool_calls\":[{}]},{\"role\":\"tool\",\"content\":\"r\"}" ++
        ",{\"role\":\"assistant\",\"content\":\"plain\"}" ++
        ",{\"role\":\"assistant\",\"reasoning_content\":\"t\",\"content\":\"c\",\"tool_calls\":[{}]},{\"role\":\"tool\",\"content\":\"r\"}" ++
        ",{\"role\":\"assistant\",\"content\":\"d\",\"tool_calls\":[{}]},{\"role\":\"tool\",\"content\":\"r\"}";
    const o1 = nextMissingEchoOffset(buf, 0).?;
    try std.testing.expectEqualStrings(",\"content\":\"a\"", buf[o1 .. o1 + 14]);
    const o2 = nextMissingEchoOffset(buf, o1).?;
    try std.testing.expectEqualStrings(",\"content\":\"plain\"", buf[o2 .. o2 + 18]);
    const o3 = nextMissingEchoOffset(buf, o2).?;
    try std.testing.expectEqualStrings(",\"content\":\"d\"", buf[o3 .. o3 + 14]);
    try std.testing.expect(nextMissingEchoOffset(buf, o3) == null);
    // A slice STARTING with a bare assistant object (msgTail strips the leading comma) is matched at 0.
    const at0 = "{\"role\":\"assistant\",\"content\":\"x\"},{\"role\":\"user\",\"content\":\"next\"}";
    const o0 = nextMissingEchoOffset(at0, 0).?;
    try std.testing.expectEqualStrings(",\"content\":\"x\"", at0[o0 .. o0 + 14]);
    try std.testing.expect(nextMissingEchoOffset(at0, o0) == null);
    // A tool result quoting the key as ESCAPED text does not mark the turn as echoed.
    const esc = "{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{}]},{\"role\":\"tool\",\"content\":\"docs say \\\"reasoning_content\\\" is required\"}";
    try std.testing.expect(nextMissingEchoOffset(esc, 0) != null);
}

test "jstr sanitizes invalid UTF-8 and stays valid JSON" {
    const gpa = std.testing.allocator;
    const dirty = "ok\t\"q\\\" é中😀" ++ "\x80" ++ "x\xc3" ++ "\xff" ++ "\xc0\x80";
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);
    try jstr(gpa, &out, dirty);

    try std.testing.expect(std.unicode.utf8ValidateSlice(out.items));
    const doc = try std.fmt.allocPrint(gpa, "{{\"k\":{s}}}", .{out.items});
    defer gpa.free(doc);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, doc, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("k").? == .string);
    const v = parsed.value.object.get("k").?.string;
    try std.testing.expect(std.mem.startsWith(u8, v, "ok\t\"q\\\" é中😀"));
    try std.testing.expect(std.mem.indexOf(u8, v, "\u{FFFD}") != null);
}

test "parseOllamaNative re-serializes an arguments OBJECT into a JSON-string ToolCall" {
    const gpa = std.testing.allocator;
    const raw =
        \\{"model":"gpt-oss:20b","message":{"role":"assistant","content":"","thinking":"I should write the file now.",
        \\"tool_calls":[{"function":{"name":"write_file","arguments":{"path":"x.py","content":"print(1)"}}}]},
        \\"done_reason":"stop","eval_count":42,"prompt_eval_count":100}
    ;
    var step = parseOllamaNative(gpa, "http://localhost:11434/v1", raw, .{});
    defer step.deinit(gpa);
    try std.testing.expect(step.ok);
    try std.testing.expectEqual(@as(usize, 1), step.calls.len);
    try std.testing.expectEqualStrings("write_file", step.calls[0].name);
    try std.testing.expect(std.mem.indexOf(u8, step.calls[0].args, "x.py") != null);
    const ap = try std.json.parseFromSlice(std.json.Value, gpa, step.calls[0].args, .{});
    defer ap.deinit();
    try std.testing.expectEqualStrings("x.py", ap.value.object.get("path").?.string);
    try std.testing.expectEqualStrings("print(1)", ap.value.object.get("content").?.string);
    try std.testing.expectEqualStrings("I should write the file now.", step.reasoning);
    // native calls carry NO id on the wire — one must be MINTED, never empty. The whole client tool bridge
    // keys on it: /tool_result refuses an empty id (acks included), so an id-less call can only ever time out
    // as "(no desk/CLI client picked up …)" — the wall that made local models' tools look broken.
    try std.testing.expect(step.calls[0].id.len > 2);
    try std.testing.expect(std.mem.startsWith(u8, step.calls[0].id, "tc"));
}

test "mintCallId: non-empty, tc-prefixed, and unique across calls" {
    const gpa = std.testing.allocator;
    const a = try mintCallId(gpa);
    defer gpa.free(a);
    const b = try mintCallId(gpa);
    defer gpa.free(b);
    try std.testing.expectEqual(@as(usize, 18), a.len); // "tc" + 16 hex chars
    try std.testing.expect(std.mem.startsWith(u8, a, "tc"));
    try std.testing.expect(!std.mem.eql(u8, a, b)); // two mints must never collide (random 64-bit body)
}

test "parseOllamaNative: done_reason=length with a PARSED call still reports truncated" {
    // the silent-amputation shape, observed live at the transport (gemma v2, num_predict=256, a 300-line
    // write ask): Ollama's constrained decoding closes the JSON when the budget dies, so the call parses
    // cleanly with cut-off content. `truncated` is the ONLY signal left — the engine's truncated-mutation
    // guard runs on it, so this flag surviving beside calls is load-bearing, not informational.
    const gpa = std.testing.allocator;
    const raw =
        \\{"model":"m","message":{"role":"assistant","content":"",
        \\"tool_calls":[{"function":{"name":"write_file","arguments":{"path":"big.txt","content":"line 001\nline 002"}}}]},
        \\"done_reason":"length","eval_count":256,"prompt_eval_count":900}
    ;
    var step = parseOllamaNative(gpa, "http://localhost:11434/v1", raw, .{});
    defer step.deinit(gpa);
    try std.testing.expect(step.ok);
    try std.testing.expect(step.truncated);
    try std.testing.expectEqual(@as(usize, 1), step.calls.len);
    try std.testing.expectEqualStrings("write_file", step.calls[0].name);
}

test "parseOllamaNative content-only (no tool call) returns text and no calls" {
    const gpa = std.testing.allocator;
    const raw =
        \\{"model":"gpt-oss:20b","message":{"role":"assistant","content":"the answer is 391"},
        \\"done_reason":"stop","eval_count":7,"prompt_eval_count":20}
    ;
    var step = parseOllamaNative(gpa, "http://localhost:11434/v1", raw, .{});
    defer step.deinit(gpa);
    try std.testing.expect(step.ok);
    try std.testing.expectEqual(@as(usize, 0), step.calls.len);
    try std.testing.expectEqualStrings("the answer is 391", step.content);
    try std.testing.expectEqualStrings("", step.reasoning);
    try std.testing.expect(!step.truncated); // done_reason "stop" = a complete emission
}

test "parseOllamaNative flags a length-cut reply as truncated (the committed-partial-file signal)" {
    const gpa = std.testing.allocator;
    const raw =
        \\{"model":"gpt-oss:20b","message":{"role":"assistant","content":"index.html\n```html\n<!DOCTYPE html>\n<style>.page { margin-"},
        \\"done_reason":"length","eval_count":8192,"prompt_eval_count":900}
    ;
    var step = parseOllamaNative(gpa, "http://localhost:11434/v1", raw, .{});
    defer step.deinit(gpa);
    try std.testing.expect(step.ok);
    try std.testing.expect(step.truncated);
}

test "parseOllamaVersion: an Ollama /api/version shape -> true, a hosted 404/error -> false" {
    try std.testing.expect(parseOllamaVersion("{\"version\":\"0.5.7\"}"));
    try std.testing.expect(!parseOllamaVersion("{\"error\":{\"message\":\"Unknown request URL: GET /api/version\",\"type\":\"invalid_request_error\"}}"));
    try std.testing.expect(!parseOllamaVersion("{\"version\":\"\"}"));
    try std.testing.expect(!parseOllamaVersion("<html><body>404 Not Found</body></html>"));
}

test "responseHasReasoning: an /api/chat msg with thinking -> true, content-only -> false" {
    try std.testing.expect(responseHasReasoning("{\"message\":{\"content\":\"ok\",\"thinking\":\"I should answer ok.\"}}"));
    try std.testing.expect(responseHasReasoning("{\"message\":{\"content\":\"ok\",\"reasoning\":\"some chain\"}}"));
    try std.testing.expect(responseHasReasoning("{\"reasoning_content\":\"x\",\"message\":{\"content\":\"ok\"}}"));
    try std.testing.expect(!responseHasReasoning("{\"message\":{\"content\":\"the answer is 391\"}}"));
    try std.testing.expect(!responseHasReasoning("{\"message\":{\"content\":\"ok\",\"thinking\":\"\"}}"));
    try std.testing.expect(!responseHasReasoning("not json"));
}

test "probe-first override: a probed cap wins over the port/name heuristics; unprobed falls back" {
    const saved = caps;
    defer caps = saved;

    caps = .{};
    try std.testing.expect(isOllama("http://localhost:11434/v1"));
    try std.testing.expect(!isOllama("http://localhost:1234/v1"));
    try std.testing.expect(isThinking("gpt-oss:20b"));
    try std.testing.expect(!isThinking("llama3.1:8b"));

    caps = .{ .probed = true, .ollama_native = true, .reasoning = false };
    try std.testing.expect(isOllama("http://localhost:9999/v1"));
    try std.testing.expect(!isThinking("gpt-oss:20b"));
    caps.reasoning = true;
    try std.testing.expect(isThinking("some-unlisted-model"));

    caps = .{ .probed = true, .ollama_native = false, .reasoning = false };
    try std.testing.expect(!isOllama("http://localhost:11434/v1"));
    try std.testing.expect(isThinking("o1-preview"));
    try std.testing.expect(!isThinking("gpt-4o"));

    // capabilities[] from /api/show outranks both the name heuristics and the reasoning probe
    caps = .{ .probed = true, .ollama_native = true, .caps_listed = true, .thinking = false, .reasoning = false };
    try std.testing.expect(!isThinking("gpt-oss:20b")); // the name says thinking; the capability record says no
    caps.thinking = true;
    try std.testing.expect(isThinking("llama3.1:8b")); // and vice versa
}

test "ollamaNativeBody pins num_ctx in the options (titan1 truncation fix)" {
    const gpa = std.testing.allocator;
    const with_tools = try ollamaNativeBody(gpa, "gpt-oss:20b", "{\"role\":\"user\"}", "{\"name\":\"write_file\"}", 24576, 32768, ",\"temperature\":0.70");
    defer gpa.free(with_tools);
    try std.testing.expect(std.mem.indexOf(u8, with_tools, "\"num_ctx\":32768") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_tools, "\"num_predict\":24576") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_tools, "\"tools\":") != null);

    const no_tools = try ollamaNativeBody(gpa, "gpt-oss:20b", "{\"role\":\"user\"}", "", 24576, 32768, "");
    defer gpa.free(no_tools);
    try std.testing.expect(std.mem.indexOf(u8, no_tools, "\"num_ctx\":32768") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_tools, "\"tools\":") == null);
    try std.testing.expectEqual(@as(u32, 32768), NATIVE_CTX);
}

test "nativeToolArgs: OpenAI arguments-as-STRING becomes native arguments-as-OBJECT" {
    const gpa = std.testing.allocator;

    // the exact shape that broke every local tool turn: Ollama answered "Value looks like object, but can't
    // find closing '}' symbol" in ~20ms with zero tokens evaluated, so the model never ran
    const one = try nativeToolArgs(gpa,
        \\{"role":"assistant","content":"","tool_calls":[{"id":"","type":"function","function":{"name":"web_search","arguments":"{\"query\":\"weather in Newmarket\"}"}}]}
    );
    defer gpa.free(one);
    try std.testing.expect(std.mem.indexOf(u8, one, "\"arguments\":{\"query\":\"weather in Newmarket\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, one, "\\\"query\\\"") == null); // no escaped remnant survives
    // everything around the rewrite is preserved byte-for-byte
    try std.testing.expect(std.mem.indexOf(u8, one, "\"name\":\"web_search\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, one, "\"id\":\"\"") != null);

    // TWO calls in one assistant turn: both rewritten, the separator intact
    const two = try nativeToolArgs(gpa,
        \\[{"function":{"name":"a","arguments":"{\"p\":1}"}},{"function":{"name":"b","arguments":"{\"q\":[2,3]}"}}]
    );
    defer gpa.free(two);
    try std.testing.expect(std.mem.indexOf(u8, two, "\"arguments\":{\"p\":1}") != null);
    try std.testing.expect(std.mem.indexOf(u8, two, "\"arguments\":{\"q\":[2,3]}") != null);

    // a QUOTE and BRACES inside an argument value decode correctly (the string is not brace-counted)
    const quoted = try nativeToolArgs(gpa,
        \\{"function":{"name":"run","arguments":"{\"cmd\":\"echo \\\"hi {x}\\\"\"}"}}
    );
    defer gpa.free(quoted);
    try std.testing.expect(std.mem.indexOf(u8, quoted, "\"arguments\":{\"cmd\":\"echo \\\"hi {x}\\\"\"}") != null);

    // nothing to do: no tool call in the buffer ⇒ an exact copy
    const plain = try nativeToolArgs(gpa, "{\"role\":\"user\",\"content\":\"hi\"}");
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("{\"role\":\"user\",\"content\":\"hi\"}", plain);

    // a user message QUOTING the wire format must not be rewritten — inside a JSON string the quotes are
    // escaped, so the key needle cannot match it
    const quoting = try nativeToolArgs(gpa, "{\"role\":\"user\",\"content\":\"why is \\\"arguments\\\":\\\"{}\\\" wrong?\"}");
    defer gpa.free(quoting);
    try std.testing.expectEqualStrings("{\"role\":\"user\",\"content\":\"why is \\\"arguments\\\":\\\"{}\\\" wrong?\"}", quoting);
}

test "nativeToolArgs: unusable arguments degrade to {} instead of sinking the request" {
    const gpa = std.testing.allocator;

    // a weak model's call cut off mid-JSON — Ollama rejects this shape too ("invalid tool call arguments")
    const cut = try nativeToolArgs(gpa,
        \\{"function":{"name":"read_file","arguments":"{\"path\": \"src/main.zi"}}
    );
    defer gpa.free(cut);
    try std.testing.expect(std.mem.indexOf(u8, cut, "\"arguments\":{}") != null);

    for ([_][]const u8{
        \\{"function":{"arguments":""}}
        ,
        \\{"function":{"arguments":"path=src"}}
        ,
        \\{"function":{"arguments":"[1,2]"}}
        ,
        \\{"function":{"arguments":"{\"a\":1} trailing junk"}}
    }) |src| {
        const got = try nativeToolArgs(gpa, src);
        defer gpa.free(got);
        try std.testing.expect(std.mem.indexOf(u8, got, "\"arguments\":{}") != null);
    }

    // an empty object is already valid and passes through unchanged
    const empty_obj = try nativeToolArgs(gpa,
        \\{"function":{"arguments":"{}"}}
    );
    defer gpa.free(empty_obj);
    try std.testing.expectEqualStrings("{\"function\":{\"arguments\":{}}}", empty_obj);
}

test "jsonStrEnd: escapes do not terminate the string" {
    try std.testing.expectEqual(@as(?usize, 2), jsonStrEnd("\"a\"", 0));
    try std.testing.expectEqual(@as(?usize, 5), jsonStrEnd("\"a\\\"b\"x", 0)); // "a\"b" — the escaped quote is skipped
    try std.testing.expectEqual(@as(?usize, null), jsonStrEnd("\"unterminated", 0));
    try std.testing.expectEqual(@as(?usize, null), jsonStrEnd("\"ends with an escape\\", 0));
}

test "effectiveCtx: the probed model maximum bounds num_ctx; unprobed keeps the engine budget" {
    const saved = caps;
    defer caps = saved;

    caps = .{};
    try std.testing.expectEqual(NATIVE_CTX, effectiveCtx());
    caps.ctx_tokens = 8192; // a genuinely small model must not be asked for a 32k window
    try std.testing.expectEqual(@as(u32, 8192), effectiveCtx());
    caps.ctx_tokens = 131072; // a huge model still gets only the engine budget
    try std.testing.expectEqual(NATIVE_CTX, effectiveCtx());
}

test "parseShowCaps: capabilities[] + context_length parsed; rope original_context_length ignored" {
    const saved = caps;
    defer caps = saved;

    caps = .{};
    parseShowCaps("{\"capabilities\":[\"completion\",\"tools\"],\"model_info\":{\"llama.context_length\":131072,\"llama.embedding_length\":4096}}");
    try std.testing.expect(caps.caps_listed);
    try std.testing.expect(caps.tools);
    try std.testing.expect(!caps.thinking);
    try std.testing.expectEqual(@as(u32, 131072), caps.ctx_tokens);

    caps = .{};
    parseShowCaps("{\"capabilities\":[\"completion\",\"tools\",\"thinking\"],\"model_info\":{\"gptoss.context_length\":131072,\"gptoss.rope.scaling.original_context_length\":4096}}");
    try std.testing.expect(caps.thinking);
    try std.testing.expectEqual(@as(u32, 131072), caps.ctx_tokens); // NOT the 4096 pre-rope-scaling window

    caps = .{};
    parseShowCaps("{\"capabilities\":[\"completion\",\"tools\"],\"model_info\":{\"llama.context_length\":131072,\"general.parameter_count\":8030261312}}");
    try std.testing.expectEqual(@as(u64, 8030261312), caps.param_count);

    caps = .{};
    parseShowCaps("<html>404</html>"); // a hosted endpoint answering garbage must change nothing
    try std.testing.expect(!caps.caps_listed);
    try std.testing.expectEqual(@as(u32, 0), caps.ctx_tokens);
}

test "largeToolCallVerdict: a structured call trusts; a text-emitted call or a tool-parse error fences" {
    // the backend parsed the large call into tool_calls — the transport is trustworthy
    try std.testing.expect(largeToolCallVerdict("{\"message\":{\"content\":\"\",\"tool_calls\":[{\"function\":{\"name\":\"write_file\",\"arguments\":{\"path\":\"probe.txt\",\"content\":\"line 001 ...\"}}}]}}"));
    // the observed llama3.1:8b wall: Ollama's template errors on the large call
    try std.testing.expect(!largeToolCallVerdict("{\"error\":\"Value looks like object, but can't find closing '}' symbol\"}"));
    // the other wall shape: the call comes back as raw TEXT in content
    try std.testing.expect(!largeToolCallVerdict("{\"message\":{\"content\":\"{\\\"name\\\": \\\"write_file\\\", \\\"parameters\\\": {\\\"path\\\": \\\"probe.txt\\\", \\\"content\\\": \\\"line 001\\\"}}\"}}"));
    // the gemma-4-12B-coder wall shape: a fenced PYTHON FUNCTION instead of a call — no '{' anywhere, which
    // the brace-only check trusted, so the fence probe handed that model large writes it provably drops
    try std.testing.expect(!largeToolCallVerdict("{\"message\":{\"content\":\"```python\\ndef write_file(path, content):\\n    pass\\n```\"}}"));
    // inconclusive shapes stay trusted — the runtime adaptive flip is the safety net
    try std.testing.expect(largeToolCallVerdict("{\"message\":{\"content\":\"I wrote the file for you.\"}}"));
    try std.testing.expect(largeToolCallVerdict("{\"error\":\"model is out of memory\"}"));
    try std.testing.expect(largeToolCallVerdict("not json at all"));
}

test "fenceWrites: probed non-thinking model with a broken large-tool-call transport gets fenced from round 1" {
    const saved = caps;
    defer caps = saved;

    caps = .{ .probed = true, .ollama_native = true, .caps_listed = true, .tools = true, .thinking = false, .tools_ok_large = false };
    try std.testing.expect(fenceWrites("http://localhost:9999/v1", "llama3.1:8b"));
    caps.tools_ok_large = true;
    try std.testing.expect(!fenceWrites("http://localhost:9999/v1", "llama3.1:8b"));
    caps.thinking = true; // a thinking model is fenced regardless of the transport probe
    try std.testing.expect(fenceWrites("http://localhost:9999/v1", "whatever-model"));
}

test "hostedToolCallVerdict: structured call trusts; text-emitted markup fences; unrelated error trusts" {
    // the hosted backend returned a real structured tool_calls entry — the native channel works
    try std.testing.expect(hostedToolCallVerdict("{\"choices\":[{\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"1\",\"function\":{\"name\":\"write_file\",\"arguments\":\"{\\\"path\\\":\\\"probe.txt\\\"}\"}}]}}]}"));
    // the observed DeepSeek failure signature: the call emitted as DSML text markup in content
    try std.testing.expect(!hostedToolCallVerdict("{\"choices\":[{\"message\":{\"content\":\"\xef\xbd\x9cDSML\xef\xbd\x9ctool_calls><invoke name=\\\"write_file\\\"><parameter name=\\\"path\\\">probe.txt</parameter></invoke>\"}}]}"));
    // ...and the plain-JSON-in-prose shape
    try std.testing.expect(!hostedToolCallVerdict("{\"choices\":[{\"message\":{\"content\":\"{\\\"name\\\": \\\"write_file\\\", \\\"arguments\\\": {\\\"path\\\": \\\"probe.txt\\\"}}\"}}]}"));
    // inconclusive shapes stay trusted — an uncooperative model or a billing error is not transport evidence
    try std.testing.expect(hostedToolCallVerdict("{\"choices\":[{\"message\":{\"content\":\"I cannot write files.\"}}]}"));
    try std.testing.expect(hostedToolCallVerdict("{\"error\":{\"message\":\"insufficient balance\"}}"));
    try std.testing.expect(!hostedToolCallVerdict("{\"error\":{\"message\":\"tool call arguments failed to parse\"}}"));
    // the fenced-code shape: prose-with-``` mentioning write_file and no structured call is a fence failure
    try std.testing.expect(!hostedToolCallVerdict("{\"choices\":[{\"message\":{\"content\":\"```python\\ndef write_file(path, content):\\n    pass\\n```\"}}]}"));
    try std.testing.expect(hostedToolCallVerdict("not json at all"));
}

test "fenceWrites: hosted backend fences only on measured text-emission evidence" {
    const saved = caps;
    defer caps = saved;

    caps = .{}; // unprobed hosted backend → trust the native channel (today's behavior)
    try std.testing.expect(!fenceWrites("https://api.example.com/v1", "some-hosted-model"));
    caps = .{ .probed = true, .ollama_native = false, .tools_native_ok = false };
    try std.testing.expect(fenceWrites("https://api.example.com/v1", "some-hosted-model"));
    caps = .{ .probed = true, .ollama_native = false, .tools_native_ok = true };
    try std.testing.expect(!fenceWrites("https://api.example.com/v1", "some-hosted-model"));
}

// ---- streaming parser (pure over byte chunks — no network) ----

const StreamCapture = struct {
    content: std.ArrayListUnmanaged(u8) = .empty,
    reasoning: std.ArrayListUnmanaged(u8) = .empty,
    fn deinit(self: *StreamCapture, gpa: std.mem.Allocator) void {
        self.content.deinit(gpa);
        self.reasoning.deinit(gpa);
    }
    fn onDelta(cx: *anyopaque, kind: DeltaKind, text: []const u8) void {
        const self: *StreamCapture = @ptrCast(@alignCast(cx));
        const dst = switch (kind) {
            .content => &self.content,
            .reasoning => &self.reasoning,
            .tool_progress => return, // status-only signal; never part of the reply text
        };
        dst.appendSlice(std.testing.allocator, text) catch {};
    }
};

test "completeStream SSE parser: reasoning + content deltas fire on_delta, accumulate, and [DONE] completes" {
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    var st = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer st.deinit(gpa);
    // reasoning first (thinking model), then the answer split mid-line across two feeds, then usage + [DONE]
    feedStream(&st, gpa, "data: {\"choices\":[{\"delta\":{\"reasoning\":\"think \"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"cont");
    try std.testing.expectEqualStrings("Hel", st.content.items);
    feedStream(&st, gpa, "ent\":\"lo\"}}]}\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":2}}\n\ndata: [DONE]\n");
    try std.testing.expect(st.done and !st.failed);
    try std.testing.expect(!st.saw_tool_calls);
    try std.testing.expectEqualStrings("Hello", st.content.items);
    try std.testing.expectEqualStrings("Hello", cap.content.items);
    try std.testing.expectEqualStrings("think ", st.reasoning.items);
    try std.testing.expectEqualStrings("think ", cap.reasoning.items);
    try std.testing.expect(st.metered and st.p_in == 11 and st.p_out == 2);
    try std.testing.expect(!st.finish_seen); // this stream named no finish_reason; its [DONE] is what ended it
}

test "completeStream SSE parser: a reasoning delta sent under both reasoning and reasoning_content is taken once" {
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    var st = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer st.deinit(gpa);
    feedStream(&st, gpa, "data: {\"choices\":[{\"delta\":{\"reasoning\":\"Search\",\"reasoning_content\":\"Search\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning\":\" is noisy.\",\"reasoning_content\":\" is noisy.\"}}]}\n\n" ++
        // either name alone still counts
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\" Let me\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning\":\" try.\"}}]}\n\ndata: [DONE]\n");
    try std.testing.expect(st.done and !st.failed);
    try std.testing.expectEqualStrings("Search is noisy. Let me try.", st.reasoning.items);
    try std.testing.expectEqualStrings("Search is noisy. Let me try.", cap.reasoning.items);
}

test "completeStream SSE parser: per-chunk usage meters a cut stream for what it read and wrote, and a finished one's restated total once" {
    // Workers AI's dialect, measured on a cut sink: usage rides EVERY chunk - the first carries the prompt with
    // completion 0, each later one prompt 0 and its own completion delta - and a cut stream has no terminal chunk.
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    const first = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"weighing \"}}],\"usage\":{\"prompt_tokens\":25220,\"completion_tokens\":0}}\n\n";
    const deltas = [_]u64{ 1, 1, 3, 7, 2 };
    var cut = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer cut.deinit(gpa);
    feedStream(&cut, gpa, first);
    var sum: u64 = 0;
    for (deltas) |d| {
        var lb: [160]u8 = undefined;
        feedStream(&cut, gpa, try std.fmt.bufPrint(&lb, "data: {{\"choices\":[{{\"delta\":{{\"reasoning_content\":\"x\"}}}}],\"usage\":{{\"prompt_tokens\":0,\"completion_tokens\":{d}}}}}\n\n", .{d}));
        sum += d;
    }
    // the prompt that was read and every token that was written - not the last chunk's (0, 2)
    try std.testing.expect(cut.metered);
    try std.testing.expectEqual(@as(u64, 25220), cut.p_in);
    try std.testing.expectEqual(sum, cut.p_out);
    // ...and nothing said it ended: no finish_reason, no [DONE]
    try std.testing.expect(!cut.finish_seen and !cut.done);

    // The same stream finished: a zero finish chunk, the finish chunk restating the totals, [DONE]. The restated
    // total and the deltas' sum are two readings of one count, so they agree and are counted once, not added.
    var whole = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer whole.deinit(gpa);
    feedStream(&whole, gpa, first);
    for (deltas) |d| {
        var lb: [160]u8 = undefined;
        feedStream(&whole, gpa, try std.fmt.bufPrint(&lb, "data: {{\"choices\":[{{\"delta\":{{\"reasoning_content\":\"x\"}}}}],\"usage\":{{\"prompt_tokens\":0,\"completion_tokens\":{d}}}}}\n\n", .{d}));
    }
    var tb: [320]u8 = undefined;
    feedStream(&whole, gpa, try std.fmt.bufPrint(&tb, "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"length\"}}],\"usage\":{{\"prompt_tokens\":0,\"completion_tokens\":0}}}}\n\n" ++
        "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"length\"}}],\"usage\":{{\"prompt_tokens\":25220,\"completion_tokens\":{d}}}}}\n\ndata: [DONE]\n\n", .{sum}));
    try std.testing.expectEqual(@as(u64, 25220), whole.p_in);
    try std.testing.expectEqual(sum, whole.out_total);
    try std.testing.expectEqual(whole.out_deltas, whole.out_total);
    try std.testing.expectEqual(sum, whole.p_out);
    try std.testing.expect(whole.finish_seen and whole.done and whole.truncated);

    // A provider that restates a GROWING total on every chunk (prompt included) keeps its latest, never a sum.
    var running = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer running.deinit(gpa);
    feedStream(&running, gpa, "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":1}}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"b\"}}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":2}}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"c\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":3}}\n\ndata: [DONE]\n\n");
    try std.testing.expectEqual(@as(u64, 40), running.p_in);
    try std.testing.expectEqual(@as(u64, 3), running.p_out);
    try std.testing.expect(running.finish_seen and !running.truncated);
}

test "completeStream SSE parser: an error chunk fails the stream; finish_reason tool_calls flags fallback" {
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    var e = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer e.deinit(gpa);
    feedStream(&e, gpa, "data: {\"error\":{\"message\":\"invalid api key\"}}\n");
    try std.testing.expect(e.failed and e.done);

    var t = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer t.deinit(gpa);
    feedStream(&t, gpa, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"read_file\"}}]},\"finish_reason\":\"tool_calls\"}]}\n");
    try std.testing.expect(t.saw_tool_calls);
}

test "completeStream parser: a content_filter finish reads as declined, an ordinary one does not" {
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    // the chunk Anthropic's chat-completions endpoint ended conv c6b018d92's refused calls with
    var a = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer a.deinit(gpa);
    feedStream(&a, gpa, "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"content_filter\"}],\"usage\":{\"completion_tokens\":0,\"prompt_tokens\":67768}}\n");
    try std.testing.expect(a.refused and a.finish_seen and !a.truncated and a.p_in == 67768);
    // an ordinary end is not a decline
    var b = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer b.deinit(gpa);
    feedStream(&b, gpa, "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}\n");
    try std.testing.expect(!b.refused and b.finish_seen);
}

test "a declined call comes back refused and is sent ONCE: no blocking re-send, nothing it streamed kept" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Hooks = struct {
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    const root = "zig-llm-declined-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};
    const m = "test/declined";
    const msgs = "{\"role\":\"user\",\"content\":\"diff the patch\"}";

    // STREAMED: it starts answering, then the provider withdraws it (a mid-stream decline). The blocking reply is what
    // the old fallback would have been given; it must never be asked for.
    {
        const routes = [_]fakehttp.Route{.{ .method = "POST", .path = "/chat/completions", .reply = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n" ++
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"content_filter\"}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":2}}\n\ndata: [DONE]\n\n"), .has = &.{"\"stream\":true"} }};
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"},\"finish_reason\":\"stop\"}]}"));
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        var ctx: u8 = 0;
        var s = completeStream(gpa, io, root, "chat", base, "key-a", m, msgs, "", 64, -1, &ctx, Hooks.onDelta, null);
        defer s.deinit(gpa);
        srv.stop();
        try std.testing.expect(s.ok and s.refused);
        try std.testing.expectEqual(@as(usize, 0), s.content.len + s.reasoning.len + s.calls.len);
        try std.testing.expectEqual(@as(usize, 1), srv.countCalls("POST", "/chat/completions"));
    }
    // BLOCKING: content_filter with words beside it, and a refusal with nothing else, are both declines; a reply that
    // answered is not, whatever its refusal field holds.
    const Case = struct { reply: []const u8, refused: bool, content: []const u8 };
    const cases = [_]Case{
        .{ .reply = "{\"choices\":[{\"message\":{\"content\":\"half an answer\"},\"finish_reason\":\"content_filter\"}]}", .refused = true, .content = "" },
        .{ .reply = "{\"choices\":[{\"message\":{\"content\":null,\"refusal\":\"I can't help with that.\"},\"finish_reason\":\"stop\"}]}", .refused = true, .content = "" },
        .{ .reply = "{\"choices\":[{\"message\":{\"content\":\"the answer\",\"refusal\":\"\"},\"finish_reason\":\"stop\"}]}", .refused = false, .content = "the answer" },
    };
    inline for (cases) |cs| {
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &[_]fakehttp.Route{}, fakehttp.wire(cs.reply));
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        var s = complete(gpa, io, root, "chat", base, "key-a", m, msgs, "", 64, -1);
        defer s.deinit(gpa);
        srv.stop();
        try std.testing.expect(s.ok);
        try std.testing.expectEqual(cs.refused, s.refused);
        try std.testing.expectEqualStrings(cs.content, s.content);
        try std.testing.expectEqual(@as(usize, 1), srv.countCalls("POST", "/chat/completions"));
    }
}

test "completeStream native parser: streams thinking + content, reconstructs a tool call, meters on done" {
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    var st = StreamState{ .native = true, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer st.deinit(gpa);
    feedStream(&st, gpa, "{\"message\":{\"role\":\"assistant\",\"thinking\":\"plan \",\"content\":\"\"},\"done\":false}\n");
    feedStream(&st, gpa, "{\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"function\":{\"name\":\"read_file\",\"arguments\":{\"path\":\"a.txt\"}}}]},\"done\":false}\n");
    feedStream(&st, gpa, "{\"message\":{\"content\":\"\"},\"done\":true,\"eval_count\":5,\"prompt_eval_count\":9}\n");
    try std.testing.expect(st.done and !st.failed and st.saw_tool_calls);
    try std.testing.expectEqualStrings("plan ", st.reasoning.items);
    try std.testing.expect(st.metered and st.p_out == 5 and st.p_in == 9);

    const calls = parseNativeToolCalls(gpa, st.tool_line.items);
    defer freeCalls(gpa, calls);
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("read_file", calls[0].name);
    try std.testing.expect(std.mem.indexOf(u8, calls[0].args, "a.txt") != null);
}

test "completeStream native parser: content-only reply accumulates and done:true completes" {
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    var st = StreamState{ .native = true, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer st.deinit(gpa);
    feedStream(&st, gpa, "{\"message\":{\"role\":\"assistant\",\"content\":\"Hi \"},\"done\":false}\n{\"message\":{\"content\":\"there\"},\"done\":true,\"eval_count\":3,\"prompt_eval_count\":7}\n");
    try std.testing.expect(st.done and !st.failed and !st.saw_tool_calls);
    try std.testing.expectEqualStrings("Hi there", st.content.items);
    try std.testing.expectEqualStrings("Hi there", cap.content.items);
}

test "completeStream SSE parser: hosted tool_calls assemble from streamed fragments (no complete() re-run)" {
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    var st = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer st.deinit(gpa);
    // call 0 (web_search): id+name+empty args, then arguments in TWO fragments ({\"q\": | \"x\"}); one SSE line is
    // split mid-way across two feeds to exercise the partial-line carry. call 1 (read_file): whole. Then finish+DONE.
    feedStream(&st, gpa, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_a\",\"function\":{\"name\":\"web_search\",\"arguments\":\"\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"q\\\":\"}}]}}]}\n\ndata: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"argum");
    try std.testing.expect(st.saw_tool_calls);
    feedStream(&st, gpa, "ents\":\"\\\"x\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_b\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n");
    try std.testing.expect(st.done and !st.failed and st.saw_tool_calls);

    const calls = reconstructSseToolCalls(gpa, &st);
    defer freeCalls(gpa, calls);
    try std.testing.expectEqual(@as(usize, 2), calls.len);
    try std.testing.expectEqualStrings("web_search", calls[0].name);
    try std.testing.expectEqualStrings("call_a", calls[0].id);
    try std.testing.expectEqualStrings("{\"q\":\"x\"}", calls[0].args); // two arg fragments concatenated verbatim
    try std.testing.expectEqualStrings("read_file", calls[1].name);
    try std.testing.expectEqualStrings("call_b", calls[1].id);
    try std.testing.expect(std.mem.indexOf(u8, calls[1].args, "a.txt") != null);
}

test "reasoning degeneration: repeats condense behind one marker, resume live on loop exit" {
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    var st = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer st.deinit(gpa);
    const L = "Let me search for the most recent stats - I need numbers.\n";
    // one original + 3 repeats forward live; the next 20 swallow behind the marker; then the loop breaks
    var i: usize = 0;
    while (i < 24) : (i += 1) st.fire(gpa, .reasoning, L);
    st.fire(gpa, .reasoning, "Found it - the CIFFC page has the numbers.\n");
    const seen = cap.reasoning.items;
    // the loop line appears exactly 4x (original + RSN_REPEAT_SHOW), not 24x
    var count: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, seen, from, "Let me search")) |at| {
        count += 1;
        from = at + 1;
    }
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expect(std.mem.indexOf(u8, seen, "(reasoning repeating - condensed...)") != null);
    try std.testing.expect(std.mem.indexOf(u8, seen, "Found it - the CIFFC page has the numbers.") != null); // resumed
    try std.testing.expect(!st.runaway); // 24 repeats is a recoverable loop, not a runaway
    // st.reasoning (the assembled ECHO channel) carries the stream VERBATIM — thinking-mode endpoints
    // validate the passback unmodified, so the display filter must never contaminate it.
    try std.testing.expect(st.reasoning.items.len >= 24 * L.len);
    try std.testing.expect(std.mem.indexOf(u8, st.reasoning.items, "(reasoning repeating - condensed...)") == null);
}

test "reasoning degeneration: fragment-split lines still detected; runaway trips the breaker" {
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    var st = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer st.deinit(gpa);
    // deltas arrive as token-sized fragments — the line assembler must still see whole-line repeats
    var i: usize = 0;
    while (i < RSN_REPEAT_ABORT + 8) : (i += 1) {
        st.fire(gpa, .reasoning, "same ");
        st.fire(gpa, .reasoning, "thought");
        st.fire(gpa, .reasoning, "\n");
    }
    try std.testing.expect(st.runaway); // past the repeat threshold → the generation should be aborted
    var count: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, cap.reasoning.items, from, "same thought")) |at| {
        count += 1;
        from = at + 1;
    }
    try std.testing.expectEqual(@as(usize, 4), count); // display stayed condensed the whole way
}

test "tool-compose progress: .tool_progress fires past the byte threshold and names the path" {
    const gpa = std.testing.allocator;
    const Cap = struct {
        lines: std.ArrayListUnmanaged(u8) = .empty,
        fn onDelta(cx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            if (kind != .tool_progress) return;
            const self: *@This() = @ptrCast(@alignCast(cx));
            self.lines.appendSlice(std.testing.allocator, text) catch {};
            self.lines.append(std.testing.allocator, '\n') catch {};
        }
    };
    var cap: Cap = .{};
    defer cap.lines.deinit(gpa);
    var st = StreamState{ .native = false, .ctx = &cap, .on_delta = Cap.onDelta };
    defer st.deinit(gpa);
    // head fragment carries the path; then pump > TP_NOTIFY_BYTES of content fragments → at least one progress line.
    st.accumToolCall(gpa, 0, "c0", "write_file", "{\"path\":\"index.html\",\"content\":\"");
    var i: usize = 0;
    while (i < (TP_NOTIFY_BYTES / 64) + 2) : (i += 1) st.accumToolCall(gpa, 0, null, null, "x" ** 64);
    try std.testing.expect(cap.lines.items.len > 0); // fired
    try std.testing.expect(std.mem.indexOf(u8, cap.lines.items, "writing index.html") != null);
    try std.testing.expect(std.mem.indexOf(u8, cap.lines.items, "KB") != null);
}

test "argsPathHead: extracts the path from a partial args head, null when absent" {
    try std.testing.expectEqualStrings("index.html", argsPathHead("{\"path\":\"index.html\",\"content\":\"<!doct").?);
    try std.testing.expectEqualStrings("journal/a.md", argsPathHead("{ \"path\": \"journal/a.md\"").?);
    try std.testing.expect(argsPathHead("{\"query\":\"no path here\"}") == null);
    try std.testing.expect(argsPathHead("{\"path\":\"") == null); // value not started
}

test "reconstructSseToolCalls: a fragment with no name is dropped; empty args become {}" {
    const gpa = std.testing.allocator;
    var cap: StreamCapture = .{};
    defer cap.deinit(gpa);
    var st = StreamState{ .native = false, .ctx = &cap, .on_delta = StreamCapture.onDelta };
    defer st.deinit(gpa);
    // index 0 has a name but never any args; index 1 has args but NEVER a name (unusable → dropped).
    feedStream(&st, gpa, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c0\",\"function\":{\"name\":\"run_tests\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"{}\"}}]}}]}\n\ndata: [DONE]\n");
    const calls = reconstructSseToolCalls(gpa, &st);
    defer freeCalls(gpa, calls);
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("run_tests", calls[0].name);
    try std.testing.expectEqualStrings("{}", calls[0].args); // no args fragments → defaulted
}

// ---- per-role attribution ---------------------------------------------------------------------------------

test "meterRole splits one turn across the trio instead of billing it all to one model" {
    resetAttribution();
    defer resetAttribution();
    // the shape of a real turn: chat on the coding model, reflect on the thinking model, loop on the prompting one
    meterRole("chat", "kimi-k3", "https://api.moonshot.ai/v1", 30738, 900, 14600, 12000);
    meterRole("reflect", "deepseek-v4-flash", "https://api.deepseek.com/v1", 5687, 210, 0, 1500);
    meterRole("loop", "openrouter/free", "https://openrouter.ai/api/v1", 17647, 400, 0, 1800);
    meterRole("loop", "openrouter/free", "https://openrouter.ai/api/v1", 9000, 240, 0, 1300); // same bucket

    const b = roleCosts();
    try std.testing.expectEqual(@as(usize, 3), b.len);
    try std.testing.expectEqualStrings("chat", b[0].label());
    try std.testing.expectEqualStrings("kimi-k3", b[0].model());
    try std.testing.expectEqual(@as(u64, 14600), b[0].cached);
    try std.testing.expectEqualStrings("deepseek-v4-flash", b[1].model());
    try std.testing.expectEqual(@as(u64, 5687), b[1].in);
    // the repeated (role, model) folded rather than opening a fourth bucket
    try std.testing.expectEqual(@as(u64, 2), b[2].calls);
    try std.testing.expectEqual(@as(u64, 26647), b[2].in);
    try std.testing.expectEqual(@as(u64, 3100), b[2].ms);
}

test "the same model under two roles stays two buckets (that IS the per-role question)" {
    resetAttribution();
    defer resetAttribution();
    meterRole("chat", "m", "b", 100, 10, 0, 5);
    meterRole("compact", "m", "b", 400, 20, 0, 9);
    const b = roleCosts();
    try std.testing.expectEqual(@as(usize, 2), b.len);
    try std.testing.expectEqual(@as(u64, 100), b[0].in);
    try std.testing.expectEqual(@as(u64, 400), b[1].in);
}

test "resetAttribution clears buckets and flight log so a recycled thread starts clean" {
    resetAttribution();
    meterRole("chat", "m", "b", 1, 1, 0, 1);
    logCall(1000, "chat", "m", "b", 1, 1, 0, 1);
    try std.testing.expect(roleCosts().len == 1 and callLog().len > 0);
    resetAttribution();
    try std.testing.expectEqual(@as(usize, 0), roleCosts().len);
    try std.testing.expectEqual(@as(usize, 0), callLog().len);
    try std.testing.expectEqual(@as(u32, 0), callLogDropped());
}

test "a flight line names the MODEL, not just the role — the whole point of the line" {
    resetAttribution();
    defer resetAttribution();
    logCall(1784165341, "reflect", "deepseek-v4-flash", "https://api.deepseek.com/v1", 1500, 5687, 0, 210);
    try std.testing.expectEqualStrings(
        "{\"ts\":1784165341,\"role\":\"reflect\",\"model\":\"deepseek-v4-flash\",\"base\":\"https://api.deepseek.com/v1\"," ++
            "\"ms\":1500,\"in\":5687,\"cached\":0,\"out\":210}\n",
        callLog(),
    );
}

test "ident neutralizes anything that would tear the JSON line" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("openrouter/free", ident(&buf, "openrouter/free")); // '/' is JSON-safe
    try std.testing.expectEqualStrings("a_b_c", ident(&buf, "a\"b\\c")); // a fat-fingered BYOK model string
    try std.testing.expectEqualStrings("x_y", ident(&buf, "x\ny"));
    var small: [3]u8 = undefined;
    try std.testing.expectEqualStrings("abc", ident(&small, "abcdef")); // truncates, never overruns
}

test "an overlong turn drops flight LINES, never tokens" {
    resetAttribution();
    defer resetAttribution();
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        meterRole("chat", "m", "b", 10, 1, 0, 1);
        logCall(1000, "chat", "m", "b", 1, 10, 0, 1);
    }
    try std.testing.expect(callLogDropped() > 0); // the 8KB buffer filled
    try std.testing.expectEqual(@as(u64, 500), roleCosts()[0].calls); // …and the cost table did not care
    try std.testing.expectEqual(@as(u64, 5000), roleCosts()[0].in);
}

// ---------------------------------------------------------------------------
// H11: the in-repo stand-in. Until now "keyless runs only exercise the inline provider=mock moment"
// and live routing needed an external endpoint, so it went untested. The canned loopback server that
// config/local_models.zig already had is now shared (worker/fakehttp.zig), and chat() reaches it
// through the REAL path: loopback plain-http skips the curl child, so httpc.request dials the fake
// in-process and completeBody parses a genuine provider-shaped response.
// ---------------------------------------------------------------------------

test "chat() against a canned gateway: the real request path, and the assistant text that comes back" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-fake-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    var srv: fakehttp.Server = undefined;
    srv.start(io, fakehttp.wire(
        \\{"choices":[{"message":{"content":"the fake answered"}}],"usage":{"prompt_tokens":11,"completion_tokens":7}}
    )) catch return error.SkipZigTest; // no free loopback port in the scan range
    defer srv.stop();

    var ub: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});

    const r = chat(gpa, io, root, "h11", base, "", "fake-model", "you are a test", "say something", 64);
    defer gpa.free(r.content);

    try std.testing.expect(r.ok);
    try std.testing.expectEqualStrings("the fake answered", r.content);
    // ...and it genuinely DIALED. Without this, a code path that short-circuited before the request
    // (a cache, an early return, a mock branch) would still satisfy every assertion above.
    try std.testing.expectEqual(@as(u32, 1), srv.conns.load(.monotonic));
}

test "chat() sends what it claims to: the path, the model, and both message roles" {
    // The reply-side test above proves we PARSE a response. This proves the REQUEST -- until the fake
    // captured it, everything about what we send (which model, which URL, whether the system prompt
    // is actually attached) was verified by reading the source and hoping. A provider only ever sees
    // this side, so it is the half that decides whether a call works at all.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-req-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    var srv: fakehttp.Server = undefined;

    srv.start(io, fakehttp.wire(
        \\{"choices":[{"message":{"content":"ok"}}]}
    )) catch return error.SkipZigTest;

    var ub: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});
    const r = chat(gpa, io, root, "h11req", base, "", "some-model-v2", "SYSTEM-SIDE", "USER-SIDE", 32);
    gpa.free(r.content);

    srv.stop(); // joins the serve thread -- request() is only safe once it has
    const req = srv.request();

    // The OpenAI path, not Ollama's native one: completeBody goes through post(), which always
    // appends /chat/completions. Getting this wrong is a 404 against a real provider.
    try std.testing.expect(std.mem.startsWith(u8, req, "POST /v1/chat/completions "));
    // The model the caller asked for reaches the wire -- not a default, not the trio's fallback.
    try std.testing.expect(std.mem.indexOf(u8, req, "some-model-v2") != null);
    // BOTH roles are attached, in order. A system prompt silently dropped here degrades every
    // answer the model gives without failing anything anywhere.
    const sys = std.mem.indexOf(u8, req, "SYSTEM-SIDE") orelse return error.TestUnexpectedResult;
    const usr = std.mem.indexOf(u8, req, "USER-SIDE") orelse return error.TestUnexpectedResult;
    try std.testing.expect(sys < usr);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"role\":\"system\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"role\":\"user\"") != null);
}

test "a starved reply is retried with room to reason when its pace leaves the raised call room, and left to its learned floor when not" {
    // completeBodyH's starved-reasoning heal against a stand-in that starves EVERY request: reasoning, no content,
    // cut at the budget. Requests are COUNTED, never timed: the stand-in answers at once, and a slow starve is the
    // pace it took pinned through test_heal_call_ms, the paces of the measured calls the heal is weighed against.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    defer quirk_tbl = saved_tbl;
    quirk_tbl = @splat(.{});
    const saved_ms = test_heal_call_ms;
    defer test_heal_call_ms = saved_ms;

    const root = "zig-llm-starved-heal-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const starved = fakehttp.wire(
        \\{"choices":[{"message":{"content":"","reasoning_content":"still weighing the options"},"finish_reason":"length"}],"usage":{"prompt_tokens":9,"completion_tokens":1}}
    );

    const Case = struct { model: []const u8, budget: u32, pace_ms: ?u64, posts: usize };
    const cases = [_]Case{
        // the shape the heal was built for (768 -> 8192), answered at once: far inside its deadline, so it heals
        .{ .model = "test/starved-fast", .budget = 768, .pace_ms = null, .posts = 2 },
        // the engine's compaction budget starved at 48 tok/s behind a 24 s first-byte stall: the raised call still
        // has room for twice that, so it heals (room for the whole 8x raise would have refused it)
        .{ .model = "test/starved-compact", .budget = 3072, .pace_ms = 24_000 + 64_000, .posts = 2 },
        // the 2026-10-12 rescue: 8192 tokens starved in 162 s leave its raised call room for half as much again, so
        // one request and no doomed second one
        .{ .model = "test/starved-slow", .budget = 8192, .pace_ms = 162_077, .posts = 1 },
    };
    for (cases) |c| {
        test_heal_call_ms = c.pace_ms;
        var srv: fakehttp.Server = undefined;
        try srv.start(io, starved);
        var ub: [64]u8 = undefined;
        // plain 127.0.0.1: the in-process loopback path, no curl child; local, so no offline probe either
        const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});
        var bb: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(&bb, "{{\"model\":\"{s}\",\"messages\":[],\"max_tokens\":{d}}}", .{ c.model, c.budget });
        var step = completeBody(gpa, io, root, "heal", base, "", c.model, body, c.budget);
        defer step.deinit(gpa);
        srv.stop(); // joins the serve thread; countCalls is only safe after it

        try std.testing.expectEqual(c.posts, srv.countCalls("POST", "/chat/completions"));
        // either way the caller gets the honest starved reply: ok, cut, no answer
        try std.testing.expect(step.ok and step.truncated);
        try std.testing.expectEqualStrings("", step.content);
        // ...and the lesson is learned before the deadline is weighed, so the next call starts at the floor
        try std.testing.expect(reasoningBudgetFor(io, c.model));
        // ...and a reply starved AT or past the floor - the raised call's, or the 8192 call's own - is the reasoning
        // overrunning the call's bounds, which the dial's auto setting acts on (Quirk.reasoning_overruns)
        try std.testing.expect(reasoningOverrunsFor(io, c.model));
    }
}

test "a reply starved below the reasoning floor whose raised call answers teaches the floor and no overrun; one starved at the floor teaches the overrun" {
    // The two lessons told apart at the stand-in: a 768-token call it starves and an 8192-token call it answers is a
    // model that merely needs room (the heal's case); a model that starves at 8192 too has overrun the call.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    defer quirk_tbl = saved_tbl;
    quirk_tbl = @splat(.{});
    const saved_ms = test_heal_call_ms;
    defer test_heal_call_ms = saved_ms;
    test_heal_call_ms = null; // answered at once: every heal fits its deadline

    const root = "zig-llm-overrun-floor-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const starved = fakehttp.wire(
        \\{"choices":[{"message":{"content":"","reasoning_content":"still weighing the options"},"finish_reason":"length"}],"usage":{"prompt_tokens":9,"completion_tokens":1}}
    );
    const answered = fakehttp.wire(
        \\{"choices":[{"message":{"content":"the answer","reasoning_content":"brief"},"finish_reason":"stop"}],"usage":{"prompt_tokens":9,"completion_tokens":3}}
    );
    const m = "test/needs-room";
    {
        // starves the 768-token request, answers the raised one (fakehttp.Route.has reads the body)
        const routes = [_]fakehttp.Route{.{ .method = "POST", .path = "/chat/completions", .reply = starved, .has = &.{"\"max_tokens\":768"} }};
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, answered);
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});
        const body = "{\"model\":\"" ++ m ++ "\",\"messages\":[],\"max_tokens\":768}";
        var step = completeBody(gpa, io, root, "heal", base, "", m, body, 768);
        defer step.deinit(gpa);
        srv.stop();
        try std.testing.expectEqual(@as(usize, 2), srv.countCalls("POST", "/chat/completions")); // starved, then raised
        try std.testing.expectEqualStrings("the answer", step.content);
        try std.testing.expect(reasoningBudgetFor(io, m)); // the floor: learned
        try std.testing.expect(!reasoningOverrunsFor(io, m)); // the overrun: not - 768 starves any reasoner
    }
    {
        // the same model, now asking for the floor up front, starved at it: the overrun
        var srv: fakehttp.Server = undefined;
        try srv.start(io, starved);
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});
        var bb: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(&bb, "{{\"model\":\"{s}\",\"messages\":[],\"max_tokens\":{d}}}", .{ m, REASONING_MIN_TOKENS });
        var step = completeBody(gpa, io, root, "heal", base, "", m, body, REASONING_MIN_TOKENS);
        defer step.deinit(gpa);
        srv.stop();
        try std.testing.expect(step.ok and step.truncated);
        try std.testing.expectEqualStrings("", step.content);
        try std.testing.expect(reasoningOverrunsFor(io, m));
    }
}

test "a failure that never reached the reasoning-off knob leaves its trial where it was and buys no knob-free re-send; a body that rejects the knob still does" {
    // complete() and chat() each carry the model's first trial knob (`template`) to a stand-in that answers every
    // request the same way. Requests are counted at the stand-in, and the trial read back from the quirk table.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    defer quirk_tbl = saved_tbl;
    // A hosted call, the probe at a stand-in of its own (HostedTurn), on an UNARMED thread: neither reply below is
    // one its transient ladder retries, and curl's own --retry resends neither a 401 nor a 400, so every request the
    // stand-in counts is one this file made.
    var turn: HostedTurn = undefined;
    try turn.begin(gpa, io);
    defer turn.end(gpa);
    disarmRetries();

    const root = "zig-llm-knobtrial-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const auth_body = "{\"result\":null,\"success\":false,\"errors\":[{\"code\":10000,\"message\":\"Authentication error\"}],\"messages\":[]}";
    const reject_body = "{\"error\":{\"message\":\"Unrecognized request argument supplied: chat_template_kwargs\",\"type\":\"invalid_request_error\"}}";
    const Case = struct { what: []const u8, key: []const u8 = "key-a", reply: []const u8, posts: usize, trial: u8 };
    const cases = [_]Case{
        // the credential failed: nothing was learned about the knob, so the trial stays and nothing is re-sent
        .{ .what = "HTTP 401", .reply = std.fmt.comptimePrint("HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ auth_body.len, auth_body }), .posts = 1, .trial = 0 },
        // a key curl's config cannot carry is refused before anything is dialed (KEY_STRAY_BYTE): no provider saw it
        .{ .what = "a key refused before the wire", .key = "key-a\nurl = \"http://127.1:9/\"", .reply = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"}}]}"), .posts = 0, .trial = 0 },
        // the body names the knob as the problem: the trial moves on, and the call goes again without it
        .{ .what = "HTTP 400", .reply = std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ reject_body.len, reject_body }), .posts = 2, .trial = 1 },
    };
    const m = "test/knob-trial";
    for ([_][]const u8{ "complete", "chat" }) |entry| for (cases) |c| {
        quirk_tbl = @splat(.{});
        noteReasons(io, m); // seen reasoning: the trials begin, with the first candidate
        // not vacuous: the call carries the trial knob its failure is weighed against
        try std.testing.expect(reasonOffFor(io, "compact", m).knob == .template);
        var srv: fakehttp.Server = undefined;
        try srv.start(io, c.reply);
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        var ok = true;
        if (std.mem.eql(u8, entry, "complete")) {
            var s = complete(gpa, io, root, "compact", base, c.key, m, "{\"role\":\"user\",\"content\":\"fold this\"}", "", 64, -1);
            ok = s.ok;
            s.deinit(gpa);
        } else {
            const r = chat(gpa, io, root, "compact", base, c.key, m, "fold the turn", "fold this", 64);
            ok = r.ok;
            gpa.free(r.content);
        }
        srv.stop(); // joins the serve thread; request() and countCalls are only safe after it

        const q = quirkFor(io, m);
        const posts = srv.countCalls("POST", "/chat/completions");
        if (ok or posts != c.posts or q.reason_off_trial != c.trial or q.reason_off != .unknown) {
            std.debug.print("\n{s} on {s}: ok={}, {d} requests (want {d}), trial {d} (want {d}), knob {s}\n", .{ entry, c.what, ok, posts, c.posts, q.reason_off_trial, c.trial, @tagName(q.reason_off) });
            return error.TestUnexpectedResult;
        }
        // ...and the first request that went out DID carry it
        if (posts > 0) try std.testing.expect(std.mem.indexOf(u8, srv.request(), "chat_template_kwargs") != null);
    };
}

// ---------------------------------------------------------------------------
// A call's key never touches disk: curl reads it from its stdin (keyToCurl). The files a call does write sit in its
// run dir or its conversation dir, inside a data dir that is often a synced folder. A curl config FILE there held the
// key for the call's whole life, so a sync client could upload it mid-call, and deleting a synced file only moves the
// cloud copy to the recycle bin. Builds before 2026-09-17 never deleted theirs at all: a names-only listing of a live
// data dir that day found 111. These drive the REAL curl child against a loopback stand-in and look through the call's
// scratch dir while the call is in flight (MidCall), and again once it has returned.
// ---------------------------------------------------------------------------

/// Never a real credential; distinctive, so a byte search for it is exact.
const SCRATCH_TEST_KEY = "nlk_scratch-test-key-7c1e-not-a-real-credential";

/// Fails if any file in `dir_path` is a curl config or holds a byte of `key`. Returns how many files it read.
fn expectNoKeyOnDisk(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8, key: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var files: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (ent.kind != .file) continue;
        files += 1;
        if (std.mem.startsWith(u8, ent.name, ".curlcfg") or std.mem.startsWith(u8, ent.name, ".streamcfg")) {
            std.debug.print("\na curl config is on disk after its call: {s}/{s}\n", .{ dir_path, ent.name });
            return error.KeyScratchLeft;
        }
        const data = try dir.readFileAlloc(io, ent.name, gpa, .limited(4 << 20));
        defer gpa.free(data);
        if (std.mem.indexOf(u8, data, key) != null) {
            std.debug.print("\nthe API key is on disk after its call: {s}/{s}\n", .{ dir_path, ent.name });
            return error.KeyOnDisk;
        }
    }
    return files;
}

/// TEST ONLY. Looks through one scratch dir for SCRATCH_TEST_KEY while calls are in flight, at the two moments a
/// config file was always on disk: at test_before_curl (`atSeam`: the call's scratch written, its curl about to start)
/// and at the stand-in (`onWire`: curl connected and waiting on the reply). Each kind of look is counted, so a test
/// can show the looks ran. The first file found holding the key, named like a config, or unreadable is kept.
const MidCall = struct {
    var io_: std.Io = undefined;
    var dir: []const u8 = "";
    var at_seam: std.atomic.Value(u32) = .init(0);
    var on_wire: std.atomic.Value(u32) = .init(0);
    var found: std.atomic.Value(u32) = .init(0);
    var found_name: [128]u8 = undefined;
    var found_len: usize = 0;

    fn arm(io: std.Io, dir_path: []const u8) void {
        io_ = io;
        dir = dir_path;
        at_seam.store(0, .monotonic);
        on_wire.store(0, .monotonic);
        found.store(0, .monotonic);
        found_len = 0;
        test_before_curl = atSeam;
    }
    fn disarm() void {
        test_before_curl = null;
    }
    fn atSeam() void {
        _ = at_seam.fetchAdd(1, .monotonic);
        look();
    }
    /// The stand-in's hook (fakehttp.Server.startWatched).
    fn onWire() void {
        _ = on_wire.fetchAdd(1, .monotonic);
        look();
    }
    fn look() void {
        var d = std.Io.Dir.cwd().openDir(io_, dir, .{ .iterate = true }) catch return note("<the dir would not open>");
        defer d.close(io_);
        var it = d.iterate();
        while (true) {
            const next = it.next(io_) catch return note("<the dir would not list>");
            const ent = next orelse break;
            if (ent.kind != .file) continue;
            const holds = if (isKeyCfgName(ent.name)) true else if (d.readFileAlloc(io_, ent.name, std.testing.allocator, .limited(4 << 20))) |data| blk: {
                defer std.testing.allocator.free(data);
                break :blk std.mem.indexOf(u8, data, SCRATCH_TEST_KEY) != null;
            } else |_| true; // a file the look cannot read is one it cannot clear
            if (holds) note(ent.name);
        }
    }
    /// Keeps the first name a look could not clear.
    fn note(name: []const u8) void {
        if (found.fetchAdd(1, .monotonic) > 0) return;
        found_len = @min(name.len, found_name.len);
        @memcpy(found_name[0..found_len], name[0..found_len]);
    }
    /// Fails if a look found the key (or could not rule it out), or if fewer looks ran than the call passed through:
    /// `seam` curl starts, `wire` requests the stand-in answered. Read only once the stand-in has stopped (its serve
    /// thread looks too).
    fn expectClean(seam: u32, wire: u32) !void {
        if (found.load(.monotonic) > 0) {
            std.debug.print("\nthe API key was on disk while its call ran: {s}/{s}\n", .{ dir, found_name[0..found_len] });
            return error.KeyOnDiskMidCall;
        }
        if (at_seam.load(.monotonic) < seam or on_wire.load(.monotonic) < wire) {
            std.debug.print("\nthe mid-call looks did not run: {d} at the seam (want {d}), {d} on the wire (want {d})\n", .{ at_seam.load(.monotonic), seam, on_wire.load(.monotonic), wire });
            return error.MidCallLooksMissing;
        }
    }
};

test "a hosted call never puts its key on disk: not while curl runs, and not after an answer, an HTTP error, or a dead transfer" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-keyscratch-post-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const body = "{\"model\":\"keyscratch-model\",\"messages\":[]}";
    const Case = struct { tag: []const u8, reply: []const u8, ok: bool, status: u16 };
    const cases = [_]Case{
        .{ .tag = "answer", .reply = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}"), .ok = true, .status = 200 },
        .{ .tag = "status", .reply = std.fmt.comptimePrint("HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ "{\"error\":\"boom\"}".len, "{\"error\":\"boom\"}" }), .ok = false, .status = 500 },
        // accepted, read, closed with no reply: curl exits nonzero (52) - the exit that never parses a status
        .{ .tag = "dead", .reply = "", .ok = false, .status = 0 },
    };
    for (cases) |c| {
        var srv: fakehttp.Server = undefined;
        try srv.startWatched(io, &.{}, c.reply, MidCall.onWire);
        MidCall.arm(io, root);
        defer MidCall.disarm();
        var ub: [96]u8 = undefined;
        // 127.1 IS 127.0.0.1 to curl, but not to httpc.parseLoopbackUrl - so the call takes the curl path a hosted
        // provider takes, against a stand-in listening on loopback alone. local=false builds the hosted argv, curl's
        // own --retry included.
        const url = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1/chat/completions", .{srv.port});
        const r = postUrl(gpa, io, root, c.tag, url, SCRATCH_TEST_KEY, body, false, 16);
        defer gpa.free(r.content);
        srv.stop(); // joins the serve thread; request() and its looks are only safe to read after it

        try std.testing.expectEqual(c.ok, r.ok);
        try std.testing.expectEqual(c.status, r.status);
        // curl READ its config: the key reached the wire. A config that never got to curl would pass every disk check
        // below and fail every real call.
        if (std.mem.indexOf(u8, srv.request(), "Authorization: Bearer " ++ SCRATCH_TEST_KEY) == null) {
            std.debug.print("\n[{s}] the stand-in never saw the key: {s}\n", .{ c.tag, srv.request() });
            return error.KeyNeverSent;
        }
        // While the call ran, no file in its dir held the key: not with its body written and curl about to start, and
        // not with curl connected and waiting on the reply (every case reaches the stand-in; curl's --retry may dial
        // twice)...
        try MidCall.expectClean(1, 1);
        // ...nor once it returned...
        _ = try expectNoKeyOnDisk(gpa, io, root, SCRATCH_TEST_KEY);
        // ...while the request body stays, key-free: it is what a replay starts from. Reading it back is also the
        // proof the scans above looked at the dir this call wrote to.
        var pb: [128]u8 = undefined;
        const kept = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.bufPrint(&pb, "{s}/.llmreq-{s}.json", .{ root, c.tag }), gpa, .limited(1 << 16));
        defer gpa.free(kept);
        try std.testing.expectEqualStrings(body, kept);
    }
}

test "a streamed call never puts its key on disk: not while curl streams, and not after a clean stream, a failed one that falls back, or a Stop" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-keyscratch-stream-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const Probe = struct {
        stop: bool,
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
        fn shouldAbort(ctx: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.stop;
        }
    };
    const answer = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"fell back\"}}]}");
    const Case = struct { tag: []const u8, stream: []const u8, stop: bool, content: []const u8, conns: u32 };
    const cases = [_]Case{
        .{ .tag = "clean", .stream = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"streamed\"}}]}\n\ndata: [DONE]\n\n"), .stop = false, .content = "streamed", .conns = 1 },
        // an error line fails the stream, and complete() - the fallback - answers from the stand-in's second reply
        .{ .tag = "fallback", .stream = fakehttp.wire("data: {\"error\":{\"message\":\"boom\"}}\n\n"), .stop = false, .content = "fell back", .conns = 2 },
        // a chat Stop before a byte arrives: curl is killed mid-start, the partial (empty) reply comes back
        .{ .tag = "stop", .stream = fakehttp.wire("data: [DONE]\n\n"), .stop = true, .content = "", .conns = 0 },
    };
    for (cases) |c| {
        var srv: fakehttp.Server = undefined;
        const routes = [_]fakehttp.Route{.{ .method = "POST", .path = "/chat/completions", .reply = c.stream, .times = 1 }};
        try srv.startWatched(io, &routes, answer, MidCall.onWire);
        MidCall.arm(io, root);
        defer MidCall.disarm();
        var ub: [64]u8 = undefined;
        // Loopback on purpose: the streamed path has no in-process fast path, so this is the curl child exactly as a
        // hosted stream runs it - without the offline probe a hosted base would make.
        const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});
        var probe = Probe{ .stop = c.stop };
        var step = completeStream(gpa, io, root, c.tag, base, SCRATCH_TEST_KEY, "keyscratch-model", "{\"role\":\"user\",\"content\":\"hi\"}", "", 16, -1, &probe, Probe.onDelta, Probe.shouldAbort);
        defer step.deinit(gpa);
        srv.stop();

        try std.testing.expect(step.ok);
        try std.testing.expectEqualStrings(c.content, step.content);
        if (!c.stop) {
            try std.testing.expectEqual(c.conns, srv.conns.load(.monotonic));
            if (std.mem.indexOf(u8, srv.request(), "Authorization: Bearer " ++ SCRATCH_TEST_KEY) == null) {
                std.debug.print("\n[{s}] the stand-in never saw the key: {s}\n", .{ c.tag, srv.request() });
                return error.KeyNeverSent;
            }
        }
        // No file held the key while curl was starting, nor while the stand-in held each request. (The fallback posts
        // to loopback in-process, so it starts no second curl; a Stop may kill curl before it dials.)
        try MidCall.expectClean(1, if (c.stop) 0 else c.conns);
        _ = try expectNoKeyOnDisk(gpa, io, root, SCRATCH_TEST_KEY);
        var pb: [128]u8 = undefined;
        const kept = try std.Io.Dir.cwd().statFile(io, try std.fmt.bufPrint(&pb, "{s}/.streamreq-{s}.json", .{ root, c.tag }), .{});
        try std.testing.expect(kept.size > 0);
    }
}

test "handing curl its key never waits on curl: the longest config a call sends goes whole into a child that never reads" {
    // A call hands curl its config on the thread that makes the call - on the desk's side, the chat thread - so the
    // write must return whatever curl does: start slowly, hang, or die before it reads.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    // A child that never reads its stdin. On Windows, curl created suspended: its first instruction never runs.
    // Elsewhere, `sleep`: a suspended start there stops the whole process group, this test runner with it.
    const windows = builtin.os.tag == .windows;
    const argv: []const []const u8 = if (windows) &.{ "curl", "--version" } else &.{ "sleep", "30" };
    var child = std.process.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore, .start_suspended = windows, .create_no_window = true }) catch return error.SkipZigTest; // no such program here
    defer child.kill(io);

    // A write that waits for a reader never returns here. The watchdog turns that hang into a failure: after a few
    // seconds it ends the child, which fails the write, and it says it had to.
    const Watchdog = struct {
        var done: std.atomic.Value(bool) = .init(false);
        var fired: std.atomic.Value(bool) = .init(false);
        fn run(id: std.process.Child.Id) void {
            var laps: u32 = 0;
            while (!done.load(.acquire) and laps < 500) : (laps += 1) bu.sleepMs(10); // plain thread: never io.sleep
            if (done.load(.acquire)) return;
            fired.store(true, .release);
            if (builtin.os.tag == .windows) {
                _ = std.os.windows.ntdll.NtTerminateProcess(id, @enumFromInt(1));
            } else {
                std.posix.kill(id, .KILL) catch {};
            }
        }
    };
    Watchdog.done.store(false, .release);
    Watchdog.fired.store(false, .release);
    const dog = try vthread.spawn("test-watchdog", Watchdog.run, .{child.id.?});
    const cfg = try gpa.alloc(u8, KEY_CFG_MAX);
    defer gpa.free(cfg);
    @memset(cfg, 'k');
    const took = keyToCurl(io, &child, cfg);
    Watchdog.done.store(true, .release);
    dog.join();
    if (Watchdog.fired.load(.acquire)) {
        std.debug.print("\nhanding over a {d}-byte config waited on a child that never read it\n", .{cfg.len});
        return error.HandoffWaitedOnCurl;
    }
    try std.testing.expect(took);
    try std.testing.expect(child.stdin == null); // the handoff closed it, so Child.kill does not close it again
}

test "a key too long to hand curl in one pipe write fails the call before it writes a file or dials" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-keyscratch-long-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    // KEY_CFG_MAX bytes of key alone: with the config's two header lines around it, the config is longer than the pipe.
    const long_key = try gpa.alloc(u8, KEY_CFG_MAX);
    defer gpa.free(long_key);
    @memset(long_key, 'k');

    var srv: fakehttp.Server = undefined;
    try srv.start(io, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}"));
    var ub: [96]u8 = undefined;
    const url = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1/chat/completions", .{srv.port}); // the curl path (see above)
    const r = postUrl(gpa, io, root, "long", url, long_key, "{\"model\":\"m\"}", false, 16);
    defer gpa.free(r.content);
    // The streamed attempt refuses the same key by falling back (null), before it writes anything either.
    const Probe = struct {
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    var sub: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&sub, "http://127.0.0.1:{d}/v1", .{srv.port});
    var ctx: u8 = 0;
    var streamed = streamAttempt(gpa, io, root, "long", base, long_key, "keyscratch-model", "{\"role\":\"user\",\"content\":\"hi\"}", "", 16, -1, &ctx, Probe.onDelta, null);
    defer if (streamed) |*s| s.deinit(gpa);
    srv.stop();

    try std.testing.expect(!r.ok);
    try std.testing.expectEqualStrings(KEY_CFG_TOO_LONG, r.content);
    try std.testing.expect(streamed == null);
    try std.testing.expectEqual(@as(u32, 0), srv.conns.load(.monotonic));
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var files: usize = 0;
    while (try it.next(io)) |_| files += 1;
    try std.testing.expectEqual(@as(usize, 0), files); // no body, no sink, no config
}

test "a key that would add curl an option of its own never reaches curl, and a key of punctuation still does" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-keycfg-inject-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    var srv: fakehttp.Server = undefined;
    try srv.start(io, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}"));
    var running = true;
    defer if (running) srv.stop();

    // Unescaped, this key's line feeds end the config's header line, and curl reads what follows as options of its
    // own: a second `url`, which it dials carrying the very bearer the config set, and a `#` commenting out the
    // stray closing quote. Aimed at the same stand-in, so the dial it would add is one this test can see.
    const injected = try std.fmt.allocPrint(gpa, "sk-inject\"\nurl = \"http://127.0.0.1:{d}/injected\"\n#", .{srv.port});
    defer gpa.free(injected);
    // The punctuation real keys carry, plus the two bytes a config value escapes. It must still reach the wire, byte
    // for byte: the guard refuses BYTES curl cannot carry, not shapes, because keys are not one charset.
    const punctuation = "sk-proj_a\"b\\c-d.e/f+g=h~i";

    var ub: [96]u8 = undefined;
    const url = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1/chat/completions", .{srv.port}); // the curl path (see above)
    var sb: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&sb, "http://127.0.0.1:{d}/v1", .{srv.port});
    const body = "{\"model\":\"keycfg-model\",\"messages\":[]}";
    const Probe = struct {
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    var ctx: u8 = 0;

    // The injected key: refused by name, and the streamed attempt refuses it too (null, so the call falls back to
    // the post that names the reason). Neither writes a file, and nothing dials — injected URL or real one.
    const r = postUrl(gpa, io, root, "inject", url, injected, body, false, 16);
    defer gpa.free(r.content);
    var streamed = streamAttempt(gpa, io, root, "inject", base, injected, "keycfg-model", "{\"role\":\"user\",\"content\":\"hi\"}", "", 16, -1, &ctx, Probe.onDelta, null);
    defer if (streamed) |*s| s.deinit(gpa);
    try std.testing.expect(!r.ok);
    try std.testing.expectEqualStrings(KEY_STRAY_BYTE, r.content);
    try std.testing.expect(streamed == null);
    try std.testing.expectEqual(@as(u32, 0), srv.conns.load(.monotonic));
    {
        var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var files: usize = 0;
        while (try it.next(io)) |_| files += 1;
        try std.testing.expectEqual(@as(usize, 0), files); // no body, no sink, no config
    }

    // The punctuation key: one call, one request, and the header carries the key exactly as it was handed over.
    const good = postUrl(gpa, io, root, "punct", url, punctuation, body, false, 16);
    defer gpa.free(good.content);
    srv.stop(); // joins the serve thread: request() and conns are only safe to read once it has
    running = false;
    try std.testing.expect(good.ok);
    try std.testing.expectEqual(@as(u32, 1), srv.conns.load(.monotonic));
    if (std.mem.indexOf(u8, srv.request(), "Authorization: Bearer " ++ punctuation) == null) {
        std.debug.print("\nthe punctuation key did not reach the wire whole:\n{s}\n", .{srv.request()});
        return error.KeyChangedOnTheWire;
    }
}

test "the key guard refuses exactly the bytes a curl config value cannot carry, and no others" {
    // The RANGE, not a spelling. Below 0x20 and DEL are the bytes curl would either put on the wire as it read them,
    // splitting the header, or stop reading the config at; every other byte rides escaped, which is what an API key
    // needs, since keys are not one charset. A guard that refused more would refuse keys providers really issue.
    var one: [1]u8 = undefined;
    for (0..256) |b| {
        one[0] = @intCast(b);
        const stray = strayCfgByte(&one);
        if (b < 0x20 or b == 0x7F) try std.testing.expectEqual(@as(?StrayCfgByte, .{ .at = 0, .byte = one[0] }), stray) else try std.testing.expect(stray == null);
    }
    // It reports the FIRST stray byte and where it sits, in a key that otherwise looks ordinary...
    try std.testing.expectEqual(@as(?StrayCfgByte, .{ .at = 11, .byte = '\n' }), strayCfgByte("sk-proj_abc\nurl = \"http://127.0.0.1/x\""));
    // ...and the two bytes a config value escapes are not stray: cfgHeader carries them.
    try std.testing.expect(strayCfgByte("sk-proj_a\"b\\c") == null);
}

test "the stranded-config sweep knows every config an older build wrote, and its age floor outlives any call" {
    // Supervisor.sweepKeyScratch finds strays by isKeyCfgName alone, so a config name it does not match is a key no
    // sweep will ever remove: the per-tag names builds before 2026-09-17 left, and the per-call names (`-{16 hex}`,
    // tagged or not) the builds after them left when a process died mid-call.
    for ([_][]const u8{ ".curlcfg", ".curlcfg-memverify", ".streamcfg-chat", ".curlcfg-etl-0123456789abcdef", ".streamcfg-chat-0123456789abcdef", ".curlcfg-0123456789abcdef" }) |n| try std.testing.expect(isKeyCfgName(n));
    // and none of the scratch that carries no key: the request bodies a replay starts from, the stream sink
    for ([_][]const u8{ ".llmreq-chat.json", ".streamreq-chat.json", ".stream-chat.sse", ".curlcfgrc", "curlcfg-chat" }) |n| try std.testing.expect(!isKeyCfgName(n));

    // A config younger than the longest call may belong to a call still running: curl's cap, then the stream tail's slack.
    try std.testing.expect(KEY_CFG_STALE_S > TIMEOUT_CEIL_S + STREAM_WALL_SLACK_S);
}

// ---------------------------------------------------------------------------
// A call's request body is its own. curl reads `--data-binary @file` when it starts, and calls sharing a dir and a
// tag run at once in production: every swarm mind's `etl` pass, scouts' `scoutq` and `screen`, a sub-chat family's
// `memverify` and `rerank` in its build root. One body file per (dir, tag) let a sibling's write land between a
// call's write and its curl's read, and the call sent the sibling's prompt without anything failing.
// ---------------------------------------------------------------------------

/// TEST ONLY. Holds concurrent curl calls at test_before_curl until all `want` of them are there, so each has written
/// its scratch before any curl starts: the moment a sibling's write to a shared file would already have landed. A
/// call that returns without getting there (its write failed) is counted by `leave`, so the rest never wait for it.
const CurlGate = struct {
    var want: u32 = 0;
    var in: std.atomic.Value(u32) = .init(0); // calls at the gate, or gone without reaching it
    var parked: std.atomic.Value(u32) = .init(0); // calls that reached it
    var open: std.atomic.Value(bool) = .init(false);
    /// Runs on the last call in, while every other call is still held.
    var look: ?*const fn () void = null;
    threadlocal var reached: bool = false;

    fn arm(n: u32, look_while_held: ?*const fn () void) void {
        want = n;
        in.store(0, .monotonic);
        parked.store(0, .monotonic);
        open.store(false, .monotonic);
        look = look_while_held;
        test_before_curl = hold;
    }
    fn disarm() void {
        open.store(true, .monotonic); // a test failing before every call arrived must not leave its joins waiting
        test_before_curl = null;
        look = null;
    }
    fn hold() void {
        reached = true;
        _ = parked.fetchAdd(1, .monotonic);
        arrive();
        // bu.sleepMs, never io.sleep: these are plain threads (see the tail loop in streamAttempt)
        var laps: u32 = 0;
        while (!open.load(.monotonic) and laps < 5000) : (laps += 1) bu.sleepMs(1);
    }
    /// On each call's thread once its call has returned.
    fn leave() void {
        if (!reached) arrive();
    }
    fn arrive() void {
        if (in.fetchAdd(1, .monotonic) + 1 < want) return;
        if (look) |f| f();
        open.store(true, .monotonic);
    }
};

test "calls running at once under one dir and tag each send their own request body, and the tag keeps one whole body to replay" {
    // Each call dials a stand-in of its own, so what a stand-in received is exactly what that call's curl read off
    // disk. The gate holds every call until all of them have written their scratch.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-bodyscratch-post-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const n = 3;
    // One length for all three: a file shared by the calls holds exactly one of them at the end, never a splice.
    const bodies = [n][]const u8{
        "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"the prompt of call 0\"}]}",
        "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"the prompt of call 1\"}]}",
        "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"the prompt of call 2\"}]}",
    };
    var srvs: [n]fakehttp.Server = undefined;
    var up: usize = 0;
    defer for (srvs[0..up]) |*s| s.stop();
    for (&srvs) |*s| {
        try s.start(io, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}"));
        up += 1;
    }

    const Call = struct {
        fn run(gpa_: std.mem.Allocator, io_: std.Io, url: []const u8, body: []const u8, out: *Reply) void {
            defer CurlGate.leave();
            // local=false: the hosted argv, curl's own --retry included (see "a hosted call's key leaves with it")
            out.* = postUrl(gpa_, io_, root, "etl", url, SCRATCH_TEST_KEY, body, false, 16);
        }
    };
    var ubufs: [n][64]u8 = undefined;
    var replies: [n]Reply = undefined;
    var threads: [n]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    CurlGate.arm(n, null);
    defer CurlGate.disarm();
    for (&threads, 0..) |*t, i| {
        // 127.1 is 127.0.0.1 to curl but not to httpc.parseLoopbackUrl, so each call takes the curl path
        const url = try std.fmt.bufPrint(&ubufs[i], "http://127.1:{d}/v1/chat/completions", .{srvs[i].port});
        t.* = try vthread.spawn("test-call", Call.run, .{ gpa, io, url, bodies[i], &replies[i] });
        spawned += 1;
    }
    for (threads[0..spawned]) |t| t.join();
    spawned = 0; // joined: the deferred join has nothing left to do
    defer for (replies) |r| gpa.free(r.content);
    for (srvs[0..up]) |*s| s.stop(); // joins each serve thread; request() is only safe after it
    up = 0;

    // every call was held with its scratch on disk, or the race below was never staged
    try std.testing.expectEqual(@as(u32, n), CurlGate.parked.load(.monotonic));
    for (&srvs, 0..) |*s, i| {
        if (!replies[i].ok) {
            std.debug.print("\ncall {d} failed: {s}\n", .{ i, replies[i].content });
            return error.CallFailed;
        }
        // what this call's stand-in received ends with its own body, and so with nobody else's
        if (!std.mem.endsWith(u8, s.request(), bodies[i])) {
            std.debug.print("\ncall {d} did not send its own body: {s}\n", .{ i, s.request() });
            return error.SentAnotherCallsBody;
        }
        try std.testing.expect(std.mem.indexOf(u8, s.request(), "Authorization: Bearer " ++ SCRATCH_TEST_KEY) != null);
    }

    // The calls took their own files along: of all the files left, one holds a body, whole, under the tag's name -
    // the copy a replay starts from - and none holds the key.
    _ = try expectNoKeyOnDisk(gpa, io, root, SCRATCH_TEST_KEY);
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var holding: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (ent.kind != .file) continue;
        const data = try dir.readFileAlloc(io, ent.name, gpa, .limited(1 << 16));
        defer gpa.free(data);
        if (std.mem.indexOf(u8, data, "the prompt of call") == null) continue;
        holding += 1;
        if (!std.mem.eql(u8, ent.name, ".llmreq-etl.json")) std.debug.print("\na call's body outlived it: {s}\n", .{ent.name});
    }
    try std.testing.expectEqual(@as(usize, 1), holding);
    const copy = try std.Io.Dir.cwd().readFileAlloc(io, root ++ "/.llmreq-etl.json", gpa, .limited(1 << 16));
    defer gpa.free(copy);
    var whole: usize = 0;
    for (bodies) |b| {
        if (std.mem.eql(u8, copy, b)) whole += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), whole);
}

test "streamed calls running at once under one dir and tag each send their own body and read their own reply" {
    // The streamed twin: the body curl sends, and the sink its reply streams into, where the call's tail loop reads.
    // The chat engine streams from each conversation's own dir today, so this pins the call, not a caller.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-bodyscratch-stream-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const n = 2;
    const prompts = [n][]const u8{ "the prompt of stream 0", "the prompt of stream 1" };
    const msgs = [n][]const u8{
        "{\"role\":\"user\",\"content\":\"" ++ prompts[0] ++ "\"}",
        "{\"role\":\"user\",\"content\":\"" ++ prompts[1] ++ "\"}",
    };
    const answers = [n][]const u8{ "the answer to stream 0", "the answer to stream 1" };
    const routes = [n][1]fakehttp.Route{
        .{.{ .method = "POST", .path = "/chat/completions", .reply = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"" ++ answers[0] ++ "\"}}]}\n\ndata: [DONE]\n\n"), .times = 1 }},
        .{.{ .method = "POST", .path = "/chat/completions", .reply = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"" ++ answers[1] ++ "\"}}]}\n\ndata: [DONE]\n\n"), .times = 1 }},
    };
    var srvs: [n]fakehttp.Server = undefined;
    var up: usize = 0;
    defer for (srvs[0..up]) |*s| s.stop();
    for (&srvs, 0..) |*s, i| {
        // a fallback to complete() would be answered with this, and fail the answer check below
        try s.startRouted(io, &routes[i], fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"fell back\"}}]}"));
        up += 1;
    }

    // While every call is held, what the dir holds, told apart by content rather than by name: a request body holds
    // its call's prompt, and a sink is still empty, since no curl has started.
    const Look = struct {
        var io_: std.Io = undefined;
        var bodies: u32 = 0; // files holding a prompt
        var sinks: u32 = 0; // empty files
        var prompts_seen: u32 = 0; // bit i: some file holds prompt i
        fn run() void {
            var dir = std.Io.Dir.cwd().openDir(io_, root, .{ .iterate = true }) catch return;
            defer dir.close(io_);
            var it = dir.iterate();
            while (it.next(io_) catch null) |ent| {
                if (ent.kind != .file) continue;
                const data = dir.readFileAlloc(io_, ent.name, std.testing.allocator, .limited(1 << 16)) catch continue;
                defer std.testing.allocator.free(data);
                if (data.len == 0) sinks += 1;
                var holds_prompt = false;
                for (prompts, 0..) |p, i| {
                    if (std.mem.indexOf(u8, data, p) == null) continue;
                    prompts_seen |= @as(u32, 1) << @intCast(i);
                    holds_prompt = true;
                }
                if (holds_prompt) bodies += 1;
            }
        }
    };
    Look.io_ = io;
    Look.bodies = 0;
    Look.sinks = 0;
    Look.prompts_seen = 0;

    const Probe = struct {
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    const Call = struct {
        fn run(gpa_: std.mem.Allocator, io_: std.Io, base: []const u8, messages: []const u8, out: *Step) void {
            defer CurlGate.leave();
            var ctx: u8 = 0;
            out.* = completeStream(gpa_, io_, root, "chat", base, SCRATCH_TEST_KEY, "bodyscratch-model", messages, "", 16, -1, &ctx, Probe.onDelta, null);
        }
    };
    var ubufs: [n][64]u8 = undefined;
    var steps: [n]Step = undefined;
    var threads: [n]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    CurlGate.arm(n, Look.run);
    defer CurlGate.disarm();
    for (&threads, 0..) |*t, i| {
        // plain 127.0.0.1: the streamed path has no in-process fast path, so this is its curl child and scratch
        const base = try std.fmt.bufPrint(&ubufs[i], "http://127.0.0.1:{d}/v1", .{srvs[i].port});
        t.* = try vthread.spawn("test-call", Call.run, .{ gpa, io, base, msgs[i], &steps[i] });
        spawned += 1;
    }
    for (threads[0..spawned]) |t| t.join();
    spawned = 0;
    defer for (&steps) |*s| s.deinit(gpa);
    for (srvs[0..up]) |*s| s.stop();
    up = 0;

    try std.testing.expectEqual(@as(u32, n), CurlGate.parked.load(.monotonic));
    for (&srvs, 0..) |*s, i| {
        // the first request each stand-in saw carried this call's prompt and not the other's
        const other = prompts[n - 1 - i];
        if (std.mem.indexOf(u8, s.request(), prompts[i]) == null or std.mem.indexOf(u8, s.request(), other) != null) {
            std.debug.print("\nstream {d} did not send its own body: {s}\n", .{ i, s.request() });
            return error.SentAnotherCallsBody;
        }
    }
    // Held together, the calls had a body and a sink each. A reply streamed into a sink two calls share can land
    // before or after the other call's tail loop looks, so the answers below cannot be trusted to show a shared one.
    if (Look.bodies != n or Look.sinks != n or Look.prompts_seen != (1 << n) - 1) {
        std.debug.print("\nwhile held: {d} files held a prompt (prompts seen 0b{b}), {d} were empty sinks; {d} calls\n", .{ Look.bodies, Look.prompts_seen, Look.sinks, n });
        return error.CallsSharedScratch;
    }
    for (&srvs, 0..) |*s, i| {
        // one streamed request each, no fallback to complete(), and the reply this call read is its own stand-in's
        try std.testing.expectEqual(@as(u32, 1), s.conns.load(.monotonic));
        try std.testing.expect(steps[i].ok);
        try std.testing.expectEqualStrings(answers[i], steps[i].content);
    }

    // The calls took their own files along: one file left holds a body and one a reply, under the tag's names, and
    // none holds the key.
    _ = try expectNoKeyOnDisk(gpa, io, root, SCRATCH_TEST_KEY);
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var holding: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (ent.kind != .file) continue;
        const data = try dir.readFileAlloc(io, ent.name, gpa, .limited(1 << 16));
        defer gpa.free(data);
        if (std.mem.indexOf(u8, data, "the prompt of stream") == null and std.mem.indexOf(u8, data, "the answer to stream") == null) continue;
        holding += 1;
        if (!std.mem.eql(u8, ent.name, ".streamreq-chat.json") and !std.mem.eql(u8, ent.name, ".stream-chat.sse")) std.debug.print("\na call's scratch outlived it: {s}\n", .{ent.name});
    }
    try std.testing.expectEqual(@as(usize, 2), holding);
    const body_copy = try std.Io.Dir.cwd().readFileAlloc(io, root ++ "/.streamreq-chat.json", gpa, .limited(1 << 16));
    defer gpa.free(body_copy);
    const reply_copy = try std.Io.Dir.cwd().readFileAlloc(io, root ++ "/.stream-chat.sse", gpa, .limited(1 << 16));
    defer gpa.free(reply_copy);
    var bodies_in: usize = 0;
    var replies_in: usize = 0;
    for (prompts, answers) |p, a| {
        if (std.mem.indexOf(u8, body_copy, p) != null) bodies_in += 1;
        if (std.mem.indexOf(u8, reply_copy, a) != null) replies_in += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), bodies_in);
    try std.testing.expectEqual(@as(usize, 1), replies_in);
}

test "a streamed call whose curl exits before its transfer falls back at once, not at the stream's wall" {
    // A curl that fails at startup writes nothing to its stdout, not even the -w end marker every transfer leaves,
    // failed ones included. The tail loop left only on that marker, a finished stream, a Stop, a reasoning runaway
    // or its wall, so such a call sat silent for --max-time plus STREAM_WALL_SLACK_S before complete() ran.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-deadcurl-stream-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    // At the seam the call has written its request body and its sink, and its curl has not started. With the body
    // gone, `--data-binary @file` cannot open it: curl exits 26 without dialing and without a byte on stdout (curl
    // 8.5, 8.17 and 8.21, measured 2026-09-17; ~40 ms from spawn to exit on Windows).
    const DropBody = struct {
        var io_: std.Io = undefined;
        var dropped: u32 = 0;
        fn run() void {
            var dir = std.Io.Dir.cwd().openDir(io_, root, .{ .iterate = true }) catch return;
            defer dir.close(io_);
            var name: [128]u8 = undefined;
            var len: usize = 0;
            var it = dir.iterate();
            while (it.next(io_) catch null) |ent| {
                if (ent.kind != .file or !std.mem.startsWith(u8, ent.name, STREAM_BODY ++ "-") or !isCallBodyName(ent.name)) continue;
                if (ent.name.len > name.len) continue;
                @memcpy(name[0..ent.name.len], ent.name);
                len = ent.name.len;
            }
            if (len == 0) return;
            dir.deleteFile(io_, name[0..len]) catch return;
            dropped += 1;
        }
    };
    DropBody.io_ = io;
    DropBody.dropped = 0;
    test_before_curl = DropBody.run;
    defer test_before_curl = null;

    // Every request gets the plain answer. The streamed curl has no body to send and never dials, so a request that
    // arrives is the fallback's.
    var srv: fakehttp.Server = undefined;
    try srv.start(io, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"fell back\"}}]}"));
    var ub: [64]u8 = undefined;
    // Plain 127.0.0.1: the streamed path has no in-process fast path, so this is its curl child. A local base has the
    // longest wall there is, 240 s of --max-time plus the slack.
    const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});

    // A bound, not the verdict. The loop asks should_abort once a lap and sleeps 20 ms a lap (~31 ms at Windows'
    // default timer tick), so LAP_CAP laps is 20-31 s: hundreds of times what a curl takes to start and fail, and
    // at most an eighth of the wall. A loop that never notices curl is gone ends here as a Stop with nothing
    // streamed and nothing sent, so the counts below fail in half a minute instead of holding the suite for 270 s.
    const LAP_CAP = 1000;
    const Probe = struct {
        laps: u32 = 0,
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
        fn shouldAbort(ctx: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.laps += 1;
            return self.laps > LAP_CAP;
        }
    };
    var probe = Probe{};
    var step = completeStream(gpa, io, root, "chat", base, SCRATCH_TEST_KEY, "deadcurl-model", "{\"role\":\"user\",\"content\":\"hi\"}", "", 16, -1, &probe, Probe.onDelta, Probe.shouldAbort);
    defer step.deinit(gpa);
    srv.stop(); // joins the serve thread; request() is only safe after it

    // the call's own body went before its curl started, or no curl died here
    try std.testing.expectEqual(@as(u32, 1), DropBody.dropped);
    // The call went on to complete(): exactly one request reached the stand-in, and it was the plain call's.
    if (srv.conns.load(.monotonic) != 1 or !std.mem.eql(u8, step.content, "fell back")) {
        std.debug.print("\nthe call returned \"{s}\" after {d} laps of its tail loop (cap {d}); {d} requests reached the stand-in\n", .{ step.content, probe.laps, LAP_CAP, srv.conns.load(.monotonic) });
        return error.WaitedOutADeadCurl;
    }
    try std.testing.expect(step.ok);
    try std.testing.expect(std.mem.indexOf(u8, srv.request(), "\"stream\":true") == null);
}

test "a streamed reply whose stream never said it ended comes back marked incomplete, and metered for what it read and wrote" {
    // The real curl child against a stand-in whose Content-Length ends the transfer cleanly: curl exits 0 and writes
    // its -w end marker, exactly as it does after a --max-time cut. Only the body differs between the cases.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl; // a reasoning reply teaches the model's quirks (noteReasons)
    defer quirk_tbl = saved_tbl;
    quirk_tbl = @splat(.{});

    const root = "zig-llm-cutstream-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    // Workers AI's dialect: the prompt on the first chunk, a completion delta on each later one. Reasoning only.
    const head = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"weighing \"}}],\"usage\":{\"prompt_tokens\":25220,\"completion_tokens\":0}}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"the \"}}],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":3}}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"options\"}}],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":2}}\n\n";
    // How it ENDS when it finishes: a zero finish chunk, the finish chunk restating the totals, [DONE].
    const tail = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0}}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":25220,\"completion_tokens\":5}}\n\ndata: [DONE]\n\n";
    // `floored`: the model has already been learned to need the reasoning floor (effTokens then asks for
    // REASONING_MIN_TOKENS, the measured shape of a cut aux pass); `overrun`: whether the stream teaches the dial's
    // auto setting that the reasoning overran the call (Quirk.reasoning_overruns).
    const Case = struct { stream: []const u8, incomplete: bool, model: []const u8, floored: bool, overrun: bool };
    const cases = [_]Case{
        .{ .stream = fakehttp.wire(head), .incomplete = true, .model = "test/cut-stream", .floored = true, .overrun = true }, // cut: no terminal chunk at all
        .{ .stream = fakehttp.wire(head ++ tail), .incomplete = false, .model = "test/cut-stream-done", .floored = true, .overrun = false },
        // the same cut at a 16-token budget: a stream cut below the floor says nothing about the bounds
        .{ .stream = fakehttp.wire(head), .incomplete = true, .model = "test/cut-stream-small", .floored = false, .overrun = false },
    };
    const Probe = struct {
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    for (cases) |c| {
        if (c.floored) learnReasoningBudget(io, c.model);
        var srv: fakehttp.Server = undefined;
        const routes = [_]fakehttp.Route{.{ .method = "POST", .path = "/chat/completions", .reply = c.stream, .times = 1 }};
        // a fallback to complete() would be answered with this, and fail the reasoning check below
        try srv.startRouted(io, &routes, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"fell back\"}}]}"));
        var ub: [64]u8 = undefined;
        // plain 127.0.0.1: the streamed path has no in-process fast path, so this is its curl child
        const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});
        const before = tokensSnapshot();
        var ctx: u8 = 0;
        var step = completeStream(gpa, io, root, "chat", base, "", c.model, "{\"role\":\"user\",\"content\":\"hi\"}", "", 16, -1, &ctx, Probe.onDelta, null);
        defer step.deinit(gpa);
        srv.stop(); // joins the serve thread; conns is final after it
        const after = tokensSnapshot();

        // one streamed request and no fallback: what streamed IS the reply, finished or not
        try std.testing.expectEqual(@as(u32, 1), srv.conns.load(.monotonic));
        try std.testing.expect(step.ok);
        try std.testing.expectEqualStrings("", step.content);
        try std.testing.expectEqualStrings("weighing the options", step.reasoning);
        try std.testing.expectEqual(c.incomplete, step.incomplete);
        try std.testing.expect(!step.truncated); // no "length" was said: the cut is its own signal
        // metered for the prompt it read and every token it wrote, cut or finished - and a finished one's restated
        // total once, not on top of its deltas
        try std.testing.expectEqual(@as(u64, 25220), after.in - before.in);
        try std.testing.expectEqual(@as(u64, 5), after.out - before.out);
        // the body asked for the floor exactly when the model had been learned to need it (not vacuous: the overrun
        // lesson below turns on that budget)
        try std.testing.expectEqual(c.floored, std.mem.indexOf(u8, srv.request(), std.fmt.comptimePrint("\"max_tokens\":{d}", .{REASONING_MIN_TOKENS})) != null);
        try std.testing.expectEqual(c.overrun, reasoningOverrunsFor(io, c.model));
    }
}

/// TEST ONLY: a chat turn's HOSTED calls, made against loopback stand-ins. `http://127.1:<port>/v1` is a hosted base
/// to this file (isLocal and httpc.parseLoopbackUrl do not claim it) and 127.0.0.1 to curl, so the turn's retry
/// budget, its re-resolves and post()'s offline probe all apply. The probe is pointed at a stand-in of its own
/// (net.useEnviron) so no test knocks on the real internet; the hooks the engine installs start cleared, the ladder's
/// waits take no time (test_retry_ms_per_s), and the thread's budget is armed. `end` undoes all of it, the probe
/// override back to the empty one a test process starts with. Started in place: the stand-in's thread holds a pointer.
const HostedTurn = struct {
    probe: fakehttp.Server,
    saved_notify: ?*const fn (text: []const u8) void,
    saved_abort: ?*const fn () bool,
    saved_rekey: ?*const fn (gpa: std.mem.Allocator, base_url: []const u8, key: []const u8) ?[]const u8,
    saved_ms: u64,
    saved_armed: bool,
    saved_n: usize,

    fn begin(self: *HostedTurn, gpa: std.mem.Allocator, io: std.Io) !void {
        return self.beginWatched(gpa, io, null);
    }

    /// As begin, and `on_probe` runs on the probe stand-in's thread each time a call's offline probe arrives: the
    /// moment a hosted call is held before the wire (post() and streamAttempt probe after their entry check and
    /// before rate.acquire). net.invalidate() before a call makes it probe again.
    fn beginWatched(self: *HostedTurn, gpa: std.mem.Allocator, io: std.Io, on_probe: ?fakehttp.OnRequest) !void {
        const up = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"; // curl -I: a 200 is an uplink
        if (on_probe) |f| try self.probe.startWatched(io, &.{}, up, f) else try self.probe.start(io, up);
        errdefer self.probe.stop();
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        var ub: [64]u8 = undefined;
        try env.put("NL_NET_PROBE_URL", try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/", .{self.probe.port}));
        net.useEnviron(&env);
        net.invalidate(); // no verdict another test cached
        self.saved_notify = retry_notify;
        self.saved_abort = retry_abort;
        self.saved_rekey = retry_rekey;
        self.saved_ms = test_retry_ms_per_s;
        self.saved_armed = retry_armed;
        self.saved_n = retry_slots_n;
        retry_notify = null;
        retry_abort = null;
        retry_rekey = null;
        test_retry_ms_per_s = 0;
        armRetries();
    }

    fn end(self: *HostedTurn, gpa: std.mem.Allocator) void {
        disarmRetries(); // and with it every key the turn kept
        retry_armed = self.saved_armed;
        retry_slots_n = self.saved_n;
        test_retry_ms_per_s = self.saved_ms;
        retry_rekey = self.saved_rekey;
        retry_abort = self.saved_abort;
        retry_notify = self.saved_notify;
        var empty = std.process.Environ.Map.init(gpa);
        defer empty.deinit();
        net.useEnviron(&empty);
        net.invalidate();
        self.probe.stop();
    }
};

test "no request starts once the turn is stopped: complete(), chat() and a stream send nothing, and the same calls unstopped send one request each" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    defer quirk_tbl = saved_tbl;
    quirk_tbl = @splat(.{});
    var turn: HostedTurn = undefined;
    try turn.begin(gpa, io);
    defer turn.end(gpa);
    const Hooks = struct {
        var stop: bool = false;
        var notes: u32 = 0;
        fn abort() bool {
            return stop;
        }
        fn note(text: []const u8) void {
            _ = text;
            notes += 1;
        }
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    retry_abort = &Hooks.abort;
    retry_notify = &Hooks.note;
    Hooks.notes = 0;

    const root = "zig-llm-stopgate-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const m = "test/stop-gate";
    const msgs = "{\"role\":\"user\",\"content\":\"fold this\"}";
    const routes = [_]fakehttp.Route{.{ .method = "POST", .path = "/chat/completions", .reply = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"streamed\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"), .has = &.{"\"stream\":true"} }};
    for ([_]bool{ true, false }) |stopped| {
        Hooks.stop = stopped;
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"}}]}"));
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        var s1 = complete(gpa, io, root, "compact", base, "key-a", m, msgs, "", 64, -1);
        defer s1.deinit(gpa);
        const r2 = chat(gpa, io, root, "screen", base, "key-a", m, "judge this", "fold this", 64);
        defer gpa.free(r2.content);
        var ctx: u8 = 0;
        var s3 = completeStream(gpa, io, root, "chat", base, "key-a", m, msgs, "", 64, -1, &ctx, Hooks.onDelta, null);
        defer s3.deinit(gpa);
        srv.stop(); // joins the serve thread; conns is final after it

        try std.testing.expectEqual(@as(u32, if (stopped) 0 else 3), srv.conns.load(.monotonic));
        if (stopped) {
            try std.testing.expect(!s1.ok);
            try std.testing.expectEqualStrings(STOPPED, s1.content);
            try std.testing.expect(!r2.ok);
            try std.testing.expectEqualStrings(STOPPED, r2.content);
            // the stream answers as a Stop mid-stream does: ok, holding what streamed - nothing - and no fallback
            try std.testing.expect(s3.ok);
            try std.testing.expectEqual(@as(usize, 0), s3.content.len + s3.reasoning.len + s3.calls.len);
        } else {
            try std.testing.expectEqualStrings("answered", s1.content);
            try std.testing.expectEqualStrings("answered", r2.content);
            try std.testing.expectEqualStrings("streamed", s3.content);
        }
        // nothing was retried or announced, and the provider's budget is whole either way
        try std.testing.expectEqual(@as(u32, 0), Hooks.notes);
        try std.testing.expectEqual(RETRY_MAX, retriesLeft(base, m));
    }

    // The native Ollama path posts through postUrl, past post(): completeOllamaNative asks for itself.
    const saved_caps = caps;
    defer caps = saved_caps;
    caps = .{ .probed = true, .ollama_native = true, .reasoning = false };
    for ([_]bool{ true, false }) |stopped| {
        Hooks.stop = stopped;
        var srv: fakehttp.Server = undefined;
        try srv.start(io, fakehttp.wire("{\"message\":{\"role\":\"assistant\",\"content\":\"native\"},\"done\":true}"));
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});
        var s = complete(gpa, io, root, "compact", base, "", m, msgs, "", 64, -1);
        defer s.deinit(gpa);
        srv.stop();
        try std.testing.expectEqual(@as(u32, if (stopped) 0 else 1), srv.conns.load(.monotonic));
        try std.testing.expectEqual(!stopped, s.ok);
        try std.testing.expectEqualStrings(if (stopped) STOPPED else "native", s.content);
    }
}

test "a Stop that lands while a hosted call is held before the wire sends nothing: post() and a stream ask again once the pacing lets them go" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    defer quirk_tbl = saved_tbl;
    quirk_tbl = @splat(.{});
    // The Stop lands when the call's offline probe reaches its stand-in: after the entry check has let the call in,
    // before rate.acquire and the check behind it - so that second check alone decides, in post() and in
    // streamAttempt each. Atomics: the probe stand-in's thread writes, the call's thread reads.
    const Hooks = struct {
        var stop = std.atomic.Value(bool).init(false);
        var raise = std.atomic.Value(bool).init(true);
        fn onProbe() void {
            if (raise.load(.acquire)) stop.store(true, .release);
        }
        fn abort() bool {
            return stop.load(.acquire);
        }
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    var turn: HostedTurn = undefined;
    try turn.beginWatched(gpa, io, Hooks.onProbe);
    defer turn.end(gpa);
    retry_abort = &Hooks.abort;

    const root = "zig-llm-heldstop-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const m = "test/held-stop";
    const msgs = "{\"role\":\"user\",\"content\":\"fold this\"}";
    const routes = [_]fakehttp.Route{.{ .method = "POST", .path = "/chat/completions", .reply = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"streamed\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"), .has = &.{"\"stream\":true"} }};
    const Entry = enum { complete, stream };
    // raised: the Stop lands mid-wait; not raised (the price): the same calls each put one request on the wire
    for ([_]bool{ true, false }) |raise| for ([_]Entry{ .complete, .stream }) |entry| {
        Hooks.raise.store(raise, .release);
        Hooks.stop.store(false, .release);
        net.invalidate(); // this call probes again, so the Stop lands inside it
        const probes = turn.probe.conns.load(.monotonic);
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"}}]}"));
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        var ctx: u8 = 0;
        var s = switch (entry) {
            .complete => complete(gpa, io, root, "compact", base, "key-a", m, msgs, "", 64, -1),
            .stream => completeStream(gpa, io, root, "chat", base, "key-a", m, msgs, "", 64, -1, &ctx, Hooks.onDelta, null),
        };
        defer s.deinit(gpa);
        srv.stop(); // joins the serve thread; conns is final after it
        // no probe reached the stand-in (a box whose curl cannot run one): nothing raised the Stop, so nothing to see
        if (turn.probe.conns.load(.monotonic) == probes) return error.SkipZigTest;

        const want: u32 = if (raise) 0 else 1;
        if (srv.conns.load(.monotonic) != want) {
            std.debug.print("\n{s}, Stop {s}: {d} requests reached the provider (want {d})\n", .{ @tagName(entry), if (raise) "raised before the wire" else "never raised", srv.conns.load(.monotonic), want });
            return error.TestUnexpectedResult;
        }
        if (!raise) {
            try std.testing.expectEqualStrings(if (entry == .complete) "answered" else "streamed", s.content);
        } else if (entry == .complete) {
            try std.testing.expect(!s.ok);
            try std.testing.expectEqualStrings(STOPPED, s.content);
        } else {
            // as a Stop mid-stream answers: ok, nothing streamed, no blocking fallback
            try std.testing.expect(s.ok);
            try std.testing.expectEqual(@as(usize, 0), s.content.len + s.reasoning.len + s.calls.len);
        }
    };
}

test "a request refused for a Stop is not sent after all when the Stop cannot be read again: no knob verdict, no re-send, no retry" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    defer quirk_tbl = saved_tbl;
    var turn: HostedTurn = undefined;
    try turn.begin(gpa, io);
    defer turn.end(gpa);
    // The engine's Stop predicate is best-effort: a control.jsonl it cannot open or read answers "no Stop". This one
    // answers true once - post()'s entry check, which refuses the request with STOPPED - and false ever after.
    const Hooks = struct {
        var asked: u32 = 0;
        var notes: u32 = 0;
        fn abort() bool {
            asked += 1;
            return asked == 1;
        }
        fn note(text: []const u8) void {
            _ = text;
            notes += 1;
        }
    };
    retry_abort = &Hooks.abort;
    retry_notify = &Hooks.note;

    const root = "zig-llm-stoponce-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const m = "test/stop-once";
    for ([_][]const u8{ "complete", "chat" }) |entry| {
        quirk_tbl = @splat(.{});
        noteReasons(io, m); // seen reasoning: its calls carry the first trial knob, which a refusal must not move
        Hooks.asked = 0;
        Hooks.notes = 0;
        var srv: fakehttp.Server = undefined;
        try srv.start(io, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"}}]}"));
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        var ok = true;
        var got: [STOPPED.len + 16]u8 = undefined;
        var got_len: usize = 0;
        if (std.mem.eql(u8, entry, "complete")) {
            var s = complete(gpa, io, root, "compact", base, "key-a", m, "{\"role\":\"user\",\"content\":\"fold this\"}", "", 64, -1);
            defer s.deinit(gpa);
            ok = s.ok;
            got_len = @min(s.content.len, got.len);
            @memcpy(got[0..got_len], s.content[0..got_len]);
        } else {
            const r = chat(gpa, io, root, "compact", base, "key-a", m, "fold the turn", "fold this", 64);
            defer gpa.free(r.content);
            ok = r.ok;
            got_len = @min(r.content.len, got.len);
            @memcpy(got[0..got_len], r.content[0..got_len]);
        }
        srv.stop(); // joins the serve thread; conns is final after it

        const q = quirkFor(io, m);
        const posts = srv.conns.load(.monotonic);
        const spent = RETRY_MAX - retriesLeft(base, m);
        if (ok or posts != 0 or Hooks.notes != 0 or spent != 0 or q.reason_off_trial != 0 or q.reason_off != .unknown) {
            std.debug.print("\n{s}: ok={}, {d} requests (want 0), {d} retry notes (want 0), {d} retries spent (want 0), trial {d} (want 0), knob {s}\n", .{ entry, ok, posts, Hooks.notes, spent, q.reason_off_trial, @tagName(q.reason_off) });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqualStrings(STOPPED, got[0..got_len]);
    }
}

test "a stream that never said it ended, or that a Stop left empty, is not the provider answering: its run of failures stands" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl; // a reasoning reply teaches the model's quirks (noteReasons)
    defer quirk_tbl = saved_tbl;
    quirk_tbl = @splat(.{});
    // A hosted, armed provider whose budget is part spent: noteProviderOk can only write RETRY_MAX back, so a full
    // budget could never show whether a stream restored it.
    var turn: HostedTurn = undefined;
    try turn.begin(gpa, io);
    defer turn.end(gpa);
    const Hooks = struct {
        var stop: bool = false;
        fn abort() bool {
            return stop;
        }
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    Hooks.stop = false;
    retry_abort = &Hooks.abort;

    const root = "zig-llm-okgate-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    // Workers AI's dialect, reasoning only; cut, it has no terminal chunk and no [DONE].
    const head = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"weighing \"}}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":0}}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"it\"}}],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":2}}\n\n";
    const tail = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":2}}\n\ndata: [DONE]\n\n";
    const Case = struct { what: []const u8, stream: []const u8, stopped: bool, answered: bool };
    const cases = [_]Case{
        .{ .what = "a cut stream", .stream = fakehttp.wire(head), .stopped = false, .answered = false },
        .{ .what = "a stream stopped before it started", .stream = fakehttp.wire(head ++ tail), .stopped = true, .answered = false },
        // the price: a stream that said it ended IS the provider answering, and its run of failures is over
        .{ .what = "a finished stream", .stream = fakehttp.wire(head ++ tail), .stopped = false, .answered = true },
    };
    const m = "test/ok-gate";
    for (cases) |c| {
        var srv: fakehttp.Server = undefined;
        // every request gets the stream: a fallback to complete() would fail to parse it and climb the ladder, and
        // the request count below would show it
        try srv.start(io, c.stream);
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        // one failure in a row on this provider, as a retry the ladder took leaves it
        _ = retryPlan(base, m, 0, "HTTP 503: upstream unavailable") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(RETRY_MAX - 1, retriesLeft(base, m));
        Hooks.stop = c.stopped;
        var ctx: u8 = 0;
        var step = completeStream(gpa, io, root, "chat", base, "key-a", m, "{\"role\":\"user\",\"content\":\"hi\"}", "", 64, -1, &ctx, Hooks.onDelta, null);
        defer step.deinit(gpa);
        Hooks.stop = false;
        srv.stop(); // joins the serve thread; conns is final after it

        const posts = srv.conns.load(.monotonic);
        const left = retriesLeft(base, m);
        const want_left: u32 = if (c.answered) RETRY_MAX else RETRY_MAX - 1;
        if (!step.ok or posts != @as(u32, if (c.stopped) 0 else 1) or left != want_left or (!c.stopped and step.incomplete == c.answered)) {
            std.debug.print("\n{s}: ok={}, incomplete={}, {d} requests, {d} retries left (want {d})\n", .{ c.what, step.ok, step.incomplete, posts, left, want_left });
            return error.TestUnexpectedResult;
        }
    }
}

test "a Stop that lands while the engine-rendered request is out starts no /api/chat fallback behind it" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_abort = retry_abort;
    defer retry_abort = saved_abort;
    // a local gemma4 backend that failed the name-binding probe: a call with tools goes out engine-rendered first
    const saved_caps = caps;
    defer caps = saved_caps;
    caps = .{ .probed = true, .ollama_native = true };
    parseShowCaps("{\"details\":{\"family\":\"gemma4\"}}");
    caps.name_binding_ok = false;
    // The stand-in raises the Stop when a request arrives, before it answers: the raw request was already out.
    const Hooks = struct {
        var stop = std.atomic.Value(bool).init(false);
        var raise = std.atomic.Value(bool).init(true);
        fn onRequest() void {
            if (raise.load(.acquire)) stop.store(true, .release);
        }
        fn abort() bool {
            return stop.load(.acquire);
        }
    };
    retry_abort = &Hooks.abort;

    const root = "zig-llm-rawstop-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    // /api/generate answers with something that is not its JSON, which completeGemma4Raw gives up on (null): the
    // case that falls through to an ordinary /api/chat request.
    const routes = [_]fakehttp.Route{.{ .method = "POST", .path = "/api/generate", .reply = fakehttp.wire("<html>Bad Gateway</html>") }};
    for ([_]bool{ true, false }) |raise| {
        Hooks.raise.store(raise, .release);
        Hooks.stop.store(false, .release);
        var srv: fakehttp.Server = undefined;
        try srv.startWatched(io, &routes, fakehttp.wire("{\"message\":{\"role\":\"assistant\",\"content\":\"native\"},\"done\":true}"), Hooks.onRequest);
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});
        var s = complete(gpa, io, root, "chat", base, "", "test/raw-stop", "{\"role\":\"user\",\"content\":\"say something\"}", FAIL_TOOL, 32, -1);
        defer s.deinit(gpa);
        srv.stop(); // joins the serve thread; countCalls is only safe after it

        // the raw request went out either way; the fallback only without the Stop (the price: one more request)
        try std.testing.expectEqual(@as(usize, 1), srv.countCalls("POST", "/api/generate"));
        try std.testing.expectEqual(@as(usize, if (raise) 0 else 1), srv.countCalls("POST", "/api/chat"));
        try std.testing.expectEqual(!raise, s.ok);
        try std.testing.expectEqualStrings(if (raise) STOPPED else "native", s.content);
    }
}

test "a Stop that lands while a request is out ends the call with that request: no knob verdict or knob-free re-send, no starved-reasoning heal, no retry planned" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    defer quirk_tbl = saved_tbl;
    var turn: HostedTurn = undefined;
    try turn.begin(gpa, io);
    defer turn.end(gpa);
    // The stand-in raises the Stop when its `stop_at`-th request arrives, before it answers: the request was already
    // out, exactly as when a user presses Stop mid-call. Atomics: the serve thread writes, the call's thread reads.
    const Hooks = struct {
        var stop = std.atomic.Value(bool).init(false);
        var arrived = std.atomic.Value(u32).init(0);
        var stop_at: u32 = 1;
        var notes: u32 = 0;
        fn onRequest() void {
            if (arrived.fetchAdd(1, .acq_rel) + 1 == stop_at) stop.store(true, .release);
        }
        fn abort() bool {
            return stop.load(.acquire);
        }
        fn note(text: []const u8) void {
            _ = text;
            notes += 1;
        }
    };
    retry_abort = &Hooks.abort;
    retry_notify = &Hooks.note;

    const root = "zig-llm-midstop-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    // 4xx replies: curl's own --retry (a hosted call's) resends a 5xx or a 408/429 itself, and the counts below are of
    // requests this file made.
    const reject_body = "{\"error\":{\"message\":\"Unrecognized request argument supplied: chat_template_kwargs\",\"type\":\"invalid_request_error\"}}";
    const auth_body = "{\"result\":null,\"success\":false,\"errors\":[{\"code\":10000,\"message\":\"Authentication error\"}],\"messages\":[]}";
    const Case = struct { what: []const u8, entry: enum { complete, chat }, model: []const u8, knob: bool, reply: []const u8, stop_at: u32, posts: usize, ok: bool, notes: u32, spent: u32 };
    const cases = [_]Case{
        // the body rejects the trial knob, but the turn was stopped meanwhile: the knob keeps its trial, nothing is re-sent
        .{ .what = "knob/complete", .entry = .complete, .model = "test/midstop-knob", .knob = true, .reply = std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ reject_body.len, reject_body }), .stop_at = 1, .posts = 1, .ok = false, .notes = 0, .spent = 0 },
        .{ .what = "knob/chat", .entry = .chat, .model = "test/midstop-knob", .knob = true, .reply = std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ reject_body.len, reject_body }), .stop_at = 1, .posts = 1, .ok = false, .notes = 0, .spent = 0 },
        // a starved reply comes back while the Stop lands: no raised call behind it, and the reply stands as sent
        .{ .what = "starved", .entry = .complete, .model = "test/midstop-starved", .knob = false, .reply = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"\",\"reasoning_content\":\"still weighing\"},\"finish_reason\":\"length\"}]}"), .stop_at = 1, .posts = 1, .ok = true, .notes = 0, .spent = 0 },
        // the ladder's first retry is out when the Stop lands: one retry was announced and spent, no second is planned
        .{ .what = "ladder", .entry = .complete, .model = "test/midstop-ladder", .knob = false, .reply = std.fmt.comptimePrint("HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ auth_body.len, auth_body }), .stop_at = 2, .posts = 2, .ok = false, .notes = 1, .spent = 1 },
    };
    for (cases) |c| {
        quirk_tbl = @splat(.{});
        if (c.knob) noteReasons(io, c.model); // seen reasoning: its auxiliary calls carry the first trial knob
        Hooks.stop.store(false, .release);
        Hooks.arrived.store(0, .release);
        Hooks.stop_at = c.stop_at;
        Hooks.notes = 0;
        var srv: fakehttp.Server = undefined;
        try srv.startWatched(io, &.{}, c.reply, Hooks.onRequest);
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        var ok = false;
        var reasoning_kept = false;
        // 2048 tokens: a starved reply's raised call (8x) then fits its deadline at any pace under 30 s (healFits), so
        // only the Stop can be what keeps it from going out
        switch (c.entry) {
            .complete => {
                var s = complete(gpa, io, root, "compact", base, "key-a", c.model, "{\"role\":\"user\",\"content\":\"fold this\"}", "", 2048, -1);
                defer s.deinit(gpa);
                ok = s.ok;
                reasoning_kept = s.ok and s.truncated and std.mem.eql(u8, s.reasoning, "still weighing");
            },
            .chat => {
                const r = chat(gpa, io, root, "compact", base, "key-a", c.model, "fold the turn", "fold this", 2048);
                defer gpa.free(r.content);
                ok = r.ok;
            },
        }
        srv.stop(); // joins the serve thread; request() and countCalls are only safe after it

        const q = quirkFor(io, c.model);
        const posts = srv.countCalls("POST", "/chat/completions");
        const spent = RETRY_MAX - retriesLeft(base, c.model);
        if (posts != c.posts or ok != c.ok or Hooks.notes != c.notes or spent != c.spent or q.reason_off_trial != 0 or q.reason_off != .unknown) {
            std.debug.print("\n{s}: {d} requests (want {d}), ok={} (want {}), {d} retry notes (want {d}), {d} retries spent (want {d}), trial {d} (want 0), knob {s}\n", .{ c.what, posts, c.posts, ok, c.ok, Hooks.notes, c.notes, spent, c.spent, q.reason_off_trial, @tagName(q.reason_off) });
            return error.TestUnexpectedResult;
        }
        if (c.knob) try std.testing.expect(std.mem.indexOf(u8, srv.request(), "chat_template_kwargs") != null); // it DID carry the knob
        if (c.ok) try std.testing.expect(reasoning_kept);
    }
}

test "a key the turn hands on (a cast's) is the re-resolved one while the turn is armed, and nothing after it" {
    const gpa = std.testing.allocator;
    armRetries();
    defer disarmRetries();
    const base = "https://api.cloudflare.com/client/v4/accounts/abc/ai/v1";
    try std.testing.expect(swappedKey(gpa, base, "tok-old") == null); // nothing re-resolved yet: send what is held
    rememberKey(gpa, base, "tok-old", "tok-new");
    const k = swappedKey(gpa, base ++ "/", "tok-old") orelse return error.SwapNotFound; // the slash does not matter
    defer freeKey(gpa, k);
    try std.testing.expectEqualStrings("tok-new", k);
    try std.testing.expect(swappedKey(gpa, base, "tok-other") == null); // another role's key is never handed this one
    try std.testing.expect(swappedKey(gpa, "https://api.openai.com/v1", "tok-old") == null); // nor another endpoint's
    disarmRetries();
    try std.testing.expect(swappedKey(gpa, base, "tok-old") == null); // the turn is over: nothing outlives it
}

test "a credential re-resolved after a 401 serves the rest of the turn: later calls send it, streamed or not, and pay no 401 and no re-resolve" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    var turn: HostedTurn = undefined;
    try turn.begin(gpa, io);
    defer turn.end(gpa);
    // The engine's re-resolve stands in for Cloudflare's OAuth: once the token has rotated, the turn's key resolves to
    // the new one. Counted on the call's own thread, like the retry notes.
    const Hooks = struct {
        var rotated: bool = false;
        var rekeys: u32 = 0;
        var auth_notes: u32 = 0;
        fn rekey(a: std.mem.Allocator, base_url: []const u8, key: []const u8) ?[]const u8 {
            _ = base_url;
            rekeys += 1;
            if (!rotated or !std.mem.eql(u8, key, "key-old")) return null;
            return a.dupe(u8, "key-new") catch null;
        }
        fn note(text: []const u8) void {
            if (std.mem.indexOf(u8, text, "HTTP 401") != null) auth_notes += 1;
        }
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    Hooks.rotated = false;
    Hooks.rekeys = 0;
    Hooks.auth_notes = 0;
    retry_rekey = &Hooks.rekey;
    retry_notify = &Hooks.note;

    const root = "zig-llm-keyswap-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    // Cloudflare's 401 for an expired access token, and a stand-in that tells the two keys apart by the header curl sent.
    const auth_body = "{\"result\":null,\"success\":false,\"errors\":[{\"code\":10000,\"message\":\"Authentication error\"}],\"messages\":[]}";
    const R_BEFORE = 0;
    const R_OLD = 1;
    const R_STREAM = 2;
    const R_NEW = 3;
    const routes = [_]fakehttp.Route{
        // before the rotation the turn's key is good (once: the first call)
        .{ .method = "POST", .path = "/chat/completions", .reply = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"before\"}}]}"), .times = 1, .has = &.{"Authorization: Bearer key-old"} },
        // after it, every request carrying it is refused - a streamed one too, silently: a 401 envelope is no SSE line
        .{ .method = "POST", .path = "/chat/completions", .reply = std.fmt.comptimePrint("HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ auth_body.len, auth_body }), .has = &.{"Authorization: Bearer key-old"} },
        .{ .method = "POST", .path = "/chat/completions", .reply = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"streamed\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"), .has = &.{ "Authorization: Bearer key-new", "\"stream\":true" } },
        .{ .method = "POST", .path = "/chat/completions", .reply = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"after\"}}]}"), .has = &.{"Authorization: Bearer key-new"} },
    };
    var srv: fakehttp.Server = undefined;
    try srv.startRouted(io, &routes, fakehttp.wire("{\"error\":{\"message\":\"no route took this request\"}}"));
    var srv_up = true;
    defer if (srv_up) srv.stop();
    var ub: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
    const m = "test/keyswap";
    const msgs = "{\"role\":\"user\",\"content\":\"next step\"}";

    const Want = struct { content: []const u8, rekeys: u32, auth_notes: u32 };
    const Call = struct {
        fn blocking(io_: std.Io, base_: []const u8, want: Want) !void {
            var s = complete(std.testing.allocator, io_, "zig-llm-keyswap-tmp", "chat", base_, "key-old", m, msgs, "", 64, -1);
            defer s.deinit(std.testing.allocator);
            try expectCall(s, want);
        }
        fn streamed(io_: std.Io, base_: []const u8, want: Want) !void {
            var ctx: u8 = 0;
            var s = completeStream(std.testing.allocator, io_, "zig-llm-keyswap-tmp", "chat", base_, "key-old", m, msgs, "", 64, -1, &ctx, Hooks.onDelta, null);
            defer s.deinit(std.testing.allocator);
            try expectCall(s, want);
        }
        fn expectCall(s: Step, want: Want) !void {
            if (!s.ok or !std.mem.eql(u8, s.content, want.content) or Hooks.rekeys != want.rekeys or Hooks.auth_notes != want.auth_notes) {
                std.debug.print("\ngot ok={} \"{s}\" after {d} re-resolves and {d} announced 401s; want \"{s}\", {d}, {d}\n", .{ s.ok, s.content, Hooks.rekeys, Hooks.auth_notes, want.content, want.rekeys, want.auth_notes });
                return error.TestUnexpectedResult;
            }
        }
    };
    // 1. the turn's key is good
    try Call.blocking(io, base, .{ .content = "before", .rekeys = 0, .auth_notes = 0 });
    Hooks.rotated = true;
    // 2. it expired: one 401, one re-resolve, and the retry with the fresh key lands - what every call used to pay
    try Call.blocking(io, base, .{ .content = "after", .rekeys = 1, .auth_notes = 1 });
    // 3. a later blocking call of the same turn sends the fresh key at once: no 401, no re-resolve
    try Call.blocking(io, base, .{ .content = "after", .rekeys = 1, .auth_notes = 1 });
    // 4. and a streamed one STREAMS on it, instead of a silent 401 and a blocking fallback that pays one more
    try Call.streamed(io, base, .{ .content = "streamed", .rekeys = 1, .auth_notes = 1 });
    // THE PRICE OF FORGETTING IT: a new turn on this thread (arm) starts from the caller's key, so its first call pays
    // the 401 and the re-resolve once more - the cost every call of the old turn paid - and its next one does not.
    disarmRetries();
    armRetries();
    try Call.blocking(io, base, .{ .content = "after", .rekeys = 2, .auth_notes = 2 });
    try Call.blocking(io, base, .{ .content = "after", .rekeys = 2, .auth_notes = 2 });
    srv.stop(); // joins the serve thread; the route counts are final after it
    srv_up = false;

    // From the stand-in's side: the old key was refused once per turn, the streamed call streamed, and every other
    // request after the rotation carried the fresh key.
    try std.testing.expectEqual(@as(u32, 1), srv.used[R_BEFORE]);
    try std.testing.expectEqual(@as(u32, 2), srv.used[R_OLD]);
    try std.testing.expectEqual(@as(u32, 1), srv.used[R_STREAM]);
    try std.testing.expectEqual(@as(u32, 4), srv.used[R_NEW]);
    try std.testing.expectEqual(@as(usize, 8), srv.countCalls("POST", "/chat/completions"));
}

test "an armed reasoning-effort dial rides complete(), chat() and a streamed call to a hosted model seen reasoning, tools or none, never stacked on a reasoning-off knob, and unarmed each sends the body it sent before the dial existed" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    const saved_dial = effort_dial;
    const saved_refused = effort_refused;
    const saved_next = effort_refused_next;
    const saved_once = think_off_once;
    defer {
        quirk_tbl = saved_tbl;
        effort_dial = saved_dial;
        effort_refused = saved_refused;
        effort_refused_next = saved_next;
        think_off_once = saved_once;
    }
    quirk_tbl = @splat(.{});
    effort_refused = @splat(0);
    effort_refused_next = 0;
    var turn: HostedTurn = undefined;
    try turn.begin(gpa, io);
    defer turn.end(gpa);
    const Probe = struct {
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };

    const root = "zig-llm-effortbody-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const m = "test/effort-body";
    noteReasons(io, m); // seen reasoning: the one model state the dial needs
    const msgs = "{\"role\":\"user\",\"content\":\"next step\"}";
    const tools = "{\"type\":\"function\",\"function\":{\"name\":\"probe\",\"description\":\"d\",\"parameters\":{\"type\":\"object\",\"properties\":{}}}}";
    // The stand-in tells the bodies apart (fakehttp.Route.has): a call carrying the reasoning-off knob (with the dial
    // stacked on it, which must never happen, or alone; streamed or not), and a streamed and a blocking one, each with
    // the dial at `max` or without it.
    const sse = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"streamed\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n");
    const answered = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"}}]}");
    const R_STACKED = 0;
    const R_STREAM_KNOB = 1;
    const R_KNOB = 2;
    const R_STREAM_DIAL = 3;
    const R_STREAM = 4;
    const R_DIAL = 5;
    const routes = [_]fakehttp.Route{
        .{ .method = "POST", .path = "/chat/completions", .reply = answered, .has = &.{ "chat_template_kwargs", "\"reasoning_effort\"" } },
        .{ .method = "POST", .path = "/chat/completions", .reply = sse, .has = &.{ "\"stream\":true", "chat_template_kwargs" } },
        .{ .method = "POST", .path = "/chat/completions", .reply = answered, .has = &.{"chat_template_kwargs"} },
        .{ .method = "POST", .path = "/chat/completions", .reply = sse, .has = &.{ "\"stream\":true", "\"reasoning_effort\":\"max\"" } },
        .{ .method = "POST", .path = "/chat/completions", .reply = sse, .has = &.{"\"stream\":true"} },
        .{ .method = "POST", .path = "/chat/completions", .reply = answered, .has = &.{"\"reasoning_effort\":\"max\""} },
    };
    // complete()'s request as it was before the dial, byte for byte, and the same request with it: the one place the
    // dial may show is between the last fragment and max_tokens
    const before = "{\"model\":\"" ++ m ++ "\",\"messages\":[" ++ msgs ++ "],\"max_tokens\":64}";
    const with_dial = "{\"model\":\"" ++ m ++ "\",\"messages\":[" ++ msgs ++ "],\"reasoning_effort\":\"max\",\"max_tokens\":64}";
    for ([_]ReasoningEffort{ .off, .max }) |dial| {
        const prev = armReasoningEffort(dial);
        defer restoreReasoningEffort(prev);
        const armed = dial != .off;
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"}}]}"));
        var srv_up = true;
        defer if (srv_up) srv.stop();
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        var s1 = complete(gpa, io, root, "chat", base, "key-a", m, msgs, "", 64, -1); // the request the stand-in keeps whole
        defer s1.deinit(gpa);
        const r2 = chat(gpa, io, root, "plan", base, "key-a", m, "plan this", "next step", 64);
        defer gpa.free(r2.content);
        var ctx: u8 = 0;
        var s3 = completeStream(gpa, io, root, "chat", base, "key-a", m, msgs, "", 64, -1, &ctx, Probe.onDelta, null);
        defer s3.deinit(gpa);
        // an auxiliary call carries the reasoning-off knob (on trial the first time, learned from its silent reply after)
        var s4 = complete(gpa, io, root, "compact", base, "key-a", m, msgs, "", 64, -1);
        defer s4.deinit(gpa);
        // ...through chat() as well (chatTemp builds its own body), and on a streamed answer the engine asked to have
        // silenced (think_off_once, the continuation after a cut reply: streamAttempt builds its own body too)
        const r5 = chat(gpa, io, root, "compact", base, "key-a", m, "fold this", "next step", 64);
        defer gpa.free(r5.content);
        think_off_once = true;
        var s6 = completeStream(gpa, io, root, "chat", base, "key-a", m, msgs, "", 64, -1, &ctx, Probe.onDelta, null);
        defer s6.deinit(gpa);
        // the body shapes with a tools array, blocking and streamed
        var s7 = complete(gpa, io, root, "chat", base, "key-a", m, msgs, tools, 64, -1);
        defer s7.deinit(gpa);
        var s8 = completeStream(gpa, io, root, "chat", base, "key-a", m, msgs, tools, 64, -1, &ctx, Probe.onDelta, null);
        defer s8.deinit(gpa);
        srv.stop(); // joins the serve thread; request() and the route counts are only safe after it
        srv_up = false;

        try std.testing.expectEqualStrings("answered", s1.content);
        try std.testing.expectEqualStrings("answered", r2.content);
        try std.testing.expectEqualStrings("streamed", s3.content);
        try std.testing.expectEqualStrings("answered", s4.content);
        try std.testing.expectEqualStrings("answered", r5.content);
        try std.testing.expectEqualStrings("streamed", s6.content);
        try std.testing.expectEqualStrings("answered", s7.content);
        try std.testing.expectEqualStrings("streamed", s8.content);
        try std.testing.expect(!think_off_once); // spent by the one call it was for
        // one request per call, each carrying the dial exactly when it is armed - and the knob's calls only their knob
        try std.testing.expectEqual(@as(usize, 8), srv.countCalls("POST", "/chat/completions"));
        if (srv.used[R_STACKED] != 0 or srv.used[R_STREAM_KNOB] != 1 or srv.used[R_KNOB] != 2 or srv.used[R_STREAM_DIAL] != @as(u32, if (armed) 2 else 0) or srv.used[R_STREAM] != @as(u32, if (armed) 0 else 2) or srv.used[R_DIAL] != @as(u32, if (armed) 3 else 0)) {
            std.debug.print("\ndial {s}: knob with the dial {d}, streamed knob alone {d}, knob alone {d}, streamed with the dial {d}, streamed without {d}, blocking with it {d}\n", .{ @tagName(dial), srv.used[R_STACKED], srv.used[R_STREAM_KNOB], srv.used[R_KNOB], srv.used[R_STREAM_DIAL], srv.used[R_STREAM], srv.used[R_DIAL] });
            return error.TestUnexpectedResult;
        }
        // the stand-in keeps the head's lines without their line feeds, then the body, which opens with the model
        const req = srv.request();
        const at = std.mem.indexOf(u8, req, "{\"model\":") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(if (armed) with_dial else before, req[at..]);
    }
}

test "a provider that refuses the reasoning-effort dial costs one request without it, then the model goes without it for the process; a knob-blind failure, an unparsable body, a re-send refused too, or a Stop buys nothing more" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    const saved_dial = effort_dial;
    const saved_refused = effort_refused;
    const saved_next = effort_refused_next;
    defer {
        quirk_tbl = saved_tbl;
        effort_dial = saved_dial;
        effort_refused = saved_refused;
        effort_refused_next = saved_next;
    }
    // A hosted call, the probe at a stand-in of its own (HostedTurn), on an UNARMED thread: no reply below is one its
    // transient ladder retries, and curl's own --retry resends neither a 401 nor a 400, so every request the stand-in
    // counts is one this file made. The stand-in raises the Stop as the first request arrives, when a case asks.
    var turn: HostedTurn = undefined;
    try turn.begin(gpa, io);
    defer turn.end(gpa);
    disarmRetries();
    const Hooks = struct {
        var stop = std.atomic.Value(bool).init(false);
        var raise = std.atomic.Value(bool).init(false);
        fn onRequest() void {
            if (raise.load(.acquire)) stop.store(true, .release);
        }
        fn abort() bool {
            return stop.load(.acquire);
        }
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };
    retry_abort = &Hooks.abort;

    const root = "zig-llm-effortrefuse-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const Http = struct {
        fn reply(comptime status: []const u8, comptime body: []const u8) []const u8 {
            return std.fmt.comptimePrint("HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ status, body.len, body });
        }
    };
    const refuse = Http.reply("400 Bad Request", "{\"error\":{\"message\":\"Unrecognized request argument supplied: reasoning_effort\",\"type\":\"invalid_request_error\"}}");
    const refuse_too = Http.reply("400 Bad Request", "{\"error\":{\"message\":\"model is not served on this route\",\"type\":\"invalid_request_error\"}}");
    const auth = Http.reply("401 Unauthorized", "{\"result\":null,\"success\":false,\"errors\":[{\"code\":10000,\"message\":\"Authentication error\"}],\"messages\":[]}");
    const unparsable = Http.reply("400 Bad Request", "{\"error\":{\"message\":\"Failed to parse the request body as JSON\"}}");
    const answered = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"}}]}");
    const sse = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"streamed\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n");
    const Entry = enum { complete, chat, stream };
    const Case = struct { what: []const u8, entry: Entry, dial_reply: []const u8, bare_reply: []const u8, stop: bool = false, posts: usize, ok: bool, refused: bool };
    const cases = [_]Case{
        // refused, and the request without it answered: two requests, the second without it, and the model is noted
        .{ .what = "refused/complete", .entry = .complete, .dial_reply = refuse, .bare_reply = answered, .posts = 2, .ok = true, .refused = true },
        .{ .what = "refused/chat", .entry = .chat, .dial_reply = refuse, .bare_reply = answered, .posts = 2, .ok = true, .refused = true },
        // a refused stream says nothing a tail can read: it falls back to complete(), which finds the refusal out
        .{ .what = "refused/stream", .entry = .stream, .dial_reply = refuse, .bare_reply = answered, .posts = 3, .ok = true, .refused = true },
        // the request without it is refused as well: the dial was not the difference, so nothing is noted
        .{ .what = "re-send refused too", .entry = .complete, .dial_reply = refuse, .bare_reply = refuse_too, .posts = 2, .ok = false, .refused = false },
        // a failure that never reached the point where a provider weighs a parameter buys no re-send
        .{ .what = "401/complete", .entry = .complete, .dial_reply = auth, .bare_reply = answered, .posts = 1, .ok = false, .refused = false },
        .{ .what = "401/chat", .entry = .chat, .dial_reply = auth, .bare_reply = answered, .posts = 1, .ok = false, .refused = false },
        // nor does a body the provider could not parse at all
        .{ .what = "unparsable body", .entry = .complete, .dial_reply = unparsable, .bare_reply = answered, .posts = 1, .ok = false, .refused = false },
        // refused while the turn was being stopped: the failure stands, nothing more goes out
        .{ .what = "Stop/complete", .entry = .complete, .dial_reply = refuse, .bare_reply = answered, .stop = true, .posts = 1, .ok = false, .refused = false },
        .{ .what = "Stop/chat", .entry = .chat, .dial_reply = refuse, .bare_reply = answered, .stop = true, .posts = 1, .ok = false, .refused = false },
    };
    const m = "test/effort-refuse";
    const msgs = "{\"role\":\"user\",\"content\":\"next step\"}";
    const prev = armReasoningEffort(.high);
    defer restoreReasoningEffort(prev);
    const Call = struct {
        /// One call by `entry` on the dial's model; true when it came back answered.
        fn run(io_: std.Io, entry: Entry, base: []const u8) bool {
            const a = std.testing.allocator;
            switch (entry) {
                .complete => {
                    var s = complete(a, io_, root, "chat", base, "key-a", m, msgs, "", 64, -1);
                    defer s.deinit(a);
                    return s.ok;
                },
                .chat => {
                    const r = chat(a, io_, root, "plan", base, "key-a", m, "plan this", "next step", 64);
                    defer a.free(r.content);
                    return r.ok;
                },
                .stream => {
                    var ctx: u8 = 0;
                    var s = completeStream(a, io_, root, "chat", base, "key-a", m, msgs, "", 64, -1, &ctx, Hooks.onDelta, null);
                    defer s.deinit(a);
                    return s.ok and s.content.len > 0;
                },
            }
        }
    };
    for (cases) |c| {
        quirk_tbl = @splat(.{});
        effort_refused = @splat(0);
        effort_refused_next = 0;
        noteReasons(io, m); // seen reasoning: its answer-side calls carry the dial
        // route 0 answers every body that carries the dial; route 1 a stream without it (the later streamed call)
        const routes = [_]fakehttp.Route{
            .{ .method = "POST", .path = "/chat/completions", .reply = c.dial_reply, .has = &.{"\"reasoning_effort\":\"high\""} },
            .{ .method = "POST", .path = "/chat/completions", .reply = sse, .has = &.{"\"stream\":true"} },
        };
        // ---- the call the provider refuses ----
        Hooks.stop.store(false, .release);
        Hooks.raise.store(c.stop, .release);
        var srv: fakehttp.Server = undefined;
        try srv.startWatched(io, &routes, c.bare_reply, Hooks.onRequest);
        var ub: [64]u8 = undefined;
        const ok = Call.run(io, c.entry, try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port}));
        srv.stop(); // joins the serve thread; the counts are final after it
        Hooks.raise.store(false, .release);
        Hooks.stop.store(false, .release);
        const posts = srv.countCalls("POST", "/chat/completions");
        // every request after the first went WITHOUT the dial: the first is the only one route 0 answered
        const dial_sent = srv.used[0];
        const refused = effortRefused(io, m);
        const q = quirkFor(io, m);
        if (posts != c.posts or ok != c.ok or dial_sent != (if (c.entry == .stream and c.posts == 3) @as(u32, 2) else @as(u32, 1)) or refused != c.refused) {
            std.debug.print("\n{s}: {d} requests (want {d}), {d} with the dial, ok={} (want {}), refused={} (want {})\n", .{ c.what, posts, c.posts, dial_sent, ok, c.ok, refused, c.refused });
            return error.TestUnexpectedResult;
        }
        // the dial is no knob: whatever the provider said about it, the reasoning-off trial did not move
        try std.testing.expect(q.reason_off == .unknown and q.reason_off_trial == 0);
        // ---- a later call on the same model, unstopped, at a stand-in of its own: the refusal is the model's ----
        var srv2: fakehttp.Server = undefined;
        try srv2.startRouted(io, &routes, answered);
        var ub2: [64]u8 = undefined;
        _ = Call.run(io, c.entry, try std.fmt.bufPrint(&ub2, "http://127.1:{d}/v1", .{srv2.port}));
        srv2.stop();
        const later_dial = srv2.used[0];
        const later_posts = srv2.countCalls("POST", "/chat/completions");
        // noted: one request, no dial; not noted: the later call carries the dial again
        if (later_dial != @intFromBool(!c.refused) or (c.refused and later_posts != 1)) {
            std.debug.print("\n{s}, the later call: {d} requests, {d} with the dial (want {d})\n", .{ c.what, later_posts, later_dial, @intFromBool(!c.refused) });
            return error.TestUnexpectedResult;
        }
    }
}

test "on a turn's armed retry ladder the dial comes off at whichever attempt the provider first refuses it; a provider hiccup or an unparsable body never takes it off, and the heal and the ladder send what was sent last" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    const saved_dial = effort_dial;
    const saved_refused = effort_refused;
    const saved_next = effort_refused_next;
    defer {
        quirk_tbl = saved_tbl;
        effort_dial = saved_dial;
        effort_refused = saved_refused;
        effort_refused_next = saved_next;
    }
    // A hosted call (the probe at a stand-in of its own) on an ARMED thread, as every chat turn's is: the ladder retries
    // any failure on the turn's budget, its waits cost nothing here (HostedTurn) and no re-resolve is offered. curl's
    // own --retry resends neither a 401, a 400 nor a 200, so every request the stand-in counts is one this file made.
    // The stand-in raises the Stop as a case's `stop_at`-th request arrives.
    var turn: HostedTurn = undefined;
    try turn.begin(gpa, io);
    defer turn.end(gpa); // restores retry_abort too
    const Hooks = struct {
        var stop = std.atomic.Value(bool).init(false);
        var seen = std.atomic.Value(u32).init(0);
        var stop_at = std.atomic.Value(u32).init(0);
        fn onRequest() void {
            const n = seen.fetchAdd(1, .acq_rel) + 1;
            const at = stop_at.load(.acquire);
            if (at != 0 and n >= at) stop.store(true, .release);
        }
        fn abort() bool {
            return stop.load(.acquire);
        }
    };
    retry_abort = &Hooks.abort;

    const root = "zig-llm-effortladder-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const Http = struct {
        fn reply(comptime status: []const u8, comptime body: []const u8) []const u8 {
            return std.fmt.comptimePrint("HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ status, body.len, body });
        }
    };
    const refuse = Http.reply("400 Bad Request", "{\"error\":{\"message\":\"Unrecognized request argument supplied: reasoning_effort\",\"type\":\"invalid_request_error\"}}");
    // Google's unknown-field wording, which isMalformedBodyError's "invalid json" also matches
    const unknown_name = Http.reply("400 Bad Request", "{\"error\":{\"code\":400,\"message\":\"Invalid JSON payload received. Unknown name \\\"reasoning_effort\\\": Cannot find field.\",\"status\":\"INVALID_ARGUMENT\"}}");
    const auth = Http.reply("401 Unauthorized", "{\"result\":null,\"success\":false,\"errors\":[{\"code\":10000,\"message\":\"Authentication error\"}],\"messages\":[]}");
    const unparsable = Http.reply("400 Bad Request", "{\"error\":{\"message\":\"Failed to parse the request body as JSON: messages[1]: expected `,` or `}`\"}}");
    // the provider hiccups this module already retries (isTransientLlmError), each an HTTP 200
    const no_choices = fakehttp.wire("{\"choices\":[]}");
    const torn = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"half an ans");
    const busy = fakehttp.wire("{\"success\":false,\"errors\":[{\"code\":3040,\"message\":\"Too many requests\"}]}");
    const answered = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"}}]}");
    const dial = "\"reasoning_effort\":\"high\"";
    const P = "/chat/completions";
    const intact = "{\"role\":\"user\",\"content\":\"next step\"}";
    // a conversation whose last turn was serialized broken: the heal keeps the turn before it (safeMessagePrefix)
    const corrupt = intact ++ ",{\"role\":\"assistant\",\"content\":\"cut off";
    // `used`: how often each of the case's routes answered; a request no route takes gets `answered`
    const Case = struct { what: []const u8, routes: []const fakehttp.Route, msgs: []const u8 = intact, stop_at: u32 = 0, posts: usize, used: []const u32, ok: bool, refused: bool };
    const cases = [_]Case{
        // a 401 first (a token that expired mid-turn) is knob-blind and buys nothing, so the ladder's retry is the
        // first request the provider weighs the dial on: it refuses it, the re-send without it lands, the model is noted
        .{ .what = "401, then refused", .routes = &.{
            .{ .method = "POST", .path = P, .reply = auth, .times = 1 },
            .{ .method = "POST", .path = P, .reply = refuse, .has = &.{dial} },
        }, .posts = 3, .used = &.{ 1, 1 }, .ok = true, .refused = true },
        // refused, and the re-send without it fails (a 401): nothing noted, and the ladder retries the body it sent
        // LAST, without the dial - not the refused one
        .{ .what = "refused, the re-send 401", .routes = &.{
            .{ .method = "POST", .path = P, .reply = refuse, .has = &.{dial} },
            .{ .method = "POST", .path = P, .reply = auth, .times = 1 },
        }, .posts = 3, .used = &.{ 1, 1 }, .ok = true, .refused = false },
        // a hiccup on a dial call is retried with the dial, as with the dial off: never taken off, never noted
        .{ .what = "200 with no choices", .routes = &.{
            .{ .method = "POST", .path = P, .reply = no_choices, .times = 1 },
            .{ .method = "POST", .path = P, .reply = answered, .has = &.{dial} },
        }, .posts = 2, .used = &.{ 1, 1 }, .ok = true, .refused = false },
        .{ .what = "a torn 200", .routes = &.{
            .{ .method = "POST", .path = P, .reply = torn, .times = 1 },
            .{ .method = "POST", .path = P, .reply = answered, .has = &.{dial} },
        }, .posts = 2, .used = &.{ 1, 1 }, .ok = true, .refused = false },
        .{ .what = "a 200 envelope, too many requests", .routes = &.{
            .{ .method = "POST", .path = P, .reply = busy, .times = 1 },
            .{ .method = "POST", .path = P, .reply = answered, .has = &.{dial} },
        }, .posts = 2, .used = &.{ 1, 1 }, .ok = true, .refused = false },
        // a rejection that names the dial is one, though its wording reads as a broken body
        .{ .what = "Invalid JSON payload, unknown name reasoning_effort", .routes = &.{
            .{ .method = "POST", .path = P, .reply = unknown_name, .has = &.{dial} },
        }, .posts = 2, .used = &.{1}, .ok = true, .refused = true },
        // refused, then the body without it is unparsable: the heal drops the broken turn from THAT body, dial off
        .{ .what = "refused, the re-send unparsable", .msgs = corrupt, .routes = &.{
            .{ .method = "POST", .path = P, .reply = refuse, .has = &.{dial} },
            .{ .method = "POST", .path = P, .reply = unparsable, .times = 1 },
        }, .posts = 3, .used = &.{ 1, 1 }, .ok = true, .refused = false },
        // unparsable with the dial on: no re-send, and the heal keeps the dial
        .{ .what = "unparsable", .msgs = corrupt, .routes = &.{
            .{ .method = "POST", .path = P, .reply = unparsable, .times = 1 },
            .{ .method = "POST", .path = P, .reply = answered, .has = &.{dial} },
        }, .posts = 2, .used = &.{ 1, 1 }, .ok = true, .refused = false },
        // the Stop lands as the ladder's retry goes out and the provider refuses the dial on it: nothing more is sent
        .{ .what = "a Stop as the retry goes out", .stop_at = 2, .routes = &.{
            .{ .method = "POST", .path = P, .reply = auth, .times = 1 },
            .{ .method = "POST", .path = P, .reply = refuse, .has = &.{dial} },
        }, .posts = 2, .used = &.{ 1, 1 }, .ok = false, .refused = false },
    };
    const m = "test/effort-ladder";
    const prev = armReasoningEffort(.high);
    defer restoreReasoningEffort(prev);
    for (cases) |c| {
        quirk_tbl = @splat(.{});
        effort_refused = @splat(0);
        effort_refused_next = 0;
        noteReasons(io, m); // seen reasoning: the answer's calls carry the dial
        armRetries(); // a turn's whole budget
        Hooks.stop.store(false, .release);
        Hooks.seen.store(0, .release);
        Hooks.stop_at.store(c.stop_at, .release);
        var srv: fakehttp.Server = undefined;
        try srv.startWatched(io, c.routes, answered, Hooks.onRequest);
        var srv_up = true;
        defer if (srv_up) srv.stop();
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        var s = complete(gpa, io, root, "chat", base, "key-a", m, c.msgs, "", 64, -1);
        defer s.deinit(gpa);
        srv.stop(); // joins the serve thread; the counts are final after it
        srv_up = false;
        Hooks.stop_at.store(0, .release);
        Hooks.stop.store(false, .release);
        const posts = srv.countCalls("POST", "/chat/completions");
        const refused = effortRefused(io, m);
        const used_ok = for (c.used, 0..) |u, i| {
            if (srv.used[i] != u) break false;
        } else true;
        if (posts != c.posts or s.ok != c.ok or !used_ok or refused != c.refused) {
            std.debug.print("\n{s}: {d} requests (want {d}), ok={} (want {}), refused={} (want {}), routes used", .{ c.what, posts, c.posts, s.ok, c.ok, refused, c.refused });
            for (c.used, 0..) |u, i| std.debug.print(" {d} (want {d})", .{ srv.used[i], u });
            std.debug.print("\n", .{});
            return error.TestUnexpectedResult;
        }
        // the dial is no knob: whatever the provider said about it, the reasoning-off trial did not move
        const q = quirkFor(io, m);
        try std.testing.expect(q.reason_off == .unknown and q.reason_off_trial == 0);
    }
}

test "a streamed call the engine asked to have silenced keeps its reasoning-off knob on the blocking fallback, and the dial never takes the knob's place" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const saved_tbl = quirk_tbl;
    const saved_dial = effort_dial;
    const saved_refused = effort_refused;
    const saved_next = effort_refused_next;
    const saved_once = think_off_once;
    defer {
        quirk_tbl = saved_tbl;
        effort_dial = saved_dial;
        effort_refused = saved_refused;
        effort_refused_next = saved_next;
        think_off_once = saved_once;
    }
    quirk_tbl = @splat(.{});
    effort_refused = @splat(0);
    effort_refused_next = 0;
    var turn: HostedTurn = undefined;
    try turn.begin(gpa, io);
    defer turn.end(gpa);
    const Probe = struct {
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };

    const root = "zig-llm-effortonce-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const m = "test/effort-once";
    noteReasons(io, m);
    // a learned knob: the `template` trial confirmed by a silent reply
    observeReasonOff(io, m, reasonOffFor(io, "compact", m), true, 0);
    try std.testing.expect(quirkFor(io, m).reason_off == .template);
    const msgs = "{\"role\":\"user\",\"content\":\"continue\"}";
    const no_stream = "{\"error\":{\"message\":\"streaming is not available on this route\"}}";
    const answered = fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"answered\"}}]}");
    const R_STREAM = 0;
    const R_STACKED = 1;
    const R_KNOB = 2;
    const R_DIAL = 3;
    // every stream is refused (no SSE line, so the call falls back to complete()); the blocking bodies are told apart
    const routes = [_]fakehttp.Route{
        .{ .method = "POST", .path = "/chat/completions", .reply = std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ no_stream.len, no_stream }), .has = &.{"\"stream\":true"} },
        .{ .method = "POST", .path = "/chat/completions", .reply = answered, .has = &.{ "chat_template_kwargs", "\"reasoning_effort\"" } },
        .{ .method = "POST", .path = "/chat/completions", .reply = answered, .has = &.{"chat_template_kwargs"} },
        .{ .method = "POST", .path = "/chat/completions", .reply = answered, .has = &.{"\"reasoning_effort\":\"max\""} },
    };
    const prev = armReasoningEffort(.max);
    defer restoreReasoningEffort(prev);
    // silenced (the continuation after a cut reply), then an ordinary answer: the fallback carries what the stream did
    for ([_]bool{ true, false }) |once| {
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, answered);
        var srv_up = true;
        defer if (srv_up) srv.stop();
        var ub: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1", .{srv.port});
        think_off_once = once;
        var ctx: u8 = 0;
        var s = completeStream(gpa, io, root, "chat", base, "key-a", m, msgs, "", 64, -1, &ctx, Probe.onDelta, null);
        defer s.deinit(gpa);
        srv.stop();
        srv_up = false;
        try std.testing.expect(s.ok);
        try std.testing.expectEqualStrings("answered", s.content);
        try std.testing.expect(!think_off_once); // spent, by the call it was for
        if (srv.countCalls("POST", "/chat/completions") != 2 or srv.used[R_STREAM] != 1 or srv.used[R_STACKED] != 0 or srv.used[R_KNOB] != @intFromBool(once) or srv.used[R_DIAL] != @intFromBool(!once)) {
            std.debug.print("\nsilenced={}: {d} requests, streams {d}, knob with the dial {d}, fallback with the knob {d}, fallback with the dial {d}\n", .{ once, srv.countCalls("POST", "/chat/completions"), srv.used[R_STREAM], srv.used[R_STACKED], srv.used[R_KNOB], srv.used[R_DIAL] });
            return error.TestUnexpectedResult;
        }
    }
}

test "the scratch sweeps know a call's own body from the copy a replay starts from" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Supervisor.sweepKeyScratch removes what isCallBodyName names once its process is gone, and cleanCastMeta
    // leaves it alone while its call may run: every name callPath gives a body or a sink must be one...
    const Kind = struct { kind: []const u8, ext: []const u8 };
    inline for (.{ Kind{ .kind = POST_BODY, .ext = ".json" }, Kind{ .kind = STREAM_BODY, .ext = ".json" }, Kind{ .kind = STREAM_SINK, .ext = ".sse" } }) |k| {
        for ([_][]const u8{ "etl", "memverify", "qa-lane", "" }) |tag| {
            const own = try callPath(gpa, io, "some/dir", k.kind, tag, k.ext);
            defer gpa.free(own);
            const last = try lastPath(gpa, "some/dir", k.kind, tag, k.ext);
            defer gpa.free(last);
            if (!isCallBodyName(std.fs.path.basename(own)) or isKeyCfgName(std.fs.path.basename(own))) {
                std.debug.print("\nnot known as a call's own body: {s}\n", .{own});
                return error.CallBodyNameUnknown;
            }
            // ...and the tag's copy, which no call owns, never is
            if (isCallBodyName(std.fs.path.basename(last))) {
                std.debug.print("\na replay copy taken for a call's own body: {s}\n", .{last});
                return error.ReplayCopyTakenForACallsBody;
            }
        }
    }
    // a config is the key sweep's alone, and neither a transport's other files nor a near miss is a call's own body
    for ([_][]const u8{ ".curlcfg-etl-0123456789abcdef", ".streamcfg-chat-0123456789abcdef", ".streamreq-chat.json", ".stream-chat.sse", ".llmreq.json", ".llmreq-etl-0123456789ABCDEF.json", ".llmreq-etl-0123456789abcde.json", ".llmreq-etl_0123456789abcdef.json", ".llmreq-etl-0123456789abcdef.json.tmp", ".malformed-body-chat" }) |name| {
        try std.testing.expect(!isCallBodyName(name));
    }
    // two calls with one dir and tag never share a body
    const a = try callPath(gpa, io, "d", POST_BODY, "etl", ".json");
    defer gpa.free(a);
    const b = try callPath(gpa, io, "d", POST_BODY, "etl", ".json");
    defer gpa.free(b);
    try std.testing.expect(!std.mem.eql(u8, a, b));
}

test "a call in a chat build dir survives a cast there being stopped or pruned before its curl starts: its key and its own body still reach the wire, posted or streamed" {
    // A chat build dir is not the cast's alone. The conversation's own turns call memverify, rerank and plan there,
    // and a sub-chat's cast runs a worker beside the parent's, while a stop (Supervisor.remove) or retention
    // (pruneOldRuns) strips a cast's bookkeeping and scratch from the same dir (cleanCastMeta). What such a call hands
    // curl must outlast that until curl has read it: a body deleted first exits curl 26, as a key config did while the
    // key still rode in a file. Here the retirement runs at the one moment it can hurt, with the call's scratch on disk
    // and its curl not yet started, and each call dials a stand-in of its own, so what that stand-in received is what
    // its curl read.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    const sv = @import("control/supervisor.zig");

    const root = "zig-llm-castretire-tmp";
    const cast = root ++ "/u7/_chat/builds/c8ef12e62"; // where castSwarm spawns a conversation's casts
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const Retirement = enum { stop, retention };
    const Retire = struct {
        var sup: *sv.Supervisor = undefined;
        var io_: std.Io = undefined;
        var how: Retirement = .stop;
        var fired: u32 = 0;
        var pruned: usize = 0;
        var stripped = false; // the cast's bookkeeping was gone before the call's curl started
        const cast_id = "5b8e0f3a2c7d4e19";
        fn run() void {
            fired += 1;
            switch (how) {
                .stop => sup.remove(cast_id) catch unreachable,
                .retention => pruned = sup.pruneOldRuns(root, 14),
            }
            stripped = gone(cast ++ "/swarm.json") and gone(cast ++ "/events.jsonl");
        }
        fn gone(path: []const u8) bool {
            std.Io.Dir.cwd().access(io_, path, .{}) catch return true;
            return false;
        }
        /// The cast as a stop or retention finds it: a manifest, a month-idle event log, a worker.pid naming no live
        /// process (a stop kills nothing), a mind's notes, and the deliverables, which stay.
        fn plant() !void {
            const now_ns = std.Io.Timestamp.now(io_, .real).nanoseconds;
            const files = [_]struct { name: []const u8, data: []const u8 }{
                .{ .name = "swarm.json", .data = "{}\n" },
                .{ .name = "events.jsonl", .data = "{}\n" },
                .{ .name = "worker.pid", .data = "999999999" }, // no process on any OS (see supervisor's relaunch tests)
                .{ .name = "minds/planner/notes.md", .data = "notes" },
                .{ .name = "work/index.html", .data = "<p>the deliverable</p>" },
            };
            for (files) |f| {
                var pb: [160]u8 = undefined;
                const path = try std.fmt.bufPrint(&pb, cast ++ "/{s}", .{f.name});
                _ = try std.Io.Dir.cwd().createDirPathStatus(io_, std.fs.path.dirname(path).?, .default_dir);
                try std.Io.Dir.cwd().writeFile(io_, .{ .sub_path = path, .data = f.data });
            }
            const events = try std.Io.Dir.cwd().openFile(io_, cast ++ "/events.jsonl", .{ .mode = .read_write });
            defer events.close(io_);
            try events.setTimestamps(io_, .{ .modify_timestamp = .{ .new = .fromNanoseconds(now_ns - 30 * std.time.ns_per_day) } });
        }
    };
    const Probe = struct {
        fn onDelta(ctx: *anyopaque, kind: DeltaKind, text: []const u8) void {
            _ = ctx;
            _ = kind;
            _ = text;
        }
    };

    var sup = sv.Supervisor.init(gpa, io, "");
    defer sup.swarms.deinit(gpa);
    Retire.sup = &sup;
    Retire.io_ = io;
    test_before_curl = Retire.run;
    defer test_before_curl = null;

    const Transport = enum { post, stream };
    for ([_]Transport{ .post, .stream }) |transport| {
        for ([_]Retirement{ .stop, .retention }) |how| {
            try Retire.plant();
            const now = std.Io.Timestamp.now(io, .real).toSeconds();
            var entry: sv.Swarm = .{ .id = Retire.cast_id, .uid = 7, .name = "cast", .run_dir = cast, .model = "mock", .minds = 1, .created = now, .state = .running };
            // a stop finds the cast running; retention finds it idle, with no running entry to hold its dir
            if (how == .stop) try sup.swarms.put(gpa, entry.id, &entry);
            Retire.how = how;
            Retire.fired = 0;
            Retire.pruned = 0;
            Retire.stripped = false;

            var srv: fakehttp.Server = undefined;
            var srv_up = false;
            defer if (srv_up) srv.stop();
            var ok = false;
            var sent_own_body = false;
            var reply: []const u8 = "";
            var owned_reply: ?[]const u8 = null;
            defer if (owned_reply) |c| gpa.free(c);
            var step: ?Step = null;
            defer if (step) |*s| s.deinit(gpa);
            switch (transport) {
                .post => {
                    const body = "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"the prompt of the waiting call\"}]}";
                    try srv.start(io, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}"));
                    srv_up = true;
                    var ub: [96]u8 = undefined;
                    // 127.1 is 127.0.0.1 to curl but not to httpc.parseLoopbackUrl: the curl path a hosted provider takes
                    const url = try std.fmt.bufPrint(&ub, "http://127.1:{d}/v1/chat/completions", .{srv.port});
                    const r = postUrl(gpa, io, cast, "memverify", url, SCRATCH_TEST_KEY, body, false, 16);
                    owned_reply = r.content;
                    srv.stop();
                    srv_up = false;
                    ok = r.ok;
                    reply = r.content;
                    sent_own_body = std.mem.endsWith(u8, srv.request(), body);
                },
                .stream => {
                    const prompt = "the prompt of the waiting stream";
                    // one streamed answer; a fallback to complete() gets the other and fails the answer check below
                    const routes = [_]fakehttp.Route{.{ .method = "POST", .path = "/chat/completions", .reply = fakehttp.wire("data: {\"choices\":[{\"delta\":{\"content\":\"streamed\"}}]}\n\ndata: [DONE]\n\n"), .times = 1 }};
                    try srv.startRouted(io, &routes, fakehttp.wire("{\"choices\":[{\"message\":{\"content\":\"fell back\"}}]}"));
                    srv_up = true;
                    var ub: [64]u8 = undefined;
                    // plain 127.0.0.1: the streamed path has no in-process fast path, so this is its curl child and scratch
                    const base = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port});
                    var ctx: u8 = 0;
                    step = completeStream(gpa, io, cast, "chat", base, SCRATCH_TEST_KEY, "castretire-model", "{\"role\":\"user\",\"content\":\"" ++ prompt ++ "\"}", "", 16, -1, &ctx, Probe.onDelta, null);
                    srv.stop();
                    srv_up = false;
                    ok = step.?.ok and std.mem.eql(u8, step.?.content, "streamed") and srv.conns.load(.monotonic) == 1;
                    reply = step.?.content;
                    sent_own_body = std.mem.indexOf(u8, srv.request(), prompt) != null;
                },
            }

            // The retirement ran while the call waited for its curl, and did its job: that is the race being staged.
            if (Retire.fired != 1 or !Retire.stripped or (how == .retention and Retire.pruned != 1)) {
                std.debug.print("\n[{t} call, cast {t}] the cast was not retired under the waiting call: seam fired {d}x, bookkeeping gone {}, pruned {d}\n", .{ transport, how, Retire.fired, Retire.stripped, Retire.pruned });
                return error.RetirementNotStaged;
            }
            // ...and took the cast alone: the deliverables stay
            if (Retire.gone(cast ++ "/work/index.html")) return error.DeliverablesDeleted;
            if (!ok) {
                std.debug.print("\n[{t} call, cast {t}] the call failed: {s}\n", .{ transport, how, reply });
                return error.CallFailedUnderRetirement;
            }
            if (std.mem.indexOf(u8, srv.request(), "Authorization: Bearer " ++ SCRATCH_TEST_KEY) == null or !sent_own_body) {
                std.debug.print("\n[{t} call, cast {t}] the stand-in did not get the call's key and body: {s}\n", .{ transport, how, srv.request() });
                return error.KeyOrBodyNeverSent;
            }
        }
    }
}

test "every exit from streamAttempt accounts for what the provider billed" {
    // This path cannot be exercised without a live SSE provider, so the guard is structural. The bug
    // it protects: nine of streamAttempt's exits `return null` to fall back on complete(), and only
    // the two SUCCESS paths metered — so a streamed attempt that could not be used had its tokens
    // dropped from every meter while the fallback that re-sent the same prompt WAS counted. The
    // per-label spend view reads straight off these meters, so the numbers a human optimises from
    // inherited the gap (ledger 0092).
    //
    // The invariant, and why it is checkable without running anything: ONE `defer` meters on any exit
    // that did not already, and EVERY explicit meterStream sets `reported` so the defer cannot
    // double-count. Delete either half and the accounting breaks in a way no behavioural test here
    // would notice.
    const SRC = @embedFile("llm.zig");
    const at = std.mem.indexOf(u8, SRC, "fn streamAttempt") orelse return error.StreamAttemptMissing;
    const rest = SRC[at..];
    const stop = blk: {
        const a = std.mem.indexOf(u8, rest, "\nfn ");
        const b = std.mem.indexOf(u8, rest, "\npub fn ");
        break :blk if (a != null and b != null) @min(a.?, b.?) else (a orelse b orelse rest.len);
    };
    const body = rest[0..stop];

    // Exactly one deferred meter — two would double-count, none would drop the fallback paths.
    var defers: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, body, i, "defer if (!reported) meterStream")) |d| : (i = d + 8) defers += 1;
    if (defers != 1) {
        std.debug.print("\nstreamAttempt has {d} deferred meters (want exactly 1) — a fallback exit will drop the provider's bill\n", .{defers});
        return error.StreamMeterGuardMissing;
    }

    // ...and every explicit meterStream marks itself, so the defer stays a backstop rather than a
    // second count. Scan the 120 bytes after each call for the flag.
    var j: usize = 0;
    var explicit: usize = 0;
    while (std.mem.indexOfPos(u8, body, j, "meterStream(&st")) |m| : (j = m + 10) {
        const line_start = if (std.mem.lastIndexOfScalar(u8, body[0..m], '\n')) |n| n + 1 else 0;
        if (std.mem.indexOf(u8, body[line_start..m], "defer") != null) continue; // the defer itself
        explicit += 1;
        const tail = body[m..@min(m + 120, body.len)];
        if (std.mem.indexOf(u8, tail, "reported = true") == null) {
            std.debug.print("\na meterStream in streamAttempt does not set `reported` — the defer will meter it a SECOND time\n", .{});
            return error.StreamMeterDoubleCount;
        }
    }
    try std.testing.expect(explicit >= 2); // not vacuous: the success paths are still there
}

test "the name-binding probe flips only on a call naming a tool that was never offered" {
    // Only positive evidence may flip the verdict: a wrong flip moves every turn of a healthy
    // backend onto the engine-rendered path.
    for (NAME_PROBE_STIMULI) |st| {
        var buf: [160]u8 = undefined;
        const ok = try std.fmt.bufPrint(&buf, "{{\"message\":{{\"tool_calls\":[{{\"function\":{{\"name\":\"{s}\"}}}}]}}}}", .{st.tool});
        try std.testing.expect(nameBindingVerdict(ok));
    }

    // the live failures, verbatim: case-mangles and memorised namespaces, none of them on the belt
    try std.testing.expect(!nameBindingVerdict("{\"message\":{\"tool_calls\":[{\"function\":{\"name\":\"Read\"}}]}}"));
    try std.testing.expect(!nameBindingVerdict("{\"message\":{\"tool_calls\":[{\"function\":{\"name\":\"Observe\"}}]}}"));
    try std.testing.expect(!nameBindingVerdict("{\"message\":{\"tool_calls\":[{\"function\":{\"name\":\"StopProcess\"}}]}}"));
    try std.testing.expect(!nameBindingVerdict("{\"message\":{\"tool_calls\":[{\"function\":{\"name\":\"Inflection\"}}]}}"));
    try std.testing.expect(!nameBindingVerdict("{\"message\":{\"tool_calls\":[{\"function\":{\"name\":\"Gemma_29B_16K__memory__observe\"}}]}}"));

    // inconclusive: no call, empty list, an unrelated backend error, unparseable body
    try std.testing.expect(nameBindingVerdict("{\"message\":{\"content\":\"sure, I'll do that\"}}"));
    try std.testing.expect(nameBindingVerdict("{\"message\":{\"tool_calls\":[]}}"));
    try std.testing.expect(nameBindingVerdict("{\"error\":\"model is loading\"}"));
    try std.testing.expect(nameBindingVerdict("not json at all"));
}

test "the probe stimuli are ordinary names, because nonce names hide the failure" {
    // A nonce belt was tried first and reported a false pass: the same backend that substitutes
    // `Read` for `read_file` answers `nl_probe_echo_q7` correctly, even among twenty nonce tools.
    // The stimulus set must therefore stay familiar-looking, and every ask must name its tool.
    for (NAME_PROBE_STIMULI) |st| {
        try std.testing.expect(st.tool.len > 0 and st.ask.len > 0);
        // Ordinary lowercase names only. The distinguishing property is that the model has
        // priors about the name -- an uppercase letter or a digit-suffixed nonce is exactly
        // the shape that answered correctly and hid the failure.
        for (st.tool) |c| try std.testing.expect(std.ascii.isLower(c) or c == '_');
        try std.testing.expect(std.mem.indexOf(u8, NAME_PROBE_BELT, st.tool) != null); // actually offered
    }
}

test "the wire family is read from the backend's report, never from the model id" {
    // A fork, a rename, or a locally-created variant must be classified by what /api/show says
    // it IS. parseShowCaps writes into the shared caps record, so restore it afterwards.
    const saved = caps;
    defer caps = saved;

    caps = .{};
    parseShowCaps("{\"details\":{\"family\":\"gemma4\",\"parameter_size\":\"11.9B\"}}");
    try std.testing.expectEqualStrings("gemma4", caps.familyName());
    try std.testing.expect(gemma4.canRenderFamily(caps.familyName()));

    // a model whose NAME says gemma-4 but whose backend reports otherwise is not ours to render
    caps = .{};
    parseShowCaps("{\"details\":{\"family\":\"qwen2\"}}");
    try std.testing.expectEqualStrings("qwen2", caps.familyName());
    try std.testing.expect(!gemma4.canRenderFamily(caps.familyName()));

    // absent details: no family, so the engine never takes over rendering
    caps = .{};
    parseShowCaps("{\"capabilities\":[\"tools\"]}");
    try std.testing.expectEqual(@as(usize, 0), caps.familyName().len);
    try std.testing.expect(!gemma4.canRenderFamily(caps.familyName()));
}

test "engine-side rendering is off unless BOTH signals say to take over" {
    // Guards the gate in completeOllamaNative: a healthy backend keeps /api/chat even for a
    // family we could render, and an unrenderable family keeps it even when binding is broken.
    const saved = caps;
    defer caps = saved;
    const takeOver = struct {
        fn f(c: Caps) bool {
            return !c.name_binding_ok and gemma4.canRenderFamily(c.familyName());
        }
    }.f;

    caps = .{};
    parseShowCaps("{\"details\":{\"family\":\"gemma4\"}}");
    caps.name_binding_ok = true;
    try std.testing.expect(!takeOver(caps)); // renderable, but the backend is fine
    caps.name_binding_ok = false;
    try std.testing.expect(takeOver(caps)); // renderable AND broken -> take over

    caps = .{};
    parseShowCaps("{\"details\":{\"family\":\"llama\"}}");
    caps.name_binding_ok = false;
    try std.testing.expect(!takeOver(caps)); // broken, but we do not know this wire format
}

// ---------------------------------------------------------------------------
// A failed call frees the message it formats. err() and stepErr() copy the message they are handed, so the
// sites that passed a fresh `std.fmt.allocPrint(...)` straight in orphaned it: one allocation per failed call,
// for as long as a provider kept answering with an error envelope or with bytes that do not parse. Each test
// drives the real request path to exactly one such site, through the loopback stand-in, under
// std.testing.allocator - which fails the test for any allocation still live when it ends.
// ---------------------------------------------------------------------------

/// The way a failing call reaches its site.
const FailRoute = enum {
    /// chat(): the OpenAI-style request, parsed by completeBodyH. A one-shot chat() reaches neither retry
    /// ladder, and no reply below trips a heal, so one reply is one request.
    openai,
    /// complete() on a backend probed as Ollama: /api/chat, parsed by parseOllamaNative. complete() returns
    /// this route before its retry ladder.
    native,
    /// complete() with tools, on a gemma4 backend that failed the name-binding probe: completeGemma4Raw posts
    /// the engine-rendered prompt to /api/generate.
    rendered,
};

const FAIL_TOOL = "{\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"description\":\"Read a file\",\"parameters\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}}}";

/// One call down `route` against a stand-in that answers `reply_body`. It must fail with exactly `want`, after ONE
/// request to `path`: three sites write the same "provider error: " prefix, so the message alone does not say which
/// one answered, and a second request would mean a retry, a heal or a fallback ran a site of its own.
fn expectCallFails(route: FailRoute, comptime reply_body: []const u8, path: []const u8, want: []const u8) !void {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = if (builtin.os.tag == .windows) .{ .block = .global } else .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    const root = "zig-llm-failmsg-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    // caps is process-wide: set the backend this route needs, and put the real one back after.
    const saved = caps;
    defer caps = saved;
    caps = .{};
    if (route != .openai) {
        caps.probed = true;
        caps.ollama_native = true;
    }
    if (route == .rendered) {
        parseShowCaps("{\"details\":{\"family\":\"gemma4\"}}");
        caps.name_binding_ok = false;
    }

    var srv: fakehttp.Server = undefined;
    try srv.start(io, fakehttp.wire(reply_body));
    var ub: [64]u8 = undefined;
    const base = std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/v1", .{srv.port}) catch unreachable; // 25 bytes at most
    const model = "failmsg-probe-model";
    switch (route) {
        .openai => {
            const r = chat(gpa, io, root, "failmsg", base, "", model, "you are a test", "say something", 32);
            defer gpa.free(r.content);
            srv.stop(); // joins the serve thread: the call log is only safe to read after it
            try std.testing.expect(!r.ok);
            try std.testing.expectEqualStrings(want, r.content);
        },
        .native, .rendered => {
            const msgs = "{\"role\":\"user\",\"content\":\"say something\"}";
            var s = complete(gpa, io, root, "failmsg", base, "", model, msgs, if (route == .rendered) FAIL_TOOL else "", 32, -1);
            defer s.deinit(gpa);
            srv.stop();
            try std.testing.expect(!s.ok);
            try std.testing.expectEqualStrings(want, s.content);
        },
    }
    try std.testing.expectEqual(@as(u32, 1), srv.conns.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), srv.countCalls("POST", path));
}

test "a failed call frees the message it formats: chat() on a reply that is not JSON" {
    // a gateway's error page where the provider's JSON belongs
    try expectCallFails(.openai, "<html>Bad Gateway</html>", "/v1/chat/completions", "bad LLM response: <html>Bad Gateway</html>");
}

test "a failed call frees the message it formats: chat() on an error envelope" {
    try expectCallFails(
        .openai,
        "{\"error\":{\"message\":\"The model failmsg-probe-model does not exist\",\"type\":\"invalid_request_error\",\"code\":\"model_not_found\"}}",
        "/v1/chat/completions",
        "provider error: The model failmsg-probe-model does not exist",
    );
}

test "a failed call frees the message it formats: chat() on a Cloudflare errors envelope" {
    try expectCallFails(
        .openai,
        "{\"result\":null,\"success\":false,\"errors\":[{\"code\":5007,\"message\":\"No such model failmsg-probe-model or task\"}],\"messages\":[]}",
        "/v1/chat/completions",
        "provider error 5007: No such model failmsg-probe-model or task",
    );
}

test "a failed call frees the message it formats: complete() on a native reply that is not JSON" {
    try expectCallFails(.native, "<html>Bad Gateway</html>", "/api/chat", "bad Ollama response: <html>Bad Gateway</html>");
}

test "a failed call frees the message it formats: complete() on a native error reply" {
    try expectCallFails(
        .native,
        "{\"error\":\"model 'failmsg-probe-model' not found, try pulling it first\"}",
        "/api/chat",
        "provider error: model 'failmsg-probe-model' not found, try pulling it first",
    );
}

test "a failed call frees the message it formats: complete() on an engine-rendered error reply" {
    try expectCallFails(
        .rendered,
        "{\"error\":\"model requires more system memory (12.3 GiB) than is available (8.0 GiB)\"}",
        "/api/generate",
        "provider error: model requires more system memory (12.3 GiB) than is available (8.0 GiB)",
    );
}
