//! Preferences that apply across projects: appearance, the code editor, what
//! new projects start with, keyboard shortcuts, and saved panel layouts. They
//! live in one plain-text file of `key = value` lines, which only holds what
//! differs from the defaults.
const std = @import("std");
const model = @import("timeline/model.zig");
const project = @import("project/project.zig");
const keymap_mod = @import("keymap.zig");
const user_files = @import("user_files.zig");
const Keymap = keymap_mod.Keymap;
const Action = keymap_mod.Action;
const Binding = keymap_mod.Binding;

pub const Appearance = enum {
    system,
    dark,
    light,

    pub fn label(self: Appearance) [:0]const u8 {
        return switch (self) {
            .system => "System",
            .dark => "Dark",
            .light => "Light",
        };
    }
};

/// The file types exports can write. Each suits some codecs; see `fits`.
pub const Container = enum {
    mp4,
    mov,
    mkv,
    webm,

    pub fn label(self: Container) [:0]const u8 {
        return switch (self) {
            .mp4 => "MP4",
            .mov => "QuickTime (MOV)",
            .mkv => "Matroska (MKV)",
            .webm => "WebM",
        };
    }

    /// Whether the container can hold these codecs.
    pub fn fits(self: Container, video: project.VideoCodec, audio: project.AudioCodec) bool {
        return switch (self) {
            .mp4 => video != .prores and audio != .flac,
            .mov => audio != .opus,
            .mkv => true,
            .webm => (video == .vp9 or video == .av1) and audio == .opus,
        };
    }

    /// The container a path's extension names, if any.
    pub fn ofPath(path: []const u8) ?Container {
        const extension = std.fs.path.extension(path);
        if (extension.len < 2) return null;
        return std.meta.stringToEnum(Container, extension[1..]);
    }
};

/// Frame rates offered for new projects.
pub const frame_rates = [_]model.Rate{
    .{ .num = 24000, .den = 1001 },
    .{ .num = 24, .den = 1 },
    .{ .num = 25, .den = 1 },
    .{ .num = 30000, .den = 1001 },
    .{ .num = 30, .den = 1 },
    .{ .num = 50, .den = 1 },
    .{ .num = 60000, .den = 1001 },
    .{ .num = 60, .den = 1 },
};
pub const frame_rate_labels = [_][:0]const u8{ "23.976", "24", "25", "29.97", "30", "50", "59.94", "60" };

pub fn frameRateIndex(rate: model.Rate) ?usize {
    for (frame_rates, 0..) |r, i| if (r.num * rate.den == rate.num * r.den) return i;
    return null;
}

/// A panel layout someone saved, in `ui.Dock`'s text form.
pub const Layout = struct {
    name: [:0]u8,
    dock: []u8,
};

pub const Settings = struct {
    allocator: std.mem.Allocator,
    appearance: Appearance = .system,
    /// The command that opens project files as code; empty picks one automatically.
    editor: []u8 = &.{},
    /// What new projects start with.
    width: u32 = 1920,
    height: u32 = 1080,
    rate: model.Rate = .{ .num = 24, .den = 1 },
    /// Export settings new projects start with.
    video: project.VideoCodec = .h264,
    audio: project.AudioCodec = .aac,
    quality: u8 = 23,
    container: Container = .mp4,
    /// Where exports go; empty means beside the project file.
    folder: []u8 = &.{},
    keymap: Keymap = .{},
    /// Layouts people saved, in the order they were made.
    layouts: std.ArrayList(Layout) = .empty,
    /// The layout new windows open with; empty means the built-in standard one.
    startup_layout: []u8 = &.{},

    pub fn deinit(self: *Settings) void {
        self.allocator.free(self.editor);
        self.allocator.free(self.folder);
        self.allocator.free(self.startup_layout);
        for (self.layouts.items) |l| self.freeLayout(l);
        self.layouts.deinit(self.allocator);
    }

    fn freeLayout(self: *Settings, l: Layout) void {
        self.allocator.free(l.name);
        self.allocator.free(l.dock);
    }

    /// Replaces an owned string with a copy of `value`.
    pub fn setText(self: *Settings, field: *[]u8, value: []const u8) !void {
        const copy = try self.allocator.dupe(u8, value);
        self.allocator.free(field.*);
        field.* = copy;
    }

    pub fn layoutIndex(self: *const Settings, name: []const u8) ?usize {
        for (self.layouts.items, 0..) |l, i| if (std.mem.eql(u8, l.name, name)) return i;
        return null;
    }

    /// Saves `dock` as layout `name`, replacing a layout of that name.
    pub fn saveLayout(self: *Settings, name: []const u8, dock: []const u8) !void {
        const owned = Layout{ .name = try self.allocator.dupeSentinel(u8, name, 0), .dock = try self.allocator.dupe(u8, dock) };
        errdefer self.freeLayout(owned);
        if (self.layoutIndex(name)) |i| {
            self.freeLayout(self.layouts.items[i]);
            self.layouts.items[i] = owned;
        } else try self.layouts.append(self.allocator, owned);
    }

    pub fn removeLayout(self: *Settings, i: usize) void {
        const removed = self.layouts.orderedRemove(i);
        if (std.mem.eql(u8, removed.name, self.startup_layout)) self.setText(&self.startup_layout, "") catch {};
        self.freeLayout(removed);
    }

    pub fn renameLayout(self: *Settings, i: usize, name: []const u8) !void {
        const was_startup = std.mem.eql(u8, self.layouts.items[i].name, self.startup_layout);
        const copy = try self.allocator.dupeSentinel(u8, name, 0);
        self.allocator.free(self.layouts.items[i].name);
        self.layouts.items[i].name = copy;
        if (was_startup) try self.setText(&self.startup_layout, name);
    }

    /// Reads settings from a file's text. Lines it doesn't understand are
    /// skipped, so a newer or hand-edited file still loads.
    pub fn parse(allocator: std.mem.Allocator, source: []const u8) Settings {
        var result = Settings{ .allocator = allocator };
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
            result.apply(key, value) catch {};
        }
        return result;
    }

    fn apply(self: *Settings, key: []const u8, value: []const u8) !void {
        const eql = std.mem.eql;
        if (eql(u8, key, "appearance")) {
            self.appearance = std.meta.stringToEnum(Appearance, value) orelse return;
        } else if (eql(u8, key, "editor")) {
            try self.setText(&self.editor, value);
        } else if (eql(u8, key, "project.width")) {
            self.width = try positive(value);
        } else if (eql(u8, key, "project.height")) {
            self.height = try positive(value);
        } else if (eql(u8, key, "project.fps")) {
            self.rate = parseRate(value) orelse return;
        } else if (eql(u8, key, "export.video")) {
            self.video = std.meta.stringToEnum(project.VideoCodec, value) orelse return;
        } else if (eql(u8, key, "export.audio")) {
            self.audio = std.meta.stringToEnum(project.AudioCodec, value) orelse return;
        } else if (eql(u8, key, "export.quality")) {
            self.quality = @min(51, try std.fmt.parseInt(u8, value, 10));
        } else if (eql(u8, key, "export.container")) {
            self.container = std.meta.stringToEnum(Container, value) orelse return;
        } else if (eql(u8, key, "export.folder")) {
            try self.setText(&self.folder, value);
        } else if (eql(u8, key, "startup_layout")) {
            try self.setText(&self.startup_layout, value);
        } else if (eql(u8, key, "layout")) {
            // `layout = <dock> <name>`: the dock has no spaces, so the name is the rest.
            const space = std.mem.indexOfScalar(u8, value, ' ') orelse return;
            const name = std.mem.trim(u8, value[space + 1 ..], " ");
            if (name.len == 0) return;
            try self.saveLayout(name, value[0..space]);
        } else if (std.mem.startsWith(u8, key, "key.")) {
            const action = std.meta.stringToEnum(Action, key["key.".len..]) orelse return;
            var slots: keymap_mod.Slots = .{ null, null };
            if (!eql(u8, value, "none")) {
                var parts = std.mem.splitScalar(u8, value, ',');
                var i: usize = 0;
                while (parts.next()) |part| : (i += 1) {
                    if (i == slots.len) break;
                    slots[i] = Binding.parse(part);
                }
            }
            self.keymap.slots.set(action, slots);
        }
    }

    fn positive(digits: []const u8) !u32 {
        const n = try std.fmt.parseInt(u32, digits, 10);
        return if (n == 0) error.Invalid else n;
    }

    /// Writes the settings that differ from the defaults.
    pub fn format(self: *const Settings, writer: *std.Io.Writer) !void {
        const defaults = Settings{ .allocator = self.allocator };
        try writer.writeAll("# cutl1ne settings. Edit them in Settings, or here while cutl1ne is closed.\n");
        if (self.appearance != defaults.appearance) try writer.print("appearance = {t}\n", .{self.appearance});
        if (self.editor.len > 0) try writer.print("editor = {s}\n", .{self.editor});
        if (self.width != defaults.width) try writer.print("project.width = {d}\n", .{self.width});
        if (self.height != defaults.height) try writer.print("project.height = {d}\n", .{self.height});
        if (self.rate.num != defaults.rate.num or self.rate.den != defaults.rate.den) {
            if (self.rate.den == 1) try writer.print("project.fps = {d}\n", .{self.rate.num}) else try writer.print("project.fps = {d}/{d}\n", .{ self.rate.num, self.rate.den });
        }
        if (self.video != defaults.video) try writer.print("export.video = {t}\n", .{self.video});
        if (self.audio != defaults.audio) try writer.print("export.audio = {t}\n", .{self.audio});
        if (self.quality != defaults.quality) try writer.print("export.quality = {d}\n", .{self.quality});
        if (self.container != defaults.container) try writer.print("export.container = {t}\n", .{self.container});
        if (self.folder.len > 0) try writer.print("export.folder = {s}\n", .{self.folder});
        for (std.enums.values(Action)) |action| {
            if (self.keymap.isDefault(action)) continue;
            try writer.print("key.{t} = ", .{action});
            var any = false;
            for (self.keymap.slots.get(action)) |slot| {
                const b = slot orelse continue;
                var buffer: [48]u8 = undefined;
                try writer.print("{s}{s}", .{ if (any) ", " else "", b.store(&buffer) });
                any = true;
            }
            if (!any) try writer.writeAll("none");
            try writer.writeAll("\n");
        }
        for (self.layouts.items) |l| try writer.print("layout = {s} {s}\n", .{ l.dock, l.name });
        if (self.startup_layout.len > 0) try writer.print("startup_layout = {s}\n", .{self.startup_layout});
    }

    /// The settings as file text. The caller frees it.
    pub fn serialize(self: *const Settings) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try self.format(&out.writer);
        return out.toOwnedSlice();
    }

    /// What a new project starts with, exporting to `export_path`.
    pub fn projectDefaults(self: *const Settings, export_path: []const u8) project.Defaults {
        return .{ .width = self.width, .height = self.height, .rate = self.rate, .export_path = export_path, .video = self.video, .audio = self.audio, .quality = self.quality };
    }

    /// Reads the user's settings file, or the defaults when there isn't one.
    pub fn load(allocator: std.mem.Allocator) Settings {
        const file = user_files.path(allocator, "settings") orelse return .{ .allocator = allocator };
        defer allocator.free(file);
        const saved = user_files.read(allocator, file) orelse return .{ .allocator = allocator };
        defer allocator.free(saved);
        return parse(allocator, saved);
    }

    /// The export path a new project named `name` in `dir` starts with.
    pub fn exportPath(self: *const Settings, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        const file = try std.fmt.allocPrint(allocator, "{s}.{t}", .{ name, self.container });
        if (self.folder.len == 0) return file;
        defer allocator.free(file);
        return std.fs.path.join(allocator, &.{ self.folder, file });
    }
};

/// A frame rate such as "24", "29.97", or "30000/1001".
pub fn parseRate(value: []const u8) ?model.Rate {
    if (std.mem.indexOfScalar(u8, value, '/')) |slash| {
        const num = std.fmt.parseInt(u32, value[0..slash], 10) catch return null;
        const den = std.fmt.parseInt(u32, value[slash + 1 ..], 10) catch return null;
        return if (num > 0 and den > 0) .{ .num = num, .den = den } else null;
    }
    for (frame_rate_labels, frame_rates) |label, rate| if (std.mem.eql(u8, label, value)) return rate;
    const whole = std.fmt.parseInt(u32, value, 10) catch return null;
    return if (whole > 0) .{ .num = whole, .den = 1 } else null;
}

test "settings read back what they write, and only what differs is written" {
    const a = std.testing.allocator;
    var defaults = Settings.parse(a, "");
    defer defaults.deinit();
    const empty = try defaults.serialize();
    defer a.free(empty);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, empty, "\n"));

    var settings = Settings.parse(a,
        \\appearance = light
        \\editor = code --wait
        \\project.width = 3840
        \\project.height = 2160
        \\project.fps = 30000/1001
        \\export.video = prores
        \\export.audio = flac
        \\export.quality = 99
        \\export.container = mov
        \\export.folder = /home/me/Exports
        \\key.cut = Ctrl+K
        \\key.pause = none
        \\key.redo = Ctrl+Shift+Z, Ctrl+Y
        \\layout = c0.5(0,r0.5(1,c0.5(2,3))) Colour grading
        \\startup_layout = Colour grading
        \\something.new = ignored
        \\not a setting
    );
    defer settings.deinit();
    try std.testing.expectEqual(Appearance.light, settings.appearance);
    try std.testing.expectEqualStrings("code --wait", settings.editor);
    try std.testing.expect(settings.width == 3840 and settings.height == 2160 and settings.rate.num == 30000 and settings.rate.den == 1001);
    try std.testing.expect(settings.video == .prores and settings.audio == .flac and settings.quality == 51 and settings.container == .mov);
    try std.testing.expectEqual(Action.cut, settings.keymap.action(.{ .key = 'k', .primary = true }).?);
    try std.testing.expect(settings.keymap.slots.get(.pause)[0] == null);
    try std.testing.expectEqualStrings("Colour grading", settings.layouts.items[0].name);

    const written = try settings.serialize();
    defer a.free(written);
    var again = Settings.parse(a, written);
    defer again.deinit();
    const rewritten = try again.serialize();
    defer a.free(rewritten);
    try std.testing.expectEqualStrings(written, rewritten);
    // Redo still has its default keys, so it isn't written.
    try std.testing.expect(std.mem.indexOf(u8, written, "key.redo") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "key.pause = none") != null);
}

test "layouts can be saved over, renamed, and removed" {
    const a = std.testing.allocator;
    var settings = Settings{ .allocator = a };
    defer settings.deinit();
    try settings.saveLayout("Edit", "c0.5(0,1)");
    try settings.saveLayout("Grade", "r0.5(0,1)");
    try settings.saveLayout("Edit", "c0.7(0,1)");
    try std.testing.expectEqual(@as(usize, 2), settings.layouts.items.len);
    try std.testing.expectEqualStrings("c0.7(0,1)", settings.layouts.items[0].dock);
    try settings.setText(&settings.startup_layout, "Grade");
    try settings.renameLayout(1, "Colour");
    try std.testing.expectEqualStrings("Colour", settings.startup_layout);
    settings.removeLayout(1);
    try std.testing.expectEqualStrings("", settings.startup_layout);
}

test "containers suit their codecs, and new exports go where settings say" {
    try std.testing.expect(Container.mp4.fits(.h264, .aac) and !Container.mp4.fits(.prores, .aac));
    try std.testing.expect(Container.webm.fits(.vp9, .opus) and !Container.webm.fits(.h264, .opus));
    try std.testing.expectEqual(Container.mov, Container.ofPath("/a/b.mov").?);
    const a = std.testing.allocator;
    var settings = Settings{ .allocator = a };
    defer settings.deinit();
    const beside = try settings.exportPath(a, "Interview");
    defer a.free(beside);
    try std.testing.expectEqualStrings("Interview.mp4", beside);
    try settings.setText(&settings.folder, "/exports");
    settings.container = .mkv;
    const elsewhere = try settings.exportPath(a, "Interview");
    defer a.free(elsewhere);
    try std.testing.expectEqualStrings("/exports/Interview.mkv", elsewhere);
    try std.testing.expectEqual(@as(usize, 3), frameRateIndex(parseRate("29.97").?).?);
}
