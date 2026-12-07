//! Small frames from video files for the timeline's filmstrips. A worker thread
//! decodes them in the order the timeline last asked for them, newest first, and
//! hands them back through SDL's event queue; the UI thread uploads them as
//! textures and keeps the most recently used.
const std = @import("std");
const backend = @import("chezui-sdl");
const s = backend.c;
const Video = @import("stream.zig").Video;

/// A thumbnail: a frame of one imported file, by the library's file id and the
/// source frame at the project's rate.
pub const Key = struct { media: u32, frame: i64 };

/// The tallest thumbnail decoded; wider files get wider thumbnails.
pub const height = 90;

const max_textures = 600;
/// Requests the timeline hasn't drawn for this many frames are dropped.
const stale_after = 60;
const max_readers = 4;

const Request = struct {
    key: Key,
    path: [:0]u8,
    seconds: f64,
    width: u32,
    /// The draw that last asked for it.
    generation: u64,
};

const Result = struct {
    key: Key,
    width: u32,
    /// Null when the frame couldn't be read, or the request was dropped.
    pixels: ?[]u8,
};

const Entry = struct { texture: *s.SDL_Texture, used: u64 };

pub const Filmstrip = struct {
    allocator: std.mem.Allocator,
    /// The SDL event type that carries finished thumbnails.
    event: u32,
    mutex: *s.SDL_Mutex,
    wake: *s.SDL_Condition,
    thread: ?*s.SDL_Thread = null,

    // Shared with the worker, under `mutex`.
    requests: std.ArrayList(Request) = .empty,
    generation: u64 = 0,
    quit: bool = false,

    // The UI thread's own.
    textures: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    pending: std.AutoHashMapUnmanaged(Key, void) = .empty,
    frame: u64 = 0,

    pub fn create(allocator: std.mem.Allocator) !*Filmstrip {
        const self = try allocator.create(Filmstrip);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .event = s.SDL_RegisterEvents(1),
            .mutex = s.SDL_CreateMutex() orelse return error.Sdl,
            .wake = s.SDL_CreateCondition() orelse return error.Sdl,
        };
        self.thread = s.SDL_CreateThread(run, "filmstrip", self);
        return self;
    }

    pub fn destroy(self: *Filmstrip) void {
        s.SDL_LockMutex(self.mutex);
        self.quit = true;
        s.SDL_SignalCondition(self.wake);
        s.SDL_UnlockMutex(self.mutex);
        if (self.thread) |thread| s.SDL_WaitThread(thread, null);
        for (self.requests.items) |request| self.allocator.free(request.path);
        self.requests.deinit(self.allocator);
        var textures = self.textures.valueIterator();
        while (textures.next()) |entry| s.SDL_DestroyTexture(entry.texture);
        self.textures.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        s.SDL_DestroyCondition(self.wake);
        s.SDL_DestroyMutex(self.mutex);
        self.allocator.destroy(self);
    }

    /// Starts a new draw: requests made from now on come first.
    pub fn beginFrame(self: *Filmstrip) void {
        self.frame += 1;
        s.SDL_LockMutex(self.mutex);
        self.generation = self.frame;
        s.SDL_UnlockMutex(self.mutex);
    }

    /// The thumbnail for `key`, or null while it's decoded. `width` is its width at
    /// `height`, matching the file's shape, and `seconds` is the time in `path`.
    pub fn get(self: *Filmstrip, key: Key, path: []const u8, seconds: f64, width: u32) ?*s.SDL_Texture {
        if (self.textures.getPtr(key)) |entry| {
            entry.used = self.frame;
            return entry.texture;
        }
        s.SDL_LockMutex(self.mutex);
        defer s.SDL_UnlockMutex(self.mutex);
        if (self.pending.contains(key)) {
            // Still wanted: keep it with this draw's requests.
            for (self.requests.items) |*request| if (std.meta.eql(request.key, key)) {
                request.generation = self.frame;
            };
            return null;
        }
        const owned = self.allocator.dupeSentinel(u8, path, 0) catch return null;
        self.requests.append(self.allocator, .{ .key = key, .path = owned, .seconds = seconds, .width = width, .generation = self.frame }) catch {
            self.allocator.free(owned);
            return null;
        };
        self.pending.put(self.allocator, key, {}) catch {};
        s.SDL_SignalCondition(self.wake);
        return null;
    }

    /// Lets go of every thumbnail's picture, as the timeline moves to another
    /// window's renderer. Thumbnails still decoding arrive as usual.
    pub fn clear(self: *Filmstrip) void {
        var textures = self.textures.valueIterator();
        while (textures.next()) |entry| s.SDL_DestroyTexture(entry.texture);
        self.textures.clearRetainingCapacity();
    }

    /// Whether thumbnails are still being decoded.
    pub fn busy(self: *const Filmstrip) bool {
        return self.pending.count() > 0;
    }

    /// Takes a finished thumbnail from `event`. Returns whether the event was one.
    pub fn finish(self: *Filmstrip, renderer: *s.SDL_Renderer, event: *const s.SDL_Event) bool {
        if (event.type != self.event) return false;
        const result: *Result = @ptrCast(@alignCast(event.user.data1 orelse return true));
        defer self.allocator.destroy(result);
        _ = self.pending.remove(result.key);
        const pixels = result.pixels orelse return true;
        defer self.allocator.free(pixels);
        const texture = backend.texture(renderer, @intCast(result.width), height, pixels) catch return true;
        if (self.textures.count() >= max_textures) self.evict();
        self.textures.put(self.allocator, result.key, .{ .texture = texture, .used = self.frame }) catch s.SDL_DestroyTexture(texture);
        return true;
    }

    /// Frees the least recently drawn sixth of the thumbnails.
    fn evict(self: *Filmstrip) void {
        var oldest: u64 = std.math.maxInt(u64);
        var newest: u64 = 0;
        var entries = self.textures.valueIterator();
        while (entries.next()) |entry| {
            oldest = @min(oldest, entry.used);
            newest = @max(newest, entry.used);
        }
        const cutoff = oldest + (newest - oldest) / 6 + 1;
        var it = self.textures.iterator();
        var doomed: std.ArrayList(Key) = .empty;
        defer doomed.deinit(self.allocator);
        while (it.next()) |item| if (item.value_ptr.used < cutoff) doomed.append(self.allocator, item.key_ptr.*) catch break;
        for (doomed.items) |key| if (self.textures.fetchRemove(key)) |removed| s.SDL_DestroyTexture(removed.value.texture);
    }

    // --- The worker ----------------------------------------------------------

    /// The next request: the newest draw's, in the order it asked (left to right,
    /// so decoding mostly reads forward); then older ones. Long-stale requests
    /// are dropped and reported, so they can be asked for again.
    fn next(self: *Filmstrip, dropped: *std.ArrayList(Request)) ?Request {
        var i: usize = 0;
        while (i < self.requests.items.len) {
            if (self.requests.items[i].generation + stale_after < self.generation) {
                const stale = self.requests.orderedRemove(i);
                // Without room to report it, it's decoded after all rather than lost.
                dropped.append(self.allocator, stale) catch {
                    self.requests.insert(self.allocator, i, stale) catch self.allocator.free(stale.path);
                    i += 1;
                };
            } else i += 1;
        }
        if (self.requests.items.len == 0) return null;
        var best: usize = 0;
        for (self.requests.items, 0..) |request, j| {
            if (request.generation > self.requests.items[best].generation) best = j;
        }
        return self.requests.orderedRemove(best);
    }

    fn post(self: *Filmstrip, key: Key, width: u32, pixels: ?[]u8) void {
        const result = self.allocator.create(Result) catch {
            if (pixels) |p| self.allocator.free(p);
            return;
        };
        result.* = .{ .key = key, .width = width, .pixels = pixels };
        var event = std.mem.zeroes(s.SDL_Event);
        event.type = self.event;
        event.user.data1 = result;
        if (!s.SDL_PushEvent(&event)) {
            if (pixels) |p| self.allocator.free(p);
            self.allocator.destroy(result);
        }
    }

    fn run(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Filmstrip = @ptrCast(@alignCast(data.?));
        var readers = Readers{ .allocator = self.allocator };
        defer readers.deinit();
        var dropped: std.ArrayList(Request) = .empty;
        defer dropped.deinit(self.allocator);
        while (true) {
            s.SDL_LockMutex(self.mutex);
            var request: ?Request = null;
            while (!self.quit) {
                request = self.next(&dropped);
                if (request != null or dropped.items.len > 0) break;
                s.SDL_WaitCondition(self.wake, self.mutex);
            }
            const quit = self.quit;
            s.SDL_UnlockMutex(self.mutex);
            for (dropped.items) |stale| {
                self.post(stale.key, stale.width, null);
                self.allocator.free(stale.path);
            }
            dropped.clearRetainingCapacity();
            if (quit) {
                if (request) |r| self.allocator.free(r.path);
                return 0;
            }
            const r = request orelse continue;
            defer self.allocator.free(r.path);
            const pixels = self.allocator.alloc(u8, r.width * height * 4) catch {
                self.post(r.key, r.width, null);
                continue;
            };
            const video = readers.open(r.path);
            if (video == null or !video.?.frame(r.seconds, r.width, height, pixels)) {
                self.allocator.free(pixels);
                self.post(r.key, r.width, null);
                continue;
            }
            self.post(r.key, r.width, pixels);
        }
    }
};

/// The worker's open files, so reading on through a file doesn't reopen it.
const Readers = struct {
    allocator: std.mem.Allocator,
    open_files: [max_readers]?struct { path: [:0]u8, video: *Video, used: u64 } = @splat(null),
    clock: u64 = 0,

    fn open(self: *Readers, path: [:0]const u8) ?*Video {
        self.clock += 1;
        for (&self.open_files) |*slot| if (slot.*) |*file| if (std.mem.eql(u8, file.path, path)) {
            file.used = self.clock;
            return file.video;
        };
        // Reuse an empty slot, or else the least recently used one.
        var target: usize = 0;
        for (self.open_files, 0..) |slot, i| {
            const file = slot orelse {
                target = i;
                break;
            };
            if (file.used < self.open_files[target].?.used) target = i;
        }
        if (self.open_files[target]) |file| {
            file.video.close();
            self.allocator.free(file.path);
            self.open_files[target] = null;
        }
        const video = Video.open(path) orelse return null;
        const owned = self.allocator.dupeSentinel(u8, path, 0) catch {
            video.close();
            return null;
        };
        self.open_files[target] = .{ .path = owned, .video = video, .used = self.clock };
        return video;
    }

    fn deinit(self: *Readers) void {
        for (self.open_files) |slot| if (slot) |file| {
            file.video.close();
            self.allocator.free(file.path);
        };
    }
};

/// The source frame a tile shows, snapped to a power-of-two grid no coarser than
/// the tiles are apart: each tile still shows its own frame, and small zoom
/// changes mostly land on thumbnails already decoded.
pub fn snap(frame: i64, frames_per_tile: f64) i64 {
    var step: i64 = 1;
    while (@as(f64, @floatFromInt(step * 2)) <= frames_per_tile and step < 1 << 20) step *= 2;
    return @divFloor(frame, step) * step;
}

test "tiles snap to a power-of-two grid no coarser than they're apart" {
    try std.testing.expectEqual(@as(i64, 37), snap(37, 1));
    try std.testing.expectEqual(@as(i64, 36), snap(37, 5));
    try std.testing.expectEqual(@as(i64, 32), snap(37, 8));
    try std.testing.expectEqual(@as(i64, 0), snap(37, 100));
    // Neighboring tiles never share a frame.
    for ([_]f64{ 1, 3, 21.3, 40, 100 }) |spacing| {
        var x: f64 = 0;
        while (x < 2000) : (x += spacing) {
            const here: i64 = @intFromFloat(x);
            try std.testing.expect(snap(here, spacing) != snap(@intFromFloat(x + spacing), spacing));
        }
    }
    // Close zoom levels share a grid.
    try std.testing.expectEqual(snap(1000, 40), snap(1000, 60));
}
