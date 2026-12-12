const std = @import("std");

const goose = @import("goose");
const GStr = goose.core.value.GStr;
const GVariant = goose.core.value.GVariant;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");
const glyphs = @import("nerd_symbols").glyphs;

const Context = @import("../Context.zig");
const image = @import("../image.zig");
const Pixels = image.Pixels;
const Event = @import("../input.zig").Event;
const modules = @import("../modules.zig");
const icon = @import("../draw.zig").icon;
const middle = @import("../draw.zig").middle;
const rect = @import("../draw.zig").rect;
const unit = @import("../draw.zig").unit;
const dbusmenu = @import("tray/dbusmenu.zig");
const watcher = @import("tray/watcher.zig");

const item_interface = "org.kde.StatusNotifierItem";

const max_size = 64;

const Item = struct {
    arena: std.heap.ArenaAllocator,
    name: [:0]const u8,
    path: [:0]const u8,
    owner: []const u8,
    menu: [:0]const u8,
    item_is_menu: bool,
    image: ?Pixels,
    stale: bool = false,
};

pub var conn: goose.Connection = undefined;
pub var gpa: std.mem.Allocator = undefined;
pub var changed = true;
var stale = false;

var items: std.ArrayList(Item) = .empty;
var hovered: ?struct { output: *wl.Output, index: usize } = null;

pub const menu = dbusmenu.draw;
pub const menuInput = dbusmenu.input;
pub const menuHover = dbusmenu.hover;
pub const menuClose = dbusmenu.close;

pub fn init(ctx: Context) !void {
    gpa = ctx.gpa;
    try image.init(ctx);
    conn = try goose.Connection.initWithBackend(ctx.gpa, .Session, ctx.io, ctx.environ, .poll);
    try watcher.init(ctx);

    try conn.addMatch("type='signal',interface='" ++ item_interface ++ "'");
    inline for (.{ "NewTitle", "NewIcon", "NewStatus" }) |member| {
        try conn.registerSignalHandler(item_interface, member, &onItemSignal, null);
    }
    try dbusmenu.init();
}

pub fn fd(_: Context) ?std.posix.fd_t {
    return conn.getFd();
}

pub fn update(_: Context) !?i32 {
    while (try conn.dispatch()) {}
    while (changed or stale) {
        stale = false;
        if (changed) {
            changed = false;
            try read();
        } else {
            var i = items.items.len;
            while (i > 0) {
                i -= 1;
                if (items.items[i].stale) refresh(i);
            }
        }
        while (try conn.dispatch()) {}
    }
    dbusmenu.update();
    return null;
}

pub fn draw(ctx: Context, ztx: ?*z2d.Context, output: *wl.Output, x: f64, y: f64) !?f64 {
    if (items.items.len == 0) return null;
    const size = @round(ctx.config.font_size);
    var pos = x;
    for (items.items, 0..) |item, i| {
        if (i > 0) pos += 2 * unit(ctx);
        const w = itemWidth(ctx, item);
        const z = ztx orelse {
            pos += w;
            continue;
        };
        if (hovered != null and hovered.?.output == output and hovered.?.index == i) {
            z.setSourceToPixel(.{ .argb = highlight(ctx) });
            try rect(z, pos - unit(ctx), y + middle(ctx) - size / 2 - unit(ctx), w + 2 * unit(ctx), size + 2 * unit(ctx), unit(ctx));
            z.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });
        }
        if (item.image) |p| {
            try image.draw(z, p, pos, y + middle(ctx) - size / 2, @intFromFloat(size));
        } else {
            _ = try icon(ctx, z, glyphs.md_duck, pos, y);
        }
        pos += w;
    }
    return pos - x;
}

pub fn input(ctx: Context, event: Event, _: *wl.Output, x: f64) void {
    const item = items.items[itemAt(ctx, x) orelse return];

    switch (event) {
        .left => if (item.item_is_menu) openMenu(item) else activate(item, "Activate"),
        .middle => activate(item, "SecondaryActivate"),
        .right => openMenu(item),
    }
}

pub fn hover(ctx: Context, output: *wl.Output, x: ?f64) void {
    const index = if (x) |pos| itemAt(ctx, pos) else null;
    const same = if (hovered) |h| index != null and h.output == output and h.index == index.? else index == null;
    if (same) return;
    hovered = if (index) |i| .{ .output = output, .index = i } else null;
    modules.redraw_module = true;
}

pub fn setFlag(data: ?*anyopaque, _: goose.core.Message) void {
    const flag: *bool = @ptrCast(data.?);
    flag.* = true;
}

pub fn highlight(ctx: Context) z2d.pixel.ARGB {
    var color = ctx.config.foreground;
    color.a /= 6;
    return color.multiply();
}

pub fn string(props: std.StringHashMap(GVariant), key: []const u8) []const u8 {
    return switch (unwrap(props.get(key) orelse return "")) {
        .string => |s| s.s,
        .object_path => |o| o.s,
        else => "",
    };
}

pub fn boolean(props: std.StringHashMap(GVariant), key: []const u8, default: bool) bool {
    const v = unwrap(props.get(key) orelse return default);
    return if (v == .boolean) v.boolean else default;
}

pub fn unwrap(v: GVariant) GVariant {
    return if (v == .variant) v.variant.* else v;
}

fn activate(item: Item, method: [:0]const u8) void {
    const proxy = goose.proxy.Proxy.init(&conn, item.name, item.path, item_interface);
    var result = proxy.call(method, .{ @as(i32, 0), @as(i32, 0) }) catch return;
    result.deinit();
}

fn openMenu(item: Item) void {
    if (item.menu.len == 0) return activate(item, "ContextMenu");
    dbusmenu.show(item.name, item.menu);
}

fn itemAt(ctx: Context, x: f64) ?usize {
    var pos: f64 = 0;
    for (items.items, 0..) |item, i| {
        pos += itemWidth(ctx, item);
        if (x < pos + unit(ctx)) return i;
        pos += 2 * unit(ctx);
    }
    return null;
}

fn itemWidth(ctx: Context, item: Item) f64 {
    if (item.image != null) return @round(ctx.config.font_size);
    return icon(ctx, null, glyphs.md_duck, 0, 0) catch 0;
}

fn onItemSignal(_: ?*anyopaque, msg: goose.core.Message) void {
    const sender = msg.header.getSender() orelse return;
    const path = msg.header.getPath() orelse return;
    for (items.items) |*item| {
        if (std.mem.eql(u8, item.owner, sender) and std.mem.eql(u8, item.path, path)) {
            item.stale = true;
            stale = true;
            return;
        }
    }
    changed = true;
}

fn read() !void {
    for (items.items) |*item| item.arena.deinit();
    items.clearRetainingCapacity();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (try watcher.items(arena.allocator())) |service| {
        const slash = std.mem.indexOfScalar(u8, service.s, '/') orelse service.s.len;
        const path = if (slash < service.s.len) service.s[slash..] else "/StatusNotifierItem";
        const item = readItem(service.s[0..slash], path) catch |err| {
            std.log.warn("tray: {s}: {t}", .{ service.s, err });
            continue;
        } orelse continue;
        try items.append(gpa, item);
    }
    modules.redraw_module = true;
}

fn refresh(i: usize) void {
    const old = &items.items[i];
    old.stale = false;
    const fresh = readItem(old.name, old.path) catch |err| {
        std.log.warn("tray: {s}{s}: {t}", .{ old.name, old.path, err });
        return;
    };
    old.arena.deinit();
    if (fresh) |item| items.items[i] = item else _ = items.orderedRemove(i);
    modules.redraw_module = true;
}

fn readItem(bus_name: []const u8, object: []const u8) !?Item {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const name = try alloc.dupeSentinel(u8, bus_name, 0);
    const path = try alloc.dupeSentinel(u8, object, 0);

    const proxy = goose.proxy.Proxy.init(&conn, name, path, item_interface);
    var result = try proxy.rawCall("org.freedesktop.DBus.Properties", "GetAll", .{GStr.new(item_interface)});
    defer result.deinit();
    var decoder = result.reader();
    const props = try decoder.decodeAlloc(std.StringHashMap(GVariant));

    if (std.mem.eql(u8, string(props, "Status"), "Passive")) {
        arena.deinit();
        return null;
    }

    var item: Item = .{
        .arena = undefined,
        .name = name,
        .path = path,
        .owner = try uniqueName(alloc, name),
        .menu = try alloc.dupeSentinel(u8, string(props, "Menu"), 0),
        .item_is_menu = boolean(props, "ItemIsMenu", true),
        .image = null,
    };
    const icon_name = string(props, "IconName");
    const original = (image.load(icon_name, string(props, "IconThemePath")) catch |err| blk: {
        std.log.warn("tray: {s}: {t}", .{ icon_name, err });
        break :blk null;
    }) orelse if (props.get("IconPixmap")) |v| try pixmap(v) else null;
    if (original) |p| {
        defer gpa.free(p.data);
        item.image = try image.shrink(alloc, p, max_size);
    } else {
        std.log.warn("tray: {s}{s}: no icon, defaulting to duck", .{ name, path });
    }
    item.arena = arena;
    return item;
}

fn uniqueName(alloc: std.mem.Allocator, name: [:0]const u8) ![]const u8 {
    if (name.len == 0 or name[0] == ':') return name;
    const dbus = goose.proxy.Proxy.init(&conn, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus");
    var result = try dbus.call("GetNameOwner", .{GStr.new(name)});
    defer result.deinit();
    return alloc.dupe(u8, (try result.expect(GStr)).s);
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
