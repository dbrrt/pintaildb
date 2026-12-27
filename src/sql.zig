//! SQL text to syntax tree. Everything is allocated in the arena passed to `Parser`.
const std = @import("std");
const table = @import("table.zig");
const window = @import("window.zig");
const Allocator = std.mem.Allocator;

pub const BinaryOp = enum { add, sub, mul, div, int_div, mod, pow, eq, ne, lt, le, gt, ge, @"and", @"or", concat };
pub const AggregateFn = enum {
    count,
    sum,
    avg,
    min,
    max,
    stddev_samp,
    stddev_pop,
    var_samp,
    var_pop,

    /// Whether it tells how far the values are from their average.
    pub fn isSpread(f: AggregateFn) bool {
        return switch (f) {
            .stddev_samp, .stddev_pop, .var_samp, .var_pop => true,
            .count, .sum, .avg, .min, .max => false,
        };
    }

    fn named(name: []const u8) ?AggregateFn {
        const other = .{ .{ "stddev", .stddev_samp }, .{ "variance", .var_samp }, .{ "mean", .avg }, .{ "bool_and", .min }, .{ "bool_or", .max } };
        inline for (other) |o| if (std.ascii.eqlIgnoreCase(name, o[0])) return o[1];
        for (std.enums.values(AggregateFn)) |f| if (std.ascii.eqlIgnoreCase(name, @tagName(f))) return f;
        return null;
    }
};

pub const Expr = union(enum) {
    column: struct { table: ?[]const u8 = null, name: []const u8 },
    /// What `*` stands for. The parser does not make these.
    place: struct { relation: usize, column: usize },
    null,
    boolean: bool,
    /// An integer literal has scale 0.
    number: struct { value: i64, scale: u8 },
    double: f64,
    date: i64,
    string: []const u8,
    timestamp: i64,
    interval: struct { months: i64, days: i64, micros: i64 = 0 },
    binary: struct { op: BinaryOp, left: *const Expr, right: *const Expr },
    not: *const Expr,
    is_null: *const Expr,
    between: struct { value: *const Expr, low: *const Expr, high: *const Expr },
    case: struct { operand: ?*const Expr, branches: []const Branch, otherwise: ?*const Expr },
    in_list: struct { value: *const Expr, items: []const *const Expr },
    in_query: struct { value: *const Expr, query: *const Select },
    exists: *const Select,
    scalar: *const Select,
    like: struct { value: *const Expr, pattern: *const Expr },
    /// `strict` says that a value that does not fit is an error, and not NULL.
    cast: struct { value: *const Expr, type: table.Type, strict: bool = true },
    call: struct { name: []const u8, args: []const *const Expr },
    /// Only `count(*)` has no argument.
    aggregate: struct { func: AggregateFn, arg: ?*const Expr, distinct: bool = false },
    window: struct { func: window.Function, args: []const *const Expr, over: *const Over },

    pub const Branch = struct { condition: *const Expr, value: *const Expr };
};

pub const Format = enum {
    csv,
    parquet,

    /// Null if the name does not tell.
    fn of(path: []const u8) ?Format {
        for ([_]struct { []const u8, Format }{ .{ ".csv", .csv }, .{ ".tsv", .csv }, .{ ".parquet", .parquet } }) |x|
            if (std.ascii.endsWithIgnoreCase(path, x[0])) return x[1];
        return null;
    }
};

/// The rows that a window function sees.
pub const Over = struct {
    partition: []const *const Expr = &.{},
    order: []const OrderItem = &.{},
    frame: Frame = .{},

    pub const Frame = struct { mode: window.Mode = .range, start: Bound = .{ .kind = .start }, end: Bound = .{ .kind = .current } };
    pub const Bound = struct { kind: @FieldType(window.Bound, "kind"), offset: ?*const Expr = null };
};

/// Compares what expressions say, not where they are in memory. Names ignore case. Subqueries are
/// only equal to themselves.
pub fn equal(a: anytype, b: @TypeOf(a)) bool {
    return compare(a, b, false);
}

/// Compares what queries say, with everything inside of them.
pub fn alike(a: *const Select, b: *const Select) bool {
    return a == b or compare(a.*, b.*, true);
}

fn compare(a: anytype, b: @TypeOf(a), comptime deep: bool) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size == .one) return if (p.child == Select and !deep) a == b else a == b or compare(a.*, b.*, deep);
            // Names of files are among these, and names of columns show in the result.
            if (p.child == u8) return if (deep) std.mem.eql(u8, a, b) else std.ascii.eqlIgnoreCase(a, b);
            if (a.len != b.len) return false;
            for (a, b) |x, y| if (!compare(x, y, deep)) return false;
            return true;
        },
        .optional => return if (a) |x| if (b) |y| compare(x, y, deep) else false else b == null,
        .@"struct" => |s| {
            inline for (s.fields) |f| if (!compare(@field(a, f.name), @field(b, f.name), deep)) return false;
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                // The case of strings matters.
                inline else => |x, tag| if (T == Expr and tag == .string)
                    return std.mem.eql(u8, x, b.string)
                else
                    return compare(x, @field(b, @tagName(tag)), deep),
            }
        },
        .void => return true,
        else => return a == b,
    }
}

test alike {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const list = [_][]const u8{
        "SELECT a FROM (SELECT b FROM 'x.csv' WHERE b IN (SELECT 1)) t",
        "SELECT a FROM (SELECT b FROM 'X.csv' WHERE b IN (SELECT 1)) t",
        "SELECT a FROM (SELECT b FROM 'x.csv' WHERE b IN (SELECT 2)) t",
        "SELECT a FROM (SELECT b FROM 'x.csv' WHERE b IN (SELECT 1)) t LIMIT 1",
    };
    var trees: [2][list.len]*const Select = undefined;
    var diag: Diagnostic = .{};
    for (&trees) |*to| for (to, list) |*tree, text| {
        var p: Parser = try .init(arena_state.allocator(), text, &diag);
        tree.* = (try p.next()).?.select;
    };
    for (trees[0], 0..) |a, i| for (trees[1], 0..) |b, k| try std.testing.expectEqual(i == k, alike(a, b));
}

pub const SelectItem = union(enum) {
    expr: struct { expr: *const Expr, name: []const u8, named: bool },
    /// `*` or `t.*`
    star: ?[]const u8,
};
pub const OrderItem = struct { expr: *const Expr, descending: bool = false, nulls_first: bool = false };
pub const SetOp = enum { @"union", intersect, except };
pub const JoinKind = enum { inner, left, right, full };
pub const From = union(enum) {
    table: struct { name: []const u8, alias: []const u8, columns: []const []const u8 },
    query: struct { select: *const Select, alias: []const u8, columns: []const []const u8 },
    /// Null is what the file itself tells.
    file: struct { path: []const u8, format: Format = .csv, header: ?bool = null, delimiter: ?u8 = null, all_varchar: bool = false, alias: []const u8, columns: []const []const u8 },
    values: struct { rows: []const []const *const Expr, alias: []const u8, columns: []const []const u8 },
    /// `last` tells whether `end` belongs to it.
    series: struct { start: i64, end: i64, step: i64, last: bool, name: []const u8, alias: []const u8, columns: []const []const u8 },
    set: struct { op: SetOp, all: bool, left: *const Select, right: *const Select },
    join: struct {
        kind: JoinKind,
        left: *const From,
        right: *const From,
        on: ?*const Expr,
        /// Columns that both sides have, which must be equal and count as one.
        using: []const []const u8 = &.{},
        /// USING all columns that both sides have.
        natural: bool = false,
    },
};
/// A `recursive` one can read its own rows.
pub const With = struct { name: []const u8, columns: []const []const u8, select: *const Select, recursive: bool = false };
pub const Select = struct {
    with: []const With = &.{},
    distinct: bool = false,
    items: []const SelectItem,
    from: []const *const From = &.{},
    where: ?*const Expr = null,
    group_by: []const *const Expr = &.{},
    /// ROLLUP, CUBE and GROUPING SETS: a group for each of these sets, whose bits are positions in
    /// `group_by`.
    sets: ?[]const u64 = null,
    /// GROUP BY ALL: by everything in `items` that has no aggregate.
    group_all: bool = false,
    having: ?*const Expr = null,
    /// Conditions on the results of window functions.
    qualify: ?*const Expr = null,
    order_by: []const OrderItem = &.{},
    limit: ?usize = null,
    offset: usize = 0,
};
/// What to do if a table exists already.
pub const IfExists = enum { fail, keep, replace };
pub const ColumnDef = struct { name: []const u8, type: table.Type, not_null: bool };
pub const Statement = union(enum) {
    create_table: struct { name: []const u8, columns: []const ColumnDef, exists: IfExists },
    copy_to: struct { select: *const Select, path: []const u8, header: bool, delimiter: u8 },
    drop_table: struct { name: []const u8, if_exists: bool },
    /// DELETE, or UPDATE if there are columns to set.
    change: struct { name: []const u8, where: ?*const Expr, columns: []const []const u8 = &.{}, values: []const *const Expr = &.{} },
    explain: *const Select,
    show_tables,
    show_databases,
    /// Opens a database file, or makes one. Without a name, it gets the one of the file.
    attach: struct { path: []const u8, name: ?[]const u8, read_only: bool, if_missing: bool },
    detach: struct { name: []const u8, if_exists: bool },
    /// Names without a database mean this one from now on.
    use: []const u8,
    checkpoint,
    describe: []const u8,
    copy: struct { name: []const u8, path: []const u8, header: bool, delimiter: u8 },
    create_table_as: struct { name: []const u8, select: *const Select, exists: IfExists },
    /// Without names, the columns are those of the table, in order.
    insert: struct { name: []const u8, columns: []const []const u8, select: *const Select },
    set_threads: usize,
    select: *const Select,
};

pub const Error = error{Sql} || Allocator.Error;

/// What can be called, for suggestions.
pub const functions = [_][]const u8{
    "abs",       "avg",       "cbrt",      "ceil",       "coalesce",    "concat",    "contains", "cos",
    "count",     "date_diff", "date_part", "date_trunc", "day",         "dayname",   "degrees",  "ends_with",
    "exp",       "floor",     "greatest",  "hour",       "if",          "ifnull",    "last_day", "least",
    "left",      "length",    "ln",        "log",        "log10",       "log2",      "lower",    "ltrim",
    "max",       "min",       "minute",    "mod",        "month",       "monthname", "nullif",   "pi",
    "power",     "quarter",   "radians",   "replace",    "reverse",     "right",     "round",    "rtrim",
    "second",    "sign",      "sin",       "sqrt",       "starts_with", "stddev",    "strftime", "strpos",
    "substring", "sum",       "tan",       "trim",       "trunc",       "upper",     "variance", "week",
    "year",
};

/// The last error, for the person who wrote the query.
pub const Diagnostic = struct {
    buffer: [256]u8 = undefined,
    /// What is wrong, in one line.
    message: []const u8 = "",
    hint_buffer: [256]u8 = undefined,
    /// What may help, or nothing.
    hint: []const u8 = "",
    /// The text of the statements. It has to stay where it is until the error is written.
    source: []const u8 = "",
    /// The part of `source` that is wrong, if that is known.
    where: ?[]const u8 = null,

    pub fn fail(d: *Diagnostic, comptime fmt: []const u8, args: anytype) error{Sql} {
        d.message = std.fmt.bufPrint(&d.buffer, fmt, args) catch d.buffer[0..];
        d.hint = "";
        d.where = null;
        return error.Sql;
    }

    /// The same, and shows the place if `word` is a part of the source.
    pub fn failAt(d: *Diagnostic, word: []const u8, comptime fmt: []const u8, args: anytype) error{Sql} {
        d.fail(fmt, args) catch {};
        d.where = word;
        return error.Sql;
    }

    /// There is no `what` with this name. Suggests the most similar one, or says which there are.
    pub fn missing(d: *Diagnostic, what: []const u8, name: []const u8, others: []const []const u8) error{Sql} {
        d.failAt(name, "there is no {s} {s}", .{ what, name }) catch {};
        var best: ?[]const u8 = null;
        // With more changes than letters that stay, it is another name.
        var least = @min(@max(name.len / 3, 1) + 1, name.len);
        for (others) |o| {
            const n = distance(name, o);
            if (n < least) {
                least = n;
                best = o;
            }
        }
        var w: std.Io.Writer = .fixed(&d.hint_buffer);
        if (best) |b| {
            w.print("Did you mean {s}?", .{b}) catch {};
        } else if (others.len == 0) {
            w.print("There are no {s}s yet.", .{what}) catch {};
        } else {
            w.print("{s} {s}{s}:", .{ if (others.len == 1) "There is one" else "There are these", what, if (others.len == 1) "" else "s" }) catch {};
            for (others, 0..) |o, i| {
                // The last ones do not have to fit.
                if (w.end + o.len + 8 > d.hint_buffer.len or i == 12) {
                    w.writeAll(", ...") catch {};
                    break;
                }
                w.print("{s} {s}", .{ if (i > 0) "," else "", o }) catch {};
            }
        }
        d.hint = w.buffered();
        return error.Sql;
    }

    /// How many letters have to change, without a difference between upper and lower case.
    fn distance(a: []const u8, b: []const u8) usize {
        var row: [65]usize = undefined;
        if (a.len > 64 or b.len > 64) return std.math.maxInt(usize);
        for (row[0 .. b.len + 1], 0..) |*r, i| r.* = i;
        for (a, 1..) |x, i| {
            var before = row[0];
            row[0] = i;
            for (b, 1..) |y, k| {
                const cost = before + @intFromBool(std.ascii.toLower(x) != std.ascii.toLower(y));
                before = row[k];
                row[k] = @min(cost, before + 1, row[k - 1] + 1);
            }
        }
        return row[b.len];
    }

    /// Where in the source the error is. Null if that is not known.
    pub fn position(d: *const Diagnostic) ?usize {
        const word = d.where orelse return null;
        const start = @intFromPtr(d.source.ptr);
        const at = @intFromPtr(word.ptr);
        if (at < start or at + word.len > start + d.source.len) return null;
        return at - start;
    }

    /// The message, the line of the query with a mark under the place, and the hint.
    pub fn write(d: *const Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(d.message);
        if (d.position()) |at| {
            const before = d.source[0..at];
            const line = 1 + std.mem.count(u8, before, "\n");
            const from = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |i| i + 1 else 0;
            const to = std.mem.indexOfScalarPos(u8, d.source, at, '\n') orelse d.source.len;
            // A long line shows only what is around the place.
            var start = if (at - from > 60) at - 50 else from;
            while (start < at and d.source[start] & 0xc0 == 0x80) start += 1;
            var end = @min(to, @max(start + 100, at));
            while (end < to and d.source[end] & 0xc0 == 0x80) end += 1;
            try w.print("\n\nLINE {d}: ", .{line});
            var width = 8 + std.fmt.count("{d}", .{line}) - 1;
            if (start > from) {
                try w.writeAll("...");
                width += 3;
            }
            for (d.source[start..end]) |c| try w.writeByte(if (c < ' ') ' ' else c);
            if (end < to) try w.writeAll("...");
            for (d.source[start..at]) |c| width += @intFromBool(c & 0xc0 != 0x80);
            try w.writeByte('\n');
            try w.splatByteAll(' ', width);
            var marks: usize = 0;
            for (d.source[at..@max(at, @min(end, at + d.where.?.len))]) |c| marks += @intFromBool(c & 0xc0 != 0x80);
            try w.splatByteAll('^', @max(marks, 1));
        }
        if (d.hint.len > 0) try w.print("{s}{s}", .{ if (d.position() == null) "\n" else "\n\n", d.hint });
    }
};

test Diagnostic {
    const source = "SELECT 1;\nSELECT 'ü', a FROM mising";
    var d: Diagnostic = .{ .source = source };
    const name = source[std.mem.indexOf(u8, source, "mising").?..];
    d.missing("table", name, &.{ "sales", "missing" }) catch {};
    var buffer: [500]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try d.write(&w);
    try std.testing.expectEqualStrings("there is no table mising\n\nLINE 2: SELECT 'ü', a FROM mising\n                            ^^^^^^\n\nDid you mean missing?", w.buffered());
    w.end = 0;
    d.missing("table", "x", &.{}) catch {};
    try d.write(&w);
    try std.testing.expectEqualStrings("there is no table x\nThere are no tables yet.", w.buffered());
    // Any source and place can be shown.
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    var text: [300]u8 = undefined;
    for (0..5000) |_| {
        const all = text[0..r.uintAtMost(usize, text.len)];
        for (all) |*c| c.* = if (r.uintLessThan(u8, 40) == 0) '\n' else r.int(u8);
        const from = r.uintAtMost(usize, all.len);
        d.source = all;
        d.failAt(all[from .. from + r.uintAtMost(usize, all.len - from)], "x", .{}) catch {};
        var out: [1000]u8 = undefined;
        w = .fixed(&out);
        try d.write(&w);
    }
}

const Token = struct {
    tag: enum { word, quoted, number, string, symbol, end },
    text: []const u8,
};

const max_depth = 100;
/// Long chains such as a + a + ... make deep trees without nesting.
const max_operators = 2000;

pub const Parser = struct {
    arena: Allocator,
    source: []const u8,
    diag: *Diagnostic,
    pos: usize = 0,
    token: Token = .{ .tag = .end, .text = "" },
    depth: usize = 0,
    operators: usize = 0,
    combined: usize = 0,
    /// Windows that were used by name before the WINDOW clause of their query.
    named: std.ArrayList(Named) = .empty,

    const Named = struct { name: []const u8, over: *Over };

    pub fn init(arena: Allocator, source: []const u8, diag: *Diagnostic) Error!Parser {
        diag.source = source;
        var p: Parser = .{ .arena = arena, .source = source, .diag = diag };
        try p.advance();
        return p;
    }

    /// The next statement, or null at the end of the text.
    pub fn next(p: *Parser) Error!?Statement {
        while (try p.accept(";")) {}
        if (p.token.tag == .end) return null;
        p.operators = 0;
        p.combined = 0;
        p.depth = 0;
        const statement: Statement = if (try p.accept("create"))
            try p.createTable()
        else if (try p.accept("copy"))
            try p.copy()
        else if (try p.accept("insert"))
            try p.insert()
        else if (try p.accept("set"))
            try p.set()
        else if (try p.accept("drop"))
            try p.drop()
        else if (try p.accept("delete"))
            try p.delete()
        else if (try p.accept("truncate")) truncate: {
            _ = try p.accept("table");
            break :truncate .{ .change = .{ .name = try p.tableName(), .where = null } };
        } else if (try p.accept("update"))
            try p.update()
        else if (try p.accept("explain")) explain: {
            if (!try p.accept("analyze")) return p.diag.fail("EXPLAIN needs ANALYZE: the plan is made while the query runs", .{});
            break :explain .{ .explain = try p.select() };
        } else if (try p.accept("show")) show: {
            if (try p.accept("databases")) break :show .show_databases;
            try p.expect("tables");
            break :show .show_tables;
        } else if (try p.accept("describe"))
            .{ .describe = try p.tableName() }
        else if (try p.accept("attach"))
            try p.attach()
        else if (try p.accept("detach")) detach: {
            _ = try p.accept("database");
            const if_exists = try p.accept("if");
            if (if_exists) try p.expect("exists");
            break :detach .{ .detach = .{ .name = try p.identifier(), .if_exists = if_exists } };
        } else if (try p.accept("use"))
            .{ .use = try p.identifier() }
        else if (try p.accept("checkpoint"))
            .checkpoint
        else if (p.at("select") or p.at("with") or p.at("values") or p.at("("))
            .{ .select = try p.select() }
        else
            return p.unexpected("a statement");
        if (p.token.tag != .end) try p.expect(";");
        return statement;
    }

    fn createTable(p: *Parser) Error!Statement {
        var exists: IfExists = .fail;
        if (try p.accept("or")) {
            try p.expect("replace");
            exists = .replace;
        }
        try p.expect("table");
        if (try p.accept("if")) {
            try p.expect("not");
            try p.expect("exists");
            if (exists == .replace) return p.diag.fail("OR REPLACE and IF NOT EXISTS exclude each other", .{});
            exists = .keep;
        }
        const name = try p.tableName();
        if (try p.accept("as")) return .{ .create_table_as = .{ .name = name, .select = try p.select(), .exists = exists } };
        try p.expect("(");
        var columns: std.ArrayList(ColumnDef) = .empty;
        while (true) {
            const column = try p.identifier();
            const t = try p.typeName();
            var not_null = false;
            if (try p.accept("not")) {
                try p.expect("null");
                not_null = true;
            }
            try columns.append(p.arena, .{ .name = column, .type = t, .not_null = not_null });
            if (!try p.accept(",")) break;
        }
        try p.expect(")");
        return .{ .create_table = .{ .name = name, .columns = columns.items, .exists = exists } };
    }

    fn drop(p: *Parser) Error!Statement {
        try p.expect("table");
        const if_exists = try p.accept("if");
        if (if_exists) try p.expect("exists");
        return .{ .drop_table = .{ .name = try p.tableName(), .if_exists = if_exists } };
    }

    fn delete(p: *Parser) Error!Statement {
        try p.expect("from");
        const name = try p.tableName();
        return .{ .change = .{ .name = name, .where = if (try p.accept("where")) try p.expr() else null } };
    }

    fn update(p: *Parser) Error!Statement {
        const name = try p.tableName();
        try p.expect("set");
        var columns: std.ArrayList([]const u8) = .empty;
        var values: std.ArrayList(*const Expr) = .empty;
        while (true) {
            try columns.append(p.arena, try p.identifier());
            try p.expect("=");
            try values.append(p.arena, try p.expr());
            if (!try p.accept(",")) break;
        }
        return .{ .change = .{ .name = name, .columns = columns.items, .values = values.items, .where = if (try p.accept("where")) try p.expr() else null } };
    }

    fn insert(p: *Parser) Error!Statement {
        try p.expect("into");
        const name = try p.tableName();
        const columns = try p.columnNames();
        return .{ .insert = .{ .name = name, .columns = columns, .select = try p.select() } };
    }

    fn set(p: *Parser) Error!Statement {
        if (!try p.accept("threads")) return p.unexpected("THREADS, the only setting that is supported");
        if (!try p.accept("=")) try p.expect("to");
        const n = try p.unsigned();
        if (n == 0 or n > 1024) return p.diag.fail("the number of threads must be between 1 and 1024", .{});
        return .{ .set_threads = n };
    }

    fn typeName(p: *Parser) Error!table.Type {
        const simple = .{
            .{ "bigint", .bigint, 64 },       .{ "int", .bigint, 32 },         .{ "integer", .bigint, 32 },
            .{ "smallint", .bigint, 16 },     .{ "tinyint", .bigint, 8 },      .{ "date", .date, 64 },
            .{ "timestamp", .timestamp, 64 }, .{ "datetime", .timestamp, 64 }, .{ "varchar", .varchar, 64 },
            .{ "text", .varchar, 64 },        .{ "boolean", .boolean, 64 },    .{ "double", .double, 64 },
            .{ "string", .varchar, 64 },      .{ "bool", .boolean, 64 },       .{ "int8", .bigint, 64 },
            .{ "int4", .bigint, 32 },         .{ "int2", .bigint, 16 },        .{ "long", .bigint, 64 },
            .{ "float8", .double, 64 },
        };
        inline for (simple) |t| if (try p.accept(t[0])) {
            if (t[1] == .varchar and try p.accept("(")) { // the length means nothing, as in DuckDB
                _ = try p.unsigned();
                try p.expect(")");
            }
            return .{ .kind = t[1], .bits = t[2] };
        };
        if (!try p.accept("decimal") and !try p.accept("numeric")) return p.unexpected("a type that is supported");
        try p.expect("(");
        const precision = try p.unsigned();
        const scale = if (try p.accept(",")) try p.unsigned() else 0;
        try p.expect(")");
        if (precision < 1 or precision > 18 or scale > precision)
            return p.diag.fail("DECIMAL({d},{d}) is not supported: the precision goes up to 18", .{ precision, scale });
        return .{ .kind = .decimal, .scale = @intCast(scale), .precision = @intCast(precision) };
    }

    fn copy(p: *Parser) Error!Statement {
        var query: ?*const Select = null;
        var name: []const u8 = "";
        if (try p.accept("(")) {
            query = try p.select();
            try p.expect(")");
        } else name = try p.tableName();
        const to = try p.accept("to");
        if (!to) {
            if (query != null) return p.unexpected("TO");
            try p.expect("from");
        }
        const path = try p.string();
        // Files are written with a header, unless somebody says no.
        var header = to;
        var delimiter: ?u8 = null;
        var format = Format.of(path) orelse .csv;
        var given = false;
        if (try p.accept("(")) {
            while (true) {
                if (try p.accept("header")) {
                    given = true;
                    header = true;
                    if (try p.accept("false") or p.at("0")) {
                        if (p.token.tag == .number) try p.advance();
                        header = false;
                    } else if (!try p.accept("true") and p.at("1")) try p.advance();
                } else if (try p.accept("delimiter") or try p.accept("delim") or try p.accept("sep")) {
                    const text = try p.string();
                    if (text.len != 1) return p.diag.fail("the delimiter must be one byte", .{});
                    delimiter = text[0];
                } else if (try p.accept("format")) {
                    const name_ = if (p.token.tag == .string) try p.string() else try p.identifier();
                    format = for (std.enums.values(Format)) |f| {
                        if (std.ascii.eqlIgnoreCase(name_, @tagName(f))) break f;
                    } else return p.diag.fail("the format {s} is not supported yet", .{name_});
                } else return p.unexpected("HEADER, DELIMITER or FORMAT");
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
        }
        if (format == .parquet) {
            if (to) return p.diag.fail("writing Parquet files is not supported yet", .{});
            if (given or delimiter != null) return p.diag.fail("HEADER and DELIMITER are for CSV files", .{});
            return .{ .insert = .{ .name = name, .columns = &.{}, .select = try p.all(.{ .file = .{ .path = path, .format = .parquet, .alias = "", .columns = &.{} } }) } };
        }
        if (!to) return .{ .copy = .{ .name = name, .path = path, .header = header, .delimiter = delimiter orelse ',' } };
        return .{ .copy_to = .{
            .select = query orelse try p.all(.{ .table = .{ .name = name, .alias = "", .columns = &.{} } }),
            .path = path,
            .header = header,
            .delimiter = delimiter orelse ',',
        } };
    }

    fn nest(p: *Parser) Error!void {
        p.depth += 1;
        if (p.depth > max_depth) return p.diag.fail("the query is nested too deeply", .{});
    }

    fn select(p: *Parser) Error!*const Select {
        try p.nest();
        defer p.depth -= 1;
        var with: std.ArrayList(With) = .empty;
        if (try p.accept("with")) {
            const recursive = try p.accept("recursive");
            while (true) {
                const name = try p.identifier();
                const columns = try p.columnNames();
                try p.expect("as");
                try p.expect("(");
                const query = try p.select();
                try p.expect(")");
                try with.append(p.arena, .{ .name = name, .columns = columns, .select = query, .recursive = recursive });
                if (!try p.accept(",")) break;
            }
        }
        const result = try p.sets();
        if (result.with.len > 0) return p.diag.fail("WITH inside of WITH needs parentheses around FROM", .{});
        result.with = with.items;
        const order_by = try p.orderBy();
        const limit = if (try p.accept("limit")) try p.unsigned() else null;
        const offset = if (try p.accept("offset")) try p.unsigned() else 0;
        result.order_by = order_by;
        result.limit = limit;
        result.offset = offset;
        return result;
    }

    /// `SELECT * FROM` something else.
    fn all(p: *Parser, from: From) Error!*Select {
        const item = try p.arena.create(From);
        item.* = from;
        const result = try p.arena.create(Select);
        result.* = .{ .items = try p.arena.dupe(SelectItem, &.{.{ .star = null }}), .from = try p.arena.dupe(*const From, &.{item}) };
        return result;
    }

    fn sets(p: *Parser) Error!*Select {
        var left = try p.intersections();
        while (true) {
            const op: SetOp = if (try p.accept("union")) .@"union" else if (try p.accept("except")) .except else return left;
            left = try p.combine(op, left, try p.setKind(op), try p.intersections());
        }
    }

    fn intersections(p: *Parser) Error!*Select {
        var left = try p.single();
        while (try p.accept("intersect")) left = try p.combine(.intersect, left, try p.setKind(.intersect), try p.single());
        return left;
    }

    fn setKind(p: *Parser, op: SetOp) Error!bool {
        const repeats = try p.accept("all");
        if (!repeats) _ = try p.accept("distinct");
        if (repeats and op != .@"union") return p.diag.fail("{s} ALL is not supported yet", .{@tagName(op)});
        return repeats;
    }

    fn combine(p: *Parser, op: SetOp, left: *Select, repeats: bool, right: *Select) Error!*Select {
        p.operators += 1;
        // Each one is planned inside of the next.
        if (p.operators > max_operators or p.combined >= max_depth) return p.diag.fail("the query combines too many others", .{});
        p.combined += 1;
        return p.all(.{ .set = .{ .op = op, .all = repeats, .left = left, .right = right } });
    }

    fn single(p: *Parser) Error!*Select {
        if (try p.accept("(")) {
            const inner = try p.select();
            try p.expect(")");
            return p.all(.{ .query = .{ .select = inner, .alias = "", .columns = &.{} } });
        }
        if (try p.accept("values")) return p.all(.{ .values = .{ .rows = try p.rows(), .alias = "", .columns = &.{} } });
        try p.expect("select");
        const before = p.named;
        p.named = .empty;
        defer p.named = before;
        const distinct = try p.accept("distinct");
        var items: std.ArrayList(SelectItem) = .empty;
        while (true) {
            try items.append(p.arena, try p.selectItem());
            if (!try p.accept(",")) break;
        }
        var from: std.ArrayList(*const From) = .empty;
        if (try p.accept("from")) while (true) {
            try from.append(p.arena, try p.fromItem());
            if (!try p.accept(",")) break;
        };
        const where = if (try p.accept("where")) try p.expr() else null;
        var group_by: std.ArrayList(*const Expr) = .empty;
        var group_all = false;
        var grouping_sets: ?[]const u64 = null;
        if (try p.accept("group")) {
            try p.expect("by");
            group_all = try p.accept("all");
            if (!group_all) grouping_sets = try p.groupings(&group_by);
        }
        const having = if (try p.accept("having")) try p.expr() else null;
        // DuckDB takes these two in any order.
        var qualify: ?*const Expr = null;
        var defined: std.ArrayList(Named) = .empty;
        while (true) {
            if (qualify == null and try p.accept("qualify")) {
                qualify = try p.expr();
            } else if (defined.items.len == 0 and try p.accept("window")) {
                while (true) {
                    const name = try p.identifier();
                    try p.expect("as");
                    try p.expect("(");
                    try defined.append(p.arena, .{ .name = name, .over = try p.over() });
                    if (!try p.accept(",")) break;
                }
            } else break;
        }
        for (p.named.items) |use| {
            use.over.* = for (defined.items) |d| {
                if (std.ascii.eqlIgnoreCase(d.name, use.name)) break d.over.*;
            } else return p.diag.fail("there is no window {s}", .{use.name});
        }
        const result = try p.arena.create(Select);
        result.* = .{
            .distinct = distinct,
            .items = items.items,
            .from = from.items,
            .where = where,
            .group_by = group_by.items,
            .sets = grouping_sets,
            .group_all = group_all,
            .having = having,
            .qualify = qualify,
        };
        return result;
    }

    const max_sets = 4096;

    /// What follows GROUP BY. The keys go to `keys`. Returns null if they are only listed.
    fn groupings(p: *Parser, keys: *std.ArrayList(*const Expr)) Error!?[]const u64 {
        var special = false;
        var all_sets: []const u64 = &.{0};
        while (true) {
            // Several of them are combined, each with each.
            const own = try p.grouping(keys, &special);
            if (all_sets.len * own.len > max_sets) return p.diag.fail("GROUP BY supports up to {d} grouping sets", .{max_sets});
            const both = try p.arena.alloc(u64, all_sets.len * own.len);
            for (both, 0..) |*to, i| to.* = all_sets[i / own.len] | own[i % own.len];
            all_sets = both;
            if (!try p.accept(",")) return if (special) all_sets else null;
        }
    }

    /// One part of GROUP BY, as the sets that it stands for.
    fn grouping(p: *Parser, keys: *std.ArrayList(*const Expr), special: *bool) Error![]const u64 {
        const cube = p.at("cube");
        if ((cube or p.at("rollup")) and p.followedBy("(")) {
            special.* = true;
            try p.advance();
            try p.advance();
            var parts: std.ArrayList(u64) = .empty;
            while (true) {
                try parts.append(p.arena, try p.together(keys, special));
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
            const n = parts.items.len;
            if (cube and n > 12) return p.diag.fail("CUBE supports up to 12 columns", .{});
            const result = try p.arena.alloc(u64, if (cube) @as(usize, 1) << @intCast(n) else n + 1);
            // The first one has everything, and the last one nothing.
            for (result, 0..) |*set_, i| {
                set_.* = 0;
                for (parts.items, 0..) |part, k| {
                    const left_out = if (cube) i >> @intCast(n - 1 - k) & 1 != 0 else k >= n - i;
                    if (!left_out) set_.* |= part;
                }
            }
            return result;
        }
        if (p.at("grouping") and p.followedBy("sets")) {
            special.* = true;
            try p.nest();
            defer p.depth -= 1;
            try p.advance();
            try p.advance();
            try p.expect("(");
            var result: std.ArrayList(u64) = .empty;
            while (true) {
                try result.appendSlice(p.arena, try p.grouping(keys, special));
                if (result.items.len > max_sets) return p.diag.fail("GROUP BY supports up to {d} grouping sets", .{max_sets});
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
            return result.items;
        }
        return p.arena.dupe(u64, &.{try p.together(keys, special)});
    }

    /// One key, several in parentheses, or none in empty ones.
    fn together(p: *Parser, keys: *std.ArrayList(*const Expr), special: *bool) Error!u64 {
        const start = p.*;
        if (try p.accept("(")) {
            if (try p.accept(")")) {
                special.* = true;
                return 0;
            }
            const first = try p.expr();
            if (p.at(",")) {
                var set_ = try p.keyOf(keys, first);
                while (try p.accept(",")) set_ |= try p.keyOf(keys, try p.expr());
                try p.expect(")");
                return set_;
            }
            // It is the start of an expression, such as (a + b) * 2.
            p.* = start;
        }
        return p.keyOf(keys, try p.expr());
    }

    fn keyOf(p: *Parser, keys: *std.ArrayList(*const Expr), e: *const Expr) Error!u64 {
        const i = for (keys.items, 0..) |k, i| {
            if (equal(k, e)) break i;
        } else keys.items.len;
        if (i == 64) return p.diag.fail("GROUP BY supports up to 64 columns", .{});
        if (i == keys.items.len) try keys.append(p.arena, e);
        return @as(u64, 1) << @intCast(i);
    }

    fn rows(p: *Parser) Error![]const []const *const Expr {
        var result: std.ArrayList([]const *const Expr) = .empty;
        while (true) {
            try p.expect("(");
            var row: std.ArrayList(*const Expr) = .empty;
            while (true) {
                p.operators = 0; // long lists are fine, they are not nested
                try row.append(p.arena, try p.expr());
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
            if (result.items.len > 0 and result.items[0].len != row.items.len)
                return p.diag.fail("the rows of VALUES have different lengths", .{});
            try result.append(p.arena, row.items);
            if (!try p.accept(",")) return result.items;
        }
    }

    fn selectItem(p: *Parser) Error!SelectItem {
        if (try p.accept("*")) return .{ .star = null };
        const start = p.pos - p.token.text.len;
        if (p.token.tag == .word) {
            // t.* needs a look ahead.
            const before = p.*;
            const name = p.token.text;
            try p.advance();
            if (try p.accept(".") and try p.accept("*")) return .{ .star = name };
            p.* = before;
        }
        const e = try p.expr();
        const end = p.pos - p.token.text.len;
        if (try p.accept("as")) return .{ .expr = .{ .expr = e, .name = try p.identifier(), .named = true } };
        if ((p.token.tag == .word and !isReserved(p.token.text)) or p.token.tag == .quoted)
            return .{ .expr = .{ .expr = e, .name = try p.identifier(), .named = true } };
        const name = if (e.* == .column) e.column.name else std.mem.trim(u8, p.source[start..end], " \t\r\n");
        return .{ .expr = .{ .expr = e, .name = name, .named = false } };
    }

    fn fromItem(p: *Parser) Error!*const From {
        try p.nest();
        defer p.depth -= 1;
        var left = try p.fromPrimary();
        while (true) {
            var kind: JoinKind = .inner;
            var condition = true;
            const natural = try p.accept("natural");
            if (natural) condition = false;
            if (p.at("left") or p.at("right") or p.at("full")) {
                kind = if (p.at("left")) .left else if (p.at("right")) .right else .full;
                try p.advance();
                _ = try p.accept("outer");
            } else if (try p.accept("cross")) {
                condition = false;
            } else if (try p.accept("inner")) {} else if (p.at("join")) {} else {
                for ([_][]const u8{ "asof", "semi", "anti", "positional" }) |word|
                    if (p.at(word)) return p.diag.fail("{s} joins are not supported yet", .{word});
                return left;
            }
            try p.expect("join");
            const right = try p.fromPrimary();
            var on: ?*const Expr = null;
            var using: []const []const u8 = &.{};
            if (condition) {
                if (try p.accept("using")) {
                    if (!p.at("(")) return p.unexpected("(");
                    using = try p.columnNames();
                } else {
                    try p.expect("on");
                    on = try p.expr();
                }
            }
            p.operators += 1;
            if (p.operators > max_operators) return p.diag.fail("the query has too many operators", .{});
            const joined = try p.arena.create(From);
            joined.* = .{ .join = .{ .kind = kind, .left = left, .right = right, .on = on, .using = using, .natural = natural } };
            left = joined;
        }
    }

    fn fromPrimary(p: *Parser) Error!*const From {
        const item = try p.arena.create(From);
        if (try p.accept("(")) {
            if (!p.at("select") and !p.at("with") and !p.at("values") and !try p.startsQuery(0)) {
                const inner = try p.fromItem();
                try p.expect(")");
                return inner;
            }
            const query = try p.select();
            try p.expect(")");
            const as = try p.alias() orelse "";
            item.* = .{ .query = .{ .select = query, .alias = as, .columns = try p.columnNames() } };
        } else if (p.token.tag == .string) {
            const path = try p.string();
            const format = Format.of(path) orelse return p.diag.fail("only files that end in .csv, .tsv or .parquet can be read by name. read_csv('{s}') and read_parquet('{s}') read others", .{ path, path });
            const as = try p.alias() orelse std.fs.path.stem(path);
            item.* = .{ .file = .{ .path = path, .format = format, .alias = as, .columns = try p.columnNames() } };
        } else {
            const name = try p.identifier();
            const is = std.ascii.eqlIgnoreCase;
            if (p.at("(") and (is(name, "read_csv") or is(name, "read_csv_auto"))) return p.readCsv(name, item);
            if (p.at("(") and (is(name, "read_parquet") or is(name, "parquet_scan"))) {
                try p.expect("(");
                const path = try p.string();
                if (p.at(",")) return p.diag.fail("{s} does not support options yet", .{name});
                try p.expect(")");
                item.* = .{ .file = .{ .path = path, .format = .parquet, .alias = try p.alias() orelse name, .columns = try p.columnNames() } };
                return item;
            }
            if (p.at("(") and (is(name, "range") or is(name, "generate_series"))) return p.series(name, item);
            const full = try p.restOfName(name);
            // Without an alias, columns are found by the last part.
            const as = try p.alias() orelse if (full.ptr == name.ptr) name else if (std.mem.indexOfScalar(u8, full, '.')) |i| full[i + 1 ..] else full;
            item.* = .{ .table = .{ .name = full, .alias = as, .columns = try p.columnNames() } };
        }
        return item;
    }

    /// Whether the parenthesis here starts a query, such as (SELECT 1) UNION SELECT 2, and not a
    /// join, such as (SELECT 1) AS a JOIN b. Changes nothing.
    fn startsQuery(p: *Parser, depth: usize) Error!bool {
        if (!p.at("(")) return false;
        const start = p.*;
        defer p.* = start;
        try p.advance();
        if (depth < max_depth and !p.at("select") and !p.at("with") and !p.at("values") and !try p.startsQuery(depth + 1)) return false;
        var open: usize = 1;
        while (open > 0) : (try p.advance()) {
            if (p.token.tag == .end) return true;
            if (p.at("(")) open += 1;
            if (p.at(")")) open -= 1;
        }
        for ([_][]const u8{ ")", "union", "except", "intersect", "order", "limit", "offset" }) |word| if (p.at(word)) return true;
        return false;
    }

    /// read_csv('path', header = true, delim = ';', all_varchar = true)
    fn readCsv(p: *Parser, name: []const u8, item: *From) Error!*const From {
        try p.expect("(");
        var file: @FieldType(From, "file") = .{ .path = try p.string(), .alias = name, .columns = &.{} };
        while (try p.accept(",")) {
            const option = try p.identifier();
            const is = std.ascii.eqlIgnoreCase;
            try p.expect("=");
            if (is(option, "header")) {
                file.header = try p.truth();
            } else if (is(option, "all_varchar")) {
                file.all_varchar = try p.truth();
            } else if (is(option, "delim") or is(option, "sep")) {
                const text = try p.string();
                if (text.len != 1) return p.diag.fail("the delimiter must be one byte", .{});
                file.delimiter = text[0];
            } else return p.diag.fail("read_csv does not support {s} yet", .{option});
        }
        try p.expect(")");
        file.alias = try p.alias() orelse name;
        file.columns = try p.columnNames();
        item.* = .{ .file = file };
        return item;
    }

    fn truth(p: *Parser) Error!bool {
        if (try p.accept("true")) return true;
        if (try p.accept("false")) return false;
        return p.unexpected("true or false");
    }

    /// Whole numbers from a function: range(end), or range(start, end, step).
    fn series(p: *Parser, name: []const u8, item: *From) Error!*const From {
        try p.expect("(");
        var limits: [3]i64 = .{ 0, 0, 1 };
        var n: usize = 0;
        while (true) {
            if (n == 3) return p.unexpected(")");
            const minus = try p.accept("-");
            const value = std.math.cast(i64, try p.unsigned()) orelse return p.diag.fail("the number is too large", .{});
            limits[n] = if (minus) -value else value;
            n += 1;
            if (!try p.accept(",")) break;
        }
        try p.expect(")");
        if (n == 1) std.mem.swap(i64, &limits[0], &limits[1]);
        const as = try p.alias() orelse name;
        item.* = .{ .series = .{ .start = limits[0], .end = limits[1], .step = limits[2], .last = std.ascii.eqlIgnoreCase(name, "generate_series"), .alias = as, .name = name, .columns = try p.columnNames() } };
        return item;
    }

    fn alias(p: *Parser) Error!?[]const u8 {
        if (try p.accept("as")) return try p.identifier();
        if (p.token.tag == .quoted or (p.token.tag == .word and !isReserved(p.token.text))) return try p.identifier();
        return null;
    }

    fn columnNames(p: *Parser) Error![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        if (try p.accept("(")) {
            while (true) {
                try names.append(p.arena, try p.identifier());
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
        }
        return names.items;
    }

    fn expr(p: *Parser) Error!*const Expr {
        try p.nest();
        defer p.depth -= 1;
        var left = try p.conjunction();
        while (try p.accept("or")) left = try p.binary(.@"or", left, try p.conjunction());
        return left;
    }

    fn conjunction(p: *Parser) Error!*const Expr {
        var left = try p.negation();
        while (try p.accept("and")) left = try p.binary(.@"and", left, try p.negation());
        return left;
    }

    fn negation(p: *Parser) Error!*const Expr {
        if (!p.at("not")) return p.comparison();
        try p.nest();
        defer p.depth -= 1;
        try p.advance();
        return p.new(.{ .not = try p.negation() });
    }

    fn comparison(p: *Parser) Error!*const Expr {
        var left = try p.sum();
        while (true) {
            if (try p.accept("is")) {
                const not = try p.accept("not");
                if (try p.accept("distinct")) {
                    try p.expect("from");
                    left = try p.negateIf(!not, try p.same(left, try p.sum()));
                } else if (p.at("true") or p.at("false")) {
                    const wanted = try p.primary();
                    left = try p.negateIf(not, try p.same(left, wanted));
                } else {
                    try p.expect("null");
                    left = try p.negateIf(not, try p.new(.{ .is_null = left }));
                }
                continue;
            }
            const not = try p.accept("not");
            if (try p.accept("between")) {
                const low = try p.sum();
                try p.expect("and");
                const high = try p.sum();
                left = try p.new(.{ .between = .{ .value = left, .low = low, .high = high } });
            } else if (try p.accept("like")) {
                left = try p.new(.{ .like = .{ .value = left, .pattern = try p.sum() } });
            } else if (try p.accept("ilike")) {
                const small = try p.new(.{ .call = .{ .name = "lower", .args = try p.arena.dupe(*const Expr, &.{left}) } });
                const pattern = try p.string();
                for (pattern) |c| if (c >= 0x80) return p.diag.fail("ILIKE supports only ASCII yet", .{});
                left = try p.new(.{ .like = .{ .value = small, .pattern = try p.new(.{ .string = try std.ascii.allocLowerString(p.arena, pattern) }) } });
            } else if (try p.accept("in")) {
                try p.expect("(");
                if (p.at("select") or p.at("with")) {
                    left = try p.new(.{ .in_query = .{ .value = left, .query = try p.select() } });
                } else {
                    var items: std.ArrayList(*const Expr) = .empty;
                    while (true) {
                        try items.append(p.arena, try p.expr());
                        if (!try p.accept(",")) break;
                    }
                    left = try p.new(.{ .in_list = .{ .value = left, .items = items.items } });
                }
                try p.expect(")");
            } else {
                if (not) return p.unexpected("BETWEEN, LIKE or IN");
                const ops = .{ .{ "=", .eq }, .{ "==", .eq }, .{ "<>", .ne }, .{ "!=", .ne }, .{ "<=", .le }, .{ ">=", .ge }, .{ "<", .lt }, .{ ">", .gt } };
                inline for (ops) |op| if (try p.accept(op[0])) return p.binary(op[1], left, try p.sum());
                return left;
            }
            left = try p.negateIf(not, left);
        }
    }

    /// Whether two values are equal, where NULL equals NULL.
    fn same(p: *Parser, left: *const Expr, right: *const Expr) Error!*const Expr {
        const equal_ = try p.binary(.eq, left, right);
        const known = try p.new(.{ .call = .{ .name = "coalesce", .args = try p.arena.dupe(*const Expr, &.{ equal_, try p.new(.{ .boolean = false }) }) } });
        const nulls = try p.binary(.@"and", try p.new(.{ .is_null = left }), try p.new(.{ .is_null = right }));
        return p.binary(.@"or", known, nulls);
    }

    fn negateIf(p: *Parser, not: bool, e: *const Expr) Error!*const Expr {
        return if (not) p.new(.{ .not = e }) else e;
    }

    fn sum(p: *Parser) Error!*const Expr {
        var left = try p.product();
        while (true) {
            if (try p.accept("+")) {
                left = try p.binary(.add, left, try p.product());
            } else if (try p.accept("||")) {
                left = try p.binary(.concat, left, try p.product());
            } else if (try p.accept("-")) {
                left = try p.binary(.sub, left, try p.product());
            } else return left;
        }
    }

    fn product(p: *Parser) Error!*const Expr {
        var left = try p.power();
        while (true) {
            const op: BinaryOp = if (try p.accept("*")) .mul else if (try p.accept("/")) .div else if (try p.accept("//")) .int_div else if (try p.accept("%")) .mod else return left;
            left = try p.binary(op, left, try p.power());
        }
    }

    fn power(p: *Parser) Error!*const Expr {
        var left = try p.postfix();
        while (try p.accept("**") or try p.accept("^")) left = try p.binary(.pow, left, try p.postfix());
        return left;
    }

    fn postfix(p: *Parser) Error!*const Expr {
        if (p.at("-") or p.at("+")) {
            const minus = p.at("-");
            try p.nest();
            defer p.depth -= 1;
            try p.advance();
            const value = try p.postfix();
            return if (minus) p.binary(.sub, try p.new(.{ .number = .{ .value = 0, .scale = 0 } }), value) else value;
        }
        var e = try p.primary();
        while (try p.accept("::")) {
            const t = try p.typeName();
            e = if (t.kind == .date and e.* == .string) try p.date(e.string) else try p.new(.{ .cast = .{ .value = e, .type = t } });
        }
        return e;
    }

    fn primary(p: *Parser) Error!*const Expr {
        if (try p.accept("(")) {
            const inner = if (p.at("select") or p.at("with"))
                try p.new(.{ .scalar = try p.select() })
            else
                try p.expr();
            try p.expect(")");
            return inner;
        }
        switch (p.token.tag) {
            .number => {
                const text = p.token.text;
                try p.advance();
                if (std.mem.indexOfAny(u8, text, "eE") != null) return p.new(.{ .double = std.fmt.parseFloat(f64, text) catch
                    return p.diag.fail("the number {s} is not supported", .{text}) });
                const parsed = table.parseDecimal(text) orelse
                    return p.diag.fail("the number {s} is not supported", .{text});
                return p.new(.{ .number = .{ .value = parsed.value, .scale = parsed.scale } });
            },
            .string => return p.new(.{ .string = try p.string() }),
            .quoted => return p.columnOf(try p.identifier()),
            .word => {
                if (try p.accept("case")) return p.case();
                if (try p.accept("null")) return p.new(.null);
                if (try p.accept("true")) return p.new(.{ .boolean = true });
                if (try p.accept("false")) return p.new(.{ .boolean = false });
                const name = try p.identifier();
                if (p.token.tag == .string and std.ascii.eqlIgnoreCase(name, "date")) return p.date(try p.string());
                if (p.token.tag == .string and std.ascii.eqlIgnoreCase(name, "timestamp")) {
                    const text = try p.string();
                    return p.new(.{ .timestamp = table.parseTimestamp(text) orelse return p.diag.fail("'{s}' is not a timestamp", .{text}) });
                }
                if (std.ascii.eqlIgnoreCase(name, "interval") and (p.token.tag == .string or p.token.tag == .number)) return p.interval();
                if (!try p.accept("(")) return p.columnOf(name);
                const e = try p.call(name);
                try p.expect(")");
                return p.afterCall(name, e);
            },
            else => return p.unexpected("an expression"),
        }
    }

    /// FILTER and OVER.
    fn afterCall(p: *Parser, name: []const u8, call_: *const Expr) Error!*const Expr {
        var e = call_;
        if (e.* == .aggregate and try p.accept("filter")) {
            try p.expect("(");
            _ = try p.accept("where");
            const condition = try p.expr();
            try p.expect(")");
            const value = e.aggregate.arg orelse try p.new(.{ .number = .{ .value = 1, .scale = 0 } });
            const branches = try p.arena.dupe(Expr.Branch, &.{.{ .condition = condition, .value = value }});
            e = try p.new(.{ .aggregate = .{ .func = e.aggregate.func, .distinct = e.aggregate.distinct, .arg = try p.new(.{ .case = .{ .operand = null, .branches = branches, .otherwise = null } }) } });
        }
        if (!try p.accept("over")) return e;
        const over_ = if (try p.accept("(")) try p.over() else named: {
            const o = try p.arena.create(Over);
            o.* = .{};
            try p.named.append(p.arena, .{ .name = try p.identifier(), .over = o });
            break :named o;
        };
        switch (e.*) {
            .aggregate => |a| {
                if (a.distinct) return p.diag.fail("DISTINCT in window functions is not supported yet", .{});
                const func = std.meta.stringToEnum(window.Function, @tagName(a.func)) orelse
                    return p.diag.fail("{s} is not supported as a window function yet", .{name});
                return p.new(.{ .window = .{ .func = func, .args = if (a.arg) |x| try p.arena.dupe(*const Expr, &.{x}) else &.{}, .over = over_ } });
            },
            .call => |c| for (std.enums.values(window.Function)) |f| if (std.ascii.eqlIgnoreCase(c.name, @tagName(f)))
                return p.new(.{ .window = .{ .func = f, .args = c.args, .over = over_ } }),
            else => {},
        }
        return p.diag.fail("the window function {s} is not supported", .{name});
    }

    /// What stands between the parentheses after OVER, and the closing one.
    fn over(p: *Parser) Error!*Over {
        var result: Over = .{};
        if (try p.accept("partition")) {
            try p.expect("by");
            var keys: std.ArrayList(*const Expr) = .empty;
            while (true) {
                try keys.append(p.arena, try p.expr());
                if (!try p.accept(",")) break;
            }
            result.partition = keys.items;
        }
        result.order = try p.orderBy();
        if (result.order.len == 0) result.frame.end.kind = .end;
        const mode: ?window.Mode = for (std.enums.values(window.Mode)) |m| {
            if (try p.accept(@tagName(m))) break m;
        } else null;
        if (mode) |m| {
            result.frame.mode = m;
            const both = try p.accept("between");
            result.frame.start = try p.bound();
            if (both) try p.expect("and");
            result.frame.end = if (both) try p.bound() else .{ .kind = .current };
            if (p.at("exclude")) return p.diag.fail("EXCLUDE is not supported yet", .{});
            if (@intFromEnum(result.frame.start.kind) > @intFromEnum(result.frame.end.kind) or result.frame.start.kind == .end or result.frame.end.kind == .start)
                return p.diag.fail("the frame ends before it starts", .{});
        }
        try p.expect(")");
        const o = try p.arena.create(Over);
        o.* = result;
        return o;
    }

    fn bound(p: *Parser) Error!Over.Bound {
        if (try p.accept("current")) {
            try p.expect("row");
            return .{ .kind = .current };
        }
        const offset = if (try p.accept("unbounded")) null else try p.sum();
        if (try p.accept("preceding")) return .{ .kind = if (offset == null) .start else .preceding, .offset = offset };
        try p.expect("following");
        return .{ .kind = if (offset == null) .end else .following, .offset = offset };
    }

    fn orderBy(p: *Parser) Error![]const OrderItem {
        var order_by: std.ArrayList(OrderItem) = .empty;
        if (!try p.accept("order")) return &.{};
        try p.expect("by");
        while (true) {
            var item: OrderItem = .{ .expr = try p.expr() };
            if (try p.accept("desc")) item.descending = true else _ = try p.accept("asc");
            if (try p.accept("nulls")) {
                item.nulls_first = try p.accept("first");
                if (!item.nulls_first) try p.expect("last");
            }
            try order_by.append(p.arena, item);
            if (!try p.accept(",")) return order_by.items;
        }
    }

    fn columnOf(p: *Parser, name: []const u8) Error!*const Expr {
        if (try p.accept(".")) return p.new(.{ .column = .{ .table = name, .name = try p.identifier() } });
        return p.new(.{ .column = .{ .name = name } });
    }

    fn date(p: *Parser, text: []const u8) Error!*const Expr {
        return p.new(.{ .date = table.parseDate(text) orelse return p.diag.fail("'{s}' is not a date", .{text}) });
    }

    fn interval(p: *Parser) Error!*const Expr {
        const text = if (p.token.tag == .string) try p.string() else text: {
            const t = p.token.text;
            try p.advance();
            break :text t;
        };
        var parts = std.mem.tokenizeScalar(u8, text, ' ');
        var result: @FieldType(Expr, "interval") = .{ .months = 0, .days = 0 };
        var number = parts.next();
        if (number == null) return p.diag.fail("the interval '{s}' is not supported", .{text});
        while (number) |word| : (number = parts.next()) {
            const n: i64 = std.fmt.parseInt(i32, word, 10) catch
                return p.diag.fail("the interval '{s}' is not supported", .{text});
            var unit = parts.next() orelse unit: {
                if (p.token.tag != .word) return p.unexpected("a unit such as DAY or MONTH");
                const name = p.token.text;
                try p.advance();
                break :unit name;
            };
            if (std.ascii.endsWithIgnoreCase(unit, "s")) unit.len -= 1;
            const u = unitOf(unit) orelse return p.diag.fail("intervals of {s} are not supported yet", .{unit});
            switch (u) {
                .day => result.days += n,
                .week => result.days += n * 7,
                .month => result.months += n,
                .quarter => result.months += n * 3,
                .year => result.months += n * 12,
                .decade => result.months += n * 120,
                else => result.micros += n * u.micros().?,
            }
        }
        const micros = @as(i128, result.days) * table.day_micros + result.micros;
        if (@abs(micros) > table.max_days * table.day_micros or @abs(result.months) > 1_200_000)
            return p.diag.fail("an interval goes up to 100000 years", .{});
        return p.new(.{ .interval = result });
    }

    fn unitOf(name: []const u8) ?table.TimeUnit {
        for (std.enums.values(table.TimeUnit)) |u| if (std.ascii.eqlIgnoreCase(name, @tagName(u))) return u;
        return null;
    }

    fn case(p: *Parser) Error!*const Expr {
        try p.nest();
        defer p.depth -= 1;
        const operand = if (p.at("when")) null else try p.expr();
        var branches: std.ArrayList(Expr.Branch) = .empty;
        while (try p.accept("when")) {
            const condition = try p.expr();
            try p.expect("then");
            try branches.append(p.arena, .{ .condition = condition, .value = try p.expr() });
        }
        if (branches.items.len == 0) return p.unexpected("WHEN");
        const otherwise = if (try p.accept("else")) try p.expr() else null;
        try p.expect("end");
        return p.new(.{ .case = .{ .operand = operand, .branches = branches.items, .otherwise = otherwise } });
    }

    /// What stands between the parentheses after a name.
    fn call(p: *Parser, name: []const u8) Error!*const Expr {
        const is = std.ascii.eqlIgnoreCase;
        if (is(name, "exists")) return p.new(.{ .exists = try p.select() });
        const strict = is(name, "cast");
        if (strict or is(name, "try_cast")) {
            const value = try p.expr();
            try p.expect("as");
            const t = try p.typeName();
            if (strict and t.kind == .date and value.* == .string) return p.date(value.string);
            return p.new(.{ .cast = .{ .value = value, .type = t, .strict = strict } });
        }
        var args: std.ArrayList(*const Expr) = .empty;
        if (is(name, "extract")) {
            if (p.token.tag != .word) return p.unexpected("YEAR, MONTH or DAY");
            const part = p.token.text;
            try p.advance();
            try p.expect("from");
            try args.append(p.arena, try p.expr());
            return p.new(.{ .call = .{ .name = part, .args = args.items } });
        }
        if (AggregateFn.named(name)) |f| {
            if (f == .count and try p.accept("*")) return p.new(.{ .aggregate = .{ .func = f, .arg = null } });
            const distinct = try p.accept("distinct");
            return p.new(.{ .aggregate = .{ .func = f, .arg = try p.expr(), .distinct = distinct } });
        }
        if (!p.at(")")) while (true) {
            try args.append(p.arena, try p.expr());
            // substring(x FROM 1 FOR 2)
            if (is(name, "substring") and (try p.accept("from") or try p.accept("for"))) continue;
            if (!try p.accept(",")) break;
        };
        return p.new(.{ .call = .{ .name = name, .args = args.items } });
    }

    fn new(p: *Parser, e: Expr) Error!*const Expr {
        p.operators += 1;
        if (p.operators > max_operators) return p.diag.fail("the query has too many operators", .{});
        const node = try p.arena.create(Expr);
        node.* = e;
        return node;
    }

    fn binary(p: *Parser, op: BinaryOp, left: *const Expr, right: *const Expr) Error!*const Expr {
        return p.new(.{ .binary = .{ .op = op, .left = left, .right = right } });
    }

    fn isReserved(text: []const u8) bool {
        const reserved = [_][]const u8{
            "select",   "from",  "where", "group", "order", "by",    "limit", "offset", "having",  "and",     "or",   "as",    "between", "not",  "in",         "is",     "like",      "on",
            "join",     "inner", "left",  "right", "full",  "cross", "using", "case",   "when",    "values",  "then", "else",  "end",     "null", "union",      "except", "intersect", "with",
            "distinct", "asc",   "desc",  "nulls", "true",  "false", "for",   "window", "qualify", "natural", "asof", "outer", "semi",    "anti", "positional",
        };
        for (reserved) |word| if (std.ascii.eqlIgnoreCase(word, text)) return true;
        return false;
    }

    fn identifier(p: *Parser) Error![]const u8 {
        const text = p.token.text;
        if (p.token.tag == .quoted) {
            try p.advance();
            const inner = text[1 .. text.len - 1];
            return if (std.mem.indexOfScalar(u8, inner, '"') == null) inner else std.mem.replaceOwned(u8, p.arena, inner, "\"\"", "\"");
        }
        // LEFT and RIGHT are functions too.
        const function = (p.at("left") or p.at("right")) and std.mem.startsWith(u8, std.mem.trimStart(u8, p.source[p.pos..], " "), "(");
        if (p.token.tag != .word or (isReserved(text) and !function)) return p.unexpected("a name");
        try p.advance();
        return text;
    }

    /// `t`, `database.t`, `main.t` or `database.main.t`: each database has one schema, called main.
    fn tableName(p: *Parser) Error![]const u8 {
        return p.restOfName(try p.identifier());
    }

    fn restOfName(p: *Parser, first: []const u8) Error![]const u8 {
        if (!try p.accept(".")) return first;
        const second = try p.identifier();
        const is = std.ascii.eqlIgnoreCase;
        if (!try p.accept(".")) return if (is(first, "main")) second else p.qualified(first, second);
        if (!is(second, "main")) return p.diag.fail("there is no schema {s}: main is the only one", .{second});
        return p.qualified(first, try p.identifier());
    }

    fn qualified(p: *Parser, database: []const u8, name: []const u8) Error![]const u8 {
        return std.mem.concat(p.arena, u8, &.{ database, ".", name });
    }

    /// ATTACH 'path' AS name (READ_ONLY)
    fn attach(p: *Parser) Error!Statement {
        _ = try p.accept("database");
        const if_missing = try p.accept("if");
        if (if_missing) {
            try p.expect("not");
            try p.expect("exists");
        }
        const path = try p.string();
        const name = if (try p.accept("as")) try p.identifier() else null;
        var read_only = false;
        if (try p.accept("(")) {
            try p.expect("read_only");
            read_only = !try p.accept("false");
            if (read_only) _ = try p.accept("true");
            try p.expect(")");
        }
        return .{ .attach = .{ .path = path, .name = name, .read_only = read_only, .if_missing = if_missing } };
    }

    fn unsigned(p: *Parser) Error!usize {
        if (p.token.tag != .number) return p.unexpected("a number");
        const value = std.fmt.parseInt(usize, p.token.text, 10) catch return p.unexpected("a whole number");
        try p.advance();
        return value;
    }

    fn string(p: *Parser) Error![]const u8 {
        if (p.token.tag != .string) return p.unexpected("a string");
        const raw = p.token.text[1 .. p.token.text.len - 1];
        try p.advance();
        return std.mem.replaceOwned(u8, p.arena, raw, "''", "'");
    }

    fn at(p: *const Parser, text: []const u8) bool {
        if (p.token.tag != .word and p.token.tag != .symbol) return false;
        return std.ascii.eqlIgnoreCase(p.token.text, text);
    }

    /// Whether `text` comes right after the word here.
    fn followedBy(p: *const Parser, text: []const u8) bool {
        var copy_ = p.*;
        var unused: Diagnostic = .{};
        copy_.diag = &unused;
        copy_.advance() catch return false;
        return copy_.at(text);
    }

    fn accept(p: *Parser, text: []const u8) Error!bool {
        if (!p.at(text)) return false;
        try p.advance();
        return true;
    }

    fn expect(p: *Parser, comptime text: []const u8) Error!void {
        if (!try p.accept(text)) return p.unexpected(text);
    }

    fn unexpected(p: *Parser, wanted: []const u8) error{Sql} {
        const found = if (p.token.tag == .end) "the end" else p.token.text[0..@min(p.token.text.len, 60)];
        const where = if (p.token.tag == .end) p.source[p.source.len..] else p.token.text;
        return p.diag.failAt(where, "expected {s}, found {s}", .{ wanted, found });
    }

    fn advance(p: *Parser) Error!void {
        const s = p.source;
        while (p.pos < s.len) {
            if (std.ascii.isWhitespace(s[p.pos])) {
                p.pos += 1;
            } else if (std.mem.startsWith(u8, s[p.pos..], "--")) {
                p.pos = std.mem.indexOfScalarPos(u8, s, p.pos, '\n') orelse s.len;
            } else if (std.mem.startsWith(u8, s[p.pos..], "/*")) {
                p.pos = 2 + (std.mem.indexOfPos(u8, s, p.pos + 2, "*/") orelse
                    return p.diag.failAt(s[p.pos..][0..2], "the comment has no end", .{}));
            } else break;
        }
        const start = p.pos;
        if (start == s.len) {
            p.token = .{ .tag = .end, .text = "" };
            return;
        }
        var end = start + 1;
        const c = s[start];
        if (std.ascii.isAlphabetic(c) or c == '_') {
            while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '_')) end += 1;
            p.token = .{ .tag = .word, .text = s[start..end] };
        } else if (std.ascii.isDigit(c) or (c == '.' and end < s.len and std.ascii.isDigit(s[end]))) {
            while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == '.')) end += 1;
            if (end < s.len and (s[end] == 'e' or s[end] == 'E')) {
                end += 1;
                if (end < s.len and (s[end] == '-' or s[end] == '+')) end += 1;
                while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
            }
            p.token = .{ .tag = .number, .text = s[start..end] };
        } else if (c == '\'' or c == '"') {
            while (true) {
                end = std.mem.indexOfScalarPos(u8, s, end, c) orelse
                    return p.diag.failAt(s[start..][0..1], "the text has no closing quote", .{});
                end += 1;
                if (end < s.len and s[end] == c) end += 1 else break;
            }
            p.token = .{ .tag = if (c == '"') .quoted else .string, .text = s[start..end] };
        } else {
            for ([_][]const u8{ "<=", ">=", "<>", "!=", "||", "::", "//", "==", "**" }) |two| {
                if (std.mem.startsWith(u8, s[start..], two)) end = start + 2;
            }
            p.token = .{ .tag = .symbol, .text = s[start..end] };
        }
        p.pos = end;
    }
};
