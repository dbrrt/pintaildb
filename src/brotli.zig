//! Decompression of Brotli, RFC 7932, from one slice to another of known size.
//!
//! As in `codec.zig`, nothing here trusts its input. The words that every reader has to know, from
//! appendix A of the RFC, are in `brotli-words.zst`. A test compares their checksum with the one
//! that the RFC gives.
const std = @import("std");
const codec = @import("codec.zig");
const Error = codec.Error;

const words_size = 122_784;
const words_packed = @embedFile("brotli-words.zst");
/// For each length of a word, how many bits its position in the list has.
const word_bits = [25]u5{ 0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5 };
const word_starts = starts: {
    var all: [25]usize = undefined;
    var at: usize = 0;
    for (&all, word_bits, 0..) |*to, bits, length| {
        to.* = at;
        if (bits > 0) at += length << bits;
    }
    std.debug.assert(at == words_size);
    break :starts all;
};

/// Such a range starts at `base`, and as many bits say where in it a number is.
pub const Range = struct { base: u32, bits: u5 };

fn ranges(comptime first: u32, comptime bits: []const u5) [bits.len]Range {
    var all: [bits.len]Range = undefined;
    var base = first;
    for (&all, bits) |*to, n| {
        to.* = .{ .base = base, .bits = n };
        base += 1 << n;
    }
    return all;
}

pub const inserts = ranges(0, &.{ 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24 });
pub const copies = ranges(2, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24 });
const block_counts = ranges(1, &.{ 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 7, 8, 9, 10, 11, 12, 13, 24 });
/// Which lengths the 64 codes of each kind of command stand for: the first codes of `inserts` and
/// of `copies`.
const cells = [11][2]u8{ .{ 0, 0 }, .{ 0, 8 }, .{ 0, 0 }, .{ 0, 8 }, .{ 8, 0 }, .{ 8, 8 }, .{ 0, 16 }, .{ 16, 0 }, .{ 8, 16 }, .{ 16, 8 }, .{ 16, 16 } };

/// The order in which the lengths of the codes for lengths are written.
pub const length_order = [18]u8{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

pub const command_symbols = 704;
const most_types = 256;
const most_distances = 16 + 120 + (48 << 3);

/// The next bits from the lowest up. After the end come zeros, and `check` finds out.
const Bits = struct {
    data: []const u8,
    at: usize = 0,
    word: u64 = 0,
    count: u6 = 0,

    /// At least 56 bits.
    inline fn fill(b: *Bits) void {
        if (b.at + 8 <= b.data.len) {
            b.word |= std.mem.readInt(u64, b.data[b.at..][0..8], .little) << b.count;
            b.at += (63 - b.count) >> 3;
            b.count |= 56;
            return;
        }
        while (b.count < 56) : (b.count += 8) {
            if (b.at < b.data.len) b.word |= @as(u64, b.data[b.at]) << b.count;
            b.at += 1;
        }
    }

    inline fn drop(b: *Bits, n: u6) void {
        b.word >>= n;
        b.count -= n;
    }

    /// Up to 24 bits.
    inline fn take(b: *Bits, n: u5) u32 {
        if (b.count < n) b.fill();
        const v: u32 = @intCast(b.word & ((@as(u64, 1) << n) - 1));
        b.drop(n);
        return v;
    }

    inline fn symbol(b: *Bits, table: [*]const Entry) u16 {
        if (b.count < 15) b.fill();
        var e = table[@as(u8, @truncate(b.word))];
        if (e.bits > 8) e = table[e.value + @as(usize, @intCast(b.word >> 8 & ((@as(u64, 1) << @intCast(e.bits - 8)) - 1)))];
        b.drop(@intCast(e.bits));
        return e.value;
    }

    fn check(b: *const Bits) Error!void {
        if (b.at * 8 - b.count > b.data.len * 8) return error.Damaged;
    }

    /// Goes to the next whole byte, and gives `n` bytes from there.
    fn bytes(b: *Bits, n: usize) Error![]const u8 {
        try b.check();
        const skip: u6 = b.count % 8;
        if (b.word & ((@as(u64, 1) << skip) - 1) != 0) return error.Damaged;
        const from = b.at - b.count / 8;
        if (n > b.data.len - from) return error.Damaged;
        b.* = .{ .data = b.data, .at = from + n };
        return b.data[from..][0..n];
    }
};

/// The first 8 bits find an entry. If its code is longer, `value` says where the entries for the
/// rest of its bits are.
const Entry = packed struct(u32) { value: u16, bits: u16 };

/// Large, so it belongs on the heap.
pub const Decoder = struct {
    /// Each is as large as the tables of 256 codes for its alphabet can get, with a root of 8 bits
    /// and codes of up to 15.
    literals: [most_types * 630]Entry = undefined,
    commands: [most_types * 1080]Entry = undefined,
    distances: [most_types * 920]Entry = undefined,
    /// Where the table of each code starts.
    literal_tables: [most_types]u32 = undefined,
    command_tables: [most_types]u32 = undefined,
    distance_tables: [most_types]u32 = undefined,
    literal_map: [64 * most_types]u8 = undefined,
    distance_map: [4 * most_types]u8 = undefined,
    modes: [most_types]u2 = undefined,
    words: [words_size]u8 = undefined,
    words_ready: bool = false,
    zstd: codec.Zstd = .{},

    /// What a piece of a kind is, and when the next one comes.
    const Blocks = struct {
        count: u32 = 1,
        type: u32 = 0,
        before: u32 = 1,
        left: u32 = 1 << 24,
        types: [1080]Entry = undefined,
        lengths: [630]Entry = undefined,

        fn read(k: *Blocks, b: *Bits) Error!void {
            k.count = readCount(b);
            k.type = 0;
            k.before = 1;
            k.left = 1 << 24;
            if (k.count < 2) return;
            _ = try readCode(b, k.count + 2, &k.types);
            _ = try readCode(b, block_counts.len, &k.lengths);
            k.length(b);
        }

        fn length(k: *Blocks, b: *Bits) void {
            const r = block_counts[b.symbol(&k.lengths)];
            k.left = r.base + b.take(r.bits);
        }

        /// To call when nothing is left.
        fn next(k: *Blocks, b: *Bits) Error!void {
            if (k.count < 2) return error.Damaged;
            const code = b.symbol(&k.types);
            const new = switch (code) {
                0 => k.before,
                1 => if (k.type + 1 == k.count) 0 else k.type + 1,
                else => code - 2,
            };
            k.before = k.type;
            k.type = new;
            k.length(b);
        }
    };

    /// Fills all of `out`, or fails. Only `words_ready` has to be set before.
    pub fn decompress(d: *Decoder, in: []const u8, out: []u8) Error!void {
        var b: Bits = .{ .data = in };
        const window_bits: u5 = bits: {
            if (b.take(1) == 0) break :bits 16;
            const n = b.take(3);
            if (n != 0) break :bits @intCast(17 + n);
            const m = b.take(3);
            if (m == 1) return error.Damaged;
            break :bits @intCast(if (m == 0) 17 else 8 + m);
        };
        const window = (@as(usize, 1) << window_bits) - 16;
        var last: [4]usize = .{ 4, 11, 15, 16 };
        var at: usize = 0;
        while (true) {
            const is_last = b.take(1) == 1;
            if (is_last and b.take(1) == 1) break;
            const nibbles = b.take(2);
            if (nibbles == 3) {
                // Bytes that mean nothing.
                if (b.take(1) != 0) return error.Damaged;
                const n = b.take(2);
                const size = if (n == 0) 0 else b.take(@intCast(8 * n)) + 1;
                if (n > 1 and (size - 1) >> @intCast(8 * (n - 1)) == 0) return error.Damaged;
                _ = try b.bytes(size);
                if (is_last) break;
                continue;
            }
            const size: usize = b.take(@intCast(16 + 4 * nibbles)) + 1;
            if (nibbles > 0 and (size - 1) >> @intCast(12 + 4 * nibbles) == 0) return error.Damaged;
            if (size > out.len - at) return error.Damaged;
            if (!is_last and b.take(1) == 1) {
                @memcpy(out[at..][0..size], try b.bytes(size));
            } else try d.block(&b, out[0 .. at + size], at, window, &last);
            at += size;
            try b.check();
            if (is_last) break;
        }
        try b.check();
        if (at != out.len) return error.Damaged;
    }

    /// Fills `out` from `start` on.
    fn block(d: *Decoder, b: *Bits, out: []u8, start: usize, window: usize, last: *[4]usize) Error!void {
        var kinds: [3]Blocks = undefined;
        for (&kinds) |*k| try k.read(b);
        const literal, const command, const distance = .{ &kinds[0], &kinds[1], &kinds[2] };
        const postfix: u5 = @intCast(b.take(2));
        const direct = b.take(4) << postfix;
        for (d.modes[0..literal.count]) |*m| m.* = @intCast(b.take(2));
        const literal_codes = try readMap(b, d.literal_map[0 .. 64 * literal.count]);
        const distance_codes = try readMap(b, d.distance_map[0 .. 4 * distance.count]);
        try readCodes(b, 256, d.literal_tables[0..literal_codes], &d.literals);
        try readCodes(b, command_symbols, d.command_tables[0..command.count], &d.commands);
        try readCodes(b, 16 + direct + (@as(u32, 48) << postfix), d.distance_tables[0..distance_codes], &d.distances);

        var at = start;
        while (true) {
            if (command.left == 0) try command.next(b);
            command.left -= 1;
            const symbol = b.symbol(d.commands[d.command_tables[command.type]..].ptr);
            const cell = cells[symbol >> 6];
            const insert = inserts[cell[0] + (symbol >> 3 & 7)];
            const copy = copies[cell[1] + (symbol & 7)];
            const literals = insert.base + b.take(insert.bits);
            const n = copy.base + b.take(copy.bits);
            if (literals > out.len - at) return error.Damaged;
            for (out[at..][0..literals], at..) |*to, i| {
                if (literal.left == 0) try literal.next(b);
                literal.left -= 1;
                const one: u8 = if (i > 0) out[i - 1] else 0;
                const two: u8 = if (i > 1) out[i - 2] else 0;
                const code = d.literal_map[64 * literal.type + contextOf(d.modes[literal.type], one, two)];
                to.* = @truncate(b.symbol(d.literals[d.literal_tables[code]..].ptr));
            }
            at += literals;
            // The last command may have only its first half.
            if (at == out.len) return;

            var code: u32 = 0;
            if (symbol >= 128) {
                if (distance.left == 0) try distance.next(b);
                distance.left -= 1;
                const context = 4 * distance.type + @min(n - 2, 3);
                code = b.symbol(d.distances[d.distance_tables[d.distance_map[context]]..].ptr);
            }
            const back: usize = if (code < 4) last[code] else if (code < 16) near: {
                const from: i64 = @intCast(last[@intFromBool(code >= 10)]);
                const v = from + ([6]i64{ -1, 1, -2, 2, -3, 3 })[(code - 4) % 6];
                break :near if (v > 0) @intCast(v) else return error.Damaged;
            } else if (code < 16 + direct) code - 15 else far: {
                const x = code - 16 - direct;
                const bits: u5 = @intCast(1 + (x >> (postfix + 1)));
                const offset = (@as(u64, 2 + (x >> postfix & 1)) << bits) - 4;
                const low = x & ((@as(u32, 1) << postfix) - 1);
                break :far @intCast((offset + b.take(bits) << postfix) + low + direct + 1);
            };
            const reach = @min(window, at);
            if (back > reach) {
                at += try d.word(out[at..], n, back - reach - 1);
            } else {
                if (code != 0) {
                    std.mem.copyBackwards(usize, last[1..], last[0..3]);
                    last[0] = back;
                }
                if (n > out.len - at) return error.Damaged;
                codec.repeat(out, at, back, n);
                at += n;
            }
            if (at == out.len) return;
        }
    }

    /// Writes one of the words that all readers know, changed in one of 121 ways. Returns its size.
    fn word(d: *Decoder, out: []u8, n: usize, id: usize) Error!usize {
        if (n >= word_bits.len or word_bits[n] == 0) return error.Damaged;
        const bits = word_bits[n];
        const way = id >> bits;
        if (way >= ways.len) return error.Damaged;
        if (!d.words_ready) {
            d.zstd.decompress(words_packed, &d.words) catch unreachable; // it is ours
            d.words_ready = true;
        }
        const place = id & ((@as(usize, 1) << bits) - 1);
        // Changing the last letter can touch two bytes behind it.
        var buffer: [26]u8 = @splat(0);
        @memcpy(buffer[0..n], d.words[word_starts[n] + place * n ..][0..n]);
        const before, const change, const after = ways[way];
        var text: []const u8 = buffer[0..n];
        switch (change) {
            0 => {},
            1...9 => text = text[0..n -| change],
            10 => _ = upper(&buffer, 0),
            11 => {
                var i: usize = 0;
                while (i < n) i += upper(&buffer, i);
            },
            else => text = text[@min(n, change - 11)..],
        }
        const size = before.len + text.len + after.len;
        if (size > out.len) return error.Damaged;
        @memcpy(out[0..before.len], before);
        @memcpy(out[before.len..][0..text.len], text);
        @memcpy(out[before.len + text.len ..][0..after.len], after);
        return size;
    }

    /// Something like the large form of a letter in UTF-8. Returns how many bytes the letter has.
    fn upper(text: *[26]u8, i: usize) usize {
        if (text[i] < 0xC0) {
            if (std.ascii.isLower(text[i])) text[i] ^= 32;
            return 1;
        }
        if (text[i] < 0xE0) {
            text[i + 1] ^= 32;
            return 2;
        }
        text[i + 2] ^= 5;
        return 3;
    }
};

/// Which of 64 codes a literal has, by the two bytes before it.
inline fn contextOf(mode: u2, one: u8, two: u8) usize {
    return switch (mode) {
        0 => one & 63,
        1 => one >> 2,
        2 => text_first[one] | text_second[two],
        3 => @as(usize, signed[one]) << 3 | signed[two],
    };
}

const text_first = table: {
    var all: [256]u8 = undefined;
    @setEvalBranchQuota(10_000);
    for (&all, 0..) |*to, i| {
        const c: u8 = i;
        to.* = if (c >= 192) 2 + (c & 1) else if (c >= 128) c & 1 else 4 * @as(u8, switch (c) {
            '\t', '\n', '\r' => 1,
            0...8, 11, 12, 14...31, 127 => 0,
            ' ' => 2,
            '"', '\'' => 4,
            '%' => 5,
            '(', '<', '[', '{' => 6,
            ')', '>', ']', '}' => 7,
            ',', ':', ';' => 8,
            '.' => 9,
            '=' => 10,
            '0'...'9' => 11,
            'A', 'E', 'I', 'O', 'U' => 12,
            'a', 'e', 'i', 'o', 'u' => 14,
            'B'...'D', 'F'...'H', 'J'...'N', 'P'...'T', 'V'...'Z' => 13,
            'b'...'d', 'f'...'h', 'j'...'n', 'p'...'t', 'v'...'z' => 15,
            else => 3,
        });
    }
    break :table all;
};

const text_second = table: {
    var all: [256]u8 = undefined;
    for (&all, 0..) |*to, i| to.* = switch (@as(u8, i)) {
        0...32, 127...223 => 0,
        '0'...'9', 'A'...'Z', 224...255 => 2,
        'a'...'z' => 3,
        else => 1,
    };
    break :table all;
};

const signed = table: {
    var all: [256]u8 = undefined;
    for (&all, 0..) |*to, i| to.* = switch (@as(u8, i)) {
        0 => 0,
        1...15 => 1,
        16...63 => 2,
        64...127 => 3,
        128...191 => 4,
        192...239 => 5,
        240...254 => 6,
        255 => 7,
    };
    break :table all;
};

/// From 1 to 256.
fn readCount(b: *Bits) u32 {
    if (b.take(1) == 0) return 1;
    const n: u5 = @intCast(b.take(3));
    return (@as(u32, 1) << n) + 1 + b.take(n);
}

/// Which code belongs to each context. Returns how many codes there are.
fn readMap(b: *Bits, map: []u8) Error!usize {
    const count = readCount(b);
    if (count < 2) {
        @memset(map, 0);
        return count;
    }
    const longest = if (b.take(1) == 0) 0 else b.take(4) + 1;
    var table: [1080]Entry = undefined;
    _ = try readCode(b, count + longest, &table);
    var i: usize = 0;
    while (i < map.len) {
        const v = b.symbol(&table);
        if (v == 0 or v > longest) {
            map[i] = @intCast(if (v == 0) 0 else v - longest);
            i += 1;
            continue;
        }
        const n = (@as(usize, 1) << @intCast(v)) + b.take(@intCast(v));
        if (n > map.len - i) return error.Damaged;
        @memset(map[i..][0..n], 0);
        i += n;
    }
    if (b.take(1) == 1) {
        // Each is a place in a list, whose entries come to its front when they are used.
        var list: [256]u8 = undefined;
        for (&list, 0..) |*to, k| to.* = @intCast(k);
        for (map) |*m| {
            const place = m.*;
            const v = list[place];
            std.mem.copyBackwards(u8, list[1 .. @as(usize, place) + 1], list[0..place]);
            list[0] = v;
            m.* = v;
        }
    }
    return count;
}

fn readCodes(b: *Bits, symbols: u32, starts: []u32, tables: []Entry) Error!void {
    var at: usize = 0;
    for (starts) |*start| {
        start.* = @intCast(at);
        at += try readCode(b, symbols, tables[at..]);
        try b.check();
    }
}

/// Reads a prefix code, and makes its table at the start of `table`. Returns the size of that.
fn readCode(b: *Bits, symbols: u32, table: []Entry) Error!usize {
    var all: [command_symbols]u8 = @splat(0);
    const lengths = all[0..symbols];
    const skip = b.take(2);
    if (skip == 1) {
        const count = b.take(2) + 1;
        const width: u5 = @intCast(32 - @clz(symbols - 1));
        var some: [4]u32 = undefined;
        for (some[0..count], 0..) |*to, i| {
            to.* = b.take(width);
            if (to.* >= symbols or std.mem.indexOfScalar(u32, some[0..i], to.*) != null) return error.Damaged;
        }
        const own: []const u8 = switch (count) {
            1 => {
                @memset(table[0..256], .{ .value = @intCast(some[0]), .bits = 0 });
                return 256;
            },
            2 => &.{ 1, 1 },
            3 => &.{ 1, 2, 2 },
            else => if (b.take(1) == 0) &.{ 2, 2, 2, 2 } else &.{ 1, 2, 3, 3 },
        };
        for (some[0..count], own) |s, n| lengths[s] = n;
        return build(lengths, table);
    }

    var inner: [18]u8 = @splat(0);
    var space: i32 = 32;
    var count: usize = 0;
    var only: usize = 0;
    for (length_order[skip..]) |s| {
        if (space <= 0) break;
        b.fill();
        const place: usize = @intCast(b.word & 15);
        inner[s] = ([16]u8{ 0, 4, 3, 2, 0, 4, 3, 1, 0, 4, 3, 2, 0, 4, 3, 5 })[place];
        b.drop(([16]u6{ 2, 2, 2, 3, 2, 2, 2, 4, 2, 2, 2, 3, 2, 2, 2, 4 })[place]);
        if (inner[s] == 0) continue;
        space -= @as(i32, 32) >> @intCast(inner[s]);
        count += 1;
        only = s;
    }
    if (count != 1 and space != 0) return error.Damaged;
    var codes: [256]Entry = undefined;
    if (count == 1) @memset(&codes, .{ .value = @intCast(only), .bits = 0 }) else _ = try build(&inner, &codes);

    space = 1 << 15;
    var i: usize = 0;
    var before: u8 = 8;
    var repeated: usize = 0;
    var repeats: u8 = 0;
    while (i < symbols and space > 0) {
        const s = b.symbol(&codes);
        if (s < 16) {
            repeated = 0;
            lengths[i] = @intCast(s);
            i += 1;
            if (s == 0) continue;
            before = @intCast(s);
            space -= @as(i32, 1 << 15) >> @intCast(s);
            continue;
        }
        const bits: u5 = @intCast(s - 14);
        const new = if (s == 16) before else 0;
        if (repeats != new) repeated = 0;
        repeats = new;
        // One behind the other are digits of one number.
        const old = repeated;
        if (repeated > 0) repeated = repeated - 2 << bits;
        repeated += b.take(bits) + 3;
        const n = repeated - old;
        if (n > symbols - i) return error.Damaged;
        @memset(lengths[i..][0..n], new);
        i += n;
        if (new != 0) space -= @as(i32, @intCast(n)) * (@as(i32, 1 << 15) >> @intCast(new));
    }
    if (space != 0) return error.Damaged;
    return build(lengths, table);
}

/// The table for a code that uses all of its space. Returns its size.
fn build(lengths: []const u8, table: []Entry) Error!usize {
    var counts: [16]u16 = @splat(0);
    for (lengths) |n| counts[n] += 1;
    counts[0] = 0;
    var starts: [16]u16 = @splat(0);
    for (1..16) |n| starts[n] = starts[n - 1] + counts[n - 1];
    const used = starts[15] + counts[15];
    var sorted: [command_symbols]u16 = undefined;
    for (lengths, 0..) |n, s| if (n > 0) {
        sorted[starts[n]] = @intCast(s);
        starts[n] += 1;
    };
    if (table.len < 256) return error.Damaged;
    var size: usize = 256;
    var code: u16 = 0;
    var length: u4 = 1;
    var prefix: usize = 256;
    var second: usize = 0;
    var second_bits: u4 = 0;
    for (sorted[0..used]) |s| {
        while (counts[length] == 0) {
            length += 1;
            code <<= 1;
        }
        // Codes are written from their highest bit.
        const bits: usize = @bitReverse(code) >> @intCast(16 - @as(u5, length));
        const entry: Entry = .{ .value = s, .bits = length };
        if (length <= 8) {
            var i = bits;
            while (i < 256) : (i += @as(usize, 1) << length) table[i] = entry;
        } else {
            if (bits & 255 != prefix) {
                prefix = bits & 255;
                // As long as the longest code that still finds place behind these 8 bits.
                var longest = length;
                var space: i32 = @as(i32, 1) << (length - 8);
                while (longest < 15) {
                    space -= counts[longest];
                    if (space <= 0) break;
                    longest += 1;
                    space <<= 1;
                }
                second = size;
                second_bits = longest - 8;
                size += @as(usize, 1) << second_bits;
                if (size > table.len) return error.Damaged;
                table[prefix] = .{ .value = @intCast(second), .bits = @as(u16, second_bits) + 8 };
            }
            var i = bits >> 8;
            while (i < @as(usize, 1) << second_bits) : (i += @as(usize, 1) << (length - 8)) table[second + i] = entry;
        }
        counts[length] -= 1;
        code +%= 1;
    }
    return size;
}

/// Appendix B: what comes before a word, how it changes, and what comes after it. 1 to 9 leave out
/// as many letters at the end, 12 to 20 leave out from 1 on at the start, 10 makes the first letter
/// large, and 11 all of them.
const ways = [_]struct { []const u8, u8, []const u8 }{
    .{ "", 0, "" },         .{ "", 0, " " },             .{ " ", 0, " " },        .{ "", 12, "" },       .{ "", 10, " " },    .{ "", 0, " the " },
    .{ " ", 0, "" },        .{ "s ", 0, " " },           .{ "", 0, " of " },      .{ "", 10, "" },       .{ "", 0, " and " }, .{ "", 13, "" },
    .{ "", 1, "" },         .{ ", ", 0, " " },           .{ "", 0, ", " },        .{ " ", 10, " " },     .{ "", 0, " in " },  .{ "", 0, " to " },
    .{ "e ", 0, " " },      .{ "", 0, "\"" },            .{ "", 0, "." },         .{ "", 0, "\">" },     .{ "", 0, "\n" },    .{ "", 3, "" },
    .{ "", 0, "]" },        .{ "", 0, " for " },         .{ "", 14, "" },         .{ "", 2, "" },        .{ "", 0, " a " },   .{ "", 0, " that " },
    .{ " ", 10, "" },       .{ "", 0, ". " },            .{ ".", 0, "" },         .{ " ", 0, ", " },     .{ "", 15, "" },     .{ "", 0, " with " },
    .{ "", 0, "'" },        .{ "", 0, " from " },        .{ "", 0, " by " },      .{ "", 16, "" },       .{ "", 17, "" },     .{ " the ", 0, "" },
    .{ "", 4, "" },         .{ "", 0, ". The " },        .{ "", 11, "" },         .{ "", 0, " on " },    .{ "", 0, " as " },  .{ "", 0, " is " },
    .{ "", 7, "" },         .{ "", 1, "ing " },          .{ "", 0, "\n\t" },      .{ "", 0, ":" },       .{ " ", 0, ". " },   .{ "", 0, "ed " },
    .{ "", 20, "" },        .{ "", 18, "" },             .{ "", 6, "" },          .{ "", 0, "(" },       .{ "", 10, ", " },   .{ "", 8, "" },
    .{ "", 0, " at " },     .{ "", 0, "ly " },           .{ " the ", 0, " of " }, .{ "", 5, "" },        .{ "", 9, "" },      .{ " ", 10, ", " },
    .{ "", 10, "\"" },      .{ ".", 0, "(" },            .{ "", 11, " " },        .{ "", 10, "\">" },    .{ "", 0, "=\"" },   .{ " ", 0, "." },
    .{ ".com/", 0, "" },    .{ " the ", 0, " of the " }, .{ "", 10, "'" },        .{ "", 0, ". This " }, .{ "", 0, "," },     .{ ".", 0, " " },
    .{ "", 10, "(" },       .{ "", 10, "." },            .{ "", 0, " not " },     .{ " ", 0, "=\"" },    .{ "", 0, "er " },   .{ " ", 11, " " },
    .{ "", 0, "al " },      .{ " ", 11, "" },            .{ "", 0, "='" },        .{ "", 11, "\"" },     .{ "", 10, ". " },   .{ " ", 0, "(" },
    .{ "", 0, "ful " },     .{ " ", 10, ". " },          .{ "", 0, "ive " },      .{ "", 0, "less " },   .{ "", 11, "'" },    .{ "", 0, "est " },
    .{ " ", 10, "." },      .{ "", 11, "\">" },          .{ " ", 0, "='" },       .{ "", 10, "," },      .{ "", 0, "ize " },  .{ "", 11, "." },
    .{ "\xC2\xA0", 0, "" }, .{ " ", 0, "," },            .{ "", 10, "=\"" },      .{ "", 11, "=\"" },    .{ "", 0, "ous " },  .{ "", 11, ", " },
    .{ "", 10, "='" },      .{ " ", 10, "," },           .{ " ", 11, "=\"" },     .{ " ", 11, ", " },    .{ "", 11, "," },    .{ "", 11, "(" },
    .{ "", 11, ". " },      .{ " ", 11, "." },           .{ "", 11, "='" },       .{ " ", 11, ". " },    .{ " ", 10, "=\"" }, .{ " ", 11, "='" },
    .{ " ", 10, "='" },
};

const testing = std.testing;

test "the words are those of the RFC" {
    const d = try testing.allocator.create(Decoder);
    defer testing.allocator.destroy(d);
    try d.zstd.decompress(words_packed, &d.words);
    try testing.expectEqual(0x5136cb04, std.hash.Crc32.hash(&d.words));
}

/// Made by the brotli tool with quality 11, with words from the list, changed and not.
const sample_text = "The World is large. The world of the time, and the people of the World, with the information that is available to them: 北京 Привет Zürich ist größer. International University of the United States; \"government\" and Government.";
const sample = hex: {
    const digits =
        "a1600700ef3cb0631350662acf3d1c38e14827dcd5ea00b614d12a6bc14f5b5e7596a69303f6d7ba041658422fa1c038e7e1" ++
        "771723d2da6811d5f12cac0502b4765d268622c2fd52d8907a4b7474a80047c61c73398e6b000d39d13fee51d39b6b5878ee" ++
        "a8cfa1d9cc706ad010";
    @setEvalBranchQuota(10_000);
    var all: [digits.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&all, digits) catch unreachable;
    break :hex all;
};

test "text of another writer" {
    const d = try testing.allocator.create(Decoder);
    defer testing.allocator.destroy(d);
    d.words_ready = false;
    var out: [sample_text.len]u8 = undefined;
    try d.decompress(&sample, &out);
    try testing.expectEqualStrings(sample_text, &out);
    try testing.expect(d.words_ready);
    try testing.expectError(error.Damaged, d.decompress(&sample, out[0 .. out.len - 1]));
    try testing.expectError(error.Damaged, d.decompress(sample[0 .. sample.len / 2], &out));
    try testing.expectError(error.Damaged, d.decompress("", &out));
}

test "damaged Brotli does not crash" {
    const gpa = testing.allocator;
    const d = try gpa.create(Decoder);
    defer gpa.destroy(d);
    d.words_ready = false;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const own = try @import("compress.zig").compress(arena.allocator(), .brotli, sample_text ** 3 ++ "0123456789" ** 40);
    var random: std.Random.DefaultPrng = .init(6);
    const r = random.random();
    var out: [2000]u8 = undefined;
    var bad: [2000]u8 = undefined;
    for ([_][]const u8{ &sample, own }) |good| for (0..4000) |_| {
        @memcpy(bad[0..good.len], good);
        for (0..r.intRangeAtMost(usize, 1, 4)) |_| bad[r.uintLessThan(usize, good.len)] = r.int(u8);
        d.decompress(bad[0..r.intRangeAtMost(usize, good.len / 2, good.len)], out[0..r.uintAtMost(usize, out.len)]) catch {};
    };
    // Noise, most of which ends early.
    for (0..4000) |_| {
        const n = r.uintAtMost(usize, 300);
        r.bytes(bad[0..n]);
        d.decompress(bad[0..n], &out) catch {};
    }
}
