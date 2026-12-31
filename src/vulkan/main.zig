//! Independent Vulkan fixture modes. Each invocation owns one real driver client.
const std = @import("std");
const image = @import("image.zig");
const wsi = @import("wsi.zig");

/// Dispatch one independent actor with exact mode and argument validation.
pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    defer args.deinit();
    if (args.next() == null) return error.Arguments;
    const mode = args.next() orelse return error.Arguments;
    const pending = std.mem.eql(u8, mode, "image-pending");
    if (pending or std.mem.eql(u8, mode, "image")) {
        const node = args.next() orelse return error.Arguments;
        if (args.next() != null) return error.Arguments;
        return image.run(init, node, pending);
    }
    if (std.mem.eql(u8, mode, "wsi")) {
        // The red actor name is part of the existing WSI JSONL contract.
        const actor = args.next() orelse return error.Arguments;
        const node = args.next() orelse return error.Arguments;
        if (!std.mem.eql(u8, actor, "red") or args.next() != null) return error.Arguments;
        return wsi.run(init, node);
    }
    return error.Arguments;
}
