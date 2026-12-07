//! Zig bindings for stream.c: frame-accurate video, speed-adjusted audio, and encoding.
const std = @import("std");

pub const Video = opaque {
    extern fn cut_video_open(path: [*:0]const u8) ?*Video;
    extern fn cut_video_frame(video: *Video, seconds: f64, width: c_int, height: c_int, rgba: [*]u8) c_int;
    extern fn cut_video_close(video: *Video) void;

    pub fn open(path: [:0]const u8) ?*Video {
        return cut_video_open(path.ptr);
    }
    /// Renders the frame shown at `seconds`, fitted inside `width` × `height`.
    pub fn frame(self: *Video, seconds: f64, width: u32, height: u32, rgba: []u8) bool {
        std.debug.assert(rgba.len >= width * height * 4);
        return cut_video_frame(self, seconds, @intCast(width), @intCast(height), rgba.ptr) == 0;
    }
    pub fn close(self: *Video) void {
        cut_video_close(self);
    }

    extern fn cut_video_size(video: *Video, width: *c_int, height: *c_int) void;
    extern fn cut_video_has_alpha(video: *Video) c_int;
    extern fn cut_video_picture(video: *Video, seconds: f64, width: c_int, height: c_int, rgba: [*]u8) c_int;
    extern fn cut_video_picture16(video: *Video, seconds: f64, width: c_int, height: c_int, rgba: [*]u16, stored: c_int) c_int;

    /// The size of the video's pictures, in pixels.
    pub fn size(self: *Video) [2]u32 {
        var w: c_int = 0;
        var h: c_int = 0;
        cut_video_size(self, &w, &h);
        return .{ @intCast(@max(0, w)), @intCast(@max(0, h)) };
    }

    /// Whether the pictures can have see-through parts.
    pub fn hasAlpha(self: *Video) bool {
        return cut_video_has_alpha(self) != 0;
    }

    /// Renders all of the picture shown at `seconds` at exactly `width` × `height`,
    /// with its alpha.
    pub fn picture(self: *Video, seconds: f64, width: u32, height: u32, rgba: []u8) bool {
        std.debug.assert(rgba.len >= width * height * 4);
        return cut_video_picture(self, seconds, @intCast(width), @intCast(height), rgba.ptr) == 0;
    }

    /// `picture` at 16 bits a channel; with `stored`, at the levels the file
    /// stores, as log curves expect.
    pub fn picture16(self: *Video, seconds: f64, width: u32, height: u32, rgba: []u16, stored: bool) bool {
        std.debug.assert(rgba.len >= width * height * 4);
        return cut_video_picture16(self, seconds, @intCast(width), @intCast(height), rgba.ptr, @intFromBool(stored)) == 0;
    }
};

/// SVG pictures, drawn at any size; see vector.h.
pub const Vector = opaque {
    extern fn cut_is_vector_path(path: [*:0]const u8) c_int;
    extern fn cut_vector_open(path: [*:0]const u8) ?*Vector;
    extern fn cut_vector_size(vector: *Vector, width: *f32, height: *f32) void;
    extern fn cut_vector_render(vector: *Vector, width: c_int, height: c_int, rgba: [*]u8) c_int;
    extern fn cut_vector_close(vector: *Vector) void;

    /// Whether `path` names an SVG file.
    pub fn isPath(path: [:0]const u8) bool {
        return cut_is_vector_path(path.ptr) != 0;
    }

    pub fn open(path: [:0]const u8) ?*Vector {
        return cut_vector_open(path.ptr);
    }

    /// The picture's own size, in pixels.
    pub fn size(self: *Vector) [2]f32 {
        var w: f32 = 0;
        var h: f32 = 0;
        cut_vector_size(self, &w, &h);
        return .{ w, h };
    }

    /// Draws all of the picture at exactly `width` × `height`, with its alpha.
    pub fn render(self: *Vector, width: u32, height: u32, rgba: []u8) bool {
        std.debug.assert(rgba.len >= width * height * 4);
        return cut_vector_render(self, @intCast(width), @intCast(height), rgba.ptr) == 0;
    }

    pub fn close(self: *Vector) void {
        cut_vector_close(self);
    }
};

extern fn cut_ffmpeg_version() [*:0]const u8;
extern fn cut_ffmpeg_license() [*:0]const u8;
extern fn cut_ffmpeg_configuration() [*:0]const u8;

/// The FFmpeg release this build uses, such as "9.0.2".
pub fn ffmpegVersion() [:0]const u8 {
    return std.mem.span(cut_ffmpeg_version());
}

/// FFmpeg's license as its build reports it, such as "GPL version 3 or later".
pub fn ffmpegLicense() [:0]const u8 {
    return std.mem.span(cut_ffmpeg_license());
}

/// The options FFmpeg was built with, which name the encoders it includes.
pub fn ffmpegConfiguration() [:0]const u8 {
    return std.mem.span(cut_ffmpeg_configuration());
}

pub const sample_rate = 48000;

pub const Audio = opaque {
    extern fn cut_audio_open(path: [*:0]const u8, rate: c_int, speed: f64) ?*Audio;
    extern fn cut_audio_read(audio: *Audio, seconds: f64, out: [*]f32, frames: c_int) c_int;
    extern fn cut_audio_close(audio: *Audio) void;

    pub fn open(path: [:0]const u8, speed: f64) ?*Audio {
        return cut_audio_open(path.ptr, sample_rate, speed);
    }
    /// Opens at another sample rate, such as a low one for drawing waveforms.
    pub fn openAtRate(path: [:0]const u8, rate: u32) ?*Audio {
        return cut_audio_open(path.ptr, @intCast(rate), 1);
    }
    /// Fills `out` (interleaved stereo) starting at source time `seconds`.
    pub fn read(self: *Audio, seconds: f64, out: []f32) void {
        _ = cut_audio_read(self, seconds, out.ptr, @intCast(out.len / 2));
    }
    pub fn close(self: *Audio) void {
        cut_audio_close(self);
    }
};

pub const Encoder = opaque {
    extern fn cut_encoder_open(path: [*:0]const u8, width: c_int, height: c_int, fps_num: c_int, fps_den: c_int, video: [*:0]const u8, quality: c_int, audio: ?[*:0]const u8, rate: c_int, err: [*]u8, err_size: c_int) ?*Encoder;
    extern fn cut_encoder_video(encoder: *Encoder, rgba: [*]const u8) c_int;
    extern fn cut_encoder_audio(encoder: *Encoder, samples: [*]const f32, frames: c_int) c_int;
    extern fn cut_encoder_finish(encoder: *Encoder) c_int;
    extern fn cut_encoder_abort(encoder: *Encoder) void;

    pub const Options = struct {
        width: u32,
        height: u32,
        fps_num: u32,
        fps_den: u32,
        video: [:0]const u8,
        quality: u8,
        audio: ?[:0]const u8,
    };

    /// On failure, `message` holds the reason.
    pub fn open(path: [:0]const u8, o: Options, message: []u8) ?*Encoder {
        @memset(message, 0);
        return cut_encoder_open(path.ptr, @intCast(o.width), @intCast(o.height), @intCast(o.fps_num), @intCast(o.fps_den), o.video.ptr, o.quality, if (o.audio) |a| a.ptr else null, sample_rate, message.ptr, @intCast(message.len));
    }
    pub fn video(self: *Encoder, rgba: []const u8) bool {
        return cut_encoder_video(self, rgba.ptr) == 0;
    }
    pub fn audio(self: *Encoder, samples: []const f32) bool {
        return cut_encoder_audio(self, samples.ptr, @intCast(samples.len / 2)) == 0;
    }
    pub fn finish(self: *Encoder) bool {
        return cut_encoder_finish(self) == 0;
    }
    pub fn abort(self: *Encoder) void {
        cut_encoder_abort(self);
    }
};

/// A scratch file path for tests, under $TMPDIR.
pub fn scratchPath(buffer: []u8, name: []const u8) [:0]const u8 {
    const dir = std.c.getenv("TMPDIR");
    return std.fmt.bufPrintSentinel(buffer, "{s}/{s}", .{ if (dir) |d| std.mem.span(d) else "/tmp", name }, 0) catch unreachable;
}

test "encoded video reads back frame-accurately, and audio at any speed" {
    var path_buffer: [256]u8 = undefined;
    const path = scratchPath(&path_buffer, "cutl1ne-stream-test.mp4");
    var message: [256]u8 = undefined;
    const w = 64;
    const h = 36;
    const encoder = Encoder.open(path, .{ .width = w, .height = h, .fps_num = 24, .fps_den = 1, .video = "libx264", .quality = 18, .audio = "aac" }, &message) orelse {
        std.debug.print("{s}\n", .{std.mem.sliceTo(&message, 0)});
        return error.EncoderFailed;
    };
    var rgba: [w * h * 4]u8 = undefined;
    var tone: [2000 * 2]f32 = undefined;
    var sample: usize = 0;
    for (0..48) |i| {
        // Red for the first second, then blue.
        var p: usize = 0;
        while (p < rgba.len) : (p += 4) {
            rgba[p] = if (i < 24) 220 else 20;
            rgba[p + 1] = 20;
            rgba[p + 2] = if (i < 24) 20 else 220;
            rgba[p + 3] = 255;
        }
        try std.testing.expect(encoder.video(&rgba));
        for (0..2000) |n| {
            const v: f32 = @floatCast(0.4 * @sin(@as(f64, @floatFromInt(sample + n)) * 2 * std.math.pi * 440 / sample_rate));
            tone[n * 2] = v;
            tone[n * 2 + 1] = v;
        }
        sample += 2000;
        try std.testing.expect(encoder.audio(&tone));
    }
    try std.testing.expect(encoder.finish());

    const video = Video.open(path) orelse return error.OpenFailed;
    defer video.close();
    var out: [32 * 18 * 4]u8 = undefined;
    const center = (9 * 32 + 16) * 4;
    try std.testing.expect(video.frame(1.5, 32, 18, &out));
    try std.testing.expect(out[center + 2] > 150 and out[center] < 80);
    try std.testing.expect(video.frame(0.5, 32, 18, &out));
    try std.testing.expect(out[center] > 150 and out[center + 2] < 80);
    // Frame accuracy: the last red frame and the first blue one.
    try std.testing.expect(video.frame(23.5 / 24.0, 32, 18, &out));
    try std.testing.expect(out[center] > 150);
    try std.testing.expect(video.frame(24.5 / 24.0, 32, 18, &out));
    try std.testing.expect(out[center + 2] > 150);
    // Wider than the source: the frame is centered with black bars.
    var wide: [96 * 18 * 4]u8 = undefined;
    try std.testing.expect(video.frame(0.5, 96, 18, &wide));
    try std.testing.expect(wide[(9 * 96 + 2) * 4] < 10 and wide[(9 * 96 + 48) * 4] > 150);

    inline for (.{ 1.0, 2.0, 0.5 }) |speed| {
        const audio = Audio.open(path, speed) orelse return error.OpenFailed;
        defer audio.close();
        var buffer: [4800 * 2]f32 = undefined;
        audio.read(0.5, &buffer);
        var peak: f32 = 0;
        for (buffer) |s| peak = @max(peak, @abs(s));
        try std.testing.expect(peak > 0.2 and peak < 0.6);
        // Past the end is silence.
        audio.read(5, &buffer);
        for (buffer) |s| try std.testing.expectEqual(@as(f32, 0), s);
    }
}

test "SVG pictures draw at any size, see-through where they're empty" {
    var buffer: [256]u8 = undefined;
    const path = scratchPath(&buffer, "cutl1ne-vector.svg");
    const file = std.c.fopen(path.ptr, "w") orelse return error.SkipZigTest;
    const svg = "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='20'><rect x='10' y='5' width='20' height='10' fill='#ff0000'/></svg>";
    _ = std.c.fwrite(svg.ptr, 1, svg.len, file);
    _ = std.c.fclose(file);
    try std.testing.expect(Vector.isPath(path) and !Vector.isPath("clip.mp4"));
    const picture = Vector.open(path) orelse return error.OpenFailed;
    defer picture.close();
    try std.testing.expectEqual([2]f32{ 40, 20 }, picture.size());
    // At twice its size, the red box is in the middle and the corners are clear.
    var rgba: [80 * 40 * 4]u8 = undefined;
    try std.testing.expect(picture.render(80, 40, &rgba));
    const center = (20 * 80 + 40) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, rgba[center..][0..4]);
    try std.testing.expectEqual(@as(u8, 0), rgba[3]);
}
