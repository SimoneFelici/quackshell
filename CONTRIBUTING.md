# Contributing

## Adding a module

### Steps

1. Add it in `src/Module.zig`:

   ```zig
   pub const Module = enum { [...], your_module };
   ```

   The build option to compile it is generated from this enum.

2. Add it to `list` in `src/modules.zig`:

   ```zig
   pub const your_module = if (build_options.your_module) @import("modules/your_module.zig") else struct {};
   ```

3. Create the module file in `src/modules/your_module.zig`.
   A large module can split its parts in `src/modules/your_module/`, imported by `your_module.zig` (like `tray`).

4. If the module has settings, add them in `src/Config.zig`, and their checks in `validate`.
   A module without settings needs nothing here: it is enough to list it in `left`, `center` or `right`.

   ```zig
   your_module: YourModule = .{},

   pub const YourModule = struct {
       something: []const u8 = "Test",
   };
   ```

5. If the module depends on other Wayland protocols or dependencies, add them in `build.zig` (see [Build](#build)).

All the modules are compiled by default, `-Dmodules` compiles only the ones listed:

```sh
zig build -Dmodules=time -Dmodules=workspaces -Dmodules=your_module
```

### Interface

A module is a set of functions with standard names.

| Function | Required | Called |
|---|---|---|
| `draw` | yes | every redraw, for every bar |
| `init` | no | once at startup, before connecting to Wayland |
| `bind` | no | for every Wayland global announced by the compositor |
| `fd` | no | once at startup, after `init` |
| `update` | no | at every iteration of the event loop |
| `input` | no | when the module is clicked or tapped |
| `clickable` | no | when the pointer moves over the module |
| `hover` | no | when the pointer moves over the module or leaves it |
| `popup`, `popupInput` | no | see [Popups and menus](#popups-and-menus) |
| `menu`, `menuInput`, `menuHover`, `menuClose` | no | see [Popups and menus](#popups-and-menus) |

#### `draw`

```zig
pub fn draw(ctx: Context, ztx: ?*z2d.Context, output: *wl.Output, x: f64, y: f64) !?f64
```

Draws the module starting at `x` and returns its width.

- `x` is already inside the padding of the module.
- `y` is the top of the text, already centered in the bar.
- `output` is the monitor of the bar being drawn.
- When `ztx` is null, draw nothing and only return the width.
- Return `null` to show nothing: the module takes no space and no padding.
- Only draw what is stored: read files or system data in `update`, not here.
- An error is logged and the module is skipped for that redraw.

```zig
const text = @import("../draw.zig").text;

pub fn draw(ctx: Context, ztx: ?*z2d.Context, _: *wl.Output, x: f64, y: f64) !?f64 {
    return try text(ctx, ztx, "hello", x, y);
}
```

#### `init`

```zig
pub fn init(ctx: Context) !void
```

Prepares the module: stores allocators, loads files, reads settings, opens connections.
If it returns an error, the error is logged and the module is disabled, the bar keeps running.

#### `bind`

```zig
pub fn bind(ctx: Context, registry: *wl.Registry, name: u32, interface: [*:0]const u8, version: u32) void
```

Binds the Wayland global the module needs:

```zig
pub fn bind(_: Context, registry: *wl.Registry, name: u32, interface: [*:0]const u8, version: u32) void {
    if (std.mem.orderZ(u8, interface, ext.WorkspaceManagerV1.interface.name) != .eq) return;
    const manager = registry.bind(name, ext.WorkspaceManagerV1, @min(version, 1)) catch return;
    manager.setListener(*State, managerListener, &state);
}
```

#### `fd`

```zig
pub fn fd(ctx: Context) ?std.posix.fd_t
```

Returns a file descriptor to wait on, or `null` if there is none.
When it becomes readable the event loop wakes up and calls `update`, which must read everything available.
If the library buffers messages (like goose), drain the buffer too, or `poll` will not wake up for them.
If the library runs its own thread (like libpulse), let it write to an `eventfd` and return that.

```zig
pub fn fd(_: Context) ?std.posix.fd_t {
    return conn.getFd();
}
```

#### `update`

```zig
pub fn update(ctx: Context) !?i32
```

Refreshes what the module shows, sets `modules.redraw_module` only if it changed, and
returns the milliseconds until it must run again, or `null` if it does not need to.
It runs often, so it must be cheap: check if it is time to read before reading.

```zig
pub fn update(ctx: Context) !?i32 {
    const now = std.Io.Clock.now(.real, ctx.io).toMilliseconds();
    if (now >= state.next) {
        state.next = now - @mod(now, 5000) + 5000; // next multiple of 5 seconds
        const value = try read(ctx);
        if (value != state.value) {
            state.value = value;
            modules.redraw_module = true;
        }
    }
    return @intCast(state.next - now);
}
```

Align the returned time to what is shown, so that updates do not drift:
the clock returns the time until the next second or minute.

#### `input`

```zig
pub fn input(ctx: Context, event: Event, output: *wl.Output, x: f64) void
```

Handles a click on the module. A module with `input` is clickable: the pointer becomes a hand over it.

- `event` is `.left`, `.middle` or `.right`. A tap on a touchscreen is `.left`.
- `x` is relative to the start of the module, in the same pixels as `draw`.
  The clickable area includes half of the space around the module, so `x` can be slightly negative or past the width.
- `output` is the monitor of the bar that was clicked.
- `ctx` is the same as the last `draw`, so measuring with `draw(ctx, null, ...)` gives the same widths.

To run a program, use `run` with a command from the settings, so that users can change it:

```zig
const Event = @import("../input.zig").Event;
const run = @import("../input.zig").run;

pub fn input(ctx: Context, event: Event, _: *wl.Output, _: f64) void {
    if (event == .left) run(ctx, ctx.config.your_module.command);
}
```

`run` executes the command with `sh -c` in the background, so the bar does not wait for it.
Its errors go to the terminal of the bar.
Name the setting `command`, or `<part>_command` if the module has more parts to click (like `audio`).

#### `clickable`

```zig
pub fn clickable(ctx: Context) bool
```

Without it, a module with `input` is always clickable. With it, the module decides when,
for example `system` only when `command` is set.

#### `hover`

```zig
pub fn hover(ctx: Context, output: *wl.Output, x: ?f64) void
```

Tells where the pointer is over the module, with `x` as in `input`, or `null` when it leaves.
It runs at every motion: store what is under the pointer and set `modules.redraw_module` only when it changes.
`tray` uses it to highlight the icon under the pointer.

### Popups and menus

A module can show a surface out of the bar:

- a **popup** appears by itself, like the notifications. It is a layer surface on the side of the module's zone,
  on the active monitor, and does not grab the input. There is one popup: the first module in `Module` with something to show.
- a **menu** is opened by a click, like the tray menus. It is an `xdg_popup` of the bar under the click,
  and the compositor closes it when clicking elsewhere.

| Function | Called |
|---|---|
| `popup(ctx, ztx) !?[2]f64` | when `modules.redraw_popup` is set: draws the popup and returns its size, `null` for none |
| `popupInput(ctx, event, x, y) void` | when the popup is clicked |
| `menu(ctx, ztx) !?[2]f64` | when `modules.redraw_menu` is set: as `popup` |
| `menuInput(ctx, event, x, y) void` | when the menu is clicked |
| `menuHover(ctx, y: ?f64) bool` | at every motion over the menu, `null` when it leaves; true if a click there does something |
| `menuClose() void` | the compositor closed the menu: forget what it showed |

As in `draw`, with `ztx` null only measure. The surface is drawn from `(0, 0)`, `x` and `y` are in its pixels.
To open the menu, store what it shows in `input` and set `modules.redraw_menu`.
To close it, return `null` from `menu` and set `modules.redraw_menu`.

### Redrawing

The surfaces are redrawn only when a module asks for it:

- `modules.redraw_module` redraws the bars;
- `modules.redraw_popup` redraws the popup;
- `modules.redraw_menu` redraws the menu.

Set them when what is shown has changed: in `update`, in a Wayland or D-Bus listener, or in `input` and `hover`.

```zig
const modules = @import("../modules.zig");

// in a Wayland listener
.done => modules.redraw_module = true,
```

The time returned by `update` only wakes up the event loop, so that `update` runs again.

### State

Modules exist once, so their state is a variable of the file:

```zig
var state: State = .{};
```

- A string returned to `draw` must stay valid until `draw` returns.

### Drawing

`draw.zig` has these helpers:

- `text(ctx, ztx, str, x, y)` draws a string with the configured font and returns its width, or only measures it when `ztx` is null.
- `icon(ctx, ztx, str, x, y)` draws Nerd Font icons with the embedded symbols font, on the baseline of the text. Modules that use it need the `zig_nerd_symbols` dependency (see [Build](#build)).
- `unit(ctx)` is the base spacing, a quarter of the font size. Use it between the parts of a module, for example `unit(ctx)` between an icon and its text.
- `middle(ctx)` is the distance from `y` to the visual middle of the text: center icons and images on `y + middle(ctx)`.
- `rect(ztx, x, y, w, h, radius)` fills a rounded rectangle.
- `background(ctx, ztx, w, h)` fills the background of a popup or menu with the configured color and rounding.

`image.zig` loads images for icons: `load(str, theme_path)` takes a path, a `file://` URI or an icon name
(hicolor and `/usr/share/pixmaps`), `shrink` copies an image to a maximum size, and `draw` draws it centered in a square.
Call `image.init(ctx)` in `init`. Modules that use it need the `zigimg` dependency.

The bar height is `ceil(text_height + 2 * unit)`, where `text_height` is `|ascender| + |descender|` of the font (`textHeight(ctx)`).

#### Scaling

On a monitor with fractional scaling the bar is drawn at the real resolution of the monitor,
and `ctx` is already scaled: `font_size`, `padding`, `spacing` and `rounding` are multiplied by the scale.
Derive every size from `ctx` (`unit(ctx)`, the width of the text) and not from fixed pixels, so that it scales too.

### Build

Wayland protocol:

```zig
if (modules.contains(.your_module)) {
    scanner.addSystemProtocol("staging/some-protocol/some-protocol-v1.xml");
    scanner.generate("some_manager_v1", 1);
}
```

Module only dependencies should be lazy,
`build.zig.zon`:

```zig
.your_dep = .{
    [...]
    .lazy = true,
},
```

`build.zig`:

```zig
const your_dep = if (modules.contains(.your_module)) b.lazyDependency("your_dep", .{
    .target = target,
    .optimize = optimize,
}) else null;

[...]

if (your_dep) |dep| exe.root_module.addImport("your_dep", dep.module("your_dep"));
```

Shared dependencies are enabled by every module that uses them, for example the icons:

```zig
const symbols = if (modules.contains(.system) or [...] or modules.contains(.your_module)) b.lazyDependency("zig_nerd_symbols", .{ .glyphs = glyphs }) else null;
```

The icons used by the modules are listed in `glyphs`.

If a C library has no complete Zig bindings, declare the missing functions with `extern fn` in the module,
like `pa_cvolume_avg` in `audio.zig`.
