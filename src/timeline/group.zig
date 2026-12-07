//! Clips handled together: several selected at once, and clips linked to them.
//! A group moves by the same time, and by the same number of tracks of each
//! clip's own kind, so a video on V1 moved to V2 takes its sound from A1 to A2.
const std = @import("std");
const model = @import("model.zig");
const Timeline = model.Timeline;
const Kind = model.Kind;

/// A clip by where it is now: its track and its place on that track.
pub const Ref = struct { track: usize, clip: usize };

/// A clip by what stays true when the file is written and read back, which
/// lists video tracks before audio ones: its kind of track, which of those it
/// is, and when it starts.
pub const Slot = struct { kind: Kind, ordinal: usize, at: i64 };

/// How many tracks of track `ti`'s kind come before it.
pub fn ordinalOf(t: Timeline, ti: usize) usize {
    var n: usize = 0;
    for (t.tracks.items[0..ti]) |track| n += @intFromBool(track.kind == t.tracks.items[ti].kind);
    return n;
}

/// The track that's `ordinal` among those of `kind`, if there are that many.
pub fn trackOf(t: Timeline, kind: Kind, ordinal: usize) ?usize {
    var n: usize = 0;
    for (t.tracks.items, 0..) |track, ti| if (track.kind == kind) {
        if (n == ordinal) return ti;
        n += 1;
    };
    return null;
}

pub fn slotOf(t: Timeline, ref: Ref) Slot {
    return .{ .kind = t.tracks.items[ref.track].kind, .ordinal = ordinalOf(t, ref.track), .at = t.tracks.items[ref.track].clips.items[ref.clip].at };
}

pub fn find(t: Timeline, slot: Slot) ?Ref {
    const ti = trackOf(t, slot.kind, slot.ordinal) orelse return null;
    for (t.tracks.items[ti].clips.items, 0..) |clip, ci| if (clip.at == slot.at) return .{ .track = ti, .clip = ci };
    return null;
}

/// Where `ref` is in `refs`, if it is.
pub fn indexOf(refs: []const Ref, ref: Ref) ?usize {
    for (refs, 0..) |r, i| if (r.track == ref.track and r.clip == ref.clip) return i;
    return null;
}

pub fn has(refs: []const Ref, ref: Ref) bool {
    return indexOf(refs, ref) != null;
}

/// Adds the clips linked to any in `refs`, once each.
pub fn addPartners(allocator: std.mem.Allocator, t: Timeline, refs: *std.ArrayList(Ref)) !void {
    const start = refs.items.len;
    for (0..start) |i| {
        const ref = refs.items[i];
        const link = t.tracks.items[ref.track].clips.items[ref.clip].link orelse continue;
        for (t.tracks.items, 0..) |track, ti| for (track.clips.items, 0..) |clip, ci| {
            const other = Ref{ .track = ti, .clip = ci };
            if (clip.link == link and !has(refs.items, other)) try refs.append(allocator, other);
        };
    }
}

/// The clips linked to `ref`, not counting it.
pub fn partners(allocator: std.mem.Allocator, t: Timeline, ref: Ref) !std.ArrayList(Ref) {
    var out: std.ArrayList(Ref) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, ref);
    try addPartners(allocator, t, &out);
    _ = out.orderedRemove(0);
    return out;
}

/// `base` with `members` moved `dt` frames later and `tracks` tracks further
/// down among their kind, adding tracks they need. `slots` gets each member's
/// new slot, in order. Fails with `error.DoesntFit` when a clip would start
/// before 0, sit above the first track, or overlap another.
pub fn move(allocator: std.mem.Allocator, base: Timeline, members: []const Ref, dt: i64, tracks: isize, slots: []Slot) !Timeline {
    std.debug.assert(slots.len == members.len);
    var next = try base.clone(allocator);
    errdefer next.deinit(allocator);
    const moved = try allocator.alloc(model.Clip, members.len);
    defer allocator.free(moved);
    for (members, moved, slots) |ref, *clip, *slot| {
        const was = slotOf(base, ref);
        const ordinal = @as(isize, @intCast(was.ordinal)) + tracks;
        clip.* = base.tracks.items[ref.track].clips.items[ref.clip];
        clip.at += dt;
        if (clip.at < 0 or ordinal < 0) return error.DoesntFit;
        slot.* = .{ .kind = was.kind, .ordinal = @intCast(ordinal), .at = clip.at };
    }
    // Take the members out, last first on each track so places stay right.
    const order = try allocator.dupe(Ref, members);
    defer allocator.free(order);
    std.mem.sort(Ref, order, {}, struct {
        fn later(_: void, a: Ref, b: Ref) bool {
            return if (a.track != b.track) a.track > b.track else a.clip > b.clip;
        }
    }.later);
    for (order) |ref| next.tracks.items[ref.track].removeClip(allocator, ref.clip);
    // `moved` holds the base's clips, so each goes in as its own copy.
    for (moved, slots) |clip, slot| {
        while (trackOf(next, slot.kind, slot.ordinal) == null) try next.tracks.append(allocator, .{ .kind = slot.kind });
        const track = &next.tracks.items[trackOf(next, slot.kind, slot.ordinal).?];
        if (!track.fits(clip, null)) return error.DoesntFit;
        try track.clips.append(allocator, try clip.clone(allocator));
        track.sort();
    }
    return next;
}

const testing = std.testing;

fn timeline(allocator: std.mem.Allocator) !Timeline {
    var t = Timeline{};
    errdefer t.deinit(allocator);
    try t.tracks.append(allocator, .{ .kind = .video });
    try t.tracks.append(allocator, .{ .kind = .video });
    try t.tracks.append(allocator, .{ .kind = .audio });
    try t.tracks.items[0].clips.append(allocator, .{ .media = 0, .at = 0, .from = 0, .to = 48, .link = 1 });
    try t.tracks.items[0].clips.append(allocator, .{ .media = 1, .at = 100, .from = 0, .to = 24 });
    try t.tracks.items[2].clips.append(allocator, .{ .media = 0, .at = 0, .from = 0, .to = 48, .link = 1 });
    return t;
}

test "linked clips come along, once each" {
    const a = testing.allocator;
    var t = try timeline(a);
    defer t.deinit(a);
    var refs: std.ArrayList(Ref) = .empty;
    defer refs.deinit(a);
    try refs.append(a, .{ .track = 0, .clip = 0 });
    try refs.append(a, .{ .track = 2, .clip = 0 });
    try addPartners(a, t, &refs);
    try testing.expectEqual(@as(usize, 2), refs.items.len);
    var linked = try partners(a, t, .{ .track = 0, .clip = 0 });
    defer linked.deinit(a);
    try testing.expectEqualSlices(Ref, &.{.{ .track = 2, .clip = 0 }}, linked.items);
}

test "moving a video down a track takes its sound down one too, adding the track" {
    const a = testing.allocator;
    var t = try timeline(a);
    defer t.deinit(a);
    const members = [_]Ref{ .{ .track = 0, .clip = 0 }, .{ .track = 2, .clip = 0 } };
    var slots: [2]Slot = undefined;
    var moved = try move(a, t, &members, 10, 1, &slots);
    defer moved.deinit(a);
    // V2 has the picture and a new A2 the sound, both 10 frames later.
    try testing.expectEqual(Slot{ .kind = .video, .ordinal = 1, .at = 10 }, slots[0]);
    try testing.expectEqual(Slot{ .kind = .audio, .ordinal = 1, .at = 10 }, slots[1]);
    try testing.expectEqual(@as(usize, 2), moved.count(.audio));
    const sound = find(moved, slots[1]).?;
    try testing.expectEqual(@as(?u32, 1), moved.tracks.items[sound.track].clips.items[sound.clip].link);
    try testing.expectEqual(@as(usize, 1), moved.tracks.items[0].clips.items.len);
    // The original stays as it was.
    try testing.expectEqual(@as(i64, 0), t.tracks.items[0].clips.items[0].at);
}

test "a group can't land on another clip, before the start, or above the first track" {
    const a = testing.allocator;
    var t = try timeline(a);
    defer t.deinit(a);
    const members = [_]Ref{.{ .track = 0, .clip = 0 }};
    var slots: [1]Slot = undefined;
    try testing.expectError(error.DoesntFit, move(a, t, &members, 80, 0, &slots));
    try testing.expectError(error.DoesntFit, move(a, t, &members, -1, 0, &slots));
    try testing.expectError(error.DoesntFit, move(a, t, &members, 0, -1, &slots));
    // Two clips on a track move together past nothing in their way.
    const both = [_]Ref{ .{ .track = 0, .clip = 0 }, .{ .track = 0, .clip = 1 } };
    var two: [2]Slot = undefined;
    var moved = try move(a, t, &both, 20, 0, &two);
    defer moved.deinit(a);
    try testing.expectEqual(@as(i64, 20), moved.tracks.items[0].clips.items[0].at);
    try testing.expectEqual(@as(i64, 120), moved.tracks.items[0].clips.items[1].at);
}

test "cutting a linked clip cuts its partner, and the halves stay linked in pairs" {
    const a = testing.allocator;
    var t = try timeline(a);
    defer t.deinit(a);
    try testing.expectEqual(@as(usize, 2), try t.split(a, 24, 0));
    const halves = [_]model.Clip{ t.tracks.items[0].clips.items[1], t.tracks.items[2].clips.items[1] };
    try testing.expectEqual(@as(?u32, 1), t.tracks.items[0].clips.items[0].link);
    try testing.expectEqual(@as(?u32, 1), t.tracks.items[2].clips.items[0].link);
    try testing.expectEqual(@as(?u32, 2), halves[0].link);
    try testing.expectEqual(@as(?u32, 2), halves[1].link);
}
