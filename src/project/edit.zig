//! Changes to project files made from the editor. Edits touch only the field they
//! change, located with Luau's parser, so the rest of the file keeps its code,
//! comments, and formatting.
const std = @import("std");
const c = @import("locate");

pub const Error = error{
    /// The file doesn't parse; the editor shows Luau's message instead.
    ParseError,
    /// The file doesn't end with `return cutl1ne.project({...})`.
    NoProject,
    /// The field is computed by code, so the editor won't overwrite it.
    Generated,
    OutOfMemory,
};

fn offset(source: []const u8, p: c.CutPosition) usize {
    var line: usize = 0;
    var i: usize = 0;
    while (line < p.line and i < source.len) : (i += 1) {
        if (source[i] == '\n') line += 1;
    }
    return @min(source.len, i + p.column);
}

/// The whitespace that begins the line containing `p`.
fn indentation(source: []const u8, p: c.CutPosition) []const u8 {
    const at = offset(source, .{ .line = p.line, .column = 0 });
    var end = at;
    while (end < source.len and (source[end] == ' ' or source[end] == '\t')) end += 1;
    return source[at..end];
}

fn locate(source: []const u8, field: [:0]const u8) Error!c.CutField {
    var out: c.CutField = undefined;
    c.cut_locate_field(source.ptr, source.len, field.ptr, &out);
    return switch (out.status) {
        c.CUT_FOUND => out,
        c.CUT_PARSE_ERROR => error.ParseError,
        else => error.NoProject,
    };
}

fn splice(allocator: std.mem.Allocator, source: []const u8, start: usize, end: usize, text: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ source[0..start], text, source[end..] });
}

/// Appends `entry` to a table literal, on its own line when the table spans
/// lines and inline otherwise, adding a comma after the previous item if needed.
fn append(allocator: std.mem.Allocator, source: []const u8, table: c.CutTable, entry: []const u8, outer_indent: []const u8) ![]u8 {
    const close = offset(source, table.close);
    if (table.has_items == 0) {
        const open = offset(source, table.open);
        const text = try std.fmt.allocPrint(allocator, "{{\n{s}\t{s},\n{s}}}", .{ outer_indent, entry, outer_indent });
        defer allocator.free(text);
        return splice(allocator, source, open, close + 1, text);
    }
    const last_end = offset(source, table.last_end);
    var i = last_end;
    while (i < close and std.ascii.isWhitespace(source[i])) i += 1;
    const has_comma = i < close and source[i] == ',';
    const multiline = table.first.line != table.open.line;
    if (!multiline) {
        const at = if (has_comma) i + 1 else last_end;
        const text = try std.fmt.allocPrint(allocator, "{s} {s}", .{ if (has_comma) "" else ",", entry });
        defer allocator.free(text);
        return splice(allocator, source, at, at, text);
    }
    // The new line goes after the last item's line, so a trailing comment stays with its item.
    var line_end = if (has_comma) i + 1 else last_end;
    while (line_end < close and source[line_end] != '\n') line_end += 1;
    const comma = if (has_comma) "" else ",";
    const text = try std.fmt.allocPrint(allocator, "\n{s}{s},", .{ indentation(source, table.first), entry });
    defer allocator.free(text);
    return std.mem.concat(allocator, u8, &.{ source[0..last_end], comma, source[last_end..line_end], text, source[line_end..] });
}

/// Adds `name = value` to the project's `media` table, creating the table
/// when missing. `value` is written as given, such as a quoted path.
pub fn addMedia(allocator: std.mem.Allocator, source: []const u8, name: []const u8, value: []const u8) Error![]u8 {
    return addEntry(allocator, source, "media", name, value);
}

/// Adds `name = value` to the project's table `table`, such as `luts`,
/// creating the table when missing.
pub fn addEntry(allocator: std.mem.Allocator, source: []const u8, table: [:0]const u8, name: []const u8, value: []const u8) Error![]u8 {
    const field = try locate(source, table);
    const entry = std.fmt.allocPrint(allocator, "{s} = {s}", .{ name, value }) catch return error.OutOfMemory;
    defer allocator.free(entry);
    if (field.present == 0) {
        const media = std.fmt.allocPrint(allocator, "{s} = {{\n{s}\t{s},\n{s}}}", .{ table, indentation(source, field.project.first), entry, indentation(source, field.project.first) }) catch return error.OutOfMemory;
        defer allocator.free(media);
        return append(allocator, source, field.project, media, "") catch error.OutOfMemory;
    }
    if (field.literal == 0) return error.Generated;
    return append(allocator, source, field.value, entry, indentation(source, field.key)) catch error.OutOfMemory;
}

/// Whether the field can be changed from the editor: absent, or a table literal.
pub fn editable(source: []const u8, field: [:0]const u8) Error!bool {
    const f = try locate(source, field);
    return f.present == 0 or f.literal != 0;
}

/// Replaces the value of `field` with `value`, or adds the field when missing.
/// `value` is written as given, so it should be formatted for one tab of indent.
pub fn setField(allocator: std.mem.Allocator, source: []const u8, field: [:0]const u8, value: []const u8) Error![]u8 {
    const f = try locate(source, field);
    if (f.present == 0) {
        const text = std.fmt.allocPrint(allocator, "{s} = {s}", .{ field, value }) catch return error.OutOfMemory;
        defer allocator.free(text);
        return append(allocator, source, f.project, text, "") catch error.OutOfMemory;
    }
    if (f.literal == 0) return error.Generated;
    return splice(allocator, source, offset(source, f.value_begin), offset(source, f.value_end), value) catch error.OutOfMemory;
}

/// Writes a Luau string literal.
pub fn quote(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeByte('"');
    for (text) |b| switch (b) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        else => try writer.writeByte(b),
    };
    try writer.writeByte('"');
}

const keywords = [_][]const u8{ "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while", "continue", "export", "type" };

/// A media name from a file name: lowercase letters, digits, and underscores,
/// unique among `taken`. "Interview A.mp4" becomes "interview_a".
pub fn mediaName(buffer: []u8, file: []const u8, taken: []const []const u8) []const u8 {
    const stem = std.fs.path.stem(file);
    var n: usize = 0;
    for (stem) |b| {
        if (n + 8 >= buffer.len) break;
        if (std.ascii.isAlphanumeric(b)) {
            buffer[n] = std.ascii.toLower(b);
            n += 1;
        } else if (n > 0 and buffer[n - 1] != '_') {
            buffer[n] = '_';
            n += 1;
        }
    }
    while (n > 0 and buffer[n - 1] == '_') n -= 1;
    if (n == 0 or std.ascii.isDigit(buffer[0])) {
        const prefix = "clip_";
        std.mem.copyBackwards(u8, buffer[prefix.len .. prefix.len + n], buffer[0..n]);
        @memcpy(buffer[0..prefix.len], prefix);
        n += prefix.len;
        if (n == prefix.len) n -= 1;
    }
    for (keywords) |k| if (std.mem.eql(u8, buffer[0..n], k)) {
        buffer[n] = '_';
        n += 1;
    };
    const base = n;
    var suffix: usize = 2;
    while (contains(taken, buffer[0..n])) : (suffix += 1) {
        n = base + (std.fmt.bufPrint(buffer[base..], "_{d}", .{suffix}) catch unreachable).len;
    }
    return buffer[0..n];
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

const testing = std.testing;

test "media entries append to multi-line, inline, and empty tables" {
    const a = testing.allocator;
    const multi = "return cutl1ne.project({\n\twidth = 1920, height = 1080, fps = 24,\n\tmedia = {\n\t\tintro = \"intro.mp4\", -- the cold open\n\t},\n})";
    const out = try addMedia(a, multi, "b_roll", "\"media/street.mov\"");
    defer a.free(out);
    try testing.expectEqualStrings("return cutl1ne.project({\n\twidth = 1920, height = 1080, fps = 24,\n\tmedia = {\n\t\tintro = \"intro.mp4\", -- the cold open\n\t\tb_roll = \"media/street.mov\",\n\t},\n})", out);

    const inline_table = "return cutl1ne.project({ width = 1, height = 1, fps = 24, media = { a = \"a.mov\" } })";
    const out2 = try addMedia(a, inline_table, "b", "\"b \\\"quoted\\\".mov\"");
    defer a.free(out2);
    try testing.expectEqualStrings("return cutl1ne.project({ width = 1, height = 1, fps = 24, media = { a = \"a.mov\", b = \"b \\\"quoted\\\".mov\" } })", out2);

    const no_comma = "return cutl1ne.project({\n\tmedia = {\n\t\ta = \"a.mov\" -- first\n\t},\n})";
    const out5 = try addMedia(a, no_comma, "b", "\"b.mov\"");
    defer a.free(out5);
    try testing.expectEqualStrings("return cutl1ne.project({\n\tmedia = {\n\t\ta = \"a.mov\", -- first\n\t\tb = \"b.mov\",\n\t},\n})", out5);

    const empty = "return cutl1ne.project({\n\twidth = 1,\n\tmedia = {},\n})";
    const out3 = try addMedia(a, empty, "a", "\"a.mov\"");
    defer a.free(out3);
    try testing.expectEqualStrings("return cutl1ne.project({\n\twidth = 1,\n\tmedia = {\n\t\ta = \"a.mov\",\n\t},\n})", out3);

    const missing = "return cutl1ne.project({\n\twidth = 1,\n})";
    const out4 = try addMedia(a, missing, "a", "\"a.mov\"");
    defer a.free(out4);
    try testing.expectEqualStrings("return cutl1ne.project({\n\twidth = 1,\n\tmedia = {\n\t\ta = \"a.mov\",\n\t},\n})", out4);
}

test "generated fields are left alone and fields are replaced in place" {
    const a = testing.allocator;
    const generated = "local m = { a = \"a.mov\" }\nreturn cutl1ne.project({ width = 1, media = m })";
    try testing.expectError(error.Generated, addMedia(a, generated, "b", "\"b.mov\""));
    try testing.expectError(error.ParseError, addMedia(a, "return cutl1ne.project({", "b", "\"b.mov\""));
    try testing.expectError(error.NoProject, addMedia(a, "return 5", "b", "\"b.mov\""));
    const src = "-- keep me\nreturn cutl1ne.project({\n\twidth = 1,\n\ttimeline = { video = {} }, -- edited by hand\n})";
    const out = try setField(a, src, "timeline", "{ audio = {} }");
    defer a.free(out);
    try testing.expectEqualStrings("-- keep me\nreturn cutl1ne.project({\n\twidth = 1,\n\ttimeline = { audio = {} }, -- edited by hand\n})", out);
}

test "media names are identifiers unique in the project" {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("interview_a", mediaName(&buffer, "/x/Interview A.mp4", &.{}));
    try testing.expectEqualStrings("interview_a_2", mediaName(&buffer, "Interview-A.mov", &.{"interview_a"}));
    try testing.expectEqualStrings("clip_2024_01_02", mediaName(&buffer, "2024-01-02.mov", &.{}));
    try testing.expectEqualStrings("end_", mediaName(&buffer, "END.wav", &.{}));
    try testing.expectEqualStrings("clip", mediaName(&buffer, "???.mov", &.{}));
}
