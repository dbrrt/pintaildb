//! Expressions, and how they are computed for a vector of rows at a time.
const std = @import("std");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Type = table.Type;

pub const vector_size = 2048;
/// One bit per row of a vector. Bits after the last row can be anything.
pub const Mask = [vector_size / 64]u64;
pub const NodeIndex = u32;
/// The position of a row that a left join did not find.
pub const absent = std.math.maxInt(u32);

pub const ArithOp = enum { add, sub, mul };
pub const FloatOp = enum { add, sub, mul, div, pow };
/// Functions of a double.
pub const MathOp = enum {
    sqrt,
    cbrt,
    exp,
    ln,
    log10,
    log2,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    sinh,
    cosh,
    tanh,
    asinh,
    acosh,
    atanh,
    cot,
    gamma,
    lgamma,
    /// The next even number away from 0.
    even,
    floor,
    ceil,
    trunc,
    /// To so many digits after the point, or before it if the number is negative.
    round,
    /// To what a FLOAT can be.
    single,

    /// `unit` is a power of ten, for `round`.
    pub inline fn of(comptime op: MathOp, v: f64, unit: f64) f64 {
        return switch (op) {
            .single => @as(f32, @floatCast(v)),
            .sqrt => @sqrt(v),
            .cbrt => std.math.cbrt(v),
            .exp => @exp(v),
            .ln => @log(v),
            .log10 => @log10(v),
            .log2 => @log2(v),
            .sin => @sin(v),
            .cos => @cos(v),
            .tan => @tan(v),
            inline .asin, .acos, .atan, .sinh, .cosh, .tanh, .asinh, .acosh, .atanh => |f| @field(std.math, @tagName(f))(v),
            .cot => 1 / @tan(v),
            .gamma => std.math.gamma(f64, v),
            .lgamma => std.math.lgamma(f64, v),
            .even => result: {
                const up = @ceil(@abs(v));
                break :result std.math.copysign(if (@rem(up, 2) == 0) up else up + 1, v);
            },
            .floor => @floor(v),
            .ceil => @ceil(v),
            .trunc => @trunc(v),
            .round => result: {
                const rounded = if (unit >= 1) @round(v * unit) / unit else @round(v * unit) * (1 / unit);
                break :result if (std.math.isFinite(rounded)) rounded else v;
            },
        };
    }
};
pub const Rounding = enum { half_up, floor, ceil, trunc };
pub const CompareOp = enum { eq, ne, lt, le, gt, ge };
pub const Branch = struct { condition: NodeIndex, value: NodeIndex };
const Pair = struct { left: NodeIndex, right: NodeIndex };

pub const Node = struct {
    type: Type,
    op: Op,
    /// No value lies outside, unless it is a double.
    min: i64 = std.math.minInt(i64),
    max: i64 = std.math.maxInt(i64),
    /// Some value may be out of range, which must be reported.
    can_fail: bool = false,
    nullable: bool = false,
    /// For strings: what the values stand for.
    strings: ?*const table.Strings = null,

    pub const Op = union(enum) {
        column: struct { relation: u32, index: u32 },
        constant: i64,
        null,
        arith: struct { op: ArithOp, left: NodeIndex, right: NodeIndex, checked: bool },
        float: struct { op: FloatOp, left: NodeIndex, right: NodeIndex },
        /// Whole division, or what it leaves. NULL if the right side is 0.
        divide: struct { rest: bool, left: NodeIndex, right: NodeIndex },
        /// Divides an integer by a power of ten.
        to_double: struct { arg: NodeIndex, scale: u8 },
        math: struct { op: MathOp, unit: f64, arg: NodeIndex },
        /// Drops digits. `half_up` is half away from zero.
        round: struct { arg: NodeIndex, divisor: i64, mode: Rounding = .half_up },
        /// Something from a date or a timestamp.
        time: struct { what: table.TimeChange, is_date: bool, arg: NodeIndex },
        /// Replaces the codes of strings. -1 equals no string.
        map: struct { arg: NodeIndex, codes: []const i32 },
        /// A number, date or boolean for each string. What is not one is NULL, or an error.
        parse: struct { arg: NodeIndex, values: []const i64, valid: []const u64, strict: bool, problem: ?[]const u8 = null },
        /// The same integer. Outside of these it is NULL, or an error.
        limit: struct { arg: NodeIndex, min: i64, max: i64, strict: bool, problem: ?[]const u8 = null },
        /// A double times `unit`, rounded to an integer.
        from_double: struct { arg: NodeIndex, unit: f64, half_even: bool, min: i64, max: i64, strict: bool },
        case: struct { branches: []const Branch, otherwise: NodeIndex },
        /// The value of a condition: 0 or 1.
        flag: NodeIndex,

        // From here on, conditions.
        compare: struct { op: CompareOp, left: NodeIndex, right: NodeIndex, double: bool },
        /// One bit for each string.
        lookup: struct { arg: NodeIndex, bits: []const u64 },
        both: Pair,
        either: Pair,
        not: NodeIndex,
        is_null: NodeIndex,
        /// Whether a boolean value is true.
        truth: NodeIndex,
    };

    /// Constants and NULL are values and conditions.
    pub fn isCondition(n: Node) bool {
        return switch (n.op) {
            .compare, .lookup, .both, .either, .not, .is_null, .truth => true,
            .constant, .null => n.type.kind == .boolean,
            else => false,
        };
    }

    /// Calls `f` for each node that this one is computed from.
    pub fn eachInput(n: Node, context: anytype, comptime f: fn (@TypeOf(context), NodeIndex) void) void {
        switch (n.op) {
            .column, .constant, .null => {},
            inline .arith, .float, .divide, .compare, .both, .either => |x| {
                f(context, x.left);
                f(context, x.right);
            },
            inline .to_double, .math, .round, .time, .map, .parse, .limit, .from_double, .lookup => |x| f(context, x.arg),
            .case => |x| {
                for (x.branches) |b| {
                    f(context, b.condition);
                    f(context, b.value);
                }
                f(context, x.otherwise);
            },
            .flag, .not, .is_null, .truth => |x| f(context, x),
        }
    }
};

/// Where the columns of a query come from.
pub const Relation = struct {
    columns: []const table.Column,
    rows: usize,
    /// Rows can be absent, after a left join.
    optional: bool = false,
};

pub const Batch = struct {
    n: usize,
    /// If set, the batch is the rows of relation 0 from here on, without gaps.
    dense: ?usize = null,
    /// For each relation, the positions of its rows.
    ids: [][vector_size]u32,
};

pub const Operand = struct {
    /// Undefined for constants.
    values: []const i64 = &.{},
    constant: ?i64 = null,
    /// Null if no row is NULL.
    valid: ?*const Mask = null,
};

pub const Truth = struct {
    /// Bits of rows for which the condition is true. Never set where `valid` is not.
    set: *const Mask,
    /// Bits of rows for which it is true or false. Null if that is all of them.
    valid: ?*const Mask = null,
};

const none: Mask = @splat(0);
const all: Mask = @splat(std.math.maxInt(u64));

pub fn bit(mask: *const Mask, i: usize) bool {
    return mask[i / 64] >> @intCast(i % 64) & 1 != 0;
}

/// Positions of the first `n` bits that are set.
pub fn positions(mask: *const Mask, n: usize, out: *[vector_size]u32) usize {
    var k: usize = 0;
    for (mask[0..table.bitWords(n)], 0..) |word, i| {
        var bits = word;
        if (n - i * 64 < 64) bits &= (@as(u64, 1) << @intCast(n - i * 64)) - 1;
        while (bits != 0) : (bits &= bits - 1) {
            out[k] = @intCast(i * 64 + @ctz(bits));
            k += 1;
        }
    }
    return k;
}

pub fn fromDouble(v: f64, half_even: bool, min: i64, max: i64) ?i64 {
    var rounded = @round(v);
    if (half_even and @abs(v - @trunc(v)) == 0.5) rounded = 2 * @round(v / 2);
    if (!(rounded >= -0x1p63 and rounded < 0x1p63)) return null;
    const result: i64 = @intFromFloat(rounded);
    return if (result >= min and result <= max) result else null;
}

/// Drops digits. Not for `half_up`.
pub fn roundTo(mode: Rounding, v: i64, divisor: i64) i64 {
    return switch (mode) {
        .half_up => unreachable,
        .floor => @divFloor(v, divisor),
        .ceil => @divFloor(v, divisor) + @intFromBool(@mod(v, divisor) != 0),
        .trunc => @divTrunc(v, divisor),
    };
}

pub fn asDouble(v: i64) f64 {
    return @bitCast(v);
}

/// Computes the nodes of one thread. Each node has registers of its own, so nothing allocates
/// after `init`.
pub const Machine = struct {
    nodes: []const Node,
    relations: []const Relation,
    registers: [][vector_size]i64,
    valids: []Mask,
    masks: []Mask,
    /// What is known already for the current batch.
    ready: []?Operand,
    ready_masks: []?Truth,
    /// For nodes that can fail: the rows for which there is no value. That is only an error if
    /// somebody needs the value, and not if CASE, AND or OR pass it over.
    fails: []Mask,
    /// The last node with such a row, and whether one was needed.
    failing: NodeIndex = 0,
    failed: bool = false,

    pub fn init(arena: Allocator, nodes: []const Node, relations: []const Relation) Allocator.Error!Machine {
        const m: Machine = .{
            .nodes = nodes,
            .relations = relations,
            .registers = try arena.alloc([vector_size]i64, nodes.len),
            .valids = try arena.alloc(Mask, nodes.len),
            .masks = try arena.alloc(Mask, nodes.len),
            .ready = try arena.alloc(?Operand, nodes.len),
            .ready_masks = try arena.alloc(?Truth, nodes.len),
            .fails = try arena.alloc(Mask, nodes.len),
        };
        return m;
    }

    /// Must be called before a different batch is used.
    pub fn reset(m: *Machine) void {
        @memset(m.ready, null);
        @memset(m.ready_masks, null);
    }

    /// Computes a value that is needed for all rows.
    pub fn eval(m: *Machine, index: NodeIndex, b: *const Batch) Operand {
        const result = m.get(index, b);
        m.need(index, b.n);
        return result;
    }

    fn get(m: *Machine, index: NodeIndex, b: *const Batch) Operand {
        if (m.ready[index]) |operand| return operand;
        if (m.nodes[index].can_fail) m.fails[index] = none;
        const result = m.compute(index, b);
        m.ready[index] = result;
        if (m.nodes[index].can_fail) m.passFails(index);
        return result;
    }

    /// Notes an error if some row of a batch has no value.
    fn need(m: *Machine, index: NodeIndex, n: usize) void {
        if (!m.nodes[index].can_fail or m.failed) return;
        for (m.fails[index][0..table.bitWords(n)], 0..) |word, i| {
            const rows = n - i * 64;
            m.failed = m.failed or word << @intCast(64 -| rows) != 0;
        }
    }

    fn fail(m: *Machine, index: NodeIndex, row: usize) void {
        m.fails[index][row / 64] |= @as(u64, 1) << @intCast(row % 64);
        m.failing = index;
    }

    fn failsOf(m: *const Machine, index: NodeIndex) *const Mask {
        return if (m.nodes[index].can_fail) &m.fails[index] else &none;
    }

    /// Adds the failures of what a node is computed from, where they matter.
    fn passFails(m: *Machine, index: NodeIndex) void {
        const out = &m.fails[index];
        switch (m.nodes[index].op) {
            .case => |x| {
                out.* = m.failsOf(x.otherwise).*;
                var i = x.branches.len;
                while (i > 0) {
                    i -= 1;
                    const branch = x.branches[i];
                    for (out, m.ready_masks[branch.condition].?.set, m.failsOf(branch.value), m.failsOf(branch.condition)) |*o, s, v, c|
                        o.* = (s & v) | (~s & o.*) | c;
                }
            },
            inline .both, .either => |x, tag| {
                const l = m.ready_masks[x.left].?;
                const r = m.ready_masks[x.right].?;
                for (out, l.set, r.set, l.valid orelse &all, r.valid orelse &all, m.failsOf(x.left), m.failsOf(x.right)) |*o, p, q, pv, qv, pf, qf| {
                    // The rows for which one side decides on its own.
                    const left = if (tag == .both) pv & ~p & ~pf else p & ~pf;
                    const right = if (tag == .both) qv & ~q & ~qf else q & ~qf;
                    o.* = (pf & ~right) | (qf & ~left);
                }
            },
            else => {
                const Context = struct { m: *Machine, out: *Mask };
                m.nodes[index].eachInput(Context{ .m = m, .out = out }, struct {
                    fn add(c: Context, input: NodeIndex) void {
                        if (c.m.nodes[input].can_fail) for (c.out, &c.m.fails[input]) |*o, f| {
                            o.* |= f;
                        };
                    }
                }.add);
            },
        }
    }

    fn compute(m: *Machine, index: NodeIndex, b: *const Batch) Operand {
        const n = b.n;
        const node = m.nodes[index];
        const out = m.registers[index][0..n];
        const valid = &m.valids[index];
        switch (node.op) {
            .constant => |v| return .{ .constant = v },
            .null => return .{ .constant = 0, .valid = &none },
            .column => |c| {
                const r = m.relations[c.relation];
                const column = &r.columns[c.index];
                m.gather(c.relation, column, b, out);
                return .{ .values = out, .valid = if (node.nullable) gatherValid(c.relation, column, b, valid) else null };
            },
            .arith => |x| {
                const l = m.get(x.left, b);
                const r = m.get(x.right, b);
                const v = merge(l.valid, r.valid, valid);
                switch (x.op) {
                    inline else => |op| if (x.checked) {
                        for (out, 0..) |*o, i| {
                            const p = l.constant orelse l.values[i];
                            const q = r.constant orelse r.values[i];
                            const res = switch (op) {
                                .add => @addWithOverflow(p, q),
                                .sub => @subWithOverflow(p, q),
                                .mul => @mulWithOverflow(p, q),
                            };
                            o.* = res[0];
                            if (res[1] != 0 and (v == null or bit(v.?, i))) m.fail(index, i);
                        }
                    } else each(i64, out, l, r, struct {
                        inline fn f(p: i64, q: i64) i64 {
                            return switch (op) {
                                .add => p +% q,
                                .sub => p -% q,
                                .mul => p *% q,
                            };
                        }
                    }.f),
                }
                return .{ .values = out, .valid = v };
            },
            .float => |x| {
                const l = m.get(x.left, b);
                const r = m.get(x.right, b);
                switch (x.op) {
                    inline else => |op| each(i64, out, l, r, struct {
                        inline fn f(p: i64, q: i64) i64 {
                            const a = asDouble(p);
                            const c = asDouble(q);
                            return @bitCast(switch (op) {
                                .add => a + c,
                                .sub => a - c,
                                .mul => a * c,
                                .div => a / c,
                                .pow => std.math.pow(f64, a, c),
                            } + 0.0); // so that -0 and 0 are the same key
                        }
                    }.f),
                }
                return .{ .values = out, .valid = merge(l.valid, r.valid, valid) };
            },
            .divide => |x| {
                const l = m.get(x.left, b);
                const r = m.get(x.right, b);
                const before = merge(l.valid, r.valid, valid);
                if (before != &valid.*) valid.* = if (before) |v| v.* else all;
                for (out, 0..) |*o, i| {
                    const p = l.constant orelse l.values[i];
                    const q = r.constant orelse r.values[i];
                    o.* = 0;
                    if (q == 0) {
                        valid[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
                    } else if (q == -1) { // the only way to overflow
                        if (x.rest) continue;
                        const negated = @subWithOverflow(@as(i64, 0), p);
                        o.* = negated[0];
                        if (negated[1] != 0 and bit(valid, i)) m.fail(index, i);
                    } else o.* = if (x.rest) @rem(p, q) else @divTrunc(p, q);
                }
                return .{ .values = out, .valid = if (node.nullable) valid else null };
            },
            .to_double => |x| {
                const a = m.get(x.arg, b);
                const unit: f64 = @floatFromInt(table.pow10(x.scale));
                for (out, 0..) |*o, i| o.* = @bitCast(@as(f64, @floatFromInt(a.constant orelse a.values[i])) / unit);
                return .{ .values = out, .valid = a.valid };
            },
            .math => |x| {
                const a = m.get(x.arg, b);
                switch (x.op) {
                    inline else => |op| for (out, 0..) |*o, i| {
                        o.* = @bitCast(op.of(asDouble(a.constant orelse a.values[i]), x.unit) + 0.0);
                    },
                }
                return .{ .values = out, .valid = a.valid };
            },
            .round => |x| {
                const a = m.get(x.arg, b);
                if (x.mode != .half_up) {
                    for (out, 0..) |*o, i| o.* = roundTo(x.mode, a.constant orelse a.values[i], x.divisor);
                } else for (out, 0..) |*o, i| {
                    const v = a.constant orelse a.values[i];
                    const half = @divTrunc(x.divisor, 2);
                    o.* = @divTrunc(v, x.divisor);
                    const rest = @rem(v, x.divisor);
                    if (rest >= half and rest > 0) o.* += 1;
                    if (rest <= -half and rest < 0) o.* -= 1;
                }
                return .{ .values = out, .valid = a.valid };
            },
            inline .parse, .limit, .from_double => |x, op| {
                const a = m.get(x.arg, b);
                valid.* = if (a.valid) |v| v.* else all;
                for (out, 0..) |*o, i| {
                    const v = a.constant orelse a.values[i];
                    const result: ?i64 = switch (op) {
                        .parse => if (x.values.len > 0 and table.getBit(x.valid, @intCast(v))) x.values[@intCast(v)] else null,
                        .limit => if (v >= x.min and v <= x.max) v else null,
                        .from_double => fromDouble(asDouble(v) * x.unit, x.half_even, x.min, x.max),
                        else => unreachable,
                    };
                    o.* = result orelse 0;
                    if (result == null and bit(valid, i)) {
                        if (x.strict) m.fail(index, i);
                        valid[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
                    }
                }
                return .{ .values = out, .valid = if (node.nullable) valid else null };
            },
            .time => |x| {
                const a = m.get(x.arg, b);
                switch (x.what) {
                    inline .part, .count, .truncate => |unit, what| switch (unit) {
                        inline else => |u| for (out, 0..) |*o, i| {
                            o.* = table.changeTime(what, u, 0, x.is_date, a.constant orelse a.values[i]);
                        },
                    },
                    .add_months => |months| for (out, 0..) |*o, i| {
                        o.* = table.changeTime(.add_months, .day, months, x.is_date, a.constant orelse a.values[i]);
                    },
                    inline else => |_, what| for (out, 0..) |*o, i| {
                        o.* = table.changeTime(what, .day, 0, x.is_date, a.constant orelse a.values[i]);
                    },
                }
                return .{ .values = out, .valid = a.valid };
            },
            .map => |x| {
                const a = m.get(x.arg, b);
                for (out, 0..) |*o, i| {
                    const code = a.constant orelse a.values[i];
                    o.* = if (x.codes.len == 0) -1 else x.codes[@intCast(code)];
                }
                return .{ .values = out, .valid = a.valid };
            },
            .case => |x| {
                const otherwise = m.get(x.otherwise, b);
                if (otherwise.constant) |c| @memset(out, c) else @memcpy(out, otherwise.values[0..n]);
                valid.* = if (otherwise.valid) |v| v.* else all;
                var i = x.branches.len;
                while (i > 0) {
                    i -= 1;
                    const set = m.check(x.branches[i].condition, b).set;
                    const value = m.get(x.branches[i].value, b);
                    for (out, 0..) |*o, k| {
                        const v = value.constant orelse value.values[k];
                        o.* = if (bit(set, k)) v else o.*;
                    }
                    for (valid, set, if (value.valid) |v| v else &all) |*to, s, v| to.* = (s & v) | (~s & to.*);
                }
                return .{ .values = out, .valid = if (node.nullable) valid else null };
            },
            .flag => |arg| {
                const t = m.check(arg, b);
                for (out, 0..) |*o, i| o.* = @intFromBool(bit(t.set, i));
                return .{ .values = out, .valid = t.valid };
            },
            else => unreachable, // conditions are values only through `flag`
        }
    }

    inline fn each(comptime T: type, out: []T, l: Operand, r: Operand, comptime f: anytype) void {
        if (l.constant) |a| {
            if (r.constant) |b| return @memset(out, f(a, b));
            for (out, r.values[0..out.len]) |*o, b| o.* = f(a, b);
        } else if (r.constant) |b| {
            for (out, l.values[0..out.len]) |*o, a| o.* = f(a, b);
        } else for (out, l.values[0..out.len], r.values[0..out.len]) |*o, a, b| {
            o.* = f(a, b);
        }
    }

    fn merge(a: ?*const Mask, b: ?*const Mask, out: *Mask) ?*const Mask {
        const x = a orelse return b;
        const y = b orelse return a;
        for (out, x, y) |*o, p, q| o.* = p & q;
        return out;
    }

    fn gather(m: *const Machine, relation: u32, column: *const table.Column, b: *const Batch, out: []i64) void {
        switch (column.values) {
            inline else => |items| {
                if (relation == 0) if (b.dense) |base| {
                    for (out, items[base..][0..out.len]) |*o, v| o.* = v;
                    return;
                };
                const ids = b.ids[relation][0..out.len];
                if (m.relations[relation].optional) {
                    for (out, ids) |*o, id| o.* = if (id == absent) column.min else items[id];
                } else for (out, ids) |*o, id| o.* = items[id];
            },
        }
    }

    fn gatherValid(relation: u32, column: *const table.Column, b: *const Batch, out: *Mask) *const Mask {
        if (relation == 0) if (b.dense) |base| {
            const bits = column.valid orelse return &all;
            const words = table.bitWords(b.n);
            @memcpy(out[0..words], bits[base / 64 ..][0..words]);
            return out;
        };
        @memset(out, 0);
        for (b.ids[relation][0..b.n], 0..) |id, i| {
            const valid = id != absent and (column.valid == null or table.getBit(column.valid.?, id));
            out[i / 64] |= @as(u64, @intFromBool(valid)) << @intCast(i % 64);
        }
        return out;
    }

    /// Computes a condition.
    pub fn test_(m: *Machine, index: NodeIndex, b: *const Batch) Truth {
        const result = m.check(index, b);
        m.need(index, b.n);
        return result;
    }

    fn check(m: *Machine, index: NodeIndex, b: *const Batch) Truth {
        if (m.ready_masks[index]) |t| return t;
        if (m.nodes[index].can_fail) m.fails[index] = none;
        const result = m.decide(index, b);
        m.ready_masks[index] = result;
        if (m.nodes[index].can_fail) m.passFails(index);
        return result;
    }

    fn decide(m: *Machine, index: NodeIndex, b: *const Batch) Truth {
        const n = b.n;
        const out = &m.masks[index];
        const valid = &m.valids[index];
        switch (m.nodes[index].op) {
            .constant => |v| return .{ .set = if (v != 0) &all else &none },
            .null => return .{ .set = &none, .valid = &none },
            .compare => |x| {
                const left = m.nodes[x.left];
                const right = m.nodes[x.right];
                if (!x.double and left.op == .column and left.op.column.relation == 0 and b.dense != null and right.op == .constant) {
                    // Compares in the width of the column, if the constant fits.
                    const column = &m.relations[0].columns[left.op.column.index];
                    switch (column.values) {
                        inline else => |items| {
                            const T = std.meta.Elem(@TypeOf(items));
                            if (std.math.cast(T, right.op.constant)) |c| {
                                compareInto(T, x.op, items[b.dense.?..][0..n], c, out);
                                return limit(out, if (left.nullable) gatherValid(0, column, b, valid) else null);
                            }
                        },
                    }
                }
                const l = m.get(x.left, b);
                const r = m.get(x.right, b);
                if (l.constant) |c| @memset(m.registers[x.left][0..n], c);
                const values: []const i64 = if (l.constant != null) m.registers[x.left][0..n] else l.values[0..n];
                if (x.double) {
                    const a: []const f64 = @ptrCast(values);
                    if (r.constant) |c| compareInto(f64, x.op, a, asDouble(c), out) else compareInto(f64, x.op, a, @as([]const f64, @ptrCast(r.values[0..n])), out);
                } else if (r.constant) |c| {
                    compareInto(i64, x.op, values, c, out);
                } else compareInto(i64, x.op, values, r.values[0..n], out);
                return limit(out, merge(l.valid, r.valid, valid));
            },
            .lookup => |x| {
                const a = m.get(x.arg, b);
                @memset(out, 0);
                for (0..n) |i| {
                    const code: usize = @intCast(a.constant orelse a.values[i]);
                    const set = code / 64 < x.bits.len and table.getBit(x.bits, code);
                    out[i / 64] |= @as(u64, @intFromBool(set)) << @intCast(i % 64);
                }
                return limit(out, a.valid);
            },
            .both => |x| {
                const l = m.check(x.left, b);
                const r = m.check(x.right, b);
                for (out, l.set, r.set) |*o, p, q| o.* = p & q;
                if (l.valid == null and r.valid == null) return .{ .set = out };
                // Known if both sides are, or if one is false.
                const lv = l.valid orelse &all;
                const rv = r.valid orelse &all;
                for (valid, l.set, r.set, lv, rv) |*o, p, q, pv, qv| o.* = (pv & qv) | (pv & ~p) | (qv & ~q);
                return .{ .set = out, .valid = valid };
            },
            .either => |x| {
                const l = m.check(x.left, b);
                const r = m.check(x.right, b);
                for (out, l.set, r.set) |*o, p, q| o.* = p | q;
                if (l.valid == null and r.valid == null) return .{ .set = out };
                const lv = l.valid orelse &all;
                const rv = r.valid orelse &all;
                for (valid, out, lv, rv) |*o, t, pv, qv| o.* = (pv & qv) | t;
                return .{ .set = out, .valid = valid };
            },
            .not => |arg| {
                const a = m.check(arg, b);
                for (out, a.set, a.valid orelse &all) |*o, p, v| o.* = ~p & v;
                return .{ .set = out, .valid = a.valid };
            },
            .is_null => |arg| {
                const v = if (m.nodes[arg].isCondition()) m.check(arg, b).valid else m.get(arg, b).valid;
                for (out, v orelse &all) |*o, p| o.* = ~p;
                return .{ .set = out };
            },
            .truth => |arg| {
                const a = m.get(arg, b);
                compareConstant(a, n, out);
                return limit(out, a.valid);
            },
            else => unreachable, // the binder keeps values out of conditions
        }
    }

    fn compareConstant(a: Operand, n: usize, out: *Mask) void {
        if (a.constant) |c| {
            out.* = if (c != 0) all else none;
        } else compareInto(i64, .ne, a.values[0..n], @as(i64, 0), out);
    }

    fn limit(set: *Mask, valid: ?*const Mask) Truth {
        if (valid) |v| for (set, v) |*s, x| {
            s.* &= x;
        };
        return .{ .set = set, .valid = valid };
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
};
