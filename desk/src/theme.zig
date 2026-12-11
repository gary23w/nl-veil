//! theme.zig — the visual language for the desktop shell: palette + immediate-mode widget helpers.
//! Palette mirrors the Tokyo Night set in web/public/styles.css so desk and the web UI stay in sync.
//! Immediate-mode: no retained widget tree — draw + hit-test helpers run each frame against raylib.

const std = @import("std");
const rl = @import("raylib");
const log = @import("log.zig");
const assets = @import("assets.zig");

pub const Color = rl.Color;
pub const Rect = rl.Rectangle;
pub const Vec2 = rl.Vector2;

fn hexNibble(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

fn hexByte(hi: u8, lo: u8) u8 {
    return (hexNibble(hi) << 4) | hexNibble(lo);
}

fn hex(comptime s: []const u8) Color {
    return .{ .r = hexByte(s[0], s[1]), .g = hexByte(s[2], s[3]), .b = hexByte(s[4], s[5]), .a = 255 };
}

const Palette = struct {
    bg: Color,
    bg_dark: Color,
    bg_hl: Color,
    bg_sel: Color,
    fg: Color,
    fg_dim: Color,
    comment: Color,
    border: Color,
    blue: Color,
    cyan: Color,
    green: Color,
    magenta: Color,
    orange: Color,
    red: Color,
    yellow: Color,
    teal: Color,
};

// Default dark palette (Tokyo Night, mirrors web/public/styles.css).
// fg is a soft off-white, not pure #fff — full white on a dark ground reads harsh.
const dark_palette = Palette{
    .bg = hex("1a1b26"),
    .bg_dark = hex("16161e"),
    .bg_hl = hex("1f2335"),
    .bg_sel = hex("283457"),
    .fg = hex("e9edfa"),
    .fg_dim = hex("a9b1d6"),
    .comment = hex("565f89"),
    .border = hex("292e42"),
    .blue = hex("7aa2f7"),
    .cyan = hex("7dcfff"),
    .green = hex("9ece6a"),
    .magenta = hex("bb9af7"),
    .orange = hex("ff9e64"),
    .red = hex("f7768e"),
    .yellow = hex("e0af68"),
    .teal = hex("2ac3de"),
};

// Light palette in the same visual language. fg is near-black, not #000 (pure black on a pale ground
// glares in reverse); the border sits close to the panel fills so chrome reads as soft edges.
const light_palette = Palette{
    .bg = hex("f5f7fb"),
    .bg_dark = hex("e9edf5"),
    .bg_hl = hex("dfe7f4"),
    .bg_sel = hex("cfdcf3"),
    .fg = hex("14182b"),
    .fg_dim = hex("46557a"),
    .comment = hex("6d7a99"),
    .border = hex("d3dbe9"),
    .blue = hex("2f6feb"),
    .cyan = hex("0b84a5"),
    .green = hex("2f8f46"),
    .magenta = hex("8a3ffc"),
    .orange = hex("c27a00"),
    .red = hex("c93a4a"),
    .yellow = hex("a06a00"),
    .teal = hex("0f8a83"),
};

// Matrix palette: the Agent Garrett blog's own, the same sixteen values the site and the web
// veil use (docs/css/theme.css). A black ground, soft grey-green text, and one bright green accent (`blue`: links
// and buttons). While it is active the whole shell also renders in the mono (code) face — see
// theFont()/fontForKind(). Accents keep their SEMANTIC jobs: red is still the alarm, orange still the warn.
const matrix_palette = Palette{
    .bg = hex("000000"),
    .bg_dark = hex("07100b"),
    .bg_hl = hex("0b140e"),
    .bg_sel = hex("174d2f"),
    .fg = hex("c5d4c8"),
    .fg_dim = hex("8da494"),
    .comment = hex("718579"),
    .border = hex("0c3b21"),
    .blue = hex("00ef72"),
    .cyan = hex("7eb7ff"),
    .green = hex("16c56b"),
    .magenta = hex("d7a0e8"),
    .orange = hex("ffa000"),
    .red = hex("ff2d55"),
    .yellow = hex("ffcc44"),
    .teal = hex("00aacc"),
};

// Agent Garrett's two official palettes, mirroring src/plug/theme.zig (garrett_dark_colors /
// garrett_light_colors), where the slot-by-slot source of each value is written down.
const garrett_dark_palette = Palette{
    .bg = hex("000000"),
    .bg_dark = hex("080808"),
    .bg_hl = hex("0a0a0a"),
    .bg_sel = hex("303030"),
    .fg = hex("d4d4d4"),
    .fg_dim = hex("a3a3a3"),
    .comment = hex("a3a3a3"),
    .border = hex("2e2e2e"),
    .blue = hex("00ef72"),
    .cyan = hex("7eb7ff"),
    .green = hex("16c56b"),
    .magenta = hex("d7a0e8"),
    .orange = hex("ffa000"),
    .red = hex("ff2d55"),
    .yellow = hex("ffcc44"),
    .teal = hex("00aacc"),
};
const garrett_light_palette = Palette{
    .bg = hex("ffffff"),
    .bg_dark = hex("f7f7f7"),
    .bg_hl = hex("f5f5f5"),
    .bg_sel = hex("cfcfcf"),
    .fg = hex("2b2b2b"),
    .fg_dim = hex("5c5c5c"),
    .comment = hex("5c5c5c"),
    .border = hex("d1d1d1"),
    .blue = hex("000000"),
    .cyan = hex("4f4f4f"),
    .green = hex("000000"),
    .magenta = hex("4f4f4f"),
    .orange = hex("4f4f4f"),
    .red = hex("a2a2a2"),
    .yellow = hex("4f4f4f"),
    .teal = hex("4f4f4f"),
};

pub var bg: Color = light_palette.bg;
pub var bg_dark: Color = light_palette.bg_dark;
pub var bg_hl: Color = light_palette.bg_hl;
pub var bg_sel: Color = light_palette.bg_sel;
pub var fg: Color = light_palette.fg;
pub var fg_dim: Color = light_palette.fg_dim;
pub var comment: Color = light_palette.comment;
pub var border: Color = light_palette.border;
pub var blue: Color = light_palette.blue;
pub var cyan: Color = light_palette.cyan;
pub var green: Color = light_palette.green;
pub var magenta: Color = light_palette.magenta;
pub var orange: Color = light_palette.orange;
pub var red: Color = light_palette.red;
pub var yellow: Color = light_palette.yellow;
pub var teal: Color = light_palette.teal;

fn applyPalette(p: Palette) void {
    bg = p.bg;
    bg_dark = p.bg_dark;
    bg_hl = p.bg_hl;
    bg_sel = p.bg_sel;
    fg = p.fg;
    fg_dim = p.fg_dim;
    comment = p.comment;
    border = p.border;
    blue = p.blue;
    cyan = p.cyan;
    green = p.green;
    magenta = p.magenta;
    orange = p.orange;
    red = p.red;
    yellow = p.yellow;
    teal = p.teal;
}

// ---- theme registry (dynamic) ----------------------------------------------------------------------
// The desk carries the three shipped themes compiled in — the offline floor, always available even with no
// server — and MERGES any user themes the server compiled from <data>/themes/*.lua and cached to
// <data>/themes/themes.json (loadThemesJson). One registry, one active index; the titlebar cycles it, and
// the active theme's mono_ui flag drives the whole-shell mono font. This replaces the old fixed 3-scheme
// enum: a theme is now data (id + name + dark + mono_ui + 16 colors), authored anywhere in the ecosystem.
const MAX_THEMES = 32;
const ID_MAX = 24;
const NAME_MAX = 48;

pub const ThemeInfo = struct {
    id_buf: [ID_MAX]u8 = undefined,
    id_len: u8 = 0,
    name_buf: [NAME_MAX]u8 = undefined,
    name_len: u8 = 0,
    dark: bool = true,
    mono_ui: bool = false,
    palette: Palette = light_palette,

    pub fn id(t: *const ThemeInfo) []const u8 {
        return t.id_buf[0..t.id_len];
    }
    pub fn name(t: *const ThemeInfo) []const u8 {
        return t.name_buf[0..t.name_len];
    }
    fn setId(t: *ThemeInfo, s: []const u8) void {
        t.id_len = @intCast(@min(s.len, ID_MAX));
        @memcpy(t.id_buf[0..t.id_len], s[0..t.id_len]);
    }
    fn setName(t: *ThemeInfo, s: []const u8) void {
        t.name_len = @intCast(@min(s.len, NAME_MAX));
        @memcpy(t.name_buf[0..t.name_len], s[0..t.name_len]);
    }
};

var reg: [MAX_THEMES]ThemeInfo = undefined;
var reg_count: usize = 0;
var cur_theme: usize = 0;
var builtins_ready = false;

fn mkBuiltin(id_s: []const u8, name_s: []const u8, dark: bool, mono: bool, pal: Palette) ThemeInfo {
    var t = ThemeInfo{ .dark = dark, .mono_ui = mono, .palette = pal };
    t.setId(id_s);
    t.setName(name_s);
    return t;
}

/// Seed the shipped themes. Idempotent; safe to call before any load — the registry is never empty
/// once this has run, so the desk always has at least dark/light/matrix even offline.
pub fn initThemes() void {
    if (builtins_ready) return;
    // Agent Garrett has two themes, light and dark, the dashboard's two color modes.
    reg[0] = mkBuiltin("garrett-dark", "Dark", true, true, garrett_dark_palette);
    reg[1] = mkBuiltin("garrett-light", "Light", false, true, garrett_light_palette);
    reg_count = 2;
    cur_theme = 1; // Light, the site's own default color mode
    builtins_ready = true;
}

pub fn count() usize {
    return reg_count;
}
pub fn activeIndex() usize {
    return cur_theme;
}
/// True when the active theme wants the whole UI in the mono/code face (see theFont/fontForKind).
pub fn activeMonoUi() bool {
    return builtins_ready and reg[cur_theme].mono_ui;
}
/// True for Agent Garrett's own two themes, which draw every corner square.
pub fn activeSquare() bool {
    return builtins_ready and std.mem.startsWith(u8, reg[cur_theme].id(), "garrett-");
}
/// The brand mark's tint. The mark art is a white figure: white on a dark theme, black on a light one,
/// the way the site shows it in each color mode.
fn markTint() Color {
    const dark = !builtins_ready or reg[cur_theme].dark;
    const v: u8 = if (dark) 255 else 0;
    return .{ .r = v, .g = v, .b = v, .a = 255 };
}
pub fn activeId() []const u8 {
    return if (reg_count == 0) "light" else reg[cur_theme].id();
}
pub fn activeName() []const u8 {
    return if (reg_count == 0) "Light" else reg[cur_theme].name();
}

/// Apply theme[i] (its 16 colors + mono flag) into the live palette globals every widget reads.
pub fn applyIndex(i: usize) void {
    if (i >= reg_count) return;
    cur_theme = i;
    applyPalette(reg[i].palette);
}

/// Apply the theme with this id; false (unchanged) if not found — a persisted id whose theme was deleted.
pub fn applyById(theme_id: []const u8) bool {
    initThemes();
    // A settings file from before there were only two themes: its dark ones open Dark, the rest stay as they are.
    const want = if (std.mem.eql(u8, theme_id, "dark") or std.mem.eql(u8, theme_id, "matrix")) "garrett-dark" else theme_id;
    for (reg[0..reg_count], 0..) |*t, i| {
        if (std.mem.eql(u8, t.id(), want)) {
            applyIndex(i);
            return true;
        }
    }
    return false;
}

/// Advance to the next theme (the titlebar Theme chip). Wraps. Returns the new active id so the caller
/// can persist it.
pub fn advanceTheme() []const u8 {
    initThemes();
    if (reg_count == 0) return "light";
    applyIndex((cur_theme + 1) % reg_count);
    return activeId();
}

/// Legacy persistence bridge: the desk once wrote a u8 scheme (0 dark / 1 light / 2 matrix). Map it to an
/// id so an old settings.json still resolves. New saves write the id string directly.
/// The theme for a settings file that names none. 1 is what a file that never chose holds, so it gets
/// today's default; 0 and 2 were picked on purpose and keep their legacy themes.
pub fn idForUnset(legacy: u8) []const u8 {
    return if (legacy == 1) "garrett-light" else idForLegacyInt(legacy);
}
pub fn idForLegacyInt(v: u8) []const u8 {
    return switch (v) {
        1 => "garrett-light",
        else => "garrett-dark",
    };
}

fn jsonStr(obj: std.json.ObjectMap, key: [:0]const u8) ?[]const u8 {
    return switch (obj.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}
fn jsonBool(obj: std.json.ObjectMap, key: [:0]const u8, default: bool) bool {
    return switch (obj.get(key) orelse return default) {
        .bool => |b| b,
        else => default,
    };
}
fn hexColor(s: []const u8) ?Color {
    var h = s;
    if (h.len > 0 and h[0] == '#') h = h[1..];
    if (h.len != 6) return null;
    for (h) |ch| switch (ch) {
        '0'...'9', 'a'...'f', 'A'...'F' => {},
        else => return null,
    };
    return .{ .r = hexByte(h[0], h[1]), .g = hexByte(h[2], h[3]), .b = hexByte(h[4], h[5]), .a = 255 };
}
fn applyColorsInto(p: *Palette, obj: std.json.ObjectMap) void {
    const slots = [_]struct { k: [:0]const u8, f: *Color }{
        .{ .k = "bg", .f = &p.bg },           .{ .k = "bg_dark", .f = &p.bg_dark },
        .{ .k = "bg_hl", .f = &p.bg_hl },     .{ .k = "bg_sel", .f = &p.bg_sel },
        .{ .k = "fg", .f = &p.fg },           .{ .k = "fg_dim", .f = &p.fg_dim },
        .{ .k = "comment", .f = &p.comment }, .{ .k = "border", .f = &p.border },
        .{ .k = "blue", .f = &p.blue },       .{ .k = "cyan", .f = &p.cyan },
        .{ .k = "green", .f = &p.green },     .{ .k = "magenta", .f = &p.magenta },
        .{ .k = "orange", .f = &p.orange },   .{ .k = "red", .f = &p.red },
        .{ .k = "yellow", .f = &p.yellow },   .{ .k = "teal", .f = &p.teal },
    };
    for (slots) |s| {
        if (jsonStr(obj, s.k)) |hexs| {
            if (hexColor(hexs)) |c| s.f.* = c;
        }
    }
}

/// Merge the server's compiled theme workspace (<data>/themes/themes.json, written by the server after it
/// evaluates every *.lua theme) into the registry, PRESERVING the active theme by id. The cache lists the
/// builtins first, so its entries rebuild the whole set — a user can even re-skin "dark". Never fails: on
/// any missing-file / read / parse error the compiled-in builtins remain untouched, so the desk still
/// themes offline. Call at boot and after a manual refresh.
pub fn loadThemesJson(gpa: std.mem.Allocator, io: std.Io, data_dir: []const u8) void {
    initThemes();
    var prev_buf: [ID_MAX]u8 = undefined;
    const prev_len = reg[cur_theme].id_len;
    @memcpy(prev_buf[0..prev_len], reg[cur_theme].id_buf[0..prev_len]);
    const prev_id = prev_buf[0..prev_len];

    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/themes/themes.json", .{data_dir}) catch return;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 << 10)) catch return;
    defer gpa.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, raw, .{}) catch return;
    defer parsed.deinit();
    const arr = switch (parsed.value) {
        .array => |a| a,
        else => return,
    };
    var n: usize = 0;
    for (arr.items) |item| {
        if (n >= MAX_THEMES) break;
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const id_s = jsonStr(obj, "id") orelse continue;
        var t = ThemeInfo{};
        t.setId(id_s);
        t.setName(jsonStr(obj, "name") orelse id_s);
        t.dark = jsonBool(obj, "dark", true);
        t.mono_ui = jsonBool(obj, "mono_ui", false);
        t.palette = if (t.dark) dark_palette else light_palette;
        switch (obj.get("colors") orelse std.json.Value{ .null = {} }) {
            .object => |co| applyColorsInto(&t.palette, co),
            else => {},
        }
        reg[n] = t;
        n += 1;
    }
    if (n == 0) return; // parsed to nothing usable — keep the builtins
    reg_count = n;
    cur_theme = 0;
    for (reg[0..reg_count], 0..) |*t, i| {
        if (std.mem.eql(u8, t.id(), prev_id)) {
            cur_theme = i;
            break;
        }
    }
    applyIndex(cur_theme);
}

/// Scrollbar opacity, shared by every bar in the desk: at rest a bar is ~95% transparent, a hint at the edge
/// that never fogs the text under it; under the cursor or while dragged it firms up enough to aim at.
pub const SB_IDLE_A: u8 = 13;
pub const SB_HOT_A: u8 = 90;

pub fn withAlpha(c: Color, a: u8) Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
}

/// Linear mix of two colors (k=0 → a, k=1 → b). Buttons derive hover/press shades from it so every
/// accent gets consistent state feedback without per-color variants.
fn blend(a: Color, b: Color, k: f32) Color {
    const ik = 1.0 - k;
    return .{
        .r = @intFromFloat(@as(f32, @floatFromInt(a.r)) * ik + @as(f32, @floatFromInt(b.r)) * k),
        .g = @intFromFloat(@as(f32, @floatFromInt(a.g)) * ik + @as(f32, @floatFromInt(b.g)) * k),
        .b = @intFromFloat(@as(f32, @floatFromInt(a.b)) * ik + @as(f32, @floatFromInt(b.b)) * k),
        .a = 255,
    };
}

fn luma(c: Color) f32 {
    return 0.299 * @as(f32, @floatFromInt(c.r)) + 0.587 * @as(f32, @floatFromInt(c.g)) + 0.114 * @as(f32, @floatFromInt(c.b));
}

/// Is the ACTIVE palette a dark one? Read from the background's luma rather than the theme's own
/// `dark` flag, so a custom palette pushed from the server classifies correctly too. For the rare
/// widget that must pick its own colours (a vendor-branded button) instead of taking a theme var.
pub fn isDarkPalette() bool {
    return luma(bg) < 128;
}

// ---- design tokens: ONE spacing/sizing scale for the whole shell ----
// Tabs draw against these instead of magic paddings, so spacing stays uniform.
pub const PAD: f32 = 16; // outer page padding
pub const PAD_IN: f32 = 12; // padding inside a panel
pub const GAP: f32 = 12; // gap between sibling widgets/cards
pub const BTN_SM: f32 = 24; // inline chip-sized button
pub const BTN_MD: f32 = 34; // standard form button (matches FIELD_H so paired rows align)
pub const BTN_LG: f32 = 40; // page-level call to action
pub const FIELD_H: f32 = 34; // single-line text input height

// ---- mouse cursor feedback: widgets *request* a cursor while hovered; the frame applies ONE winner ----
// Later draws win (overlays are drawn last, so their request naturally overrides covered widgets).
// applyCursor() is called once per frame by main; it only touches the OS cursor on a change.
var cursor_want: rl.MouseCursor = .default;
var cursor_now: rl.MouseCursor = .default;
pub fn wantCursor(c: rl.MouseCursor) void {
    cursor_want = c;
}
pub fn applyCursor() void {
    if (cursor_want != cursor_now) {
        rl.setMouseCursor(cursor_want);
        cursor_now = cursor_want;
    }
    cursor_want = .default;
}

/// raylib's rounded-rect "roundness" is RELATIVE to the rect's short side, so a fixed ratio makes big
/// buttons and small chips disagree. Convert a PIXEL radius to the ratio so every widget shares one
/// corner language.
fn roundnessFor(r: Rect, radius_px: f32) f32 {
    if (activeSquare()) return 0; // Agent Garrett's themes are square-cornered, like its site
    const m = @min(r.width, r.height);
    if (m <= 1) return 0;
    return @min(1.0, (radius_px * 2.0) / m);
}

// ---- text: a RING of scratch buffers + a loaded TTF ----
// A SINGLE static buffer is a trap: Zig evaluates call arguments left to right, so
// `text(z("a"), measure(z("b")), ...)` reads the first buffer AFTER a later z() has overwritten it. A
// ring lets many z() results stay live at once, which nested/argument-order use needs.
const ZBUFS = 24;
var zbufs: [ZBUFS][2048]u8 = undefined;
var zi: usize = 0;
fn nextBuf() *[2048]u8 {
    zi = (zi + 1) % ZBUFS;
    return &zbufs[zi];
}
pub fn z(comptime fmt: []const u8, args: anytype) [:0]const u8 {
    const b = nextBuf();
    return std.fmt.bufPrintZ(b, fmt, args) catch {
        b[0] = 0;
        return b[0..0 :0];
    };
}
pub fn zs(s: []const u8) [:0]const u8 {
    const b = nextBuf();
    const n = foldAscii(b[0 .. b.len - 1], s);
    b[n] = 0;
    return b[0..n :0];
}

/// Copy `src` into `dst`, folding it to renderable single-line ASCII. Two jobs:
///   1) newlines/tabs/other control bytes -> a single space, so a multi-line string never renders as
///      several OVERLAPPING lines (drawTextEx honours '\n'); one-line row labels stay one line.
///   2) common Unicode punctuation the UI/mono fonts don't carry (em/en dashes, smart quotes, bullets,
///      ellipsis, arrows, non-breaking space) -> its ASCII equivalent, so it never renders as tofu '?'.
/// Printable Latin-1 (accents) is kept verbatim — the atlas covers 0xA0..0xFF. Anything else (emoji, CJK,
/// rare symbols) is dropped rather than shown as '?'. Returns bytes written (never exceeds dst.len).
pub fn foldAscii(dst: []u8, src: []const u8) usize {
    var o: usize = 0;
    var i: usize = 0;
    while (i < src.len and o < dst.len) {
        const b = src[i];
        if (b < 0x80) {
            dst[o] = if (b < 0x20 or b == 0x7F) ' ' else b; // controls (incl. \n \r \t) -> space
            o += 1;
            i += 1;
            continue;
        }
        const seq = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1; // invalid lead byte — skip it
            continue;
        };
        if (i + seq > src.len) break;
        const cp = std.unicode.utf8Decode(src[i .. i + seq]) catch {
            i += 1;
            continue;
        };
        const orig = src[i .. i + seq];
        i += seq;
        const rep: []const u8 = switch (cp) {
            0xA0, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => " ",
            0x200B...0x200D, 0xFEFF => "", // zero-width — drop
            0xAD, 0x2010...0x2015, 0x2043, 0x2212 => "-",
            0x2018, 0x2019, 0x201A, 0x201B, 0x2032 => "'",
            0x201C, 0x201D, 0x201E, 0x201F, 0x2033 => "\"",
            0x2023, 0x2027, 0x25AA => "*", // bullets the atlas lacks -> '*'
            0x2026 => "...",
            0x21D0 => "<-", // <= not in the atlas
            0x2713, 0x2714 => "v",
            0x00A1...0x00AC, 0x00AE...0x00FF => orig, // printable Latin-1 — atlas has it, keep verbatim
            // Greek + super/subscript blocks — in the font atlas, so pass through for real math rendering.
            0x0391...0x03C9, 0x2070...0x209C => orig,
            // Math operators/relations, real bullets/circles/arrows, and scattered subscript letters (i j r u v)
            // — all in the atlas (see main.glyph_set), so keep them verbatim instead of dropping/ASCII-folding.
            0x2022, 0x25CB, 0x25CF, 0x25E6, 0x2044, 0x2190...0x2193, 0x21D2, 0x2202, 0x2207, 0x2208, 0x2209, 0x220F, 0x2211, 0x221A, 0x221D, 0x221E, 0x2229, 0x222A, 0x222B, 0x2248, 0x2260, 0x2261, 0x2264, 0x2265, 0x22C5, 0x1D62...0x1D65, 0x2C7C => orig,
            else => "", // emoji / CJK / rare symbol — drop, never tofu
        };
        for (rep) |rb| {
            if (o >= dst.len) break;
            dst[o] = rb;
            o += 1;
        }
    }
    return o;
}

// The loaded fonts (real TTFs, loaded at startup). `ui_font` is proportional (labels, buttons, headers);
// `mono_font` is fixed-width for the log console so its columns line up. `strong_font`/`em_font` are the
// BOLD and ITALIC variants of the UI face for the chat's styled markdown — optional: when a variant is
// missing, strong falls back to a synthetic double-strike and em to the regular face, so the renderer
// never cares. Until set, fall back to raylib's default. Drawing goes through drawTextEx for kerning +
// antialiasing.
var ui_font: ?rl.Font = null;
var mono_font: ?rl.Font = null;
var strong_font: ?rl.Font = null;
var em_font: ?rl.Font = null;
var mark_tex: ?rl.Texture = null;
var mark_tex_attempted: bool = false;

fn scrubTransparentRgb(img: *rl.Image) void {
    if (img.width <= 0 or img.height <= 0) return;
    img.setFormat(.uncompressed_r8g8b8a8);
    const w: usize = @intCast(img.width);
    const h: usize = @intCast(img.height);
    const px_count: usize = w * h;
    const data: [*]u8 = @ptrCast(img.data);
    var i: usize = 0;
    while (i < px_count) : (i += 1) {
        const p = i * 4;
        if (data[p + 3] == 0) {
            data[p + 0] = 0;
            data[p + 1] = 0;
            data[p + 2] = 0;
        }
    }
}

/// Replace the proportional UI font at RUNTIME (dyslexia/weight toggles), unloading the previous atlas
/// so repeated toggles never leak GPU textures. Recomputes the face's optical compensation. Render
/// thread only, like every font/texture call here. Returns the compensation for logging.
pub fn swapFont(f: rl.Font) f32 {
    if (ui_font) |old| rl.unloadFont(old);
    ui_font = f;
    face_comp = computeFaceComp(f);
    return face_comp;
}

pub fn setFont(f: rl.Font) void {
    log.trace("theme.setFont", .{});
    face_comp = computeFaceComp(f);
    ui_font = f;
}
pub fn setMono(f: rl.Font) void {
    log.trace("theme.setMono", .{});
    mono_font = f;
}
/// Install (or clear) the BOLD chat variant, unloading any previous atlas. null = no distinct bold face —
/// strong text falls back to a synthetic double-strike of the regular face.
pub fn swapStrong(f: ?rl.Font) void {
    if (strong_font) |old| rl.unloadFont(old);
    strong_font = f;
}
/// Install (or clear) the ITALIC chat variant. null = italic renders in the regular face (deliberate under
/// the dyslexia face — italics hurt exactly the readers that mode serves).
pub fn swapEm(f: ?rl.Font) void {
    if (em_font) |old| rl.unloadFont(old);
    em_font = f;
}
pub fn deinit() void {
    log.trace("theme.deinit", .{});
    if (mark_tex) |tex| rl.unloadTexture(tex);
    mark_tex = null;
    mark_tex_attempted = false;
}

fn ensureMarkTexture() void {
    if (mark_tex_attempted) return;
    log.trace("theme.ensureMarkTexture loading", .{});
    mark_tex_attempted = true;
    // EMBEDDED FIRST: the mark ships inside the exe (see assets.zig), so a bundle always renders the real
    // brand mark instead of the vector figure. The disk probes below stay as a belt-and-braces fallback.
    if (assets.markImage()) |loaded| {
        var img = loaded;
        defer rl.unloadImage(img);
        if (uploadMark(&img)) return;
    }
    // The desk cwd varies (repo root, zig-out/bin, Explorer double-click), so try the icon relative to each.
    // icon16x16.png is the brand mark used for BOTH the titlebar client icon (drawMark) and the chat veil mark
    // (drawMarkPulse); icon48x48.png is a larger fallback (downscaled) so a partial asset set still renders.
    // These only matter for a source checkout whose assets/ was edited without a rebuild, or if the embedded
    // PNG somehow fails to decode.
    const candidates = [_][:0]const u8{
        "assets/icon16x16.png",
        "desk/assets/icon16x16.png",
        "../assets/icon16x16.png",
        "../desk/assets/icon16x16.png",
        "assets/icon48x48.png",
        "desk/assets/icon48x48.png",
        "../assets/icon48x48.png",
        "../desk/assets/icon48x48.png",
    };
    for (candidates) |path| {
        if (rl.loadImage(path)) |loaded| {
            var img = loaded;
            defer rl.unloadImage(img);
            if (uploadMark(&img)) return;
        } else |_| {}
    }
}

/// Scrub, upload and filter a decoded mark image into `mark_tex`. Shared by the embedded and on-disk paths
/// so both get identical treatment (the mipmap + trilinear pair is what keeps the ~13-18px mark crisp).
fn uploadMark(img: *rl.Image) bool {
    scrubTransparentRgb(img);
    if (rl.loadTextureFromImage(img.*)) |loaded_tex| {
        var tex = loaded_tex;
        rl.genTextureMipmaps(&tex); // the source is high-res; mipmaps keep the ~13-18px mark crisp
        rl.setTextureFilter(tex, .trilinear);
        mark_tex = tex;
        return true;
    } else |_| {}
    return false;
}
fn theFont() rl.Font {
    // A mono_ui theme (e.g. Matrix): the WHOLE shell renders in the mono (code) face — the console font is
    // as much the theme as the palette. This also overrides the dyslexia face while such a theme is active;
    // ordinary themes keep the accessibility font. Falls through if the mono TTF failed to load.
    if (activeMonoUi()) {
        if (mono_font) |m| return m;
    }
    return ui_font orelse (rl.getFontDefault() catch unreachable);
}
fn theMono() rl.Font {
    return mono_font orelse theFont();
}

// ---- text scaling ---------------------------------------------------------------------------------------
// Two multiplicative factors sit between every requested size and the pixels raylib draws:
//   ui_scale  — the USER's text-size setting (Settings → text size; 0.9 … 1.25).
//   face_comp — per-FACE optical-size compensation, computed from the loaded font's own cap height.
//               Faces put wildly different glyph heights in the same em square (OpenDyslexic's 'H' is
//               ~2/3 the height of Calibri's at the same px size — that is why dyslexia mode looked
//               "too small and practically unreadable"). Normalizing every face to a common cap ratio
//               makes a size setting MEAN the same thing regardless of the face in use.
// The combined factor is capped so fixed-height chrome (fields, rows, buttons) can always contain its
// text; reading surfaces that scale their own line heights (the chat) use uiScale() to follow along.

var ui_scale: f32 = 1.0;
var face_comp: f32 = 1.0;
const CAP_TARGET: f32 = 0.64; // Calibri-ish cap-height/em — the app was designed against it
const SCALE_MAX: f32 = 1.65;

pub fn setUiScale(s: f32) void {
    ui_scale = std.math.clamp(s, 0.8, 1.3);
}

/// The combined text factor (user setting × face compensation) — what scaled sizes actually multiply by.
pub fn uiScale() f32 {
    return @min(SCALE_MAX, ui_scale * face_comp);
}

/// Cap-height-based optical compensation for a freshly loaded UI face: measure the 'H' glyph's bitmap
/// height against the load size and scale toward CAP_TARGET. Clamped — a degenerate atlas can't blow the
/// layout up or shrink it away.
fn computeFaceComp(f: rl.Font) f32 {
    if (f.glyphCount <= 0 or f.baseSize <= 0) return 1.0;
    const idx: usize = @intCast(std.math.clamp(rl.getGlyphIndex(f, 'H'), 0, f.glyphCount - 1));
    const h = f.recs[idx].height;
    if (h > 1) {
        const ratio = h / @as(f32, @floatFromInt(f.baseSize));
        return std.math.clamp(CAP_TARGET / ratio, 0.9, 1.45);
    }
    return 1.0;
}

fn scaledUi(size: i32) f32 {
    return @round(@as(f32, @floatFromInt(size)) * uiScale());
}
fn scaledMono(size: i32) f32 {
    return @round(@as(f32, @floatFromInt(size)) * @min(SCALE_MAX, ui_scale)); // user size only — the mono face is unchanged
}

// A real TTF carries its own advances, so extra tracking makes text look spaced-out. Keep it near zero
// for the proportional font (the mono path uses its own fixed 0.5 in textMono).
fn spacingFor(size_px: f32) f32 {
    return @max(0.0, size_px / 64.0);
}

pub fn textH(size: i32) f32 {
    return scaledUi(size);
}
pub fn labelH() f32 {
    return textH(12) + 6;
}
pub fn formRowH() f32 {
    return labelH() + FIELD_H;
}
pub fn rowH() f32 {
    return @max(30, textH(13) + 12);
}

pub fn text(s: [:0]const u8, x: i32, y: i32, size: i32, c: Color) void {
    const px = scaledUi(size);
    rl.drawTextEx(theFont(), s, .{ .x = @floatFromInt(x), .y = @floatFromInt(y) }, px, spacingFor(px), c);
}

pub fn measure(s: [:0]const u8, size: i32) i32 {
    const px = scaledUi(size);
    return @intFromFloat(rl.measureTextEx(theFont(), s, px, spacingFor(px)).x);
}

/// Monospace draw (log console) — fixed advances so aligned columns actually align.
pub fn textMono(s: [:0]const u8, x: i32, y: i32, size: i32, c: Color) void {
    rl.drawTextEx(theMono(), s, .{ .x = @floatFromInt(x), .y = @floatFromInt(y) }, scaledMono(size), 0.5, c);
}
pub fn measureMono(s: [:0]const u8, size: i32) i32 {
    return @intFromFloat(rl.measureTextEx(theMono(), s, scaledMono(size), 0.5).x);
}
/// Fractional mono width — the true sub-pixel advance raylib draws with. Callers that position text by
/// column (x = col * advance) MUST use this, not measureMono: the integer truncation there is <1px per call
/// but accumulates into visible drift when multiplied by a column index over a long line.
pub fn measureMonoF(s: [:0]const u8, size: i32) f32 {
    return rl.measureTextEx(theMono(), s, scaledMono(size), 0.5).x;
}
/// The pixel size mono text of `size` draws at (the user's text-size setting applied) — what a grid of mono
/// rows derives its line height from.
pub fn monoPx(size: i32) f32 {
    return scaledMono(size);
}
/// Monospace clip helper for the console.
pub fn textMonoClip(s: []const u8, x: i32, y: i32, size: i32, c: Color, max_w: i32) void {
    const b = nextBuf();
    var n = foldAscii(b[0 .. b.len - 1], s);
    b[n] = 0;
    while (n > 1 and measureMono(b[0..n :0], size) > max_w) {
        n -= 1;
        b[n] = 0;
    }
    textMono(b[0..n :0], x, y, size, c);
}

// ---- styled text (the chat's markdown renderer): one draw/measure pair that picks the face per style ----

pub const FontKind = enum { ui, strong, em, mono };

fn fontForKind(k: FontKind) rl.Font {
    // mono_ui theme: every chat span (body, bold, italic, code) uses the console face; strong falls back
    // to the double-strike path in textStyled since the mono face has no distinct bold variant.
    if (activeMonoUi()) return theMono();
    return switch (k) {
        .ui => theFont(),
        .strong => strong_font orelse theFont(),
        .em => em_font orelse theFont(),
        .mono => theMono(),
    };
}

/// Whether the loaded strong face actually DIFFERS from the base face. When the accessibility weight
/// setting already made the whole UI bold, "bold" spans double-strike on top so emphasis stays visible.
var strong_distinct = false;
pub fn setStrongDistinct(v: bool) void {
    strong_distinct = v;
}

/// Draw `s` in the face for `kind` at a float position (the span renderer accumulates sub-pixel x).
/// strong without a distinct bold face degrades to a half-pixel double-strike — visible weight on any font.
pub fn textStyled(s: [:0]const u8, x: f32, y: f32, size: i32, c: Color, kind: FontKind) void {
    if (kind == .mono) {
        rl.drawTextEx(theMono(), s, .{ .x = x, .y = y }, scaledMono(size), 0.5, c);
        return;
    }
    const px = scaledUi(size);
    const f = fontForKind(kind);
    rl.drawTextEx(f, s, .{ .x = x, .y = y }, px, spacingFor(px), c);
    if (kind == .strong and (!strong_distinct or activeMonoUi())) {
        rl.drawTextEx(f, s, .{ .x = x + 0.6, .y = y }, px, spacingFor(px), c);
    }
}

pub fn measureStyled(s: [:0]const u8, size: i32, kind: FontKind) i32 {
    return @intFromFloat(measureStyledF(s, size, kind));
}

pub fn measureStyledF(s: [:0]const u8, size: i32, kind: FontKind) f32 {
    if (kind == .mono) return measureMonoF(s, size);
    const px = scaledUi(size);
    return rl.measureTextEx(fontForKind(kind), s, px, spacingFor(px)).x;
}

/// Left-aligned label, clipped to max_w px with an ellipsis, for rows that must not overflow.
pub fn textClip(s: []const u8, x: i32, y: i32, size: i32, c: Color, max_w: i32) void {
    const b = nextBuf();
    var n = foldAscii(b[0 .. b.len - 1], s);
    b[n] = 0;
    while (n > 1 and measure(b[0..n :0], size) > max_w) {
        n -= 1;
        b[n] = 0;
        if (n > 2) {
            b[n - 1] = '.';
            b[n - 2] = '.';
        }
    }
    text(b[0..n :0], x, y, size, c);
}

pub fn panel(r: Rect, fill: Color) void {
    rl.drawRectangleRounded(r, roundnessFor(r, 7), 8, fill);
}

pub fn panelBordered(r: Rect, fill: Color, line: Color) void {
    const rn = roundnessFor(r, 7);
    rl.drawRectangleRounded(r, rn, 8, fill);
    const edge = Rect{ .x = r.x + 1, .y = r.y + 1, .width = @max(0, r.width - 2), .height = @max(0, r.height - 2) };
    rl.drawRectangleRoundedLinesEx(edge, roundnessFor(edge, 6), 8, 1.0, line);
}

pub fn fillRect(x: i32, y: i32, w: i32, h: i32, c: Color) void {
    rl.drawRectangle(x, y, w, h, c);
}

/// A faint square lattice inside `r` — the reading-surface grid the web client and the docs sites draw
/// on the same kind of panel, so a chat looks like a chat everywhere. Two loops of 1px rects, no texture
/// and no per-frame allocation; `cell` is the pitch in unscaled pixels.
///
/// The lines are INSET from the panel edge: `panel`/`panelBordered` round their corners at radius 7, and a
/// full-bleed grid would paint a few stray pixels outside the curve. The inset costs one grid line at most
/// and keeps the corner clean.
pub fn grid(r: Rect, cell: f32, c: Color) void {
    if (cell < 4 or r.width < cell or r.height < cell) return;
    const inset: f32 = 3;
    const x0 = r.x + inset;
    const y0 = r.y + inset;
    const w = r.width - inset * 2;
    const h = r.height - inset * 2;
    if (w <= 0 or h <= 0) return;

    var x = x0 + cell;
    while (x < x0 + w) : (x += cell) {
        rl.drawRectangle(@intFromFloat(x), @intFromFloat(y0), 1, @intFromFloat(h), c);
    }
    var y = y0 + cell;
    while (y < y0 + h) : (y += cell) {
        rl.drawRectangle(@intFromFloat(x0), @intFromFloat(y), @intFromFloat(w), 1, c);
    }
}

pub fn hline(x: i32, y: i32, w: i32, c: Color) void {
    rl.drawRectangle(x, y, w, 1, c);
}

pub fn statusDot(x: i32, y: i32, c: Color) void {
    rl.drawCircle(x, y, 4.0, c);
}

const mouse = struct {
    fn pos() Vec2 {
        return rl.getMousePosition();
    }
    fn over(r: Rect) bool {
        if (interaction_clip) |clip| {
            if (!rl.checkCollisionPointRec(rl.getMousePosition(), clip)) return false;
        }
        return rl.checkCollisionPointRec(rl.getMousePosition(), r);
    }
    fn clicked(r: Rect) bool {
        return over(r) and rl.isMouseButtonPressed(.left);
    }
};

var interaction_clip: ?Rect = null;

/// Keep scrolled form controls from receiving clicks behind sticky navigation.
pub fn setInteractionClip(clip: ?Rect) void {
    interaction_clip = clip;
}

pub fn hovering(r: Rect) bool {
    return mouse.over(r);
}

// When an overlay (an open dropdown list) is drawn on top of a form, clicks meant for the overlay would
// otherwise ALSO fire the widgets underneath (which were hit-tested earlier in the frame). While this is set,
// button()/checkbox() ignore clicks — the caller sets it true before drawing the covered widgets and false
// again before drawing the overlay itself, so only the overlay consumes the click.
var clicks_blocked: bool = false;
pub fn setBlockClicks(v: bool) void {
    clicks_blocked = v;
}

// ---- buttons: ONE widget, three visual weights ----
// solid = the page's primary action (filled accent, auto-contrast label)
// tonal = everything else (soft accent wash, accent label) — the default `button`
// ghost = quiet inline affordances (invisible until hovered)
// All three: height-scaled label size, pixel-radius corners, press feedback (darker fill + 1px label
// nudge), and a pointing-hand cursor while hot.
pub const BtnStyle = enum { solid, tonal, ghost };

/// Label size that fits the button's height with sane breathing room.
pub fn btnFont(h: f32) i32 {
    if (h >= 38) return 15;
    if (h >= 30) return 14;
    if (h >= 24) return 13;
    if (h >= 20) return 12;
    return 11;
}

/// The width this label WANTS at height `h` — measure + symmetric padding. Call sites size buttons with
/// this instead of hardcoding widths, so a label can never overflow its own button.
pub fn btnW(label: [:0]const u8, h: f32) f32 {
    const hpad = @max(12.0, @min(20.0, h * 0.55));
    return @as(f32, @floatFromInt(measure(label, btnFont(h)))) + hpad * 2;
}

// ---- keyboard navigation (accessibility) -----------------------------------------------------------------
// Immediate-mode focus: every interactive control REGISTERS itself as it draws, and registration order IS
// the tab order (draw order runs top-to-bottom, left-to-right — the logical order the guidelines ask for).
// Tab/Shift+Tab move a HIGH-CONTRAST double focus ring (never color-only: it is a shape); Enter or Space
// activates the ringed control; a mouse click or Escape drops keyboard mode. When the focus moves, the
// focused control's label is queued for the narrator — Tab around, HEAR where you are, Enter to act.
// This is the screen-reader interaction pattern rebuilt for a GPU immediate-mode UI in ~90 lines.

var kb_count: usize = 0; // controls registered this frame
var kb_prev_count: usize = 0; // last frame's total (Tab wraps against this)
var kb_focus: i32 = -1; // focused registration index; -1 = keyboard nav inactive
var kb_activate: bool = false; // Enter/Space fired this frame → the focused control returns "clicked"
var kb_announce: [160]u8 = undefined; // focused label, queued for the narrator
var kb_announce_len: usize = 0;
var kb_announced: i32 = -2; // last index announced (speak once per focus move, not per frame)

/// Once per frame, BEFORE any control draws. `advance`/`back` = Tab / Shift+Tab, `activate` = Enter/Space
/// (the caller gates these on "no text field focused" so typing is never hijacked).
pub fn kbFrame(advance: bool, back: bool, activate: bool) void {
    kb_prev_count = kb_count;
    kb_count = 0;
    kb_activate = false;
    if (kb_prev_count == 0) {
        kb_focus = -1;
        return;
    }
    if (advance or back) {
        if (kb_focus < 0) {
            kb_focus = if (back) @intCast(kb_prev_count - 1) else 0;
        } else {
            kb_focus += if (back) -1 else 1;
            if (kb_focus < 0) kb_focus = @intCast(kb_prev_count - 1);
            if (kb_focus >= @as(i32, @intCast(kb_prev_count))) kb_focus = 0;
        }
    }
    if (kb_focus >= @as(i32, @intCast(kb_prev_count))) kb_focus = -1; // the view shrank under the ring
    kb_activate = activate and kb_focus >= 0;
}

/// Drop keyboard-nav mode (mouse click / Escape / tab switch).
pub fn kbCancel() void {
    kb_focus = -1;
    kb_announced = -2;
}

/// Consume the pending focus announcement (main forwards it to the narrator queue).
pub fn kbTakeAnnouncement(out: []u8) usize {
    if (kb_announce_len == 0) return 0;
    const n = @min(kb_announce_len, out.len);
    @memcpy(out[0..n], kb_announce[0..n]);
    kb_announce_len = 0;
    return n;
}

/// Register one interactive control; returns true when THIS control is keyboard-activated this frame.
/// Draws the focus ring + queues the spoken label when the ring sits here.
fn kbRegister(r: Rect, label: []const u8, kind: []const u8) bool {
    if (interaction_clip) |clip| {
        if (r.y < clip.y or r.y + r.height > clip.y + clip.height) return false;
    }
    const idx: i32 = @intCast(kb_count);
    kb_count += 1;
    if (idx != kb_focus) return false;
    // double ring: accent inner + fg outer — visible on any backdrop in any scheme
    rl.drawRectangleLinesEx(.{ .x = r.x - 3, .y = r.y - 3, .width = r.width + 6, .height = r.height + 6 }, 2, blue);
    rl.drawRectangleLinesEx(.{ .x = r.x - 5, .y = r.y - 5, .width = r.width + 10, .height = r.height + 10 }, 1, fg);
    if (kb_announced != kb_focus) {
        kb_announced = kb_focus;
        var w: usize = 0;
        for (label) |c| {
            if (w >= kb_announce.len - 12) break;
            kb_announce[w] = c;
            w += 1;
        }
        const sep = ". ";
        @memcpy(kb_announce[w .. w + sep.len], sep);
        w += sep.len;
        for (kind) |c| {
            if (w >= kb_announce.len) break;
            kb_announce[w] = c;
            w += 1;
        }
        kb_announce_len = w;
    }
    return kb_activate;
}

pub fn buttonEx(r: Rect, label: [:0]const u8, accent: Color, enabled: bool, style: BtnStyle) bool {
    const hot = enabled and mouse.over(r);
    const down = hot and rl.isMouseButtonDown(.left) and !clicks_blocked;
    const rad = @min(8.0, r.height * 0.32);
    const rn = roundnessFor(r, rad);
    var label_c = fg;
    if (!enabled) {
        if (style != .ghost) rl.drawRectangleRounded(r, rn, 8, withAlpha(bg_hl, 140));
        label_c = comment;
    } else switch (style) {
        .solid => {
            const fill = if (down) blend(accent, bg_dark, 0.25) else if (hot) blend(accent, fg, 0.12) else accent;
            rl.drawRectangleRounded(r, rn, 8, fill);
            // auto-contrast: dark-scheme accents are light pastels (dark label), light-scheme accents are
            // saturated darks (light label) — luma picks per accent, not per scheme.
            label_c = if (luma(accent) >= 150) Color{ .r = 0x14, .g = 0x16, .b = 0x20, .a = 255 } else Color{ .r = 0xfa, .g = 0xfb, .b = 0xff, .a = 255 };
        },
        .tonal => {
            const a: u8 = if (down) 92 else if (hot) 64 else 36;
            rl.drawRectangleRounded(r, rn, 8, withAlpha(accent, a));
            label_c = if (hot) blend(accent, fg, 0.30) else accent;
        },
        .ghost => {
            if (down) {
                rl.drawRectangleRounded(r, rn, 8, bg_sel);
            } else if (hot) {
                rl.drawRectangleRounded(r, rn, 8, bg_hl);
            }
            label_c = if (hot) blend(accent, fg, 0.25) else fg_dim;
        },
    }
    if (hot and !clicks_blocked) wantCursor(.pointing_hand);
    const fs = btnFont(r.height);
    const tw = measure(label, fs);
    const nudge: f32 = if (down) 1 else 0;
    text(label, @intFromFloat(r.x + (r.width - @as(f32, @floatFromInt(tw))) / 2), @intFromFloat(r.y + (r.height - textH(fs)) / 2 + nudge), fs, label_c);
    const kb = kbRegister(r, label, "button") and enabled;
    return kb or (hot and rl.isMouseButtonPressed(.left) and !clicks_blocked);
}

pub fn button(r: Rect, label: [:0]const u8, accent: Color, enabled: bool) bool {
    return buttonEx(r, label, accent, enabled, .tonal);
}

pub fn buttonSolid(r: Rect, label: [:0]const u8, accent: Color, enabled: bool) bool {
    return buttonEx(r, label, accent, enabled, .solid);
}

pub fn buttonGhost(r: Rect, label: [:0]const u8, accent: Color, enabled: bool) bool {
    return buttonEx(r, label, accent, enabled, .ghost);
}

pub const CaretDir = enum { left, right, up, down };

/// A smooth caret (the arrow on chevrons, dropdowns and expanders), centred on (cx, cy), `size` px tall for a
/// left/right caret (wide for up/down). The window has no MSAA, so a bare drawLineEx stair-steps at these
/// sizes; this draws a faint wide pass under the stroke to soften its edges and rounds the ends and the tip.
pub fn caret(cx: f32, cy: f32, dir: CaretDir, size: f32, color: Color) void {
    const h = size / 2; // half the long side
    const d = size / 4; // half the depth
    const pts: [3]rl.Vector2 = switch (dir) {
        .right => .{ .{ .x = cx - d, .y = cy - h }, .{ .x = cx + d, .y = cy }, .{ .x = cx - d, .y = cy + h } },
        .left => .{ .{ .x = cx + d, .y = cy - h }, .{ .x = cx - d, .y = cy }, .{ .x = cx + d, .y = cy + h } },
        .down => .{ .{ .x = cx - h, .y = cy - d }, .{ .x = cx, .y = cy + d }, .{ .x = cx + h, .y = cy - d } },
        .up => .{ .{ .x = cx - h, .y = cy + d }, .{ .x = cx, .y = cy - d }, .{ .x = cx + h, .y = cy + d } },
    };
    const w: f32 = 1.6;
    const soft = withAlpha(color, @intFromFloat(@as(f32, @floatFromInt(color.a)) * 0.3));
    rl.drawLineEx(pts[0], pts[1], w + 1.4, soft);
    rl.drawLineEx(pts[1], pts[2], w + 1.4, soft);
    rl.drawLineEx(pts[0], pts[1], w, color);
    rl.drawLineEx(pts[1], pts[2], w, color);
    for (pts) |p| rl.drawCircleV(p, w / 2, color);
}

pub fn chevron(r: Rect, points_right: bool, label: []const u8) bool {
    const hot = mouse.over(r) and !clicks_blocked;
    if (hot) wantCursor(.pointing_hand);
    caret(r.x + r.width / 2, r.y + r.height / 2, if (points_right) .right else .left, 10, if (hot) blue else fg_dim);
    const activated = kbRegister(r, label, "button");
    return !clicks_blocked and (activated or (hot and rl.isMouseButtonPressed(.left)));
}

/// The width a tab label wants (tabs render at 13px).
pub fn chatStarter(r: Rect, label: [:0]const u8, description: []const u8) bool {
    const hot = mouse.over(r);
    const pressed = hot and rl.isMouseButtonDown(.left) and !clicks_blocked;
    const fill = if (pressed) blend(bg, blue, 0.14) else if (hot) blend(bg, blue, 0.07) else bg;
    panelBordered(r, fill, if (hot) blue else blend(border, fg_dim, 0.24));
    const text_x: i32 = @intFromFloat(r.x + 12);
    const text_w: i32 = @intFromFloat(@max(1, r.width - 34));
    const label_y = r.y + (r.height - textH(14) - textH(12) - 3) / 2;
    textClip(label, text_x, @intFromFloat(label_y), 14, fg, text_w);
    textClip(description, text_x, @intFromFloat(label_y + textH(14) + 3), 12, fg_dim, text_w);
    caret(r.x + r.width - 13, r.y + r.height / 2, .right, 9, blue);
    if (hot and !clicks_blocked) wantCursor(.pointing_hand);
    return kbRegister(r, label, "button") or (hot and rl.isMouseButtonPressed(.left) and !clicks_blocked);
}

pub fn tabW(label: [:0]const u8) f32 {
    return @as(f32, @floatFromInt(measure(label, 13))) + 26;
}

/// Make a row of tabs fit `avail`: `widths` are the tabs' natural widths, `gap` the space between two. When the row
/// is too wide every tab gives up the same share of its width (never below TAB_MIN_W), so the row ends inside its
/// pane; a row that already fits is left as it is. `tab` cuts a label that no longer fits its tab.
pub const TAB_MIN_W: f32 = 28;
pub fn fitTabs(widths: []f32, gap: f32, avail: f32) void {
    if (widths.len == 0) return;
    var sum: f32 = 0;
    for (widths) |w| sum += w;
    const room = avail - gap * @as(f32, @floatFromInt(widths.len - 1));
    if (sum <= room or sum <= 0) return;
    const k = @max(room, 0) / sum;
    for (widths) |*w| w.* = @max(TAB_MIN_W, @floor(w.* * k));
}

test "a tab row that is too wide for its pane shrinks to fit; one that fits is left alone" {
    var fits = [_]f32{ 90, 70, 80 };
    fitTabs(&fits, 6, 300);
    try std.testing.expectEqualSlices(f32, &.{ 90, 70, 80 }, &fits);

    var wide = [_]f32{ 100, 80, 90 }; // 270 + 12 of gaps in a 200 pane
    fitTabs(&wide, 6, 200);
    try std.testing.expect(wide[0] + wide[1] + wide[2] + 12 <= 200);
    try std.testing.expect(wide[0] > wide[2] and wide[2] > wide[1]); // each keeps its share
    try std.testing.expect(wide[1] >= TAB_MIN_W);

    var tiny = [_]f32{ 100, 80, 90 };
    fitTabs(&tiny, 6, 20); // no pane is this narrow; a tab still keeps a width that can be clicked
    for (tiny) |w| try std.testing.expectEqual(TAB_MIN_W, w);
}

/// A tab in a tab strip: active = a soft accent pill (works on ANY backdrop, unlike a bg-fill pill which
/// vanishes on same-color panels); hover = a quiet highlight. Minimal: no underline.
pub fn tab(r: Rect, label: [:0]const u8, active: bool) bool {
    const hot = mouse.over(r);
    const rn = roundnessFor(r, @min(8.0, r.height * 0.32));
    if (active) {
        rl.drawRectangleRounded(r, rn, 8, withAlpha(blue, 36));
    } else if (hot) {
        rl.drawRectangleRounded(r, rn, 8, withAlpha(bg_hl, 200));
    }
    const c = if (active) fg else if (hot) fg_dim else comment;
    const tw = measure(label, 13);
    // a label wider than its tab (a row made to fit a narrow pane, fitTabs) is cut inside it, never drawn past it
    if (@as(f32, @floatFromInt(tw)) > r.width - 8)
        textClip(label, @intFromFloat(r.x + 4), @intFromFloat(r.y + (r.height - textH(13)) / 2), 13, c, @intFromFloat(@max(r.width - 8, 1)))
    else
        text(label, @intFromFloat(r.x + (r.width - @as(f32, @floatFromInt(tw))) / 2), @intFromFloat(r.y + (r.height - textH(13)) / 2), 13, c);
    if (hot and !active and !clicks_blocked) wantCursor(.pointing_hand);
    const kb = kbRegister(r, label, "tab");
    return kb or (hot and rl.isMouseButtonPressed(.left) and !clicks_blocked);
}

/// A titlebar glyph button (minimize / close). `danger` tints the hover red. Returns true on click.
pub fn winButton(r: Rect, glyph: [:0]const u8, danger: bool) bool {
    const hot = mouse.over(r);
    if (hot) rl.drawRectangleRec(r, if (danger) withAlpha(red, 200) else withAlpha(bg_hl, 220));
    const c = if (hot) (if (danger) bg_dark else fg) else fg_dim;
    const tw = measure(glyph, 15);
    text(glyph, @intFromFloat(r.x + (r.width - @as(f32, @floatFromInt(tw))) / 2), @intFromFloat(r.y + (r.height - textH(15)) / 2), 15, c);
    if (hot) wantCursor(.pointing_hand);
    return hot and rl.isMouseButtonPressed(.left);
}

/// The nl-veil mark: use assets/icon48x48.png when available; fall back to the procedural bust if loading fails.
/// cx,cy is the center; `s` the half-size.
pub fn drawMark(cx: f32, cy: f32, s: f32, tile: bool) void {
    if (tile) rl.drawRectangleRounded(.{ .x = cx - s, .y = cy - s, .width = s * 2, .height = s * 2 }, 0.32, 8, bg_hl);

    ensureMarkTexture();
    if (mark_tex) |tex| {
        const src = Rect{ .x = 0, .y = 0, .width = @floatFromInt(tex.width), .height = @floatFromInt(tex.height) };
        const dst = Rect{ .x = cx - s, .y = cy - s, .width = s * 2, .height = s * 2 };
        rl.drawTexturePro(tex, src, dst, .{ .x = 0, .y = 0 }, 0, markTint());
        return;
    }

    const fig = magenta;
    // shoulders / cloak: a broad rounded mound, clearly wider than the head (the "person" read)
    rl.drawRectangleRounded(.{ .x = cx - s * 0.92, .y = cy + s * 0.06, .width = s * 1.84, .height = s * 0.98 }, 0.75, 10, fig);
    // head
    rl.drawCircle(@intFromFloat(cx), @intFromFloat(cy - s * 0.44), s * 0.38, fig);
}

/// The brand mark, ALIVE — the chat's thinking indicator. Breathes (scale), bobs, and glows by `energy`
/// (0 = calm idle breath … 1 = tokens landing right now); `phase` is the caller's clock in seconds.
/// Same two rendering paths as drawMark — the real app-icon texture when it loaded, the vector figure
/// otherwise — so the indicator IS the brand, not a lookalike.
pub fn drawMarkPulse(cx: f32, cy: f32, s: f32, phase: f32, energy: f32) void {
    const e = std.math.clamp(energy, 0.0, 1.0);
    const speed = 2.0 + 4.0 * e; // calm ~2rad/s breath → quick flutter while streaming
    const wob = @sin(phase * speed);
    const scale = 1.0 + (0.04 + 0.08 * e) * wob;
    const bob = (0.4 + 0.9 * e) * @sin(phase * speed * 0.5);
    const ss = s * scale;
    const cyb = cy + bob;
    // soft halo behind the mark — translucent, so a little bleed past the label row reads as glow,
    // never as a shape colliding with the text (the old silhouette's failure)
    const aura_a: u8 = @intFromFloat(14.0 + (22.0 + 42.0 * e) * (0.5 + 0.5 * wob));
    rl.drawCircle(@intFromFloat(cx), @intFromFloat(cyb), ss * 1.4, withAlpha(magenta, aura_a));
    ensureMarkTexture();
    if (mark_tex) |tex| {
        const src = Rect{ .x = 0, .y = 0, .width = @floatFromInt(tex.width), .height = @floatFromInt(tex.height) };
        const dst = Rect{ .x = cx - ss, .y = cyb - ss, .width = ss * 2, .height = ss * 2 };
        rl.drawTexturePro(tex, src, dst, .{ .x = 0, .y = 0 }, 0, markTint());
        return;
    }
    const fig = magenta;
    rl.drawRectangleRounded(.{ .x = cx - ss * 0.92, .y = cyb + ss * 0.06, .width = ss * 1.84, .height = ss * 0.98 }, 0.75, 10, fig);
    rl.drawCircle(@intFromFloat(cx), @intFromFloat(cyb - ss * 0.44), ss * 0.38, fig);
}

/// Click-to-cycle selector (immediate-mode, no popup z-order): shows the current value; left-click →
/// next, right-click → previous. Returns the delta (-1/0/+1) for the caller to apply. Good for small
/// option sets (provider, style, minutes, mode) without a floating list.
pub fn cycle(r: Rect, label: [:0]const u8, value: [:0]const u8, focused: bool) i32 {
    panelBordered(r, bg, if (focused) blue else border);
    text(label, @intFromFloat(r.x + 12), @intFromFloat(r.y + 7), 11, comment);
    textClip(value, @intFromFloat(r.x + 12), @intFromFloat(r.y + 22), 14, fg, @intFromFloat(r.width - 48));
    // chevrons
    const hot = mouse.over(r);
    caret(r.x + r.width - 31, r.y + r.height / 2, .left, 9, if (hot) blue else comment);
    caret(r.x + r.width - 14, r.y + r.height / 2, .right, 9, if (hot) blue else comment);
    if (!hot) return 0;
    wantCursor(.pointing_hand);
    if (rl.isMouseButtonPressed(.left)) return 1;
    if (rl.isMouseButtonPressed(.right)) return -1;
    return 0;
}

/// A labeled checkbox toggle. Returns true on click (caller flips the bool).
pub fn checkbox(r: Rect, label: [:0]const u8, on: bool) bool {
    const hot = mouse.over(r) and !clicks_blocked;
    const box = Rect{ .x = r.x + 1, .y = r.y + (r.height - 18) / 2, .width = 18, .height = 18 };
    const rn = roundnessFor(box, 5);
    rl.drawRectangleRounded(box, rn, 8, if (on) withAlpha(green, 60) else if (hot) bg_hl else bg);
    rl.drawRectangleRoundedLinesEx(box, rn, 8, 1.0, if (on) green else if (hot) fg_dim else border);
    if (on) {
        const mark = z("x", .{});
        text(mark, @intFromFloat(box.x + (box.width - @as(f32, @floatFromInt(measure(mark, 12)))) / 2), @intFromFloat(box.y + (box.height - textH(12)) / 2), 12, green);
    }
    textClip(label, @intFromFloat(r.x + 28), @intFromFloat(r.y + (r.height - textH(13)) / 2), 13, if (on) fg else if (hot) fg else fg_dim, @intFromFloat(@max(1, r.width - 32)));
    if (hot) wantCursor(.pointing_hand);
    const kb = kbRegister(r, if (label.len > 0) label else @as([]const u8, if (on) "checked" else "unchecked"), "checkbox");
    return kb or (hot and rl.isMouseButtonPressed(.left));
}

/// A checkbox that may be switched OFF as a control: `enabled` false draws it dimmed, takes no click, and asks for
/// `tip_text` as the frame's tooltip (why, and how to turn it on) while the mouse rests on it. Returns true on a
/// click only while enabled.
pub fn checkboxEx(r: Rect, label: [:0]const u8, on: bool, enabled: bool, tip_text: []const u8) bool {
    if (enabled) return checkbox(r, label, on);
    const box = Rect{ .x = r.x + 1, .y = r.y + (r.height - 18) / 2, .width = 18, .height = 18 };
    const rn = roundnessFor(box, 5);
    rl.drawRectangleRounded(box, rn, 8, withAlpha(bg_hl, 120));
    rl.drawRectangleRoundedLinesEx(box, rn, 8, 1.0, withAlpha(border, 160));
    textClip(label, @intFromFloat(r.x + 28), @intFromFloat(r.y + (r.height - textH(13)) / 2), 13, withAlpha(fg_dim, 150), @intFromFloat(@max(1, r.width - 32)));
    if (mouse.over(r) and !clicks_blocked) tip(r, tip_text);
    return false;
}

// ---- tooltips: a widget REQUESTS one while hovered; the frame draws ONE, last, on top of everything ----
// Same discipline as the cursor: the last request of the frame wins, and main flushes it after every pane
// (flushTip), so a tooltip never ends up under the widgets drawn after the one that asked for it.
var tip_text_buf: [400]u8 = undefined;
var tip_len: usize = 0;
var tip_anchor: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

/// Ask for a tooltip under `anchor` this frame.
pub fn tip(anchor: Rect, s: []const u8) void {
    const n = @min(s.len, tip_text_buf.len);
    @memcpy(tip_text_buf[0..n], s[0..n]);
    tip_len = n;
    tip_anchor = anchor;
}

/// Draw the pending tooltip, if any, and clear it. Called once per frame by main, after everything else.
pub fn flushTip() void {
    defer tip_len = 0;
    if (tip_len == 0) return;
    const size: i32 = 12;
    const pad: f32 = 8;
    const max_w: f32 = 380;
    const s = tip_text_buf[0..tip_len];
    // word-wrap into lines that fit max_w
    var lines: [12][]const u8 = undefined;
    var n_lines: usize = 0;
    var widest: f32 = 0;
    var start: usize = 0;
    while (start < s.len and n_lines < lines.len) {
        var end = start;
        var last_space: ?usize = null;
        while (end < s.len) : (end += 1) {
            if (s[end] == ' ') last_space = end;
            const w: f32 = @floatFromInt(measure(zs(s[start .. end + 1]), size));
            if (w > max_w) break;
        }
        var cut = end;
        if (end < s.len) {
            if (last_space) |sp| {
                if (sp > start) cut = sp;
            }
        }
        if (cut == start) cut = @min(start + 1, s.len);
        lines[n_lines] = s[start..cut];
        widest = @max(widest, @as(f32, @floatFromInt(measure(zs(s[start..cut]), size))));
        n_lines += 1;
        start = cut;
        while (start < s.len and s[start] == ' ') start += 1;
    }
    if (n_lines == 0) return;
    const line_h: f32 = 16;
    const w = widest + pad * 2;
    const h = line_h * @as(f32, @floatFromInt(n_lines)) + pad * 2 - 2;
    const sw: f32 = @floatFromInt(rl.getScreenWidth());
    const sh: f32 = @floatFromInt(rl.getScreenHeight());
    var x = tip_anchor.x;
    var y = tip_anchor.y + tip_anchor.height + 6;
    if (x + w > sw - 8) x = @max(8, sw - 8 - w);
    if (y + h > sh - 8) y = @max(8, tip_anchor.y - h - 6);
    const box = Rect{ .x = x, .y = y, .width = w, .height = h };
    panelBordered(box, bg_hl, border);
    for (lines[0..n_lines], 0..) |ln, i| {
        text(zs(ln), @intFromFloat(x + pad), @intFromFloat(y + pad - 1 + line_h * @as(f32, @floatFromInt(i))), size, fg);
    }
}

/// A small +/- stepper for an integer in [lo,hi]. Returns the new value.
pub fn stepper(r: Rect, label: [:0]const u8, v: i32, lo: i32, hi: i32) i32 {
    panelBordered(r, bg, border);
    text(label, @intFromFloat(r.x + 12), @intFromFloat(r.y + 7), 11, comment);
    text(z("{d}", .{v}), @intFromFloat(r.x + 12), @intFromFloat(r.y + 22), 15, fg);
    const bh = @min(r.height - 12, 28.0);
    const by = r.y + (r.height - bh) / 2;
    const minus = Rect{ .x = r.x + r.width - 64, .y = by, .width = 28, .height = bh };
    const plus = Rect{ .x = r.x + r.width - 32, .y = by, .width = 28, .height = bh };
    var nv = v;
    if (button(minus, z("-", .{}), blue, v > lo)) nv = @max(lo, v - 1);
    if (button(plus, z("+", .{}), blue, v < hi)) nv = @min(hi, v + 1);
    return nv;
}

test "foldAscii collapses newlines and transliterates Unicode punctuation (fixes overlap + '?' tofu)" {
    var buf: [256]u8 = undefined;
    // newlines/tabs -> spaces so a multi-line goal never draws as overlapping lines
    {
        const n = foldAscii(&buf, "line one\nline two\tend");
        try std.testing.expectEqualStrings("line one line two end", buf[0..n]);
    }
    // em/en dash + smart quotes + nbsp + ellipsis -> ASCII (no '?'); the bullet is in the font atlas
    // (see main.glyph_set), so it passes through verbatim instead of folding to '*'
    {
        const n = foldAscii(&buf, "Clean\u{2011}Code \u{201c}Tips\u{201d}\u{a0}here\u{2014}now\u{2022}\u{2026}");
        try std.testing.expectEqualStrings("Clean-Code \"Tips\" here-now\u{2022}...", buf[0..n]);
    }
    // printable Latin-1 (accents) survive; emoji/other are dropped, never tofu
    {
        const n = foldAscii(&buf, "caf\u{e9} \u{1f600}ok");
        try std.testing.expectEqualStrings("caf\u{e9} ok", buf[0..n]);
    }
}
