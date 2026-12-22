const std = @import("std");

const goose = @import("goose");
const GStr = goose.core.value.GStr;
const GVariant = goose.core.value.GVariant;
const z2d = @import("z2d");
const glyphs = @import("nerd_symbols").glyphs;

const Context = @import("../../Context.zig");
const Event = @import("../../input.zig").Event;
const modules = @import("../../modules.zig");
const background = @import("../../draw.zig").background;
const icon = @import("../../draw.zig").icon;
const rect = @import("../../draw.zig").rect;
const text = @import("../../draw.zig").text;
const textHeight = @import("../../draw.zig").textHeight;
const unit = @import("../../draw.zig").unit;
const tray = @import("../tray.zig");

const interface = "com.canonical.dbusmenu";

const Kind = enum { item, separator, submenu };

const Entry = struct {
    id: i32,
    parent: i32,
    depth: u32,
    label: []const u8,
    kind: Kind,
    enabled: bool,
    checked: ?bool,
};

var opened: ?struct { name: [:0]const u8, path: [:0]const u8, entries: []Entry } = null;
var arena: std.heap.ArenaAllocator = undefined;
var changed = false;
var expanded: i32 = 0;
var hovered: ?usize = null;

pub fn init() !void {
    arena = .init(tray.gpa);
    try tray.conn.addMatch("type='signal',interface='" ++ interface ++ "'");
    inline for (.{ "LayoutUpdated", "ItemsPropertiesUpdated" }) |member| {
        try tray.conn.registerSignalHandler(interface, member, &tray.setFlag, &changed);
    }
}

pub fn update() void {
    if (!changed) return;
    changed = false;
    const o = opened orelse return;
    read(o.name, o.path) catch |err| std.log.warn("tray: {s}{s}: {t}", .{ o.name, o.path, err });
}

pub fn show(bus_name: []const u8, path: []const u8) void {
    close();
    _ = arena.reset(.retain_capacity);
    const alloc = arena.allocator();
    const name = alloc.dupeSentinel(u8, bus_name, 0) catch return;
    const menu_path = alloc.dupeSentinel(u8, path, 0) catch return;
    aboutToShow(name, menu_path, 0);
    read(name, menu_path) catch |err| std.log.warn("tray: {s}{s}: {t}", .{ name, menu_path, err });
}

pub fn draw(ctx: Context, ztx: ?*z2d.Context) !?[2]f64 {
    const o = opened orelse return null;
    const pad = ctx.config.padding;
    const toggles = for (o.entries) |e| {
        if (visible(o.entries, e) and e.checked != null) break true;
    } else false;
    const check = if (toggles) try icon(ctx, null, glyphs.md_check, 0, 0) + unit(ctx) else 0;
    const arrow = try icon(ctx, null, glyphs.md_chevron_down, 0, 0) + 2 * unit(ctx);

    var w: f64 = 0;
    var h: f64 = pad;
    for (o.entries) |e| {
        if (!visible(o.entries, e)) continue;
        h += rowHeight(ctx, e.kind);
        if (e.kind != .separator) w = @max(w, indent(ctx, e) + check + try text(ctx, null, e.label, 0, 0) + if (e.kind == .submenu) arrow else 0);
    }
    w += 2 * pad;
    const z = ztx orelse return .{ w, h };

    try background(ctx, z, w, h);
    var y = pad / 2;
    for (o.entries, 0..) |e, i| {
        if (!visible(o.entries, e)) continue;
        if (hovered != null and hovered.? == i) {
            z.setSourceToPixel(.{ .argb = tray.highlight(ctx) });
            try rect(z, pad / 2, y, w - pad, rowHeight(ctx, e.kind), unit(ctx));
        }
        var color = ctx.config.foreground;
        if (!e.enabled) color.a /= 2;
        z.setSourceToPixel(.{ .argb = color.multiply() });
        if (e.kind == .separator) {
            try rect(z, pad, @round(y + unit(ctx)), w - 2 * pad, 1, 0);
        } else {
            const x = pad + indent(ctx, e);
            if (e.checked == true) _ = try icon(ctx, z, glyphs.md_check, x, y + unit(ctx) / 2);
            _ = try text(ctx, z, e.label, x + check, y + unit(ctx) / 2);
            if (e.kind == .submenu) {
                const chevron = if (open(o.entries, e.id)) glyphs.md_chevron_down else glyphs.md_chevron_right;
                _ = try icon(ctx, z, chevron, w - pad - try icon(ctx, null, chevron, 0, 0), y + unit(ctx) / 2);
            }
        }
        y += rowHeight(ctx, e.kind);
    }
    return .{ w, h };
}

pub fn input(ctx: Context, event: Event, _: f64, y: f64) void {
    const o = opened orelse return;
    if (event != .left) return close();
    const e = o.entries[entryAt(ctx, y) orelse return];
    if (e.kind == .separator or !e.enabled) return;
    if (e.kind == .item) {
        const proxy = goose.proxy.Proxy.init(tray.conn, o.name, o.path, interface);
        var result = proxy.call("Event", .{ e.id, GStr.new("clicked"), GVariant{ .int32 = 0 }, @as(u32, 0) }) catch null;
        if (result) |*r| r.deinit();
        return close();
    }
    if (open(o.entries, e.id)) {
        expanded = e.parent;
    } else {
        aboutToShow(o.name, o.path, e.id);
        expanded = e.id;
    }
    hovered = null;
    modules.redraw_menu = true;
}

pub fn hover(ctx: Context, y: ?f64) bool {
    const o = opened orelse return false;
    const index = if (y) |v| entryAt(ctx, v) else null;
    const clickable = if (index) |i| o.entries[i].kind != .separator and o.entries[i].enabled else false;
    const entry = if (clickable) index else null;
    if (!std.meta.eql(entry, hovered)) {
        hovered = entry;
        modules.redraw_menu = true;
    }
    return clickable;
}

pub fn close() void {
    opened = null;
    expanded = 0;
    hovered = null;
    modules.redraw_menu = true;
}

fn read(name: [:0]const u8, path: [:0]const u8) !void {
    const proxy = goose.proxy.Proxy.init(tray.conn, name, path, interface);
    var result = try proxy.call("GetLayout", .{ @as(i32, 0), @as(i32, -1), @as([]const GStr, &.{}) });
    defer result.deinit();
    var decoder = result.reader();
    _ = try decoder.decode(u32);
    const root = try decoder.decodeAlloc(struct { id: i32, props: std.StringHashMap(GVariant), children: []GVariant });

    var entries: std.ArrayList(Entry) = .empty;
    try addEntries(arena.allocator(), &entries, root.children, 0, 0);
    opened = .{ .name = name, .path = path, .entries = entries.items };
    if (find(entries.items, expanded) == null) expanded = 0;
    hovered = null;
    modules.redraw_menu = true;
}

fn aboutToShow(name: [:0]const u8, path: [:0]const u8, id: i32) void {
    const proxy = goose.proxy.Proxy.init(tray.conn, name, path, interface);
    var result = proxy.call("AboutToShow", .{id}) catch return;
    result.deinit();
}

fn find(entries: []const Entry, id: i32) ?Entry {
    for (entries) |e| {
        if (e.id == id and e.kind == .submenu) return e;
    }
    return null;
}

fn open(entries: []const Entry, id: i32) bool {
    var current = expanded;
    while (current != 0) : (current = (find(entries, current) orelse return false).parent) {
        if (current == id) return true;
    }
    return false;
}

fn visible(entries: []const Entry, e: Entry) bool {
    return e.parent == 0 or open(entries, e.parent);
}

fn indent(ctx: Context, e: Entry) f64 {
    return @as(f64, @floatFromInt(e.depth)) * 4 * unit(ctx);
}

fn addEntries(alloc: std.mem.Allocator, entries: *std.ArrayList(Entry), children: []GVariant, parent: i32, depth: u32) !void {
    const first = entries.items.len;
    for (children) |child| {
        const node = tray.unwrap(child);
        if (node != .tuple or node.tuple.len != 3) continue;
        const id = tray.unwrap(node.tuple[0]);
        const props = tray.unwrap(node.tuple[1]);
        const kids = tray.unwrap(node.tuple[2]);
        if (id != .int32 or props != .dict or kids != .array) continue;
        if (!tray.boolean(props.dict, "visible", true)) continue;

        const separator = std.mem.eql(u8, tray.string(props.dict, "type"), "separator");
        if (separator and (entries.items.len == first or entries.getLast().kind == .separator)) continue;

        const state = tray.unwrap(props.dict.get("toggle-state") orelse GVariant{ .int32 = 0 });
        try entries.append(alloc, .{
            .id = id.int32,
            .parent = parent,
            .depth = depth,
            .label = try label(alloc, tray.string(props.dict, "label")),
            .kind = if (separator)
                .separator
            else if (std.mem.eql(u8, tray.string(props.dict, "children-display"), "submenu"))
                .submenu
            else
                .item,
            .enabled = tray.boolean(props.dict, "enabled", true),
            .checked = if (tray.string(props.dict, "toggle-type").len > 0) state == .int32 and state.int32 == 1 else null,
        });
        try addEntries(alloc, entries, kids.array, id.int32, depth + 1);
    }
    if (entries.items.len > first and entries.getLast().kind == .separator) _ = entries.pop();
}

fn label(alloc: std.mem.Allocator, str: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(alloc, str.len);
    var i: usize = 0;
    while (i < str.len) : (i += 1) {
        if (str[i] == '_') {
            i += 1;
            if (i == str.len) break;
        }
        out.appendAssumeCapacity(str[i]);
    }
    return out.items;
}

fn entryAt(ctx: Context, y: f64) ?usize {
    const o = opened orelse return null;
    var bottom = ctx.config.padding / 2;
    for (o.entries, 0..) |e, i| {
        if (!visible(o.entries, e)) continue;
        bottom += rowHeight(ctx, e.kind);
        if (y < bottom) return i;
    }
    return null;
}

fn rowHeight(ctx: Context, kind: Kind) f64 {
    return if (kind == .separator) 2 * unit(ctx) else textHeight(ctx) + unit(ctx);
}
