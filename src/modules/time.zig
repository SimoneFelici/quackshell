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

pub fn update(ctx: Context) !?i32 {
    const fmt = ctx.config.time.format;
    const now = zeit.instant(.{ .now = ctx.io }, &timezone);

    var new: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&new);
    try now.time().strftime(&writer, fmt);

    const str = writer.buffered();
    if (!std.mem.eql(u8, str, buf[0..len])) {
        @memcpy(buf[0..str.len], str);
        len = str.len;
        modules.redraw_module = true;
    }

    const seconds = for ([_][]const u8{ "%S", "%T", "%X", "%c", "%r", "%s" }) |i| {
        if (std.mem.indexOf(u8, fmt, i) != null) break true;
    } else false;
    const step: i128 = if (seconds) 1_000 else 60_000;
    return @intCast(step - @mod(now.milliTimestamp(), step));
}

pub fn draw(ctx: Context, ztx: ?*z2d.Context, _: *wl.Output, x: f64, y: f64) !?f64 {
    return try text(ctx, ztx, buf[0..len], x, y);
}
