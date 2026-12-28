//! Compression with Snappy, LZ4, zstd, gzip and Brotli, for files that are written.
//!
//! All but gzip share one search for repeated bytes, and differ in how they write it down.
const std = @import("std");
const codec = @import("codec.zig");
const brotli_format = @import("brotli.zig");
const tables = std.compress.zstd;
const Allocator = std.mem.Allocator;

/// Some bytes as they are, and then some that were there `distance` bytes before.
const Step = struct { literals: usize, match: usize, distance: usize };

/// The result is on `arena`.
pub fn compress(arena: Allocator, how: codec.Codec, in: []const u8) Allocator.Error![]const u8 {
    if (how == .none) return in;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, in.len / 2 + 64);
    switch (how) {
        .none => unreachable,
        .lz4_frame => try lz4Frame(arena, in, &out),
        .snappy => try snappy(arena, in, &out),
        .lz4 => try lz4(arena, in, &out),
        .zstd => try zstd(arena, in, &out),
        .brotli => try brotli(arena, in, &out),
        .gzip => {
            var packed_: std.Io.Writer.Allocating = try .initCapacity(arena, in.len / 2 + 64);
            const window = try arena.alloc(u8, std.compress.flate.max_window_len * 2);
            var c = std.compress.flate.Compress.init(&packed_.writer, window, .gzip, .default) catch return error.OutOfMemory;
            c.writer.writeAll(in) catch return error.OutOfMemory;
            c.finish() catch return error.OutOfMemory;
            return packed_.written();
        },
    }
    return out.items;
}

/// Matches have at least 4 bytes. The last `tail` bytes have none, and none starts in the last
/// `tail + 7`. What is left at the end belongs to no step.
fn search(arena: Allocator, in: []const u8, window: usize, tail: usize) Allocator.Error![]const Step {
    var steps: std.ArrayList(Step) = .empty;
    if (in.len < tail + 8) return steps.items;
    const bits = 15;
    const heads = try arena.alloc(u32, 1 << bits);
    @memset(heads, std.math.maxInt(u32));
    const last_start = in.len - tail - 7;
    const end = in.len - tail;
    var done: usize = 0;
    var at: usize = 0;
    while (at < last_start) {
        const word = std.mem.readInt(u32, in[at..][0..4], .little);
        const head = &heads[(word *% 0x9E3779B1) >> (32 - bits)];
        const before: usize = head.*;
        head.* = @intCast(at);
        if (before == std.math.maxInt(u32) or at - before > window or std.mem.readInt(u32, in[before..][0..4], .little) != word) {
            // Data that has no matches gets over with quickly.
            at += 1 + ((at - done) >> 6);
            continue;
        }
        var n: usize = 4;
        while (at + n + 8 <= end) {
            const different = std.mem.readInt(u64, in[at + n ..][0..8], .little) ^ std.mem.readInt(u64, in[before + n ..][0..8], .little);
            n += @ctz(different) / 8;
            if (different != 0) break;
        } else while (at + n < end and in[at + n] == in[before + n]) n += 1;
        try steps.append(arena, .{ .literals = at - done, .match = n, .distance = at - before });
        at += n;
        done = at;
    }
    return steps.items;
}

fn snappy(arena: Allocator, in: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    var length = in.len;
    while (length >= 128) : (length >>= 7) try out.append(arena, @as(u8, @truncate(length)) | 128);
    try out.append(arena, @intCast(length));
    const literal = struct {
        fn f(a: Allocator, to: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
            if (text.len == 0) return;
            const n = text.len - 1;
            if (n < 60) {
                try to.append(a, @intCast(n << 2));
            } else {
                const bytes: usize = if (n < 1 << 8) 1 else if (n < 1 << 16) 2 else if (n < 1 << 24) 3 else 4;
                try to.append(a, @intCast(59 + bytes << 2));
                for (0..bytes) |i| try to.append(a, @truncate(n >> @intCast(8 * i)));
            }
            try to.appendSlice(a, text);
        }
    }.f;
    var at: usize = 0;
    for (try search(arena, in, (1 << 16) - 1, 0)) |s| {
        try literal(arena, out, in[at..][0..s.literals]);
        at += s.literals + s.match;
        var left = s.match;
        while (left > 0) {
            // Not less than 4 may be left for the last one.
            const n: usize = if (left > 64 and left < 68) 60 else @min(left, 64);
            if (n >= 4 and n < 12 and s.distance < 2048) {
                try out.append(arena, @intCast(1 | n - 4 << 2 | s.distance >> 8 << 5));
                try out.append(arena, @truncate(s.distance));
            } else {
                try out.append(arena, @intCast(2 | n - 1 << 2));
                try out.append(arena, @truncate(s.distance));
                try out.append(arena, @truncate(s.distance >> 8));
            }
            left -= n;
        }
    }
    try literal(arena, out, in[at..]);
}

/// Blocks of up to 4 MiB that know nothing of each other, with a head.
fn lz4Frame(arena: Allocator, in: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    const head = [_]u8{ 0x60, 0x70 };
    try out.appendSlice(arena, &.{ 0x04, 0x22, 0x4d, 0x18 });
    try out.appendSlice(arena, &head);
    try out.append(arena, @truncate(std.hash.XxHash32.hash(0, &head) >> 8));
    var number: [4]u8 = undefined;
    var at: usize = 0;
    while (at < in.len) {
        const part = in[at..][0..@min(in.len - at, 4 << 20)];
        at += part.len;
        const small = try compress(arena, .lz4, part);
        const plain = small.len >= part.len;
        const block = if (plain) part else small;
        std.mem.writeInt(u32, &number, @as(u32, @intCast(block.len)) | @as(u32, @intFromBool(plain)) << 31, .little);
        try out.appendSlice(arena, &number);
        try out.appendSlice(arena, block);
    }
    try out.appendNTimes(arena, 0, 4);
}

/// One block without a frame, which Parquet calls LZ4_RAW.
fn lz4(arena: Allocator, in: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    const more = struct {
        fn f(a: Allocator, to: *std.ArrayList(u8), given: usize) Allocator.Error!void {
            if (given < 15) return;
            var n = given - 15;
            while (n >= 255) : (n -= 255) try to.append(a, 255);
            try to.append(a, @intCast(n));
        }
    }.f;
    var at: usize = 0;
    for (try search(arena, in, (1 << 16) - 1, 5)) |s| {
        const low: usize = @min(s.match - 4, 15);
        try out.append(arena, @intCast(@as(usize, @min(s.literals, 15)) << 4 | low));
        try more(arena, out, s.literals);
        try out.appendSlice(arena, in[at..][0..s.literals]);
        try out.append(arena, @truncate(s.distance));
        try out.append(arena, @truncate(s.distance >> 8));
        try more(arena, out, s.match - 4);
        at += s.literals + s.match;
    }
    const rest = in[at..];
    try out.append(arena, @intCast(@as(usize, @min(rest.len, 15)) << 4));
    try more(arena, out, rest.len);
    try out.appendSlice(arena, rest);
}

/// Bits from the lowest up. zstd reads them from the end.
const Bits = struct {
    arena: Allocator,
    out: *std.ArrayList(u8),
    word: u64 = 0,
    count: u7 = 0,

    fn put(b: *Bits, v: usize, n: usize) Allocator.Error!void {
        b.word |= @as(u64, v) << @intCast(b.count);
        b.count += @intCast(n);
        while (b.count >= 8) {
            try b.out.append(b.arena, @truncate(b.word));
            b.word >>= 8;
            b.count -= 8;
        }
    }
};

/// Finite state entropy with a known table: which state gives a symbol and leads to another state.
fn Coder(comptime accuracy: u4, comptime default: []const i16) type {
    return struct {
        table: codec.Fse(accuracy) = .{},

        fn init(c: *@This()) void {
            c.table.accuracy = accuracy;
            c.table.build(default) catch unreachable;
        }

        /// Writes the bits that lead from the result to `next`. Without one, any state will do.
        fn step(c: *const @This(), bits: *Bits, symbol: usize, next: ?usize) Allocator.Error!usize {
            for (c.table.states[0 .. 1 << accuracy], 0..) |s, i| {
                if (s.symbol != symbol) continue;
                const to = next orelse return i;
                if (to < s.base or to - s.base >= @as(usize, 1) << @intCast(s.bits)) continue;
                try bits.put(to - s.base, s.bits);
                return i;
            }
            unreachable; // the states of a symbol lead everywhere
        }
    };
}

fn codeOf(table: anytype, n: usize) usize {
    var i: usize = table.len - 1;
    while (table[i][0] > n) i -= 1;
    return i;
}

/// One frame that knows its size. Bytes without a match stay as they are.
fn zstd(arena: Allocator, in: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    const max_block = 1 << 17;
    var number: [8]u8 = undefined;
    try out.appendSlice(arena, &.{ 0x28, 0xB5, 0x2F, 0xFD, 0b10100000 });
    std.mem.writeInt(u32, number[0..4], @intCast(in.len), .little);
    try out.appendSlice(arena, number[0..4]);
    var lengths: Coder(6, &tables.literals_length_default_distribution) = .{};
    var matches: Coder(6, &tables.match_lengths_default_distribution) = .{};
    var distances: Coder(5, &tables.offset_codes_default_distribution) = .{};
    lengths.init();
    matches.init();
    distances.init();

    var from: usize = 0;
    while (true) {
        const block = in[from..@min(in.len, from + max_block)];
        from += block.len;
        const is_last = from == in.len;
        const head = out.items.len;
        try out.appendNTimes(arena, 0, 3);
        const steps = try search(arena, block, max_block, 0);
        var kind: usize = 0;
        if (steps.len > 0) {
            kind = 2;
            var literals = block.len;
            for (steps) |s| literals -= s.match;
            std.mem.writeInt(u32, number[0..4], @intCast(literals << 4 | 0b1100), .little);
            try out.appendSlice(arena, number[0..3]);
            var at: usize = 0;
            for (steps) |s| {
                try out.appendSlice(arena, block[at..][0..s.literals]);
                at += s.literals + s.match;
            }
            try out.appendSlice(arena, block[at..]);
            if (steps.len < 128) {
                try out.append(arena, @intCast(steps.len));
            } else if (steps.len < 0x7F00) {
                try out.appendSlice(arena, &.{ @intCast(128 + (steps.len >> 8)), @truncate(steps.len) });
            } else {
                std.mem.writeInt(u16, number[0..2], @intCast(steps.len - 0x7F00), .little);
                try out.appendSlice(arena, &.{ 255, number[0], number[1] });
            }
            try out.append(arena, 0); // the known tables
            var bits: Bits = .{ .arena = arena, .out = out };
            var states: [3]?usize = .{ null, null, null };
            var i = steps.len;
            while (i > 0) {
                i -= 1;
                const s = steps[i];
                const length = codeOf(tables.literals_length_code_table, s.literals);
                const match = codeOf(tables.match_length_code_table, s.match);
                const distance = std.math.log2_int(usize, s.distance + 3);
                states[2] = try distances.step(&bits, distance, states[2]);
                states[1] = try matches.step(&bits, match, states[1]);
                states[0] = try lengths.step(&bits, length, states[0]);
                try bits.put(s.literals - tables.literals_length_code_table[length][0], tables.literals_length_code_table[length][1]);
                try bits.put(s.match - tables.match_length_code_table[match][0], tables.match_length_code_table[match][1]);
                try bits.put(s.distance + 3 - (@as(usize, 1) << distance), distance);
            }
            try bits.put(states[1].?, 6);
            try bits.put(states[2].?, 5);
            try bits.put(states[0].?, 6);
            try bits.put(1, 1);
            if (bits.count > 0) try out.append(arena, @truncate(bits.word));
        }
        if (kind == 0 or out.items.len - head - 3 >= block.len) {
            kind = 0;
            out.shrinkRetainingCapacity(head + 3);
            try out.appendSlice(arena, block);
        }
        std.mem.writeInt(u32, number[0..4], @intCast((out.items.len - head - 3) << 3 | kind << 1 | @intFromBool(is_last)), .little);
        @memcpy(out.items[head..][0..3], number[0..3]);
        if (is_last) return;
    }
}

/// Each block has one prefix code for its literals, one for its commands and one for distances.
fn brotli(arena: Allocator, in: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    var bits: Bits = .{ .arena = arena, .out = out };
    try bits.put(0b1011, 4); // a window of 4 MiB
    const most = (1 << 22) - 16; // matches reach no further
    var from: usize = 0;
    while (from < in.len) {
        const block = in[from..@min(in.len, from + most)];
        from += block.len;
        const before = out.items.len;
        const nibbles: usize = if (block.len <= 1 << 16) 4 else if (block.len <= 1 << 20) 5 else 6;
        try bits.put((nibbles - 4) << 1, 3); // not the last one
        try bits.put(block.len - 1, 4 * nibbles);
        const start = bits;
        const size = out.items.len;
        try bits.put(0, 1); // compressed
        try brotliBlock(arena, block, &bits);
        if (out.items.len - before <= block.len) continue;
        // It is better as it was.
        out.shrinkRetainingCapacity(size);
        bits = start;
        try bits.put(1, 1);
        if (bits.count > 0) try bits.put(0, 8 - bits.count);
        try out.appendSlice(arena, block);
    }
    try bits.put(0b11, 2); // the last one, without anything
    if (bits.count > 0) try bits.put(0, 8 - bits.count);
}

fn brotliBlock(arena: Allocator, in: []const u8, bits: *Bits) Allocator.Error!void {
    const Command = struct { literals: usize, match: usize, symbol: usize, insert: usize, copy: usize, distance: ?usize, extra: usize, extra_bits: usize };
    const steps = try search(arena, in, in.len, 0);
    const commands = try arena.alloc(Command, steps.len + 1);
    const literal_counts = try arena.alloc(u32, 256);
    const command_counts = try arena.alloc(u32, brotli_format.command_symbols);
    const distance_counts = try arena.alloc(u32, 64);
    for ([_][]u32{ literal_counts, command_counts, distance_counts }) |counts| @memset(counts, 0);
    const rangeAt = struct {
        fn f(all: []const brotli_format.Range, n: usize) usize {
            var i = all.len - 1;
            while (all[i].base > n) i -= 1;
            return i;
        }
    }.f;
    var last: usize = 4;
    var at: usize = 0;
    for (commands, 0..) |*c, i| {
        // The last one ends within its copy, which nobody reads.
        const s: Step = if (i < steps.len) steps[i] else .{ .literals = in.len - at, .match = 4, .distance = last };
        const insert = rangeAt(&brotli_format.inserts, s.literals);
        const copy = rangeAt(&brotli_format.copies, s.match);
        c.* = .{ .literals = s.literals, .match = s.match, .symbol = 0, .insert = insert, .copy = copy, .distance = null, .extra = 0, .extra_bits = 0 };
        for (in[at..][0..s.literals]) |b| literal_counts[b] += 1;
        at += s.literals + s.match;
        const low = (insert & 7) << 3 | (copy & 7);
        if (s.distance == last and insert < 8 and copy < 16) {
            c.symbol = (copy >> 3) << 6 | low;
        } else {
            const cell = [3][3]usize{ .{ 2, 3, 6 }, .{ 4, 5, 8 }, .{ 7, 9, 10 } };
            c.symbol = cell[insert >> 3][copy >> 3] << 6 | low;
            if (s.distance == last) c.distance = 0 else {
                const v = s.distance + 3;
                c.extra_bits = std.math.log2_int(usize, v) - 1;
                c.distance = 16 + 2 * (c.extra_bits - 1) + (v >> @intCast(c.extra_bits) & 1);
                c.extra = v & ((@as(usize, 1) << @intCast(c.extra_bits)) - 1);
            }
            if (i < steps.len) distance_counts[c.distance.?] += 1;
        }
        last = s.distance;
        command_counts[c.symbol] += 1;
        if (i == steps.len) at = in.len;
    }
    // Without a rest, the last match ends the block.
    const used = if (commands[steps.len].literals == 0 and steps.len > 0) commands[0..steps.len] else commands;
    if (used.len < commands.len) command_counts[commands[steps.len].symbol] -= 1;

    // One type of block each, nothing special for distances, one context.
    try bits.put(0, 3 + 6 + 2 + 2);
    const literals = try Prefix.write(arena, bits, literal_counts, 8);
    const symbols = try Prefix.write(arena, bits, command_counts, 10);
    const distances = try Prefix.write(arena, bits, distance_counts, 6);
    at = 0;
    for (used, 0..) |c, i| {
        try symbols.put(bits, c.symbol);
        const insert = brotli_format.inserts[c.insert];
        const copy = brotli_format.copies[c.copy];
        try bits.put(c.literals - insert.base, insert.bits);
        try bits.put(c.match - copy.base, copy.bits);
        for (in[at..][0..c.literals]) |b| try literals.put(bits, b);
        at += c.literals + c.match;
        if (i == steps.len) return;
        if (c.distance) |d| {
            try distances.put(bits, d);
            try bits.put(c.extra, c.extra_bits);
        }
    }
}

/// A prefix code as Brotli has it.
const Prefix = struct {
    lengths: []u8,
    codes: []u16,

    fn put(p: *const Prefix, bits: *Bits, symbol: usize) Allocator.Error!void {
        try bits.put(p.codes[symbol], p.lengths[symbol]);
    }

    /// Makes the best code for symbols that come so often, and writes how it looks. A symbol has
    /// `width` bits there.
    fn write(arena: Allocator, bits: *Bits, counts: []const u32, width: usize) Allocator.Error!Prefix {
        const p = try make(arena, counts, 15);
        var used: usize = 0;
        var only: usize = 0;
        for (counts, 0..) |n, s| if (n > 0) {
            used += 1;
            only = s;
        };
        if (used < 2) {
            // One symbol, which then takes no bits.
            try bits.put(1, 4);
            try bits.put(only, width);
            p.lengths[only] = 0;
            return p;
        }
        // The lengths, with 17 for many zeros. Each 17 behind another adds a digit to it.
        const Item = struct { symbol: u8, extra: u8 = 0 };
        var items: std.ArrayList(Item) = .empty;
        var end = p.lengths.len;
        while (p.lengths[end - 1] == 0) end -= 1;
        var i: usize = 0;
        while (i < end) {
            var zeros: usize = 0;
            while (p.lengths[i + zeros] == 0) zeros += 1;
            if (zeros < 3) {
                try items.append(arena, .{ .symbol = p.lengths[i] });
                i += 1;
                continue;
            }
            i += zeros;
            const first = items.items.len;
            var left = zeros - 3;
            while (true) {
                try items.append(arena, .{ .symbol = 17, .extra = @intCast(left & 7) });
                left >>= 3;
                if (left == 0) break;
                left -= 1;
            }
            std.mem.reverse(Item, items.items[first..]);
        }
        var inner_counts: [18]u32 = @splat(0);
        for (items.items) |x| inner_counts[x.symbol] += 1;
        const inner = try make(arena, &inner_counts, 5);
        try bits.put(0, 2);
        var space: usize = 32;
        for (brotli_format.length_order) |s| {
            const n = inner.lengths[s];
            const code, const size = ([6][2]u8{ .{ 0, 2 }, .{ 0b0111, 4 }, .{ 0b011, 3 }, .{ 0b10, 2 }, .{ 0b01, 2 }, .{ 0b1111, 4 } })[n];
            try bits.put(code, size);
            if (n > 0) space -= @as(usize, 32) >> @intCast(n);
            if (space == 0) break;
        }
        // Only one was used, which then takes no bits.
        if (space > 0) @memset(inner.lengths, 0);
        for (items.items) |x| {
            try inner.put(bits, x.symbol);
            if (x.symbol == 17) try bits.put(x.extra, 3);
        }
        return p;
    }

    /// No code is longer than `limit`. One symbol alone has the length 1.
    fn make(arena: Allocator, counts: []const u32, limit: u8) Allocator.Error!Prefix {
        const p: Prefix = .{ .lengths = try arena.alloc(u8, counts.len), .codes = try arena.alloc(u16, counts.len) };
        @memset(p.lengths, 0);
        @memset(p.codes, 0);
        const Node = struct { count: u64, parent: usize = 0 };
        const order = try arena.alloc(usize, counts.len);
        var n: usize = 0;
        for (counts, 0..) |c, s| if (c > 0) {
            order[n] = s;
            n += 1;
        };
        const leaves = order[0..n];
        std.mem.sort(usize, leaves, counts, struct {
            fn less(all: []const u32, a: usize, b: usize) bool {
                return all[a] < all[b];
            }
        }.less);
        if (n == 1) p.lengths[leaves[0]] = 1;
        if (n < 2) return p;
        const nodes = try arena.alloc(Node, 2 * n - 1);
        const depths = try arena.alloc(u8, 2 * n - 1);
        // As long as a code gets too long, rare symbols count for more.
        var least: u64 = 1;
        while (true) : (least *= 2) {
            for (nodes[0..n], leaves) |*node, s| node.* = .{ .count = @max(counts[s], least) };
            // Both the leaves and the new nodes come in the order of their counts.
            var leaf: usize = 0;
            var inner: usize = n;
            for (n..nodes.len) |i| {
                var total: u64 = 0;
                for (0..2) |_| {
                    const next = if (leaf < n and (inner == i or nodes[leaf].count <= nodes[inner].count)) &leaf else &inner;
                    total += nodes[next.*].count;
                    nodes[next.*].parent = i;
                    next.* += 1;
                }
                nodes[i] = .{ .count = total };
            }
            var longest: usize = 0;
            depths[nodes.len - 1] = 0;
            var i = nodes.len - 1;
            while (i > 0) {
                i -= 1;
                depths[i] = depths[nodes[i].parent] + 1;
                longest = @max(longest, depths[i]);
            }
            if (longest <= limit) break;
        }
        for (leaves, 0..) |s, i| p.lengths[s] = depths[i];
        var code: u32 = 0;
        for (1..limit + 1) |length| {
            for (p.lengths, p.codes) |own, *to| if (own == length) {
                to.* = @bitReverse(@as(u16, @intCast(code))) >> @intCast(16 - length);
                code += 1;
            };
            code <<= 1;
        }
        return p;
    }
};

test compress {
    const gpa = std.testing.allocator;
    var random: std.Random.DefaultPrng = .init(11);
    const r = random.random();
    const decoder = try gpa.create(codec.Decoder);
    defer gpa.destroy(decoder);
    decoder.* = .{};
    try decoder.prepare(gpa, .brotli);
    defer decoder.deinit(gpa);
    for ([_]usize{ 0, 1, 7, 13, 100, 5000, 70_000, 300_000 }) |n| for ([_]u8{ 1, 3, 40, 255 }) |most| {
        const in = try gpa.alloc(u8, n);
        defer gpa.free(in);
        for (in) |*c| c.* = r.uintAtMost(u8, most);
        // Longer repeats, near and far.
        for (0..n / 500) |_| {
            const length = r.uintAtMost(usize, 400);
            const from = r.uintAtMost(usize, n - length);
            const to = r.uintAtMost(usize, n - length);
            std.mem.copyForwards(u8, in[to..][0..length], in[from..][0..length]);
        }
        const back = try gpa.alloc(u8, n);
        defer gpa.free(back);
        for (std.enums.values(codec.Codec)) |how| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const small = try compress(arena.allocator(), how, in);
            try decoder.decompress(how, small, back);
            try std.testing.expectEqualSlices(u8, in, back);
        }
    };
}
