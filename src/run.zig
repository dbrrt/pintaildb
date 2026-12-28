//! Runs pipelines: threads scan a table in morsels and push batches through filters and joins
//! into a sink, which collects rows, builds a join table, or groups.
const std = @import("std");
const builtin = @import("builtin");
const Pool = @import("pool.zig").Pool;
const sorting = @import("sort.zig");
const sql = @import("sql.zig");
const boxed = @import("boxed.zig");
const table = @import("table.zig");
const vector = @import("vector.zig");
const Allocator = std.mem.Allocator;
const Batch = vector.Batch;
const Mask = vector.Mask;
const Node = vector.Node;
const NodeIndex = vector.NodeIndex;
const absent = vector.absent;
const vector_size = vector.vector_size;

pub const morsel_size = 8 * vector_size;
/// A table with fewer rows is read as fast without its zones.
pub const least_zoned = 1 << 18;

pub const JoinKind = enum { inner, left, semi, anti };

pub const Probe = struct {
    table: *const JoinTable,
    keys: []const NodeIndex,
    kind: JoinKind,
    /// Must hold for a pair of rows to match. Only for kinds other than inner.
    residual: ?NodeIndex = null,
};

pub const Step = struct {
    what: union(enum) { filter: NodeIndex, probe: Probe },
    /// The relations in the batch before this step.
    live: []const u32,
};

pub const Sink = union(enum) {
    groups: *const GroupPlan,
    collect: []const NodeIndex,
    build: struct { keys: []const NodeIndex, relations: []const u32 },
    /// Only notes which keys there are, as bits from `min` on.
    mark: struct {
        key: NodeIndex,
        min: i64,
        bits: []u64,
        /// If set, a key that comes twice is noted here and stops the pipeline.
        repeated: ?*std.atomic.Value(bool) = null,
    },
};

/// Something that rows need a match in.
pub const Skip = struct {
    zones: []table.Zone,
    values: table.Values,
    table: *const JoinTable,

    /// Whether none of the rows of a morsel can have one. If its range is not known yet, it is now.
    fn applies(s: *const Skip, start: usize, end: usize) bool {
        const zone = &s.zones[start / morsel_size];
        if (zone.min > zone.max) switch (s.values) {
            inline else => |all| {
                zone.min, zone.max = std.mem.minMax(std.meta.Elem(@TypeOf(all)), all[start..end]);
            },
        };
        return !s.table.hasBetween(zone.min, zone.max);
    }
};

pub const Pipeline = struct {
    nodes: []const Node,
    relations: []const vector.Relation,
    /// Rows of relation 0. Can be 0 if a condition is known to be false.
    rows: usize,
    steps: []const Step,
    sink: Sink,
    /// If set, the rows are these tuples of positions instead of all rows of relation 0.
    source: ?*const JoinTable = null,
    skips: []const Skip = &.{},
    next_row: std.atomic.Value(usize) = .init(0),
};

/// The rows of one side of a join, found by their keys. Every row is a tuple of positions, one for
/// each relation that was joined before.
///
/// If the keys are one integer from a range that is not too wide, the table is a bitmap of the
/// keys, with the number of keys before every word. That gives each key its rank, and the rows are
/// stored in the order of the ranks. Most of a lookup stays in the cache, above all if it fails.
/// All other keys are found by a hash table with chains.
pub const JoinTable = struct {
    relations: []const u32,
    rows: usize = 0,
    ids: []const []u32 = &.{},
    unique: bool = true,
    /// It only knows which keys there are, not in which rows.
    only_keys: bool = false,

    min: i64 = 0,
    bits: ?[]const u64 = null,
    ranks: []const u32 = &.{},
    /// Where the rows of each rank start, if some keys repeat.
    starts: []const u32 = &.{},

    keys: []const []i64 = &.{},
    /// Position plus one of the first row with a hash.
    heads: []u32 = &.{},
    next: []u32 = &.{},

    inline fn has(bits: []const u64, slot: u64) bool {
        return slot / 64 < bits.len and bits[@intCast(slot / 64)] >> @truncate(slot) & 1 != 0;
    }

    /// False only if no key is in the range. It does not look at very many.
    fn hasBetween(t: *const JoinTable, min: i64, max: i64) bool {
        const bits = t.bits.?;
        if (max < t.min) return false;
        const from: u64 = @intCast(@max(@as(i128, min) - t.min, 0));
        const to: u64 = @intCast(@as(i128, max) - t.min);
        const first = from / 64;
        const last = @min(to / 64, bits.len -| 1);
        if (first >= bits.len) return false;
        if (last - first > 1024) return true;
        for (bits[@intCast(first)..@intCast(last + 1)], @intCast(first)..) |word, i| {
            var x = word;
            if (i == first) x &= @as(u64, std.math.maxInt(u64)) << @truncate(from);
            if (i == to / 64) x &= @as(u64, std.math.maxInt(u64)) >> @truncate(63 - to % 64);
            if (x != 0) return true;
        }
        return false;
    }

    /// How many keys come before this one.
    inline fn rank(bits: []const u64, ranks: []const u32, slot: u64) u32 {
        const below = bits[@intCast(slot / 64)] & ((@as(u64, 1) << @truncate(slot)) - 1);
        return ranks[@intCast(slot / 64)] + @popCount(below);
    }

    inline fn matches(t: *const JoinTable, row: u32, keys: []const [vector_size]i64, i: usize) bool {
        for (t.keys, keys) |stored, *wanted| if (stored[row] != wanted[i]) return false;
        return true;
    }
};

fn hashKeys(keys: []const [vector_size]i64, hashes: []u64) void {
    @memset(hashes, 0);
    for (keys) |*register| for (hashes, register[0..hashes.len]) |*h, key| {
        h.* = mix(h.*, key);
    };
}

inline fn mix(h: u64, key: i64) u64 {
    const x = @as(u128, h ^ @as(u64, @bitCast(key)) ^ 0x9e3779b97f4a7c15) * 0xd6e8feb86659fd93;
    return @as(u64, @truncate(x)) ^ @as(u64, @truncate(x >> 64));
}

/// Some rows of a result, one array per column.
pub const Chunk = struct {
    /// Where in relation 0 the rows come from.
    order: usize,
    n: usize,
    columns: []const []const i64,
    valid: []const ?*const Mask,
};

const StepState = struct {
    ids: [][vector_size]u32,
    keys: [][vector_size]i64,
    hashes: [vector_size]u64,
    heads: [vector_size]u32,
    /// Pairs of a row of the batch and a row of the join table.
    source: [vector_size]u32,
    target: [vector_size]u32,
    matched: Mask,
    /// Rows that still look for a match, and for each the end of what it can look at.
    active: [vector_size]u32,
    ends: [vector_size]u32,
};

pub const Worker = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    pipeline: *Pipeline,
    machine: vector.Machine = undefined,
    states: []StepState = &.{},
    /// A worker that comes when all rows are taken does not prepare anything.
    prepared: bool = false,
    base: usize = 0,
    err: ?Allocator.Error = null,

    chunks: std.ArrayList(Chunk) = .empty,
    built_rows: usize = 0,
    built_ids: []std.ArrayList(u32) = &.{},
    built_keys: []std.ArrayList(i64) = &.{},
    /// Not inside of the worker, because it is large.
    grouper: ?*Grouper = null,

    pub fn deinit(w: *Worker) void {
        for (w.built_ids) |*l| l.deinit(w.gpa);
        for (w.built_keys) |*l| l.deinit(w.gpa);
        if (w.grouper) |g| g.groups.deinit();
        w.arena.deinit();
    }

    fn run(w: *Worker) void {
        w.work() catch |e| {
            w.err = e;
        };
    }

    fn prepare(w: *Worker) Allocator.Error!void {
        const arena = w.arena.allocator();
        const p = w.pipeline;
        w.prepared = true;
        w.machine = try .init(arena, p.nodes, p.relations);
        w.states = try arena.alloc(StepState, p.steps.len);
        for (w.states, p.steps) |*s, step| {
            s.ids = try arena.alloc([vector_size]u32, p.relations.len);
            s.keys = switch (step.what) {
                .filter => &.{},
                .probe => |x| try arena.alloc([vector_size]i64, x.keys.len),
            };
        }
        switch (p.sink) {
            .collect => {},
            .mark => {},
            .build => |b| {
                const ids = try arena.alloc(std.ArrayList(u32), b.relations.len);
                @memset(ids, .empty);
                w.built_ids = ids;
                const keys = try arena.alloc(std.ArrayList(i64), b.keys.len);
                @memset(keys, .empty);
                w.built_keys = keys;
            },
            .groups => |g| {
                // Not in place: a failure must not leave half of a grouper behind.
                const key_registers = try arena.alloc([vector_size]i64, g.keys.len + 1);
                const groups: Groups = try .init(w.gpa, g, 0);
                const grouper = arena.create(Grouper) catch |e| {
                    var unused = groups;
                    unused.deinit();
                    return e;
                };
                grouper.* = .{ .plan = g, .groups = groups, .key_registers = key_registers };
                w.grouper = grouper;
            },
        }
    }

    fn work(w: *Worker) Allocator.Error!void {
        const arena = w.arena.allocator();
        const p = w.pipeline;
        while (true) {
            const start = p.next_row.fetchAdd(morsel_size, .monotonic);
            if (start >= p.rows) break;
            const end = @min(start + morsel_size, p.rows);
            if (for (p.skips) |*s| {
                if (s.applies(start, end)) break true;
            } else false) continue;
            if (!w.prepared) try w.prepare();
            w.base = start;
            if (p.source) |source| {
                const ids = try arena.alloc([vector_size]u32, p.relations.len);
                while (w.base < end) : (w.base += vector_size) {
                    const n = @min(vector_size, end - w.base);
                    for (source.relations, source.ids) |r, from| @memcpy(ids[r][0..n], from[w.base..][0..n]);
                    try w.push(0, &.{ .n = n, .ids = ids });
                }
            } else while (w.base < end) : (w.base += vector_size) {
                const batch: Batch = .{ .n = @min(vector_size, end - w.base), .dense = w.base, .ids = &.{} };
                try w.push(0, &batch);
            }
        }
        if (w.grouper) |g| if (g.plan.layout.direct == null) try g.partition(arena);
    }

    fn push(w: *Worker, i: usize, b: *const Batch) Allocator.Error!void {
        if (b.n == 0) return;
        w.machine.reset();
        const steps = w.pipeline.steps;
        if (i == steps.len) return w.finish(b);
        const s = &w.states[i];
        switch (steps[i].what) {
            .filter => |f| {
                const t = w.machine.test_(f, b);
                const k = vector.positions(t.set, b.n, &s.source);
                if (k == b.n) return w.push(i + 1, b);
                select(s, steps[i].live, b, k);
                return w.push(i + 1, &.{ .n = k, .ids = s.ids });
            },
            .probe => |p| return w.probe(i, s, p, b),
        }
    }

    /// Copies the positions of the first `k` rows in `source`.
    fn select(s: *StepState, live: []const u32, b: *const Batch, k: usize) void {
        for (live) |r| {
            const out = s.ids[r][0..k];
            if (r == 0) if (b.dense) |base| {
                for (out, s.source[0..k]) |*o, i| o.* = @intCast(base + i);
                continue;
            };
            const ids = &b.ids[r];
            for (out, s.source[0..k]) |*o, i| o.* = ids[i];
        }
    }

    fn probe(w: *Worker, i: usize, s: *StepState, p: Probe, b: *const Batch) Allocator.Error!void {
        const n = b.n;
        const t = p.table;
        // Later steps use the same registers, so the keys are copied.
        var valid: Mask = @splat(std.math.maxInt(u64));
        for (p.keys, s.keys) |k, *to| {
            const operand = w.machine.eval(k, b);
            if (operand.constant) |c| @memset(to[0..n], c) else @memcpy(to[0..n], operand.values[0..n]);
            if (operand.valid) |v| for (&valid, v) |*x, y| {
                x.* &= y;
            };
        }
        const pairs = p.kind == .inner or p.kind == .left or p.residual != null;
        @memset(&s.matched, 0);
        if (t.rows == 0) return w.pass(i, s, p, b);
        if (p.residual != null and (p.kind == .semi or p.kind == .anti) and !t.unique) return w.probeOnce(i, s, p, b, &valid);
        var k: usize = 0;
        if (t.bits) |bits| {
            if (!pairs) {
                var word: usize = 0;
                while (word * 64 < n) : (word += 1) {
                    var found: u64 = 0;
                    for (s.keys[0][word * 64 .. @min(word * 64 + 64, n)], 0..) |key, at|
                        found |= @as(u64, @intFromBool(JoinTable.has(bits, @bitCast(key -% t.min)))) << @intCast(at);
                    s.matched[word] = found & valid[word];
                }
                return w.pass(i, s, p, b);
            }
            var found: usize = 0;
            for (s.keys[0][0..n], 0..) |key, row| {
                s.source[found] = @intCast(row);
                found += @intFromBool(JoinTable.has(bits, @bitCast(key -% t.min)) and vector.bit(&valid, row));
            }
            if (t.unique) {
                for (s.source[0..found], s.target[0..found]) |row, *to|
                    to.* = JoinTable.rank(bits, t.ranks, @bitCast(s.keys[0][row] -% t.min));
                k = found;
            } else {
                @memcpy(s.heads[0..found], s.source[0..found]);
                for (s.heads[0..found]) |row| {
                    const r = JoinTable.rank(bits, t.ranks, @bitCast(s.keys[0][row] -% t.min));
                    var at = t.starts[r];
                    const end = t.starts[r + 1];
                    while (at < end) {
                        const some = @min(end - at, vector_size - k);
                        @memset(s.source[k..][0..some], row);
                        for (s.target[k..][0..some], at..) |*to, x| to.* = @intCast(x);
                        at += @intCast(some);
                        k += some;
                        if (k == vector_size) {
                            try w.emit(i, s, p, b, k);
                            k = 0;
                        }
                    }
                }
            }
        } else {
            hashKeys(s.keys, s.hashes[0..n]);
            const last = t.heads.len - 1;
            if (last > 1 << 16) for (s.hashes[0..n]) |h| @prefetch(&t.heads[@intCast(h & last)], .{});
            for (s.heads[0..n], s.hashes[0..n], 0..) |*to, h, row| to.* = if (vector.bit(&valid, row)) t.heads[@intCast(h & last)] else 0;
            for (0..n) |row| {
                var h = s.heads[row];
                while (h != 0) : (h = t.next[h - 1]) {
                    if (!t.matches(h - 1, s.keys, row)) continue;
                    if (!pairs) {
                        s.matched[row / 64] |= @as(u64, 1) << @intCast(row % 64);
                        break;
                    }
                    s.source[k] = @intCast(row);
                    s.target[k] = h - 1;
                    k += 1;
                    if (k == vector_size) {
                        try w.emit(i, s, p, b, k);
                        k = 0;
                    }
                }
            }
        }
        if (k > 0) try w.emit(i, s, p, b, k);
        return w.pass(i, s, p, b);
    }

    /// Finds out which rows have a partner that fulfils the other condition too. A row that has found
    /// one looks no further.
    fn probeOnce(w: *Worker, i: usize, s: *StepState, p: Probe, b: *const Batch, valid: *const Mask) Allocator.Error!void {
        const t = p.table;
        var active: usize = 0;
        if (t.bits) |bits| {
            for (s.keys[0][0..b.n], 0..) |key, row| {
                const slot: u64 = @bitCast(key -% t.min);
                if (!JoinTable.has(bits, slot) or !vector.bit(valid, row)) continue;
                const r = JoinTable.rank(bits, t.ranks, slot);
                s.active[active] = @intCast(row);
                s.heads[row] = t.starts[r];
                s.ends[row] = t.starts[r + 1];
                active += 1;
            }
        } else {
            hashKeys(s.keys, s.hashes[0..b.n]);
            for (s.hashes[0..b.n], 0..) |h, row| {
                if (!vector.bit(valid, row)) continue;
                s.heads[row] = t.heads[@intCast(h & (t.heads.len - 1))];
                if (s.heads[row] == 0) continue;
                s.active[active] = @intCast(row);
                active += 1;
            }
        }
        // How many partners a row looks at before its condition is checked.
        var some: usize = 1;
        while (active > 0) : (some = @min(some * 2, 64)) {
            var k: usize = 0;
            var left: usize = 0;
            for (s.active[0..active]) |row| {
                var taken: usize = 0;
                while (taken < some) : (taken += 1) {
                    if (t.bits != null) {
                        if (s.heads[row] == s.ends[row]) break;
                        s.target[k] = s.heads[row];
                        s.heads[row] += 1;
                    } else {
                        var h = s.heads[row];
                        while (h != 0 and !t.matches(h - 1, s.keys, row)) h = t.next[h - 1];
                        s.heads[row] = h;
                        if (h == 0) break;
                        s.target[k] = h - 1;
                        s.heads[row] = t.next[h - 1];
                    }
                    s.source[k] = row;
                    k += 1;
                    if (k == vector_size) {
                        try w.emit(i, s, p, b, k);
                        k = 0;
                    }
                }
            }
            if (k > 0) try w.emit(i, s, p, b, k);
            for (0..active) |at| {
                const row = s.active[at];
                if (vector.bit(&s.matched, row) or (if (t.bits != null) s.heads[row] == s.ends[row] else s.heads[row] == 0)) continue;
                s.active[left] = row;
                left += 1;
            }
            active = left;
        }
        return w.pass(i, s, p, b);
    }

    /// Hands over the rows that count because they did, or did not, match.
    fn pass(w: *Worker, i: usize, s: *StepState, p: Probe, b: *const Batch) Allocator.Error!void {
        if (p.kind == .inner) return;
        if (p.kind != .semi) for (&s.matched) |*word| {
            word.* = ~word.*;
        };
        const k = vector.positions(&s.matched, b.n, &s.source);
        select(s, w.pipeline.steps[i].live, b, k);
        if (p.kind == .left) for (p.table.relations) |r| @memset(s.ids[r][0..k], absent);
        try w.push(i + 1, &.{ .n = k, .ids = s.ids });
    }

    /// Handles `k` pairs of rows with equal keys.
    fn emit(w: *Worker, i: usize, s: *StepState, p: Probe, b: *const Batch, k_in: usize) Allocator.Error!void {
        var k = k_in;
        const live = w.pipeline.steps[i].live;
        while (true) {
            select(s, live, b, k);
            for (p.table.relations, p.table.ids) |r, ids| {
                for (s.ids[r][0..k], s.target[0..k]) |*o, row| o.* = ids[row];
            }
            const residual = p.residual orelse break;
            w.machine.reset();
            const t = w.machine.test_(residual, &.{ .n = k, .ids = s.ids });
            var kept: [vector_size]u32 = undefined;
            const n = vector.positions(t.set, k, &kept);
            for (kept[0..n], 0..) |from, to| {
                s.source[to] = s.source[from];
                s.target[to] = s.target[from];
            }
            if (n == k) break;
            k = n;
            select(s, live, b, k);
            for (p.table.relations, p.table.ids) |r, ids| {
                for (s.ids[r][0..k], s.target[0..k]) |*o, row| o.* = ids[row];
            }
            break;
        }
        if (p.kind != .inner) for (s.source[0..k]) |row| {
            s.matched[row / 64] |= @as(u64, 1) << @intCast(row % 64);
        };
        if (p.kind == .inner or p.kind == .left) try w.push(i + 1, &.{ .n = k, .ids = s.ids });
    }

    fn finish(w: *Worker, b: *const Batch) Allocator.Error!void {
        const m = &w.machine;
        switch (w.pipeline.sink) {
            .groups => try w.grouper.?.add(w.arena.allocator(), m, b),
            .collect => |outputs| {
                const arena = w.arena.allocator();
                const columns = try arena.alloc([]const i64, outputs.len);
                const valid = try arena.alloc(?*const Mask, outputs.len);
                for (outputs, columns, valid) |node, *column, *v| {
                    const operand = m.eval(node, b);
                    const values = try arena.alloc(i64, b.n);
                    if (operand.constant) |c| @memset(values, c) else @memcpy(values, operand.values[0..b.n]);
                    column.* = values;
                    v.* = null;
                    if (operand.valid) |mask| {
                        const copy = try arena.create(Mask);
                        copy.* = mask.*;
                        v.* = copy;
                    }
                }
                try w.chunks.append(arena, .{ .order = w.base, .n = b.n, .columns = columns, .valid = valid });
            },
            .mark => |mark| {
                const operand = m.eval(mark.key, b);
                var before = false;
                for (0..b.n) |row| {
                    if (operand.valid) |v| if (!vector.bit(v, row)) continue;
                    const slot: u64 = @bitCast((operand.constant orelse operand.values[row]) -% mark.min);
                    before = setBit(mark.bits, slot) or before;
                }
                if (before) if (mark.repeated) |repeated| {
                    repeated.store(true, .monotonic);
                    w.pipeline.next_row.store(w.pipeline.rows, .monotonic);
                };
            },
            .build => |build| {
                // A NULL key matches nothing.
                var valid: Mask = @splat(std.math.maxInt(u64));
                var nullable = false;
                for (build.keys) |k| if (m.eval(k, b).valid) |v| {
                    nullable = true;
                    for (&valid, v) |*x, y| x.* &= y;
                };
                var kept: [vector_size]u32 = undefined;
                const n = if (nullable) vector.positions(&valid, b.n, &kept) else b.n;
                w.built_rows += n;
                for (build.keys, w.built_keys) |k, *list| {
                    const operand = m.eval(k, b);
                    const out = try list.addManyAsSlice(w.gpa, n);
                    if (operand.constant) |c| {
                        @memset(out, c);
                    } else if (nullable) {
                        for (out, kept[0..n]) |*o, row| o.* = operand.values[row];
                    } else @memcpy(out, operand.values[0..n]);
                }
                for (build.relations, w.built_ids) |r, *list| {
                    const out = try list.addManyAsSlice(w.gpa, n);
                    for (out, 0..) |*o, k| {
                        const row = if (nullable) kept[k] else k;
                        o.* = if (r == 0 and b.dense != null) @intCast(b.dense.? + row) else b.ids[r][row];
                    }
                }
            },
        }
    }
};

/// Sets a bit that threads share, and tells whether it was set before.
fn setBit(bits: []u64, slot: u64) bool {
    const mask = @as(u64, 1) << @truncate(slot);
    const word = &bits[@intCast(slot / 64)];
    // A single-thread Wasm build cannot use 64-bit atomics.
    if (builtin.single_threaded) {
        const was = word.* & mask != 0;
        word.* |= mask;
        return was;
    }
    // Reading is cheaper than writing.
    if (@atomicLoad(u64, word, .monotonic) & mask != 0) return true;
    return @atomicRmw(u64, word, .Or, mask, .monotonic) & mask != 0;
}

/// Runs a pipeline to its end. The caller frees the workers.
pub fn execute(gpa: Allocator, arena: Allocator, p: *Pipeline, pool: *Pool, diag: *sql.Diagnostic) sql.Error![]Worker {
    const morsels = std.math.divCeil(usize, p.rows, morsel_size) catch unreachable;
    const workers = try arena.alloc(Worker, std.math.clamp(morsels, 1, pool.size()));
    for (workers) |*w| w.* = .{ .gpa = gpa, .arena = .init(gpa), .pipeline = p };
    errdefer free(workers);
    pool.parallel(Worker, workers, Worker.run);
    var used: usize = 0;
    for (workers) |*w| {
        if (w.err) |e| return e;
        if (w.prepared) used += 1;
        if (w.prepared and w.machine.failed) {
            const node = p.nodes[w.machine.failing];
            return switch (node.op) {
                inline .parse, .limit => |x| if (x.problem) |problem| diag.fail("{s}", .{problem}) else diag.fail("a value cannot be cast to {s}, or does not fit in it", .{@tagName(node.type.kind)}),
                .from_double => diag.fail("a value cannot be cast to {s}, or does not fit in it", .{@tagName(node.type.kind)}),
                else => diag.fail("a value does not fit in 64 bits", .{}),
            };
        }
    }
    // There is always one result, even without rows.
    if (used == 0) {
        used = 1;
        try workers[0].prepare();
        if (workers[0].grouper) |g| if (g.plan.layout.direct == null) try g.partition(workers[0].arena.allocator());
    }
    var k: usize = 0;
    for (workers) |*w| if (w.prepared) {
        if (&workers[k] != w) std.mem.swap(Worker, &workers[k], w);
        k += 1;
    };
    return workers[0..used];
}

pub fn free(workers: []Worker) void {
    for (workers) |*w| w.deinit();
}

/// Makes a join table of what the workers built. `probes` is about how many rows will look for a
/// match. Without keys it is just a list of rows.
pub fn joinTable(arena: Allocator, pool: *Pool, workers: []Worker, relations: []const u32, keys: usize, probes: usize) Allocator.Error!*JoinTable {
    const Part = struct {
        worker: *const Worker,
        offset: usize,
        t: *JoinTable,
        ids: []const []u32 = &.{},
        bits: []u64 = &.{},
        /// Where the next row of each rank goes. Before that, how many rows each rank has.
        cursors: []u32 = &.{},
        min: i64 = std.math.maxInt(i64),
        max: i64 = std.math.minInt(i64),
        unique: bool = true,

        const Part = @This();

        fn copy(p: *Part) void {
            for (p.ids, p.worker.built_ids) |to, from| @memcpy(to[p.offset..][0..from.items.len], from.items);
            for (p.t.keys, p.worker.built_keys) |to, from| @memcpy(to[p.offset..][0..from.items.len], from.items);
        }

        fn link(p: *Part) void {
            const t = p.t;
            for (p.offset..p.offset + p.worker.built_rows) |row| {
                var h: u64 = 0;
                for (t.keys) |k| h = mix(h, k[row]);
                t.next[row] = @atomicRmw(u32, &t.heads[@intCast(h & (t.heads.len - 1))], .Xchg, @intCast(row + 1), .monotonic);
            }
        }

        fn range(p: *Part) void {
            for (p.worker.built_keys[0].items) |k| {
                p.min = @min(p.min, k);
                p.max = @max(p.max, k);
            }
        }

        fn mark(p: *Part) void {
            var before = false;
            for (p.worker.built_keys[0].items) |k| before = setBit(p.bits, @bitCast(k -% p.t.min)) or before;
            p.unique = !before;
        }

        fn count(p: *Part) void {
            for (p.worker.built_keys[0].items) |k|
                _ = @atomicRmw(u32, &p.cursors[JoinTable.rank(p.bits, p.t.ranks, @bitCast(k -% p.t.min))], .Add, 1, .monotonic);
        }

        fn place(p: *Part) void {
            for (p.worker.built_keys[0].items, 0..) |k, row| {
                var at = JoinTable.rank(p.bits, p.t.ranks, @bitCast(k -% p.t.min));
                if (p.cursors.len > 0) at = @atomicRmw(u32, &p.cursors[at], .Add, 1, .monotonic);
                for (p.ids, p.worker.built_ids) |to, from| to[at] = from.items[row];
            }
        }
    };
    const t = try arena.create(JoinTable);
    t.* = .{ .relations = relations };
    for (workers) |*w| t.rows += w.built_rows;
    if (t.rows >= absent) return error.OutOfMemory;
    if (t.rows == 0) return t;
    const ids = try arena.alloc([]u32, relations.len);
    for (ids) |*x| x.* = try arena.alloc(u32, t.rows);
    t.ids = ids;
    const parts = try arena.alloc(Part, workers.len);
    var offset: usize = 0;
    for (parts, workers) |*part, *w| {
        part.* = .{ .worker = w, .offset = offset, .t = t, .ids = ids };
        offset += w.built_rows;
    }
    if (keys == 1) {
        pool.parallel(Part, parts, Part.range);
        var min = parts[0].min;
        var max = parts[0].max;
        for (parts[1..]) |p| {
            min = @min(min, p.min);
            max = @max(max, p.max);
        }
        const range = @as(u128, @intCast(@as(i128, max) - min)) + 1;
        if (range <= maxRange(t.rows, probes)) {
            const bits = try arena.alloc(u64, table.bitWords(@intCast(range)));
            @memset(bits, 0);
            t.min = min;
            t.bits = bits;
            for (parts) |*p| p.bits = bits;
            pool.parallel(Part, parts, Part.mark);
            for (parts) |p| t.unique = t.unique and p.unique;
            const ranks = try arena.alloc(u32, bits.len);
            var distinct: u32 = 0;
            for (ranks, bits) |*r, word| {
                r.* = distinct;
                distinct += @popCount(word);
            }
            t.ranks = ranks;
            if (!t.unique) {
                const starts = try arena.alloc(u32, distinct + 1);
                const cursors = try arena.alloc(u32, distinct);
                @memset(cursors, 0);
                for (parts) |*p| p.cursors = cursors;
                pool.parallel(Part, parts, Part.count);
                var start: u32 = 0;
                for (cursors, starts[0..distinct]) |*c, *to| {
                    to.* = start;
                    start += c.*;
                    c.* = to.*;
                }
                starts[distinct] = start;
                t.starts = starts;
            }
            pool.parallel(Part, parts, Part.place);
            return t;
        }
    }
    const stored = try arena.alloc([]i64, keys);
    for (stored) |*x| x.* = try arena.alloc(i64, t.rows);
    t.keys = stored;
    pool.parallel(Part, parts, Part.copy);
    if (probes == 0) return t; // only a list
    t.unique = false;
    t.heads = try arena.alloc(u32, std.math.ceilPowerOfTwoAssert(usize, t.rows * 2));
    @memset(t.heads, 0);
    t.next = try arena.alloc(u32, t.rows);
    pool.parallel(Part, parts, Part.link);
    return t;
}

/// How wide the range of the keys may be for a bitmap. It takes a bit for each possible key.
pub fn maxRange(rows: usize, probes: usize) usize {
    return @max(1 << 20, rows *| 64, probes *| 4);
}

pub const ColumnInfo = struct { name: []const u8, type: table.Type, strings: ?*const table.Strings = null };

/// Puts the chunks together as a table. They must be in order.
pub fn tableOf(arena: Allocator, chunks: []const Chunk, infos: []const ColumnInfo, pool: *Pool) Allocator.Error!*table.Table {
    const Job = struct {
        chunks: []const Chunk,
        offsets: []const usize,
        columns: []table.Column,
        next: *std.atomic.Value(usize),
        ranges: [][2]i64,

        fn measure(j: *@This()) void {
            while (true) {
                const i = j.next.fetchAdd(1, .monotonic);
                if (i >= j.chunks.len) return;
                for (j.chunks[i].columns, j.ranges) |values, *range| for (values) |v| {
                    range[0] = @min(range[0], v);
                    range[1] = @max(range[1], v);
                };
            }
        }

        fn copy(j: *@This()) void {
            while (true) {
                const i = j.next.fetchAdd(1, .monotonic);
                if (i >= j.chunks.len) return;
                for (j.chunks[i].columns, j.columns) |values, c| {
                    c.values.copyFrom(j.offsets[i], .{ .w64 = @constCast(values) });
                }
            }
        }
    };
    const offsets = try arena.alloc(usize, chunks.len);
    var rows: usize = 0;
    for (offsets, chunks) |*o, c| {
        o.* = rows;
        rows += c.n;
    }
    if (rows >= absent) return error.OutOfMemory;
    const columns = try arena.alloc(table.Column, infos.len);
    for (columns, infos, 0..) |*c, info, k| {
        c.* = .{ .name = info.name, .type = info.type, .strings = info.strings };
        const nullable = for (chunks) |chunk| {
            if (chunk.valid[k] != null) break true;
        } else false;
        if (!nullable or rows == 0) continue;
        const bits = try arena.alloc(u64, table.bitWords(rows));
        @memset(bits, std.math.maxInt(u64));
        var any = false;
        for (chunks, offsets) |chunk, offset| if (chunk.valid[k]) |valid| for (valid[0..table.bitWords(chunk.n)], 0..) |word, w| {
            var missing = ~word;
            if (chunk.n - w * 64 < 64) missing &= (@as(u64, 1) << @intCast(chunk.n - w * 64)) - 1;
            while (missing != 0) : (missing &= missing - 1) {
                table.clearBit(bits, offset + w * 64 + @ctz(missing));
                any = true;
            }
        };
        if (any) c.valid = bits;
    }
    const result = try arena.create(table.Table);
    result.* = .{ .name = "", .columns = columns, .rows = rows };
    if (rows == 0) return result;

    const jobs = try arena.alloc(Job, std.math.clamp(rows / 32768, 1, pool.size()));
    var next: std.atomic.Value(usize) = .init(0);
    for (jobs) |*j| {
        j.* = .{ .chunks = chunks, .offsets = offsets, .columns = columns, .next = &next, .ranges = try arena.alloc([2]i64, infos.len) };
        @memset(j.ranges, .{ std.math.maxInt(i64), std.math.minInt(i64) });
    }
    pool.parallel(Job, jobs, Job.measure);
    for (columns, 0..) |*c, k| {
        c.min = std.math.maxInt(i64);
        c.max = std.math.minInt(i64);
        for (jobs) |j| {
            c.min = @min(c.min, j.ranges[k][0]);
            c.max = @max(c.max, j.ranges[k][1]);
        }
        c.values = try .alloc(arena, rows, c.min, c.max);
    }
    next.store(0, .monotonic);
    pool.parallel(Job, jobs, Job.copy);
    return result;
}

// ---------------------------------------------------------------------------------------------
// Groups

/// What some words of a group hold.
pub const State = struct {
    /// `spread` is the number of values, their average, and the sum of the squares of how far they
    /// are from it.
    kind: enum { count, sum64, sum128, sum_double, min, max, min_double, max_double, min_text, max_text, spread },
    arg: NodeIndex,
    /// For the least and greatest text. The state is the code of a string, or -1.
    strings: ?*const table.Strings = null,
    /// Position in the row of a group.
    at: usize = 0,

    fn words(s: State) usize {
        return switch (s.kind) {
            .sum128 => 2,
            .spread => 3,
            else => 1,
        };
    }
};

pub const Key = struct {
    node: NodeIndex,
    /// The range of the values, and the number of different codes. NULL is the last code.
    min: i64,
    codes: u64 = 0,
    nullable: bool,
    factor: u64 = 0,
};

/// Groups are rows of 64-bit words: hash, keys, bits for keys that are NULL, count, states.
/// Without a hash table, the hash is left out. The bits exist only if some key can be NULL.
pub const Layout = struct {
    /// Position of the first key.
    keys: usize = 0,
    nulls: ?usize = null,
    count: usize = 0,
    stride: usize = 0,
    /// With few possible keys, the position of a group follows from its keys, and there is no
    /// hash table. How many groups are possible.
    direct: ?usize = null,
    /// The rows are in pages that exist once a key needs them. For many possible keys in data
    /// that is roughly sorted, so that each thread needs few pages.
    paged: bool = false,
    /// All keys are in one word, as if they were addressed directly.
    packed_: bool = false,
    /// Nothing but that word counts.
    only_keys: bool = false,

    fn keyWords(l: *const Layout, keys: usize) usize {
        return if (l.packed_) 1 else keys;
    }
};

pub const max_keys = 64;
const max_direct_words = 1 << 21; // 16 MB for each thread
const page_rows = 4096;
const partition_count = 128;
/// From this many groups on, a worker checks whether its hash table is worth the effort.
const spill_check = 1 << 15;
/// The same if there are only keys, for which merging costs less.
const spill_check_keys = 1 << 12;
/// No packed key has this value.
const no_key = std.math.maxInt(u64);

pub const GroupPlan = struct {
    keys: []Key,
    states: []State,
    layout: Layout = .{},
    /// Set if only the different keys are wanted, in any order.
    only_keys: bool = false,

    /// Chooses how to find groups. `clustered` tells whether close rows have close first keys.
    pub fn arrange(g: *GroupPlan, nodes: []const Node, rows: usize, clustered: bool) void {
        var layout: Layout = .{};
        var range: u64 = 1;
        var nullable = false;
        var k = g.keys.len;
        while (k > 0) {
            k -= 1;
            const key = &g.keys[k];
            const node = nodes[key.node];
            key.codes = (@as(u64, @bitCast(node.max -% node.min)) +| 1) +| @intFromBool(node.nullable);
            key.factor = range;
            range *|= key.codes;
            nullable = nullable or node.nullable;
        }
        var states: usize = 1;
        for (g.states) |state| states += state.words();
        layout.stride = states + g.keys.len + @intFromBool(nullable);
        if (range <= std.math.maxInt(u32)) {
            if (range > 1 << 14 and range <= rows *| 2 and clustered) {
                layout.direct = @intCast(range);
                layout.paged = true;
            } else if (range <= 4096 or (range * layout.stride <= max_direct_words and range <= rows / 4)) {
                layout.direct = @intCast(range);
            }
        }
        if (layout.direct == null) {
            layout.keys = 1;
            layout.only_keys = g.only_keys and range < no_key;
            layout.packed_ = range < no_key and (g.keys.len + @intFromBool(nullable) > 1 or layout.only_keys);
            layout.stride = 1 + states + layout.keyWords(g.keys.len) + @intFromBool(nullable and !layout.packed_);
        }
        layout.count = layout.keys + layout.keyWords(g.keys.len);
        if (nullable and !layout.packed_) {
            layout.nulls = layout.count;
            layout.count += 1;
        }
        var at = layout.count + 1;
        for (g.states) |*state| {
            state.at = at;
            at += state.words();
        }
        g.layout = layout;
    }
};

fn sum128(row: [*]u64, at: usize) *align(8) i128 {
    return @ptrCast(row + at);
}

fn signed(word: *u64) *i64 {
    return @ptrCast(word);
}

fn double(word: *u64) *f64 {
    return @ptrCast(word);
}

/// Adds a value, by the method of Welford.
inline fn stepSpread(words: [*]u64, v: f64) void {
    const s: *[3]f64 = @ptrCast(words);
    s[0] += 1;
    const before = v - s[1];
    s[1] += before / s[0];
    s[2] += before * (v - s[1]);
}

fn combineSpread(to: [*]u64, from: [*]u64) void {
    const a: *[3]f64 = @ptrCast(to);
    const b: *[3]f64 = @ptrCast(from);
    if (b[0] == 0) return;
    const count = a[0] + b[0];
    const distance = b[1] - a[1];
    a[2] += b[2] + distance * distance * a[0] / count * b[0];
    a[1] += distance / count * b[0];
    a[0] = count;
}

fn stepText(comptime greatest: bool, strings: *const table.Strings, word: *u64, v: i64) void {
    const best = signed(word);
    if (best.* >= 0) {
        const order = std.mem.order(u8, strings.items[@intCast(v)], strings.items[@intCast(best.*)]);
        if (order != if (greatest) std.math.Order.gt else std.math.Order.lt) return;
    }
    best.* = v;
}

fn partitionOf(hash: u64) usize {
    return @intCast(hash >> 57);
}

/// The groups of one thread.
const Groups = struct {
    gpa: Allocator,
    plan: *const GroupPlan,
    rows: std.ArrayList(u64) = .empty,
    count: usize = 0,
    /// The upper half of the hash, and the position of the group plus one. 0 is free.
    slots: []u64 = &.{},
    /// Only if the layout is paged. The pages belong to the arena of a worker.
    pages: []?[*]u64 = &.{},

    fn deinit(g: *Groups) void {
        g.gpa.free(g.pages);
        g.rows.deinit(g.gpa);
        g.gpa.free(g.slots);
    }

    fn init(gpa: Allocator, plan: *const GroupPlan, expected: usize) Allocator.Error!Groups {
        var g: Groups = .{ .gpa = gpa, .plan = plan };
        errdefer g.deinit();
        if (plan.layout.paged) {
            g.count = plan.layout.direct.?;
            g.pages = try gpa.alloc(?[*]u64, std.math.divCeil(usize, g.count, page_rows) catch unreachable);
            @memset(g.pages, null);
        } else if (plan.layout.direct) |range| {
            g.count = range;
            const words = try g.rows.addManyAsSlice(gpa, range * plan.layout.stride);
            @memset(words, 0);
            if (g.hasLimits()) for (0..range) |i| g.initStates(g.row(i));
        } else {
            g.slots = try gpa.alloc(u64, std.math.ceilPowerOfTwoAssert(usize, @max(expected * 2, 1024)));
            @memset(g.slots, 0);
        }
        return g;
    }

    /// Whether zero is not the right start for some state.
    fn hasLimits(g: *const Groups) bool {
        for (g.plan.states) |state| switch (state.kind) {
            .min, .max, .min_double, .max_double, .min_text, .max_text => return true,
            else => {},
        };
        return false;
    }

    fn page(g: *Groups, arena: Allocator, index: usize) Allocator.Error![*]u64 {
        if (g.pages[index]) |p| return p;
        const stride = g.plan.layout.stride;
        const words = try arena.alloc(u64, page_rows * stride);
        @memset(words, 0);
        if (g.hasLimits()) for (0..page_rows) |i| g.initStates(words.ptr + i * stride);
        g.pages[index] = words.ptr;
        return words.ptr;
    }

    fn initStates(g: *const Groups, to: [*]u64) void {
        for (g.plan.states) |state| switch (state.kind) {
            .count, .sum64, .sum_double => to[state.at] = 0,
            .sum128 => sum128(to, state.at).* = 0,
            .spread => @memset(to[state.at..][0..3], 0),
            .min => signed(&to[state.at]).* = std.math.maxInt(i64),
            .max => signed(&to[state.at]).* = std.math.minInt(i64),
            .min_double => double(&to[state.at]).* = std.math.inf(f64),
            .max_double => double(&to[state.at]).* = -std.math.inf(f64),
            .min_text, .max_text => signed(&to[state.at]).* = -1,
        };
    }

    inline fn row(g: *const Groups, index: usize) [*]u64 {
        return g.rows.items.ptr + index * g.plan.layout.stride;
    }

    /// `key` holds the keys, and the bits of the NULLs if the layout has them.
    fn find(g: *Groups, h: u64, key: []const i64) Allocator.Error!u32 {
        const mask = g.slots.len - 1;
        const tag = h >> 32;
        var slot: usize = @intCast(h & mask);
        while (g.slots[slot] != 0) : (slot = (slot + 1) & mask) {
            const entry = g.slots[slot];
            if (entry >> 32 != tag) continue;
            const index: u32 = @truncate(entry - 1);
            const words = g.row(index);
            for (key, words[1..][0..key.len]) |k, word| {
                if (@as(u64, @bitCast(k)) != word) break;
            } else return index;
        }
        if (g.count >= std.math.maxInt(u32) - 1) return error.OutOfMemory;
        const index: u32 = @intCast(g.count);
        const layout = g.plan.layout;
        const words = try g.rows.addManyAsSlice(g.gpa, layout.stride);
        g.count += 1;
        words[0] = h;
        for (key, words[1..][0..key.len]) |k, *word| word.* = @bitCast(k);
        words[layout.count] = 0;
        g.initStates(words.ptr);
        g.slots[slot] = tag << 32 | (index + 1);
        if (g.count * 2 > g.slots.len) try g.grow();
        return index;
    }

    fn grow(g: *Groups) Allocator.Error!void {
        const slots = try g.gpa.alloc(u64, g.slots.len * 4);
        @memset(slots, 0);
        const mask = slots.len - 1;
        for (0..g.count) |i| {
            if (i + 16 < g.count) @prefetch(&slots[@intCast(g.row(i + 16)[0] & mask)], .{ .rw = .write });
            const h = g.row(i)[0];
            var slot: usize = @intCast(h & mask);
            while (slots[slot] != 0) slot = (slot + 1) & mask;
            slots[slot] = h >> 32 << 32 | (i + 1);
        }
        g.gpa.free(g.slots);
        g.slots = slots;
    }

    fn combine(g: *const Groups, to: [*]u64, from: [*]u64) void {
        const count = g.plan.layout.count;
        to[count] += from[count];
        for (g.plan.states) |state| {
            const a = &to[state.at];
            const b = &from[state.at];
            switch (state.kind) {
                .count, .sum64 => a.* +%= b.*,
                .sum128 => sum128(to, state.at).* += sum128(from, state.at).*,
                .sum_double => double(a).* += double(b).*,
                .spread => combineSpread(to + state.at, from + state.at),
                .min => signed(a).* = @min(signed(a).*, signed(b).*),
                .max => signed(a).* = @max(signed(a).*, signed(b).*),
                .min_double => double(a).* = @min(double(a).*, double(b).*),
                .max_double => double(a).* = @max(double(a).*, double(b).*),
                inline .min_text, .max_text => |kind| if (signed(b).* >= 0) stepText(kind == .max_text, state.strings.?, a, signed(b).*),
            }
        }
    }
};

/// Rows of one partition that a worker passes on without looking for their group.
const Spill = struct {
    blocks: std.ArrayList([*]u64) = .empty,
    /// Rows in the last block.
    used: usize = block_rows,

    const block_rows = 256;

    fn add(s: *Spill, arena: Allocator, stride: usize) Allocator.Error![*]u64 {
        if (s.used == block_rows) {
            try s.blocks.append(arena, (try arena.alloc(u64, block_rows * stride)).ptr);
            s.used = 0;
        }
        s.used += 1;
        return s.blocks.items[s.blocks.items.len - 1] + (s.used - 1) * stride;
    }

    fn count(s: *const Spill) usize {
        return s.blocks.items.len * block_rows + s.used - block_rows;
    }
};

/// The same for keys on their own.
const KeySpill = struct {
    blocks: std.ArrayList(*[block_keys]u64) = .empty,
    used: usize = block_keys,

    const block_keys = 512;

    inline fn add(s: *KeySpill, arena: Allocator, key: u64) Allocator.Error!void {
        if (s.used == block_keys) {
            try s.blocks.append(arena, try arena.create([block_keys]u64));
            s.used = 0;
        }
        s.blocks.items[s.blocks.items.len - 1][s.used] = key;
        s.used += 1;
    }

    fn count(s: *const KeySpill) usize {
        return s.blocks.items.len * block_keys + s.used - block_keys;
    }
};

const Grouper = struct {
    plan: *const GroupPlan,
    groups: Groups,
    /// The keys, and one more for the bits of the NULLs.
    key_registers: [][vector_size]i64,
    /// The groups by partition, and where each partition starts.
    order: []u32 = &.{},
    starts: [partition_count + 1]usize = @splat(0),
    spills: [partition_count]Spill = @splat(.{}),
    key_spills: [partition_count]KeySpill = @splat(.{}),
    /// Set when keys hardly repeat: rows then go to `spills`, and only the merger groups them.
    spilling: bool = false,
    rows_seen: usize = 0,

    fn partition(w: *Grouper, arena: Allocator) Allocator.Error!void {
        const g = &w.groups;
        w.order = try arena.alloc(u32, g.count);
        for (0..g.count) |i| w.starts[partitionOf(g.row(i)[0]) + 1] += 1;
        for (w.starts[1..], w.starts[0..partition_count]) |*start, before| start.* += before;
        var next = w.starts;
        for (0..g.count) |i| {
            const p = partitionOf(g.row(i)[0]);
            w.order[next[p]] = @intCast(i);
            next[p] += 1;
        }
    }

    fn add(w: *Grouper, arena: Allocator, m: *vector.Machine, b: *const Batch) Allocator.Error!void {
        const g = &w.groups;
        const plan = w.plan;
        const layout = plan.layout;
        const n = b.n;
        if (plan.keys.len == 0) return w.addAll(m, b);

        const stride = layout.stride;
        var ids: [vector_size]u32 = undefined;
        var rows: [vector_size][*]u64 = undefined;
        if (layout.direct != null) {
            @memset(ids[0..n], 0);
            for (plan.keys) |key| {
                const operand = m.eval(key.node, b);
                const factor: u32 = @intCast(key.factor);
                if (operand.constant) |c| {
                    const code: u32 = if (operand.valid == null) @intCast(c - key.min) else @intCast(key.codes - 1);
                    for (ids[0..n]) |*id| id.* += code * factor;
                } else if (operand.valid) |valid| {
                    for (ids[0..n], operand.values[0..n], 0..) |*id, v, i| {
                        const code: u32 = if (vector.bit(valid, i)) @intCast(v - key.min) else @intCast(key.codes - 1);
                        id.* += code * factor;
                    }
                } else for (ids[0..n], operand.values[0..n]) |*id, v| {
                    id.* += @as(u32, @intCast(v - key.min)) * factor;
                }
            }
        } else {
            const nulls = &w.key_registers[plan.keys.len];
            if (layout.nulls != null) @memset(nulls[0..n], 0);
            if (layout.packed_) w.pack(m, b) else for (plan.keys, w.key_registers[0..plan.keys.len], 0..) |key, *register, k| {
                const operand = m.eval(key.node, b);
                if (operand.constant) |c| @memset(register[0..n], c) else @memcpy(register[0..n], operand.values[0..n]);
                if (operand.valid) |valid| for (register[0..n], nulls[0..n], 0..) |*v, *bits, i| {
                    if (vector.bit(valid, i)) continue;
                    v.* = 0;
                    bits.* |= @as(i64, 1) << @intCast(k);
                };
            }
            const registers = w.key_registers[0 .. layout.keyWords(plan.keys.len) + @intFromBool(layout.nulls != null)];
            var hashes: [vector_size]u64 = undefined;
            hashKeys(registers, hashes[0..n]);
            if (!w.spilling) w.spilling = if (layout.only_keys) g.count >= spill_check_keys and w.rows_seen < g.count * 2 else g.count >= spill_check and w.rows_seen < g.count * 4;
            w.rows_seen += n;
            if (w.spilling and layout.only_keys) {
                var before: u64 = no_key;
                for (registers[0][0..n], hashes[0..n]) |k, h| {
                    const key: u64 = @bitCast(k);
                    if (key != before) try w.key_spills[partitionOf(h)].add(arena, key);
                    before = key;
                }
                return;
            }
            if (w.spilling) {
                for (rows[0..n], hashes[0..n], 0..) |*row, h, i| {
                    row.* = try w.spills[partitionOf(h)].add(arena, stride);
                    row.*[0] = h;
                    for (registers, 1..) |*register, k| row.*[k] = @bitCast(register[i]);
                    row.*[layout.count] = 0;
                    g.initStates(row.*);
                }
                return w.update(rows[0..n], m, b);
            }
            // Asks for the memory first, so that the misses of a vector overlap.
            const mask = g.slots.len - 1;
            if (g.slots.len > 1 << 14) {
                for (hashes[0..n]) |h| @prefetch(&g.slots[@intCast(h & mask)], .{});
                for (hashes[0..n]) |h| {
                    const entry = g.slots[@intCast(h & mask)];
                    if (entry != 0) @prefetch(g.row(@as(u32, @truncate(entry - 1))), .{ .rw = .write });
                }
            }
            var key: [max_keys + 1]i64 = undefined;
            for (ids[0..n], hashes[0..n], 0..) |*id, h, i| {
                // Sorted data repeats its keys.
                if (i > 0 and h == hashes[i - 1]) {
                    for (registers) |*register| {
                        if (register[i] != register[i - 1]) break;
                    } else {
                        id.* = ids[i - 1];
                        continue;
                    }
                }
                for (key[0..registers.len], registers) |*k, *register| k.* = register[i];
                id.* = try g.find(h, key[0..registers.len]);
            }
        }
        if (layout.paged) {
            for (ids[0..n], rows[0..n]) |id, *row| {
                const page = g.pages[id / page_rows] orelse try g.page(arena, id / page_rows);
                row.* = page + id % page_rows * stride;
            }
        } else {
            const first = g.rows.items.ptr;
            for (ids[0..n], rows[0..n]) |id, *row| row.* = first + id * stride;
        }
        w.update(rows[0..n], m, b);
    }

    /// Puts the codes of all keys into the first register.
    fn pack(w: *Grouper, m: *vector.Machine, b: *const Batch) void {
        const out = w.key_registers[0][0..b.n];
        @memset(out, 0);
        for (w.plan.keys) |key| {
            const operand = m.eval(key.node, b);
            const factor: i64 = @bitCast(key.factor);
            const null_code: i64 = @bitCast(key.codes -% 1);
            if (operand.constant) |c| {
                const code = if (operand.valid == null) c -% key.min else null_code;
                for (out) |*o| o.* +%= code *% factor;
            } else if (operand.valid) |valid| {
                for (out, operand.values[0..b.n], 0..) |*o, v, i|
                    o.* +%= (if (vector.bit(valid, i)) v -% key.min else null_code) *% factor;
            } else for (out, operand.values[0..b.n]) |*o, v| {
                o.* +%= (v -% key.min) *% factor;
            }
        }
    }

    /// Adds each row of the batch to its group.
    fn update(w: *Grouper, rows: []const [*]u64, m: *vector.Machine, b: *const Batch) void {
        for (rows) |row| row[w.plan.layout.count] += 1;
        for (w.plan.states) |*state| {
            const operand = m.eval(state.arg, b);
            switch (state.kind) {
                inline else => |kind| if (operand.valid) |valid| {
                    for (rows, 0..) |row, i| if (vector.bit(valid, i)) {
                        step(kind, row, state, operand.constant orelse operand.values[i]);
                    };
                } else if (operand.constant) |c| {
                    for (rows) |row| step(kind, row, state, c);
                } else for (rows, operand.values[0..rows.len]) |row, v| step(kind, row, state, v),
            }
        }
    }

    inline fn step(comptime kind: @FieldType(State, "kind"), row: [*]u64, state: *const State, v: i64) void {
        const at = state.at;
        const word = &row[at];
        switch (kind) {
            .count => word.* += 1,
            .sum64 => signed(word).* +%= v,
            .sum128 => sum128(row, at).* += v,
            .sum_double => double(word).* += vector.asDouble(v),
            .spread => stepSpread(row + at, vector.asDouble(v)),
            .min => signed(word).* = @min(signed(word).*, v),
            .max => signed(word).* = @max(signed(word).*, v),
            .min_double => double(word).* = @min(double(word).*, vector.asDouble(v)),
            .max_double => double(word).* = @max(double(word).*, vector.asDouble(v)),
            .min_text, .max_text => stepText(kind == .max_text, state.strings.?, word, v),
        }
    }

    /// Without keys there is one group.
    fn addAll(w: *Grouper, m: *vector.Machine, b: *const Batch) void {
        const row = w.groups.row(0);
        row[w.plan.layout.count] += b.n;
        for (w.plan.states) |*state| {
            const node = m.nodes[state.arg];
            if (state.kind == .sum64 and node.op == .column and !node.nullable and node.op.column.relation == 0) if (b.dense) |base| {
                switch (m.relations[0].columns[node.op.column.index].values) {
                    inline else => |items| signed(&row[state.at]).* +%= sumColumn(items[base..][0..b.n]),
                }
                continue;
            };
            const operand = m.eval(state.arg, b);
            switch (state.kind) {
                inline else => |kind| if (operand.valid) |valid| {
                    for (0..b.n) |i| if (vector.bit(valid, i)) step(kind, row, state, operand.constant orelse operand.values[i]);
                } else if (operand.constant) |c| {
                    for (0..b.n) |_| step(kind, row, state, c);
                } else if (kind == .sum64) {
                    var sum: i64 = 0;
                    for (operand.values[0..b.n]) |v| sum +%= v;
                    signed(&row[state.at]).* +%= sum;
                } else for (operand.values[0..b.n]) |v| step(kind, row, state, v),
            }
        }
    }

    fn sumColumn(items: anytype) i64 {
        const T = std.meta.Elem(@TypeOf(items));
        // Up to 16 bits, a whole vector of rows cannot overflow 32 bits.
        const Sum = if (@bitSizeOf(T) <= 16) i32 else i64;
        var sum: Sum = 0;
        for (items) |v| sum +%= v;
        return sum;
    }
};

pub const Cell = union(enum) { null, integer: i128, double: f64 };

pub const Aggregate = struct {
    func: sql.AggregateFn,
    state: usize = 0,
    /// The state that counts the values that are not NULL, if some may be.
    count: ?usize = null,
    /// The answer, if it needs no scan.
    known: ?i64 = null,
    /// Digits after the point of what is summed.
    scale: u8 = 0,
    /// A sum above 64 bits needs two columns: what is above the lowest 63 bits, and those.
    part: enum { all, high, low } = .all,
};

pub const GroupColumn = struct {
    info: ColumnInfo,
    source: union(enum) { key: usize, aggregate: Aggregate },
};

pub const OrderKey = struct { column: usize, descending: bool, nulls_first: bool };

fn compareCells(a: Cell, b: Cell, info: ColumnInfo, key: OrderKey) std.math.Order {
    if (a == .null or b == .null) {
        if (a == .null and b == .null) return .eq;
        return if ((a == .null) == key.nulls_first) .lt else .gt;
    }
    const order = if (a == .double)
        compareDoubles(a.double, b.double)
    else if (info.strings) |s|
        std.mem.order(u8, s.items[@intCast(a.integer)], s.items[@intCast(b.integer)])
    else
        std.math.order(a.integer, b.integer);
    return if (key.descending) order.invert() else order;
}

/// NaN is the largest, and equals itself.
fn compareDoubles(a: f64, b: f64) std.math.Order {
    if (std.math.isNan(a)) return if (std.math.isNan(b)) .eq else .gt;
    if (std.math.isNan(b)) return .lt;
    return std.math.order(a, b);
}

/// Something that a group must fulfil: an aggregate compared with a number.
pub const Having = struct {
    column: usize,
    op: vector.CompareOp,
    value: i64,
    scale: u8,
};

/// Turns the rows of groups into cells.
const Output = struct {
    plan: *const GroupPlan,
    columns: []const GroupColumn,
    order: []const OrderKey,
    having: []const Having = &.{},

    fn wanted(o: *const Output, row: [*]const u64) bool {
        for (o.having) |h| {
            const v = switch (o.cell(row, h.column)) {
                .integer => |v| v,
                else => return false,
            };
            // Both sides get the same number of decimals. Sums stay far below the limits of 128 bits.
            const scale = o.columns[h.column].info.type.scale;
            const left = v *| table.pow10(h.scale -| scale);
            const right = @as(i128, h.value) * table.pow10(scale -| h.scale);
            if (!switch (h.op) {
                .eq => left == right,
                .ne => left != right,
                .lt => left < right,
                .le => left <= right,
                .gt => left > right,
                .ge => left >= right,
            }) return false;
        }
        return true;
    }

    /// Copies one column of some rows, and notes in `valid` which are NULL. Returns false for the
    /// few kinds of columns that only `cell` knows.
    fn copyColumn(o: *const Output, rows: []const [*]const u64, column: usize, out: []i64, valid: *Mask, overflow: *bool) bool {
        const layout = o.plan.layout;
        const a = switch (o.columns[column].source) {
            .key => |k| {
                if (layout.packed_) {
                    const key = o.plan.keys[k];
                    const null_code = if (key.nullable) key.codes - 1 else std.math.maxInt(u64);
                    copyWith(rows, out, valid, struct {
                        at: usize,
                        key: Key,
                        null_code: u64,
                        inline fn of(c: @This(), row: [*]const u64) ?i64 {
                            const code = row[c.at] / c.key.factor % c.key.codes;
                            return if (code == c.null_code) null else c.key.min +% @as(i64, @bitCast(code));
                        }
                    }{ .at = layout.keys, .key = key, .null_code = null_code });
                } else if (layout.nulls) |nulls| {
                    copyWith(rows, out, valid, struct {
                        at: usize,
                        nulls: usize,
                        k: u6,
                        inline fn of(c: @This(), row: [*]const u64) ?i64 {
                            return if (row[c.nulls] >> c.k & 1 != 0) null else @bitCast(row[c.at]);
                        }
                    }{ .at = layout.keys + k, .nulls = nulls, .k = @intCast(k) });
                } else for (out, rows) |*v, row| {
                    v.* = @bitCast(row[layout.keys + k]);
                }
                return true;
            },
            .aggregate => |a| a,
        };
        if (a.known != null or (o.plan.keys.len == 0 and a.func != .count)) return false;
        const count = if (a.count) |state| o.plan.states[state].at else layout.count;
        if (a.func == .count) {
            for (out, rows) |*v, row| v.* = @bitCast(row[count]);
            return true;
        }
        const state = o.plan.states[a.state];
        switch (state.kind) {
            .spread => return false,
            .sum64, .sum128, .sum_double => |kind| if (a.func == .avg) {
                const unit: f64 = @floatFromInt(table.pow10(a.scale));
                switch (kind) {
                    inline .sum64, .sum128, .sum_double => |same| copyWith(rows, out, valid, struct {
                        at: usize,
                        count: usize,
                        unit: f64,
                        inline fn of(c: @This(), row: [*]const u64) ?i64 {
                            if (row[c.count] == 0) return null;
                            const sum: f64 = switch (same) {
                                .sum64 => @floatFromInt(@as(i64, @bitCast(row[c.at]))),
                                .sum128 => @floatFromInt(sum128(@constCast(row), c.at).*),
                                else => @bitCast(row[c.at]),
                            };
                            const n: f64 = @floatFromInt(row[c.count]);
                            return @bitCast(sum / (if (same == .sum_double) n else c.unit * n) + 0.0);
                        }
                    }{ .at = state.at, .count = count, .unit = unit }),
                    else => unreachable,
                }
                return true;
            },
            else => {},
        }
        switch (state.kind) {
            .sum128 => copyWith(rows, out, valid, struct {
                at: usize,
                count: usize,
                part: @FieldType(Aggregate, "part"),
                overflow: *bool,
                inline fn of(c: @This(), row: [*]const u64) ?i64 {
                    if (row[c.count] == 0) return null;
                    if (c.part != .all) return halfOf(sum128(@constCast(row), c.at).*, c.part);
                    return std.math.cast(i64, sum128(@constCast(row), c.at).*) orelse {
                        c.overflow.* = true;
                        return 0;
                    };
                }
            }{ .at = state.at, .count = count, .part = a.part, .overflow = overflow }),
            .sum_double, .min_double, .max_double => copyWith(rows, out, valid, struct {
                at: usize,
                count: usize,
                inline fn of(c: @This(), row: [*]const u64) ?i64 {
                    return if (row[c.count] == 0) null else @bitCast(@as(f64, @bitCast(row[c.at])) + 0.0);
                }
            }{ .at = state.at, .count = count }),
            else => copyWith(rows, out, valid, struct {
                at: usize,
                count: usize,
                inline fn of(c: @This(), row: [*]const u64) ?i64 {
                    return if (row[c.count] == 0) null else @bitCast(row[c.at]);
                }
            }{ .at = state.at, .count = count }),
        }
        return true;
    }

    fn halfOf(sum: i128, part: @FieldType(Aggregate, "part")) i64 {
        return if (part == .high) @intCast(sum >> 63) else @intCast(sum & std.math.maxInt(i64));
    }

    /// NULLs take the place of a value of the column, so that they do not widen it.
    inline fn copyWith(rows: []const [*]const u64, out: []i64, valid: *Mask, what: anytype) void {
        var other: i64 = 0;
        for (out, rows, 0..) |*v, row, i| {
            if (what.of(row)) |x| other = x else valid[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
            v.* = other;
        }
    }

    /// Which half of a sum a column is, if it is one.
    fn partOf(o: *const Output, column: usize) ?@FieldType(Aggregate, "part") {
        const source = o.columns[column].source;
        return if (source == .aggregate and source.aggregate.part != .all) source.aggregate.part else null;
    }

    fn cell(o: *const Output, row: [*]const u64, column: usize) Cell {
        const c = o.columns[column];
        const layout = o.plan.layout;
        const a = switch (c.source) {
            .key => |k| {
                if (layout.packed_) {
                    const key = o.plan.keys[k];
                    const code = row[layout.keys] / key.factor % key.codes;
                    if (key.nullable and code == key.codes - 1) return .null;
                    return .{ .integer = key.min +% @as(i64, @bitCast(code)) };
                }
                if (layout.nulls) |at| if (row[at] >> @intCast(k) & 1 != 0) return .null;
                const word: i64 = @bitCast(row[layout.keys + k]);
                return if (c.info.type.kind == .double) .{ .double = vector.asDouble(word) } else .{ .integer = word };
            },
            .aggregate => |a| a,
        };
        if (a.known) |v| return .{ .integer = v };
        const count = if (a.count) |state| row[o.plan.states[state].at] else row[layout.count];
        if (a.func == .count) return .{ .integer = count };
        if (count == 0) return .null;
        const state = o.plan.states[a.state];
        if (state.kind == .spread) {
            const words: *const [3]f64 = @ptrCast(row + state.at);
            const sample = a.func == .stddev_samp or a.func == .var_samp;
            const n = words[0] - @as(f64, if (sample) 1 else 0);
            if (n < 1) return .null;
            const variance = words[2] / n;
            return .{ .double = if (a.func == .stddev_samp or a.func == .stddev_pop) @sqrt(variance) else variance };
        }
        const value: Cell = switch (state.kind) {
            .sum128 => .{ .integer = sum128(@constCast(row), state.at).* },
            .sum_double, .min_double, .max_double => .{ .double = @bitCast(row[state.at]) },
            else => .{ .integer = @as(i64, @bitCast(row[state.at])) },
        };
        if (a.func != .avg) return value;
        const n: f64 = @floatFromInt(count);
        return .{
            .double = switch (value) {
                // One division, so that the average of equal numbers is that number.
                .integer => |v| @as(f64, @floatFromInt(v)) / (@as(f64, @floatFromInt(table.pow10(a.scale))) * n),
                .double => |v| v / n,
                .null => unreachable,
            },
        };
    }

    fn before(o: *const Output, a: [*]const u64, b: [*]const u64) bool {
        for (o.order) |key| {
            const order = compareCells(o.cell(a, key.column), o.cell(b, key.column), o.columns[key.column].info, key);
            if (order != .eq) return order == .lt;
        }
        return false;
    }
};

/// Collects items and keeps the first `limit` of them in the order that `context.before` gives.
fn Best(comptime T: type, comptime Context: type) type {
    return struct {
        gpa: Allocator,
        context: *const Context,
        ordered: bool,
        limit: usize,
        items: std.ArrayList(T) = .empty,
        /// Items that do not come before this one are not needed.
        bound: ?T = null,

        fn add(b: *@This(), item: T) Allocator.Error!void {
            if (b.bound) |bound| if (!b.context.before(item, bound)) return;
            if (!b.ordered and b.items.items.len >= b.limit) return;
            try b.items.append(b.gpa, item);
            if (b.ordered and b.items.items.len >= @max(b.limit *| 2, 1024)) b.cut();
        }

        fn cut(b: *@This()) void {
            if (b.ordered) std.mem.sortUnstable(T, b.items.items, b.context, Context.before);
            if (b.items.items.len < b.limit) return;
            b.items.shrinkRetainingCapacity(b.limit);
            if (b.limit > 0) b.bound = b.items.items[b.limit - 1];
        }
    };
}

/// Threads merge the groups of all workers, one partition at a time, and keep the best rows.
const Merger = struct {
    shared: *Shared,
    best: Best([*]const u64, Output),
    /// A hash table for one partition at a time: 16 bits of the hash, and the address of the row
    /// that collects its group. 0 is free. Rows stay where the workers put them.
    slots: []u64 = &.{},
    err: ?Allocator.Error = null,
    chunks: std.ArrayList(Chunk) = .empty,
    arena: std.heap.ArenaAllocator,
    overflow: bool = false,
    /// The different keys of a partition, if there is nothing else.
    keys: std.ArrayList(u64) = .empty,
    /// Rows that were written already, in case that has to be done again.
    written: std.ArrayList([*]const u64) = .empty,

    const Shared = struct {
        gpa: Allocator,
        plan: *const GroupPlan,
        workers: []Worker,
        output: *const Output,
        /// Whether a sum can turn out to be too large for 64 bits.
        keeps: bool,
        next: std.atomic.Value(usize) = .init(0),
    };

    fn run(m: *Merger) void {
        m.work() catch |e| {
            m.err = e;
        };
    }

    fn work(m: *Merger) Allocator.Error!void {
        while (true) {
            const p = m.shared.next.fetchAdd(1, .monotonic);
            if (p >= partition_count) return;
            if (m.shared.plan.layout.only_keys) {
                try m.partitionKeys(p);
                try m.writeOnlyKeys();
                continue;
            }
            try m.partition(p);
            // While the rows are still in the cache.
            if (m.best.ordered or m.best.limit != std.math.maxInt(usize)) continue;
            try m.writeChunks();
            if (m.shared.keeps) try m.written.appendSlice(m.shared.gpa, m.best.items.items);
            m.best.items.clearRetainingCapacity();
        }
    }

    fn makeSlots(m: *Merger, expected: usize) Allocator.Error![]u64 {
        const gpa = m.shared.gpa;
        const size = std.math.ceilPowerOfTwoAssert(usize, expected * 2);
        if (m.slots.len < size) {
            gpa.free(m.slots);
            m.slots = &.{};
            m.slots = try gpa.alloc(u64, size);
        }
        return m.slots[0..size];
    }

    fn partitionKeys(m: *Merger, p: usize) Allocator.Error!void {
        const s = m.shared;
        m.keys.clearRetainingCapacity();
        var expected: usize = 0;
        for (s.workers) |*worker| {
            const w = worker.grouper.?;
            expected += w.starts[p + 1] - w.starts[p] + w.key_spills[p].count();
        }
        if (expected == 0) return;
        try m.keys.ensureTotalCapacity(s.gpa, expected);
        const slots = try m.makeSlots(expected);
        @memset(slots, no_key);
        for (s.workers) |*worker| {
            const w = worker.grouper.?;
            for (w.order[w.starts[p]..w.starts[p + 1]]) |i| m.insert(slots, w.groups.row(i)[s.plan.layout.keys]);
            const spill = &w.key_spills[p];
            for (spill.blocks.items, 1..) |block, number| {
                const used = if (number == spill.blocks.items.len) spill.used else KeySpill.block_keys;
                for (block[0..used]) |key| m.insert(slots, key);
            }
        }
    }

    inline fn insert(m: *Merger, slots: []u64, key: u64) void {
        const mask = slots.len - 1;
        var slot: usize = @intCast(mix(0, @bitCast(key)) & mask);
        while (slots[slot] != key) : (slot = (slot + 1) & mask) {
            if (slots[slot] != no_key) continue;
            slots[slot] = key;
            m.keys.appendAssumeCapacity(key);
            return;
        }
    }

    /// Takes the keys apart. What is left for the last one is its code.
    fn writeOnlyKeys(m: *Merger) Allocator.Error!void {
        const arena = m.arena.allocator();
        const output = m.shared.output;
        const keys = m.shared.plan.keys;
        var start: usize = 0;
        while (start < m.keys.items.len) : (start += vector_size) {
            const rest = m.keys.items[start..@min(start + vector_size, m.keys.items.len)];
            const all = try arena.alloc([vector_size]i64, keys.len);
            const masks = try arena.alloc(?*const Mask, keys.len);
            for (keys, all, masks, 1..) |key, *to, *mask, number| {
                const out = to[0..rest.len];
                // Others can have that factor too, if those after them have only one value.
                if (number == keys.len) @memcpy(out, @as([]const i64, @ptrCast(rest))) else for (out, rest) |*o, *r| {
                    const code = r.* / key.factor;
                    r.* -= code * key.factor;
                    o.* = @bitCast(code);
                }
                mask.* = null;
                if (key.nullable) {
                    const valid = try arena.create(Mask);
                    valid.* = @splat(std.math.maxInt(u64));
                    for (out, 0..) |*o, i| if (@as(u64, @bitCast(o.*)) == key.codes - 1) {
                        valid[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
                        o.* = 0; // the smallest value
                    };
                    mask.* = valid;
                }
                for (out) |*o| o.* +%= key.min;
            }
            const columns = try arena.alloc([]const i64, output.columns.len);
            const valids = try arena.alloc(?*const Mask, output.columns.len);
            for (output.columns, columns, valids) |c, *column, *valid| {
                column.* = all[c.source.key][0..rest.len];
                valid.* = masks[c.source.key];
            }
            try m.chunks.append(arena, .{ .order = 0, .n = rest.len, .columns = columns, .valid = valids });
        }
    }

    fn partition(m: *Merger, p: usize) Allocator.Error!void {
        const s = m.shared;
        const layout = s.plan.layout;
        const stride = layout.stride;
        const first = &s.workers[0].grouper.?.groups;
        if (layout.paged) {
            const start = first.pages.len * p / partition_count;
            const end = first.pages.len * (p + 1) / partition_count;
            for (start..end) |i| {
                var page: ?[*]u64 = null;
                for (s.workers) |*w| if (w.grouper.?.groups.pages[i]) |other| {
                    const to = page orelse {
                        page = other;
                        continue;
                    };
                    for (0..page_rows) |k| first.combine(to + k * stride, other + k * stride);
                };
                const rows = page orelse continue;
                for (0..page_rows) |k| {
                    const row = rows + k * stride;
                    if (row[layout.count] == 0) continue;
                    m.writeKeys(row, i * page_rows + k);
                    try m.add(row);
                }
            }
            return;
        }
        if (layout.direct != null) {
            const start = first.count * p / partition_count;
            const end = first.count * (p + 1) / partition_count;
            for (s.workers[1..]) |*other| for (start..end) |i| {
                const from = other.grouper.?.groups.row(i);
                if (from[layout.count] != 0) first.combine(first.row(i), from);
            };
            for (start..end) |i| {
                const row = first.row(i);
                if (row[layout.count] == 0 and s.plan.keys.len > 0) continue;
                m.writeKeys(row, i);
                try m.add(row);
            }
            return;
        }
        if (s.workers.len == 1 and !s.workers[0].grouper.?.spilling) {
            const w = s.workers[0].grouper.?;
            for (w.order[w.starts[p]..w.starts[p + 1]]) |i| try m.add(first.row(i));
            return;
        }
        var expected: usize = 0;
        for (s.workers) |*worker| {
            const w = worker.grouper.?;
            expected += w.starts[p + 1] - w.starts[p] + w.spills[p].count();
        }
        if (expected == 0) return;
        const slots = try m.makeSlots(expected);
        @memset(slots, 0);
        for (s.workers) |*worker| {
            const w = worker.grouper.?;
            const order = w.order[w.starts[p]..w.starts[p + 1]];
            for (order, 0..) |i, at| {
                if (at + 8 < order.len) @prefetch(w.groups.row(order[at + 8]), .{});
                m.merge(slots, w.groups.row(i));
            }
            const spill = &w.spills[p];
            for (spill.blocks.items, 1..) |block, number| {
                const used = if (number == spill.blocks.items.len) spill.used else Spill.block_rows;
                for (0..used) |i| m.merge(slots, block + i * stride);
            }
        }
        for (slots) |slot| if (slot != 0) try m.add(rowOf(slot));
    }

    fn add(m: *Merger, row: [*]const u64) Allocator.Error!void {
        if (m.shared.output.wanted(row)) try m.best.add(row);
    }

    fn rowOf(slot: u64) [*]u64 {
        return @ptrFromInt(@as(usize, @intCast(slot & (1 << 48) - 1)));
    }

    /// Adds a row to the one that came first with the same keys, or makes it that one.
    fn merge(m: *Merger, slots: []u64, row: [*]u64) void {
        const layout = m.shared.plan.layout;
        const mask = slots.len - 1;
        const tag = row[0] >> 32 << 48;
        var slot: usize = @intCast(row[0] & mask);
        while (slots[slot] != 0) : (slot = (slot + 1) & mask) {
            if (slots[slot] >> 48 << 48 != tag) continue;
            const other = rowOf(slots[slot]);
            // The hash comes right before the keys.
            for (other[0..layout.count], row[0..layout.count]) |a, b| {
                if (a != b) break;
            } else return m.shared.workers[0].grouper.?.groups.combine(other, row);
        }
        const address: u64 = @intFromPtr(row);
        std.debug.assert(address >> 48 == 0); // true for programs on all 64-bit systems we build for
        slots[slot] = tag | address;
    }

    fn writeKeys(m: *Merger, row: [*]u64, position: usize) void {
        const plan = m.shared.plan;
        var rest = position;
        for (plan.keys, 0..) |key, k| {
            const factor: usize = @intCast(key.factor);
            const code = rest / factor;
            rest %= factor;
            const is_null = key.nullable and code == key.codes - 1;
            row[plan.layout.keys + k] = if (is_null) 0 else @bitCast(key.min + @as(i64, @intCast(code)));
            if (is_null) row[plan.layout.nulls.?] |= @as(u64, 1) << @intCast(k);
        }
    }

    fn write(m: *Merger) void {
        m.writeChunks() catch |e| {
            m.err = e;
        };
    }

    fn writeChunks(m: *Merger) Allocator.Error!void {
        const arena = m.arena.allocator();
        const output = m.shared.output;
        const rows = m.best.items.items;
        var start: usize = 0;
        while (start < rows.len) : (start += vector_size) {
            const part = rows[start..@min(start + vector_size, rows.len)];
            const columns = try arena.alloc([]const i64, output.columns.len);
            const valids = try arena.alloc(?*const Mask, output.columns.len);
            // The rows are far from each other, so all of them are asked for before the first is read.
            for (part) |row| for (0..(m.shared.plan.layout.stride + 7) / 8) |line| @prefetch(row + line * 8, .{});
            for (columns, valids, 0..) |*column, *valid, c| {
                const values = try arena.alloc(i64, part.len);
                column.* = values;
                var mask: Mask = @splat(std.math.maxInt(u64));
                if (!output.copyColumn(part, c, values, &mask, &m.overflow)) {
                    var other: i64 = 0;
                    for (values, part, 0..) |*v, row, i| {
                        switch (output.cell(row, c)) {
                            .integer => |x| other = if (output.partOf(c)) |half| Output.halfOf(x, half) else std.math.cast(i64, x) orelse over: {
                                m.overflow = true;
                                break :over 0;
                            },
                            .double => |x| other = @bitCast(x + 0.0),
                            .null => mask[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64)),
                        }
                        v.* = other;
                    }
                }
                const complete = for (mask) |word| {
                    if (word != std.math.maxInt(u64)) break false;
                } else true;
                valid.* = if (complete) null else copy: {
                    const copy = try arena.create(Mask);
                    copy.* = mask;
                    break :copy copy;
                };
            }
            try m.chunks.append(arena, .{ .order = 0, .n = part.len, .columns = columns, .valid = valids });
        }
    }
};

/// Merges the groups of the workers into a table. With a limit, only the first rows in the given
/// order are kept.
pub fn groupTable(
    gpa: Allocator,
    arena: Allocator,
    workers: []Worker,
    plan: *const GroupPlan,
    columns: []const GroupColumn,
    order: []const OrderKey,
    limit: ?usize,
    having: []const Having,
    pool: *Pool,
    diag: *sql.Diagnostic,
) sql.Error!*table.Table {
    var output: Output = .{ .plan = plan, .columns = columns, .order = order, .having = having };
    var shared: Merger.Shared = .{ .gpa = gpa, .plan = plan, .workers = workers, .output = &output, .keeps = for (columns) |c| {
        if (isLarge(plan, c)) break true;
    } else false };
    var groups: usize = 0;
    for (workers) |*w| groups += if (w.grouper.?.spilling) 1 << 20 else w.grouper.?.groups.count;
    const mergers = try arena.alloc(Merger, if (groups < 10_000) 1 else pool.size());
    for (mergers) |*m| m.* = .{
        .shared = &shared,
        .arena = .init(gpa),
        .best = .{ .gpa = gpa, .context = &output, .ordered = order.len > 0, .limit = limit orelse std.math.maxInt(usize) },
    };
    defer for (mergers) |*m| {
        m.written.deinit(gpa);
        m.best.items.deinit(gpa);
        m.keys.deinit(gpa);
        gpa.free(m.slots);
        m.arena.deinit();
    };
    pool.parallel(Merger, mergers, Merger.run);
    for (mergers) |*m| if (m.err) |e| return e;
    if (limit != null) {
        const best = &mergers[0].best;
        for (mergers[1..]) |*m| {
            try best.items.appendSlice(gpa, m.best.items.items);
            m.best.items.clearRetainingCapacity();
        }
        best.cut();
    }
    pool.parallel(Merger, mergers, Merger.write);
    var wide = false;
    for (mergers) |*m| {
        if (m.err) |e| return e;
        wide = wide or m.overflow;
    }
    var written = columns;
    var halves: std.ArrayList(GroupColumn) = .empty;
    if (wide) {
        // The groups are written again, with each sum that can be so large in two columns.
        for (columns) |c| {
            try halves.append(arena, c);
            if (!isLarge(plan, c)) continue;
            halves.items[halves.items.len - 1].source.aggregate.part = .high;
            halves.items[halves.items.len - 1].info.type = .{ .kind = .bigint };
            try halves.append(arena, halves.items[halves.items.len - 1]);
            halves.items[halves.items.len - 1].source.aggregate.part = .low;
        }
        written = halves.items;
        output.columns = written;
        for (mergers) |*m| {
            m.chunks = .empty;
            m.overflow = false;
            try m.best.items.appendSlice(gpa, m.written.items);
        }
        pool.parallel(Merger, mergers, Merger.write);
    }
    var chunks: std.ArrayList(Chunk) = .empty;
    for (mergers) |*m| {
        if (m.err) |e| return e;
        if (m.overflow) return diag.fail("a sum does not fit in 64 bits", .{});
        try chunks.appendSlice(arena, m.chunks.items);
    }
    const infos = try arena.alloc(ColumnInfo, written.len);
    for (infos, written) |*info, c| info.* = c.info;
    const result = try tableOf(arena, chunks.items, infos, pool);
    return if (wide) joinHalves(arena, result, columns, written) else result;
}

fn isLarge(plan: *const GroupPlan, c: GroupColumn) bool {
    if (c.source != .aggregate) return false;
    const a = c.source.aggregate;
    return a.func == .sum and a.known == null and plan.states[a.state].kind == .sum128;
}

/// Sums that all fit in 64 bits after all are such numbers again. The others become wide ones.
fn joinHalves(arena: Allocator, t: *table.Table, columns: []const GroupColumn, written: []const GroupColumn) Allocator.Error!*table.Table {
    const result = try arena.create(table.Table);
    result.* = t.*;
    result.columns = try arena.alloc(table.Column, columns.len);
    var at: usize = 0;
    for (result.columns, columns) |*to, c| {
        to.* = t.columns[at];
        at += 1;
        if (written[at - 1].source != .aggregate or written[at - 1].source.aggregate.part == .all) continue;
        const high = &t.columns[at - 1];
        const low = &t.columns[at];
        at += 1;
        to.type = c.info.type;
        const values = try arena.alloc(i64, t.rows);
        const sums = try arena.alloc(i128, t.rows);
        var fits = true;
        for (sums, 0..) |*sum, row| {
            const there = high.valid == null or table.getBit(high.valid.?, row);
            sum.* = if (there) (cellOf(high, row).integer << 63) + cellOf(low, row).integer else 0;
            fits = fits and std.math.cast(i64, sum.*) != null;
        }
        to.values = .{ .w64 = values };
        if (fits) {
            for (values, sums) |*v, sum| v.* = @intCast(sum);
            to.min, to.max = if (t.rows == 0) .{ 0, 0 } else to.values.range();
            continue;
        }
        const items = try arena.alloc([]const u8, t.rows);
        const bytes = try arena.alloc([16]u8, t.rows);
        for (values, items, bytes, sums, 0..) |*v, *item, *b, sum, i| {
            v.* = @intCast(i);
            b.* = boxed.putWide(sum);
            item.* = b;
        }
        const equal = try arena.create(table.Equal);
        equal.* = .unknown;
        const strings = try arena.create(table.Strings);
        strings.* = .{ .items = items, .repeats = equal, .temporary = true };
        to.strings = strings;
        to.type = if (c.info.type.kind == .decimal) .{ .kind = .varchar, .form = .wide, .precision = 38, .scale = c.info.type.scale } else .huge;
        to.min = 0;
        to.max = @intCast(t.rows - 1);
    }
    return result;
}

// ---------------------------------------------------------------------------------------------
// Sorting

pub fn cellOf(c: *const table.Column, row: usize) Cell {
    if (c.valid) |bits| if (!table.getBit(bits, row)) return .null;
    const v: i64 = switch (c.values) {
        inline else => |items| items[row],
    };
    return if (c.type.kind == .double) .{ .double = vector.asDouble(v) } else .{ .integer = v };
}

/// Compares the rows of a table by some columns.
const RowOrder = struct {
    columns: []const table.Column,
    /// The columns that the integers of the rows do not cover.
    order: []const OrderKey,

    pub fn exact(o: RowOrder) bool {
        return o.order.len == 0;
    }

    pub fn tie(o: RowOrder, a: u32, b: u32) bool {
        for (o.order) |key| {
            const c = &o.columns[key.column];
            const order = compareCells(cellOf(c, a), cellOf(c, b), .{ .name = "", .type = c.type, .strings = c.strings }, key);
            if (order != .eq) return order == .lt;
        }
        return a < b;
    }

    fn before(o: *const RowOrder, a: sorting.Item, b: sorting.Item) bool {
        return if (a.key != b.key) a.key < b.key else o.tie(a.id, b.id);
    }
};

/// How one column becomes a part of the integer that rows are sorted by.
const SortKey = struct {
    column: *const table.Column,
    descending: bool,
    nulls_first: bool,
    /// For strings: the place of each in alphabetical order, or null to use their first bytes.
    ranks: ?[]const u32,
    /// The largest code of a value. NULL is outside of these, if there are any.
    largest: u64,
    shift: u6,

    fn codeOf(k: *const SortKey, v: i64) u64 {
        const c = k.column;
        if (c.type.kind == .double) {
            // NaN is the largest. Negative numbers sort backwards by their bits.
            const d = vector.asDouble(v);
            const bits: u64 = @bitCast(if (std.math.isNan(d)) std.math.nan(f64) else d);
            return if (bits >> 63 != 0) ~bits else bits | 1 << 63;
        }
        if (c.strings) |strings| {
            if (k.ranks) |ranks| return ranks[@intCast(v)];
            return sorting.prefix(strings.items[@intCast(v)]);
        }
        return @bitCast(v -% c.min);
    }

    /// Adds this column to the integers of the rows from `start` on.
    fn add(k: *const SortKey, start: usize, items: []sorting.Item) void {
        const c = k.column;
        // Values take the codes after or before the one of NULL.
        const first: u64 = @intFromBool(c.valid != null and k.nulls_first);
        const null_code: u64 = if (k.nulls_first) 0 else k.largest +% 1;
        switch (c.values) {
            inline else => |values| for (items, values[start..][0..items.len], start..) |*item, v, row| {
                if (c.valid) |valid| if (!table.getBit(valid, row)) {
                    item.key |= null_code << k.shift;
                    continue;
                };
                const code = k.codeOf(v);
                item.key |= ((if (k.descending) k.largest - code else code) + first) << k.shift;
            },
        }
    }
};

/// Packs as many columns as fit into 64 bits, and returns how many that are.
fn sortKeys(arena: Allocator, pool: *Pool, t: *const table.Table, order: []const OrderKey, keys: *std.ArrayList(SortKey), ends: []u7) Allocator.Error!usize {
    var free_bits: u7 = 64;
    for (order, 0..) |o, i| {
        const c = &t.columns[o.column];
        var k: SortKey = .{ .column = c, .descending = o.descending, .nulls_first = o.nulls_first, .ranks = null, .largest = 0, .shift = 0 };
        var exact = true;
        if (c.type.kind == .double) {
            k.largest = std.math.maxInt(u64);
        } else if (c.strings) |strings| {
            if (strings.items.len <= t.rows / 2 + 1000 and strings.items.len < std.math.maxInt(u32)) {
                const ranks = try arena.alloc(u32, strings.items.len);
                const sorted = try sorting.strings(arena, pool, strings.items);
                var rank: u32 = 0;
                for (sorted, 0..) |item, at| {
                    if (at > 0 and !std.mem.eql(u8, strings.items[item.id], strings.items[sorted[at - 1].id])) rank += 1;
                    ranks[item.id] = rank;
                }
                k.ranks = ranks;
                k.largest = rank;
            } else {
                k.largest = std.math.maxInt(u64);
                exact = false;
            }
        } else k.largest = @bitCast(c.max -% c.min);
        // One more code for NULL does not fit next to 64 bits.
        if (c.valid != null and k.largest == std.math.maxInt(u64)) return i;
        const codes = k.largest + @intFromBool(c.valid != null);
        const bits: u7 = 64 - @as(u7, @clz(codes));
        if (bits > free_bits) return i;
        free_bits -= bits;
        if (bits > 0) {
            k.shift = @intCast(free_bits);
            try keys.append(arena, k);
        }
        if (!exact) return i;
        ends[i] = free_bits;
    }
    return order.len;
}

/// The rows of `t` in order, without the first `offset`, and at most `limit` of them.
pub fn sort(gpa: Allocator, arena: Allocator, t: *const table.Table, order: []const OrderKey, offset: usize, limit: ?usize, pool: *Pool) Allocator.Error!*table.Table {
    const wanted = @min((limit orelse t.rows) +| offset, t.rows);
    const items = (try sortedRows(gpa, arena, t, order, wanted, pool)).items;
    return pick(arena, t, items[@min(offset, wanted)..wanted], pool);
}

pub const SortedRows = struct {
    items: []const sorting.Item,
    /// For each of the first columns of the order: rows have the same values up to that column if
    /// their integers are equal without this many of the last bits.
    shifts: []const u7 = &.{},
};

/// The positions of the first `wanted` rows in order.
pub fn sortedRows(gpa: Allocator, arena: Allocator, t: *const table.Table, order: []const OrderKey, wanted: usize, pool: *Pool) Allocator.Error!SortedRows {
    const Part = struct {
        keys: []const SortKey,
        items: []sorting.Item,
        start: usize,
        best: ?Best(sorting.Item, RowOrder),
        err: ?Allocator.Error = null,

        fn work(p: *@This()) void {
            var from: usize = 0;
            while (from < p.items.len) : (from += vector_size) {
                const items = p.items[from..@min(from + vector_size, p.items.len)];
                for (items, p.start + from..) |*item, row| item.* = .{ .key = 0, .id = @intCast(row) };
                for (p.keys) |*k| k.add(p.start + from, items);
                if (p.best) |*best| for (items) |item| best.add(item) catch |e| {
                    p.err = e;
                    return;
                };
            }
            if (p.best) |*best| best.cut();
        }
    };
    var items: []sorting.Item = &.{};
    var shifts: []const u7 = &.{};
    if (order.len > 0 and wanted > 0) {
        var keys: std.ArrayList(SortKey) = .empty;
        const ends = try arena.alloc(u7, order.len);
        const covered = try sortKeys(arena, pool, t, order, &keys, ends);
        shifts = ends[0..covered];
        const context: RowOrder = .{ .columns = t.columns, .order = order[covered..] };
        const all = try arena.alloc(sorting.Item, t.rows);
        const few = wanted <= t.rows / 16;
        const parts = try arena.alloc(Part, std.math.clamp(t.rows / 16384, 1, pool.size()));
        for (parts, 0..) |*p, i| {
            const start = t.rows * i / parts.len;
            p.* = .{ .keys = keys.items, .items = all[start .. t.rows * (i + 1) / parts.len], .start = start, .best = if (few) .{ .gpa = gpa, .context = &context, .ordered = true, .limit = wanted } else null };
        }
        defer for (parts) |*p| if (p.best) |*best| best.items.deinit(gpa);
        pool.parallel(Part, parts, Part.work);
        for (parts) |p| if (p.err) |e| return e;
        if (few) {
            const best = &parts[0].best.?;
            for (parts[1..]) |*p| try best.items.appendSlice(gpa, p.best.?.items.items);
            best.cut();
            items = try arena.dupe(sorting.Item, best.items.items);
        } else items = try sorting.sort(arena, pool, all, context);
    } else {
        items = try arena.alloc(sorting.Item, wanted);
        for (items, 0..) |*item, i| item.* = .{ .key = 0, .id = @intCast(i) };
    }
    return .{ .items = items, .shifts = shifts };
}

/// The rows of `t` that `items` name.
fn pick(arena: Allocator, t: *const table.Table, items: []const sorting.Item, pool: *Pool) Allocator.Error!*table.Table {
    const Job = struct {
        to: *table.Column,
        from: *const table.Column,
        items: []const sorting.Item,
        start: usize,

        fn work(j: *@This()) void {
            switch (j.from.values) {
                inline else => |values, tag| for (@field(j.to.values, @tagName(tag))[j.start..][0..j.items.len], j.items) |*v, item| {
                    v.* = values[item.id];
                },
            }
            if (j.from.valid) |bits| for (j.items, j.start..) |item, i| if (!table.getBit(bits, item.id)) table.clearBit(j.to.valid.?, i);
        }
    };
    const result = try arena.create(table.Table);
    result.* = .{ .name = t.name, .columns = try arena.alloc(table.Column, t.columns.len), .rows = items.len };
    const size = 1 << 16; // whole words of the bits for NULL
    var jobs: std.ArrayList(Job) = .empty;
    for (result.columns, t.columns) |*to, *from| {
        to.* = from.*;
        to.valid = null;
        to.values = .empty;
        if (items.len == 0) continue;
        switch (from.values) {
            inline else => |values, tag| to.values = @unionInit(table.Values, @tagName(tag), try arena.alloc(std.meta.Elem(@TypeOf(values)), items.len)),
        }
        if (from.valid != null) {
            to.valid = try arena.alloc(u64, table.bitWords(items.len));
            @memset(to.valid.?, std.math.maxInt(u64));
        }
        var start: usize = 0;
        while (start < items.len) : (start += size)
            try jobs.append(arena, .{ .to = to, .from = from, .items = items[start..@min(start + size, items.len)], .start = start });
    }
    pool.parallel(Job, jobs.items, Job.work);
    return result;
}

test "whether a join table has a key in a range" {
    const t: JoinTable = .{ .relations = &.{}, .min = -10, .bits = &.{ 1 << 3, 0, 1 << 63 } };
    for ([_]struct { i64, i64, bool }{
        .{ -7, -7, true },                                     .{ -10, -8, false },  .{ -6, 180, false },  .{ -6, 181, true },
        .{ 181, 181, true },                                   .{ 182, 500, false }, .{ -50, -11, false }, .{ -50, -7, true },
        .{ std.math.minInt(i64), std.math.maxInt(i64), true },
    }) |x| try std.testing.expectEqual(x[2], t.hasBetween(x[0], x[1]));
}
