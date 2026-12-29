//! Disposable private libwayland protocol probe. No authentication or credentials.
const c = @import("lock_admission_abi");

const Discovery = struct {
    display: ?*c.struct_wl_display = null,
    registry: ?*c.struct_wl_registry = null,
    lock_global: u32 = 0,
    lock_count: c_uint = 0,
    compositor_count: c_uint = 0,

    // zig-audit: acknowledge anyopaque
    // reason: The libwayland registry callback ABI supplies the registration context.
    fn global(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
        // zig-audit: acknowledge ptr_cast
        // reason: Discovery.connect registers this exact Discovery pointer.
        // zig-audit: acknowledge align_cast
        // reason: The pointer remains aligned Discovery storage for the registry lifetime.
        const self: *Discovery = @ptrCast(@alignCast(data));
        if (c.strcmp(interface, "ext_session_lock_manager_v1") == 0) {
            if (version != 1) c.exit(10);
            self.lock_global = name;
            self.lock_count += 1;
        } else if (c.strcmp(interface, "wl_compositor") == 0) {
            self.compositor_count += 1;
        }
    }

    // zig-audit: acknowledge anyopaque
    // reason: The unused registry removal callback retains libwayland’s declared ABI.
    fn removed(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}

    const listener: c.struct_wl_registry_listener = .{ .global = global, .global_remove = removed };

    fn connect(self: *Discovery) void {
        self.* = .{};
        self.display = c.wl_display_connect(null) orelse c.exit(11);
        self.registry = c.wl_display_get_registry(self.display);
        if (self.registry == null or
            c.wl_registry_add_listener(self.registry, &listener, self) != 0 or
            c.wl_display_roundtrip(self.display) < 0 or self.compositor_count != 1)
            c.exit(12);
    }

    fn disconnect(self: *Discovery) void {
        c.wl_display_disconnect(self.display);
        self.display = null;
    }

    fn requireHidden(self: *const Discovery) void {
        if (self.lock_count != 0) c.exit(13);
    }
};

// zig-audit: acknowledge anyopaque
// reason: The lock event callback receives the registered decision pointer.
fn locked(data: ?*anyopaque, _: ?*c.struct_ext_session_lock_v1) callconv(.c) void {
    // zig-audit: acknowledge ptr_cast
    // reason: The lock listener registration supplies the exact decision integer.
    // zig-audit: acknowledge align_cast
    // reason: That integer retains its original stack alignment.
    const decision: *c_int = @ptrCast(@alignCast(data));
    if (decision.* != 0) c.exit(42);
    decision.* = 1;
}

// zig-audit: acknowledge anyopaque
// reason: The lock event callback receives the registered decision pointer.
fn finished(data: ?*anyopaque, _: ?*c.struct_ext_session_lock_v1) callconv(.c) void {
    // zig-audit: acknowledge ptr_cast
    // reason: The lock listener registration supplies the exact decision integer.
    // zig-audit: acknowledge align_cast
    // reason: That integer retains its original stack alignment.
    const decision: *c_int = @ptrCast(@alignCast(data));
    if (decision.* != 0) c.exit(42);
    decision.* = -1;
}

const lock_listener: c.struct_ext_session_lock_v1_listener = .{ .locked = locked, .finished = finished };

// Report only fixture-owned protocol observations, never credentials.
fn mark(message: [*c]const u8) void {
    // zig-audit: acknowledge discard
    // reason: The durable report path is checked separately; preserve best-effort stderr diagnostics.
    _ = c.fprintf(c.stderr, "%s\n", message);
    if (c.getenv("SNOWMAN_LOCK_PROBE_REPORT")) |path| {
        const report = c.fopen(path, "a") orelse c.exit(43);
        if (c.fprintf(report, "%s\n", message) < 0 or c.fclose(report) != 0)
            c.exit(43);
    }
}

/// Preserve the independent probe's argument and exit-status contract.
pub export fn main(argc: c_int, argv: [*][*:0]u8) c_int {
    var d: Discovery = .{};
    if (argc == 2 and c.strcmp(argv[1], "check") == 0) {
        if (c.getenv("WAYLAND_SOCKET") != null) return 20;
        d.connect();
        d.requireHidden();
        // zig-audit: acknowledge discard
        // reason: The subsequent fixture report is the required wire observation, as in the original probe.
        _ = c.puts("LOCK_PROBE_ORDINARY_HIDDEN");
        mark("LOCK_PROBE_ORDINARY_HIDDEN");
        d.disconnect();
        return 0;
    }
    if (argc == 3 and c.strcmp(argv[1], "bind") == 0) {
        if (c.getenv("WAYLAND_SOCKET") != null) return 21;
        d.connect();
        d.requireHidden();
        const id: u32 = @truncate(c.strtoul(argv[2], null, 10));
        if (id == 0) return 22;
        const obj = c.wl_registry_bind(d.registry, id, &c.ext_session_lock_manager_v1_interface, 1) orelse return 23;
        // zig-audit: acknowledge ptr_cast
        // reason: A libwayland registry proxy has the common wl_proxy identity ABI.
        const owner = c.wl_proxy_get_id(@ptrCast(d.registry));
        const rc = c.wl_display_roundtrip(d.display);
        const err = c.wl_display_get_error(d.display);
        var iface: [*c]const c.struct_wl_interface = null;
        var resource: u32 = 0;
        const code = c.wl_display_get_protocol_error(d.display, &iface, &resource);
        const refused_text: [*c]const u8 = if (rc < 0) "true" else "false";
        const resource_name: [*c]const u8 = if (iface != null) iface.*.name else "none";
        // zig-audit: acknowledge discard
        // reason: The exact protocol refusal determines exit status; stdout remains diagnostic.
        _ = c.printf("{\"refused\":%s,\"protocol_code\":%u,\"resource\":\"%s\"}\n", refused_text, code, resource_name);
        const refused = rc < 0 and err == c.EPROTO and iface == &c.wl_registry_interface and
            resource == owner and code == c.WL_DISPLAY_ERROR_INVALID_OBJECT;
        // zig-audit: acknowledge ptr_cast
        // reason: wl_registry_bind returns the opaque libwayland proxy being destroyed.
        c.wl_proxy_destroy(@ptrCast(obj));
        d.disconnect();
        return if (refused) 0 else 24;
    }
    if (argc != 1) return 25;
    const socket = c.getenv("WAYLAND_SOCKET");
    if (socket == null) {
        d.connect();
        d.requireHidden();
        mark("LOCK_PROBE_RESTART_WITHOUT_CAPABILITY");
        d.disconnect();
        return 0;
    }
    if (c.strcmp(socket, "3") != 0) return 26;
    d.connect();
    if (d.lock_count != 1) return 27;
    // zig-audit: acknowledge ptr_cast
    // reason: The bind selects the exact ext-session-lock manager interface.
    var manager: ?*c.struct_ext_session_lock_manager_v1 = @ptrCast(c.wl_registry_bind(d.registry, d.lock_global, &c.ext_session_lock_manager_v1_interface, 1));
    if (manager == null or c.wl_display_roundtrip(d.display) < 0) return 28;
    var global_marker: [64]u8 = undefined;
    // zig-audit: acknowledge discard
    // reason: The fixed 64-byte marker accommodates the literal and any u32 global ID.
    _ = c.snprintf(&global_marker, global_marker.len, "LOCK_PROBE_PROVIDER_GLOBAL %u", d.lock_global);
    mark(&global_marker);

    // The ordinary executable exercises one lock and release over the inherited
    // connection. The isolated in-process X11 fixture borrows its private FIFO.
    var sequence = "L\nU\n".*;
    const display = c.getenv("WAYLAND_DISPLAY");
    const fixture_control = c.getppid() == 1 and display != null and c.strcmp(display, "private-lock-fixture") == 0;
    const control_path = c.getenv("SNOWMAN_LOCK_PROBE_CONTROL");
    const control = (if (control_path != null) c.fopen(control_path, "r") else if (!fixture_control)
        c.fmemopen(&sequence, sequence.len, "r")
    else
        c.fopen("/lab/control", "r")) orelse return 29;

    var lock: ?*c.struct_ext_session_lock_v1 = null;
    var decision: c_int = 0;
    var line: [16]u8 = undefined;
    while (c.fgets(&line, line.len, control) != null) {
        if (c.strcmp(&line, "L\n") == 0) {
            if (lock != null or manager == null) return 30;
            decision = 0;
            lock = c.ext_session_lock_manager_v1_lock(manager);
            if (lock == null or c.ext_session_lock_v1_add_listener(lock, &lock_listener, &decision) != 0) return 31;
            if (c.wl_display_flush(d.display) < 0) return 32;
            while (decision == 0) {
                if (c.wl_display_dispatch(d.display) < 0) return 33;
            }
            if (decision != 1) return 34;
            mark("LOCK_PROBE_LOCKED");
        } else if (c.strcmp(&line, "U\n") == 0) {
            if (lock == null) return 35;
            c.ext_session_lock_v1_unlock_and_destroy(lock);
            lock = null;
            if (c.wl_display_roundtrip(d.display) < 0) return 36;
            mark("LOCK_PROBE_UNLOCKED");
        } else if (c.strcmp(&line, "R\n") == 0) {
            if (lock == null) return 37;
            const pid = c.fork();
            if (pid < 0) return 38;
            if (pid > 0) c._exit(0);
            // Keep the peer alive beyond direct-child reap. Do not unlock.
            var pollfd: c.struct_pollfd = .{
                .fd = c.wl_display_get_fd(d.display),
                .events = c.POLLIN | c.POLLHUP | c.POLLERR,
                .revents = 0,
            };
            const rc = c.poll(&pollfd, 1, 5000);
            if (rc <= 0 or pollfd.revents & (c.POLLHUP | c.POLLERR) == 0) {
                // zig-audit: acknowledge discard
                // reason: The descendant exits with refusal independently of diagnostic output.
                _ = c.fprintf(c.stderr, "LOCK_PROBE_PEER_NOT_REVOKED %d\n", @as(c_int, pollfd.revents));
                c._exit(39);
            }
            mark("LOCK_PROBE_PEER_REVOKED");
            d.disconnect();
            c._exit(0);
        } else if (c.strcmp(&line, "D\n") == 0) {
            if (lock == null) return 40;
            d.disconnect();
            lock = null;
            manager = null;
            // Reconnect as the same process on the ordinary socket.
            // zig-audit: acknowledge discard
            // reason: Preserve the original probe; subsequent ordinary registry discovery must prove the global hidden.
            _ = c.unsetenv("WAYLAND_SOCKET");
            d.connect();
            d.requireHidden();
            mark("LOCK_PROBE_SAME_PROCESS_RECONNECT_HIDDEN");
        } else if (c.strcmp(&line, "Q\n") == 0) {
            break;
        } else {
            return 41;
        }
    }
    // zig-audit: acknowledge discard
    // reason: Control is an input stream; the original probe retires it then disconnects.
    _ = c.fclose(control);
    d.disconnect();
    return 0;
}
