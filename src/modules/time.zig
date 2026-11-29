const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");
const zeit = @import("zeit");

const Context = @import("../Context.zig");
const modules = @import("../modules.zig");
const text = @import("../draw.zig").text;

var timezone: zeit.TimeZone = undefined;
var buf: [64]u8 = undefined;
var len: usize = 0;

pub fn init(ctx: Context) !void {
    timezone = try zeit.local(ctx.arena, ctx.io, .{});
}

/// Formats the time, redraws if it changed, returns the milliseconds until the next second or minute
pub fn update(ctx: Context) !?i32 {
    var new: [64]u8 = undefined;
    const now = zeit.instant(.{ .now = ctx.io }, &timezone);
    var writer = std.Io.Writer.fixed(&new);
    try now.time().strftime(&writer, ctx.config.time.format);

    const str = writer.buffered();
    if (!std.mem.eql(u8, str, buf[0..len])) {
        @memcpy(buf[0..str.len], str);
        len = str.len;
        modules.redraw = true;
    }

    const fmt = ctx.config.time.format;
    const seconds = std.mem.indexOf(u8, fmt, "%S") != null or std.mem.indexOf(u8, fmt, "%T") != null;
    const step: i64 = if (seconds) 1_000 else 60_000;
    const ms = std.Io.Clock.now(.real, ctx.io).toMilliseconds();
    return @intCast(step - @mod(ms, step));
}

pub fn draw(ctx: Context, ztx: ?*z2d.Context, _: *wl.Output, x: f64, y: f64) !?f64 {
    return try text(ctx, ztx, buf[0..len], x, y);
}
