const std = @import("std");
const posix = std.posix;

const wayland = @import("wayland");
const wl = wayland.client.wl;

const z2d = @import("z2d");

const Buffer = @This();

buffer: ?*wl.Buffer = null,
pixels: []z2d.pixel.ARGB = &.{},
width: u32 = 0,
height: u32 = 0,
busy: bool = false,

/// A cleared buffer of the size, null if the compositor holds both
pub fn get(buffers: *[2]Buffer, shm: *wl.Shm, width: u32, height: u32) !?*Buffer {
    const buf = for (buffers) |*b| {
        if (!b.busy) break b;
    } else return null;
    if (buf.width != width or buf.height != height) {
        buf.destroy();
        try buf.create(shm, width, height);
    }
    @memset(std.mem.sliceAsBytes(buf.pixels), 0);
    return buf;
}

fn create(buf: *Buffer, shm: *wl.Shm, width: u32, height: u32) !void {
    const stride = width * 4;
    const len = stride * height;

    const fd = try posix.memfd_create("quackshell", posix.MFD.CLOEXEC);
    defer _ = posix.system.close(fd);
    if (posix.errno(posix.system.ftruncate(fd, len)) != .SUCCESS) return error.FtruncateFailed;
    const data = try posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);

    const pool = try shm.createPool(fd, @intCast(len));
    defer pool.destroy();
    const buffer = try pool.createBuffer(0, @intCast(width), @intCast(height), @intCast(stride), .argb8888);
    buffer.setListener(*Buffer, listener, buf);

    buf.* = .{
        .buffer = buffer,
        .pixels = std.mem.bytesAsSlice(z2d.pixel.ARGB, data),
        .width = width,
        .height = height,
    };
}

pub fn destroy(buf: *Buffer) void {
    const buffer = buf.buffer orelse return;
    buffer.destroy();
    posix.munmap(@alignCast(std.mem.sliceAsBytes(buf.pixels)));
    buf.* = .{};
}

fn listener(_: *wl.Buffer, event: wl.Buffer.Event, buf: *Buffer) void {
    switch (event) {
        .release => buf.busy = false,
    }
}
