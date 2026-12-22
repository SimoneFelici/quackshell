const std = @import("std");

const goose = @import("goose");
const GPath = goose.core.value.GPath;
const GStr = goose.core.value.GStr;
const GVariant = goose.core.value.GVariant;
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

const Type = Config.Battery.Type;

const upower = "org.freedesktop.UPower";

const levels = [_][]const u8{
    glyphs.md_battery_alert_variant_outline,
    glyphs.md_battery_20,
    glyphs.md_battery_40,
    glyphs.md_battery_60,
    glyphs.md_battery_80,
    glyphs.md_battery,
};

const Device = struct {
    type: Type = .unknown,
    percentage: u8 = 0,
    charging: bool = false,
    position: usize = 0,
};

var conn: goose.Connection = undefined;
var devices: [16]Device = @splat(.{});
var count: usize = 0;

var changed = true;

pub fn init(ctx: Context) !void {
    conn = try goose.Connection.initWithBackend(ctx.gpa, .System, ctx.io, ctx.environ, .poll);

    try conn.addMatch("type='signal',sender='org.freedesktop.UPower',interface='org.freedesktop.UPower'");
    try conn.addMatch("type='signal',sender='org.freedesktop.UPower',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged'");
    try conn.registerSignalHandler(upower, "DeviceAdded", &onSignal, null);
    try conn.registerSignalHandler(upower, "DeviceRemoved", &onSignal, null);
    try conn.registerSignalHandler("org.freedesktop.DBus.Properties", "PropertiesChanged", &onSignal, null);

    try conn.addMatch("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.freedesktop.UPower'");
    try conn.registerSignalHandler("org.freedesktop.DBus", "NameOwnerChanged", &onSignal, null);
}

pub fn fd(_: Context) ?std.posix.fd_t {
    return conn.getFd();
}

pub fn update(ctx: Context) !?i32 {
    while (try conn.dispatch()) {}
    while (changed) {
        changed = false;
        try read(ctx);
        while (try conn.dispatch()) {}
    }
    return null;
}

pub fn draw(ctx: Context, ztx: ?*z2d.Context, _: *wl.Output, x: f64, y: f64) !?f64 {
    var width: ?f64 = null;
    for (devices[0..count]) |device| {
        const symbol = switch (device.type) {
            .battery => if (device.charging) glyphs.md_battery_charging else levels[if (device.percentage < 15) 0 else (@min(device.percentage, 100) + 10) / 20],
            .mouse => glyphs.md_mouse,
            .keyboard => glyphs.md_keyboard,
            .tablet => glyphs.md_tablet,
            .pen => glyphs.md_pen,
            .headphones => glyphs.md_headphones,
            .headset => glyphs.md_headset,
            .speakers => glyphs.md_speaker,
            .gaming_input => glyphs.md_google_controller,
            .phone => glyphs.md_cellphone,
            else => glyphs.md_battery,
        };
        var buf: [8]u8 = undefined;
        const str = try std.fmt.bufPrint(&buf, "{d}%", .{device.percentage});
        var pos = x + if (width) |w| w + 2 * unit(ctx) else 0;
        pos += try icon(ctx, ztx, symbol, pos, y) + unit(ctx);
        if (device.charging and device.type != .battery) pos += try icon(ctx, ztx, glyphs.md_battery_charging, pos, y) + unit(ctx);
        pos += try text(ctx, ztx, str, pos, y);
        width = pos - x;
    }
    return width;
}

fn onSignal(_: ?*anyopaque, _: goose.core.Message) void {
    changed = true;
}

fn read(ctx: Context) !void {
    const manager = goose.proxy.Proxy.init(&conn, upower, "/org/freedesktop/UPower", upower);
    var result = try manager.call("EnumerateDevices", .{});
    defer result.deinit();

    var new: [16]Device = @splat(.{});
    var n: usize = 0;
    for (try result.expect([]const GPath)) |path| {
        if (n == new.len) break;
        const dev = goose.proxy.Proxy.init(&conn, upower, path.s, "org.freedesktop.UPower.Device");
        var reply = dev.rawCall("org.freedesktop.DBus.Properties", "GetAll", .{GStr.new(dev.interface)}) catch continue;
        defer reply.deinit();
        var decoder = reply.reader();
        const props = decoder.decodeAlloc(std.StringHashMap(GVariant)) catch continue;

        const kind: Type = @fromBackingInt((props.get("Type") orelse continue).uint32);
        if (kind == .line_power) continue;
        const position = switch (ctx.config.battery.types) {
            .all => @backingInt(kind),
            .specific => |types| std.mem.indexOfScalar(Type, types, kind) orelse continue,
        };
        if (kind == .battery and !(props.get("IsPresent") orelse continue).boolean) continue;
        const percentage = props.get("Percentage") orelse continue;
        const state = props.get("State") orelse continue;

        new[n] = .{
            .type = kind,
            .percentage = @intFromFloat(@round(percentage.double)),
            .charging = state.uint32 == 1,
            .position = position,
        };
        n += 1;
    }

    std.mem.sort(Device, new[0..n], {}, struct {
        fn lessThan(_: void, a: Device, b: Device) bool {
            return a.position < b.position;
        }
    }.lessThan);

    if (n != count or !std.meta.eql(new, devices)) {
        devices = new;
        count = n;
        modules.redraw_module = true;
    }
}
