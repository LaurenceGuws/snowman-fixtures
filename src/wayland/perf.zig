//! Bounded interactive rendering workload. No keyboard object, screen capture,
//! virtual input, desktop discovery, or logging of raw pointer coordinates.
const std = @import("std");
const linux = std.os.linux;
const Connection = @import("wayland-client").Connection;
const present = @import("wayland-present");
const protocol = @import("wayland-protocols");
const wl = protocol.wl;
const xdg = protocol.xdg;
const wp = protocol.wp;

const Mode = enum { static, small, full };
const Cursor = enum { stable, zones };
const Arm = enum { immediate, click };
const Options = struct {
    mode: Mode = .static,
    cursor: Cursor = .stable,
    arm: Arm = .immediate,
    seconds: u32 = 20,
    hz: u32 = 60,
    scale: u32 = 120,

    fn parse(args: []const [:0]const u8) !Options {
        var opt: Options = .{};
        var at: usize = 1;
        while (at < args.len) : (at += 2) {
            if (at + 1 >= args.len) return error.Usage;
            const key = args[at];
            const val = args[at + 1];
            if (std.mem.eql(u8, key, "--mode")) {
                opt.mode = std.meta.stringToEnum(Mode, val) orelse return error.InvalidMode;
            } else if (std.mem.eql(u8, key, "--cursor")) {
                opt.cursor = std.meta.stringToEnum(Cursor, val) orelse return error.InvalidCursor;
            } else if (std.mem.eql(u8, key, "--arm")) {
                opt.arm = std.meta.stringToEnum(Arm, val) orelse return error.InvalidArm;
            } else if (std.mem.eql(u8, key, "--seconds")) {
                opt.seconds = try std.fmt.parseInt(u32, val, 10);
            } else if (std.mem.eql(u8, key, "--hz")) {
                opt.hz = try std.fmt.parseInt(u32, val, 10);
            } else if (std.mem.eql(u8, key, "--scale")) {
                opt.scale = try std.fmt.parseInt(u32, val, 10);
            } else return error.Usage;
        }
        if (opt.seconds < 3 or opt.seconds > 120 or opt.hz == 0 or opt.hz > 240 or opt.scale < 120 or opt.scale > 240) return error.InvalidOptions;
        return opt;
    }
};

const Counts = struct {
    motion: u64 = 0,
    pointer_frames: u64 = 0,
    enters: u64 = 0,
    leaves: u64 = 0,
    buttons: u64 = 0,
    axes: u64 = 0,
    shapes: u64 = 0,
    configures: u64 = 0,
    commits: u64 = 0,
    callbacks: u64 = 0,
    damage_pixels: u64 = 0,
    changed_pixels: u64 = 0,
    initialized_pixels: u64 = 0,
    buffer_unavailable: u64 = 0,
};
const State = struct {
    opt: Options,
    compositor: ?wl.Compositor = null,
    shm: ?wl.Shm = null,
    wm: ?xdg.WmBase = null,
    seat: ?wl.Seat = null,
    pointer: ?wl.Pointer = null,
    shape_manager: ?wp.CursorShapeManagerV1 = null,
    shape_device: ?wp.CursorShapeDeviceV1 = null,
    viewporter: ?wp.Viewporter = null,
    surface: ?wl.Surface = null,
    serial: ?u32 = null,
    shape: ?wp.CursorShapeDeviceV1.Shape = null,
    width: u32 = 640,
    height: u32 = 480,
    configured: bool = false,
    running: bool = true,
    drawn: [2]u32 = .{ 0, 0 },
    counts: Counts = .{},
    pointer_inside: bool = false,
    last_x: f64 = 0,
    last_y: f64 = 0,
    distance: f64 = 0,
    arm_ready: bool = false,
    armed: bool = false,
    arm_pressed: bool = false,
    marker_dirty: bool = false,
};

fn registryEvent(state: *State, conn: *Connection, registry: wl.Registry, event: wl.Registry.Event) !void {
    const g = switch (event) {
        .global => |v| v,
        .global_remove => return,
    };
    const s = conn.requests();
    if (std.mem.eql(u8, g.interface, "wl_compositor")) {
        state.compositor = try registry.bind(s, g.name, wl.Compositor, @min(g.version, 4));
    } else if (std.mem.eql(u8, g.interface, "wl_shm")) {
        state.shm = try registry.bind(s, g.name, wl.Shm, 1);
    } else if (std.mem.eql(u8, g.interface, "xdg_wm_base")) {
        state.wm = try registry.bind(s, g.name, xdg.WmBase, 1);
    } else if (std.mem.eql(u8, g.interface, "wl_seat") and state.seat == null) {
        state.seat = try registry.bind(s, g.name, wl.Seat, @min(g.version, 5));
        try conn.setListener(state.seat.?, state, seatEvent);
    } else if (std.mem.eql(u8, g.interface, "wp_cursor_shape_manager_v1")) {
        state.shape_manager = try registry.bind(s, g.name, wp.CursorShapeManagerV1, 1);
    } else if (std.mem.eql(u8, g.interface, "wp_viewporter")) {
        state.viewporter = try registry.bind(s, g.name, wp.Viewporter, 1);
    }
}

fn seatEvent(state: *State, conn: *Connection, seat: wl.Seat, event: wl.Seat.Event) !void {
    switch (event) {
        .capabilities => |v| {
            if (v.capabilities.pointer and state.pointer == null) {
                state.pointer = try seat.getPointer(conn.requests());
                try conn.setListener(state.pointer.?, state, pointerEvent);
            } else if (!v.capabilities.pointer and state.pointer != null) {
                if (state.shape_device) |device| try device.destroy(conn.requests());
                state.shape_device = null;
                const pointer = state.pointer.?;
                try conn.clearListener(pointer);
                try pointer.release(conn.requests());
                state.pointer = null;
                state.serial = null;
                state.pointer_inside = false;
                state.shape = null;
            }
        },
        else => {},
    }
}

fn updateShape(state: *State, conn: *Connection, x: f64) !void {
    const serial = state.serial orelse return;
    const manager = state.shape_manager orelse return;
    const pointer = state.pointer orelse return;
    if (state.shape_device == null) state.shape_device = try manager.getPointer(conn.requests(), pointer);
    const desired: wp.CursorShapeDeviceV1.Shape = if (state.opt.cursor == .zones and x >= @as(f64, @floatFromInt(state.width)) / 2) .text else .default;
    if (state.shape != desired) {
        try state.shape_device.?.setShape(conn.requests(), serial, desired);
        state.shape = desired;
        state.counts.shapes += 1;
    }
}

fn pointerEvent(state: *State, conn: *Connection, _: wl.Pointer, event: wl.Pointer.Event) !void {
    switch (event) {
        .enter => |v| {
            if (state.surface == null or v.surface.id != state.surface.?.id) return;
            state.pointer_inside = true;
            state.serial = v.serial;
            state.shape = null;
            state.last_x = v.surface_x.toDouble();
            state.last_y = v.surface_y.toDouble();
            state.counts.enters += 1;
            try updateShape(state, conn, state.last_x);
        },
        .leave => {
            if (state.pointer_inside) state.counts.leaves += 1;
            state.pointer_inside = false;
            state.arm_pressed = false;
            state.serial = null;
            state.shape = null;
        },
        .motion => |v| {
            if (!state.pointer_inside) return;
            const x = v.surface_x.toDouble();
            const y = v.surface_y.toDouble();
            const dx = x - state.last_x;
            const dy = y - state.last_y;
            state.distance += @sqrt(dx * dx + dy * dy);
            state.last_x = x;
            state.last_y = y;
            state.counts.motion += 1;
            try updateShape(state, conn, x);
        },
        .frame => if (state.pointer_inside) {
            state.counts.pointer_frames += 1;
        },
        .button => |v| {
            if (!state.pointer_inside) return;
            state.counts.buttons += 1;
            if (state.opt.arm == .click and state.arm_ready and !state.armed and v.button == 272) {
                if (v.state == .pressed) {
                    state.arm_pressed = true;
                } else if (state.arm_pressed) {
                    state.armed = true;
                    state.marker_dirty = true;
                    state.arm_pressed = false;
                }
            }
        },
        .axis => if (state.pointer_inside) {
            state.counts.axes += 1;
        },
        else => {},
    }
}

fn wmEvent(_: void, conn: *Connection, wm: xdg.WmBase, event: xdg.WmBase.Event) !void {
    switch (event) {
        .ping => |v| try wm.pong(conn.requests(), v.serial),
    }
}
fn topEvent(state: *State, _: *Connection, _: xdg.Toplevel, event: xdg.Toplevel.Event) void {
    switch (event) {
        .configure => |v| {
            if (v.width > 0) state.width = @intCast(v.width);
            if (v.height > 0) state.height = @intCast(v.height);
        },
        .close => state.running = false,
        else => {},
    }
}
fn surfaceEvent(state: *State, conn: *Connection, surface: xdg.Surface, event: xdg.Surface.Event) !void {
    switch (event) {
        .configure => |v| {
            try surface.ackConfigure(conn.requests(), v.serial);
            state.configured = true;
            state.counts.configures += 1;
        },
    }
}

// zig-audit: acknowledge anyopaque
// reason: Presenter hook borrows State via its existing callback ABI.
fn frameEvent(ctx: ?*anyopaque, _: u32) void {
    // zig-audit: acknowledge ptr_cast
    // reason: Hook context originates from &state and remains live.
    // zig-audit: acknowledge align_cast
    // reason: Hook context preserves State alignment.
    const state: *State = @ptrCast(@alignCast(ctx.?));
    state.counts.callbacks += 1;
}

fn now() !u64 {
    return @import("debug").clock.now(.MONOTONIC);
}

fn bufferSide(logical: u32, scale: u32) !u32 {
    if (logical == 0 or logical > 4096) return error.InvalidSize;
    const pixels = (@as(u64, logical) * scale + 60) / 120;
    if (pixels == 0 or pixels > 4096) return error.InvalidSize;
    return @intCast(pixels);
}

// Same content in small and full modes: one 32x32 buffer-pixel square
// alternates color. Only the declared damage differs. Fresh SHM storage is
// initialized once; retained buffers only receive the square write.
fn paint(state: *State, pool: *present.BufferPool, presenter: *present.Presenter, viewport: wp.Viewport, due: bool) !bool {
    const size = [2]u32{ try bufferSide(state.width, state.opt.scale), try bufferSide(state.height, state.opt.scale) };
    const resized = !std.meta.eql(state.drawn, size);
    if (!resized and !state.marker_dirty and !due) return false;
    const w, const h = size;
    const buffer = (try pool.acquire(w, h, .xrgb8888)) orelse {
        state.counts.buffer_unavailable += 1;
        return false;
    };
    errdefer pool.cancel(buffer);
    const memory = buffer.pixels();
    const left: u32 = 0xff28465a;
    const right: u32 = 0xff465a38;
    // Fresh memfd pages are zero. The first pixel is an immutable sentinel
    // in this authored image. Geometry retirement belongs to BufferPool.
    const initialized = std.mem.readInt(u32, memory[0..4], .little) == left;
    if (!initialized or resized) {
        for (0..h) |y| {
            // zig-audit: acknowledge ptr_cast
            // reason: Packed XRGB8888 row, explicit unaligned u32 view.
            const row: []align(1) u32 = @ptrCast(memory[y * buffer.stride ..][0 .. w * 4]);
            @memset(row[0 .. w / 2], left);
            @memset(row[w / 2 ..], right);
        }
        state.counts.initialized_pixels += @as(u64, w) * h;
    }
    const side = @min(@as(u32, 32), @min(w, h));
    const x = (w - side) / 2;
    const y = (h - side) / 2;
    const color: u32 = if (!state.armed)
        0xfff0b040 // amber: waiting for click
    else if (state.opt.mode == .static)
        0xff60d898 // green: armed, then remains static
    else if (state.counts.commits % 2 == 0)
        0xff60d898
    else
        0xffae77dc;
    for (y..y + side) |line| {
        // zig-audit: acknowledge ptr_cast
        // reason: Packed XRGB8888 row, explicit unaligned u32 view.
        const row: []align(1) u32 = @ptrCast(memory[line * buffer.stride ..][x * 4 ..][0 .. side * 4]);
        @memset(row, color);
    }
    const full = resized or state.opt.mode != .small;
    const rect: [1]present.Presenter.Rect = .{.{ .x = @intCast(x), .y = @intCast(y), .width = @intCast(side), .height = @intCast(side) }};
    if (resized) try viewport.setDestination(presenter.conn.requests(), @intCast(state.width), @intCast(state.height));
    try presenter.present(buffer, .{ .damage = if (full) null else &rect });
    state.drawn = size;
    state.marker_dirty = false;
    state.counts.commits += 1;
    state.counts.damage_pixels += if (full) @as(u64, w) * h else @as(u64, side) * side;
    state.counts.changed_pixels += if (resized) @as(u64, w) * h else @as(u64, side) * side;
    return true;
}

fn receipt(state: *const State, gpa: std.mem.Allocator, event: []const u8, t: u64) !void {
    const line = try std.json.Stringify.valueAlloc(gpa, .{
        .schema = "snowman-perf-canary/v1",
        .event = event,
        .monotonic_ns = t,
        .mode = state.opt.mode,
        .cursor = state.opt.cursor,
        .arm = state.opt.arm,
        .scale = state.opt.scale,
        .requested_hz = state.opt.hz,
        .buffer_size = state.drawn,
        .pointer_inside = state.pointer_inside,
        .distance_logical_px = state.distance,
        .counts = state.counts,
    }, .{});
    defer gpa.free(line);
    try writeAll(line);
    try writeAll("\n");
}

fn writeAll(bytes: []const u8) !void {
    var at: usize = 0;
    while (at < bytes.len) {
        const n = linux.write(1, bytes.ptr + at, bytes.len - at);
        switch (std.posix.errno(n)) {
            .INTR => continue,
            .SUCCESS => if (n == 0) return error.WriteFailed,
            else => return error.WriteFailed,
        }
        at += n;
    }
}

/// Run only on the explicitly supplied Wayland session, for a bounded time.
pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const opt = try Options.parse(args);
    var state: State = .{ .opt = opt, .armed = opt.arm == .immediate };
    var domain = @import("wayland-client").Domain.init(1);
    // zig-audit: acknowledge catch_unreachable
    // reason: The sole connection owner has already closed before the domain retires.
    defer domain.deinit() catch unreachable;
    var owner: @import("wayland-client").Owner = .{};
    // zig-audit: acknowledge catch_unreachable
    // reason: This address-stable owner is closed outside dispatch by its sole owner.
    defer owner.close() catch unreachable;
    const conn = try owner.connect(&domain, init.gpa, init.environ_map, .{});
    const s = conn.requests();
    const registry = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s);
    try conn.setListener(registry, &state, registryEvent);
    try conn.roundtrip();
    const wm = state.wm orelse return error.NoWmBase;
    try conn.setListener(wm, {}, wmEvent);
    const shm = try present.Shm.create(init.gpa, conn, state.shm orelse return error.NoShm);
    defer shm.destroy();
    const pool = try present.BufferPool.create(init.gpa, conn, shm, .{ .max_buffers = 3 });
    defer pool.destroy();
    const surface = try (state.compositor orelse return error.NoCompositor).createSurface(s);
    state.surface = surface;
    const viewport = try (state.viewporter orelse return error.NoViewporter).getViewport(s, surface);
    const presenter = try present.Presenter.create(init.gpa, conn, surface);
    defer presenter.destroy();
    presenter.on_frame = .{ .context = &state, .call = frameEvent };
    const role = try wm.getXdgSurface(s, surface);
    const top = try role.getToplevel(s);
    try conn.setListener(role, &state, surfaceEvent);
    try conn.setListener(top, &state, topEvent);
    const title: [:0]const u8 = switch (opt.mode) {
        .static => "Snowman canary: static",
        .small => "Snowman canary: small damage",
        .full => "Snowman canary: full damage",
    };
    try top.setTitle(s, title);
    try top.setAppId(s, "snowman.perf-canary");
    try surface.commit(s);
    const start = try now();
    const arm_deadline = start + 120 * 1_000_000_000;
    const period = 1_000_000_000 / @as(u64, opt.hz);
    var next_paint = start;
    var warmup_at: ?u64 = if (state.armed) start else null;
    var measure_at: ?u64 = null;
    var next_sample = start + 1_000_000_000;
    var waiting_reported = false;
    var complete = false;
    try receipt(&state, init.gpa, "started", start);
    while (state.running) {
        // zig-audit: acknowledge discard
        // reason: Dispatch side effects update state; count not used for pacing.
        _ = try conn.dispatchPending();
        const t = try now();
        if (!state.armed and t >= arm_deadline) return error.ArmTimeout;
        if (state.armed and warmup_at == null) {
            warmup_at = t;
            try receipt(&state, init.gpa, "armed", t);
        }
        if (measure_at) |begin| {
            if (t >= begin + @as(u64, opt.seconds) * 1_000_000_000) {
                complete = true;
                break;
            }
        }
        if (state.configured and presenter.ready()) {
            const due = state.armed and opt.mode != .static and t >= next_paint;
            if (try paint(&state, pool, presenter, viewport, due)) next_paint = t + period;
        }
        if (!state.armed and state.counts.callbacks > 0 and !waiting_reported) {
            state.arm_ready = true;
            waiting_reported = true;
            try receipt(&state, init.gpa, "waiting_for_click", t);
        }
        if (measure_at == null and warmup_at != null and t >= warmup_at.? + 3_000_000_000 and
            state.counts.callbacks > 0 and !state.marker_dirty)
        {
            measure_at = t;
            try receipt(&state, init.gpa, "measurement_start", t);
            next_sample = t + 1_000_000_000;
        } else if (t >= next_sample) {
            if (measure_at == null and warmup_at != null and t >= warmup_at.? + 8_000_000_000) return error.NoFirstFrame;
            try receipt(&state, init.gpa, if (measure_at != null) "sample" else if (state.armed) "warmup" else "waiting", t);
            next_sample = t + 1_000_000_000;
        }
        try conn.flush();
        var target = next_sample;
        if (measure_at) |begin| {
            target = @min(target, begin + @as(u64, opt.seconds) * 1_000_000_000);
        } else if (warmup_at) |begin| {
            if (begin + 3_000_000_000 > t) target = @min(target, begin + 3_000_000_000);
        } else {
            target = @min(target, arm_deadline);
        }
        if (state.armed and opt.mode != .static and presenter.ready() and next_paint > t) target = @min(target, next_paint);
        const millis: i32 = @intCast(@min(@as(u64, 1000), (target -| t + 999_999) / 1_000_000));
        var fds = [_]linux.pollfd{.{ .fd = (try conn.pollInterest()).fd, .events = linux.POLL.IN }};
        const n = linux.poll(&fds, 1, @max(millis, 1));
        switch (std.posix.errno(n)) {
            .INTR => continue,
            .SUCCESS => {},
            else => return error.PollFailed,
        }
        if (n != 0) try conn.read();
    }
    try receipt(&state, init.gpa, if (complete and state.running) "complete" else "closed", try now());
}

test "performance workload accepts its endpoint budgets and rejects out-of-range requests" {
    const low = try Options.parse(&.{ "perf", "--seconds", "3", "--hz", "1", "--scale", "120" });
    try std.testing.expectEqual(Options{ .seconds = 3, .hz = 1, .scale = 120 }, low);
    const high = try Options.parse(&.{ "perf", "--seconds", "120", "--hz", "240", "--scale", "240" });
    try std.testing.expectEqual(Options{ .seconds = 120, .hz = 240, .scale = 240 }, high);
    try std.testing.expectError(error.InvalidOptions, Options.parse(&.{ "perf", "--seconds", "2" }));
    try std.testing.expectError(error.InvalidOptions, Options.parse(&.{ "perf", "--seconds", "121" }));
    try std.testing.expectError(error.InvalidOptions, Options.parse(&.{ "perf", "--hz", "0" }));
    try std.testing.expectError(error.InvalidOptions, Options.parse(&.{ "perf", "--hz", "241" }));
    try std.testing.expectError(error.InvalidOptions, Options.parse(&.{ "perf", "--scale", "119" }));
    try std.testing.expectError(error.InvalidOptions, Options.parse(&.{ "perf", "--scale", "241" }));
    try std.testing.expectError(error.Usage, Options.parse(&.{ "perf", "--hz" }));
}

test "scaled buffer sides round once and reject oversized configure before allocation" {
    try std.testing.expectEqual(@as(u32, 2), try bufferSide(1, 180));
    try std.testing.expectEqual(@as(u32, 4096), try bufferSide(4096, 120));
    try std.testing.expectEqual(@as(u32, 4096), try bufferSide(2048, 240));
    try std.testing.expectError(error.InvalidSize, bufferSide(2049, 240));
    try std.testing.expectError(error.InvalidSize, bufferSide(0, 120));
    try std.testing.expectError(error.InvalidSize, bufferSide(std.math.maxInt(i32), 240));
}
