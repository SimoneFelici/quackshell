const std = @import("std");

const known_folders = @import("known_folders");
const z2d = @import("z2d");
const zigimg = @import("zigimg");

const Context = @import("Context.zig");

pub const Pixels = struct {
    width: usize,
    height: usize,
    data: []z2d.pixel.ARGB,
};

const sizes = [_]u32{ 128, 96, 64, 256, 48, 512, 32, 24, 22, 16 };
const categories = [_][]const u8{ "apps", "status" };

var gpa: std.mem.Allocator = undefined;
var io: std.Io = undefined;
var data_dirs: []const []const u8 = &.{};

/// Called by every module that uses images, only the first does something
pub fn init(ctx: Context) !void {
    if (data_dirs.len > 0) return;
    gpa = ctx.gpa;
    io = ctx.io;

    var dirs: std.ArrayList([]const u8) = .empty;
    if (try known_folders.getPath(ctx.io, ctx.arena, ctx.environ, .data)) |dir| try dirs.append(ctx.arena, dir);
    var system = std.mem.tokenizeScalar(u8, ctx.environ.get("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share", ':');
    while (system.next()) |dir| try dirs.append(ctx.arena, dir);
    data_dirs = dirs.items;
}

/// A path, a file:// URI or an icon name, theme_path is a folder of icons given by the app
pub fn load(str: []const u8, theme_path: []const u8) !?Pixels {
    const file = if (std.mem.startsWith(u8, str, "file://")) str["file://".len..] else str;
    if (std.mem.startsWith(u8, file, "/")) return try loadFile(file);
    return loadName(file, theme_path);
}

fn loadName(icon_name: []const u8, theme_path: []const u8) ?Pixels {
    if (icon_name.len == 0) return null;
    var buffer: [4096]u8 = undefined;
    if (theme_path.len > 0) {
        const file = std.fmt.bufPrint(&buffer, "{s}/{s}.png", .{ theme_path, icon_name }) catch return null;
        if (loadFile(file) catch null) |p| return p;
        if (hicolor(theme_path, icon_name)) |p| return p;
    }
    for (data_dirs) |dir| {
        const icons = std.fmt.bufPrint(&buffer, "{s}/icons", .{dir}) catch continue;
        if (hicolor(icons, icon_name)) |p| return p;
    }
    const file = std.fmt.bufPrint(&buffer, "/usr/share/pixmaps/{s}.png", .{icon_name}) catch return null;
    return loadFile(file) catch null;
}

/// A copy of p, scaled down if larger than max
pub fn shrink(alloc: std.mem.Allocator, p: Pixels, max: usize) !Pixels {
    const w, const h = fitSize(p, @min(max, @max(p.width, p.height)));
    const data = try alloc.alloc(z2d.pixel.ARGB, w * h);
    scale(p, data, w, h);
    return .{ .width = w, .height = h, .data = data };
}

/// Draws p centered in a square of size
pub fn draw(ztx: *z2d.Context, p: Pixels, x: f64, y: f64, size: usize) !void {
    const w, const h = fitSize(p, size);
    var sfc = try z2d.Surface.init(.image_surface_argb, gpa, @intCast(w), @intCast(h));
    defer sfc.deinit(gpa);
    scale(p, std.mem.bytesAsSlice(z2d.pixel.ARGB, sfc.image_surface_argb.buf), w, h);
    const left = x + @as(f64, @floatFromInt(size - w)) / 2;
    const top = y + @as(f64, @floatFromInt(size - h)) / 2;
    ztx.surface.composite(&sfc, .src_over, @intFromFloat(left), @intFromFloat(top), .{});
}

/// The hicolor theme of a folder of icons
fn hicolor(dir: []const u8, icon_name: []const u8) ?Pixels {
    var buffer: [4096]u8 = undefined;
    for (categories) |category| {
        for (sizes) |size| {
            const file = std.fmt.bufPrint(&buffer, "{s}/hicolor/{d}x{d}/{s}/{s}.png", .{ dir, size, size, category, icon_name }) catch continue;
            if (loadFile(file) catch null) |p| return p;
        }
        const svg = std.fmt.bufPrint(&buffer, "{s}/hicolor/scalable/{s}/{s}.svg", .{ dir, category, icon_name }) catch continue;
        if (loadFile(svg) catch null) |p| return p;
    }
    return null;
}

/// PNG or JPEG
fn loadFile(file: []const u8) !Pixels {
    if (std.mem.endsWith(u8, file, ".svg")) return loadSvg(file);

    var buffer: [4096]u8 = undefined;
    var img = try zigimg.Image.fromFilePath(gpa, io, file, &buffer);
    defer img.deinit(gpa);
    try img.convert(gpa, .rgba32);

    const data = try gpa.alloc(z2d.pixel.ARGB, img.width * img.height);
    for (img.pixels.rgba32, data) |px, *d| {
        const argb: z2d.pixel.ARGB = .{ .r = px.r, .g = px.g, .b = px.b, .a = px.a };
        d.* = argb.multiply();
    }
    return .{ .width = img.width, .height = img.height, .data = data };
}

/// TODO: z2d plans a SVG renderer (https://github.com/vancluever/z2d)
fn loadSvg(_: []const u8) !Pixels {
    return error.SvgNotSupported;
}

fn fitSize(p: Pixels, size: usize) [2]usize {
    return .{
        @max(1, if (p.width >= p.height) size else size * p.width / p.height),
        @max(1, if (p.height >= p.width) size else size * p.height / p.width),
    };
}

fn scale(p: Pixels, out: []z2d.pixel.ARGB, w: usize, h: usize) void {
    for (0..h) |dy| {
        const y0 = dy * p.height / h;
        const y1 = @max(y0 + 1, (dy + 1) * p.height / h);
        for (0..w) |dx| {
            const x0 = dx * p.width / w;
            const x1 = @max(x0 + 1, (dx + 1) * p.width / w);
            var a: u32 = 0;
            var r: u32 = 0;
            var g: u32 = 0;
            var b: u32 = 0;
            for (y0..y1) |sy| {
                for (p.data[sy * p.width + x0 .. sy * p.width + x1]) |px| {
                    a += px.a;
                    r += px.r;
                    g += px.g;
                    b += px.b;
                }
            }
            const n: u32 = @intCast((x1 - x0) * (y1 - y0));
            out[dy * w + dx] = .{ .a = @intCast(a / n), .r = @intCast(r / n), .g = @intCast(g / n), .b = @intCast(b / n) };
        }
    }
}
