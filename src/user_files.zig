//! Files kept per user in SDL's folder for cutl1ne, such as `~/.local/share/cutl1ne/`.
const std = @import("std");
const s = @import("chezui-sdl").c;

/// The path of the per-user file `name`, or null when SDL can't provide the folder.
pub fn path(allocator: std.mem.Allocator, name: []const u8) ?[:0]u8 {
    const dir = s.SDL_GetPrefPath("", "cutl1ne") orelse return null;
    defer s.SDL_free(dir);
    return std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ std.mem.span(dir), name }, 0) catch null;
}

/// The contents of `file`, or null when it can't be read.
pub fn read(allocator: std.mem.Allocator, file: [:0]const u8) ?[]u8 {
    var size: usize = 0;
    const data = s.SDL_LoadFile(file.ptr, &size) orelse return null;
    defer s.SDL_free(data);
    return allocator.dupe(u8, @as([*]const u8, @ptrCast(data))[0..size]) catch null;
}

pub fn write(file: [:0]const u8, data: []const u8) void {
    _ = s.SDL_SaveFile(file.ptr, data.ptr, data.len);
}
