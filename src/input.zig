const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;

const Bar = @import("Bar.zig");
const Popup = @import("Popup.zig");
const modules = @import("modules.zig");
const Context = @import("Context.zig");

pub const Event = enum { left, middle, right };

pub const State = struct {
    bars: *const std.ArrayList(*Bar),
    popup: *Popup,
    cursor_shape: ?*wp.CursorShapeManagerV1 = null,
    cursor: ?*wp.CursorShapeDeviceV1 = null,
    pointer: ?*wl.Pointer = null,
    touch: ?*wl.Touch = null,
    bar: ?*Bar = null,
    on_popup: bool = false,
    x: f64 = 0,
    y: f64 = 0,
    serial: u32 = 0,
    shape: wp.CursorShapeDeviceV1.Shape = .default,
};

pub fn seatListener(seat: *wl.Seat, event: wl.Seat.Event, state: *State) void {
    switch (event) {
        .capabilities => |ev| {
            if (ev.capabilities.pointer and state.pointer == null) {
                const pointer = seat.getPointer() catch return;
                pointer.setListener(*State, pointerListener, state);
                state.pointer = pointer;
            }
            if (ev.capabilities.touch and state.touch == null) {
                const touch = seat.getTouch() catch return;
                touch.setListener(*State, touchListener, state);
                state.touch = touch;
            }
        },
        .name => {},
    }
}

fn pointerListener(pointer: *wl.Pointer, event: wl.Pointer.Event, state: *State) void {
    switch (event) {
        .enter => |ev| {
            state.bar = find(state, ev.surface);
            state.on_popup = ev.surface != null and ev.surface == state.popup.surface;
            state.x = ev.surface_x.toDouble();
            state.y = ev.surface_y.toDouble();
            state.serial = ev.serial;
            if (state.cursor == null) {
                if (state.cursor_shape) |manager| state.cursor = manager.getPointer(pointer) catch null;
            }
            setCursor(state, true);
        },
        .leave => {
            state.bar = null;
            state.on_popup = false;
        },
        .motion => |ev| {
            state.x = ev.surface_x.toDouble();
            state.y = ev.surface_y.toDouble();
            setCursor(state, false);
        },
        .button => |ev| {
            if (ev.state != .pressed) return;
            const button: Event = switch (ev.button) {
                0x110 => .left,
                0x111 => .right,
                0x112 => .middle,
                else => return,
            };
            if (state.on_popup) state.popup.input(button, state.x, state.y) else send(state.bar, state.x, button);
        },
        else => {},
    }
}

fn touchListener(_: *wl.Touch, event: wl.Touch.Event, state: *State) void {
    switch (event) {
        .down => |ev| {
            if (ev.surface != null and ev.surface == state.popup.surface) {
                state.popup.input(.left, ev.x.toDouble(), ev.y.toDouble());
            } else {
                send(find(state, ev.surface), ev.x.toDouble(), .left);
            }
        },
        else => {},
    }
}

fn send(bar: ?*Bar, x: f64, event: Event) void {
    const b = bar orelse return;
    const h = b.hit(x) orelse return;
    modules.input(b.drawn.?.ctx, h.module.?, event, b.output, h.offset);
}

fn setCursor(state: *State, force: bool) void {
    const cursor = state.cursor orelse return;
    const shape: wp.CursorShapeDeviceV1.Shape = if (state.on_popup) .pointer else shape: {
        const bar = state.bar orelse return;
        const h = bar.hit(state.x);
        break :shape if (h != null and modules.clickable(h.?.module.?)) .pointer else .default;
    };
    if (!force and shape == state.shape) return;
    cursor.setShape(state.serial, shape);
    state.shape = shape;
}

fn find(state: *State, surface: ?*wl.Surface) ?*Bar {
    const s = surface orelse return null;
    for (state.bars.items) |bar| {
        if (bar.surface == s) return bar;
    }
    return null;
}

// run system commands
pub fn run(ctx: Context, command: []const u8) void {
    const script = std.fmt.allocPrint(ctx.gpa, "({s}) &", .{command}) catch return;
    defer ctx.gpa.free(script);
    var child = std.process.spawn(ctx.io, .{ .argv = &.{ "/bin/sh", "-c", script }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch |err| {
        std.log.err("{s}: {t}", .{ command, err });
        return;
    };
    _ = child.wait(ctx.io) catch {};
}
