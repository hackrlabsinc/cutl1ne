//! The timeline: tracks of clips placed in time. Times are whole frames at the
//! project's frame rate, so edits are exact at any rate, including 30000/1001.
const std = @import("std");

pub const Rate = struct {
    num: u32,
    den: u32,

    /// Frames per second for timecode: 24, 25, 30, 60. 29.97 counts as 30.
    pub fn nominal(self: Rate) u32 {
        return (self.num + self.den - 1) / self.den;
    }
    pub fn seconds(self: Rate, n: i64) f64 {
        return @as(f64, @floatFromInt(n)) * @as(f64, @floatFromInt(self.den)) / @as(f64, @floatFromInt(self.num));
    }
    pub fn frames(self: Rate, secs: f64) i64 {
        return @intFromFloat(@round(secs * @as(f64, @floatFromInt(self.num)) / @as(f64, @floatFromInt(self.den))));
    }
};

pub const TimeError = error{InvalidTime};

/// Parses "HH:MM:SS:FF" timecode, unit sequences such as "1m30s", "2.5s", "250ms"
/// and "48f", relative to `rate`.
pub fn parseTime(text: []const u8, rate: Rate) TimeError!i64 {
    const t = std.mem.trim(u8, text, " ");
    if (std.mem.count(u8, t, ":") == 3) {
        var parts = std.mem.splitScalar(u8, t, ':');
        var values: [4]i64 = undefined;
        for (&values) |*v| v.* = std.fmt.parseInt(i64, parts.next().?, 10) catch return error.InvalidTime;
        const fps: i64 = rate.nominal();
        if (values[1] >= 60 or values[2] >= 60 or values[3] >= fps or values[0] < 0) return error.InvalidTime;
        return ((values[0] * 60 + values[1]) * 60 + values[2]) * fps + values[3];
    }
    var total_seconds: f64 = 0;
    var extra_frames: i64 = 0;
    var i: usize = 0;
    if (t.len == 0) return error.InvalidTime;
    while (i < t.len) {
        const start = i;
        while (i < t.len and (std.ascii.isDigit(t[i]) or t[i] == '.')) i += 1;
        if (i == start) return error.InvalidTime;
        const value = std.fmt.parseFloat(f64, t[start..i]) catch return error.InvalidTime;
        const unit_start = i;
        while (i < t.len and std.ascii.isAlphabetic(t[i])) i += 1;
        const unit = t[unit_start..i];
        if (std.mem.eql(u8, unit, "h")) total_seconds += value * 3600 else if (std.mem.eql(u8, unit, "m")) total_seconds += value * 60 else if (std.mem.eql(u8, unit, "s")) total_seconds += value else if (std.mem.eql(u8, unit, "ms")) total_seconds += value / 1000 else if (std.mem.eql(u8, unit, "f")) {
            if (value != @floor(value)) return error.InvalidTime;
            extra_frames += @intFromFloat(value);
        } else return error.InvalidTime;
    }
    return rate.frames(total_seconds) + extra_frames;
}

/// HH:MM:SS:FF at the nominal rate.
pub fn formatTime(buffer: []u8, frames: i64, rate: Rate) []const u8 {
    const fps: i64 = rate.nominal();
    const f: u64 = @intCast(@max(frames, 0));
    const per: u64 = @intCast(fps);
    const secs = f / per;
    return std.fmt.bufPrint(buffer, "{d:0>2}:{d:0>2}:{d:0>2}:{d:0>2}", .{ secs / 3600, secs / 60 % 60, secs % 60, f % per }) catch unreachable;
}

pub const Clip = struct {
    /// Index into the project's media list.
    media: u32,
    /// Where the clip starts on the timeline.
    at: i64,
    /// The source range used, in source frames at the project rate.
    from: i64,
    to: i64,

    pub fn sourceLength(self: Clip) i64 {
        return self.to - self.from;
    }
};

pub const Kind = enum { video, audio };

pub const default_track_height = 56;
pub const min_track_height = 32;
pub const max_track_height = 200;

pub const Track = struct {
    kind: Kind,
    /// Playback speed of every clip on the track: 2 plays twice as fast, 0.5 at half speed.
    speed: f64 = 1,
    /// Display height in the timeline, in logical pixels.
    height: i32 = default_track_height,
    /// Sorted by `at`, without overlaps.
    clips: std.ArrayList(Clip) = .empty,

    /// Timeline frames a clip occupies at this track's speed.
    pub fn length(self: Track, clip: Clip) i64 {
        return @max(1, @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(clip.sourceLength())) / self.speed))));
    }
    pub fn end(self: Track, clip: Clip) i64 {
        return clip.at + self.length(clip);
    }

    /// The clip under timeline frame `t`.
    pub fn clipAt(self: Track, t: i64) ?usize {
        for (self.clips.items, 0..) |clip, i| if (t >= clip.at and t < self.end(clip)) return i;
        return null;
    }

    /// The source frame shown at timeline frame `t` for clip `i`.
    pub fn sourceFrame(self: Track, i: usize, t: i64) i64 {
        const clip = self.clips.items[i];
        const offset: i64 = @intFromFloat(@floor(@as(f64, @floatFromInt(t - clip.at)) * self.speed));
        return clip.from + @min(offset, clip.sourceLength() - 1);
    }

    pub fn sort(self: *Track) void {
        std.mem.sort(Clip, self.clips.items, {}, struct {
            fn less(_: void, a: Clip, b: Clip) bool {
                return a.at < b.at;
            }
        }.less);
    }

    /// Whether `clip` fits on the track without overlapping clips other than `skip`.
    pub fn fits(self: Track, clip: Clip, skip: ?usize) bool {
        if (clip.at < 0 or clip.to <= clip.from) return false;
        const clip_end = self.end(clip);
        for (self.clips.items, 0..) |other, i| {
            if (skip == i) continue;
            if (clip.at < self.end(other) and other.at < clip_end) return false;
        }
        return true;
    }

    /// Splits clip `i` at timeline frame `t`. Returns false when `t` is not inside it.
    pub fn split(self: *Track, allocator: std.mem.Allocator, i: usize, t: i64) !bool {
        const clip = self.clips.items[i];
        if (t <= clip.at or t >= self.end(clip)) return false;
        const cut = clip.from + @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(t - clip.at)) * self.speed)));
        if (cut <= clip.from or cut >= clip.to) return false;
        self.clips.items[i].to = cut;
        try self.clips.insert(allocator, i + 1, .{ .media = clip.media, .at = t, .from = cut, .to = clip.to });
        return true;
    }

    /// Changes the track's speed, so the track as a whole plays faster or slower.
    /// Clips are laid out again from the first: each starts after the one before
    /// it ends at the new speed, by their gap scaled to match. Clips that touched
    /// still touch, and rounding can never make them overlap.
    pub fn setSpeed(self: *Track, speed: f64) void {
        const ratio = self.speed / speed;
        const faster = Track{ .kind = self.kind, .speed = speed };
        var old_end: ?i64 = null;
        var new_end: i64 = 0;
        for (self.clips.items) |*clip| {
            const was_end = self.end(clip.*);
            if (old_end) |previous| {
                const gap = clip.at - previous;
                clip.at = new_end + @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(gap)) * ratio)));
            }
            old_end = was_end;
            new_end = faster.end(clip.*);
        }
        self.speed = speed;
    }
};

pub const Timeline = struct {
    tracks: std.ArrayList(Track) = .empty,

    pub fn deinit(self: *Timeline, allocator: std.mem.Allocator) void {
        for (self.tracks.items) |*track| track.clips.deinit(allocator);
        self.tracks.deinit(allocator);
    }

    pub fn clone(self: Timeline, allocator: std.mem.Allocator) !Timeline {
        var copy = Timeline{};
        errdefer copy.deinit(allocator);
        for (self.tracks.items) |track| {
            var t = track;
            t.clips = .empty;
            try t.clips.appendSlice(allocator, track.clips.items);
            try copy.tracks.append(allocator, t);
        }
        return copy;
    }

    /// The end of the last clip on any track.
    pub fn duration(self: Timeline) i64 {
        var last: i64 = 0;
        for (self.tracks.items) |track| for (track.clips.items) |clip| {
            last = @max(last, track.end(clip));
        };
        return last;
    }

    /// The first clip that overlaps another on its track, if any: a timeline the
    /// project file would reject.
    pub fn overlap(self: Timeline) ?struct { track: usize, clip: usize } {
        for (self.tracks.items, 0..) |track, ti| for (track.clips.items, 0..) |clip, ci| {
            if (!track.fits(clip, ci)) return .{ .track = ti, .clip = ci };
        };
        return null;
    }

    /// Splits every clip under `t`, on all tracks or only `only`. Returns how many were split.
    pub fn split(self: *Timeline, allocator: std.mem.Allocator, t: i64, only: ?usize) !usize {
        var splits: usize = 0;
        for (self.tracks.items, 0..) |*track, ti| {
            if (only != null and only != ti) continue;
            if (track.clipAt(t)) |i| if (try track.split(allocator, i, t)) {
                splits += 1;
            };
        }
        return splits;
    }

    /// Indexes of tracks of one kind, in timeline order.
    pub fn count(self: Timeline, kind: Kind) usize {
        var n: usize = 0;
        for (self.tracks.items) |track| n += @intFromBool(track.kind == kind);
        return n;
    }
};

/// Writes the timeline as a Luau table literal, indented by `indent` tabs.
pub fn write(writer: anytype, timeline: Timeline, media_names: []const []const u8, rate: Rate, indent: usize) !void {
    try writer.writeAll("{\n");
    inline for (.{ Kind.video, Kind.audio }) |kind| {
        try tabs(writer, indent + 1);
        try writer.print("{s} = {{\n", .{@tagName(kind)});
        for (timeline.tracks.items) |track| {
            if (track.kind != kind) continue;
            try tabs(writer, indent + 2);
            try writer.writeAll("{");
            if (track.speed != 1) try writer.print(" speed = {d},", .{track.speed});
            if (track.height != default_track_height) try writer.print(" height = {d},", .{track.height});
            if (track.clips.items.len == 0) {
                try writer.writeAll(" clips = {} },\n");
                continue;
            }
            try writer.writeAll(" clips = {\n");
            for (track.clips.items) |clip| {
                var a: [16]u8 = undefined;
                var b: [16]u8 = undefined;
                var c: [16]u8 = undefined;
                try tabs(writer, indent + 3);
                try writer.print("{{ media = \"{s}\", at = \"{s}\", from = \"{s}\", to = \"{s}\" }},\n", .{ media_names[clip.media], formatTime(&a, clip.at, rate), formatTime(&b, clip.from, rate), formatTime(&c, clip.to, rate) });
            }
            try tabs(writer, indent + 2);
            try writer.writeAll("} },\n");
        }
        try tabs(writer, indent + 1);
        try writer.writeAll("},\n");
    }
    try tabs(writer, indent);
    try writer.writeAll("}");
}

fn tabs(writer: anytype, n: usize) !void {
    for (0..n) |_| try writer.writeAll("\t");
}

const rate24 = Rate{ .num = 24, .den = 1 };

test "times parse from timecode and units and format as timecode" {
    try std.testing.expectEqual(@as(i64, 60), try parseTime("00:00:02:12", rate24));
    try std.testing.expectEqual(@as(i64, 60), try parseTime("2.5s", rate24));
    try std.testing.expectEqual(@as(i64, 2160), try parseTime("1m30s", rate24));
    try std.testing.expectEqual(@as(i64, 48), try parseTime("48f", rate24));
    try std.testing.expectEqual(@as(i64, 6), try parseTime("250ms", rate24));
    try std.testing.expectError(error.InvalidTime, parseTime("00:00:01:24", rate24));
    try std.testing.expectError(error.InvalidTime, parseTime("2 parsecs", rate24));
    const ntsc = Rate{ .num = 30000, .den = 1001 };
    try std.testing.expectEqual(@as(i64, 300), try parseTime("00:00:10:00", ntsc));
    try std.testing.expectEqual(@as(i64, 300), try parseTime("10.01s", ntsc));
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("01:00:01:05", formatTime(&buffer, 86429, rate24));
}

test "splitting and speed keep clips exact" {
    const a = std.testing.allocator;
    var track = Track{ .kind = .video };
    defer track.clips.deinit(a);
    try track.clips.append(a, .{ .media = 0, .at = 0, .from = 48, .to = 288 });
    try track.clips.append(a, .{ .media = 1, .at = 240, .from = 0, .to = 96 });
    try std.testing.expect(try track.split(a, 0, 100));
    try std.testing.expectEqual(@as(usize, 3), track.clips.items.len);
    try std.testing.expect(track.clips.items[0].to == 148 and track.clips.items[1].at == 100 and track.clips.items[1].from == 148);
    try std.testing.expectEqual(@as(i64, 200), track.sourceFrame(1, 152));
    track.setSpeed(2);
    try std.testing.expectEqual(@as(i64, 50), track.clips.items[0].at + track.length(track.clips.items[0]));
    try std.testing.expect(track.clips.items[1].at == 50 and track.clips.items[2].at == 120);
    try std.testing.expectEqual(@as(i64, 248), track.sourceFrame(1, 100));
    try std.testing.expect(!track.fits(.{ .media = 0, .at = 60, .from = 0, .to = 48 }, null));
    try std.testing.expect(track.fits(.{ .media = 0, .at = 168, .from = 0, .to = 48 }, null));
}

test "changing speed keeps touching clips touching, never overlapping" {
    const a = std.testing.allocator;
    // Three touching clips, then one after a gap: the clips that made a
    // project at 0.75× unreadable.
    var track = Track{ .kind = .video };
    defer track.clips.deinit(a);
    try track.clips.append(a, .{ .media = 0, .at = 0, .from = 0, .to = 350 });
    try track.clips.append(a, .{ .media = 0, .at = 350, .from = 350, .to = 1483 });
    try track.clips.append(a, .{ .media = 0, .at = 1483, .from = 1531, .to = 1854 });
    try track.clips.append(a, .{ .media = 0, .at = 1900, .from = 1900, .to = 1950 });
    for ([_]f64{ 0.75, 1.25, 0.3, 2, 1 }) |speed| {
        track.setSpeed(speed);
        // A timeline that borrows the track, to check it as the file would.
        var timeline = Timeline{};
        defer timeline.tracks.deinit(a);
        try timeline.tracks.append(a, track);
        try std.testing.expect(timeline.overlap() == null);
        try std.testing.expectEqual(track.end(track.clips.items[0]), track.clips.items[1].at);
        try std.testing.expectEqual(track.end(track.clips.items[1]), track.clips.items[2].at);
        try std.testing.expect(track.clips.items[3].at > track.end(track.clips.items[2]));
    }
    // Back at 1×, everything is where it started.
    try std.testing.expectEqual(@as(i64, 1900), track.clips.items[3].at);
}

test "the timeline writes as a Luau table literal" {
    const a = std.testing.allocator;
    var timeline = Timeline{};
    defer timeline.deinit(a);
    var video = Track{ .kind = .video, .speed = 1.5, .height = 80 };
    try video.clips.append(a, .{ .media = 0, .at = 24, .from = 0, .to = 48 });
    try timeline.tracks.append(a, video);
    try timeline.tracks.append(a, .{ .kind = .audio });
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try write(&out.writer, timeline, &.{"intro"}, rate24, 1);
    try std.testing.expectEqualStrings(
        "{\n" ++
            "\t\tvideo = {\n" ++
            "\t\t\t{ speed = 1.5, height = 80, clips = {\n" ++
            "\t\t\t\t{ media = \"intro\", at = \"00:00:01:00\", from = \"00:00:00:00\", to = \"00:00:02:00\" },\n" ++
            "\t\t\t} },\n" ++
            "\t\t},\n" ++
            "\t\taudio = {\n" ++
            "\t\t\t{ clips = {} },\n" ++
            "\t\t},\n" ++
            "\t}",
        out.written(),
    );
}
