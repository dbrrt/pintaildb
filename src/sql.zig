//! SQL text to syntax tree. Everything is allocated in the arena passed to `Parser`.
const std = @import("std");
const boxed = @import("boxed.zig");
const table = @import("table.zig");
const define = @import("define.zig");
const system = @import("system.zig");
const Definitions = define.Definitions;
const window = @import("window.zig");
const unicode = @import("unicode.zig");
const aggregate = @import("aggregate.zig");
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
    /// One of `aggregate.list`.
    other,

    /// Whether it tells how far the values are from their average.
    pub fn isSpread(f: AggregateFn) bool {
        return switch (f) {
            .stddev_samp, .stddev_pop, .var_samp, .var_pop => true,
            .count, .sum, .avg, .min, .max, .other => false,
        };
    }

    fn named(name: []const u8) ?AggregateFn {
        const other = .{ .{ "stddev", .stddev_samp }, .{ "variance", .var_samp }, .{ "mean", .avg }, .{ "bool_and", .min }, .{ "bool_or", .max }, .{ "sum_no_overflow", .sum } };
        inline for (other) |o| if (std.ascii.eqlIgnoreCase(name, o[0])) return o[1];
        for (std.enums.values(AggregateFn)) |f| if (f != .other and std.ascii.eqlIgnoreCase(name, @tagName(f))) return f;
        return null;
    }
};

pub const Expr = union(enum) {
    column: struct { table: ?[]const u8 = null, name: []const u8 },
    /// What `*` stands for. The parser does not make these.
    place: struct { relation: usize, column: usize },
    null,
    /// The column that COLUMNS stands for at the moment, and which columns it finds.
    columns: *const SelectItem.Star,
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
    aggregate: struct { func: AggregateFn, arg: ?*const Expr, distinct: bool = false, more: ?*const More = null },
    window: struct { func: window.Function, args: []const *const Expr, over: *const Over, more: ?*const More = null, ignore_nulls: bool = false, order: []const OrderItem = &.{} },

    /// What an aggregate of `aggregate.list` reads.
    pub const More = struct {
        /// Its place in the list.
        function: usize,
        args: []const *const Expr,
        /// The separator, or which quantile.
        constant: ?*const Expr = null,
        order: []const OrderItem = &.{},
        filter: ?*const Expr = null,
        distinct: bool = false,
        descending: bool = false,
    };

    pub const Branch = struct { condition: *const Expr, value: *const Expr };
};

pub const Format = enum {
    csv,
    parquet,
    json,
    arrow,

    /// Null if the name does not tell.
    fn of(path: []const u8) ?Format {
        const name = if (isGzip(path)) path[0 .. path.len - 3] else path;
        for ([_]struct { []const u8, Format }{ .{ ".csv", .csv }, .{ ".tsv", .csv }, .{ ".parquet", .parquet }, .{ ".json", .json }, .{ ".jsonl", .json }, .{ ".ndjson", .json }, .{ ".arrow", .arrow }, .{ ".arrows", .arrow }, .{ ".feather", .arrow } }) |x|
            if (std.ascii.endsWithIgnoreCase(name, x[0])) return x[1];
        return null;
    }

    fn named(p: *Parser, name: []const u8) Error!Format {
        return std.meta.stringToEnum(Format, try std.ascii.allocLowerString(p.arena, name)) orelse p.diag.fail("the format {s} is not supported yet", .{name});
    }
};

pub fn isGzip(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".gz");
}

/// How to read files. Null is what the file itself tells.
pub const Read = struct {
    header: ?bool = null,
    delimiter: ?u8 = null,
    /// `csv.no_quote` for none.
    quote: ?u8 = null,
    escape: ?u8 = null,
    all_varchar: bool = false,
    /// Lines before the first one that counts.
    skip: usize = 0,
    /// Texts that stand for NULL.
    nulls: []const []const u8 = &.{""},
    /// Whether they do so in quotes too.
    quoted_nulls: bool = true,
    /// Names for the first columns.
    names: []const []const u8 = &.{},
    /// All columns.
    columns: []const ColumnDef = &.{},
    /// Types of some columns, which have no names if they are the first ones.
    types: []const ColumnDef = &.{},
    /// Whether files can have different columns.
    by_name: bool = false,
    /// A column for the path of the file.
    filename: ?[]const u8 = null,
    /// Whether there is a column with the number of each row in its file.
    row_number: bool = false,
    /// Whether folders such as year=2024 are columns.
    hive: ?bool = null,
    json: @import("shape.zig").Options = .{},
};

/// How to write a file.
pub const Write = struct {
    path: []const u8,
    format: Format,
    header: bool = true,
    delimiter: u8 = ',',
    quote: u8 = '"',
    escape: u8 = '"',
    /// Columns whose texts always have quotes. "*" stands for all of them.
    force_quote: []const []const u8 = &.{},
    null_text: []const u8 = "",
    /// JSON as one array, and not as lines.
    array: bool = false,
    compression: ?Compression = null,
    /// A folder for each value of these columns.
    partition_by: []const []const u8 = &.{},
    overwrite: bool = false,
    /// Whether to first delete all files in the folder.
    clear: bool = false,
    group_rows: usize = 122_880,

    pub const Compression = enum { uncompressed, none, snappy, gzip, zstd, lz4, lz4_raw, brotli };
};

/// The rows that a window function sees.
pub const Over = struct {
    partition: []const *const Expr = &.{},
    order: []const OrderItem = &.{},
    frame: Frame = .{},
    /// The window that this one adds to.
    base: []const u8 = "",
    /// Whether the frame was written.
    framed: bool = false,

    pub const Frame = struct { mode: window.Mode = .range, start: Bound = .{ .kind = .start }, end: Bound = .{ .kind = .current }, exclude: window.Exclude = .none };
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

/// Whether each call gives another value. The same call, in one place, has one value for each row.
pub fn isVolatile(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "random") or std.ascii.eqlIgnoreCase(name, "uuid") or std.ascii.eqlIgnoreCase(name, "gen_random_uuid") or std.ascii.eqlIgnoreCase(name, "uuidv4") or std.ascii.eqlIgnoreCase(name, "uuidv7") or std.ascii.eqlIgnoreCase(name, "nextval");
}

fn compare(a: anytype, b: @TypeOf(a), comptime deep: bool) bool {
    const T = @TypeOf(a);
    if (T == table.Type) return a.same(b);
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
            if (T == Expr and a == .call and isVolatile(a.call.name)) return false;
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
    /// Once for each column that `star` finds, which `columns` in the expression stands for.
    each: struct { expr: *const Expr, name: ?[]const u8 = null, star: Star },

    /// `*` with some columns left out or changed, or COLUMNS.
    pub const Star = struct {
        table: ?[]const u8 = null,
        exclude: []const []const u8 = &.{},
        replace: []const Replaced = &.{},
        rename: []const Renamed = &.{},
        /// Whether it may find nothing.
        optional: bool = false,
        /// A regular expression that is somewhere in the name.
        pattern: ?*const Expr = null,
        /// A condition on the name, and what it calls the name.
        lambda: ?struct { name: []const u8, condition: *const Expr } = null,

        pub const Replaced = struct { name: []const u8, expr: *const Expr };
        pub const Renamed = struct { from: []const u8, to: []const u8 };
    };

    /// The expressions in it, counted from 0.
    pub fn part(item: *const SelectItem, i: usize) ?*const Expr {
        return switch (item.*) {
            .expr => |x| if (i == 0) x.expr else null,
            .star => null,
            .each => |x| if (i == 0) x.expr else if (i <= x.star.replace.len) x.star.replace[i - 1].expr else null,
        };
    }

    pub fn has(item: *const SelectItem, comptime f: fn (*const Expr) bool) bool {
        var i: usize = 0;
        while (item.part(i)) |e| : (i += 1) if (f(e)) return true;
        return false;
    }
};
pub const OrderItem = struct {
    expr: *const Expr,
    descending: bool = false,
    nulls_first: bool = false,
    /// ORDER BY ALL: by every column of the result.
    all: bool = false,
};
pub const SetOp = enum { @"union", intersect, except };
/// `positional` takes the rows of both sides as they come. `asof` finds the nearest row.
pub const JoinKind = enum { inner, left, right, full, positional, asof, asof_left };
pub const From = union(enum) {
    table: struct { name: []const u8, alias: []const u8, columns: []const []const u8 },
    query: struct { select: *const Select, alias: []const u8, columns: []const []const u8 },
    /// Paths can have wildcards.
    file: struct { paths: []const []const u8, format: Format = .csv, read: Read = .{}, alias: []const u8, columns: []const []const u8 },
    values: struct { rows: []const []const *const Expr, alias: []const u8, columns: []const []const u8 },
    /// `last` tells whether `end` belongs to it.
    series: struct { start: *const Expr, end: *const Expr, step: *const Expr, last: bool, name: []const u8, alias: []const u8, columns: []const []const u8 },
    /// What the database says about itself.
    system: System,
    set: struct { op: SetOp, all: bool, left: *const Select, right: *const Select, by_name: bool = false },
    /// What a query gives: its columns, or facts about their values.
    summary: struct { select: *const Select, what: enum { describe, summarize } },
    /// A column for each value of `on`.
    pivot: struct {
        select: *const Select,
        on: *const Expr,
        /// Null for all values that there are.
        values: ?[]const SelectItem,
        using: []const SelectItem,
        /// Null for all columns that are not used otherwise.
        group: ?[]const []const u8,
    },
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
/// Whether some of an expression gives a row for each element of a list.
pub fn hasUnnest(e: *const Expr) bool {
    var finder: struct {
        found: bool = false,
        fn visit(f: *@This(), x: *const Expr) Error!void {
            if (isUnnest(x)) f.found = true else try @import("plan.zig").walk(x, f, visit);
        }
    } = .{};
    finder.visit(e) catch {};
    return finder.found;
}

pub fn isUnnest(e: *const Expr) bool {
    return e.* == .call and std.ascii.eqlIgnoreCase(e.call.name, "unnest");
}

/// A `recursive` one can read its own rows.
pub const With = struct { name: []const u8, columns: []const []const u8, select: *const Select, recursive: bool = false, key: []const []const u8 = &.{} };
pub const Select = struct {
    with: []const With = &.{},
    /// It is an unnest(x) in FROM, which can read the table before it.
    unnests: bool = false,
    /// LATERAL that can give more than one row for each row outside.
    lateral: bool = false,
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
    /// What LIMIT and OFFSET say, if only running it tells. `limit` allows all rows then.
    limit_by: ?*const Expr = null,
    offset_by: ?*const Expr = null,
    /// Of all rows, instead of the number in `limit`.
    percent: ?f64 = null,
    offset: usize = 0,
    /// DISTINCT ON, until ORDER BY is known.
    distinct_on: []const *const Expr = &.{},
};
/// What to do if a table exists already.
pub const IfExists = enum { fail, keep, replace };
/// The type is unknown for a generated column that does not say it.
pub const ColumnDef = struct { name: []const u8, type: table.Type, not_null: bool = false };
pub const System = struct {
    what: What,
    name: []const u8 = "",
    /// What the last three read.
    file: ?*const From = null,

    pub const What = enum { tables, columns, table_info, duckdb_tables, duckdb_columns, duckdb_views, duckdb_indexes, duckdb_sequences, duckdb_schemas, duckdb_databases, duckdb_constraints, duckdb_types, duckdb_functions, duckdb_settings, parquet_schema, parquet_metadata, glob, read_text, read_blob, sniff_csv };
};

pub const Insert = struct {
    name: []const u8,
    columns: []const []const u8 = &.{},
    /// Null for one row of defaults.
    select: ?*const Select,
    /// Whether the columns of the query are found by their names.
    by_name: bool = false,
    conflict: ?Conflict = null,
    returning: []const SelectItem = &.{},
};

/// What happens to a new row whose key is there already.
pub const Conflict = struct {
    /// The key that this is about, or none for any.
    key: []const []const u8 = &.{},
    action: enum { nothing, replace, update },
    columns: []const []const u8 = &.{},
    values: []const *const Expr = &.{},
    where: ?*const Expr = null,
};

pub const Alteration = union(enum) {
    add: struct { column: ColumnDef, default: ?[]const u8, if_missing: bool },
    drop: struct { column: []const u8, if_exists: bool },
    rename_column: struct { from: []const u8, to: []const u8 },
    rename: []const u8,
    type: struct { column: []const u8, type: table.Type, value: ?*const Expr },
    not_null: struct { column: []const u8, value: bool },
    /// Null takes the default away.
    default: struct { column: []const u8, text: ?[]const u8 },
    primary_key: []const []const u8,
};

pub const Merge = struct {
    name: []const u8,
    alias: []const u8,
    source: *const From,
    /// Null if `using` has the columns.
    on: ?*const Expr,
    using: []const []const u8 = &.{},
    /// The first one that fits is what happens to a row.
    clauses: []const Clause,
    returning: []const SelectItem = &.{},
    with: []const With = &.{},

    pub const Clause = struct {
        /// Rows of both, those that only the source has, or those that only the table has.
        side: enum { both, source, target },
        condition: ?*const Expr,
        action: enum { nothing, delete, update, insert },
        columns: []const []const u8 = &.{},
        values: []const *const Expr = &.{},
        /// INSERT * takes all columns of the source, and so does UPDATE without SET.
        all: bool = false,
        by_name: bool = false,
    };
};

pub const Statement = union(enum) {
    create_table: struct { name: []const u8, columns: []const ColumnDef, exists: IfExists, rules: table.Rules = .{}, temporary: bool = false },
    /// A view, a macro and so on.
    define: struct { what: define.Definition, exists: IfExists },
    forget: struct { kind: define.Kind, name: []const u8, if_exists: bool, cascade: bool = false },
    set_variable: struct { name: []const u8, value: *const Expr },
    begin,
    commit,
    rollback,
    alter: struct { name: []const u8, if_exists: bool, what: Alteration },
    merge: Merge,
    copy_to: struct { select: *const Select, how: Write },
    /// Writes all tables, and what makes them again, into a folder.
    export_database: struct { path: []const u8, format: Format },
    import_database: []const u8,
    drop_table: struct { name: []const u8, if_exists: bool },
    /// DELETE, or UPDATE if there are columns to set.
    change: struct { name: []const u8, where: ?*const Expr, columns: []const []const u8 = &.{}, values: []const *const Expr = &.{}, alias: ?[]const u8 = null, from: []const *const From = &.{}, returning: []const SelectItem = &.{}, with: []const With = &.{} },
    create_index: struct { name: []const u8, table: []const u8, parts: []const []const u8, plain: bool, unique: bool, if_missing: bool },
    drop_index: struct { name: []const u8, if_exists: bool },
    comment: struct { table: []const u8, view: bool = false, column: ?[]const u8, text: ?[]const u8 },
    /// `run` tells whether to run it and measure.
    explain: struct { select: *const Select, run: bool },
    show_tables,
    show_databases,
    /// Opens a database file, or makes one. Without a name, it gets the one of the file.
    attach: struct { path: []const u8, name: ?[]const u8, read_only: bool, if_missing: bool },
    detach: struct { name: []const u8, if_exists: bool },
    /// Names without a database mean this one from now on.
    use: []const u8,
    /// CHECKPOINT, VACUUM and ANALYZE, which only look whether the names are there.
    checkpoint: struct { table: ?[]const u8 = null, database: ?[]const u8 = null },
    describe: []const u8,
    copy: struct { name: []const u8, columns: []const []const u8, path: []const u8, read: Read },
    create_table_as: struct { name: []const u8, select: *const Select, exists: IfExists, columns: []const []const u8 = &.{}, temporary: bool = false },
    /// Without names, the columns are those of the table, in order.
    insert: Insert,
    set_threads: usize,
    /// Null for what it was at the start.
    set_memory: ?[]const u8,
    set_zone: []const u8,
    select: *const Select,
};

/// An aggregate of the rows for which a condition is true.
pub fn filtered(arena: Allocator, e: *const Expr, condition: *const Expr) Allocator.Error!*const Expr {
    const a = e.aggregate;
    const result = try arena.create(Expr);
    if (a.more) |given| {
        const more = try arena.create(Expr.More);
        more.* = given.*;
        more.filter = condition;
        result.* = .{ .aggregate = .{ .func = .other, .arg = null, .more = more } };
        return result;
    }
    const one = try arena.create(Expr);
    one.* = .{ .number = .{ .value = 1, .scale = 0 } };
    const branches = try arena.dupe(Expr.Branch, &.{.{ .condition = condition, .value = a.arg orelse one }});
    const case_ = try arena.create(Expr);
    case_.* = .{ .case = .{ .operand = null, .branches = branches, .otherwise = null } };
    result.* = .{ .aggregate = .{ .func = a.func, .distinct = a.distinct, .arg = case_ } };
    return result;
}

/// A function that no query can name: whether EXISTS finds a row. It would have to be NULL where
/// some value is, so it only stands for a condition of WHERE.
pub const row_in = "\x00rows";
/// The same where it is a value, with the query and the row.
pub const row_in_any = "\x00rows_in";

/// A lambda: what it computes, and after that its parameters.
pub const lambda = "\x00lambda";

/// Text with a collation: the text, and what it is compared by.
pub const collate = "\x00collate";

/// Stands for DEFAULT among the values of INSERT.
pub const default_value = "\x00default";

/// Parses an expression that was kept as text.
pub fn parseExpr(arena: Allocator, diag: *Diagnostic, definitions: ?*const Definitions, text: []const u8) Error!*const Expr {
    var p: Parser = .{ .arena = arena, .source = text, .diag = diag, .definitions = definitions };
    try p.advance();
    const e = try p.expr();
    if (p.token.tag != .end) return p.unexpected("the end of the expression");
    return e;
}

/// The text of an expression, where a column gets another name.
pub fn renameColumn(arena: Allocator, diag: *Diagnostic, text: []const u8, table_name: []const u8, from: []const u8, to: []const u8) Error![]const u8 {
    var p: Parser = .{ .arena = arena, .source = text, .diag = diag };
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    // The token before the point in front of a name.
    var before: []const u8 = "";
    var last: []const u8 = "";
    try p.advance();
    while (p.token.tag != .end) {
        const name = p.token.text;
        const at_ = p.pos;
        const is_name = p.token.tag == .word or p.token.tag == .quoted;
        const bare = std.mem.trim(u8, name, "\"");
        const field = std.mem.eql(u8, last, ".") and !std.ascii.eqlIgnoreCase(std.mem.trim(u8, before, "\""), table_name);
        if (is_name and std.ascii.eqlIgnoreCase(bare, from) and !p.follows('(') and !field) {
            const quotes: usize = if (p.token.tag == .quoted and name[0] != '"') 2 else 0;
            const start = at_ - name.len - quotes;
            try out.appendSlice(arena, text[copied..start]);
            try out.append(arena, '"');
            for (to) |c| try out.appendSlice(arena, if (c == '"') "\"\"" else &.{c});
            try out.append(arena, '"');
            copied = at_;
        }
        before = last;
        last = name;
        try p.advance();
    }
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

/// The type that a text names.
pub fn parseType(arena: Allocator, diag: *Diagnostic, definitions: ?*const Definitions, text: []const u8) Error!table.Type {
    var p: Parser = .{ .arena = arena, .source = text, .diag = diag, .definitions = definitions };
    try p.advance();
    const t = try p.typeName();
    if (p.token.tag != .end) return p.unexpected("the end of the type");
    return t;
}

pub const Error = error{Sql} || Allocator.Error;

/// Whether a word cannot be a name without quotes.
pub fn isReserved(text: []const u8) bool {
    const reserved = [_][]const u8{
        "select",  "from",     "where",      "group", "order", "by",    "limit", "offset", "having", "and",     "or",      "as",   "between", "not",   "in",      "is",          "like",      "on",
        "join",    "inner",    "left",       "right", "full",  "cross", "using", "case",   "when",   "values",  "then",    "else", "end",     "null",  "union",   "except",      "intersect", "with",
        "collate", "distinct", "asc",        "desc",  "nulls", "true",  "false", "for",    "window", "qualify", "natural", "asof", "outer",   "pivot", "unpivot", "tablesample", "into",      "returning",
        "semi",    "anti",     "positional",
    };
    for (reserved) |word| if (std.ascii.eqlIgnoreCase(word, text)) return true;
    return false;
}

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
    try std.testing.expectEqualStrings("there is no table mising\n\nLINE 2: SELECT 'ü', a FROM mising\n                           ^^^^^^\n\nDid you mean missing?", w.buffered());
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
    /// Views and macros that queries can use.
    definitions: ?*const Definitions = null,
    /// What names stand for inside of a macro, and $1 inside of a prepared statement.
    params: []const Param = &.{},
    /// How many ? there were.
    marks: usize = 0,
    /// Set while a prepared statement is only checked, and has no values yet.
    preparing: bool = false,
    /// Whether DEFAULT is a value here.
    defaults: bool = false,
    /// Names from WITH, which hide views.
    known: std.ArrayList([]const u8) = .empty,
    /// The columns of COLUMNS in the item of SELECT that is read.
    star: ?SelectItem.Star = null,
    /// Whether the operator that is combined matches columns by name.
    by_name: bool = false,
    /// Conditions of SEMI and ANTI JOIN, which belong to WHERE.
    conditions: std.ArrayList(*const Expr) = .empty,
    /// Tables of LATERAL, whose columns are expressions.
    laterals: std.ArrayList(Lateral) = .empty,
    /// Whether they have to stay tables, for a `*` that says which columns it takes.
    keep_laterals: bool = false,
    /// Makes names that no query has.
    invented: usize = 0,
    /// Whether the last call had IGNORE NULLS.
    ignore_nulls: bool = false,
    /// The parameters of the lambdas around this place, the innermost one last.
    lambdas: std.ArrayList(Param) = .empty,
    /// What stands before the point of `x.f(y)`, until its arguments are read.
    receiver: ?*const Expr = null,
    /// ORDER BY in the arguments of the last call.
    inner_order: []const OrderItem = &.{},
    depth: usize = 0,
    operators: usize = 0,
    combined: usize = 0,
    /// Windows that were used by name before the WINDOW clause of their query.
    named: std.ArrayList(Named) = .empty,

    const Named = struct { name: []const u8, over: *Over };
    const Param = struct { name: []const u8, expr: *const Expr };
    const Lateral = struct { alias: []const u8, columns: []const []const u8, select: *const Select };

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
        p.known.clearRetainingCapacity();
        const statement_ = try p.statement();
        if (p.token.tag != .end) try p.expect(";");
        return statement_;
    }

    fn statement(p: *Parser) Error!Statement {
        if (p.at("with")) {
            const before = p.*;
            const with = try p.withList();
            const is_change = p.at("insert") or p.at("update") or p.at("delete") or p.at("merge");
            if (is_change) {
                defer p.known.clearRetainingCapacity();
                var result = try p.statement();
                switch (result) {
                    .insert => |*i| {
                        const q = i.select orelse return result;
                        const own = try p.arena.create(Select);
                        own.* = q.*;
                        own.with = try std.mem.concat(p.arena, With, &.{ with, q.with });
                        i.select = own;
                    },
                    .change => |*c| c.with = with,
                    .merge => |*m| m.with = with,
                    else => unreachable,
                }
                return result;
            }
            p.* = before;
            p.known.clearRetainingCapacity();
        }
        return if (try p.accept("create"))
            try p.create()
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
            const measured = try p.accept("analyze");
            break :explain .{ .explain = .{ .select = try p.select(), .run = measured } };
        } else if (try p.accept("export")) export_: {
            try p.expect("database");
            const path = try p.string();
            var format: Format = .csv;
            if (try p.accept("(")) {
                try p.expect("format");
                format = try .named(p, if (p.token.tag == .string) try p.string() else try p.identifier());
                try p.expect(")");
            }
            break :export_ .{ .export_database = .{ .path = path, .format = format } };
        } else if (try p.accept("import")) import_: {
            try p.expect("database");
            break :import_ .{ .import_database = try p.string() };
        } else if (try p.accept("show")) show: {
            if (try p.accept("databases")) break :show .show_databases;
            try p.expect("tables");
            break :show .show_tables;
        } else if (p.at("describe") or p.at("desc")) describe: {
            const before = p.*;
            try p.advance();
            _ = try p.accept("table");
            if (!p.startsSelect() and !p.at("(")) break :describe .{ .describe = try p.tableName() };
            p.* = before;
            break :describe .{ .select = try p.select() };
        } else if (try p.accept("attach"))
            try p.attach()
        else if (try p.accept("detach")) detach: {
            _ = try p.accept("database");
            const if_exists = try p.accept("if");
            if (if_exists) try p.expect("exists");
            break :detach .{ .detach = .{ .name = try p.identifier(), .if_exists = if_exists } };
        } else if (try p.accept("use"))
            .{ .use = try p.tableName() }
        else if (p.at("force") or p.at("checkpoint")) checkpoint: {
            _ = try p.accept("force");
            try p.expect("checkpoint");
            break :checkpoint .{ .checkpoint = .{ .database = if (p.token.tag == .word or p.token.tag == .quoted) try p.identifier() else null } };
        } else if (p.at("vacuum") or p.at("analyze")) vacuum: {
            if (try p.accept("vacuum")) _ = try p.accept("analyze") else try p.expect("analyze");
            const of = if (p.token.tag == .word or p.token.tag == .quoted) try p.tableName() else null;
            if (of != null and p.at("(")) _ = try p.columnNames();
            break :vacuum .{ .checkpoint = .{ .table = of } };
        } else if (try p.accept("call")) call: {
            const before = p.*;
            _ = try p.tableName();
            if (!p.at("(")) return p.unexpected("the values of the function, in parentheses");
            p.* = before;
            break :call .{ .select = try p.all((try p.fromPrimary()).*) };
        } else if (try p.accept("begin") or try p.accept("start")) begin: {
            _ = try p.accept("transaction");
            break :begin .begin;
        } else if (try p.accept("commit") or try p.accept("end")) commit: {
            _ = try p.accept("transaction");
            break :commit .commit;
        } else if (try p.accept("rollback") or try p.accept("abort")) rollback: {
            _ = try p.accept("transaction");
            break :rollback .rollback;
        } else if (try p.accept("alter"))
            try p.alter()
        else if (try p.accept("merge"))
            try p.merge()
        else if (try p.accept("comment"))
            try p.comment()
        else if (try p.accept("prepare"))
            try p.prepare()
        else if (try p.accept("execute"))
            try p.runPrepared()
        else if (try p.accept("deallocate")) deallocate: {
            _ = try p.accept("prepare");
            break :deallocate .{ .forget = .{ .kind = .prepared, .name = try p.identifier(), .if_exists = false } };
        } else if (try p.accept("pragma"))
            .{ .select = try p.pragma() }
        else if (p.startsSelect() or p.at("("))
            .{ .select = try p.select() }
        else
            return p.unexpected("a statement");
    }

    fn create(p: *Parser) Error!Statement {
        var exists: IfExists = .fail;
        if (try p.accept("or")) {
            try p.expect("replace");
            exists = .replace;
        }
        const unique = try p.accept("unique");
        if (unique and !p.at("index")) return p.unexpected("INDEX");
        if (try p.accept("index")) return p.createIndex(unique, exists);
        const temporary = try p.accept("temp") or try p.accept("temporary");
        const kind: ?define.Kind = if (try p.accept("table")) null else if (try p.accept("view")) .view else if (try p.accept("macro") or try p.accept("function")) .macro else if (try p.accept("sequence")) .sequence else if (try p.accept("schema")) .schema else if (try p.accept("type")) .type else return p.unexpected("TABLE, VIEW, MACRO, SEQUENCE, SCHEMA or TYPE");
        if (try p.accept("if")) {
            try p.expect("not");
            try p.expect("exists");
            if (exists == .replace) return p.diag.fail("OR REPLACE and IF NOT EXISTS exclude each other", .{});
            exists = .keep;
        }
        const k = kind orelse return p.createTable(exists, temporary);
        var what = try p.definition(k);
        what.temporary = temporary;
        if (temporary) what.name = withoutTemp(what.name);
        return .{ .define = .{ .what = what, .exists = exists } };
    }

    /// CREATE [UNIQUE] INDEX, after these words.
    fn createIndex(p: *Parser, unique: bool, exists: IfExists) Error!Statement {
        if (exists == .replace) return p.diag.fail("OR REPLACE is not supported for an index", .{});
        const if_missing = try p.accept("if");
        if (if_missing) {
            try p.expect("not");
            try p.expect("exists");
        }
        if (p.at("on")) return p.unexpected("the name of the index");
        const name = try p.tableName();
        try p.expect("on");
        const of = try p.tableName();
        if (try p.accept("using")) _ = try p.identifier();
        try p.expect("(");
        var parts: std.ArrayList([]const u8) = .empty;
        var plain = true;
        while (true) {
            const start = p.here();
            const e = try p.expr();
            const own = p.textSince(start);
            // The name itself, without quotes, if it is a column.
            const is_column = e.* == .column and e.column.table == null;
            plain = plain and is_column;
            try parts.append(p.arena, if (is_column) e.column.name else own);
            if (!try p.accept("asc")) _ = try p.accept("desc");
            if (!try p.accept(",")) break;
        }
        try p.expect(")");
        if (unique and !plain) return p.diag.fail("a UNIQUE index of an expression is not supported yet", .{});
        return .{ .create_index = .{ .name = name, .table = of, .parts = parts.items, .plain = plain, .unique = unique, .if_missing = if_missing } };
    }

    /// COMMENT ON TABLE t IS 'text', after the first word.
    fn comment(p: *Parser) Error!Statement {
        try p.expect("on");
        const of_column = try p.accept("column");
        const of_view = !of_column and try p.accept("view");
        if (!of_column and !of_view) {
            if (!p.at("table")) return p.diag.failAt(p.token.text, "COMMENT ON is only supported for TABLE, VIEW and COLUMN", .{});
            try p.advance();
        }
        var name = try p.tableName();
        var column: ?[]const u8 = null;
        if (of_column) {
            const point = std.mem.lastIndexOfScalar(u8, name, '.') orelse return p.unexpected("the table and the column");
            column = name[point + 1 ..];
            name = name[0..point];
        }
        try p.expect("is");
        return .{ .comment = .{ .table = name, .view = of_view, .column = column, .text = if (try p.accept("null")) null else try p.string() } };
    }

    /// Where the current token starts.
    fn here(p: *const Parser) usize {
        return p.pos - p.token.text.len;
    }

    fn textSince(p: *const Parser, start: usize) []const u8 {
        return std.mem.trimEnd(u8, p.source[start..p.here()], " \t\r\n");
    }

    fn definition(p: *Parser, kind: define.Kind) Error!define.Definition {
        var result: define.Definition = .{ .kind = kind, .name = try p.tableName() };
        switch (kind) {
            .type => {
                try p.expect("as");
                // With all that other names stand for.
                result.text = try (try p.typeName()).name(p.arena);
            },
            .view => {
                result.names = try p.columnNames();
                try p.expect("as");
                const start = p.here();
                _ = try p.select();
                result.text = p.textSince(start);
            },
            .macro => {
                const first = try p.macroForm(&result.kind, true);
                result.names = first.names;
                result.defaults = first.defaults;
                result.text = first.text;
                var more: std.ArrayList(define.Definition.Form) = .empty;
                while (try p.accept(",")) {
                    const next_ = try p.macroForm(&result.kind, false);
                    try more.append(p.arena, next_);
                    if (next_.names.len == first.names.len) return p.diag.fail("two forms of the macro {s} have {d} parameters", .{ result.name, first.names.len });
                    for (more.items[0 .. more.items.len - 1]) |known| if (known.names.len == next_.names.len) return p.diag.fail("two forms of the macro {s} have {d} parameters", .{ result.name, next_.names.len });
                }
                result.more = more.items;
            },
            .sequence => {
                result.next = null;
                var first: ?i64 = null;
                var least: ?i64 = null;
                while (true) {
                    if (try p.accept("start")) {
                        _ = try p.accept("with");
                        first = try p.wholeNumber();
                    } else if (try p.accept("increment")) {
                        _ = try p.accept("by");
                        result.step = try p.wholeNumber();
                        if (result.step == 0) return p.diag.fail("the increment must not be 0", .{});
                        if (result.step < 0) result.end = std.math.minInt(i64);
                    } else if (try p.accept("maxvalue")) {
                        const v = try p.wholeNumber();
                        if (result.step > 0) result.end = v else least = v;
                    } else if (try p.accept("minvalue")) {
                        const v = try p.wholeNumber();
                        if (result.step < 0) result.end = v else least = v;
                    } else if (try p.accept("cycle")) {
                        result.cycle = true;
                    } else if (try p.accept("no")) {
                        if (!try p.accept("minvalue")) if (!try p.accept("maxvalue")) try p.expect("cycle");
                    } else break;
                }
                const start_at: i64 = first orelse least orelse if (result.step > 0) @as(i64, 1) else -1;
                const low = least orelse start_at;
                const wrong = if (result.step > 0) start_at < low or start_at > result.end else start_at > low or start_at < result.end;
                if (wrong) return p.diag.fail("the start {d} lies outside of the limits of the sequence", .{start_at});
                if (result.step < 0 and least == null and start_at > -1) return p.diag.fail("a sequence that counts down needs MAXVALUE for a start above -1", .{});
                result.next = start_at;
                result.start = start_at;
                result.low = least orelse if (result.step > 0) @min(1, start_at) else @max(-1, start_at);
            },
            .schema => {},
            else => unreachable,
        }
        return result;
    }

    /// (parameters) AS text, or AS TABLE query
    fn macroForm(p: *Parser, kind: *define.Kind, first: bool) Error!define.Definition.Form {
        var names: std.ArrayList([]const u8) = .empty;
        var defaults: std.ArrayList([]const u8) = .empty;
        try p.expect("(");
        while (!p.at(")")) {
            const name = try p.identifier();
            for (names.items) |n| if (std.ascii.eqlIgnoreCase(n, name)) return p.diag.fail("the parameter {s} is there twice", .{name});
            try names.append(p.arena, name);
            const from = if (try p.assigns()) p.here() else null;
            if (from != null) _ = try p.expr();
            try defaults.append(p.arena, if (from) |x| p.textSince(x) else "");
            if (!try p.accept(",")) break;
        }
        try p.expect(")");
        try p.expect("as");
        if (first) {
            if (try p.accept("table")) kind.* = .table_macro;
        } else if (kind.* == .table_macro) try p.expect("table") else if (p.at("table")) return p.unexpected("an expression, as in the first form");
        const start = p.here();
        // Whatever the parameters stand for, the text has to be right.
        const params = try p.arena.alloc(Param, names.items.len);
        for (params, names.items) |*to, name| to.* = .{ .name = name, .expr = try p.new(.{ .number = .{ .value = 1, .scale = 0 } }) };
        const before = p.params;
        p.params = params;
        defer p.params = before;
        if (kind.* == .macro) _ = try p.expr() else _ = try p.select();
        return .{ .names = names.items, .defaults = defaults.items, .text = p.textSince(start) };
    }

    fn assigns(p: *Parser) Error!bool {
        if (!p.at(":") or !p.follows('=')) return try p.accept("=>");
        try p.advance();
        try p.advance();
        return true;
    }

    fn wholeNumber(p: *Parser) Error!i64 {
        const at_ = p.token.text;
        return wholeOf(try p.sum()) orelse p.diag.failAt(at_, "a whole number is needed", .{});
    }

    fn withoutTemp(name: []const u8) []const u8 {
        return if (std.ascii.eqlIgnoreCase(define.schemaOf(name), "temp")) name["temp.".len..] else name;
    }

    fn createTable(p: *Parser, exists: IfExists, temporary: bool) Error!Statement {
        const given = try p.tableName();
        const name = if (temporary) withoutTemp(given) else given;
        if (try p.accept("as")) return p.createAs(name, exists, temporary, &.{});
        // Names without types come before AS.
        const before = p.*;
        if (try p.accept("(")) {
            if (p.token.tag == .word or p.token.tag == .quoted) {
                try p.advance();
                if (p.at(",") or p.at(")")) {
                    p.* = before;
                    const columns = try p.columnNames();
                    try p.expect("as");
                    return p.createAs(name, exists, temporary, columns);
                }
            }
            p.* = before;
        }
        try p.expect("(");
        var columns: std.ArrayList(ColumnDef) = .empty;
        var defaults: std.ArrayList(table.Rules.Default) = .empty;
        var checks: std.ArrayList([]const u8) = .empty;
        var keys: std.ArrayList(table.Rules.Key) = .empty;
        var foreign: std.ArrayList(table.Rules.Foreign) = .empty;
        var generated: std.ArrayList(table.Rules.Default) = .empty;
        while (true) {
            const named = try p.accept("constraint");
            if (named) _ = try p.identifier();
            if (named or p.at("check") or p.at("primary") or p.at("unique") or p.at("foreign")) {
                if (try p.accept("check")) {
                    try checks.append(p.arena, try p.conditionText());
                } else if (try p.accept("primary")) {
                    try p.expect("key");
                    try keys.append(p.arena, .{ .columns = try p.columnNames(), .primary = true });
                } else if (try p.accept("unique")) {
                    try keys.append(p.arena, .{ .columns = try p.columnNames(), .primary = false });
                } else {
                    try p.expect("foreign");
                    try p.expect("key");
                    const own = try p.columnNames();
                    try foreign.append(p.arena, try p.references(own));
                }
                if (keys.items.len > 0 and keys.items[keys.items.len - 1].columns.len == 0) return p.unexpected("the columns of the key");
            } else {
                var column: ColumnDef = .{ .name = try p.identifier(), .type = .{ .kind = .bigint, .bits = 0 } };
                if (!p.at("generated") and !p.at("as")) column.type = try p.typeFor(name);
                while (true) {
                    if (try p.accept("not")) {
                        try p.expect("null");
                        column.not_null = true;
                    } else if (try p.accept("null")) {} else if (try p.accept("default")) {
                        try defaults.append(p.arena, .{ .column = column.name, .text = try p.defaultText() });
                    } else if (try p.accept("check")) {
                        try checks.append(p.arena, try p.conditionText());
                    } else if (try p.accept("primary")) {
                        try p.expect("key");
                        try keys.append(p.arena, .{ .columns = try p.arena.dupe([]const u8, &.{column.name}), .primary = true });
                    } else if (try p.accept("unique")) {
                        try keys.append(p.arena, .{ .columns = try p.arena.dupe([]const u8, &.{column.name}), .primary = false });
                    } else if (p.at("references")) {
                        try foreign.append(p.arena, try p.references(try p.arena.dupe([]const u8, &.{column.name})));
                    } else if (p.at("generated") or p.at("as")) {
                        if (try p.accept("generated")) try p.expect("always");
                        try p.expect("as");
                        try generated.append(p.arena, .{ .column = column.name, .text = try p.conditionText() });
                        if (p.at("stored")) return p.diag.failAt(p.token.text, "STORED is not supported for a generated column, as in DuckDB. VIRTUAL is", .{});
                        _ = try p.accept("virtual");
                    } else if (p.at("collate")) {
                        return p.diag.failAt(p.token.text, "{s} is not supported yet", .{p.token.text});
                    } else break;
                }
                try columns.append(p.arena, column);
            }
            if (!try p.accept(",") or p.at(")")) break;
        }
        try p.expect(")");
        if (columns.items.len == 0) return p.diag.fail("a table needs a column", .{});
        var primaries: usize = 0;
        for (keys.items) |k| {
            primaries += @intFromBool(k.primary);
            for (k.columns) |c| {
                for (columns.items) |*own| {
                    if (!std.ascii.eqlIgnoreCase(own.name, c)) continue;
                    own.not_null = own.not_null or k.primary;
                    break;
                } else return p.diag.failAt(c, "there is no column {s} for the key", .{c});
            }
        }
        if (primaries > 1) return p.diag.fail("a table has only one PRIMARY KEY", .{});
        return .{ .create_table = .{ .name = name, .columns = columns.items, .exists = exists, .temporary = temporary, .rules = .{ .defaults = defaults.items, .checks = checks.items, .keys = keys.items, .foreign = foreign.items, .generated = generated.items } } };
    }

    /// REFERENCES t (columns). Without columns, the primary key is meant.
    fn references(p: *Parser, own: []const []const u8) Error!table.Rules.Foreign {
        try p.expect("references");
        const of = try p.tableName();
        const keys = try p.columnNames();
        if (own.len == 0) return p.diag.fail("FOREIGN KEY needs columns", .{});
        if (keys.len > 0 and keys.len != own.len) return p.diag.fail("the two sides of a foreign key have different numbers of columns", .{});
        while (try p.accept("on")) {
            if (!try p.accept("delete")) try p.expect("update");
            if (try p.accept("restrict")) continue;
            if (!p.at("no")) return p.diag.failAt(p.token.text, "foreign keys cannot use CASCADE, SET NULL or SET DEFAULT, as in DuckDB", .{});
            try p.advance();
            try p.expect("action");
        }
        return .{ .columns = own, .table = of, .keys = keys };
    }

    /// The text of an expression in parentheses.
    fn conditionText(p: *Parser) Error![]const u8 {
        try p.expect("(");
        const start = p.here();
        _ = try p.expr();
        const text = p.textSince(start);
        try p.expect(")");
        return text;
    }

    fn defaultText(p: *Parser) Error![]const u8 {
        const start = p.here();
        _ = try p.sum();
        return p.textSince(start);
    }

    fn createAs(p: *Parser, name: []const u8, exists: IfExists, temporary: bool, columns: []const []const u8) Error!Statement {
        var query: *const Select = try p.select();
        if (try p.accept("with")) {
            const no = try p.accept("no");
            try p.expect("data");
            if (no) {
                const none = try p.all(.{ .query = .{ .select = query, .alias = "", .columns = &.{} } });
                none.limit = 0;
                query = none;
            }
        }
        return .{ .create_table_as = .{ .name = name, .select = query, .exists = exists, .columns = columns, .temporary = temporary } };
    }

    fn drop(p: *Parser) Error!Statement {
        if (try p.accept("index")) {
            const may_miss = try p.accept("if");
            if (may_miss) try p.expect("exists");
            return .{ .drop_index = .{ .name = try p.tableName(), .if_exists = may_miss } };
        }
        const kinds = .{ .{ "view", .view }, .{ "macro", .macro }, .{ "function", .macro }, .{ "sequence", .sequence }, .{ "schema", .schema }, .{ "type", .type } };
        const kind: ?define.Kind = inline for (kinds) |k| {
            if (try p.accept(k[0])) break k[1];
        } else table: {
            try p.expect("table");
            break :table null;
        };
        const table_macro = kind == .macro and try p.accept("table");
        const if_exists = try p.accept("if");
        if (if_exists) try p.expect("exists");
        const name = try p.tableName();
        const cascade = try p.accept("cascade");
        if (!cascade) _ = try p.accept("restrict");
        if (kind) |k| return .{ .forget = .{ .kind = if (table_macro) .table_macro else k, .name = name, .if_exists = if_exists, .cascade = cascade } };
        return .{ .drop_table = .{ .name = name, .if_exists = if_exists } };
    }

    fn alter(p: *Parser) Error!Statement {
        try p.expect("table");
        const if_exists = try p.accept("if");
        if (if_exists) try p.expect("exists");
        const name = try p.tableName();
        const what: Alteration = if (try p.accept("add")) add: {
            if (try p.accept("constraint")) _ = try p.identifier();
            if (try p.accept("primary")) {
                try p.expect("key");
                const key = try p.columnNames();
                if (key.len == 0) return p.unexpected("the columns of the key");
                break :add .{ .primary_key = key };
            }
            for ([_][]const u8{ "unique", "check", "foreign" }) |word| if (p.at(word)) return p.diag.failAt(p.token.text, "ALTER TABLE can only add columns and a PRIMARY KEY", .{});
            _ = try p.accept("column");
            const if_missing = try p.accept("if");
            if (if_missing) {
                try p.expect("not");
                try p.expect("exists");
            }
            var column: ColumnDef = .{ .name = try p.identifier(), .type = try p.typeFor(name) };
            const default = if (try p.accept("default")) try p.defaultText() else null;
            if (try p.accept("not")) {
                try p.expect("null");
                column.not_null = true;
            }
            break :add .{ .add = .{ .column = column, .default = default, .if_missing = if_missing } };
        } else if (try p.accept("drop")) dropped: {
            _ = try p.accept("column");
            const missing_ok = try p.accept("if");
            if (missing_ok) try p.expect("exists");
            break :dropped .{ .drop = .{ .column = try p.identifier(), .if_exists = missing_ok } };
        } else if (try p.accept("rename")) rename: {
            if (try p.accept("to")) break :rename .{ .rename = try p.identifier() };
            _ = try p.accept("column");
            const from = try p.identifier();
            try p.expect("to");
            break :rename .{ .rename_column = .{ .from = from, .to = try p.identifier() } };
        } else changed: {
            try p.expect("alter");
            _ = try p.accept("column");
            const column = try p.identifier();
            if (try p.accept("drop")) {
                if (try p.accept("default")) break :changed .{ .default = .{ .column = column, .text = null } };
                try p.expect("not");
                try p.expect("null");
                break :changed .{ .not_null = .{ .column = column, .value = false } };
            }
            if (try p.accept("set")) {
                if (try p.accept("default")) break :changed .{ .default = .{ .column = column, .text = try p.defaultText() } };
                if (try p.accept("not")) {
                    try p.expect("null");
                    break :changed .{ .not_null = .{ .column = column, .value = true } };
                }
                try p.expect("data");
            }
            try p.expect("type");
            const to = try p.typeFor(name);
            break :changed .{ .type = .{ .column = column, .type = to, .value = if (try p.accept("using")) try p.expr() else null } };
        };
        return .{ .alter = .{ .name = name, .if_exists = if_exists, .what = what } };
    }

    /// RETURNING, which is not there most of the time.
    fn returning(p: *Parser) Error![]const SelectItem {
        var items: std.ArrayList(SelectItem) = .empty;
        if (try p.accept("returning")) while (true) {
            try items.append(p.arena, try p.selectItem());
            if (!try p.accept(",")) break;
        };
        return items.items;
    }

    fn delete(p: *Parser) Error!Statement {
        try p.expect("from");
        const name = try p.tableName();
        const as = if (p.at("using") or p.at("returning")) null else try p.alias();
        var from: std.ArrayList(*const From) = .empty;
        if (try p.accept("using")) try p.plainFrom(&from);
        const where = if (try p.accept("where")) try p.expr() else null;
        return .{ .change = .{ .name = name, .alias = as, .from = from.items, .where = where, .returning = try p.returning() } };
    }

    /// Tables without LATERAL and SEMI JOIN, which only a SELECT has a place for.
    fn plainFrom(p: *Parser, from: *std.ArrayList(*const From)) Error!void {
        const before = .{ p.conditions.items.len, p.laterals.items.len };
        try p.fromList(from);
        if (p.conditions.items.len > before[0] or p.laterals.items.len > before[1]) return p.diag.fail("LATERAL, SEMI JOIN and ANTI JOIN are not supported here", .{});
    }

    const Setting = struct { columns: []const []const u8, values: []const *const Expr };

    fn settings(p: *Parser) Error!Setting {
        var columns: std.ArrayList([]const u8) = .empty;
        var values: std.ArrayList(*const Expr) = .empty;
        while (true) {
            if (p.at("(")) {
                // (a, b) = (1, 2)
                const names = try p.columnNames();
                try p.expect("=");
                _ = try p.accept("row");
                if (!p.at("(")) return p.unexpected("a value for each column, in parentheses");
                try p.advance();
                if (p.startsSelect()) return p.diag.fail("a subquery with several columns is not supported here, as in DuckDB", .{});
                for (names, 0..) |name, i| {
                    if (i > 0) try p.expect(",");
                    try columns.append(p.arena, name);
                    try values.append(p.arena, try p.expr());
                }
                try p.expect(")");
                if (!try p.accept(",")) break;
                continue;
            }
            try columns.append(p.arena, try p.identifier());
            try p.expect("=");
            try values.append(p.arena, try p.expr());
            if (!try p.accept(",")) break;
        }
        return .{ .columns = columns.items, .values = values.items };
    }

    fn update(p: *Parser) Error!Statement {
        const name = try p.tableName();
        const as = if (p.at("set")) null else try p.alias();
        try p.expect("set");
        const given = try p.settings();
        var from: std.ArrayList(*const From) = .empty;
        if (try p.accept("from")) try p.plainFrom(&from);
        const where = if (try p.accept("where")) try p.expr() else null;
        return .{ .change = .{ .name = name, .alias = as, .from = from.items, .columns = given.columns, .values = given.values, .where = where, .returning = try p.returning() } };
    }

    fn insert(p: *Parser) Error!Statement {
        var result: Insert = .{ .name = "", .select = null };
        if (try p.accept("or")) {
            const replace = try p.accept("replace");
            if (!replace) try p.expect("ignore");
            result.conflict = .{ .action = if (replace) .replace else .nothing };
        }
        try p.expect("into");
        result.name = try p.tableName();
        if (try p.accept("by")) {
            result.by_name = !try p.accept("position");
            if (result.by_name) try p.expect("name");
        } else result.columns = try p.columnNames();
        if (try p.accept("default")) {
            try p.expect("values");
        } else {
            p.defaults = p.at("values");
            defer p.defaults = false;
            result.select = try p.select();
        }
        if (try p.accept("on")) {
            try p.expect("conflict");
            if (result.conflict != null) return p.diag.fail("OR and ON CONFLICT exclude each other", .{});
            const key = try p.columnNames();
            try p.expect("do");
            if (try p.accept("nothing")) {
                result.conflict = .{ .key = key, .action = .nothing };
            } else {
                try p.expect("update");
                try p.expect("set");
                const given = try p.settings();
                result.conflict = .{ .key = key, .action = .update, .columns = given.columns, .values = given.values, .where = if (try p.accept("where")) try p.expr() else null };
            }
        }
        result.returning = try p.returning();
        return .{ .insert = result };
    }

    fn merge(p: *Parser) Error!Statement {
        try p.expect("into");
        const name = try p.tableName();
        var result: Merge = .{ .name = name, .alias = if (p.at("using")) name else try p.alias() orelse name, .source = undefined, .on = undefined, .clauses = &.{} };
        try p.expect("using");
        var from: std.ArrayList(*const From) = .empty;
        const before = .{ p.conditions.items.len, p.laterals.items.len };
        try from.append(p.arena, try p.fromItem());
        if (p.conditions.items.len > before[0] or p.laterals.items.len > before[1]) return p.diag.fail("SEMI JOIN and ANTI JOIN are not supported here", .{});
        result.source = from.items[0];
        result.on = null;
        if (try p.accept("using")) {
            result.using = try p.columnNames();
            if (result.using.len == 0) return p.unexpected("the columns that are equal");
        } else {
            try p.expect("on");
            result.on = try p.expr();
        }
        var clauses: std.ArrayList(Merge.Clause) = .empty;
        while (try p.accept("when")) {
            const matched = !try p.accept("not");
            try p.expect("matched");
            const by_source = !matched and try p.accept("by") and !try p.accept("target");
            if (by_source) try p.expect("source");
            const only = if (try p.accept("and")) try p.expr() else null;
            try p.expect("then");
            var clause: Merge.Clause = .{ .side = if (matched) .both else if (by_source) .target else .source, .condition = only, .action = .nothing };
            if (try p.accept("do")) {
                try p.expect("nothing");
            } else if (matched or by_source) {
                if (try p.accept("delete")) clause.action = .delete else {
                    try p.expect("update");
                    clause.action = .update;
                    const set_ = try p.accept("set");
                    if (set_ and !p.at("*")) {
                        const given = try p.settings();
                        clause.columns = given.columns;
                        clause.values = given.values;
                    } else {
                        if (by_source) return p.unexpected("SET");
                        if (set_) try p.advance();
                        clause.all = true;
                        clause.by_name = try p.byName();
                    }
                }
            } else {
                try p.expect("insert");
                clause.action = .insert;
                const star = try p.accept("*");
                if (star or p.at("by") or p.at("when") or p.at("returning") or p.at(";") or p.token.tag == .end) {
                    clause.all = true;
                    clause.by_name = try p.byName();
                } else {
                    clause.columns = try p.columnNames();
                    try p.expect("values");
                    try p.expect("(");
                    var values: std.ArrayList(*const Expr) = .empty;
                    while (true) {
                        try values.append(p.arena, try p.expr());
                        if (!try p.accept(",")) break;
                    }
                    try p.expect(")");
                    clause.values = values.items;
                }
            }
            try clauses.append(p.arena, clause);
        }
        if (clauses.items.len == 0) return p.unexpected("WHEN");
        result.returning = try p.returning();
        result.clauses = clauses.items;
        return .{ .merge = result };
    }

    /// BY NAME, or BY POSITION, which is also what nothing means.
    fn byName(p: *Parser) Error!bool {
        if (!try p.accept("by") or try p.accept("position")) return false;
        try p.expect("name");
        return true;
    }

    fn prepare(p: *Parser) Error!Statement {
        const name = try p.identifier();
        try p.expect("as");
        if (p.at("prepare") or p.at("execute")) return p.unexpected("a statement");
        const start = p.here();
        p.preparing = true;
        defer p.preparing = false;
        p.marks = 0;
        _ = try p.statement();
        return .{ .define = .{ .what = .{ .kind = .prepared, .name = name, .text = p.textSince(start) }, .exists = .replace } };
    }

    /// The prepared statement, with the values in it.
    fn runPrepared(p: *Parser) Error!Statement {
        const name = try p.identifier();
        const found = if (p.definitions) |d| d.find(.prepared, name) else null;
        const what = found orelse return p.diag.failAt(name, "there is no prepared statement {s}", .{name});
        var params: std.ArrayList(Param) = .empty;
        if (try p.accept("(")) {
            while (!p.at(")")) {
                var param: Param = .{ .name = try std.fmt.allocPrint(p.arena, "{d}", .{params.items.len + 1}), .expr = undefined };
                if (p.token.tag == .word) {
                    const before = p.*;
                    try p.advance();
                    const named = p.token.tag == .symbol and try p.assigns();
                    if (named) param.name = before.token.text else p.* = before;
                }
                param.expr = try p.expr();
                try params.append(p.arena, param);
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
        }
        var inner = try p.within(what.text, params.items);
        return inner.statement();
    }

    /// A parser for text that was written somewhere else.
    fn within(p: *Parser, text: []const u8, params: []const Param) Error!Parser {
        try p.grow(10);
        var result: Parser = .{
            .arena = p.arena,
            .source = text,
            .diag = p.diag,
            .definitions = p.definitions,
            .params = params,
            .depth = p.depth,
            .operators = p.operators,
            .invented = p.invented,
        };
        try result.advance();
        return result;
    }

    /// Ends what `within` has begun.
    fn after(p: *Parser, inner: *const Parser) Error!void {
        if (inner.token.tag != .end) return p.diag.fail("a view or macro has something after its end", .{});
        p.operators = inner.operators;
        p.invented = inner.invented;
    }

    /// Views and macros that use each other can double in size with each step.
    fn grow(p: *Parser, by: usize) Error!void {
        p.operators += by;
        if (p.operators > max_operators) return p.diag.fail("the query has too many operators", .{});
    }

    /// What a parameter stands for. It is there again each time.
    fn paramNamed(p: *Parser, name: []const u8) Error!?*const Expr {
        for (p.params) |x| if (std.ascii.eqlIgnoreCase(x.name, name)) {
            var size: usize = 0;
            measure(*const Expr, x.expr, &size);
            try p.grow(size);
            return x.expr;
        };
        return null;
    }

    fn measure(comptime T: type, v: T, size: *usize) void {
        if (size.* > max_operators) return;
        if (T == *const Expr) size.* += 1;
        switch (@typeInfo(T)) {
            .pointer => |x| if (x.child == u8) {} else if (x.size == .one) measure(x.child, v.*, size) else for (v) |item| measure(x.child, item, size),
            .optional => |o| if (v) |x| measure(o.child, x, size),
            .@"struct" => |x| inline for (x.fields) |f| measure(f.type, @field(v, f.name), size),
            .@"union" => switch (v) {
                inline else => |x| measure(@TypeOf(x), x, size),
            },
            else => {},
        }
    }

    /// ? or $1 or $name, after the first character.
    fn mark(p: *Parser) Error!*const Expr {
        const start = p.token.text;
        var name: []const u8 = undefined;
        if (try p.accept("?")) {
            p.marks += 1;
            name = try std.fmt.allocPrint(p.arena, "{d}", .{p.marks});
        } else {
            try p.expect("$");
            if (p.token.tag != .number and p.token.tag != .word) return p.unexpected("the number or name of a value");
            name = p.token.text;
            try p.advance();
        }
        if (p.preparing) return p.new(.{ .number = .{ .value = 1, .scale = 0 } });
        return try p.paramNamed(name) orelse p.diag.failAt(start, "there is no value for the parameter {s}", .{name});
    }

    /// The arguments of a macro, and the text of the form that takes them.
    fn arguments(p: *Parser, what: *const define.Definition) Error!struct { text: []const u8, params: []const Param } {
        const Given = struct { name: ?[]const u8, at: []const u8, expr: *const Expr };
        var given: std.ArrayList(Given) = .empty;
        try p.expect("(");
        while (!p.at(")")) {
            const at_ = p.token.text;
            var name: ?[]const u8 = null;
            if (p.token.tag == .word) {
                const before = p.*;
                try p.advance();
                if (p.token.tag == .symbol and try p.assigns()) name = before.token.text else p.* = before;
            }
            try given.append(p.arena, .{ .name = name, .at = at_, .expr = try p.expr() });
            if (!try p.accept(",")) break;
        }
        try p.expect(")");

        const Form = define.Definition.Form;
        const takes = struct {
            fn takes(x: Form, list: []const Given) bool {
                if (list.len > x.names.len) return false;
                for (x.names, x.defaults, 0..) |n, default, i| {
                    const there = (i < list.len and list[i].name == null) or for (list) |g| {
                        if (g.name) |own| if (std.ascii.eqlIgnoreCase(own, n)) break true;
                    } else false;
                    if (!there and default.len == 0) return false;
                }
                for (list) |g| if (g.name) |own| {
                    for (x.names) |n| {
                        if (std.ascii.eqlIgnoreCase(own, n)) break;
                    } else return false;
                };
                return true;
            }
        }.takes;
        var chosen: Form = .{ .names = what.names, .defaults = what.defaults, .text = what.text };
        if (what.more.len > 0) {
            var found = @intFromBool(takes(chosen, given.items)) + @as(usize, 0);
            for (what.more) |x| if (takes(x, given.items)) {
                chosen = x;
                found += 1;
            };
            if (found == 0) return p.diag.fail("no form of the macro {s} takes these values", .{what.name});
            if (found > 1) return p.diag.fail("several forms of the macro {s} take these values", .{what.name});
        }

        const params = try p.arena.alloc(Param, chosen.names.len);
        const is_given = try p.arena.alloc(bool, chosen.names.len);
        @memset(is_given, false);
        for (params, chosen.names) |*to, name| to.* = .{ .name = name, .expr = undefined };
        for (given.items, 0..) |g, n| {
            const at_ = if (g.name) |own| for (chosen.names, 0..) |name, i| {
                if (std.ascii.eqlIgnoreCase(name, own)) break i;
            } else return p.diag.failAt(g.at, "the macro {s} has no parameter {s}", .{ what.name, own }) else n;
            if (at_ >= params.len or is_given[at_]) return p.diag.failAt(g.at, "the macro {s} takes {d} values", .{ what.name, params.len });
            is_given[at_] = true;
            params[at_].expr = g.expr;
        }
        for (params, is_given, chosen.defaults) |*to, there, text| {
            if (there) continue;
            if (text.len == 0) return p.diag.fail("the macro {s} needs a value for {s}", .{ what.name, to.name });
            var inner = try p.within(text, &.{});
            to.expr = try inner.expr();
            try p.after(&inner);
        }
        return .{ .text = chosen.text, .params = params };
    }

    fn viewNamed(p: *Parser, name: []const u8, as: []const u8, columns: []const []const u8) Error!?*const From {
        const d = p.definitions orelse return null;
        for (p.known.items) |n| if (std.ascii.eqlIgnoreCase(n, name)) return null;
        const what = d.find(.view, name) orelse return null;
        var inner = try p.within(what.text, &.{});
        // Its names mean what they mean where the view is.
        inner.definitions = try p.seenFrom(what.store, what.name);
        const query = try inner.select();
        try p.after(&inner);
        const item = try p.arena.create(From);
        item.* = .{ .query = .{ .select = query, .alias = as, .columns = if (columns.len > 0) columns else what.names } };
        return item;
    }

    /// A table or a view.
    fn named_(p: *Parser, name: []const u8) Error!From {
        if (try p.viewNamed(name, name, &.{})) |view| return view.*;
        return .{ .table = .{ .name = try p.placed(name), .alias = name, .columns = &.{} } };
    }

    /// The table that a name means. In a view, the current database does not matter.
    fn placed(p: *Parser, name: []const u8) Error![]const u8 {
        const d = p.definitions orelse return name;
        if (d.home == null) return name;
        for (p.known.items) |n| if (std.ascii.eqlIgnoreCase(n, name)) return name;
        return try d.tableNamed(p.arena, name) orelse name;
    }

    /// The name of a macro with its schema or database, up to the parenthesis. Null, and nothing is
    /// read, if it is something else.
    fn macroNamed(p: *Parser, first: []const u8) Error!?*const define.Definition {
        const d = p.definitions orelse return null;
        if (!p.at(".")) return null;
        const before = p.*;
        const full = p.restOfName(first) catch |e| return if (e == error.OutOfMemory) e else none: {
            p.* = before;
            break :none null;
        };
        if (p.at("(")) if (d.find(.macro, full)) |what| return what;
        p.* = before;
        return null;
    }

    /// What the database says about itself, with the types that the columns have.
    fn systemTable(p: *Parser, what: System, as: []const u8) Error!*const From {
        const columns = system.columnsOf(what.what);
        const items = try p.arena.alloc(SelectItem, columns.len);
        for (items, columns) |*item, c| {
            const e = try p.new(.{ .column = .{ .name = c.name } });
            const to: ?table.Type = switch (c.kind) {
                .text => null,
                .int => .{ .kind = .bigint, .bits = 32 },
                .whole => .{ .kind = .bigint },
                .truth => .{ .kind = .boolean },
                .texts => try p.typeOf(.list, &.{}, &.{.{ .kind = .varchar }}),
            };
            item.* = .{ .expr = .{ .expr = if (to) |t| try p.new(.{ .cast = .{ .value = e, .type = t } }) else e, .name = c.name, .named = true } };
        }
        const query = try p.all(.{ .system = what });
        if (items.len > 0) query.items = items;
        const item = try p.arena.create(From);
        item.* = .{ .query = .{ .select = query, .alias = as, .columns = &.{} } };
        return item;
    }

    fn pragma(p: *Parser) Error!*const Select {
        const name = try p.identifier();
        if (std.ascii.eqlIgnoreCase(name, "show_tables")) {
            const query = try p.all((try p.systemTable(.{ .what = .duckdb_tables }, "")).*);
            query.items = try p.arena.dupe(SelectItem, &.{.{ .expr = .{ .expr = try p.new(.{ .column = .{ .name = "table_name" } }), .name = "name", .named = true } }});
            return query;
        }
        if (!std.ascii.eqlIgnoreCase(name, "table_info")) return p.diag.failAt(name, "PRAGMA {s} is not supported yet", .{name});
        try p.expect("(");
        const of = if (p.token.tag == .string) try p.string() else try p.tableName();
        try p.expect(")");
        return p.all((try p.systemTable(.{ .what = .table_info, .name = of }, "")).*);
    }

    fn set(p: *Parser) Error!Statement {
        if (try p.accept("variable")) {
            const name = try p.identifier();
            if (!try p.accept("=")) try p.expect("to");
            return .{ .set_variable = .{ .name = name, .value = try p.expr() } };
        }
        if (try p.accept("schema") or try p.accept("search_path")) {
            if (!try p.accept("=")) try p.expect("to");
            const names = if (p.token.tag == .string) try p.string() else try p.tableName();
            // The first one is for new things, and main always comes last.
            return .{ .use = std.mem.trim(u8, names[0 .. std.mem.indexOfScalar(u8, names, ',') orelse names.len], " \"") };
        }
        const words = try p.accept("time");
        if (words) try p.expect("zone");
        if (words or try p.accept("timezone")) {
            if (!words) if (!try p.accept("=")) try p.expect("to");
            return .{ .set_zone = try p.string() };
        }
        if (try p.accept("memory_limit") or try p.accept("max_memory")) {
            if (!try p.accept("=")) try p.expect("to");
            return .{ .set_memory = if (p.token.tag == .number) try p.arena.dupe(u8, try std.fmt.allocPrint(p.arena, "{d}", .{try p.unsigned()})) else try p.string() };
        }
        if (!try p.accept("threads")) return p.unexpected("THREADS, MEMORY_LIMIT, TIMEZONE or SCHEMA, the only settings that are supported");
        if (!try p.accept("=")) try p.expect("to");
        const n = try p.unsigned();
        if (n == 0 or n > 1024) return p.diag.fail("the number of threads must be between 1 and 1024", .{});
        return .{ .set_threads = n };
    }

    fn typeName(p: *Parser) Error!table.Type {
        try p.nest();
        defer p.depth -= 1;
        var t = try p.oneType();
        while (try p.accept("[")) {
            const at_ = p.token.text;
            const size = if (p.token.tag == .number) try p.unsigned() else null;
            if (size) |n| if (n < 1 or n > table.max_array) return p.diag.failAt(at_, "an array has 1 to {d} elements", .{table.max_array});
            try p.expect("]");
            t = try p.typeOf(.list, &.{}, &.{t});
            if (size) |n| @constCast(t.parts.?).size = @intCast(n);
        }
        return t;
    }

    /// The type of a column of this table. Named types are first looked for where the table is.
    fn typeFor(p: *Parser, table_name: []const u8) Error!table.Type {
        const before = p.definitions;
        defer p.definitions = before;
        if (before) |d| if (try d.split(p.arena, table_name)) |place| {
            p.definitions = try p.seenFrom(place[0], place[1]);
        };
        return p.typeName();
    }

    /// The definitions as something in this database sees them.
    fn seenFrom(p: *Parser, store: @FieldType(define.Home, "store"), name: []const u8) Error!*const Definitions {
        const result = try p.arena.create(Definitions);
        result.* = p.definitions.?.within(.{ .store = store, .schema = define.schemaOf(name) });
        return result;
    }

    fn typeOf(p: *Parser, form: table.Form, names: []const []const u8, types: []const table.Type) Error!table.Type {
        const parts = try p.arena.create(table.Parts);
        parts.* = .{ .names = names, .types = try p.arena.dupe(table.Type, types) };
        return .{ .kind = .varchar, .form = form, .parts = parts };
    }

    /// Null if it is none of those that have others inside, or names.
    fn compoundType(p: *Parser) Error!?table.Type {
        if (try p.accept("enum")) {
            try p.expect("(");
            var names: std.ArrayList([]const u8) = .empty;
            while (true) {
                const at_ = p.token.text;
                const name = try p.string();
                for (names.items) |n| if (std.mem.eql(u8, n, name)) return p.diag.failAt(at_, "the value '{s}' is there twice", .{name});
                try names.append(p.arena, name);
                if (names.items.len > 1 << 16) return p.diag.fail("an ENUM has up to 65536 values", .{});
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
            return try p.typeOf(.member, names.items, &.{});
        }
        if (try p.accept("struct") or try p.accept("row")) {
            try p.expect("(");
            var names: std.ArrayList([]const u8) = .empty;
            var types: std.ArrayList(table.Type) = .empty;
            while (true) {
                const at_ = p.token.text;
                const name = try p.identifier();
                for (names.items) |n| if (std.ascii.eqlIgnoreCase(n, name)) return p.diag.failAt(at_, "the field {s} is there twice", .{name});
                try names.append(p.arena, name);
                try types.append(p.arena, try p.typeName());
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
            return try p.typeOf(.record, names.items, types.items);
        }
        if (p.at("union") and p.follows('(')) {
            try p.advance();
            try p.expect("(");
            var names: std.ArrayList([]const u8) = .empty;
            var types: std.ArrayList(table.Type) = .empty;
            while (true) {
                const at_ = p.token.text;
                const name = try p.identifier();
                for (names.items) |before| if (std.ascii.eqlIgnoreCase(before, name)) return p.diag.failAt(at_, "the member {s} is there twice", .{name});
                try names.append(p.arena, name);
                try types.append(p.arena, try p.typeName());
                if (!try p.accept(",")) break;
            }
            if (names.items.len > 256) return p.diag.fail("a UNION has up to 256 members", .{});
            try p.expect(")");
            return try p.typeOf(.choice, names.items, types.items);
        }
        if (try p.accept("map")) {
            try p.expect("(");
            const key = try p.typeName();
            try p.expect(",");
            const value = try p.typeName();
            try p.expect(")");
            return try p.typeOf(.map, &.{}, &.{try p.typeOf(.record, &.{ "key", "value" }, &.{ key, value })});
        }
        return null;
    }

    fn oneType(p: *Parser) Error!table.Type {
        const zoned: table.Type = .{ .kind = .timestamp, .form = .zoned };
        if (try p.accept("timestamptz")) return zoned;
        if (p.at("timestamp") or p.at("time")) {
            const clock = p.at("time");
            var ahead = p.*;
            try ahead.advance();
            if (ahead.at("with") or ahead.at("without")) {
                const with = ahead.at("with");
                try ahead.advance();
                if (ahead.at("time")) {
                    try p.advance();
                    try p.advance();
                    try p.advance();
                    try p.expect("zone");
                    if (with and clock) return .{ .kind = .varchar, .form = .clock };
                    return if (with) zoned else .{ .kind = if (clock) .time else .timestamp };
                }
            }
        }
        if (try p.compoundType()) |t| return t;
        const simple = .{
            .{ "bigint", .bigint, 64 },       .{ "int", .bigint, 32 },         .{ "integer", .bigint, 32 },
            .{ "smallint", .bigint, 16 },     .{ "tinyint", .bigint, 8 },      .{ "date", .date, 64 },
            .{ "timestamp", .timestamp, 64 }, .{ "datetime", .timestamp, 64 }, .{ "varchar", .varchar, 64 },
            .{ "text", .varchar, 64 },        .{ "boolean", .boolean, 64 },    .{ "double", .double, 64 },
            .{ "string", .varchar, 64 },      .{ "bool", .boolean, 64 },       .{ "int8", .bigint, 64 },
            .{ "int4", .bigint, 32 },         .{ "int2", .bigint, 16 },        .{ "long", .bigint, 64 },
            .{ "float8", .double, 64 },       .{ "float", .double, 32 },       .{ "real", .double, 32 },
            .{ "float4", .double, 32 },       .{ "time", .time, 64 },          .{ "utinyint", .bigint, 9 },
            .{ "usmallint", .bigint, 17 },    .{ "uinteger", .bigint, 33 },    .{ "uint8", .bigint, 9 },
            .{ "uint16", .bigint, 17 },       .{ "uint32", .bigint, 33 },      .{ "int1", .bigint, 8 },
            .{ "int16", .bigint, 16 },        .{ "int32", .bigint, 32 },       .{ "int64", .bigint, 64 },
            .{ "short", .bigint, 16 },        .{ "signed", .bigint, 32 },      .{ "bpchar", .varchar, 64 },
            .{ "char", .varchar, 64 },        .{ "nvarchar", .varchar, 64 },   .{ "integral", .bigint, 32 },
            .{ "logical", .boolean, 64 },     .{ "oid", .bigint, 64 },
        };
        inline for (simple) |t| if (try p.accept(t[0])) {
            if (t[1] == .varchar and try p.accept("(")) { // the length means nothing, as in DuckDB
                _ = try p.unsigned();
                try p.expect(")");
            }
            return .{ .kind = t[1], .bits = t[2] };
        };
        const boxed_ = .{
            .{ "hugeint", .wide, 39 }, .{ "int128", .wide, 39 },    .{ "blob", .blob, 18 }, .{ "bytea", .blob, 18 },
            .{ "binary", .blob, 18 },  .{ "varbinary", .blob, 18 }, .{ "uuid", .uuid, 18 }, .{ "interval", .interval, 18 },
            .{ "guid", .uuid, 18 },
        };
        inline for (boxed_) |t| if (try p.accept(t[0])) return .{ .kind = .varchar, .form = t[1], .precision = t[2] };
        const forms = .{ .{ "bignum", .big }, .{ "varint", .big }, .{ "bit", .bits }, .{ "bitstring", .bits }, .{ "json", .json }, .{ "timetz", .clock }, .{ "timestamp_ns", .nanos } };
        inline for (forms) |t| if (try p.accept(t[0])) return .{ .kind = .varchar, .form = t[1] };
        const own = .{
            .{ "ubigint", table.Type.unsigned },                   .{ "uint64", table.Type.unsigned },        .{ "uhugeint", table.Type.unsigned_huge },
            .{ "uint128", table.Type.unsigned_huge },              .{ "timestamp_s", table.Type.of_seconds }, .{ "timestamp_ms", table.Type.of_millis },
            .{ "timestamp_us", table.Type{ .kind = .timestamp } },
        };
        inline for (own) |t| if (try p.accept(t[0])) return t[1];
        if (p.token.tag == .word or p.token.tag == .quoted) if (p.definitions) |d| {
            const qualified_ = p.follows('.') and (p.token.tag == .quoted or !isReserved(p.token.text));
            const name = if (qualified_) try p.tableName() else if (p.token.tag == .word) p.token.text else p.token.text[1 .. p.token.text.len - 1];
            const found = d.find(.type, name);
            if (qualified_ and found == null) return p.diag.fail("there is no type {s}", .{name});
            if (found) |what| {
                if (!qualified_) try p.advance();
                var inner: Parser = .{ .arena = p.arena, .source = what.text, .diag = p.diag, .depth = p.depth };
                try inner.advance();
                return inner.typeName();
            }
        };
        if (!try p.accept("decimal") and !try p.accept("numeric") and !try p.accept("dec")) return p.unexpected("a type that is supported");
        if (!try p.accept("(")) return .{ .kind = .decimal, .scale = 3, .precision = 18 };
        const precision = try p.unsigned();
        const scale = if (try p.accept(",")) try p.unsigned() else 0;
        try p.expect(")");
        if (precision < 1 or precision > 38 or scale > precision)
            return p.diag.fail("DECIMAL({d},{d}) is not supported: the precision goes up to 38", .{ precision, scale });
        if (precision > 18) return .{ .kind = .varchar, .form = .wide, .scale = @intCast(scale), .precision = @intCast(precision) };
        return .{ .kind = .decimal, .scale = @intCast(scale), .precision = @intCast(precision) };
    }

    fn copy(p: *Parser) Error!Statement {
        var query: ?*const Select = null;
        var name: []const u8 = "";
        var columns: []const []const u8 = &.{};
        if (try p.accept("(")) {
            query = try p.select();
            try p.expect(")");
        } else {
            name = try p.tableName();
            columns = try p.columnNames();
        }
        const to = try p.accept("to");
        if (!to) {
            if (query != null) return p.unexpected("TO");
            try p.expect("from");
        }
        const path = try p.string();
        var how: Write = .{ .path = path, .format = Format.of(path) orelse .csv };
        var read: Read = .{};
        var only_csv: ?[]const u8 = null;
        if (try p.accept("(")) while (true) {
            const at_ = p.token.text;
            // NULL is one too, and a word that names cannot be.
            const option = if (p.at("null")) at_ else try p.identifier();
            if (option.ptr == at_.ptr and p.at("null")) try p.advance();
            const is = std.ascii.eqlIgnoreCase;
            const value: Option = if (p.at(",") or p.at(")")) .{ .truth = true } else try p.optionValue();
            if (is(option, "format")) {
                how.format = try .named(p, try p.textOption(value, at_));
            } else if (is(option, "header")) {
                how.header = try p.truthOption(value, at_);
                read.header = how.header;
                only_csv = at_;
            } else if (is(option, "delimiter") or is(option, "delim") or is(option, "sep")) {
                how.delimiter = try p.byteOption(value, at_);
                read.delimiter = how.delimiter;
                only_csv = at_;
            } else if (is(option, "null") or is(option, "nullstr")) {
                read.nulls = try p.listOption(value, at_);
                how.null_text = if (read.nulls.len == 1) read.nulls[0] else if (to) return p.diag.failAt(at_, "one text for NULL is needed", .{}) else "";
                only_csv = at_;
            } else if (is(option, "quote") or is(option, "escape")) {
                const c = try p.quoteOption(value, at_);
                if (is(option, "quote")) read.quote = c else read.escape = c;
                only_csv = at_;
            } else if (!to and is(option, "allow_quoted_nulls")) {
                read.quoted_nulls = try p.truthOption(value, at_);
                only_csv = at_;
            } else if (!to and is(option, "skip")) {
                read.skip = try p.sizeOption(value, at_);
                only_csv = at_;
            } else if (!to and is(option, "force_not_null")) {
                // Text of NOT NULL columns has quotes where it is empty, so nothing else is needed.
                _ = try p.listOption(value, at_);
            } else if (is(option, "compression")) {
                const text = try std.ascii.allocLowerString(p.arena, try p.textOption(value, at_));
                how.compression = std.meta.stringToEnum(Write.Compression, text) orelse return p.diag.failAt(at_, "the compression {s} is not supported yet", .{text});
            } else if (to and is(option, "array")) {
                how.array = try p.truthOption(value, at_);
            } else if (to and is(option, "partition_by")) {
                how.partition_by = try p.listOption(value, at_);
            } else if (to and is(option, "overwrite")) {
                how.clear = try p.truthOption(value, at_);
            } else if (to and is(option, "force_quote")) {
                how.force_quote = try p.listOption(value, at_);
                if (how.force_quote.len == 0) return p.diag.failAt(at_, "{s} needs columns", .{option});
                only_csv = at_;
            } else if (to and is(option, "overwrite_or_ignore")) {
                how.overwrite = try p.truthOption(value, at_);
            } else if (to and is(option, "row_group_size")) {
                how.group_rows = try p.sizeOption(value, at_);
                if (how.group_rows == 0) return p.diag.failAt(at_, "ROW_GROUP_SIZE must be above 0", .{});
            } else return p.diag.failAt(at_, "COPY {s} does not support {s} yet", .{ if (to) "TO" else "FROM", option });
            if (!try p.accept(",")) {
                try p.expect(")");
                break;
            }
        };
        if (how.format != .csv) if (only_csv) |at_| return p.diag.failAt(at_, "{s} is for CSV files", .{at_});
        if (read.quote) |c| how.quote = c;
        if (read.escape) |c| how.escape = c;
        if (how.clear and how.overwrite) return p.diag.fail("only one of OVERWRITE and OVERWRITE_OR_IGNORE can be there", .{});
        if (how.array and how.format != .json) return p.diag.fail("ARRAY is for JSON files", .{});
        if (to) {
            if (how.compression) |c| switch (c) {
                .uncompressed, .none => {},
                .gzip => if (how.format == .arrow) return p.diag.fail("Arrow files can only be compressed with zstd or lz4", .{}),
                .zstd, .lz4 => if (how.format != .parquet and how.format != .arrow) return p.diag.fail("the compression {s} is only for Parquet and Arrow files", .{@tagName(c)}),
                else => if (how.format != .parquet) return p.diag.fail("the compression {s} is only for Parquet files", .{@tagName(c)}),
            } else if (how.format == .arrow and isGzip(path)) return p.diag.fail("Arrow files can only be compressed with zstd or lz4", .{}) else if (how.format != .parquet and isGzip(path)) how.compression = .gzip;
            const all_ = try p.all(try p.named_(name));
            if (columns.len > 0) {
                const items = try p.arena.alloc(SelectItem, columns.len);
                for (items, columns) |*item, c| item.* = .{ .expr = .{ .expr = try p.new(.{ .column = .{ .name = c } }), .name = c, .named = true } };
                all_.items = items;
            }
            return .{ .copy_to = .{ .select = query orelse all_, .how = how } };
        }
        if (how.format != .csv) return .{ .insert = .{ .name = name, .columns = columns, .select = try p.all(.{ .file = .{ .paths = try p.arena.dupe([]const u8, &.{path}), .format = how.format, .alias = "", .columns = &.{} } }) } };
        return .{ .copy = .{ .name = name, .columns = columns, .path = path, .read = read } };
    }

    /// The value of an option for a file.
    const Option = union(enum) { text: []const u8, truth: bool, number: usize, negative: usize, fraction: f64, list: []const []const u8, pairs: []const [2][]const u8 };

    fn optionValue(p: *Parser) Error!Option {
        if (p.token.tag == .string) return .{ .text = try p.string() };
        if (p.token.tag == .number) {
            const text = p.token.text;
            if (std.mem.indexOfScalar(u8, text, '.') == null) return .{ .number = try p.unsigned() };
            try p.advance();
            return .{ .fraction = std.fmt.parseFloat(f64, text) catch return p.diag.failAt(text, "{s} is no number", .{text}) };
        }
        if (try p.accept("-")) return .{ .negative = try p.unsigned() };
        if (try p.accept("true")) return .{ .truth = true };
        if (try p.accept("false")) return .{ .truth = false };
        if (try p.accept("*")) return .{ .text = "*" };
        const round = try p.accept("(");
        if (round or try p.accept("[")) {
            var list: std.ArrayList([]const u8) = .empty;
            while (!p.at("]") and !p.at(")")) {
                try list.append(p.arena, if (p.token.tag == .string) try p.string() else if (try p.accept("*")) "*" else try p.identifier());
                if (!try p.accept(",")) break;
            }
            if (round) try p.expect(")") else try p.expect("]");
            return .{ .list = list.items };
        }
        if (try p.accept("{")) {
            var pairs: std.ArrayList([2][]const u8) = .empty;
            while (!p.at("}")) {
                const key = if (p.token.tag == .string) try p.string() else try p.identifier();
                try p.expect(":");
                try pairs.append(p.arena, .{ key, try p.string() });
                if (!try p.accept(",")) break;
            }
            try p.expect("}");
            return .{ .pairs = pairs.items };
        }
        return .{ .text = try p.identifier() };
    }

    fn textOption(p: *Parser, o: Option, at_: []const u8) Error![]const u8 {
        return if (o == .text) o.text else p.diag.failAt(at_, "{s} needs a text", .{at_});
    }

    fn truthOption(p: *Parser, o: Option, at_: []const u8) Error!bool {
        return switch (o) {
            .truth => |v| v,
            .number => |n| n != 0,
            else => p.diag.failAt(at_, "{s} needs true or false", .{at_}),
        };
    }

    fn sizeOption(p: *Parser, o: Option, at_: []const u8) Error!usize {
        return if (o == .number) o.number else p.diag.failAt(at_, "{s} needs a number", .{at_});
    }

    fn byteOption(p: *Parser, o: Option, at_: []const u8) Error!u8 {
        const text = try p.textOption(o, at_);
        if (std.mem.eql(u8, text, "\\t")) return '\t';
        return if (text.len == 1) text[0] else p.diag.failAt(at_, "{s} must be one byte", .{at_});
    }

    /// One byte, or nothing if there are no quotes.
    fn quoteOption(p: *Parser, o: Option, at_: []const u8) Error!u8 {
        return if (o == .text and o.text.len == 0) @import("csv.zig").no_quote else p.byteOption(o, at_);
    }

    fn listOption(p: *Parser, o: Option, at_: []const u8) Error![]const []const u8 {
        return switch (o) {
            .list => |l| l,
            .text => |t| p.arena.dupe([]const u8, &.{t}),
            else => p.diag.failAt(at_, "{s} needs a list", .{at_}),
        };
    }

    /// Columns with types, from {'a': 'INTEGER'} or ['INTEGER'].
    fn typesOption(p: *Parser, o: Option, at_: []const u8, names: bool) Error![]const ColumnDef {
        const n = switch (o) {
            .pairs => |x| x.len,
            .list => |x| if (names) return p.diag.failAt(at_, "{s} needs names and types, such as {{'a': 'INTEGER'}}", .{at_}) else x.len,
            else => return p.diag.failAt(at_, "{s} needs names and types, such as {{'a': 'INTEGER'}}", .{at_}),
        };
        const defs = try p.arena.alloc(ColumnDef, n);
        for (defs, 0..) |*d, i| {
            const text = if (o == .pairs) o.pairs[i][1] else o.list[i];
            var inner: Parser = .{ .arena = p.arena, .source = text, .diag = p.diag };
            try inner.advance();
            d.* = .{ .name = if (o == .pairs) o.pairs[i][0] else "", .type = try inner.typeName() };
            if (inner.token.tag != .end) return p.diag.failAt(at_, "{s} is not a type", .{text});
        }
        return defs;
    }

    fn nest(p: *Parser) Error!void {
        p.depth += 1;
        if (p.depth > max_depth) return p.diag.fail("the query is nested too deeply", .{});
    }

    /// Whether a query starts here.
    fn startsSelect(p: *const Parser) bool {
        if (p.token.tag != .word) return false;
        for ([_][]const u8{ "select", "with", "values", "from", "table", "summarize", "describe", "pivot", "unpivot" }) |word| if (p.at(word)) return true;
        return false;
    }

    /// The queries of WITH. Their names are known until the caller forgets them.
    fn withList(p: *Parser) Error![]const With {
        var with: std.ArrayList(With) = .empty;
        if (!try p.accept("with")) return &.{};
        const recursive = try p.accept("recursive");
        while (true) {
            const name = try p.identifier();
            const columns = try p.columnNames();
            var key: []const []const u8 = &.{};
            if (recursive and try p.accept("using")) {
                try p.expect("key");
                if (!p.at("(")) return p.unexpected("(");
                key = try p.columnNames();
            }
            try p.expect("as");
            // What is read once or never costs nothing more either way.
            if (try p.accept("not")) try p.expect("materialized") else _ = try p.accept("materialized");
            try p.expect("(");
            if (recursive) try p.known.append(p.arena, name);
            const query = try p.select();
            try p.expect(")");
            try p.known.append(p.arena, name);
            try with.append(p.arena, .{ .name = name, .columns = columns, .select = query, .recursive = recursive, .key = key });
            if (!try p.accept(",")) return with.items;
        }
    }

    fn select(p: *Parser) Error!*const Select {
        try p.nest();
        defer p.depth -= 1;
        const outer_names = p.known.items.len;
        defer p.known.shrinkRetainingCapacity(outer_names);
        // Only the rows of INSERT itself can have DEFAULT.
        const defaults = p.defaults;
        p.defaults = false;
        const with = try p.withList();
        p.defaults = defaults;
        const result = try p.sets();
        p.defaults = false;
        if (result.with.len > 0) return p.diag.fail("WITH inside of WITH needs parentheses around FROM", .{});
        result.with = with;
        result.order_by = try p.orderBy();
        while (true) {
            if (try p.accept("limit")) {
                if (try p.accept("all")) continue;
                const start = p.token.text;
                if (p.token.tag == .number and p.follows('%')) {
                    result.percent = std.fmt.parseFloat(f64, start) catch return p.unexpected("a number");
                    try p.advance();
                    try p.expect("%");
                    if (result.percent.? > 100) return p.diag.failAt(start, "LIMIT goes up to 100 percent", .{});
                    result.limit = std.math.maxInt(usize);
                } else {
                    result.limit = std.math.maxInt(usize);
                    if (try p.countOrExpr(&result.limit_by)) |n| result.limit = n;
                }
            } else if (try p.accept("offset")) {
                if (try p.countOrExpr(&result.offset_by)) |n| result.offset = n else if (result.limit == null) result.limit = std.math.maxInt(usize);
                if (!try p.accept("rows")) _ = try p.accept("row");
            } else if (try p.accept("fetch")) {
                if (!try p.accept("first")) try p.expect("next");
                result.limit = if (p.at("row") or p.at("rows")) 1 else try p.countOfRows();
                if (!try p.accept("rows")) try p.expect("row");
                try p.expect("only");
            } else break;
        }
        if (result.distinct_on.len > 0) try p.onlyFirst(result);
        if (try p.accept("using")) {
            try p.expect("sample");
            // The rows are chosen before WHERE and everything after it.
            if (result.from.len == 1) if (aliasOf(result.from[0])) |as| if (as.len > 0) {
                result.from = try p.arena.dupe(*const From, &.{try p.sampleOf(result.from[0])});
                return result;
            };
            if (result.from.len > 0 and result.from[0].* != .set and (result.group_by.len > 0 or result.group_all or result.having != null or for (result.items) |*item| {
                if (item.has(@import("plan.zig").hasAggregate)) break true;
            } else false))
                return p.diag.fail("USING SAMPLE of a join next to aggregates is not supported yet", .{});
            return p.sampled(result);
        }
        return result;
    }

    /// Whether this byte comes right after the current token.
    fn nextIs(p: *const Parser, word: []const u8) bool {
        var ahead = p.*;
        ahead.advance() catch return false;
        return ahead.at(word);
    }

    fn follows(p: *const Parser, c: u8) bool {
        const rest = std.mem.trimStart(u8, p.source[p.pos..], " \t\r\n");
        return rest.len > 0 and rest[0] == c;
    }

    /// The same, or an expression that has to run first.
    fn countOrExpr(p: *Parser, by: *?*const Expr) Error!?usize {
        const at_ = p.token.text;
        const e = try p.sum();
        by.* = null;
        if (wholeOf(e)) |v| return std.math.cast(usize, v) orelse p.diag.failAt(at_, "LIMIT and OFFSET cannot be negative", .{});
        by.* = e;
        return null;
    }

    /// A number of rows, which can be computed from others.
    fn countOfRows(p: *Parser) Error!usize {
        const at_ = p.token.text;
        const e = try p.sum();
        const v = wholeOf(e) orelse return p.diag.failAt(at_, "LIMIT and OFFSET need constant whole numbers", .{});
        return std.math.cast(usize, v) orelse p.diag.failAt(at_, "LIMIT and OFFSET cannot be negative", .{});
    }

    fn wholeOf(e: *const Expr) ?i64 {
        switch (e.*) {
            .number => |n| return if (n.scale == 0) n.value else null,
            .binary => |x| {
                const l = wholeOf(x.left) orelse return null;
                const r = wholeOf(x.right) orelse return null;
                return switch (x.op) {
                    .add => std.math.add(i64, l, r) catch null,
                    .sub => std.math.sub(i64, l, r) catch null,
                    .mul => std.math.mul(i64, l, r) catch null,
                    else => null,
                };
            },
            else => return null,
        }
    }

    /// DISTINCT ON: the first row of each group.
    fn onlyFirst(p: *Parser, q: *Select) Error!void {
        const kept = q.qualify;
        const keys = try p.arena.alloc(*const Expr, q.distinct_on.len);
        for (keys, q.distinct_on) |*k, e| k.* = try p.meant(q, e);
        const order = try p.arena.alloc(OrderItem, q.order_by.len);
        for (order, q.order_by) |*to, o| {
            if (o.all) return p.diag.fail("DISTINCT ON with ORDER BY ALL is not supported yet", .{});
            to.* = o;
            to.expr = try p.meant(q, o.expr);
        }
        const over_ = try p.arena.create(Over);
        over_.* = .{ .partition = keys, .order = order };
        const place = try p.new(.{ .window = .{ .func = .row_number, .args = &.{}, .over = over_ } });
        const first = try p.binary(.eq, place, try p.new(.{ .number = .{ .value = 1, .scale = 0 } }));
        q.qualify = if (kept) |k| try p.binary(.@"and", first, k) else first;
        q.distinct_on = &.{};
    }

    /// A name or the number of a column of the result stands for its expression.
    fn meant(p: *Parser, q: *const Select, e: *const Expr) Error!*const Expr {
        if (e.* == .number and e.number.scale == 0) {
            const n = e.number.value;
            if (n < 1 or n > q.items.len or q.items[@intCast(n - 1)] != .expr) return p.diag.fail("the column {d} is out of range", .{n});
            return q.items[@intCast(n - 1)].expr.expr;
        }
        if (e.* == .column and e.column.table == null) for (q.items) |item|
            if (item == .expr and item.expr.named and std.ascii.eqlIgnoreCase(item.expr.name, e.column.name)) return item.expr.expr;
        return e;
    }

    /// Some rows of a query: 10%, 10 PERCENT, 10 or 10 ROWS.
    fn sampled(p: *Parser, q: *const Select) Error!*Select {
        for ([_][]const u8{ "reservoir", "bernoulli", "system" }) |method| if (try p.accept(method)) break;
        const inside = try p.accept("(");
        const text = p.token.text;
        const amount = if (p.token.tag == .number) std.fmt.parseFloat(f64, text) catch return p.unexpected("a number") else return p.unexpected("a number");
        try p.advance();
        const percent = try p.accept("%") or try p.accept("percent");
        if (!percent) _ = try p.accept("rows");
        if (inside) try p.expect(")");
        var chance = try p.callOf("random", &.{});
        if (try p.accept("repeatable")) {
            const seed = if (try p.accept("(")) seed: {
                const n = try p.expr();
                try p.expect(")");
                break :seed n;
            } else try p.expr();
            chance = try p.callOf("repeatable", &.{seed});
        }
        return p.someOf(q, percent, amount, text, chance);
    }

    fn someOf(p: *Parser, q: *const Select, percent: bool, amount: f64, text: []const u8, chance: *const Expr) Error!*Select {
        const result = try p.all(.{ .query = .{ .select = q, .alias = "", .columns = &.{} } });
        if (percent) {
            if (amount > 100) return p.diag.failAt(text, "a sample goes up to 100 percent", .{});
            result.where = try p.binary(.lt, chance, try p.new(.{ .double = amount / 100 }));
        } else {
            result.order_by = try p.arena.dupe(OrderItem, &.{.{ .expr = chance }});
            result.limit = std.math.lossyCast(usize, amount);
        }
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
            {
                const repeats = try p.setKind(op);
                const by_name = op == .@"union" and try p.accept("by");
                if (by_name) try p.expect("name");
                const right = try p.intersections();
                p.by_name = by_name;
                defer p.by_name = false;
                left = try p.combine(op, left, repeats, right);
            }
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
        _ = op;
        return repeats;
    }

    fn combine(p: *Parser, op: SetOp, left: *Select, repeats: bool, right: *Select) Error!*Select {
        p.operators += 1;
        // Each one is planned inside of the next.
        if (p.operators > max_operators or p.combined >= max_depth) return p.diag.fail("the query combines too many others", .{});
        p.combined += 1;
        const by_name = p.by_name;
        return p.all(.{ .set = .{ .op = op, .all = repeats, .left = left, .right = right, .by_name = by_name } });
    }

    fn single(p: *Parser) Error!*Select {
        if (try p.accept("(")) {
            const inner = try p.select();
            try p.expect(")");
            return p.all(.{ .query = .{ .select = inner, .alias = "", .columns = &.{} } });
        }
        if (try p.accept("values")) return p.all(.{ .values = .{ .rows = try p.rows(), .alias = "", .columns = &.{} } });
        if (try p.accept("table")) {
            return p.all(try p.named_(try p.tableName()));
        }
        if (p.at("describe") or p.at("summarize")) {
            const describe = p.at("describe");
            try p.advance();
            const query = if (p.startsSelect() or p.at("(")) try p.select() else query: {
                break :query try p.all(try p.named_(try p.tableName()));
            };
            return p.all(.{ .summary = .{ .select = query, .what = if (describe) .describe else .summarize } });
        }
        if (try p.accept("pivot")) return p.pivot();
        if (try p.accept("unpivot")) return p.unpivot();
        const before = .{ p.named, p.conditions, p.laterals, p.keep_laterals };
        p.named = .empty;
        p.conditions = .empty;
        p.laterals = .empty;
        defer p.named, p.conditions, p.laterals, p.keep_laterals = before;
        var from: std.ArrayList(*const From) = .empty;
        var items: std.ArrayList(SelectItem) = .empty;
        // FROM can come first, and * is what it shows without SELECT.
        const from_first = try p.accept("from");
        p.keep_laterals = from_first;
        if (from_first) try p.fromList(&from);
        if (!from_first) try p.expect("select");
        var distinct = false;
        var distinct_on: []const *const Expr = &.{};
        if (!from_first or try p.accept("select")) {
            distinct = try p.accept("distinct");
            if (!distinct) _ = try p.accept("all");
            if (distinct and try p.accept("on")) {
                try p.expect("(");
                var keys: std.ArrayList(*const Expr) = .empty;
                while (true) {
                    try keys.append(p.arena, try p.expr());
                    if (!try p.accept(",")) break;
                }
                try p.expect(")");
                distinct_on = keys.items;
                distinct = false;
            }
            while (true) {
                try items.append(p.arena, try p.selectItem());
                if (!try p.accept(",") or p.endsList()) break;
            }
        } else try items.append(p.arena, .{ .star = null });
        for (items.items) |item| if (item == .each) {
            p.keep_laterals = true;
        };
        if (!from_first and try p.accept("from")) try p.fromList(&from);
        var where = if (try p.accept("where")) try p.expr() else null;
        for (p.conditions.items) |c| where = if (where) |w| try p.binary(.@"and", w, c) else c;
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
                    const o = try p.over();
                    if (o.base.len > 0) try p.baseWindow(o, defined.items);
                    for (defined.items) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return p.diag.failAt(name, "the window {s} is there already", .{name});
                    try defined.append(p.arena, .{ .name = name, .over = o });
                    if (!try p.accept(",")) break;
                }
            } else break;
        }
        for (p.named.items) |use| {
            if (use.over.base.len > 0) {
                try p.baseWindow(use.over, defined.items);
                continue;
            }
            use.over.* = for (defined.items) |d| {
                if (std.ascii.eqlIgnoreCase(d.name, use.name)) break d.over.*;
            } else return p.diag.fail("there is no window {s}", .{use.name});
        }
        const result = try p.arena.create(Select);
        result.* = .{
            .distinct = distinct,
            .distinct_on = distinct_on,
            .items = items.items,
            .from = from.items,
            .where = where,
            .group_by = group_by.items,
            .sets = grouping_sets,
            .group_all = group_all,
            .having = having,
            .qualify = qualify,
        };
        if (p.laterals.items.len > 0) try p.inlineLaterals(result);
        return result;
    }

    fn fromList(p: *Parser, from: *std.ArrayList(*const From)) Error!void {
        while (true) {
            if (try p.accept("lateral")) {
                if (try p.lateral()) |item| try from.append(p.arena, item);
            } else try from.append(p.arena, try p.fromItem());
            if (!try p.accept(",") or p.endsList()) return;
        }
    }

    /// Whether a comma before this was the last one.
    fn endsList(p: *const Parser) bool {
        if (p.token.tag == .end) return true;
        for ([_][]const u8{ "from", "where", "group", "having", "qualify", "window", "returning", "order", "limit", "offset", "union", "except", "intersect", ")", ";" }) |word| if (p.at(word)) return true;
        return false;
    }

    /// A subquery that reads the tables before it, if it gives one row for each of theirs. Its
    /// columns then are expressions, or subqueries that are values.
    fn lateral(p: *Parser) Error!?*const From {
        if (!p.at("(")) return try p.fromItem();
        try p.expect("(");
        const parsed = try p.select();
        try p.expect(")");
        const as = try p.alias() orelse "";
        const names = try p.columnNames();
        const query = parsed;
        const listed = for (query.items) |item| {
            if (item != .expr) break false;
        } else true;
        const grouped = !listed or for (query.items) |*item| {
            if (!aggregates(item.expr.expr)) break false;
        } else query.group_by.len == 0 and query.sets == null and !query.group_all;
        const plain = query.from.len == 0 and query.where == null;
        // COLUMNS and changes of `*` need to know the tables that there are.
        const one = listed and (grouped or plain) and !p.keep_laterals and query.having == null and query.qualify == null and query.limit == null and query.offset == 0 and query.with.len == 0;
        if (!one or p.at("left") or p.at("join") or p.at("inner") or p.at("cross")) {
            const item = try p.arena.create(From);
            const marked = try p.arena.create(Select);
            marked.* = query.*;
            marked.lateral = true;
            item.* = .{ .query = .{ .select = marked, .alias = as, .columns = names } };
            return item;
        }
        const columns = try p.arena.alloc([]const u8, query.items.len);
        for (columns, query.items, 0..) |*c, item, i| c.* = if (i < names.len) names[i] else item.expr.name;
        try p.laterals.append(p.arena, .{ .alias = as, .columns = columns, .select = query });
        return null;
    }

    /// LATERAL (SELECT ...) behind JOIN.
    fn lateralQuery(p: *Parser) Error!*const From {
        const item = try p.fromPrimary();
        if (item.* != .query) return item;
        const marked = try p.arena.create(Select);
        marked.* = item.query.select.*;
        marked.lateral = !marked.unnests;
        const result = try p.arena.create(From);
        result.* = item.*;
        result.query.select = marked;
        return result;
    }

    fn aggregates(e: *const Expr) bool {
        return switch (e.*) {
            .aggregate => true,
            .binary => |x| aggregates(x.left) or aggregates(x.right),
            .cast => |x| aggregates(x.value),
            .call => |x| for (x.args) |a| {
                if (aggregates(a)) break true;
            } else false,
            else => false,
        };
    }

    fn inlineLaterals(p: *Parser, q: *Select) Error!void {
        // `*` shows these columns too, after those of the tables.
        var items: std.ArrayList(SelectItem) = .empty;
        for (q.items) |item| {
            const only: ?[]const u8 = switch (item) {
                .star => |t| t,
                .each => return p.diag.fail("COLUMNS and changes of * are not supported with LATERAL yet", .{}),
                .expr => {
                    try items.append(p.arena, item);
                    continue;
                },
            };
            const mine = for (p.laterals.items) |l| {
                if (only != null and std.ascii.eqlIgnoreCase(only.?, l.alias)) break true;
            } else false;
            if (!mine and (q.from.len > 0)) try items.append(p.arena, item);
            for (p.laterals.items) |l| if (only == null or std.ascii.eqlIgnoreCase(only.?, l.alias)) for (l.columns) |c| {
                try items.append(p.arena, .{ .expr = .{ .expr = try p.new(.{ .column = .{ .table = if (l.alias.len > 0) l.alias else null, .name = c } }), .name = c, .named = false } });
            };
        }
        q.items = items.items;
        var i = p.laterals.items.len;
        while (i > 0) {
            i -= 1;
            var inliner: Inliner = .{ .p = p, .lateral = p.laterals.items[i] };
            // Later ones can read the ones before.
            for (p.laterals.items[i + 1 ..]) |*l| l.select = try inliner.replaced(*const Select, l.select);
            q.* = try inliner.replaced(Select, q.*);
        }
    }

    /// Copies a query, where columns of LATERAL become what they stand for.
    const Inliner = struct {
        p: *Parser,
        lateral: Lateral,
        /// Several that use each other can double in size with each step.
        left: usize = 100_000,

        fn replaced(c: *Inliner, comptime T: type, v: T) Error!T {
            if (T == *const Expr) {
                if (c.left == 0) return c.p.diag.fail("the LATERAL subqueries are too large together", .{});
                c.left -= 1;
            }
            if (T == *const Expr and v.* == .column) {
                const name = v.column;
                if (name.table) |t| if (!std.ascii.eqlIgnoreCase(t, c.lateral.alias)) return v;
                for (c.lateral.columns, c.lateral.select.items) |column, item| if (std.ascii.eqlIgnoreCase(column, name.name)) {
                    if (c.lateral.select.from.len == 0) return item.expr.expr;
                    const one = try c.p.arena.create(Select);
                    one.* = c.lateral.select.*;
                    one.items = try c.p.arena.dupe(SelectItem, &.{item});
                    return c.p.new(.{ .scalar = one });
                };
                return v;
            }
            switch (@typeInfo(T)) {
                .pointer => |x| {
                    if (x.child == u8) return v;
                    if (x.size == .one) {
                        const to = try c.p.arena.create(x.child);
                        to.* = try c.replaced(x.child, v.*);
                        return to;
                    }
                    const list = try c.p.arena.alloc(x.child, v.len);
                    for (list, v) |*to, from| to.* = try c.replaced(x.child, from);
                    return list;
                },
                .optional => |o| return if (v) |x| try c.replaced(o.child, x) else null,
                .@"struct" => |x| {
                    var result: T = v;
                    inline for (x.fields) |f| @field(result, f.name) = try c.replaced(f.type, @field(v, f.name));
                    return result;
                },
                .@"union" => switch (v) {
                    inline else => |x, tag| return @unionInit(T, @tagName(tag), try c.replaced(@TypeOf(x), x)),
                },
                else => return v,
            }
        }
    };

    /// PIVOT source ON column [IN (values)] USING aggregates [GROUP BY columns]
    fn pivot(p: *Parser) Error!*Select {
        const source_ = try p.pivotSource();
        try p.expect("on");
        var on = try p.sumOrComparison();
        while (try p.accept(",")) {
            const more = try p.sumOrComparison();
            const left = try p.new(.{ .cast = .{ .value = on, .type = .{ .kind = .varchar } } });
            const right = try p.new(.{ .cast = .{ .value = more, .type = .{ .kind = .varchar } } });
            on = try p.binary(.concat, try p.binary(.concat, left, try p.new(.{ .string = "_" })), right);
        }
        const values = if (try p.accept("in")) try p.pivotValues() else null;
        var using: std.ArrayList(SelectItem) = .empty;
        if (try p.accept("using")) while (true) {
            try using.append(p.arena, try p.selectItem());
            if (!try p.accept(",")) break;
        };
        var group: ?[]const []const u8 = null;
        if (try p.accept("group")) {
            try p.expect("by");
            group = try p.nameList();
        }
        return p.pivoted(source_, on, values, using.items, group);
    }

    fn sumOrComparison(p: *Parser) Error!*const Expr {
        return p.others();
    }

    fn pivoted(p: *Parser, source_: *const Select, on: *const Expr, values: ?[]const SelectItem, using: []const SelectItem, group: ?[]const []const u8) Error!*Select {
        for (using) |item| if (item != .expr or item.expr.expr.* != .aggregate) return p.diag.fail("PIVOT needs aggregates in USING", .{});
        return p.all(.{ .pivot = .{ .select = source_, .on = on, .values = values, .using = using, .group = group } });
    }

    fn pivotSource(p: *Parser) Error!*const Select {
        return p.all((try p.fromPrimary()).*);
    }

    fn pivotValues(p: *Parser) Error![]const SelectItem {
        var values: std.ArrayList(SelectItem) = .empty;
        try p.expect("(");
        while (true) {
            try values.append(p.arena, try p.selectItem());
            if (values.items[values.items.len - 1] != .expr) return p.unexpected("a value");
            if (!try p.accept(",")) break;
        }
        try p.expect(")");
        return values.items;
    }

    fn nameList(p: *Parser) Error![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        while (true) {
            try names.append(p.arena, try p.identifier());
            if (!try p.accept(",")) return names.items;
        }
    }

    /// UNPIVOT source ON columns [INTO NAME name VALUE value]
    fn unpivot(p: *Parser) Error!*Select {
        const nulls = try p.nullsIncluded();
        const source_ = try p.pivotSource();
        try p.expect("on");
        var columns: std.ArrayList(SelectItem) = .empty;
        while (true) {
            try columns.append(p.arena, try p.selectItem());
            if (!try p.accept(",")) break;
        }
        var name: []const u8 = "name";
        var value: []const u8 = "value";
        if (try p.accept("into")) {
            try p.expect("name");
            name = try p.identifier();
            try p.expect("value");
            value = try p.identifier();
        }
        return p.unpivoted(source_, columns.items, name, value, nulls);
    }

    fn nullsIncluded(p: *Parser) Error!bool {
        const included = try p.accept("include");
        if (included or try p.accept("exclude")) try p.expect("nulls");
        return included;
    }

    /// One query for each column, one after the other.
    fn unpivoted(p: *Parser, source_: *const Select, columns: []const SelectItem, name: []const u8, value: []const u8, nulls: bool) Error!*Select {
        var taken: std.ArrayList([]const u8) = .empty;
        const names = try p.arena.alloc([]const u8, columns.len);
        for (names, columns) |*n, c| {
            if (c != .expr) return p.diag.fail("UNPIVOT needs expressions", .{});
            var cols: std.ArrayList([]const u8) = .empty;
            try columnsOfExpr(c.expr.expr, &cols, p.arena);
            for (cols.items) |name_| {
                const seen = for (taken.items) |x| {
                    if (std.ascii.eqlIgnoreCase(x, name_)) break true;
                } else false;
                if (!seen) try taken.append(p.arena, name_);
            }
            n.* = if (c.expr.named) c.expr.name else if (c.expr.expr.* == .column) c.expr.expr.column.name else if (cols.items.len > 0) cols.items[0] else c.expr.name;
        }
        var result: ?*Select = null;
        for (columns, names) |c, column| {
            const own = try p.all(.{ .query = .{ .select = source_, .alias = "", .columns = &.{} } });
            own.items = try p.arena.dupe(SelectItem, &.{
                .{ .each = .{ .expr = try p.columnsOf(.{ .exclude = taken.items, .optional = true }), .star = .{ .exclude = taken.items, .optional = true } } },
                .{ .expr = .{ .expr = try p.new(.{ .string = column }), .name = name, .named = true } },
                .{ .expr = .{ .expr = c.expr.expr, .name = value, .named = true } },
            });
            if (!nulls) own.where = try p.new(.{ .not = try p.new(.{ .is_null = c.expr.expr }) });
            result = if (result) |before| try p.combine(.@"union", before, true, own) else own;
        }
        return result.?;
    }

    fn columnsOfExpr(e: *const Expr, names: *std.ArrayList([]const u8), arena: Allocator) Allocator.Error!void {
        if (e.* == .column) {
            for (names.items) |n| if (std.ascii.eqlIgnoreCase(n, e.column.name)) return;
            try names.append(arena, e.column.name);
            return;
        }
        switch (e.*) {
            .binary => |x| {
                try columnsOfExpr(x.left, names, arena);
                try columnsOfExpr(x.right, names, arena);
            },
            .not, .is_null => |x| try columnsOfExpr(x, names, arena),
            .cast => |x| try columnsOfExpr(x.value, names, arena),
            .call => |x| for (x.args) |a| try columnsOfExpr(a, names, arena),
            else => {},
        }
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
        if (try p.accept("*")) return p.changedStar(null);
        const start = p.pos - p.token.text.len;
        if (p.token.tag == .quoted or (p.token.tag == .word and !isReserved(p.token.text))) {
            // t.* and name: value need a look ahead.
            const before = p.*;
            const name = try p.identifier();
            if (try p.accept(":")) return .{ .expr = .{ .expr = try p.expr(), .name = name, .named = true } };
            if (try p.accept(".") and try p.accept("*")) return p.changedStar(name);
            p.* = before;
        }
        const outer = p.star;
        p.star = null;
        defer p.star = outer;
        const e = try p.expr();
        const end = p.pos - p.token.text.len;
        const named = p.at("as") or (p.token.tag == .word and !isReserved(p.token.text)) or p.token.tag == .quoted;
        var name: []const u8 = undefined;
        if (named) {
            _ = try p.accept("as");
            name = if (p.token.tag == .string) try p.string() else try p.identifier();
        } else name = if (e.* == .column) e.column.name else std.mem.trim(u8, p.source[start..end], " \t\r\n");
        if (p.star) |star| return .{ .each = .{ .expr = e, .name = if (named) name else null, .star = star } };
        return .{ .expr = .{ .expr = e, .name = name, .named = named } };
    }

    /// What can follow `*`.
    fn changedStar(p: *Parser, only: ?[]const u8) Error!SelectItem {
        const star = try p.changes(only);
        if (star.exclude.len == 0 and star.replace.len == 0 and star.rename.len == 0 and star.lambda == null) return .{ .star = only };
        return .{ .each = .{ .expr = try p.columnsOf(star), .star = star } };
    }

    fn changes(p: *Parser, only: ?[]const u8) Error!SelectItem.Star {
        var star: SelectItem.Star = .{ .table = only };
        if (p.at("like") or p.at("ilike") or p.at("not") or p.at("glob") or p.at("similar")) {
            const name = "\x00name";
            const not = try p.accept("not");
            const e = try p.new(.{ .column = .{ .name = name } });
            const condition = if (p.at("like") or p.at("ilike")) try p.like(e, p.at("ilike")) else condition: {
                const glob = try p.accept("glob");
                if (!glob) {
                    try p.expect("similar");
                    try p.expect("to");
                }
                break :condition try p.callOf(if (glob) "glob" else "regexp_full_match", &.{ e, try p.others() });
            };
            star.lambda = .{ .name = name, .condition = try p.negateIf(not, condition) };
        }
        if (try p.accept("exclude")) star.exclude = if (p.at("(")) names: {
            try p.advance();
            var names: std.ArrayList([]const u8) = .empty;
            while (true) {
                const name = try p.identifier();
                try names.append(p.arena, if (try p.accept(".")) try p.identifier() else name);
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
            break :names names.items;
        } else try p.arena.dupe([]const u8, &.{try p.identifier()});
        if (try p.accept("replace")) {
            const many = try p.accept("(");
            var list: std.ArrayList(SelectItem.Star.Replaced) = .empty;
            while (true) {
                const e = try p.expr();
                try p.expect("as");
                try list.append(p.arena, .{ .expr = e, .name = try p.identifier() });
                if (!many or !try p.accept(",")) break;
            }
            if (many) try p.expect(")");
            star.replace = list.items;
        }
        if (try p.accept("rename")) {
            const many = try p.accept("(");
            var list: std.ArrayList(SelectItem.Star.Renamed) = .empty;
            while (true) {
                const from = try p.identifier();
                try p.expect("as");
                try list.append(p.arena, .{ .from = from, .to = try p.identifier() });
                if (!many or !try p.accept(",")) break;
            }
            if (many) try p.expect(")");
            star.rename = list.items;
        }
        return star;
    }

    fn columnsOf(p: *Parser, star: SelectItem.Star) Error!*const Expr {
        const saved = try p.arena.create(SelectItem.Star);
        saved.* = star;
        return p.new(.{ .columns = saved });
    }

    /// COLUMNS(*), COLUMNS('a.*') or COLUMNS(lambda c: c LIKE 'a%'), after the first parenthesis.
    fn columnsCall(p: *Parser, name: []const u8) Error!*const Expr {
        var star: SelectItem.Star = .{};
        if (try p.accept("*")) {
            star = try p.changes(null);
        } else if (try p.accept("lambda")) {
            const own = try p.identifier();
            try p.expect(":");
            star.lambda = .{ .name = own, .condition = try p.expr() };
        } else {
            star.pattern = try p.expr();
            if (star.pattern.?.* == .column) {
                const table_ = star.pattern.?.column.name;
                if (star.pattern.?.column.table != null or !try p.accept(".")) return p.unexpected("*, a pattern or lambda");
                try p.expect("*");
                star = try p.changes(table_);
            }
        }
        if (p.star) |before| if (!equal(before, star)) return p.diag.failAt(name, "different COLUMNS in one expression are not supported", .{});
        p.star = star;
        const saved = try p.arena.create(SelectItem.Star);
        saved.* = star;
        return p.new(.{ .columns = saved });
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
            const asof = !natural and try p.accept("asof");
            const semi = !natural and !asof and p.at("semi");
            if (semi or (!natural and !asof and p.at("anti"))) {
                try p.advance();
                try p.expect("join");
                try p.semiJoin(left, try p.fromPrimary(), !semi);
                continue;
            }
            if (!natural and !asof and try p.accept("positional")) {
                try p.expect("join");
                if (left.* == .join) {
                    const wrapped = try p.arena.create(From);
                    wrapped.* = .{ .query = .{ .select = try p.all(left.*), .alias = "", .columns = &.{} } };
                    left = wrapped;
                }
                const right = try p.fromPrimary();
                const joined = try p.arena.create(From);
                joined.* = .{ .join = .{ .kind = .positional, .left = left, .right = right, .on = null } };
                left = joined;
                continue;
            }
            if (p.at("left") or p.at("right") or p.at("full")) {
                kind = if (p.at("left")) .left else if (p.at("right")) .right else .full;
                try p.advance();
                _ = try p.accept("outer");
            } else if (try p.accept("cross")) {
                condition = false;
            } else if (try p.accept("inner")) {} else if (p.at("join")) {} else if (p.at("pivot") or p.at("unpivot")) {
                left = try p.changed(left);
                continue;
            } else if (try p.accept("tablesample")) {
                left = try p.sampleOf(left);
                continue;
            } else {
                return left;
            }
            try p.expect("join");
            const right = if (try p.accept("lateral")) try p.lateralQuery() else try p.fromPrimary();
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
            if (asof) {
                if (kind != .inner and kind != .left) return p.diag.fail("only ASOF JOIN and ASOF LEFT JOIN are supported yet", .{});
                if (on == null and using.len == 0) return p.diag.fail("ASOF JOIN needs ON", .{});
                kind = if (kind == .left) .asof_left else .asof;
            }
            joined.* = .{ .join = .{ .kind = kind, .left = left, .right = right, .on = on, .using = using, .natural = natural } };
            left = joined;
        }
    }

    fn aliasOf(item: *const From) ?[]const u8 {
        return switch (item.*) {
            .table => |x| x.alias,
            .query => |x| x.alias,
            .file => |x| x.alias,
            .values => |x| x.alias,
            .series => |x| x.alias,
            else => null,
        };
    }

    /// Rows of the left side that have a partner on the right, or none. Becomes a condition.
    fn semiJoin(p: *Parser, left: *const From, right: *const From, negated: bool) Error!void {
        var on: ?*const Expr = null;
        if (try p.accept("using")) {
            const own = aliasOf(left) orelse return p.diag.fail("SEMI and ANTI JOIN with USING need one table on the left side", .{});
            const other_ = aliasOf(right).?;
            if (own.len == 0 or other_.len == 0) return p.diag.fail("SEMI and ANTI JOIN with USING need names for both sides", .{});
            for (try p.columnNames()) |name| {
                const both = try p.binary(.eq, try p.new(.{ .column = .{ .table = own, .name = name } }), try p.new(.{ .column = .{ .table = other_, .name = name } }));
                on = if (on) |x| try p.binary(.@"and", x, both) else both;
            }
        } else {
            try p.expect("on");
            on = try p.expr();
        }
        const inner = try p.arena.create(Select);
        inner.* = .{
            .items = try p.arena.dupe(SelectItem, &.{.{ .expr = .{ .expr = try p.new(.{ .number = .{ .value = 1, .scale = 0 } }), .name = "", .named = false } }}),
            .from = try p.arena.dupe(*const From, &.{right}),
            .where = on,
        };
        try p.conditions.append(p.arena, try p.negateIf(negated, try p.new(.{ .exists = inner })));
    }

    /// `source PIVOT (sum(x) FOR y IN (1, 2) GROUP BY z)`, or UNPIVOT.
    fn changed(p: *Parser, left: *const From) Error!*const From {
        const back = p.at("unpivot");
        try p.advance();
        const nulls = back and try p.nullsIncluded();
        try p.expect("(");
        const source_ = try p.all(left.*);
        const result = if (back) result: {
            const value = try p.identifier();
            try p.expect("for");
            const name = try p.identifier();
            try p.expect("in");
            break :result try p.unpivoted(source_, try p.pivotValues(), name, value, nulls);
        } else result: {
            var using: std.ArrayList(SelectItem) = .empty;
            while (true) {
                try using.append(p.arena, try p.selectItem());
                if (!try p.accept(",")) break;
            }
            try p.expect("for");
            const on = try p.sum();
            try p.expect("in");
            const values = try p.pivotValues();
            var group: ?[]const []const u8 = null;
            if (try p.accept("group")) {
                try p.expect("by");
                group = try p.nameList();
            }
            break :result try p.pivoted(source_, on, values, using.items, group);
        };
        try p.expect(")");
        const item = try p.arena.create(From);
        const as = try p.alias() orelse aliasOf(left) orelse "";
        item.* = .{ .query = .{ .select = result, .alias = as, .columns = try p.columnNames() } };
        return item;
    }

    fn sampleOf(p: *Parser, left: *const From) Error!*const From {
        const as = aliasOf(left) orelse return p.diag.fail("TABLESAMPLE after a join is not supported yet", .{});
        const item = try p.arena.create(From);
        item.* = .{ .query = .{ .select = try p.sampled(try p.all(left.*)), .alias = as, .columns = &.{} } };
        return item;
    }

    fn fromPrimary(p: *Parser) Error!*const From {
        const item = try p.arena.create(From);
        if (try p.accept("(")) {
            if (!p.startsSelect() and !try p.startsQuery(0)) {
                const inner = try p.fromItem();
                try p.expect(")");
                const as = try p.alias() orelse aliasOf(inner) orelse "";
                const columns = try p.columnNames();
                if (inner.* != .join and as.len == 0 and columns.len == 0) return inner;
                item.* = .{ .query = .{ .select = try p.all(inner.*), .alias = as, .columns = columns } };
                return item;
            }
            const query = try p.select();
            try p.expect(")");
            const as = try p.alias() orelse "";
            item.* = .{ .query = .{ .select = query, .alias = as, .columns = try p.columnNames() } };
        } else if (p.token.tag == .string) {
            const path = try p.string();
            const format = Format.of(path) orelse return p.diag.fail("only files that end in .csv, .tsv, .json, .parquet or .arrow can be read by name. read_csv('{s}'), read_json('{s}') and read_parquet('{s}') read others", .{ path, path, path });
            const as = try p.alias() orelse std.fs.path.stem(if (isGzip(path)) path[0 .. path.len - 3] else path);
            item.* = .{ .file = .{ .paths = try p.arena.dupe([]const u8, &.{path}), .format = format, .alias = as, .columns = try p.columnNames() } };
        } else {
            const name = try p.identifier();
            const is = std.ascii.eqlIgnoreCase;
            if (p.at("(")) for ([_]struct { []const u8, Format }{
                .{ "read_csv", .csv },     .{ "read_csv_auto", .csv },      .{ "read_parquet", .parquet },     .{ "parquet_scan", .parquet },
                .{ "read_json", .json },   .{ "read_json_auto", .json },    .{ "read_ndjson", .json },         .{ "read_ndjson_auto", .json },
                .{ "read_arrow", .arrow }, .{ "read_json_objects", .json }, .{ "read_ndjson_objects", .json },
            }) |x| if (is(name, x[0])) return p.readFiles(name, x[1], item);
            if (p.at("(")) for ([_]System.What{ .read_text, .read_blob, .sniff_csv }) |what| if (is(name, @tagName(what))) return p.aboutFiles(name, what, item);
            if (p.at("(") and is(name, "unnest")) {
                try p.expect("(");
                const q = try p.arena.create(Select);
                const e = try p.call(name);
                if (e.call.args.len == 0) return p.unexpected("a list");
                q.* = .{ .items = try p.arena.dupe(SelectItem, &.{.{ .expr = .{ .expr = e, .name = "unnest", .named = false } }}), .unnests = true };
                try p.expect(")");
                const as = try p.alias() orelse "unnest";
                item.* = .{ .query = .{ .select = q, .alias = as, .columns = try p.columnNames() } };
                return p.ordinality(item);
            }
            if (p.at("(") and (is(name, "range") or is(name, "generate_series"))) return p.ordinality(try p.series(name, item));
            if (p.at("(") and is(name, "repeat")) {
                // repeat(value, times)
                try p.expect("(");
                const value = try p.expr();
                try p.expect(",");
                const times = try p.expr();
                try p.expect(")");
                const series_ = try p.arena.create(From);
                series_.* = .{ .series = .{ .start = try p.new(.{ .number = .{ .value = 0, .scale = 0 } }), .end = times, .step = try p.new(.{ .number = .{ .value = 1, .scale = 0 } }), .last = false, .alias = "", .name = "range", .columns = &.{} } };
                const q = try p.arena.create(Select);
                q.* = .{ .items = try p.arena.dupe(SelectItem, &.{.{ .expr = .{ .expr = value, .name = name, .named = false } }}), .from = try p.arena.dupe(*const From, &.{series_}) };
                item.* = .{ .query = .{ .select = q, .alias = try p.alias() orelse name, .columns = try p.columnNames() } };
                return item;
            }
            if (p.at("(") and (is(name, "json_each") or is(name, "json_tree"))) {
                try p.expect("(");
                const value = try p.expr();
                const path = if (try p.accept(",")) try p.expr() else try p.new(.{ .string = "$" });
                try p.expect(")");
                const deep = try p.new(.{ .number = .{ .value = @intFromBool(is(name, "json_tree")), .scale = 0 } });
                const q = try p.arena.create(Select);
                const list = try p.callOf("json_rows", &.{ value, path, deep });
                q.* = .{ .items = try p.arena.dupe(SelectItem, &.{.{ .expr = .{ .expr = try p.callOf("unnest", &.{ list, try p.new(.{ .number = .{ .value = 2, .scale = 0 } }) }), .name = "unnest", .named = false } }}), .lateral = @import("plan.zig").hasColumns(list) };
                item.* = .{ .query = .{ .select = q, .alias = try p.alias() orelse name, .columns = try p.columnNames() } };
                return p.ordinality(item);
            }
            if (p.at("(") and is(name, "glob")) {
                try p.expect("(");
                const pattern = try p.string();
                try p.expect(")");
                item.* = .{ .query = .{ .select = try p.all(.{ .system = .{ .what = .glob, .name = pattern } }), .alias = try p.alias() orelse name, .columns = try p.columnNames() } };
                return item;
            }
            if (p.at("(") and is(name, "query")) {
                try p.expect("(");
                const text = try p.string();
                try p.expect(")");
                try p.nest();
                defer p.depth -= 1;
                var inner = try p.within(std.mem.trimEnd(u8, text, "; \t\r\n"), &.{});
                const q = try inner.select();
                try p.after(&inner);
                item.* = .{ .query = .{ .select = q, .alias = try p.alias() orelse name, .columns = try p.columnNames() } };
                return item;
            }
            if (p.at("(") and is(name, "query_table")) {
                try p.expect("(");
                const at_ = p.token.text;
                const tables = try p.listOption(try p.optionValue(), name);
                const by_name = if (try p.accept(",")) try p.truthOption(try p.optionValue(), at_) else false;
                try p.expect(")");
                if (tables.len == 0) return p.diag.failAt(at_, "query_table needs at least one table", .{});
                var q = try p.all(try p.named_(tables[0]));
                for (tables[1..]) |t| q = try p.all(.{ .set = .{ .op = .@"union", .all = true, .left = q, .right = try p.all(try p.named_(t)), .by_name = by_name } });
                item.* = .{ .query = .{ .select = q, .alias = try p.alias() orelse if (tables.len == 1) tables[0] else name, .columns = try p.columnNames() } };
                return item;
            }
            if (p.at("(")) if (system.named(name)) |what| {
                try p.expect("(");
                try p.expect(")");
                return p.systemTable(.{ .what = what }, try p.alias() orelse name);
            };
            if (p.at("(") and (is(name, "parquet_schema") or is(name, "parquet_metadata"))) {
                try p.expect("(");
                const of = try p.string();
                try p.expect(")");
                return p.systemTable(.{ .what = if (is(name, "parquet_schema")) .parquet_schema else .parquet_metadata, .name = of }, try p.alias() orelse name);
            }
            if (p.at("(") and is(name, "pragma_table_info")) {
                try p.expect("(");
                const of = try p.string();
                try p.expect(")");
                return p.systemTable(.{ .what = .table_info, .name = of }, try p.alias() orelse name);
            }
            const full = try p.restOfName(name);
            if (p.at("(")) if (p.definitions) |d| if (d.find(.table_macro, full)) |what| {
                const called_with = try p.arguments(what);
                var inner = try p.within(called_with.text, called_with.params);
                const query = try inner.select();
                try p.after(&inner);
                item.* = .{ .query = .{ .select = query, .alias = try p.alias() orelse define.lastPart(define.lastPart(full)), .columns = try p.columnNames() } };
                return item;
            };
            if (is(full, "information_schema.tables") or is(full, "information_schema.columns")) {
                const tables = is(full, "information_schema.tables");
                return p.systemTable(.{ .what = if (tables) .tables else .columns }, try p.alias() orelse if (tables) "tables" else "columns");
            }
            // Without an alias, columns are found by the last part.
            const as = try p.alias() orelse if (full.ptr == name.ptr) name else define.lastPart(define.lastPart(full));
            const columns = try p.columnNames();
            if (try p.viewNamed(full, as, columns)) |view| return view;
            item.* = .{ .table = .{ .name = try p.placed(full), .alias = as, .columns = columns } };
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
        if (depth < max_depth and !p.startsSelect() and !try p.startsQuery(depth + 1)) return false;
        var open: usize = 1;
        while (open > 0) : (try p.advance()) {
            if (p.token.tag == .end) return true;
            if (p.at("(")) open += 1;
            if (p.at(")")) open -= 1;
        }
        for ([_][]const u8{ ")", "union", "except", "intersect", "order", "limit", "offset" }) |word| if (p.at(word)) return true;
        return false;
    }

    /// read_text('path'), read_blob('path'), and sniff_csv('path') with the options of read_csv
    fn aboutFiles(p: *Parser, name: []const u8, what: System.What, item: *From) Error!*const From {
        const files = try p.arena.create(From);
        if (what == .sniff_csv) _ = try p.readFiles(name, .csv, files) else {
            try p.expect("(");
            const paths = try p.listOption(try p.optionValue(), name);
            try p.expect(")");
            files.* = .{ .file = .{ .paths = paths, .format = .csv, .alias = try p.alias() orelse name, .columns = try p.columnNames() } };
        }
        item.* = (try p.systemTable(.{ .what = what, .file = files }, files.file.alias)).*;
        item.query.columns = files.file.columns;
        return item;
    }

    /// read_csv('path', header = true, delim = ';'), and the same for other formats
    fn readFiles(p: *Parser, name: []const u8, format: Format, item: *From) Error!*const From {
        try p.expect("(");
        const paths = try p.listOption(try p.optionValue(), name);
        if (paths.len == 0) return p.diag.failAt(name, "{s} needs at least one file", .{name});
        var read: Read = .{};
        if (std.ascii.startsWithIgnoreCase(name, "read_ndjson")) read.json.layout = .lines;
        if (std.ascii.endsWithIgnoreCase(name, "_objects")) read.json.max_depth = 0;
        while (try p.accept(",")) {
            const at_ = p.token.text;
            // NULL is one too, and a word that names cannot be.
            const option = if (p.at("null")) at_ else try p.identifier();
            if (option.ptr == at_.ptr and p.at("null")) try p.advance();
            const is = std.ascii.eqlIgnoreCase;
            if (!try p.accept("=")) if (!try p.accept("=>")) {
                try p.expect(":");
                try p.expect("=");
            };
            const value = try p.optionValue();
            if (is(option, "union_by_name")) {
                read.by_name = try p.truthOption(value, at_);
            } else if (is(option, "filename")) {
                read.filename = if (value == .text) value.text else if (try p.truthOption(value, at_)) "filename" else null;
            } else if (format == .parquet and is(option, "file_row_number")) {
                read.row_number = try p.truthOption(value, at_);
            } else if (is(option, "hive_partitioning")) {
                read.hive = try p.truthOption(value, at_);
            } else if ((format == .csv or format == .json) and is(option, "columns")) {
                read.columns = try p.typesOption(value, at_, true);
                if (read.columns.len == 0) return p.diag.failAt(at_, "there have to be some columns", .{});
            } else if (format == .parquet and is(option, "binary_as_string")) {
                _ = try p.truthOption(value, at_);
            } else if (format != .csv) {
                const known = if (format == .json) read.json.set(p.arena, option, value) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Bad => return p.diag.failAt(at_, "{s} cannot have this value", .{option}),
                } else null;
                if (known == null) return p.diag.failAt(at_, "{s} does not support {s} yet", .{ name, option });
            } else if (is(option, "header")) {
                read.header = try p.truthOption(value, at_);
            } else if (is(option, "all_varchar")) {
                read.all_varchar = try p.truthOption(value, at_);
            } else if (is(option, "delim") or is(option, "sep") or is(option, "delimiter")) {
                read.delimiter = try p.byteOption(value, at_);
            } else if (is(option, "skip")) {
                read.skip = try p.sizeOption(value, at_);
            } else if (is(option, "nullstr") or is(option, "null")) {
                read.nulls = try p.listOption(value, at_);
            } else if (is(option, "allow_quoted_nulls")) {
                read.quoted_nulls = try p.truthOption(value, at_);
            } else if (is(option, "names")) {
                read.names = try p.listOption(value, at_);
            } else if (is(option, "types") or is(option, "dtypes") or is(option, "column_types")) {
                read.types = try p.typesOption(value, at_, false);
            } else if (is(option, "quote") or is(option, "escape")) {
                const c = try p.quoteOption(value, at_);
                if (is(option, "quote")) read.quote = c else read.escape = c;
            } else if (is(option, "compression")) {
                // The file shows it.
                const kind = try p.textOption(value, at_);
                if (!is(kind, "auto") and !is(kind, "gzip") and !is(kind, "none")) return p.diag.failAt(at_, "the compression {s} is not supported yet", .{kind});
            } else return p.diag.failAt(at_, "{s} does not support {s} yet", .{ name, option });
        }
        try p.expect(")");
        item.* = .{ .file = .{ .paths = paths, .format = format, .read = read, .alias = try p.alias() orelse name, .columns = try p.columnNames() } };
        return item;
    }

    /// WITH ORDINALITY: another column that counts the rows.
    fn ordinality(p: *Parser, given: *const From) Error!*const From {
        if (!p.at("with") or !p.nextIs("ordinality")) return given;
        try p.advance();
        try p.advance();
        const place = try p.new(.{ .window = .{ .func = .row_number, .args = &.{}, .over = try p.arena.create(Over) } });
        @constCast(place.window.over).* = .{ .frame = .{ .end = .{ .kind = .end } } };
        const q = try p.all(given.*);
        q.items = try p.arena.dupe(SelectItem, &.{ .{ .star = null }, .{ .expr = .{ .expr = place, .name = "ordinality", .named = true } } });
        q.lateral = switch (given.*) {
            .query => |x| @import("plan.zig").hasColumns(x.select.items[0].expr.expr),
            .series => |x| @import("plan.zig").hasColumns(x.start) or @import("plan.zig").hasColumns(x.end) or @import("plan.zig").hasColumns(x.step),
            else => false,
        };
        const item = try p.arena.create(From);
        item.* = .{ .query = .{ .select = q, .alias = try p.alias() orelse aliasOf(given).?, .columns = try p.columnNames() } };
        return item;
    }

    /// Numbers or times from a function: range(end), or range(start, end, step).
    fn series(p: *Parser, name: []const u8, item: *From) Error!*const From {
        try p.expect("(");
        const zero = try p.new(.{ .number = .{ .value = 0, .scale = 0 } });
        const one = try p.new(.{ .number = .{ .value = 1, .scale = 0 } });
        var limits: [3]*const Expr = .{ zero, zero, one };
        var n: usize = 0;
        while (true) {
            if (n == 3) return p.unexpected(")");
            limits[n] = try p.expr();
            n += 1;
            if (!try p.accept(",")) break;
        }
        try p.expect(")");
        if (n == 1) std.mem.swap(*const Expr, &limits[0], &limits[1]);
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

    /// LIKE and ILIKE, with what may follow the pattern.
    fn like(p: *Parser, value: *const Expr, any_case: bool) Error!*const Expr {
        try p.advance();
        const pattern = try p.others();
        const escape = if (try p.accept("escape")) try p.others() else null;
        if (escape != null or (any_case and pattern.* != .string))
            return p.callOf(if (any_case) "ilike_escape" else "like_escape", &.{ value, pattern, escape orelse try p.new(.{ .string = "" }) });
        if (!any_case) return p.new(.{ .like = .{ .value = value, .pattern = pattern } });
        return p.new(.{ .like = .{ .value = try p.callOf("lower", &.{value}), .pattern = try p.new(.{ .string = try unicode.map(p.arena, pattern.string, unicode.lower) }) } });
    }

    fn callOf(p: *Parser, name: []const u8, args: []const *const Expr) Error!*const Expr {
        return p.new(.{ .call = .{ .name = name, .args = try p.arena.dupe(*const Expr, args) } });
    }

    /// Operators that bind less than + and more than comparisons.
    fn others(p: *Parser) Error!*const Expr {
        var left = try p.sum();
        while (p.token.tag == .symbol) {
            const operators = .{
                .{ "&", "bits_and" },      .{ "|", "bits_or" },        .{ "<<", "bits_left" },      .{ ">>", "bits_right" },
                .{ "^@", "starts_with" },  .{ "~", "regexp_matches" }, .{ "!~", "regexp_matches" }, .{ "~~~", "glob" },
                .{ "&&", "list_has_any" }, .{ "@>", "list_has_all" },  .{ "<@", "\x00within" },
            };
            inline for (operators) |op| {
                if (try p.accept(op[0])) {
                    const other_ = try p.sum();
                    const call_ = if (op[1][0] == 0) try p.callOf("list_has_all", &.{ other_, left }) else try p.callOf(op[1], &.{ left, other_ });
                    left = try p.negateIf(op[0][0] == '!', call_);
                    break;
                }
            } else {
                const not = p.at("!~~") or p.at("!~~*");
                const any_case = p.at("~~*") or p.at("!~~*");
                if (!not and !any_case and !p.at("~~")) return left;
                left = try p.negateIf(not, try p.like(left, any_case));
            }
        }
        return left;
    }

    fn comparison(p: *Parser) Error!*const Expr {
        var left = try p.others();
        var compared = false;
        while (true) {
            // Only IS binds less than a comparison.
            if (compared and !p.at("is") and !p.at("isnull") and !p.at("notnull")) return left;
            if (try p.accept("is")) {
                const not = try p.accept("not");
                if (try p.accept("distinct")) {
                    try p.expect("from");
                    left = try p.negateIf(!not, try p.same(left, try p.others()));
                } else if (p.at("true") or p.at("false")) {
                    const wanted = try p.primary();
                    left = try p.negateIf(not, try p.same(left, wanted));
                } else {
                    if (!try p.accept("unknown")) try p.expect("null");
                    left = try p.negateIf(not, try p.new(.{ .is_null = left }));
                }
                continue;
            }
            if (p.at("isnull") or p.at("notnull")) {
                const missing = p.at("isnull");
                try p.advance();
                left = try p.negateIf(!missing, try p.new(.{ .is_null = left }));
                continue;
            }
            const not = try p.accept("not");
            if (not and try p.accept("null")) {
                left = try p.new(.{ .not = try p.new(.{ .is_null = left }) });
                continue;
            }
            if (try p.accept("between")) {
                const symmetric = try p.accept("symmetric");
                const low = try p.others();
                try p.expect("and");
                const high = try p.others();
                left = if (symmetric)
                    try p.new(.{ .between = .{ .value = left, .low = try p.callOf("least", &.{ low, high }), .high = try p.callOf("greatest", &.{ low, high }) } })
                else
                    try p.new(.{ .between = .{ .value = left, .low = low, .high = high } });
            } else if (p.at("like") or p.at("ilike")) {
                left = try p.like(left, p.at("ilike"));
            } else if (try p.accept("glob")) {
                left = try p.callOf("glob", &.{ left, try p.others() });
            } else if (try p.accept("similar")) {
                try p.expect("to");
                left = try p.callOf("regexp_full_match", &.{ left, try p.others() });
            } else if (p.at("in") and !p.follows('(')) {
                try p.advance();
                left = try p.callOf("list_contains", &.{ try p.others(), left });
            } else if (try p.accept("in")) {
                try p.expect("(");
                if (p.startsSelect()) {
                    const query = try p.asTable(try p.select());
                    left = if (rowOf(left)) |row| try p.rowInQuery(row, query) else try p.new(.{ .in_query = .{ .value = left, .query = query } });
                } else if (rowOf(left)) |row| {
                    var any: ?*const Expr = null;
                    while (true) {
                        const one = rowOf(try p.expr()) orelse return p.unexpected("a row of values");
                        const equal_ = try p.sameRow(row, one);
                        any = if (any) |x| try p.binary(.@"or", x, equal_) else equal_;
                        if (!try p.accept(",")) break;
                    }
                    left = any.?;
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
                const found: ?BinaryOp = inline for (ops) |o| {
                    if (try p.accept(o[0])) break @as(BinaryOp, o[1]);
                } else null;
                if (found) |op| {
                    if (p.at("any") or p.at("some") or p.at("all")) {
                        const all_ = p.at("all");
                        try p.advance();
                        try p.expect("(");
                        if (!p.startsSelect()) {
                            if (all_ or op != .eq) return p.unexpected("a subquery");
                            const list = try p.expr();
                            try p.expect(")");
                            return p.callOf("list_contains", &.{ list, left });
                        }
                        const query = try p.asTable(try p.select());
                        try p.expect(")");
                        return p.quantified(op, left, query, all_);
                    }
                    var right = try p.others();
                    compared = true;
                    try p.collateBoth(&left, &right);
                    const row = rowOf(left) orelse {
                        left = try p.binary(op, left, right);
                        continue;
                    };
                    const other_ = rowOf(right) orelse return p.unexpected("a row of values");
                    left = switch (op) {
                        .eq, .ne => try p.negateIf(op == .ne, try p.sameRow(row, other_)),
                        .lt, .ge => try p.negateIf(op == .ge, try p.rowBefore(row, other_)),
                        else => try p.negateIf(op == .le, try p.rowBefore(other_, row)),
                    };
                    continue;
                }
                return left;
            }
            left = try p.negateIf(not, left);
        }
    }

    fn rowOf(e: *const Expr) ?[]const *const Expr {
        return if (e.* == .call and std.mem.eql(u8, e.call.name, "row")) e.call.args else null;
    }

    /// Whether one row comes before the other by their first different values. NULL is the largest.
    fn rowBefore(p: *Parser, a: []const *const Expr, b: []const *const Expr) Error!*const Expr {
        if (a.len != b.len) return p.diag.fail("both rows need the same number of values", .{});
        var result: ?*const Expr = null;
        var i = a.len;
        while (i > 0) {
            i -= 1;
            const last = try p.binary(.@"and", try p.new(.{ .not = try p.new(.{ .is_null = a[i] }) }), try p.new(.{ .is_null = b[i] }));
            const less = try p.callOf("coalesce", &.{ try p.binary(.lt, a[i], b[i]), last });
            result = if (result) |rest| try p.binary(.@"or", less, try p.binary(.@"and", try p.same(a[i], b[i]), rest)) else less;
        }
        return result.?;
    }

    /// x COLLATE NOCASE.NOACCENT. Nothing changes until the text is compared or sorted.
    fn collated(p: *Parser, e: *const Expr) Error!*const Expr {
        const at_ = p.token.text;
        var how = e;
        while (true) {
            const name = try p.identifier();
            const f: ?[]const u8 = for ([_]struct { []const u8, ?[]const u8 }{ .{ "nocase", "lower" }, .{ "noaccent", "strip_accents" }, .{ "binary", null }, .{ "c", null }, .{ "posix", null } }) |x| {
                if (std.ascii.eqlIgnoreCase(name, x[0])) break x[1];
            } else return p.diag.failAt(at_, "the collation {s} is not supported yet", .{name});
            if (f) |x| how = try p.callOf(x, &.{how});
            if (!try p.accept(".")) break;
        }
        return p.callOf(collate, &.{ e, how });
    }

    fn collationOf(e: *const Expr) ?*const Expr {
        return if (e.* == .call and e.call.name.ptr == collate.ptr) e.call.args[1] else null;
    }

    /// What is sorted for an expression.
    fn sortedBy(e: *const Expr) *const Expr {
        return collationOf(e) orelse e;
    }

    /// If one side has a collation, both are compared by it.
    fn collateBoth(p: *Parser, left: **const Expr, right: **const Expr) Error!void {
        const l = collationOf(left.*);
        const r = collationOf(right.*);
        if (l == null and r == null) return;
        const how = if (l != null) left.*.call.args else right.*.call.args;
        left.* = l orelse try p.recollate(how[1], how[0], left.*);
        right.* = r orelse try p.recollate(how[1], how[0], right.*);
    }

    /// What `how` does with `of`, done with another expression.
    fn recollate(p: *Parser, how: *const Expr, of: *const Expr, e: *const Expr) Error!*const Expr {
        if (how == of) return e;
        return p.callOf(how.call.name, &.{try p.recollate(how.call.args[0], of, e)});
    }

    /// Inside of rows, NULL equals NULL.
    fn sameRow(p: *Parser, a: []const *const Expr, b: []const *const Expr) Error!*const Expr {
        if (a.len != b.len) return p.diag.fail("both rows need the same number of values", .{});
        var result: ?*const Expr = null;
        for (a, b) |x, y| {
            const constant = y.* == .number or y.* == .string or y.* == .date;
            // Without NULLs on one side, the plain comparison is enough, and false for them.
            const one = if (constant) try p.callOf("coalesce", &.{ try p.binary(.eq, x, y), try p.new(.{ .boolean = false }) }) else try p.same(x, y);
            result = if (result) |before| try p.binary(.@"and", before, one) else one;
        }
        return result.?;
    }

    /// (a, b) IN (SELECT ...) looks for a row with the same values.
    fn rowInQuery(p: *Parser, row: []const *const Expr, query: *const Select) Error!*const Expr {
        const names = try p.arena.alloc([]const u8, row.len);
        const as = try p.invent();
        var on: ?*const Expr = null;
        for (names, row) |*name, e| {
            name.* = try p.invent();
            const own = try p.new(.{ .column = .{ .table = as, .name = name.* } });
            const both = try p.binary(.eq, e, own);
            on = if (on) |x| try p.binary(.@"and", x, both) else both;
        }
        const from = try p.arena.create(From);
        from.* = .{ .query = .{ .select = query, .alias = as, .columns = names } };
        const inner = try p.arena.create(Select);
        inner.* = .{
            .items = try p.arena.dupe(SelectItem, &.{.{ .expr = .{ .expr = try p.new(.{ .number = .{ .value = 1, .scale = 0 } }), .name = "", .named = false } }}),
            .from = try p.arena.dupe(*const From, &.{from}),
            .where = on,
        };
        return p.callOf(row_in, &.{ try p.new(.{ .exists = inner }), try p.callOf("row", row) });
    }

    fn invent(p: *Parser) Error![]const u8 {
        p.invented += 1;
        return std.fmt.allocPrint(p.arena, "\x00{d}", .{p.invented});
    }

    /// `x > ALL (SELECT ...)` and the like, from the largest or smallest value.
    fn quantified(p: *Parser, op: BinaryOp, x: *const Expr, query: *const Select, all_: bool) Error!*const Expr {
        if (!all_ and op == .eq) return p.new(.{ .in_query = .{ .value = x, .query = query } });
        if (all_ and op == .ne) return p.new(.{ .not = try p.new(.{ .in_query = .{ .value = x, .query = query } }) });
        const more = op == .gt or op == .ge;
        // All are equal to x if the smallest and the largest are.
        const both_ends = op == .eq or op == .ne;
        const name = try p.invent();
        const from = try p.arena.create(From);
        from.* = .{ .query = .{ .select = query, .alias = name, .columns = try p.arena.dupe([]const u8, &.{name}) } };
        const column = try p.new(.{ .column = .{ .name = name } });
        const facts = [4]Expr{
            .{ .aggregate = .{ .func = if (more == all_) .max else .min, .arg = column } },
            .{ .aggregate = .{ .func = .count, .arg = null } },
            .{ .aggregate = .{ .func = .count, .arg = column } },
            .{ .aggregate = .{ .func = if (more == all_) .min else .max, .arg = column } },
        };
        var values: [4]*const Expr = undefined;
        for (values[0..if (both_ends) 4 else 3], facts[0..if (both_ends) 4 else 3]) |*to, fact| {
            const one = try p.arena.create(Select);
            one.* = .{
                .items = try p.arena.dupe(SelectItem, &.{.{ .expr = .{ .expr = try p.new(fact), .name = "", .named = false } }}),
                .from = try p.arena.dupe(*const From, &.{from}),
            };
            to.* = try p.new(.{ .scalar = one });
        }
        const zero = try p.new(.{ .number = .{ .value = 0, .scale = 0 } });
        var holds = try p.binary(op, x, values[0]);
        if (both_ends) holds = try p.binary(if (all_) .@"and" else .@"or", holds, try p.binary(op, x, values[3]));
        const branches = try p.arena.dupe(Expr.Branch, &.{
            .{ .condition = try p.binary(.eq, values[1], zero), .value = try p.new(.{ .boolean = all_ }) },
            .{ .condition = try p.negateIf(all_, holds), .value = try p.new(.{ .boolean = !all_ }) },
            .{ .condition = try p.binary(.gt, values[1], values[2]), .value = try p.new(.null) },
        });
        return p.new(.{ .case = .{ .operand = null, .branches = branches, .otherwise = holds } });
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
            } else if (p.at("->") or p.at("->>")) {
                const name = if (p.at("->")) "json_extract" else "json_extract_string";
                try p.advance();
                left = try p.new(.{ .call = .{ .name = name, .args = try p.arena.dupe(*const Expr, &.{ left, try p.product() }) } });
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
        if (p.at("~") or p.at("@")) {
            const name: []const u8 = if (p.at("~")) "bits_not" else "abs";
            try p.nest();
            defer p.depth -= 1;
            try p.advance();
            return p.callOf(name, &.{try p.postfix()});
        }
        if (p.at("-") or p.at("+")) {
            const minus = p.at("-");
            try p.nest();
            defer p.depth -= 1;
            try p.advance();
            const value = try p.postfix();
            return if (minus) p.binary(.sub, try p.new(.{ .number = .{ .value = 0, .scale = 0 } }), value) else value;
        }
        var e = try p.primary();
        while (true) {
            if (try p.accept("::")) {
                const t = try p.typeName();
                e = if (t.kind == .date and e.* == .string) try p.date(e.string) else try p.new(.{ .cast = .{ .value = e, .type = t } });
            } else if (p.at("collate")) {
                try p.advance();
                e = try p.collated(e);
            } else if (try p.accept("!")) {
                e = try p.callOf("factorial", &.{e});
            } else if (p.at("at") and p.nextIs("time")) {
                try p.advance();
                try p.advance();
                try p.expect("zone");
                e = try p.callOf("timezone", &.{ try p.primary(), e });
            } else if (p.at("[")) {
                e = try p.partOf(e);
            } else if (try p.accept(".")) {
                if (p.follows('(')) {
                    e = try p.methodOf(e);
                    continue;
                }
                e = try p.callOf("struct_extract", &.{ e, try p.new(.{ .string = try p.identifier() }) });
            } else return e;
        }
    }

    /// x.f(y) is f(x, y).
    fn methodOf(p: *Parser, of: *const Expr) Error!*const Expr {
        try p.nest();
        defer p.depth -= 1;
        const name = try p.identifier();
        try p.expect("(");
        if (aggregate.find(name) != null or std.meta.stringToEnum(window.Function, name) != null) return p.diag.failAt(name, "{s} is not supported after a point", .{name});
        p.receiver = of;
        const e = try p.call(name);
        try p.expect(")");
        return e;
    }

    /// x[1] or x[1:2].
    fn partOf(p: *Parser, of: *const Expr) Error!*const Expr {
        try p.nest();
        defer p.depth -= 1;
        try p.expect("[");
        const first = if (p.at(":")) try p.new(.{ .number = .{ .value = std.math.minInt(i64), .scale = 0 } }) else try p.expr();
        if (try p.accept("]")) return p.callOf("list_extract", &.{ of, first });
        try p.expect(":");
        const minus = p.at("-") and p.follows(':');
        if (minus) try p.advance();
        const last = if (minus or p.at("]") or p.at(":")) try p.new(.{ .number = .{ .value = std.math.maxInt(i64), .scale = 0 } }) else try p.expr();
        const step = if (try p.accept(":")) try p.expr() else null;
        try p.expect("]");
        return if (step) |s| p.callOf("list_slice", &.{ of, first, last, s }) else p.callOf("list_slice", &.{ of, first, last });
    }

    /// {'a': 1, b: 2}
    fn record(p: *Parser) Error!*const Expr {
        try p.nest();
        defer p.depth -= 1;
        try p.expect("{");
        var args: std.ArrayList(*const Expr) = .empty;
        while (true) {
            const name = if (p.token.tag == .string) try p.string() else try p.identifier();
            try p.expect(":");
            try args.appendSlice(p.arena, &.{ try p.new(.{ .string = name }), try p.expr() });
            if (!try p.accept(",")) break;
        }
        try p.expect("}");
        return p.callOf("struct_pack", args.items);
    }

    /// The part of a map after its name: {k: v}
    fn mapOf(p: *Parser) Error!*const Expr {
        try p.nest();
        defer p.depth -= 1;
        try p.expect("{");
        var keys: std.ArrayList(*const Expr) = .empty;
        var values: std.ArrayList(*const Expr) = .empty;
        while (!p.at("}")) {
            try keys.append(p.arena, try p.expr());
            try p.expect(":");
            try values.append(p.arena, try p.expr());
            if (!try p.accept(",")) break;
        }
        try p.expect("}");
        return p.callOf("map", &.{ try p.callOf("list_value", keys.items), try p.callOf("list_value", values.items) });
    }

    /// ARRAY(SELECT x ...) after the parenthesis: a list of all values.
    fn arrayOf(p: *Parser) Error!*const Expr {
        const query = try p.asTable(try p.select());
        try p.expect(")");
        const name = try p.invent();
        const from = try p.arena.create(From);
        from.* = .{ .query = .{ .select = query, .alias = name, .columns = try p.arena.dupe([]const u8, &.{name}) } };
        const all_ = try p.new(.{ .aggregate = .{ .func = .other, .arg = null, .more = try p.other("list", &.{try p.new(.{ .column = .{ .name = name } })}, false) } });
        const result = try p.arena.create(Select);
        result.* = .{
            .items = try p.arena.dupe(SelectItem, &.{.{ .expr = .{ .expr = try p.callOf("coalesce", &.{ all_, try p.callOf("list_value", &.{}) }), .name = "", .named = false } }}),
            .from = try p.arena.dupe(*const From, &.{from}),
        };
        return p.new(.{ .scalar = result });
    }

    /// A query that gives several rows for one of its own can only be read like a table.
    fn asTable(p: *Parser, q: *const Select) Error!*const Select {
        for (q.items) |*item| {
            var i: usize = 0;
            while (item.part(i)) |e| : (i += 1) if (hasUnnest(e)) {
                const from = try p.arena.create(From);
                from.* = .{ .query = .{ .select = q, .alias = "", .columns = &.{} } };
                const result = try p.arena.create(Select);
                result.* = .{ .items = try p.arena.dupe(SelectItem, &.{.{ .star = null }}), .from = try p.arena.dupe(*const From, &.{from}) };
                return result;
            };
        }
        return q;
    }

    fn primary(p: *Parser) Error!*const Expr {
        if (p.at("{")) return p.record();
        if (p.at("[")) {
            try p.nest();
            defer p.depth -= 1;
            try p.advance();
            var items: std.ArrayList(*const Expr) = .empty;
            const start = p.*;
            while (!p.at("]")) {
                try items.append(p.arena, try p.expr());
                if (items.items.len == 1 and p.at("for")) return p.comprehension(start);
                if (!try p.accept(",")) break;
            }
            try p.expect("]");
            return p.callOf("list_value", items.items);
        }
        if (try p.accept("(")) {
            if (p.startsSelect()) {
                const query = try p.asTable(try p.select());
                try p.expect(")");
                return p.new(.{ .scalar = query });
            }
            const inner = try p.expr();
            if (p.at(",")) {
                var values: std.ArrayList(*const Expr) = .empty;
                try values.append(p.arena, inner);
                while (try p.accept(",")) try values.append(p.arena, try p.expr());
                try p.expect(")");
                return p.callOf("row", values.items);
            }
            try p.expect(")");
            return inner;
        }
        switch (p.token.tag) {
            .number => {
                const written = p.token.text;
                try p.advance();
                const text = if (std.mem.indexOfScalar(u8, written, '_') == null) written else try std.mem.replaceOwned(u8, p.arena, written, "_", "");
                if (std.mem.indexOfAny(u8, text, "eE") != null) return p.new(.{ .double = std.fmt.parseFloat(f64, text) catch
                    return p.diag.fail("the number {s} is not supported", .{text}) });
                const parsed = table.parseDecimal(text) orelse {
                    // Too large for 64 bits.
                    const point = std.mem.indexOfScalar(u8, text, '.');
                    const digits = text.len - @intFromBool(point != null);
                    if (point != null and digits > 38) return p.diag.fail("the number {s} is not supported", .{text});
                    if (point == null and boxed.parseWide(text, 0) == null) {
                        const large: table.Type = if (std.fmt.parseInt(u128, text, 10)) |_| .unsigned_huge else |_| .{ .kind = .varchar, .form = .big };
                        return p.new(.{ .cast = .{ .value = try p.new(.{ .string = text }), .type = large } });
                    }
                    const t: table.Type = if (point) |at_| .{ .kind = .varchar, .form = .wide, .precision = @intCast(digits), .scale = @intCast(text.len - at_ - 1) } else .huge;
                    return p.new(.{ .cast = .{ .value = try p.new(.{ .string = text }), .type = t } });
                };
                return p.new(.{ .number = .{ .value = parsed.value, .scale = parsed.scale } });
            },
            .string => return p.new(.{ .string = try p.string() }),
            .quoted => {
                const name = try p.identifier();
                if (!p.at("(")) if (p.lambdaParameter(name)) |e| return e;
                if (!p.at(".")) if (try p.paramNamed(name)) |e| return e;
                return p.columnOf(name);
            },
            .word => {
                if (try p.accept("case")) return p.case();
                if (try p.accept("null")) return p.new(.null);
                if (try p.accept("true")) return p.new(.{ .boolean = true });
                if (try p.accept("false")) return p.new(.{ .boolean = false });
                const name = try p.identifier();
                if (!p.at("(")) if (p.lambdaParameter(name)) |e| return e;
                if (p.at("{") and std.ascii.eqlIgnoreCase(name, "map")) return p.mapOf();
                if (p.at("(") and std.ascii.eqlIgnoreCase(name, "array")) {
                    const start = p.*;
                    try p.advance();
                    if (p.startsSelect()) return p.arrayOf();
                    p.* = start;
                }
                if (!p.at("(") and !p.at(".")) if (try p.paramNamed(name)) |e| return e;
                if (p.defaults and !p.at("(") and !p.at(".") and std.ascii.eqlIgnoreCase(name, "default")) return p.callOf(default_value, &.{});
                if (p.at("(") and std.ascii.eqlIgnoreCase(name, "getvariable")) {
                    try p.expect("(");
                    const of = try p.string();
                    try p.expect(")");
                    const found = if (p.definitions) |d| d.find(.variable, of) else null;
                    const v = found orelse return p.new(.null);
                    const text = if (v.missing) try p.new(.null) else try p.new(.{ .string = v.text });
                    return p.new(.{ .cast = .{ .value = text, .type = v.type } });
                }
                const called = try p.macroNamed(name) orelse if (!p.at("(")) null else if (p.definitions) |d| d.find(.macro, name) else null;
                if (called) |what| {
                    try p.nest();
                    defer p.depth -= 1;
                    const called_with = try p.arguments(what);
                    var inner = try p.within(called_with.text, called_with.params);
                    const e = try inner.expr();
                    try p.after(&inner);
                    return e;
                }
                if (p.token.tag == .string and std.ascii.eqlIgnoreCase(name, "date")) return p.date(try p.string());
                if (p.token.tag == .string and std.ascii.eqlIgnoreCase(name, "timestamp")) {
                    const text = try p.string();
                    return p.new(.{ .timestamp = table.readTimestamp(text) orelse return p.diag.fail("'{s}' is not a timestamp", .{text}) });
                }
                if (p.token.tag == .string) if (literalType(name)) |t| return p.new(.{ .cast = .{ .value = try p.new(.{ .string = try p.string() }), .type = t } });
                if (std.ascii.eqlIgnoreCase(name, "interval")) {
                    if (p.token.tag == .string or p.token.tag == .number) return p.interval();
                    // INTERVAL (n) MINUTE
                    if (p.at("(") or (p.token.tag == .word and !isReserved(p.token.text))) {
                        const amount = try p.primary();
                        if (p.token.tag != .word) return p.unexpected("a unit such as DAY or MONTH");
                        const unit = unitWord(p.token.text) orelse unitWord(p.token.text[0 .. p.token.text.len - 1]) orelse return p.unexpected("a unit such as DAY or MONTH");
                        try p.advance();
                        return p.callOf(switch (unit) {
                            .century => "to_centuries",
                            .millennium => "to_millennia",
                            else => try std.fmt.allocPrint(p.arena, "to_{s}s", .{@tagName(unit)}),
                        }, &.{amount});
                    }
                }
                if (!try p.accept("(")) return p.columnOf(name);
                var e = try p.call(name);
                try p.expect(")");
                if (p.definitions) |d| if (d.home != null and e.* == .call and e.call.args.len == 1 and e.call.args[0].* == .string and (std.ascii.eqlIgnoreCase(name, "nextval") or std.ascii.eqlIgnoreCase(name, "currval"))) {
                    if (d.find(.sequence, e.call.args[0].string)) |x| e = try p.callOf(name, &.{try p.new(.{ .string = try Definitions.full(p.arena, x.store, x.name) })});
                };
                return p.afterCall(name, e);
            },
            else => if (p.at("?") or p.at("$")) return p.mark() else return p.unexpected("an expression"),
        }
    }

    /// FILTER and OVER.
    fn afterCall(p: *Parser, name: []const u8, call_: *const Expr) Error!*const Expr {
        var e = call_;
        if (e.* == .aggregate and try p.accept("within")) {
            // percentile_cont(0.5) WITHIN GROUP (ORDER BY x)
            try p.expect("group");
            try p.expect("(");
            const order = try p.orderBy();
            try p.expect(")");
            const more = try p.arena.create(Expr.More);
            if (e.aggregate.more == null or order.len != 1) return p.diag.failAt(name, "{s} needs one ORDER BY in WITHIN GROUP", .{name});
            more.* = e.aggregate.more.?.*;
            // What was read as the value is which quantile.
            if (more.args.len > 0) more.constant = more.args[0];
            more.args = try p.arena.dupe(*const Expr, &.{order[0].expr});
            more.descending = order[0].descending;
            e = try p.new(.{ .aggregate = .{ .func = .other, .arg = null, .more = more } });
        }
        if (e.* == .aggregate and try p.accept("filter")) {
            try p.expect("(");
            _ = try p.accept("where");
            const condition = try p.expr();
            try p.expect(")");
            e = try filtered(p.arena, e, condition);
        }
        const ignore_nulls = p.ignore_nulls or try p.ignores();
        p.ignore_nulls = false;
        if ((ignore_nulls or p.inner_order.len > 0) and !p.at("over")) return p.unexpected("OVER");
        if (!try p.accept("over")) return e;
        const inner_order = p.inner_order;
        p.inner_order = &.{};
        const over_ = if (try p.accept("(")) own: {
            const o = try p.over();
            if (o.base.len > 0) try p.named.append(p.arena, .{ .name = o.base, .over = o });
            break :own o;
        } else named: {
            const o = try p.arena.create(Over);
            o.* = .{};
            try p.named.append(p.arena, .{ .name = try p.identifier(), .over = o });
            break :named o;
        };
        switch (e.*) {
            .aggregate => |a| {
                const ordered = if (a.more) |m| m.order.len > 0 else false;
                const func: window.Function = if (a.distinct or ordered or over_.frame.exclude != .none) .other else std.meta.stringToEnum(window.Function, @tagName(a.func)) orelse .other;
                if (func != .other) return p.new(.{ .window = .{ .func = func, .args = if (a.arg) |x| try p.arena.dupe(*const Expr, &.{x}) else &.{}, .over = over_ } });
                const more = a.more orelse try p.other(@tagName(a.func), if (a.arg) |x| &.{x} else &.{}, a.distinct);
                return p.new(.{ .window = .{ .func = .other, .args = &.{}, .over = over_, .more = more } });
            },
            .call => |c| for (std.enums.values(window.Function)) |f| if (f != .other and std.ascii.eqlIgnoreCase(c.name, @tagName(f))) {
                return p.new(.{ .window = .{ .func = f, .args = c.args, .over = over_, .ignore_nulls = ignore_nulls, .order = inner_order } });
            },
            else => {},
        }
        return p.diag.fail("the window function {s} is not supported", .{name});
    }

    fn ignores(p: *Parser) Error!bool {
        if (!try p.accept("ignore")) return false;
        try p.expect("nulls");
        return true;
    }

    /// CASE WHEN condition THEN value END
    fn when(p: *Parser, condition: *const Expr, value: *const Expr) Error!*const Expr {
        const branches = try p.arena.dupe(Expr.Branch, &.{.{ .condition = condition, .value = value }});
        return p.new(.{ .case = .{ .operand = null, .branches = branches, .otherwise = null } });
    }

    fn other(p: *Parser, name: []const u8, args: []const *const Expr, distinct: bool) Error!*const Expr.More {
        const more = try p.arena.create(Expr.More);
        more.* = .{ .function = aggregate.find(name).?, .args = try p.arena.dupe(*const Expr, args), .distinct = distinct };
        return more;
    }

    /// The arguments of an aggregate that is one of `aggregate.list`.
    fn otherAggregate(p: *Parser, name: []const u8, function: usize) Error!*const Expr {
        var f = &aggregate.list[function];
        const more = try p.arena.create(Expr.More);
        more.* = .{ .function = function, .args = &.{}, .distinct = try p.accept("distinct") };
        var args: std.ArrayList(*const Expr) = .empty;
        if (!p.at(")")) while (true) {
            try args.append(p.arena, try p.expr());
            if (!try p.accept(",")) break;
        };
        more.order = try p.orderBy();
        if (f.constant == .fraction and more.order.len > 0) {
            more.descending = more.order[0].descending;
            more.order = &.{};
        }
        // The third argument of arg_max says how many.
        if (args.items.len == 3) for ([_][]const u8{ "arg_max", "arg_min" }) |x| if (std.mem.eql(u8, f.name, x)) {
            more.function = aggregate.find(if (std.mem.eql(u8, x, "arg_max")) "\x00arg_max" else "\x00arg_min").?;
            f = &aggregate.list[more.function];
            break;
        };
        // Without the constant or without the value if WITHIN GROUP follows.
        const least = if (f.constant == .fraction or std.ascii.eqlIgnoreCase(f.name, "mode")) 0 else f.args;
        const most = f.args + @intFromBool(f.constant != .none);
        if (args.items.len < least or args.items.len > most) return p.diag.failAt(name, "{s} does not take {d} values", .{ name, args.items.len });
        more.args = args.items[0..@min(args.items.len, f.args)];
        if (args.items.len > f.args) more.constant = args.items[f.args];
        return p.new(.{ .aggregate = .{ .func = .other, .arg = null, .more = more } });
    }

    /// Adds what the window has from the one that it is based on.
    fn baseWindow(p: *Parser, o: *Over, defined: []const Named) Error!void {
        const base = for (defined) |d| {
            if (std.ascii.eqlIgnoreCase(d.name, o.base)) break d.over;
        } else return p.diag.fail("there is no window {s}", .{o.base});
        if (base.framed) return p.diag.failAt(o.base, "the window {s} has a frame, so others cannot add to it", .{o.base});
        if (o.partition.len == 0) o.partition = base.partition;
        if (o.order.len == 0) o.order = base.order;
        if (!o.framed) o.frame.end.kind = if (o.order.len == 0) .end else .current;
        o.base = "";
    }

    /// What stands between the parentheses after OVER, and the closing one.
    fn over(p: *Parser) Error!*Over {
        var result: Over = .{};
        const starts = for ([_][]const u8{ "partition", "order", "rows", "range", "groups" }) |word| {
            if (p.at(word)) break true;
        } else false;
        if (p.token.tag == .quoted or (p.token.tag == .word and !starts)) result.base = try p.identifier();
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
            result.framed = true;
            const both = try p.accept("between");
            result.frame.start = try p.bound();
            if (both) try p.expect("and");
            result.frame.end = if (both) try p.bound() else .{ .kind = .current };
            if (try p.accept("exclude")) {
                result.frame.exclude = if (try p.accept("current")) .current else if (try p.accept("group")) .group else if (try p.accept("ties")) .ties else .none;
                if (result.frame.exclude == .current) try p.expect("row");
                if (result.frame.exclude == .none) {
                    try p.expect("no");
                    try p.expect("others");
                }
            }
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
            const everything = p.token.tag == .word and try p.accept("all");
            var item: OrderItem = .{ .expr = if (everything) try p.new(.{ .number = .{ .value = 1, .scale = 0 } }) else try p.expr(), .all = everything };
            item.expr = sortedBy(item.expr);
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
        if (try p.accept(".")) {
            if (p.follows('(')) return p.methodOf(try p.new(.{ .column = .{ .name = name } }));
            return p.new(.{ .column = .{ .table = name, .name = try p.identifier() } });
        }
        return p.new(.{ .column = .{ .name = name } });
    }

    fn date(p: *Parser, text: []const u8) Error!*const Expr {
        return p.new(.{ .date = table.readDate(text) orelse return p.diag.fail("'{s}' is not a date", .{text}) });
    }

    /// The types of literals such as TIME '12:30'.
    fn literalType(name: []const u8) ?table.Type {
        inline for (.{ .{ "timestamptz", table.Type{ .kind = .timestamp, .form = .zoned } }, .{ "time", table.Type{ .kind = .time } }, .{ "hugeint", table.Type.huge }, .{ "blob", table.Type{ .kind = .varchar, .form = .blob } }, .{ "uuid", table.Type{ .kind = .varchar, .form = .uuid } }, .{ "float", table.Type{ .kind = .double, .bits = 32 } }, .{ "real", table.Type{ .kind = .double, .bits = 32 } }, .{ "double", table.Type{ .kind = .double } }, .{ "integer", table.Type{ .kind = .bigint, .bits = 32 } }, .{ "bigint", table.Type{ .kind = .bigint } }, .{ "varchar", table.Type{ .kind = .varchar } }, .{ "timetz", table.Type{ .kind = .varchar, .form = .clock } }, .{ "json", table.Type{ .kind = .varchar, .form = .json } }, .{ "timestamp_ns", table.Type{ .kind = .varchar, .form = .nanos } }, .{ "timestamp_s", table.Type.of_seconds }, .{ "timestamp_ms", table.Type.of_millis }, .{ "timestamp_us", table.Type{ .kind = .timestamp } }, .{ "ubigint", table.Type.unsigned }, .{ "uhugeint", table.Type.unsigned_huge }, .{ "bignum", table.Type{ .kind = .varchar, .form = .big } } }) |known|
            if (std.ascii.eqlIgnoreCase(name, known[0])) return known[1];
        return null;
    }

    fn interval(p: *Parser) Error!*const Expr {
        const text = if (p.token.tag == .string) try p.string() else text: {
            const t = p.token.text;
            try p.advance();
            break :text t;
        };
        if (p.token.tag != .word or unitWord(p.token.text) == null) if (boxed.parseInterval(text)) |x| if (@abs(x.months) <= 1_200_000 and @abs(x.days) <= table.max_days)
            return p.new(.{ .interval = .{ .months = x.months, .days = x.days, .micros = x.micros } });
        var parts = std.mem.tokenizeScalar(u8, text, ' ');
        var result: @FieldType(Expr, "interval") = .{ .months = 0, .days = 0 };
        var number = parts.next();
        if (number == null) return p.diag.fail("the interval '{s}' is not supported", .{text});
        while (number) |word| : (number = parts.next()) {
            const exact = boxed.parseWide(word, 6);
            if (exact == null or @abs(exact.?) > std.math.maxInt(i32) * 1_000_000) return p.diag.fail("the interval '{s}' is not supported", .{text});
            // Only seconds and what is below them can have a fraction, as in DuckDB.
            const n: i64 = @intCast(@divTrunc(exact.?, 1_000_000));
            const unit = parts.next() orelse unit: {
                if (p.token.tag != .word) return p.unexpected("a unit such as DAY or MONTH");
                const name = p.token.text;
                try p.advance();
                break :unit name;
            };
            const u = table.TimeUnit.named(unit) orelse return p.diag.fail("intervals of {s} are not supported yet", .{unit});
            switch (u) {
                .day => result.days += n,
                .week => result.days += n * 7,
                .month => result.months += n,
                .quarter => result.months += n * 3,
                .year => result.months += n * 12,
                .decade, .century, .millennium => result.months += n * u.months().?,
                .second, .millisecond, .microsecond => result.micros += @intCast(@divTrunc(exact.? * u.micros().?, 1_000_000)),
                else => result.micros += n * u.micros().?,
            }
        }
        const micros = @as(i128, result.days) * table.day_micros + result.micros;
        if (@abs(micros) > table.max_days * table.day_micros or @abs(result.months) > 1_200_000)
            return p.diag.fail("an interval goes up to 100000 years", .{});
        return p.new(.{ .interval = result });
    }

    /// With or without an s at its end.
    fn unitWord(name: []const u8) ?table.TimeUnit {
        // Short names may be the ones of columns.
        return if (name.len > 3 or std.ascii.eqlIgnoreCase(name, "day")) table.TimeUnit.named(name) else null;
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
        if (p.receiver) |of| {
            p.receiver = null;
            var args: std.ArrayList(*const Expr) = .empty;
            try args.append(p.arena, of);
            while (!p.at(")")) {
                const own = p.at("lambda") and !p.follows(',') and !p.follows(')');
                try args.append(p.arena, if (own) try p.lambdaHere() else try p.expr());
                if (!try p.accept(",")) break;
            }
            return p.new(.{ .call = .{ .name = name, .args = args.items } });
        }
        if (is(name, "columns")) return p.columnsCall(name);
        if (is(name, "exists")) return p.new(.{ .exists = try p.asTable(try p.select()) });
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
            if (f == .count and (p.at(")") or try p.accept("*"))) return p.new(.{ .aggregate = .{ .func = f, .arg = null } });
            const distinct = try p.accept("distinct");
            const arg = try p.expr();
            if ((f == .min or f == .max) and try p.accept(",")) {
                const more = try p.arena.create(Expr.More);
                more.* = .{ .function = aggregate.find(if (f == .min) "\x00min" else "\x00max").?, .args = try p.arena.dupe(*const Expr, &.{arg}), .constant = try p.expr(), .distinct = distinct };
                return p.new(.{ .aggregate = .{ .func = .other, .arg = null, .more = more } });
            }
            // The result does not depend on the order.
            _ = try p.orderBy();
            return p.new(.{ .aggregate = .{ .func = f, .arg = arg, .distinct = distinct } });
        }
        if (is(name, "count_if") or is(name, "countif"))
            return p.new(.{ .aggregate = .{ .func = .count, .arg = try p.when(try p.expr(), try p.new(.{ .number = .{ .value = 1, .scale = 0 } })) } });
        if (is(name, "approx_count_distinct")) return p.new(.{ .aggregate = .{ .func = .count, .arg = try p.expr(), .distinct = true } });
        if (aggregate.find(name)) |f| return p.otherAggregate(name, f);
        if (is(name, "json_group_array") or is(name, "json_group_structure") or is(name, "json_group_object")) {
            var value = try p.expr();
            if (is(name, "json_group_object")) {
                try p.expect(",");
                value = try p.callOf("struct_pack", &.{ try p.new(.{ .string = "key" }), value, try p.new(.{ .string = "value" }), try p.expr() });
            }
            const list = try p.new(.{ .aggregate = .{ .func = .other, .arg = null, .more = try p.other("list", &.{value}, false) } });
            return p.callOf(if (is(name, "json_group_array")) "to_json" else name, &.{list});
        }
        if (is(name, "position")) {
            const wanted = try p.others();
            try p.expect("in");
            return p.callOf("strpos", &.{ try p.expr(), wanted });
        }
        if (is(name, "trim")) {
            // TRIM(LEADING 'x' FROM y)
            const side: []const u8 = if (try p.accept("leading")) "ltrim" else if (try p.accept("trailing")) "rtrim" else if (try p.accept("both")) "trim" else "";
            const first = if (side.len > 0 and p.at("from")) null else try p.expr();
            if (try p.accept("from")) {
                const text = try p.expr();
                return if (first) |f| p.callOf(if (side.len == 0) "trim" else side, &.{ text, f }) else p.callOf(side, &.{text});
            }
            if (side.len > 0) return p.unexpected("FROM");
            return if (try p.accept(",")) p.callOf(name, &.{ first.?, try p.expr() }) else p.callOf(name, &.{first.?});
        }
        if (is(name, "map") and p.at(")")) return p.callOf(name, &.{ try p.callOf("list_value", &.{}), try p.callOf("list_value", &.{}) });
        if (is(name, "struct_pack") or is(name, "union_value")) while (true) {
            // struct_pack(a := 1)
            const field = try p.identifier();
            if (!try p.assigns()) return p.unexpected(":=");
            try args.appendSlice(p.arena, &.{ try p.new(.{ .string = field }), try p.expr() });
            if (try p.accept(",")) continue;
            return p.callOf(name, args.items);
        };
        if (is(name, "overlay")) {
            // OVERLAY(x PLACING y FROM 2 FOR 3)
            try args.append(p.arena, try p.expr());
            if (try p.accept("placing")) {
                try args.append(p.arena, try p.expr());
                try p.expect("from");
                try args.append(p.arena, try p.expr());
                if (try p.accept("for")) try args.append(p.arena, try p.expr());
                return p.callOf(name, args.items);
            }
            while (try p.accept(",")) try args.append(p.arena, try p.expr());
            return p.callOf(name, args.items);
        }
        if (is(name, "alias") and !p.at(")")) {
            // What the value is called if it has no other name.
            const from = p.token.text;
            const arg = try p.expr();
            if (arg.* == .column) return p.new(.{ .string = arg.column.name });
            const text = from.ptr[0 .. @intFromPtr(p.token.text.ptr) - @intFromPtr(from.ptr)];
            return p.new(.{ .string = std.mem.trimEnd(u8, text, " \t\r\n") });
        }
        if (is(name, "generate_subscripts")) {
            // One row for each position.
            const list = try p.expr();
            try p.expect(",");
            const at_ = p.token.text;
            if (try p.unsigned() != 1) return p.diag.failAt(at_, "generate_subscripts only knows the first dimension", .{});
            const one = try p.new(.{ .number = .{ .value = 1, .scale = 0 } });
            return p.callOf("unnest", &.{try p.callOf("generate_series", &.{ one, try p.callOf("len", &.{list}) })});
        }
        if (is(name, "struct_insert") or is(name, "struct_update")) {
            try args.append(p.arena, try p.expr());
            while (try p.accept(",")) {
                const field = try p.identifier();
                if (!try p.assigns()) return p.unexpected(":=");
                try args.appendSlice(p.arena, &.{ try p.new(.{ .string = field }), try p.expr() });
            }
            return p.callOf(name, args.items);
        }
        if (!p.at(")") and !p.at("order")) while (true) {
            if (p.at("lambda") and !p.follows(',') and !p.follows(')')) {
                try args.append(p.arena, try p.lambdaHere());
                if (!try p.accept(",")) break;
                continue;
            }
            if (is(name, "unnest") and args.items.len == 1) {
                // unnest(x, recursive := true) or max_depth := 2
                const option = try p.identifier();
                if (!try p.assigns()) return p.unexpected(":=");
                const at_ = p.token.text;
                const value = try p.optionValue();
                const depth: i64 = if (is(option, "recursive")) (if (try p.truthOption(value, at_)) std.math.maxInt(i32) else 1) else if (is(option, "max_depth")) @intCast(try p.sizeOption(value, at_)) else return p.diag.failAt(option, "unnest does not know {s}", .{option});
                try args.append(p.arena, try p.new(.{ .number = .{ .value = depth, .scale = 0 } }));
                if (!try p.accept(",")) break;
                continue;
            }
            try args.append(p.arena, try p.expr());
            // substring(x FROM 1 FOR 2)
            if (is(name, "substring") and (try p.accept("from") or try p.accept("for"))) continue;
            if (!try p.accept(",")) break;
        };
        // Casts know how to give NULL.
        if (is(name, "try") and args.items.len == 1 and args.items[0].* == .cast) {
            var cast = args.items[0].cast;
            const plain = switch (cast.value.*) {
                .column, .string, .number, .null, .boolean => true,
                else => false,
            };
            if (plain and cast.strict) {
                cast.strict = false;
                return p.new(.{ .cast = cast });
            }
        }
        p.inner_order = try p.orderBy();
        p.ignore_nulls = try p.ignores();
        return p.new(.{ .call = .{ .name = name, .args = args.items } });
    }

    /// lambda x, i: x + i
    fn lambdaHere(p: *Parser) Error!*const Expr {
        try p.nest();
        defer p.depth -= 1;
        try p.expect("lambda");
        var names: std.ArrayList([]const u8) = .empty;
        while (true) {
            try names.append(p.arena, try p.identifier());
            if (!try p.accept(",")) break;
        }
        try p.expect(":");
        const outside = p.lambdas.items.len;
        const own = try p.parameters(names.items);
        const body = try p.expr();
        p.lambdas.shrinkRetainingCapacity(outside);
        return p.lambdaOf(body, own);
    }

    /// Gives names a meaning until `lambdas` shrinks again.
    fn parameters(p: *Parser, names: []const []const u8) Error![]const *const Expr {
        const own = try p.arena.alloc(*const Expr, names.len);
        for (own, names, 0..) |*to, name, i| {
            for (names[0..i]) |other_| if (std.ascii.eqlIgnoreCase(other_, name)) return p.diag.failAt(name, "the parameter {s} is there twice", .{name});
            to.* = try p.new(.{ .column = .{ .table = lambda, .name = try p.invent() } });
            try p.lambdas.append(p.arena, .{ .name = name, .expr = to.* });
        }
        return own;
    }

    fn lambdaOf(p: *Parser, body: *const Expr, own: []const *const Expr) Error!*const Expr {
        return p.callOf(lambda, try std.mem.concat(p.arena, *const Expr, &.{ &.{body}, own }));
    }

    fn lambdaParameter(p: *const Parser, name: []const u8) ?*const Expr {
        var i = p.lambdas.items.len;
        while (i > 0) {
            i -= 1;
            if (std.ascii.eqlIgnoreCase(p.lambdas.items[i].name, name)) return p.lambdas.items[i].expr;
        }
        return null;
    }

    /// [x + 1 FOR x, i IN list IF x > 2]. The value was read once already, to get to the names.
    fn comprehension(p: *Parser, start: Parser) Error!*const Expr {
        try p.expect("for");
        var names: std.ArrayList([]const u8) = .empty;
        while (true) {
            try names.append(p.arena, try p.identifier());
            if (!try p.accept(",")) break;
        }
        if (names.items.len > 2) return p.unexpected("IN");
        try p.expect("in");
        const list = try p.expr();
        const outside = p.lambdas.items.len;
        const own = try p.parameters(names.items);
        const condition = if (try p.accept("if")) try p.expr() else null;
        try p.expect("]");
        // Now the value, with its names.
        try p.grow(10);
        const after_ = p.*;
        p.source = start.source;
        p.pos = start.pos;
        p.token = start.token;
        const value = try p.expr();
        p.pos = after_.pos;
        p.token = after_.token;
        p.lambdas.shrinkRetainingCapacity(outside);
        const c = condition orelse return p.callOf("list_transform", &.{ list, try p.lambdaOf(value, own) });
        // Both are computed at once, since a position is one in the whole list.
        const pair = try p.callOf("struct_pack", &.{ try p.new(.{ .string = "keep" }), c, try p.new(.{ .string = "value" }), value });
        const one = try p.new(.{ .column = .{ .table = lambda, .name = try p.invent() } });
        const keep = try p.lambdaOf(try p.callOf("struct_extract", &.{ one, try p.new(.{ .string = "keep" }) }), &.{one});
        const take = try p.lambdaOf(try p.callOf("struct_extract", &.{ one, try p.new(.{ .string = "value" }) }), &.{one});
        const pairs = try p.callOf("list_transform", &.{ list, try p.lambdaOf(pair, own) });
        return p.callOf("list_transform", &.{ try p.callOf("list_filter", &.{ pairs, keep }), take });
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

    /// `t`, `schema.t`, `database.t` or `database.schema.t`. The schema main is left out of the name.
    fn tableName(p: *Parser) Error![]const u8 {
        return p.restOfName(try p.identifier());
    }

    fn restOfName(p: *Parser, first: []const u8) Error![]const u8 {
        if (!try p.accept(".")) return first;
        const second = try p.identifier();
        const is = std.ascii.eqlIgnoreCase;
        if (!try p.accept(".")) {
            if (!is(first, "main")) return p.qualified(first, second);
            const home = if (p.definitions) |d| d.home else null;
            if (home) |h| return Definitions.full(p.arena, h.store, second);
            // Without its schema, the name could mean something in the current one.
            return if (p.definitions) |d| (if (d.schemaNow().len > 0) try Definitions.full(p.arena, d.database.?.current, second) else second) else second;
        }
        const third = try p.identifier();
        return p.qualified(first, if (is(second, "main")) third else try p.qualified(second, third));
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
            while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == '.' or (s[end] == '_' and end + 1 < s.len and std.ascii.isDigit(s[end + 1])))) end += 1;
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
            // Longer ones come first.
            for ([_][]const u8{ "!~~*", "~~~", "!~~", "~~*", "->>", "&&", "@>", "<@", "<=", ">=", "<>", "!=", "||", "::", "//", "==", "**", "<<", ">>", "^@", "~~", "!~", "->", "=>" }) |word| {
                if (std.mem.startsWith(u8, s[start..], word)) {
                    end = start + word.len;
                    break;
                }
            }
            p.token = .{ .tag = .symbol, .text = s[start..end] };
        }
        p.pos = end;
    }
};
