//! A layer-shell surface drawn with z2d at the scale of its monitor, shared by Bar and Popup

const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const wp = wayland.client.wp;

const z2d = @import("z2d");

const Buffer = @import("Buffer.zig");
const Context = @import("Context.zig");
const Globals = @import("listeners.zig").Globals;

const Layer = @This();

// Surface
surface: *wl.Surface,
layer_surface: *zwlr.LayerSurfaceV1,
width: u32 = 0,
height: u32 = 0,
configured: bool = false,
closed: bool = false,

// Drawing
buffers: [2]Buffer = .{ .{}, .{} },
dirty: bool = true,

// Fractional scaling
viewport: ?*wp.Viewport = null,
fractional: ?*wp.FractionalScaleV1 = null,
scale: u32 = 120,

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
    layer.* = .{ .surface = surface, .layer_surface = layer_surface };
    layer_surface.setListener(*Layer, layerSurfaceListener, layer);

    if (globals.viewporter) |v| layer.viewport = try v.getViewport(surface);
    if (globals.fractional_scale) |manager| {
        if (layer.viewport != null) {
            const fractional = try manager.getFractionalScale(surface);
            fractional.setListener(*Layer, fractionalScaleListener, layer);
            layer.fractional = fractional;
        }
    }
}

pub fn destroy(layer: *Layer) void {
    if (layer.fractional) |f| f.destroy();
    if (layer.viewport) |v| v.destroy();
    layer.layer_surface.destroy();
    layer.surface.destroy();
    for (&layer.buffers) |*b| b.destroy();
}

pub fn begin(layer: *Layer, ctx: Context, shm: *wl.Shm) !?Frame {
    if (layer.closed or !layer.configured or !layer.dirty) return null;

    const factor = @as(f64, @floatFromInt(layer.scale)) / 120;
    const width: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(layer.width)) * factor));
    const height: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(layer.height)) * factor));
    const buf = try Buffer.get(&layer.buffers, shm, width, height) orelse return null;
    return .{
        .buffer = buf,
        .surface = z2d.Surface.initBuffer(.image_surface_argb, null, buf.pixels, @intCast(width), @intCast(height)),
        .ctx = ctx.scaled(factor),
        .width = @floatFromInt(width),
        .height = @floatFromInt(height),
    };
}

pub fn commit(layer: *Layer, frame: Frame) void {
    layer.surface.attach(frame.buffer.buffer.?, 0, 0);
    layer.surface.damageBuffer(0, 0, @intCast(frame.buffer.width), @intCast(frame.buffer.height));
    if (layer.viewport) |v| v.setDestination(@intCast(layer.width), @intCast(layer.height));
    layer.surface.commit();

    frame.buffer.busy = true;
    layer.dirty = false;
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

fn fractionalScaleListener(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, layer: *Layer) void {
    switch (event) {
        .preferred_scale => |ev| {
            layer.scale = ev.scale;
            layer.dirty = true;
        },
    }
}
