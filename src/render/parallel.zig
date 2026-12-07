//! Splits per-pixel work across the processor's cores. Each call starts its
//! threads and waits for them, which costs far less than the work it splits.
const std = @import("std");

/// The most threads one call uses, so rendering leaves room for decoding and
/// the rest of the editor.
const most = 8;
/// Below this many items, splitting costs more than it saves.
const least_each = 16_384;

/// Runs `work(context, first, last)` over `0..count`, split into ranges that
/// run at the same time. Ranges start at multiples of `step`, such as 4 for
/// RGBA bytes.
pub fn split(count: usize, step: usize, context: anytype, comptime work: fn (@TypeOf(context), usize, usize) void) void {
    const cores = std.Thread.getCpuCount() catch 1;
    const parts = std.math.clamp(@min(cores, count / least_each), 1, most);
    if (parts == 1) return work(context, 0, count);
    const each = (count / parts / step + 1) * step;
    var threads: [most]?std.Thread = @splat(null);
    var first: usize = each;
    for (threads[0 .. parts - 1]) |*thread| {
        if (first >= count) break;
        const last = @min(count, first + each);
        thread.* = std.Thread.spawn(.{}, work, .{ context, first, last }) catch blk: {
            work(context, first, last);
            break :blk null;
        };
        first = last;
    }
    work(context, 0, @min(count, each));
    for (threads) |thread| if (thread) |t| t.join();
}

test "every item is worked on once, however the work splits" {
    const seen = try std.testing.allocator.alloc(u8, 100_000 * 4);
    defer std.testing.allocator.free(seen);
    @memset(seen, 0);
    split(seen.len, 4, seen, struct {
        fn mark(items: []u8, first: usize, last: usize) void {
            std.debug.assert(first % 4 == 0);
            for (items[first..last]) |*item| item.* += 1;
        }
    }.mark);
    for (seen) |item| try std.testing.expectEqual(@as(u8, 1), item);
}
