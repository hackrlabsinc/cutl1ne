//! Sets text media as pictures: Inter, each line centered, at the text's size
//! times a scale, so text stays sharp at any size it's shown. Each thread
//! that sets text keeps its own `Typesetter`, since a font is used by one
//! thread at a time.
const std = @import("std");
const backend = @import("chezui-sdl");
const s = backend.c;
const project = @import("../project/project.zig");

/// FreeType shares state between fonts, so they're opened and closed one at a time.
var fonts_lock: s.SDL_SpinLock = 0;

pub const Typesetter = struct {
    font: ?*s.TTF_Font = null,
    /// The size the font is set to now, in pixels.
    size: f32 = 0,

    pub fn deinit(self: *Typesetter) void {
        const font = self.font orelse return;
        s.SDL_LockSpinlock(&fonts_lock);
        defer s.SDL_UnlockSpinlock(&fonts_lock);
        s.TTF_CloseFont(font);
        self.font = null;
    }

    /// The font at `size` pixels, opened the first time it's needed.
    fn sized(self: *Typesetter, size: f32) ?*s.TTF_Font {
        const font = self.font orelse blk: {
            s.SDL_LockSpinlock(&fonts_lock);
            defer s.SDL_UnlockSpinlock(&fonts_lock);
            const io = s.SDL_IOFromConstMem(backend.default_font.ptr, backend.default_font.len) orelse return null;
            const opened = s.TTF_OpenFontIO(io, true, size) orelse return null;
            s.TTF_SetFontWrapAlignment(opened, s.TTF_HORIZONTAL_ALIGN_CENTER);
            self.font = opened;
            self.size = size;
            break :blk opened;
        };
        if (self.size != size) {
            if (!s.TTF_SetFontSize(font, size)) return null;
            self.size = size;
        }
        return font;
    }

    /// How big `text` is, in pixels, at its size times `scale`. Null when it
    /// has nothing to show.
    pub fn measure(self: *Typesetter, text: project.Text, scale: f32) ?[2]u32 {
        if (text.content.len == 0) return null;
        const font = self.sized(pixelSize(text, scale)) orelse return null;
        var w: c_int = 0;
        var h: c_int = 0;
        if (!s.TTF_GetStringSizeWrapped(font, text.content.ptr, text.content.len, 0, &w, &h)) return null;
        if (w <= 0 or h <= 0) return null;
        return .{ @intCast(w), @intCast(h) };
    }

    /// How wide `part` of `text`'s words is, on one line, at its size times `scale`.
    pub fn width(self: *Typesetter, text: project.Text, scale: f32, part: []const u8) f32 {
        if (part.len == 0) return 0;
        const font = self.sized(pixelSize(text, scale)) orelse return 0;
        var w: c_int = 0;
        var h: c_int = 0;
        if (!s.TTF_GetStringSize(font, part.ptr, part.len, &w, &h)) return 0;
        return @floatFromInt(w);
    }

    /// Sets `text` at its size times `scale` into `pixels`, as RGBA, growing
    /// it as needed. Returns the picture's size, or null when there's nothing to show.
    pub fn render(self: *Typesetter, allocator: std.mem.Allocator, text: project.Text, scale: f32, pixels: *[]u8) ?[2]u32 {
        if (text.content.len == 0) return null;
        const font = self.sized(pixelSize(text, scale)) orelse return null;
        const color = s.SDL_Color{ .r = @truncate(text.color >> 16), .g = @truncate(text.color >> 8), .b = @truncate(text.color), .a = 255 };
        const surface = s.TTF_RenderText_Blended_Wrapped(font, text.content.ptr, text.content.len, color, 0) orelse return null;
        defer s.SDL_DestroySurface(surface);
        const rgba = s.SDL_ConvertSurface(surface, s.SDL_PIXELFORMAT_RGBA32) orelse return null;
        defer s.SDL_DestroySurface(rgba);
        const w: usize = @intCast(rgba.*.w);
        const h: usize = @intCast(rgba.*.h);
        if (w == 0 or h == 0) return null;
        if (pixels.len < w * h * 4) {
            allocator.free(pixels.*);
            pixels.* = allocator.alloc(u8, w * h * 4) catch {
                pixels.* = &.{};
                return null;
            };
        }
        const pitch: usize = @intCast(rgba.*.pitch);
        const source: [*]const u8 = @ptrCast(rgba.*.pixels orelse return null);
        for (0..h) |y| @memcpy(pixels.*[y * w * 4 ..][0 .. w * 4], source[y * pitch ..][0 .. w * 4]);
        return .{ @intCast(w), @intCast(h) };
    }
};

fn pixelSize(text: project.Text, scale: f32) f32 {
    return @max(1, text.size * scale);
}

test "text is set at its size, and scales with it" {
    if (s.TTF_WasInit() == 0 and !s.TTF_Init()) return error.SkipZigTest;
    var setter = Typesetter{};
    defer setter.deinit();
    var content = "Title\nSecond line".*;
    const text = project.Text{ .content = &content, .size = 40, .color = 0xff0000 };
    const full = setter.measure(text, 1).?;
    const half = setter.measure(text, 0.5).?;
    // Two lines, each about the size tall.
    try std.testing.expect(full[1] >= 80 and full[1] <= 110);
    try std.testing.expect(@abs(@as(i32, @intCast(half[0])) * 2 - @as(i32, @intCast(full[0]))) <= 4);
    var pixels: []u8 = &.{};
    defer std.testing.allocator.free(pixels);
    const size = setter.render(std.testing.allocator, text, 1, &pixels).?;
    try std.testing.expectEqual(full, size);
    // Some pixels are the text's red, and the rest see-through.
    var red = false;
    var clear = false;
    var i: usize = 0;
    while (i < size[0] * size[1] * 4) : (i += 4) {
        if (pixels[i + 3] == 255 and pixels[i] == 255 and pixels[i + 1] == 0) red = true;
        if (pixels[i + 3] == 0) clear = true;
    }
    try std.testing.expect(red and clear);
    var empty = "".*;
    try std.testing.expect(setter.measure(.{ .content = &empty }, 1) == null);
}
