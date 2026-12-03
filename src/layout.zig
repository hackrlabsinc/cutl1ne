//! Window layout and keyboard regions for the editor. Pure geometry, no SDL.
const std = @import("std");
const Rect = @import("chezui").Rect;

/// The editor's panels, in keyboard order.
pub const Region = enum {
    media,
    viewer,
    inspector,
    timeline,

    pub fn title(self: Region) [:0]const u8 {
        return switch (self) {
            .media => "Media",
            .viewer => "Viewer",
            .inspector => "Inspector",
            .timeline => "Timeline",
        };
    }

    /// Tab moves forward through the panels and wraps; Shift+Tab moves back.
    pub fn next(self: Region, backward: bool) Region {
        const count = std.enums.values(Region).len;
        const i: usize = @backingInt(self);
        return @fromBackingInt(@intCast(if (backward) (i + count - 1) % count else (i + 1) % count));
    }
};

pub const header_height = 48;
pub const gap = 8;
pub const min_width = 960;
pub const min_height = 600;
/// Header, ruler and four 40 px track rows, plus bottom padding.
pub const timeline_min_height = 40 + 28 + 4 * 40 + 8;

pub const Layout = struct {
    header: Rect,
    media: Rect,
    viewer: Rect,
    inspector: Rect,
    timeline: Rect,

    pub fn of(width: i32, height: i32) Layout {
        const w = @max(width, min_width);
        const h = @max(height, min_height);
        // The timeline takes about a third of the window, and always fits four tracks.
        const timeline_h = std.math.clamp(@divTrunc(h * 34, 100), timeline_min_height, 340);
        const top = header_height;
        const middle_h = h - top - timeline_h - 2 * gap;
        const side_w = std.math.clamp(@divTrunc(w * 22, 100), 240, 300);
        const media = Rect{ .x = gap, .y = top, .w = side_w, .h = middle_h };
        const inspector = Rect{ .x = w - gap - side_w, .y = top, .w = side_w, .h = middle_h };
        return .{
            .header = .{ .x = 0, .y = 0, .w = w, .h = header_height },
            .media = media,
            .inspector = inspector,
            .viewer = .{ .x = media.x + media.w + gap, .y = top, .w = inspector.x - gap - (media.x + media.w + gap), .h = middle_h },
            .timeline = .{ .x = gap, .y = top + middle_h + gap, .w = w - 2 * gap, .h = timeline_h },
        };
    }

    pub fn rect(self: Layout, region: Region) Rect {
        return switch (region) {
            .media => self.media,
            .viewer => self.viewer,
            .inspector => self.inspector,
            .timeline => self.timeline,
        };
    }

    pub fn regionAt(self: Layout, x: i32, y: i32) ?Region {
        for (std.enums.values(Region)) |region| if (self.rect(region).contains(x, y)) return region;
        return null;
    }
};

/// The largest 16:9 frame that fits `area`, centered.
pub fn fitFrame(area: Rect) Rect {
    const by_width = @divTrunc(area.w * 9, 16);
    const w = if (by_width <= area.h) area.w else @divTrunc(area.h * 16, 9);
    const h = @divTrunc(w * 9, 16);
    return .{ .x = area.x + @divTrunc(area.w - w, 2), .y = area.y + @divTrunc(area.h - h, 2), .w = w, .h = h };
}

/// The largest rectangle with the given aspect ratio that fits `area`, centered.
pub fn fitInside(area: Rect, width: i32, height: i32) Rect {
    if (width <= 0 or height <= 0) return area;
    var w = area.w;
    var h = @divTrunc(area.w * height, width);
    if (h > area.h) {
        h = area.h;
        w = @divTrunc(area.h * width, height);
    }
    return .{ .x = area.x + @divTrunc(area.w - w, 2), .y = area.y + @divTrunc(area.h - h, 2), .w = w, .h = h };
}

/// Formats frames as SMPTE timecode, HH:MM:SS:FF.
pub fn timecode(buffer: []u8, frame: u64, fps: u32) [:0]const u8 {
    const seconds = frame / fps;
    return std.fmt.bufPrintSentinel(buffer, "{d:0>2}:{d:0>2}:{d:0>2}:{d:0>2}", .{ seconds / 3600, seconds / 60 % 60, seconds % 60, frame % fps }, 0) catch unreachable;
}

fn disjoint(a: Rect, b: Rect) bool {
    return a.x + a.w <= b.x or b.x + b.w <= a.x or a.y + a.h <= b.y or b.y + b.h <= a.y;
}

test "panels tile the window without overlapping at the minimum and a large size" {
    for ([_][2]i32{ .{ min_width, min_height }, .{ 2560, 1440 }, .{ 400, 300 } }) |size| {
        const l = Layout.of(size[0], size[1]);
        const regions = std.enums.values(Region);
        for (regions, 0..) |a, i| {
            const r = l.rect(a);
            try std.testing.expect(r.w > 0 and r.h > 0);
            try std.testing.expect(r.x >= 0 and r.y >= header_height and r.x + r.w <= @max(size[0], min_width) and r.y + r.h <= @max(size[1], min_height));
            for (regions[i + 1 ..]) |b| try std.testing.expect(disjoint(r, l.rect(b)));
        }
        try std.testing.expect(l.viewer.w >= 300);
        try std.testing.expect(l.timeline.h >= timeline_min_height);
    }
}

test "Tab order wraps both ways and points resolve to panels" {
    try std.testing.expectEqual(Region.viewer, Region.media.next(false));
    try std.testing.expectEqual(Region.media, Region.timeline.next(false));
    try std.testing.expectEqual(Region.timeline, Region.media.next(true));
    const l = Layout.of(1280, 800);
    try std.testing.expectEqual(Region.inspector, l.regionAt(l.inspector.x + 1, l.inspector.y + 1).?);
    try std.testing.expect(l.regionAt(l.media.x + l.media.w + 1, l.media.y) == null);
}

test "frames fit 16:9 and timecode counts frames" {
    const f = fitFrame(.{ .x = 0, .y = 0, .w = 400, .h = 400 });
    try std.testing.expectEqual(@as(i32, 225), f.h);
    try std.testing.expectEqual(@as(i32, 87), f.y);
    const portrait = fitInside(.{ .x = 0, .y = 0, .w = 160, .h = 90 }, 1080, 1920);
    try std.testing.expect(portrait.h == 90 and portrait.w == 50 and portrait.x == 55);
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("01:01:01:05", timecode(&buffer, (3661 * 24) + 5, 24));
}
