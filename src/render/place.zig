//! Where a clip's picture sits in the frame: fitted inside it, then moved,
//! scaled, and turned by the clip's properties. Rendering draws it there, and
//! the viewer finds and handles it there.
const std = @import("std");
const model = @import("../timeline/model.zig");

pub const Placement = struct {
    /// The picture's center, in frame pixels from the top left.
    center: [2]f32,
    /// The picture's width and height before it turns.
    size: [2]f32,
    /// Clockwise turn, in degrees.
    rotation: f32,

    /// Places a picture `base` pixels big at full scale in a frame `frame`
    /// pixels big: scaled by `scale`, its center moved by `x` and `y` shares of
    /// the frame, and turned `rotation` degrees.
    pub fn of(frame: [2]f32, base: [2]f32, x: f32, y: f32, scale: f32, rotation: f32) Placement {
        return .{
            .center = .{ frame[0] / 2 + x * frame[0], frame[1] / 2 + y * frame[1] },
            .size = .{ base[0] * scale, base[1] * scale },
            .rotation = rotation,
        };
    }

    /// Where clip `clip` puts a picture `base` pixels big at source frame `at`.
    pub fn ofClip(frame: [2]f32, base: [2]f32, clip: *const model.Clip, at: f64) Placement {
        return of(frame, base, clip.value(.x, at), clip.value(.y, at), clip.value(.scale, at), clip.value(.rotation, at));
    }

    /// The largest size a picture `source` pixels big has inside `frame`, as
    /// footage shows at full scale.
    pub fn fitted(frame: [2]f32, source: [2]f32) [2]f32 {
        const fit = if (source[0] > 0 and source[1] > 0) @min(frame[0] / source[0], frame[1] / source[1]) else 0;
        return .{ source[0] * fit, source[1] * fit };
    }

    pub fn turned(self: Placement) bool {
        return @mod(self.rotation, 360) != 0;
    }

    /// The corners, clockwise from the top left as the picture is before it turns.
    pub fn corners(self: Placement) [4][2]f32 {
        const hw = self.size[0] / 2;
        const hh = self.size[1] / 2;
        const offsets = [4][2]f32{ .{ -hw, -hh }, .{ hw, -hh }, .{ hw, hh }, .{ -hw, hh } };
        var out: [4][2]f32 = undefined;
        for (offsets, &out) |o, *corner| corner.* = self.fromLocal(o);
        return out;
    }

    /// A point given relative to the picture's center, before it turns, in frame pixels.
    pub fn fromLocal(self: Placement, local: [2]f32) [2]f32 {
        const angle = std.math.degreesToRadians(self.rotation);
        const cos = @cos(angle);
        const sin = @sin(angle);
        return .{ self.center[0] + local[0] * cos - local[1] * sin, self.center[1] + local[0] * sin + local[1] * cos };
    }

    /// Frame point `p` relative to the picture's center, before it turns.
    pub fn toLocal(self: Placement, p: [2]f32) [2]f32 {
        const angle = std.math.degreesToRadians(self.rotation);
        const cos = @cos(angle);
        const sin = @sin(angle);
        const dx = p[0] - self.center[0];
        const dy = p[1] - self.center[1];
        return .{ dx * cos + dy * sin, -dx * sin + dy * cos };
    }

    /// Whether frame point `p` is on the picture.
    pub fn contains(self: Placement, p: [2]f32) bool {
        const local = self.toLocal(p);
        return @abs(local[0]) <= self.size[0] / 2 and @abs(local[1]) <= self.size[1] / 2;
    }

    /// The smallest upright box around the picture, in frame pixels.
    pub fn bounds(self: Placement) [4]f32 {
        var box = [4]f32{ std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
        for (self.corners()) |corner| {
            box[0] = @min(box[0], corner[0]);
            box[1] = @min(box[1], corner[1]);
            box[2] = @max(box[2], corner[0]);
            box[3] = @max(box[3], corner[1]);
        }
        return box;
    }
};

test "pictures fit the frame, then move, scale, and turn about their center" {
    const frame = [2]f32{ 1920, 1080 };
    // A 4:3 picture fits the height.
    const base = Placement.fitted(frame, .{ 640, 480 });
    const whole = Placement.of(frame, base, 0, 0, 1, 0);
    try std.testing.expectEqual([2]f32{ 1440, 1080 }, whole.size);
    try std.testing.expectEqual([2]f32{ 960, 540 }, whole.center);
    // Half size, a quarter of the frame to the right.
    const moved = Placement.of(frame, base, 0.25, 0, 0.5, 0);
    try std.testing.expectEqual([2]f32{ 1440, 540 }, moved.center);
    try std.testing.expect(moved.contains(.{ 1440 + 350, 540 }) and !moved.contains(.{ 1440 + 370, 540 }));
    // Turned a quarter, it's taller than wide.
    const turned = Placement.of(frame, base, 0, 0, 0.5, 90);
    const box = turned.bounds();
    try std.testing.expectApproxEqAbs(@as(f32, 540), box[2] - box[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 720), box[3] - box[1], 0.01);
    const local = turned.toLocal(turned.fromLocal(.{ 100, -50 }));
    try std.testing.expectApproxEqAbs(@as(f32, 100), local[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, -50), local[1], 0.01);
}
