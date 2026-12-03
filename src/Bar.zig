const std = @import("std");
const posix = std.posix;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const wp = wayland.client.wp;

const z2d = @import("z2d");

const Context = @import("Context.zig");
const draw = @import("draw.zig");
const Globals = @import("listeners.zig").Globals;

const Bar = @This();

// Surface
output: *wl.Output,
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
viewport: ?*wp.Viewport,
scale: u32 = 120,

// Input
drawn: ?struct { ctx: Context, w: f64, h: f64 } = null,

const Buffer = struct {
    buffer: ?*wl.Buffer = null,
    pixels: []z2d.pixel.ARGB = &.{},
    width: u32 = 0,
    height: u32 = 0,
    busy: bool = false,

    fn create(buf: *Buffer, shm: *wl.Shm, width: u32, height: u32) !void {
        const stride = width * 4;
        const len = stride * height;

        const fd = try posix.memfd_create("quackshell", posix.MFD.CLOEXEC);
        defer _ = posix.system.close(fd);
        if (posix.errno(posix.system.ftruncate(fd, len)) != .SUCCESS) return error.FtruncateFailed;
        const data = try posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);

        const pool = try shm.createPool(fd, @intCast(len));
        defer pool.destroy();
        const buffer = try pool.createBuffer(0, @intCast(width), @intCast(height), @intCast(stride), .argb8888);
        buffer.setListener(*Buffer, listener, buf);

        buf.* = .{
            .buffer = buffer,
            .pixels = std.mem.bytesAsSlice(z2d.pixel.ARGB, data),
            .width = width,
            .height = height,
        };
    }

    fn destroy(buf: *Buffer) void {
        const buffer = buf.buffer orelse return;
        buffer.destroy();
        posix.munmap(@alignCast(std.mem.sliceAsBytes(buf.pixels)));
        buf.* = .{};
    }

    fn listener(_: *wl.Buffer, event: wl.Buffer.Event, buf: *Buffer) void {
        switch (event) {
            .release => buf.busy = false,
        }
    }
};

pub fn create(ctx: Context, globals: *const Globals, output: *wl.Output) !*Bar {
    const bar = try ctx.arena.create(Bar);

    const height: u32 = @intFromFloat(@ceil(draw.textHeight(ctx) + 2 * draw.unit(ctx)));

    const surface = try globals.compositor.?.createSurface();
    const layer_surface = try globals.layer_shell.?.getLayerSurface(surface, output, .top, "quackshell");
    layer_surface.setSize(0, height);
    layer_surface.setAnchor(switch (ctx.config.position) {
        .top => .{ .top = true, .left = true, .right = true },
        .bottom => .{ .bottom = true, .left = true, .right = true },
    });

    const gaps = ctx.config.gaps;
    layer_surface.setMargin(@intCast(gaps.top), @intCast(gaps.right), @intCast(gaps.bottom), @intCast(gaps.left));
    layer_surface.setExclusiveZone(@intCast(height + gaps.top + gaps.bottom));

    const viewport = if (globals.viewporter) |v| try v.getViewport(surface) else null;

    bar.* = .{ .output = output, .surface = surface, .layer_surface = layer_surface, .viewport = viewport };
    layer_surface.setListener(*Bar, layerSurfaceListener, bar);

    if (globals.fractional_scale) |manager| {
        if (viewport != null) {
            const fractional = try manager.getFractionalScale(surface);
            fractional.setListener(*Bar, fractionalScaleListener, bar);
        }
    }

    surface.commit();
    return bar;
}

/// If the bar is dirty draw in a free buffer
pub fn update(bar: *Bar, ctx: Context, shm: *wl.Shm) !void {
    if (bar.closed or !bar.configured or !bar.dirty) return;
    const buf = for (&bar.buffers) |*b| {
        if (!b.busy) break b;
    } else return;

    const factor = @as(f64, @floatFromInt(bar.scale)) / 120;
    const width: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(bar.width)) * factor));
    const height: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(bar.height)) * factor));
    if (buf.width != width or buf.height != height) {
        buf.destroy();
        try buf.create(shm, width, height);
    }

    @memset(std.mem.sliceAsBytes(buf.pixels), 0);

    var sfc = z2d.Surface.initBuffer(.image_surface_argb, null, buf.pixels, @intCast(width), @intCast(height));
    var ztx = z2d.Context.init(ctx.io, ctx.gpa, &sfc);
    defer ztx.deinit();

    var scaled = ctx;
    scaled.config.font_size *= factor;
    scaled.config.padding *= factor;
    scaled.config.gaps = .{
        .top = @intFromFloat(@round(@as(f64, @floatFromInt(ctx.config.gaps.top)) * factor)),
        .right = @intFromFloat(@round(@as(f64, @floatFromInt(ctx.config.gaps.right)) * factor)),
        .bottom = @intFromFloat(@round(@as(f64, @floatFromInt(ctx.config.gaps.bottom)) * factor)),
        .left = @intFromFloat(@round(@as(f64, @floatFromInt(ctx.config.gaps.left)) * factor)),
    };
    scaled.config.rounding = @intFromFloat(
        @round(@as(f64, @floatFromInt(ctx.config.rounding)) * factor),
    );

    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    if (ctx.config.style == .solid) try draw.background(scaled, &ztx, w, h);
    draw.zones(scaled, &ztx, bar.output, w, h, null);
    bar.drawn = .{ .ctx = scaled, .w = w, .h = h };

    bar.surface.attach(buf.buffer.?, 0, 0);
    bar.surface.damageBuffer(0, 0, @intCast(width), @intCast(height));
    if (bar.viewport) |v| v.setDestination(@intCast(bar.width), @intCast(bar.height));
    bar.surface.commit();

    buf.busy = true;
    bar.dirty = false;
}

pub fn hit(bar: *Bar, x: f64) ?draw.Hit {
    const drawn = bar.drawn orelse return null;
    var h: draw.Hit = .{ .x = x * @as(f64, @floatFromInt(bar.scale)) / 120 };
    draw.zones(drawn.ctx, null, bar.output, drawn.w, drawn.h, &h);
    return if (h.module != null) h else null;
}

fn layerSurfaceListener(layer_surface: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, bar: *Bar) void {
    switch (event) {
        .configure => |ev| {
            layer_surface.ackConfigure(ev.serial);
            bar.width = ev.width;
            bar.height = ev.height;
            bar.configured = true;
            bar.dirty = true;
        },
        .closed => bar.closed = true,
    }
}

fn fractionalScaleListener(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, bar: *Bar) void {
    switch (event) {
        .preferred_scale => |ev| {
            bar.scale = ev.scale;
            bar.dirty = true;
        },
    }
}
