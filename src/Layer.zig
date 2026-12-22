const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const xdg = wayland.client.xdg;
const wp = wayland.client.wp;

const z2d = @import("z2d");

const Buffer = @import("Buffer.zig");
const Context = @import("Context.zig");
const Globals = @import("listeners.zig").Globals;

const Layer = @This();

// Surface
surface: *wl.Surface,
role: Role,
width: u32 = 0,
height: u32 = 0,
configured: bool = false,
closed: bool = false,

// Drawing
buffers: [2]Buffer = .{ .{}, .{} },
dirty: bool = true,
drawn: ?Context = null,

// Fractional scaling
viewport: ?*wp.Viewport = null,
fractional: ?*wp.FractionalScaleV1 = null,
scale: u32 = 120,

pub const Role = union(enum) {
    layer: *zwlr.LayerSurfaceV1,
    popup: struct { xdg_surface: *xdg.Surface, xdg_popup: *xdg.Popup },
};

pub const Frame = struct {
    buffer: *Buffer,
    surface: z2d.Surface,
    ctx: Context,
    width: f64,
    height: f64,
};

pub fn create(layer: *Layer, globals: *const Globals, output: ?*wl.Output, namespace: [*:0]const u8) !void {
    const surface = try globals.compositor.?.createSurface();
    const layer_surface = try globals.layer_shell.?.getLayerSurface(surface, output, .top, namespace);
    layer.* = .{ .surface = surface, .role = .{ .layer = layer_surface } };
    layer_surface.setListener(*Layer, layerSurfaceListener, layer);
    try layer.fractionalScale(globals);
}

pub fn createPopup(layer: *Layer, globals: *const Globals, parent: *zwlr.LayerSurfaceV1, positioner: *xdg.Positioner, seat: *wl.Seat, serial: u32) !void {
    const surface = try globals.compositor.?.createSurface();
    const xdg_surface = try globals.wm_base.?.getXdgSurface(surface);
    const xdg_popup = try xdg_surface.getPopup(null, positioner);
    layer.* = .{ .surface = surface, .role = .{ .popup = .{ .xdg_surface = xdg_surface, .xdg_popup = xdg_popup } } };
    xdg_surface.setListener(*Layer, xdgSurfaceListener, layer);
    xdg_popup.setListener(*Layer, xdgPopupListener, layer);
    parent.getPopup(xdg_popup);
    xdg_popup.grab(seat, serial);
    try layer.fractionalScale(globals);
}

pub fn destroy(layer: *Layer) void {
    if (layer.fractional) |f| f.destroy();
    if (layer.viewport) |v| v.destroy();
    switch (layer.role) {
        .layer => |layer_surface| layer_surface.destroy(),
        .popup => |popup| {
            popup.xdg_popup.destroy();
            popup.xdg_surface.destroy();
        },
    }
    layer.surface.destroy();
    for (&layer.buffers) |*b| b.destroy();
}

pub fn begin(layer: *Layer, ctx: Context, shm: *wl.Shm) !?Frame {
    if (layer.closed or !layer.configured or !layer.dirty) return null;

    const scale = layer.factor();
    const width: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(layer.width)) * scale));
    const height: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(layer.height)) * scale));
    const buf = try Buffer.get(&layer.buffers, shm, width, height) orelse return null;
    return .{
        .buffer = buf,
        .surface = z2d.Surface.initBuffer(.image_surface_argb, null, std.mem.sliceAsBytes(buf.pixels), @intCast(width), @intCast(height)),
        .ctx = ctx.scaled(scale),
        .width = @floatFromInt(width),
        .height = @floatFromInt(height),
    };
}

pub fn factor(layer: Layer) f64 {
    return @as(f64, @floatFromInt(layer.scale)) / 120;
}

pub fn commit(layer: *Layer, frame: Frame) void {
    layer.surface.attach(frame.buffer.buffer.?, 0, 0);
    layer.surface.damageBuffer(0, 0, @intCast(frame.buffer.width), @intCast(frame.buffer.height));
    if (layer.viewport) |v| v.setDestination(@intCast(layer.width), @intCast(layer.height));
    layer.surface.commit();

    frame.buffer.busy = true;
    layer.dirty = false;
    layer.drawn = frame.ctx;
}

fn fractionalScale(layer: *Layer, globals: *const Globals) !void {
    if (globals.viewporter) |v| layer.viewport = try v.getViewport(layer.surface);
    if (globals.fractional_scale) |manager| {
        if (layer.viewport != null) {
            const fractional = try manager.getFractionalScale(layer.surface);
            fractional.setListener(*Layer, fractionalScaleListener, layer);
            layer.fractional = fractional;
        }
    }
}

fn layerSurfaceListener(layer_surface: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, layer: *Layer) void {
    switch (event) {
        .configure => |ev| {
            layer_surface.ackConfigure(ev.serial);
            if (!layer.configured or ev.width != layer.width or ev.height != layer.height) layer.dirty = true;
            layer.width = ev.width;
            layer.height = ev.height;
            layer.configured = true;
        },
        .closed => layer.closed = true,
    }
}

fn xdgSurfaceListener(xdg_surface: *xdg.Surface, event: xdg.Surface.Event, layer: *Layer) void {
    switch (event) {
        .configure => |ev| {
            xdg_surface.ackConfigure(ev.serial);
            layer.configured = true;
            layer.dirty = true;
        },
    }
}

fn xdgPopupListener(_: *xdg.Popup, event: xdg.Popup.Event, layer: *Layer) void {
    switch (event) {
        .configure => |ev| {
            layer.width = @intCast(ev.width);
            layer.height = @intCast(ev.height);
        },
        .popup_done => layer.closed = true,
        .repositioned => {},
    }
}

fn fractionalScaleListener(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, layer: *Layer) void {
    switch (event) {
        .preferred_scale => |ev| {
            layer.scale = ev.scale;
            layer.dirty = true;
        },
    }
}
