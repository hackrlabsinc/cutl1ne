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
    /// How fast the clip plays its source: 2 plays twice as fast, 0.5 at half speed.
    speed: f64 = 1,
    /// How each property changes over the clip; see `Property`. The clip owns
    /// them: copy a clip with `clone`, and free it with `deinit`.
    curves: std.EnumArray(Property, Curve) = .initFill(.{}),
    /// How the camera recorded the clip's colors.
    input: ColorInput = .rec709,
    /// The project's LUT the clip's look comes from, by index, if any.
    lut: ?u32 = null,
    /// Color wheels for the shadows, middle, and highlights.
    lift: Wheel = .{},
    gamma: Wheel = .{},
    gain: Wheel = .{},
    /// Clips with the same link move, trim, and go together, such as a video
    /// file's picture and sound placed at once.
    link: ?u32 = null,

    pub fn deinit(self: *Clip, allocator: std.mem.Allocator) void {
        for (&self.curves.values) |*curve| curve.deinit(allocator);
    }

    pub fn clone(self: Clip, allocator: std.mem.Allocator) !Clip {
        var copy = self;
        copy.curves = .initFill(.{});
        errdefer copy.deinit(allocator);
        for (std.enums.values(Property)) |property| copy.curves.set(property, try self.curves.getPtrConst(property).clone(allocator));
        return copy;
    }

    /// Whether two clips cover the same media at the same place, whatever their curves.
    pub fn samePlace(self: Clip, other: Clip) bool {
        return self.media == other.media and self.at == other.at and self.from == other.from and self.to == other.to and self.speed == other.speed;
    }

    /// Timeline frames the clip occupies at its speed.
    pub fn length(self: Clip) i64 {
        return @max(1, @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(self.sourceLength())) / self.speed))));
    }

    pub fn end(self: Clip) i64 {
        return self.at + self.length();
    }

    /// The source frame shown at timeline frame `t`.
    pub fn sourceAt(self: Clip, t: i64) i64 {
        const offset: i64 = @intFromFloat(@floor(@as(f64, @floatFromInt(t - self.at)) * self.speed));
        return self.from + @min(offset, self.sourceLength() - 1);
    }

    /// The speed that plays the clip's footage in `frames` timeline frames.
    pub fn speedFor(self: Clip, frames: i64) f64 {
        return @as(f64, @floatFromInt(self.sourceLength())) / @as(f64, @floatFromInt(@max(1, frames)));
    }

    pub fn sourceLength(self: Clip) i64 {
        return self.to - self.from;
    }

    /// Property `property` at source frame `frame`.
    pub fn value(self: *const Clip, property: Property, frame: f64) f32 {
        return self.curves.getPtrConst(property).at(frame, property.default());
    }
};

/// How a camera recorded colors: as Rec. 709 video, or as Sony's S-Log3 in
/// one of its gamuts, which needs turning into Rec. 709 to look right.
pub const ColorInput = enum {
    rec709,
    slog3_cine,
    slog3,

    pub fn label(self: ColorInput) [:0]const u8 {
        return switch (self) {
            .rec709 => "Rec. 709",
            .slog3_cine => "S-Log3 · S-Gamut3.Cine",
            .slog3 => "S-Log3 · S-Gamut3",
        };
    }
};

/// A color wheel: a point in the unit disc, whose angle is a hue and whose
/// distance is how much of it, and a master amount from -1 to 1.
pub const Wheel = struct {
    x: f32 = 0,
    y: f32 = 0,
    master: f32 = 0,

    pub fn isZero(self: Wheel) bool {
        return self.x == 0 and self.y == 0 and self.master == 0;
    }

    /// The wheel's color as an offset for each channel, summing to zero.
    /// Red is at angle 0, to the right, green a third of a turn round, and
    /// blue two thirds, as the wheel draws them.
    pub fn offsets(self: Wheel) [3]f32 {
        const amount = @min(1, @sqrt(self.x * self.x + self.y * self.y));
        if (amount == 0) return .{ 0, 0, 0 };
        const angle = std.math.atan2(self.y, self.x);
        var out: [3]f32 = undefined;
        for (&out, 0..) |*o, c| o.* = amount * @cos(angle - @as(f32, @floatFromInt(c)) * std.math.tau / 3);
        return out;
    }
};

/// What a clip's curves can change: volume for sound; for pictures, how they
/// show, where they sit in the frame, and their color.
pub const Property = enum {
    volume,
    opacity,
    /// Moves the picture right by a share of the frame's width, or left.
    x,
    /// Moves the picture down by a share of the frame's height, or up.
    y,
    /// The picture's size, as a multiple of the largest that fits the frame.
    scale,
    /// Turns the picture clockwise, in degrees.
    rotation,
    /// Stops brighter or darker, in linear light.
    exposure,
    /// From cooler to warmer.
    temperature,
    /// From greener to more magenta.
    tint,
    brightness,
    contrast,
    saturation,
    /// How much of the clip's LUT shows.
    lut_strength,

    pub fn default(self: Property) f32 {
        return switch (self) {
            .volume, .opacity, .scale, .lut_strength => 1,
            .x, .y, .rotation, .exposure, .temperature, .tint, .brightness, .contrast, .saturation => 0,
        };
    }

    /// The lowest and highest values: volume up to twice as loud, brightness
    /// from black to white, contrast and saturation from none to double, a
    /// picture moved up to a whole frame away, scaled up to four times, and
    /// turned a full turn either way.
    pub fn range(self: Property) [2]f32 {
        return switch (self) {
            .volume => .{ 0, 2 },
            .opacity, .lut_strength => .{ 0, 1 },
            .scale => .{ 0, 4 },
            .rotation => .{ -360, 360 },
            .exposure => .{ -4, 4 },
            .x, .y, .temperature, .tint, .brightness, .contrast, .saturation => .{ -1, 1 },
        };
    }

    pub fn label(self: Property) [:0]const u8 {
        return switch (self) {
            .volume => "Volume",
            .opacity => "Opacity",
            .x => "Position X",
            .y => "Position Y",
            .scale => "Scale",
            .rotation => "Rotation",
            .exposure => "Exposure",
            .temperature => "Temperature",
            .tint => "Tint",
            .lut_strength => "LUT strength",
            .brightness => "Brightness",
            .contrast => "Contrast",
            .saturation => "Saturation",
        };
    }

    /// How people read a value: as a percentage, a signed change, pixels across
    /// or down the frame, or degrees.
    pub const Unit = enum { percent, change, pixels_across, pixels_down, degrees, stops };

    pub fn unit(self: Property) Unit {
        return switch (self) {
            .volume, .opacity, .scale, .lut_strength => .percent,
            .brightness, .contrast, .saturation, .temperature, .tint => .change,
            .exposure => .stops,
            .x => .pixels_across,
            .y => .pixels_down,
            .rotation => .degrees,
        };
    }

    /// Value `v` in the units people read, for a frame `size` pixels wide and high.
    pub fn display(self: Property, v: f32, size: [2]u32) f32 {
        return v * self.perUnit(size);
    }

    /// The value shown as `shown` in the units people read.
    pub fn fromDisplay(self: Property, shown: f32, size: [2]u32) f32 {
        return shown / self.perUnit(size);
    }

    fn perUnit(self: Property, size: [2]u32) f32 {
        return switch (self.unit()) {
            .percent, .change => 100,
            .pixels_across => @floatFromInt(@max(1, size[0])),
            .pixels_down => @floatFromInt(@max(1, size[1])),
            .degrees, .stops => 1,
        };
    }

    /// How far the arrow keys move a value: 5% or 10 px or 5°, or with `fine`,
    /// 1% or 1 px or 1°.
    pub fn step(self: Property, fine: bool, size: [2]u32) f32 {
        const shown: f32 = switch (self.unit()) {
            .percent, .change, .degrees => if (fine) 1 else 5,
            .pixels_across, .pixels_down => if (fine) 1 else 10,
            .stops => if (fine) 0.1 else 0.5,
        };
        return self.fromDisplay(shown, size);
    }

    /// The properties clips on a track of `kind` have, in the order they're listed.
    pub fn of(kind: Kind) []const Property {
        return switch (kind) {
            .audio => &.{.volume},
            .video => &.{ .opacity, .x, .y, .scale, .rotation, .exposure, .temperature, .tint, .brightness, .contrast, .saturation, .lut_strength },
        };
    }
};

/// A value at a source frame of a clip's media.
pub const Point = struct { frame: i64 = 0, value: f32 = 0 };

/// A property over time: points at source frames, with straight lines between
/// them. Before the first point and after the last, the value holds. With no
/// points the property keeps its default; one point sets it for the whole clip.
/// Points mark the source, so cutting, trimming, moving, or speeding up a clip
/// leaves its curve on the same pictures and sounds.
pub const Curve = struct {
    /// Sorted by frame, at most one per frame. The curve owns them: copy a
    /// curve with `clone`, and free it with `deinit`.
    points: std.ArrayList(Point) = .empty,

    pub fn deinit(self: *Curve, allocator: std.mem.Allocator) void {
        self.points.deinit(allocator);
    }

    pub fn clone(self: Curve, allocator: std.mem.Allocator) !Curve {
        return .{ .points = try self.points.clone(allocator) };
    }

    pub fn slice(self: *const Curve) []const Point {
        return self.points.items;
    }

    /// A curve that holds `v` throughout.
    pub fn constant(allocator: std.mem.Allocator, v: f32) !Curve {
        var curve = Curve{};
        try curve.points.append(allocator, .{ .value = v });
        return curve;
    }

    /// Makes the curve hold `v` throughout, in place of its points.
    pub fn setConstant(self: *Curve, allocator: std.mem.Allocator, v: f32) !void {
        self.points.clearRetainingCapacity();
        try self.points.append(allocator, .{ .value = v });
    }

    /// The index of the first point after `frame`, found by halving.
    pub fn after(self: *const Curve, frame: f64) usize {
        const points = self.slice();
        var low: usize = 0;
        var high = points.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (@as(f64, @floatFromInt(points[mid].frame)) <= frame) low = mid + 1 else high = mid;
        }
        return low;
    }

    pub fn at(self: *const Curve, frame: f64, default: f32) f32 {
        const points = self.slice();
        if (points.len == 0) return default;
        const i = self.after(frame);
        if (i == 0) return points[0].value;
        if (i == points.len) return points[i - 1].value;
        const before = points[i - 1];
        const left: f64 = @floatFromInt(before.frame);
        const right: f64 = @floatFromInt(points[i].frame);
        const t: f32 = @floatCast((frame - left) / (right - left));
        return before.value + (points[i].value - before.value) * t;
    }

    /// Sets the value at `frame`, replacing a point already there. Returns the
    /// point's index.
    pub fn set(self: *Curve, allocator: std.mem.Allocator, frame: i64, v: f32) !usize {
        const i = self.after(@floatFromInt(frame));
        if (i > 0 and self.points.items[i - 1].frame == frame) {
            self.points.items[i - 1].value = v;
            return i - 1;
        }
        try self.points.insert(allocator, i, .{ .frame = frame, .value = v });
        return i;
    }

    pub fn remove(self: *Curve, i: usize) void {
        if (i < self.points.items.len) _ = self.points.orderedRemove(i);
    }

    /// Moves point `i`, keeping it between its neighbors so the order holds.
    pub fn move(self: *Curve, i: usize, frame: i64, v: f32) void {
        const points = self.points.items;
        if (i >= points.len) return;
        const low = if (i > 0) points[i - 1].frame + 1 else std.math.minInt(i64);
        const high = if (i + 1 < points.len) points[i + 1].frame - 1 else std.math.maxInt(i64);
        points[i] = .{ .frame = std.math.clamp(frame, low, @max(low, high)), .value = v };
    }
};

pub const Kind = enum { video, audio };

/// The slowest and fastest a clip can play.
pub const min_speed = 0.1;
pub const max_speed = 16;

pub const default_track_height = 56;
pub const min_track_height = 32;

pub const Track = struct {
    kind: Kind,
    /// Display height in the timeline, in logical pixels.
    height: i32 = default_track_height,
    /// Whether the timeline shows a lane for each of the clips' properties under the track.
    expanded: bool = false,
    /// Sorted by `at`, without overlaps.
    clips: std.ArrayList(Clip) = .empty,

    pub fn deinit(self: *Track, allocator: std.mem.Allocator) void {
        for (self.clips.items) |*clip| clip.deinit(allocator);
        self.clips.deinit(allocator);
    }

    /// Removes clip `i` and frees it.
    pub fn removeClip(self: *Track, allocator: std.mem.Allocator, i: usize) void {
        var clip = self.clips.orderedRemove(i);
        clip.deinit(allocator);
    }

    /// The clip under timeline frame `t`.
    pub fn clipAt(self: Track, t: i64) ?usize {
        for (self.clips.items, 0..) |clip, i| if (t >= clip.at and t < clip.end()) return i;
        return null;
    }

    /// The source frame shown at timeline frame `t` for clip `i`.
    pub fn sourceFrame(self: Track, i: usize, t: i64) i64 {
        return self.clips.items[i].sourceAt(t);
    }

    /// Where clip `i` may reach before the next clip, or null when nothing follows it.
    pub fn roomAfter(self: Track, i: usize) ?i64 {
        return if (i + 1 < self.clips.items.len) self.clips.items[i + 1].at else null;
    }

    /// Where the clip before clip `i` ends, or 0 when it's the first.
    pub fn roomBefore(self: Track, i: usize) i64 {
        return if (i > 0) self.clips.items[i - 1].end() else 0;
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
        const clip_end = clip.end();
        for (self.clips.items, 0..) |other, i| {
            if (skip == i) continue;
            if (clip.at < other.end() and other.at < clip_end) return false;
        }
        return true;
    }

    /// Splits clip `i` at timeline frame `t`. Returns false when `t` is not inside it.
    pub fn split(self: *Track, allocator: std.mem.Allocator, i: usize, t: i64) !bool {
        const clip = self.clips.items[i];
        if (t <= clip.at or t >= clip.end()) return false;
        const cut = clip.from + @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(t - clip.at)) * clip.speed)));
        if (cut <= clip.from or cut >= clip.to) return false;
        // The second half keeps everything else, its curves included.
        var second = try clip.clone(allocator);
        errdefer second.deinit(allocator);
        second.at = t;
        second.from = cut;
        try self.clips.insert(allocator, i + 1, second);
        self.clips.items[i].to = cut;
        return true;
    }

    /// Sets clip `i`'s speed, keeping its start and its footage, so it plays
    /// shorter or longer. Returns false when it would then overlap the next clip.
    pub fn setClipSpeed(self: *Track, i: usize, speed: f64) bool {
        var clip = self.clips.items[i];
        clip.speed = std.math.clamp(speed, min_speed, max_speed);
        if (!self.fits(clip, i)) return false;
        self.clips.items[i].speed = clip.speed;
        return true;
    }
};

pub const Timeline = struct {
    tracks: std.ArrayList(Track) = .empty,

    pub fn deinit(self: *Timeline, allocator: std.mem.Allocator) void {
        for (self.tracks.items) |*track| track.deinit(allocator);
        self.tracks.deinit(allocator);
    }

    pub fn clone(self: Timeline, allocator: std.mem.Allocator) !Timeline {
        var copy = Timeline{};
        errdefer copy.deinit(allocator);
        for (self.tracks.items) |track| {
            var t = track;
            t.clips = .empty;
            try copy.tracks.append(allocator, t);
            const clips = &copy.tracks.items[copy.tracks.items.len - 1].clips;
            try clips.ensureTotalCapacity(allocator, track.clips.items.len);
            for (track.clips.items) |clip| clips.appendAssumeCapacity(try clip.clone(allocator));
        }
        return copy;
    }

    /// The end of the last clip on any track.
    pub fn duration(self: Timeline) i64 {
        var last: i64 = 0;
        for (self.tracks.items) |track| for (track.clips.items) |clip| {
            last = @max(last, clip.end());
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

    /// Splits every clip under `t`, on all tracks or only `only` and the clips
    /// linked to the one there. Returns how many were split. Linked halves stay
    /// linked: the first halves as they were, the second halves anew.
    pub fn split(self: *Timeline, allocator: std.mem.Allocator, t: i64, only: ?usize) !usize {
        const link: ?u32 = if (only) |ti| (if (ti < self.tracks.items.len) (if (self.tracks.items[ti].clipAt(t)) |i| self.tracks.items[ti].clips.items[i].link else null) else null) else null;
        // Each link that's cut gets a new one for its second halves.
        var renamed: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer renamed.deinit(allocator);
        var next = self.nextLink();
        var splits: usize = 0;
        for (self.tracks.items, 0..) |*track, ti| {
            const i = track.clipAt(t) orelse continue;
            const partner = link != null and track.clips.items[i].link == link;
            if (only != null and only != ti and !partner) continue;
            if (!try track.split(allocator, i, t)) continue;
            splits += 1;
            const second = &track.clips.items[i + 1];
            if (second.link) |old| {
                const entry = try renamed.getOrPut(allocator, old);
                if (!entry.found_existing) {
                    entry.value_ptr.* = next;
                    next += 1;
                }
                second.link = entry.value_ptr.*;
            }
        }
        return splits;
    }

    /// A link no clip has yet.
    pub fn nextLink(self: Timeline) u32 {
        var next: u32 = 1;
        for (self.tracks.items) |track| for (track.clips.items) |clip| {
            if (clip.link) |l| next = @max(next, l + 1);
        };
        return next;
    }

    /// Indexes of tracks of one kind, in timeline order.
    pub fn count(self: Timeline, kind: Kind) usize {
        var n: usize = 0;
        for (self.tracks.items) |track| n += @intFromBool(track.kind == kind);
        return n;
    }
};

/// Writes the timeline as a Luau table literal, indented by `indent` tabs.
pub fn write(writer: anytype, timeline: Timeline, media_names: []const []const u8, lut_names: []const []const u8, rate: Rate, indent: usize) !void {
    try writer.writeAll("{\n");
    inline for (.{ Kind.video, Kind.audio }) |kind| {
        try tabs(writer, indent + 1);
        try writer.print("{s} = {{\n", .{@tagName(kind)});
        for (timeline.tracks.items) |track| {
            if (track.kind != kind) continue;
            try tabs(writer, indent + 2);
            try writer.writeAll("{");
            if (track.height != default_track_height) try writer.print(" height = {d},", .{track.height});
            if (track.expanded) try writer.writeAll(" expanded = true,");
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
                try writer.print("{{ media = \"{s}\", at = \"{s}\", from = \"{s}\", to = \"{s}\"", .{ media_names[clip.media], formatTime(&a, clip.at, rate), formatTime(&b, clip.from, rate), formatTime(&c, clip.to, rate) });
                if (clip.speed != 1) try writer.print(", speed = {d}", .{clip.speed});
                if (clip.link) |l| try writer.print(", link = {d}", .{l});
                try writeColor(writer, clip, lut_names);
                try writeCurves(writer, clip, rate);
                try writer.writeAll(" },\n");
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

/// A clip's properties after its times: `volume = 0.5` for one value, or a list
/// of `{ time, value }` points at source times.
fn writeCurves(writer: anytype, clip: Clip, rate: Rate) !void {
    for (std.enums.values(Property)) |property| {
        const points = clip.curves.getPtrConst(property).slice();
        if (points.len == 0) continue;
        try writer.print(", {t} = ", .{property});
        if (points.len == 1) {
            try writeValue(writer, points[0].value);
            continue;
        }
        try writer.writeAll("{");
        for (points, 0..) |point, i| {
            var time: [16]u8 = undefined;
            try writer.print("{s} {{ \"{s}\", ", .{ if (i == 0) "" else ",", formatTime(&time, point.frame, rate) });
            try writeValue(writer, point.value);
            try writer.writeAll(" }");
        }
        try writer.writeAll(" }");
    }
}

/// A value to three decimal places, without trailing zeros.
/// A clip's color settings that aren't curves: its input, LUT, and wheels,
/// each only when it changes something.
fn writeColor(writer: anytype, clip: Clip, lut_names: []const []const u8) !void {
    if (clip.input != .rec709) try writer.print(", input = \"{t}\"", .{clip.input});
    if (clip.lut) |l| if (l < lut_names.len) try writer.print(", lut = \"{s}\"", .{lut_names[l]});
    inline for (.{ "lift", "gamma", "gain" }) |name| {
        const wheel = @field(clip, name);
        if (!wheel.isZero()) {
            try writer.print(", {s} = {{ ", .{name});
            try writeValue(writer, wheel.x);
            try writer.writeAll(", ");
            try writeValue(writer, wheel.y);
            try writer.writeAll(", ");
            try writeValue(writer, wheel.master);
            try writer.writeAll(" }");
        }
    }
}

/// Five decimals keep a position to a fraction of a pixel, even across a 4K frame.
fn writeValue(writer: anytype, v: f32) !void {
    try writer.print("{d}", .{@round(@as(f64, v) * 100_000) / 100_000});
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
    defer track.deinit(a);
    try track.clips.append(a, .{ .media = 0, .at = 0, .from = 48, .to = 288 });
    try track.clips.append(a, .{ .media = 1, .at = 240, .from = 0, .to = 96 });
    try std.testing.expect(try track.split(a, 0, 100));
    try std.testing.expectEqual(@as(usize, 3), track.clips.items.len);
    try std.testing.expect(track.clips.items[0].to == 148 and track.clips.items[1].at == 100 and track.clips.items[1].from == 148);
    try std.testing.expectEqual(@as(i64, 200), track.sourceFrame(1, 152));
    // A faster clip keeps its start and footage and plays shorter.
    try std.testing.expect(track.setClipSpeed(0, 2));
    try std.testing.expectEqual(@as(i64, 50), track.clips.items[0].end());
    try std.testing.expectEqual(@as(i64, 146), track.sourceFrame(0, 49));
    try std.testing.expect(!track.fits(.{ .media = 0, .at = 60, .from = 0, .to = 48 }, null));
    // Slower would run into the next clip, so it's refused.
    try std.testing.expect(!track.setClipSpeed(1, 0.5));
    try std.testing.expectEqual(@as(f64, 1), track.clips.items[1].speed);
    try std.testing.expectEqual(@as(?i64, 240), track.roomAfter(1));
    try std.testing.expectEqual(@as(i64, 50), track.roomBefore(1));
    // Cutting a fast clip gives both halves its speed.
    try std.testing.expect(try track.split(a, 0, 25));
    try std.testing.expect(track.clips.items[0].to == 98 and track.clips.items[1].from == 98 and track.clips.items[1].speed == 2);
    try std.testing.expectEqual(@as(f64, 4), (Clip{ .media = 0, .at = 0, .from = 0, .to = 100 }).speedFor(25));
}

test "curves hold before and after their points and glide between them" {
    const a = std.testing.allocator;
    var curve = Curve{};
    defer curve.deinit(a);
    try std.testing.expectEqual(@as(f32, 0.7), curve.at(10, 0.7));
    _ = try curve.set(a, 100, 1);
    try std.testing.expectEqual(@as(f32, 1), curve.at(0, 0.7));
    _ = try curve.set(a, 200, 0);
    _ = try curve.set(a, 50, 0.5);
    try std.testing.expectEqual(@as(usize, 3), curve.slice().len);
    try std.testing.expectEqual(@as(i64, 50), curve.slice()[0].frame);
    try std.testing.expectEqual(@as(f32, 0.75), curve.at(75, 0));
    try std.testing.expectEqual(@as(f32, 0.5), curve.at(150, 0));
    try std.testing.expectEqual(@as(f32, 1), curve.at(100, 0));
    try std.testing.expectEqual(@as(f32, 0), curve.at(1000, 1));
    // Setting a point where one is replaces it.
    _ = try curve.set(a, 100, 0.2);
    try std.testing.expect(curve.slice().len == 3 and curve.slice()[1].value == 0.2);
    // Points stay between their neighbors.
    curve.move(1, 500, 0.3);
    try std.testing.expectEqual(@as(i64, 199), curve.slice()[1].frame);
    curve.remove(0);
    try std.testing.expect(curve.slice().len == 2 and curve.slice()[0].frame == 199);
    var constant = try Curve.constant(a, 0.4);
    defer constant.deinit(a);
    try std.testing.expectEqual(@as(f32, 0.4), constant.at(12345, 1));
}

test "curves take any number of points, in any order" {
    const a = std.testing.allocator;
    var curve = Curve{};
    defer curve.deinit(a);
    // Out of order, as hand-edited files and clicks can be.
    var frame: i64 = 0;
    for (0..10_000) |i| {
        frame = @intCast((i * 7919) % 10_000);
        _ = try curve.set(a, frame * 2, @floatFromInt(@mod(frame, 2)));
    }
    try std.testing.expectEqual(@as(usize, 10_000), curve.slice().len);
    for (curve.slice()[1..], curve.slice()[0 .. curve.slice().len - 1]) |point, before| try std.testing.expect(point.frame > before.frame);
    try std.testing.expectEqual(@as(f32, 0.5), curve.at(1, 0));
    try std.testing.expectEqual(@as(f32, 0.5), curve.at(19_997, 0));
}

test "copied timelines own their curves" {
    const a = std.testing.allocator;
    var timeline = Timeline{};
    defer timeline.deinit(a);
    try timeline.tracks.append(a, .{ .kind = .audio });
    var clip = Clip{ .media = 0, .at = 0, .from = 0, .to = 100 };
    for (0..100) |i| _ = try clip.curves.getPtr(.volume).set(a, @intCast(i), 1);
    try timeline.tracks.items[0].clips.append(a, clip);
    var copy = try timeline.clone(a);
    defer copy.deinit(a);
    // Changing the copy, as an edit does to the draft, leaves the original as it was.
    _ = try copy.tracks.items[0].clips.items[0].curves.getPtr(.volume).set(a, 50, 0);
    copy.tracks.items[0].removeClip(a, 0);
    try std.testing.expectEqual(@as(f32, 1), timeline.tracks.items[0].clips.items[0].value(.volume, 50));
    // Cutting gives each half its own copy.
    _ = try timeline.split(a, 40, null);
    _ = try timeline.tracks.items[0].clips.items[1].curves.getPtr(.volume).set(a, 60, 0);
    try std.testing.expectEqual(@as(f32, 1), timeline.tracks.items[0].clips.items[0].value(.volume, 60));
}

test "a clip's curve stays on its source when the clip is cut or sped up" {
    const a = std.testing.allocator;
    var track = Track{ .kind = .audio };
    defer track.deinit(a);
    var clip = Clip{ .media = 0, .at = 0, .from = 0, .to = 200 };
    _ = try clip.curves.getPtr(.volume).set(a, 150, 0);
    _ = try clip.curves.getPtr(.volume).set(a, 50, 1);
    try track.clips.append(a, clip);
    try std.testing.expect(try track.split(a, 0, 100));
    try std.testing.expect(track.setClipSpeed(1, 2));
    // The second half shows source frame 150 at timeline frame 100 + 25.
    const second = track.clips.items[1];
    try std.testing.expectEqual(@as(i64, 150), second.sourceAt(125));
    try std.testing.expectEqual(@as(f32, 0), second.value(.volume, 150));
    try std.testing.expectEqual(@as(f32, 0.5), track.clips.items[0].value(.volume, 100));
}

test "the timeline writes as a Luau table literal" {
    const a = std.testing.allocator;
    var timeline = Timeline{};
    defer timeline.deinit(a);
    var video = Track{ .kind = .video, .height = 80 };
    try video.clips.append(a, .{ .media = 0, .at = 24, .from = 0, .to = 48, .speed = 1.5 });
    try timeline.tracks.append(a, video);
    try timeline.tracks.append(a, .{ .kind = .audio });
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try write(&out.writer, timeline, &.{"intro"}, &.{}, rate24, 1);
    try std.testing.expectEqualStrings(
        "{\n" ++
            "\t\tvideo = {\n" ++
            "\t\t\t{ height = 80, clips = {\n" ++
            "\t\t\t\t{ media = \"intro\", at = \"00:00:01:00\", from = \"00:00:00:00\", to = \"00:00:02:00\", speed = 1.5 },\n" ++
            "\t\t\t} },\n" ++
            "\t\t},\n" ++
            "\t\taudio = {\n" ++
            "\t\t\t{ clips = {} },\n" ++
            "\t\t},\n" ++
            "\t}",
        out.written(),
    );
}
