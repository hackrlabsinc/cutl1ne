//! Color grading: how a clip's colors change, from the way its camera
//! recorded them to the finished look. A grade goes in this order:
//!
//! 1. Input: the camera's encoding is undone into linear light. Rec. 709 is
//!    taken as display gamma 2.4; S-Log3 through Sony's curve, from its
//!    S-Gamut3 or S-Gamut3.Cine colors into Rec. 709's.
//! 2. Exposure, in stops, and white balance, by temperature and tint.
//! 3. Back to Rec. 709 for display; log footage through a filmic curve that
//!    rolls highlights off rather than clipping them.
//! 4. Lift, gamma, and gain wheels, then brightness, contrast, and saturation,
//!    then curves: a master curve for all channels, then one for each.
//! 5. A LUT for the look, mixed in by its strength. Grading happens under it,
//!    so a camera's own LUT works too, with Input left at Rec. 709.
//!
//! All of it is a change of color alone, so it's baked into a `Cube` once per
//! set of values, and each pixel costs one lookup.
const std = @import("std");
const parallel = @import("parallel.zig");
const ui = @import("chezui");

const model = @import("../timeline/model.zig");

pub const Input = model.ColorInput;
pub const Wheel = model.Wheel;

/// Tone curves: a master curve for every channel, then one for each.
pub const Curves = struct {
    master: ui.Curve = .{},
    red: ui.Curve = .{},
    green: ui.Curve = .{},
    blue: ui.Curve = .{},

    pub fn isIdentity(self: Curves) bool {
        return self.master.isIdentity() and self.red.isIdentity() and self.green.isIdentity() and self.blue.isIdentity();
    }

    pub fn channel(self: *const Curves, c: usize) *const ui.Curve {
        return switch (c) {
            0 => &self.red,
            1 => &self.green,
            else => &self.blue,
        };
    }
};

/// The color a wheel shows at `angle` radians, as RGB from 0 to 1.
pub fn hueAt(angle: f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, 0..) |*o, c| o.* = 0.5 + 0.5 * @cos(angle - @as(f32, @floatFromInt(c)) * std.math.tau / 3);
    return out;
}

pub const Grade = struct {
    input: Input = .rec709,
    /// Stops brighter or darker, from -4 to 4.
    exposure: f32 = 0,
    /// From -1, cooler, to 1, warmer.
    temperature: f32 = 0,
    /// From -1, greener, to 1, more magenta.
    tint: f32 = 0,
    lift: Wheel = .{},
    gamma: Wheel = .{},
    gain: Wheel = .{},
    brightness: f32 = 0,
    contrast: f32 = 0,
    saturation: f32 = 0,
    lut: ?*const Lut = null,
    /// How much of the LUT's look shows, from 0 to 1.
    lut_mix: f32 = 1,
    curves: ?*const Curves = null,

    /// Whether only brightness, contrast, and saturation change, which a
    /// matrix does exactly and faster than a cube.
    pub fn simple(self: Grade) bool {
        return self.input == .rec709 and self.exposure == 0 and self.temperature == 0 and self.tint == 0 and
            self.lift.isZero() and self.gamma.isZero() and self.gain.isZero() and (self.lut == null or self.lut_mix == 0) and
            (self.curves == null or self.curves.?.isIdentity());
    }

    /// Whether the picture changes at all.
    pub fn none(self: Grade) bool {
        return self.simple() and self.brightness == 0 and self.contrast == 0 and self.saturation == 0;
    }

    /// Whether the input stretches the recorded colors far enough that 8 bits
    /// would show as bands.
    pub fn wantsDepth(self: Grade) bool {
        return self.input != .rec709;
    }

    /// Identifies the grade's values, so a cube is baked again only when they change.
    pub fn key(self: Grade) u64 {
        var copy = self;
        const lut: usize = if (self.lut) |l| @intFromPtr(l) else 0;
        copy.lut = null;
        copy.curves = null;
        var hash = std.hash.Wyhash.init(lut);
        hash.update(std.mem.asBytes(&copy));
        // Curves count by their shape, wherever they're kept.
        if (self.curves) |curves| inline for (.{ "master", "red", "green", "blue" }) |name| {
            const curve = @field(curves, name);
            hash.update(std.mem.sliceAsBytes(curve.slice()));
        };
        return hash.final();
    }

    /// One color through the whole grade; channels from 0 to 1.
    pub fn apply(self: Grade, rgb: [3]f32) [3]f32 {
        // Into linear light.
        var lin: [3]f32 = undefined;
        switch (self.input) {
            .rec709 => for (&lin, rgb) |*l, v| {
                l.* = std.math.pow(f32, @max(v, 0), display_gamma);
            },
            .slog3_cine, .slog3 => {
                var scene: [3]f32 = undefined;
                for (&scene, rgb) |*l, v| l.* = slog3ToLinear(v);
                lin = multiply(if (self.input == .slog3_cine) cine_to_709 else sgamut3_to_709, scene);
            },
        }
        // Exposure and white balance.
        const stops = std.math.exp2(self.exposure);
        const balance = whiteBalance(self.temperature, self.tint);
        for (&lin, balance) |*l, b| l.* *= stops * b;
        // Back to display.
        var v: [3]f32 = undefined;
        for (&v, lin) |*out, l| {
            const shown = if (self.input == .rec709) @max(l, 0) else filmic(@max(l, 0));
            out.* = std.math.pow(f32, shown, 1 / display_gamma);
        }
        // Lift, gamma, and gain, for each channel.
        const lift = self.lift.offsets();
        const gamma = self.gamma.offsets();
        const gain = self.gain.offsets();
        for (&v, 0..) |*x, c| {
            const lift_c = 0.25 * self.lift.master + 0.15 * lift[c];
            const gain_c = 1 + self.gain.master + 0.3 * gain[c];
            const gamma_c = std.math.exp2(self.gamma.master + 0.3 * gamma[c]);
            const lifted = x.* * gain_c + lift_c * (1 - x.*);
            x.* = std.math.pow(f32, @max(lifted, 0), 1 / gamma_c);
        }
        // Brightness, contrast about middle gray, and saturation about each
        // color's own gray, as the matrix path does them.
        for (&v) |*x| {
            const b = self.brightness;
            x.* = if (b > 0) x.* + (1 - x.*) * b else x.* * (1 + b);
            x.* = (x.* - 0.5) * (1 + self.contrast) + 0.5;
        }
        const gray = 0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2];
        for (&v) |*x| x.* = gray + (x.* - gray) * (1 + self.saturation);
        for (&v) |*x| x.* = std.math.clamp(x.*, 0, 1);
        if (self.curves) |curves| for (&v, 0..) |*x, c| {
            x.* = curves.channel(c).at(curves.master.at(x.*));
        };
        // The look.
        if (self.lut) |lut| if (self.lut_mix > 0) {
            const looked = lut.sample(v);
            for (&v, looked) |*x, l| x.* += (l - x.*) * std.math.clamp(self.lut_mix, 0, 1);
        };
        for (&v) |*x| x.* = std.math.clamp(x.*, 0, 1);
        return v;
    }
};

/// Rec. 709 shown on a display with gamma 2.4, as BT.1886 describes.
const display_gamma: f32 = 2.4;

/// Sony's S-Log3: a code value from 0 to 1 into scene-linear light, where 18%
/// gray is 0.18. Code values are as the camera stores them, out of 1023: log
/// footage is decoded without stretching video levels.
pub fn slog3ToLinear(stored: f32) f32 {
    const code = stored * 1023;
    return if (code >= 171.2102946929)
        std.math.pow(f32, 10, (code - 420) / 261.5) * (0.18 + 0.01) - 0.01
    else
        (code - 95) * 0.01125 / (171.2102946929 - 95);
}

/// A filmic curve from scene-linear light to display-linear, rolling bright
/// values off toward white: Krzysztof Narkowicz's fit of the ACES look, which
/// shows 18% gray at about 44% once encoded for display.
fn filmic(x: f32) f32 {
    const v = x * 0.6;
    return std.math.clamp((v * (2.51 * v + 0.03)) / (v * (2.43 * v + 0.59) + 0.14), 0, 1);
}

/// Gains for each channel that warm or cool and tint the picture, keeping its brightness.
fn whiteBalance(temperature: f32, tint: f32) [3]f32 {
    const gains = [3]f32{ 1 + 0.3 * temperature, 1 - 0.3 * tint, 1 - 0.3 * temperature };
    const luma = 0.2126 * gains[0] + 0.7152 * gains[1] + 0.0722 * gains[2];
    return .{ gains[0] / luma, gains[1] / luma, gains[2] / luma };
}

const Matrix = [3][3]f32;

fn multiply(m: Matrix, v: [3]f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, m) |*o, row| o.* = row[0] * v[0] + row[1] * v[1] + row[2] * v[2];
    return out;
}

// --- Gamuts --------------------------------------------------------------------

/// Chromaticities of a gamut's red, green, and blue, with D65 white.
const Primaries = [3][2]f64;
const d65 = [2]f64{ 0.3127, 0.3290 };
const rec709_primaries = Primaries{ .{ 0.640, 0.330 }, .{ 0.300, 0.600 }, .{ 0.150, 0.060 } };
const sgamut3_cine_primaries = Primaries{ .{ 0.766, 0.275 }, .{ 0.225, 0.800 }, .{ 0.089, -0.087 } };
const sgamut3_primaries = Primaries{ .{ 0.730, 0.280 }, .{ 0.140, 0.855 }, .{ 0.100, -0.050 } };

const cine_to_709 = convert(sgamut3_cine_primaries, rec709_primaries);
const sgamut3_to_709 = convert(sgamut3_primaries, rec709_primaries);

/// The matrix taking linear colors in gamut `from` to gamut `to`, both D65.
fn convert(comptime from: Primaries, comptime to: Primaries) Matrix {
    @setEvalBranchQuota(10_000);
    const m = mul(invert(toXyz(to)), toXyz(from));
    var out: Matrix = undefined;
    for (0..3) |r| for (0..3) |c| {
        out[r][c] = @floatCast(m[r][c]);
    };
    return out;
}

const M64 = [3][3]f64;

/// The matrix from linear RGB in `p` to CIE XYZ, so that white is D65.
fn toXyz(p: Primaries) M64 {
    var columns: M64 = undefined;
    for (0..3) |c| {
        const x = p[c][0];
        const y = p[c][1];
        columns[0][c] = x / y;
        columns[1][c] = 1;
        columns[2][c] = (1 - x - y) / y;
    }
    const white = [3]f64{ d65[0] / d65[1], 1, (1 - d65[0] - d65[1]) / d65[1] };
    const inv = invert(columns);
    var s: [3]f64 = undefined;
    for (0..3) |r| s[r] = inv[r][0] * white[0] + inv[r][1] * white[1] + inv[r][2] * white[2];
    for (0..3) |r| for (0..3) |c| {
        columns[r][c] *= s[c];
    };
    return columns;
}

fn mul(a: M64, b: M64) M64 {
    var out: M64 = undefined;
    for (0..3) |r| for (0..3) |c| {
        out[r][c] = a[r][0] * b[0][c] + a[r][1] * b[1][c] + a[r][2] * b[2][c];
    };
    return out;
}

fn invert(m: M64) M64 {
    const det = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) -
        m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) +
        m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0]);
    var out: M64 = undefined;
    for (0..3) |r| for (0..3) |c| {
        // The cofactor of (c, r), over the determinant.
        const r1 = (c + 1) % 3;
        const r2 = (c + 2) % 3;
        const c1 = (r + 1) % 3;
        const c2 = (r + 2) % 3;
        out[r][c] = (m[r1][c1] * m[r2][c2] - m[r1][c2] * m[r2][c1]) / det;
    };
    return out;
}

// --- Cubes ---------------------------------------------------------------------

/// A grade baked into a lattice of colors, `size` along each side, which
/// pixels look up between. 33 points a side keep the error below what 8 bits show.
pub const Cube = struct {
    pub const size = 33;
    /// Output colors, red fastest, as 16-bit fractions of full.
    data: [size * size * size][3]u16 = undefined,
    key: u64 = 0,

    pub fn bake(self: *Cube, grade: Grade) void {
        const last: f32 = size - 1;
        for (0..size) |b| for (0..size) |g| for (0..size) |r| {
            const out = grade.apply(.{ @as(f32, @floatFromInt(r)) / last, @as(f32, @floatFromInt(g)) / last, @as(f32, @floatFromInt(b)) / last });
            const i = (b * size + g) * size + r;
            for (0..3) |c| self.data[i][c] = @intFromFloat(@round(out[c] * 65535));
        };
        self.key = grade.key();
    }

    /// The color at lattice point (r, g, b).
    inline fn at(self: *const Cube, r: usize, g: usize, b: usize) @Vector(3, f32) {
        const v = self.data[(b * size + g) * size + r];
        return .{ @floatFromInt(v[0]), @floatFromInt(v[1]), @floatFromInt(v[2]) };
    }

    /// Looks up a color with channels from 0 to `full`, between the four
    /// lattice points of the tetrahedron it's in. Returns 16-bit channels.
    inline fn lookup(self: *const Cube, rgb: [3]u32, comptime full: f32) @Vector(3, f32) {
        const scale: f32 = (size - 1) / full;
        var i: [3]usize = undefined;
        var f: [3]f32 = undefined;
        for (0..3) |c| {
            const p = @as(f32, @floatFromInt(rgb[c])) * scale;
            const base = @min(@as(usize, @intFromFloat(p)), size - 2);
            i[c] = base;
            f[c] = p - @as(f32, @floatFromInt(base));
        }
        const c000 = self.at(i[0], i[1], i[2]);
        const c111 = self.at(i[0] + 1, i[1] + 1, i[2] + 1);
        const fr = f[0];
        const fg = f[1];
        const fb = f[2];
        // The six tetrahedra, by which fraction is largest.
        if (fr >= fg) {
            if (fg >= fb) {
                const c100 = self.at(i[0] + 1, i[1], i[2]);
                const c110 = self.at(i[0] + 1, i[1] + 1, i[2]);
                return c000 + @as(@Vector(3, f32), @splat(fr)) * (c100 - c000) + @as(@Vector(3, f32), @splat(fg)) * (c110 - c100) + @as(@Vector(3, f32), @splat(fb)) * (c111 - c110);
            } else if (fr >= fb) {
                const c100 = self.at(i[0] + 1, i[1], i[2]);
                const c101 = self.at(i[0] + 1, i[1], i[2] + 1);
                return c000 + @as(@Vector(3, f32), @splat(fr)) * (c100 - c000) + @as(@Vector(3, f32), @splat(fb)) * (c101 - c100) + @as(@Vector(3, f32), @splat(fg)) * (c111 - c101);
            } else {
                const c001 = self.at(i[0], i[1], i[2] + 1);
                const c101 = self.at(i[0] + 1, i[1], i[2] + 1);
                return c000 + @as(@Vector(3, f32), @splat(fb)) * (c001 - c000) + @as(@Vector(3, f32), @splat(fr)) * (c101 - c001) + @as(@Vector(3, f32), @splat(fg)) * (c111 - c101);
            }
        } else {
            if (fb >= fg) {
                const c001 = self.at(i[0], i[1], i[2] + 1);
                const c011 = self.at(i[0], i[1] + 1, i[2] + 1);
                return c000 + @as(@Vector(3, f32), @splat(fb)) * (c001 - c000) + @as(@Vector(3, f32), @splat(fg)) * (c011 - c001) + @as(@Vector(3, f32), @splat(fr)) * (c111 - c011);
            } else if (fb >= fr) {
                const c010 = self.at(i[0], i[1] + 1, i[2]);
                const c011 = self.at(i[0], i[1] + 1, i[2] + 1);
                return c000 + @as(@Vector(3, f32), @splat(fg)) * (c010 - c000) + @as(@Vector(3, f32), @splat(fb)) * (c011 - c010) + @as(@Vector(3, f32), @splat(fr)) * (c111 - c011);
            } else {
                const c010 = self.at(i[0], i[1] + 1, i[2]);
                const c110 = self.at(i[0] + 1, i[1] + 1, i[2]);
                return c000 + @as(@Vector(3, f32), @splat(fg)) * (c010 - c000) + @as(@Vector(3, f32), @splat(fr)) * (c110 - c010) + @as(@Vector(3, f32), @splat(fb)) * (c111 - c110);
            }
        }
    }

    /// Grades RGBA pixels in place, keeping alpha, on several cores.
    pub fn apply8(self: *const Cube, rgba: []u8) void {
        const Job = struct { cube: *const Cube, rgba: []u8 };
        parallel.split(rgba.len, 4, Job{ .cube = self, .rgba = rgba }, struct {
            fn run(job: Job, first: usize, last: usize) void {
                job.cube.apply8Part(job.rgba[first..last]);
            }
        }.run);
    }

    fn apply8Part(self: *const Cube, rgba: []u8) void {
        var i: usize = 0;
        while (i + 4 <= rgba.len) : (i += 4) {
            const out = self.lookup(.{ rgba[i], rgba[i + 1], rgba[i + 2] }, 255);
            inline for (0..3) |c| rgba[i + c] = @intFromFloat(@round(out[c] * (255.0 / 65535.0)));
        }
    }

    /// Grades 16-bit RGBA pixels into 8-bit ones, keeping alpha, on several cores.
    pub fn apply16(self: *const Cube, source: []const u16, rgba: []u8) void {
        const Job = struct { cube: *const Cube, source: []const u16, rgba: []u8 };
        const count = @min(source.len, rgba.len);
        parallel.split(count, 4, Job{ .cube = self, .source = source, .rgba = rgba }, struct {
            fn run(job: Job, first: usize, last: usize) void {
                job.cube.apply16Part(job.source[first..last], job.rgba[first..last]);
            }
        }.run);
    }

    fn apply16Part(self: *const Cube, source: []const u16, rgba: []u8) void {
        var i: usize = 0;
        while (i + 4 <= source.len and i + 4 <= rgba.len) : (i += 4) {
            const out = self.lookup(.{ source[i], source[i + 1], source[i + 2] }, 65535);
            inline for (0..3) |c| rgba[i + c] = @intFromFloat(@round(out[c] * (255.0 / 65535.0)));
            rgba[i + 3] = @intCast(source[i + 3] >> 8);
        }
    }
};

// --- LUT files -----------------------------------------------------------------

/// Writes `grade` as a .cube LUT named `title`: 33 points a side, as Resolve,
/// Premiere, and other editors read them.
pub fn writeCube(writer: *std.Io.Writer, grade: Grade, title: []const u8) !void {
    const size = Cube.size;
    try writer.writeAll("# Made with cutl1ne\nTITLE \"");
    for (title) |b| try writer.writeByte(if (b == '"' or b == '\n') ' ' else b);
    try writer.print("\"\nLUT_3D_SIZE {d}\n", .{size});
    const last: f32 = size - 1;
    for (0..size) |b| for (0..size) |g| for (0..size) |r| {
        const out = grade.apply(.{ @as(f32, @floatFromInt(r)) / last, @as(f32, @floatFromInt(g)) / last, @as(f32, @floatFromInt(b)) / last });
        try writer.print("{d:.6} {d:.6} {d:.6}\n", .{ out[0], out[1], out[2] });
    };
}

/// A LUT read from a .cube file: a 3D lattice, or one curve per channel.
pub const Lut = struct {
    size: u32,
    one_d: bool,
    /// Output colors; for 3D, red fastest.
    data: [][3]f32,
    min: [3]f32 = .{ 0, 0, 0 },
    max: [3]f32 = .{ 1, 1, 1 },

    pub fn deinit(self: *Lut, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }

    /// Reads the text of a .cube file, as Adobe and Resolve write them.
    pub fn parse(allocator: std.mem.Allocator, text: []const u8) !Lut {
        var lut = Lut{ .size = 0, .one_d = false, .data = &.{} };
        var values: std.ArrayList([3]f32) = .empty;
        errdefer values.deinit(allocator);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const first = words.next() orelse continue;
            if (std.mem.eql(u8, first, "LUT_3D_SIZE") or std.mem.eql(u8, first, "LUT_1D_SIZE")) {
                lut.size = std.fmt.parseInt(u32, words.next() orelse return error.InvalidLut, 10) catch return error.InvalidLut;
                lut.one_d = first[4] == '1';
            } else if (std.mem.eql(u8, first, "DOMAIN_MIN") or std.mem.eql(u8, first, "DOMAIN_MAX")) {
                var bound: [3]f32 = undefined;
                for (&bound) |*b| b.* = std.fmt.parseFloat(f32, words.next() orelse return error.InvalidLut) catch return error.InvalidLut;
                if (first[7] == 'M' and first[8] == 'I') lut.min = bound else lut.max = bound;
            } else if (std.ascii.isDigit(first[0]) or first[0] == '-' or first[0] == '.') {
                var color: [3]f32 = undefined;
                color[0] = std.fmt.parseFloat(f32, first) catch return error.InvalidLut;
                for (color[1..]) |*c| c.* = std.fmt.parseFloat(f32, words.next() orelse return error.InvalidLut) catch return error.InvalidLut;
                try values.append(allocator, color);
            }
            // Other keywords, such as TITLE, don't change the colors.
        }
        if (lut.size < 2 or lut.size > 256) return error.InvalidLut;
        const expected: usize = if (lut.one_d) lut.size else lut.size * lut.size * lut.size;
        if (values.items.len != expected) return error.InvalidLut;
        lut.data = try values.toOwnedSlice(allocator);
        return lut;
    }

    /// The LUT's color for `rgb`, channels from 0 to 1.
    pub fn sample(self: *const Lut, rgb: [3]f32) [3]f32 {
        const last: f32 = @floatFromInt(self.size - 1);
        var p: [3]f32 = undefined;
        for (&p, 0..) |*x, c| {
            const span = self.max[c] - self.min[c];
            x.* = std.math.clamp((rgb[c] - self.min[c]) / (if (span == 0) 1 else span), 0, 1) * last;
        }
        if (self.one_d) {
            var out: [3]f32 = undefined;
            for (&out, 0..) |*o, c| {
                const i = @min(@as(usize, @intFromFloat(p[c])), self.size - 2);
                const f = p[c] - @as(f32, @floatFromInt(i));
                o.* = self.data[i][c] + (self.data[i + 1][c] - self.data[i][c]) * f;
            }
            return out;
        }
        // Between the eight lattice points around it.
        const n = self.size;
        var i: [3]usize = undefined;
        var f: [3]f32 = undefined;
        for (0..3) |c| {
            i[c] = @min(@as(usize, @intFromFloat(p[c])), n - 2);
            f[c] = p[c] - @as(f32, @floatFromInt(i[c]));
        }
        var out = [3]f32{ 0, 0, 0 };
        for (0..8) |corner| {
            const dr: usize = corner & 1;
            const dg: usize = (corner >> 1) & 1;
            const db: usize = (corner >> 2) & 1;
            const w = (if (dr == 1) f[0] else 1 - f[0]) * (if (dg == 1) f[1] else 1 - f[1]) * (if (db == 1) f[2] else 1 - f[2]);
            if (w == 0) continue;
            const v = self.data[((i[2] + db) * n + (i[1] + dg)) * n + (i[0] + dr)];
            for (0..3) |c| out[c] += v[c] * w;
        }
        return out;
    }
};

test "an empty grade leaves colors as they are, through the cube too" {
    const grade = Grade{};
    try std.testing.expect(grade.none());
    for ([_][3]f32{ .{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 0.2, 0.5, 0.9 } }) |c| {
        const out = grade.apply(c);
        for (out, c) |o, i| try std.testing.expectApproxEqAbs(i, o, 0.001);
    }
    var cube = Cube{};
    cube.bake(grade);
    var pixels = [_]u8{ 10, 128, 250, 77, 0, 255, 33, 1 };
    cube.apply8(&pixels);
    try std.testing.expectEqualSlices(u8, &.{ 10, 128, 250, 77, 0, 255, 33, 1 }, &pixels);
}

test "S-Log3 gray comes out neutral and middle gray, and exposure brightens it" {
    // 18% gray is code value 420 of 1023.
    const gray: f32 = 420.0 / 1023.0;
    try std.testing.expectApproxEqAbs(@as(f32, 0.18), slog3ToLinear(gray), 0.0001);
    for ([_]Input{ .slog3_cine, .slog3 }) |input| {
        const out = (Grade{ .input = input }).apply(.{ gray, gray, gray });
        try std.testing.expectApproxEqAbs(out[0], out[1], 0.002);
        try std.testing.expectApproxEqAbs(out[1], out[2], 0.002);
        try std.testing.expect(out[0] > 0.4 and out[0] < 0.48);
        const brighter = (Grade{ .input = input, .exposure = 1 }).apply(.{ gray, gray, gray });
        try std.testing.expect(brighter[0] > out[0] + 0.05);
    }
    // Warmer means more red than blue; a gain wheel toward red adds red.
    const warm = (Grade{ .temperature = 0.5 }).apply(.{ 0.5, 0.5, 0.5 });
    try std.testing.expect(warm[0] > warm[2]);
    const red = (Grade{ .gain = .{ .x = 1 } }).apply(.{ 0.5, 0.5, 0.5 });
    try std.testing.expect(red[0] > 0.55 and red[1] < 0.5 and red[2] < 0.5);
}

test "a grade written as a .cube reads back as the same colors" {
    const a = std.testing.allocator;
    const grade = Grade{ .exposure = 0.5, .saturation = -0.3, .gain = .{ .x = 0.4 } };
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    try writeCube(&text.writer, grade, "Warm \"day\"");
    try std.testing.expect(std.mem.startsWith(u8, text.written(), "# Made with cutl1ne\nTITLE \"Warm  day \"\nLUT_3D_SIZE 33\n"));
    var lut = try Lut.parse(a, text.written());
    defer lut.deinit(a);
    for ([_][3]f32{ .{ 0.2, 0.4, 0.6 }, .{ 0.9, 0.1, 0.5 } }) |c| {
        const want = grade.apply(c);
        const got = lut.sample(c);
        for (want, got) |w, g| try std.testing.expectApproxEqAbs(w, g, 0.01);
    }
}

test "curves shape each channel after the master" {
    var curves = Curves{};
    try std.testing.expect((Grade{ .curves = &curves }).none());
    // Master: lift the middle; red: pull it back down.
    _ = curves.master.add(0.5, 0.7);
    _ = curves.red.add(0.7, 0.5);
    const out = (Grade{ .curves = &curves }).apply(.{ 0.5, 0.5, 0.5 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), out[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), out[1], 0.001);
    // A changed curve changes the key, so cubes bake again.
    const before = (Grade{ .curves = &curves }).key();
    curves.blue.move(1, 1, 0.9);
    try std.testing.expect((Grade{ .curves = &curves }).key() != before);
}

test "LUT files read, and their look mixes in by strength" {
    const a = std.testing.allocator;
    // A 2-point cube that inverts colors.
    const text =
        \\# Inverts
        \\TITLE "Invert"
        \\LUT_3D_SIZE 2
        \\1 1 1
        \\0 1 1
        \\1 0 1
        \\0 0 1
        \\1 1 0
        \\0 1 0
        \\1 0 0
        \\0 0 0
    ;
    var lut = try Lut.parse(a, text);
    defer lut.deinit(a);
    const inverted = lut.sample(.{ 0.25, 0.5, 1 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), inverted[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), inverted[2], 0.0001);
    const half = (Grade{ .lut = &lut, .lut_mix = 0.5 }).apply(.{ 0.2, 0.2, 0.2 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), half[0], 0.001);
    // Through a 16-bit picture and the cube, white becomes black.
    var cube = Cube{};
    cube.bake(.{ .lut = &lut });
    const source = [_]u16{ 65535, 65535, 65535, 65535 };
    var out: [4]u8 = undefined;
    cube.apply16(&source, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, &out);
    try std.testing.expectError(error.InvalidLut, Lut.parse(a, "LUT_3D_SIZE 2\n0 0 0\n"));
    // A 1D LUT is a curve for each channel.
    var curve = try Lut.parse(a, "LUT_1D_SIZE 2\n0 0 0\n0.5 1 1\n");
    defer curve.deinit(a);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), curve.sample(.{ 0.5, 0.5, 0.5 })[0], 0.0001);
}
