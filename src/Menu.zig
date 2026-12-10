const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;

const z2d = @import("z2d");

const Bar = @import("Bar.zig");
const Config = @import("Config.zig");
const Context = @import("Context.zig");
const Layer = @import("Layer.zig");
const Event = @import("input.zig").Event;
const Globals = @import("listeners.zig").Globals;
const modules = @import("modules.zig");

const Menu = @This();

layer: ?Layer = null,
dirty: bool = false,
module: Config.Module = undefined,

drawn: ?Context = null,

x: i32 = 0,
bar_height: i32 = 0,

pub fn update(menu: *Menu, ctx: Context, globals: *const Globals, bars: []const *Bar) !void {
    if (menu.layer) |*layer| {
        if (layer.closed) {
            modules.menuClose(menu.module);
            return menu.destroy();
        }
        if (!layer.configured) return;
        if (!menu.dirty and !layer.dirty) return;
    } else if (!menu.dirty) return;

    const module, const size = try modules.menu(ctx, null) orelse return menu.destroy();
    const width: u32 = @intFromFloat(@ceil(size[0]));
    const height: u32 = @intFromFloat(@ceil(size[1]));
    menu.dirty = false;

    const layer = if (menu.layer) |*l| l else return menu.create(ctx, globals, bars, module, width, height) catch |err| {
        modules.menuClose(module);
        return err;
    };
    if (width != layer.width or height != layer.height) {
        const positioner = try menu.place(ctx, globals, width, height);
        defer positioner.destroy();
        layer.role.popup.xdg_popup.reposition(positioner, 0);
        return;
    }
    layer.dirty = true;

    var frame = try layer.begin(ctx, globals.shm.?) orelse return;
    var ztx = z2d.Context.init(ctx.io, ctx.gpa, &frame.surface);
    defer ztx.deinit();

    _ = try modules.menu(frame.ctx, &ztx);
    menu.drawn = frame.ctx;

    layer.commit(frame);
}

pub fn has(menu: *const Menu, surface: ?*wl.Surface) bool {
    const layer = menu.layer orelse return false;
    return surface == layer.surface;
}

pub fn input(menu: *Menu, event: Event, x: f64, y: f64) void {
    const ctx = menu.drawn orelse return;
    const layer = menu.layer orelse return;
    if (!inside(layer, .{ x, y })) return;
    modules.menuInput(ctx, menu.module, event, x * layer.factor(), y * layer.factor());
}

pub fn hover(menu: *Menu, pointer: ?[2]f64) bool {
    const ctx = menu.drawn orelse return false;
    const layer = menu.layer orelse return false;
    const p = pointer orelse return modules.menuHover(ctx, menu.module, null);
    return modules.menuHover(ctx, menu.module, if (inside(layer, p)) p[1] * layer.factor() else null);
}

fn inside(layer: Layer, p: [2]f64) bool {
    return p[0] >= 0 and p[1] >= 0 and p[0] < @as(f64, @floatFromInt(layer.width)) and p[1] < @as(f64, @floatFromInt(layer.height));
}

fn create(menu: *Menu, ctx: Context, globals: *const Globals, bars: []const *Bar, module: Config.Module, width: u32, height: u32) !void {
    if (globals.wm_base == null) return error.NoXdgWmBase;
    const click = @import("input.zig").last_click orelse return error.NoClick;
    const bar = for (bars) |b| {
        if (b.layer.surface == click.surface) break b;
    } else return error.NoBar;

    menu.x = @intFromFloat(click.x);
    menu.bar_height = @intCast(bar.layer.height);
    const positioner = try menu.place(ctx, globals, width, height);
    defer positioner.destroy();

    menu.layer = @as(Layer, undefined);
    errdefer menu.layer = null;
    const layer = &menu.layer.?;
    try layer.createPopup(globals, bar.layer.role.layer, positioner, click.seat, click.serial);
    layer.width = width;
    layer.height = height;
    menu.module = module;
    layer.surface.commit();
}

fn place(menu: *const Menu, ctx: Context, globals: *const Globals, width: u32, height: u32) !*xdg.Positioner {
    const p = try globals.wm_base.?.createPositioner();
    p.setSize(@intCast(width), @intCast(height));
    p.setAnchorRect(menu.x, 0, 1, menu.bar_height);
    const top = ctx.config.position == .top;
    p.setAnchor(if (top) .bottom else .top);
    p.setGravity(if (top) .bottom else .top);
    // As far from the bar as the notifications
    const gaps = ctx.config.gaps;
    p.setOffset(0, if (top) @intCast(gaps.top) else -@as(i32, @intCast(gaps.bottom)));
    p.setConstraintAdjustment(.{ .slide_x = true, .flip_y = true });
    return p;
}

pub fn wmBaseListener(wm_base: *xdg.WmBase, event: xdg.WmBase.Event, _: ?*anyopaque) void {
    switch (event) {
        .ping => |ev| wm_base.pong(ev.serial),
    }
}

fn destroy(menu: *Menu) void {
    if (menu.layer) |*layer| layer.destroy();
    menu.* = .{};
}
