//! Panels moved out of the main window, each into a window of its own.
//!
//! Every window shares one coordinate space: the main window starts at 0, and
//! each panel's window starts far to the right, at its own `origin`. Rectangles
//! stay unique across windows, so hit tests work wherever a panel is, and
//! events and drawing only shift by their window's origin.
const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const s = backend.c;
const layout = @import("layout.zig");
const Region = layout.Region;
const Rect = ui.Rect;

/// How far apart windows' coordinates are, wider than any window.
pub const span: i32 = 1 << 15;
/// The main window, then one place for each panel's own window.
pub const count = 1 + std.enums.values(Region).len;

pub const Window = struct {
    surface: backend.Surface,
    id: s.SDL_WindowID,
    /// Logical size, updated as it's drawn.
    width: i32,
    height: i32,
};

/// Which window something is in: null for the main one.
pub const Place = ?Region;

/// A window's index among `count`, for anything kept once per window.
pub fn index(place: Place) usize {
    return if (place) |region| 1 + @as(usize, @backingInt(region)) else 0;
}

/// Where a panel's window starts in the shared coordinates.
pub fn origin(region: Region) i32 {
    return (1 + @as(i32, @backingInt(region))) * span;
}

/// The window whose coordinates include `x`.
pub fn placeOf(x: i32) Place {
    if (x < span) return null;
    const i: usize = @intCast(@divFloor(x, span) - 1);
    const regions = std.enums.values(Region);
    return if (i < regions.len) regions[i] else null;
}

pub const Windows = struct {
    open: std.EnumArray(Region, ?Window) = .initFill(null),

    pub fn has(self: *const Windows, region: Region) bool {
        return self.open.get(region) != null;
    }

    pub fn any(self: *const Windows) bool {
        for (std.enums.values(Region)) |region| if (self.has(region)) return true;
        return false;
    }

    /// The panel's whole window, in shared coordinates.
    pub fn bounds(self: *const Windows, region: Region) Rect {
        const w = self.open.get(region) orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        return .{ .x = origin(region), .y = 0, .w = w.width, .h = w.height };
    }

    /// Where the panel is drawn in its window, in shared coordinates.
    pub fn panelRect(self: *const Windows, region: Region) Rect {
        const r = self.bounds(region);
        return .{ .x = r.x + layout.gap, .y = layout.gap, .w = @max(0, r.w - 2 * layout.gap), .h = @max(0, r.h - 2 * layout.gap) };
    }

    pub fn byId(self: *const Windows, id: s.SDL_WindowID) ?Region {
        for (std.enums.values(Region)) |region| if (self.open.get(region)) |w| if (w.id == id) return region;
        return null;
    }

    /// Opens `region` in a window `width` × `height` at (x, y) on screen.
    pub fn openAt(self: *Windows, region: Region, x: i32, y: i32, width: i32, height: i32) bool {
        if (self.has(region)) return true;
        const surface = backend.Surface.init(.{
            .title = region.title(),
            .width = width,
            .height = height,
            .min_width = layout.window_min[0],
            .min_height = layout.window_min[1],
            .font_path = s.SDL_getenv("CUTL1NE_FONT"),
        }) catch return false;
        _ = s.SDL_SetWindowPosition(surface.window, x, y);
        self.open.set(region, .{ .surface = surface, .id = s.SDL_GetWindowID(surface.window), .width = width, .height = height });
        return true;
    }

    pub fn close(self: *Windows, region: Region) void {
        const w = self.open.get(region) orelse return;
        w.surface.deinit();
        self.open.set(region, null);
    }

    pub fn deinit(self: *Windows) void {
        for (std.enums.values(Region)) |region| self.close(region);
    }

    /// The window under (x, y) on screen, and the point within it, in the
    /// window's own units. `main` is the main window.
    pub fn atScreen(self: *const Windows, main: *s.SDL_Window, x: f32, y: f32) ?struct { place: Place, window: *s.SDL_Window, x: f32, y: f32 } {
        for (std.enums.values(Region)) |region| if (self.open.get(region)) |w| {
            if (local(w.surface.window, x, y)) |p| return .{ .place = region, .window = w.surface.window, .x = p[0], .y = p[1] };
        };
        if (local(main, x, y)) |p| return .{ .place = null, .window = main, .x = p[0], .y = p[1] };
        return null;
    }
};

/// (x, y) on screen within `window`, or null when it's outside.
fn local(window: *s.SDL_Window, x: f32, y: f32) ?[2]f32 {
    var wx: c_int = 0;
    var wy: c_int = 0;
    var ww: c_int = 0;
    var wh: c_int = 0;
    _ = s.SDL_GetWindowPosition(window, &wx, &wy);
    _ = s.SDL_GetWindowSize(window, &ww, &wh);
    const p = [2]f32{ x - @as(f32, @floatFromInt(wx)), y - @as(f32, @floatFromInt(wy)) };
    const inside = p[0] >= 0 and p[1] >= 0 and p[0] < @as(f32, @floatFromInt(ww)) and p[1] < @as(f32, @floatFromInt(wh));
    return if (inside) p else null;
}

/// Where (x, y) in `window`, in its own units, is on screen.
pub fn toScreen(window: *s.SDL_Window, x: f32, y: f32) [2]f32 {
    var wx: c_int = 0;
    var wy: c_int = 0;
    _ = s.SDL_GetWindowPosition(window, &wx, &wy);
    return .{ @as(f32, @floatFromInt(wx)) + x, @as(f32, @floatFromInt(wy)) + y };
}

test "each window's coordinates are its own" {
    try std.testing.expectEqual(@as(Place, null), placeOf(0));
    try std.testing.expectEqual(@as(Place, null), placeOf(span - 1));
    for (std.enums.values(Region)) |region| {
        try std.testing.expectEqual(@as(Place, region), placeOf(origin(region)));
        try std.testing.expectEqual(@as(Place, region), placeOf(origin(region) + span - 1));
    }
    try std.testing.expectEqual(@as(usize, 0), index(null));
    try std.testing.expect(index(.lut) < count);
}
