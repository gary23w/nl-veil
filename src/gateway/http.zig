//! HTTP layer shared context — the `App` wiring struct plus the auth / JSON / error helpers every handler uses.

const std = @import("std");
const builtin = @import("builtin");
const httpz = @import("httpz");
const auth_core = @import("../auth/auth_core.zig");
// The recipe-tool registry (admin-authored data recipes). Imported for its type only — http.zig holds the
// live handle so the admin routes and the turn executor share ONE registry. recipes.zig depends on nothing
// but std, so this adds no import cycle.
const recipes = @import("../worker/recipes.zig");
// The user-extension (plugin) + theme-workspace registry. Imported for its type only; like recipes it is
// held as a live pointer so the chat engine hooks, the tool executor, and the /themes + /plugins routes all
// read ONE registry. plug/plugins.zig imports the mcp client + lua + theme under src/plug — no cycle back
// into http.zig.
const plugins = @import("../plug/plugins.zig");

pub const Auth = auth_core.Auth;
pub const User = auth_core.User;
pub const Supervisor = @import("../worker/control/supervisor.zig").Supervisor;
pub const AuditLog = @import("../obs/audit_log.zig").AuditLog;
pub const LoginGuard = @import("../auth/login_guard.zig").LoginGuard;
pub const KeyVault = @import("../config/key_vault.zig").KeyVault;
pub const NeuronLedger = @import("../plan/neurons.zig").NeuronLedger;
pub const ApiKeys = @import("../auth/api_keys.zig").ApiKeys;
pub const ServerConfig = @import("../config/server_config.zig").ServerConfig;

pub const COOKIE = "nl_sess";

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    auth: *Auth,
    sup: *Supervisor,
    audit: *AuditLog,
    login_guard: *LoginGuard,
    vault: *KeyVault,
    data: []const u8,
    server_key: [32]u8,
    open_registration: bool = false,
    cf_account_id: []const u8 = "",
    workers_ai_token: []const u8 = "",
    retention_days: u32 = 14,
    production: bool = false,
    // SERVER-SET DEFAULT MODEL, and anything else the admin owns at runtime. Live, mutex-guarded and
    // persisted — see config/server_config.zig. It used to be two frozen strings read from the
    // environment at boot, which meant a restart to change a dropdown's worth of state.
    cfg: *ServerConfig,
    // The live recipe-tool registry, loaded once at startup from {data}/tools/ and hot-swapped (never freed in
    // place) when an admin authors or deletes a recipe. The admin routes (admin/admin_service.zig) rebuild and
    // swap this pointer; the turn executor reads it to resolve a sandboxed caller's granted recipe tools. It is
    // a pointer so a reload is an atomic swap: a turn that captured the old pointer keeps reading a valid
    // registry rather than one being mutated underfoot. Built by admin_service.buildRegistry — the one place
    // that knows the recipe dir and the built-in-name predicate the loader needs.
    recipes: *recipes.Registry,
    // The live plugin + theme registry, loaded once at startup from {data}/plugins and {data}/themes.
    // Null-safe everywhere it is read (engine hooks, tool dispatch, /api routes) so the whole feature is
    // INERT until wired — a server built without ever calling plugins.loadAll behaves exactly as before.
    // Reload is an atomic pointer swap (plugins.swap); a turn that captured the old pointer keeps reading a
    // valid registry, same discipline as `recipes`.
    plugs: ?*plugins.Registry = null,
    ledger: ?*NeuronLedger = null,
    keys: ?*ApiKeys = null,
    // Cloudflare OAuth (self-managed public client). Enabled only when cf_oauth_client_id is non-empty; all
    // fields are overridable from the environment in main() so a deployment registers its own client without a
    // rebuild. The redirect must match one registered on the OAuth client (localhost is allowed for it).
    cf_oauth_client_id: []const u8 = "",
    cf_oauth_scopes: []const u8 = CF_OAUTH_SCOPES_DEFAULT,
    cf_oauth_redirect: []const u8 = "http://localhost:8787/api/v1/oauth/cloudflare/callback",
    // The Agent Garrett sign-in (config/garrett_oauth.zig): the service's authorization server, and this
    // server's loopback callback on the port it serves (main.zig).
    garrett_oauth_issuer: []const u8 = "https://agent.garrettstimpson.ca/oauth/desktop",
    garrett_oauth_redirect: []const u8 = "http://127.0.0.1:8787/api/v1/oauth/garrett/callback",
    /// Where the signed-in tool calls go: the resource the tokens name, unless a test points it at a stand-in.
    garrett_mcp_url: []const u8 = "https://api.garrettstimpson.ca/desktop/mcp",
    /// A plan whose limits this server's model requests ask to be answered under (NL_GARRETT_PLAN_PREVIEW: chat, agent,
    /// security or max), so an operator's own runs meet a customer's caps. The service ignores it for anyone who is not
    /// an operator (config/garrett_model.zig). Empty: none.
    garrett_plan_preview: []const u8 = "",
    /// Swarms and tater-tots start only for an Agent Garrett membership (config/garrett_account.zig
    /// `standing`). The running server turns this on; an App built by a test leaves it off.
    membership_gate: bool = false,
    /// The port this server listens on, for the address its own turns reach the model relay at
    /// (config/garrett_model.zig). 0 on an App built by a test.
    serve_port: u16 = 0,
    /// Non-empty: why the browser login cannot finish on this server (main.zig: app mode moved off the port the
    /// OAuth client's one registered redirect names). status reports it and start refuses with it.
    cf_oauth_blocked: []const u8 = "",
    cf_oauth_auth_url: []const u8 = "https://dash.cloudflare.com/oauth2/auth",
    cf_oauth_token_url: []const u8 = "https://dash.cloudflare.com/oauth2/token",
    cf_oauth_accounts_url: []const u8 = "https://api.cloudflare.com/client/v4/accounts",
    /// Where the cf_ tool belt sends its calls. Overridable from NL_CF_API_ROOT in main(), but ONLY to a
    /// loopback address (cftools.isLoopbackRoot): the belt carries the user's OAuth bearer, and a
    /// simulation stand-in on the same machine is the one place that may receive it besides Cloudflare.
    cf_api_root: []const u8 = "https://api.cloudflare.com/client/v4",
};

/// The consent this login asks for, ONE definition (main.zig's env fallback reads it too; the registered
/// client must DECLARE every id here — see cf_oauth.DEFAULT_CLIENT_ID for the recipe).
///
/// REQUIRED vs OPTIONAL is set on the client, not here. Only four are required — account-settings.read,
/// user-details.read and ai.read/ai.write, the minimum to identify the account and run Workers AI — so a
/// user who just wants chat sees a short consent screen and can DECLINE the whole build-and-deploy half
/// and still log in. A declined scope is not a crash: Cloudflare refuses that call and cftools hands the
/// model Cloudflare's own sentence, which is the one a user can act on.
///
/// EVERY ID BELOW WAS PROBED LIVE against the registered client (2026-08-30) — Hydra rejects the whole
/// authorize request naming the FIRST bad scope, so one wrong id here breaks login outright and guessing
/// is not acceptable. Two lessons from that probe worth keeping: the slugs are Cloudflare's internal
/// permission-group names, not a mechanical hyphenation of the dashboard label ("Workers AI" is ai.*,
/// "Workers R2 Storage" is workers-r2.*, "Workers" is workers-scripts.*), and the colon-style bootstrap
/// ids a first-party client uses (account:read, user:read) are REFUSED for a self-managed one.
///
/// PAGES IS page.read / page.write — SINGULAR. Four plural guesses (pages.read, pages.write,
/// pages.metadata_read, pages-projects.write) were each refused before the catalog settled it, which is
/// the whole argument for looking an id up instead of deriving it: Cloudflare's canonical catalog is
/// mirrored at github.com/cloudflare/mcp src/auth/derived-oauth-scopes.json (id -> friendly name), and
/// the authoritative live copy is an authenticated GET /client/v4/oauth/scopes.
/// TUNNEL SCOPES (2026-09-02, all optional, declared on the client the same day): argotunnel.* is
/// "Cloudflare Tunnel" (the dashboard labels it "Argo Tunnel (Legacy)"), dns.* / zone.read give the
/// tunnel its hostname, zone-access.* / access-org.read put an owner-only Access policy in front of it.
/// ZONE-access, probed live on 2026-09-02: the dashboard row "Access: Apps and Policies" registers the
/// zone-level ids, and the account-level access.read / access.write are refused by Hydra outright - so
/// cf_tunnel creates its Access application under /zones/{zone}/access/apps, which a named tunnel always
/// has a zone for.
/// A login that pre-dates them simply lacks them; config/cf_tunnel.zig turns the resulting refusal
/// into "log in again to grant the tunnel permissions".
/// EVERY id here must be one the registered client is allowed to request: Cloudflare's authorize endpoint
/// refuses the WHOLE request (error=invalid_scope, naming the first bad id) when any one is not, so a single
/// ungranted scope breaks the login for every machine that still has to consent. containers.read /
/// containers.write sat at the head of this list from v1.1.12 (76e9df11) without the client ever being
/// granted them, and nothing in the tree used them; probed 2026-10-21 against the live authorize endpoint,
/// each answered "The OAuth 2.0 Client is not allowed to request scope 'containers.read'", and the list
/// without them reached the state check (the probe's next gate). A machine already holding a refresh token
/// never re-consents, which is why the break only showed on a fresh install (v1.1.25, Edge).
/// workers-scripts.bind went the same way on 2026-11-13: Cloudflare's scope catalogue no longer has the id, so
/// saving the client's edit form dropped it from the client, and the probe then answered invalid_scope for it.
/// Nothing in the tree used it.
pub const CF_OAUTH_SCOPES_DEFAULT = "ai.read ai.write workers-r2.read workers-r2.write user-details.read account-settings.read offline_access workers-scripts.read workers-scripts.write page.read page.write d1.read d1.write workers-kv-storage.read workers-kv-storage.write queues.read queues.write vectorize.read vectorize.write workers-routes.read workers-routes.write workers-tail.read workers-observability.read argotunnel.read argotunnel.write dns.read dns.write zone.read zone-access.read zone-access.write access-org.read";

pub fn metered(app: *App, u: User) bool {
    return app.production and app.ledger != null and !app.auth.isAdmin(u);
}

pub fn requireUser(app: *App, req: *httpz.Request, res: *httpz.Response) ?User {
    // BANNED IS CHECKED HERE, on BOTH paths. setBanned drops the user's sessions, which closed the
    // cookie door — but an API key is verified straight against the key store and userById returns the
    // record regardless of `banned`, so a banned account holding an nlk_ key kept full access and ban
    // was not actually a moderation primitive. Login already refuses a banned user (auth_core:172);
    // this is the same refusal for a request that arrives already holding a credential.
    if (sessionToken(req)) |tok| if (app.auth.whoami(tok)) |u| {
        if (u.banned) {
            forbidden(res, "this account is suspended") catch {};
            return null;
        }
        return u;
    };
    if (app.keys) |ks| if (apiKeyFromReq(req)) |k| if (ks.verify(k)) |uid| if (app.auth.userById(uid)) |u| {
        if (u.banned) {
            forbidden(res, "this account is suspended") catch {};
            return null;
        }
        return u;
    };
    unauth(res) catch {};
    return null;
}

fn forbidden(res: *httpz.Response, msg: []const u8) !void {
    res.status = 403;
    try res.json(.{ .ok = false, .err = msg }, .{});
}

pub fn apiKeyFromReq(req: *httpz.Request) ?[]const u8 {
    const h = req.header("authorization") orelse req.header("Authorization") orelse return null;
    const bearer = "Bearer ";
    const tok = if (std.mem.startsWith(u8, h, bearer)) std.mem.trim(u8, h[bearer.len..], " ") else std.mem.trim(u8, h, " ");
    return if (std.mem.startsWith(u8, tok, "nlk_")) tok else null;
}

/// True when the request reached this process through a reverse proxy or a Cloudflare Tunnel rather than
/// straight from its socket peer. A tunnel's connector runs ON this machine, so every tunneled request has a
/// loopback peer address — and every decision that used to mean "on this machine" (the browser relay's
/// pair, the login guard's buckets) would have applied to the whole internet the moment a tunnel came up.
/// The headers cloudflared and every proxy add cannot be REMOVED by a remote client, so their presence is a
/// safe reason to deny locality; a local client that adds them only makes itself less trusted.
pub fn viaProxy(req: *httpz.Request) bool {
    return req.header("cf-connecting-ip") != null or req.header("x-forwarded-for") != null or req.header("cf-ray") != null;
}

fn isLoopbackPeer(addr: std.Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| blk: {
            const loopback = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
            const mapped_prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
            break :blk std.mem.eql(u8, &a.bytes, &loopback) or
                (std.mem.eql(u8, a.bytes[0..12], &mapped_prefix) and a.bytes[12] == 127);
        },
    };
}

/// The address to rate-limit by: accept the visitor IP header only from a loopback socket peer,
/// else use the peer. A direct network client can supply its own cf-connecting-ip header. A local
/// proxy must overwrite that header rather than forward a value supplied by its client.
/// Through a tunnel every visitor shares one loopback peer, and a guard bucketed on that would
/// lock the owner out on the first stranger's five bad passwords.
pub fn clientAddress(req: *httpz.Request) std.Io.net.IpAddress {
    if (isLoopbackPeer(req.address)) {
        if (req.header("cf-connecting-ip")) |raw| {
            const t = std.mem.trim(u8, raw, " \t");
            if (std.Io.net.IpAddress.parse(t, 0)) |a| return a else |_| {}
        }
    }
    return req.address;
}

test "viaProxy / clientAddress: a tunneled request is never local, and is bucketed on its real IP" {
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.req.address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 40000 } };
    try std.testing.expect(!viaProxy(web.req));
    try std.testing.expectEqual(@as(u8, 127), clientAddress(web.req).ip4.bytes[0]);
    web.header("cf-connecting-ip", "203.0.113.9");
    try std.testing.expect(viaProxy(web.req));
    const a = clientAddress(web.req);
    try std.testing.expectEqual(@as(u8, 203), a.ip4.bytes[0]);
    try std.testing.expectEqual(@as(u8, 9), a.ip4.bytes[3]);
}

test "clientAddress: a direct peer cannot choose its login throttle bucket" {
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.req.address = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 8 }, .port = 40000 } };
    web.header("cf-connecting-ip", "203.0.113.9");
    try std.testing.expect(viaProxy(web.req));
    const a = clientAddress(web.req);
    try std.testing.expectEqual(@as(u8, 192), a.ip4.bytes[0]);
    try std.testing.expectEqual(@as(u8, 8), a.ip4.bytes[3]);
}

test "clientAddress: an IPv6 loopback tunnel uses the visitor address" {
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.req.address = try std.Io.net.IpAddress.parse("::1", 40000);
    web.header("cf-connecting-ip", "203.0.113.9");
    const a = clientAddress(web.req);
    try std.testing.expectEqual(@as(u8, 203), a.ip4.bytes[0]);
    try std.testing.expectEqual(@as(u8, 9), a.ip4.bytes[3]);
}

pub fn requireAdmin(app: *App, req: *httpz.Request, res: *httpz.Response) ?User {
    const u = requireUser(app, req, res) orelse return null;
    if (!app.auth.isAdmin(u)) {
        unauth(res) catch {};
        return null;
    }
    return u;
}

pub fn sessionToken(req: *httpz.Request) ?[]const u8 {
    const cookie = req.header("cookie") orelse req.header("Cookie") orelse return null;
    var it = std.mem.splitScalar(u8, cookie, ';');
    while (it.next()) |part| {
        const p = std.mem.trim(u8, part, " ");
        if (std.mem.startsWith(u8, p, COOKIE ++ "=")) return p[COOKIE.len + 1 ..];
    }
    return null;
}

/// Append `data` to `path` as an O(1) positioned write at end-of-file: open-or-create WITHOUT truncating, no
/// whole-file rewrite. The file grows monotonically, so a byte-cursor reader (the events poller) never sees it
/// shrink. Zig 0.16 has no O_APPEND (CreateFileOptions has no append mode), so this emulates it with
/// statFile-then-writePositionalAll — correct only for ONE writer at a time. The per-path lock stripe makes the
/// stat→write pair atomic across threads: control.jsonl in particular has multiple writers (the /control
/// endpoint + the detached turn thread), and without the lock two racing appends read the same offset and
/// clobber each other. STRIPED, not process-wide: one global mutex serialized every append in the process —
/// every concurrent conversation's event frames queued behind whichever file the filesystem was slowest on
/// (an AV scan or sync-client touch stalls ONE file for seconds), coupling unrelated turns into one convoy.
/// Same-path appends still fully exclude each other; distinct paths only collide on a stripe hash collision,
/// which merely coarsens the lock. (The worker has its own appendFile; this covers gateway/chat/control.)
var append_mtxs: [16]std.Io.Mutex = @splat(.init);

fn appendStripe(path: []const u8) *std.Io.Mutex {
    return &append_mtxs[std.hash.Wyhash.hash(0, path) & (append_mtxs.len - 1)];
}

/// Hold `path`'s append stripe across a caller's own read-modify-write of that append-log file. A whole-file
/// rewrite (e.g. dropping a durable-memory line) must be mutually exclusive with appendFile on the SAME path:
/// without this a concurrent append that lands between the rewrite's read and its write is clobbered. The
/// caller MUST NOT call appendFile on that path while holding it (std.Io.Mutex is non-reentrant → deadlock);
/// do the read + writeFile directly, then unlock with the same path.
pub fn appendLock(io: std.Io, path: []const u8) void {
    appendStripe(path).lockUncancelable(io);
}
pub fn appendUnlock(io: std.Io, path: []const u8) void {
    appendStripe(path).unlock(io);
}

pub fn appendFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    _ = alloc; // no scratch buffer needed for a positioned append
    const mtx = appendStripe(path);
    mtx.lockUncancelable(io);
    defer mtx.unlock(io);
    const dir = std.Io.Dir.cwd();
    // The end-of-file offset MUST come from statFile of the path, NOT `f.length()` on a freshly
    // createFile(.truncate=false) handle — that returns 0 here (Windows/Io), so every write would land at offset
    // 0 and clobber the previous frame. ONLY FileNotFound legitimately means offset 0 (a new file); any OTHER
    // stat error (transient sharing violation, AV scan window, READ-denied ACL) must NOT collapse to 0 — that
    // clobbers an existing file. Skip the append on such an error (callers `catch {}`): a dropped frame is
    // recoverable, a clobbered durable-log head is not.
    const end: u64 = if (dir.statFile(io, path, .{})) |st| st.size else |e| switch (e) {
        error.FileNotFound => 0,
        else => return e,
    };
    const f = try dir.createFile(io, path, .{ .truncate = false }); // create if missing; open-at-0 without truncating if it exists
    defer f.close(io);
    try f.writePositionalAll(io, data, end);
}

pub fn jstr(gpa: std.mem.Allocator, list: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try list.append(gpa, '"');
    for (s) |c| switch (c) {
        '"' => try list.appendSlice(gpa, "\\\""),
        '\\' => try list.appendSlice(gpa, "\\\\"),
        '\n' => try list.appendSlice(gpa, "\\n"),
        '\r' => try list.appendSlice(gpa, "\\r"),
        '\t' => try list.appendSlice(gpa, "\\t"),
        else => if (c < 0x20) {
            var b: [6]u8 = undefined;
            try list.appendSlice(gpa, std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch "");
        } else try list.append(gpa, c),
    };
    try list.append(gpa, '"');
}

pub fn badReq(res: *httpz.Response, msg: []const u8) !void {
    res.status = 400;
    try res.json(.{ .ok = false, .err = msg }, .{});
}
pub fn capErr(res: *httpz.Response, msg: []const u8) !void {
    res.status = 429;
    try res.json(.{ .ok = false, .err = msg }, .{});
}
pub fn notFound(res: *httpz.Response) !void {
    res.status = 404;
    try res.json(.{ .ok = false, .err = "not found" }, .{});
}
pub fn serverErr(res: *httpz.Response, msg: []const u8) !void {
    res.status = 500;
    try res.json(.{ .ok = false, .err = msg }, .{});
}
pub fn unauth(res: *httpz.Response) !void {
    res.status = 401;
    try res.json(.{ .ok = false, .err = "unauthorized" }, .{});
}
pub fn authErr(res: *httpz.Response, e: anyerror) !void {
    res.status = switch (e) {
        error.EmailTaken => @as(u16, 409),
        error.BadCredentials => 401,
        else => 400,
    };
    try res.json(.{ .ok = false, .err = @errorName(e) }, .{});
}

// ---------------------------------------------------------------------------
// TEST HARNESS. Handlers all take `*App`, and App wires seven subsystems, which is why every
// handler in this repo was untested and why each increment had to extract a pure helper first
// (worker/evcursor.zig, control/writer's controlLine, plan/parsePlan) to get anything under test.
//
// It turns out to be cheap: every subsystem's init is pure bookkeeping — none of them touch the
// disk or spawn anything until first use, and the neuron-backed ones fail open when the binary
// is absent. So a fully-wired App over a throwaway data dir is just this. Pair it with
// `httpz.testing.init(.{})` for the request/response side:
//
//     var ta = try testApp(std.testing.allocator, io, "zig-myhandler-tmp");
//     defer ta.deinit();
//     var web = httpz.testing.init(.{});
//     defer web.deinit();
//     web.header("authorization", "Bearer nlk_whatever");
//     try std.testing.expect(requireUser(&ta.app, web.req, web.res) == null);
//
// It is HEAP-allocated on purpose: App holds pointers INTO this struct, so it must not move.
// ---------------------------------------------------------------------------

/// TEST ONLY. The environment block a test's `std.Io.Threaded` must be built with whenever
/// anything it drives can reach a child process — which for `testApp` means anything touching the
/// vault, the key store or the user store, since those go through the neuron binary.
///
/// `std.Io.Threaded.init(gpa, .{})` hands children an EMPTY environment: under `zig build test`
/// the binary then comes up with no TEMP and no SystemRoot and every call fails. Auth FAILS OPEN on
/// that (its in-memory maps still work, so register and login appear to succeed) while the vault
/// propagates the error — which surfaces as a mystifying 400 from a handler that should have
/// answered 201. Use this instead of `.{}`:
///
///     var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
pub fn testEnviron() std.process.Environ {
    return if (builtin.os.tag == .windows)
        .{ .block = .global }
    else
        .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
}

pub const TestApp = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []u8,
    /// The neuron db PATH, owned here because `Neuron` stores it by reference — freeing it at the
    /// end of `testApp` left every store call reading freed memory, which surfaced as handlers
    /// answering 400 where they should have answered 201.
    db: []u8,
    auth: Auth,
    sup: Supervisor,
    audit: AuditLog,
    guard: LoginGuard,
    vault: KeyVault,
    cfg: ServerConfig,
    reg: recipes.Registry,
    app: App,

    pub fn deinit(self: *TestApp) void {
        const gpa = self.gpa;
        const io = self.io;
        const root = self.root;
        self.reg.deinit();
        self.vault.deinit();
        self.guard.deinit();
        self.auth.deinit(); // users + sessions, so authenticated tests are leak-free
        gpa.free(self.audit.path); // AuditLog.init allocPrints its path and has no deinit
        gpa.free(self.db);
        gpa.destroy(self);
        std.Io.Dir.cwd().deleteTree(io, root) catch {};
        gpa.free(root);
    }
};

/// TEST ONLY. A fully-wired `App` over a throwaway `root` data dir (created here, deleted by
/// `deinit`). `keys`, `ledger` and `plugs` stay null — a test that needs one sets it. The neuron
/// binary is pointed at the repo's `bin/` so a test CAN go live; tests that need
/// stored state skip when the binary is absent, while production auth and ledger
/// paths now report storage failures or deny metered access.
pub fn testApp(gpa: std.mem.Allocator, io: std.Io, root: []const u8) !*TestApp {
    const Neuron = @import("../worker/neuron/client.zig").Neuron;
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};

    const self = try gpa.create(TestApp);
    errdefer gpa.destroy(self);
    self.gpa = gpa;
    self.io = io;
    self.root = try gpa.dupe(u8, root);
    errdefer gpa.free(self.root);

    self.db = try std.fmt.allocPrint(gpa, "{s}/test.db", .{root});
    const nb = Neuron.init(gpa, io, if (builtin.os.tag == .windows) "bin/neuron.exe" else "bin/neuron", self.db);

    self.auth = Auth.init(gpa, nb);
    self.sup = Supervisor.init(gpa, io, "bin/neuron.exe");
    self.audit = AuditLog.init(gpa, io, self.root);
    self.guard = LoginGuard.init(gpa, io);
    self.vault = KeyVault.init(gpa, io, nb, [_]u8{0x5A} ** 32); // fixed, obviously-fake test key
    self.cfg = ServerConfig.init(gpa, io, self.root);
    self.reg = .{ .arena = std.heap.ArenaAllocator.init(gpa) };

    self.app = .{
        .gpa = gpa,
        .io = io,
        .auth = &self.auth,
        .sup = &self.sup,
        .audit = &self.audit,
        .login_guard = &self.guard,
        .vault = &self.vault,
        .data = self.root,
        .server_key = [_]u8{0x5A} ** 32,
        .cfg = &self.cfg,
        .recipes = &self.reg,
    };
    return self;
}

test "the gate every route depends on: an unauthenticated request is refused, not admitted" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try testApp(gpa, io, "zig-http-app-tmp");
    defer ta.deinit();

    // No credential at all.
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        try std.testing.expect(requireUser(&ta.app, web.req, web.res) == null);
        try web.expectStatus(401);
    }
    // A session cookie that names no session.
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", COOKIE ++ "=not-a-real-session");
        try std.testing.expect(requireUser(&ta.app, web.req, web.res) == null);
        try web.expectStatus(401);
    }
    // A bearer key, with the key store not even wired (app.keys is null) — the API-key arm must
    // not admit anyone just because it cannot check.
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("authorization", "Bearer nlk_0000000000000000000000000000000000000000000000");
        try std.testing.expect(requireUser(&ta.app, web.req, web.res) == null);
        try web.expectStatus(401);
    }
    // requireAdmin is strictly narrower: no user means no admin, and it says 401 too.
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        try std.testing.expect(requireAdmin(&ta.app, web.req, web.res) == null);
        try web.expectStatus(401);
    }
}

// ---------------------------------------------------------------------------
// tests — the two primitives the rest of the server builds its guarantees on:
// jstr (every hand-rolled JSON line in this repo escapes through it) and appendFile
// (every append-log the byte-cursor readers poll). The handler helpers need an httpz
// Request/Response and are left to the endpoints' own coverage.
// ---------------------------------------------------------------------------

/// Escape `s` through jstr and hand back the quoted result (caller frees).
fn jstrAlloc(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(gpa);
    try jstr(gpa, &list, s);
    return list.toOwnedSlice(gpa);
}

test "jstr: the escapes are exactly the ones JSON requires, and control bytes go to \\u" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "", .want = "\"\"" },
        .{ .in = "plain", .want = "\"plain\"" },
        .{ .in = "say \"hi\"", .want = "\"say \\\"hi\\\"\"" },
        .{ .in = "back\\slash", .want = "\"back\\\\slash\"" },
        .{ .in = "two\nlines", .want = "\"two\\nlines\"" },
        .{ .in = "cr\rtab\t", .want = "\"cr\\rtab\\t\"" },
        .{ .in = "\x01\x1f", .want = "\"\\u0001\\u001f\"" }, // other control bytes, never dropped
        .{ .in = "unicode ☃ stays raw", .want = "\"unicode ☃ stays raw\"" }, // >= 0x20 passes through
    };
    for (cases) |c| {
        const got = try jstrAlloc(gpa, c.in);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(c.want, got);
    }
}

test "jstr: hostile input round-trips through a real JSON parser instead of forging structure" {
    const gpa = std.testing.allocator;
    // Each of these is an attempt to break OUT of the string and add fields or records of its own —
    // the swarm control bus, the audit log and the chat event logs are all hand-rolled JSON lines,
    // so this escape is the only thing standing between a user-supplied string and forged structure.
    const hostile = [_][]const u8{
        "\",\"op\":\"stop\",\"x\":\"",
        "}\n{\"op\":\"stop\"}",
        "\\\",\"admin\":true,\"_\":\"",
        "line1\nline2\r\n{\"seq\":999}",
        "\x00\x07 bel and nul",
    };
    for (hostile) |s| {
        const escaped = try jstrAlloc(gpa, s);
        defer gpa.free(escaped);
        // it must still be ONE json string token...
        const doc = try std.fmt.allocPrint(gpa, "{{\"text\":{s},\"after\":1}}", .{escaped});
        defer gpa.free(doc);
        const P = struct { text: []const u8 = "", after: i64 = 0 };
        const parsed = try std.json.parseFromSlice(P, gpa, doc, .{});
        defer parsed.deinit();
        // ...whose value is byte-for-byte what went in, with the trailing field intact
        try std.testing.expectEqualStrings(s, parsed.value.text);
        try std.testing.expectEqual(@as(i64, 1), parsed.value.after);
        // and the escaped form never contains a bare newline that would split the line in two
        try std.testing.expect(std.mem.indexOfScalar(u8, escaped, '\n') == null);
    }
}

test "appendFile: the log only grows, in order, and a byte cursor never has to rewind" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const root = "zig-http-append-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};
    const path = root ++ "/events.jsonl";

    // A missing file is created at offset 0 — the only case allowed to start from nothing.
    try appendFile(io, gpa, path, "{\"i\":0}\n");
    // Every later append lands at end-of-file, so earlier frames survive verbatim.
    try appendFile(io, gpa, path, "{\"i\":1}\n");
    try appendFile(io, gpa, path, "{\"i\":2}\n");

    const all = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(all);
    try std.testing.expectEqualStrings("{\"i\":0}\n{\"i\":1}\n{\"i\":2}\n", all);

    // The property worker/evcursor.zig is written against: size is monotonic, so a reader's byte
    // cursor stays valid and the bytes after it are exactly what was appended since.
    const before = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
    try appendFile(io, gpa, path, "{\"i\":3}\n");
    const after = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
    try std.testing.expect(after > before);
    const tail = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(tail);
    try std.testing.expectEqualStrings("{\"i\":3}\n", tail[@intCast(before)..]);
}

test "appendStripe: a path always maps to its own lock, and the stripe is in range" {
    // Same path -> same mutex is the whole correctness argument for striping (two appends to one
    // file must exclude each other); different paths merely MAY share one, which only coarsens it.
    const a = appendStripe("data/u1/events.jsonl");
    try std.testing.expectEqual(a, appendStripe("data/u1/events.jsonl"));
    try std.testing.expectEqual(a, appendStripe("data/u1/events.jsonl"));

    var seen_distinct = false;
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        var buf: [64]u8 = undefined;
        const p = try std.fmt.bufPrint(&buf, "data/u{d}/control.jsonl", .{i});
        const s = appendStripe(p);
        const idx = (@intFromPtr(s) - @intFromPtr(&append_mtxs[0])) / @sizeOf(std.Io.Mutex);
        try std.testing.expect(idx < append_mtxs.len); // never off the end of the stripe array
        if (s != a) seen_distinct = true;
    }
    try std.testing.expect(seen_distinct); // it really does spread, rather than funnelling into one
}
