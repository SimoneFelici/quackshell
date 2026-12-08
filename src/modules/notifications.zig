const std = @import("std");

const goose = @import("goose");
const known_folders = @import("known_folders");
const GStr = goose.core.value.GStr;
const GVariant = goose.core.value.GVariant;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;
const z2d = @import("z2d");
const zigimg = @import("zigimg");

const Config = @import("../Config.zig");
const Context = @import("../Context.zig");
const input = @import("../input.zig");
const Event = input.Event;
const modules = @import("../modules.zig");
const text = @import("../draw.zig").text;
const icon = @import("../draw.zig").icon;
const textHeight = @import("../draw.zig").textHeight;
const unit = @import("../draw.zig").unit;
const rect = @import("../draw.zig").rect;

const name = "org.freedesktop.Notifications";
const path = "/org/freedesktop/Notifications";

const width = 20;
const default_icon = "\u{f009a}";
const max_size = 128;
const sizes = [_]u32{ 128, 96, 64, 256, 48, 512, 32, 24, 22, 16 };

const Notification = struct {
    arena: std.heap.ArenaAllocator,
    id: u32,
    summary: []const u8,
    body: []const u8,
    expires: ?i64,
    default: bool,
    image: ?Pixels,
};

const Pixels = struct {
    width: usize,
    height: usize,
    data: []z2d.pixel.ARGB,
};

var conn: goose.Connection = undefined;
var gpa: std.mem.Allocator = undefined;
var io: std.Io = undefined;
var config: Config.Notifications = undefined;
var data_dirs: []const []const u8 = &.{};
var next_id: u32 = 1;
var activation: ?*xdg.ActivationV1 = null;
/// The notification clicked while waiting for its activation token
var activating: u32 = 0;

var shown: std.ArrayList(Notification) = .empty;

var closed_signal: goose.Signal(struct { u32, u32 }) = .{ .name = "NotificationClosed", .interface = name, .path = path };
var action_signal: goose.Signal(struct { u32, GStr }) = .{ .name = "ActionInvoked", .interface = name, .path = path };
var token_signal: goose.Signal(struct { u32, GStr }) = .{ .name = "ActivationToken", .interface = name, .path = path };

const Reason = enum(u32) { expired = 1, dismissed = 2, closed = 3 };

const Server = struct {
    pub fn init(_: *goose.Connection, _: void) Server {
        return .{};
    }

    pub fn Notify(_: *Server, msg: goose.core.Message) !u32 {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var decoder = goose.message.BodyDecoder.fromMessage(arena.allocator(), msg);

        const app_name = try decoder.decode(GStr);
        const replaces_id = try decoder.decode(u32);
        const app_icon = try decoder.decode(GStr);
        const summary = try decoder.decode(GStr);
        const body = try decoder.decode(GStr);
        const actions = try decoder.decode([]const GStr);
        const hints = try decoder.decodeAlloc(std.StringHashMap(GVariant));
        const timeout = try decoder.decode(i32);

        const default = for (0..actions.len / 2) |i| {
            if (std.mem.eql(u8, actions[2 * i].s, "default")) break true;
        } else false;

        const critical = if (hints.get("urgency")) |u| u == .byte and u.byte == 2 else false;
        const ms: i64 = if (timeout >= 0) timeout else if (critical) 0 else config.timeout;
        const now = std.Io.Clock.now(.real, io).toMilliseconds();
        const expires: ?i64 = if (ms > 0) now + ms else null;

        var id = replaces_id;
        if (id == 0) {
            id = next_id;
            next_id += 1;
        }

        var entry: Notification = .{ .arena = .init(gpa), .id = id, .summary = &.{}, .body = &.{}, .expires = expires, .default = default, .image = null };
        errdefer entry.arena.deinit();
        const alloc = entry.arena.allocator();
        entry.summary = try alloc.dupe(u8, summary.s);
        entry.body = try alloc.dupe(u8, body.s);
        entry.image = try loadImage(alloc, hints, &.{ hint(hints, "image-path"), app_icon.s, hint(hints, "desktop-entry"), app_name.s });

        if (find(id)) |old| {
            shown.items[old].arena.deinit();
            shown.items[old] = entry;
        } else {
            try shown.insert(gpa, 0, entry);
        }
        modules.redraw_popup = true;
        return id;
    }

    pub fn CloseNotification(_: *Server, id: u32) !void {
        try close(id, .closed);
    }

    pub fn GetCapabilities(_: *Server) []const GStr {
        return &[_]GStr{ GStr.new("body"), GStr.new("actions") };
    }

    pub fn GetServerInformation(_: *Server) struct { GStr, GStr, GStr, GStr } {
        return .{ GStr.new("quackshell"), GStr.new("quackshell"), GStr.new("0.1"), GStr.new("1.3") };
    }
};

pub fn init(ctx: Context) !void {
    gpa = ctx.gpa;
    io = ctx.io;
    config = ctx.config.notifications;

    var dirs: std.ArrayList([]const u8) = .empty;
    if (try known_folders.getPath(ctx.io, ctx.arena, ctx.environ, .data)) |dir| try dirs.append(ctx.arena, dir);
    var system = std.mem.tokenizeScalar(u8, ctx.environ.get("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share", ':');
    while (system.next()) |dir| try dirs.append(ctx.arena, dir);
    data_dirs = dirs.items;
    conn = try goose.Connection.initWithBackend(ctx.gpa, .Session, ctx.io, ctx.environ, .poll);

    const bus = goose.proxy.Proxy.init(&conn, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus");
    var result = try bus.call("RequestName", .{ GStr.new(name), @as(u32, 4) });
    defer result.deinit();
    if (try result.expect(u32) != 1) return error.NotificationDaemonRunning;

    try conn.registerObject(Server, name, path, {});
}

pub fn bind(_: Context, registry: *wl.Registry, id: u32, interface: [*:0]const u8, version: u32) void {
    if (std.mem.orderZ(u8, interface, xdg.ActivationV1.interface.name) != .eq) return;
    activation = registry.bind(id, xdg.ActivationV1, @min(version, 1)) catch return;
}

pub fn fd(_: Context) ?std.posix.fd_t {
    return conn.getFd();
}

pub fn update(ctx: Context) !?i32 {
    while (try conn.dispatch()) {}

    const now = std.Io.Clock.now(.real, ctx.io).toMilliseconds();
    var next: ?i64 = null;
    var i = shown.items.len;
    while (i > 0) {
        i -= 1;
        const n = shown.items[i];
        const expires = n.expires orelse continue;
        if (expires <= now) {
            try close(n.id, .expired);
        } else {
            next = if (next) |t| @min(t, expires) else expires;
        }
    }
    return if (next) |t| @intCast(t - now) else null;
}

pub fn draw(_: Context, _: ?*z2d.Context, _: *wl.Output, _: f64, _: f64) !?f64 {
    return null;
}

pub fn popup(ctx: Context, ztx: ?*z2d.Context) !?[2]f64 {
    if (shown.items.len == 0) return null;
    if (ztx) |z| z.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });

    var y: f64 = 0;
    for (shown.items, 0..) |n, i| {
        if (i > 0) y += 2 * unit(ctx);
        y = try notification(ctx, ztx, n, y);
    }
    return .{ width * ctx.config.font_size, y };
}

pub fn popupInput(ctx: Context, event: Event, _: f64, y: f64) void {
    var top: f64 = 0;
    const n = for (shown.items) |item| {
        const bottom = notification(ctx, null, item, top) catch return;
        if (y < bottom) break item;
        top = bottom + 2 * unit(ctx);
    } else return;

    switch (event) {
        .left => {
            // With a token the app can bring its window to the front, the action is sent when it arrives
            if (n.default and requestToken(n.id)) return;
            if (n.default) action_signal.trigger(&conn, .{ n.id, GStr.new("default") }) catch {};
            close(n.id, .dismissed) catch {};
        },
        .right => close(n.id, .dismissed) catch {},
        .middle => {},
    }
}

fn notification(ctx: Context, ztx: ?*z2d.Context, n: Notification, top: f64) !f64 {
    const pad = ctx.config.padding;
    const w = width * ctx.config.font_size;
    const image = try drawImage(ctx, ztx, n.image, pad, top + pad);
    const x = pad + image + 2 * unit(ctx);
    var y = try paragraph(ctx, ztx, n.summary, x, top + pad, w - x - pad, 0);
    y = try paragraph(ctx, ztx, n.body, x, y, w - x - pad, ctx.config.notifications.lines);
    y = @max(y, top + pad + image) + pad;

    if (ztx) |z| {
        z.setOperator(.dst_over);
        z.setSourceToPixel(.{ .argb = ctx.config.background.multiply() });
        try rect(z, 0, top, w, y - top, @floatFromInt(ctx.config.rounding));
        z.setOperator(.src_over);
        z.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });
    }
    return y;
}

/// Draws the image and returns its width
/// If NULL returns the width
fn drawImage(ctx: Context, ztx: ?*z2d.Context, pixels: ?Pixels, x: f64, y: f64) !f64 {
    const p = pixels orelse return icon(ctx, ztx, default_icon, x, y);
    const size: usize = @intFromFloat(@round(2 * textHeight(ctx)));
    const z = ztx orelse return @floatFromInt(size);

    const w, const h = fitSize(p, size);
    var sfc = try z2d.Surface.init(.image_surface_argb, ctx.gpa, @intCast(w), @intCast(h));
    defer sfc.deinit(ctx.gpa);
    scale(p, std.mem.bytesAsSlice(z2d.pixel.ARGB, sfc.image_surface_argb.buf), w, h);
    const left = x + @as(f64, @floatFromInt(size - w)) / 2;
    const top = y + @as(f64, @floatFromInt(size - h)) / 2;
    z.surface.composite(&sfc, .src_over, @intFromFloat(left), @intFromFloat(top), .{});
    return @floatFromInt(size);
}

fn loadImage(alloc: std.mem.Allocator, hints: std.StringHashMap(GVariant), candidates: []const []const u8) !?Pixels {
    const original = (if (hints.get("image-data")) |v| try imageData(v) else null) orelse for (candidates) |c| {
        if (c.len == 0) continue;
        if (load(c) catch |err| blk: {
            std.log.warn("notifications: {s}: {t}", .{ c, err });
            break :blk null;
        }) |p| break p;
    } else return null;
    defer gpa.free(original.data);
    const w, const h = fitSize(original, @min(max_size, @max(original.width, original.height)));
    const data = try alloc.alloc(z2d.pixel.ARGB, w * h);
    scale(original, data, w, h);
    return .{ .width = w, .height = h, .data = data };
}

fn hint(hints: std.StringHashMap(GVariant), key: []const u8) []const u8 {
    const v = hints.get(key) orelse return "";
    return if (v == .string) v.string.s else "";
}

fn imageData(v: GVariant) !?Pixels {
    if (v != .tuple or v.tuple.len != 7) return null;
    const f = v.tuple;
    if (f[0] != .int32 or f[1] != .int32 or f[2] != .int32 or f[3] != .boolean or f[4] != .int32 or f[5] != .int32 or f[6] != .array) return null;

    const w = std.math.cast(usize, f[0].int32) orelse return null;
    const h = std.math.cast(usize, f[1].int32) orelse return null;
    const stride = std.math.cast(usize, f[2].int32) orelse return null;
    const channels: usize = if (f[3].boolean) 4 else 3;
    const bytes = f[6].array;
    if (w == 0 or h == 0 or f[4].int32 != 8 or std.math.cast(usize, f[5].int32) != channels) return null;
    if (stride < w * channels or bytes.len < stride * (h - 1) + w * channels or bytes[0] != .byte) return null;

    const data = try gpa.alloc(z2d.pixel.ARGB, w * h);
    for (0..h) |y| {
        for (0..w) |x| {
            const i = y * stride + x * channels;
            const px: z2d.pixel.ARGB = .{
                .r = bytes[i].byte,
                .g = bytes[i + 1].byte,
                .b = bytes[i + 2].byte,
                .a = if (channels == 4) bytes[i + 3].byte else 255,
            };
            data[y * w + x] = px.multiply();
        }
    }
    return .{ .width = w, .height = h, .data = data };
}

fn load(str: []const u8) !?Pixels {
    const file = if (std.mem.startsWith(u8, str, "file://")) str["file://".len..] else str;
    if (std.mem.startsWith(u8, file, "/")) return try loadFile(file);
    return loadName(file);
}

fn loadName(icon_name: []const u8) ?Pixels {
    var buffer: [4096]u8 = undefined;
    for (data_dirs) |dir| {
        for (sizes) |size| {
            const file = std.fmt.bufPrint(&buffer, "{s}/icons/hicolor/{d}x{d}/apps/{s}.png", .{ dir, size, size, icon_name }) catch continue;
            if (loadFile(file) catch null) |p| return p;
        }
        const svg = std.fmt.bufPrint(&buffer, "{s}/icons/hicolor/scalable/apps/{s}.svg", .{ dir, icon_name }) catch continue;
        if (loadFile(svg) catch null) |p| return p;
    }
    const file = std.fmt.bufPrint(&buffer, "/usr/share/pixmaps/{s}.png", .{icon_name}) catch return null;
    return loadFile(file) catch null;
}

/// PNG or JPEG
fn loadFile(file: []const u8) !Pixels {
    if (std.mem.endsWith(u8, file, ".svg")) return loadSvg(file);

    var buffer: [4096]u8 = undefined;
    var img = try zigimg.Image.fromFilePath(gpa, io, file, &buffer);
    defer img.deinit(gpa);
    try img.convert(gpa, .rgba32);

    const data = try gpa.alloc(z2d.pixel.ARGB, img.width * img.height);
    for (img.pixels.rgba32, data) |px, *d| {
        const argb: z2d.pixel.ARGB = .{ .r = px.r, .g = px.g, .b = px.b, .a = px.a };
        d.* = argb.multiply();
    }
    return .{ .width = img.width, .height = img.height, .data = data };
}

/// TODO: z2d plans a SVG renderer (https://github.com/vancluever/z2d)
fn loadSvg(_: []const u8) !Pixels {
    return error.SvgNotSupported;
}

fn fitSize(p: Pixels, size: usize) [2]usize {
    return .{
        @max(1, if (p.width >= p.height) size else size * p.width / p.height),
        @max(1, if (p.height >= p.width) size else size * p.height / p.width),
    };
}

fn scale(p: Pixels, out: []z2d.pixel.ARGB, w: usize, h: usize) void {
    for (0..h) |dy| {
        const y0 = dy * p.height / h;
        const y1 = @max(y0 + 1, (dy + 1) * p.height / h);
        for (0..w) |dx| {
            const x0 = dx * p.width / w;
            const x1 = @max(x0 + 1, (dx + 1) * p.width / w);
            var a: u32 = 0;
            var r: u32 = 0;
            var g: u32 = 0;
            var b: u32 = 0;
            for (y0..y1) |sy| {
                for (p.data[sy * p.width + x0 .. sy * p.width + x1]) |px| {
                    a += px.a;
                    r += px.r;
                    g += px.g;
                    b += px.b;
                }
            }
            const n: u32 = @intCast((x1 - x0) * (y1 - y0));
            out[dy * w + dx] = .{ .a = @intCast(a / n), .r = @intCast(r / n), .g = @intCast(g / n), .b = @intCast(b / n) };
        }
    }
}

/// Draws str wrapped at max_width
/// If NULL returns the y
fn paragraph(ctx: Context, ztx: ?*z2d.Context, str: []const u8, x: f64, y: f64, max_width: f64, max_rows: u32) !f64 {
    const space = try text(ctx, null, " ", 0, 0);
    var rows: u32 = 0;
    var row_x: f64 = 0;
    var lines = std.mem.splitScalar(u8, str, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        while (words.next()) |word| {
            var rest = word;
            while (rest.len > 0) {
                var part = rest;
                var w = try text(ctx, null, part, 0, 0);
                while (w > max_width) {
                    var end = part.len - 1;
                    while (end > 0 and part[end] & 0xC0 == 0x80) end -= 1;
                    if (end == 0) break;
                    part = part[0..end];
                    w = try text(ctx, null, part, 0, 0);
                }
                if (row_x > 0 and row_x + w > max_width) {
                    rows += 1;
                    row_x = 0;
                }
                if (max_rows > 0 and rows == max_rows) return y + @as(f64, @floatFromInt(rows)) * textHeight(ctx);
                if (ztx != null) _ = try text(ctx, ztx, part, x + row_x, y + @as(f64, @floatFromInt(rows)) * textHeight(ctx));
                row_x += w + space;
                rest = rest[part.len..];
                if (rest.len > 0) {
                    rows += 1;
                    row_x = 0;
                }
            }
        }
        if (row_x > 0) {
            rows += 1;
            row_x = 0;
        }
    }
    return y + @as(f64, @floatFromInt(rows)) * textHeight(ctx);
}

fn requestToken(id: u32) bool {
    const manager = activation orelse return false;
    const click = input.last_click orelse return false;
    const token = manager.getActivationToken() catch return false;
    token.setSerial(click.serial, click.seat);
    token.setSurface(click.surface);
    activating = id;
    token.setListener(*u32, tokenListener, &activating);
    token.commit();
    return true;
}

fn tokenListener(token: *xdg.ActivationTokenV1, event: xdg.ActivationTokenV1.Event, id: *u32) void {
    switch (event) {
        .done => |ev| {
            token_signal.trigger(&conn, .{ id.*, GStr.new(std.mem.span(ev.token)) }) catch {};
            action_signal.trigger(&conn, .{ id.*, GStr.new("default") }) catch {};
            close(id.*, .dismissed) catch {};
            token.destroy();
        },
    }
}

/// Remove notification
fn close(id: u32, reason: Reason) !void {
    const i = find(id) orelse return;
    var removed = shown.orderedRemove(i);
    removed.arena.deinit();
    modules.redraw_popup = true;
    try closed_signal.trigger(&conn, .{ id, @backingInt(reason) });
}

fn find(id: u32) ?usize {
    for (shown.items, 0..) |n, i| {
        if (n.id == id) return i;
    }
    return null;
}
