//! Window layout and keyboard regions for the editor. Pure geometry, no SDL.
const std = @import("std");
const ui = @import("chezui");
const Rect = ui.Rect;

/// The editor's panels, in keyboard order.
pub const Region = enum {
    media,
    viewer,
    inspector,
    timeline,
    /// Building LUTs; hidden until it's opened.
    lut,

    pub fn title(self: Region) [:0]const u8 {
        return switch (self) {
            .media => "Media",
            .viewer => "Viewer",
            .inspector => "Inspector",
            .timeline => "Timeline",
            .lut => "LUT creator",
        };
    }

    /// Where the panel goes when shown again without its old neighbors: as the
    /// standard layout has it, given which panels are `shown`. Media, Viewer, and
    /// Inspector run in that order along the top, above the Timeline.
    pub fn home(self: Region, shown: std.EnumArray(Region, bool)) ui.Dock.Drop {
        // The LUT creator goes beside the Inspector, or else at the right.
        if (self == .lut) return if (shown.get(.inspector)) .{ .target = panel(.inspector), .side = .left } else .{ .target = null, .side = .right };
        const top = [_]Region{ .media, .viewer, .inspector };
        const at = std.mem.indexOfScalar(Region, &top, self) orelse return .{ .target = null, .side = .bottom };
        // Beside the nearest shown panel along the top, before the one after it
        // or after the one before it.
        for (1..top.len) |distance| {
            if (at + distance < top.len and shown.get(top[at + distance])) return .{ .target = panel(top[at + distance]), .side = .left };
            if (at >= distance and shown.get(top[at - distance])) return .{ .target = panel(top[at - distance]), .side = .right };
        }
        if (shown.get(.timeline)) return .{ .target = panel(.timeline), .side = .top };
        return .{ .target = null, .side = .right };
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
/// The smallest a panel's own window gets.
pub const window_min = [2]i32{ 320, 240 };
pub const min_width = 960;
pub const min_height = 600;
/// Header, ruler and four 40 px track rows, plus bottom padding.
pub const timeline_min_height = 40 + 28 + 4 * 40 + 8;

/// The starting arrangement: Media, Viewer, and Inspector side by side above the
/// Timeline, sized as the editor's fixed layout was at its default 1280 × 800.
/// Panels are numbered as `Region` orders them.
pub const default_dock = "c0.630(r0.224(0,r0.709(1,2)),3)";

/// Built-in arrangements people can switch to, before any of their own.
pub const Preset = struct { name: [:0]const u8, dock: []const u8 };
pub const presets = [_]Preset{
    .{ .name = "Standard", .dock = default_dock },
    // Media over the Inspector at the left, leaving the viewer most of the width.
    .{ .name = "Large viewer", .dock = "c0.700(r0.200(c0.500(0,2),1),3)" },
    .{ .name = "Tall timeline", .dock = "c0.480(r0.224(0,r0.709(1,2)),3)" },
    // The viewer over the timeline, with Media over the Inspector at the right.
    .{ .name = "Review", .dock = "r0.760(c0.620(1,3),c0.500(0,2))" },
};

/// The dock text of a built-in layout named `name`, if there is one.
pub fn preset(name: []const u8) ?[]const u8 {
    for (presets) |p| if (std.mem.eql(u8, p.name, name)) return p.dock;
    return null;
}

/// A dock in the default arrangement, or in `saved` when it holds a valid one,
/// with each panel's minimum size.
pub fn dock(saved: ?[]const u8) ui.Dock {
    const panels = std.enums.values(Region).len;
    var result = (if (saved) |text| ui.Dock.parse(std.mem.trim(u8, text, " \r\n"), panels) catch null else null) orelse
        (ui.Dock.parse(default_dock, panels) catch unreachable);
    result.gap = gap;
    result.min[@backingInt(Region.media)] = .{ 200, 160 };
    result.min[@backingInt(Region.viewer)] = .{ 320, 200 };
    result.min[@backingInt(Region.inspector)] = .{ 220, 160 };
    result.min[@backingInt(Region.timeline)] = .{ 400, timeline_min_height };
    result.min[@backingInt(Region.lut)] = .{ 260, 240 };
    return result;
}

pub fn panel(region: Region) ui.Dock.Panel {
    return @backingInt(region);
}

/// Where the panels go: the window below the header, inside its margin.
pub fn dockArea(width: i32, height: i32) Rect {
    const w = @max(width, min_width);
    const h = @max(height, min_height);
    return .{ .x = gap, .y = header_height, .w = w - 2 * gap, .h = h - header_height - gap };
}

/// The part of a panel that picks it up to move it: its title, and the grip that
/// slides in beside it.
pub fn titleRect(r: Rect) Rect {
    // Narrow enough to stay clear of buttons at the right of a panel's header.
    return .{ .x = r.x, .y = r.y, .w = @min(@max(0, r.w - 100), 100), .h = 36 };
}

/// A panel's title row, which shows its grip and its Hide button while pointed at.
pub fn titleRow(r: Rect) Rect {
    return .{ .x = r.x, .y = r.y, .w = r.w, .h = 36 };
}

pub const Layout = struct {
    header: Rect,
    media: Rect,
    viewer: Rect,
    inspector: Rect,
    timeline: Rect,
    lut: Rect,

    /// Panels where `panels` draws them, including partway through a move.
    pub fn of(width: i32, height: i32, panels: *const ui.Dock) Layout {
        const frames = panels.frames(dockArea(width, height));
        return .{
            .header = .{ .x = 0, .y = 0, .w = @max(width, min_width), .h = header_height },
            .media = frames[panel(.media)],
            .viewer = frames[panel(.viewer)],
            .inspector = frames[panel(.inspector)],
            .timeline = frames[panel(.timeline)],
            .lut = frames[panel(.lut)],
        };
    }

    pub fn set(self: *Layout, region: Region, r: Rect) void {
        switch (region) {
            .media => self.media = r,
            .viewer => self.viewer = r,
            .inspector => self.inspector = r,
            .timeline => self.timeline = r,
            .lut => self.lut = r,
        }
    }

    pub fn rect(self: Layout, region: Region) Rect {
        return switch (region) {
            .media => self.media,
            .viewer => self.viewer,
            .inspector => self.inspector,
            .timeline => self.timeline,
            .lut => self.lut,
        };
    }

    /// Hidden panels have empty rectangles, so nothing lands in them.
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
    const panels = dock(null);
    for ([_][2]i32{ .{ min_width, min_height }, .{ 2560, 1440 }, .{ 400, 300 } }) |size| {
        const l = Layout.of(size[0], size[1], &panels);
        const regions = std.enums.values(Region);
        for (regions, 0..) |a, i| {
            // The LUT creator starts hidden.
            if (!panels.shown(panel(a))) continue;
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
    try std.testing.expectEqual(Region.lut, Region.timeline.next(false));
    try std.testing.expectEqual(Region.media, Region.lut.next(false));
    try std.testing.expectEqual(Region.lut, Region.media.next(true));
    const panels = dock(null);
    const l = Layout.of(1280, 800, &panels);
    try std.testing.expectEqual(Region.inspector, l.regionAt(l.inspector.x + 1, l.inspector.y + 1).?);
    try std.testing.expect(l.regionAt(l.media.x + l.media.w + 1, l.media.y) == null);
}

test "the default arrangement matches the earlier fixed layout at 1280 × 800" {
    const panels = dock(null);
    const l = Layout.of(1280, 800, &panels);
    try std.testing.expectEqual(Rect{ .x = 8, .y = 48, .w = 281, .h = 464 }, l.media);
    try std.testing.expectEqual(Rect{ .x = 297, .y = 48, .w = 686, .h = 464 }, l.viewer);
    try std.testing.expectEqual(Rect{ .x = 991, .y = 48, .w = 281, .h = 464 }, l.inspector);
    try std.testing.expectEqual(Rect{ .x = 8, .y = 520, .w = 1264, .h = 272 }, l.timeline);
}

test "a saved arrangement is used when it's valid, and may leave panels hidden" {
    var buffer: [64]u8 = undefined;
    const saved = dock("r0.300(3,c0.500(r0.500(0,2),1))\n");
    try std.testing.expectEqualStrings("r0.300(3,c0.500(r0.500(0,2),1))", try saved.format(&buffer));
    try std.testing.expectEqual(@as(i32, timeline_min_height), saved.min[panel(.timeline)][1]);
    const partial = dock("r0.5(0,1)");
    try std.testing.expect(partial.shown(panel(.viewer)) and !partial.shown(panel(.timeline)));
    for ([_][]const u8{ "r0.5(0,0)", "garbage" }) |bad| {
        try std.testing.expectEqualStrings(default_dock, try dock(bad).format(&buffer));
    }
}

test "panels shown without their old neighbors go where the standard layout has them" {
    var shown = std.EnumArray(Region, bool).initFill(true);
    try std.testing.expectEqual(ui.Dock.Drop{ .target = panel(.viewer), .side = .left }, Region.media.home(shown));
    try std.testing.expectEqual(ui.Dock.Drop{ .target = panel(.viewer), .side = .right }, Region.inspector.home(shown));
    try std.testing.expectEqual(ui.Dock.Drop{ .target = null, .side = .bottom }, Region.timeline.home(shown));
    shown.set(.inspector, false);
    try std.testing.expectEqual(ui.Dock.Drop{ .target = panel(.media), .side = .right }, Region.viewer.home(shown));
    shown.set(.media, false);
    try std.testing.expectEqual(ui.Dock.Drop{ .target = panel(.timeline), .side = .top }, Region.viewer.home(shown));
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

test "built-in layouts hold every panel once" {
    for (presets) |p| {
        const parsed = try ui.Dock.parse(p.dock, std.enums.values(Region).len);
        var buffer: [256]u8 = undefined;
        try std.testing.expectEqualStrings(p.dock, try parsed.format(&buffer));
    }
}
