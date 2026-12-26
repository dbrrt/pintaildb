//! Binds a SELECT to a table and runs it: vectors of rows, on several threads.
const std = @import("std");
const sql = @import("sql.zig");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Type = table.Type;

const vector_size = 2048;
const morsel_size = 32 * vector_size;

const NodeIndex = u32;
const ArithOp = enum { add, sub, mul };
const CompareOp = enum { eq, ne, lt, le, gt, ge };
const Node = struct {
    type: Type,
    op: union(enum) {
        column: []const i64,
        constant: i64,
        arith: struct { op: ArithOp, left: NodeIndex, right: NodeIndex },
        compare: struct { op: CompareOp, left: NodeIndex, right: NodeIndex },
        logic: struct { is_and: bool, left: NodeIndex, right: NodeIndex },
    },
};

const Aggregate = struct { func: sql.AggregateFn, arg: ?NodeIndex };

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

    fn add(b: *Binder, node: Node) sql.Error!NodeIndex {
        try b.nodes.append(b.arena, node);
        return @intCast(b.nodes.items.len - 1);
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
                const c = &b.table.columns[try b.column(name)];
                return b.add(.{ .type = c.type, .op = .{ .column = c.values.items } });
            },
            .number => |n| return b.add(.{
                .type = .{ .kind = if (n.scale == 0) .bigint else .decimal, .scale = n.scale },
                .op = .{ .constant = n.value },
            }),
            .date => |days| return b.add(.{ .type = .{ .kind = .date }, .op = .{ .constant = days } }),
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
                        return b.add(.{ .type = .{ .kind = .boolean }, .op = .{
                            .logic = .{ .is_and = x.op == .@"and", .left = left, .right = right },
                        } });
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
        const code_node = try b.add(.{ .type = c.type, .op = .{ .constant = code } });
        return try b.add(.{ .type = .{ .kind = .boolean }, .op = .{ .compare = .{
            .op = if (op == .eq) .eq else .ne,
            .left = try b.bind(left),
            .right = code_node,
        } } });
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
        if (b.constant(left)) |x| if (b.constant(right)) |y| {
            const folded = switch (op) {
                .add => std.math.add(i64, x, y),
                .sub => std.math.sub(i64, x, y),
                .mul => std.math.mul(i64, x, y),
            } catch return b.diag.fail("a constant is out of range", .{});
            return b.add(.{ .type = result, .op = .{ .constant = folded } });
        };
        return b.add(.{ .type = result, .op = .{ .arith = .{ .op = op, .left = left, .right = right } } });
    }

    fn compare(b: *Binder, op: CompareOp, left: NodeIndex, right: NodeIndex) sql.Error!NodeIndex {
        const l = b.typeOf(left);
        const r = b.typeOf(right);
        if (!(isNumber(l) and isNumber(r)) and !(l.kind == .date and r.kind == .date))
            return b.diag.fail("comparing {s} with {s} is not supported", .{ @tagName(l.kind), @tagName(r.kind) });
        const scale = @max(l.scale, r.scale);
        return b.add(.{ .type = .{ .kind = .boolean }, .op = .{ .compare = .{
            .op = op,
            .left = try b.rescale(left, scale),
            .right = try b.rescale(right, scale),
        } } });
    }

    fn rescale(b: *Binder, index: NodeIndex, scale: u8) sql.Error!NodeIndex {
        const from = b.typeOf(index).scale;
        if (from == scale) return index;
        const factor = try b.add(.{
            .type = .{ .kind = .decimal, .scale = scale - from },
            .op = .{ .constant = table.pow10(scale - from) },
        });
        return b.arith(.mul, index, factor);
    }

    fn isNumber(t: Type) bool {
        return t.kind == .bigint or t.kind == .decimal;
    }
};

/// What all threads read, and the counter they take work from.
const Plan = struct {
    nodes: []const Node,
    filter: ?NodeIndex,
    keys: []const []const i64,
    aggregates: []const Aggregate,
    rows: usize,
    next_row: std.atomic.Value(usize) = .init(0),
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

/// Groups of one thread. There are no nulls, so one count serves all aggregates.
const Groups = struct {
    arena: Allocator,
    key_count: usize,
    aggregates: []const Aggregate,
    /// Position of a group plus one, or 0 for a free slot.
    slots: []u32,
    hashes: std.ArrayList(u64) = .empty,
    keys: std.ArrayList(i64) = .empty,
    counts: std.ArrayList(i64) = .empty,
    /// The states of a group lie next to each other.
    states: std.ArrayList(i128) = .empty,

    fn init(arena: Allocator, key_count: usize, aggregates: []const Aggregate) !Groups {
        const slots = try arena.alloc(u32, 1024);
        @memset(slots, 0);
        return .{ .arena = arena, .key_count = key_count, .aggregates = aggregates, .slots = slots };
    }

    fn hash(key: []const i64) u64 {
        var h: u64 = 0;
        for (key) |k| {
            const x = @as(u128, h ^ @as(u64, @bitCast(k)) ^ 0x9e3779b97f4a7c15) * 0xd6e8feb86659fd93;
            h = @as(u64, @truncate(x)) ^ @as(u64, @truncate(x >> 64));
        }
        return h;
    }

    fn findOrAdd(g: *Groups, key: []const i64, h: u64) !u32 {
        const mask = g.slots.len - 1;
        var slot = h & mask;
        while (g.slots[slot] != 0) : (slot = (slot + 1) & mask) {
            const group = g.slots[slot] - 1;
            if (g.hashes.items[group] == h and
                std.mem.eql(i64, g.keys.items[group * g.key_count ..][0..g.key_count], key)) return group;
        }
        const group: u32 = @intCast(g.counts.items.len);
        try g.hashes.append(g.arena, h);
        try g.keys.appendSlice(g.arena, key);
        try g.counts.append(g.arena, 0);
        for (g.aggregates) |a| try g.states.append(g.arena, switch (a.func) {
            .count, .sum, .avg => 0,
            .min => std.math.maxInt(i128),
            .max => std.math.minInt(i128),
        });
        g.slots[slot] = group + 1;
        if (g.counts.items.len * 2 > g.slots.len) try g.grow();
        return group;
    }

    fn grow(g: *Groups) !void {
        const slots = try g.arena.alloc(u32, g.slots.len * 4);
        @memset(slots, 0);
        for (g.hashes.items, 1..) |h, position| {
            var slot = h & (slots.len - 1);
            while (slots[slot] != 0) slot = (slot + 1) & (slots.len - 1);
            slots[slot] = @intCast(position);
        }
        g.slots = slots;
    }

    fn merge(g: *Groups, other: *const Groups) !void {
        const width = g.aggregates.len;
        for (other.counts.items, other.hashes.items, 0..) |count, h, from| {
            const to = try g.findOrAdd(other.keys.items[from * g.key_count ..][0..g.key_count], h);
            g.counts.items[to] += count;
            for (g.aggregates, 0..) |a, i| {
                const state = &g.states.items[to * width + i];
                state.* = combine(a.func, state.*, other.states.items[from * width + i]);
            }
        }
    }

    inline fn combine(func: sql.AggregateFn, a: i128, b: i128) i128 {
        return switch (func) {
            .count => 0,
            .sum, .avg => a + b, // fewer than 2^63 values of 64 bits cannot overflow
            .min => @min(a, b),
            .max => @max(a, b),
        };
    }
};

const Worker = struct {
    arena: std.heap.ArenaAllocator,
    plan: *Plan,
    groups: Groups = undefined,
    /// One register per node, so that no expression allocates while it runs.
    registers: [][vector_size]i64 = &.{},
    masks: [][vector_size]bool = &.{},
    overflow: bool = false,
    err: ?Allocator.Error = null,

    fn run(w: *Worker) void {
        w.work() catch |e| {
            w.err = e;
        };
    }

    fn work(w: *Worker) Allocator.Error!void {
        const arena = w.arena.allocator();
        const plan = w.plan;
        w.registers = try arena.alloc([vector_size]i64, plan.nodes.len);
        w.masks = try arena.alloc([vector_size]bool, plan.nodes.len);
        w.groups = try .init(arena, plan.keys.len, plan.aggregates);
        const selection = try arena.create([vector_size]u32);
        while (true) {
            const start = plan.next_row.fetchAdd(morsel_size, .monotonic);
            if (start >= plan.rows) return;
            const end = @min(start + morsel_size, plan.rows);
            var base = start;
            while (base < end) : (base += vector_size) {
                const n = @min(vector_size, end - base);
                var selected: ?[]const u32 = null;
                if (plan.filter) |f| {
                    const mask = w.evalMask(f, base, n);
                    var k: usize = 0;
                    for (mask, 0..) |keep, i| {
                        selection[k] = @intCast(i);
                        k += @intFromBool(keep);
                    }
                    if (k == 0) continue;
                    if (k < n) selected = selection[0..k];
                }
                try w.aggregate(base, n, selected);
            }
        }
    }

    fn aggregate(w: *Worker, base: usize, n: usize, selected: ?[]const u32) !void {
        const g = &w.groups;
        const plan = w.plan;
        const width = plan.aggregates.len;
        const count = if (selected) |s| s.len else n;
        var ids: [vector_size]u32 = undefined;
        if (plan.keys.len == 0) {
            _ = try g.findOrAdd(&.{}, 0);
            g.counts.items[0] += @intCast(count);
        } else {
            var key_buffer: [max_keys]i64 = undefined;
            const key = key_buffer[0..plan.keys.len];
            for (0..count) |i| {
                const row = base + if (selected) |s| s[i] else i;
                for (key, plan.keys) |*k, values| k.* = values[row];
                ids[i] = try g.findOrAdd(key, Groups.hash(key));
                g.counts.items[ids[i]] += 1;
            }
        }
        for (plan.aggregates, 0..) |a, slot| {
            if (a.func == .count) continue;
            const operand = w.eval(a.arg.?, base, n, selected);
            const states = g.states.items;
            switch (operand) {
                inline else => |_, tag| switch (a.func) {
                    inline else => |func| if (plan.keys.len == 0) {
                        var state = states[slot];
                        for (0..count) |i| state = Groups.combine(func, state, operand.at(tag, i));
                        states[slot] = state;
                    } else for (ids[0..count], 0..) |id, i| {
                        const state = &states[id * width + slot];
                        state.* = Groups.combine(func, state.*, operand.at(tag, i));
                    },
                },
            }
        }
    }

    /// Values of the selected rows, without gaps.
    fn eval(w: *Worker, index: NodeIndex, base: usize, n: usize, selected: ?[]const u32) Operand {
        const out = &w.registers[index];
        switch (w.plan.nodes[index].op) {
            .constant => |v| return .{ .constant = v },
            .column => |values| {
                const rows = values[base..][0..n];
                const s = selected orelse return .{ .values = rows };
                for (s, out[0..s.len]) |row, *o| o.* = rows[row];
                return .{ .values = out[0..s.len] };
            },
            .arith => |x| {
                const left = w.eval(x.left, base, n, selected);
                const right = w.eval(x.right, base, n, selected);
                const count = if (selected) |s| s.len else n;
                var overflow: u1 = 0;
                switch (x.op) {
                    inline else => |op| switch (left) {
                        inline else => |_, l| switch (right) {
                            inline else => |_, r| for (out[0..count], 0..) |*o, i| {
                                const a = left.at(l, i);
                                const b = right.at(r, i);
                                const result = switch (op) {
                                    .add => @addWithOverflow(a, b),
                                    .sub => @subWithOverflow(a, b),
                                    .mul => @mulWithOverflow(a, b),
                                };
                                o.* = result[0];
                                overflow |= result[1];
                            },
                        },
                    },
                }
                if (overflow != 0) w.overflow = true;
                return .{ .values = out[0..count] };
            },
            .compare, .logic => unreachable, // the binder keeps conditions out of values
        }
    }

    fn evalMask(w: *Worker, index: NodeIndex, base: usize, n: usize) []const bool {
        const out = w.masks[index][0..n];
        switch (w.plan.nodes[index].op) {
            .compare => |x| {
                const left = w.eval(x.left, base, n, null);
                const right = w.eval(x.right, base, n, null);
                switch (x.op) {
                    inline else => |op| switch (left) {
                        inline else => |_, l| switch (right) {
                            inline else => |_, r| for (out, 0..) |*o, i| {
                                const a = left.at(l, i);
                                const b = right.at(r, i);
                                o.* = switch (op) {
                                    .eq => a == b,
                                    .ne => a != b,
                                    .lt => a < b,
                                    .le => a <= b,
                                    .gt => a > b,
                                    .ge => a >= b,
                                };
                            },
                        },
                    },
                }
            },
            .logic => |x| {
                const left = w.evalMask(x.left, base, n);
                const right = w.evalMask(x.right, base, n);
                if (x.is_and) {
                    for (out, left, right) |*o, a, b| o.* = a and b;
                } else for (out, left, right) |*o, a, b| o.* = a or b;
            },
            else => unreachable, // the binder checked that this is a condition
        }
        return out;
    }
};

const max_keys = 16;

/// The result lives in `arena`, except for strings, which belong to the table.
pub fn select(gpa: Allocator, arena: Allocator, t: *const table.Table, q: sql.Select, threads: usize, diag: *sql.Diagnostic) sql.Error!Result {
    var b: Binder = .{ .arena = arena, .table = t, .diag = diag };

    if (q.group_by.len > max_keys) return diag.fail("GROUP BY supports up to {d} columns", .{max_keys});
    const key_columns = try arena.alloc(usize, q.group_by.len);
    const keys = try arena.alloc([]const i64, q.group_by.len);
    for (q.group_by, key_columns, keys) |name, *index, *values| {
        index.* = try b.column(name);
        values.* = t.columns[index.*].values.items;
    }

    var aggregates: std.ArrayList(Aggregate) = .empty;
    const columns = try arena.alloc(OutputColumn, q.items.len);
    for (q.items, columns) |item, *out| switch (item.expr.*) {
        .column => |name| {
            const index = try b.column(name);
            const key = std.mem.indexOfScalar(usize, key_columns, index) orelse
                return diag.fail("{s} must be in GROUP BY: queries without aggregates are not supported yet", .{name});
            out.* = .{ .name = item.name, .type = t.columns[index].type, .dictionary = t.columns[index].dictionary.keys(), .source = .{ .key = key } };
        },
        .aggregate => |a| {
            var result: Type = .{ .kind = .bigint };
            const arg = if (a.arg) |e| try b.bind(e) else null;
            if (a.func != .count) {
                result = b.typeOf(arg.?);
                const ordered = a.func == .min or a.func == .max;
                if (!Binder.isNumber(result) and !(ordered and result.kind == .date))
                    return diag.fail("{s} of {s} is not supported", .{ @tagName(a.func), @tagName(result.kind) });
                if (a.func == .avg) result.kind = .double;
            }
            out.* = .{ .name = item.name, .type = result, .source = .{ .aggregate = aggregates.items.len } };
            try aggregates.append(arena, .{ .func = a.func, .arg = arg });
        },
        else => return diag.fail("only GROUP BY columns and aggregates can be selected", .{}),
    };

    const filter = if (q.where) |e| try b.bind(e) else null;
    if (filter) |f| if (b.typeOf(f).kind != .boolean) return diag.fail("WHERE needs a condition", .{});

    const order = try arena.alloc(Order.Key, q.order_by.len);
    for (q.order_by, order) |item, *key| {
        const position = switch (item.key) {
            .position => |p| if (p >= 1 and p <= columns.len) p - 1 else return diag.fail("ORDER BY {d} is out of range", .{p}),
            .name => |name| for (columns, 0..) |c, i| {
                if (std.ascii.eqlIgnoreCase(c.name, name)) break i;
            } else return diag.fail("ORDER BY {s} is not in the SELECT list", .{name}),
        };
        key.* = .{ .column = position, .descending = item.descending };
    }

    var plan: Plan = .{ .nodes = b.nodes.items, .filter = filter, .keys = keys, .aggregates = aggregates.items, .rows = t.rows };
    const morsels = std.math.divCeil(usize, t.rows, morsel_size) catch unreachable;
    const workers = try arena.alloc(Worker, std.math.clamp(morsels, 1, @max(threads, 1)));
    for (workers) |*w| w.* = .{ .arena = .init(gpa), .plan = &plan };
    defer for (workers) |*w| w.arena.deinit();
    {
        const handles = try arena.alloc(std.Thread, workers.len - 1);
        var started: usize = 0;
        // With fewer threads than asked for, the ones that did start do all the work.
        for (handles, workers[1..]) |*handle, *w| {
            handle.* = std.Thread.spawn(.{}, Worker.run, .{w}) catch break;
            started += 1;
        }
        workers[0].run();
        for (handles[0..started]) |handle| handle.join();
        for (workers[0 .. started + 1]) |*w| {
            if (w.err) |e| return e;
            if (w.overflow) return diag.fail("a value does not fit in 64 bits", .{});
        }
        for (workers[1 .. started + 1]) |*w| try workers[0].groups.merge(&w.groups);
    }

    const groups = &workers[0].groups;
    if (keys.len == 0) _ = try groups.findOrAdd(&.{}, 0); // one row, even from an empty table
    const rows = try arena.alloc([]Cell, groups.counts.items.len);
    const cells = try arena.alloc(Cell, rows.len * columns.len);
    for (rows, groups.counts.items, 0..) |*row, count, g| {
        row.* = cells[g * columns.len ..][0..columns.len];
        for (row.*, columns) |*cell, c| cell.* = switch (c.source) {
            .key => |k| .{ .integer = groups.keys.items[g * keys.len + k] },
            .aggregate => |a| value: {
                const func = aggregates.items[a].func;
                if (func == .count) break :value .{ .integer = count };
                if (count == 0) break :value .null;
                const state = groups.states.items[g * aggregates.items.len + a];
                if (func != .avg) break :value .{ .integer = state };
                const unit: f64 = @floatFromInt(table.pow10(c.type.scale));
                break :value .{ .double = @as(f64, @floatFromInt(state)) / unit / @as(f64, @floatFromInt(count)) };
            },
        };
    }
    if (order.len > 0) std.mem.sortUnstable([]Cell, rows, Order{ .keys = order, .columns = columns }, Order.lessThan);
    return .{ .columns = columns, .rows = rows[0..@min(rows.len, q.limit orelse rows.len)] };
}

const Order = struct {
    keys: []const Key,
    columns: []const OutputColumn,

    const Key = struct { column: usize, descending: bool };

    fn lessThan(o: Order, a: []Cell, b: []Cell) bool {
        for (o.keys) |key| {
            const order = compare(a[key.column], b[key.column], o.columns[key.column]);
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
