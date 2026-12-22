const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");

const Config = @import("Config.zig");
const Context = @import("Context.zig");
const Layer = @import("Layer.zig");
const draw = @import("draw.zig");
const modules = @import("modules.zig");
const Globals = @import("listeners.zig").Globals;

const Bar = @This();

output: *wl.Output,
layer: Layer = undefined,

// Input
spans: std.EnumArray(Config.Module, ?[2]f64) = .initFill(null),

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
    bar.zones(frame.ctx, &ztx, frame.width, frame.height);

    bar.layer.commit(frame);
}

fn zones(bar: *Bar, ctx: Context, ztx: *z2d.Context, w: f64, h: f64) void {
    ztx.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });

    const y = h / 2 - draw.middle(ctx);
    const center = ctx.config.center;
    const right = ctx.config.right;

    _ = bar.zone(ctx, ztx, ctx.config.left, 0, y, h);
    _ = bar.zone(ctx, ztx, center, (w - bar.zone(ctx, null, center, 0, y, h)) / 2, y, h);
    _ = bar.zone(ctx, ztx, right, w - bar.zone(ctx, null, right, 0, y, h), y, h);
}

/// Draw the modules of a zone and return the width
/// If NULL returns the width
fn zone(bar: *Bar, ctx: Context, ztx: ?*z2d.Context, zone_modules: []const Config.Module, start: f64, y: f64, h: f64) f64 {
    const pad = ctx.config.padding;
    const gap: f64 = if (ctx.config.style == .islands) ctx.config.spacing else 0;
    var island_start: ?f64 = null;
    var end = start;
    var group: ?usize = null;
    for (zone_modules) |module| {
        const g = for (ctx.config.groups, 0..) |members, i| {
            if (std.mem.indexOfScalar(Config.Module, members, module) != null) break i;
        } else null;
        const same = island_start != null and g != null and std.meta.eql(g, group);
        const pos = if (same) end + 3 * draw.unit(ctx) else if (island_start == null) start + pad else end + pad + gap + pad;

        const w = (modules.draw(ctx, ztx, bar.output, module, pos, y) catch |err| blk: {
            std.log.err("module {t}: {t}", .{ module, err });
            break :blk null;
        }) orelse continue;

        if (ztx != null) bar.spans.set(module, .{ pos, pos + w });

        if (!same) {
            if (island_start) |s| island(ctx, ztx, s, end + pad - s, h);
            island_start = pos - pad;
            group = g;
        }
        end = pos + w;
    }
    const s = island_start orelse return 0;
    island(ctx, ztx, s, end + pad - s, h);
    return end + pad - start;
}

fn island(ctx: Context, ztx: ?*z2d.Context, x: f64, w: f64, h: f64) void {
    const z = ztx orelse return;
    if (ctx.config.style != .islands) return;
    z.setOperator(.dst_over);
    z.setSourceToPixel(.{ .argb = ctx.config.background.multiply() });
    draw.rect(z, x, 0, w, h, @floatFromInt(ctx.config.rounding)) catch {};
    z.setOperator(.src_over);
    z.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });
}

const Hit = struct { module: Config.Module, offset: f64 };

pub fn hit(bar: *Bar, x: f64) ?Hit {
    const ctx = bar.layer.drawn orelse return null;
    const pos = x * bar.layer.factor();
    var nearest: ?Hit = null;
    var distance = ctx.config.padding;
    var it = bar.spans.iterator();
    while (it.next()) |entry| {
        const span = entry.value.* orelse continue;
        const offset = std.math.clamp(pos, span[0], span[1]) - span[0];
        const d = @abs(pos - span[0] - offset);
        if (d > distance) continue;
        distance = d;
        nearest = .{ .module = entry.key, .offset = offset };
    }
    return nearest;
}
