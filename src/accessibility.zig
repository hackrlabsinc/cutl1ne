//! Mirrors the editor on the Linux accessibility bus. The tree is rebuilt when
//! its shape changes, such as a clip being added, and updated in place otherwise.
const std = @import("std");
const ui = @import("chezui");
const access = @import("chezui-atspi");
const s = @import("chezui-sdl").c;
const layout = @import("layout.zig");
const windows = @import("windows.zig");
const model = @import("timeline/model.zig");
const media = @import("media/library.zig");
const tv = @import("ui/timeline_view.zig");
const draw = @import("draw.zig");
const app_mod = @import("app.zig");
const settings_window = @import("ui/settings_window.zig");
const keymap = @import("keymap.zig");
const about = @import("about.zig");
const lut_panel = @import("ui/lut_panel.zig");
const lut_ids = ids.lut_ids;
const project = @import("project/project.zig");
const App = app_mod.App;
const Region = layout.Region;

/// Action IDs: single controls have small fixed IDs, and each list of items
/// has its own group in the top byte, with the item's index below it.
pub const ids = struct {
    pub const code = 20;
    pub const export_project = 21;
    pub const play = 22;
    pub const playhead = 23;
    pub const add_video = 24;
    pub const add_audio = 25;
    pub const new_project = 26;
    pub const open_project = 27;
    pub const settings = 34;
    pub const play_backward = 30;
    pub const jump_back = 31;
    pub const jump_forward = 32;
    pub const speed_menu = 33;
    pub const panels = 35;
    pub const add_media = 36;
    /// Within the `lut` group.
    pub const lut_ids = struct {
        pub const input = 0;
        pub const sliders = 1;
        pub const wheels = 6;
        pub const channels = 15;
        pub const curve = 19;
        pub const name = 20;
        pub const save = 21;
        pub const export_lut = 22;
        pub const reset = 23;
    };
    pub const input_menu = 39;
    pub const lut_menu = 40;
    pub const text_field = 37;
    pub const text_size = 38;

    pub const Group = enum(u8) {
        control = 0,
        panel,
        /// The Inspector's speed choices.
        speed,
        /// The open menu's items.
        menu_item,
        /// The selected clip's property sliders.
        property,
        recent,
        media_item,
        /// Every clip, numbered across the tracks in order.
        clip,
        /// The Export panel's controls; see `export_panel`.
        export_panel,
        /// Settings controls; see `settings_window.act`.
        settings,
        /// Each panel's Hide button, numbered as `Region` orders panels.
        hide_panel,
        /// Each panel's button that moves it to a window of its own, or back.
        panel_window,
        /// A text clip's colors; see `app.text_colors`.
        text_color,
        /// The color wheels: for each, its hue, amount, and master; see `setWheelPart`.
        wheel,
        /// The LUT creator's controls; see `lut_ids`.
        lut,
    };

    /// Export panel controls. Each export has two IDs from `job`, and each
    /// option of the open codec list one from `video_option` or `audio_option`.
    pub const export_panel_ids = struct {
        pub const change_path = 0;
        pub const video = 1;
        pub const audio = 2;
        pub const quality = 3;
        pub const start = 4;
        pub const cancel_all = 5;
        pub const clear = 6;
        pub const job = 100;
        pub const video_option = 1_000_000;
        pub const audio_option = 2_000_000;
    };

    const index_bits = 24;

    pub fn of(group_: Group, index_: usize) c_uint {
        const low: c_uint = @truncate(index_);
        return @as(c_uint, @backingInt(group_)) << index_bits | (low & ((1 << index_bits) - 1));
    }

    pub fn group(id: c_uint) ?Group {
        return std.enums.fromInt(Group, id >> index_bits);
    }

    pub fn index(id: c_uint) usize {
        return id & ((1 << index_bits) - 1);
    }

    /// The ID of clip `ci` on track `ti`.
    pub fn clip(timeline: model.Timeline, ti: usize, ci: usize) c_uint {
        var n = ci;
        for (timeline.tracks.items[0..ti]) |track| n += track.clips.items.len;
        return of(.clip, n);
    }

    /// The track and clip a clip ID names, if it's still there.
    pub fn clipOf(timeline: model.Timeline, id: c_uint) ?struct { track: usize, clip: usize } {
        var n = index(id);
        for (timeline.tracks.items, 0..) |track, ti| {
            if (n < track.clips.items.len) return .{ .track = ti, .clip = n };
            n -= track.clips.items.len;
        }
        return null;
    }
};

test "IDs keep groups apart however many items there are" {
    try std.testing.expectEqual(ids.Group.recent, ids.group(ids.of(.recent, 70)).?);
    try std.testing.expectEqual(ids.Group.property, ids.group(ids.of(.property, 0)).?);
    try std.testing.expectEqual(@as(usize, 123_456), ids.index(ids.of(.media_item, 123_456)));
    try std.testing.expectEqual(ids.Group.control, ids.group(ids.play).?);
    const a = std.testing.allocator;
    var timeline = model.Timeline{};
    defer timeline.deinit(a);
    for (0..3) |_| {
        var track = model.Track{ .kind = .video };
        for (0..150) |i| try track.clips.append(a, .{ .media = 0, .at = @intCast(i * 10), .from = 0, .to = 10 });
        try timeline.tracks.append(a, track);
    }
    const found = ids.clipOf(timeline, ids.clip(timeline, 2, 120)).?;
    try std.testing.expect(found.track == 2 and found.clip == 120);
    try std.testing.expect(ids.clip(timeline, 0, 149) != ids.clip(timeline, 1, 49));
    try std.testing.expect(ids.clipOf(timeline, ids.of(.clip, 450)) == null);
}

/// Accessibility actions queued for the UI thread.
pub var pending: std.ArrayList(c_uint) = .empty;
/// A value an assistive technology set, for the UI thread: the playhead, or a property slider.
pub var pending_value: ?struct { id: c_uint, value: f64 } = null;

pub const Accessibility = struct {
    tree: access.Tree,
    nodes: std.ArrayList(*access.Node) = .empty,
    signature: u64 = 0,
    built: bool = false,
    /// Nodes attached to the window; removing them removes their subtrees.
    top: std.ArrayList(*access.Node) = .empty,
    /// The windows of panels in windows of their own.
    windows: std.EnumArray(Region, ?*access.Node) = .initFill(null),

    pub fn init(app: *App) Accessibility {
        access.chez_value_handler(setValue);
        return .{ .tree = access.Tree.init("cutl1ne", "cutl1ne", activate, app) };
    }

    fn shape(app: *const App) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&@as(u8, @intFromBool(app.doc != null))));
        // The Settings window's section, open list, and layouts change its controls.
        const sw = &app.settings_window;
        const settings_shape = [_]u8{ @intFromBool(sw.open), @backingInt(sw.section), @intFromBool(@constCast(sw).size.opened or sw.frame_rate.opened or sw.video.opened or sw.audio.opened or sw.container.opened or sw.startup.opened) };
        h.update(&settings_shape);
        h.update(std.mem.asBytes(&app.settings.layouts.items.len));
        // The Export panel, its open lists, and its exports change what's shown.
        const panel = &app.export_panel;
        const panel_shape = [_]u8{ @intFromBool(panel.open), @intFromBool(panel.video.opened), @intFromBool(panel.audio.opened), @intFromBool(app.exports.running() > 0) };
        h.update(&panel_shape);
        h.update(std.mem.asBytes(&app.exports.jobs.items.len));
        for (app.exports.jobs.items) |job| h.update(std.mem.asBytes(&job.state));
        h.update(std.mem.asBytes(&@as(u8, @intFromBool(app.statusText() != null))));
        h.update(std.mem.asBytes(&app.recent.paths.items.len));
        h.update(std.mem.asBytes(&@as(u8, @intFromBool(app.menuOpen()))));
        for (std.enums.values(Region)) |region| {
            const state: u8 = @as(u8, @intFromBool(app.shown(region))) | @as(u8, @intFromBool(app.windows.has(region))) << 1;
            h.update(std.mem.asBytes(&state));
        }
        // A menu shows in the window it opened in.
        if (app.menu.anchor) |anchor| h.update(std.mem.asBytes(&windows.index(windows.placeOf(anchor.x))));
        if (app.currentProject()) |p| h.update(std.mem.asBytes(&p.media.len));
        if (app.timeline()) |t| for (t.tracks.items) |track| h.update(std.mem.asBytes(&track.clips.items.len));
        var info = draw.Inspector{};
        info.fill(app);
        h.update(std.mem.asBytes(&info.mode));
        h.update(std.mem.asBytes(&@as(u8, @intFromBool(app.selectedText() != null))));
        h.update(std.mem.asBytes(&@as(u8, @intFromBool(draw.showsColor(app)))));
        h.update(std.mem.asBytes(&info.count));
        // A selected clip has a slider per property, which depends on its kind.
        const kind: u8 = if (app.selectedClipKind()) |k| @as(u8, @backingInt(k)) + 1 else 0;
        h.update(std.mem.asBytes(&kind));
        return h.final();
    }

    const Builder = struct {
        acc: *Accessibility,
        rebuild: bool,
        index: usize = 0,

        fn node(b: *Builder, parent: *access.Node, info: ui.AccessibleNode, id: c_uint) *access.Node {
            if (b.rebuild) {
                const n = access.add(parent, info, id);
                b.acc.nodes.append(std.heap.c_allocator, n) catch {};
                b.index += 1;
                return n;
            }
            const n = b.acc.nodes.items[b.index];
            b.index += 1;
            access.update(n, info);
            return n;
        }
    };

    pub fn sync(self: *Accessibility, app: *const App, focused: bool) void {
        if (!self.tree.available) return;
        const signature = shape(app);
        const rebuild = !self.built or signature != self.signature;
        if (rebuild) {
            // Removing top-level nodes removes their subtrees.
            for (self.top.items) |n| access.remove(self.tree.window, n);
            self.top.clearRetainingCapacity();
            for (std.enums.values(Region)) |region| {
                if (self.windows.get(region)) |node| self.tree.removeWindow(node);
                self.windows.set(region, if (app.windows.has(region)) self.tree.addWindow(region.title()) else null);
            }
            self.nodes.clearRetainingCapacity();
            self.signature = signature;
            self.built = true;
        }
        var b = Builder{ .acc = self, .rebuild = rebuild };
        const w = self.tree.window;
        const kb = focused;
        self.settingsNodes(&b, w, app, kb);
        if (app.doc == null) {
            self.topNode(&b, w, .{ .name = "Settings", .role = .button, .disabled = false, .focused = false }, ids.settings);
            for (draw.welcome_buttons, 0..) |button, i| self.topNode(&b, w, .{ .name = button.label, .role = .button, .disabled = false, .focused = kb and app.welcome_focus == i }, if (i == 0) ids.new_project else ids.open_project);
            if (app.statusText()) |text| self.status(&b, w, text);
            if (app.recent.paths.items.len > 0) {
                const list = b.node(w, app.recent_list.node(), 0);
                if (rebuild) self.top.append(std.heap.c_allocator, list) catch {};
                for (app.recent.paths.items, 0..) |path, i| {
                    const n = b.node(list, app.recent_list.child(i, sentinel(std.fs.path.stem(path)), kb and app.welcome_focus == 2), ids.of(.recent, i));
                    access.chez_description(n, path);
                }
            }
            return;
        }
        self.topNode(&b, w, .{ .name = "Panels", .role = .button, .disabled = false, .focused = false }, ids.panels);
        self.topNode(&b, w, .{ .name = "Settings", .role = .button, .disabled = false, .focused = false }, ids.settings);
        self.topNode(&b, w, .{ .name = "Edit as code", .role = .button, .disabled = false, .focused = false }, ids.code);
        self.exportNodes(&b, w, app);
        if (app.statusText()) |text| self.status(&b, w, text);
        const p = app.currentProject() orelse return;
        const timeline = app.timeline() orelse return;
        // Hidden panels, and what's in them, are left out.
        var panels: [std.enums.values(Region).len]?*access.Node = @splat(null);
        for (std.enums.values(Region), 0..) |region, i| {
            if (!app.shown(region)) continue;
            // Panels report focus only when no child holds it.
            const owns = switch (region) {
                .media => p.media.len == 0,
                .viewer => true,
                .inspector => app.selection.track == null or app.selection.clip != null,
                .timeline => app.selection.track == null,
                .lut => true,
            };
            // A panel in its own window is that window's.
            const own = self.windows.get(region);
            const panel = b.node(own orelse w, .{ .name = region.title(), .role = .tab_panel, .disabled = false, .focused = kb and app.focus == region and owns }, ids.of(.panel, i));
            if (rebuild and own == null) self.top.append(std.heap.c_allocator, panel) catch {};
            var hide: [32]u8 = undefined;
            const last = app.dock.count() < 2;
            if (own == null) _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&hide, "Hide {s}", .{region.title()}, 0) catch "Hide", .role = .button, .disabled = last, .focused = false }, ids.of(.hide_panel, i));
            var move: [48]u8 = undefined;
            const move_name = if (own != null) "Return to main window" else "Open in new window";
            _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&move, "{s}", .{move_name}, 0) catch move_name, .role = .button, .disabled = own == null and last, .focused = false }, ids.of(.panel_window, i));
            panels[i] = panel;
        }
        if (panels[0]) |panel| mediaNodes(&b, panel, app, p, kb);
        if (panels[1]) |panel| viewerNodes(&b, panel, app, kb);
        if (panels[2]) |panel| inspectorNodes(&b, panel, app, kb);
        if (panels[3]) |panel| timelineNodes(&b, panel, app, p, timeline, kb);
        if (panels[4]) |panel| lutNodes(&b, panel, app, kb);
        if (app.menuOpen()) {
            const in = if (windows.placeOf(app.menu.anchor.?.x)) |region| self.windows.get(region) orelse w else w;
            const menu = b.node(in, .{ .name = app.menuName(), .role = .menu, .disabled = false, .focused = false }, 0);
            if (rebuild and in == w) self.top.append(std.heap.c_allocator, menu) catch {};
            for (0..app.menu.labels.len) |i| {
                _ = b.node(menu, app.menu.node(i, true), ids.of(.menu_item, i));
            }
        }
    }

    /// The LUT creator's controls; see `lut_panel`. Each has an ID from the
    /// `lut` group: the input menu, then sliders, wheels, channels, the curve,
    /// the name, and the buttons.
    fn lutNodes(b: *Builder, panel: *access.Node, app: *const App, kb: bool) void {
        const creator = &app.lut_creator;
        const focused = kb and app.focus == .lut;
        var input_name: [64]u8 = undefined;
        _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&input_name, "Input, {s}", .{creator.input.label()}, 0) catch "Input", .role = .button, .disabled = false, .focused = false }, ids.of(.lut, lut_ids.input));
        for (creator.sliders, 0..) |slider, i| _ = b.node(panel, slider.node(false), ids.of(.lut, lut_ids.sliders + i));
        const names = [3][3][:0]const u8{
            .{ "Lift hue", "Lift amount", "Lift master" },
            .{ "Gamma hue", "Gamma amount", "Gamma master" },
            .{ "Gain hue", "Gain amount", "Gain master" },
        };
        for (creator.wheels, creator.masters, names, 0..) |wheel, master, name, i| {
            _ = b.node(panel, wheel.hueNode(name[0]), ids.of(.lut, lut_ids.wheels + i * 3));
            _ = b.node(panel, wheel.amountNode(name[1]), ids.of(.lut, lut_ids.wheels + i * 3 + 1));
            var node = master.node(false);
            node.name = name[2];
            _ = b.node(panel, node, ids.of(.lut, lut_ids.wheels + i * 3 + 2));
        }
        for (lut_panel.channel_labels, 0..) |label, i| {
            var name: [32]u8 = undefined;
            _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&name, "{s} curve", .{label}, 0) catch label, .role = .radio, .disabled = false, .pressed = creator.channel == i, .focused = false }, ids.of(.lut, lut_ids.channels + i));
        }
        _ = b.node(panel, creator.editor.node(creator.shownCurve().*, false), ids.of(.lut, lut_ids.curve));
        const name = b.node(panel, .{ .name = "Name", .role = .entry, .disabled = false, .focused = focused and creator.naming }, ids.of(.lut, lut_ids.name));
        access.editor(name, &creator.name, false);
        _ = b.node(panel, .{ .name = "Save", .role = .button, .disabled = app.doc == null, .focused = false }, ids.of(.lut, lut_ids.save));
        _ = b.node(panel, .{ .name = "Export…", .role = .button, .disabled = false, .focused = false }, ids.of(.lut, lut_ids.export_lut));
        _ = b.node(panel, .{ .name = "Reset", .role = .button, .disabled = false, .focused = false }, ids.of(.lut, lut_ids.reset));
    }

    fn mediaNodes(b: *Builder, panel: *access.Node, app: *const App, p: *const project.Project, kb: bool) void {
        _ = b.node(panel, .{ .name = "Add to Media", .role = .button, .disabled = false, .focused = false }, ids.add_media);
        const bin = b.node(panel, app.bin.node(), 0);
        for (p.media, 0..) |m, i| {
            const n = b.node(bin, app.bin.child(i, sentinel(m.label()), kb and app.focus == .media), ids.of(.media_item, i));
            var d: [96]u8 = undefined;
            access.chez_description(n, describeMedia(app, m.path, &d));
        }
    }

    fn viewerNodes(b: *Builder, panel: *access.Node, app: *const App, kb: bool) void {
        const forward = app.engine.playing and app.engine.direction > 0;
        const backward = app.engine.playing and app.engine.direction < 0;
        var jump_back: [48]u8 = undefined;
        var jump_forward: [48]u8 = undefined;
        var speed_name: [32]u8 = undefined;
        const jump = app_mod.jumps[app.jump].label;
        _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&jump_back, "Jump back {s}", .{jump}, 0) catch "Jump back", .role = .button, .disabled = false, .focused = false }, ids.jump_back);
        _ = b.node(panel, .{ .name = "Play backwards", .role = .toggle_button, .disabled = false, .focused = false, .pressed = backward }, ids.play_backward);
        _ = b.node(panel, .{ .name = "Play", .role = .toggle_button, .disabled = false, .focused = false, .pressed = forward }, ids.play);
        _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&jump_forward, "Jump forward {s}", .{jump}, 0) catch "Jump forward", .role = .button, .disabled = false, .focused = false }, ids.jump_forward);
        _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&speed_name, "Playback speed, {s}", .{app_mod.speed_labels[app.transport_speed]}, 0) catch "Playback speed", .role = .button, .disabled = false, .focused = false }, ids.speed_menu);
        const duration: f64 = @floatFromInt(@max(app.duration(), 1));
        _ = b.node(panel, .{ .name = "Playhead", .role = .slider, .disabled = false, .focused = kb and app.focus == .viewer, .range = .{ .min = 0, .max = duration, .value = @floatFromInt(app.playhead) }, .increment = 1 }, ids.playhead);
    }

    fn inspectorNodes(b: *Builder, panel: *access.Node, app: *const App, kb: bool) void {
        var info = draw.Inspector{};
        info.fill(app);
        if (info.mode != .empty) {
            const title = b.node(panel, .{ .name = sentinel(info.title), .role = .label, .disabled = false, .focused = false }, 0);
            if (info.subtitle.len > 0) access.chez_description(title, sentinel(info.subtitle)) else access.chez_description(title, "");
        }
        for (info.entries[0..info.count]) |entry| {
            var name: [160]u8 = undefined;
            _ = b.node(panel, .{ .name = ui.PropertyList.entryName(entry, &name), .role = .label, .disabled = false, .focused = false }, 0);
        }
        // A text clip's words, size, and colors.
        if (info.mode == .clip) if (app.selectedText()) |selected| {
            const editing = kb and app.focus == .inspector;
            const words = b.node(panel, .{ .name = "Text", .role = .entry, .disabled = false, .focused = editing and app.text_focus == .field }, ids.text_field);
            access.editor(words, &app.text_field, true);
            _ = b.node(panel, app.text_size.node(editing and app.text_focus == .size), ids.text_size);
            for (app_mod.text_colors, 0..) |color, i| {
                _ = b.node(panel, .{ .name = color.name, .role = .radio, .disabled = false, .pressed = color.rgb == selected.text.color, .focused = false }, ids.of(.text_color, i));
            }
        };
        // The selected clip's color: its menus, then each wheel's hue, amount, and master.
        if (draw.showsColor(app)) if (app.selectedClip()) |clip| {
            var input_name: [64]u8 = undefined;
            _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&input_name, "Input, {s}", .{clip.input.label()}, 0) catch "Input", .role = .button, .disabled = false, .focused = false }, ids.input_menu);
            var lut_name: [96]u8 = undefined;
            const p = app.currentProject().?;
            const lut = if (clip.lut) |l| (if (l < p.luts.len) p.luts[l].name else "None") else "None";
            _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&lut_name, "LUT, {s}", .{lut}, 0) catch "LUT", .role = .button, .disabled = false, .focused = false }, ids.lut_menu);
            const names = [3][3][:0]const u8{
                .{ "Lift hue", "Lift amount", "Lift master" },
                .{ "Gamma hue", "Gamma amount", "Gamma master" },
                .{ "Gain hue", "Gain amount", "Gain master" },
            };
            for (app.wheels, app.masters, names, 0..) |wheel, master, name, i| {
                _ = b.node(panel, wheel.hueNode(name[0]), ids.of(.wheel, i * 3));
                _ = b.node(panel, wheel.amountNode(name[1]), ids.of(.wheel, i * 3 + 1));
                _ = b.node(panel, .{ .name = name[2], .role = .slider, .disabled = false, .focused = false, .range = .{ .min = -100, .max = 100, .value = @round(master.range.value * 100) }, .increment = 5 }, ids.of(.wheel, i * 3 + 2));
            }
        };
        // The selected clip's properties, as people read them: Volume 0 to 200%, Position X in pixels, Rotation in degrees.
        if (info.mode == .clip) if (app.selectedClipKind()) |kind| for (model.Property.of(kind), 0..) |property, i| {
            const range = property.range();
            const value = app.inspectedValue(property) orelse continue;
            const size = app.frameSize();
            const slider = ui.AccessibleNode{
                .name = property.label(),
                .role = .slider,
                .disabled = false,
                .focused = kb and app.focus == .inspector and app.inspector_property == i,
                .range = .{ .min = property.display(range[0], size), .max = property.display(range[1], size), .value = @round(property.display(value, size)) },
                .increment = property.display(property.step(false, size), size),
            };
            _ = b.node(panel, slider, ids.of(.property, i));
        };
        if (draw.showsSpeed(app)) for (app_mod.speeds, 0..) |speed, i| {
            var label: [16]u8 = undefined;
            const active = @abs(info.speed - speed) < 1e-6;
            _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&label, "{d}× speed", .{speed}, 0) catch "speed", .role = .radio, .disabled = !active and !app.speedFits(speed), .pressed = active, .focused = kb and app.focus == .inspector and active }, ids.of(.speed, i));
        };
    }

    fn timelineNodes(b: *Builder, panel: *access.Node, app: *const App, p: *const project.Project, timeline: *const model.Timeline, kb: bool) void {
        _ = b.node(panel, .{ .name = "Add video track", .role = .button, .disabled = false, .focused = false }, ids.add_video);
        _ = b.node(panel, .{ .name = "Add audio track", .role = .button, .disabled = false, .focused = false }, ids.add_audio);
        var order = tv.View.order(timeline.*);
        while (order.next()) |ti| {
            const track = timeline.tracks.items[ti];
            var label: [8]u8 = undefined;
            const selected_track = app.selection.track == ti and app.selection.clip == null;
            const group = b.node(panel, .{ .name = tv.trackLabel(&label, timeline.*, ti), .role = .list_box, .disabled = false, .focused = kb and app.focus == .timeline and selected_track }, 0);
            var d: [64]u8 = undefined;
            access.chez_description(group, std.fmt.bufPrintSentinel(&d, "{s} track, {d} clips", .{ if (track.kind == .video) "Video" else "Audio", track.clips.items.len }, 0) catch "");
            for (track.clips.items, 0..) |clip, ci| {
                const lead = app.selection.track == ti and app.selection.clip == ci;
                const chosen = app.selection.has(.{ .track = ti, .clip = ci });
                const n = b.node(group, .{ .name = sentinel(p.media[clip.media].label()), .role = .option, .disabled = false, .selected = chosen, .focused = kb and app.focus == .timeline and lead }, ids.clip(timeline.*, ti, ci));
                var at: [16]u8 = undefined;
                var len: [16]u8 = undefined;
                var cd: [80]u8 = undefined;
                access.chez_description(n, std.fmt.bufPrintSentinel(&cd, "Starts {s}, length {s}{s}", .{ model.formatTime(&at, clip.at, p.rate), model.formatTime(&len, clip.length(), p.rate), if (clip.link != null) ", linked" else "" }, 0) catch "");
            }
        }
    }

    /// The Settings window, when it's open: its sections as tabs, and the
    /// chosen section's controls.
    fn settingsNodes(self: *Accessibility, b: *Builder, w: *access.Node, app: *const App, kb: bool) void {
        const sw = &app.settings_window;
        if (!sw.open) return;
        const S = settings_window;
        const id = struct {
            fn of(kind: usize, index: usize) c_uint {
                return ids.of(.settings, kind * S.id_block + index);
            }
            fn target(t: S.Target) c_uint {
                return of(S.id_target, @backingInt(t));
            }
        };
        const has = struct {
            fn focus(window: *const S.SettingsWindow, keyboard: bool, t: S.Target) bool {
                return keyboard and window.focus == t and !window.recording;
            }
        };
        const dialog = b.node(w, .{ .name = "Settings", .role = .dialog, .disabled = false, .focused = false }, 0);
        if (b.rebuild) self.top.append(std.heap.c_allocator, dialog) catch {};
        const tabs = b.node(dialog, .{ .name = "Sections", .role = .tab_list, .disabled = false, .focused = false }, 0);
        for (std.enums.values(S.Section)) |section| {
            const chosen = sw.section == section;
            _ = b.node(tabs, .{ .name = section.label(), .role = .tab, .selected = chosen, .disabled = false, .focused = chosen and has.focus(sw, kb, .sections) }, id.of(S.id_section, @backingInt(section)));
        }
        _ = b.node(dialog, .{ .name = "Close", .role = .button, .disabled = false, .focused = has.focus(sw, kb, .close) }, id.target(.close));
        const panel = b.node(dialog, .{ .name = sw.section.label(), .role = .tab_panel, .disabled = false, .focused = false }, 0);
        const window = @constCast(sw);
        switch (sw.section) {
            .appearance => {
                const group = b.node(panel, .{ .name = "Theme", .role = .group, .disabled = false, .focused = false }, 0);
                for (0..sw.appearance.labels.len) |i| _ = b.node(group, sw.appearance.child(i, has.focus(sw, kb, .appearance)), id.of(S.id_appearance, i));
            },
            .shortcuts => {
                for (std.enums.values(keymap.Action)) |action| {
                    const group = b.node(panel, .{ .name = action.label(), .role = .group, .disabled = false, .focused = false }, 0);
                    for (app.settings.keymap.slots.get(action), 0..) |slot, i| {
                        var name: [96]u8 = undefined;
                        var keys: [48]u8 = undefined;
                        const recording = sw.recording and sw.action == @backingInt(action) and sw.slot == i;
                        const shown = if (recording) "press the new keys" else if (slot) |binding| binding.format(&keys) else "none";
                        const chosen = sw.focus == .shortcuts and sw.action == @backingInt(action) and sw.slot == i;
                        _ = b.node(group, .{ .name = std.fmt.bufPrintSentinel(&name, "Key {d}: {s}", .{ i + 1, shown }, 0) catch "", .role = .button, .disabled = false, .focused = kb and chosen }, id.of(S.id_slot, @as(usize, @backingInt(action)) * 2 + i));
                    }
                    _ = b.node(group, .{ .name = "Reset", .role = .button, .disabled = app.settings.keymap.isDefault(action), .focused = false }, id.of(S.id_reset, @backingInt(action)));
                }
                _ = b.node(panel, .{ .name = "Reset all shortcuts", .role = .button, .disabled = false, .focused = has.focus(sw, kb, .reset_shortcuts) }, id.target(.reset_shortcuts));
            },
            .projects => {
                self.selectNodes(b, panel, &window.size, has.focus(sw, kb, .size), id.target(.size), id.of(S.id_option, 0));
                _ = b.node(panel, sw.width.node(sw.focus == .width), id.target(.width));
                _ = b.node(panel, sw.height.node(sw.focus == .height), id.target(.height));
                self.selectNodes(b, panel, &window.frame_rate, has.focus(sw, kb, .frame_rate), id.target(.frame_rate), id.of(S.id_option, 0));
            },
            .exports => {
                self.selectNodes(b, panel, &window.video, has.focus(sw, kb, .video), id.target(.video), id.of(S.id_option, 0));
                self.selectNodes(b, panel, &window.audio, has.focus(sw, kb, .audio), id.target(.audio), id.of(S.id_option, 0));
                self.selectNodes(b, panel, &window.container, has.focus(sw, kb, .container), id.target(.container), id.of(S.id_option, 0));
                _ = b.node(panel, sw.quality.node(sw.focus == .quality), id.target(.quality));
                var folder: [300]u8 = undefined;
                const where = if (app.settings.folder.len > 0) app.settings.folder else "beside the project file";
                _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&folder, "Folder: {s}", .{where}, 0) catch "Folder", .role = .label, .disabled = false, .focused = false }, 0);
                _ = b.node(panel, .{ .name = "Choose folder", .role = .button, .disabled = false, .focused = has.focus(sw, kb, .folder_choose) }, id.target(.folder_choose));
                _ = b.node(panel, .{ .name = "Beside project", .role = .button, .disabled = app.settings.folder.len == 0, .focused = has.focus(sw, kb, .folder_reset) }, id.target(.folder_reset));
            },
            .layouts => {
                const list = b.node(panel, .{ .name = "Layouts", .role = .list_box, .disabled = false, .focused = false }, 0);
                const presets = layout.presets.len;
                for (0..presets + app.settings.layouts.items.len) |i| {
                    const name = if (i < presets) layout.presets[i].name else app.settings.layouts.items[i - presets].name;
                    _ = b.node(list, .{ .name = name, .role = .option, .selected = sw.layout == i, .disabled = false, .focused = kb and sw.focus == .layouts and sw.layout == i }, id.of(S.id_layout, i));
                }
                const saved = sw.layout >= presets;
                _ = b.node(panel, .{ .name = "Use", .role = .button, .disabled = false, .focused = has.focus(sw, kb, .layout_apply) }, id.target(.layout_apply));
                _ = b.node(panel, .{ .name = "Rename", .role = .button, .disabled = !saved, .focused = has.focus(sw, kb, .layout_rename) }, id.target(.layout_rename));
                _ = b.node(panel, .{ .name = "Delete", .role = .button, .disabled = !saved, .focused = has.focus(sw, kb, .layout_delete) }, id.target(.layout_delete));
                const field = b.node(panel, .{ .name = if (sw.renaming) "New name" else "Save the current layout as", .role = .entry, .disabled = false, .focused = has.focus(sw, kb, .layout_name) }, id.target(.layout_name));
                access.editor(field, &sw.layout_name, false);
                _ = b.node(panel, .{ .name = if (sw.renaming) "Rename" else "Save", .role = .button, .disabled = false, .focused = has.focus(sw, kb, .layout_save) }, id.target(.layout_save));
                self.selectNodes(b, panel, &window.startup, has.focus(sw, kb, .startup), id.target(.startup), id.of(S.id_option, 0));
            },
            .editor => {
                const field = b.node(panel, .{ .name = "Command", .role = .entry, .disabled = false, .focused = has.focus(sw, kb, .editor) }, id.target(.editor));
                access.editor(field, &sw.editor, false);
                _ = b.node(panel, .{ .name = "Use the default", .role = .button, .disabled = app.settings.editor.len == 0 and sw.editor.value().len == 0, .focused = has.focus(sw, kb, .editor_reset) }, id.target(.editor_reset));
            },
            .about => {
                var version: [96]u8 = undefined;
                _ = b.node(panel, .{ .name = std.fmt.bufPrintSentinel(&version, "cutl1ne version {s}, {s}", .{ about.version, about.build_mode }, 0) catch "cutl1ne", .role = .label, .disabled = false, .focused = false }, 0);
                _ = b.node(panel, .{ .name = about.license, .role = .label, .disabled = false, .focused = false }, 0);
                var list = about.Notices{};
                about.notices(&list);
                const built = b.node(panel, .{ .name = "Built with", .role = .list_box, .disabled = false, .focused = false }, 0);
                for (list.slice()) |notice| {
                    var name: [200]u8 = undefined;
                    const text = if (notice.version.len > 0)
                        std.fmt.bufPrintSentinel(&name, "{s} {s}, {s}", .{ notice.name, notice.version, notice.license }, 0)
                    else
                        std.fmt.bufPrintSentinel(&name, "{s}, {s}", .{ notice.name, notice.license }, 0);
                    _ = b.node(built, .{ .name = text catch "", .role = .option, .disabled = false, .focused = false }, 0);
                }
            },
        }
    }

    /// A select and, while it's open, its options.
    fn selectNodes(_: *Accessibility, b: *Builder, parent: *access.Node, select: *const ui.Select, focus: bool, select_id: c_uint, first_option: c_uint) void {
        _ = b.node(parent, select.node(focus), select_id);
        if (select.opened) for (0..select.options.len) |i| {
            _ = b.node(parent, select.optionNode(i, true), first_option + @as(c_uint, @intCast(i)));
        };
    }

    /// The Export button, the progress of running exports, and the Export panel when it's open.
    fn exportNodes(self: *Accessibility, b: *Builder, w: *access.Node, app: *const App) void {
        const panel = &app.export_panel;
        const jobs = app.exports.jobs.items;
        self.topNode(b, w, .{ .name = "Export", .role = .button, .disabled = false, .focused = false, .expanded = panel.open }, ids.export_project);
        if (app.exports.running() > 0) self.topNode(b, w, (ui.ProgressRing{ .label = "Export progress", .fraction = app.exports.fraction() }).node(), 0);
        if (!panel.open) return;
        const e = ids.export_panel_ids;
        const kb = app.keyboard_focus;
        const dialog = b.node(w, .{ .name = "Export", .role = .dialog, .disabled = false, .focused = false }, 0);
        if (b.rebuild) self.top.append(std.heap.c_allocator, dialog) catch {};
        const p = app.currentProject() orelse return;
        var path_name: [64]u8 = undefined;
        const change = b.node(dialog, .{ .name = std.fmt.bufPrintSentinel(&path_name, "Change file", .{}, 0) catch "Change file", .role = .button, .disabled = false, .focused = kb and panel.focus == .change_path }, ids.of(.export_panel, e.change_path));
        access.chez_description(change, sentinel(p.output.path));
        _ = b.node(dialog, panel.video.node(panel.focus == .video), ids.of(.export_panel, e.video));
        if (panel.video.opened) for (0..panel.video.options.len) |i| {
            _ = b.node(dialog, panel.video.optionNode(i, true), ids.of(.export_panel, e.video_option + i));
        };
        _ = b.node(dialog, panel.audio.node(panel.focus == .audio), ids.of(.export_panel, e.audio));
        if (panel.audio.opened) for (0..panel.audio.options.len) |i| {
            _ = b.node(dialog, panel.audio.optionNode(i, true), ids.of(.export_panel, e.audio_option + i));
        };
        _ = b.node(dialog, panel.quality.node(panel.focus == .quality), ids.of(.export_panel, e.quality));
        const running = app.exports.running();
        _ = b.node(dialog, .{ .name = "Export", .role = .button, .disabled = p.timeline.duration() == 0 or app.exports.writing(p.output.path), .focused = kb and panel.focus == .start }, ids.of(.export_panel, e.start));
        _ = b.node(dialog, .{ .name = if (running > 1) "Cancel all" else "Cancel", .role = .button, .disabled = running == 0, .focused = kb and panel.focus == .cancel_all }, ids.of(.export_panel, e.cancel_all));
        _ = b.node(dialog, .{ .name = "Clear finished", .role = .button, .disabled = jobs.len == running, .focused = kb and panel.focus == .clear }, ids.of(.export_panel, e.clear));
        const list = b.node(dialog, .{ .name = "Exports", .role = .list_box, .disabled = false, .focused = false }, 0);
        for (jobs, 0..) |job, i| {
            var state: [300]u8 = undefined;
            const percent: u32 = @intFromFloat(@round(job.fraction() * 100));
            const name = switch (job.state) {
                .running => std.fmt.bufPrintSentinel(&state, "{s}, {d}%", .{ job.name, percent }, 0),
                .done => std.fmt.bufPrintSentinel(&state, "{s}, done", .{job.name}, 0),
                .cancelled => std.fmt.bufPrintSentinel(&state, "{s}, cancelled", .{job.name}, 0),
                .failed => std.fmt.bufPrintSentinel(&state, "{s}, failed", .{job.name}, 0),
            } catch "";
            const item = b.node(list, .{ .name = name, .role = .option, .disabled = false, .focused = kb and panel.focus == .job and panel.job == i }, 0);
            if (job.state == .failed) access.chez_description(item, sentinel(job.failure()));
            const running_job = job.state == .running;
            _ = b.node(item, .{ .name = if (running_job) "Cancel" else "Show in folder", .role = .button, .disabled = false, .focused = false }, ids.of(.export_panel, e.job + i * 2 + @intFromBool(!running_job)));
        }
    }

    fn topNode(self: *Accessibility, b: *Builder, parent: *access.Node, info: ui.AccessibleNode, id: c_uint) void {
        const n = b.node(parent, info, id);
        if (b.rebuild) self.top.append(std.heap.c_allocator, n) catch {};
    }

    fn status(self: *Accessibility, b: *Builder, parent: *access.Node, text: []const u8) void {
        self.topNode(b, parent, .{ .name = sentinel(text), .role = .notification, .disabled = false, .focused = false }, 0);
    }

    fn activate(_: *anyopaque, id: c_uint) callconv(.c) bool {
        pending.append(std.heap.c_allocator, id) catch return false;
        wake();
        return true;
    }

    fn setValue(_: *anyopaque, id: c_uint, value: f64) callconv(.c) void {
        if (id != ids.playhead and ids.group(id) != .property and ids.group(id) != .wheel and ids.group(id) != .lut) return;
        pending_value = .{ .id = id, .value = value };
        wake();
    }

    pub var wake_event: u32 = 0;
    fn wake() void {
        var event = std.mem.zeroes(s.SDL_Event);
        event.type = wake_event;
        _ = s.SDL_PushEvent(&event);
    }
};

/// `text` with a terminating zero, for a node's name, which the bridge copies.
/// A few buffers take turns, so several names can be in use in one call; each
/// grows to fit and keeps its size.
fn sentinel(text: []const u8) [:0]const u8 {
    const Static = struct {
        var buffers: [16]std.ArrayList(u8) = @splat(.empty);
        var next: usize = 0;
    };
    const buffer = &Static.buffers[Static.next];
    Static.next = (Static.next + 1) % Static.buffers.len;
    buffer.clearRetainingCapacity();
    buffer.ensureTotalCapacity(std.heap.c_allocator, text.len + 1) catch return "";
    buffer.appendSliceAssumeCapacity(text);
    buffer.appendAssumeCapacity(0);
    return buffer.items[0..text.len :0];
}

fn describeMedia(app: *const App, path: []const u8, buffer: []u8) [:0]const u8 {
    if (path.len == 0) return "Text";
    const clip = app.library.byPath(path) orelse return "Reading";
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
