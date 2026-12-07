const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const access = @import("chezui-atspi");
const s = backend.c;
const layout = @import("layout.zig");
const windows = @import("windows.zig");
const group = @import("timeline/group.zig");
const model = @import("timeline/model.zig");
const project = @import("project/project.zig");
const document = @import("project/document.zig");
const compose = @import("render/compose.zig");
const Engine = @import("engine/playback.zig").Engine;
const tv = @import("ui/timeline_view.zig");
const viewer_edit = @import("ui/viewer_edit.zig");
const form = @import("ui/form.zig");
const lut_panel = @import("ui/lut_panel.zig");
const draw = @import("draw.zig");
const app_mod = @import("app.zig");
const accessibility = @import("accessibility.zig");
const Settings = @import("settings.zig").Settings;
const keymap = @import("keymap.zig");
const export_panel = @import("ui/export_panel.zig");
const scrollbars = @import("ui/scrollbars.zig");
const settings_window = @import("ui/settings_window.zig");
const shortcut = @import("shortcut.zig");
const Cursors = @import("ui/cursors.zig").Cursors;
const App = app_mod.App;
const Control = app_mod.Control;
const Region = layout.Region;
const Rect = ui.Rect;
const allocator = app_mod.allocator;

const usage =
    \\Usage: cutl1ne [PROJECT.c1]           Open the editor
    \\       cutl1ne new PROJECT.c1         Create a project
    \\       cutl1ne check PROJECT.c1       Report errors in a project
    \\       cutl1ne render PROJECT.c1      Export a project without the editor
    \\       cutl1ne import PROJECT.c1 FILE...  Add media files to a project
    \\       cutl1ne --capture OUTPUT WIDTH HEIGHT [dark|light] [SCALE] [PROJECT.c1] [FRAME]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len >= 2 and std.mem.eql(u8, args[1], "new")) return cliNew(args);
    if (args.len >= 2 and std.mem.eql(u8, args[1], "check")) return cliCheck(args);
    if (args.len >= 2 and std.mem.eql(u8, args[1], "render")) return cliRender(args);
    if (args.len >= 2 and std.mem.eql(u8, args[1], "import")) return cliImport(args);
    const capture = args.len >= 2 and std.mem.eql(u8, args[1], "--capture");
    const smoke = args.len == 2 and std.mem.eql(u8, args[1], "--smoke");
    if ((capture and args.len < 5) or (!capture and !smoke and (args.len > 2 or (args.len == 2 and std.mem.startsWith(u8, args[1], "-"))))) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    return runEditor(args, capture, smoke);
}

// --- Command line ------------------------------------------------------------

fn cliNew(args: []const [:0]const u8) u8 {
    if (args.len != 3 or !std.mem.endsWith(u8, args[2], project.extension)) {
        std.debug.print("Usage: cutl1ne new PROJECT.c1\n", .{});
        return 2;
    }
    if (!s.SDL_Init(0)) return 1;
    defer s.SDL_Quit();
    // New projects start from the defaults in Settings.
    var settings = Settings.load(allocator);
    defer settings.deinit();
    const export_path = settings.exportPath(allocator, std.fs.path.stem(args[2])) catch return 1;
    defer allocator.free(export_path);
    document.create(allocator, args[2], settings.projectDefaults(export_path)) catch {
        std.debug.print("Couldn't create {s}; it may already exist.\n", .{args[2]});
        return 1;
    };
    std.debug.print("Created {s}, with luau-lsp definitions beside it.\n", .{args[2]});
    return 0;
}

fn cliCheck(args: []const [:0]const u8) u8 {
    if (args.len != 3) {
        std.debug.print("Usage: cutl1ne check PROJECT.c1\n", .{});
        return 2;
    }
    if (!s.SDL_Init(0)) return 1;
    defer s.SDL_Quit();
    var doc = document.Document.open(allocator, args[2]) catch {
        std.debug.print("Couldn't read {s}.\n", .{args[2]});
        return 1;
    };
    defer doc.deinit();
    if (doc.problem) |problem| {
        std.debug.print("{s}\n", .{problem});
        return 1;
    }
    const p = doc.current.?;
    var buffer: [16]u8 = undefined;
    std.debug.print("{s}: {d} media files, {d} tracks, {s} long.\n", .{ doc.fileName(), p.media.len, p.timeline.tracks.items.len, model.formatTime(&buffer, p.timeline.duration(), p.rate) });
    return 0;
}

fn cliImport(args: []const [:0]const u8) u8 {
    if (args.len < 4) {
        std.debug.print("Usage: cutl1ne import PROJECT.c1 FILE...\n", .{});
        return 2;
    }
    if (!s.SDL_Init(0)) return 1;
    defer s.SDL_Quit();
    var project_path: [std.c.PATH_MAX]u8 = undefined;
    const resolved = std.c.realpath(args[2], &project_path) orelse {
        std.debug.print("Couldn't find {s}.\n", .{args[2]});
        return 1;
    };
    var doc = document.Document.open(allocator, std.mem.span(resolved)) catch {
        std.debug.print("Couldn't read {s}.\n", .{args[2]});
        return 1;
    };
    defer doc.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }
    for (args[3..]) |file| {
        var buffer: [std.c.PATH_MAX]u8 = undefined;
        const full = std.c.realpath(file, &buffer) orelse {
            std.debug.print("Couldn't find {s}.\n", .{file});
            return 1;
        };
        paths.append(allocator, allocator.dupe(u8, std.mem.span(full)) catch return 1) catch return 1;
    }
    const added = doc.addMedia(paths.items) catch |err| {
        if (doc.problem) |problem| std.debug.print("{s}\n", .{problem}) else std.debug.print("Couldn't add the files: {t}\n", .{err});
        return 1;
    };
    std.debug.print("Added {d} file{s} to {s}.\n", .{ added, if (added == 1) "" else "s", doc.fileName() });
    return 0;
}

fn cliRender(args: []const [:0]const u8) u8 {
    if (args.len != 3) {
        std.debug.print("Usage: cutl1ne render PROJECT.c1\n", .{});
        return 2;
    }
    if (!s.SDL_Init(0)) return 1;
    defer s.SDL_Quit();
    var doc = document.Document.open(allocator, args[2]) catch {
        std.debug.print("Couldn't read {s}.\n", .{args[2]});
        return 1;
    };
    defer doc.deinit();
    if (doc.problem) |problem| {
        std.debug.print("{s}\n", .{problem});
        return 1;
    }
    const p = doc.current.?;
    var snapshot = compose.Snapshot.fromProject(allocator, &p, p.timeline) catch return 1;
    defer snapshot.deinit();
    const settings = app_mod.exportSettings(p.output) catch return 1;
    defer allocator.free(settings.path);
    var progress = compose.Progress{};
    var message: [256]u8 = @splat(0);
    const Watch = struct {
        fn run(pr: *compose.Progress, done: *std.atomic.Value(bool)) void {
            var last: u32 = 0;
            while (!done.load(.monotonic)) {
                const total = pr.total.load(.monotonic);
                const now = pr.done.load(.monotonic);
                if (total > 0 and now * 10 / total != last) {
                    last = now * 10 / total;
                    std.debug.print("{d}%\n", .{last * 10});
                }
                s.SDL_Delay(100);
            }
        }
    };
    var done = std.atomic.Value(bool).init(false);
    const watch = std.Thread.spawn(.{}, Watch.run, .{ &progress, &done }) catch null;
    compose.exportTimeline(allocator, &snapshot, settings, &progress, &message) catch |err| {
        done.store(true, .monotonic);
        if (watch) |t| t.join();
        std.debug.print("Export failed: {s}\n", .{if (message[0] != 0) std.mem.sliceTo(&message, 0) else @errorName(err)});
        return 1;
    };
    done.store(true, .monotonic);
    if (watch) |t| t.join();
    std.debug.print("Exported {s}\n", .{p.output.path});
    return 0;
}

// --- Editor ------------------------------------------------------------------

fn upload(app: *App, frame: @import("engine/playback.zig").Frame) void {
    const renderer = app.rendererFor(app.hostOf(.viewer));
    if (app.texture == null or app.texture_size[0] != frame.width or app.texture_size[1] != frame.height) {
        if (app.texture) |t| s.SDL_DestroyTexture(t);
        app.texture = s.SDL_CreateTexture(renderer, s.SDL_PIXELFORMAT_RGBA32, s.SDL_TEXTUREACCESS_STREAMING, @intCast(frame.width), @intCast(frame.height));
        if (app.texture) |t| _ = s.SDL_SetTextureScaleMode(t, s.SDL_SCALEMODE_LINEAR);
        app.texture_size = .{ frame.width, frame.height };
    }
    if (app.texture) |t| _ = s.SDL_UpdateTexture(t, null, frame.pixels.ptr, @intCast(frame.width * 4));
    app.texture_frame = frame.t;
    // The LUT creator previews the frame the viewer shows.
    if (app.shown(.lut)) app.lut_creator.take(frame.pixels, frame.width, frame.height);
}

fn runEditor(args: []const [:0]const u8, capture: bool, smoke: bool) !u8 {
    if (!s.SDL_Init(s.SDL_INIT_VIDEO | s.SDL_INIT_AUDIO)) {
        // Without audio, the editor still works silently.
        if (!s.SDL_Init(s.SDL_INIT_VIDEO)) return backend.fail();
    }
    defer s.SDL_Quit();
    if (!s.TTF_Init()) return backend.fail();
    defer s.TTF_Quit();
    const first = s.SDL_RegisterEvents(4);
    const events = app_mod.Events{ .dialog = first, .wake = first + 1, .frame = first + 2, .exported = first + 3 };
    accessibility.Accessibility.wake_event = events.wake;
    const engine = try Engine.create(allocator, events.frame);
    defer engine.destroy();
    var app = App.init(events, engine);
    defer app.deinit();

    var density: f32 = 1;
    var capture_frame: ?i64 = null;
    var project_arg: ?[]const u8 = if (!capture and !smoke and args.len == 2) args[1] else null;
    if (capture) {
        app.width = try std.fmt.parseInt(i32, args[3], 10);
        app.height = try std.fmt.parseInt(i32, args[4], 10);
        if (args.len >= 7) density = try std.fmt.parseFloat(f32, args[6]);
        if (args.len >= 8) project_arg = args[7];
        if (args.len >= 9) capture_frame = try std.fmt.parseInt(i64, args[8], 10);
    }
    const surface = try backend.Surface.init(.{ .title = "cutl1ne", .width = app.width, .height = app.height, .min_width = layout.min_width, .min_height = layout.min_height, .font_path = s.SDL_getenv("CUTL1NE_FONT"), .titlebar = .integrated });
    defer surface.deinit();
    // Before the main window closes: panels' own windows, and every picture.
    defer app.closeWindows();
    app.window = surface.window;
    app.surface = surface;
    // On macOS the traffic lights sit on the header's center line, and the header moves the window.
    surface.placeWindowControls(16, @divTrunc(layout.header_height, 2));
    if (surface.windowControls()) |bounds| app.window_controls.bounds = bounds;
    surface.dragWith(&app, draggable);
    var canvas = surface.canvas();
    std.debug.print("Renderer: {s}, rounded shader: {}\n", .{ surface.rendererName(), surface.shader != null });
    app.applyAppearance();
    if (capture and args.len >= 6) app.theme = if (std.mem.eql(u8, args[5], "light")) ui.Theme.light else ui.Theme.dark;
    const reduced = s.SDL_getenv("CUTL1NE_REDUCED_MOTION");
    app.reduced_motion = reduced != null and std.mem.eql(u8, std.mem.span(reduced), "1");
    // Captures and smoke tests show the list but don't add to it, and use the
    // default panel arrangement so they look the same everywhere.
    app.loadRecent(!(capture or smoke));
    if (!(capture or smoke)) {
        app.loadSettings(true);
        app.loadDock(true);
        app.loadPlayback(true);
        app.loadWindows();
    }
    if (project_arg) |path| app.openProject(path);

    if (smoke or capture) return renderOnce(&app, surface, &canvas, density, capture_frame, if (capture) args[2] else null);

    var acc = accessibility.Accessibility.init(&app);
    defer acc.tree.deinit();
    var cursors = Cursors.init();
    defer cursors.deinit();
    var dirty = true;
    var previous = s.SDL_GetTicks();
    var checked_file: u64 = 0;
    // Prints how far each presented frame trails the newest pointer motion in it,
    // and where the frame's time went.
    const trace_input = s.SDL_getenv("CUTL1NE_TRACE_INPUT") != null;
    var newest_motion_ns: u64 = 0;
    var traced_events: u32 = 0;
    var handle_ns: u64 = 0;
    while (true) {
        const now = s.SDL_GetTicks();
        var animating = app.bin.advance(draw.binRect(&app), now - previous, app.reduced_motion);
        if (app.recent_list.advance(draw.recentRect(&app), now - previous, app.reduced_motion)) animating = true;
        if (app.dock.advance(app.heldPanel(), now - previous, app.reduced_motion)) animating = true;
        if (app.settings_window.advance(now - previous, app.reduced_motion)) animating = true;
        if (scrollbars.advance(&app, now - previous, app.reduced_motion)) animating = true;
        const reveal = app.window_controls.reveal.value;
        if (app.window_controls.advance(now - previous, app.reduced_motion)) animating = true;
        if (reveal != app.window_controls.reveal.value) dirty = true;
        previous = now;
        if (app.tick(app.view_layout().timeline)) animating = true;
        // Exports in progress move the Export button's ring; the exports card waits to open.
        if (app.exports.running() > 0) animating = true;
        if (export_panel.updateCard(&app, now)) dirty = true;
        if (app.export_panel.card.pending != null) animating = true;
        if (app.updateTip(now)) dirty = true;
        if (app.tip.pending != null) animating = true;
        // Edits made in a code editor are noticed within a quarter second.
        if (now - checked_file >= 250) {
            checked_file = now;
            if (app.doc) |*doc| if (doc.reloadIfChanged()) {
                app.projectChanged();
                if (doc.problem) |problem| app.say(true, "{s}", .{problem}) else app.say(false, "Reloaded {s}", .{doc.fileName()});
                dirty = true;
            };
        }
        if (app.draft_changed) {
            app.draft_changed = false;
            app.pushSnapshot();
        }
        if (dirty or animating) {
            var pw: c_int = 0;
            var ph: c_int = 0;
            _ = s.SDL_GetRenderOutputSize(surface.renderer, &pw, &ph);
            canvas.density = @max(1, s.SDL_GetWindowDisplayScale(surface.window));
            App.density = canvas.density;
            const width: i32 = @intFromFloat(@as(f32, @floatFromInt(pw)) / canvas.density);
            const height: i32 = @intFromFloat(@as(f32, @floatFromInt(ph)) / canvas.density);
            if (width != app.width or height != app.height) {
                app.width = width;
                app.height = height;
                app.clampTimelineView();
                app.requestFrame();
            }
            _ = s.SDL_SetRenderScale(surface.renderer, canvas.density, canvas.density);
            const draw_start = s.SDL_GetTicksNS();
            app.syncTextField();
            app.syncColor();
            if (app.shown(.lut) and !app.windows.has(.lut)) app.lut_creator.refresh(surface.renderer);
            app.library.preparePosters(0, surface.renderer);
            draw.draw(&app, canvas);
            const present_start = s.SDL_GetTicksNS();
            _ = s.SDL_RenderPresent(surface.renderer);
            showWindows(&app);
            for (std.enums.values(layout.Region)) |region| {
                if (app.windows.open.getPtr(region).*) |*w| presentWindow(&app, w, region);
            }
            const sync_start = s.SDL_GetTicksNS();
            acc.sync(&app, app.hasKeyboard());
            if (trace_input) {
                const end = s.SDL_GetTicksNS();
                std.debug.print("frame handle-us {d} draw-us {d} present-us {d} sync-us {d}\n", .{ handle_ns / 1000, (present_start - draw_start) / 1000, (sync_start - present_start) / 1000, (end - sync_start) / 1000 });
                if (newest_motion_ns != 0) std.debug.print("input-lag-us {d} events {d}\n", .{ (end - newest_motion_ns) / 1000, traced_events });
                newest_motion_ns = 0;
                traced_events = 0;
                handle_ns = 0;
            }
            dirty = false;
        }
        var event: s.SDL_Event = undefined;
        const wait: i32 = if (animating) 8 else if (acc.tree.available) 32 else 250;
        if (acc.tree.available) access.chez_atspi_dispatch();
        if (!s.SDL_WaitEventTimeout(&event, wait)) continue;
        // Presenting waits for the display, so handle everything queued first:
        // one frame then covers all the pointer motion since the last one.
        const handle_start = s.SDL_GetTicksNS();
        while (true) {
            if (event.type == s.SDL_EVENT_MOUSE_MOTION) newest_motion_ns = event.motion.timestamp;
            traced_events += 1;
            dirty = handle(&app, &event) or dirty;
            if (event.type == s.SDL_EVENT_QUIT) return 0;
            // Closing the main window quits, even with panels in their own.
            if (event.type == s.SDL_EVENT_WINDOW_CLOSE_REQUESTED and event.window.windowID == s.SDL_GetWindowID(surface.window)) return 0;
            if (!s.SDL_PollEvent(&event)) break;
        }
        handle_ns += s.SDL_GetTicksNS() - handle_start;
        for (accessibility.pending.items) |id| actOn(&app, id);
        if (accessibility.pending.items.len > 0) dirty = true;
        accessibility.pending.clearRetainingCapacity();
        if (accessibility.pending_value) |set| {
            if (set.id == accessibility.ids.playhead) {
                app.seek(@intFromFloat(@round(set.value)));
            } else if (accessibility.ids.group(set.id) == .wheel) {
                setWheelPart(&app, accessibility.ids.index(set.id), @floatCast(set.value));
            } else if (accessibility.ids.group(set.id) == .lut) {
                setLutValue(&app, accessibility.ids.index(set.id), set.value);
            } else if (app.selectedClipKind()) |kind| {
                const properties = model.Property.of(kind);
                const i = accessibility.ids.index(set.id);
                if (i < properties.len) app.setProperty(properties[i], properties[i].fromDisplay(@floatCast(set.value), app.frameSize()));
            }
            accessibility.pending_value = null;
            dirty = true;
        }
        syncTextInput(&app);
        cursors.show(pointerShape(&app));
    }
}

/// Draws a panel's own window, fitting its panel to the window's size.
fn presentWindow(app: *App, w: *windows.Window, region: layout.Region) void {
    const renderer = w.surface.renderer;
    var pw: c_int = 0;
    var ph: c_int = 0;
    _ = s.SDL_GetRenderOutputSize(renderer, &pw, &ph);
    var canvas = w.surface.canvas();
    canvas.density = @max(1, s.SDL_GetWindowDisplayScale(w.surface.window));
    canvas.shift_x = @floatFromInt(windows.origin(region));
    const width: i32 = @intFromFloat(@as(f32, @floatFromInt(pw)) / canvas.density);
    const height: i32 = @intFromFloat(@as(f32, @floatFromInt(ph)) / canvas.density);
    if (width != w.width or height != w.height) {
        w.width = width;
        w.height = height;
        app.clampTimelineView();
        app.requestFrame();
    }
    _ = s.SDL_SetRenderScale(renderer, canvas.density, canvas.density);
    app.drawing = region;
    defer app.drawing = null;
    app.library.preparePosters(windows.index(region), renderer);
    if (region == .lut) app.lut_creator.refresh(renderer);
    draw.drawWindow(app, canvas, region);
    _ = s.SDL_RenderPresent(renderer);
}

/// Panels' own windows show only while a project is open.
fn showWindows(app: *App) void {
    const open = app.doc != null;
    for (std.enums.values(layout.Region)) |region| if (app.windows.open.get(region)) |w| {
        const hidden = s.SDL_GetWindowFlags(w.surface.window) & s.SDL_WINDOW_HIDDEN != 0;
        if (open and hidden) _ = s.SDL_ShowWindow(w.surface.window);
        if (!open and !hidden) _ = s.SDL_HideWindow(w.surface.window);
    };
}

/// Renders one frame and saves it, waiting first for media reads and the viewer's frame.
fn renderOnce(app: *App, surface: backend.Surface, canvas: *backend.Canvas, density: f32, frame: ?i64, output: ?[:0]const u8) !u8 {
    var pw: c_int = 0;
    var ph: c_int = 0;
    _ = s.SDL_GetRenderOutputSize(surface.renderer, &pw, &ph);
    canvas.density = density;
    App.density = density;
    app.width = @intFromFloat(@as(f32, @floatFromInt(pw)) / density);
    app.height = @intFromFloat(@as(f32, @floatFromInt(ph)) / density);
    if (app.currentProject()) |p| {
        // Text isn't read from a file, so only files are waited for.
        var pending: usize = 0;
        for (p.media) |m| {
            if (m.text == null) pending += 1;
        }
        while (pending > 0) {
            var event: s.SDL_Event = undefined;
            if (!s.SDL_WaitEventTimeout(&event, 10_000)) return error.MediaTimeout;
            if (app.library.finish(&event) != null) pending -= 1;
        }
        if (frame) |f| app.playhead = f;
        if (app.timeline()) |t| if (t.tracks.items.len > 0 and t.tracks.items[0].clips.items.len > 0) {
            app.selection = .{ .track = 0, .clip = 0 };
        };
        app.requestFrame();
        while (true) {
            var event: s.SDL_Event = undefined;
            if (!s.SDL_WaitEventTimeout(&event, 10_000)) return error.FrameTimeout;
            // A frame asked for before the playhead moved may come first.
            if (event.type == app.events.frame) {
                app.engine.take(app, upload);
                if (app.texture_frame == app.playhead) break;
            }
        }
    }
    _ = s.SDL_SetRenderScale(surface.renderer, density, density);
    _ = app.bin.advance(draw.binRect(app), 0, true);
    _ = app.recent_list.advance(draw.recentRect(app), 0, true);
    app.syncTextField();
    app.syncColor();
    if (app.shown(.lut)) app.lut_creator.refresh(surface.renderer);
    app.library.preparePosters(0, surface.renderer);
    // Filmstrip thumbnails decode in the background: draw once to ask for them,
    // and wait for them before the frame that's kept.
    draw.draw(app, canvas.*);
    while ((app.filmstrip != null and app.filmstrip.?.busy()) or (app.waveforms != null and app.waveforms.?.busy())) {
        var event: s.SDL_Event = undefined;
        if (!s.SDL_WaitEventTimeout(&event, 10_000)) return error.ThumbnailTimeout;
        if (app.filmstrip) |strip| _ = strip.finish(surface.renderer, &event);
        if (app.waveforms) |waveforms| _ = waveforms.finish(&event);
    }
    draw.draw(app, canvas.*);
    if (output) |path| {
        const shot = s.SDL_RenderReadPixels(surface.renderer, null) orelse return backend.fail();
        defer s.SDL_DestroySurface(shot);
        if (!s.SDL_SavePNG(shot, path.ptr)) return backend.fail();
        std.debug.print("Captured {d}x{d}: {s}\n", .{ pw, ph, path });
    } else _ = s.SDL_RenderPresent(surface.renderer);
    return 0;
}

// --- Input -------------------------------------------------------------------

/// Applies an accessibility action on the UI thread.
fn actOn(app: *App, id: c_uint) void {
    const ids = accessibility.ids;
    switch (id) {
        ids.code => app.openInEditor(),
        ids.export_project => app.toggleExportPanel(),
        ids.settings => settings_window.show(app, null),
        ids.panels => activateControl(app, .panels),
        ids.play => app.playForward(),
        ids.play_backward => app.playBackward(),
        ids.jump_back => app.jumpBy(false),
        ids.jump_forward => app.jumpBy(true),
        ids.speed_menu => activateControl(app, .speed),
        ids.add_video => app.addTrack(.video),
        ids.add_audio => app.addTrack(.audio),
        ids.new_project => app.showDialog(.create),
        ids.open_project => app.showDialog(.open),
        ids.add_media => activateControl(app, .add_media),
        ids.input_menu => {
            const r = draw.inputRect(app, draw.Inspector.clip_details);
            app.openInputMenu(r.x, r.y + r.h);
        },
        ids.lut_menu => {
            const r = draw.lutRect(app, draw.Inspector.clip_details);
            app.openLutMenu(r.x, r.y + r.h);
        },
        ids.text_field => {
            app.focus = .inspector;
            app.text_focus = .field;
        },
        ids.text_size => {
            app.focus = .inspector;
            app.text_focus = .size;
        },
        else => {
            const i = ids.index(id);
            switch (ids.group(id) orelse return) {
                .control, .panel, .property, .wheel => {},
                .lut => actOnLut(app, i),
                .hide_panel => if (i < std.enums.values(Region).len) app.hidePanel(@fromBackingInt(@intCast(i))),
                .panel_window => if (i < std.enums.values(Region).len) app.togglePanelWindow(@fromBackingInt(@intCast(i))),
                .text_color => if (i < app_mod.text_colors.len) app.setTextColor(app_mod.text_colors[i].rgb),
                .export_panel => export_panel.act(app, i),
                .settings => settings_window.act(app, i),
                .menu_item => if (i < app.menu.labels.len) app.chooseMenu(i),
                .recent => if (i < app.recent.paths.items.len) app.openRecent(i),
                .speed => if (i < app_mod.speeds.len) if (app.selection.track) |t| if (app.selection.clip) |c| app.setClipSpeed(t, c, app_mod.speeds[i]),
                .media_item => {
                    app.bin.select(draw.binRect(app), i);
                    app.selection = .{};
                    app.focus = .media;
                },
                .clip => {
                    const t = app.timeline() orelse return;
                    const found = ids.clipOf(t.*, id) orelse return;
                    app.selection = .{ .track = found.track, .clip = found.clip };
                    app.focus = .timeline;
                    app.seek(t.tracks.items[found.track].clips.items[found.clip].at);
                },
            }
        },
    }
}

/// Pressing the header's empty space moves the window, as a title bar would.
fn draggable(context: *anyopaque, x: i32, y: i32) bool {
    const app: *App = @ptrCast(@alignCast(context));
    return y < layout.header_height and controlAt(app, x, y) == null;
}

fn controlAt(app: *const App, x: i32, y: i32) ?Control {
    if (app.doc == null) {
        for ([_]Control{ .new_project, .open_project, .settings }) |c| if (draw.controlRect(app, c).contains(x, y)) return c;
        return null;
    }
    const candidates = [_]Control{ .add_media, .panels, .settings, .code, .export_project, .play, .play_backward, .jump_back, .jump_forward, .speed, .add_video, .add_audio };
    for (candidates) |c| if (draw.controlRect(app, c).contains(x, y)) return c;
    return null;
}

fn activateControl(app: *App, control: Control) void {
    switch (control) {
        .code => app.openInEditor(),
        .export_project => app.toggleExportPanel(),
        .settings => settings_window.show(app, null),
        .panels => {
            const r = draw.controlRect(app, .panels);
            app.openPanelsMenu(r.x, r.y + r.h);
        },
        .add_media => {
            const r = draw.controlRect(app, .add_media);
            app.openAddMenu(r.x, r.y + r.h);
        },
        .play => app.playForward(),
        .play_backward => app.playBackward(),
        .jump_back => app.jumpBy(false),
        .jump_forward => app.jumpBy(true),
        .speed => {
            const r = draw.controlRect(app, .speed);
            app.openSpeedMenu(r.x, r.y + r.h);
        },
        .add_video => app.addTrack(.video),
        .add_audio => app.addTrack(.audio),
        .new_project => app.showDialog(.create),
        .open_project => app.showDialog(.open),
    }
}

fn key(app: *App, code: s.SDL_Keycode, mods: u16) bool {
    const shift = mods & s.SDL_KMOD_SHIFT != 0;
    const command = mods & shortcut.modifier != 0;
    // An open menu takes the keyboard until it closes.
    if (app.menuOpen()) {
        switch (code) {
            s.SDLK_UP, s.SDLK_DOWN => app.menu.move(code == s.SDLK_DOWN),
            s.SDLK_RETURN, s.SDLK_KP_ENTER, s.SDLK_SPACE => app.chooseMenu(app.menu.active),
            else => app.closeMenu(),
        }
        app.keyboard_focus = true;
        return true;
    }
    if (app.doc != null and (code == s.SDLK_APPLICATION or (code == s.SDLK_F10 and shift))) {
        if (!openMenuFromKeyboard(app)) return false;
        app.keyboard_focus = true;
        return true;
    }
    // Settings has the keyboard while it's open; its shortcut closes it, except
    // while recording keys for a shortcut.
    if (app.settings_window.open) {
        const toggles = app.settings.keymap.action(keymap.Binding.of(code, mods)) == .settings;
        if (toggles and !app.settings_window.recording) settings_window.close(app) else settings_window.key(app, code, mods);
        return true;
    }
    // The Export panel has the keyboard while it's open; its shortcut closes it.
    if (app.export_panel.open) {
        if (app.settings.keymap.action(keymap.Binding.of(code, mods)) == .export_panel) app.export_panel.close() else export_panel.key(app, code, mods);
        app.keyboard_focus = true;
        return true;
    }
    // The LUT creator's name field has the keyboard while it's typed in.
    if (lut_panel.keyDown(app, code, mods)) {
        app.keyboard_focus = true;
        return true;
    }
    // A text clip's words or size have the keyboard while they're edited;
    // keys they don't use go on to the shortcuts.
    if (app.text_focus != null and textKey(app, code, mods)) {
        app.keyboard_focus = true;
        return true;
    }
    // Shortcuts people can change come first; see keymap.zig.
    if (app.settings.keymap.action(keymap.Binding.of(code, mods))) |action| {
        if (runAction(app, action)) {
            app.keyboard_focus = true;
            return true;
        }
    }
    if (command) return false;
    if (app.doc == null) {
        if (!keyOnWelcome(app, code, shift)) return false;
    } else if (!keyInProject(app, code, shift)) return false;
    app.keyboard_focus = true;
    return true;
}

/// Tab moves between New project, Open project, and the recent projects list.
fn keyOnWelcome(app: *App, code: s.SDL_Keycode, shift: bool) bool {
    const stops: usize = if (app.recent.paths.items.len > 0) 3 else 2;
    const list = draw.recentRect(app);
    const in_list = app.welcome_focus == 2;
    switch (code) {
        s.SDLK_TAB => app.welcome_focus = (app.welcome_focus + if (shift) stops - 1 else 1) % stops,
        s.SDLK_LEFT, s.SDLK_RIGHT => {
            if (in_list) return false;
            app.welcome_focus = 1 - app.welcome_focus;
        },
        s.SDLK_RETURN, s.SDLK_KP_ENTER, s.SDLK_SPACE => switch (app.welcome_focus) {
            0 => app.showDialog(.create),
            1 => app.showDialog(.open),
            else => if (app.recent_list.selected) |i| app.openRecent(i),
        },
        s.SDLK_DOWN => {
            if (in_list) app.recent_list.key(list, .down) else if (stops == 3) app.welcome_focus = 2 else return false;
        },
        s.SDLK_UP => {
            if (!in_list) return false;
            // Up from the first project returns to the buttons.
            if (app.recent_list.selected == 0) app.welcome_focus = 0 else app.recent_list.key(list, .up);
        },
        s.SDLK_PAGEUP, s.SDLK_PAGEDOWN, s.SDLK_HOME, s.SDLK_END => {
            if (!in_list) return false;
            app.recent_list.key(list, switch (code) {
                s.SDLK_PAGEUP => .page_up,
                s.SDLK_PAGEDOWN => .page_down,
                s.SDLK_HOME => .home,
                else => .end,
            });
        },
        else => return false,
    }
    if (app.welcome_focus == 2 and app.recent_list.selected == null) app.recent_list.select(list, 0);
    return true;
}

/// Runs a shortcut's action. Returns false when it doesn't apply now, such as
/// Cut without a project, so the key can do something else.
fn runAction(app: *App, action: keymap.Action) bool {
    const project_open = app.doc != null;
    switch (action) {
        .new_project => app.showDialog(.create),
        .open_project => app.showDialog(.open),
        .settings => if (app.settings_window.open) settings_window.close(app) else settings_window.show(app, null),
        else => if (!project_open) return false,
    }
    switch (action) {
        .new_project, .open_project, .settings => {},
        .import => app.showDialog(.import),
        .export_panel => app.toggleExportPanel(),
        .edit_as_code => app.openInEditor(),
        .undo, .redo => {
            const doc = &app.doc.?;
            const redo = action == .redo;
            app.endTextEditing();
            const changed = (if (redo) doc.redo() else doc.undo()) catch false;
            if (changed) app.projectChanged() else app.say(false, "Nothing to {s}", .{if (redo) "redo" else "undo"});
        },
        .cut => app.split(),
        .new_text => app.newText(),
        // Delete acts on the timeline's selection, where the selection shows.
        .delete => {
            if (app.focus != .timeline and app.focus != .viewer) return false;
            app.deleteSelected();
        },
        .unlink => app.unlinkSelected(),
        .play_pause => app.togglePlay(),
        .play_backward => app.shuttle(false),
        .pause => app.engine.pause(),
        .play_forward => app.shuttle(true),
        .jump_back, .jump_forward => app.jumpBy(action == .jump_forward),
        .clip_slower, .clip_faster => app.stepSpeed(action == .clip_faster),
        .zoom_in, .zoom_out => {
            if (app.focus != .timeline and app.focus != .viewer) return false;
            app.zoomTimeline(app.view.xAt(app.view_layout().timeline, app.playhead), if (action == .zoom_in) 1.5 else 1.0 / 1.5);
        },
        .dock_left => app.dockFocused(.left),
        .dock_right => app.dockFocused(.right),
        .dock_top => app.dockFocused(.top),
        .dock_bottom => app.dockFocused(.bottom),
        .hide_panel => app.hidePanel(app.focus),
        .panel_window => app.togglePanelWindow(app.focus),
        .panels_menu => activateControl(app, .panels),
    }
    return true;
}

/// Keys for a text clip's words, or its size. Enter starts a new line in the
/// words, Tab moves between them, and Escape stops editing. Keys typed as
/// text stay here; only keys with Ctrl, Alt, or Command go on to shortcuts.
fn textKey(app: *App, code: s.SDL_Keycode, mods: u16) bool {
    const shift = mods & s.SDL_KMOD_SHIFT != 0;
    const plain = mods & (s.SDL_KMOD_CTRL | s.SDL_KMOD_ALT | s.SDL_KMOD_GUI) == 0;
    switch (code) {
        s.SDLK_ESCAPE => {
            app.endTextEditing();
            return true;
        },
        s.SDLK_TAB => {
            if (app.text_focus == .size) app.text_size.commit();
            app.text_focus = if (app.text_focus == .field) .size else .field;
            app.applyText();
            return true;
        },
        else => {},
    }
    if (app.text_focus == .size) {
        switch (form.numberKey(&app.text_size, code, mods)) {
            .changed => app.applyText(),
            .ignored => return plain,
            else => {},
        }
        return true;
    }
    const field = &app.text_field;
    switch (code) {
        s.SDLK_RETURN, s.SDLK_KP_ENTER => {
            field.insert("\n") catch {};
            app.applyText();
            return true;
        },
        s.SDLK_UP, s.SDLK_DOWN => {
            const surface = app.surface orelse return true;
            field.vertical(surface.canvas(), draw.textFieldRect(app, draw.Inspector.clip_details).w, code == s.SDLK_DOWN, shift);
            return true;
        },
        else => {},
    }
    switch (form.inputKey(field, code, mods)) {
        .changed => app.applyText(),
        .ignored => return plain,
        else => {},
    }
    return true;
}

/// A press on the selected clip's color controls in the Inspector: its menus,
/// wheels, and master sliders. A double-click puts a wheel back in the middle.
/// Returns whether it was on one.
fn pressColor(app: *App, x: i32, y: i32, clicks: u8) bool {
    const entries = draw.Inspector.clip_details;
    const input = draw.inputRect(app, entries);
    if (input.contains(x, y)) {
        app.openInputMenu(input.x, input.y + input.h);
        return true;
    }
    const lut = draw.lutRect(app, entries);
    if (lut.contains(x, y)) {
        app.openLutMenu(lut.x, lut.y + lut.h);
        return true;
    }
    for (std.enums.values(app_mod.Wheel), 0..) |which, i| {
        const r = draw.wheelRect(app, entries, i);
        if (clicks >= 2 and r.contains(x, y)) {
            app.setWheel(which, .{ .master = App.wheelOf(app.selectedClip().?.*, which).master });
            return true;
        }
        if (app.wheels[i].begin(r, x, y)) {
            app.beginWheel(which, false);
            app.dragWheel();
            return true;
        }
        const m = draw.masterRect(app, entries, i);
        if (app.masters[i].begin(m, x, y)) {
            app.beginWheel(which, true);
            app.dragWheel();
            return true;
        }
    }
    return false;
}

/// A press on a text clip's controls in the Inspector. Returns whether it was on one.
fn pressText(app: *App, x: i32, y: i32, clicks: u8) bool {
    if (app.selectedText() == null or !draw.inspectorView(app).contains(x, y)) return false;
    const entries = draw.Inspector.clip_details;
    const field = draw.textFieldRect(app, entries);
    if (field.contains(x, y)) {
        if (app.text_focus == .size) app.text_size.commit();
        app.text_focus = .field;
        app.focus = .inspector;
        const surface = app.surface orelse return true;
        if (clicks >= 2) {
            app.text_field.placeMultiline(surface.canvas(), field, x, y, false);
            app.text_field.selectWord();
        } else {
            app.text_field.placeMultiline(surface.canvas(), field, x, y, s.SDL_GetModState() & s.SDL_KMOD_SHIFT != 0);
        }
        return true;
    }
    const size = draw.textSizeRect(app, entries);
    if (size.contains(x, y)) {
        app.text_focus = .size;
        app.focus = .inspector;
        for ([_]bool{ true, false }) |up| if (ui.NumberField.stepRect(size, up).contains(x, y)) {
            app.text_size.adjust(up);
            app.applyText();
        };
        return true;
    }
    for (app_mod.text_colors, 0..) |color, i| if (draw.swatchRect(app, entries, i).contains(x, y)) {
        app.setTextColor(color.rgb);
        return true;
    };
    return false;
}

/// A screen reader's action on one of the LUT creator's controls.
fn actOnLut(app: *App, i: usize) void {
    const lut_ids = accessibility.ids.lut_ids;
    const creator = &app.lut_creator;
    app.focus = .lut;
    switch (i) {
        lut_ids.input => {
            const r = lut_panel.inputRect(app);
            app.openLutInputMenu(r.x, r.y + r.h);
        },
        lut_ids.channels...lut_ids.channels + 3 => creator.channel = i - lut_ids.channels,
        lut_ids.name => creator.naming = true,
        lut_ids.save => lut_panel.save(app),
        lut_ids.export_lut => app.showDialog(.lut_export),
        lut_ids.reset => creator.reset(),
        else => {},
    }
}

/// A screen reader's value for one of the LUT creator's sliders or wheels:
/// wheels take their hue in degrees, and amount and master in percent.
fn setLutValue(app: *App, i: usize, value: f64) void {
    const lut_ids = accessibility.ids.lut_ids;
    const creator = &app.lut_creator;
    if (i >= lut_ids.sliders and i < lut_ids.wheels) return creator.sliders[i - lut_ids.sliders].set(value);
    if (i >= lut_ids.wheels and i < lut_ids.channels) {
        const w = (i - lut_ids.wheels) / 3;
        const dial = &creator.wheels[w];
        switch ((i - lut_ids.wheels) % 3) {
            0 => dial.setPolar(@floatCast(value), dial.amount()),
            1 => dial.setPolar(dial.degrees(), @floatCast(value / 100)),
            else => creator.masters[w].set(value / 100),
        }
    }
    if (i == lut_ids.curve) {
        const curve = creator.curve();
        const point = creator.editor.active orelse 0;
        if (point < curve.len) curve.move(point, curve.points[point][0], @floatCast(value / 100));
    }
}

/// Sets part of a color wheel from a screen reader: each wheel has its hue in
/// degrees, its amount in percent, and its master in percent, in that order.
fn setWheelPart(app: *App, part: usize, value: f32) void {
    if (part >= 9) return;
    const which: app_mod.Wheel = @fromBackingInt(@intCast(part / 3));
    const clip = app.selectedClip() orelse return;
    var wheel = App.wheelOf(clip.*, which);
    var dial = ui.ColorWheel{ .label = "", .x = wheel.x, .y = wheel.y };
    switch (part % 3) {
        0 => dial.setPolar(value, dial.amount()),
        1 => dial.setPolar(dial.degrees(), value / 100),
        else => wheel.master = std.math.clamp(value / 100, -1, 1),
    }
    wheel.x = dial.x;
    wheel.y = dial.y;
    app.setWheel(which, wheel);
}

fn isArrow(code: s.SDL_Keycode) bool {
    return code == s.SDLK_LEFT or code == s.SDLK_RIGHT or code == s.SDLK_UP or code == s.SDLK_DOWN;
}

fn keyInProject(app: *App, code: s.SDL_Keycode, shift: bool) bool {
    const fps: i64 = if (app.currentProject()) |p| p.rate.nominal() else 24;
    switch (code) {
        s.SDLK_TAB, s.SDLK_F6 => {
            app.focus = app.nextShown(app.focus, shift);
            app.picture_picked = false;
        },
        s.SDLK_ESCAPE => {
            app.selection = .{};
            app.picture_picked = false;
        },
        else => switch (app.focus) {
            .lut => return false,
            .media => switch (code) {
                s.SDLK_UP => app.bin.key(draw.binRect(app), .up),
                s.SDLK_DOWN => app.bin.key(draw.binRect(app), .down),
                s.SDLK_PAGEUP => app.bin.key(draw.binRect(app), .page_up),
                s.SDLK_PAGEDOWN => app.bin.key(draw.binRect(app), .page_down),
                s.SDLK_HOME => app.bin.key(draw.binRect(app), .home),
                s.SDLK_END => app.bin.key(draw.binRect(app), .end),
                // Enter places the selected file at the playhead.
                s.SDLK_RETURN, s.SDLK_KP_ENTER => if (app.bin.selected) |i| app.place(@intCast(i), .{ .at = app.playhead, .track = app.selection.track }),
                else => return false,
            },
            // With a clip selected, Up and Down choose one of its properties and Left
            // and Right change it.
            .inspector => if (app.selectedClipKind()) |kind| switch (code) {
                s.SDLK_UP => {
                    app.inspector_property -|= 1;
                    draw.revealProperty(app);
                },
                s.SDLK_DOWN => {
                    app.inspector_property = @min(app.inspector_property + 1, model.Property.of(kind).len - 1);
                    draw.revealProperty(app);
                },
                s.SDLK_LEFT, s.SDLK_RIGHT => app.stepProperty(code == s.SDLK_RIGHT, shift),
                else => return false,
            } else return false,
            // With a picture selected in the viewer, the arrows move it a
            // pixel, or ten with Shift; Escape lets them go back to the playhead.
            .viewer, .timeline => if (app.focus == .viewer and app.picture_picked and viewer_edit.selected(app) != null and isArrow(code)) {
                const step: f32 = if (shift) 10 else 1;
                switch (code) {
                    s.SDLK_LEFT => app.nudge(-step, 0),
                    s.SDLK_RIGHT => app.nudge(step, 0),
                    s.SDLK_UP => app.nudge(0, -step),
                    else => app.nudge(0, step),
                }
            } else switch (code) {
                s.SDLK_LEFT, s.SDLK_RIGHT => {
                    app.engine.pause();
                    const step: i64 = if (shift) fps else 1;
                    app.seek(app.playhead + if (code == s.SDLK_RIGHT) step else -step);
                    app.view.follow(app.view_layout().timeline, app.playhead);
                },
                s.SDLK_HOME => app.seek(0),
                s.SDLK_END => app.seek(app.duration()),
                s.SDLK_UP, s.SDLK_DOWN => {
                    const t = app.timeline() orelse return true;
                    // Up and Down move through tracks as shown, stopping at the ends.
                    const current = if (app.selection.track) |c| (if (c < t.tracks.items.len) c else null) else null;
                    const moved = if (current) |c| tv.View.neighbor(t.*, c, code == s.SDLK_UP) else null;
                    var tracks = tv.View.order(t.*);
                    const next = moved orelse current orelse tracks.next() orelse return true;
                    app.selection = .{ .track = next };
                    // Select the clip under the playhead on the new track, if any.
                    app.selection.clip = t.tracks.items[next].clipAt(app.playhead);
                },
                else => return false,
            },
        },
    }
    return true;
}

fn press(app: *App, x: i32, y: i32, clicks: u8) void {
    // A press on a scrollbar picks it up, in front of whatever it's over.
    if (!app.menuOpen() and scrollbars.begin(app, x, y)) return;
    if (app.settings_window.open) return settings_window.pressAt(app, x, y);
    // The Export panel takes presses while it's open; the Export button closes it.
    if (app.export_panel.open) {
        if (controlAt(app, x, y) == .export_project) app.export_panel.close() else export_panel.press(app, x, y);
        return;
    }
    // With a menu open, a click chooses an item or dismisses the menu, and does nothing else.
    if (app.menuOpen()) {
        if (app.menuItemAt(x, y)) |i| app.chooseMenu(i) else app.closeMenu();
        return;
    }
    app.press = controlAt(app, x, y);
    if (app.press != null) return;
    if (app.doc == null) {
        app.pressed_recent = app.recent_list.hit(draw.recentRect(app), x, y);
        return;
    }
    const l = app.view_layout();
    if (l.regionAt(x, y)) |region| {
        app.focus = region;
        app.keyboard_focus = false;
    }
    if (app.titleButtonAt(x, y)) |button| return app.pressTitleButton(button);
    if (app.shown(.lut) and app.view_layout().lut.contains(x, y) and !layout.titleRow(app.view_layout().lut).contains(x, y)) {
        app.endTextEditing();
        if (lut_panel.press(app, x, y, clicks)) return;
    } else app.lut_creator.naming = false;
    if (pressText(app, x, y, clicks)) return;
    // While text is edited in the viewer, pressing on it moves the caret.
    const extend = s.SDL_GetModState() & s.SDL_KMOD_SHIFT != 0;
    if (viewer_edit.editedTextAt(app, x, y)) {
        app.focus = .viewer;
        viewer_edit.placeCaret(app, x, y, extend, clicks >= 2);
        return;
    }
    // Pressing anywhere else stops editing text, and lets the arrows move the
    // playhead unless it picks a picture.
    app.endTextEditing();
    app.picture_picked = false;
    // Double-clicking text in the viewer types on it, with the word there selected.
    if (clicks >= 2) if (viewer_edit.pictureAt(app, x, y)) |ref| {
        const t = app.timeline().?;
        const media = t.tracks.items[ref.track].clips.items[ref.clip].media;
        if (app.currentProject().?.media[media].text != null) {
            app.selection = .{ .track = ref.track, .clip = ref.clip };
            app.focus = .viewer;
            app.loadTextField();
            app.text_focus = .field;
            viewer_edit.placeCaret(app, x, y, false, true);
            return;
        }
    };
    // The gaps between panels resize them; titles pick panels up to move them.
    if (app.dock.dividerAt(app.dockArea(), x, y)) |divider| {
        app.drag = .{ .divider = divider };
        return;
    }
    if (viewer_edit.begin(app, x, y)) return;
    if (app.titleAt(x, y)) |region| {
        app.drag = .{ .panel = .{ .panel = layout.panel(region), .x = x, .y = y, .moving = false } };
        return;
    }
    // The selected clip's property sliders in the Inspector, where they're scrolled into view.
    const in_inspector = draw.inspectorView(app).contains(x, y);
    if (in_inspector) if (app.selectedClipKind()) |kind| for (model.Property.of(kind), 0..) |property, i| {
        const r = inspectorSlider(app, property);
        if (!r.contains(x, y)) continue;
        app.inspector_property = i;
        app.beginSlider(property, draw.sliderValue(r, property, x));
        return;
    };
    if (in_inspector and draw.showsColor(app) and pressColor(app, x, y, clicks)) return;
    if (in_inspector and draw.showsSpeed(app)) {
        var info = draw.Inspector{};
        info.fill(app);
        for (app_mod.speeds, 0..) |speed, i| if (draw.speedRect(app, info.count, i).contains(x, y)) {
            app.setClipSpeed(app.selection.track.?, app.selection.clip.?, speed);
            return;
        };
    }
    if (app.bin.hit(draw.binRect(app), x, y)) |i| {
        app.bin.select(draw.binRect(app), i);
        app.selection = .{};
        if (clicks >= 2) app.place(@intCast(i), .{ .at = app.playhead }) else app.drag = .{ .media_pending = .{ .media = @intCast(i), .x = x, .y = y } };
        return;
    }
    const timeline = app.timeline() orelse return;
    const r = l.timeline;
    const hit = app.view.hit(r, timeline.*, x, y) orelse return;
    switch (hit) {
        .ruler => {
            app.engine.pause();
            app.drag = .scrub;
            app.seek(app.view.frameAt(r, x));
        },
        .head => |t| app.selection = .{ .track = t },
        .expand => |t| app.toggleExpanded(t),
        // In a property lane: a double click removes a point; otherwise a point
        // is picked up, or added where the press is.
        .curve => |curve| if (curve.clip) |ci| {
            if (clicks >= 2) if (app.pointAt(curve.track, ci, curve.property, x, y)) |i| return app.removePoint(curve.track, ci, curve.property, i);
            app.beginPoint(curve.track, ci, curve.property, x, y);
        },
        // A press on a lane moves the playhead there; dragging on from it
        // draws a box that selects the clips it touches.
        .lane => |lane| {
            app.selection = .{ .track = lane.track };
            app.engine.pause();
            app.seek(lane.frame);
            app.drag = .{ .marquee = .{ .x = x, .y = y, .to_x = x, .to_y = y } };
        },
        .resize => |t| {
            if (!app.beginDraft()) return;
            app.drag = .{ .resize = .{ .track = t, .y = y, .height = timeline.tracks.items[t].height } };
        },
        .clip => |c| {
            const ref = app_mod.Ref{ .track = c.track, .clip = c.clip };
            // Shift or Ctrl adds a clip to the selection, or takes it out.
            const mods = s.SDL_GetModState();
            const adding = c.part == .body and mods & (s.SDL_KMOD_SHIFT | s.SDL_KMOD_CTRL | s.SDL_KMOD_GUI) != 0;
            if (adding and app.selection.has(ref)) {
                app.selection.remove(ref);
                return;
            }
            if (adding) {
                if (app.selection.clip == null) app.selection = .{};
                app.selection.add(ref);
            } else if (c.part == .body and app.selection.has(ref)) {
                // Pressing a selected clip keeps the others, to move them all.
                app.selection.lead(ref);
            } else app.selection = .{ .track = c.track, .clip = c.clip };
            switch (c.part) {
                .body => app.beginMove(ref, app.view.frameAt(r, x)),
                .start, .end => {
                    if (!app.beginDraft()) return;
                    const clip = app.draft.?.tracks.items[c.track].clips.items[c.clip];
                    app.drag = .{ .trim = .{ .track = c.track, .clip = c.clip, .start = c.part == .start, .original = clip } };
                },
            }
        },
    }
}

/// `partner` trimmed as `original` became `trimmed`: its edges move as far,
/// and it takes the same speed.
fn trimmedLike(partner: model.Clip, original: model.Clip, trimmed: model.Clip) model.Clip {
    var out = partner;
    out.at += trimmed.at - original.at;
    out.from += trimmed.from - original.from;
    out.to += trimmed.to - original.to;
    out.speed = trimmed.speed;
    return out;
}

/// Gives `target` the times and speed of `clip`; its curves stay its own.
fn setTimes(target: *model.Clip, clip: model.Clip) void {
    target.at = clip.at;
    target.from = clip.from;
    target.to = clip.to;
    target.speed = clip.speed;
}

/// The track under (x, y) in the timeline, if any.
fn laneTrack(app: *const App, x: i32, y: i32) ?usize {
    const t = app.timeline() orelse return null;
    const hit = app.view.hit(app.view_layout().timeline, t.*, x, y) orelse return null;
    return switch (hit) {
        .ruler => null,
        .head, .resize, .expand => |i| i,
        .clip => |c| c.track,
        .lane => |lane| lane.track,
        .curve => |curve| curve.track,
    };
}

/// Right-clicking a track's header opens its menu.
fn rightPress(app: *App, x: i32, y: i32) void {
    if (app.settings_window.open or app.doc == null) return;
    app.closeMenu();
    // Right-clicking a jump button sets how far both jump.
    if (controlAt(app, x, y)) |control| if (control == .jump_back or control == .jump_forward) {
        app.openJumpMenu(x, y);
        return;
    };
    const timeline = app.timeline() orelse return;
    const hit = app.view.hit(app.view_layout().timeline, timeline.*, x, y) orelse return;
    switch (hit) {
        .head => |track| app.openTrackMenu(track, x, y),
        // Right-clicking a clip selects it, unless it's selected already, and
        // opens its menu.
        .clip => |c| {
            const ref = app_mod.Ref{ .track = c.track, .clip = c.clip };
            if (app.selection.has(ref)) app.selection.lead(ref) else app.selection = .{ .track = c.track, .clip = c.clip };
            app.openClipMenu(x, y);
        },
        // Right-clicking a curve point removes it.
        .curve => |curve| if (curve.clip) |ci| if (app.pointAt(curve.track, ci, curve.property, x, y)) |i| app.removePoint(curve.track, ci, curve.property, i),
        else => {},
    }
}

/// Shift+F10 or the Menu key opens a menu: in the Viewer, how far the jump
/// buttons go; in the Timeline, the selected clip's menu over it, or the
/// selected track's beside its header.
fn openMenuFromKeyboard(app: *App) bool {
    if (app.focus == .viewer) {
        const r = draw.controlRect(app, .jump_back);
        app.openJumpMenu(r.x, r.y + r.h);
        return true;
    }
    const track = app.selection.track orelse return false;
    const timeline = app.timeline() orelse return false;
    // A selected clip's menu opens over it.
    if (app.selection.clip) |clip| {
        const cr = app.view.clipRect(app.view_layout().timeline, timeline.*, track, clip);
        app.openClipMenu(cr.x + 12, cr.y + @divTrunc(cr.h, 2));
        return true;
    }
    const row = app.view.row(app.view_layout().timeline, timeline.*, track);
    app.openTrackMenu(track, row.x + 24, row.y + @divTrunc(row.h, 2));
    return true;
}

/// Where the Inspector draws the selected clip's slider for `property`.
fn inspectorSlider(app: *const App, property: model.Property) Rect {
    var info = draw.Inspector{};
    info.fill(app);
    const kind = app.selectedClipKind() orelse .video;
    return draw.propertySliderRect(app, info.count, app_mod.propertyIndex(kind, property));
}

/// The curve point within reach of (x, y) in a property lane, if any.
fn curvePointAt(app: *const App, x: i32, y: i32) ?app_mod.PointRef {
    const t = app.timeline() orelse return null;
    const h = app.view.hit(app.view_layout().timeline, t.*, x, y) orelse return null;
    if (h != .curve) return null;
    const ci = h.curve.clip orelse return null;
    const index = app.pointAt(h.curve.track, ci, h.curve.property, x, y) orelse return null;
    return .{ .track = h.curve.track, .clip = ci, .property = h.curve.property, .index = index };
}

/// Where media dropped at (x, y) aims: the frame under the pointer, snapped,
/// and the track there, or a new track over the rows that add one.
fn mediaAim(app: *const App, x: i32, y: i32) ?app_mod.Aim {
    const t = app.timeline() orelse return null;
    const r = app.view_layout().timeline;
    if (!tv.View.trackArea(r).contains(x, y)) return null;
    const at = app.snap(r, app.view.frameAt(r, x), null, null);
    for ([_]model.Kind{ .video, .audio }) |kind| {
        const add = app.view.addRect(r, t.*, kind);
        if (y >= add.y and y < add.y + add.h) return .{ .at = at, .new = kind };
    }
    const hit = app.view.hit(r, t.*, x, y) orelse return null;
    const track: usize = switch (hit) {
        .ruler => return null,
        .head, .resize, .expand => |i| i,
        .clip => |c| c.track,
        .lane => |lane| lane.track,
        .curve => |curve| curve.track,
    };
    return .{ .at = at, .track = track };
}

fn mediaLanding(app: *const App, media_index: u32, x: i32, y: i32) ?app_mod.Placement {
    return app.landing(media_index, mediaAim(app, x, y) orelse return null);
}

/// Stretches `clip`, clip `i` of `track`, so its start or end edge meets
/// `frame`, keeping its footage and the opposite edge, and stopping at its
/// neighbors. Speeds keep three decimals, nudged faster if rounding would
/// reach a neighbor.
fn stretch(clip: *model.Clip, track: model.Track, i: usize, start: bool, frame: i64) void {
    const end = clip.end();
    const length = if (start)
        end - std.math.clamp(frame, track.roomBefore(i), end - 1)
    else
        @max(1, if (track.roomAfter(i)) |next| @min(frame, next) else frame) - clip.at;
    clip.speed = std.math.clamp(@round(clip.speedFor(length) * 1000) / 1000, model.min_speed, model.max_speed);
    while (clip.length() > length and clip.speed < model.max_speed) clip.speed += 0.001;
    if (start) clip.at = end - clip.length();
}

/// The pointer's shape: what a drag or an edge under it calls for, then a hand
/// over buttons and an I-beam over text fields.
fn pointerShape(app: *const App) @import("ui/cursors.zig").Shape {
    const shape = app.pointerShape();
    if (shape != .default or app.drag != .none) return shape;
    const x = app.pointer[0];
    const y = app.pointer[1];
    if (app.settings_window.open) return settings_window.pointerShape(app, x, y);
    if (app.export_panel.open) if (export_panel.pointerShape(app, x, y)) |inside| return inside;
    if (app.menuOpen()) return .default;
    if (controlAt(app, x, y) != null) return .pointer;
    if (app.doc == null) return .default;
    if (app.hover_expand != null) return .pointer;
    if (draw.showsSpeed(app)) {
        var info = draw.Inspector{};
        info.fill(app);
        for (app_mod.speeds, 0..) |speed, i| if (draw.speedRect(app, info.count, i).contains(x, y)) {
            return if (app.speedFits(speed)) .pointer else .default;
        };
    }
    return .default;
}

fn edgeAt(app: *const App, x: i32, y: i32) ?app_mod.Edge {
    const timeline = app.timeline() orelse return null;
    if (app.settings_window.open) return null;
    const hit = app.view.hit(app.view_layout().timeline, timeline.*, x, y) orelse return null;
    return switch (hit) {
        .clip => |c| switch (c.part) {
            .start, .end => .{ .trim = .{ .track = c.track, .clip = c.clip, .start = c.part == .start } },
            .body => null,
        },
        .resize => |track| .{ .resize = track },
        else => null,
    };
}

fn motion(app: *App, x: i32, y: i32) bool {
    const r = app.view_layout().timeline;
    switch (app.drag) {
        .none => {
            if (app.doc == null) {
                const over = app.recent_list.hit(draw.recentRect(app), x, y);
                const changed = !std.meta.eql(over, app.hover_recent);
                app.hover_recent = over;
                return changed;
            }
            if (app.menuOpen()) {
                const item = app.menuItemAt(x, y) orelse return false;
                const changed = item != app.menu.active;
                app.menu.active = item;
                return changed;
            }
            const over = app.bin.hit(draw.binRect(app), x, y);
            const edge = edgeAt(app, x, y);
            const divider = app.dock.dividerAt(app.dockArea(), x, y);
            // Pointing anywhere along a title row shows its grip and Hide button.
            const title = if (divider == null) app.titleRowAt(x, y) else null;
            const titled = app.dock.hoverTitle(if (title) |region| layout.panel(region) else null);
            const button = app.titleButtonAt(x, y);
            const hide_changed = !std.meta.eql(button, app.hover_title);
            app.hover_title = button;
            const expand: ?usize = if (app.timeline()) |t| (if (app.view.hit(app.view_layout().timeline, t.*, x, y)) |h| (if (h == .expand) h.expand else null) else null) else null;
            const expand_changed = !std.meta.eql(expand, app.hover_expand);
            app.hover_expand = expand;
            const point = curvePointAt(app, x, y);
            const point_changed = !std.meta.eql(point, app.hover_point);
            app.hover_point = point;
            const add: ?model.Kind = if (controlAt(app, x, y)) |control| switch (control) {
                .add_video => .video,
                .add_audio => .audio,
                else => null,
            } else null;
            const add_media = controlAt(app, x, y) == .add_media;
            const add_changed = add != app.hover_add or add_media != app.hover_add_media;
            app.hover_add = add;
            app.hover_add_media = add_media;
            const picture = viewer_edit.pictureAt(app, x, y);
            const picture_changed = !std.meta.eql(picture, app.hover_picture);
            app.hover_picture = picture;
            const changed = expand_changed or point_changed or add_changed or hide_changed or picture_changed or titled or !std.meta.eql(over, app.hover_clip) or !std.meta.eql(edge, app.hover_edge) or !std.meta.eql(divider, app.hover_divider);
            app.hover_clip = over;
            app.hover_edge = edge;
            app.hover_divider = divider;
            return changed;
        },
        .scrub => app.seek(app.view.frameAt(r, x)),
        .point => app.dragPoint(x, y),
        .slider => |property| app.dragSlider(draw.sliderValue(inspectorSlider(app, property), property, x)),
        .lut_control => lut_panel.dragTo(app, x, y),
        .wheel => |w| {
            const i = @backingInt(w.wheel);
            if (w.master) {
                app.masters[i].drag(draw.masterRect(app, draw.Inspector.clip_details, i), x);
            } else {
                app.wheels[i].drag(draw.wheelRect(app, draw.Inspector.clip_details, i), x, y);
            }
            app.dragWheel();
        },
        .picture => |*grab| viewer_edit.drag(app, grab, x, y, s.SDL_GetModState() & s.SDL_KMOD_SHIFT != 0),
        .panel => |*held| {
            if (!held.moving and @abs(x - held.x) + @abs(y - held.y) > 4) held.moving = true;
            if (!held.moving) return false;
            const drop = app.dock.dropAt(app.dockArea(), held.panel, x, y);
            const changed = !std.meta.eql(drop, app.dock_drop);
            app.dock_drop = drop;
            return changed;
        },
        .divider => |divider| app.dock.resize(app.dockArea(), divider, x, y),
        .scrollbar => |id| scrollbars.drag(app, id, y),
        .media_pending => |m| if (@abs(x - m.x) + @abs(y - m.y) > 4) {
            app.drag = .{ .media = .{ .media = m.media, .landing = mediaLanding(app, m.media, x, y) } };
        },
        // The ghost follows the pointer, and shows where the media would land.
        .media => |*m| {
            m.landing = mediaLanding(app, m.media, x, y);
            return true;
        },
        .resize => |rs| {
            var d = &(app.draft orelse return false);
            d.tracks.items[rs.track].height = @max(model.min_track_height, rs.height + y - rs.y);
        },
        .move => app.dragMove(app.view.frameAt(r, x), laneTrack(app, x, y)),
        .marquee => |*box| {
            box.to_x = x;
            box.to_y = y;
            if (!box.active and @abs(x - box.x) + @abs(y - box.y) > 4) box.active = true;
            if (box.active) app.selectBox(r, box.x, box.y, x, y);
            return box.active;
        },
        .trim => |tr| {
            var d = &(app.draft orelse return false);
            const track = &d.tracks.items[tr.track];
            var clip = tr.original;
            const frame = app.snap(r, app.view.frameAt(r, x), tr.track, tr.clip);
            // With Ctrl held, the edge stretches the clip: its footage stays,
            // and its speed changes to fill the new length.
            if (s.SDL_GetModState() & shortcut.modifier != 0) {
                stretch(&clip, track.*, tr.clip, tr.start, frame);
            } else if (tr.start) {
                const delta = frame - tr.original.at;
                clip.at = tr.original.at + delta;
                clip.from = tr.original.from + @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(delta)) * clip.speed)));
                if (clip.from < 0 or clip.at < 0 or clip.from >= clip.to) return false;
            } else {
                clip.to = tr.original.from + @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(frame - tr.original.at)) * clip.speed)));
                if (clip.to <= clip.from) return false;
                // Trimming out can't extend past the end of the source file,
                // except for pictures and animations that loop.
                if (app.currentProject()) |p| if (app.library.byPath(p.media[clip.media].path)) |info| {
                    const limit = p.rate.frames(@as(f64, @floatFromInt(info.info.duration_us)) / 1e6);
                    if (limit > 0 and info.info.loops == 0) clip.to = @min(clip.to, limit);
                };
            }
            if (!track.fits(clip, tr.clip)) return false;
            // Linked clips' edges move as much, where they all fit.
            const base = app.committed() orelse return false;
            var linked = group.partners(allocator, base.*, .{ .track = tr.track, .clip = tr.clip }) catch return false;
            defer linked.deinit(allocator);
            for (linked.items) |ref| {
                const was = base.tracks.items[ref.track].clips.items[ref.clip];
                const moved = trimmedLike(was, tr.original, clip);
                if (moved.from < 0 or moved.to <= moved.from or !d.tracks.items[ref.track].fits(moved, ref.clip)) return false;
            }
            for (linked.items) |ref| {
                const was = base.tracks.items[ref.track].clips.items[ref.clip];
                setTimes(&d.tracks.items[ref.track].clips.items[ref.clip], trimmedLike(was, tr.original, clip));
            }
            setTimes(&track.clips.items[tr.clip], clip);
        },
    }
    // The engine gets the draft once per frame, not once per pointer event.
    if (app.draft != null) app.draft_changed = true;
    return true;
}

fn release(app: *App, x: i32, y: i32) void {
    if (app.press) |pressed| {
        app.press = null;
        if (controlAt(app, x, y) == pressed) activateControl(app, pressed);
        return;
    }
    if (app.pressed_recent) |pressed| {
        app.pressed_recent = null;
        if (app.recent_list.hit(draw.recentRect(app), x, y) == pressed) app.openRecent(pressed);
        return;
    }
    const drag = app.drag;
    app.drag = .none;
    if (drag == .scrollbar) return scrollbars.end(app, drag.scrollbar);
    switch (drag) {
        .media => |m| if (mediaAim(app, x, y)) |aim| app.place(m.media, aim),
        .move => |mv| app.endMove(mv),
        .trim, .resize, .point, .slider => app.endDraft(true),
        .lut_control => lut_panel.release(app),
        .wheel => |w| {
            app.wheels[@backingInt(w.wheel)].end();
            app.masters[@backingInt(w.wheel)].dragging = false;
            app.endDraft(w.moved);
        },
        // A press that only selects a picture leaves the file as it is.
        .picture => |grab| app.endDraft(grab.moved),
        .panel => |held| {
            if (held.moving) if (app.dock_drop) |drop| app.dock.move(app.dockArea(), held.panel, drop);
            app.dock_drop = null;
            app.panelsChanged();
        },
        .divider => app.panelsChanged(),
        else => {},
    }
}

/// Where a pointer event at (x, y) in `place`'s window, in its own units, lands
/// in shared coordinates. Media and panels dragged out of their window land
/// in the window they're over.
fn pointerAt(app: *App, place: windows.Place, x: f32, y: f32) [2]i32 {
    var target = place;
    var tx = x;
    var ty = y;
    const crossing = app.drag == .media or app.drag == .media_pending or app.drag == .panel;
    if (crossing) {
        const screen = windows.toScreen(app.sdlWindow(place), x, y);
        if (app.windows.atScreen(app.window.?, screen[0], screen[1])) |over| {
            target = over.place;
            tx = over.x;
            ty = over.y;
        }
    }
    var rx: f32 = 0;
    var ry: f32 = 0;
    _ = s.SDL_RenderCoordinatesFromWindow(app.rendererFor(target), tx, ty, &rx, &ry);
    const shift = if (target) |region| windows.origin(region) else 0;
    return .{ @as(i32, @intFromFloat(rx)) + shift, @intFromFloat(ry) };
}

/// A panel dragged out of the main window and let go: it opens in a window
/// of its own there. Returns whether it did.
fn dropOutside(app: *App, place: windows.Place, x: f32, y: f32) bool {
    if (app.drag != .panel or !app.drag.panel.moving) return false;
    const screen = windows.toScreen(app.sdlWindow(place), x, y);
    if (app.windows.atScreen(app.window.?, screen[0], screen[1])) |over| if (over.place == null) return false;
    const held = app.drag.panel;
    const region: layout.Region = @fromBackingInt(@intCast(held.panel));
    const r = app.view_layout().rect(region);
    app.drag = .none;
    app.dock_drop = null;
    // The title stays under the pointer.
    const corner = .{ screen[0] - @as(f32, @floatFromInt(held.x - r.x + layout.gap)), screen[1] - @as(f32, @floatFromInt(held.y - r.y + layout.gap)) };
    app.detach(region, corner);
    return true;
}

fn handle(app: *App, event: *s.SDL_Event) bool {
    if (app.library.finish(event) != null) return true;
    if (app.filmstrip) |filmstrip| if (filmstrip.finish(app.rendererFor(app.hostOf(.timeline)), event)) return true;
    if (app.waveforms) |waveforms| if (waveforms.finish(event)) return true;
    if (event.type == app.events.dialog) {
        app.dialogFinished(event);
        return true;
    }
    if (event.type == app.events.frame) {
        app.engine.take(app, upload);
        return true;
    }
    if (event.type == app.events.exported) {
        app.exportFinished(event);
        return true;
    }
    if (event.type == app.events.wake) return true;
    // Window, key, text, and pointer events all say which window they're for.
    const place: windows.Place = app.windows.byId(event.window.windowID);
    const renderer = app.rendererFor(place);
    const shift: i32 = if (place) |region| windows.origin(region) else 0;
    switch (event.type) {
        s.SDL_EVENT_KEY_DOWN => return key(app, event.key.key, event.key.mod),
        s.SDL_EVENT_TEXT_INPUT => if (event.text.text != null) {
            const typed = std.mem.span(event.text.text);
            if (app.settings_window.wantsText()) {
                settings_window.text(app, typed);
            } else if (app.export_panel.wantsText()) {
                export_panel.text(app, typed);
            } else if (app.lut_creator.naming) {
                lut_panel.text(app, typed);
            } else if (app.text_focus) |control| {
                switch (control) {
                    .field => app.text_field.insert(typed) catch {},
                    .size => app.text_size.insert(typed),
                }
                if (control == .field) app.applyText();
            } else return false;
            return true;
        },
        s.SDL_EVENT_MOUSE_BUTTON_DOWN => if (s.SDL_ConvertEventToRenderCoordinates(renderer, event)) {
            const x: i32 = @as(i32, @intFromFloat(event.button.x)) + shift;
            const y: i32 = @intFromFloat(event.button.y);
            switch (event.button.button) {
                s.SDL_BUTTON_LEFT => press(app, x, y, event.button.clicks),
                s.SDL_BUTTON_RIGHT => rightPress(app, x, y),
                else => return false,
            }
            return true;
        },
        s.SDL_EVENT_MOUSE_BUTTON_UP => if (event.button.button == s.SDL_BUTTON_LEFT) {
            if (dropOutside(app, place, event.button.x, event.button.y)) return true;
            const p = pointerAt(app, place, event.button.x, event.button.y);
            const x = p[0];
            const y = p[1];
            release(app, x, y);
            app.hover_edge = edgeAt(app, x, y);
            return true;
        },
        s.SDL_EVENT_MOUSE_MOTION => {
            const p = pointerAt(app, place, event.motion.x, event.motion.y);
            const x = p[0];
            const y = p[1];
            app.pointer = .{ x, y };
            if (app.drag == .scrollbar) {
                scrollbars.drag(app, app.drag.scrollbar, y);
                return true;
            }
            const bars = scrollbars.point(app, x, y);
            if (app.settings_window.open) return settings_window.motion(app, x, y) or bars;
            if (app.export_panel.open) return export_panel.motion(app, x, y) or bars;
            const revealed = app.drag == .none and app.pointWindowControls(.{ x, y });
            const moved = motion(app, x, y);
            // A panel dragged out of the main window drops nowhere in it.
            if (app.drag == .panel and windows.placeOf(x) != null) app.dock_drop = null;
            return moved or revealed or bars;
        },
        s.SDL_EVENT_WINDOW_MOUSE_LEAVE => {
            const had_edge = app.hover_edge != null;
            app.hover_edge = null;
            return app.pointWindowControls(null) or had_edge;
        },
        s.SDL_EVENT_MOUSE_WHEEL => if (s.SDL_ConvertEventToRenderCoordinates(renderer, event)) {
            const x: i32 = @as(i32, @intFromFloat(event.wheel.mouse_x)) + shift;
            const y: i32 = @intFromFloat(event.wheel.mouse_y);
            if (app.settings_window.open) {
                settings_window.wheel(app, x, y, event.wheel.y);
                return true;
            }
            if (app.doc == null) {
                if (draw.recentRect(app).contains(x, y)) app.recent_list.wheel(draw.recentRect(app), event.wheel.y);
                return true;
            }
            if (app.export_panel.open) {
                if (export_panel.bounds(app).contains(x, y)) export_panel.wheel(app, event.wheel.y);
                return true;
            }
            const r = app.view_layout().timeline;
            if (draw.binRect(app).contains(x, y)) {
                app.bin.wheel(draw.binRect(app), event.wheel.y);
            } else if (app.shown(.lut) and lut_panel.controlsView(app).contains(x, y)) {
                lut_panel.scrollBy(app, event.wheel.y);
            } else if (draw.inspectorView(app).contains(x, y)) {
                app.inspector_scroll = draw.inspectorOffset(app) - @as(i32, @intFromFloat(event.wheel.y * 40));
                app.inspector_scroll = draw.inspectorOffset(app);
                app.inspector_bar.show();
            } else if (r.contains(x, y)) {
                const mods = s.SDL_GetModState();
                if (mods & s.SDL_KMOD_CTRL != 0) {
                    if (event.wheel.y != 0) app.zoomTimeline(x, if (event.wheel.y > 0) 1.25 else 0.8);
                } else if (mods & s.SDL_KMOD_SHIFT != 0) {
                    app.view.vscroll -= @intFromFloat(event.wheel.y * 30);
                    app.timeline_bar.show();
                } else {
                    app.view.scroll -= (event.wheel.y - event.wheel.x) * 40 / app.view.zoom;
                }
                app.clampTimelineView();
            }
            return true;
        },
        s.SDL_EVENT_DROP_FILE => if (event.drop.data) |data| {
            const path = std.mem.span(data);
            if (std.mem.endsWith(u8, path, project.extension)) app.openProject(path) else app.importFiles(&.{path});
            return true;
        },
        s.SDL_EVENT_SYSTEM_THEME_CHANGED => {
            app.applyAppearance();
            return true;
        },
        s.SDL_EVENT_WINDOW_CLOSE_REQUESTED => if (place) |region| {
            app.attach(region);
            return true;
        },
        s.SDL_EVENT_WINDOW_FOCUS_GAINED => {
            // A panel's own window gives it the keyboard.
            if (place) |region| app.focus = region;
            return true;
        },
        s.SDL_EVENT_WINDOW_EXPOSED, s.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED, s.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED, s.SDL_EVENT_WINDOW_FOCUS_LOST => return true,
        else => {},
    }
    return false;
}

/// Turns the system's text input on while a text field has the keyboard, so
/// typing arrives as text, and off otherwise, so keys stay shortcuts.
/// Text arrives in the window that has the keyboard.
fn syncTextInput(app: *App) void {
    const typing = app.settings_window.wantsText() or app.export_panel.wantsText() or app.text_focus != null or app.lut_creator.naming;
    const focused = s.SDL_GetKeyboardFocus();
    var all: [windows.count]?*s.SDL_Window = @splat(null);
    all[0] = app.window.?;
    for (std.enums.values(layout.Region)) |region| if (app.windows.open.get(region)) |w| {
        all[windows.index(region)] = w.surface.window;
    };
    for (all) |slot| if (slot) |window| {
        const wanted = typing and (window == focused or (focused == null and window == app.window.?));
        if (wanted != s.SDL_TextInputActive(window)) {
            if (wanted) _ = s.SDL_StartTextInput(window) else _ = s.SDL_StopTextInput(window);
        }
    };
}

test "Ctrl-dragging an edge stretches a clip between its neighbors" {
    const a = std.testing.allocator;
    var track = model.Track{ .kind = .video };
    defer track.deinit(a);
    try track.clips.append(a, .{ .media = 0, .at = 0, .from = 0, .to = 100 });
    try track.clips.append(a, .{ .media = 0, .at = 200, .from = 0, .to = 100 });
    // Dragging the end out to 150 slows the clip to two thirds, keeping its start.
    var clip = track.clips.items[0];
    stretch(&clip, track, 0, false, 150);
    try std.testing.expect(clip.at == 0 and clip.end() <= 150 and clip.end() >= 149 and clip.speed == 0.667);
    // Past the next clip, it stops there.
    stretch(&clip, track, 0, false, 500);
    try std.testing.expect(clip.end() <= 200 and clip.speed == 0.5);
    // Dragging the second clip's start in to 250 speeds it up, keeping its end.
    var second = track.clips.items[1];
    stretch(&second, track, 1, true, 250);
    try std.testing.expect(second.end() == 300 and second.at == 250 and second.speed == 2);
    // The footage never changes.
    try std.testing.expect(clip.from == 0 and clip.to == 100 and second.from == 0 and second.to == 100);
}

test {
    _ = layout;
    _ = @import("media/library.zig");
    _ = @import("project/project.zig");
    _ = @import("timeline/model.zig");
    _ = @import("timeline/group.zig");
    _ = @import("project/edit.zig");
    _ = @import("media/stream.zig");
    _ = @import("render/compose.zig");
    _ = @import("render/place.zig");
    _ = @import("render/text.zig");
    _ = @import("render/grade.zig");
    _ = @import("render/parallel.zig");
    _ = @import("project/document.zig");
    _ = @import("project/recent.zig");
    _ = @import("media/filmstrip.zig");
    _ = @import("media/waveform.zig");
    _ = app_mod;
    _ = draw;
    _ = @import("code_editor.zig");
    _ = @import("engine/playback.zig");
    _ = @import("ui/timeline_view.zig");
    _ = @import("accessibility.zig");
    _ = @import("keymap.zig");
    _ = @import("settings.zig");
    _ = @import("about.zig");
    _ = @import("render/exports.zig");
    _ = windows;
}
