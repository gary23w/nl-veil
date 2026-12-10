//! LOOP MODE — one prompt, sent again and again into the SAME conversation, on a pace that follows what it finds.
//!
//! Goal mode (goal.zig) loops INSIDE one turn toward a finish line. A scheduled task (sched.zig) fires a NEW
//! conversation per run. Loop mode is the third shape: a watch. `/loop 5m check the deploy` keeps asking the same
//! question of the same conversation, so every tick reads what the earlier ticks already found.
//!
//!   _loops/{conv}.json   one per looping conversation, under {data}/u{uid}/ - the scheduler thread scans this
//!                        directory, so a loop survives a server restart and costs nothing while it waits
//!   /loop ...            the command, parsed at the head of every chat turn:
//!                        `/loop [5m | every 5m] <prompt> [--until <condition>] [--max N] [--for 2h]`,
//!                        `/loop` (status), `/loop stop`, `/loop resume`, `/loop now`, `/loop every 10m`,
//!                        `/loop every auto`
//!
//! One tick is fire -> answer -> fold. FIRE posts the prompt with an engine-authored LOOP CONTEXT (tick number,
//! what the previous tick found, the stop condition). The ANSWER ends with one line the model writes:
//! `LOOP: CHANGED | QUIET | DONE - <what it found> | next: <N>m`. FOLD reads that line from the transcript and
//! decides what happens next: DONE ends the loop, QUIET and CHANGED feed the pace (nextDelay), a tick that
//! produced no answer counts as a failure and three in a row pause the loop. A loop also ends on its run cap
//! (`--max`) and on its lifetime (`--for`, seven days unless said otherwise). Ticks never overlap: the next one
//! is not due until the last one was folded, and a conversation with a live turn is left alone.
//!
//! Everything here is pure or plain file I/O; the scheduler thread (sched.zig) decides when, and the engine runs
//! the turn.

const std = @import("std");

/// The shortest wait between two ticks. An interval below it rounds up.
pub const MIN_S: i64 = 60;
/// The longest wait a loop's pace may reach.
pub const MAX_S: i64 = 6 * 3600;
/// Where a self-paced loop (no interval given) starts.
pub const SELF_PACED_S: i64 = 300;
/// How long a loop lives unless `--for` says otherwise.
pub const LIFE_S: i64 = 7 * 86400;
/// The longest `--for`.
pub const LIFE_MAX_S: i64 = 90 * 86400;
/// Ticks in a row with no answer that pause a loop.
pub const FAILS_MAX: u32 = 3;

pub const Status = enum { active, done, stopped, budget, expired, failed };
/// Why an auto-loop handed off to a resume tick.
pub const Why = enum { wait, budget };

/// How a resume tick's message begins. The engine reads it as a continuation (continuationShaped) and never as a
/// message the user typed, so it does not cancel the resume that sent it.
pub const RESUME_HEAD = "[loop resume]";
/// The head every message the scheduler sends starts with: a watch tick or a resume.
pub const TICK_HEAD = "[loop ";
/// Handoffs in a row one auto-loop chain may make before it stops and waits for the user.
pub const HOPS_MAX: u32 = 8;
/// What the drive question adds when the auto-loop may hand off a wait.
pub const WAIT_CLAUSE = " If the next step can only be taken after something OUTSIDE this conversation finishes or changes " ++
    "(a CI run, a deploy, a build on another machine, a reply), reply exactly `WAIT <minutes>m <the step to take then>` " ++
    "instead: the engine pauses this loop and resumes it then. Never WAIT for work you can do now.";
pub const Signal = enum { none, changed, quiet, done };

/// One loop, exactly as stored. Every field has a default so an older or hand-edited file still parses.
pub const Loop = struct {
    conv: []const u8 = "",
    prompt: []const u8 = "",
    until: []const u8 = "", // the stop condition, in words; "" = runs until stopped, capped or expired
    status: Status = .active,
    every_s: i64 = 0, // the interval asked for; 0 = self-paced
    max_runs: u32 = 0, // 0 = no cap
    runs: u32 = 0,
    quiet: u32 = 0, // ticks in a row that found nothing new
    fails: u32 = 0, // ticks in a row that produced no answer
    created: i64 = 0,
    expires: i64 = 0,
    last_fire: i64 = 0,
    next_due: i64 = 0,
    awaiting: bool = false, // a tick was fired and its answer is not folded yet
    delay_s: i64 = 0, // the wait chosen after the last fold
    last_signal: Signal = .none,
    last_note: []const u8 = "",
    fast: bool = false,
    // AUTO-LOOP RESUME (see handoff): 0 = a /loop watch; 1 or 2 = one tick that resumes the auto-loop at that
    // tier, written when a drive step had to wait or a turn ran out of budget
    drive: u8 = 0,
    goal: []const u8 = "", // the auto-loop's goal, carried across the handoffs of one chain
    hops: u32 = 0, // handoffs in a row in this chain, counting this one
    why: Why = .wait,
    // the provider the starting turn ran on, stored the way a scheduled task stores it (sched.Task)
    base_url: []const u8 = "",
    model: []const u8 = "",
    api_key: []const u8 = "",
    think_base_url: []const u8 = "",
    think_model: []const u8 = "",
    think_api_key: []const u8 = "",
    prompt_base_url: []const u8 = "",
    prompt_model: []const u8 = "",
    prompt_api_key: []const u8 = "",
};

/// What a tick's answer said, as fold reads it.
pub const Report = struct {
    answered: bool = false, // the tick produced an assistant message at all
    signal: Signal = .none,
    note: []const u8 = "",
    next_s: ?i64 = null, // the wait the model asked for, when it asked
};

// ------------------------------------------------------------------------------------------ the command

pub const Start = struct {
    prompt: []const u8,
    every_s: i64 = 0,
    until: []const u8 = "",
    max_runs: u32 = 0,
    life_s: i64 = LIFE_S,
};
pub const Cmd = union(enum) {
    none,
    status,
    stop,
    go_on, // /loop resume
    now,
    every: i64, // retune the running loop; 0 = self-paced
    start: Start,
};

fn isAny(s: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.ascii.eqlIgnoreCase(s, w)) return true;
    return false;
}

/// "90s", "5m", "2h", "1d", "10" (minutes), "10min", "2 hours" as seconds. null for anything else. A unit may be
/// its own word (`unit`), the way "every 10 minutes" is typed. Pure.
pub fn parseDuration(tok: []const u8, unit: []const u8) ?i64 {
    var i: usize = 0;
    while (i < tok.len and std.ascii.isDigit(tok[i])) i += 1;
    if (i == 0 or i > 9) return null;
    const n = std.fmt.parseInt(i64, tok[0..i], 10) catch return null;
    const u = if (i < tok.len) tok[i..] else unit;
    const mul: i64 = if (u.len == 0 or isAny(u, &.{ "m", "min", "mins", "minute", "minutes" }))
        60
    else if (isAny(u, &.{ "s", "sec", "secs", "second", "seconds" }))
        1
    else if (isAny(u, &.{ "h", "hr", "hrs", "hour", "hours" }))
        3600
    else if (isAny(u, &.{ "d", "day", "days" }))
        86400
    else
        return null;
    if (n == 0) return null;
    return n * mul;
}

fn isUnitWord(w: []const u8) bool {
    return isAny(w, &.{ "min", "mins", "minute", "minutes", "sec", "secs", "second", "seconds", "hr", "hrs", "hour", "hours", "day", "days" });
}

/// What a chat message asks of loop mode. `.none` for anything that is not a `/loop` command. A start's prompt is
/// built in `buf` (interval and flags removed); `until` borrows from `text`. Pure.
pub fn parseCommand(text: []const u8, buf: []u8) Cmd {
    const t = std.mem.trim(u8, text, " \r\n\t");
    if (!std.mem.startsWith(u8, t, "/loop")) return .none;
    const rest = t["/loop".len..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\n' and rest[0] != '\t') return .none; // "/loops", "/loopback"
    const r = std.mem.trim(u8, rest, " \r\n\t");
    if (r.len == 0 or isAny(r, &.{ "status", "show", "?" })) return .status;
    if (isAny(r, &.{ "stop", "off", "clear", "cancel", "pause", "end" })) return .stop;
    if (isAny(r, &.{ "resume", "continue", "go", "on" })) return .go_on;
    if (isAny(r, &.{ "now", "tick", "run" })) return .now;

    var s: Start = .{ .prompt = "" };
    var body = r;
    // `--until` takes the REST of the line: a condition is a sentence
    if (std.mem.indexOf(u8, r, "--until ")) |at| {
        if (at == 0 or r[at - 1] == ' ') {
            s.until = std.mem.trim(u8, r[at + "--until ".len ..], " \t`\"");
            body = r[0..at];
        }
    }
    var interval_seen = false;
    var auto = false;
    var first = true;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, body, " \t\r\n");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "--max")) {
            if (it.next()) |v| s.max_runs = std.fmt.parseInt(u32, v, 10) catch s.max_runs;
            continue;
        }
        if (std.mem.eql(u8, tok, "--for")) {
            if (it.next()) |v| {
                if (parseDuration(v, "")) |d| s.life_s = std.math.clamp(d, MIN_S, LIFE_MAX_S);
            }
            continue;
        }
        if (std.mem.eql(u8, tok, "--every")) {
            if (it.next()) |v| {
                if (parseDuration(v, "")) |d| {
                    s.every_s = d;
                    interval_seen = true;
                }
            }
            continue;
        }
        // the interval leads the prompt: "5m ...", "every 5m ...", "every 5 minutes ...", "every auto"
        if (first) {
            first = false;
            var lead = tok;
            if (std.ascii.eqlIgnoreCase(tok, "every")) {
                const mark = it;
                lead = it.next() orelse "";
                if (std.ascii.eqlIgnoreCase(lead, "auto")) {
                    auto = true;
                    continue;
                }
                if (parseDuration(lead, "") == null) {
                    it = mark; // "every" was the prompt's own first word
                    lead = "";
                }
            }
            if (lead.len > 0) {
                if (parseDuration(lead, "")) |_| {
                    var unit: []const u8 = "";
                    if (std.ascii.isDigit(lead[lead.len - 1])) {
                        const mark = it;
                        const w = it.next() orelse "";
                        if (isUnitWord(w)) unit = w else it = mark;
                    }
                    if (parseDuration(lead, unit)) |d| {
                        s.every_s = d;
                        interval_seen = true;
                        continue;
                    }
                }
            }
        }
        if (n + tok.len + 1 > buf.len) break;
        if (n > 0) {
            buf[n] = ' ';
            n += 1;
        }
        @memcpy(buf[n .. n + tok.len], tok);
        n += tok.len;
    }
    if (s.every_s > 0) s.every_s = std.math.clamp(s.every_s, MIN_S, MAX_S);
    if (n < 3) {
        // an interval with no prompt retunes the running loop; flags alone are a question
        if (auto) return .{ .every = 0 };
        if (interval_seen) return .{ .every = s.every_s };
        return .status;
    }
    s.prompt = buf[0..n];
    return .{ .start = s };
}

// ------------------------------------------------------------------------------------------ the auto-loop handoff

pub const Wait = struct { secs: i64, step: []const u8 };

/// A drive verdict of the form `WAIT 10m <step>` (also `WAIT 10 minutes: <step>`, `wait 2h - <step>`). null for
/// anything else, and for a WAIT with no step: a pause with nothing to do after it is not a handoff. Pure.
pub fn parseWait(text: []const u8) ?Wait {
    const t = std.mem.trim(u8, text, " \r\n\t`*\"'");
    if (t.len < 6 or !std.ascii.startsWithIgnoreCase(t, "WAIT") or t[4] != ' ') return null;
    var it = std.mem.tokenizeAny(u8, t[5..], " \t");
    const lead = it.next() orelse return null;
    var unit: []const u8 = "";
    var rest_at: usize = it.index;
    if (std.ascii.isDigit(lead[lead.len - 1])) {
        const mark = it.index;
        if (it.next()) |w| {
            const wt = std.mem.trimEnd(u8, w, ":,-");
            if (isUnitWord(wt)) {
                unit = wt;
                rest_at = it.index;
            } else it.index = mark;
        }
    }
    const secs = parseDuration(std.mem.trimEnd(u8, lead, ":,-"), unit) orelse return null;
    const step = std.mem.trim(u8, t[5..][rest_at..], " \t:-,");
    if (step.len < 3) return null;
    return .{ .secs = std.math.clamp(secs, MIN_S, MAX_S), .step = step };
}

pub const Handoff = union(enum) { ok: Loop, refused: []const u8 };

/// The resume loop an auto-loop writes when it hands off, given the conversation's stored loop (`prev`, null when
/// none) and whether THIS turn was itself started by a resume (`chained`). A user's own /loop watch is never
/// replaced; a chain carries its goal and counts its hops, and stops at HOPS_MAX. String fields alias the
/// arguments and `prev`. Pure.
pub fn handoff(conv: []const u8, goal: []const u8, step: []const u8, secs: i64, tier: u8, why: Why, prev: ?Loop, chained: bool, now: i64) Handoff {
    if (prev) |p| {
        if (p.drive == 0 and p.status == .active) return .{ .refused = "this conversation has a /loop watch running, and a handoff would replace it" };
    }
    const carry = if (chained) (if (prev) |p| (if (p.drive > 0) p else null) else null) else null;
    const hops: u32 = if (carry) |p| p.hops + 1 else 1;
    if (hops > HOPS_MAX) return .{ .refused = "the auto-loop has handed off 8 times in a row" };
    const delay = std.math.clamp(secs, MIN_S, MAX_S);
    return .{ .ok = .{
        .conv = conv,
        .prompt = step,
        .goal = if (carry) |p| (if (p.goal.len > 0) p.goal else goal) else goal,
        .drive = if (tier == 0) 1 else tier,
        .hops = hops,
        .why = why,
        .every_s = delay,
        .max_runs = 1,
        .created = now,
        .expires = now + delay + LIFE_S,
        .next_due = now + delay,
        .delay_s = delay,
    } };
}

/// Did this message come from the scheduler (a watch tick or a resume) rather than from the user? Pure.
pub fn fromScheduler(text: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, text, " \r\n\t"), TICK_HEAD);
}

// ------------------------------------------------------------------------------------------ the pace

/// The wait an interval or a self-paced loop starts from. Pure.
pub fn baseDelay(l: Loop) i64 {
    return std.math.clamp(if (l.every_s > 0) l.every_s else SELF_PACED_S, MIN_S, MAX_S);
}

/// How long to wait before the next tick, in seconds, given the loop as it stands AFTER this tick was counted
/// (`l.quiet` = ticks in a row that found nothing new, `l.fails` = ticks in a row with no answer, `l.every_s` = the
/// interval the user asked for, 0 when the loop is self-paced) and what the tick reported (`rep.signal`, and
/// `rep.next_s` when the model asked for a wait). The caller clamps the result to MIN_S..MAX_S. Pure.
pub fn nextDelay(l: Loop, rep: Report) i64 {
    const base = baseDelay(l);
    // no answer: back off, doubling per failure, whoever set the interval - repeating a broken tick on time buys nothing
    if (l.fails > 0) return base << @as(u6, @intCast(@min(l.fails, 4)));
    // an interval the user asked for is kept as asked: neither the model nor a quiet stretch moves it
    if (l.every_s > 0) return base;
    // self-paced: the model's own estimate wins when it gave one (the caller bounds it)
    if (rep.next_s) |asked| return asked;
    // otherwise every quiet tick in a row doubles the wait (x32 at most), and anything else snaps back to base
    if (rep.signal == .quiet) return base << @as(u6, @intCast(@min(l.quiet, 5)));
    return base;
}

// ------------------------------------------------------------------------------------------ the tick

fn clip(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var k = max;
    while (k > 0 and (s[k] & 0xC0) == 0x80) : (k -= 1) {}
    return s[0..k];
}

fn indexOfIgnoreCase(hay: []const u8, needle: []const u8, from: usize) ?usize {
    if (needle.len == 0 or hay.len < needle.len) return null;
    var i: usize = from;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// "every 5 min", "every 2 h", "every 90 s". Pure.
pub fn fmtDuration(buf: []u8, secs: i64) []const u8 {
    if (secs >= 86400 and @mod(secs, 86400) == 0) return std.fmt.bufPrint(buf, "{d} d", .{@divFloor(secs, 86400)}) catch "";
    if (secs >= 3600 and @mod(secs, 3600) == 0) return std.fmt.bufPrint(buf, "{d} h", .{@divFloor(secs, 3600)}) catch "";
    if (secs >= 60 and @mod(secs, 60) == 0) return std.fmt.bufPrint(buf, "{d} min", .{@divFloor(secs, 60)}) catch "";
    if (secs >= 3600) return std.fmt.bufPrint(buf, "{d} h {d} min", .{ @divFloor(secs, 3600), @divFloor(@mod(secs, 3600), 60) }) catch "";
    if (secs >= 60) return std.fmt.bufPrint(buf, "{d} min {d} s", .{ @divFloor(secs, 60), @mod(secs, 60) }) catch "";
    return std.fmt.bufPrint(buf, "{d} s", .{@max(secs, 0)}) catch "";
}

/// The message one tick posts: a header that keeps the prompt from reading as a command, the prompt, and the
/// engine-authored LOOP CONTEXT. `l.runs` is the count BEFORE this tick. gpa-owned; null only on OOM. Pure.
pub fn tickMessage(gpa: std.mem.Allocator, l: Loop) ?[]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var db: [48]u8 = undefined;
    if (l.drive > 0) return resumeMessage(gpa, l);
    const ok = build: {
        out.print(gpa, "[loop tick {d}", .{l.runs + 1}) catch break :build false;
        if (l.max_runs > 0) out.print(gpa, " of {d}", .{l.max_runs}) catch break :build false;
        out.print(gpa, "] {s}\n\n--- LOOP CONTEXT (engine-authored) ---\n", .{l.prompt}) catch break :build false;
        out.appendSlice(gpa, "The loop set in this conversation with /loop sent this message; the user did not type it just now. ") catch break :build false;
        if (l.every_s > 0)
            out.print(gpa, "It repeats about every {s}.\n", .{fmtDuration(&db, l.every_s)}) catch break :build false
        else
            out.appendSlice(gpa, "It repeats at a pace that follows what the ticks find.\n") catch break :build false;
        if (l.runs == 0)
            out.appendSlice(gpa, "This is the first tick: what you find now is the baseline later ticks compare against.\n") catch break :build false
        else if (l.fails > 0)
            out.print(gpa, "The previous {d} tick(s) ended without an answer. Check that the tools and inputs this needs still work before repeating the same steps.\n", .{l.fails}) catch break :build false
        else
            out.print(gpa, "Previous tick: {s}{s}{s}\n", .{ signalWord(l.last_signal), if (l.last_note.len > 0) " - " else "", clip(l.last_note, 200) }) catch break :build false;
        out.appendSlice(gpa, "Do the check now with tools: a claim with no tool result behind it is not a check. Report only what is NEW since the previous tick; when nothing is, say so in one line.\n") catch break :build false;
        if (l.until.len > 0)
            out.print(gpa, "STOP CONDITION: {s}. Signal DONE only when a tool result in THIS tick shows it is met.\n", .{clip(l.until, 400)}) catch break :build false;
        out.appendSlice(gpa, "End your reply with exactly one line:\nLOOP: CHANGED | QUIET | DONE - <a few words on what you found>\n" ++
            "CHANGED = something differs from the previous tick. QUIET = nothing new. DONE = ") catch break :build false;
        out.appendSlice(gpa, if (l.until.len > 0) "the stop condition is met" else "there is nothing left to watch and the loop should end") catch break :build false;
        // only a self-paced loop follows the model's wait (nextDelay), so only it is offered one
        out.appendSlice(gpa, if (l.every_s > 0) "." else ". You may add ` | next: <N>m` to that line when you know how long until another look is worth taking.") catch break :build false;
        break :build true;
    };
    if (!ok) {
        out.deinit(gpa);
        return null;
    }
    return out.toOwnedSlice(gpa) catch null;
}

/// The message a resume tick posts: the step the auto-loop chose to take after its wait (or "carry on" after a
/// budget stop), the goal it is working toward, and why it paused. gpa-owned; null only on OOM. Pure.
fn resumeMessage(gpa: std.mem.Allocator, l: Loop) ?[]u8 {
    var db: [48]u8 = undefined;
    const why: []const u8 = switch (l.why) {
        .wait => "The auto-loop in this conversation paused to wait",
        .budget => "The previous turn reached its input budget and stopped; the auto-loop handed the work to this new turn",
    };
    return std.fmt.allocPrint(gpa,
        \\{s} {s}
        \\
        \\--- LOOP CONTEXT (engine-authored) ---
        \\{s} ({s}, handoff {d} of {d} in a row). The user did not type this message.
        \\Goal: {s}
        \\Do the step above now, using tools, then carry on toward the goal. What is already written to the workdir and said in this conversation is real: re-read it before redoing any of it.
    , .{ RESUME_HEAD, l.prompt, why, fmtDuration(&db, l.every_s), l.hops, HOPS_MAX, if (l.goal.len > 0) clip(l.goal, 600) else "(the goal stated earlier in this conversation)" }) catch null;
}

/// Read the signal line out of a tick's answer: the LAST `LOOP:` in the reply that names a signal. An answer with
/// no readable line is `.none` - never DONE, so a confused reply can not end a loop. `note` receives the note
/// text. Pure.
pub fn parseSignal(reply: []const u8, note: []u8) Report {
    var rep: Report = .{ .answered = true };
    var line: []const u8 = "";
    var wn: usize = 0;
    var from: usize = 0;
    while (indexOfIgnoreCase(reply, "LOOP:", from)) |i| : (from = i + 1) {
        const after = reply[i + "LOOP:".len ..];
        const ln = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, after, '\n')) |nl| after[0..nl] else after, " \r\t`*");
        // the format line itself ("CHANGED | QUIET | DONE") echoed back names all three: that is no answer
        if (indexOfIgnoreCase(ln, "| QUIET |", 0) != null) continue;
        var wb: [16]u8 = undefined;
        var k: usize = 0;
        while (k < ln.len and k < wb.len and std.ascii.isAlphabetic(ln[k])) : (k += 1) wb[k] = std.ascii.toUpper(ln[k]);
        const word = wb[0..k];
        const sig: Signal = if (std.mem.eql(u8, word, "CHANGED")) .changed else if (std.mem.eql(u8, word, "QUIET")) .quiet else if (std.mem.eql(u8, word, "DONE")) .done else continue;
        rep.signal = sig;
        line = ln;
        wn = k;
    }
    if (rep.signal == .none) return rep;
    var body = line[wn..];
    if (indexOfIgnoreCase(body, "next:", 0)) |nx| {
        var v = std.mem.trim(u8, body[nx + "next:".len ..], " \t`*");
        if (std.mem.indexOfAny(u8, v, " \t|")) |e| v = v[0..e];
        rep.next_s = parseDuration(v, "");
        body = body[0..nx];
    }
    const nt = std.mem.trim(u8, body, " \t-|:`*");
    const n = clip(nt, note.len).len;
    @memcpy(note[0..n], nt[0..n]);
    rep.note = note[0..n];
    return rep;
}

/// Fold one tick's report into the loop: counters, status, and when the next tick is due. `l.runs` already counts
/// this tick (fire did that). String fields alias `rep`. Returns why the loop ended now, or null. Pure.
pub fn fold(l: *Loop, rep: Report, now: i64) ?Status {
    l.awaiting = false;
    if (!rep.answered) {
        l.fails += 1;
        l.last_signal = .none;
    } else {
        l.fails = 0;
        l.last_signal = rep.signal;
        l.last_note = rep.note;
        l.quiet = if (rep.signal == .quiet) l.quiet + 1 else 0;
    }
    var end: ?Status = null;
    if (rep.answered and (rep.signal == .done or l.drive > 0)) end = .done; // a resume is one tick: its turn carried on from there
    if (end == null and l.fails >= FAILS_MAX) end = .failed;
    // a resume's one tick is spent only by an answer (above): a turn that died retries, up to FAILS_MAX
    if (end == null and l.drive == 0 and l.max_runs > 0 and l.runs >= l.max_runs) end = .budget;
    if (end == null and l.expires > 0 and now >= l.expires) end = .expired;
    if (end) |s| {
        l.status = s;
        return s;
    }
    l.delay_s = std.math.clamp(nextDelay(l.*, rep), MIN_S, MAX_S);
    // anchored to the fire, so a fixed interval stays a fixed interval; never in the past, so a tick that ran
    // longer than its interval is followed by one tick, not a burst
    l.next_due = @max(now, l.last_fire + l.delay_s);
    return null;
}

/// The newest assistant message at or after `since` in a conversation's messages.jsonl text, parsed into `arena`.
/// null when the tick left none. Pure but for allocation.
pub fn lastAnswer(arena: std.mem.Allocator, messages: []const u8, since: i64) ?[]const u8 {
    const M = struct { role: []const u8 = "", content: []const u8 = "", ts: i64 = 0 };
    var end = messages.len;
    while (end > 0) {
        const start = if (std.mem.lastIndexOfScalar(u8, messages[0 .. end - 1], '\n')) |nl| nl + 1 else 0;
        const line = std.mem.trim(u8, messages[start..end], " \r\n\t");
        end = start;
        if (line.len < 2) continue;
        const m = std.json.parseFromSliceLeaky(M, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        if (m.ts < since) return null; // older than the tick: nothing newer answered it
        if (std.mem.eql(u8, m.role, "user") and std.mem.startsWith(u8, m.content, "[loop tick ")) return null; // the tick itself: nothing came after it
        if (std.mem.eql(u8, m.role, "assistant") and std.mem.trim(u8, m.content, " \r\n\t").len > 0) return m.content;
    }
    return null;
}

// ------------------------------------------------------------------------------------------ the stored loop

/// Read + parse `{loops_dir}/{conv}.json` into `arena`. null on any trouble: a missing or corrupt file is no loop.
pub fn load(arena: std.mem.Allocator, io: std.Io, loops_dir: []const u8, conv: []const u8) ?Loop {
    var pb: [900]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/{s}.json", .{ loops_dir, conv }) catch return null;
    const body = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 << 10)) catch return null;
    var l = std.json.parseFromSliceLeaky(Loop, arena, body, .{ .ignore_unknown_fields = true }) catch return null;
    l.conv = arena.dupe(u8, conv) catch return null; // the FILENAME is the conversation, whatever the body says
    return l;
}

/// Whole-file write beside the live file, then a rename over it, so the scheduler never reads half a loop.
pub fn save(gpa: std.mem.Allocator, io: std.Io, loops_dir: []const u8, l: Loop) bool {
    _ = std.Io.Dir.cwd().createDirPathStatus(io, loops_dir, .default_dir) catch {};
    var pb: [900]u8 = undefined;
    var tb: [910]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/{s}.json", .{ loops_dir, l.conv }) catch return false;
    const tmp = std.fmt.bufPrint(&tb, "{s}.tmp", .{path}) catch return false;
    const body = std.json.Stringify.valueAlloc(gpa, l, .{ .whitespace = .indent_2 }) catch return false;
    defer gpa.free(body);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = body }) catch return false;
    std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, io) catch {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body }) catch return false;
    };
    return true;
}

pub fn remove(io: std.Io, loops_dir: []const u8, conv: []const u8) void {
    var pb: [900]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/{s}.json", .{ loops_dir, conv }) catch return;
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

/// A new loop from a start command. The first tick is due at once. String fields alias `s`. Pure.
pub fn begin(conv: []const u8, s: Start, now: i64) Loop {
    return .{
        .conv = conv,
        .prompt = s.prompt,
        .until = s.until,
        .every_s = s.every_s,
        .max_runs = s.max_runs,
        .created = now,
        .expires = now + std.math.clamp(s.life_s, MIN_S, LIFE_MAX_S),
        .next_due = now,
    };
}

/// Apply a non-start command to a stored loop. Returns false when the command changes nothing worth saving. Pure.
pub fn apply(l: *Loop, cmd: Cmd, now: i64) bool {
    // an auto-loop resume is one tick at a fixed time: it can be cancelled or sent now, never revived or retuned
    if (l.drive > 0 and (cmd == .go_on or cmd == .every)) return false;
    switch (cmd) {
        .stop => {
            if (l.status != .active) return false; // a loop that already ended keeps the reason it ended
            l.status = .stopped;
        },
        .go_on => {
            if (l.status == .done) return false;
            if (l.status == .budget) l.max_runs = 0;
            if (l.expires <= now) l.expires = now + LIFE_S;
            l.status = .active;
            l.fails = 0;
            l.quiet = 0;
            if (!l.awaiting) l.next_due = now;
        },
        .now => {
            if (l.status != .active or l.awaiting) return false;
            l.next_due = now;
        },
        .every => |secs| {
            l.every_s = if (secs > 0) std.math.clamp(secs, MIN_S, MAX_S) else 0;
            l.quiet = 0;
            if (l.status == .active and !l.awaiting) l.next_due = @max(now, l.last_fire + baseDelay(l.*));
        },
        else => return false,
    }
    return true;
}

// ------------------------------------------------------------------------------------------ what the user reads

fn signalWord(s: Signal) []const u8 {
    return switch (s) {
        .none => "no signal line",
        .changed => "changed",
        .quiet => "quiet",
        .done => "done",
    };
}

fn statusWord(s: Status) []const u8 {
    return switch (s) {
        .active => "active",
        .done => "ended: done",
        .stopped => "stopped",
        .budget => "ended: run cap reached",
        .expired => "ended: lifetime over",
        .failed => "paused: three ticks in a row produced no answer",
    };
}

pub const NO_LOOP = "No loop is set for this conversation. Start one with: /loop 5m <what to check>  (leave the interval out and the loop paces itself; --until <condition> ends it when that is true, --max N caps the ticks, --for 2h sets how long it lives)";

/// The loop's status as the user reads it. Pure.
pub fn statusText(buf: []u8, l: Loop, now: i64) []const u8 {
    var eb: [48]u8 = undefined;
    var nb: [48]u8 = undefined;
    var xb: [48]u8 = undefined;
    var mb: [32]u8 = undefined;
    var ub: [460]u8 = undefined;
    var lb: [300]u8 = undefined;
    var pb: [96]u8 = undefined;
    const pace: []const u8 = if (l.drive > 0) "auto-loop resume" else if (l.every_s > 0) (std.fmt.bufPrint(&pb, "every {s}", .{fmtDuration(&eb, l.every_s)}) catch "") else "self-paced";
    const cap: []const u8 = if (l.max_runs > 0) (std.fmt.bufPrint(&mb, " of {d}", .{l.max_runs}) catch "") else "";
    const until: []const u8 = if (l.until.len > 0) (std.fmt.bufPrint(&ub, "\nEnds when: {s}", .{clip(l.until, 400)}) catch "") else "";
    const last: []const u8 = if (l.runs > 0 and !l.awaiting) (std.fmt.bufPrint(&lb, "\nLast tick: {s}{s}{s}", .{ signalWord(l.last_signal), if (l.last_note.len > 0) " - " else "", clip(l.last_note, 200) }) catch "") else "";
    var wb: [160]u8 = undefined;
    const when: []const u8 = if (l.status != .active)
        ""
    else if (l.awaiting)
        "\nA tick is running now."
    else
        (std.fmt.bufPrint(&wb, "\nNext tick in {s}; the loop lives another {s}.", .{ fmtDuration(&nb, @max(0, l.next_due - now)), fmtDuration(&xb, @max(0, l.expires - now)) }) catch "");
    // only offer what apply() will do from this state: a done loop is never resumed
    // a resume is one tick at a fixed time: there is nothing to retune, and once it is over "continue" picks the work up
    const help: []const u8 = if (l.drive > 0) switch (l.status) {
        .active => "/loop stop cancels it (so does any message you send), /loop now sends it at once.",
        else => "This resume is over. Say continue, with auto-loop on, to pick the work up.",
    } else switch (l.status) {
        .active => "/loop stop ends it, /loop now ticks at once, /loop every 10m (or every auto) retunes it.",
        .done => "This loop is over. A new /loop <prompt> starts another.",
        else => "/loop resume continues it, /loop every 10m (or every auto) retunes it.",
    };
    return std.fmt.bufPrint(buf, "Loop ({s}, {s}): {s}\nTick {d}{s}, {d} quiet in a row.{s}{s}{s}\n{s}", .{
        statusWord(l.status), pace, clip(l.prompt, 400), l.runs, cap, l.quiet, until, last, when, help,
    }) catch "loop status unavailable";
}

/// What the user reads when a loop starts. Pure.
pub fn startText(buf: []u8, l: Loop) []const u8 {
    var eb: [48]u8 = undefined;
    var xb: [48]u8 = undefined;
    var pb: [96]u8 = undefined;
    var mb: [48]u8 = undefined;
    var ub: [460]u8 = undefined;
    const pace: []const u8 = if (l.every_s > 0) (std.fmt.bufPrint(&pb, "about every {s}", .{fmtDuration(&eb, l.every_s)}) catch "") else "at a pace that follows what it finds";
    const cap: []const u8 = if (l.max_runs > 0) (std.fmt.bufPrint(&mb, ", at most {d} ticks", .{l.max_runs}) catch "") else "";
    const until: []const u8 = if (l.until.len > 0) (std.fmt.bufPrint(&ub, " It ends when: {s}.", .{clip(l.until, 400)}) catch "") else "";
    return std.fmt.bufPrint(buf, "Loop set: \"{s}\" runs in this conversation {s}{s}, for up to {s}.{s} The first tick starts within a few seconds. It keeps running while the server runs, with this window open or closed. /loop shows its status and /loop stop ends it.", .{
        clip(l.prompt, 400), pace, cap, fmtDuration(&xb, l.expires - l.created), until,
    }) catch "Loop set.";
}

// ------------------------------------------------------------------------------------------ tests

const tt = std.testing;

test "loop: durations read as seconds, with the unit attached or as its own word" {
    try tt.expectEqual(@as(?i64, 300), parseDuration("5m", ""));
    try tt.expectEqual(@as(?i64, 90), parseDuration("90s", ""));
    try tt.expectEqual(@as(?i64, 7200), parseDuration("2h", ""));
    try tt.expectEqual(@as(?i64, 86400), parseDuration("1d", ""));
    try tt.expectEqual(@as(?i64, 600), parseDuration("10", ""));
    try tt.expectEqual(@as(?i64, 1800), parseDuration("30", "minutes"));
    try tt.expectEqual(@as(?i64, 600), parseDuration("10min", ""));
    try tt.expectEqual(@as(?i64, null), parseDuration("soon", ""));
    try tt.expectEqual(@as(?i64, null), parseDuration("5x", ""));
    try tt.expectEqual(@as(?i64, null), parseDuration("0m", ""));
}

test "loop: the /loop grammar - start with an interval and flags, status, stop, resume, now, retune, and what is not a command" {
    var b: [512]u8 = undefined;
    try tt.expectEqual(Cmd.none, parseCommand("check the deploy", &b));
    try tt.expectEqual(Cmd.none, parseCommand("/loops are nice", &b));
    try tt.expectEqual(Cmd.status, parseCommand("/loop", &b));
    try tt.expectEqual(Cmd.status, parseCommand("  /loop status ", &b));
    try tt.expectEqual(Cmd.stop, parseCommand("/loop stop", &b));
    try tt.expectEqual(Cmd.go_on, parseCommand("/loop resume", &b));
    try tt.expectEqual(Cmd.now, parseCommand("/loop now", &b));
    try tt.expectEqual(@as(i64, 600), parseCommand("/loop every 10m", &b).every);
    try tt.expectEqual(@as(i64, 600), parseCommand("/loop 10m", &b).every);
    try tt.expectEqual(@as(i64, 0), parseCommand("/loop every auto", &b).every);
    try tt.expectEqual(Cmd.status, parseCommand("/loop --max 5", &b)); // flags with no prompt are a question

    const a = parseCommand("/loop 5m check the deploy", &b).start;
    try tt.expectEqualStrings("check the deploy", a.prompt);
    try tt.expectEqual(@as(i64, 300), a.every_s);
    const e = parseCommand("/loop every 30 minutes look at the build log --max 12 --for 2h", &b).start;
    try tt.expectEqualStrings("look at the build log", e.prompt);
    try tt.expectEqual(@as(i64, 1800), e.every_s);
    try tt.expectEqual(@as(u32, 12), e.max_runs);
    try tt.expectEqual(@as(i64, 7200), e.life_s);
    const u = parseCommand("/loop run the tests --until every test passes", &b).start;
    try tt.expectEqualStrings("run the tests", u.prompt);
    try tt.expectEqualStrings("every test passes", u.until);
    try tt.expectEqual(@as(i64, 0), u.every_s); // self-paced
    try tt.expectEqual(LIFE_S, u.life_s);
    const w = parseCommand("/loop every commit on main should be reviewed", &b).start; // "every" is the prompt's own word
    try tt.expectEqualStrings("every commit on main should be reviewed", w.prompt);
    try tt.expectEqual(@as(i64, 0), w.every_s);
    const short = parseCommand("/loop 10s poll the queue", &b).start; // below the floor rounds up
    try tt.expectEqual(MIN_S, short.every_s);
    const f = parseCommand("/loop watch the queue --every 2h", &b).start;
    try tt.expectEqualStrings("watch the queue", f.prompt);
    try tt.expectEqual(@as(i64, 7200), f.every_s);
}

test "loop: the signal line parses to a signal, a note and an asked wait; noise and the echoed format are never DONE" {
    var n: [200]u8 = undefined;
    const c = parseSignal("The build finished.\nLOOP: CHANGED - build 412 went green | next: 30m", &n);
    try tt.expect(c.answered);
    try tt.expectEqual(Signal.changed, c.signal);
    try tt.expectEqualStrings("build 412 went green", c.note);
    try tt.expectEqual(@as(?i64, 1800), c.next_s);
    const q = parseSignal("nothing new\n**LOOP: QUIET** - same 3 open PRs", &n);
    try tt.expectEqual(Signal.quiet, q.signal);
    try tt.expectEqualStrings("same 3 open PRs", q.note);
    try tt.expectEqual(@as(?i64, null), q.next_s);
    try tt.expectEqual(Signal.done, parseSignal("loop: done - all 14 tests pass", &n).signal);
    try tt.expectEqual(Signal.none, parseSignal("I looked and it seems fine, we are done here.", &n).signal);
    try tt.expectEqual(Signal.none, parseSignal("LOOP: CHANGED | QUIET | DONE - <a few words>", &n).signal);
    // the last line wins: an earlier quoted line does not
    try tt.expectEqual(Signal.quiet, parseSignal("earlier I wrote LOOP: DONE - x\nLOOP: QUIET - still waiting", &n).signal);
}

test "loop: fold counts quiet ticks and failures, ends on DONE, the cap, the lifetime and three failures, and never schedules the past" {
    var l = begin("c1", .{ .prompt = "check the deploy", .every_s = 300, .max_runs = 6 }, 1000);
    try tt.expectEqual(@as(i64, 1000), l.next_due);
    try tt.expectEqual(@as(i64, 1000 + LIFE_S), l.expires);

    l.runs = 1;
    l.last_fire = 1000;
    l.awaiting = true;
    try tt.expectEqual(@as(?Status, null), fold(&l, .{ .answered = true, .signal = .quiet, .note = "same" }, 1040));
    try tt.expect(!l.awaiting);
    try tt.expectEqual(@as(u32, 1), l.quiet);
    try tt.expect(l.next_due >= 1040 and l.delay_s >= MIN_S and l.delay_s <= MAX_S);

    l.runs = 2;
    l.last_fire = 2000;
    try tt.expectEqual(@as(?Status, null), fold(&l, .{ .answered = true, .signal = .changed, .note = "new build" }, 2010));
    try tt.expectEqual(@as(u32, 0), l.quiet);
    try tt.expectEqualStrings("new build", l.last_note);

    // a tick that ran for hours is followed by one tick, due now, not by a burst of missed ones
    l.runs = 3;
    l.last_fire = 3000;
    _ = fold(&l, .{ .answered = true, .signal = .changed }, 3000 + 10 * MAX_S);
    try tt.expectEqual(@as(i64, 3000 + 10 * MAX_S), l.next_due);

    // no answer: a failure; three in a row pause the loop
    var f = begin("c2", .{ .prompt = "x y z" }, 0);
    f.runs = 1;
    try tt.expectEqual(@as(?Status, null), fold(&f, .{}, 10));
    try tt.expectEqual(@as(?Status, null), fold(&f, .{}, 20));
    try tt.expectEqual(@as(?Status, .failed), fold(&f, .{}, 30));
    try tt.expectEqual(Status.failed, f.status);
    try tt.expect(apply(&f, .go_on, 40)); // resume clears the streak and is due at once
    try tt.expectEqual(Status.active, f.status);
    try tt.expectEqual(@as(u32, 0), f.fails);
    try tt.expectEqual(@as(i64, 40), f.next_due);

    var d = begin("c3", .{ .prompt = "run the tests", .until = "all pass" }, 0);
    d.runs = 1;
    try tt.expectEqual(@as(?Status, .done), fold(&d, .{ .answered = true, .signal = .done, .note = "14/14" }, 5));
    try tt.expect(!apply(&d, .go_on, 6)); // a finished loop is not resumed; a new /loop starts another

    var c = begin("c4", .{ .prompt = "poll it", .max_runs = 2 }, 0);
    c.runs = 2;
    try tt.expectEqual(@as(?Status, .budget), fold(&c, .{ .answered = true, .signal = .quiet }, 5));
    try tt.expect(apply(&c, .go_on, 6)); // resuming a capped loop lifts the cap
    try tt.expectEqual(@as(u32, 0), c.max_runs);

    var x = begin("c5", .{ .prompt = "poll it", .life_s = 3600 }, 0);
    x.runs = 1;
    try tt.expectEqual(@as(?Status, .expired), fold(&x, .{ .answered = true, .signal = .changed }, 3600));
}

test "loop: stop, now and retune change the stored loop; stop leaves an ended loop's reason alone" {
    var l = begin("c", .{ .prompt = "check it", .every_s = 600 }, 100);
    l.runs = 1;
    l.last_fire = 100;
    l.next_due = 700;
    try tt.expect(apply(&l, .now, 200));
    try tt.expectEqual(@as(i64, 200), l.next_due);
    try tt.expect(apply(&l, .{ .every = 120 }, 200));
    try tt.expectEqual(@as(i64, 120), l.every_s);
    try tt.expectEqual(@as(i64, 220), l.next_due); // last fire + the new interval
    try tt.expect(apply(&l, .{ .every = 5 }, 200));
    try tt.expectEqual(MIN_S, l.every_s);
    try tt.expect(apply(&l, .stop, 300));
    try tt.expectEqual(Status.stopped, l.status);
    try tt.expect(!apply(&l, .stop, 301));
    try tt.expect(!apply(&l, .now, 302)); // a stopped loop does not tick
    l.status = .active;
    l.awaiting = true;
    try tt.expect(!apply(&l, .now, 303)); // nor does one whose tick is still running
}

test "loop: the pace stays inside its bounds for every signal and streak" {
    for ([_]i64{ 0, MIN_S, 300, 3600, MAX_S }) |every| {
        for ([_]u32{ 0, 1, 5, 40 }) |quiet| {
            for ([_]Signal{ .none, .changed, .quiet }) |sig| {
                for ([_]?i64{ null, 1, 900, 10 * MAX_S }) |asked| {
                    var l: Loop = .{ .prompt = "p", .every_s = every, .quiet = quiet, .runs = quiet + 1, .last_fire = 50 };
                    _ = fold(&l, .{ .answered = true, .signal = sig, .next_s = asked }, 60);
                    try tt.expect(l.delay_s >= MIN_S and l.delay_s <= MAX_S);
                    try tt.expect(l.next_due >= 60);
                }
            }
        }
    }
}

test "loop: an asked interval is kept, a self-paced loop stretches while quiet and snaps back, the model's wait counts only when self-paced, failures back off" {
    // an interval the user asked for: quiet ticks and the model's `next:` leave it alone
    try tt.expectEqual(@as(i64, 600), nextDelay(.{ .every_s = 600, .quiet = 7 }, .{ .answered = true, .signal = .quiet, .next_s = 3600 }));
    try tt.expectEqual(@as(i64, 600), nextDelay(.{ .every_s = 600 }, .{ .answered = true, .signal = .changed, .next_s = 60 }));
    // self-paced: doubling per quiet tick, capped, and back to base on anything else
    try tt.expectEqual(SELF_PACED_S * 2, nextDelay(.{ .quiet = 1 }, .{ .answered = true, .signal = .quiet }));
    try tt.expectEqual(SELF_PACED_S * 8, nextDelay(.{ .quiet = 3 }, .{ .answered = true, .signal = .quiet }));
    try tt.expectEqual(SELF_PACED_S * 32, nextDelay(.{ .quiet = 50 }, .{ .answered = true, .signal = .quiet }));
    try tt.expectEqual(SELF_PACED_S, nextDelay(.{ .quiet = 0 }, .{ .answered = true, .signal = .changed }));
    try tt.expectEqual(SELF_PACED_S, nextDelay(.{ .quiet = 0 }, .{ .answered = true, .signal = .none }));
    // self-paced: the model's estimate wins over the stretch
    try tt.expectEqual(@as(i64, 1800), nextDelay(.{ .quiet = 4 }, .{ .answered = true, .signal = .quiet, .next_s = 1800 }));
    // failures double the wait on either kind of loop
    try tt.expectEqual(@as(i64, 1200), nextDelay(.{ .every_s = 600, .fails = 1 }, .{}));
    try tt.expectEqual(SELF_PACED_S * 4, nextDelay(.{ .fails = 2 }, .{}));
    // and through fold, a stretched wait lands on next_due
    var l: Loop = .{ .prompt = "p", .runs = 2, .quiet = 1, .last_fire = 1000 };
    _ = fold(&l, .{ .answered = true, .signal = .quiet }, 1010);
    try tt.expectEqual(SELF_PACED_S * 4, l.delay_s);
    try tt.expectEqual(1000 + SELF_PACED_S * 4, l.next_due);
}

test "loop: a WAIT verdict parses to a clamped wait and a step; anything else, or a wait with nothing after it, is not one" {
    const a = parseWait("WAIT 10m re-run the CI check and read its result").?;
    try tt.expectEqual(@as(i64, 600), a.secs);
    try tt.expectEqualStrings("re-run the CI check and read its result", a.step);
    const b = parseWait("`wait 15 minutes: check the deploy log`").?;
    try tt.expectEqual(@as(i64, 900), b.secs);
    try tt.expectEqualStrings("check the deploy log", b.step);
    try tt.expectEqual(MIN_S, parseWait("WAIT 5s poll the queue").?.secs); // under the floor rounds up
    try tt.expectEqual(MAX_S, parseWait("WAIT 3d look again").?.secs); // over the ceiling is capped
    try tt.expect(parseWait("WAIT 10m") == null); // nothing to do after it
    try tt.expect(parseWait("WAIT for the build") == null); // no duration
    try tt.expect(parseWait("DONE") == null);
    try tt.expect(parseWait("Waiting is not needed, run the tests") == null);
}

test "loop: a handoff counts its chain, carries the goal, stops at the cap, and never replaces a user's watch" {
    // first handoff of a chain
    const h1 = handoff("c", "ship the release", "check CI", 600, 1, .wait, null, false, 1000).ok;
    try tt.expectEqual(@as(u8, 1), h1.drive);
    try tt.expectEqual(@as(u32, 1), h1.hops);
    try tt.expectEqual(@as(u32, 1), h1.max_runs);
    try tt.expectEqual(@as(i64, 1600), h1.next_due);
    try tt.expectEqualStrings("ship the release", h1.goal);
    // the resumed turn hands off again: same chain, the first goal is kept even though this turn's text differs
    const h2 = handoff("c", "[loop resume] check CI ...", "check CI again", 300, 1, .wait, h1, true, 2000).ok;
    try tt.expectEqual(@as(u32, 2), h2.hops);
    try tt.expectEqualStrings("ship the release", h2.goal);
    // a turn the user typed starts a new chain, whatever was stored
    try tt.expectEqual(@as(u32, 1), handoff("c", "new goal", "x y z", 60, 1, .budget, h2, false, 3000).ok.hops);
    // the cap
    var last = h1;
    last.hops = HOPS_MAX;
    try tt.expect(handoff("c", "g", "s s s", 60, 1, .budget, last, true, 4000) == .refused);
    // a user's /loop watch is left alone; a finished one may be replaced
    var watch = begin("c", .{ .prompt = "check the deploy", .every_s = 300 }, 0);
    try tt.expect(handoff("c", "g", "s s s", 60, 1, .wait, watch, false, 10) == .refused);
    watch.status = .stopped;
    try tt.expect(handoff("c", "g", "s s s", 60, 1, .wait, watch, false, 10) == .ok);
    // afk is kept as the tier
    try tt.expectEqual(@as(u8, 2), handoff("c", "g", "s s s", 60, 2, .wait, null, false, 10).ok.drive);
}

test "loop: a resume tick posts the step with the goal and ends after one answered tick; a failed one retries" {
    const gpa = tt.allocator;
    var l = handoff("c", "make every test pass", "run the suite again", 600, 1, .budget, null, false, 100).ok;
    const m = tickMessage(gpa, l).?;
    defer gpa.free(m);
    try tt.expect(std.mem.startsWith(u8, m, RESUME_HEAD ++ " run the suite again"));
    try tt.expect(fromScheduler(m));
    try tt.expect(!fromScheduler("please run the suite"));
    try tt.expect(std.mem.indexOf(u8, m, "Goal: make every test pass") != null);
    try tt.expect(std.mem.indexOf(u8, m, "input budget") != null);
    try tt.expect(std.mem.indexOf(u8, m, "handoff 1 of 8") != null);
    try tt.expect(std.mem.indexOf(u8, m, "LOOP: CHANGED") == null); // a resume asks for no signal line
    l.runs = 1;
    l.last_fire = 700;
    try tt.expectEqual(@as(?Status, null), fold(&l, .{}, 710)); // the turn produced nothing: retry, with back-off
    try tt.expectEqual(@as(u32, 1), l.fails);
    l.runs = 2;
    try tt.expectEqual(@as(?Status, .done), fold(&l, .{ .answered = true }, 2000)); // it answered: the resume is spent
    // it is never revived or retuned, and its status offers only what applies
    l.status = .stopped;
    try tt.expect(!apply(&l, .go_on, 2100));
    try tt.expect(!apply(&l, .{ .every = 600 }, 2100));
    var sb: [1024]u8 = undefined;
    const st = statusText(&sb, l, 2100);
    try tt.expect(std.mem.indexOf(u8, st, "auto-loop resume") != null);
    try tt.expect(std.mem.indexOf(u8, st, "/loop resume") == null);
}

test "loop: the tick message carries the prompt behind a header, the previous tick, the stop condition and the signal format" {
    const gpa = tt.allocator;
    const first = tickMessage(gpa, .{ .prompt = "/goal is not parsed here", .every_s = 300, .max_runs = 4 }).?;
    defer gpa.free(first);
    try tt.expect(std.mem.startsWith(u8, first, "[loop tick 1 of 4] /goal is not parsed here")); // never a command at the head
    try tt.expect(std.mem.indexOf(u8, first, "every 5 min") != null);
    try tt.expect(std.mem.indexOf(u8, first, "first tick") != null);
    try tt.expect(std.mem.indexOf(u8, first, "LOOP: CHANGED | QUIET | DONE") != null);
    try tt.expect(std.mem.indexOf(u8, first, "STOP CONDITION") == null);
    const later = tickMessage(gpa, .{ .prompt = "run the tests", .until = "every test passes", .runs = 3, .last_signal = .quiet, .last_note = "12/14 pass" }).?;
    defer gpa.free(later);
    try tt.expect(std.mem.startsWith(u8, later, "[loop tick 4] run the tests"));
    try tt.expect(std.mem.indexOf(u8, later, "Previous tick: quiet - 12/14 pass") != null);
    try tt.expect(std.mem.indexOf(u8, later, "STOP CONDITION: every test passes") != null);
    try tt.expect(std.mem.indexOf(u8, later, "pace that follows") != null);
    const sick = tickMessage(gpa, .{ .prompt = "p q r", .runs = 2, .fails = 2 }).?;
    defer gpa.free(sick);
    try tt.expect(std.mem.indexOf(u8, sick, "previous 2 tick(s) ended without an answer") != null);
}

test "loop: the tick's answer is the newest assistant message since the fire, and an older one is no answer" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs =
        \\{"role":"user","content":"/loop 5m check","kind":"user","ts":100}
        \\{"role":"assistant","content":"Loop set.","kind":"veil","ts":100}
        \\{"role":"user","content":"[loop tick 1] check","kind":"user","ts":105}
        \\{"role":"assistant","content":"looked.\nLOOP: QUIET - nothing","kind":"assistant","ts":130}
        \\
    ;
    try tt.expectEqualStrings("looked.\nLOOP: QUIET - nothing", lastAnswer(a, msgs, 105).?);
    try tt.expect(lastAnswer(a, msgs, 200) == null); // fired at 200, nothing since
    try tt.expect(lastAnswer(a, "", 0) == null);
    try tt.expect(lastAnswer(a, "{\"role\":\"user\",\"content\":\"hi\",\"ts\":300}\n", 200) == null); // a user row is not an answer
}

test "loop: a loop round-trips through its file, the filename names the conversation, and the texts name the state" {
    const gpa = tt.allocator;
    const io = tt.io;
    const dir = "zig-loop-tmp";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var l = begin("conv-a", .{ .prompt = "check the deploy", .every_s = 300, .until = "it is live" }, 1000);
    l.api_key = "sk-kept-on-disk";
    try tt.expect(save(gpa, io, dir, l));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const back = load(arena.allocator(), io, dir, "conv-a").?;
    try tt.expectEqualStrings("conv-a", back.conv);
    try tt.expectEqualStrings("check the deploy", back.prompt);
    try tt.expectEqualStrings("it is live", back.until);
    try tt.expectEqual(@as(i64, 300), back.every_s);
    try tt.expectEqual(Status.active, back.status);
    try tt.expectEqualStrings("sk-kept-on-disk", back.api_key);
    try tt.expect(load(arena.allocator(), io, dir, "conv-b") == null);

    var b: [1600]u8 = undefined;
    const st = startText(&b, back);
    try tt.expect(std.mem.indexOf(u8, st, "about every 5 min") != null and std.mem.indexOf(u8, st, "for up to 7 d") != null and std.mem.indexOf(u8, st, "it is live") != null);
    try tt.expect(std.mem.indexOf(u8, st, "sk-kept") == null);
    const s = statusText(&b, back, 1000);
    try tt.expect(std.mem.indexOf(u8, s, "Loop (active, every 5 min): check the deploy") != null);
    try tt.expect(std.mem.indexOf(u8, s, "sk-kept") == null); // a key never reaches what the user reads
    try tt.expect(std.mem.indexOf(u8, s, "/loop stop ends it") != null);
    var done = back;
    done.status = .done;
    const ds = statusText(&b, done, 1000);
    try tt.expect(std.mem.indexOf(u8, ds, "/loop resume") == null and std.mem.indexOf(u8, ds, "A new /loop") != null); // never offer what apply refuses
    var stopped = back;
    stopped.status = .stopped;
    try tt.expect(std.mem.indexOf(u8, statusText(&b, stopped, 1000), "/loop resume continues it") != null);
    remove(io, dir, "conv-a");
    try tt.expect(load(arena.allocator(), io, dir, "conv-a") == null);
}
