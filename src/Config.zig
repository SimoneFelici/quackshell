const z2d = @import("z2d");

const Config = @This();
pub const Module = @import("Module.zig").Module;

style: Style = .islands,

height: u32 = 30,
background: z2d.pixel.ARGB = .{ .a = 255, .r = 0, .g = 0, .b = 255 },
position: Position = .top,
gaps: i32 = 5,
rounding: u32 = 6,

font: []const u8 = "JetBrainsMonoNL Nerd Font",
font_size: f64 = 16,
foreground: z2d.pixel.ARGB = .{ .a = 255, .r = 255, .g = 255, .b = 255 },
padding: f64 = 10,
icon_spacing: f64 = 4,

left: []const Module = &.{.window_title},
center: []const Module = &.{.time},
right: []const Module = &.{.system},

time: Time = .{},
window_title: WindowTitle = .{},
workspaces: Workspaces = .{},
system: System = .{},
battery: Battery = .{},

pub const Style = enum { islands, solid };

pub const Position = enum { top, bottom };

pub const Time = struct {
    format: []const u8 = "%d %b %Y %H:%M:%S",
};

pub const WindowTitle = struct {
    max_length: usize = 60,
};

pub const Workspaces = struct {
    scope: Scope = .all,
    padding: f64 = 6,
    margin: f64 = 4,
    active_foreground: z2d.pixel.ARGB = .{ .a = 255, .r = 0, .g = 0, .b = 255 },
    active_background: z2d.pixel.ARGB = .{ .a = 255, .r = 255, .g = 255, .b = 255 },

    pub const Scope = enum { all, monitor };
};

pub const System = struct {
    indicators: []const Indicator = &.{ .cpu, .memory },
    interval: u32 = 5000,
    spacing: f64 = 8,
    interface: ?[]const u8 = null,

    pub const Indicator = enum { cpu, memory, temperature, download, upload };
};

pub const Battery = struct {
    types: Types = .all,
    spacing: f64 = 8,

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
