# quackshell

A simple status bar inspired by [ashell](https://github.com/MalpenZibo/ashell).

One thing that I didn't like from ashell was the absurd amount of dependencies that it needed to be a status bar.

Another thing was that it had too many features and is now basically a system shell.

I still really liked how simple the configuration is compared to other bars like Waybar.

quackshell aims to keep the simple out-of-the-box experience, with a small set of dependencies and features.

## Configuration

The configuration is in `~/.config/quackshell/config.zon`.

### Default configuration:

```zig
.{
    // .islands: each module or group has a different background from the others,
    // .solid: One background for the whole bar.
    .style = .islands,

    // Color of the background
    .background = .{ .a = 255, .r = 0, .g = 0, .b = 255 },
    // .top: bar at the top of the screen
    // .bottom: bar at the bottom of the screen
    .position = .top,
    // Pixels between the bar and the edges of the screen
    .gaps = .{ .top = 5, .right = 5, .bottom = 0, .left = 5 },
    // Pixels between the islands
    .spacing = 5,
    // Radius of the corners
    .rounding = 6,

    // Font name or path
    .font = "monospace",
    // Size of the text
    .font_size = 16,
    // Color of the text
    .foreground = .{ .a = 255, .r = 255, .g = 255, .b = 255 },
    // Pixels around the modules
    .padding = 10,

    // Modules of each zone
    .left = .{.window_title},
    .center = .{.time},
    .right = .{ .system, .battery },
    // Modules next to each other in the same zone that share an island
    .groups = .{},

    .time = .{
        .format = "%d/%m/%Y %H:%M:%S",
    },
    .window_title = .{
        .max_length = 60,
        .font_size = null,
    },
    .workspaces = .{
        .scope = .all,
        .active_foreground = .{ .a = 255, .r = 0, .g = 0, .b = 255 },
        .active_background = .{ .a = 255, .r = 255, .g = 255, .b = 255 },
    },
    .system = .{
        .indicators = .{ .cpu, .memory },
        .interval = 5000,
        .interface = null,
        .command = null,
    },
    .battery = .{
        .types = .all,
    },
    .audio = .{
        .output_command = "pavucontrol -t 3",
        .input_command = "pavucontrol -t 4",
    },
    .notifications = .{
        .timeout = 5000,
        .lines = 5,
        .visible = 5,
    },
}
```

### My configuration

```zig
.{
    .left = .{ .workspaces, .window_title },
    .center = .{ .time, .notifications },
    .right = .{ .tray, .system, .battery, .audio },
    .groups = .{.{ .workspaces, .window_title }},
    .background = .{ .a = 230, .r = 0, .g = 30, .b = 39 },
    .foreground = .{ .a = 255, .r = 156, .g = 194, .b = 195 },
    .workspaces = .{
        .scope = .monitor,
        .active_foreground = .{ .a = 255, .r = 0, .g = 30, .b = 39 },
        .active_background = .{ .a = 255, .r = 243, .g = 75, .b = 0 },
    },
    .system = .{
        .indicators = .{ .cpu, .memory, .temperature },
        .interface = "eno1",
        .command = "missioncenter",
    },
    .window_title = .{
        .max_length = 75,
        .font_size = 14,
    },
}
```

## Module list

### time

The date and time.

| Option | Default | |
|---|---|---|
| `format` | `"%d/%m/%Y %H:%M:%S"` | strftime format |

### window_title

The title of the focused window.
Needs `wlr-foreign-toplevel-management` support.

| Option | Default | |
|---|---|---|
| `max_length` | `60` | max title length |
| `font_size` | `null` | font size of the title, if null defaults to font_size |

### workspaces

Workspaces list.
Needs `ext-workspace-v1` support.

| Option | Default | |
|---|---|---|
| `scope` | `.all` | `.all` shows every workspace, `.monitor` only the ones on the monitor |
| `active_foreground` | blue | color of the active workspace |
| `active_background` | white | background of the active workspace |

### system

CPU, memory, temperature and network.

| Option | Default | |
|---|---|---|
| `indicators` | `.{ .cpu, .memory }` | any of `.cpu`, `.memory`, `.temperature`, `.download`, `.upload` |
| `interval` | `5000` | milliseconds between updates |
| `interface` | `null` | network interface for `.download` and `.upload`, like `"wlan0"` |
| `command` | `null` | command to run on click |

### battery

The batteries.
Needs upower.service

| Option | Default | |
|---|---|---|
| `types` | `.all` | `.all` or specify the devices to show: `.{ .specific = .{ .battery, .mouse } }` |

Device types:
`.unknown`, `.line_power`, `.battery`, `.ups`, `.monitor`, `.mouse`, `.keyboard`, `.pda`, `.phone`, `.media_player`, `.tablet`, `.computer`, `.gaming_input`, `.pen`, `.touchpad`, `.modem`, `.network`, `.headset`, `.speakers`, `.headphones`, `.video`, `.other_audio`, `.remote_control`, `.printer`, `.scanner`, `.camera`, `.wearable`, `.toy`, `.bluetooth_generic`.

### audio

Volume of the output and input. Left click runs the command, right click mutes.
Needs PulseAudio or PipeWire.

| Option | Default | |
|---|---|---|
| `output_command` | `"pavucontrol -t 3"` | command to run on click on the output |
| `input_command` | `"pavucontrol -t 4"` | command to run on click on the input |

### notifications

Notification daemon.
Left click runs the default action and closes, right click closes.
It is disabled if another notification daemon is running.
On Hyprland, set `misc:focus_on_activate = true` to let notifications focus their window.

| Option | Default | |
|---|---|---|
| `timeout` | `5000` | milliseconds before closing a notification |
| `lines` | `5` | maximum lines of the body |
| `visible` | `5` | maximum notifications to show together |

### tray

Tray icons with their menus.
Left click opens the menu or the app, middle click its secondary action, right click the menu.

## Download

### Binaries

Donwload the latest binaries from [github](https://github.com/SimoneFelici/quackshell/releases/latest
):

### Arch Linux

- [quackshell-bin](https://aur.archlinux.org/packages/quackshell-bin)
- [quackshell-git](https://aur.archlinux.org/packages/quackshell-git)

## Build

Dependencies:

- Zig 0.17.1
- libwayland-client
- fontconfig
- pkg-config

The Zig dependencies are downloaded by the build.

```bash
zig build -Doptimize=ReleaseSafe

./zig-out/bin/quackshell
```

By default, all the modules are compiled.
Using `-Dmodules` compiles only the ones listed:

```bash
zig build -Doptimize=ReleaseSafe -Dmodules=time -Dmodules=workspaces -Dmodules=audio
```

Using a module that is not compiled throws an error at startup.
