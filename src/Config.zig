const std = @import("std");

const z2d = @import("z2d");

const Config = @This();
pub const Module = @import("Module.zig").Module;

style: Style = .islands,

background: z2d.pixel.ARGB = .{ .a = 255, .r = 0, .g = 0, .b = 255 },
position: Position = .top,
gaps: Gaps = .{},
spacing: f64 = 5,
rounding: u32 = 6,

font: []const u8 = "monospace",
font_size: f64 = 16,
foreground: z2d.pixel.ARGB = .{ .a = 255, .r = 255, .g = 255, .b = 255 },
padding: f64 = 10,

left: []const Module = &.{.window_title},
center: []const Module = &.{.time},
right: []const Module = &.{ .system, .battery },
groups: []const []const Module = &.{},

time: Time = .{},
window_title: WindowTitle = .{},
workspaces: Workspaces = .{},
system: System = .{},
battery: Battery = .{},
audio: Audio = .{},
notifications: Notifications = .{},

pub fn validate(config: Config) !void {
    var ok = true;
    if (config.font_size <= 0) {
        std.log.err("font_size must be greater than 0", .{});
        ok = false;
    }
    if (config.window_title.font_size orelse 1 <= 0) {
        std.log.err("window_title.font_size must be greater than 0", .{});
        ok = false;
    }
    if (config.system.interval == 0) {
        std.log.err("system.interval must be greater than 0", .{});
        ok = false;
    }

    var used: std.EnumSet(Module) = .empty;
    for ([_][]const Module{ config.left, config.center, config.right }) |zone| {
        for (zone) |m| {
            if (used.contains(m)) {
                std.log.err("module {t} is used more than once", .{m});
                ok = false;
            }
            used.insert(m);
        }
    }

    var grouped: std.EnumSet(Module) = .empty;
    for (config.groups, 1..) |group, i| {
        for (group) |m| {
            if (grouped.contains(m)) {
                std.log.err("module {t} appears more than once in groups", .{m});
                ok = false;
            }
            grouped.insert(m);
        }
        if (!adjacent(config, group)) {
            std.log.err("the modules of group {d} must be next to each other in the same zone", .{i});
            ok = false;
        }
    }

    const network = std.mem.indexOfAny(System.Indicator, config.system.indicators, &.{ .download, .upload }) != null;
    if (network and config.system.interface == null) std.log.warn("system: download and upload need interface", .{});

    if (!ok) return error.InvalidConfig;
}

fn adjacent(config: Config, group: []const Module) bool {
    if (group.len == 0) return true;
    for ([_][]const Module{ config.left, config.center, config.right }) |zone| {
        var min: usize = zone.len;
        var max: usize = 0;
        for (group) |m| {
            const i = std.mem.indexOfScalar(Module, zone, m) orelse break;
            min = @min(min, i);
            max = @max(max, i);
        } else return max - min + 1 == group.len;
    }
    return false;
}

pub const Style = enum { islands, solid };

pub const Gaps = struct {
    top: u32 = 5,
    right: u32 = 5,
    bottom: u32 = 0,
    left: u32 = 5,
};

pub const Position = enum { top, bottom };

pub const Time = struct {
    format: []const u8 = "%d/%m/%Y %H:%M:%S",
};

pub const WindowTitle = struct {
    max_length: usize = 60,
    font_size: ?f64 = null,
};

pub const Workspaces = struct {
    scope: Scope = .all,
    active_foreground: z2d.pixel.ARGB = .{ .a = 255, .r = 0, .g = 0, .b = 255 },
    active_background: z2d.pixel.ARGB = .{ .a = 255, .r = 255, .g = 255, .b = 255 },

    pub const Scope = enum { all, monitor };
};

pub const System = struct {
    indicators: []const Indicator = &.{ .cpu, .memory },
    interval: u32 = 5000,
    interface: ?[]const u8 = null,
    command: ?[]const u8 = null,

    pub const Indicator = enum { cpu, memory, temperature, download, upload };
};

pub const Battery = struct {
    types: Types = .all,

    pub const Types = union(enum) {
        all,
        specific: []const Type,
    };

    pub const Type = enum(u32) {
        unknown,
        line_power,
        battery,
        ups,
        monitor,
        mouse,
        keyboard,
        pda,
        phone,
        media_player,
        tablet,
        computer,
        gaming_input,
        pen,
        touchpad,
        modem,
        network,
        headset,
        speakers,
        headphones,
        video,
        other_audio,
        remote_control,
        printer,
        scanner,
        camera,
        wearable,
        toy,
        bluetooth_generic,
        _,
    };
};

pub const Audio = struct {
    output_command: []const u8 = "pavucontrol -t 3",
    input_command: []const u8 = "pavucontrol -t 4",
};

pub const Notifications = struct {
    timeout: u32 = 5000,
    lines: u32 = 5,
    visible: u32 = 5,
};
