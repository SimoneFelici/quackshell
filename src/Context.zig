const std = @import("std");

const known_folders = @import("known_folders");
const z2d = @import("z2d");
const c = @import("c");

const Config = @import("Config.zig");

const Context = @This();

io: std.Io,
environ: *std.process.Environ.Map,
gpa: std.mem.Allocator,
arena: std.mem.Allocator,
config: Config,
font: *z2d.font.Font,
middle: f64,

pub fn init(process: std.process.Init) !Context {
    const arena = process.arena.allocator();
    const config = try loadConfig(process.io, process.gpa, arena, process.environ_map);

    const path = try fontPath(arena, config.font);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(process.io, path, arena, .unlimited);
    const file = try z2d.font.File.loadBuffer(bytes);
    const font = try arena.create(z2d.font.Font);
    font.* = file.loadFontIndex(0) catch |err| {
        std.log.err("unsupported font {s}", .{config.font});
        return err;
    };
    var shaped = try z2d.text.shape(process.gpa, font, "H", 0, 0, .{ .mode = .extents_only, .size = 1 });
    defer shaped.deinit(process.gpa);

    return .{
        .io = process.io,
        .environ = process.environ_map,
        .gpa = process.gpa,
        .arena = arena,
        .config = config,
        .font = font,
        .middle = @abs(font.extents(1).ascender) + shaped.extents().y_bearing / 2,
    };
}

/// Copy of the context for a buffer scaled by factor
pub fn scaled(ctx: Context, factor: f64) Context {
    var s = ctx;
    s.config.font_size *= factor;
    s.config.padding *= factor;
    s.config.spacing *= factor;
    s.config.rounding = @intFromFloat(@round(@as(f64, @floatFromInt(ctx.config.rounding)) * factor));
    return s;
}

/// ~/.config/quackshell/config.zon
fn loadConfig(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, environ: *const std.process.Environ.Map) !Config {
    const dir = try known_folders.getPath(io, arena, environ, .local_configuration) orelse return .{};
    const path = try std.Io.Dir.path.join(arena, &.{ dir, "quackshell", "config.zon" });

    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };

    var diag: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(Config, .{
        .gpa = gpa,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, bytes, 0),
        .diagnostics = &diag,
    }) catch |err| switch (err) {
        error.ParseZon => diag.fatal(path),
        else => return err,
    };
    config.validate() catch std.process.exit(1);
    return config;
}

fn fontPath(arena: std.mem.Allocator, font: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, font, '/') != null) return font;

    const config = c.FcInitLoadConfigAndFonts() orelse return error.FontconfigFailed;
    defer c.FcConfigDestroy(config);

    const pattern = c.FcNameParse(try arena.dupeSentinel(u8, font, 0)) orelse return error.FontconfigFailed;
    defer c.FcPatternDestroy(pattern);
    if (c.FcConfigSubstitute(config, pattern, c.FcMatchPattern) == c.FcFalse) return error.OutOfMemory;
    c.FcDefaultSubstitute(pattern);

    var result: c.FcResult = undefined;
    const match = c.FcFontMatch(config, pattern, &result) orelse return error.FontNotFound;
    defer c.FcPatternDestroy(match);

    var file: [*c]c.FcChar8 = undefined;
    if (c.FcPatternGetString(match, c.FC_FILE, 0, &file) != c.FcResultMatch) return error.FontNotFound;
    return arena.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(file))));
}
