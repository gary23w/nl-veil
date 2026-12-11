//! Read-only conversation routes — the server-side twin of the swarm run-dir HTTP surface, but for the
//! veil-desk chat brain's per-conversation store. A conversation `{conv}` lives at
//!
//!     {data}/u{uid}/_chat/convs/{safeSeg(conv)}/
//!         messages.jsonl   // one JSON object per line: {role,content,kind,ts}
//!         events.jsonl     // SSE frames, the SAME per-line JSON shape swarm events.jsonl uses
//!
//! The read routes only READ (and DELETE) that tree — no turn loop, no LLM, no live SSE stream. Every read path
//! degrades gracefully when the store is empty: a missing convs root → empty list, a missing conv dir → 404, a
//! missing messages.jsonl/events.jsonl → empty body. Ownership is STRUCTURAL: every path is built
//! from the authenticated user's own uid (`u{uid}`), so a caller can only ever reach its own conversations —
//! the per-uid prefix IS the `owner.uid != u.id` check the swarm routes make against the registry.
//!
//!   GET    /api/v1/chat/convs            -> {ok:true, convs:[{id,title,updated,msgs}]}
//!   GET    /api/v1/chat/convs/:id        -> {ok:true, id, messages:[{role,content,kind,ts}]}   (404 if absent)
//!   DELETE /api/v1/chat/convs/:id        -> {ok:true}                                          (404 if absent)
//!   GET    /api/v1/chat/convs/:id/events?from=N -> events.jsonl cursor poll (X-Next-Offset out) — swarmEvents twin
//!   GET    /api/v1/chat/convs/:id/family -> {ok:true, root, members:[{conv,status,title,answer}]}  (NL_FAMILY_VIEW, default ON; set off: 404)

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../../gateway/http.zig");
const cf_oauth = @import("../../config/cf_oauth.zig");
const garrett_model = @import("../../config/garrett_model.zig"); // the Agent Garrett app runs every turn on its model
const garrett_chats = @import("../../config/garrett_chats.zig"); // a web chat's turn runs in the cloud
const chat_engine = @import("engine.zig");
const llm = @import("../llm.zig");
const modelcfg = @import("modelcfg");

/// The reserved uid for INSTANCE-WIDE credentials. Real accounts start at 1 (auth_core.next_id), so 0
/// can never collide with one, and the shared key reuses the per-user vault's sealing and scoping
/// wholesale instead of inventing a second secret store.
pub const SERVER_KEY_UID: u64 = 0;
const cpaths = @import("paths.zig");
const family = @import("family.zig"); // the read-only family view behind GET .../family (NL_FAMILY_VIEW)
const evcursor = @import("../evcursor.zig"); // the poll cursor contract, shared with control/fanout swarmEvents
const tools = @import("../tools.zig");

const App = http.App;
const requireUser = http.requireUser;
const badReq = http.badReq;
const notFound = http.notFound;

/// One role's (model, base_url) resolved against the host's configured default FOR THAT ROLE.
///
/// The default lands only when the client sent NEITHER half. That is not caution about the client — it
/// is about the pair: a defaulted model welded to a base URL the user happened to type (or the reverse)
/// is an endpoint nobody chose, and it surfaces as a provider 404 that reads like the model is broken.
/// A host role left unset stays blank here and falls back to coding in ModelTrio.pick, exactly as an
/// unset USER role does — one fallback rule, not two.
const RolePair = struct { model: []const u8, base_url: []const u8 };
fn roleDefault(model: []const u8, base_url: []const u8, d_model: []const u8, d_base: []const u8) RolePair {
    if (model.len == 0 and base_url.len == 0 and d_model.len > 0) return .{ .model = d_model, .base_url = d_base };
    return .{ .model = model, .base_url = base_url };
}

/// Resolve ONE role's (base_url, api_key) when the client sends a BLANK key. Two fallbacks, in order:
///
///   1. Cloudflare OAuth — the endpoint or model names Workers AI, so swap in the user's auto-refreshed
///      token + authoritative account base.
///   2. The BYOK vault — the base URL matches a catalog provider, so look that provider's sealed key up
///      for THIS user (deploy/service.zig:189 has always done this for swarms; chat never did).
///
/// (2) is what lets a browser run a hosted turn at all. The desk can hold a key in its own settings and
/// paste it into the request; a web client must not — a key in localStorage is a key in every XSS. So the
/// browser sends the endpoint and nothing else, and the key stays server-side in the per-user vault.
/// A non-blank key always wins: an explicitly-supplied key is the caller's stated intent.
fn resolveRole(app: *App, uid: u64, arena: std.mem.Allocator, base_url: []const u8, model: []const u8, api_key: []const u8) struct { base: []const u8, key: []const u8 } {
    if (api_key.len != 0) return .{ .base = base_url, .key = api_key };

    const looks_cf = std.mem.indexOf(u8, base_url, "api.cloudflare.com") != null and std.mem.indexOf(u8, base_url, "/ai/") != null;
    if (looks_cf or std.mem.startsWith(u8, model, "@cf/")) {
        if (cf_oauth.resolveToken(app, uid, arena)) |cf| return .{ .base = cf.base_url, .key = cf.key };
    }

    if (modelcfg.providerForBase(base_url)) |prov| {
        if (app.vault.resolve(uid, prov, arena)) |rk| {
            // The vault may carry its own base (a custom endpoint stored with the key). Prefer it only
            // when the caller left the base blank — otherwise the caller's endpoint stands.
            const base = if (base_url.len == 0 and rk.base_url.len != 0) rk.base_url else base_url;
            return .{ .base = base, .key = rk.key };
        }
        // SHARED SERVER KEY. uid 0 is a reserved namespace no account can hold (auth_core's next_id
        // starts at 1), so the admin's instance-wide key lives in the same sealed vault under the same
        // scheme as everyone else's. It is the LAST resort: a user's own key always wins, so an account
        // that brings its own billing is never silently switched onto the admin's.
        //
        // The trade is deliberate and worth stating: once this is set, every user's turns spend the
        // admin's credit. That is exactly what a LAN or family install wants — nobody should have to
        // hold an API key to use the thing — and exactly what a public deployment must think about.
        if (app.vault.resolve(SERVER_KEY_UID, prov, arena)) |sk| {
            const base = if (base_url.len == 0 and sk.base_url.len != 0) sk.base_url else base_url;
            return .{ .base = base, .key = sk.key };
        }
    }

    return .{ .base = base_url, .key = api_key };
}

/// Read the turn limits from the environment. Lives here rather than in the engine so main() has one
/// place to configure the chat surface, and so the parsing (and its fallbacks) are testable as one unit.
///
/// `desk`: this process is the desktop app (`veil --desk`), one person's own machine. The per-account share
/// exists so one busy account cannot starve the others on a shared server; on a desk it only stopped that one
/// person's ninth chat. So with NL_MAX_TURNS_PER_USER unset, a desk gives an account the whole capacity. A set
/// variable still wins, and the built-in model keeps its own machine-sized budget (engine.tryClaimLocal).
pub fn configureTurnLimits(environ: *const std.process.Environ.Map, desk: bool) void {
    const WS = " \r\n\t";
    const cap = if (environ.get("NL_MAX_TURNS")) |v| (std.fmt.parseInt(usize, std.mem.trim(u8, v, WS), 10) catch 0) else 0;
    const per = if (environ.get("NL_MAX_TURNS_PER_USER")) |v| (std.fmt.parseInt(usize, std.mem.trim(u8, v, WS), 10) catch 0) else 0;
    const capacity: usize = if (cap == 0) 64 else cap;
    chat_engine.configureTurnLimits(capacity, if (per == 0 and desk) capacity else per);
}

/// Sanitize a conversation id into ONE safe path segment (alnum / - / _ only, no separators, no "..",
/// bounded). Empty / unsafe → "". Mirrors chat_tools.safeSeg verbatim so a conv addressed here resolves to
/// the SAME `{data}/u{uid}/_chat/...{seg}` tree the chat build tools + a cast for that conversation use.
fn safeSeg(id: []const u8) []const u8 {
    const t = std.mem.trim(u8, id, " \r\n\t");
    if (t.len == 0 or t.len > 64) return "";
    for (t) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
        if (!ok) return "";
    }
    return t;
}

/// One row of the conversation list, held until the whole directory has been scanned so the wire order can be
/// chosen instead of inherited. `id` and `title` are arena-owned/arena-backed for the life of the request:
/// `id` is a copy (the readdir entry's name buffer is reused on the next iteration) and `title` points into
/// the arena-allocated messages.jsonl read, or at `id` when the conversation has no messages yet.
const ConvRow = struct {
    id: []const u8,
    title: []const u8,
    updated: i64,
    msgs: usize,
};

/// NEWEST FIRST, with a total order — the sidebar's sort predicate.
///
/// std.mem.sort is UNSTABLE, so equal keys may be permuted arbitrarily and differently on each call. Ties are
/// not hypothetical here: every conversation whose messages.jsonl is missing or carries no `ts` has
/// `updated == 0`, and a fresh install can easily have several. Without the id tiebreaker two such rows swap
/// places between one poll and the next and the sidebar flickers. Comparing the id segment (unique — it is
/// the directory name) makes the order a function of the data alone.
fn convNewerFirst(_: void, a: ConvRow, b: ConvRow) bool {
    if (a.updated != b.updated) return a.updated > b.updated;
    return std.mem.lessThan(u8, a.id, b.id);
}

/// GET /api/v1/chat/convs — list this user's conversations. Scans `{data}/u{uid}/_chat/convs/*/`, deriving
/// {id,title,updated,msgs} from each conv's messages.jsonl (title = first message's content preview; updated
/// = latest `ts` seen; msgs = non-empty line count), all defaulting gracefully. Missing convs root → [].
///
/// Rows are COLLECTED and then sorted newest-first before serializing. Writing them straight into the output
/// buffer inside the readdir loop shipped raw filesystem order, which on any real store is name collation:
/// ids group by prefix (c*, scheduled_*, web-*) and time does not enter into it, so the conversation the user
/// just spoke in could render third from the top with the six oldest sitting in the middle.
pub fn listConvs(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireUser(app, req, res) orelse return;
    const root = try std.fmt.allocPrint(res.arena, "{s}/u{d}/_chat/convs", .{ app.data, u.id });

    var rows: std.ArrayListUnmanaged(ConvRow) = .empty; // res.arena-backed; freed with the request

    // No convs dir yet → return an empty list, never crash.
    if (std.Io.Dir.cwd().openDir(app.io, root, .{ .iterate = true })) |dir_const| {
        var dir = dir_const;
        defer dir.close(app.io);
        var it = dir.iterate();
        while (it.next(app.io) catch null) |ent| {
            if (ent.kind != .directory) continue;
            const seg_borrowed = safeSeg(ent.name);
            if (seg_borrowed.len == 0) continue; // stray/unsafe dir name — skip it, don't surface it
            // The iterator reuses its name buffer, so the id must be copied before the next next().
            const seg = res.arena.dupe(u8, seg_borrowed) catch continue;

            // messages.jsonl is the conv's metadata source; absent (dir created but not yet written) → defaults.
            const mpath = std.fmt.allocPrint(res.arena, "{s}/{s}/messages.jsonl", .{ root, seg }) catch continue;
            const data = std.Io.Dir.cwd().readFileAlloc(app.io, mpath, res.arena, .limited(8 << 20)) catch "";

            var msgs: usize = 0;
            var updated: i64 = 0;
            var title: []const u8 = "";
            var lines = std.mem.splitScalar(u8, data, '\n');
            while (lines.next()) |raw| {
                const ln = std.mem.trim(u8, raw, " \r\t");
                if (ln.len == 0) continue;
                msgs += 1;
                if (jsonNumField(ln, "ts")) |t| {
                    if (t > updated) updated = t;
                }
                if (title.len == 0) {
                    const c = jsonField(ln, "content");
                    if (c.len > 0) title = clipUtf8(c, 80);
                }
            }
            if (title.len == 0) title = seg; // no messages yet → the id is the fallback title

            rows.append(res.arena, .{ .id = seg, .title = title, .updated = updated, .msgs = msgs }) catch continue;
        }
    } else |_| {}

    std.mem.sort(ConvRow, rows.items, {}, convNewerFirst);

    var arr: std.ArrayListUnmanaged(u8) = .empty;
    defer arr.deinit(app.gpa);
    try arr.appendSlice(app.gpa, "{\"ok\":true,\"convs\":[");
    for (rows.items, 0..) |r, i| {
        if (i > 0) try arr.append(app.gpa, ',');
        try arr.appendSlice(app.gpa, "{\"id\":");
        try http.jstr(app.gpa, &arr, r.id);
        try arr.appendSlice(app.gpa, ",\"title\":");
        try http.jstr(app.gpa, &arr, r.title);
        const tail = try std.fmt.allocPrint(res.arena, ",\"updated\":{d},\"msgs\":{d}}}", .{ r.updated, r.msgs });
        try arr.appendSlice(app.gpa, tail);
    }
    try arr.appendSlice(app.gpa, "]}");
    res.content_type = .JSON;
    res.body = try res.arena.dupe(u8, arr.items);
}

/// GET /api/v1/chat/convs/:id — the full message log for one conversation. Reads messages.jsonl and passes
/// each stored line through VERBATIM (it is already a `{role,content,kind,ts}` JSON object the writer emitted,
/// same as swarmEvents streams events.jsonl lines untouched). 404 if the conv dir doesn't exist.
pub fn getConv(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireUser(app, req, res) orelse return;
    const id = req.param("id") orelse return badReq(res, "no id");
    const seg = safeSeg(id);
    if (seg.len == 0) return notFound(res);
    const dir = try std.fmt.allocPrint(res.arena, "{s}/u{d}/_chat/convs/{s}", .{ app.data, u.id, seg });
    std.Io.Dir.cwd().access(app.io, dir, .{}) catch return notFound(res);

    const mpath = try std.fmt.allocPrint(res.arena, "{s}/messages.jsonl", .{dir});
    const data = std.Io.Dir.cwd().readFileAlloc(app.io, mpath, res.arena, .limited(8 << 20)) catch "";

    var arr: std.ArrayListUnmanaged(u8) = .empty;
    defer arr.deinit(app.gpa);
    try arr.appendSlice(app.gpa, "{\"ok\":true,\"id\":");
    try http.jstr(app.gpa, &arr, seg);
    // `live` = a turn is executing for this conv RIGHT NOW (the engine's per-conv turn table). The desk uses
    // it to ATTACH its live event poller when opening a server-born run (a scheduled task's conversation) —
    // without it the view was a frozen snapshot while the run streamed server-side.
    try arr.appendSlice(app.gpa, if (chat_engine.isTurnLive(app.io, seg)) ",\"live\":true" else ",\"live\":false");
    try arr.appendSlice(app.gpa, ",\"messages\":[");
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const ln = std.mem.trim(u8, raw, " \r\t");
        if (ln.len == 0) continue; // skip blank lines; each remaining line is one stored message object
        if (n > 0) try arr.append(app.gpa, ',');
        try arr.appendSlice(app.gpa, ln);
        n += 1;
    }
    try arr.appendSlice(app.gpa, "]}");
    res.content_type = .JSON;
    res.body = try res.arena.dupe(u8, arr.items);
}

/// DELETE /api/v1/chat/convs/:id — remove one conversation's whole tree. Twin of deploy_service.swarmDelete:
/// the path is resolved under the authenticated user's OWN `u{uid}` prefix, so a caller can only ever delete
/// its own conversation (structural ownership — no cross-user id is expressible). 404 if the conv is absent.
pub fn deleteConv(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireUser(app, req, res) orelse return;
    const id = req.param("id") orelse return badReq(res, "no id");
    const seg = safeSeg(id);
    if (seg.len == 0) return notFound(res);
    const dir = try std.fmt.allocPrint(res.arena, "{s}/u{d}/_chat/convs/{s}", .{ app.data, u.id, seg });
    std.Io.Dir.cwd().access(app.io, dir, .{}) catch return notFound(res);
    std.Io.Dir.cwd().deleteTree(app.io, dir) catch {};
    // Deleting a PRIMARY chat cascades to its sub-chats ("<id>__s1..5") — a branch without its primary
    // is an orphan no UI can reach (tabs live under the primary). Bounded, best-effort.
    if (cpaths.branchParts(seg) == null) {
        var n: u8 = 1;
        while (n <= cpaths.MAX_BRANCHES) : (n += 1) {
            const bd = std.fmt.allocPrint(res.arena, "{s}/u{d}/_chat/convs/{s}__s{d}", .{ app.data, u.id, seg, n }) catch break;
            std.Io.Dir.cwd().deleteTree(app.io, bd) catch {};
        }
    }
    try res.json(.{ .ok = true }, .{});
}

/// GET /api/v1/chat/convs/:id/events?from=N — verbatim twin of tail_fanout.swarmEvents over the conv's
/// events.jsonl: byte-offset cursor `from` in, whole-file length back out via X-Next-Offset, EVENTS content
/// type. 404 if the conv dir is absent; a conv with no events.jsonl yet streams an empty body.
pub fn convEvents(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireUser(app, req, res) orelse return;
    const id = req.param("id") orelse return badReq(res, "no id");
    const seg = safeSeg(id);
    if (seg.len == 0) return notFound(res);
    const dir = try std.fmt.allocPrint(res.arena, "{s}/u{d}/_chat/convs/{s}", .{ app.data, u.id, seg });
    std.Io.Dir.cwd().access(app.io, dir, .{}) catch return notFound(res);

    const ev_path = try std.fmt.allocPrint(res.arena, "{s}/events.jsonl", .{dir});
    const q = try req.query();
    // The cursor contract (sentinel, page cap, offset arithmetic) lives in worker/evcursor.zig and is
    // SHARED with this endpoint's twin, control/fanout.zig swarmEvents — one client polls both.
    const from = evcursor.parseFrom(q.get("from") orelse q.get("offset"));
    // SIZE PROBE: answer the events file's TOTAL length as tiny JSON instead of a body. The desk baselines
    // its server-turn watch at the TAIL with this — transferring the whole backlog broke on long
    // conversations (the desk HTTP client caps one response at 1MB, so a from=0 fetch of a bigger file
    // could NEVER complete; the silently-0 cursor then replayed history as live delegations — the
    // tool-bridge bug). Probe answers 200 even for a not-yet-written events file (len 0) — the conv-dir
    // 404 above still gates unknown conversations.
    if (evcursor.isProbe(from)) {
        var size: usize = 0;
        if (std.Io.Dir.cwd().openFile(app.io, ev_path, .{})) |f| {
            defer f.close(app.io);
            size = std.math.cast(usize, f.length(app.io) catch 0) orelse 0;
        } else |_| {}
        return res.json(.{ .ok = true, .len = size }, .{});
    }
    // POSITIONAL read from the client's cursor `from` — NOT the whole file. A persistent afk turn appends
    // events.jsonl indefinitely; reading the whole file under a fixed cap returns EMPTY once it crosses the cap.
    // The file only grows, so `from` stays valid; one poll's payload is bounded (the desk catches up across polls
    // by advancing its cursor).
    var body: []const u8 = "";
    var next_off: usize = from;
    if (std.Io.Dir.cwd().openFile(app.io, ev_path, .{})) |f| {
        defer f.close(app.io);
        const size: usize = std.math.cast(usize, f.length(app.io) catch 0) orelse 0;
        const want = evcursor.want(size, from);
        if (want > 0) {
            if (res.arena.alloc(u8, want)) |buf| {
                const n = f.readPositionalAll(app.io, buf, from) catch 0;
                body = buf[0..n];
                next_off = evcursor.nextOffset(from, n);
            } else |_| {} // OOM → empty this poll; the client re-polls (cursor unchanged)
        }
    } else |_| {} // no events.jsonl yet → empty body (a fresh conv)
    res.header("X-Next-Offset", try std.fmt.allocPrint(res.arena, "{d}", .{next_off}));
    // .TEXT, deliberately NOT .EVENTS: this is a BOUNDED poll body, not an SSE stream. httpz omits
    // Content-Length on an EMPTY .EVENTS response (SSE framing = "body ends at close"), so every quiet-window
    // poll from a keep-alive client (the web UI, curl, any stock HTTP lib) hung until the 60s idle reaper cut
    // the socket — measured 5–60s per empty poll. .TEXT frames empty bodies as Content-Length: 0.
    res.content_type = .TEXT;
    res.body = body;
}

/// Is GET .../family routed at all? main.zig registers it only when NL_FAMILY_VIEW is on, so with the flag unset the
/// path is no route, exactly as before the family view existed.
pub fn familyRouteOn(env: ?*const std.process.Environ.Map) bool {
    return family.Flags.read(env).view;
}

/// GET /api/v1/chat/convs/:id/family — the family `id` belongs to: its primary chat and every sub-chat dir, each
/// with its status, title and newest answer, read by chat/family.zig (which writes nothing). Behind NL_FAMILY_VIEW,
/// default ON: set off, main.zig does not route it, and the handler itself answers a signed-in caller 404 as well. 404
/// too for an unsafe id, a branch of a branch, or a primary with no conversation dir. Ownership is structural, as on
/// every route here.
pub fn convFamily(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireUser(app, req, res) orelse return;
    const flags = family.Flags.read(app.sup.parent_env);
    if (!flags.view) return notFound(res);
    const id = req.param("id") orelse return badReq(res, "no id");
    const seg = safeSeg(id);
    if (seg.len == 0) return notFound(res);
    const base = try std.fmt.allocPrint(res.arena, "{s}/u{d}/_chat", .{ app.data, u.id });
    var fam = (try family.load(app.gpa, app.io, base, u.id, seg, chat_engine.isTurnLiveFor)) orelse return notFound(res);
    defer fam.deinit();
    // NL_FAMILY_MSG: the ledger's newest records ride too, for the desk to show
    var log: ?family.Log = if (flags.msg) blk: {
        const pdir = try std.fmt.allocPrint(res.arena, "{s}/convs/{s}", .{ base, fam.root });
        break :blk try family.readLog(app.gpa, app.io, pdir, family.LOG_TAIL_BYTES);
    } else null;
    defer if (log) |*l| l.deinit();
    // ...and a sub-chat's answer is the one its turn settled on, from its done record
    if (log) |*l| try family.answersFromLog(app.gpa, &fam, l);
    var arr: std.ArrayListUnmanaged(u8) = .empty;
    defer arr.deinit(app.gpa);
    try family.familyJsonLog(app.gpa, &arr, &fam, if (log) |*l| l else null);
    res.content_type = .JSON;
    res.body = try res.arena.dupe(u8, arr.items);
}

/// POST /api/v1/chat/convs/:id/messages — run ONE server-side agentic turn for this conversation. ON by default
/// (kill switch VEIL_CHAT_BACKEND=0); a disabled backend returns 501, which the desk treats as a fall-back signal.
/// The turn runs SYNCHRONOUSLY (it blocks this httpz worker thread, exactly as a cast/deploy does); progress is
/// written to the conv's messages.jsonl + events.jsonl, which the P0-4 read routes (getConv / convEvents) serve.
pub fn postMessage(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    // KILL SWITCH — before auth, parsing, anything. DEFAULT ON: the server chat turn runs unless VEIL_CHAT_BACKEND
    // is explicitly "0". A definitive 501 here is just one of the signals the desk uses to fall back to its own
    // local engine, so disabling the backend cleanly degrades to local chat rather than breaking it.
    const disabled = if (app.sup.parent_env) |env| blk: {
        const v = env.get("VEIL_CHAT_BACKEND") orelse break :blk false;
        break :blk std.mem.eql(u8, std.mem.trim(u8, v, " \r\n\t"), "0");
    } else false;
    if (disabled) {
        res.status = 501;
        return res.json(.{ .ok = false, .err = "chat backend disabled" }, .{});
    }

    const u = requireUser(app, req, res) orelse return;
    // OPEN TO EVERY AUTHED USER. This used to 403 non-admins, because runTurn handed the model the full
    // tool surface and tools.execute did not gate by role — the whole turn was blocked as the blunt way
    // to avoid that. The gate now exists: engine's ToolCtx carries `caps`, and a non-admin turn runs
    // .sandboxed — files jailed to the conversation workdir, research, and the entire hive-memory
    // surface, with code execution, host control, engine self-mod, tool authoring, browser/MCP drive,
    // casting and scheduling all refused at tools.execute and orchTool.
    //
    // Two things had to be true before this line could change, and both are (see the commit that
    // introduced them): the durable memory store is per-uid, so a turn's system prompt no longer carries
    // another user's credentials; and the sandbox check is an ALLOWLIST, because execute() falls through
    // to runAuthored for unknown names and a denylist would be defeated by make_tool.
    const id = req.param("id") orelse return badReq(res, "no id");
    const seg = safeSeg(id);
    if (seg.len == 0) return notFound(res);

    // SUB-CHAT GATE: a branch conv ("<parent>__sN") is only valid when its parent exists and is not
    // itself a branch (ONE level of nesting). Convs are client-minted, so this turn entry is where the
    // convention is enforced — an invalid branch id must never mint a stray conversation.
    if (cpaths.branchParts(seg)) |bp| {
        if (cpaths.branchParts(bp.parent) != null)
            return badReq(res, "a sub-chat cannot branch again — branch from the primary chat");
        const pdir = try std.fmt.allocPrint(res.arena, "{s}/u{d}/_chat/convs/{s}", .{ app.data, u.id, bp.parent });
        std.Io.Dir.cwd().access(app.io, pdir, .{}) catch
            return badReq(res, "unknown primary chat for this sub-chat");
    }

    const Body = struct {
        text: []const u8 = "",
        base_url: []const u8 = "",
        model: []const u8 = "",
        api_key: []const u8 = "",
        // MODEL TRIO (optional): per-role overrides for the "thinking" (planning + context housekeeping —
        // plan/reflect/summary/ctxsum/compact/lesson) and "prompting" (the auto-loop self-prompt-back drive)
        // calls. Absent/empty ⇒ that role falls back to the base (coding) triple above, so a single-model
        // client sends none of these and behaves exactly as before the trio.
        think_base_url: []const u8 = "",
        think_model: []const u8 = "",
        think_api_key: []const u8 = "",
        prompt_base_url: []const u8 = "",
        prompt_model: []const u8 = "",
        prompt_api_key: []const u8 = "",
        // AUTO-LOOP mode the desk armed for this conversation: 0=off (a normal bounded turn), 1=on (drive toward the
        // goal until DONE / no-progress / cap), 2=afk (persistent — never accept DONE, only Stop ends it). Absent =
        // 0. The server drive loop owns the loop now, so the desk stops running its own local loop for served convs.
        loop: u8 = 0,
        // CLIENT MODE: a desk/CLI turn sets this so the brain DELEGATES tool calls back to the client's harness
        // (file/shell/code run on the USER's machine) instead of executing in the server's sandbox. Absent =
        // false ⇒ server-side execution, exactly as a hive/API turn runs today.
        tool_client: bool = false,
        // ATTACHED IMAGE (v1 = ONE image): STANDARD base64 (std.base64.standard, no "data:" prefix) of the raw
        // PNG bytes of an image the user attached this turn. Absent/"" ⇒ no attachment. The engine OCRs it to
        // text (vision-as-text; no vision model sees pixels) and injects that as grounded context.
        image_b64: []const u8 = "",
        // FAST MODE: skip the advanced-reasoning passes (recon-before-plan, mid-turn course check) for a
        // quicker, cheaper turn. ABSENT = false = ADVANCED, and that default is the point — every existing
        // client, and every API caller who has never heard of this field, gets the better reasoning without
        // changing anything. Opting OUT is the deliberate act, which is the right way round for a quality knob.
        fast: bool = false,
        // Optional per-turn tool-tree preference. Absent keeps the server's NL_TOOL_MAP default.
        tool_map: ?bool = null,
        trace: bool = false,
        // AGENT GARRETT: the client asked for the user's own blue-team agent (config/cf_garrett.zig) on this turn's
        // belt — the desk's "use Agent Garrett" box, `veil chat --garrett`. Absent = false. Nothing rides with it:
        // the engine derives the pair itself, and a user with no deployment gets a turn without the verbs.
        garrett: bool = false,
        // CLEF MODE: yes/no decisions of the turn (plan reconcile, course check, answer review) are put to
        // Cloudflare's Clef decision model first, on the user's Cloudflare login (chat/clef.zig). Absent keeps the
        // server's default (the admin's setting, seeded by NL_CLEF). It does nothing for a user who is not logged in to Cloudflare.
        clef: ?bool = null,
    };
    // TWO different failures, both the CALLER's: `orelse` catches an absent/empty body, and the `catch`
    // catches a body that parsed as JSON but had a field of the wrong TYPE ({"loop":"x"}, {"fast":"yes"}).
    // Only the first was handled, so the far more common second one propagated the parse error out of the
    // handler and httpz rendered it as a 500 — telling the caller the server broke when their request was
    // simply wrong, and putting their typo into this server's error rate. chat/tools.zig already had this
    // shape; every req.json site in the tree now does.
    const b = (req.json(Body) catch return badReq(res, "malformed JSON body")) orelse return badReq(res, "bad body");
    const text = std.mem.trim(u8, b.text, " \r\n\t");
    if (text.len == 0) return badReq(res, "text is required");
    const loop_mode: u8 = switch (b.loop) {
        0, 1, 2 => b.loop,
        else => 0,
    }; // only the known tiers; garbage → OFF (never the most-expensive afk tier)

    // ONE in-flight turn per conversation. A turn does an unlocked read-modify-write of messages.jsonl / context.json
    // on a detached thread, so a second concurrent turn for the same conv would lost-update the durable log. Reject
    // the racing request with 409 (the desk cleanly falls back to its local engine on a non-2xx; a raw API client
    // can retry). Claiming here (not inside spawnTurn) lets us answer 409 before persisting anything.
    // Three different situations used to share one message ("a turn is already running for this
    // conversation"), which was actively misleading on a busy server: a user whose OTHER conversation was
    // running, or who was simply behind ninety other people, was told the wrong thing about the
    // conversation in front of them. Say which limit was hit, so waiting is understandable.
    switch (chat_engine.beginTurn(app.io, seg, u.id)) {
        .ok => {},
        .conv_busy => {
            res.status = 409;
            return res.json(.{ .ok = false, .err = "a turn is already running for this conversation" }, .{});
        },
        .user_at_cap => {
            const lim = chat_engine.turnLimits();
            res.status = 429;
            const msg = try std.fmt.allocPrint(res.arena, "you already have {d} turns running — finish or stop one first", .{lim.per_user});
            return res.json(.{ .ok = false, .err = msg, .retry = true }, .{});
        },
        .server_full => {
            const lim = chat_engine.turnLimits();
            res.status = 429;
            const msg = try std.fmt.allocPrint(res.arena, "the server is running its full {d} turns right now — try again in a moment", .{lim.capacity});
            return res.json(.{ .ok = false, .err = msg, .retry = true }, .{});
        },
    }

    // BLANK-KEY RESOLUTION: a role sent with an empty key is resolved server-side — Cloudflare OAuth for a
    // Workers AI endpoint, otherwise this user's sealed BYOK vault entry for whichever catalog provider the
    // base URL belongs to. That is what lets a browser run a hosted turn without ever holding a key. Each of
    // the three roles resolves independently (a user can point prompting at CF and coding at BYOK).
    // SERVER DEFAULT: fill a blank ROLE from the host's configuration before anything else looks at it.
    // All-or-nothing within each pair (see roleDefault) — but PER ROLE, which it did not used to be.
    //
    // The pair rule was evaluated once for the whole body: unless the client sent no coding model AND no
    // coding base URL, every server role was discarded, thinking and prompting included. The web UI, the
    // CLI, and every stored scheduled task all send a coding model, so the host's thinking and prompting
    // models reached nobody except a desk that had already configured its own trio. The setting existed
    // and did nothing. Roles are independent everywhere else here — resolveRole resolves each role's key
    // on its own, ModelTrio.pick falls back per role — so they are independent here too.
    //
    // Precedence, most specific first: the user's own role, then the host's role for it, then whatever
    // coding resolved to. A user who chose only a coding model therefore picks up the host's thinking and
    // prompting models. That is the same bargain as the shared server key, which already spends the
    // admin's credit for a user who brought none: what you did not choose, the host chooses for you.
    // A mirrored web chat is the service's conversation: its next prompt runs there, with the account's hosted
    // model, tools and allowance, and the reply comes back through the mirror. No local model is involved.
    if (garrett_chats.webChat(seg) != null) {
        garrett_chats.spawnSend(app, u.id, seg, text);
        res.status = 202;
        const web_events = try std.fmt.allocPrint(res.arena, "/api/v1/chat/convs/{s}/events?from=0", .{seg});
        return res.json(.{ .ok = true, .conv = seg, .turn = "running", .events_url = web_events }, .{});
    }

    const sd = app.cfg.defaults(res.arena);
    const cr = roleDefault(b.model, b.base_url, sd.model, sd.base_url);
    const tr = roleDefault(b.think_model, b.think_base_url, sd.think_model, sd.think_base_url);
    const pr = roleDefault(b.prompt_model, b.prompt_base_url, sd.prompt_model, sd.prompt_base_url);
    // The Agent Garrett app runs every turn on the account's hosted model, whatever the client named.
    const gm = garrett_model.resolve(app, u.id, res.arena);
    const c_model = if (gm) |g| g.model else cr.model;
    const c_base = if (gm) |g| g.base else cr.base_url;
    const t_model = tr.model;
    const t_base = tr.base_url;
    const p_model = pr.model;
    const p_base = pr.base_url;

    const cc = resolveRole(app, u.id, res.arena, c_base, c_model, b.api_key);
    const eff_base = if (gm) |g| g.base else cc.base;
    const eff_key = if (gm) |g| g.key else cc.key;
    const tc = resolveRole(app, u.id, res.arena, t_base, t_model, b.think_api_key);
    const pc = resolveRole(app, u.id, res.arena, p_base, p_model, b.prompt_api_key);
    // The base (coding) triple is always populated; thinking/prompting stay empty when the client didn't send
    // them and fall back to coding inside the engine (ModelTrio.pick). The local-admission gate keys on the
    // coding/base backend only (below) — a mixed setup with a local secondary role is a documented limitation.
    const trio: chat_engine.ModelTrio = .{
        .coding = .{ .base_url = eff_base, .key = eff_key, .model = c_model },
        .thinking = if (gm != null) .{} else .{ .base_url = tc.base, .key = tc.key, .model = t_model },
        .prompting = if (gm != null) .{} else .{ .base_url = pc.base, .key = pc.key, .model = p_model },
    };

    // LOCAL-MODEL ADMISSION: a hosted backend fans out up to MAX_ACTIVE_TURNS, but a local model is one process
    // that can't parallelize — admit at most this machine's local budget at a time. Checked AFTER the per-conv
    // claim, so on rejection we must release that claim before returning 409. Hosted turns skip this entirely.
    const is_local = llm.isLocal(eff_base);
    if (is_local and !chat_engine.tryClaimLocal(app)) {
        chat_engine.endTurn(app.io, seg); // give back the per-conv slot tryBeginTurn just took
        res.status = 409;
        const msg = try std.fmt.allocPrint(res.arena, "local model busy — this machine's budget of {d} concurrent local chat(s) is full. Finish or stop one, or use a hosted/BYOK model for unlimited parallel chats.", .{chat_engine.localChatBudget(app)});
        // "limit" names WHICH refusal this is: the same 409 also means "this conversation already has a turn"
        // (above), and the desk steers into that one but must only report this one.
        return res.json(.{ .ok = false, .err = msg, .limit = "local" }, .{});
    }

    // Fire the turn on a background thread and return 202 AT ONCE, so the desk streams the turn's event frames
    // live via /events instead of blocking its poll until the whole (possibly multi-step) turn finishes. The turn
    // writes frames to events.jsonl as it runs. spawnTurn owns releasing the per-conv slot (via turnThread / its
    // inline paths) on every completion path.
    // Create the conversation directory HERE rather than leaving it to the turn thread, because the 202 below
    // hands the caller an events_url and that URL must work the moment they are given it. runTurn does create it,
    // but on a detached thread the handler has already raced past — so a client that polls immediately (any
    // automated one; a human is far too slow to notice) can get a 404 from the very URL the server just told it
    // to use. Seen in an unattended run: {"ok":false,"err":"not found"} arriving where the first event frame was
    // expected. Best-effort — runTurn's own createDirPathStatus still covers a failure here.
    if (std.fmt.allocPrint(res.arena, "{s}/u{d}/_chat/convs/{s}", .{ app.data, u.id, seg })) |cdir| {
        _ = std.Io.Dir.cwd().createDirPathStatus(app.io, cdir, .default_dir) catch {};
    } else |_| {}

    chat_engine.spawnTurn(app, u.id, seg, trio, text, loop_mode, b.tool_client, b.image_b64, b.fast, b.trace, b.garrett, b.tool_map, b.clef);

    res.status = 202;
    const events_url = try std.fmt.allocPrint(res.arena, "/api/v1/chat/convs/{s}/events?from=0", .{seg});
    try res.json(.{ .ok = true, .conv = seg, .turn = "running", .events_url = events_url }, .{});
}

/// POST /api/v1/chat/convs/:id/tool_result — a CLIENT-MODE turn delegated a tool to the client; the client runs
/// it with its harness and posts the result here. Appended to tool_results.jsonl, which the blocked turn reads
/// by call id and feeds back into the model. Body: {"id":"<call id>","result":"<tool output>"} — or
/// {"id":"<call id>","ack":true}, the pickup/heartbeat signal a client posts while its tool is still running so
/// the awaiting turn keeps its patience (see engine.awaitClientResult) instead of timing out a slow-but-alive tool.
pub fn toolResult(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireUser(app, req, res) orelse return;
    const id = req.param("id") orelse return badReq(res, "no id");
    const seg = safeSeg(id);
    if (seg.len == 0) return notFound(res);
    const Body = struct { id: []const u8 = "", result: []const u8 = "", ack: bool = false };
    const b = (req.json(Body) catch return badReq(res, "malformed JSON body")) orelse return badReq(res, "bad body");
    if (b.id.len == 0) return badReq(res, "tool call id required");
    const dir = try std.fmt.allocPrint(res.arena, "{s}/u{d}/_chat/convs/{s}", .{ app.data, u.id, seg });
    const path = try std.fmt.allocPrint(res.arena, "{s}/tool_results.jsonl", .{dir});
    var line: std.ArrayListUnmanaged(u8) = .empty;
    defer line.deinit(app.gpa);
    try line.appendSlice(app.gpa, "{\"id\":");
    try http.jstr(app.gpa, &line, b.id);
    if (b.ack) {
        // an ack line deliberately carries NO "result" key — the waiter counts it, never consumes it
        try line.appendSlice(app.gpa, ",\"ack\":true}\n");
    } else {
        try line.appendSlice(app.gpa, ",\"result\":");
        try http.jstr(app.gpa, &line, b.result);
        try line.appendSlice(app.gpa, "}\n");
    }
    // A transient append failure (AV scan window / sync-client touch mid-stat) must NOT surface as a 500
    // here: the client treats the POST as delivered-or-dead, so a dropped result line stalls the awaiting
    // turn for its FULL client-tool timeout (observed live: one 500 = 180 seconds of dead air mid-turn).
    // Absorb the blip with two quick retries; only a persistent failure earns the 500.
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        http.appendFile(app.io, app.gpa, path, line.items) catch {
            if (attempt < 2) {
                chat_engine.sleepMsRaw(app.io, 25);
                continue;
            }
            return http.serverErr(res, "could not record tool result");
        };
        break;
    }
    try res.json(.{ .ok = true }, .{});
}

/// POST /api/v1/chat/convs/:id/control — append a cooperative control op to the conv's control.jsonl. The running
/// server turn reads it between drive steps + before each tool: `{"op":"stop"}` ends the turn; `{"op":"steer",
/// "text":".."}` folds the user's mid-turn guidance in as a user message (posting to steer a running turn).
/// Structural ownership: the path is under the caller's own uid prefix.
///
/// The response carries `live` — whether THIS op will actually be read — because writing the op is NOT the same
/// as it being acted on. runTurn snapshots the control cursor to EOF at turn entry, so an op appended while no
/// turn is running is behind every future turn's cursor: it is never drained, never folded in, and never
/// deleted. A steer posted into that window used to answer {"ok":true} and then silently swallow the user's text
/// forever. The op semantics are unchanged (the append still happens, and a stop written just before a turn
/// starts is still harmlessly inert) — the caller is simply told whether anything can consume it, so a client
/// that meant "say this to the running turn" can fall back to sending it as a normal message.
///
/// `live` IS NOT isTurnLive, and the difference is the whole point. "A turn is running" is not the question the
/// client is asking: a turn that entered runTurn AFTER this line landed snapshots its cursor past it and will
/// never read it, while isTurnLive still — correctly — says true. Answering with isTurnLive therefore hands the
/// client a `true` for an op nobody will ever read, which is exactly the silent loss this field exists to close,
/// just moved into a smaller window. chat_engine.turnWillConsume compares the live turn's PUBLISHED starting
/// cursor against the offset this line landed at, so the answer is about this op rather than about the server.
///
/// SO IT CAN DISAGREE WITH getConv's `live`, which is still plain isTurnLive, and that is correct rather than a
/// drift: they answer different questions. getConv's asks "should I keep polling this conversation" — about the
/// server. This one asks "will these words be read" — about one line of one file. They differ only inside the
/// window between an op landing and a turn snapshotting its cursor, where the true answers genuinely differ.
///
/// WHAT THIS DOES NOT PROMISE. The offset is measured before the append, so a second writer's line landing in
/// between makes the real offset larger than the one compared — that direction only UNDER-reports (a `false`
/// for an op that would in fact be read), never the reverse. And an explicit `stop` ends its turn without the
/// closing salvage drain, so a steer racing a stop can still be read and discarded. `live:true` means "a running
/// turn is reading from a point at or before this line", not "the model will certainly see these words".
pub fn chatControl(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireUser(app, req, res) orelse return;
    const id = req.param("id") orelse return badReq(res, "no id");
    const seg = safeSeg(id);
    if (seg.len == 0) return notFound(res);

    const Body = struct { op: []const u8 = "", text: []const u8 = "" };
    const b = (req.json(Body) catch return badReq(res, "malformed JSON body")) orelse return badReq(res, "bad body");
    const op = std.mem.trim(u8, b.op, " \r\n\t");
    if (op.len == 0) return badReq(res, "op is required");

    const dir = try std.fmt.allocPrint(res.arena, "{s}/u{d}/_chat/convs/{s}", .{ app.data, u.id, seg });
    _ = std.Io.Dir.cwd().createDirPathStatus(app.io, dir, .default_dir) catch {};
    const path = try std.fmt.allocPrint(res.arena, "{s}/control.jsonl", .{dir});

    var line: std.ArrayListUnmanaged(u8) = .empty;
    defer line.deinit(app.gpa);
    try line.appendSlice(app.gpa, "{\"op\":");
    try http.jstr(app.gpa, &line, op);
    if (b.text.len > 0) { // a steer/say op carries the user's guidance text — persist it so the turn can fold it in
        try line.appendSlice(app.gpa, ",\"text\":");
        try http.jstr(app.gpa, &line, b.text);
    }
    try line.appendSlice(app.gpa, "}\n");

    // Where this line will land. Taken BEFORE the append (http.appendFile does not report the offset it wrote
    // at) and therefore a LOWER BOUND on the real one: a concurrent writer's line can only push ours further
    // out, which can only make a reading turn's cursor compare more favourably, never less. Absent file → 0,
    // which is also the cursor a turn snapshots from an absent file, so a first op is not spuriously orphaned.
    const at: usize = if (std.Io.Dir.cwd().statFile(app.io, path, .{})) |st|
        (std.math.cast(usize, st.size) orelse 0)
    else |_|
        0;

    http.appendFile(app.io, app.gpa, path, line.items) catch {};

    // Asked AFTER the append, and about THIS op rather than about the server: a turn that snapshots its cursor
    // while we are writing lands at or past `at` and is reported honestly, in whichever direction is true. See
    // the header for the two gaps that remain.
    try res.json(.{ .ok = true, .live = chat_engine.turnWillConsume(app.io, seg, at) }, .{});
}

// ----- tiny JSON field readers (flat, escape-naive — enough for the list preview) ------------

/// String value of a top-level "key" in a flat JSON object (returns a slice INTO `s`; "" if absent). Stops at
/// the first `"`, so an escaped quote inside a value clips the preview early — acceptable for a title preview.
fn jsonField(s: []const u8, key: []const u8) []const u8 {
    var pat_buf: [64]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\"", .{key}) catch return "";
    const kidx = std.mem.indexOf(u8, s, pat) orelse return "";
    var i = kidx + pat.len;
    while (i < s.len and (s[i] == ' ' or s[i] == ':' or s[i] == '\t')) : (i += 1) {}
    if (i >= s.len or s[i] != '"') return "";
    i += 1;
    const start = i;
    while (i < s.len and s[i] != '"') : (i += 1) {}
    return s[start..i];
}

/// Integer value of a top-level "key" in a flat JSON object (e.g. `"ts":1720000000`). null if absent/non-int.
fn jsonNumField(s: []const u8, key: []const u8) ?i64 {
    var pat_buf: [64]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\"", .{key}) catch return null;
    const kidx = std.mem.indexOf(u8, s, pat) orelse return null;
    var i = kidx + pat.len;
    while (i < s.len and (s[i] == ' ' or s[i] == ':' or s[i] == '\t')) : (i += 1) {}
    const start = i;
    if (i < s.len and s[i] == '-') i += 1;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
    if (i == start) return null;
    return std.fmt.parseInt(i64, s[start..i], 10) catch null;
}

/// Clip `s` to at most `max` bytes WITHOUT splitting a UTF-8 multibyte sequence (back off through any high
/// bytes at the tail). Keeps the body well-formed even though it's written raw (res.body, not res.json).
fn clipUtf8(s: []const u8, max: usize) []const u8 {
    var n = @min(s.len, max);
    while (n > 0 and (s[n - 1] & 0x80) != 0) n -= 1;
    return s[0..n];
}

// ---- THE CONVERSATION'S FILES -------------------------------------------------------------------------
// A turn writes real files, and until now a web client had no way to see them: the desk browses the build
// tree directly off disk, which a browser cannot do. The swarm side has had /files and /file since the
// beginning; this is the same pair for a conversation. Ownership stays structural — the path is built from
// the authenticated uid, so a foreign conv id is not expressible rather than being checked and rejected.

const FILE_MAX = 2 << 20; // 2 MiB, matching the swarm route's per-file ceiling
const FILES_MAX = 400; // a listing is for browsing, not for mirroring a node_modules

/// Absolute "{root}/work" for one of THIS user's conversations, or "" if the id is unsafe.
fn convWorkDir(app: *App, arena: std.mem.Allocator, uid: u64, conv: []const u8, buf: []u8) []const u8 {
    const seg = safeSeg(conv);
    if (seg.len == 0) return "";
    const base = std.fmt.allocPrint(arena, "{s}/u{d}/_chat", .{ app.data, uid }) catch return "";
    const root = cpaths.buildRootFromChatBase(buf, base, seg);
    if (root.len == 0) return "";
    return std.fmt.allocPrint(arena, "{s}/work", .{root}) catch "";
}

/// GET /api/v1/chat/convs/:id/files — what this conversation has built. Walks {root}/work recursively and
/// returns relative paths with sizes. A conversation that has written nothing returns an empty list, not a
/// 404: "no files yet" is a normal state and the client should render it as one.
pub fn convFiles(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireUser(app, req, res) orelse return;
    const id = req.param("id") orelse return badReq(res, "no id");
    var rb: [1024]u8 = undefined;
    const work = convWorkDir(app, res.arena, u.id, id, &rb);
    if (work.len == 0) return notFound(res);

    var arr: std.ArrayListUnmanaged(u8) = .empty;
    defer arr.deinit(app.gpa);
    try arr.appendSlice(app.gpa, "{\"ok\":true,\"files\":[");
    var n: usize = 0;
    var bytes: u64 = 0;

    if (std.Io.Dir.cwd().openDir(app.io, work, .{ .iterate = true })) |dir_const| {
        var dir = dir_const;
        defer dir.close(app.io);
        var walker = dir.walk(app.gpa) catch {
            try arr.appendSlice(app.gpa, "]}");
            res.content_type = .JSON;
            res.body = try res.arena.dupe(u8, arr.items);
            return;
        };
        defer walker.deinit();
        while (walker.next(app.io) catch null) |ent| {
            if (ent.kind != .file) continue;
            if (n >= FILES_MAX) break;
            const st = dir.statFile(app.io, ent.path, .{}) catch continue;
            if (n > 0) try arr.append(app.gpa, ',');
            try arr.appendSlice(app.gpa, "{\"path\":");
            // Normalize to forward slashes: the client uses this string as a query parameter and as a
            // display path, and a Windows walker hands back backslashes.
            const norm = try res.arena.dupe(u8, ent.path);
            for (norm) |*c| if (c.* == '\\') {
                c.* = '/';
            };
            try http.jstr(app.gpa, &arr, norm);
            const tail = try std.fmt.allocPrint(res.arena, ",\"size\":{d}}}", .{st.size});
            try arr.appendSlice(app.gpa, tail);
            bytes += st.size;
            n += 1;
        }
    } else |_| {}

    const tail = try std.fmt.allocPrint(res.arena, "],\"n\":{d},\"bytes\":{d},\"truncated\":{}}}", .{ n, bytes, n >= FILES_MAX });
    try arr.appendSlice(app.gpa, tail);
    res.content_type = .JSON;
    res.body = try res.arena.dupe(u8, arr.items);
}

/// GET /api/v1/chat/convs/:id/file?path=rel — one file's bytes, as text.
pub fn convFile(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireUser(app, req, res) orelse return;
    const id = req.param("id") orelse return badReq(res, "no id");
    const q = try req.query();
    const rel = q.get("path") orelse return badReq(res, "no path");
    // The SAME rule the tools use, deliberately: no absolute path, no drive letter, no "..". The swarm
    // route hand-rolls a weaker literal check; reusing tools.safeRel means one definition of "inside the
    // workspace" rather than two that can drift apart.
    if (!tools.safeRel(rel)) return badReq(res, "bad path");

    var rb: [1024]u8 = undefined;
    const work = convWorkDir(app, res.arena, u.id, id, &rb);
    if (work.len == 0) return notFound(res);
    const full = try std.fmt.allocPrint(res.arena, "{s}/{s}", .{ work, rel });
    const data = std.Io.Dir.cwd().readFileAlloc(app.io, full, res.arena, .limited(FILE_MAX)) catch return notFound(res);
    res.content_type = .TEXT;
    res.body = data;
}

test "conv list sorts newest-first, and equal `updated` is broken deterministically by id" {
    const t = std.testing;

    // The live symptom this guards: readdir hands the convs back in NAME collation, which groups by id prefix
    // (c*, scheduled_*, web-*) and knows nothing about time — so the conversation the user just spoke in
    // rendered third from the top with the six oldest ones sitting in the middle.
    var rows = [_]ConvRow{
        .{ .id = "c-old", .title = "older chat", .updated = 100, .msgs = 4 },
        .{ .id = "scheduled_x_0101", .title = "a task run", .updated = 300, .msgs = 2 },
        .{ .id = "c-newest", .title = "just spoke here", .updated = 900, .msgs = 9 },
        .{ .id = "web-mid", .title = "browser chat", .updated = 500, .msgs = 7 },
    };
    std.mem.sort(ConvRow, &rows, {}, convNewerFirst);
    try t.expectEqualStrings("c-newest", rows[0].id);
    try t.expectEqualStrings("web-mid", rows[1].id);
    try t.expectEqualStrings("scheduled_x_0101", rows[2].id);
    try t.expectEqualStrings("c-old", rows[3].id);

    // THE TIE CASE. Every conv with no messages (or none carrying a `ts`) has updated == 0, and std.mem.sort is
    // UNSTABLE — without the id tiebreaker those rows may be permuted differently on each call and the sidebar
    // flickers between polls. Sorting two DIFFERENT input orders of the same tied set must give one answer.
    var a = [_]ConvRow{
        .{ .id = "zed", .title = "z", .updated = 0, .msgs = 0 },
        .{ .id = "alpha", .title = "a", .updated = 0, .msgs = 0 },
        .{ .id = "mid", .title = "m", .updated = 0, .msgs = 0 },
        .{ .id = "beta", .title = "b", .updated = 0, .msgs = 0 },
    };
    var b = [_]ConvRow{
        .{ .id = "beta", .title = "b", .updated = 0, .msgs = 0 },
        .{ .id = "mid", .title = "m", .updated = 0, .msgs = 0 },
        .{ .id = "alpha", .title = "a", .updated = 0, .msgs = 0 },
        .{ .id = "zed", .title = "z", .updated = 0, .msgs = 0 },
    };
    std.mem.sort(ConvRow, &a, {}, convNewerFirst);
    std.mem.sort(ConvRow, &b, {}, convNewerFirst);
    for (a, b) |ra, rb| try t.expectEqualStrings(ra.id, rb.id);
    try t.expectEqualStrings("alpha", a[0].id); // ascending id within a tie
    try t.expectEqualStrings("zed", a[3].id);

    // A tie between a dated and an undated conv must still put the dated one first: the tiebreaker only ever
    // applies WITHIN an equal `updated`, never across one.
    var mixed = [_]ConvRow{
        .{ .id = "aaa-untouched", .title = "never spoken in", .updated = 0, .msgs = 0 },
        .{ .id = "zzz-live", .title = "spoken in", .updated = 1, .msgs = 1 },
    };
    std.mem.sort(ConvRow, &mixed, {}, convNewerFirst);
    try t.expectEqualStrings("zzz-live", mixed[0].id);

    // The comparator must be a STRICT weak order — a `>=` here would make std.mem.sort's invariants undefined.
    const same = ConvRow{ .id = "same", .title = "s", .updated = 7, .msgs = 1 };
    try t.expect(!convNewerFirst({}, same, same));

    // Degenerate input is still handled (the empty-store path returns an empty list, never crashes).
    var none: [0]ConvRow = .{};
    std.mem.sort(ConvRow, &none, {}, convNewerFirst);
    try t.expectEqual(@as(usize, 0), none.len);
}

test "the host default fills each role on its own, and never mixes a pair" {
    const t = std.testing;

    // The regression this guards: a client that picked its own coding model still gets the host's
    // thinking and prompting roles. Evaluated per-request instead of per-role, both came back blank.
    const think = roleDefault("", "", "host-think", "https://think.example/v1");
    try t.expectEqualStrings("host-think", think.model);
    try t.expectEqualStrings("https://think.example/v1", think.base_url);

    // A role the client DID fill is never touched, base URL and all.
    const mine = roleDefault("mine", "http://127.0.0.1:11434/v1", "host-think", "https://think.example/v1");
    try t.expectEqualStrings("mine", mine.model);
    try t.expectEqualStrings("http://127.0.0.1:11434/v1", mine.base_url);

    // Half a pair from the client means the default stays out entirely — a host model on a user's
    // endpoint is the 404 that reads like a broken model.
    const half = roleDefault("", "http://127.0.0.1:11434/v1", "host-think", "https://think.example/v1");
    try t.expectEqualStrings("", half.model);
    try t.expectEqualStrings("http://127.0.0.1:11434/v1", half.base_url);

    // No host role configured: stays blank, and ModelTrio.pick falls it back to coding.
    const unset = roleDefault("", "", "", "");
    try t.expectEqualStrings("", unset.model);
}

// ---------------------------------------------------------------------------
// handler tests — see harness/TESTING.md. This module is addressed differently from the swarm
// routes: a conversation's path is built from the CALLER'S OWN uid plus `safeSeg(id)`, so there is
// no uid field to compare — the isolation IS the id filter. That makes safeSeg the security
// boundary, and these tests treat it as one.
// ---------------------------------------------------------------------------

const Handler = *const fn (*App, *httpz.Request, *httpz.Response) anyerror!void;

const CHAT_ROUTES = [_]struct { name: []const u8, f: Handler }{
    .{ .name = "listConvs", .f = listConvs },
    .{ .name = "getConv", .f = getConv },
    .{ .name = "deleteConv", .f = deleteConv },
    .{ .name = "convEvents", .f = convEvents },
    .{ .name = "convFamily", .f = convFamily },
    .{ .name = "postMessage", .f = postMessage },
    .{ .name = "toolResult", .f = toolResult },
    .{ .name = "chatControl", .f = chatControl },
    .{ .name = "convFiles", .f = convFiles },
    .{ .name = "convFile", .f = convFile },
};

test "exhaustiveness: every chat route in this file is covered by the auth sweep" {
    const SRC = @embedFile("service.zig");
    var it = std.mem.splitScalar(u8, SRC, '\n');
    var found: usize = 0;
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "pub fn ")) continue;
        if (std.mem.indexOf(u8, line, "*httpz.Request") == null) continue; // handlers only
        const open = std.mem.indexOfScalar(u8, line, '(') orelse continue;
        const name = line["pub fn ".len..open];
        found += 1;
        var listed = false;
        for (CHAT_ROUTES) |r| {
            if (std.mem.eql(u8, r.name, name)) {
                listed = true;
                break;
            }
        }
        if (!listed) {
            std.debug.print("\nchat route '{s}' is not in CHAT_ROUTES — add it to the auth sweep\n", .{name});
            return error.UnsweptRoute;
        }
    }
    try std.testing.expectEqual(CHAT_ROUTES.len, found);
}

test "no conversation route serves an anonymous caller" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(gpa, io, "zig-chatsvc-gate-tmp");
    defer ta.deinit();

    for (CHAT_ROUTES) |r| {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.param("id", "c0ffee");
        try r.f(&ta.app, web.req, web.res);
        web.expectStatus(401) catch |e| {
            // postMessage answers 501 first when VEIL_CHAT_BACKEND=0 — that is deliberate and
            // documented, but it must not be how a stranger gets past the gate in a normal server.
            std.debug.print("\n{s} answered a stranger with {d}\n", .{ r.name, web.res.status });
            return e;
        };
    }
}

test "safeSeg is the isolation boundary: no conversation id can name another user's directory" {
    // The conv path is `{data}/u{uid}/_chat/convs/{safeSeg(id)}` with uid taken from the SESSION, so
    // a hostile id is the only way to aim at someone else's tree. safeSeg answers "" for anything
    // outside [A-Za-z0-9_-], and every caller treats "" as not-found.
    const ESCAPES = [_][]const u8{
        "../u2/_chat/convs/theirs",
        "..\\u2",
        "a/../../u2",
        "/etc/passwd",
        ".",
        "..",
        "conv id with spaces",
        "sneaky\x00null",
        "sneaky\nnewline",
        "",
        "   ",
        "a" ** 65, // past the 64-char cap
    };
    for (ESCAPES) |bad| try std.testing.expectEqualStrings("", safeSeg(bad));

    // …while ordinary ids survive untouched, including the surrounding whitespace a client may send.
    try std.testing.expectEqualStrings("c0ffee", safeSeg("c0ffee"));
    try std.testing.expectEqualStrings("c0ffee", safeSeg("  c0ffee\n"));
    try std.testing.expectEqualStrings("a_b-c", safeSeg("a_b-c"));
    try std.testing.expectEqualStrings("a" ** 64, safeSeg("a" ** 64)); // exactly at the cap
}

test "safeSeg's twin in chat/tools.zig has not drifted from this one" {
    // Two copies of the same allowlist guard the same directory tree from different entry points
    // (the REST routes here, the shared tool endpoint there). A rule relaxed in one and not the
    // other is a hole, so the copies are compared behaviourally rather than by eye.
    const tools_safeSeg = @import("tools.zig").safeSegForTest;
    const CASES = [_][]const u8{
        "c0ffee",  "  c0ffee\n",  "a_b-c",      "../u2/_chat",
        "..",      "/etc/passwd", "with space", "",
        "a" ** 64, "a" ** 65,     "tab\there",  "semi;colon",
    };
    for (CASES) |c| try std.testing.expectEqualStrings(safeSeg(c), tools_safeSeg(c));
}

// ---------------------------------------------------------------------------
// tests — MALFORMED IS THE CALLER'S FAULT, and the status code has to say so. A wrong-typed field is the
// single most common way a client gets a body wrong, and it used to answer 500: the caller is told the
// server broke, retries the same broken request because a 5xx reads as transient, and their typo lands in
// this server's error rate. These pin 400 on the shapes that actually occur, and — the load-bearing half —
// that a rejected body starts NO TURN. A handler that answered 400 after already spawning work would look
// correct here and be worse than the bug.
// ---------------------------------------------------------------------------

test "a malformed message body is 400, not 500, and never starts a turn" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(gpa, io, "zig-chatsvc-badbody-tmp");
    defer ta.deinit();

    ta.auth.register("bad@body.test", "correct horse battery") catch return error.SkipZigTest;
    const token = ta.auth.login("bad@body.test", "correct horse battery") catch return error.SkipZigTest;
    defer gpa.free(token);
    const cookie = try std.fmt.allocPrint(gpa, http.COOKIE ++ "={s}", .{token});
    defer gpa.free(cookie);

    // Every one of these is a CLIENT mistake. None is a server fault, so none may be a 5xx.
    const bad = [_][]const u8{
        "", // no body at all
        "not json",
        "[1,2,3]", // valid JSON, wrong shape
        "{\"text\":\"hello there, a real message\",\"loop\":\"x\"}", // wrong type, u8 field
        "{\"text\":\"hello there, a real message\",\"tool_client\":\"x\"}", // wrong type, bool field
        "{\"text\":\"hello there, a real message\",\"fast\":\"yes\"}", // wrong type, the newest bool field
        "{\"text\":123}", // wrong type, the required field itself
        "{\"text\":\"hello there, a real message\"", // truncated mid-object
    };
    for (bad) |b| {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", cookie);
        web.param("id", "badbody");
        if (b.len > 0) web.body(b);
        try postMessage(&ta.app, web.req, web.res);
        // 400 specifically. A 501 (backend disabled) would also be "not 500" and would silently hollow
        // this test out, so assert the exact code rather than a range.
        if (web.res.status != 400) {
            std.debug.print("\nmalformed body {s} answered {d}, not 400\n", .{ b, web.res.status });
            return error.MalformedBodyNot400;
        }
    }

    // AND NOTHING RAN. A rejected body must not leave a claimed turn slot behind — if it did, the
    // conversation would answer 409 "already running" forever after one bad request.
    switch (chat_engine.beginTurn(io, "badbody", 1)) {
        .ok => chat_engine.endTurn(io, "badbody"), // free: no turn was ever claimed, which is the point
        else => return error.MalformedBodyClaimedATurn,
    }
}

test "the sub-chat gate today: a branch of a branch and a branch of an unknown primary are 400, and neither mints a conversation" {
    // A GOLDEN of today's gate, pinned before the family view reads the same id grammar. It skips without
    // bin/neuron.exe (no account can be made), like the malformed-body test above.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const root = "zig-chatsvc-subgate-tmp";
    var ta = try http.testApp(gpa, io, root);
    defer ta.deinit();

    ta.auth.register("sub@gate.test", "correct horse battery") catch return error.SkipZigTest;
    const token = ta.auth.login("sub@gate.test", "correct horse battery") catch return error.SkipZigTest;
    defer gpa.free(token);
    const cookie = try std.fmt.allocPrint(gpa, http.COOKIE ++ "={s}", .{token});
    defer gpa.free(cookie);
    const uid = (ta.auth.whoami(token) orelse return error.TestUnexpectedResult).id;
    // the nested case has a real primary AND a real first-level branch on disk, so only the nesting refuses it
    for ([_][]const u8{ "a", "a__s1" }) |c| {
        const d = try std.fmt.allocPrint(gpa, "{s}/u{d}/_chat/convs/{s}", .{ root, uid, c });
        defer gpa.free(d);
        _ = try std.Io.Dir.cwd().createDirPathStatus(io, d, .default_dir);
    }

    const Case = struct { id: []const u8, body: []const u8 };
    for ([_]Case{
        .{ .id = "a__s1__s2", .body = "{\"ok\":false,\"err\":\"a sub-chat cannot branch again — branch from the primary chat\"}" },
        .{ .id = "nope__s1", .body = "{\"ok\":false,\"err\":\"unknown primary chat for this sub-chat\"}" },
    }) |c| {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", cookie);
        web.param("id", c.id);
        web.body("{\"text\":\"hello there, a real message\"}");
        try postMessage(&ta.app, web.req, web.res);
        try web.expectStatus(400);
        try web.expectBody(c.body);
        // nothing minted, nothing claimed
        const d = try std.fmt.allocPrint(gpa, "{s}/u{d}/_chat/convs/{s}", .{ root, uid, c.id });
        defer gpa.free(d);
        if (std.Io.Dir.cwd().access(io, d, .{})) |_| return error.GateMintedAConversation else |_| {}
        switch (chat_engine.beginTurn(io, c.id, uid)) {
            .ok => chat_engine.endTurn(io, c.id),
            else => return error.GateClaimedATurn,
        }
    }
}

test "the family route: 404 after auth while NL_FAMILY_VIEW is unset or off, the family's members when it is on, and it writes nothing" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const root = "zig-chatsvc-family-tmp";
    var ta = try http.testApp(gpa, io, root);
    defer ta.deinit();

    ta.auth.register("fam@view.test", "correct horse battery") catch return error.SkipZigTest;
    const token = ta.auth.login("fam@view.test", "correct horse battery") catch return error.SkipZigTest;
    defer gpa.free(token);
    const cookie = try std.fmt.allocPrint(gpa, http.COOKIE ++ "={s}", .{token});
    defer gpa.free(cookie);
    const uid = (ta.auth.whoami(token) orelse return error.TestUnexpectedResult).id;

    const files = [_]struct { conv: []const u8, name: []const u8, data: []const u8 }{
        .{ .conv = "fv1", .name = "messages.jsonl", .data = "{\"role\":\"user\",\"content\":\"Map the harbour charts.\",\"kind\":\"user\",\"ts\":1}\n" ++
            "{\"role\":\"assistant\",\"content\":\"Charted the north quay.\",\"kind\":\"veil\",\"ts\":2}\n" },
        .{ .conv = "fv1", .name = "events.jsonl", .data = "{\"kind\":\"status\",\"text\":\"thinking\"}\n{\"kind\":\"done\"}\n" },
        .{ .conv = "fv1__s2", .name = "messages.jsonl", .data = "{\"role\":\"user\",\"content\":\"Sound the channel.\",\"kind\":\"user\",\"ts\":3}\n" ++
            "{\"role\":\"assistant\",\"content\":\"first pass\",\"kind\":\"veil\",\"ts\":4}\n" },
        .{ .conv = "fv1__s2", .name = "events.jsonl", .data = "{\"kind\":\"error\",\"err\":\"provider said no\"}\n{\"kind\":\"done\"}\n" },
    };
    for (files) |f| {
        const d = try std.fmt.allocPrint(gpa, "{s}/u{d}/_chat/convs/{s}", .{ root, uid, f.conv });
        defer gpa.free(d);
        _ = try std.Io.Dir.cwd().createDirPathStatus(io, d, .default_dir);
        const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ d, f.name });
        defer gpa.free(p);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = f.data });
    }
    const NOT_FOUND = "{\"ok\":false,\"err\":\"not found\"}";
    const FAMILY = "{\"ok\":true,\"root\":\"fv1\",\"members\":[" ++
        "{\"conv\":\"fv1\",\"status\":\"finished\",\"title\":\"Map the harbour charts.\",\"answer\":\"Charted the north quay.\"}," ++
        "{\"conv\":\"fv1__s2\",\"status\":\"failed\",\"title\":\"Sound the channel.\",\"answer\":\"first pass\"}]}";

    const Case = struct { flag: ?[]const u8, id: []const u8, status: u16, body: []const u8 };
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("NL_FAMILY_MSG", "0"); // these rows read NL_FAMILY_VIEW alone: the ledger (on when unset) is set off
    for ([_]Case{
        // no server env at all (row 0), then the flag set to each off value
        .{ .flag = null, .id = "fv1", .status = 404, .body = NOT_FOUND },
        .{ .flag = "", .id = "fv1", .status = 404, .body = NOT_FOUND },
        .{ .flag = "0", .id = "fv1", .status = 404, .body = NOT_FOUND },
        .{ .flag = "off", .id = "fv1", .status = 404, .body = NOT_FOUND },
        .{ .flag = "1", .id = "fv1", .status = 200, .body = FAMILY },
        .{ .flag = "1", .id = "fv1__s2", .status = 200, .body = FAMILY }, // asked from a member: the same family
        .{ .flag = "1", .id = "fv1__s4", .status = 200, .body = FAMILY }, // a slot with no dir: still the family
        .{ .flag = "1", .id = "fv1__s1__s2", .status = 404, .body = NOT_FOUND }, // a branch of a branch
        .{ .flag = "1", .id = "absent", .status = 404, .body = NOT_FOUND },
        .{ .flag = "1", .id = "../fv1", .status = 404, .body = NOT_FOUND },
    }, 0..) |c, i| {
        if (i == 0) {
            ta.sup.parent_env = null;
        } else {
            try env.put("NL_FAMILY_VIEW", c.flag orelse ""); // "" is SET and empty: an off value, like "0" and "off"
            ta.sup.parent_env = &env;
        }
        defer ta.sup.parent_env = null;
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", cookie);
        web.param("id", c.id);
        try convFamily(&ta.app, web.req, web.res);
        errdefer std.debug.print("\nfamily route, flag {?s}, id {s}: {d}\n", .{ c.flag, c.id, web.res.status });
        try web.expectStatus(c.status);
        try web.expectBody(c.body);
    }
    // THE DEFAULT (since 2026-11-19): a server env with NO family variable in it answers, ledger included, exactly
    // as with every flag set on
    {
        _ = env.swapRemove("NL_FAMILY_VIEW");
        _ = env.swapRemove("NL_FAMILY_MSG");
        ta.sup.parent_env = &env;
        defer ta.sup.parent_env = null;
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", cookie);
        web.param("id", "fv1");
        try convFamily(&ta.app, web.req, web.res);
        try web.expectStatus(200);
        try web.expectBody(FAMILY[0 .. FAMILY.len - 1] ++ ",\"log\":[]}");
    }
    // NL_FAMILY_MSG on beside it: the same members, and the ledger's records after them (none written here)
    {
        try env.put("NL_FAMILY_VIEW", "1");
        try env.put("NL_FAMILY_MSG", "1");
        ta.sup.parent_env = &env;
        defer ta.sup.parent_env = null;
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", cookie);
        web.param("id", "fv1");
        try convFamily(&ta.app, web.req, web.res);
        try web.expectStatus(200);
        try web.expectBody(FAMILY[0 .. FAMILY.len - 1] ++ ",\"log\":[]}");
    }
    // read-only: every file is byte-identical and no member dir was made
    for (files) |f| {
        const p = try std.fmt.allocPrint(gpa, "{s}/u{d}/_chat/convs/{s}/{s}", .{ root, uid, f.conv, f.name });
        defer gpa.free(p);
        const got = try std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(1 << 16));
        defer gpa.free(got);
        try std.testing.expectEqualStrings(f.data, got);
    }
    for ([_][]const u8{ "fv1__s1", "fv1__s4", "absent" }) |c| {
        const d = try std.fmt.allocPrint(gpa, "{s}/u{d}/_chat/convs/{s}", .{ root, uid, c });
        defer gpa.free(d);
        if (std.Io.Dir.cwd().access(io, d, .{})) |_| return error.FamilyRouteMadeADir else |_| {}
    }
}
