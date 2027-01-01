//! Owns the desktop actor's two stable popup slots, positioner, and input receipts.
const std = @import("std");
const Connection = @import("wayland-client").Connection;
const present = @import("wayland-present");
const protocol = @import("wayland-protocols");
const wl = protocol.wl;
const xdg = protocol.xdg;
const fixture = @import("fixture.zig");
const LifecycleCase = @import("xdg-lifecycle-wire.zig").LifecycleCase;

/// The live parent's geometry and configure receipt at the command boundary.
pub const Parent = struct {
    base: ?xdg.Surface,
    serial: u32,
    configured: bool,
    frames: u32,
    width: u32,
    height: u32,
    buffer_width: u32,
    buffer_height: u32,
};

// Bounded popup resources live at stable addresses within the actor.
const Popup = struct {
    owner: *Owner,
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

fn placementRules(kind: Placement) PositionerRules {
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

fn queuePositioner(positioner: xdg.Positioner, conn: *Connection, rules: PositionerRules) !void {
    const session = conn.requests();
    try positioner.setSize(session, rules.size[0], rules.size[1]);
    try positioner.setAnchorRect(session, rules.rect[0], rules.rect[1], rules.rect[2], rules.rect[3]);
    try positioner.setAnchor(session, rules.anchor);
    try positioner.setGravity(session, rules.gravity);
    try positioner.setOffset(session, rules.offset[0], rules.offset[1]);
    if (rules.adjustment) |mask| try positioner.setConstraintAdjustment(session, @bitCast(mask));
    if (rules.reactive) try positioner.setReactive(session);
}

const IncompleteRules = struct {
    size: bool = true,
    anchor: bool = true,
    width: i32 = 40,
    height: i32 = 20,
};

fn incompleteRules(kind: LifecycleCase) !IncompleteRules {
    return switch (kind) {
        .positioner_missing_size, .reposition_missing_size => .{ .size = false },
        .positioner_missing_anchor, .reposition_missing_anchor => .{ .anchor = false },
        .positioner_zero_anchor_width => .{ .width = 0 },
        .positioner_zero_anchor_height, .reposition_zero_anchor_height => .{ .height = 0 },
        .positioner_zero_anchor_both => .{ .width = 0, .height = 0 },
        else => error.UnknownLifecycleCase,
    };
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

fn onPopup(popup: *Popup, _: *Connection, role: xdg.Popup, event: xdg.Popup.Event) !void {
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
            popup.owner.record("xdg_popup_configure", 0, rect.x, rect.y, rect.width, rect.height);
        },
        .popup_done => {
            if (popup.dismissed and !popup.owner.input_watch) return error.DuplicatePopupDone;
            popup.dismissed = true;
            popup.owner.record("xdg_popup_done", 0, @backingInt(role.id), @backingInt(popup.base.id), @backingInt(popup.surface.id), 0);
        },
        .repositioned => |value| {
            if (!popup.watch_reposition) return error.UnexpectedPopupReposition;
            popup.owner.record("xdg_popup_repositioned", 0, @backingInt(role.id), value.token, @backingInt(popup.base.id), 0);
        },
    }
}

fn onPopupBase(popup: *Popup, _: *Connection, base: xdg.Surface, event: xdg.Surface.Event) !void {
    if (popup.base.id != base.id) return error.PopupRoleMismatch;
    if (popup.observe_invalid_reposition) return;
    if (popup.serial != 0 or popup.rect[2] <= 0 or popup.rect[3] <= 0)
        return error.UnexpectedPopupConfigure;
    popup.serial = event.configure.serial;
    popup.owner.record("xdg_popup_serial", popup.serial, @backingInt(base.id), @backingInt(popup.role.?.id), 0, 0);
}

// zig-audit: acknowledge anyopaque
// reason: The presenter hook borrows the stable popup owner.
fn onPopupFrame(context: ?*anyopaque, _: u32) void {
    // zig-audit: acknowledge ptr_cast
    // reason: The hook was registered with the original *Popup.
    // zig-audit: acknowledge align_cast
    // reason: The Popup pointer retains its original alignment.
    const popup: *Popup = @ptrCast(@alignCast(context.?));
    popup.owner.record("xdg_popup_frame", popup.serial, @backingInt(popup.base.id), @backingInt(popup.surface.id), popup.rect[2], popup.rect[3]);
}

fn submit(popup: *Popup) !void {
    if (!popup.acknowledged or popup.role == null or popup.dismissed or !popup.presenter.ready()) return error.InvalidPopupEpoch;
    const width: u32 = @intCast(popup.rect[2]);
    const height: u32 = @intCast(popup.rect[3]);
    if (width > 2048 or height > 2048) return error.InvalidConfigureSize;
    const buffer = (try popup.pool.acquire(width, height, .xrgb8888)) orelse wait: {
        // A frame callback permits another draw, but only a release returns
        // a pool slot. Unrelated events must not extend this paint's budget.
        const deadline = try @import("debug").clock.now(.MONOTONIC) + 2 * std.time.ns_per_s;
        const serial = popup.serial;
        while (true) {
            // zig-audit: acknowledge discard
            // reason: Recheck the popup epoch and pool after every dispatch, regardless of event count.
            _ = popup.presenter.conn.dispatchUntil(deadline) catch |err| switch (err) {
                error.Timeout => return error.PopupBufferTimeout,
                else => return err,
            };
            if (popup.dismissed or !popup.acknowledged or popup.serial != serial) return error.InvalidPopupEpoch;
            if (try popup.pool.acquire(width, height, .xrgb8888)) |available| break :wait available;
        }
    };
    fixture.fillBuffer(buffer, popup.rgb, false);
    try popup.presenter.present(buffer, .{});
    popup.committed_size = .{ @intCast(width), @intCast(height) };
    popup.owner.record("xdg_popup_buffer", popup.serial, @backingInt(popup.base.id), @backingInt(popup.surface.id), width, height);
}

fn beginReposition(popup: *Popup) !void {
    if (!popup.acknowledged or popup.dismissed or !popup.presenter.ready() or
        popup.geometry_frame_pending or popup.committed_size[0] <= 0) return error.InvalidPopupEpoch;
    popup.serial = 0;
    popup.acknowledged = false;
    popup.watch_reposition = true;
}

fn queueReposition(popup: *Popup, conn: *Connection, positioner: xdg.Positioner, token: u32) !void {
    const role = popup.role orelse return error.NoXdgPopup;
    try role.reposition(conn.requests(), positioner, token);
    popup.owner.record("xdg_popup_reposition_request", 0, @backingInt(role.id), @backingInt(positioner.id), token, @backingInt(popup.base.id));
}

// The actual encoder queues messages until Connection.flush.
// Check the entire batch is still queued before the first dispatch.
fn wireBatch(popup: *Popup, conn: *Connection) !void {
    const pending = conn.pendingCounts();
    if (pending.bytes == 0 or pending.fds != 0) return error.InvalidPopupBatch;
    popup.owner.record("xdg_popup_wire_batch", 0, @backingInt((popup.role orelse return error.NoXdgPopup).id), @backingInt(popup.base.id), @intCast(pending.bytes), @intCast(pending.fds));
}

fn onGeometryFrame(popup: *Popup, _: *Connection, _: wl.Callback, _: wl.Callback.Event) void {
    popup.geometry_frame_pending = false;
    popup.owner.record("xdg_popup_frame", popup.serial, @backingInt(popup.base.id), @backingInt(popup.surface.id), popup.rect[2], popup.rect[3]);
}

/// Popup protocol state owned at a stable address in the actor.
pub const Owner = struct {
    gpa: std.mem.Allocator = undefined,
    compositor: ?wl.Compositor = null,
    shell: ?xdg.WmBase = null,
    shm: ?*present.Shm = null,
    receipt: ?*const fixture.Receipt = null,
    positioner: ?xdg.Positioner = null,
    slots: [2]?Popup = @splat(null),
    input_watch: bool = false,
    pointer_surface: u32 = 0,
    button_serial: u32 = 0,

    fn record(state: *const Owner, event: []const u8, serial: u32, a: i64, b: i64, d: i64, e: i64) void {
        fixture.recordReceipt(state.receipt.?.*, event, serial, a, b, d, e);
    }

    /// Observe popup input before the desktop actor records its own focus edges.
    pub fn pointer(state: *Owner, event: wl.Pointer.Event, seat: ?wl.Seat) void {
        switch (event) {
            .enter => |entered| {
                state.pointer_surface = @backingInt(entered.surface.id);
                if (state.input_watch) state.record("xdg_popup_pointer_enter", entered.serial, state.pointer_surface, 0, 0, 0);
            },
            .leave => {
                if (state.input_watch) state.record("xdg_popup_pointer_leave", 0, state.pointer_surface, 0, 0, 0);
                state.pointer_surface = 0;
            },
            .button => |button| {
                if (state.input_watch) {
                    if (button.button == 272 and button.state == .pressed) state.button_serial = button.serial;
                    state.record("xdg_popup_button", button.serial, state.pointer_surface, button.button, @backingInt(button.state), @backingInt(seat.?.id));
                }
            },
            else => {},
        }
    }

    fn releaseSlot(state: *Owner, slot: usize) void {
        const popup = state.slots[slot] orelse return;
        popup.presenter.destroy();
        popup.pool.destroy();
        state.slots[slot] = null;
    }

    /// Release remaining local buffers on actor exit, including protocol failures.
    pub fn deinit(state: *Owner) void {
        for (0..state.slots.len) |slot| state.releaseSlot(slot);
    }

    /// Successful actor exit requires explicit retirement of every popup role.
    pub fn requireRetired(state: *const Owner) !void {
        if (state.positioner != null) return error.PopupFixtureNotRetired;
        for (state.slots) |slot| if (slot != null) return error.PopupFixtureNotRetired;
    }

    fn recordPositioner(state: *Owner, positioner: xdg.Positioner, rules: PositionerRules) void {
        if (rules.reactive) state.record("xdg_positioner_reactive", 0, @backingInt(positioner.id), 0, 0, 0);
        state.record("xdg_positioner_size", 0, @backingInt(positioner.id), rules.size[0], rules.size[1], 1);
        state.record("xdg_positioner_anchor_rect", 0, rules.rect[0], rules.rect[1], rules.rect[2], rules.rect[3]);
        state.record("xdg_positioner_rules", 0, @backingInt(rules.anchor), @backingInt(rules.gravity), rules.offset[0], rules.offset[1]);
    }

    fn applyPositioner(state: *Owner, conn: *Connection, rules: PositionerRules) !void {
        const positioner = state.positioner orelse return error.NoPositioner;
        try queuePositioner(positioner, conn, rules);
        try conn.roundtrip();
        state.recordPositioner(positioner, rules);
    }

    fn createPositioner(state: *Owner, conn: *Connection) !void {
        if (state.positioner != null) return error.PositionerAlreadyExists;
        state.positioner = try (state.shell orelse return error.NoXdgWmBase).createPositioner(conn.requests());
    }

    fn setPositioner(state: *Owner, conn: *Connection, second: bool) !void {
        if (!second) try state.createPositioner(conn);
        const rules: PositionerRules = if (second)
            .{ .rect = .{ 400, 260, 60, 30 }, .size = .{ 120, 80 }, .offset = .{ -8, 10 }, .anchor = .bottom_right, .gravity = .top_left }
        else
            .{ .rect = .{ 200, 120, 40, 20 }, .size = .{ 160, 96 }, .offset = .{ 5, 7 }, .anchor = .top_left, .gravity = .bottom_right };
        try state.applyPositioner(conn, rules);
    }

    fn placePositioner(state: *Owner, conn: *Connection, parent_context: Parent, bytes: []const u8) !void {
        const kind = std.meta.stringToEnum(Placement, bytes) orelse return error.UnknownPlacement;
        try state.createPositioner(conn);
        const rules = placementRules(kind);
        try state.applyPositioner(conn, rules);
        state.record("xdg_positioner_adjustment", 0, @backingInt(state.positioner.?.id), rules.adjustment orelse 0, @intFromBool(rules.adjustment != null), 0);
        switch (kind) {
            .parent_none, .parent_size, .parent_configure, .parent_both => {
                const positioner = state.positioner.?;
                const parent = parent_context.base orelse return error.NoXdgSurface;
                const serial = parent_context.serial;
                // The ordinary parent fixture has no subsurface or viewport.
                // Use the acknowledged geometry of its actually committed buffer.
                if (!parent_context.configured or serial == 0 or parent_context.frames == 0 or
                    parent_context.buffer_width != parent_context.width or parent_context.buffer_height != parent_context.height)
                    return error.ParentHintGeometryUnavailable;
                const pos_id = @backingInt(positioner.id);
                const parent_id = @backingInt(parent.id);
                const width: i32 = @intCast(parent_context.buffer_width);
                const height: i32 = @intCast(parent_context.buffer_height);
                state.record(
                    "xdg_positioner_parent_context",
                    serial,
                    pos_id,
                    parent_id,
                    width,
                    height,
                );
                if (kind == .parent_size or kind == .parent_both) {
                    try positioner.setParentSize(conn.requests(), width, height);
                    state.record(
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
                    state.record(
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
        state.record("xdg_popup_processed", 0, @backingInt(PopupAction.positioner), 0, 0, 0);
    }

    fn at(state: *Owner, slot: usize) !*Popup {
        if (slot >= state.slots.len) return error.InvalidPopupSlot;
        return if (state.slots[slot]) |*p| p else error.NoXdgPopup;
    }

    fn queueCreate(
        state: *Owner,
        conn: *Connection,
        slot: usize,
        parent: xdg.Surface,
    ) !void {
        if (slot >= state.slots.len or state.slots[slot] != null) return error.PopupAlreadyExists;
        const session = conn.requests();
        const positioner = state.positioner orelse return error.NoPositioner;
        const surface = try (state.compositor orelse return error.NoCompositor).createSurface(session);
        const base = try (state.shell orelse return error.NoXdgWmBase).getXdgSurface(session, surface);
        const role = try base.getPopup(session, parent, positioner);
        const pool = try present.BufferPool.create(state.gpa, conn, state.shm orelse return error.NoShm, .{});
        errdefer pool.destroy();
        const presenter = try present.Presenter.create(state.gpa, conn, surface);
        errdefer presenter.destroy();
        state.slots[slot] = .{ .owner = state, .rgb = if (slot == 0) 0x0000ff else 0x00ff00, .surface = surface, .base = base, .role = role, .pool = pool, .presenter = presenter };
        errdefer state.slots[slot] = null;
        const popup = try state.at(slot);
        presenter.on_frame = .{ .context = popup, .call = onPopupFrame };
        try conn.setListener(base, popup, onPopupBase);
        try conn.setListener(role, popup, onPopup);
        state.record(
            "xdg_popup_parent",
            0,
            @backingInt(base.id),
            @backingInt(surface.id),
            @backingInt(parent.id),
            @backingInt(positioner.id),
        );
        state.record("xdg_popup_created", 0, @backingInt(role.id), @backingInt(base.id), @backingInt(surface.id), @backingInt(positioner.id));
    }

    fn create(state: *Owner, conn: *Connection, slot: usize, parent: xdg.Surface) !void {
        try state.queueCreate(conn, slot, parent);
        try conn.roundtrip();
    }

    fn empty(state: *Owner, conn: *Connection, slot: usize) !void {
        const popup = try state.at(slot);
        if (popup.role == null or popup.serial != 0) return error.InvalidPopupEpoch;
        state.record("xdg_popup_empty", 0, @backingInt(popup.base.id), @backingInt(popup.surface.id), 0, 0);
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

    fn ack(state: *Owner, conn: *Connection, slot: usize) !void {
        const popup = try state.at(slot);
        if (popup.serial == 0 or popup.acknowledged or popup.role == null) return error.InvalidPopupEpoch;
        try popup.base.ackConfigure(conn.requests(), popup.serial);
        try conn.roundtrip();
        popup.acknowledged = true;
        state.record("xdg_popup_ack", popup.serial, @backingInt(popup.base.id), 0, 0, 0);
    }

    fn paint(state: *Owner, conn: *Connection, slot: usize) !void {
        try submit(try state.at(slot));
        try conn.roundtrip();
    }

    fn retire(state: *Owner, conn: *Connection, slot: usize) !void {
        const popup = try state.at(slot);
        const role = popup.role orelse return error.NoXdgPopup;
        if (!popup.presenter.ready() or popup.geometry_frame_pending) return error.PopupFramePending;
        try conn.clearListener(role);
        try role.destroy(conn.requests());
        popup.role = null;
        try conn.roundtrip();
        state.record("xdg_popup_retired", 0, @backingInt(role.id), @backingInt(popup.base.id), @backingInt(popup.surface.id), 0);
    }

    fn drop(state: *Owner, conn: *Connection, slot: usize) !void {
        const popup = (try state.at(slot)).*;
        if (popup.role != null) return error.PopupRoleStillAlive;
        try conn.clearListener(popup.base);
        try popup.base.destroy(conn.requests());
        try popup.surface.destroy(conn.requests());
        state.releaseSlot(slot);
        try conn.roundtrip();
        state.record("xdg_popup_dropped", 0, @backingInt(popup.base.id), @backingInt(popup.surface.id), 0, 0);
    }

    fn reposition(state: *Owner, conn: *Connection, token: u32) !void {
        const popup = try state.at(0);
        const positioner = state.positioner orelse return error.NoPositioner;
        try beginReposition(popup);
        try queueReposition(popup, conn, positioner, token);
        try conn.flush();
        for (0..64) |_| {
            if (popup.serial != 0) break;
            // zig-audit: acknowledge discard
            // reason: Configure listeners own the event effects.
            _ = try conn.dispatch();
        }
        if (popup.serial == 0) return error.NoPopupConfigure;
        state.record("xdg_popup_processed", 0, @backingInt(PopupAction.reposition), 0, 0, 0);
    }

    fn repositionBatch(state: *Owner, conn: *Connection) !void {
        const popup = try state.at(0);
        try conn.roundtrip();
        if (conn.pendingCounts().bytes != 0) return error.InvalidPopupBatch;
        try beginReposition(popup);
        popup.watch_reposition_batch = true;
        try state.createPositioner(conn);
        const positioner = state.positioner orelse return error.NoPositioner;
        const placements = [_]Placement{ .center, .edge_center, .tree_child };
        const tokens = [_]u32{ std.math.maxInt(u32), 0, 17 };
        for (placements, tokens) |placement, token| {
            const rules = placementRules(placement);
            try queuePositioner(positioner, conn, rules);
            state.recordPositioner(positioner, rules);
            state.record("xdg_positioner_adjustment", 0, @backingInt(positioner.id), rules.adjustment orelse 0, @intFromBool(rules.adjustment != null), 0);
            try queueReposition(popup, conn, positioner, token);
        }
        try positioner.destroy(conn.requests());
        state.positioner = null;
        state.record("xdg_positioner_dropped", 0, @backingInt(positioner.id), 0, 0, 0);
        try wireBatch(popup, conn);
        try conn.flush();
        // The first roundtrip drains request processing; the second also
        // crosses its scheduled configure idle. Do not assume a token.
        try conn.roundtrip();
        try conn.roundtrip();
        if (popup.serial == 0) return error.NoPopupConfigure;
        popup.watch_reposition_batch = false;
    }

    fn commit(state: *Owner, conn: *Connection, slot: usize) !void {
        const popup = try state.at(slot);
        if (!popup.acknowledged or popup.dismissed or popup.role == null or
            popup.geometry_frame_pending or !popup.presenter.ready() or
            !std.mem.eql(i32, &popup.committed_size, popup.rect[2..4])) return error.InvalidPopupEpoch;
        const callback = try popup.surface.frame(conn.requests());
        try conn.setListener(callback, popup, onGeometryFrame);
        popup.geometry_frame_pending = true;
        state.record("xdg_popup_geometry_commit", popup.serial, @backingInt(popup.base.id), @backingInt(popup.surface.id), popup.rect[2], popup.rect[3]);
        try popup.surface.commit(conn.requests());
        try conn.roundtrip();
    }

    fn reactiveProbe(state: *Owner, conn: *Connection, slot: usize) !void {
        const popup = try state.at(slot);
        if (!popup.watch_reactive or popup.dismissed or popup.committed_size[0] <= 0) return error.InvalidPopupEpoch;
        try conn.roundtrip();
        // A roundtrip after the parent frame witnesses presence or absence
        // without turning a missing configure into a runner timeout.
        state.record("xdg_popup_reactive_probe", popup.serial, @backingInt(popup.base.id), @intFromBool(!popup.acknowledged), popup.rect[0], popup.rect[1]);
        if (!popup.acknowledged) try state.ack(conn, slot);
        try state.commit(conn, slot);
    }

    fn grabCommand(state: *Owner, conn: *Connection, seat: ?wl.Seat, args: []const u8) !void {
        var fields = std.mem.tokenizeScalar(u8, args, ' ');
        const slot = try std.fmt.parseInt(usize, fields.next() orelse return error.InvalidPopupSlot, 10);
        if (!std.mem.eql(u8, fields.next() orelse return error.UnknownPopupAction, "button") or fields.next() != null) return error.UnknownPopupAction;
        const popup = try state.at(slot);
        if (popup.serial != 0 or popup.dismissed) return error.InvalidPopupEpoch;
        if (state.button_serial == 0) return error.NoFixtureButtonSerial;
        try (popup.role orelse return error.NoXdgPopup).grab(conn.requests(), seat orelse return error.NoSeat, state.button_serial);
        try conn.roundtrip();
        if (popup.dismissed) return error.InvalidPopupEpoch;
        state.record("xdg_popup_processed", 0, @backingInt(PopupAction.grab), @intCast(slot), 0, 0);
    }

    fn incompletePositioner(state: *Owner, conn: *Connection, kind: LifecycleCase) !xdg.Positioner {
        const session = conn.requests();
        const rules = try incompleteRules(kind);
        const shell = state.shell orelse return error.NoXdgWmBase;
        const positioner = try shell.createPositioner(session);
        if (rules.size) try positioner.setSize(session, 160, 96);
        if (rules.anchor) try positioner.setAnchorRect(session, 200, 120, rules.width, rules.height);
        // The zero anchor dimensions are legal setter values. A roundtrip
        // before get_popup/reposition isolates validation at consumption.
        try conn.roundtrip();
        state.record("xdg_positioner_size", 0, @backingInt(positioner.id), if (rules.size) 160 else 0, if (rules.size) 96 else 0, @intFromBool(rules.size));
        state.record("xdg_positioner_anchor_rect", 0, if (rules.anchor) 200 else 0, if (rules.anchor) 120 else 0, if (rules.anchor) rules.width else 0, if (rules.anchor) rules.height else 0);
        state.record("xdg_positioner_ready", 0, @backingInt(positioner.id), @backingInt(shell.id), @intFromBool(rules.anchor), 0);
        return positioner;
    }

    /// Consume an intentionally incomplete positioner on a new popup.
    pub fn probeIncomplete(state: *Owner, conn: *Connection, kind: LifecycleCase, root: xdg.Surface) !void {
        const session = conn.requests();
        const shell = state.shell orelse return error.NoXdgWmBase;
        const parent = root;
        const positioner = try state.incompletePositioner(conn, kind);
        const surface = try (state.compositor orelse return error.NoCompositor).createSurface(session);
        const base = try shell.getXdgSurface(session, surface);
        try conn.roundtrip();
        state.record("lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(base.id), @backingInt(positioner.id));
        state.record("xdg_popup_parent", 0, @backingInt(base.id), @backingInt(surface.id), @backingInt(parent.id), @backingInt(positioner.id));
        // zig-audit: acknowledge discard
        // reason: Deliberately incomplete positioner; no use of returned role.
        _ = try base.getPopup(session, parent, positioner);
    }

    /// Submit a terminal malformed positioner setter.
    pub fn probeSetter(state: *Owner, conn: *Connection, kind: LifecycleCase) !void {
        const session = conn.requests();
        const shell = state.shell orelse return error.NoXdgWmBase;
        const positioner = try shell.createPositioner(session);
        try conn.roundtrip();
        state.record("xdg_positioner_ready", 0, @backingInt(positioner.id), @backingInt(shell.id), 0, 0);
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
        state.record("lifecycle_requested", 0, @backingInt(kind), @backingInt(positioner.id), @backingInt(shell.id), args[0]);
        state.record("xdg_positioner_setter", 0, args[0], args[1], args[2], args[3]);
        switch (args[0]) {
            1 => try positioner.setSize(session, @intCast(args[1]), @intCast(args[2])),
            2 => try positioner.setAnchorRect(session, 200, 120, @intCast(args[1]), @intCast(args[2])),
            3 => try positioner.setAnchor(session, @fromBackingInt(@intCast(@as(u32, @intCast(args[1]))))),
            4 => try positioner.setGravity(session, @fromBackingInt(@intCast(@as(u32, @intCast(args[1]))))),
            5 => try positioner.setConstraintAdjustment(session, @bitCast(@as(u32, @intCast(args[1])))),
            else => return error.UnknownLifecycleCase,
        }
    }

    /// Reposition an acknowledged popup with an incomplete positioner.
    pub fn probeReposition(state: *Owner, conn: *Connection, kind: LifecycleCase) !void {
        const popup = try state.at(0);
        const role = popup.role orelse return error.NoXdgPopup;
        if (!popup.acknowledged or !popup.presenter.ready()) return error.InvalidPopupEpoch;
        const shell = state.shell orelse return error.NoXdgWmBase;
        const positioner = try state.incompletePositioner(conn, kind);
        state.record("lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(role.id), @backingInt(positioner.id));
        state.record("xdg_popup_reposition_request", 0, @backingInt(role.id), @backingInt(positioner.id), 0x12345678, @backingInt(popup.base.id));
        popup.observe_invalid_reposition = true;
        try role.reposition(conn.requests(), positioner, 0x12345678);
    }

    /// Exercise roleless or null-parent popup admission.
    pub fn probeParent(state: *Owner, conn: *Connection, kind: LifecycleCase, root: xdg.Surface) !void {
        const session = conn.requests();
        const shell = state.shell orelse return error.NoXdgWmBase;
        const compositor = state.compositor orelse return error.NoCompositor;
        try state.setPositioner(conn, false);
        const positioner = state.positioner orelse return error.NoPositioner;
        const surface = try compositor.createSurface(session);
        const base = try shell.getXdgSurface(session, surface);
        if (kind == .popup_roleless_parent) {
            const parent_surface = try compositor.createSurface(session);
            const parent = try shell.getXdgSurface(session, parent_surface);
            try conn.roundtrip();
            state.record("popup_invalid_parent", 0, @backingInt(base.id), @backingInt(parent.id), @backingInt(parent_surface.id), @backingInt(positioner.id));
            state.record("lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(base.id), @backingInt(parent.id));
            // zig-audit: acknowledge discard
            // reason: Deliberately roleless parent; no use of returned role.
            _ = try base.getPopup(session, parent, positioner);
        } else {
            const popup = try base.getPopup(session, null, positioner);
            try conn.roundtrip();
            state.record("popup_invalid_parent", 0, @backingInt(base.id), 0, @backingInt(surface.id), @backingInt(positioner.id));
            state.record("popup_orphan_created", 0, @backingInt(popup.id), @backingInt(base.id), @backingInt(surface.id), @backingInt(root.id));
            state.record("lifecycle_requested", 0, @backingInt(kind), @backingInt(base.id), @backingInt(popup.id), @backingInt(surface.id));
            try surface.commit(session);
        }
    }

    /// Destroy an older popup while a newer popup is live.
    pub fn probeDestroy(state: *Owner, conn: *Connection, kind: LifecycleCase) !void {
        const older = try state.at(0);
        const newer = try state.at(1);
        const role = older.role orelse return error.NoXdgPopup;
        const newer_role = newer.role orelse return error.NoXdgPopup;
        const shell = state.shell orelse return error.NoXdgWmBase;
        if (!older.acknowledged or !newer.acknowledged or
            !older.presenter.ready() or !newer.presenter.ready()) return error.InvalidPopupEpoch;
        state.record("lifecycle_requested", 0, @backingInt(kind), @backingInt(shell.id), @backingInt(role.id), @backingInt(newer_role.id));
        try conn.clearListener(role);
        try role.destroy(conn.requests());
        older.role = null;
    }

    /// Attempt first content on a popup whose parent has never mapped.
    pub fn probeUnmapped(state: *Owner, conn: *Connection, kind: LifecycleCase, toplevel: ?xdg.Surface) !void {
        const shell = state.shell orelse return error.NoXdgWmBase;
        const parent = if (kind == .popup_unmapped_toplevel) toplevel orelse return error.NoXdgSurface else blk: {
            const popup = try state.at(0);
            if (popup.serial != 0 or popup.acknowledged) return error.InvalidPopupEpoch;
            state.record("popup_unmapped_parent", 0, @backingInt(popup.base.id), @backingInt(popup.surface.id), @backingInt(popup.role.?.id), 0);
            break :blk popup.base;
        };
        // Parent has a role but has never committed a buffer. Configuration
        // of the child itself is legal; its first content admission is tested.
        const slot: usize = if (kind == .popup_unmapped_toplevel) 0 else 1;
        try state.create(conn, slot, parent);
        try state.empty(conn, slot);
        try state.ack(conn, slot);
        const popup = try state.at(slot);
        state.record("lifecycle_requested", popup.serial, @backingInt(kind), @backingInt(shell.id), @backingInt(popup.role.?.id), @backingInt(parent.id));
        try submit(popup);
    }

    /// Dispatch one popup command, or decline unrelated actor commands.
    pub fn command(state: *Owner, conn: *Connection, parent_context: Parent, seat: ?wl.Seat, bytes: []const u8) !bool {
        if (!std.mem.startsWith(u8, bytes, "xdg-popup-")) return false;
        if (std.mem.startsWith(u8, bytes[10..], "positioner ")) {
            try state.placePositioner(conn, parent_context, bytes[21..]);
            return true;
        }
        if (std.mem.startsWith(u8, bytes[10..], "grab ")) {
            try state.grabCommand(conn, seat, bytes[15..]);
            return true;
        }
        if (std.mem.startsWith(u8, bytes[10..], "reposition ")) {
            try state.reposition(conn, try std.fmt.parseInt(u32, bytes[21..], 10));
            return true;
        }
        var fields = std.mem.tokenizeScalar(u8, bytes[10..], ' ');
        const action = std.meta.stringToEnum(PopupAction, fields.next() orelse return error.UnknownPopupAction) orelse return error.UnknownPopupAction;
        const slot: usize = if (fields.next()) |value| try std.fmt.parseInt(usize, value, 10) else 0;
        if (slot >= state.slots.len) return error.InvalidPopupSlot;
        const parent_slot = if (fields.next()) |value| try std.fmt.parseInt(usize, value, 10) else null;
        if (fields.next() != null or (parent_slot != null and action != .create)) return error.UnknownPopupAction;
        switch (action) {
            .positioner => try state.setPositioner(conn, false),
            .mutate => try state.setPositioner(conn, true),
            .create => {
                const parent = if (parent_slot) |index| (try state.at(index)).base else parent_context.base orelse return error.NoXdgSurface;
                try state.create(conn, slot, parent);
            },
            .empty => try state.empty(conn, slot),
            .ack => try state.ack(conn, slot),
            .paint => try state.paint(conn, slot),
            .commit => try state.commit(conn, slot),
            .watch => (try state.at(slot)).watch_reactive = true,
            .reactive_probe => try state.reactiveProbe(conn, slot),
            .grab_watch => state.input_watch = true,
            .reposition_batch => try state.repositionBatch(conn),
            .grab, .reposition => return error.UnknownPopupAction,
            .retire => try state.retire(conn, slot),
            .drop => try state.drop(conn, slot),
            .positioner_drop => {
                const positioner = state.positioner orelse return error.NoPositioner;
                try positioner.destroy(conn.requests());
                state.positioner = null;
                try conn.roundtrip();
                state.record("xdg_positioner_dropped", 0, @backingInt(positioner.id), 0, 0, 0);
            },
        }
        state.record("xdg_popup_processed", 0, @backingInt(action), @intCast(slot), 0, 0);
        return true;
    }
};

test "popup action receipt numbers and bounded slots retain their wire contract" {
    const actions = [_]PopupAction{
        .positioner,      .create,     .mutate, .empty, .ack,            .paint, .retire,     .drop,
        .positioner_drop, .reposition, .commit, .watch, .reactive_probe, .grab,  .grab_watch, .reposition_batch,
    };
    const numbers = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 17 };
    for (actions, numbers) |action, number| try std.testing.expectEqual(number, @backingInt(action));
    var owner: Owner = .{};
    try owner.requireRetired();
    try std.testing.expectError(error.NoXdgPopup, owner.at(0));
    try std.testing.expectError(error.NoXdgPopup, owner.at(1));
    try std.testing.expectError(error.InvalidPopupSlot, owner.at(2));
}
