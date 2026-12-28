//! Finite, independent Vulkan WSI actor. The Vulkan loader needs the actual
//! libwayland display and surface, while the application owns its event queue.
const std = @import("std");
const c = @import("wsi_abi");
const burst = 12;
const flights = 3;
const image_limit = 16;
const total = burst + 1;

fn need(ok: bool) void {
    if (ok) return;
    std.debug.print("FAIL independent Vulkan WSI invariant\n", .{});
    c.exit(1);
}
fn vk(result: c.VkResult) void {
    if (result == c.VK_SUCCESS) return;
    std.debug.print("FAIL independent Vulkan WSI VkResult={d}\n", .{result});
    c.exit(2);
}
fn clockNs(clock: c.clockid_t) u64 {
    var t: c.struct_timespec = undefined;
    need(c.clock_gettime(clock, &t) == 0 and t.tv_sec >= 0 and t.tv_nsec >= 0);
    return @as(u64, @intCast(t.tv_sec)) * std.time.ns_per_s + @as(u64, @intCast(t.tv_nsec));
}
// zig-audit: acknowledge anytype
// reason: Each exact JSONL receipt carries its own typed formatting arguments.
fn print(out: *std.Io.Writer, comptime fmt: []const u8, args: anytype) void {
    out.print(fmt, args) catch c.exit(1);
    out.flush() catch c.exit(1);
}
fn event(out: *std.Io.Writer, kind: []const u8, a: u32, b: u32, d: u32, e: u32) void {
    print(out, "{{\"actor\":\"red\",\"event\":\"{s}\",\"t_ns\":{d},\"a\":{d},\"b\":{d},\"d\":{d},\"e\":{d}}}\n", .{ kind, clockNs(c.CLOCK_MONOTONIC), a, b, d, e });
}
// zig-audit: acknowledge anyopaque
// reason: The exact registered Wayland listener context is returned by libwayland.
fn context(comptime T: type, raw: ?*anyopaque) *T {
    // zig-audit: acknowledge ptr_cast
    // reason: Callback receives the same typed context that was registered.
    // zig-audit: acknowledge align_cast
    // reason: Callback receives the original allocation alignment.
    return @ptrCast(@alignCast(raw.?));
}
// zig-audit: acknowledge anytype
// reason: Every actual libwayland protocol object has the wl_proxy ABI.
fn proxy(object: anytype) *c.struct_wl_proxy {
    // zig-audit: acknowledge ptr_cast
    // reason: libwayland owns this concrete protocol object as a wl_proxy.
    return @ptrCast(object.?);
}
fn bind(comptime T: type, registry: ?*c.struct_wl_registry, id: u32, iface: *const c.struct_wl_interface, version: u32) ?*T {
    // zig-audit: acknowledge ptr_cast
    // reason: Exact descriptor determines the returned libwayland protocol type.
    return @ptrCast(c.wl_registry_bind(registry, id, iface, version));
}

const State = struct {
    out: *std.Io.Writer,
    lock_global_seen: bool = false,
    display: ?*c.struct_wl_display = null,
    queue: ?*c.struct_wl_event_queue = null,
    compositor: ?*c.struct_wl_compositor = null,
    shm: ?*c.struct_wl_shm = null,
    wm: ?*c.struct_xdg_wm_base = null,
    layer_shell: ?*c.struct_zwlr_layer_shell_v1 = null,
    window: ?*c.struct_wl_surface = null,
    xdg: ?*c.struct_xdg_surface = null,
    toplevel: ?*c.struct_xdg_toplevel = null,
    layer: ?*c.struct_wl_surface = null,
    layer_role: ?*c.struct_zwlr_layer_surface_v1 = null,
    width: u32 = 640,
    height: u32 = 360,
    window_configures: u32 = 0,
    layer_configures: u32 = 0,
    frames: u32 = 0,
    releases: u32 = 0,
    cancel_reads: u32 = 0,
    complete_reads: u32 = 0,
    syncs: u32 = 0,
    closed: bool = false,
    command: [24]u8 = undefined,
    command_len: usize = 0,
    presentation: ?*c.struct_wp_presentation = null,
    output: ?*c.struct_wl_output = null,
    clock_events: u32 = 0,
    feedback_presented: u32 = 0,
    feedback_discarded: u32 = 0,
    clock: c.clockid_t = 0,

    // Each successful prepare is paired with exactly one read or cancel.
    // The application queue stays distinct from the driver's WSI event queues.
    fn turn(s: *State, stdin_enabled: bool) u8 {
        var n = c.wl_display_dispatch_queue_pending(s.display, s.queue);
        need(n >= 0 and !s.closed);
        if (n > 0) return 0;
        if (c.wl_display_prepare_read_queue(s.display, s.queue) < 0) {
            need(c.__errno_location().* == c.EAGAIN);
            return 0;
        }
        var events: c_short = c.POLLIN;
        if (c.wl_display_flush(s.display) < 0) {
            if (c.__errno_location().* == c.EAGAIN) events |= c.POLLOUT else {
                c.wl_display_cancel_read(s.display);
                need(false);
            }
        }
        var fds = [_]c.struct_pollfd{ .{ .fd = c.wl_display_get_fd(s.display), .events = events }, .{ .fd = if (stdin_enabled) 0 else -1, .events = c.POLLIN } };
        n = c.poll(&fds, fds.len, 250);
        if (n < 0 and c.__errno_location().* != c.EINTR) {
            c.wl_display_cancel_read(s.display);
            need(false);
        }
        if (n > 0 and fds[0].revents & (c.POLLIN | c.POLLERR | c.POLLHUP) != 0) {
            need(c.wl_display_read_events(s.display) == 0);
            s.complete_reads += 1;
        } else {
            c.wl_display_cancel_read(s.display);
            s.cancel_reads += 1;
        }
        if (n > 0 and fds[0].revents & c.POLLOUT != 0) need(c.wl_display_flush(s.display) >= 0 or c.__errno_location().* == c.EAGAIN);
        need(c.wl_display_dispatch_queue_pending(s.display, s.queue) >= 0 and !s.closed);
        need(n <= 0 or fds[0].revents & c.POLLNVAL == 0);
        if (n > 0 and fds[1].revents & (c.POLLIN | c.POLLHUP) != 0) {
            var byte: u8 = undefined;
            need(c.read(0, &byte, 1) == 1);
            if (byte != '\n') {
                need(s.command_len + 1 < s.command.len);
                s.command[s.command_len] = byte;
                s.command_len += 1;
                return 0;
            }
            const cmd = s.command[0..s.command_len];
            s.command_len = 0;
            if (std.mem.eql(u8, cmd, "next")) return 'n';
            if (std.mem.eql(u8, cmd, "retire-layer")) return 'r';
            if (std.mem.eql(u8, cmd, "exit")) return 'q';
            need(false);
        }
        return 0;
    }
    fn waitCommand(s: *State, wanted: u8) void {
        for (0..80) |_| {
            const cmd = s.turn(true);
            if (cmd != 0) {
                need(cmd == wanted);
                return;
            }
        }
        need(false);
    }
    fn pump(s: *State) void {
        // zig-audit: acknowledge discard
        // reason: Stdin is disabled, so no controller command can be returned.
        _ = s.turn(false);
    }
    fn fence(s: *State, wanted: u32) void {
        const wrapper = c.wl_proxy_create_wrapper(s.display);
        need(wrapper != null);
        // zig-audit: acknowledge ptr_cast
        // reason: A libwayland display wrapper is a real proxy assigned to our queue.
        c.wl_proxy_set_queue(@ptrCast(wrapper), s.queue);
        // zig-audit: acknowledge ptr_cast
        // reason: The wrapper implements the actual wl_display interface for sync.
        const sync = c.wl_display_sync(@ptrCast(wrapper));
        c.wl_proxy_wrapper_destroy(wrapper);
        need(sync != null and c.wl_callback_add_listener(sync, &sync_listener, s) == 0);
        for (0..80) |_| {
            if (s.syncs >= wanted) break;
            s.pump();
        }
        need(s.syncs == wanted);
    }
};

// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland WM ping callback ABI.
fn ping(_: ?*anyopaque, wm: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(wm, serial);
}
const wm_listener: c.struct_xdg_wm_base_listener = .{ .ping = ping };
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland presentation clock callback ABI.
fn clockId(raw: ?*anyopaque, p: ?*c.struct_wp_presentation, clock: u32) callconv(.c) void {
    const s = context(State, raw);
    need(p == s.presentation and s.clock_events == 0);
    s.clock_events += 1;
    s.clock = @intCast(clock);
    var now: c.struct_timespec = undefined;
    need(c.clock_gettime(s.clock, &now) == 0);
}
const clock_listener: c.struct_wp_presentation_listener = .{ .clock_id = clockId };
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland output geometry callback ABI.
fn geometry(_: ?*anyopaque, _: ?*c.struct_wl_output, _: i32, _: i32, _: i32, _: i32, _: i32, _: [*c]const u8, _: [*c]const u8, _: i32) callconv(.c) void {}
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland output mode callback ABI.
fn mode(_: ?*anyopaque, _: ?*c.struct_wl_output, _: u32, _: i32, _: i32, _: i32) callconv(.c) void {}
const output_listener: c.struct_wl_output_listener = .{ .geometry = geometry, .mode = mode };

const Feedback = struct {
    state: *State = undefined,
    proxy_handle: ?*c.struct_wp_presentation_feedback = null,
    requested: u64 = 0,
    id: u32 = 0,
    frame: u32 = 0,
    generation: u32 = 0,
    image: u32 = 0,
    outputs: u32 = 0,
    terminal: u32 = 0,

    // zig-audit: acknowledge anyopaque
    // reason: Genuine libwayland feedback output callback ABI.
    fn output(raw: ?*anyopaque, p: ?*c.struct_wp_presentation_feedback, o: ?*c.struct_wl_output) callconv(.c) void {
        const f = context(Feedback, raw);
        need(f.proxy_handle == p and f.terminal == 0 and f.outputs == 0 and o == f.state.output);
        f.outputs += 1;
    }
    // zig-audit: acknowledge anyopaque
    // reason: Genuine libwayland feedback presented callback ABI.
    fn presented(raw: ?*anyopaque, p: ?*c.struct_wp_presentation_feedback, shi: u32, slo: u32, ns: u32, refresh: u32, qhi: u32, qlo: u32, flags: u32) callconv(.c) void {
        const f = context(Feedback, raw);
        need(f.proxy_handle == p and f.terminal == 0 and f.outputs == 1 and ns < 1000000000 and flags == 0);
        const seconds = @as(u64, shi) << 32 | slo;
        need(seconds <= std.math.maxInt(u64) / std.time.ns_per_s);
        const at = seconds * std.time.ns_per_s + ns;
        need(at >= f.requested and at <= clockNs(f.state.clock));
        f.terminal = 1;
        f.state.feedback_presented += 1;
        print(f.state.out, "{{\"actor\":\"red\",\"event\":\"wsi_presented\",\"t_ns\":{d},\"a\":{d},\"b\":{d},\"d\":{d},\"e\":{d},\"present_ns\":{d},\"refresh\":{d},\"sequence\":{d},\"flags\":{d},\"outputs\":{d}}}\n", .{ clockNs(c.CLOCK_MONOTONIC), f.frame, f.generation, f.image, f.id, at, refresh, @as(u64, qhi) << 32 | qlo, flags, f.outputs });
        c.wp_presentation_feedback_destroy(p);
        f.proxy_handle = null;
    }
    // zig-audit: acknowledge anyopaque
    // reason: Genuine libwayland feedback discarded callback ABI.
    fn discarded(raw: ?*anyopaque, p: ?*c.struct_wp_presentation_feedback) callconv(.c) void {
        const f = context(Feedback, raw);
        need(f.proxy_handle == p and f.terminal == 0 and f.outputs == 0);
        f.terminal = 2;
        f.state.feedback_discarded += 1;
        event(f.state.out, "wsi_discarded", f.frame, f.generation, f.image, f.id);
        c.wp_presentation_feedback_destroy(p);
        f.proxy_handle = null;
    }
    const listener: c.struct_wp_presentation_feedback_listener = .{ .sync_output = output, .presented = presented, .discarded = discarded };
    fn request(f: *Feedback, s: *State, frame: u32, generation: u32, image: u32) void {
        need(f.proxy_handle == null and f.terminal == 0 and s.clock_events == 1);
        f.state = s;
        f.requested = clockNs(s.clock);
        f.frame = frame;
        f.generation = generation;
        f.image = image;
        f.proxy_handle = c.wp_presentation_feedback(s.presentation, s.window);
        need(f.proxy_handle != null);
        f.id = c.wl_proxy_get_id(proxy(f.proxy_handle));
        need(c.wp_presentation_feedback_add_listener(f.proxy_handle, &listener, f) == 0);
        event(s.out, "wsi_request", frame, generation, image, f.id);
    }
};

// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland registry callback ABI.
fn global(raw: ?*anyopaque, r: ?*c.struct_wl_registry, id: u32, name: [*c]const u8, version: u32) callconv(.c) void {
    const s = context(State, raw);
    const iface = std.mem.span(name);
    if (std.mem.eql(u8, iface, "ext_session_lock_manager_v1")) {
        s.lock_global_seen = true;
    } else if (std.mem.eql(u8, iface, "wl_compositor")) {
        need(version >= 4 and s.compositor == null);
        s.compositor = bind(c.struct_wl_compositor, r, id, &c.wl_compositor_interface, 4);
    } else if (std.mem.eql(u8, iface, "wp_presentation")) {
        need(version >= 1 and s.presentation == null);
        s.presentation = bind(c.struct_wp_presentation, r, id, &c.wp_presentation_interface, 1);
        need(s.presentation != null and c.wp_presentation_add_listener(s.presentation, &clock_listener, s) == 0);
    } else if (std.mem.eql(u8, iface, "wl_output")) {
        need(version >= 1 and s.output == null);
        s.output = bind(c.struct_wl_output, r, id, &c.wl_output_interface, 1);
        need(s.output != null and c.wl_output_add_listener(s.output, &output_listener, s) == 0);
    } else if (std.mem.eql(u8, iface, "wl_shm")) {
        need(s.shm == null);
        s.shm = bind(c.struct_wl_shm, r, id, &c.wl_shm_interface, 1);
    } else if (std.mem.eql(u8, iface, "xdg_wm_base")) {
        need(s.wm == null);
        s.wm = bind(c.struct_xdg_wm_base, r, id, &c.xdg_wm_base_interface, 1);
        need(s.wm != null and c.xdg_wm_base_add_listener(s.wm, &wm_listener, s) == 0);
    } else if (std.mem.eql(u8, iface, "zwlr_layer_shell_v1")) {
        need(s.layer_shell == null);
        s.layer_shell = bind(c.struct_zwlr_layer_shell_v1, r, id, &c.zwlr_layer_shell_v1_interface, 1);
    }
}
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland registry removal callback ABI.
fn removed(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}
const registry_listener: c.struct_wl_registry_listener = .{ .global = global, .global_remove = removed };
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland XDG surface configure callback ABI.
fn xdgConfigure(raw: ?*anyopaque, x: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
    c.xdg_surface_ack_configure(x, serial);
    context(State, raw).window_configures += 1;
}
const xdg_listener: c.struct_xdg_surface_listener = .{ .configure = xdgConfigure };
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland XDG toplevel configure callback ABI.
fn topConfigure(raw: ?*anyopaque, _: ?*c.struct_xdg_toplevel, w: i32, h: i32, _: [*c]c.struct_wl_array) callconv(.c) void {
    const s = context(State, raw);
    need(w >= 0 and h >= 0 and w <= 4096 and h <= 4096);
    if (w != 0) s.width = @intCast(w);
    if (h != 0) s.height = @intCast(h);
}
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland XDG toplevel close callback ABI.
fn topClose(raw: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
    context(State, raw).closed = true;
}
const top_listener: c.struct_xdg_toplevel_listener = .{ .configure = topConfigure, .close = topClose };
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland layer surface configure callback ABI.
fn layerConfigure(raw: ?*anyopaque, l: ?*c.struct_zwlr_layer_surface_v1, serial: u32, w: u32, h: u32) callconv(.c) void {
    need((w == 128 or w == 0) and (h == 64 or h == 0));
    c.zwlr_layer_surface_v1_ack_configure(l, serial);
    context(State, raw).layer_configures += 1;
}
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland layer close callback ABI.
fn layerClosed(raw: ?*anyopaque, _: ?*c.struct_zwlr_layer_surface_v1) callconv(.c) void {
    context(State, raw).closed = true;
}
const layer_listener: c.struct_zwlr_layer_surface_v1_listener = .{ .configure = layerConfigure, .closed = layerClosed };
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland frame callback ABI.
fn frameDone(raw: ?*anyopaque, callback: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
    context(State, raw).frames += 1;
    c.wl_callback_destroy(callback);
}
const frame_listener: c.struct_wl_callback_listener = .{ .done = frameDone };
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland display sync callback ABI.
fn syncDone(raw: ?*anyopaque, callback: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
    context(State, raw).syncs += 1;
    c.wl_callback_destroy(callback);
}
const sync_listener: c.struct_wl_callback_listener = .{ .done = syncDone };
// zig-audit: acknowledge anyopaque
// reason: Genuine libwayland buffer release callback ABI.
fn release(raw: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.c) void {
    context(State, raw).releases += 1;
}
const buffer_listener: c.struct_wl_buffer_listener = .{ .release = release };

fn configure(s: *State) *c.struct_wl_registry {
    s.display = c.wl_display_connect(null);
    need(s.display != null);
    s.queue = c.wl_display_create_queue(s.display);
    need(s.queue != null);
    const registry = c.wl_display_get_registry(s.display);
    need(registry != null);
    c.wl_proxy_set_queue(proxy(registry), s.queue);
    need(c.wl_registry_add_listener(registry, &registry_listener, s) == 0);
    need(c.wl_display_roundtrip_queue(s.display, s.queue) >= 0);
    event(s.out, if (s.lock_global_seen) "lock_global_present" else "lock_global_absent", 0, 0, 0, 0);
    for (0..80) |_| {
        if (s.compositor != null and s.wm != null and s.shm != null and s.layer_shell != null and s.output != null and s.clock_events != 0) break;
        s.pump();
    }
    need(s.compositor != null and s.wm != null and s.shm != null and s.layer_shell != null and s.output != null and s.presentation != null and s.clock_events == 1);
    s.window = c.wl_compositor_create_surface(s.compositor);
    need(s.window != null);
    event(s.out, "wsi_observer", c.wl_proxy_get_id(proxy(s.presentation)), c.wl_proxy_get_id(proxy(s.window)), c.wl_proxy_get_id(proxy(s.output)), 0);
    s.xdg = c.xdg_wm_base_get_xdg_surface(s.wm, s.window);
    need(s.xdg != null and c.xdg_surface_add_listener(s.xdg, &xdg_listener, s) == 0);
    s.toplevel = c.xdg_surface_get_toplevel(s.xdg);
    need(s.toplevel != null and c.xdg_toplevel_add_listener(s.toplevel, &top_listener, s) == 0);
    c.xdg_toplevel_set_title(s.toplevel, "Snowman independent Vulkan WSI");
    c.xdg_toplevel_set_app_id(s.toplevel, "snowman-wsi-probe");
    c.wl_surface_commit(s.window);
    s.layer = c.wl_compositor_create_surface(s.compositor);
    need(s.layer != null);
    s.layer_role = c.zwlr_layer_shell_v1_get_layer_surface(s.layer_shell, s.layer, null, c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, "snowman-wsi-probe-layer");
    need(s.layer_role != null and c.zwlr_layer_surface_v1_add_listener(s.layer_role, &layer_listener, s) == 0);
    c.zwlr_layer_surface_v1_set_size(s.layer_role, 128, 64);
    c.zwlr_layer_surface_v1_set_anchor(s.layer_role, c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
    c.zwlr_layer_surface_v1_set_margin(s.layer_role, 16, 16, 0, 0);
    c.zwlr_layer_surface_v1_set_exclusive_zone(s.layer_role, -1);
    c.zwlr_layer_surface_v1_set_keyboard_interactivity(s.layer_role, c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
    c.wl_surface_commit(s.layer);
    for (0..80) |_| {
        if (s.window_configures != 0 and s.layer_configures != 0) break;
        s.pump();
    }
    need(s.window_configures != 0 and s.layer_configures != 0);
    return registry.?;
}

const Layer = struct {
    const bytes = 128 * 64 * 4;
    data: [*]u32,
    buffers: [2]?*c.struct_wl_buffer,

    fn init(s: *State) Layer {
        const fd = c.memfd_create("snowman-wsi-probe", c.MFD_CLOEXEC);
        need(fd >= 0 and c.ftruncate(fd, bytes * 2) == 0);
        const mapped = c.mmap(null, bytes * 2, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
        need(mapped != c.MAP_FAILED);
        // zig-audit: acknowledge ptr_cast
        // reason: Successful mmap supplies exactly the two XRGB8888 pixel spans.
        // zig-audit: acknowledge align_cast
        // reason: mmap supplies page-aligned storage.
        const data: [*]u32 = @ptrCast(@alignCast(mapped.?));
        @memset(data[0 .. bytes / 4], 0x0000ff00);
        @memset(data[bytes / 4 .. bytes / 2], 0x00ffff00);
        const pool = c.wl_shm_create_pool(s.shm, fd, bytes * 2);
        need(pool != null);
        var buffers: [2]?*c.struct_wl_buffer = undefined;
        for (&buffers, 0..) |*buffer, i| {
            buffer.* = c.wl_shm_pool_create_buffer(pool, @intCast(i * bytes), 128, 64, 128 * 4, c.WL_SHM_FORMAT_XRGB8888);
            need(buffer.* != null and c.wl_buffer_add_listener(buffer.*, &buffer_listener, s) == 0);
        }
        c.wl_shm_pool_destroy(pool);
        need(c.close(fd) == 0);
        return .{ .data = data, .buffers = buffers };
    }
    fn attach(layer: Layer, s: *State, step: u32) void {
        c.wl_surface_attach(s.layer, layer.buffers[step], 0, 0);
        c.wl_surface_damage_buffer(s.layer, 0, 0, 128, 64);
        c.wl_surface_commit(s.layer);
    }
    fn retire(layer: Layer, s: *State) void {
        c.zwlr_layer_surface_v1_destroy(s.layer_role);
        c.wl_surface_destroy(s.layer);
        for (layer.buffers) |buffer| c.wl_buffer_destroy(buffer);
        need(c.munmap(layer.data, bytes * 2) == 0);
        s.fence(1);
        need(s.releases == 2);
        event(s.out, "wsi_layer_retired", s.releases, s.syncs, 0, 0);
    }
};

fn fitExtent(caps: c.VkSurfaceCapabilitiesKHR, s: *State) c.VkExtent2D {
    const extent = if (caps.currentExtent.width == std.math.maxInt(u32)) c.VkExtent2D{ .width = s.width, .height = s.height } else caps.currentExtent;
    need(extent.width >= caps.minImageExtent.width and extent.height >= caps.minImageExtent.height and extent.width <= caps.maxImageExtent.width and extent.height <= caps.maxImageExtent.height);
    return extent;
}

const Renderer = struct {
    instance: c.VkInstance,
    surface: c.VkSurfaceKHR,
    physical: c.VkPhysicalDevice,
    family: u32,
    device: c.VkDevice,
    queue: c.VkQueue,
    extent: c.VkExtent2D,
    swapchain: c.VkSwapchainKHR,
    get_caps: c.PFN_vkGetPhysicalDeviceSurfaceCapabilities2KHR,
    get_domains: c.PFN_vkGetSwapchainTimeDomainPropertiesEXT,
    calibrate: c.PFN_vkGetCalibratedTimestampsKHR,
    stage_queries: c.VkPresentStageFlagsEXT,
    swci: c.VkSwapchainCreateInfoKHR,
    pool: c.VkCommandPool,
    commands: [flights]c.VkCommandBuffer,
    available: [flights]c.VkSemaphore,
    finished: [image_limit]c.VkSemaphore,
    fences: [flights]c.VkFence,
    swap_images: [image_limit]c.VkImage,
    ni: u32,

    fn init(s: *State, node: [:0]const u8) Renderer {
        const extensions = [_][*c]const u8{ c.VK_KHR_SURFACE_EXTENSION_NAME, c.VK_KHR_WAYLAND_SURFACE_EXTENSION_NAME, c.VK_KHR_GET_SURFACE_CAPABILITIES_2_EXTENSION_NAME };
        const app: c.VkApplicationInfo = .{ .sType = c.VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "Snowman independent Vulkan WSI", .apiVersion = c.VK_API_VERSION_1_1 };
        var instance: c.VkInstance = null;
        vk(c.vkCreateInstance(&.{ .sType = c.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app, .enabledExtensionCount = extensions.len, .ppEnabledExtensionNames = &extensions }, null, &instance));
        // zig-audit: acknowledge ptr_cast
        // reason: Exact Vulkan instance dispatch supplies the Wayland surface creator.
        const create: c.PFN_vkCreateWaylandSurfaceKHR = @ptrCast(c.vkGetInstanceProcAddr(instance, "vkCreateWaylandSurfaceKHR"));
        // zig-audit: acknowledge ptr_cast
        // reason: Exact Vulkan instance dispatch supplies the Wayland presentation query.
        const presentation: c.PFN_vkGetPhysicalDeviceWaylandPresentationSupportKHR = @ptrCast(c.vkGetInstanceProcAddr(instance, "vkGetPhysicalDeviceWaylandPresentationSupportKHR"));
        need(create != null and presentation != null);
        var surface: c.VkSurfaceKHR = null;
        vk(create.?(instance, &.{ .sType = c.VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR, .display = s.display, .surface = s.window }, null, &surface));
        var count: u32 = 0;
        vk(c.vkEnumeratePhysicalDevices(instance, &count, null));
        var physicals: [16]c.VkPhysicalDevice = undefined;
        need(count > 0 and count <= physicals.len);
        vk(c.vkEnumeratePhysicalDevices(instance, &count, &physicals));
        var st: c.struct_stat = undefined;
        need(c.stat(node.ptr, &st) == 0 and st.st_mode & c.S_IFMT == c.S_IFCHR);
        var physical: c.VkPhysicalDevice = null;
        var family: u32 = 0;
        for (physicals[0..count]) |p| {
            var drm: c.VkPhysicalDeviceDrmPropertiesEXT = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRM_PROPERTIES_EXT };
            var props: c.VkPhysicalDeviceProperties2 = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &drm };
            c.vkGetPhysicalDeviceProperties2(p, &props);
            if (drm.hasRender == 0 or drm.renderMajor != c.gnu_dev_major(st.st_rdev) or drm.renderMinor != c.gnu_dev_minor(st.st_rdev)) continue;
            need(physical == null);
            var n: u32 = 0;
            c.vkGetPhysicalDeviceQueueFamilyProperties(p, &n, null);
            var families: [64]c.VkQueueFamilyProperties = undefined;
            need(n > 0 and n <= families.len);
            c.vkGetPhysicalDeviceQueueFamilyProperties(p, &n, &families);
            for (families[0..n], 0..) |f, j| {
                var support: c.VkBool32 = 0;
                vk(c.vkGetPhysicalDeviceSurfaceSupportKHR(p, @intCast(j), surface, &support));
                if (f.queueFlags & c.VK_QUEUE_GRAPHICS_BIT != 0 and support != 0 and presentation.?(p, @intCast(j), s.display) != 0) {
                    physical = p;
                    family = @intCast(j);
                    break;
                }
            }
        }
        need(physical != null);
        var props: c.VkPhysicalDeviceProperties = undefined;
        c.vkGetPhysicalDeviceProperties(physical, &props);
        var timing_features: c.VkPhysicalDevicePresentTimingFeaturesEXT = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRESENT_TIMING_FEATURES_EXT };
        var features: c.VkPhysicalDeviceFeatures2 = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &timing_features };
        c.vkGetPhysicalDeviceFeatures2(physical, &features);
        need(timing_features.presentTiming != 0 and timing_features.presentAtAbsoluteTime != 0);
        timing_features.presentAtRelativeTime = c.VK_FALSE;
        // zig-audit: acknowledge ptr_cast
        // reason: Exact Vulkan instance dispatch supplies the surface capabilities query.
        const get_caps: c.PFN_vkGetPhysicalDeviceSurfaceCapabilities2KHR = @ptrCast(c.vkGetInstanceProcAddr(instance, "vkGetPhysicalDeviceSurfaceCapabilities2KHR"));
        need(get_caps != null and s.clock == c.CLOCK_MONOTONIC);
        const surface_info: c.VkPhysicalDeviceSurfaceInfo2KHR = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SURFACE_INFO_2_KHR, .surface = surface };
        var timing_caps: c.VkPresentTimingSurfaceCapabilitiesEXT = .{ .sType = c.VK_STRUCTURE_TYPE_PRESENT_TIMING_SURFACE_CAPABILITIES_EXT };
        var caps2: c.VkSurfaceCapabilities2KHR = .{ .sType = c.VK_STRUCTURE_TYPE_SURFACE_CAPABILITIES_2_KHR, .pNext = &timing_caps };
        vk(get_caps.?(physical, &surface_info, &caps2));
        need(timing_caps.presentTimingSupported != 0 and timing_caps.presentAtAbsoluteTimeSupported != 0);
        const caps = caps2.surfaceCapabilities;
        need(caps.supportedUsageFlags & c.VK_IMAGE_USAGE_TRANSFER_DST_BIT != 0 and caps.supportedCompositeAlpha & c.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR != 0);
        var nf: u32 = 0;
        vk(c.vkGetPhysicalDeviceSurfaceFormatsKHR(physical, surface, &nf, null));
        var formats: [128]c.VkSurfaceFormatKHR = undefined;
        need(nf > 0 and nf <= formats.len);
        vk(c.vkGetPhysicalDeviceSurfaceFormatsKHR(physical, surface, &nf, &formats));
        const format = for (formats[0..nf]) |f| {
            if ((f.format == c.VK_FORMAT_B8G8R8A8_UNORM or f.format == c.VK_FORMAT_R8G8B8A8_UNORM or f.format == c.VK_FORMAT_B8G8R8A8_SRGB or f.format == c.VK_FORMAT_R8G8B8A8_SRGB) and f.colorSpace == c.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR) break f;
        } else c.VkSurfaceFormatKHR{};
        need(format.format != c.VK_FORMAT_UNDEFINED);
        const extent = fitExtent(caps, s);
        const priority: f32 = 1.0;
        const qci: c.VkDeviceQueueCreateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = family, .queueCount = 1, .pQueuePriorities = &priority };
        const exts = [_][*c]const u8{ c.VK_KHR_SWAPCHAIN_EXTENSION_NAME, c.VK_KHR_PRESENT_ID_2_EXTENSION_NAME, c.VK_KHR_CALIBRATED_TIMESTAMPS_EXTENSION_NAME, c.VK_EXT_PRESENT_TIMING_EXTENSION_NAME };
        var device: c.VkDevice = null;
        vk(c.vkCreateDevice(physical, &.{ .sType = c.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci, .pNext = &timing_features, .enabledExtensionCount = exts.len, .ppEnabledExtensionNames = &exts }, null, &device));
        var queue: c.VkQueue = null;
        c.vkGetDeviceQueue(device, family, 0, &queue);
        const images = if (caps.maxImageCount != 0) @min(caps.minImageCount + 1, caps.maxImageCount) else caps.minImageCount + 1;
        const swci: c.VkSwapchainCreateInfoKHR = .{ .sType = c.VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR, .flags = c.VK_SWAPCHAIN_CREATE_PRESENT_TIMING_BIT_EXT, .surface = surface, .minImageCount = images, .imageFormat = format.format, .imageColorSpace = format.colorSpace, .imageExtent = extent, .imageArrayLayers = 1, .imageUsage = c.VK_IMAGE_USAGE_TRANSFER_DST_BIT, .imageSharingMode = c.VK_SHARING_MODE_EXCLUSIVE, .preTransform = caps.currentTransform, .compositeAlpha = c.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR, .presentMode = c.VK_PRESENT_MODE_FIFO_KHR, .clipped = c.VK_TRUE };
        var swapchain: c.VkSwapchainKHR = null;
        vk(c.vkCreateSwapchainKHR(device, &swci, null, &swapchain));
        // zig-audit: acknowledge ptr_cast
        // reason: Exact Vulkan device dispatch supplies the swapchain time-domain query.
        const get_domains: c.PFN_vkGetSwapchainTimeDomainPropertiesEXT = @ptrCast(c.vkGetDeviceProcAddr(device, "vkGetSwapchainTimeDomainPropertiesEXT"));
        // zig-audit: acknowledge ptr_cast
        // reason: Exact Vulkan instance dispatch supplies the calibratable-time-domain query.
        const get_calibratable: c.PFN_vkGetPhysicalDeviceCalibrateableTimeDomainsKHR = @ptrCast(c.vkGetInstanceProcAddr(instance, "vkGetPhysicalDeviceCalibrateableTimeDomainsKHR"));
        // zig-audit: acknowledge ptr_cast
        // reason: Exact Vulkan device dispatch supplies the calibrated timestamp query.
        const calibrate: c.PFN_vkGetCalibratedTimestampsKHR = @ptrCast(c.vkGetDeviceProcAddr(device, "vkGetCalibratedTimestampsKHR"));
        need(get_domains != null and get_calibratable != null and calibrate != null);
        var calibrated_count: u32 = 0;
        vk(get_calibratable.?(physical, &calibrated_count, null));
        var calibrated_types: [16]c.VkTimeDomainKHR = undefined;
        need(calibrated_count > 0 and calibrated_count <= calibrated_types.len);
        vk(get_calibratable.?(physical, &calibrated_count, &calibrated_types));
        need(std.mem.indexOfScalar(c.VkTimeDomainKHR, calibrated_types[0..calibrated_count], c.VK_TIME_DOMAIN_PRESENT_STAGE_LOCAL_EXT) != null);
        var ni: u32 = 0;
        vk(c.vkGetSwapchainImagesKHR(device, swapchain, &ni, null));
        need(ni > 0 and ni <= image_limit);
        var swap_images: [image_limit]c.VkImage = undefined;
        vk(c.vkGetSwapchainImagesKHR(device, swapchain, &ni, &swap_images));
        var pool: c.VkCommandPool = null;
        vk(c.vkCreateCommandPool(device, &.{ .sType = c.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .flags = c.VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, .queueFamilyIndex = family }, null, &pool));
        var commands: [flights]c.VkCommandBuffer = undefined;
        vk(c.vkAllocateCommandBuffers(device, &.{ .sType = c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .level = c.VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = flights }, &commands));
        var available: [flights]c.VkSemaphore = undefined;
        var finished: [image_limit]c.VkSemaphore = undefined;
        var fences: [flights]c.VkFence = undefined;
        for (&available, &fences) |*a, *f| {
            vk(c.vkCreateSemaphore(device, &.{ .sType = c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO }, null, a));
            vk(c.vkCreateFence(device, &.{ .sType = c.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, .flags = c.VK_FENCE_CREATE_SIGNALED_BIT }, null, f));
        }
        for (finished[0..ni]) |*f| vk(c.vkCreateSemaphore(device, &.{ .sType = c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO }, null, f));
        print(s.out, "{{\"actor\":\"red\",\"event\":\"wsi_device\",\"t_ns\":{d},\"a\":{d},\"b\":{d},\"d\":{d},\"e\":{d},\"width\":{d},\"height\":{d},\"vulkan_vendor\":{d},\"driver\":{d},\"format\":{d}}}\n", .{ clockNs(c.CLOCK_MONOTONIC), c.gnu_dev_major(st.st_rdev), c.gnu_dev_minor(st.st_rdev), family, ni, extent.width, extent.height, props.vendorID, props.driverVersion, format.format });
        need(extent.width == 640 and extent.height == 480);
        return .{ .instance = instance, .surface = surface, .physical = physical, .family = family, .device = device, .queue = queue, .extent = extent, .swapchain = swapchain, .get_caps = get_caps, .get_domains = get_domains, .calibrate = calibrate, .stage_queries = timing_caps.presentStageQueries, .swci = swci, .pool = pool, .commands = commands, .available = available, .finished = finished, .fences = fences, .swap_images = swap_images, .ni = ni };
    }

    fn resize(r: *Renderer, s: *State) void {
        const previous = s.window_configures;
        c.xdg_toplevel_set_maximized(s.toplevel);
        for (0..80) |_| {
            if (s.window_configures != previous and s.width == 1280 and s.height == 720) break;
            s.pump();
        }
        need(s.window_configures > previous and s.width == 1280 and s.height == 720);
        // Only the resize boundary retires the old generation.
        vk(c.vkDeviceWaitIdle(r.device));
        for (r.finished[0..r.ni]) |finished| c.vkDestroySemaphore(r.device, finished, null);
        const info: c.VkPhysicalDeviceSurfaceInfo2KHR = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SURFACE_INFO_2_KHR, .surface = r.surface };
        var timing_caps: c.VkPresentTimingSurfaceCapabilitiesEXT = .{ .sType = c.VK_STRUCTURE_TYPE_PRESENT_TIMING_SURFACE_CAPABILITIES_EXT };
        var caps2: c.VkSurfaceCapabilities2KHR = .{ .sType = c.VK_STRUCTURE_TYPE_SURFACE_CAPABILITIES_2_KHR, .pNext = &timing_caps };
        vk(r.get_caps.?(r.physical, &info, &caps2));
        need(timing_caps.presentTimingSupported != 0 and timing_caps.presentAtAbsoluteTimeSupported != 0);
        r.stage_queries = timing_caps.presentStageQueries;
        const next = fitExtent(caps2.surfaceCapabilities, s);
        need(next.width == s.width and next.height == s.height and (next.width != r.extent.width or next.height != r.extent.height));
        r.swci.imageExtent = next;
        r.swci.oldSwapchain = r.swapchain;
        var replacement: c.VkSwapchainKHR = null;
        vk(c.vkCreateSwapchainKHR(r.device, &r.swci, null, &replacement));
        c.vkDestroySwapchainKHR(r.device, r.swapchain, null);
        r.swapchain = replacement;
        r.extent = next;
        r.ni = 0;
        vk(c.vkGetSwapchainImagesKHR(r.device, r.swapchain, &r.ni, null));
        need(r.ni > 0 and r.ni <= image_limit);
        vk(c.vkGetSwapchainImagesKHR(r.device, r.swapchain, &r.ni, &r.swap_images));
        for (r.finished[0..r.ni]) |*f| vk(c.vkCreateSemaphore(r.device, &.{ .sType = c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO }, null, f));
        need(r.extent.width == 1280 and r.extent.height == 720 and r.ni < burst);
        event(s.out, "wsi_resize", r.extent.width, r.extent.height, r.ni, s.window_configures);
    }

    fn timeDomain(r: *Renderer) u64 {
        // Domain IDs belong to the current actual swapchain generation.
        var domains: c.VkSwapchainTimeDomainPropertiesEXT = .{ .sType = c.VK_STRUCTURE_TYPE_SWAPCHAIN_TIME_DOMAIN_PROPERTIES_EXT };
        var domain_counter: u64 = 0;
        vk(r.get_domains.?(r.device, r.swapchain, &domains, &domain_counter));
        var types: [16]c.VkTimeDomainKHR = undefined;
        var ids: [16]u64 = undefined;
        need(domains.timeDomainCount > 0 and domains.timeDomainCount <= types.len);
        domains.pTimeDomains = &types;
        domains.pTimeDomainIds = &ids;
        vk(r.get_domains.?(r.device, r.swapchain, &domains, &domain_counter));
        const index = std.mem.indexOfScalar(c.VkTimeDomainKHR, types[0..domains.timeDomainCount], c.VK_TIME_DOMAIN_PRESENT_STAGE_LOCAL_EXT);
        need(index != null and r.stage_queries & c.VK_PRESENT_STAGE_IMAGE_FIRST_PIXEL_OUT_BIT_EXT != 0);
        return ids[index.?];
    }

    fn targetTime(r: *Renderer, stage_domain: u64) u64 {
        const local: c.VkSwapchainCalibratedTimestampInfoEXT = .{ .sType = c.VK_STRUCTURE_TYPE_SWAPCHAIN_CALIBRATED_TIMESTAMP_INFO_EXT, .swapchain = r.swapchain, .presentStage = c.VK_PRESENT_STAGE_IMAGE_FIRST_PIXEL_OUT_BIT_EXT, .timeDomainId = stage_domain };
        const info: c.VkCalibratedTimestampInfoKHR = .{ .sType = c.VK_STRUCTURE_TYPE_CALIBRATED_TIMESTAMP_INFO_KHR, .pNext = &local, .timeDomain = c.VK_TIME_DOMAIN_PRESENT_STAGE_LOCAL_EXT };
        var local_ns: u64 = 0;
        var deviation: u64 = 0;
        const before = clockNs(c.CLOCK_MONOTONIC);
        vk(r.calibrate.?(r.device, 1, &info, &local_ns, &deviation));
        const after = clockNs(c.CLOCK_MONOTONIC);
        std.debug.print("WSI calibrated local={d} host={d}..{d} deviation={d}\n", .{ local_ns, before, after, deviation });
        // The independent verifier compares nanoseconds in CLOCK_MONOTONIC.
        // Refuse foreign epochs or uncertain calibration rather than infer it.
        need(local_ns >= before and local_ns <= after and deviation <= 1000000 and after - before <= 1000000);
        return local_ns + 250000000;
    }

    fn present(r: *Renderer, s: *State, feedback: *Feedback, frame_index: u32, step: u32, j: u32, count: u32, stage_domain: u64, uses: *[image_limit]u32, reuse: *u32) void {
        const slot = frame_index % flights;
        const command = r.commands[slot];
        vk(c.vkWaitForFences(r.device, 1, &r.fences[slot], c.VK_TRUE, 2000000000));
        var index: u32 = undefined;
        vk(c.vkAcquireNextImageKHR(r.device, r.swapchain, 2000000000, r.available[slot], null, &index));
        need(index < r.ni);
        if (uses[index] != 0) reuse.* += 1;
        uses[index] += 1;
        vk(c.vkResetFences(r.device, 1, &r.fences[slot]));
        vk(c.vkResetCommandBuffer(command, 0));
        vk(c.vkBeginCommandBuffer(command, &.{ .sType = c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = c.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT }));
        const range: c.VkImageSubresourceRange = .{ .aspectMask = c.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 };
        var barrier: c.VkImageMemoryBarrier = .{ .sType = c.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = c.VK_ACCESS_TRANSFER_WRITE_BIT, .oldLayout = c.VK_IMAGE_LAYOUT_UNDEFINED, .newLayout = c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, .srcQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED, .image = r.swap_images[index], .subresourceRange = range };
        c.vkCmdPipelineBarrier(command, c.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, c.VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, &barrier);
        const red = step != 0 and j % 2 == 1;
        const color: c.VkClearColorValue = .{ .float32 = .{ if (red) 1.0 else 0.0, 0.0, if (red) 0.0 else 1.0, 1.0 } };
        c.vkCmdClearColorImage(command, r.swap_images[index], c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &color, 1, &range);
        barrier.srcAccessMask = c.VK_ACCESS_TRANSFER_WRITE_BIT;
        barrier.dstAccessMask = 0;
        barrier.oldLayout = c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        barrier.newLayout = c.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
        c.vkCmdPipelineBarrier(command, c.VK_PIPELINE_STAGE_TRANSFER_BIT, c.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, null, 0, null, 1, &barrier);
        vk(c.vkEndCommandBuffer(command));
        const wait_stage: c.VkPipelineStageFlags = c.VK_PIPELINE_STAGE_TRANSFER_BIT;
        const submit: c.VkSubmitInfo = .{ .sType = c.VK_STRUCTURE_TYPE_SUBMIT_INFO, .waitSemaphoreCount = 1, .pWaitSemaphores = &r.available[slot], .pWaitDstStageMask = &wait_stage, .commandBufferCount = 1, .pCommandBuffers = &command, .signalSemaphoreCount = 1, .pSignalSemaphores = &r.finished[index] };
        vk(c.vkQueueSubmit(r.queue, 1, &submit, r.fences[slot]));
        if (j + 1 == count) {
            const frame = c.wl_surface_frame(s.window);
            need(frame != null and c.wl_callback_add_listener(frame, &frame_listener, s) == 0);
        }
        feedback.request(s, frame_index, step, index);
        var info: c.VkPresentInfoKHR = .{ .sType = c.VK_STRUCTURE_TYPE_PRESENT_INFO_KHR, .waitSemaphoreCount = 1, .pWaitSemaphores = &r.finished[index], .swapchainCount = 1, .pSwapchains = &r.swapchain, .pImageIndices = &index };
        const target = if (step != 0 and (j == 1 or j + 1 == count)) r.targetTime(stage_domain) else 0;
        const timing: c.VkPresentTimingInfoEXT = .{ .sType = c.VK_STRUCTURE_TYPE_PRESENT_TIMING_INFO_EXT, .targetTime = target, .timeDomainId = stage_domain, .targetTimeDomainPresentStage = c.VK_PRESENT_STAGE_IMAGE_FIRST_PIXEL_OUT_BIT_EXT };
        const timings: c.VkPresentTimingsInfoEXT = .{ .sType = c.VK_STRUCTURE_TYPE_PRESENT_TIMINGS_INFO_EXT, .swapchainCount = 1, .pTimingInfos = &timing };
        if (target != 0) info.pNext = &timings;
        vk(c.vkQueuePresentKHR(r.queue, &info));
        print(s.out, "{{\"actor\":\"red\",\"event\":\"wsi_submit\",\"t_ns\":{d},\"a\":{d},\"b\":{d},\"d\":{d},\"e\":{d},\"target_ns\":{d}}}\n", .{ clockNs(c.CLOCK_MONOTONIC), frame_index, step, index, feedback.id, target });
        need(c.wl_display_dispatch_queue_pending(s.display, s.queue) >= 0 and !s.closed);
    }

    fn finish(r: *Renderer) void {
        vk(c.vkDeviceWaitIdle(r.device));
        for (r.available, r.fences) |a, f| {
            c.vkDestroySemaphore(r.device, a, null);
            c.vkDestroyFence(r.device, f, null);
        }
        for (r.finished[0..r.ni]) |f| c.vkDestroySemaphore(r.device, f, null);
        c.vkDestroyCommandPool(r.device, r.pool, null);
        c.vkDestroySwapchainKHR(r.device, r.swapchain, null);
        c.vkDestroyDevice(r.device, null);
        c.vkDestroySurfaceKHR(r.instance, r.surface, null);
        c.vkDestroyInstance(r.instance, null);
    }
};

/// Exercise the actual driver WSI swapchain beside a separate CPU SHM layer.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    need(args.len == 3 and std.mem.eql(u8, args[1], "red"));
    var bytes: [1024]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &bytes);
    var s: State = .{ .out = &writer.interface };
    const registry = configure(&s);
    const layer = Layer.init(&s);
    var r = Renderer.init(&s, args[2]);
    var feedbacks: [total]Feedback = @splat(.{});
    var frame_index: u32 = 0;
    var reuse: u32 = 0;
    for (0..2) |step_usize| {
        const step: u32 = @intCast(step_usize);
        if (step != 0) r.resize(&s);
        const domain = r.timeDomain();
        layer.attach(&s, step);
        var uses: [image_limit]u32 = @splat(0);
        const count: u32 = if (step != 0) burst else 1;
        for (0..count) |j| {
            r.present(&s, &feedbacks[frame_index], frame_index, step, @intCast(j), count, domain, &uses, &reuse);
            frame_index += 1;
        }
        for (0..80) |_| {
            if (s.frames >= step + 1 and s.feedback_presented + s.feedback_discarded >= frame_index) break;
            s.pump();
        }
        need(s.frames == step + 1 and s.feedback_presented + s.feedback_discarded == frame_index);
        need(feedbacks[frame_index - 1].terminal == 1);
        if (step != 0) need(reuse >= burst - r.ni and reuse > 0);
        print(s.out, "{{\"actor\":\"red\",\"event\":\"wsi_batch\",\"t_ns\":{d},\"width\":{d},\"height\":{d},\"frames\":{d},\"a\":{d},\"b\":{d},\"d\":{d},\"e\":{d}}}\n", .{ clockNs(c.CLOCK_MONOTONIC), r.extent.width, r.extent.height, s.frames, step, s.feedback_presented, s.feedback_discarded, reuse });
        s.waitCommand(if (step != 0) 'r' else 'n');
    }
    need(frame_index == total);
    for (feedbacks) |f| need(f.terminal != 0 and f.proxy_handle == null);
    layer.retire(&s);
    s.waitCommand('q');
    r.finish();
    c.xdg_toplevel_destroy(s.toplevel);
    c.xdg_surface_destroy(s.xdg);
    c.wl_surface_destroy(s.window);
    // v1 layer-shell manager cannot send the later v3 destroy request.
    c.wl_proxy_destroy(proxy(s.layer_shell));
    c.wp_presentation_destroy(s.presentation);
    c.wl_output_destroy(s.output);
    c.xdg_wm_base_destroy(s.wm);
    c.wl_shm_destroy(s.shm);
    c.wl_compositor_destroy(s.compositor);
    s.fence(2);
    c.wl_registry_destroy(registry);
    c.wl_event_queue_destroy(s.queue);
    need(c.wl_display_flush(s.display) >= 0 or c.__errno_location().* == c.EAGAIN);
    need(c.wl_display_get_error(s.display) == 0);
    c.wl_display_disconnect(s.display);
    need(s.feedback_presented + s.feedback_discarded == total);
    event(s.out, "wsi_retired", total, s.releases, s.syncs, reuse);
}
