//! One native Wayland fixture process per explicit application mode.
const std = @import("std");
const desktop = @import("desktop.zig");
const perf = @import("perf.zig");

/// Dispatch exactly one synthetic native Wayland application.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.Usage;
    // Each application receives its mode as argv[0], preserving its own
    // argument, stdout/receipt and exit-status contract.
    if (std.mem.eql(u8, args[1], "desktop")) return desktop.run(init, args[1..]);
    if (std.mem.eql(u8, args[1], "perf")) return perf.run(init, args[1..]);
    return error.Usage;
}

test {
    std.testing.refAllDecls(desktop);
    std.testing.refAllDecls(perf);
}
