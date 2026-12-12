const std = @import("std");
const Scanner = @import("wayland").Scanner;

const Translator = @import("translate_c").Translator;
const Module = @import("src/Module.zig").Module;

pub fn build(b: *std.Build) void {
    const prod = b.option(bool, "prod", "Production build") orelse false;
    const target = if (prod) b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .cpu_model = .baseline }) else b.standardTargetOptions(.{});
    const optimize = if (prod) .safe else b.standardOptimizeOption(.{});

    const translate_c = b.dependency("translate_c", .{});
    const c: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
        .link_system_libs = &.{.{ .name = "fontconfig" }},
    });

    const modules = b.option([]const u8, "modules", "Comma separated modules to compile");

    const options = b.addOptions();
    inline for (comptime std.enums.values(Module)) |m| {
        options.addOption(bool, @tagName(m), enabled(modules, m));
    }

    // Wayland
    const wayland_protocols = b.dependency("wayland_protocols", .{});
    const wlr_protocols = b.dependency("wlr_protocols", .{});

    const scanner = Scanner.create(b, .{ .wayland_protocols = wayland_protocols.path("") });
    const wayland = b.createModule(.{ .root_source_file = scanner.result });

    scanner.addSystemProtocol("stable/xdg-shell/xdg-shell.xml");
    scanner.addSystemProtocol("stable/viewporter/viewporter.xml");
    scanner.addSystemProtocol("staging/fractional-scale/fractional-scale-v1.xml");
    scanner.addSystemProtocol("stable/tablet/tablet-v2.xml");
    scanner.addSystemProtocol("staging/cursor-shape/cursor-shape-v1.xml");
    scanner.addCustomProtocol(wlr_protocols.path("unstable/wlr-layer-shell-unstable-v1.xml"));

    scanner.generate("wl_compositor", 4);
    scanner.generate("wl_output", 1);
    scanner.generate("wl_shm", 1);
    scanner.generate("xdg_wm_base", 3);
    scanner.generate("zwlr_layer_shell_v1", 1);
    scanner.generate("wp_viewporter", 1);
    scanner.generate("wp_fractional_scale_manager_v1", 1);
    scanner.generate("wl_seat", 1);
    scanner.generate("wp_cursor_shape_manager_v1", 1);

    if (enabled(modules, .window_title)) {
        scanner.addCustomProtocol(wlr_protocols.path("unstable/wlr-foreign-toplevel-management-unstable-v1.xml"));
        scanner.generate("zwlr_foreign_toplevel_manager_v1", 1);
    }
    if (enabled(modules, .workspaces)) {
        scanner.addSystemProtocol("staging/ext-workspace/ext-workspace-v1.xml");
        scanner.generate("ext_workspace_manager_v1", 1);
    }
    if (enabled(modules, .notifications)) {
        scanner.addSystemProtocol("staging/xdg-activation/xdg-activation-v1.xml");
        scanner.generate("xdg_activation_v1", 1);
    }

    // Nerd symbols used
    const glyphs: []const []const u8 = &.{
        // system
        "fa-microchip",
        "fa-memory",
        "fa-thermometer_half",
        "fa-arrow_down",
        "fa-arrow_up",
        // battery
        "md-battery_alert_variant_outline",
        "md-battery_20",
        "md-battery_40",
        "md-battery_60",
        "md-battery_80",
        "md-battery",
        "md-battery_charging",
        "md-cellphone",
        "md-google_controller",
        "md-headphones",
        "md-headset",
        "md-keyboard",
        "md-mouse",
        "md-pen",
        "md-speaker",
        "md-tablet",
        // audio
        "md-volume_off",
        "md-volume_low",
        "md-volume_medium",
        "md-volume_high",
        "md-microphone_off",
        "md-microphone",
        // notifications
        "md-bell",
        // tray
        "md-duck",
        "md-check",
        "md-chevron_right",
        "md-chevron_down",
    };
    const symbols = if (enabled(modules, .system) or enabled(modules, .battery) or enabled(modules, .audio) or enabled(modules, .notifications) or enabled(modules, .tray)) b.lazyDependency("zig_nerd_symbols", .{ .glyphs = glyphs }) else null;

    // Dependencies
    const z2d = b.dependency("z2d", .{
        .target = target,
        .optimize = optimize,
    }).module("z2d");

    const known_folders = b.dependency("known_folders", .{
        .target = target,
        .optimize = optimize,
    }).module("known-folders");

    const zeit = if (enabled(modules, .time)) b.lazyDependency("zeit", .{
        .target = target,
        .optimize = optimize,
    }) else null;

    const goose = if (enabled(modules, .battery) or enabled(modules, .notifications) or enabled(modules, .tray)) b.lazyDependency("goose", .{
        .target = target,
        .optimize = optimize,
    }) else null;

    const pulseaudio = if (enabled(modules, .audio)) b.lazyDependency("pulseaudio", .{
        .target = target,
        .optimize = optimize,
    }) else null;

    const zigimg = if (enabled(modules, .notifications) or enabled(modules, .tray)) b.lazyDependency("zigimg", .{
        .target = target,
        .optimize = optimize,
        .default_disable_formats = true,
        .png = true,
        .jpeg = true,
    }) else null;

    const exe = b.addExecutable(.{
        .name = "quackshell",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addImport("c", c.mod);
    if (symbols) |dep| exe.root_module.addImport("nerd_symbols", dep.module("nerd_symbols"));

    exe.root_module.addImport("wayland", wayland);
    exe.root_module.addImport("z2d", z2d);
    exe.root_module.addImport("known_folders", known_folders);
    if (zeit) |dep| exe.root_module.addImport("zeit", dep.module("zeit"));
    if (goose) |dep| exe.root_module.addImport("goose", dep.module("goose"));
    if (pulseaudio) |dep| exe.root_module.addImport("pulseaudio", dep.module("pulseaudio"));
    if (zigimg) |dep| exe.root_module.addImport("zigimg", dep.module("zigimg"));

    exe.root_module.addOptions("build_options", options);
    exe.root_module.linkSystemLibrary("wayland-client", .{});
    b.installArtifact(exe);

    if (prod) {
        const name = "quackshell-" ++ @import("build.zig.zon").version ++ "-x86_64.tar.xz";
        const files = b.addWriteFiles();
        _ = files.addCopyFile(exe.getEmittedBin(), "quackshell");

        const tar = b.addSystemCommand(&.{ "tar", "-cJf" });
        const archive = tar.addOutputFileArg(name);
        tar.addArg("-C");
        tar.addDirectoryArg(files.getDirectory());
        tar.addArgs(&.{"quackshell"});
        b.getInstallStep().dependOn(&b.addInstallFile(archive, name).step);
    }

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
}

fn enabled(modules: ?[]const u8, m: Module) bool {
    const list = modules orelse return true;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |name| {
        if (std.mem.eql(u8, name, @tagName(m))) return true;
    }
    return false;
}
