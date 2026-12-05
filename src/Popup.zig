const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;

const z2d = @import("z2d");

const Config = @import("Config.zig");
const Context = @import("Context.zig");
const Layer = @import("Layer.zig");
const Event = @import("input.zig").Event;
const Globals = @import("listeners.zig").Globals;
const modules = @import("modules.zig");

const Popup = @This();

layer: ?Layer = null,
dirty: bool = false,

drawn: ?Context = null,

/// Creates, resizes, draws or destroys the popup
pub fn update(popup: *Popup, ctx: Context, globals: *const Globals) !void {
    if (popup.layer) |*layer| {
        if (layer.closed) {
            popup.destroy();
            popup.dirty = true;
        } else {
            if (!layer.configured) return;
            if (!popup.dirty and !layer.dirty) return;
        }
    } else if (!popup.dirty) return;

    const module, const size = try modules.popup(ctx, null) orelse return popup.destroy();
    const width: u32 = @intFromFloat(@ceil(size[0]));
    const height: u32 = @intFromFloat(@ceil(size[1]));
    popup.dirty = false;

    const layer = if (popup.layer) |*l| l else return popup.create(ctx, globals, module, width, height);
    if (width != layer.width or height != layer.height) {
        layer.width = width;
        layer.height = height;
        layer.layer_surface.setSize(width, height);
    }
    layer.dirty = true;

    var frame = try layer.begin(ctx, globals.shm.?) orelse return;
    var ztx = z2d.Context.init(ctx.io, ctx.gpa, &frame.surface);
    defer ztx.deinit();

    _ = try modules.popup(frame.ctx, &ztx);
    popup.drawn = frame.ctx;

    layer.commit(frame);
}

pub fn has(popup: *const Popup, surface: ?*wl.Surface) bool {
    const layer = popup.layer orelse return false;
    return surface == layer.surface;
}

/// Sends an input event to the module
pub fn input(popup: *Popup, event: Event, x: f64, y: f64) void {
    const ctx = popup.drawn orelse return;
    const layer = popup.layer orelse return;
    const factor = @as(f64, @floatFromInt(layer.scale)) / 120;
    modules.popupInput(ctx, event, x * factor, y * factor);
}

fn create(popup: *Popup, ctx: Context, globals: *const Globals, module: Config.Module, width: u32, height: u32) !void {
    popup.layer = @as(Layer, undefined);
    errdefer popup.layer = null;
    const layer = &popup.layer.?;
    try layer.create(globals, null, "quackshell-popup");
    layer.width = width;
    layer.height = height;
    layer.layer_surface.setSize(width, height);

    var anchor: zwlr.LayerSurfaceV1.Anchor = switch (ctx.config.position) {
        .top => .{ .top = true },
        .bottom => .{ .bottom = true },
    };
    anchor.left = std.mem.indexOfScalar(Config.Module, ctx.config.left, module) != null;
    anchor.right = std.mem.indexOfScalar(Config.Module, ctx.config.right, module) != null;
    layer.layer_surface.setAnchor(anchor);

    const gaps = ctx.config.gaps;
    layer.layer_surface.setMargin(@intCast(gaps.top), @intCast(gaps.right), @intCast(gaps.bottom), @intCast(gaps.left));

    layer.surface.commit();
}

fn destroy(popup: *Popup) void {
    if (popup.layer) |*layer| layer.destroy();
    popup.* = .{};
}
