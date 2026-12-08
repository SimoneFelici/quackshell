const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");

const Config = @import("Config.zig");
const Context = @import("Context.zig");
const modules = @import("modules.zig");

pub fn unit(ctx: Context) f64 {
    return ctx.config.font_size / 4;
}

pub fn textHeight(ctx: Context) f64 {
    const fe = ctx.font.extents(ctx.config.font_size);
    return @abs(fe.ascender) + @abs(fe.descender);
}

pub fn middle(ctx: Context) f64 {
    const ascender = @abs(ctx.font.extents(ctx.config.font_size).ascender);
    var shaped = z2d.text.shape(ctx.gpa, ctx.font, "H", 0, 0, .{ .mode = .extents_only, .size = ctx.config.font_size }) catch return textHeight(ctx) / 2;
    defer shaped.deinit(ctx.gpa);
    return ascender + shaped.extents().y_bearing / 2;
}

pub fn background(ctx: Context, ztx: *z2d.Context, w: f64, h: f64) !void {
    ztx.setSourceToPixel(.{ .argb = ctx.config.background.multiply() });
    try rect(ztx, 0, 0, w, h, @floatFromInt(ctx.config.rounding));
}

/// Module at a position, with the position relative to the module
pub const Hit = struct {
    x: f64,
    module: ?Config.Module = null,
    offset: f64 = 0,
};

/// Draws the zones, or with ztx null only finds the module under hit
pub fn zones(ctx: Context, ztx: ?*z2d.Context, output: *wl.Output, w: f64, h: f64, hit: ?*Hit) void {
    if (ztx) |z| z.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });

    const y = h / 2 - middle(ctx);
    const center = ctx.config.center;
    const right = ctx.config.right;

    _ = zone(ctx, ztx, output, ctx.config.left, 0, y, h, hit);
    _ = zone(ctx, ztx, output, center, (w - zone(ctx, null, output, center, 0, y, h, null)) / 2, y, h, hit);
    _ = zone(ctx, ztx, output, right, w - zone(ctx, null, output, right, 0, y, h, null), y, h, hit);
}

/// Draw the modules of a zone and return the width
/// If NULL returns the width
fn zone(ctx: Context, ztx: ?*z2d.Context, output: *wl.Output, zone_modules: []const Config.Module, start: f64, y: f64, h: f64, hit: ?*Hit) f64 {
    const pad = ctx.config.padding;
    const gap: f64 = if (ctx.config.style == .islands) @floatFromInt(ctx.config.gaps.left) else 0;
    var island_start: ?f64 = null;
    var end = start;
    var group: ?usize = null;
    for (zone_modules) |module| {
        const g = for (ctx.config.groups, 0..) |members, i| {
            if (std.mem.indexOfScalar(Config.Module, members, module) != null) break i;
        } else null;
        const same = island_start != null and g != null and std.meta.eql(g, group);
        const pos = if (same) end + 2 * unit(ctx) else if (island_start == null) start + pad else end + pad + gap + pad;

        const w = (modules.draw(ctx, ztx, output, module, pos, y) catch |err| blk: {
            std.log.err("module {t}: {t}", .{ module, err });
            break :blk null;
        }) orelse continue;

        if (hit) |q| {
            if (q.module == null and q.x >= pos - unit(ctx) and q.x < pos + w + unit(ctx)) {
                q.module = module;
                q.offset = q.x - pos;
            }
        }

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
    rect(z, x, 0, w, h, @floatFromInt(ctx.config.rounding)) catch {};
    z.setOperator(.src_over);
    z.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });
}

var icon_font: ?z2d.font.Font = null;

/// Draws text and return the width
/// If NULL returns the width
pub fn text(ctx: Context, ztx: ?*z2d.Context, str: []const u8, x: f64, y: f64) !f64 {
    var shaped = try z2d.text.shape(ctx.gpa, ctx.font, str, x, y, .{
        .mode = if (ztx == null) .extents_only else .all,
        .size = ctx.config.font_size,
    });
    defer shaped.deinit(ctx.gpa);
    if (ztx) |z| try z2d.painter.fill(ctx.gpa, z.surface, &z.pattern, shaped.path().nodes.items, .default);
    return shaped.extents().advance;
}

/// Draw icon and return the width
/// If NULL returns the width
pub fn icon(ctx: Context, ztx: ?*z2d.Context, str: []const u8, x: f64, y: f64) !f64 {
    if (icon_font == null) {
        const file = try z2d.font.File.loadBuffer(@embedFile("icons"));
        icon_font = try file.loadFontIndex(0);
    }
    var icons = ctx;
    icons.font = &icon_font.?;
    const size = ctx.config.font_size;

    var shaped = try z2d.text.shape(ctx.gpa, icons.font, str, 0, 0, .{ .mode = .extents_only, .size = size });
    defer shaped.deinit(ctx.gpa);
    const e = shaped.extents();
    const baseline = y + middle(ctx) - e.y_bearing - e.height / 2;
    return text(icons, ztx, str, x, baseline - @abs(icons.font.extents(size).ascender));
}

/// Draw rectangle
pub fn rect(ztx: *z2d.Context, x: f64, y: f64, w: f64, h: f64, radius: f64) !void {
    const r = @min(radius, h / 2, w / 2);
    const pi = std.math.pi;

    ztx.resetPath();
    try ztx.moveTo(x + r, y);
    try ztx.lineTo(x + w - r, y);
    try ztx.arc(x + w - r, y + r, r, -pi / 2.0, 0);
    try ztx.lineTo(x + w, y + h - r);
    try ztx.arc(x + w - r, y + h - r, r, 0, pi / 2.0);
    try ztx.lineTo(x + r, y + h);
    try ztx.arc(x + r, y + h - r, r, pi / 2.0, pi);
    try ztx.lineTo(x, y + r);
    try ztx.arc(x + r, y + r, r, pi, 3.0 * pi / 2.0);
    try ztx.closePath();
    try ztx.fill();
}
