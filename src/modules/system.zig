const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");
const glyphs = @import("nerd_symbols").glyphs;

const Config = @import("../Config.zig");
const Context = @import("../Context.zig");
const modules = @import("../modules.zig");
const text = @import("../draw.zig").text;
const icon = @import("../draw.zig").icon;
const unit = @import("../draw.zig").unit;
const Event = @import("../input.zig").Event;
const run = @import("../input.zig").run;

const Indicator = Config.System.Indicator;

const sensors = [_][]const u8{ "coretemp", "k10temp", "zenpower", "cpu_thermal" };

const icons: std.EnumArray(Indicator, []const u8) = .init(.{
    .cpu = glyphs.fa_microchip,
    .memory = glyphs.fa_memory,
    .temperature = glyphs.fa_thermometer_half,
    .download = glyphs.fa_arrow_down,
    .upload = glyphs.fa_arrow_up,
});

const Net = struct { rx: u64, tx: u64 };

var values: std.EnumArray(Indicator, ?u64) = .initFill(null);
var next: i64 = 0;

var cpu_total: u64 = 0;
var cpu_idle: u64 = 0;
var sensor: ?[]const u8 = null;
var net_prev: ?Net = null;
var net_time: i64 = 0;

pub fn init(ctx: Context) !void {
    const now = std.Io.Clock.now(.real, ctx.io).toMilliseconds();
    _ = try cpu(ctx);
    _ = try network(ctx, now);

    search: for (0..64) |i| {
        var path: [64]u8 = undefined;
        var buf: [32]u8 = undefined;
        const name_path = try std.fmt.bufPrint(&path, "/sys/class/hwmon/hwmon{d}/name", .{i});
        const name = std.Io.Dir.cwd().readFile(ctx.io, name_path, &buf) catch continue;
        for (sensors) |s| {
            if (std.mem.eql(u8, std.mem.trim(u8, name, "\n"), s)) {
                sensor = try std.fmt.allocPrint(ctx.arena, "/sys/class/hwmon/hwmon{d}/temp1_input", .{i});
                break :search;
            }
        }
    }

    next = now + 250;
}

pub fn update(ctx: Context) !?i32 {
    const config = ctx.config.system;
    const interval: i64 = config.interval;
    const now = std.Io.Clock.now(.real, ctx.io).toMilliseconds();
    if (now >= next or next - now > interval) {
        next = now - @mod(now, interval) + interval;

        const net = for (config.indicators) |indicator| {
            if (indicator == .download or indicator == .upload) break try network(ctx, now);
        } else null;

        for (config.indicators) |indicator| {
            const value: ?u64 = switch (indicator) {
                .cpu => try cpu(ctx),
                .memory => try memory(ctx),
                .temperature => if (sensor) |path| blk: {
                    var buf: [16]u8 = undefined;
                    const millis = std.mem.trim(u8, try std.Io.Dir.cwd().readFile(ctx.io, path, &buf), "\n");
                    break :blk (try std.fmt.parseInt(u64, millis, 10) + 500) / 1000;
                } else null,
                .download => if (net) |n| n.rx else null,
                .upload => if (net) |n| n.tx else null,
            };
            if (!std.meta.eql(values.get(indicator), value)) {
                values.set(indicator, value);
                modules.redraw_module = true;
            }
        }
    }
    return @intCast(next - now);
}

pub fn draw(ctx: Context, ztx: ?*z2d.Context, _: *wl.Output, x: f64, y: f64) !?f64 {
    const config = ctx.config.system;
    var width: ?f64 = null;
    for (config.indicators) |indicator| {
        const value = values.get(indicator) orelse continue;
        var buf: [32]u8 = undefined;
        const str = switch (indicator) {
            .cpu, .memory => try std.fmt.bufPrint(&buf, "{d}%", .{value}),
            .temperature => try std.fmt.bufPrint(&buf, "{d}°C", .{value}),
            .download, .upload => if (value < 1024 * 1024)
                try std.fmt.bufPrint(&buf, "{d}KB/s", .{value / 1024})
            else
                try std.fmt.bufPrint(&buf, "{d:.1}MB/s", .{@as(f64, @floatFromInt(value)) / (1024 * 1024)}),
        };
        var pos = x + if (width) |w| w + 2 * unit(ctx) else 0;
        pos += try icon(ctx, ztx, icons.get(indicator), pos, y) + unit(ctx);
        pos += try text(ctx, ztx, str, pos, y);
        width = pos - x;
    }
    return width;
}

fn cpu(ctx: Context) !u64 {
    var buf: [256]u8 = undefined;
    const data = try std.Io.Dir.cwd().readFile(ctx.io, "/proc/stat", &buf);

    var fields = std.mem.tokenizeScalar(u8, data, ' ');
    _ = fields.next();
    var total: u64 = 0;
    var idle: u64 = 0;
    for (0..8) |i| {
        const value = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStat, 10);
        total += value;
        if (i == 3 or i == 4) idle += value;
    }

    const d_total = total -| cpu_total;
    const d_idle = idle -| cpu_idle;
    cpu_total = total;
    cpu_idle = idle;
    return if (d_total == 0) 0 else 100 * (d_total -| d_idle) / d_total;
}

fn memory(ctx: Context) !u64 {
    var buf: [256]u8 = undefined;
    const data = try std.Io.Dir.cwd().readFile(ctx.io, "/proc/meminfo", &buf);

    var total: ?u64 = null;
    var available: ?u64 = null;
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const key = fields.next() orelse continue;
        const value = fields.next() orelse continue;
        if (std.mem.eql(u8, key, "MemTotal:")) total = try std.fmt.parseInt(u64, value, 10);
        if (std.mem.eql(u8, key, "MemAvailable:")) available = try std.fmt.parseInt(u64, value, 10);
    }
    const t = total orelse return error.NoMemTotal;
    const a = available orelse return error.NoMemAvailable;
    return 100 * (t - a) / t;
}

fn network(ctx: Context, now: i64) !?Net {
    const iface = ctx.config.system.interface orelse return null;
    var buf: [4096]u8 = undefined;
    const devs = try std.Io.Dir.cwd().readFile(ctx.io, "/proc/net/dev", &buf);

    var lines = std.mem.tokenizeScalar(u8, devs, '\n');
    const cur: Net = while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " "), iface)) continue;
        var fields = std.mem.tokenizeScalar(u8, line[colon + 1 ..], ' ');
        const rx = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidNetDev, 10);
        for (0..7) |_| _ = fields.next();
        const tx = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidNetDev, 10);
        break .{ .rx = rx, .tx = tx };
    } else return null;

    const prev = net_prev;
    const elapsed = now - net_time;
    net_prev = cur;
    net_time = now;

    const p = prev orelse return null;
    if (cur.rx < p.rx or cur.tx < p.tx or elapsed <= 0) return null;
    const ms: u64 = @intCast(elapsed);
    return .{ .rx = (cur.rx - p.rx) * 1000 / ms, .tx = (cur.tx - p.tx) * 1000 / ms };
}

pub fn clickable(ctx: Context) bool {
    return ctx.config.system.command != null;
}

pub fn input(ctx: Context, ev: Event, _: *wl.Output, _: f64) void {
    const command = ctx.config.system.command orelse return;
    if (ev == .left) run(ctx, command);
}
