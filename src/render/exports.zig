//! Exports running side by side, each on its own thread with its own progress.
//! The list belongs to the UI thread: jobs only update their atomic progress,
//! and post an event when they finish.
const std = @import("std");
const s = @import("chezui-sdl").c;
const compose = @import("compose.zig");

pub const State = enum { running, done, failed, cancelled };

pub const Job = struct {
    /// Shown in the list: the output file's name.
    name: []u8,
    path: [:0]u8,
    progress: compose.Progress = .{},
    /// Why it failed, from the encoder.
    message: [256]u8 = @splat(0),
    state: State = .running,
    thread: ?std.Thread = null,
    /// What the thread renders; the thread frees it.
    work: ?struct { snapshot: compose.Snapshot, settings: compose.ExportSettings } = null,
    event: u32,

    pub fn fraction(self: *const Job) f32 {
        if (self.state == .done) return 1;
        const total = self.progress.total.load(.monotonic);
        if (total == 0) return 0;
        return @as(f32, @floatFromInt(self.progress.done.load(.monotonic))) / @as(f32, @floatFromInt(total));
    }

    pub fn failure(self: *const Job) []const u8 {
        return std.mem.sliceTo(&self.message, 0);
    }

    fn run(job: *Job) void {
        var work = job.work.?;
        defer {
            work.snapshot.deinit();
            work.snapshot.allocator.free(work.settings.path);
        }
        var code: i32 = 0;
        compose.exportTimeline(work.snapshot.allocator, &work.snapshot, work.settings, &job.progress, &job.message) catch |err| {
            code = if (err == error.Cancelled) 1 else 2;
            if (err != error.Cancelled and job.message[0] == 0) _ = std.fmt.bufPrint(&job.message, "{t}", .{err}) catch {};
        };
        var event = std.mem.zeroes(s.SDL_Event);
        event.type = job.event;
        event.user.code = code;
        event.user.data1 = job;
        _ = s.SDL_PushEvent(&event);
    }
};

pub const Exports = struct {
    allocator: std.mem.Allocator,
    /// Newest first.
    jobs: std.ArrayList(*Job) = .empty,
    /// The event finished jobs post.
    event: u32,

    pub fn deinit(self: *Exports) void {
        for (self.jobs.items) |job| job.progress.cancel.store(true, .monotonic);
        for (self.jobs.items) |job| self.free(job);
        self.jobs.deinit(self.allocator);
    }

    fn free(self: *Exports, job: *Job) void {
        if (job.thread) |t| t.join();
        self.allocator.free(job.name);
        self.allocator.free(job.path);
        self.allocator.destroy(job);
    }

    /// Starts rendering `snapshot` with `settings`; both pass to the job.
    pub fn start(self: *Exports, snapshot: compose.Snapshot, settings: compose.ExportSettings) !*Job {
        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        const path = try self.allocator.dupeSentinel(u8, settings.path, 0);
        errdefer self.allocator.free(path);
        const name = try self.allocator.dupe(u8, std.fs.path.basename(settings.path));
        errdefer self.allocator.free(name);
        job.* = .{ .name = name, .path = path, .event = self.event, .work = .{ .snapshot = snapshot, .settings = settings } };
        try self.jobs.insert(self.allocator, 0, job);
        errdefer _ = self.jobs.orderedRemove(0);
        job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
        return job;
    }

    /// Called on the UI thread with the event a job posted. Returns the job.
    pub fn finished(self: *Exports, event: *const s.SDL_Event) ?*Job {
        const job: *Job = @ptrCast(@alignCast(event.user.data1 orelse return null));
        if (std.mem.indexOfScalar(*Job, self.jobs.items, job) == null) return null;
        if (job.thread) |t| t.join();
        job.thread = null;
        job.state = switch (event.user.code) {
            0 => .done,
            1 => .cancelled,
            else => .failed,
        };
        return job;
    }

    pub fn cancel(job: *Job) void {
        if (job.state == .running) job.progress.cancel.store(true, .monotonic);
    }

    pub fn cancelAll(self: *Exports) void {
        for (self.jobs.items) |job| cancel(job);
    }

    pub fn running(self: *const Exports) usize {
        var n: usize = 0;
        for (self.jobs.items) |job| n += @intFromBool(job.state == .running);
        return n;
    }

    /// Whether a running export writes to `path`.
    pub fn writing(self: *const Exports, path: []const u8) bool {
        for (self.jobs.items) |job| if (job.state == .running and std.mem.eql(u8, job.path, path)) return true;
        return false;
    }

    /// How far all running exports are together, by frames, from 0 to 1.
    pub fn fraction(self: *const Exports) f32 {
        var done: u64 = 0;
        var total: u64 = 0;
        for (self.jobs.items) |job| {
            if (job.state != .running) continue;
            done += job.progress.done.load(.monotonic);
            total += job.progress.total.load(.monotonic);
        }
        if (total == 0) return 0;
        return @floatCast(@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total)));
    }

    /// Forgets exports that ended, keeping the ones still running.
    pub fn clearFinished(self: *Exports) void {
        var i: usize = 0;
        while (i < self.jobs.items.len) {
            const job = self.jobs.items[i];
            if (job.state == .running) {
                i += 1;
                continue;
            }
            _ = self.jobs.orderedRemove(i);
            self.free(job);
        }
    }
};

test "progress adds up across running exports only" {
    const a = std.testing.allocator;
    var exports = Exports{ .allocator = a, .event = 0 };
    defer exports.jobs.deinit(a);
    var first = Job{ .name = &.{}, .path = undefined, .event = 0 };
    var second = Job{ .name = &.{}, .path = undefined, .event = 0 };
    var ended = Job{ .name = &.{}, .path = undefined, .event = 0, .state = .done };
    first.progress.total.store(100, .monotonic);
    first.progress.done.store(50, .monotonic);
    second.progress.total.store(300, .monotonic);
    second.progress.done.store(50, .monotonic);
    ended.progress.total.store(1000, .monotonic);
    try exports.jobs.appendSlice(a, &.{ &first, &second, &ended });
    try std.testing.expectEqual(@as(f32, 0.25), exports.fraction());
    try std.testing.expectEqual(@as(usize, 2), exports.running());
    try std.testing.expectEqual(@as(f32, 1), ended.fraction());
    Exports.cancel(&second);
    try std.testing.expect(second.progress.cancel.load(.monotonic));
    try std.testing.expect(!ended.progress.cancel.load(.monotonic));
}
