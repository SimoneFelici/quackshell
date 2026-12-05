const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const wp = wayland.client.wp;

const z2d = @import("z2d");

const Buffer = @import("Buffer.zig");
const Context = @import("Context.zig");
const Event = @import("input.zig").Event;
const Globals = @import("listeners.zig").Globals;
const modules = @import("modules.zig");

const Popup = @This();

// Surface, exists only while a module has a popup
surface: ?*wl.Surface = null,
layer_surface: ?*zwlr.LayerSurfaceV1 = null,
width: u32 = 0,
height: u32 = 0,
configured: bool = false,
closed: bool = false,

// Drawing
buffers: [2]Buffer = .{ .{}, .{} },
dirty: bool = false,

// Fractional scaling
viewport: ?*wp.Viewport = null,
fractional: ?*wp.FractionalScaleV1 = null,
scale: u32 = 120,

// Input
drawn: ?Context = null,

/// If dirty creates, resizes, draws or destroys the popup
pub fn update(popup: *Popup, ctx: Context, globals: *const Globals) !void {
    if (popup.closed) {
        popup.destroy();
        popup.dirty = true;
    }
    if (!popup.dirty) return;

    const size = try modules.popup(ctx, null) orelse {
        popup.destroy();
        return;
    };
    const width: u32 = @intFromFloat(@ceil(size[0]));
    const height: u32 = @intFromFloat(@ceil(size[1]));

    const surface = popup.surface orelse return popup.create(ctx, globals, width, height);
    // Only the first buffer waits for a configure
    if (!popup.configured) return;
    // A new size is applied together with the new buffer, so it never shows the old one stretched
    if (width != popup.width or height != popup.height) {
        popup.width = width;
        popup.height = height;
        popup.layer_surface.?.setSize(width, height);
    }

    const factor = @as(f64, @floatFromInt(popup.scale)) / 120;
    const w: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(width)) * factor));
    const h: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(height)) * factor));
    const buf = try Buffer.get(&popup.buffers, globals.shm.?, w, h) orelse return;

    var sfc = z2d.Surface.initBuffer(.image_surface_argb, null, buf.pixels, @intCast(w), @intCast(h));
    var ztx = z2d.Context.init(ctx.io, ctx.gpa, &sfc);
    defer ztx.deinit();

    const scaled = ctx.scaled(factor);
    _ = try modules.popup(scaled, &ztx);
    popup.drawn = scaled;

    surface.attach(buf.buffer.?, 0, 0);
    surface.damageBuffer(0, 0, @intCast(w), @intCast(h));
    if (popup.viewport) |v| v.setDestination(@intCast(width), @intCast(height));
    surface.commit();

    buf.busy = true;
    popup.dirty = false;
}

/// Sends an input event to the module of the popup, x and y in surface coordinates
pub fn input(popup: *Popup, event: Event, x: f64, y: f64) void {
    const ctx = popup.drawn orelse return;
    const factor = @as(f64, @floatFromInt(popup.scale)) / 120;
    modules.popupInput(ctx, event, x * factor, y * factor);
}

/// On the monitor chosen by the compositor, under the zone of the module
fn create(popup: *Popup, ctx: Context, globals: *const Globals, width: u32, height: u32) !void {
    const surface = try globals.compositor.?.createSurface();
    const layer_surface = try globals.layer_shell.?.getLayerSurface(surface, null, .top, "quackshell-popup");
    layer_surface.setSize(width, height);

    // Anchored only to the top or bottom it is centered
    var anchor: zwlr.LayerSurfaceV1.Anchor = switch (ctx.config.position) {
        .top => .{ .top = true },
        .bottom => .{ .bottom = true },
    };
    for (ctx.config.left) |m| {
        if (modules.hasPopup(m)) anchor.left = true;
    }
    for (ctx.config.right) |m| {
        if (modules.hasPopup(m)) anchor.right = true;
    }
    layer_surface.setAnchor(anchor);

    const gaps = ctx.config.gaps;
    layer_surface.setMargin(@intCast(gaps.top), @intCast(gaps.right), @intCast(gaps.bottom), @intCast(gaps.left));
    layer_surface.setListener(*Popup, layerSurfaceListener, popup);

    popup.* = .{ .surface = surface, .layer_surface = layer_surface, .width = width, .height = height, .dirty = true };

    if (globals.viewporter) |v| popup.viewport = try v.getViewport(surface);
    if (globals.fractional_scale) |manager| {
        if (popup.viewport != null) {
            const fractional = try manager.getFractionalScale(surface);
            fractional.setListener(*Popup, fractionalScaleListener, popup);
            popup.fractional = fractional;
        }
    }

    surface.commit();
}

fn destroy(popup: *Popup) void {
    if (popup.surface) |surface| {
        if (popup.fractional) |f| f.destroy();
        if (popup.viewport) |v| v.destroy();
        popup.layer_surface.?.destroy();
        surface.destroy();
        for (&popup.buffers) |*b| b.destroy();
    }
    popup.* = .{};
}

fn layerSurfaceListener(layer_surface: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, popup: *Popup) void {
    switch (event) {
        .configure => |ev| {
            layer_surface.ackConfigure(ev.serial);
            if (!popup.configured) popup.dirty = true;
            popup.configured = true;
        },
        // Destroyed in update, then created again if still needed
        .closed => popup.closed = true,
    }
}

fn fractionalScaleListener(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, popup: *Popup) void {
    switch (event) {
        .preferred_scale => |ev| {
            popup.scale = ev.scale;
            popup.dirty = true;
        },
    }
}
