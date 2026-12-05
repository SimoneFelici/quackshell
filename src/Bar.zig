const wayland = @import("wayland");
const wl = wayland.client.wl;

const z2d = @import("z2d");

const Context = @import("Context.zig");
const Layer = @import("Layer.zig");
const draw = @import("draw.zig");
const Globals = @import("listeners.zig").Globals;

const Bar = @This();

output: *wl.Output,
layer: Layer = undefined,

// Input
drawn: ?struct { ctx: Context, w: f64, h: f64 } = null,

pub fn create(ctx: Context, globals: *const Globals, output: *wl.Output) !*Bar {
    const bar = try ctx.arena.create(Bar);
    bar.* = .{ .output = output };
    try bar.layer.create(globals, output, "quackshell");

    const height: u32 = @intFromFloat(@ceil(draw.textHeight(ctx) + 2 * draw.unit(ctx)));
    const layer_surface = bar.layer.layer_surface;
    layer_surface.setSize(0, height);
    layer_surface.setAnchor(switch (ctx.config.position) {
        .top => .{ .top = true, .left = true, .right = true },
        .bottom => .{ .bottom = true, .left = true, .right = true },
    });

    const gaps = ctx.config.gaps;
    layer_surface.setMargin(@intCast(gaps.top), @intCast(gaps.right), @intCast(gaps.bottom), @intCast(gaps.left));
    layer_surface.setExclusiveZone(@intCast(height + gaps.top + gaps.bottom));

    bar.layer.surface.commit();
    return bar;
}

/// If the bar is dirty draw in a free buffer
pub fn update(bar: *Bar, ctx: Context, shm: *wl.Shm) !void {
    var frame = try bar.layer.begin(ctx, shm) orelse return;
    var ztx = z2d.Context.init(ctx.io, ctx.gpa, &frame.surface);
    defer ztx.deinit();

    if (ctx.config.style == .solid) try draw.background(frame.ctx, &ztx, frame.width, frame.height);
    draw.zones(frame.ctx, &ztx, bar.output, frame.width, frame.height, null);
    bar.drawn = .{ .ctx = frame.ctx, .w = frame.width, .h = frame.height };

    bar.layer.commit(frame);
}

pub fn hit(bar: *Bar, x: f64) ?draw.Hit {
    const drawn = bar.drawn orelse return null;
    var h: draw.Hit = .{ .x = x * @as(f64, @floatFromInt(bar.layer.scale)) / 120 };
    draw.zones(drawn.ctx, null, bar.output, drawn.w, drawn.h, &h);
    return if (h.module != null) h else null;
}
