//! Pointer cursors: a bracket with arrows for trimming a clip's start or end,
//! the system's resize and move cursors for tracks and panels, its hand for
//! buttons, and its I-beam for text fields.
const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const s = backend.c;

/// What the pointer is over or dragging.
pub const Shape = enum { default, trim_start, trim_end, rows, columns, diagonal_down, diagonal_up, move, pointer, text };

/// "]" with arrows both ways: trims a clip's end. Flipped, it trims a start.
const trim_end = ui.CursorShape{
    .width = 28,
    .height = 24,
    .hot_x = 14,
    .hot_y = 12,
    .parts = &.{
        .{ .rect = .{ .x = 13, .y = 3, .w = 2, .h = 18 } },
        .{ .rect = .{ .x = 10, .y = 3, .w = 3, .h = 2 } },
        .{ .rect = .{ .x = 10, .y = 19, .w = 3, .h = 2 } },
        .{ .rect = .{ .x = 6, .y = 11, .w = 5, .h = 2 } },
        .{ .triangle = .{ .{ 6.5, 7.5 }, .{ 2, 12 }, .{ 6.5, 16.5 } } },
        .{ .rect = .{ .x = 17, .y = 11, .w = 5, .h = 2 } },
        .{ .triangle = .{ .{ 21.5, 7.5 }, .{ 26, 12 }, .{ 21.5, 16.5 } } },
    },
};

pub const Cursors = struct {
    /// One cursor per shape; null shows the default.
    cursors: [std.enums.values(Shape).len]?*s.SDL_Cursor,
    shown: ?*s.SDL_Cursor = null,

    pub fn init() Cursors {
        var result = Cursors{ .cursors = @splat(null) };
        result.cursors[@backingInt(Shape.trim_start)] = backend.cursor(trim_end.flipped()) catch null;
        result.cursors[@backingInt(Shape.trim_end)] = backend.cursor(trim_end) catch null;
        result.cursors[@backingInt(Shape.rows)] = s.SDL_CreateSystemCursor(s.SDL_SYSTEM_CURSOR_NS_RESIZE);
        result.cursors[@backingInt(Shape.columns)] = s.SDL_CreateSystemCursor(s.SDL_SYSTEM_CURSOR_EW_RESIZE);
        result.cursors[@backingInt(Shape.diagonal_down)] = s.SDL_CreateSystemCursor(s.SDL_SYSTEM_CURSOR_NWSE_RESIZE);
        result.cursors[@backingInt(Shape.diagonal_up)] = s.SDL_CreateSystemCursor(s.SDL_SYSTEM_CURSOR_NESW_RESIZE);
        result.cursors[@backingInt(Shape.move)] = s.SDL_CreateSystemCursor(s.SDL_SYSTEM_CURSOR_MOVE);
        result.cursors[@backingInt(Shape.pointer)] = s.SDL_CreateSystemCursor(s.SDL_SYSTEM_CURSOR_POINTER);
        result.cursors[@backingInt(Shape.text)] = s.SDL_CreateSystemCursor(s.SDL_SYSTEM_CURSOR_TEXT);
        return result;
    }

    pub fn deinit(self: Cursors) void {
        for (self.cursors) |cursor| if (cursor) |c| s.SDL_DestroyCursor(c);
    }

    pub fn show(self: *Cursors, shape: Shape) void {
        const cursor = self.cursors[@backingInt(shape)] orelse s.SDL_GetDefaultCursor();
        if (cursor == self.shown) return;
        if (s.SDL_SetCursor(cursor)) self.shown = cursor;
    }
};
