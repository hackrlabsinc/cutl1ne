//! What the About section shows: cutl1ne's version and license, and the
//! components it's built on with the licenses they're under.
const std = @import("std");
const builtin = @import("builtin");
const build_info = @import("build_info");
const s = @import("chezui-sdl").c;
const stream = @import("media/stream.zig");

pub const version = build_info.version;

/// cutl1ne's license, in brief.
pub const license =
    "cutl1ne is source-available. It's free for individuals and for organizations " ++
    "with under US$100,000 in annual recurring revenue. Organizations at or above " ++
    "that need a paid license, which funds cutl1ne's development.";

pub const Notice = struct {
    name: []const u8,
    /// The version in use, when it's known.
    version: []const u8 = "",
    license: []const u8,
};

pub const build_mode = switch (builtin.mode) {
    .Debug => "Debug build",
    .ReleaseSafe, .ReleaseFast, .ReleaseSmall => "Release build",
};

fn sdlVersion(buffer: []u8, n: c_int) []const u8 {
    return std.fmt.bufPrint(buffer, "{d}.{d}.{d}", .{ @divTrunc(n, 1_000_000), @mod(@divTrunc(n, 1000), 1000), @mod(n, 1000) }) catch "";
}

/// FFmpeg encoders cutl1ne exports with, by the build option that includes them.
const encoders = [_]struct { option: []const u8, notice: Notice }{
    .{ .option = "--enable-libx264", .notice = .{ .name = "x264, for H.264", .license = "GPL-2.0-or-later" } },
    .{ .option = "--enable-libx265", .notice = .{ .name = "x265, for HEVC", .license = "GPL-2.0-or-later" } },
    .{ .option = "--enable-libsvtav1", .notice = .{ .name = "SVT-AV1, for AV1", .license = "BSD-3-Clause-Clear" } },
    .{ .option = "--enable-libvpx", .notice = .{ .name = "libvpx, for VP9", .license = "BSD-3-Clause" } },
    .{ .option = "--enable-libopus", .notice = .{ .name = "Opus", .license = "BSD-3-Clause" } },
    .{ .option = "--enable-libmp3lame", .notice = .{ .name = "LAME, for MP3", .license = "LGPL-2.0-or-later" } },
};

/// Versions read when the list is made, kept with it.
pub const Notices = struct {
    items: [32]Notice = undefined,
    len: usize = 0,
    sdl: [16]u8 = undefined,
    ttf: [16]u8 = undefined,

    pub fn slice(self: *const Notices) []const Notice {
        return self.items[0..self.len];
    }

    fn add(self: *Notices, notice: Notice) void {
        if (self.len == self.items.len) return;
        self.items[self.len] = notice;
        self.len += 1;
    }
};

/// The components in this build, with what they report about themselves where they can.
pub fn notices(out: *Notices) void {
    out.len = 0;
    out.add(.{ .name = "SDL", .version = sdlVersion(&out.sdl, s.SDL_GetVersion()), .license = "Zlib" });
    out.add(.{ .name = "SDL_ttf", .version = sdlVersion(&out.ttf, s.TTF_Version()), .license = "Zlib" });
    out.add(.{ .name = "FreeType", .license = "FTL or GPL-2.0-or-later" });
    out.add(.{ .name = "HarfBuzz", .license = "MIT" });
    out.add(.{ .name = "FFmpeg", .version = stream.ffmpegVersion(), .license = stream.ffmpegLicense() });
    const configuration = stream.ffmpegConfiguration();
    for (encoders) |encoder| {
        if (std.mem.indexOf(u8, configuration, encoder.option) != null) out.add(encoder.notice);
    }
    out.add(.{ .name = "Luau", .version = build_info.luau_version, .license = "MIT" });
    out.add(.{ .name = "Inter typeface", .license = "OFL-1.1" });
    out.add(.{ .name = "Lucide icons", .license = "ISC" });
    if (builtin.os.tag == .linux) out.add(.{ .name = "ATK, AT-SPI, and GLib", .license = "LGPL-2.1-or-later" });
}

test "the list names this build's FFmpeg and its encoders" {
    var list = Notices{};
    notices(&list);
    var ffmpeg: ?Notice = null;
    for (list.slice()) |n| if (std.mem.eql(u8, n.name, "FFmpeg")) {
        ffmpeg = n;
    };
    try std.testing.expect(ffmpeg.?.version.len > 0 and ffmpeg.?.license.len > 0);
    try std.testing.expect(list.len >= 8);
}
