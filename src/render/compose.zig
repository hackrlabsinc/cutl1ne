//! Turns a timeline into pictures and sound: the frame shown at any time, the mix
//! of audio tracks over any span, and whole-project exports. Each thread that
//! renders keeps its own `Sources`, since decoders aren't shared across threads.
const std = @import("std");
const model = @import("../timeline/model.zig");
const stream = @import("../media/stream.zig");
const project = @import("../project/project.zig");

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

    /// A snapshot of `p` showing `timeline`, which may be a draft of its own.
    pub fn fromProject(allocator: std.mem.Allocator, p: *const project.Project, timeline: model.Timeline) !Snapshot {
        const paths = try allocator.alloc([]const u8, p.media.len);
        defer allocator.free(paths);
        for (p.media, paths) |m, *path| path.* = m.path;
        return init(allocator, paths, timeline, p.rate, p.width, p.height);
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
    videos: std.AutoHashMapUnmanaged(VideoKey, ?*stream.Video) = .empty,
    audios: std.AutoHashMapUnmanaged(AudioKey, ?*stream.Audio) = .empty,
    scratch: []f32 = &.{},
    /// A layer's pixels before they're blended into the frame.
    layer: []u8 = &.{},

    const VideoKey = struct { media: u32, track: usize };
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
        self.allocator.free(self.layer);
    }

    /// Each track keeps its own video readers too, so layers showing the same
    /// file at different times don't seek against each other.
    fn video(self: *Sources, snapshot: *const Snapshot, media: u32, track: usize) ?*stream.Video {
        const entry = self.videos.getOrPut(self.allocator, .{ .media = media, .track = track }) catch return null;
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

    /// Renders timeline frame `t` into `rgba`, `width` × `height`: the video
    /// clips at that time, each fitted inside the frame, with later tracks over
    /// earlier ones as V2 covers V1. A clip below full opacity lets the tracks
    /// under it show through. Returns whether any clip showed.
    pub fn frame(self: *Sources, snapshot: *const Snapshot, t: i64, width: u32, height: u32, rgba: []u8) bool {
        const pixels = rgba[0 .. width * height * 4];
        const tracks = snapshot.timeline.tracks.items;
        // The lowest layer that can show: the first opaque one from the top, or
        // else the lowest of all.
        var bottom: ?usize = null;
        var i = tracks.len;
        while (i > 0) {
            i -= 1;
            const layer = layerAt(snapshot, i, t) orelse continue;
            bottom = i;
            if (layer.opacity >= 1) break;
        }
        const lowest = bottom orelse {
            black(pixels);
            return false;
        };
        var shown = false;
        var started = false;
        for (lowest..tracks.len) |ti| {
            const layer = layerAt(snapshot, ti, t) orelse continue;
            // An opaque bottom layer goes straight into the frame.
            if (!started and layer.opacity >= 1) {
                started = true;
                shown = self.render(snapshot, layer, width, height, pixels);
                if (!shown) black(pixels);
                brighten(pixels, layer.brightness);
                continue;
            }
            if (!started) {
                started = true;
                black(pixels);
            }
            if (self.layer.len < pixels.len) {
                self.allocator.free(self.layer);
                self.layer = self.allocator.alloc(u8, pixels.len) catch return shown;
            }
            const scratch = self.layer[0..pixels.len];
            if (!self.render(snapshot, layer, width, height, scratch)) continue;
            brighten(scratch, layer.brightness);
            blend(pixels, scratch, layer.opacity);
            shown = true;
        }
        return shown;
    }

    /// Track `ti`'s picture at timeline frame `t`, if it has a visible one.
    fn layerAt(snapshot: *const Snapshot, ti: usize, t: i64) ?Layer {
        const track = snapshot.timeline.tracks.items[ti];
        if (track.kind != .video) return null;
        const ci = track.clipAt(t) orelse return null;
        const source = track.sourceFrame(ci, t);
        const clip = &track.clips.items[ci];
        const layer = Layer{ .track = ti, .media = clip.media, .source = source, .opacity = clip.value(.opacity, @floatFromInt(source)), .brightness = clip.value(.brightness, @floatFromInt(source)) };
        return if (layer.opacity > 0) layer else null;
    }

    const Layer = struct { track: usize, media: u32, source: i64, opacity: f32, brightness: f32 };

    fn render(self: *Sources, snapshot: *const Snapshot, layer: Layer, width: u32, height: u32, pixels: []u8) bool {
        const reader = self.video(snapshot, layer.media, layer.track) orelse return false;
        return reader.frame(snapshot.rate.seconds(layer.source), width, height, pixels);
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
                applyVolume(part, &clip, snapshot.rate, source, track.speed);
                for (part, out[first * 2 .. last * 2]) |s, *o| o.* += s;
            }
        }
        for (out) |*s| s.* = std.math.clamp(s.*, -1, 1);
    }
};

/// Scales interleaved stereo `samples`, which start at `source` seconds of the
/// clip's file, by the clip's volume. The gain is worked out every 64 frames and
/// glides between, which follows any curve closely without costing a lookup per sample.
fn applyVolume(samples: []f32, clip: *const model.Clip, rate: model.Rate, source: f64, speed: f64) void {
    const curve = clip.curves.getPtrConst(.volume);
    const points = curve.slice();
    if (points.len == 0) return;
    const fps = @as(f64, @floatFromInt(rate.num)) / @as(f64, @floatFromInt(rate.den));
    // Source frames advance by this much per output sample.
    const step = speed * fps / stream.sample_rate;
    const start = source * fps;
    if (points.len == 1) {
        const gain = points[0].value;
        for (samples) |*sample| sample.* *= gain;
        return;
    }
    const block = 64;
    const frames = samples.len / 2;
    var first: usize = 0;
    while (first < frames) : (first += block) {
        const last = @min(frames, first + block);
        const from = curve.at(start + @as(f64, @floatFromInt(first)) * step, 1);
        const to = curve.at(start + @as(f64, @floatFromInt(last)) * step, 1);
        const span: f32 = @floatFromInt(last - first);
        for (first..last) |k| {
            const gain = from + (to - from) * (@as(f32, @floatFromInt(k - first)) / span);
            samples[k * 2] *= gain;
            samples[k * 2 + 1] *= gain;
        }
    }
}

const lanes = 64;
const Bytes = @Vector(lanes, u8);
const Wide = @Vector(lanes, u16);

/// Brightens toward white, or darkens toward black, by `amount` from -1 to 1.
/// Works on whole vectors of bytes; alpha bytes change too, which the frame
/// doesn't use.
fn brighten(rgba: []u8, amount: f32) void {
    if (amount == 0) return;
    const scale: u16 = @intFromFloat(@round(@abs(amount) * 256));
    const k: Wide = @splat(scale);
    const full: Wide = @splat(256);
    const white: Wide = @splat(255);
    var i: usize = 0;
    while (i + lanes <= rgba.len) : (i += lanes) {
        const v: Wide = rgba[i..][0..lanes].*;
        const out = if (amount > 0) v + (((white - v) * k) >> @splat(8)) else (v * (full - k)) >> @splat(8);
        const narrow: Bytes = @truncate(out);
        rgba[i..][0..lanes].* = narrow;
    }
    for (rgba[i..]) |*b| {
        const v: u16 = b.*;
        b.* = @truncate(if (amount > 0) v + (((255 - v) * scale) >> 8) else (v * (256 - scale)) >> 8);
    }
}

/// Lays `layer` over `base` at `opacity` from 0 to 1.
fn blend(base: []u8, layer: []const u8, opacity: f32) void {
    const a: u16 = @intFromFloat(@round(std.math.clamp(opacity, 0, 1) * 256));
    const k: Wide = @splat(a);
    const rest: Wide = @splat(256 - a);
    var i: usize = 0;
    while (i + lanes <= base.len) : (i += lanes) {
        const under: Wide = base[i..][0..lanes].*;
        const over: Wide = layer[i..][0..lanes].*;
        const mixed: Bytes = @truncate((under * rest + over * k) >> @splat(8));
        base[i..][0..lanes].* = mixed;
    }
    for (base[i..], layer[i..]) |*b, l| b.* = @truncate((@as(u16, b.*) * (256 - a) + @as(u16, l) * a) >> 8);
}

test "brightness and opacity mix pixels as expected" {
    var pixels: [160]u8 = undefined;
    for (0..40) |i| pixels[i * 4 ..][0..4].* = .{ 0, 100, 200, 255 };
    brighten(&pixels, 0.5);
    try std.testing.expectEqualSlices(u8, &.{ 127, 177, 227, 255 }, pixels[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 127, 177, 227, 255 }, pixels[156..160]);
    brighten(&pixels, -1);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, pixels[0..4]);
    var base: [130]u8 = @splat(200);
    const top: [130]u8 = @splat(0);
    blend(&base, &top, 0.25);
    try std.testing.expectEqual(@as(u8, 150), base[0]);
    try std.testing.expectEqual(@as(u8, 150), base[129]);
}

test "volume follows the clip's curve through a block of samples" {
    const a = std.testing.allocator;
    var clip = model.Clip{ .media = 0, .at = 0, .from = 0, .to = 100 };
    defer clip.deinit(a);
    _ = try clip.curves.getPtr(.volume).set(a, 0, 0);
    _ = try clip.curves.getPtr(.volume).set(a, 24, 1);
    var samples: [2 * stream.sample_rate]f32 = @splat(1);
    // One second at 24 fps: silent at the start, full by the end of it.
    applyVolume(&samples, &clip, .{ .num = 24, .den = 1 }, 0, 1);
    try std.testing.expectEqual(@as(f32, 0), samples[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), samples[stream.sample_rate], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1), samples[2 * stream.sample_rate - 1], 0.01);
    try clip.curves.getPtr(.volume).setConstant(a, 0.5);
    var half = [_]f32{ 1, -1 };
    applyVolume(&half, &clip, .{ .num = 24, .den = 1 }, 0, 1);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, -0.5 }, &half);
}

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

    // Any number of see-through layers: red on V1 shows through 17 faint blue ones.
    var stack = model.Timeline{};
    defer stack.deinit(a);
    var red = model.Track{ .kind = .video };
    try red.clips.append(a, .{ .media = 0, .at = 0, .from = 0, .to = 24 });
    try stack.tracks.append(a, red);
    for (0..17) |_| {
        var faint = model.Track{ .kind = .video };
        var clip = model.Clip{ .media = 1, .at = 0, .from = 0, .to = 24 };
        try clip.curves.getPtr(.opacity).setConstant(a, 0.01);
        try faint.clips.append(a, clip);
        try stack.tracks.append(a, faint);
    }
    var layered = try Snapshot.init(a, &paths, stack, .{ .num = 24, .den = 1 }, 32, 18);
    defer layered.deinit();
    var layered_sources = Sources.init(a);
    defer layered_sources.deinit();
    try std.testing.expect(layered_sources.frame(&layered, 12, 32, 18, &rgba) and rgba[center] > 150);

    const out = stream.scratchPath(&buffer, "cutl1ne-compose-export.mkv");
    var progress = Progress{};
    try exportTimeline(a, &snapshot, .{ .path = out, .video = "libx264", .audio = "aac", .quality = 20 }, &progress, &message);
    try std.testing.expectEqual(@as(u32, 48), progress.done.load(.monotonic));
    const check = stream.Video.open(out) orelse return error.OpenFailed;
    defer check.close();
    try std.testing.expect(check.frame(0.5, 32, 18, &rgba) and rgba[center] > 150);
    try std.testing.expect(check.frame(1.5, 32, 18, &rgba) and rgba[center + 2] > 150);
}
