const std = @import("std");

const goose = @import("goose");
const GStr = goose.core.value.GStr;
const GVariant = goose.core.value.GVariant;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");

const Context = @import("../Context.zig");
const Event = @import("../input.zig").Event;
const modules = @import("../modules.zig");
const text = @import("../draw.zig").text;
const textHeight = @import("../draw.zig").textHeight;
const unit = @import("../draw.zig").unit;
const rect = @import("../draw.zig").rect;

const name = "org.freedesktop.Notifications";
const path = "/org/freedesktop/Notifications";

/// Width of the popup, in font sizes
const width = 20;
/// Milliseconds, when the app does not choose
const default_timeout = 5000;

const Notification = struct {
    id: u32,
    summary: []const u8,
    body: []const u8,
    /// Milliseconds of the real clock, null never expires
    expires: ?i64,
    /// The app has an action for a click on the notification
    default: bool,
};

var conn: goose.Connection = undefined;
var gpa: std.mem.Allocator = undefined;
var io: std.Io = undefined;
var next_id: u32 = 1;

/// Newest first
var shown: std.ArrayList(Notification) = .empty;

var closed_signal: goose.Signal(struct { u32, u32 }) = .{ .name = "NotificationClosed", .interface = name, .path = path };
var action_signal: goose.Signal(struct { u32, GStr }) = .{ .name = "ActionInvoked", .interface = name, .path = path };

/// Why a notification was closed, sent with NotificationClosed
const Reason = enum(u32) { expired = 1, dismissed = 2, closed = 3 };

/// org.freedesktop.Notifications, the methods are called by goose
const Server = struct {
    pub fn init(_: *goose.Connection, _: void) Server {
        return .{};
    }

    /// Decoded by hand, so everything the decoder allocates goes in one arena
    pub fn Notify(_: *Server, msg: goose.core.Message) !u32 {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var decoder = goose.message.BodyDecoder.fromMessage(arena.allocator(), msg);

        _ = try decoder.decode(GStr); // app_name
        const replaces_id = try decoder.decode(u32);
        _ = try decoder.decode(GStr); // app_icon
        const summary = try gpa.dupe(u8, (try decoder.decode(GStr)).s);
        errdefer gpa.free(summary);
        const body = try gpa.dupe(u8, (try decoder.decode(GStr)).s);
        errdefer gpa.free(body);
        // Pairs of key and label
        const actions = try decoder.decode([]const GStr);
        var default = false;
        var i: usize = 0;
        while (i < actions.len) : (i += 2) {
            if (std.mem.eql(u8, actions[i].s, "default")) default = true;
        }
        const hints = try decoder.decode(std.StringHashMap(GVariant));
        const timeout = try decoder.decode(i32);

        // -1 is the default, 0 never, critical notifications stay until closed
        const critical = if (hints.get("urgency")) |u| u == .byte and u.byte == 2 else false;
        const now = std.Io.Clock.now(.real, io).toMilliseconds();
        const expires: ?i64 = if (timeout > 0) now + timeout else if (timeout == 0 or critical) null else now + default_timeout;

        var id = replaces_id;
        if (id == 0) {
            id = next_id;
            next_id += 1;
        }

        const existing = for (shown.items) |*n| {
            if (n.id == id) break n;
        } else null;
        if (existing) |n| {
            gpa.free(n.summary);
            gpa.free(n.body);
            n.summary = summary;
            n.body = body;
            n.expires = expires;
            n.default = default;
        } else {
            try shown.insert(gpa, 0, .{ .id = id, .summary = summary, .body = body, .expires = expires, .default = default });
        }
        modules.redraw = true;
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
    conn = try goose.Connection.initWithBackend(ctx.gpa, .Session, ctx.io, ctx.environ, .poll);

    // goose does not check the reply of RequestName, so it is requested here first.
    // 4 is DO_NOT_QUEUE, 1 means we are the owner
    const bus = goose.proxy.Proxy.init(&conn, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus");
    var result = try bus.call("RequestName", .{ GStr.new(name), @as(u32, 4) });
    defer result.deinit();
    if (try result.expect(u32) != 1) return error.NotificationDaemonRunning;

    try conn.registerObject(Server, name, path, {});
}

pub fn fd(_: Context) ?std.posix.fd_t {
    return conn.getFd();
}

/// Closes the expired notifications and returns the time until the next one expires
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

/// The notifications one under the other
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

/// Left runs the default action and closes, right closes
pub fn popupInput(ctx: Context, event: Event, _: f64, y: f64) void {
    var top: f64 = 0;
    const n = for (shown.items) |item| {
        const bottom = notification(ctx, null, item, top) catch return;
        if (y < bottom) break item;
        top = bottom + 2 * unit(ctx);
    } else return;

    switch (event) {
        .left => {
            if (n.default) action_signal.trigger(&conn, .{ n.id, GStr.new("default") }) catch {};
            close(n.id, .dismissed) catch {};
        },
        .right => close(n.id, .dismissed) catch {},
        .middle => {},
    }
}

/// Draws a notification on its background from top and returns its bottom
/// If NULL returns the bottom
fn notification(ctx: Context, ztx: ?*z2d.Context, n: Notification, top: f64) !f64 {
    const pad = ctx.config.padding;
    const w = width * ctx.config.font_size;
    var y = try paragraph(ctx, ztx, n.summary, pad, top + pad, w - 2 * pad);
    y = try paragraph(ctx, ztx, n.body, pad, y, w - 2 * pad) + pad;

    // Behind the text already drawn
    if (ztx) |z| {
        z.setOperator(.dst_over);
        z.setSourceToPixel(.{ .argb = ctx.config.background.multiply() });
        try rect(z, 0, top, w, y - top, @floatFromInt(ctx.config.rounding));
        z.setOperator(.src_over);
        z.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });
    }
    return y;
}

/// Draws str wrapped at max_width and returns the y under the last line
/// If NULL returns the y
fn paragraph(ctx: Context, ztx: ?*z2d.Context, str: []const u8, x: f64, y: f64, max_width: f64) !f64 {
    const space = try text(ctx, null, " ", 0, 0);
    var row_y = y;
    var lines = std.mem.splitScalar(u8, str, '\n');
    while (lines.next()) |line| {
        // The row is line[start..end], each word is measured once
        var start: ?usize = null;
        var end: usize = 0;
        var row_width: f64 = 0;
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        while (words.next()) |word| {
            const word_width = try text(ctx, null, word, 0, 0);
            if (start != null and row_width + space + word_width > max_width) {
                if (ztx != null) _ = try text(ctx, ztx, line[start.?..end], x, row_y);
                row_y += textHeight(ctx);
                start = null;
            }
            if (start == null) {
                start = words.index - word.len;
                row_width = word_width;
            } else {
                row_width += space + word_width;
            }
            end = words.index;
        }
        if (start) |s| {
            if (ztx != null) _ = try text(ctx, ztx, line[s..end], x, row_y);
            row_y += textHeight(ctx);
        }
    }
    return row_y;
}

/// Removes the notification and tells the apps why
fn close(id: u32, reason: Reason) !void {
    for (shown.items, 0..) |n, i| {
        if (n.id != id) continue;
        gpa.free(n.summary);
        gpa.free(n.body);
        _ = shown.orderedRemove(i);
        modules.redraw = true;
        try closed_signal.trigger(&conn, .{ id, @backingInt(reason) });
        return;
    }
}
