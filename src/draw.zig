//! Draws the editor. Geometry for buttons lives here too, so hit testing uses
//! exactly what was drawn.
const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const s = backend.c;
const Canvas = backend.Canvas;
const layout = @import("layout.zig");
const media = @import("media/library.zig");
const model = @import("timeline/model.zig");
const tv = @import("ui/timeline_view.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Control = app_mod.Control;
const Rect = ui.Rect;
const Region = layout.Region;

// --- Geometry ----------------------------------------------------------------

pub fn controlRect(a: *const App, control: Control) Rect {
    const l = a.view_layout();
    return switch (control) {
        .export_project => .{ .x = l.header.w - 8 - 96, .y = 9, .w = 96, .h = 30 },
        .cancel_export => .{ .x = l.header.w - 8 - 80, .y = 9, .w = 80, .h = 30 },
        .code => .{ .x = l.header.w - 8 - 96 - 8 - 132, .y = 9, .w = 132, .h = 30 },
        .play => blk: {
            const v = l.viewer;
            break :blk .{ .x = v.x + 12, .y = v.y + v.h - 46, .w = 40, .h = 36 };
        },
        .add_video => .{ .x = l.timeline.x + l.timeline.w - 8 - 96 - 8 - 96, .y = l.timeline.y + 6, .w = 96, .h = 28 },
        .add_audio => .{ .x = l.timeline.x + l.timeline.w - 8 - 96, .y = l.timeline.y + 6, .w = 96, .h = 28 },
        .new_project => welcomeButton(a, 0),
        .open_project => welcomeButton(a, 1),
    };
}

pub fn welcomeButton(a: *const App, i: usize) Rect {
    const w = 200;
    const x = @divTrunc(a.width, 2) - w - 6 + @as(i32, @intCast(i)) * (w + 12);
    return .{ .x = x, .y = @divTrunc(a.height, 2) + 20, .w = w, .h = 40 };
}

pub fn binRect(a: *const App) Rect {
    const r = a.view_layout().media;
    return .{ .x = r.x + 4, .y = r.y + 40, .w = r.w - 8, .h = r.h - 44 };
}
pub fn importRect(a: *const App) Rect {
    const r = a.view_layout().media;
    return .{ .x = r.x + r.w - 92, .y = r.y + 6, .w = 84, .h = 28 };
}

/// The Inspector's speed buttons, shown when a track is selected.
pub fn speedRect(a: *const App, i: usize) Rect {
    const r = a.view_layout().inspector;
    const per_row = 5;
    const w = @divTrunc(r.w - 28 - (per_row - 1) * 6, per_row);
    return .{ .x = r.x + 14 + @as(i32, @intCast(i % per_row)) * (w + 6), .y = r.y + 150 + @as(i32, @intCast(i / per_row)) * 38, .w = w, .h = 32 };
}

// --- Drawing -----------------------------------------------------------------

/// A zero-terminated copy of `text`, for canvas calls that center labels.
fn terminated(buffer: []u8, text: []const u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}", .{text}, 0) catch "";
}

pub fn draw(a: *const App, c: Canvas) void {
    const t = a.theme;
    c.color(t.background);
    _ = s.SDL_RenderClear(c.renderer);
    if (a.doc == null) return drawWelcome(a, c);
    drawHeader(a, c);
    const l = a.view_layout();
    for (std.enums.values(Region)) |region| {
        const r = l.rect(region);
        if (a.keyboard_focus and a.focus == region) c.rounded(.{ .x = r.x - 2, .y = r.y - 2, .w = r.w + 4, .h = r.h + 4 }, 12, t.ring);
        c.rounded(r, 10, t.panel);
        c.text(r.x + 14, r.y + 11, region.title(), if (a.focus == region) t.ink else t.muted);
        const clipped = c.clipTo(r);
        defer clipped.unclip(c);
        switch (region) {
            .media => drawMedia(a, clipped),
            .viewer => drawViewer(a, clipped),
            .inspector => drawInspector(a, clipped),
            .timeline => drawTimeline(a, clipped),
        }
    }
    if (a.drag == .media) drawMediaGhost(a, c);
    if (a.settings_open) drawSettings(a, c);
}

fn button(c: Canvas, r: Rect, label: [:0]const u8, t: ui.Theme, primary: bool, down: bool) void {
    var b = ui.Button{ .label = label, .down = down };
    if (!primary) {
        // Secondary buttons use a raised neutral face rather than the primary color.
        ui.raisedFace(c, r, 8, if (down) t.panel else t.raised, t, 1.5);
        c.center(r, label, t.ink);
        return;
    }
    b.draw(c, r, t, false);
}

fn drawWelcome(a: *const App, c: Canvas) void {
    const t = a.theme;
    const cx = @divTrunc(a.width, 2);
    const cy = @divTrunc(a.height, 2);
    c.typeAt(cx, cy - 64, "cutl1ne", t.ink, 34, true);
    c.centerSized(.{ .x = 0, .y = cy - 32, .w = a.width, .h = 30 }, "Edit video in the editor or in code. Projects are .c1 files.", t.muted, 15);
    for ([_][:0]const u8{ "New project…", "Open project…" }, 0..) |label, i| {
        const r = welcomeButton(a, i);
        if (a.keyboard_focus and a.welcome_focus == i) c.rounded(.{ .x = r.x - 3, .y = r.y - 3, .w = r.w + 6, .h = r.h + 6 }, 11, t.ring);
        button(c, r, label, t, i == 0, a.press == (if (i == 0) Control.new_project else Control.open_project));
    }
    c.centerSized(.{ .x = 0, .y = cy + 74, .w = a.width, .h = 24 }, "Ctrl+N   New       Ctrl+O   Open", t.muted, 13);
    if (a.statusText()) |text| {
        var buffer: [256]u8 = undefined;
        var line: [260]u8 = undefined;
        c.centerSized(.{ .x = 0, .y = cy + 110, .w = a.width, .h = 24 }, terminated(&line, ui.fitText(c, text, a.width - 80, &buffer)), if (a.status_error) t.error_ink else t.muted, 13);
    }
}

fn drawHeader(a: *const App, c: Canvas) void {
    const t = a.theme;
    const doc = &a.doc.?;
    // On macOS the wordmark and project name slide aside for the traffic lights.
    const shift = a.window_controls.shift(18, 16);
    c.typeAt(18 + shift, 13, "cutl1ne", t.ink, 17, false);
    const name = if (doc.current) |p| p.name else doc.fileName();
    c.text(112 + shift, 15, name, t.muted);
    if (a.statusText()) |text| {
        const x = 112 + shift + c.measure(name) + 24;
        const right = controlRect(a, .code).x - 16;
        var buffer: [256]u8 = undefined;
        const is_error = doc.problem != null or a.status_error;
        c.text(x, 15, ui.fitText(c, text, right - x, &buffer), if (is_error) t.error_ink else t.muted);
    }
    button(c, controlRect(a, .code), "Edit as code", t, false, a.press == .code);
    if (a.exporting) {
        const bar = Rect{ .x = controlRect(a, .code).x + 140, .y = 20, .w = 0, .h = 8 };
        _ = bar;
        const progress_rect = Rect{ .x = controlRect(a, .cancel_export).x - 8 - 120, .y = 20, .w = 120, .h = 8 };
        (ui.Progress{ .fraction = a.exportFraction() }).draw(c, progress_rect, t);
        button(c, controlRect(a, .cancel_export), "Cancel", t, false, a.press == .cancel_export);
    } else button(c, controlRect(a, .export_project), "Export", t, true, a.press == .export_project);
}

fn drawMedia(a: *const App, c: Canvas) void {
    const t = a.theme;
    const p = a.currentProject() orelse return;
    (ui.Button{ .label = "Import", .down = false }).draw(c, importRect(a), t, false);
    const body = binRect(a);
    if (p.media.len == 0) {
        (ui.Empty{ .title = "No media", .description = "Drop files here, or press Ctrl+I." }).draw(c, body, t);
        return;
    }
    const list = c.clipTo(body);
    defer list.unclip(c);
    const range = a.bin.visible(body);
    for (range[0]..range[1]) |i| {
        const m = p.media[i];
        const row = a.bin.rowRect(body, i);
        a.bin.drawRow(list, row, t, a.bin.selected == i, a.keyboard_focus and a.focus == .media, a.hover_clip == i);
        const thumb = Rect{ .x = row.x + 12, .y = row.y + 8, .w = 72, .h = 40 };
        list.rounded(thumb, 4, 0x000000);
        const clip = a.library.byPath(m.path);
        if (clip) |info| {
            if (info.poster) |texture| list.image(texture, layout.fitInside(thumb, info.info.poster_width, info.info.poster_height)) else if (info.state == .ready and info.info.has_video == 0) list.centerSized(thumb, "Audio", 0x8c8c8c, 11);
        }
        const text_x = thumb.x + thumb.w + 12;
        const row_text = list.clipTo(.{ .x = text_x, .y = row.y, .w = row.x + row.w - text_x - 8, .h = row.h });
        defer row_text.unclip(list);
        row_text.text(text_x, row.y + 8, m.name, t.ink);
        var buffer: [64]u8 = undefined;
        const detail: []const u8 = if (clip) |info| switch (info.state) {
            .reading => "Reading…",
            .failed => "Can't read this file",
            .ready => blk: {
                var d: [16]u8 = undefined;
                const length = media.shortDuration(&d, info.info.duration_us);
                break :blk if (info.info.has_video != 0) std.fmt.bufPrint(&buffer, "{s}  ·  {d} × {d}", .{ length, info.info.width, info.info.height }) catch "" else std.fmt.bufPrint(&buffer, "{s}  ·  audio", .{length}) catch "";
            },
        } else "Reading…";
        row_text.typeAt(text_x, row.y + 29, detail, if (clip != null and clip.?.state == .failed) t.error_ink else t.muted, 12, false);
    }
    a.bin.drawScrollbar(list, body, t);
}

fn drawViewer(a: *const App, c: Canvas) void {
    const t = a.theme;
    const p = a.currentProject() orelse return;
    const frame = a.viewerFrame();
    c.rounded(frame, 4, 0x000000);
    if (a.texture) |texture| {
        c.image(texture, layout.fitInside(frame, @intCast(p.width), @intCast(p.height)));
    }
    if (a.duration() == 0) c.center(frame, "Drag media onto the timeline", 0x8c8c8c);
    const play = controlRect(a, .play);
    ui.raisedFace(c, play, 8, if (a.press == .play) t.panel else t.raised, t, 1.5);
    const cx = play.x + @divTrunc(play.w, 2);
    const cy = play.y + @divTrunc(play.h, 2);
    if (a.engine.playing) {
        c.rounded(.{ .x = cx - 6, .y = cy - 7, .w = 4, .h = 14 }, 1, t.ink);
        c.rounded(.{ .x = cx + 2, .y = cy - 7, .w = 4, .h = 14 }, 1, t.ink);
    } else for (0..12) |i| {
        // A right-pointing triangle, drawn as rows.
        const n: i32 = @intCast(i);
        const half = if (n < 6) n else 11 - n;
        c.fill(.{ .x = cx - 4, .y = cy - 6 + n, .w = half + 1, .h = 1 }, t.ink);
        c.fill(.{ .x = cx - 4 + half, .y = cy - 6 + n, .w = half + 1, .h = 1 }, t.ink);
    }
    var a_buffer: [16]u8 = undefined;
    var b_buffer: [16]u8 = undefined;
    var line: [48]u8 = undefined;
    const label = std.fmt.bufPrintSentinel(&line, "{s}  /  {s}", .{ model.formatTime(&a_buffer, a.playhead, p.rate), model.formatTime(&b_buffer, a.duration(), p.rate) }, 0) catch "";
    c.text(play.x + play.w + 14, play.y + 8, label, t.ink);
}

/// What the Inspector shows: a title, label and value pairs, and for a selected
/// track its speed choices. Drawing and accessibility both read this.
pub const Inspector = struct {
    pub const Mode = enum { empty, media, track, clip };
    mode: Mode = .empty,
    title: []const u8 = "",
    subtitle: []const u8 = "",
    entries: [8]ui.PropertyList.Entry = undefined,
    count: usize = 0,
    text: [9][96]u8 = undefined,
    speed: f64 = 1,

    fn add(self: *Inspector, label: [:0]const u8, comptime format: []const u8, args: anytype) void {
        self.entries[self.count] = .{ .label = label, .value = std.fmt.bufPrintSentinel(&self.text[self.count], format, args, 0) catch "…" };
        self.count += 1;
    }

    /// Fills in place; entries point into `text`, so don't copy the result.
    pub fn fill(self: *Inspector, a: *const App) void {
        self.* = .{};
        const p = a.currentProject() orelse return;
        const timeline = a.timeline() orelse return;
        if (a.selection.track) |ti| {
            const track = timeline.tracks.items[ti];
            var label: [8]u8 = undefined;
            const name = tv.trackLabel(&label, timeline.*, ti);
            self.speed = track.speed;
            if (a.selection.clip) |ci| {
                const clip = track.clips.items[ci];
                var b: [16]u8 = undefined;
                self.mode = .clip;
                self.title = p.media[clip.media].name;
                self.add("Track", "{s}", .{name});
                self.add("Starts", "{s}", .{model.formatTime(&b, clip.at, p.rate)});
                self.add("Length", "{s}", .{model.formatTime(&b, track.length(clip), p.rate)});
                self.add("Source in", "{s}", .{model.formatTime(&b, clip.from, p.rate)});
                self.add("Source out", "{s}", .{model.formatTime(&b, clip.to, p.rate)});
                self.add("Speed", "{d}×", .{track.speed});
                return;
            }
            self.mode = .track;
            self.title = if (track.kind == .video) "Video track" else "Audio track";
            self.subtitle = std.fmt.bufPrint(&self.text[8], "{s}  ·  {d} clip{s}", .{ name, track.clips.items.len, if (track.clips.items.len == 1) "" else "s" }) catch "";
            return;
        }
        const index = a.bin.selected orelse return;
        if (index >= p.media.len) return;
        const m = p.media[index];
        self.mode = .media;
        self.title = m.name;
        const clip = a.library.byPath(m.path) orelse return;
        if (clip.state != .ready) {
            self.subtitle = if (clip.state == .reading) "Reading…" else "Can't read this file";
            return;
        }
        const info = &clip.info;
        var d: [16]u8 = undefined;
        self.add("Duration", "{s}", .{media.shortDuration(&d, info.duration_us)});
        if (info.has_video != 0) {
            self.add("Resolution", "{d} × {d}", .{ info.width, info.height });
            const rate = info.fps();
            if (@abs(rate - @round(rate)) < 0.005) self.add("Frame rate", "{d} fps", .{@round(rate)}) else self.add("Frame rate", "{d:.3} fps", .{rate});
            self.add("Video", "{s}", .{media.codecName(info.videoCodec())});
        }
        var audio: [64]u8 = undefined;
        if (info.has_audio != 0) self.add("Audio", "{s}", .{media.audioSummary(&audio, info)});
        self.add("File", "{s}", .{std.fs.path.basename(m.path)});
    }
};

fn drawInspector(a: *const App, c: Canvas) void {
    const t = a.theme;
    const r = a.view_layout().inspector;
    const body = Rect{ .x = r.x + 14, .y = r.y + 44, .w = r.w - 28, .h = r.h - 52 };
    var info = Inspector{};
    info.fill(a);
    if (info.mode == .empty) {
        (ui.Empty{ .title = "Nothing selected", .description = "Select a file, a track, or a clip." }).draw(c, body, t);
        return;
    }
    c.text(body.x, body.y, info.title, t.ink);
    if (info.subtitle.len > 0) c.text(body.x, body.y + 30, info.subtitle, if (std.mem.eql(u8, info.subtitle, "Can't read this file")) t.error_ink else t.muted);
    if (info.mode == .track) {
        c.text(body.x, body.y + 76, "Speed", t.muted);
        for (app_mod.speeds, 0..) |speed, i| {
            const sr = speedRect(a, i);
            const active = @abs(info.speed - speed) < 1e-6;
            const focused = a.keyboard_focus and a.focus == .inspector and active;
            if (focused) c.rounded(.{ .x = sr.x - 3, .y = sr.y - 3, .w = sr.w + 6, .h = sr.h + 6 }, 10, t.ring);
            if (active) ui.raisedFace(c, sr, 7, t.ink, t, 1.2) else c.rounded(sr, 7, ui.blend(t.panel, t.raised, 0.6));
            var sl: [8]u8 = undefined;
            c.centerSized(sr, std.fmt.bufPrintSentinel(&sl, "{d}×", .{speed}, 0) catch "", if (active) t.panel else t.ink, 13);
        }
        c.typeAt(body.x, speedRect(a, 5).y + 46, "Shift+[ and Shift+] change speed", t.muted, 12, false);
        return;
    }
    (ui.PropertyList{ .entries = info.entries[0..info.count] }).draw(c, .{ .x = body.x, .y = body.y + 32, .w = body.w, .h = body.h - 32 }, t);
}

fn drawTimeline(a: *const App, c: Canvas) void {
    const t = a.theme;
    const r = a.view_layout().timeline;
    const p = a.currentProject() orelse return;
    const timeline = a.timeline() orelse return;
    const view = a.view;
    button(c, controlRect(a, .add_video), "+ Video track", t, false, a.press == .add_video);
    button(c, controlRect(a, .add_audio), "+ Audio track", t, false, a.press == .add_audio);

    // Ruler.
    const ruler = tv.View.ruler(r);
    const step = view.rulerStep(p.rate);
    const first = @divFloor(@as(i64, @intFromFloat(view.scroll)), step) * step;
    var f = first;
    const ruler_clip = c.clipTo(ruler);
    while (view.xAt(r, f) < ruler.x + ruler.w) : (f += step) {
        const x = view.xAt(r, f);
        ruler_clip.fill(.{ .x = x, .y = ruler.y + 16, .w = 1, .h = 10 }, ui.blend(t.panel, t.muted, 0.6));
        var buffer: [16]u8 = undefined;
        ruler_clip.typeAt(x + 4, ruler.y + 2, model.formatTime(&buffer, f, p.rate), t.muted, 11, false);
    }
    ruler_clip.unclip(c);

    // Tracks.
    const area = tv.View.trackArea(r);
    const tracks_clip = c.clipTo(area);
    defer tracks_clip.unclip(c);
    var order_buffer: [64]usize = undefined;
    for (tv.View.order(timeline.*, &order_buffer)) |ti| {
        const track = timeline.tracks.items[ti];
        const row = view.row(r, timeline.*, ti);
        if (row.y + row.h < area.y or row.y > area.y + area.h) continue;
        const selected_track = a.selection.track == ti and a.selection.clip == null;
        const head = Rect{ .x = row.x, .y = row.y, .w = tv.head_width, .h = row.h };
        tracks_clip.rounded(head, 6, if (selected_track) t.raised else ui.blend(t.panel, t.background, 0.4));
        var label: [8]u8 = undefined;
        tracks_clip.text(head.x + 10, head.y + 8, tv.trackLabel(&label, timeline.*, ti), if (selected_track) t.ink else t.muted);
        if (track.speed != 1) {
            var sp: [12]u8 = undefined;
            tracks_clip.typeAt(head.x + 10, head.y + 28, std.fmt.bufPrintSentinel(&sp, "{d}×", .{track.speed}, 0) catch "", t.ink, 12, false);
        }
        if (selected_track and a.keyboard_focus and a.focus == .timeline) tracks_clip.pill(.{ .x = head.x + 3, .y = head.y + 8, .w = 3, .h = head.h - 16 }, t.ring);
        // The grip for resizing sits under each header.
        tracks_clip.pill(.{ .x = head.x + @divTrunc(head.w, 2) - 10, .y = head.y + head.h - 4, .w = 20, .h = 2 }, ui.blend(t.panel, t.muted, 0.5));
        const lanes = tv.View.lanes(r);
        tracks_clip.rounded(.{ .x = lanes.x, .y = row.y, .w = lanes.w, .h = row.h }, 6, ui.blend(t.panel, t.background, 0.3));
        const lane_clip = tracks_clip.clipTo(.{ .x = lanes.x, .y = row.y, .w = lanes.w, .h = row.h });
        defer lane_clip.unclip(tracks_clip);
        for (track.clips.items, 0..) |clip, ci| {
            const cr = view.clipRect(r, timeline.*, ti, ci);
            if (cr.x > lanes.x + lanes.w or cr.x + cr.w < lanes.x) continue;
            const fill = if (track.kind == .video) ui.blend(t.panel, 0x5b7fb8, 0.42) else ui.blend(t.panel, 0x4f9a6c, 0.42);
            const chosen = a.selection.track == ti and a.selection.clip == ci;
            if (chosen) lane_clip.rounded(.{ .x = cr.x - 2, .y = cr.y - 2, .w = cr.w + 4, .h = cr.h + 4 }, 7, t.ink);
            lane_clip.rounded(cr, 5, fill);
            const inner = lane_clip.clipTo(.{ .x = cr.x + 1, .y = cr.y, .w = @max(0, cr.w - 2), .h = cr.h });
            defer inner.unclip(lane_clip);
            var x = cr.x + 8;
            const name = p.media[clip.media].name;
            const thumb_h = cr.h - 8;
            const thumb_w = @divTrunc(thumb_h * 16, 9);
            // The poster only shows when the clip's name still fits beside it.
            const room = cr.w - 4 - thumb_w - 6 - 8;
            if (track.kind == .video and cr.h >= 30 and room >= c.measure(name)) {
                if (a.library.byPath(p.media[clip.media].path)) |info| if (info.poster) |texture| {
                    const thumb = Rect{ .x = cr.x + 4, .y = cr.y + 4, .w = thumb_w, .h = thumb_h };
                    inner.image(texture, layout.fitInside(thumb, info.info.poster_width, info.info.poster_height));
                    x = thumb.x + thumb.w + 6;
                };
            }
            inner.typeAt(x, cr.y + 4, name, t.ink, 12, false);
        }
    }

    // Playhead.
    const x = view.xAt(r, a.playhead);
    const lanes = tv.View.lanes(r);
    if (x >= lanes.x and x <= lanes.x + lanes.w) {
        c.rounded(.{ .x = x - 5, .y = ruler.y + 14, .w = 11, .h = 10 }, 3, t.ink);
        c.fill(.{ .x = x, .y = ruler.y + 20, .w = 1, .h = area.y + area.h - ruler.y - 20 }, t.ink);
    }
}

fn drawMediaGhost(a: *const App, c: Canvas) void {
    const p = a.currentProject() orelse return;
    const m = p.media[a.drag.media.media];
    var x: f32 = 0;
    var y: f32 = 0;
    _ = s.SDL_GetMouseState(&x, &y);
    const r = Rect{ .x = @as(i32, @intFromFloat(x / App.density)) + 10, .y = @as(i32, @intFromFloat(y / App.density)) + 10, .w = c.measure(m.name) + 20, .h = 28 };
    c.shadow(r, 8, 4, 2, a.theme);
    c.rounded(r, 8, a.theme.raised);
    var name: [256]u8 = undefined;
    c.center(r, terminated(&name, m.name), a.theme.ink);
}

fn drawSettings(a: *const App, c: Canvas) void {
    const t = a.theme;
    const viewport = Rect{ .x = 0, .y = 0, .w = a.width, .h = a.height };
    const dialog = ui.Dialog{ .title = "Code editor", .opened = true, .reveal = .{ .value = 1, .from = 1, .target = 1 } };
    const panel = dialog.bounds(viewport, 460, 190);
    const surface = dialog.drawSurface(c, viewport, panel, t);
    surface.typeAt(panel.x + 22, panel.y + 50, "The command that opens project files. Terminal editors open in a terminal.", t.muted, 12, false);
    const field = Rect{ .x = panel.x + 22, .y = panel.y + 78, .w = panel.w - 44, .h = 40 };
    surface.rounded(.{ .x = field.x - 2, .y = field.y - 2, .w = field.w + 4, .h = field.h + 4 }, 10, t.ring);
    a.editor_field.draw(surface, field, t, true);
    surface.typeAt(panel.x + 22, panel.y + 140, "Enter   Save       Esc   Cancel", t.muted, 12, false);
}
