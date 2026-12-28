//! Actual GTK4 entry on the private toolkit display. Documents are synthetic.
const std = @import("std");
const c = @import("gtk_abi");

const Case = struct {
    text: [:0]const u8,
    cursor: c_int,
    anchor: c_int,
};

const State = struct {
    entry: *c.GtkEditable,
    window: *c.GtkWindow,
    loop: *c.GMainLoop,
    document: Case,
    failed: bool = false,

    // zig-audit: acknowledge anyopaque
    // reason: GLib callbacks borrow this exact stack-owned state.
    fn context(data: ?*anyopaque) *State {
        // zig-audit: acknowledge ptr_cast
        // reason: Only State is registered as callback context.
        // zig-audit: acknowledge align_cast
        // reason: GLib preserves the original context alignment.
        return @ptrCast(@alignCast(data.?));
    }

    fn fail(self: *State) void {
        self.failed = true;
        c.g_main_loop_quit(self.loop);
    }

    fn snapshot(self: *State, event: []const u8) !void {
        var cursor: c_int = 0;
        var anchor: c_int = 0;
        c.g_object_get(self.entry, "cursor-position", &cursor, "selection-bound", &anchor, @as(?*const u8, null));
        var bounds: [2]c_int = undefined;
        const selected = c.gtk_editable_get_selection_bounds(self.entry, &bounds[0], &bounds[1]) != 0;
        const raw = c.gtk_editable_get_text(self.entry) orelse return error.Text;
        try emit(.{ .event = event, .text = std.mem.span(raw), .cursor = cursor, .anchor = anchor, .selection = if (selected) bounds[0..] else bounds[0..0] });
    }

    // zig-audit: acknowledge anyopaque
    // reason: The idle callback borrows the active editor state.
    fn prepare(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = context(data);
        c.gtk_editable_select_region(self.entry, self.document.anchor, self.document.cursor);
        self.snapshot("prepared") catch self.fail();
        return 0;
    }

    // zig-audit: acknowledge anyopaque
    // reason: The idle callback borrows the active editor state.
    fn observe(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = context(data);
        self.snapshot("observed") catch self.fail();
        return 0;
    }

    // zig-audit: acknowledge anyopaque
    // reason: GTK's changed signal uses this editor's stable context.
    fn changed(_: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
        const self = context(data);
        self.snapshot("changed") catch self.fail();
    }

    // zig-audit: acknowledge anyopaque
    // reason: GTK's preedit signal uses this editor's stable context.
    fn preeditChanged(_: *c.GtkText, value: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
        emit(.{ .event = "preedit_changed", .value = std.mem.span(value) }) catch context(data).fail();
    }

    // zig-audit: acknowledge anyopaque
    // reason: The stdin watch borrows the active editor state.
    fn command(_: c_int, _: c.GIOCondition, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = context(data);
        var line: [*c]u8 = null;
        var capacity: usize = 0;
        defer c.free(line);
        const len = c.getline(&line, &capacity, c.stdin);
        const command_text = if (len < 0) "" else std.mem.trim(u8, line[0..@intCast(len)], &std.ascii.whitespace);
        if (std.mem.eql(u8, command_text, "observe")) {
            const display = c.gdk_display_get_default() orelse {
                self.fail();
                return 0;
            };
            c.gdk_display_sync(display);
            if (c.g_idle_add(observe, self) == 0) self.fail();
            return 1;
        }
        if (command_text.len == 0 or std.mem.eql(u8, command_text, "quit")) {
            c.g_main_loop_quit(self.loop);
            return 0;
        }
        self.fail();
        return 0;
    }
};

// zig-audit: acknowledge anytype
// reason: The two fixed JSONL event shapes share one exact output path.
fn emit(value: anytype) !void {
    const allocator = std.heap.c_allocator;
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(bytes);
    if (c.fwrite(bytes.ptr, 1, bytes.len, c.stdout) != bytes.len or c.fputc('\n', c.stdout) < 0 or c.fflush(c.stdout) != 0) return error.Output;
}

/// Keep the JSON argv and JSONL event contract of the editor fixture.
pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    defer args.deinit();
    if (args.next() == null) return error.Arguments;
    const input = args.next() orelse return error.Arguments;
    if (args.next() != null) return error.Arguments;
    const parsed = try std.json.parseFromSlice(Case, init.gpa, input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    defer parsed.deinit();
    if (c.gtk_init_check() == 0) return error.GtkInit;
    const settings = c.gtk_settings_get_default() orelse return error.Settings;
    c.g_object_set(settings, "gtk-cursor-blink", @as(c_int, 0), "gtk-enable-animations", @as(c_int, 0), "gtk-entry-select-on-focus", @as(c_int, 0), @as(?*const u8, null));
    const window_widget = c.gtk_window_new() orelse return error.Window;
    // zig-audit: acknowledge ptr_cast
    // reason: gtk_window_new constructs GtkWindow.
    const window: *c.GtkWindow = @ptrCast(window_widget);
    defer c.gtk_window_destroy(window);
    c.gtk_window_set_title(window, "ime-deletion-editor");
    c.gtk_window_set_default_size(window, 640, 240);
    const widget = c.gtk_entry_new() orelse return error.Entry;
    // zig-audit: acknowledge ptr_cast
    // reason: GtkEntry implements GtkEditable.
    const entry: *c.GtkEditable = @ptrCast(widget);
    c.gtk_editable_set_text(entry, parsed.value.text.ptr);
    c.gtk_window_set_child(window, widget);
    const loop = c.g_main_loop_new(null, 0) orelse return error.MainLoop;
    defer c.g_main_loop_unref(loop);
    var state = State{ .entry = entry, .window = window, .loop = loop, .document = parsed.value };
    const delegate = c.gtk_editable_get_delegate(entry) orelse return error.Delegate;
    // zig-audit: acknowledge ptr_cast
    // reason: Check the GtkEntry delegate's actual runtime GType.
    // zig-audit: acknowledge align_cast
    // reason: GTK owns the aligned GTypeInstance.
    if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(delegate)), c.gtk_text_get_type()) == 0) return error.Delegate;
    // zig-audit: acknowledge ptr_cast
    // reason: The changed callback has the signal's documented C ABI.
    if (c.g_signal_connect_data(entry, "changed", @ptrCast(&State.changed), &state, null, 0) == 0) return error.ChangedSignal;
    // zig-audit: acknowledge ptr_cast
    // reason: The preedit callback has the GtkText signal's documented C ABI.
    if (c.g_signal_connect_data(delegate, "preedit-changed", @ptrCast(&State.preeditChanged), &state, null, 0) == 0) return error.PreeditSignal;
    c.gtk_window_present(window);
    if (c.gtk_widget_grab_focus(widget) == 0) return error.Focus;
    if (c.g_idle_add(State.prepare, &state) == 0) return error.Prepare;
    if (c.g_unix_fd_add(0, c.G_IO_IN, State.command, &state) == 0) return error.Control;
    c.g_main_loop_run(loop);
    if (state.failed) return error.Editor;
}
