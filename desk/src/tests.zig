//! Test root for `zig build test` (desk). Zig only collects `test` blocks from files the test root
//! references, so every test-bearing desk file is listed here explicitly — tests in a file that is not
//! on this list never run.

test {
    // Registered EXPLICITLY even though theme.zig imports it: Zig collects tests only from imports it
    // ANALYZES, and nothing in a test build reaches theme's icon paths, so that import never pulls
    // assets in. Its tests were silently not running. Textual reachability is not collection.
    _ = @import("assets.zig");
    _ = @import("garrett.zig");
    _ = @import("catalog.zig");
    _ = @import("chat.zig");
    _ = @import("gitvc.zig");
    _ = @import("httpc.zig");
    _ = @import("llm.zig");
    _ = @import("log.zig");
    _ = @import("meshsync.zig"); // the desk's shared settings: what travels, how it is written, the take/give decision
    _ = @import("harness.zig"); // the web harness: status, queue, schedules and one job read from the server's replies
    _ = @import("tots.zig"); // the tot roster, event tail and scratchpad readers; the deploy body round-trip
    _ = @import("tray.zig"); // the tray chores' pure parts: the retry schedule, the exe-path compare, the REG_SZ/GUID readers
    _ = @import("main.zig"); // the pure helpers under the drawing: formatters + index wrap
    _ = @import("mdutil.zig");
    _ = @import("nap.zig"); // the non-alertable sleep, and the heartbeats behind the silent-worker lines
    _ = @import("netcli.zig");
    _ = @import("poller.zig"); // the server-reply parsers: user text can't imitate a field
    _ = @import("roles.zig"); // the prebuilt role catalog: roles.json parses, fits the send buffer, ids unique
    _ = @import("runner.zig"); // vtable dispatch fidelity: every verb reaches its own slot
    _ = @import("neuron.zig");
    _ = @import("scan.zig");
    _ = @import("secrets.zig");
    _ = @import("store.zig");
    _ = @import("term.zig"); // the micro-console's terminal model: parse, wrap, copy, prompt, PowerShell colours
    _ = @import("theme.zig");
    _ = @import("threads.zig"); // the desk twin of src/threads.zig: small Windows stack commit, deep stacks still grow, names
    _ = @import("watchdog.zig"); // the stall-detection timing rules, plus one real-thread, real-clock freeze and recovery
    _ = @import("updater.zig");
    _ = @import("distribution.zig");
    // Registered EXPLICITLY although httpc.zig imports it: its tests ran only because that import happened to
    // be analysed (the assets.zig lesson above). The twin of src/worker/wsock.zig; the loopback socket client.
    _ = @import("wsock.zig");
    // The twin of src/worker/bounded.zig (whole file, header included): the git, curl, neuron-db and veil runs above
    // ride it, and its real-shell tests prove the bound here too.
    _ = @import("bounded.zig");
}
