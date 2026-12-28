//! Independent libwayland toolkit fixture, never linked into the compositor.
//! The configured provider uses the dedicated private socket; only synthetic
//! input and exact fixture commands are used.
const std = @import("std");
const c = @import("provider_abi");
const Display = c.struct_wl_display;
const Registry = c.struct_wl_registry;
const Method = c.struct_zwp_input_method_v2;
const Keyboard = c.struct_zwp_virtual_keyboard_v1;

var seat0: ?*c.struct_wl_seat = null;
var manager: ?*c.struct_zwp_input_method_manager_v2 = null;
var key_manager: ?*c.struct_zwp_virtual_keyboard_manager_v1 = null;
var manager_count: u32 = 0;
var manager_global: u32 = 0;
var keyboard_global: u32 = 0;
var text_manager_count: u32 = 0;
var logfile: ?*c.FILE = null;
var active = false;
var context_present = false;
var serial: u32 = 0;

fn require(ok: bool, message: [:0]const u8) void {
    if (ok) return;
    if (c.fprintf(c.stderr, "fixture failure: %s\n", message.ptr) < 0) c.exit(2);
    c.exit(2);
}

fn eq(a: [*:0]const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.span(a), b);
}

fn line(file: ?*c.FILE, text: [:0]const u8) void {
    require(c.fputs(text.ptr, file) >= 0, "fixture output");
}

// zig-audit: acknowledge anyopaque
// reason: libwayland listener ABI; this fixture uses no context.
fn seatCaps(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: u32) callconv(.c) void {}
// zig-audit: acknowledge anyopaque
// reason: libwayland listener ABI; this fixture uses no context.
fn seatName(_: ?*anyopaque, seat: ?*c.struct_wl_seat, name: [*c]const u8) callconv(.c) void {
    if (eq(name, "seat0")) seat0 = seat;
}
const seat_events: c.struct_wl_seat_listener = .{ .capabilities = seatCaps, .name = seatName };

// zig-audit: acknowledge anyopaque
// reason: libwayland registry listener ABI; this fixture uses no context.
fn global(_: ?*anyopaque, r: ?*Registry, id: u32, iface: [*c]const u8, version: u32) callconv(.c) void {
    if (eq(iface, "wl_seat")) {
        require(version >= 2, "seat version");
        // zig-audit: acknowledge ptr_cast
        // reason: Bind returns a proxy implementing the exact requested seat interface.
        const seat: ?*c.struct_wl_seat = @ptrCast(c.wl_registry_bind(r, id, &c.wl_seat_interface, 2));
        require(seat != null and c.wl_seat_add_listener(seat, &seat_events, null) == 0, "seat listener");
    } else if (eq(iface, "zwp_input_method_manager_v2")) {
        require(manager == null and version == 1, "method manager version");
        // zig-audit: acknowledge ptr_cast
        // reason: Bind returns a proxy implementing the requested input method factory.
        manager = @ptrCast(c.wl_registry_bind(r, id, &c.zwp_input_method_manager_v2_interface, 1));
        manager_count += 1;
        manager_global = id;
    } else if (eq(iface, "zwp_virtual_keyboard_manager_v1")) {
        require(key_manager == null and version == 1, "keyboard manager version");
        // zig-audit: acknowledge ptr_cast
        // reason: Bind returns a proxy implementing the requested keyboard factory.
        key_manager = @ptrCast(c.wl_registry_bind(r, id, &c.zwp_virtual_keyboard_manager_v1_interface, 1));
        keyboard_global = id;
    } else if (eq(iface, "zwp_text_input_manager_v3")) {
        text_manager_count += 1;
    }
}
// zig-audit: acknowledge anyopaque
// reason: libwayland registry listener ABI; no context is used.
fn removed(_: ?*anyopaque, _: ?*Registry, _: u32) callconv(.c) void {}
const globals: c.struct_wl_registry_listener = .{ .global = global, .global_remove = removed };

// zig-audit: acknowledge anyopaque
// reason: libwayland method listener ABI; no context is used.
fn activate(_: ?*anyopaque, _: ?*Method) callconv(.c) void {
    active = true;
    line(logfile, "{\"event\":\"activate\"}\n");
}
// zig-audit: acknowledge anyopaque
// reason: libwayland method listener ABI; no context is used.
fn deactivate(_: ?*anyopaque, _: ?*Method) callconv(.c) void {
    active = false;
    line(logfile, "{\"event\":\"deactivate\"}\n");
}
// zig-audit: acknowledge anyopaque
// reason: libwayland method listener ABI; no context is used.
fn surrounding(_: ?*anyopaque, _: ?*Method, text: [*c]const u8, cursor: u32, anchor: u32) callconv(.c) void {
    const bytes = std.mem.span(text);
    require(!context_present and bytes.len <= 4000, "surrounding bounds");
    context_present = true;
    require(c.fprintf(logfile, "{\"event\":\"surrounding\",\"serial\":%u,\"cursor\":%u,\"anchor\":%u,\"hex\":\"", serial + 1, cursor, anchor) >= 0, "surrounding output");
    for (bytes) |byte| require(c.fprintf(logfile, "%02x", @as(c_uint, byte)) >= 0, "hex output");
    line(logfile, "\"}\n");
}
// zig-audit: acknowledge anyopaque
// reason: libwayland method listener ABI; no context is used.
fn cause(_: ?*anyopaque, _: ?*Method, _: u32) callconv(.c) void {}
// zig-audit: acknowledge anyopaque
// reason: libwayland method listener ABI; no context is used.
fn content(_: ?*anyopaque, _: ?*Method, _: u32, _: u32) callconv(.c) void {}
// zig-audit: acknowledge anyopaque
// reason: libwayland method listener ABI; no context is used.
fn done(_: ?*anyopaque, _: ?*Method) callconv(.c) void {
    serial += 1;
    require(c.fprintf(logfile, "{\"event\":\"done\",\"serial\":%u,\"active\":%s,\"context\":%s}\n", serial, @as([*:0]const u8, if (active) "true" else "false"), @as([*:0]const u8, if (context_present) "true" else "false")) >= 0, "done output");
    context_present = false;
}
// zig-audit: acknowledge anyopaque
// reason: libwayland method listener ABI; no context is used.
fn unavailable(_: ?*anyopaque, _: ?*Method) callconv(.c) void {
    require(false, "method unavailable");
}
const events: c.struct_zwp_input_method_v2_listener = .{
    .activate = activate,
    .deactivate = deactivate,
    .surrounding_text = surrounding,
    .text_change_cause = cause,
    .content_type = content,
    .done = done,
    .unavailable = unavailable,
};

fn pump(d: *Display) void {
    require(c.wl_display_dispatch_pending(d) >= 0 and c.wl_display_flush(d) >= 0, "dispatch pending");
    var p: c.struct_pollfd = .{ .fd = c.wl_display_get_fd(d), .events = c.POLLIN, .revents = 0 };
    const rc = c.poll(&p, 1, 20);
    require(rc >= 0 or c.__errno_location().* == c.EINTR, "poll");
    if (rc > 0) require(p.revents == c.POLLIN and c.wl_display_dispatch(d) >= 0, "dispatch");
}

fn modifierMask(map: *c.struct_xkb_keymap, name: [:0]const u8) u32 {
    const index = c.xkb_keymap_mod_get_index(map, name.ptr);
    require(index < 32, "modifier index");
    return @as(u32, 1) << @intCast(index);
}

fn tap(key: *Keyboard, code: u32) void {
    var ts: c.struct_timespec = undefined;
    require(c.clock_gettime(c.CLOCK_MONOTONIC, &ts) == 0, "clock");
    const time: u32 = @truncate(@as(u64, @intCast(ts.tv_sec)) * 1000 + @as(u64, @intCast(@divTrunc(ts.tv_nsec, 1_000_000))));
    c.zwp_virtual_keyboard_v1_key(key, time, code, 1);
    c.zwp_virtual_keyboard_v1_key(key, time, code, 0);
}

// Only the private fixture input source for the actual Fcitx Unicode addon.
fn fcitxKeys(d: *Display, key: *Keyboard, ctrl: u32, shift: u32, alt: u32) void {
    var buffer: [64]u8 = undefined;
    while (c.fgets(&buffer, buffer.len, c.stdin) != null) {
        // zig-audit: acknowledge ptr_cast
        // reason: Successful fgets terminates the bounded buffer.
        const command: [*:0]const u8 = @ptrCast(&buffer);
        if (eq(command, "a\n")) {
            tap(key, 30);
        } else if (eq(command, "unicode\n")) {
            c.zwp_virtual_keyboard_v1_modifiers(key, ctrl | shift, 0, 0, 0);
            tap(key, 22);
            c.zwp_virtual_keyboard_v1_modifiers(key, 0, 0, 0, 0);
            for ([_]u32{ 11, 11, 18, 10, 28 }) |code| tap(key, code);
        } else if (eq(command, "unicode-search\n")) {
            c.zwp_virtual_keyboard_v1_modifiers(key, ctrl | shift | alt, 0, 0, 0);
            tap(key, 22);
            c.zwp_virtual_keyboard_v1_modifiers(key, 0, 0, 0, 0);
            for ([_]u32{ 38, 30, 20, 23, 49 }) |code| tap(key, code);
        } else if (eq(command, "escape\n")) {
            tap(key, 1);
        } else if (eq(command, "quit\n")) {
            break;
        } else require(false, "unknown keyboard command");
        require(c.wl_display_roundtrip(d) >= 0, "key roundtrip");
        line(c.stdout, "PROCESSED\n");
        require(c.fflush(c.stdout) == 0, "key flush");
    }
    c.zwp_virtual_keyboard_v1_destroy(key);
    require(c.wl_display_roundtrip(d) >= 0, "key retirement roundtrip");
}

fn keyboard(d: *Display, compose: bool) void {
    require(manager_count == 0 and key_manager != null, "private keyboard globals");
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse c.exit(2);
    var names = std.mem.zeroes(c.struct_xkb_rule_names);
    names.layout = "us";
    const map = c.xkb_keymap_new_from_names(ctx, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse c.exit(2);
    const text = c.xkb_keymap_get_as_string(map, c.XKB_KEYMAP_FORMAT_TEXT_V1) orelse c.exit(2);
    const fd = c.memfd_create("snowman-gtk-ime-fixture", c.MFD_CLOEXEC);
    const size = std.mem.span(text).len + 1;
    require(fd >= 0 and c.write(fd, text, size) == @as(isize, @intCast(size)), "keyboard keymap write");
    const key = c.zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(key_manager, seat0) orelse c.exit(2);
    c.zwp_virtual_keyboard_v1_keymap(key, 1, fd, @intCast(size));
    require(c.wl_display_roundtrip(d) >= 0, "keymap roundtrip");
    require(c.close(fd) == 0, "keymap close");
    c.free(text);
    const ctrl = modifierMask(map, c.XKB_MOD_NAME_CTRL);
    const shift = modifierMask(map, c.XKB_MOD_NAME_SHIFT);
    const alt = modifierMask(map, c.XKB_MOD_NAME_ALT);
    c.xkb_keymap_unref(map);
    c.xkb_context_unref(ctx);
    line(c.stdout, "READY\n");
    require(c.fflush(c.stdout) == 0, "ready flush");
    if (compose) fcitxKeys(d, key, ctrl, shift, alt) else while (true) pump(d);
}

// Preserve the original isolated fixture's exact advertised-global refusal
// proof. The name is supplied by the admitted peer, never discovered or guessed.
fn restrictedRegistry(d: *Display, r: *Registry, mode: [:0]const u8, name: ?[:0]const u8) void {
    require(manager_count == 0 and manager == null and key_manager == null and text_manager_count == 1, "ordinary registry globals");
    if (eq(mode.ptr, "registry")) {
        require(name == null, "registry argument");
        line(c.stdout, "{\"ordinary_provider_globals_hidden\":true}\n");
        return;
    }
    const value = std.fmt.parseInt(u32, name orelse c.exit(2), 10) catch c.exit(2);
    require(value != 0, "global name");
    require(eq(mode.ptr, "force-ime") or eq(mode.ptr, "force-keyboard"), "registry mode");
    const requested: *const c.struct_wl_interface = if (eq(mode.ptr, "force-ime")) &c.zwp_input_method_manager_v2_interface else &c.zwp_virtual_keyboard_manager_v1_interface;
    // zig-audit: acknowledge ptr_cast
    // reason: The requested object is a libwayland proxy, used only for exact refusal proof.
    const proxy: ?*c.struct_wl_proxy = @ptrCast(c.wl_registry_bind(r, value, requested, 1));
    require(proxy != null, "requested proxy");
    // zig-audit: acknowledge ptr_cast
    // reason: The registry is a wl_proxy instance.
    const owner = c.wl_proxy_get_id(@ptrCast(r));
    require(c.wl_display_roundtrip(d) == -1 and c.wl_display_get_error(d) == c.EPROTO, "registry protocol refusal");
    var actual: [*c]const c.struct_wl_interface = null;
    var object: u32 = 0;
    const code = c.wl_display_get_protocol_error(d, &actual, &object);
    require(actual == &c.wl_registry_interface and object == owner and code == c.WL_DISPLAY_ERROR_INVALID_OBJECT, "exact registry refusal");
    require(c.printf("{\"forced_bind\":\"%s\",\"global\":%u,\"interface\":\"wl_registry\",\"object\":%u,\"code\":%u,\"errno\":%d}\n", requested.name, value, object, code, @as(c_int, c.EPROTO)) >= 0, "registry refusal output");
    c.wl_proxy_destroy(proxy);
}

fn provider(d: *Display, restricted: bool) void {
    require(manager_count == 1 and manager != null, "provider manager");
    logfile = c.fopen("/lab/logs/provider.jsonl", "w");
    require(logfile != null and c.setvbuf(logfile, null, c._IOLBF, 0) == 0, "provider log");
    const method = c.zwp_input_method_manager_v2_get_input_method(manager, seat0) orelse c.exit(2);
    require(c.zwp_input_method_v2_add_listener(method, &events, null) == 0, "method listener");
    require(c.wl_display_roundtrip(d) >= 0, "provider roundtrip");
    if (restricted) {
        require(key_manager != null and manager_global != 0 and keyboard_global != 0 and manager_global != keyboard_global and text_manager_count == 1, "restricted provider globals");
        require(c.fprintf(logfile, "{\"event\":\"ready\",\"manager_global\":%u,\"keyboard_global\":%u,\"pid\":%ld}\n", manager_global, keyboard_global, @as(c_long, c.getpid())) >= 0, "restricted ready");
        var survived = false;
        while (true) {
            pump(d);
            if (!survived and c.access("/lab/control/registry-survivor", c.F_OK) == 0) {
                require(c.wl_display_roundtrip(d) >= 0, "survivor roundtrip");
                line(logfile, "{\"event\":\"registry-survived\"}\n");
                survived = true;
            }
            if (survived and c.access("/lab/control/registry-retire", c.F_OK) == 0) {
                c.zwp_input_method_v2_destroy(method);
                require(c.wl_display_roundtrip(d) >= 0, "retire roundtrip");
                require(c.fclose(logfile) == 0, "log close");
                return;
            }
        }
    }
    line(logfile, "{\"event\":\"ready\"}\n");
    var seq: u32 = 1;
    while (true) {
        pump(d);
        var buffer: [128]u8 = undefined;
        const len = c.snprintf(&buffer, buffer.len, "/lab/control/%u", seq);
        require(len > 0 and len < buffer.len, "command path");
        const command = c.fopen(&buffer, "r") orelse {
            require(c.__errno_location().* == c.ENOENT, "command file");
            continue;
        };
        var before: u32 = undefined;
        var after: u32 = undefined;
        var delta: u32 = undefined;
        var insertion: [32]u8 = undefined;
        var preedit: [32]u8 = undefined;
        var extra: u8 = undefined;
        require(c.fscanf(command, "%u %u %u %31s %31s %c", &delta, &before, &after, &insertion, &preedit, &extra) == 5, "command grammar");
        require(c.fclose(command) == 0 and active, "active command");
        require(delta <= 1 and serial >= delta, "serial delta");
        const request_serial = serial - delta;
        if (before != 0 or after != 0) c.zwp_input_method_v2_delete_surrounding_text(method, before, after);
        // zig-audit: acknowledge ptr_cast
        // reason: fscanf's bounded %31s terminates the 32-byte token.
        const insertion_text: [*:0]const u8 = @ptrCast(&insertion);
        // zig-audit: acknowledge ptr_cast
        // reason: fscanf's bounded %31s terminates the 32-byte token.
        const preedit_text: [*:0]const u8 = @ptrCast(&preedit);
        if (eq(insertion_text, "accent")) c.zwp_input_method_v2_commit_string(method, "é") else if (eq(insertion_text, "X")) c.zwp_input_method_v2_commit_string(method, "X") else require(eq(insertion_text, "none"), "insert token");
        if (eq(preedit_text, "japanese")) c.zwp_input_method_v2_set_preedit_string(method, "日本", 0, 6) else require(eq(preedit_text, "none"), "preedit token");
        const at_send = serial;
        c.zwp_input_method_v2_commit(method, request_serial);
        require(c.wl_display_roundtrip(d) >= 0, "commit roundtrip");
        require(c.fprintf(logfile, "{\"event\":\"sent\",\"seq\":%u,\"serial\":%u,\"current_serial\":%u,\"before\":%u,\"after\":%u,\"insert\":\"%s\",\"preedit\":\"%s\"}\n", seq, request_serial, at_send, before, after, insertion_text, preedit_text) >= 0, "sent output");
        seq += 1;
    }
}

/// Retain the original provider/keyboard/registry modes and exact socket gate.
pub fn main(init: std.process.Init) void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    defer args.deinit();
    require(args.next() != null, "argv");
    const mode = args.next() orelse c.exit(2);
    const name = args.next();
    require(args.next() == null, "argv count");
    const restricted = eq(mode.ptr, "restricted-provider");
    const provider_mode = eq(mode.ptr, "provider") or restricted;
    const ordinary_registry = eq(mode.ptr, "registry") or eq(mode.ptr, "force-ime") or eq(mode.ptr, "force-keyboard");
    const compose = eq(mode.ptr, "fcitx-keys");
    const keyboard_mode = eq(mode.ptr, "keyboard") or compose;
    const socket = c.getenv("WAYLAND_SOCKET");
    require(if (provider_mode) name == null and socket != null and eq(socket, "3") else (ordinary_registry or (keyboard_mode and name == null)) and socket == null, "fixture socket authority");
    const d = c.wl_display_connect(null) orelse c.exit(2);
    defer c.wl_display_disconnect(d);
    const r = c.wl_display_get_registry(d) orelse c.exit(2);
    require(c.wl_registry_add_listener(r, &globals, null) == 0, "registry listener");
    require(c.wl_display_roundtrip(d) >= 0 and c.wl_display_roundtrip(d) >= 0 and seat0 != null, "registry seat roundtrip");
    if (ordinary_registry) return restrictedRegistry(d, r, mode, name);
    if (keyboard_mode) return keyboard(d, compose);
    require(provider_mode, "provider mode");
    provider(d, restricted);
}
