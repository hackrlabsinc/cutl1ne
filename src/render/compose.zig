//! Turns a timeline into pictures and sound: the frame shown at any time, the mix
//! of audio tracks over any span, and whole-project exports. Each thread that
//! renders keeps its own `Sources`, since decoders aren't shared across threads.
const std = @import("std");
const model = @import("../timeline/model.zig");
const stream = @import("../media/stream.zig");
const project = @import("../project/project.zig");
const Placement = @import("place.zig").Placement;
const text = @import("text.zig");
const grading = @import("grade.zig");
const sdl = @import("chezui-sdl").c;

/// What a render needs from a project, copied so a thread can keep rendering
/// while the editor changes the original.
pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    paths: [][:0]u8,
    /// Each media's text, for text media; parallel to `paths`.
    texts: []?project.Text,
    /// The project's LUT files, by index.
    luts: [][:0]u8 = &.{},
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
        const texts = try allocator.alloc(?project.Text, paths.len);
        errdefer allocator.free(texts);
        @memset(texts, null);
        return .{ .allocator = allocator, .paths = owned, .texts = texts, .timeline = try timeline.clone(allocator), .rate = rate, .width = width, .height = height };
    }

    /// A snapshot of `p` showing `timeline`, which may be a draft of its own.
    pub fn fromProject(allocator: std.mem.Allocator, p: *const project.Project, timeline: model.Timeline) !Snapshot {
        const paths = try allocator.alloc([]const u8, p.media.len);
        defer allocator.free(paths);
        for (p.media, paths) |m, *path| path.* = m.path;
        var snapshot = try init(allocator, paths, timeline, p.rate, p.width, p.height);
        errdefer snapshot.deinit();
        for (p.media, snapshot.texts) |m, *copy| if (m.text) |t| {
            var owned = t;
            owned.content = try allocator.dupe(u8, t.content);
            copy.* = owned;
        };
        snapshot.luts = try allocator.alloc([:0]u8, p.luts.len);
        // Filled in below; empty ones aren't freed if a copy fails.
        for (snapshot.luts) |*l| l.* = @constCast("");
        for (p.luts, snapshot.luts) |l, *copy| copy.* = try allocator.dupeSentinel(u8, l.path, 0);
        return snapshot;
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
        for (self.texts) |t| if (t) |owned| self.allocator.free(owned.content);
        self.allocator.free(self.texts);
        for (self.luts) |l| if (l.len > 0) self.allocator.free(l);
        self.allocator.free(self.luts);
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
    typesetter: text.Typesetter = .{},
    /// Each text media's picture as last set, by media index.
    texts: std.AutoHashMapUnmanaged(u32, SetText) = .empty,
    /// Open SVG pictures, by media index, and each one as last drawn.
    vectors: std.AutoHashMapUnmanaged(u32, ?*stream.Vector) = .empty,
    drawn: std.AutoHashMapUnmanaged(u32, SetText) = .empty,
    /// LUT files read so far, by the project's index; null when unreadable.
    luts: std.AutoHashMapUnmanaged(u32, ?grading.Lut) = .empty,
    /// Each track's grade, baked, so a pixel costs one lookup.
    cubes: std.AutoHashMapUnmanaged(usize, *grading.Cube) = .empty,
    /// A picture at 16 bits a channel, before its grade.
    deep: []u16 = &.{},

    /// A text's picture, and what it was set from.
    const SetText = struct { key: u64, pixels: []u8 = &.{}, size: [2]u32 = .{ 0, 0 } };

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
        var set = self.texts.valueIterator();
        while (set.next()) |entry| self.allocator.free(entry.pixels);
        self.texts.deinit(self.allocator);
        var vectors = self.vectors.valueIterator();
        while (vectors.next()) |open| if (open.*) |x| x.close();
        self.vectors.deinit(self.allocator);
        var drawn = self.drawn.valueIterator();
        while (drawn.next()) |entry| self.allocator.free(entry.pixels);
        self.drawn.deinit(self.allocator);
        var luts = self.luts.valueIterator();
        while (luts.next()) |read| if (read.*) |*l| l.deinit(self.allocator);
        self.luts.deinit(self.allocator);
        var cubes = self.cubes.valueIterator();
        while (cubes.next()) |baked| self.allocator.destroy(baked.*);
        self.cubes.deinit(self.allocator);
        self.allocator.free(self.deep);
        self.typesetter.deinit();
    }

    /// LUT `index` of the project, read the first time it's needed.
    fn lut(self: *Sources, snapshot: *const Snapshot, index: u32) ?*const grading.Lut {
        if (index >= snapshot.luts.len) return null;
        const entry = self.luts.getOrPut(self.allocator, index) catch return null;
        if (!entry.found_existing) entry.value_ptr.* = readLut(self.allocator, snapshot.luts[index]);
        return if (entry.value_ptr.*) |*l| l else null;
    }

    /// Track `track`'s cube, baked again when `grade` differs from what it holds.
    fn cube(self: *Sources, track: usize, grade: grading.Grade) ?*const grading.Cube {
        const entry = self.cubes.getOrPut(self.allocator, track) catch return null;
        if (!entry.found_existing) {
            entry.value_ptr.* = self.allocator.create(grading.Cube) catch {
                _ = self.cubes.remove(track);
                return null;
            };
            entry.value_ptr.*.* = .{};
            entry.value_ptr.*.key = grade.key() +% 1;
        }
        const baked = entry.value_ptr.*;
        if (baked.key != grade.key()) baked.bake(grade);
        return baked;
    }

    fn vector(self: *Sources, snapshot: *const Snapshot, media: u32) ?*stream.Vector {
        const entry = self.vectors.getOrPut(self.allocator, media) catch return null;
        if (!entry.found_existing) entry.value_ptr.* = stream.Vector.open(snapshot.paths[media]);
        return entry.value_ptr.*;
    }

    /// SVG media `media` drawn at `size`, drawn again only when the size changes.
    fn drawVector(self: *Sources, media: u32, picture: *stream.Vector, size: [2]u32) ?SetText {
        const key = @as(u64, size[0]) << 32 | size[1];
        const entry = self.drawn.getOrPut(self.allocator, media) catch return null;
        if (!entry.found_existing) entry.value_ptr.* = .{ .key = key +% 1 };
        const cached = entry.value_ptr;
        if (cached.key != key) {
            const len = size[0] * size[1] * 4;
            if (cached.pixels.len < len) {
                self.allocator.free(cached.pixels);
                cached.pixels = self.allocator.alloc(u8, len) catch {
                    cached.pixels = &.{};
                    return null;
                };
            }
            if (!picture.render(size[0], size[1], cached.pixels[0..len])) return null;
            cached.key = key;
            cached.size = size;
        }
        return cached.*;
    }

    /// Text media `media`'s picture at its size times `scale`, set again only
    /// when its words, size, or color change.
    fn setText(self: *Sources, media: u32, words: project.Text, scale: f32) ?SetText {
        var hash = std.hash.Wyhash.init(0);
        hash.update(words.content);
        hash.update(std.mem.asBytes(&words.size));
        hash.update(std.mem.asBytes(&words.color));
        hash.update(std.mem.asBytes(&scale));
        const key = hash.final();
        const entry = self.texts.getOrPut(self.allocator, media) catch return null;
        if (!entry.found_existing) entry.value_ptr.* = .{ .key = key +% 1 };
        const cached = entry.value_ptr;
        if (cached.key != key) {
            cached.size = self.typesetter.render(self.allocator, words, scale, &cached.pixels) orelse return null;
            cached.key = key;
        }
        return cached.*;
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
    /// clips at that time, each placed as its properties say, with later tracks
    /// over earlier ones as V2 covers V1. Where pictures are see-through, or
    /// don't fill the frame, what's under them shows. Returns whether any clip showed.
    pub fn frame(self: *Sources, snapshot: *const Snapshot, t: i64, width: u32, height: u32, rgba: []u8) bool {
        const pixels = rgba[0 .. width * height * 4];
        const tracks = snapshot.timeline.tracks.items;
        const size = [2]f32{ @floatFromInt(width), @floatFromInt(height) };
        // Layers under the first, from the top, that covers the whole frame
        // don't show, and nor does the black behind them.
        var lowest: usize = 0;
        var covered = false;
        var i = tracks.len;
        while (i > 0) {
            i -= 1;
            const layer = self.layerAt(snapshot, i, t, size) orelse continue;
            if (layer.covers(size)) {
                lowest = i;
                covered = true;
                break;
            }
        }
        if (!covered) black(pixels);
        var shown = false;
        for (lowest..tracks.len) |ti| {
            const layer = self.layerAt(snapshot, ti, t, size) orelse continue;
            if (self.draw(snapshot, layer, width, height, pixels)) {
                shown = true;
            } else if (covered and ti == lowest) {
                // The frame wasn't cleared for it, so it's cleared now.
                black(pixels);
            }
        }
        return shown;
    }

    /// Track `ti`'s picture at timeline frame `t` in a frame `size` pixels big,
    /// if it has a visible one.
    fn layerAt(self: *Sources, snapshot: *const Snapshot, ti: usize, t: i64, size: [2]f32) ?Layer {
        const track = snapshot.timeline.tracks.items[ti];
        if (track.kind != .video) return null;
        const ci = track.clipAt(t) orelse return null;
        const source = track.sourceFrame(ci, t);
        const clip = &track.clips.items[ci];
        const at: f64 = @floatFromInt(source);
        const opacity = clip.value(.opacity, at);
        if (opacity <= 0) return null;
        const color = grading.Grade{
            .input = clip.input,
            .exposure = clip.value(.exposure, at),
            .temperature = clip.value(.temperature, at),
            .tint = clip.value(.tint, at),
            .lift = clip.lift,
            .gamma = clip.gamma,
            .gain = clip.gain,
            .brightness = clip.value(.brightness, at),
            .contrast = clip.value(.contrast, at),
            .saturation = clip.value(.saturation, at),
            .lut = if (clip.lut) |l| self.lut(snapshot, l) else null,
            .lut_mix = clip.value(.lut_strength, at),
        };
        // Text is as big in the frame as its size says, in the project's pixels.
        if (snapshot.texts[clip.media]) |words| {
            const k = size[0] / @as(f32, @floatFromInt(@max(1, snapshot.width)));
            const measured = self.typesetter.measure(words, k) orelse return null;
            const placement = Placement.ofClip(size, .{ @floatFromInt(measured[0]), @floatFromInt(measured[1]) }, clip, at);
            if (placement.size[0] < 0.5 or placement.size[1] < 0.5) return null;
            return .{ .track = ti, .source = .{ .text = .{ .media = clip.media, .words = words, .scale = k * clip.value(.scale, at) } }, .picture = measured, .placement = placement, .opacity = opacity, .color = color };
        }
        // SVG pictures fit the frame like footage, and are drawn at the size they show.
        if (stream.Vector.isPath(snapshot.paths[clip.media])) {
            const picture = self.vector(snapshot, clip.media) orelse return null;
            const own = picture.size();
            const placement = Placement.ofClip(size, Placement.fitted(size, own), clip, at);
            if (placement.size[0] < 0.5 or placement.size[1] < 0.5) return null;
            return .{ .track = ti, .source = .{ .vector = .{ .media = clip.media, .picture = picture } }, .picture = .{ @intFromFloat(@ceil(own[0])), @intFromFloat(@ceil(own[1])) }, .placement = placement, .opacity = opacity, .color = color };
        }
        const reader = self.video(snapshot, clip.media, ti) orelse return null;
        const picture = reader.size();
        const frame_size = Placement.fitted(size, .{ @floatFromInt(picture[0]), @floatFromInt(picture[1]) });
        const placement = Placement.ofClip(size, frame_size, clip, at);
        if (placement.size[0] < 0.5 or placement.size[1] < 0.5) return null;
        return .{ .track = ti, .source = .{ .video = .{ .reader = reader, .seconds = snapshot.rate.seconds(source) } }, .picture = picture, .placement = placement, .opacity = opacity, .color = color };
    }

    const Layer = struct {
        track: usize,
        source: union(enum) {
            video: struct { reader: *stream.Video, seconds: f64 },
            /// Text media `media`, set at its size times `scale`.
            text: struct { media: u32, words: project.Text, scale: f32 },
            /// SVG media `media`.
            vector: struct { media: u32, picture: *stream.Vector },
        },
        /// The source picture's size in pixels.
        picture: [2]u32,
        placement: Placement,
        opacity: f32,
        color: grading.Grade,

        /// Whether the picture can have see-through parts.
        fn seeThrough(self: Layer) bool {
            return switch (self.source) {
                .video => |v| v.reader.hasAlpha(),
                .text, .vector => true,
            };
        }

        /// Whether nothing under the layer shows through it in a frame `size`
        /// pixels big. Only a picture copied straight across, upright and no
        /// bigger than its source, writes every pixel it covers, so only then
        /// can the frame go uncleared under it.
        fn covers(self: Layer, size: [2]f32) bool {
            if (self.opacity < 1 or self.placement.turned() or self.seeThrough()) return false;
            if (self.placement.size[0] > @as(f32, @floatFromInt(self.picture[0])) + 0.5) return false;
            const box = self.placement.bounds();
            return box[0] <= 0.5 and box[1] <= 0.5 and box[2] >= size[0] - 0.5 and box[3] >= size[1] - 0.5;
        }
    };

    /// Draws `layer` over `pixels`. The picture is decoded at the size it shows,
    /// or at its own size when shown bigger, so a zoomed-in picture costs no
    /// more than its source.
    fn draw(self: *Sources, snapshot: *const Snapshot, layer: Layer, width: u32, height: u32, pixels: []u8) bool {
        _ = snapshot;
        const p = layer.placement;
        const size = self.layerPicture(layer, width, height) orelse return false;
        const w = size[0];
        const h = size[1];
        const target = Image{ .pixels = pixels, .width = width, .height = height };
        const source = Image{ .pixels = self.layer[0 .. w * h * 4], .width = w, .height = h };
        // Upright at its decoded size, the picture copies straight across.
        const exact = layer.source == .text or (@abs(p.size[0] - @as(f32, @floatFromInt(w))) < 0.5 and @abs(p.size[1] - @as(f32, @floatFromInt(h))) < 0.5);
        if (!p.turned() and exact) {
            const x: i32 = @intFromFloat(@round(p.center[0] - @as(f32, @floatFromInt(w)) / 2));
            const y: i32 = @intFromFloat(@round(p.center[1] - @as(f32, @floatFromInt(h)) / 2));
            place(target, source, x, y, layer.opacity, !layer.seeThrough());
        } else {
            transform(target, source, p, layer.opacity);
        }
        return true;
    }

    /// Puts `layer`'s picture, graded, in the layer buffer, and returns its size.
    fn layerPicture(self: *Sources, layer: Layer, width: u32, height: u32) ?[2]u32 {
        const p = layer.placement;
        var w: u32 = undefined;
        var h: u32 = undefined;
        switch (layer.source) {
            // Text is set at the size it shows, so it's always sharp.
            .text => |t| {
                const set = self.setText(t.media, t.words, t.scale) orelse return null;
                w = set.size[0];
                h = set.size[1];
                const pixels = self.layerPixels(w * h * 4) orelse return null;
                @memcpy(pixels, set.pixels[0 .. w * h * 4]);
            },
            // Vectors are drawn at the size they show, up to twice the frame's.
            .vector => |v| {
                w = std.math.clamp(@as(u32, @intFromFloat(@round(p.size[0]))), 1, 2 * width);
                h = std.math.clamp(@as(u32, @intFromFloat(@round(p.size[1]))), 1, 2 * height);
                const set = self.drawVector(v.media, v.picture, .{ w, h }) orelse return null;
                const pixels = self.layerPixels(w * h * 4) orelse return null;
                @memcpy(pixels, set.pixels[0 .. w * h * 4]);
            },
            .video => |v| {
                const shrink = @min(1, p.size[0] / @as(f32, @floatFromInt(@max(1, layer.picture[0]))));
                w = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(layer.picture[0])) * shrink))));
                h = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(layer.picture[1])) * shrink))));
                const pixels = self.layerPixels(w * h * 4) orelse return null;
                // Log footage stretches its colors apart, so it's read at 16
                // bits and graded straight to 8, which keeps it from banding.
                if (layer.color.wantsDepth()) {
                    const graded = self.cube(layer.track, layer.color) orelse return null;
                    const deep = self.deepPixels(w * h * 4) orelse return null;
                    if (!v.reader.picture16(v.seconds, w, h, deep, true)) return null;
                    graded.apply16(deep, pixels);
                    return .{ w, h };
                }
                if (!v.reader.picture(v.seconds, w, h, pixels)) return null;
            },
        }
        const pixels = self.layer[0 .. w * h * 4];
        if (layer.color.simple()) {
            adjust(pixels, .{ .brightness = layer.color.brightness, .contrast = layer.color.contrast, .saturation = layer.color.saturation });
        } else {
            const graded = self.cube(layer.track, layer.color) orelse return null;
            graded.apply8(pixels);
        }
        return .{ w, h };
    }

    /// The 16-bit picture buffer, at least `len` channels long.
    fn deepPixels(self: *Sources, len: usize) ?[]u16 {
        if (self.deep.len < len) {
            self.allocator.free(self.deep);
            self.deep = self.allocator.alloc(u16, len) catch {
                self.deep = &.{};
                return null;
            };
        }
        return self.deep[0..len];
    }

    /// The layer buffer, at least `len` bytes long.
    fn layerPixels(self: *Sources, len: usize) ?[]u8 {
        if (self.layer.len < len) {
            self.allocator.free(self.layer);
            self.layer = self.allocator.alloc(u8, len) catch {
                self.layer = &.{};
                return null;
            };
        }
        return self.layer[0..len];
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
                const end = snapshot.rate.seconds(clip.end());
                if (end <= seconds or start >= span_end) continue;
                const from = @max(start, seconds);
                const to = @min(end, span_end);
                const first: usize = @intFromFloat(@round((from - seconds) * stream.sample_rate));
                const last: usize = @min(frames, @as(usize, @intFromFloat(@round((to - seconds) * stream.sample_rate))));
                if (last <= first) continue;
                const reader = self.audio(snapshot, clip.media, clip.speed, ti) orelse continue;
                const source = snapshot.rate.seconds(clip.from) + (from - start) * clip.speed;
                const part = self.scratch[0 .. (last - first) * 2];
                reader.read(source, part);
                applyVolume(part, &clip, snapshot.rate, source, clip.speed);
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

/// Reads and parses the .cube file at `path`, or null when it can't be read.
fn readLut(allocator: std.mem.Allocator, path: [:0]const u8) ?grading.Lut {
    var size: usize = 0;
    const data = sdl.SDL_LoadFile(path.ptr, &size) orelse return null;
    defer sdl.SDL_free(data);
    const bytes: [*]const u8 = @ptrCast(data);
    return grading.Lut.parse(allocator, bytes[0..size]) catch null;
}

/// A picture's color changes, each from -1 to 1, 0 leaving it as it is.
pub const Color = struct {
    brightness: f32 = 0,
    contrast: f32 = 0,
    saturation: f32 = 0,
};

/// Applies `color` to RGBA pixels, leaving alpha as it is. Brightness,
/// contrast, and saturation are each a straight-line change of the color
/// channels, so together they're one matrix and offset, applied to sixteen
/// pixels at a time.
fn adjust(rgba: []u8, color: Color) void {
    if (color.brightness == 0 and color.contrast == 0 and color.saturation == 0) return;
    const m = matrixOf(color);
    const group = 16;
    const R = @Vector(group, i32);
    var i: usize = 0;
    while (i + group * 4 <= rgba.len) : (i += group * 4) {
        const bytes: @Vector(group * 4, u8) = rgba[i..][0 .. group * 4].*;
        const channels = [3]R{ channel(bytes, 0), channel(bytes, 1), channel(bytes, 2) };
        var out: [3]@Vector(group, u8) = undefined;
        for (0..3) |c| {
            var v: R = @splat(m.offset[c]);
            for (0..3) |k| v += channels[k] * @as(R, @splat(m.scale[c][k]));
            v = std.math.clamp(v >> @splat(fraction_bits), @as(R, @splat(0)), @as(R, @splat(255)));
            out[c] = @intCast(v);
        }
        var result: [group * 4]u8 = undefined;
        inline for (0..group) |p| {
            result[p * 4] = out[0][p];
            result[p * 4 + 1] = out[1][p];
            result[p * 4 + 2] = out[2][p];
            result[p * 4 + 3] = bytes[p * 4 + 3];
        }
        rgba[i..][0 .. group * 4].* = result;
    }
    while (i + 4 <= rgba.len) : (i += 4) {
        const in = [3]i32{ rgba[i], rgba[i + 1], rgba[i + 2] };
        for (0..3) |c| {
            var v = m.offset[c];
            for (0..3) |k| v += in[k] * m.scale[c][k];
            rgba[i + c] = @intCast(std.math.clamp(v >> fraction_bits, 0, 255));
        }
    }
}

/// Channel `c` of sixteen RGBA pixels, widened.
inline fn channel(bytes: @Vector(64, u8), comptime c: usize) @Vector(16, i32) {
    const mask = comptime blk: {
        var m: [16]i32 = undefined;
        for (&m, 0..) |*x, p| x.* = @intCast(p * 4 + c);
        break :blk m;
    };
    const picked: @Vector(16, u8) = @shuffle(u8, bytes, undefined, mask);
    return picked;
}

const fraction_bits = 12;

/// A color change as fixed point: each channel becomes `offset` plus the old
/// channels times `scale`, all over 2^12.
const Matrix = struct { scale: [3][3]i32, offset: [3]i32 };

fn matrixOf(color: Color) Matrix {
    // In floating point: brightness, then contrast about middle gray, then
    // saturation about each pixel's gray.
    var scale = [3][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    var offset = [3]f32{ 0, 0, 0 };
    const b = std.math.clamp(color.brightness, -1, 1);
    for (0..3) |c| {
        scale[c][c] = 1 - @abs(b);
        offset[c] = if (b > 0) 255 * b else 0;
    }
    const k = 1 + color.contrast;
    for (0..3) |c| {
        for (0..3) |j| scale[c][j] *= k;
        offset[c] = (offset[c] - 128) * k + 128;
    }
    const sat = 1 + color.saturation;
    const gray = [3]f32{ 0.2126, 0.7152, 0.0722 };
    var mixed: [3][3]f32 = undefined;
    var mixed_offset: [3]f32 = undefined;
    for (0..3) |c| {
        // out = gray(in) + (in - gray(in)) * sat = sat * in + (1 - sat) * gray(in)
        for (0..3) |j| {
            var g: f32 = 0;
            for (0..3) |n| g += gray[n] * scale[n][j];
            mixed[c][j] = sat * scale[c][j] + (1 - sat) * g;
        }
        var g_offset: f32 = 0;
        for (0..3) |n| g_offset += gray[n] * offset[n];
        mixed_offset[c] = sat * offset[c] + (1 - sat) * g_offset;
    }
    var m: Matrix = undefined;
    const one: f32 = 1 << fraction_bits;
    for (0..3) |c| {
        for (0..3) |j| m.scale[c][j] = @intFromFloat(@round(mixed[c][j] * one));
        // Half a step rounds to nearest when shifted down.
        m.offset[c] = @intFromFloat(@round(mixed_offset[c] * one + one / 2));
    }
    return m;
}

/// RGBA pixels, row after row.
const Image = struct {
    pixels: []u8,
    width: u32,
    height: u32,

    fn row(self: Image, y: usize) []u8 {
        const stride = self.width * 4;
        return self.pixels[y * stride ..][0..stride];
    }
};

/// Lays one pixel over another: `over`'s color at its alpha times `opacity`,
/// in 0 to 256. The frame is opaque, so the result is too, whatever was in
/// it before a covering layer.
inline fn lay(under: *[4]u8, over: [4]u8, opacity: u32) void {
    // Alpha 255 counts as 256, so opaque pixels replace exactly.
    const alpha: u32 = over[3];
    const a = ((alpha + (alpha >> 7)) * opacity) >> 8;
    under[3] = 255;
    if (a == 0) return;
    for (0..3) |k| {
        const u: u32 = under[k];
        under[k] = @intCast((u * (256 - a) + @as(u32, over[k]) * a) >> 8);
    }
}

/// Lays `source` over `target` with its top left at (x, y), at `opacity` from
/// 0 to 1. A `solid` source has no see-through pixels.
fn place(target: Image, source: Image, x: i32, y: i32, opacity: f32, solid: bool) void {
    const o: u32 = @intFromFloat(@round(std.math.clamp(opacity, 0, 1) * 256));
    const x0: i32 = @max(0, x);
    const y0: i32 = @max(0, y);
    const x1: i32 = @min(@as(i32, @intCast(target.width)), x + @as(i32, @intCast(source.width)));
    const y1: i32 = @min(@as(i32, @intCast(target.height)), y + @as(i32, @intCast(source.height)));
    if (x1 <= x0 or y1 <= y0) return;
    var ty = y0;
    while (ty < y1) : (ty += 1) {
        const under = target.row(@intCast(ty))[@as(usize, @intCast(x0)) * 4 .. @as(usize, @intCast(x1)) * 4];
        const over = source.row(@intCast(ty - y))[@as(usize, @intCast(x0 - x)) * 4 ..][0..under.len];
        // A solid picture at full opacity copies as it is.
        if (o == 256 and solid) {
            @memcpy(under, over);
            continue;
        }
        var i: usize = 0;
        while (i < under.len) : (i += 4) lay(under[i..][0..4], over[i..][0..4].*, o);
    }
}

/// Lays `source` over `target` where `placement` puts it, turned or scaled,
/// at `opacity`. Each pixel blends the four source pixels around its center,
/// in fixed point, weighted by alpha where any is see-through. Near the
/// picture's edges, each pixel also takes the share of it the picture covers,
/// so turned edges are smooth and edges along the frame's stay solid.
fn transform(target: Image, source: Image, placement: Placement, opacity: f32) void {
    const o: u32 = @intFromFloat(@round(std.math.clamp(opacity, 0, 1) * 256));
    const box = placement.bounds();
    const x0: i32 = @max(0, @as(i32, @intFromFloat(@floor(box[0]))));
    const y0: i32 = @max(0, @as(i32, @intFromFloat(@floor(box[1]))));
    const x1: i32 = @min(@as(i32, @intCast(target.width)), @as(i32, @intFromFloat(@ceil(box[2]))));
    const y1: i32 = @min(@as(i32, @intCast(target.height)), @as(i32, @intFromFloat(@ceil(box[3]))));
    if (x1 <= x0 or y1 <= y0 or o == 0) return;
    const sw: f32 = @floatFromInt(source.width);
    const sh: f32 = @floatFromInt(source.height);
    const w: i32 = @intCast(source.width);
    const h: i32 = @intCast(source.height);
    // Source pixels per frame pixel, along the picture's own axes.
    const kx = sw / placement.size[0];
    const ky = sh / placement.size[1];
    const angle = std.math.degreesToRadians(placement.rotation);
    // Source positions in 16.16 fixed point; one frame pixel right steps by these.
    const one: f32 = 65536;
    const step_u: i32 = @intFromFloat(@round(@cos(angle) * kx * one));
    const step_v: i32 = @intFromFloat(@round(-@sin(angle) * ky * one));
    const Px = @Vector(4, u32);
    var ty = y0;
    while (ty < y1) : (ty += 1) {
        const start = placement.toLocal(.{ @as(f32, @floatFromInt(x0)) + 0.5, @as(f32, @floatFromInt(ty)) + 0.5 });
        var u: i32 = @intFromFloat(@round((start[0] * kx + sw / 2 - 0.5) * one));
        var v: i32 = @intFromFloat(@round((start[1] * ky + sh / 2 - 0.5) * one));
        const row = target.row(@intCast(ty));
        var tx = x0;
        while (tx < x1) : ({
            tx += 1;
            u +%= step_u;
            v +%= step_v;
        }) {
            const iu = u >> 16;
            const iv = v >> 16;
            if (iu < -1 or iv < -1 or iu >= w or iv >= h) continue;
            const wu: u32 = @intCast((u >> 8) & 255);
            const wv: u32 = @intCast((v >> 8) & 255);
            // How much of this pixel the picture covers, out of 256.
            const inside = iu >= 0 and iv >= 0 and iu + 1 < w and iv + 1 < h;
            const cover: u32 = if (inside) 256 else edgeCover(u, v, kx, ky, sw, sh);
            if (cover == 0) continue;
            const amount = (o * cover) >> 8;
            const texel = struct {
                /// The source pixel at (x, y), or the nearest edge pixel past the edge.
                inline fn at(img: Image, x: i32, y: i32, img_w: i32, img_h: i32) Px {
                    const cx = std.math.clamp(x, 0, img_w - 1);
                    const cy = std.math.clamp(y, 0, img_h - 1);
                    const p = img.row(@intCast(cy))[@as(usize, @intCast(cx)) * 4 ..][0..4].*;
                    return @as(@Vector(4, u8), p);
                }
            };
            const p00 = texel.at(source, iu, iv, w, h);
            const p10 = texel.at(source, iu + 1, iv, w, h);
            const p01 = texel.at(source, iu, iv + 1, w, h);
            const p11 = texel.at(source, iu + 1, iv + 1, w, h);
            // Weights out of 65536.
            const w00: u32 = (256 - wu) * (256 - wv);
            const w10: u32 = wu * (256 - wv);
            const w01: u32 = (256 - wu) * wv;
            const w11: u32 = wu * wv;
            const under: *[4]u8 = row[@as(usize, @intCast(tx)) * 4 ..][0..4];
            const solid_texels = p00[3] & p10[3] & p01[3] & p11[3] == 255;
            if (solid_texels) {
                const mixed = (p00 * @as(Px, @splat(w00)) + p10 * @as(Px, @splat(w10)) + p01 * @as(Px, @splat(w01)) + p11 * @as(Px, @splat(w11))) >> @splat(16);
                const c: @Vector(4, u8) = @intCast(@min(mixed, @as(Px, @splat(255))));
                if (amount == 256) {
                    under.* = .{ c[0], c[1], c[2], 255 };
                } else {
                    lay(under, .{ c[0], c[1], c[2], 255 }, amount);
                }
                continue;
            }
            // Weighted by alpha: color times alpha, then divided back out.
            const Wide4 = @Vector(4, u64);
            var acc: Wide4 = @splat(0);
            var alpha: u64 = 0;
            inline for (.{ .{ p00, w00 }, .{ p10, w10 }, .{ p01, w01 }, .{ p11, w11 } }) |pair| {
                const a: u64 = @as(u64, pair[0][3]) * pair[1];
                acc += @as(Wide4, pair[0]) * @as(Wide4, @splat(a));
                alpha += a;
            }
            if (alpha == 0) continue;
            const c = acc / @as(Wide4, @splat(alpha));
            lay(under, .{ @intCast(c[0]), @intCast(c[1]), @intCast(c[2]), @intCast(alpha >> 16) }, amount);
        }
    }
}

/// How much of a frame pixel, whose center is at source position (u, v) in
/// 16.16 fixed point, the picture covers, out of 256: by how far inside each
/// edge the center is, in frame pixels.
fn edgeCover(u: i32, v: i32, kx: f32, ky: f32, sw: f32, sh: f32) u32 {
    const su = @as(f32, @floatFromInt(u)) / 65536 + 0.5;
    const sv = @as(f32, @floatFromInt(v)) / 65536 + 0.5;
    const inside_x = @min(su, sw - su) / kx;
    const inside_y = @min(sv, sh - sv) / ky;
    const cx = std.math.clamp(inside_x + 0.5, 0, 1);
    const cy = std.math.clamp(inside_y + 0.5, 0, 1);
    return @intFromFloat(@round(cx * cy * 256));
}

test "color changes keep alpha, and pictures lay over the frame by their alpha" {
    // Sixteen pixels go through the vector path; the rest one at a time.
    var pixels: [4 * 20]u8 = undefined;
    for (0..20) |i| pixels[i * 4 ..][0..4].* = .{ 0, 100, 200, 77 };
    adjust(&pixels, .{ .brightness = 0.5 });
    try std.testing.expectEqualSlices(u8, &.{ 128, 178, 228, 77 }, pixels[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 128, 178, 228, 77 }, pixels[76..80]);
    adjust(&pixels, .{ .brightness = -1 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 77 }, pixels[0..4]);
    // No saturation leaves gray; contrast pulls toward middle gray.
    var color = [_]u8{ 200, 100, 0, 77 };
    adjust(&color, .{ .saturation = -1 });
    try std.testing.expect(color[0] == color[1] and color[1] == color[2] and color[3] == 77);
    var flat = [_]u8{ 255, 0, 128, 255 };
    adjust(&flat, .{ .contrast = -0.5 });
    try std.testing.expectEqualSlices(u8, &.{ 192, 64, 128, 255 }, &flat);

    // A 2 × 2 picture, its right half half see-through, over gray at (1, 1).
    var frame_pixels: [4 * 4 * 4]u8 = @splat(100);
    var picture = [_]u8{ 200, 200, 200, 255, 200, 200, 200, 128, 200, 200, 200, 255, 200, 200, 200, 128 };
    const target = Image{ .pixels = &frame_pixels, .width = 4, .height = 4 };
    place(target, .{ .pixels = &picture, .width = 2, .height = 2 }, 1, 1, 1, false);
    try std.testing.expectEqual(@as(u8, 100), frame_pixels[0]);
    try std.testing.expectEqual(@as(u8, 200), target.row(1)[4]);
    try std.testing.expectEqual(@as(u8, 150), target.row(1)[8]);
    // Turned a half turn, the picture's halves swap sides.
    var turned_pixels: [4 * 4 * 4]u8 = @splat(100);
    const turned = Image{ .pixels = &turned_pixels, .width = 4, .height = 4 };
    transform(turned, .{ .pixels = &picture, .width = 2, .height = 2 }, .{ .center = .{ 2, 2 }, .size = .{ 2, 2 }, .rotation = 180 }, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 150), @as(f32, @floatFromInt(turned.row(1)[4])), 2);
    try std.testing.expectApproxEqAbs(@as(f32, 200), @as(f32, @floatFromInt(turned.row(1)[8])), 2);
    try std.testing.expectEqual(@as(u8, 100), turned.row(0)[0]);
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
    var a1 = model.Track{ .kind = .audio };
    try a1.clips.append(a, .{ .media = 0, .at = 0, .from = 0, .to = 96, .speed = 2 });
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
    // Scaled up to fill a bigger frame, a picture leaves nothing of what the
    // frame held before, alpha included.
    var big: [64 * 36 * 4]u8 = @splat(7);
    try std.testing.expect(sources.frame(&snapshot, 12, 64, 36, &big));
    for (0..64 * 36) |i| try std.testing.expect(big[i * 4 + 3] == 255 and big[i * 4] > 150);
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
