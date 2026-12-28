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
    /// How many rows or groups, where it is not the same for all rows.
    offsets: ?*const table.Column = null,
    /// For RANGE: the last value inside for each row, and what to compare with it.
    limits: ?*const table.Column = null,
    keys: ?*const table.Column = null,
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
    /// The same, where it is not the same for all rows.
    offsets: ?*const table.Column = null,
    frame: Frame = .{},
    /// The order that the arguments ask for, by the position of the row.
    places: ?Places = null,
    ignore_nulls: bool = false,
    /// For `other`: how to compute it, and what it reads besides the rows.
    aggregate: ?*const aggregate.Function = null,
    input: aggregate.Input = .{ .ids = &.{}, .args = &.{} },
};

/// Another order of the rows, in which partitions are at the same places.
pub const Places = struct {
    /// The place of each row, and where the rows begin and end that are equal to it.
    of: []const u32,
    first: []const u32,
    end: []const u32,
};

/// The places of rows in the order `in`.
pub fn placesOf(arena: Allocator, pool: *Pool, in: Input) Allocator.Error!Places {
    const flags = try boundaries(arena, pool, in);
    const n = in.items.len;
    const all = try arena.alloc(u32, 3 * n);
    const result: Places = .{ .of = all[0..n], .first = all[n .. 2 * n], .end = all[2 * n ..] };
    var from: usize = 0;
    while (from < n) {
        var to = from + 1;
        while (to < n and flags[to] == 0) to += 1;
        for (in.items[from..to], from..) |item, at| {
            all[item.id] = @intCast(at);
            all[n + item.id] = @intCast(from);
            all[2 * n + item.id] = @intCast(to);
        }
        from = to;
    }
    return result;
}

/// How many rows are at each place, with quick sums.
const Counts = struct {
    /// At `i`, the rows at the places that the lowest bit of `i` spans.
    sums: []u32,
    total: u32 = 0,

    fn change(c: *Counts, place: usize, more: bool) void {
        const by: u32 = if (more) 1 else std.math.maxInt(u32);
        c.total +%= by;
        var i = place + 1;
        while (i < c.sums.len) : (i += i & -%i) c.sums[i] +%= by;
    }

    /// How many are at places before this one.
    fn before(c: *const Counts, place: usize) u32 {
        var i = place;
        var sum: u32 = 0;
        while (i > 0) : (i &= i - 1) sum += c.sums[i];
        return sum;
    }

    /// The place of the row that has `n` others before it.
    fn find(c: *const Counts, n: u32) usize {
        var rest = n;
        var at: usize = 0;
        var step = std.math.floorPowerOfTwo(usize, c.sums.len - 1);
        while (step > 0) : (step /= 2) {
            if (at + step < c.sums.len and c.sums[at + step] <= rest) {
                at += step;
                rest -= c.sums[at];
            }
        }
        return at;
    }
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
    const texts: ?[][]const u8 = if (call.aggregate != null and call.aggregate.?.givesText()) try arena.alloc([]const u8, n) else null;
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

    /// The constant after the argument, or its value for this row.
    fn offsetOf(w: *const Worker, id: usize) ?i64 {
        const c = w.call.offsets orelse return w.call.offset;
        return if (isValid(c, id)) valueAt(c, id) else null;
    }

    /// Which of `parts` parts of `n` rows the row at `at` is in. The first ones get one row more.
    fn partOf(n: usize, parts: usize, at: usize) i64 {
        const small = n / parts;
        const large = n % parts;
        return @intCast(1 + if (at < large * (small + 1)) at / (small + 1) else large + (at - large * (small + 1)) / small);
    }

    fn partition(w: *Worker, start: usize, end: usize) Allocator.Error!void {
        const n = end - start;
        const items = w.in.items;
        if (w.call.places != null and w.call.function != .other) return w.placed(start, end);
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
                for (start..end) |i| {
                    const parts = w.offsetOf(items[i].id) orelse {
                        w.put(i, null);
                        continue;
                    };
                    if (parts < 1) {
                        w.problem = "the number of parts must be above 0";
                        return;
                    }
                    w.put(i, partOf(n, std.math.lossyCast(usize, parts), i - start));
                }
            },
            .lag, .lead => {
                const arg = w.call.arg.?;
                const sign: i128 = if (w.call.function == .lag) -1 else 1;
                if (w.call.ignore_nulls) return w.skipping(start, end, sign);
                for (start..end) |i| {
                    const offset = sign * (w.offsetOf(items[i].id) orelse {
                        w.put(i, null);
                        continue;
                    });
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
    fn skipping(w: *Worker, start: usize, end: usize, sign: i128) Allocator.Error!void {
        const p = try w.present(start, end);
        for (start..end) |i| {
            const offset = sign * (w.offsetOf(w.in.items[i].id) orelse {
                w.put(i, null);
                continue;
            });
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

    /// Functions with an order of their own for the rows of the frame, or that leave some of them out.
    fn placed(w: *Worker, start: usize, end: usize) Allocator.Error!void {
        const n = end - start;
        const scratch = w.scratch.allocator();
        const items = w.in.items[start..end];
        const frames = try scratch.alloc([2]u32, n);
        try w.findFrames(start, end, frames);
        if (w.problem != null) return;
        // Which row is at each place.
        const rows = try scratch.alloc(u32, n);
        const places = try scratch.alloc(u32, n);
        for (items, places, 0..) |item, *place, i| {
            place.* = if (w.call.places) |p| p.of[item.id] - @as(u32, @intCast(start)) else @intCast(i);
            rows[place.*] = item.id;
        }
        const sums = try scratch.alloc(u32, n + 1);
        @memset(sums, 0);
        var counts: Counts = .{ .sums = sums };
        const exclude = w.call.frame.exclude;
        const f = w.call.function;
        var now: [2]u32 = .{ 0, 0 };
        var group: usize = 0;
        var group_end: usize = 0;
        for (frames, items, places, 0..) |given, item, place, i| {
            const frame: [2]u32 = .{ given[0], @max(given[0], given[1]) };
            if (frame[0] >= now[1] or frame[1] <= now[0]) {
                w.tally(&counts, places, now[0], now[1], start, false);
                w.tally(&counts, places, frame[0], frame[1], start, true);
            } else {
                w.tally(&counts, places, now[0], frame[0], start, false);
                w.tally(&counts, places, frame[0], now[0], start, true);
                w.tally(&counts, places, frame[1], now[1], start, false);
                w.tally(&counts, places, now[1], frame[1], start, true);
            }
            now = frame;
            if (i == group_end) {
                group = i;
                group_end = w.peersEnd(start + i, end) - start;
            }
            // Rows are left out for a moment only.
            const out: [2]usize = switch (exclude) {
                .none => .{ 0, 0 },
                .current => .{ i, i + 1 },
                .group, .ties => .{ group, group_end },
            };
            const low = @max(out[0], frame[0]);
            const high = @max(low, @min(out[1], frame[1]));
            w.tally(&counts, places, low, high, start, false);
            const back = exclude == .ties and i >= frame[0] and i < frame[1];
            if (back) w.tally(&counts, places, i, i + 1, start, true);
            defer {
                if (back) w.tally(&counts, places, i, i + 1, start, false);
                w.tally(&counts, places, low, high, start, true);
            }

            const first = if (w.call.places) |p| p.first[item.id] - start else place;
            const last = if (w.call.places) |p| p.end[item.id] - start else place + 1;
            const size = counts.total;
            switch (f) {
                .row_number => w.put(start + i, counts.before(place) + 1),
                .rank => w.put(start + i, counts.before(first) + 1),
                .percent_rank => w.put(start + i, double(if (size < 2) 0 else @as(f64, @floatFromInt(counts.before(first))) / @as(f64, @floatFromInt(size - 1)))),
                .cume_dist => w.put(start + i, double(if (size == 0) 0 else @as(f64, @floatFromInt(counts.before(last))) / @as(f64, @floatFromInt(size)))),
                .ntile => {
                    const parts = w.offsetOf(item.id) orelse {
                        w.put(start + i, null);
                        continue;
                    };
                    if (parts < 1) {
                        w.problem = "the number of parts must be above 0";
                        return;
                    }
                    w.put(start + i, if (size == 0) null else partOf(size, std.math.lossyCast(usize, parts), @min(counts.before(place), size - 1)));
                },
                .lag, .lead, .first_value, .last_value, .nth_value => {
                    const c = w.call.arg.?;
                    const at: ?i128 = switch (f) {
                        .first_value => 0,
                        .last_value => @as(i128, size) - 1,
                        else => if (w.offsetOf(item.id)) |by| switch (f) {
                            .nth_value => @as(i128, by) - 1,
                            .lag => @as(i128, counts.before(place)) - by,
                            // This row itself may not be one of those that count.
                            else => @as(i128, counts.before(place)) + by - @intFromBool(counts.before(place + 1) == counts.before(place)),
                        } else null,
                    };
                    if (at == null) {
                        w.put(start + i, null);
                    } else if (at.? >= 0 and at.? < size) {
                        const row = rows[counts.find(@intCast(at.?))];
                        w.put(start + i, if (isValid(c, row)) valueAt(c, row) else null);
                    } else if (w.call.default) |d| {
                        w.put(start + i, if (isValid(d, item.id)) valueAt(d, item.id) else null);
                    } else w.put(start + i, null);
                },
                else => unreachable,
            }
        }
    }

    fn tally(w: *const Worker, counts: *Counts, places: []const u32, from: usize, to: usize, start: usize, more: bool) void {
        if (from >= to) return;
        for (places[from..to], w.in.items[start + from .. start + to]) |place, item| {
            if (w.call.ignore_nulls and !isValid(w.call.arg.?, item.id)) continue;
            counts.change(place, more);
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
                if (w.call.places) |p| {
                    const sorted = some[0..in.ids.len];
                    if (exclude == .none) @memcpy(sorted, in.ids);
                    std.mem.sortUnstable(u32, sorted, p.of, struct {
                        fn less(of: []const u32, a: u32, b: u32) bool {
                            return of[a] < of[b];
                        }
                    }.less);
                    in.ids = sorted;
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
        if (w.call.frame.exclude != .none and w.call.function != .other) return w.placed(start, end);
        try w.findFrames(start, end, frames);
        if (w.problem != null) return;
        if (w.call.function == .other) return w.aggregated(start, frames);
        const nth = w.call.function == .nth_value;
        if (w.call.ignore_nulls) {
            const p = try w.present(start, end);
            for (frames, start..) |f, i| {
                const low = p.before[f[0]];
                const high = p.before[@max(f[0], f[1])];
                const by = if (nth) w.offsetOf(items[i].id) orelse 0 else 1;
                const at: usize = switch (w.call.function) {
                    .first_value => low,
                    .last_value => if (high > low) high - 1 else high,
                    else => if (by < 1) high else low +| std.math.lossyCast(usize, by - 1),
                };
                w.put(i, if (at < high) valueAt(arg.?, items[p.places[at]].id) else null);
            }
            return;
        }
        switch (w.call.function) {
            .first_value, .last_value, .nth_value => for (frames, start..) |f, i| {
                const by = if (nth) w.offsetOf(items[i].id) orelse 0 else 1;
                const at: usize = switch (w.call.function) {
                    .first_value => f[0],
                    .last_value => f[1] -| 1,
                    else => if (by < 1) f[1] else f[0] +| std.math.lossyCast(usize, by - 1),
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
                if (w.jumps()) return w.bestOf(c, start, frames);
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

    /// Whether a frame can begin or end before the one of the row before.
    fn jumps(w: *const Worker) bool {
        const f = w.call.frame;
        return f.start.offsets != null or f.end.offsets != null or f.start.limits != null or f.end.limits != null;
    }

    /// min and max of frames anywhere, by a tree of the best rows.
    fn bestOf(w: *Worker, c: *const table.Column, start: usize, frames: []const [2]u32) Allocator.Error!void {
        const n = frames.len;
        const none = std.math.maxInt(u32);
        const best = try w.scratch.allocator().alloc(u32, 2 * n);
        for (best[n..], w.in.items[start..][0..n]) |*to, item| to.* = if (isValid(c, item.id)) item.id else none;
        var k = n;
        while (k > 1) {
            k -= 1;
            best[k] = w.better(c, best[2 * k], best[2 * k + 1]);
        }
        for (frames, start..) |f, i| {
            var found: u32 = none;
            var low = f[0] + n;
            var high = @max(f[0], f[1]) + n;
            while (low < high) : ({
                low /= 2;
                high /= 2;
            }) {
                if (low & 1 != 0) {
                    found = w.better(c, found, best[low]);
                    low += 1;
                }
                if (high & 1 != 0) {
                    high -= 1;
                    found = w.better(c, found, best[high]);
                }
            }
            w.put(i, if (found == none) null else valueAt(c, found));
        }
    }

    fn better(w: *const Worker, c: *const table.Column, a: u32, b: u32) u32 {
        const none = std.math.maxInt(u32);
        if (a == none) return b;
        if (b == none) return a;
        const order = if (c.type.kind == .double) compareDoubles(valueAt(c, a), valueAt(c, b)) else std.math.order(valueAt(c, a), valueAt(c, b));
        return if (order == if (w.call.function == .min) std.math.Order.gt else std.math.Order.lt) b else a;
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
                    const sign: i128 = if (bound.kind == .preceding) -1 else 1;
                    switch (frame.mode) {
                        .rows => for (frames, 0..) |*f, i| {
                            const by = if (bound.offsets == null) offset else sign * (w.distance(bound, start + i) orelse return);
                            f[side] = @intCast(std.math.clamp(@as(i128, i) + by + add, 0, n));
                        },
                        .groups => {
                            // Where each group of peers begins.
                            var groups: std.ArrayList(u32) = .empty;
                            const scratch = w.scratch.allocator();
                            for (w.flags[start..end], 0..) |flag, i| if (i == 0 or flag & starts_peers != 0) try groups.append(scratch, @intCast(i));
                            const group_count = groups.items.len;
                            try groups.append(scratch, @intCast(n));
                            var group: usize = 0;
                            for (frames, 0..) |*f, i| {
                                if (i == groups.items[group + 1]) group += 1;
                                const by = if (bound.offsets != null) sign * (w.distance(bound, start + i) orelse return) else offset;
                                f[side] = groups.items[@intCast(std.math.clamp(@as(i128, group) + by + add, 0, group_count))];
                            }
                        },
                        .range => if (bound.kind == .current) {
                            var i: usize = 0;
                            while (i < n) {
                                const next = w.peersEnd(start + i, end) - start;
                                for (frames[i..next]) |*f| f[side] = @intCast(if (side == 0) i else next);
                                i = next;
                            }
                        } else if (bound.limits != null) w.findLimits(start, end, frames, side, bound) else w.findRange(start, end, frames, side, offset),
                    }
                },
            }
        }
    }

    /// How many rows or groups a bound is away from a row, unless that is a mistake.
    fn distance(w: *Worker, bound: Bound, i: usize) ?i64 {
        const c = bound.offsets.?;
        const id = w.in.items[i].id;
        if (!isValid(c, id)) {
            w.problem = "the distance of a frame cannot be NULL";
            return null;
        }
        const v = valueAt(c, id);
        if (v < 0) {
            w.problem = "the distance of a frame cannot be negative";
            return null;
        }
        return v;
    }

    /// Frames that end at a value that was computed for each row.
    fn findLimits(w: *Worker, start: usize, end: usize, frames: [][2]u32, comptime side: usize, bound: Bound) void {
        const limits = bound.limits.?;
        const keys = bound.keys.?;
        const items = w.in.items[start..end];
        var first: usize = 0;
        var last = items.len;
        while (first < last and !isValid(keys, items[first].id)) first += 1;
        while (last > first and !isValid(keys, items[last - 1].id)) last -= 1;
        var at = first;
        for (frames, items, 0..) |*f, item, i| {
            if (i < first or i >= last) {
                f[side] = @intCast(if (side == 0) (if (i < first) 0 else last) else (if (i < first) first else items.len));
                continue;
            }
            // Without a limit, only equal rows count.
            const from = if (isValid(limits, item.id)) limits else keys;
            const limit = valueAt(from, item.id);
            const wrong: std.math.Order = if ((bound.kind == .preceding) != w.in.descending) .gt else .lt;
            if (compareAs(keys, limit, valueAt(keys, item.id)) == wrong) {
                w.problem = "the distance of a frame cannot be negative";
                return;
            }
            // Mostly the limits come in order too.
            while (at > first and !w.isBefore(keys, items[at - 1].id, limit, side)) at -= 1;
            while (at < last and w.isBefore(keys, items[at].id, limit, side)) at += 1;
            f[side] = @intCast(at);
        }
    }

    fn compareAs(c: *const table.Column, a: i64, b: i64) std.math.Order {
        return if (c.type.kind == .double) compareDoubles(a, b) else std.math.order(a, b);
    }

    /// Whether the frame begins, or for its end stops, after this row.
    fn isBefore(w: *const Worker, keys: *const table.Column, id: usize, limit: i64, comptime side: usize) bool {
        const order = compareAs(keys, valueAt(keys, id), limit);
        return (side == 1 and order == .eq) or order == @as(std.math.Order, if (w.in.descending) .gt else .lt);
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
