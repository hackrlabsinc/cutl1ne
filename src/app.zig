//! Editor state and every change the user can make. Drawing lives in draw.zig;
//! the event loop in main.zig feeds input here.
const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const s = backend.c;
const layout = @import("layout.zig");
const viewer_edit = @import("ui/viewer_edit.zig");
const lut_panel = @import("ui/lut_panel.zig");
const text_render = @import("render/text.zig");

/// Measures text on the UI thread; see `App.textSize`.
var ui_typesetter: text_render.Typesetter = .{};
var text_sizes: std.AutoHashMapUnmanaged(u64, [2]f32) = .empty;
const media = @import("media/library.zig");
const model = @import("timeline/model.zig");
const project = @import("project/project.zig");
const Document = @import("project/document.zig").Document;
const document = @import("project/document.zig");
const compose = @import("render/compose.zig");
const Engine = @import("engine/playback.zig").Engine;
const timeline_view = @import("ui/timeline_view.zig");
const View = timeline_view.View;
const code_editor = @import("code_editor.zig");
const user_files = @import("user_files.zig");
const Filmstrip = @import("media/filmstrip.zig").Filmstrip;
const Waveforms = @import("media/waveform.zig").Waveforms;
const cursors = @import("ui/cursors.zig");
const Recent = @import("project/recent.zig").Recent;
const Exports = @import("render/exports.zig").Exports;
const export_panel = @import("ui/export_panel.zig");
const settings_window = @import("ui/settings_window.zig");
const shortcut = @import("shortcut.zig");
const settings_mod = @import("settings.zig");
const windows = @import("windows.zig");
const group = @import("timeline/group.zig");
pub const Ref = group.Ref;
pub const Settings = settings_mod.Settings;
const Rect = ui.Rect;
const Region = layout.Region;

pub const allocator = std.heap.c_allocator;

/// A property's place among the lanes of a track of `kind`.
pub fn propertyIndex(kind: model.Kind, property: model.Property) usize {
    return std.mem.indexOfScalar(model.Property, model.Property.of(kind), property) orelse 0;
}

/// A property value for people, in a frame `size` pixels wide and high: a
/// percentage, a signed change, pixels, or degrees.
pub fn formatValue(buffer: []u8, property: model.Property, v: f32, size: [2]u32) []const u8 {
    const shown: i32 = @intFromFloat(@round(property.display(v, size)));
    const sign = if (shown > 0 and property.unit() != .percent) "+" else "";
    if (property.unit() == .stops) {
        const stops = @round(v * 10) / 10;
        return (if (stops > 0) std.fmt.bufPrint(buffer, "+{d} stops", .{stops}) else std.fmt.bufPrint(buffer, "{d} stops", .{stops})) catch "";
    }
    return switch (property.unit()) {
        .stops => unreachable,
        .percent, .change => std.fmt.bufPrint(buffer, "{s}{d}%", .{ sign, shown }),
        .pixels_across, .pixels_down => std.fmt.bufPrint(buffer, "{s}{d} px", .{ sign, shown }),
        .degrees => std.fmt.bufPrint(buffer, "{s}{d}°", .{ sign, shown }),
    } catch "";
}

/// What a track's menu offers, in order; see `chooseMenu`.
const track_actions = [_][:0]const u8{"Delete track"};

/// What the open menu acts on.
pub const MenuFor = union(enum) { track: usize, clip, speed, jump, panels, add, input, lut, lut_input };

/// The color inputs a clip can have, as the Inspector's menu lists them.
const input_labels = blk: {
    var labels: [std.enums.values(model.ColorInput).len][:0]const u8 = undefined;
    for (std.enums.values(model.ColorInput), 0..) |input, i| labels[i] = input.label();
    break :blk labels;
};

/// The most LUTs the LUT menu lists, after None and before Import LUT.
pub const lut_menu_size = 24;

/// The color wheels, in the order the Inspector shows them.
pub const Wheel = enum { lift, gamma, gain };

/// What the Media panel's + button adds, in order; see `chooseMenu`.
const add_labels = [_][:0]const u8{ "Import video…", "Import audio…", "Import images…", "Text" };

/// What an import offers to pick: files of one kind, or any media.
pub const ImportKind = enum { any, video, audio, images };

/// The Panels menu's items, one per panel in `Region` order.
const panel_labels = blk: {
    var labels: [std.enums.values(Region).len][:0]const u8 = undefined;
    for (std.enums.values(Region), 0..) |region, i| labels[i] = region.title();
    break :blk labels;
};

/// A button in a panel's title row: Hide, and moving the panel to a window
/// of its own or back.
pub const TitleButton = struct {
    region: Region,
    action: enum { hide, detach, attach },
};

/// Playback speeds offered by the speed button, in both directions.
pub const transport_speeds = [_]f64{ 0.25, 0.5, 1, 1.5, 2, 4 };
pub const speed_labels = [_][:0]const u8{ "0.25×", "0.5×", "1×", "1.5×", "2×", "4×" };

/// How far the jump buttons can move the playhead. `seconds` of 0 is one frame.
pub const Jump = struct { label: [:0]const u8, short: [:0]const u8, seconds: i64 };
pub const jumps = [_]Jump{
    .{ .label = "1 frame", .short = "1f", .seconds = 0 },
    .{ .label = "1 second", .short = "1s", .seconds = 1 },
    .{ .label = "5 seconds", .short = "5s", .seconds = 5 },
    .{ .label = "10 seconds", .short = "10s", .seconds = 10 },
    .{ .label = "30 seconds", .short = "30s", .seconds = 30 },
    .{ .label = "1 minute", .short = "1m", .seconds = 60 },
};
const jump_labels = blk: {
    var labels: [jumps.len][:0]const u8 = undefined;
    for (jumps, 0..) |j, i| labels[i] = j.label;
    break :blk labels;
};

/// Reads a saved jump setting, such as `jump = 5s`.
fn parseJump(text: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '=');
        const key = std.mem.trim(u8, parts.next() orelse continue, " \t\r");
        const value = std.mem.trim(u8, parts.next() orelse continue, " \t\r");
        if (!std.mem.eql(u8, key, "jump")) continue;
        for (jumps, 0..) |j, i| if (std.mem.eql(u8, j.short, value)) return i;
    }
    return null;
}

test "the saved jump setting reads back, and unknown values are ignored" {
    try std.testing.expectEqual(@as(?usize, 3), parseJump("jump = 10s\n"));
    try std.testing.expectEqual(@as(?usize, 0), parseJump("other = 1\njump=1f"));
    try std.testing.expect(parseJump("jump = 7s") == null);
}

/// Track speeds offered by Shift+[ and Shift+], and by the Inspector.
pub const speeds = [_]f64{ 0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4 };

/// The selected track, or clips: `clip` is the one the Inspector shows, and
/// `more` the others chosen with it, such as by Shift-clicking them.
pub const Selection = struct {
    track: ?usize = null,
    clip: ?usize = null,
    more: [max_more]Ref = undefined,
    more_len: usize = 0,

    pub const max_more = 255;

    /// Every selected clip, the Inspector's first.
    pub fn clips(self: *const Selection, out: *[max_more + 1]Ref) []Ref {
        const ti = self.track orelse return out[0..0];
        const ci = self.clip orelse return out[0..0];
        out[0] = .{ .track = ti, .clip = ci };
        @memcpy(out[1 .. 1 + self.more_len], self.more[0..self.more_len]);
        return out[0 .. 1 + self.more_len];
    }

    pub fn has(self: *const Selection, ref: Ref) bool {
        if (self.track == ref.track and self.clip == ref.clip) return true;
        return group.has(self.more[0..self.more_len], ref);
    }

    /// Adds `ref`, which the Inspector then shows.
    pub fn add(self: *Selection, ref: Ref) void {
        if (self.has(ref)) return self.lead(ref);
        if (self.clip) |ci| if (self.more_len < max_more) {
            self.more[self.more_len] = .{ .track = self.track.?, .clip = ci };
            self.more_len += 1;
        };
        self.track = ref.track;
        self.clip = ref.clip;
    }

    /// Makes `ref`, already selected, the one the Inspector shows.
    pub fn lead(self: *Selection, ref: Ref) void {
        const i = group.indexOf(self.more[0..self.more_len], ref) orelse return;
        self.more[i] = .{ .track = self.track.?, .clip = self.clip.? };
        self.track = ref.track;
        self.clip = ref.clip;
    }

    pub fn remove(self: *Selection, ref: Ref) void {
        if (group.indexOf(self.more[0..self.more_len], ref)) |i| {
            self.more[i] = self.more[self.more_len - 1];
            self.more_len -= 1;
        } else if (self.track == ref.track and self.clip == ref.clip) {
            if (self.more_len == 0) {
                self.clip = null;
                return;
            }
            self.more_len -= 1;
            self.track = self.more[self.more_len].track;
            self.clip = self.more[self.more_len].clip;
        }
    }

    /// Exactly `refs`, the first shown in the Inspector.
    pub fn of(refs: []const Ref) Selection {
        if (refs.len == 0) return .{};
        var out = Selection{ .track = refs[0].track, .clip = refs[0].clip };
        out.more_len = @min(refs.len - 1, max_more);
        @memcpy(out.more[0..out.more_len], refs[1 .. 1 + out.more_len]);
        return out;
    }
};

pub const Drag = union(enum) {
    none,
    scrub,
    /// A press on a media row that becomes a drag once the pointer moves.
    media_pending: struct { media: u32, x: i32, y: i32 },
    /// Media dragged from the bin; `landing` is where it would go if dropped now.
    media: struct { media: u32, landing: ?Placement = null },
    /// Selected clips, and those linked to them, moving together; see
    /// `App.moving`. `track` and `clip` are the one held, as the file had it,
    /// `grab` how far into it the pointer is, and `dt` and `tracks` how far
    /// the group has gone.
    move: struct { track: usize, clip: usize, grab: i64, dt: i64 = 0, tracks: isize = 0 },
    /// A box dragged across the tracks, selecting the clips it touches.
    marquee: struct { x: i32, y: i32, to_x: i32, to_y: i32, active: bool = false },
    trim: struct { track: usize, clip: usize, start: bool, original: model.Clip },
    /// A point on a clip's property curve, being dragged.
    point: PointRef,
    /// A property slider in the Inspector.
    slider: model.Property,
    /// A control in the LUT creator; see `lut_panel.Grab`.
    lut_control,
    /// A color wheel's puck, or its master slider, in the Inspector.
    wheel: struct { wheel: Wheel, master: bool, moved: bool = false },
    /// A clip's picture in the viewer, moving, scaling, or turning.
    picture: viewer_edit.Grab,
    resize: struct { track: usize, y: i32, height: i32 },
    /// A panel picked up by its title, which moves once the pointer travels.
    panel: struct { panel: ui.Dock.Panel, x: i32, y: i32, moving: bool },
    /// The gap between two panels, resizing them.
    divider: ui.Dock.Divider,
    /// A scrollbar, held to scroll its view.
    scrollbar: @import("ui/scrollbars.zig").Id,
};

/// Where media dropped on the timeline aims: a frame, and a track it prefers,
/// or a new track of a kind when it's over the row that adds one.
pub const Aim = struct { at: i64, track: ?usize = null, new: ?model.Kind = null };

/// Where media lands: its clip, and which video and audio track, counting
/// from 0 among tracks of each kind, its picture and sound go on. Together
/// they take tracks with the same number, as V2 and A2. Tracks past those
/// there are now are added.
pub const Placement = struct {
    clip: model.Clip,
    video: ?usize = null,
    audio: ?usize = null,

    pub fn track(self: Placement, kind: model.Kind) ?usize {
        return if (kind == .video) self.video else self.audio;
    }
};

/// A point on a clip's property curve.
pub const PointRef = struct { track: usize, clip: usize, property: model.Property, index: usize };

pub const Edge = union(enum) {
    trim: struct { track: usize, clip: usize, start: bool },
    resize: usize,

    /// The edge being dragged, if the drag is a trim or a resize.
    pub fn ofDrag(drag: Drag) ?Edge {
        return switch (drag) {
            .trim => |t| .{ .trim = .{ .track = t.track, .clip = t.clip, .start = t.start } },
            .resize => |r| .{ .resize = r.track },
            else => null,
        };
    }
};

/// Buttons and other click targets outside the panels' own content.
/// The Inspector's controls for a text clip that take the keyboard.
pub const TextControl = enum { field, size };

/// The colors offered for text.
pub const text_colors = [_]struct { name: [:0]const u8, rgb: u24 }{
    .{ .name = "White", .rgb = 0xffffff },
    .{ .name = "Black", .rgb = 0x000000 },
    .{ .name = "Yellow", .rgb = 0xffd60a },
    .{ .name = "Orange", .rgb = 0xff9f0a },
    .{ .name = "Red", .rgb = 0xff453a },
    .{ .name = "Green", .rgb = 0x30d158 },
    .{ .name = "Blue", .rgb = 0x0a84ff },
    .{ .name = "Purple", .rgb = 0xbf5af2 },
};

pub const Control = enum { settings, code, export_project, panels, add_media, play, play_backward, jump_back, jump_forward, speed, add_video, add_audio, new_project, open_project };

pub const Events = struct {
    /// File dialog results carry a list of paths and what to do with them.
    dialog: u32,
    wake: u32,
    frame: u32,
    exported: u32,
};

const DialogPurpose = enum(u8) { import, open, create, export_path, export_folder, lut, lut_export };

pub const App = struct {
    width: i32 = 1280,
    height: i32 = 800,
    theme: ui.Theme = ui.Theme.dark,
    focus: Region = .media,
    keyboard_focus: bool = false,
    reduced_motion: bool = false,
    window: ?*s.SDL_Window = null,
    surface: ?backend.Surface = null,
    /// Panels in windows of their own.
    windows: windows.Windows = .{},
    /// The window being drawn, for pictures kept once per window.
    drawing: windows.Place = null,
    /// The Panels menu's items: one per panel, then moving the focused one.
    panel_menu: [panel_labels.len + 1][:0]const u8 = panel_labels ++ .{""},
    window_label: [64]u8 = undefined,
    /// The macOS traffic lights, revealed by hovering the wordmark.
    window_controls: ui.WindowControls = .{},
    events: Events,

    doc: ?Document = null,
    library: media.Library,
    /// Thumbnails along video clips in the timeline; null if its thread couldn't start.
    filmstrip: ?*Filmstrip = null,
    /// Waveforms along audio clips; null if its thread couldn't start.
    waveforms: ?*Waveforms = null,
    bin: ui.ListBox = .{ .name = "Media files", .list = .{ .item_height = 56, .padding = 4 } },
    engine: *Engine,
    /// The newest rendered frame, shown in the viewer.
    texture: ?*s.SDL_Texture = null,
    texture_size: [2]u32 = .{ 0, 0 },
    /// The timeline frame the texture shows.
    texture_frame: i64 = -1,
    playhead: i64 = 0,
    view: View = .{},
    selection: Selection = .{},
    /// A working copy while dragging; committed to the file on release.
    draft: ?model.Timeline = null,
    /// The draft changed since the playback engine last saw it.
    draft_changed: bool = false,
    drag: Drag = .none,
    press: ?Control = null,
    hover_clip: ?usize = null,
    /// The timeline edge under the pointer: a clip's trim handle or a track's resize grip.
    hover_edge: ?Edge = null,
    /// How the panels are arranged; see layout.zig.
    dock: ui.Dock = layout.dock(null),
    /// Where the arrangement is saved, or null to keep it for this run only.
    dock_file: ?[:0]u8 = null,
    /// The selected clip's property the Inspector's keyboard focus is on.
    inspector_property: usize = 0,
    /// The curve point under the pointer, which shows its marker even where
    /// points crowd together.
    hover_point: ?PointRef = null,
    /// The track whose property-lanes button is under the pointer.
    hover_expand: ?usize = null,
    /// The button adding a track under the pointer.
    hover_add: ?model.Kind = null,
    /// Whether the pointer is on the Media panel's + button.
    hover_add_media: bool = false,
    /// What the open import dialog offers to pick.
    import_kind: ImportKind = .any,
    /// The selected text clip's words and size as the Inspector edits them,
    /// which text media they're from, and which of them has the keyboard.
    text_field: ui.Textarea(4096) = .{},
    text_size: ui.NumberField = .{ .label = "Size", .range = .{ .min = project.Text.min_size, .max = project.Text.max_size, .value = project.default_text_size }, .step = 2 },
    text_media: ?u32 = null,
    text_focus: ?TextControl = null,
    /// The clips moving together in a `move` drag, as the file has them, and
    /// where each is now.
    moving: std.ArrayList(Ref) = .empty,
    moving_slots: std.ArrayList(group.Slot) = .empty,
    /// How many of `moving` were selected; the rest came along linked.
    moving_picked: usize = 0,
    /// The LUT creator panel's look, preview, and controls.
    lut_creator: lut_panel.Creator = .{},
    /// The Inspector's color wheels and their master sliders, showing the
    /// selected clip's; see `syncColor`.
    wheels: [3]ui.ColorWheel = .{ .{ .label = "Lift" }, .{ .label = "Gamma" }, .{ .label = "Gain" } },
    masters: [3]ui.Slider = .{
        .{ .label = "Lift master", .range = .{ .min = -1, .max = 1 }, .step = 0 },
        .{ .label = "Gamma master", .range = .{ .min = -1, .max = 1 }, .step = 0 },
        .{ .label = "Gain master", .range = .{ .min = -1, .max = 1 }, .step = 0 },
    },
    /// The color menus' checks and the LUT menu's names, as they stood when it opened.
    // None, the LUTs, Import LUT, and Create LUT.
    color_checks: [lut_menu_size + 3]?bool = @splat(null),
    lut_labels: [lut_menu_size + 3][:0]const u8 = @splat(""),
    lut_names: [lut_menu_size][64]u8 = undefined,
    /// Whether the selected clip was picked by its picture in the viewer, so
    /// the arrow keys move the picture rather than the playhead.
    picture_picked: bool = false,
    /// The clip whose picture in the viewer is under the pointer.
    hover_picture: ?viewer_edit.ClipRef = null,
    /// The title-row button under the pointer.
    hover_title: ?TitleButton = null,
    /// Whether panels' own windows are saved for the next session.
    windows_remembered: bool = false,
    /// Which panels the Panels menu checks as shown, as they stood when it opened.
    panel_checks: [panel_labels.len + 1]?bool = @splat(true),
    /// The gap between panels under the pointer.
    hover_divider: ?ui.Dock.Divider = null,
    /// Where a moved panel would land if dropped now.
    dock_drop: ?ui.Dock.Drop = null,
    /// The open menu, and what it's for.
    menu: ui.Menu = .{ .labels = &track_actions },
    menu_for: ?MenuFor = null,
    /// Playback speed, as an index into `transport_speeds`.
    transport_speed: usize = 2,
    /// How far the jump buttons move the playhead, as an index into `jumps`.
    jump: usize = 2,
    /// Where the jump setting is saved, or null to keep it for this run only.
    playback_file: ?[:0]u8 = null,
    /// New project, Open project, or the recent projects list.
    welcome_focus: usize = 0,
    recent: Recent = .{ .allocator = allocator },
    recent_list: ui.ListBox = .{ .name = "Recent projects", .list = .{ .item_height = 48, .padding = 4 } },
    hover_recent: ?usize = null,
    pressed_recent: ?usize = null,

    /// Exports of this session, running and finished.
    exports: Exports,
    export_panel: export_panel.ExportPanel = .{},
    /// Where the pointer last was, for hover that waits, such as the exports card.
    pointer: [2]i32 = .{ -1, -1 },
    /// The timeline's tracks scroll with this when they don't all fit.
    timeline_bar: ui.Scrollbar = .{},
    /// How far the Inspector's details and controls are scrolled, and its bar.
    inspector_scroll: i32 = 0,
    inspector_bar: ui.Scrollbar = .{},
    /// The name of the header button the pointer rests on, shown after a moment.
    tip: ui.HoverIntent = .{},
    tip_for: ?Control = null,

    status: std.ArrayList(u8) = .empty,
    status_until: u64 = 0,
    status_error: bool = false,

    settings_window: settings_window.SettingsWindow = .{},
    /// Preferences across projects; see settings.zig.
    settings: Settings = .{ .allocator = allocator },
    /// Where settings are saved, or null to keep them for this run only.
    settings_file: ?[:0]u8 = null,

    pub fn init(events: Events, engine: *Engine) App {
        return .{ .events = events, .engine = engine, .exports = .{ .allocator = allocator, .event = events.exported }, .library = media.Library.init(allocator), .filmstrip = Filmstrip.create(allocator) catch null, .waveforms = Waveforms.create(allocator) catch null };
    }

    /// Closes panels' own windows, saving where they were, and lets go of
    /// every picture on a renderer. Call before the main window closes.
    pub fn closeWindows(self: *App) void {
        self.saveWindows();
        for (std.enums.values(Region)) |region| self.releasePictures(region);
        for (0..windows.count) |i| self.library.dropPosters(i);
        self.windows.deinit();
    }

    pub fn deinit(self: *App) void {
        self.moving.deinit(allocator);
        self.moving_slots.deinit(allocator);
        self.lut_creator.deinit();
        ui_typesetter.deinit();
        text_sizes.deinit(allocator);
        self.exports.deinit();
        if (self.draft) |*d| d.deinit(allocator);
        self.status.deinit(allocator);
        if (self.doc) |*d| d.deinit();
        self.recent.deinit();
        if (self.dock_file) |file| allocator.free(file);
        if (self.playback_file) |file| allocator.free(file);
        if (self.settings_file) |file| allocator.free(file);
        self.settings.deinit();
        self.settings_window.deinit();
        if (self.texture) |t| s.SDL_DestroyTexture(t);
        self.library.deinit();
        if (self.filmstrip) |filmstrip| filmstrip.destroy();
        if (self.waveforms) |waveforms| waveforms.destroy();
    }

    // --- Project lifecycle ---------------------------------------------------

    pub fn openProject(self: *App, path: []const u8) void {
        const doc = Document.open(allocator, path) catch {
            self.say(true, "Couldn't open {s}", .{path});
            return;
        };
        if (self.doc) |*old| old.deinit();
        self.doc = doc;
        self.recent.add(path);
        self.recent_list.setCount(self.recent.paths.items.len);
        self.selection = .{};
        self.playhead = 0;
        self.view = .{};
        self.bin = .{ .name = "Media files", .list = .{ .item_height = 56, .padding = 4 } };
        // The project's scrollbars show as it appears, then fade.
        self.timeline_bar.show();
        self.focus = .media;
        if (self.window) |w| {
            var title: [300]u8 = undefined;
            const fallback: [:0]const u8 = "cutl1ne";
            const text = std.fmt.bufPrintSentinel(&title, "{s} — cutl1ne", .{self.doc.?.fileName()}, 0) catch fallback;
            _ = s.SDL_SetWindowTitle(w, text.ptr);
        }
        self.projectChanged();
        if (self.doc.?.problem) |problem| self.say(true, "{s}", .{problem});
    }

    pub fn loadRecent(self: *App, remember: bool) void {
        self.recent.deinit();
        self.recent = Recent.load(allocator, remember);
        self.recent_list.setCount(self.recent.paths.items.len);
    }

    pub fn openRecent(self: *App, i: usize) void {
        if (i >= self.recent.paths.items.len) return;
        var path: [std.fs.max_path_bytes]u8 = undefined;
        // Opening reorders the list, so open a copy of the path.
        self.openProject(std.fmt.bufPrint(&path, "{s}", .{self.recent.paths.items[i]}) catch return);
    }

    pub fn createProject(self: *App, path: []const u8) void {
        var with_extension: [1024]u8 = undefined;
        const target = if (std.mem.endsWith(u8, path, project.extension)) path else std.fmt.bufPrint(&with_extension, "{s}{s}", .{ path, project.extension }) catch path;
        const name = std.fs.path.stem(target);
        const export_path = self.settings.exportPath(allocator, name) catch return;
        defer allocator.free(export_path);
        document.create(allocator, target, self.settings.projectDefaults(export_path)) catch {
            self.say(true, "Couldn't create {s}; it may already exist", .{target});
            return;
        };
        self.openProject(target);
    }

    /// Called after the project file changes, from the editor or outside it.
    pub fn projectChanged(self: *App) void {
        const doc = &(self.doc orelse return);
        const current = doc.current orelse return;
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(allocator);
        for (current.media) |m| if (m.text == null) paths.append(allocator, m.path) catch return;
        _ = self.library.import(paths.items) catch {};
        self.bin.setCount(current.media.len);
        if (self.bin.selected == null and current.media.len > 0) self.bin.selected = 0;
        // Keep the selection valid for the new timeline.
        const tracks = current.timeline.tracks.items;
        if (self.selection.track) |t| {
            if (t >= tracks.len) self.selection = .{} else if (self.selection.clip) |c| if (c >= tracks[t].clips.items.len) {
                self.selection.clip = null;
            };
        }
        // Other selected clips that are gone drop out.
        var kept: usize = 0;
        for (self.selection.more[0..self.selection.more_len]) |ref| {
            if (self.selection.clip == null) break;
            if (ref.track >= tracks.len or ref.clip >= tracks[ref.track].clips.items.len) continue;
            self.selection.more[kept] = ref;
            kept += 1;
        }
        self.selection.more_len = kept;
        self.clampTimelineView();
        self.pushSnapshot();
    }

    /// The timeline being shown: the draft while dragging, otherwise the project's.
    pub fn timeline(self: *const App) ?*const model.Timeline {
        if (self.draft) |*d| return d;
        const doc = &(self.doc orelse return null);
        return if (doc.current) |*p| &p.timeline else null;
    }

    pub fn currentProject(self: *const App) ?*const project.Project {
        const doc = &(self.doc orelse return null);
        return if (doc.current) |*p| p else null;
    }

    /// Gives the playback engine the current timeline and shows the playhead's frame.
    pub fn pushSnapshot(self: *App) void {
        const p = self.currentProject() orelse return;
        const t = self.timeline() orelse return;
        const video = compose.Snapshot.fromProject(allocator, p, t.*) catch return;
        var audio = compose.Snapshot.fromProject(allocator, p, t.*) catch {
            var v = video;
            v.deinit();
            return;
        };
        _ = &audio;
        self.engine.update(video, audio);
        self.requestFrame();
    }

    pub fn viewerSize(self: *const App, scale: f32) [2]u32 {
        const p = self.currentProject() orelse return .{ 16, 9 };
        const frame = self.viewerFrame();
        const fit = layout.fitInside(frame, @intCast(p.width), @intCast(p.height));
        // A hidden viewer has no room; it still renders, tiny, so playback runs.
        const w: u32 = @intFromFloat(@min(@as(f32, @floatFromInt(p.width)), @as(f32, @floatFromInt(@max(0, fit.w))) * scale));
        const h: u32 = @intFromFloat(@min(@as(f32, @floatFromInt(p.height)), @as(f32, @floatFromInt(@max(0, fit.h))) * scale));
        return .{ @max(2, w & ~@as(u32, 1)), @max(2, h & ~@as(u32, 1)) };
    }

    pub var density: f32 = 1;

    pub fn requestFrame(self: *App) void {
        const size = self.viewerSize(density);
        self.engine.show(self.playhead, size[0], size[1]);
    }

    // --- Status line ---------------------------------------------------------

    pub fn say(self: *App, is_error: bool, comptime format: []const u8, args: anytype) void {
        self.status.clearRetainingCapacity();
        self.status.print(allocator, format, args) catch {};
        self.status_error = is_error;
        self.status_until = s.SDL_GetTicks() + (if (is_error) @as(u64, 8000) else 4000);
    }

    pub fn statusText(self: *const App) ?[]const u8 {
        if (self.doc) |*doc| if (doc.problem) |problem| return problem;
        if (self.status.items.len == 0 or s.SDL_GetTicks() > self.status_until) return null;
        return self.status.items;
    }

    pub fn explain(self: *App, err: anyerror) void {
        const name = if (self.doc) |*d| d.fileName() else "the project";
        switch (err) {
            error.Generated => self.say(true, "The timeline in {s} is built by code, so change it there (" ++ shortcut.name(true, "E") ++ ")", .{name}),
            error.Broken, error.ParseError => self.say(true, "Fix the error in {s} first", .{name}),
            error.WriteFailed => self.say(true, "Couldn't save {s}", .{name}),
            else => self.say(true, "That change couldn't be made: {t}", .{err}),
        }
    }

    // --- Timeline edits ------------------------------------------------------

    /// A copy of the project's timeline to change and commit.
    fn editable(self: *App) ?model.Timeline {
        const p = self.currentProject() orelse return null;
        if (self.doc.?.problem != null) {
            self.explain(error.Broken);
            return null;
        }
        if (!self.doc.?.timelineEditable()) {
            self.explain(error.Generated);
            return null;
        }
        return p.timeline.clone(allocator) catch null;
    }

    fn commit(self: *App, next: *model.Timeline) void {
        self.commitMerging(next, null);
    }

    /// Like `commit`; changes in a row with the same `subject` are one undo step.
    fn commitMerging(self: *App, next: *model.Timeline, subject: ?u64) void {
        defer next.deinit(allocator);
        // The project file can't hold overlapping clips; writing them would leave
        // a project that won't open, so the change is refused instead.
        if (next.overlap()) |o| {
            var label: [8]u8 = undefined;
            return self.say(true, "That change would overlap clips on {s}, so it wasn't made", .{timeline_view.trackLabel(&label, next.*, o.track)});
        }
        self.doc.?.setTimelineMerging(next.*, subject) catch |err| return self.explain(err);
        self.projectChanged();
    }

    pub fn duration(self: *const App) i64 {
        const t = self.timeline() orelse return 0;
        return t.duration();
    }

    /// The timeline edge being dragged, or else the one under the pointer.
    pub fn activeEdge(self: *const App) ?Edge {
        if (Edge.ofDrag(self.drag)) |edge| return edge;
        return if (self.drag == .none) self.hover_edge else null;
    }

    /// Zooms the timeline by `factor` around `x`, within the timeline's bounds.
    pub fn zoomTimeline(self: *App, x: i32, factor: f64) void {
        const t = self.timeline() orelse return;
        self.view.zoomAt(self.view_layout().timeline, t.*, self.timelineExtent(), x, factor);
    }

    pub fn clampTimelineView(self: *App) void {
        const t = self.timeline() orelse return;
        self.view.clamp(self.view_layout().timeline, t.*, self.timelineExtent());
    }

    fn timelineExtent(self: *const App) f64 {
        const fps: i64 = if (self.currentProject()) |p| p.rate.nominal() else 24;
        return View.extent(self.duration(), fps);
    }

    /// Places media `index` on the timeline where `aim` says: its picture on a
    /// video track and its sound on an audio track, starting together.
    pub fn place(self: *App, index: u32, aim: Aim) void {
        const p = self.currentProject() orelse return;
        if (p.media[index].text == null) {
            const clip_info = self.library.byPath(p.media[index].path) orelse return;
            if (clip_info.state == .reading) return self.say(false, "Still reading {s}", .{p.media[index].name});
            if (clip_info.state == .failed) return self.say(true, "{s} can't be read, so it can't go on the timeline", .{p.media[index].name});
        }
        const spot = self.landing(index, aim) orelse return;
        var next = self.editable() orelse return;
        // A file's picture and sound go in linked, so they move together.
        const link: ?u32 = if (spot.video != null and spot.audio != null) next.nextLink() else null;
        inline for (.{ model.Kind.video, model.Kind.audio }) |kind| if (spot.track(kind)) |ordinal| {
            while (group.trackOf(next, kind, ordinal) == null) next.tracks.append(allocator, .{ .kind = kind }) catch return next.deinit(allocator);
            const track = &next.tracks.items[group.trackOf(next, kind, ordinal).?];
            var clip = spot.clip;
            clip.link = link;
            track.clips.append(allocator, clip) catch {};
            track.sort();
        };
        const kind: model.Kind = if (spot.video != null) .video else .audio;
        self.commit(&next);
        const current = self.timeline() orelse return;
        if (group.find(current.*, .{ .kind = kind, .ordinal = spot.track(kind).?, .at = spot.clip.at })) |ref| {
            self.selection = .{ .track = ref.track, .clip = ref.clip };
        }
        self.focus = .timeline;
        self.say(false, "Added {s} at {s}", .{ p.media[index].label(), self.timecode(spot.clip.at) });
    }

    /// Where media `index` would land for `aim`, or null while it can't be placed.
    pub fn landing(self: *const App, index: u32, aim: Aim) ?Placement {
        const p = self.currentProject() orelse return null;
        const t = self.timeline() orelse return null;
        if (index >= p.media.len) return null;
        // Text is a picture, and starts at five seconds long.
        if (p.media[index].text != null) return plan(t.*, .{ .media = index, .at = @max(0, aim.at), .from = 0, .to = p.rate.frames(5) }, true, false, aim);
        const clip_info = self.library.byPath(p.media[index].path) orelse return null;
        if (clip_info.state != .ready) return null;
        const info = clip_info.info;
        var length = p.rate.frames(@as(f64, @floatFromInt(info.duration_us)) / 1e6);
        if (length <= 0) length = p.rate.frames(5);
        return plan(t.*, .{ .media = index, .at = @max(0, aim.at), .from = 0, .to = length }, info.has_video != 0, info.has_audio != 0, aim);
    }

    /// The tracks `clip` lands on: from the track aimed at, or the new one,
    /// or else from the first, the first where it fits. Picture and sound
    /// take the same number among their kinds, where both fit.
    fn plan(t: model.Timeline, clip: model.Clip, video: bool, audio: bool, aim: Aim) ?Placement {
        if (!video and !audio) return null;
        var n: usize = if (aim.new) |kind| t.count(kind) else if (aim.track) |h| (if (h < t.tracks.items.len) group.ordinalOf(t, h) else 0) else 0;
        while (!((!video or fitsAt(t, .video, n, clip)) and (!audio or fitsAt(t, .audio, n, clip)))) n += 1;
        return .{ .clip = clip, .video = if (video) n else null, .audio = if (audio) n else null };
    }

    /// Whether `clip` fits on track `ordinal` of `kind`, which a track not
    /// there yet always does.
    fn fitsAt(t: model.Timeline, kind: model.Kind, ordinal: usize, clip: model.Clip) bool {
        const ti = group.trackOf(t, kind, ordinal) orelse return true;
        return t.tracks.items[ti].fits(clip, null);
    }

    var timecode_buffer: [16]u8 = undefined;
    pub fn timecode(self: *const App, frame: i64) []const u8 {
        const p = self.currentProject() orelse return "";
        return model.formatTime(&timecode_buffer, frame, p.rate);
    }

    /// Splits clips under the playhead: on the selected track, or on all tracks.
    pub fn split(self: *App) void {
        var next = self.editable() orelse return;
        const count = next.split(allocator, self.playhead, self.selection.track) catch 0;
        if (count == 0) {
            next.deinit(allocator);
            return self.say(false, "No clip under the playhead to cut", .{});
        }
        self.commit(&next);
        self.say(false, "Cut {d} clip{s} at {s}", .{ count, if (count == 1) "" else "s", self.timecode(self.playhead) });
    }

    /// Deletes the selected clips and those linked to them, or the selected
    /// track when no clip is selected.
    pub fn deleteSelected(self: *App) void {
        const track = self.selection.track orelse return;
        if (self.selection.clip == null) return self.deleteTrack(track);
        var refs = self.selectedWithPartners() orelse return;
        defer refs.deinit(allocator);
        var next = self.editable() orelse return;
        std.mem.sort(Ref, refs.items, {}, struct {
            fn later(_: void, a: Ref, b: Ref) bool {
                return if (a.track != b.track) a.track > b.track else a.clip > b.clip;
            }
        }.later);
        for (refs.items) |ref| next.tracks.items[ref.track].removeClip(allocator, ref.clip);
        self.commit(&next);
        self.selection = .{ .track = track };
    }

    /// The selected clips and the clips linked to them, in the timeline shown.
    pub fn selectedWithPartners(self: *const App) ?std.ArrayList(Ref) {
        const t = self.timeline() orelse return null;
        var buffer: [Selection.max_more + 1]Ref = undefined;
        var refs: std.ArrayList(Ref) = .empty;
        refs.appendSlice(allocator, self.selection.clips(&buffer)) catch return null;
        group.addPartners(allocator, t.*, &refs) catch {
            refs.deinit(allocator);
            return null;
        };
        return refs;
    }

    /// Unlinks the selected clips from the clips linked to them, for good:
    /// they then move on their own.
    pub fn unlinkSelected(self: *App) void {
        const t = self.timeline() orelse return;
        var buffer: [Selection.max_more + 1]Ref = undefined;
        var links: std.ArrayList(u32) = .empty;
        defer links.deinit(allocator);
        for (self.selection.clips(&buffer)) |ref| {
            if (t.tracks.items[ref.track].clips.items[ref.clip].link) |l| links.append(allocator, l) catch return;
        }
        if (links.items.len == 0) return self.say(false, "Nothing selected is linked", .{});
        var next = self.editable() orelse return;
        for (next.tracks.items) |*track| for (track.clips.items) |*clip| {
            if (clip.link) |l| if (std.mem.indexOfScalar(u32, links.items, l) != null) {
                clip.link = null;
            };
        };
        self.commit(&next);
        self.say(false, "Unlinked; picture and sound now move on their own", .{});
    }

    /// Whether any selected clip is linked to another.
    pub fn selectionLinked(self: *const App) bool {
        const t = self.timeline() orelse return false;
        var buffer: [Selection.max_more + 1]Ref = undefined;
        for (self.selection.clips(&buffer)) |ref| {
            if (t.tracks.items[ref.track].clips.items[ref.clip].link != null) return true;
        }
        return false;
    }

    /// Unlink, when something selected is linked, and Delete, for selected clips.
    pub fn openClipMenu(self: *App, x: i32, y: i32) void {
        self.focus = .timeline;
        const labels: []const [:0]const u8 = if (self.selectionLinked()) &clip_actions else clip_actions[1..];
        self.openMenu(.clip, labels, 0, x, y);
    }

    // --- Moving clips together -----------------------------------------------

    /// The timeline as the file has it, under any draft.
    pub fn committed(self: *const App) ?*const model.Timeline {
        const doc = &(self.doc orelse return null);
        return if (doc.current) |*p| &p.timeline else null;
    }

    /// Picks up the selected clips, and those linked to them, by clip `held`
    /// at frame `frame`.
    pub fn beginMove(self: *App, held: Ref, frame: i64) void {
        const base = self.committed() orelse return;
        var buffer: [Selection.max_more + 1]Ref = undefined;
        self.moving.clearRetainingCapacity();
        self.moving.appendSlice(allocator, self.selection.clips(&buffer)) catch return;
        self.moving_picked = self.moving.items.len;
        group.addPartners(allocator, base.*, &self.moving) catch return;
        self.moving_slots.resize(allocator, self.moving.items.len) catch return;
        if (!self.beginDraft()) return;
        const clip = base.tracks.items[held.track].clips.items[held.clip];
        self.drag = .{ .move = .{ .track = held.track, .clip = held.clip, .grab = frame - clip.at } };
    }

    /// Moves the group so the held clip is at `frame` less the grab, snapped,
    /// and on track `over` when it's of the held clip's kind. Where the group
    /// doesn't fit, it keeps the last place it did.
    pub fn dragMove(self: *App, frame: i64, over: ?usize) void {
        const mv = &self.drag.move;
        const base = self.committed() orelse return;
        const held = base.tracks.items[mv.track].clips.items[mv.clip];
        var at = frame - mv.grab;
        const start_snap = self.snapIn(base.*, at, self.moving.items);
        const end_snap = self.snapIn(base.*, at + held.length(), self.moving.items) - held.length();
        at = if (@abs(start_snap - at) <= @abs(end_snap - at)) start_snap else end_snap;
        // The group stops at the timeline's start.
        var earliest = held.at;
        for (self.moving.items) |ref| earliest = @min(earliest, base.tracks.items[ref.track].clips.items[ref.clip].at);
        const dt = @max(at - held.at, -earliest);
        const kind = base.tracks.items[mv.track].kind;
        var tracks = mv.tracks;
        if (over) |ti| if (ti < base.tracks.items.len and base.tracks.items[ti].kind == kind) {
            tracks = @as(isize, @intCast(group.ordinalOf(base.*, ti))) - @as(isize, @intCast(group.ordinalOf(base.*, mv.track)));
        };
        // Where it can't go, it slides along its tracks, or stays.
        for ([_][2]i64{ .{ dt, tracks }, .{ dt, mv.tracks }, .{ mv.dt, tracks } }) |step| {
            if (step[0] == mv.dt and step[1] == mv.tracks) return;
            var next = group.move(allocator, base.*, self.moving.items, step[0], @intCast(step[1]), self.moving_slots.items) catch continue;
            if (self.draft) |*d| d.deinit(allocator);
            self.draft = next;
            next = undefined;
            mv.dt = step[0];
            mv.tracks = @intCast(step[1]);
            self.selectSlots(self.draft.?, mv.track, mv.clip);
            self.draft_changed = true;
            return;
        }
    }

    /// Lets go of the group: it stays where it is, or with nowhere new, the
    /// file stays as it was.
    pub fn endMove(self: *App, mv: @FieldType(Drag, "move")) void {
        if (mv.dt == 0 and mv.tracks == 0) return self.endDraft(false);
        self.endDraft(true);
        // The file lists tracks by kind, so the clips are found again by slot.
        const t = self.timeline() orelse return;
        self.selectSlots(t.*, mv.track, mv.clip);
    }

    /// Selects the moving clips where `moving_slots` says they are in `t`,
    /// the held one, `held` in the file, first.
    fn selectSlots(self: *App, t: model.Timeline, held_track: usize, held_clip: usize) void {
        // Only what was selected stays selected, not what came along linked.
        const picked = self.moving_picked;
        var refs: [Selection.max_more + 1]Ref = undefined;
        var n: usize = 0;
        for (self.moving.items[0..picked], self.moving_slots.items[0..picked]) |was, slot| {
            const ref = group.find(t, slot) orelse continue;
            if (n == refs.len) break;
            const first = was.track == held_track and was.clip == held_clip;
            if (first and n > 0) {
                refs[n] = refs[0];
                refs[0] = ref;
            } else refs[n] = ref;
            n += 1;
        }
        self.selection = Selection.of(refs[0..n]);
    }

    /// Selects the clips that touch the box from (x0, y0) to (x1, y1).
    pub fn selectBox(self: *App, r: Rect, x0: i32, y0: i32, x1: i32, y1: i32) void {
        const t = self.timeline() orelse return;
        const box = Rect{ .x = @min(x0, x1), .y = @min(y0, y1), .w = @max(1, @as(i32, @intCast(@abs(x1 - x0)))), .h = @max(1, @as(i32, @intCast(@abs(y1 - y0)))) };
        var refs: [Selection.max_more + 1]Ref = undefined;
        var n: usize = 0;
        for (t.tracks.items, 0..) |track, ti| for (0..track.clips.items.len) |ci| {
            const cr = self.view.clipRect(r, t.*, ti, ci);
            const touches = cr.x < box.x + box.w and box.x < cr.x + cr.w and cr.y < box.y + box.h and box.y < cr.y + cr.h;
            if (touches and n < refs.len) {
                refs[n] = .{ .track = ti, .clip = ci };
                n += 1;
            }
        };
        self.selection = Selection.of(refs[0..n]);
    }

    /// Snaps `frame` to the playhead or an edge of a clip in `t` within 8 px,
    /// leaving out the clips in `skip`.
    pub fn snapIn(self: *const App, t: model.Timeline, frame: i64, skip: []const Ref) i64 {
        const reach: i64 = @intFromFloat(@ceil(8 / self.view.zoom));
        var best = frame;
        var best_distance = reach + 1;
        for ([_]i64{ self.playhead, 0 }) |candidate| {
            const distance: i64 = @intCast(@abs(candidate - frame));
            if (distance < best_distance) {
                best_distance = distance;
                best = candidate;
            }
        }
        for (t.tracks.items, 0..) |track, ti| for (track.clips.items, 0..) |clip, ci| {
            if (group.has(skip, .{ .track = ti, .clip = ci })) continue;
            for ([_]i64{ clip.at, clip.end() }) |candidate| {
                const distance: i64 = @intCast(@abs(candidate - frame));
                if (distance < best_distance) {
                    best_distance = distance;
                    best = candidate;
                }
            }
        };
        return best;
    }

    /// Removes a track and its clips. Undo brings both back.
    pub fn deleteTrack(self: *App, track: usize) void {
        var next = self.editable() orelse return;
        if (track >= next.tracks.items.len) return next.deinit(allocator);
        var label: [8]u8 = undefined;
        const name = allocator.dupe(u8, timeline_view.trackLabel(&label, next, track)) catch return next.deinit(allocator);
        defer allocator.free(name);
        var removed = next.tracks.orderedRemove(track);
        const clips = removed.clips.items.len;
        removed.deinit(allocator);
        self.commit(&next);
        self.selection = .{};
        if (clips == 0) self.say(false, "Deleted {s}", .{name}) else self.say(false, "Deleted {s} and its {d} clip{s}", .{ name, clips, if (clips == 1) "" else "s" });
    }

    // --- Menus ---------------------------------------------------------------

    pub fn menuOpen(self: *const App) bool {
        return self.menu.anchor != null;
    }

    /// Opens a menu of `labels` at (x, y), with `current` highlighted.
    fn openMenu(self: *App, purpose: MenuFor, labels: []const [:0]const u8, current: usize, x: i32, y: i32) void {
        self.menu.labels = labels;
        self.menu.checked = &.{};
        self.menu_for = purpose;
        // The menu covers what was hovered, so nothing beneath it stays highlighted.
        self.hover_edge = null;
        self.hover_divider = null;
        _ = self.dock.hoverTitle(null);
        ui.ContextMenu.open(&self.menu, x, y);
        self.menu.active = current;
    }

    /// Opens the track menu for `track` at (x, y), selecting the track.
    pub const clip_actions = [_][:0]const u8{ "Unlink", "Delete" };

    pub fn openTrackMenu(self: *App, track: usize, x: i32, y: i32) void {
        self.selection = .{ .track = track };
        self.focus = .timeline;
        self.openMenu(.{ .track = track }, &track_actions, 0, x, y);
    }

    /// The playback speeds, opened from the speed button.
    pub fn openSpeedMenu(self: *App, x: i32, y: i32) void {
        self.openMenu(.speed, &speed_labels, self.transport_speed, x, y);
    }

    /// Every panel, to hide or show, opened from the header's Panels button.
    pub fn openPanelsMenu(self: *App, x: i32, y: i32) void {
        for (std.enums.values(Region), 0..) |region, i| self.panel_checks[i] = self.shown(region);
        // Last, moving the focused panel to a window of its own, or back.
        const title = self.focus.title();
        const label: ?[:0]const u8 = if (self.windows.has(self.focus))
            std.fmt.bufPrintSentinel(&self.window_label, "Return {s} to main window", .{title}, 0) catch null
        else if (self.shown(self.focus) and self.dock.count() > 1)
            std.fmt.bufPrintSentinel(&self.window_label, "Open {s} in new window", .{title}, 0) catch null
        else
            null;
        var items: usize = panel_labels.len;
        if (label) |text| {
            self.panel_menu[items] = text;
            self.panel_checks[items] = null;
            items += 1;
        }
        self.openMenu(.panels, self.panel_menu[0..items], @backingInt(self.focus), x, y);
        self.menu.checked = self.panel_checks[0..items];
    }

    /// The color inputs, with the selected clip's checked.
    pub fn openInputMenu(self: *App, x: i32, y: i32) void {
        const clip = self.selectedClip() orelse return;
        for (std.enums.values(model.ColorInput), 0..) |input, i| self.color_checks[i] = clip.input == input;
        self.openMenu(.input, &input_labels, @backingInt(clip.input), x, y);
        self.menu.checked = self.color_checks[0..input_labels.len];
    }

    /// None, the project's LUTs, and Import LUT, with the selected clip's checked.
    pub fn openLutMenu(self: *App, x: i32, y: i32) void {
        const clip = self.selectedClip() orelse return;
        const p = self.currentProject() orelse return;
        const listed = @min(p.luts.len, lut_menu_size);
        self.lut_labels[0] = "None";
        self.color_checks[0] = clip.lut == null;
        for (p.luts[0..listed], 0..) |l, i| {
            self.lut_labels[i + 1] = std.fmt.bufPrintSentinel(&self.lut_names[i], "{s}", .{l.name[0..@min(l.name.len, 60)]}, 0) catch "LUT";
            self.color_checks[i + 1] = if (clip.lut) |chosen| chosen == i else false;
        }
        self.lut_labels[listed + 1] = "Import LUT…";
        self.color_checks[listed + 1] = null;
        self.lut_labels[listed + 2] = "Create LUT…";
        self.color_checks[listed + 2] = null;
        const current: usize = if (clip.lut) |l| @min(l + 1, listed) else 0;
        self.openMenu(.lut, self.lut_labels[0 .. listed + 3], current, x, y);
        self.menu.checked = self.color_checks[0 .. listed + 3];
    }

    /// The LUT creator's input, with its current one checked.
    pub fn openLutInputMenu(self: *App, x: i32, y: i32) void {
        for (std.enums.values(model.ColorInput), 0..) |input, i| self.color_checks[i] = self.lut_creator.input == input;
        self.openMenu(.lut_input, &input_labels, @backingInt(self.lut_creator.input), x, y);
        self.menu.checked = self.color_checks[0..input_labels.len];
    }

    /// Shows the LUT creator and gives it the keyboard.
    pub fn openLutCreator(self: *App) void {
        if (!self.shown(.lut)) self.showPanel(.lut);
        self.focus = .lut;
        self.requestFrame();
    }

    /// The selected clip, as the timeline has it now.
    pub fn selectedClip(self: *const App) ?*const model.Clip {
        const t = self.timeline() orelse return null;
        const ti = self.selection.track orelse return null;
        const ci = self.selection.clip orelse return null;
        if (ti >= t.tracks.items.len or ci >= t.tracks.items[ti].clips.items.len) return null;
        return &t.tracks.items[ti].clips.items[ci];
    }

    /// Changes the selected clip with `change(clip, value)`, as one change to the file.
    fn changeClip(self: *App, value: anytype, comptime change: fn (*model.Clip, @TypeOf(value)) void) void {
        const ti = self.selection.track orelse return;
        const ci = self.selection.clip orelse return;
        var next = self.editable() orelse return;
        change(&next.tracks.items[ti].clips.items[ci], value);
        self.commit(&next);
    }

    pub fn setClipInput(self: *App, input: model.ColorInput) void {
        self.changeClip(input, struct {
            fn set(clip: *model.Clip, v: model.ColorInput) void {
                clip.input = v;
            }
        }.set);
        self.say(false, "Input {s}", .{input.label()});
    }

    pub fn setClipLut(self: *App, lut: ?u32) void {
        self.changeClip(lut, struct {
            fn set(clip: *model.Clip, v: ?u32) void {
                clip.lut = v;
            }
        }.set);
    }

    /// Adds a .cube file to the project's LUTs and gives the selected clip its look.
    pub fn importLut(self: *App, path: []const u8) void {
        const index = self.addLut(path) orelse return;
        self.setClipLut(index);
    }

    /// Adds a .cube file to the project's LUTs, and returns where it is in them.
    pub fn addLut(self: *App, path: []const u8) ?u32 {
        const doc = &(self.doc orelse return null);
        const name = doc.addLut(path) catch |err| {
            self.explain(err);
            return null;
        };
        defer allocator.free(name);
        self.projectChanged();
        self.say(false, "LUT {s} added to the project", .{name});
        const p = self.currentProject() orelse return null;
        return p.lutIndex(name);
    }

    /// Shows the selected clip's wheels, unless one is being dragged.
    pub fn syncColor(self: *App) void {
        if (self.drag == .wheel) return;
        const clip = self.selectedClip() orelse return;
        for (std.enums.values(Wheel), 0..) |which, i| {
            const w = wheelOf(clip.*, which);
            self.wheels[i].x = w.x;
            self.wheels[i].y = w.y;
            self.masters[i].range.value = w.master;
        }
    }

    pub fn wheelOf(clip: model.Clip, which: Wheel) model.Wheel {
        return switch (which) {
            .lift => clip.lift,
            .gamma => clip.gamma,
            .gain => clip.gain,
        };
    }

    fn wheelIn(clip: *model.Clip, which: Wheel) *model.Wheel {
        return switch (which) {
            .lift => &clip.lift,
            .gamma => &clip.gamma,
            .gain => &clip.gain,
        };
    }

    /// Starts dragging a wheel's puck, or its master slider, in a draft.
    pub fn beginWheel(self: *App, which: Wheel, master: bool) void {
        if (!self.beginDraft()) return;
        self.drag = .{ .wheel = .{ .wheel = which, .master = master } };
    }

    /// Writes wheel `which`'s puck and master into the draft's selected clip.
    pub fn dragWheel(self: *App) void {
        const which = self.drag.wheel.wheel;
        const d = &(self.draft orelse return);
        const ti = self.selection.track orelse return;
        const ci = self.selection.clip orelse return;
        const i = @backingInt(which);
        wheelIn(&d.tracks.items[ti].clips.items[ci], which).* = .{
            .x = self.wheels[i].x,
            .y = self.wheels[i].y,
            .master = @floatCast(self.masters[i].range.value),
        };
        self.drag.wheel.moved = true;
        self.draft_changed = true;
    }

    /// Sets wheel `which` of the selected clip now, as one change to the file.
    pub fn setWheel(self: *App, which: Wheel, wheel: model.Wheel) void {
        const Set = struct { which: Wheel, wheel: model.Wheel };
        self.changeClip(Set{ .which = which, .wheel = wheel }, struct {
            fn set(clip: *model.Clip, v: Set) void {
                wheelIn(clip, v.which).* = v.wheel;
            }
        }.set);
    }

    /// What can be added to Media, opened from its + button.
    pub fn openAddMenu(self: *App, x: i32, y: i32) void {
        self.openMenu(.add, &add_labels, 0, x, y);
    }

    /// Asks for files of `kind` to import.
    pub fn chooseImport(self: *App, kind: ImportKind) void {
        self.import_kind = kind;
        self.showDialog(.import);
    }

    /// How far the jump buttons move, opened by right-clicking them.
    pub fn openJumpMenu(self: *App, x: i32, y: i32) void {
        self.openMenu(.jump, &jump_labels, self.jump, x, y);
    }

    pub fn closeMenu(self: *App) void {
        self.menu.anchor = null;
        self.menu_for = null;
    }

    /// Runs menu item `i` and closes the menu.
    pub fn chooseMenu(self: *App, i: usize) void {
        const purpose = self.menu_for orelse return self.closeMenu();
        self.closeMenu();
        switch (purpose) {
            .track => |track| if (i == 0) self.deleteTrack(track),
            .clip => {
                const linked = self.selectionLinked();
                if (linked and i == 0) self.unlinkSelected() else self.deleteSelected();
            },
            .speed => self.setTransportSpeed(i),
            .jump => if (i < jumps.len) {
                self.jump = i;
                self.savePlayback();
            },
            .add => switch (i) {
                0 => self.chooseImport(.video),
                1 => self.chooseImport(.audio),
                2 => self.chooseImport(.images),
                3 => self.newText(),
                else => {},
            },
            .input => if (i < input_labels.len) self.setClipInput(@fromBackingInt(@intCast(i))),
            .lut => {
                const luts = if (self.currentProject()) |p| @min(p.luts.len, lut_menu_size) else 0;
                if (i == 0) self.setClipLut(null) else if (i <= luts) self.setClipLut(@intCast(i - 1)) else if (i == luts + 1) self.showDialog(.lut) else self.openLutCreator();
            },
            .lut_input => if (i < input_labels.len) {
                self.lut_creator.input = @fromBackingInt(@intCast(i));
            },
            .panels => if (i < panel_labels.len) {
                const region: Region = @fromBackingInt(@intCast(i));
                if (self.shown(region)) self.hidePanel(region) else self.showPanel(region);
            } else self.togglePanelWindow(self.focus),
        }
    }

    /// What the open menu is called, for screen readers.
    pub fn menuName(self: *const App) [:0]const u8 {
        const purpose = self.menu_for orelse return "Menu";
        return switch (purpose) {
            .track => "Track menu",
            .clip => "Clip menu",
            .speed => "Playback speed",
            .jump => "Jump by",
            .panels => "Panels",
            .add => "Add to Media",
            .input, .lut_input => "Input",
            .lut => "LUT",
        };
    }

    /// The whole window, which menus stay inside.
    /// The window a menu is open in, which it stays inside.
    pub fn viewport(self: *const App) ui.Rect {
        const anchor = self.menu.anchor orelse return .{ .x = 0, .y = 0, .w = self.width, .h = self.height };
        if (windows.placeOf(anchor.x)) |region| return self.windows.bounds(region);
        return .{ .x = 0, .y = 0, .w = self.width, .h = self.height };
    }

    /// The menu item at (x, y), when a menu is open.
    pub fn menuItemAt(self: *const App, x: i32, y: i32) ?usize {
        if (!self.menuOpen()) return null;
        for (0..self.menu.labels.len) |i| if (self.menu.row(self.viewport(), i).contains(x, y)) return i;
        return null;
    }

    // --- Transport -----------------------------------------------------------

    fn playbackSpeed(self: *const App) f64 {
        return transport_speeds[self.transport_speed];
    }

    /// Plays forward at the playback speed, or pauses if already playing forward.
    pub fn playForward(self: *App) void {
        if (self.engine.playing and self.engine.direction > 0) return self.engine.pause();
        if (self.playhead >= self.duration()) self.playhead = 0;
        self.engine.play(self.playhead, self.playbackSpeed());
    }

    /// Plays backwards at the playback speed, or pauses if already playing backwards.
    pub fn playBackward(self: *App) void {
        if (self.engine.playing and self.engine.direction < 0) return self.engine.pause();
        if (self.playhead <= 0) self.playhead = self.duration();
        self.engine.play(self.playhead, -self.playbackSpeed());
    }

    pub fn setTransportSpeed(self: *App, i: usize) void {
        if (i >= transport_speeds.len) return;
        self.transport_speed = i;
        // Playback carries on, in the same direction, at the new speed.
        if (self.engine.playing) self.engine.play(self.playhead, std.math.sign(self.engine.direction) * self.playbackSpeed());
        self.say(false, "Playback speed {s}", .{speed_labels[i]});
    }

    /// The jump distance in frames: one frame, or a number of seconds.
    pub fn jumpFrames(self: *const App) i64 {
        const seconds = jumps[self.jump].seconds;
        if (seconds == 0) return 1;
        const fps: i64 = if (self.currentProject()) |p| p.rate.nominal() else 24;
        return seconds * fps;
    }

    /// Moves the playhead back or forward by the jump distance. Playback carries on.
    pub fn jumpBy(self: *App, forward: bool) void {
        const step = self.jumpFrames();
        self.seek(std.math.clamp(self.playhead + if (forward) step else -step, 0, self.duration()));
        self.view.follow(self.view_layout().timeline, self.playhead);
    }

    /// The jump distance as the buttons show it, such as "5s".
    pub fn jumpShort(self: *const App) [:0]const u8 {
        return jumps[self.jump].short;
    }

    /// Restores the saved jump distance. With `remember`, changes are saved too.
    pub fn loadPlayback(self: *App, remember: bool) void {
        const file = user_files.path(allocator, "playback") orelse return;
        if (user_files.read(allocator, file)) |text| {
            defer allocator.free(text);
            self.jump = parseJump(text) orelse self.jump;
        }
        if (remember) self.playback_file = file else allocator.free(file);
    }

    fn savePlayback(self: *const App) void {
        const file = self.playback_file orelse return;
        var buffer: [32]u8 = undefined;
        user_files.write(file, std.fmt.bufPrint(&buffer, "jump = {s}\n", .{jumps[self.jump].short}) catch return);
    }

    pub fn addTrack(self: *App, kind: model.Kind) void {
        var next = self.editable() orelse return;
        next.tracks.append(allocator, .{ .kind = kind }) catch {};
        self.commit(&next);
        // The file lists video tracks before audio ones, so the new track's index
        // is only known after the commit: it's the last track of its kind.
        const current = self.timeline() orelse return;
        var last: ?usize = null;
        for (current.tracks.items, 0..) |track, i| if (track.kind == kind) {
            last = i;
        };
        self.selection = .{ .track = last };
    }

    /// Steps the selected clip's speed through `speeds`.
    pub fn stepSpeed(self: *App, faster: bool) void {
        const track = self.selection.track orelse return self.say(false, "Select a clip to change its speed", .{});
        const clip = self.selection.clip orelse return self.say(false, "Select a clip to change its speed", .{});
        if (self.selectedText() != null) return self.say(false, "Text plays the same at any speed", .{});
        const t = self.timeline() orelse return;
        const current = t.tracks.items[track].clips.items[clip].speed;
        var target = current;
        if (faster) {
            for (speeds) |v| if (v > current + 1e-6) {
                target = v;
                break;
            };
        } else {
            var i = speeds.len;
            while (i > 0) {
                i -= 1;
                if (speeds[i] < current - 1e-6) {
                    target = speeds[i];
                    break;
                }
            }
        }
        self.setClipSpeed(track, clip, target);
    }

    /// Whether the selected clip has room to play at `speed`.
    pub fn speedFits(self: *const App, speed: f64) bool {
        const t = self.timeline() orelse return false;
        const ti = self.selection.track orelse return false;
        const ci = self.selection.clip orelse return false;
        const track = t.tracks.items[ti];
        var clip = track.clips.items[ci];
        clip.speed = speed;
        return track.fits(clip, ci);
    }

    /// Plays a clip at `speed`, keeping its start; it can't grow into the next clip.
    pub fn setClipSpeed(self: *App, track: usize, clip: usize, speed: f64) void {
        var next = self.editable() orelse return;
        // Clips linked to it change too, so they stay in step.
        var linked = group.partners(allocator, next, .{ .track = track, .clip = clip }) catch return next.deinit(allocator);
        defer linked.deinit(allocator);
        linked.append(allocator, .{ .track = track, .clip = clip }) catch return next.deinit(allocator);
        for (linked.items) |ref| if (!next.tracks.items[ref.track].setClipSpeed(ref.clip, speed)) {
            next.deinit(allocator);
            return self.say(true, "There's no room after this clip to play it at {d}×", .{speed});
        };
        self.commit(&next);
        const p = self.currentProject() orelse return;
        const name = p.media[self.timeline().?.tracks.items[track].clips.items[clip].media].name;
        self.say(false, "{s} plays at {d}×", .{ name, speed });
    }

    // --- Drags ---------------------------------------------------------------

    // --- Clip properties ------------------------------------------------------

    /// Shows or hides a track's property lanes.
    pub fn toggleExpanded(self: *App, track: usize) void {
        var next = self.editable() orelse return;
        if (track >= next.tracks.items.len) return next.deinit(allocator);
        next.tracks.items[track].expanded = !next.tracks.items[track].expanded;
        self.commit(&next);
    }

    /// The point of `property` within reach of (x, y) on a clip, if any.
    pub fn pointAt(self: *const App, track: usize, clip: usize, property: model.Property, x: i32, y: i32) ?usize {
        const current = self.timeline() orelse return null;
        const t = current.tracks.items[track];
        const c = t.clips.items[clip];
        const r = self.view_layout().timeline;
        const lane = self.view.propertyRow(r, current.*, track, propertyIndex(t.kind, property));
        const reach = 6;
        const curve = c.curves.getPtrConst(property);
        // Only points within reach across, found by halving, so long curves cost no more.
        const xf: f32 = @floatFromInt(x);
        const from = curve.after(self.view.sourceFrameAt(r, c, xf - reach)) -| 1;
        const to = curve.after(self.view.sourceFrameAt(r, c, xf + reach));
        var nearest: ?usize = null;
        var best: i32 = std.math.maxInt(i32);
        for (curve.slice()[from..to], from..) |point, i| {
            const dx = self.view.pointX(r, c, @floatFromInt(point.frame)) - x;
            const dy = View.curveY(lane, property, point.value) - y;
            if (@abs(dx) > reach or @abs(dy) > reach) continue;
            const distance = dx * dx + dy * dy;
            if (distance < best) {
                best = distance;
                nearest = i;
            }
        }
        return nearest;
    }

    /// Starts dragging the point under (x, y), or a new one placed there.
    pub fn beginPoint(self: *App, track: usize, clip: usize, property: model.Property, x: i32, y: i32) void {
        const existing = self.pointAt(track, clip, property, x, y);
        if (!self.beginDraft()) return;
        const t = self.draft.?.tracks.items[track];
        const c = &self.draft.?.tracks.items[track].clips.items[clip];
        const curve = c.curves.getPtr(property);
        const index = existing orelse blk: {
            const r = self.view_layout().timeline;
            const lane = self.view.propertyRow(r, self.draft.?, track, propertyIndex(t.kind, property));
            // The first point of a curve sets the clip's whole value; keep where it was.
            break :blk curve.set(allocator, self.view.sourceAt(r, c.*, x), View.valueAt(lane, property, y)) catch {
                self.endDraft(false);
                return self.say(true, "Not enough memory to add a point", .{});
            };
        };
        self.selection = .{ .track = track, .clip = clip };
        self.drag = .{ .point = .{ .track = track, .clip = clip, .property = property, .index = index } };
        self.draft_changed = true;
        self.sayValue(property, curve.slice()[index].value);
    }

    /// Moves the dragged point to (x, y), within its clip and between its neighbors.
    pub fn dragPoint(self: *App, x: i32, y: i32) void {
        const p = self.drag.point;
        var d = &(self.draft orelse return);
        const t = d.tracks.items[p.track];
        const c = &d.tracks.items[p.track].clips.items[p.clip];
        const r = self.view_layout().timeline;
        const lane = self.view.propertyRow(r, d.*, p.track, propertyIndex(t.kind, p.property));
        const v = View.valueAt(lane, p.property, y);
        c.curves.getPtr(p.property).move(p.index, self.view.sourceAt(r, c.*, x), v);
        self.draft_changed = true;
        self.sayValue(p.property, v);
    }

    /// Removes a point from a clip's curve.
    pub fn removePoint(self: *App, track: usize, clip: usize, property: model.Property, index: usize) void {
        var next = self.editable() orelse return;
        next.tracks.items[track].clips.items[clip].curves.getPtr(property).remove(index);
        self.commit(&next);
    }

    /// The selected clip's track kind, when a clip is selected.
    pub fn selectedClipKind(self: *const App) ?model.Kind {
        const t = self.timeline() orelse return null;
        const ti = self.selection.track orelse return null;
        if (self.selection.clip == null or ti >= t.tracks.items.len) return null;
        return t.tracks.items[ti].kind;
    }

    /// The source frame the Inspector shows a clip's properties at: under the
    /// playhead when it's over the clip, or else the clip's first.
    fn inspectedFrame(track: model.Track, ci: usize, playhead: i64) i64 {
        const clip = track.clips.items[ci];
        if (playhead >= clip.at and playhead < clip.end()) return track.sourceFrame(ci, playhead);
        return clip.from;
    }

    /// Adds a text clip at the playhead, as one change, and selects it for
    /// editing in the Inspector.
    pub fn newText(self: *App) void {
        const doc = &(self.doc orelse return);
        const name = doc.addText("Title") catch |err| return self.explain(err);
        defer allocator.free(name);
        self.projectChanged();
        const p = self.currentProject() orelse return;
        const index = p.mediaIndex(name) orelse return;
        self.doc.?.join_next = true;
        self.place(index, .{ .at = self.playhead, .track = self.selection.track });
        self.doc.?.join_next = false;
        self.focus = .inspector;
        self.loadTextField();
        self.text_focus = .field;
        self.text_field.selectAll();
        self.inspector_scroll = 0;
    }

    /// The selected clip's text media, when it's a text clip.
    pub fn selectedText(self: *const App) ?struct { index: u32, text: project.Text } {
        const p = self.currentProject() orelse return null;
        const t = self.timeline() orelse return null;
        const ti = self.selection.track orelse return null;
        const ci = self.selection.clip orelse return null;
        if (ti >= t.tracks.items.len or ci >= t.tracks.items[ti].clips.items.len) return null;
        const index = t.tracks.items[ti].clips.items[ci].media;
        const text = p.media[index].text orelse return null;
        return .{ .index = index, .text = text };
    }

    /// Fills the Inspector's text controls from the selected text clip.
    pub fn loadTextField(self: *App) void {
        const selected = self.selectedText() orelse {
            self.text_media = null;
            self.text_focus = null;
            return;
        };
        self.text_field = @TypeOf(self.text_field).init(selected.text.content) catch .{};
        self.text_size.set(selected.text.size);
        self.text_media = selected.index;
    }

    /// Keeps the text controls showing the selected clip's text, unless
    /// they're being edited.
    pub fn syncTextField(self: *App) void {
        const selected = self.selectedText();
        const index: ?u32 = if (selected) |sel| sel.index else null;
        if (index != self.text_media) {
            self.endTextEditing();
            return self.loadTextField();
        }
        if (self.text_focus != null) return;
        const sel = selected orelse return;
        if (!std.mem.eql(u8, sel.text.content, self.text_field.value()) or sel.text.size != self.text_size.range.value) self.loadTextField();
    }

    /// Writes the text controls to the selected text clip's media.
    pub fn applyText(self: *App) void {
        const selected = self.selectedText() orelse return;
        var text = selected.text;
        text.content = @constCast(self.text_field.value());
        text.size = @floatCast(self.text_size.range.value);
        self.setText(selected.index, text);
    }

    pub fn setTextColor(self: *App, rgb: u24) void {
        const selected = self.selectedText() orelse return;
        var text = selected.text;
        text.color = rgb;
        self.setText(selected.index, text);
        self.endTextEditing();
    }

    fn setText(self: *App, index: u32, text: project.Text) void {
        const doc = &(self.doc orelse return);
        doc.setText(index, text) catch |err| return self.explain(err);
        self.projectChanged();
    }

    /// Takes the keyboard from the text controls; the next change to the text
    /// is its own undo step.
    pub fn endTextEditing(self: *App) void {
        if (self.text_focus == .size) self.text_size.commit();
        self.text_focus = null;
        if (self.doc) |*doc| doc.endMerge();
    }

    /// How wide `part` of text media's words is in the project's frame, in pixels.
    pub fn textWidth(words: project.Text, part: []const u8) f32 {
        return ui_typesetter.width(words, 1, part);
    }

    /// How big text media's words are in the project's frame, in pixels. The
    /// size is remembered, since the viewer asks often.
    pub fn textSize(words: project.Text) ?[2]f32 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(words.content);
        hash.update(std.mem.asBytes(&words.size));
        const key = hash.final();
        if (text_sizes.get(key)) |size| return size;
        const measured = ui_typesetter.measure(words, 1) orelse return null;
        const size = [2]f32{ @floatFromInt(measured[0]), @floatFromInt(measured[1]) };
        // Typing makes a new size each time, so old ones are let go.
        if (text_sizes.count() > 256) text_sizes.clearRetainingCapacity();
        text_sizes.put(allocator, key, size) catch {};
        return size;
    }

    /// The project's frame, in pixels, for showing positions.
    pub fn frameSize(self: *const App) [2]u32 {
        const p = self.currentProject() orelse return .{ 1920, 1080 };
        return .{ p.width, p.height };
    }

    /// The selected clip's value of `property`, as the Inspector shows it.
    pub fn inspectedValue(self: *const App, property: model.Property) ?f32 {
        const t = self.timeline() orelse return null;
        const ti = self.selection.track orelse return null;
        const ci = self.selection.clip orelse return null;
        const track = t.tracks.items[ti];
        return track.clips.items[ci].value(property, @floatFromInt(inspectedFrame(track, ci, self.playhead)));
    }

    /// Sets the selected clip's `property` in `timeline`: the whole clip's value
    /// when its curve has at most one point, or a point at the inspected frame.
    pub fn applyProperty(self: *App, target: *model.Timeline, property: model.Property, v: f32) bool {
        const ti = self.selection.track orelse return false;
        const ci = self.selection.clip orelse return false;
        const track = target.tracks.items[ti];
        const curve = target.tracks.items[ti].clips.items[ci].curves.getPtr(property);
        const range = property.range();
        const value = std.math.clamp(v, range[0], range[1]);
        const whole = curve.slice().len <= 1;
        const done = if (whole)
            curve.setConstant(allocator, value)
        else if (curve.set(allocator, inspectedFrame(track, ci, self.playhead), value)) |_| {} else |err| err;
        done catch {
            self.say(true, "Not enough memory to change {s}", .{property.label()});
            return false;
        };
        return true;
    }

    /// Sets the selected clip's `property` now, as one change to the file.
    pub fn setProperty(self: *App, property: model.Property, v: f32) void {
        var next = self.editable() orelse return;
        if (!self.applyProperty(&next, property, v)) return next.deinit(allocator);
        self.commit(&next);
        self.sayValue(property, v);
    }

    /// Moves the selected picture by (dx, dy) pixels of the project's frame.
    /// Nudges in a row are one undo step.
    pub fn nudge(self: *App, dx: f32, dy: f32) void {
        const ti = self.selection.track orelse return;
        const ci = self.selection.clip orelse return;
        const size = self.frameSize();
        const x = (self.inspectedValue(.x) orelse return) + dx / @as(f32, @floatFromInt(size[0]));
        const y = (self.inspectedValue(.y) orelse return) + dy / @as(f32, @floatFromInt(size[1]));
        var next = self.editable() orelse return;
        if (!self.applyProperty(&next, .x, x) or !self.applyProperty(&next, .y, y)) return next.deinit(allocator);
        self.commitMerging(&next, 0x6e75_0000_0000_0000 | @as(u64, ti) << 24 | @as(u64, ci));
        var bx: [16]u8 = undefined;
        var by: [16]u8 = undefined;
        self.say(false, "Position {s}, {s}", .{ formatValue(&bx, .x, x, size), formatValue(&by, .y, y, size) });
    }

    /// Nudges the focused property by 5%, or 1% with `fine`.
    pub fn stepProperty(self: *App, up: bool, fine: bool) void {
        const kind = self.selectedClipKind() orelse return;
        const properties = model.Property.of(kind);
        const property = properties[@min(self.inspector_property, properties.len - 1)];
        const current = self.inspectedValue(property) orelse return;
        const step = property.step(fine, self.frameSize());
        self.setProperty(property, current + if (up) step else -step);
    }

    /// Starts dragging an Inspector slider; the file changes once, on release.
    pub fn beginSlider(self: *App, property: model.Property, v: f32) void {
        if (!self.beginDraft()) return;
        self.drag = .{ .slider = property };
        self.dragSlider(v);
    }

    pub fn dragSlider(self: *App, v: f32) void {
        const property = self.drag.slider;
        const d = &(self.draft orelse return);
        if (self.applyProperty(d, property, v)) self.draft_changed = true;
        self.sayValue(property, std.math.clamp(v, property.range()[0], property.range()[1]));
    }

    pub const Change = struct { model.Property, f32 };

    /// Sets the selected clip's properties in the draft, as a drag in the viewer does.
    pub fn dragProperties(self: *App, changes: []const Change) void {
        const d = &(self.draft orelse return);
        for (changes) |change| {
            if (self.applyProperty(d, change[0], change[1])) self.draft_changed = true;
        }
        const last = changes[changes.len - 1];
        self.sayValue(last[0], std.math.clamp(last[1], last[0].range()[0], last[0].range()[1]));
    }

    /// Shows a property's value in the header, as it's dragged.
    fn sayValue(self: *App, property: model.Property, v: f32) void {
        var buffer: [16]u8 = undefined;
        self.say(false, "{s} {s}", .{ property.label(), formatValue(&buffer, property, v, self.frameSize()) });
    }

    pub fn beginDraft(self: *App) bool {
        if (self.draft != null) return true;
        self.draft = self.editable() orelse return false;
        return true;
    }

    pub fn endDraft(self: *App, keep: bool) void {
        var d = self.draft orelse return;
        self.draft = null;
        self.draft_changed = false;
        if (keep) self.commit(&d) else {
            d.deinit(allocator);
            self.pushSnapshot();
        }
    }

    /// Snaps `frame` to the playhead or a clip edge within 8 px, ignoring `skip`.
    pub fn snap(self: *const App, r: Rect, frame: i64, skip_track: ?usize, skip_clip: ?usize) i64 {
        const t = self.timeline() orelse return frame;
        const reach: i64 = @intFromFloat(@ceil(8 / self.view.zoom));
        var best = frame;
        var best_distance = reach + 1;
        _ = r;
        const consider = struct {
            fn f(candidate: i64, target: i64, b: *i64, d: *i64) void {
                const distance: i64 = @intCast(@abs(candidate - target));
                if (distance < d.*) {
                    d.* = distance;
                    b.* = candidate;
                }
            }
        }.f;
        consider(self.playhead, frame, &best, &best_distance);
        consider(0, frame, &best, &best_distance);
        for (t.tracks.items, 0..) |track, ti| for (track.clips.items, 0..) |clip, ci| {
            if (skip_track == ti and skip_clip == ci) continue;
            consider(clip.at, frame, &best, &best_distance);
            consider(clip.end(), frame, &best, &best_distance);
        };
        return best;
    }

    // --- Playback ------------------------------------------------------------

    /// Pauses, or plays forward at the playback speed.
    pub fn togglePlay(self: *App) void {
        if (self.engine.playing) self.engine.pause() else self.playForward();
    }

    /// J and L: play in a direction, and each further press there goes a speed faster.
    pub fn shuttle(self: *App, forward: bool) void {
        const same = self.engine.playing and (self.engine.direction > 0) == forward;
        if (same and self.transport_speed + 1 < transport_speeds.len) return self.setTransportSpeed(self.transport_speed + 1);
        if (same) return;
        if (forward) self.playForward() else self.playBackward();
    }

    pub fn seek(self: *App, frame: i64) void {
        self.playhead = std.math.clamp(frame, 0, @max(self.duration(), 0));
        if (self.engine.playing) self.engine.play(self.playhead, self.engine.direction);
        self.requestFrame();
    }

    /// Advances the playhead during playback. Returns true while playing.
    pub fn tick(self: *App, timeline_rect: Rect) bool {
        if (!self.engine.playing) return false;
        var position = self.engine.position();
        const end = self.duration();
        if (position >= end or position < 0) {
            position = std.math.clamp(position, 0, end);
            self.engine.pause();
        }
        if (position != self.playhead) {
            self.playhead = position;
            self.view.follow(timeline_rect, position);
            self.requestFrame();
        }
        return self.engine.playing;
    }

    // --- Export --------------------------------------------------------------

    /// Shows the name and shortcut of the icon button the pointer rests on.
    /// The Export button lists exports instead, once there are some.
    pub fn updateTip(self: *App, now: u64) bool {
        const draw = @import("draw.zig");
        const over: ?Control = for ([_]Control{ .panels, .settings, .code, .export_project }) |control| {
            if (draw.controlRect(self, control).contains(self.pointer[0], self.pointer[1])) break control;
        } else null;
        const wanted = if (over == .export_project and self.exports.jobs.items.len > 0) null else over;
        const blocked = self.settings_window.open or self.export_panel.open or self.menuOpen() or self.drag != .none or self.press != null;
        // Moving to the next button while a tip shows names that button at once.
        const switched = self.tip.open and wanted != null and wanted != self.tip_for;
        if (wanted != null) self.tip_for = wanted;
        return self.tip.update(now, wanted != null and !blocked, false, 500, 0) or switched;
    }

    /// Opens the Export panel, or closes it when it's open.
    pub fn toggleExportPanel(self: *App) void {
        if (self.export_panel.open) return self.export_panel.close();
        const p = self.currentProject() orelse return;
        self.closeMenu();
        self.export_panel.show(p);
    }

    /// Starts exporting the project with its export settings, beside any
    /// exports already running.
    pub fn startExport(self: *App) void {
        const p = self.currentProject() orelse return;
        if (p.timeline.duration() == 0) return self.say(false, "Add clips to the timeline to export", .{});
        if (self.exports.writing(p.output.path)) return self.say(false, "{s} is being exported already", .{std.fs.path.basename(p.output.path)});
        if (export_panel.mismatch(p.output.path, p.output.video, p.output.audio)) |problem| return self.say(true, "{s}", .{problem});
        var snapshot = compose.Snapshot.fromProject(allocator, p, p.timeline) catch return;
        const settings = exportSettings(p.output) catch {
            snapshot.deinit();
            return;
        };
        _ = self.exports.start(snapshot, settings) catch {
            snapshot.deinit();
            allocator.free(settings.path);
            return self.say(true, "Couldn't start the export", .{});
        };
        self.say(false, "Exporting to {s}", .{std.fs.path.basename(p.output.path)});
    }

    pub fn exportFinished(self: *App, event: *const s.SDL_Event) void {
        const job = self.exports.finished(event) orelse return;
        switch (job.state) {
            .done => self.say(false, "Exported {s}", .{job.path}),
            .cancelled => self.say(false, "Export of {s} cancelled", .{job.name}),
            .failed => self.say(true, "Export of {s} failed: {s}", .{ job.name, job.failure() }),
            .running => {},
        }
    }

    // --- Settings ------------------------------------------------------------

    /// Reads the settings file. With `remember`, changes are saved to it.
    pub fn loadSettings(self: *App, remember: bool) void {
        const file = user_files.path(allocator, "settings") orelse return;
        const saved = user_files.read(allocator, file);
        defer if (saved) |text| allocator.free(text);
        self.settings.deinit();
        self.settings = Settings.parse(allocator, saved orelse "");
        // The editor command used to have a file of its own.
        if (self.settings.editor.len == 0) if (legacyEditor()) |legacy| {
            defer s.SDL_free(@constCast(legacy.ptr));
            self.settings.setText(&self.settings.editor, std.mem.trim(u8, legacy, " \t\r\n")) catch {};
        };
        if (remember) self.settings_file = file else allocator.free(file);
        self.applyAppearance();
    }

    /// Writes the settings, after any change to them.
    pub fn saveSettings(self: *const App) void {
        const file = self.settings_file orelse return;
        const text = self.settings.serialize() catch return;
        defer allocator.free(text);
        user_files.write(file, text);
    }

    /// Sets the theme from the appearance setting, following the system's when asked.
    pub fn applyAppearance(self: *App) void {
        self.theme = switch (self.settings.appearance) {
            .system => systemTheme(),
            .dark => ui.Theme.dark,
            .light => ui.Theme.light,
        };
    }

    // --- Code editor ---------------------------------------------------------

    /// The editor command from before settings had a file, if any. The caller
    /// frees it with `SDL_free`.
    fn legacyEditor() ?[]const u8 {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = code_editor.settingsPath(&path_buffer) orelse return null;
        var size: usize = 0;
        const data = s.SDL_LoadFile(path.ptr, &size) orelse return null;
        return @as([*]const u8, @ptrCast(data))[0..size];
    }

    pub fn openInEditor(self: *App) void {
        const doc = &(self.doc orelse return);
        const cmd = code_editor.command(self.settings.editor);
        const path_env = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "";
        const line = code_editor.shellCommand(allocator, cmd, doc.path, code_editor.terminal(path_env)) catch |err| {
            if (err == error.NoTerminal) return self.say(true, "{s} runs in a terminal, but none was found; set $TERMINAL", .{code_editor.program(cmd)});
            return self.say(true, "Couldn't open the code editor", .{});
        };
        defer allocator.free(line);
        code_editor.spawn(line) catch return self.say(true, "Couldn't start {s}", .{code_editor.program(cmd)});
        self.say(false, "Opened {s} in {s}; changes load when you save", .{ doc.fileName(), code_editor.program(cmd) });
    }

    // --- Dialogs -------------------------------------------------------------

    pub fn showDialog(self: *App, purpose: DialogPurpose) void {
        const w = self.window orelse return;
        const userdata: ?*anyopaque = @ptrFromInt(@as(usize, self.events.dialog) << 8 | @backingInt(purpose));
        switch (purpose) {
            .import => {
                const video = "mp4;mov;mkv;webm;avi;m4v;mxf;mts";
                const audio = "mp3;wav;aac;flac;m4a;ogg;opus";
                const images = "png;jpg;jpeg;webp;gif;bmp;tif;tiff;svg";
                const all = s.SDL_DialogFileFilter{ .name = "All files", .pattern = "*" };
                const filters: [2]s.SDL_DialogFileFilter = switch (self.import_kind) {
                    .any => .{ .{ .name = "Video, audio, and images", .pattern = video ++ ";" ++ audio ++ ";" ++ images }, all },
                    .video => .{ .{ .name = "Video", .pattern = video }, all },
                    .audio => .{ .{ .name = "Audio", .pattern = audio }, all },
                    .images => .{ .{ .name = "Images", .pattern = images }, all },
                };
                self.import_kind = .any;
                const dir = if (self.doc) |*d| d.dir else null;
                var dir_z: [1024]u8 = undefined;
                const location: ?[*:0]const u8 = if (dir) |d| (std.fmt.bufPrintSentinel(&dir_z, "{s}", .{d}, 0) catch null) else null;
                s.SDL_ShowOpenFileDialog(onDialog, userdata, w, &filters, filters.len, location, true);
            },
            .open => {
                const filters = [_]s.SDL_DialogFileFilter{.{ .name = "cutl1ne projects", .pattern = "c1" }};
                s.SDL_ShowOpenFileDialog(onDialog, userdata, w, &filters, filters.len, null, false);
            },
            .create => {
                const filters = [_]s.SDL_DialogFileFilter{.{ .name = "cutl1ne projects", .pattern = "c1" }};
                s.SDL_ShowSaveFileDialog(onDialog, userdata, w, &filters, filters.len, "Untitled.c1");
            },
            .lut => {
                const filters = [_]s.SDL_DialogFileFilter{ .{ .name = "LUTs", .pattern = "cube" }, .{ .name = "All files", .pattern = "*" } };
                s.SDL_ShowOpenFileDialog(onDialog, userdata, w, &filters, filters.len, null, false);
            },
            .lut_export => {
                const filters = [_]s.SDL_DialogFileFilter{.{ .name = "LUTs", .pattern = "cube" }};
                var name: [80]u8 = undefined;
                const suggested = std.fmt.bufPrintSentinel(&name, "{s}.cube", .{std.mem.trim(u8, self.lut_creator.name.value(), " ")}, 0) catch "Look.cube";
                s.SDL_ShowSaveFileDialog(onDialog, userdata, w, &filters, filters.len, suggested.ptr);
            },
            .export_path => {
                const filters = [_]s.SDL_DialogFileFilter{
                    .{ .name = "Video files", .pattern = "mp4;mov;mkv;webm" },
                    .{ .name = "All files", .pattern = "*" },
                };
                const current = if (self.currentProject()) |p| p.output.path else "";
                const location = allocator.dupeSentinel(u8, current, 0) catch return;
                defer allocator.free(location);
                s.SDL_ShowSaveFileDialog(onDialog, userdata, w, &filters, filters.len, location.ptr);
            },
            .export_folder => {
                const location = allocator.dupeSentinel(u8, self.settings.folder, 0) catch return;
                defer allocator.free(location);
                s.SDL_ShowOpenFolderDialog(onDialog, userdata, w, if (location.len > 0) location.ptr else null, false);
            },
        }
    }

    pub const DialogResult = struct { purpose: DialogPurpose, paths: std.ArrayList([]u8) };

    /// Runs on whichever thread SDL chooses; posts copies of the paths to the UI thread.
    fn onDialog(userdata: ?*anyopaque, files: [*c]const [*c]const u8, _: c_int) callconv(.c) void {
        if (files == null or files[0] == null) return;
        const tag = @intFromPtr(userdata);
        var result = DialogResult{ .purpose = @fromBackingInt(@intCast(@as(u8, @truncate(tag)))), .paths = .empty };
        var i: usize = 0;
        while (files[i] != null) : (i += 1) {
            const copy = allocator.dupe(u8, std.mem.span(files[i])) catch continue;
            result.paths.append(allocator, copy) catch allocator.free(copy);
        }
        const owned = allocator.create(DialogResult) catch return;
        owned.* = result;
        var event = std.mem.zeroes(s.SDL_Event);
        event.type = @intCast(tag >> 8);
        event.user.data1 = owned;
        _ = s.SDL_PushEvent(&event);
    }

    pub fn dialogFinished(self: *App, event: *const s.SDL_Event) void {
        const result: *DialogResult = @ptrCast(@alignCast(event.user.data1 orelse return));
        defer {
            for (result.paths.items) |p| allocator.free(p);
            result.paths.deinit(allocator);
            allocator.destroy(result);
        }
        switch (result.purpose) {
            .import => self.importFiles(@ptrCast(result.paths.items)),
            .lut => if (result.paths.items.len > 0) self.importLut(result.paths.items[0]),
            .lut_export => if (result.paths.items.len > 0) {
                const path = allocator.dupeSentinel(u8, result.paths.items[0], 0) catch return;
                defer allocator.free(path);
                lut_panel.exportTo(self, path);
            },
            .open => self.openProject(result.paths.items[0]),
            .create => self.createProject(result.paths.items[0]),
            .export_path => {
                // A name without a file type gets the default one.
                const chosen = result.paths.items[0];
                const path = if (std.fs.path.extension(chosen).len > 0)
                    allocator.dupe(u8, chosen) catch return
                else
                    std.fmt.allocPrint(allocator, "{s}.{t}", .{ chosen, self.settings.container }) catch return;
                defer allocator.free(path);
                export_panel.setExport(self, path);
            },
            .export_folder => {
                self.settings.setText(&self.settings.folder, result.paths.items[0]) catch return;
                self.saveSettings();
            },
        }
    }

    pub fn importFiles(self: *App, paths: []const []const u8) void {
        const doc = &(self.doc orelse return);
        const added = doc.addMedia(paths) catch |err| return self.explain(err);
        self.projectChanged();
        if (added > 0) self.say(false, "Added {d} file{s} to {s}", .{ added, if (added == 1) "" else "s", doc.fileName() });
    }

    /// The wordmark's area, which reveals the window controls.
    pub fn wordmark(_: *const App) Rect {
        return .{ .x = 18, .y = 8, .w = 76, .h = 32 };
    }

    /// Shows or hides the window controls when the pointer moves near them or away.
    pub fn pointWindowControls(self: *App, x: ?[2]i32) bool {
        const changed = if (x) |p| self.window_controls.point(self.wordmark(), p[0], p[1]) else self.window_controls.leave();
        if (!changed) return false;
        const surface = self.surface orelse return true;
        if (surface.windowControls()) |bounds| self.window_controls.bounds = bounds;
        surface.showWindowControls(self.window_controls.hovered, self.reduced_motion);
        return true;
    }

    pub fn viewerFrame(self: *const App) Rect {
        const body = self.view_layout().viewer;
        return layout.fitFrame(.{ .x = body.x + 12, .y = body.y + 40, .w = body.w - 24, .h = body.h - 40 - 56 });
    }

    pub fn view_layout(self: *const App) layout.Layout {
        var l = layout.Layout.of(self.width, self.height, &self.dock);
        for (std.enums.values(Region)) |region| if (self.windows.has(region)) l.set(region, self.windows.panelRect(region));
        return l;
    }

    // --- Windows -------------------------------------------------------------

    /// The window `region` is in: null for the main one.
    pub fn hostOf(self: *const App, region: Region) windows.Place {
        return if (self.windows.has(region)) region else null;
    }

    pub fn sdlWindow(self: *const App, in: windows.Place) *s.SDL_Window {
        if (in) |region| if (self.windows.open.get(region)) |w| return w.surface.window;
        return self.window.?;
    }

    /// Whether any of the app's windows has the keyboard.
    pub fn hasKeyboard(self: *const App) bool {
        const focused = s.SDL_GetKeyboardFocus() orelse return false;
        if (focused == self.window) return true;
        return self.windows.byId(s.SDL_GetWindowID(focused)) != null;
    }

    pub fn rendererFor(self: *const App, in: windows.Place) *s.SDL_Renderer {
        if (in) |region| if (self.windows.open.get(region)) |w| return w.surface.renderer;
        return self.surface.?.renderer;
    }

    /// Moves `region` to a window of its own, at `at` on screen or else where
    /// it was. The main window keeps at least one panel.
    pub fn detach(self: *App, region: Region, at: ?[2]f32) void {
        if (self.windows.has(region) or self.window == null) return;
        const was = self.view_layout().rect(region);
        const docked = self.dock.shown(layout.panel(region));
        if (docked and !self.dock.hide(self.dockArea(), layout.panel(region))) return;
        const width = @max(was.w, layout.window_min[0]) + 2 * layout.gap;
        const height = @max(was.h, layout.window_min[1]) + 2 * layout.gap;
        const corner = at orelse windows.toScreen(self.window.?, @floatFromInt(was.x), @floatFromInt(was.y));
        // Pictures on the main window's renderer are made again on the new one.
        self.releasePictures(region);
        if (!self.windows.openAt(region, @intFromFloat(corner[0]), @intFromFloat(corner[1]), width, height)) {
            if (docked) self.showPanel(region);
            return self.say(true, "Couldn't open a window for {s}", .{region.title()});
        }
        self.focus = region;
        self.hover_title = null;
        self.panelsChanged();
    }

    /// Moves `region` to a window of its own, or back to the main window.
    pub fn togglePanelWindow(self: *App, region: Region) void {
        if (self.windows.has(region)) self.attach(region) else self.detach(region, null);
    }

    /// Puts `region` back in the main window, where it was.
    pub fn attach(self: *App, region: Region) void {
        if (!self.windows.has(region)) return;
        self.closeWindow(region);
        self.showPanel(region);
    }

    fn closeWindow(self: *App, region: Region) void {
        self.releasePictures(region);
        self.library.dropPosters(windows.index(region));
        self.windows.close(region);
        self.hover_title = null;
    }

    /// Lets go of `region`'s pictures on its window's renderer, as it moves
    /// to another window; they're made again where it's drawn next.
    fn releasePictures(self: *App, region: Region) void {
        switch (region) {
            .viewer => {
                if (self.texture) |t| s.SDL_DestroyTexture(t);
                self.texture = null;
                self.texture_size = .{ 0, 0 };
            },
            .timeline => if (self.filmstrip) |strip| strip.clear(),
            .lut => self.lut_creator.dropTextures(),
            .media, .inspector => {},
        }
    }

    /// Restores panels' own windows from the last session.
    pub fn loadWindows(self: *App) void {
        self.windows_remembered = true;
        const file = user_files.path(allocator, "windows") orelse return;
        defer allocator.free(file);
        const saved = user_files.read(allocator, file) orelse return;
        defer allocator.free(saved);
        var lines = std.mem.tokenizeScalar(u8, saved, '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const name = words.next() orelse continue;
            const region = std.meta.stringToEnum(Region, name) orelse continue;
            var numbers: [4]i32 = undefined;
            for (&numbers) |*n| n.* = std.fmt.parseInt(i32, words.next() orelse "", 10) catch break;
            if (words.next() != null) continue;
            self.detach(region, .{ @floatFromInt(numbers[0]), @floatFromInt(numbers[1]) });
            if (self.windows.open.get(region)) |w| _ = s.SDL_SetWindowSize(w.surface.window, @max(numbers[2], layout.window_min[0]), @max(numbers[3], layout.window_min[1]));
        }
    }

    /// Saves where panels' own windows are, for the next session.
    pub fn saveWindows(self: *const App) void {
        if (!self.windows_remembered) return;
        const file = user_files.path(allocator, "windows") orelse return;
        defer allocator.free(file);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        for (std.enums.values(Region)) |region| if (self.windows.open.get(region)) |w| {
            var x: c_int = 0;
            var y: c_int = 0;
            var width: c_int = 0;
            var height: c_int = 0;
            _ = s.SDL_GetWindowPosition(w.surface.window, &x, &y);
            _ = s.SDL_GetWindowSize(w.surface.window, &width, &height);
            out.writer.print("{s} {d} {d} {d} {d}\n", .{ @tagName(region), x, y, width, height }) catch return;
        };
        user_files.write(file, out.written());
    }

    // --- Panels --------------------------------------------------------------

    /// Restores the saved arrangement. With `remember`, changes are saved too.
    pub fn loadDock(self: *App, remember: bool) void {
        const file = user_files.path(allocator, "layout") orelse return;
        const saved = user_files.read(allocator, file);
        defer if (saved) |text| allocator.free(text);
        // A chosen startup layout wins over the last arrangement.
        const startup = self.settings.startup_layout;
        const chosen: ?[]const u8 = if (startup.len == 0) null else if (layout.preset(startup)) |dock| dock else if (self.settings.layoutIndex(startup)) |i| self.settings.layouts.items[i].dock else null;
        self.dock = layout.dock(chosen orelse saved);
        if (remember) self.dock_file = file else allocator.free(file);
    }

    /// After panels move or resize: the timeline view stays in bounds, the viewer
    /// renders at its new size, and the arrangement is saved.
    pub fn panelsChanged(self: *App) void {
        self.clampTimelineView();
        self.requestFrame();
        self.saveDock();
        self.saveWindows();
    }

    pub fn saveDock(self: *const App) void {
        const file = self.dock_file orelse return;
        var buffer: [256]u8 = undefined;
        user_files.write(file, self.dock.format(&buffer) catch return);
    }

    pub fn dockArea(self: *const App) ui.Rect {
        return layout.dockArea(self.width, self.height);
    }

    /// The docked panel whose title, which picks the panel up, is at (x, y).
    pub fn titleAt(self: *const App, x: i32, y: i32) ?Region {
        const l = self.view_layout();
        for (std.enums.values(Region)) |region| if (!self.windows.has(region) and layout.titleRect(l.rect(region)).contains(x, y)) return region;
        return null;
    }

    /// The docked panel whose title row is at (x, y).
    pub fn titleRowAt(self: *const App, x: i32, y: i32) ?Region {
        const l = self.view_layout();
        for (std.enums.values(Region)) |region| if (!self.windows.has(region) and layout.titleRow(l.rect(region)).contains(x, y)) return region;
        return null;
    }

    /// Where a panel's title-row button goes. Docked panels have Hide, then
    /// the one that moves them to a window, while another panel stays docked;
    /// a panel in its own window has the one that brings it back.
    pub fn titleButtonRect(self: *const App, button: TitleButton) ?Rect {
        if (!self.shown(button.region)) return null;
        const r = self.view_layout().rect(button.region);
        const detached = self.windows.has(button.region);
        return switch (button.action) {
            .attach => if (detached) ui.Dock.actionRect(r, 0) else null,
            .hide => if (!detached and self.dock.count() > 1) ui.Dock.actionRect(r, 0) else null,
            .detach => if (!detached and self.dock.count() > 1) ui.Dock.actionRect(r, 1) else null,
        };
    }

    pub fn titleButtonAt(self: *const App, x: i32, y: i32) ?TitleButton {
        for (std.enums.values(Region)) |region| for ([_]@FieldType(TitleButton, "action"){ .hide, .detach, .attach }) |action| {
            const button = TitleButton{ .region = region, .action = action };
            if (self.titleButtonRect(button)) |r| if (r.contains(x, y)) return button;
        };
        return null;
    }

    pub fn pressTitleButton(self: *App, button: TitleButton) void {
        switch (button.action) {
            .hide => self.hidePanel(button.region),
            .detach => self.detach(button.region, null),
            .attach => self.attach(button.region),
        }
    }

    /// Whether `region` is shown, docked or in a window of its own.
    pub fn shown(self: *const App, region: Region) bool {
        return self.dock.shown(layout.panel(region)) or self.windows.has(region);
    }

    /// Hides `region`; the panels beside it take its space, and focus moves on
    /// if it was there. A panel in its own window closes it.
    pub fn hidePanel(self: *App, region: Region) void {
        if (self.windows.has(region)) {
            self.closeWindow(region);
        } else if (!self.dock.hide(self.dockArea(), layout.panel(region))) return;
        if (self.focus == region) self.focus = self.nextShown(region, false);
        self.hover_title = null;
        self.panelsChanged();
    }

    /// Shows `region` where it was, and focuses it.
    pub fn showPanel(self: *App, region: Region) void {
        var showing = std.EnumArray(Region, bool).initUndefined();
        for (std.enums.values(Region)) |other| showing.set(other, self.shown(other));
        self.dock.show(self.dockArea(), layout.panel(region), region.home(showing));
        self.focus = region;
        self.panelsChanged();
    }

    /// The next shown panel after `region`, or before it when `backward`.
    /// Only panels in the same window take turns.
    pub fn nextShown(self: *const App, region: Region, backward: bool) Region {
        const host = self.hostOf(region);
        var next = region.next(backward);
        while ((!self.shown(next) or self.hostOf(next) != host) and next != region) next = next.next(backward);
        return next;
    }

    /// The panel being moved, whose grip stays shown.
    pub fn heldPanel(self: *const App) ?ui.Dock.Panel {
        return if (self.drag == .panel) self.drag.panel.panel else null;
    }

    /// Docks the focused panel along an edge of the window, as dragging it there would.
    pub fn dockFocused(self: *App, side: ui.Dock.Side) void {
        // A panel in its own window comes back first.
        self.attach(self.focus);
        self.dock.move(self.dockArea(), layout.panel(self.focus), .{ .target = null, .side = side });
        self.panelsChanged();
    }

    /// The pointer's shape for what it's dragging, or else what it's over.
    pub fn pointerShape(self: *const App) cursors.Shape {
        const divider: ?ui.Dock.Divider = switch (self.drag) {
            .divider => |d| d,
            .none => self.hover_divider,
            else => null,
        };
        if (divider) |d| return if (self.dock.axis(d) == .row) .columns else .rows;
        if (self.drag == .none or self.drag == .picture) if (viewer_edit.pointerShape(self, self.pointer[0], self.pointer[1])) |shape| return shape;
        if (self.drag == .panel or (self.drag == .none and self.dock.hovered != null)) return .move;
        const edge = self.activeEdge() orelse return .default;
        // With Ctrl held, a clip's edge stretches it instead of trimming it.
        const stretching = s.SDL_GetModState() & shortcut.modifier != 0;
        return switch (edge) {
            .trim => |trim| if (stretching) .columns else if (trim.start) .trim_start else .trim_end,
            .resize => .rows,
        };
    }
};

/// FFmpeg encoder names for the project's export settings.
pub fn exportSettings(o: project.Export) !compose.ExportSettings {
    return .{
        .path = try allocator.dupeSentinel(u8, o.path, 0),
        .video = switch (o.video) {
            .h264 => "libx264",
            .hevc => "libx265",
            .av1 => "libsvtav1",
            .vp9 => "libvpx-vp9",
            .prores => "prores_ks",
        },
        .audio = switch (o.audio) {
            .aac => "aac",
            .opus => "libopus",
            .flac => "flac",
            .mp3 => "libmp3lame",
        },
        .quality = o.quality,
    };
}

pub fn systemTheme() ui.Theme {
    return if (s.SDL_GetSystemTheme() == s.SDL_SYSTEM_THEME_LIGHT) ui.Theme.light else ui.Theme.dark;
}

test "a file's picture and sound land on tracks with the same number" {
    const a = std.testing.allocator;
    var t = model.Timeline{};
    defer t.deinit(a);
    try t.tracks.append(a, .{ .kind = .video });
    try t.tracks.append(a, .{ .kind = .audio });
    try t.tracks.items[0].clips.append(a, .{ .media = 0, .at = 0, .from = 0, .to = 100 });
    const clip = model.Clip{ .media = 1, .at = 50, .from = 0, .to = 48 };
    // V1 is taken there, so picture and sound go on V2 and A2, though A1 is free.
    const over = App.plan(t, clip, true, true, .{ .at = 50, .track = 0 }).?;
    try std.testing.expect(over.video == 1 and over.audio == 1);
    // After V1's clip, both fit V1 and A1, aimed at either.
    var later = clip;
    later.at = 100;
    const after = App.plan(t, later, true, true, .{ .at = 100, .track = 1 }).?;
    try std.testing.expect(after.video == 0 and after.audio == 0);
    // Over the row that adds an audio track, both go on new tracks.
    const new = App.plan(t, later, true, true, .{ .at = 100, .new = .audio }).?;
    try std.testing.expect(new.video == 1 and new.audio == 1);
    // Sound alone takes the first audio track where it fits.
    const sound = App.plan(t, clip, false, true, .{ .at = 50 }).?;
    try std.testing.expect(sound.video == null and sound.audio == 0);
    try std.testing.expect(App.plan(t, clip, false, false, .{ .at = 0 }) == null);
}
