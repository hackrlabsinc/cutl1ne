//! Keyboard handling and small drawing helpers shared by the settings window
//! and the export panel, for the ChezUI controls they lay out in rows:
//! selects, number fields, text inputs, and buttons.
const std = @import("std");
const ui = @import("chezui");
const s = @import("chezui-sdl").c;
const shortcut = @import("../shortcut.zig");

/// What a key did to a control.
pub const Outcome = enum {
    /// Not a key the control uses; it may move focus or run a shortcut.
    ignored,
    /// The control used the key, without a new value.
    handled,
    /// The control has a new value to save.
    changed,
    /// Enter in a text field.
    submit,
};

pub fn activates(code: s.SDL_Keycode) bool {
    return code == s.SDLK_RETURN or code == s.SDLK_KP_ENTER or code == s.SDLK_SPACE;
}

/// A select opens with Enter, Space, or Down; open, it takes every key until
/// it closes, so arrows choose options rather than moving focus.
pub fn selectKey(select: *ui.Select, code: s.SDL_Keycode) Outcome {
    if (!select.opened) {
        if (!activates(code) and code != s.SDLK_DOWN) return .ignored;
        select.open();
        return .handled;
    }
    switch (code) {
        s.SDLK_UP, s.SDLK_DOWN => select.move(code == s.SDLK_DOWN),
        s.SDLK_HOME, s.SDLK_END => select.edge(code == s.SDLK_END),
        s.SDLK_RETURN, s.SDLK_KP_ENTER, s.SDLK_SPACE => return if (select.commit(select.active)) .changed else .handled,
        s.SDLK_TAB => {
            select.cancel();
            return .ignored;
        },
        else => select.cancel(),
    }
    return .handled;
}

/// Up and Down step a number field; Enter keeps what was typed.
pub fn numberKey(field: *ui.NumberField, code: s.SDL_Keycode, mods: u16) Outcome {
    const shift = mods & s.SDL_KMOD_SHIFT != 0;
    switch (code) {
        s.SDLK_UP, s.SDLK_DOWN => field.adjust(code == s.SDLK_UP),
        s.SDLK_RETURN, s.SDLK_KP_ENTER => field.commit(),
        s.SDLK_BACKSPACE, s.SDLK_DELETE => {
            field.editor.erase(code == s.SDLK_BACKSPACE);
            return .handled;
        },
        s.SDLK_LEFT, s.SDLK_RIGHT => {
            field.editor.step(code == s.SDLK_RIGHT, shift, false);
            return .handled;
        },
        s.SDLK_HOME, s.SDLK_END => {
            field.editor.edge(code == s.SDLK_END, shift, true);
            return .handled;
        },
        else => return .ignored,
    }
    return .changed;
}

/// Editing keys for a one-line text field, with the system clipboard.
pub fn inputKey(field: anytype, code: s.SDL_Keycode, mods: u16) Outcome {
    const shift = mods & s.SDL_KMOD_SHIFT != 0;
    const word = mods & (s.SDL_KMOD_CTRL | s.SDL_KMOD_ALT) != 0;
    const command = mods & shortcut.modifier != 0;
    switch (code) {
        s.SDLK_RETURN, s.SDLK_KP_ENTER => return .submit,
        s.SDLK_BACKSPACE, s.SDLK_DELETE => {
            if (word and field.selection() == null) field.eraseWord(code == s.SDLK_BACKSPACE) else field.erase(code == s.SDLK_BACKSPACE);
            return .changed;
        },
        s.SDLK_LEFT, s.SDLK_RIGHT => field.step(code == s.SDLK_RIGHT, shift, word),
        s.SDLK_HOME, s.SDLK_END => field.edge(code == s.SDLK_END, shift, true),
        s.SDLK_A => if (command) field.selectAll() else return .ignored,
        s.SDLK_C, s.SDLK_X => {
            if (!command) return .ignored;
            copy(field.selectedText());
            if (code == s.SDLK_X and field.deleteSelection()) return .changed;
        },
        s.SDLK_V => {
            if (!command) return .ignored;
            const text = s.SDL_GetClipboardText() orelse return .handled;
            defer s.SDL_free(text);
            field.insert(std.mem.span(text)) catch {};
            return .changed;
        },
        else => return .ignored,
    }
    return .handled;
}

fn copy(text: []const u8) void {
    if (text.len == 0) return;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(std.heap.c_allocator);
    buffer.appendSlice(std.heap.c_allocator, text) catch return;
    buffer.append(std.heap.c_allocator, 0) catch return;
    _ = s.SDL_SetClipboardText(buffer.items[0 .. buffer.items.len - 1 :0].ptr);
}

/// The ring around a focused control, as ChezUI draws its own.
pub fn focusRing(c: anytype, r: ui.Rect, radius: i32, t: ui.Theme) void {
    c.rounded(.{ .x = r.x - 2, .y = r.y - 2, .w = r.w + 4, .h = r.h + 4 }, radius + 2, t.ring);
}

/// A field's background with a path inside, for paths chosen with a button
/// rather than typed. Long paths keep their end, which names the file.
pub fn pathBox(c: anytype, r: ui.Rect, path: []const u8, t: ui.Theme) void {
    c.rounded(r, 8, t.background);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    c.text(r.x + 12, r.y + @divTrunc(r.h - 18, 2), fitPath(c, path, r.w - 24, &buffer), t.ink);
}

/// `path` with the home folder as "~", and its start cut to fit `width` behind "…".
pub fn fitPath(c: anytype, path: []const u8, width: i32, buffer: []u8) []const u8 {
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "";
    var home_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const short = if (home.len > 1 and std.mem.startsWith(u8, path, home) and (path.len == home.len or path[home.len] == '/'))
        std.fmt.bufPrint(&home_buffer, "~{s}", .{path[home.len..]}) catch path
    else
        path;
    if (c.measure(short) <= width) return std.fmt.bufPrint(buffer, "{s}", .{short}) catch short;
    // The fewest bytes to drop from the start, found by halving.
    var low: usize = 0;
    var high = short.len;
    var tail_buffer: [std.fs.max_path_bytes + 4]u8 = undefined;
    while (low < high) {
        const mid = low + (high - low) / 2;
        var start = mid;
        while (start < short.len and short[start] & 0xc0 == 0x80) start += 1;
        const candidate = std.fmt.bufPrint(&tail_buffer, "…{s}", .{short[start..]}) catch short;
        if (c.measure(candidate) <= width) high = mid else low = mid + 1;
    }
    var start = low;
    while (start < short.len and short[start] & 0xc0 == 0x80) start += 1;
    return std.fmt.bufPrint(buffer, "…{s}", .{short[start..]}) catch short;
}
