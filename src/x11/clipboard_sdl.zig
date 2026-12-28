//! SDL's actual X11 MIME cache and clipboard text path, in the private lab.
const std = @import("std");
const c = @import("x11_abi");
const linux = std.os.linux;
const fixture = @import("clipboard_bytes.zig");

var focused_updates: i64 = 0;
fn record(event: []const u8, values: [4]i64) !void {
    try @import("actor.zig").receipt(event, values, .{});
}

fn repaint(renderer: *c.SDL_Renderer) !void {
    if (!c.SDL_SetRenderDrawColor(renderer, 0, 255, 0, 255) or
        !c.SDL_RenderClear(renderer) or !c.SDL_RenderPresent(renderer))
        return error.Render;
}

fn pump(
    renderer: *c.SDL_Renderer,
    window: *c.SDL_Window,
) !void {
    for (0..4096) |_| {
        var event: c.SDL_Event = undefined;
        if (!c.SDL_PollEvent(&event)) return;
        switch (event.type) {
            c.SDL_EVENT_CLIPBOARD_UPDATE => {
                if (c.SDL_GetWindowFlags(window) & c.SDL_WINDOW_INPUT_FOCUS != 0 and event.clipboard.num_mime_types > 0)
                    focused_updates += 1;
            },
            c.SDL_EVENT_WINDOW_EXPOSED, c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED => try repaint(
                renderer,
            ),
            c.SDL_EVENT_QUIT, c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => return error.UnrequestedExit,
            else => {},
        }
    }
    return error.EventLimit;
}

/// Run SDL's actual X11 event and text APIs after the ordinary actor admits the namespace.
pub fn run(init: std.process.Init) !void {
    if (init.environ_map.get("SDL_VIDEO_DRIVER") == null) return error.X11Required;
    if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return error.SdlInit;
    defer c.SDL_Quit();
    const driver = c.SDL_GetCurrentVideoDriver() orelse return error.SdlDriver;
    if (!std.mem.eql(u8, std.mem.span(driver), "x11")) return error.X11Required;
    const window = c.SDL_CreateWindow("green", 640, 480, c.SDL_WINDOW_RESIZABLE) orelse
        return error.Window;
    defer c.SDL_DestroyWindow(window);
    const renderer = c.SDL_CreateRenderer(window, "software") orelse return error.Renderer;
    defer c.SDL_DestroyRenderer(renderer);
    try repaint(renderer);
    const properties = c.SDL_GetWindowProperties(window);
    const raw_display = c.SDL_GetPointerProperty(
        properties,
        c.SDL_PROP_WINDOW_X11_DISPLAY_POINTER,
        null,
    ) orelse return error.X11Display;
    // zig-audit: acknowledge ptr_cast
    // reason: SDL's X11 display property is a borrowed Xlib Display pointer.
    const display: *c.Display = @ptrCast(raw_display);
    const clipboard = c.XInternAtom(display, "CLIPBOARD", c.False);
    try record("x11_clip_ready", .{ c.SDL_GetVersion(), 0, 0, 0 });

    var command: [64]u8 = undefined;
    var used: usize = 0;
    while (true) {
        try pump(renderer, window);
        var fds = [_]linux.pollfd{.{
            .fd = 0,
            .events = linux.POLL.IN | linux.POLL.HUP,
        }};
        switch (linux.errno(linux.poll(&fds, fds.len, 10))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.Poll,
        }
        if (fds[0].revents & (linux.POLL.IN | linux.POLL.HUP) == 0) continue;
        var byte: [1]u8 = undefined;
        const n = linux.read(0, &byte, 1);
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) return error.UnrequestedExit,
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
        if (std.mem.eql(u8, input, "exit")) return;
        if (std.mem.eql(u8, input, "own")) {
            if (!c.SDL_SetClipboardText(fixture.x11_owned)) return error.ClipboardOwn;
            if (c.XSync(display, c.False) == 0) return error.X11Sync;
            const focused = c.SDL_GetWindowFlags(window) & c.SDL_WINDOW_INPUT_FOCUS != 0;
            const owner: i64 = @intCast(c.XGetSelectionOwner(display, clipboard));
            try record(
                "x11_clip_owned",
                .{ 0, fixture.x11_owned.len, @intFromBool(focused), owner },
            );
            continue;
        }

        // The roundtrip before pumping makes pending XFixes notifications
        // available. The one after pumping orders SDL's TARGETS requests
        // before the independent requestor's subsequent roundtrip.
        if (c.XSync(display, c.False) == 0) return error.X11Sync;
        try pump(renderer, window);
        if (c.XSync(display, c.False) == 0) return error.X11Sync;
        var count: usize = 0;
        const types = c.SDL_GetClipboardMimeTypes(&count);
        // zig-audit: acknowledge ptr_cast
        // reason: SDL owns this allocation as one MIME list, freed through its void pointer API.
        defer c.SDL_free(@ptrCast(types));
        if (count > 64 or (count != 0 and types == null)) return error.MimeLimit;
        const focused = c.SDL_GetWindowFlags(window) & c.SDL_WINDOW_INPUT_FOCUS != 0;
        const owner: i64 = @intCast(c.XGetSelectionOwner(display, clipboard));
        if (std.mem.eql(u8, input, "barrier")) {
            try record(
                "x11_clip_barrier",
                .{ @intCast(count), focused_updates, @intFromBool(focused), owner },
            );
        } else if (std.mem.startsWith(u8, input, "paste-")) {
            const text = c.SDL_GetClipboardText() orelse return error.ClipboardRead;
            defer c.SDL_free(text);
            const size = for (0..fixture.max_bytes + 1) |index| {
                if (text[index] == 0) break index;
            } else return error.ClipboardLimit;
            const expected = input["paste-".len..];
            const bytes = text[0..size];
            const valid = if (std.mem.eql(u8, expected, "empty")) size == 0 else if (std.mem.eql(u8, expected, "first")) std.mem.eql(u8, bytes, fixture.first) else if (std.mem.eql(u8, expected, "second")) std.mem.eql(u8, bytes, fixture.second) else if (std.mem.eql(u8, expected, "replacement")) std.mem.eql(u8, bytes, fixture.replacement) else if (std.mem.eql(u8, expected, "old-or-empty")) size == 0 or std.mem.eql(u8, bytes, fixture.second) else if (std.mem.eql(u8, expected, "owned")) std.mem.eql(u8, bytes, fixture.x11_owned) else return error.UnknownCommand;
            if (!valid) return error.ClipboardBytes;
            try record(
                "x11_clip_paste",
                .{ @intCast(count), @intCast(size), @intFromBool(focused), owner },
            );
        } else return error.UnknownCommand;
    }
}
