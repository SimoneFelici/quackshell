const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;
const z2d = @import("z2d");

const Context = @import("../Context.zig");
const modules = @import("../modules.zig");
const Event = @import("../input.zig").Event;
const rect = @import("../draw.zig").rect;
const text = @import("../draw.zig").text;
const middle = @import("../draw.zig").middle;
const unit = @import("../draw.zig").unit;

const State = struct {
    gpa: std.mem.Allocator = undefined,
    manager: ?*ext.WorkspaceManagerV1 = null,
    workspaces: std.ArrayList(*Workspace) = .empty,
};

const Group = struct {
    outputs: std.ArrayList(*wl.Output) = .empty,
};

// TODO: highlight workspaces that contain windows.
// Waiting for ext-workspace-foreign-toplevel-v1, which adds workspace_enter/workspace_leave
// https://gitlab.freedesktop.org/wayland/wayland-protocols/-/merge_requests/474
const Workspace = struct {
    handle: *ext.WorkspaceHandleV1,
    group: ?*Group = null,
    name: []u8 = &.{},
    active: bool = false,
    hidden: bool = false,
};

var state: State = .{};

pub fn draw(ctx: Context, ztx: ?*z2d.Context, output: *wl.Output, x: f64, y: f64) !?f64 {
    const conf = ctx.config.workspaces;
    const u = unit(ctx);

    var width: ?f64 = null;
    for (state.workspaces.items) |ws| {
        if (!visible(ctx, ws, output)) continue;

        const pos = x + if (width) |prev| prev + 3 * u else 0;
        const w = try text(ctx, null, ws.name, 0, 0);
        if (ztx) |z| {
            if (ws.active) {
                z.setSourceToPixel(.{ .argb = conf.active_background.multiply() });
                try rect(z, pos - 1.5 * u, u, w + 3 * u, 2 * (y + middle(ctx) - u), @floatFromInt(ctx.config.rounding));
                z.setSourceToPixel(.{ .argb = conf.active_foreground.multiply() });
            }
            _ = try text(ctx, z, ws.name, pos, y);
            z.setSourceToPixel(.{ .argb = ctx.config.foreground.multiply() });
        }
        width = pos - x + w;
    }
    return width;
}

pub fn input(ctx: Context, event: Event, output: *wl.Output, x: f64) void {
    if (event != .left) return;
    const manager = state.manager orelse return;

    var pos: f64 = 0;
    for (state.workspaces.items) |ws| {
        if (!visible(ctx, ws, output)) continue;
        pos += (text(ctx, null, ws.name, 0, 0) catch return) + 1.5 * unit(ctx);
        if (x < pos) {
            ws.handle.activate();
            manager.commit();
            return;
        }
        pos += 1.5 * unit(ctx);
    }
}

fn visible(ctx: Context, ws: *const Workspace, output: *wl.Output) bool {
    if (ws.hidden) return false;
    if (ctx.config.workspaces.scope == .all) return true;
    const group = ws.group orelse return false;
    return std.mem.indexOfScalar(*wl.Output, group.outputs.items, output) != null;
}

pub fn init(ctx: Context) !void {
    state.gpa = ctx.gpa;
}

pub fn bind(_: Context, registry: *wl.Registry, name: u32, interface: [*:0]const u8, version: u32) void {
    if (std.mem.orderZ(u8, interface, ext.WorkspaceManagerV1.interface.name) != .eq) return;
    const manager = registry.bind(name, ext.WorkspaceManagerV1, @min(version, 1)) catch return;
    manager.setListener(*State, managerListener, &state);
    state.manager = manager;
}

fn managerListener(_: *ext.WorkspaceManagerV1, event: ext.WorkspaceManagerV1.Event, s: *State) void {
    switch (event) {
        .workspace_group => |ev| {
            const group = s.gpa.create(Group) catch return ev.workspace_group.destroy();
            group.* = .{};
            ev.workspace_group.setListener(*Group, groupListener, group);
        },
        .workspace => |ev| {
            const ws = s.gpa.create(Workspace) catch return ev.workspace.destroy();
            ws.* = .{ .handle = ev.workspace };
            s.workspaces.append(s.gpa, ws) catch {
                s.gpa.destroy(ws);
                return ev.workspace.destroy();
            };
            ev.workspace.setListener(*Workspace, workspaceListener, ws);
        },
        .done => modules.redraw_module = true,
        .finished => {},
    }
}

fn groupListener(handle: *ext.WorkspaceGroupHandleV1, event: ext.WorkspaceGroupHandleV1.Event, group: *Group) void {
    switch (event) {
        .output_enter => |ev| {
            const output = ev.output orelse return;
            group.outputs.append(state.gpa, output) catch {};
        },
        .output_leave => |ev| {
            const output = ev.output orelse return;
            if (std.mem.indexOfScalar(*wl.Output, group.outputs.items, output)) |i| {
                _ = group.outputs.swapRemove(i);
            }
        },
        .workspace_enter => |ev| {
            const ws_handle = ev.workspace orelse return;
            const ws: *Workspace = @ptrCast(@alignCast(ws_handle.getUserData() orelse return));
            ws.group = group;
        },
        .workspace_leave => |ev| {
            const ws_handle = ev.workspace orelse return;
            const ws: *Workspace = @ptrCast(@alignCast(ws_handle.getUserData() orelse return));
            if (ws.group == group) ws.group = null;
        },
        .removed => {
            for (state.workspaces.items) |ws| {
                if (ws.group == group) ws.group = null;
            }
            group.outputs.deinit(state.gpa);
            state.gpa.destroy(group);
            handle.destroy();
        },
        else => {},
    }
}

fn workspaceListener(handle: *ext.WorkspaceHandleV1, event: ext.WorkspaceHandleV1.Event, ws: *Workspace) void {
    switch (event) {
        .name => |ev| {
            const name = state.gpa.dupe(u8, std.mem.span(ev.name)) catch return;
            state.gpa.free(ws.name);
            ws.name = name;
        },
        .state => |ev| {
            ws.active = ev.state.active;
            ws.hidden = ev.state.hidden;
        },
        .removed => {
            if (std.mem.indexOfScalar(*Workspace, state.workspaces.items, ws)) |i| {
                _ = state.workspaces.orderedRemove(i);
            }
            state.gpa.free(ws.name);
            state.gpa.destroy(ws);
            handle.destroy();
        },
        else => {},
    }
}
