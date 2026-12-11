const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const z2d = @import("z2d");

const Context = @import("../Context.zig");
const modules = @import("../modules.zig");
const text = @import("../draw.zig").text;
const middle = @import("../draw.zig").middle;

const State = struct {
    gpa: std.mem.Allocator = undefined,
    active: ?*Toplevel = null,

    max_length: usize = 0,
};

const Toplevel = struct {
    title: []u8 = &.{},
    activated: bool = false,
    pending_activated: bool = false,
};

var state: State = .{};

pub fn draw(ctx: Context, ztx: ?*z2d.Context, _: *wl.Output, x: f64, y: f64) !?f64 {
    const title = if (state.active) |toplevel| toplevel.title else return null;
    var sized = ctx;
    sized.config.font_size = ctx.config.window_title.font_size orelse ctx.config.font_size;
    return try text(sized, ztx, title, x, y + middle(ctx) - middle(sized));
}

pub fn init(ctx: Context) !void {
    state.gpa = ctx.gpa;
    state.max_length = ctx.config.window_title.max_length;
}

pub fn bind(_: Context, registry: *wl.Registry, name: u32, interface: [*:0]const u8, version: u32) void {
    if (std.mem.orderZ(u8, interface, zwlr.ForeignToplevelManagerV1.interface.name) != .eq) return;
    const manager = registry.bind(name, zwlr.ForeignToplevelManagerV1, @min(version, 1)) catch return;
    manager.setListener(*State, managerListener, &state);
}

fn managerListener(_: *zwlr.ForeignToplevelManagerV1, event: zwlr.ForeignToplevelManagerV1.Event, s: *State) void {
    switch (event) {
        .toplevel => |ev| {
            const toplevel = s.gpa.create(Toplevel) catch return ev.toplevel.destroy();
            toplevel.* = .{};
            ev.toplevel.setListener(*Toplevel, handleListener, toplevel);
        },
        .finished => {},
    }
}

fn truncate(title: []const u8) ![]u8 {
    var i: usize = 0;
    var chars: usize = 0;
    while (i < title.len) : (chars += 1) {
        if (chars == state.max_length) return std.mem.concat(state.gpa, u8, &.{ title[0..i], "..." });
        i += try std.unicode.utf8ByteSequenceLength(title[i]);
    }
    return state.gpa.dupe(u8, title);
}

fn handleListener(handle: *zwlr.ForeignToplevelHandleV1, event: zwlr.ForeignToplevelHandleV1.Event, toplevel: *Toplevel) void {
    switch (event) {
        .title => |ev| {
            const title = truncate(std.mem.span(ev.title)) catch return;
            state.gpa.free(toplevel.title);
            toplevel.title = title;
        },
        .state => |ev| {
            const activated = @backingInt(zwlr.ForeignToplevelHandleV1.State.activated);
            toplevel.pending_activated = std.mem.indexOfScalar(u32, ev.state.slice(u32), activated) != null;
        },
        .done => {
            const previous = state.active;
            if (toplevel.pending_activated and !toplevel.activated) {
                state.active = toplevel;
            } else if (!toplevel.pending_activated and state.active == toplevel) {
                state.active = null;
            }
            toplevel.activated = toplevel.pending_activated;
            if (state.active != previous or state.active == toplevel) modules.redraw_module = true;
        },
        .closed => {
            if (state.active == toplevel) {
                state.active = null;
                modules.redraw_module = true;
            }
            state.gpa.free(toplevel.title);
            state.gpa.destroy(toplevel);
            handle.destroy();
        },
        else => {},
    }
}
