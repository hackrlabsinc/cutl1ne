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
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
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

/// The shell command that opens `file` with `cmd`, in a terminal when it
/// needs one. The caller frees it.
pub fn shellCommand(allocator: std.mem.Allocator, cmd: []const u8, file: []const u8, term: ?[]const u8) ![:0]u8 {
    const quoted = try quote(allocator, file);
    defer allocator.free(quoted);
    if (needsTerminal(cmd)) {
        const run = term orelse return error.NoTerminal;
        const inner = try std.fmt.allocPrint(allocator, "{s} {s}", .{ cmd, quoted });
        defer allocator.free(inner);
        const inner_quoted = try quote(allocator, inner);
        defer allocator.free(inner_quoted);
        return std.fmt.allocPrintSentinel(allocator, "exec {s} sh -c {s}", .{ run, inner_quoted }, 0);
    }
    return std.fmt.allocPrintSentinel(allocator, "exec {s} {s}", .{ cmd, quoted }, 0);
}

/// Single-quotes `text` for sh. The caller frees it.
fn quote(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (text) |b| if (b == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, b);
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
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
    const a = std.testing.allocator;
    const plain = try shellCommand(a, "code --wait", "/p/it's.c1", null);
    defer a.free(plain);
    try std.testing.expectEqualStrings("exec code --wait '/p/it'\\''s.c1'", plain);
    const terminal_command = try shellCommand(a, "nvim", "/p/a b.c1", "foot");
    defer a.free(terminal_command);
    try std.testing.expectEqualStrings("exec foot sh -c 'nvim '\\''/p/a b.c1'\\'''", terminal_command);
    try std.testing.expectError(error.NoTerminal, shellCommand(a, "hx", "/p.c1", null));
    // Paths of any length.
    const long_path = try a.alloc(u8, 10_000);
    defer a.free(long_path);
    @memset(long_path, 'x');
    const long = try shellCommand(a, "nvim", long_path, "foot");
    defer a.free(long);
    try std.testing.expect(long.len > 10_000);
}
