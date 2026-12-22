const std = @import("std");

const goose = @import("goose");
const GStr = goose.core.value.GStr;
const GVariant = goose.core.value.GVariant;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;
const z2d = @import("z2d");
const glyphs = @import("nerd_symbols").glyphs;
const build_options = @import("build_options");

const Config = @import("../Config.zig");
const Context = @import("../Context.zig");
const image = @import("../image.zig");
const session = @import("../session.zig");
const Pixels = image.Pixels;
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

const capabilities = [_]GStr{ GStr.new("body"), GStr.new("actions") };

const width = 20;
const max_size = 128;

const Notification = struct {
    arena: std.heap.ArenaAllocator,
    id: u32,
    summary: []const u8,
    body: []const u8,
    expires: ?i64,
    default: bool,
    image: ?Pixels,
};

var conn: *goose.Connection = undefined;
var gpa: std.mem.Allocator = undefined;
var io: std.Io = undefined;
var config: Config.Notifications = undefined;
var next_id: u32 = 1;
var activation: ?*xdg.ActivationV1 = null;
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
        const now = std.Io.Clock.now(.awake, io).toMilliseconds();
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
        return &capabilities;
    }

    pub fn GetServerInformation(_: *Server) struct { GStr, GStr, GStr, GStr } {
        return .{ GStr.new("quackshell"), GStr.new("quackshell"), GStr.new(build_options.version), GStr.new("1.3") };
    }
};

pub fn init(ctx: Context) !void {
    gpa = ctx.gpa;
    io = ctx.io;
    config = ctx.config.notifications;

    try image.init(ctx);
    conn = try session.connection(ctx);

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

    const now = std.Io.Clock.now(.awake, ctx.io).toMilliseconds();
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
    for (shown.items[0..@min(shown.items.len, config.visible)], 0..) |n, i| {
        if (i > 0) y += 2 * unit(ctx);
        y = try notification(ctx, ztx, n, y);
    }
    return .{ width * ctx.config.font_size, y };
}

pub fn popupInput(ctx: Context, event: Event, _: f64, y: f64) void {
    var top: f64 = 0;
    const n = for (shown.items[0..@min(shown.items.len, config.visible)]) |item| {
        const bottom = notification(ctx, null, item, top) catch return;
        if (y < bottom) break item;
        top = bottom + 2 * unit(ctx);
    } else return;

    switch (event) {
        .left => {
            if (n.default and requestToken(n.id)) return;
            if (n.default) action_signal.trigger(conn, .{ n.id, GStr.new("default") }) catch {};
            close(n.id, .dismissed) catch {};
        },
        .right => close(n.id, .dismissed) catch {},
        .middle => {},
    }
}

fn notification(ctx: Context, ztx: ?*z2d.Context, n: Notification, top: f64) !f64 {
    const pad = ctx.config.padding;
    const w = width * ctx.config.font_size;
    const size = try drawImage(ctx, ztx, n.image, pad, top + pad);
    const x = pad + size + 2 * unit(ctx);
    const text_w = w - x - pad;
    const lines = ctx.config.notifications.lines;
    const summary_h = try paragraph(ctx, null, n.summary, x, 0, text_w, 0);
    const text_h = try paragraph(ctx, null, n.body, x, summary_h, text_w, lines);
    const h = @max(text_h, size) + 2 * pad;

    if (ztx) |z| {
        const y = top + (h - text_h) / 2;
        _ = try paragraph(ctx, z, n.summary, x, y, text_w, 0);
        _ = try paragraph(ctx, z, n.body, x, y + summary_h, text_w, lines);

        z.setOperator(.dst_over);
        z.setSourceToPixel(.{ .argb = ctx.config.background.multiply() });
        try rect(z, 0, top, w, h, @floatFromInt(ctx.config.rounding));
        z.setOperator(.src_over);
        z.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });
    }
    return top + h;
}

/// Draws the image and returns its width
/// If NULL returns the width
fn drawImage(ctx: Context, ztx: ?*z2d.Context, pixels: ?Pixels, x: f64, y: f64) !f64 {
    const p = pixels orelse return icon(ctx, ztx, glyphs.md_bell, x, y);
    const size: usize = @intFromFloat(@round(2 * textHeight(ctx)));
    if (ztx) |z| try image.draw(z, p, x, y, size);
    return @floatFromInt(size);
}

fn loadImage(alloc: std.mem.Allocator, hints: std.StringHashMap(GVariant), candidates: []const []const u8) !?Pixels {
    const original = (if (hints.get("image-data")) |v| try imageData(v) else null) orelse for (candidates) |c| {
        if (c.len == 0) continue;
        if (image.load(c, "") catch |err| blk: {
            std.log.warn("notifications: {s}: {t}", .{ c, err });
            break :blk null;
        }) |p| break p;
    } else return null;
    defer gpa.free(original.data);
    return try image.shrink(alloc, original, max_size);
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
                if (w > max_width) {
                    part = rest[0..0];
                    while (part.len < rest.len) {
                        const len = std.unicode.utf8ByteSequenceLength(rest[part.len]) catch 1;
                        const longer = rest[0..@min(part.len + len, rest.len)];
                        const longer_w = try text(ctx, null, longer, 0, 0);
                        if (part.len > 0 and longer_w > max_width) break;
                        part = longer;
                        w = longer_w;
                    }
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
            token_signal.trigger(conn, .{ id.*, GStr.new(std.mem.span(ev.token)) }) catch {};
            action_signal.trigger(conn, .{ id.*, GStr.new("default") }) catch {};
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
    try closed_signal.trigger(conn, .{ id, @backingInt(reason) });
}

fn find(id: u32) ?usize {
    for (shown.items, 0..) |n, i| {
        if (n.id == id) return i;
    }
    return null;
}
