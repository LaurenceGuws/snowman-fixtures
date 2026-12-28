//! Shared private independent Vulkan image producer IPC. No product protocol.
/// Exact maximum plane count of the private record.
pub const planes = 4;
/// Ordinary independent pixel fixture extent.
pub const side = 32;
/// Bound the exact advertised modifier inventory.
pub const modifier_limit = 4096;
/// Exact native-endian request over the private seqpacket connection.
pub const Request = extern struct {
    count: u32 = 0,
    linear: u32 = 0,
    pending: u32 = 0,
    matrix_width: u32 = 0,
    matrix_height: u32 = 0,
    matrix_format: u32 = 0,
    modifiers: [modifier_limit]u64 = @splat(0),
    pixels: [side * side]u32 = @splat(0),
};
/// Exported layout; the actual backing and optional sync_file accompany this record.
pub const Metadata = extern struct {
    modifier: u64 = 0,
    extent: u64 = 0,
    planes: u32 = 0,
    offsets: [planes]u32 = @splat(0),
    strides: [planes]u32 = @splat(0),
};
/// Independent premultiplied matrix colors cross 64-byte GOBs.
pub fn matrixColor(format: u32, index: usize) u32 {
    const opaque_colors = [_]u32{ 0xffe04020, 0xff2060c0, 0xff20b050, 0xffd09010 };
    const alpha = [_]u32{ 0x80402010, 0x40081030, 0xc0209060, 0xffc08020 };
    return if (format == 0x34325258) opaque_colors[index] else alpha[index];
}
/// Exact expected memory word, including AB24's swapped component order.
pub fn matrixPixel(format: u32, width: u32, x: u32) u32 {
    var i: u32 = 0;
    while (i < 3 and x >= (i + 1) * width / 4) : (i += 1) {}
    const pixel = matrixColor(format, i);
    return if (format == 0x34324241) (pixel & 0xff00ff00) | ((pixel & 255) << 16) | ((pixel >> 16) & 255) else pixel;
}
comptime {
    const std = @import("std");
    std.debug.assert(@sizeOf(Request) == 36888 and @sizeOf(Metadata) == 56);
}
