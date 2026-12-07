//! Editing pictures in the viewer: pressing a clip's picture selects it,
//! dragging it moves it, its corner handles scale it, and the handle above it
//! turns it. Changes go through the clip's properties, so they follow the same
//! rules as the Inspector's sliders: the whole clip changes, or with points on
//! a property's curve, a point at the playhead.
const std = @import("std");
const ui = @import("chezui");
const app_mod = @import("../app.zig");
const layout = @import("../layout.zig");
const model = @import("../timeline/model.zig");
const Placement = @import("../render/place.zig").Placement;
const project = @import("../project/project.zig");
const App = app_mod.App;
const Rect = ui.Rect;

/// How close, in screen pixels, the pointer must be to a handle to take it.
const reach = 9;
/// How far above a picture its turning handle sits, in screen pixels.
const turn_gap = 26;
/// How close, in screen pixels, a moved picture's center snaps to the frame's.
const snap_reach = 6;

pub const ClipRef = struct { track: usize, clip: usize };

pub const Handle = union(enum) {
    /// A corner, clockwise from the top left as the picture is before it turns.
    corner: u2,
    turn,
};

pub const Mode = enum { move, scale, turn };

/// A picture being dragged: where the press was, in frame pixels, and the
/// clip's values then.
pub const Grab = struct {
    clip: ClipRef,
    mode: Mode,
    start: [2]f32,
    x: f32,
    y: f32,
    scale: f32,
    rotation: f32,
    /// Whether the drag has changed anything, so a press that only selects
    /// leaves the file as it is.
    moved: bool = false,
};

/// Where the project's frame shows on screen.
pub fn frameRect(a: *const App) ?Rect {
    const p = a.currentProject() orelse return null;
    if (!a.shown(.viewer)) return null;
    return layout.fitInside(a.viewerFrame(), @intCast(p.width), @intCast(p.height));
}

/// Screen pixels per frame pixel.
fn zoom(a: *const App, r: Rect) f32 {
    const p = a.currentProject().?;
    return @as(f32, @floatFromInt(r.w)) / @as(f32, @floatFromInt(@max(1, p.width)));
}

fn toFrame(a: *const App, r: Rect, x: i32, y: i32) [2]f32 {
    const k = zoom(a, r);
    return .{ (@as(f32, @floatFromInt(x)) + 0.5 - @as(f32, @floatFromInt(r.x))) / k, (@as(f32, @floatFromInt(y)) + 0.5 - @as(f32, @floatFromInt(r.y))) / k };
}

pub fn toScreen(a: *const App, r: Rect, p: [2]f32) [2]f32 {
    const k = zoom(a, r);
    return .{ @as(f32, @floatFromInt(r.x)) + p[0] * k, @as(f32, @floatFromInt(r.y)) + p[1] * k };
}

/// Where clip `ref`'s picture is at the playhead, if it shows then.
pub fn placementOf(a: *const App, ref: ClipRef) ?Placement {
    const p = a.currentProject() orelse return null;
    const t = a.timeline() orelse return null;
    if (ref.track >= t.tracks.items.len) return null;
    const track = t.tracks.items[ref.track];
    if (track.kind != .video or ref.clip >= track.clips.items.len) return null;
    const clip = &track.clips.items[ref.clip];
    if (a.playhead < clip.at or a.playhead >= clip.end()) return null;
    const at: f64 = @floatFromInt(track.sourceFrame(ref.clip, a.playhead));
    const frame = [2]f32{ @floatFromInt(p.width), @floatFromInt(p.height) };
    // Text is as big as its size says; pictures fit the frame.
    if (p.media[clip.media].text) |words| return Placement.ofClip(frame, App.textSize(words) orelse return null, clip, at);
    const file = a.library.byPath(p.media[clip.media].path) orelse return null;
    if (file.state != .ready or file.info.has_video == 0) return null;
    const source = [2]f32{ @floatFromInt(file.info.width), @floatFromInt(file.info.height) };
    return Placement.ofClip(frame, Placement.fitted(frame, source), clip, at);
}

/// The selected clip, when it's a video clip showing at the playhead.
pub fn selected(a: *const App) ?ClipRef {
    const ref = ClipRef{ .track = a.selection.track orelse return null, .clip = a.selection.clip orelse return null };
    _ = placementOf(a, ref) orelse return null;
    return ref;
}

/// The topmost picture under (x, y): later tracks cover earlier ones.
pub fn pictureAt(a: *const App, x: i32, y: i32) ?ClipRef {
    const r = frameRect(a) orelse return null;
    if (!a.viewerFrame().contains(x, y)) return null;
    const t = a.timeline() orelse return null;
    const point = toFrame(a, r, x, y);
    var ti = t.tracks.items.len;
    while (ti > 0) {
        ti -= 1;
        const track = t.tracks.items[ti];
        if (track.kind != .video) continue;
        const ci = track.clipAt(a.playhead) orelse continue;
        const clip = &track.clips.items[ci];
        if (clip.value(.opacity, @floatFromInt(track.sourceFrame(ci, a.playhead))) <= 0) continue;
        const placement = placementOf(a, .{ .track = ti, .clip = ci }) orelse continue;
        if (placement.contains(point)) return .{ .track = ti, .clip = ci };
    }
    return null;
}

/// The selected picture's handles on screen: its corners, then the turning handle.
pub fn handles(a: *const App) ?[5][2]f32 {
    const ref = selected(a) orelse return null;
    const r = frameRect(a) orelse return null;
    const placement = placementOf(a, ref) orelse return null;
    var out: [5][2]f32 = undefined;
    for (placement.corners(), 0..) |corner, i| out[i] = toScreen(a, r, corner);
    out[4] = toScreen(a, r, placement.fromLocal(.{ 0, -placement.size[1] / 2 - turn_gap / zoom(a, r) }));
    return out;
}

pub fn handleAt(a: *const App, x: i32, y: i32) ?Handle {
    const points = handles(a) orelse return null;
    const p = [2]f32{ @floatFromInt(x), @floatFromInt(y) };
    for (points, 0..) |h, i| {
        const dx = h[0] - p[0];
        const dy = h[1] - p[1];
        if (dx * dx + dy * dy > reach * reach) continue;
        return if (i == 4) .turn else .{ .corner = @intCast(i) };
    }
    return null;
}

/// Starts dragging what's under (x, y): a handle of the selected picture, or
/// any picture, which becomes selected. Returns whether there was one.
pub fn begin(a: *App, x: i32, y: i32) bool {
    const r = frameRect(a) orelse return false;
    const handle = handleAt(a, x, y);
    const ref = if (handle != null) selected(a).? else pictureAt(a, x, y) orelse return false;
    const mode: Mode = if (handle) |h| switch (h) {
        .corner => .scale,
        .turn => .turn,
    } else .move;
    a.selection = .{ .track = ref.track, .clip = ref.clip };
    a.focus = .viewer;
    a.picture_picked = true;
    const t = a.timeline().?;
    const track = t.tracks.items[ref.track];
    const clip = &track.clips.items[ref.clip];
    const at: f64 = @floatFromInt(track.sourceFrame(ref.clip, a.playhead));
    if (!a.beginDraft()) return true;
    a.drag = .{ .picture = .{
        .clip = ref,
        .mode = mode,
        .start = toFrame(a, r, x, y),
        .x = clip.value(.x, at),
        .y = clip.value(.y, at),
        .scale = clip.value(.scale, at),
        .rotation = clip.value(.rotation, at),
    } };
    return true;
}

/// Follows the pointer during a drag. Shift keeps a move along one axis, and
/// turns in steps of 15°.
pub fn drag(a: *App, grab: *Grab, x: i32, y: i32, shift: bool) void {
    const r = frameRect(a) orelse return;
    grab.moved = true;
    const p = a.currentProject() orelse return;
    const placement = placementOf(a, grab.clip) orelse return;
    const size = [2]f32{ @floatFromInt(p.width), @floatFromInt(p.height) };
    const now = toFrame(a, r, x, y);
    switch (grab.mode) {
        .move => {
            var dx = now[0] - grab.start[0];
            var dy = now[1] - grab.start[1];
            if (shift) {
                if (@abs(dx) > @abs(dy)) dy = 0 else dx = 0;
            }
            var nx = grab.x + dx / size[0];
            var ny = grab.y + dy / size[1];
            // The center snaps to the frame's center.
            const k = zoom(a, r);
            if (@abs(nx * size[0] * k) < snap_reach) nx = 0;
            if (@abs(ny * size[1] * k) < snap_reach) ny = 0;
            a.dragProperties(&.{ .{ .x, nx }, .{ .y, ny } });
        },
        .scale => {
            const center = placement.center;
            const from = distance(grab.start, center);
            if (from < 1) return;
            a.dragProperties(&.{.{ .scale, grab.scale * distance(now, center) / from }});
        },
        .turn => {
            const center = placement.center;
            const before = std.math.atan2(grab.start[1] - center[1], grab.start[0] - center[0]);
            const after = std.math.atan2(now[1] - center[1], now[0] - center[0]);
            var turn = grab.rotation + std.math.radiansToDegrees(after - before);
            // The shortest way round from where it started.
            while (turn - grab.rotation > 180) turn -= 360;
            while (turn - grab.rotation < -180) turn += 360;
            if (shift) turn = @round(turn / 15) * 15;
            a.dragProperties(&.{.{ .rotation, turn }});
        },
    }
}

fn distance(a: [2]f32, b: [2]f32) f32 {
    return @sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]));
}

/// The pointer's shape over the viewer's pictures and handles.
pub fn pointerShape(a: *const App, x: i32, y: i32) ?@import("cursors.zig").Shape {
    if (a.drag == .picture) return shapeFor(a, a.drag.picture.mode, null);
    if (editedTextAt(a, x, y)) return .text;
    if (handleAt(a, x, y)) |h| return switch (h) {
        .corner => |corner| shapeFor(a, .scale, corner),
        .turn => .pointer,
    };
    if (pictureAt(a, x, y) != null) return .move;
    return null;
}

fn shapeFor(a: *const App, mode: Mode, corner: ?u2) @import("cursors.zig").Shape {
    return switch (mode) {
        .move => .move,
        .turn => .pointer,
        .scale => blk: {
            // The diagonal through the corner, as the picture is turned.
            const ref = selected(a) orelse break :blk .diagonal_down;
            const placement = placementOf(a, ref) orelse break :blk .diagonal_down;
            const c = corner orelse 0;
            const turned = placement.rotation + @as(f32, if (c % 2 == 0) 45 else 135);
            const half_turns = @mod(@round(turned / 90), 2);
            break :blk if (half_turns == 1) .diagonal_down else .diagonal_up;
        },
    };
}

/// Draws an outline around the picture under the pointer, and the selected
/// picture's outline and handles.
pub fn draw(a: *const App, c: anytype) void {
    const r = frameRect(a) orelse return;
    const t = a.theme;
    if (a.drag == .none) if (a.hover_picture) |hover| {
        const is_selected = if (selected(a)) |sel| std.meta.eql(sel, hover) else false;
        if (!is_selected) if (placementOf(a, hover)) |placement| outline(a, c, r, placement, ui.blend(t.muted, t.ink, 0.3), 1);
    };
    const ref = selected(a) orelse return;
    const placement = placementOf(a, ref) orelse return;
    outline(a, c, r, placement, t.ink, 1.5);
    const points = handles(a) orelse return;
    // The turning handle hangs from the middle of the top edge.
    const top = toScreen(a, r, placement.fromLocal(.{ 0, -placement.size[1] / 2 }));
    c.polyline(&.{ top, points[4] }, 1.5, t.ink);
    c.dots(&points, 5, 1.5, 0xffffff, 0x1d1d1f);
    drawCaret(a, c, r);
}

fn outline(a: *const App, c: anytype, r: Rect, placement: Placement, rgb: u24, width: f32) void {
    var points: [5][2]f32 = undefined;
    for (placement.corners(), 0..) |corner, i| points[i] = toScreen(a, r, corner);
    points[4] = points[0];
    c.polyline(&points, width, rgb);
}

// --- Typing on text ------------------------------------------------------------

/// Text being edited, while it shows in the viewer: its words, where its
/// picture is, and how big the words are before the clip scales them.
const Editing = struct {
    words: project.Text,
    placement: Placement,
    size: [2]f32,

    /// Frame pixels per pixel of the words.
    fn scale(self: Editing) f32 {
        return self.placement.size[0] / self.size[0];
    }

    fn lineHeight(self: Editing) f32 {
        const lines = std.mem.count(u8, self.words.content, "\n") + 1;
        return self.size[1] / @as(f32, @floatFromInt(lines));
    }

    /// Line `line` of the words: where it starts and ends in them, and how
    /// far its left edge is from the words' center, each line being centered.
    fn lineAt(self: Editing, line: usize) struct { start: usize, end: usize, left: f32 } {
        const content = self.words.content;
        var start: usize = 0;
        for (0..line) |_| start = (std.mem.indexOfScalarPos(u8, content, start, '\n') orelse content.len) + 1;
        start = @min(start, content.len);
        const end = std.mem.indexOfScalarPos(u8, content, start, '\n') orelse content.len;
        const w = App.textWidth(self.words, content[start..end]);
        return .{ .start = start, .end = end, .left = -w / 2 };
    }

    /// Where byte `offset` of the words is: its x from the center, and its
    /// line's top, in pixels of the words.
    fn caretAt(self: Editing, offset: usize) [2]f32 {
        const content = self.words.content;
        const at = @min(offset, content.len);
        const line = std.mem.count(u8, content[0..at], "\n");
        const l = self.lineAt(line);
        const x = l.left + App.textWidth(self.words, content[l.start..at]);
        return .{ x, -self.size[1] / 2 + @as(f32, @floatFromInt(line)) * self.lineHeight() };
    }

    /// A point in pixels of the words, from their center, in frame pixels.
    fn toFrame(self: Editing, p: [2]f32) [2]f32 {
        return self.placement.fromLocal(.{ p[0] * self.scale(), p[1] * self.scale() });
    }
};

fn editing(a: *const App) ?Editing {
    if (a.text_focus != .field) return null;
    const ref = selected(a) orelse return null;
    const chosen = a.selectedText() orelse return null;
    const placement = placementOf(a, ref) orelse return null;
    const size = App.textSize(chosen.text) orelse return null;
    if (size[0] <= 0) return null;
    return .{ .words = chosen.text, .placement = placement, .size = size };
}

/// Whether (x, y) is on text being edited in the viewer.
pub fn editedTextAt(a: *const App, x: i32, y: i32) bool {
    const e = editing(a) orelse return false;
    const r = frameRect(a) orelse return false;
    return e.placement.contains(toFrame(a, r, x, y));
}

/// Puts the caret where (x, y) is on the text being edited: with `extend`,
/// the selection reaches there, and with `word`, the word there is selected.
pub fn placeCaret(a: *App, x: i32, y: i32, extend: bool, word: bool) void {
    const e = editing(a) orelse return;
    const r = frameRect(a) orelse return;
    const local = e.placement.toLocal(toFrame(a, r, x, y));
    const lx = local[0] / e.scale();
    const ly = local[1] / e.scale();
    const lines = std.mem.count(u8, e.words.content, "\n") + 1;
    const row: usize = @intFromFloat(std.math.clamp(@floor((ly + e.size[1] / 2) / e.lineHeight()), 0, @as(f32, @floatFromInt(lines - 1))));
    const l = e.lineAt(row);
    // The nearest gap between characters on that line.
    const content = e.words.content;
    var best = l.start;
    var best_distance = std.math.inf(f32);
    var i = l.start;
    while (true) {
        const off = @abs(l.left + App.textWidth(e.words, content[l.start..i]) - lx);
        if (off < best_distance) {
            best = i;
            best_distance = off;
        }
        if (i >= l.end) break;
        i += std.unicode.utf8ByteSequenceLength(content[i]) catch 1;
        i = @min(i, l.end);
    }
    const field = &a.text_field;
    field.anchor = if (extend) field.anchor orelse field.caret else null;
    field.caret = best;
    field.preferred_x = null;
    if (word) field.selectWord();
}

/// The caret, and the selection, on text being edited in the viewer.
fn drawCaret(a: *const App, c: anytype, r: Rect) void {
    const e = editing(a) orelse return;
    const t = a.theme;
    const line_h = e.lineHeight();
    const zoom_k = zoom(a, r) * e.scale();
    if (a.text_field.selection()) |range| {
        var faint = c;
        faint.opacity *= 0.4;
        const content = e.words.content;
        var line: usize = 0;
        var start: usize = 0;
        while (start <= content.len) : (line += 1) {
            const l = e.lineAt(line);
            const from = @max(range[0], l.start);
            const to = @min(range[1], l.end);
            if (from < to or (range[0] <= l.end and range[1] > l.end)) {
                const x0 = e.caretAt(from)[0];
                const x1 = if (from < to) e.caretAt(to)[0] else x0 + e.words.size * 0.25;
                const mid = -e.size[1] / 2 + (@as(f32, @floatFromInt(line)) + 0.5) * line_h;
                faint.polyline(&.{ toScreen(a, r, e.toFrame(.{ x0, mid })), toScreen(a, r, e.toFrame(.{ x1, mid })) }, line_h * zoom_k, t.ring);
            }
            start = l.end + 1;
        }
    }
    const caret = e.caretAt(a.text_field.caret);
    const top = toScreen(a, r, e.toFrame(caret));
    const bottom = toScreen(a, r, e.toFrame(.{ caret[0], caret[1] + line_h }));
    c.polyline(&.{ top, bottom }, @max(2, 0.06 * line_h * zoom_k), t.ring);
}
