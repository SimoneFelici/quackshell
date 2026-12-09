const std = @import("std");

const goose = @import("goose");
const GStr = goose.core.value.GStr;
const GVariant = goose.core.value.GVariant;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");

const Context = @import("../Context.zig");
const image = @import("../image.zig");
const Pixels = image.Pixels;
const modules = @import("../modules.zig");
const icon = @import("../draw.zig").icon;
const middle = @import("../draw.zig").middle;
const unit = @import("../draw.zig").unit;

const watcher_name = "org.kde.StatusNotifierWatcher";
const watcher_path = "/StatusNotifierWatcher";
const item_interface = "org.kde.StatusNotifierItem";

const default_icon = "\u{f01e5}";
const max_size = 64;

const Item = struct {
    image: ?Pixels,
};

var conn: goose.Connection = undefined;
var gpa: std.mem.Allocator = undefined;
var changed = true;

var items: std.ArrayList(Item) = .empty;
var items_arena: std.heap.ArenaAllocator = undefined;

var watching = false;
var registered: std.ArrayList(GStr) = .empty;
var watcher: ?*Watcher = null;

var registered_signal: goose.Signal(GStr) = .{ .name = "StatusNotifierItemRegistered", .interface = watcher_name, .path = watcher_path };
var unregistered_signal: goose.Signal(GStr) = .{ .name = "StatusNotifierItemUnregistered", .interface = watcher_name, .path = watcher_path };

const Watcher = struct {
    pub const INTERFACE_NAME = watcher_name;

    RegisteredStatusNotifierItems: goose.Property([]const GStr, .Read) = .{ .value = &.{} },
    IsStatusNotifierHostRegistered: goose.Property(bool, .Read) = .{ .value = true },
    ProtocolVersion: goose.Property(i32, .Read) = .{ .value = 0 },

    pub fn init(_: *goose.Connection, _: void) Watcher {
        return .{};
    }

    pub fn RegisterStatusNotifierItem(self: *Watcher, msg: goose.core.Message, service: GStr) !void {
        const sender = msg.header.getSender() orelse return error.NoSender;
        if (service.s.len == 0) return error.InvalidService;

        const item = if (service.s[0] == '/')
            try std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ sender, service.s }, 0)
        else if (std.mem.indexOfScalar(u8, service.s, '/') != null)
            try gpa.dupeSentinel(u8, service.s, 0)
        else
            try std.fmt.allocPrintSentinel(gpa, "{s}/StatusNotifierItem", .{service.s}, 0);

        for (registered.items) |r| {
            if (std.mem.eql(u8, r.s, item)) {
                gpa.free(item);
                return;
            }
        }
        try registered.append(gpa, GStr.new(item));
        self.RegisteredStatusNotifierItems.value = registered.items;
        watcher = self;
        try registered_signal.trigger(&conn, GStr.new(item));
        changed = true;
    }

    pub fn RegisterStatusNotifierHost(_: *Watcher, _: GStr) void {}
};

pub fn init(ctx: Context) !void {
    gpa = ctx.gpa;
    items_arena = .init(gpa);
    try image.init(ctx);
    conn = try goose.Connection.initWithBackend(ctx.gpa, .Session, ctx.io, ctx.environ, .poll);

    watching = true;
    conn.registerObject(Watcher, watcher_name, watcher_path, {}) catch |err| switch (err) {
        error.NameAlreadyExists => watching = false,
        else => return err,
    };
    if (watching) {
        try conn.addMatch("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged'");
    } else {
        const host = try std.fmt.allocPrintSentinel(ctx.arena, "org.kde.StatusNotifierHost-{d}", .{std.os.linux.getpid()}, 0);
        try conn.requestName(host);
        const proxy = goose.proxy.Proxy.init(&conn, watcher_name, watcher_path, watcher_name);
        var result = try proxy.call("RegisterStatusNotifierHost", .{GStr.new(host)});
        result.deinit();

        try conn.addMatch("type='signal',sender='" ++ watcher_name ++ "',interface='" ++ watcher_name ++ "'");
        try conn.registerSignalHandler(watcher_name, "StatusNotifierItemRegistered", &onSignal, null);
        try conn.registerSignalHandler(watcher_name, "StatusNotifierItemUnregistered", &onSignal, null);
        try conn.addMatch("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ watcher_name ++ "'");
    }
    try conn.registerSignalHandler("org.freedesktop.DBus", "NameOwnerChanged", &onNameOwnerChanged, null);

    try conn.addMatch("type='signal',interface='" ++ item_interface ++ "'");
    inline for (.{ "NewTitle", "NewIcon", "NewStatus" }) |member| {
        try conn.registerSignalHandler(item_interface, member, &onSignal, null);
    }
}

pub fn fd(_: Context) ?std.posix.fd_t {
    return conn.getFd();
}

pub fn update(_: Context) !?i32 {
    while (try conn.dispatch()) {}
    while (changed) {
        changed = false;
        try read();
        while (try conn.dispatch()) {}
    }
    return null;
}

pub fn draw(ctx: Context, ztx: ?*z2d.Context, _: *wl.Output, x: f64, y: f64) !?f64 {
    if (items.items.len == 0) return null;
    const size = @round(ctx.config.font_size);
    var pos = x;
    for (items.items, 0..) |item, i| {
        if (i > 0) pos += 2 * unit(ctx);
        const p = item.image orelse {
            pos += try icon(ctx, ztx, default_icon, pos, y);
            continue;
        };
        if (ztx) |z| try image.draw(z, p, pos, y + middle(ctx) - size / 2, @intFromFloat(size));
        pos += size;
    }
    return pos - x;
}

fn onSignal(_: ?*anyopaque, _: goose.core.Message) void {
    changed = true;
}

fn onNameOwnerChanged(_: ?*anyopaque, msg: goose.core.Message) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var decoder = goose.message.BodyDecoder.fromMessage(arena.allocator(), msg);
    const name = (decoder.decode(GStr) catch return).s;
    _ = decoder.decode(GStr) catch return; // old owner
    const owner = (decoder.decode(GStr) catch return).s;

    if (!watching) {
        changed = true;
        return;
    }
    if (owner.len > 0) return;
    var i = registered.items.len;
    while (i > 0) {
        i -= 1;
        const item = registered.items[i];
        if (!std.mem.eql(u8, bus(item.s), name)) continue;
        unregistered_signal.trigger(&conn, item) catch {};
        gpa.free(item.s);
        _ = registered.orderedRemove(i);
        changed = true;
    }
    if (watcher) |w| w.RegisteredStatusNotifierItems.value = registered.items;
}

fn read() !void {
    _ = items_arena.reset(.retain_capacity);
    items = .empty;
    const alloc = items_arena.allocator();

    const services: []const GStr = if (watching) registered.items else blk: {
        const proxy = goose.proxy.Proxy.init(&conn, watcher_name, watcher_path, watcher_name);
        var result = try proxy.rawCall("org.freedesktop.DBus.Properties", "Get", .{ GStr.new(watcher_name), GStr.new("RegisteredStatusNotifierItems") });
        defer result.deinit();
        var decoder = result.reader();
        const value = try decoder.decodeAlloc(GVariant);
        const array = if (value == .variant) value.variant.* else value;
        if (array != .array) break :blk &.{};

        var list: std.ArrayList(GStr) = .empty;
        for (array.array) |v| {
            if (v == .string) try list.append(alloc, GStr.new(try alloc.dupeSentinel(u8, v.string.s, 0)));
        }
        break :blk list.items;
    };

    for (services) |service| {
        const item = readItem(alloc, service.s) catch |err| {
            std.log.warn("tray: {s}: {t}", .{ service.s, err });
            continue;
        } orelse continue;
        try items.append(alloc, item);
    }
    modules.redraw_module = true;
}

fn readItem(alloc: std.mem.Allocator, service: []const u8) !?Item {
    const slash = std.mem.indexOfScalar(u8, service, '/') orelse service.len;
    const name = try alloc.dupeSentinel(u8, service[0..slash], 0);
    const path = try alloc.dupeSentinel(u8, if (slash < service.len) service[slash..] else "/StatusNotifierItem", 0);

    const proxy = goose.proxy.Proxy.init(&conn, name, path, item_interface);
    var result = try proxy.rawCall("org.freedesktop.DBus.Properties", "GetAll", .{GStr.new(item_interface)});
    defer result.deinit();
    var decoder = result.reader();
    const props = try decoder.decodeAlloc(std.StringHashMap(GVariant));

    if (std.mem.eql(u8, string(props, "Status"), "Passive")) return null;

    const icon_name = string(props, "IconName");
    const original = (image.load(icon_name, string(props, "IconThemePath")) catch |err| blk: {
        std.log.warn("tray: {s}: {t}", .{ icon_name, err });
        break :blk null;
    }) orelse if (props.get("IconPixmap")) |v| try pixmap(v) else null;
    const p = original orelse {
        std.log.warn("tray: {s}: no icon, defaulting to duck", .{service});
        return .{ .image = null };
    };
    defer gpa.free(p.data);
    return .{ .image = try image.shrink(alloc, p, max_size) };
}

fn pixmap(v: GVariant) !?Pixels {
    if (v != .array) return null;
    var largest: ?[]GVariant = null;
    for (v.array) |p| {
        if (p != .tuple or p.tuple.len != 3 or p.tuple[0] != .int32 or p.tuple[1] != .int32 or p.tuple[2] != .array) continue;
        if (largest == null or p.tuple[0].int32 > largest.?[0].int32) largest = p.tuple;
    }
    const f = largest orelse return null;

    const w = std.math.cast(usize, f[0].int32) orelse return null;
    const h = std.math.cast(usize, f[1].int32) orelse return null;
    const bytes = f[2].array;
    if (w == 0 or h == 0 or bytes.len < 4 * w * h or bytes[0] != .byte) return null;

    const data = try gpa.alloc(z2d.pixel.ARGB, w * h);
    for (data, 0..) |*d, i| {
        const px: z2d.pixel.ARGB = .{ .a = bytes[4 * i].byte, .r = bytes[4 * i + 1].byte, .g = bytes[4 * i + 2].byte, .b = bytes[4 * i + 3].byte };
        d.* = px.multiply();
    }
    return .{ .width = w, .height = h, .data = data };
}

fn string(props: std.StringHashMap(GVariant), key: []const u8) []const u8 {
    const v = props.get(key) orelse return "";
    return if (v == .string) v.string.s else "";
}

fn bus(service: []const u8) []const u8 {
    return service[0 .. std.mem.indexOfScalar(u8, service, '/') orelse service.len];
}
