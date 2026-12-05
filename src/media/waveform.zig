//! Waveforms for the timeline's audio clips. A worker thread decodes each file's
//! sound once into peak levels and sends them back a few seconds at a time, so a
//! long recording's waveform fills in as it's read.
const std = @import("std");
const s = @import("chezui-sdl").c;
const Audio = @import("stream.zig").Audio;

/// Peak levels per second of sound.
pub const peaks_per_second = 400;
/// Decoding at a low rate is plenty for peaks, and quick.
const sample_rate = 16000;
const samples_per_peak = sample_rate / peaks_per_second;
/// Peaks are sent back after this many seconds of sound.
const chunk_seconds = 5;

/// A file's peak levels so far, each the loudest sample of its slice, from 0 to 1.
pub const Peaks = struct {
    levels: std.ArrayList(f32) = .empty,
    done: bool = false,

    /// The loudest level between `from` and `to` seconds. Wide spans look at up
    /// to 32 evenly spread peaks, which keeps drawing quick at any zoom.
    pub fn level(self: *const Peaks, from: f64, to: f64) f32 {
        const n = self.levels.items.len;
        if (n == 0) return 0;
        const first: usize = @intFromFloat(std.math.clamp(from * peaks_per_second, 0, @as(f64, @floatFromInt(n - 1))));
        const last: usize = @intFromFloat(std.math.clamp(to * peaks_per_second, @as(f64, @floatFromInt(first)), @as(f64, @floatFromInt(n - 1))));
        const stride = @max(1, (last - first + 1) / 32);
        var top: f32 = 0;
        var i = first;
        while (i <= last) : (i += stride) top = @max(top, self.levels.items[i]);
        return top;
    }
};

const Request = struct { media: u32, path: [:0]u8, seconds: f64 };

const Chunk = struct {
    media: u32,
    levels: []f32,
    done: bool,
};

pub const Waveforms = struct {
    allocator: std.mem.Allocator,
    /// The SDL event type that carries decoded peaks.
    event: u32,
    mutex: *s.SDL_Mutex,
    wake: *s.SDL_Condition,
    thread: ?*s.SDL_Thread = null,

    // Shared with the worker, under `mutex`.
    requests: std.ArrayList(Request) = .empty,
    quit: bool = false,

    // The UI thread's own: every file asked for, by the library's file id.
    files: std.AutoHashMapUnmanaged(u32, Peaks) = .empty,

    pub fn create(allocator: std.mem.Allocator) !*Waveforms {
        const self = try allocator.create(Waveforms);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .event = s.SDL_RegisterEvents(1),
            .mutex = s.SDL_CreateMutex() orelse return error.Sdl,
            .wake = s.SDL_CreateCondition() orelse return error.Sdl,
        };
        self.thread = s.SDL_CreateThread(run, "waveforms", self);
        return self;
    }

    pub fn destroy(self: *Waveforms) void {
        s.SDL_LockMutex(self.mutex);
        self.quit = true;
        s.SDL_SignalCondition(self.wake);
        s.SDL_UnlockMutex(self.mutex);
        if (self.thread) |thread| s.SDL_WaitThread(thread, null);
        for (self.requests.items) |request| self.allocator.free(request.path);
        self.requests.deinit(self.allocator);
        var files = self.files.valueIterator();
        while (files.next()) |peaks| peaks.levels.deinit(self.allocator);
        self.files.deinit(self.allocator);
        s.SDL_DestroyCondition(self.wake);
        s.SDL_DestroyMutex(self.mutex);
        self.allocator.destroy(self);
    }

    /// The peaks of file `media`, which may still be filling in. The first call
    /// for a file starts reading it; `seconds` is its length.
    pub fn get(self: *Waveforms, media: u32, path: []const u8, seconds: f64) ?*const Peaks {
        if (self.files.getPtr(media)) |peaks| return peaks;
        self.files.put(self.allocator, media, .{}) catch return null;
        const owned = self.allocator.dupeSentinel(u8, path, 0) catch return null;
        s.SDL_LockMutex(self.mutex);
        defer s.SDL_UnlockMutex(self.mutex);
        self.requests.append(self.allocator, .{ .media = media, .path = owned, .seconds = seconds }) catch {
            self.allocator.free(owned);
            return null;
        };
        s.SDL_SignalCondition(self.wake);
        return self.files.getPtr(media);
    }

    /// Whether any waveform is still being read.
    pub fn busy(self: *const Waveforms) bool {
        var files = self.files.valueIterator();
        while (files.next()) |peaks| if (!peaks.done) return true;
        return false;
    }

    /// Adds peaks from `event` to their file. Returns whether the event was one.
    pub fn finish(self: *Waveforms, event: *const s.SDL_Event) bool {
        if (event.type != self.event) return false;
        const chunk: *Chunk = @ptrCast(@alignCast(event.user.data1 orelse return true));
        defer {
            self.allocator.free(chunk.levels);
            self.allocator.destroy(chunk);
        }
        const peaks = self.files.getPtr(chunk.media) orelse return true;
        peaks.levels.appendSlice(self.allocator, chunk.levels) catch {};
        peaks.done = chunk.done;
        return true;
    }

    fn post(self: *Waveforms, media: u32, levels: []f32, done: bool) void {
        const chunk = self.allocator.create(Chunk) catch return self.allocator.free(levels);
        chunk.* = .{ .media = media, .levels = levels, .done = done };
        var event = std.mem.zeroes(s.SDL_Event);
        event.type = self.event;
        event.user.data1 = chunk;
        if (!s.SDL_PushEvent(&event)) {
            self.allocator.free(levels);
            self.allocator.destroy(chunk);
        }
    }

    fn run(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Waveforms = @ptrCast(@alignCast(data.?));
        while (true) {
            s.SDL_LockMutex(self.mutex);
            while (!self.quit and self.requests.items.len == 0) s.SDL_WaitCondition(self.wake, self.mutex);
            if (self.quit) {
                s.SDL_UnlockMutex(self.mutex);
                return 0;
            }
            const request = self.requests.orderedRemove(0);
            s.SDL_UnlockMutex(self.mutex);
            defer self.allocator.free(request.path);
            self.read(request);
        }
    }

    /// Reads a file's sound from start to end, posting peaks every few seconds.
    fn read(self: *Waveforms, request: Request) void {
        const audio = Audio.openAtRate(request.path, sample_rate) orelse return self.post(request.media, &.{}, true);
        defer audio.close();
        const total: usize = @intFromFloat(@ceil(request.seconds * peaks_per_second));
        const chunk_peaks = chunk_seconds * peaks_per_second;
        const samples = self.allocator.alloc(f32, chunk_peaks * samples_per_peak * 2) catch return self.post(request.media, &.{}, true);
        defer self.allocator.free(samples);
        var done: usize = 0;
        while (done < total) {
            if (self.stopping()) return;
            const count: usize = @min(chunk_peaks, total - done);
            const out = samples[0 .. count * samples_per_peak * 2];
            audio.read(@as(f64, @floatFromInt(done)) / peaks_per_second, out);
            const levels = self.allocator.alloc(f32, count) catch return self.post(request.media, &.{}, true);
            for (levels, 0..) |*level, i| level.* = loudest(out[i * samples_per_peak * 2 ..][0 .. samples_per_peak * 2]);
            done += count;
            self.post(request.media, levels, done >= total);
        }
        if (total == 0) self.post(request.media, &.{}, true);
    }

    fn stopping(self: *Waveforms) bool {
        s.SDL_LockMutex(self.mutex);
        defer s.SDL_UnlockMutex(self.mutex);
        return self.quit;
    }
};

/// The loudest sample, as a level from 0 to 1.
fn loudest(samples: []const f32) f32 {
    var peak: f32 = 0;
    for (samples) |sample| peak = @max(peak, @abs(sample));
    return @min(peak, 1);
}

test "levels take the loudest peak in a span, at any width" {
    var peaks = Peaks{};
    defer peaks.levels.deinit(std.testing.allocator);
    try peaks.levels.appendNTimes(std.testing.allocator, 0.1, peaks_per_second * 10);
    peaks.levels.items[peaks_per_second * 2] = 0.9;
    // A narrow span finds the spike exactly...
    try std.testing.expectEqual(@as(f32, 0.9), peaks.level(2, 2.001));
    try std.testing.expectEqual(@as(f32, 0.1), peaks.level(3, 4));
    // ...and spans past the end are clamped.
    try std.testing.expectEqual(@as(f32, 0.1), peaks.level(50, 60));
    try std.testing.expectEqual(@as(f32, 0.5), loudest(&.{ 0.2, -0.5, 0.3 }));
}
