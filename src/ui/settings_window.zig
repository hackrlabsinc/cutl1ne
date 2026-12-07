//! The Settings window: appearance, keyboard shortcuts, what new projects and
//! exports start with, panel layouts, the code editor, and About. Changes save
//! as they're made.
const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const s = backend.c;
const Canvas = backend.Canvas;
const app_mod = @import("../app.zig");
const App = app_mod.App;
const settings_mod = @import("../settings.zig");
const keymap = @import("../keymap.zig");
const layout = @import("../layout.zig");
const project = @import("../project/project.zig");
const code_editor = @import("../code_editor.zig");
const about = @import("../about.zig");
const export_panel = @import("export_panel.zig");
const form = @import("form.zig");
const cursors = @import("cursors.zig");
const scrollbars = @import("scrollbars.zig");
const Rect = ui.Rect;
const Action = keymap.Action;

pub const Section = enum {
    appearance,
    shortcuts,
    projects,
    exports,
    layouts,
    editor,
    about,

    pub fn label(self: Section) [:0]const u8 {
        return switch (self) {
            .appearance => "Appearance",
            .shortcuts => "Keyboard shortcuts",
            .projects => "New projects",
            .exports => "Export",
            .layouts => "Layouts",
            .editor => "Code editor",
            .about => "About",
        };
    }

    fn icon(self: Section) ui.Icon {
        return switch (self) {
            .appearance => ui.Icon.lucide.palette,
            .shortcuts => ui.Icon.lucide.keyboard,
            .projects => ui.Icon.lucide.clapperboard,
            .exports => ui.Icon.lucide.upload,
            .layouts => ui.Icon.lucide.layout_dashboard,
            .editor => ui.Icon.lucide.code,
            .about => ui.Icon.lucide.info,
        };
    }
};

/// Every control, in keyboard order within its section. `sections` comes first
/// and `close` last in every section.
pub const Target = enum {
    sections,
    close,
    appearance,
    shortcuts,
    reset_shortcuts,
    size,
    width,
    height,
    frame_rate,
    video,
    audio,
    container,
    quality,
    folder_choose,
    folder_reset,
    layouts,
    layout_apply,
    layout_rename,
    layout_delete,
    layout_name,
    layout_save,
    startup,
    editor,
    editor_reset,
    about,
};

fn targets(section: Section) []const Target {
    return switch (section) {
        .appearance => &.{.appearance},
        .shortcuts => &.{ .shortcuts, .reset_shortcuts },
        .projects => &.{ .size, .width, .height, .frame_rate },
        .exports => &.{ .video, .audio, .container, .quality, .folder_choose, .folder_reset },
        .layouts => &.{ .layouts, .layout_apply, .layout_rename, .layout_delete, .layout_name, .layout_save, .startup },
        .editor => &.{ .editor, .editor_reset },
        .about => &.{.about},
    };
}

const appearance_labels = [_][:0]const u8{ "System", "Dark", "Light" };

/// Frame sizes offered for new projects; any other size shows as Custom.
const sizes = [_]struct { label: [:0]const u8, w: u32, h: u32 }{
    .{ .label = "1080p (1920 × 1080)", .w = 1920, .h = 1080 },
    .{ .label = "4K UHD (3840 × 2160)", .w = 3840, .h = 2160 },
    .{ .label = "DCI 4K (4096 × 2160)", .w = 4096, .h = 2160 },
    .{ .label = "720p (1280 × 720)", .w = 1280, .h = 720 },
    .{ .label = "Vertical (1080 × 1920)", .w = 1080, .h = 1920 },
    .{ .label = "Square (1080 × 1080)", .w = 1080, .h = 1080 },
};
const size_options = blk: {
    var options: [sizes.len + 1]ui.Select.Option = undefined;
    for (sizes, 0..) |size, i| options[i] = .{ .label = size.label };
    options[sizes.len] = .{ .label = "Custom" };
    break :blk options;
};
const frame_rate_options = blk: {
    var options: [settings_mod.frame_rate_labels.len]ui.Select.Option = undefined;
    for (settings_mod.frame_rate_labels, 0..) |rate, i| options[i] = .{ .label = rate ++ " fps" };
    break :blk options;
};
const container_options = blk: {
    const values = std.enums.values(settings_mod.Container);
    var options: [values.len]ui.Select.Option = undefined;
    for (values, 0..) |value, i| options[i] = .{ .label = value.label() };
    break :blk options;
};

/// Actions in the shortcuts list, by group, each group after its heading.
const Row = union(enum) { heading: keymap.Group, action: Action };
const rows = blk: {
    var list: []const Row = &.{};
    for (std.enums.values(keymap.Group)) |group| {
        list = list ++ [_]Row{.{ .heading = group }};
        for (std.enums.values(Action)) |action| {
            if (action.group() == group) list = list ++ [_]Row{.{ .action = action }};
        }
    }
    break :blk list;
};
const row_height = 40;
const layout_row_height = 56;

pub const SettingsWindow = struct {
    open: bool = false,
    section: Section = .appearance,
    focus: Target = .sections,
    appearance: ui.SegmentedControl = .{ .labels = &appearance_labels },
    /// The shortcut the keyboard is on, as an index into `Action`, and which of its two keys.
    action: usize = 0,
    slot: usize = 0,
    /// Waiting for keys to give the chosen shortcut.
    recording: bool = false,
    shortcuts_scroll: i32 = 0,
    /// What the last shortcut change did, such as taking keys from another action.
    note: [160]u8 = undefined,
    note_len: usize = 0,
    size: ui.Select = .{ .name = "Frame size", .options = &size_options, .selected = 0, .active = 0 },
    width: ui.NumberField = ui.NumberField.init("Width", 16, 16384, 1920, 2) catch unreachable,
    height: ui.NumberField = ui.NumberField.init("Height", 16, 16384, 1080, 2) catch unreachable,
    frame_rate: ui.Select = .{ .name = "Frame rate", .options = &frame_rate_options, .selected = 1, .active = 1 },
    video: ui.Select = .{ .name = "Video codec", .options = &export_panel.video_options, .selected = 0, .active = 0 },
    audio: ui.Select = .{ .name = "Audio codec", .options = &export_panel.audio_options, .selected = 0, .active = 0 },
    container: ui.Select = .{ .name = "File type", .options = &container_options, .selected = 0, .active = 0 },
    quality: ui.NumberField = ui.NumberField.init("Quality", 0, 51, 23, 1) catch unreachable,
    /// The layout the keyboard is on: built-in ones, then saved ones.
    layout: usize = 0,
    layouts_scroll: usize = 0,
    layout_name: ui.Input(64) = .{},
    /// Whether the name field renames the chosen layout instead of saving a new one.
    renaming: bool = false,
    startup: ui.Select = .{ .name = "Open with", .options = &.{}, .selected = 0, .active = 0 },
    startup_options: std.ArrayList(ui.Select.Option) = .empty,
    editor: ui.Input(512) = .{},
    about_scroll: i32 = 0,
    /// How tall About's content was when last drawn, which wrapping decides.
    about_height: i32 = 0,
    shortcuts_bar: ui.Scrollbar = .{},
    layouts_bar: ui.Scrollbar = .{},
    about_bar: ui.Scrollbar = .{},
    hover: ?Hit = null,

    pub fn deinit(self: *SettingsWindow) void {
        self.startup_options.deinit(app_mod.allocator);
    }

    /// Whether a text field has the keyboard, so typing goes to it.
    pub fn wantsText(self: *const SettingsWindow) bool {
        return self.open and !self.recording and switch (self.focus) {
            .width, .height, .quality, .layout_name, .editor => true,
            else => false,
        };
    }

    fn select(self: *SettingsWindow, target: Target) ?*ui.Select {
        return switch (target) {
            .size => &self.size,
            .frame_rate => &self.frame_rate,
            .video => &self.video,
            .audio => &self.audio,
            .container => &self.container,
            .startup => &self.startup,
            else => null,
        };
    }

    fn number(self: *SettingsWindow, target: Target) ?*ui.NumberField {
        return switch (target) {
            .width => &self.width,
            .height => &self.height,
            .quality => &self.quality,
            else => null,
        };
    }

    /// The select whose options are open, if any.
    fn openSelect(self: *SettingsWindow) ?Target {
        for ([_]Target{ .size, .frame_rate, .video, .audio, .container, .startup }) |target| {
            if (self.select(target).?.opened) return target;
        }
        return null;
    }

    pub fn advance(self: *SettingsWindow, dt: u64, reduced: bool) bool {
        return self.open and self.appearance.advance(dt, reduced);
    }
};

/// Opens Settings, on `section` when given, with every control showing its setting.
pub fn show(a: *App, section: ?Section) void {
    const w = &a.settings_window;
    a.closeMenu();
    a.export_panel.close();
    w.open = true;
    if (section) |sec| w.section = sec;
    w.focus = .sections;
    w.recording = false;
    w.note_len = 0;
    showBars(w);
    sync(a);
}

/// Sets every control from the settings.
fn sync(a: *App) void {
    const w = &a.settings_window;
    const settings = &a.settings;
    w.appearance.selected = @backingInt(settings.appearance);
    w.width.set(@floatFromInt(settings.width));
    w.height.set(@floatFromInt(settings.height));
    syncSize(w);
    setSelect(&w.frame_rate, settings_mod.frameRateIndex(settings.rate) orelse 1);
    setSelect(&w.video, @backingInt(settings.video));
    setSelect(&w.audio, @backingInt(settings.audio));
    setSelect(&w.container, @backingInt(settings.container));
    w.quality.set(@floatFromInt(settings.quality));
    w.editor = ui.Input(512).init(settings.editor) catch .{};
    w.layout = @min(w.layout, layoutCount(a) - 1);
    syncStartup(a);
}

fn setSelect(select: *ui.Select, i: usize) void {
    select.selected = i;
    select.cancel();
}

/// Shows the size preset matching the width and height, or Custom.
fn syncSize(w: *SettingsWindow) void {
    const width: u32 = @intFromFloat(w.width.range.value);
    const height: u32 = @intFromFloat(w.height.range.value);
    for (sizes, 0..) |size, i| if (size.w == width and size.h == height) return setSelect(&w.size, i);
    setSelect(&w.size, sizes.len);
}

/// Lists "Last used" and every layout for "Open with", choosing the setting's.
fn syncStartup(a: *App) void {
    const w = &a.settings_window;
    w.startup_options.clearRetainingCapacity();
    w.startup_options.append(app_mod.allocator, .{ .label = "The last arrangement" }) catch return;
    for (layout.presets) |p| w.startup_options.append(app_mod.allocator, .{ .label = p.name }) catch return;
    for (a.settings.layouts.items) |l| w.startup_options.append(app_mod.allocator, .{ .label = l.name }) catch return;
    w.startup.options = w.startup_options.items;
    var chosen: usize = 0;
    for (w.startup_options.items[1..], 1..) |option, i| {
        if (std.mem.eql(u8, option.label, a.settings.startup_layout)) chosen = i;
    }
    setSelect(&w.startup, chosen);
}

pub fn close(a: *App) void {
    const w = &a.settings_window;
    commitEditor(a);
    w.open = false;
    w.recording = false;
    if (w.openSelect()) |target| w.select(target).?.cancel();
}

/// Saves the editor command, when it changed.
fn commitEditor(a: *App) void {
    const typed = std.mem.trim(u8, a.settings_window.editor.value(), " ");
    if (std.mem.eql(u8, typed, a.settings.editor)) return;
    a.settings.setText(&a.settings.editor, typed) catch return;
    a.saveSettings();
}

// --- Layouts -----------------------------------------------------------------

fn layoutCount(a: *const App) usize {
    return layout.presets.len + a.settings.layouts.items.len;
}

fn layoutName(a: *const App, i: usize) [:0]const u8 {
    if (i < layout.presets.len) return layout.presets[i].name;
    return a.settings.layouts.items[i - layout.presets.len].name;
}

fn layoutDock(a: *const App, i: usize) []const u8 {
    if (i < layout.presets.len) return layout.presets[i].dock;
    return a.settings.layouts.items[i - layout.presets.len].dock;
}

fn builtIn(i: usize) bool {
    return i < layout.presets.len;
}

fn applyLayout(a: *App, i: usize) void {
    a.dock = layout.dock(layoutDock(a, i));
    a.panelsChanged();
    a.say(false, "Switched to the {s} layout", .{layoutName(a, i)});
}

fn saveLayout(a: *App) void {
    const w = &a.settings_window;
    const name = std.mem.trim(u8, w.layout_name.value(), " ");
    if (name.len == 0) return a.say(true, "Name the layout to save it", .{});
    if (layout.preset(name) != null) return a.say(true, "{s} is a built-in layout; choose another name", .{name});
    if (w.renaming) {
        const i = w.layout - layout.presets.len;
        if (a.settings.layoutIndex(name)) |other| if (other != i) return a.say(true, "There's a layout named {s} already", .{name});
        a.settings.renameLayout(i, name) catch return;
        w.renaming = false;
    } else {
        var buffer: [256]u8 = undefined;
        const dock = a.dock.format(&buffer) catch return;
        a.settings.saveLayout(name, dock) catch return;
        w.layout = layout.presets.len + (a.settings.layoutIndex(name) orelse 0);
        a.say(false, "Saved the current layout as {s}", .{name});
    }
    w.layout_name = .{};
    a.saveSettings();
    syncStartup(a);
}

fn deleteLayout(a: *App) void {
    const w = &a.settings_window;
    if (builtIn(w.layout)) return;
    a.settings.removeLayout(w.layout - layout.presets.len);
    a.saveSettings();
    w.layout = @min(w.layout, layoutCount(a) - 1);
    w.renaming = false;
    syncStartup(a);
}

// --- Geometry ----------------------------------------------------------------

const Geometry = struct {
    panel: Rect,
    close: Rect,
    nav: Rect,
    content: Rect,
};

fn geometry(a: *const App) Geometry {
    const w = @min(900, a.width - 48);
    const h = @min(660, a.height - 48);
    const panel = Rect{ .x = @divTrunc(a.width - w, 2), .y = @divTrunc(a.height - h, 2), .w = w, .h = h };
    const nav = Rect{ .x = panel.x + 12, .y = panel.y + 64, .w = 208, .h = panel.h - 76 };
    const content_x = nav.x + nav.w + 24;
    return .{
        .panel = panel,
        .close = .{ .x = panel.x + panel.w - 52, .y = panel.y + 14, .w = 36, .h = 36 },
        .nav = nav,
        .content = .{ .x = content_x, .y = panel.y + 64, .w = panel.x + panel.w - 28 - content_x, .h = panel.h - 76 },
    };
}

pub fn bounds(a: *const App) Rect {
    return geometry(a).panel;
}

fn sectionRect(g: Geometry, section: Section) Rect {
    return .{ .x = g.nav.x, .y = g.nav.y + @as(i32, @intCast(@backingInt(section))) * 40, .w = g.nav.w, .h = 36 };
}

/// The `i`th row of controls in a section: a label above a control.
fn row(g: Geometry, i: i32) Rect {
    return .{ .x = g.content.x, .y = g.content.y + 48 + 22 + i * 78, .w = g.content.w, .h = 38 };
}

fn half(r: Rect, second: bool) Rect {
    const w = @divTrunc(r.w - 12, 2);
    return .{ .x = if (second) r.x + w + 12 else r.x, .y = r.y, .w = w, .h = r.h };
}

fn shortcutList(g: Geometry) Rect {
    return .{ .x = g.content.x, .y = g.content.y + 48, .w = g.content.w, .h = g.content.h - 48 - 56 };
}

fn layoutList(g: Geometry) Rect {
    const r = g.content;
    return .{ .x = r.x, .y = r.y + 48, .w = r.w, .h = @max(layout_row_height, r.h - 48 - 236) };
}

pub fn rect(a: *const App, target: Target) Rect {
    const g = geometry(a);
    const c = g.content;
    return switch (target) {
        .sections => g.nav,
        .close => g.close,
        .appearance => .{ .x = c.x, .y = row(g, 0).y, .w = @min(360, c.w), .h = 36 },
        .shortcuts => shortcutList(g),
        .reset_shortcuts => .{ .x = c.x, .y = c.y + c.h - 40, .w = 200, .h = 36 },
        .size => .{ .x = c.x, .y = row(g, 0).y, .w = @min(380, c.w), .h = 38 },
        .width => .{ .x = c.x, .y = row(g, 1).y, .w = 180, .h = 38 },
        .height => .{ .x = c.x + 196, .y = row(g, 1).y, .w = 180, .h = 38 },
        .frame_rate => .{ .x = c.x, .y = row(g, 2).y, .w = 180, .h = 38 },
        .video => half(row(g, 0), false),
        .audio => half(row(g, 0), true),
        .container => half(row(g, 1), false),
        .quality => .{ .x = half(row(g, 1), true).x, .y = row(g, 1).y, .w = 180, .h = 38 },
        .folder_choose => .{ .x = c.x + c.w - 96 - 8 - 168, .y = row(g, 2).y, .w = 96, .h = 38 },
        .folder_reset => .{ .x = c.x + c.w - 168, .y = row(g, 2).y, .w = 168, .h = 38 },
        .layouts => layoutList(g),
        .layout_apply, .layout_rename, .layout_delete => blk: {
            const list = layoutList(g);
            const i: i32 = switch (target) {
                .layout_apply => 0,
                .layout_rename => 1,
                else => 2,
            };
            break :blk .{ .x = c.x + i * 104, .y = list.y + list.h + 12, .w = 96, .h = 36 };
        },
        .layout_name => blk: {
            const list = layoutList(g);
            break :blk .{ .x = c.x, .y = list.y + list.h + 92, .w = @min(300, c.w - 112), .h = 38 };
        },
        .layout_save => blk: {
            const name = rect(a, .layout_name);
            break :blk .{ .x = name.x + name.w + 12, .y = name.y, .w = 96, .h = 38 };
        },
        .startup => blk: {
            const name = rect(a, .layout_name);
            break :blk .{ .x = c.x, .y = name.y + 82, .w = @min(300, c.w), .h = 38 };
        },
        .editor => .{ .x = c.x, .y = row(g, 0).y, .w = c.w, .h = 40 },
        .editor_reset => .{ .x = c.x, .y = row(g, 0).y + 96, .w = 160, .h = 36 },
        .about => .{ .x = c.x, .y = c.y + 48, .w = c.w, .h = c.h - 48 },
    };
}

/// The folder field beside its buttons.
fn folderRect(a: *const App) Rect {
    const choose = rect(a, .folder_choose);
    const c = geometry(a).content;
    return .{ .x = c.x, .y = choose.y, .w = choose.x - 12 - c.x, .h = 38 };
}

fn shortcutRowRect(list: Rect, i: usize, scroll: i32) Rect {
    return .{ .x = list.x, .y = list.y + @as(i32, @intCast(i)) * row_height - scroll, .w = list.w, .h = row_height };
}

/// A shortcut's key slot in its row; the reset button sits at the far right.
fn slotRect(r: Rect, slot: usize) Rect {
    const w = 150;
    const right = r.x + r.w - 44;
    return .{ .x = right - (2 - @as(i32, @intCast(slot))) * (w + 8), .y = r.y + 4, .w = w, .h = r.h - 8 };
}

fn resetRect(r: Rect) Rect {
    return .{ .x = r.x + r.w - 36, .y = r.y + 4, .w = 32, .h = r.h - 8 };
}

fn rowOf(action: Action) usize {
    for (rows, 0..) |r, i| switch (r) {
        .action => |a| if (a == action) return i,
        .heading => {},
    };
    return 0;
}

fn layoutRowRect(list: Rect, row_index: usize, scroll: usize) Rect {
    return .{ .x = list.x, .y = list.y + (@as(i32, @intCast(row_index)) - @as(i32, @intCast(scroll))) * layout_row_height, .w = list.w, .h = layout_row_height - 4 };
}

// --- Hits --------------------------------------------------------------------

pub const Hit = union(enum) {
    section: Section,
    target: Target,
    appearance: usize,
    slot: struct { action: Action, slot: usize },
    reset: Action,
    layout: usize,
    step: struct { target: Target, up: bool },
    option: struct { target: Target, index: usize },
    /// Inside the window, on nothing that responds.
    panel,
};

pub fn hit(a: *const App, x: i32, y: i32) ?Hit {
    const w = &a.settings_window;
    const g = geometry(a);
    // An open list of options sits above everything else.
    if (@constCast(w).openSelect()) |target| {
        const sel = @constCast(w).select(target).?;
        if (sel.hit(sel.popup(rect(a, target), a.height - 8), x, y)) |i| return .{ .option = .{ .target = target, .index = i } };
        return null;
    }
    if (!g.panel.contains(x, y)) return null;
    if (g.close.contains(x, y)) return .{ .target = .close };
    for (std.enums.values(Section)) |section| if (sectionRect(g, section).contains(x, y)) return .{ .section = section };
    for (targets(w.section)) |target| {
        const r = rect(a, target);
        if (!r.contains(x, y)) continue;
        switch (target) {
            .appearance => return .{ .appearance = w.appearance.hit(r, x, y) orelse return .panel },
            .width, .height, .quality => {
                for ([_]bool{ false, true }) |up| if (ui.NumberField.stepRect(r, up).contains(x, y)) return .{ .step = .{ .target = target, .up = up } };
            },
            .shortcuts => {
                for (rows, 0..) |entry, i| {
                    const row_rect = shortcutRowRect(r, i, w.shortcuts_scroll);
                    if (!row_rect.contains(x, y)) continue;
                    const action = switch (entry) {
                        .action => |action| action,
                        .heading => return .panel,
                    };
                    for (0..2) |slot| if (slotRect(row_rect, slot).contains(x, y)) return .{ .slot = .{ .action = action, .slot = slot } };
                    if (resetRect(row_rect).contains(x, y) and !a.settings.keymap.isDefault(action)) return .{ .reset = action };
                    return .panel;
                }
                return .panel;
            },
            .layouts => {
                for (0..layoutCount(a)) |i| if (layoutRowRect(r, i, w.layouts_scroll).contains(x, y)) return .{ .layout = i };
                return .panel;
            },
            else => {},
        }
        return .{ .target = target };
    }
    return .panel;
}

/// The pointer's shape at (x, y): a hand over buttons and lists of choices that
/// respond, an I-beam over text fields.
pub fn pointerShape(a: *const App, x: i32, y: i32) cursors.Shape {
    const h = hit(a, x, y) orelse return .default;
    return switch (h) {
        .section, .appearance, .slot, .reset, .step => .pointer,
        .target => |target| switch (target) {
            .width, .height, .quality, .layout_name, .editor => .text,
            .shortcuts, .layouts, .about, .sections => .default,
            else => if (enabled(a, target)) .pointer else .default,
        },
        .layout, .option, .panel => .default,
    };
}

// --- Changes -----------------------------------------------------------------

/// Saves a control's new value to the settings, and applies it now.
fn changed(a: *App, target: Target) void {
    const w = &a.settings_window;
    const settings = &a.settings;
    switch (target) {
        .appearance => {
            settings.appearance = @fromBackingInt(@intCast(w.appearance.selected));
            a.applyAppearance();
        },
        .size => if (w.size.selected < sizes.len) {
            const size = sizes[w.size.selected];
            w.width.set(@floatFromInt(size.w));
            w.height.set(@floatFromInt(size.h));
            settings.width = size.w;
            settings.height = size.h;
        },
        .width, .height => {
            settings.width = @intFromFloat(w.width.range.value);
            settings.height = @intFromFloat(w.height.range.value);
            syncSize(w);
        },
        .frame_rate => settings.rate = settings_mod.frame_rates[w.frame_rate.selected],
        .video => settings.video = @fromBackingInt(@intCast(w.video.selected)),
        .audio => settings.audio = @fromBackingInt(@intCast(w.audio.selected)),
        .container => settings.container = @fromBackingInt(@intCast(w.container.selected)),
        .quality => settings.quality = @intFromFloat(w.quality.range.value),
        .startup => {
            const name = if (w.startup.selected == 0) "" else w.startup.options[w.startup.selected].label;
            settings.setText(&settings.startup_layout, name) catch return;
        },
        else => return,
    }
    a.saveSettings();
}

fn setNote(w: *SettingsWindow, comptime format: []const u8, args: anytype) void {
    const written = std.fmt.bufPrint(&w.note, format, args) catch w.note[0..0];
    w.note_len = written.len;
}

/// Gives the recorded keys to the chosen shortcut.
fn record(a: *App, b: keymap.Binding) void {
    const w = &a.settings_window;
    const action: Action = @fromBackingInt(@intCast(w.action));
    w.recording = false;
    var keys: [48]u8 = undefined;
    switch (a.settings.keymap.bind(action, w.slot, b)) {
        .set => setNote(w, "{s}: {s}", .{ action.label(), b.format(&keys) }),
        .moved => |other| setNote(w, "{s} now uses {s}, which {s} had", .{ action.label(), b.format(&keys), other.label() }),
        .reserved => return setNote(w, "{s} moves around the editor and can't be changed", .{b.format(&keys)}),
    }
    a.saveSettings();
}

fn activate(a: *App, h: Hit) void {
    const w = &a.settings_window;
    switch (h) {
        .section => |section| {
            if (w.section != section) {
                commitEditor(a);
                showBars(w);
            }
            w.section = section;
            w.focus = .sections;
            w.renaming = false;
        },
        .appearance => |i| {
            w.focus = .appearance;
            w.appearance.selected = i;
            changed(a, .appearance);
        },
        .slot => |slot| {
            w.focus = .shortcuts;
            w.action = @backingInt(slot.action);
            w.slot = slot.slot;
            w.recording = true;
            w.note_len = 0;
        },
        .reset => |action| {
            a.settings.keymap.reset(action);
            a.saveSettings();
            setNote(w, "{s} is back to its default keys", .{action.label()});
        },
        .layout => |i| {
            w.focus = .layouts;
            w.layout = i;
            w.renaming = false;
        },
        .step => |step| {
            w.focus = step.target;
            w.number(step.target).?.adjust(step.up);
            changed(a, step.target);
        },
        .option => |option| if (w.select(option.target).?.commit(option.index)) changed(a, option.target),
        .target => |target| {
            if (w.select(target)) |sel| {
                w.focus = target;
                sel.open();
                return;
            }
            if (target == .width or target == .height or target == .quality or target == .layout_name or target == .editor) {
                w.focus = target;
                return;
            }
            press(a, target);
        },
        .panel => {},
    }
}

/// Runs a button.
fn press(a: *App, target: Target) void {
    const w = &a.settings_window;
    w.focus = target;
    switch (target) {
        .close => close(a),
        .reset_shortcuts => {
            a.settings.keymap.resetAll();
            a.saveSettings();
            setNote(w, "Every shortcut is back to its default keys", .{});
        },
        .folder_choose => a.showDialog(.export_folder),
        .folder_reset => {
            a.settings.setText(&a.settings.folder, "") catch return;
            a.saveSettings();
        },
        .layout_apply => applyLayout(a, w.layout),
        .layout_rename => if (!builtIn(w.layout)) {
            w.renaming = true;
            w.layout_name = ui.Input(64).init(layoutName(a, w.layout)) catch .{};
            w.layout_name.selectAll();
            w.focus = .layout_name;
        },
        .layout_delete => deleteLayout(a),
        .layout_save => saveLayout(a),
        .editor_reset => {
            w.editor = .{};
            commitEditor(a);
        },
        else => {},
    }
}

fn enabled(a: *const App, target: Target) bool {
    const w = &a.settings_window;
    return switch (target) {
        .layout_rename, .layout_delete => !builtIn(w.layout),
        .folder_reset => a.settings.folder.len > 0,
        .editor_reset => a.settings.editor.len > 0 or w.editor.value().len > 0,
        else => true,
    };
}

// --- Input -------------------------------------------------------------------

pub fn pressAt(a: *App, x: i32, y: i32) void {
    const w = &a.settings_window;
    const h = hit(a, x, y) orelse {
        // Outside an open list, the list closes; outside the window, the window does.
        if (w.openSelect()) |target| return w.select(target).?.cancel();
        return close(a);
    };
    if (w.openSelect()) |target| if (h != .option) return w.select(target).?.cancel();
    if (w.recording and h != .slot) w.recording = false;
    if (h == .target and !enabled(a, h.target)) return;
    activate(a, h);
}

pub fn motion(a: *App, x: i32, y: i32) bool {
    const now = hit(a, x, y);
    const different = !std.meta.eql(now, a.settings_window.hover);
    a.settings_window.hover = now;
    return different;
}

pub fn wheel(a: *App, x: i32, y: i32, steps: f32) void {
    const w = &a.settings_window;
    showBars(w);
    switch (w.section) {
        .shortcuts => if (rect(a, .shortcuts).contains(x, y)) scrollShortcuts(a, w.shortcuts_scroll - @as(i32, @intFromFloat(steps * 40))),
        .layouts => if (rect(a, .layouts).contains(x, y)) {
            const visible: usize = @intCast(@divTrunc(rect(a, .layouts).h, layout_row_height));
            const most = layoutCount(a) -| visible;
            w.layouts_scroll = if (steps < 0) @min(most, w.layouts_scroll + 1) else w.layouts_scroll -| 1;
        },
        .about => w.about_scroll = std.math.clamp(w.about_scroll - @as(i32, @intFromFloat(steps * 40)), 0, aboutTravel(a)),
        else => {},
    }
}

/// Shows the lists' scrollbars, as their section appears or scrolls.
fn showBars(w: *SettingsWindow) void {
    w.shortcuts_bar.show();
    w.layouts_bar.show();
    w.about_bar.show();
}

pub fn shortcutsHeight() i32 {
    return @intCast(rows.len * row_height);
}

pub fn layoutsHeight(a: *const App) i32 {
    return @intCast(layoutCount(a) * layout_row_height);
}

pub fn layoutsOffset(a: *const App) i32 {
    return @intCast(a.settings_window.layouts_scroll * layout_row_height);
}

/// Scrolls the layouts to the one nearest `pixels` down.
pub fn scrollLayoutsTo(a: *App, pixels: i32) void {
    const visible: usize = @intCast(@divTrunc(rect(a, .layouts).h, layout_row_height));
    const most = layoutCount(a) -| visible;
    a.settings_window.layouts_scroll = @min(most, @as(usize, @intCast(@divTrunc(@max(0, pixels) + layout_row_height / 2, layout_row_height))));
}

fn scrollShortcuts(a: *App, to: i32) void {
    a.settings_window.shortcuts_bar.show();
    const list = rect(a, .shortcuts);
    const most = @max(0, @as(i32, @intCast(rows.len)) * row_height - list.h);
    a.settings_window.shortcuts_scroll = std.math.clamp(to, 0, most);
}

/// Scrolls the chosen shortcut into view.
fn revealShortcut(a: *App) void {
    const w = &a.settings_window;
    const list = rect(a, .shortcuts);
    const top = @as(i32, @intCast(rowOf(@fromBackingInt(@intCast(w.action))))) * row_height;
    // Keep the group heading above the first action in view too.
    if (top - row_height < w.shortcuts_scroll) scrollShortcuts(a, top - row_height);
    if (top + row_height > w.shortcuts_scroll + list.h) scrollShortcuts(a, top + row_height - list.h);
}

fn isModifier(code: s.SDL_Keycode) bool {
    return switch (code) {
        s.SDLK_LCTRL, s.SDLK_RCTRL, s.SDLK_LSHIFT, s.SDLK_RSHIFT, s.SDLK_LALT, s.SDLK_RALT, s.SDLK_LGUI, s.SDLK_RGUI, s.SDLK_MODE => true,
        else => false,
    };
}

/// Moves keyboard focus to the next or previous control, skipping ones that can't be used.
fn traverse(a: *App, backward: bool) void {
    const w = &a.settings_window;
    var order: [12]Target = undefined;
    var n: usize = 0;
    order[n] = .sections;
    n += 1;
    for (targets(w.section)) |target| {
        if (!enabled(a, target)) continue;
        order[n] = target;
        n += 1;
    }
    order[n] = .close;
    n += 1;
    const at = std.mem.indexOfScalar(Target, order[0..n], w.focus) orelse 0;
    w.focus = order[if (backward) (at + n - 1) % n else (at + 1) % n];
}

pub fn key(a: *App, code: s.SDL_Keycode, mods: u16) void {
    const w = &a.settings_window;
    a.keyboard_focus = true;
    if (w.recording) {
        if (isModifier(code)) return;
        if (code == s.SDLK_ESCAPE and mods & (s.SDL_KMOD_CTRL | s.SDL_KMOD_ALT | s.SDL_KMOD_GUI | s.SDL_KMOD_SHIFT) == 0) {
            w.recording = false;
            return setNote(w, "", .{});
        }
        return record(a, keymap.Binding.of(code, mods));
    }
    if (w.openSelect()) |target| {
        if (form.selectKey(w.select(target).?, code) == .changed) changed(a, target);
        if (code != s.SDLK_TAB) return;
    }
    const outcome: form.Outcome = switch (w.focus) {
        .width, .height, .quality => form.numberKey(w.number(w.focus).?, code, mods),
        .size, .frame_rate, .video, .audio, .container, .startup => form.selectKey(w.select(w.focus).?, code),
        .layout_name => form.inputKey(&w.layout_name, code, mods),
        .editor => form.inputKey(&w.editor, code, mods),
        else => .ignored,
    };
    switch (outcome) {
        .changed => return changed(a, w.focus),
        .handled => return,
        .submit => return switch (w.focus) {
            .layout_name => saveLayout(a),
            .editor => commitEditor(a),
            else => {},
        },
        .ignored => {},
    }
    const shift = mods & s.SDL_KMOD_SHIFT != 0;
    switch (code) {
        s.SDLK_ESCAPE => {
            if (w.renaming) {
                w.renaming = false;
                w.layout_name = .{};
            } else close(a);
        },
        s.SDLK_TAB => traverse(a, shift),
        else => focusedKey(a, code, mods),
    }
}

/// Keys for the focused control, after text fields and lists had theirs.
fn focusedKey(a: *App, code: s.SDL_Keycode, mods: u16) void {
    const w = &a.settings_window;
    const sections = std.enums.values(Section);
    switch (w.focus) {
        .sections => switch (code) {
            s.SDLK_UP, s.SDLK_DOWN => {
                const i = @backingInt(w.section);
                activate(a, .{ .section = sections[if (code == s.SDLK_UP) i -| 1 else @min(sections.len - 1, i + 1)] });
            },
            s.SDLK_HOME, s.SDLK_END => activate(a, .{ .section = if (code == s.SDLK_HOME) sections[0] else sections[sections.len - 1] }),
            else => {},
        },
        .appearance => switch (code) {
            s.SDLK_LEFT, s.SDLK_RIGHT => {
                w.appearance.move(code == s.SDLK_RIGHT);
                changed(a, .appearance);
            },
            else => {},
        },
        .shortcuts => {
            const actions = std.enums.values(Action);
            switch (code) {
                s.SDLK_UP, s.SDLK_DOWN => {
                    w.action = if (code == s.SDLK_UP) w.action -| 1 else @min(actions.len - 1, w.action + 1);
                    revealShortcut(a);
                },
                s.SDLK_LEFT, s.SDLK_RIGHT => w.slot = @intFromBool(code == s.SDLK_RIGHT),
                s.SDLK_RETURN, s.SDLK_KP_ENTER, s.SDLK_SPACE => {
                    w.recording = true;
                    w.note_len = 0;
                },
                s.SDLK_DELETE, s.SDLK_BACKSPACE => {
                    a.settings.keymap.clear(actions[w.action], w.slot);
                    a.saveSettings();
                    setNote(w, "{s} has no key {d}", .{ actions[w.action].label(), w.slot + 1 });
                },
                s.SDLK_R => if (mods & (s.SDL_KMOD_CTRL | s.SDL_KMOD_ALT | s.SDL_KMOD_GUI) == 0) activate(a, .{ .reset = actions[w.action] }),
                else => {},
            }
        },
        .layouts => switch (code) {
            s.SDLK_UP, s.SDLK_DOWN => {
                w.layout = if (code == s.SDLK_UP) w.layout -| 1 else @min(layoutCount(a) - 1, w.layout + 1);
                const visible: usize = @intCast(@divTrunc(rect(a, .layouts).h, layout_row_height));
                if (w.layout < w.layouts_scroll) w.layouts_scroll = w.layout;
                if (w.layout >= w.layouts_scroll + visible) w.layouts_scroll = w.layout + 1 - visible;
                w.renaming = false;
            },
            s.SDLK_RETURN, s.SDLK_KP_ENTER => applyLayout(a, w.layout),
            s.SDLK_DELETE => deleteLayout(a),
            else => {},
        },
        .about => switch (code) {
            s.SDLK_UP, s.SDLK_DOWN, s.SDLK_PAGEUP, s.SDLK_PAGEDOWN => {
                const page = rect(a, .about).h - 40;
                const delta: i32 = switch (code) {
                    s.SDLK_UP => -40,
                    s.SDLK_DOWN => 40,
                    s.SDLK_PAGEUP => -page,
                    else => page,
                };
                w.about_scroll = std.math.clamp(w.about_scroll + delta, 0, aboutTravel(a));
                w.about_bar.show();
            },
            else => {},
        },
        else => if (form.activates(code) and enabled(a, w.focus)) press(a, w.focus),
    }
}

pub fn text(a: *App, bytes: []const u8) void {
    const w = &a.settings_window;
    switch (w.focus) {
        .width, .height, .quality => w.number(w.focus).?.insert(bytes),
        .layout_name => w.layout_name.insert(bytes) catch {},
        .editor => w.editor.insert(bytes) catch {},
        else => {},
    }
}

/// Runs a control an assistive technology activated; see `nodeId`.
pub fn act(a: *App, id: usize) void {
    const w = &a.settings_window;
    if (!w.open) return;
    const kind = id / id_block;
    const index = id % id_block;
    switch (kind) {
        id_section => if (index < std.enums.values(Section).len) activate(a, .{ .section = @fromBackingInt(@intCast(index)) }),
        id_target => if (index < std.enums.values(Target).len) {
            const target: Target = @fromBackingInt(@intCast(index));
            if (enabled(a, target)) activate(a, .{ .target = target });
        },
        id_appearance => if (index < appearance_labels.len) activate(a, .{ .appearance = index }),
        id_slot => if (index / 2 < std.enums.values(Action).len) activate(a, .{ .slot = .{ .action = @fromBackingInt(@intCast(index / 2)), .slot = index % 2 } }),
        id_reset => if (index < std.enums.values(Action).len) activate(a, .{ .reset = @fromBackingInt(@intCast(index)) }),
        id_layout => if (index < layoutCount(a)) activate(a, .{ .layout = index }),
        id_option => if (w.openSelect()) |target| activate(a, .{ .option = .{ .target = target, .index = index } }),
        else => {},
    }
}

/// Settings IDs are a kind and an index, `kind * id_block + index`.
pub const id_block = 10_000;
pub const id_section = 0;
pub const id_target = 1;
pub const id_appearance = 2;
pub const id_slot = 3;
pub const id_reset = 4;
pub const id_layout = 5;
pub const id_option = 6;

// --- Drawing -----------------------------------------------------------------

fn heading(c: Canvas, g: Geometry, title: [:0]const u8, t: ui.Theme) void {
    c.typeAt(g.content.x, g.content.y + 2, title, t.ink, 20, false);
}

fn label(c: Canvas, r: Rect, name: [:0]const u8, t: ui.Theme) void {
    c.typeAt(r.x, r.y - 22, name, t.muted, 13, false);
}

fn focused(a: *const App, target: Target) bool {
    return a.keyboard_focus and a.settings_window.focus == target and !a.settings_window.recording;
}

fn hovered(a: *const App, target: Target) f32 {
    const h = a.settings_window.hover orelse return 0;
    return if (h == .target and h.target == target) 1 else 0;
}

fn drawButton(a: *const App, c: Canvas, target: Target, name: [:0]const u8, primary: bool) void {
    const r = rect(a, target);
    if (focused(a, target)) form.focusRing(c, r, 8, a.theme);
    (ui.Button{ .label = name, .secondary = !primary, .disabled = !enabled(a, target) }).draw(c, r, a.theme, false);
}

fn drawSelect(a: *const App, c: Canvas, target: Target, name: [:0]const u8) void {
    const w = &a.settings_window;
    const r = rect(a, target);
    label(c, r, name, a.theme);
    @constCast(w).select(target).?.draw(c, r, a.theme, focused(a, target), hovered(a, target));
}

fn drawNumber(a: *const App, c: Canvas, target: Target, name: [:0]const u8) void {
    const w = &a.settings_window;
    const r = rect(a, target);
    label(c, r, name, a.theme);
    if (w.focus == target) form.focusRing(c, r, 8, a.theme);
    // The − and + buttons show their backgrounds under the pointer.
    var steps: [2]f32 = .{ 0, 0 };
    if (w.hover) |h| if (h == .step and h.step.target == target) {
        steps[@intFromBool(h.step.up)] = 1;
    };
    @constCast(w).number(target).?.drawHovered(c, r, a.theme, w.focus == target, &steps);
}

pub fn draw(a: *const App, c: Canvas) void {
    const w = &a.settings_window;
    if (!w.open) return;
    const t = a.theme;
    const g = geometry(a);
    // The editor dims behind the window.
    var dim = c;
    dim.opacity *= 0.55;
    dim.fill(.{ .x = 0, .y = 0, .w = a.width, .h = a.height }, 0x000000);
    c.shadow(g.panel, 14, 24, 8, t);
    c.rounded(g.panel, 14, t.panel);
    c.typeAt(g.panel.x + 24, g.panel.y + 20, "Settings", t.ink, 17, false);
    if (focused(a, .close)) form.focusRing(c, g.close, 8, t);
    (ui.Button{ .label = "Close", .icon = ui.Icon.lucide.x, .label_hidden = true, .subdued = true }).drawQuiet(c, g.close, t, hovered(a, .close));

    for (std.enums.values(Section)) |section| {
        const r = sectionRect(g, section);
        const chosen = w.section == section;
        const over = if (w.hover) |h| h == .section and h.section == section else false;
        if (chosen) c.rounded(r, 8, t.raised) else if (over) c.rounded(r, 8, ui.blend(t.panel, t.raised, 0.5));
        if (chosen and focused(a, .sections)) c.pill(.{ .x = r.x + 3, .y = r.y + 9, .w = 3, .h = r.h - 18 }, t.ring);
        const ink = if (chosen) t.ink else t.muted;
        c.icon(section.icon(), .{ .x = r.x + 12, .y = r.y + 10, .w = 16, .h = 16 }, ink);
        c.text(r.x + 38, r.y + 8, section.label(), ink);
    }

    // The clip reaches past the controls, so focus rings at the edges stay whole.
    const clipped = c.clipTo(g.content.withFocusRoom());
    defer clipped.unclip(c);
    heading(clipped, g, w.section.label(), t);
    switch (w.section) {
        .appearance => drawAppearance(a, clipped),
        .shortcuts => drawShortcuts(a, clipped, g),
        .projects => {
            drawSelect(a, clipped, .size, "Frame size");
            drawNumber(a, clipped, .width, "Width");
            drawNumber(a, clipped, .height, "Height");
            drawSelect(a, clipped, .frame_rate, "Frame rate");
        },
        .exports => drawExports(a, clipped),
        .layouts => drawLayouts(a, clipped),
        .editor => drawEditor(a, clipped),
        .about => drawAbout(a, clipped),
    }
    // An open list of options goes over everything, unclipped.
    if (@constCast(w).openSelect()) |target| {
        const sel = @constCast(w).select(target).?;
        sel.drawPopup(c, sel.popup(rect(a, target), a.height - 8), t);
    }
}

fn drawAppearance(a: *const App, c: Canvas) void {
    const r = rect(a, .appearance);
    label(c, r, "Theme", a.theme);
    if (focused(a, .appearance)) form.focusRing(c, r, 10, a.theme);
    a.settings_window.appearance.draw(c, r, a.theme);
}

fn drawShortcuts(a: *const App, c: Canvas, g: Geometry) void {
    const w = &a.settings_window;
    const t = a.theme;
    const list = rect(a, .shortcuts);
    const inside = c.clipTo(list);
    for (rows, 0..) |entry, i| {
        const r = shortcutRowRect(list, i, w.shortcuts_scroll);
        if (r.y + r.h < list.y or r.y > list.y + list.h) continue;
        switch (entry) {
            .heading => |group| inside.typeAt(r.x + 4, r.y + 16, group.label(), t.muted, 13, false),
            .action => |action| drawShortcut(a, inside, r, action),
        }
    }
    inside.unclip(c);
    scrollbars.drawBar(a, c, .shortcuts);
    drawButton(a, c, .reset_shortcuts, "Reset all shortcuts", false);
    const note: []const u8 = if (w.recording) "Press the new keys, or Escape to keep the old ones." else w.note[0..w.note_len];
    const reset = rect(a, .reset_shortcuts);
    var buffer: [200]u8 = undefined;
    c.typeAt(reset.x + reset.w + 16, reset.y + 10, ui.fitText(c, note, g.content.x + g.content.w - (reset.x + reset.w + 16), &buffer), t.muted, 13, false);
}

fn drawShortcut(a: *const App, c: Canvas, r: Rect, action: Action) void {
    const w = &a.settings_window;
    const t = a.theme;
    const chosen = w.focus == .shortcuts and w.action == @backingInt(action);
    if (chosen and a.keyboard_focus) c.rounded(r, 8, ui.blend(t.panel, t.raised, 0.6));
    c.text(r.x + 12, r.y + 10, action.label(), t.ink);
    for (a.settings.keymap.slots.get(action), 0..) |binding, slot| {
        const chip = slotRect(r, slot);
        const this = chosen and w.slot == slot;
        const over = if (w.hover) |h| h == .slot and h.slot.action == action and h.slot.slot == slot else false;
        if (this and (w.recording or a.keyboard_focus)) form.focusRing(c, chip, 6, t);
        c.rounded(chip, 6, if (over) ui.blend(t.background, t.raised, 0.6) else t.background);
        if (this and w.recording) {
            c.typeAt(chip.x + 10, chip.y + 8, "Press keys…", t.ink, 13, false);
        } else if (binding) |b| {
            var names: [4][:0]const u8 = undefined;
            var key_buffer: [16]u8 = undefined;
            (ui.Kbd{ .keys = b.caps(&names, &key_buffer), .spoken = "" }).drawInline(c, chip.x + 6, chip.y + @divTrunc(chip.h, 2), t.background, t.ink);
        } else c.typeAt(chip.x + 10, chip.y + 8, "Add", t.muted, 13, false);
    }
    if (!a.settings.keymap.isDefault(action)) {
        const over = if (w.hover) |h| h == .reset and h.reset == action else false;
        (ui.Button{ .label = "Reset", .icon = ui.Icon.lucide.rotate_ccw, .label_hidden = true, .subdued = true }).drawQuiet(c, resetRect(r), t, if (over) 0.8 else 0);
    }
}

fn drawExports(a: *const App, c: Canvas) void {
    const t = a.theme;
    drawSelect(a, c, .video, "Video");
    drawSelect(a, c, .audio, "Sound");
    drawSelect(a, c, .container, "File type");
    drawNumber(a, c, .quality, "Quality");
    const q = rect(a, .quality);
    c.typeAt(q.x + q.w + 12, q.y + 11, "0 is best", t.muted, 12, false);
    const folder = folderRect(a);
    label(c, folder, "Folder", t);
    if (a.settings.folder.len > 0) form.pathBox(c, folder, a.settings.folder, t) else {
        c.rounded(folder, 8, t.background);
        c.text(folder.x + 12, folder.y + 10, "Beside the project file", t.muted);
    }
    drawButton(a, c, .folder_choose, "Choose…", false);
    drawButton(a, c, .folder_reset, "Beside project", false);
    const settings = &a.settings;
    if (!settings.container.fits(settings.video, settings.audio)) {
        c.typeAt(folder.x, folder.y + 52, "This file type can't hold these codecs. Choose MKV, or other codecs.", t.error_ink, 13, false);
    }
}

fn drawLayouts(a: *const App, c: Canvas) void {
    const w = &a.settings_window;
    const t = a.theme;
    const list = rect(a, .layouts);
    const inside = c.clipTo(list);
    for (0..layoutCount(a)) |i| {
        const r = layoutRowRect(list, i, w.layouts_scroll);
        if (r.y + r.h < list.y or r.y > list.y + list.h) continue;
        const chosen = w.layout == i;
        const over = if (w.hover) |h| h == .layout and h.layout == i else false;
        if (chosen) inside.rounded(r, 8, t.raised) else if (over) inside.rounded(r, 8, ui.blend(t.panel, t.raised, 0.5));
        if (chosen and focused(a, .layouts)) inside.pill(.{ .x = r.x + 3, .y = r.y + 12, .w = 3, .h = r.h - 24 }, t.ring);
        drawPreview(inside, .{ .x = r.x + 14, .y = r.y + 8, .w = 60, .h = r.h - 16 }, layoutDock(a, i), t);
        inside.text(r.x + 90, r.y + 7, layoutName(a, i), t.ink);
        const kind: [:0]const u8 = if (builtIn(i)) "Built in" else "Saved";
        inside.typeAt(r.x + 90, r.y + 29, kind, t.muted, 12, false);
    }
    inside.unclip(c);
    scrollbars.drawBar(a, c, .layouts);
    drawButton(a, c, .layout_apply, "Use", true);
    drawButton(a, c, .layout_rename, "Rename", false);
    drawButton(a, c, .layout_delete, "Delete", false);
    const name = rect(a, .layout_name);
    label(c, name, if (w.renaming) "New name" else "Save the current layout as", t);
    if (w.focus == .layout_name) form.focusRing(c, name, 8, t);
    w.layout_name.draw(c, name, t, w.focus == .layout_name);
    drawButton(a, c, .layout_save, if (w.renaming) "Rename" else "Save", false);
    drawSelect(a, c, .startup, "Open cutl1ne with");
}

/// A small picture of a layout: each panel as a rounded block, the viewer brightest.
fn drawPreview(c: Canvas, r: Rect, text_dock: []const u8, t: ui.Theme) void {
    var dock = ui.Dock.parse(text_dock, std.enums.values(layout.Region).len) catch return;
    dock.gap = 2;
    const panels = dock.layout(r);
    for (std.enums.values(layout.Region)) |region| {
        if (!dock.shown(layout.panel(region))) continue;
        const p = panels[layout.panel(region)];
        c.rounded(p, 2, ui.blend(t.background, t.muted, if (region == .viewer) 0.55 else 0.25));
    }
}

fn drawEditor(a: *const App, c: Canvas) void {
    const w = &a.settings_window;
    const t = a.theme;
    const r = rect(a, .editor);
    label(c, r, "Command", t);
    if (w.focus == .editor) form.focusRing(c, r, 8, t);
    w.editor.draw(c, r, t, w.focus == .editor);
    // What an empty command does depends on the system, so say what it'll run.
    var buffer: [300]u8 = undefined;
    const fallback = code_editor.command(null);
    const hint = if (w.editor.value().len == 0)
        std.fmt.bufPrint(&buffer, "Empty, project files open with {s}.", .{code_editor.program(fallback)}) catch ""
    else
        "Terminal editors, such as nvim, open in a terminal.";
    c.typeAt(r.x, r.y + r.h + 10, hint, t.muted, 13, false);
    drawButton(a, c, .editor_reset, "Use the default", false);
}

/// The height of each component's line in About.
const about_line = 24;

/// How far About scrolls: to its last line, with room below it.
fn aboutTravel(a: *const App) i32 {
    return @max(0, a.settings_window.about_height + 16 - rect(a, .about).h);
}

fn drawAbout(a: *const App, c: Canvas) void {
    const w = &a.settings_window;
    const t = a.theme;
    const r = rect(a, .about);
    const inside = c.clipTo(r);
    defer inside.unclip(c);
    var y = r.y - w.about_scroll;
    inside.typeAt(r.x, y, "cutl1ne", t.ink, 26, false);
    var version: [96]u8 = undefined;
    inside.typeAt(r.x, y + 40, std.fmt.bufPrint(&version, "Version {s} · {s}", .{ about.version, about.build_mode }) catch "", t.muted, 13, false);
    y += 76;
    inside.typeAt(r.x, y, "License", t.ink, 15, false);
    y += 26;
    y = paragraph(inside, r.x, y, r.w - 24, about.license, t.muted);
    y += 4;
    y = paragraph(inside, r.x, y, r.w - 24, "The full terms will be in a LICENSE file, which this build doesn't include yet.", t.muted);
    y += 24;
    inside.typeAt(r.x, y, "Built with", t.ink, 15, false);
    y += 28;
    var list = about.Notices{};
    about.notices(&list);
    const version_x = r.x + @divTrunc(r.w * 45, 100);
    const license_x = r.x + @divTrunc(r.w * 62, 100);
    for (list.slice()) |notice| {
        inside.typeAt(r.x, y, notice.name, t.ink, 13, false);
        inside.typeAt(version_x, y, notice.version, t.muted, 13, false);
        var buffer: [128]u8 = undefined;
        inside.typeAt(license_x, y, ui.fitText(c, notice.license, @divTrunc((r.x + r.w - license_x) * 14, 13), &buffer), t.muted, 13, false);
        y += about_line;
    }
    // Wrapping sets the height, so scrolling learns it here. A narrower
    // window wraps more, and a wider one may leave the view past the end.
    const window = @constCast(w);
    window.about_height = y + w.about_scroll - r.y;
    window.about_scroll = @min(w.about_scroll, aboutTravel(a));
    scrollbars.drawBar(a, c, .about);
}

/// Draws `text` wrapped to `width` at 13 px, returning the y below it.
fn paragraph(c: Canvas, x: i32, top: i32, width: i32, words_text: []const u8, ink: u24) i32 {
    var y = top;
    var line_start: usize = 0;
    var last_space: ?usize = null;
    var i: usize = 0;
    var buffer: [512]u8 = undefined;
    while (i <= words_text.len) : (i += 1) {
        const at_end = i == words_text.len;
        if (!at_end and words_text[i] != ' ') continue;
        const candidate = words_text[line_start..i];
        // Text measures at 14 px, and this is drawn at 13.
        if (@divTrunc(c.measure(candidate) * 13, 14) > width and last_space != null) {
            const line = words_text[line_start..last_space.?];
            c.typeAt(x, y, std.fmt.bufPrint(&buffer, "{s}", .{line}) catch "", ink, 13, false);
            y += 20;
            line_start = last_space.? + 1;
        }
        last_space = i;
        if (at_end) {
            c.typeAt(x, y, std.fmt.bufPrint(&buffer, "{s}", .{words_text[line_start..]}) catch "", ink, 13, false);
            y += 20;
        }
    }
    return y;
}
