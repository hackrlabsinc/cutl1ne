//! Keyboard shortcuts people can change: each action has up to two key
//! combinations. Keys that move around the editor, such as Tab, the arrows,
//! Enter, and Escape, stay fixed so the keyboard always works; see `reserved`.
const std = @import("std");
const builtin = @import("builtin");
const s = @import("chezui-sdl").c;

const mac = builtin.os.tag == .macos;

/// A key with modifiers. `primary` is Command on macOS and Control elsewhere.
pub const Binding = struct {
    key: s.SDL_Keycode,
    primary: bool = false,
    shift: bool = false,
    alt: bool = false,

    /// The binding for a key pressed with `mods`.
    pub fn of(key: s.SDL_Keycode, mods: u16) Binding {
        const primary_mod: u16 = if (mac) s.SDL_KMOD_GUI else s.SDL_KMOD_CTRL;
        return .{ .key = key, .primary = mods & primary_mod != 0, .shift = mods & s.SDL_KMOD_SHIFT != 0, .alt = mods & s.SDL_KMOD_ALT != 0 };
    }

    pub fn eql(a: Binding, b: Binding) bool {
        return a.key == b.key and a.primary == b.primary and a.shift == b.shift and a.alt == b.alt;
    }

    /// Writes the binding as people read it, such as "Ctrl+Shift+E" or "⌘⇧E".
    pub fn format(self: Binding, buffer: []u8) []const u8 {
        var name_buffer: [16]u8 = undefined;
        const key_name = keyName(&name_buffer, self.key);
        if (mac) return std.fmt.bufPrint(buffer, "{s}{s}{s}{s}", .{
            if (self.alt) "⌥" else "",
            if (self.shift) "⇧" else "",
            if (self.primary) "⌘" else "",
            key_name,
        }) catch "";
        return std.fmt.bufPrint(buffer, "{s}{s}{s}{s}", .{
            if (self.primary) "Ctrl+" else "",
            if (self.alt) "Alt+" else "",
            if (self.shift) "Shift+" else "",
            key_name,
        }) catch "";
    }

    /// Each key of the binding for key caps: modifiers, then the key.
    pub fn caps(self: Binding, names: *[4][:0]const u8, key_buffer: *[16]u8) []const [:0]const u8 {
        var n: usize = 0;
        if (self.primary) {
            names[n] = if (mac) "⌘" else "Ctrl";
            n += 1;
        }
        if (self.alt) {
            names[n] = if (mac) "⌥" else "Alt";
            n += 1;
        }
        if (self.shift) {
            names[n] = if (mac) "⇧" else "Shift";
            n += 1;
        }
        // Named keys come back as constants, so copy the name to end it with a zero.
        var name_buffer: [16]u8 = undefined;
        const key_name = keyName(&name_buffer, self.key);
        const len = @min(key_name.len, key_buffer.len - 1);
        @memcpy(key_buffer[0..len], key_name[0..len]);
        key_buffer[len] = 0;
        names[n] = key_buffer[0..len :0];
        return names[0 .. n + 1];
    }

    /// Writes the binding for the settings file: the same on every system,
    /// with "Ctrl" for the primary modifier.
    pub fn store(self: Binding, buffer: []u8) []const u8 {
        var name_buffer: [16]u8 = undefined;
        return std.fmt.bufPrint(buffer, "{s}{s}{s}{s}", .{
            if (self.primary) "Ctrl+" else "",
            if (self.alt) "Alt+" else "",
            if (self.shift) "Shift+" else "",
            keyName(&name_buffer, self.key),
        }) catch "";
    }

    /// Reads a binding such as "Ctrl+Shift+E". "Cmd" and "Primary" mean Ctrl too.
    pub fn parse(text: []const u8) ?Binding {
        var result = Binding{ .key = 0 };
        var rest = std.mem.trim(u8, text, " \t\r");
        while (true) {
            // A lone "+" is the plus key, not a separator.
            const plus = std.mem.indexOfScalar(u8, rest, '+') orelse break;
            if (plus == 0) break;
            const modifier = rest[0..plus];
            if (eqlAny(modifier, &.{ "Ctrl", "Cmd", "Primary" })) {
                result.primary = true;
            } else if (eqlAny(modifier, &.{"Shift"})) {
                result.shift = true;
            } else if (eqlAny(modifier, &.{ "Alt", "Option" })) {
                result.alt = true;
            } else break;
            rest = rest[plus + 1 ..];
        }
        result.key = keyFromName(rest) orelse return null;
        return result;
    }
};

fn eqlAny(text: []const u8, options: []const []const u8) bool {
    for (options) |option| if (std.ascii.eqlIgnoreCase(text, option)) return true;
    return false;
}

const named_keys = [_]struct { key: s.SDL_Keycode, name: []const u8 }{
    .{ .key = s.SDLK_SPACE, .name = "Space" },
    .{ .key = s.SDLK_RETURN, .name = "Enter" },
    .{ .key = s.SDLK_ESCAPE, .name = "Escape" },
    .{ .key = s.SDLK_TAB, .name = "Tab" },
    .{ .key = s.SDLK_BACKSPACE, .name = "Backspace" },
    .{ .key = s.SDLK_DELETE, .name = "Delete" },
    .{ .key = s.SDLK_INSERT, .name = "Insert" },
    .{ .key = s.SDLK_HOME, .name = "Home" },
    .{ .key = s.SDLK_END, .name = "End" },
    .{ .key = s.SDLK_PAGEUP, .name = "PageUp" },
    .{ .key = s.SDLK_PAGEDOWN, .name = "PageDown" },
    .{ .key = s.SDLK_LEFT, .name = "Left" },
    .{ .key = s.SDLK_RIGHT, .name = "Right" },
    .{ .key = s.SDLK_UP, .name = "Up" },
    .{ .key = s.SDLK_DOWN, .name = "Down" },
    .{ .key = s.SDLK_KP_PLUS, .name = "Keypad+" },
    .{ .key = s.SDLK_KP_MINUS, .name = "Keypad-" },
    .{ .key = s.SDLK_KP_ENTER, .name = "KeypadEnter" },
    .{ .key = s.SDLK_APPLICATION, .name = "Menu" },
};

/// A key's name: printable keys as their character, others by name, such as "F5".
pub fn keyName(buffer: []u8, key: s.SDL_Keycode) []const u8 {
    for (named_keys) |entry| if (entry.key == key) return entry.name;
    if (key >= s.SDLK_F1 and key <= s.SDLK_F12) return std.fmt.bufPrint(buffer, "F{d}", .{key - s.SDLK_F1 + 1}) catch "?";
    if (key > 0x20 and key < 0x7f) {
        buffer[0] = std.ascii.toUpper(@intCast(key));
        return buffer[0..1];
    }
    return std.fmt.bufPrint(buffer, "Key{d}", .{key}) catch "?";
}

fn keyFromName(name: []const u8) ?s.SDL_Keycode {
    if (name.len == 0) return null;
    for (named_keys) |entry| if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.key;
    if (name.len >= 2 and (name[0] == 'F' or name[0] == 'f')) {
        const n = std.fmt.parseInt(u32, name[1..], 10) catch 0;
        if (n >= 1 and n <= 12) return s.SDLK_F1 + n - 1;
    }
    if (name.len == 1 and name[0] > 0x20 and name[0] < 0x7f) return std.ascii.toLower(name[0]);
    if (std.mem.startsWith(u8, name, "Key")) return std.fmt.parseInt(s.SDL_Keycode, name[3..], 10) catch null;
    return null;
}

/// Keys that move around the editor and can't be given to an action.
pub fn reserved(b: Binding) bool {
    if (b.primary or b.alt) return false;
    return switch (b.key) {
        s.SDLK_TAB, s.SDLK_F6, s.SDLK_RETURN, s.SDLK_KP_ENTER, s.SDLK_ESCAPE, s.SDLK_APPLICATION => true,
        s.SDLK_UP, s.SDLK_DOWN, s.SDLK_LEFT, s.SDLK_RIGHT, s.SDLK_HOME, s.SDLK_END, s.SDLK_PAGEUP, s.SDLK_PAGEDOWN => true,
        s.SDLK_F10 => b.shift,
        else => false,
    };
}

pub const Group = enum {
    project,
    editing,
    playback,
    timeline,
    panels,

    pub fn label(self: Group) [:0]const u8 {
        return switch (self) {
            .project => "Project",
            .editing => "Editing",
            .playback => "Playback",
            .timeline => "Timeline",
            .panels => "Panels",
        };
    }
};

pub const Action = enum {
    new_project,
    open_project,
    import,
    new_text,
    export_panel,
    edit_as_code,
    settings,
    undo,
    redo,
    cut,
    delete,
    unlink,
    play_pause,
    play_backward,
    pause,
    play_forward,
    jump_back,
    jump_forward,
    clip_slower,
    clip_faster,
    zoom_in,
    zoom_out,
    dock_left,
    dock_right,
    dock_top,
    dock_bottom,
    hide_panel,
    panel_window,
    panels_menu,

    pub fn label(self: Action) [:0]const u8 {
        return switch (self) {
            .new_project => "New project",
            .open_project => "Open project",
            .import => "Import files",
            .new_text => "New text",
            .export_panel => "Export",
            .edit_as_code => "Edit as code",
            .settings => "Settings",
            .undo => "Undo",
            .redo => "Redo",
            .cut => "Cut at playhead",
            .delete => "Delete selection",
            .unlink => "Unlink picture and sound",
            .play_pause => "Play or pause",
            .play_backward => "Play backward",
            .pause => "Pause",
            .play_forward => "Play forward",
            .jump_back => "Jump back",
            .jump_forward => "Jump forward",
            .clip_slower => "Slow down clip",
            .clip_faster => "Speed up clip",
            .zoom_in => "Zoom in",
            .zoom_out => "Zoom out",
            .dock_left => "Dock panel left",
            .dock_right => "Dock panel right",
            .dock_top => "Dock panel top",
            .dock_bottom => "Dock panel bottom",
            .hide_panel => "Hide panel",
            .panel_window => "Move panel to its own window or back",
            .panels_menu => "Show or hide panels",
        };
    }

    pub fn group(self: Action) Group {
        return switch (self) {
            .new_project, .open_project, .import, .new_text, .export_panel, .edit_as_code, .settings => .project,
            .undo, .redo, .cut, .delete, .unlink => .editing,
            .play_pause, .play_backward, .pause, .play_forward, .jump_back, .jump_forward => .playback,
            .clip_slower, .clip_faster, .zoom_in, .zoom_out => .timeline,
            .dock_left, .dock_right, .dock_top, .dock_bottom, .hide_panel, .panel_window, .panels_menu => .panels,
        };
    }

    /// The bindings an action starts with.
    pub fn defaults(self: Action) Slots {
        const k = struct {
            fn primary(key: s.SDL_Keycode) Binding {
                return .{ .key = key, .primary = true };
            }
            fn plain(key: s.SDL_Keycode) Binding {
                return .{ .key = key };
            }
        };
        return switch (self) {
            .new_project => .{ k.primary(s.SDLK_N), null },
            .open_project => .{ k.primary(s.SDLK_O), null },
            .import => .{ k.primary(s.SDLK_I), null },
            .new_text => .{ k.primary(s.SDLK_T), null },
            .export_panel => .{ k.primary(s.SDLK_E), null },
            .edit_as_code => .{ .{ .key = s.SDLK_E, .primary = true, .shift = true }, null },
            .settings => .{ k.primary(s.SDLK_COMMA), null },
            .undo => .{ k.primary(s.SDLK_Z), null },
            .redo => .{ .{ .key = s.SDLK_Z, .primary = true, .shift = true }, k.primary(s.SDLK_Y) },
            .cut => .{ k.plain(s.SDLK_S), null },
            .delete => .{ k.plain(s.SDLK_DELETE), k.plain(s.SDLK_BACKSPACE) },
            .unlink => .{ k.primary(s.SDLK_L), null },
            .play_pause => .{ k.plain(s.SDLK_SPACE), null },
            .play_backward => .{ k.plain(s.SDLK_J), null },
            .pause => .{ k.plain(s.SDLK_K), null },
            .play_forward => .{ k.plain(s.SDLK_L), null },
            .jump_back => .{ .{ .key = s.SDLK_LEFT, .alt = true }, null },
            .jump_forward => .{ .{ .key = s.SDLK_RIGHT, .alt = true }, null },
            .clip_slower => .{ .{ .key = s.SDLK_LEFTBRACKET, .shift = true }, null },
            .clip_faster => .{ .{ .key = s.SDLK_RIGHTBRACKET, .shift = true }, null },
            .zoom_in => .{ k.plain(s.SDLK_EQUALS), k.plain(s.SDLK_KP_PLUS) },
            .zoom_out => .{ k.plain(s.SDLK_MINUS), k.plain(s.SDLK_KP_MINUS) },
            .dock_left => .{ .{ .key = s.SDLK_LEFT, .alt = true, .shift = true }, null },
            .dock_right => .{ .{ .key = s.SDLK_RIGHT, .alt = true, .shift = true }, null },
            .dock_top => .{ .{ .key = s.SDLK_UP, .alt = true, .shift = true }, null },
            .dock_bottom => .{ .{ .key = s.SDLK_DOWN, .alt = true, .shift = true }, null },
            .hide_panel => .{ .{ .key = s.SDLK_H, .alt = true, .shift = true }, null },
            .panel_window => .{ .{ .key = s.SDLK_W, .alt = true, .shift = true }, null },
            .panels_menu => .{ .{ .key = s.SDLK_P, .alt = true, .shift = true }, null },
        };
    }
};

pub const Slots = [2]?Binding;

pub const Keymap = struct {
    slots: std.EnumArray(Action, Slots) = defaultSlots(),

    fn defaultSlots() std.EnumArray(Action, Slots) {
        var result = std.EnumArray(Action, Slots).initUndefined();
        for (std.enums.values(Action)) |a| result.set(a, a.defaults());
        return result;
    }

    /// The action a key press runs, if any.
    pub fn action(self: *const Keymap, b: Binding) ?Action {
        for (std.enums.values(Action)) |a| for (self.slots.get(a)) |slot| {
            if (slot) |bound| if (bound.eql(b)) return a;
        };
        return null;
    }

    /// The first binding of `a`, for hints such as a button's tooltip.
    pub fn first(self: *const Keymap, a: Action) ?Binding {
        const slots = self.slots.get(a);
        return slots[0] orelse slots[1];
    }

    pub const Change = union(enum) {
        set,
        /// The keys move from another action, which loses them.
        moved: Action,
        reserved,
    };

    /// Gives `a` the binding `b` in `slot`, taking it from any other action.
    pub fn bind(self: *Keymap, a: Action, slot: usize, b: Binding) Change {
        if (reserved(b)) return .reserved;
        var result: Change = .set;
        for (std.enums.values(Action)) |other| {
            const slots = self.slots.getPtr(other);
            for (slots, 0..) |*existing, i| {
                if (other == a and i == slot) continue;
                const bound = existing.* orelse continue;
                if (!bound.eql(b)) continue;
                existing.* = null;
                if (other != a) result = .{ .moved = other };
            }
        }
        self.slots.getPtr(a)[slot] = b;
        return result;
    }

    pub fn clear(self: *Keymap, a: Action, slot: usize) void {
        self.slots.getPtr(a)[slot] = null;
    }

    pub fn reset(self: *Keymap, a: Action) void {
        // Taking back defaults another action now uses would leave two actions on one key.
        for (Action.defaults(a), 0..) |default, i| {
            if (default) |b| _ = self.bind(a, i, b) else self.clear(a, i);
        }
    }

    pub fn resetAll(self: *Keymap) void {
        self.* = .{};
    }

    pub fn isDefault(self: *const Keymap, a: Action) bool {
        const slots = self.slots.get(a);
        const defaults = a.defaults();
        for (slots, defaults) |x, y| {
            if ((x == null) != (y == null)) return false;
            if (x) |b| if (!b.eql(y.?)) return false;
        }
        return true;
    }
};

test "bindings read and write the same everywhere" {
    const b = Binding.parse("Ctrl+Shift+E").?;
    try std.testing.expect(b.primary and b.shift and !b.alt and b.key == s.SDLK_E);
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Shift+E", b.store(&buffer));
    try std.testing.expect(Binding.parse("cmd+,").?.eql(.{ .key = s.SDLK_COMMA, .primary = true }));
    try std.testing.expect(Binding.parse("Shift+]").?.eql(.{ .key = s.SDLK_RIGHTBRACKET, .shift = true }));
    try std.testing.expect(Binding.parse("Keypad+").?.eql(.{ .key = s.SDLK_KP_PLUS }));
    try std.testing.expect(Binding.parse("+").?.eql(.{ .key = '+' }));
    try std.testing.expect(Binding.parse("Alt+F5").?.eql(.{ .key = s.SDLK_F5, .alt = true }));
    try std.testing.expect(Binding.parse("Ctrl+") == null);
    try std.testing.expect(Binding.parse("Hyper+X") == null);
}

test "key caps name each key, named keys included" {
    var names: [4][:0]const u8 = undefined;
    var key_buffer: [16]u8 = undefined;
    const caps = (Binding{ .key = s.SDLK_DELETE, .shift = true }).caps(&names, &key_buffer);
    try std.testing.expectEqual(@as(usize, 2), caps.len);
    try std.testing.expectEqualStrings("Delete", caps[1]);
}

test "binding a key moves it from the action that had it, and navigation keys stay fixed" {
    var keymap = Keymap{};
    try std.testing.expectEqual(Action.cut, keymap.action(.{ .key = s.SDLK_S }).?);
    try std.testing.expectEqual(Action.redo, keymap.action(.{ .key = s.SDLK_Y, .primary = true }).?);
    const change = keymap.bind(.play_pause, 1, .{ .key = s.SDLK_S });
    try std.testing.expectEqual(Action.cut, change.moved);
    try std.testing.expectEqual(Action.play_pause, keymap.action(.{ .key = s.SDLK_S }).?);
    try std.testing.expect(keymap.slots.get(.cut)[0] == null);
    try std.testing.expect(!keymap.isDefault(.cut));
    try std.testing.expectEqual(Keymap.Change.reserved, keymap.bind(.cut, 0, .{ .key = s.SDLK_TAB }));
    keymap.reset(.cut);
    try std.testing.expectEqual(Action.cut, keymap.action(.{ .key = s.SDLK_S }).?);
    try std.testing.expect(keymap.slots.get(.play_pause)[1] == null);
    keymap.resetAll();
    try std.testing.expect(keymap.isDefault(.play_pause));
}

test "every default binding is distinct and allowed" {
    const keymap = Keymap{};
    for (std.enums.values(Action)) |a| for (keymap.slots.get(a)) |slot| {
        const b = slot orelse continue;
        try std.testing.expect(!reserved(b));
        try std.testing.expectEqual(a, keymap.action(b).?);
    };
}
