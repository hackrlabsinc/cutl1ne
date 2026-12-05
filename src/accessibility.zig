//! Mirrors the editor on the Linux accessibility bus. The tree is rebuilt when
//! its shape changes, such as a clip being added, and updated in place otherwise.
const std = @import("std");
const ui = @import("chezui");
const access = @import("chezui-atspi");
const s = @import("chezui-sdl").c;
const layout = @import("layout.zig");
const model = @import("timeline/model.zig");
const media = @import("media/library.zig");
const tv = @import("ui/timeline_view.zig");
const draw = @import("draw.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Region = layout.Region;

pub const ids = struct {
    pub const panel = 1; // 1–4
    pub const code = 20;
    pub const export_project = 21;
    pub const play = 22;
    pub const playhead = 23;
    pub const add_video = 24;
    pub const add_audio = 25;
    pub const new_project = 26;
    pub const open_project = 27;
    pub const import = 29;
    pub const play_backward = 30;
    pub const jump_back = 31;
    pub const jump_forward = 32;
    pub const speed_menu = 33;
    pub const speed = 40; // 40–48
    pub const menu_item = 50; // 50–59, the open menu's items
    pub const property = 70; // 70–79, the selected clip's property sliders
    pub const recent = 60; // 60–75, one per recent project
    pub const media_item = 100; // one per media file
    pub const clip = 1000; // 1000 + track × 100 + clip
};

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

    pub fn init(app: *App) Accessibility {
        access.chez_value_handler(setValue);
        return .{ .tree = access.Tree.init("cutl1ne", "cutl1ne", activate, app) };
    }

    fn shape(app: *const App) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&@as(u8, @intFromBool(app.doc != null))));
        h.update(std.mem.asBytes(&@as(u8, @intFromBool(app.exporting))));
        h.update(std.mem.asBytes(&@as(u8, @intFromBool(app.statusText() != null))));
        h.update(std.mem.asBytes(&app.recent.paths.items.len));
        h.update(std.mem.asBytes(&@as(u8, @intFromBool(app.menuOpen()))));
        if (app.currentProject()) |p| h.update(std.mem.asBytes(&p.media.len));
        if (app.timeline()) |t| for (t.tracks.items) |track| h.update(std.mem.asBytes(&track.clips.items.len));
        var info = draw.Inspector{};
        info.fill(app);
        h.update(std.mem.asBytes(&info.mode));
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
            self.nodes.clearRetainingCapacity();
            self.signature = signature;
            self.built = true;
        }
        var b = Builder{ .acc = self, .rebuild = rebuild };
        const w = self.tree.window;
        const kb = focused;
        if (app.doc == null) {
            for (draw.welcome_buttons, 0..) |button, i| self.topNode(&b, w, .{ .name = button.label, .role = .button, .disabled = false, .focused = kb and app.welcome_focus == i }, if (i == 0) ids.new_project else ids.open_project);
            if (app.statusText()) |text| self.status(&b, w, text);
            if (app.recent.paths.items.len > 0) {
                const list = b.node(w, app.recent_list.node(), 0);
                if (rebuild) self.top.append(std.heap.c_allocator, list) catch {};
                for (app.recent.paths.items, 0..) |path, i| {
                    const n = b.node(list, app.recent_list.child(i, sentinel(std.fs.path.stem(path)), kb and app.welcome_focus == 2), @intCast(ids.recent + i));
                    access.chez_description(n, path);
                }
            }
            return;
        }
        self.topNode(&b, w, .{ .name = "Edit as code", .role = .button, .disabled = false, .focused = false }, ids.code);
        self.topNode(&b, w, .{ .name = if (app.exporting) "Cancel export" else "Export", .role = .button, .disabled = false, .focused = false }, ids.export_project);
        if (app.statusText()) |text| self.status(&b, w, text);
        const p = app.currentProject() orelse return;
        const timeline = app.timeline() orelse return;
        var panels: [4]*access.Node = undefined;
        for (std.enums.values(Region), 0..) |region, i| {
            // Panels report focus only when no child holds it.
            const owns = switch (region) {
                .media => p.media.len == 0,
                .viewer => true,
                .inspector => app.selection.track == null or app.selection.clip != null,
                .timeline => app.selection.track == null,
            };
            panels[i] = b.node(w, .{ .name = region.title(), .role = .tab_panel, .disabled = false, .focused = kb and app.focus == region and owns }, @intCast(ids.panel + i));
            if (rebuild) self.top.append(std.heap.c_allocator, panels[i]) catch {};
        }

        _ = b.node(panels[0], .{ .name = "Import", .role = .button, .disabled = false, .focused = false }, ids.import);
        const bin = b.node(panels[0], app.bin.node(), 0);
        for (p.media, 0..) |m, i| {
            const n = b.node(bin, app.bin.child(i, sentinel(m.name), kb and app.focus == .media), @intCast(ids.media_item + i));
            var d: [96]u8 = undefined;
            access.chez_description(n, describeMedia(app, m.path, &d));
        }

        const forward = app.engine.playing and app.engine.direction > 0;
        const backward = app.engine.playing and app.engine.direction < 0;
        var jump_back: [48]u8 = undefined;
        var jump_forward: [48]u8 = undefined;
        var speed_name: [32]u8 = undefined;
        const jump = app_mod.jumps[app.jump].label;
        _ = b.node(panels[1], .{ .name = std.fmt.bufPrintSentinel(&jump_back, "Jump back {s}", .{jump}, 0) catch "Jump back", .role = .button, .disabled = false, .focused = false }, ids.jump_back);
        _ = b.node(panels[1], .{ .name = "Play backwards", .role = .toggle_button, .disabled = false, .focused = false, .pressed = backward }, ids.play_backward);
        _ = b.node(panels[1], .{ .name = "Play", .role = .toggle_button, .disabled = false, .focused = false, .pressed = forward }, ids.play);
        _ = b.node(panels[1], .{ .name = std.fmt.bufPrintSentinel(&jump_forward, "Jump forward {s}", .{jump}, 0) catch "Jump forward", .role = .button, .disabled = false, .focused = false }, ids.jump_forward);
        _ = b.node(panels[1], .{ .name = std.fmt.bufPrintSentinel(&speed_name, "Playback speed, {s}", .{app_mod.speed_labels[app.transport_speed]}, 0) catch "Playback speed", .role = .button, .disabled = false, .focused = false }, ids.speed_menu);
        const duration: f64 = @floatFromInt(@max(app.duration(), 1));
        _ = b.node(panels[1], .{ .name = "Playhead", .role = .slider, .disabled = false, .focused = kb and app.focus == .viewer, .range = .{ .min = 0, .max = duration, .value = @floatFromInt(app.playhead) }, .increment = 1 }, ids.playhead);

        var info = draw.Inspector{};
        info.fill(app);
        if (info.mode != .empty) {
            const title = b.node(panels[2], .{ .name = sentinel(info.title), .role = .label, .disabled = false, .focused = false }, 0);
            if (info.subtitle.len > 0) access.chez_description(title, sentinel(info.subtitle)) else access.chez_description(title, "");
        }
        for (info.entries[0..info.count]) |entry| {
            var name: [160]u8 = undefined;
            _ = b.node(panels[2], .{ .name = ui.PropertyList.entryName(entry, &name), .role = .label, .disabled = false, .focused = false }, 0);
        }
        // The selected clip's properties, in percent: Volume 0 to 200, Brightness -100 to 100.
        if (info.mode == .clip) if (app.selectedClipKind()) |kind| for (model.Property.of(kind), 0..) |property, i| {
            const range = property.range();
            const value = app.inspectedValue(property) orelse continue;
            const slider = ui.AccessibleNode{ .name = property.label(), .role = .slider, .disabled = false, .focused = kb and app.focus == .inspector and app.inspector_property == i, .range = .{ .min = range[0] * 100, .max = range[1] * 100, .value = @round(value * 100) }, .increment = 5 };
            _ = b.node(panels[2], slider, @intCast(ids.property + i));
        };
        if (info.mode == .track) for (app_mod.speeds, 0..) |speed, i| {
            var label: [16]u8 = undefined;
            const active = @abs(info.speed - speed) < 1e-6;
            _ = b.node(panels[2], .{ .name = std.fmt.bufPrintSentinel(&label, "{d}× speed", .{speed}, 0) catch "speed", .role = .radio, .disabled = false, .pressed = active, .focused = kb and app.focus == .inspector and active }, @intCast(ids.speed + i));
        };

        _ = b.node(panels[3], .{ .name = "Add video track", .role = .button, .disabled = false, .focused = false }, ids.add_video);
        _ = b.node(panels[3], .{ .name = "Add audio track", .role = .button, .disabled = false, .focused = false }, ids.add_audio);
        var order: [64]usize = undefined;
        for (tv.View.order(timeline.*, &order)) |ti| {
            const track = timeline.tracks.items[ti];
            var label: [8]u8 = undefined;
            const selected_track = app.selection.track == ti and app.selection.clip == null;
            const group = b.node(panels[3], .{ .name = tv.trackLabel(&label, timeline.*, ti), .role = .list_box, .disabled = false, .focused = kb and app.focus == .timeline and selected_track }, 0);
            var d: [64]u8 = undefined;
            access.chez_description(group, std.fmt.bufPrintSentinel(&d, "{s} track, {d}× speed, {d} clips", .{ if (track.kind == .video) "Video" else "Audio", track.speed, track.clips.items.len }, 0) catch "");
            for (track.clips.items, 0..) |clip, ci| {
                const chosen = app.selection.track == ti and app.selection.clip == ci;
                const n = b.node(group, .{ .name = sentinel(p.media[clip.media].name), .role = .option, .disabled = false, .selected = chosen, .focused = kb and app.focus == .timeline and chosen }, @intCast(ids.clip + ti * 100 + ci));
                var at: [16]u8 = undefined;
                var len: [16]u8 = undefined;
                var cd: [80]u8 = undefined;
                access.chez_description(n, std.fmt.bufPrintSentinel(&cd, "Starts {s}, length {s}", .{ model.formatTime(&at, clip.at, p.rate), model.formatTime(&len, track.length(clip), p.rate) }, 0) catch "");
            }
        }
        if (app.menuOpen()) {
            const menu = b.node(w, .{ .name = app.menuName(), .role = .menu, .disabled = false, .focused = false }, 0);
            if (rebuild) self.top.append(std.heap.c_allocator, menu) catch {};
            for (app.menu.labels, 0..) |label, i| {
                _ = b.node(menu, .{ .name = label, .role = .menu_item, .disabled = false, .focused = app.menu.active == i }, @intCast(ids.menu_item + i));
            }
        }
    }

    fn topNode(self: *Accessibility, b: *Builder, parent: *access.Node, info: ui.AccessibleNode, id: c_uint) void {
        const n = b.node(parent, info, id);
        if (b.rebuild) self.top.append(std.heap.c_allocator, n) catch {};
    }

    fn status(self: *Accessibility, b: *Builder, parent: *access.Node, text: []const u8) void {
        var buffer: [256]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buffer, "{s}", .{text}, 0) catch "";
        self.topNode(b, parent, .{ .name = name, .role = .notification, .disabled = false, .focused = false }, 0);
    }

    fn activate(_: *anyopaque, id: c_uint) callconv(.c) bool {
        pending.append(std.heap.c_allocator, id) catch return false;
        wake();
        return true;
    }

    fn setValue(_: *anyopaque, id: c_uint, value: f64) callconv(.c) void {
        if (id != ids.playhead and !(id >= ids.property and id < ids.property + 10)) return;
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

fn sentinel(text: []const u8) [:0]const u8 {
    const Static = struct {
        var buffers: [16][256]u8 = undefined;
        var next: usize = 0;
    };
    const buffer = &Static.buffers[Static.next];
    Static.next = (Static.next + 1) % Static.buffers.len;
    return std.fmt.bufPrintSentinel(buffer, "{s}", .{text}, 0) catch "";
}

fn describeMedia(app: *const App, path: []const u8, buffer: []u8) [:0]const u8 {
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
