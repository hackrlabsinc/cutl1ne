//! The Export panel under the header's Export button: where the file goes and
//! how it's encoded, buttons to start and cancel exports, and every export of
//! this session with its progress. Hovering the button shows the exports in a
//! small card instead.
const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const s = backend.c;
const Canvas = backend.Canvas;
const app_mod = @import("../app.zig");
const App = app_mod.App;
const project = @import("../project/project.zig");
const settings_mod = @import("../settings.zig");
const Exports = @import("../render/exports.zig").Exports;
const Job = @import("../render/exports.zig").Job;
const form = @import("form.zig");
const cursors = @import("cursors.zig");
const scrollbars = @import("scrollbars.zig");
const Rect = ui.Rect;

pub const video_options = [_]ui.Select.Option{ .{ .label = "H.264" }, .{ .label = "HEVC (H.265)" }, .{ .label = "AV1" }, .{ .label = "VP9" }, .{ .label = "ProRes" } };
pub const audio_options = [_]ui.Select.Option{ .{ .label = "AAC" }, .{ .label = "Opus" }, .{ .label = "FLAC" }, .{ .label = "MP3" } };

/// The panel's controls, in keyboard order. Each export in the list follows `clear`.
pub const Focus = enum { change_path, video, audio, quality, start, cancel_all, clear, job };

/// What's under the pointer.
pub const Hit = union(enum) {
    change_path,
    video,
    audio,
    quality,
    quality_step: bool,
    start,
    cancel_all,
    clear,
    cancel_job: usize,
    show_job: usize,
    video_option: usize,
    audio_option: usize,
    /// Inside the panel, on nothing that responds.
    panel,
};

/// How many exports show at once; more scroll.
const visible_jobs = 4;
const job_height = 52;
const width = 460;

pub const ExportPanel = struct {
    open: bool = false,
    focus: Focus = .start,
    /// The export the keyboard is on, when `focus` is `job`.
    job: usize = 0,
    /// The first export in view.
    scroll: usize = 0,
    video: ui.Select = .{ .name = "Video codec", .options = &video_options, .selected = 0, .active = 0 },
    audio: ui.Select = .{ .name = "Audio codec", .options = &audio_options, .selected = 0, .active = 0 },
    quality: ui.NumberField = ui.NumberField.init("Quality", 0, 51, 23, 1) catch unreachable,
    hover: ?Hit = null,
    /// The card listing exports while the pointer rests on the Export button.
    card: ui.HoverIntent = .{},
    /// Scrolls the exports when more than fit.
    bar: ui.Scrollbar = .{},

    /// Opens the panel on the project's export settings.
    pub fn show(self: *ExportPanel, p: *const project.Project) void {
        self.video.selected = @backingInt(p.output.video);
        self.video.active = self.video.selected;
        self.audio.selected = @backingInt(p.output.audio);
        self.audio.active = self.audio.selected;
        self.quality.set(@floatFromInt(p.output.quality));
        self.open = true;
        self.focus = .start;
        self.card.reset();
        self.bar.show();
    }

    pub fn close(self: *ExportPanel) void {
        self.open = false;
        self.video.cancel();
        self.audio.cancel();
    }

    pub fn wantsText(self: *const ExportPanel) bool {
        return self.open and self.focus == .quality;
    }
};

// --- Geometry ----------------------------------------------------------------

const Geometry = struct {
    panel: Rect,
    path: Rect,
    change_path: Rect,
    video: Rect,
    audio: Rect,
    quality: Rect,
    start: Rect,
    cancel_all: Rect,
    clear: Rect,
    list: Rect,
    /// Where a warning about the file type and codecs goes, if there's one.
    warning_y: i32,
};

fn geometry(a: *const App) Geometry {
    const button = @import("../draw.zig").controlRect(a, .export_project);
    const jobs = a.exports.jobs.items.len;
    const rows: i32 = @intCast(@min(jobs, visible_jobs));
    // Without exports, the panel ends below its buttons.
    const list_top = 330;
    const h = if (rows == 0) list_top - 14 else list_top + rows * job_height + 12;
    const panel = Rect{ .x = @max(8, button.x + button.w - width), .y = button.y + button.h + 8, .w = width, .h = h };
    const x = panel.x + 20;
    const inner = panel.w - 40;
    const half = @divTrunc(inner - 12, 2);
    return .{
        .panel = panel,
        .path = .{ .x = x, .y = panel.y + 76, .w = inner - 104, .h = 36 },
        .change_path = .{ .x = x + inner - 96, .y = panel.y + 76, .w = 96, .h = 36 },
        .video = .{ .x = x, .y = panel.y + 140, .w = half, .h = 38 },
        .audio = .{ .x = x + half + 12, .y = panel.y + 140, .w = half, .h = 38 },
        .quality = .{ .x = x, .y = panel.y + 206, .w = 180, .h = 38 },
        .start = .{ .x = x, .y = panel.y + 270, .w = 112, .h = 36 },
        .cancel_all = .{ .x = x + 120, .y = panel.y + 270, .w = 104, .h = 36 },
        .clear = .{ .x = x + inner - 120, .y = panel.y + 270, .w = 120, .h = 36 },
        .list = .{ .x = panel.x + 8, .y = panel.y + list_top, .w = panel.w - 16, .h = rows * job_height },
        .warning_y = panel.y + 250,
    };
}

pub fn bounds(a: *const App) Rect {
    return geometry(a).panel;
}

fn jobRect(g: Geometry, row: usize) Rect {
    return .{ .x = g.list.x, .y = g.list.y + @as(i32, @intCast(row)) * job_height, .w = g.list.w, .h = job_height };
}

/// The button at the right of an export's row: Cancel while it runs, Show after.
fn jobButton(row: Rect) Rect {
    return .{ .x = row.x + row.w - 44, .y = row.y + 10, .w = 32, .h = 32 };
}

/// Why the chosen file type can't hold the chosen codecs, if it can't.
pub fn mismatch(path: []const u8, video: project.VideoCodec, audio: project.AudioCodec) ?[]const u8 {
    const container = settings_mod.Container.ofPath(path) orelse return null;
    if (container.fits(video, audio)) return null;
    return switch (container) {
        .mp4 => "MP4 files can't hold ProRes video or FLAC sound. Choose a .mov or .mkv file, or other codecs.",
        .mov => "QuickTime files can't hold Opus sound. Choose AAC, FLAC, or MP3, or an .mkv file.",
        .webm => "WebM files hold VP9 or AV1 video with Opus sound. Choose those codecs, or an .mkv file.",
        .mkv => null,
    };
}

pub fn hit(a: *const App, x: i32, y: i32) ?Hit {
    const panel = &a.export_panel;
    const g = geometry(a);
    // An open list of options sits above everything else.
    if (panel.video.opened) return if (panel.video.hit(panel.video.popup(g.video, a.height - 8), x, y)) |i| .{ .video_option = i } else null;
    if (panel.audio.opened) return if (panel.audio.hit(panel.audio.popup(g.audio, a.height - 8), x, y)) |i| .{ .audio_option = i } else null;
    if (!g.panel.contains(x, y)) return null;
    if (g.change_path.contains(x, y)) return .change_path;
    if (g.video.contains(x, y)) return .video;
    if (g.audio.contains(x, y)) return .audio;
    if (g.quality.contains(x, y)) {
        for ([_]bool{ false, true }) |up| if (ui.NumberField.stepRect(g.quality, up).contains(x, y)) return .{ .quality_step = up };
        return .quality;
    }
    if (g.start.contains(x, y)) return .start;
    if (g.cancel_all.contains(x, y)) return .cancel_all;
    if (g.clear.contains(x, y)) return .clear;
    const jobs = a.exports.jobs.items;
    for (0..@min(visible_jobs, jobs.len -| panel.scroll)) |row| {
        const i = panel.scroll + row;
        if (!jobButton(jobRect(g, row)).contains(x, y)) continue;
        return if (jobs[i].state == .running) .{ .cancel_job = i } else .{ .show_job = i };
    }
    return .panel;
}

/// The pointer's shape at (x, y) in the panel: a hand over buttons that
/// respond, an I-beam over the quality field. Null outside the panel.
pub fn pointerShape(a: *const App, x: i32, y: i32) ?cursors.Shape {
    const h = hit(a, x, y) orelse return null;
    return switch (h) {
        .change_path, .video, .audio, .quality_step, .cancel_job, .show_job => .pointer,
        .quality => .text,
        .start => if (startable(a)) .pointer else .default,
        .cancel_all => if (a.exports.running() > 0) .pointer else .default,
        .clear => if (a.exports.jobs.items.len > a.exports.running()) .pointer else .default,
        .video_option, .audio_option, .panel => .default,
    };
}

/// What the exports' scrollbar scrolls.
pub fn barView(a: *const App) ui.Scrollbar.View {
    const g = geometry(a);
    return .{ .r = g.list, .content = @intCast(a.exports.jobs.items.len * job_height), .offset = @floatFromInt(a.export_panel.scroll * job_height) };
}

/// Scrolls the exports to the one nearest `pixels` down.
pub fn scrollTo(a: *App, pixels: i32) void {
    const most = a.exports.jobs.items.len -| visible_jobs;
    a.export_panel.scroll = @min(most, @as(usize, @intCast(@divTrunc(@max(0, pixels) + job_height / 2, job_height))));
}

// --- Changes -----------------------------------------------------------------

/// Writes the panel's codecs and quality to the project, keeping its path.
fn save(a: *App) void {
    const p = a.currentProject() orelse return;
    // Writing the file replaces the project, path included, so keep a copy.
    const path = app_mod.allocator.dupe(u8, p.output.path) catch return;
    defer app_mod.allocator.free(path);
    setExport(a, path);
}

/// Writes `path` with the panel's codecs and quality to the project.
pub fn setExport(a: *App, path: []const u8) void {
    const panel = &a.export_panel;
    const doc = &(a.doc orelse return);
    const quality: u8 = @intFromFloat(panel.quality.range.value);
    doc.setExport(path, @fromBackingInt(@intCast(panel.video.selected)), @fromBackingInt(@intCast(panel.audio.selected)), quality) catch |err| return a.explain(err);
    a.projectChanged();
}

fn startable(a: *const App) bool {
    const p = a.currentProject() orelse return false;
    return p.timeline.duration() > 0 and !a.exports.writing(p.output.path) and mismatch(p.output.path, p.output.video, p.output.audio) == null;
}

fn activate(a: *App, target: Hit) void {
    const panel = &a.export_panel;
    switch (target) {
        .change_path => a.showDialog(.export_path),
        .video => {
            panel.focus = .video;
            panel.video.open();
        },
        .audio => {
            panel.focus = .audio;
            panel.audio.open();
        },
        .quality => panel.focus = .quality,
        .quality_step => |up| {
            panel.focus = .quality;
            panel.quality.adjust(up);
            save(a);
        },
        .start => {
            panel.focus = .start;
            a.startExport();
        },
        .cancel_all => a.exports.cancelAll(),
        .clear => {
            a.exports.clearFinished();
            panel.scroll = 0;
            panel.job = 0;
        },
        .cancel_job => |i| Exports.cancel(a.exports.jobs.items[i]),
        .show_job => |i| showInFolder(a, a.exports.jobs.items[i]),
        .video_option => |i| if (panel.video.commit(i)) save(a),
        .audio_option => |i| if (panel.audio.commit(i)) save(a),
        .panel => {},
    }
}

/// Opens the folder holding an export's file in the system's file manager.
fn showInFolder(a: *App, job: *const Job) void {
    const dir = std.fs.path.dirname(job.path) orelse return;
    const url = std.fmt.allocPrintSentinel(app_mod.allocator, "file://{s}", .{dir}, 0) catch return;
    defer app_mod.allocator.free(url);
    if (!s.SDL_OpenURL(url.ptr)) a.say(true, "Couldn't open {s}", .{dir});
}

// --- Input -------------------------------------------------------------------

/// Runs a control an assistive technology activated, by its index in
/// `accessibility.ids.export_panel_ids`.
pub fn act(a: *App, index: usize) void {
    const e = @import("../accessibility.zig").ids.export_panel_ids;
    const panel = &a.export_panel;
    if (!panel.open) return;
    const jobs = a.exports.jobs.items.len;
    const target: ?Hit = switch (index) {
        e.change_path => .change_path,
        e.video => .video,
        e.audio => .audio,
        e.quality => .quality,
        e.start => if (startable(a)) .start else null,
        e.cancel_all => .cancel_all,
        e.clear => .clear,
        e.video_option...e.video_option + video_options.len - 1 => .{ .video_option = index - e.video_option },
        e.audio_option...e.audio_option + audio_options.len - 1 => .{ .audio_option = index - e.audio_option },
        else => blk: {
            if (index < e.job or index >= e.job + 2 * jobs) break :blk null;
            const i = (index - e.job) / 2;
            break :blk if ((index - e.job) % 2 == 0) Hit{ .cancel_job = i } else Hit{ .show_job = i };
        },
    };
    if (target) |t| activate(a, t);
}

/// A press while the panel is open. Outside it, the panel closes; the press
/// does nothing else, except on the Export button, which closes it too.
pub fn press(a: *App, x: i32, y: i32) void {
    const target = hit(a, x, y) orelse {
        a.export_panel.close();
        return;
    };
    // A press outside an open list closes the list first.
    if (a.export_panel.video.opened or a.export_panel.audio.opened) {
        a.export_panel.video.cancel();
        a.export_panel.audio.cancel();
        if (target != .video_option and target != .audio_option) return;
    }
    if (target == .start and !startable(a)) return;
    activate(a, target);
}

pub fn motion(a: *App, x: i32, y: i32) bool {
    const now = hit(a, x, y);
    const changed = !std.meta.eql(now, a.export_panel.hover);
    a.export_panel.hover = now;
    return changed;
}

pub fn wheel(a: *App, steps: f32) void {
    const panel = &a.export_panel;
    panel.bar.show();
    const most = a.exports.jobs.items.len -| visible_jobs;
    if (steps < 0) panel.scroll = @min(most, panel.scroll + 1) else panel.scroll -|= 1;
}

fn stops(a: *const App) usize {
    return @backingInt(Focus.job) + a.exports.jobs.items.len;
}

fn position(panel: *const ExportPanel) usize {
    return @backingInt(panel.focus) + if (panel.focus == .job) panel.job else 0;
}

fn moveTo(a: *App, at: usize) void {
    const panel = &a.export_panel;
    const job_start = @backingInt(Focus.job);
    if (at >= job_start) {
        panel.focus = .job;
        panel.job = at - job_start;
        // Keep the export in view.
        if (panel.job < panel.scroll) panel.scroll = panel.job;
        if (panel.job >= panel.scroll + visible_jobs) panel.scroll = panel.job + 1 - visible_jobs;
    } else panel.focus = @fromBackingInt(@intCast(at));
}

pub fn key(a: *App, code: s.SDL_Keycode, mods: u16) void {
    const panel = &a.export_panel;
    const shift = mods & s.SDL_KMOD_SHIFT != 0;
    const outcome: form.Outcome = switch (panel.focus) {
        .video => form.selectKey(&panel.video, code),
        .audio => form.selectKey(&panel.audio, code),
        .quality => form.numberKey(&panel.quality, code, mods),
        else => .ignored,
    };
    switch (outcome) {
        .changed => return save(a),
        .handled, .submit => return,
        .ignored => {},
    }
    switch (code) {
        s.SDLK_ESCAPE => panel.close(),
        s.SDLK_TAB => {
            const n = stops(a);
            var at = position(panel);
            // Skip buttons that can't be used now.
            for (0..n) |_| {
                at = (at + if (shift) n - 1 else 1) % n;
                if (usable(a, at)) break;
            }
            moveTo(a, at);
        },
        s.SDLK_UP, s.SDLK_DOWN => if (panel.focus == .job) {
            const jobs = a.exports.jobs.items.len;
            if (jobs > 0) moveTo(a, @backingInt(Focus.job) + if (code == s.SDLK_UP) panel.job -| 1 else @min(jobs - 1, panel.job + 1));
        },
        else => if (form.activates(code)) {
            const target: ?Hit = switch (panel.focus) {
                .change_path => .change_path,
                .start => if (startable(a)) .start else null,
                .cancel_all => .cancel_all,
                .clear => .clear,
                .job => if (panel.job < a.exports.jobs.items.len) (if (a.exports.jobs.items[panel.job].state == .running) Hit{ .cancel_job = panel.job } else Hit{ .show_job = panel.job }) else null,
                else => null,
            };
            if (target) |t| activate(a, t);
        },
    }
}

fn usable(a: *const App, at: usize) bool {
    if (at >= @backingInt(Focus.job)) return true;
    return switch (@as(Focus, @fromBackingInt(@intCast(at)))) {
        .start => startable(a),
        .cancel_all => a.exports.running() > 0,
        .clear => a.exports.jobs.items.len > a.exports.running(),
        else => true,
    };
}

pub fn text(a: *App, bytes: []const u8) void {
    if (a.export_panel.focus == .quality) a.export_panel.quality.insert(bytes);
}

/// Keeps the card of exports in step with the pointer: it opens after resting
/// half a second on the Export button, and stays while the pointer is on it.
pub fn updateCard(a: *App, now: u64) bool {
    const panel = &a.export_panel;
    const button = @import("../draw.zig").controlRect(a, .export_project);
    const over_button = button.contains(a.pointer[0], a.pointer[1]);
    const over_card = panel.card.open and cardRect(a).contains(a.pointer[0], a.pointer[1]);
    const listed = a.exports.jobs.items.len > 0;
    return panel.card.update(now, !panel.open and listed and (over_button or over_card), false, 500, 120);
}

// --- Drawing -----------------------------------------------------------------

fn stateText(buffer: []u8, job: *const Job) []const u8 {
    return switch (job.state) {
        .running => std.fmt.bufPrint(buffer, "{d}%", .{@as(u32, @intFromFloat(@round(job.fraction() * 100)))}) catch "",
        .done => "Done",
        .cancelled => "Cancelled",
        .failed => "Failed",
    };
}

/// One export: its name and state, a bar while it runs, and why it failed.
fn drawJob(a: *const App, c: Canvas, row: Rect, job: *const Job, focused: bool, hovered_button: bool, with_button: bool) void {
    const t = a.theme;
    if (focused) c.rounded(row, 8, ui.blend(t.panel, t.raised, 0.7));
    const right = if (with_button) row.x + row.w - 52 else row.x + row.w - 12;
    var state_buffer: [16]u8 = undefined;
    const state = stateText(&state_buffer, job);
    const state_width = c.measure(state);
    var name_buffer: [256]u8 = undefined;
    c.text(row.x + 12, row.y + 7, ui.fitText(c, job.name, right - state_width - 12 - (row.x + 12), &name_buffer), t.ink);
    c.text(right - state_width, row.y + 7, state, if (job.state == .failed) t.error_ink else t.muted);
    const detail = Rect{ .x = row.x + 12, .y = row.y + 32, .w = right - row.x - 12, .h = 6 };
    switch (job.state) {
        .running => (ui.Progress{ .fraction = job.fraction() }).draw(c, detail, t),
        .failed => {
            var why: [256]u8 = undefined;
            c.typeAt(detail.x, detail.y - 4, ui.fitText(c, job.failure(), detail.w, &why), t.error_ink, 12, false);
        },
        .done, .cancelled => {
            var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
            // Text measures at 14 px, and this line is 12 px.
            c.typeAt(detail.x, detail.y - 4, form.fitPath(c, std.fs.path.dirname(job.path) orelse "", @divTrunc(detail.w * 14, 12), &dir_buffer), t.muted, 12, false);
        },
    }
    if (!with_button) return;
    const b = jobButton(row);
    const running = job.state == .running;
    const icon = if (running) ui.Icon.lucide.x else ui.Icon.lucide.folder_open;
    (ui.Button{ .label = if (running) "Cancel" else "Show in folder", .icon = icon, .label_hidden = true, .subdued = true }).drawQuiet(c, b, t, if (hovered_button) 0.8 else 0);
}

pub fn draw(a: *const App, c: Canvas) void {
    const panel = &a.export_panel;
    if (!panel.open) return drawCard(a, c);
    const t = a.theme;
    const p = a.currentProject() orelse return;
    const g = geometry(a);
    const keyboard = a.keyboard_focus;
    c.shadow(g.panel, 12, 16, 6, t);
    c.rounded(g.panel, 12, t.panel);
    c.typeAt(g.panel.x + 20, g.panel.y + 16, "Export", t.ink, 16, false);
    var length_buffer: [32]u8 = undefined;
    const length = std.fmt.bufPrint(&length_buffer, "{s} long", .{a.timecode(p.timeline.duration())}) catch "";
    c.typeAt(g.panel.x + g.panel.w - 20 - @divTrunc(c.measure(length) * 13, 14), g.panel.y + 19, length, t.muted, 13, false);

    c.typeAt(g.path.x, g.path.y - 22, "File", t.muted, 13, false);
    form.pathBox(c, g.path, p.output.path, t);
    if (keyboard and panel.focus == .change_path) form.focusRing(c, g.change_path, 8, t);
    (ui.Button{ .label = "Change…", .secondary = true }).draw(c, g.change_path, t, false);

    c.typeAt(g.video.x, g.video.y - 22, "Video", t.muted, 13, false);
    c.typeAt(g.audio.x, g.audio.y - 22, "Sound", t.muted, 13, false);
    panel.video.draw(c, g.video, t, keyboard and panel.focus == .video, if (std.meta.eql(panel.hover, Hit.video)) 1 else 0);
    panel.audio.draw(c, g.audio, t, keyboard and panel.focus == .audio, if (std.meta.eql(panel.hover, Hit.audio)) 1 else 0);

    c.typeAt(g.quality.x, g.quality.y - 22, "Quality", t.muted, 13, false);
    if (panel.focus == .quality) form.focusRing(c, g.quality, 8, t);
    // The − and + buttons show their backgrounds under the pointer.
    var steps: [2]f32 = .{ 0, 0 };
    if (panel.hover) |h| if (h == .quality_step) {
        steps[@intFromBool(h.quality_step)] = 1;
    };
    panel.quality.drawHovered(c, g.quality, t, panel.focus == .quality, &steps);
    c.typeAt(g.quality.x + g.quality.w + 14, g.quality.y + 11, "0 is best; 18 to 28 suits most videos", t.muted, 12, false);

    if (mismatch(p.output.path, p.output.video, p.output.audio)) |problem| {
        var buffer: [256]u8 = undefined;
        c.typeAt(g.path.x, g.warning_y, ui.fitText(c, problem, g.panel.w - 40, &buffer), t.error_ink, 12, false);
    } else if (a.exports.writing(p.output.path)) {
        c.typeAt(g.path.x, g.warning_y, "This file is being exported now.", t.muted, 12, false);
    }

    const running = a.exports.running();
    const finished = a.exports.jobs.items.len - running;
    if (keyboard and panel.focus == .start) form.focusRing(c, g.start, 8, t);
    (ui.Button{ .label = "Export", .disabled = !startable(a) }).draw(c, g.start, t, false);
    if (keyboard and panel.focus == .cancel_all) form.focusRing(c, g.cancel_all, 8, t);
    (ui.Button{ .label = if (running > 1) "Cancel all" else "Cancel", .secondary = true, .disabled = running == 0 }).draw(c, g.cancel_all, t, false);
    if (keyboard and panel.focus == .clear) form.focusRing(c, g.clear, 6, t);
    (ui.Button{ .label = "Clear finished", .disabled = finished == 0 }).drawQuiet(c, g.clear, t, if (std.meta.eql(panel.hover, Hit.clear) and finished > 0) 0.8 else 0);

    const jobs = a.exports.jobs.items;
    if (jobs.len > 0) c.fill(.{ .x = g.panel.x + 20, .y = g.list.y - 14, .w = g.panel.w - 40, .h = 1 }, ui.blend(t.panel, t.muted, 0.25));
    for (0..@min(visible_jobs, jobs.len -| panel.scroll)) |row| {
        const i = panel.scroll + row;
        const r = jobRect(g, row);
        const hovered = if (panel.hover) |h| switch (h) {
            .cancel_job, .show_job => |j| j == i,
            else => false,
        } else false;
        drawJob(a, c, r, jobs[i], keyboard and panel.focus == .job and panel.job == i, hovered, true);
    }
    scrollbars.drawBar(a, c, .exports);
    // Lists of options open over everything else.
    if (panel.video.opened) panel.video.drawPopup(c, panel.video.popup(g.video, a.height - 8), t);
    if (panel.audio.opened) panel.audio.drawPopup(c, panel.audio.popup(g.audio, a.height - 8), t);
}

fn cardRect(a: *const App) Rect {
    const button = @import("../draw.zig").controlRect(a, .export_project);
    const jobs = a.exports.jobs.items.len;
    const rows: i32 = @intCast(@max(1, @min(jobs, 6)));
    const w = 320;
    return .{ .x = @max(8, button.x + button.w - w), .y = button.y + button.h + 8, .w = w, .h = 16 + rows * job_height };
}

/// The card of exports shown while the pointer rests on the Export button.
fn drawCard(a: *const App, c: Canvas) void {
    if (!a.export_panel.card.open) return;
    const t = a.theme;
    const r = cardRect(a);
    c.shadow(r, 10, 12, 4, t);
    c.rounded(r, 10, t.panel);
    const jobs = a.exports.jobs.items;
    for (jobs[0..@min(jobs.len, 6)], 0..) |job, row| {
        drawJob(a, c, .{ .x = r.x + 4, .y = r.y + 8 + @as(i32, @intCast(row)) * job_height, .w = r.w - 8, .h = job_height }, job, false, false, false);
    }
}

/// Draws the Export button: an icon, inside a ring of all running exports' progress.
pub fn drawButton(a: *const App, c: Canvas, r: Rect) void {
    const t = a.theme;
    const running = a.exports.running() > 0;
    const down = a.press == .export_project;
    (ui.Button{ .label = "Export", .icon = ui.Icon.lucide.upload, .label_hidden = true, .down = down or a.export_panel.open }).draw(c, r, t, false);
    if (!running) return;
    // The button's face is the accent, so the ring takes the colors drawn on it.
    const on_face = if (down or a.export_panel.open) t.ink else t.on_accent;
    const face = if (down or a.export_panel.open) t.panel else t.accent;
    const size = r.h - 4;
    const ring = Rect{ .x = r.x + @divTrunc(r.w - size, 2), .y = r.y + 2, .w = size, .h = size };
    c.rounded(.{ .x = ring.x - 1, .y = ring.y - 1, .w = ring.w + 2, .h = ring.h + 2 }, @divTrunc(ring.w + 2, 2), face);
    c.ring(ring, a.exports.fraction(), 2, ui.blend(face, on_face, 0.25), on_face);
    c.icon(ui.Icon.lucide.upload, .{ .x = ring.x + @divTrunc(ring.w - 14, 2), .y = ring.y + @divTrunc(ring.h - 14, 2), .w = 14, .h = 14 }, on_face);
}
