//! The project's media: imported files, their properties, and poster frames.
//! Files are read on a worker thread; results return through SDL's event queue,
//! which is safe to post to from any thread.
const std = @import("std");
const backend = @import("chezui-sdl");
const s = backend.c;

/// Mirrors `CutMediaInfo` in decode.h.
pub const Info = extern struct {
    duration_us: i64 = 0,
    has_video: c_int = 0,
    has_audio: c_int = 0,
    width: c_int = 0,
    height: c_int = 0,
    fps_num: c_int = 0,
    fps_den: c_int = 0,
    channels: c_int = 0,
    sample_rate: c_int = 0,
    video_codec: [32]u8 = @splat(0),
    audio_codec: [32]u8 = @splat(0),
    poster: ?[*]u8 = null,
    poster_width: c_int = 0,
    poster_height: c_int = 0,
    /// A single picture, which shows for as long as its clip lasts.
    still: c_int = 0,
    /// An animated GIF, which plays over and over for as long as its clip lasts.
    loops: c_int = 0,

    pub fn videoCodec(self: *const Info) []const u8 {
        return std.mem.sliceTo(&self.video_codec, 0);
    }
    pub fn audioCodec(self: *const Info) []const u8 {
        return std.mem.sliceTo(&self.audio_codec, 0);
    }
    /// Frames per second, or 0 when unknown.
    pub fn fps(self: *const Info) f64 {
        if (self.fps_den == 0) return 0;
        return @as(f64, @floatFromInt(self.fps_num)) / @as(f64, @floatFromInt(self.fps_den));
    }
};
extern fn cut_probe(path: [*:0]const u8, info: *Info, max_w: c_int, max_h: c_int) c_int;
extern fn cut_media_free(info: *Info) void;

/// Poster frames are decoded at this size or smaller, keeping their aspect ratio.
/// Windows that can show posters: the main one and each panel's own.
pub const max_windows = 8;
pub const poster_width = 640;
pub const poster_height = 360;

pub const Clip = struct {
    id: u32,
    path: [:0]u8,
    state: enum { reading, ready, failed } = .reading,
    info: Info = .{},
    /// The poster frame's RGBA pixels, `info.poster_width` across, and its
    /// picture on each window's renderer; see `preparePosters`.
    poster_pixels: []u8 = &.{},
    posters: [max_windows]?*s.SDL_Texture = @splat(null),

    /// The poster frame's picture in window `window`.
    pub fn poster(self: *const Clip, window: usize) ?*s.SDL_Texture {
        return self.posters[window];
    }

    /// The file name, for display and accessibility.
    pub fn name(self: *const Clip) [:0]const u8 {
        const start = if (std.mem.lastIndexOfScalar(u8, self.path, '/')) |i| i + 1 else 0;
        return self.path[start.. :0];
    }
};

const Result = struct {
    id: u32,
    ok: bool,
    info: Info,
};

const Job = struct {
    event: u32,
    ids: []u32,
    paths: [][:0]u8,
};

pub const Library = struct {
    allocator: std.mem.Allocator,
    clips: std.ArrayList(Clip) = .empty,
    next_id: u32 = 1,
    /// The SDL event type that carries finished reads.
    event: u32,

    pub fn init(allocator: std.mem.Allocator) Library {
        return .{ .allocator = allocator, .event = s.SDL_RegisterEvents(1) };
    }

    pub fn deinit(self: *Library) void {
        for (self.clips.items) |clip| {
            for (clip.posters) |picture| if (picture) |texture| s.SDL_DestroyTexture(texture);
            self.allocator.free(clip.poster_pixels);
            self.allocator.free(clip.path);
        }
        self.clips.deinit(self.allocator);
    }

    fn contains(self: *const Library, path: []const u8) bool {
        return self.byPath(path) != null;
    }

    pub fn byPath(self: *const Library, path: []const u8) ?*const Clip {
        for (self.clips.items) |*clip| if (std.mem.eql(u8, clip.path, path)) return clip;
        return null;
    }

    /// Adds files to the library and starts reading them. Files already in the
    /// library are skipped. Returns how many were added.
    pub fn import(self: *Library, paths: []const []const u8) !usize {
        var job = Job{ .event = self.event, .ids = try self.allocator.alloc(u32, paths.len), .paths = try self.allocator.alloc([:0]u8, paths.len) };
        var added: usize = 0;
        errdefer {
            for (job.paths[0..added]) |path| self.allocator.free(path);
            self.allocator.free(job.ids);
            self.allocator.free(job.paths);
        }
        for (paths) |path| {
            if (self.contains(path)) continue;
            const owned = try self.allocator.dupeSentinel(u8, path, 0);
            errdefer self.allocator.free(owned);
            const copy = try self.allocator.dupeSentinel(u8, path, 0);
            errdefer self.allocator.free(copy);
            try self.clips.append(self.allocator, .{ .id = self.next_id, .path = owned });
            job.ids[added] = self.next_id;
            job.paths[added] = copy;
            self.next_id += 1;
            added += 1;
        }
        job.ids = job.ids[0..added];
        job.paths = job.paths[0..added];
        if (added == 0) {
            self.allocator.free(job.ids);
            self.allocator.free(job.paths);
            return 0;
        }
        const thread = try std.Thread.spawn(.{}, read, .{ self.allocator, job });
        thread.detach();
        return added;
    }

    /// Reads each file in turn and posts one event per file.
    fn read(allocator: std.mem.Allocator, job: Job) void {
        defer {
            for (job.paths) |path| allocator.free(path);
            allocator.free(job.ids);
            allocator.free(job.paths);
        }
        for (job.ids, job.paths) |id, path| {
            const result = allocator.create(Result) catch continue;
            result.* = .{ .id = id, .ok = false, .info = .{} };
            result.ok = cut_probe(path.ptr, &result.info, poster_width, poster_height) == 0;
            var event = std.mem.zeroes(s.SDL_Event);
            event.type = job.event;
            event.user.data1 = result;
            if (!s.SDL_PushEvent(&event)) {
                cut_media_free(&result.info);
                allocator.destroy(result);
            }
        }
    }

    /// Makes posters' pictures for window `window` on `renderer`, where they're
    /// missing. Call before drawing that window.
    pub fn preparePosters(self: *Library, window: usize, renderer: *s.SDL_Renderer) void {
        for (self.clips.items) |*clip| {
            if (clip.posters[window] != null or clip.poster_pixels.len == 0) continue;
            clip.posters[window] = backend.texture(renderer, clip.info.poster_width, clip.info.poster_height, clip.poster_pixels) catch null;
        }
    }

    /// Lets go of posters' pictures for window `window`, before it closes.
    pub fn dropPosters(self: *Library, window: usize) void {
        for (self.clips.items) |*clip| if (clip.posters[window]) |texture| {
            s.SDL_DestroyTexture(texture);
            clip.posters[window] = null;
        };
    }

    /// Applies a finished read to its clip, keeping the poster frame. Returns
    /// the clip's index, or null when the event is not a read or the clip was removed.
    pub fn finish(self: *Library, event: *const s.SDL_Event) ?usize {
        if (event.type != self.event) return null;
        const result: *Result = @ptrCast(@alignCast(event.user.data1 orelse return null));
        defer {
            cut_media_free(&result.info);
            self.allocator.destroy(result);
        }
        for (self.clips.items, 0..) |*clip, i| if (clip.id == result.id) {
            clip.state = if (result.ok) .ready else .failed;
            clip.info = result.info;
            clip.info.poster = null;
            if (result.info.poster) |pixels| {
                const w = result.info.poster_width;
                const h = result.info.poster_height;
                clip.poster_pixels = self.allocator.dupe(u8, pixels[0..@intCast(w * h * 4)]) catch &.{};
            }
            return i;
        };
        return null;
    }
};

/// Familiar names for picture formats; others keep FFmpeg's short name.
pub fn imageFormatName(id: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "png", "PNG" },   .{ "mjpeg", "JPEG" }, .{ "webp", "WebP" }, .{ "bmp", "BMP" },
        .{ "tiff", "TIFF" }, .{ "gif", "GIF" },    .{ "qoi", "QOI" },   .{ "jpegxl", "JPEG XL" },
        .{ "svg", "SVG" },
    };
    for (names) |pair| if (std.mem.eql(u8, id, pair[0])) return pair[1];
    return id;
}

/// Familiar names for common codecs; others keep FFmpeg's short name.
pub fn codecName(id: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "h264", "H.264" },        .{ "hevc", "HEVC" },     .{ "av1", "AV1" },     .{ "vp8", "VP8" },
        .{ "vp9", "VP9" },           .{ "prores", "ProRes" }, .{ "dnxhd", "DNxHD" }, .{ "mpeg2video", "MPEG-2" },
        .{ "mjpeg", "Motion JPEG" }, .{ "aac", "AAC" },       .{ "mp3", "MP3" },     .{ "opus", "Opus" },
        .{ "vorbis", "Vorbis" },     .{ "flac", "FLAC" },     .{ "ac3", "AC-3" },    .{ "eac3", "E-AC-3" },
        .{ "alac", "ALAC" },
    };
    for (names) |pair| if (std.mem.eql(u8, id, pair[0])) return pair[1];
    if (std.mem.startsWith(u8, id, "pcm_")) return "PCM";
    return id;
}

/// "Stereo, 44.1 kHz" style audio summaries.
pub fn audioSummary(buffer: []u8, info: *const Info) []const u8 {
    const channels = switch (info.channels) {
        1 => "Mono",
        2 => "Stereo",
        else => "Multichannel",
    };
    if (@mod(info.sample_rate, 1000) == 0) return std.fmt.bufPrint(buffer, "{s}, {s}, {d} kHz", .{ codecName(info.audioCodec()), channels, @divTrunc(info.sample_rate, 1000) }) catch "";
    return std.fmt.bufPrint(buffer, "{s}, {s}, {d:.1} kHz", .{ codecName(info.audioCodec()), channels, @as(f64, @floatFromInt(info.sample_rate)) / 1000 }) catch "";
}

test "codec and audio summaries use familiar names" {
    var info = Info{ .channels = 2, .sample_rate = 44100 };
    @memcpy(info.audio_codec[0..9], "pcm_s16le");
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("PCM, Stereo, 44.1 kHz", audioSummary(&buffer, &info));
    try std.testing.expectEqualStrings("H.264", codecName("h264"));
}

/// "4:32" or "1:04:32", for lists.
pub fn shortDuration(buffer: []u8, us: i64) [:0]const u8 {
    const total: u64 = @intCast(@divTrunc(@max(us, 0) + 500_000, 1_000_000));
    if (total >= 3600) return std.fmt.bufPrintSentinel(buffer, "{d}:{d:0>2}:{d:0>2}", .{ total / 3600, total / 60 % 60, total % 60 }, 0) catch unreachable;
    return std.fmt.bufPrintSentinel(buffer, "{d}:{d:0>2}", .{ total / 60, total % 60 }, 0) catch unreachable;
}

test "short durations round to the nearest second" {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0:00", shortDuration(&buffer, 0));
    try std.testing.expectEqualStrings("4:32", shortDuration(&buffer, 271_600_000));
    try std.testing.expectEqualStrings("1:04:32", shortDuration(&buffer, 3_872_000_000));
}

test "clip names come from the path" {
    const owned = try std.testing.allocator.dupeSentinel(u8, "/media/interview-a.mov", 0);
    defer std.testing.allocator.free(owned);
    const named = Clip{ .id = 1, .path = owned };
    try std.testing.expectEqualStrings("interview-a.mov", named.name());
}
