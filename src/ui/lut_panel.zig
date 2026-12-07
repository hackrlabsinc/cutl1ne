//! The LUT creator: a panel for building a look and saving it as a .cube LUT.
//! It grades the frame the viewer shows, split before and after, with the
//! same tools a clip's grade has, plus tone curves. Save adds the LUT to the
//! project, ready for any clip's LUT menu; Export writes it anywhere, for
//! other editors.
const std = @import("std");
const ui = @import("chezui");
const backend = @import("chezui-sdl");
const s = backend.c;
const app_mod = @import("../app.zig");
const model = @import("../timeline/model.zig");
const grading = @import("../render/grade.zig");
const scrollbars = @import("scrollbars.zig");
const form = @import("form.zig");
const App = app_mod.App;
const Rect = ui.Rect;
const Canvas = backend.Canvas;

/// The sliders, in order: what they're called and what they range over.
const slider_specs = [_]struct { label: [:0]const u8, min: f64, max: f64 }{
    .{ .label = "Exposure", .min = -4, .max = 4 },
    .{ .label = "Temperature", .min = -1, .max = 1 },
    .{ .label = "Tint", .min = -1, .max = 1 },
    .{ .label = "Contrast", .min = -1, .max = 1 },
    .{ .label = "Saturation", .min = -1, .max = 1 },
};

pub const channel_labels = [_][:0]const u8{ "Master", "Red", "Green", "Blue" };
const channel_colors = [_]u24{ 0xe8e8ea, 0xff5a52, 0x3ccf6a, 0x4d9bff };

/// What a drag in the panel moves.
pub const Grab = union(enum) { slider: usize, wheel: usize, master: usize, curve, split };

/// The widest preview kept, so grading it stays quick.
const preview_width = 640;

pub const Creator = struct {
    input: model.ColorInput = .rec709,
    sliders: [slider_specs.len]ui.Slider = blk: {
        var out: [slider_specs.len]ui.Slider = undefined;
        for (&out, slider_specs) |*slider, spec| slider.* = .{ .label = spec.label, .range = .{ .min = spec.min, .max = spec.max }, .step = 0 };
        break :blk out;
    },
    wheels: [3]ui.ColorWheel = .{ .{ .label = "Lift" }, .{ .label = "Gamma" }, .{ .label = "Gain" } },
    masters: [3]ui.Slider = .{
        .{ .label = "Lift master", .range = .{ .min = -1, .max = 1 }, .step = 0 },
        .{ .label = "Gamma master", .range = .{ .min = -1, .max = 1 }, .step = 0 },
        .{ .label = "Gain master", .range = .{ .min = -1, .max = 1 }, .step = 0 },
    },
    curves: grading.Curves = .{},
    /// Which curve the editor shows: master, red, green, or blue.
    channel: usize = 0,
    editor: ui.CurveEditor = .{ .label = "Curve" },
    name: ui.Input(48) = ui.Input(48).init("Look") catch unreachable,
    /// Whether the name field has the keyboard.
    naming: bool = false,
    /// How far across the preview the grade starts, from 0 to 1.
    split: f32 = 0.5,
    scroll: i32 = 0,
    bar: ui.Scrollbar = .{},
    grab: ?Grab = null,

    /// The viewer's frame, scaled down, as the preview's before.
    source: []u8 = &.{},
    source_size: [2]u32 = .{ 0, 0 },
    source_serial: u64 = 0,
    /// The preview's pictures, and what they were made from.
    before: ?*s.SDL_Texture = null,
    after: ?*s.SDL_Texture = null,
    shown_serial: u64 = 0,
    shown_key: u64 = 0,
    cube: ?*grading.Cube = null,
    graded: []u8 = &.{},

    pub fn deinit(self: *Creator) void {
        app_mod.allocator.free(self.source);
        app_mod.allocator.free(self.graded);
        if (self.cube) |cube| app_mod.allocator.destroy(cube);
        self.dropTextures();
    }

    /// Lets go of the preview's pictures, as a new renderer needs its own.
    pub fn dropTextures(self: *Creator) void {
        if (self.before) |t| s.SDL_DestroyTexture(t);
        if (self.after) |t| s.SDL_DestroyTexture(t);
        self.before = null;
        self.after = null;
        self.shown_serial = 0;
    }

    /// The look as built so far.
    pub fn grade(self: *const Creator) grading.Grade {
        var out = grading.Grade{ .input = self.input, .curves = &self.curves };
        out.exposure = @floatCast(self.sliders[0].range.value);
        out.temperature = @floatCast(self.sliders[1].range.value);
        out.tint = @floatCast(self.sliders[2].range.value);
        out.contrast = @floatCast(self.sliders[3].range.value);
        out.saturation = @floatCast(self.sliders[4].range.value);
        const wheels = [3]*model.Wheel{ &out.lift, &out.gamma, &out.gain };
        for (wheels, self.wheels, self.masters) |w, dial, master| w.* = .{ .x = dial.x, .y = dial.y, .master = @floatCast(master.range.value) };
        return out;
    }

    /// Puts every control back where it started, keeping the preview and name.
    pub fn reset(self: *Creator) void {
        var fresh = Creator{};
        fresh.name = self.name;
        fresh.source = self.source;
        fresh.source_size = self.source_size;
        fresh.source_serial = self.source_serial;
        fresh.before = self.before;
        fresh.after = self.after;
        fresh.cube = self.cube;
        fresh.graded = self.graded;
        fresh.scroll = self.scroll;
        self.* = fresh;
    }

    pub fn shownCurve(self: *const Creator) *const ui.Curve {
        return @constCast(self).curve();
    }

    pub fn curve(self: *Creator) *ui.Curve {
        return switch (self.channel) {
            0 => &self.curves.master,
            1 => &self.curves.red,
            2 => &self.curves.green,
            else => &self.curves.blue,
        };
    }

    /// Keeps a small copy of a frame the viewer shows, for the preview.
    pub fn take(self: *Creator, pixels: []const u8, width: u32, height: u32) void {
        if (width == 0 or height == 0) return;
        const w = @min(width, preview_width);
        const h = @max(1, height * w / width);
        if (self.source.len != w * h * 4) {
            app_mod.allocator.free(self.source);
            self.source = app_mod.allocator.alloc(u8, w * h * 4) catch {
                self.source = &.{};
                return;
            };
        }
        // Nearest pixels are enough for a preview.
        for (0..h) |y| {
            const sy = y * height / h;
            for (0..w) |x| {
                const sx = x * width / w;
                @memcpy(self.source[(y * w + x) * 4 ..][0..4], pixels[(sy * width + sx) * 4 ..][0..4]);
            }
        }
        self.source_size = .{ w, h };
        self.source_serial +%= 1;
    }

    /// Brings the preview's pictures up to date with the frame and the look.
    pub fn refresh(self: *Creator, renderer: *s.SDL_Renderer) void {
        if (self.source.len == 0) return;
        const look = self.grade();
        const key = look.key();
        if (self.shown_serial == self.source_serial and self.shown_key == key and self.after != null) return;
        const w = self.source_size[0];
        const h = self.source_size[1];
        for ([_]*?*s.SDL_Texture{ &self.before, &self.after }) |slot| {
            const fits = if (slot.*) |t| t.w == @as(c_int, @intCast(w)) and t.h == @as(c_int, @intCast(h)) else false;
            if (!fits) {
                if (slot.*) |t| s.SDL_DestroyTexture(t);
                slot.* = s.SDL_CreateTexture(renderer, s.SDL_PIXELFORMAT_RGBA32, s.SDL_TEXTUREACCESS_STREAMING, @intCast(w), @intCast(h));
                if (slot.*) |t| _ = s.SDL_SetTextureScaleMode(t, s.SDL_SCALEMODE_LINEAR);
            }
        }
        if (self.shown_serial != self.source_serial) {
            if (self.before) |t| _ = s.SDL_UpdateTexture(t, null, self.source.ptr, @intCast(w * 4));
        }
        if (self.graded.len != self.source.len) {
            app_mod.allocator.free(self.graded);
            self.graded = app_mod.allocator.alloc(u8, self.source.len) catch {
                self.graded = &.{};
                return;
            };
        }
        if (self.cube == null) self.cube = app_mod.allocator.create(grading.Cube) catch return;
        const cube = self.cube.?;
        if (cube.key != key) cube.bake(look);
        @memcpy(self.graded, self.source);
        cube.apply8(self.graded);
        if (self.after) |t| _ = s.SDL_UpdateTexture(t, null, self.graded.ptr, @intCast(w * 4));
        self.shown_serial = self.source_serial;
        self.shown_key = key;
    }
};

// --- Layout --------------------------------------------------------------------

const label_width = 96;
const row = 36;

fn panel(a: *const App) Rect {
    return a.view_layout().lut;
}

/// The before and after picture, at the top.
pub fn previewRect(a: *const App) Rect {
    const r = panel(a);
    const w = r.w - 24;
    const h = std.math.clamp(@divTrunc(w * 9, 16), 60, @max(60, @divTrunc((r.h - 44) * 2, 5)));
    return .{ .x = r.x + 12, .y = r.y + 40, .w = w, .h = h };
}

/// The part below the preview, which scrolls.
pub fn controlsView(a: *const App) Rect {
    const r = panel(a);
    const preview = previewRect(a);
    const top = preview.y + preview.h + 8;
    return .{ .x = r.x, .y = top, .w = r.w, .h = @max(0, r.y + r.h - 4 - top) };
}

fn contentTop(a: *const App) i32 {
    return controlsView(a).y + 32 - a.lut_creator.scroll;
}

fn field(a: *const App, y: i32) Rect {
    const r = panel(a);
    return .{ .x = r.x + 14 + label_width, .y = y, .w = r.w - 28 - label_width, .h = 28 };
}

pub fn inputRect(a: *const App) Rect {
    var f = field(a, contentTop(a));
    f.h = 32;
    return f;
}

pub fn sliderRect(a: *const App, i: usize) Rect {
    return field(a, contentTop(a) + 44 + @as(i32, @intCast(i)) * row);
}

fn wheelsTop(a: *const App) i32 {
    return contentTop(a) + 44 + @as(i32, slider_specs.len) * row + 36;
}

fn wheelSize(a: *const App) i32 {
    return std.math.clamp(@divTrunc(panel(a).w - 28 - 24, 3), 48, 120);
}

pub fn wheelRect(a: *const App, i: usize) Rect {
    const r = panel(a);
    const size = wheelSize(a);
    const left = r.x + 14 + @divTrunc(r.w - 28 - (3 * size + 24), 2);
    return .{ .x = left + @as(i32, @intCast(i)) * (size + 12), .y = wheelsTop(a), .w = size, .h = size };
}

pub fn masterRect(a: *const App, i: usize) Rect {
    const wheel = wheelRect(a, i);
    return .{ .x = wheel.x - 6, .y = wheel.y + wheel.h + 24, .w = wheel.w + 12, .h = 28 };
}

fn curvesTop(a: *const App) i32 {
    return wheelsTop(a) + wheelSize(a) + 24 + 28 + 52;
}

pub fn channelRect(a: *const App, i: usize) Rect {
    const r = panel(a);
    const w = @divTrunc(r.w - 28 - 3 * 6, 4);
    return .{ .x = r.x + 14 + @as(i32, @intCast(i)) * (w + 6), .y = curvesTop(a), .w = w, .h = 28 };
}

pub fn curveRect(a: *const App) Rect {
    const r = panel(a);
    const size = std.math.clamp(r.w - 28, 120, 320);
    return .{ .x = r.x + 14 + @divTrunc(r.w - 28 - size, 2), .y = curvesTop(a) + 38, .w = size, .h = size };
}

pub fn nameRect(a: *const App) Rect {
    const curve = curveRect(a);
    var f = field(a, curve.y + curve.h + 48);
    f.h = 36;
    return f;
}

pub const Button = enum { save, export_lut, reset };

pub fn buttonRect(a: *const App, button: Button) Rect {
    const r = panel(a);
    const y = nameRect(a).y + 48;
    const w = @divTrunc(r.w - 28 - 2 * 8, 3);
    return .{ .x = r.x + 14 + @as(i32, @backingInt(button)) * (w + 8), .y = y, .w = w, .h = 34 };
}

/// How tall the controls are, from the top of their view.
pub fn contentHeight(a: *const App) i32 {
    return buttonRect(a, .save).y + 34 + 16 - (controlsView(a).y - a.lut_creator.scroll);
}

pub fn offsetLimit(a: *const App) i32 {
    return @max(0, contentHeight(a) - controlsView(a).h);
}

// --- Drawing -------------------------------------------------------------------

pub fn draw(a: *const App, c: Canvas) void {
    const t = a.theme;
    const creator = &a.lut_creator;
    drawPreview(a, c);
    const view = controlsView(a);
    const clipped = c.clipTo(view);
    defer clipped.unclip(c);
    const left = panel(a).x + 14;
    const input = inputRect(a);
    clipped.text(left, input.y - 28, "Look", t.muted);
    clipped.text(left, input.y + 7, "Input", t.ink);
    (ui.Button{ .label = creator.input.label(), .secondary = true }).draw(clipped, input, t, false);
    for (creator.sliders, 0..) |slider, i| {
        const r = sliderRect(a, i);
        clipped.text(left, r.y + 5, slider.label, t.ink);
        slider.draw(clipped, r, t, false);
    }
    for (creator.wheels, creator.masters, 0..) |wheel, master, i| {
        const r = wheelRect(a, i);
        wheel.draw(clipped, r, t, false);
        clipped.centerSized(.{ .x = r.x, .y = r.y + r.h + 2, .w = r.w, .h = 20 }, wheel.label, t.muted, 12);
        master.draw(clipped, masterRect(a, i), t, false);
    }
    clipped.text(left, channelRect(a, 0).y - 28, "Curves", t.muted);
    for (channel_labels, 0..) |label, i| {
        (ui.Button{ .label = label, .secondary = i != creator.channel }).draw(clipped, channelRect(a, i), t, false);
    }
    const curve = curveRect(a);
    creator.editor.draw(clipped, curve, creator.shownCurve().*, channel_colors[creator.channel], t, false);
    const name = nameRect(a);
    clipped.text(left, name.y + 9, "Name", t.ink);
    if (creator.naming) form.focusRing(clipped, name, 8, t);
    creator.name.draw(clipped, name, t, creator.naming);
    (ui.Button{ .label = "Save" }).draw(clipped, buttonRect(a, .save), t, false);
    (ui.Button{ .label = "Export…", .secondary = true }).draw(clipped, buttonRect(a, .export_lut), t, false);
    (ui.Button{ .label = "Reset", .secondary = true }).draw(clipped, buttonRect(a, .reset), t, false);
    scrollbars.drawBar(a, clipped, .lut);
}

/// The frame before the look at the left, and after it at the right of the split.
fn drawPreview(a: *const App, c: Canvas) void {
    const t = a.theme;
    const creator = &a.lut_creator;
    const box = previewRect(a);
    c.rounded(box, 6, 0x000000);
    const before = creator.before orelse {
        c.centerSized(box, "Play or scrub to see a frame here", t.muted, 12);
        return;
    };
    const after = creator.after orelse return;
    const fit = @import("../layout.zig").fitInside(box, @intCast(creator.source_size[0]), @intCast(creator.source_size[1]));
    const split_x = fit.x + @as(i32, @intFromFloat(@round(creator.split * @as(f32, @floatFromInt(fit.w)))));
    const left = c.clipTo(.{ .x = fit.x, .y = fit.y, .w = split_x - fit.x, .h = fit.h });
    left.image(before, fit);
    left.unclip(c);
    const right = c.clipTo(.{ .x = split_x, .y = fit.y, .w = fit.x + fit.w - split_x, .h = fit.h });
    right.image(after, fit);
    right.unclip(c);
    c.fill(.{ .x = split_x, .y = fit.y, .w = 1, .h = fit.h }, 0xffffff);
    c.dots(&.{.{ @floatFromInt(split_x), @as(f32, @floatFromInt(fit.y)) + @as(f32, @floatFromInt(fit.h)) / 2 }}, 6, 1.5, 0xffffff, 0x1d1d1f);
    c.typeAt(fit.x + 6, fit.y + 4, "Before", 0xffffff, 11, false);
    c.typeAt(fit.x + fit.w - 6 - @divTrunc(c.measure("After") * 11, 14), fit.y + 4, "After", 0xffffff, 11, false);
}

// --- Pointer -------------------------------------------------------------------

/// A press in the panel. Returns whether it was on a control; one that drags
/// follows the pointer until release.
pub fn press(a: *App, x: i32, y: i32, clicks: u8) bool {
    const used = pressAt(a, x, y, clicks);
    if (a.lut_creator.grab != null) a.drag = .lut_control;
    return used;
}

fn pressAt(a: *App, x: i32, y: i32, clicks: u8) bool {
    const creator = &a.lut_creator;
    const was_naming = creator.naming;
    creator.naming = false;
    if (previewRect(a).contains(x, y) and creator.before != null) {
        creator.grab = .split;
        dragTo(a, x, y);
        return true;
    }
    if (!controlsView(a).contains(x, y)) return was_naming;
    const input = inputRect(a);
    if (input.contains(x, y)) {
        a.openLutInputMenu(input.x, input.y + input.h);
        return true;
    }
    for (&creator.sliders, 0..) |*slider, i| if (slider.begin(sliderRect(a, i), x, y)) {
        if (clicks >= 2) slider.set(0);
        creator.grab = .{ .slider = i };
        return true;
    };
    for (&creator.wheels, 0..) |*wheel, i| {
        const r = wheelRect(a, i);
        if (clicks >= 2 and r.contains(x, y)) {
            wheel.reset();
            return true;
        }
        if (wheel.begin(r, x, y)) {
            creator.grab = .{ .wheel = i };
            return true;
        }
        if (creator.masters[i].begin(masterRect(a, i), x, y)) {
            if (clicks >= 2) creator.masters[i].set(0);
            creator.grab = .{ .master = i };
            return true;
        }
    }
    for (0..channel_labels.len) |i| if (channelRect(a, i).contains(x, y)) {
        creator.channel = i;
        creator.editor.active = null;
        return true;
    };
    if (creator.editor.begin(curveRect(a), creator.curve(), x, y, clicks >= 2)) {
        creator.grab = .curve;
        return true;
    }
    if (nameRect(a).contains(x, y)) {
        creator.naming = true;
        a.focus = .lut;
        if (a.surface) |surface| creator.name.place(surface.canvas(), nameRect(a), x, false);
        return true;
    }
    if (buttonRect(a, .save).contains(x, y)) {
        save(a);
        return true;
    }
    if (buttonRect(a, .export_lut).contains(x, y)) {
        a.showDialog(.lut_export);
        return true;
    }
    if (buttonRect(a, .reset).contains(x, y)) {
        creator.reset();
        return true;
    }
    return true;
}

pub fn dragTo(a: *App, x: i32, y: i32) void {
    const creator = &a.lut_creator;
    const grab = creator.grab orelse return;
    switch (grab) {
        .slider => |i| creator.sliders[i].drag(sliderRect(a, i), x),
        .wheel => |i| creator.wheels[i].drag(wheelRect(a, i), x, y),
        .master => |i| creator.masters[i].drag(masterRect(a, i), x),
        .curve => creator.editor.drag(curveRect(a), creator.curve(), x, y),
        .split => {
            const box = previewRect(a);
            const fit = @import("../layout.zig").fitInside(box, @intCast(@max(1, creator.source_size[0])), @intCast(@max(1, creator.source_size[1])));
            creator.split = std.math.clamp(@as(f32, @floatFromInt(x - fit.x)) / @as(f32, @floatFromInt(@max(1, fit.w))), 0, 1);
        },
    }
}

pub fn release(a: *App) void {
    const creator = &a.lut_creator;
    for (&creator.sliders) |*slider| slider.dragging = false;
    for (&creator.masters) |*slider| slider.dragging = false;
    for (&creator.wheels) |*wheel| wheel.end();
    creator.editor.end();
    creator.grab = null;
}

pub fn scrollBy(a: *App, dy: f32) void {
    const creator = &a.lut_creator;
    creator.scroll = std.math.clamp(creator.scroll - @as(i32, @intFromFloat(dy * 40)), 0, offsetLimit(a));
    creator.bar.show();
}

// --- Keyboard ------------------------------------------------------------------

/// Keys for the name field: Enter saves, Escape stops typing. Returns
/// whether the key was used.
pub fn keyDown(a: *App, code: s.SDL_Keycode, mods: u16) bool {
    const creator = &a.lut_creator;
    if (!creator.naming) return false;
    switch (code) {
        s.SDLK_ESCAPE => creator.naming = false,
        s.SDLK_RETURN, s.SDLK_KP_ENTER => save(a),
        else => {
            const plain = mods & (s.SDL_KMOD_CTRL | s.SDL_KMOD_ALT | s.SDL_KMOD_GUI) == 0;
            if (form.inputKey(&creator.name, code, mods) == .ignored) return plain;
        },
    }
    return true;
}

pub fn text(a: *App, typed: []const u8) void {
    a.lut_creator.name.insert(typed) catch {};
}

// --- Saving --------------------------------------------------------------------

/// The name to save under: what's typed, or "Look".
fn title(a: *const App) []const u8 {
    const typed = std.mem.trim(u8, a.lut_creator.name.value(), " ");
    return if (typed.len == 0) "Look" else typed;
}

/// Writes the look as a .cube in the project's assets folder, and adds it to
/// the project's LUTs, ready for any clip's LUT menu.
pub fn save(a: *App) void {
    const doc = &(a.doc orelse return);
    const allocator = app_mod.allocator;
    const assets = std.fs.path.joinZ(allocator, &.{ doc.dir, "assets" }) catch return;
    defer allocator.free(assets);
    _ = s.SDL_CreateDirectory(assets.ptr);
    // A file name from the title, numbered when it's taken.
    var base: [64]u8 = undefined;
    var n: usize = 0;
    for (title(a)) |b| {
        if (n == base.len) break;
        base[n] = if (std.ascii.isAlphanumeric(b) or b == ' ' or b == '-' or b == '_') b else '_';
        n += 1;
    }
    var number: usize = 1;
    var path: [:0]u8 = undefined;
    while (true) : (number += 1) {
        path = if (number == 1)
            std.fmt.allocPrintSentinel(allocator, "{s}/{s}.cube", .{ assets, base[0..n] }, 0) catch return
        else
            std.fmt.allocPrintSentinel(allocator, "{s}/{s} {d}.cube", .{ assets, base[0..n], number }, 0) catch return;
        if (!s.SDL_GetPathInfo(path.ptr, null)) break;
        allocator.free(path);
    }
    defer allocator.free(path);
    if (!writeTo(a, path)) return a.say(true, "Couldn't save the LUT", .{});
    a.importLut(path);
}

/// Writes the look as a .cube at `path`. Returns whether it was written.
pub fn writeTo(a: *const App, path: [:0]const u8) bool {
    var out: std.Io.Writer.Allocating = .init(app_mod.allocator);
    defer out.deinit();
    grading.writeCube(&out.writer, a.lut_creator.grade(), title(a)) catch return false;
    return s.SDL_SaveFile(path.ptr, out.written().ptr, out.written().len);
}

pub fn exportTo(a: *App, path: [:0]const u8) void {
    if (writeTo(a, path)) a.say(false, "Exported {s}", .{std.fs.path.basename(path)}) else a.say(true, "Couldn't export the LUT", .{});
}
