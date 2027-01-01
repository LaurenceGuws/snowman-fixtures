const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const diagnostics = b.dependency("debug_mod", .{ .target = target, .optimize = optimize }).module("debug");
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
    module.addImport("debug", diagnostics);
    module.addImport("x11_abi", abi.createModule());
    for (libraries) |library| module.linkSystemLibrary(library, .{});
    const actor = b.addExecutable(.{ .name = "snowman-fixture-x11", .root_module = module });
    b.installArtifact(actor);

    // Qt's platform interface is C++; only the explicit native XCB oracle
    // needs the system toolkit and C++ compiler.
    const qt = b.addSystemCommand(&.{ "bash", "-c", "set -e; c++ -std=c++17 -fPIC -pie $(pkg-config --cflags Qt6Gui xcb) \"$1\" -o \"$2\" $(pkg-config --libs Qt6Gui xcb)", "compile-qt-dpi" });
    qt.addFileArg(b.path("src/x11/dpi-qt.cpp"));
    const install_qt = b.addInstallFileWithDir(qt.addOutputFileArg("snowman-fixture-qt"), .bin, "snowman-fixture-qt");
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

    const vulkan_abi = b.addTranslateC(.{
        .root_source_file = b.path("src/vulkan/abi.h"),
        .target = target,
        .optimize = optimize,
    });
    const vulkan = b.createModule(.{
        .root_source_file = b.path("src/vulkan/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "wayland-client", "vulkan" }) |library| {
        vulkan_abi.linkSystemLibrary(library, .{});
        vulkan.linkSystemLibrary(library, .{});
    }
    for ([_][]const u8{ "xdg-shell", "wlr-layer-shell-unstable-v1", "presentation-time" }, [_][]const u8{ "xdg-shell", "layer-shell", "presentation-time-client" }) |protocol, stem| {
        const xml = b.path(b.fmt("src/vulkan/protocols/{s}.xml", .{protocol}));
        const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        header.addFileArg(xml);
        const declarations = header.addOutputFileArg(b.fmt("{s}.h", .{stem}));
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(xml);
        vulkan_abi.addIncludePath(declarations.dirname());
        vulkan.addIncludePath(declarations.dirname());
        vulkan.addCSourceFile(.{ .file = code.addOutputFileArg(b.fmt("{s}.c", .{stem})), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    }
    vulkan.addImport("vulkan_abi", vulkan_abi.createModule());
    const vulkan_exe = b.addExecutable(.{ .name = "snowman-fixture-vulkan", .root_module = vulkan, .use_llvm = true });
    b.step("vulkan", "Build the independent Vulkan fixture").dependOn(&b.addInstallArtifact(vulkan_exe, .{}).step);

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

    // Only these public generated protocols are consumed by the native
    // desktop and bounded rendering actors. Reuse the pinned package's
    // official XMLs and the fixture repository's existing licensed XMLs.
    const wayland = b.dependency("wayland", .{ .target = target, .optimize = optimize });
    const official = wayland.namedLazyPath("wayland-protocols");
    const bindings = @import("wayland").addProtocols(b, wayland, .{
        .target = target,
        .optimize = optimize,
        .extra = &.{
            official.path(b, "stable/viewporter/viewporter.xml"),
            official.path(b, "stable/presentation-time/presentation-time.xml"),
            official.path(b, "staging/cursor-shape/cursor-shape-v1.xml"),
            official.path(b, "stable/tablet/tablet-v2.xml"),
            official.path(b, "staging/commit-timing/commit-timing-v1.xml"),
            official.path(b, "staging/fifo/fifo-v1.xml"),
            official.path(b, "staging/content-type/content-type-v1.xml"),
            official.path(b, "staging/xdg-toplevel-tag/xdg-toplevel-tag-v1.xml"),
            official.path(b, "staging/xdg-dialog/xdg-dialog-v1.xml"),
            official.path(b, "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml"),
            official.path(b, "unstable/xdg-foreign/xdg-foreign-unstable-v2.xml"),
            official.path(b, "unstable/idle-inhibit/idle-inhibit-unstable-v1.xml"),
            official.path(b, "staging/ext-idle-notify/ext-idle-notify-v1.xml"),
            b.path("src/vulkan/protocols/wlr-layer-shell-unstable-v1.xml"),
            b.path("src/ime/protocols/virtual-keyboard-unstable-v1.xml"),
            b.path("src/wayland/protocols/wlr-virtual-pointer-unstable-v1.xml"),
        },
    });
    const present = @import("wayland").addPresent(b, wayland, bindings);
    const x86_64_linux = target.result.cpu.arch == .x86_64 and target.result.os.tag == .linux;
    const llvm: ?bool = b.option(bool, "test-llvm", "Use LLVM for native Wayland fixture and tests") orelse (if (x86_64_linux) false else null);
    const imports = [_]std.Build.Module.Import{
        .{ .name = "debug", .module = diagnostics },
        .{ .name = "wayland-client", .module = wayland.module("client") },
        .{ .name = "wayland-protocols", .module = bindings },
        .{ .name = "wayland-present", .module = present },
    };
    const wayland_actor = b.addExecutable(.{
        .name = "snowman-fixture-wayland",
        .use_llvm = llvm,
        .use_lld = llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wayland/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &imports,
        }),
    });
    b.step("wayland", "Build the native Wayland fixture").dependOn(&b.addInstallArtifact(wayland_actor, .{}).step);
    const wayland_actor_tests = b.addTest(.{
        .name = "snow-desktop-client-tests",
        .use_llvm = llvm,
        .use_lld = llvm,
        .root_module = wayland_actor.root_module,
    });
    const wayland_tests = b.step("test:wayland", "Run offline Wayland desktop and performance actor tests");
    wayland_tests.dependOn(&b.addRunArtifact(wayland_actor_tests).step);
    const tests = b.step("test", "Run all offline fixture tests without a display");
    tests.dependOn(wayland_tests);
    const image_tests = b.addTest(.{
        .name = "vulkan-image-tests",
        .use_llvm = llvm,
        .use_lld = llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/vulkan/image.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.dependOn(&b.addRunArtifact(image_tests).step);

    const check = b.step("check", "Compile X11 and Wayland actors, run offline tests, audit and check formatting");
    check.dependOn(&actor.step);
    check.dependOn(&wayland_actor.step);
    check.dependOn(tests);
    check.dependOn(&b.addSystemCommand(&.{ "zig-audit", "check" }).step);
    check.dependOn(&b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src") },
        .check = true,
    }).step);

    // The standalone locker source belongs to Wayspot. Build its exact
    // reviewed checkout only for the separately requested synthetic witnesses.
    const witnesses = b.step("lock-witnesses", "Stage synthetic lock and window witnesses from the pinned standalone locker");
    witnesses.dependOn(lock);
    const locker_source = b.option([]const u8, "locker-source", "Absolute path to a Wayspot checkout with the pinned clean locker and view trees");
    if (locker_source == null or !std.fs.path.isAbsolute(locker_source.?)) {
        witnesses.dependOn(&b.addFail("lock-witnesses requires an absolute -Dlocker-source path to the pinned Wayspot checkout").step);
        return;
    }
    const policy_module = b.createModule(.{
        .root_source_file = b.path("src/lock/pam.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    policy_module.linkSystemLibrary("pam", .{});
    const policy_library = b.addLibrary(.{
        .name = "snowman-pam-fixture",
        .linkage = .dynamic,
        .root_module = policy_module,
        .use_llvm = llvm,
        .use_lld = llvm,
    });
    const policy = b.addSystemCommand(&.{
        "sh",          "-ec",
        \\module=$(realpath "$1")
        \\printf 'auth required %s\naccount required %s\n' "$module" "$module" > "$2"
        ,
        "lock-policy",
    });
    policy.addFileArg(policy_library.getEmittedBin());
    const fixture_policy = policy.addOutputFileArg("snowman-lock");

    const compile_locker = b.addSystemCommand(&.{
        "sh",                                       "-ec",
        \\owner=$(realpath "$1")
        \\test "$(git -C "$owner" rev-parse --show-toplevel)" = "$owner"
        \\if test "$(git -C "$owner" rev-parse --verify HEAD:locker 2>/dev/null || :)" != "$2" ||
        \\   test "$(git -C "$owner" rev-parse --verify HEAD:view 2>/dev/null || :)" != "$3" ||
        \\   test -n "$(git -C "$owner" status --porcelain --untracked-files=all -- locker view)"; then
        \\    echo 'lock-witnesses: exact clean locker and view owner trees required' >&2
        \\    exit 1
        \\fi
        \\cd "$owner/locker"
        \\exec "$4" build "-Dtest-llvm=$5" "-Dfixture-policy=$6" --prefix "$7" fixtures
        ,
        "compile-pinned-locker",                    locker_source.?,
        "1c1e208d7c7c996afff83276f250a18d5a1c5510", "2a3bd3993a42ef9b5949300c356763c339718260",
        b.graph.zig_exe,                            if (llvm orelse true) "true" else "false",
    });
    compile_locker.addFileArg(fixture_policy);
    const locker_stage = compile_locker.addOutputDirectoryArg("locker-fixtures");
    // Revalidate commit/clean source even when the nested native build is hot.
    compile_locker.has_side_effects = true;
    for ([_][]const u8{ "snowman-lock-preview", "snowman-lock-pam-fixture", "snowman-pam-window-fixture" }) |name|
        witnesses.dependOn(&b.addInstallFileWithDir(locker_stage.path(b, b.fmt("bin/{s}", .{name})), .bin, name).step);
}
