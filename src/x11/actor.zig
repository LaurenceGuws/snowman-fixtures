//! The isolated simulator's real X11 actor. No compositor-only input path.
//! Commands manipulate X11 windows; observed button events come from Xlib.
const std = @import("std");
const c = @import("x11_abi");
const linux = std.os.linux;
const clipboard_fixture = @import("clipboard_bytes.zig");

var actor: []const u8 = "";
var disconnect_expected = false;

const Presentation = struct {
    width: i32 = 0,
    height: i32 = 0,
    fullscreen: bool = false,
};

/// Emit one bounded, typed observation for either real X11 actor mode.
pub fn receipt(event: []const u8, args: [4]i64, presentation: Presentation) !void {
    var time: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &time)) != .SUCCESS)
        return error.Clock;
    const ns = @as(u64, @intCast(time.sec)) * 1_000_000_000 +
        @as(u64, @intCast(time.nsec));
    var buffer: [512]u8 = undefined;
    const bytes = try std.fmt.bufPrint(
        &buffer,
        "{{\"actor\":\"{s}\",\"event\":\"{s}\",\"t_ns\":{d}," ++
            "\"a\":{d},\"b\":{d},\"d\":{d},\"e\":{d}," ++
            "\"width\":{d},\"height\":{d},\"fullscreen\":{}}}\n",
        .{
            actor,
            event,
            ns,
            args[0],
            args[1],
            args[2],
            args[3],
            presentation.width,
            presentation.height,
            presentation.fullscreen,
        },
    );
    var remaining = bytes;
    for (0..512) |_| {
        if (remaining.len == 0) return;
        const count = linux.write(1, remaining.ptr, remaining.len);
        switch (linux.errno(count)) {
            .SUCCESS => {
                if (count == 0) return error.NoProgress;
                remaining = remaining[count..];
            },
            .INTR => {},
            else => return error.ReceiptWrite,
        }
    }
    return error.ReceiptWrite;
}

// Xlib's I/O error callback must not return. Only a previously armed
// disconnection scenario can accept a real server disconnection.
fn on_disconnect(_: ?*c.Display) callconv(.c) c_int {
    if (disconnect_expected) {
        receipt("x11_disconnected", @splat(0), .{}) catch std.process.exit(8);
        std.process.exit(0);
    }
    std.process.exit(8);
}

const TargetsMode = enum { plain, rich, malformed, oversized, refused, hold, stall, incremental, legacy };
const PayloadMode = enum { direct, incremental, hold, refused };
const direct_bytes = 8195;
const incremental_bytes = 131079;
const stream_chunk = 8193;

const TargetsStream = struct {
    request: c.XSelectionRequestEvent,
    step: usize = 0,
};

const PayloadStream = struct {
    request: c.XSelectionRequestEvent,
    mode: PayloadMode,
    offset: usize = 0,
    end_sent: bool = false,
};

const ExportRead = struct {
    tag: i64,
    channel: usize,
    target_index: usize,
    target: c.Atom,
    selection: c.Atom,
    requestor: c.Window,
    property: c.Atom,
    length: usize,
    mode: u8,
    incremental: bool = false,
    offset: usize = 0,

    fn read(self: *ExportRead, display: *c.Display, incr: c.Atom, known: []const c.Atom, first: bool) !bool {
        var kind: c.Atom = 0;
        var format: c_int = 0;
        var count: c_ulong = 0;
        var remaining: c_ulong = 0;
        var data: [*c]u8 = null;
        if (c.XGetWindowProperty(display, self.requestor, self.property, 0, 16384, c.False, c.AnyPropertyType, &kind, &format, &count, &remaining, &data) != c.Success or remaining != 0)
            return error.ExportProperty;
        defer if (data != null) {
            // zig-audit: acknowledge discard
            // reason: Xlib owns its property allocation.
            _ = c.XFree(data);
        };
        if (first and kind == incr) {
            if (format != 32 or count != 1 or self.length <= 16384 or data == null) return error.ExportHeader;
            // zig-audit: acknowledge ptr_cast
            // reason: Xlib returns format-32 values as unsigned longs.
            // zig-audit: acknowledge align_cast
            // reason: Xlib allocates aligned property storage.
            const bound: *const c_ulong = @ptrCast(@alignCast(data));
            if (bound.* != 16385 or bound.* > self.length) return error.ExportLowerBound;
            self.incremental = true;
            if (self.mode == 1 or self.mode == 2) {
                try receipt("export_header", .{ self.tag, @intCast(self.channel), @intCast(bound.*), @intCast(self.requestor) }, .{});
                return false;
            }
        } else if (first and self.target_index <= 1) {
            if (format != 32 or count == 0 or data == null) return error.ExportMetadata;
            // zig-audit: acknowledge ptr_cast
            // reason: Format-32 Xlib property values are native unsigned longs.
            // zig-audit: acknowledge align_cast
            // reason: Xlib allocates aligned property storage.
            const atoms: [*]const c.Atom = @ptrCast(@alignCast(data));
            if (self.target_index == 0) {
                if (kind != c.XA_ATOM) return error.ExportTargets;
                if (self.mode >= 9) {
                    if (std.mem.indexOfScalar(c.Atom, atoms[0..count], known[2]) == null) return error.ExportTargets;
                } else {
                    if (count != known.len - 1) return error.ExportTargets;
                    for (known, 0..) |atom, index| {
                        if (index == 7) continue;
                        var seen: usize = 0;
                        for (atoms[0..count]) |value| seen += @intFromBool(value == atom);
                        if (seen != 1) return error.ExportTargets;
                    }
                }
                try receipt("export_targets", .{ self.tag, @intCast(self.channel), @intCast(count), @intCast(self.property) }, .{});
            } else {
                if (kind != c.XA_INTEGER or count != 1 or atoms[0] == 0) return error.ExportTimestamp;
                try receipt("export_timestamp", .{ self.tag, @intCast(self.channel), @intCast(atoms[0]), @intCast(self.property) }, .{});
            }
        } else {
            // TEXT chooses the actual UTF8_STRING encoding from the native bridge.
            const actual_type = if (self.target_index == 8) known[2] else self.target;
            if (kind != actual_type or format != 8 or (count > 0 and data == null) or self.offset + count > self.length)
                return error.ExportPayload;
            const text = self.target_index == 2 or self.target_index == 5 or self.target_index == 6 or self.target_index == 8;
            const clip: []const u8 = switch (self.mode) {
                9 => clipboard_fixture.first,
                10 => clipboard_fixture.second,
                11 => clipboard_fixture.replacement,
                12 => clipboard_fixture.x11_owned,
                else => "",
            };
            if (self.mode >= 9 and self.length != clip.len) return error.ExportLength;
            if (count != 0) {
                for (data[0..count], self.offset..) |byte, i| {
                    const expected: u8 = if (self.mode >= 9) clip[i] else if (text) @intCast(65 + i % 23) else @truncate(i *% 37 +% 13);
                    if (byte != expected) return error.ExportBytes;
                }
            }
            self.offset += count;
            if (!self.incremental or count == 0) {
                if (self.offset != self.length) return error.ExportLength;
                try receipt("export_done", .{ self.tag, @intCast(self.channel), @intCast(self.offset), @intCast(self.target_index) }, .{});
            }
        }
        if (c.XDeleteProperty(display, self.requestor, self.property) == 0 or c.XFlush(display) == 0) return error.ExportDelete;
        return !self.incremental or (kind != incr and count == 0);
    }
};

const MultipleRead = struct {
    tag: i64,
    channel: usize,
    requestor: c.Window,
    selection: c.Atom,
    property: c.Atom,
    kind: c.Atom,
    mode: u8,
    values: [66]c.Atom = @splat(0),
    count: usize = 0,
    answered: bool = false,
};

fn payloadBytes(bytes: []u8, offset: usize, text: bool) void {
    for (bytes, offset..) |*byte, i| {
        byte.* = if (text) @intCast(65 + i % 23) else @truncate(i *% 37 +% 13);
    }
}

fn payloadNotify(display: *c.Display, req: c.XSelectionRequestEvent, property: c.Atom) !void {
    var reply = std.mem.zeroes(c.XEvent);
    reply.xselection.type = c.SelectionNotify;
    reply.xselection.display = display;
    reply.xselection.requestor = req.requestor;
    reply.xselection.selection = req.selection;
    reply.xselection.target = req.target;
    reply.xselection.property = property;
    reply.xselection.time = req.time;
    if (c.XSendEvent(display, req.requestor, c.False, 0, &reply) == 0 or c.XFlush(display) == 0)
        return error.SelectionReply;
}

fn replyTargets(display: *c.Display, req: c.XSelectionRequestEvent, mode: TargetsMode, atoms: [8]c.Atom) !void {
    var reply = std.mem.zeroes(c.XEvent);
    reply.xselection.type = c.SelectionNotify;
    reply.xselection.display = display;
    reply.xselection.requestor = req.requestor;
    reply.xselection.selection = req.selection;
    reply.xselection.target = req.target;
    reply.xselection.property = if (mode == .refused) 0 else req.property;
    reply.xselection.time = req.time;
    switch (mode) {
        .plain, .rich, .oversized, .legacy => {
            var values: [257]c.Atom = @splat(atoms[0]);
            values[1] = atoms[1];
            values[2] = atoms[2];
            if (mode == .legacy) values[0] = atoms[7];
            const count: c_int = switch (mode) {
                .plain, .legacy => 1,
                .rich => 4, // includes duplicate UTF8_STRING
                .oversized => values.len,
                else => return error.TargetMode,
            };
            // zig-audit: acknowledge ptr_cast
            // reason: Xlib consumes native longs for format-32 properties.
            if (c.XChangeProperty(display, req.requestor, req.property, c.XA_ATOM, 32, c.PropModeReplace, @ptrCast(&values), count) == 0)
                return error.SelectionProperty;
        },
        .malformed => {
            if (c.XChangeProperty(display, req.requestor, req.property, c.XA_STRING, 8, c.PropModeReplace, "bad", 3) == 0)
                return error.SelectionProperty;
        },
        .refused => {},
        else => return error.TargetMode,
    }
    if (c.XSendEvent(display, req.requestor, c.False, 0, &reply) == 0 or c.XFlush(display) == 0)
        return error.SelectionReply;
}

fn supportingWindow(display: *c.Display, window: c.Window, check: c.Atom) !c.Window {
    var kind: c.Atom = 0;
    var format: c_int = 0;
    var items: c_ulong = 0;
    var remaining: c_ulong = 0;
    var data: [*c]u8 = null;
    if (c.XGetWindowProperty(display, window, check, 0, 1, c.False, c.XA_WINDOW, &kind, &format, &items, &remaining, &data) != c.Success) return error.WmIdentity;
    defer {
        // zig-audit: acknowledge discard
        // reason: Xlib owns the independently returned root property value.
        _ = c.XFree(data);
    }
    if (data == null or kind != c.XA_WINDOW or format != 32 or items != 1 or remaining != 0) return error.WmIdentity;
    // zig-audit: acknowledge ptr_cast
    // reason: Format-32 Xlib window properties store native unsigned longs.
    // zig-audit: acknowledge align_cast
    // reason: Xlib returns aligned allocation suitable for a native unsigned long.
    const xid: *const c_ulong = @ptrCast(@alignCast(data));
    return xid.*;
}

// Independently inspect the actual resource wire value and foreign owner.
fn dpiReceipt(display: *c.Display, root: c.Window, event: []const u8) !void {
    var kind: c.Atom = 0;
    var format: c_int = 0;
    var count: c_ulong = 0;
    var remaining: c_ulong = 0;
    var data: [*c]u8 = null;
    if (c.XGetWindowProperty(display, root, c.XA_RESOURCE_MANAGER, 0, 32, c.False, c.AnyPropertyType, &kind, &format, &count, &remaining, &data) != c.Success or remaining != 0)
        return error.DpiResource;
    defer if (data != null) {
        // zig-audit: acknowledge discard
        // reason: Xlib owns this checked property reply.
        _ = c.XFree(data);
    };
    const settings = c.XInternAtom(display, "_XSETTINGS_S0", c.False);
    const owner = c.XGetSelectionOwner(display, settings);
    const tag: i32 = if (kind == 0) 0 else if (format == 8 and kind == c.XA_STRING) blk: {
        const bytes = if (count == 0) "" else data[0..count];
        break :blk if (std.mem.eql(u8, bytes, "Xft.dpi:\t96\n")) 96 else if (std.mem.eql(u8, bytes, "Xft.dpi:\t144\n")) 144 else if (std.mem.eql(u8, bytes, "Xft.dpi: 111\n")) 111 else if (std.mem.eql(u8, bytes, "Other.option: keep\n")) -1 else if (bytes.len == 0) -2 else if (std.mem.eql(u8, bytes, "Xft.dpi: nonsense\n")) -3 else -4;
    } else -5;
    try receipt(event, .{ @intCast(kind), format, @intCast(count), @intCast(owner) }, .{ .width = tag });
}

fn dpiSeed(display: *c.Display, root: c.Window, window: c.Window, mode: []const u8) !void {
    const settings = c.XInternAtom(display, "_XSETTINGS_S0", c.False);
    const value: ?[]const u8 = if (std.mem.eql(u8, mode, "dpi-seed-prior")) "Xft.dpi: 111\n" else if (std.mem.eql(u8, mode, "dpi-seed-unrelated")) "Other.option: keep\n" else if (std.mem.eql(u8, mode, "dpi-seed-malformed")) "Xft.dpi: nonsense\n" else if (std.mem.eql(u8, mode, "dpi-seed-empty")) "" else null;
    if (value) |bytes| {
        if (c.XChangeProperty(display, root, c.XA_RESOURCE_MANAGER, c.XA_STRING, 8, c.PropModeReplace, bytes.ptr, @intCast(bytes.len)) == 0) return error.DpiResource;
    } else {
        if (c.XDeleteProperty(display, root, c.XA_RESOURCE_MANAGER) == 0) return error.DpiResource;
    }
    if (c.XSetSelectionOwner(display, settings, if (std.mem.eql(u8, mode, "dpi-seed-foreign")) window else 0, c.CurrentTime) == 0) return error.DpiSelection;
    try dpiReceipt(display, root, "x11_dpi_resource");
}

/// Run one real X11 actor under the isolated ordinary fixture.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if ((args.len != 2 and args.len != 3) or
        (!std.mem.eql(u8, args[1], "green") and !std.mem.eql(u8, args[1], "blue")))
        return error.InvalidActor;
    // Only the ordinary fixture's isolated PID namespace and discovered DISPLAY are
    // admitted by the fixture; never connect to an inherited desktop.
    if (linux.getppid() != 1) return error.InvalidActorProcess;
    var parent: [4096]u8 = undefined;
    const length = try std.Io.Dir.readLinkAbsolute(init.io, "/proc/1/exe", &parent);
    const parent_name = std.fs.path.basename(parent[0..length]);
    if (!std.mem.eql(u8, parent_name, "snow-committed-source-read")) return error.InvalidActorProcess;
    actor = args[1];
    const initial_fullscreen = args.len == 3 and std.mem.eql(u8, args[2], "fullscreen");
    const clipboard_mode = args.len == 3 and std.mem.eql(u8, args[2], "clipboard");
    if (args.len == 3 and !initial_fullscreen and !clipboard_mode) return error.InvalidActor;
    const display_name = init.environ_map.get("DISPLAY") orelse return error.DisplayMissing;
    if (display_name.len < 2 or display_name[0] != ':') return error.InvalidDisplay;
    for (display_name[1..]) |digit| {
        if (!std.ascii.isDigit(digit)) return error.InvalidDisplay;
    }
    if (clipboard_mode) return @import("clipboard_sdl.zig").run(init);
    const display = c.XOpenDisplay(null) orelse return error.DisplayConnect;
    // zig-audit: acknowledge discard
    // reason: The fixture owns its Xlib connection until ordinary or disconnection.
    defer _ = c.XCloseDisplay(display);
    // zig-audit: acknowledge discard
    // reason: Install our terminal callback; the previous Xlib handler is not reused.
    _ = c.XSetIOErrorHandler(on_disconnect);
    const root = c.XDefaultRootWindow(display);
    const window = c.XCreateSimpleWindow(display, root, 10, 10, 320, 240, 0, 0, 0x00ff00);
    if (window == 0) return error.WindowCreate;
    const title: [:0]const u8 = if (std.mem.eql(u8, actor, "green")) "green" else "blue";
    if (c.XStoreName(display, window, title.ptr) == 0) return error.WindowTitle;
    const class = c.XInternAtom(display, "WM_CLASS", c.False);
    const class_bytes = "snowman-x11-probe\x00SnowmanX11Probe\x00";
    if (c.XChangeProperty(
        display,
        window,
        class,
        c.XA_STRING,
        8,
        c.PropModeReplace,
        class_bytes.ptr,
        class_bytes.len,
    ) == 0) return error.WindowClass;
    const clipboard = c.XInternAtom(display, "CLIPBOARD", c.False);
    const manager_atom = c.XInternAtom(display, "CLIPBOARD_MANAGER", c.False);
    const save_targets = c.XInternAtom(display, "SAVE_TARGETS", c.False);
    const manager_property = c.XInternAtom(display, "SNOWMAN_MANAGER_PROBE", c.False);
    var manager_pending: ?bool = null;
    var nested_requestor: c.Window = 0;
    const targets = c.XInternAtom(display, "TARGETS", c.False);
    const utf8 = c.XInternAtom(display, "UTF8_STRING", c.False);
    const format_atoms = [8]c.Atom{
        utf8,                                                         c.XInternAtom(display, "image/png", c.False),     c.XInternAtom(display, "application/octet-stream", c.False),
        c.XInternAtom(display, "text/html", c.False),                 c.XInternAtom(display, "text/uri-list", c.False), c.XInternAtom(display, "application/x-snowman-wire;version=7", c.False),
        c.XInternAtom(display, "x-kde-passwordManagerHint", c.False), c.XInternAtom(display, "TEXT", c.False),
    };
    const incr = c.XInternAtom(display, "INCR", c.False);
    const multiple = c.XInternAtom(display, "MULTIPLE", c.False);
    const atom_pair = c.XInternAtom(display, "ATOM_PAIR", c.False);
    var multiple_read: ?MultipleRead = null;
    const dnd_selection = c.XInternAtom(display, "XdndSelection", c.False);
    const dnd_aware = c.XInternAtom(display, "XdndAware", c.False);
    const dnd_enter = c.XInternAtom(display, "XdndEnter", c.False);
    const dnd_position = c.XInternAtom(display, "XdndPosition", c.False);
    const dnd_status = c.XInternAtom(display, "XdndStatus", c.False);
    const dnd_leave = c.XInternAtom(display, "XdndLeave", c.False);
    const dnd_drop = c.XInternAtom(display, "XdndDrop", c.False);
    const dnd_finished = c.XInternAtom(display, "XdndFinished", c.False);
    const dnd_types = c.XInternAtom(display, "XdndTypeList", c.False);
    const dnd_copy = c.XInternAtom(display, "XdndActionCopy", c.False);
    const dnd_move = c.XInternAtom(display, "XdndActionMove", c.False);
    const dnd_private = c.XInternAtom(display, "XdndActionPrivate", c.False);
    var dnd_source: c.Window = 0;
    var dnd_version: u32 = 0;
    var dnd_previous: c.Window = 0;
    var dnd_action: c.Atom = 0;
    var dnd_drop_time: c.Time = 0;
    var dnd_position_time: u32 = 0;
    var incoming_proxy: c.Window = 0;
    var incoming_previous: c.Window = 0;
    var incoming_time: c.Time = 0;
    var held_press_time: c.Time = 0;
    const export_atoms = [_]c.Atom{ targets, c.XInternAtom(display, "TIMESTAMP", c.False), utf8, format_atoms[1], format_atoms[2], c.XInternAtom(display, "text/plain;charset=utf-8", c.False), c.XInternAtom(display, "text/plain", c.False), c.XInternAtom(display, "SNOWMAN_UNSUPPORTED_TARGET", c.False), format_atoms[7], format_atoms[3], format_atoms[4], format_atoms[5], format_atoms[6], multiple };
    const metadata_values = [_]c.Atom{ format_atoms[0], format_atoms[1], format_atoms[2], format_atoms[3], format_atoms[4], format_atoms[5], format_atoms[6], format_atoms[0], targets, export_atoms[1], multiple };
    var metadata_streams: [2]?TargetsStream = @splat(null);
    var export_reads: [8]?ExportRead = @splat(null);
    var payload_mode: PayloadMode = .direct;
    var streams: [8]?PayloadStream = @splat(null);
    var payload_requests: i64 = 0;
    var payload_complete: i64 = 0;
    var payload_aborted: i64 = 0;
    var payload_chunks: i32 = 0;
    var payload_acks: i32 = 0;
    var targets_mode: TargetsMode = .plain;
    var held_targets: ?c.XSelectionRequestEvent = null;
    var observed_requestors: [64]c.Window = @splat(0);
    var observed_count: usize = 0;
    var conversions: i64 = 0;
    const wm_protocols = c.XInternAtom(display, "WM_PROTOCOLS", c.False);
    var wm_delete = c.XInternAtom(display, "WM_DELETE_WINDOW", c.False);
    const wm_state = c.XInternAtom(display, "_NET_WM_STATE", c.False);
    var full_atom = c.XInternAtom(display, "_NET_WM_STATE_FULLSCREEN", c.False);
    if (initial_fullscreen) {
        if (c.XChangeProperty(
            display,
            window,
            wm_state,
            c.XA_ATOM,
            32,
            c.PropModeReplace,
            // zig-audit: acknowledge ptr_cast
            // reason: Xlib's format-32 property API expects atom storage as bytes.
            @ptrCast(&full_atom),
            1,
        ) == 0) return error.InitialFullscreen;
    }
    const mask = c.ExposureMask | c.StructureNotifyMask | c.ButtonPressMask | c.ButtonReleaseMask | c.KeyPressMask | c.KeyReleaseMask | c.PropertyChangeMask;
    var xi_opcode: c_int = 0;
    var raw_selected = false;
    if (c.XSelectInput(display, window, mask) == 0) return error.SelectInput;
    if (c.XMapWindow(display, window) == 0) return error.WindowMap;
    // zig-audit: acknowledge discard
    // reason: XSync orders X11 requests, not the compositor's Wayland frame.
    _ = c.XSync(display, c.False);
    try receipt("x11_mapped", @splat(0), .{});
    var menu: c.Window = 0;
    var submenu: c.Window = 0;
    var root_alive = true;
    var clipboard_requestor: c.Window = 0;
    var command: [64]u8 = undefined;
    var used: usize = 0;

    // Input and X11 events share one bounded event pump. The runner owns
    // the outer deadline and reaps this exact actor on infrastructure failure.
    while (true) {
        for (0..4096) |_| {
            if (c.XPending(display) == 0) break;
            var event: c.XEvent = undefined;
            // zig-audit: acknowledge discard
            // reason: XPending established that an XEvent is available.
            _ = c.XNextEvent(display, &event);
            switch (event.type) {
                c.Expose => {
                    const target = event.xexpose.window;
                    if ((root_alive and target == window) or (menu != 0 and target == menu) or
                        (submenu != 0 and target == submenu))
                    {
                        if (c.XClearWindow(display, target) == 0) return error.WindowPaint;
                        // zig-audit: acknowledge discard
                        // reason: Capture verifies the effect of the queued paint.
                        _ = c.XFlush(display);
                    }
                },
                c.GenericEvent => {
                    const cookie = &event.xcookie;
                    if (!raw_selected or cookie.extension != xi_opcode or
                        cookie.evtype != c.XI_RawMotion)
                        continue;
                    if (c.XGetEventData(display, cookie) == 0) return error.RawEventData;
                    defer c.XFreeEventData(display, cookie);
                    // zig-audit: acknowledge ptr_cast
                    // reason: The validated XI2 cookie contains XIRawEvent storage.
                    // zig-audit: acknowledge align_cast
                    // reason: Xlib allocates the decoded event with its declared alignment.
                    const raw: *const c.XIRawEvent = @ptrCast(@alignCast(cookie.data));
                    if (raw.valuators.mask_len < 0 or raw.valuators.mask_len > 8)
                        return error.RawValuatorLimit;
                    var values: [4]i64 = @splat(0);
                    var index: usize = 0;
                    for (0..@as(usize, @intCast(raw.valuators.mask_len)) * 8) |axis| {
                        if (raw.valuators.mask[axis / 8] &
                            (@as(u8, 1) << @as(u3, @intCast(axis % 8))) == 0)
                            continue;
                        if (axis >= 2 or raw.raw_values == null or
                            raw.valuators.values == null)
                            return error.RawValuatorAxis;
                        const delta = [2]f64{
                            raw.valuators.values[index], raw.raw_values[index],
                        };
                        for (delta, 0..) |value, pair| {
                            // The private input samples are integral and bounded.
                            if (!std.math.isFinite(value) or @trunc(value) != value or
                                @abs(value) > 8192)
                                return error.RawValuatorValue;
                            values[pair * 2 + axis] = @intFromFloat(value);
                        }
                        index += 1;
                    }
                    try receipt("x11_raw_motion", values, .{});
                },
                c.SelectionRequest => {
                    const req = event.xselectionrequest;
                    if (req.selection == manager_atom) {
                        if (req.owner != window or req.requestor != window or req.target != save_targets or req.property != manager_property or manager_pending != true)
                            return error.ManagerRequest;
                        // The external manager owns its own response. This
                        // synthetic marker is not a persistence claim.
                        if (c.XChangeProperty(display, req.requestor, req.property, c.XA_STRING, 8, c.PropModeReplace, "external", 8) == 0)
                            return error.ManagerProperty;
                        try payloadNotify(display, req, req.property);
                        try receipt("manager_external", .{ @intCast(req.owner), @intCast(req.requestor), @intCast(req.property), 0 }, .{});
                        continue;
                    }
                    if (req.owner != window or
                        (req.selection != clipboard and req.selection != c.XA_PRIMARY)) return error.UnexpectedSelection;
                    if (req.target != targets) {
                        if (std.mem.indexOfScalar(c.Atom, &format_atoms, req.target) == null or req.property == 0)
                            return error.UnexpectedSelection;
                        payload_requests += 1;
                        if (payload_mode == .refused) {
                            try payloadNotify(display, req, 0);
                            payload_aborted += 1;
                            continue;
                        }
                        const slot = for (&streams) |*entry| {
                            if (entry.* == null) break entry;
                        } else return error.StreamLimit;
                        slot.* = .{ .request = req, .mode = payload_mode };
                        if (c.XSelectInput(display, req.requestor, c.PropertyChangeMask | c.StructureNotifyMask) == 0)
                            return error.SelectInput;
                        switch (payload_mode) {
                            .hold => {
                                try receipt("payload_held", .{ @intCast(req.requestor), @intCast(req.target), @intCast(req.selection), payload_requests }, .{});
                                continue;
                            },
                            .direct => {
                                var bytes: [direct_bytes]u8 = undefined;
                                const actual_type = if (req.target == format_atoms[7]) utf8 else req.target;
                                payloadBytes(&bytes, 0, actual_type == utf8);
                                if (c.XChangeProperty(display, req.requestor, req.property, actual_type, 8, c.PropModeReplace, &bytes, bytes.len) == 0)
                                    return error.SelectionProperty;
                            },
                            .incremental => {
                                var lower_bound: c_ulong = incremental_bytes;
                                // zig-audit: acknowledge ptr_cast
                                // reason: Xlib expects native long storage for a format-32 INCR header.
                                if (c.XChangeProperty(display, req.requestor, req.property, incr, 32, c.PropModeReplace, @ptrCast(&lower_bound), 1) == 0)
                                    return error.SelectionProperty;
                            },
                            .refused => return error.PayloadMode,
                        }
                        try payloadNotify(display, req, req.property);
                        continue;
                    }
                    conversions += 1;
                    if (std.mem.indexOfScalar(c.Window, observed_requestors[0..observed_count], req.requestor) == null) {
                        if (observed_count == observed_requestors.len) return error.TargetRequestorInventory;
                        observed_requestors[observed_count] = req.requestor;
                        observed_count += 1;
                    }
                    switch (targets_mode) {
                        .hold, .stall => {
                            if (req.selection != clipboard or held_targets != null) return error.TargetHold;
                            if (targets_mode == .hold) held_targets = req;
                            try receipt(if (targets_mode == .hold) "targets_held" else "targets_stalled", .{ @intCast(req.requestor), @intCast(req.selection), @intCast(req.time), conversions }, .{});
                            targets_mode = .rich;
                        },
                        .incremental => {
                            const index: usize = if (req.selection == clipboard) 0 else 1;
                            if (metadata_streams[index] != null or c.XSelectInput(display, req.requestor, c.PropertyChangeMask | c.StructureNotifyMask) == 0) return error.TargetMode;
                            metadata_streams[index] = .{ .request = req };
                            var bound: c_ulong = metadata_values.len * 4;
                            // zig-audit: acknowledge ptr_cast
                            // reason: The format-32 INCR header uses native unsigned long storage.
                            if (c.XChangeProperty(display, req.requestor, req.property, incr, 32, c.PropModeReplace, @ptrCast(&bound), 1) == 0) return error.SelectionProperty;
                            try payloadNotify(display, req, req.property);
                        },
                        else => try replyTargets(display, req, targets_mode, format_atoms),
                    }
                },
                c.ClientMessage => {
                    const message = event.xclient;
                    if (message.message_type == wm_protocols and message.data.l[0] == wm_delete) {
                        if (!root_alive or message.window != window or message.format != 32 or message.data.l[1] != c.CurrentTime) return error.DeleteWindowMessage;
                        if (c.XDestroyWindow(display, window) == 0 or c.XFlush(display) == 0) return error.WindowDestroy;
                        root_alive = false;
                        try receipt("x11_close_request", .{ @intCast(window), 0, 0, 0 }, .{});
                        continue;
                    }
                    if (message.message_type == dnd_status) {
                        if (incoming_proxy == 0 or message.window != window or message.format != 32 or message.data.l[0] != incoming_proxy or
                            message.data.l[1] != 2 or message.data.l[2] != 0 or message.data.l[3] != 0 or message.data.l[4] != 0) return error.IncomingStatus;
                        try receipt("incoming_status", .{ @intCast(incoming_proxy), 0, 2, 0 }, .{});
                        continue;
                    }
                    if ((message.message_type != dnd_enter and message.message_type != dnd_position and message.message_type != dnd_leave and message.message_type != dnd_drop)) continue;
                    if (message.window != window or message.format != 32) return error.DndMessage;
                    const values = message.data.l;
                    const source: c.Window = @intCast(values[0]);
                    if (message.message_type == dnd_enter) {
                        const version: u32 = @intCast(values[1] >> 24);
                        if (dnd_source != 0 or source == 0 or source == dnd_previous or c.XGetSelectionOwner(display, dnd_selection) != source or version < 3 or version > 5 or values[1] & 0xffffff != 1)
                            return error.DndEnter;
                        var kind: c.Atom = 0;
                        var format: c_int = 0;
                        var items: c_ulong = 0;
                        var remaining: c_ulong = 0;
                        var data: [*c]u8 = null;
                        if (c.XGetWindowProperty(display, source, dnd_types, 0, 4, c.False, c.AnyPropertyType, &kind, &format, &items, &remaining, &data) != c.Success or
                            kind != c.XA_ATOM or format != 32 or items != 4 or remaining != 0 or data == null) return error.DndTypes;
                        defer {
                            // zig-audit: acknowledge discard
                            // reason: Xlib owns the returned atom list.
                            _ = c.XFree(data);
                        }
                        // zig-audit: acknowledge ptr_cast
                        // reason: Format-32 Xlib property storage uses native longs.
                        // zig-audit: acknowledge align_cast
                        // reason: Xlib allocates suitably aligned storage.
                        const offered: *const [4]c.Atom = @ptrCast(@alignCast(data));
                        const expected = [4]c.Atom{ format_atoms[2], format_atoms[1], format_atoms[3], format_atoms[4] };
                        if (!std.meta.eql(offered.*, expected)) return error.DndTypes;
                        dnd_source = source;
                        dnd_version = version;
                        try receipt("dnd_enter", .{ @intCast(source), @intCast(window), version, 4 }, .{});
                    } else if (message.message_type == dnd_position) {
                        if (source == 0 or source != dnd_source or values[3] == 0 or values[4] != dnd_copy) return error.DndPosition;
                        dnd_action = @intCast(values[4]);
                        dnd_position_time = @truncate(@as(c_ulong, @bitCast(values[3])));
                        const root_point: u32 = @truncate(@as(c_ulong, @bitCast(values[2])));
                        try receipt("dnd_position", .{ @as(i16, @bitCast(@as(u16, @truncate(root_point >> 16)))), @as(i16, @bitCast(@as(u16, @truncate(root_point)))), values[3], @intCast(dnd_action) }, .{});
                    } else if (message.message_type == dnd_drop) {
                        if (source == 0 or source != dnd_source or dnd_drop_time != 0 or dnd_action == 0 or
                            values[1] != 0 or values[2] == 0 or values[3] != 0 or values[4] != 0 or
                            c.XGetSelectionOwner(display, dnd_selection) != source) return error.DndDrop;
                        const timestamp: u32 = @truncate(@as(c_ulong, @bitCast(values[2])));
                        if (@as(i32, @bitCast(timestamp -% dnd_position_time)) < 0) return error.DndDropTime;
                        dnd_drop_time = timestamp;
                        try receipt("dnd_drop", .{ @intCast(source), @intCast(window), @intCast(timestamp), @intCast(dnd_action) }, .{});
                    } else {
                        if (source == 0 or source != dnd_source or dnd_drop_time != 0) return error.DndLeave;
                        dnd_previous = dnd_source;
                        dnd_source = 0;
                        dnd_action = 0;
                        try receipt("dnd_leave", .{ @intCast(source), @intCast(window), 0, 0 }, .{});
                    }
                },
                c.SelectionNotify => {
                    const notice = event.xselection;
                    if (notice.selection == manager_atom) {
                        const external = manager_pending orelse return error.ManagerUnexpected;
                        if (notice.requestor != window or notice.target != save_targets or notice.property != (if (external) manager_property else 0))
                            return error.ManagerNotify;
                        var kind: c.Atom = 0;
                        var format: c_int = 0;
                        var items: c_ulong = 0;
                        var remaining: c_ulong = 0;
                        var data: [*c]u8 = null;
                        if (c.XGetWindowProperty(display, window, manager_property, 0, 16, c.True, c.AnyPropertyType, &kind, &format, &items, &remaining, &data) != c.Success or remaining != 0)
                            return error.ManagerProperty;
                        defer if (data != null) {
                            // zig-audit: acknowledge discard
                            // reason: Xlib owns the returned property allocation.
                            _ = c.XFree(data);
                        };
                        if (external) {
                            if (kind != c.XA_STRING or format != 8 or items != 8 or data == null or !std.mem.eql(u8, data[0..8], "external"))
                                return error.ManagerProperty;
                        } else if (kind != 0 or format != 0 or items != 0) return error.ManagerFalseSave;
                        manager_pending = null;
                        try receipt("manager_answer", .{ @intFromBool(external), @intCast(notice.property), @intCast(items), 0 }, .{});
                        continue;
                    }
                    if (multiple_read) |*batch| {
                        if (notice.requestor == batch.requestor and notice.selection == batch.selection) {
                            // One aggregate notification, never individual
                            // SelectionNotify events for the constituent pairs.
                            if (notice.target != multiple or batch.answered) return error.MultipleNotify;
                            batch.answered = true;
                            const success = batch.mode == 0 or batch.mode == 5 or batch.mode == 7;
                            if (!success) {
                                if (notice.property != 0) return error.MultipleRefusal;
                                try receipt("multiple_refused", .{ batch.tag, @intCast(batch.channel), batch.mode, 0 }, .{});
                                continue;
                            }
                            if (notice.property != batch.property) return error.MultipleNotify;
                            var kind: c.Atom = 0;
                            var format: c_int = 0;
                            var items: c_ulong = 0;
                            var remaining: c_ulong = 0;
                            var data: [*c]u8 = null;
                            if (c.XGetWindowProperty(display, batch.requestor, batch.property, 0, 66, c.False, c.AnyPropertyType, &kind, &format, &items, &remaining, &data) != c.Success or
                                kind != batch.kind or format != 32 or remaining != 0 or items != batch.count or (items > 0 and data == null))
                                return error.MultipleProperty;
                            defer if (data != null) {
                                // zig-audit: acknowledge discard
                                // reason: Xlib owns the returned atom-pair array.
                                _ = c.XFree(data);
                            };
                            // zig-audit: acknowledge ptr_cast
                            // reason: The validated format-32 array uses Xlib native longs.
                            // zig-audit: acknowledge align_cast
                            // reason: Xlib allocates suitably aligned property storage.
                            const pairs: []const c.Atom = if (items == 0) &.{} else @as([*]const c.Atom, @ptrCast(@alignCast(data)))[0..items];
                            const successes: u32 = if (batch.mode == 0) 0b1111011 else if (batch.mode == 5) 3 else 0;
                            for (0..batch.count / 2) |pair| {
                                const accepted = successes & (@as(u32, 1) << @as(u5, @intCast(pair))) != 0;
                                if (pairs[2 * pair] != batch.values[2 * pair] or
                                    pairs[2 * pair + 1] != if (accepted) batch.values[2 * pair + 1] else 0)
                                    return error.MultiplePairResult;
                            }
                            try receipt("multiple_answer", .{ batch.tag, @intCast(batch.channel), @intCast(batch.count / 2), @popCount(successes) }, .{});
                            for (0..batch.count / 2) |pair| {
                                if (pairs[2 * pair + 1] == 0) continue;
                                const target_index = std.mem.indexOfScalar(c.Atom, &export_atoms, pairs[2 * pair]) orelse return error.MultipleTarget;
                                const payload_length: usize = switch (target_index) {
                                    0, 1 => 0,
                                    2 => 8195,
                                    4, 11 => 131079,
                                    3 => 43,
                                    else => return error.MultipleTarget,
                                };
                                const slot = for (&export_reads) |*entry| {
                                    if (entry.* == null) break entry;
                                } else return error.ExportReadCapacity;
                                slot.* = .{
                                    .tag = batch.tag + @as(i64, @intCast(pair + 1)),
                                    .channel = batch.channel,
                                    .target_index = target_index,
                                    .target = pairs[2 * pair],
                                    .selection = batch.selection,
                                    .requestor = batch.requestor,
                                    .property = pairs[2 * pair + 1],
                                    .length = payload_length,
                                    .mode = if (payload_length > 16384) 1 else 0,
                                };
                                if (try slot.*.?.read(display, incr, &export_atoms, true)) slot.* = null;
                            }
                            // This actor retains the list until all its
                            // independent incremental reads have finished.
                            continue;
                        }
                    }
                    for (&export_reads) |*slot| {
                        const read = if (slot.*) |*entry| entry else continue;
                        if (notice.requestor != read.requestor or notice.selection != read.selection or notice.target != read.target) continue;
                        if (notice.property != 0 and notice.property != read.property) continue;
                        // An already announced INCR read cannot be the
                        // request that this SelectionNotify is answering.
                        if (read.incremental) {
                            if (notice.property == read.property) return error.DuplicateExportNotify;
                            continue;
                        }
                        if (notice.property == 0) {
                            if (read.mode != 3) return error.UnexpectedExportRefusal;
                            try receipt("export_refused", .{ read.tag, @intCast(read.channel), @intCast(read.target_index), 0 }, .{});
                            slot.* = null;
                        } else {
                            if (notice.property != read.property or read.mode == 3) return error.ExportNotify;
                            if (try read.read(display, incr, &export_atoms, true)) slot.* = null;
                        }
                        break;
                    }
                },
                c.PropertyNotify => {
                    const property = event.xproperty;
                    if (property.state == c.PropertyNewValue) {
                        for (&export_reads) |*slot| {
                            const read = if (slot.*) |*entry| entry else continue;
                            if (!read.incremental or read.mode == 1 or read.mode == 2 or read.requestor != property.window or read.property != property.atom) continue;
                            if (try read.read(display, incr, &export_atoms, false)) slot.* = null;
                            break;
                        }
                    }
                    if (property.state != c.PropertyDelete) continue;
                    for (&metadata_streams) |*slot| {
                        const stream = if (slot.*) |*entry| entry else continue;
                        const req = stream.request;
                        if (req.requestor != property.window or req.property != property.atom) continue;
                        const values = switch (stream.step) {
                            0 => metadata_values[0..5],
                            1 => metadata_values[5..],
                            2 => metadata_values[0..0],
                            3 => {
                                try receipt("targets_incr_done", .{ @intCast(req.requestor), @intCast(req.selection), metadata_values.len, 4 }, .{});
                                slot.* = null;
                                break;
                            },
                            else => return error.TargetMode,
                        };
                        // zig-audit: acknowledge ptr_cast
                        // reason: Xlib format-32 payloads use native unsigned long arrays.
                        if (c.XChangeProperty(display, req.requestor, req.property, c.XA_ATOM, 32, c.PropModeReplace, @ptrCast(values.ptr), @intCast(values.len)) == 0 or c.XFlush(display) == 0)
                            return error.SelectionProperty;
                        stream.step += 1;
                        break;
                    }
                    for (&streams) |*slot| {
                        const stream = if (slot.*) |*value| value else continue;
                        const req = stream.request;
                        if (property.window != req.requestor or property.atom != req.property) continue;
                        payload_acks += 1;
                        if (stream.mode == .hold) return error.UnexpectedPayloadAck;
                        if (stream.mode == .direct or stream.end_sent) {
                            payload_complete += 1;
                            slot.* = null;
                        } else if (stream.offset < incremental_bytes) {
                            var bytes: [stream_chunk]u8 = undefined;
                            const count = @min(bytes.len, incremental_bytes - stream.offset);
                            const actual_type = if (req.target == format_atoms[7]) utf8 else req.target;
                            payloadBytes(bytes[0..count], stream.offset, actual_type == utf8);
                            if (c.XChangeProperty(display, req.requestor, req.property, actual_type, 8, c.PropModeReplace, &bytes, @intCast(count)) == 0)
                                return error.SelectionProperty;
                            stream.offset += count;
                            payload_chunks += 1;
                        } else {
                            const actual_type = if (req.target == format_atoms[7]) utf8 else req.target;
                            if (c.XChangeProperty(display, req.requestor, req.property, actual_type, 8, c.PropModeReplace, null, 0) == 0)
                                return error.SelectionProperty;
                            stream.end_sent = true;
                        }
                        if (c.XFlush(display) == 0) return error.SelectionReply;
                        break;
                    }
                },
                c.DestroyNotify => {
                    for (&metadata_streams) |*slot| {
                        if (slot.*) |stream| {
                            if (stream.request.requestor == event.xdestroywindow.window) slot.* = null;
                        }
                    }
                    for (&streams) |*slot| {
                        if (slot.*) |stream| {
                            if (stream.request.requestor != event.xdestroywindow.window) continue;
                            slot.* = null;
                            payload_aborted += 1;
                        }
                    }
                },
                c.KeyPress, c.KeyRelease => {
                    try receipt(
                        if (event.type == c.KeyPress) "x11_key_down" else "x11_key_up",
                        .{ event.xkey.keycode, 0, 0, 0 },
                        .{},
                    );
                },
                c.ButtonPress, c.ButtonRelease => {
                    const button = event.xbutton;
                    if (button.window == window and button.button == 1) {
                        held_press_time = if (event.type == c.ButtonPress) button.time else 0;
                    }
                    const target: i64 = if (button.window == window)
                        0
                    else if (menu != 0 and button.window == menu)
                        1
                    else if (submenu != 0 and button.window == submenu)
                        2
                    else
                        return error.UnknownButtonTarget;
                    try receipt(
                        if (event.type == c.ButtonPress) "x11_press" else "x11_release",
                        .{ button.button, button.x, button.y, target },
                        .{},
                    );
                },
                else => {},
            }
        }
        var fds = [_]linux.pollfd{
            .{ .fd = c.XConnectionNumber(display), .events = linux.POLL.IN },
            .{ .fd = 0, .events = linux.POLL.IN },
        };
        switch (linux.errno(linux.poll(&fds, fds.len, 100))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.Poll,
        }
        // Force Xlib to observe the disconnection even without queued events.
        if (fds[0].revents & (linux.POLL.HUP | linux.POLL.ERR) != 0) {
            // zig-audit: acknowledge discard
            // reason: On a broken connection XSync invokes the terminal Xlib callback.
            _ = c.XSync(display, c.False);
            return error.DisconnectNotObserved;
        }
        if (fds[1].revents & (linux.POLL.IN | linux.POLL.HUP) == 0) continue;
        var byte: [1]u8 = undefined;
        const count = linux.read(0, &byte, 1);
        switch (linux.errno(count)) {
            .SUCCESS => if (count == 0) return error.UnrequestedActorExit,
            .INTR => continue,
            else => return error.CommandRead,
        }
        if (byte[0] != '\n') {
            if (used == command.len) return error.CommandTooLong;
            command[used] = byte[0];
            used += 1;
            continue;
        }
        const input = command[0..used];
        used = 0;
        if (std.mem.eql(u8, input, "dpi-resource")) {
            try dpiReceipt(display, root, "x11_dpi_resource");
            continue;
        }
        if (std.mem.startsWith(u8, input, "dpi-seed-")) {
            try dpiSeed(display, root, window, input);
            continue;
        }
        if (std.mem.eql(u8, input, "wm-name")) {
            // Independently follow the EWMH root support pointer and verify
            // the supporting window refers to itself and has the actual name.
            const check = c.XInternAtom(display, "_NET_SUPPORTING_WM_CHECK", c.False);
            const name = c.XInternAtom(display, "_NET_WM_NAME", c.False);
            const supporting = try supportingWindow(display, root, check);
            const self_check = try supportingWindow(display, supporting, check);
            if (supporting == root or supporting == 0 or self_check != supporting) return error.WmIdentity;
            var kind: c.Atom = 0;
            var format: c_int = 0;
            var items: c_ulong = 0;
            var remaining: c_ulong = 0;
            var data: [*c]u8 = null;
            if (c.XGetWindowProperty(display, supporting, name, 0, 2, c.False, utf8, &kind, &format, &items, &remaining, &data) != c.Success) return error.WmIdentity;
            defer {
                // zig-audit: acknowledge discard
                // reason: Xlib owns the independently queried property bytes.
                _ = c.XFree(data);
            }
            if (data == null or kind != utf8 or format != 8 or items != 7 or remaining != 0 or !std.mem.eql(u8, data[0..7], "Snowman")) return error.WmIdentity;
            try receipt("x11_wm_name", .{ @intCast(supporting), @intCast(items), @intCast(self_check), 1 }, .{});
            continue;
        }
        if (std.mem.eql(u8, input, "density-outputs")) {
            const resources = c.XRRGetScreenResourcesCurrent(display, root) orelse return error.RandrResources;
            defer c.XRRFreeScreenResources(resources);
            var attributes: c.XWindowAttributes = undefined;
            if (c.XGetWindowAttributes(display, root, &attributes) == 0) return error.WindowAttributes;
            try receipt("x11_root", .{ resources[0].noutput, 0, 0, 0 }, .{ .width = attributes.width, .height = attributes.height });
            for (0..@intCast(resources[0].noutput)) |i| {
                const output = c.XRRGetOutputInfo(display, resources, resources[0].outputs[i]) orelse return error.RandrOutput;
                defer c.XRRFreeOutputInfo(output);
                if (output[0].crtc == 0) return error.RandrCrtc;
                const crtc = c.XRRGetCrtcInfo(display, resources, output[0].crtc) orelse return error.RandrCrtc;
                defer c.XRRFreeCrtcInfo(crtc);
                try receipt("x11_output", .{ crtc[0].x, crtc[0].y, 0, 0 }, .{
                    .width = @intCast(crtc[0].width),
                    .height = @intCast(crtc[0].height),
                });
            }
            continue;
        }
        if (std.mem.eql(u8, input, "density-root-cursor") or std.mem.eql(u8, input, "density-cursor-observe")) {
            if (std.mem.eql(u8, input, "density-root-cursor")) {
                if (c.XUndefineCursor(display, window) == 0 or c.XSync(display, c.False) == 0) return error.CursorInheritance;
            }
            const image = c.XFixesGetCursorImage(display) orelse return error.CursorObservation;
            defer {
                // zig-audit: acknowledge discard
                // reason: Free the exact independently returned XFixes image.
                _ = c.XFree(image);
            }
            if (image[0].width == 0 or image[0].height == 0 or image[0].width > 256 or image[0].height > 256) return error.CursorObservation;
            var hash: u64 = 1469598103934665603;
            for (0..@as(usize, image[0].width) * image[0].height) |i| {
                const pixel: u32 = @truncate(image[0].pixels[i]);
                hash = (hash ^ pixel) *% 1099511628211;
            }
            try receipt("x11_root_cursor", .{ image[0].xhot, image[0].yhot, @bitCast(hash), 0 }, .{ .width = image[0].width, .height = image[0].height });
            continue;
        }
        if (std.mem.startsWith(u8, input, "density-theme-")) {
            // Independent real Xcursor/XRender resources. The compositor
            // loads its test theme separately; XFixes observes the source.
            const shape = std.meta.stringToEnum(enum { text, move, wait, ambiguous }, input["density-theme-".len..]) orelse return error.CursorShape;
            const frame_count: c_int = if (shape == .wait) 2 else 1;
            const images = c.XcursorImagesCreate(frame_count) orelse return error.CursorImages;
            defer c.XcursorImagesDestroy(images);
            images[0].nimage = 0;
            for (0..@as(usize, @intCast(frame_count))) |frame| {
                const image = c.XcursorImageCreate(12, 12) orelse return error.CursorImage;
                images[0].images[frame] = image;
                images[0].nimage += 1;
                image[0].xhot = switch (shape) {
                    .text => 3,
                    .move => 5,
                    .wait => if (frame == 0) 1 else 7,
                    .ambiguous => 6,
                };
                image[0].yhot = 2;
                image[0].delay = if (frame_count == 1) 0 else if (frame == 0) 500 else 2000;
                const color: u32 = switch (shape) {
                    .text => 0xff00ffff,
                    .move => 0xff44aa33,
                    .wait => if (frame == 0) 0xffffff00 else 0xffcc4488,
                    .ambiguous => 0xff6a19bb,
                };
                for (0..144) |pixel| {
                    image[0].pixels[pixel] = if (pixel % 12 == 0) 0 else if (pixel % 12 == 1) 0x80000000 | ((color & 0x00fefefe) >> 1) else color;
                }
            }
            const cursor = c.XcursorImagesLoadCursor(display, images);
            if (cursor == 0 or c.XDefineCursor(display, window, cursor) == 0) return error.CursorCreate;
            if (c.XFreeCursor(display, cursor) == 0 or c.XSync(display, c.False) == 0) return error.CursorRetire;
            try receipt("x11_cursor", @splat(0), .{ .width = 12, .height = 12 });
            continue;
        }
        if (std.mem.eql(u8, input, "density-cursor") or std.mem.eql(u8, input, "density-cursor-same-hotspot") or std.mem.eql(u8, input, "density-cursor-transparent")) {
            const transparent = std.mem.eql(u8, input, "density-cursor-transparent");
            const same_hotspot = transparent or std.mem.eql(u8, input, "density-cursor-same-hotspot");
            // An actual X cursor resource, with known opaque pixels and
            // a noncentral hotspot. XWayland owns its wl_surface and
            // set_cursor requests; the test never fabricates either.
            const bits: [24]u8 = @splat(if (transparent) 0 else 0xff);
            const bitmap = c.XCreateBitmapFromData(display, window, &bits, 12, 12);
            if (bitmap == 0) return error.CursorBitmap;
            var foreground: c.XColor = .{ .red = 65535, .green = 0, .blue = 65535, .flags = c.DoRed | c.DoGreen | c.DoBlue, .pixel = 0, .pad = 0 };
            var background = foreground;
            const cursor = c.XCreatePixmapCursor(display, bitmap, bitmap, &foreground, &background, if (same_hotspot) 1 else 3, if (same_hotspot) 2 else 6);
            if (cursor == 0 or c.XDefineCursor(display, window, cursor) == 0) return error.CursorCreate;
            if (c.XFreeCursor(display, cursor) == 0 or c.XFreePixmap(display, bitmap) == 0 or c.XSync(display, c.False) == 0) return error.CursorRetire;
            try receipt("x11_cursor", @splat(0), .{ .width = 12, .height = 12 });
            continue;
        }
        if (std.mem.startsWith(u8, input, "manager-")) {
            if (std.mem.eql(u8, input, "manager-claim") or std.mem.eql(u8, input, "manager-release")) {
                const owner = if (std.mem.eql(u8, input, "manager-claim")) window else 0;
                if (c.XSetSelectionOwner(display, manager_atom, owner, c.CurrentTime) == 0) return error.ManagerClaim;
            } else if (std.mem.eql(u8, input, "manager-save")) {
                if (manager_pending != null) return error.ManagerPending;
                manager_pending = c.XGetSelectionOwner(display, manager_atom) == window;
                if (c.XConvertSelection(display, manager_atom, save_targets, manager_property, window, c.CurrentTime) == 0 or c.XFlush(display) == 0)
                    return error.ManagerConvert;
                try receipt("manager_started", .{ @intFromBool(manager_pending.?), 0, 0, 0 }, .{});
                continue;
            } else if (!std.mem.eql(u8, input, "manager-query")) return error.ManagerCommand;
            try receipt("manager_owner", .{ @intCast(c.XGetSelectionOwner(display, manager_atom)), @intCast(c.XGetSelectionOwner(display, clipboard)), @intCast(c.XGetSelectionOwner(display, c.XA_PRIMARY)), @intCast(window) }, .{});
            continue;
        }
        if (std.mem.startsWith(u8, input, "nested-")) {
            if (std.mem.eql(u8, input, "nested-create")) {
                if (nested_requestor != 0) return error.NestedExists;
                nested_requestor = c.XCreateSimpleWindow(display, window, 0, 0, 1, 1, 0, 0, 0);
                if (nested_requestor == 0 or c.XSelectInput(display, nested_requestor, c.PropertyChangeMask | c.StructureNotifyMask) == 0) return error.NestedCreate;
                // XGetWindowAttributes orders creation on the independent connection.
                var attrs: c.XWindowAttributes = undefined;
                if (c.XGetWindowAttributes(display, nested_requestor, &attrs) == 0) return error.NestedCreate;
                try receipt("nested_created", .{ @intCast(nested_requestor), @intCast(window), 0, 0 }, .{});
            } else if (std.mem.eql(u8, input, "nested-mask")) {
                // Read the other client's mask with our own selection
                // temporarily disabled, then restore our exact mask.
                var attrs: c.XWindowAttributes = undefined;
                if (nested_requestor == 0 or c.XGetWindowAttributes(display, nested_requestor, &attrs) == 0) return error.NestedMask;
                const prior = attrs.your_event_mask;
                if (c.XSelectInput(display, nested_requestor, 0) == 0 or c.XGetWindowAttributes(display, nested_requestor, &attrs) == 0) return error.NestedMask;
                const others = attrs.all_event_masks;
                if (c.XSelectInput(display, nested_requestor, prior) == 0 or c.XFlush(display) == 0) return error.NestedMask;
                try receipt("nested_mask", .{ @intCast(nested_requestor), others, prior, 0 }, .{});
            } else if (std.mem.eql(u8, input, "nested-retire")) {
                if (nested_requestor == 0 or c.XDestroyWindow(display, nested_requestor) == 0 or c.XFlush(display) == 0) return error.NestedDestroy;
                try receipt("nested_retired", .{ @intCast(nested_requestor), 0, 0, 0 }, .{});
                nested_requestor = 0;
            } else return error.NestedCommand;
            continue;
        }
        if (std.mem.startsWith(u8, input, "incoming-")) {
            if (std.mem.eql(u8, input, "incoming-claim") or std.mem.eql(u8, input, "incoming-stale")) {
                const stale = std.mem.eql(u8, input, "incoming-stale");
                if (!stale and held_press_time == 0) return error.IncomingPress;
                incoming_time = if (stale) c.CurrentTime else held_press_time;
                if (c.XSetSelectionOwner(display, dnd_selection, window, incoming_time) == 0 or c.XGetSelectionOwner(display, dnd_selection) != window) return error.IncomingClaim;
                try receipt("incoming_claim", .{ @intCast(window), @intCast(incoming_time), @intFromBool(stale), 0 }, .{});
            } else if (std.mem.eql(u8, input, "incoming-clear")) {
                if (c.XSetSelectionOwner(display, dnd_selection, 0, c.CurrentTime) == 0 or c.XGetSelectionOwner(display, dnd_selection) != 0) return error.IncomingClaim;
                incoming_time = 0;
                try receipt("incoming_clear", .{ 0, 0, 0, 0 }, .{});
            } else if (std.mem.eql(u8, input, "incoming-find")) {
                var root_return: c.Window = 0;
                var child_window: c.Window = 0;
                var rx: c_int = 0;
                var ry: c_int = 0;
                var wx: c_int = 0;
                var wy: c_int = 0;
                var pointer_mask: c_uint = 0;
                if (c.XQueryPointer(display, root, &root_return, &child_window, &rx, &ry, &wx, &wy, &pointer_mask) == 0 or root_return != root) return error.IncomingPointer;
                if (child_window == 0 or child_window == window) {
                    try receipt("incoming_proxy", .{ 0, rx, ry, @intCast(child_window) }, .{});
                    continue;
                }
                var attrs: c.XWindowAttributes = undefined;
                if (c.XGetWindowAttributes(display, child_window, &attrs) == 0) return error.IncomingProxy;
                if (attrs.class != c.InputOnly or attrs.map_state != c.IsViewable or attrs.override_redirect == 0) {
                    try receipt("incoming_proxy", .{ 0, rx, ry, @intCast(child_window) }, .{});
                    continue;
                }
                var kind: c.Atom = 0;
                var format: c_int = 0;
                var items: c_ulong = 0;
                var remaining: c_ulong = 0;
                var data: [*c]u8 = null;
                if (c.XGetWindowProperty(display, child_window, dnd_aware, 0, 1, c.False, c.AnyPropertyType, &kind, &format, &items, &remaining, &data) != c.Success or kind != c.XA_ATOM or format != 32 or items != 1 or remaining != 0 or data == null)
                    return error.IncomingAware;
                defer {
                    // zig-audit: acknowledge discard
                    // reason: The Xlib property result has one owned allocation.
                    _ = c.XFree(data);
                }
                // zig-audit: acknowledge ptr_cast
                // reason: Xlib represents format-32 property values as native longs.
                // zig-audit: acknowledge align_cast
                // reason: Xlib returns aligned property storage.
                const version: *const c.Atom = @ptrCast(@alignCast(data));
                if (version.* != 5 or child_window == incoming_previous) return error.IncomingAware;
                incoming_proxy = child_window;
                try receipt("incoming_proxy", .{ @intCast(child_window), rx, ry, 5 }, .{ .width = attrs.width, .height = attrs.height });
            } else if (std.mem.startsWith(u8, input, "incoming-enter ")) {
                const mode = try std.fmt.parseInt(u8, input["incoming-enter ".len..], 10);
                if (incoming_proxy == 0 or mode > 4 or incoming_time == 0) return error.IncomingEnter;
                var message: c.XEvent = std.mem.zeroes(c.XEvent);
                message.xclient.type = c.ClientMessage;
                message.xclient.display = display;
                message.xclient.window = incoming_proxy;
                message.xclient.message_type = dnd_enter;
                message.xclient.format = 32;
                message.xclient.data.l = .{ @intCast(if (mode == 3) root else window), if (mode == 2) 4 << 24 else (5 << 24) | @as(c_long, @intFromBool(mode == 1 or mode == 4)), @intCast(utf8), @intCast(format_atoms[2]), @intCast(format_atoms[1]) };
                if (mode == 1) {
                    const offered = [_]c.Atom{ utf8, format_atoms[2], format_atoms[1], format_atoms[3], format_atoms[4], format_atoms[5], format_atoms[6], targets, utf8 };
                    // zig-audit: acknowledge ptr_cast
                    // reason: The Xlib format-32 API takes native-long atoms as bytes.
                    if (c.XChangeProperty(display, window, dnd_types, c.XA_ATOM, 32, c.PropModeReplace, @ptrCast(&offered), offered.len) == 0) return error.IncomingTypes;
                } else if (mode == 4) {
                    if (c.XChangeProperty(display, window, dnd_types, c.XA_STRING, 8, c.PropModeReplace, "bad", 3) == 0) return error.IncomingTypes;
                }
                if (c.XSendEvent(display, incoming_proxy, c.False, 0, &message) == 0 or c.XFlush(display) == 0) return error.IncomingEnter;
                try receipt("incoming_enter", .{ mode, @intCast(incoming_proxy), @intCast(window), 0 }, .{});
            } else if (std.mem.eql(u8, input, "incoming-position") or std.mem.eql(u8, input, "incoming-leave")) {
                if (incoming_proxy == 0 or incoming_time == 0) return error.IncomingMessage;
                const leave = std.mem.eql(u8, input, "incoming-leave");
                var message: c.XEvent = std.mem.zeroes(c.XEvent);
                message.xclient.type = c.ClientMessage;
                message.xclient.display = display;
                message.xclient.window = incoming_proxy;
                message.xclient.message_type = if (leave) dnd_leave else dnd_position;
                message.xclient.format = 32;
                message.xclient.data.l = .{ @intCast(window), 0, if (leave) 0 else (208 << 16) | 52, if (leave) 0 else @intCast(incoming_time), if (leave) 0 else @intCast(dnd_copy) };
                if (c.XSendEvent(display, incoming_proxy, c.False, 0, &message) == 0 or c.XFlush(display) == 0) return error.IncomingMessage;
                try receipt(if (leave) "incoming_leave" else "incoming_position", .{ @intCast(incoming_proxy), @intCast(window), 0, 0 }, .{});
            } else if (std.mem.eql(u8, input, "incoming-retired")) {
                if (incoming_proxy == 0) return error.IncomingProxy;
                var root_return: c.Window = 0;
                var parent_window: c.Window = 0;
                var children: [*c]c.Window = null;
                var child_count: c_uint = 0;
                if (c.XQueryTree(display, root, &root_return, &parent_window, &children, &child_count) == 0) return error.IncomingProxy;
                defer if (children != null) {
                    // zig-audit: acknowledge discard
                    // reason: Xlib owns the root's child inventory.
                    _ = c.XFree(children);
                };
                if (child_count != 0 and (children == null or std.mem.indexOfScalar(c.Window, children[0..child_count], incoming_proxy) != null)) return error.IncomingProxy;
                try receipt("incoming_retired", .{ @intCast(incoming_proxy), @intCast(c.XGetSelectionOwner(display, dnd_selection)), 0, 0 }, .{});
                incoming_previous = incoming_proxy;
                incoming_proxy = 0;
            } else return error.IncomingCommand;
            continue;
        }
        if (std.mem.startsWith(u8, input, "dnd-")) {
            if (std.mem.eql(u8, input, "dnd-owner")) {
                try receipt("dnd_owner", .{ @intCast(c.XGetSelectionOwner(display, dnd_selection)), @intCast(c.XGetSelectionOwner(display, clipboard)), @intCast(c.XGetSelectionOwner(display, c.XA_PRIMARY)), @intCast(window) }, .{});
            } else if (std.mem.startsWith(u8, input, "dnd-aware ")) {
                var version: c_ulong = try std.fmt.parseInt(c_ulong, input["dnd-aware ".len..], 10);
                // zig-audit: acknowledge ptr_cast
                // reason: Format-32 Xlib property input is a native unsigned long.
                if (c.XChangeProperty(display, window, dnd_aware, c.XA_ATOM, 32, c.PropModeReplace, @ptrCast(&version), 1) == 0 or c.XFlush(display) == 0) return error.DndAware;
                try receipt("dnd_aware", .{ @intCast(version), @intCast(window), 0, 0 }, .{});
            } else if (std.mem.startsWith(u8, input, "dnd-status ")) {
                const mode = try std.fmt.parseInt(u8, input["dnd-status ".len..], 10);
                if (dnd_source == 0 or dnd_action == 0 or mode > 4) return error.DndStatus;
                var reply: c.XEvent = std.mem.zeroes(c.XEvent);
                reply.xclient.type = c.ClientMessage;
                reply.xclient.display = display;
                reply.xclient.window = if (mode == 3) dnd_previous else dnd_source;
                reply.xclient.message_type = dnd_status;
                reply.xclient.format = 32;
                reply.xclient.data.l = .{ @intCast(if (mode == 2) root else window), 1, 0, 0, @intCast(if (mode == 0) dnd_move else if (mode == 4) dnd_private else dnd_copy) };
                if (c.XSendEvent(display, dnd_source, c.False, 0, &reply) == 0 or c.XFlush(display) == 0) return error.DndStatus;
                try receipt("dnd_status", .{ mode, @intCast(dnd_source), 0, 0 }, .{});
            } else if (std.mem.startsWith(u8, input, "dnd-finish ")) {
                const mode = try std.fmt.parseInt(u8, input["dnd-finish ".len..], 10);
                if (dnd_source == 0 or dnd_action == 0 or mode > 4) return error.DndFinish;
                var reply: c.XEvent = std.mem.zeroes(c.XEvent);
                reply.xclient.type = c.ClientMessage;
                reply.xclient.display = display;
                reply.xclient.window = if (mode == 3) dnd_previous else dnd_source;
                reply.xclient.message_type = dnd_finished;
                reply.xclient.format = 32;
                reply.xclient.data.l = .{ @intCast(if (mode == 2) root else window), if (dnd_version < 5 or mode == 0) 0 else 1, @intCast(if (dnd_version < 5 or mode == 0) 0 else if (mode == 4) dnd_move else dnd_action), 0, 0 };
                if (c.XSendEvent(display, dnd_source, c.False, 0, &reply) == 0 or c.XFlush(display) == 0) return error.DndFinish;
                try receipt("dnd_finished_sent", .{ mode, @intCast(dnd_source), @intCast(dnd_drop_time), 0 }, .{});
            } else if (std.mem.eql(u8, input, "dnd-retire")) {
                if (dnd_source == 0 or dnd_drop_time == 0 or c.XGetSelectionOwner(display, dnd_selection) == dnd_source) return error.DndRetire;
                try receipt("dnd_retired", .{ @intCast(dnd_source), @intCast(window), @intCast(dnd_drop_time), 0 }, .{});
                dnd_previous = dnd_source;
                dnd_source = 0;
                dnd_drop_time = 0;
                dnd_action = 0;
            } else return error.DndCommand;
            continue;
        }
        if (std.mem.startsWith(u8, input, "multiple-")) {
            var words = std.mem.splitScalar(u8, input, ' ');
            const action = words.next() orelse return error.MultipleCommand;
            const tag = try std.fmt.parseInt(i64, words.next() orelse return error.MultipleCommand, 10);
            if (std.mem.eql(u8, action, "multiple-begin")) {
                const channel = try std.fmt.parseInt(usize, words.next() orelse return error.MultipleCommand, 10);
                const mode = try std.fmt.parseInt(u8, words.next() orelse return error.MultipleCommand, 10);
                if (words.next() != null or channel > 1 or mode > 7 or multiple_read != null) return error.MultipleCommand;
                const requestor = if (mode == 6) nested_requestor else window;
                if (requestor == 0) return error.MultipleCommand;
                var name: [64]u8 = undefined;
                const text = try std.fmt.bufPrint(&name, "SNOWMAN_MULTIPLE_{d}", .{tag});
                name[text.len] = 0;
                const property = c.XInternAtom(display, &name, c.False);
                const selection = if (channel == 0) clipboard else c.XA_PRIMARY;
                var batch: MultipleRead = .{ .tag = tag, .channel = channel, .requestor = requestor, .selection = selection, .property = property, .kind = if (mode == 5) c.XA_ATOM else atom_pair, .mode = mode };
                const target_indices = [_]usize{ 0, 2, 7, 4, 1, 11, 3, 13, 2, 2, 2, 2, 2 };
                const pair_items: usize = switch (mode) {
                    0 => 26,
                    2 => 3,
                    3 => 66,
                    5 => 4,
                    6 => 2,
                    7 => 0,
                    else => 2,
                };
                batch.count = pair_items;
                for (0..(pair_items + 1) / 2) |pair| {
                    const pname = try std.fmt.bufPrint(&name, "SNOWMAN_MULTIPLE_{d}_{d}", .{ tag, pair });
                    name[pname.len] = 0;
                    batch.values[2 * pair] = export_atoms[if (mode == 0) target_indices[pair] else if (mode == 6) 4 else pair % 2];
                    batch.values[2 * pair + 1] = c.XInternAtom(display, &name, c.False);
                }
                if (mode == 0) {
                    batch.values[17] = batch.values[3]; // duplicate output
                    batch.values[19] = 0; // missing output
                    batch.values[21] = property; // alias the list
                    batch.values[23] = 0xffffffff; // invalid numeric atom
                    batch.values[24] = 0; // missing target
                }
                if (mode != 4) {
                    if (mode == 1) {
                        if (c.XChangeProperty(display, requestor, property, c.XA_STRING, 8, c.PropModeReplace, "bad", 3) == 0) return error.MultipleProperty;
                    } else {
                        // zig-audit: acknowledge ptr_cast
                        // reason: Format-32 Xlib property input uses native unsigned longs.
                        if (c.XChangeProperty(display, requestor, property, batch.kind, 32, c.PropModeReplace, @ptrCast(&batch.values), @intCast(pair_items)) == 0) return error.MultipleProperty;
                    }
                }
                multiple_read = batch;
                if (c.XConvertSelection(display, selection, multiple, if (mode == 4) 0 else property, requestor, c.CurrentTime) == 0 or c.XFlush(display) == 0)
                    return error.MultipleCommand;
                try receipt("multiple_started", .{ tag, @intCast(channel), @intCast(requestor), mode }, .{});
            } else {
                if (words.next() != null) return error.MultipleCommand;
                const batch = multiple_read orelse return error.MultipleCommand;
                if (batch.tag != tag) return error.MultipleCommand;
                if (std.mem.eql(u8, action, "multiple-pending")) {
                    if (batch.answered) return error.MultipleEarlyNotify;
                    try receipt("multiple_pending", .{ tag, 0, 0, 0 }, .{});
                } else if (std.mem.eql(u8, action, "multiple-finish")) {
                    if (!batch.answered) return error.MultipleMissingNotify;
                    for (&export_reads) |*entry| if (entry.* != null and entry.*.?.requestor == batch.requestor and entry.*.?.selection == batch.selection) return error.MultipleLiveRead;
                    if (batch.mode != 4 and (c.XDeleteProperty(display, batch.requestor, batch.property) == 0 or c.XFlush(display) == 0)) return error.MultipleProperty;
                    multiple_read = null;
                    try receipt("multiple_finished", .{ tag, 1, 0, 0 }, .{});
                } else if (std.mem.eql(u8, action, "multiple-mutate")) {
                    if (batch.answered or batch.mode != 6 or c.XChangeProperty(display, batch.requestor, batch.property, c.XA_STRING, 8, c.PropModeReplace, "changed", 7) == 0 or c.XFlush(display) == 0)
                        return error.MultipleCommand;
                    try receipt("multiple_mutated", .{ tag, 0, 0, 0 }, .{});
                } else if (std.mem.eql(u8, action, "multiple-destroy")) {
                    if (batch.answered or batch.mode != 6 or batch.requestor != nested_requestor or c.XDestroyWindow(display, batch.requestor) == 0 or c.XFlush(display) == 0)
                        return error.MultipleCommand;
                    nested_requestor = 0;
                    multiple_read = null;
                    try receipt("multiple_destroyed", .{ tag, 0, 0, 0 }, .{});
                } else return error.MultipleCommand;
            }
            continue;
        }
        if (std.mem.startsWith(u8, input, "export-")) {
            var words = std.mem.splitScalar(u8, input, ' ');
            const action = words.next() orelse return error.ExportCommand;
            const tag = try std.fmt.parseInt(i64, words.next() orelse return error.ExportCommand, 10);
            if (std.mem.eql(u8, action, "export-begin")) {
                const channel = try std.fmt.parseInt(usize, words.next() orelse return error.ExportCommand, 10);
                const target_index = try std.fmt.parseInt(usize, words.next() orelse return error.ExportCommand, 10);
                const expected_length = try std.fmt.parseInt(usize, words.next() orelse return error.ExportCommand, 10);
                const mode = try std.fmt.parseInt(u8, words.next() orelse return error.ExportCommand, 10);
                if (words.next() != null or channel > 2 or target_index >= export_atoms.len or mode > 12) return error.ExportCommand;
                const slot = for (&export_reads) |*entry| {
                    if (entry.* == null) break entry;
                } else return error.ExportReadCapacity;
                // Keep selection requests independent of the retired presentation root.
                const requestor = if (!root_alive and (mode == 3 or mode >= 9)) blk: {
                    if (clipboard_requestor == 0) {
                        clipboard_requestor = c.XCreateSimpleWindow(display, root, 0, 0, 1, 1, 0, 0, 0);
                        if (clipboard_requestor == 0 or c.XSelectInput(display, clipboard_requestor, c.PropertyChangeMask) == 0)
                            return error.ExportRequestor;
                    }
                    break :blk clipboard_requestor;
                } else if (mode >= 5 and mode <= 8) nested_requestor else if (mode == 2) c.XCreateSimpleWindow(display, root, 0, 0, 1, 1, 0, 0, 0) else window;
                if (requestor == 0) return error.ExportRequestor;
                if (mode == 2 and c.XSelectInput(display, requestor, c.PropertyChangeMask | c.StructureNotifyMask) == 0) return error.SelectInput;
                var name: [64]u8 = undefined;
                const bytes = try std.fmt.bufPrint(&name, "SNOWMAN_EXPORT_{d}", .{tag});
                name[bytes.len] = 0;
                const property = if (mode == 4) export_atoms[target_index] else c.XInternAtom(display, &name, c.False);
                const selection = if (channel == 2) dnd_selection else if (channel == 0) clipboard else c.XA_PRIMARY;
                slot.* = .{ .tag = tag, .channel = channel, .target_index = target_index, .target = export_atoms[target_index], .selection = selection, .requestor = requestor, .property = property, .length = expected_length, .mode = switch (mode) {
                    5 => 0,
                    6 => 2,
                    7 => 1,
                    8 => 3,
                    else => mode,
                } };
                if (c.XConvertSelection(display, selection, export_atoms[target_index], if (mode == 4) 0 else property, requestor, if (channel == 2 and dnd_drop_time != 0) dnd_drop_time else c.CurrentTime) == 0 or c.XFlush(display) == 0)
                    return error.ExportConvert;
                try receipt("export_started", .{ tag, @intCast(channel), @intCast(requestor), @intCast(property) }, .{});
            } else {
                if (words.next() != null) return error.ExportCommand;
                const slot = for (&export_reads) |*entry| {
                    if (entry.* != null and entry.*.?.tag == tag) break entry;
                } else return error.ExportReadMissing;
                const read = if (slot.*) |*entry| entry else return error.ExportReadMissing;
                if (std.mem.eql(u8, action, "export-absent")) {
                    var kind: c.Atom = 0;
                    var format: c_int = 0;
                    var items: c_ulong = 0;
                    var remaining: c_ulong = 0;
                    var data: [*c]u8 = null;
                    if (c.XGetWindowProperty(display, read.requestor, read.property, 0, 0, c.False, c.AnyPropertyType, &kind, &format, &items, &remaining, &data) != c.Success) return error.ExportProperty;
                    defer if (data != null) {
                        // zig-audit: acknowledge discard
                        // reason: Xlib owns this property result.
                        _ = c.XFree(data);
                    };
                    if (kind != 0 or format != 0 or items != 0 or remaining != 0) return error.ExportPrematurePayload;
                    try receipt("export_absent", .{ tag, 0, 0, 0 }, .{});
                } else if (std.mem.eql(u8, action, "export-release")) {
                    if (!read.incremental or read.mode != 1) return error.ExportHeader;
                    read.mode = 0;
                    if (c.XDeleteProperty(display, read.requestor, read.property) == 0 or c.XFlush(display) == 0) return error.ExportDelete;
                    try receipt("export_released", .{ tag, 0, 0, 0 }, .{});
                } else if (std.mem.eql(u8, action, "export-abandon")) {
                    if (c.XDeleteProperty(display, read.requestor, read.property) == 0 or c.XFlush(display) == 0) return error.ExportDelete;
                    slot.* = null;
                    try receipt("export_abandoned", .{ tag, 0, 0, 0 }, .{});
                } else if (std.mem.eql(u8, action, "export-destroy")) {
                    if (read.requestor == window or c.XDestroyWindow(display, read.requestor) == 0 or c.XFlush(display) == 0) return error.ExportRequestor;
                    if (read.requestor == nested_requestor) nested_requestor = 0;
                    slot.* = null;
                    try receipt("export_destroyed", .{ tag, 0, 0, 0 }, .{});
                } else return error.ExportCommand;
            }
            continue;
        }
        if (std.mem.startsWith(u8, input, "payload-")) {
            if (std.mem.eql(u8, input, "payload-stats")) {
                var live: i64 = 0;
                for (streams) |slot| live += @intFromBool(slot != null);
                try receipt("payload_stats", .{ payload_requests, payload_complete, payload_aborted, live }, .{ .width = payload_chunks, .height = payload_acks });
            } else {
                payload_mode = std.meta.stringToEnum(PayloadMode, input["payload-".len..]) orelse return error.PayloadMode;
                try receipt("payload_mode", .{ @backingInt(payload_mode), 0, 0, 0 }, .{});
            }
            continue;
        }
        if (std.mem.startsWith(u8, input, "targets-")) {
            if (std.mem.eql(u8, input, "targets-info")) {
                try receipt("targets_atoms", .{ @intCast(format_atoms[0]), @intCast(format_atoms[1]), @intCast(format_atoms[2]), conversions }, .{});
            } else if (std.mem.eql(u8, input, "targets-extra")) {
                try receipt("targets_extra", .{ @intCast(format_atoms[3]), @intCast(format_atoms[4]), @intCast(format_atoms[5]), @intCast(format_atoms[6]) }, .{});
            } else if (std.mem.eql(u8, input, "targets-protocol")) {
                try receipt("targets_protocol", .{ @intCast(targets), @intCast(export_atoms[1]), @intCast(multiple), @intCast(format_atoms[7]) }, .{});
            } else if (std.mem.eql(u8, input, "targets-inventory")) {
                var root_return: c.Window = undefined;
                var parent_window: c.Window = undefined;
                var children: [*c]c.Window = null;
                var child_count: c_uint = 0;
                if (c.XQueryTree(display, root, &root_return, &parent_window, &children, &child_count) == 0 or root_return != root) return error.StackQuery;
                defer if (children != null) {
                    // zig-audit: acknowledge discard
                    // reason: Xlib owns the returned root-child array.
                    _ = c.XFree(children);
                };
                var alive: usize = 0;
                if (children != null) {
                    for (children[0..child_count]) |xid| {
                        if (std.mem.indexOfScalar(c.Window, observed_requestors[0..observed_count], xid) != null) alive += 1;
                    }
                }
                try receipt("targets_inventory", .{ @intCast(observed_count), @intCast(alive), conversions, 0 }, .{});
            } else if (std.mem.eql(u8, input, "targets-release")) {
                const req = held_targets orelse return error.TargetHold;
                try replyTargets(display, req, .plain, format_atoms);
                held_targets = null;
                // zig-audit: acknowledge discard
                // reason: The actual old-requestor reply has crossed the X server.
                _ = c.XSync(display, c.False);
                try receipt("targets_released", .{ @intCast(req.requestor), @intCast(req.selection), @intCast(req.time), conversions }, .{});
            } else {
                targets_mode = std.meta.stringToEnum(TargetsMode, input["targets-".len..]) orelse return error.TargetMode;
                try receipt("targets_mode", .{ @backingInt(targets_mode), 0, 0, 0 }, .{});
            }
            continue;
        }
        if ((std.mem.eql(u8, input, "own-clipboard") or std.mem.eql(u8, input, "clear-clipboard") or std.mem.eql(u8, input, "own-primary") or std.mem.eql(u8, input, "clear-primary") or std.mem.eql(u8, input, "repeat-clipboard"))) {
            const primary = std.mem.endsWith(u8, input, "primary");
            const owner = if (std.mem.startsWith(u8, input, "clear")) 0 else window;
            const repetitions: usize = if (std.mem.eql(u8, input, "repeat-clipboard")) 9 else 1;
            for (0..repetitions) |_| {
                if (c.XSetSelectionOwner(display, if (primary) c.XA_PRIMARY else clipboard, owner, c.CurrentTime) == 0) return error.SelectionOwner;
            }
            try receipt("x11_owners", .{
                @intCast(c.XGetSelectionOwner(display, clipboard)),
                @intCast(c.XGetSelectionOwner(display, c.XA_PRIMARY)),
                @intCast(window),
                conversions,
            }, .{});
            continue;
        }
        if ((std.mem.eql(u8, input, "own-both") or std.mem.eql(u8, input, "clear-both") or std.mem.eql(u8, input, "owners"))) {
            if (!std.mem.eql(u8, input, "owners")) {
                const owner = if (std.mem.eql(u8, input, "own-both")) window else 0;
                for ([_]c.Atom{ clipboard, c.XA_PRIMARY }) |atom| {
                    if (c.XSetSelectionOwner(display, atom, owner, c.CurrentTime) == 0) return error.SelectionOwner;
                }
            }
            try receipt("x11_owners", .{
                @intCast(c.XGetSelectionOwner(display, clipboard)),
                @intCast(c.XGetSelectionOwner(display, c.XA_PRIMARY)),
                @intCast(window),
                conversions,
            }, .{});
            continue;
        }
        if (std.mem.eql(u8, input, "density-focus")) {
            var focused: c.Window = undefined;
            var revert: c_int = undefined;
            if (c.XGetInputFocus(display, &focused, &revert) == 0) return error.FocusQuery;
            try receipt("x11_focus", .{ @intFromBool(focused == window), 0, 0, 0 }, .{});
            continue;
        }
        if (std.mem.eql(u8, input, "raw-on") or std.mem.eql(u8, input, "raw-off")) {
            const enabled = std.mem.eql(u8, input, "raw-on");
            if (raw_selected == enabled) return error.RawSelectionState;
            var event_base: c_int = undefined;
            var error_base: c_int = undefined;
            if (c.XQueryExtension(
                display,
                "XInputExtension",
                &xi_opcode,
                &event_base,
                &error_base,
            ) == 0) return error.XInputMissing;
            var major: c_int = 2;
            var minor: c_int = 2;
            if (c.XIQueryVersion(display, &major, &minor) != c.Success or major != 2)
                return error.XInputVersion;
            var bits: [c.XI_RawMotion / 8 + 1]u8 = @splat(0);
            if (enabled) bits[c.XI_RawMotion / 8] = 1 << (c.XI_RawMotion % 8);
            var selection: c.XIEventMask = .{
                .deviceid = c.XIAllMasterDevices,
                .mask_len = bits.len,
                .mask = &bits,
            };
            if (c.XISelectEvents(display, root, &selection, 1) != c.Success)
                return error.RawSelection;
            raw_selected = enabled;
            if (c.XSync(display, c.False) == 0) return error.X11Sync;
            try receipt(if (enabled) "x11_raw_on" else "x11_raw_off", @splat(0), .{});
            continue;
        }
        if (std.mem.startsWith(u8, input, "stack-peer ")) {
            const peer = try std.fmt.parseInt(c.Window, input["stack-peer ".len..], 10);
            var root_return: c.Window = undefined;
            var parent_window: c.Window = undefined;
            var children: [*c]c.Window = null;
            var n: c_uint = 0;
            if (c.XQueryTree(display, root, &root_return, &parent_window, &children, &n) == 0 or root_return != root or children == null) return error.StackQuery;
            defer {
                // zig-audit: acknowledge discard
                // reason: Xlib owns this query result allocation.
                _ = c.XFree(children);
            }
            var ours: ?usize = null;
            var theirs: ?usize = null;
            for (children[0..n], 0..) |xid, index| {
                if (xid == window) ours = index;
                if (xid == peer) theirs = index;
            }
            try receipt("x11_stack_order", .{ @intCast(window), @intCast(peer), @intCast(ours orelse return error.StackWindow), @intCast(theirs orelse return error.StackPeer) }, .{});
            continue;
        }
        if (std.mem.eql(u8, input, "root-pointer")) {
            var root_return: c.Window = undefined;
            var child: c.Window = undefined;
            var rx: c_int = undefined;
            var ry: c_int = undefined;
            var x: c_int = undefined;
            var y: c_int = undefined;
            var buttons: c_uint = undefined;
            if (c.XQueryPointer(display, root, &root_return, &child, &rx, &ry, &x, &y, &buttons) == 0 or root_return != root)
                return error.PointerQuery;
            try receipt("x11_root_pointer", .{ rx, ry, @intCast(child), @intCast(window) }, .{});
            continue;
        }
        if (std.mem.eql(u8, input, "paint-blue")) {
            if (!root_alive or c.XSetWindowBackground(display, window, 0x0000ff) == 0 or
                c.XClearWindow(display, window) == 0 or c.XSync(display, c.False) == 0) return error.WindowPaint;
            try receipt("x11_blue", @splat(0), .{});
            continue;
        }
        if (std.mem.eql(u8, input, "pointer")) {
            if (!root_alive) return error.WindowMissing;
            var root_return: c.Window = undefined;
            var child: c.Window = undefined;
            var rx: c_int = undefined;
            var ry: c_int = undefined;
            var x: c_int = undefined;
            var y: c_int = undefined;
            var buttons: c_uint = undefined;
            if (c.XQueryPointer(
                display,
                window,
                &root_return,
                &child,
                &rx,
                &ry,
                &x,
                &y,
                &buttons,
            ) == 0 or root_return != root) return error.PointerQuery;
            try receipt("x11_pointer", .{ rx, ry, x, y }, .{});
            continue;
        }
        if (std.mem.eql(u8, input, "grab")) {
            if (!root_alive) return error.WindowMissing;
            const result = c.XGrabPointer(
                display,
                window,
                c.False,
                c.PointerMotionMask | c.ButtonPressMask | c.ButtonReleaseMask,
                c.GrabModeAsync,
                c.GrabModeAsync,
                window,
                c.None,
                c.CurrentTime,
            );
            if (c.XSync(display, c.False) == 0) return error.X11Sync;
            try receipt("x11_grab", .{ result, 0, 0, 0 }, .{});
            if (result != c.GrabSuccess) return error.PointerGrab;
            continue;
        }
        if (std.mem.eql(u8, input, "ungrab")) {
            if (c.XUngrabPointer(display, c.CurrentTime) == 0) return error.PointerUngrab;
            if (c.XSync(display, c.False) == 0) return error.X11Sync;
            try receipt("x11_ungrab", @splat(0), .{});
            continue;
        }
        if (std.mem.eql(u8, input, "remap-root")) {
            if (!root_alive or c.XMapWindow(display, window) == 0) return error.WindowMap;
            if (c.XSync(display, c.False) == 0) return error.X11Sync;
            try receipt("x11_root_remapped", @splat(0), .{});
            continue;
        }
        if (std.mem.eql(u8, input, "snapshot")) {
            if (!root_alive) return error.WindowMissing;
            var attributes: c.XWindowAttributes = undefined;
            if (c.XGetWindowAttributes(display, window, &attributes) == 0)
                return error.WindowAttributes;
            var x: c_int = undefined;
            var y: c_int = undefined;
            var child: c.Window = undefined;
            if (c.XTranslateCoordinates(display, window, root, 0, 0, &x, &y, &child) == 0)
                return error.WindowCoordinates;
            var kind: c.Atom = undefined;
            var format: c_int = undefined;
            var count_atoms: c_ulong = undefined;
            var remaining: c_ulong = undefined;
            var data: [*c]u8 = null;
            if (c.XGetWindowProperty(
                display,
                window,
                wm_state,
                0,
                64,
                c.False,
                c.XA_ATOM,
                &kind,
                &format,
                &count_atoms,
                &remaining,
                &data,
            ) != c.Success) return error.WindowState;
            defer {
                // zig-audit: acknowledge discard
                // reason: XFree retires the returned property allocation.
                if (data != null) _ = c.XFree(data);
            }
            if (remaining != 0 or count_atoms > 64 or
                (kind != 0 and (kind != c.XA_ATOM or format != 32)))
                return error.InvalidWindowState;
            var fullscreen = false;
            if (count_atoms != 0) {
                if (data == null) return error.WindowState;
                // zig-audit: acknowledge ptr_cast
                // reason: Xlib returns format-32 atoms in unsigned-long storage.
                // zig-audit: acknowledge align_cast
                // reason: XGetWindowProperty allocates storage aligned for atom values.
                const atoms: [*]const c.Atom = @ptrCast(@alignCast(data));
                for (atoms[0..count_atoms]) |atom| {
                    if (atom == full_atom) fullscreen = true;
                }
            }
            try receipt("x11_snapshot", .{
                x, y, @intFromBool(attributes.map_state == c.IsViewable), @intCast(window),
            }, .{
                .width = attributes.width,
                .height = attributes.height,
                .fullscreen = fullscreen,
            });
            continue;
        }
        const implicit_menu = std.mem.eql(u8, input, "density-implicit-menu");
        const density_menu = implicit_menu or std.mem.eql(u8, input, "density-menu");
        const density_submenu = std.mem.eql(u8, input, "density-submenu");
        const event: []const u8 = if (density_menu or density_submenu) blk: {
            const nested = density_submenu;
            if (!root_alive or (nested and (menu == 0 or submenu != 0)) or
                (!nested and menu != 0))
                return error.InvalidMenu;
            var attributes: c.XSetWindowAttributes = std.mem.zeroes(c.XSetWindowAttributes);
            attributes.override_redirect = c.True;
            attributes.background_pixel = if (nested) 0xffff00 else 0x0000ff;
            attributes.event_mask = mask;
            var root_x: c_int = 0;
            var root_y: c_int = 0;
            var child: c.Window = undefined;
            if (c.XTranslateCoordinates(display, if (nested) menu else window, root, 0, 0, &root_x, &root_y, &child) == 0) return error.WindowCoordinates;
            const popup = c.XCreateWindow(
                display,
                root,
                if (nested) root_x + 18 else root_x + 12,
                root_y + 12,
                if (nested) 18 else 30,
                if (nested) 16 else 24,
                0,
                c.CopyFromParent,
                c.InputOutput,
                null,
                c.CWOverrideRedirect | c.CWBackPixel | c.CWEventMask,
                &attributes,
            );
            if (popup == 0) return error.MenuCreate;
            if (!implicit_menu) {
                if (c.XSetTransientForHint(display, popup, if (nested) menu else window) == 0)
                    return error.MenuParent;
            }
            if (c.XMapRaised(display, popup) == 0) return error.MenuMap;
            if (nested) {
                submenu = popup;
                break :blk "x11_submenu";
            }
            menu = popup;
            break :blk "x11_menu";
        } else if (std.mem.eql(u8, input, "move-menu")) blk: {
            if (menu == 0) return error.MenuMissing;
            var x: c_int = 0;
            var y: c_int = 0;
            var child: c.Window = undefined;
            if (c.XTranslateCoordinates(display, window, root, 0, 0, &x, &y, &child) == 0) return error.WindowCoordinates;
            if (c.XMoveResizeWindow(display, menu, x + 42, y + 30, 24, 18) == 0)
                return error.MenuMove;
            break :blk "x11_menu_moved";
        } else if (std.mem.eql(u8, input, "hide-menu")) blk: {
            if (menu == 0) return error.MenuMissing;
            if (c.XUnmapWindow(display, menu) == 0) return error.MenuHide;
            break :blk "x11_menu_hidden";
        } else if (std.mem.eql(u8, input, "show-menu")) blk: {
            if (menu == 0) return error.MenuMissing;
            if (c.XMapRaised(display, menu) == 0) return error.MenuMap;
            break :blk "x11_menu_shown";
        } else if (std.mem.eql(u8, input, "drop-menu")) blk: {
            if (menu == 0) return error.MenuMissing;
            if (c.XDestroyWindow(display, menu) == 0) return error.MenuDestroy;
            menu = 0;
            break :blk "x11_menu_dropped";
        } else if (std.mem.eql(u8, input, "drop-submenu")) blk: {
            if (submenu == 0) return error.MenuMissing;
            if (c.XDestroyWindow(display, submenu) == 0) return error.MenuDestroy;
            submenu = 0;
            break :blk "x11_submenu_dropped";
        } else if (std.mem.eql(u8, input, "fullscreen") or std.mem.eql(u8, input, "restore")) blk: {
            if (!root_alive) return error.WindowMissing;
            const enabled = std.mem.eql(u8, input, "fullscreen");
            var request: c.XEvent = std.mem.zeroes(c.XEvent);
            request.xclient.type = c.ClientMessage;
            request.xclient.window = window;
            request.xclient.message_type = wm_state;
            request.xclient.format = 32;
            request.xclient.data.l[0] = @intFromBool(enabled);
            request.xclient.data.l[1] = @intCast(full_atom);
            request.xclient.data.l[3] = 1;
            if (c.XSendEvent(
                display,
                root,
                c.False,
                c.SubstructureRedirectMask | c.SubstructureNotifyMask,
                &request,
            ) == 0) return error.FullscreenRequest;
            break :blk if (enabled) "x11_fullscreen_requested" else "x11_restore_requested";
        } else if (std.mem.eql(u8, input, "unmap-root")) blk: {
            if (!root_alive or c.XUnmapWindow(display, window) == 0) return error.WindowUnmap;
            break :blk "x11_root_unmapped";
        } else if (std.mem.eql(u8, input, "remap-fullscreen")) blk: {
            if (!root_alive) return error.WindowMissing;
            if (c.XChangeProperty(
                display,
                window,
                wm_state,
                c.XA_ATOM,
                32,
                c.PropModeReplace,
                // zig-audit: acknowledge ptr_cast
                // reason: Xlib's format-32 property API consumes atom storage.
                @ptrCast(&full_atom),
                1,
            ) == 0) return error.FullscreenRequest;
            if (c.XMapWindow(display, window) == 0) return error.WindowMap;
            break :blk "x11_root_remapped";
        } else if (std.mem.eql(u8, input, "close-support")) blk: {
            if (!root_alive or c.XSetWMProtocols(display, window, &wm_delete, 1) == 0) return error.DeleteWindowProtocol;
            break :blk "x11_close_supported";
        } else if (std.mem.eql(u8, input, "drop-root")) blk: {
            if (!root_alive or c.XDestroyWindow(display, window) == 0)
                return error.WindowDestroy;
            root_alive = false;
            break :blk "x11_root_dropped";
        } else if (std.mem.eql(u8, input, "expect-selection-disconnect")) blk: {
            if (menu != 0 or disconnect_expected) return error.InvalidDisconnectArm;
            disconnect_expected = true;
            break :blk "x11_disconnect_armed";
        } else if (std.mem.eql(u8, input, "expect-disconnect")) blk: {
            if (menu == 0 or disconnect_expected) return error.InvalidDisconnectArm;
            disconnect_expected = true;
            break :blk "x11_disconnect_armed";
        } else if (std.mem.eql(u8, input, "exit")) {
            if (disconnect_expected) return error.ExpectedWaylandDisconnect;
            return;
        } else return error.UnknownCommand;
        // zig-audit: acknowledge discard
        // reason: Requests are ordered by XSync; exact pixels are a separate barrier.
        _ = c.XSync(display, c.False);
        try receipt(event, @splat(0), .{});
    }
}
