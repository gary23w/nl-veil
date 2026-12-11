//! netcli.zig — a deliberately tiny HTTP/1.1 client for the veil server (the local 127.0.0.1 default, or a
//! remote host set in Settings). Only the few actions that genuinely require the running server go through
//! here: an unauthenticated GET /api/v1/fleet for the dashboard counters, and authenticated POST/DELETE to
//! deploy/cast/remove a swarm. Everything the console/chat/stop needs comes from the filesystem (scan.zig).
//!
//! Transport is httpc.zig (in-process sockets with real HTTP framing and a hard timeout ceiling), so a
//! wedged/slow server surfaces as a clean null — the caller shows "server unreachable" rather than hanging
//! the chat turn that fired the request — and nothing secret ever touches an argv.

const std = @import("std");
const Io = std.Io;
const log = @import("log.zig");
const httpc = @import("httpc.zig");
const nap = @import("nap.zig");

pub const Resp = httpc.Resp;

// A momentarily starved server pool (a stranded keep-alive/SSE thread freeing within tens of ms) accepts the
// TCP connection but closes without a full reply. That's transient, not "server down", so retry it a couple
// times for IDEMPOTENT requests before giving up.
const MAX_ATTEMPTS = 3;

// The host every request in this module dials — the desk targets ONE veil at a time, so this lives here
// instead of threading a host parameter through every caller. Empty = the local loopback default. The
// poller re-copies it from Settings each tick (the steady writer; the Settings Apply button writes the
// same settings-sourced value), so a torn read can at worst fail one request and heal on the next tick.
var host_buf: [64]u8 = [_]u8{0} ** 64;
var host_len: u8 = 0;

pub fn setHost(h: []const u8) void {
    const n = @min(h.len, host_buf.len);
    @memcpy(host_buf[0..n], h[0..n]);
    host_len = @intCast(n);
}

/// One HTTP round-trip to the local veil server. `timeout_s` is a hard ceiling on the whole round trip:
/// a healthy localhost server answers in milliseconds, so a call that hits the ceiling means the server is
/// wedged/slow — we return null and let the caller report it rather than blocking the thread indefinitely.
/// Transient failures are retried for GET/DELETE; a POST is tried once (an empty reply might mean the server
/// already processed it, and a retry would deploy a duplicate swarm).
fn httpReq(io: Io, gpa: std.mem.Allocator, method: []const u8, port: u16, path: []const u8, token: []const u8, body_json: ?[]const u8, timeout_s: u32) ?Resp {
    return httpReqTries(io, gpa, method, port, path, token, body_json, timeout_s, MAX_ATTEMPTS);
}

/// httpReq with its own attempt count: `tries` 1 is one round trip and no retry, for a poll whose next tick is the retry.
fn httpReqTries(io: Io, gpa: std.mem.Allocator, method: []const u8, port: u16, path: []const u8, token: []const u8, body_json: ?[]const u8, timeout_s: u32, tries: u8) ?Resp {
    log.trace("netcli.httpReq {s} {s} timeout={d}s has_body={}", .{ method, path, timeout_s, body_json != null });

    // POST has side effects (deploy/cast); only idempotent GET/DELETE are retried on a transient failure.
    const idempotent = !std.mem.eql(u8, method, "POST");
    // HEARTBEAT (nap.zig): the poller and chat threads call this, and a slow server can hold each attempt up to
    // its full ceiling. Declared per attempt, so the UI's silent-worker line waits for a real overrun instead of
    // calling a thread stuck on every poll that ran into its timeout; the beat on the way out ends the bound.
    defer nap.beat();
    var attempt: u8 = 0;
    while (attempt < tries) : (attempt += 1) {
        if (attempt > 0) {
            // Linear backoff (120ms, 240ms): long enough for a starved worker thread to free, short enough
            // that a healthy call (which never reaches here) is unaffected. NOT io.sleep: this runs on the
            // poller and chat threads, which must never park on the runtime (nap.zig).
            nap.ms(@as(u64, attempt) * 120);
        }
        nap.expect(@as(u64, timeout_s) * 1000);

        // `Connection: close` (inside httpc): the poller opens a fresh connection every few seconds, so we
        // want the server to CLOSE each one right after replying rather than hold it half-open (keep-alive ->
        // CLOSE_WAIT pile-up that exhausts a small local server).
        switch (httpc.request(io, gpa, .{
            .method = method,
            .host = host_buf[0..host_len],
            .port = port,
            .path = path,
            .bearer = token,
            .body = body_json,
            .timeout_s = timeout_s,
        })) {
            .ok => |resp| {
                log.dbg("http: {s} {s} -> {d} ({d}b)", .{ method, path, resp.status, resp.body.len });
                return resp;
            },
            // nothing listening: the server really is down — fail fast, retrying won't help
            .refused => {
                log.err("http: {s} {s} connect refused — server not running", .{ method, path });
                return null;
            },
            // hard ceiling hit: the server is wedged; retrying just multiplies the stall — fail fast
            .timed_out => {
                log.warn("http: {s} {s} timed out after {d}s — server wedged/slow", .{ method, path, timeout_s });
                return null;
            },
            // reset/short reply/unparseable: a starved pool freeing in tens of ms — worth a retry
            .failed => log.warn("http: {s} {s} did not complete — server busy (attempt {d}/{d})", .{ method, path, attempt + 1, tries }),
        }

        if (!idempotent) return null; // side-effecting POST: one shot only, never retry
    }
    log.err("http: {s} {s} failed after {d} attempts — server busy or down", .{ method, path, tries });
    return null;
}

/// GET /api/v1/fleet — unauthenticated; returns the raw JSON body for the caller to scan. Short timeout:
/// the poller calls this on every refresh, so a slow server must not stall the poller for long.
pub fn fleet(io: Io, gpa: std.mem.Allocator, port: u16) ?Resp {
    log.trace("netcli.fleet port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/fleet", "", null, 6);
}

/// POST /api/v1/swarms — the full deploy the Deploy button fires. `token` (if non-empty) is the bearer key;
/// with no token the server 401s and the caller surfaces "connect a token in Settings".
pub fn deploy(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.deploy port={d} body_len={d}", .{ port, body_json.len });
    return httpReq(io, gpa, "POST", port, "/api/v1/swarms", token, body_json, 15);
}

/// POST /api/v1/cast — the chat's cast door: a small {goal, provider, model, ...} body deploys a bounded
/// swarm with the SERVER's cast defaults and returns {ok,id,...} at once. Bounded so a slow server can never
/// freeze the chat turn that fired the cast.
pub fn cast(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.cast port={d} body_len={d}", .{ port, body_json.len });
    return httpReq(io, gpa, "POST", port, "/api/v1/cast", token, body_json, 15);
}

/// POST /api/v1/chat/tool — run ONE shared tool (mind tool or orchestration verb) exactly the way a
/// hive mind would. body_json = {"tool":..,"args":<json-string>,"id":..}. Generous timeout: a web_search
/// mind tool can spend ~30s fetching before it answers.
pub fn chatTool(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.chatTool port={d} body_len={d}", .{ port, body_json.len });
    return httpReq(io, gpa, "POST", port, "/api/v1/chat/tool", token, body_json, 45);
}

/// POST /api/v1/chat/convs/<conv>/messages — run ONE server-side chat turn for this conversation.
/// body_json = {"text":..,"base_url":..,"model":..,"api_key":..}. The turn runs
/// SYNCHRONOUSLY server-side, so this blocks until it finishes or the ceiling is hit — the turn's frames are
/// written to the conv's events.jsonl incrementally either way, and chatEvents renders them. `conv` is the
/// safeSeg-clean conversation id (no URL-escaping needed). Generous ceiling: a full agentic turn (several tool
/// calls) can run well past a single tool's time.
pub fn chatSend(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.chatSend port={d} conv={s} body_len={d}", .{ port, conv, body_json.len });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}/messages", .{conv}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 180);
}

/// GET /api/v1/chat/convs/<conv>/events?from=<from> — byte-cursor poll over the conv's events.jsonl: returns the
/// bytes from offset `from` to end (so the NEXT offset = from + returned_body.len). Idempotent + short ceiling:
/// the desk poller calls this ~1Hz while a server turn runs, so a slow server must not stall it for long.
pub fn chatEvents(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8, from: usize) ?Resp {
    log.trace("netcli.chatEvents port={d} conv={s} from={d}", .{ port, conv, from });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}/events?from={d}", .{ conv, from }) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 8);
}

/// POST /api/v1/chat/convs/<conv>/control — write a cooperative control op (e.g. {"op":"stop"}) the running
/// server turn reads BETWEEN steps + before each inference. Fire-and-return; the turn aborts at its next check.
pub fn chatControl(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.chatControl port={d} conv={s}", .{ port, conv });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}/control", .{conv}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 8);
}

/// POST /api/v1/chat/convs/<conv>/tool_result — client-mode delegation: hand the server the result of a tool it
/// asked us to run (a `tool_request` frame). Body is {"id":..,"result":..}. The blocked server turn is polling
/// tool_results.jsonl for this id, so answer promptly; generous ceiling since the write is small but the server's
/// awaiting turn must not be starved by a slow loopback.
pub fn chatToolResult(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.chatToolResult port={d} conv={s} body_len={d}", .{ port, conv, body_json.len });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}/tool_result", .{conv}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 15);
}

/// GET /api/v1/chat/convs — the SERVER's conversation list (scheduled_* runs live only there). Short
/// ceiling: the chat worker folds this into its ~5s sidebar refresh, so a slow server must not stall it.
pub fn chatConvs(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.chatConvs port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/chat/convs", token, null, 6);
}

/// GET /api/v1/chat/convs/<conv> — one server conversation's full message log ({role,content,kind,ts}
/// objects), fetched once to mirror a server-born conv into the local chats dir when it's selected.
pub fn chatConv(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8) ?Resp {
    log.trace("netcli.chatConv port={d} conv={s}", .{ port, conv });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}", .{conv}) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 8);
}

/// GET /api/v1/chat/convs/<conv>/family — the server's family view of `conv` (its primary and every sub-chat, each with a
/// status, a title and its newest answer; 404 while the server's NL_FAMILY_VIEW is off). The POLLER calls it every few
/// seconds while a chat is on screen, and that thread also runs Deploy/Stop and every other refresh, so it is ONE
/// attempt under a short ceiling: a busy server costs one skipped poll, never a held poller. The next tick is the retry.
pub fn chatFamily(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8) ?Resp {
    log.trace("netcli.chatFamily port={d} conv={s}", .{ port, conv });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}/family", .{conv}) catch return null;
    return httpReqTries(io, gpa, "GET", port, path, token, null, FAMILY_TIMEOUT_S, 1);
}
/// The family poll's ceiling. A starting value, not a measurement.
const FAMILY_TIMEOUT_S: u32 = 2;

/// GET /api/v1/metrics/llm — the caller's per-model LLM usage aggregates + 14-day activity series
/// (server worker/metrics.zig). Feeds the Dashboard's breakdown table and activity bars.
pub fn metricsLlm(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.metricsLlm port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/metrics/llm", token, null, 6);
}

/// GET /api/v1/sched — the scheduled-task list (admin-gated: a non-admin token 403s and the caller
/// surfaces it). Short ceiling: the poller refreshes this every few seconds beside the fleet poll.
pub fn schedList(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.schedList port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/sched", token, null, 6);
}

/// POST /api/v1/sched — create one scheduled task. `body_json` is the complete task the UI built
/// (name/prompt/details/kind/at/every_min/hm/enabled + the provider snapshot incl. api_key, which the
/// server stores write-only). One shot like every POST here — a duplicate task beats a lost one never.
pub fn schedCreate(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.schedCreate port={d} body_len={d}", .{ port, body_json.len });
    return httpReq(io, gpa, "POST", port, "/api/v1/sched", token, body_json, 15);
}

/// POST /api/v1/sched/<id> — update any subset of a task's fields (commonly {"enabled":false}).
pub fn schedUpdate(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, id: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.schedUpdate port={d} id={s}", .{ port, id });
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/sched/{s}", .{id}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 15);
}

/// GET /api/v1/lineages — this account's swarm lineages with their live and pending-review counts.
pub fn lineageList(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "GET", port, "/api/v1/lineages", token, null, 15);
}

/// GET /api/v1/lineages/<slug> — one lineage's counts and its cast history.
pub fn lineageDetail(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, slug: []const u8) ?Resp {
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/lineages/{s}", .{slug}) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 15);
}

/// GET /api/v1/lineages/<slug>/proposals — one lineage's quarantined proposals.
pub fn lineageProposals(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, slug: []const u8) ?Resp {
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/lineages/{s}/proposals", .{slug}) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 15);
}

/// POST /api/v1/lineages/<slug>/proposals {"action","scope","text"} — accept (promote) or reject one proposal.
pub fn lineageDecide(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, slug: []const u8, body_json: []const u8) ?Resp {
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/lineages/{s}/proposals", .{slug}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 15);
}

/// DELETE /api/v1/sched/<id> — remove one scheduled task.
pub fn schedDelete(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, id: []const u8) ?Resp {
    log.trace("netcli.schedDelete port={d} id={s}", .{ port, id });
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/sched/{s}", .{id}) catch return null;
    return httpReq(io, gpa, "DELETE", port, path, token, null, 15);
}

/// POST /api/v1/sched/<id>/run — fire one task NOW; the server answers {ok,conv:"scheduled_..."}. The
/// body is an empty object (the server wants none, but a bodyless POST is ambiguous to some stacks).
pub fn schedRun(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, id: []const u8) ?Resp {
    log.trace("netcli.schedRun port={d} id={s}", .{ port, id });
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/sched/{s}/run", .{id}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, "{}", 15);
}

/// POST /api/v1/oauth/cloudflare/start — begin a Cloudflare login; the server answers {authorize_url,state}.
/// The desk opens that URL in the system browser; the callback lands back on the server.
pub fn oauthCfStart(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfStart port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/oauth/cloudflare/start", token, "{}", 8);
}

/// GET /api/v1/oauth/cloudflare/status — {configured,connected,account_id,expires_at}. Polled while the
/// Settings tab shows the Cloudflare provider so the login state stays live.
pub fn oauthCfStatus(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfStatus port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/oauth/cloudflare/status", token, null, 6);
}

/// GET /api/v1/oauth/cloudflare/models — the account's live Workers AI text-generation models
/// ({connected, models:[...]}). Polled while connected so the model dropdown reflects the live catalog.
pub fn oauthCfModels(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfModels port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/oauth/cloudflare/models", token, null, 15);
}

/// POST /api/v1/oauth/cloudflare/logout — forget this user's stored Cloudflare credential.
pub fn oauthCfLogout(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfLogout port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/oauth/cloudflare/logout", token, "{}", 8);
}

/// GET /api/v1/oauth/cloudflare/r2 — the R2 backup snapshot ({bucket_ok,busy,last_ok,files,last_error,…})
/// the chat profile card renders under the account name. Polled only while connected.
pub fn oauthCfR2(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfR2 port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/oauth/cloudflare/r2", token, null, 6);
}

/// GET /api/v1/oauth/cloudflare/tunnel — the tunnel snapshot (state, url, last error) the Settings card
/// renders. Cheap authed GET beside the R2 poll.
pub fn oauthCfTunnel(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfTunnel port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/oauth/cloudflare/tunnel", token, null, 6);
}

/// POST /api/v1/oauth/cloudflare/tunnel {on} — flip the switch. The reply is immediate; provisioning and
/// the URL ride the status poll.
pub fn oauthCfTunnelSet(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body: []const u8) ?Resp {
    log.trace("netcli.oauthCfTunnelSet port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/oauth/cloudflare/tunnel", token, body, 20);
}

/// GET /api/v1/tots/garrett — Agent Garrett as the server knows it (deployed, its address, the runtime's word).
/// The Settings card and every "use Agent Garrett" box read the snapshot this fills.
pub fn garrettStatus(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettStatus port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/tots/garrett", token, null, 20);
}

/// POST /api/v1/oauth/garrett/start: the server registers this install with Agent Garrett and answers the
/// sign-in URL to open in the browser.
pub fn garrettLoginStart(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettLoginStart port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/oauth/garrett/start", token, "{}", 40);
}

/// POST /api/v1/garrett/chats: start a new chat on the Agent Garrett account (answers {"conv":"web-..."}).
pub fn garrettNewChat(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettNewChat port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/garrett/chats", token, "{}", 70);
}

/// POST /api/v1/garrett/billing: the link to buy credits, change plan or manage billing.
pub fn garrettBilling(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body: []const u8) ?Resp {
    log.trace("netcli.garrettBilling port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/garrett/billing", token, body, 70);
}

/// GET /api/v1/garrett/sentinel: Sentinel for the signed-in account.
pub fn garrettSentinel(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettSentinel port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/garrett/sentinel", token, null, 70);
}

/// POST /api/v1/garrett/sentinel/install: a one-hour install command, with the owner's consent.
pub fn garrettSentinelInstall(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body: []const u8) ?Resp {
    log.trace("netcli.garrettSentinelInstall port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/garrett/sentinel/install", token, body, 70);
}

/// GET /api/v1/garrett/settings (body null) or POST it with one change: the account's setup switches.
pub fn garrettSettings(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, change: ?[]const u8) ?Resp {
    log.trace("netcli.garrettSettings port={d} change={}", .{ port, change != null });
    return httpReq(io, gpa, if (change != null) "POST" else "GET", port, "/api/v1/garrett/settings", token, change, 70);
}

/// GET /api/v1/garrett/account: the signed-in account (plan, allowances, prices). `refresh` asks the
/// server to read it from the service now instead of answering its kept copy.
pub fn garrettAccount(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, refresh: bool) ?Resp {
    log.trace("netcli.garrettAccount port={d} refresh={}", .{ port, refresh });
    return httpReq(io, gpa, "GET", port, if (refresh) "/api/v1/garrett/account?refresh=1" else "/api/v1/garrett/account", token, null, 70);
}

/// POST /api/v1/tots/garrett verifies and securely saves a dashboard-generated key.
pub fn garrettConnect(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, key: []const u8) ?Resp {
    const body = std.json.Stringify.valueAlloc(gpa, .{ .api_key = key }, .{}) catch return null;
    defer {
        std.crypto.secureZero(u8, body);
        gpa.free(body);
    }
    return httpReq(io, gpa, "POST", port, "/api/v1/tots/garrett", token, body, 140);
}

pub fn garrettDeploy(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettDeploy port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/tots/garrett", token, "{}", 240);
}

/// DELETE disconnects this client and clears tot pointers; cloud agents are retained.
pub fn garrettRemove(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettRemove port={d}", .{port});
    return httpReq(io, gpa, "DELETE", port, "/api/v1/tots/garrett", token, null, 60);
}

/// GET /api/v1/dataset — is a training set recording, what has it captured, what sets exist.
pub fn datasetStatus(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.datasetStatus port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/dataset", token, null, 6);
}

/// POST /api/v1/dataset/start — begin capturing every LLM call and tool run into a new set.
pub fn datasetStart(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.datasetStart port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/dataset/start", token, body_json, 10);
}

/// POST /api/v1/dataset/stop — close the set out (marker dropped, meta.json finalized).
pub fn datasetStop(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.datasetStop port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/dataset/stop", token, "{}", 10);
}

/// DELETE /api/v1/chat/convs/<conv> — remove a conversation's whole tree server-side. Without this a
/// server-born conv (a scheduled_* run, or one merged into the sidebar) reappears on the next list refresh.
pub fn chatConvDelete(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8) ?Resp {
    log.trace("netcli.chatConvDelete port={d} conv={s}", .{ port, conv });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}", .{conv}) catch return null;
    return httpReq(io, gpa, "DELETE", port, path, token, null, 8);
}

/// GET /api/v1/tots — the tot roster + deployment status (config/cf_tot.zig). The server asks the runtime in
/// the user's Cloudflare account, so this is slower than a local read: 20s.
pub fn totsList(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "GET", port, "/api/v1/tots", token, null, 20);
}

/// POST /api/v1/tots — deploy a tot. The first deployment uploads the runtime and waits for its address to
/// come up, so the ceiling is long. One shot, like every POST here.
pub fn totsDeploy(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    return httpReq(io, gpa, "POST", port, "/api/v1/tots", token, body_json, 120);
}

/// GET /api/v1/harness — whether this login reaches the user's veil-web harness, and the harness's own status
/// (config/cf_harness.zig). The server asks the harness in the user's Cloudflare account, so the ceiling is long.
pub fn harnessStatus(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "GET", port, "/api/v1/harness", token, null, 40);
}

/// GET /api/v1/harness/jobs — the harness's queue, oldest first.
pub fn harnessJobs(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "GET", port, "/api/v1/harness/jobs", token, null, 40);
}

/// GET /api/v1/harness/schedules — the harness's schedules.
pub fn harnessSchedules(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "GET", port, "/api/v1/harness/schedules", token, null, 40);
}

/// POST /api/v1/harness/jobs — queue a job ({task, model?}). One shot, like every POST here.
pub fn harnessQueue(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    return httpReq(io, gpa, "POST", port, "/api/v1/harness/jobs", token, body_json, 40);
}

/// GET /api/v1/harness/convs — the chats the harness keeps, newest first.
pub fn harnessConvs(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "GET", port, "/api/v1/harness/convs", token, null, 40);
}

/// GET /api/v1/harness/convs/<id> — one harness chat whole.
pub fn harnessConv(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, id: []const u8) ?Resp {
    var pbuf: [96]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/harness/convs/{s}", .{id}) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 40);
}

/// POST /api/v1/harness/convs — copy one of the server's conversations up to the harness ({conv}).
pub fn harnessPush(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    return httpReq(io, gpa, "POST", port, "/api/v1/harness/convs", token, body_json, 60);
}

/// POST /api/v1/harness/local — allow the harness's local jobs onto this machine, or stop allowing them.
pub fn harnessLocal(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, on: bool) ?Resp {
    return httpReq(io, gpa, "POST", port, "/api/v1/harness/local", token, if (on) "{\"on\":true}" else "{\"on\":false}", 15);
}

/// POST /api/v1/harness/deploy — put the harness into the user's own Cloudflare account. The server uploads it,
/// switches on its address and waits for it to answer, so the ceiling is long.
pub fn harnessDeploy(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "POST", port, "/api/v1/harness/deploy", token, "{}", 120);
}

/// GET /api/v1/harness/nodes — every veil of the account on the mesh, as the harness lists them.
pub fn harnessNodes(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "GET", port, "/api/v1/harness/nodes", token, null, 40);
}

/// GET /api/v1/harness/settings (body null), or POST it ({set: {name: value}}): the account's shared settings.
pub fn harnessSettings(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: ?[]const u8) ?Resp {
    return httpReq(io, gpa, if (body_json == null) "GET" else "POST", port, "/api/v1/harness/settings", token, body_json, 40);
}

/// GET or DELETE /api/v1/harness/jobs/<id> — one job whole, or cancel/delete it.
pub fn harnessJob(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, method: []const u8, id: []const u8) ?Resp {
    var pbuf: [96]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/harness/jobs/{s}", .{id}) catch return null;
    return httpReq(io, gpa, method, port, path, token, null, 40);
}

/// GET /api/v1/tots/<name>/events?after=N — the tot's event tail past seq N.
pub fn totEvents(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, name: []const u8, after: u64) ?Resp {
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/tots/{s}/events?after={d}", .{ name, after }) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 20);
}

/// GET /api/v1/tots/runs — every deployment the server keeps a folder for (live, ended, failed), newest first.
pub fn totRuns(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "GET", port, "/api/v1/tots/runs", token, null, 20);
}

/// GET /api/v1/tots/runs/<run>/events?after=N — one run's events, read from its folder on the server's machine.
pub fn totRunEvents(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, leaf: []const u8, after: u64) ?Resp {
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/tots/runs/{s}/events?after={d}", .{ leaf, after }) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 20);
}

pub fn totRunDelete(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, leaf: []const u8) ?Resp {
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/tots/runs/{s}", .{leaf}) catch return null;
    return httpReq(io, gpa, "DELETE", port, path, token, null, 20);
}

/// POST /api/v1/tots/<name>/<op> — op is "command" ({"text"}) or "config" (settings).
pub fn totPost(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, name: []const u8, op: []const u8, body_json: []const u8) ?Resp {
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/tots/{s}/{s}", .{ name, op }) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 30);
}

/// POST /api/v1/tots/limit — how many tots the account may run ({"max": N}, 1 to 1000).
pub fn totsLimit(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    return httpReq(io, gpa, "POST", port, "/api/v1/tots/limit", token, body_json, 20);
}

/// POST /api/v1/tots/pad/clear — empty the scratchpad the tots share.
pub fn totsPadClear(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "POST", port, "/api/v1/tots/pad/clear", token, "{}", 30);
}

/// DELETE /api/v1/tots/<name> — delete one tot and everything it stored.
pub fn totDelete(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, name: []const u8) ?Resp {
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/tots/{s}", .{name}) catch return null;
    return httpReq(io, gpa, "DELETE", port, path, token, null, 30);
}

/// GET /api/v1/tots/pad — the scratchpad the account's tots share; POST writes an entry ({"text"}).
pub fn totsPad(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: ?[]const u8) ?Resp {
    return httpReq(io, gpa, if (body_json != null) "POST" else "GET", port, "/api/v1/tots/pad", token, body_json, 20);
}

/// DELETE /api/v1/swarms/<id> — the server stops the worker and removes its run dir. Needs the bearer key.
pub fn delete(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, id: []const u8) ?Resp {
    log.trace("netcli.delete port={d} id={s}", .{ port, id });
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/swarms/{s}", .{id}) catch return null;
    return httpReq(io, gpa, "DELETE", port, path, token, null, 15);
}

test "netcli round-trips in-process against a running server (best-effort, skips if down)" {
    // Requires: a veil server on :8787 + a valid key at ../data/.desktop_key. If either is missing this
    // returns early (harmless). Proves the raw-socket client returns a bounded result and never hangs.
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const raw = Io.Dir.cwd().readFileAlloc(io, "../data/.desktop_key", std.testing.allocator, .limited(256)) catch {
        std.debug.print("\n[netcli test] no ../data/.desktop_key — start a server first; skipping\n", .{});
        return;
    };
    defer std.testing.allocator.free(raw);
    const key = std.mem.trim(u8, raw, " \r\n\t");

    // GET /fleet — unauth; proves the client talks and returns (bounded by the timeout either way)
    if (fleet(io, std.testing.allocator, 8787)) |fr| {
        defer if (fr.body.len > 0) std.testing.allocator.free(fr.body);
        std.debug.print("\n[netcli test] fleet status={d} body={s}\n", .{ fr.status, fr.body[0..@min(fr.body.len, 100)] });
        try std.testing.expect(fr.status > 0);
    } else {
        std.debug.print("\n[netcli test] fleet: no response (server down/slow) — bounded, not a hang\n", .{});
    }

    // POST /cast — the exact door the chat uses; a mock provider keeps it instant and cheap
    const body = "{\"provider\":\"mock\",\"model\":\"mock\",\"minutes\":1,\"api_key\":\"\",\"goal\":\"netcli in-process round-trip test\"}";
    if (cast(io, std.testing.allocator, 8787, key, body)) |cr| {
        defer if (cr.body.len > 0) std.testing.allocator.free(cr.body);
        std.debug.print("[netcli test] CAST status={d} body={s}\n", .{ cr.status, cr.body[0..@min(cr.body.len, 160)] });
        // A server that does not own ../data (another install on :8787, e.g. a user's running app) answers the repo's
        // key 401/403, or drops the connection: the client still returned, bounded, which is all this test proves.
        if (cr.status == 0 or cr.status == 401 or cr.status == 403) {
            std.debug.print("[netcli test] CAST: the server on :8787 does not accept ../data's key - another install; skipping\n", .{});
            return;
        }
        try std.testing.expect(cr.status == 200 or cr.status == 201);
    } else {
        std.debug.print("[netcli test] CAST: no response (server down/slow) — bounded, not a hang\n", .{});
    }
}
