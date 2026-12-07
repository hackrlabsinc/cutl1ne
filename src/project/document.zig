//! An open project file: its source, the project it evaluates to, and the edit
//! history. Every change from the editor is written to the file immediately, and
//! changes made elsewhere, such as in a code editor, are picked up on reload.
const std = @import("std");
const s = @import("chezui-sdl").c;
const project = @import("project.zig");
const edit = @import("edit.zig");
const model = @import("../timeline/model.zig");

pub const Error = error{ ReadFailed, WriteFailed, OutOfMemory, Broken } || edit.Error;

pub const Document = struct {
    allocator: std.mem.Allocator,
    path: [:0]u8,
    dir: []u8,
    source: []u8,
    modified: i64 = 0,
    /// The last project that evaluated successfully.
    current: ?project.Project = null,
    /// Why the file's latest contents didn't evaluate, if they didn't.
    problem: ?[]u8 = null,
    undo_stack: std.ArrayList([]u8) = .empty,
    redo_stack: std.ArrayList([]u8) = .empty,
    /// What the last change was to, when changes to it merge into one undo
    /// step, as typing does; see `replaceMerging`.
    merging: ?u64 = null,
    /// Makes the next change part of the last one's undo step, for one action
    /// that changes the file twice.
    join_next: bool = false,

    pub fn open(allocator: std.mem.Allocator, path: []const u8) Error!Document {
        const owned = try allocator.dupeSentinel(u8, path, 0);
        errdefer allocator.free(owned);
        const dir = try allocator.dupe(u8, std.fs.path.dirname(path) orelse ".");
        errdefer allocator.free(dir);
        var doc = Document{ .allocator = allocator, .path = owned, .dir = dir, .source = try read(allocator, owned) };
        doc.modified = modifiedTime(owned);
        doc.evaluate();
        return doc;
    }

    pub fn deinit(self: *Document) void {
        if (self.current) |*p| p.deinit();
        if (self.problem) |m| self.allocator.free(m);
        for (self.undo_stack.items) |x| self.allocator.free(x);
        for (self.redo_stack.items) |x| self.allocator.free(x);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
        self.allocator.free(self.source);
        self.allocator.free(self.dir);
        self.allocator.free(self.path);
    }

    pub fn fileName(self: *const Document) []const u8 {
        return std.fs.path.basename(self.path);
    }

    fn evaluate(self: *Document) void {
        if (self.problem) |m| self.allocator.free(m);
        self.problem = null;
        switch (project.evaluate(self.allocator, self.source, self.fileName(), self.dir)) {
            .ok => |p| {
                if (self.current) |*old| old.deinit();
                self.current = p;
            },
            .failed => |f| self.problem = f.message,
        }
    }

    /// Re-reads the file when it changed on disk. Returns whether it did.
    pub fn reloadIfChanged(self: *Document) bool {
        const when = modifiedTime(self.path);
        if (when == self.modified) return false;
        self.modified = when;
        const fresh = read(self.allocator, self.path) catch return false;
        if (std.mem.eql(u8, fresh, self.source)) {
            self.allocator.free(fresh);
            return false;
        }
        // Outside changes join the history, so undo can step back over them too.
        self.undo_stack.append(self.allocator, self.source) catch self.allocator.free(self.source);
        self.source = fresh;
        self.evaluate();
        return true;
    }

    /// Replaces the file's contents with `source`, which the document takes.
    fn replace(self: *Document, source: []u8) Error!void {
        self.merging = null;
        try write(self.path, source);
        if (self.join_next and self.undo_stack.items.len > 0) {
            self.join_next = false;
            self.allocator.free(self.source);
            self.source = source;
            self.modified = modifiedTime(self.path);
            self.evaluate();
            return;
        }
        try self.undo_stack.append(self.allocator, self.source);
        for (self.redo_stack.items) |x| self.allocator.free(x);
        self.redo_stack.clearRetainingCapacity();
        self.source = source;
        self.modified = modifiedTime(self.path);
        self.evaluate();
    }

    /// Like `replace`, but changes in a row to the same `subject` are one
    /// undo step, until `endMerge`.
    fn replaceMerging(self: *Document, source: []u8, subject: u64) Error!void {
        if (self.merging != subject or self.undo_stack.items.len == 0) {
            try self.replace(source);
            self.merging = subject;
            return;
        }
        try write(self.path, source);
        self.allocator.free(self.source);
        self.source = source;
        self.modified = modifiedTime(self.path);
        self.evaluate();
    }

    /// Ends a run of merged changes; the next change is its own undo step.
    pub fn endMerge(self: *Document) void {
        self.merging = null;
    }

    fn swap(self: *Document, from: *std.ArrayList([]u8), to: *std.ArrayList([]u8)) Error!bool {
        self.merging = null;
        const previous = from.pop() orelse return false;
        write(self.path, previous) catch |err| {
            from.append(self.allocator, previous) catch self.allocator.free(previous);
            return err;
        };
        try to.append(self.allocator, self.source);
        self.source = previous;
        self.modified = modifiedTime(self.path);
        self.evaluate();
        return true;
    }

    pub fn undo(self: *Document) Error!bool {
        return self.swap(&self.undo_stack, &self.redo_stack);
    }
    pub fn redo(self: *Document) Error!bool {
        return self.swap(&self.redo_stack, &self.undo_stack);
    }

    /// Adds files to `media`, naming each after its file. Paths inside the project
    /// folder are stored relative to it. Files already in the project are skipped.
    pub fn addMedia(self: *Document, paths: []const []const u8) Error!usize {
        const current = self.current orelse return error.Broken;
        if (self.problem != null) return error.Broken;
        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items[current.media.len..]) |n| self.allocator.free(n);
            names.deinit(self.allocator);
        }
        for (current.media) |m| try names.append(self.allocator, m.name);
        var source = try self.allocator.dupe(u8, self.source);
        errdefer self.allocator.free(source);
        var added: usize = 0;
        outer: for (paths) |path| {
            for (current.media) |m| if (std.mem.eql(u8, m.path, path)) continue :outer;
            var buffer: [96]u8 = undefined;
            const name = try self.allocator.dupe(u8, edit.mediaName(&buffer, path, names.items));
            try names.append(self.allocator, name);
            const kept = try self.adopt(path);
            defer self.allocator.free(kept);
            var quoted: std.Io.Writer.Allocating = .init(self.allocator);
            defer quoted.deinit();
            edit.quote(&quoted.writer, self.relative(kept)) catch return error.OutOfMemory;
            const next = try edit.addMedia(self.allocator, source, name, quoted.written());
            self.allocator.free(source);
            source = next;
            added += 1;
        }
        if (added == 0) {
            self.allocator.free(source);
            return 0;
        }
        try self.replace(source);
        return added;
    }

    /// `path` relative to the project folder when it's inside it.
    fn relative(self: *const Document, path: []const u8) []const u8 {
        return if (std.mem.startsWith(u8, path, self.dir) and path.len > self.dir.len and path[self.dir.len] == '/') path[self.dir.len + 1 ..] else path;
    }

    /// Adds a LUT file to `luts`, moving it into the assets folder as media
    /// is, and returns its name, which the caller frees. A file already in
    /// the list keeps its name.
    pub fn addLut(self: *Document, path: []const u8) Error![]u8 {
        const current = self.current orelse return error.Broken;
        if (self.problem != null) return error.Broken;
        for (current.luts) |l| if (std.mem.eql(u8, l.path, path)) return self.allocator.dupe(u8, l.name);
        const names = try current.lutNames(self.allocator);
        defer self.allocator.free(names);
        var buffer: [96]u8 = undefined;
        const name = try self.allocator.dupe(u8, edit.mediaName(&buffer, path, names));
        errdefer self.allocator.free(name);
        const kept = try self.adopt(path);
        defer self.allocator.free(kept);
        var quoted: std.Io.Writer.Allocating = .init(self.allocator);
        defer quoted.deinit();
        edit.quote(&quoted.writer, self.relative(kept)) catch return error.OutOfMemory;
        const source = try edit.addEntry(self.allocator, self.source, "luts", name, quoted.written());
        errdefer self.allocator.free(source);
        try self.replace(source);
        return name;
    }

    /// Adds text media saying `words`, and returns its name, which the
    /// caller frees.
    pub fn addText(self: *Document, words: []const u8) Error![]u8 {
        const current = self.current orelse return error.Broken;
        if (self.problem != null) return error.Broken;
        const names = try current.mediaNames(self.allocator);
        defer self.allocator.free(names);
        var buffer: [96]u8 = undefined;
        const name = try self.allocator.dupe(u8, edit.mediaName(&buffer, "text", names));
        errdefer self.allocator.free(name);
        var value: std.Io.Writer.Allocating = .init(self.allocator);
        defer value.deinit();
        writeText(&value.writer, .{ .content = @constCast(words) }) catch return error.OutOfMemory;
        const source = try edit.addMedia(self.allocator, self.source, name, value.written());
        errdefer self.allocator.free(source);
        try self.replace(source);
        return name;
    }

    /// Changes text media `index` to `text`. Changes in a row to the same
    /// text are one undo step, as typing is, until `endMerge`.
    pub fn setText(self: *Document, index: usize, text: project.Text) Error!void {
        const current = self.current orelse return error.Broken;
        if (self.problem != null) return error.Broken;
        if (index >= current.media.len or current.media[index].text == null) return error.Broken;
        var table: std.Io.Writer.Allocating = .init(self.allocator);
        defer table.deinit();
        const w = &table.writer;
        w.writeAll("{\n") catch return error.OutOfMemory;
        for (current.media, 0..) |m, i| {
            w.print("\t\t{s} = ", .{m.name}) catch return error.OutOfMemory;
            if (m.text) |own| {
                writeText(w, if (i == index) text else own) catch return error.OutOfMemory;
            } else {
                edit.quote(w, self.relative(m.path)) catch return error.OutOfMemory;
            }
            w.writeAll(",\n") catch return error.OutOfMemory;
        }
        w.writeAll("\t}") catch return error.OutOfMemory;
        const source = try edit.setField(self.allocator, self.source, "media", table.written());
        errdefer self.allocator.free(source);
        try self.replaceMerging(source, 0x7e47_0000_0000 | @as(u64, index));
    }

    /// Moves an imported file into the project's `assets` folder, so the
    /// project keeps its media with it, and returns where it is now. A file
    /// already there stays; a file that can't be found keeps its path, and
    /// shows as unreadable. The caller frees the result.
    fn adopt(self: *Document, path: []const u8) Error![:0]u8 {
        const assets = try std.fs.path.join(self.allocator, &.{ self.dir, assets_folder });
        defer self.allocator.free(assets);
        if (std.mem.startsWith(u8, path, assets) and path.len > assets.len and path[assets.len] == '/') return self.allocator.dupeSentinel(u8, path, 0);
        const from = try self.allocator.dupeSentinel(u8, path, 0);
        defer self.allocator.free(from);
        if (!exists(from)) return self.allocator.dupeSentinel(u8, path, 0);
        const assets_z = try self.allocator.dupeSentinel(u8, assets, 0);
        defer self.allocator.free(assets_z);
        _ = s.SDL_CreateDirectory(assets_z.ptr);
        const to = try freeName(self.allocator, assets, std.fs.path.basename(path));
        errdefer self.allocator.free(to);
        // Within a drive the file just moves; across drives it's copied, then
        // the original is removed once the copy is whole.
        if (!s.SDL_RenamePath(from.ptr, to.ptr)) {
            if (!s.SDL_CopyFile(from.ptr, to.ptr)) {
                self.allocator.free(to);
                return self.allocator.dupeSentinel(u8, path, 0);
            }
            _ = s.SDL_RemovePath(from.ptr);
        }
        return to;
    }

    /// Writes `timeline` into the file's `timeline` table.
    pub fn setTimeline(self: *Document, timeline: model.Timeline) Error!void {
        return self.setTimelineMerging(timeline, null);
    }

    /// Like `setTimeline`; changes in a row with the same `subject` are one
    /// undo step, until `endMerge`.
    pub fn setTimelineMerging(self: *Document, timeline: model.Timeline, subject: ?u64) Error!void {
        const current = self.current orelse return error.Broken;
        if (self.problem != null) return error.Broken;
        const names = try current.mediaNames(self.allocator);
        defer self.allocator.free(names);
        const lut_names = try current.lutNames(self.allocator);
        defer self.allocator.free(lut_names);
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        model.write(&text.writer, timeline, names, lut_names, current.rate, 1) catch return error.OutOfMemory;
        const source = try edit.setField(self.allocator, self.source, "timeline", text.written());
        errdefer self.allocator.free(source);
        if (subject) |merge| try self.replaceMerging(source, merge) else try self.replace(source);
    }

    /// Writes the project's export settings: where to, and how. A path inside
    /// the project folder is written relative to it.
    pub fn setExport(self: *Document, path: []const u8, video: project.VideoCodec, audio: project.AudioCodec, quality: u8) Error!void {
        if (self.current == null or self.problem != null) return error.Broken;
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        const w = &text.writer;
        w.writeAll("{ path = ") catch return error.OutOfMemory;
        edit.quote(w, self.relative(path)) catch return error.OutOfMemory;
        w.print(", video = \"{t}\", audio = \"{t}\", quality = {d} }}", .{ video, audio, quality }) catch return error.OutOfMemory;
        const source = try edit.setField(self.allocator, self.source, "export", text.written());
        errdefer self.allocator.free(source);
        try self.replace(source);
    }

    /// Whether the editor may change the timeline, rather than code generating it.
    pub fn timelineEditable(self: *const Document) bool {
        return edit.editable(self.source, "timeline") catch false;
    }
};

/// Where imported media goes, beside the project file.
pub const assets_folder = "assets";

/// `file` in `dir`, or "name 2.ext", "name 3.ext", and so on when that's taken.
fn freeName(allocator: std.mem.Allocator, dir: []const u8, file: []const u8) Error![:0]u8 {
    const extension = std.fs.path.extension(file);
    const stem = file[0 .. file.len - extension.len];
    var n: usize = 1;
    while (true) : (n += 1) {
        const candidate = if (n == 1)
            try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, file }, 0)
        else
            try std.fmt.allocPrintSentinel(allocator, "{s}/{s} {d}{s}", .{ dir, stem, n, extension }, 0);
        if (!exists(candidate)) return candidate;
        allocator.free(candidate);
    }
}

fn read(allocator: std.mem.Allocator, path: [:0]const u8) Error![]u8 {
    var size: usize = 0;
    const data = s.SDL_LoadFile(path.ptr, &size) orelse return error.ReadFailed;
    defer s.SDL_free(data);
    return allocator.dupe(u8, @as([*]const u8, @ptrCast(data))[0..size]);
}

fn write(path: [:0]const u8, data: []const u8) Error!void {
    if (!s.SDL_SaveFile(path.ptr, data.ptr, data.len)) return error.WriteFailed;
}

fn modifiedTime(path: [:0]const u8) i64 {
    var info: s.SDL_PathInfo = undefined;
    if (!s.SDL_GetPathInfo(path.ptr, &info)) return 0;
    return info.modify_time;
}

fn exists(path: [:0]const u8) bool {
    var info: s.SDL_PathInfo = undefined;
    return s.SDL_GetPathInfo(path.ptr, &info);
}

/// Creates a project at `path` (ending in `.c1`) with editor support files beside
/// it: luau-lsp type definitions and settings. Existing support files are kept.
pub fn create(allocator: std.mem.Allocator, path: []const u8, defaults: project.Defaults) Error!void {
    const dir = std.fs.path.dirname(path) orelse ".";
    const name = std.fs.path.stem(path);
    const dir_z = try allocator.dupeSentinel(u8, dir, 0);
    defer allocator.free(dir_z);
    _ = s.SDL_CreateDirectory(dir_z.ptr);
    const vscode = try std.fs.path.joinZ(allocator, &.{ dir, ".vscode" });
    defer allocator.free(vscode);
    _ = s.SDL_CreateDirectory(vscode.ptr);
    const main = project.newFile(allocator, name, defaults) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.WriteFailed;
    defer allocator.free(main);
    const target = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(target);
    if (exists(target)) return error.WriteFailed;
    try write(target, main);
    const support = [_][2][]const u8{
        .{ "cutl1ne.d.luau", project.definitions },
        .{ ".luaurc", project.luaurc },
        .{ ".vscode/settings.json", project.vscode_settings },
    };
    for (support) |file| {
        const file_path = try std.fs.path.joinZ(allocator, &.{ dir, file[0] });
        defer allocator.free(file_path);
        if (!exists(file_path)) try write(file_path, file[1]);
    }
}

test "a new project opens, records edits, and undoes them" {
    const a = std.testing.allocator;
    var dir_buffer: [256]u8 = undefined;
    const tmp = std.mem.span(std.c.getenv("TMPDIR") orelse @as([*:0]const u8, "/tmp"));
    const dir = try std.fmt.bufPrint(&dir_buffer, "{s}/cutl1ne-doc-{d}", .{ tmp, std.c.getpid() });
    const path = try std.fmt.allocPrint(a, "{s}/Interview cut.c1", .{dir});
    defer a.free(path);
    try create(a, path, .{ .width = 1280, .height = 720, .rate = .{ .num = 30000, .den = 1001 }, .export_path = "Exports/cut.mov", .video = .prores, .quality = 10 });
    try std.testing.expectError(error.WriteFailed, create(a, path, .{}));

    var doc = try Document.open(a, path);
    defer doc.deinit();
    try std.testing.expect(doc.problem == null);
    try std.testing.expectEqualStrings("Interview cut", doc.current.?.name);
    try std.testing.expect(doc.timelineEditable());
    // It starts with the defaults it was given.
    const current = doc.current.?;
    try std.testing.expect(current.width == 1280 and current.height == 720 and current.rate.num == 30000 and current.rate.den == 1001);
    try std.testing.expect(current.output.video == .prores and current.output.quality == 10);
    try std.testing.expect(std.mem.endsWith(u8, current.output.path, "/Exports/cut.mov"));
    // Export settings change in place; a path inside the folder stays relative.
    const inside_export = try std.fmt.allocPrint(a, "{s}/Renders/final.mkv", .{dir});
    defer a.free(inside_export);
    try doc.setExport(inside_export, .vp9, .opus, 30);
    try std.testing.expect(std.mem.indexOf(u8, doc.source, "export = { path = \"Renders/final.mkv\", video = \"vp9\", audio = \"opus\", quality = 30 }") != null);
    try std.testing.expectEqualStrings(inside_export, doc.current.?.output.path);
    try doc.setExport("/elsewhere/final.mov", .prores, .aac, 12);
    try std.testing.expectEqualStrings("/elsewhere/final.mov", doc.current.?.output.path);
    try std.testing.expect(doc.current.?.output.video == .prores);

    // Imported files move into the project's assets folder. A file that
    // can't be found keeps its path, and importing a path again adds nothing.
    const downloads = try std.fmt.allocPrint(a, "{s}-downloads", .{dir});
    defer a.free(downloads);
    const downloads_z = try a.dupeSentinel(u8, downloads, 0);
    defer a.free(downloads_z);
    _ = s.SDL_CreateDirectory(downloads_z.ptr);
    const outside = try std.fmt.allocPrintSentinel(a, "{s}/Room Tone.wav", .{downloads}, 0);
    defer a.free(outside);
    try write(outside, "tone");
    try std.testing.expectEqual(@as(usize, 2), try doc.addMedia(&.{ "/footage/Interview A.mov", outside }));
    try std.testing.expectEqual(@as(usize, 0), try doc.addMedia(&.{"/footage/Interview A.mov"}));
    try std.testing.expect(std.mem.indexOf(u8, doc.source, "interview_a = \"/footage/Interview A.mov\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc.source, "room_tone = \"assets/Room Tone.wav\"") != null);
    try std.testing.expect(!exists(outside));
    const moved = try std.fmt.allocPrintSentinel(a, "{s}/assets/Room Tone.wav", .{dir}, 0);
    defer a.free(moved);
    try std.testing.expect(exists(moved));
    // Another file of the same name gets a name of its own; a file already in
    // assets stays where it is.
    try write(outside, "other tone");
    try std.testing.expectEqual(@as(usize, 1), try doc.addMedia(&.{outside}));
    try std.testing.expect(std.mem.indexOf(u8, doc.source, "\"assets/Room Tone 2.wav\"") != null);
    const already = try std.fmt.allocPrintSentinel(a, "{s}/assets/Ambience.wav", .{dir}, 0);
    defer a.free(already);
    try write(already, "ambience");
    try std.testing.expectEqual(@as(usize, 1), try doc.addMedia(&.{already}));
    try std.testing.expect(std.mem.indexOf(u8, doc.source, "\"assets/Ambience.wav\"") != null and exists(already));

    var timeline = try doc.current.?.timeline.clone(a);
    defer timeline.deinit(a);
    try timeline.tracks.items[0].clips.append(a, .{ .media = 0, .at = 0, .from = 24, .to = 72 });
    try doc.setTimeline(timeline);
    try std.testing.expectEqual(@as(usize, 1), doc.current.?.timeline.tracks.items[0].clips.items.len);
    try std.testing.expect(std.mem.indexOf(u8, doc.source, "-- A cutl1ne project.") != null);

    try std.testing.expect(try doc.undo());
    try std.testing.expectEqual(@as(usize, 0), doc.current.?.timeline.tracks.items[0].clips.items.len);
    try std.testing.expect(try doc.redo());
    try std.testing.expectEqual(@as(usize, 1), doc.current.?.timeline.tracks.items[0].clips.items.len);

    // Text media is added, then changed in place; changes in a row are one
    // undo step. Files in the media table keep their relative paths.
    const name = try doc.addText("Title");
    defer a.free(name);
    try std.testing.expectEqualStrings("text", name);
    const ti = doc.current.?.mediaIndex("text").?;
    try std.testing.expectEqualStrings("Title", doc.current.?.media[ti].text.?.content);
    var words = "Title\nby \"us\"".*;
    try doc.setText(ti, .{ .content = &words, .size = 64, .color = 0xffcc00 });
    try doc.setText(ti, .{ .content = &words, .size = 72, .color = 0xffcc00 });
    const changed = doc.current.?.media[ti].text.?;
    try std.testing.expect(std.mem.eql(u8, changed.content, "Title\nby \"us\"") and changed.size == 72 and changed.color == 0xffcc00);
    try std.testing.expect(std.mem.indexOf(u8, doc.source, "ambience = \"assets/Ambience.wav\"") != null);
    try std.testing.expect(try doc.undo());
    try std.testing.expectEqualStrings("Title", doc.current.?.media[ti].text.?.content);
    try std.testing.expect(try doc.redo());
    try std.testing.expectEqual(@as(f32, 72), doc.current.?.media[ti].text.?.size);

    // A broken outside edit keeps the last good project and reports the problem.
    try write(doc.path, "return cutl1ne.project({ width = ");
    doc.modified = 0;
    try std.testing.expect(doc.reloadIfChanged());
    try std.testing.expect(doc.problem != null and doc.current != null);
    try std.testing.expectError(error.Broken, doc.addMedia(&.{"/x.mov"}));
    try std.testing.expect(try doc.undo());
    try std.testing.expect(doc.problem == null);
}

/// Writes text media as the project file has it: `{ text = "Title", size = 96, color = "#ffffff" }`.
fn writeText(w: *std.Io.Writer, text: project.Text) !void {
    try w.writeAll("{ text = ");
    try edit.quote(w, text.content);
    try w.print(", size = {d}, color = \"#{x:0>6}\" }}", .{ text.size, text.color });
}
