//! Draws the editor. Geometry for buttons lives here too, so hit testing uses
//! exactly what was drawn.
const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const s = backend.c;
const Canvas = backend.Canvas;
const layout = @import("layout.zig");
const media = @import("media/library.zig");
const filmstrip = @import("media/filmstrip.zig");
const model = @import("timeline/model.zig");
const tv = @import("ui/timeline_view.zig");
const shortcut = @import("shortcut.zig");
const export_panel = @import("ui/export_panel.zig");
const scrollbars = @import("ui/scrollbars.zig");
const form = @import("ui/form.zig");
const lut_panel = @import("ui/lut_panel.zig");
const viewer_edit = @import("ui/viewer_edit.zig");
const keymap = @import("keymap.zig");
const settings_window = @import("ui/settings_window.zig");
const app_mod = @import("app.zig");
const windows = @import("windows.zig");
const group = @import("timeline/group.zig");
const App = app_mod.App;
const Control = app_mod.Control;
const Rect = ui.Rect;
const Region = layout.Region;

// --- Geometry ----------------------------------------------------------------

pub fn controlRect(a: *const App, control: Control) Rect {
    const l = a.view_layout();
    return switch (control) {
        // Icon buttons at the right of the header: Settings, Edit as code, then Export.
        .export_project => .{ .x = l.header.w - 8 - 48, .y = 8, .w = 48, .h = 32 },
        .code => .{ .x = l.header.w - 8 - 48 - 8 - 40, .y = 8, .w = 40, .h = 32 },
        // Without a project, Settings sits alone at the top right of the start screen.
        .settings => if (a.doc == null) .{ .x = a.width - 8 - 40, .y = 8, .w = 40, .h = 32 } else .{ .x = l.header.w - 8 - 48 - 8 - 40 - 6 - 40, .y = 8, .w = 40, .h = 32 },
        .panels => .{ .x = l.header.w - 8 - 48 - 8 - 40 - 6 - 40 - 6 - 40, .y = 8, .w = 40, .h = 32 },
        .add_media => addMediaRect(a),
        .play, .play_backward, .jump_back, .jump_forward, .speed => transportRect(l.viewer, control),
        .add_video, .add_audio => addTrackRect(a, if (control == .add_video) .video else .audio),
        .new_project => welcomeButton(a, 0),
        .open_project => welcomeButton(a, 1),
    };
}

/// The part of a button adding a track that can be clicked: it scrolls with
/// the tracks, and only what's inside the track area shows.
fn addTrackRect(a: *const App, kind: model.Kind) Rect {
    const timeline = a.timeline() orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const r = a.view_layout().timeline;
    const shown = a.view.addRect(r, timeline.*, kind);
    const area = tv.View.trackArea(r);
    const top = @max(shown.y, area.y);
    const bottom = @min(shown.y + shown.h, area.y + area.h);
    return .{ .x = shown.x, .y = top, .w = shown.w, .h = @max(0, bottom - top) };
}

const welcome_button_width = 200;
const welcome_width = 2 * welcome_button_width + 12;
/// From the top of the wordmark to the top of the buttons.
const welcome_above_buttons = 104;
/// From the top of the buttons to the top of the recent projects list.
const welcome_above_list = 40 + 32 + 28;

/// The top of the welcome buttons. The wordmark, buttons, and recent projects
/// are centered together, and the list scrolls when the window is too short.
fn welcomeTop(a: *const App) i32 {
    const count = a.recent.paths.items.len;
    if (count == 0) return @divTrunc(a.height, 2) + 20;
    const list = a.recent_list.list.contentHeight(welcome_width);
    const total = welcome_above_buttons + welcome_above_list + list;
    return @max(32, @divTrunc(a.height - total, 2)) + welcome_above_buttons;
}

pub fn welcomeButton(a: *const App, i: usize) Rect {
    const x = @divTrunc(a.width - welcome_width, 2) + @as(i32, @intCast(i)) * (welcome_button_width + 12);
    return .{ .x = x, .y = welcomeTop(a), .w = welcome_button_width, .h = 40 };
}

pub fn recentRect(a: *const App) Rect {
    const y = welcomeTop(a) + welcome_above_list;
    const list = a.recent_list.list.contentHeight(welcome_width);
    return .{ .x = @divTrunc(a.width - welcome_width, 2), .y = y, .w = welcome_width, .h = @max(0, @min(list, a.height - 24 - y)) };
}

pub fn binRect(a: *const App) Rect {
    const r = a.view_layout().media;
    return .{ .x = r.x + 4, .y = r.y + 40, .w = r.w - 8, .h = r.h - 44 };
}
/// The + button in Media's title row, before its Hide button, that imports
/// files or adds text.
/// Left of the Media panel's title-row buttons.
fn addMediaRect(a: *const App) Rect {
    var buttons: u8 = 0;
    for ([_]@FieldType(app_mod.TitleButton, "action"){ .hide, .detach, .attach }) |action| {
        if (a.titleButtonRect(.{ .region = .media, .action = action }) != null) buttons += 1;
    }
    var r = ui.Dock.actionRect(a.view_layout().media, @max(buttons, 1));
    r.x -= 4;
    return r;
}

/// The part of the Inspector that scrolls: everything below its title row.
pub fn inspectorView(a: *const App) Rect {
    const r = a.view_layout().inspector;
    return .{ .x = r.x, .y = r.y + 40, .w = r.w, .h = @max(0, r.h - 44) };
}

/// The top of the Inspector's content, as scrolled.
fn inspectorTop(a: *const App) i32 {
    return a.view_layout().inspector.y + 44 - inspectorOffset(a);
}

/// How far the Inspector is scrolled, kept within its content.
pub fn inspectorOffset(a: *const App) i32 {
    const room = inspectorContent(a) - inspectorView(a).h;
    return std.math.clamp(a.inspector_scroll, 0, @max(0, room));
}

/// How tall the Inspector's content is, from the top of its view. Every
/// control's place depends on it, so for a clip, whose details are always the
/// same rows, it's worked out without filling them in.
pub fn inspectorContent(a: *const App) i32 {
    const kind = a.selectedClipKind() orelse {
        var info = Inspector{};
        info.fill(a);
        return detailsHeight(info.count);
    };
    const properties: i32 = @intCast(model.Property.of(kind).len);
    return detailsHeight(Inspector.clip_details) + 32 + textSectionHeight(a) + speedSectionHeight(a) + colorSectionHeight(a) + 18 + properties * 56 - 20;
}

fn detailsHeight(count: usize) i32 {
    return 4 + 32 + @as(i32, @intCast(count)) * 30 + 8;
}

/// Scrolls the Inspector so the focused property's slider shows.
pub fn revealProperty(a: *App) void {
    var info = Inspector{};
    info.fill(a);
    const r = propertySliderRect(a, info.count, a.inspector_property);
    const v = inspectorView(a);
    // The property's name sits above its slider.
    const top = r.y - 26;
    const bottom = r.y + r.h + 8;
    if (top < v.y) a.inspector_scroll = inspectorOffset(a) - (v.y - top);
    if (bottom > v.y + v.h) a.inspector_scroll = inspectorOffset(a) + bottom - (v.y + v.h);
    a.inspector_bar.show();
}

/// Where the Inspector's sections start below a clip's `entries` details.
fn sectionsTop(a: *const App, entries: usize) i32 {
    return inspectorTop(a) + 32 + @as(i32, @intCast(entries)) * 30 + 40;
}

/// A text clip's words, below its details.
pub fn textFieldRect(a: *const App, entries: usize) Rect {
    const r = a.view_layout().inspector;
    return .{ .x = r.x + 14, .y = sectionsTop(a, entries), .w = r.w - 28, .h = 92 };
}

/// A text clip's size, below its words.
pub fn textSizeRect(a: *const App, entries: usize) Rect {
    const field = textFieldRect(a, entries);
    return .{ .x = field.x + 72, .y = field.y + field.h + 14, .w = @min(160, field.w - 72), .h = 32 };
}

const swatch = 24;
const swatch_gap = 6;

fn swatchesPerRow(a: *const App) usize {
    const w = a.view_layout().inspector.w - 28 - 72;
    return @max(1, @as(usize, @intCast(@max(0, @divTrunc(w + swatch_gap, swatch + swatch_gap)))));
}

/// Text color `i`'s swatch, beside "Color".
pub fn swatchRect(a: *const App, entries: usize, i: usize) Rect {
    const size = textSizeRect(a, entries);
    const per_row = swatchesPerRow(a);
    return .{
        .x = size.x + @as(i32, @intCast(i % per_row)) * (swatch + swatch_gap),
        .y = size.y + size.h + 16 + @as(i32, @intCast(i / per_row)) * (swatch + swatch_gap),
        .w = swatch,
        .h = swatch,
    };
}

/// How much room a text clip's section takes, or 0 for other clips.
fn textSectionHeight(a: *const App) i32 {
    if (a.selectedText() == null) return 0;
    const rows: i32 = @intCast((app_mod.text_colors.len + swatchesPerRow(a) - 1) / swatchesPerRow(a));
    return 92 + 14 + 32 + 16 + rows * (swatch + swatch_gap) + 56;
}

/// The Inspector's speed buttons for the selected clip, below its `entries` details.
pub fn speedRect(a: *const App, entries: usize, i: usize) Rect {
    const r = a.view_layout().inspector;
    const per_row = 5;
    const w = @divTrunc(r.w - 28 - (per_row - 1) * 6, per_row);
    const top = sectionsTop(a, entries) + textSectionHeight(a);
    return .{ .x = r.x + 14 + @as(i32, @intCast(i % per_row)) * (w + 6), .y = top + @as(i32, @intCast(i / per_row)) * 38, .w = w, .h = 32 };
}

/// The height of the speed buttons' rows.
const speed_rows_height: i32 = ((app_mod.speeds.len + 4) / 5) * 38;

/// Whether the selected clip has speeds to choose: text plays the same at any.
pub fn showsSpeed(a: *const App) bool {
    return a.selectedClipKind() != null and a.selectedText() == null;
}

/// How much room the speed section takes, up to the next section's top.
fn speedSectionHeight(a: *const App) i32 {
    return if (showsSpeed(a)) speed_rows_height + 52 else 0;
}

// --- Color ---------------------------------------------------------------------

/// Whether the selected clip has a picture to grade.
pub fn showsColor(a: *const App) bool {
    return a.selectedClipKind() == .video;
}

/// The top of the color section, below speed; its title sits above it.
fn colorTop(a: *const App, entries: usize) i32 {
    return sectionsTop(a, entries) + textSectionHeight(a) + speedSectionHeight(a);
}

/// A row of the color section: its name at the left, a button to the right.
fn colorRow(a: *const App, entries: usize, row: i32) Rect {
    const r = a.view_layout().inspector;
    return .{ .x = r.x + 14 + 72, .y = colorTop(a, entries) + row * 42, .w = r.w - 28 - 72, .h = 32 };
}

pub fn inputRect(a: *const App, entries: usize) Rect {
    return colorRow(a, entries, 0);
}

pub fn lutRect(a: *const App, entries: usize) Rect {
    return colorRow(a, entries, 1);
}

/// How wide each of the three wheels is.
fn wheelSize(a: *const App) i32 {
    const w = a.view_layout().inspector.w - 28;
    return std.math.clamp(@divTrunc(w - 2 * 12, 3), 48, 120);
}

/// Color wheel `i`, Lift, Gamma, then Gain, below the menus.
pub fn wheelRect(a: *const App, entries: usize, i: usize) Rect {
    const r = a.view_layout().inspector;
    const size = wheelSize(a);
    const used = 3 * size + 2 * 12;
    const left = r.x + 14 + @divTrunc(r.w - 28 - used, 2);
    return .{ .x = left + @as(i32, @intCast(i)) * (size + 12), .y = colorTop(a, entries) + 2 * 42 + 8, .w = size, .h = size };
}

/// Wheel `i`'s master slider, under its name.
pub fn masterRect(a: *const App, entries: usize, i: usize) Rect {
    const wheel = wheelRect(a, entries, i);
    return .{ .x = wheel.x - 6, .y = wheel.y + wheel.h + 24, .w = wheel.w + 12, .h = 28 };
}

/// How much room the color section takes, up to the next section's top.
fn colorSectionHeight(a: *const App) i32 {
    if (!showsColor(a)) return 0;
    return 2 * 42 + 8 + wheelSize(a) + 24 + 28 + 52;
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
    if (a.doc == null) {
        drawWelcome(a, c);
        return settings_window.draw(a, c);
    }
    if (a.filmstrip) |strip| strip.beginFrame();
    drawHeader(a, c);
    const moving: ?ui.Dock.Panel = if (a.drag == .panel and a.drag.panel.moving) a.drag.panel.panel else null;
    for (std.enums.values(Region)) |region| {
        if (a.dock.shown(layout.panel(region))) drawPanel(a, c, region, moving);
    }
    const area = a.dockArea();
    const divider: ?ui.Dock.Divider = if (a.drag == .divider) a.drag.divider else if (a.drag == .none) a.hover_divider else null;
    if (divider) |d| ui.Dock.drawDivider(c, a.dock.dividerRect(a.dock.rects(area), d), a.dock.axis(d), t);
    if (moving != null) if (a.dock_drop) |drop| ui.Dock.drawDrop(c, a.dock.previewRect(area, drop), t);
    drawOverlays(a, c, null);
    export_panel.draw(a, c);
    drawTip(a, c);
    settings_window.draw(a, c);
}

/// A panel in a window of its own, filling it. `c` is shifted to the window.
pub fn drawWindow(a: *const App, c: Canvas, region: Region) void {
    c.color(a.theme.background);
    _ = s.SDL_RenderClear(c.renderer);
    if (a.doc == null) return;
    drawPanel(a, c, region, null);
    drawOverlays(a, c, region);
}

/// What floats over the panels in window `place`: a menu opened there, and
/// media dragged over it.
fn drawOverlays(a: *const App, c: Canvas, place: windows.Place) void {
    if (a.drag == .media and windows.placeOf(a.pointer[0]) == place) drawMediaGhost(a, c);
    if (a.menu.anchor) |anchor| if (windows.placeOf(anchor.x) == place) a.menu.draw(c, a.viewport(), a.theme);
}

/// A panel's background, title, title-row buttons, and contents.
fn drawPanel(a: *const App, c: Canvas, region: Region, moving: ?ui.Dock.Panel) void {
    const t = a.theme;
    const r = a.view_layout().rect(region);
    const p = layout.panel(region);
    const detached = a.windows.has(region);
    // The panel being moved fades back, so the drop area reads above it.
    var panel = c;
    if (moving == p) panel.opacity *= 0.45;
    if (a.keyboard_focus and a.focus == region) panel.rounded(.{ .x = r.x - 2, .y = r.y - 2, .w = r.w + 4, .h = r.h + 4 }, ui.Dock.radius + 2, t.ring);
    panel.rounded(r, ui.Dock.radius, t.panel);
    const hovered = a.dock.hovered == p or moving == p;
    if (detached) {
        panel.text(r.x + 14, r.y + 11, region.title(), t.ink);
        const back = app_mod.TitleButton{ .region = region, .action = .attach };
        if (a.titleButtonRect(back)) |spot| {
            const over = std.meta.eql(a.hover_title, back);
            (ui.Button{ .label = "Return to main window", .icon = ui.Icon.lucide.arrow_down_left_from_square, .label_hidden = true, .subdued = true }).drawQuiet(panel, spot, t, if (over) 0.8 else 0);
        }
    } else {
        // The grip slides in before the title, which moves aside for it.
        a.dock.drawGrip(panel, p, r.x + 12, r.y + 10, t);
        panel.text(r.x + 14 + a.dock.titleShift(p), r.y + 11, region.title(), if (a.focus == region or hovered) t.ink else t.muted);
        const hide = app_mod.TitleButton{ .region = region, .action = .hide };
        if (a.titleButtonRect(hide)) |spot| a.dock.drawClose(panel, p, spot, std.meta.eql(a.hover_title, hide), t);
        const out = app_mod.TitleButton{ .region = region, .action = .detach };
        if (a.titleButtonRect(out)) |spot| a.dock.drawAction(panel, p, spot, "Open in new window", ui.Icon.lucide.arrow_up_right_from_square, std.meta.eql(a.hover_title, out), t);
    }
    const clipped = panel.clipTo(r);
    defer clipped.unclip(c);
    switch (region) {
        .media => drawMedia(a, clipped),
        .viewer => drawViewer(a, clipped),
        .inspector => drawInspector(a, clipped),
        .timeline => drawTimeline(a, clipped),
        .lut => lut_panel.draw(a, clipped),
    }
}

/// The name and first shortcut of the header button the pointer rests on, below it.
fn drawTip(a: *const App, c: Canvas) void {
    if (!a.tip.open) return;
    const control = a.tip_for orelse return;
    const name: []const u8, const action: keymap.Action = switch (control) {
        .settings => .{ "Settings", .settings },
        .panels => .{ "Panels", .panels_menu },
        .code => .{ "Edit as code", .edit_as_code },
        .export_project => .{ "Export", .export_panel },
        else => return,
    };
    var keys: [48]u8 = undefined;
    var text: [96]u8 = undefined;
    const label = if (a.settings.keymap.first(action)) |b|
        std.fmt.bufPrintSentinel(&text, "{s}   {s}", .{ name, b.format(&keys) }, 0) catch return
    else
        std.fmt.bufPrintSentinel(&text, "{s}", .{name}, 0) catch return;
    const anchor = controlRect(a, control);
    const w = c.measure(label) + 24;
    const x = std.math.clamp(anchor.x + @divTrunc(anchor.w - w, 2), 8, a.width - 8 - w);
    (ui.Tooltip{ .text = label }).draw(c, .{ .x = x, .y = anchor.y + anchor.h + 8, .w = w, .h = 28 }, a.theme);
}

fn button(c: Canvas, r: Rect, label: [:0]const u8, t: ui.Theme, primary: bool, down: bool) void {
    (ui.Button{ .label = label, .down = down, .secondary = !primary }).draw(c, r, t, false);
}

pub const welcome_buttons = [_]struct { label: [:0]const u8, control: Control, shortcut: ui.Kbd }{
    .{ .label = "New project", .control = .new_project, .shortcut = .{ .keys = &.{ shortcut.cap, "N" }, .spoken = shortcut.name(false, "N") } },
    .{ .label = "Open project", .control = .open_project, .shortcut = .{ .keys = &.{ shortcut.cap, "O" }, .spoken = shortcut.name(false, "O") } },
};

fn drawWelcome(a: *const App, c: Canvas) void {
    const t = a.theme;
    const top = welcomeTop(a);
    c.typeAt(@divTrunc(a.width, 2), top - 84, "cutl1ne", t.ink, 34, true);
    c.centerSized(.{ .x = 0, .y = top - 52, .w = a.width, .h = 30 }, "Edit video in the editor or in code. Projects are .c1 files.", t.muted, 15);
    for (welcome_buttons, 0..) |b, i| {
        const welcome_button = ui.Button{ .label = b.label, .down = a.press == b.control, .secondary = i != 0, .shortcut = b.shortcut };
        welcome_button.draw(c, welcomeButton(a, i), t, a.keyboard_focus and a.welcome_focus == i);
    }
    (ui.Button{ .label = "Settings", .icon = ui.Icon.lucide.settings, .label_hidden = true, .secondary = true, .down = a.press == .settings }).draw(c, controlRect(a, .settings), t, false);
    if (a.statusText()) |text| {
        var buffer: [256]u8 = undefined;
        var line: [260]u8 = undefined;
        c.centerSized(.{ .x = 0, .y = top + 48, .w = a.width, .h = 20 }, terminated(&line, ui.fitText(c, text, a.width - 80, &buffer)), if (a.status_error) t.error_ink else t.muted, 13);
    }
    if (a.recent.paths.items.len > 0) drawRecent(a, c);
}

fn drawRecent(a: *const App, c: Canvas) void {
    const t = a.theme;
    const body = recentRect(a);
    const focused = a.keyboard_focus and a.welcome_focus == 2;
    c.typeAt(body.x + 16, body.y - 24, "Recent projects", t.muted, 13, false);
    const home = s.SDL_GetUserFolder(s.SDL_FOLDER_HOME);
    const list = c.clipTo(body);
    defer list.unclip(c);
    const range = a.recent_list.visible(body);
    for (range[0]..range[1]) |i| {
        const path = a.recent.paths.items[i];
        const row = a.recent_list.rowRect(body, i);
        a.recent_list.drawRow(list, row, t, focused and a.recent_list.selected == i, focused, a.hover_recent == i);
        const text_w = row.w - 24;
        var buffer: [256]u8 = undefined;
        list.text(row.x + 12, row.y + 6, ui.fitText(list, std.fs.path.stem(path), text_w, &buffer), t.ink);
        var folder_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var fitted: [std.fs.max_path_bytes]u8 = undefined;
        // Canvas.measure is for 14-point text; the folder is drawn at 12.
        const folder = fitFolder(list, folderName(path, home, &folder_buffer), @divTrunc(text_w * 14, 12), &fitted);
        list.typeAt(row.x + 12, row.y + 27, folder, t.muted, 12, false);
    }
    a.recent_list.drawScrollbar(list, body, t);
}

/// `folder` fitted to `width` by replacing its leading folders with "…", since
/// the folders nearest the project say the most about it.
fn fitFolder(c: anytype, folder: []const u8, width: i32, buffer: []u8) []const u8 {
    if (c.measure(folder) <= width) return folder;
    var rest = folder;
    while (std.mem.indexOfAnyPos(u8, rest, 1, "/\\")) |i| {
        rest = rest[i..];
        const shortened = std.fmt.bufPrint(buffer, "…{s}", .{rest}) catch return folder;
        if (c.measure(shortened) <= width) return shortened;
    }
    return std.fmt.bufPrint(buffer, "…{s}", .{rest}) catch folder;
}

test "long folders keep their last folders" {
    const Measure = struct {
        // Every byte is one unit wide.
        pub fn measure(_: @This(), text: []const u8) i32 {
            return @intCast(text.len);
        }
    };
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("~/films", fitFolder(Measure{}, "~/films", 10, &buffer));
    // "…" is three bytes.
    try std.testing.expectEqualStrings("…/c/films", fitFolder(Measure{}, "/a/b/c/films", 11, &buffer));
    try std.testing.expectEqualStrings("…/films", fitFolder(Measure{}, "/a/b/c/films", 2, &buffer));
}

/// The folder holding `path`, with the home folder written as `~`.
fn folderName(path: []const u8, home: ?[*:0]const u8, buffer: []u8) []const u8 {
    const dir = std.fs.path.dirname(path) orelse return path;
    const prefix = std.mem.trimEnd(u8, std.mem.span(home orelse return dir), "/\\");
    if (prefix.len == 0 or !std.mem.startsWith(u8, dir, prefix)) return dir;
    const rest = dir[prefix.len..];
    if (rest.len > 0 and rest[0] != '/' and rest[0] != '\\') return dir;
    return std.fmt.bufPrint(buffer, "~{s}", .{rest}) catch dir;
}

test "folders under home are written with a tilde" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("~/films", folderName("/home/ana/films/a.c1", "/home/ana/", &buffer));
    try std.testing.expectEqualStrings("~", folderName("/home/ana/a.c1", "/home/ana/", &buffer));
    try std.testing.expectEqualStrings("/home/anabel", folderName("/home/anabel/a.c1", "/home/ana/", &buffer));
    try std.testing.expectEqualStrings("/srv", folderName("/srv/a.c1", null, &buffer));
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
        const right = controlRect(a, .settings).x - 16;
        var buffer: [256]u8 = undefined;
        const is_error = doc.problem != null or a.status_error;
        c.text(x, 15, ui.fitText(c, text, right - x, &buffer), if (is_error) t.error_ink else t.muted);
    }
    // Screen readers hear these buttons' labels; see accessibility.zig.
    (ui.Button{ .label = "Panels", .icon = ui.Icon.lucide.layout_dashboard, .label_hidden = true, .secondary = true, .down = a.press == .panels }).draw(c, controlRect(a, .panels), t, false);
    (ui.Button{ .label = "Settings", .icon = ui.Icon.lucide.settings, .label_hidden = true, .secondary = true, .down = a.press == .settings }).draw(c, controlRect(a, .settings), t, false);
    (ui.Button{ .label = "Edit as code", .icon = ui.Icon.lucide.code, .label_hidden = true, .secondary = true, .down = a.press == .code }).draw(c, controlRect(a, .code), t, false);
    export_panel.drawButton(a, c, controlRect(a, .export_project));
}

fn drawMedia(a: *const App, c: Canvas) void {
    const t = a.theme;
    const p = a.currentProject() orelse return;
    const hover: f32 = if (a.press == .add_media) 1 else if (a.hover_add_media) 0.7 else 0;
    (ui.Button{ .label = "Add to Media", .icon = ui.Icon.lucide.plus, .label_hidden = true, .subdued = true }).drawQuiet(c, addMediaRect(a), t, hover);
    const body = binRect(a);
    if (p.media.len == 0) {
        (ui.Empty{ .title = "No media", .description = "Drop files here, or press " ++ shortcut.name(false, "I") ++ "." }).draw(c, body, t);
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
        if (m.text) |words| {
            // Text shows a letter in its color.
            list.centerSized(thumb, "Aa", if (words.color == 0x000000) 0x8c8c8c else words.color, 15);
            const text_x = thumb.x + thumb.w + 12;
            const row_text = list.clipTo(.{ .x = text_x, .y = row.y, .w = row.x + row.w - text_x - 8, .h = row.h });
            defer row_text.unclip(list);
            row_text.text(text_x, row.y + 8, m.label(), t.ink);
            row_text.typeAt(text_x, row.y + 29, "Text", t.muted, 12, false);
            continue;
        }
        const clip = a.library.byPath(m.path);
        if (clip) |info| {
            if (info.poster(windows.index(a.drawing))) |texture| list.image(texture, layout.fitInside(thumb, info.info.poster_width, info.info.poster_height)) else if (info.state == .ready and info.info.has_video == 0) list.centerSized(thumb, "Audio", 0x8c8c8c, 11);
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
                if (info.info.still != 0) break :blk std.fmt.bufPrint(&buffer, "Image  ·  {d} × {d}", .{ info.info.width, info.info.height }) catch "";
                break :blk if (info.info.has_video != 0) std.fmt.bufPrint(&buffer, "{s}  ·  {d} × {d}", .{ length, info.info.width, info.info.height }) catch "" else std.fmt.bufPrint(&buffer, "{s}  ·  audio", .{length}) catch "";
            },
        } else "Reading…";
        row_text.typeAt(text_x, row.y + 29, detail, if (clip != null and clip.?.state == .failed) t.error_ink else t.muted, 12, false);
    }
    a.bin.drawScrollbar(list, body, t);
}

/// The viewer's transport bar along its bottom: jump back, play backwards, play,
/// and jump forward, centered under the picture, with the speed at the right.
fn transportRect(v: Rect, control: Control) Rect {
    const y = v.y + v.h - 46;
    const h = 36;
    // The two play buttons sit either side of the center.
    const center = v.x + @divTrunc(v.w, 2);
    return switch (control) {
        .jump_back => .{ .x = center - 4 - 40 - 8 - jump_width, .y = y, .w = jump_width, .h = h },
        .play_backward => .{ .x = center - 4 - 40, .y = y, .w = 40, .h = h },
        .play => .{ .x = center + 4, .y = y, .w = 40, .h = h },
        .jump_forward => .{ .x = center + 4 + 40 + 8, .y = y, .w = jump_width, .h = h },
        .speed => .{ .x = v.x + v.w - 12 - 76, .y = y, .w = 76, .h = h },
        else => unreachable,
    };
}

const jump_width = 64;

fn drawViewer(a: *const App, c: Canvas) void {
    const t = a.theme;
    const p = a.currentProject() orelse return;
    const frame = a.viewerFrame();
    c.rounded(frame, 4, 0x000000);
    if (a.texture) |texture| {
        c.image(texture, layout.fitInside(frame, @intCast(p.width), @intCast(p.height)));
    }
    if (a.duration() == 0) c.center(frame, "Drag media onto the timeline", 0x8c8c8c);
    viewer_edit.draw(a, c);
    // Each play button shows pause while it's the one playing.
    const forward = a.engine.playing and a.engine.direction > 0;
    const backward = a.engine.playing and a.engine.direction < 0;
    const lucide = ui.Icon.lucide;
    const buttons = [_]ui.Button{
        .{ .label = "Jump back", .icon = lucide.rotate_ccw, .secondary = true },
        .{ .label = "Play backwards", .icon = if (backward) lucide.pause else lucide.play.mirrored(), .label_hidden = true, .secondary = true },
        // Play is the bar's primary action.
        .{ .label = "Play", .icon = if (forward) lucide.pause else lucide.play, .label_hidden = true },
        .{ .label = "Jump forward", .icon = lucide.rotate_cw, .secondary = true },
        .{ .label = app_mod.speed_labels[a.transport_speed], .icon = lucide.gauge, .secondary = true },
    };
    const controls = [_]Control{ .jump_back, .play_backward, .play, .jump_forward, .speed };
    for (buttons, controls) |template, control| {
        var b = template;
        b.down = a.press == control;
        // The jump buttons show how far they go.
        if (control == .jump_back or control == .jump_forward) b.label = a.jumpShort();
        b.draw(c, controlRect(a, control), t, false);
    }

    // The time sits at the left, shortened when the bar is narrow.
    const v = a.view_layout().viewer;
    const room = controlRect(a, .jump_back).x - (v.x + 14) - 12;
    var a_buffer: [16]u8 = undefined;
    var b_buffer: [16]u8 = undefined;
    var line: [48]u8 = undefined;
    const now = model.formatTime(&a_buffer, a.playhead, p.rate);
    const full = std.fmt.bufPrintSentinel(&line, "{s} / {s}", .{ now, model.formatTime(&b_buffer, a.duration(), p.rate) }, 0) catch "";
    // Decided with the widest digits, so the label doesn't flip as the time changes.
    const label = if (c.measure("88:88:88:88 / 88:88:88:88") <= room) full else if (c.measure("88:88:88:88") <= room) now else "";
    c.text(v.x + 14, controlRect(a, .play).y + 8, label, t.ink);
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

    /// How many details a clip has: its track, start, length, and source in and out.
    pub const clip_details = 5;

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
            if (a.selection.clip) |ci| {
                const clip = track.clips.items[ci];
                var b: [16]u8 = undefined;
                self.mode = .clip;
                self.speed = clip.speed;
                self.title = p.media[clip.media].label();
                self.add("Track", "{s}", .{name});
                self.add("Starts", "{s}", .{model.formatTime(&b, clip.at, p.rate)});
                self.add("Length", "{s}", .{model.formatTime(&b, clip.length(), p.rate)});
                self.add("Source in", "{s}", .{model.formatTime(&b, clip.from, p.rate)});
                self.add("Source out", "{s}", .{model.formatTime(&b, clip.to, p.rate)});
                std.debug.assert(self.count == clip_details);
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
        self.title = m.label();
        if (m.text) |words| {
            self.subtitle = "Text";
            self.add("Size", "{d} px", .{words.size});
            self.add("Color", "#{x:0>6}", .{words.color});
            return;
        }
        const clip = a.library.byPath(m.path) orelse return;
        if (clip.state != .ready) {
            self.subtitle = if (clip.state == .reading) "Reading…" else "Can't read this file";
            return;
        }
        const info = &clip.info;
        if (info.still != 0) {
            self.add("Resolution", "{d} × {d}", .{ info.width, info.height });
            self.add("Format", "{s}", .{media.imageFormatName(info.videoCodec())});
            self.add("File", "{s}", .{std.fs.path.basename(m.path)});
            return;
        }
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
    var info = Inspector{};
    info.fill(a);
    if (info.mode == .empty) {
        const body = Rect{ .x = r.x + 14, .y = r.y + 44, .w = r.w - 28, .h = r.h - 52 };
        (ui.Empty{ .title = "Nothing selected", .description = "Select a file, a track, or a clip." }).draw(c, body, t);
        return;
    }
    const view = inspectorView(a);
    // Focus rings around the controls reach past their edges.
    const scrolled = c.clipTo(.{ .x = view.x, .y = view.y, .w = view.w, .h = view.h });
    defer scrolled.unclip(c);
    drawInspectorContent(a, scrolled, info);
    scrollbars.drawBar(a, scrolled, .inspector);
}

fn drawInspectorContent(a: *const App, c: Canvas, info: Inspector) void {
    const t = a.theme;
    const r = a.view_layout().inspector;
    const body = Rect{ .x = r.x + 14, .y = inspectorTop(a), .w = r.w - 28, .h = inspectorContent(a) };
    c.text(body.x, body.y, info.title, t.ink);
    if (info.subtitle.len > 0) c.text(body.x, body.y + 30, info.subtitle, if (std.mem.eql(u8, info.subtitle, "Can't read this file")) t.error_ink else t.muted);
    (ui.PropertyList{ .entries = info.entries[0..info.count] }).draw(c, .{ .x = body.x, .y = body.y + 32, .w = body.w, .h = body.h - 32 }, t);
    if (info.mode != .clip) return;
    drawTextSection(a, c, info);
    if (showsSpeed(a)) drawClipSpeeds(a, c, info);
    if (showsColor(a)) drawColor(a, c, info);
    drawClipProperties(a, c, info.count);
}

/// A text clip's words, size, and color.
fn drawTextSection(a: *const App, c: Canvas, info: Inspector) void {
    const t = a.theme;
    _ = a.selectedText() orelse return;
    const field = textFieldRect(a, info.count);
    c.text(field.x, field.y - 28, "Text", t.muted);
    const keyboard = a.focus == .inspector;
    if (keyboard and a.text_focus == .field) form.focusRing(c, field, 8, t);
    a.text_field.draw(c, field, t, keyboard and a.text_focus == .field);
    const size = textSizeRect(a, info.count);
    c.text(field.x, size.y + 7, "Size", t.ink);
    a.text_size.draw(c, size, t, keyboard and a.text_focus == .size);
    const first = swatchRect(a, info.count, 0);
    c.text(field.x, first.y + 2, "Color", t.ink);
    const current = a.selectedText().?.text.color;
    for (app_mod.text_colors, 0..) |color, i| {
        const r = swatchRect(a, info.count, i);
        // The chosen color has a ring around it.
        if (color.rgb == current) c.rounded(.{ .x = r.x - 3, .y = r.y - 3, .w = r.w + 6, .h = r.h + 6 }, 8, t.ink);
        c.rounded(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, 7, t.panel);
        c.rounded(r, 6, color.rgb);
    }
}

/// The selected clip's input, LUT, and color wheels.
fn drawColor(a: *const App, c: Canvas, info: Inspector) void {
    const t = a.theme;
    const p = a.currentProject() orelse return;
    const clip = a.selectedClip() orelse return;
    const input = inputRect(a, info.count);
    const left = input.x - 72;
    c.text(left, input.y - 28, "Color", t.muted);
    c.text(left, input.y + 7, "Input", t.ink);
    menuButton(a, c, input, clip.input.label(), .input);
    const lut = lutRect(a, info.count);
    c.text(left, lut.y + 7, "LUT", t.ink);
    var name: [72]u8 = undefined;
    const lut_name: [:0]const u8 = if (clip.lut) |l| (if (l < p.luts.len) terminated(&name, p.luts[l].name) else "None") else "None";
    menuButton(a, c, lut, lut_name, .lut);
    for (a.wheels, a.masters, 0..) |wheel, master, i| {
        const r = wheelRect(a, info.count, i);
        wheel.draw(c, r, t, false);
        c.centerSized(.{ .x = r.x, .y = r.y + r.h + 2, .w = r.w, .h = 20 }, wheel.label, t.muted, 12);
        master.draw(c, masterRect(a, info.count, i), t, false);
    }
}

/// A button that opens a menu of choices, showing the current one.
fn menuButton(a: *const App, c: Canvas, r: Rect, label: [:0]const u8, which: app_mod.MenuFor) void {
    const open = if (a.menu_for) |m| std.meta.activeTag(m) == std.meta.activeTag(which) else false;
    (ui.Button{ .label = label, .secondary = true, .down = open }).draw(c, r, a.theme, false);
}

/// The selected clip's speeds, as buttons. Speeds that would run into the next
/// clip are disabled.
fn drawClipSpeeds(a: *const App, c: Canvas, info: Inspector) void {
    const t = a.theme;
    c.text(speedRect(a, info.count, 0).x, speedRect(a, info.count, 0).y - 28, "Speed", t.muted);
    const view = inspectorView(a);
    for (app_mod.speeds, 0..) |speed, i| {
        const sr = speedRect(a, info.count, i);
        if (sr.y + sr.h + 4 < view.y or sr.y - 4 > view.y + view.h) continue;
        const active = @abs(info.speed - speed) < 1e-6;
        const room = active or a.speedFits(speed);
        if (active and a.keyboard_focus and a.focus == .inspector) c.rounded(.{ .x = sr.x - 3, .y = sr.y - 3, .w = sr.w + 6, .h = sr.h + 6 }, 10, t.ring);
        if (active) ui.raisedFace(c, sr, 7, t.ink, t, 1.2) else c.rounded(sr, 7, ui.blend(t.panel, t.raised, if (room) 0.6 else 0.25));
        var sl: [8]u8 = undefined;
        c.centerSized(sr, std.fmt.bufPrintSentinel(&sl, "{d}×", .{speed}, 0) catch "", if (active) t.panel else if (room) t.ink else t.muted, 13);
    }
}

/// The selected clip's properties in the Inspector, below its details: each
/// property's name and value over a slider.
fn drawClipProperties(a: *const App, c: Canvas, entries: usize) void {
    const t = a.theme;
    const kind = a.selectedClipKind() orelse return;
    const first = propertySliderRect(a, entries, 0);
    c.text(first.x + 10, first.y - 46, "Properties", t.muted);
    const view = inspectorView(a);
    for (model.Property.of(kind), 0..) |property, i| {
        const r = propertySliderRect(a, entries, i);
        // Rows scrolled out of view aren't drawn.
        if (r.y + r.h + 4 < view.y or r.y - 26 > view.y + view.h) continue;
        const value = a.inspectedValue(property) orelse continue;
        var buffer: [16]u8 = undefined;
        const text = app_mod.formatValue(&buffer, property, value, a.frameSize());
        c.typeAt(r.x + 10, r.y - 18, property.label(), t.ink, 13, false);
        c.typeAt(r.x + r.w - 10 - @divTrunc(c.measure(text) * 13, 14), r.y - 18, text, t.muted, 13, false);
        const range = property.range();
        const slider = ui.Slider{ .label = property.label(), .range = .{ .min = range[0], .max = range[1], .value = value } };
        slider.draw(c, r, t, a.keyboard_focus and a.focus == .inspector and a.inspector_property == i);
    }
}

/// The Inspector's slider for the selected clip's `i`th property, below its
/// `entries` details.
pub fn propertySliderRect(a: *const App, entries: usize, i: usize) Rect {
    const r = a.view_layout().inspector;
    // Properties' title sits where the next section's would.
    const top = sectionsTop(a, entries) + textSectionHeight(a) + speedSectionHeight(a) + colorSectionHeight(a) + 18;
    return .{ .x = r.x + 4, .y = top + @as(i32, @intCast(i)) * 56, .w = r.w - 8, .h = 28 };
}

/// The value a slider at `r` gives for `property` at pointer `x`.
pub fn sliderValue(r: Rect, property: model.Property, x: i32) f32 {
    const range = property.range();
    var slider = ui.Slider{ .label = "", .range = .{ .min = range[0], .max = range[1] }, .step = 0 };
    _ = slider.begin(r, x, r.y);
    return @floatCast(slider.range.value);
}

fn drawTimeline(a: *const App, c: Canvas) void {
    const t = a.theme;
    const r = a.view_layout().timeline;
    const p = a.currentProject() orelse return;
    const timeline = a.timeline() orelse return;
    const view = a.view;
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
    // Clips linked to a selected one show as selected too, as they move with it.
    var picked_buffer: [app_mod.Selection.max_more + 1]app_mod.Ref = undefined;
    const picked = a.selection.clips(&picked_buffer);
    var links_buffer: [app_mod.Selection.max_more + 1]u32 = undefined;
    var links_len: usize = 0;
    for (picked) |ref| if (ref.track < timeline.tracks.items.len and ref.clip < timeline.tracks.items[ref.track].clips.items.len) {
        if (timeline.tracks.items[ref.track].clips.items[ref.clip].link) |l| {
            links_buffer[links_len] = l;
            links_len += 1;
        }
    };
    const links = links_buffer[0..links_len];
    var tracks = tv.View.order(timeline.*);
    while (tracks.next()) |ti| {
        const track = timeline.tracks.items[ti];
        const row = view.row(r, timeline.*, ti);
        if (row.y + row.h < area.y or row.y > area.y + area.h) continue;
        const selected_track = a.selection.track == ti and a.selection.clip == null;
        const head = Rect{ .x = row.x, .y = row.y, .w = tv.head_width, .h = row.h };
        tracks_clip.rounded(head, 6, if (selected_track) t.raised else ui.blend(t.panel, t.background, 0.4));
        var label: [8]u8 = undefined;
        tracks_clip.text(head.x + 10, head.y + 8, tv.trackLabel(&label, timeline.*, ti), if (selected_track) t.ink else t.muted);
        if (selected_track and a.keyboard_focus and a.focus == .timeline) tracks_clip.pill(.{ .x = head.x + 3, .y = head.y + 8, .w = 3, .h = head.h - 16 }, t.ring);
        // Shows or hides the lanes of the clips' properties.
        const expand = tv.View.expandRect(row);
        tracks_clip.icon(if (track.expanded) ui.Icon.lucide.chevron_down else ui.Icon.lucide.chevron_right, .{ .x = expand.x + 2, .y = expand.y + 2, .w = 16, .h = 16 }, if (a.hover_expand == ti) t.ink else t.muted);
        // The grip for resizing sits under each header, and lights up while in use.
        const grip = Rect{ .x = head.x + @divTrunc(head.w, 2) - 10, .y = head.y + head.h - 4, .w = 20, .h = 2 };
        const resizing = if (a.activeEdge()) |edge| edge == .resize and edge.resize == ti else false;
        if (resizing) tracks_clip.glow(.{ .x = grip.x - 2, .y = grip.y - 1, .w = grip.w + 4, .h = grip.h + 2 }, 3, trim_color, 0.4);
        tracks_clip.pill(grip, if (resizing) trim_color else ui.blend(t.panel, t.muted, 0.5));
        const lanes = tv.View.lanes(r);
        tracks_clip.rounded(.{ .x = lanes.x, .y = row.y, .w = lanes.w, .h = row.h }, 6, ui.blend(t.panel, t.background, 0.3));
        const lane_clip = tracks_clip.clipTo(.{ .x = lanes.x, .y = row.y, .w = lanes.w, .h = row.h });
        defer lane_clip.unclip(tracks_clip);
        for (track.clips.items, 0..) |clip, ci| {
            const cr = view.clipRect(r, timeline.*, ti, ci);
            if (cr.x > lanes.x + lanes.w or cr.x + cr.w < lanes.x) continue;
            const fill = if (track.kind == .video) ui.blend(t.panel, 0x5b7fb8, 0.42) else ui.blend(t.panel, 0x4f9a6c, 0.42);
            const chosen = a.selection.has(.{ .track = ti, .clip = ci }) or
                (if (clip.link) |l| std.mem.indexOfScalar(u32, links, l) != null else false);
            lane_clip.rounded(cr, 5, fill);
            const inner = lane_clip.clipTo(.{ .x = cr.x + 1, .y = cr.y, .w = @max(0, cr.w - 2), .h = cr.h });
            // A clip at another speed says so after its name.
            var name_buffer: [300]u8 = undefined;
            const name = if (clip.speed != 1)
                std.fmt.bufPrint(&name_buffer, "{s} · {d}×", .{ p.media[clip.media].label(), @round(clip.speed * 100) / 100 }) catch p.media[clip.media].label()
            else
                p.media[clip.media].label();
            const file = a.library.byPath(p.media[clip.media].path);
            const strip = track.kind == .video and cr.h >= 24 and file != null and file.?.info.has_video != 0;
            if (strip) {
                drawFilmstrip(a, inner, .{ .x = cr.x + 2, .y = cr.y + 2, .w = cr.w - 4, .h = cr.h - 4 }, lanes, ti, ci, file.?, p.rate);
                // A dark label keeps the name readable over the pictures.
                const name_w = @divTrunc(c.measure(name) * 12, 14);
                const label_w = name_w + 12 + if (clip.link != null) @as(i32, 18) else 0;
                var shade = inner;
                shade.opacity *= 0.6;
                shade.rounded(.{ .x = cr.x + 5, .y = cr.y + 5, .w = label_w, .h = 18 }, 4, 0x000000);
                inner.typeAt(cr.x + 11, cr.y + 6, name, 0xffffff, 12, false);
                if (clip.link != null) inner.icon(ui.Icon.lucide.link_2, .{ .x = cr.x + 15 + name_w, .y = cr.y + 8, .w = 12, .h = 12 }, 0xffffff);
            } else {
                const sound = track.kind == .audio and file != null and file.?.info.has_audio != 0;
                if (sound) drawWaveform(a, inner, .{ .x = cr.x + 2, .y = cr.y + 2, .w = cr.w - 4, .h = cr.h - 4 }, lanes, ti, ci, file.?, p.rate, ui.blend(fill, 0xffffff, 0.45));
                inner.typeAt(cr.x + 8, cr.y + 4, name, t.ink, 12, false);
                // Linked clips say so after their name.
                if (clip.link != null) inner.icon(ui.Icon.lucide.link_2, .{ .x = cr.x + 12 + @divTrunc(c.measure(name) * 12, 14), .y = cr.y + 6, .w = 12, .h = 12 }, t.ink);
            }
            inner.unclip(lane_clip);
            // Inside the clip's edge, so a clip at the lane's start isn't cut off.
            if (chosen) lane_clip.outline(cr, 5, 2, t.ink);
            if (a.activeEdge()) |edge| switch (edge) {
                .trim => |e| if (e.track == ti and e.clip == ci) drawTrimEdge(lane_clip, cr, e.start),
                .resize => {},
            };
        }
    }
    var expanded = tv.View.order(timeline.*);
    while (expanded.next()) |ti| drawProperties(a, tracks_clip, r, timeline, ti, area);
    // Screen readers hear "Add video track" and "Add audio track"; see accessibility.zig.
    for ([_]model.Kind{ .video, .audio }) |kind| {
        // Laid out like the track it adds: its name where a track's name sits,
        // and a plus in the middle. Screen readers hear "Add video track".
        var buffer: [8]u8 = undefined;
        const label = tv.nextTrackLabel(&buffer, timeline.*, kind);
        const pressed = a.press == (if (kind == .video) Control.add_video else Control.add_audio);
        // Dragged media that would make a new track lights up the row it'd take.
        const adding = if (mediaLanding(a)) |spot| (if (spot.track(kind)) |n| n >= timeline.count(kind) else false) else false;
        const hover: f32 = if (pressed) 1 else if (a.hover_add == kind or adding) 0.7 else 0;
        const box = view.addRect(r, timeline.*, kind);
        (ui.Button{ .label = label, .icon = ui.Icon.lucide.plus, .label_hidden = true, .subdued = true }).drawQuiet(tracks_clip, box, t, hover);
        tracks_clip.text(box.x + 10, box.y + 8, label, ui.blend(t.muted, t.ink, hover));
    }
    if (mediaLanding(a)) |spot| drawLanding(a, tracks_clip, r, timeline, spot);
    if (a.drag == .marquee and a.drag.marquee.active) {
        const m = a.drag.marquee;
        const box = Rect{ .x = @min(m.x, m.to_x), .y = @min(m.y, m.to_y), .w = @intCast(@abs(m.to_x - m.x)), .h = @intCast(@abs(m.to_y - m.y)) };
        var faint = tracks_clip;
        faint.opacity *= 0.12;
        faint.fill(box, t.ring);
        tracks_clip.outline(box, 0, 1, t.ring);
    }
    // Shows when the tracks don't all fit, so a row cut off at the edge reads as scrollable.
    scrollbars.drawBar(a, tracks_clip, .timeline);

    // Playhead.
    const x = view.xAt(r, a.playhead);
    const lanes = tv.View.lanes(r);
    if (x >= lanes.x and x <= lanes.x + lanes.w) {
        c.rounded(.{ .x = x - 5, .y = ruler.y + 14, .w = 11, .h = 10 }, 3, t.ink);
        c.fill(.{ .x = x, .y = ruler.y + 20, .w = 1, .h = area.y + area.h - ruler.y - 20 }, t.ink);
    }
}

/// A color for each kind of track's clips.
fn kindColor(kind: model.Kind) u24 {
    return if (kind == .video) 0x5b7fb8 else 0x4f9a6c;
}

/// An expanded track's property lanes: each property's name and its value at
/// the playhead at the left, and every clip's curve across the lane.
fn drawProperties(a: *const App, c: Canvas, r: Rect, timeline: *const model.Timeline, ti: usize, area: Rect) void {
    const t = a.theme;
    const track = timeline.tracks.items[ti];
    if (!track.expanded) return;
    const lanes = tv.View.lanes(r);
    for (model.Property.of(track.kind), 0..) |property, pi| {
        const lane = a.view.propertyRow(r, timeline.*, ti, pi);
        if (lane.y + lane.h < area.y or lane.y > area.y + area.h) continue;
        const head = Rect{ .x = lane.x, .y = lane.y, .w = tv.head_width, .h = lane.h };
        c.rounded(head, 6, ui.blend(t.panel, t.background, 0.25));
        c.typeAt(head.x + 10, head.y + 5, property.label(), t.muted, 11, false);
        if (track.clipAt(a.playhead)) |ci| {
            const value = track.clips.items[ci].value(property, @floatFromInt(track.sourceFrame(ci, a.playhead)));
            var buffer: [16]u8 = undefined;
            c.typeAt(head.x + 10, head.y + 20, app_mod.formatValue(&buffer, property, value, a.frameSize()), t.ink, 12, false);
        }
        const body = Rect{ .x = lanes.x, .y = lane.y, .w = lanes.w, .h = lane.h };
        c.rounded(body, 6, ui.blend(t.panel, t.background, 0.2));
        const clipped = c.clipTo(body);
        defer clipped.unclip(c);
        for (track.clips.items, 0..) |clip, ci| {
            const cr = a.view.clipRect(r, timeline.*, ti, ci);
            if (cr.x > body.x + body.w or cr.x + cr.w < body.x) continue;
            clipped.rounded(.{ .x = cr.x, .y = lane.y + 2, .w = cr.w, .h = lane.h - 4 }, 5, ui.blend(t.panel, kindColor(track.kind), 0.16));
            drawCurve(a, clipped, r, lane, body, track, clip, property, ti, ci);
        }
    }
}

/// The line `drawCurve` draws, kept between frames so drawing doesn't allocate.
var curve_line: std.ArrayList([2]f32) = .empty;

/// A clip's curve in a property lane: a tinted area under an anti-aliased
/// line, with a dot at each point. The curve is straight between points, so
/// the line runs from the clip's visible start through each point to its
/// visible end. A curve without points shows its default value, dimmer.
fn drawCurve(a: *const App, c: Canvas, r: Rect, lane: Rect, visible: Rect, track: model.Track, clip: model.Clip, property: model.Property, ti: usize, ci: usize) void {
    const t = a.theme;
    const cr = a.view.clipRect(r, a.timeline().?.*, ti, ci);
    const x0: f32 = @floatFromInt(@max(cr.x, visible.x));
    const x1: f32 = @floatFromInt(@min(cr.x + cr.w, visible.x + visible.w));
    if (x1 <= x0) return;
    const curve = clip.curves.getPtrConst(property);
    const color = kindColor(track.kind);
    const default = property.default();
    const points = curve.slice();
    // Only the points in view: from the first after the visible start to the
    // first past the visible end.
    const first = curve.after(a.view.sourceFrameAt(r, clip, x0));
    const last = curve.after(a.view.sourceFrameAt(r, clip, x1));
    curve_line.clearRetainingCapacity();
    curve_line.ensureTotalCapacity(std.heap.c_allocator, last - first + 2) catch return;
    curve_line.appendAssumeCapacity(.{ x0, tv.View.curveHeight(lane, property, curve.at(a.view.sourceFrameAt(r, clip, x0), default)) });
    for (points[first..last]) |point| {
        const x = a.view.sourceX(r, clip, @floatFromInt(point.frame));
        curve_line.appendAssumeCapacity(.{ std.math.clamp(x, x0, x1), tv.View.curveHeight(lane, property, point.value) });
    }
    curve_line.appendAssumeCapacity(.{ x1, tv.View.curveHeight(lane, property, curve.at(a.view.sourceFrameAt(r, clip, x1), default)) });
    var area = c;
    area.opacity *= 0.3;
    area.fillUnder(curve_line.items, @floatFromInt(lane.y + lane.h - 3), color);
    c.polyline(curve_line.items, 1.5, ui.blend(color, 0xffffff, if (points.len == 0) 0.2 else 0.55));
    const ours = struct {
        fn index(ref: ?app_mod.PointRef, track_index: usize, clip_index: usize, prop: model.Property) ?usize {
            const p = ref orelse return null;
            return if (p.track == track_index and p.clip == clip_index and p.property == prop) p.index else null;
        }
    };
    const dragged = ours.index(if (a.drag == .point) a.drag.point else null, ti, ci, property);
    const hovered = ours.index(a.hover_point, ti, ci, property);
    // Markers reach a little past the edges, so a point just out of view still shows half.
    const from = curve.after(a.view.sourceFrameAt(r, clip, x0 - 6)) -| 1;
    const to = curve.after(a.view.sourceFrameAt(r, clip, x1 + 6));
    curve_dots.clearRetainingCapacity();
    curve_dots.ensureTotalCapacity(std.heap.c_allocator, to - from) catch return;
    for (points[from..to], from..) |point, i| {
        if (i == dragged) continue;
        // Where points crowd closer than a marker's reach, only the line shows;
        // the one under the pointer still gets its marker.
        const px = a.view.sourceX(r, clip, @floatFromInt(point.frame));
        const roomy = (i == 0 or px - a.view.sourceX(r, clip, @floatFromInt(points[i - 1].frame)) >= marker_spacing) and
            (i + 1 == points.len or a.view.sourceX(r, clip, @floatFromInt(points[i + 1].frame)) - px >= marker_spacing);
        if (!roomy and i != hovered) continue;
        curve_dots.appendAssumeCapacity(.{ px, tv.View.curveHeight(lane, property, point.value) });
    }
    c.dots(curve_dots.items, 4, 1, 0xffffff, ui.blend(color, 0x000000, 0.4));
    if (dragged) |i| {
        const point = points[i];
        c.dots(&.{.{ a.view.sourceX(r, clip, @floatFromInt(point.frame)), tv.View.curveHeight(lane, property, point.value) }}, 5, 2, 0xffffff, t.ring);
    }
}

/// How far apart points must be, across, for each to show a marker.
const marker_spacing = 10;

/// The markers `drawCurve` draws, kept between frames so drawing doesn't allocate.
var curve_dots: std.ArrayList([2]f32) = .empty;

/// Fills a video clip's `area` with frames of its file: each tile shows the frame
/// under it. Only tiles inside `visible` are drawn; until a tile's frame is
/// decoded, the file's poster stands in.
fn drawFilmstrip(a: *const App, c: Canvas, area: Rect, visible: Rect, track_index: usize, clip_index: usize, file: *const media.Clip, rate: model.Rate) void {
    const timeline = a.timeline() orelse return;
    const track = timeline.tracks.items[track_index];
    const clip = track.clips.items[clip_index];
    const info = file.info;
    const aspect: f32 = if (info.width > 0 and info.height > 0) @as(f32, @floatFromInt(info.width)) / @as(f32, @floatFromInt(info.height)) else 16.0 / 9.0;
    const tile_w: i32 = @max(16, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(area.h)) * aspect))));
    const thumb_w: u32 = @intFromFloat(std.math.clamp(@round(@as(f32, filmstrip.height) * aspect), 16, 320));
    const r = a.view_layout().timeline;
    const frames_per_tile = @as(f64, @floatFromInt(tile_w)) / a.view.zoom * clip.speed;
    const first: i32 = @max(0, @divFloor(visible.x - area.x, tile_w));
    const last: i32 = @divFloor(@min(visible.x + visible.w, area.x + area.w) - area.x, tile_w);
    var j = first;
    while (j <= last) : (j += 1) {
        const tile = Rect{ .x = area.x + j * tile_w, .y = area.y, .w = tile_w, .h = area.h };
        // The frame under the tile's middle, or under what's left of it at the clip's end.
        const middle = @min(tile.x + @divTrunc(tile_w, 2), area.x + area.w - 1);
        const at = std.math.clamp(a.view.frameAt(r, middle), clip.at, clip.end() - 1);
        const frame = filmstrip.snap(track.sourceFrame(clip_index, at), frames_per_tile);
        const texture = if (a.filmstrip) |strip| strip.get(.{ .media = file.id, .frame = frame }, file.path, rate.seconds(frame), thumb_w) else null;
        if (texture orelse file.poster(windows.index(a.drawing))) |picture| c.image(picture, tile);
    }
}

/// Draws an audio clip's waveform in `area`, mirrored about its middle: each
/// column shows the loudest sound in the time it covers. Only columns inside
/// `visible` are drawn, all in one batch.
fn drawWaveform(a: *const App, c: Canvas, area: Rect, visible: Rect, track_index: usize, clip_index: usize, file: *const media.Clip, rate: model.Rate, color: u24) void {
    const waves = a.waveforms orelse return;
    const peaks = waves.get(file.id, file.path, @as(f64, @floatFromInt(file.info.duration_us)) / 1e6) orelse return;
    const timeline = a.timeline() orelse return;
    const track = timeline.tracks.items[track_index];
    const clip = track.clips.items[clip_index];
    const r = a.view_layout().timeline;
    // Source seconds at a column's left edge: the clip's start, plus the timeline
    // time from its start scaled by the track's speed.
    const clip_x = a.view.xAt(r, clip.at);
    const seconds_per_pixel = rate.seconds(1) / a.view.zoom * clip.speed;
    const source_start = rate.seconds(clip.from);
    const fps = @as(f64, @floatFromInt(rate.num)) / @as(f64, @floatFromInt(rate.den));
    const step = 2;
    const x0 = @max(area.x, visible.x);
    const x1 = @min(area.x + area.w, visible.x + visible.w);
    const middle: f32 = @as(f32, @floatFromInt(area.y)) + @as(f32, @floatFromInt(area.h)) / 2;
    const reach: f32 = @as(f32, @floatFromInt(area.h)) / 2 - 1;
    var columns: [2048]s.SDL_FRect = undefined;
    var n: usize = 0;
    var x = x0;
    c.color(color);
    while (x < x1) : (x += step) {
        // A full batch is drawn, and the waveform carries on in the next.
        if (n == columns.len) {
            _ = s.SDL_RenderFillRects(c.renderer, &columns, @intCast(n));
            n = 0;
        }
        const from = source_start + @as(f64, @floatFromInt(x - clip_x)) * seconds_per_pixel;
        // The clip's volume shapes the waveform, so fades show on the clip itself.
        const gain = clip.value(.volume, from * fps);
        const level = @min(1, peaks.level(from, from + step * seconds_per_pixel) * gain);
        // A square root keeps quiet passages visible.
        const half: i32 = @intFromFloat(@max(1, @round(@sqrt(level) * reach)));
        columns[n] = c.rect(.{ .x = x, .y = @as(i32, @intFromFloat(@round(middle))) - half, .w = step - 1, .h = 2 * half });
        n += 1;
    }
    _ = s.SDL_RenderFillRects(c.renderer, &columns, @intCast(n));
}

/// Trim handles glow amber, as trim tools commonly do in editors.
const trim_color: u24 = 0xf2b84b;

/// A bar along the clip edge being trimmed or about to be, with a glow that
/// fades into the clip and never spills outside it.
fn drawTrimEdge(c: Canvas, clip: Rect, start: bool) void {
    const w = 3;
    // Inset from the clip's rounded corners.
    const bar = Rect{ .x = if (start) clip.x + 1 else clip.x + clip.w - w - 1, .y = clip.y + 4, .w = w, .h = clip.h - 8 };
    const reach = @min(10, @divTrunc(clip.w, 3));
    var faint = c;
    for (0..@intCast(@max(0, reach))) |i| {
        const step: i32 = @intCast(i);
        const fade = 1 - @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(reach));
        faint.opacity = c.opacity * 0.4 * fade * fade;
        const x = if (start) bar.x + w + step else bar.x - 1 - step;
        faint.fill(.{ .x = x, .y = bar.y, .w = 1, .h = bar.h }, trim_color);
    }
    c.pill(bar, trim_color);
}

/// Where the media being dragged would land, if it's over the timeline.
fn mediaLanding(a: *const App) ?app_mod.Placement {
    return if (a.drag == .media) a.drag.media.landing else null;
}

/// Ghosts of the clips dragged media would make, on the tracks they'd land on:
/// existing tracks, or the rows that add new ones. A line marks where they start.
fn drawLanding(a: *const App, c: Canvas, r: Rect, timeline: *const model.Timeline, spot: app_mod.Placement) void {
    const t = a.theme;
    const p = a.currentProject() orelse return;
    const lanes = tv.View.lanes(r);
    const area = tv.View.trackArea(r);
    const x0 = a.view.xAt(r, spot.clip.at);
    const x1 = a.view.xAt(r, spot.clip.end());
    const clipped = c.clipTo(.{ .x = lanes.x, .y = area.y, .w = lanes.w, .h = area.h });
    defer clipped.unclip(c);
    var faint = clipped;
    faint.opacity *= 0.7;
    faint.fill(.{ .x = x0, .y = area.y, .w = 1, .h = area.h }, t.ink);
    for ([_]model.Kind{ .video, .audio }) |kind| {
        const ordinal = spot.track(kind) orelse continue;
        const row = if (group.trackOf(timeline.*, kind, ordinal)) |ti| a.view.row(r, timeline.*, ti) else a.view.addRect(r, timeline.*, kind);
        const ghost = Rect{ .x = x0, .y = row.y + 2, .w = @max(2, x1 - x0), .h = row.h - 4 };
        var shade = clipped;
        shade.opacity *= 0.6;
        shade.rounded(ghost, 5, ui.blend(t.panel, kindColor(kind), 0.6));
        clipped.outline(ghost, 5, 2, ui.blend(kindColor(kind), 0xffffff, 0.35));
        const inner = clipped.clipTo(.{ .x = ghost.x + 1, .y = ghost.y, .w = @max(0, ghost.w - 2), .h = ghost.h });
        inner.typeAt(ghost.x + 8, ghost.y + 4, p.media[spot.clip.media].name, t.ink, 12, false);
        inner.unclip(clipped);
    }
}

fn drawMediaGhost(a: *const App, c: Canvas) void {
    // Over the timeline, the clips it would make show instead.
    if (a.drag.media.landing != null) return;
    const p = a.currentProject() orelse return;
    const m = p.media[a.drag.media.media];
    const r = Rect{ .x = a.pointer[0] + 10, .y = a.pointer[1] + 10, .w = c.measure(m.name) + 20, .h = 28 };
    c.shadow(r, 8, 4, 2, a.theme);
    c.rounded(r, 8, a.theme.raised);
    var name: [256]u8 = undefined;
    c.center(r, terminated(&name, m.name), a.theme.ink);
}
