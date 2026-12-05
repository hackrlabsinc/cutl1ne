//! Pointer cursors for the timeline's edges: a bracket with arrows for trimming
//! a clip's start or end, and the system's vertical resize cursor for tracks.
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const s = backend.c;
const Edge = @import("../app.zig").Edge;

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
    trim_start: ?*s.SDL_Cursor,
    trim_end: ?*s.SDL_Cursor,
    resize: ?*s.SDL_Cursor,
    shown: ?*s.SDL_Cursor = null,

    pub fn init() Cursors {
        return .{
            .trim_start = backend.cursor(trim_end.flipped()) catch null,
            .trim_end = backend.cursor(trim_end) catch null,
            .resize = s.SDL_CreateSystemCursor(s.SDL_SYSTEM_CURSOR_NS_RESIZE),
        };
    }

    pub fn deinit(self: Cursors) void {
        for ([_]?*s.SDL_Cursor{ self.trim_start, self.trim_end, self.resize }) |cursor| {
            if (cursor) |c| s.SDL_DestroyCursor(c);
        }
    }

    /// Shows the cursor for `edge`, or the default one.
    pub fn show(self: *Cursors, edge: ?Edge) void {
        const wanted = if (edge) |e| switch (e) {
            .trim => |t| if (t.start) self.trim_start else self.trim_end,
            .resize => self.resize,
        } else null;
        const cursor = wanted orelse s.SDL_GetDefaultCursor();
        if (cursor == self.shown) return;
        if (s.SDL_SetCursor(cursor)) self.shown = cursor;
    }
};
