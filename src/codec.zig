//! Decompression of Snappy, LZ4, zstd, gzip and Brotli, from one slice to another of known size.
//!
//! Nothing here trusts its input: every length and distance is checked before it is used.
const std = @import("std");
const brotli = @import("brotli.zig");
const tables = std.compress.zstd;

pub const Error = error{Damaged};
pub const Codec = enum {
    none,
    snappy,
    gzip,
    lz4,
    zstd,
    /// LZ4 in blocks, with a head.
    lz4_frame,
    brotli,

    /// Whether `packed_` bytes can become so many. To ask before there is memory for them.
    pub fn canGive(c: Codec, packed_: usize, size: usize) bool {
        const most: usize = switch (c) {
            .none => 1,
            .snappy => 64,
            .lz4, .lz4_frame => 256,
            .gzip => 1100,
            .zstd => 1 << 17,
            .brotli => 1 << 22,
        };
        return size / most <= packed_;
    }
};

/// What a thread needs to decompress. Large, so it belongs on the heap.
pub const Decoder = struct {
    zstd: Zstd = .{},
    inflate: Inflate = .{},
    /// Much larger than the others, so it is only there after `prepare`.
    brotli: ?*brotli.Decoder = null,

    /// To call before the first `decompress` with a codec. `deinit` frees what it needs.
    pub fn prepare(d: *Decoder, gpa: std.mem.Allocator, codec: Codec) std.mem.Allocator.Error!void {
        if (codec != .brotli or d.brotli != null) return;
        d.brotli = try gpa.create(brotli.Decoder);
        d.brotli.?.words_ready = false;
    }

    pub fn deinit(d: *Decoder, gpa: std.mem.Allocator) void {
        if (d.brotli) |b| gpa.destroy(b);
        d.brotli = null;
    }

    /// Fills all of `out`, or fails.
    pub fn decompress(d: *Decoder, codec: Codec, in: []const u8, out: []u8) Error!void {
        switch (codec) {
            .none => {
                if (in.len != out.len) return error.Damaged;
                @memcpy(out, in);
            },
            .snappy => try snappy(in, out),
            .lz4 => try lz4(in, out),
            .lz4_frame => try lz4Frame(in, out),
            .zstd => try d.zstd.decompress(in, out),
            .gzip => try d.inflate.gzip(in, out),
            .brotli => try d.brotli.?.decompress(in, out),
        }
    }
};

/// Copies `n` bytes that both sides have. May write up to 15 more where there is room.
inline fn copy(out: []u8, at: usize, in: []const u8, from: usize, n: usize) void {
    if (n + 16 <= out.len - at and n + 16 <= in.len - from) {
        var i: usize = 0;
        while (true) {
            out[at + i ..][0..16].* = in[from + i ..][0..16].*;
            i += 16;
            if (i >= n) return;
        }
    }
    @memcpy(out[at..][0..n], in[from..][0..n]);
}

/// Repeats `n` bytes from `distance` before. The caller has checked both.
pub inline fn repeat(out: []u8, at: usize, distance: usize, n: usize) void {
    if (n + 16 <= out.len - at) {
        var i: usize = 0;
        if (distance >= 16) {
            while (i < n) : (i += 16) out[at + i ..][0..16].* = out[at - distance + i ..][0..16].*;
            return;
        }
        var back = distance;
        if (distance < 8) {
            inline for (0..8) |k| out[at + k] = out[at - distance + k];
            i = 8;
            // From here on, the same bytes are also this multiple of the distance before.
            back = ([8]u8{ 0, 8, 8, 9, 8, 10, 12, 14 })[distance];
        }
        while (i < n) : (i += 8) out[at + i ..][0..8].* = out[at + i - back ..][0..8].*;
        return;
    }
    var done: usize = 0;
    while (done < n) {
        // What was repeated can be repeated again.
        const step = @min(distance + done, n - done);
        @memcpy(out[at + done ..][0..step], out[at - distance ..][0..step]);
        done += step - step % distance;
        if (step % distance != 0) return;
    }
}

fn snappy(in: []const u8, out: []u8) Error!void {
    var i: usize = 0;
    var size: u64 = 0;
    for (0..5) |k| {
        if (i >= in.len) return error.Damaged;
        const b = in[i];
        i += 1;
        size |= @as(u64, b & 127) << @intCast(7 * k);
        if (b < 128) break;
    } else return error.Damaged;
    if (size != out.len) return error.Damaged;
    var at: usize = 0;
    while (i < in.len) {
        // Far from both ends, whole blocks can be copied, whatever the length is.
        while (in.len - i >= 80 and out.len - at >= 80) {
            const tag = in[i];
            var n: usize = (tag >> 2) + 1;
            if (tag & 3 == 0) {
                if (n > 60) break;
                out[at..][0..16].* = in[i + 1 ..][0..16].*;
                if (n > 16) out[at + 16 ..][0..48].* = in[i + 17 ..][0..48].*;
                i += 1 + n;
                at += n;
                continue;
            }
            if (tag & 3 == 3) break;
            // Which of the two kinds comes next is hard to guess, so there is no branch for it.
            const far = tag & 3 == 2;
            const next: usize = std.mem.readInt(u16, in[i + 1 ..][0..2], .little);
            const near = @as(usize, tag >> 5) << 8 | (next & 0xff);
            const mask = @as(usize, 0) -% @intFromBool(far);
            const distance = (next & mask) | (near & ~mask);
            n = (n & mask) | (((tag >> 2 & 7) + 4) & ~mask);
            i += 2 + @as(usize, @intFromBool(far));
            if (distance == 0 or distance > at) return error.Damaged;
            if (distance >= 8) {
                out[at..][0..8].* = out[at - distance ..][0..8].*;
                out[at + 8 ..][0..8].* = out[at + 8 - distance ..][0..8].*;
                var k: usize = 16;
                while (k < n) : (k += 8) out[at + k ..][0..8].* = out[at + k - distance ..][0..8].*;
            } else repeat(out, at, distance, n);
            at += n;
        }
        if (i == in.len) break;
        const tag = in[i];
        i += 1;
        var n: usize = (tag >> 2) + 1;
        if (tag & 3 == 0) {
            if (n > 60) {
                const extra = n - 60;
                if (in.len - i < extra) return error.Damaged;
                n = 1;
                for (in[i..][0..extra], 0..) |b, k| n += @as(usize, b) << @intCast(8 * k);
                i += extra;
            }
            if (n > in.len - i or n > out.len - at) return error.Damaged;
            copy(out, at, in, i, n);
            i += n;
            at += n;
            continue;
        }
        const extra = ([4]u8{ 0, 1, 2, 4 })[tag & 3];
        if (in.len - i < extra) return error.Damaged;
        const distance: usize = switch (extra) {
            1 => distance: {
                n = (tag >> 2 & 7) + 4;
                break :distance @as(usize, tag >> 5) << 8 | in[i];
            },
            2 => std.mem.readInt(u16, in[i..][0..2], .little),
            else => std.mem.readInt(u32, in[i..][0..4], .little),
        };
        i += extra;
        if (distance == 0 or distance > at or n > out.len - at) return error.Damaged;
        repeat(out, at, distance, n);
        at += n;
    }
    if (at != out.len) return error.Damaged;
}

fn lz4(in: []const u8, out: []u8) Error!void {
    if (try lz4Block(in, out, 0) != out.len) return error.Damaged;
}

/// Goes on at a place in `out`, and gives the one after the last byte.
fn lz4Block(in: []const u8, out: []u8, done: usize) Error!usize {
    const Length = struct {
        fn more(from: []const u8, i: *usize, start: usize) Error!usize {
            var n = start;
            if (start < 15) return n;
            while (true) {
                if (i.* >= from.len) return error.Damaged;
                const b = from[i.*];
                i.* += 1;
                n += b;
                if (b != 255) return n;
            }
        }
    };
    var i: usize = 0;
    var at = done;
    while (i < in.len) {
        const token = in[i];
        i += 1;
        const literals = try Length.more(in, &i, token >> 4);
        if (literals > in.len - i or literals > out.len - at) return error.Damaged;
        copy(out, at, in, i, literals);
        i += literals;
        at += literals;
        if (i == in.len) break; // the last part has no match
        if (in.len - i < 2) return error.Damaged;
        const distance: usize = std.mem.readInt(u16, in[i..][0..2], .little);
        i += 2;
        const n = try Length.more(in, &i, token & 15) + 4;
        if (distance == 0 or distance > at or n > out.len - at) return error.Damaged;
        repeat(out, at, distance, n);
        at += n;
    }
    return at;
}

fn lz4Frame(in: []const u8, out: []u8) Error!void {
    if (in.len < 7 or std.mem.readInt(u32, in[0..4], .little) != 0x184d2204 or in[4] >> 6 != 1) return error.Damaged;
    const flags = in[4];
    // The size of all, and the number of a dictionary, which nobody could know here.
    if (flags & 1 != 0) return error.Damaged;
    var i: usize = @as(usize, 7) + if (flags & 8 != 0) @as(usize, 8) else 0;
    var at: usize = 0;
    while (true) {
        if (i > in.len or in.len - i < 4) return error.Damaged;
        const size = std.mem.readInt(u32, in[i..][0..4], .little);
        i += 4;
        if (size == 0) break;
        const n: usize = size & 0x7fff_ffff;
        if (n > in.len - i) return error.Damaged;
        const part = in[i..][0..n];
        if (size >> 31 == 0) {
            // Blocks can repeat what was in those before.
            at = try lz4Block(part, out, at);
        } else {
            if (n > out.len - at) return error.Damaged;
            @memcpy(out[at..][0..n], part);
            at += n;
        }
        i += n;
        if (flags & 16 != 0) i += 4;
    }
    if (at != out.len) return error.Damaged;
}

const Inflate = struct {
    lengths: Codes = .{},
    distances: Codes = .{},

    /// Codes of up to 15 bits, the most frequent of which are found with one look.
    const Codes = struct {
        quick: [1 << 10]Entry = undefined,
        /// How many codes have each length, and their symbols in order.
        count: [16]u16 = undefined,
        symbols: [288]u16 = undefined,

        /// `bits` is 0 for codes that are longer.
        const Entry = packed struct(u16) { symbol: u12, bits: u4 };

        fn build(c: *Codes, lengths: []const u8) Error!void {
            c.count = @splat(0);
            for (lengths) |n| c.count[n] += 1;
            c.count[0] = 0;
            var next: [16]u16 = undefined;
            var first: [16]u16 = undefined;
            var code: u32 = 0;
            var at: u16 = 0;
            for (1..16) |n| {
                code = (code + c.count[n - 1]) << 1;
                if (code + c.count[n] > @as(u32, 1) << @intCast(n)) return error.Damaged;
                next[n] = @intCast(code);
                first[n] = at;
                at += c.count[n];
            }
            @memset(&c.quick, .{ .symbol = 0, .bits = 0 });
            for (lengths, 0..) |n, symbol| {
                if (n == 0) continue;
                c.symbols[first[n]] = @intCast(symbol);
                first[n] += 1;
                const v = next[n];
                next[n] += 1;
                if (n > 10) continue;
                // The first bit of a code is the lowest one in the data.
                var i: usize = @bitReverse(v) >> @intCast(16 - @as(u5, @intCast(n)));
                while (i < c.quick.len) : (i += @as(usize, 1) << @intCast(n)) c.quick[i] = .{ .symbol = @intCast(symbol), .bits = @intCast(n) };
            }
        }

        inline fn find(c: *const Codes, bits: u64) Error!struct { u16, u6 } {
            const e = c.quick[@intCast(bits & 1023)];
            if (e.bits > 0) return .{ e.symbol, e.bits };
            var code: u32 = 0;
            var first: u32 = 0;
            var at: u32 = 0;
            for (1..16) |n| {
                code |= @intCast(bits >> @intCast(n - 1) & 1);
                const count = c.count[n];
                if (code < first + count) return .{ c.symbols[at + code - first], @intCast(n) };
                at += count;
                first = (first + count) << 1;
                code <<= 1;
            }
            return error.Damaged;
        }
    };

    const Bits = struct {
        data: []const u8,
        at: usize = 0,

        /// The next 57 bits. Zeros follow after the last one.
        inline fn peek(b: *const Bits) u64 {
            const from = b.at / 8;
            const shift: u6 = @intCast(b.at % 8);
            if (from + 8 <= b.data.len) return std.mem.readInt(u64, b.data[from..][0..8], .little) >> shift;
            var bytes: [8]u8 = @splat(0);
            if (from < b.data.len) @memcpy(bytes[0 .. b.data.len - from], b.data[from..]);
            return std.mem.readInt(u64, &bytes, .little) >> shift;
        }

        fn take(b: *Bits, n: u5) Error!usize {
            const v = b.peek() & (@as(u64, 1) << n) - 1;
            b.at += n;
            if (b.at > b.data.len * 8) return error.Damaged;
            return @intCast(v);
        }
    };

    fn gzip(d: *Inflate, in: []const u8, out: []u8) Error!void {
        var i: usize = 0;
        var at: usize = 0;
        // There can be several parts, one after the other.
        while (i < in.len) {
            if (in.len - i < 18 or in[i] != 31 or in[i + 1] != 139 or in[i + 2] != 8) return error.Damaged;
            const flags = in[i + 3];
            i += 10;
            if (flags & 4 != 0) i += 2 + @as(usize, std.mem.readInt(u16, in[i..][0..2], .little));
            // A name and a comment, which end with 0.
            for ([_]u8{ 8, 16 }) |flag| if (flags & flag != 0) {
                if (i >= in.len) return error.Damaged;
                i += 1 + (std.mem.indexOfScalar(u8, in[i..], 0) orelse return error.Damaged);
            };
            if (flags & 2 != 0) i += 2;
            if (i >= in.len) return error.Damaged;
            const start = at;
            i += try d.blocks(in[i..], out, start, &at);
            if (in.len - i < 8) return error.Damaged;
            const part = out[start..at];
            if (std.hash.Crc32.hash(part) != std.mem.readInt(u32, in[i..][0..4], .little)) return error.Damaged;
            if (@as(u32, @truncate(part.len)) != std.mem.readInt(u32, in[i + 4 ..][0..4], .little)) return error.Damaged;
            i += 8;
        }
        if (at != out.len) return error.Damaged;
    }

    /// Returns how many bytes of `in` it took.
    fn blocks(d: *Inflate, in: []const u8, out: []u8, start: usize, end: *usize) Error!usize {
        var bits: Bits = .{ .data = in };
        var at = start;
        while (true) {
            const last = try bits.take(1);
            switch (try bits.take(2)) {
                0 => {
                    const from = (bits.at + 7) / 8;
                    if (in.len - from < 4) return error.Damaged;
                    const n = std.mem.readInt(u16, in[from..][0..2], .little);
                    if (n != ~std.mem.readInt(u16, in[from + 2 ..][0..2], .little)) return error.Damaged;
                    if (n > in.len - from - 4 or n > out.len - at) return error.Damaged;
                    @memcpy(out[at..][0..n], in[from + 4 ..][0..n]);
                    at += n;
                    bits.at = (from + 4 + n) * 8;
                },
                1 => {
                    try d.lengths.build(&(@as([144]u8, @splat(8)) ++ @as([112]u8, @splat(9)) ++ @as([24]u8, @splat(7)) ++ @as([8]u8, @splat(8))));
                    try d.distances.build(&@as([30]u8, @splat(5)));
                    at = try d.symbols(&bits, out, start, at);
                },
                2 => {
                    try d.readCodes(&bits);
                    at = try d.symbols(&bits, out, start, at);
                },
                else => return error.Damaged,
            }
            if (last == 1) break;
        }
        end.* = at;
        return (bits.at + 7) / 8;
    }

    fn readCodes(d: *Inflate, bits: *Bits) Error!void {
        const n = try bits.take(5) + 257;
        const m = try bits.take(5) + 1;
        const k = try bits.take(4) + 4;
        if (n > 286 or m > 30) return error.Damaged;
        var small: [19]u8 = @splat(0);
        const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
        for (order[0..k]) |i| small[i] = @intCast(try bits.take(3));
        try d.lengths.build(&small);
        var lengths: [286 + 30]u8 = undefined;
        var i: usize = 0;
        while (i < n + m) {
            const symbol, const used = try d.lengths.find(bits.peek());
            _ = try bits.take(@intCast(used));
            if (symbol < 16) {
                lengths[i] = @intCast(symbol);
                i += 1;
                continue;
            }
            if (symbol == 16 and i == 0) return error.Damaged;
            const times = switch (symbol) {
                16 => 3 + try bits.take(2),
                17 => 3 + try bits.take(3),
                else => 11 + try bits.take(7),
            };
            if (times > n + m - i) return error.Damaged;
            @memset(lengths[i..][0..times], if (symbol == 16) lengths[i - 1] else 0);
            i += times;
        }
        try d.lengths.build(lengths[0..n]);
        try d.distances.build(lengths[n..][0..m]);
    }

    fn symbols(d: *const Inflate, bits: *Bits, out: []u8, start: usize, from: usize) Error!usize {
        const length_base = [_]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
        const length_bits = [_]u6{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
        const distance_base = [_]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
        const distance_bits = [_]u6{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };
        const end = bits.data.len * 8;
        var at = from;
        while (true) {
            // The longest token has 48 bits, so one look is enough.
            var v = bits.peek();
            const symbol, const used = try d.lengths.find(v);
            bits.at += used;
            if (bits.at > end) return error.Damaged;
            if (symbol < 256) {
                if (at == out.len) return error.Damaged;
                out[at] = @intCast(symbol);
                at += 1;
                continue;
            }
            if (symbol == 256) return at;
            const k = symbol - 257;
            if (k >= length_base.len) return error.Damaged;
            v >>= used;
            const n = length_base[k] + @as(usize, @intCast(v & (@as(u64, 1) << length_bits[k]) - 1));
            v >>= length_bits[k];
            const far, const far_used = try d.distances.find(v);
            if (far >= distance_base.len) return error.Damaged;
            v >>= far_used;
            const distance = distance_base[far] + @as(usize, @intCast(v & (@as(u64, 1) << distance_bits[far]) - 1));
            bits.at += @as(usize, length_bits[k]) + far_used + distance_bits[far];
            if (bits.at > end or distance > at - start or n > out.len - at) return error.Damaged;
            repeat(out, at, distance, n);
            at += n;
        }
    }
};

/// Bits that are read from the end of the data to its start.
const Backward = struct {
    data: []const u8,
    /// How many bits are left.
    left: usize,

    fn init(data: []const u8) Error!Backward {
        // The highest bit of the last byte marks the end.
        if (data.len == 0 or data[data.len - 1] == 0) return error.Damaged;
        return .{ .data = data, .left = data.len * 8 - 1 - @clz(data[data.len - 1]) };
    }

    /// The next 57 bits or more, at the top. Zeros follow after the last one.
    inline fn peek(b: *const Backward) u64 {
        const end = (b.left + 7) / 8;
        const shift: u6 = @intCast(end * 8 - b.left);
        if (end >= 8) return std.mem.readInt(u64, b.data[end - 8 ..][0..8], .little) << shift;
        var bytes: [8]u8 = @splat(0);
        @memcpy(bytes[8 - end ..], b.data[0..end]);
        return std.mem.readInt(u64, &bytes, .little) << shift;
    }

    /// Up to 57 bits.
    inline fn take(b: *Backward, n: u6) Error!u64 {
        if (n > b.left) return error.Damaged;
        const v = b.peek() >> 1 >> (63 - n);
        b.left -= n;
        return v;
    }
};

pub const Zstd = struct {
    literals: [max_block + 32]u8 = undefined,
    huffman: [1 << 11]Symbol = undefined,
    /// 0 while there is no tree.
    huffman_bits: u4 = 0,
    lengths: Fse(9) = .{},
    distances: Fse(8) = .{},
    matches: Fse(9) = .{},
    last: [3]usize = undefined,

    const max_block = 1 << 17;
    const Symbol = struct { value: u8, bits: u8 };

    pub fn decompress(z: *Zstd, in: []const u8, out: []u8) Error!void {
        var i: usize = 0;
        var at: usize = 0;
        while (i < in.len) {
            if (in.len - i < 8) return error.Damaged;
            const magic = std.mem.readInt(u32, in[i..][0..4], .little);
            i += 4;
            if (magic & 0xFFFFFFF0 == 0x184D2A50) {
                const n = std.mem.readInt(u32, in[i..][0..4], .little);
                i += 4;
                if (n > in.len - i) return error.Damaged;
                i += n;
                continue;
            }
            if (magic != 0xFD2FB528) return error.Damaged;
            const flags = in[i];
            i += 1;
            const single = flags & 32 != 0;
            if (flags & 8 != 0) return error.Damaged;
            const dictionary = ([4]u8{ 0, 1, 2, 4 })[flags & 3];
            const size_bytes: u8 = if (flags >> 6 == 0) @intFromBool(single) else @as(u8, 1) << @intCast(flags >> 6);
            // The size of the window does not matter: all of the output is there to copy from.
            if (!single) i += 1;
            if (i > in.len or in.len - i < dictionary + size_bytes) return error.Damaged;
            for (in[i..][0..dictionary]) |b| if (b != 0) return error.Damaged;
            i += dictionary + size_bytes;

            z.huffman_bits = 0;
            z.lengths.ready = false;
            z.distances.ready = false;
            z.matches.ready = false;
            z.last = .{ 1, 4, 8 };
            const start = at;
            while (true) {
                if (in.len - i < 3) return error.Damaged;
                const header = std.mem.readInt(u24, in[i..][0..3], .little);
                i += 3;
                const n: usize = header >> 3;
                if (n > max_block) return error.Damaged;
                switch (header >> 1 & 3) {
                    0 => {
                        if (n > in.len - i or n > out.len - at) return error.Damaged;
                        @memcpy(out[at..][0..n], in[i..][0..n]);
                        i += n;
                        at += n;
                    },
                    1 => {
                        if (i == in.len or n > out.len - at) return error.Damaged;
                        @memset(out[at..][0..n], in[i]);
                        i += 1;
                        at += n;
                    },
                    2 => {
                        if (n > in.len - i) return error.Damaged;
                        at = try z.block(in[i..][0..n], out, start, at);
                        i += n;
                    },
                    else => return error.Damaged,
                }
                if (header & 1 != 0) break;
            }
            if (flags & 4 != 0) {
                if (in.len - i < 4) return error.Damaged;
                const sum: u32 = @truncate(std.hash.XxHash64.hash(0, out[start..at]));
                if (sum != std.mem.readInt(u32, in[i..][0..4], .little)) return error.Damaged;
                i += 4;
            }
        }
        if (at != out.len) return error.Damaged;
    }

    fn block(z: *Zstd, in: []const u8, out: []u8, start: usize, from: usize) Error!usize {
        var i: usize = 0;
        const literals = z.literals[0..try z.readLiterals(in, &i)];
        var at = from;
        if (i >= in.len) return error.Damaged;
        var count: usize = in[i];
        i += 1;
        if (count >= 128) {
            const extra: usize = if (count == 255) 2 else 1;
            if (in.len - i < extra) return error.Damaged;
            count = if (count == 255) @as(usize, in[i]) + (@as(usize, in[i + 1]) << 8) + 0x7F00 else (count - 128 << 8) + in[i];
            i += extra;
        }
        var used: usize = 0;
        if (count > 0) {
            if (i >= in.len) return error.Damaged;
            const modes = in[i];
            i += 1;
            if (modes & 3 != 0) return error.Damaged;
            try z.lengths.read(modes >> 6, in, &i, &tables.literals_length_default_distribution, 6);
            try z.distances.read(modes >> 4 & 3, in, &i, &tables.offset_codes_default_distribution, 5);
            try z.matches.read(modes >> 2 & 3, in, &i, &tables.match_lengths_default_distribution, 6);
            var bits: Backward = try .init(in[i..]);
            var length_state: usize = @intCast(try bits.take(z.lengths.accuracy));
            var distance_state: usize = @intCast(try bits.take(z.distances.accuracy));
            var match_state: usize = @intCast(try bits.take(z.matches.accuracy));
            while (true) {
                const length = z.lengths.states[length_state];
                const distance_ = z.distances.states[distance_state];
                const match = z.matches.states[match_state];
                if (length.symbol >= tables.literals_length_code_table.len or match.symbol >= tables.match_length_code_table.len or distance_.symbol > 31) return error.Damaged;
                const code = (@as(usize, 1) << @intCast(distance_.symbol)) + @as(usize, @intCast(try bits.take(@intCast(distance_.symbol))));
                const match_base, const match_bits = tables.match_length_code_table[match.symbol];
                const n = match_base + @as(usize, @intCast(try bits.take(match_bits)));
                const length_base, const length_bits = tables.literals_length_code_table[length.symbol];
                const before = length_base + @as(usize, @intCast(try bits.take(length_bits)));

                var distance: usize = undefined;
                if (code > 3) {
                    distance = code - 3;
                    z.last[2] = z.last[1];
                    z.last[1] = z.last[0];
                    z.last[0] = distance;
                } else {
                    // One of the last distances. Without literals, the first would make no sense.
                    const k = code - 1 + @intFromBool(before == 0);
                    distance = if (k == 3) z.last[0] - 1 else z.last[k];
                    if (k > 0) {
                        if (k > 1) z.last[2] = z.last[1];
                        z.last[1] = z.last[0];
                        z.last[0] = distance;
                    }
                }
                if (before > literals.len - used or before > out.len - at) return error.Damaged;
                copy(out, at, &z.literals, used, before);
                used += before;
                at += before;
                if (distance == 0 or distance > at - start or n > out.len - at) return error.Damaged;
                repeat(out, at, distance, n);
                at += n;

                count -= 1;
                if (count == 0) break;
                length_state = length.base + @as(usize, @intCast(try bits.take(@intCast(length.bits))));
                match_state = match.base + @as(usize, @intCast(try bits.take(@intCast(match.bits))));
                distance_state = distance_.base + @as(usize, @intCast(try bits.take(@intCast(distance_.bits))));
            }
            if (bits.left != 0) return error.Damaged;
        } else if (i != in.len) return error.Damaged;
        const rest = literals.len - used;
        if (rest > out.len - at) return error.Damaged;
        @memcpy(out[at..][0..rest], literals[used..]);
        return at + rest;
    }

    /// Fills `literals`, and returns how many there are.
    fn readLiterals(z: *Zstd, in: []const u8, i: *usize) Error!usize {
        if (in.len == 0) return error.Damaged;
        const kind = in[0] & 3;
        const format = in[0] >> 2 & 3;
        const header: usize = if (kind < 2) ([4]u8{ 1, 2, 1, 3 })[format] else ([4]u8{ 3, 3, 4, 5 })[format];
        if (in.len < header) return error.Damaged;
        var bytes: [8]u8 = @splat(0);
        @memcpy(bytes[0..header], in[0..header]);
        const v = std.mem.readInt(u64, &bytes, .little);
        i.* = header;
        if (kind < 2) {
            const n: usize = @intCast(if (header == 1) v >> 3 else v >> 4);
            if (n > max_block) return error.Damaged;
            const stored = if (kind == 0) n else 1;
            if (stored > in.len - header) return error.Damaged;
            if (kind == 0) @memcpy(z.literals[0..n], in[header..][0..n]) else @memset(z.literals[0..n], in[header]);
            i.* += stored;
            return n;
        }
        const width: u6 = ([4]u6{ 10, 10, 14, 18 })[format];
        const mask = (@as(u64, 1) << width) - 1;
        const n: usize = @intCast(v >> 4 & mask);
        const size: usize = @intCast(v >> (4 + width) & mask);
        if (n > max_block or size > in.len - header) return error.Damaged;
        i.* += size;
        var data = in[header..][0..size];
        if (kind == 2) data = data[try z.readTree(data)..];
        if (z.huffman_bits == 0) return error.Damaged;
        if (format == 0) {
            try z.stream(data, z.literals[0..n]);
            return n;
        }
        if (data.len < 6) return error.Damaged;
        const part = (n + 3) / 4;
        if (part * 3 > n) return error.Damaged;
        var at: usize = 6;
        for (0..4) |k| {
            const length = if (k == 3) data.len - at else std.mem.readInt(u16, data[2 * k ..][0..2], .little);
            if (length > data.len - at) return error.Damaged;
            try z.stream(data[at..][0..length], z.literals[k * part .. if (k == 3) n else (k + 1) * part]);
            at += length;
        }
        return n;
    }

    fn stream(z: *const Zstd, in: []const u8, out: []u8) Error!void {
        var bits: Backward = try .init(in);
        const down: u6 = @intCast(64 - @as(u7, z.huffman_bits));
        var i: usize = 0;
        // Five symbols of 11 bits fit into what one look gives.
        while (out.len - i >= 5 and bits.left >= 64) : (i += 5) {
            var v = bits.peek();
            var used: usize = 0;
            inline for (0..5) |k| {
                const s = z.huffman[@intCast(v >> down)];
                out[i + k] = s.value;
                v <<= @intCast(s.bits);
                used += s.bits;
            }
            bits.left -= used;
        }
        for (out[i..]) |*o| {
            const s = z.huffman[@intCast(bits.peek() >> down)];
            if (s.bits > bits.left) return error.Damaged;
            bits.left -= s.bits;
            o.* = s.value;
        }
        if (bits.left != 0) return error.Damaged;
    }

    /// Reads the weights of a Huffman tree, and returns how many bytes they took.
    fn readTree(z: *Zstd, in: []const u8) Error!usize {
        z.huffman_bits = 0;
        if (in.len == 0) return error.Damaged;
        var weights: [256]u8 = @splat(0);
        var count: usize = 0;
        var size: usize = 1;
        if (in[0] >= 128) {
            count = in[0] - 127;
            size += (count + 1) / 2;
            if (size > in.len) return error.Damaged;
            for (weights[0..count], 0..) |*w, k| w.* = if (k % 2 == 0) in[1 + k / 2] >> 4 else in[1 + k / 2] & 15;
        } else {
            size += in[0];
            if (size > in.len) return error.Damaged;
            const data = in[1..size];
            var fse: Fse(6) = .{};
            var i: usize = 0;
            try fse.describe(data, &i, 13);
            var bits: Backward = try .init(data[i..]);
            var states = [2]usize{ @intCast(try bits.take(fse.accuracy)), @intCast(try bits.take(fse.accuracy)) };
            var turn: usize = 0;
            while (true) : (turn ^= 1) {
                if (count >= 254) return error.Damaged;
                const s = fse.states[states[turn]];
                weights[count] = s.symbol;
                count += 1;
                if (s.bits > bits.left) {
                    weights[count] = fse.states[states[turn ^ 1]].symbol;
                    count += 1;
                    break;
                }
                states[turn] = s.base + @as(usize, @intCast(try bits.take(@intCast(s.bits))));
            }
        }
        var sum: usize = 0;
        for (weights[0..count]) |w| {
            if (w > 11) return error.Damaged;
            if (w > 0) sum += @as(usize, 1) << @intCast(w - 1);
        }
        if (sum == 0) return error.Damaged;
        const max = std.math.log2_int(usize, sum) + 1;
        if (max > 11) return error.Damaged;
        // The last weight is not written: it is what is missing to a power of two.
        const rest = (@as(usize, 1) << @intCast(max)) - sum;
        if (!std.math.isPowerOfTwo(rest)) return error.Damaged;
        weights[count] = std.math.log2_int(usize, rest) + 1;
        count += 1;
        var at: usize = 0;
        for (1..max + 1) |w| for (weights[0..count], 0..) |x, symbol| if (x == w) {
            const n = @as(usize, 1) << @intCast(w - 1);
            @memset(z.huffman[at..][0..n], .{ .value = @intCast(symbol), .bits = @intCast(max + 1 - w) });
            at += n;
        };
        z.huffman_bits = @intCast(max);
        return size;
    }
};

/// A table of finite state entropy, with up to 2^max states.
pub fn Fse(comptime max: u4) type {
    return struct {
        states: [1 << max]State = undefined,
        accuracy: u4 = 0,
        ready: bool = false,

        const Self = @This();
        const State = struct { symbol: u8, bits: u8, base: u16 };

        fn read(f: *Self, mode: u8, in: []const u8, i: *usize, default: []const i16, accuracy: u4) Error!void {
            switch (mode) {
                0 => {
                    f.accuracy = accuracy;
                    try f.build(default);
                },
                1 => {
                    if (i.* >= in.len) return error.Damaged;
                    f.accuracy = 0;
                    f.states[0] = .{ .symbol = in[i.*], .bits = 0, .base = 0 };
                    i.* += 1;
                },
                2 => try f.describe(in, i, default.len + 3),
                else => if (!f.ready) return error.Damaged,
            }
            f.ready = true;
        }

        /// Reads how often each symbol occurs.
        fn describe(f: *Self, in: []const u8, i: *usize, most: usize) Error!void {
            const Forward = struct {
                data: []const u8,
                at: usize = 0,

                fn peek(b: *const @This()) u32 {
                    var bytes: [4]u8 = @splat(0);
                    const from = @min(b.at / 8, b.data.len);
                    const n = @min(4, b.data.len - from);
                    @memcpy(bytes[0..n], b.data[from..][0..n]);
                    return std.mem.readInt(u32, &bytes, .little) >> @intCast(b.at % 8);
                }
            };
            var bits: Forward = .{ .data = in[i.*..] };
            const accuracy = (bits.peek() & 15) + 5;
            bits.at = 4;
            if (accuracy > max) return error.Damaged;
            var counts: [64]i16 = @splat(0);
            const limit = @min(most, counts.len);
            var symbol: usize = 0;
            var left: i32 = (@as(i32, 1) << @intCast(accuracy)) + 1;
            var threshold: i32 = @as(i32, 1) << @intCast(accuracy);
            var width: usize = accuracy + 1;
            while (left > 1) {
                if (symbol >= limit or bits.at > bits.data.len * 8) return error.Damaged;
                const v = bits.peek();
                const low = 2 * threshold - 1 - left;
                var count: i32 = @intCast(v & @as(u32, @intCast(threshold - 1)));
                if (count < low) {
                    bits.at += width - 1;
                } else {
                    count = @intCast(v & @as(u32, @intCast(2 * threshold - 1)));
                    if (count >= threshold) count -= low;
                    bits.at += width;
                }
                count -= 1;
                left -= @intCast(@abs(count));
                if (left < 1) return error.Damaged;
                counts[symbol] = @intCast(count);
                symbol += 1;
                if (count == 0) while (true) {
                    const zeros = bits.peek() & 3;
                    bits.at += 2;
                    symbol += zeros;
                    if (zeros < 3) break;
                    if (symbol > limit) return error.Damaged;
                };
                while (left < threshold) {
                    width -= 1;
                    threshold >>= 1;
                }
            }
            const size = (bits.at + 7) / 8;
            if (size > bits.data.len or symbol > limit) return error.Damaged;
            i.* += size;
            f.accuracy = @intCast(accuracy);
            try f.build(counts[0..symbol]);
        }

        pub fn build(f: *Self, counts: []const i16) Error!void {
            const size = @as(usize, 1) << f.accuracy;
            const states = f.states[0..size];
            var next: [64]u16 = @splat(0);
            var high = size;
            for (counts, 0..) |c, s| {
                if (c == -1) {
                    high -= 1;
                    states[high].symbol = @intCast(s);
                    next[s] = 1;
                } else next[s] = @intCast(c);
            }
            const step = (size >> 1) + (size >> 3) + 3;
            var at: usize = 0;
            for (counts, 0..) |c, s| for (0..@intCast(@max(c, 0))) |_| {
                states[at].symbol = @intCast(s);
                at = (at + step) & (size - 1);
                while (at >= high) at = (at + step) & (size - 1);
            };
            if (at != 0) return error.Damaged;
            for (states) |*s| {
                const n = next[s.symbol];
                next[s.symbol] += 1;
                const bits = f.accuracy - std.math.log2_int(u16, n);
                s.bits = bits;
                s.base = @intCast((@as(usize, n) << bits) - size);
            }
        }
    };
}

test "Snappy and LZ4" {
    var out: [20]u8 = undefined;
    // "ab", then 18 bytes from 2 before.
    try snappy(&.{ 20, 1 << 2, 'a', 'b', 17 << 2 | 2, 2, 0 }, &out);
    try std.testing.expectEqualStrings("ab" ** 10, &out);
    try lz4(&.{ 0x29, 'a', 'b', 2, 0, 0x50, 'b', 'a', 'b', 'a', 'b' }, &out);
    try std.testing.expectEqualStrings("ab" ** 10, &out);
    for ([_][]const u8{ "", &.{20}, &.{ 20, 1 << 2, 'a' }, &.{ 20, 1 << 2, 'a', 'b', 17 << 2 | 2, 3, 0 }, &.{ 20, 1 << 2, 'a', 'b', 18 << 2 | 2, 2, 0 } }) |bad|
        try std.testing.expectError(error.Damaged, snappy(bad, &out));
    for ([_][]const u8{ "", &.{0xF0}, &.{ 0x29, 'a', 'b', 3, 0 }, &.{ 0x29, 'a', 'b', 2 }, &.{ 0x2F, 'a', 'b', 2, 0, 255 } }) |bad|
        try std.testing.expectError(error.Damaged, lz4(bad, &out));
}

test lz4Frame {
    var out: [20]u8 = undefined;
    // The second block repeats what the first one has.
    const head = [_]u8{ 0x04, 0x22, 0x4d, 0x18, 0x40, 0x40, 0 };
    const good = head ++ [_]u8{ 2, 0, 0, 0x80, 'a', 'b' } ++ [_]u8{ 9, 0, 0, 0, 0x09, 2, 0, 0x50, 'b', 'a', 'b', 'a', 'b' } ++ [_]u8{ 0, 0, 0, 0 };
    try lz4Frame(&good, &out);
    try std.testing.expectEqualStrings("ab" ** 10, &out);
    for (0..good.len) |n| try std.testing.expectError(error.Damaged, lz4Frame(good[0..n], &out));
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    for (0..20000) |_| {
        var bad = good;
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
        lz4Frame(&bad, &out) catch {};
    }
}

test repeat {
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    for (0..5000) |_| {
        var a: [200]u8 = undefined;
        r.bytes(&a);
        var b = a;
        const at = r.intRangeAtMost(usize, 1, 100);
        const distance = r.intRangeAtMost(usize, 1, at);
        const n = r.uintAtMost(usize, 100);
        repeat(&a, at, distance, n);
        for (0..n) |i| b[at + i] = b[at + i - distance];
        try std.testing.expectEqualSlices(u8, b[0 .. at + n], a[0 .. at + n]);
    }
}

test {
    _ = brotli;
}
