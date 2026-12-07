//! Every scrollbar in the editor, by the view it scrolls: where it is, how
//! tall its content is, and how to scroll it. Pointing, pressing, dragging,
//! and animating go through here for all of them.
const std = @import("std");
const ui = @import("chezui");
const app_mod = @import("../app.zig");
const App = app_mod.App;
const draw = @import("../draw.zig");
const tv = @import("timeline_view.zig");
const settings_window = @import("settings_window.zig");
const export_panel = @import("export_panel.zig");
const lut_panel = @import("lut_panel.zig");
const Scrollbar = ui.Scrollbar;

pub const Id = enum { timeline, bin, recent, shortcuts, layouts, about, exports, inspector, lut };

/// The bars on screen now, topmost first, so a press goes to the one in front.
fn shown(a: *const App, out: *[5]Id) []Id {
    var n: usize = 0;
    if (a.settings_window.open) {
        out[n] = switch (a.settings_window.section) {
            .shortcuts => .shortcuts,
            .layouts => .layouts,
            .about => .about,
            else => return out[0..0],
        };
        return out[0..1];
    }
    if (a.export_panel.open) {
        out[n] = .exports;
        n += 1;
    }
    if (a.doc == null) {
        out[n] = .recent;
        return out[0 .. n + 1];
    }
    out[n] = .timeline;
    out[n + 1] = .bin;
    out[n + 2] = .inspector;
    out[n + 3] = .lut;
    return out[0 .. n + 4];
}

/// What bar `id` scrolls, or null when it isn't showing.
fn view(a: *const App, id: Id) ?Scrollbar.View {
    const w = &a.settings_window;
    return switch (id) {
        .timeline => blk: {
            const t = a.timeline() orelse break :blk null;
            break :blk .{ .r = tv.View.trackArea(a.view_layout().timeline), .content = tv.View.contentHeight(t.*), .offset = @floatFromInt(a.view.vscroll) };
        },
        .bin => a.bin.list.barView(draw.binRect(a)),
        .recent => a.recent_list.list.barView(draw.recentRect(a)),
        .shortcuts => .{ .r = settings_window.rect(a, .shortcuts), .content = settings_window.shortcutsHeight(), .offset = @floatFromInt(w.shortcuts_scroll) },
        .layouts => .{ .r = settings_window.rect(a, .layouts), .content = settings_window.layoutsHeight(a), .offset = @floatFromInt(settings_window.layoutsOffset(a)) },
        .about => .{ .r = settings_window.rect(a, .about), .content = w.about_height + 16, .offset = @floatFromInt(w.about_scroll) },
        .exports => export_panel.barView(a),
        .inspector => if (a.shown(.inspector)) .{ .r = draw.inspectorView(a), .content = draw.inspectorContent(a), .offset = @floatFromInt(draw.inspectorOffset(a)) } else null,
        .lut => if (a.shown(.lut)) .{ .r = lut_panel.controlsView(a), .content = lut_panel.contentHeight(a), .offset = @floatFromInt(a.lut_creator.scroll) } else null,
    };
}

pub fn bar(a: *App, id: Id) *Scrollbar {
    return switch (id) {
        .timeline => &a.timeline_bar,
        .bin => &a.bin.list.bar,
        .recent => &a.recent_list.list.bar,
        .shortcuts => &a.settings_window.shortcuts_bar,
        .layouts => &a.settings_window.layouts_bar,
        .about => &a.settings_window.about_bar,
        .exports => &a.export_panel.bar,
        .inspector => &a.inspector_bar,
        .lut => &a.lut_creator.bar,
    };
}

/// Scrolls view `id` to `offset` pixels down.
fn scrollTo(a: *App, id: Id, offset: f32) void {
    const pixels: i32 = @intFromFloat(@round(offset));
    switch (id) {
        .timeline => {
            a.view.vscroll = pixels;
            a.clampTimelineView();
        },
        .bin, .recent => unreachable,
        .shortcuts => a.settings_window.shortcuts_scroll = pixels,
        .layouts => settings_window.scrollLayoutsTo(a, pixels),
        .about => a.settings_window.about_scroll = pixels,
        .exports => export_panel.scrollTo(a, pixels),
        .inspector => a.inspector_scroll = pixels,
        .lut => a.lut_creator.scroll = std.math.clamp(pixels, 0, lut_panel.offsetLimit(a)),
    }
}

/// Follows the pointer: bars near it widen. Returns whether any changed.
pub fn point(a: *App, x: i32, y: i32) bool {
    var ids: [5]Id = undefined;
    var changed = false;
    for (std.enums.values(Id)) |id| {
        const on_screen = std.mem.indexOfScalar(Id, shown(a, &ids), id) != null;
        const v = view(a, id) orelse continue;
        changed = (if (on_screen) bar(a, id).point(v, x, y) else bar(a, id).leave()) or changed;
    }
    return changed;
}

/// A press on a bar picks it up and scrolls there. Returns whether it was on one.
pub fn begin(a: *App, x: i32, y: i32) bool {
    var ids: [5]Id = undefined;
    for (shown(a, &ids)) |id| {
        const v = view(a, id) orelse continue;
        switch (id) {
            .bin => if (!a.bin.list.beginBar(v.r, x, y)) continue,
            .recent => if (!a.recent_list.list.beginBar(v.r, x, y)) continue,
            else => scrollTo(a, id, bar(a, id).begin(v, x, y) orelse continue),
        }
        a.drag = .{ .scrollbar = id };
        return true;
    }
    return false;
}

pub fn drag(a: *App, id: Id, y: i32) void {
    const v = view(a, id) orelse return;
    switch (id) {
        .bin => a.bin.list.dragBar(v.r, y),
        .recent => a.recent_list.list.dragBar(v.r, y),
        else => if (bar(a, id).drag(v, y)) |offset| scrollTo(a, id, offset),
    }
}

pub fn end(a: *App, id: Id) void {
    bar(a, id).end();
}

/// Moves the bars' animations on. Lists advance their own with their scrolling.
pub fn advance(a: *App, dt: u64, reduced: bool) bool {
    var moving = false;
    for ([_]Id{ .timeline, .shortcuts, .layouts, .about, .exports, .inspector, .lut }) |id| moving = bar(a, id).advance(dt, reduced) or moving;
    return moving;
}

pub fn drawBar(a: *const App, c: anytype, id: Id) void {
    const v = view(a, id) orelse return;
    bar(@constCast(a), id).draw(c, v, a.theme);
}
