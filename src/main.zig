const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const access = @import("chezui-atspi");
const layout = @import("layout.zig");
const s = backend.c;
const Canvas = backend.Canvas;
const Rect = ui.Rect;
const Region = layout.Region;

const tracks = [_][:0]const u8{ "V2", "V1", "A1", "A2" };
const fps = 24;

/// Editor state. The project is empty until media import exists.
const App = struct {
    width: i32 = 1280,
    height: i32 = 800,
    theme: ui.Theme = ui.Theme.dark,
    focus: Region = .media,
    /// Focus rings show only after keyboard navigation, as on desktop platforms.
    keyboard_focus: bool = false,
    track: usize = 1,
    playhead: u64 = 0,
    press: ?Region = null,

    fn view(a: App) layout.Layout {
        return layout.Layout.of(a.width, a.height);
    }

    fn key(a: *App, code: s.SDL_Keycode, shift: bool) bool {
        switch (code) {
            s.SDLK_TAB, s.SDLK_F6 => a.focus = a.focus.next(shift),
            s.SDLK_UP, s.SDLK_DOWN => {
                if (a.focus != .timeline) return false;
                a.track = if (code == s.SDLK_UP) a.track -| 1 else @min(a.track + 1, tracks.len - 1);
            },
            else => return false,
        }
        a.keyboard_focus = true;
        return true;
    }

    /// Track lanes, below the panel header and the time ruler.
    fn trackRow(a: App, i: usize) Rect {
        const t = a.view().timeline;
        return .{ .x = t.x + 8, .y = t.y + 40 + 28 + @as(i32, @intCast(i)) * 40, .w = t.w - 16, .h = 36 };
    }

    fn release(a: *App, x: i32, y: i32) void {
        const region = a.view().regionAt(x, y);
        defer a.press = null;
        if (region == null or region != a.press) return;
        a.focus = region.?;
        a.keyboard_focus = false;
        if (region.? == .timeline) for (0..tracks.len) |i| if (a.trackRow(i).contains(x, y)) {
            a.track = i;
        };
    }

    fn draw(a: App, c: Canvas) void {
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
                .media => (ui.Empty{ .title = "No media", .description = "Import clips to start editing." }).draw(clipped, body, t),
                .inspector => (ui.Empty{ .title = "Nothing selected", .description = "Select a clip to see its properties." }).draw(clipped, body, t),
                .viewer => a.drawViewer(clipped, body),
                .timeline => a.drawTimeline(clipped),
            }
        }
    }

    fn drawViewer(a: App, c: Canvas, body: Rect) void {
        const t = a.theme;
        const frame = layout.fitFrame(.{ .x = body.x + 12, .y = body.y, .w = body.w - 24, .h = body.h - 48 });
        c.rounded(frame, 4, 0x000000);
        c.center(frame, "No clip", 0x8c8c8c);
        var buffer: [16]u8 = undefined;
        c.center(.{ .x = body.x, .y = body.y + body.h - 44, .w = body.w, .h = 36 }, layout.timecode(&buffer, a.playhead, fps), t.ink);
    }

    fn drawTimeline(a: App, c: Canvas) void {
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
        // The playhead spans the ruler and every lane.
        const x = lanes_x + @as(i32, @intCast(a.playhead * pixels_per_second / fps));
        const bottom = a.trackRow(tracks.len - 1);
        // Its handle sits in the tick row, below the labels.
        c.rounded(.{ .x = x - 5, .y = r.y + 54, .w = 11, .h = 10 }, 3, t.ink);
        c.fill(.{ .x = x, .y = r.y + 60, .w = 1, .h = bottom.y + bottom.h - (r.y + 60) }, t.ink);
    }
};

/// Mirrors the editor's panels and tracks on the Linux accessibility bus.
const Accessibility = struct {
    tree: access.Tree,
    panels: [4]*access.Node = undefined,
    tracks: [tracks.len]*access.Node = undefined,
    list: *access.Node = undefined,

    const track_id = 10;

    fn init(app: *App) Accessibility {
        var a = Accessibility{ .tree = access.Tree.init("cutl1ne", "Untitled project", activate, app) };
        if (!a.tree.available) return a;
        const descriptions = [_][:0]const u8{ "No media. Import clips to start editing.", "No clip", "Nothing selected. Select a clip to see its properties.", "Empty sequence" };
        for (std.enums.values(Region), 0..) |region, i| {
            a.panels[i] = access.add(a.tree.window, .{ .name = region.title(), .role = .tab_panel, .disabled = false, .focused = false }, @intCast(i + 1));
            access.chez_description(a.panels[i], descriptions[i]);
        }
        a.list = access.add(a.panels[3], .{ .name = "Tracks", .role = .list_box, .disabled = false, .focused = false }, 0);
        for (tracks, 0..) |name, i| a.tracks[i] = access.add(a.list, .{ .name = name, .role = .option, .disabled = false, .focused = false, .selected = false }, @intCast(track_id + i));
        return a;
    }

    fn sync(a: *Accessibility, app: *const App, window_focused: bool) void {
        if (!a.tree.available) return;
        for (std.enums.values(Region), 0..) |region, i| {
            access.update(a.panels[i], .{ .name = region.title(), .role = .tab_panel, .disabled = false, .focused = window_focused and app.focus == region and !(region == .timeline) });
        }
        for (tracks, 0..) |name, i| {
            access.update(a.tracks[i], .{ .name = name, .role = .option, .disabled = false, .selected = i == app.track, .focused = window_focused and app.focus == .timeline and i == app.track });
        }
    }

    fn activate(ptr: *anyopaque, id: c_uint) callconv(.c) bool {
        const app: *App = @ptrCast(@alignCast(ptr));
        if (id < track_id or id >= track_id + tracks.len) return false;
        app.track = id - track_id;
        app.focus = .timeline;
        var event = std.mem.zeroes(s.SDL_Event);
        event.type = s.SDL_EVENT_USER;
        _ = s.SDL_PushEvent(&event);
        return true;
    }
};

fn systemTheme() ui.Theme {
    return if (s.SDL_GetSystemTheme() == s.SDL_SYSTEM_THEME_LIGHT) ui.Theme.light else ui.Theme.dark;
}

const usage =
    \\Usage: cutl1ne [--smoke]
    \\       cutl1ne --capture OUTPUT WIDTH HEIGHT [dark|light] [SCALE]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const capture = args.len >= 2 and std.mem.eql(u8, args[1], "--capture");
    const smoke = args.len == 2 and std.mem.eql(u8, args[1], "--smoke");
    if ((capture and args.len < 5) or (!capture and !smoke and args.len > 1)) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    var app = App{};
    var density: f32 = 1;
    if (capture) {
        app.width = try std.fmt.parseInt(i32, args[3], 10);
        app.height = try std.fmt.parseInt(i32, args[4], 10);
        if (args.len >= 7) density = try std.fmt.parseFloat(f32, args[6]);
    }

    if (!s.SDL_Init(s.SDL_INIT_VIDEO)) return backend.fail();
    defer s.SDL_Quit();
    if (!s.TTF_Init()) return backend.fail();
    defer s.TTF_Quit();
    const surface = try backend.Surface.init(.{ .title = "cutl1ne", .width = app.width, .height = app.height, .min_width = layout.min_width, .min_height = layout.min_height, .font_path = s.SDL_getenv("CUTL1NE_FONT") });
    defer surface.deinit();
    var canvas = surface.canvas();
    std.debug.print("Renderer: {s}, rounded shader: {}\n", .{ surface.rendererName(), surface.shader != null });

    app.theme = systemTheme();
    if (capture and args.len >= 6) app.theme = if (std.mem.eql(u8, args[5], "light")) ui.Theme.light else ui.Theme.dark;

    if (smoke or capture) {
        var pw: c_int = 0;
        var ph: c_int = 0;
        _ = s.SDL_GetRenderOutputSize(surface.renderer, &pw, &ph);
        canvas.density = density;
        app.width = @intFromFloat(@as(f32, @floatFromInt(pw)) / density);
        app.height = @intFromFloat(@as(f32, @floatFromInt(ph)) / density);
        _ = s.SDL_SetRenderScale(surface.renderer, density, density);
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
    while (true) {
        if (dirty) {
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
        // Frames are drawn only after events that change what is visible.
        var event: s.SDL_Event = undefined;
        if (accessibility.tree.available) {
            while (true) {
                access.chez_atspi_dispatch();
                if (s.SDL_WaitEventTimeout(&event, 32)) break;
            }
        } else if (!s.SDL_WaitEvent(&event)) return backend.fail();
        switch (event.type) {
            s.SDL_EVENT_QUIT => return 0,
            s.SDL_EVENT_KEY_DOWN => dirty = app.key(event.key.key, event.key.mod & s.SDL_KMOD_SHIFT != 0),
            s.SDL_EVENT_MOUSE_BUTTON_DOWN => if (event.button.button == s.SDL_BUTTON_LEFT and s.SDL_ConvertEventToRenderCoordinates(surface.renderer, &event)) {
                app.press = app.view().regionAt(@intFromFloat(event.button.x), @intFromFloat(event.button.y));
            },
            s.SDL_EVENT_MOUSE_BUTTON_UP => if (event.button.button == s.SDL_BUTTON_LEFT and s.SDL_ConvertEventToRenderCoordinates(surface.renderer, &event)) {
                app.release(@intFromFloat(event.button.x), @intFromFloat(event.button.y));
                dirty = true;
            },
            s.SDL_EVENT_SYSTEM_THEME_CHANGED => {
                app.theme = systemTheme();
                dirty = true;
            },
            s.SDL_EVENT_WINDOW_EXPOSED, s.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED, s.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED, s.SDL_EVENT_WINDOW_FOCUS_GAINED, s.SDL_EVENT_WINDOW_FOCUS_LOST, s.SDL_EVENT_USER => dirty = true,
            else => {},
        }
    }
}

test {
    _ = layout;
}
