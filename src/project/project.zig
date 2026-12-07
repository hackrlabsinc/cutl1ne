//! Project files: Luau scripts that evaluate to a project description.
//!
//! A project file runs in a sandbox: standard libraries are read-only, there is
//! no file or network access, and runs are limited in memory and time, so the
//! same file always describes the same project.
const std = @import("std");
const c = @import("luau");
const model = @import("../timeline/model.zig");

/// Project files are Luau source with their own extension, so file managers
/// open them in cutl1ne and editors can still treat them as Luau.
pub const extension = ".c1";
pub const format_version = 1;

/// Type definitions for luau-lsp, written into new projects.
pub const definitions = @embedFile("cutl1ne.d.luau");

/// A LUT file the project names, such as `teal = "assets/teal.cube"`.
pub const LutFile = struct {
    name: []u8,
    /// Absolute path, resolved against the project folder.
    path: []u8,
};

pub const Media = struct {
    /// The name the project uses for this file, such as `intro`.
    name: []u8,
    /// Absolute path, resolved against the project folder; empty for text.
    path: []u8,
    /// Words the project sets itself, in place of a file.
    text: ?Text = null,

    /// What people call it: text media by its first line, files by name.
    pub fn label(self: Media) []const u8 {
        const text = self.text orelse return self.name;
        const line = text.content[0 .. std.mem.indexOfScalar(u8, text.content, '\n') orelse text.content.len];
        return if (std.mem.trim(u8, line, " ").len == 0) self.name else line;
    }
};

/// Words shown as a picture: in Inter, centered line by line, `size` pixels
/// tall in the project's frame, in `color`.
pub const Text = struct {
    content: []u8,
    size: f32 = default_text_size,
    color: u24 = 0xffffff,

    pub const min_size = 4;
    pub const max_size = 2000;
};

pub const default_text_size = 96;

pub const VideoCodec = enum { h264, hevc, av1, vp9, prores };
pub const AudioCodec = enum { aac, opus, flac, mp3 };

pub const Export = struct {
    /// Absolute path; the container follows its extension.
    path: []u8,
    video: VideoCodec = .h264,
    audio: AudioCodec = .aac,
    /// Constant quality: lower is better. Each codec maps it to its own scale.
    quality: u8 = 23,
};

pub const Project = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    width: u32,
    height: u32,
    rate: model.Rate,
    /// Sorted by name, so reloads list media in a stable order.
    media: []Media,
    /// LUT files clips can take their look from, sorted by name.
    luts: []LutFile = &.{},
    timeline: model.Timeline,
    output: Export,

    pub fn deinit(self: *Project) void {
        for (self.media) |m| {
            self.allocator.free(m.name);
            self.allocator.free(m.path);
            if (m.text) |text| self.allocator.free(text.content);
        }
        self.allocator.free(self.media);
        for (self.luts) |l| {
            self.allocator.free(l.name);
            self.allocator.free(l.path);
        }
        self.allocator.free(self.luts);
        self.allocator.free(self.name);
        self.allocator.free(self.output.path);
        self.timeline.deinit(self.allocator);
    }

    pub fn mediaIndex(self: Project, name: []const u8) ?u32 {
        for (self.media, 0..) |m, i| if (std.mem.eql(u8, m.name, name)) return @intCast(i);
        return null;
    }

    pub fn lutIndex(self: Project, name: []const u8) ?u32 {
        for (self.luts, 0..) |l, i| if (std.mem.eql(u8, l.name, name)) return @intCast(i);
        return null;
    }

    /// Each LUT's name, in order. The caller frees the list.
    pub fn lutNames(self: Project, allocator: std.mem.Allocator) ![][]const u8 {
        const result = try allocator.alloc([]const u8, self.luts.len);
        for (self.luts, result) |l, *name| name.* = l.name;
        return result;
    }

    /// Each media file's name, in order. The caller frees the list.
    pub fn mediaNames(self: Project, allocator: std.mem.Allocator) ![][]const u8 {
        const result = try allocator.alloc([]const u8, self.media.len);
        for (self.media, result) |m, *name| name.* = m.name;
        return result;
    }
};

/// A failed load: the message includes the file and line when Luau knows them.
pub const Failure = struct {
    message: []u8,
};

pub const Result = union(enum) {
    ok: Project,
    failed: Failure,
};

const memory_limit = 256 * 1024 * 1024;
const time_limit_ms = 2000;

const Limits = struct {
    used: usize = 0,
    deadline: i128 = 0,
};

fn allocate(ud: ?*anyopaque, ptr: ?*anyopaque, old: usize, new: usize) callconv(.c) ?*anyopaque {
    const limits: *Limits = @ptrCast(@alignCast(ud));
    if (new == 0) {
        std.c.free(ptr);
        limits.used -|= old;
        return null;
    }
    if (limits.used - @min(limits.used, old) + new > memory_limit) return null;
    const result = std.c.realloc(ptr, new) orelse return null;
    limits.used = limits.used - @min(limits.used, old) + new;
    return result;
}

fn now() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// Stops scripts that run too long, such as an accidental infinite loop.
fn interrupt(L: ?*c.lua_State, gc: c_int) callconv(.c) void {
    if (gc >= 0) return;
    const limits: *Limits = @ptrCast(@alignCast(c.lua_callbacks(L).*.userdata));
    if (now() > limits.deadline) {
        c.lua_callbacks(L).*.interrupt = null;
        _ = c.luaL_errorL(L, "the project took longer than %d ms to evaluate", @as(c_int, time_limit_ms));
    }
}

/// `cutl1ne.project(spec)`: checks the spec's shape where the script calls it, so
/// mistakes are reported on the right line. Returns the spec unchanged.
fn projectFunction(L: ?*c.lua_State) callconv(.c) c_int {
    c.luaL_checktype(L, 1, c.LUA_TTABLE);
    inline for (.{ "width", "height" }) |field| {
        _ = c.lua_getfield(L, 1, field);
        const n = c.lua_tonumberx(L, -1, null);
        if (c.lua_type(L, -1) != c.LUA_TNUMBER or n < 1 or n > 16384 or n != @floor(n))
            return fail(L, field ++ " must be a whole number of pixels between 1 and 16384", .{});
        c.lua_settop(L, -2);
    }
    _ = c.lua_getfield(L, 1, "fps");
    if (parseFps(L, -1) == null) return fail(L, "fps must be a positive number or a ratio such as \"60000/1001\"", .{});
    c.lua_settop(L, -2);
    _ = c.lua_getfield(L, 1, "media");
    if (c.lua_type(L, -1) != c.LUA_TNIL) {
        if (c.lua_type(L, -1) != c.LUA_TTABLE) return fail(L, "media must be a table of names and file paths", .{});
        c.lua_pushnil(L);
        while (c.lua_next(L, -2) != 0) {
            if (c.lua_type(L, -2) != c.LUA_TSTRING) return fail(L, "media names must be strings", .{});
            const key = c.lua_tolstring(L, -2, null);
            if (c.lua_type(L, -1) == c.LUA_TTABLE) {
                if (checkText(L, key) != 0) return 0;
            } else if (c.lua_type(L, -1) != c.LUA_TSTRING) return fail(L, "media.%s must be a file path string, or text such as { text = \"Title\" }", .{key});
            c.lua_settop(L, -2);
        }
    }
    _ = c.lua_getfield(L, 1, "luts");
    if (c.lua_type(L, -1) != c.LUA_TNIL) {
        if (c.lua_type(L, -1) != c.LUA_TTABLE) return fail(L, "luts must be a table of names and .cube file paths", .{});
        c.lua_pushnil(L);
        while (c.lua_next(L, -2) != 0) {
            if (c.lua_type(L, -2) != c.LUA_TSTRING) return fail(L, "LUT names must be strings", .{});
            if (c.lua_type(L, -1) != c.LUA_TSTRING) return fail(L, "luts.%s must be a .cube file path string", .{c.lua_tolstring(L, -2, null)});
            c.lua_settop(L, -2);
        }
    }
    c.lua_settop(L, 1);
    return 1;
}

/// Checks text media at the top of the stack: `text`, and optionally `size`
/// and `color`. Returns nonzero after raising an error.
fn checkText(L: ?*c.lua_State, key: [*c]const u8) c_int {
    _ = c.lua_getfield(L, -1, "text");
    if (c.lua_type(L, -1) != c.LUA_TSTRING) return fail(L, "media.%s.text must be a string", .{key});
    c.lua_settop(L, -2);
    _ = c.lua_getfield(L, -1, "size");
    if (c.lua_type(L, -1) != c.LUA_TNIL) {
        const n = c.lua_tonumberx(L, -1, null);
        if (c.lua_type(L, -1) != c.LUA_TNUMBER or !(n >= Text.min_size and n <= Text.max_size)) return fail(L, "media.%s.size must be a number of pixels from 4 to 2000", .{key});
    }
    c.lua_settop(L, -2);
    _ = c.lua_getfield(L, -1, "color");
    if (c.lua_type(L, -1) != c.LUA_TNIL) {
        const text = if (c.lua_type(L, -1) == c.LUA_TSTRING) std.mem.span(c.lua_tolstring(L, -1, null)) else "";
        if (parseColor(text) == null) return fail(L, "media.%s.color must be a color such as \"#ffcc00\"", .{key});
    }
    c.lua_settop(L, -2);
    return 0;
}

/// Reads a color written as "#rrggbb".
pub fn parseColor(text: []const u8) ?u24 {
    if (text.len != 7 or text[0] != '#') return null;
    return std.fmt.parseInt(u24, text[1..], 16) catch null;
}

/// Reads text media at the top of the stack, already checked. The caller frees `content`.
fn readText(allocator: std.mem.Allocator, L: *c.lua_State) !Text {
    _ = c.lua_getfield(L, -1, "text");
    const content = try allocator.dupe(u8, std.mem.span(c.lua_tolstring(L, -1, null)));
    c.lua_settop(L, -2);
    var text = Text{ .content = content };
    _ = c.lua_getfield(L, -1, "size");
    if (c.lua_type(L, -1) == c.LUA_TNUMBER) text.size = @floatCast(c.lua_tonumberx(L, -1, null));
    c.lua_settop(L, -2);
    _ = c.lua_getfield(L, -1, "color");
    if (c.lua_type(L, -1) == c.LUA_TSTRING) text.color = parseColor(std.mem.span(c.lua_tolstring(L, -1, null))) orelse text.color;
    c.lua_settop(L, -2);
    return text;
}

/// Raises an error located at the script line that called the builtin.
fn fail(L: ?*c.lua_State, comptime format: [*:0]const u8, args: anytype) c_int {
    c.luaL_where(L, 1);
    _ = @call(.auto, c.lua_pushfstringL, .{ L, format } ++ args);
    c.lua_concat(L, 2);
    c.lua_error(L);
}

/// Reads an fps value at `index`: a number, or a "num/den" string.
fn parseFps(L: ?*c.lua_State, index: c_int) ?[2]u32 {
    switch (c.lua_type(L, index)) {
        c.LUA_TNUMBER => {
            const n = c.lua_tonumberx(L, index, null);
            if (!(n > 0 and n <= 1000)) return null;
            // Whole rates stay exact; fractional ones keep three decimals.
            if (n == @floor(n)) return .{ @intFromFloat(n), 1 };
            return .{ @intFromFloat(@round(n * 1000)), 1000 };
        },
        c.LUA_TSTRING => {
            const text = std.mem.span(c.lua_tolstring(L, index, null));
            const slash = std.mem.indexOfScalar(u8, text, '/');
            const num = std.fmt.parseInt(u32, if (slash) |i| text[0..i] else text, 10) catch return null;
            const den = if (slash) |i| std.fmt.parseInt(u32, text[i + 1 ..], 10) catch return null else 1;
            if (num == 0 or den == 0 or num / den > 1000) return null;
            return .{ num, den };
        },
        else => return null,
    }
}

fn failure(allocator: std.mem.Allocator, comptime format: []const u8, args: anytype) Result {
    return .{ .failed = .{ .message = std.fmt.allocPrint(allocator, format, args) catch @constCast("out of memory") } };
}

/// Evaluates `source`, named `chunk` in error messages, for the project in `dir`.
pub fn evaluate(allocator: std.mem.Allocator, source: []const u8, chunk: []const u8, dir: []const u8) Result {
    var limits = Limits{ .deadline = now() + time_limit_ms * std.time.ns_per_ms };
    const L = c.lua_newstate(allocate, &limits) orelse return failure(allocator, "{s}: not enough memory to start Luau", .{chunk});
    defer c.lua_close(L);
    c.luaL_openlibs(L);
    c.lua_createtable(L, 0, 2);
    c.lua_pushcclosurek(L, projectFunction, "project", 0, null);
    c.lua_setfield(L, -2, "project");
    _ = c.lua_pushstring(L, "1");
    c.lua_setfield(L, -2, "format");
    c.lua_setfield(L, c.LUA_GLOBALSINDEX, "cutl1ne");
    c.luaL_sandbox(L);
    c.lua_callbacks(L).*.userdata = &limits;
    c.lua_callbacks(L).*.interrupt = interrupt;

    var name_buffer: [256]u8 = undefined;
    const chunkname = std.fmt.bufPrintSentinel(&name_buffer, "={s}", .{chunk}, 0) catch "=project";
    var size: usize = 0;
    const bytecode = c.luau_compile(source.ptr, source.len, null, &size) orelse return failure(allocator, "{s}: could not compile", .{chunk});
    defer std.c.free(bytecode);
    const T = c.lua_newthread(L).?;
    c.luaL_sandboxthread(T);
    if (c.luau_load(T, chunkname.ptr, bytecode, size, 0) != 0 or c.lua_pcall(T, 0, 1, 0) != 0) {
        const message = c.lua_tolstring(T, -1, null);
        return failure(allocator, "{s}", .{if (message != null) std.mem.span(message) else "unknown error"});
    }
    if (c.lua_type(T, -1) != c.LUA_TTABLE) return failure(allocator, "{s}: the file must end with `return cutl1ne.project({{ ... }})`", .{chunk});
    return read(allocator, T, chunk, dir) catch failure(allocator, "{s}: out of memory", .{chunk});
}

/// Reads the returned project table at the top of the stack.
fn read(allocator: std.mem.Allocator, L: *c.lua_State, chunk: []const u8, dir: []const u8) !Result {
    // A table that skipped `cutl1ne.project` still gets the same checks.
    c.lua_pushcclosurek(L, projectFunction, "project", 0, null);
    c.lua_pushvalue(L, -2);
    if (c.lua_pcall(L, 1, 1, 0) != 0) return failure(allocator, "{s}: {s}", .{ chunk, std.mem.span(c.lua_tolstring(L, -1, null)) });

    _ = c.lua_getfield(L, -1, "name");
    const stem = std.fs.path.stem(chunk);
    const name = try allocator.dupe(u8, if (c.lua_type(L, -1) == c.LUA_TSTRING) std.mem.span(c.lua_tolstring(L, -1, null)) else stem);
    errdefer allocator.free(name);
    c.lua_settop(L, -2);
    _ = c.lua_getfield(L, -1, "width");
    const width: u32 = @intFromFloat(c.lua_tonumberx(L, -1, null));
    _ = c.lua_getfield(L, -2, "height");
    const height: u32 = @intFromFloat(c.lua_tonumberx(L, -1, null));
    _ = c.lua_getfield(L, -3, "fps");
    const fps = parseFps(L, -1).?;
    c.lua_settop(L, -4);

    var media: std.ArrayList(Media) = .empty;
    errdefer {
        for (media.items) |m| {
            allocator.free(m.name);
            allocator.free(m.path);
        }
        media.deinit(allocator);
    }
    _ = c.lua_getfield(L, -1, "media");
    if (c.lua_type(L, -1) == c.LUA_TTABLE) {
        c.lua_pushnil(L);
        while (c.lua_next(L, -2) != 0) {
            const key = std.mem.span(c.lua_tolstring(L, -2, null));
            if (c.lua_type(L, -1) == c.LUA_TTABLE) {
                const text = try readText(allocator, L);
                errdefer allocator.free(text.content);
                const path = try allocator.dupe(u8, "");
                errdefer allocator.free(path);
                try media.append(allocator, .{ .name = try allocator.dupe(u8, key), .path = path, .text = text });
                c.lua_settop(L, -2);
                continue;
            }
            const value = std.mem.span(c.lua_tolstring(L, -1, null));
            const path = if (std.fs.path.isAbsolute(value)) try allocator.dupe(u8, value) else try std.fs.path.join(allocator, &.{ dir, value });
            errdefer allocator.free(path);
            try media.append(allocator, .{ .name = try allocator.dupe(u8, key), .path = path });
            c.lua_settop(L, -2);
        }
    }
    c.lua_settop(L, -2);
    std.mem.sort(Media, media.items, {}, struct {
        fn less(_: void, a: Media, b: Media) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    var luts: std.ArrayList(LutFile) = .empty;
    errdefer {
        for (luts.items) |l| {
            allocator.free(l.name);
            allocator.free(l.path);
        }
        luts.deinit(allocator);
    }
    _ = c.lua_getfield(L, -1, "luts");
    if (c.lua_type(L, -1) == c.LUA_TTABLE) {
        c.lua_pushnil(L);
        while (c.lua_next(L, -2) != 0) {
            const key = std.mem.span(c.lua_tolstring(L, -2, null));
            const value = std.mem.span(c.lua_tolstring(L, -1, null));
            const path = if (std.fs.path.isAbsolute(value)) try allocator.dupe(u8, value) else try std.fs.path.join(allocator, &.{ dir, value });
            errdefer allocator.free(path);
            try luts.append(allocator, .{ .name = try allocator.dupe(u8, key), .path = path });
            c.lua_settop(L, -2);
        }
    }
    c.lua_settop(L, -2);
    std.mem.sort(LutFile, luts.items, {}, struct {
        fn less(_: void, a: LutFile, b: LutFile) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    var project = Project{ .allocator = allocator, .name = name, .width = width, .height = height, .rate = .{ .num = fps[0], .den = fps[1] }, .media = try media.toOwnedSlice(allocator), .luts = try luts.toOwnedSlice(allocator), .timeline = .{}, .output = undefined };
    var problem = Problem{ .allocator = allocator };
    defer problem.text.deinit(allocator);
    project.timeline = readTimeline(allocator, L, &project, &problem) catch |err| {
        const message = if (err == error.Invalid) problem.text.items else "out of memory";
        const result = failure(allocator, "{s}: {s}", .{ chunk, message });
        project.timeline = .{};
        project.output.path = &.{};
        project.deinit();
        return result;
    };
    project.output = readExport(allocator, L, dir, name, &problem) catch |err| {
        const message = if (err == error.Invalid) problem.text.items else "out of memory";
        const result = failure(allocator, "{s}: {s}", .{ chunk, message });
        project.output.path = &.{};
        project.deinit();
        return result;
    };
    return .{ .ok = project };
}

/// What's wrong with a project file, as a message of any length.
const Problem = struct {
    allocator: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
};

fn complain(problem: *Problem, comptime format: []const u8, args: anytype) error{Invalid} {
    problem.text.clearRetainingCapacity();
    problem.text.print(problem.allocator, format, args) catch {};
    return error.Invalid;
}

/// A time value at `index`: seconds as a number, or a string such as "00:00:02:00" or "2.5s".
fn timeAt(L: *c.lua_State, index: c_int, rate: model.Rate) ?i64 {
    return switch (c.lua_type(L, index)) {
        c.LUA_TNUMBER => rate.frames(c.lua_tonumberx(L, index, null)),
        c.LUA_TSTRING => model.parseTime(std.mem.span(c.lua_tolstring(L, index, null)), rate) catch null,
        else => null,
    };
}

/// Reads a clip property at the top of the stack: a number for one value throughout,
/// or a list of `{ time, value }` points at times in the clip's source.
fn readCurve(allocator: std.mem.Allocator, L: *c.lua_State, property: model.Property, rate: model.Rate, problem: *Problem, kind_name: []const u8, ti: usize, ci: usize) error{ Invalid, OutOfMemory }!model.Curve {
    const range = property.range();
    if (c.lua_type(L, -1) == c.LUA_TNUMBER) {
        const v: f32 = @floatCast(c.lua_tonumberx(L, -1, null));
        if (!(v >= range[0] and v <= range[1])) return complain(problem, "timeline.{s}[{d}].clips[{d}].{t} must be from {d} to {d}", .{ kind_name, ti, ci, property, range[0], range[1] });
        return model.Curve.constant(allocator, v);
    }
    const shape = "a number, or a list of {{ time, value }} points such as {{ {{ \"00:00:01:00\", 0.5 }} }}";
    if (c.lua_type(L, -1) != c.LUA_TTABLE) return complain(problem, "timeline.{s}[{d}].clips[{d}].{t} must be " ++ shape, .{ kind_name, ti, ci, property });
    var curve = model.Curve{};
    errdefer curve.deinit(allocator);
    const count = c.lua_objlen(L, -1);
    try curve.points.ensureTotalCapacity(allocator, @intCast(count));
    for (1..@as(usize, @intCast(count)) + 1) |pi| {
        _ = c.lua_rawgeti(L, -1, @intCast(pi));
        defer c.lua_settop(L, -2);
        if (c.lua_type(L, -1) != c.LUA_TTABLE) return complain(problem, "timeline.{s}[{d}].clips[{d}].{t} must be " ++ shape, .{ kind_name, ti, ci, property });
        _ = c.lua_rawgeti(L, -1, 1);
        const frame = timeAt(L, -1, rate);
        c.lua_settop(L, -2);
        _ = c.lua_rawgeti(L, -1, 2);
        const is_number = c.lua_type(L, -1) == c.LUA_TNUMBER;
        const v: f32 = if (is_number) @floatCast(c.lua_tonumberx(L, -1, null)) else 0;
        c.lua_settop(L, -2);
        if (frame == null or !is_number) return complain(problem, "timeline.{s}[{d}].clips[{d}].{t}[{d}] must be a {{ time, value }} point", .{ kind_name, ti, ci, property, pi });
        if (!(v >= range[0] and v <= range[1])) return complain(problem, "timeline.{s}[{d}].clips[{d}].{t}[{d}] must have a value from {d} to {d}", .{ kind_name, ti, ci, property, pi, range[0], range[1] });
        _ = try curve.set(allocator, frame.?, v);
    }
    return curve;
}

/// Reads the `speed` field of the table at the top, if it has one.
fn readSpeed(L: *c.lua_State, problem: *Problem, comptime where: []const u8, args: anytype) error{Invalid}!?f64 {
    _ = c.lua_getfield(L, -1, "speed");
    defer c.lua_settop(L, -2);
    if (c.lua_type(L, -1) == c.LUA_TNIL) return null;
    const speed = c.lua_tonumberx(L, -1, null);
    if (c.lua_type(L, -1) != c.LUA_TNUMBER or !(speed >= model.min_speed and speed <= model.max_speed)) {
        return complain(problem, where ++ " must be a number from {d} to {d}", args ++ .{ model.min_speed, model.max_speed });
    }
    return speed;
}

/// Reads a video clip's color settings from its table at the top: `input`,
/// `lut`, and the `lift`, `gamma`, and `gain` wheels as `{ x, y, master }`.
fn readColor(L: *c.lua_State, project: *const Project, problem: *Problem, clip: *model.Clip, kind_name: []const u8, ti: usize, ci: usize) error{Invalid}!void {
    _ = c.lua_getfield(L, -1, "input");
    if (c.lua_type(L, -1) != c.LUA_TNIL) {
        const name = if (c.lua_type(L, -1) == c.LUA_TSTRING) std.mem.span(c.lua_tolstring(L, -1, null)) else "";
        clip.input = std.meta.stringToEnum(model.ColorInput, name) orelse {
            c.lua_settop(L, -2);
            return complain(problem, "timeline.{s}[{d}].clips[{d}].input must be \"rec709\", \"slog3_cine\", or \"slog3\"", .{ kind_name, ti, ci });
        };
    }
    c.lua_settop(L, -2);
    _ = c.lua_getfield(L, -1, "lut");
    if (c.lua_type(L, -1) != c.LUA_TNIL) {
        const name = if (c.lua_type(L, -1) == c.LUA_TSTRING) std.mem.span(c.lua_tolstring(L, -1, null)) else "";
        clip.lut = project.lutIndex(name) orelse {
            c.lua_settop(L, -2);
            return complain(problem, "timeline.{s}[{d}].clips[{d}].lut names \"{s}\", which is not in luts", .{ kind_name, ti, ci, name });
        };
    }
    c.lua_settop(L, -2);
    inline for (.{ "lift", "gamma", "gain" }) |field| {
        _ = c.lua_getfield(L, -1, field);
        defer c.lua_settop(L, -2);
        if (c.lua_type(L, -1) != c.LUA_TNIL) {
            const shape = "timeline.{s}[{d}].clips[{d}]." ++ field ++ " must be {{ x, y, master }}, each from -1 to 1";
            if (c.lua_type(L, -1) != c.LUA_TTABLE or c.lua_objlen(L, -1) != 3) return complain(problem, shape, .{ kind_name, ti, ci });
            var values: [3]f32 = undefined;
            for (&values, 1..) |*v, i| {
                _ = c.lua_rawgeti(L, -1, @intCast(i));
                const n = c.lua_tonumberx(L, -1, null);
                const ok = c.lua_type(L, -1) == c.LUA_TNUMBER and n >= -1 and n <= 1;
                c.lua_settop(L, -2);
                if (!ok) return complain(problem, shape, .{ kind_name, ti, ci });
                v.* = @floatCast(n);
            }
            @field(clip, field) = .{ .x = values[0], .y = values[1], .master = values[2] };
        }
    }
}

/// Reads `timeline = { video = { track, ... }, audio = { track, ... } }` from the project table at the top.
fn readTimeline(allocator: std.mem.Allocator, L: *c.lua_State, project: *const Project, problem: *Problem) !model.Timeline {
    var timeline = model.Timeline{};
    errdefer timeline.deinit(allocator);
    _ = c.lua_getfield(L, -1, "timeline");
    defer c.lua_settop(L, -2);
    if (c.lua_type(L, -1) == c.LUA_TNIL) {
        // A new project starts with one video and one audio track.
        try timeline.tracks.append(allocator, .{ .kind = .video });
        try timeline.tracks.append(allocator, .{ .kind = .audio });
        return timeline;
    }
    if (c.lua_type(L, -1) != c.LUA_TTABLE) return complain(problem, "timeline must be a table with video and audio tracks", .{});
    inline for (.{ model.Kind.video, model.Kind.audio }) |kind| {
        const kind_name = @tagName(kind);
        _ = c.lua_getfield(L, -1, kind_name);
        defer c.lua_settop(L, -2);
        if (c.lua_type(L, -1) != c.LUA_TNIL) {
            if (c.lua_type(L, -1) != c.LUA_TTABLE) return complain(problem, "timeline.{s} must be a list of tracks", .{kind_name});
            const tracks = c.lua_objlen(L, -1);
            for (1..@as(usize, @intCast(tracks)) + 1) |ti| {
                _ = c.lua_rawgeti(L, -1, @intCast(ti));
                defer c.lua_settop(L, -2);
                if (c.lua_type(L, -1) != c.LUA_TTABLE) return complain(problem, "timeline.{s}[{d}] must be a track table", .{ kind_name, ti });
                var track = model.Track{ .kind = kind };
                errdefer track.deinit(allocator);
                // Older projects set speed per track; it becomes each clip's speed.
                const track_speed = try readSpeed(L, problem, "timeline.{s}[{d}].speed", .{ kind_name, ti }) orelse 1;
                _ = c.lua_getfield(L, -1, "height");
                if (c.lua_type(L, -1) == c.LUA_TNUMBER) track.height = @max(model.min_track_height, @as(i32, @intFromFloat(std.math.clamp(c.lua_tonumberx(L, -1, null), 0, 1e6))));
                c.lua_settop(L, -2);
                _ = c.lua_getfield(L, -1, "expanded");
                track.expanded = c.lua_toboolean(L, -1) != 0;
                c.lua_settop(L, -2);
                _ = c.lua_getfield(L, -1, "clips");
                defer c.lua_settop(L, -2);
                if (c.lua_type(L, -1) == c.LUA_TTABLE) {
                    const clips = c.lua_objlen(L, -1);
                    for (1..@as(usize, @intCast(clips)) + 1) |ci| {
                        _ = c.lua_rawgeti(L, -1, @intCast(ci));
                        defer c.lua_settop(L, -2);
                        if (c.lua_type(L, -1) != c.LUA_TTABLE) return complain(problem, "timeline.{s}[{d}].clips[{d}] must be a clip table", .{ kind_name, ti, ci });
                        _ = c.lua_getfield(L, -1, "media");
                        const media_name = if (c.lua_type(L, -1) == c.LUA_TSTRING) std.mem.span(c.lua_tolstring(L, -1, null)) else "";
                        const media = project.mediaIndex(media_name) orelse return complain(problem, "timeline.{s}[{d}].clips[{d}].media names \"{s}\", which is not in media", .{ kind_name, ti, ci, media_name });
                        c.lua_settop(L, -2);
                        var times: [3]i64 = undefined;
                        inline for (.{ "at", "from", "to" }, 0..) |field, fi| {
                            _ = c.lua_getfield(L, -1, field);
                            times[fi] = timeAt(L, -1, project.rate) orelse return complain(problem, "timeline.{s}[{d}].clips[{d}].{s} must be a time such as \"00:00:02:00\" or \"2.5s\"", .{ kind_name, ti, ci, field });
                            c.lua_settop(L, -2);
                        }
                        const clip_speed = try readSpeed(L, problem, "timeline.{s}[{d}].clips[{d}].speed", .{ kind_name, ti, ci }) orelse track_speed;
                        var clip = model.Clip{ .media = media, .at = times[0], .from = times[1], .to = times[2], .speed = clip_speed };
                        var kept = false;
                        defer if (!kept) clip.deinit(allocator);
                        _ = c.lua_getfield(L, -1, "link");
                        if (c.lua_type(L, -1) != c.LUA_TNIL) {
                            const link = c.lua_tonumberx(L, -1, null);
                            if (c.lua_type(L, -1) != c.LUA_TNUMBER or !(link >= 1 and link <= 1e9) or link != @floor(link)) {
                                c.lua_settop(L, -2);
                                return complain(problem, "timeline.{s}[{d}].clips[{d}].link must be a whole number from 1", .{ kind_name, ti, ci });
                            }
                            clip.link = @intFromFloat(link);
                        }
                        c.lua_settop(L, -2);
                        if (kind == .video) try readColor(L, project, problem, &clip, kind_name, ti, ci);
                        for (std.enums.values(model.Property)) |property| {
                            _ = c.lua_getfield(L, -1, @tagName(property).ptr);
                            defer c.lua_settop(L, -2);
                            if (c.lua_type(L, -1) == c.LUA_TNIL) continue;
                            if (std.mem.indexOfScalar(model.Property, model.Property.of(track.kind), property) == null) {
                                return complain(problem, "timeline.{s}[{d}].clips[{d}].{t}: {s} clips don't have {t}", .{ kind_name, ti, ci, property, kind_name, property });
                            }
                            clip.curves.set(property, try readCurve(allocator, L, property, project.rate, problem, kind_name, ti, ci));
                        }
                        if (clip.from < 0 or clip.to <= clip.from) return complain(problem, "timeline.{s}[{d}].clips[{d}] must end after it starts", .{ kind_name, ti, ci });
                        if (!track.fits(clip, null)) return complain(problem, "timeline.{s}[{d}].clips[{d}] overlaps another clip on its track", .{ kind_name, ti, ci });
                        try track.clips.append(allocator, clip);
                        kept = true;
                        track.sort();
                    }
                }
                try timeline.tracks.append(allocator, track);
            }
        }
    }
    if (timeline.count(.video) == 0) try timeline.tracks.append(allocator, .{ .kind = .video });
    if (timeline.count(.audio) == 0) try timeline.tracks.append(allocator, .{ .kind = .audio });
    return timeline;
}

/// Reads `export = { path = ..., video = "h264", audio = "aac", quality = 23 }`.
fn readExport(allocator: std.mem.Allocator, L: *c.lua_State, dir: []const u8, name: []const u8, problem: *Problem) !Export {
    _ = c.lua_getfield(L, -1, "export");
    defer c.lua_settop(L, -2);
    var result = Export{ .path = undefined };
    var path: []const u8 = "";
    if (c.lua_type(L, -1) == c.LUA_TTABLE) {
        _ = c.lua_getfield(L, -1, "path");
        if (c.lua_type(L, -1) == c.LUA_TSTRING) path = std.mem.span(c.lua_tolstring(L, -1, null));
        c.lua_settop(L, -2);
        inline for (.{ .{ "video", VideoCodec }, .{ "audio", AudioCodec } }) |entry| {
            _ = c.lua_getfield(L, -1, entry[0]);
            if (c.lua_type(L, -1) == c.LUA_TSTRING) {
                const text = std.mem.span(c.lua_tolstring(L, -1, null));
                @field(result, entry[0]) = std.meta.stringToEnum(entry[1], text) orelse return complain(problem, "export.{s} must be one of {s}", .{ entry[0], comptime names(entry[1]) });
            }
            c.lua_settop(L, -2);
        }
        _ = c.lua_getfield(L, -1, "quality");
        if (c.lua_type(L, -1) == c.LUA_TNUMBER) {
            const q = c.lua_tonumberx(L, -1, null);
            if (!(q >= 0 and q <= 51)) return complain(problem, "export.quality must be from 0 (best) to 51", .{});
            result.quality = @intFromFloat(q);
        }
        c.lua_settop(L, -2);
    } else if (c.lua_type(L, -1) != c.LUA_TNIL) return complain(problem, "export must be a table", .{});
    var default_name: [256]u8 = undefined;
    if (path.len == 0) path = std.fmt.bufPrint(&default_name, "{s}.mp4", .{name}) catch "export.mp4";
    result.path = if (std.fs.path.isAbsolute(path)) try allocator.dupe(u8, path) else try std.fs.path.join(allocator, &.{ dir, path });
    return result;
}

fn names(comptime E: type) []const u8 {
    comptime var text: []const u8 = "";
    inline for (@typeInfo(E).@"enum".field_names, 0..) |field, i| text = text ++ (if (i > 0) ", " else "") ++ "\"" ++ field ++ "\"";
    return text;
}

/// What a new project starts with: its frame and export settings. Settings
/// supply these from the user's defaults.
pub const Defaults = struct {
    width: u32 = 1920,
    height: u32 = 1080,
    rate: model.Rate = .{ .num = 24, .den = 1 },
    /// Relative to the project folder, or absolute; null names it after the project.
    export_path: ?[]const u8 = null,
    video: VideoCodec = .h264,
    audio: AudioCodec = .aac,
    quality: u8 = 23,
};

/// The text of a new project file named `name`. The caller frees it.
pub fn newFile(allocator: std.mem.Allocator, name: []const u8, defaults: Defaults) ![]u8 {
    var fps_buffer: [32]u8 = undefined;
    const fps = if (defaults.rate.den == 1)
        try std.fmt.bufPrint(&fps_buffer, "{d}", .{defaults.rate.num})
    else
        try std.fmt.bufPrint(&fps_buffer, "\"{d}/{d}\"", .{ defaults.rate.num, defaults.rate.den });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const export_path = defaults.export_path orelse try std.fmt.bufPrint(&path_buffer, "{s}.mp4", .{name});
    const format =
        "--!strict\n" ++
        "-- A cutl1ne project. Edit it here or in cutl1ne; each picks up the other's changes.\n" ++
        "-- Paths are relative to this folder.\n" ++
        "\n" ++
        "return cutl1ne.project({{\n" ++
        "\tname = \"{s}\",\n" ++
        "\twidth = {d},\n" ++
        "\theight = {d},\n" ++
        "\tfps = {s},\n" ++
        "\tmedia = {{}},\n" ++
        "\ttimeline = {{\n" ++
        "\t\tvideo = {{\n" ++
        "\t\t\t{{ clips = {{}} }},\n" ++
        "\t\t}},\n" ++
        "\t\taudio = {{\n" ++
        "\t\t\t{{ clips = {{}} }},\n" ++
        "\t\t}},\n" ++
        "\t}},\n" ++
        "\texport = {{ path = \"{s}\", video = \"{t}\", audio = \"{t}\", quality = {d} }},\n" ++
        "}})\n";
    return std.fmt.allocPrint(allocator, format, .{ name, defaults.width, defaults.height, fps, export_path, defaults.video, defaults.audio, defaults.quality });
}

/// luau-lsp settings for VS Code; other editors take the same definitions file.
pub const vscode_settings =
    \\{
    \\  "files.associations": { "*.c1": "luau" },
    \\  "luau-lsp.types.definitionFiles": ["cutl1ne.d.luau"],
    \\  "luau-lsp.platform.type": "standard"
    \\}
    \\
;
pub const luaurc =
    \\{ "languageMode": "strict" }
    \\
;

fn expectFailure(source: []const u8, needle: []const u8) !void {
    var result = evaluate(std.testing.allocator, source, "interview.c1", "/p");
    switch (result) {
        .ok => |*p| {
            p.deinit();
            return error.TestExpectedFailure;
        },
        .failed => |f| {
            defer std.testing.allocator.free(f.message);
            if (std.mem.indexOf(u8, f.message, needle) == null) {
                std.debug.print("message: {s}\n", .{f.message});
                return error.TestUnexpectedMessage;
            }
        },
    }
}

test "a project evaluates with functions and resolves media against its folder" {
    const source =
        \\--!strict
        \\local function clip(n: number): string return "media/take-" .. n .. ".mov" end
        \\local media: {[string]: string} = { intro = "intro.mp4", abs = "/footage/a.mov" }
        \\for i = 1, 2 do media["take" .. i] = clip(i) end
        \\return cutl1ne.project({ name = "Interview", width = 3840, height = 2160, fps = "60000/1001", media = media })
    ;
    var result = evaluate(std.testing.allocator, source, "interview.c1", "/home/me/cut");
    defer switch (result) {
        .ok => |*p| p.deinit(),
        .failed => |f| std.testing.allocator.free(f.message),
    };
    const p = result.ok;
    try std.testing.expectEqualStrings("Interview", p.name);
    try std.testing.expect(p.width == 3840 and p.height == 2160 and p.rate.num == 60000 and p.rate.den == 1001);
    try std.testing.expectEqual(@as(usize, 2), p.timeline.tracks.items.len);
    try std.testing.expectEqualStrings("/home/me/cut/Interview.mp4", p.output.path);
    try std.testing.expectEqual(@as(usize, 4), p.media.len);
    try std.testing.expectEqualStrings("abs", p.media[0].name);
    try std.testing.expectEqualStrings("/footage/a.mov", p.media[0].path);
    try std.testing.expectEqualStrings("/home/me/cut/intro.mp4", p.media[1].path);
    try std.testing.expectEqualStrings("/home/me/cut/media/take-2.mov", p.media[3].path);
}

test "mistakes report the file and line" {
    try expectFailure("return cutl1ne.project({ width = 1920, height = 1080, fps = 24,\n media = { intro = 3 } })", "interview.c1:1: media.intro must be a file path string, or text such as { text = \"Title\" }");
    try expectFailure("return cutl1ne.project({ width = 1, height = 1, fps = 24, media = { t = { text = \"Hi\", size = 1 } } })", "interview.c1:1: media.t.size must be a number of pixels from 4 to 2000");
    try expectFailure("return cutl1ne.project({ width = 1, height = 1, fps = 24, media = { t = { text = \"Hi\", color = \"red\" } } })", "interview.c1:1: media.t.color must be a color such as \"#ffcc00\"");
    try expectFailure("local x = \nreturn 1", "interview.c1:2:");
    try expectFailure("return 5", "must end with `return cutl1ne.project");
    try expectFailure("error('no footage yet')", "interview.c1:1: no footage yet");
    try expectFailure("return cutl1ne.project({ width = 0, height = 1, fps = 24 })", "width must be a whole number");
}

test "the sandbox blocks file access and stops runaway scripts" {
    try expectFailure("io.open('/etc/passwd')", "interview.c1:1:");
    try expectFailure("cutl1ne.project = nil", "readonly");
    try expectFailure("while true do end", "took longer than 2000 ms");
}

test "timelines and export settings are read with precise error paths" {
    const source =
        \\return cutl1ne.project({ width = 1920, height = 1080, fps = 24,
        \\  media = { intro = "intro.mp4", tone = "tone.wav", title = { text = "Hello\nthere", size = 64, color = "#ffcc00" } },
        \\  timeline = {
        \\    video = { { speed = 2, height = 90, clips = { { media = "intro", at = "1s", from = "00:00:00:12", to = 3 } } } },
        \\    audio = { { clips = { { media = "tone", at = 0, from = "0s", to = "10s" } } }, { clips = {} } },
        \\  },
        \\  export = { path = "/renders/cut.mkv", video = "av1", audio = "opus", quality = 30 } })
    ;
    var result = evaluate(std.testing.allocator, source, "cut.c1", "/p");
    defer switch (result) {
        .ok => |*p| p.deinit(),
        .failed => |f| std.testing.allocator.free(f.message),
    };
    if (result == .failed) std.debug.print("{s}\n", .{result.failed.message});
    const p = result.ok;
    const tracks = p.timeline.tracks.items;
    try std.testing.expectEqual(@as(usize, 3), tracks.len);
    // The track's speed, from an older project, becomes its clip's.
    try std.testing.expect(tracks[0].kind == .video and tracks[0].clips.items[0].speed == 2 and tracks[0].height == 90);
    try std.testing.expectEqual(model.Clip{ .media = 0, .at = 24, .from = 12, .to = 72, .speed = 2 }, tracks[0].clips.items[0]);
    try std.testing.expect(tracks[1].kind == .audio and tracks[1].clips.items[0].to == 240 and tracks[2].clips.items.len == 0);
    try std.testing.expect(p.output.video == .av1 and p.output.audio == .opus and p.output.quality == 30);
    // Text media has no file, and keeps its words, size, and color.
    const title = p.media[p.mediaIndex("title").?];
    try std.testing.expect(title.path.len == 0 and title.text.?.size == 64 and title.text.?.color == 0xffcc00);
    try std.testing.expectEqualStrings("Hello\nthere", title.text.?.content);

    try expectFailure("return cutl1ne.project({ width = 1, height = 1, fps = 24, timeline = { video = { { clips = { { media = \"missing\", at = 0, from = 0, to = 1 } } } } } })", "timeline.video[1].clips[1].media names \"missing\"");
    try expectFailure("return cutl1ne.project({ width = 1, height = 1, fps = 24, media = { a = \"a\" }, timeline = { audio = { { clips = { { media = \"a\", at = 0, from = \"soon\", to = 1 } } } } } })", "timeline.audio[1].clips[1].from must be a time");
    try expectFailure("return cutl1ne.project({ width = 1, height = 1, fps = 24, media = { a = \"a\" }, timeline = { video = { { clips = { { media = \"a\", at = 0, from = 0, to = 2 }, { media = \"a\", at = 1, from = 0, to = 2 } } } } } })", "overlaps another clip");
    try expectFailure("return cutl1ne.project({ width = 1, height = 1, fps = 24, export = { video = \"divx\" } })", "export.video must be one of \"h264\", \"hevc\", \"av1\", \"vp9\", \"prores\"");
}

test "clip properties read as values or points, and write back the same" {
    const source =
        \\return cutl1ne.project({ width = 1920, height = 1080, fps = 24,
        \\  media = { intro = "intro.mp4", tone = "tone.wav" },
        \\  timeline = {
        \\    video = { { clips = { { media = "intro", at = 0, from = 0, to = "4s", opacity = 0.5 } } } },
        \\    audio = { { clips = { { media = "tone", at = 0, from = 0, to = "4s", volume = { { "00:00:03:00", 0 }, { "1s", 1.5 } } } } } },
        \\  } })
    ;
    var result = evaluate(std.testing.allocator, source, "cut.c1", "/p");
    defer switch (result) {
        .ok => |*p| p.deinit(),
        .failed => |f| std.testing.allocator.free(f.message),
    };
    if (result == .failed) std.debug.print("{s}\n", .{result.failed.message});
    const p = result.ok;
    const picture = p.timeline.tracks.items[0].clips.items[0];
    try std.testing.expectEqual(@as(f32, 0.5), picture.value(.opacity, 50));
    try std.testing.expectEqual(@as(f32, 0), picture.value(.brightness, 50));
    // Points come back in order, and the volume glides from 1.5 down to 0.
    const sound = p.timeline.tracks.items[1].clips.items[0];
    try std.testing.expectEqual(@as(f32, 0.75), sound.value(.volume, 48));

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const media_names = try p.mediaNames(std.testing.allocator);
    defer std.testing.allocator.free(media_names);
    try model.write(&out.writer, p.timeline, media_names, &.{}, p.rate, 0);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "to = \"00:00:04:00\", opacity = 0.5 },") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "volume = { { \"00:00:01:00\", 1.5 }, { \"00:00:03:00\", 0 } } },") != null);

    const base = "return cutl1ne.project({ width = 1, height = 1, fps = 24, media = { a = \"a\" }, timeline = { ";
    try expectFailure(base ++ "video = { { clips = { { media = \"a\", at = 0, from = 0, to = 2, volume = 1 } } } } } })", "timeline.video[1].clips[1].volume: video clips don't have volume");
    try expectFailure(base ++ "video = { { clips = { { media = \"a\", at = 0, from = 0, to = 2, opacity = 3 } } } } } })", "opacity must be from 0 to 1");
    try expectFailure(base ++ "audio = { { clips = { { media = \"a\", at = 0, from = 0, to = 2, volume = { { 0 } } } } } } } })", "volume[1] must be a { time, value } point");
}

test "clips read and write their color: input, LUT, and wheels" {
    const source =
        \\return cutl1ne.project({ width = 1920, height = 1080, fps = 24,
        \\  media = { a7 = "a7.mp4" },
        \\  luts = { teal = "luts/teal.cube" },
        \\  timeline = { video = { { clips = {
        \\    { media = "a7", at = 0, from = 0, to = 24, input = "slog3_cine", lut = "teal", lut_strength = 0.5, exposure = 1.5, lift = { 0.1, -0.2, 0.05 } },
        \\  } } } } })
    ;
    var result = evaluate(std.testing.allocator, source, "grade.c1", "/p");
    defer switch (result) {
        .ok => |*p| p.deinit(),
        .failed => |f| std.testing.allocator.free(f.message),
    };
    if (result == .failed) std.debug.print("{s}\n", .{result.failed.message});
    const p = result.ok;
    try std.testing.expectEqualStrings("/p/luts/teal.cube", p.luts[0].path);
    const clip = p.timeline.tracks.items[0].clips.items[0];
    try std.testing.expect(clip.input == .slog3_cine and clip.lut == 0 and clip.value(.lut_strength, 0) == 0.5 and clip.value(.exposure, 0) == 1.5);
    try std.testing.expect(clip.lift.x == 0.1 and clip.lift.y == -0.2 and clip.lift.master == 0.05 and clip.gain.isZero());
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try model.write(&out.writer, p.timeline, &.{"a7"}, &.{"teal"}, p.rate, 0);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "input = \"slog3_cine\", lut = \"teal\", lift = { 0.1, -0.2, 0.05 }, exposure = 1.5, lut_strength = 0.5 }") != null);

    const base = "return cutl1ne.project({ width = 1, height = 1, fps = 24, media = { a = \"a\" }, timeline = { video = { { clips = { { media = \"a\", at = 0, from = 0, to = 2, ";
    try expectFailure(base ++ "input = \"log\" } } } } } })", "timeline.video[1].clips[1].input must be \"rec709\", \"slog3_cine\", or \"slog3\"");
    try expectFailure(base ++ "lut = \"teal\" } } } } } })", "timeline.video[1].clips[1].lut names \"teal\", which is not in luts");
    try expectFailure(base ++ "gain = { 2, 0, 0 } } } } } } })", "timeline.video[1].clips[1].gain must be { x, y, master }, each from -1 to 1");
}
