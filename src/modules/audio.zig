const std = @import("std");
const linux = std.os.linux;

const pa = @import("pulseaudio");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");

const Context = @import("../Context.zig");
const modules = @import("../modules.zig");
const text = @import("../draw.zig").text;
const icon = @import("../draw.zig").icon;
const unit = @import("../draw.zig").unit;

extern fn pa_cvolume_avg(a: [*c]const pa.cvolume) pa.volume_t;
const volume_norm: pa.volume_t = 0x10000;

const Volume = struct {
    percent: u32 = 0,
    muted: bool = false,
};

const Volumes = struct {
    output: ?Volume = null,
    input: ?Volume = null,
};

var main_loop: *pa.threaded_mainloop = undefined;
var event: i32 = -1;

var shared: Volumes = .{};
var shown: Volumes = .{};

pub fn init(_: Context) !void {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (@as(isize, @bitCast(rc)) < 0) return error.EventFdFailed;
    event = @intCast(rc);

    main_loop = try pa.threaded_mainloop.new();
    const context = try pa.context.new(main_loop.get_api(), "quackshell");
    context.set_state_callback(onState, null);
    context.set_subscribe_callback(onEvent, null);
    try context.connect(null, .{ .NOFAIL = true }, null);
    try main_loop.start();
}

pub fn fd(_: Context) ?std.posix.fd_t {
    return event;
}

pub fn update(_: Context) !?i32 {
    var count: u64 = undefined;
    const rc = linux.read(event, std.mem.asBytes(&count), @sizeOf(u64));
    if (@as(isize, @bitCast(rc)) < 0) return null;

    main_loop.lock();
    defer main_loop.unlock();
    if (!std.meta.eql(shared, shown)) {
        shown = shared;
        modules.redraw = true;
    }
    return null;
}

pub fn draw(ctx: Context, ztx: ?*z2d.Context, _: *wl.Output, x: f64, y: f64) !?f64 {
    const output_icon = if (shown.output) |v| if (v.muted)
        "\u{f0581}"
    else if (v.percent < 34)
        "\u{f057f}"
    else if (v.percent < 67)
        "\u{f0580}"
    else
        "\u{f057e}" else "";
    const input_icon = if (shown.input) |v| if (v.muted)
        "\u{f036d}"
    else
        "\u{f036c}" else "";

    const items = [_]struct { ?Volume, []const u8 }{
        .{ shown.output, output_icon },
        .{ shown.input, input_icon },
    };
    var width: ?f64 = null;
    for (items) |item| {
        const value = item[0] orelse continue;
        var buf: [8]u8 = undefined;
        const str = try std.fmt.bufPrint(&buf, "{d}%", .{value.percent});
        var pos = x + if (width) |w| w + 2 * unit(ctx) else 0;
        pos += try icon(ctx, ztx, item[1], pos, y) + unit(ctx);
        pos += try text(ctx, ztx, str, pos, y);
        width = pos - x;
    }
    return width;
}

fn onState(context: *pa.context, _: ?*anyopaque) callconv(.c) void {
    switch (context.get_state()) {
        .READY => {
            if (context.subscribe(.{ .SINK = true, .SOURCE = true, .SERVER = true }, null, null)) |op| op.unref() else |_| {}
            read(context);
        },
        .FAILED, .TERMINATED => {
            shared = .{};
            notify();
        },
        else => {},
    }
}

fn onEvent(context: *pa.context, _: pa.subscription_event_type_t, _: u32, _: ?*anyopaque) callconv(.c) void {
    read(context);
}

fn read(context: *pa.context) void {
    if (context.get_sink_info_by_name("@DEFAULT_SINK@", onSink, null)) |op| op.unref();
    if (context.get_source_info_by_name("@DEFAULT_SOURCE@", onSource, null)) |op| op.unref();
}

fn onSink(_: *pa.context, info: *const pa.sink_info, eol: c_int, _: ?*anyopaque) callconv(.c) void {
    if (eol > 0) return;
    shared.output = if (eol == 0) volume(&info.volume, info.mute) else null;
    notify();
}

fn onSource(_: *pa.context, info: *const pa.source_info, eol: c_int, _: ?*anyopaque) callconv(.c) void {
    if (eol > 0) return;
    shared.input = if (eol == 0) volume(&info.volume, info.mute) else null;
    notify();
}

fn volume(cv: *const pa.cvolume, mute: c_int) Volume {
    const avg: u64 = pa_cvolume_avg(cv);
    return .{ .percent = @intCast((avg * 100 + volume_norm / 2) / volume_norm), .muted = mute != 0 };
}

fn notify() void {
    const one: u64 = 1;
    _ = linux.write(event, std.mem.asBytes(&one), @sizeOf(u64));
}
