//! Compression of short texts, for database files. Pieces of 1 to 8 bytes that are frequent get a
//! code of one byte, as in FSST (Boncz, Neumann and Leis, 2020). Reading them is a lookup for each.
//!
//! A text starts with the number of its symbols, the length of each, and their bytes. The codes
//! follow. Code 255 says that the next byte stands for itself.
const std = @import("std");
const Allocator = std.mem.Allocator;

const escape = 255;
/// Bytes that are looked at to find the symbols, in pieces.
const sample_size = 32 << 10;
const sample_piece = 512;
const rounds = 5;

const Symbol = struct {
    bytes: u64,
    len: u8,

    fn mask(s: Symbol) u64 {
        return @as(u64, std.math.maxInt(u64)) >> @intCast(64 - 8 * @as(usize, s.len));
    }

    fn of(word: u64, len: u8) Symbol {
        const s: Symbol = .{ .bytes = word, .len = len };
        return .{ .bytes = word & s.mask(), .len = len };
    }

    /// Both together, or as much of it as fits.
    fn join(a: Symbol, b: Symbol) Symbol {
        return if (a.len == 8) a else .of(a.bytes | b.bytes << @intCast(8 * @as(usize, a.len)), @min(8, a.len + b.len));
    }
};

/// Finds symbols and writes codes. Large, so it is used again.
pub const Encoder = struct {
    symbols: [escape]Symbol = undefined,
    count: usize = 0,
    /// Symbols of 3 bytes and more by a hash of the first 3, the longest first.
    first: [slots]u8 = undefined,
    next: [escape]u8 = undefined,
    /// The code of a symbol of 1 or 2 bytes, by the next 2 bytes, and above it its length.
    short: [1 << 16]u16 = undefined,
    /// How often a symbol comes, and after which one. Those from 256 on are `symbols`, and the
    /// others bytes without one.
    single: [512]u32 = undefined,
    pair: [512][512]u16 = undefined,

    const slots = 1 << 12;

    fn slotOf(word: u64) usize {
        return @intCast((word & 0xffffff) *% 0x9E3779B97F4A7C15 >> (64 - 12));
    }

    /// Makes `symbols` ready for `find`.
    fn index(e: *Encoder) void {
        const symbols = e.symbols[0..e.count];
        // By their length, so that longer ones come before others in a list, and are found first.
        std.mem.sort(Symbol, symbols, {}, struct {
            fn before(_: void, a: Symbol, b: Symbol) bool {
                return if (a.len != b.len) a.len < b.len else a.bytes < b.bytes;
            }
        }.before);
        @memset(&e.first, escape);
        @memset(&e.short, escape | 1 << 8);
        for (symbols, 0..) |s, code| switch (s.len) {
            1 => for (0..256) |high| {
                e.short[@intCast(s.bytes | high << 8)] = @intCast(code | 1 << 8);
            },
            2 => e.short[@intCast(s.bytes)] = @intCast(code | 2 << 8),
            else => {
                const slot = &e.first[slotOf(s.bytes)];
                e.next[code] = slot.*;
                slot.* = @intCast(code);
            },
        };
    }

    /// The code of the longest symbol at the start of 8 bytes, and its length.
    inline fn find(e: *const Encoder, word: u64) struct { usize, usize } {
        var code = e.first[slotOf(word)];
        while (code != escape) : (code = e.next[code]) {
            const s = &e.symbols[code];
            if ((word ^ s.bytes) << @intCast(64 - 8 * @as(usize, s.len)) == 0) return .{ code, s.len };
        }
        const short = e.short[@as(u16, @truncate(word))];
        return .{ short & 255, short >> 8 };
    }

    /// Finds the symbols that save the most in a part of `in`.
    fn train(e: *Encoder, gpa: Allocator, in: []const u8) Allocator.Error!void {
        var gains: std.AutoHashMapUnmanaged(Symbol, u64) = .empty;
        defer gains.deinit(gpa);
        const Gain = struct { symbol: Symbol, gain: u64 };
        var best: std.ArrayList(Gain) = .empty;
        defer best.deinit(gpa);
        e.count = 0;
        const step = @max(sample_piece, in.len / (sample_size / sample_piece));
        for (0..rounds) |_| {
            e.index();
            @memset(&e.single, 0);
            for (&e.pair) |*row| @memset(row, 0);
            var start: usize = 0;
            while (start < in.len) : (start += step) {
                const piece = in[start..@min(in.len, start + sample_piece)];
                var before: ?usize = null;
                var at: usize = 0;
                while (at + 8 <= piece.len) {
                    const word = std.mem.readInt(u64, piece[at..][0..8], .little);
                    const code, const len = e.find(word);
                    const symbol = if (code == escape) @as(usize, @intCast(word & 255)) else 256 + code;
                    e.single[symbol] += 1;
                    if (before) |b| e.pair[b][symbol] +|= 1;
                    before = symbol;
                    at += len;
                }
            }
            gains.clearRetainingCapacity();
            for (e.single, 0..) |n, i| {
                if (n == 0) continue;
                const a = e.symbolOf(i);
                // Without a symbol, a byte takes two.
                try add(gpa, &gains, a, if (a.len == 1) 8 * n else a.len * n);
                for (e.pair[i], 0..) |m, k| if (m > 1) {
                    const both = a.join(e.symbolOf(k));
                    if (both.len > a.len) try add(gpa, &gains, both, both.len * @as(u64, m));
                };
            }
            best.clearRetainingCapacity();
            var it = gains.iterator();
            while (it.next()) |x| try best.append(gpa, .{ .symbol = x.key_ptr.*, .gain = x.value_ptr.* });
            // Equal data has to give equal files.
            std.mem.sort(Gain, best.items, {}, struct {
                fn before(_: void, a: Gain, b: Gain) bool {
                    if (a.gain != b.gain) return a.gain > b.gain;
                    return if (a.symbol.len != b.symbol.len) a.symbol.len > b.symbol.len else a.symbol.bytes < b.symbol.bytes;
                }
            }.before);
            e.count = @min(best.items.len, escape);
            for (e.symbols[0..e.count], best.items[0..e.count]) |*to, from| to.* = from.symbol;
        }
        e.index();
    }

    fn add(gpa: Allocator, gains: *std.AutoHashMapUnmanaged(Symbol, u64), s: Symbol, gain: u64) Allocator.Error!void {
        const entry = try gains.getOrPutValue(gpa, s, 0);
        entry.value_ptr.* += gain;
    }

    fn symbolOf(e: *const Encoder, i: usize) Symbol {
        return if (i < 256) .{ .bytes = i, .len = 1 } else e.symbols[i - 256];
    }

    /// Writes `in` to `out`, and says how many bytes that takes. Null if there is no room for it.
    pub fn compress(e: *Encoder, gpa: Allocator, in: []const u8, out: []u8) Allocator.Error!?usize {
        try e.train(gpa, in);
        if (out.len < 1 + escape * 9) return null;
        out[0] = @intCast(e.count);
        var o = 1 + e.count;
        for (e.symbols[0..e.count], out[1..][0..e.count]) |s, *len| {
            len.* = s.len;
            std.mem.writeInt(u64, out[o..][0..8], s.bytes, .little);
            o += s.len;
        }
        var at: usize = 0;
        while (in.len - at >= 8) {
            if (out.len - o < 2) return null;
            const word = std.mem.readInt(u64, in[at..][0..8], .little);
            const code, const len = e.find(word);
            out[o] = @intCast(code);
            out[o + 1] = @truncate(word);
            o += if (code == escape) 2 else 1;
            at += len;
        }
        // Symbols may be longer than what is left.
        for (in[at..]) |c| {
            if (out.len - o < 2) return null;
            const short = e.short[c];
            const known = short >> 8 == 1 and short & 255 != escape;
            out[o] = if (known) @truncate(short) else escape;
            out[o + 1] = c;
            o += if (known) 1 else 2;
        }
        return o;
    }
};

/// The most that so many bytes can stand for.
pub fn limit(size: usize) usize {
    return size *| 8;
}

/// Fills `out`. What `in` has can come from anywhere.
pub fn decompress(in: []const u8, out: []u8) error{Damaged}!void {
    if (in.len == 0) return if (out.len == 0) {} else error.Damaged;
    // A code without a symbol gives nothing, and then the text is too short.
    var bytes: [256]u64 = @splat(0);
    var lens: [256]u8 = @splat(0);
    const count: usize = in[0];
    if (in.len - 1 < count) return error.Damaged;
    var i = 1 + count;
    for (in[1..][0..count], 0..) |len, k| {
        if (len < 1 or len > 8 or len > in.len - i) return error.Damaged;
        lens[k] = len;
        for (in[i..][0..len], 0..) |b, n| bytes[k] |= @as(u64, b) << @intCast(8 * n);
        i += len;
    }
    var at: usize = 0;
    while (in.len - i >= 8 and out.len - at >= 64) {
        const codes = in[i..][0..8].*;
        const escapes: u8 = @bitCast(@as(@Vector(8, u8), codes) == @as(@Vector(8, u8), @splat(escape)));
        if (escapes == 0) {
            inline for (0..8) |k| {
                std.mem.writeInt(u64, out[at..][0..8], bytes[codes[k]], .little);
                at += lens[codes[k]];
            }
            i += 8;
            continue;
        }
        const n = @ctz(escapes);
        for (codes[0..n]) |code| {
            std.mem.writeInt(u64, out[at..][0..8], bytes[code], .little);
            at += lens[code];
        }
        i += n + 1;
        if (i == in.len) return error.Damaged;
        out[at] = in[i];
        at += 1;
        i += 1;
    }
    while (i < in.len) {
        const code = in[i];
        i += 1;
        if (code == escape) {
            if (i == in.len or at == out.len) return error.Damaged;
            out[at] = in[i];
            at += 1;
            i += 1;
            continue;
        }
        const len = lens[code];
        if (len > out.len - at) return error.Damaged;
        for (out[at..][0..len], 0..) |*o, k| o.* = @truncate(bytes[code] >> @intCast(8 * k));
        at += len;
    }
    if (at != out.len) return error.Damaged;
}

const testing = std.testing;

/// Some text of the given size.
fn write(r: std.Random, out: []u8, kind: usize) void {
    const words = [_][]const u8{ "carefully ", "the ", "final deposits ", "sleep ", "blithely ", "é", ". ", "requests haggle ", "\x00\xff", "a" };
    var at: usize = 0;
    while (at < out.len) {
        const word: []const u8 = switch (kind) {
            0 => words[r.uintLessThan(usize, words.len)],
            1 => &.{r.int(u8)},
            2 => "x",
            else => &.{@as(u8, '0') + r.uintLessThan(u8, 10)},
        };
        const n = @min(word.len, out.len - at);
        @memcpy(out[at..][0..n], word[0..n]);
        at += n;
    }
}

test "texts come back" {
    const gpa = testing.allocator;
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    const e = try gpa.create(Encoder);
    defer gpa.destroy(e);
    for ([_]usize{ 0, 1, 7, 8, 9, 63, 64, 65, 500, 5000, 200_000 }) |n| for (0..4) |kind| {
        const in = try gpa.alloc(u8, n);
        defer gpa.free(in);
        write(r, in, kind);
        const small = try gpa.alloc(u8, 2 * n + 4096);
        defer gpa.free(small);
        const size = (try e.compress(gpa, in, small)).?;
        // Large texts with words get much smaller.
        if (n == 200_000 and kind == 0) try testing.expect(size < n / 4);
        const back = try gpa.alloc(u8, n);
        defer gpa.free(back);
        try decompress(small[0..size], back);
        try testing.expectEqualSlices(u8, in, back);
        try testing.expect(n <= limit(size));
        // The same again gives the same, and nothing is written behind the end.
        const again = try gpa.alloc(u8, small.len);
        defer gpa.free(again);
        try testing.expectEqual(size, (try e.compress(gpa, in, again)).?);
        try testing.expectEqualSlices(u8, small[0..size], again[0..size]);
        for ([_]usize{ 0, 100, 2400, size -| 1 }) |room| {
            const given = try e.compress(gpa, in, again[0..room]);
            try testing.expect(given == null or given.? <= room);
        }
    };
}

test "damaged texts do not crash" {
    const gpa = testing.allocator;
    var random: std.Random.DefaultPrng = .init(8);
    const r = random.random();
    const e = try gpa.create(Encoder);
    defer gpa.destroy(e);
    var in: [3000]u8 = undefined;
    var small: [9000]u8 = undefined;
    var back: [3000]u8 = undefined;
    for (0..2000) |round| {
        write(r, &in, round % 4);
        // Most rounds change what is there.
        const size = if (round % 50 == 0) (try e.compress(gpa, &in, &small)).? else r.intRangeAtMost(usize, 0, small.len);
        for (0..3) |_| small[r.uintLessThan(usize, small.len)] = r.int(u8);
        decompress(small[0..size], back[0..r.uintAtMost(usize, back.len)]) catch {};
    }
}
