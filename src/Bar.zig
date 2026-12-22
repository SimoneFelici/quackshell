const wayland = @import("wayland");
const wl = wayland.client.wl;

const z2d = @import("z2d");

const Config = @import("Config.zig");
const Context = @import("Context.zig");
const Layer = @import("Layer.zig");
const draw = @import("draw.zig");
const Globals = @import("listeners.zig").Globals;

const Bar = @This();

output: *wl.Output,
layer: Layer = undefined,

// Input
drawn: ?Context = null,
spans: draw.Spans = .initFill(null),

pub fn create(ctx: Context, globals: *const Globals, output: *wl.Output) !*Bar {
    const bar = try ctx.gpa.create(Bar);
    bar.* = .{ .output = output };
    try bar.layer.create(globals, output, "quackshell");

    const height: u32 = @intFromFloat(@ceil(draw.textHeight(ctx) + 2 * draw.unit(ctx)));
    const layer_surface = bar.layer.role.layer;
    layer_surface.setSize(0, height);
    layer_surface.setAnchor(switch (ctx.config.position) {
        .top => .{ .top = true, .left = true, .right = true },
        .bottom => .{ .bottom = true, .left = true, .right = true },
    });

    const gaps = ctx.config.gaps;
    layer_surface.setMargin(@intCast(gaps.top), @intCast(gaps.right), @intCast(gaps.bottom), @intCast(gaps.left));
    const inner = switch (ctx.config.position) {
        .top => gaps.bottom,
        .bottom => gaps.top,
    };
    layer_surface.setExclusiveZone(@intCast(height + inner));

    bar.layer.surface.commit();
    return bar;
}

pub fn destroy(bar: *Bar, ctx: Context) void {
    bar.layer.destroy();
    bar.output.destroy();
    ctx.gpa.destroy(bar);
}

/// If the bar is dirty draw in a free buffer
pub fn update(bar: *Bar, ctx: Context, shm: *wl.Shm) !void {
    var frame = try bar.layer.begin(ctx, shm) orelse return;
    var ztx = z2d.Context.init(ctx.io, ctx.gpa, &frame.surface);
    defer ztx.deinit();

    if (ctx.config.style == .solid) try draw.background(frame.ctx, &ztx, frame.width, frame.height);
    bar.spans = .initFill(null);
    draw.zones(frame.ctx, &ztx, bar.output, frame.width, frame.height, &bar.spans);
    bar.drawn = frame.ctx;

    bar.layer.commit(frame);
}

/// The module at x and x relative to it, from where they were last drawn
pub fn hit(bar: *Bar, x: f64) ?struct { module: Config.Module, offset: f64 } {
    const ctx = bar.drawn orelse return null;
    const pos = x * bar.layer.factor();
    var it = bar.spans.iterator();
    while (it.next()) |entry| {
        const span = entry.value.* orelse continue;
        if (pos >= span[0] - draw.unit(ctx) and pos < span[1] + draw.unit(ctx)) return .{ .module = entry.key, .offset = pos - span[0] };
    }
    return null;
}
