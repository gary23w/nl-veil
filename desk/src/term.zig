//! term.zig — the micro-console's TERMINAL MODEL. Pure (no raylib, no I/O), so every rule here is unit-tested.
//!
//! The console's scrollback is a byte stream: shell output exactly as a program wrote it into a pipe, plus the
//! few escape sequences the desk itself emits (the coloured prompt echo, a red stderr run, a dim status note).
//! A real terminal turns such a stream into a grid of styled cells, and so does this file:
//!   1. Screen.feed parses the bytes into CELLS (one per display column) grouped into LOGICAL lines. It honours
//!      what programs really send: CRLF, a bare CR (a progress bar redrawing its line), tabs (8-column stops),
//!      backspace, SGR colour (16-colour, 256-colour and truecolour, folded onto the 16), erase-in-line and
//!      cursor-column moves, and it skips the rest (window titles, cursor modes, hyperlink wrappers) instead of
//!      printing it.
//!   2. Layout soft-wraps the logical lines onto the pane's REAL column count, with trailing blanks dropped:
//!      PowerShell pads every table row out to its formatting width, which used to surface as a blank row after
//!      each wrapped line.
//!   3. Copy follows the wrap the way a terminal's does: wrapped rows join, a logical line ends in a newline.
//! Alongside sit the shell-facing helpers: the prompt's shortened path, PowerShell token colours (PSReadLine's
//! defaults), the formatting width PowerShell is told, and Tab completion's word split and quoting.

const std = @import("std");

// ---------------------------------------------------------------------------------------------- cells, lines

/// One cell's style. `fg`: FG_DEFAULT = the terminal's text colour, 1..16 = ANSI colours 0..15 (see ansiFg),
/// FG_DIM = the desk's own quiet notes. Backgrounds, underline and reverse are parsed and dropped: the pane
/// draws none of them.
pub const Style = packed struct(u8) {
    fg: u5 = FG_DEFAULT,
    bold: bool = false,
    _pad: u2 = 0,
};
pub const FG_DEFAULT: u5 = 0;
pub const FG_DIM: u5 = 17;

/// The cell colour for ANSI colour `n` (0..7 normal, 8..15 bright).
pub fn ansiFg(n: u4) u5 {
    return @as(u5, n) + 1;
}

/// ANSI colour numbers, for readability at call sites.
pub const A = struct {
    pub const black: u4 = 0;
    pub const red: u4 = 1;
    pub const green: u4 = 2;
    pub const yellow: u4 = 3;
    pub const blue: u4 = 4;
    pub const magenta: u4 = 5;
    pub const cyan: u4 = 6;
    pub const white: u4 = 7;
    pub const bright_black: u4 = 8;
    pub const bright_red: u4 = 9;
    pub const bright_green: u4 = 10;
    pub const bright_yellow: u4 = 11;
    pub const bright_white: u4 = 15;
};

/// One display cell: a single glyph (1..3 UTF-8 bytes; every glyph the pane can draw fits) and its style.
pub const Cell = struct {
    g: [3]u8 = .{ ' ', 0, 0 },
    n: u8 = 1,
    st: Style = .{},

    pub fn bytes(c: *const Cell) []const u8 {
        return c.g[0..c.n];
    }
    fn isBlank(c: Cell) bool {
        return c.n == 1 and c.g[0] == ' ';
    }
};

fn mkCell(g: []const u8, st: Style) Cell {
    var c: Cell = .{ .st = st, .n = @intCast(g.len) };
    @memcpy(c.g[0..g.len], g);
    return c;
}

/// A logical line: `len` cells from `start`. The LAST line is the one being written, and its cells always sit
/// at the end of the cell array, so a carriage return can overwrite them in place.
pub const Line = struct { start: u32 = 0, len: u32 = 0 };

pub const Screen = struct {
    cells: []Cell,
    lines: []Line,
    n: usize = 0, // cells in use
    nl: usize = 1, // lines in use; lines[nl-1] is the line being written
    col: usize = 0, // the cursor's column inside the line being written
    st: Style = .{}, // the style new glyphs take (SGR state)

    /// A screen over caller-owned storage. On overflow the OLDEST half of the lines is dropped, the way a
    /// terminal's scrollback forgets its top.
    pub fn init(cells: []Cell, lines: []Line) Screen {
        std.debug.assert(cells.len >= 16 and lines.len >= 4);
        lines[0] = .{};
        return .{ .cells = cells, .lines = lines };
    }

    fn cur(s: *Screen) *Line {
        return &s.lines[s.nl - 1];
    }

    /// The cursor's column on the line being written (where a block cursor sits while a command runs).
    pub fn cursorCol(s: *const Screen) usize {
        return s.col;
    }

    /// Is the line being written still empty? (A prompt starts on a fresh line, never after half an output line.)
    pub fn atLineStart(s: *const Screen) bool {
        return s.lines[s.nl - 1].len == 0 and s.col == 0;
    }

    pub fn newline(s: *Screen) void {
        if (s.nl == s.lines.len) s.dropOldest();
        s.lines[s.nl] = .{ .start = @intCast(s.n), .len = 0 };
        s.nl += 1;
        s.col = 0;
    }

    /// Wipe everything (ESC[2J, or the clear the user asked for).
    pub fn clear(s: *Screen) void {
        s.n = 0;
        s.nl = 1;
        s.lines[0] = .{};
        s.col = 0;
    }

    fn dropOldest(s: *Screen) void {
        if (s.nl <= 1) return;
        const keep_from = s.nl / 2;
        const cut = s.lines[keep_from].start;
        std.mem.copyForwards(Cell, s.cells[0 .. s.n - cut], s.cells[cut..s.n]);
        s.n -= cut;
        for (s.lines[keep_from..s.nl], 0..) |ln, i| s.lines[i] = .{ .start = ln.start - cut, .len = ln.len };
        s.nl -= keep_from;
    }

    fn appendCell(s: *Screen, c: Cell) bool {
        if (s.n == s.cells.len) {
            s.dropOldest();
            if (s.n == s.cells.len) return false; // one line fills the whole store: the rest of it is lost
        }
        s.cells[s.n] = c;
        s.n += 1;
        s.cur().len += 1;
        return true;
    }

    /// Write one glyph at the cursor (over whatever a carriage return left there) and advance the cursor.
    pub fn put(s: *Screen, g: []const u8) void {
        while (s.cur().len < s.col) { // a tab or a cursor-forward left the cursor past the line's end
            if (!s.appendCell(.{})) return;
        }
        const ln = s.cur();
        if (s.col < ln.len) {
            s.cells[ln.start + s.col] = mkCell(g, s.st);
        } else if (!s.appendCell(mkCell(g, s.st))) return;
        s.col += 1;
    }

    /// Parse a run of terminal bytes. Escape sequences must arrive whole within one call (a sequence cut short
    /// at the end of `bytes` is dropped); the desk always feeds whole buffers.
    pub fn feed(s: *Screen, bytes: []const u8) void {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            switch (b) {
                '\n' => {
                    s.newline();
                    i += 1;
                },
                '\r' => { // CR: back to column 0 — CRLF lands on the next line via the LF, a bare CR redraws this one
                    s.col = 0;
                    i += 1;
                },
                '\t' => {
                    s.col = (s.col / 8 + 1) * 8;
                    i += 1;
                },
                0x08 => {
                    s.col -|= 1;
                    i += 1;
                },
                0x1B => i = s.escape(bytes, i),
                0x00...0x07, 0x0B, 0x0C, 0x0E...0x1A, 0x1C...0x1F, 0x7F => i += 1, // nothing to draw
                0x20...0x7E => {
                    s.put(bytes[i .. i + 1]);
                    i += 1;
                },
                0x80...0xFF => {
                    const len = std.unicode.utf8ByteSequenceLength(b) catch {
                        s.put("?");
                        i += 1;
                        continue;
                    };
                    if (i + len > bytes.len) { // a sequence the scrollback ring cut in half
                        s.put("?");
                        i = bytes.len;
                        continue;
                    }
                    const cp = std.unicode.utf8Decode(bytes[i .. i + len]) catch {
                        s.put("?");
                        i += 1;
                        continue;
                    };
                    var fb: [3]u8 = undefined;
                    if (foldCp(cp, bytes[i .. i + len], &fb)) |g| s.put(g);
                    i += len;
                },
            }
        }
    }

    /// Consume one escape sequence starting at bytes[at] (the ESC); returns the index after it.
    fn escape(s: *Screen, b: []const u8, at: usize) usize {
        var i = at + 1;
        if (i >= b.len) return b.len;
        switch (b[i]) {
            '[' => { // CSI: parameter bytes, intermediate bytes, one final byte
                i += 1;
                const p0 = i;
                while (i < b.len and b[i] >= 0x30 and b[i] <= 0x3F) i += 1;
                const params = b[p0..i];
                while (i < b.len and b[i] >= 0x20 and b[i] <= 0x2F) i += 1;
                if (i >= b.len) return b.len;
                const final = b[i];
                if (final < 0x40 or final > 0x7E) return i; // malformed: resume at the odd byte
                s.csi(params, final);
                return i + 1;
            },
            ']', 'P', 'X', '^', '_' => { // string sequences (OSC titles/hyperlinks, DCS, ...): skip to BEL or ST
                i += 1;
                while (i < b.len) : (i += 1) {
                    if (b[i] == 0x07) return i + 1;
                    if (b[i] == 0x1B and i + 1 < b.len and b[i + 1] == '\\') return i + 2;
                }
                return b.len;
            },
            '(', ')', '*', '+', '#', '%' => return @min(b.len, i + 2), // charset designations (ESC ( B)
            else => return i + 1, // a two-byte escape (ESC 7, ESC =, ...)
        }
    }

    fn csi(s: *Screen, params: []const u8, final: u8) void {
        if (params.len > 0 and (params[0] == '?' or params[0] == '>' or params[0] == '<' or params[0] == '=')) return;
        switch (final) {
            'm' => s.sgr(params),
            'K' => { // erase in line
                const ln = s.cur();
                switch (firstParam(params, 0)) {
                    0 => if (s.col < ln.len) {
                        s.n -= ln.len - s.col;
                        ln.len = @intCast(s.col);
                    },
                    1 => for (0..@min(s.col + 1, ln.len)) |k| {
                        s.cells[ln.start + k] = .{};
                    },
                    2 => {
                        s.n -= ln.len;
                        ln.len = 0;
                    },
                    else => {},
                }
            },
            'G' => s.col = @max(1, firstParam(params, 1)) - 1,
            'C' => s.col += @max(1, firstParam(params, 1)),
            'D' => s.col -|= @max(1, firstParam(params, 1)),
            'J' => if (firstParam(params, 0) >= 2) s.clear(),
            else => {}, // cursor addressing, scroll regions...: a pipe never needs them
        }
    }

    fn sgr(s: *Screen, params: []const u8) void {
        if (params.len == 0) {
            s.st = .{};
            return;
        }
        var it = std.mem.splitAny(u8, params, ";:");
        while (it.next()) |p| {
            const v = std.fmt.parseInt(u16, p, 10) catch 0; // an empty parameter means 0
            switch (v) {
                0 => s.st = .{},
                1 => s.st.bold = true,
                22 => s.st.bold = false,
                30...37 => s.st.fg = ansiFg(@intCast(v - 30)),
                39 => s.st.fg = FG_DEFAULT,
                90...97 => s.st.fg = ansiFg(@intCast(v - 90 + 8)),
                38, 48 => { // extended colour: 5;n or 2;r;g;b. A foreground folds onto the 16; a background is consumed
                    const mode = std.fmt.parseInt(u16, it.next() orelse "", 10) catch 0;
                    var fg: ?u5 = null;
                    if (mode == 5) {
                        fg = color256(std.fmt.parseInt(u8, it.next() orelse "", 10) catch 0);
                    } else if (mode == 2) {
                        const r = std.fmt.parseInt(u8, it.next() orelse "", 10) catch 0;
                        const g = std.fmt.parseInt(u8, it.next() orelse "", 10) catch 0;
                        const bl = std.fmt.parseInt(u8, it.next() orelse "", 10) catch 0;
                        fg = rgbFg(r, g, bl);
                    }
                    if (v == 38) if (fg) |f| {
                        s.st.fg = f;
                    };
                },
                else => {},
            }
        }
    }
};

fn firstParam(params: []const u8, default: usize) usize {
    const end = std.mem.indexOfAny(u8, params, ";:") orelse params.len;
    if (end == 0) return default;
    return std.fmt.parseInt(usize, params[0..end], 10) catch default;
}

fn color256(n: u8) u5 {
    if (n < 16) return ansiFg(@intCast(n));
    if (n >= 232) {
        const l: u8 = @intCast(8 + @as(u16, n - 232) * 10);
        return rgbFg(l, l, l);
    }
    const idx = n - 16;
    const lv = [6]u8{ 0, 95, 135, 175, 215, 255 };
    return rgbFg(lv[idx / 36], lv[(idx / 6) % 6], lv[idx % 6]);
}

/// Fold a 24-bit colour onto the nearest of the 16: each channel past half lights its ANSI bit (red=1,
/// green=2, blue=4); a dark grey becomes bright-black rather than invisible black-on-dark.
fn rgbFg(r: u8, g: u8, b: u8) u5 {
    const mx = @max(r, @max(g, b));
    const mn = @min(r, @min(g, b));
    const idx: u4 = @as(u4, @intFromBool(r >= 128)) | (@as(u4, @intFromBool(g >= 128)) << 1) | (@as(u4, @intFromBool(b >= 128)) << 2);
    if (idx == 0) return ansiFg(if (mx >= 64) A.bright_black else A.black);
    if (idx == 7 and mn >= 200) return ansiFg(A.bright_white);
    return ansiFg(idx);
}

/// The ONE display cell a codepoint becomes, or null for a codepoint that takes no cell (zero-width marks).
/// Kept verbatim: everything the desk's font atlas carries (Latin-1, Greek, a few symbols). Folded: typographic
/// dashes and quotes to ASCII, box drawing to - | +, block elements to #. Anything else draws as '?', so a
/// glyph the atlas lacks still holds its column and the table around it stays aligned.
pub fn foldCp(cp: u21, orig: []const u8, buf: *[3]u8) ?[]const u8 {
    const ascii = struct {
        fn one(b: *[3]u8, c: u8) []const u8 {
            b[0] = c;
            return b[0..1];
        }
    }.one;
    return switch (cp) {
        0x0300...0x036F, 0x200B...0x200F, 0xFE00...0xFE0F, 0xFEFF => null,
        0xA0, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => ascii(buf, ' '),
        0xA1...0xFF, 0x0391...0x03C9, 0x2022, 0x2026, 0x2190...0x2193, 0x25CB, 0x25CF => blk: {
            @memcpy(buf[0..orig.len], orig);
            break :blk buf[0..orig.len];
        },
        0x2010...0x2015, 0x2212 => ascii(buf, '-'),
        0x2018...0x201B, 0x2032 => ascii(buf, '\''),
        0x201C...0x201F, 0x2033 => ascii(buf, '"'),
        0x2713, 0x2714 => ascii(buf, 'v'),
        0x2717, 0x2718 => ascii(buf, 'x'),
        0x2500, 0x2501, 0x2504, 0x2505, 0x2508, 0x2509, 0x254C, 0x254D, 0x2550, 0x2574, 0x2576, 0x2578, 0x257A, 0x257C, 0x257E => ascii(buf, '-'),
        0x2502, 0x2503, 0x2506, 0x2507, 0x250A, 0x250B, 0x254E, 0x254F, 0x2551, 0x2575, 0x2577, 0x2579, 0x257B, 0x257D, 0x257F => ascii(buf, '|'),
        0x2571 => ascii(buf, '/'),
        0x2572 => ascii(buf, '\\'),
        0x2573 => ascii(buf, 'X'),
        0x250C...0x254B, 0x2552...0x2570 => ascii(buf, '+'),
        0x2580...0x259F => ascii(buf, '#'),
        else => ascii(buf, '?'),
    };
}

// ---------------------------------------------------------------------------------------------- layout

/// One visual row: `len` cells of logical line `line`, starting at cell offset `off`. `end` marks the row that
/// finishes its logical line (copy puts a newline after it; a wrapped row joins the next).
pub const Row = struct { line: u32, off: u32, len: u32, end: bool };

/// A logical line's drawn length: trailing blanks never show.
pub fn visibleLen(s: *const Screen, li: usize) usize {
    const ln = s.lines[li];
    var n: usize = ln.len;
    while (n > 0 and s.cells[ln.start + n - 1].isBlank()) n -= 1;
    return n;
}

fn layoutLen(s: *const Screen, li: usize, last_min: usize) usize {
    const v = visibleLen(s, li);
    return if (li == s.nl - 1) @max(v, last_min) else v;
}

fn rowsFor(len: usize, cols: usize) usize {
    return if (len == 0) 1 else (len + cols - 1) / cols;
}

/// How many visual rows the screen takes at `cols` columns. `last_min` stretches the last line (a caret
/// standing past the last glyph still needs its row).
pub fn rowCount(s: *const Screen, cols: usize, last_min: usize) usize {
    var total: usize = 0;
    for (0..s.nl) |li| total += rowsFor(layoutLen(s, li, last_min), cols);
    return total;
}

/// Fill `out` with the visual rows from row `first` on; returns how many were written.
pub fn rows(s: *const Screen, cols: usize, last_min: usize, first: usize, out: []Row) usize {
    var vr: usize = 0;
    var w: usize = 0;
    for (0..s.nl) |li| {
        const len = layoutLen(s, li, last_min);
        const nr = rowsFor(len, cols);
        if (vr + nr <= first) {
            vr += nr;
            continue;
        }
        for (0..nr) |k| {
            if (vr + k < first) continue;
            if (w == out.len) return w;
            const off = k * cols;
            const vis = visibleLen(s, li); // a stretched last line still draws only its real cells
            const rl = if (off >= vis) 0 else @min(cols, vis - off);
            out[w] = .{ .line = @intCast(li), .off = @intCast(off), .len = @intCast(rl), .end = k == nr - 1 };
            w += 1;
        }
        vr += nr;
    }
    return w;
}

/// The visual row a cell of the last line falls on, and its column (the caret's place).
pub fn lastLinePos(s: *const Screen, cols: usize, last_min: usize, col: usize) Pos {
    var vr: usize = 0;
    for (0..s.nl - 1) |li| vr += rowsFor(layoutLen(s, li, last_min), cols);
    return .{ .row = vr + col / cols, .col = col % cols };
}

pub const Pos = struct {
    row: usize,
    col: usize,
    pub fn before(a: Pos, b: Pos) bool {
        return a.row < b.row or (a.row == b.row and a.col < b.col);
    }
};

fn putBytes(out: []u8, w: *usize, b: []const u8) bool {
    if (w.* + b.len > out.len) return false;
    @memcpy(out[w.* .. w.* + b.len], b);
    w.* += b.len;
    return true;
}

/// The text between two visual positions (half-open: the cell at `to` is excluded), copied the way a terminal
/// copies a selection: wrapped rows join without a break, each logical line ends in a newline, trailing blanks
/// go. Returns bytes written (stops cleanly when `out` fills).
pub fn copyRange(s: *const Screen, cols: usize, last_min: usize, a: Pos, b: Pos, out: []u8) usize {
    const lo = if (b.before(a)) b else a;
    const hi = if (b.before(a)) a else b;
    var w: usize = 0;
    var buf: [64]Row = undefined;
    var row = lo.row;
    while (row <= hi.row) {
        const got = rows(s, cols, last_min, row, &buf);
        if (got == 0) break;
        for (buf[0..got]) |r| {
            if (row > hi.row) break;
            const c0 = if (row == lo.row) @min(lo.col, r.len) else 0;
            const c1 = if (row == hi.row) @min(hi.col, r.len) else r.len;
            const ln = s.lines[r.line];
            var k = c0;
            while (k < c1) : (k += 1) {
                if (!putBytes(out, &w, s.cells[ln.start + r.off + k].bytes())) return w;
            }
            if (r.end and row < hi.row) {
                if (!putBytes(out, &w, "\n")) return w;
            }
            row += 1;
        }
    }
    return w;
}

/// The whole screen as plain text (the copy-all chip).
pub fn plainText(s: *const Screen, out: []u8) usize {
    var w: usize = 0;
    for (0..s.nl) |li| {
        const ln = s.lines[li];
        for (s.cells[ln.start .. ln.start + visibleLen(s, li)]) |*c| {
            if (!putBytes(out, &w, c.bytes())) return w;
        }
        if (li + 1 < s.nl and !putBytes(out, &w, "\n")) return w;
    }
    return w;
}

/// Is a byte stream at the start of a line — empty, or ending in a newline followed by nothing but colour
/// codes? (The desk wraps stderr and notes in SGR, so a stream's last byte is often an 'm', not text.)
pub fn endsAtLineStart(bytes: []const u8) bool {
    var i = bytes.len;
    while (i > 0) {
        const c = bytes[i - 1];
        if (c == '\n') return true;
        if (c != 'm') return false;
        // step back over one "ESC [ params m"
        var j = i - 1;
        while (j > 0 and ((bytes[j - 1] >= '0' and bytes[j - 1] <= '9') or bytes[j - 1] == ';')) j -= 1;
        if (j < 2 or bytes[j - 1] != '[' or bytes[j - 2] != 0x1B) return false;
        i = j - 2;
    }
    return true;
}

/// The length of the longest prefix of `bytes` that ends on a whole UTF-8 sequence (a trailing partial
/// sequence waits for the rest of its bytes; anything malformed passes through and draws as '?').
pub fn completeUtf8Len(bytes: []const u8) usize {
    var k: usize = 0;
    while (k < 3 and k < bytes.len) : (k += 1) {
        const b = bytes[bytes.len - 1 - k];
        if ((b & 0xC0) == 0x80) continue; // continuation byte: keep looking for the lead
        const need = std.unicode.utf8ByteSequenceLength(b) catch return bytes.len;
        return if (need > k + 1) bytes.len - k - 1 else bytes.len;
    }
    return bytes.len;
}

/// Display cells in a UTF-8 string (one per codepoint; the terminal folds every codepoint to one cell).
pub fn cellCount(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if ((b & 0xC0) != 0x80) n += 1;
    }
    return n;
}

// ---------------------------------------------------------------------------------------------- the shell side

/// How wide PowerShell lays out its tables when the pane shows `cols` columns. PowerShell formats every
/// table (Get-ChildItem, Get-Process, ...) to ONE width decided before the first row prints, and pads each
/// row out to it; the pane then soft-wraps anything wider than itself. The value goes to
/// `Out-String -Width` in the You tab's carrier (chat.zig buildPsScript).
///
/// Never under 80. Below that PowerShell gives a table less room than its columns need and DROPS the ones
/// that do not fit: measured 2026-12-07 on `dir`, whose Name column starts at column 50, 42 columns lost
/// Name entirely and 60 wrapped names inside their own column ("__pycache_" over "_"). At 80 every row is
/// whole, and a narrow pane soft-wraps it like any terminal narrower than its output. A wider pane is used
/// as it is, as a wider terminal window would be.
pub fn psFormatWidth(cols: usize) usize {
    return @max(cols, 80);
}

/// The prompt's path, at most `max` cells: the whole path when it fits; else its root, an ellipsis and as many
/// TRAILING segments as fit (the deepest directory is the one you are in); else the tail of the last segment.
/// A Windows path (drive letter or any backslash) shows with backslashes throughout, the way PowerShell
/// prints it — the desk joins some paths with '/'.
pub fn shortPath(out: []u8, path: []const u8, max: usize) []const u8 {
    var nb: [512]u8 = undefined;
    const win = std.mem.indexOfScalar(u8, path, '\\') != null or (path.len >= 2 and path[1] == ':' and std.ascii.isAlphabetic(path[0]));
    const pn = @min(path.len, nb.len);
    for (path[0..pn], 0..) |c, i| nb[i] = if (win and c == '/') '\\' else c;
    const p = std.mem.trimEnd(u8, nb[0..pn], if (win) "\\" else "/");
    const sep: u8 = if (win) '\\' else '/';
    const full = if (p.len == 0) nb[0..@min(pn, 1)] else p; // "/" or "C:\" trimmed to nothing: keep the root
    if (cellCount(full) <= max or max == 0) return copyOut(out, if (p.len == 2 and p[1] == ':') nb[0..@min(pn, 3)] else full); // "C:" keeps its root slash

    // the root: "C:\", "\\server\share\", "/" or nothing (a relative path)
    var root_len: usize = 0;
    if (p.len >= 2 and p[1] == ':') {
        root_len = if (p.len >= 3 and p[2] == sep) 3 else 2;
    } else if (std.mem.startsWith(u8, p, "\\\\")) {
        var seps: usize = 0;
        var k: usize = 2;
        while (k < p.len) : (k += 1) if (p[k] == '\\') {
            seps += 1;
            if (seps == 2) break;
        };
        root_len = @min(p.len, k + 1);
    } else if (p.len > 0 and p[0] == sep) {
        root_len = 1;
    } else if (std.mem.startsWith(u8, p, "~/")) root_len = 2; // a POSIX prompt's home (promptPath)
    const root = p[0..root_len];
    const ell = "\xE2\x80\xA6"; // one cell

    // grow the tail segment by segment from the end while root + ellipsis + tail fits
    var tail_start: usize = p.len;
    var i: usize = p.len;
    while (i > root_len) {
        i -= 1;
        if (p[i] != sep) continue;
        if (cellCount(root) + 1 + cellCount(p[i..]) > max) break;
        tail_start = i;
    }
    if (tail_start < p.len) {
        var w: usize = 0;
        _ = putBytes(out, &w, root);
        _ = putBytes(out, &w, ell);
        _ = putBytes(out, &w, p[tail_start..]);
        return out[0..w];
    }
    // not even one whole segment fits: an ellipsis and the last cells of the path
    var start = p.len;
    var cells: usize = 0;
    while (start > 0 and cells + 1 < max) {
        start -= 1;
        while (start > 0 and (p[start] & 0xC0) == 0x80) start -= 1;
        cells += 1;
    }
    var w: usize = 0;
    _ = putBytes(out, &w, ell);
    _ = putBytes(out, &w, p[start..]);
    return out[0..w];
}

fn copyOut(out: []u8, s: []const u8) []const u8 {
    const n = @min(out.len, s.len);
    @memcpy(out[0..n], s[0..n]);
    return out[0..n];
}

/// PowerShell's token kinds, coloured with PSReadLine's defaults (see psTokColor).
pub const Tok = enum(u4) { plain, command, keyword, param, operator, string, variable, number, comment };

/// PSReadLine's default palette: commands yellow, parameters and operators dark grey, strings dark cyan,
/// variables and keywords green, numbers white, comments dark green.
pub fn psTokColor(k: Tok) u5 {
    return switch (k) {
        .plain => FG_DEFAULT,
        .command => ansiFg(A.bright_yellow),
        .keyword => ansiFg(A.bright_green),
        .param, .operator => ansiFg(A.bright_black),
        .string => ansiFg(A.cyan),
        .variable => ansiFg(A.bright_green),
        .number => ansiFg(A.bright_white),
        .comment => ansiFg(A.green),
    };
}

const ps_keywords = [_][]const u8{ "if", "elseif", "else", "foreach", "for", "while", "do", "until", "switch", "function", "filter", "return", "break", "continue", "try", "catch", "finally", "throw", "trap", "param", "begin", "process", "end", "exit", "in" };

fn isKeyword(w: []const u8) bool {
    for (ps_keywords) |k| if (std.ascii.eqlIgnoreCase(k, w)) return true;
    return false;
}

fn isWordByte(c: u8) bool {
    return !(c == ' ' or c == '\t' or c == '|' or c == ';' or c == '&' or c == '(' or c == ')' or c == '{' or
        c == '}' or c == '\'' or c == '"' or c == ',' or c == '>' or c == '<' or c == '=' or c == '\n');
}

/// Colour a PowerShell command line the way PSReadLine does as you type: `kinds[i]` gets the kind of byte
/// i (kinds.len >= line.len). A lexer for colour, not a parser: it never rejects a line.
pub fn psTokens(line: []const u8, kinds: []Tok) void {
    std.debug.assert(kinds.len >= line.len);
    var expect_cmd = true; // the next bareword names a command
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        const start = i;
        var kind: Tok = .plain;
        if (c == ' ' or c == '\t') {
            i += 1;
        } else if (c == '#') {
            kind = .comment;
            i = line.len;
        } else if (c == '\'' or c == '"') {
            kind = .string;
            i += 1;
            while (i < line.len) : (i += 1) {
                if (c == '"' and line[i] == '`' and i + 1 < line.len) {
                    i += 1;
                    continue;
                }
                if (line[i] == c) {
                    if (i + 1 < line.len and line[i + 1] == c) { // '' / "" is the quote itself
                        i += 1;
                        continue;
                    }
                    i += 1;
                    break;
                }
            }
            expect_cmd = false;
        } else if (c == '$') {
            kind = .variable;
            i += 1;
            if (i < line.len and line[i] == '{') {
                while (i < line.len and line[i] != '}') i += 1;
                if (i < line.len) i += 1;
            } else {
                while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_' or line[i] == ':' or line[i] == '?')) i += 1;
            }
            expect_cmd = false;
        } else if (c == '|' or c == ';' or c == '&') {
            kind = .operator;
            i += 1;
            if (i < line.len and (line[i] == '|' or line[i] == '&')) i += 1;
            expect_cmd = true;
        } else if (c == '(' or c == '{') {
            i += 1;
            expect_cmd = true;
        } else if (c == ')' or c == '}' or c == ',') {
            i += 1;
            expect_cmd = false;
        } else if (c == '>' or c == '<' or c == '=') {
            kind = .operator;
            i += 1;
            while (i < line.len and (line[i] == '>' or line[i] == '=' or line[i] == '&' or std.ascii.isDigit(line[i]))) i += 1;
            expect_cmd = false;
        } else {
            i += 1; // the first byte always belongs to the word (a stray control byte must not stall the lexer)
            while (i < line.len and isWordByte(line[i])) i += 1;
            const w = line[start..i];
            if (w[0] == '-' and w.len > 1 and std.ascii.isAlphabetic(w[1]) and !expect_cmd) {
                kind = .param;
            } else if (std.ascii.isDigit(w[0]) and !expect_cmd) {
                kind = .number;
            } else if (expect_cmd) {
                kind = if (isKeyword(w)) .keyword else .command;
                expect_cmd = isKeyword(w); // `foreach (`, `if (`: the paren brings the next command
            }
        }
        @memset(kinds[start..i], kind);
    }
}

/// Write `cmd` coloured with SGR codes from psTokens, ending in a reset. Returns the bytes written; a command
/// that cannot fit is written plain (still whole when `out` can hold it).
pub fn colorPs(out: []u8, cmd: []const u8) []const u8 {
    var kinds: [1024]Tok = undefined;
    if (cmd.len > kinds.len) return copyOut(out, cmd);
    psTokens(cmd, kinds[0..cmd.len]);
    var w: usize = 0;
    var cur: ?u5 = null;
    for (cmd, 0..) |c, i| {
        const fg = psTokColor(kinds[i]);
        if (cur == null or cur.? != fg) {
            var sb: [12]u8 = undefined;
            if (!putBytes(out, &w, sgrFor(&sb, fg))) return copyOut(out, cmd);
            cur = fg;
        }
        if (!putBytes(out, &w, &.{c})) return copyOut(out, cmd);
    }
    if (!putBytes(out, &w, "\x1b[0m")) return copyOut(out, cmd);
    return out[0..w];
}

/// The SGR sequence that selects cell colour `fg` (the inverse of the parser's mapping).
pub fn sgrFor(buf: *[12]u8, fg: u5) []const u8 {
    if (fg == FG_DEFAULT) return std.fmt.bufPrint(buf, "\x1b[39m", .{}) catch "";
    if (fg == FG_DIM) return std.fmt.bufPrint(buf, "\x1b[90m", .{}) catch "";
    const n: u8 = @intCast(fg - 1);
    return std.fmt.bufPrint(buf, "\x1b[{d}m", .{if (n < 8) 30 + @as(u16, n) else 90 + @as(u16, n - 8)}) catch "";
}

/// The shell behind a console tab, read from the user's environment (chat.zig detectShell): on Windows the You
/// tab runs Windows PowerShell, else PowerShell 7, else cmd; on macOS and Linux it runs the login shell $SHELL
/// names. The prompt, the colours of the line being typed, Tab completion and the hint line all follow it.
pub const Shell = enum(u8) {
    powershell, // Windows PowerShell (powershell.exe)
    pwsh, // PowerShell 7 and later
    cmd,
    bash,
    zsh,
    fish,
    sh, // any other POSIX shell: dash, ksh, ash, sh itself

    pub fn isPs(s: Shell) bool {
        return s == .powershell or s == .pwsh;
    }

    pub fn isPosix(s: Shell) bool {
        return switch (s) {
            .bash, .zsh, .fish, .sh => true,
            .powershell, .pwsh, .cmd => false,
        };
    }

    /// The shell a program path names, by its file name (any case, a `.exe` dropped). A name it does not
    /// know is a POSIX `sh`: every shell a POSIX login names takes `-c`.
    pub fn fromPath(path: []const u8) Shell {
        const cut = if (std.mem.lastIndexOfAny(u8, path, "\\/")) |k| k + 1 else 0;
        var name = path[cut..];
        if (name.len > 4 and std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".exe")) name = name[0 .. name.len - 4];
        if (std.ascii.eqlIgnoreCase(name, "powershell")) return .powershell;
        if (std.ascii.eqlIgnoreCase(name, "pwsh")) return .pwsh;
        if (std.ascii.eqlIgnoreCase(name, "cmd")) return .cmd;
        if (std.ascii.eqlIgnoreCase(name, "bash")) return .bash;
        if (std.ascii.eqlIgnoreCase(name, "zsh")) return .zsh;
        if (std.ascii.eqlIgnoreCase(name, "fish")) return .fish;
        return .sh;
    }

    /// The name the console's hint line gives the shell.
    pub fn label(s: Shell) []const u8 {
        return switch (s) {
            .powershell => "PowerShell",
            .pwsh => "PowerShell 7",
            .cmd => "Command Prompt",
            .bash => "bash",
            .zsh => "zsh",
            .fish => "fish",
            .sh => "sh",
        };
    }
};

/// The shell a console tab defaults to before detection has run: what the platform always has.
pub const default_shell: Shell = if (@import("builtin").os.tag == .windows) .powershell else .sh;

/// The prompt a shell shows before a command, each in its own default style: PowerShell's `PS <path>> `, cmd's
/// `<path>>` (no space after the '>'), zsh's `<path> % `, fish's `<path>> ` and the POSIX `<path> $ `. `path`
/// is already shortened (promptPath).
pub fn prompt(out: []u8, shell: Shell, path: []const u8) []const u8 {
    const r = switch (shell) {
        .powershell, .pwsh => std.fmt.bufPrint(out, "PS {s}> ", .{path}),
        .cmd => std.fmt.bufPrint(out, "{s}>", .{path}),
        .zsh => std.fmt.bufPrint(out, "{s} % ", .{path}),
        .fish => std.fmt.bufPrint(out, "{s}> ", .{path}),
        .bash, .sh => std.fmt.bufPrint(out, "{s} $ ", .{path}),
    };
    return r catch copyOut(out, ">");
}

/// The path a prompt shows: a POSIX shell writes the home directory as `~` (`~/src/app`), and every shell
/// shortens the path to `max` cells (shortPath).
pub fn promptPath(out: []u8, shell: Shell, path: []const u8, home: []const u8, max: usize) []const u8 {
    var tb: [520]u8 = undefined;
    var p = path;
    const h = std.mem.trimEnd(u8, home, "/");
    if (shell.isPosix() and h.len > 0) {
        if (std.mem.eql(u8, path, h) or (path.len == h.len + 1 and std.mem.startsWith(u8, path, h) and path[h.len] == '/')) {
            p = "~";
        } else if (path.len > h.len and std.mem.startsWith(u8, path, h) and path[h.len] == '/') {
            p = std.fmt.bufPrint(&tb, "~{s}", .{path[h.len..]}) catch path;
        }
    }
    return shortPath(out, p, max);
}

/// The line being typed, coloured the way the shell's own line editor colours it out of the box: PSReadLine
/// colours PowerShell; bash, zsh, sh and cmd show it plain. Ends in a reset when coloured.
pub fn colorLine(out: []u8, shell: Shell, cmd: []const u8) []const u8 {
    return if (shell.isPs()) colorPs(out, cmd) else copyOut(out, cmd);
}

/// The line a terminal leaves in its scrollback after Enter: the prompt, then the command (coloured as the
/// shell's line editor showed it), then a newline.
pub fn echoLine(out: []u8, shell: Shell, path: []const u8, cmd: []const u8) []const u8 {
    var w: usize = 0;
    var pb: [600]u8 = undefined;
    if (!putBytes(out, &w, prompt(&pb, shell, path))) return out[0..w];
    var cb: [8192]u8 = undefined;
    _ = putBytes(out, &w, colorLine(&cb, shell, cmd));
    _ = putBytes(out, &w, "\n");
    return out[0..w];
}

/// The dim line an empty You tab shows: which shell answers and the keys it takes, broken BETWEEN items so a
/// narrow pane never splits "Ctrl+C" across two rows.
pub fn hint(out: []u8, shell: Shell, cols: usize) []const u8 {
    const items = [_][]const u8{ shell.label(), "Tab completes", "\xE2\x86\x91\xE2\x86\x93 history", "Ctrl+C stops", "Ctrl+L clears" };
    const dot = " \xC2\xB7 ";
    var w: usize = 0;
    if (!putBytes(out, &w, "\x1b[90m")) return out[0..0];
    var col: usize = 0;
    for (items, 0..) |item, i| {
        const n = cellCount(item);
        if (i > 0) {
            if (cols > 0 and col + 3 + n > cols) {
                if (!putBytes(out, &w, "\n")) return out[0..w];
                col = 0;
            } else {
                if (!putBytes(out, &w, dot)) return out[0..w];
                col += 3;
            }
        }
        if (!putBytes(out, &w, item)) return out[0..w];
        col += n;
    }
    _ = putBytes(out, &w, "\x1b[39m\n");
    return out[0..w];
}

/// The cells a prompt path may take in a pane `cols` wide: about half the row, so a command has room.
pub fn promptBudget(cols: usize) usize {
    return @max(12, cols / 2);
}

// ---------------------------------------------------------------------------------------------- Tab completion

/// The word Tab completes: from the start of the argument under the caret to the caret. `quote` is the quote
/// the word opened with (0 when bare); `text` excludes it.
pub const Word = struct { start: usize, text: []const u8, quote: u8 };

/// The word under the caret. In a POSIX shell a backslash escapes the next character (`my\ dir` is one word);
/// in PowerShell and cmd it is a path separator. A word whose quote is already closed (`'my dir\'`, a previous
/// completion) comes back without its closing quote, so Tab can go on from it.
pub fn completionWord(line: []const u8, caret: usize, shell: Shell) Word {
    const end = @min(caret, line.len);
    const posix = shell.isPosix();
    var quote: u8 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < end) : (i += 1) {
        const c = line[i];
        if (posix and c == '\\' and quote != '\'') {
            i += 1; // the escaped character belongs to the word, whatever it is
            continue;
        }
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            start = i;
        } else if (c == ' ' or c == '\t' or c == '|' or c == ';' or c == '(' or c == '{' or c == ',' or c == '=' or (posix and (c == '&' or c == '<' or c == '>'))) start = i + 1;
    }
    if (start < end and (line[start] == '\'' or line[start] == '"')) {
        const q = line[start];
        var text = line[start + 1 .. end];
        if (text.len > 0 and text[text.len - 1] == q) text = text[0 .. text.len - 1];
        return .{ .start = start, .text = text, .quote = q };
    }
    return .{ .start = start, .text = line[@min(start, end)..end], .quote = 0 };
}

/// The word as the file system names it: a POSIX shell's backslash escapes taken out (`my\ dir` is `my dir`)
/// unless the word is single-quoted, where a backslash is itself. PowerShell and cmd words come back as typed.
pub fn wordPath(out: []u8, shell: Shell, w: Word) []const u8 {
    if (!shell.isPosix() or w.quote == '\'') return copyOut(out, w.text);
    var o: usize = 0;
    var i: usize = 0;
    while (i < w.text.len and o < out.len) : (i += 1) {
        if (w.text[i] == '\\' and i + 1 < w.text.len) i += 1;
        out[o] = w.text[i];
        o += 1;
    }
    return out[0..o];
}

/// Split a path into the directory it names and the name prefix inside it: "src\ma" -> ("src\", "ma"). A POSIX
/// shell separates with '/' only; Windows shells take either.
pub fn splitDir(word: []const u8, shell: Shell) struct { dir: []const u8, name: []const u8 } {
    const seps: []const u8 = if (shell.isPosix()) "/" else "\\/";
    const cut = if (std.mem.lastIndexOfAny(u8, word, seps)) |k| k + 1 else 0;
    return .{ .dir = word[0..cut], .name = word[cut..] };
}

/// Does Tab offer `name` for `prefix`? Windows shells match ignoring ASCII case, as Windows names compare;
/// POSIX shells match case exactly and offer a dot file only once the prefix itself starts with a dot.
pub fn prefixMatch(name: []const u8, prefix: []const u8, shell: Shell) bool {
    if (name.len < prefix.len) return false;
    if (!shell.isPosix()) return std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix);
    if (name.len > 0 and name[0] == '.' and (prefix.len == 0 or prefix[0] != '.')) return false;
    return std.mem.eql(u8, name[0..prefix.len], prefix);
}

/// The directory a completion lists: the word's directory part against the shell's cwd. `~` (alone or before a
/// separator) is the home directory, as PowerShell and the POSIX shells read it. "" when it cannot be named.
pub fn completionDir(out: []u8, shell: Shell, cwd: []const u8, dir: []const u8, home: []const u8) []const u8 {
    if (dir.len == 0) return std.fmt.bufPrint(out, "{s}", .{cwd}) catch "";
    const posix = shell.isPosix();
    const is_sep = struct {
        fn f(c: u8, px: bool) bool {
            return c == '/' or (!px and c == '\\');
        }
    }.f;
    if (dir[0] == '~' and home.len > 0 and (dir.len == 1 or is_sep(dir[1], posix)))
        return std.fmt.bufPrint(out, "{s}{s}", .{ home, dir[1..] }) catch "";
    const abs = is_sep(dir[0], posix) or (!posix and dir.len >= 2 and dir[1] == ':');
    if (abs) return std.fmt.bufPrint(out, "{s}", .{dir}) catch "";
    return std.fmt.bufPrint(out, "{s}{c}{s}", .{ cwd, @as(u8, if (posix) '/' else '\\'), dir }) catch "";
}

/// The text a completion puts in place of the word, in the shell's own style. `dir` is the directory part as
/// the file system names it (wordPath), `quote` the quote the word opened with (0 when bare).
/// - PowerShell: the directory as typed or `.\` for a bare name, a trailing `\` for a directory, and single
///   quotes around the whole path (a `'` doubled) when it holds a space or anything PowerShell reads as syntax.
/// - cmd: no `.\`, a trailing `\`, and double quotes around a path with a space or a character cmd reads.
/// - POSIX shells: a trailing `/`, and each special character escaped with a backslash, as bash and zsh do;
///   inside a quote the word keeps that quote instead. A directory leaves its quote open, so the next Tab
///   carries on inside it.
pub fn completionText(out: []u8, shell: Shell, dir: []const u8, name: []const u8, is_dir: bool, quote: u8) []const u8 {
    var body: [600]u8 = undefined;
    var w: usize = 0;
    const lead = if (dir.len == 0 and shell.isPs()) ".\\" else dir;
    const sep: []const u8 = if (shell.isPosix()) "/" else "\\";
    if (!putBytes(&body, &w, lead) or !putBytes(&body, &w, name)) return copyOut(out, name);
    if (is_dir and !putBytes(&body, &w, sep)) return copyOut(out, name);
    const b = body[0..w];
    var o: usize = 0;
    switch (shell) {
        .powershell, .pwsh => {
            var needs_quote = quote != 0;
            for (b) |c| {
                if (c == ' ' or c == '\'' or c == '"' or c == '$' or c == '`' or c == '&' or c == '(' or c == ')' or c == '{' or c == '}' or c == ';' or c == ',' or c == '@' or c == '#' or c == '|') needs_quote = true;
            }
            if (!needs_quote) return copyOut(out, b);
            if (!putBytes(out, &o, "'")) return copyOut(out, b);
            for (b) |c| {
                if (!putBytes(out, &o, &.{c})) return out[0..o];
                if (c == '\'' and !putBytes(out, &o, "'")) return out[0..o];
            }
            _ = putBytes(out, &o, "'");
        },
        .cmd => {
            var needs_quote = quote != 0;
            for (b) |c| {
                if (c == ' ' or c == '&' or c == '(' or c == ')' or c == '[' or c == ']' or c == '{' or c == '}' or c == '^' or c == '=' or c == ';' or c == '!' or c == '\'' or c == '+' or c == ',' or c == '`' or c == '~') needs_quote = true;
            }
            if (!needs_quote) return copyOut(out, b);
            if (!putBytes(out, &o, "\"") or !putBytes(out, &o, b)) return copyOut(out, b);
            _ = putBytes(out, &o, "\"");
        },
        .bash, .zsh, .fish, .sh => {
            if (quote == '\'') {
                if (!putBytes(out, &o, "'")) return copyOut(out, b);
                for (b) |c| {
                    const ok = if (c == '\'') putBytes(out, &o, "'\\''") else putBytes(out, &o, &.{c}); // ' -> '\''
                    if (!ok) return out[0..o];
                }
                if (!is_dir) _ = putBytes(out, &o, "'");
            } else if (quote == '"') {
                if (!putBytes(out, &o, "\"")) return copyOut(out, b);
                for (b) |c| {
                    if ((c == '"' or c == '$' or c == '`' or c == '\\') and !putBytes(out, &o, "\\")) return out[0..o];
                    if (!putBytes(out, &o, &.{c})) return out[0..o];
                }
                if (!is_dir) _ = putBytes(out, &o, "\"");
            } else {
                for (b) |c| {
                    const special = c == ' ' or c == '\t' or c == '\'' or c == '"' or c == '\\' or c == '$' or c == '`' or
                        c == '&' or c == ';' or c == '|' or c == '(' or c == ')' or c == '<' or c == '>' or c == '*' or
                        c == '?' or c == '[' or c == ']' or c == '!' or c == '#' or c == '{' or c == '}';
                    if (special and !putBytes(out, &o, "\\")) return out[0..o];
                    if (!putBytes(out, &o, &.{c})) return out[0..o];
                }
            }
        },
    }
    return out[0..o];
}

// ---------------------------------------------------------------------------------------------- tests

fn testScreen(cells: []Cell, lines: []Line, bytes: []const u8) Screen {
    var s = Screen.init(cells, lines);
    s.feed(bytes);
    return s;
}

fn lineText(s: *const Screen, li: usize, buf: []u8) []const u8 {
    var w: usize = 0;
    const ln = s.lines[li];
    for (s.cells[ln.start .. ln.start + visibleLen(s, li)]) |*c| _ = putBytes(buf, &w, c.bytes());
    return buf[0..w];
}

test "term: PowerShell's padded table rows wrap cleanly — no lost characters, no blank rows" {
    // The exact shape PowerShell 5.1 writes into a redirected stdout: each row padded to 120 columns, CRLF.
    var row: [122]u8 = undefined;
    const text = "-a----        2026-12-05   8:21 AM          5558 release_notes.md";
    @memset(&row, ' ');
    @memcpy(row[0..text.len], text);
    row[119] = '\r';
    row[120] = '\n';
    var cells: [2048]Cell = undefined;
    var lines: [64]Line = undefined;
    const s = testScreen(&cells, &lines, row[0..121]);
    // one logical line (plus the empty one the LF opened), wrapped at 52 columns into exactly two rows
    try std.testing.expectEqual(@as(usize, 2), s.nl);
    try std.testing.expectEqual(text.len, visibleLen(&s, 0));
    var out: [8]Row = undefined;
    const n = rows(&s, 52, 0, 0, &out);
    try std.testing.expectEqual(@as(usize, 3), n); // two rows of the line + the empty trailing line
    try std.testing.expectEqual(@as(u32, 52), out[0].len);
    try std.testing.expectEqual(@as(u32, text.len - 52), out[1].len);
    try std.testing.expect(out[1].end and !out[0].end);
    // the copied text is the original row, whole and unpadded
    var cb: [256]u8 = undefined;
    try std.testing.expectEqualStrings(text, cb[0..plainText(&s, &cb)][0..text.len]);
}

test "term: bare CR redraws the line (progress bars), CRLF does not" {
    var cells: [256]Cell = undefined;
    var lines: [16]Line = undefined;
    var s = testScreen(&cells, &lines, "downloading 10%\rdownloading 100%\r\ndone\r\n");
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("downloading 100%", lineText(&s, 0, &b));
    try std.testing.expectEqualStrings("done", lineText(&s, 1, &b));
    // a shorter redraw leaves the old tail, exactly like a real terminal (programs pad or erase it themselves)
    s.clear();
    s.feed("abcdef\rxy");
    try std.testing.expectEqualStrings("xycdef", lineText(&s, 0, &b));
    s.feed("\x1b[K");
    try std.testing.expectEqualStrings("xy", lineText(&s, 0, &b));
}

test "term: tabs stop every 8 columns and backspace steps back" {
    var cells: [256]Cell = undefined;
    var lines: [16]Line = undefined;
    const s = testScreen(&cells, &lines, "a\tb\n12345678\tc\nabc\x08X");
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a       b", lineText(&s, 0, &b));
    try std.testing.expectEqualStrings("12345678        c", lineText(&s, 1, &b));
    try std.testing.expectEqualStrings("abX", lineText(&s, 2, &b));
}

test "term: SGR colours land on cells; titles and private modes print nothing" {
    var cells: [256]Cell = undefined;
    var lines: [16]Line = undefined;
    const s = testScreen(&cells, &lines, "\x1b]0;window title\x07\x1b[?25l\x1b[31mred\x1b[0m \x1b[1;92mok\x1b[m \x1b[38;5;9mx\x1b[38;2;250;250;250my");
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("red ok xy", lineText(&s, 0, &b));
    try std.testing.expectEqual(ansiFg(A.red), cells[0].st.fg);
    try std.testing.expectEqual(FG_DEFAULT, cells[3].st.fg);
    try std.testing.expectEqual(ansiFg(A.bright_green), cells[4].st.fg);
    try std.testing.expect(cells[4].st.bold);
    try std.testing.expectEqual(ansiFg(9), cells[7].st.fg); // 256-colour 9 = bright red
    try std.testing.expectEqual(ansiFg(A.bright_white), cells[8].st.fg); // near-white truecolour
}

test "term: every codepoint takes one cell; unknown glyphs hold their column" {
    var cells: [256]Cell = undefined;
    var lines: [16]Line = undefined;
    // box drawing (tree/table output), an em dash, a zero-width joiner, an emoji, Latin-1
    var s = testScreen(&cells, &lines, "\xE2\x94\x9C\xE2\x94\x80\xE2\x94\x80 a\xE2\x80\x94b\xE2\x80\x8Dc\xF0\x9F\x98\x80d caf\xC3\xA9");
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("+-- a-bc?d caf\xC3\xA9", lineText(&s, 0, &b));
    // a UTF-8 sequence cut by the ring is one '?', never a crash
    s.clear();
    s.feed("ok\xC3");
    try std.testing.expectEqualStrings("ok?", lineText(&s, 0, &b));
}

test "term: overflow forgets the oldest lines and keeps the newest" {
    var cells: [64]Cell = undefined;
    var lines: [8]Line = undefined;
    var s = Screen.init(&cells, &lines);
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        var lb: [16]u8 = undefined;
        s.feed(std.fmt.bufPrint(&lb, "line{d}\n", .{i}) catch unreachable);
    }
    var b: [64]u8 = undefined;
    try std.testing.expect(s.nl <= lines.len);
    try std.testing.expectEqualStrings("line39", lineText(&s, s.nl - 2, &b));
}

test "term: copy joins wrapped rows and breaks logical lines" {
    var cells: [256]Cell = undefined;
    var lines: [16]Line = undefined;
    var s = testScreen(&cells, &lines, "abcdefghij\nxyz\n");
    // at 4 columns: abcd / efgh / ij / xyz / (empty)
    var b: [64]u8 = undefined;
    const n = copyRange(&s, 4, 0, .{ .row = 1, .col = 1 }, .{ .row = 3, .col = 2 }, &b);
    try std.testing.expectEqualStrings("fghij\nxy", b[0..n]);
    // reversed endpoints select the same text
    const m = copyRange(&s, 4, 0, .{ .row = 3, .col = 2 }, .{ .row = 1, .col = 1 }, &b);
    try std.testing.expectEqualStrings("fghij\nxy", b[0..m]);
    // the caret's row: a caret past the last glyph stretches the last line onto its own row
    s.feed("abcd");
    const p = lastLinePos(&s, 4, 5, 4);
    try std.testing.expectEqual(@as(usize, 5), p.row);
    try std.testing.expectEqual(@as(usize, 0), p.col);
    try std.testing.expectEqual(@as(usize, 6), rowCount(&s, 4, 5));
}

test "term: shortPath keeps the root and the deepest segments" {
    var b: [128]u8 = undefined;
    const deep = "C:\\Users\\someone\\src\\app\\data\\u1\\_chat\\builds\\c6b14";
    try std.testing.expectEqualStrings(deep, shortPath(&b, deep, 200));
    try std.testing.expectEqualStrings("C:\\\xE2\x80\xA6\\builds\\c6b14", shortPath(&b, deep, 20));
    try std.testing.expectEqualStrings("C:\\\xE2\x80\xA6\\c6b14", shortPath(&b, deep, 12));
    // the desk joins some paths with '/': a Windows path still prints with backslashes
    try std.testing.expectEqualStrings("C:\\a\\b\\work", shortPath(&b, "C:\\a/b/work/", 40));
    try std.testing.expectEqualStrings("/home/u/src", shortPath(&b, "/home/u/src", 40));
    try std.testing.expectEqualStrings("/\xE2\x80\xA6/src", shortPath(&b, "/home/someone/src", 8));
    try std.testing.expectEqualStrings("C:\\", shortPath(&b, "C:\\", 40));
    // not even the last segment fits: its tail
    try std.testing.expectEqual(@as(usize, 6), cellCount(shortPath(&b, "C:\\averyveryverylongname", 6)));
}

test "term: PowerShell tokens take PSReadLine's colours" {
    const line = "Get-ChildItem -Force $env:TEMP | where { $_.Length -gt 10 } # big ones";
    var k: [128]Tok = undefined;
    psTokens(line, k[0..line.len]);
    try std.testing.expectEqual(Tok.command, k[0]); // Get-ChildItem
    try std.testing.expectEqual(Tok.param, k[14]); // -Force
    try std.testing.expectEqual(Tok.variable, k[21]); // $env:TEMP
    try std.testing.expectEqual(Tok.operator, k[31]); // |
    try std.testing.expectEqual(Tok.command, k[33]); // where (a command again after the pipe)
    try std.testing.expectEqual(Tok.variable, k[41]); // $_ inside the block
    try std.testing.expectEqual(Tok.number, k[56]); // 10
    try std.testing.expectEqual(Tok.comment, k[line.len - 1]);
    const q = "echo 'it''s' \"a`\"b\" 3";
    var kq: [64]Tok = undefined;
    psTokens(q, kq[0..q.len]);
    try std.testing.expectEqual(Tok.string, kq[5]);
    try std.testing.expectEqual(Tok.string, kq[11]); // the doubled quote stays inside the string
    try std.testing.expectEqual(Tok.string, kq[18]); // the backtick-escaped quote stays inside
    try std.testing.expectEqual(Tok.number, kq[q.len - 1]);
    // the coloured echo parses back to the same text
    var eb: [256]u8 = undefined;
    const echo = echoLine(&eb, .powershell, "C:\\x", "dir -Force");
    var cells: [256]Cell = undefined;
    var lines: [16]Line = undefined;
    const s = testScreen(&cells, &lines, echo);
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("PS C:\\x> dir -Force", lineText(&s, 0, &b));
    try std.testing.expectEqual(psTokColor(.command), cells[9].st.fg);
    try std.testing.expectEqual(psTokColor(.param), cells[13].st.fg);
    try std.testing.expectEqual(@as(usize, 2), s.nl);
    // cmd's prompt has no space after '>'
    var pb: [64]u8 = undefined;
    try std.testing.expectEqualStrings("C:\\x>", prompt(&pb, .cmd, "C:\\x"));
}

test "term: each shell keeps its own prompt, and only PowerShell colours the typed line" {
    var pb: [64]u8 = undefined;
    try std.testing.expectEqualStrings("PS C:\\x> ", prompt(&pb, .powershell, "C:\\x"));
    try std.testing.expectEqualStrings("PS C:\\x> ", prompt(&pb, .pwsh, "C:\\x"));
    try std.testing.expectEqualStrings("~/src $ ", prompt(&pb, .bash, "~/src"));
    try std.testing.expectEqualStrings("~/src $ ", prompt(&pb, .sh, "~/src"));
    try std.testing.expectEqualStrings("~/src % ", prompt(&pb, .zsh, "~/src"));
    try std.testing.expectEqualStrings("~/src> ", prompt(&pb, .fish, "~/src"));
    var eb: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/tmp $ ls -la\n", echoLine(&eb, .bash, "/tmp", "ls -la"));
    try std.testing.expectEqualStrings("C:\\x>dir /b\n", echoLine(&eb, .cmd, "C:\\x", "dir /b"));
    try std.testing.expect(std.mem.indexOf(u8, echoLine(&eb, .powershell, "C:\\x", "dir"), "\x1b[") != null);
    // the shell a program path names
    try std.testing.expectEqual(Shell.zsh, Shell.fromPath("/bin/zsh"));
    try std.testing.expectEqual(Shell.bash, Shell.fromPath("/usr/local/bin/bash"));
    try std.testing.expectEqual(Shell.fish, Shell.fromPath("/opt/homebrew/bin/fish"));
    try std.testing.expectEqual(Shell.sh, Shell.fromPath("/bin/dash"));
    try std.testing.expectEqual(Shell.pwsh, Shell.fromPath("C:\\Program Files\\PowerShell\\7\\pwsh.exe"));
    try std.testing.expectEqual(Shell.powershell, Shell.fromPath("C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\PowerShell.EXE"));
    try std.testing.expectEqual(Shell.cmd, Shell.fromPath("C:\\Windows\\system32\\cmd.exe"));
    // a POSIX prompt shows home as ~, and only a whole segment of it
    var hb: [128]u8 = undefined;
    try std.testing.expectEqualStrings("~", promptPath(&hb, .bash, "/home/someone", "/home/someone", 40));
    try std.testing.expectEqualStrings("~/src/app", promptPath(&hb, .zsh, "/home/someone/src/app", "/home/someone/", 40));
    try std.testing.expectEqualStrings("/home/someone2/x", promptPath(&hb, .bash, "/home/someone2/x", "/home/someone", 40));
    try std.testing.expectEqualStrings("~/\xE2\x80\xA6/c/deep", promptPath(&hb, .bash, "/home/someone/a/b/c/deep", "/home/someone", 10));
    try std.testing.expectEqualStrings("C:\\Users\\someone", promptPath(&hb, .powershell, "C:\\Users\\someone", "C:\\Users\\someone", 40));
}

test "term: the hint names the shell and breaks only between its items" {
    var b: [256]u8 = undefined;
    var cells: [256]Cell = undefined;
    var lines: [16]Line = undefined;
    const wide = testScreen(&cells, &lines, hint(&b, .zsh, 200));
    var lb: [128]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, lineText(&wide, 0, &lb), "zsh \xC2\xB7 Tab completes"));
    try std.testing.expectEqual(@as(usize, 2), wide.nl); // one line, then the cursor's empty one
    var cells2: [256]Cell = undefined;
    var lines2: [16]Line = undefined;
    const narrow = testScreen(&cells2, &lines2, hint(&b, .powershell, 30));
    try std.testing.expect(narrow.nl > 2);
    var li: usize = 0;
    while (li + 1 < narrow.nl) : (li += 1) {
        const t = lineText(&narrow, li, &lb);
        try std.testing.expect(cellCount(t) <= 30);
        try std.testing.expect(!std.mem.endsWith(u8, t, "Ctrl+")); // never split inside an item
    }
}

test "term: line starts see through colour codes; partial UTF-8 waits for its tail" {
    try std.testing.expect(endsAtLineStart(""));
    try std.testing.expect(endsAtLineStart("out\n"));
    try std.testing.expect(endsAtLineStart("out\n\x1b[39m"));
    try std.testing.expect(endsAtLineStart("err\n\x1b[31m\x1b[0m"));
    try std.testing.expect(!endsAtLineStart("no newline"));
    try std.testing.expect(!endsAtLineStart("half\x1b[31mred\x1b[39m"));
    try std.testing.expect(!endsAtLineStart("item"));
    try std.testing.expectEqual(@as(usize, 3), completeUtf8Len("abc"));
    try std.testing.expectEqual(@as(usize, 2), completeUtf8Len("ab\xC3")); // é cut after its lead byte
    try std.testing.expectEqual(@as(usize, 4), completeUtf8Len("ab\xC3\xA9"));
    try std.testing.expectEqual(@as(usize, 1), completeUtf8Len("a\xE2\x80")); // … missing its last byte
    try std.testing.expectEqual(@as(usize, 4), completeUtf8Len("a\xE2\x80\xA6"));
}

test "term: Tab completion picks the word under the caret and quotes like PowerShell" {
    const w1 = completionWord("dir sc", 6, .powershell);
    try std.testing.expectEqualStrings("sc", w1.text);
    try std.testing.expectEqual(@as(usize, 4), w1.start);
    const w2 = completionWord("cat 'my fi", 10, .powershell);
    try std.testing.expectEqualStrings("my fi", w2.text);
    try std.testing.expectEqual(@as(u8, '\''), w2.quote);
    const w3 = completionWord("ls | sort", 9, .powershell);
    try std.testing.expectEqualStrings("sort", w3.text);
    // a closed quote from the previous completion: Tab goes on from inside it
    const w4 = completionWord("cd '.\\my dir\\'", 14, .powershell);
    try std.testing.expectEqualStrings(".\\my dir\\", w4.text);
    const sd = splitDir("src\\ma", .powershell);
    try std.testing.expectEqualStrings("src\\", sd.dir);
    try std.testing.expectEqualStrings("ma", sd.name);
    try std.testing.expect(prefixMatch("Main.zig", "ma", .powershell));
    var b: [128]u8 = undefined;
    try std.testing.expectEqualStrings(".\\scripts\\", completionText(&b, .powershell, "", "scripts", true, 0));
    try std.testing.expectEqualStrings("src\\main.zig", completionText(&b, .powershell, "src\\", "main.zig", false, 0));
    try std.testing.expectEqualStrings("'.\\my dir\\'", completionText(&b, .powershell, "", "my dir", true, 0));
    try std.testing.expectEqualStrings("'.\\it''s.txt'", completionText(&b, .powershell, "", "it's.txt", false, 0));
    // cmd: no .\, double quotes
    try std.testing.expectEqualStrings("scripts\\", completionText(&b, .cmd, "", "scripts", true, 0));
    try std.testing.expectEqualStrings("\"Program Files\\\"", completionText(&b, .cmd, "", "Program Files", true, 0));
    var db: [128]u8 = undefined;
    try std.testing.expectEqualStrings("C:\\w\\src\\", completionDir(&db, .powershell, "C:\\w", "src\\", "C:\\Users\\u"));
    try std.testing.expectEqualStrings("D:\\x\\", completionDir(&db, .cmd, "C:\\w", "D:\\x\\", ""));
    try std.testing.expectEqualStrings("C:\\Users\\u\\Doc", completionDir(&db, .powershell, "C:\\w", "~\\Doc", "C:\\Users\\u"));
}

test "term: Tab completion in a POSIX shell escapes with backslashes and matches case" {
    // a backslash escapes: `my\ fi` is one word, and the file system reads it as "my fi"
    const w = completionWord("cat my\\ fi", 10, .bash);
    try std.testing.expectEqual(@as(usize, 4), w.start);
    try std.testing.expectEqualStrings("my\\ fi", w.text);
    var pb: [64]u8 = undefined;
    try std.testing.expectEqualStrings("my fi", wordPath(&pb, .bash, w));
    // PowerShell reads the same backslash as a separator
    try std.testing.expectEqualStrings("fi", completionWord("cat my\\ fi", 10, .powershell).text);
    // single quotes keep a backslash as itself
    const wq = completionWord("ls 'a\\b", 7, .zsh);
    try std.testing.expectEqualStrings("a\\b", wordPath(&pb, .zsh, wq));
    // only '/' separates
    const sd = splitDir("src/ma", .bash);
    try std.testing.expectEqualStrings("src/", sd.dir);
    try std.testing.expectEqualStrings("ma", sd.name);
    try std.testing.expectEqualStrings("", splitDir("a\\b", .bash).dir);
    // case matters, and dot files wait for a dot
    try std.testing.expect(prefixMatch("main.zig", "ma", .bash));
    try std.testing.expect(!prefixMatch("Main.zig", "ma", .bash));
    try std.testing.expect(!prefixMatch(".bashrc", "", .bash));
    try std.testing.expect(prefixMatch(".bashrc", ".b", .bash));
    try std.testing.expect(prefixMatch(".gitignore", "", .powershell));
    var b: [128]u8 = undefined;
    try std.testing.expectEqualStrings("src/", completionText(&b, .bash, "", "src", true, 0));
    try std.testing.expectEqualStrings("docs/main.zig", completionText(&b, .zsh, "docs/", "main.zig", false, 0));
    try std.testing.expectEqualStrings("my\\ dir/", completionText(&b, .bash, "", "my dir", true, 0));
    try std.testing.expectEqualStrings("it\\'s\\ \\(1\\).txt", completionText(&b, .bash, "", "it's (1).txt", false, 0));
    try std.testing.expectEqualStrings("~/my\\ dir/", completionText(&b, .bash, "~/", "my dir", true, 0));
    // inside a quote the quote is kept: closed after a file, left open after a directory
    try std.testing.expectEqualStrings("'my file'", completionText(&b, .bash, "", "my file", false, '\''));
    try std.testing.expectEqualStrings("'my dir/", completionText(&b, .bash, "", "my dir", true, '\''));
    try std.testing.expectEqualStrings("'it'\\''s'", completionText(&b, .bash, "", "it's", false, '\''));
    try std.testing.expectEqualStrings("\"a \\$b\"", completionText(&b, .zsh, "", "a $b", false, '"'));
    var db: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/w/src/", completionDir(&db, .bash, "/w", "src/", "/home/u"));
    try std.testing.expectEqualStrings("/etc/", completionDir(&db, .zsh, "/w", "/etc/", "/home/u"));
    try std.testing.expectEqualStrings("/home/u/Doc", completionDir(&db, .bash, "/w", "~/Doc", "/home/u"));
    try std.testing.expectEqualStrings("/w", completionDir(&db, .bash, "/w", "", "/home/u"));
}
