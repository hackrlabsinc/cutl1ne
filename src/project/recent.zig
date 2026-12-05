//! Recently opened projects, newest first. The list is saved one path per line
//! in SDL's per-user folder for cutl1ne, such as `~/.local/share/cutl1ne/recent`.
const std = @import("std");
const s = @import("chezui-sdl").c;

pub const limit = 16;

pub const Recent = struct {
    allocator: std.mem.Allocator,
    paths: std.ArrayList([:0]u8) = .empty,
    /// Where the list is saved. Without one, opened projects aren't recorded.
    file: ?[:0]u8 = null,

    /// Reads the saved list, leaving out projects that no longer exist. With
    /// `remember` false the list is shown but projects opened aren't added to it.
    pub fn load(allocator: std.mem.Allocator, remember: bool) Recent {
        var self = Recent{ .allocator = allocator };
        const dir = s.SDL_GetPrefPath("", "cutl1ne") orelse return self;
        defer s.SDL_free(dir);
        const file = std.fmt.allocPrintSentinel(allocator, "{s}recent", .{std.mem.span(dir)}, 0) catch return self;
        var size: usize = 0;
        if (s.SDL_LoadFile(file.ptr, &size)) |data| {
            defer s.SDL_free(data);
            self.parse(@as([*]const u8, @ptrCast(data))[0..size], exists);
        }
        if (remember) self.file = file else allocator.free(file);
        return self;
    }

    pub fn deinit(self: *Recent) void {
        for (self.paths.items) |path| self.allocator.free(path);
        self.paths.deinit(self.allocator);
        if (self.file) |file| self.allocator.free(file);
    }

    fn parse(self: *Recent, text: []const u8, keep: *const fn ([:0]const u8) bool) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (self.paths.items.len == limit) return;
            const path = std.mem.trim(u8, line, " \t\r");
            if (path.len == 0 or self.find(path) != null) continue;
            const owned = self.allocator.dupeSentinel(u8, path, 0) catch return;
            if (!keep(owned)) {
                self.allocator.free(owned);
                continue;
            }
            self.paths.append(self.allocator, owned) catch return self.allocator.free(owned);
        }
    }

    fn find(self: *const Recent, path: []const u8) ?usize {
        for (self.paths.items, 0..) |known, i| if (std.mem.eql(u8, known, path)) return i;
        return null;
    }

    /// Moves `path` to the top of the list and saves it.
    pub fn add(self: *Recent, path: []const u8) void {
        if (self.file == null) return;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const absolute = absolutePath(path, &buffer);
        self.push(absolute) catch return;
        self.save();
    }

    fn push(self: *Recent, path: []const u8) !void {
        const owned = if (self.find(path)) |i| self.paths.orderedRemove(i) else try self.allocator.dupeSentinel(u8, path, 0);
        self.paths.insert(self.allocator, 0, owned) catch |err| {
            self.allocator.free(owned);
            return err;
        };
        while (self.paths.items.len > limit) self.allocator.free(self.paths.pop().?);
    }

    fn save(self: *const Recent) void {
        const file = self.file orelse return;
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        for (self.paths.items) |path| text.writer.print("{s}\n", .{path}) catch return;
        const data = text.written();
        _ = s.SDL_SaveFile(file.ptr, data.ptr, data.len);
    }
};

fn absolutePath(path: []const u8, buffer: *[std.fs.max_path_bytes]u8) []const u8 {
    var z: [std.fs.max_path_bytes:0]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&z, "{s}", .{path}, 0) catch return path;
    const resolved = std.c.realpath(path_z, buffer) orelse return path;
    return std.mem.span(resolved);
}

fn exists(path: [:0]const u8) bool {
    var info: s.SDL_PathInfo = undefined;
    return s.SDL_GetPathInfo(path.ptr, &info);
}

fn always(_: [:0]const u8) bool {
    return true;
}

fn notGone(path: [:0]const u8) bool {
    return !std.mem.eql(u8, path, "/gone.c1");
}

test "the list keeps the newest sixteen projects, without repeats or missing files" {
    var recent = Recent{ .allocator = std.testing.allocator };
    defer recent.deinit();
    recent.parse("/a.c1\n\n/gone.c1\n/b.c1\r\n/a.c1\n", notGone);
    try std.testing.expectEqual(@as(usize, 2), recent.paths.items.len);
    try std.testing.expectEqualStrings("/b.c1", recent.paths.items[1]);

    try recent.push("/b.c1");
    try std.testing.expectEqualStrings("/b.c1", recent.paths.items[0]);
    try std.testing.expectEqual(@as(usize, 2), recent.paths.items.len);

    var name: [16]u8 = undefined;
    for (0..20) |i| try recent.push(try std.fmt.bufPrint(&name, "/{d}.c1", .{i}));
    try std.testing.expectEqual(@as(usize, limit), recent.paths.items.len);
    try std.testing.expectEqualStrings("/19.c1", recent.paths.items[0]);
}

test "a long saved list is cut to the limit" {
    var recent = Recent{ .allocator = std.testing.allocator };
    defer recent.deinit();
    var text: [512]u8 = undefined;
    var n: usize = 0;
    for (0..20) |i| n += (try std.fmt.bufPrint(text[n..], "/{d}.c1\n", .{i})).len;
    recent.parse(text[0..n], always);
    try std.testing.expectEqual(@as(usize, limit), recent.paths.items.len);
    try std.testing.expectEqualStrings("/0.c1", recent.paths.items[0]);
}
