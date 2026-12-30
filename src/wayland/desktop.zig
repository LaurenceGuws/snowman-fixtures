//! A small real Wayland GUI actor. All wire, SHM and frame ownership comes from
//! the pinned zig-wayland-native package, not libwayland C bindings.
const std = @import("std");
const linux = std.os.linux;
const Connection = @import("wayland-client").Connection;
const present = @import("wayland-present");
const protocol = @import("wayland-protocols");
const wl = protocol.wl;
const xdg = protocol.xdg;
const zwp = protocol.zwp;
const zwlr = protocol.zwlr;
const ext = protocol.ext;
const zxdg = protocol.zxdg;
const wp = protocol.wp;

const Role = enum {
    toplevel,
    background,
    overlay,
    panel,
    foreign_parent,
    commit_timing,
    fifo,
    content_hint,
    tagged,
    decorated,
    decorated_wait,
    decoration_wait,
    bounds_initial,
};
const FullscreenContent = enum { normal, small, transparent };
// Only this disposable fixture exchanges its opaque export handle.
const ForeignParent = struct {
    path: []const u8,
    exporter: ?zxdg.ExporterV2 = null,
    importer: ?zxdg.ImporterV2 = null,
    exported: ?zxdg.ExportedV2 = null,
    imported: ?zxdg.ImportedV2 = null,
    handle: [33]u8 = @splat(0),
    received: bool = false,
    invalidated: u32 = 0,

    fn on_handle(self: *ForeignParent, _: *Connection, _: zxdg.ExportedV2, event: zxdg.ExportedV2.Event) !void {
        if (self.received or event.handle.handle.len != 32) return error.ForeignHandleLength;
        @memcpy(self.handle[0..32], event.handle.handle);
        self.received = true;
    }

    fn on_invalidated(self: *ForeignParent, _: *Connection, _: zxdg.ImportedV2, _: zxdg.ImportedV2.Event) !void {
        self.invalidated += 1;
        if (self.invalidated != 1) return error.DuplicateForeignInvalidation;
    }
};

const TimingProbe = struct {
    manager: ?wp.CommitTimingManagerV1 = null,
    fifo_manager: ?wp.FifoManagerV1 = null,
    fifo_mode: bool = false,
    fifo_feedbacks: [2]?wp.PresentationFeedback = @splat(null),
    fifo_receipts: usize = 0,
    fifo_last_time: u64 = 0,
    presentation: ?wp.Presentation = null,
    clock_ready: bool = false,
    target: u64 = 0,
    presented: bool = false,
    feedback_only_start: u64 = 0,
    feedback_only_presented: bool = false,
};

const Related = struct {
    state: State,
    surface: wl.Surface,
    role: xdg.Surface,
    top: ?xdg.Toplevel,
    dialog: ?xdg.DialogV1 = null,
    pool: *present.BufferPool,
    presenter: *present.Presenter,
};

const BoundsChild = struct {
    surface: wl.Surface,
    role: wl.Subsurface,
    pool: *present.BufferPool,
    presenter: *present.Presenter,
};

// The depth fixture deliberately exercises the public runtime budget
// and one excess role without importing the compositor's policy.

// Bounded popup resources live at stable addresses within the actor.
const XdgPopup = struct {
    owner: *State,
    rgb: u32,
    dismissed: bool = false,
    surface: wl.Surface,
    base: xdg.Surface,
    role: ?xdg.Popup,
    pool: *present.BufferPool,
    presenter: *present.Presenter,
    rect: [4]i32 = @splat(0),
    serial: u32 = 0,
    acknowledged: bool = false,
    committed_size: [2]i32 = @splat(0),
    geometry_frame_pending: bool = false,
    watch_reactive: bool = false,
    watch_reposition: bool = false,
    watch_reposition_batch: bool = false,
    // Terminal malformed request: retain acceptance/rejection at the
    // roundtrip, rather than applying or acknowledging new geometry.
    observe_invalid_reposition: bool = false,
};

const Configure = struct {
    serial: u32,
    width: u32,
    height: u32,
    fullscreen: bool,
    maximized: bool,
};

const State = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    xdg_surface: ?xdg.Surface = null,
    shell_registry: ?wl.Registry = null,
    shell_global: ?u32 = null,
    lifecycle_exit: ?u8 = null,
    xdg_positioner: ?xdg.Positioner = null,
    xdg_popups: [2]?XdgPopup = @splat(null),
    subcompositor: ?wl.Subcompositor = null,
    bounds_child: ?BoundsChild = null,
    bounds_frame_pending: bool = false,
    hold_configure: bool = false,
    epoch_slot: ?u8 = null,
    held_configures: [8]Configure = undefined,
    held_count: u8 = 0,
    configure_states: u32 = 0,
    selected_configure: ?Configure = null,
    related: [2]?*Related = @splat(null),
    lock_global_seen: bool = false,
    workspace_global: ?u32 = null,
    idle_manager: ?zwp.IdleInhibitManagerV1 = null,
    idle_notifier_v1: ?ext.IdleNotifierV1 = null,
    idle_notifier_v2: ?ext.IdleNotifierV1 = null,
    decoration_manager: ?zxdg.DecorationManagerV1 = null,
    dialog_manager: ?xdg.WmDialogV1 = null,
    tag_watch: bool = false,
    tag_manager: ?xdg.ToplevelTagManagerV1 = null,
    content_hint_watch: bool = false,
    content_type_manager: ?wp.ContentTypeManagerV1 = null,
    content_type: ?wp.ContentTypeV1 = null,
    decoration: ?zxdg.ToplevelDecorationV1 = null,
    decoration_events: u32 = 0,
    decoration_mode: u32 = 0,
    decoration_ack_mode: u32 = 0,
    pause_paint: bool = false,
    main_pool: ?*present.BufferPool = null,
    foreign_global: ?u32 = null,
    foreign_parent: ?ForeignParent = null,
    timing_probe: ?TimingProbe = null,

    compositor: ?wl.Compositor = null,
    core_advertised: u32 = 0,
    core_frames: [4]?wl.Callback = @splat(null),
    core_frames_requested: u8 = 0,
    core_frames_done: u8 = 0,
    core_frame_completed: [4]bool = @splat(false),
    popup_shm: ?*present.Shm = null,
    shm: ?wl.Shm = null,
    shell: ?xdg.WmBase = null,
    // A presenter may retain one frame callback across a later configure
    // and commit. Preserve the commit which requested that callback.
    layer_frame: ?struct {
        serial: u32,
        width: u32,
        height: u32,
        buffer_width: u32,
        buffer_height: u32,
        commits: u32,
    } = null,
    layer_shell: ?zwlr.LayerShellV1 = null,
    layer_surface: ?zwlr.LayerSurfaceV1 = null,
    retain_closed_layer: bool = false,
    closed_layer: bool = false,
    seat: ?wl.Seat = null,
    seat_name: []const u8 = "seat0",
    seat_caps: [16]struct {
        global: ?u32 = null,
        seat: ?wl.Seat = null,
        caps: wl.Seat.Capability = .{},
        name_known: bool = false,
    } = @splat(.{}),
    surface: ?wl.Surface = null,
    keyboard: ?wl.Keyboard = null,
    pointer: ?wl.Pointer = null,
    keyboard_focused: bool = false,
    pointer_focused: bool = false,
    popup_input_watch: bool = false,
    popup_pointer_surface: u32 = 0,
    popup_button_serial: u32 = 0,
    keyboard_manager: ?zwp.VirtualKeyboardManagerV1 = null,
    pointer_manager: ?zwlr.VirtualPointerManagerV1 = null,
    virtual_keyboard: ?zwp.VirtualKeyboardV1 = null,
    virtual_pointer: ?zwlr.VirtualPointerV1 = null,
    actor: []const u8,
    rgb: u32,
    width: u32 = 640,
    height: u32 = 480,
    pending_maximized: bool = false,
    maximized: bool = false,
    pending_fullscreen: bool = false,
    fullscreen: bool = false,
    configured: bool = false,
    needs_paint: bool = false,
    running: bool = true,
    configures: u32 = 0,
    frames: u32 = 0,
    xdg_version: u32 = 0,
    advertised_xdg_version: u32 = 0,
    ack_serial: u32 = 0,
    preferred_output_null: bool = false,
    fullscreen_content: FullscreenContent = .normal,
    buffer_width: u32 = 0,
    buffer_height: u32 = 0,
    buffer_transparent: bool = false,
};

fn monotonicNs() u64 {
    var now: linux.timespec = undefined;
    if (std.posix.errno(linux.clock_gettime(.MONOTONIC, &now)) != .SUCCESS) return 0;
    return @as(u64, @intCast(now.sec)) * 1_000_000_000 + @as(u64, @intCast(now.nsec));
}

fn writeLine(bytes: []const u8) void {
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

fn record(state: *const State, event: []const u8) void {
    const frame = if (std.mem.eql(u8, event, "frame_done")) state.layer_frame else null;
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(
        &buf,
        "{{\"t_ns\":{d},\"actor\":\"{s}\",\"event\":\"{s}\",\"width\":{d},\"height\":{d},\"fullscreen\":{},\"maximized\":{},\"pending_fullscreen\":{},\"configures\":{d},\"frames\":{d},\"xdg_version\":{d},\"advertised_xdg_version\":{d},\"ack_serial\":{d},\"preferred_output_null\":{},\"buffer_width\":{d},\"buffer_height\":{d},\"buffer_transparent\":{},\"state_bits\":{d}}}\n",
        .{ monotonicNs(), state.actor, event, if (frame) |f| f.width else state.width, if (frame) |f| f.height else state.height, state.fullscreen, state.maximized, state.pending_fullscreen, if (frame) |f| f.commits else state.configures, state.frames, state.xdg_version, state.advertised_xdg_version, if (frame) |f| f.serial else state.ack_serial, state.preferred_output_null, if (frame) |f| f.buffer_width else state.buffer_width, if (frame) |f| f.buffer_height else state.buffer_height, state.buffer_transparent, state.configure_states },
        // zig-audit: acknowledge catch_unreachable
        // reason: Fixed JSON fields, bounded actor names and a 512-byte output buffer bound the serialized line.
    ) catch unreachable;
    writeLine(line);
}

fn protocolError(state: *const State, conn: *Connection) void {
    const fault = conn.protocolError() orelse return;
    const interface = if (fault.interface) |i| i.name else "unknown";
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(
        &buf,
        "{{\"t_ns\":{d},\"actor\":\"{s}\",\"event\":\"protocol_error\",\"interface\":\"{s}\",\"code\":{d},\"object_id\":{d},\"errno\":71}}\n",
        .{ monotonicNs(), state.actor, interface, fault.code, @backingInt(fault.object) },
        // zig-audit: acknowledge catch_unreachable
        // reason: Fixed JSON fields, bounded actor names and a 512-byte output buffer bound the serialized line.
    ) catch unreachable;
    writeLine(line);
}

fn onRegistry(state: *State, conn: *Connection, registry: wl.Registry, event: wl.Registry.Event) !void {
    const global = switch (event) {
        .global => |g| g,
        .global_remove => |removed| {
            for (&state.seat_caps) |*slot| {
                if (slot.global != removed.name) continue;
                const seat = slot.seat orelse return error.UnknownFixtureSeat;
                if (state.seat != null and state.seat.?.id == seat.id) return error.SelectedSeatRemoved;
                try conn.clearListener(seat);
                try seat.release(conn.requests());
                slot.* = .{};
                break;
            }
            return;
        },
    };
    const s = conn.requests();
    if (std.mem.eql(u8, global.interface, "wl_compositor")) {
        state.core_advertised = global.version;
        state.compositor = try registry.bind(s, global.name, wl.Compositor, @min(global.version, 4));
    } else if (std.mem.eql(u8, global.interface, "wl_subcompositor")) {
        state.subcompositor = try registry.bind(s, global.name, wl.Subcompositor, 1);
    } else if (std.mem.eql(u8, global.interface, "wl_shm")) {
        state.shm = try registry.bind(s, global.name, wl.Shm, 1);
    } else if (std.mem.eql(u8, global.interface, "xdg_wm_base")) {
        // Preserve the compositor-advertised version separately from the
        // client-selected binding; both are evidence, neither is assumed.
        state.shell_registry = registry;
        state.shell_global = global.name;
        state.advertised_xdg_version = global.version;
        if (global.version < 3) return error.UnsupportedFixtureVersion;
        state.xdg_version = 3;
        state.shell = try registry.bind(s, global.name, xdg.WmBase, state.xdg_version);
    } else if (std.mem.eql(u8, global.interface, "ext_session_lock_manager_v1")) {
        if (global.version != 1 or state.lock_global_seen) return error.LockGlobalMismatch;
        state.lock_global_seen = true;
    } else if (std.mem.eql(u8, global.interface, "ext_workspace_manager_v1")) {
        if (global.version != 1 or state.workspace_global != null) return error.WorkspaceGlobalMismatch;
        state.workspace_global = global.name;
    } else if (std.mem.eql(u8, global.interface, "zwp_idle_inhibit_manager_v1")) {
        if (global.version != 1 or state.idle_manager != null) return error.InvalidIdleInhibitVersion;
        state.idle_manager = try registry.bind(s, global.name, zwp.IdleInhibitManagerV1, 1);
    } else if (std.mem.eql(u8, global.interface, "ext_idle_notifier_v1")) {
        if (global.version != 2 or state.idle_notifier_v1 != null or state.idle_notifier_v2 != null) return error.InvalidIdleNotifierVersion;
        state.idle_notifier_v1 = try registry.bind(s, global.name, ext.IdleNotifierV1, 1);
        state.idle_notifier_v2 = try registry.bind(s, global.name, ext.IdleNotifierV1, 2);
    } else if (std.mem.eql(u8, global.interface, "wp_content_type_manager_v1")) {
        if (state.content_hint_watch) {
            if (global.version != 1 or state.content_type_manager != null)
                return error.ContentTypeVersion;
            state.content_type_manager = try registry.bind(s, global.name, wp.ContentTypeManagerV1, 1);
        }
    } else if (std.mem.eql(u8, global.interface, "wp_commit_timing_manager_v1")) {
        if (state.timing_probe) |*probe| {
            if (!probe.fifo_mode) {
                if (global.version != 1 or probe.manager != null) return error.CommitTimingVersion;
                probe.manager = try registry.bind(s, global.name, wp.CommitTimingManagerV1, 1);
            }
        }
    } else if (std.mem.eql(u8, global.interface, "wp_fifo_manager_v1")) {
        if (state.timing_probe) |*probe| {
            if (probe.fifo_mode) {
                if (global.version != 1 or probe.fifo_manager != null) return error.FifoVersion;
                probe.fifo_manager = try registry.bind(s, global.name, wp.FifoManagerV1, 1);
            }
        }
    } else if (std.mem.eql(u8, global.interface, "wp_presentation")) {
        if (state.timing_probe) |*probe| {
            if (global.version < 1 or probe.presentation != null) return error.PresentationVersion;
            const presentation = try registry.bind(s, global.name, wp.Presentation, 1);
            probe.presentation = presentation;
            try conn.setListener(presentation, probe, on_timing_clock);
        }
    } else if (std.mem.eql(u8, global.interface, "zxdg_exporter_v2")) {
        if (state.foreign_parent) |*fixture| {
            if (global.version != 1 or fixture.exporter != null) return error.ForeignExporterVersion;
            fixture.exporter = try registry.bind(s, global.name, zxdg.ExporterV2, 1);
        }
    } else if (std.mem.eql(u8, global.interface, "zxdg_importer_v2")) {
        if (state.foreign_parent) |*fixture| {
            if (global.version != 1 or fixture.importer != null) return error.ForeignImporterVersion;
            fixture.importer = try registry.bind(s, global.name, zxdg.ImporterV2, 1);
        }
    } else if (std.mem.eql(u8, global.interface, "xdg_toplevel_tag_manager_v1")) {
        if (state.tag_watch) {
            if (global.version != 1 or state.tag_manager != null) return error.ToplevelTagVersion;
            state.tag_manager = try registry.bind(s, global.name, xdg.ToplevelTagManagerV1, 1);
        }
    } else if (std.mem.eql(u8, global.interface, "xdg_wm_dialog_v1")) {
        if (global.version != 1 or state.dialog_manager != null)
            return error.UnexpectedDialogVersion;
        state.dialog_manager = try registry.bind(s, global.name, xdg.WmDialogV1, 1);
    } else if (std.mem.eql(u8, global.interface, "zxdg_decoration_manager_v1")) {
        if (global.version != 1 or state.decoration_manager != null) return error.UnexpectedDecorationVersion;
        state.decoration_manager = try registry.bind(s, global.name, zxdg.DecorationManagerV1, 1);
    } else if (std.mem.eql(u8, global.interface, "ext_foreign_toplevel_list_v1")) {
        if (global.version != 1 or state.foreign_global != null) return error.InvalidForeignListGlobal;
        state.foreign_global = global.name;
    } else if (std.mem.eql(u8, global.interface, "zwp_text_input_manager_v3") or std.mem.eql(u8, global.interface, "zwp_input_method_manager_v2")) {
        return error.TextGlobalAdmissionMismatch;
    } else if (std.mem.eql(u8, global.interface, "zwlr_layer_shell_v1")) {
        if (global.version < 1) return error.LayerVersionUnavailable;
        state.layer_shell = try registry.bind(s, global.name, zwlr.LayerShellV1, 1);
    } else if (std.mem.eql(u8, global.interface, "wl_seat")) {
        const slot = for (&state.seat_caps) |*entry| {
            if (entry.seat == null) break entry;
        } else return error.TooManyFixtureSeats;
        const seat = try registry.bind(s, global.name, wl.Seat, @min(global.version, 5));
        slot.seat = seat;
        slot.global = global.name;
        try conn.setListener(seat, state, onSeat);
    } else if (std.mem.eql(u8, global.interface, "zwp_virtual_keyboard_manager_v1")) {
        state.keyboard_manager = try registry.bind(s, global.name, zwp.VirtualKeyboardManagerV1, 1);
    } else if (std.mem.eql(u8, global.interface, "zwlr_virtual_pointer_manager_v1")) {
        state.pointer_manager = try registry.bind(s, global.name, zwlr.VirtualPointerManagerV1, 1);
    }
}

fn onSeat(state: *State, conn: *Connection, seat: wl.Seat, event: wl.Seat.Event) !void {
    const slot = for (&state.seat_caps) |*entry| {
        if (entry.seat != null and entry.seat.?.id == seat.id) break entry;
    } else return error.UnknownFixtureSeat;
    switch (event) {
        .name => |name| {
            slot.name_known = true;
            if (std.mem.eql(u8, name.name, state.seat_name)) state.seat = seat;
        },
        .capabilities => |caps| {
            slot.caps = caps.capabilities;
        },
    }
    if (state.seat == null or state.seat.?.id != seat.id) return;
    try syncObservedPair(state, conn, seat, slot.caps);
}

fn syncObservedPair(state: *State, conn: *Connection, seat: wl.Seat, caps: wl.Seat.Capability) !void {
    if (!caps.keyboard) {
        if (state.keyboard) |keyboard| try keyboard.release(conn.requests());
        state.keyboard = null;
        state.keyboard_focused = false;
    }
    if (!caps.pointer) {
        if (state.pointer) |pointer| try pointer.release(conn.requests());
        state.pointer = null;
        state.pointer_focused = false;
        state.popup_pointer_surface = 0;
    }
    if (caps.keyboard and state.keyboard == null) {
        const keyboard = try seat.getKeyboard(conn.requests());
        state.keyboard = keyboard;
        try conn.setListener(keyboard, state, onKeyboard);
    }
    if (caps.pointer and state.pointer == null) {
        const pointer = try seat.getPointer(conn.requests());
        state.pointer = pointer;
        try conn.setListener(pointer, state, onPointer);
    }
}

fn onKeyboard(state: *State, _: *Connection, _: wl.Keyboard, event: wl.Keyboard.Event) void {
    switch (event) {
        .keymap => |keymap| {
            // zig-audit: acknowledge discard
            // reason: The test observes key codes, not the received keymap. Retire its owned FD.
            _ = linux.close(keymap.fd);
        },
        .enter => |entered| {
            state.keyboard_focused = state.surface != null and entered.surface.id == state.surface.?.id;
            if (state.keyboard_focused) {
                record(state, "keyboard_enter");
            }
        },
        .leave => {
            state.keyboard_focused = false;
            record(state, "keyboard_leave");
        },
        .key => |key| {
            if (state.keyboard_focused) {
                if (key.key == 30) record(state, if (key.state == .pressed) "key_pressed" else "key_released");
            }
        },
        else => {},
    }
}

fn onPointer(state: *State, _: *Connection, _: wl.Pointer, event: wl.Pointer.Event) void {
    switch (event) {
        .enter => |entered| {
            state.popup_pointer_surface = @backingInt(entered.surface.id);
            if (state.popup_input_watch) recordReceipt(state, "xdg_popup_pointer_enter", entered.serial, state.popup_pointer_surface, 0, 0, 0);
            state.pointer_focused = state.surface != null and entered.surface.id == state.surface.?.id;
            if (state.pointer_focused) record(state, "pointer_enter");
        },
        .leave => {
            if (state.popup_input_watch) recordReceipt(state, "xdg_popup_pointer_leave", 0, state.popup_pointer_surface, 0, 0, 0);
            state.popup_pointer_surface = 0;
            state.pointer_focused = false;
            record(state, "pointer_leave");
        },
        .button => |button| {
            if (state.popup_input_watch) {
                if (button.button == 272 and button.state == .pressed) state.popup_button_serial = button.serial;
                recordReceipt(state, "xdg_popup_button", button.serial, state.popup_pointer_surface, button.button, @backingInt(button.state), @backingInt(state.seat.?.id));
            }
            if (state.pointer_focused and button.button == 272) {
                record(state, if (button.state == .pressed) "button_pressed" else "button_released");
            }
        },
        else => {},
    }
}

// Self-contained, bounded fixture keymap. No machine keyboard layout,
// xkb compiler process or C client binding is involved.
const fixture_keymap = "xkb_keymap { xkb_keycodes { minimum = 8; maximum = 255; <AC01> = 38; }; xkb_types { type \"ONE_LEVEL\" { modifiers = None; level_name[Level1] = \"Any\"; }; }; xkb_compatibility {}; xkb_symbols { key <AC01> { type = \"ONE_LEVEL\", [ a ] }; }; };\x00";

fn sendFixtureKeymap(conn: *Connection, keyboard: zwp.VirtualKeyboardV1, bytes: []const u8) !void {
    const fd_raw = linux.memfd_create("snowman-fixture-keymap", linux.MFD.CLOEXEC);
    if (linux.errno(fd_raw) != .SUCCESS) return error.KeymapFile;
    const fd: i32 = @intCast(fd_raw);
    // zig-audit: acknowledge discard
    // reason: The fixture owns its original descriptor; the request owns the admitted duplicate.
    defer _ = linux.close(fd);
    const written = linux.write(fd, bytes.ptr, bytes.len);
    if (linux.errno(written) != .SUCCESS or written != bytes.len) return error.KeymapFile;
    try keyboard.keymap(conn.requests(), 1, .{ .duplicate = fd }, @intCast(bytes.len));
    try conn.flush();
}

fn enableInput(state: *State, conn: *Connection) !void {
    if (state.virtual_keyboard != null or state.virtual_pointer != null) return error.InputAlreadyEnabled;
    const seat = state.seat orelse return error.NoSeat;
    const keyboard_manager = state.keyboard_manager orelse return error.NoPrivateKeyboardManager;
    const pointer_manager = state.pointer_manager orelse return error.NoPrivatePointerManager;
    const keyboard = try keyboard_manager.createVirtualKeyboard(conn.requests(), seat);
    const pointer = try pointer_manager.createVirtualPointer(conn.requests(), seat);
    try sendFixtureKeymap(
        conn,
        keyboard,
        fixture_keymap,
    );
    state.virtual_keyboard = keyboard;
    state.virtual_pointer = pointer;
    try conn.roundtrip();
    try conn.roundtrip();
    if (state.keyboard == null or state.pointer == null) return error.PrivateInputUnavailable;
    record(state, "input_ready");
}

fn sendKeyA(state: *State, conn: *Connection) !void {
    const keyboard = state.virtual_keyboard orelse return error.PrivateInputUnavailable;
    const when: u32 = @truncate(monotonicNs() / 1_000_000);
    try keyboard.key(conn.requests(), when, 30, 1);
    try keyboard.key(conn.requests(), when, 30, 0);
    try conn.roundtrip();
    record(state, "key_processed");
}

fn onPing(_: void, conn: *Connection, base: xdg.WmBase, event: xdg.WmBase.Event) !void {
    switch (event) {
        .ping => |ping| try base.pong(conn.requests(), ping.serial),
    }
}

fn onTop(state: *State, _: *Connection, top: xdg.Toplevel, event: xdg.Toplevel.Event) !void {
    switch (event) {
        .configure => |config| {
            if (config.width > 0) state.width = @intCast(config.width);
            if (config.height > 0) state.height = @intCast(config.height);
            state.pending_fullscreen = false;
            state.pending_maximized = false;
            state.configure_states = 0;
            if (config.width < 0 or config.height < 0 or
                config.states.len % 4 != 0) return error.InvalidConfigure;
            var at: usize = 0;
            while (at + 4 <= config.states.len) : (at += 4) {
                const value = std.mem.readInt(u32, config.states[at..][0..4], @import("builtin").cpu.arch.endian());
                if (value == 0 or value > 8) return error.InvalidConfigureState;
                const bit = @as(u32, 1) << @intCast(value);
                if (state.configure_states & bit != 0) return error.DuplicateConfigureState;
                state.configure_states |= bit;
                if (value == @backingInt(xdg.Toplevel.State.maximized)) state.pending_maximized = true;
                if (value == @backingInt(xdg.Toplevel.State.fullscreen)) state.pending_fullscreen = true;
            }
            if (state.epoch_slot) |slot| {
                recordReceipt(state, "epoch_top_configure", 0, slot, @backingInt(top.id), config.width, config.height);
            }
            record(state, "toplevel_configure");
        },
        .close => {
            record(state, "close");
            state.running = false;
        },
        .configure_bounds => return error.InvalidBoundsEvent,
        .wm_capabilities => return error.InvalidCapabilitiesEvent,
    }
}

fn onDecoration(state: *State, _: *Connection, _: zxdg.ToplevelDecorationV1, event: zxdg.ToplevelDecorationV1.Event) !void {
    switch (event) {
        .configure => |config| {
            if (config.mode != .client_side) return error.UnimplementedServerDecoration;
            state.decoration_mode = @backingInt(config.mode);
            state.decoration_events += 1;
            recordReceipt(state, "decoration_mode", 0, state.decoration_mode, state.decoration_events, 0, 0);
        },
    }
}

fn hold_configure(state: *State, serial: u32) !void {
    if (state.held_count == state.held_configures.len or serial == 0) {
        return error.ConfigureFixtureLimit;
    }
    for (state.held_configures[0..state.held_count]) |prior| {
        if (prior.serial == serial) return error.ReusedConfigureSerial;
    }
    state.held_configures[state.held_count] = .{
        .serial = serial,
        .width = state.width,
        .height = state.height,
        .fullscreen = state.pending_fullscreen,
        .maximized = state.pending_maximized,
    };
    state.held_count += 1;
    recordReceipt(state, "configure_held", serial, state.held_count, state.width, state.height, state.configure_states);
}

fn onSurface(state: *State, conn: *Connection, surface: xdg.Surface, event: xdg.Surface.Event) !void {
    switch (event) {
        .configure => |config| {
            if (state.hold_configure) {
                try hold_configure(state, config.serial);
                if (state.epoch_slot) |slot| {
                    recordReceipt(state, "epoch_configure", config.serial, slot, @backingInt(surface.id), state.width, state.height);
                }
                return;
            }
            try surface.ackConfigure(conn.requests(), config.serial);
            state.ack_serial = config.serial;
            if (state.decoration != null) {
                if (state.decoration_mode != 1) return error.DecorationConfigureMissing;
                state.decoration_ack_mode = state.decoration_mode;
                recordReceipt(state, "decoration_ack", config.serial, state.decoration_ack_mode, state.decoration_events, 0, 0);
            }
            record(state, "configure_ack");
            state.configured = true;
            state.needs_paint = !state.pause_paint;
        },
    }
}

fn configure_panel(role: zwlr.LayerSurfaceV1, conn: *Connection) !void {
    const session = conn.requests();
    try role.setSize(session, 0, 64);
    try role.setAnchor(session, .{ .top = true, .left = true, .right = true });
    try role.setExclusiveZone(session, 64);
    try role.setKeyboardInteractivity(session, .none);
}

fn layer_epoch_command(state: *State, conn: *Connection, bytes: []const u8) !bool {
    if (!std.mem.startsWith(u8, bytes, "layer-epoch-")) return false;
    const role = state.layer_surface orelse return error.NoLayerShell;
    const surface = state.surface orelse return error.NoCompositor;
    const role_id = @backingInt(role.id);
    const surface_id = @backingInt(surface.id);
    try conn.roundtrip();
    if (std.mem.eql(u8, bytes, "layer-epoch-retain-closed")) {
        if (!state.configured or state.retain_closed_layer) return error.LayerEpochNotMapped;
        state.retain_closed_layer = true;
        recordReceipt(state, "layer_close_armed", 0, role_id, surface_id, 0, 0);
    } else if (std.mem.eql(u8, bytes, "layer-epoch-closed-sync")) {
        if (!state.closed_layer or state.configured or state.keyboard_focused or
            state.pointer_focused) return error.LayerCloseFocusSurvived;
        recordReceipt(state, "layer_closed_synced", 0, role_id, surface_id, 0, 0);
    } else return error.UnknownLayerEpochCommand;
    return true;
}

fn onLayer(state: *State, conn: *Connection, layer: zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event) !void {
    switch (event) {
        .configure => |config| {
            if (state.closed_layer) return error.ConfigureAfterLayerClose;
            state.width = config.width;
            state.height = config.height;
            try layer.ackConfigure(conn.requests(), config.serial);
            state.ack_serial = config.serial;
            state.configured = true;
            state.needs_paint = true;
            record(state, "configure_ack");
        },
        .closed => {
            if (!state.retain_closed_layer) {
                state.running = false;
                return;
            }
            if (state.closed_layer) return error.DuplicateLayerClose;
            state.closed_layer = true;
            state.configured = false;
            state.needs_paint = false;
            recordReceipt(
                state,
                "layer_closed",
                0,
                @backingInt(layer.id),
                @backingInt(state.surface.?.id),
                0,
                0,
            );
        },
    }
}

// zig-audit: acknowledge anyopaque
// reason: The Wayland presenter hook uses an opaque context borrowed from this actor's State.
fn onFrame(ctx: ?*anyopaque, _: u32) void {
    // zig-audit: acknowledge ptr_cast
    // reason: The presenter callback receives the original *State passed during hook registration.
    // zig-audit: acknowledge align_cast
    // reason: The erased pointer retains its original *State alignment throughout this callback.
    const state: *State = @ptrCast(@alignCast(ctx.?));
    state.frames += 1;
    record(state, "frame_done");
    state.layer_frame = null;
}

fn paint(state: *State, pool: *present.BufferPool, presenter: *present.Presenter) !void {
    if (state.width == 0 or state.height == 0 or state.width > 2048 or state.height > 2048)
        return error.InvalidConfigureSize;
    const content = if (state.pending_fullscreen) state.fullscreen_content else .normal;
    const width: u32 = if (content == .small) @min(state.width, 800) else state.width;
    const height: u32 = if (content == .small) @min(state.height, 400) else state.height;
    // The extra protocol cases deliberately commit a different buffer size
    // from the suggested configure, and fully transparent premultiplied pixels.
    // They start only after the previous frame barrier.
    if (content != .normal and !presenter.ready()) return;
    const buffer = (try pool.acquire(width, height, if (content == .transparent) .argb8888 else .xrgb8888)) orelse return;
    fill_fixture_buffer(buffer, state.rgb, content == .transparent);
    if (state.decoration != null and state.decoration_ack_mode != 1) return error.DecorationNotAcknowledged;
    const new_layer_frame = state.layer_surface != null and presenter.ready();
    try presenter.present(buffer, .{});
    if (state.decoration != null) recordReceipt(state, "decoration_buffer", state.ack_serial, state.decoration_ack_mode, state.decoration_events, 0, 0);
    record_buffer_commit(state, width, height, content == .transparent);
    if (new_layer_frame) {
        std.debug.assert(state.layer_frame == null);
        state.layer_frame = .{
            .serial = state.ack_serial,
            .width = state.width,
            .height = state.height,
            .buffer_width = width,
            .buffer_height = height,
            .commits = state.configures,
        };
    }
}

fn fill_fixture_buffer(buffer: *present.BufferPool.Buffer, rgb: u32, transparent: bool) void {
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

fn record_buffer_commit(state: *State, width: u32, height: u32, transparent: bool) void {
    state.buffer_width = width;
    state.buffer_height = height;
    state.buffer_transparent = transparent;
    state.fullscreen = state.pending_fullscreen;
    state.maximized = state.pending_maximized;
    state.configures += 1;
    state.needs_paint = false;
    record(state, "committed");
}

const Point = struct { x: u32, y: u32, width: u32, height: u32 };

fn parsePoint(bytes: []const u8) !Point {
    var parts = std.mem.tokenizeScalar(u8, bytes, ' ');
    const x = try std.fmt.parseInt(u32, parts.next() orelse return error.InvalidPoint, 10);
    const y = try std.fmt.parseInt(u32, parts.next() orelse return error.InvalidPoint, 10);
    const width = try std.fmt.parseInt(u32, parts.next() orelse return error.InvalidPoint, 10);
    const height = try std.fmt.parseInt(u32, parts.next() orelse return error.InvalidPoint, 10);
    if (parts.next() != null or width > 8192 or height > 8192 or x >= width or y >= height) return error.InvalidPoint;
    return .{ .x = x, .y = y, .width = width, .height = height };
}

const Button = struct { code: u32, pressed: bool };

fn parseButton(bytes: []const u8) !Button {
    var parts = std.mem.tokenizeScalar(u8, bytes, ' ');
    const name = parts.next() orelse return error.InvalidButton;
    const edge = parts.next() orelse return error.InvalidButton;
    if (parts.next() != null) return error.InvalidButton;
    const code: u32 = if (std.mem.eql(u8, name, "left")) 272 else if (std.mem.eql(u8, name, "middle")) 274 else if (std.mem.eql(u8, name, "right")) 273 else return error.InvalidButton;
    const pressed = if (std.mem.eql(u8, edge, "down")) true else if (std.mem.eql(u8, edge, "up")) false else return error.InvalidButton;
    return .{ .code = code, .pressed = pressed };
}

fn recordReceipt(state: *const State, event: []const u8, serial: u32, a: i64, b: i64, d: i64, e: i64) void {
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(
        &buf,
        "{{\"t_ns\":{d},\"actor\":\"{s}\",\"event\":\"{s}\",\"xdg_version\":{d},\"advertised_xdg_version\":{d},\"text_serial\":{d},\"a\":{d},\"b\":{d},\"d\":{d},\"e\":{d}}}\n",
        .{ monotonicNs(), state.actor, event, state.xdg_version, state.advertised_xdg_version, serial, a, b, d, e },
        // zig-audit: acknowledge catch_unreachable
        // reason: Fixed numeric fields, bounded actor/event names and fixed payload tags fit this buffer.
    ) catch unreachable;
    writeLine(line);
}

// The fixture records only known synthetic metadata tags and the
// actual 32-byte hex identifier emitted by Snowman.
fn foreignCommand(state: *State, conn: *Connection, top: ?xdg.Toplevel, bytes: []const u8) !bool {
    const s = conn.requests();
    if (std.mem.eql(u8, bytes, "list-unmap")) {
        const surface = state.surface orelse return error.NoCompositor;
        if (top == null or !state.configured) return error.NotToplevel;
        try surface.attach(s, null, 0, 0);
        try surface.commit(s);
        state.configured = false;
        state.needs_paint = false;
        try conn.roundtrip();
        record(state, "foreign_unmapped");
    } else if (std.mem.eql(u8, bytes, "list-remap")) {
        if (top == null or state.configured) return error.NotToplevel;
        try (state.surface orelse return error.NoCompositor).commit(s);
        try conn.roundtrip();
        record(state, "foreign_remapping");
    } else return false;
    return true;
}

fn createDecoration(state: *State, conn: *Connection, window: xdg.Toplevel) !void {
    const manager = state.decoration_manager orelse return error.NoDecorationManager;
    if (state.decoration != null) return error.DecorationAlreadyExists;
    const decoration = try manager.getToplevelDecoration(conn.requests(), window);
    state.decoration = decoration;
    state.decoration_mode = 0;
    state.decoration_ack_mode = 0;
    try conn.setListener(decoration, state, onDecoration);
}

fn destroyDecoration(state: *State, conn: *Connection) !void {
    if (state.decoration) |decoration| {
        try conn.clearListener(decoration);
        try decoration.destroy(conn.requests());
        state.decoration = null;
        state.decoration_mode = 0;
        state.decoration_ack_mode = 0;
    }
}

fn decorationCommand(state: *State, conn: *Connection, top: ?xdg.Toplevel, bytes: []const u8) !bool {
    const s = conn.requests();
    if (std.mem.eql(u8, bytes, "deco-client") or std.mem.eql(u8, bytes, "deco-server") or std.mem.eql(u8, bytes, "deco-unset")) {
        const decoration = state.decoration orelse return error.NoDecoration;
        if (std.mem.eql(u8, bytes, "deco-unset")) {
            recordReceipt(state, "decoration_request", 0, 0, 0, 0, 0);
            try decoration.unsetMode(s);
        } else {
            const mode: zxdg.ToplevelDecorationV1.Mode = if (std.mem.eql(u8, bytes, "deco-client")) .client_side else .server_side;
            recordReceipt(state, "decoration_request", 0, @backingInt(mode), 0, 0, 0);
            try decoration.setMode(s, mode);
        }
    } else if (std.mem.eql(u8, bytes, "deco-manager-destroy")) {
        const manager = state.decoration_manager orelse return error.NoDecorationManager;
        try manager.destroy(s);
        state.decoration_manager = null;
        try conn.roundtrip();
        record(state, "decoration_manager_destroyed");
    } else if (std.mem.eql(u8, bytes, "deco-destroy")) {
        if (state.decoration == null) return error.NoDecoration;
        try destroyDecoration(state, conn);
        try (state.surface orelse return error.NoCompositor).commit(s);
        try conn.roundtrip();
        record(state, "decoration_destroyed");
    } else if (std.mem.eql(u8, bytes, "deco-invalid-zero")) {
        const decoration = state.decoration orelse return error.NoDecoration;
        recordReceipt(state, "decoration_invalid_requested", 0, @backingInt(decoration.id), 0, 0, 0);
        // Zero is not a mode: only the separate unset_mode request is valid.
        try decoration.setMode(s, @fromBackingInt(@intCast(0)));
    } else if (std.mem.eql(u8, bytes, "deco-duplicate")) {
        const manager = state.decoration_manager orelse return error.NoDecorationManager;
        recordReceipt(state, "decoration_duplicate_requested", 0, @backingInt(manager.id), 0, 0, 0);
        const window = top orelse return error.NotToplevel;
        if (state.decoration == null or !state.pause_paint) return error.InvalidDecorationFixture;
        // zig-audit: acknowledge discard
        // reason: A deliberate duplicate request must receive a fatal protocol error, not a usable object.
        _ = try manager.getToplevelDecoration(s, window);
    } else if (std.mem.eql(u8, bytes, "deco-pending-attach") or std.mem.eql(u8, bytes, "deco-early-buffer")) {
        if (!state.pause_paint or state.decoration != null or !state.configured) return error.InvalidDecorationFixture;
        const surface = state.surface orelse return error.NoCompositor;
        const window = top orelse return error.NotToplevel;
        const pool = state.main_pool orelse return error.NoBufferPool;
        const buffer = (try pool.acquire(64, 64, .xrgb8888)) orelse return error.NoFixtureBuffer;
        @memset(buffer.pixels(), 0);
        if (std.mem.eql(u8, bytes, "deco-pending-attach")) {
            recordReceipt(state, "decoration_attached_requested", 0, @backingInt((state.decoration_manager orelse return error.NoDecorationManager).id), 0, 0, 0);
            try surface.attach(s, buffer.wl_buffer, 0, 0);
            try createDecoration(state, conn, window);
        } else {
            try createDecoration(state, conn, window);
            recordReceipt(state, "decoration_early_buffer_requested", 0, @backingInt((state.decoration orelse return error.NoDecoration).id), 0, 0, 0);
            try surface.attach(s, buffer.wl_buffer, 0, 0);
            try surface.commit(s);
        }
    } else return false;
    try conn.flush();
    return true;
}

// Size hints are pending until wl_surface.commit. A roundtrip after each
// request proves that the server has accepted the pending value without
// committing it; the following command chooses whether to correct or commit.
fn size_hint_command(
    state: *State,
    conn: *Connection,
    top: ?xdg.Toplevel,
    bytes: []const u8,
) !bool {
    const session = conn.requests();
    if (std.mem.eql(u8, bytes, "size-commit")) {
        const surface = state.surface orelse return error.NoSurface;
        record(state, "size_hint_commit");
        try surface.commit(session);
        try conn.flush();
        return true;
    }
    var fields = std.mem.tokenizeScalar(u8, bytes, ' ');
    const name = fields.next() orelse return false;
    const minimum = std.mem.eql(u8, name, "size-min");
    if (!minimum and !std.mem.eql(u8, name, "size-max")) return false;
    const width = try std.fmt.parseInt(i32, fields.next() orelse
        return error.InvalidSizeHint, 10);
    const height = try std.fmt.parseInt(i32, fields.next() orelse
        return error.InvalidSizeHint, 10);
    if (fields.next() != null) return error.InvalidSizeHint;
    const window = top orelse return error.NotToplevel;
    if (minimum) {
        try window.setMinSize(session, width, height);
    } else {
        try window.setMaxSize(session, width, height);
    }
    try conn.roundtrip();
    recordReceipt(state, "size_hint_pending", 0, if (minimum) 1 else 2, width, height, 0);
    return true;
}

// zig-audit: acknowledge anyopaque
// reason: The presenter callback borrows the stable auxiliary resource owner.
fn on_epoch_frame(context: ?*anyopaque, _: u32) void {
    // zig-audit: acknowledge ptr_cast
    // reason: The registered callback context is the original *Related.
    // zig-audit: acknowledge align_cast
    // reason: The erased pointer preserves Related alignment.
    const related: *Related = @ptrCast(@alignCast(context.?));
    const state = &related.state;
    const slot = state.epoch_slot orelse return;
    recordReceipt(state, "epoch_frame", state.ack_serial, slot, @backingInt(related.role.id), state.buffer_width, state.buffer_height);
}

fn related_base_create(state: *State, conn: *Connection, slot: usize, epoch: bool) !*Related {
    if (state.related[slot] != null) return error.RelatedAlreadyCreated;
    const session = conn.requests();
    const related = try state.gpa.create(Related);
    errdefer state.gpa.destroy(related);
    const surface = try (state.compositor orelse return error.NoCompositor).createSurface(session);
    const role = try (state.shell orelse return error.NoXdgWmBase).getXdgSurface(session, surface);
    const pool = try present.BufferPool.create(
        state.gpa,
        conn,
        state.popup_shm orelse return error.NoShm,
        .{},
    );
    errdefer pool.destroy();
    const presenter = try present.Presenter.create(state.gpa, conn, surface);
    errdefer presenter.destroy();
    related.* = .{
        .state = .{
            .gpa = state.gpa,
            .io = state.io,
            .actor = state.actor,
            .rgb = if (slot == 0) 0x00ff00 else 0x0000ff,
            .surface = surface,
            .epoch_slot = if (epoch) @intCast(slot + 1) else null,
            .hold_configure = epoch,
            .xdg_version = state.xdg_version,
            .advertised_xdg_version = state.advertised_xdg_version,
        },
        .surface = surface,
        .role = role,
        .top = null,
        .pool = pool,
        .presenter = presenter,
    };
    // On allocation/listener failure the actor exits and closes its wire
    // connection. No partially created auxiliary role is reused.
    if (epoch) {
        try conn.setListener(role, &related.state, onSurface);
        presenter.on_frame = .{ .context = related, .call = on_epoch_frame };
        recordReceipt(&related.state, "epoch_base", 0, @intCast(slot + 1), @backingInt(role.id), @backingInt(surface.id), 0);
    }
    state.related[slot] = related;
    return related;
}

fn related_create_role(related: *Related, conn: *Connection, slot: usize) !void {
    if (related.top != null) return error.RelatedRoleAlreadyCreated;
    const session = conn.requests();
    const top = try related.role.getToplevel(session);
    related.top = top;
    try conn.setListener(related.role, &related.state, onSurface);
    try conn.setListener(top, &related.state, onTop);
    try top.setTitle(session, if (slot == 0) "middle" else "leaf");
    try top.setAppId(session, "snowman.related");
    if (related.state.epoch_slot) |index| {
        recordReceipt(&related.state, "epoch_role", 0, index, @backingInt(related.role.id), @backingInt(related.surface.id), @backingInt(top.id));
    }
    try conn.roundtrip();
}

fn related_create(state: *State, conn: *Connection, slot: usize) !void {
    const related = try related_base_create(state, conn, slot, false);
    try related_create_role(related, conn, slot);
}

fn related_release(state: *State, slot: usize) void {
    const related = state.related[slot] orelse return;
    state.related[slot] = null;
    related.presenter.destroy();
    related.pool.destroy();
    state.gpa.destroy(related);
}

fn related_destroy(state: *State, conn: *Connection, slot: usize) !void {
    const related = state.related[slot] orelse return error.NoRelated;
    const session = conn.requests();
    const top = related.top orelse return error.RelatedRoleDestroyed;
    try conn.clearListener(top);
    try conn.clearListener(related.role);
    try top.destroy(session);
    related.top = null;
    related.state.configured = false;
    related.state.needs_paint = false;
    // Both xdg_surface and wl_surface remain alive until a distinct
    // command. The runner checks the role retirement in between.
    try conn.roundtrip();
    recordReceipt(state, "parent_role_destroyed", 0, @intCast(slot + 1), 0, 0, 0);
}

fn related_drop(state: *State, conn: *Connection, slot: usize) !void {
    const related = state.related[slot] orelse return error.NoRelated;
    if (related.dialog) |dialog| try dialog.destroy(conn.requests());
    related.dialog = null;
    if (related.top != null) try related_destroy(state, conn, slot);
    try conn.clearListener(related.role);
    try related.role.destroy(conn.requests());
    try related.surface.destroy(conn.requests());
    try conn.roundtrip();
    related_release(state, slot);
}

// Explicit fixture epochs reuse Related, the existing held configure
// snapshots and the normal presenter. The test never auto-acknowledges
// a held configure on an auxiliary resource.
fn epoch_reset(state: *State) void {
    state.held_count = 0;
    state.selected_configure = null;
    state.ack_serial = 0;
    state.configured = false;
    state.needs_paint = false;
}

fn epoch_empty(related: *Related, conn: *Connection) !void {
    if (related.top == null or related.state.configured) return error.InvalidEpoch;
    const count = related.state.held_count;
    const slot = related.state.epoch_slot orelse return error.InvalidEpoch;
    recordReceipt(&related.state, "epoch_empty", 0, slot, @backingInt(related.role.id), @backingInt(related.surface.id), 0);
    try related.surface.commit(conn.requests());
    try conn.flush();
    for (0..64) |_| {
        if (related.state.held_count > count) break;
        // zig-audit: acknowledge discard
        // reason: The configure listener owns the event effects.
        _ = try conn.dispatch();
    }
    if (related.state.held_count <= count) return error.NoEpochConfigure;
}

fn epoch_ack(related: *Related, conn: *Connection) !void {
    if (related.state.held_count == 0) return error.NoEpochConfigure;
    const selected = related.state.held_configures[related.state.held_count - 1];
    const slot = related.state.epoch_slot orelse return error.InvalidEpoch;
    recordReceipt(&related.state, "epoch_ack", selected.serial, slot, @backingInt(related.role.id), 0, 0);
    try related.role.ackConfigure(conn.requests(), selected.serial);
    try conn.roundtrip();
    related.state.selected_configure = selected;
    related.state.configured = true;
}

fn epoch_paint(related: *Related, conn: *Connection) !void {
    const selected = related.state.selected_configure orelse return error.NoEpochAck;
    const state = &related.state;
    const slot = state.epoch_slot orelse return error.InvalidEpoch;
    if (!related.presenter.ready()) return error.EpochFramePending;
    state.width = selected.width;
    state.height = selected.height;
    state.pending_fullscreen = selected.fullscreen;
    state.pending_maximized = selected.maximized;
    state.ack_serial = selected.serial;
    state.needs_paint = true;
    recordReceipt(state, "epoch_paint", selected.serial, slot, @backingInt(related.role.id), state.width, state.height);
    try paint(state, related.pool, related.presenter);
    if (state.needs_paint) return error.RelatedBufferUnavailable;
    recordReceipt(state, "epoch_buffer_commit", state.ack_serial, slot, @backingInt(related.role.id), state.buffer_width, state.buffer_height);
    try conn.roundtrip();
}

const EpochAction = enum(u8) { base = 1, role, empty, ack, paint, unmap, retire, drop };

fn epoch_action(state: *State, conn: *Connection, slot: usize, action: EpochAction) !void {
    if (action == .base) {
        const related = try related_base_create(state, conn, slot, true);
        // The base-only roundtrip must not create a window.
        try conn.roundtrip();
        if (related.top != null) return error.InvalidEpoch;
        return;
    }
    const related = state.related[slot] orelse return error.NoRelated;
    switch (action) {
        .base => return error.InvalidEpoch,
        .role => try related_create_role(related, conn, slot),
        .empty => try epoch_empty(related, conn),
        .ack => try epoch_ack(related, conn),
        .paint => try epoch_paint(related, conn),
        .unmap => {
            recordReceipt(&related.state, "epoch_unmap", 0, @intCast(slot + 1), @backingInt(related.role.id), 0, 0);
            try related_unmap(related, conn);
            epoch_reset(&related.state);
        },
        .retire => {
            const top = related.top orelse return error.RelatedRoleDestroyed;
            recordReceipt(&related.state, "epoch_retire", 0, @intCast(slot + 1), @backingInt(related.role.id), @backingInt(top.id), 0);
            try related_destroy(state, conn, slot);
            epoch_reset(&related.state);
        },
        .drop => {
            recordReceipt(&related.state, "epoch_drop", 0, @intCast(slot + 1), @backingInt(related.role.id), @backingInt(related.surface.id), 0);
            try related_drop(state, conn, slot);
        },
    }
}

fn epoch_command(state: *State, conn: *Connection, bytes: []const u8) !bool {
    if (!std.mem.startsWith(u8, bytes, "epoch-")) return false;
    var fields = std.mem.tokenizeScalar(u8, bytes[6..], ' ');
    const action = std.meta.stringToEnum(EpochAction, fields.next() orelse
        return error.InvalidEpoch) orelse return error.InvalidEpoch;
    const slot = try std.fmt.parseInt(u8, fields.next() orelse return error.InvalidEpoch, 10);
    if (slot == 0 or slot > state.related.len or fields.next() != null) return error.InvalidEpoch;
    try epoch_action(state, conn, slot - 1, action);
    recordReceipt(state, "epoch_processed", 0, @backingInt(action), slot, 0, 0);
    return true;
}

fn related_top(state: *State, root: ?xdg.Toplevel, index: usize) !xdg.Toplevel {
    if (index == 0) return root orelse error.NotToplevel;
    return (state.related[index - 1] orelse return error.NoRelated).top orelse
        error.RelatedRoleDestroyed;
}

fn related_map(related: *Related, conn: *Connection) !void {
    if (related.top == null) return error.RelatedRoleDestroyed;
    if (related.state.configured) return error.AlreadyMapped;
    try related.surface.commit(conn.requests());
    for (0..8) |_| {
        try conn.roundtrip();
        if (related.state.configured) break;
    }
    if (!related.state.configured) return error.MissingRelatedConfigure;
    try paint(&related.state, related.pool, related.presenter);
    if (related.state.needs_paint) return error.RelatedBufferUnavailable;
    try conn.roundtrip();
}

fn related_unmap(related: *Related, conn: *Connection) !void {
    if (related.top == null) return error.RelatedRoleDestroyed;
    if (!related.state.configured) return error.NotMapped;
    try related.surface.attach(conn.requests(), null, 0, 0);
    try related.surface.commit(conn.requests());
    related.state.configured = false;
    related.state.needs_paint = false;
    try conn.roundtrip();
}

fn on_timing_clock(probe: *TimingProbe, _: *Connection, _: wp.Presentation, event: wp.Presentation.Event) !void {
    if (probe.clock_ready or event.clock_id.clk_id != @backingInt(linux.CLOCK.MONOTONIC))
        return error.CommitTimingClock;
    probe.clock_ready = true;
}

fn on_timing_feedback(state: *State, _: *Connection, _: wp.PresentationFeedback, event: wp.PresentationFeedback.Event) !void {
    const probe = if (state.timing_probe) |*value| value else return error.NoTimingProbe;
    switch (event) {
        .sync_output => {},
        .discarded => return error.TimedContentDiscarded,
        .presented => |receipt| {
            const sec = (@as(u64, receipt.tv_sec_hi) << 32) | receipt.tv_sec_lo;
            if (sec > std.math.maxInt(i64) / std.time.ns_per_s or receipt.tv_nsec >= std.time.ns_per_s)
                return error.InvalidPresentationTime;
            const time = sec * std.time.ns_per_s + receipt.tv_nsec;
            if (probe.feedback_only_start != 0) {
                if (probe.feedback_only_presented or time < probe.feedback_only_start or time > monotonicNs())
                    return error.FeedbackOnlyPresentationOutsideConstraint;
                probe.feedback_only_presented = true;
                recordReceipt(state, "feedback_only_presented", 0, @intCast(probe.feedback_only_start), @intCast(time), receipt.refresh, 0);
                return;
            }
            if (probe.presented or probe.target == 0 or time < probe.target or time > monotonicNs())
                return error.TimedPresentationOutsideConstraint;
            probe.presented = true;
            recordReceipt(state, "timing_presented", 0, @intCast(probe.target), @intCast(time), receipt.refresh, 0);
        },
    }
}

fn timing_command(state: *State, conn: *Connection, presenter: *present.Presenter, bytes: []const u8) !bool {
    const feedback_only = std.mem.eql(u8, bytes, "feedback-only-submit");
    if (!feedback_only and !std.mem.eql(u8, bytes, "timing-submit")) return false;
    const probe = if (state.timing_probe) |*value| value else return error.NoTimingProbe;
    if (feedback_only) {
        if (!probe.presented or probe.feedback_only_start != 0) return error.FeedbackOnlyFixtureState;
        const presentation = probe.presentation orelse return error.NoPresentation;
        const surface = state.surface orelse return error.NoSurface;
        const session = conn.requests();
        probe.feedback_only_start = monotonicNs();
        if (probe.feedback_only_start == 0) return error.Clock;
        const feedback = try presentation.feedback(session, surface);
        try conn.setListener(feedback, state, on_timing_feedback);
        // No attachment, damage, frame callback, or capture request.
        try surface.commit(session);
        try conn.flush();
        record(state, "feedback_only_submitted");
        return true;
    }
    if (!probe.clock_ready or probe.target != 0 or state.frames == 0 or !presenter.ready())
        return error.CommitTimingFixtureState;
    const manager = probe.manager orelse return error.NoCommitTiming;
    const presentation = probe.presentation orelse return error.NoPresentation;
    const surface = state.surface orelse return error.NoSurface;
    const session = conn.requests();
    const timer = try manager.getTimer(session, surface);
    try manager.destroy(session);
    probe.manager = null;
    const start = monotonicNs();
    if (start == 0) return error.Clock;
    probe.target = start + 1500 * std.time.ns_per_ms;
    const sec = probe.target / std.time.ns_per_s;
    try timer.setTimestamp(session, @intCast(sec >> 32), @truncate(sec), @intCast(probe.target % std.time.ns_per_s));
    try timer.destroy(session);
    const feedback = try presentation.feedback(session, surface);
    try conn.setListener(feedback, state, on_timing_feedback);
    state.rgb = 0x00ff00;
    const previous = state.configures;
    try paint(state, state.main_pool orelse return error.NoPool, presenter);
    if (state.configures != previous + 1) return error.TimedPaintNotSubmitted;
    try conn.roundtrip();
    if (probe.presented or monotonicNs() >= probe.target) return error.TimedFixtureTooLate;
    recordReceipt(state, "timing_submitted", 0, @intCast(probe.target), 0, 0, 0);
    return true;
}

fn on_fifo_feedback(state: *State, _: *Connection, object: wp.PresentationFeedback, event: wp.PresentationFeedback.Event) !void {
    const probe = if (state.timing_probe) |*value| value else return error.NoTimingProbe;
    switch (event) {
        .sync_output => {},
        .discarded => return error.FifoContentDiscarded,
        .presented => |receipt| {
            if (probe.fifo_receipts == probe.fifo_feedbacks.len or
                probe.fifo_feedbacks[probe.fifo_receipts] == null or
                probe.fifo_feedbacks[probe.fifo_receipts].?.id != object.id)
                return error.FifoPresentationOrder;
            const sec = (@as(u64, receipt.tv_sec_hi) << 32) | receipt.tv_sec_lo;
            if (sec > std.math.maxInt(i64) / std.time.ns_per_s or receipt.tv_nsec >= std.time.ns_per_s)
                return error.InvalidPresentationTime;
            const time = sec * std.time.ns_per_s + receipt.tv_nsec;
            if (time <= probe.fifo_last_time or time > monotonicNs())
                return error.FifoPresentationOrder;
            probe.fifo_feedbacks[probe.fifo_receipts] = null;
            probe.fifo_receipts += 1;
            probe.fifo_last_time = time;
            recordReceipt(state, "fifo_presented", 0, @intCast(probe.fifo_receipts), @intCast(time), receipt.refresh, 0);
            if (probe.fifo_receipts == 2) record(state, "fifo_complete");
        },
    }
}

fn fifo_command(state: *State, conn: *Connection, bytes: []const u8) !bool {
    if (!std.mem.eql(u8, bytes, "fifo-submit")) return false;
    const probe = if (state.timing_probe) |*value| value else return error.NoTimingProbe;
    if (!probe.fifo_mode or !probe.clock_ready or state.frames == 0 or probe.fifo_receipts != 0)
        return error.FifoFixtureState;
    const manager = probe.fifo_manager orelse return error.NoFifoManager;
    const presentation = probe.presentation orelse return error.NoPresentation;
    const surface = state.surface orelse return error.NoSurface;
    const pool = state.main_pool orelse return error.NoPool;
    const first = (try pool.acquire(state.width, state.height, .xrgb8888)) orelse return error.NoFixtureBuffer;
    const second = (try pool.acquire(state.width, state.height, .xrgb8888)) orelse return error.NoFixtureBuffer;
    fill_fixture_buffer(first, 0x00ff00, false);
    fill_fixture_buffer(second, 0x0000ff, false);
    const s = conn.requests();
    const fifo = try manager.getFifo(s, surface);
    try manager.destroy(s);
    probe.fifo_manager = null;
    // Send both buffers in one wire batch. No client callback throttles
    // the second update; only FIFO can keep the first available to latch.
    for ([_]*present.BufferPool.Buffer{ first, second }, 0..) |buffer, index| {
        if (index == 0) {
            try fifo.setBarrier(s);
        } else {
            try fifo.waitBarrier(s);
            try fifo.destroy(s);
        }
        const feedback = try presentation.feedback(s, surface);
        probe.fifo_feedbacks[index] = feedback;
        try conn.setListener(feedback, state, on_fifo_feedback);
        try surface.attach(s, buffer.wl_buffer, 0, 0);
        try surface.damage(s, 0, 0, @intCast(buffer.width), @intCast(buffer.height));
        try surface.commit(s);
        buffer.state = .busy;
    }
    try conn.flush();
    record(state, "fifo_submitted");
    return true;
}

fn content_hint_command(state: *State, conn: *Connection, bytes: []const u8) !bool {
    const action = std.mem.cutPrefix(u8, bytes, "content-hint-") orelse return false;
    if (!state.content_hint_watch) return error.ContentHintFixture;
    const s = conn.requests();
    const surface = state.surface orelse return error.NoSurface;
    if (std.mem.eql(u8, action, "create")) {
        if (state.content_type != null) return error.DuplicateContentType;
        const manager = state.content_type_manager orelse return error.NoContentTypeManager;
        state.content_type = try manager.getSurfaceContentType(s, surface);
    } else if (std.mem.eql(u8, action, "destroy")) {
        try (state.content_type orelse return error.NoContentType).destroy(s);
        state.content_type = null;
    } else if (std.mem.eql(u8, action, "commit")) {
        try surface.commit(s);
    } else {
        const value = std.meta.stringToEnum(wp.ContentTypeV1.Type, action) orelse
            return error.InvalidContentType;
        try (state.content_type orelse return error.NoContentType).setContentType(s, value);
    }
    try conn.roundtrip();
    record(state, "content_hint_processed");
    return true;
}

fn foreign_parent_command(state: *State, conn: *Connection, bytes: []const u8) !bool {
    if (!std.mem.startsWith(u8, bytes, "foreign-parent-")) return false;
    const fixture = if (state.foreign_parent) |*value| value else return error.NoForeignParentFixture;
    const session = conn.requests();
    const surface = state.surface orelse return error.NoSurface;
    if (std.mem.eql(u8, bytes, "foreign-parent-export")) {
        if (fixture.exported != null or fixture.received) return error.ForeignAlreadyExported;
        const exporter = fixture.exporter orelse return error.NoForeignExporter;
        const object = try exporter.exportToplevel(session, surface);
        fixture.exported = object;
        try conn.setListener(object, fixture, ForeignParent.on_handle);
        try conn.roundtrip();
        if (!fixture.received) return error.ForeignHandleMissing;
        // Private test runtime only; never emit opaque handles to receipts.
        try std.Io.Dir.cwd().writeFile(state.io, .{
            .sub_path = fixture.path,
            .data = fixture.handle[0..32],
            .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) },
        });
        try exporter.destroy(session);
        fixture.exporter = null;
    } else if (std.mem.eql(u8, bytes, "foreign-parent-import")) {
        if (fixture.imported != null) return error.ForeignAlreadyImported;
        const importer = fixture.importer orelse return error.NoForeignImporter;
        const handle = try std.Io.Dir.cwd().readFileAlloc(state.io, fixture.path, state.gpa, .limited(33));
        defer state.gpa.free(handle);
        if (handle.len != 32) return error.ForeignHandleLength;
        @memcpy(fixture.handle[0..32], handle);
        const imported = try importer.importToplevel(session, fixture.handle[0..32 :0]);
        fixture.imported = imported;
        fixture.invalidated = 0;
        try conn.setListener(imported, fixture, ForeignParent.on_invalidated);
        try importer.destroy(session);
        fixture.importer = null;
    } else if (std.mem.eql(u8, bytes, "foreign-parent-set")) {
        try (fixture.imported orelse return error.NoForeignImport).setParentOf(session, surface);
    } else if (std.mem.eql(u8, bytes, "foreign-parent-revoke")) {
        const exported = fixture.exported orelse return error.NoForeignExport;
        try conn.clearListener(exported);
        try exported.destroy(session);
        fixture.exported = null;
    } else if (std.mem.eql(u8, bytes, "foreign-parent-invalidated")) {
        try conn.roundtrip();
        if (fixture.invalidated != 1) return error.ForeignInvalidationMissing;
    } else if (std.mem.eql(u8, bytes, "foreign-parent-drop")) {
        const imported = fixture.imported orelse return error.NoForeignImport;
        try conn.clearListener(imported);
        try imported.destroy(session);
        fixture.imported = null;
    } else return error.ForeignParentCommand;
    try conn.roundtrip();
    record(state, "parent_processed");
    return true;
}

fn parent_command(
    state: *State,
    conn: *Connection,
    top: ?xdg.Toplevel,
    bytes: []const u8,
) !bool {
    if (!std.mem.startsWith(u8, bytes, "parent-")) return false;
    var fields = std.mem.tokenizeScalar(u8, bytes, ' ');
    const name = fields.next() orelse return error.InvalidParentCommand;
    const index = try std.fmt.parseInt(u8, fields.next() orelse
        return error.InvalidParentCommand, 10);
    if (index > state.related.len) return error.InvalidParentCommand;
    if (std.mem.eql(u8, name, "parent-set")) {
        const target = fields.next() orelse return error.InvalidParentCommand;
        const parent_index: ?u8 = if (std.mem.eql(u8, target, "null")) null else try std.fmt.parseInt(u8, target, 10);
        const parent = if (parent_index) |target_index| blk: {
            if (target_index > state.related.len) return error.InvalidParentCommand;
            break :blk try related_top(state, top, target_index);
        } else null;
        if (fields.next() != null) return error.InvalidParentCommand;
        const child = try related_top(state, top, index);
        // Record before sending so fatal requests can be witnessed too.
        recordReceipt(state, "parent_requested", 0, index, if (parent_index) |value| @as(i64, value) else -1, 0, 0);
        try child.setParent(conn.requests(), parent);
        try conn.flush();
        return true;
    }
    if (index == 0 or fields.next() != null) return error.InvalidParentCommand;
    const slot = index - 1;
    if (std.mem.eql(u8, name, "parent-create")) {
        try related_create(state, conn, slot);
    } else if (std.mem.eql(u8, name, "parent-map")) {
        const related = state.related[slot] orelse return error.NoRelated;
        try related_map(related, conn);
    } else if (std.mem.eql(u8, name, "parent-unmap")) {
        try related_unmap(state.related[slot] orelse return error.NoRelated, conn);
    } else if (std.mem.eql(u8, name, "parent-destroy")) {
        try related_destroy(state, conn, slot);
    } else if (std.mem.eql(u8, name, "parent-drop")) {
        try related_drop(state, conn, slot);
    } else {
        const related = state.related[slot] orelse return error.NoRelated;
        const session = conn.requests();
        if (std.mem.eql(u8, name, "parent-dialog-create")) {
            if (related.dialog != null) return error.DuplicateDialog;
            const manager = state.dialog_manager orelse return error.NoDialogManager;
            related.dialog = try manager.getXdgDialog(session, related.top orelse return error.RelatedRoleDestroyed);
        } else {
            const dialog = related.dialog orelse return error.NoDialog;
            if (std.mem.eql(u8, name, "parent-dialog-modal")) {
                try dialog.setModal(session);
            } else if (std.mem.eql(u8, name, "parent-dialog-modeless")) {
                try dialog.unsetModal(session);
            } else if (std.mem.eql(u8, name, "parent-dialog-destroy")) {
                try dialog.destroy(session);
                related.dialog = null;
            } else return error.InvalidParentCommand;
        }
        try conn.roundtrip();
    }
    record(state, "parent_processed");
    return true;
}

// Fixed synthetic inputs keep the wire actor bounded. The logical graph
// readback independently checks the received text, not a second client
// interpretation of the compositor's truncation or identity policy.
const Metadata = enum(u8) {
    title_unicode = 1,
    app_id,
    title_exact,
    title_long,
    app_exact,
    app_long,
    app_invalid,
    title_empty,
    title_premap,
    app_premap,
    title_invalid,
    title_overlong,
    app_empty,
    tag_exact,
    tag_long,
    tag_invalid,
    description,
    description_long,
    description_invalid,
    tag_destroy,
};

fn metadata_command(
    state: *State,
    conn: *Connection,
    top: ?xdg.Toplevel,
    bytes: []const u8,
) !bool {
    if (!std.mem.startsWith(u8, bytes, "meta-")) return false;
    const kind = std.meta.stringToEnum(Metadata, bytes[5..]) orelse
        return error.InvalidMetadataCommand;
    const value: [:0]const u8 = switch (kind) {
        .title_unicode => "Snowman ☃ \"café\"",
        .app_id => "org.snowman.Probe",
        .title_exact => @as([381]u8, @splat('x')) ++ "雪",
        .title_long => @as([380]u8, @splat('x')) ++ "雪ab",
        .app_exact => @as([192]u8, @splat('a')) ++ "",
        .app_long => @as([193]u8, @splat('a')) ++ "",
        .app_invalid, .title_invalid => "\xff",
        .title_empty, .app_empty => "",
        .title_premap => "Fresh epoch",
        .app_premap => "org.snowman.Fresh",
        .title_overlong => "\xc0\xaf",
        .tag_exact => @as([192]u8, @splat('t')) ++ "",
        .tag_long => @as([192]u8, @splat('t')) ++ "!",
        .description => "Boodskap ☃",
        .description_long => @as([380]u8, @splat('x')) ++ "雪ab",
        .tag_invalid, .description_invalid => "\xff",
        .tag_destroy => "",
    };
    const window = top orelse return error.NotToplevel;
    recordReceipt(state, "metadata_requested", 0, @backingInt(kind), @intCast(value.len), @intFromBool(std.unicode.utf8ValidateSlice(value)), 0);
    const session = conn.requests();
    switch (kind) {
        .app_id, .app_exact, .app_long, .app_invalid, .app_premap, .app_empty => try window.setAppId(session, value),
        .tag_exact, .tag_long, .tag_invalid => try (state.tag_manager orelse return error.NoTagManager).setToplevelTag(session, window, value),
        .description, .description_long, .description_invalid => try (state.tag_manager orelse return error.NoTagManager).setToplevelDescription(session, window, value),
        .tag_destroy => {
            try (state.tag_manager orelse return error.NoTagManager).destroy(session);
            state.tag_manager = null;
        },
        else => try window.setTitle(session, value),
    }
    try conn.flush();
    if (kind == .title_invalid or kind == .title_overlong) return true;
    try conn.roundtrip();
    record(state, "metadata_processed");
    return true;
}

// The deliberately malformed requests use the same real wire encoder as
// valid acknowledgments. The actor retains only eight configure snapshots.
fn ack_command(state: *State, conn: *Connection, bytes: []const u8) !bool {
    if (std.mem.eql(u8, bytes, "ack-hold")) {
        try conn.roundtrip();
        if (!state.configured or state.needs_paint or state.hold_configure) {
            return error.ConfigureFixtureNotReady;
        }
        state.hold_configure = true;
        record(state, "ack_holding");
        return true;
    }
    if (std.mem.eql(u8, bytes, "ack-paint")) {
        const selected = state.selected_configure orelse return error.NoSelectedConfigure;
        state.width = selected.width;
        state.height = selected.height;
        state.pending_fullscreen = selected.fullscreen;
        state.pending_maximized = selected.maximized;
        state.ack_serial = selected.serial;
        state.needs_paint = true;
        record(state, "ack_paint");
        return true;
    }
    if (!std.mem.startsWith(u8, bytes, "ack ")) return false;
    if (!state.hold_configure) return error.ConfigureNotHeld;
    const index = try std.fmt.parseInt(u8, bytes[4..], 10);
    if (index > state.held_count) return error.UnknownFixtureConfigure;
    const selected: ?Configure = if (index == 0) null else state.held_configures[index - 1];
    const serial = if (selected) |value| value.serial else 0;
    const role = state.xdg_surface orelse return error.NoXdgSurface;
    recordReceipt(state, "ack_requested", serial, index, @backingInt(role.id), 0, 0);
    try role.ackConfigure(conn.requests(), serial);
    try conn.flush();
    state.selected_configure = selected;
    return true;
}

const GeometryCase = enum {
    padded,
    scaled,
    clamped,
    small,
    large,
};

fn geometry_command(
    state: *State,
    conn: *Connection,
    presenter: *present.Presenter,
    bytes: []const u8,
) !bool {
    if (!std.mem.startsWith(u8, bytes, "geometry-")) return false;
    const kind = std.meta.stringToEnum(GeometryCase, bytes[9..]) orelse
        return error.InvalidGeometryFixture;
    const selected = state.selected_configure orelse return error.NoSelectedConfigure;
    if (!state.hold_configure or !selected.maximized or !presenter.ready()) {
        return error.MaximizedFixtureNotReady;
    }
    if (selected.width != 1280 or selected.height != 720) {
        return error.InvalidFixtureGeometry;
    }
    const scale: u32 = if (kind == .scaled) 2 else 1;
    const inset: i32 = if (kind == .padded) 16 else 0;
    const buffer_width: u32 = switch (kind) {
        .padded => 1312,
        .small => 1279,
        else => 1280 * scale,
    };
    const buffer_height: u32 = switch (kind) {
        .padded => 752,
        .large => 721,
        else => 720 * scale,
    };
    const geometry_width: i32 = switch (kind) {
        .clamped => 1300,
        else => 1280,
    };
    const geometry_height: i32 = switch (kind) {
        .clamped => 740,
        .large => 721,
        else => 720,
    };
    const session = conn.requests();
    const role = state.xdg_surface orelse return error.NoXdgSurface;
    const surface = state.surface orelse return error.NoSurface;
    const pool = state.main_pool orelse return error.NoBufferPool;
    const buffer = (try pool.acquire(buffer_width, buffer_height, .xrgb8888)) orelse
        return error.NoFixtureBuffer;
    fill_fixture_buffer(buffer, state.rgb, false);
    try surface.setBufferScale(session, @intCast(scale));
    try role.setWindowGeometry(session, inset, inset, geometry_width, geometry_height);
    recordReceipt(state, "geometry_layout", selected.serial, inset, inset, scale, @backingInt((state.shell orelse return error.NoXdgWmBase).id));
    recordReceipt(state, "geometry_requested", selected.serial, buffer_width, buffer_height, geometry_width, geometry_height);
    state.width = selected.width;
    state.height = selected.height;
    state.pending_maximized = selected.maximized;
    state.pending_fullscreen = selected.fullscreen;
    state.ack_serial = selected.serial;
    try presenter.present(buffer, .{});
    record_buffer_commit(state, buffer_width, buffer_height, false);
    return true;
}

// Each malformed probe uses a fresh surface where necessary. Its parent
// actor already has a mapped toplevel, so rejection must be isolated from
// the independent survivor. The roundtrip distinguishes acceptance from a
// disconnect or a timeout; no additional error is manufactured by cleanup.
const LifecycleCase = @import("xdg-lifecycle-wire.zig").LifecycleCase;

fn lifecycle_buffer(state: *State, conn: *Connection, surface: wl.Surface) !void {
    const pool = state.main_pool orelse return error.NoBufferPool;
    const buffer = (try pool.acquire(64, 64, .xrgb8888)) orelse
        return error.NoFixtureBuffer;
    fill_fixture_buffer(buffer, state.rgb, false);
    try surface.attach(conn.requests(), buffer.wl_buffer, 0, 0);
}

fn lifecycle_result(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    conn.roundtrip() catch |err| {
        if (err != error.ProtocolError) return err;
        const fault = conn.protocolError() orelse return error.MissingProtocolError;
        protocolError(state, conn);
        recordReceipt(state, "lifecycle_result", 0, @backingInt(kind), 1, @backingInt(fault.object), fault.code);
        state.lifecycle_exit = 3;
        return;
    };
    // A completed roundtrip is the observed acceptance outcome. The
    // obligation predicate determines whether acceptance was correct.
    // Disconnect without further requests that could mask that outcome.
    recordReceipt(state, "lifecycle_result", 0, @backingInt(kind), 0, 0, 0);
    state.lifecycle_exit = 4;
}

fn lifecycle_valid(state: *State, conn: *Connection) !void {
    const session = conn.requests();
    const primary = state.shell orelse return error.NoXdgWmBase;
    const registry = state.shell_registry orelse return error.NoShellRegistry;
    const global = state.shell_global orelse return error.NoShellGlobal;
    const second = try registry.bind(session, global, xdg.WmBase, state.xdg_version);
    const surface = try (state.compositor orelse return error.NoCompositor).createSurface(session);
    // A null pending attachment is not a non-null attached buffer.
    try surface.attach(session, null, 0, 0);
    const role = try second.getXdgSurface(session, surface);
    try conn.roundtrip();
    recordReceipt(state, "lifecycle_valid_created", 0, @backingInt(primary.id), @backingInt(second.id), @backingInt(role.id), @backingInt(surface.id));
    try role.destroy(session);
    try conn.roundtrip();
    // The underlying surface remains usable after the unconstructed XDG
    // base is destroyed. The other binding's mapped role remains alive.
    try surface.commit(session);
    try surface.destroy(session);
    try second.destroy(session);
    try conn.roundtrip();
    recordReceipt(state, "lifecycle_valid_retired", 0, @backingInt(primary.id), @backingInt(second.id), @backingInt(role.id), @backingInt(surface.id));
}

const BoundsInitial = struct {
    acked: bool = false,
    serial: u32 = 0,
};

fn on_bounds_initial(initial: *BoundsInitial, conn: *Connection, surface: xdg.Surface, event: xdg.Surface.Event) !void {
    if (initial.acked) return error.DuplicateFixtureInitialConfigure;
    initial.serial = event.configure.serial;
    try surface.ackConfigure(conn.requests(), initial.serial);
    initial.acked = true;
}

fn on_bounds_top(_: void, _: *Connection, _: xdg.Toplevel, _: xdg.Toplevel.Event) void {}

fn lifecycle_first_map_geometry(state: *State, conn: *Connection) !void {
    const session = conn.requests();
    const shell = state.shell orelse return error.NoXdgWmBase;
    const surface = try (state.compositor orelse return error.NoCompositor)
        .createSurface(session);
    const base = try shell.getXdgSurface(session, surface);
    const top = try base.getToplevel(session);
    var configure: BoundsInitial = .{};
    try conn.setListener(base, &configure, on_bounds_initial);
    try conn.setListener(top, {}, on_bounds_top);
    try base.setWindowGeometry(session, 2048, 2048, 32, 32);
    try surface.commit(session);
    // The private actor's outer runner also bounds wall-clock execution.
    try conn.flush();
    for (0..64) |_| {
        if (configure.acked) break;
        // zig-audit: acknowledge discard
        // reason: The configure listener owns the event effects.
        _ = try conn.dispatch();
    }
    if (!configure.acked) return error.NoFixtureInitialConfigure;
    try conn.clearListener(base);
    try conn.clearListener(top);
    recordReceipt(state, "bounds_initial_ack", configure.serial, @backingInt(base.id), 0, 0, 0);
    recordReceipt(state, "lifecycle_requested", 0, @backingInt(LifecycleCase.first_map_empty_geometry), @backingInt(base.id), @backingInt(surface.id), 0);
    try lifecycle_buffer(state, conn, surface);
    try surface.commit(session);
}

fn epoch_auxiliary(state: *State, conn: *Connection) !*Related {
    const related = try related_base_create(state, conn, 0, true);
    try related_create_role(related, conn, 0);
    try epoch_empty(related, conn);
    return related;
}

fn lifecycle_epoch_request(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const session = conn.requests();
    const root_role = state.xdg_surface orelse return error.NoXdgSurface;
    const root = state.surface orelse return error.NoSurface;
    switch (kind) {
        .foreign_serial, .retired_serial, .initial_unacked => {
            const related = try epoch_auxiliary(state, conn);
            const serial = related.state.held_configures[related.state.held_count - 1].serial;
            switch (kind) {
                .foreign_serial => {
                    recordReceipt(state, "lifecycle_requested", serial, @backingInt(kind), @backingInt(root_role.id), @backingInt(related.role.id), 0);
                    try root_role.ackConfigure(session, serial);
                },
                .retired_serial => {
                    try epoch_action(state, conn, 0, .retire);
                    try epoch_action(state, conn, 0, .role);
                    recordReceipt(state, "lifecycle_requested", serial, @backingInt(kind), @backingInt(related.role.id), @backingInt(related.surface.id), 0);
                    try related.role.ackConfigure(session, serial);
                },
                .initial_unacked => {
                    recordReceipt(state, "lifecycle_requested", serial, @backingInt(kind), @backingInt(related.role.id), @backingInt(related.surface.id), 0);
                    try lifecycle_buffer(state, conn, related.surface);
                    try related.surface.commit(session);
                },
                else => return error.UnknownLifecycleCase,
            }
        },
        .remap_unconfigured => {
            state.pause_paint = true;
            state.hold_configure = true;
            state.needs_paint = false;
            recordReceipt(state, "epoch_unmap", 0, 0, @backingInt(root_role.id), 0, 0);
            try root.attach(session, null, 0, 0);
            try root.commit(session);
            try conn.roundtrip();
            recordReceipt(state, "epoch_processed", 0, @backingInt(EpochAction.unmap), 0, 0, 0);
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(root_role.id), @backingInt(root.id), 0);
            try lifecycle_buffer(state, conn, root);
            try root.commit(session);
        },
        else => return error.UnknownLifecycleCase,
    }
}

fn lifecycle_roleless_request(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const session = conn.requests();
    const registry = state.shell_registry orelse return error.NoShellRegistry;
    const global = state.shell_global orelse return error.NoShellGlobal;
    const second = try registry.bind(session, global, xdg.WmBase, state.xdg_version);
    const surface = try (state.compositor orelse return error.NoCompositor).createSurface(session);
    const role = try second.getXdgSurface(session, surface);
    try conn.roundtrip();
    const primary = state.shell orelse return error.NoXdgWmBase;
    recordReceipt(state, "epoch_roleless", 0, @backingInt(second.id), @backingInt(role.id), @backingInt(surface.id), @backingInt(primary.id));
    if (kind == .roleless_base_destroy) {
        recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(second.id), @backingInt(role.id), 0);
        try second.destroy(session);
    } else {
        recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(role.id), @backingInt(surface.id), 0);
        try role.ackConfigure(session, 0);
    }
}

fn lifecycle_role_conflict(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const session = conn.requests();
    const shell = state.shell orelse return error.NoXdgWmBase;
    const root = state.surface orelse return error.NoSurface;
    const subcompositor = state.subcompositor orelse return error.NoSubcompositor;
    const surface = try (state.compositor orelse return error.NoCompositor).createSurface(session);
    switch (kind) {
        .subsurface_to_xdg, .retired_subsurface_to_xdg => {
            const child = try subcompositor.getSubsurface(session, surface, root);
            try conn.roundtrip();
            recordReceipt(state, "role_assigned", 0, @backingInt(kind), @backingInt(surface.id), @backingInt(child.id), @backingInt(root.id));
            if (kind == .retired_subsurface_to_xdg) {
                try child.destroy(session);
                try conn.roundtrip();
                recordReceipt(state, "role_retired", 0, @backingInt(kind), @backingInt(surface.id), @backingInt(child.id), 0);
            }
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(surface.id), @backingInt(child.id));
            // zig-audit: acknowledge discard
            // reason: Deliberately incompatible role request; never use its returned object.
            _ = try shell.getXdgSurface(session, surface);
        },
        .xdg_to_subsurface => {
            const base = try shell.getXdgSurface(session, surface);
            try conn.roundtrip();
            recordReceipt(state, "role_assigned", 0, @backingInt(kind), @backingInt(surface.id), @backingInt(base.id), @backingInt(root.id));
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(subcompositor.id), @backingInt(surface.id), @backingInt(base.id));
            // zig-audit: acknowledge discard
            // reason: Deliberately conflicting non-XDG role; no object use after the request.
            _ = try subcompositor.getSubsurface(session, surface, root);
        },
        .retired_toplevel_to_popup => {
            const base = try shell.getXdgSurface(session, surface);
            const top = try base.getToplevel(session);
            try conn.roundtrip();
            recordReceipt(state, "role_assigned", 0, @backingInt(kind), @backingInt(surface.id), @backingInt(top.id), @backingInt(base.id));
            try top.destroy(session);
            try conn.roundtrip();
            recordReceipt(state, "role_retired", 0, @backingInt(kind), @backingInt(surface.id), @backingInt(top.id), @backingInt(base.id));
            const positioner = try shell.createPositioner(session);
            try positioner.setSize(session, 32, 24);
            try positioner.setAnchorRect(session, 20, 20, 10, 10);
            try conn.roundtrip();
            const parent = state.xdg_surface orelse return error.NoXdgSurface;
            recordReceipt(state, "role_positioner", 0, @backingInt(base.id), @backingInt(parent.id), @backingInt(positioner.id), 0);
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(base.id), @backingInt(positioner.id));
            // zig-audit: acknowledge discard
            // reason: Valid positioner and mapped parent isolate the incompatible permanent role.
            _ = try base.getPopup(session, parent, positioner);
        },
        else => return error.UnknownLifecycleCase,
    }
}

// The committed maximized-size validator observes the protocol role state.
// The identical 64x64 content distinguishes a normal selection from a
// maximized selection without adding a server test hook or state copy.
fn lifecycle_latch_commit(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const selected = state.selected_configure orelse return error.NoSelectedConfigure;
    if (!state.hold_configure or state.held_count != 3 or
        selected.serial != state.held_configures[1].serial or
        selected.maximized != (kind == .latch_maximized) or
        state.held_configures[0].maximized == selected.maximized or
        state.held_configures[2].maximized == selected.maximized or
        (selected.maximized and (selected.width != 1280 or selected.height != 720)))
        return error.InvalidLatchFixture;
    const shell = state.shell orelse return error.NoXdgWmBase;
    const role = state.xdg_surface orelse return error.NoXdgSurface;
    const root = state.surface orelse return error.NoSurface;
    recordReceipt(state, "lifecycle_requested", selected.serial, @backingInt(kind), @backingInt(shell.id), @backingInt(role.id), @backingInt(root.id));
    try role.setWindowGeometry(conn.requests(), 0, 0, 64, 64);
    try lifecycle_buffer(state, conn, root);
    try root.commit(conn.requests());
    recordReceipt(state, "latch_commit", selected.serial, @backingInt(role.id), @backingInt(root.id), 64, 64);
}

const IncompleteRules = struct {
    size: bool = true,
    anchor: bool = true,
    width: i32 = 40,
    height: i32 = 20,
};

fn incomplete_rules(kind: LifecycleCase) !IncompleteRules {
    return switch (kind) {
        .positioner_missing_size, .reposition_missing_size => .{ .size = false },
        .positioner_missing_anchor, .reposition_missing_anchor => .{ .anchor = false },
        .positioner_zero_anchor_width => .{ .width = 0 },
        .positioner_zero_anchor_height, .reposition_zero_anchor_height => .{ .height = 0 },
        .positioner_zero_anchor_both => .{ .width = 0, .height = 0 },
        else => error.UnknownLifecycleCase,
    };
}

fn incomplete_positioner(state: *State, conn: *Connection, kind: LifecycleCase) !xdg.Positioner {
    const session = conn.requests();
    const rules = try incomplete_rules(kind);
    const shell = state.shell orelse return error.NoXdgWmBase;
    const positioner = try shell.createPositioner(session);
    if (rules.size) try positioner.setSize(session, 160, 96);
    if (rules.anchor) try positioner.setAnchorRect(session, 200, 120, rules.width, rules.height);
    // The zero anchor dimensions are legal setter values. A roundtrip
    // before get_popup/reposition isolates validation at consumption.
    try conn.roundtrip();
    recordReceipt(state, "xdg_positioner_size", 0, @backingInt(positioner.id), if (rules.size) 160 else 0, if (rules.size) 96 else 0, @intFromBool(rules.size));
    recordReceipt(state, "xdg_positioner_anchor_rect", 0, if (rules.anchor) 200 else 0, if (rules.anchor) 120 else 0, if (rules.anchor) rules.width else 0, if (rules.anchor) rules.height else 0);
    recordReceipt(state, "xdg_positioner_ready", 0, @backingInt(positioner.id), @backingInt(shell.id), @intFromBool(rules.anchor), 0);
    return positioner;
}

fn lifecycle_incomplete_positioner(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const session = conn.requests();
    const shell = state.shell orelse return error.NoXdgWmBase;
    const parent = state.xdg_surface orelse return error.NoXdgSurface;
    const positioner = try incomplete_positioner(state, conn, kind);
    const surface = try (state.compositor orelse return error.NoCompositor).createSurface(session);
    const base = try shell.getXdgSurface(session, surface);
    try conn.roundtrip();
    recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(base.id), @backingInt(positioner.id));
    recordReceipt(state, "xdg_popup_parent", 0, @backingInt(base.id), @backingInt(surface.id), @backingInt(parent.id), @backingInt(positioner.id));
    // zig-audit: acknowledge discard
    // reason: Deliberately incomplete positioner; no use of returned role.
    _ = try base.getPopup(session, parent, positioner);
}

fn lifecycle_positioner_setter(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const session = conn.requests();
    const shell = state.shell orelse return error.NoXdgWmBase;
    const positioner = try shell.createPositioner(session);
    try conn.roundtrip();
    recordReceipt(state, "xdg_positioner_ready", 0, @backingInt(positioner.id), @backingInt(shell.id), 0, 0);
    const args: [4]i64 = switch (kind) {
        .size_zero_width => .{ 1, 0, 96, 0 },
        .size_zero_height => .{ 1, 160, 0, 0 },
        .size_negative_width => .{ 1, -1, 96, 0 },
        .size_negative_height => .{ 1, 160, -1, 0 },
        .anchor_negative_width => .{ 2, -1, 20, 0 },
        .anchor_negative_height => .{ 2, 40, -1, 0 },
        .anchor_unknown => .{ 3, 9, 0, 0 },
        .gravity_unknown => .{ 4, 9, 0, 0 },
        .gravity_max => .{ 4, 0xffffffff, 0, 0 },
        .constraint_unknown => .{ 5, 64, 0, 0 },
        else => return error.UnknownLifecycleCase,
    };
    recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(positioner.id), @backingInt(shell.id), args[0]);
    recordReceipt(state, "xdg_positioner_setter", 0, args[0], args[1], args[2], args[3]);
    switch (args[0]) {
        1 => try positioner.setSize(session, @intCast(args[1]), @intCast(args[2])),
        2 => try positioner.setAnchorRect(session, 200, 120, @intCast(args[1]), @intCast(args[2])),
        3 => try positioner.setAnchor(session, @fromBackingInt(@intCast(@as(u32, @intCast(args[1]))))),
        4 => try positioner.setGravity(session, @fromBackingInt(@intCast(@as(u32, @intCast(args[1]))))),
        5 => try positioner.setConstraintAdjustment(session, @bitCast(@as(u32, @intCast(args[1])))),
        else => return error.UnknownLifecycleCase,
    }
}

fn lifecycle_reposition_incomplete(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const popup = try xdg_popup_at(state, 0);
    const role = popup.role orelse return error.NoXdgPopup;
    if (!popup.acknowledged or !popup.presenter.ready()) return error.InvalidPopupEpoch;
    const shell = state.shell orelse return error.NoXdgWmBase;
    const positioner = try incomplete_positioner(state, conn, kind);
    recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(role.id), @backingInt(positioner.id));
    recordReceipt(state, "xdg_popup_reposition_request", 0, @backingInt(role.id), @backingInt(positioner.id), 0x12345678, @backingInt(popup.base.id));
    popup.observe_invalid_reposition = true;
    try role.reposition(conn.requests(), positioner, 0x12345678);
}

fn lifecycle_popup_parent(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const session = conn.requests();
    const shell = state.shell orelse return error.NoXdgWmBase;
    const root = state.xdg_surface orelse return error.NoXdgSurface;
    const compositor = state.compositor orelse return error.NoCompositor;
    try xdg_positioner_set(state, conn, false);
    const positioner = state.xdg_positioner orelse return error.NoPositioner;
    const surface = try compositor.createSurface(session);
    const base = try shell.getXdgSurface(session, surface);
    if (kind == .popup_roleless_parent) {
        const parent_surface = try compositor.createSurface(session);
        const parent = try shell.getXdgSurface(session, parent_surface);
        try conn.roundtrip();
        recordReceipt(state, "popup_invalid_parent", 0, @backingInt(base.id), @backingInt(parent.id), @backingInt(parent_surface.id), @backingInt(positioner.id));
        recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(base.id), @backingInt(parent.id));
        // zig-audit: acknowledge discard
        // reason: Deliberately roleless parent; no use of returned role.
        _ = try base.getPopup(session, parent, positioner);
    } else {
        const popup = try base.getPopup(session, null, positioner);
        try conn.roundtrip();
        recordReceipt(state, "popup_invalid_parent", 0, @backingInt(base.id), 0, @backingInt(surface.id), @backingInt(positioner.id));
        recordReceipt(state, "popup_orphan_created", 0, @backingInt(popup.id), @backingInt(base.id), @backingInt(surface.id), @backingInt(root.id));
        recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(base.id), @backingInt(popup.id), @backingInt(surface.id));
        try surface.commit(session);
    }
}

fn lifecycle_popup_destroy(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const older = try xdg_popup_at(state, 0);
    const newer = try xdg_popup_at(state, 1);
    const role = older.role orelse return error.NoXdgPopup;
    const newer_role = newer.role orelse return error.NoXdgPopup;
    const shell = state.shell orelse return error.NoXdgWmBase;
    if (!older.acknowledged or !newer.acknowledged or
        !older.presenter.ready() or !newer.presenter.ready()) return error.InvalidPopupEpoch;
    recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(role.id), @backingInt(newer_role.id));
    try conn.clearListener(role);
    try role.destroy(conn.requests());
    older.role = null;
}

fn lifecycle_popup_unmapped(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const shell = state.shell orelse return error.NoXdgWmBase;
    const parent = if (kind == .popup_unmapped_toplevel) blk: {
        const related = try related_base_create(state, conn, 0, true);
        try related_create_role(related, conn, 0);
        recordReceipt(state, "popup_unmapped_parent", 0, @backingInt(related.role.id), @backingInt(related.surface.id), @backingInt(related.top.?.id), 1);
        break :blk related.role;
    } else blk: {
        const popup = try xdg_popup_at(state, 0);
        if (popup.serial != 0 or popup.acknowledged) return error.InvalidPopupEpoch;
        recordReceipt(state, "popup_unmapped_parent", 0, @backingInt(popup.base.id), @backingInt(popup.surface.id), @backingInt(popup.role.?.id), 0);
        break :blk popup.base;
    };
    // Parent has a role but has never committed a buffer. Configuration
    // of the child itself is legal; its first content admission is tested.
    const slot: usize = if (kind == .popup_unmapped_toplevel) 0 else 1;
    try xdg_popup_create(state, conn, slot, parent);
    try xdg_popup_empty(state, conn, slot);
    try xdg_popup_ack(state, conn, slot);
    const popup = try xdg_popup_at(state, slot);
    recordReceipt(state, "lifecycle_requested", popup.serial, @backingInt(kind), @backingInt(shell.id), @backingInt(popup.role.?.id), @backingInt(parent.id));
    try xdg_popup_submit(popup);
}

fn lifecycle_request(state: *State, conn: *Connection, kind: LifecycleCase) !void {
    const session = conn.requests();
    const shell = state.shell orelse return error.NoXdgWmBase;
    const role = state.xdg_surface orelse return error.NoXdgSurface;
    const root = state.surface orelse return error.NoSurface;
    switch (kind) {
        .pending_buffer, .committed_buffer => {
            const surface = try (state.compositor orelse return error.NoCompositor)
                .createSurface(session);
            try lifecycle_buffer(state, conn, surface);
            if (kind == .committed_buffer) try surface.commit(session);
            try conn.roundtrip();
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(surface.id), 0);
            // zig-audit: acknowledge discard
            // reason: Deliberately invalid construction; the new object is never used.
            _ = try shell.getXdgSurface(session, surface);
        },
        .duplicate_role => {
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(role.id), @backingInt(shell.id), 0);
            // zig-audit: acknowledge discard
            // reason: Deliberately duplicate role construction; do not use the returned ID.
            _ = try role.getToplevel(session);
        },
        .defunct_role => {
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(role.id), @backingInt(shell.id), 0);
            try role.destroy(session);
        },
        .defunct_base => {
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(role.id), 0);
            try shell.destroy(session);
        },
        .roleless_geometry, .unconfigured_buffer => {
            const surface = try (state.compositor orelse return error.NoCompositor)
                .createSurface(session);
            const base = try shell.getXdgSurface(session, surface);
            if (kind == .unconfigured_buffer) {
                // zig-audit: acknowledge discard
                // reason: No role events may arrive before the malformed first commit.
                _ = try base.getToplevel(session);
            }
            try conn.roundtrip();
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(base.id), @backingInt(surface.id), 0);
            if (kind == .roleless_geometry) {
                try base.setWindowGeometry(session, 0, 0, 64, 64);
            } else {
                try lifecycle_buffer(state, conn, surface);
                try surface.commit(session);
            }
        },
        .empty_geometry, .zero_geometry, .negative_geometry => {
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(role.id), @backingInt(root.id), 0);
            switch (kind) {
                .empty_geometry => {
                    // Positive request wholly beyond the current surface tree.
                    try role.setWindowGeometry(session, 2048, 2048, 32, 32);
                    try root.commit(session);
                },
                .zero_geometry => try role.setWindowGeometry(session, 0, 0, 0, 32),
                .negative_geometry => try role.setWindowGeometry(session, 0, 0, 32, -1),
                else => return error.UnknownLifecycleCase,
            }
        },
        .first_map_empty_geometry => try lifecycle_first_map_geometry(state, conn),
        .foreign_serial, .retired_serial, .initial_unacked, .remap_unconfigured => try lifecycle_epoch_request(state, conn, kind),
        .roleless_base_destroy, .roleless_ack => try lifecycle_roleless_request(state, conn, kind),
        .subsurface_to_xdg, .xdg_to_subsurface, .retired_subsurface_to_xdg, .retired_toplevel_to_popup => try lifecycle_role_conflict(state, conn, kind),
        .latch_maximized, .latch_normal => try lifecycle_latch_commit(state, conn, kind),
        .positioner_missing_size, .positioner_zero_anchor_height, .positioner_missing_anchor, .positioner_zero_anchor_width, .positioner_zero_anchor_both => try lifecycle_incomplete_positioner(state, conn, kind),
        .size_zero_width, .size_zero_height, .size_negative_width, .size_negative_height, .anchor_negative_width, .anchor_negative_height, .gravity_unknown, .gravity_max, .anchor_unknown, .constraint_unknown => try lifecycle_positioner_setter(state, conn, kind),
        .reposition_zero_anchor_height, .reposition_missing_size, .reposition_missing_anchor => try lifecycle_reposition_incomplete(state, conn, kind),
        .popup_roleless_parent, .popup_null_parent => try lifecycle_popup_parent(state, conn, kind),
        .popup_destroy_nested_parent, .popup_destroy_older_sibling => try lifecycle_popup_destroy(state, conn, kind),
        .popup_unmapped_parent, .popup_unmapped_toplevel => try lifecycle_popup_unmapped(state, conn, kind),
        .duplicate_base => {
            recordReceipt(state, "lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(root.id), 0);
            // zig-audit: acknowledge discard
            // reason: The existing wl_surface is already constructed.
            _ = try shell.getXdgSurface(session, root);
        },
    }
}

fn lifecycle_command(state: *State, conn: *Connection, bytes: []const u8) !bool {
    if (!std.mem.startsWith(u8, bytes, "lifecycle-")) return false;
    if (!state.configured or state.lifecycle_exit != null) return error.LifecycleNotReady;
    if (std.mem.eql(u8, bytes, "lifecycle-valid")) {
        try lifecycle_valid(state, conn);
        return true;
    }
    const kind = std.meta.stringToEnum(LifecycleCase, bytes[10..]) orelse
        return error.UnknownLifecycleCase;
    try lifecycle_request(state, conn, kind);
    try lifecycle_result(state, conn, kind);
    return true;
}

// A root and one synchronized child are sufficient to exercise the
// default extents, double buffering, and explicit geometry persistence.
// Content colors identify the actual rendered surface origins.
fn bounds_child_create(state: *State, conn: *Connection) !void {
    if (state.bounds_child != null) return error.BoundsChildExists;
    const session = conn.requests();
    const surface = try (state.compositor orelse return error.NoCompositor)
        .createSurface(session);
    const role = try (state.subcompositor orelse return error.NoSubcompositor)
        .getSubsurface(session, surface, state.surface orelse return error.NoSurface);
    const pool = try present.BufferPool.create(state.gpa, conn, state.popup_shm orelse return error.NoShm, .{});
    errdefer pool.destroy();
    const presenter = try present.Presenter.create(state.gpa, conn, surface);
    errdefer presenter.destroy();
    state.bounds_child = .{ .surface = surface, .role = role, .pool = pool, .presenter = presenter };
}

fn bounds_child_release(state: *State, conn: *Connection) !void {
    const child = state.bounds_child orelse return;
    try child.role.destroy(conn.requests());
    try child.surface.destroy(conn.requests());
    child.presenter.destroy();
    child.pool.destroy();
    state.bounds_child = null;
}

fn on_bounds_frame(state: *State, _: *Connection, _: wl.Callback, _: wl.Callback.Event) void {
    state.bounds_frame_pending = false;
    record(state, "bounds_frame");
}

const BoundsCase = enum(u8) {
    hold = 1,
    small = 2,
    child = 3,
    move = 4,
    commit = 5,
    explicit = 6,
    enlarge = 7,
    reclamp = 8,
    child_commit = 9,
    positive_origin = 10,
    normal_origin = 11,
    normal_child = 12,
};

fn bounds_commit(state: *State, conn: *Connection) !void {
    if (state.bounds_frame_pending) return error.BoundsFramePending;
    const surface = state.surface orelse return error.NoSurface;
    const callback = try surface.frame(conn.requests());
    try conn.setListener(callback, state, on_bounds_frame);
    state.bounds_frame_pending = true;
    try surface.commit(conn.requests());
    try conn.flush();
}

fn bounds_paint(state: *State, presenter: *present.Presenter, width: u32, height: u32) !void {
    if (!presenter.ready()) return error.BoundsFramePending;
    const pool = state.main_pool orelse return error.NoBufferPool;
    const buffer = (try pool.acquire(width, height, .xrgb8888)) orelse
        return error.NoFixtureBuffer;
    fill_fixture_buffer(buffer, state.rgb, false);
    try presenter.present(buffer, .{});
    record_buffer_commit(state, width, height, false);
}

fn bounds_stage(state: *State, conn: *Connection, kind: BoundsCase) !void {
    const session = conn.requests();
    const role = state.xdg_surface orelse return error.NoXdgSurface;
    switch (kind) {
        .child => {
            try bounds_child_create(state, conn);
            const child = state.bounds_child.?;
            try child.role.setPosition(session, -80, -40);
            const buffer = (try child.pool.acquire(64, 32, .xrgb8888)) orelse
                return error.NoFixtureBuffer;
            fill_fixture_buffer(buffer, 0x0000ff, false);
            try child.presenter.present(buffer, .{});
        },
        .move, .child_commit => {
            const child = state.bounds_child orelse return error.NoBoundsChild;
            try child.role.setPosition(session, if (kind == .move) -120 else -160, if (kind == .move) -60 else -80);
            // wl_subsurface position is parent double-buffered.
            if (kind == .child_commit) try child.surface.commit(session);
        },
        .explicit, .reclamp, .positive_origin, .normal_origin, .normal_child => {
            if (kind == .normal_child) {
                const child = state.bounds_child orelse return error.NoBoundsChild;
                try child.role.setPosition(session, 80, 50);
            }
            const rect: [4]i32 = switch (kind) {
                .explicit, .reclamp => .{ -160, -100, 520, 300 },
                .positive_origin => .{ 20, 10, 200, 100 },
                .normal_child => .{ 20, 10, 320, 180 },
                .normal_origin => .{ 40, 30, 320, 180 },
                else => return error.InvalidBoundsStage,
            };
            try role.setWindowGeometry(session, rect[0], rect[1], rect[2], rect[3]);
            recordReceipt(state, "bounds_geometry_request", 0, rect[0], rect[1], rect[2], rect[3]);
        },
        else => return error.InvalidBoundsStage,
    }
    try conn.roundtrip();
    recordReceipt(state, "bounds_staged", 0, @backingInt(kind), 0, 0, 0);
}

fn bounds_command(state: *State, conn: *Connection, presenter: *present.Presenter, bytes: []const u8) !bool {
    if (!std.mem.startsWith(u8, bytes, "bounds-")) return false;
    const kind = std.meta.stringToEnum(BoundsCase, bytes[7..]) orelse
        return error.UnknownBoundsCase;
    if (kind == .hold) {
        try conn.roundtrip();
        if (!state.configured or state.needs_paint or !presenter.ready() or
            !state.fullscreen) return error.BoundsFixtureNotReady;
        state.pause_paint = true;
        record(state, "bounds_held");
        return true;
    }
    if (!state.pause_paint or state.bounds_frame_pending)
        return error.BoundsFixtureNotReady;
    recordReceipt(state, "bounds_requested", 0, @backingInt(kind), 0, 0, 0);
    switch (kind) {
        .small => try bounds_paint(state, presenter, 400, 240),
        .enlarge => try bounds_paint(state, presenter, 600, 320),
        .commit => try bounds_commit(state, conn),
        .hold => return error.InvalidBoundsStage,
        else => try bounds_stage(state, conn, kind),
    }
    return true;
}

fn on_xdg_popup(popup: *XdgPopup, _: *Connection, role: xdg.Popup, event: xdg.Popup.Event) !void {
    if (popup.role == null or popup.role.?.id != role.id) return error.PopupRoleMismatch;
    if (popup.observe_invalid_reposition) return;
    switch (event) {
        .configure => |rect| {
            if ((popup.watch_reactive or popup.watch_reposition_batch) and popup.serial != 0) {
                popup.serial = 0;
                popup.acknowledged = false;
            }
            if (popup.serial != 0 or rect.width <= 0 or rect.height <= 0)
                return error.UnexpectedPopupConfigure;
            popup.rect = .{ rect.x, rect.y, rect.width, rect.height };
            recordReceipt(popup.owner, "xdg_popup_configure", 0, rect.x, rect.y, rect.width, rect.height);
        },
        .popup_done => {
            if (popup.dismissed and !popup.owner.popup_input_watch) return error.DuplicatePopupDone;
            popup.dismissed = true;
            recordReceipt(popup.owner, "xdg_popup_done", 0, @backingInt(role.id), @backingInt(popup.base.id), @backingInt(popup.surface.id), 0);
        },
        .repositioned => |value| {
            if (!popup.watch_reposition) return error.UnexpectedPopupReposition;
            recordReceipt(popup.owner, "xdg_popup_repositioned", 0, @backingInt(role.id), value.token, @backingInt(popup.base.id), 0);
        },
    }
}

fn on_xdg_popup_base(popup: *XdgPopup, _: *Connection, base: xdg.Surface, event: xdg.Surface.Event) !void {
    if (popup.base.id != base.id) return error.PopupRoleMismatch;
    if (popup.observe_invalid_reposition) return;
    if (popup.serial != 0 or popup.rect[2] <= 0 or popup.rect[3] <= 0)
        return error.UnexpectedPopupConfigure;
    popup.serial = event.configure.serial;
    recordReceipt(popup.owner, "xdg_popup_serial", popup.serial, @backingInt(base.id), @backingInt(popup.role.?.id), 0, 0);
}

// zig-audit: acknowledge anyopaque
// reason: The presenter hook borrows the stable popup owner.
fn on_xdg_popup_frame(context: ?*anyopaque, _: u32) void {
    // zig-audit: acknowledge ptr_cast
    // reason: The hook was registered with the original *XdgPopup.
    // zig-audit: acknowledge align_cast
    // reason: The XdgPopup pointer retains its original alignment.
    const popup: *XdgPopup = @ptrCast(@alignCast(context.?));
    recordReceipt(popup.owner, "xdg_popup_frame", popup.serial, @backingInt(popup.base.id), @backingInt(popup.surface.id), popup.rect[2], popup.rect[3]);
}

const PositionerRules = struct {
    rect: [4]i32 = .{ 1200, 650, 40, 30 },
    size: [2]i32 = .{ 160, 96 },
    offset: [2]i32 = .{ 10, 5 },
    anchor: xdg.Positioner.Anchor = .bottom_right,
    gravity: xdg.Positioner.Gravity = .bottom_right,
    adjustment: ?u32 = null,
    reactive: bool = false,
};

const Placement = enum {
    default_none,
    explicit_none,
    flip_x,
    flip_y,
    slide_x,
    slide_y,
    resize_x,
    resize_y,
    all,
    failed_flip,
    fallback,
    edge_center,
    center,
    tree_parent,
    tree_sibling,
    tree_child,
    reactive_shift,
    fixed_shift,
    parent_none,
    parent_size,
    parent_configure,
    parent_both,
    detached_right,
    detached_corner,
    detached_child,
    adjacent_right,
};

fn placement_rules(kind: Placement) PositionerRules {
    return switch (kind) {
        .default_none => .{},
        .explicit_none => .{ .adjustment = 0 },
        .flip_x => .{ .adjustment = 4 },
        .flip_y => .{ .adjustment = 8 },
        .slide_x => .{ .adjustment = 1 },
        .slide_y => .{ .adjustment = 2 },
        .resize_x => .{ .adjustment = 16 },
        .resize_y => .{ .adjustment = 32 },
        .all => .{ .adjustment = 63 },
        .failed_flip => .{ .size = .{ 1300, 96 }, .adjustment = 4 },
        .fallback => .{ .size = .{ 1300, 96 }, .adjustment = 21 },
        .edge_center => .{ .rect = .{ 400, 260, 60, 30 }, .size = .{ 120, 80 }, .anchor = .right, .gravity = .right, .offset = .{ -8, 10 }, .adjustment = 0 },
        .center => .{ .rect = .{ 400, 260, 60, 30 }, .size = .{ 120, 80 }, .anchor = .none, .gravity = .none, .offset = .{ -8, 10 }, .adjustment = 0 },
        .tree_parent => .{ .rect = .{ 200, 120, 40, 20 }, .size = .{ 240, 160 }, .anchor = .top_left, .gravity = .bottom_right, .offset = .{ 0, 0 }, .adjustment = 0 },
        .tree_sibling => .{ .rect = .{ 300, 180, 40, 20 }, .size = .{ 240, 160 }, .anchor = .top_left, .gravity = .bottom_right, .offset = .{ 0, 0 }, .adjustment = 0 },
        .tree_child => .{ .rect = .{ 80, 40, 20, 20 }, .size = .{ 120, 80 }, .anchor = .top_left, .gravity = .bottom_right, .offset = .{ 0, 0 }, .adjustment = 0 },
        .reactive_shift => .{ .rect = .{ 740, 120, 40, 20 }, .size = .{ 400, 80 }, .anchor = .top_left, .gravity = .bottom_right, .offset = .{ 0, 0 }, .adjustment = 1, .reactive = true },
        .fixed_shift => .{ .rect = .{ 740, 260, 40, 20 }, .size = .{ 400, 80 }, .anchor = .top_left, .gravity = .bottom_right, .offset = .{ 0, 0 }, .adjustment = 1 },
        .parent_none, .parent_size, .parent_configure, .parent_both => .{
            .rect = .{ 760, 120, 40, 20 },
            .size = .{ 400, 80 },
            .anchor = .top_left,
            .gravity = .bottom_right,
            .offset = .{ 0, 0 },
            .adjustment = 1,
        },
        .detached_right, .detached_corner, .detached_child, .adjacent_right => .{
            .rect = .{ 20, 20, 10, 10 },
            .size = if (kind == .detached_child) .{ 80, 64 } else .{ 120, 80 },
            .anchor = .top_left,
            .gravity = .bottom_right,
            .offset = switch (kind) {
                .detached_right => .{ 880, 100 },
                .detached_corner => .{ 880, 580 },
                .detached_child => .{ 130, 0 },
                .adjacent_right => .{ 800, 80 },
                // zig-audit: acknowledge unreachable
                // reason: The outer placement case admits only these four rules.
                else => unreachable,
            },
            .adjustment = 0,
        },
    };
}

fn xdg_positioner_queue(positioner: xdg.Positioner, conn: *Connection, rules: PositionerRules) !void {
    const session = conn.requests();
    try positioner.setSize(session, rules.size[0], rules.size[1]);
    try positioner.setAnchorRect(session, rules.rect[0], rules.rect[1], rules.rect[2], rules.rect[3]);
    try positioner.setAnchor(session, rules.anchor);
    try positioner.setGravity(session, rules.gravity);
    try positioner.setOffset(session, rules.offset[0], rules.offset[1]);
    if (rules.adjustment) |mask| try positioner.setConstraintAdjustment(session, @bitCast(mask));
    if (rules.reactive) try positioner.setReactive(session);
}

fn xdg_positioner_record(state: *State, positioner: xdg.Positioner, rules: PositionerRules) void {
    if (rules.reactive) recordReceipt(state, "xdg_positioner_reactive", 0, @backingInt(positioner.id), 0, 0, 0);
    recordReceipt(state, "xdg_positioner_size", 0, @backingInt(positioner.id), rules.size[0], rules.size[1], 1);
    recordReceipt(state, "xdg_positioner_anchor_rect", 0, rules.rect[0], rules.rect[1], rules.rect[2], rules.rect[3]);
    recordReceipt(state, "xdg_positioner_rules", 0, @backingInt(rules.anchor), @backingInt(rules.gravity), rules.offset[0], rules.offset[1]);
}

fn xdg_positioner_apply(state: *State, conn: *Connection, rules: PositionerRules) !void {
    const positioner = state.xdg_positioner orelse return error.NoPositioner;
    try xdg_positioner_queue(positioner, conn, rules);
    try conn.roundtrip();
    xdg_positioner_record(state, positioner, rules);
}

fn xdg_positioner_create(state: *State, conn: *Connection) !void {
    if (state.xdg_positioner != null) return error.PositionerAlreadyExists;
    state.xdg_positioner = try (state.shell orelse return error.NoXdgWmBase).createPositioner(conn.requests());
}

fn xdg_positioner_set(state: *State, conn: *Connection, second: bool) !void {
    if (!second) try xdg_positioner_create(state, conn);
    const rules: PositionerRules = if (second)
        .{ .rect = .{ 400, 260, 60, 30 }, .size = .{ 120, 80 }, .offset = .{ -8, 10 }, .anchor = .bottom_right, .gravity = .top_left }
    else
        .{ .rect = .{ 200, 120, 40, 20 }, .size = .{ 160, 96 }, .offset = .{ 5, 7 }, .anchor = .top_left, .gravity = .bottom_right };
    try xdg_positioner_apply(state, conn, rules);
}

fn xdg_positioner_placement(state: *State, conn: *Connection, bytes: []const u8) !void {
    const kind = std.meta.stringToEnum(Placement, bytes) orelse return error.UnknownPlacement;
    try xdg_positioner_create(state, conn);
    const rules = placement_rules(kind);
    try xdg_positioner_apply(state, conn, rules);
    recordReceipt(state, "xdg_positioner_adjustment", 0, @backingInt(state.xdg_positioner.?.id), rules.adjustment orelse 0, @intFromBool(rules.adjustment != null), 0);
    switch (kind) {
        .parent_none, .parent_size, .parent_configure, .parent_both => {
            const positioner = state.xdg_positioner.?;
            const parent = state.xdg_surface orelse return error.NoXdgSurface;
            const serial = state.ack_serial;
            // The ordinary parent fixture has no subsurface or viewport.
            // Use the acknowledged geometry of its actually committed buffer.
            if (!state.configured or serial == 0 or state.frames == 0 or
                state.buffer_width != state.width or state.buffer_height != state.height)
                return error.ParentHintGeometryUnavailable;
            const pos_id = @backingInt(positioner.id);
            const parent_id = @backingInt(parent.id);
            const width: i32 = @intCast(state.buffer_width);
            const height: i32 = @intCast(state.buffer_height);
            recordReceipt(
                state,
                "xdg_positioner_parent_context",
                serial,
                pos_id,
                parent_id,
                width,
                height,
            );
            if (kind == .parent_size or kind == .parent_both) {
                try positioner.setParentSize(conn.requests(), width, height);
                recordReceipt(
                    state,
                    "xdg_positioner_parent_size",
                    0,
                    pos_id,
                    parent_id,
                    width,
                    height,
                );
            }
            if (kind == .parent_configure or kind == .parent_both) {
                try positioner.setParentConfigure(conn.requests(), serial);
                recordReceipt(
                    state,
                    "xdg_positioner_parent_configure",
                    serial,
                    pos_id,
                    parent_id,
                    0,
                    0,
                );
            }
            try conn.roundtrip();
        },
        else => {},
    }
    recordReceipt(state, "xdg_popup_processed", 0, @backingInt(PopupAction.positioner), 0, 0, 0);
}

fn xdg_popup_at(state: *State, slot: usize) !*XdgPopup {
    if (slot >= state.xdg_popups.len) return error.InvalidPopupSlot;
    return if (state.xdg_popups[slot]) |*p| p else error.NoXdgPopup;
}

fn xdg_popup_queue_create(
    state: *State,
    conn: *Connection,
    slot: usize,
    parent: xdg.Surface,
) !void {
    if (slot >= state.xdg_popups.len or state.xdg_popups[slot] != null) return error.PopupAlreadyExists;
    const session = conn.requests();
    const positioner = state.xdg_positioner orelse return error.NoPositioner;
    const surface = try (state.compositor orelse return error.NoCompositor).createSurface(session);
    const base = try (state.shell orelse return error.NoXdgWmBase).getXdgSurface(session, surface);
    const role = try base.getPopup(session, parent, positioner);
    const pool = try present.BufferPool.create(state.gpa, conn, state.popup_shm orelse return error.NoShm, .{});
    errdefer pool.destroy();
    const presenter = try present.Presenter.create(state.gpa, conn, surface);
    errdefer presenter.destroy();
    state.xdg_popups[slot] = .{ .owner = state, .rgb = if (slot == 0) 0x0000ff else 0x00ff00, .surface = surface, .base = base, .role = role, .pool = pool, .presenter = presenter };
    errdefer state.xdg_popups[slot] = null;
    const popup = try xdg_popup_at(state, slot);
    presenter.on_frame = .{ .context = popup, .call = on_xdg_popup_frame };
    try conn.setListener(base, popup, on_xdg_popup_base);
    try conn.setListener(role, popup, on_xdg_popup);
    recordReceipt(
        state,
        "xdg_popup_parent",
        0,
        @backingInt(base.id),
        @backingInt(surface.id),
        @backingInt(parent.id),
        @backingInt(positioner.id),
    );
    recordReceipt(state, "xdg_popup_created", 0, @backingInt(role.id), @backingInt(base.id), @backingInt(surface.id), @backingInt(positioner.id));
}

fn xdg_popup_create(state: *State, conn: *Connection, slot: usize, parent: xdg.Surface) !void {
    try xdg_popup_queue_create(state, conn, slot, parent);
    try conn.roundtrip();
}

fn xdg_popup_empty(state: *State, conn: *Connection, slot: usize) !void {
    const popup = try xdg_popup_at(state, slot);
    if (popup.role == null or popup.serial != 0) return error.InvalidPopupEpoch;
    recordReceipt(state, "xdg_popup_empty", 0, @backingInt(popup.base.id), @backingInt(popup.surface.id), 0, 0);
    try popup.surface.commit(conn.requests());
    try conn.flush();
    for (0..64) |_| {
        if (popup.serial != 0) break;
        // zig-audit: acknowledge discard
        // reason: The registered configure listeners own event effects.
        _ = try conn.dispatch();
    }
    if (popup.serial == 0) return error.NoPopupConfigure;
}

fn xdg_popup_ack(state: *State, conn: *Connection, slot: usize) !void {
    const popup = try xdg_popup_at(state, slot);
    if (popup.serial == 0 or popup.acknowledged or popup.role == null) return error.InvalidPopupEpoch;
    try popup.base.ackConfigure(conn.requests(), popup.serial);
    try conn.roundtrip();
    popup.acknowledged = true;
    recordReceipt(state, "xdg_popup_ack", popup.serial, @backingInt(popup.base.id), 0, 0, 0);
}

fn xdg_popup_submit(popup: *XdgPopup) !void {
    if (!popup.acknowledged or popup.role == null or popup.dismissed or !popup.presenter.ready()) return error.InvalidPopupEpoch;
    const width: u32 = @intCast(popup.rect[2]);
    const height: u32 = @intCast(popup.rect[3]);
    if (width > 2048 or height > 2048) return error.InvalidConfigureSize;
    const buffer = (try popup.pool.acquire(width, height, .xrgb8888)) orelse return error.NoFixtureBuffer;
    fill_fixture_buffer(buffer, popup.rgb, false);
    try popup.presenter.present(buffer, .{});
    popup.committed_size = .{ @intCast(width), @intCast(height) };
    recordReceipt(popup.owner, "xdg_popup_buffer", popup.serial, @backingInt(popup.base.id), @backingInt(popup.surface.id), width, height);
}

fn xdg_popup_paint(state: *State, conn: *Connection, slot: usize) !void {
    try xdg_popup_submit(try xdg_popup_at(state, slot));
    try conn.roundtrip();
}

fn xdg_popup_retire(state: *State, conn: *Connection, slot: usize) !void {
    const popup = try xdg_popup_at(state, slot);
    const role = popup.role orelse return error.NoXdgPopup;
    if (!popup.presenter.ready() or popup.geometry_frame_pending) return error.PopupFramePending;
    try conn.clearListener(role);
    try role.destroy(conn.requests());
    popup.role = null;
    try conn.roundtrip();
    recordReceipt(state, "xdg_popup_retired", 0, @backingInt(role.id), @backingInt(popup.base.id), @backingInt(popup.surface.id), 0);
}

fn xdg_popup_drop(state: *State, conn: *Connection, slot: usize) !void {
    const popup = (try xdg_popup_at(state, slot)).*;
    if (popup.role != null) return error.PopupRoleStillAlive;
    try conn.clearListener(popup.base);
    try popup.base.destroy(conn.requests());
    try popup.surface.destroy(conn.requests());
    popup.presenter.destroy();
    popup.pool.destroy();
    state.xdg_popups[slot] = null;
    try conn.roundtrip();
    recordReceipt(state, "xdg_popup_dropped", 0, @backingInt(popup.base.id), @backingInt(popup.surface.id), 0, 0);
}

fn xdg_popup_begin_reposition(popup: *XdgPopup) !void {
    if (!popup.acknowledged or popup.dismissed or !popup.presenter.ready() or
        popup.geometry_frame_pending or popup.committed_size[0] <= 0) return error.InvalidPopupEpoch;
    popup.serial = 0;
    popup.acknowledged = false;
    popup.watch_reposition = true;
}

fn xdg_popup_queue_reposition(popup: *XdgPopup, conn: *Connection, positioner: xdg.Positioner, token: u32) !void {
    const role = popup.role orelse return error.NoXdgPopup;
    try role.reposition(conn.requests(), positioner, token);
    recordReceipt(popup.owner, "xdg_popup_reposition_request", 0, @backingInt(role.id), @backingInt(positioner.id), token, @backingInt(popup.base.id));
}

fn xdg_popup_reposition(state: *State, conn: *Connection, token: u32) !void {
    const popup = try xdg_popup_at(state, 0);
    const positioner = state.xdg_positioner orelse return error.NoPositioner;
    try xdg_popup_begin_reposition(popup);
    try xdg_popup_queue_reposition(popup, conn, positioner, token);
    try conn.flush();
    for (0..64) |_| {
        if (popup.serial != 0) break;
        // zig-audit: acknowledge discard
        // reason: Configure listeners own the event effects.
        _ = try conn.dispatch();
    }
    if (popup.serial == 0) return error.NoPopupConfigure;
    recordReceipt(state, "xdg_popup_processed", 0, @backingInt(PopupAction.reposition), 0, 0, 0);
}

// The actual encoder queues messages until Connection.flush.
// Check the entire batch is still queued before the first dispatch.
fn xdg_popup_wire_batch(popup: *XdgPopup, conn: *Connection) !void {
    const pending = conn.pendingCounts();
    if (pending.bytes == 0 or pending.fds != 0) return error.InvalidPopupBatch;
    recordReceipt(popup.owner, "xdg_popup_wire_batch", 0, @backingInt((popup.role orelse return error.NoXdgPopup).id), @backingInt(popup.base.id), @intCast(pending.bytes), @intCast(pending.fds));
}

fn xdg_popup_reposition_batch(state: *State, conn: *Connection) !void {
    const popup = try xdg_popup_at(state, 0);
    try conn.roundtrip();
    if (conn.pendingCounts().bytes != 0) return error.InvalidPopupBatch;
    try xdg_popup_begin_reposition(popup);
    popup.watch_reposition_batch = true;
    try xdg_positioner_create(state, conn);
    const positioner = state.xdg_positioner orelse return error.NoPositioner;
    const placements = [_]Placement{ .center, .edge_center, .tree_child };
    const tokens = [_]u32{ std.math.maxInt(u32), 0, 17 };
    for (placements, tokens) |placement, token| {
        const rules = placement_rules(placement);
        try xdg_positioner_queue(positioner, conn, rules);
        xdg_positioner_record(state, positioner, rules);
        recordReceipt(state, "xdg_positioner_adjustment", 0, @backingInt(positioner.id), rules.adjustment orelse 0, @intFromBool(rules.adjustment != null), 0);
        try xdg_popup_queue_reposition(popup, conn, positioner, token);
    }
    try positioner.destroy(conn.requests());
    state.xdg_positioner = null;
    recordReceipt(state, "xdg_positioner_dropped", 0, @backingInt(positioner.id), 0, 0, 0);
    try xdg_popup_wire_batch(popup, conn);
    try conn.flush();
    // The first roundtrip drains request processing; the second also
    // crosses its scheduled configure idle. Do not assume a token.
    try conn.roundtrip();
    try conn.roundtrip();
    if (popup.serial == 0) return error.NoPopupConfigure;
    popup.watch_reposition_batch = false;
}

fn on_popup_geometry_frame(popup: *XdgPopup, _: *Connection, _: wl.Callback, _: wl.Callback.Event) void {
    popup.geometry_frame_pending = false;
    recordReceipt(popup.owner, "xdg_popup_frame", popup.serial, @backingInt(popup.base.id), @backingInt(popup.surface.id), popup.rect[2], popup.rect[3]);
}

fn xdg_popup_commit(state: *State, conn: *Connection, slot: usize) !void {
    const popup = try xdg_popup_at(state, slot);
    if (!popup.acknowledged or popup.dismissed or popup.role == null or
        popup.geometry_frame_pending or !popup.presenter.ready() or
        !std.mem.eql(i32, &popup.committed_size, popup.rect[2..4])) return error.InvalidPopupEpoch;
    const callback = try popup.surface.frame(conn.requests());
    try conn.setListener(callback, popup, on_popup_geometry_frame);
    popup.geometry_frame_pending = true;
    recordReceipt(state, "xdg_popup_geometry_commit", popup.serial, @backingInt(popup.base.id), @backingInt(popup.surface.id), popup.rect[2], popup.rect[3]);
    try popup.surface.commit(conn.requests());
    try conn.roundtrip();
}

fn xdg_popup_reactive_probe(state: *State, conn: *Connection, slot: usize) !void {
    const popup = try xdg_popup_at(state, slot);
    if (!popup.watch_reactive or popup.dismissed or popup.committed_size[0] <= 0) return error.InvalidPopupEpoch;
    try conn.roundtrip();
    // A roundtrip after the parent frame witnesses presence or absence
    // without turning a missing configure into a runner timeout.
    recordReceipt(state, "xdg_popup_reactive_probe", popup.serial, @backingInt(popup.base.id), @intFromBool(!popup.acknowledged), popup.rect[0], popup.rect[1]);
    if (!popup.acknowledged) try xdg_popup_ack(state, conn, slot);
    try xdg_popup_commit(state, conn, slot);
}

fn xdg_popup_grab_command(state: *State, conn: *Connection, args: []const u8) !void {
    var fields = std.mem.tokenizeScalar(u8, args, ' ');
    const slot = try std.fmt.parseInt(usize, fields.next() orelse return error.InvalidPopupSlot, 10);
    if (!std.mem.eql(u8, fields.next() orelse return error.UnknownPopupAction, "button") or fields.next() != null) return error.UnknownPopupAction;
    const popup = try xdg_popup_at(state, slot);
    if (popup.serial != 0 or popup.dismissed) return error.InvalidPopupEpoch;
    if (state.popup_button_serial == 0) return error.NoFixtureButtonSerial;
    try (popup.role orelse return error.NoXdgPopup).grab(conn.requests(), state.seat orelse return error.NoSeat, state.popup_button_serial);
    try conn.roundtrip();
    if (popup.dismissed) return error.InvalidPopupEpoch;
    recordReceipt(state, "xdg_popup_processed", 0, @backingInt(PopupAction.grab), @intCast(slot), 0, 0);
}

const PopupAction = enum(u8) {
    positioner = 1,
    create,
    mutate,
    empty,
    ack,
    paint,
    retire,
    drop,
    positioner_drop,
    reposition,
    commit,
    watch,
    reactive_probe,
    grab,
    grab_watch,
    reposition_batch = 17,
};

fn xdg_popup_command(state: *State, conn: *Connection, bytes: []const u8) !bool {
    if (!std.mem.startsWith(u8, bytes, "xdg-popup-")) return false;
    if (std.mem.startsWith(u8, bytes[10..], "positioner ")) {
        try xdg_positioner_placement(state, conn, bytes[21..]);
        return true;
    }
    if (std.mem.startsWith(u8, bytes[10..], "grab ")) {
        try xdg_popup_grab_command(state, conn, bytes[15..]);
        return true;
    }
    if (std.mem.startsWith(u8, bytes[10..], "reposition ")) {
        try xdg_popup_reposition(state, conn, try std.fmt.parseInt(u32, bytes[21..], 10));
        return true;
    }
    var fields = std.mem.tokenizeScalar(u8, bytes[10..], ' ');
    const action = std.meta.stringToEnum(PopupAction, fields.next() orelse return error.UnknownPopupAction) orelse return error.UnknownPopupAction;
    const slot: usize = if (fields.next()) |value| try std.fmt.parseInt(usize, value, 10) else 0;
    if (slot >= state.xdg_popups.len) return error.InvalidPopupSlot;
    const parent_slot = if (fields.next()) |value| try std.fmt.parseInt(usize, value, 10) else null;
    if (fields.next() != null or (parent_slot != null and action != .create)) return error.UnknownPopupAction;
    switch (action) {
        .positioner => try xdg_positioner_set(state, conn, false),
        .mutate => try xdg_positioner_set(state, conn, true),
        .create => {
            const parent = if (parent_slot) |index| (try xdg_popup_at(state, index)).base else state.xdg_surface orelse return error.NoXdgSurface;
            try xdg_popup_create(state, conn, slot, parent);
        },
        .empty => try xdg_popup_empty(state, conn, slot),
        .ack => try xdg_popup_ack(state, conn, slot),
        .paint => try xdg_popup_paint(state, conn, slot),
        .commit => try xdg_popup_commit(state, conn, slot),
        .watch => (try xdg_popup_at(state, slot)).watch_reactive = true,
        .reactive_probe => try xdg_popup_reactive_probe(state, conn, slot),
        .grab_watch => state.popup_input_watch = true,
        .reposition_batch => try xdg_popup_reposition_batch(state, conn),
        .grab, .reposition => return error.UnknownPopupAction,
        .retire => try xdg_popup_retire(state, conn, slot),
        .drop => try xdg_popup_drop(state, conn, slot),
        .positioner_drop => {
            const positioner = state.xdg_positioner orelse return error.NoPositioner;
            try positioner.destroy(conn.requests());
            state.xdg_positioner = null;
            try conn.roundtrip();
            recordReceipt(state, "xdg_positioner_dropped", 0, @backingInt(positioner.id), 0, 0, 0);
        },
    }
    recordReceipt(state, "xdg_popup_processed", 0, @backingInt(action), @intCast(slot), 0, 0);
    return true;
}

fn on_view_batch_configure(
    configured: *bool,
    conn: *Connection,
    role: xdg.Surface,
    event: xdg.Surface.Event,
) !void {
    if (configured.*) return error.DuplicateBatchConfigure;
    try role.ackConfigure(conn.requests(), event.configure.serial);
    configured.* = true;
}

fn view_capacity_command(state: *State, conn: *Connection, bytes: []const u8) !bool {
    const overflow = std.mem.eql(u8, bytes, "view-overflow");
    const count: usize = if (overflow or std.mem.eql(u8, bytes, "view-fill-510"))
        510
    else if (std.mem.eql(u8, bytes, "view-fill-511"))
        511
    else
        return false;
    const compositor = state.compositor orelse return error.NoCompositor;
    const shell = state.shell orelse return error.NoXdgWmBase;
    const session = conn.requests();
    const Item = struct {
        surface: wl.Surface,
        role: xdg.Surface,
        top: xdg.Toplevel,
        configured: bool = false,
    };
    var items: [511]Item = undefined;
    for (items[0..count], 0..) |*item, index| {
        const surface = try compositor.createSurface(session);
        const role = try shell.getXdgSurface(session, surface);
        const top = try role.getToplevel(session);
        item.* = .{ .surface = surface, .role = role, .top = top };
        try conn.setListener(role, &item.configured, on_view_batch_configure);
        try surface.commit(session);
        // Bound queued requests and dispatch actual initial configures.
        if (index % 16 == 15) try conn.roundtrip();
    }
    for (0..8) |_| {
        try conn.roundtrip();
        for (items[0..count]) |item| {
            if (!item.configured) break;
        } else break;
    }
    for (items[0..count]) |item| {
        if (!item.configured) return error.BatchConfigureMissing;
    }
    recordReceipt(state, "view_batch_configured", 0, @intCast(count), 0, 0, 0);
    if (overflow) {
        // Two already mapped roots plus the 510 configured auxiliary roles.
        const surface = try compositor.createSurface(session);
        const role = try shell.getXdgSurface(session, surface);
        const top = try role.getToplevel(session);
        recordReceipt(state, "view_overflow_requested", 0, 513, 0, 0, 0);
        conn.roundtrip() catch |err| {
            if (err != error.ProtocolError) return err;
            for (items[0..count]) |item| try conn.clearListener(item.role);
            protocolError(state, conn);
            state.lifecycle_exit = 3;
            return true;
        };
        try top.destroy(session);
        return error.ViewOverflowAccepted;
    }
    for (items[0..count]) |item| {
        try conn.clearListener(item.role);
        try item.top.destroy(session);
        try item.role.destroy(session);
        try item.surface.destroy(session);
    }
    try conn.roundtrip();
    recordReceipt(state, "view_batch_retired", 0, @intCast(count), 0, 0, 0);
    return true;
}

// This fixture observes actual callback objects without using the
// presenter's normal single-outstanding-frame contract.
fn on_surface_frame(
    state: *State,
    _: *Connection,
    callback: wl.Callback,
    event: wl.Callback.Event,
) !void {
    for (state.core_frames, 0..) |slot, index| {
        if (slot == null or slot.?.id != callback.id) continue;
        if (state.core_frame_completed[index]) return error.DuplicateCoreFrame;
        state.core_frame_completed[index] = true;
        state.core_frames_done += 1;
        recordReceipt(
            state,
            "core_frame_done",
            event.done.callback_data,
            @backingInt(callback.id),
            @intCast(index + 1),
            @backingInt(state.surface.?.id),
            state.core_frames_done,
        );
        if (state.core_frames_done == 4) record(state, "core_frames_complete");
        return;
    }
    return error.UnknownCoreFrame;
}

fn request_surface_frames(state: *State, conn: *Connection) !void {
    const surface = state.surface orelse return error.NoSurface;
    std.debug.assert(state.core_frames_requested == 0 or state.core_frames_requested == 2);
    const first = state.core_frames_requested;
    for (first..first + 2) |index| {
        const callback = try surface.frame(conn.requests());
        try conn.setListener(callback, state, on_surface_frame);
        state.core_frames[index] = callback;
        state.core_frames_requested += 1;
        recordReceipt(
            state,
            "core_frame_requested",
            0,
            @backingInt(callback.id),
            @intCast(index + 1),
            @backingInt(surface.id),
            @intCast(index / 2 + 1),
        );
    }
}

fn surface_frame_command(state: *State, conn: *Connection, bytes: []const u8) !bool {
    const surface = state.surface orelse return false;
    if (std.mem.eql(u8, bytes, "core-frame-pending")) {
        if (state.frames == 0 or state.core_frames_requested != 0) return error.CoreFrameEpoch;
        const version = conn.requests().versionOf(.{ .id = surface.id, .stamp = surface.stamp }) orelse return error.NoSurface;
        recordReceipt(
            state,
            "core_surface_binding",
            0,
            state.core_advertised,
            version,
            @backingInt(surface.id),
            0,
        );
        try request_surface_frames(state, conn);
        try conn.roundtrip();
        if (state.core_frames_done != 0) return error.UncommittedFrameDelivered;
        recordReceipt(state, "core_frames_pending", 0, 2, 0, 0, 0);
    } else if (std.mem.eql(u8, bytes, "core-frame-submit")) {
        if (state.core_frames_requested != 2 or state.core_frames_done != 0)
            return error.CoreFrameEpoch;
        try conn.flush();
        try surface.commit(conn.requests());
        recordReceipt(state, "core_frame_commit", 0, 1, 2, @backingInt(surface.id), 0);
        try request_surface_frames(state, conn);
        try surface.commit(conn.requests());
        recordReceipt(state, "core_frame_commit", 0, 2, 2, @backingInt(surface.id), 0);
        const pending = conn.pendingCounts();
        if (pending.bytes != 40 or pending.fds != 0) return error.CoreFrameBatchSize;
        recordReceipt(state, "core_frame_batch", 0, 40, 2, 4, 0);
        try conn.flush();
        record(state, "core_frames_submitted");
    } else if (std.mem.eql(u8, bytes, "core-frame-barrier")) {
        if (state.core_frames_done != 4) return error.CoreFrameEpoch;
        try conn.roundtrip();
        for (state.core_frames) |slot| {
            if (conn.requests().versionOf(.{ .id = slot.?.id, .stamp = slot.?.stamp }) != null) return error.CoreFrameNotRetired;
        }
        recordReceipt(state, "core_frames_retired", 0, 4, state.core_frames_done, 0, 0);
    } else return false;
    return true;
}

fn command(
    state: *State,
    conn: *Connection,
    top: ?xdg.Toplevel,
    presenter: *present.Presenter,
    bytes: []const u8,
) !void {
    const s = conn.requests();
    if (try surface_frame_command(state, conn, bytes)) return;
    if (try layer_epoch_command(state, conn, bytes)) return;
    if (try xdg_popup_command(state, conn, bytes)) return;
    if (try epoch_command(state, conn, bytes)) return;
    if (try bounds_command(state, conn, presenter, bytes)) return;
    if (try lifecycle_command(state, conn, bytes)) return;
    if (try geometry_command(state, conn, presenter, bytes)) return;
    if (try ack_command(state, conn, bytes)) return;
    if (try metadata_command(state, conn, top, bytes)) return;
    if (try timing_command(state, conn, presenter, bytes)) return;
    if (try fifo_command(state, conn, bytes)) return;
    if (try content_hint_command(state, conn, bytes)) return;
    if (try foreign_parent_command(state, conn, bytes)) return;
    if (try parent_command(state, conn, top, bytes)) return;
    if (try size_hint_command(state, conn, top, bytes)) return;
    if (try view_capacity_command(state, conn, bytes)) return;
    if (try decorationCommand(state, conn, top, bytes)) return;
    if (try foreignCommand(state, conn, top, bytes)) return;
    if (std.mem.eql(u8, bytes, "input")) {
        try enableInput(state, conn);
    } else if (std.mem.eql(u8, bytes, "repaint")) {
        // A surviving client may have no outstanding configure or frame.
        // Request an actual fresh submission through the normal presenter.
        state.needs_paint = true;
    } else if (std.mem.eql(u8, bytes, "sync")) {
        try conn.roundtrip();
        record(state, "synced");
    } else if (std.mem.eql(u8, bytes, "key-a")) {
        try sendKeyA(state, conn);
    } else if (std.mem.startsWith(u8, bytes, "point ")) {
        // The scenario declares its logical desktop extent. These commands
        // exist only on this disposable actor, not Snowman's product CLI.
        const point = try parsePoint(bytes[6..]);
        const pointer = state.virtual_pointer orelse return error.PrivateInputUnavailable;
        try pointer.motionAbsolute(s, @truncate(monotonicNs() / 1_000_000), point.x, point.y, point.width, point.height);
        try pointer.frame(s);
        try conn.roundtrip();
        record(state, "motion_processed");
    } else if (std.mem.startsWith(u8, bytes, "button ")) {
        const button = try parseButton(bytes[7..]);
        const pointer = state.virtual_pointer orelse return error.PrivateInputUnavailable;
        try pointer.button(s, @truncate(monotonicNs() / 1_000_000), button.code, if (button.pressed) .pressed else .released);
        try pointer.frame(s);
        try conn.roundtrip();
        record(state, "button_processed");
    } else if (std.mem.eql(u8, bytes, "floating-rule-match")) {
        const window = top orelse return error.NotToplevel;
        try window.setAppId(s, "snowman.probe.float");
        try conn.roundtrip();
        record(state, "floating_rule_sent");
    } else if (std.mem.eql(u8, bytes, "maximize")) {
        record(state, "request_maximize");
        try (top orelse return error.NotToplevel).setMaximized(s);
    } else if (std.mem.eql(u8, bytes, "unmaximize")) {
        record(state, "request_unmaximize");
        try (top orelse return error.NotToplevel).unsetMaximized(s);
    } else if (std.mem.eql(u8, bytes, "fullscreen")) {
        state.preferred_output_null = true;
        record(state, "request_fullscreen");
        try (top orelse return error.NotToplevel).setFullscreen(s, null);
    } else if (std.mem.eql(u8, bytes, "small-fullscreen") or std.mem.eql(u8, bytes, "transparent-fullscreen")) {
        if (!state.fullscreen or !state.pending_fullscreen) return error.NotFullscreen;
        state.fullscreen_content = if (std.mem.eql(u8, bytes, "small-fullscreen")) .small else .transparent;
        state.needs_paint = true;
        record(state, if (state.fullscreen_content == .small) "request_small_content" else "request_transparent_content");
    } else if (std.mem.eql(u8, bytes, "restore")) {
        state.fullscreen_content = .normal;
        record(state, "request_restore");
        try (top orelse return error.NotToplevel).unsetFullscreen(s);
    } else if (std.mem.eql(u8, bytes, "poison-edge")) {
        const window = top orelse return error.NotToplevel;
        recordReceipt(state, "request_invalid_resize_edge", 0, @backingInt(window.id), 0xdead, 0, 0);
        const seat = state.seat orelse return error.NoSeat;
        try window.resize(s, seat, 0, @fromBackingInt(@intCast(0xdead)));
    } else if (std.mem.eql(u8, bytes, "exit")) {
        record(state, "request_exit");
        state.running = false;
    } else return error.UnknownCommand;
    try conn.flush();
}

fn ioLoop(state: *State, conn: *Connection, top: ?xdg.Toplevel, pool: *present.BufferPool, presenter: *present.Presenter) !u8 {
    var command_buf: [128]u8 = undefined;
    var command_len: usize = 0;
    try conn.flush();
    while (state.running) {
        // zig-audit: acknowledge discard
        // reason: Listener side-effects matter; the event count is not used for local scheduling.
        _ = conn.dispatchPending() catch |err| {
            if (err == error.ProtocolError) {
                protocolError(state, conn);
                record(state, "stopped");
                return 3;
            }
            return err;
        };
        if (!state.running) break;
        if (state.needs_paint) try paint(state, pool, presenter);
        for (state.related) |entry| {
            const related = entry orelse continue;
            if (related.state.configured and related.state.needs_paint) {
                try paint(&related.state, related.pool, related.presenter);
            }
        }
        // Requests queued by listeners belong to this reactor turn.
        try conn.flush();
        var fds: [2]linux.pollfd = .{
            try conn.pollInterest(),
            .{ .fd = 0, .events = linux.POLL.IN | linux.POLL.HUP },
        };
        const got = linux.poll(&fds, fds.len, 10_000);
        switch (std.posix.errno(got)) {
            .INTR => continue,
            .SUCCESS => {},
            else => return error.PollFailed,
        }
        if (got == 0) continue;
        if (fds[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR) != 0) {
            try conn.read();
        }
        if (fds[1].revents & (linux.POLL.IN | linux.POLL.HUP) != 0) {
            var buffer: [128]u8 = undefined;
            const n = linux.read(0, &buffer, buffer.len);
            switch (std.posix.errno(n)) {
                .INTR => continue,
                .SUCCESS => {},
                else => return error.CommandReadFailed,
            }
            if (n == 0) break;
            for (buffer[0..n]) |byte| {
                if (byte == '\n') {
                    try command(state, conn, top, presenter, command_buf[0..command_len]);
                    if (state.lifecycle_exit) |code| {
                        record(state, "stopped");
                        return code;
                    }
                    command_len = 0;
                } else {
                    if (command_len == command_buf.len) return error.CommandTooLong;
                    command_buf[command_len] = byte;
                    command_len += 1;
                }
            }
        }
    }
    record(state, "stopped");
    return 0;
}

/// Connects one disposable GUI actor and exchanges bounded test commands over stdin.
pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    if ((args.len != 3 and args.len != 4) or args[1].len == 0 or args[1].len > 40 or args[2].len != 6)
        return error.UsageActorAndHexRGB;
    for (args[1]) |b| if (!std.ascii.isLower(b) and !std.ascii.isDigit(b) and b != '-')
        return error.InvalidActor;
    const kind = if (args.len == 4) std.meta.stringToEnum(Role, args[3]) orelse return error.InvalidRole else .toplevel;
    var state: State = .{
        .gpa = init.gpa,
        .io = init.io,
        .actor = args[1],
        .tag_watch = kind == .tagged,
        .content_hint_watch = kind == .content_hint,
        .timing_probe = if (kind == .commit_timing or kind == .fifo) .{ .fifo_mode = kind == .fifo } else null,
        .foreign_parent = if (kind == .foreign_parent) .{
            .path = try std.fs.path.join(init.arena.allocator(), &.{
                init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDirectory,
                "foreign-parent-fixture-handle",
            }),
        } else null,
        .fullscreen_content = if (kind == .bounds_initial) .small else .normal,
        .pause_paint = kind == .decorated_wait or kind == .decoration_wait,
        .rgb = try std.fmt.parseInt(u32, args[2], 16),
        .seat_name = "seat0",
    };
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
    try conn.setListener(registry, &state, onRegistry);
    try conn.roundtrip();
    const compositor = state.compositor orelse return error.NoCompositor;
    const shell = state.shell orelse return error.NoXdgWmBase;
    try conn.setListener(shell, {}, onPing);
    const shm: *present.Shm = try .create(init.gpa, conn, state.shm orelse return error.NoShm);
    defer shm.destroy();
    try conn.roundtrip();
    const pool: *present.BufferPool = try .create(init.gpa, conn, shm, .{});
    defer pool.destroy();
    state.popup_shm = shm;
    state.main_pool = pool;
    const surface = try compositor.createSurface(s);
    state.surface = surface;
    const presenter: *present.Presenter = try .create(init.gpa, conn, surface);
    defer presenter.destroy();
    presenter.on_frame = .{ .context = &state, .call = onFrame };
    var top: ?xdg.Toplevel = null;
    if (kind != .background and kind != .overlay and kind != .panel) {
        const role = try shell.getXdgSurface(s, surface);
        const window = try role.getToplevel(s);
        state.xdg_surface = role;
        top = window;
        try conn.setListener(role, &state, onSurface);
        try conn.setListener(window, &state, onTop);
        if (kind == .tagged) {
            const manager = state.tag_manager orelse return error.NoTagManager;
            try manager.setToplevelTag(s, window, "settings");
            try manager.setToplevelDescription(s, window, "Instellings");
        }
        try window.setTitle(s, try init.arena.allocator().dupeSentinel(u8, state.actor, 0));
        try window.setAppId(s, if (std.mem.eql(u8, state.actor, "blue")) "snowman.probe.blue" else "snowman.probe");
    } else {
        const manager = state.layer_shell orelse return error.NoLayerShell;
        const level: zwlr.LayerShellV1.Layer = switch (kind) {
            .background => .background,
            .panel => .top,
            else => .overlay,
        };
        const role = try manager.getLayerSurface(s, surface, null, level, "snowman-hover-fixture");
        state.layer_surface = role;
        try conn.setListener(role, &state, onLayer);
        if (kind == .panel) {
            try configure_panel(role, conn);
        } else {
            try role.setSize(s, 0, 0);
            try role.setAnchor(s, .{ .top = true, .bottom = true, .left = true, .right = true });
            try role.setExclusiveZone(s, -1);
            try role.setKeyboardInteractivity(s, if (kind == .overlay) .exclusive else .none);
        }
    }
    if (kind == .bounds_initial) {
        const role = state.xdg_surface orelse return error.NoXdgSurface;
        try role.setWindowGeometry(s, -40, -20, 800, 400);
        try (top orelse return error.NotToplevel).setFullscreen(s, null);
        recordReceipt(&state, "bounds_initial_requested", 0, -40, -20, 800, 400);
    }
    if (kind == .decorated or kind == .decorated_wait) {
        try createDecoration(&state, conn, top orelse return error.NotToplevel);
        const decoration = state.decoration.?;
        try decoration.setMode(s, .server_side);
        // A roundtrip before initial empty commit must not have triggered
        // an XDG configure or a decoration event.
        try conn.roundtrip();
        if (state.configured or state.decoration_events != 0) return error.PrematureDecorationConfigure;
        record(&state, "decoration_preinitial");
    }
    if (state.layer_surface != null) {
        try conn.roundtrip();
        if (state.configured or state.ack_serial != 0) return error.PrematureLayerConfigure;
    }
    try surface.commit(s);
    record(&state, "started");
    record(&state, if (state.lock_global_seen) "lock_global_present" else "lock_global_absent");
    record(&state, if (state.workspace_global != null) "workspace_global_present" else "workspace_global_absent");
    record(&state, if (state.idle_manager != null and state.idle_notifier_v1 != null and state.idle_notifier_v2 != null) "idle_globals_present" else "idle_globals_absent");
    record(&state, if (state.decoration_manager != null) "decoration_global_present" else "decoration_global_absent");
    record(&state, if (state.foreign_global != null) "foreign_global_present" else "foreign_global_absent");
    record(&state, "text_globals_absent");
    defer for (0..state.related.len) |slot| {
        related_release(&state, slot);
    };
    const exit_code = try ioLoop(&state, conn, top, pool, presenter);
    if (exit_code == 0) {
        if (state.xdg_positioner != null) return error.PopupFixtureNotRetired;
        for (state.xdg_popups) |popup| {
            if (popup != null) return error.PopupFixtureNotRetired;
        }
        try bounds_child_release(&state, conn);
        for (0..state.related.len) |slot| {
            if (state.related[slot] != null) try related_drop(&state, conn, slot);
        }
        if (state.content_type != null) return error.ContentTypeNotRetired;
        if (state.content_type_manager) |manager| try manager.destroy(s);
        if (state.timing_probe) |probe| {
            if (probe.fifo_mode) {
                if (probe.fifo_receipts != 2 or probe.fifo_manager != null) return error.FifoProbeIncomplete;
            } else if (!probe.presented or !probe.feedback_only_presented or probe.manager != null) return error.TimingProbeIncomplete;
            if (probe.presentation) |presentation| try presentation.destroy(s);
        }
        if (state.foreign_parent) |fixture| {
            if (fixture.exported != null or fixture.imported != null) return error.ForeignParentNotRetired;
            if (fixture.exporter) |exporter| try exporter.destroy(s);
            if (fixture.importer) |importer| try importer.destroy(s);
        }
        try destroyDecoration(&state, conn);
        if (state.decoration_manager) |manager| try manager.destroy(s);
        if (top) |window| try window.destroy(s);
        if (state.xdg_surface) |role| try role.destroy(s);
        if (state.layer_surface) |role| try role.destroy(s);
        try surface.destroy(s);
        if (state.idle_manager) |manager| try manager.destroy(s);
        if (state.idle_notifier_v1) |notifier| try notifier.destroy(s);
        if (state.idle_notifier_v2) |notifier| try notifier.destroy(s);
        try conn.flush();
    }
    if (exit_code != 0) std.process.exit(exit_code);
}

test "private actor points and button edges are bounded and exact" {
    try std.testing.expectEqual(Point{ .x = 2055, .y = 123, .width = 2560, .height = 720 }, try parsePoint("2055 123 2560 720"));
    try std.testing.expectError(error.InvalidPoint, parsePoint("2560 0 2560 720"));
    try std.testing.expectError(error.InvalidPoint, parsePoint("0 0 0 0"));
    try std.testing.expectError(error.InvalidPoint, parsePoint("0 0 8193 720"));
    try std.testing.expectError(error.InvalidPoint, parsePoint("1 2 3 4 5"));
    try std.testing.expectEqual(Button{ .code = 274, .pressed = true }, try parseButton("middle down"));
    try std.testing.expectEqual(Button{ .code = 273, .pressed = false }, try parseButton("right up"));
    try std.testing.expectError(error.InvalidButton, parseButton("left click"));
    try std.testing.expectError(error.InvalidButton, parseButton("back down"));
    try std.testing.expectError(error.InvalidButton, parseButton("left up extra"));
}
