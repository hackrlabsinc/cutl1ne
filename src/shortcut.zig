//! The modifier for editor shortcuts and how hints name it: Command on macOS,
//! Control elsewhere.
const builtin = @import("builtin");
const s = @import("chezui-sdl").c;

const mac = builtin.os.tag == .macos;

pub const modifier = if (mac) s.SDL_KMOD_GUI else s.SDL_KMOD_CTRL;

/// The modifier's key cap.
pub const cap: [:0]const u8 = if (mac) "⌘" else "Ctrl";

/// A shortcut written for prose, such as "⌘⇧E" or "Ctrl+Shift+E".
pub inline fn name(comptime shift: bool, comptime key: []const u8) [:0]const u8 {
    if (mac) return "⌘" ++ (if (shift) "⇧" else "") ++ key;
    return "Ctrl+" ++ (if (shift) "Shift+" else "") ++ key;
}
