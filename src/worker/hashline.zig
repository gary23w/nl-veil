//! HASH-ANCHORED LINE EDITS — the edit addressing scheme that survives weak models and shared files.
//!
//! Text anchors ask a model to re-emit a code line byte-for-byte (models paraphrase; some local chat
//! templates even 500 on braces inside tool args). Bare line numbers drift the moment anyone else edits
//! the file. This scheme gives every line a short copyable tag the model quotes verbatim:
//!
//!     42:abc:rst→const x = load(path);
//!
//! `42` = 1-based line, `abc` = 3 letters of a 32-bit FNV-1a hash of the WHITESPACE-NORMALIZED line
//! (indent/trailing-ws changes don't invalidate; token changes do), `rst` = 3 letters of a fingerprint of
//! the fixed 8-line chunk containing the line (so edits NEAR the line surface as staleness too — an
//! anchor proves "the neighborhood I read is still there", which is exactly the guarantee a mind needs
//! when other minds edit the same file between its read and its edit).
//!
//! Batches are ATOMIC: every anchor validates against the current file before anything is spliced; one
//! stale anchor (or an overlapping range) rejects the whole batch. Every rejection carries FRESH anchors
//! for the failed region — and every success returns a fresh-anchor snippet of what changed — so the
//! model retries or continues immediately without re-reading the file. That closes the read→edit→re-read
//! loop that dominates multi-step build latency, and it turns concurrent-edit collisions into a
//! self-healing retry instead of a silent mis-splice.
//!
//! Special anchors: `0:` = start-of-file (insert_after it to prepend), `EOF` = end-of-file (append).
//! Pure library — no I/O; tools.zig owns reading/writing the file around applyBatch().

const std = @import("std");

pub const HASH_LEN = 3;
pub const CHUNK = 8; // lines per context-fingerprint chunk
pub const SEARCH_RADIUS = 15; // shifted-anchor recovery scan distance
pub const CTX_LINES = 5; // error context radius (rendered with fresh anchors)
pub const SNIPPET_CTX = 3; // success snippet radius

const FNV_OFFSET: u32 = 2_166_136_261;
const FNV_PRIME: u32 = 16_777_619;

/// FNV-1a over the whitespace-normalized line: leading/trailing ws dropped, internal runs collapsed to
/// one space. Reformatting a line doesn't move its anchor; changing a token does.
pub fn lineHash(line: []const u8) u32 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    var h: u32 = FNV_OFFSET;
    var pend_space = false;
    for (trimmed) |c| {
        if (c == ' ' or c == '\t') {
            pend_space = true;
            continue;
        }
        if (pend_space) {
            h = (h ^ ' ') *% FNV_PRIME;
            pend_space = false;
        }
        h = (h ^ c) *% FNV_PRIME;
    }
    return h;
}

pub fn encode(h: u32, out: *[HASH_LEN]u8) void {
    inline for (0..HASH_LEN) |i| out[i] = 'a' + @as(u8, @intCast((h >> (8 * i)) % 26));
}

/// Fingerprint of the fixed chunk [start, start+CHUNK) containing `idx` — line hashes mixed in order, so
/// any token change within the 8-line neighborhood changes the fingerprint.
pub fn chunkFp(lines: []const []const u8, idx: usize) u32 {
    var h: u32 = FNV_OFFSET;
    for ("chunk") |c| h = (h ^ c) *% FNV_PRIME;
    const start = (idx / CHUNK) * CHUNK;
    const end = @min(start + CHUNK, lines.len);
    var i = start;
    while (i < end) : (i += 1) {
        const lh = lineHash(lines[i]);
        inline for (0..4) |b| h = (h ^ @as(u8, @truncate(lh >> (8 * b)))) *% FNV_PRIME;
    }
    return h;
}

pub const Anchor = struct {
    line: u32, // 1-based; 0 = start-of-file sentinel
    local: [HASH_LEN]u8 = @splat('a'),
    ctx: [HASH_LEN]u8 = @splat('a'),
    has_ctx: bool = false,
    eof: bool = false,
    bof: bool = false,
};

/// Parse `42:abc:rst`, `42:abc`, `0:` (start), or `EOF` (end). Tolerates a copied `→content` /
/// `->content` suffix (models paste whole read lines). null = not an anchor at all — the caller treats
/// the string as a legacy text anchor instead.
pub fn parseAnchor(raw: []const u8) ?Anchor {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOf(u8, s, "\u{2192}")) |p| s = std.mem.trimEnd(u8, s[0..p], " \t");
    if (std.mem.indexOf(u8, s, "->")) |p| s = std.mem.trimEnd(u8, s[0..p], " \t");
    // MARKDOWN DECORATION. Same tolerance as the `→content` suffix above and for the same reason:
    // the anchor names a real line, only the packaging is wrong, so repairing beats rejecting the
    // whole atomic batch.
    //
    // Seen in production (conv c857e4cec): a 12B local model sent `3:qfm:ldp**` for a live `3:qfm:ldp`,
    // edit_file rejected it, and the model re-read and retried until the desk looked hung. Replaying
    // that captured turn reproduced it ~13 times across several batches, then stopped reproducing
    // entirely on a later model load — so it is INTERMITTENT and load-state dependent, not a
    // deterministic property of the weights (Ollama's native path is known to vary across loads).
    // Frequency is therefore unmeasured; what is certain is that it happens and that it costs the
    // whole edit when it does. Tolerating it is cheap and costs nothing for models that never decorate.
    //
    // Safe to trim from both ends: a well-formed anchor is digits, ':' and lowercase a-z only.
    s = std.mem.trim(u8, s, "*`_ \t");
    if (s.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(s, "EOF")) return .{ .line = 0, .eof = true };
    if (std.mem.eql(u8, s, "0:") or std.mem.eql(u8, s, "0")) return .{ .line = 0, .bof = true };
    const c1 = std.mem.indexOfScalar(u8, s, ':') orelse return null;
    if (c1 == 0) return null;
    const line = std.fmt.parseInt(u32, s[0..c1], 10) catch return null;
    if (line == 0 or line > 50_000_000) return null;
    const rest = s[c1 + 1 ..];
    var a = Anchor{ .line = line };
    const c2 = std.mem.indexOfScalar(u8, rest, ':');
    const loc = if (c2) |p| rest[0..p] else rest;
    if (loc.len != HASH_LEN) return null;
    for (loc, 0..) |ch, i| {
        if (ch < 'a' or ch > 'z') return null;
        a.local[i] = ch;
    }
    if (c2) |p| {
        const cx = rest[p + 1 ..];
        if (cx.len != HASH_LEN) return null;
        for (cx, 0..) |ch, i| {
            if (ch < 'a' or ch > 'z') return null;
            a.ctx[i] = ch;
        }
        a.has_ctx = true;
    }
    return a;
}

/// True when the string is anchor-shaped (`N:abc[:def]`). `0:`/`EOF` alone are NOT enough — plain code
/// contains "EOF" — so batch-level dispatch requires at least one numbered anchor (tools.zig enforces).
pub fn isNumberedAnchor(s: []const u8) bool {
    const a = parseAnchor(s) orelse return false;
    return !a.eof and !a.bof;
}

/// The `N:abc[:def]` text of a numbered anchor — the form a model copies back. Normalised: whatever decoration
/// or `→content` suffix the raw string carried is gone, so it can be echoed into an error as a ready-made fix.
pub fn formatAnchor(a: Anchor, buf: *[24]u8) []const u8 {
    if (a.has_ctx) return std.fmt.bufPrint(buf, "{d}:{s}:{s}", .{ a.line, &a.local, &a.ctx }) catch unreachable;
    return std.fmt.bufPrint(buf, "{d}:{s}", .{ a.line, &a.local }) catch unreachable;
}

/// An anchor string that spans SEVERAL lines and OPENS with a line tag — a block of the read view pasted into
/// one op's anchor (`41:abc:def→…\n42:bcd:efg→…\n…`). `lines` counts the block's lines; `first` is its
/// opening tag, `last` the final line that still carries one (null when only the first does).
pub const SpannedTags = struct { first: Anchor, last: ?Anchor, lines: usize };

/// Detect a tag anchor that names more than one line. parseAnchor keeps only what precedes the FIRST arrow
/// (the tolerated `→content` suffix), so such an anchor silently names its first line alone: a replace swaps
/// that ONE line for the whole new block, leaves the rest of the old block in the file, and reports success.
/// Seen in a measured SWE-bench run — the model's first edit pasted five tagged lines as the anchor, four dead
/// lines were left behind after a `return`, and the fresh-tag snippet the success carried stopped just short
/// of them, so nothing looked wrong until a git diff about five minutes later.
///
/// Detection, not repair: whether the block meant a range (replace/delete) or a position (insert) is the
/// caller's question to put back to the model. null = a single line, or a multi-line string whose first line
/// is not a numbered tag — a multi-line TEXT anchor is a legitimate snippet and stays the text matcher's.
pub fn spannedTagAnchor(raw: []const u8) ?SpannedTags {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOfScalar(u8, s, '\n') == null) return null;
    var it = std.mem.splitScalar(u8, s, '\n');
    const head = it.first();
    const first = parseAnchor(head) orelse return null;
    if (first.eof or first.bof) return null;
    var out = SpannedTags{ .first = first, .last = null, .lines = 1 };
    while (it.next()) |ln| {
        out.lines += 1;
        // A later line counts as tagged on the same terms hasTaggedLine uses: the tag OPENS the line.
        const cut = std.mem.indexOf(u8, ln, "\u{2192}") orelse ln.len;
        const a = parseAnchor(ln[0..cut]) orelse continue;
        if (!a.eof and !a.bof) out.last = a;
    }
    return out;
}

/// The NUMBER-LESS half of a rendered tag: `abc:def`, optionally still carrying the `→line text` (or
/// `->line text`) suffix a read prints. Models copy this constantly — a read shows `467:wcj:dwp→</body>` and
/// the hash pair is the part that reads like the identifier, so the line number gets dropped. Shape test only
/// (both groups exactly HASH_LEN lowercase letters, nothing else); resolveUnlined decides whether it names a
/// real line. Multi-line input is never a tag — that is a text anchor that happens to contain an arrow.
fn unlinedTagHashes(raw: []const u8) ?[2][HASH_LEN]u8 {
    if (std.mem.indexOfScalar(u8, raw, '\n') != null) return null;
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOf(u8, s, "\u{2192}")) |p| s = std.mem.trimEnd(u8, s[0..p], " \t");
    if (std.mem.indexOf(u8, s, "->")) |p| s = std.mem.trimEnd(u8, s[0..p], " \t");
    if (s.len != HASH_LEN * 2 + 1 or s[HASH_LEN] != ':') return null;
    var out: [2][HASH_LEN]u8 = undefined;
    for (s[0..HASH_LEN], 0..) |c, i| {
        if (c < 'a' or c > 'z') return null;
        out[0][i] = c;
    }
    for (s[HASH_LEN + 1 ..], 0..) |c, i| {
        if (c < 'a' or c > 'z') return null;
        out[1][i] = c;
    }
    return out;
}

/// True when `raw` has the number-less tag SHAPE — regardless of whether it still names a line. Lets a caller
/// tell "you dropped the line number and the line has since changed" (fresh tags needed) apart from "this was
/// never a tag", instead of reporting a stale tag as a missing text snippet.
pub fn looksLikeUnlinedTag(raw: []const u8) bool {
    return unlinedTagHashes(raw) != null;
}

/// Resolve a number-less tag against the CURRENT lines: the hash pair names the line on its own, so scan for
/// the ONE index where both the line hash and the chunk fingerprint match. null when the string is not that
/// shape, matches nothing, or matches more than once — in every one of those the caller must fall back rather
/// than guess. Requiring BOTH hashes plus uniqueness is what makes this safe to try on any anchor string: a
/// plain text anchor would have to be exactly `aaa:bbb` AND hash-match a real line to be taken for a tag.
pub fn resolveUnlined(lines: []const []const u8, raw: []const u8) ?usize {
    const want = unlinedTagHashes(raw) orelse return null;
    var found: ?usize = null;
    var count: usize = 0;
    for (lines, 0..) |ln, i| {
        var loc: [HASH_LEN]u8 = undefined;
        encode(lineHash(ln), &loc);
        if (!std.mem.eql(u8, &loc, &want[0])) continue;
        var cx: [HASH_LEN]u8 = undefined;
        encode(chunkFp(lines, i), &cx);
        if (!std.mem.eql(u8, &cx, &want[1])) continue;
        count += 1;
        found = i;
    }
    return if (count == 1) found else null;
}

/// An op's anchor string resolved against the current file, accepting BOTH tag dialects: the full
/// `N:abc:def` a read renders, and the number-less `abc:def` half a model produces by copying only the part
/// that looks like an identifier. null = not a tag anchor at all; the caller falls back to text matching.
pub fn resolveAnchor(lines: []const []const u8, raw: []const u8) ?Anchor {
    if (parseAnchor(raw)) |a| return a;
    const idx = resolveUnlined(lines, raw) orelse return null;
    var a = Anchor{ .line = @intCast(idx + 1), .has_ctx = true };
    encode(lineHash(lines[idx]), &a.local);
    encode(chunkFp(lines, idx), &a.ctx);
    return a;
}

/// Dispatch test: does this anchor address a LINE, in either dialect? `EOF`/`0:` alone don't count (plain
/// code contains "EOF"), mirroring isNumberedAnchor — a batch routes to the anchor engine only when at least
/// one op genuinely points at a line.
pub fn isTagAnchor(lines: []const []const u8, raw: []const u8) bool {
    const a = resolveAnchor(lines, raw) orelse return false;
    return !a.eof and !a.bof;
}

/// True when `body` looks like a READ VIEW pasted back as file content — most of its lines still carry the
/// `N:abc:def→` prefix renderRead adds. Anchors exist so the model never retypes a line; the failure mode that
/// buys is the model handing a whole tagged view to write_file (or into an edit's replacement text), which
/// would commit the addressing scheme INTO the file. No real source file looks like this, so the test is a
/// majority vote over the first lines rather than anything fuzzy: 3+ tagged lines AND over half of them.
/// True when ANY line of `body` OPENS with an anchor tag (`42:abc:def→…`). Stricter than taggedBody's majority
/// vote and used where the majority vote is too blunt: an edit's replacement TEXT is often only a line or two,
/// and a single tag-prefixed line in it is never legitimate — the tag addresses the line, it is not part of it.
pub fn hasTaggedLine(body: []const u8) bool {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const ln = std.mem.trimEnd(u8, raw, " \r\t");
        const arrow = std.mem.indexOf(u8, ln, "\u{2192}") orelse continue;
        if (arrow == 0 or arrow > 24) continue;
        const a = parseAnchor(ln[0..arrow]) orelse continue;
        if (!a.eof and !a.bof) return true;
    }
    return false;
}

pub fn taggedBody(body: []const u8) bool {
    var tagged: usize = 0;
    var seen: usize = 0;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const ln = std.mem.trimEnd(u8, raw, " \r\t");
        if (ln.len == 0) continue;
        seen += 1;
        if (seen > 40) break;
        const arrow = std.mem.indexOf(u8, ln, "\u{2192}") orelse continue;
        if (arrow == 0 or arrow > 24) continue;
        const a = parseAnchor(ln[0..arrow]) orelse continue;
        if (!a.eof and !a.bof) tagged += 1;
    }
    return tagged >= 3 and tagged * 2 > seen;
}

pub fn renderAnchor(lines: []const []const u8, idx: usize, buf: *[24]u8) []const u8 {
    var loc: [HASH_LEN]u8 = undefined;
    encode(lineHash(lines[idx]), &loc);
    var cx: [HASH_LEN]u8 = undefined;
    encode(chunkFp(lines, idx), &cx);
    return std.fmt.bufPrint(buf, "{d}:{s}:{s}", .{ idx + 1, loc, cx }) catch unreachable;
}

/// The anchored read rendering: every line prefixed `N:abc:def→`. This is what makes anchors copyable —
/// the model never computes one, it only quotes what a read (or a previous edit result) handed it.
pub fn renderRead(gpa: std.mem.Allocator, content: []const u8) []u8 {
    var lines = splitLines(gpa, content) catch return gpa.dupe(u8, content) catch @constCast(content);
    defer lines.deinit(gpa);
    var b: std.ArrayListUnmanaged(u8) = .empty;
    defer b.deinit(gpa);
    var ab: [24]u8 = undefined;
    for (lines.items, 0..) |ln, i| {
        b.appendSlice(gpa, renderAnchor(lines.items, i, &ab)) catch break;
        b.appendSlice(gpa, "\u{2192}") catch break;
        b.appendSlice(gpa, ln) catch break;
        b.append(gpa, '\n') catch break;
    }
    return gpa.dupe(u8, b.items) catch gpa.dupe(u8, content) catch @constCast(content);
}

/// Bytes a single windowed read may return before it is clipped. A window exists to be COPIED FROM, so the
/// budget is the model's attention, not the file's size — past this it stops being a place to take an anchor.
pub const WINDOW_MAX_BYTES: usize = 32000;

/// The anchored rendering of ONE line window (1-indexed, inclusive), headed `[lines A-B of N]`. Tags are
/// absolute — line number plus the file's own 8-line chunk fingerprint — so an anchor copied from a window is
/// byte-identical to the one a whole-file read would have given, and the two are freely mixable in a batch.
///
/// This is the read that makes a genuinely large file workable: it splits the file (a slice array, no copy)
/// but hashes only the window, so the cost scales with what was ASKED FOR rather than with the file. Returns
/// null when the range starts past the last line — the caller says so rather than returning an empty view that
/// reads like an empty file. Owned bytes.
pub fn renderReadWindow(gpa: std.mem.Allocator, content: []const u8, start_in: usize, end_in: usize) ?[]u8 {
    var lines = splitLines(gpa, content) catch return null;
    defer lines.deinit(gpa);
    const total = lines.items.len;
    if (total == 0) return null;
    const s: usize = if (start_in == 0) 1 else start_in;
    var e: usize = if (end_in == 0) total else end_in;
    if (e > total) e = total;
    if (s > total or s > e) return null;
    var b: std.ArrayListUnmanaged(u8) = .empty;
    defer b.deinit(gpa);
    var hb: [72]u8 = undefined;
    b.appendSlice(gpa, std.fmt.bufPrint(&hb, "[lines {d}-{d} of {d}]\n", .{ s, e, total }) catch "") catch {};
    var ab: [24]u8 = undefined;
    var i = s - 1;
    while (i < e) : (i += 1) {
        b.appendSlice(gpa, renderAnchor(lines.items, i, &ab)) catch break;
        b.appendSlice(gpa, "\u{2192}") catch break;
        b.appendSlice(gpa, lines.items[i]) catch break;
        b.append(gpa, '\n') catch break;
        if (b.items.len > WINDOW_MAX_BYTES) {
            b.appendSlice(gpa, std.fmt.bufPrint(&hb, "[...window clipped at line {d} — narrow your range]\n", .{i + 1}) catch "") catch {};
            break;
        }
    }
    return gpa.dupe(u8, b.items) catch null;
}

/// Split into lines, dropping the synthetic empty tail a trailing '\n' produces — line N in an anchor is
/// line N here. Slices borrow from `content`.
pub fn splitLines(gpa: std.mem.Allocator, content: []const u8) !std.ArrayListUnmanaged([]const u8) {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(gpa);
    if (content.len == 0) return out;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |ln| try out.append(gpa, std.mem.trimEnd(u8, ln, "\r"));
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0 and content[content.len - 1] == '\n')
        _ = out.pop();
    return out;
}

pub const Verdict = enum { valid, stale, out_of_range };

pub fn validate(lines: []const []const u8, a: Anchor) Verdict {
    if (a.eof or a.bof) return .valid;
    if (a.line == 0 or a.line > lines.len) return .out_of_range;
    const idx: usize = a.line - 1;
    var loc: [HASH_LEN]u8 = undefined;
    encode(lineHash(lines[idx]), &loc);
    if (!std.mem.eql(u8, &loc, &a.local)) return .stale;
    if (a.has_ctx) {
        var cx: [HASH_LEN]u8 = undefined;
        encode(chunkFp(lines, idx), &cx);
        if (!std.mem.eql(u8, &cx, &a.ctx)) return .stale;
    }
    return .valid;
}

const Shifted = struct { idx: ?usize, candidates: u32 };

/// A stale anchor often just MOVED (someone inserted lines above). Scan ±SEARCH_RADIUS for positions
/// where BOTH the line hash and the chunk fingerprint re-validate; exactly one such position is a safe
/// automatic recovery, several is ambiguity the model must resolve from the fresh context.
fn findShifted(lines: []const []const u8, a: Anchor) Shifted {
    if (a.eof or a.bof or a.line == 0) return .{ .idx = null, .candidates = 0 };
    const orig: i64 = @as(i64, a.line) - 1;
    var found: ?usize = null;
    var count: u32 = 0;
    var d: i64 = -@as(i64, SEARCH_RADIUS);
    while (d <= SEARCH_RADIUS) : (d += 1) {
        const i = orig + d;
        if (d == 0 or i < 0 or i >= lines.len) continue;
        const idx: usize = @intCast(i);
        var loc: [HASH_LEN]u8 = undefined;
        encode(lineHash(lines[idx]), &loc);
        if (!std.mem.eql(u8, &loc, &a.local)) continue;
        if (a.has_ctx) {
            var cx: [HASH_LEN]u8 = undefined;
            encode(chunkFp(lines, idx), &cx);
            if (!std.mem.eql(u8, &cx, &a.ctx)) continue;
        }
        count += 1;
        found = idx;
    }
    return .{ .idx = if (count == 1) found else null, .candidates = count };
}

pub const OpKind = enum { replace, insert_after, insert_before };
pub const Op = struct {
    kind: OpKind,
    anchor: Anchor,
    end_anchor: ?Anchor = null, // replace only: inclusive range end
    text: []const u8 = "", // empty replace text = delete
    raw_anchor: []const u8 = "", // what the model actually sent, for error echo
};

const Resolved = struct { op: usize, pos: usize, len: usize, text: []const u8 };

pub const Result = union(enum) { ok: Applied, err: []u8 };
pub const Applied = struct { content: []u8, summary: []u8 };

fn renderContext(gpa: std.mem.Allocator, b: *std.ArrayListUnmanaged(u8), lines: []const []const u8, center: usize, radius: usize) void {
    const lo = center -| radius;
    const hi = @min(lines.len, center + radius + 1);
    var ab: [24]u8 = undefined;
    var i = lo;
    while (i < hi) : (i += 1) {
        b.appendSlice(gpa, renderAnchor(lines, i, &ab)) catch return;
        b.appendSlice(gpa, "\u{2192}") catch return;
        b.appendSlice(gpa, lines[i]) catch return;
        b.append(gpa, '\n') catch return;
    }
}

fn anchorFail(gpa: std.mem.Allocator, lines: []const []const u8, op_i: usize, nops: usize, op: Op, verdict: Verdict) []u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    defer b.deinit(gpa);
    const sh = findShifted(lines, op.anchor);
    b.print(gpa, "edit {d}/{d}: anchor \"{s}\" ", .{ op_i + 1, nops, op.raw_anchor }) catch {};
    switch (verdict) {
        .out_of_range => b.print(gpa, "is out of range — the file has {d} lines.\n", .{lines.len}) catch {},
        else => {
            if (sh.idx) |ni| {
                var ab: [24]u8 = undefined;
                b.print(gpa, "is STALE at line {d}; the content moved to line {d}. Retry with anchor \"{s}\".\n", .{ op.anchor.line, ni + 1, renderAnchor(lines, ni, &ab) }) catch {};
            } else if (sh.candidates > 1) {
                b.print(gpa, "is STALE and matches {d} nearby lines — pick the right one from the fresh anchors below.\n", .{sh.candidates}) catch {};
            } else {
                b.print(gpa, "is STALE — that line changed since you read it.\n", .{}) catch {};
            }
        },
    }
    b.print(gpa, "This batch had {d} edit(s); NONE were applied. Retry the WHOLE batch using the fresh anchors below (do not reuse old anchors, do not re-read the file):\n", .{nops}) catch {};
    const center: usize = if (sh.idx) |ni| ni else if (op.anchor.line > 0 and op.anchor.line <= lines.len) op.anchor.line - 1 else if (lines.len > 0) lines.len - 1 else 0;
    if (lines.len > 0) renderContext(gpa, &b, lines, center, CTX_LINES);
    return gpa.dupe(u8, b.items) catch @constCast("edit failed: anchor stale (oom)");
}

/// Validate every op against `original`, then splice bottom-up. All-or-nothing: the first stale /
/// out-of-range anchor or overlapping range rejects the batch with a fresh-anchor report and the file
/// untouched. Success returns the new content plus a fresh-anchor snippet per edited region.
pub fn applyBatch(gpa: std.mem.Allocator, original: []const u8, ops: []const Op) Result {
    var lines = splitLines(gpa, original) catch return .{ .err = gpa.dupe(u8, "edit failed: oom") catch @constCast("oom") };
    defer lines.deinit(gpa);
    const L = lines.items;

    var resolved: std.ArrayListUnmanaged(Resolved) = .empty;
    defer resolved.deinit(gpa);
    for (ops, 0..) |op, oi| {
        const v1 = validate(L, op.anchor);
        if (v1 != .valid) return .{ .err = anchorFail(gpa, L, oi, ops.len, op, v1) };
        switch (op.kind) {
            .insert_after, .insert_before => {
                // insert index: after line N = N; before line N = N-1; sentinels land at the file's ends
                const pos: usize = if (op.anchor.eof) L.len else if (op.anchor.bof) 0 else if (op.kind == .insert_after) op.anchor.line else op.anchor.line - 1;
                resolved.append(gpa, .{ .op = oi, .pos = pos, .len = 0, .text = op.text }) catch return oom(gpa);
            },
            .replace => {
                if (op.anchor.eof or op.anchor.bof) {
                    var bad = op;
                    bad.anchor.line = 0;
                    return .{ .err = anchorFail(gpa, L, oi, ops.len, bad, .out_of_range) };
                }
                var end_idx: usize = op.anchor.line - 1;
                if (op.end_anchor) |ea| {
                    const v2 = validate(L, ea);
                    if (v2 != .valid) {
                        var e = op;
                        e.anchor = ea;
                        e.raw_anchor = op.raw_anchor;
                        return .{ .err = anchorFail(gpa, L, oi, ops.len, e, v2) };
                    }
                    if (ea.eof) {
                        end_idx = if (L.len > 0) L.len - 1 else 0;
                    } else end_idx = ea.line - 1;
                }
                const start_idx: usize = op.anchor.line - 1;
                if (end_idx < start_idx) return .{ .err = gpa.dupe(u8, "edit failed: end_anchor is above anchor — swap them and retry the whole batch") catch @constCast("range inverted") };
                resolved.append(gpa, .{ .op = oi, .pos = start_idx, .len = end_idx - start_idx + 1, .text = op.text }) catch return oom(gpa);
            },
        }
    }

    // overlap check on the ORIGINAL coordinates — overlapping splices silently corrupt
    for (resolved.items, 0..) |a, i| {
        for (resolved.items[i + 1 ..]) |c| {
            const a_end = a.pos + a.len;
            const c_end = c.pos + c.len;
            const disjoint = a_end <= c.pos or c_end <= a.pos;
            const both_insert_same = a.len == 0 and c.len == 0;
            if (!disjoint and !both_insert_same) {
                const msg = std.fmt.allocPrint(gpa, "edit failed: edits {d} and {d} touch overlapping line ranges. NONE of the {d} edits were applied — merge or separate them and retry the whole batch.", .{ a.op + 1, c.op + 1, ops.len }) catch return oom(gpa);
                return .{ .err = msg };
            }
        }
    }

    // Splice bottom-up. At the SAME position a CONSUMING edit (len > 0) goes before a zero-width
    // insert; only then do ties fall back to later-op-first, so equal-position inserts still land in
    // op order.
    //
    // The kind tie-break is not cosmetic. Tying on op index ALONE made the outcome depend on the order
    // the model happened to LIST its edits: `insert_before X` then `replace X` worked (the replace,
    // being the later op, spliced first), while `replace X` then `insert_before X` spliced the insert
    // first and the replace then ate it — the inserted text vanished, the original target survived,
    // and the batch reported a clean success. The overlap check above cannot catch it either: an
    // insert has len 0, so `disjoint = a_end <= c.pos or c_end <= a.pos` holds at equal pos.
    // bufedit.zig carried the mirror of this in the opposite op order (ledger 0091).
    std.mem.sort(Resolved, resolved.items, {}, struct {
        fn lt(_: void, x: Resolved, y: Resolved) bool {
            if (x.pos != y.pos) return x.pos > y.pos;
            if ((x.len == 0) != (y.len == 0)) return x.len > y.len; // consuming before insert
            return x.op > y.op;
        }
    }.lt);
    var work: std.ArrayListUnmanaged([]const u8) = .empty;
    defer work.deinit(gpa);
    work.appendSlice(gpa, L) catch return oom(gpa);
    for (resolved.items) |r| {
        var new_lines = splitLines(gpa, r.text) catch return oom(gpa);
        defer new_lines.deinit(gpa);
        work.replaceRange(gpa, r.pos, r.len, new_lines.items) catch return oom(gpa);
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);
    for (work.items) |ln| {
        out.appendSlice(gpa, ln) catch return oom(gpa);
        out.append(gpa, '\n') catch return oom(gpa);
    }
    // preserve a no-trailing-newline original; everything else ends with '\n'
    if (out.items.len > 0 and original.len > 0 and original[original.len - 1] != '\n') _ = out.pop();

    // success summary: fresh anchors around each edited region (recomputed against the NEW lines)
    var sb: std.ArrayListUnmanaged(u8) = .empty;
    defer sb.deinit(gpa);
    sb.print(gpa, "applied {d} edit(s). Fresh anchors for the changed regions (valid for the file AS IT IS NOW — reuse these directly, no re-read needed):\n", .{ops.len}) catch {};
    // recompute positions top-down: walk resolved ops in ascending original pos, tracking line delta
    std.mem.sort(Resolved, resolved.items, {}, struct {
        fn lt(_: void, x: Resolved, y: Resolved) bool {
            if (x.pos != y.pos) return x.pos < y.pos;
            return x.op < y.op;
        }
    }.lt);
    var delta: i64 = 0;
    for (resolved.items) |r| {
        var nl = splitLines(gpa, r.text) catch continue;
        defer nl.deinit(gpa);
        const new_pos: usize = @intCast(@as(i64, @intCast(r.pos)) + delta);
        const center = @min(new_pos + (nl.items.len -| 1) / 2, work.items.len -| 1);
        if (work.items.len > 0) renderContext(gpa, &sb, work.items, center, SNIPPET_CTX);
        sb.print(gpa, "---\n", .{}) catch {};
        delta += @as(i64, @intCast(nl.items.len)) - @as(i64, @intCast(r.len));
    }
    const content = gpa.dupe(u8, out.items) catch return oom(gpa);
    const summary = gpa.dupe(u8, sb.items) catch {
        gpa.free(content);
        return oom(gpa);
    };
    return .{ .ok = .{ .content = content, .summary = summary } };
}

fn oom(gpa: std.mem.Allocator) Result {
    return .{ .err = gpa.dupe(u8, "edit failed: oom") catch @constCast("oom") };
}

// ------------------------------------------------------------------------------------------- tests

const t = std.testing;

test "taggedBody: a pasted-back read view is caught; ordinary code and prose are not" {
    try t.expect(taggedBody("1:abc:def\u{2192}const a = 1;\n2:bcd:def\u{2192}const b = 2;\n3:cde:def\u{2192}run();\n"));
    try t.expect(!taggedBody("const a = 1;\nconst b = 2;\nrun();\n"));
    try t.expect(!taggedBody("")); // nothing to vote on
    // one quoted anchor inside otherwise-real content is a comment or a doc, not a pasted view
    try t.expect(!taggedBody("// see 42:abc:def\u{2192}load(path)\nfn main() void {}\nreturn;\n"));
}

test "a markdown-decorated anchor still names its line" {
    // The live failure (conv c857e4cec): a 12B local model sent `3:qfm:ldp**` for a real `3:qfm:ldp`,
    // edit_file rejected it, and the model re-read and retried until the desk appeared to hang.
    // Intermittent rather than deterministic (see parseAnchor), which is exactly why the parser has
    // to absorb it — an edit must not depend on the model's packaging being tidy that run.
    const gpa = t.allocator;
    const src = "import urllib.request\ntry:\n    with urllib.request.open(\"u\") as r:\n        print(r)\n";
    var lines = try splitLines(gpa, src);
    defer lines.deinit(gpa);
    var ab: [24]u8 = undefined;
    const clean = renderAnchor(lines.items, 2, &ab); // the `with ...` line, 0-based index 2
    const want = parseAnchor(clean) orelse return error.NoParse;

    for ([_][]const u8{ "**", "*", "`", "__" }) |deco| {
        const decorated = try std.fmt.allocPrint(gpa, "{s}{s}", .{ clean, deco });
        defer gpa.free(decorated);
        const got = parseAnchor(decorated) orelse return error.DecoratedAnchorRejected;
        try t.expectEqual(want.line, got.line);
        try t.expectEqualSlices(u8, &want.local, &got.local);
        try t.expectEqual(Verdict.valid, validate(lines.items, got));
    }
    // wrapped on both sides, and still carrying the `→text` a read prints
    const wrapped = try std.fmt.allocPrint(gpa, "**{s}\u{2192}    with urllib.request.open(\"u\") as r:**", .{clean});
    defer gpa.free(wrapped);
    const got = parseAnchor(wrapped) orelse return error.WrappedAnchorRejected;
    try t.expectEqual(want.line, got.line);
    // and a genuinely malformed anchor is still rejected -- tolerance must not become "accept anything"
    try t.expect(parseAnchor("3:qq:ldp") == null); // hash too short
    try t.expect(parseAnchor("3:qfm:ld9") == null); // digit in a hash
    try t.expect(parseAnchor("**") == null);
}

test "a tag copied without its line number still names the line — uniquely or not at all" {
    const gpa = t.allocator;
    // The live failure: a read rendered `467:wcj:dwp→</body>`, the model sent back only `wcj:dwp→</body>`,
    // and the edit fell through to text matching — where nothing in an HTML file looks like a tag.
    const src = "<footer>\n</footer>\n\n</body>\n</html>\n";
    var lines = try splitLines(gpa, src);
    defer lines.deinit(gpa);
    var ab: [24]u8 = undefined;
    const full = renderAnchor(lines.items, 3, &ab); // the `</body>` line
    const half = full[std.mem.indexOfScalar(u8, full, ':').? + 1 ..]; // drop `N:` — what the model actually sent
    try t.expect(looksLikeUnlinedTag(half));
    try t.expectEqual(@as(?usize, 3), resolveUnlined(lines.items, half));
    { // the `→content` suffix a read prints comes along for the ride, exactly as pasted
        const pasted = try std.fmt.allocPrint(gpa, "{s}\u{2192}</body>", .{half});
        defer gpa.free(pasted);
        try t.expectEqual(@as(?usize, 3), resolveUnlined(lines.items, pasted));
        const a = resolveAnchor(lines.items, pasted) orelse return error.NoResolve;
        try t.expectEqual(@as(u32, 4), a.line); // 1-based, and carrying fresh hashes
        try t.expectEqual(Verdict.valid, validate(lines.items, a));
        try t.expect(isTagAnchor(lines.items, pasted));
    }
    { // the line changed since the read: the hashes name nothing, so it resolves to null rather than guessing
        var moved = try splitLines(gpa, "<footer>\n</footer>\n\n</BODY>\n</html>\n");
        defer moved.deinit(gpa);
        try t.expectEqual(@as(?usize, null), resolveUnlined(moved.items, half));
        try t.expect(looksLikeUnlinedTag(half)); // still tag-SHAPED — that is what lets the caller say "stale"
    }
    // ordinary text anchors are never mistaken for tags: wrong length, wrong charset, or multi-line
    try t.expect(!looksLikeUnlinedTag("</body>"));
    try t.expect(!looksLikeUnlinedTag("color: red"));
    try t.expect(!looksLikeUnlinedTag("ABC:def"));
    try t.expect(!looksLikeUnlinedTag("abcd:efg"));
    try t.expect(!looksLikeUnlinedTag("abc:def\nghi:jkl"));
    // and a 7-char `aaa:bbb` that IS tag-shaped still resolves to nothing unless it hash-matches a real line
    try t.expectEqual(@as(?usize, null), resolveUnlined(lines.items, "aaa:bbb"));
    try t.expect(resolveAnchor(lines.items, "aaa:bbb") == null);
}

test "line hash is whitespace-stable and token-sensitive" {
    var a: [HASH_LEN]u8 = undefined;
    var b: [HASH_LEN]u8 = undefined;
    encode(lineHash("  const x =  1;  "), &a);
    encode(lineHash("const x = 1;"), &b);
    try t.expectEqualSlices(u8, &a, &b);
    encode(lineHash("const x = 2;"), &b);
    try t.expect(!std.mem.eql(u8, &a, &b));
}

test "render → parse → validate round-trips; edits nearby invalidate via the chunk fingerprint" {
    const gpa = t.allocator;
    const src = "a();\nb();\nc();\nd();\ne();\n";
    var lines = try splitLines(gpa, src);
    defer lines.deinit(gpa);
    var ab: [24]u8 = undefined;
    const s = renderAnchor(lines.items, 2, &ab);
    const a = parseAnchor(s).?;
    try t.expectEqual(Verdict.valid, validate(lines.items, a));
    // a change to a NEIGHBOR (same 8-line chunk) makes the anchor stale even though line 3 is intact
    var lines2 = try splitLines(gpa, "a();\nCHANGED();\nc();\nd();\ne();\n");
    defer lines2.deinit(gpa);
    try t.expectEqual(Verdict.stale, validate(lines2.items, a));
    // the copied-content suffix is tolerated
    try t.expect(parseAnchor("3:abc:def\u{2192}c();") != null);
    try t.expect(parseAnchor("EOF") != null);
    try t.expect(parseAnchor("not an anchor") == null);
}

test "applyBatch: replace + range delete + inserts, bottom-up, trailing newline preserved" {
    const gpa = t.allocator;
    const src = "one\ntwo\nthree\nfour\nfive\n";
    var lines = try splitLines(gpa, src);
    defer lines.deinit(gpa);
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    var b3: [24]u8 = undefined;
    const a2 = parseAnchor(renderAnchor(lines.items, 1, &b1)).?; // "two"
    const a3 = parseAnchor(renderAnchor(lines.items, 2, &b2)).?; // "three"
    const a4 = parseAnchor(renderAnchor(lines.items, 3, &b3)).?; // "four"
    const ops = [_]Op{
        .{ .kind = .replace, .anchor = a2, .text = "TWO\nTWO-B", .raw_anchor = "a2" },
        .{ .kind = .replace, .anchor = a3, .end_anchor = a4, .text = "", .raw_anchor = "a3" }, // delete three..four
        .{ .kind = .insert_after, .anchor = .{ .line = 0, .bof = true }, .text = "zero", .raw_anchor = "0:" },
        .{ .kind = .insert_after, .anchor = .{ .line = 0, .eof = true }, .text = "six", .raw_anchor = "EOF" },
    };
    switch (applyBatch(gpa, src, ops[0..])) {
        .ok => |ap| {
            defer gpa.free(ap.content);
            defer gpa.free(ap.summary);
            try t.expectEqualStrings("zero\none\nTWO\nTWO-B\nfive\nsix\n", ap.content);
            try t.expect(std.mem.indexOf(u8, ap.summary, "Fresh anchors") != null);
        },
        .err => |e| {
            defer gpa.free(e);
            return error.TestUnexpectedResult;
        },
    }
}

test "applyBatch is atomic: one stale anchor rejects everything and hands back fresh anchors" {
    const gpa = t.allocator;
    const src = "alpha\nbeta\ngamma\n";
    var lines = try splitLines(gpa, src);
    defer lines.deinit(gpa);
    var b1: [24]u8 = undefined;
    const good = parseAnchor(renderAnchor(lines.items, 0, &b1)).?;
    var stale = good;
    stale.line = 2; // right hashes, wrong line → stale
    const ops = [_]Op{
        .{ .kind = .replace, .anchor = good, .text = "ALPHA", .raw_anchor = "1:xxx:yyy" },
        .{ .kind = .replace, .anchor = stale, .text = "BETA", .raw_anchor = "2:xxx:yyy" },
    };
    switch (applyBatch(gpa, src, ops[0..])) {
        .ok => |ap| {
            gpa.free(ap.content);
            gpa.free(ap.summary);
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            defer gpa.free(e);
            try t.expect(std.mem.indexOf(u8, e, "NONE were applied") != null);
            try t.expect(std.mem.indexOf(u8, e, "\u{2192}") != null); // fresh anchors present
        },
    }
}

test "shifted-anchor recovery names the new line when content moved by a chunk-aligned insert" {
    const gpa = t.allocator;
    // 24 lines; target = idx 20 (chunk 2). Insert exactly 8 lines at the top: chunks realign, target
    // is now idx 28 with an IDENTICAL chunk fingerprint — the one safe automatic recovery.
    var src: std.ArrayListUnmanaged(u8) = .empty;
    defer src.deinit(gpa);
    for (0..24) |i| src.print(gpa, "line-{d}\n", .{i}) catch {};
    var lines = try splitLines(gpa, src.items);
    defer lines.deinit(gpa);
    var ab: [24]u8 = undefined;
    const a = parseAnchor(renderAnchor(lines.items, 20, &ab)).?;
    var moved: std.ArrayListUnmanaged(u8) = .empty;
    defer moved.deinit(gpa);
    for (0..8) |i| moved.print(gpa, "pad-{d}\n", .{i}) catch {};
    moved.appendSlice(gpa, src.items) catch {};
    const ops = [_]Op{.{ .kind = .replace, .anchor = a, .text = "X", .raw_anchor = "21:...:..." }};
    switch (applyBatch(gpa, moved.items, ops[0..])) {
        .ok => |ap| {
            gpa.free(ap.content);
            gpa.free(ap.summary);
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            defer gpa.free(e);
            try t.expect(std.mem.indexOf(u8, e, "moved to line 29") != null);
        },
    }
}

test "overlapping ranges reject atomically; empty file accepts only inserts" {
    const gpa = t.allocator;
    const src = "a\nb\nc\nd\n";
    var lines = try splitLines(gpa, src);
    defer lines.deinit(gpa);
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    var b3: [24]u8 = undefined;
    const a1 = parseAnchor(renderAnchor(lines.items, 0, &b1)).?;
    const a3 = parseAnchor(renderAnchor(lines.items, 2, &b2)).?;
    const a2 = parseAnchor(renderAnchor(lines.items, 1, &b3)).?;
    const ops = [_]Op{
        .{ .kind = .replace, .anchor = a1, .end_anchor = a3, .text = "X", .raw_anchor = "r1" },
        .{ .kind = .replace, .anchor = a2, .text = "Y", .raw_anchor = "r2" },
    };
    switch (applyBatch(gpa, src, ops[0..])) {
        .ok => |ap| {
            gpa.free(ap.content);
            gpa.free(ap.summary);
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            defer gpa.free(e);
            try t.expect(std.mem.indexOf(u8, e, "overlapping") != null);
        },
    }
    const ins = [_]Op{.{ .kind = .insert_after, .anchor = .{ .line = 0, .bof = true }, .text = "first", .raw_anchor = "0:" }};
    switch (applyBatch(gpa, "", ins[0..])) {
        .ok => |ap| {
            defer gpa.free(ap.content);
            defer gpa.free(ap.summary);
            try t.expectEqualStrings("first\n", ap.content);
        },
        .err => |e| {
            defer gpa.free(e);
            return error.TestUnexpectedResult;
        },
    }
}

test "tag dialect: replace listed BEFORE insert_before on the same line does not eat the insert" {
    // The MIRROR of bufedit's same-line bug (ledger 0091), in the engine the schema calls PREFERRED.
    // Ties used to fall back to op index alone, so the outcome depended on the order the model happened
    // to list its edits: insert-then-replace worked, replace-then-insert spliced the insert first and
    // the replace consumed it — inserted text gone, original target surviving, reported as success.
    // The overlap check cannot see it: an insert has len 0, so the disjoint test holds at equal pos.
    const gpa = std.testing.allocator;
    const src = "<body>\n  <main>\n  </main>\n</body>\n";
    var lines = splitLines(gpa, src) catch unreachable;
    defer lines.deinit(gpa);

    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    const at_main_a = parseAnchor(renderAnchor(lines.items, 1, &b1)).?;
    const at_main_b = parseAnchor(renderAnchor(lines.items, 1, &b2)).?;

    // The order that corrupted: replace FIRST, insert second.
    const ops = [_]Op{
        .{ .kind = .replace, .anchor = at_main_a, .text = "  <main class=\"wide\">", .raw_anchor = "r" },
        .{ .kind = .insert_before, .anchor = at_main_b, .text = "  <header>hi</header>", .raw_anchor = "i" },
    };
    switch (applyBatch(gpa, src, ops[0..])) {
        .ok => |ap| {
            defer gpa.free(ap.content);
            defer gpa.free(ap.summary);
            try std.testing.expect(std.mem.indexOf(u8, ap.content, "<header>hi</header>") != null); // was DROPPED
            try std.testing.expect(std.mem.indexOf(u8, ap.content, "<main class=\"wide\">") != null);
            try std.testing.expect(std.mem.indexOf(u8, ap.content, "\n  <main>\n") == null); // target left behind
            const h = std.mem.indexOf(u8, ap.content, "<header>").?;
            const m = std.mem.indexOf(u8, ap.content, "<main class").?;
            try std.testing.expect(h < m); // insert_before means ABOVE
        },
        .err => |e| {
            defer gpa.free(e);
            return error.BatchRejectedUnexpectedly;
        },
    }
}

test "a block of the read view pasted as ONE anchor is detected, with the range's real first and last tags" {
    const gpa = t.allocator;
    const src = "def f(x):\n    a = 1\n    b = 2\n    c = 3\n    return a\nprint(f(0))\n";
    var lines = try splitLines(gpa, src);
    defer lines.deinit(gpa);
    const view = renderRead(gpa, src);
    defer gpa.free(view);
    // The anchor exactly as a model pastes it: the view's first five lines, tags and content included.
    var cut: usize = 0;
    for (0..5) |_| cut = std.mem.indexOfScalarPos(u8, view, cut, '\n').? + 1;
    const block = view[0 .. cut - 1];

    // Why this needs catching: the parser reads the whole block as line 1 and nothing else.
    try t.expectEqual(@as(u32, 1), parseAnchor(block).?.line);

    const sp = spannedTagAnchor(block) orelse return error.SpannedAnchorMissed;
    try t.expectEqual(@as(usize, 5), sp.lines);
    var ab: [24]u8 = undefined;
    var fb: [24]u8 = undefined;
    try t.expectEqualStrings(renderAnchor(lines.items, 0, &ab), formatAnchor(sp.first, &fb));
    const last = sp.last orelse return error.LastTagMissed;
    try t.expectEqualStrings(renderAnchor(lines.items, 4, &ab), formatAnchor(last, &fb));
    // the reported tags are live ones: an anchor..end range built from them validates as it stands
    try t.expectEqual(Verdict.valid, validate(lines.items, sp.first));
    try t.expectEqual(Verdict.valid, validate(lines.items, last));

    { // bare tags, one per line, no arrows: same block, same verdict
        var b: std.ArrayListUnmanaged(u8) = .empty;
        defer b.deinit(gpa);
        for (0..3) |i| {
            if (i > 0) try b.append(gpa, '\n');
            try b.appendSlice(gpa, renderAnchor(lines.items, i, &ab));
        }
        const bare = spannedTagAnchor(b.items) orelse return error.BareBlockMissed;
        try t.expectEqual(@as(u32, 3), bare.last.?.line);
    }
    { // one tagged line, then untagged code: still a block, with no closing tag to offer
        const opener = renderAnchor(lines.items, 0, &ab);
        const mixed = try std.fmt.allocPrint(gpa, "{s}\u{2192}def f(x):\n    a = 1\n    b = 2", .{opener});
        defer gpa.free(mixed);
        const m = spannedTagAnchor(mixed) orelse return error.MixedBlockMissed;
        try t.expectEqual(@as(usize, 3), m.lines);
        try t.expect(m.last == null);
    }
    // What stays legal: ONE tag (with its pasted content, or a trailing newline), and multi-line TEXT anchors —
    // including code that carries `->`, a colon or the word EOF, which the tag parser must not mistake for tags.
    const one = try std.fmt.allocPrint(gpa, "{s}\u{2192}    a = 1\n", .{renderAnchor(lines.items, 1, &ab)});
    defer gpa.free(one);
    try t.expect(spannedTagAnchor(one) == null);
    try t.expect(spannedTagAnchor("def f(x) -> int:\n    return x") == null);
    try t.expect(spannedTagAnchor("x: int = 1\ny = 2") == null);
    try t.expect(spannedTagAnchor("EOF\nmore") == null);
    try t.expect(spannedTagAnchor("0:\nprepended") == null);
}
