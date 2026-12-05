//! The timeline panel: geometry, hit testing, and drawing. Video tracks stack
//! upward from V1, as later tracks cover earlier ones; audio tracks follow below.
const std = @import("std");
const ui = @import("chezui");
const model = @import("../timeline/model.zig");
const Rect = ui.Rect;

pub const header_height = 40;
pub const ruler_height = 26;
pub const head_width = 92;
/// Grab zone for trimming at each clip edge, and for resizing below each track.
pub const edge = 6;
pub const resize_zone = 5;
/// The height of a lane showing one clip property under an expanded track.
pub const property_height = 40;
const property_gap = 2;
/// The rows above the video tracks and below the audio tracks that hold the
/// buttons adding a track of each kind. A button is the size of a new
/// track's name box, with the same gap as between tracks.
pub const add_row = model.default_track_height + 4;

pub const View = struct {
    /// Pixels per frame.
    zoom: f64 = 4,
    /// The frame at the left edge of the lanes.
    scroll: f64 = 0,
    /// Vertical scroll of the track area, in pixels.
    vscroll: i32 = 0,

    pub fn lanes(r: Rect) Rect {
        return .{ .x = r.x + 8 + head_width + 4, .y = r.y + header_height, .w = r.w - 16 - head_width - 4, .h = r.h - header_height - 8 };
    }
    pub fn ruler(r: Rect) Rect {
        const l = lanes(r);
        return .{ .x = l.x, .y = l.y, .w = l.w, .h = ruler_height };
    }
    /// The area tracks scroll within.
    pub fn trackArea(r: Rect) Rect {
        return .{ .x = r.x + 8, .y = r.y + header_height + ruler_height + 4, .w = r.w - 16, .h = r.h - header_height - ruler_height - 12 };
    }

    pub fn xAt(self: View, r: Rect, frame: i64) i32 {
        return lanes(r).x + @as(i32, @intFromFloat(@round((@as(f64, @floatFromInt(frame)) - self.scroll) * self.zoom)));
    }
    pub fn frameAt(self: View, r: Rect, x: i32) i64 {
        return @max(0, @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(x - lanes(r).x)) / self.zoom + self.scroll))));
    }

    /// Track indexes in display order: V(n)…V1, then A1…A(n).
    pub fn order(timeline: model.Timeline) Order {
        return .{ .tracks = timeline.tracks.items, .video = timeline.tracks.items.len };
    }

    pub const Order = struct {
        tracks: []const model.Track,
        /// Video tracks go from the last down; this is one past the next to check.
        video: usize,
        /// Audio tracks then go from the first up.
        audio: usize = 0,

        pub fn next(self: *Order) ?usize {
            while (self.video > 0) {
                self.video -= 1;
                if (self.tracks[self.video].kind == .video) return self.video;
            }
            while (self.audio < self.tracks.len) {
                self.audio += 1;
                if (self.tracks[self.audio - 1].kind == .audio) return self.audio - 1;
            }
            return null;
        }
    };

    /// The track shown above `track`, or below it, if any.
    pub fn neighbor(timeline: model.Timeline, track: usize, up: bool) ?usize {
        var tracks = order(timeline);
        var previous: ?usize = null;
        while (tracks.next()) |i| {
            if (i == track) return if (up) previous else tracks.next();
            previous = i;
        }
        return null;
    }

    /// The row of a track's clips: header and lane share it. Property lanes, when
    /// the track is expanded, follow below it.
    pub fn row(self: View, r: Rect, timeline: model.Timeline, track: usize) Rect {
        const area = trackArea(r);
        var y = area.y - self.vscroll + add_row;
        var tracks = order(timeline);
        while (tracks.next()) |i| {
            const t = timeline.tracks.items[i];
            if (i == track) return .{ .x = area.x, .y = y, .w = area.w, .h = t.height };
            y += block(t) + 4;
        }
        return .{ .x = area.x, .y = y, .w = area.w, .h = 0 };
    }

    /// The button adding a video track, above the top one, or an audio track,
    /// below the bottom one.
    pub fn addRect(self: View, r: Rect, timeline: model.Timeline, kind: model.Kind) Rect {
        const area = trackArea(r);
        const top = area.y - self.vscroll;
        const y = if (kind == .video) top else top + contentHeight(timeline) - add_row + 4;
        return .{ .x = area.x, .y = y, .w = head_width, .h = model.default_track_height };
    }

    /// A track's whole height: its row, and its property lanes when expanded.
    pub fn block(track: model.Track) i32 {
        if (!track.expanded) return track.height;
        const lanes_shown: i32 = @intCast(model.Property.of(track.kind).len);
        return track.height + lanes_shown * (property_height + property_gap);
    }

    /// The lane for the `i`th of an expanded track's properties.
    pub fn propertyRow(self: View, r: Rect, timeline: model.Timeline, track: usize, i: usize) Rect {
        const main = self.row(r, timeline, track);
        return .{ .x = main.x, .y = main.y + main.h + property_gap + @as(i32, @intCast(i)) * (property_height + property_gap), .w = main.w, .h = property_height };
    }

    /// The button in a track's header that shows or hides its property lanes.
    pub fn expandRect(main: Rect) Rect {
        return .{ .x = main.x + head_width - 26, .y = main.y + 6, .w = 20, .h = 20 };
    }

    /// Where `value` of `property` sits in a lane: the bottom is the lowest value.
    pub fn curveY(lane: Rect, property: model.Property, value: f32) i32 {
        return @intFromFloat(@round(curveHeight(lane, property, value)));
    }

    /// `curveY` between pixels, for drawing smooth lines.
    pub fn curveHeight(lane: Rect, property: model.Property, value: f32) f32 {
        const range = property.range();
        const t = (value - range[0]) / (range[1] - range[0]);
        const inner: f32 = @floatFromInt(lane.h - 8);
        return @as(f32, @floatFromInt(lane.y + 4)) + (1 - t) * inner;
    }

    /// The value of `property` at height `y` in a lane, within its range.
    pub fn valueAt(lane: Rect, property: model.Property, y: i32) f32 {
        const range = property.range();
        const inner: f32 = @floatFromInt(@max(1, lane.h - 8));
        const t = 1 - @as(f32, @floatFromInt(y - lane.y - 4)) / inner;
        return std.math.clamp(range[0] + t * (range[1] - range[0]), range[0], range[1]);
    }

    /// Where a clip's source frame `frame` sits on the timeline, in pixels.
    pub fn pointX(self: View, r: Rect, track: model.Track, clip: model.Clip, frame: f64) i32 {
        const at = @as(f64, @floatFromInt(clip.at)) + (frame - @as(f64, @floatFromInt(clip.from))) / track.speed;
        return lanes(r).x + @as(i32, @intFromFloat(@round((at - self.scroll) * self.zoom)));
    }

    /// `pointX` between pixels, for drawing smooth lines.
    pub fn sourceX(self: View, r: Rect, track: model.Track, clip: model.Clip, frame: f64) f32 {
        const at = @as(f64, @floatFromInt(clip.at)) + (frame - @as(f64, @floatFromInt(clip.from))) / track.speed;
        return @floatCast(@as(f64, @floatFromInt(lanes(r).x)) + (at - self.scroll) * self.zoom);
    }

    /// The clip source frame at `x`, between frames, for drawing smooth lines.
    pub fn sourceFrameAt(self: View, r: Rect, track: model.Track, clip: model.Clip, x: f32) f64 {
        const at = @as(f64, x - @as(f32, @floatFromInt(lanes(r).x))) / self.zoom + self.scroll;
        return @as(f64, @floatFromInt(clip.from)) + (at - @as(f64, @floatFromInt(clip.at))) * track.speed;
    }

    /// The clip source frame under `x` on a track, for placing curve points.
    pub fn sourceAt(self: View, r: Rect, track: model.Track, clip: model.Clip, x: i32) i64 {
        const at = @as(f64, @floatFromInt(x - lanes(r).x)) / self.zoom + self.scroll;
        const source = @as(f64, @floatFromInt(clip.from)) + (at - @as(f64, @floatFromInt(clip.at))) * track.speed;
        return std.math.clamp(@as(i64, @intFromFloat(@round(source))), clip.from, clip.to - 1);
    }

    pub fn contentHeight(timeline: model.Timeline) i32 {
        var h: i32 = 2 * add_row;
        for (timeline.tracks.items) |track| h += block(track) + 4;
        return h;
    }

    /// The frames the view can reach: the timeline plus two seconds of room to
    /// add clips after its end, and at least ten seconds.
    pub fn extent(duration: i64, fps: i64) f64 {
        return @floatFromInt(@max(duration + 2 * fps, 10 * fps));
    }

    /// Keeps scrolling within the tracks and within `frames` (see `extent`).
    pub fn clamp(self: *View, r: Rect, timeline: model.Timeline, frames: f64) void {
        self.vscroll = std.math.clamp(self.vscroll, 0, @max(0, contentHeight(timeline) - trackArea(r).h));
        const width: f64 = @floatFromInt(@max(1, lanes(r).w));
        self.scroll = std.math.clamp(self.scroll, 0, @max(0, frames - width / self.zoom));
    }

    /// Pixels per frame at the closest zoom.
    const max_zoom = 40;

    pub fn clipRect(self: View, r: Rect, timeline: model.Timeline, track: usize, clip: usize) Rect {
        const t = timeline.tracks.items[track];
        const c = t.clips.items[clip];
        const lane = self.row(r, timeline, track);
        const x0 = self.xAt(r, c.at);
        const x1 = self.xAt(r, t.end(c));
        return .{ .x = x0, .y = lane.y + 2, .w = @max(2, x1 - x0), .h = lane.h - 4 };
    }

    pub const Part = enum { body, start, end };
    pub const Hit = union(enum) {
        ruler,
        head: usize,
        resize: usize,
        clip: struct { track: usize, clip: usize, part: Part },
        lane: struct { track: usize, frame: i64 },
        /// The button that shows or hides a track's property lanes.
        expand: usize,
        /// A property lane: the clip there, if any, and the point near the pointer.
        curve: struct { track: usize, property: model.Property, clip: ?usize },
    };

    pub fn hit(self: View, r: Rect, timeline: model.Timeline, x: i32, y: i32) ?Hit {
        if (ruler(r).contains(x, y)) return .ruler;
        const area = trackArea(r);
        if (!area.contains(x, y)) return null;
        var tracks = order(timeline);
        while (tracks.next()) |i| {
            const rr = self.row(r, timeline, i);
            const track = timeline.tracks.items[i];
            if (expandRect(rr).contains(x, y)) return .{ .expand = i };
            if (y >= rr.y + rr.h - resize_zone and y < rr.y + rr.h + 3 and x < lanes(r).x) return .{ .resize = i };
            if (track.expanded) for (model.Property.of(track.kind), 0..) |property, pi| {
                const lane = self.propertyRow(r, timeline, i, pi);
                if (!lane.contains(x, y)) continue;
                if (x < lanes(r).x) return .{ .head = i };
                const frame = self.frameAt(r, x);
                return .{ .curve = .{ .track = i, .property = property, .clip = track.clipAt(frame) } };
            };
            if (y < rr.y or y >= rr.y + rr.h) continue;
            if (x < lanes(r).x) return .{ .head = i };
            for (track.clips.items, 0..) |_, ci| {
                const cr = self.clipRect(r, timeline, i, ci);
                if (x < cr.x - 2 or x >= cr.x + cr.w + 2) continue;
                // Narrow clips keep a body to grab between their edges.
                const grip = @min(edge, @divTrunc(cr.w, 3));
                const part: Part = if (x < cr.x + grip) .start else if (x >= cr.x + cr.w - grip) .end else .body;
                return .{ .clip = .{ .track = i, .clip = ci, .part = part } };
            }
            return .{ .lane = .{ .track = i, .frame = self.frameAt(r, x) } };
        }
        return null;
    }

    /// Zooms by `factor`, keeping the frame under `x` in place.
    /// Zooms by `factor`, keeping the frame under `x` in place where the bounds
    /// allow. Zooming out stops once all of `frames` fits in the lanes.
    pub fn zoomAt(self: *View, r: Rect, timeline: model.Timeline, frames: f64, x: i32, factor: f64) void {
        const anchor = @as(f64, @floatFromInt(x - lanes(r).x)) / self.zoom + self.scroll;
        const fit = @as(f64, @floatFromInt(@max(1, lanes(r).w))) / frames;
        // A view already wider than the timeline stays put rather than jumping in.
        const closest_out = @min(fit, self.zoom, max_zoom);
        self.zoom = std.math.clamp(self.zoom * factor, closest_out, max_zoom);
        self.scroll = anchor - @as(f64, @floatFromInt(x - lanes(r).x)) / self.zoom;
        self.clamp(r, timeline, frames);
    }

    /// Scrolls just enough to keep `frame` inside the lanes.
    pub fn follow(self: *View, r: Rect, frame: i64) void {
        const visible = @as(f64, @floatFromInt(lanes(r).w)) / self.zoom;
        const f: f64 = @floatFromInt(frame);
        if (f < self.scroll) self.scroll = f;
        if (f > self.scroll + visible * 0.9) self.scroll = f - visible * 0.9;
    }

    /// A ruler step in frames that keeps labels about 80 px apart.
    pub fn rulerStep(self: View, rate: model.Rate) i64 {
        const fps: i64 = rate.nominal();
        const steps = [_]i64{ 1, 2, 5, 10, fps, fps * 2, fps * 5, fps * 10, fps * 30, fps * 60, fps * 300, fps * 600 };
        for (steps) |step| if (@as(f64, @floatFromInt(step)) * self.zoom >= 80) return step;
        return fps * 1800;
    }
};

/// The name the next track of `kind` will get, such as "V3".
pub fn nextTrackLabel(buffer: []u8, timeline: model.Timeline, kind: model.Kind) [:0]const u8 {
    var n: usize = 1;
    for (timeline.tracks.items) |t| n += @intFromBool(t.kind == kind);
    return std.fmt.bufPrintSentinel(buffer, "{s}{d}", .{ if (kind == .video) "V" else "A", n }, 0) catch "?";
}

pub fn trackLabel(buffer: []u8, timeline: model.Timeline, track: usize) [:0]const u8 {
    const kind = timeline.tracks.items[track].kind;
    var n: usize = 0;
    for (timeline.tracks.items[0 .. track + 1]) |t| n += @intFromBool(t.kind == kind);
    return std.fmt.bufPrintSentinel(buffer, "{s}{d}", .{ if (kind == .video) "V" else "A", n }, 0) catch "?";
}

fn timelineOf(a: std.mem.Allocator) !model.Timeline {
    var t = model.Timeline{};
    var v1 = model.Track{ .kind = .video };
    try v1.clips.append(a, .{ .media = 0, .at = 10, .from = 0, .to = 50 });
    try t.tracks.append(a, v1);
    try t.tracks.append(a, .{ .kind = .video, .height = 80 });
    try t.tracks.append(a, .{ .kind = .audio });
    return t;
}

test "tracks stack video upward and audio below, and hits find clips and edges" {
    const a = std.testing.allocator;
    var t = try timelineOf(a);
    defer t.deinit(a);
    var tracks = View.order(t);
    for ([_]usize{ 1, 0, 2 }) |expected| try std.testing.expectEqual(expected, tracks.next().?);
    try std.testing.expectEqual(@as(?usize, null), tracks.next());
    try std.testing.expectEqual(@as(?usize, 1), View.neighbor(t, 0, true));
    try std.testing.expectEqual(@as(?usize, 2), View.neighbor(t, 0, false));
    try std.testing.expectEqual(@as(?usize, null), View.neighbor(t, 1, true));
    const r = Rect{ .x = 0, .y = 0, .w = 800, .h = 400 };
    const view = View{};
    const v2 = view.row(r, t, 1);
    const v1 = view.row(r, t, 0);
    try std.testing.expect(v2.y < v1.y and v2.h == 80 and v1.y == v2.y + 84);
    // The buttons adding tracks sit above the top video track and below the bottom audio track.
    const a1 = view.row(r, t, 2);
    const add_video = view.addRect(r, t, .video);
    const add_audio = view.addRect(r, t, .audio);
    try std.testing.expect(add_video.y + add_video.h < v2.y);
    try std.testing.expect(add_audio.y > a1.y + a1.h and add_audio.y + add_audio.h <= View.trackArea(r).y + View.contentHeight(t));
    const clip = view.clipRect(r, t, 0, 0);
    try std.testing.expectEqual(@as(i32, 200), clip.w);
    const mid = v1.y + 20;
    try std.testing.expectEqual(View.Hit{ .clip = .{ .track = 0, .clip = 0, .part = .start } }, view.hit(r, t, clip.x + 1, mid).?);
    try std.testing.expectEqual(View.Hit{ .clip = .{ .track = 0, .clip = 0, .part = .body } }, view.hit(r, t, clip.x + 80, mid).?);
    try std.testing.expectEqual(View.Hit{ .clip = .{ .track = 0, .clip = 0, .part = .end } }, view.hit(r, t, clip.x + clip.w - 2, mid).?);
    try std.testing.expectEqual(View.Hit{ .head = 0 }, view.hit(r, t, 20, mid).?);
    try std.testing.expectEqual(View.Hit{ .resize = 0 }, view.hit(r, t, 20, v1.y + v1.h - 2).?);
    try std.testing.expectEqual(View.Hit.ruler, view.hit(r, t, 300, View.ruler(r).y + 5).?);
    const lane = view.hit(r, t, clip.x + clip.w + 40, mid).?;
    try std.testing.expectEqual(@as(i64, 70), lane.lane.frame);
    var label: [8]u8 = undefined;
    try std.testing.expectEqualStrings("A1", trackLabel(&label, t, 2));
    try std.testing.expectEqualStrings("V3", nextTrackLabel(&label, t, .video));
    try std.testing.expectEqualStrings("A2", nextTrackLabel(&label, t, .audio));
}

test "zooming keeps the frame under the pointer in place" {
    const r = Rect{ .x = 0, .y = 0, .w = 800, .h = 400 };
    const t = model.Timeline{};
    var view = View{ .zoom = 4, .scroll = 100 };
    const x = View.lanes(r).x + 200;
    const before = view.frameAt(r, x);
    view.zoomAt(r, t, 2000, x, 2);
    try std.testing.expectEqual(before, view.frameAt(r, x));
    try std.testing.expectEqual(@as(i64, 10), view.rulerStep(.{ .num = 24, .den = 1 }));
    view.zoom = 2;
    try std.testing.expectEqual(@as(i64, 48), view.rulerStep(.{ .num = 24, .den = 1 }));
}

test "the view stays within the timeline" {
    const r = Rect{ .x = 0, .y = 0, .w = 800, .h = 400 };
    const t = model.Timeline{};
    const width: f64 = @floatFromInt(View.lanes(r).w);
    // A 24-second timeline at 24 fps, with two seconds of room after it.
    const frames = View.extent(576, 24);
    try std.testing.expectEqual(@as(f64, 624), frames);
    var view = View{};
    for (0..40) |_| view.zoomAt(r, t, frames, View.lanes(r).x + 300, 0.5);
    try std.testing.expectEqual(width / frames, view.zoom);
    try std.testing.expectEqual(@as(f64, 0), view.scroll);
    for (0..40) |_| view.zoomAt(r, t, frames, View.lanes(r).x, 2);
    try std.testing.expectEqual(@as(f64, 40), view.zoom);
    view.scroll = 10_000;
    view.clamp(r, t, frames);
    try std.testing.expectEqual(frames - width / 40, view.scroll);
    try std.testing.expectEqual(@as(f64, 240), View.extent(0, 24));
    // A view already showing more than the timeline doesn't jump in when zooming out.
    view = View{ .zoom = 0.5 };
    view.zoomAt(r, t, frames, View.lanes(r).x, 0.8);
    try std.testing.expectEqual(@as(f64, 0.5), view.zoom);
}
