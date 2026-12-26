//! Sorting on all threads.
//!
//! Every row gets an integer that sorts like its first columns, as far as 64 bits go. Rows are
//! first spread over buckets by that integer, and then the threads sort one bucket each. Only rows
//! whose integers are equal are compared in full.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const Allocator = std.mem.Allocator;

pub const Item = struct { key: u64, id: u32 };

/// Sorts `items` and returns them, here or in new memory of `arena`. `context.tie(a, b)` tells
/// whether row `a` comes before row `b` if their keys are equal.
pub fn sort(arena: Allocator, pool: *Pool, items: []Item, context: anytype) Allocator.Error![]Item {
    const Context = @TypeOf(context);
    const less = struct {
        fn f(c: Context, a: Item, b: Item) bool {
            if (a.key != b.key) return a.key < b.key;
            return c.tie(a.id, b.id);
        }
    }.f;
    const bucket_size = 4096;
    if (items.len < 4 * bucket_size) {
        std.sort.pdq(Item, items, context, less);
        return items;
    }
    const max_buckets = 256;
    const buckets: usize = @min(items.len / bucket_size, max_buckets);

    // Some rows, in order, tell where one bucket ends and the next one starts.
    const per_bucket = 32;
    const samples = try arena.alloc(u64, buckets * per_bucket);
    var random: std.Random.DefaultPrng = .init(items.len);
    for (samples) |*s| s.* = items[random.random().uintLessThan(usize, items.len)].key;
    std.sort.pdq(u64, samples, {}, std.sort.asc(u64));
    var limits: [max_buckets]u64 = @splat(std.math.maxInt(u64));
    for (limits[0 .. buckets - 1], 1..) |*l, i| l.* = samples[i * per_bucket];

    const Part = struct {
        items: []const Item,
        out: []Item,
        limits: *const [max_buckets]u64,
        numbers: []u8,
        /// How many rows go to each bucket, and later where the next one goes.
        counts: [max_buckets]usize = @splat(0),

        fn count(p: *@This()) void {
            for (p.items, p.numbers) |item, *number| {
                // How many limits are not above the key. Equal keys stay together.
                var at: usize = 0;
                inline for (.{ 128, 64, 32, 16, 8, 4, 2, 1 }) |step| {
                    if (p.limits[at + step - 1] <= item.key) at += step;
                }
                number.* = @intCast(at);
                p.counts[at] += 1;
            }
        }

        fn scatter(p: *@This()) void {
            for (p.items, p.numbers) |item, number| {
                p.out[p.counts[number]] = item;
                p.counts[number] += 1;
            }
        }
    };
    const Bucket = struct {
        items: []Item,
        context: Context,

        fn work(b: *@This()) void {
            std.sort.pdq(Item, b.items, b.context, less);
        }
    };
    const out = try arena.alloc(Item, items.len);
    const numbers = try arena.alloc(u8, items.len);
    const parts = try arena.alloc(Part, @min(pool.size(), items.len / bucket_size));
    for (parts, 0..) |*p, i| {
        const start = items.len * i / parts.len;
        const end = items.len * (i + 1) / parts.len;
        p.* = .{ .items = items[start..end], .out = out, .limits = &limits, .numbers = numbers[start..end] };
    }
    pool.parallel(Part, parts, Part.count);
    const jobs = try arena.alloc(Bucket, max_buckets);
    var at: usize = 0;
    for (jobs, 0..) |*job, b| {
        const start = at;
        for (parts) |*p| {
            const n = p.counts[b];
            p.counts[b] = at;
            at += n;
        }
        job.* = .{ .items = out[start..at], .context = context };
    }
    pool.parallel(Part, parts, Part.scatter);
    pool.parallel(Bucket, jobs, Bucket.work);
    return out;
}

/// The first bytes of a string, as an integer that sorts like them.
pub fn prefix(text: []const u8) u64 {
    if (text.len >= 8) return std.mem.readInt(u64, text[0..8], .big);
    var bytes: [8]u8 = @splat(0);
    @memcpy(bytes[0..text.len], text);
    return std.mem.readInt(u64, &bytes, .big);
}

/// The positions of strings in alphabetical order. Equal ones follow each other.
pub fn strings(arena: Allocator, pool: *Pool, texts: []const []const u8) Allocator.Error![]Item {
    const Context = struct {
        texts: []const []const u8,

        pub fn tie(c: @This(), a: u32, b: u32) bool {
            return switch (std.mem.order(u8, c.texts[a], c.texts[b])) {
                .lt => true,
                .gt => false,
                .eq => a < b,
            };
        }
    };
    const items = try arena.alloc(Item, texts.len);
    for (items, texts, 0..) |*item, text, i| item.* = .{ .key = prefix(text), .id = @intCast(i) };
    return sort(arena, pool, items, Context{ .texts = texts });
}

test "sorts like the standard library" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var random: std.Random.DefaultPrng = .init(3);
    const Context = struct {
        pub fn tie(_: @This(), x: u32, y: u32) bool {
            return x < y;
        }
    };
    for ([_]usize{ 1, 4 }) |threads| {
        const pool = try Pool.create(std.testing.allocator, std.testing.io, threads);
        defer pool.destroy();
        for ([_]usize{ 0, 1, 100, 16_384, 50_000, 1_200_000 }) |n| for ([_]u64{ 1, 3, 70_000, std.math.maxInt(u64) }) |range| {
            const items = try a.alloc(Item, n);
            for (items, 0..) |*item, i| item.* = .{ .key = random.random().uintAtMost(u64, range), .id = @intCast(i) };
            const sorted = try sort(a, pool, items, Context{});
            try std.testing.expectEqual(n, sorted.len);
            for (sorted[@min(1, n)..], sorted[0..n -| 1]) |x, before|
                try std.testing.expect(before.key < x.key or (before.key == x.key and before.id < x.id));
        };
        const words = try a.alloc([]const u8, 30_000);
        for (words) |*w| {
            const text = try a.alloc(u8, random.random().uintAtMost(usize, 12));
            for (text) |*c| c.* = random.random().uintLessThan(u8, 3);
            w.* = text;
        }
        const order = try strings(a, pool, words);
        for (order[1..], order[0 .. order.len - 1]) |x, before|
            try std.testing.expect(std.mem.order(u8, words[before.id], words[x.id]) != .gt);
    }
}
