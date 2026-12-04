//! Code editor mode: opens the project file in the user's editor. The editor
//! keeps running on its own; cutl1ne reloads the project whenever it's saved.
const std = @import("std");

/// Editors that run inside a terminal and need one opened for them.
const terminal_editors = [_][]const u8{ "vi", "vim", "nvim", "nano", "hx", "helix", "micro", "kak", "emacs", "ne", "joe", "mg" };

/// Terminal emulators to try, with the arguments that run a command in them.
const terminals = [_]struct { name: []const u8, run: []const u8 }{
    .{ .name = "foot", .run = "foot" },
    .{ .name = "ghostty", .run = "ghostty -e" },
    .{ .name = "kitty", .run = "kitty" },
    .{ .name = "alacritty", .run = "alacritty -e" },
    .{ .name = "wezterm", .run = "wezterm start --" },
    .{ .name = "gnome-terminal", .run = "gnome-terminal --" },
    .{ .name = "konsole", .run = "konsole -e" },
    .{ .name = "xterm", .run = "xterm -e" },
};

/// Where the chosen editor command is kept: `$XDG_CONFIG_HOME/cutl1ne/editor`.
pub fn settingsPath(buffer: []u8) ?[:0]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |dir| return std.fmt.bufPrintSentinel(buffer, "{s}/cutl1ne/editor", .{std.mem.span(dir)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buffer, "{s}/.config/cutl1ne/editor", .{std.mem.span(home)}, 0) catch null;
}

/// The editor command: `saved` when set, otherwise $VISUAL, $EDITOR, or the
/// desktop's default application for the file.
pub fn command(saved: ?[]const u8) []const u8 {
    if (saved) |text| {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len > 0) return trimmed;
    }
    inline for (.{ "VISUAL", "EDITOR" }) |name| if (std.c.getenv(name)) |value| {
        const v = std.mem.span(value);
        if (v.len > 0) return v;
    };
    return default_opener;
}

/// Opens a file with the desktop's default application for it. macOS has no
/// type registered for .c1 files, so `-t` picks the default text editor.
const default_opener = switch (@import("builtin").os.tag) {
    .macos => "open -t",
    else => "xdg-open",
};

/// The program name of a command, such as "nvim" for "nvim -O".
pub fn program(cmd: []const u8) []const u8 {
    const first = std.mem.sliceTo(std.mem.trim(u8, cmd, " "), ' ');
    return std.fs.path.basename(first);
}

pub fn needsTerminal(cmd: []const u8) bool {
    const name = program(cmd);
    for (terminal_editors) |editor| if (std.mem.eql(u8, name, editor)) return true;
    return std.mem.indexOf(u8, cmd, " -nw") != null;
}

fn onPath(name: []const u8, path_env: []const u8) bool {
    var dirs = std.mem.splitScalar(u8, path_env, ':');
    var buffer: [1024]u8 = undefined;
    while (dirs.next()) |dir| {
        const full = std.fmt.bufPrintSentinel(&buffer, "{s}/{s}", .{ dir, name }, 0) catch continue;
        if (std.c.access(full, std.c.X_OK) == 0) return true;
    }
    return false;
}

/// The terminal to run terminal editors in: $TERMINAL, or the first installed one.
pub fn terminal(path_env: []const u8) ?[]const u8 {
    if (std.c.getenv("TERMINAL")) |t| {
        const name = std.mem.span(t);
        for (terminals) |known| if (std.mem.eql(u8, std.fs.path.basename(name), known.name)) return known.run;
        if (name.len > 0) return name;
    }
    for (terminals) |known| if (onPath(known.name, path_env)) return known.run;
    return null;
}

/// The shell command that opens `file` with `cmd`, in a terminal when it needs one.
pub fn shellCommand(buffer: []u8, cmd: []const u8, file: []const u8, term: ?[]const u8) ![:0]const u8 {
    var quoted_buffer: [2048]u8 = undefined;
    const quoted = try quote(&quoted_buffer, file);
    if (needsTerminal(cmd)) {
        const run = term orelse return error.NoTerminal;
        var inner_buffer: [2560]u8 = undefined;
        const inner = try std.fmt.bufPrint(&inner_buffer, "{s} {s}", .{ cmd, quoted });
        var inner_quoted: [3072]u8 = undefined;
        return std.fmt.bufPrintSentinel(buffer, "exec {s} sh -c {s}", .{ run, try quote(&inner_quoted, inner) }, 0);
    }
    return std.fmt.bufPrintSentinel(buffer, "exec {s} {s}", .{ cmd, quoted }, 0);
}

/// Single-quotes `text` for sh.
fn quote(buffer: []u8, text: []const u8) ![]const u8 {
    var n: usize = 0;
    const put = struct {
        fn f(b: []u8, i: *usize, bytes: []const u8) !void {
            if (i.* + bytes.len > b.len) return error.NoSpaceLeft;
            @memcpy(b[i.*..][0..bytes.len], bytes);
            i.* += bytes.len;
        }
    }.f;
    try put(buffer, &n, "'");
    for (text) |b| if (b == '\'') try put(buffer, &n, "'\\''") else try put(buffer, &n, &.{b});
    try put(buffer, &n, "'");
    return buffer[0..n];
}

/// Runs `sh -c script` fully detached: in its own session, reparented to init, so
/// closing cutl1ne leaves the editor open and no zombie is left behind.
pub fn spawn(script: [:0]const u8) !void {
    const child = std.c.fork();
    if (child < 0) return error.SpawnFailed;
    if (child == 0) {
        _ = std.c.setsid();
        if (std.c.fork() == 0) {
            const argv = [_:null]?[*:0]const u8{ "sh", "-c", script.ptr };
            _ = std.c.execve("/bin/sh", &argv, std.c.environ);
        }
        std.c._exit(0);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(child, &status, 0);
}

test "commands come from settings, then the environment" {
    try std.testing.expectEqualStrings("zed --wait", command("  zed --wait\n"));
    try std.testing.expectEqualStrings("nvim", program("/usr/bin/nvim -O"));
    try std.testing.expect(needsTerminal("nvim") and needsTerminal("emacs -nw") and !needsTerminal("code --wait"));
}

test "terminal editors open inside a terminal, quoted for sh" {
    var buffer: [4096]u8 = undefined;
    try std.testing.expectEqualStrings("exec code --wait '/p/it'\\''s.c1'", try shellCommand(&buffer, "code --wait", "/p/it's.c1", null));
    try std.testing.expectEqualStrings("exec foot sh -c 'nvim '\\''/p/a b.c1'\\'''", try shellCommand(&buffer, "nvim", "/p/a b.c1", "foot"));
    try std.testing.expectError(error.NoTerminal, shellCommand(&buffer, "hx", "/p.c1", null));
}
