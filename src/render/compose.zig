//! Turns a timeline into pictures and sound: the frame shown at any time, the mix
//! of audio tracks over any span, and whole-project exports. Each thread that
//! renders keeps its own `Sources`, since decoders aren't shared across threads.
const std = @import("std");
const model = @import("../timeline/model.zig");
const stream = @import("../media/stream.zig");

/// What a render needs from a project, copied so a thread can keep rendering
/// while the editor changes the original.
pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    paths: [][:0]u8,
    timeline: model.Timeline,
    rate: model.Rate,
    width: u32,
    height: u32,

    pub fn init(allocator: std.mem.Allocator, paths: []const []const u8, timeline: model.Timeline, rate: model.Rate, width: u32, height: u32) !Snapshot {
        const owned = try allocator.alloc([:0]u8, paths.len);
        var done: usize = 0;
        errdefer {
            for (owned[0..done]) |p| allocator.free(p);
            allocator.free(owned);
        }
        for (paths, 0..) |p, i| {
            owned[i] = try allocator.dupeSentinel(u8, p, 0);
            done += 1;
        }
        return .{ .allocator = allocator, .paths = owned, .timeline = try timeline.clone(allocator), .rate = rate, .width = width, .height = height };
    }

    /// Whether both snapshots read the same files, so decoders opened for one serve the other.
    pub fn sameMedia(self: *const Snapshot, other: *const Snapshot) bool {
        if (self.paths.len != other.paths.len) return false;
        for (self.paths, other.paths) |a, b| if (!std.mem.eql(u8, a, b)) return false;
        return true;
    }

    pub fn deinit(self: *Snapshot) void {
        for (self.paths) |p| self.allocator.free(p);
        self.allocator.free(self.paths);
        self.timeline.deinit(self.allocator);
    }
};

/// Open decoders, by media file and, for audio, by speed.
pub const Sources = struct {
    allocator: std.mem.Allocator,
    videos: std.AutoHashMapUnmanaged(u32, ?*stream.Video) = .empty,
    audios: std.AutoHashMapUnmanaged(AudioKey, ?*stream.Audio) = .empty,
    scratch: []f32 = &.{},

    const AudioKey = struct { media: u32, speed: u64, track: usize };

    pub fn init(allocator: std.mem.Allocator) Sources {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Sources) void {
        var v = self.videos.valueIterator();
        while (v.next()) |reader| if (reader.*) |x| x.close();
        var a = self.audios.valueIterator();
        while (a.next()) |reader| if (reader.*) |x| x.close();
        self.videos.deinit(self.allocator);
        self.audios.deinit(self.allocator);
        self.allocator.free(self.scratch);
    }

    fn video(self: *Sources, snapshot: *const Snapshot, media: u32) ?*stream.Video {
        const entry = self.videos.getOrPut(self.allocator, media) catch return null;
        if (!entry.found_existing) entry.value_ptr.* = stream.Video.open(snapshot.paths[media]);
        return entry.value_ptr.*;
    }

    /// Each track keeps its own audio readers, so tracks playing the same file
    /// read sequentially instead of seeking against each other.
    fn audio(self: *Sources, snapshot: *const Snapshot, media: u32, speed: f64, track: usize) ?*stream.Audio {
        const key = AudioKey{ .media = media, .speed = @bitCast(speed), .track = track };
        const entry = self.audios.getOrPut(self.allocator, key) catch return null;
        if (!entry.found_existing) entry.value_ptr.* = stream.Audio.open(snapshot.paths[media], speed);
        return entry.value_ptr.*;
    }

    /// Renders timeline frame `t` into `rgba`: the topmost video clip at that
    /// time, fitted inside `width` × `height`, or black. Returns whether a clip showed.
    pub fn frame(self: *Sources, snapshot: *const Snapshot, t: i64, width: u32, height: u32, rgba: []u8) bool {
        const tracks = snapshot.timeline.tracks.items;
        var i = tracks.len;
        // Later video tracks sit above earlier ones, as V2 covers V1.
        while (i > 0) {
            i -= 1;
            const track = tracks[i];
            if (track.kind != .video) continue;
            const clip = track.clipAt(t) orelse continue;
            const media = track.clips.items[clip].media;
            const reader = self.video(snapshot, media) orelse continue;
            const seconds = snapshot.rate.seconds(track.sourceFrame(clip, t));
            if (reader.frame(seconds, width, height, rgba)) return true;
        }
        black(rgba[0 .. width * height * 4]);
        return false;
    }

    /// Mixes every audio track over `out.len / 2` stereo frames starting at
    /// timeline time `seconds`. Overlapping tracks add, then clip at full scale.
    pub fn mix(self: *Sources, snapshot: *const Snapshot, seconds: f64, out: []f32) void {
        @memset(out, 0);
        const frames = out.len / 2;
        if (self.scratch.len < out.len) {
            self.allocator.free(self.scratch);
            self.scratch = self.allocator.alloc(f32, out.len) catch return;
        }
        const span_end = seconds + @as(f64, @floatFromInt(frames)) / stream.sample_rate;
        for (snapshot.timeline.tracks.items, 0..) |track, ti| {
            if (track.kind != .audio) continue;
            for (track.clips.items) |clip| {
                const start = snapshot.rate.seconds(clip.at);
                const end = snapshot.rate.seconds(track.end(clip));
                if (end <= seconds or start >= span_end) continue;
                const from = @max(start, seconds);
                const to = @min(end, span_end);
                const first: usize = @intFromFloat(@round((from - seconds) * stream.sample_rate));
                const last: usize = @min(frames, @as(usize, @intFromFloat(@round((to - seconds) * stream.sample_rate))));
                if (last <= first) continue;
                const reader = self.audio(snapshot, clip.media, track.speed, ti) orelse continue;
                const source = snapshot.rate.seconds(clip.from) + (from - start) * track.speed;
                const part = self.scratch[0 .. (last - first) * 2];
                reader.read(source, part);
                for (part, out[first * 2 .. last * 2]) |s, *o| o.* += s;
            }
        }
        for (out) |*s| s.* = std.math.clamp(s.*, -1, 1);
    }
};

fn black(rgba: []u8) void {
    var i: usize = 0;
    while (i < rgba.len) : (i += 4) {
        rgba[i] = 0;
        rgba[i + 1] = 0;
        rgba[i + 2] = 0;
        rgba[i + 3] = 255;
    }
}

pub const ExportSettings = struct {
    path: [:0]const u8,
    video: [:0]const u8,
    audio: [:0]const u8,
    quality: u8,
};

/// Progress and cancellation shared with the thread that runs an export.
pub const Progress = struct {
    done: std.atomic.Value(u32) = .init(0),
    total: std.atomic.Value(u32) = .init(0),
    cancel: std.atomic.Value(bool) = .init(false),
};

pub const ExportError = error{ EncoderFailed, WriteFailed, Cancelled, OutOfMemory, EmptyTimeline };

/// Renders the whole timeline to `settings.path`. On failure, `message` explains why.
pub fn exportTimeline(allocator: std.mem.Allocator, snapshot: *const Snapshot, settings: ExportSettings, progress: *Progress, message: []u8) ExportError!void {
    const frames = snapshot.timeline.duration();
    if (frames == 0) return error.EmptyTimeline;
    progress.total.store(@intCast(frames), .monotonic);
    // Most encoders need even dimensions.
    const width = snapshot.width & ~@as(u32, 1);
    const height = snapshot.height & ~@as(u32, 1);
    const encoder = stream.Encoder.open(settings.path, .{ .width = width, .height = height, .fps_num = snapshot.rate.num, .fps_den = snapshot.rate.den, .video = settings.video, .quality = settings.quality, .audio = settings.audio }, message) orelse return error.EncoderFailed;
    errdefer encoder.abort();
    var sources = Sources.init(allocator);
    defer sources.deinit();
    const picture = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(picture);
    var samples: std.ArrayList(f32) = .empty;
    defer samples.deinit(allocator);
    // Audio follows video exactly, frame by frame, so rounding never drifts.
    var samples_written: u64 = 0;
    var t: i64 = 0;
    while (t < frames) : (t += 1) {
        if (progress.cancel.load(.monotonic)) return error.Cancelled;
        _ = sources.frame(snapshot, t, width, height, picture);
        if (!encoder.video(picture)) return error.WriteFailed;
        const until: u64 = @intFromFloat(@round(snapshot.rate.seconds(t + 1) * stream.sample_rate));
        const count = until - samples_written;
        try samples.resize(allocator, count * 2);
        sources.mix(snapshot, @as(f64, @floatFromInt(samples_written)) / stream.sample_rate, samples.items);
        if (!encoder.audio(samples.items)) return error.WriteFailed;
        samples_written = until;
        progress.done.store(@intCast(t + 1), .monotonic);
    }
    if (!encoder.finish()) return error.WriteFailed;
}

test "exports compose the top video track and mix sped-up audio" {
    const a = std.testing.allocator;
    var buffer: [256]u8 = undefined;
    var message: [256]u8 = undefined;
    // Sources: a red clip and a blue one, each with a tone.
    var source_paths: [2][256]u8 = undefined;
    const colors = [2][3]u8{ .{ 220, 20, 20 }, .{ 20, 20, 220 } };
    var paths: [2][]const u8 = undefined;
    for (colors, 0..) |color, n| {
        const p = stream.scratchPath(&source_paths[n], if (n == 0) "cutl1ne-compose-red.mp4" else "cutl1ne-compose-blue.mp4");
        paths[n] = p;
        const e = stream.Encoder.open(p, .{ .width = 32, .height = 18, .fps_num = 24, .fps_den = 1, .video = "libx264", .quality = 18, .audio = "aac" }, &message) orelse return error.EncoderFailed;
        var rgba: [32 * 18 * 4]u8 = undefined;
        var i: usize = 0;
        while (i < rgba.len) : (i += 4) @memcpy(rgba[i..][0..4], &[4]u8{ color[0], color[1], color[2], 255 });
        var tone: [2000 * 2]f32 = undefined;
        for (0..96) |f| {
            try std.testing.expect(e.video(&rgba));
            for (0..2000) |s| {
                const v: f32 = @floatCast(0.3 * @sin(@as(f64, @floatFromInt(f * 2000 + s)) * 0.06));
                tone[s * 2] = v;
                tone[s * 2 + 1] = v;
            }
            try std.testing.expect(e.audio(&tone));
        }
        try std.testing.expect(e.finish());
    }
    // Red on V1 for two seconds, blue on V2 covering its second half, and red's
    // audio at double speed on A1.
    var timeline = model.Timeline{};
    defer timeline.deinit(a);
    var v1 = model.Track{ .kind = .video };
    try v1.clips.append(a, .{ .media = 0, .at = 0, .from = 0, .to = 48 });
    var v2 = model.Track{ .kind = .video };
    try v2.clips.append(a, .{ .media = 1, .at = 24, .from = 0, .to = 24 });
    var a1 = model.Track{ .kind = .audio, .speed = 2 };
    try a1.clips.append(a, .{ .media = 0, .at = 0, .from = 0, .to = 96 });
    try timeline.tracks.appendSlice(a, &.{ v1, v2, a1 });
    var snapshot = try Snapshot.init(a, &paths, timeline, .{ .num = 24, .den = 1 }, 32, 18);
    defer snapshot.deinit();

    var sources = Sources.init(a);
    defer sources.deinit();
    var rgba: [32 * 18 * 4]u8 = undefined;
    const center = (9 * 32 + 16) * 4;
    try std.testing.expect(sources.frame(&snapshot, 12, 32, 18, &rgba) and rgba[center] > 150);
    try std.testing.expect(sources.frame(&snapshot, 36, 32, 18, &rgba) and rgba[center + 2] > 150);
    try std.testing.expect(!sources.frame(&snapshot, 60, 32, 18, &rgba) and rgba[center] == 0);
    var mix: [4800 * 2]f32 = undefined;
    sources.mix(&snapshot, 1.0, &mix);
    var peak: f32 = 0;
    for (mix) |s| peak = @max(peak, @abs(s));
    try std.testing.expect(peak > 0.1);
    sources.mix(&snapshot, 2.5, &mix);
    for (mix) |s| try std.testing.expectEqual(@as(f32, 0), s);

    const out = stream.scratchPath(&buffer, "cutl1ne-compose-export.mkv");
    var progress = Progress{};
    try exportTimeline(a, &snapshot, .{ .path = out, .video = "libx264", .audio = "aac", .quality = 20 }, &progress, &message);
    try std.testing.expectEqual(@as(u32, 48), progress.done.load(.monotonic));
    const check = stream.Video.open(out) orelse return error.OpenFailed;
    defer check.close();
    try std.testing.expect(check.frame(0.5, 32, 18, &rgba) and rgba[center] > 150);
    try std.testing.expect(check.frame(1.5, 32, 18, &rgba) and rgba[center + 2] > 150);
}
