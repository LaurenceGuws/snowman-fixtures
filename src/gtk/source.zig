//! Real GTK producer for the explicit optional ordinary source test.
//! No compositor or recipient state is accessible to this client.
const std = @import("std");
const c = @import("gtk_abi");

const State = struct {
    loop: *c.GMainLoop,
    area: *c.GtkWidget,
    color: u8 = 'r',
    failed: bool = false,
    // zig-audit: acknowledge anyopaque
    // reason: GTK returns the exact registered draw context.
    fn draw(_: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
        // zig-audit: acknowledge ptr_cast
        // reason: Only the stable State registers this draw function.
        // zig-audit: acknowledge align_cast
        // reason: GTK retains the caller's original alignment.
        const self: *State = @ptrCast(@alignCast(data.?));
        c.cairo_set_source_rgb(cr, @floatFromInt(@intFromBool(self.color == 'r')), @floatFromInt(@intFromBool(self.color == 'g')), @floatFromInt(@intFromBool(self.color == 'b')));
        c.cairo_paint(cr);
    }

    // zig-audit: acknowledge anyopaque
    // reason: The GLib fd callback borrows this exact State.
    fn command(fd: c_int, _: c.GIOCondition, data: ?*anyopaque) callconv(.c) c.gboolean {
        // zig-audit: acknowledge ptr_cast
        // reason: The control socket is registered with State.
        // zig-audit: acknowledge align_cast
        // reason: GLib preserves the context alignment.
        const self: *State = @ptrCast(@alignCast(data.?));
        var key: u8 = undefined;
        const got = c.recv(fd, &key, 1, c.MSG_DONTWAIT);
        if (got != 1 or key == 'q') {
            self.failed = got != 1;
            c.g_main_loop_quit(self.loop);
            return 1;
        }
        if (key != 'g' and key != 'b') {
            self.failed = true;
            c.g_main_loop_quit(self.loop);
            return 1;
        }
        self.color = key;
        c.gtk_widget_queue_draw(self.area);
        return 1;
    }
};

/// Report through libc because GTK changes its process environment.
pub fn report(bytes: []const u8) void {
    if (std.c.write(2, bytes.ptr, bytes.len) != @as(isize, @intCast(bytes.len))) return;
}

/// Produce controlled paints, or view the optional synthetic lock trial,
/// on the explicitly provided display and control descriptor.
pub fn run(mode: []const u8, fd: c_int) !void {
    if (c.gtk_init_check() == 0) return error.GtkInit;
    if (std.mem.eql(u8, mode, "lock-trial")) return viewTrial(fd);
    const widget = c.gtk_window_new() orelse return error.Window;
    // zig-audit: acknowledge ptr_cast
    // reason: gtk_window_new constructs exactly GtkWindow.
    const window: *c.GtkWindow = @ptrCast(widget);
    defer c.gtk_window_destroy(window);
    const area = c.gtk_drawing_area_new() orelse return error.DrawingArea;
    const loop = c.g_main_loop_new(null, 0) orelse return error.MainLoop;
    defer c.g_main_loop_unref(loop);
    var state: State = .{ .loop = loop, .area = area };
    // zig-audit: acknowledge ptr_cast
    // reason: gtk_drawing_area_new constructs exactly GtkDrawingArea.
    c.gtk_drawing_area_set_draw_func(@ptrCast(area), State.draw, &state, null);
    c.gtk_window_set_decorated(window, 0);
    c.gtk_window_set_default_size(window, 80, 48);
    c.gtk_window_set_resizable(window, 0);
    c.gtk_window_set_child(window, area);
    c.gtk_window_present(window);
    // zig-audit: acknowledge ptr_cast
    // reason: GtkWindow implements GtkNative.
    const actual = c.gtk_native_get_renderer(@ptrCast(window)) orelse return error.Renderer;
    // zig-audit: acknowledge ptr_cast
    // reason: GskRenderer derives from GTypeInstance.
    // zig-audit: acknowledge align_cast
    // reason: GTK owns a correctly aligned GObject instance behind its opaque renderer pointer.
    const name = c.g_type_name_from_instance(@ptrCast(@alignCast(actual))) orelse return error.Renderer;
    const actual_name = std.mem.span(name);
    const expected = if (std.mem.eql(u8, mode, "cairo"))
        "GskCairoRenderer"
    else if (std.mem.eql(u8, mode, "gl"))
        "GskGLRenderer"
    else if (std.mem.eql(u8, mode, "vulkan"))
        "GskVulkanRenderer"
    else
        return error.Renderer;
    if (!std.mem.eql(u8, actual_name, expected)) {
        report("GTK renderer fallback: ");
        report(actual_name);
        report("\n");
        return error.RendererFallback;
    }
    const display = c.gdk_display_get_default() orelse return error.Display;
    const monitors = c.gdk_display_get_monitors(display) orelse return error.Monitors;
    if (c.g_list_model_get_n_items(monitors) != 0) return error.PhysicalOutput;
    report("GTK producer actual=");
    report(actual_name);
    report(" monitors=0\n");
    const source = c.g_unix_fd_add(fd, c.G_IO_IN | c.G_IO_HUP | c.G_IO_ERR, State.command, &state);
    if (source == 0) return error.Control;
    c.g_main_loop_run(loop);
    if (c.g_source_remove(source) == 0) return error.ControlRetirement;
    if (state.failed) return error.Control;
}

// Only the optional viewer opens a normal window. Its one button returns
// a checkpoint number. There is no text field or keyboard forwarding.
// Synthetic lock-trial wire v1. The Snowman test owns the independent
// other endpoint; only these wire values cross the process boundary.
const Trial = struct {
    const Step = enum(u8) { ready, empty, denied, partial, black, recovered, suffix, restored };
    const widths = [_]usize{ 1280, 960 };
    const height = 720;
};
const Viewer = struct {
    loop: *c.GMainLoop,
    fd: c_int,
    pictures: [2]*c.GtkPicture,
    button: *c.GtkWidget,
    status: *c.GtkLabel,
    stage: ?Trial.Step = null,
    finished: bool = false,

    // zig-audit: acknowledge anyopaque
    // reason: All viewer callbacks are registered on this stack-owned window.
    fn context(data: ?*anyopaque) *Viewer {
        // zig-audit: acknowledge ptr_cast
        // reason: The callbacks borrow the exact registered Viewer.
        // zig-audit: acknowledge align_cast
        // reason: The stable Viewer retains its allocation alignment.
        return @ptrCast(@alignCast(data.?));
    }

    // zig-audit: acknowledge anyopaque
    // reason: Only the current window supplies the borrowed Viewer.
    fn cancel(_: *c.GtkWindow, data: ?*anyopaque) callconv(.c) c.gboolean {
        c.g_main_loop_quit(context(data).loop);
        return 1;
    }

    // zig-audit: acknowledge anyopaque
    // reason: Only the current action button supplies the Viewer.
    fn click(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
        const self = context(data);
        const stage = self.stage orelse return;
        self.stage = null;
        c.gtk_widget_set_sensitive(self.button, 0);
        c.gtk_label_set_text(self.status, "Checking both outputs…");
        const value = @backingInt(stage);
        const sent = c.send(self.fd, &value, 1, c.MSG_NOSIGNAL);
        self.finished = stage == .restored and sent == 1;
        if (sent != 1 or self.finished) c.g_main_loop_quit(self.loop);
    }

    // zig-audit: acknowledge anyopaque
    // reason: The fd source is removed before the stack frame retires.
    fn receive(fd: c_int, _: c.GIOCondition, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = context(data);
        self.load(fd) catch {
            c.g_main_loop_quit(self.loop);
        };
        return 1;
    }

    fn load(self: *Viewer, fd: c_int) !void {
        var code: u8 = undefined;
        if (self.stage != null or c.recv(fd, &code, 1, 0) != 1) return error.TrialStream;
        const step = std.enums.fromInt(Trial.Step, code) orelse return error.TrialStep;
        inline for (Trial.widths, 0..) |width, index| {
            const count = width * Trial.height * 4;
            const pixels = try std.heap.c_allocator.alloc(u8, count);
            defer std.heap.c_allocator.free(pixels);
            if (c.recv(fd, pixels.ptr, count, c.MSG_WAITALL) != count) return error.TrialStream;
            const bytes = c.g_bytes_new(pixels.ptr, count) orelse return error.TrialPixels;
            defer c.g_bytes_unref(bytes);
            const texture = c.gdk_memory_texture_new(width, Trial.height, c.GDK_MEMORY_B8G8R8X8, bytes, width * 4) orelse return error.TrialTexture;
            defer c.g_object_unref(texture);
            // zig-audit: acknowledge ptr_cast
            // reason: GdkTexture implements GdkPaintable.
            c.gtk_picture_set_paintable(self.pictures[index], @ptrCast(texture));
        }
        const action: struct { [:0]const u8, [:0]const u8 } = switch (step) {
            .ready => .{ "1 / 8    Both test displays are locked. No typing is needed.", "Try an empty click" },
            .empty => .{ "2 / 8    An empty click was rejected. Both displays stayed locked.", "Try a wrong password" },
            .denied => .{ "3 / 8    PAM rejected the test password. Start a new attempt with A.", "Enter test letter A" },
            .partial => .{ "4 / 8    The private client holds A. Stop it in the middle of entry.", "Stop test client" },
            .black => .{ "5 / 8    Client stopped. Both outputs are black and input remains blocked.", "Recover lock client" },
            .recovered => .{ "6 / 8    Fresh client. Try B alone to check that the old A was discarded.", "Try B alone" },
            .suffix => .{ "7 / 8    B was rejected. Submit the complete synthetic password.", "Submit test password" },
            .restored => .{ "8 / 8    Passed. Both private desktops returned after fresh authentication.", "Finish trial" },
        };
        c.gtk_label_set_text(self.status, action[0].ptr);
        // zig-audit: acknowledge ptr_cast
        // reason: The action widget is created by gtk_button_new.
        c.gtk_button_set_label(@ptrCast(self.button), action[1].ptr);
        self.stage = step;
        c.gtk_widget_set_sensitive(self.button, 1);
    }
};

fn viewTrial(fd: c_int) !void {
    const loop = c.g_main_loop_new(null, 0) orelse return error.MainLoop;
    defer c.g_main_loop_unref(loop);
    // zig-audit: acknowledge ptr_cast
    // reason: gtk_window_new constructs a GtkWindow.
    const window: *c.GtkWindow = @ptrCast(c.gtk_window_new() orelse return error.Window);
    defer c.gtk_window_destroy(window);
    c.gtk_window_set_title(window, "Snowman   ·   Isolated lock trial");
    c.gtk_window_set_default_size(window, 1000, 520);
    const panel = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 16) orelse return error.Panel;
    // zig-audit: acknowledge ptr_cast
    // reason: gtk_box_new constructs a GtkBox.
    const column: *c.GtkBox = @ptrCast(panel);
    c.gtk_widget_set_margin_start(panel, 22);
    c.gtk_widget_set_margin_end(panel, 22);
    c.gtk_widget_set_margin_top(panel, 22);
    c.gtk_widget_set_margin_bottom(panel, 22);
    c.gtk_window_set_child(window, panel);
    const title = c.gtk_label_new("Snowman  /  Private lock trial") orelse return error.Title;
    c.gtk_widget_add_css_class(title, "title-1");
    c.gtk_box_append(column, title);
    c.gtk_box_append(column, c.gtk_label_new("Synthetic input only    ·    Your desktop stays unlocked    ·    Close this window to cancel"));
    const pair = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12) orelse return error.Pair;
    c.gtk_widget_set_vexpand(pair, 1);
    c.gtk_box_append(column, pair);
    const status = c.gtk_label_new("Waiting for the private displays…") orelse return error.Status;
    // zig-audit: acknowledge ptr_cast
    // reason: The text widget is a GtkLabel.
    c.gtk_label_set_wrap(@ptrCast(status), 1);
    const button = c.gtk_button_new_with_label("Preparing…") orelse return error.Action;
    c.gtk_widget_set_sensitive(button, 0);
    c.gtk_widget_set_focusable(button, 0);
    c.gtk_widget_add_css_class(button, "suggested-action");
    c.gtk_widget_add_css_class(button, "pill");
    c.gtk_widget_set_halign(button, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_size_request(button, 230, 44);
    c.gtk_box_append(column, status);
    c.gtk_box_append(column, button);
    // zig-audit: acknowledge ptr_cast
    // reason: The status widget is constructed by gtk_label_new.
    var viewer: Viewer = .{ .fd = fd, .loop = loop, .pictures = undefined, .status = @ptrCast(status), .button = button };
    for (&viewer.pictures) |*entry| {
        const picture = c.gtk_picture_new() orelse return error.Picture;
        c.gtk_widget_set_hexpand(picture, 1);
        c.gtk_widget_set_overflow(picture, c.GTK_OVERFLOW_HIDDEN);
        // zig-audit: acknowledge ptr_cast
        // reason: The two images belong to the horizontal GtkBox.
        c.gtk_box_append(@ptrCast(pair), picture);
        // zig-audit: acknowledge ptr_cast
        // reason: Every entry is a newly created GtkPicture.
        entry.* = @ptrCast(picture);
    }
    // zig-audit: acknowledge ptr_cast
    // reason: GTK erases the clicked signal signature.
    if (c.g_signal_connect_data(button, "clicked", @ptrCast(&Viewer.click), &viewer, null, 0) == 0) return error.Action;
    // zig-audit: acknowledge ptr_cast
    // reason: GTK erases the close-request signal signature.
    if (c.g_signal_connect_data(window, "close-request", @ptrCast(&Viewer.cancel), &viewer, null, 0) == 0) return error.Close;
    const source = c.g_unix_fd_add(fd, c.G_IO_IN | c.G_IO_HUP | c.G_IO_ERR, Viewer.receive, &viewer);
    if (source == 0) return error.Control;
    c.gtk_window_present(window);
    c.g_main_loop_run(loop);
    if (c.g_source_remove(source) == 0 or !viewer.finished) return error.TrialClosed;
}
