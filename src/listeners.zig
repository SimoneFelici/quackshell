const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const xdg = wayland.client.xdg;
const wp = wayland.client.wp;

const Context = @import("Context.zig");
const Menu = @import("Menu.zig");
const modules = @import("modules.zig");
const input = @import("input.zig");

pub const Globals = struct {
    ctx: Context,
    input: *input.State,
    compositor: ?*wl.Compositor = null,
    shm: ?*wl.Shm = null,
    layer_shell: ?*zwlr.LayerShellV1 = null,
    wm_base: ?*xdg.WmBase = null,
    viewporter: ?*wp.Viewporter = null,
    fractional_scale: ?*wp.FractionalScaleManagerV1 = null,
    outputs: std.ArrayList(*wl.Output) = .empty,
};

/// Wayland globals
pub fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, globals: *Globals) void {
    switch (event) {
        .global => |global| {
            if (std.mem.orderZ(u8, global.interface, wl.Compositor.interface.name) == .eq) {
                globals.compositor = registry.bind(global.name, wl.Compositor, @min(global.version, 7)) catch return;
            } else if (std.mem.orderZ(u8, global.interface, wl.Shm.interface.name) == .eq) {
                globals.shm = registry.bind(global.name, wl.Shm, @min(global.version, 3)) catch return;
            } else if (std.mem.orderZ(u8, global.interface, zwlr.LayerShellV1.interface.name) == .eq) {
                globals.layer_shell = registry.bind(global.name, zwlr.LayerShellV1, @min(global.version, 5)) catch return;
            } else if (std.mem.orderZ(u8, global.interface, xdg.WmBase.interface.name) == .eq) {
                globals.wm_base = registry.bind(global.name, xdg.WmBase, @min(global.version, 3)) catch return;
                globals.wm_base.?.setListener(?*anyopaque, Menu.wmBaseListener, null);
            } else if (std.mem.orderZ(u8, global.interface, wp.Viewporter.interface.name) == .eq) {
                globals.viewporter = registry.bind(global.name, wp.Viewporter, 1) catch return;
            } else if (std.mem.orderZ(u8, global.interface, wp.FractionalScaleManagerV1.interface.name) == .eq) {
                globals.fractional_scale = registry.bind(global.name, wp.FractionalScaleManagerV1, 1) catch return;
            } else if (std.mem.orderZ(u8, global.interface, wl.Seat.interface.name) == .eq) {
                const seat = registry.bind(global.name, wl.Seat, @min(global.version, 8)) catch return;
                seat.setListener(*input.State, input.seatListener, globals.input);
            } else if (std.mem.orderZ(u8, global.interface, wp.CursorShapeManagerV1.interface.name) == .eq) {
                globals.input.cursor_shape = registry.bind(global.name, wp.CursorShapeManagerV1, 1) catch return;
            } else if (std.mem.orderZ(u8, global.interface, wl.Output.interface.name) == .eq) {
                const output = registry.bind(global.name, wl.Output, @min(global.version, 4)) catch return;
                globals.outputs.append(globals.ctx.arena, output) catch return;
            } else {
                modules.bind(globals.ctx, registry, global.name, global.interface, global.version);
            }
        },
        .global_remove => {},
    }
}
