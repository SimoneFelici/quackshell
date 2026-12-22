const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;

const Bar = @import("Bar.zig");
const Config = @import("Config.zig");
const Menu = @import("Menu.zig");
const Popup = @import("Popup.zig");
const modules = @import("modules.zig");
const Context = @import("Context.zig");

pub const Event = enum { left, middle, right };

pub const Click = struct { serial: u32, seat: *wl.Seat, surface: *wl.Surface, x: f64 };
pub var last_click: ?Click = null;

pub const State = struct {
    bars: *const std.ArrayList(*Bar),
    popup: *Popup,
    menu: *Menu,
    cursor_shape: ?*wp.CursorShapeManagerV1 = null,
    cursor: ?*wp.CursorShapeDeviceV1 = null,
    pointer: ?*wl.Pointer = null,
    touch: ?*wl.Touch = null,
    seat: ?*wl.Seat = null,
    surface: ?*wl.Surface = null,
    bar: ?*Bar = null,
    hovered: ?struct { bar: *Bar, module: Config.Module } = null,
    on_popup: bool = false,
    on_menu: bool = false,
    x: f64 = 0,
    y: f64 = 0,
    serial: u32 = 0,
    shape: wp.CursorShapeDeviceV1.Shape = .default,
};

pub fn seatListener(seat: *wl.Seat, event: wl.Seat.Event, state: *State) void {
    switch (event) {
        .capabilities => |ev| {
            if (state.seat == null) state.seat = seat;
            if (state.seat != seat) return;

            if (!ev.capabilities.pointer) {
                leave(state);
                if (state.cursor) |cursor| cursor.destroy();
                if (state.pointer) |pointer| pointer.destroy();
                state.cursor = null;
                state.pointer = null;
            } else if (state.pointer == null) {
                const pointer = seat.getPointer() catch return;
                pointer.setListener(*State, pointerListener, state);
                state.pointer = pointer;
            }
            if (!ev.capabilities.touch) {
                if (state.touch) |touch| touch.destroy();
                state.touch = null;
            } else if (state.touch == null) {
                const touch = seat.getTouch() catch return;
                touch.setListener(*State, touchListener, state);
                state.touch = touch;
            }
        },
    }
}

fn pointerListener(pointer: *wl.Pointer, event: wl.Pointer.Event, state: *State) void {
    switch (event) {
        .enter => |ev| {
            state.bar = find(state, ev.surface);
            state.on_popup = state.popup.has(ev.surface);
            state.on_menu = state.menu.has(ev.surface);
            state.surface = ev.surface;
            state.x = ev.surface_x.toDouble();
            state.y = ev.surface_y.toDouble();
            state.serial = ev.serial;
            if (state.cursor == null) {
                if (state.cursor_shape) |manager| state.cursor = manager.getPointer(pointer) catch null;
            }
            setCursor(state, hover(state), true);
        },
        .leave => leave(state),
        .motion => |ev| {
            state.x = ev.surface_x.toDouble();
            state.y = ev.surface_y.toDouble();
            setCursor(state, hover(state), false);
        },
        .button => |ev| {
            if (ev.state != .pressed) return;
            const button: Event = switch (ev.button) {
                0x110 => .left,
                0x111 => .right,
                0x112 => .middle,
                else => return,
            };
            if (state.seat != null and state.surface != null) last_click = .{ .serial = ev.serial, .seat = state.seat.?, .surface = state.surface.?, .x = state.x };
            if (state.on_popup) {
                state.popup.input(button, state.x, state.y);
            } else if (state.on_menu) {
                state.menu.input(button, state.x, state.y);
            } else {
                send(state.bar, state.x, button);
            }
        },
        else => {},
    }
}

fn touchListener(_: *wl.Touch, event: wl.Touch.Event, state: *State) void {
    switch (event) {
        .down => |ev| {
            if (state.seat != null and ev.surface != null) last_click = .{ .serial = ev.serial, .seat = state.seat.?, .surface = ev.surface.?, .x = ev.x.toDouble() };
            if (state.popup.has(ev.surface)) {
                state.popup.input(.left, ev.x.toDouble(), ev.y.toDouble());
            } else if (state.menu.has(ev.surface)) {
                state.menu.input(.left, ev.x.toDouble(), ev.y.toDouble());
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
    modules.input(b.layer.drawn.?, h.module, event, b.output, h.offset);
}

fn leave(state: *State) void {
    if (state.on_menu) _ = state.menu.hover(null);
    state.bar = null;
    state.on_popup = false;
    state.on_menu = false;
    state.surface = null;
    _ = hover(state);
}

fn hover(state: *State) bool {
    if (state.on_menu) return state.menu.hover(.{ state.x, state.y });

    const hit = if (state.bar) |bar| bar.hit(state.x) else null;
    if (state.hovered) |old| {
        if (hit == null or old.bar != state.bar.? or old.module != hit.?.module) modules.hover(old.bar.layer.drawn.?, old.module, old.bar.output, null);
    }
    state.hovered = null;
    const h = hit orelse return state.on_popup;
    const bar = state.bar.?;
    modules.hover(bar.layer.drawn.?, h.module, bar.output, h.offset);
    state.hovered = .{ .bar = bar, .module = h.module };
    return modules.clickable(bar.layer.drawn.?, h.module);
}

pub fn forget(state: *State, bar: *Bar) void {
    if (state.bar != bar) return;
    state.bar = null;
    _ = hover(state);
}

fn setCursor(state: *State, clickable: bool, force: bool) void {
    const cursor = state.cursor orelse return;
    const shape: wp.CursorShapeDeviceV1.Shape = if (clickable) .pointer else .default;
    if (!force and shape == state.shape) return;
    cursor.setShape(state.serial, shape);
    state.shape = shape;
}

fn find(state: *State, surface: ?*wl.Surface) ?*Bar {
    const s = surface orelse return null;
    for (state.bars.items) |bar| {
        if (bar.layer.surface == s) return bar;
    }
    return null;
}

// run system commands
pub fn run(ctx: Context, command: []const u8) void {
    const script = std.fmt.allocPrint(ctx.gpa, "({s}) &", .{command}) catch return;
    defer ctx.gpa.free(script);
    var child = std.process.spawn(ctx.io, .{ .argv = &.{ "/bin/sh", "-c", script }, .stdin = .ignore, .stdout = .ignore }) catch |err| {
        std.log.err("{s}: {t}", .{ command, err });
        return;
    };
    _ = child.wait(ctx.io) catch {};
}
