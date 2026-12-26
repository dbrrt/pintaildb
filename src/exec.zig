//! Binds a SELECT to a table and runs it: vectors of rows, on several threads.
const std = @import("std");
const sql = @import("sql.zig");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Type = table.Type;

const vector_size = 2048;
/// One bit per row of a vector. Bits after the last row are not zero everywhere.
const Mask = [vector_size / 64]u64;
const morsel_size = 32 * vector_size;

const NodeIndex = u32;
const ArithOp = enum { add, sub, mul };
const CompareOp = enum { eq, ne, lt, le, gt, ge };
const Node = struct {
    type: Type,
    op: union(enum) {
        column: usize,
        constant: i64,
        arith: struct { op: ArithOp, left: NodeIndex, right: NodeIndex, checked: bool },
        compare: struct { op: CompareOp, left: NodeIndex, right: NodeIndex },
        logic: struct { is_and: bool, left: NodeIndex, right: NodeIndex },
    },
    /// No value lies outside. Conditions are 0 or 1.
    min: i64,
    max: i64,
    /// Some value may be out of range, which must be reported.
    can_fail: bool = false,
};

const Aggregate = struct {
    func: sql.AggregateFn,
    state: usize,
    /// The answer, if it needs no scan.
    known: ?i64 = null,
};

pub const Cell = union(enum) { null, integer: i128, double: f64 };
pub const OutputColumn = struct {
    name: []const u8,
    type: Type,
    /// For strings: what the integers in the cells stand for.
    dictionary: []const []const u8 = &.{},
    source: union(enum) { key: usize, aggregate: usize },
};

pub const Result = struct {
    columns: []const OutputColumn,
    rows: []const []const Cell,

    pub fn writeCsv(r: Result, w: *std.Io.Writer) !void {
        for (r.columns, 0..) |c, i| {
            if (i > 0) try w.writeByte(',');
            try writeText(w, c.name);
        }
        try w.writeByte('\n');
        for (r.rows) |row| {
            for (row, r.columns, 0..) |cell, c, i| {
                if (i > 0) try w.writeByte(',');
                switch (cell) {
                    .null => try w.writeAll("NULL"),
                    .double => |v| try w.print("{d}", .{v}),
                    .integer => |v| switch (c.type.kind) {
                        .varchar => try writeText(w, c.dictionary[@intCast(v)]),
                        .date => {
                            const d = table.dateFromDays(@intCast(v));
                            try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @abs(d.year), d.month, d.day });
                        },
                        else => if (c.type.scale == 0) try w.print("{d}", .{v}) else {
                            const unit: u128 = @intCast(table.pow10(c.type.scale));
                            var digits: [20]u8 = undefined;
                            const fraction = std.fmt.bufPrint(&digits, "{d}", .{@abs(v) % unit}) catch unreachable;
                            try w.print("{s}{d}.", .{ if (v < 0) "-" else "", @abs(v) / unit });
                            try w.splatByteAll('0', c.type.scale - fraction.len);
                            try w.writeAll(fraction);
                        },
                    },
                }
            }
            try w.writeByte('\n');
        }
    }

    fn writeText(w: *std.Io.Writer, text: []const u8) !void {
        if (std.mem.indexOfAny(u8, text, ",\"\r\n") == null) return w.writeAll(text);
        try w.writeByte('"');
        for (text) |c| {
            if (c == '"') try w.writeByte('"');
            try w.writeByte(c);
        }
        try w.writeByte('"');
    }
};

const Binder = struct {
    arena: Allocator,
    table: *const table.Table,
    diag: *sql.Diagnostic,
    nodes: std.ArrayList(Node) = .empty,

    /// Equal nodes become one, so that a vector computes them once.
    fn add(b: *Binder, node: Node) sql.Error!NodeIndex {
        for (b.nodes.items, 0..) |other, i| if (std.meta.eql(node, other)) return @intCast(i);
        try b.nodes.append(b.arena, node);
        return @intCast(b.nodes.items.len - 1);
    }

    fn addConstant(b: *Binder, t: Type, value: i64) sql.Error!NodeIndex {
        return b.add(.{ .type = t, .op = .{ .constant = value }, .min = value, .max = value });
    }

    fn addColumn(b: *Binder, index: usize) sql.Error!NodeIndex {
        const c = &b.table.columns[index];
        return b.add(.{ .type = c.type, .op = .{ .column = index }, .min = c.min, .max = c.max });
    }

    fn constant(b: *Binder, index: NodeIndex) ?i64 {
        return switch (b.nodes.items[index].op) {
            .constant => |v| v,
            else => null,
        };
    }

    fn typeOf(b: *Binder, index: NodeIndex) Type {
        return b.nodes.items[index].type;
    }

    fn column(b: *Binder, name: []const u8) sql.Error!usize {
        return b.table.find(name) orelse b.diag.fail("there is no column {s} in {s}", .{ name, b.table.name });
    }

    fn bind(b: *Binder, e: *const sql.Expr) sql.Error!NodeIndex {
        switch (e.*) {
            .column => |name| {
                return b.addColumn(try b.column(name));
            },
            .number => |n| return b.addConstant(.{ .kind = if (n.scale == 0) .bigint else .decimal, .scale = n.scale }, n.value),
            .date => |days| return b.addConstant(.{ .kind = .date }, days),
            .string => return b.diag.fail("a string can only be compared with a column by = or <>", .{}),
            .aggregate => return b.diag.fail("an aggregate is only supported as a whole SELECT column", .{}),
            .binary => |x| {
                if (try b.bindStringComparison(x.op, x.left, x.right)) |node| return node;
                const left = try b.bind(x.left);
                const right = try b.bind(x.right);
                return switch (x.op) {
                    .add => b.arith(.add, left, right),
                    .sub => b.arith(.sub, left, right),
                    .mul => b.arith(.mul, left, right),
                    .eq => b.compare(.eq, left, right),
                    .ne => b.compare(.ne, left, right),
                    .lt => b.compare(.lt, left, right),
                    .le => b.compare(.le, left, right),
                    .gt => b.compare(.gt, left, right),
                    .ge => b.compare(.ge, left, right),
                    .@"and", .@"or" => {
                        if (b.typeOf(left).kind != .boolean or b.typeOf(right).kind != .boolean)
                            return b.diag.fail("AND and OR need conditions on both sides", .{});
                        return b.logic(x.op == .@"and", left, right);
                    },
                };
            },
        }
    }

    fn bindStringComparison(b: *Binder, op: sql.BinaryOp, left: *const sql.Expr, right: *const sql.Expr) sql.Error!?NodeIndex {
        if (left.* == .string and right.* == .column) return b.bindStringComparison(op, right, left);
        if (left.* != .column or right.* != .string) return null;
        const c = &b.table.columns[try b.column(left.column)];
        if (c.type.kind != .varchar or (op != .eq and op != .ne)) return null;
        // A string that no row holds gets a code that no row has.
        const code: i64 = if (c.dictionary.getIndex(right.string)) |i| @intCast(i) else -1;
        return try b.addCompare(if (op == .eq) .eq else .ne, try b.bind(left), try b.addConstant(c.type, code));
    }

    fn logic(b: *Binder, is_and: bool, left: NodeIndex, right: NodeIndex) sql.Error!NodeIndex {
        const l = b.nodes.items[left];
        const r = b.nodes.items[right];
        // A constant side either decides or does not matter.
        if (b.constant(left)) |v| if ((v != 0) == is_and) return right else if (!r.can_fail) return left;
        if (b.constant(right)) |v| if ((v != 0) == is_and) return left else if (!l.can_fail) return right;
        return b.add(.{
            .type = .{ .kind = .boolean },
            .op = .{ .logic = .{ .is_and = is_and, .left = left, .right = right } },
            .min = 0,
            .max = 1,
            .can_fail = l.can_fail or r.can_fail,
        });
    }

    /// The sides have the same type. A constant goes to the right, where the kernels want it.
    fn addCompare(b: *Binder, op: CompareOp, left: NodeIndex, right: NodeIndex) sql.Error!NodeIndex {
        if (b.constant(left) != null and b.constant(right) == null) return b.addCompare(switch (op) {
            .eq, .ne => op,
            .lt => .gt,
            .le => .ge,
            .gt => .lt,
            .ge => .le,
        }, right, left);
        const l = b.nodes.items[left];
        const r = b.nodes.items[right];
        const can_fail = l.can_fail or r.can_fail;
        const known: ?bool = switch (op) {
            .eq, .ne => if (l.max < r.min or l.min > r.max)
                op == .ne
            else if (l.min == l.max and r.min == r.max) op == .eq else null,
            .lt => if (l.max < r.min) true else if (l.min >= r.max) false else null,
            .le => if (l.max <= r.min) true else if (l.min > r.max) false else null,
            .gt => if (l.min > r.max) true else if (l.max <= r.min) false else null,
            .ge => if (l.min >= r.max) true else if (l.max < r.min) false else null,
        };
        if (known) |v| if (!can_fail) return b.addConstant(.{ .kind = .boolean }, @intFromBool(v));
        return b.add(.{
            .type = .{ .kind = .boolean },
            .op = .{ .compare = .{ .op = op, .left = left, .right = right } },
            .min = 0,
            .max = 1,
            .can_fail = can_fail,
        });
    }

    fn arith(b: *Binder, op: ArithOp, left_in: NodeIndex, right_in: NodeIndex) sql.Error!NodeIndex {
        var left = left_in;
        var right = right_in;
        const l = b.typeOf(left);
        const r = b.typeOf(right);
        var result: Type = .{ .kind = .bigint };
        if (l.kind == .date and op != .mul and (r.kind == .bigint or (r.kind == .date and op == .sub))) {
            result.kind = if (r.kind == .date) .bigint else .date;
        } else if (!isNumber(l) or !isNumber(r)) {
            return b.diag.fail("{s} {s} {s} is not supported", .{ @tagName(l.kind), @tagName(op), @tagName(r.kind) });
        } else if (op == .mul) {
            if (l.scale + r.scale > 18) return b.diag.fail("a product with more than 18 decimals is not supported", .{});
            result.scale = l.scale + r.scale;
        } else {
            result.scale = @max(l.scale, r.scale);
            left = try b.rescale(left, result.scale);
            right = try b.rescale(right, result.scale);
        }
        if (result.scale > 0) result.kind = .decimal;
        const l_node = b.nodes.items[left];
        const r_node = b.nodes.items[right];
        const l_min: i128, const l_max: i128 = .{ l_node.min, l_node.max };
        const r_min: i128, const r_max: i128 = .{ r_node.min, r_node.max };
        const corners = [4]i128{ l_min * r_min, l_min * r_max, l_max * r_min, l_max * r_max };
        const min, const max = switch (op) {
            .add => .{ l_min + r_min, l_max + r_max },
            .sub => .{ l_min - r_max, l_max - r_min },
            .mul => std.mem.minMax(i128, &corners),
        };
        const low = std.math.minInt(i64);
        const high = std.math.maxInt(i64);
        const checked = min < low or max > high;
        if (b.constant(left) != null and b.constant(right) != null) {
            if (checked) return b.diag.fail("a constant is out of range", .{});
            return b.addConstant(result, @intCast(min));
        }
        return b.add(.{
            .type = result,
            .op = .{ .arith = .{ .op = op, .left = left, .right = right, .checked = checked } },
            .min = @intCast(std.math.clamp(min, low, high)),
            .max = @intCast(std.math.clamp(max, low, high)),
            .can_fail = checked or l_node.can_fail or r_node.can_fail,
        });
    }

    fn compare(b: *Binder, op: CompareOp, left: NodeIndex, right: NodeIndex) sql.Error!NodeIndex {
        const l = b.typeOf(left);
        const r = b.typeOf(right);
        if (!(isNumber(l) and isNumber(r)) and !(l.kind == .date and r.kind == .date))
            return b.diag.fail("comparing {s} with {s} is not supported", .{ @tagName(l.kind), @tagName(r.kind) });
        const scale = @max(l.scale, r.scale);
        return b.addCompare(op, try b.rescale(left, scale), try b.rescale(right, scale));
    }

    fn rescale(b: *Binder, index: NodeIndex, scale: u8) sql.Error!NodeIndex {
        const from = b.typeOf(index).scale;
        if (from == scale) return index;
        const factor = try b.addConstant(.{ .kind = .decimal, .scale = scale - from }, table.pow10(scale - from));
        return b.arith(.mul, index, factor);
    }

    fn isNumber(t: Type) bool {
        return t.kind == .bigint or t.kind == .decimal;
    }
};

/// What one word, or two, of a group hold.
const State = struct {
    kind: enum { sum64, sum128, min, max },
    arg: NodeIndex,
    /// Position in the row of a group.
    at: usize = 0,
};

/// What all threads read, and the counter they take work from.
const Plan = struct {
    nodes: []const Node,
    columns: []const table.Column,
    filter: ?NodeIndex,
    keys: []const usize,
    states: []const State,
    layout: Layout,
    rows: usize,
    next_row: std.atomic.Value(usize) = .init(0),
};

/// Groups are rows of 64-bit words: hash, keys, count, states. Without a hash table, the hash
/// is left out.
const Layout = struct {
    /// Position of the first key.
    keys: usize,
    count: usize,
    stride: usize,
    /// With few possible keys, the position of a group follows from its keys, and there is
    /// no hash table. Holds one factor per key.
    direct: ?[]const u64,
    /// How many groups are possible, if `direct`.
    range: usize = 0,
    /// The rows are in pages that exist once a key needs them. For many possible keys in data
    /// that is roughly sorted, so that each thread needs few pages.
    paged: bool = false,
};

const max_keys = 16;
const max_direct_words = 1 << 21; // 16 MB for each thread
const page_rows = 4096;

fn sum128(row: [*]u64, at: usize) *align(8) i128 {
    return @ptrCast(row + at);
}

fn signed(word: *u64) *i64 {
    return @ptrCast(word);
}

/// The groups of one thread or of one partition.
const Groups = struct {
    gpa: Allocator,
    plan: *const Plan,
    rows: std.ArrayList(u64) = .empty,
    count: usize = 0,
    /// The upper half of the hash, and the position of the group plus one. 0 is free.
    slots: []u64 = &.{},
    /// Only if the layout is paged. The pages belong to the arena of a scanner.
    pages: []?[*]u64 = &.{},

    fn deinit(g: *Groups) void {
        g.gpa.free(g.pages);
        g.rows.deinit(g.gpa);
        g.gpa.free(g.slots);
    }

    fn init(gpa: Allocator, plan: *const Plan, expected: usize) Allocator.Error!Groups {
        var g: Groups = .{ .gpa = gpa, .plan = plan };
        errdefer g.deinit();
        if (plan.layout.paged) {
            g.count = plan.layout.range;
            g.pages = try gpa.alloc(?[*]u64, std.math.divCeil(usize, g.count, page_rows) catch unreachable);
            @memset(g.pages, null);
        } else if (plan.layout.direct != null) {
            g.count = plan.layout.range;
            const words = try g.rows.addManyAsSlice(gpa, g.count * plan.layout.stride);
            @memset(words, 0);
            if (g.hasLimits()) for (0..g.count) |i| g.initStates(g.row(i));
        } else {
            g.slots = try gpa.alloc(u64, std.math.ceilPowerOfTwoAssert(usize, @max(expected * 2, 1024)));
            @memset(g.slots, 0);
            try g.rows.ensureTotalCapacity(gpa, expected * plan.layout.stride);
        }
        return g;
    }

    /// Whether zero is not the right start for some state.
    fn hasLimits(g: *const Groups) bool {
        for (g.plan.states) |state| if (state.kind == .min or state.kind == .max) return true;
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
            .sum64 => to[state.at] = 0,
            .sum128 => sum128(to, state.at).* = 0,
            .min => signed(&to[state.at]).* = std.math.maxInt(i64),
            .max => signed(&to[state.at]).* = std.math.minInt(i64),
        };
    }

    inline fn row(g: *const Groups, index: usize) [*]u64 {
        return g.rows.items.ptr + index * g.plan.layout.stride;
    }

    fn find(g: *Groups, h: u64, key: []const i64) Allocator.Error!u32 {
        const mask = g.slots.len - 1;
        const tag = h >> 32;
        var slot = h & mask;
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
            if (i + 16 < g.count) @prefetch(&slots[g.row(i + 16)[0] & mask], .{ .rw = .write });
            const h = g.row(i)[0];
            var slot = h & mask;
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
                .sum64 => a.* +%= b.*,
                .sum128 => sum128(to, state.at).* += sum128(from, state.at).*,
                .min => signed(a).* = @min(signed(a).*, signed(b).*),
                .max => signed(a).* = @max(signed(a).*, signed(b).*),
            }
        }
    }
};

const Operand = union(enum) {
    values: []const i64,
    constant: i64,

    inline fn at(o: Operand, comptime tag: std.meta.Tag(Operand), i: usize) i64 {
        return switch (tag) {
            .values => o.values[i],
            .constant => o.constant,
        };
    }
};

const partition_count = 128;

fn partitionOf(hash: u64) usize {
    return @intCast(hash >> 57);
}

/// Rows of one partition that a scanner passes on without looking for their group.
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

/// From this many groups on, a scanner checks whether its hash table is worth the effort.
const spill_check = 1 << 15;

/// The first part of a query: every thread scans, filters and groups on its own.
const Scanner = struct {
    arena: std.heap.ArenaAllocator,
    plan: *Plan,
    groups: ?Groups = null,
    /// The groups by partition, and where each partition starts.
    order: []u32 = &.{},
    starts: [partition_count + 1]usize = @splat(0),
    spills: [partition_count]Spill = @splat(.{}),
    /// Set when keys hardly repeat: rows then go to `spills`, and only the merger groups them.
    spilling: bool = false,
    rows_seen: usize = 0,
    /// One register per node, so that no expression allocates while it runs.
    registers: [][vector_size]i64 = &.{},
    /// Which nodes hold the values of the current rows.
    ready: []?Operand = &.{},
    masks: []Mask = &.{},
    key_registers: [][vector_size]i64 = &.{},
    overflow: bool = false,
    err: ?Allocator.Error = null,

    fn deinit(w: *Scanner) void {
        if (w.groups) |*g| g.deinit();
        w.arena.deinit();
    }

    fn run(w: *Scanner) void {
        w.work() catch |e| {
            w.err = e;
        };
    }

    fn work(w: *Scanner) Allocator.Error!void {
        const arena = w.arena.allocator();
        const plan = w.plan;
        w.registers = try arena.alloc([vector_size]i64, plan.nodes.len);
        w.ready = try arena.alloc(?Operand, plan.nodes.len);
        w.masks = try arena.alloc(Mask, plan.nodes.len);
        w.key_registers = try arena.alloc([vector_size]i64, plan.keys.len);
        w.groups = try .init(w.arena.child_allocator, plan, 0);
        const selection = try arena.create([vector_size]u32);
        while (true) {
            const start = plan.next_row.fetchAdd(morsel_size, .monotonic);
            if (start >= plan.rows) break;
            const end = @min(start + morsel_size, plan.rows);
            var base = start;
            while (base < end) : (base += vector_size) {
                const n = @min(vector_size, end - base);
                var selected: ?[]const u32 = null;
                if (plan.filter) |filter| {
                    @memset(w.ready, null);
                    const mask = w.evalMask(filter, base, n);
                    const k = positions(mask, n, selection);
                    if (k == 0) continue;
                    if (k < n) selected = selection[0..k];
                }
                @memset(w.ready, null);
                try w.aggregate(base, n, selected);
            }
        }
        if (plan.layout.direct == null) try w.partition(arena);
    }

    /// Positions of the rows to keep.
    fn positions(mask: *const Mask, n: usize, selection: *[vector_size]u32) usize {
        var k: usize = 0;
        for (mask[0 .. (n + 63) / 64], 0..) |word, i| {
            var bits = word;
            if (n - i * 64 < 64) bits &= (@as(u64, 1) << @intCast(n - i * 64)) - 1;
            while (bits != 0) : (bits &= bits - 1) {
                selection[k] = @intCast(i * 64 + @ctz(bits));
                k += 1;
            }
        }
        return k;
    }

    fn partition(w: *Scanner, arena: Allocator) Allocator.Error!void {
        const g = &w.groups.?;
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

    fn aggregate(w: *Scanner, base: usize, n: usize, selected: ?[]const u32) Allocator.Error!void {
        const g = &w.groups.?;
        const plan = w.plan;
        const layout = plan.layout;
        const count = if (selected) |s| s.len else n;
        if (plan.keys.len == 0) {
            const row = g.row(0);
            row[layout.count] += count;
            for (plan.states) |state| {
                const word = &row[state.at];
                if (selected == null and state.kind == .sum64 and plan.nodes[state.arg].op == .column) {
                    switch (plan.columns[plan.nodes[state.arg].op.column].values) {
                        inline else => |items| word.* +%= @bitCast(sumColumn(items[base..][0..n])),
                    }
                    continue;
                }
                const operand = w.eval(state.arg, base, n, selected);
                switch (operand) {
                    inline else => |_, tag| switch (state.kind) {
                        .sum64 => {
                            var sum: i64 = 0;
                            for (0..count) |i| sum +%= operand.at(tag, i);
                            word.* +%= @bitCast(sum);
                        },
                        .sum128 => {
                            var sum: i128 = 0;
                            for (0..count) |i| sum += operand.at(tag, i);
                            sum128(row, state.at).* += sum;
                        },
                        .min => {
                            var min = signed(word).*;
                            for (0..count) |i| min = @min(min, operand.at(tag, i));
                            signed(word).* = min;
                        },
                        .max => {
                            var max = signed(word).*;
                            for (0..count) |i| max = @max(max, operand.at(tag, i));
                            signed(word).* = max;
                        },
                    },
                }
            }
            return;
        }

        const stride = layout.stride;
        var ids: [vector_size]u32 = undefined;
        var rows: [vector_size][*]u64 = undefined;
        for (plan.keys, w.key_registers) |c, *register| gather(plan.columns[c].values, base, n, selected, register);
        if (layout.direct) |factors| {
            @memset(ids[0..count], 0);
            for (plan.keys, factors, w.key_registers) |c, factor, *register| {
                const min = plan.columns[c].min;
                const f: u32 = @intCast(factor);
                for (ids[0..count], register[0..count]) |*id, key| id.* += @as(u32, @intCast(key - min)) * f;
            }
        } else {
            var hashes: [vector_size]u64 = undefined;
            @memset(hashes[0..count], 0);
            for (w.key_registers) |*register| for (hashes[0..count], register[0..count]) |*h, key| {
                const x = @as(u128, h.* ^ @as(u64, @bitCast(key)) ^ 0x9e3779b97f4a7c15) * 0xd6e8feb86659fd93;
                h.* = @as(u64, @truncate(x)) ^ @as(u64, @truncate(x >> 64));
            };
            if (!w.spilling and g.count >= spill_check and w.rows_seen < g.count * 4) w.spilling = true;
            w.rows_seen += count;
            if (w.spilling) {
                const arena = w.arena.allocator();
                for (rows[0..count], hashes[0..count], 0..) |*row, h, i| {
                    row.* = try w.spills[partitionOf(h)].add(arena, stride);
                    row.*[0] = h;
                    for (w.key_registers, 0..) |*register, k| row.*[layout.keys + k] = @bitCast(register[i]);
                    row.*[layout.count] = 0;
                    g.initStates(row.*);
                }
                return w.update(rows[0..count], base, n, selected);
            }
            // Asks for the memory first, so that the misses of a vector overlap.
            const mask = g.slots.len - 1;
            const large = g.slots.len > 1 << 14;
            if (large) {
                for (hashes[0..count]) |h| @prefetch(&g.slots[h & mask], .{});
                for (hashes[0..count]) |h| {
                    const entry = g.slots[h & mask];
                    if (entry != 0) @prefetch(g.row(@as(u32, @truncate(entry - 1))), .{ .rw = .write });
                }
            }
            var key: [max_keys]i64 = undefined;
            for (ids[0..count], hashes[0..count], 0..) |*id, h, i| {
                // Sorted data repeats its keys.
                if (i > 0 and h == hashes[i - 1]) {
                    for (w.key_registers) |*register| {
                        if (register[i] != register[i - 1]) break;
                    } else {
                        id.* = ids[i - 1];
                        continue;
                    }
                }
                for (key[0..plan.keys.len], w.key_registers) |*k, *register| k.* = register[i];
                id.* = try g.find(h, key[0..plan.keys.len]);
            }
        }

        if (layout.paged) {
            const arena = w.arena.allocator();
            for (ids[0..count], rows[0..count]) |id, *row| {
                const page = g.pages[id / page_rows] orelse try g.page(arena, id / page_rows);
                row.* = page + id % page_rows * stride;
            }
        } else {
            const first = g.rows.items.ptr;
            for (ids[0..count], rows[0..count]) |id, *row| row.* = first + id * stride;
        }
        w.update(rows[0..count], base, n, selected);
    }

    /// Adds each selected row to its group.
    fn update(w: *Scanner, rows: []const [*]u64, base: usize, n: usize, selected: ?[]const u32) void {
        for (rows) |row| row[w.plan.layout.count] += 1;
        for (w.plan.states) |state| {
            const operand = w.eval(state.arg, base, n, selected);
            switch (operand) {
                inline else => |_, tag| switch (state.kind) {
                    inline else => |kind| for (rows, 0..) |row, i| {
                        const v = operand.at(tag, i);
                        const word = signed(&row[state.at]);
                        switch (kind) {
                            .sum64 => word.* +%= v,
                            .sum128 => sum128(row, state.at).* += v,
                            .min => word.* = @min(word.*, v),
                            .max => word.* = @max(word.*, v),
                        }
                    },
                },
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

    /// Copies the selected rows of a column, without gaps.
    fn gather(values: table.Values, base: usize, n: usize, selected: ?[]const u32, out: *[vector_size]i64) void {
        switch (values) {
            inline else => |items| {
                const rows = items[base..][0..n];
                if (selected) |s| {
                    for (s, out[0..s.len]) |row, *o| o.* = rows[row];
                } else for (rows, out[0..n]) |v, *o| o.* = v;
            },
        }
    }

    fn eval(w: *Scanner, index: NodeIndex, base: usize, n: usize, selected: ?[]const u32) Operand {
        if (w.ready[index]) |operand| return operand;
        const out = &w.registers[index];
        const count = if (selected) |s| s.len else n;
        var result: Operand = .{ .values = out[0..count] };
        switch (w.plan.nodes[index].op) {
            .constant => |v| result = .{ .constant = v },
            .column => |c| gather(w.plan.columns[c].values, base, n, selected, out),
            .arith => |x| {
                const left = w.eval(x.left, base, n, selected);
                const right = w.eval(x.right, base, n, selected);
                switch (x.op) {
                    inline else => |op| switch (left) {
                        inline else => |_, l| switch (right) {
                            inline else => |_, r| if (x.checked) {
                                var overflow: u1 = 0;
                                for (out[0..count], 0..) |*o, i| {
                                    const a = left.at(l, i);
                                    const b = right.at(r, i);
                                    const v = switch (op) {
                                        .add => @addWithOverflow(a, b),
                                        .sub => @subWithOverflow(a, b),
                                        .mul => @mulWithOverflow(a, b),
                                    };
                                    o.* = v[0];
                                    overflow |= v[1];
                                }
                                if (overflow != 0) w.overflow = true;
                            } else for (out[0..count], 0..) |*o, i| {
                                const a = left.at(l, i);
                                const b = right.at(r, i);
                                o.* = switch (op) {
                                    .add => a +% b,
                                    .sub => a -% b,
                                    .mul => a *% b,
                                };
                            },
                        },
                    },
                }
            },
            .compare, .logic => unreachable, // the binder keeps conditions out of values
        }
        w.ready[index] = result;
        return result;
    }

    /// Compares 64 values at a time. `b` is a slice or one value.
    fn compareInto(comptime T: type, op: CompareOp, a: []const T, b: anytype, out: *Mask) void {
        switch (op) {
            inline else => |o| {
                const V = @Vector(64, T);
                var i: usize = 0;
                while (i < a.len) : (i += 64) {
                    const whole = a.len - i >= 64;
                    const x: V = if (whole) a[i..][0..64].* else padded(T, a[i..]);
                    const y: V = if (@TypeOf(b) == T) @splat(b) else if (whole) b[i..][0..64].* else padded(T, b[i..]);
                    out[i / 64] = @bitCast(switch (o) {
                        .eq => x == y,
                        .ne => x != y,
                        .lt => x < y,
                        .le => x <= y,
                        .gt => x > y,
                        .ge => x >= y,
                    });
                }
            },
        }
    }

    fn padded(comptime T: type, items: []const T) [64]T {
        var block: [64]T = @splat(0);
        @memcpy(block[0..items.len], items);
        return block;
    }

    fn evalMask(w: *Scanner, index: NodeIndex, base: usize, n: usize) *const Mask {
        const out = &w.masks[index];
        switch (w.plan.nodes[index].op) {
            .constant => |v| @memset(out, if (v != 0) std.math.maxInt(u64) else 0),
            .compare => |x| {
                const nodes = w.plan.nodes;
                if (nodes[x.left].op == .column and nodes[x.right].op == .constant) {
                    // The binder has decided all comparisons with constants outside the column's
                    // range, so the constant fits the width of the column.
                    switch (w.plan.columns[nodes[x.left].op.column].values) {
                        inline else => |items| {
                            const T = std.meta.Elem(@TypeOf(items));
                            compareInto(T, x.op, items[base..][0..n], @as(T, @intCast(nodes[x.right].op.constant)), out);
                        },
                    }
                    return out;
                }
                const left = w.eval(x.left, base, n, null);
                const right = w.eval(x.right, base, n, null);
                switch (left) {
                    .values => |l| switch (right) {
                        .values => |r| compareInto(i64, x.op, l, r, out),
                        .constant => |c| compareInto(i64, x.op, l, c, out),
                    },
                    // The binder moves a constant to the right, and decides between two of them.
                    .constant => unreachable,
                }
            },
            .logic => |x| {
                const left = w.evalMask(x.left, base, n);
                const right = w.evalMask(x.right, base, n);
                if (x.is_and) {
                    for (out, left, right) |*o, a, b| o.* = a & b;
                } else for (out, left, right) |*o, a, b| o.* = a | b;
            },
            else => unreachable, // the binder checked that this is a condition
        }
        return out;
    }
};

/// The second part: threads merge the groups of all scanners, one partition at a time, and keep
/// the best rows.
const Merger = struct {
    shared: *Shared,
    best: Best,
    /// A hash table for one partition at a time: 16 bits of the hash, and the address of the row
    /// that collects its group. 0 is free. Rows stay where the scanners put them.
    slots: []u64 = &.{},
    err: ?Allocator.Error = null,

    const Shared = struct {
        gpa: Allocator,
        plan: *const Plan,
        scanners: []Scanner,
        next: std.atomic.Value(usize) = .init(0),
    };

    fn run(m: *Merger) void {
        m.work() catch |e| {
            m.err = e;
        };
    }

    fn work(m: *Merger) Allocator.Error!void {
        const s = m.shared;
        const direct = s.plan.layout.direct != null;
        const stride = s.plan.layout.stride;
        while (true) {
            const p = s.next.fetchAdd(1, .monotonic);
            if (p >= partition_count) return;
            const first = &s.scanners[0].groups.?;
            if (s.plan.layout.paged) {
                const start = first.pages.len * p / partition_count;
                const end = first.pages.len * (p + 1) / partition_count;
                for (start..end) |i| {
                    var page: ?[*]u64 = null;
                    for (s.scanners) |*w| if (w.groups.?.pages[i]) |other| {
                        const to = page orelse {
                            page = other;
                            continue;
                        };
                        for (0..page_rows) |k| first.combine(to + k * stride, other + k * stride);
                    };
                    const rows = page orelse continue;
                    for (0..page_rows) |k| {
                        const row = rows + k * stride;
                        if (row[s.plan.layout.count] == 0) continue;
                        m.writeKeys(row, i * page_rows + k);
                        try m.best.add(row);
                    }
                }
                continue;
            }
            if (direct) {
                const start = first.count * p / partition_count;
                const end = first.count * (p + 1) / partition_count;
                for (s.scanners[1..]) |*other| for (start..end) |i| first.combine(first.row(i), other.groups.?.row(i));
                for (start..end) |i| {
                    const row = first.row(i);
                    if (row[s.plan.layout.count] == 0 and s.plan.keys.len > 0) continue;
                    m.writeKeys(row, i);
                    try m.best.add(row);
                }
                continue;
            }
            if (s.scanners.len == 1 and !s.scanners[0].spilling) {
                const w = &s.scanners[0];
                for (w.order[w.starts[p]..w.starts[p + 1]]) |i| try m.best.add(first.row(i));
                continue;
            }
            var expected: usize = 0;
            for (s.scanners) |*w| expected += w.starts[p + 1] - w.starts[p] + w.spills[p].count();
            if (expected == 0) continue;
            const size = std.math.ceilPowerOfTwoAssert(usize, expected * 2);
            if (m.slots.len < size) {
                s.gpa.free(m.slots);
                m.slots = &.{};
                m.slots = try s.gpa.alloc(u64, size);
            }
            const slots = m.slots[0..size];
            @memset(slots, 0);
            for (s.scanners) |*w| {
                const from = &w.groups.?;
                const order = w.order[w.starts[p]..w.starts[p + 1]];
                for (order, 0..) |i, at| {
                    if (at + 8 < order.len) @prefetch(from.row(order[at + 8]), .{});
                    m.merge(slots, from.row(i));
                }
                const spill = &w.spills[p];
                for (spill.blocks.items, 1..) |block, number| {
                    const used = if (number == spill.blocks.items.len) spill.used else Spill.block_rows;
                    for (0..used) |i| m.merge(slots, block + i * stride);
                }
            }
            for (slots) |slot| if (slot != 0) try m.best.add(rowOf(slot));
        }
    }

    fn rowOf(slot: u64) [*]u64 {
        return @ptrFromInt(@as(usize, @intCast(slot & (1 << 48) - 1)));
    }

    /// Adds a row to the one that came first with the same keys, or makes it that one.
    fn merge(m: *Merger, slots: []u64, row: [*]u64) void {
        const layout = m.shared.plan.layout;
        const mask = slots.len - 1;
        const tag = row[0] >> 32 << 48;
        var slot = row[0] & mask;
        while (slots[slot] != 0) : (slot = (slot + 1) & mask) {
            if (slots[slot] >> 48 << 48 != tag) continue;
            const other = rowOf(slots[slot]);
            // The hash comes right before the keys.
            for (other[0..layout.count], row[0..layout.count]) |a, b| {
                if (a != b) break;
            } else return m.shared.scanners[0].groups.?.combine(other, row);
        }
        const address: u64 = @intFromPtr(row);
        std.debug.assert(address >> 48 == 0); // true for programs on all 64-bit systems we build for
        slots[slot] = tag | address;
    }

    fn writeKeys(m: *Merger, row: [*]u64, position: usize) void {
        const plan = m.shared.plan;
        var rest = position;
        for (plan.keys, plan.layout.direct.?, 0..) |c, factor, k| {
            row[plan.layout.keys + k] = @bitCast(plan.columns[c].min + @as(i64, @intCast(rest / factor)));
            rest %= factor;
        }
    }
};

/// Collects rows and keeps the first `limit` of them in the order asked for.
const Best = struct {
    gpa: Allocator,
    output: *const Output,
    limit: usize,
    rows: std.ArrayList([*]const u64) = .empty,
    /// Rows that do not come before this one are not needed.
    bound: ?[*]const u64 = null,

    fn add(b: *Best, row: [*]const u64) Allocator.Error!void {
        const ordered = b.output.order.len > 0;
        if (b.bound) |bound| if (!b.output.before(row, bound)) return;
        if (!ordered and b.rows.items.len >= b.limit) return;
        try b.rows.append(b.gpa, row);
        if (ordered and b.rows.items.len >= @max(b.limit *| 2, 1024)) b.cut();
    }

    fn cut(b: *Best) void {
        if (b.output.order.len > 0) std.mem.sortUnstable([*]const u64, b.rows.items, b.output, Output.before);
        if (b.rows.items.len < b.limit) return;
        b.rows.shrinkRetainingCapacity(b.limit);
        if (b.limit > 0) b.bound = b.rows.items[b.limit - 1];
    }
};

/// Turns the row of a group into cells.
const Output = struct {
    plan: *const Plan,
    aggregates: []const Aggregate,
    columns: []const OutputColumn,
    order: []const OrderKey,

    fn cell(o: *const Output, row: [*]const u64, column: usize) Cell {
        const c = o.columns[column];
        const a = switch (c.source) {
            .key => |k| return .{ .integer = @as(i64, @bitCast(row[o.plan.layout.keys + k])) },
            .aggregate => |i| o.aggregates[i],
        };
        if (a.known) |v| return .{ .integer = v };
        const count = row[o.plan.layout.count];
        if (a.func == .count) return .{ .integer = count };
        if (count == 0) return .null;
        const state = o.plan.states[a.state];
        const value: i128 = if (state.kind == .sum128)
            sum128(@constCast(row), state.at).*
        else
            @as(i64, @bitCast(row[state.at]));
        if (a.func != .avg) return .{ .integer = value };
        const unit: f64 = @floatFromInt(table.pow10(c.type.scale));
        return .{ .double = @as(f64, @floatFromInt(value)) / unit / @as(f64, @floatFromInt(count)) };
    }

    fn before(o: *const Output, a: [*]const u64, b: [*]const u64) bool {
        for (o.order) |key| {
            const order = compare(o.cell(a, key.column), o.cell(b, key.column), o.columns[key.column]);
            if (order != .eq) return (order == .lt) != key.descending;
        }
        return false;
    }

    fn compare(a: Cell, b: Cell, c: OutputColumn) std.math.Order {
        if (a == .null or b == .null) return .eq; // only in a result of one row
        if (a == .double) return std.math.order(a.double, b.double);
        if (c.type.kind == .varchar)
            return std.mem.order(u8, c.dictionary[@intCast(a.integer)], c.dictionary[@intCast(b.integer)]);
        return std.math.order(a.integer, b.integer);
    }
};

const OrderKey = struct { column: usize, descending: bool };

/// The result lives in `arena`, except for strings, which belong to the table.
pub fn select(gpa: Allocator, arena: Allocator, t: *const table.Table, q: sql.Select, threads: usize, diag: *sql.Diagnostic) sql.Error!Result {
    var b: Binder = .{ .arena = arena, .table = t, .diag = diag };

    if (q.group_by.len > max_keys) return diag.fail("GROUP BY supports up to {d} columns", .{max_keys});
    const keys = try arena.alloc(usize, q.group_by.len);
    for (q.group_by, keys) |name, *index| index.* = try b.column(name);

    var aggregates: std.ArrayList(Aggregate) = .empty;
    var states: std.ArrayList(State) = .empty;
    const columns = try arena.alloc(OutputColumn, q.items.len);
    for (q.items, columns) |item, *out| switch (item.expr.*) {
        .column => |name| {
            const index = try b.column(name);
            const key = std.mem.indexOfScalar(usize, keys, index) orelse
                return diag.fail("{s} must be in GROUP BY: queries without aggregates are not supported yet", .{name});
            out.* = .{ .name = item.name, .type = t.columns[index].type, .dictionary = t.columns[index].dictionary.keys(), .source = .{ .key = key } };
        },
        .aggregate => |a| {
            var result: Type = .{ .kind = .bigint };
            var aggregate: Aggregate = .{ .func = a.func, .state = 0 };
            const arg = if (a.arg) |e| try b.bind(e) else null;
            if (a.func != .count) {
                result = b.typeOf(arg.?);
                const ordered = a.func == .min or a.func == .max;
                if (!Binder.isNumber(result) and !(ordered and result.kind == .date))
                    return diag.fail("{s} of {s} is not supported", .{ @tagName(a.func), @tagName(result.kind) });
                if (a.func == .avg) result.kind = .double;
                const node = b.nodes.items[arg.?];
                if (ordered and node.op == .column and q.where == null and keys.len == 0 and t.rows > 0) {
                    aggregate.known = if (a.func == .min) node.min else node.max;
                    out.* = .{ .name = item.name, .type = result, .source = .{ .aggregate = aggregates.items.len } };
                    try aggregates.append(arena, aggregate);
                    continue;
                }
                const largest: u128 = @max(@abs(node.min), @abs(node.max));
                const state: State = .{ .arg = arg.?, .kind = switch (a.func) {
                    .count => unreachable,
                    .min => .min,
                    .max => .max,
                    .sum, .avg => if (largest * t.rows <= std.math.maxInt(i64)) .sum64 else .sum128,
                } };
                // sum(x) and avg(x) share a state.
                aggregate.state = for (states.items, 0..) |other, i| {
                    if (std.meta.eql(other, state)) break i;
                } else states.items.len;
                if (aggregate.state == states.items.len) try states.append(arena, state);
            }
            out.* = .{ .name = item.name, .type = result, .source = .{ .aggregate = aggregates.items.len } };
            try aggregates.append(arena, aggregate);
        },
        else => return diag.fail("only GROUP BY columns and aggregates can be selected", .{}),
    };

    var where: ?NodeIndex = null;
    if (q.where) |e| {
        const filter = try b.bind(e);
        if (b.typeOf(filter).kind != .boolean) return diag.fail("WHERE needs a condition", .{});
        if (b.constant(filter) != 1) where = filter;
    }

    const order = try arena.alloc(OrderKey, q.order_by.len);
    for (q.order_by, order) |item, *key| {
        const position = switch (item.key) {
            .position => |p| if (p >= 1 and p <= columns.len) p - 1 else return diag.fail("ORDER BY {d} is out of range", .{p}),
            .name => |name| for (columns, 0..) |c, i| {
                if (std.ascii.eqlIgnoreCase(c.name, name)) break i;
            } else return diag.fail("ORDER BY {s} is not in the SELECT list", .{name}),
        };
        key.* = .{ .column = position, .descending = item.descending };
    }

    var layout: Layout = .{ .keys = 0, .count = keys.len, .stride = 1 + keys.len, .direct = null };
    for (states.items) |state| layout.stride += if (state.kind == .sum128) 2 else 1;
    try chooseDirect(arena, t, keys, &layout);
    if (layout.direct == null) {
        layout.keys += 1;
        layout.count += 1;
        layout.stride += 1;
    }
    var at = layout.count + 1;
    for (states.items) |*state| {
        state.at = at;
        at += if (state.kind == .sum128) 2 else 1;
    }

    var plan: Plan = .{
        .nodes = b.nodes.items,
        .columns = t.columns,
        .filter = where,
        .keys = keys,
        .states = states.items,
        .layout = layout,
        .rows = if (where != null and b.constant(where.?) == 0) 0 else t.rows,
    };
    const morsels = std.math.divCeil(usize, plan.rows, morsel_size) catch unreachable;
    const scanners = try arena.alloc(Scanner, std.math.clamp(morsels, 1, @max(threads, 1)));
    for (scanners) |*w| w.* = .{ .arena = .init(gpa), .plan = &plan };
    defer for (scanners) |*w| w.deinit();
    table.parallel(Scanner, scanners, Scanner.run);
    var groups: usize = 0;
    for (scanners) |*w| {
        if (w.err) |e| return e;
        if (w.overflow) return diag.fail("a value does not fit in 64 bits", .{});
        groups += w.groups.?.count;
    }

    const output: Output = .{ .plan = &plan, .aggregates = aggregates.items, .columns = columns, .order = order };
    var shared: Merger.Shared = .{ .gpa = gpa, .plan = &plan, .scanners = scanners };
    const mergers = try arena.alloc(Merger, if (groups < 10_000) 1 else scanners.len);
    const limit = q.limit orelse std.math.maxInt(usize);
    for (mergers) |*m| m.* = .{ .shared = &shared, .best = .{ .gpa = gpa, .output = &output, .limit = limit } };
    defer for (mergers) |*m| {
        m.best.rows.deinit(gpa);
        gpa.free(m.slots);
    };
    table.parallel(Merger, mergers, Merger.run);
    for (mergers) |*m| if (m.err) |e| return e;
    const best = &mergers[0].best;
    for (mergers[1..]) |*m| try best.rows.appendSlice(gpa, m.best.rows.items);
    best.cut();

    const rows = try arena.alloc([]Cell, best.rows.items.len);
    const cells = try arena.alloc(Cell, rows.len * columns.len);
    for (rows, best.rows.items, 0..) |*row, group, i| {
        row.* = cells[i * columns.len ..][0..columns.len];
        for (row.*, 0..) |*to, c| to.* = output.cell(group, c);
    }
    return .{ .columns = columns, .rows = rows };
}

/// Addresses groups directly when the keys can only have few values.
fn chooseDirect(arena: Allocator, t: *const table.Table, keys: []const usize, layout: *Layout) Allocator.Error!void {
    var range: u64 = 1;
    const factors = try arena.alloc(u64, keys.len);
    var k = keys.len;
    while (k > 0) {
        k -= 1;
        const c = t.columns[keys[k]];
        factors[k] = range;
        const values = @as(u64, @bitCast(c.max -% c.min)) +| 1;
        range *|= values;
        if (range > std.math.maxInt(u32)) return;
    }
    layout.direct = factors;
    layout.range = range;
    // More groups than rows would only cost memory.
    if (range <= 4096 or (range * layout.stride <= max_direct_words and range <= t.rows / 4)) return;
    if (range <= t.rows *| 2 and isClustered(t.columns[keys[0]], t.rows)) {
        layout.paged = true;
    } else layout.direct = null;
}

/// Whether rows that are close to each other have close values, judged by some samples.
fn isClustered(c: table.Column, rows: usize) bool {
    const samples = 16;
    if (rows < samples * vector_size) return false;
    var clustered: usize = 0;
    for (0..samples) |i| {
        const base = (rows - vector_size) / (samples - 1) * i;
        switch (c.values) {
            inline else => |items| {
                const min, const max = std.mem.minMax(std.meta.Elem(@TypeOf(items)), items[base..][0..vector_size]);
                clustered += @intFromBool((@as(i128, max) - min) * 64 <= @as(i128, c.max) - c.min);
            },
        }
    }
    return clustered >= samples - 2;
}
