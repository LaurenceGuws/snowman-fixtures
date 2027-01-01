//! Shared synthetic actor receipt and SHM pixel encoding.
const std = @import("std");
const linux = std.os.linux;
const present = @import("wayland-present");

/// Actor identity and negotiated XDG versions shared by its receipts.
pub const Receipt = struct {
    actor: []const u8,
    xdg_version: u32 = 0,
    advertised_xdg_version: u32 = 0,
};

/// Read the actor receipt clock.
pub fn monotonicNs() u64 {
    return @import("debug").clock.now(.MONOTONIC) catch 0;
}

/// Write one complete bounded receipt.
pub fn writeLine(bytes: []const u8) void {
    var at: usize = 0;
    while (at < bytes.len) {
        const got = linux.write(1, bytes[at..].ptr, bytes.len - at);
        switch (std.posix.errno(got)) {
            .SUCCESS => {
                if (got == 0) return;
                at += got;
            },
            .INTR => continue,
            else => return,
        }
    }
}

/// Paint the actor's exact synthetic packed pixels.
pub fn fillBuffer(buffer: *present.BufferPool.Buffer, rgb: u32, transparent: bool) void {
    const width = buffer.width;
    const height = buffer.height;
    const memory = buffer.pixels();
    for (0..height) |y| {
        // zig-audit: acknowledge ptr_cast
        // reason: The SHM buffer contains packed 32-bit XRGB or ARGB pixels; alignment 1 is explicit.
        const row: []align(1) u32 = @ptrCast(memory[y * buffer.stride ..][0 .. width * 4]);
        if (transparent) {
            @memset(row[0 .. width / 2], 0);
            @memset(row[width / 2 ..], rgb | 0xff000000);
        } else @memset(row, rgb);
    }
}

/// Emit the stable four-value receipt envelope.
pub fn recordReceipt(identity: Receipt, event: []const u8, serial: u32, a: i64, b: i64, d: i64, e: i64) void {
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(
        &buf,
        "{{\"t_ns\":{d},\"actor\":\"{s}\",\"event\":\"{s}\",\"xdg_version\":{d},\"advertised_xdg_version\":{d},\"text_serial\":{d},\"a\":{d},\"b\":{d},\"d\":{d},\"e\":{d}}}\n",
        .{ monotonicNs(), identity.actor, event, identity.xdg_version, identity.advertised_xdg_version, serial, a, b, d, e },
        // zig-audit: acknowledge catch_unreachable
        // reason: Fixed numeric fields, bounded actor/event names and fixed payload tags fit this buffer.
    ) catch unreachable;
    writeLine(line);
}
