const std = @import("std");

const z2d = @import("z2d");

const Context = @import("Context.zig");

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
        const file = try z2d.font.File.loadBuffer(@import("nerd_symbols").font);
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
