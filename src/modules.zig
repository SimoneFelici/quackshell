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
};

const all = std.enums.values(Config.Module);

pub var redraw = false;

var used: std.EnumSet(Config.Module) = .empty;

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

pub fn bind(ctx: Context, registry: *wl.Registry, name: u32, interface: [*:0]const u8, version: u32) void {
    inline for (all) |m| {
        const module = @field(list, @tagName(m));
        if (comptime !@hasDecl(module, "bind")) continue;
        if (used.contains(m)) module.bind(ctx, registry, name, interface, version);
    }
}

pub fn fds(ctx: Context, out: *std.ArrayList(std.posix.pollfd)) !void {
    inline for (all) |m| {
        const module = @field(list, @tagName(m));
        if (comptime !@hasDecl(module, "fd")) continue;
        if (used.contains(m)) {
            if (module.fd(ctx)) |fd| try out.append(ctx.arena, .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 });
        }
    }
}

pub fn input(ctx: Context, module: Config.Module, event: Event, output: *wl.Output, x: f64) void {
    switch (module) {
        inline else => |m| {
            const mod = @field(list, @tagName(m));
            if (comptime @hasDecl(mod, "input")) mod.input(ctx, event, output, x);
        },
    }
}

/// True if the module is clickable
pub fn clickable(module: Config.Module) bool {
    return switch (module) {
        inline else => |m| @hasDecl(@field(list, @tagName(m)), "input"),
    };
}

/// Draws the popup of the first module that has one and returns its size, null if none
/// If NULL returns the size
pub fn popup(ctx: Context, ztx: ?*z2d.Context) !?[2]f64 {
    inline for (all) |m| {
        const module = @field(list, @tagName(m));
        if (comptime !@hasDecl(module, "popup")) continue;
        if (used.contains(m)) {
            if (try module.popup(ctx, ztx)) |size| return size;
        }
    }
    return null;
}

/// True if the module has a popup
pub fn hasPopup(module: Config.Module) bool {
    return switch (module) {
        inline else => |m| @hasDecl(@field(list, @tagName(m)), "popup"),
    };
}

/// Sends an input event to the module with the popup, x and y are relative to the popup
pub fn popupInput(ctx: Context, event: Event, x: f64, y: f64) void {
    inline for (all) |m| {
        const module = @field(list, @tagName(m));
        if (comptime !@hasDecl(module, "popupInput")) continue;
        if (used.contains(m)) return module.popupInput(ctx, event, x, y);
    }
}
