const std = @import("std");
const linux = std.os.linux;

const pa = @import("pulseaudio");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const z2d = @import("z2d");

const Context = @import("../Context.zig");
const modules = @import("../modules.zig");
const Event = @import("../input.zig").Event;
const text = @import("../draw.zig").text;
const icon = @import("../draw.zig").icon;
const unit = @import("../draw.zig").unit;

extern fn pa_cvolume_avg(a: [*c]const pa.cvolume) pa.volume_t;
extern fn pa_context_set_sink_mute_by_name(c: *pa.context, name: [*:0]const u8, mute: c_int, cb: pa.context_success_cb_t, userdata: ?*anyopaque) ?*pa.operation;
extern fn pa_context_set_source_mute_by_name(c: *pa.context, name: [*:0]const u8, mute: c_int, cb: pa.context_success_cb_t, userdata: ?*anyopaque) ?*pa.operation;
const volume_norm: pa.volume_t = 0x10000;

const Item = enum { output, input };

const Volume = struct {
    percent: u32 = 0,
    muted: bool = false,
};

const Volumes = struct {
    output: ?Volume = null,
    input: ?Volume = null,
};

var main_loop: *pa.threaded_mainloop = undefined;
var pulse: *pa.context = undefined;
var event: i32 = -1;

var shared: Volumes = .{};
var shown: Volumes = .{};

pub fn init(_: Context) !void {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (@as(isize, @bitCast(rc)) < 0) return error.EventFdFailed;
    event = @intCast(rc);

    main_loop = try pa.threaded_mainloop.new();
    pulse = try pa.context.new(main_loop.get_api(), "quackshell");
    pulse.set_state_callback(onState, null);
    pulse.set_subscribe_callback(onEvent, null);
    try pulse.connect(null, .{ .NOFAIL = true }, null);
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
    var width: ?f64 = null;
    for ([_]Item{ .output, .input }) |item| {
        const value = get(shown, item) orelse continue;
        const pos = x + if (width) |w| w + 2 * unit(ctx) else 0;
        width = pos - x + try drawItem(ctx, ztx, item, value, pos, y);
    }
    return width;
}

/// Left runs the command of the config, right toggles the mute
pub fn input(ctx: Context, ev: Event, _: *wl.Output, x: f64) void {
    const output_end = if (shown.output) |v| (drawItem(ctx, null, .output, v, 0, 0) catch return) + unit(ctx) else 0;
    const item: Item = if (x < output_end) .output else .input;
    if (get(shown, item) == null) return;

    switch (ev) {
        .left => run(ctx, switch (item) {
            .output => ctx.config.audio.output_command,
            .input => ctx.config.audio.input_command,
        }),
        .right => {
            main_loop.lock();
            defer main_loop.unlock();
            const value = get(shared, item) orelse return;
            const op = switch (item) {
                .output => pa_context_set_sink_mute_by_name(pulse, "@DEFAULT_SINK@", @intFromBool(!value.muted), null, null),
                .input => pa_context_set_source_mute_by_name(pulse, "@DEFAULT_SOURCE@", @intFromBool(!value.muted), null, null),
            };
            if (op) |o| o.unref();
        },
        .middle => {},
    }
}

fn get(volumes: Volumes, item: Item) ?Volume {
    return switch (item) {
        .output => volumes.output,
        .input => volumes.input,
    };
}

/// Draws icon and percentage, returns the width
/// If NULL returns the width
fn drawItem(ctx: Context, ztx: ?*z2d.Context, item: Item, value: Volume, x: f64, y: f64) !f64 {
    const symbol = switch (item) {
        .output => if (value.muted)
            "\u{f0581}"
        else if (value.percent < 34)
            "\u{f057f}"
        else if (value.percent < 67)
            "\u{f0580}"
        else
            "\u{f057e}",
        .input => if (value.muted)
            "\u{f036d}"
        else
            "\u{f036c}",
    };
    var buf: [8]u8 = undefined;
    const str = try std.fmt.bufPrint(&buf, "{d}%", .{value.percent});
    const w = try icon(ctx, ztx, symbol, x, y) + unit(ctx);
    return w + try text(ctx, ztx, str, x + w, y);
}

fn run(ctx: Context, command: []const u8) void {
    const script = std.fmt.allocPrint(ctx.gpa, "({s}) &", .{command}) catch return;
    defer ctx.gpa.free(script);
    var child = std.process.spawn(ctx.io, .{ .argv = &.{ "/bin/sh", "-c", script } }) catch |err| {
        std.log.err("audio: {s}: {t}", .{ command, err });
        return;
    };
    _ = child.wait(ctx.io) catch {};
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
