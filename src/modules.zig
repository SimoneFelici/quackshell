const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");

const build_options = @import("build_options");
const Config = @import("Config.zig");
const Context = @import("Context.zig");
const Event = @import("input.zig").Event;

// Modules list
const list = struct {
    pub const time = if (build_options.time) @import("modules/time.zig") else struct {};
    pub const window_title = if (build_options.window_title) @import("modules/window_title.zig") else struct {};
    pub const workspaces = if (build_options.workspaces) @import("modules/workspaces.zig") else struct {};
    pub const system = if (build_options.system) @import("modules/system.zig") else struct {};
    pub const battery = if (build_options.battery) @import("modules/battery.zig") else struct {};
    pub const audio = if (build_options.audio) @import("modules/audio.zig") else struct {};
    pub const notifications = if (build_options.notifications) @import("modules/notifications.zig") else struct {};
    pub const tray = if (build_options.tray) @import("modules/tray.zig") else struct {};
};

const all = std.enums.values(Config.Module);

pub var redraw_module = false;
pub var redraw_popup = false;
pub var redraw_menu = false;

var used: std.EnumSet(Config.Module) = .empty;

/// Inits the modules, disables the ones that fail
pub fn init(ctx: Context) !void {
    for ([_][]const Config.Module{ ctx.config.left, ctx.config.center, ctx.config.right }) |zone| {
        for (zone) |module| used.insert(module);
    }

    inline for (all) |m| {
        const module = @field(list, @tagName(m));
        if (used.contains(m)) {
            if (comptime !@hasDecl(module, "draw")) {
                std.log.err("module {t} is not compiled", .{m});
                return error.ModuleNotCompiled;
            }
            if (comptime @hasDecl(module, "init")) module.init(ctx) catch |err| {
                std.log.err("module {t}: {t}, disabled", .{ m, err });
                used.remove(m);
            };
        }
    }
}

/// Draw module and return the width, null if hidden
/// if NULL returns the width
pub fn draw(ctx: Context, ztx: ?*z2d.Context, output: *wl.Output, module: Config.Module, x: f64, y: f64) !?f64 {
    if (!used.contains(module)) return null;
    return switch (module) {
        inline else => |m| {
            const mod = @field(list, @tagName(m));
            if (comptime !@hasDecl(mod, "draw")) unreachable;
            return mod.draw(ctx, ztx, output, x, y);
        },
    };
}

/// Updates the modules, returns the ms to the next update
pub fn update(ctx: Context) ?i32 {
    var ms: ?i32 = null;
    inline for (all) |m| {
        const module = @field(list, @tagName(m));
        if (comptime !@hasDecl(module, "update")) continue;
        const next = if (used.contains(m)) (module.update(ctx) catch |err| blk: {
            std.log.err("module {t}: {t}", .{ m, err });
            break :blk null;
        }) else null;
        if (next) |t| ms = if (ms) |prev| @min(prev, t) else t;
    }
    return ms;
}

/// Binds the globals of the modules
pub fn bind(ctx: Context, registry: *wl.Registry, name: u32, interface: [*:0]const u8, version: u32) void {
    inline for (all) |m| {
        const module = @field(list, @tagName(m));
        if (comptime !@hasDecl(module, "bind")) continue;
        if (used.contains(m)) module.bind(ctx, registry, name, interface, version);
    }
}

/// Adds the fds of the modules
pub fn fds(ctx: Context, out: *std.ArrayList(std.posix.pollfd)) !void {
    inline for (all) |m| {
        const module = @field(list, @tagName(m));
        if (comptime !@hasDecl(module, "fd")) continue;
        if (used.contains(m)) {
            if (module.fd(ctx)) |fd| try out.append(ctx.arena, .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 });
        }
    }
}

/// Sends a click, x relative to the module
pub fn input(ctx: Context, module: Config.Module, event: Event, output: *wl.Output, x: f64) void {
    call(module, "input", .{ ctx, event, output, x }, {});
}

/// If you can click the module
pub fn clickable(ctx: Context, module: Config.Module) bool {
    return switch (module) {
        inline else => |m| {
            const mod = @field(list, @tagName(m));
            if (comptime @hasDecl(mod, "clickable")) return mod.clickable(ctx);
            return @hasDecl(mod, "input");
        },
    };
}

/// Sends the pointer position, null when it leaves
pub fn hover(ctx: Context, module: Config.Module, output: *wl.Output, x: ?f64) void {
    call(module, "hover", .{ ctx, output, x }, {});
}

/// Draws the popup and returns module and size
/// If NULL returns the module and the size
pub fn popup(ctx: Context, ztx: ?*z2d.Context) !?Shown {
    return first("popup", ctx, ztx);
}

/// Sends a click on the popup
pub fn popupInput(ctx: Context, module: Config.Module, event: Event, x: f64, y: f64) void {
    call(module, "popupInput", .{ ctx, event, x, y }, {});
}

/// Draws the menu and returns module and size
/// If NULL returns the module and the size
pub fn menu(ctx: Context, ztx: ?*z2d.Context) !?Shown {
    return first("menu", ctx, ztx);
}

/// Sends a click on the menu
pub fn menuInput(ctx: Context, module: Config.Module, event: Event, x: f64, y: f64) void {
    call(module, "menuInput", .{ ctx, event, x, y }, {});
}

/// Sends the pointer position on the menu, null when it leaves, true if clickable
pub fn menuHover(ctx: Context, module: Config.Module, y: ?f64) bool {
    return call(module, "menuHover", .{ ctx, y }, false);
}

/// The compositor closed the menu
pub fn menuClose(module: Config.Module) void {
    call(module, "menuClose", .{}, {});
}

const Shown = struct { Config.Module, [2]f64 };

fn call(module: Config.Module, comptime name: []const u8, args: anytype, default: anytype) @TypeOf(default) {
    return switch (module) {
        inline else => |m| {
            const mod = @field(list, @tagName(m));
            if (comptime !@hasDecl(mod, name)) return default;
            return @call(.auto, @field(mod, name), args);
        },
    };
}

fn first(comptime name: []const u8, ctx: Context, ztx: ?*z2d.Context) !?Shown {
    inline for (all) |m| {
        const module = @field(list, @tagName(m));
        if (comptime !@hasDecl(module, name)) continue;
        if (used.contains(m)) {
            if (try @field(module, name)(ctx, ztx)) |size| return .{ m, size };
        }
    }
    return null;
}
