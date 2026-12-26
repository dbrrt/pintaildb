//! Integers in as few bits as possible.
//!
//! Every 1024 values are a block. A block has its smallest value, and for each value the distance
//! from it, all with the same number of bits. If the values grow steadily, it has the first value
//! instead, and the distances from one value to the next. The bits of 16 values that follow each
//! other lie in 16 different words, so that a processor can take them out at the same time.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const block_rows = 1024;
const steps_flag = 0x80;

/// The most bytes that `n` values need.
pub fn limit(n: usize) usize {
    return blocksOf(n) * (1 + 16 + block_rows * 8);
}

fn blocksOf(n: usize) usize {
    return (n + block_rows - 1) / block_rows;
}

/// Bytes of the packed values, for a number of bits.
fn sizeOf(bits: usize) usize {
    return bits * (block_rows / 8);
}

/// Puts the values into `out`, which has room for `limit` of them, and returns the size. First comes
/// one byte for each block: its bits, and whether it has steps.
pub fn pack(comptime T: type, items: []const T, out: []u8) usize {
    const blocks = blocksOf(items.len);
    var at = blocks;
    for (0..blocks) |b| {
        const part = items[b * block_rows .. @min(items.len, (b + 1) * block_rows)];
        var values: [block_rows]i64 = undefined;
        for (values[0..part.len], part) |*v, x| v.* = x;
        // The rest is never read.
        @memset(values[part.len..], values[part.len - 1]);
        const min, const max = std.mem.minMax(i64, &values);
        var steps: [block_rows]i64 = undefined;
        steps[0] = values[1] -% values[0];
        for (steps[1..], values[1..], values[0 .. block_rows - 1]) |*s, x, before| s.* = x -% before;
        const least, const most = std.mem.minMax(i64, &steps);
        const bits = bitsFor(min, max);
        const step_bits = bitsFor(least, most);
        const stepping = sizeOf(step_bits) + 8 < sizeOf(bits);
        std.mem.writeInt(i64, out[at..][0..8], if (stepping) values[0] else min, .little);
        at += 8;
        if (stepping) {
            std.mem.writeInt(i64, out[at..][0..8], least, .little);
            at += 8;
        }
        const used: u8 = if (stepping) step_bits else bits;
        out[b] = used | @as(u8, if (stepping) steps_flag else 0);
        var words: [block_rows]u64 = undefined;
        const base = if (stepping) least else min;
        for (&words, if (stepping) &steps else &values) |*w, v| w.* = @bitCast(v -% base);
        switch (used) {
            inline 0...64 => |n| packBlock(n, &words, out[at..][0..comptime sizeOf(n)]),
            else => unreachable,
        }
        at += sizeOf(used);
    }
    return at;
}

fn bitsFor(min: i64, max: i64) u8 {
    return @intCast(64 - @clz(@as(u64, @bitCast(max -% min))));
}

/// The opposite of `pack`. Data of any content is safe. It is an error if its size is wrong.
pub fn unpack(comptime T: type, in: []const u8, out: []T) error{Damaged}!void {
    const blocks = blocksOf(out.len);
    if (in.len < blocks) return error.Damaged;
    var at = blocks;
    for (0..blocks) |b| {
        const bits = in[b] & ~@as(u8, steps_flag);
        const stepping = in[b] & steps_flag != 0;
        const head: usize = if (stepping) 16 else 8;
        if (bits > 64 or in.len - at < head + sizeOf(bits)) return error.Damaged;
        const base = std.mem.readInt(i64, in[at..][0..8], .little);
        const least = if (stepping) std.mem.readInt(i64, in[at + 8 ..][0..8], .little) else 0;
        at += head;
        const to = out[b * block_rows .. @min(out.len, (b + 1) * block_rows)];
        switch (bits) {
            inline 0...64 => |n| {
                const W = Word(n);
                var words: [block_rows]W align(64) = undefined;
                unpackBlock(n, in[at..][0..comptime sizeOf(n)], &words);
                // Wrong values can wrap around here. Whoever knows the range has to check it.
                if (stepping) {
                    var v = base;
                    for (to, words[0..to.len], 0..) |*o, w, i| {
                        if (i > 0) v +%= least +% @as(i64, @bitCast(@as(u64, w)));
                        o.* = @truncate(v);
                    }
                } else if (@bitSizeOf(T) <= 32 and n <= 32) {
                    const low: u32 = @truncate(@as(u64, @bitCast(base)));
                    for (to, words[0..to.len]) |*o, w| o.* = @truncate(@as(i32, @bitCast(low +% @as(u32, w))));
                } else for (to, words[0..to.len]) |*o, w| o.* = @truncate(base +% @as(i64, @bitCast(@as(u64, w))));
            },
            else => unreachable,
        }
        at += sizeOf(bits);
    }
    if (at != in.len) return error.Damaged;
}

fn Word(comptime bits: usize) type {
    return if (bits <= 32) u32 else u64;
}

fn packBlock(comptime bits: usize, words: *const [block_rows]u64, out: *[sizeOf(bits)]u8) void {
    if (bits == 0) return;
    const W = Word(bits);
    const size = @bitSizeOf(W);
    const lanes = 512 / size;
    const V = @Vector(lanes, W);
    var current: V = @splat(0);
    var filled: usize = 0;
    var at: usize = 0;
    for (0..block_rows / lanes) |r| {
        var row: V = undefined;
        inline for (0..lanes) |l| row[l] = @truncate(words[r * lanes + l]);
        current |= row << @splat(@intCast(filled));
        filled += bits;
        if (filled < size) continue;
        out[at..][0..64].* = @bitCast(@as([lanes]W, current));
        at += 64;
        filled -= size;
        current = if (filled > 0) row >> @splat(@intCast(bits - filled)) else @splat(0);
    }
}

inline fn unpackBlock(comptime bits: usize, in: *const [sizeOf(bits)]u8, words: *align(64) [block_rows]Word(bits)) void {
    if (bits == 0) return @memset(words, 0);
    const W = Word(bits);
    const size = @bitSizeOf(W);
    const lanes = 512 / size;
    const V = @Vector(lanes, W);
    const mask: V = @splat(if (bits == size) std.math.maxInt(W) else (1 << bits) - 1);
    @setEvalBranchQuota(100_000);
    inline for (0..block_rows / lanes) |r| {
        const word = r * bits / size;
        const shift = r * bits % size;
        var v: V = @bitCast(in[word * 64 ..][0..64].*);
        v >>= @splat(shift);
        if (shift + bits > size) {
            const next: V = @bitCast(in[(word + 1) * 64 ..][0..64].*);
            v |= next << @splat(size - shift);
        }
        words[r * lanes ..][0..lanes].* = v & mask;
    }
}

test "packed integers survive the round trip" {
    const gpa = std.testing.allocator;
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    for (0..600) |round| {
        inline for (.{ i8, i16, i32, i64 }) |T| {
            const n = if (round % 5 == 0) r.intRangeAtMost(usize, 1, 5) * 1024 else r.intRangeAtMost(usize, 1, 4000);
            const items = try gpa.alloc(T, n);
            defer gpa.free(items);
            const shift = r.uintLessThan(u16, @bitSizeOf(T));
            const base = r.int(T);
            var last = base;
            for (items, 0..) |*x, i| {
                const noise = r.int(T) >> @intCast(shift);
                x.* = switch (round % 4) {
                    0 => noise,
                    1 => base +% noise,
                    // Steps that are nearly equal, also over the end of the range.
                    2 => last +% 3 +% (noise & 1),
                    else => if (i % 700 < 500) base else noise,
                };
                last = x.*;
            }
            const bytes = try gpa.alloc(u8, limit(n));
            defer gpa.free(bytes);
            const size = pack(T, items, bytes);
            const back = try gpa.alloc(T, n);
            defer gpa.free(back);
            try unpack(T, bytes[0..size], back);
            try std.testing.expectEqualSlices(T, items, back);
            try std.testing.expectError(error.Damaged, unpack(T, bytes[0 .. size - 1], back));
            // Damage gives other values, or an error, but no crash.
            for (0..4) |_| {
                bytes[r.uintLessThan(usize, size)] = r.int(u8);
                bytes[r.uintLessThan(usize, blocksOf(n))] = r.int(u8);
                unpack(T, bytes[0..size], back) catch {};
            }
        }
    }
}

test "steady values need few bits" {
    var items: [4096]i64 = undefined;
    for (&items, 0..) |*x, i| x.* = 1_000_000_000_000 + @as(i64, @intCast(i * 7));
    var bytes: [limit(4096)]u8 = undefined;
    try std.testing.expectEqual(4 * 17, pack(i64, &items, &bytes));
}
