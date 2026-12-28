//! Functions that are computed one row at a time, or once for each different string. The planner
//! casts the arguments to the kinds that a function takes. If one of them is NULL, so is the result.
const std = @import("std");
const boxed = @import("boxed.zig");
const zones = @import("zone.zig");
const json = @import("json.zig");
const regex = @import("regex.zig");
const table = @import("table.zig");
const unicode = @import("unicode.zig");
const write = @import("write.zig");
const Allocator = std.mem.Allocator;
const Interval = boxed.Interval;
const Type = table.Type;
const day_micros = table.day_micros;

pub const Kind = enum { text, int, double, date, timestamp, boolean, time, blob, uuid, interval, any };
pub const Value = union(enum) {
    null,
    /// Also the bytes of `boxed.zig`.
    text: []const u8,
    /// Also dates, timestamps, times and booleans.
    int: i64,
    double: f64,
};

pub const Error = error{ OutOfMemory, Refused };

/// What a function needs besides its arguments. Each thread has its own.
pub const Context = struct {
    /// For texts that are results, until the caller has copied them.
    arena: Allocator,
    /// For what stays between rows.
    keep: Allocator,
    problem: []const u8 = "",
    pattern: []const u8 = "",
    options: []const u8 = "",
    kind: Compiled = .none,
    searcher: regex.Searcher = undefined,
    row: std.ArrayList(usize) = .empty,
    /// The types of the arguments and of the result, for functions that take or give any.
    types: []const Type = &.{},
    to: Type = .{ .kind = .bigint },
    /// Whether a value that does not fit is an error, and not NULL.
    strict: bool = true,

    const Compiled = enum { none, search, whole };

    pub fn refuse(c: *Context, problem: []const u8) Error {
        c.problem = problem;
        return error.Refused;
    }

    /// Patterns are usually the same for all rows.
    fn compiled(c: *Context, pattern: []const u8, options: []const u8, whole: bool) Error!*regex.Searcher {
        const wanted: Compiled = if (whole) .whole else .search;
        if (c.kind == wanted and std.mem.eql(u8, pattern, c.pattern) and std.mem.eql(u8, options, c.options)) return &c.searcher;
        // In DuckDB, a dot matches a line break too.
        var o: regex.Options = .{ .whole = whole, .dot_all = true };
        for (options) |x| switch (x) {
            'c' => o.ignore_case = false,
            'i' => o.ignore_case = true,
            'l' => o.literal = true,
            'm', 'n', 'p' => o.dot_all = false,
            's' => o.dot_all = true,
            'g' => {},
            else => return c.refuse("the options of regular expressions are c, i, l, m, n, p, s and g"),
        };
        c.kind = .none;
        const r = regex.Regex.init(c.keep, pattern, o) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadPattern => return c.refuse("the regular expression has an error, or needs something that is not supported"),
        };
        c.searcher = try .init(c.keep, r);
        c.pattern = try c.keep.dupe(u8, pattern);
        c.options = try c.keep.dupe(u8, options);
        c.kind = wanted;
        return &c.searcher;
    }

    fn numbers(c: *Context, n: usize) Error![]usize {
        try c.row.resize(c.keep, n);
        return c.row.items;
    }
};

pub const Function = struct {
    name: []const u8,
    takes: []const Kind,
    gives: Kind,
    /// NULLs do not make the result NULL.
    nulls: bool = false,
    run: *const fn (*Context, []const Value) Error!Value,
};

/// Any number of texts after the separator. Those that are NULL are left out.
pub const concat_ws: Function = .{ .name = "concat_ws", .takes = &.{}, .gives = .text, .nulls = true, .run = concatWith };

/// Those that the planner calls for operators and casts, with the type of the result.
pub const cast: Function = .{ .name = "", .takes = &.{.any}, .gives = .any, .run = castAny };
pub const wide = struct {
    pub const add: Function = .{ .name = "", .takes = &.{ .any, .any }, .gives = .any, .run = wideMath(.add) };
    pub const sub: Function = .{ .name = "", .takes = &.{ .any, .any }, .gives = .any, .run = wideMath(.sub) };
    pub const mul: Function = .{ .name = "", .takes = &.{ .any, .any }, .gives = .any, .run = wideMath(.mul) };
    pub const div: Function = .{ .name = "", .takes = &.{ .any, .any }, .gives = .any, .run = wideMath(.div) };
    pub const mod: Function = .{ .name = "", .takes = &.{ .any, .any }, .gives = .any, .run = wideMath(.mod) };
    pub const round: Function = .{ .name = "round", .takes = &.{ .any, .int }, .gives = .any, .run = wideRound };
    pub const abs: Function = .{ .name = "abs", .takes = &.{.any}, .gives = .any, .run = wideAbs };
    /// Two columns with the upper and the lower half.
    pub const join: Function = .{ .name = "sum", .takes = &.{ .int, .int }, .gives = .any, .run = wideJoin };
};
/// In a unit of some seconds, without what is above the most.
pub const zone_offset: Function = .{ .name = "", .takes = &.{ .any, .int, .int }, .gives = .int, .run = zoneOffset };
pub const change_any: Function = .{ .name = "", .takes = &.{}, .gives = .any, .run = changeAny };
pub const strftime_zoned: Function = .{ .name = "strftime", .takes = &.{ .any, .text }, .gives = .text, .run = strftimeZoned };
pub const strptime_zoned: Function = .{ .name = "strptime", .takes = &.{ .text, .text, .int }, .gives = .timestamp, .run = strptimeZoned };
pub const try_strptime_zoned: Function = .{ .name = "try_strptime", .takes = &.{ .text, .text, .int }, .gives = .timestamp, .run = tryStrptimeZoned };
/// A text whose zone has its offset, and not its name, and the address of the zones that are known.
pub const offset_for_name: Function = .{ .name = "", .takes = &.{ .text, .int }, .gives = .text, .run = offsetForName };
/// Times from one to another, with an interval between them. The last value says if the end counts.
pub const times: Function = .{ .name = "generate_series", .takes = &.{ .any, .any, .interval, .boolean }, .gives = .any, .run = timesBetween };
pub const span = struct {
    pub const add: Function = .{ .name = "", .takes = &.{ .any, .interval }, .gives = .any, .run = spanAdd };
    pub const sub: Function = .{ .name = "", .takes = &.{ .any, .interval }, .gives = .any, .run = spanSub };
    pub const mul: Function = .{ .name = "", .takes = &.{ .interval, .double }, .gives = .interval, .run = spanMul };
    pub const div: Function = .{ .name = "", .takes = &.{ .interval, .double }, .gives = .interval, .run = spanDiv };
    /// Its length only, by which intervals are compared.
    pub const length: Function = .{ .name = "", .takes = &.{.interval}, .gives = .interval, .run = spanLength };
    /// Between times with a zone, whose days have 23 or 25 hours at times.
    pub const apart: Function = .{ .name = "", .takes = &.{ .timestamp, .timestamp }, .gives = .interval, .run = spanApart };
    /// The start of the minute on the clock of the zone.
    pub const minute: Function = .{ .name = "", .takes = &.{.timestamp}, .gives = .timestamp, .run = startOfMinute };
    pub const between: Function = .{ .name = "", .takes = &.{ .timestamp, .timestamp }, .gives = .interval, .run = spanBetween };
};
/// What the functions for JSON see of lists, structs and maps.
pub const as_json: Function = .{ .name = "", .takes = &.{.any}, .gives = .text, .run = asJson };
pub const join_bytes: Function = .{ .name = "", .takes = &.{ .blob, .blob }, .gives = .blob, .run = joinBytes };
pub const date_and_time: Function = .{ .name = "", .takes = &.{ .date, .time }, .gives = .timestamp, .run = dateAndTime };
pub const random_uuid: Function = .{ .name = "uuid", .takes = &.{ .double, .double }, .gives = .uuid, .run = randomUuid };

pub fn cellOf(v: Value) boxed.Cell {
    return switch (v) {
        .null => .null,
        .int => |x| .{ .int = x },
        .double => |x| .{ .int = @bitCast(x) },
        .text => |x| .{ .bytes = x },
    };
}

pub fn valueOf(t: Type, cell: boxed.Cell) Value {
    return switch (cell) {
        .null => .null,
        .int => |x| if (t.kind == .double) .{ .double = @bitCast(x) } else .{ .int = x },
        .bytes => |x| .{ .text = x },
    };
}

fn asJson(c: *Context, a: []const Value) Error!Value {
    if (a[0] == .null) return .null;
    var text: std.Io.Writer.Allocating = .init(c.arena);
    boxed.printJson(c.arena, &text.writer, c.types[0], cellOf(a[0])) catch return error.OutOfMemory;
    return .{ .text = text.written() };
}

fn castAny(c: *Context, a: []const Value) Error!Value {
    const from = c.types[0];
    if (try boxed.cast(c.arena, from, c.to, cellOf(a[0]))) |cell| return valueOf(c.to, cell);
    if (!c.strict) return .null;
    var text: std.Io.Writer.Allocating = .init(c.arena);
    const w = &text.writer;
    const quote = if (from.isText()) "'" else "";
    w.writeAll(quote) catch return error.OutOfMemory;
    boxed.printCell(c.arena, w, from, cellOf(a[0])) catch return error.OutOfMemory;
    w.print("{s} cannot be cast to {s}", .{ quote, try c.to.name(c.arena) }) catch return error.OutOfMemory;
    return c.refuse(try c.keep.dupe(u8, text.written()));
}

fn wideValue(t: Type, v: Value) i128 {
    return if (v == .text) boxed.wideOf(v.text) else if (t.kind == .double) 0 else v.int;
}

fn wideResult(c: *Context, v: ?i128) Error!Value {
    const x = v orelse return c.refuse("a number is out of range");
    if (!boxed.fitsWide(x, c.to)) return c.refuse("a number is out of range");
    return .{ .text = try c.arena.dupe(u8, &boxed.putWide(x)) };
}

fn wideMath(comptime op: enum { add, sub, mul, div, mod }) *const fn (*Context, []const Value) Error!Value {
    return struct {
        fn f(c: *Context, a: []const Value) Error!Value {
            var x = wideValue(c.types[0], a[0]);
            var y = wideValue(c.types[1], a[1]);
            if (op == .mul) return wideResult(c, std.math.mul(i128, x, y) catch null);
            const scale = @max(c.types[0].scale, c.types[1].scale);
            x = boxed.rescale(x, c.types[0].scale, scale) orelse return wideResult(c, null);
            y = boxed.rescale(y, c.types[1].scale, scale) orelse return wideResult(c, null);
            if (op == .div or op == .mod) {
                if (y == 0) return .null;
                if (y == -1) return wideResult(c, if (op == .mod) 0 else std.math.negate(x) catch null);
            }
            return wideResult(c, switch (op) {
                .add => std.math.add(i128, x, y) catch null,
                .sub => std.math.sub(i128, x, y) catch null,
                .div => @divTrunc(x, y),
                .mod => @rem(x, y),
                .mul => comptime unreachable,
            });
        }
    }.f;
}

fn wideRound(c: *Context, a: []const Value) Error!Value {
    const scale = c.types[0].scale;
    if (a[1].int >= scale) return a[0];
    // First to fewer digits, and then zeros in their place.
    const fewer: u8 = @intCast(@min(scale - a[1].int, 38));
    const v = boxed.rescale(wideValue(c.types[0], a[0]), fewer, 0).?;
    return wideResult(c, boxed.rescale(v, 0, fewer - (scale - c.to.scale)));
}

fn wideAbs(c: *Context, a: []const Value) Error!Value {
    const v = wideValue(c.types[0], a[0]);
    return wideResult(c, if (v < 0) std.math.negate(v) catch null else v);
}

fn wideJoin(c: *Context, a: []const Value) Error!Value {
    return wideResult(c, (@as(i128, a[0].int) << 63) + a[1].int);
}

fn putSpan(c: *Context, x: ?Interval) Error!Value {
    return .{ .text = try c.arena.dupe(u8, &boxed.putInterval(x orelse return c.refuse("an interval is out of range"))) };
}

/// To an interval, a time, or a date or timestamp.
fn spanAdd(c: *Context, a: []const Value) Error!Value {
    return addSpan(c, a[0], boxed.intervalOf(a[1].text), 1);
}
fn spanSub(c: *Context, a: []const Value) Error!Value {
    return addSpan(c, a[0], boxed.intervalOf(a[1].text), -1);
}
pub fn addSpan(c: *Context, to: Value, by: Interval, sign: i64) Error!Value {
    if (to == .text) {
        const x = boxed.intervalOf(to.text);
        return putSpan(c, boxed.make(x.months + by.months * sign, x.days + by.days * sign, @as(i128, x.micros) + @as(i128, by.micros) * sign));
    }
    if (c.types[0].kind == .time) return .{ .int = @intCast(@mod(@as(i128, to.int) + @as(i128, by.micros) * sign, day_micros)) };
    if (@abs(to.int) >= table.infinite_time) return to;
    if (c.types[0].isZoned()) {
        // Months and days are those of the calendar there, and hours pass everywhere.
        const zone = zones.of(c.types[0]);
        var at = to.int;
        if (by.months != 0) at = zone.toUtc((try shiftTime(c, &.{ .{ .int = zone.toLocal(at) }, .{ .int = by.months * sign }, .{ .int = 0 } })).int);
        if (by.days != 0) {
            if (@abs(@as(i64, by.days)) > table.max_days) return c.refuse("an interval goes up to 100000 years");
            at = zone.addDays(at, by.days * sign);
        }
        return inRange(c, @as(i128, at) + @as(i128, by.micros) * sign);
    }
    return shiftTime(c, &.{ to, .{ .int = by.months * sign }, .{ .int = std.math.cast(i64, (@as(i128, by.days) * day_micros + by.micros) * sign) orelse return c.refuse("an interval is out of range") } });
}

fn spanLength(c: *Context, a: []const Value) Error!Value {
    const out = try c.arena.dupe(u8, a[0].text);
    if (out.len == 32) @memset(out[16..], 0);
    return .{ .text = out };
}

fn spanMul(c: *Context, a: []const Value) Error!Value {
    return scaleSpan(c, a[0].text, a[1].double, false);
}
fn spanDiv(c: *Context, a: []const Value) Error!Value {
    return if (a[1].double == 0) .null else scaleSpan(c, a[0].text, a[1].double, true);
}
/// What is left of a month becomes days, and what is left of a day becomes time.
fn scaleSpan(c: *Context, bytes: []const u8, by: f64, divide: bool) Error!Value {
    const x = boxed.intervalOf(bytes);
    var parts: [3]f64 = .{ @floatFromInt(x.months), @floatFromInt(x.days), @floatFromInt(x.micros) };
    for (&parts) |*p| p.* = if (divide) p.* / by else p.* * by;
    for (0..2) |i| {
        const whole = @trunc(parts[i]);
        // Without the noise of fractions such as 0.1.
        parts[i + 1] += @round((parts[i] - whole) * @as(f64, if (i == 0) 30 else day_micros) * 1e6) / 1e6;
        parts[i] = whole;
    }
    for (parts, [_]f64{ 0x1p31, 0x1p31, 0x1p63 }) |p, limit| if (!(@abs(p) < limit)) return putSpan(c, null);
    return putSpan(c, .{ .months = @intFromFloat(parts[0]), .days = @intFromFloat(parts[1]), .micros = @intFromFloat(@round(parts[2])) });
}

fn spanApart(c: *Context, a: []const Value) Error!Value {
    const zone = zones.of(c.types[0]);
    const from = @min(a[0].int, a[1].int);
    const to = @max(a[0].int, a[1].int);
    const sign: i64 = if (a[0].int < a[1].int) -1 else 1;
    const days = zone.daysBetween(from, to);
    return putSpan(c, boxed.make(0, days * sign, (to - zone.addDays(from, days)) * sign));
}

fn startOfMinute(c: *Context, a: []const Value) Error!Value {
    return .{ .int = a[0].int - @mod(zones.of(c.types[0]).toLocal(a[0].int), 60_000_000) };
}

fn spanBetween(c: *Context, a: []const Value) Error!Value {
    const d = @as(i128, a[0].int) - a[1].int;
    return putSpan(c, boxed.make(0, @divTrunc(d, day_micros), @rem(d, day_micros)));
}

/// In years, months and days of the calendar.
fn age(c: *Context, a: []const Value) Error!Value {
    const negative = a[0].int < a[1].int;
    const late = if (negative) a[1].int else a[0].int;
    const early = if (negative) a[0].int else a[1].int;
    const x = table.dateFromDays(@divFloor(late, day_micros));
    const y = table.dateFromDays(@divFloor(early, day_micros));
    var months = (@as(i64, x.year) - y.year) * 12 + @as(i64, x.month) - y.month;
    var days = @as(i64, x.day) - y.day;
    var micros = @mod(late, day_micros) - @mod(early, day_micros);
    if (micros < 0) {
        micros += day_micros;
        days -= 1;
    }
    if (days < 0) {
        months -= 1;
        // As many days as the month has that the earlier one is in.
        days += table.monthLength(y.year, y.month);
    }
    const sign: i64 = if (negative) -1 else 1;
    return putSpan(c, boxed.make(months * sign, days * sign, micros * sign));
}

fn unitSpan(comptime unit: table.TimeUnit) *const fn (*Context, []const Value) Error!Value {
    return struct {
        fn f(c: *Context, a: []const Value) Error!Value {
            const n: i128 = a[0].int;
            if (unit.months()) |m| return putSpan(c, boxed.make(n * m, 0, 0));
            if (unit == .day or unit == .week) return putSpan(c, boxed.make(0, n * @as(i128, if (unit == .week) 7 else 1), 0));
            return putSpan(c, boxed.make(0, 0, n * unit.micros().?));
        }
    }.f;
}

fn partSpan(comptime unit: f64) *const fn (*Context, []const Value) Error!Value {
    return struct {
        fn f(c: *Context, a: []const Value) Error!Value {
            const v = @round(a[0].double * unit);
            return putSpan(c, if (@abs(v) < 0x1p63) boxed.make(0, 0, @intFromFloat(v)) else null);
        }
    }.f;
}

/// From seconds since 1970.
fn fromEpoch(c: *Context, a: []const Value) Error!Value {
    const v = @round(a[0].double * 1e6);
    return if (@abs(v) < 0x1p62) inRange(c, @intFromFloat(v)) else c.refuse("a timestamp is out of range");
}

fn partOfTime(c: *Context, a: []const Value) Error!Value {
    return partOf(c, a[0].text, .{ .micros = a[1].int }, true);
}
fn partOfSpan(c: *Context, a: []const Value) Error!Value {
    return partOf(c, a[0].text, boxed.intervalOf(a[1].text), false);
}
fn partOf(c: *Context, name: []const u8, x: Interval, clock: bool) Error!Value {
    const unit = std.meta.stringToEnum(table.TimeUnit, name) orelse return c.refuse("there is no such part");
    if (clock and (unit.months() != null or unit == .day or unit == .week)) return c.refuse("a time has no such part");
    const minute = @rem(x.micros, 60_000_000);
    return .{ .int = switch (unit) {
        .microsecond => minute,
        .millisecond => @divTrunc(minute, 1000),
        .second => @divTrunc(minute, 1_000_000),
        .minute => @divTrunc(@rem(x.micros, 3_600_000_000), 60_000_000),
        .hour => @divTrunc(x.micros, 3_600_000_000),
        .day => x.days,
        .week => return c.refuse("an interval has no weeks"),
        .month => @rem(x.months, 12),
        .quarter => @divTrunc(@rem(x.months, 12), 3) + 1,
        .year => @divTrunc(x.months, 12),
        .decade => @divTrunc(x.months, 120),
        .century => @divTrunc(x.months, 1200),
        .millennium => @divTrunc(x.months, 12_000),
    } };
}

fn epochOfTime(_: *Context, a: []const Value) Error!Value {
    return .{ .double = @as(f64, @floatFromInt(a[0].int)) / 1e6 };
}
fn epochOfSpan(_: *Context, a: []const Value) Error!Value {
    const x = boxed.intervalOf(a[0].text);
    // Years have 365.25 days here, and months 30.
    const days = @as(f64, @floatFromInt(@divTrunc(x.months, 12))) * 365.25 + @as(f64, @floatFromInt(@rem(x.months, 12))) * 30 + @as(f64, @floatFromInt(x.days));
    return .{ .double = days * 86400 + @as(f64, @floatFromInt(x.micros)) / 1e6 };
}

fn timesBetween(c: *Context, a: []const Value) Error!Value {
    const by = boxed.intervalOf(a[2].text);
    const signs = [_]i64{ std.math.sign(@as(i64, by.months)), std.math.sign(@as(i64, by.days)), std.math.sign(by.micros) };
    const least = std.mem.min(i64, &signs);
    const most = std.mem.max(i64, &signs);
    if (least == most and least == 0) return c.refuse("the interval cannot be 0");
    if (least < 0 and most > 0) return c.refuse("an interval of months, days and times needs one sign");
    if (@abs(a[0].int) >= table.infinite_time or @abs(a[1].int) >= table.infinite_time) return c.refuse("a range needs finite times");
    const own = @import("list.zig").elementOf(c.to);
    var out: std.ArrayList(u8) = .empty;
    var at = a[0].int;
    const end = a[1].int;
    var n: usize = 0;
    while (if (most > 0) at < end else at > end) : (n += 1) {
        if (n > 1 << 27) return c.refuse("a list of this length is not supported");
        try boxed.append(c.arena, &out, own, .{ .int = at });
        at = (try addSpan(c, .{ .int = at }, by, 1)).int;
    }
    if (at == end and a[3].int != 0) try boxed.append(c.arena, &out, own, .{ .int = at });
    try boxed.finish(c.arena, &out);
    return .{ .text = out.items };
}

fn zoneOffset(c: *Context, a: []const Value) Error!Value {
    const seconds = @divTrunc(zones.of(c.types[0]).toLocal(a[0].int) - a[0].int, 1_000_000);
    return .{ .int = @rem(@divTrunc(seconds, a[1].int), a[2].int) };
}

fn offsetForName(c: *Context, a: []const Value) Error!Value {
    const text = std.mem.trimEnd(u8, a[0].text, " ");
    const at = std.mem.lastIndexOfScalar(u8, text, ' ') orelse return a[0];
    if (at < 11 or !std.ascii.isAlphabetic(text[at + 1])) return a[0];
    const known: *const std.ArrayList(*const zones.Zone) = @ptrFromInt(@as(usize, @intCast(a[1].int)));
    const zone = zones.known(known.items, text[at + 1 ..]) orelse return a[0];
    const local = table.readTimestamp(text[0..at]) orelse return a[0];
    var out: std.Io.Writer.Allocating = .init(c.arena);
    write.writeInteger(&out.writer, .{ .kind = .timestamp }, zone.toUtc(local)) catch return error.OutOfMemory;
    out.writer.writeAll("+00") catch return error.OutOfMemory;
    return .{ .text = out.written() };
}

fn dateAndTime(c: *Context, a: []const Value) Error!Value {
    return inRange(c, @as(i128, a[0].int) * day_micros + a[1].int);
}

fn makeTime(c: *Context, a: []const Value) Error!Value {
    const s = a[2].double;
    if (a[0].int < 0 or a[0].int > 24 or a[1].int < 0 or a[1].int > 59 or !(s >= 0 and s < 60)) return c.refuse("there is no such time");
    const v = (a[0].int * 60 + a[1].int) * 60_000_000 + @as(i64, @intFromFloat(@round(s * 1e6)));
    return if (v > day_micros) c.refuse("there is no such time") else .{ .int = v };
}

fn joinBytes(c: *Context, a: []const Value) Error!Value {
    return .{ .text = try std.mem.concat(c.arena, u8, &.{ a[0].text, a[1].text }) };
}

/// The bytes of a text, which stay as they are.
fn sameBytes(_: *Context, a: []const Value) Error!Value {
    return a[0];
}

fn decodeText(c: *Context, a: []const Value) Error!Value {
    return if (std.unicode.utf8ValidateSlice(a[0].text)) a[0] else c.refuse("the bytes are no text in UTF-8");
}

fn fromHex(c: *Context, a: []const Value) Error!Value {
    // A missing digit is one in front.
    const text = if (a[0].text.len % 2 == 0) a[0].text else try std.mem.concat(c.arena, u8, &.{ "0", a[0].text });
    const out = try c.arena.alloc(u8, text.len / 2);
    return .{ .text = std.fmt.hexToBytes(out, text) catch return c.refuse("the text has other signs than hexadecimal digits") };
}

fn toBase64(c: *Context, a: []const Value) Error!Value {
    const coder = std.base64.standard.Encoder;
    return .{ .text = coder.encode(try c.arena.alloc(u8, coder.calcSize(a[0].text.len)), a[0].text) };
}

fn fromBase64(c: *Context, a: []const Value) Error!Value {
    const coder = std.base64.standard.Decoder;
    const out = try c.arena.alloc(u8, coder.calcSizeForSlice(a[0].text) catch return c.refuse("the text is not base64"));
    coder.decode(out, a[0].text) catch return c.refuse("the text is not base64");
    return .{ .text = out };
}

fn randomUuid(c: *Context, a: []const Value) Error!Value {
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], std.hash.int(@as(u64, @bitCast(a[0].double))), .big);
    std.mem.writeInt(u64, bytes[8..], std.hash.int(@as(u64, @bitCast(a[1].double))), .big);
    return uuidText(c, bytes, 4);
}

pub fn uuidText(c: *Context, given: [16]u8, version: u8) Error!Value {
    var bytes = given;
    bytes[6] = bytes[6] & 15 | version << 4;
    // Variant 1.
    bytes[8] = bytes[8] & 63 | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return .{ .text = try std.fmt.allocPrint(c.arena, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] }) };
}

fn concatWith(c: *Context, a: []const Value) Error!Value {
    if (a[0] == .null) return .null;
    var out: std.ArrayList(u8) = .empty;
    var any = false;
    for (a[1..]) |v| if (v != .null) {
        if (any) try out.appendSlice(c.arena, a[0].text);
        any = true;
        try out.appendSlice(c.arena, v.text);
    };
    return .{ .text = out.items };
}

/// The first one that fits. Null if there is none with this name and number of arguments.
pub fn find(name: []const u8, args: usize, from: usize) ?usize {
    for (list[from..], from..) |f, i| if (f.takes.len == args and std.ascii.eqlIgnoreCase(name, f.name)) return i;
    return null;
}

const T = Kind.text;
const I = Kind.int;
const D = Kind.double;

pub const list = own_list ++ @import("format.zig").others;

const own_list = [_]Function{
    // JSON
    .{ .name = "json_extract", .takes = &.{ T, I }, .gives = T, .run = jsonAt(jsonValue) },
    .{ .name = "json_extract", .takes = &.{ T, T }, .gives = T, .run = jsonAt(jsonValue) },
    .{ .name = "json_extract_path", .takes = &.{ T, T }, .gives = T, .run = jsonAt(jsonValue) },
    .{ .name = "json_extract_string", .takes = &.{ T, I }, .gives = T, .run = jsonAt(jsonText) },
    .{ .name = "json_extract_string", .takes = &.{ T, T }, .gives = T, .run = jsonAt(jsonText) },
    .{ .name = "json_extract_path_text", .takes = &.{ T, T }, .gives = T, .run = jsonAt(jsonText) },
    .{ .name = "json_value", .takes = &.{ T, T }, .gives = T, .run = jsonAt(jsonScalar) },
    .{ .name = "json_exists", .takes = &.{ T, T }, .gives = .boolean, .run = jsonExists },
    .{ .name = "json_type", .takes = &.{T}, .gives = T, .run = jsonAt(jsonType) },
    .{ .name = "json_type", .takes = &.{ T, T }, .gives = T, .run = jsonAt(jsonType) },
    .{ .name = "json_array_length", .takes = &.{T}, .gives = I, .run = jsonAt(jsonLength) },
    .{ .name = "json_array_length", .takes = &.{ T, T }, .gives = I, .run = jsonAt(jsonLength) },
    .{ .name = "json_valid", .takes = &.{T}, .gives = .boolean, .run = jsonValid },
    .{ .name = "json", .takes = &.{T}, .gives = T, .run = jsonAt(jsonValue) },
    // Text
    .{ .name = "like_escape", .takes = &.{ T, T, T }, .gives = .boolean, .run = likeEscape },
    .{ .name = "like", .takes = &.{ T, T }, .gives = .boolean, .run = likePlain },
    .{ .name = "ilike_escape", .takes = &.{ T, T, T }, .gives = .boolean, .run = ilikeEscape },
    .{ .name = "glob", .takes = &.{ T, T }, .gives = .boolean, .run = globText },
    .{ .name = "lpad", .takes = &.{ T, I, T }, .gives = T, .run = lpad },
    .{ .name = "rpad", .takes = &.{ T, I, T }, .gives = T, .run = rpad },
    .{ .name = "repeat", .takes = &.{ T, I }, .gives = T, .run = repeat },
    .{ .name = "trim", .takes = &.{ T, T }, .gives = T, .run = trimBoth },
    .{ .name = "ltrim", .takes = &.{ T, T }, .gives = T, .run = trimLeft },
    .{ .name = "rtrim", .takes = &.{ T, T }, .gives = T, .run = trimRight },
    .{ .name = "ascii", .takes = &.{T}, .gives = I, .run = codeOf },
    .{ .name = "unicode", .takes = &.{T}, .gives = I, .run = codeOrMinus },
    .{ .name = "ord", .takes = &.{T}, .gives = I, .run = codeOrMinus },
    .{ .name = "chr", .takes = &.{I}, .gives = T, .run = chr },
    .{ .name = "strlen", .takes = &.{T}, .gives = I, .run = strlen },
    .{ .name = "bit_length", .takes = &.{T}, .gives = I, .run = bitLength },
    .{ .name = "split_part", .takes = &.{ T, T, I }, .gives = T, .run = splitPart },
    .{ .name = "translate", .takes = &.{ T, T, T }, .gives = T, .run = translate },
    .{ .name = "md5", .takes = &.{T}, .gives = T, .run = hash(std.crypto.hash.Md5) },
    .{ .name = "sha1", .takes = &.{T}, .gives = T, .run = hash(std.crypto.hash.Sha1) },
    .{ .name = "sha256", .takes = &.{T}, .gives = T, .run = hash(std.crypto.hash.sha2.Sha256) },
    .{ .name = "hex", .takes = &.{T}, .gives = T, .run = hexText },
    .{ .name = "to_hex", .takes = &.{T}, .gives = T, .run = hexText },
    .{ .name = "hex", .takes = &.{I}, .gives = T, .run = hexInt },
    .{ .name = "to_hex", .takes = &.{I}, .gives = T, .run = hexInt },
    .{ .name = "bin", .takes = &.{I}, .gives = T, .run = binInt },
    .{ .name = "to_binary", .takes = &.{I}, .gives = T, .run = binInt },
    .{ .name = "to_base", .takes = &.{ I, I }, .gives = T, .run = toBase },
    .{ .name = "to_base", .takes = &.{ I, I, I }, .gives = T, .run = toBase },
    .{ .name = "levenshtein", .takes = &.{ T, T }, .gives = I, .run = levenshtein },
    .{ .name = "editdist3", .takes = &.{ T, T }, .gives = I, .run = levenshtein },
    .{ .name = "damerau_levenshtein", .takes = &.{ T, T }, .gives = I, .run = damerau },
    .{ .name = "hamming", .takes = &.{ T, T }, .gives = I, .run = hamming },
    .{ .name = "mismatches", .takes = &.{ T, T }, .gives = I, .run = hamming },
    .{ .name = "jaccard", .takes = &.{ T, T }, .gives = D, .run = jaccard },
    .{ .name = "jaro_similarity", .takes = &.{ T, T }, .gives = D, .run = jaroPlain },
    .{ .name = "jaro_winkler_similarity", .takes = &.{ T, T }, .gives = D, .run = jaroWinkler },
    .{ .name = "contains", .takes = &.{ T, T }, .gives = .boolean, .run = contains },
    .{ .name = "starts_with", .takes = &.{ T, T }, .gives = .boolean, .run = startsWith },
    .{ .name = "prefix", .takes = &.{ T, T }, .gives = .boolean, .run = startsWith },
    .{ .name = "ends_with", .takes = &.{ T, T }, .gives = .boolean, .run = endsWith },
    .{ .name = "suffix", .takes = &.{ T, T }, .gives = .boolean, .run = endsWith },
    .{ .name = "strpos", .takes = &.{ T, T }, .gives = I, .run = strpos },
    .{ .name = "instr", .takes = &.{ T, T }, .gives = I, .run = strpos },
    .{ .name = "position", .takes = &.{ T, T }, .gives = I, .run = strpos },
    .{ .name = "replace", .takes = &.{ T, T, T }, .gives = T, .run = replace },
    .{ .name = "left", .takes = &.{ T, I }, .gives = T, .run = left },
    .{ .name = "right", .takes = &.{ T, I }, .gives = T, .run = right },
    .{ .name = "substring", .takes = &.{ T, I, I }, .gives = T, .run = substring },
    .{ .name = "substr", .takes = &.{ T, I, I }, .gives = T, .run = substring },
    .{ .name = "substring", .takes = &.{ T, I }, .gives = T, .run = substring },
    .{ .name = "substr", .takes = &.{ T, I }, .gives = T, .run = substring },
    .{ .name = "strip_accents", .takes = &.{T}, .gives = T, .run = stripAccents },
    .{ .name = "url_encode", .takes = &.{T}, .gives = T, .run = urlEncode },
    .{ .name = "url_decode", .takes = &.{T}, .gives = T, .run = urlDecode },
    .{ .name = "parse_filename", .takes = &.{T}, .gives = T, .run = filename },
    .{ .name = "parse_filename", .takes = &.{ T, .boolean }, .gives = T, .run = filename },
    .{ .name = "parse_dirname", .takes = &.{T}, .gives = T, .run = dirname },
    .{ .name = "parse_dirpath", .takes = &.{T}, .gives = T, .run = dirpath },
    .{ .name = "regexp_matches", .takes = &.{ T, T }, .gives = .boolean, .run = regexpMatches },
    .{ .name = "regexp_matches", .takes = &.{ T, T, T }, .gives = .boolean, .run = regexpMatches },
    .{ .name = "regexp_full_match", .takes = &.{ T, T }, .gives = .boolean, .run = regexpFull },
    .{ .name = "regexp_full_match", .takes = &.{ T, T, T }, .gives = .boolean, .run = regexpFull },
    .{ .name = "regexp_replace", .takes = &.{ T, T, T }, .gives = T, .run = regexpReplace },
    .{ .name = "regexp_replace", .takes = &.{ T, T, T, T }, .gives = T, .run = regexpReplace },
    .{ .name = "regexp_extract", .takes = &.{ T, T }, .gives = T, .run = regexpExtract },
    .{ .name = "regexp_extract", .takes = &.{ T, T, I }, .gives = T, .run = regexpExtract },
    .{ .name = "regexp_extract", .takes = &.{ T, T, I, T }, .gives = T, .run = regexpExtract },
    .{ .name = "regexp_escape", .takes = &.{T}, .gives = T, .run = regexpEscape },
    // Bytes
    .{ .name = "encode", .takes = &.{T}, .gives = .blob, .run = sameBytes },
    .{ .name = "decode", .takes = &.{.blob}, .gives = T, .run = decodeText },
    .{ .name = "from_hex", .takes = &.{T}, .gives = .blob, .run = fromHex },
    .{ .name = "unhex", .takes = &.{T}, .gives = .blob, .run = fromHex },
    .{ .name = "hex", .takes = &.{.blob}, .gives = T, .run = hexText },
    .{ .name = "to_hex", .takes = &.{.blob}, .gives = T, .run = hexText },
    .{ .name = "octet_length", .takes = &.{.blob}, .gives = I, .run = strlen },
    .{ .name = "base64", .takes = &.{.blob}, .gives = T, .run = toBase64 },
    .{ .name = "to_base64", .takes = &.{.blob}, .gives = T, .run = toBase64 },
    .{ .name = "from_base64", .takes = &.{T}, .gives = .blob, .run = fromBase64 },
    .{ .name = "md5", .takes = &.{.blob}, .gives = T, .run = hash(std.crypto.hash.Md5) },
    .{ .name = "sha1", .takes = &.{.blob}, .gives = T, .run = hash(std.crypto.hash.Sha1) },
    .{ .name = "sha256", .takes = &.{.blob}, .gives = T, .run = hash(std.crypto.hash.sha2.Sha256) },
    // Numbers
    .{ .name = "atan2", .takes = &.{ D, D }, .gives = D, .run = double2(atan2) },
    .{ .name = "fmod", .takes = &.{ D, D }, .gives = D, .run = double2(fmod) },
    .{ .name = "fdiv", .takes = &.{ D, D }, .gives = D, .run = double2(fdiv) },
    .{ .name = "float_rest", .takes = &.{ D, D }, .gives = D, .run = floatRest },
    .{ .name = "float_divide", .takes = &.{ D, D }, .gives = D, .run = floatDivide },
    .{ .name = "round_even", .takes = &.{ D, I }, .gives = D, .run = roundEven },
    .{ .name = "roundbankers", .takes = &.{ D, I }, .gives = D, .run = roundEven },
    .{ .name = "factorial", .takes = &.{I}, .gives = I, .run = factorial },
    .{ .name = "gcd", .takes = &.{ I, I }, .gives = I, .run = gcd },
    .{ .name = "greatest_common_divisor", .takes = &.{ I, I }, .gives = I, .run = gcd },
    .{ .name = "lcm", .takes = &.{ I, I }, .gives = I, .run = lcm },
    .{ .name = "least_common_multiple", .takes = &.{ I, I }, .gives = I, .run = lcm },
    .{ .name = "isnan", .takes = &.{D}, .gives = .boolean, .run = isNan },
    .{ .name = "isinf", .takes = &.{D}, .gives = .boolean, .run = isInf },
    .{ .name = "isfinite", .takes = &.{D}, .gives = .boolean, .run = isFinite },
    .{ .name = "isinf", .takes = &.{.timestamp}, .gives = .boolean, .run = isEndless },
    .{ .name = "isfinite", .takes = &.{.timestamp}, .gives = .boolean, .run = isTime },
    .{ .name = "xor", .takes = &.{ I, I }, .gives = I, .run = bitXor },
    .{ .name = "bits_and", .takes = &.{ I, I }, .gives = I, .run = bitAnd },
    .{ .name = "bits_or", .takes = &.{ I, I }, .gives = I, .run = bitOr },
    .{ .name = "bits_not", .takes = &.{I}, .gives = I, .run = bitNot },
    .{ .name = "bits_left", .takes = &.{ I, I }, .gives = I, .run = shiftLeft },
    .{ .name = "bits_right", .takes = &.{ I, I }, .gives = I, .run = shiftRight },
    .{ .name = "bit_count", .takes = &.{I}, .gives = I, .run = bitCount },
    .{ .name = "log", .takes = &.{ D, D }, .gives = D, .run = logOf },
    // Dates and times
    .{ .name = "make_date", .takes = &.{ I, I, I }, .gives = .date, .run = makeDate },
    .{ .name = "make_timestamp", .takes = &.{ I, I, I, I, I, D }, .gives = .timestamp, .run = makeTimestamp },
    .{ .name = "make_timestamp", .takes = &.{I}, .gives = .timestamp, .run = microsToTimestamp },
    .{ .name = "epoch_ms", .takes = &.{I}, .gives = .timestamp, .run = millisToTimestamp },
    .{ .name = "epoch_ms", .takes = &.{.timestamp}, .gives = I, .run = epochMs },
    .{ .name = "epoch_us", .takes = &.{.timestamp}, .gives = I, .run = epochUs },
    .{ .name = "epoch_ns", .takes = &.{.timestamp}, .gives = I, .run = epochNs },
    .{ .name = "isoyear", .takes = &.{.date}, .gives = I, .run = isoYear },
    .{ .name = "yearweek", .takes = &.{.date}, .gives = I, .run = yearWeek },
    .{ .name = "century", .takes = &.{.date}, .gives = I, .run = century },
    .{ .name = "millennium", .takes = &.{.date}, .gives = I, .run = millennium },
    .{ .name = "era", .takes = &.{.date}, .gives = I, .run = era },
    .{ .name = "julian", .takes = &.{.timestamp}, .gives = D, .run = julian },
    .{ .name = "strptime", .takes = &.{ T, T }, .gives = .timestamp, .run = strptime },
    .{ .name = "try_strptime", .takes = &.{ T, T }, .gives = .timestamp, .run = tryStrptime },
    .{ .name = "strftime", .takes = &.{ .timestamp, T }, .gives = T, .run = strftime },
    .{ .name = "date_sub", .takes = &.{ T, .timestamp, .timestamp }, .gives = I, .run = dateSub },
    .{ .name = "datesub", .takes = &.{ T, .timestamp, .timestamp }, .gives = I, .run = dateSub },
    .{ .name = "week_diff", .takes = &.{ .date, .date }, .gives = I, .run = weekDiff },
    .{ .name = "make_time", .takes = &.{ I, I, D }, .gives = .time, .run = makeTime },
    .{ .name = "age", .takes = &.{ .timestamp, .timestamp }, .gives = .interval, .run = age },
    .{ .name = "part_of", .takes = &.{ T, .time }, .gives = I, .run = partOfTime },
    .{ .name = "part_of", .takes = &.{ T, .interval }, .gives = I, .run = partOfSpan },
    .{ .name = "epoch", .takes = &.{.time}, .gives = D, .run = epochOfTime },
    .{ .name = "epoch", .takes = &.{.interval}, .gives = D, .run = epochOfSpan },
    .{ .name = "to_years", .takes = &.{I}, .gives = .interval, .run = unitSpan(.year) },
    .{ .name = "to_months", .takes = &.{I}, .gives = .interval, .run = unitSpan(.month) },
    .{ .name = "to_days", .takes = &.{I}, .gives = .interval, .run = unitSpan(.day) },
    .{ .name = "to_weeks", .takes = &.{I}, .gives = .interval, .run = unitSpan(.week) },
    .{ .name = "to_hours", .takes = &.{I}, .gives = .interval, .run = unitSpan(.hour) },
    .{ .name = "to_minutes", .takes = &.{I}, .gives = .interval, .run = unitSpan(.minute) },
    .{ .name = "to_seconds", .takes = &.{I}, .gives = .interval, .run = unitSpan(.second) },
    .{ .name = "to_milliseconds", .takes = &.{I}, .gives = .interval, .run = unitSpan(.millisecond) },
    .{ .name = "to_microseconds", .takes = &.{I}, .gives = .interval, .run = unitSpan(.microsecond) },
    .{ .name = "to_quarters", .takes = &.{I}, .gives = .interval, .run = unitSpan(.quarter) },
    .{ .name = "to_decades", .takes = &.{I}, .gives = .interval, .run = unitSpan(.decade) },
    .{ .name = "to_centuries", .takes = &.{I}, .gives = .interval, .run = unitSpan(.century) },
    .{ .name = "to_millennia", .takes = &.{I}, .gives = .interval, .run = unitSpan(.millennium) },
    .{ .name = "to_seconds", .takes = &.{D}, .gives = .interval, .run = partSpan(1e6) },
    .{ .name = "to_milliseconds", .takes = &.{D}, .gives = .interval, .run = partSpan(1e3) },
    .{ .name = "start_of_isoyear", .takes = &.{.timestamp}, .gives = .timestamp, .run = startOfIsoYear },
    .{ .name = "to_timestamp", .takes = &.{D}, .gives = .timestamp, .run = fromEpoch },
    .{ .name = "bucket_from", .takes = &.{ I, I, .timestamp, .timestamp }, .gives = .timestamp, .run = timeBucket },
    // An interval as its months and microseconds.
    .{ .name = "bucket_of", .takes = &.{ I, I, .timestamp }, .gives = .timestamp, .run = timeBucket },
    .{ .name = "shift_time", .takes = &.{ .timestamp, I, I }, .gives = .timestamp, .run = shiftTime },
};

fn boolean(v: bool) Value {
    return .{ .int = @intFromBool(v) };
}

// --- Text

fn lowered(c: *Context, text: []const u8) Error![]const u8 {
    return unicode.map(c.arena, text, unicode.lower);
}

fn likePlain(_: *Context, a: []const Value) Error!Value {
    return boolean(like(a[0].text, a[1].text, null));
}

fn likeEscape(c: *Context, a: []const Value) Error!Value {
    if (a[2].text.len > 1) return c.refuse("the text after ESCAPE must be one byte");
    return boolean(like(a[0].text, a[1].text, if (a[2].text.len == 0) null else a[2].text[0]));
}

fn ilikeEscape(c: *Context, a: []const Value) Error!Value {
    return likeEscape(c, &.{ .{ .text = try lowered(c, a[0].text) }, .{ .text = try lowered(c, a[1].text) }, a[2] });
}

/// `%` stands for any text, and `_` for one character. What follows `escape` stands for itself.
pub fn like(text: []const u8, pattern: []const u8, escape: ?u8) bool {
    var t: usize = 0;
    var p: usize = 0;
    var star: ?usize = null; // where the pattern goes on after the last %
    var from: usize = 0;
    while (true) {
        if (p < pattern.len) {
            const special = pattern[p] != escape;
            if (special and pattern[p] == '%') {
                p += 1;
                star = p;
                from = t;
                continue;
            }
            if (t < text.len) {
                if (special and pattern[p] == '_') {
                    t += unicode.decode(text[t..])[1];
                    p += 1;
                    continue;
                }
                const at = if (special) p else p + 1;
                if (at < pattern.len and pattern[at] == text[t]) {
                    t += 1;
                    p = at + 1;
                    continue;
                }
            }
        } else if (t == text.len) return true;
        if (from >= text.len) return false;
        p = star orelse return false;
        from += 1;
        t = from;
    }
}

fn globText(c: *Context, a: []const Value) Error!Value {
    _ = c;
    return boolean(glob(a[0].text, a[1].text));
}

/// `*`, `?` and sets such as [a-z] or [!a].
pub fn glob(text: []const u8, pattern: []const u8) bool {
    var t: usize = 0;
    var p: usize = 0;
    var star: ?usize = null;
    var from: usize = 0;
    while (true) {
        if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            star = p;
            from = t;
            continue;
        }
        if (p == pattern.len and t == text.len) return true;
        if (p < pattern.len and t < text.len) one: {
            switch (pattern[p]) {
                '?' => p += 1,
                '[' => {
                    var i = p + 1;
                    const not = i < pattern.len and pattern[i] == '!';
                    if (not) i += 1;
                    const first = i;
                    var in = false;
                    while (i < pattern.len and (pattern[i] != ']' or i == first)) {
                        if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
                            in = in or (text[t] >= pattern[i] and text[t] <= pattern[i + 2]);
                            i += 3;
                        } else {
                            in = in or text[t] == pattern[i];
                            i += 1;
                        }
                    }
                    if (i == pattern.len or in == not) break :one;
                    p = i + 1;
                },
                '\\' => {
                    if (p + 1 == pattern.len or pattern[p + 1] != text[t]) break :one;
                    p += 2;
                },
                else => |x| {
                    if (x != text[t]) break :one;
                    p += 1;
                },
            }
            t += 1;
            continue;
        }
        if (from >= text.len) return false;
        p = star orelse return false;
        from += 1;
        t = from;
    }
}

const longest = 1 << 26;

fn pad(c: *Context, a: []const Value, before: bool) Error!Value {
    const text = a[0].text;
    const wanted = sizeOf(a[1].int);
    if (wanted > longest) return c.refuse("the text gets too long");
    const have = count(text);
    if (have >= wanted) return .{ .text = text[0..skip(text, wanted)] };
    const with = a[2].text;
    if (with.len == 0) return c.refuse("there is nothing to pad with");
    var out: std.ArrayList(u8) = .empty;
    if (!before) try out.appendSlice(c.arena, text);
    var need = wanted - have;
    const all = count(with);
    while (need >= all) : (need -= all) try out.appendSlice(c.arena, with);
    try out.appendSlice(c.arena, with[0..skip(with, need)]);
    if (before) try out.appendSlice(c.arena, text);
    return .{ .text = out.items };
}

fn lpad(c: *Context, a: []const Value) Error!Value {
    return pad(c, a, true);
}

fn rpad(c: *Context, a: []const Value) Error!Value {
    return pad(c, a, false);
}

fn repeat(c: *Context, a: []const Value) Error!Value {
    const n = sizeOf(a[1].int);
    const text = a[0].text;
    if (text.len == 0) return a[0];
    if (text.len *| n > longest) return c.refuse("the text gets too long");
    const out = try c.arena.alloc(u8, text.len * n);
    for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    return .{ .text = out };
}

fn within(set: []const u8, x: u21) bool {
    var i: usize = 0;
    while (i < set.len) {
        const y, const n = unicode.decode(set[i..]);
        if (x == y) return true;
        i += n;
    }
    return false;
}

fn trimmed(text: []const u8, set: []const u8, start: bool, end: bool) Value {
    var from: usize = 0;
    while (start and from < text.len) {
        const x, const n = unicode.decode(text[from..]);
        if (!within(set, x)) break;
        from += n;
    }
    // Where the last character that stays ends.
    var to = if (end) from else text.len;
    var i = from;
    while (end and i < text.len) {
        const x, const n = unicode.decode(text[i..]);
        i += n;
        if (!within(set, x)) to = i;
    }
    return .{ .text = text[from..to] };
}

fn trimBoth(_: *Context, a: []const Value) Error!Value {
    return trimmed(a[0].text, a[1].text, true, true);
}
fn trimLeft(_: *Context, a: []const Value) Error!Value {
    return trimmed(a[0].text, a[1].text, true, false);
}
fn trimRight(_: *Context, a: []const Value) Error!Value {
    return trimmed(a[0].text, a[1].text, false, true);
}

fn codeOf(_: *Context, a: []const Value) Error!Value {
    return .{ .int = if (a[0].text.len == 0) 0 else unicode.decode(a[0].text)[0] };
}

fn codeOrMinus(_: *Context, a: []const Value) Error!Value {
    return .{ .int = if (a[0].text.len == 0) -1 else unicode.decode(a[0].text)[0] };
}

fn chr(c: *Context, a: []const Value) Error!Value {
    const bytes = try c.arena.alloc(u8, 4);
    const code = std.math.cast(u21, a[0].int) orelse return c.refuse("chr needs the code of a character");
    const n = std.unicode.utf8Encode(code, bytes[0..4]) catch return c.refuse("chr needs the code of a character");
    return .{ .text = bytes[0..n] };
}

fn strlen(_: *Context, a: []const Value) Error!Value {
    return .{ .int = @intCast(a[0].text.len) };
}

fn bitLength(_: *Context, a: []const Value) Error!Value {
    return .{ .int = @intCast(a[0].text.len * 8) };
}

fn splitPart(_: *Context, a: []const Value) Error!Value {
    const text = a[0].text;
    const by = a[1].text;
    var n = a[2].int;
    if (n == 0) return .{ .text = "" };
    if (by.len == 0) return .{ .text = if (n == 1 or n == -1) text else "" };
    if (n < 0) n += @as(i64, @intCast(std.mem.count(u8, text, by))) + 2;
    if (n < 1) return .{ .text = "" };
    var parts = std.mem.splitSequence(u8, text, by);
    while (parts.next()) |part| {
        n -= 1;
        if (n == 0) return .{ .text = part };
    }
    return .{ .text = "" };
}

fn translate(c: *Context, a: []const Value) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    const text = a[0].text;
    var i: usize = 0;
    while (i < text.len) {
        const x, const n = unicode.decode(text[i..]);
        defer i += n;
        // The place in the second text says which one of the third takes over.
        var from = a[1].text;
        var to = a[2].text;
        const new: ?[]const u8 = while (from.len > 0) {
            const y, const m = unicode.decode(from);
            const k = if (to.len > 0) unicode.decode(to)[1] else 0;
            if (x == y) break to[0..k];
            from = from[m..];
            to = to[k..];
        } else null;
        try out.appendSlice(c.arena, new orelse text[i..][0..n]);
    }
    return .{ .text = out.items };
}

fn hash(comptime H: type) *const fn (*Context, []const Value) Error!Value {
    return struct {
        fn f(c: *Context, a: []const Value) Error!Value {
            var digest: [H.digest_length]u8 = undefined;
            H.hash(a[0].text, &digest, .{});
            return .{ .text = try c.arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) };
        }
    }.f;
}

fn hexText(c: *Context, a: []const Value) Error!Value {
    const out = try c.arena.alloc(u8, a[0].text.len * 2);
    for (a[0].text, 0..) |x, i| {
        out[i * 2] = "0123456789ABCDEF"[x >> 4];
        out[i * 2 + 1] = "0123456789ABCDEF"[x & 15];
    }
    return .{ .text = out };
}

fn hexInt(c: *Context, a: []const Value) Error!Value {
    return .{ .text = try std.fmt.allocPrint(c.arena, "{X}", .{@as(u64, @bitCast(a[0].int))}) };
}

fn binInt(c: *Context, a: []const Value) Error!Value {
    return .{ .text = try std.fmt.allocPrint(c.arena, "{b}", .{@as(u64, @bitCast(a[0].int))}) };
}

fn toBase(c: *Context, a: []const Value) Error!Value {
    if (a[0].int < 0) return c.refuse("to_base needs a number that is not negative");
    const base = a[1].int;
    if (base < 2 or base > 36) return c.refuse("the base must be between 2 and 36");
    const least = if (a.len > 2) a[2].int else 0;
    if (least < 0 or least > 64) return c.refuse("the length must be between 0 and 64");
    var buffer: [64]u8 = @splat('0');
    var at: usize = 64;
    var v = a[0].int;
    while (v > 0 or at == 64) {
        at -= 1;
        buffer[at] = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"[@intCast(@rem(v, base))];
        v = @divTrunc(v, base);
    }
    return .{ .text = try c.arena.dupe(u8, buffer[@min(at, 64 - @as(usize, @intCast(least)))..]) };
}

fn points(c: *Context, text: []const u8) Error![]const u21 {
    const out = try c.arena.alloc(u21, text.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < text.len) : (n += 1) {
        out[n], const size = unicode.decode(text[i..]);
        i += size;
    }
    return out[0..n];
}

fn levenshtein(c: *Context, a: []const Value) Error!Value {
    const x = try points(c, a[0].text);
    const y = try points(c, a[1].text);
    const row = try c.numbers(y.len + 1);
    for (row, 0..) |*r, i| r.* = i;
    for (x, 1..) |p, i| {
        var before = row[0];
        row[0] = i;
        for (y, 1..) |q, k| {
            const cost = before + @intFromBool(p != q);
            before = row[k];
            row[k] = @min(cost, before + 1, row[k - 1] + 1);
        }
    }
    return .{ .int = @intCast(row[y.len]) };
}

fn damerau(c: *Context, a: []const Value) Error!Value {
    const x = try points(c, a[0].text);
    const y = try points(c, a[1].text);
    if (x.len *| y.len > 1 << 24) return c.refuse("damerau_levenshtein needs shorter texts");
    const w = y.len + 2;
    const d = try c.numbers((x.len + 2) * w);
    const most = x.len + y.len;
    d[0] = most;
    for (0..x.len + 1) |i| {
        d[(i + 1) * w] = most;
        d[(i + 1) * w + 1] = i;
    }
    for (0..y.len + 1) |k| {
        d[k + 1] = most;
        d[w + k + 1] = k;
    }
    // For each character of y, where x had it last.
    const last = try c.arena.alloc(usize, y.len);
    @memset(last, 0);
    for (x, 1..) |p, i| {
        var same: usize = 0;
        for (y, 1..) |q, k| {
            const row = last[k - 1];
            const column = same;
            if (p == q) same = k;
            d[(i + 1) * w + k + 1] = @min(
                d[i * w + k] + @intFromBool(p != q),
                d[(i + 1) * w + k] + 1,
                d[i * w + k + 1] + 1,
                d[row * w + column] + (i - row - 1) + 1 + (k - column - 1),
            );
        }
        for (y, last) |q, *to| if (p == q) {
            to.* = i;
        };
    }
    return .{ .int = @intCast(d[(x.len + 1) * w + y.len + 1]) };
}

fn hamming(c: *Context, a: []const Value) Error!Value {
    const p = try points(c, a[0].text);
    const q = try points(c, a[1].text);
    if (p.len != q.len) return c.refuse("hamming needs texts of the same length");
    if (p.len == 0) return c.refuse("hamming needs texts that are not empty");
    var n: i64 = 0;
    for (p, q) |x, y| n += @intFromBool(x != y);
    return .{ .int = n };
}

fn jaccard(c: *Context, a: []const Value) Error!Value {
    if (a[0].text.len == 0 or a[1].text.len == 0) return c.refuse("jaccard needs texts that are not empty");
    var set: std.AutoHashMapUnmanaged(u21, bool) = .empty;
    for (try points(c, a[0].text)) |x| try set.put(c.arena, x, false);
    var both: f64 = 0;
    for (try points(c, a[1].text)) |x| {
        const e = try set.getOrPut(c.arena, x);
        if (e.found_existing and !e.value_ptr.*) both += 1;
        // Counted, or not in the first one.
        e.value_ptr.* = true;
    }
    return .{ .double = both / @as(f64, @floatFromInt(set.count())) };
}

fn jaro(c: *Context, x: []const u21, y: []const u21) Error!f64 {
    if (x.len == 0 and y.len == 0) return 1;
    if (x.len == 0 or y.len == 0) return 0;
    const range = @max(x.len, y.len) / 2 -| 1;
    const used = try c.numbers(x.len + y.len);
    @memset(used, 0);
    const of_x = used[0..x.len];
    const of_y = used[x.len..];
    var n: f64 = 0;
    for (x, of_x, 0..) |p, *u, i| {
        for (@min(i -| range, y.len)..@min(i + range + 1, y.len)) |k| if (of_y[k] == 0 and y[k] == p) {
            of_y[k] = 1;
            u.* = 1;
            n += 1;
            break;
        };
    }
    if (n == 0) return 0;
    var moved: f64 = 0;
    var k: usize = 0;
    for (x, of_x) |p, u| if (u == 1) {
        while (of_y[k] == 0) k += 1;
        moved += @floatFromInt(@intFromBool(y[k] != p));
        k += 1;
    };
    return (n / @as(f64, @floatFromInt(x.len)) + n / @as(f64, @floatFromInt(y.len)) + (n - @floor(moved / 2)) / n) / 3;
}

fn jaroPlain(c: *Context, a: []const Value) Error!Value {
    return .{ .double = try jaro(c, try points(c, a[0].text), try points(c, a[1].text)) };
}

fn jaroWinkler(c: *Context, a: []const Value) Error!Value {
    const x = try points(c, a[0].text);
    const y = try points(c, a[1].text);
    const s = try jaro(c, x, y);
    var same: usize = 0;
    while (same < @min(4, x.len, y.len) and x[same] == y[same]) same += 1;
    return .{ .double = if (s > 0.7) s + @as(f64, @floatFromInt(same)) * 0.1 * (1 - s) else s };
}

fn contains(_: *Context, a: []const Value) Error!Value {
    return boolean(std.mem.find(u8, a[0].text, a[1].text) != null);
}
fn startsWith(_: *Context, a: []const Value) Error!Value {
    return boolean(std.mem.startsWith(u8, a[0].text, a[1].text));
}
fn endsWith(_: *Context, a: []const Value) Error!Value {
    return boolean(std.mem.endsWith(u8, a[0].text, a[1].text));
}
fn strpos(_: *Context, a: []const Value) Error!Value {
    const at = std.mem.find(u8, a[0].text, a[1].text) orelse return .{ .int = 0 };
    return .{ .int = @intCast(count(a[0].text[0..at]) + 1) };
}

fn replace(c: *Context, a: []const Value) Error!Value {
    if (a[1].text.len == 0) return a[0];
    return .{ .text = try std.mem.replaceOwned(u8, c.arena, a[0].text, a[1].text, a[2].text) };
}

/// Every byte that does not continue a character starts one.
/// As a size, also where that has 32 bits. Negative numbers become 0.
fn sizeOf(n: i64) usize {
    return std.math.lossyCast(usize, n);
}

fn count(text: []const u8) usize {
    var n: usize = 0;
    for (text) |x| n += @intFromBool(x & 0xc0 != 0x80);
    return n;
}

/// How many bytes the first characters take.
fn skip(text: []const u8, n: usize) usize {
    var i: usize = 0;
    var left_ = n;
    while (left_ > 0 and i < text.len) : (left_ -= 1) i += unicode.decode(text[i..])[1];
    return i;
}

fn left(_: *Context, a: []const Value) Error!Value {
    const n = a[1].int;
    const text = a[0].text;
    return .{ .text = text[0..skip(text, if (n >= 0) sizeOf(n) else count(text) -| sizeOf(0 -| n))] };
}

fn right(_: *Context, a: []const Value) Error!Value {
    const n = a[1].int;
    const text = a[0].text;
    return .{ .text = text[skip(text, if (n >= 0) count(text) -| sizeOf(n) else sizeOf(0 -| n))..] };
}

/// Which characters a part has, from the first to behind the last. Null if it is empty.
pub fn partRange(all: i64, from: i64, given: ?i64) ?[2]usize {
    var start = if (from < 0) all +| from else from -| 1;
    var length = given orelse std.math.maxInt(i64);
    if (length < 0) {
        start +|= length;
        length = 0 -| length;
    }
    if (start < 0) {
        length +|= start;
        start = 0;
    }
    if (length <= 0) return null;
    const first = std.math.clamp(start, 0, all);
    return .{ @intCast(first), @intCast(std.math.clamp(start +| length, first, all)) };
}

fn substring(_: *Context, a: []const Value) Error!Value {
    const text = a[0].text;
    const from, const to = partRange(@intCast(count(text)), a[1].int, if (a.len > 2) a[2].int else null) orelse return .{ .text = text[0..0] };
    const at = skip(text, from);
    return .{ .text = text[at..][0..skip(text[at..], to - from)] };
}

fn stripAccents(c: *Context, a: []const Value) Error!Value {
    return .{ .text = try unicode.map(c.arena, a[0].text, unicode.plain) };
}

fn urlEncode(c: *Context, a: []const Value) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    for (a[0].text) |x| if (std.ascii.isAlphanumeric(x) or std.mem.indexOfScalar(u8, "_-~.", x) != null) {
        try out.append(c.arena, x);
    } else try out.print(c.arena, "%{X:0>2}", .{x});
    return .{ .text = out.items };
}

fn urlDecode(c: *Context, a: []const Value) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    const text = a[0].text;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '%' and i + 2 < text.len) if (std.fmt.parseInt(u8, text[i + 1 ..][0..2], 16) catch null) |x| {
            try out.append(c.arena, x);
            i += 2;
            continue;
        };
        try out.append(c.arena, text[i]);
    }
    if (!std.unicode.utf8ValidateSlice(out.items)) return c.refuse("url_decode gives bytes that are not UTF-8");
    return .{ .text = out.items };
}

fn filename(_: *Context, a: []const Value) Error!Value {
    const text = a[0].text;
    const name = if (std.mem.lastIndexOfAny(u8, text, "/\\")) |i| text[i + 1 ..] else text;
    const short = if (a.len > 1 and a[1].int != 0) if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| name[0..i] else name else name;
    return .{ .text = short };
}

fn dirname(_: *Context, a: []const Value) Error!Value {
    const text = a[0].text;
    return .{ .text = if (std.mem.indexOfAny(u8, text, "/\\")) |i| text[0..i] else "" };
}

fn dirpath(_: *Context, a: []const Value) Error!Value {
    const text = a[0].text;
    return .{ .text = if (std.mem.lastIndexOfAny(u8, text, "/\\")) |i| text[0..i] else "" };
}

fn regexpMatches(c: *Context, a: []const Value) Error!Value {
    const s = try c.compiled(a[1].text, if (a.len > 2) a[2].text else "", false);
    return boolean(s.matches(a[0].text, 0));
}

fn regexpFull(c: *Context, a: []const Value) Error!Value {
    const s = try c.compiled(a[1].text, if (a.len > 2) a[2].text else "", true);
    return boolean(s.matches(a[0].text, 0));
}

fn regexpExtract(c: *Context, a: []const Value) Error!Value {
    const s = try c.compiled(a[1].text, if (a.len > 3) a[3].text else "", false);
    const group = if (a.len > 2) a[2].int else 0;
    if (group < 0 or group >= s.regex.groups) return c.refuse("the regular expression has no such group");
    if (!s.find(a[0].text, 0)) return .{ .text = "" };
    const g: usize = @intCast(group * 2);
    return .{ .text = if (s.found[g + 1] == regex.Searcher.none) "" else a[0].text[s.found[g]..s.found[g + 1]] };
}

/// Where the matches of a pattern are, one after the other. Null if the group is not in it.
pub fn matchesOf(c: *Context, text: []const u8, pattern: []const u8, options: []const u8, group: usize) Error![]const ?[2]usize {
    const s = try c.compiled(pattern, options, false);
    if (group >= s.regex.groups) return c.refuse("the regular expression has no such group");
    var out: std.ArrayList(?[2]usize) = .empty;
    var from: usize = 0;
    while (from <= text.len and s.find(text, from)) {
        const start = s.found[0];
        const end = s.found[1];
        const a, const b = .{ s.found[group * 2], s.found[group * 2 + 1] };
        try out.append(c.arena, if (b == regex.Searcher.none) null else .{ a, b });
        if (end > start) {
            from = end;
        } else {
            if (start >= text.len) break;
            from = start + unicode.decode(text[start..])[1];
        }
    }
    return out.items;
}

fn regexpReplace(c: *Context, a: []const Value) Error!Value {
    const options = if (a.len > 3) a[3].text else "";
    const s = try c.compiled(a[1].text, options, false);
    const all = std.mem.indexOfScalar(u8, options, 'g') != null;
    const text = a[0].text;
    const by = a[2].text;
    var out: std.ArrayList(u8) = .empty;
    var done: usize = 0;
    var from: usize = 0;
    var last_end: ?usize = null;
    while (from <= text.len and s.find(text, from)) {
        const start = s.found[0];
        const end = s.found[1];
        if (start == end and last_end == start) {
            // An empty match right after another one does not count.
            if (start == text.len) break;
            from = start + unicode.decode(text[start..])[1];
            continue;
        }
        try out.appendSlice(c.arena, text[done..start]);
        var i: usize = 0;
        while (i < by.len) : (i += 1) {
            if (by[i] != '\\') {
                try out.append(c.arena, by[i]);
                continue;
            }
            i += 1;
            if (i == by.len) return c.refuse("the replacement ends with a backslash");
            if (by[i] == '\\') {
                try out.append(c.arena, '\\');
                continue;
            }
            if (!std.ascii.isDigit(by[i])) return c.refuse("a backslash in the replacement needs a digit after it");
            const g: usize = by[i] - '0';
            // As in RE2, nothing is replaced then.
            if (g >= s.regex.groups) return a[0];
            if (s.found[g * 2 + 1] != regex.Searcher.none) try out.appendSlice(c.arena, text[s.found[g * 2]..s.found[g * 2 + 1]]);
        }
        done = end;
        last_end = end;
        from = end;
        if (!all) break;
    }
    try out.appendSlice(c.arena, text[done..]);
    return .{ .text = out.items };
}

fn regexpEscape(c: *Context, a: []const Value) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    for (a[0].text) |x| {
        if (x < 0x80 and !std.ascii.isAlphanumeric(x) and x != '_') try out.append(c.arena, '\\');
        try out.append(c.arena, x);
    }
    return .{ .text = out.items };
}

// --- Numbers

fn double2(comptime f: fn (f64, f64) f64) *const fn (*Context, []const Value) Error!Value {
    return struct {
        fn run(_: *Context, a: []const Value) Error!Value {
            return .{ .double = f(a[0].double, a[1].double) };
        }
    }.run;
}

fn atan2(x: f64, y: f64) f64 {
    return std.math.atan2(x, y);
}
fn fmod(x: f64, y: f64) f64 {
    const r = if (y == 0) std.math.nan(f64) else @rem(x, y);
    return if (r != 0 and (r < 0) != (y < 0)) r + y else r;
}
fn fdiv(x: f64, y: f64) f64 {
    return @floor(x / y);
}

fn floatRest(_: *Context, a: []const Value) Error!Value {
    return .{ .double = if (a[1].double == 0) std.math.nan(f64) else @rem(a[0].double, a[1].double) };
}

fn floatDivide(_: *Context, a: []const Value) Error!Value {
    return if (a[1].double == 0) .null else .{ .double = a[0].double / a[1].double };
}

fn roundEven(_: *Context, a: []const Value) Error!Value {
    const unit = std.math.pow(f64, 10, @floatFromInt(std.math.clamp(a[1].int, -300, 300)));
    const v = a[0].double * unit;
    const low = @floor(v);
    const rest = v - low;
    const even = @mod(low, 2) == 0;
    const r = (if (rest < 0.5 or (rest == 0.5 and even)) low else low + 1) / unit;
    return .{ .double = if (std.math.isFinite(r)) r else a[0].double };
}

fn logOf(c: *Context, a: []const Value) Error!Value {
    if (a[0].double <= 0 or a[1].double <= 0) return c.refuse("the logarithm needs numbers above 0");
    return .{ .double = @log10(a[1].double) / @log10(a[0].double) };
}

fn factorial(c: *Context, a: []const Value) Error!Value {
    if (a[0].int < 0) return c.refuse("factorial needs a number that is not negative");
    if (a[0].int > 20) return c.refuse("a value does not fit in 64 bits");
    var r: i64 = 1;
    var i: i64 = 2;
    while (i <= a[0].int) : (i += 1) r *= i;
    return .{ .int = r };
}

fn divisor(x: i64, y: i64) u64 {
    return std.math.gcd(@abs(x), @abs(y));
}

fn fits(c: *Context, v: i128) Error!Value {
    return .{ .int = std.math.cast(i64, v) orelse return c.refuse("a value does not fit in 64 bits") };
}

fn gcd(c: *Context, a: []const Value) Error!Value {
    if (a[0].int == 0 and a[1].int == 0) return .{ .int = 0 };
    return fits(c, divisor(a[0].int, a[1].int));
}

fn lcm(c: *Context, a: []const Value) Error!Value {
    if (a[0].int == 0 or a[1].int == 0) return .{ .int = 0 };
    return fits(c, @divExact(@as(i128, @abs(a[0].int)) * @abs(a[1].int), divisor(a[0].int, a[1].int)));
}

fn isNan(_: *Context, a: []const Value) Error!Value {
    return boolean(std.math.isNan(a[0].double));
}
fn isInf(_: *Context, a: []const Value) Error!Value {
    return boolean(std.math.isInf(a[0].double));
}
fn isFinite(_: *Context, a: []const Value) Error!Value {
    return boolean(std.math.isFinite(a[0].double));
}
fn bitXor(_: *Context, a: []const Value) Error!Value {
    return .{ .int = a[0].int ^ a[1].int };
}
fn bitAnd(_: *Context, a: []const Value) Error!Value {
    return .{ .int = a[0].int & a[1].int };
}
fn bitOr(_: *Context, a: []const Value) Error!Value {
    return .{ .int = a[0].int | a[1].int };
}
fn bitNot(_: *Context, a: []const Value) Error!Value {
    return .{ .int = ~a[0].int };
}
fn bitCount(_: *Context, a: []const Value) Error!Value {
    return .{ .int = @popCount(a[0].int) };
}

fn shiftLeft(c: *Context, a: []const Value) Error!Value {
    if (a[0].int < 0 or a[1].int < 0) return c.refuse("<< needs numbers that are not negative");
    if (a[0].int == 0) return .{ .int = 0 };
    if (a[1].int > 62) return c.refuse("a value does not fit in 64 bits");
    return fits(c, @as(i128, a[0].int) << @intCast(a[1].int));
}

fn shiftRight(_: *Context, a: []const Value) Error!Value {
    return .{ .int = if (a[1].int < 0 or a[1].int > 63) 0 else a[0].int >> @intCast(a[1].int) };
}

// --- Dates and times

fn makeDate(c: *Context, a: []const Value) Error!Value {
    return .{ .int = table.dayOf(a[0].int, a[1].int, a[2].int) orelse return c.refuse("there is no such date") };
}

fn makeTimestamp(c: *Context, a: []const Value) Error!Value {
    const day = table.dayOf(a[0].int, a[1].int, a[2].int) orelse return c.refuse("there is no such date");
    const s = a[5].double;
    if (a[3].int < 0 or a[3].int > 23 or a[4].int < 0 or a[4].int > 59 or !(s >= 0 and s < 60)) return c.refuse("there is no such time");
    return .{ .int = day * day_micros + (a[3].int * 60 + a[4].int) * 60_000_000 + @as(i64, @intFromFloat(@round(s * 1e6))) };
}

fn inRange(c: *Context, micros: i128) Error!Value {
    if (@abs(micros) > @as(i128, table.max_days) * day_micros) return c.refuse("a date or timestamp is out of range");
    return .{ .int = @intCast(micros) };
}

fn microsToTimestamp(c: *Context, a: []const Value) Error!Value {
    return inRange(c, a[0].int);
}
fn millisToTimestamp(c: *Context, a: []const Value) Error!Value {
    return inRange(c, @as(i128, a[0].int) * 1000);
}
fn epochMs(_: *Context, a: []const Value) Error!Value {
    return .{ .int = @divFloor(a[0].int, 1000) };
}
fn epochUs(_: *Context, a: []const Value) Error!Value {
    return a[0];
}
fn epochNs(c: *Context, a: []const Value) Error!Value {
    return fits(c, @as(i128, a[0].int) * 1000);
}

fn thursday(day: i64) i64 {
    return day - @mod(day + 3, 7) + 3;
}

fn isoYear(_: *Context, a: []const Value) Error!Value {
    return .{ .int = table.dateFromDays(thursday(a[0].int)).year };
}

fn yearWeek(_: *Context, a: []const Value) Error!Value {
    const year = table.dateFromDays(thursday(a[0].int)).year;
    const week = table.changeTime(.part, .week, 0, true, a[0].int);
    return .{ .int = year * 100 + if (year > 0) week else -week };
}

fn hundreds(year: i64, size: i64) i64 {
    return if (year > 0) @divFloor(year - 1, size) + 1 else @divTrunc(year, size) - 1;
}

fn isEndless(_: *Context, a: []const Value) Error!Value {
    return boolean(@abs(a[0].int) >= table.infinite_time);
}
fn isTime(_: *Context, a: []const Value) Error!Value {
    return boolean(@abs(a[0].int) < table.infinite_time);
}

/// The Monday with which the ISO year starts.
fn startOfIsoYear(_: *Context, a: []const Value) Error!Value {
    if (@abs(a[0].int) >= table.infinite_time) return a[0];
    const day = @divFloor(a[0].int, day_micros);
    const year = table.dateFromDays(day - @mod(day + 3, 7) + 3).year;
    const fourth = table.daysOf(year, 1, 4);
    return .{ .int = (fourth - @mod(fourth + 3, 7)) * day_micros };
}

/// Any of the changes of time, for dates and timestamps of which some are infinite. The arguments
/// are the value, the change, its unit, and its number of months.
fn changeAny(c: *Context, a: []const Value) Error!Value {
    const is_date = c.types[0].kind == .date;
    const v = a[0].int;
    const what: std.meta.Tag(table.TimeChange) = @enumFromInt(a[1].int);
    const unit: table.TimeUnit = @enumFromInt(a[2].int);
    if (@abs(v) >= @as(u64, if (is_date) table.infinite_date else table.infinite_time)) return switch (what) {
        .to_date, .last_day => .{ .int = @as(i64, std.math.sign(v)) * table.infinite_date },
        .to_timestamp, .truncate, .add_months => .{ .int = @as(i64, std.math.sign(v)) * table.infinite_time },
        else => .null,
    };
    if (@abs(v) > @as(u64, if (is_date) table.max_days else table.max_days * day_micros)) return c.refuse("a date or timestamp is out of range");
    return .{ .int = switch (what) {
        inline else => |tag| table.changeTime(tag, unit, a[3].int, is_date, v),
    } };
}

fn century(_: *Context, a: []const Value) Error!Value {
    return .{ .int = hundreds(table.dateFromDays(a[0].int).year, 100) };
}
fn millennium(_: *Context, a: []const Value) Error!Value {
    return .{ .int = hundreds(table.dateFromDays(a[0].int).year, 1000) };
}
fn era(_: *Context, a: []const Value) Error!Value {
    return .{ .int = @intFromBool(table.dateFromDays(a[0].int).year > 0) };
}
fn julian(_: *Context, a: []const Value) Error!Value {
    return .{ .double = 2440588 + @as(f64, @floatFromInt(a[0].int)) / day_micros };
}

fn strptime(c: *Context, a: []const Value) Error!Value {
    const v = try parseTime(c, a[0].text, a[1].text, null) orelse return c.refuse("a text does not have the format of strptime");
    return .{ .int = v };
}

fn strptimeZoned(c: *Context, a: []const Value) Error!Value {
    const v = try tryStrptimeZoned(c, a);
    return if (v == .null) c.refuse("a text does not have the format of strptime") else v;
}

fn tryStrptimeZoned(c: *Context, a: []const Value) Error!Value {
    var zone: Offset = .{ .zones = @ptrFromInt(@as(usize, @intCast(a[2].int))) };
    const local = try parseTime(c, a[0].text, a[1].text, &zone) orelse return .null;
    return .{ .int = if (zone.zone) |z| z.toUtc(local) else local - zone.seconds * 1_000_000 };
}

/// What a text says about its zone.
const Offset = struct { zones: *const std.ArrayList(*const zones.Zone), seconds: i64 = 0, zone: ?*const zones.Zone = null };

fn tryStrptime(c: *Context, a: []const Value) Error!Value {
    return if (try parseTime(c, a[0].text, a[1].text, null)) |v| .{ .int = v } else .null;
}

/// Null if the text does not have the format.
pub fn parseTime(c: *Context, text: []const u8, format: []const u8, offset: ?*Offset) Error!?i64 {
    var year: i64 = 1900;
    var month: i64 = 1;
    var day: i64 = 1;
    var hour: i64 = 0;
    var minute: i64 = 0;
    var second: i64 = 0;
    var micros: i64 = 0;
    var of_year: ?i64 = null;
    var afternoon: ?bool = null;
    var t: usize = 0;
    var i: usize = 0;
    while (t < text.len and std.ascii.isWhitespace(text[t])) t += 1;
    while (i < format.len) : (i += 1) {
        const f = format[i];
        if (std.ascii.isWhitespace(f)) {
            // Any space stands for any number of them.
            if (t < text.len and !std.ascii.isWhitespace(text[t])) return null;
            while (t < text.len and std.ascii.isWhitespace(text[t])) t += 1;
            continue;
        }
        if (f != '%') {
            if (t == text.len or text[t] != f) return null;
            t += 1;
            continue;
        }
        i += 1;
        if (i < format.len and format[i] == '-') i += 1;
        if (i == format.len) return c.refuse("the format of strptime ends with %");
        const number = struct {
            fn read(s: []const u8, at: *usize, most: usize) ?i64 {
                const start = at.*;
                while (at.* < s.len and at.* - start < most and std.ascii.isDigit(s[at.*])) at.* += 1;
                return std.fmt.parseInt(i64, s[start..at.*], 10) catch null;
            }
            fn name(s: []const u8, at: *usize, names: []const []const u8, short: bool) ?i64 {
                for (names, 0..) |n, k| {
                    const word = if (short) n[0..3] else n;
                    if (std.ascii.startsWithIgnoreCase(s[at.*..], word)) {
                        at.* += word.len;
                        return @intCast(k);
                    }
                }
                return null;
            }
        };
        switch (format[i]) {
            'Y' => {
                const start = t;
                year = number.read(text, &t, 4) orelse return null;
                if (t - start != 4) return null;
            },
            'y' => {
                year = number.read(text, &t, 2) orelse return null;
                year += if (year < 69) 2000 else 1900;
            },
            'm' => month = number.read(text, &t, 2) orelse return null,
            'd' => day = number.read(text, &t, 2) orelse return null,
            'H' => hour = number.read(text, &t, 2) orelse return null,
            'I' => {
                hour = number.read(text, &t, 2) orelse return null;
                if (hour < 1 or hour > 12) return null;
                if (afternoon == null) afternoon = false;
            },
            'M' => minute = number.read(text, &t, 2) orelse return null,
            'S' => second = number.read(text, &t, 2) orelse return null,
            'j' => of_year = number.read(text, &t, 3) orelse return null,
            'f', 'g' => {
                const start = t;
                micros = number.read(text, &t, if (format[i] == 'f') 6 else 3) orelse return null;
                for (t - start..6) |_| micros *= 10;
            },
            'b' => month = 1 + (number.name(text, &t, &write.months, true) orelse return null),
            'B' => month = 1 + (number.name(text, &t, &write.months, false) orelse return null),
            'a' => _ = number.name(text, &t, &write.weekdays, true) orelse return null,
            'A' => _ = number.name(text, &t, &write.weekdays, false) orelse return null,
            'p' => {
                if (text.len < t + 2 or (text[t + 1] | 0x20) != 'm') return null;
                afternoon = switch (text[t] | 0x20) {
                    'a' => false,
                    'p' => true,
                    else => return null,
                };
                t += 2;
            },
            '%' => {
                if (t == text.len or text[t] != '%') return null;
                t += 1;
            },
            'z' => {
                // +02, +0230 or +02:30
                if (t == text.len or (text[t] != '+' and text[t] != '-')) return null;
                const minus = text[t] == '-';
                t += 1;
                const start = t;
                var seconds = (number.read(text, &t, 2) orelse return null) * 3600;
                if (t - start != 2) return null;
                if (t < text.len and text[t] == ':') t += 1;
                const minutes = number.read(text, &t, 2) orelse 0;
                if (minutes > 59) return null;
                seconds += minutes * 60;
                if (offset) |o| o.seconds = if (minus) -seconds else seconds;
            },
            'Z' => {
                const start = t;
                while (t < text.len and (std.ascii.isAlphanumeric(text[t]) or std.mem.indexOfScalar(u8, "_/+-", text[t]) != null)) t += 1;
                if (offset) |o| o.zone = zones.known(o.zones.items, text[start..t]) orelse return null;
            },
            'c', 'x', 'X' => |x| {
                // Others that stand for several.
                const long = switch (x) {
                    'c' => "%Y-%m-%d %H:%M:%S",
                    'x' => "%Y-%m-%d",
                    else => "%H:%M:%S",
                };
                return parseTime(c, text, try std.mem.concat(c.arena, u8, &.{ format[0 .. i - 1], long, format[i + 1 ..] }), offset);
            },
            else => return c.refuse("this format of strptime is not supported yet"),
        }
    }
    while (t < text.len and std.ascii.isWhitespace(text[t])) t += 1;
    if (t < text.len) return null;
    if (afternoon) |pm| hour = @mod(hour, 12) + @as(i64, if (pm) 12 else 0);
    if (hour > 23 or minute > 59 or second > 59) return null;
    const days = if (of_year) |n| days: {
        const first = table.dayOf(year, 1, 1) orelse return null;
        if (n < 1 or n > 366 or table.dateFromDays(first + n - 1).year != year) return null;
        break :days first + n - 1;
    } else table.dayOf(year, month, day) orelse return null;
    return days * day_micros + ((hour * 60 + minute) * 60 + second) * 1_000_000 + micros;
}

fn strftime(c: *Context, a: []const Value) Error!Value {
    var out: std.Io.Writer.Allocating = .init(c.arena);
    const ok = write.formatTime(&out.writer, a[1].text, a[0].int, null) catch return error.OutOfMemory;
    if (ok == null) return c.refuse("the pattern of strftime is not supported yet");
    return .{ .text = out.written() };
}

fn strftimeZoned(c: *Context, a: []const Value) Error!Value {
    var out: std.Io.Writer.Allocating = .init(c.arena);
    const ok = write.formatTime(&out.writer, a[1].text, a[0].int, zones.of(c.types[0])) catch return error.OutOfMemory;
    if (ok == null) return c.refuse("the pattern of strftime is not supported yet");
    return .{ .text = out.written() };
}

/// How many whole units lie between two times.
fn dateSub(c: *Context, a: []const Value) Error!Value {
    const from = a[1].int;
    const to = a[2].int;
    const unit = table.TimeUnit.named(a[0].text) orelse return c.refuse("this unit of time is not supported");
    if (unit.micros()) |size| return .{ .int = @divTrunc(to - from, size) };
    const size = unit.months().?;
    const low = @min(from, to);
    const high = @max(from, to);
    const x = table.dateFromDays(@divFloor(low, day_micros));
    const y = table.dateFromDays(@divFloor(high, day_micros));
    var months = (y.year * 12 + y.month) - (x.year * 12 + x.month);
    if (from <= to) {
        // The last month counts if the day and time are reached, or if the month has no such day.
        const last = y.day == table.monthLength(y.year, y.month) and x.day > y.day;
        const time_x = @as(i64, x.day) * day_micros + @mod(low, day_micros);
        const time_y = @as(i64, y.day) * day_micros + @mod(high, day_micros);
        if (last) {
            if (@mod(high, day_micros) < @mod(low, day_micros)) months -= 1;
        } else if (time_y < time_x) months -= 1;
        return .{ .int = @divTrunc(months, size) };
    }
    const time_x = @as(i64, x.day) * day_micros + @mod(low, day_micros);
    const time_y = @as(i64, y.day) * day_micros + @mod(high, day_micros);
    const last = x.day == table.monthLength(x.year, x.month) and y.day > x.day;
    if (last) {
        if (@mod(low, day_micros) > @mod(high, day_micros)) months -= 1;
    } else if (time_x > time_y) months -= 1;
    return .{ .int = -@divTrunc(months, size) };
}

/// Whole weeks between two dates.
fn weekDiff(_: *Context, a: []const Value) Error!Value {
    return .{ .int = @divTrunc(a[1].int - a[0].int, 7) };
}

fn timeBucket(c: *Context, a: []const Value) Error!Value {
    const months = a[0].int;
    const micros = a[1].int;
    if (months < 0 or micros < 0 or (months > 0) == (micros > 0)) return c.refuse("time_bucket needs an interval above 0 of months, or of days and times");
    if (@abs(a[2].int) >= table.infinite_time) return a[2];
    if (months > 0) {
        // They are counted from 2000-01-01, and others from Monday, 2000-01-03.
        const d = table.dateFromDays(@divFloor(a[2].int, day_micros));
        const from = if (a.len > 3) table.dateFromDays(@divFloor(a[3].int, day_micros)) else table.Date{ .year = 2000, .month = 1, .day = 1 };
        const zero = from.year * 12 + from.month - 1;
        const at = @divFloor(d.year * 12 + d.month - 1 - zero, months) * months + zero;
        return inRange(c, @as(i128, table.dayOf(@divFloor(at, 12), @mod(at, 12) + 1, 1) orelse return c.refuse("a date is out of range")) * day_micros);
    }
    const origin: i128 = if (a.len > 3) a[3].int else 10959 * day_micros;
    return inRange(c, @divFloor(a[2].int - origin, micros) * micros + origin);
}

fn shiftTime(c: *Context, a: []const Value) Error!Value {
    if (@abs(a[0].int) >= table.infinite_time) return a[0];
    if (@abs(a[1].int) > 1_200_000 or @abs(a[2].int) > table.max_days * day_micros) return c.refuse("an interval goes up to 100000 years");
    const moved = if (a[1].int == 0) a[0].int else table.changeTime(.add_months, .day, a[1].int, false, a[0].int);
    return inRange(c, @as(i128, moved) + a[2].int);
}

test "any arguments give a value or an error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var keep: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer keep.deinit();
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    const texts = [_][]const u8{ "", "a", "ab,c", "Zürich", "%Y-%m-%d", "2024-02-30", "\xff\xfe", "[a-", "a*b", "(x)", "month", "\\1", "%", "  a " };
    for (list) |f| {
        var c: Context = .{ .arena = arena.allocator(), .keep = keep.allocator() };
        for (0..400) |_| {
            var args: [6]Value = undefined;
            for (f.takes, args[0..f.takes.len]) |kind, *a| a.* = switch (kind) {
                .text => .{ .text = texts[r.uintLessThan(usize, texts.len)] },
                .int => .{ .int = switch (r.uintLessThan(u8, 4)) {
                    0 => std.math.minInt(i64),
                    1 => std.math.maxInt(i64),
                    else => r.intRangeAtMost(i64, -20, 40),
                } },
                .double => .{ .double = switch (r.uintLessThan(u8, 6)) {
                    0 => std.math.nan(f64),
                    1 => std.math.inf(f64),
                    2 => 1e300,
                    else => r.floatNorm(f64) * 10,
                } },
                .boolean => .{ .int = r.uintLessThan(u8, 2) },
                .date => .{ .int = r.intRangeAtMost(i64, -table.max_days, table.max_days) },
                .timestamp => .{ .int = r.intRangeAtMost(i64, -table.max_days * day_micros, table.max_days * day_micros) },
                .time => .{ .int = r.intRangeAtMost(i64, 0, day_micros) },
                .blob, .uuid, .any => .{ .text = texts[r.uintLessThan(usize, texts.len)] },
                .interval => .{ .text = if (r.boolean()) texts[r.uintLessThan(usize, texts.len)] else try arena.allocator().dupe(u8, &boxed.putInterval(.{ .months = r.int(i32), .days = r.int(i32), .micros = r.int(i64) })) },
            };
            const v = f.run(&c, args[0..f.takes.len]) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.Refused => continue,
            };
            try std.testing.expect(v == .null or (v == .text) == (f.gives == .text or f.gives == .blob or f.gives == .uuid or f.gives == .interval));
        }
        _ = arena.reset(.retain_capacity);
        _ = keep.reset(.retain_capacity);
    }
}

test glob {
    try std.testing.expect(glob("abc.csv", "*.csv") and glob("abc", "a[b-d]?") and glob("a]", "a[]]") and !glob("abc", "[!a]*"));
    try std.testing.expect(!glob("abc", "ab") and glob("", "*") and !glob("", "?") and !glob("ab", "a["));
}

test like {
    try std.testing.expect(like("a_b", "a$_b", '$') and !like("axb", "a$_b", '$') and like("50%", "%$%", '$') and like("ü", "_", null));
    try std.testing.expect(!like("a", "a$", '$') and like("", "%", null) and !like("", "_", null));
}

/// What `then` makes of the value, or of the part that the second argument means.
fn jsonAt(comptime then: fn (*Context, []const u8) Error!Value) fn (*Context, []const Value) Error!Value {
    return struct {
        fn run(c: *Context, a: []const Value) Error!Value {
            const found = try jsonPart(c, a) orelse return .null;
            return then(c, found);
        }
    }.run;
}

fn jsonPart(c: *Context, a: []const Value) Error!?[]const u8 {
    const value = json.only(a[0].text) catch return c.refuse("the text is not valid JSON");
    if (a.len == 1) return value;
    if (a[1] == .int) return json.element(value, a[1].int);
    return json.find(c.arena, value, a[1].text) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadPath => c.refuse("the path has a mistake. Examples are '$.name', '$.list[0]' and '/name/0'"),
        error.Several => c.refuse("paths with * give a list, which is not supported yet"),
    };
}

fn jsonValue(c: *Context, v: []const u8) Error!Value {
    return .{ .text = try json.compact(c.arena, v) };
}

fn jsonText(c: *Context, v: []const u8) Error!Value {
    return .{ .text = try json.plain(c.arena, v) orelse return .null };
}

fn jsonScalar(c: *Context, v: []const u8) Error!Value {
    return switch (json.kindOf(v)) {
        .object, .array => .null,
        else => jsonText(c, v),
    };
}

fn jsonType(_: *Context, v: []const u8) Error!Value {
    return .{ .text = jsonTypeName(v) };
}

pub fn jsonTypeName(v: []const u8) []const u8 {
    return switch (json.kindOf(v)) {
        .object => "OBJECT",
        .array => "ARRAY",
        .text => "VARCHAR",
        .boolean => "BOOLEAN",
        .null => "NULL",
        .double => "DOUBLE",
        .int => if (v[0] == '-') (if (std.fmt.parseInt(i64, v, 10)) |_| "BIGINT" else |_| "DOUBLE") else if (std.fmt.parseInt(u64, v, 10)) |_| "UBIGINT" else |_| "DOUBLE",
    };
}

fn jsonLength(_: *Context, v: []const u8) Error!Value {
    return .{ .int = @intCast(json.count(v)) };
}

fn jsonExists(c: *Context, a: []const Value) Error!Value {
    return .{ .int = @intFromBool(try jsonPart(c, a) != null) };
}

fn jsonValid(_: *Context, a: []const Value) Error!Value {
    return .{ .int = @intFromBool(if (json.only(a[0].text)) |_| true else |_| false) };
}
