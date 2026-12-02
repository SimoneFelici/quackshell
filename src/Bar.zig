const std = @import("std");
const posix = std.posix;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;

const z2d = @import("z2d");

const Context = @import("Context.zig");
const draw = @import("draw.zig");

const Bar = @This();

output: *wl.Output,
surface: *wl.Surface,
layer_surface: *zwlr.LayerSurfaceV1,
buffers: [2]Buffer = .{ .{}, .{} },
width: u32 = 0,
height: u32 = 0,
configured: bool = false,
closed: bool = false,
dirty: bool = true,

const Buffer = struct {
    buffer: ?*wl.Buffer = null,
    pixels: []z2d.pixel.ARGB = &.{},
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

        buf.buffer = buffer;
        buf.pixels = std.mem.bytesAsSlice(z2d.pixel.ARGB, data);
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

pub fn create(
    ctx: Context,
    compositor: *wl.Compositor,
    layer_shell: *zwlr.LayerShellV1,
    output: *wl.Output,
) !*Bar {
    const bar = try ctx.arena.create(Bar);

    const height: u32 = @intFromFloat(@ceil(draw.textHeight(ctx) + 2 * draw.unit(ctx)));

    const surface = try compositor.createSurface();
    const layer_surface = try layer_shell.getLayerSurface(surface, output, .top, "quackshell");
    layer_surface.setSize(0, height);
    layer_surface.setAnchor(switch (ctx.config.position) {
        .top => .{ .top = true, .left = true, .right = true },
        .bottom => .{ .bottom = true, .left = true, .right = true },
    });
    layer_surface.setMargin(0, ctx.config.gaps, 0, ctx.config.gaps);
    layer_surface.setExclusiveZone(@intCast(height));

    bar.* = .{ .output = output, .surface = surface, .layer_surface = layer_surface };
    layer_surface.setListener(*Bar, layerSurfaceListener, bar);

    surface.commit();
    return bar;
}

/// If the bar is dirty draw in a free buffer
pub fn update(bar: *Bar, ctx: Context, shm: *wl.Shm) !void {
    if (bar.closed or !bar.configured or !bar.dirty) return;
    const buf = for (&bar.buffers) |*b| {
        if (!b.busy) break b;
    } else return;
    if (buf.buffer == null) try buf.create(shm, bar.width, bar.height);

    @memset(std.mem.sliceAsBytes(buf.pixels), 0);

    var sfc = z2d.Surface.initBuffer(.image_surface_argb, null, buf.pixels, @intCast(bar.width), @intCast(bar.height));
    var ztx = z2d.Context.init(ctx.io, ctx.gpa, &sfc);
    defer ztx.deinit();

    const w: f64 = @floatFromInt(bar.width);
    const h: f64 = @floatFromInt(bar.height);
    if (ctx.config.style == .solid) try draw.background(ctx, &ztx, w, h);
    draw.zones(ctx, &ztx, bar.output, w, h);

    bar.surface.attach(buf.buffer.?, 0, 0);
    bar.surface.damageBuffer(0, 0, @intCast(bar.width), @intCast(bar.height));
    bar.surface.commit();

    buf.busy = true;
    bar.dirty = false;
}

fn layerSurfaceListener(layer_surface: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, bar: *Bar) void {
    switch (event) {
        .configure => |ev| {
            layer_surface.ackConfigure(ev.serial);
            if (ev.width != bar.width or ev.height != bar.height) {
                for (&bar.buffers) |*b| b.destroy();
            }
            bar.width = ev.width;
            bar.height = ev.height;
            bar.configured = true;
            bar.dirty = true;
        },
        .closed => bar.closed = true,
    }
}
