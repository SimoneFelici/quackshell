const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;

const Bar = @import("Bar.zig");
const Context = @import("Context.zig");
const Menu = @import("Menu.zig");
const Popup = @import("Popup.zig");
const input = @import("input.zig");
const listeners = @import("listeners.zig");
const modules = @import("modules.zig");

pub fn main(init: std.process.Init) !void {
    const ctx = try Context.init(init);
    modules.init(ctx) catch std.process.exit(1);

    // Connect to compositor
    // null = "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
    const display = try wl.Display.connect(null);
    defer display.disconnect();

    var bars: std.ArrayList(*Bar) = .empty;
    var popup: Popup = .{};
    var menu: Menu = .{};
    var input_state: input.State = .{ .bars = &bars, .popup = &popup, .menu = &menu };

    const registry = try display.getRegistry();
    var globals: listeners.Globals = .{ .ctx = ctx, .input = &input_state };
    registry.setListener(*listeners.Globals, listeners.registryListener, &globals);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    if (globals.compositor == null) return error.NoWlCompositor;
    const shm = globals.shm orelse return error.NoWlShm;
    if (globals.layer_shell == null) return error.NoLayerShell;

    for (globals.outputs.items) |output| {
        const bar = try Bar.create(ctx, &globals, output);
        try bars.append(ctx.arena, bar);
    }

    var fds: std.ArrayList(std.posix.pollfd) = .empty;
    try fds.append(ctx.arena, .{ .fd = display.getFd(), .events = std.posix.POLL.IN, .revents = 0 });
    try modules.fds(ctx, &fds);

    // Main loop
    while (true) {
        const wait = modules.update(ctx);
        if (modules.redraw_module) {
            modules.redraw_module = false;
            for (bars.items) |bar| bar.layer.dirty = true;
        }
        if (modules.redraw_popup) {
            modules.redraw_popup = false;
            popup.dirty = true;
        }
        if (modules.redraw_menu) {
            modules.redraw_menu = false;
            menu.dirty = true;
        }
        for (bars.items) |bar| try bar.update(ctx, shm);
        popup.update(ctx, &globals) catch |err| std.log.err("popup: {t}", .{err});
        menu.update(ctx, &globals, bars.items) catch |err| std.log.err("menu: {t}", .{err});

        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return error.DispatchFailed;
        }
        switch (display.flush()) {
            .SUCCESS, .AGAIN => {},
            else => return error.FlushFailed,
        }

        const timeout = if (modules.redraw_module or modules.redraw_popup or modules.redraw_menu) 0 else wait orelse -1;
        const ret = std.posix.system.poll(fds.items.ptr, fds.items.len, timeout);
        if (std.posix.errno(ret) != .SUCCESS) {
            display.cancelRead();
            continue;
        }

        if (fds.items[0].revents & std.posix.POLL.IN != 0) {
            if (display.readEvents() != .SUCCESS) return error.ReadFailed;
        } else {
            display.cancelRead();
        }
        if (display.dispatchPending() != .SUCCESS) return error.DispatchFailed;

        // stop polling closed fds
        for (fds.items[1..]) |*pfd| {
            if (pfd.revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) pfd.fd = -1;
        }
    }
}
