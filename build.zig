const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const libraries = [_][]const u8{ "SDL3", "X11", "Xi", "Xrandr", "Xfixes", "Xcursor" };
    const abi = b.addTranslateC(.{
        .root_source_file = b.path("src/x11/abi.h"),
        .target = target,
        .optimize = optimize,
    });
    for (libraries) |library| abi.linkSystemLibrary(library, .{});
    const module = b.createModule(.{
        .root_source_file = b.path("src/x11/actor.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("x11_abi", abi.createModule());
    for (libraries) |library| module.linkSystemLibrary(library, .{});
    const actor = b.addExecutable(.{ .name = "snow-x11-actor", .root_module = module });
    b.installArtifact(actor);

    // Qt's platform interface is C++; only the explicit native XCB oracle
    // needs the system toolkit and C++ compiler.
    const qt = b.addSystemCommand(&.{ "bash", "-c", "set -e; c++ -std=c++17 -fPIC -pie $(pkg-config --cflags Qt6Gui xcb) \"$1\" -o \"$2\" $(pkg-config --libs Qt6Gui xcb)", "compile-qt-dpi" });
    qt.addFileArg(b.path("src/x11/dpi-qt.cpp"));
    const install_qt = b.addInstallFileWithDir(qt.addOutputFileArg("snow-x11-dpi-qt"), .bin, "snow-x11-dpi-qt");
    b.step("qt", "Build the independent Qt/XCB DPI witness").dependOn(&install_qt.step);

    const ime = b.step("ime", "Build independent GTK fixture and libwayland IME provider");
    const provider_abi = b.addTranslateC(.{
        .root_source_file = b.path("src/ime/provider-abi.h"),
        .target = target,
        .optimize = optimize,
    });
    const provider = b.createModule(.{
        .root_source_file = b.path("src/ime/provider.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "wayland-client", "xkbcommon" }) |library| provider_abi.linkSystemLibrary(library, .{});
    for ([_][]const u8{ "input-method-unstable-v2", "virtual-keyboard-unstable-v1" }) |protocol| {
        const xml = b.path(b.fmt("src/ime/protocols/{s}.xml", .{protocol}));
        const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        header.addFileArg(xml);
        const declarations = header.addOutputFileArg(b.fmt("{s}-client.h", .{protocol}));
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(xml);
        provider_abi.addIncludePath(declarations.dirname());
        provider.addIncludePath(declarations.dirname());
        provider.addCSourceFile(.{ .file = code.addOutputFileArg(b.fmt("{s}-client.c", .{protocol})), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    }
    provider.addImport("provider_abi", provider_abi.createModule());
    const provider_exe = b.addExecutable(.{ .name = "snowman-ime-provider", .root_module = provider, .use_llvm = true });
    ime.dependOn(&b.addInstallArtifact(provider_exe, .{}).step);

    const gtk_abi = b.addTranslateC(.{
        .root_source_file = b.path("src/gtk/abi.h"),
        .target = target,
        .optimize = optimize,
    });
    gtk_abi.linkSystemLibrary("gtk4", .{});
    const gtk = b.createModule(.{
        .root_source_file = b.path("src/gtk/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    gtk.addImport("gtk_abi", gtk_abi.createModule());
    const gtk_exe = b.addExecutable(.{ .name = "snowman-fixture-gtk", .root_module = gtk });
    const gtk_install = b.addInstallArtifact(gtk_exe, .{});
    b.step("gtk", "Build the independent GTK fixture").dependOn(&gtk_install.step);
    ime.dependOn(&gtk_install.step);

    const vulkan = b.step("vulkan", "Build the independent Vulkan WSI and image producer actors");
    const image_abi = b.addTranslateC(.{
        .root_source_file = b.path("src/vulkan/image-abi.h"),
        .target = target,
        .optimize = optimize,
    });
    image_abi.linkSystemLibrary("vulkan", .{});
    const image = b.createModule(.{
        .root_source_file = b.path("src/vulkan/image.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    image.addImport("vulkan_abi", image_abi.createModule());
    image.linkSystemLibrary("vulkan", .{});
    const image_exe = b.addExecutable(.{ .name = "snow-wire-vulkan-image", .root_module = image, .use_llvm = true });
    vulkan.dependOn(&b.addInstallArtifact(image_exe, .{}).step);

    const wsi_abi = b.addTranslateC(.{
        .root_source_file = b.path("src/vulkan/wsi-abi.h"),
        .target = target,
        .optimize = optimize,
    });
    const wsi = b.createModule(.{
        .root_source_file = b.path("src/vulkan/wsi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "wayland-client", "vulkan" }) |library| {
        wsi_abi.linkSystemLibrary(library, .{});
        wsi.linkSystemLibrary(library, .{});
    }
    for ([_][]const u8{ "xdg-shell", "wlr-layer-shell-unstable-v1", "presentation-time" }, [_][]const u8{ "xdg-shell", "layer-shell", "presentation-time-client" }) |protocol, stem| {
        const xml = b.path(b.fmt("src/vulkan/protocols/{s}.xml", .{protocol}));
        const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        header.addFileArg(xml);
        const declarations = header.addOutputFileArg(b.fmt("{s}.h", .{stem}));
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(xml);
        wsi_abi.addIncludePath(declarations.dirname());
        wsi.addIncludePath(declarations.dirname());
        wsi.addCSourceFile(.{ .file = code.addOutputFileArg(b.fmt("{s}.c", .{stem})), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    }
    wsi.addImport("wsi_abi", wsi_abi.createModule());
    const wsi_exe = b.addExecutable(.{ .name = "snowman-desktop-wsi", .root_module = wsi, .use_llvm = true });
    vulkan.dependOn(&b.addInstallArtifact(wsi_exe, .{}).step);

    const lock = b.step("lock", "Build the independent libwayland lock admission actor");
    const lock_abi = b.addTranslateC(.{
        .root_source_file = b.path("src/lock/admission-abi.h"),
        .target = target,
        .optimize = optimize,
    });
    lock_abi.linkSystemLibrary("wayland-client", .{});
    const admission = b.createModule(.{
        .root_source_file = b.path("src/lock/admission.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const lock_xml = b.path("src/lock/protocols/ext-session-lock-v1.xml");
    const lock_header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
    lock_header.addFileArg(lock_xml);
    const lock_declarations = lock_header.addOutputFileArg("ext-session-lock-v1-client.h");
    const lock_code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
    lock_code.addFileArg(lock_xml);
    lock_abi.addIncludePath(lock_declarations.dirname());
    admission.addIncludePath(lock_declarations.dirname());
    admission.addCSourceFile(.{
        .file = lock_code.addOutputFileArg("ext-session-lock-v1-client.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    admission.addImport("lock_admission_abi", lock_abi.createModule());
    admission.linkSystemLibrary("wayland-client", .{});
    const lock_exe = b.addExecutable(.{
        .name = "snowman-locker-probe",
        .root_module = admission,
        .use_llvm = true,
    });
    lock.dependOn(&b.addInstallArtifact(lock_exe, .{}).step);
}
