const std = @import("std");

const goose = @import("goose");
const GStr = goose.core.value.GStr;
const GVariant = goose.core.value.GVariant;

const Context = @import("../../Context.zig");
const tray = @import("../tray.zig");

const watcher_name = "org.kde.StatusNotifierWatcher";
const watcher_path = "/StatusNotifierWatcher";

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
        const gpa = tray.gpa;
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
        try registered_signal.trigger(tray.conn, GStr.new(item));
        tray.changed = true;
    }

    pub fn RegisterStatusNotifierHost(_: *Watcher, _: GStr) void {}
};

pub fn init(ctx: Context) !void {
    const conn = tray.conn;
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
        const proxy = goose.proxy.Proxy.init(conn, watcher_name, watcher_path, watcher_name);
        var result = try proxy.call("RegisterStatusNotifierHost", .{GStr.new(host)});
        result.deinit();

        try conn.addMatch("type='signal',sender='" ++ watcher_name ++ "',interface='" ++ watcher_name ++ "'");
        try conn.registerSignalHandler(watcher_name, "StatusNotifierItemRegistered", &tray.setFlag, &tray.changed);
        try conn.registerSignalHandler(watcher_name, "StatusNotifierItemUnregistered", &tray.setFlag, &tray.changed);
        try conn.addMatch("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ watcher_name ++ "'");
    }
    try conn.registerSignalHandler("org.freedesktop.DBus", "NameOwnerChanged", &onNameOwnerChanged, null);
}

pub fn items(alloc: std.mem.Allocator) ![]const GStr {
    var list: std.ArrayList(GStr) = .empty;
    if (watching) {
        for (registered.items) |item| try list.append(alloc, GStr.new(try alloc.dupeSentinel(u8, item.s, 0)));
        return list.items;
    }

    const proxy = goose.proxy.Proxy.init(tray.conn, watcher_name, watcher_path, watcher_name);
    var result = try proxy.rawCall("org.freedesktop.DBus.Properties", "Get", .{ GStr.new(watcher_name), GStr.new("RegisteredStatusNotifierItems") });
    defer result.deinit();
    var decoder = result.reader();
    const value = try decoder.decodeAlloc(GVariant);
    const array = if (value == .variant) value.variant.* else value;
    if (array != .array) return &.{};

    for (array.array) |v| {
        if (v == .string) try list.append(alloc, GStr.new(try alloc.dupeSentinel(u8, v.string.s, 0)));
    }
    return list.items;
}

fn onNameOwnerChanged(_: ?*anyopaque, msg: goose.core.Message) void {
    const gpa = tray.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var decoder = goose.message.BodyDecoder.fromMessage(arena.allocator(), msg);
    const name = (decoder.decode(GStr) catch return).s;
    _ = decoder.decode(GStr) catch return;
    const owner = (decoder.decode(GStr) catch return).s;

    if (!watching) {
        tray.changed = true;
        return;
    }
    if (owner.len > 0) return;
    var i = registered.items.len;
    while (i > 0) {
        i -= 1;
        const item = registered.items[i];
        const slash = std.mem.indexOfScalar(u8, item.s, '/') orelse item.s.len;
        if (!std.mem.eql(u8, item.s[0..slash], name)) continue;
        unregistered_signal.trigger(tray.conn, item) catch {};
        gpa.free(item.s);
        _ = registered.orderedRemove(i);
        tray.changed = true;
    }
    if (watcher) |w| w.RegisteredStatusNotifierItems.value = registered.items;
}
