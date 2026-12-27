//! Window functions: one value for each row, from the rows around it in some order.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const sorting = @import("sort.zig");
const table = @import("table.zig");
const vector = @import("vector.zig");
const aggregate = @import("aggregate.zig");
const functions = @import("function.zig");
const Allocator = std.mem.Allocator;

pub const Function = enum {
    row_number,
    rank,
    dense_rank,
    percent_rank,
    cume_dist,
    ntile,
    lag,
    lead,
    first_value,
    last_value,
    nth_value,
    count,
    sum,
    avg,
    min,
    max,
    other,

    pub fn isRank(f: Function) bool {
        return switch (f) {
            .row_number, .rank, .dense_rank, .percent_rank, .cume_dist, .ntile, .lag, .lead => true,
            else => false,
        };
    }
};

/// Which rows of a frame do not count.
pub const Exclude = enum { none, current, group, ties };

pub const Mode = enum { rows, range, groups };
pub const Bound = struct {
    kind: enum { start, preceding, current, following, end },
    offset: i64 = 0,
};
pub const Frame = struct { mode: Mode = .range, start: Bound = .{ .kind = .start }, end: Bound = .{ .kind = .current }, exclude: Exclude = .none };

pub const Call = struct {
    function: Function,
    /// What the function reads, by the position of the row.
    arg: ?*const table.Column = null,
    /// For lag and lead: the value where there is no row.
    default: ?*const table.Column = null,
    /// For ntile, lag, lead and nth_value.
    offset: i64 = 1,
    frame: Frame = .{},
    ignore_nulls: bool = false,
    /// For `other`: how to compute it, and what it reads besides the rows.
    aggregate: ?*const aggregate.Function = null,
    input: aggregate.Input = .{ .ids = &.{}, .args = &.{} },
};

pub const Input = struct {
    /// The rows in order.
    items: []const sorting.Item,
    /// How to compare the first keys by the integers of the items, see `run.SortedRows`.
    shifts: []const u7,
    partition: []const table.Column,
    order: []const table.Column,
    descending: bool,
};

pub const Output = struct { values: []i64, valid: ?[]u64, overflow: bool, texts: ?[][]const u8 = null, problem: ?[]const u8 = null };

const starts_partition = 1;
const starts_peers = 2;

fn valueAt(c: *const table.Column, row: usize) i64 {
    return switch (c.values) {
        inline else => |items| items[row],
    };
}

fn isValid(c: *const table.Column, row: usize) bool {
    return c.valid == null or table.getBit(c.valid.?, row);
}

/// Where partitions, and groups of rows that are equal in the order, begin.
pub fn boundaries(arena: Allocator, pool: *Pool, in: Input) Allocator.Error![]u8 {
    const Job = struct {
        in: *const Input,
        flags: []u8,
        from: usize,
        to: usize,

        fn work(j: *@This()) void {
            @memset(j.flags[j.from..j.to], 0);
            const partitions = j.in.partition.len;
            const covered = j.in.shifts.len;
            // An integer covers all columns before it too.
            if (partitions > 0 and covered > 0) j.compareKeys(j.in.shifts[@min(partitions, covered) - 1], starts_partition | starts_peers);
            if (covered > partitions) j.compareKeys(j.in.shifts[covered - 1], starts_peers);
            for (j.in.partition[@min(partitions, covered)..]) |*c| j.compare(c, starts_partition | starts_peers);
            for (j.in.order[covered -| partitions..]) |*c| j.compare(c, starts_peers);
        }

        fn compareKeys(j: *@This(), shift: u7, flag: u8) void {
            if (shift == 64) return; // all rows are equal
            const start = @max(j.from, 1);
            const end = @max(j.to, 1);
            for (j.flags[start..end], j.in.items[start..end], j.in.items[start - 1 ..][0 .. end - start]) |*f, a, b|
                f.* |= if ((a.key ^ b.key) >> @intCast(shift) != 0) flag else 0;
        }

        fn compare(j: *@This(), c: *const table.Column, flag: u8) void {
            const items = j.in.items;
            switch (c.values) {
                inline else => |values| for (@max(j.from, 1)..@max(j.to, 1)) |i| {
                    const a = items[i - 1].id;
                    const b = items[i].id;
                    if (c.valid) |v| {
                        const x = table.getBit(v, a);
                        if (x != table.getBit(v, b)) j.flags[i] |= flag;
                        if (!x) continue; // the values of NULLs mean nothing
                    }
                    if (values[a] != values[b]) j.flags[i] |= flag;
                },
            }
        }
    };
    const flags = try arena.alloc(u8, in.items.len);
    const jobs = try arena.alloc(Job, std.math.clamp(in.items.len / 16384, 1, pool.size() * 4));
    for (jobs, 0..) |*j, i| j.* = .{ .in = &in, .flags = flags, .from = in.items.len * i / jobs.len, .to = in.items.len * (i + 1) / jobs.len };
    pool.parallel(Job, jobs, Job.work);
    if (flags.len > 0) flags[0] = starts_partition | starts_peers;
    return flags;
}

pub fn compute(gpa: Allocator, arena: Allocator, pool: *Pool, in: Input, flags: []const u8, call: Call) Allocator.Error!Output {
    const n = in.items.len;
    const values = try arena.alloc(i64, n);
    const nulls = try arena.alloc(u8, n);
    @memset(nulls, 0);
    const texts: ?[][]const u8 = if (call.aggregate != null and call.aggregate.?.gives == .text) try arena.alloc([]const u8, n) else null;
    if (texts) |t| @memset(t, "");
    const Job = struct {
        w: Worker,
        from: usize,
        to: usize,
        err: ?Allocator.Error = null,

        fn work(j: *@This()) void {
            defer j.w.scratch.deinit();
            var start = j.from;
            while (start < j.to) {
                const end = if (std.mem.findAny(u8, j.w.flags[start + 1 .. j.to], &.{ starts_partition, starts_partition | starts_peers })) |k| start + 1 + k else j.to;
                j.w.partition(start, end) catch |e| {
                    j.err = e;
                    return;
                };
                _ = j.w.scratch.reset(.retain_capacity);
                start = end;
            }
        }
    };
    // Every job starts and ends with a partition.
    var jobs: std.ArrayList(Job) = .empty;
    const size = @max(n / (pool.size() * 4), 16384);
    var from: usize = 0;
    while (from < n) {
        var to = @min(from + size, n);
        while (to < n and flags[to] & starts_partition == 0) to += 1;
        try jobs.append(arena, .{ .from = from, .to = to, .w = .{ .in = in, .flags = flags, .call = call, .values = values, .nulls = nulls, .texts = texts, .scratch = .init(gpa), .keep = .init(gpa) } });
        from = to;
    }
    defer for (jobs.items) |*j| j.w.keep.deinit();
    pool.parallel(Job, jobs.items, Job.work);
    var problem: ?[]const u8 = null;
    for (jobs.items) |j| problem = problem orelse j.w.problem;
    // Neighbors often share a text.
    if (texts) |t| {
        var last: []const u8 = "";
        var copy: []const u8 = "";
        for (in.items) |item| {
            const text = &t[item.id];
            if (text.ptr != last.ptr or text.len != last.len) {
                last = text.*;
                copy = try arena.dupe(u8, last);
            }
            text.* = copy;
        }
    }
    var overflow = false;
    var any = false;
    for (jobs.items) |j| {
        if (j.err) |e| return e;
        overflow = overflow or j.w.overflow;
        any = any or j.w.any_null;
    }
    var valid: ?[]u64 = null;
    if (any) {
        valid = try arena.alloc(u64, table.bitWords(n));
        @memset(valid.?, std.math.maxInt(u64));
        for (nulls, 0..) |x, i| if (x != 0) table.clearBit(valid.?, i);
    }
    return .{ .values = values, .valid = valid, .overflow = overflow, .texts = texts, .problem = problem };
}

const Worker = struct {
    in: Input,
    flags: []const u8,
    call: Call,
    /// By the position of the row, not in order.
    values: []i64,
    nulls: []u8,
    texts: ?[][]const u8,
    problem: ?[]const u8 = null,
    scratch: std.heap.ArenaAllocator,
    keep: std.heap.ArenaAllocator,
    overflow: bool = false,
    any_null: bool = false,

    fn put(w: *Worker, i: usize, v: ?i64) void {
        const id = w.in.items[i].id;
        w.values[id] = v orelse 0;
        if (v == null) {
            w.nulls[id] = 1;
            w.any_null = true;
        }
    }

    fn double(v: f64) i64 {
        return @bitCast(v + 0.0);
    }

    /// The end of the peers of row `i`.
    fn peersEnd(w: *const Worker, i: usize, end: usize) usize {
        var k = i + 1;
        while (k < end and w.flags[k] & starts_peers == 0) k += 1;
        return k;
    }

    fn partition(w: *Worker, start: usize, end: usize) Allocator.Error!void {
        const n = end - start;
        const items = w.in.items;
        switch (w.call.function) {
            .row_number => for (start..end) |i| w.put(i, @intCast(i - start + 1)),
            .rank, .dense_rank, .percent_rank, .cume_dist => {
                var i = start;
                var dense: i64 = 0;
                while (i < end) {
                    const next = w.peersEnd(i, end);
                    dense += 1;
                    const v: i64 = switch (w.call.function) {
                        .rank => @intCast(i - start + 1),
                        .dense_rank => dense,
                        .percent_rank => double(if (n == 1) 0 else @as(f64, @floatFromInt(i - start)) / @as(f64, @floatFromInt(n - 1))),
                        .cume_dist => double(@as(f64, @floatFromInt(next - start)) / @as(f64, @floatFromInt(n))),
                        else => unreachable,
                    };
                    for (i..next) |k| w.put(k, v);
                    i = next;
                }
            },
            .ntile => {
                // The first parts get one row more.
                const parts = std.math.lossyCast(usize, w.call.offset);
                const small = n / parts;
                const large = n % parts;
                for (start..end) |i| {
                    const at = i - start;
                    const part = if (at < large * (small + 1)) at / (small + 1) else large + (at - large * (small + 1)) / small;
                    w.put(i, @intCast(part + 1));
                }
            },
            .lag, .lead => {
                const arg = w.call.arg.?;
                const offset: i128 = if (w.call.function == .lag) -@as(i128, w.call.offset) else w.call.offset;
                if (w.call.ignore_nulls) return w.skipping(start, end, offset);
                for (start..end) |i| {
                    const at = @as(i128, i) + offset;
                    const inside = at >= start and at < end;
                    const c = if (inside) arg else w.call.default orelse {
                        w.put(i, null);
                        continue;
                    };
                    const row = items[if (inside) @intCast(at) else i].id;
                    w.put(i, if (isValid(c, row)) valueAt(c, row) else null);
                }
            },
            else => try w.framed(start, end),
        }
    }

    /// Where the rows with a value are, and how many of them come before each row.
    fn present(w: *Worker, start: usize, end: usize) Allocator.Error!struct { places: []const u32, before: []const u32 } {
        const scratch = w.scratch.allocator();
        const before = try scratch.alloc(u32, end - start + 1);
        var places: std.ArrayList(u32) = .empty;
        for (start..end, before[0 .. end - start]) |i, *b| {
            b.* = @intCast(places.items.len);
            if (isValid(w.call.arg.?, w.in.items[i].id)) try places.append(scratch, @intCast(i));
        }
        before[end - start] = @intCast(places.items.len);
        return .{ .places = places.items, .before = before };
    }

    /// lag and lead that only count rows with a value.
    fn skipping(w: *Worker, start: usize, end: usize, offset: i128) Allocator.Error!void {
        const p = try w.present(start, end);
        for (start..end) |i| {
            const before = p.before[i - start];
            const at: i128 = if (offset < 0) before + offset else if (offset > 0) @as(i128, p.before[i - start + 1]) + offset - 1 else {
                w.put(i, if (isValid(w.call.arg.?, w.in.items[i].id)) valueAt(w.call.arg.?, w.in.items[i].id) else null);
                continue;
            };
            if (at >= 0 and at < p.places.len) {
                w.put(i, valueAt(w.call.arg.?, w.in.items[p.places[@intCast(at)]].id));
            } else if (w.call.default) |c| {
                const row = w.in.items[i].id;
                w.put(i, if (isValid(c, row)) valueAt(c, row) else null);
            } else w.put(i, null);
        }
    }

    /// Reads all rows of every frame that differs from the one before.
    fn aggregated(w: *Worker, start: usize, frames: []const [2]u32) Allocator.Error!void {
        const f = w.call.aggregate.?;
        const scratch = w.scratch.allocator();
        const ids = try scratch.alloc(u32, frames.len);
        for (ids, w.in.items[start..][0..frames.len]) |*id, item| id.* = item.id;
        const some = try scratch.alloc(u32, frames.len);
        var arena: std.heap.ArenaAllocator = .init(w.scratch.child_allocator);
        defer arena.deinit();
        var c: functions.Context = .{ .arena = arena.allocator(), .keep = w.keep.allocator() };
        var in = w.call.input;
        var before: [2]u32 = undefined;
        var value: functions.Value = .null;
        const exclude = w.call.frame.exclude;
        var group: usize = 0;
        var group_end: usize = 0;
        for (frames, 0..) |given, i| {
            const frame: [2]u32 = .{ given[0], @max(given[0], given[1]) };
            if (i == group_end) {
                group = i;
                group_end = w.peersEnd(start + i, start + frames.len) - start;
            }
            if (i == 0 or exclude != .none or !std.meta.eql(frame, before)) {
                in.ids = ids[frame[0]..frame[1]];
                if (exclude != .none) {
                    var n: usize = 0;
                    for (frame[0]..frame[1]) |k| {
                        const out = switch (exclude) {
                            .none => false,
                            .current => k == i,
                            .group => k >= group and k < group_end,
                            .ties => k != i and k >= group and k < group_end,
                        };
                        if (out) continue;
                        some[n] = ids[k];
                        n += 1;
                    }
                    in.ids = some[0..n];
                }
                _ = arena.reset(.retain_capacity);
                value = f.run(&c, &in) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Refused => {
                        w.problem = c.problem;
                        return;
                    },
                };
                before = frame;
            }
            w.put(start + i, switch (value) {
                .null => null,
                .int => |v| v,
                .double => |v| double(v),
                .text => |t| text: {
                    w.texts.?[ids[i]] = t;
                    break :text ids[i];
                },
            });
        }
    }

    /// Functions over the rows of a frame. The two ends of the frames only move forward.
    fn framed(w: *Worker, start: usize, end: usize) Allocator.Error!void {
        const items = w.in.items;
        const arg = w.call.arg;
        const n = end - start;
        const scratch = w.scratch.allocator();
        const frames = try scratch.alloc([2]u32, n);
        try w.findFrames(start, end, frames);
        if (w.call.function == .other) return w.aggregated(start, frames);
        if (w.call.ignore_nulls) {
            const p = try w.present(start, end);
            for (frames, start..) |f, i| {
                const low = p.before[f[0]];
                const high = p.before[@max(f[0], f[1])];
                const at: usize = switch (w.call.function) {
                    .first_value => low,
                    .last_value => if (high > low) high - 1 else high,
                    else => low +| std.math.lossyCast(usize, w.call.offset - 1),
                };
                w.put(i, if (at < high) valueAt(arg.?, items[p.places[at]].id) else null);
            }
            return;
        }
        switch (w.call.function) {
            .first_value, .last_value, .nth_value => for (frames, start..) |f, i| {
                const at: usize = switch (w.call.function) {
                    .first_value => f[0],
                    .last_value => f[1] -| 1,
                    else => f[0] +| std.math.lossyCast(usize, w.call.offset - 1),
                };
                if (f[0] >= f[1] or at >= f[1]) {
                    w.put(i, null);
                    continue;
                }
                const row = items[start + at].id;
                w.put(i, if (isValid(arg.?, row)) valueAt(arg.?, row) else null);
            },
            .count, .sum, .avg => {
                const c = arg orelse {
                    for (frames, start..) |f, i| w.put(i, f[1] -| f[0]);
                    return;
                };
                // How many values come before each row.
                const counts = try scratch.alloc(u32, n + 1);
                counts[0] = 0;
                for (counts[1..], counts[0..n], items[start..end]) |*to, before, item| to.* = before + @intFromBool(isValid(c, item.id));
                if (w.call.function == .count) {
                    for (frames, start..) |f, i| w.put(i, if (f[0] < f[1]) counts[f[1]] - counts[f[0]] else 0);
                    return;
                }
                if (c.type.kind == .double) return w.sumDoubles(c, start, frames, counts);
                const sums = try scratch.alloc(i128, n + 1);
                sums[0] = 0;
                for (sums[1..], sums[0..n], items[start..end]) |*to, before, item| to.* = before + if (isValid(c, item.id)) valueAt(c, item.id) else 0;
                const unit: f64 = @floatFromInt(table.pow10(c.type.scale));
                for (frames, start..) |f, i| {
                    const count = if (f[0] < f[1]) counts[f[1]] - counts[f[0]] else 0;
                    if (count == 0) {
                        w.put(i, null);
                        continue;
                    }
                    const sum = sums[f[1]] - sums[f[0]];
                    if (w.call.function == .avg) {
                        // One division, so that equal averages of different frames are the same number.
                        w.put(i, double(@as(f64, @floatFromInt(sum)) / (unit * @as(f64, @floatFromInt(count)))));
                    } else w.put(i, std.math.cast(i64, sum) orelse over: {
                        w.overflow = true;
                        break :over 0;
                    });
                }
            },
            .min, .max => {
                const c = arg.?;
                const sign_double = c.type.kind == .double;
                // Rows that can still become the answer, the best one first.
                const queue = try scratch.alloc(u32, n);
                var head: usize = 0;
                var tail: usize = 0;
                var next: usize = 0;
                for (frames, start..) |f, i| {
                    while (next < f[1]) : (next += 1) {
                        const row = items[start + next].id;
                        if (!isValid(c, row)) continue;
                        const v = valueAt(c, row);
                        while (tail > head) : (tail -= 1) {
                            const last = valueAt(c, items[start + queue[tail - 1]].id);
                            const order = if (sign_double) compareDoubles(v, last) else std.math.order(v, last);
                            if (order == if (w.call.function == .min) std.math.Order.gt else std.math.Order.lt) break;
                        }
                        queue[tail] = @intCast(next);
                        tail += 1;
                    }
                    while (head < tail and queue[head] < f[0]) head += 1;
                    w.put(i, if (head < tail and f[0] < f[1]) valueAt(c, items[start + queue[head]].id) else null);
                }
            },
            else => unreachable,
        }
    }

    /// NaN is the largest.
    fn compareDoubles(a: i64, b: i64) std.math.Order {
        const x = vector.asDouble(a);
        const y = vector.asDouble(b);
        if (std.math.isNan(x)) return if (std.math.isNan(y)) .eq else .gt;
        if (std.math.isNan(y)) return .lt;
        return std.math.order(x, y);
    }

    /// Sums of doubles are not differences of other sums, which would lose digits.
    fn sumDoubles(w: *Worker, c: *const table.Column, start: usize, frames: []const [2]u32, counts: []const u32) Allocator.Error!void {
        const n = frames.len;
        const scratch = w.scratch.allocator();
        const growing = w.call.frame.start.kind == .start;
        // Either all sums from the start, or a tree of sums with the values as its leaves.
        const sums = try scratch.alloc(f64, 2 * n + 1);
        const leaves = if (growing) sums[1 .. n + 1] else sums[n .. 2 * n];
        for (leaves, w.in.items[start..][0..n]) |*to, item| to.* = if (isValid(c, item.id)) vector.asDouble(valueAt(c, item.id)) else 0;
        if (growing) {
            sums[0] = 0;
            for (1..n + 1) |i| sums[i] += sums[i - 1];
        } else {
            var i = n;
            while (i > 1) {
                i -= 1;
                sums[i] = sums[2 * i] + sums[2 * i + 1];
            }
        }
        for (frames, start..) |f, i| {
            const count = if (f[0] < f[1]) counts[f[1]] - counts[f[0]] else 0;
            if (count == 0) {
                w.put(i, null);
                continue;
            }
            var sum: f64 = 0;
            if (growing) sum = sums[f[1]] else {
                var low = f[0] + n;
                var high = f[1] + n;
                while (low < high) : ({
                    low /= 2;
                    high /= 2;
                }) {
                    if (low & 1 != 0) {
                        sum += sums[low];
                        low += 1;
                    }
                    if (high & 1 != 0) {
                        high -= 1;
                        sum += sums[high];
                    }
                }
            }
            w.put(i, double(if (w.call.function == .avg) sum / @as(f64, @floatFromInt(count)) else sum));
        }
    }

    /// The frame of each row, counted from the start of the partition. It is empty if its end does
    /// not come after its start.
    fn findFrames(w: *Worker, start: usize, end: usize, frames: [][2]u32) Allocator.Error!void {
        const n = end - start;
        const frame = w.call.frame;
        inline for (.{ frame.start, frame.end }, 0..) |bound, side| {
            // For the end, the row after the last one counts.
            const add = side;
            switch (bound.kind) {
                .start => for (frames) |*f| {
                    f[side] = 0;
                },
                .end => for (frames) |*f| {
                    f[side] = @intCast(n);
                },
                else => {
                    const offset: i128 = switch (bound.kind) {
                        .preceding => -@as(i128, bound.offset),
                        .following => bound.offset,
                        else => 0,
                    };
                    switch (frame.mode) {
                        .rows => for (frames, 0..) |*f, i| {
                            f[side] = @intCast(std.math.clamp(@as(i128, i) + offset + add, 0, n));
                        },
                        .groups => {
                            // Where each group of peers begins.
                            var groups: std.ArrayList(u32) = .empty;
                            const scratch = w.scratch.allocator();
                            for (w.flags[start..end], 0..) |flag, i| if (i == 0 or flag & starts_peers != 0) try groups.append(scratch, @intCast(i));
                            const count = groups.items.len;
                            try groups.append(scratch, @intCast(n));
                            var group: usize = 0;
                            for (frames, 0..) |*f, i| {
                                if (i == groups.items[group + 1]) group += 1;
                                f[side] = groups.items[@intCast(std.math.clamp(@as(i128, group) + offset + add, 0, count))];
                            }
                        },
                        .range => if (bound.kind == .current) {
                            var i: usize = 0;
                            while (i < n) {
                                const next = w.peersEnd(start + i, end) - start;
                                for (frames[i..next]) |*f| f[side] = @intCast(if (side == 0) i else next);
                                i = next;
                            }
                        } else w.findRange(start, end, frames, side, offset),
                    }
                },
            }
        }
    }

    /// Frames by the distance of values. NULLs only see each other.
    fn findRange(w: *Worker, start: usize, end: usize, frames: [][2]u32, comptime side: usize, offset: i128) void {
        const c = &w.in.order[0];
        const items = w.in.items[start..end];
        var first: usize = 0;
        var last = items.len;
        while (first < last and !isValid(c, items[first].id)) first += 1;
        while (last > first and !isValid(c, items[last - 1].id)) last -= 1;
        for (frames[0..first]) |*f| f[side] = @intCast(if (side == 0) 0 else first);
        for (frames[last..]) |*f| f[side] = @intCast(if (side == 0) last else items.len);
        const sign: i128 = if (w.in.descending) -1 else 1;
        var at = first;
        for (frames[first..last], items[first..last]) |*f, item| {
            const limit = sign * valueAt(c, item.id) + offset;
            while (at < last) : (at += 1) {
                const v = sign * valueAt(c, items[at].id);
                if (if (side == 0) v >= limit else v > limit) break;
            }
            f[side] = @intCast(at);
        }
    }
};
