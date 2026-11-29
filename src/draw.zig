const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");

const Config = @import("Config.zig");
const Context = @import("Context.zig");
const modules = @import("modules.zig");

pub fn background(ctx: Context, ztx: *z2d.Context, w: f64, h: f64) !void {
    ztx.setSourceToPixel(.{ .argb = ctx.config.background.multiply() });
    try rect(ztx, 0, 0, w, h, @floatFromInt(ctx.config.rounding));
}

pub fn zones(ctx: Context, ztx: *z2d.Context, output: *wl.Output, w: f64, h: f64) void {
    ztx.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });

    const fe = ctx.font.extents(ctx.config.font_size);
    const y = (h - (@abs(fe.ascender) + @abs(fe.descender))) / 2;
    const center = ctx.config.center;
    const right = ctx.config.right;

    _ = zone(ctx, ztx, output, ctx.config.left, 0, y, h);
    _ = zone(ctx, ztx, output, center, (w - zone(ctx, null, output, center, 0, y, h)) / 2, y, h);
    _ = zone(ctx, ztx, output, right, w - zone(ctx, null, output, right, 0, y, h), y, h);
}

/// Draw modules of a zone and return the width
/// If NULL returns the width
fn zone(ctx: Context, ztx: ?*z2d.Context, output: *wl.Output, zone_modules: []const Config.Module, start: f64, y: f64, h: f64) f64 {
    const pad = ctx.config.padding;
    const gap: f64 = if (ctx.config.style == .islands) @floatFromInt(ctx.config.gaps) else 0;
    var x = start;
    var empty = true;
    for (zone_modules) |module| {
        const pos = if (empty) x else x + gap;
        const w = (modules.draw(ctx, ztx, output, module, pos + pad, y) catch |err| blk: {
            std.log.err("module {t}: {t}", .{ module, err });
            break :blk null;
        }) orelse continue;

        // Island behind the module: dst_over only paints where nothing is drawn yet
        if (ztx) |z| if (ctx.config.style == .islands) {
            z.setOperator(.dst_over);
            z.setSourceToPixel(.{ .argb = ctx.config.background.multiply() });
            rect(z, pos, 0, w + 2 * pad, h, @floatFromInt(ctx.config.rounding)) catch {};
            z.setOperator(.src_over);
            z.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });
        };

        x = pos + w + 2 * pad;
        empty = false;
    }
    return x - start;
}

/// Embedded Nerd Font Symbols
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
    const top = y + @abs(ctx.font.extents(size).ascender) - @abs(icons.font.extents(size).ascender);
    return text(icons, ztx, str, x, top);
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
