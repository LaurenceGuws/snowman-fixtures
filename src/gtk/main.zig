//! Independent GTK4 fixture modes. Every invocation owns one GTK application.
const std = @import("std");
const editor = @import("editor.zig");
const source = @import("source.zig");

/// Dispatch one GTK application with a mode-specific input.
pub fn main(init: std.process.Init) !u8 {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    defer args.deinit();
    if (args.next() == null) return error.Arguments;
    const mode = args.next() orelse return error.Arguments;
    const value = args.next() orelse return error.Arguments;
    if (args.next() != null) return error.Arguments;
    if (std.mem.eql(u8, mode, "ime")) {
        try editor.run(init, value);
        return 0;
    }
    if (!std.mem.eql(u8, mode, "cairo") and !std.mem.eql(u8, mode, "gl") and
        !std.mem.eql(u8, mode, "vulkan") and !std.mem.eql(u8, mode, "lock-trial"))
        return error.Arguments;
    const fd = try std.fmt.parseInt(c_int, value, 10);
    if (fd < 3) return error.Arguments;
    source.run(mode, fd) catch |err| {
        source.report("GTK producer failure: ");
        source.report(@errorName(err));
        source.report("\n");
        return 1;
    };
    return 0;
}
