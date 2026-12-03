const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const access = @import("chezui-atspi");
const layout = @import("layout.zig");
const media = @import("media/library.zig");
const s = backend.c;
const Canvas = backend.Canvas;
const Rect = ui.Rect;
const Region = layout.Region;

const tracks = [_][:0]const u8{ "V2", "V1", "A1", "A2" };
const fps = 24;

/// Familiar names for common codecs; others keep FFmpeg's short name.
fn codecName(id: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "h264", "H.264" },        .{ "hevc", "HEVC" },     .{ "av1", "AV1" },     .{ "vp8", "VP8" },
        .{ "vp9", "VP9" },           .{ "prores", "ProRes" }, .{ "dnxhd", "DNxHD" }, .{ "mpeg2video", "MPEG-2" },
        .{ "mjpeg", "Motion JPEG" }, .{ "aac", "AAC" },       .{ "mp3", "MP3" },     .{ "opus", "Opus" },
        .{ "vorbis", "Vorbis" },     .{ "flac", "FLAC" },     .{ "ac3", "AC-3" },    .{ "eac3", "E-AC-3" },
        .{ "alac", "ALAC" },
    };
    for (names) |pair| if (std.mem.eql(u8, id, pair[0])) return pair[1];
    if (std.mem.startsWith(u8, id, "pcm_")) return "PCM";
    return id;
}

/// Clip properties shown in the Inspector, formatted once per change.
const Properties = struct {
    entries: [6]ui.PropertyList.Entry = undefined,
    count: usize = 0,
    text: [6][96]u8 = undefined,

    fn add(self: *Properties, label: [:0]const u8, comptime format: []const u8, args: anytype) void {
        const value = std.fmt.bufPrintSentinel(&self.text[self.count], format, args, 0) catch "…";
        self.entries[self.count] = .{ .label = label, .value = value };
        self.count += 1;
    }

    /// Fills the entries in place: their values point into `text`, so the
    /// struct must not be copied afterwards.
    fn fill(p: *Properties, clip: *const media.Clip) void {
        p.count = 0;
        const info = &clip.info;
        const rate = info.fps();
        var buffer: [32]u8 = undefined;
        const frames: u64 = @intFromFloat(@round(@as(f64, @floatFromInt(@max(info.duration_us, 0))) / 1e6 * (if (rate > 0) rate else fps)));
        p.add("Duration", "{s}", .{layout.timecode(&buffer, frames, if (rate > 0) @intFromFloat(@round(rate)) else fps)});
        if (info.has_video != 0) {
            p.add("Resolution", "{d} × {d}", .{ info.width, info.height });
            if (rate > 0) {
                if (@abs(rate - @round(rate)) < 0.005) p.add("Frame rate", "{d} fps", .{@as(u32, @intFromFloat(@round(rate)))}) else p.add("Frame rate", "{d:.3} fps", .{rate});
            }
            p.add("Video", "{s}", .{codecName(info.videoCodec())});
        }
        if (info.has_audio != 0) {
            const channels = switch (info.channels) {
                1 => "Mono",
                2 => "Stereo",
                else => "Multichannel",
            };
            const khz = @as(f64, @floatFromInt(info.sample_rate)) / 1000;
            if (@mod(info.sample_rate, 1000) == 0) p.add("Audio", "{s}, {s}, {d} kHz", .{ codecName(info.audioCodec()), channels, @divTrunc(info.sample_rate, 1000) }) else p.add("Audio", "{s}, {s}, {d:.1} kHz", .{ codecName(info.audioCodec()), channels, khz });
        }
        const dir_end = std.mem.lastIndexOfScalar(u8, clip.path, '/') orelse 0;
        p.add("Folder", "{s}", .{if (dir_end == 0) "/" else clip.path[0..dir_end]});
    }
};

const App = struct {
    width: i32 = 1280,
    height: i32 = 800,
    theme: ui.Theme = ui.Theme.dark,
    focus: Region = .media,
    /// Focus rings show only after keyboard navigation, as on desktop platforms.
    keyboard_focus: bool = false,
    track: usize = 1,
    playhead: u64 = 0,
    library: media.Library,
    bin: ui.ListBox = .{ .name = "Media files", .row_height = 56 },
    import_button: ui.Button = .{ .label = "Import" },
    /// Files being dragged over the window are imported on drop.
    dropping: bool = false,
    dropped: std.ArrayList([]u8) = .empty,
    hover_clip: ?usize = null,
    /// Where the current left-button press began.
    press: ?Press = null,
    import_event: u32,
    /// Wakes the event loop after an accessibility action changes state. Registered
    /// rather than SDL_EVENT_USER, which SDL hands out as the first registered type.
    wake_event: u32,
    reduced_motion: bool = false,

    const Press = struct { region: ?Region, part: ?usize };

    fn view(a: *const App) layout.Layout {
        return layout.Layout.of(a.width, a.height);
    }
    fn importRect(a: *const App) Rect {
        const r = a.view().media;
        return .{ .x = r.x + r.w - 92, .y = r.y + 6, .w = 84, .h = 28 };
    }
    fn binRect(a: *const App) Rect {
        const r = a.view().media;
        return .{ .x = r.x + 4, .y = r.y + 40, .w = r.w - 8, .h = r.h - 44 };
    }
    fn selectedClip(a: *const App) ?*const media.Clip {
        const i = a.bin.selected orelse return null;
        return &a.library.clips.items[i];
    }

    /// Opens the system file picker. Chosen files arrive as an import event.
    fn openImportDialog(a: *App, window: *s.SDL_Window) void {
        const filters = [_]s.SDL_DialogFileFilter{
            .{ .name = "Video and audio", .pattern = "mp4;mov;mkv;webm;avi;m4v;mxf;mts;mp3;wav;aac;flac;m4a;ogg;opus" },
            .{ .name = "All files", .pattern = "*" },
        };
        s.SDL_ShowOpenFileDialog(onFilesChosen, @ptrFromInt(a.import_event), window, &filters, filters.len, null, true);
    }

    /// Runs on whichever thread SDL chooses; posts copies of the paths to the UI thread.
    fn onFilesChosen(userdata: ?*anyopaque, files: [*c]const [*c]const u8, _: c_int) callconv(.c) void {
        if (files == null) return;
        var paths: std.ArrayList([]u8) = .empty;
        var i: usize = 0;
        while (files[i] != null) : (i += 1) {
            const copy = std.heap.c_allocator.dupe(u8, std.mem.span(files[i])) catch continue;
            paths.append(std.heap.c_allocator, copy) catch std.heap.c_allocator.free(copy);
        }
        if (paths.items.len == 0) return paths.deinit(std.heap.c_allocator);
        const owned = std.heap.c_allocator.create(std.ArrayList([]u8)) catch return;
        owned.* = paths;
        var event = std.mem.zeroes(s.SDL_Event);
        event.type = @intCast(@intFromPtr(userdata));
        event.user.data1 = owned;
        _ = s.SDL_PushEvent(&event);
    }

    fn import(a: *App, paths: []const []const u8) void {
        const before = a.library.clips.items.len;
        _ = a.library.import(paths) catch |err| std.log.err("import failed: {t}", .{err});
        a.bin.setCount(a.library.clips.items.len);
        // Select the first new file when nothing was selected.
        if (a.bin.selected == null and a.library.clips.items.len > before) a.bin.select(a.binRect(), before);
    }

    fn key(a: *App, code: s.SDL_Keycode, mods: u16, window: *s.SDL_Window) bool {
        const shift = mods & s.SDL_KMOD_SHIFT != 0;
        const ctrl = mods & s.SDL_KMOD_CTRL != 0;
        switch (code) {
            s.SDLK_TAB, s.SDLK_F6 => a.focus = a.focus.next(shift),
            s.SDLK_I => {
                if (!ctrl) return false;
                a.openImportDialog(window);
                return true;
            },
            s.SDLK_UP, s.SDLK_DOWN, s.SDLK_PAGEUP, s.SDLK_PAGEDOWN, s.SDLK_HOME, s.SDLK_END => switch (a.focus) {
                .timeline => {
                    if (code != s.SDLK_UP and code != s.SDLK_DOWN) return false;
                    a.track = if (code == s.SDLK_UP) a.track -| 1 else @min(a.track + 1, tracks.len - 1);
                },
                .media => a.bin.key(a.binRect(), switch (code) {
                    s.SDLK_UP => .up,
                    s.SDLK_DOWN => .down,
                    s.SDLK_PAGEUP => .page_up,
                    s.SDLK_PAGEDOWN => .page_down,
                    s.SDLK_HOME => .home,
                    else => .end,
                }),
                else => return false,
            },
            s.SDLK_RETURN, s.SDLK_SPACE => {
                // With an empty bin, the Import button is the Media panel's only action.
                if (a.focus != .media or a.library.clips.items.len != 0) return false;
                a.openImportDialog(window);
            },
            else => return false,
        }
        a.keyboard_focus = true;
        return true;
    }

    fn pressAt(a: *const App, x: i32, y: i32) Press {
        const region = a.view().regionAt(x, y);
        if (region == .media) {
            if (a.importRect().contains(x, y)) return .{ .region = region, .part = 1000 };
            if (a.bin.hit(a.binRect(), x, y)) |i| return .{ .region = region, .part = i };
        }
        if (region == .timeline) for (0..tracks.len) |i| if (a.trackRow(i).contains(x, y)) return .{ .region = region, .part = i };
        return .{ .region = region, .part = null };
    }

    /// A click acts only when the press and the release land on the same target.
    fn release(a: *App, x: i32, y: i32, window: *s.SDL_Window) void {
        const pressed = a.press orelse return;
        a.press = null;
        a.import_button.down = false;
        const target = a.pressAt(x, y);
        if (!std.meta.eql(pressed, target)) return;
        const region = target.region orelse return;
        a.focus = region;
        a.keyboard_focus = false;
        const part = target.part orelse return;
        switch (region) {
            .media => if (part == 1000) a.openImportDialog(window) else a.bin.select(a.binRect(), part),
            .timeline => a.track = part,
            else => {},
        }
    }

    fn trackRow(a: *const App, i: usize) Rect {
        const t = a.view().timeline;
        return .{ .x = t.x + 8, .y = t.y + 40 + 28 + @as(i32, @intCast(i)) * 40, .w = t.w - 16, .h = 36 };
    }

    fn draw(a: *const App, c: Canvas) void {
        const t = a.theme;
        const l = a.view();
        c.color(t.background);
        _ = s.SDL_RenderClear(c.renderer);
        c.typeAt(18, 13, "cutl1ne", t.ink, 17, false);
        c.text(112, 15, "Untitled project", t.muted);

        for (std.enums.values(Region)) |region| {
            const r = l.rect(region);
            if (a.keyboard_focus and a.focus == region) c.rounded(.{ .x = r.x - 2, .y = r.y - 2, .w = r.w + 4, .h = r.h + 4 }, 12, t.ring);
            c.rounded(r, 10, t.panel);
            c.text(r.x + 14, r.y + 11, region.title(), if (a.focus == region) t.ink else t.muted);
            const body = Rect{ .x = r.x, .y = r.y + 40, .w = r.w, .h = r.h - 40 };
            const clipped = c.clipTo(r);
            defer clipped.unclip(c);
            switch (region) {
                .media => a.drawMedia(clipped, r, body),
                .inspector => a.drawInspector(clipped, body),
                .viewer => a.drawViewer(clipped, body),
                .timeline => a.drawTimeline(clipped),
            }
        }
    }

    fn drawMedia(a: *const App, c: Canvas, panel: Rect, body: Rect) void {
        const t = a.theme;
        a.import_button.draw(c, a.importRect(), t, false);
        if (a.dropping) {
            // Drag-over state: an outlined drop zone across the whole panel body.
            const zone = Rect{ .x = body.x + 8, .y = body.y + 4, .w = body.w - 16, .h = body.h - 12 };
            c.rounded(zone, 10, t.ring);
            c.rounded(.{ .x = zone.x + 2, .y = zone.y + 2, .w = zone.w - 4, .h = zone.h - 4 }, 8, ui.blend(t.panel, t.raised, 0.5));
            (ui.Empty{ .title = "Drop to import", .description = "Video and audio files are added to the project." }).draw(c, zone, t);
            return;
        }
        if (a.library.clips.items.len == 0) {
            (ui.Empty{ .title = "No media", .description = "Drop files here, or press Ctrl+I." }).draw(c, body, t);
            return;
        }
        _ = panel;
        const area = a.binRect();
        const list = c.clipTo(area);
        defer list.unclip(c);
        const range = a.bin.visible(area);
        for (range[0]..range[1]) |i| {
            const clip = &a.library.clips.items[i];
            const row = a.bin.rowRect(area, i);
            a.bin.drawRow(list, row, t, a.bin.selected == i, a.keyboard_focus and a.focus == .media, a.hover_clip == i);
            const thumb = Rect{ .x = row.x + 12, .y = row.y + 8, .w = 72, .h = 40 };
            list.rounded(thumb, 4, 0x000000);
            if (clip.poster) |texture| list.image(texture, layout.fitInside(thumb, clip.info.poster_width, clip.info.poster_height)) else if (clip.state == .ready and clip.info.has_video == 0) list.centerSized(thumb, "Audio", 0x8c8c8c, 11);
            const text_x = thumb.x + thumb.w + 12;
            const row_text = list.clipTo(.{ .x = text_x, .y = row.y, .w = row.x + row.w - text_x - 8, .h = row.h });
            defer row_text.unclip(list);
            row_text.text(text_x, row.y + 8, clip.name(), t.ink);
            var buffer: [48]u8 = undefined;
            const detail: []const u8 = switch (clip.state) {
                .reading => "Reading…",
                .failed => "Can't read this file",
                .ready => if (clip.info.has_video != 0) blk: {
                    var d: [16]u8 = undefined;
                    break :blk std.fmt.bufPrint(&buffer, "{s}  ·  {d} × {d}", .{ media.shortDuration(&d, clip.info.duration_us), clip.info.width, clip.info.height }) catch "";
                } else media.shortDuration(&buffer, clip.info.duration_us),
            };
            row_text.typeAt(text_x, row.y + 29, detail, if (clip.state == .failed) t.error_ink else t.muted, 12, false);
        }
        a.bin.drawScrollbar(list, area, t);
    }

    fn drawInspector(a: *const App, c: Canvas, body: Rect) void {
        const t = a.theme;
        const clip = a.selectedClip() orelse {
            (ui.Empty{ .title = "Nothing selected", .description = "Select a clip to see its properties." }).draw(c, body, t);
            return;
        };
        switch (clip.state) {
            .reading => (ui.Empty{ .title = "Reading file…", .description = clip.name() }).draw(c, body, t),
            .failed => (ui.Empty{ .title = "Can't read this file", .description = "It has no video or audio that cutl1ne can open." }).draw(c, body, t),
            .ready => {
                c.text(body.x + 14, body.y + 4, clip.name(), t.ink);
                var props = Properties{};
                props.fill(clip);
                (ui.PropertyList{ .entries = props.entries[0..props.count] }).draw(c, .{ .x = body.x + 14, .y = body.y + 36, .w = body.w - 28, .h = body.h - 44 }, t);
            },
        }
    }

    fn drawViewer(a: *const App, c: Canvas, body: Rect) void {
        const t = a.theme;
        const frame = layout.fitFrame(.{ .x = body.x + 12, .y = body.y, .w = body.w - 24, .h = body.h - 48 });
        c.rounded(frame, 4, 0x000000);
        const clip = a.selectedClip();
        if (clip) |selected| {
            if (selected.poster) |texture| c.image(texture, layout.fitInside(frame, selected.info.poster_width, selected.info.poster_height)) else c.center(frame, if (selected.state == .reading) "Reading…" else if (selected.info.has_audio != 0) "Audio only" else "No picture", 0x8c8c8c);
        } else c.center(frame, "No clip", 0x8c8c8c);
        var position: [16]u8 = undefined;
        var length: [16]u8 = undefined;
        var line: [40]u8 = undefined;
        const now = layout.timecode(&position, a.playhead, fps);
        const label = if (clip) |selected| std.fmt.bufPrintSentinel(&line, "{s}  /  {s}", .{ now, layout.timecode(&length, @intCast(@divTrunc(@max(selected.info.duration_us, 0) * fps, 1_000_000)), fps) }, 0) catch now else now;
        c.center(.{ .x = body.x, .y = body.y + body.h - 44, .w = body.w, .h = 36 }, label, t.ink);
    }

    fn drawTimeline(a: *const App, c: Canvas) void {
        const t = a.theme;
        const r = a.view().timeline;
        const lanes_x = r.x + 8 + 72;
        const pixels_per_second = 24;
        // Ruler: a tick each second and a label every five.
        var second: i32 = 0;
        while (lanes_x + second * pixels_per_second < r.x + r.w - 8) : (second += 1) {
            const x = lanes_x + second * pixels_per_second;
            const major = @mod(second, 5) == 0;
            c.fill(.{ .x = x, .y = r.y + 40 + (if (major) @as(i32, 15) else 20), .w = 1, .h = if (major) 9 else 4 }, ui.blend(t.panel, t.muted, 0.6));
            if (major) {
                var buffer: [8]u8 = undefined;
                const label = std.fmt.bufPrintSentinel(&buffer, "{d:0>2}:{d:0>2}", .{ @as(u32, @intCast(@divTrunc(second, 60))), @as(u32, @intCast(@mod(second, 60))) }, 0) catch unreachable;
                c.typeAt(x + 4, r.y + 36, label, t.muted, 11, false);
            }
        }
        for (tracks, 0..) |name, i| {
            const row = a.trackRow(i);
            const selected = i == a.track;
            const head = Rect{ .x = row.x, .y = row.y, .w = 64, .h = row.h };
            c.rounded(head, 6, if (selected) t.raised else ui.blend(t.panel, t.background, 0.4));
            c.center(head, name, if (selected) t.ink else t.muted);
            if (selected and a.keyboard_focus and a.focus == .timeline) c.pill(.{ .x = head.x + 6, .y = head.y + 9, .w = 3, .h = head.h - 18 }, t.ring);
            c.rounded(.{ .x = lanes_x, .y = row.y, .w = row.x + row.w - lanes_x, .h = row.h }, 6, ui.blend(t.panel, t.background, if (selected) 0.55 else 0.3));
        }
        // The playhead spans the ruler and every lane; its handle sits in the tick row.
        const x = lanes_x + @as(i32, @intCast(a.playhead * pixels_per_second / fps));
        const bottom = a.trackRow(tracks.len - 1);
        c.rounded(.{ .x = x - 5, .y = r.y + 54, .w = 11, .h = 10 }, 3, t.ink);
        c.fill(.{ .x = x, .y = r.y + 60, .w = 1, .h = bottom.y + bottom.h - (r.y + 60) }, t.ink);
    }
};

/// Mirrors the editor on the Linux accessibility bus.
const Accessibility = struct {
    tree: access.Tree,
    panels: [4]*access.Node = undefined,
    tracks: [tracks.len]*access.Node = undefined,
    track_list: *access.Node = undefined,
    import: *access.Node = undefined,
    bin: *access.Node = undefined,
    clips: std.ArrayList(*access.Node) = .empty,
    properties: std.ArrayList(*access.Node) = .empty,
    /// The clip and state the Inspector's nodes describe.
    shown: ?struct { id: u32, ready: bool } = null,

    const import_id = 20;
    const track_id = 30;
    const clip_id = 100;

    fn init(app: *App) Accessibility {
        var a = Accessibility{ .tree = access.Tree.init("cutl1ne", "Untitled project", activate, app) };
        if (!a.tree.available) return a;
        for (std.enums.values(Region), 0..) |region, i| a.panels[i] = access.add(a.tree.window, .{ .name = region.title(), .role = .tab_panel, .disabled = false, .focused = false }, @intCast(i + 1));
        a.import = access.add(a.panels[0], app.import_button.node(false), import_id);
        a.bin = access.add(a.panels[0], app.bin.node(), 0);
        a.track_list = access.add(a.panels[3], .{ .name = "Tracks", .role = .list_box, .disabled = false, .focused = false }, 0);
        for (tracks, 0..) |name, i| a.tracks[i] = access.add(a.track_list, .{ .name = name, .role = .option, .disabled = false, .focused = false, .selected = false }, @intCast(track_id + i));
        return a;
    }

    fn clipDescription(clip: *const media.Clip, buffer: []u8) [:0]const u8 {
        return switch (clip.state) {
            .reading => "Reading",
            .failed => "Can't read this file",
            .ready => blk: {
                var d: [16]u8 = undefined;
                const length = media.shortDuration(&d, clip.info.duration_us);
                break :blk (if (clip.info.has_video != 0) std.fmt.bufPrintSentinel(buffer, "{s}, {d} × {d}", .{ length, clip.info.width, clip.info.height }, 0) else std.fmt.bufPrintSentinel(buffer, "{s}, audio", .{length}, 0)) catch "";
            },
        };
    }

    fn sync(a: *Accessibility, app: *const App, window_focused: bool) void {
        if (!a.tree.available) return;
        const alloc = std.heap.c_allocator;
        const empty = app.library.clips.items.len == 0;
        access.chez_description(a.panels[0], if (empty) "No media. Drop files here, or press Control+I." else "");
        for (std.enums.values(Region), 0..) |region, i| {
            // Panels with a focusable child report focus on that child instead.
            const owns_focus = switch (region) {
                .timeline => false,
                .media => empty,
                else => true,
            };
            access.update(a.panels[i], .{ .name = region.title(), .role = .tab_panel, .disabled = false, .focused = window_focused and app.focus == region and owns_focus });
        }
        for (tracks, 0..) |name, i| access.update(a.tracks[i], .{ .name = name, .role = .option, .disabled = false, .selected = i == app.track, .focused = window_focused and app.focus == .timeline and i == app.track });

        // Media files: one option per clip, rebuilt when the count changes.
        const clips = app.library.clips.items;
        if (a.clips.items.len != clips.len) {
            for (a.clips.items) |node| access.remove(a.bin, node);
            a.clips.clearRetainingCapacity();
            for (clips, 0..) |*clip, i| {
                const node = access.add(a.bin, app.bin.child(i, clip.name(), false), @intCast(clip_id + i));
                a.clips.append(alloc, node) catch break;
            }
        }
        for (clips[0..a.clips.items.len], a.clips.items, 0..) |*clip, node, i| {
            access.update(node, app.bin.child(i, clip.name(), window_focused and app.focus == .media));
            var buffer: [64]u8 = undefined;
            access.chez_description(node, clipDescription(clip, &buffer));
        }

        // Inspector: one label per property of the selected, readable clip.
        const clip = app.selectedClip();
        const want: ?@TypeOf(a.shown.?) = if (clip) |c| .{ .id = c.id, .ready = c.state == .ready } else null;
        if (!std.meta.eql(want, a.shown)) {
            for (a.properties.items) |node| access.remove(a.panels[2], node);
            a.properties.clearRetainingCapacity();
            a.shown = want;
            if (clip) |c| if (c.state == .ready) {
                var props = Properties{};
                props.fill(c);
                for (props.entries[0..props.count]) |entry| {
                    var name: [160]u8 = undefined;
                    const node = access.add(a.panels[2], .{ .name = ui.PropertyList.entryName(entry, &name), .role = .label, .disabled = false, .focused = false }, 0);
                    a.properties.append(alloc, node) catch break;
                }
            };
        }
    }

    fn activate(ptr: *anyopaque, id: c_uint) callconv(.c) bool {
        const app: *App = @ptrCast(@alignCast(ptr));
        if (id == import_id) {
            pending_import_dialog = true;
        } else if (id >= track_id and id < track_id + tracks.len) {
            app.track = id - track_id;
            app.focus = .timeline;
        } else if (id >= clip_id and id < clip_id + app.library.clips.items.len) {
            app.bin.select(app.binRect(), id - clip_id);
            app.focus = .media;
        } else return false;
        var event = std.mem.zeroes(s.SDL_Event);
        event.type = app.wake_event;
        _ = s.SDL_PushEvent(&event);
        return true;
    }
};

/// Set by the accessibility action; the dialog must open from the event loop.
var pending_import_dialog = false;

fn systemTheme() ui.Theme {
    return if (s.SDL_GetSystemTheme() == s.SDL_SYSTEM_THEME_LIGHT) ui.Theme.light else ui.Theme.dark;
}

const usage =
    \\Usage: cutl1ne [FILE...]
    \\       cutl1ne --smoke
    \\       cutl1ne --capture OUTPUT WIDTH HEIGHT [dark|light] [SCALE] [FILE...]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const capture = args.len >= 2 and std.mem.eql(u8, args[1], "--capture");
    const smoke = args.len == 2 and std.mem.eql(u8, args[1], "--smoke");
    if (capture and args.len < 5) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    const files: []const [:0]const u8 = if (capture) args[@min(args.len, 7)..] else if (smoke) &.{} else args[1..];
    for (files) |file| if (std.mem.startsWith(u8, file, "--")) {
        std.debug.print("{s}", .{usage});
        return 2;
    };

    if (!s.SDL_Init(s.SDL_INIT_VIDEO)) return backend.fail();
    defer s.SDL_Quit();
    if (!s.TTF_Init()) return backend.fail();
    defer s.TTF_Quit();

    var app = App{ .library = media.Library.init(std.heap.c_allocator), .import_event = s.SDL_RegisterEvents(1), .wake_event = s.SDL_RegisterEvents(1) };
    defer app.library.deinit();
    var density: f32 = 1;
    if (capture) {
        app.width = try std.fmt.parseInt(i32, args[3], 10);
        app.height = try std.fmt.parseInt(i32, args[4], 10);
        if (args.len >= 7) density = try std.fmt.parseFloat(f32, args[6]);
    }
    const surface = try backend.Surface.init(.{ .title = "cutl1ne", .width = app.width, .height = app.height, .min_width = layout.min_width, .min_height = layout.min_height, .font_path = s.SDL_getenv("CUTL1NE_FONT") });
    defer surface.deinit();
    var canvas = surface.canvas();
    std.debug.print("Renderer: {s}, rounded shader: {}\n", .{ surface.rendererName(), surface.shader != null });
    app.theme = systemTheme();
    if (capture and args.len >= 6) app.theme = if (std.mem.eql(u8, args[5], "light")) ui.Theme.light else ui.Theme.dark;
    const motion = s.SDL_getenv("CUTL1NE_REDUCED_MOTION");
    app.reduced_motion = motion != null and std.mem.eql(u8, std.mem.span(motion), "1");

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(std.heap.c_allocator);
    for (files) |file| try paths.append(std.heap.c_allocator, file);
    app.import(paths.items);

    if (smoke or capture) {
        // Captures wait for every file to be read so the frame shows final content.
        var pending = app.library.clips.items.len;
        while (pending > 0) {
            var event: s.SDL_Event = undefined;
            if (!s.SDL_WaitEventTimeout(&event, 10_000)) return error.MediaTimeout;
            if (app.library.finish(surface.renderer, &event) != null) pending -= 1;
        }
        var pw: c_int = 0;
        var ph: c_int = 0;
        _ = s.SDL_GetRenderOutputSize(surface.renderer, &pw, &ph);
        canvas.density = density;
        app.width = @intFromFloat(@as(f32, @floatFromInt(pw)) / density);
        app.height = @intFromFloat(@as(f32, @floatFromInt(ph)) / density);
        _ = s.SDL_SetRenderScale(surface.renderer, density, density);
        _ = app.bin.advance(app.binRect(), 0, true);
        app.draw(canvas);
        if (capture) {
            const frame = s.SDL_RenderReadPixels(surface.renderer, null) orelse return backend.fail();
            defer s.SDL_DestroySurface(frame);
            if (!s.SDL_SavePNG(frame, args[2].ptr)) return backend.fail();
            std.debug.print("Captured {d}x{d}: {s}\n", .{ pw, ph, args[2] });
        } else _ = s.SDL_RenderPresent(surface.renderer);
        return 0;
    }

    var accessibility = Accessibility.init(&app);
    defer accessibility.tree.deinit();
    var dirty = true;
    var animating = false;
    var previous = s.SDL_GetTicks();
    while (true) {
        const now = s.SDL_GetTicks();
        animating = app.bin.advance(app.binRect(), now - previous, app.reduced_motion);
        previous = now;
        if (dirty or animating) {
            var pw: c_int = 0;
            var ph: c_int = 0;
            _ = s.SDL_GetRenderOutputSize(surface.renderer, &pw, &ph);
            canvas.density = @max(1, s.SDL_GetWindowDisplayScale(surface.window));
            app.width = @intFromFloat(@as(f32, @floatFromInt(pw)) / canvas.density);
            app.height = @intFromFloat(@as(f32, @floatFromInt(ph)) / canvas.density);
            _ = s.SDL_SetRenderScale(surface.renderer, canvas.density, canvas.density);
            app.draw(canvas);
            _ = s.SDL_RenderPresent(surface.renderer);
            accessibility.sync(&app, s.SDL_GetWindowFlags(surface.window) & s.SDL_WINDOW_INPUT_FOCUS != 0);
            dirty = false;
        }
        if (pending_import_dialog) {
            pending_import_dialog = false;
            app.openImportDialog(surface.window);
        }
        // Frames are drawn only while something moves or after events that change what is visible.
        var event: s.SDL_Event = undefined;
        if (animating) {
            if (accessibility.tree.available) access.chez_atspi_dispatch();
            if (!s.SDL_WaitEventTimeout(&event, 12)) continue;
        } else if (accessibility.tree.available) {
            while (true) {
                access.chez_atspi_dispatch();
                if (s.SDL_WaitEventTimeout(&event, 32)) break;
            }
        } else if (!s.SDL_WaitEvent(&event)) return backend.fail();
        if (!animating) previous = s.SDL_GetTicks();

        if (app.library.finish(surface.renderer, &event) != null) {
            dirty = true;
            continue;
        }
        if (event.type == app.wake_event) {
            dirty = true;
            continue;
        }
        if (event.type == app.import_event) {
            const chosen: *std.ArrayList([]u8) = @ptrCast(@alignCast(event.user.data1));
            app.import(@ptrCast(chosen.items));
            for (chosen.items) |path| std.heap.c_allocator.free(path);
            chosen.deinit(std.heap.c_allocator);
            std.heap.c_allocator.destroy(chosen);
            dirty = true;
            continue;
        }
        switch (event.type) {
            s.SDL_EVENT_QUIT => return 0,
            s.SDL_EVENT_KEY_DOWN => dirty = app.key(event.key.key, event.key.mod, surface.window),
            s.SDL_EVENT_MOUSE_BUTTON_DOWN => if (event.button.button == s.SDL_BUTTON_LEFT and s.SDL_ConvertEventToRenderCoordinates(surface.renderer, &event)) {
                const x: i32 = @intFromFloat(event.button.x);
                const y: i32 = @intFromFloat(event.button.y);
                app.press = app.pressAt(x, y);
                if (app.importRect().contains(x, y)) app.import_button.begin();
                dirty = true;
            },
            s.SDL_EVENT_MOUSE_BUTTON_UP => if (event.button.button == s.SDL_BUTTON_LEFT and s.SDL_ConvertEventToRenderCoordinates(surface.renderer, &event)) {
                app.release(@intFromFloat(event.button.x), @intFromFloat(event.button.y), surface.window);
                dirty = true;
            },
            s.SDL_EVENT_MOUSE_MOTION => if (s.SDL_ConvertEventToRenderCoordinates(surface.renderer, &event)) {
                const over = app.bin.hit(app.binRect(), @intFromFloat(event.motion.x), @intFromFloat(event.motion.y));
                dirty = dirty or !std.meta.eql(over, app.hover_clip);
                app.hover_clip = over;
            },
            s.SDL_EVENT_WINDOW_MOUSE_LEAVE => {
                dirty = app.hover_clip != null;
                app.hover_clip = null;
            },
            s.SDL_EVENT_MOUSE_WHEEL => if (s.SDL_ConvertEventToRenderCoordinates(surface.renderer, &event) and app.binRect().contains(@intFromFloat(event.wheel.mouse_x), @intFromFloat(event.wheel.mouse_y))) {
                app.bin.wheel(app.binRect(), event.wheel.y);
            },
            s.SDL_EVENT_DROP_BEGIN => {
                app.dropping = true;
                dirty = true;
            },
            s.SDL_EVENT_DROP_FILE => if (event.drop.data) |data| {
                const copy = std.heap.c_allocator.dupe(u8, std.mem.span(data)) catch continue;
                app.dropped.append(std.heap.c_allocator, copy) catch std.heap.c_allocator.free(copy);
            },
            s.SDL_EVENT_DROP_COMPLETE => {
                app.dropping = false;
                app.import(@ptrCast(app.dropped.items));
                for (app.dropped.items) |path| std.heap.c_allocator.free(path);
                app.dropped.clearRetainingCapacity();
                dirty = true;
            },
            s.SDL_EVENT_SYSTEM_THEME_CHANGED => {
                app.theme = systemTheme();
                dirty = true;
            },
            s.SDL_EVENT_WINDOW_EXPOSED, s.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED, s.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED, s.SDL_EVENT_WINDOW_FOCUS_GAINED, s.SDL_EVENT_WINDOW_FOCUS_LOST => dirty = true,
            else => {},
        }
    }
}

test {
    _ = layout;
    _ = media;
    _ = @import("project/project.zig");
    _ = @import("timeline/model.zig");
    _ = @import("project/edit.zig");
    _ = @import("media/stream.zig");
    _ = @import("render/compose.zig");
    _ = @import("project/document.zig");
    _ = @import("code_editor.zig");
    _ = @import("engine/playback.zig");
}

test "clip properties format the probe results" {
    var path = "/media/Interview A.mp4".*;
    var clip = media.Clip{ .id = 1, .path = path[0..path.len :0] };
    clip.state = .ready;
    clip.info = .{ .duration_us = 12_000_000, .has_video = 1, .has_audio = 1, .width = 1920, .height = 1080, .fps_num = 30000, .fps_den = 1001, .channels = 2, .sample_rate = 48000 };
    @memcpy(clip.info.video_codec[0..4], "h264");
    @memcpy(clip.info.audio_codec[0..3], "aac");
    var props = Properties{};
    props.fill(&clip);
    const values = [_][]const u8{ "00:00:12:00", "1920 × 1080", "29.970 fps", "H.264", "AAC, Stereo, 48 kHz", "/media" };
    try std.testing.expectEqual(values.len, props.count);
    for (values, props.entries[0..props.count]) |want, entry| try std.testing.expectEqualStrings(want, entry.value);
    clip.info.sample_rate = 44100;
    @memcpy(clip.info.audio_codec[0..9], "pcm_s16le");
    props.fill(&clip);
    try std.testing.expectEqualStrings("PCM, Stereo, 44.1 kHz", props.entries[4].value);
}
