//! Aggregates that read all values of a group again, instead of keeping a small state for each
//! group. They also are what window functions use for frames that have no quicker way.
const std = @import("std");
const boxed = @import("boxed.zig");
const kinds = @import("kind.zig");
const functions = @import("function.zig");
const table = @import("table.zig");
const vector = @import("vector.zig");
const Allocator = std.mem.Allocator;
const Column = table.Column;
const Context = functions.Context;
const Value = functions.Value;
const Error = functions.Error;

pub const Input = struct {
    /// The rows of the group, in the order that the aggregate asks for.
    ids: []const u32,
    args: []const *const Column,
    filter: ?*const Column = null,
    /// Counts equal values of the first argument once.
    distinct: bool = false,
    /// Which quantile.
    fraction: f64 = 0.5,
    /// Counts from the largest value.
    descending: bool = false,
    /// For a list of quantiles.
    fractions: []const f64 = &.{},
    /// How many values the list of the result has at most.
    most: usize = 0,
    separator: []const u8 = ",",
    nulls: bool = false,
};

pub const Function = struct {
    name: []const u8,
    /// How many arguments vary by row.
    args: u8 = 1,
    gives: enum {
        same,
        double,
        int,
        text,
        middle,
        /// A number of 128 bits, as bytes.
        wide,
        /// A list of the values.
        list,
        /// A list with a middle value for each quantile.
        middles,
        /// How often there is each value.
        map,
        /// New bytes of the type that the values have.
        own,
    } = .double,
    /// NULLs are values too.
    nulls: bool = false,
    /// Which argument is compared, so that strings need codes in order.
    compares: ?usize = null,
    /// Which arguments are any numbers, or only whole ones.
    needs: enum { any, number, whole } = .number,
    /// A constant after the arguments.
    constant: enum { none, separator, fraction, fractions, number } = .none,
    run: *const fn (*Context, *const Input) Error!Value,

    pub fn givesText(f: *const Function) bool {
        return f.gives == .text or f.gives == .wide or f.gives == .list or f.gives == .middles or f.gives == .map or f.gives == .own;
    }
};

/// The place in the list.
pub fn find(name: []const u8) ?usize {
    const other = .{
        .{ "arbitrary", "first" },               .{ "max_by", "arg_max" },                .{ "min_by", "arg_min" },                   .{ "argmax", "arg_max" },         .{ "argmin", "arg_min" },
        .{ "array_agg", "list" },                .{ "group_concat", "string_agg" },       .{ "listagg", "string_agg" },               .{ "quantile", "quantile_disc" }, .{ "geometric_mean", "geomean" },
        .{ "percentile_cont", "quantile_cont" }, .{ "percentile_disc", "quantile_disc" }, .{ "favg", "avg" },                         .{ "fsum", "fsum" },              .{ "kahan_sum", "fsum" },
        .{ "sumkahan", "fsum" },                 .{ "wavg", "weighted_avg" },             .{ "reservoir_quantile", "quantile_disc" },
    };
    var wanted = name;
    inline for (other) |o| if (std.ascii.eqlIgnoreCase(name, o[0])) {
        wanted = o[1];
    };
    for (&list, 0..) |*f, i| if (std.ascii.eqlIgnoreCase(f.name, wanted)) return i;
    return null;
}

pub const list = [_]Function{
    .{ .name = "any_value", .gives = .same, .needs = .any, .run = first },
    .{ .name = "first", .gives = .same, .needs = .any, .nulls = true, .run = first },
    .{ .name = "last", .gives = .same, .needs = .any, .nulls = true, .run = last },
    .{ .name = "arg_max", .args = 2, .gives = .same, .needs = .any, .compares = 1, .run = argMax },
    .{ .name = "arg_min", .args = 2, .gives = .same, .needs = .any, .compares = 1, .run = argMin },
    .{ .name = "mode", .gives = .same, .needs = .any, .run = mode },
    .{ .name = "median", .gives = .middle, .needs = .any, .compares = 0, .run = middle },
    .{ .name = "quantile_cont", .gives = .middle, .needs = .any, .compares = 0, .constant = .fraction, .run = middle },
    .{ .name = "quantile_disc", .gives = .same, .needs = .any, .compares = 0, .constant = .fraction, .run = quantile },
    .{ .name = "approx_quantile", .gives = .same, .needs = .any, .compares = 0, .constant = .fraction, .run = nearest },
    .{ .name = "approx_top_k", .gives = .list, .needs = .any, .constant = .number, .run = mostFrequent },
    .{ .name = "histogram", .gives = .map, .needs = .any, .compares = 0, .run = histogram },
    .{ .name = "weighted_avg", .args = 2, .run = weighted },
    // What the names without the zero stand for if they get a list, or a number of values.
    // The same for values of more than 64 bits.
    .{ .name = "\x00median_double", .gives = .double, .needs = .any, .compares = 0, .run = middle },
    .{ .name = "\x00median_own", .gives = .own, .needs = .any, .compares = 0, .run = middle },
    .{ .name = "\x00quantile_cont_double", .gives = .double, .needs = .any, .compares = 0, .constant = .fraction, .run = middle },
    .{ .name = "\x00quantile_cont_own", .gives = .own, .needs = .any, .compares = 0, .constant = .fraction, .run = middle },
    .{ .name = "\x00quantile_cont", .gives = .middles, .needs = .any, .compares = 0, .constant = .fractions, .run = eachQuantile(middle) },
    .{ .name = "\x00quantile_disc", .gives = .list, .needs = .any, .compares = 0, .constant = .fractions, .run = eachQuantile(quantile) },
    .{ .name = "\x00approx_quantile", .gives = .list, .needs = .any, .compares = 0, .constant = .fractions, .run = eachQuantile(nearest) },
    .{ .name = "\x00max", .gives = .list, .needs = .any, .compares = 0, .constant = .number, .run = several(0, .gt) },
    .{ .name = "\x00min", .gives = .list, .needs = .any, .compares = 0, .constant = .number, .run = several(0, .lt) },
    .{ .name = "\x00arg_max", .args = 2, .gives = .list, .needs = .any, .compares = 1, .constant = .number, .run = several(1, .gt) },
    .{ .name = "\x00arg_min", .args = 2, .gives = .list, .needs = .any, .compares = 1, .constant = .number, .run = several(1, .lt) },
    .{ .name = "string_agg", .gives = .text, .needs = .any, .constant = .separator, .run = join },
    .{ .name = "list", .gives = .list, .needs = .any, .nulls = true, .run = listAll },
    .{ .name = "product", .run = product },
    .{ .name = "geomean", .run = geomean },
    .{ .name = "bit_and", .gives = .same, .needs = .whole, .run = bitAnd },
    .{ .name = "bit_or", .gives = .same, .needs = .whole, .run = bitOr },
    .{ .name = "bit_xor", .gives = .same, .needs = .whole, .run = bitXor },
    // Of BIT and wide numbers.
    .{ .name = "bytes_and", .gives = .own, .needs = .any, .run = ofBytes("bits_and") },
    .{ .name = "bytes_or", .gives = .own, .needs = .any, .run = ofBytes("bits_or") },
    .{ .name = "bytes_xor", .gives = .own, .needs = .any, .run = ofBytes("xor") },
    .{ .name = "mad", .gives = .middle, .compares = 0, .run = mad },
    .{ .name = "entropy", .needs = .any, .run = entropy },
    .{ .name = "skewness", .run = skewness },
    .{ .name = "kurtosis", .run = kurtosis },
    .{ .name = "kurtosis_pop", .run = kurtosisPop },
    .{ .name = "sem", .run = spread(.sem) },
    .{ .name = "stddev_samp", .run = spread(.stddev_samp) },
    .{ .name = "stddev_pop", .run = spread(.stddev_pop) },
    .{ .name = "var_samp", .run = spread(.var_samp) },
    .{ .name = "var_pop", .run = spread(.var_pop) },
    .{ .name = "covar_pop", .args = 2, .run = pairs(.covar_pop) },
    .{ .name = "covar_samp", .args = 2, .run = pairs(.covar_samp) },
    .{ .name = "corr", .args = 2, .run = pairs(.corr) },
    .{ .name = "regr_count", .args = 2, .gives = .int, .run = pairs(.count) },
    .{ .name = "regr_avgx", .args = 2, .run = pairs(.avgx) },
    .{ .name = "regr_avgy", .args = 2, .run = pairs(.avgy) },
    .{ .name = "regr_sxx", .args = 2, .run = pairs(.sxx) },
    .{ .name = "regr_syy", .args = 2, .run = pairs(.syy) },
    .{ .name = "regr_sxy", .args = 2, .run = pairs(.sxy) },
    .{ .name = "regr_slope", .args = 2, .run = pairs(.slope) },
    .{ .name = "regr_intercept", .args = 2, .run = pairs(.intercept) },
    .{ .name = "regr_r2", .args = 2, .run = pairs(.r2) },
    .{ .name = "fsum", .run = fsum },
    // For frames in window functions.
    .{ .name = "count", .gives = .int, .needs = .any, .run = count },
    .{ .name = "sum", .gives = .same, .run = sum },
    .{ .name = "wide_sum", .gives = .wide, .run = wideSum },
    .{ .name = "big_sum", .gives = .own, .run = bigSum },
    .{ .name = "avg", .run = avg },
    .{ .name = "min", .gives = .same, .needs = .any, .compares = 0, .run = min },
    .{ .name = "max", .gives = .same, .needs = .any, .compares = 0, .run = max },
};

/// The rows that count.
const Rows = struct {
    in: *const Input,
    at: usize = 0,
    seen: std.AutoHashMapUnmanaged(i64, void) = .empty,

    fn next(r: *Rows, c: *Context) Allocator.Error!?u32 {
        rows: while (r.at < r.in.ids.len) {
            const id = r.in.ids[r.at];
            r.at += 1;
            if (r.in.filter) |f| if (!valid(f, id) or raw(f, id) == 0) continue;
            if (!r.in.nulls) for (r.in.args) |a| if (!valid(a, id)) continue :rows;
            if (r.in.distinct and r.in.args.len > 0) {
                if ((try r.seen.getOrPut(c.arena, raw(r.in.args[0], id))).found_existing) continue;
            }
            return id;
        }
        return null;
    }
};

fn valid(c: *const Column, id: u32) bool {
    return c.valid == null or table.getBit(c.valid.?, id);
}

fn raw(c: *const Column, id: u32) i64 {
    return switch (c.values) {
        inline else => |items| items[id],
    };
}

fn number(c: *const Column, id: u32) f64 {
    const v = raw(c, id);
    if (c.type.kind == .double) return vector.asDouble(v);
    return @as(f64, @floatFromInt(v)) / @as(f64, @floatFromInt(table.pow10(c.type.scale)));
}

/// NaN is the largest.
fn order(double: bool, a: i64, b: i64) std.math.Order {
    if (!double) return std.math.order(a, b);
    const x = vector.asDouble(a);
    const y = vector.asDouble(b);
    if (std.math.isNan(x) or std.math.isNan(y)) return std.math.order(@intFromBool(std.math.isNan(x)), @intFromBool(std.math.isNan(y)));
    return std.math.order(x, y);
}

fn first(c: *Context, in: *const Input) Error!Value {
    var rows: Rows = .{ .in = in };
    const id = try rows.next(c) orelse return .null;
    return if (valid(in.args[0], id)) .{ .int = raw(in.args[0], id) } else .null;
}

fn last(c: *Context, in: *const Input) Error!Value {
    var rows: Rows = .{ .in = in };
    var found: ?u32 = null;
    while (try rows.next(c)) |id| found = id;
    const id = found orelse return .null;
    return if (valid(in.args[0], id)) .{ .int = raw(in.args[0], id) } else .null;
}

fn best(c: *Context, in: *const Input, by: *const Column, wanted: std.math.Order) Error!Value {
    var rows: Rows = .{ .in = in };
    var found = try rows.next(c) orelse return .null;
    while (try rows.next(c)) |id| {
        if (order(by.type.kind == .double, raw(by, id), raw(by, found)) == wanted) found = id;
    }
    return .{ .int = raw(in.args[0], found) };
}

fn argMax(c: *Context, in: *const Input) Error!Value {
    return best(c, in, in.args[1], .gt);
}
fn argMin(c: *Context, in: *const Input) Error!Value {
    return best(c, in, in.args[1], .lt);
}
fn max(c: *Context, in: *const Input) Error!Value {
    return best(c, in, in.args[0], .gt);
}
fn min(c: *Context, in: *const Input) Error!Value {
    return best(c, in, in.args[0], .lt);
}

/// How often there is each value, in the order in which they come.
fn frequencies(c: *Context, in: *const Input) Error!std.AutoArrayHashMapUnmanaged(i64, u32) {
    var map: std.AutoArrayHashMapUnmanaged(i64, u32) = .empty;
    var rows: Rows = .{ .in = in };
    while (try rows.next(c)) |id| {
        const e = try map.getOrPutValue(c.arena, raw(in.args[0], id), 0);
        e.value_ptr.* += 1;
    }
    return map;
}

fn mode(c: *Context, in: *const Input) Error!Value {
    const map = try frequencies(c, in);
    if (map.count() == 0) return .null;
    return .{ .int = map.keys()[std.mem.findMax(u32, map.values())] };
}

fn entropy(c: *Context, in: *const Input) Error!Value {
    const map = try frequencies(c, in);
    var all: f64 = 0;
    for (map.values()) |n| all += @floatFromInt(n);
    var result: f64 = 0;
    for (map.values()) |n| {
        const x: f64 = @floatFromInt(n);
        result += x / all * @log2(all / x);
    }
    return .{ .double = result };
}

fn sortedValues(c: *Context, in: *const Input) Error![]i64 {
    var values: std.ArrayList(i64) = .empty;
    var rows: Rows = .{ .in = in };
    while (try rows.next(c)) |id| try values.append(c.arena, raw(in.args[0], id));
    std.mem.sortUnstable(i64, values.items, in.args[0].type.kind == .double, struct {
        fn f(double: bool, a: i64, b: i64) bool {
            return order(double, a, b) == .lt;
        }
    }.f);
    return values.items;
}

fn quantile(c: *Context, in: *const Input) Error!Value {
    const values = try sortedValues(c, in);
    if (values.len == 0) return .null;
    const n: f64 = @floatFromInt(values.len);
    const at = @min(@as(usize, @intFromFloat(@max(n - @floor(n - in.fraction * n), 1))), values.len);
    return .{ .int = values[if (in.descending) values.len - at else at - 1] };
}

/// What lies between two values if there is none at the place.
fn between(values: []const f64, fraction: f64) f64 {
    const at = @as(f64, @floatFromInt(values.len - 1)) * fraction;
    const low = values[@intFromFloat(@floor(at))];
    const high = values[@intFromFloat(@ceil(at))];
    return if (low == high) low else low + (high - low) * (at - @floor(at));
}

fn middle(c: *Context, in: *const Input) Error!Value {
    const kind = in.args[0].type.kind;
    if (kind == .varchar) if (liesBetween(in.args[0].type)) return middleOfBytes(c, in);
    if (kind == .varchar or kind == .boolean) return quantile(c, in);
    const values = try sortedValues(c, in);
    if (values.len == 0) return .null;
    const at = @as(f64, @floatFromInt(values.len - 1)) * if (in.descending) 1 - in.fraction else in.fraction;
    const low = values[@intFromFloat(@floor(at))];
    const high = values[@intFromFloat(@ceil(at))];
    const rest = at - @floor(at);
    if (kind == .double) return .{ .double = between(&.{ vector.asDouble(low), vector.asDouble(high) }, rest) };
    const unit: i64 = if (kind == .date) table.day_micros else 1;
    const step = @as(f64, @floatFromInt(@as(i128, high) - low)) * rest;
    if (kind == .bigint) return .{ .double = @as(f64, @floatFromInt(low)) + step };
    // The digits that do not fit are dropped from the sum, which is a number that is rounded itself.
    const start: i128 = @as(i128, low) * unit;
    if (@abs(start) < 1 << 53) return .{ .int = std.math.lossyCast(i64, @trunc(@as(f64, @floatFromInt(start)) + step * @as(f64, @floatFromInt(unit)))) };
    return .{ .int = @intCast(@as(i128, low) * unit + std.math.lossyCast(i64, step * @as(f64, @floatFromInt(unit)))) };
}

/// Whether there are values between two of this type, which are bytes.
pub fn liesBetween(t: table.Type) bool {
    return t.is(.wide) or t.is(.big) or t.is(.interval) or t.is(.nanos);
}

fn middleOfBytes(c: *Context, in: *const Input) Error!Value {
    const values = try sortedValues(c, in);
    if (values.len == 0) return .null;
    const x = in.args[0];
    const at = @as(f64, @floatFromInt(values.len - 1)) * if (in.descending) 1 - in.fraction else in.fraction;
    const a = x.strings.?.items[@intCast(values[@intFromFloat(@floor(at))])];
    const b = x.strings.?.items[@intCast(values[@intFromFloat(@ceil(at))])];
    const rest = at - @floor(at);
    if (boxed.middleOf(x.type) == null) {
        const low, const high = if (x.type.is(.big)) .{ try kinds.doubleOf(c.arena, &try kinds.bigOf(c.arena, a)), try kinds.doubleOf(c.arena, &try kinds.bigOf(c.arena, b)) } else .{ boxed.doubleOf(boxed.wideOf(a), 0), boxed.doubleOf(boxed.wideOf(b), 0) };
        return .{ .double = low + (high - low) * rest };
    }
    var out: std.ArrayList(u8) = .empty;
    try boxed.between(c.keep, &out, x.type, a, b, rest);
    return .{ .text = out.items };
}

/// A quantile as a value of the same type.
fn nearest(c: *Context, in: *const Input) Error!Value {
    if (in.args[0].type.kind == .varchar) return quantile(c, in);
    const v = try middle(c, in);
    return switch (in.args[0].type.kind) {
        .bigint => if (v == .double) .{ .int = std.math.lossyCast(i64, @round(v.double)) } else v,
        .date => if (v == .int) .{ .int = @divFloor(v.int + table.day_micros / 2, table.day_micros) } else v,
        else => v,
    };
}

/// A value as it is inside of a list, where codes stand for nothing.
fn cellOf(x: *const Column, v: Value) boxed.Cell {
    return switch (v) {
        .null => .null,
        .int => |i| if (x.strings) |s| .{ .bytes = s.items[@intCast(i)] } else .{ .int = i },
        .double => |d| .{ .int = @bitCast(d) },
        .text => |t| .{ .bytes = t },
    };
}

fn eachQuantile(comptime one: fn (*Context, *const Input) Error!Value) *const fn (*Context, *const Input) Error!Value {
    return struct {
        fn f(c: *Context, in: *const Input) Error!Value {
            var out: std.ArrayList(u8) = .empty;
            const x = in.args[0];
            var some = in.*;
            var rows: Rows = .{ .in = in };
            if (try rows.next(c) == null) return .null;
            for (in.fractions) |fraction| {
                some.fraction = @abs(fraction);
                some.descending = in.descending != (fraction < 0);
                const v = try one(c, &some);
                const t: table.Type = if (v == .double) .{ .kind = .double } else x.type;
                try boxed.append(c.keep, &out, t, cellOf(x, v));
            }
            try boxed.finish(c.keep, &out);
            return .{ .text = out.items };
        }
    }.f;
}

/// The values of the rows where one argument is the largest or smallest, in that order.
fn several(comptime by: usize, comptime wanted: std.math.Order) *const fn (*Context, *const Input) Error!Value {
    return struct {
        const Order = struct { double: bool, column: *const Column };

        fn before(o: Order, a: u32, b: u32) bool {
            return order(o.double, raw(o.column, a), raw(o.column, b)) == wanted;
        }

        fn f(c: *Context, in: *const Input) Error!Value {
            var rows: Rows = .{ .in = in };
            var ids: std.ArrayList(u32) = .empty;
            const o: Order = .{ .double = in.args[by].type.kind == .double, .column = in.args[by] };
            while (try rows.next(c)) |id| {
                // Only what is among the best so far is kept.
                if (ids.items.len == in.most) {
                    if (!before(o, id, ids.items[ids.items.len - 1])) continue;
                    _ = ids.pop();
                }
                var at = ids.items.len;
                while (at > 0 and before(o, id, ids.items[at - 1])) at -= 1;
                try ids.insert(c.arena, at, id);
            }
            if (ids.items.len == 0) return .null;
            return listOf(c, in.args[0], ids.items);
        }
    }.f;
}

fn listOf(c: *Context, x: *const Column, ids: []const u32) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    for (ids) |id| try boxed.append(c.keep, &out, x.type, cellOf(x, .{ .int = raw(x, id) }));
    try boxed.finish(c.keep, &out);
    return .{ .text = out.items };
}

fn mostFrequent(c: *Context, in: *const Input) Error!Value {
    const map = try frequencies(c, in);
    if (map.count() == 0) return .null;
    const places = try c.arena.alloc(u32, map.count());
    for (places, 0..) |*to, i| to.* = @intCast(i);
    std.mem.sort(u32, places, map.values(), struct {
        fn f(counts: []const u32, a: u32, b: u32) bool {
            return counts[a] > counts[b];
        }
    }.f);
    var out: std.ArrayList(u8) = .empty;
    const x = in.args[0];
    for (places[0..@min(places.len, in.most)]) |i| try boxed.append(c.keep, &out, x.type, cellOf(x, .{ .int = map.keys()[i] }));
    try boxed.finish(c.keep, &out);
    return .{ .text = out.items };
}

fn histogram(c: *Context, in: *const Input) Error!Value {
    const values = try sortedValues(c, in);
    if (values.len == 0) return .null;
    const x = in.args[0];
    const whole: table.Type = .{ .kind = .bigint };
    const pair: table.Type = .{ .kind = .varchar, .form = .record, .parts = &.{ .names = &.{ "key", "value" }, .types = &.{ x.type, whole } } };
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < values.len) {
        const end = std.mem.indexOfNonePos(i64, values, at, &.{values[at]}) orelse values.len;
        var one: std.ArrayList(u8) = .empty;
        try boxed.append(c.arena, &one, x.type, cellOf(x, .{ .int = values[at] }));
        try boxed.append(c.arena, &one, whole, .{ .int = @intCast(end - at) });
        try boxed.append(c.keep, &out, pair, .{ .bytes = one.items });
        at = end;
    }
    try boxed.finish(c.keep, &out);
    return .{ .text = out.items };
}

fn weighted(c: *Context, in: *const Input) Error!Value {
    var rows: Rows = .{ .in = in };
    var total: f64 = 0;
    var weights: f64 = 0;
    var any = false;
    while (try rows.next(c)) |id| {
        const w = number(in.args[1], id);
        total += number(in.args[0], id) * w;
        weights += w;
        any = true;
    }
    return if (any) .{ .double = total / weights } else .null;
}

/// The median of how far the values are from the median.
fn mad(c: *Context, in: *const Input) Error!Value {
    const values = try sortedValues(c, in);
    if (values.len == 0) return .null;
    const t = in.args[0].type;
    const list_ = try c.arena.alloc(f64, values.len);
    for (list_, values) |*to, v| to.* = if (t.kind == .double) vector.asDouble(v) else @floatFromInt(v);
    var center = between(list_, 0.5);
    if (t.kind == .decimal) center = @floor(center);
    for (list_) |*v| v.* = @abs(v.* - center);
    std.mem.sortUnstable(f64, list_, {}, struct {
        fn f(_: void, a: f64, b: f64) bool {
            return order(true, @bitCast(a), @bitCast(b)) == .lt;
        }
    }.f);
    const result = between(list_, 0.5);
    return if (t.kind == .decimal) .{ .int = std.math.lossyCast(i64, result) } else .{ .double = result };
}

fn join(c: *Context, in: *const Input) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    var rows: Rows = .{ .in = in };
    var any = false;
    while (try rows.next(c)) |id| {
        if (any) try out.appendSlice(c.keep, in.separator);
        any = true;
        try out.appendSlice(c.keep, in.args[0].strings.?.items[@intCast(raw(in.args[0], id))]);
    }
    return if (any) .{ .text = out.items } else .null;
}

fn listAll(c: *Context, in: *const Input) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    var rows: Rows = .{ .in = in };
    const x = in.args[0];
    const t = x.type;
    var any = false;
    // With DISTINCT, NULL has no code of its own.
    var missing = false;
    if (in.distinct) for (in.ids) |id| {
        if (in.filter) |f| if (!valid(f, id) or raw(f, id) == 0) continue;
        missing = missing or !valid(x, id);
        any = true;
    };
    var some = rows.in.*;
    some.nulls = !in.distinct;
    rows.in = &some;
    while (try rows.next(c)) |id| {
        any = true;
        const cell: boxed.Cell = if (!valid(x, id)) .null else if (x.strings) |s| .{ .bytes = s.items[@intCast(raw(x, id))] } else .{ .int = raw(x, id) };
        try boxed.append(c.keep, &out, t, cell);
    }
    if (missing) try boxed.append(c.keep, &out, t, .null);
    if (!any) return .null;
    try boxed.finish(c.keep, &out);
    return .{ .text = out.items };
}

fn product(c: *Context, in: *const Input) Error!Value {
    var rows: Rows = .{ .in = in };
    var result: ?f64 = null;
    while (try rows.next(c)) |id| result = (result orelse 1) * number(in.args[0], id);
    return if (result) |r| .{ .double = r } else .null;
}

fn geomean(c: *Context, in: *const Input) Error!Value {
    var rows: Rows = .{ .in = in };
    var n: f64 = 0;
    var total: f64 = 0;
    while (try rows.next(c)) |id| {
        const v = number(in.args[0], id);
        total += if (v < 0) std.math.nan(f64) else @log(v);
        n += 1;
    }
    return if (n == 0) .null else .{ .double = @exp(total / n) };
}

fn count(c: *Context, in: *const Input) Error!Value {
    var rows: Rows = .{ .in = in };
    var n: i64 = 0;
    while (try rows.next(c)) |_| n += 1;
    return .{ .int = n };
}

fn sum(c: *Context, in: *const Input) Error!Value {
    if (in.args[0].type.kind == .double) return fsum(c, in);
    var rows: Rows = .{ .in = in };
    var total: ?i128 = null;
    while (try rows.next(c)) |id| total = (total orelse 0) + raw(in.args[0], id);
    return if (total) |t| .{ .int = std.math.cast(i64, t) orelse {
        c.problem = "a sum does not fit in 64 bits";
        return error.Refused;
    } } else .null;
}

fn wideSum(c: *Context, in: *const Input) Error!Value {
    const x = in.args[0];
    var rows: Rows = .{ .in = in };
    var total: ?i128 = null;
    while (try rows.next(c)) |id| {
        const v = if (x.strings) |s| boxed.wideOf(s.items[@intCast(raw(x, id))]) else raw(x, id);
        total = std.math.add(i128, total orelse 0, v) catch {
            c.problem = "a sum does not fit in 128 bits";
            return error.Refused;
        };
    }
    return if (total) |t| .{ .text = try c.keep.dupe(u8, &boxed.putWide(t)) } else .null;
}

fn bigSum(c: *Context, in: *const Input) Error!Value {
    const x = in.args[0];
    const strings = (x.strings orelse return .null).items;
    var rows: Rows = .{ .in = in };
    var total: ?std.math.big.int.Managed = null;
    while (try rows.next(c)) |id| {
        const v = try kinds.bigOf(c.arena, strings[@intCast(raw(x, id))]);
        if (total) |*t| try t.add(t, &v) else total = v;
    }
    return if (total) |*t| .{ .text = try kinds.putBig(c.keep, t) } else .null;
}

fn fsum(c: *Context, in: *const Input) Error!Value {
    var rows: Rows = .{ .in = in };
    var total: f64 = 0;
    var lost: f64 = 0;
    var any = false;
    while (try rows.next(c)) |id| {
        const v = number(in.args[0], id);
        const next = total + v;
        if (std.math.isFinite(next)) lost += if (@abs(total) >= @abs(v)) (total - next) + v else (v - next) + total;
        total = next;
        any = true;
    }
    return if (any) .{ .double = total + lost } else .null;
}

fn avg(c: *Context, in: *const Input) Error!Value {
    const x = in.args[0];
    var rows: Rows = .{ .in = in };
    var n: f64 = 0;
    if (x.type.kind == .double) {
        while (try rows.next(c)) |_| n += 1;
        const total = try fsum(c, in);
        return if (total == .null) .null else .{ .double = total.double / n };
    }
    var total: i128 = 0;
    while (try rows.next(c)) |id| {
        total += raw(x, id);
        n += 1;
    }
    return if (n == 0) .null else .{ .double = @as(f64, @floatFromInt(total)) / (@as(f64, @floatFromInt(table.pow10(x.type.scale))) * n) };
}

fn bits(c: *Context, in: *const Input, comptime f: fn (i64, i64) i64) Error!Value {
    var rows: Rows = .{ .in = in };
    var result: ?i64 = null;
    while (try rows.next(c)) |id| {
        const v = raw(in.args[0], id);
        result = if (result) |r| f(r, v) else v;
    }
    return if (result) |r| .{ .int = r } else .null;
}

fn ofBytes(comptime name: []const u8) *const fn (*Context, *const Input) Error!Value {
    const f = for (kinds.bit_functions) |f| {
        if (std.mem.eql(u8, f.name, name)) break f;
    } else unreachable;
    return struct {
        fn run(c: *Context, in: *const Input) Error!Value {
            const x = in.args[0];
            const strings = (x.strings orelse return .null).items;
            var rows: Rows = .{ .in = in };
            var result: ?[]const u8 = null;
            // Only wide numbers have such bytes, whose first bit is the sign.
            var one: functions.Context = .{ .arena = c.arena, .keep = c.arena };
            while (try rows.next(c)) |id| {
                const v = strings[@intCast(raw(x, id))];
                if (result) |r| {
                    one.to = if (v.len == 16 and v[0] > '1') .huge else .{ .kind = .varchar, .form = .bits };
                    const both = f.run(&one, &.{ .{ .text = r }, .{ .text = v } }) catch |e| {
                        c.problem = one.problem;
                        return e;
                    };
                    result = both.text;
                } else result = v;
            }
            return if (result) |r| .{ .text = try c.keep.dupe(u8, r) } else .null;
        }
    }.run;
}

fn bitAnd(c: *Context, in: *const Input) Error!Value {
    return bits(c, in, struct {
        fn f(a: i64, b: i64) i64 {
            return a & b;
        }
    }.f);
}
fn bitOr(c: *Context, in: *const Input) Error!Value {
    return bits(c, in, struct {
        fn f(a: i64, b: i64) i64 {
            return a | b;
        }
    }.f);
}
fn bitXor(c: *Context, in: *const Input) Error!Value {
    return bits(c, in, struct {
        fn f(a: i64, b: i64) i64 {
            return a ^ b;
        }
    }.f);
}

/// The sums of the first four powers of the distances from the average.
const Moments = struct {
    n: f64 = 0,
    m2: f64 = 0,
    m3: f64 = 0,
    m4: f64 = 0,

    fn of(c: *Context, in: *const Input) Error!Moments {
        var m: Moments = .{};
        var total: f64 = 0;
        var rows: Rows = .{ .in = in };
        while (try rows.next(c)) |id| {
            total += number(in.args[0], id);
            m.n += 1;
        }
        if (m.n == 0) return m;
        const mean = total / m.n;
        rows = .{ .in = in };
        while (try rows.next(c)) |id| {
            const d = number(in.args[0], id) - mean;
            m.m2 += d * d;
            m.m3 += d * d * d;
            m.m4 += d * d * d * d;
        }
        return m;
    }
};

fn skewness(c: *Context, in: *const Input) Error!Value {
    const m: Moments = try .of(c, in);
    if (m.n <= 2 or m.m2 == 0) return .null;
    const v = m.m2 / m.n;
    return .{ .double = @sqrt(m.n * (m.n - 1)) / (m.n - 2) * (m.m3 / m.n) / (v * @sqrt(v)) };
}

fn kurtosis(c: *Context, in: *const Input) Error!Value {
    const m: Moments = try .of(c, in);
    if (m.n <= 3 or m.m2 == 0) return .null;
    const v = m.m2 / m.n;
    const pop = m.m4 / m.n / (v * v) - 3;
    return .{ .double = (m.n - 1) / ((m.n - 2) * (m.n - 3)) * ((m.n + 1) * pop + 6) };
}

fn kurtosisPop(c: *Context, in: *const Input) Error!Value {
    const m: Moments = try .of(c, in);
    if (m.n <= 1 or m.m2 == 0) return .null;
    const v = m.m2 / m.n;
    return .{ .double = m.m4 / m.n / (v * v) - 3 };
}

fn spread(comptime what: enum { sem, stddev_samp, stddev_pop, var_samp, var_pop }) *const fn (*Context, *const Input) Error!Value {
    return struct {
        fn f(c: *Context, in: *const Input) Error!Value {
            var rows: Rows = .{ .in = in };
            var n: f64 = 0;
            var mean: f64 = 0;
            var m2: f64 = 0;
            while (try rows.next(c)) |id| {
                const v = number(in.args[0], id);
                n += 1;
                const d = v - mean;
                mean += d / n;
                m2 += d * (v - mean);
            }
            if (n == 0) return .null;
            if (n == 1 and (what == .stddev_samp or what == .var_samp)) return .null;
            return .{ .double = switch (what) {
                .sem => @sqrt(m2 / n) / @sqrt(n),
                .stddev_samp => @sqrt(m2 / (n - 1)),
                .stddev_pop => @sqrt(m2 / n),
                .var_samp => m2 / (n - 1),
                .var_pop => m2 / n,
            } };
        }
    }.f;
}

/// Both arguments: y first, and then x.
fn pairs(comptime what: enum { covar_pop, covar_samp, corr, count, avgx, avgy, sxx, syy, sxy, slope, intercept, r2 }) *const fn (*Context, *const Input) Error!Value {
    return struct {
        fn f(c: *Context, in: *const Input) Error!Value {
            var rows: Rows = .{ .in = in };
            var n: f64 = 0;
            var mean_x: f64 = 0;
            var mean_y: f64 = 0;
            var xx: f64 = 0;
            var yy: f64 = 0;
            var xy: f64 = 0;
            while (try rows.next(c)) |id| {
                const y = number(in.args[0], id);
                const x = number(in.args[1], id);
                n += 1;
                const dx = x - mean_x;
                const dy = y - mean_y;
                mean_x += dx / n;
                mean_y += dy / n;
                xx += dx * (x - mean_x);
                yy += dy * (y - mean_y);
                xy += dx * (y - mean_y);
            }
            if (what == .count) return .{ .int = @intFromFloat(n) };
            if (n == 0 or (what == .covar_samp and n < 2)) return .null;
            if ((what == .intercept or what == .r2) and xx == 0) return .null;
            return .{ .double = switch (what) {
                .count => unreachable,
                .covar_pop => xy / n,
                .covar_samp => xy / (n - 1),
                .corr => xy / (@sqrt(xx) * @sqrt(yy)),
                .avgx => mean_x,
                .avgy => mean_y,
                .sxx => xx,
                .syy => yy,
                .sxy => xy,
                .slope => xy / xx,
                .intercept => mean_y - xy / xx * mean_x,
                .r2 => if (yy == 0) 1 else xy / xx * (xy / yy),
            } };
        }
    }.f;
}

test "any values give a result" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c: Context = .{ .arena = a, .keep = a };
    var values = [_]i64{ std.math.maxInt(i64), std.math.minInt(i64), 0, 1, 1, -5 };
    var some = [_]u64{0b110111};
    const whole: Column = .{ .name = "", .type = .{ .kind = .bigint }, .values = .{ .w64 = &values }, .valid = &some };
    var doubles: [6]i64 = undefined;
    for (&doubles, [_]f64{ std.math.nan(f64), std.math.inf(f64), -1, 0, 1e300, 2 }) |*to, v| to.* = @bitCast(v);
    const double: Column = .{ .name = "", .type = .{ .kind = .double }, .values = .{ .w64 = &doubles } };
    const ids = [_]u32{ 0, 1, 2, 3, 4, 5 };
    for (list) |f| for ([_]*const Column{ &whole, &double }) |x| for (0..ids.len + 1) |n| for ([_]bool{ false, true }) |distinct| {
        if (f.gives == .text or (f.needs == .whole and x == &double)) continue;
        const in: Input = .{ .ids = ids[0..n], .args = &.{ x, &whole }, .nulls = f.nulls, .distinct = distinct, .fraction = 0.3, .fractions = &.{ 0, -0.5, 1 }, .most = 2 };
        const v = f.run(&c, &in) catch |e| {
            try std.testing.expect(e == error.Refused);
            continue;
        };
        try std.testing.expect(v != .text or f.givesText());
    };
}
