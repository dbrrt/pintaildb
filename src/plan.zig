//! From syntax tree to pipelines.
//!
//! Planning and running take turns: subqueries and the small sides of joins run first, and what
//! comes after is planned with their real sizes. Every result between two steps is a table.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const sorting = @import("sort.zig");
const sql = @import("sql.zig");
const table = @import("table.zig");
const vector = @import("vector.zig");
const run = @import("run.zig");
const window = @import("window.zig");
const write = @import("write.zig");
const parquet = @import("parquet.zig");
const rewrite = @import("rewrite.zig").rewrite;
const Allocator = std.mem.Allocator;
const boxed = @import("boxed.zig");
const functions = @import("function.zig");
const formats = @import("format.zig");
const nesting = @import("list.zig");
const zoning = @import("zone.zig");
const storage = @import("store.zig");
const unicode = @import("unicode.zig");
const aggregation = @import("aggregate.zig");
const kinds = @import("kind.zig");
const documents = @import("document.zig");
const json = @import("json.zig");
const regex = @import("regex.zig");
const files = @import("files.zig");
const define = @import("define.zig");
const Error = sql.Error;
const Expr = sql.Expr;
const Node = vector.Node;
const NodeIndex = vector.NodeIndex;
const Strings = table.Strings;
const Table = table.Table;
const Type = table.Type;

const Set = u64;

fn single(relation: usize) Set {
    return @as(Set, 1) << @intCast(relation);
}

/// A file that a statement reads. The table is on `gpa`.
pub const File = struct {
    item: *const sql.From,
    /// The condition that some rows were left out for.
    where: ?*const Expr = null,
    table: Table,
    /// Open as long as columns can be read from it.
    parquet: []const *parquet.File = &.{},

    pub fn deinit(f: *File, gpa: Allocator) void {
        f.table.deinit(gpa);
        for (f.parquet) |p| p.close();
        gpa.free(f.parquet);
    }
};

pub const Engine = struct {
    gpa: Allocator,
    io: std.Io,
    /// What the statement has read. The caller frees them.
    files: *std.ArrayList(File),
    arena: Allocator,
    pool: *Pool,
    diag: *sql.Diagnostic,
    catalog: table.Catalog,
    /// Strings that repeat, and the same strings with codes that do not.
    twins: std.AutoHashMapUnmanaged(*const Strings, *const Strings) = .empty,
    /// While a step of WITH RECURSIVE runs, `arena` ends with the step, and this one does not.
    keep: ?Allocator = null,
    /// Set if every step should print its time.
    profile: ?std.Io = null,
    /// Sequences that a query can move on, and views that it can list.
    definitions: ?*define.Definitions = null,
    /// What WITH in front of a statement that changes a table defines.
    names: ?*const Names = null,
    zones: ?*zoning.Zones = null,
    /// Microseconds since 1970, once something asked for it.
    now: ?i64 = null,
    /// Results of subqueries in FROM, for others that say the same.
    shared: std.ArrayList(Shared) = .empty,
    /// What a subquery that is read at the moment can see around it.
    outer: ?*Outer = null,
    /// Where the times go instead of stderr.
    notes: ?*std.ArrayList([]const u8) = null,

    const Shared = struct { select: *const sql.Select, names: ?*const Names, table: *const Table };

    /// Runs a subquery in FROM, unless an equal one ran before in the same place.
    fn subquery(e: *Engine, q: *const sql.Select, names: ?*const Names) Error!*const Table {
        // What a step of WITH RECURSIVE makes does not live long enough.
        if (e.keep != null) return e.query(q, names, null);
        for (e.shared.items) |s| if (s.names == names and sql.alike(s.select, q)) return s.table;
        const t = try e.query(q, names, null);
        try e.shared.append(e.arena, .{ .select = q, .names = names, .table = t });
        return t;
    }

    pub fn start(e: *const Engine) ?std.Io.Timestamp {
        return if (e.profile) |io| .now(io, .awake) else null;
    }

    pub fn note(e: *const Engine, since: ?std.Io.Timestamp, comptime fmt: []const u8, args: anytype) void {
        const s = since orelse return;
        const time: f64 = @floatFromInt(s.untilNow(e.profile.?, .awake).toNanoseconds());
        const all = .{time / 1e6} ++ args;
        const list = e.notes orelse return std.debug.print("{d:9.2} ms  " ++ fmt ++ "\n", all);
        const arena = e.keep orelse e.arena;
        const text = std.fmt.allocPrint(arena, "{d:9.2} ms  " ++ fmt, all) catch return;
        list.append(arena, text) catch {};
    }

    pub fn select(e: *Engine, q: *const sql.Select) Error!*const Table {
        return e.query(try rewrite(e.arena, e.catalog, q), e.names, null);
    }

    /// A result of strings that did not come from tables.
    pub fn texts(e: *Engine, names: []const []const u8, rows: []const []const []const u8) Error!*const Table {
        const arena = e.arena;
        const result = try arena.create(Table);
        result.* = .{ .name = "", .columns = try arena.alloc(table.Column, names.len), .rows = rows.len };
        for (result.columns, names, 0..) |*c, name, i| {
            const items = try arena.alloc([]const u8, rows.len);
            const codes = try arena.alloc(i64, rows.len);
            for (items, codes, rows, 0..) |*item, *code, row, k| {
                item.* = row[i];
                code.* = @intCast(k);
            }
            const strings = try arena.create(Strings);
            const equal = try arena.create(table.Equal);
            equal.* = .unknown;
            strings.* = .{ .items = items, .repeats = equal, .temporary = true };
            c.* = .{ .name = name, .type = .{ .kind = .varchar }, .values = .{ .w64 = codes }, .max = @intCast(rows.len -| 1), .strings = strings };
        }
        return result;
    }

    /// What a statement that changes a table reads.
    pub const Source = union(enum) {
        from: *const sql.From,
        table: struct { name: []const u8, table: *const Table },
    };

    pub const Changes = struct {
        /// For each source the numbers of its rows, or null for all in their order.
        ids: ?[]const []const u32,
        new: *const Table,
    };

    /// Finds the rows that fulfil a condition, and computes values for them.
    pub fn changes(e: *Engine, sources: []const Source, where: ?*const Expr, values: []const *const Expr, columns: []const table.Column) Error!Changes {
        const b = try e.arena.create(Block);
        b.* = .{ .e = e, .names = e.names, .outer = e.outer };
        for (sources) |s| switch (s) {
            .from => |x| try b.addFrom(x),
            .table => |x| _ = try b.addRelation(.{ .name = x.name, .table = x.table, .kind = .inner }),
        };
        // Conditions with subqueries add relations after these.
        const own = b.relations.items.len;
        if (where) |w| {
            if (hasAggregate(w)) return e.diag.fail("an aggregate is not allowed in WHERE", .{});
            try b.addWhere(w);
        }
        try b.settle(true);
        const none = try e.arena.alloc([]const u32, own);
        @memset(none, &.{});
        const ids: ?[]const []const u32 = if (b.settled) |t| (if (t.rows == 0) none else ids: {
            const all = try e.arena.alloc([]const u32, own);
            for (all, 0..) |*to, i| to.* = t.ids[i][0..t.rows];
            break :ids all;
        }) else null;
        const nodes = try e.arena.alloc(NodeIndex, values.len);
        const names = try e.arena.alloc([]const u8, values.len);
        const types = try e.arena.alloc(Type, values.len);
        for (nodes, names, types, values, columns) |*node, *n, *t, v, c| {
            if (hasAggregate(v)) return e.diag.fail("an aggregate is not allowed here", .{});
            node.* = try b.value(v);
            n.* = c.name;
            t.* = c.type;
        }
        const new = try e.arena.create(Table);
        new.* = .{ .name = "", .columns = &.{}, .rows = 0 };
        if (values.len == 0) return .{ .ids = ids, .new = new };
        return .{ .ids = ids, .new = try e.convert(try b.collect(nodes, names), types, names) };
    }

    /// Whether a row makes a condition false. NULL does not.
    pub fn breaks(e: *Engine, name: []const u8, t: *const Table, text: []const u8) Error!bool {
        if (t.rows == 0) return false;
        const wanted = try sql.parseExpr(e.arena, e.diag, e.definitions, text);
        const found = try e.changes(&.{.{ .table = .{ .name = name, .table = t } }}, try e.node_(.{ .not = wanted }), &.{}, &.{});
        return if (found.ids) |ids| ids[0].len > 0 else true;
    }

    /// The rows with these numbers.
    pub fn rowsAt(e: *Engine, t: *const Table, ids: []const u32) Error!*const Table {
        const all = try e.gather(t, ids, false);
        const result = try e.arena.create(Table);
        result.* = .{ .name = t.name, .columns = all.columns[0..t.columns.len], .rows = ids.len };
        return result;
    }

    /// For each row, whether an equal one comes before it. A row with NULL equals none.
    pub fn repeated(e: *Engine, t: *const Table) Error![]const bool {
        const result = try e.arena.alloc(bool, t.rows);
        if (t.rows == 0) return result;
        const numbers = try e.numbered(t);
        for (result, numbers.columns[t.columns.len].values.w64, 0..) |*to, n, i| {
            to.* = n > 1 and for (numbers.columns[0..t.columns.len]) |c| {
                if (c.valid) |v| if (!table.getBit(v, i)) break false;
            } else true;
        }
        return result;
    }

    pub fn joined(e: *Engine, left: *const Table, right: *const Table) Error!*const Table {
        return e.concat(left, right);
    }

    /// What RETURNING gives for some rows. It owns its text, because the table can change now.
    pub fn returning(e: *Engine, name: []const u8, t: *const Table, items: []const sql.SelectItem) Error!*const Table {
        const b = try e.blockOf(t);
        b.relations.items[0].name = name;
        const q = try e.arena.create(sql.Select);
        q.* = .{ .items = items };
        for (items) |*item| if (item.has(hasAggregate)) return e.diag.fail("an aggregate is not allowed in RETURNING", .{});
        const result = try e.query(q, null, b);
        for (@constCast(result.columns)) |*c| {
            if (c.type.kind != .varchar) continue;
            const own = try e.arena.alloc([]const u8, result.rows);
            const codes = try e.arena.alloc(i64, result.rows);
            for (own, codes, 0..) |*to, *code, i| {
                const there = c.valid == null or table.getBit(c.valid.?, i);
                to.* = if (there) try e.arena.dupe(u8, Found.textAt(c.*, i)) else "";
                code.* = @intCast(i);
            }
            c.values = .{ .w64 = codes };
            c.min = 0;
            c.max = @intCast(result.rows -| 1);
            c.strings = try newStrings(e.arena, own);
        }
        return result;
    }

    /// Gives a result the types and names of columns.
    pub fn fit(e: *Engine, t: *const Table, columns: []const table.Column) Error!*const Table {
        if (t.columns.len != columns.len) return e.diag.fail("the table needs {d} columns, but there are {d}", .{ columns.len, t.columns.len });
        const types = try e.arena.alloc(Type, columns.len);
        const names = try e.arena.alloc([]const u8, columns.len);
        for (types, names, columns) |*to, *name, c| {
            to.* = c.type;
            name.* = c.name;
        }
        return e.convert(t, types, names);
    }

    /// All rows of a table that is in memory.
    pub fn whole(e: *Engine, t: *Table) Error!*const Table {
        return e.viewOf(t);
    }

    /// A stored table, for `changes`.
    pub fn stored(e: *Engine, name: []const u8) Error!*const Table {
        return e.lookup(name, null);
    }

    fn system(e: *Engine, what: sql.System) Error!*const Table {
        const arena = e.arena;
        var rows: std.ArrayList([]const []const u8) = .empty;
        const print = std.fmt.allocPrint;
        // NULL is written as this, which no name can be.
        const missing: []const u8 = "\x00";
        const names: []const []const u8 = switch (what.what) {
            .tables => &.{ "table_catalog", "table_schema", "table_name", "table_type" },
            .columns => &.{ "table_catalog", "table_schema", "table_name", "column_name", "ordinal_position", "column_default", "is_nullable", "data_type" },
            .duckdb_tables => &.{ "database_name", "schema_name", "table_name", "temporary", "has_primary_key", "estimated_size", "column_count" },
            .table_info => &.{ "cid", "name", "type", "notnull", "dflt_value", "pk" },
            .views => &.{ "view_name", "sql" },
            .glob => &.{"file"},
            .parquet_schema, .parquet_metadata, .read_text, .read_blob, .sniff_csv => &.{},
        };
        if (what.what == .glob) {
            const found = try files.matching(e, what.name);
            const all = try arena.alloc([]const ?[]const u8, found.len);
            for (all, found) |*to, path| to.* = try arena.dupe(?[]const u8, &.{path});
            return e.optionalTexts(names, all);
        }
        if (what.file) |f| return if (what.what == .sniff_csv) files.sniff(e, f) else files.contents(e, f, what.what == .read_text);
        if (what.what == .parquet_schema or what.what == .parquet_metadata) return files.describe(e, what.what == .parquet_schema, what.name);
        const only = if (what.what == .table_info) e.catalog.find(what.name) orelse return e.diag.fail("there is no table {s}", .{what.name}) else null;
        for (e.catalog.tables, 0..) |*t, i| {
            if (only != null and only.? != i) continue;
            const point = std.mem.indexOfScalar(u8, t.name, '.');
            const database = if (t.temporary) "temp" else table.databaseName(t.store);
            const schema = if (point) |x| t.name[0..x] else "main";
            const name = if (point) |x| t.name[x + 1 ..] else t.name;
            const primary: ?table.Rules.Key = for (t.rules.keys) |k| {
                if (k.primary) break k;
            } else null;
            switch (what.what) {
                .tables => try rows.append(arena, try arena.dupe([]const u8, &.{ database, schema, name, if (t.temporary) "LOCAL TEMPORARY" else "BASE TABLE" })),
                .duckdb_tables => try rows.append(arena, try arena.dupe([]const u8, &.{ database, schema, name, if (t.temporary) "true" else "false", if (primary != null) "true" else "false", try print(arena, "{d}", .{t.rows}), try print(arena, "{d}", .{t.columns.len}) })),
                .columns, .table_info => for (t.columns, 0..) |c, k| {
                    const default = t.rules.defaultOf(c.name) orelse missing;
                    const kind = try c.type.name(arena);
                    const key = if (primary) |p| for (p.columns) |x| {
                        if (std.ascii.eqlIgnoreCase(x, c.name)) break true;
                    } else false else false;
                    try rows.append(arena, if (what.what == .columns)
                        try arena.dupe([]const u8, &.{ database, schema, name, c.name, try print(arena, "{d}", .{k + 1}), default, if (c.not_null) "NO" else "YES", kind })
                    else
                        try arena.dupe([]const u8, &.{ try print(arena, "{d}", .{k}), c.name, kind, if (c.not_null) "true" else "false", default, if (key) "true" else "false" }));
                },
                .views, .parquet_schema, .parquet_metadata, .read_text, .read_blob, .sniff_csv, .glob => {},
            }
        }
        if (e.definitions) |d| for (d.list.items) |x| if (x.kind == .view) switch (what.what) {
            .tables => try rows.append(arena, try arena.dupe([]const u8, &.{ if (x.temporary) "temp" else table.databaseName(x.store), if (x.schema().len > 0) x.schema() else "main", define.lastPart(x.name), "VIEW" })),
            .views => try rows.append(arena, try arena.dupe([]const u8, &.{ x.name, x.text })),
            else => {},
        };
        const optional = try arena.alloc([]const ?[]const u8, rows.items.len);
        for (optional, rows.items) |*to, row| {
            const own = try arena.alloc(?[]const u8, row.len);
            for (own, row) |*x, text| x.* = if (text.ptr == missing.ptr) null else text;
            to.* = own;
        }
        return e.optionalTexts(names, optional);
    }

    /// Like `texts`, but some can be NULL.
    pub fn optionalTexts(e: *Engine, names: []const []const u8, rows: []const []const ?[]const u8) Error!*const Table {
        const arena = e.arena;
        const all = try arena.alloc([]const []const u8, rows.len);
        for (all, rows) |*to, row| {
            const own = try arena.alloc([]const u8, row.len);
            for (own, row) |*x, text| x.* = text orelse "";
            to.* = own;
        }
        const result = try e.texts(names, all);
        for (result.columns, 0..) |*c, k| for (rows, 0..) |row, i| if (row[k] == null) {
            if (c.valid == null) {
                c.valid = try arena.alloc(u64, table.bitWords(rows.len));
                @memset(c.valid.?, std.math.maxInt(u64));
            }
            table.clearBit(c.valid.?, i);
        };
        return result;
    }

    /// The next values of a sequence, one for each row.
    fn advance(e: *Engine, name: []const u8, values: []i64) Error!void {
        const d = if (e.definitions) |d| d.find(.sequence, name) else null;
        const s = d orelse return e.diag.fail("there is no sequence {s}", .{name});
        for (values) |*v| {
            v.* = s.next orelse return e.diag.fail("the sequence {s} has no more values", .{name});
            s.last = v.*;
            const next = std.math.add(i64, v.*, s.step) catch null;
            s.next = if (next) |n| (if (if (s.step > 0) n <= s.end else n >= s.end) n else null) else null;
        }
    }

    fn series(e: *Engine, given: @FieldType(sql.From, "series")) Error!*const Table {
        const b = try e.arena.create(Block);
        b.* = .{ .e = e, .names = null, .outer = e.outer };
        const start_node = try b.value(given.start);
        const end_node = try b.value(given.end);
        if (given.step.* == .interval) return e.timeSeries(given, b, start_node, end_node);
        const step_node = try b.value(given.step);
        var limits: [3]i64 = undefined;
        for (&limits, [_]NodeIndex{ start_node, end_node, step_node }) |*to, node| {
            const v = b.constantOf(node);
            if (v == null or b.at(node).type.kind != .bigint) return e.diag.failAt(given.name, "{s} needs constant whole numbers, or two times and an interval", .{given.name});
            to.* = v.?;
        }
        const x = .{ .start = limits[0], .end = limits[1], .step = limits[2], .last = given.last, .name = given.name };
        if (x.step == 0) return e.diag.fail("the step must not be 0", .{});
        const length = (@as(i128, x.end) - x.start) * std.math.sign(x.step);
        const step = @abs(x.step);
        const rows: i128 = if (length < 0 or (length == 0 and !x.last)) 0 else if (x.last) @divTrunc(length, step) + 1 else @divTrunc(length - 1, step) + 1;
        if (rows >= vector.absent) return e.diag.fail("{s} gives too many rows", .{x.name});
        const t = try e.arena.create(Table);
        const n: usize = @intCast(rows);
        t.* = .{ .name = "", .columns = try e.arena.alloc(table.Column, 1), .rows = n };
        t.columns[0] = .{ .name = x.name, .type = .{ .kind = .bigint } };
        if (n == 0) return t;
        const last = x.start + @as(i64, @intCast(n - 1)) * x.step;
        const c = &t.columns[0];
        c.min = @min(x.start, last);
        c.max = @max(x.start, last);
        c.values = try .alloc(e.arena, n, c.min, c.max);
        switch (c.values) {
            inline else => |items| for (items, 0..) |*v, i| {
                v.* = @intCast(x.start + @as(i64, @intCast(i)) * x.step);
            },
        }
        return t;
    }

    /// Times with an interval between them.
    fn timeSeries(e: *Engine, x: @FieldType(sql.From, "series"), b: *Block, start_node: NodeIndex, end_node: NodeIndex) Error!*const Table {
        if (b.at(start_node).type.isZoned() or b.at(end_node).type.isZoned()) return e.diag.failAt(x.name, "{s} of times with a zone is not supported yet", .{x.name});
        const from = b.constantOf(try b.castTo(start_node, .{ .kind = .timestamp }, true));
        const to = b.constantOf(try b.castTo(end_node, .{ .kind = .timestamp }, true));
        if (from == null or to == null) return e.diag.failAt(x.name, "{s} needs constant times", .{x.name});
        const by = x.step.interval;
        const micros = by.days * table.day_micros + by.micros;
        if ((by.months == 0 and micros == 0) or (by.months > 0 and micros < 0) or (by.months < 0 and micros > 0)) return e.diag.failAt(x.name, "the step must not be 0, or go in two directions", .{});
        const up = by.months > 0 or micros > 0;
        var times: std.ArrayList(i64) = .empty;
        var n: i64 = 0;
        const limit = table.max_days * table.day_micros;
        while (true) : (n += 1) {
            const moved = if (by.months == 0) from.? else table.changeTime(.add_months, .day, std.math.mul(i64, by.months, n) catch break, false, from.?);
            const v = @as(i128, moved) + @as(i128, micros) * n;
            if (@abs(v) > limit) break;
            if (v == to.? and !x.last) break;
            if (if (up) v > to.? else v < to.?) break;
            if (times.items.len >= vector.absent - 1) return e.diag.fail("{s} gives too many rows", .{x.name});
            try times.append(e.arena, @intCast(v));
        }
        const t = try e.arena.create(Table);
        t.* = .{ .name = "", .columns = try e.arena.alloc(table.Column, 1), .rows = times.items.len };
        t.columns[0] = .{ .name = x.name, .type = .{ .kind = .timestamp }, .values = .{ .w64 = times.items } };
        if (times.items.len > 0) t.columns[0].min, t.columns[0].max = std.mem.minMax(i64, times.items);
        return t;
    }

    /// Runs a query and gives its columns the types and names of a table. A type of null keeps what
    /// the query has.
    pub fn selectAs(e: *Engine, q: *const sql.Select, columns: []const table.Column) Error!*const Table {
        return e.fit(try e.query(try rewrite(e.arena, e.catalog, q), null, null), columns);
    }

    /// Gives the columns other types and names.
    pub fn convert(e: *Engine, t: *const Table, types: []const Type, names: []const []const u8) Error!*const Table {
        const same = for (t.columns, types) |c, to| {
            if (!c.type.same(to)) break false;
        } else true;
        if (same) return e.rename(t, names);
        const b = try e.blockOf(t);
        const nodes = try e.arena.alloc(NodeIndex, types.len);
        for (nodes, types, t.columns, 0..) |*node, to, c, i| {
            node.* = if (allNull(c, t.rows)) try b.nullNode(to) else try b.cast(try b.columnNode(0, i), to);
        }
        return b.collect(nodes, names);
    }

    /// The rows of a table with these numbers, or NULLs for those that are absent, and a last column
    /// that counts them.
    fn gather(e: *Engine, t: *const Table, ids: []const u32, all: bool) Error!*const Table {
        const arena = e.arena;
        const result = try arena.create(Table);
        result.* = .{ .name = t.name, .columns = try arena.alloc(table.Column, t.columns.len + 1), .rows = ids.len };
        for (result.columns[0..t.columns.len], t.columns) |*to, *from| {
            try e.fetch(from, t.rows);
            const values = try arena.alloc(i64, ids.len);
            const valid = try arena.alloc(u64, table.bitWords(ids.len));
            @memset(valid, std.math.maxInt(u64));
            var any = false;
            for (values, ids, 0..) |*v, id, i| {
                const there = id != vector.absent and (from.valid == null or table.getBit(from.valid.?, id));
                v.* = if (there) switch (from.values) {
                    inline else => |items| items[id],
                } else from.min;
                if (!there) {
                    table.clearBit(valid, i);
                    any = true;
                }
            }
            to.* = .{ .name = from.name, .type = from.type, .values = .{ .w64 = values }, .valid = if (any) valid else null, .min = from.min, .max = from.max, .strings = from.strings };
            if (from.type.kind == .varchar and t.rows == 0) to.strings = try newStrings(arena, &.{""});
        }
        const numbers = try arena.alloc(i64, ids.len);
        for (numbers, ids, 0..) |*n, id, i| n.* = if (all or id != vector.absent) @intCast(i) else -1;
        result.columns[t.columns.len] = .{ .name = hidden_name, .type = .{ .kind = .bigint }, .values = .{ .w64 = numbers }, .min = -1, .max = @intCast(ids.len) };
        return result;
    }

    /// Both sides get the columns of the other one that they do not have.
    fn matchNames(e: *Engine, left: **const Table, right: **const Table) Error!void {
        const arena = e.arena;
        var names: std.ArrayList([]const u8) = .empty;
        for ([_]*const Table{ left.*, right.* }) |t| for (t.columns) |c| {
            for (names.items) |n| {
                if (std.ascii.eqlIgnoreCase(n, c.name)) break;
            } else try names.append(arena, c.name);
        };
        for ([_]**const Table{ left, right }) |side| {
            const b = try e.blockOf(side.*);
            const nodes = try arena.alloc(NodeIndex, names.items.len);
            for (nodes, names.items) |*node, name| node.* = if (side.*.find(name)) |i| try b.columnNode(0, i) else try b.nullNode(.{ .kind = .bigint });
            side.* = try b.collect(nodes, names.items);
        }
    }

    /// INTERSECT ALL and EXCEPT ALL: rows that are there several times are told apart by a number.
    fn withCounts(e: *Engine, op: sql.SetOp, left: *const Table, right: *const Table) Error!*const Table {
        if (left.columns.len != right.columns.len) return e.diag.fail("both sides need the same number of columns", .{});
        const t = try e.setOperation(op, false, try e.numbered(left), try e.numbered(right));
        const result = try e.arena.create(Table);
        result.* = .{ .name = "", .columns = t.columns[0 .. t.columns.len - 1], .rows = t.rows };
        return result;
    }

    fn numbered(e: *Engine, given: *const Table) Error!*const Table {
        const arena = e.arena;
        const b = try e.blockOf(given);
        const n = given.columns.len;
        const nodes = try arena.alloc(NodeIndex, n);
        for (nodes, 0..) |*node, i| node.* = try b.canonical(try b.columnNode(0, i));
        const t = try b.evaluate(nodes);
        const order = try arena.alloc(run.OrderKey, n);
        for (order, 0..) |*o, i| o.* = .{ .column = i, .descending = false, .nulls_first = false };
        const rows = try run.sortedRows(e.gpa, arena, t, order, t.rows, e.pool);
        const flags = try window.boundaries(arena, e.pool, .{ .items = rows.items, .shifts = rows.shifts, .partition = t.columns, .order = &.{}, .descending = false });
        const numbers = try arena.alloc(i64, t.rows);
        var count: i64 = 0;
        for (rows.items, flags) |item, flag| {
            count = if (flag & 1 != 0) 1 else count + 1;
            numbers[item.id] = count;
        }
        const result = try arena.create(Table);
        result.* = .{ .name = "", .columns = try arena.alloc(table.Column, n + 1), .rows = t.rows };
        for (result.columns[0..n], t.columns, given.columns) |*to, c, old| {
            to.* = c;
            to.name = old.name;
        }
        result.columns[n] = .{ .name = "", .type = .{ .kind = .bigint }, .values = .{ .w64 = numbers }, .min = 0, .max = @intCast(t.rows) };
        return result;
    }

    /// The names and types of columns.
    pub fn describe(e: *Engine, columns: []const table.Column) Error!*const Table {
        const arena = e.arena;
        const rows = try arena.alloc([]const []const u8, columns.len);
        for (rows, columns) |*row, c| row.* = try arena.dupe([]const u8, &.{ c.name, try c.declaredType().name(arena), if (c.not_null) "NO" else "YES", "", "", "" });
        const t = try e.texts(&.{ "column_name", "column_type", "null", "key", "default", "extra" }, rows);
        const none = try arena.alloc(u64, table.bitWords(rows.len));
        @memset(none, 0);
        for (t.columns[3..]) |*c| c.valid = none;
        return t;
    }

    fn call1(e: *Engine, name: []const u8, arg: *const Expr) Error!*const Expr {
        const x = try e.arena.create(Expr);
        x.* = .{ .call = .{ .name = name, .args = try e.arena.dupe(*const Expr, &.{arg}) } };
        return x;
    }

    /// Facts about each column of a table.
    fn summarize(e: *Engine, t: *const Table) Error!*const Table {
        const arena = e.arena;
        var parts: ?*const Table = null;
        for (t.columns, 0..) |c, i| {
            const place = try e.node_(.{ .place = .{ .relation = 0, .column = i } });
            const number = Block.isNumeric(c.type);
            const ordered = number or c.type.kind == .date or c.type.kind == .timestamp;
            const none = try e.node_(.null);
            const count = try e.node_(.{ .aggregate = .{ .func = .count, .arg = null } });
            const known = try e.node_(.{ .aggregate = .{ .func = .count, .arg = place } });
            const hundred = try e.node_(.{ .number = .{ .value = 100, .scale = 0 } });
            const values = [_]*const Expr{
                try e.node_(.{ .string = c.name }),
                try e.node_(.{ .string = try c.declaredType().name(arena) }),
                try e.node_(.{ .aggregate = .{ .func = .min, .arg = place } }),
                try e.node_(.{ .aggregate = .{ .func = .max, .arg = place } }),
                try e.node_(.{ .aggregate = .{ .func = .count, .arg = place, .distinct = true } }),
                if (number) try e.node_(.{ .aggregate = .{ .func = .avg, .arg = place } }) else none,
                if (number) try e.node_(.{ .aggregate = .{ .func = .stddev_samp, .arg = place } }) else none,
                if (ordered) try e.quantileOf(place, 0.25) else none,
                if (ordered) try e.quantileOf(place, 0.5) else none,
                if (ordered) try e.quantileOf(place, 0.75) else none,
                count,
                try e.node_(.{ .cast = .{ .type = .{ .kind = .decimal, .precision = 9, .scale = 2 }, .value = try operation(arena, .div, try operation(arena, .mul, try operation(arena, .sub, count, known), hundred), count) } }),
            };
            const names = [_][]const u8{ "column_name", "column_type", "min", "max", "approx_unique", "avg", "std", "q25", "q50", "q75", "count", "null_percentage" };
            const items = try arena.alloc(sql.SelectItem, values.len);
            for (items, values, names, 0..) |*item, v, name, k| {
                const text = k < 4 or (k > 4 and k < 10);
                item.* = .{ .expr = .{ .expr = if (text) try e.node_(.{ .cast = .{ .value = v, .type = .{ .kind = .varchar } } }) else v, .name = name, .named = true } };
            }
            const q = try arena.create(sql.Select);
            q.* = .{ .items = items };
            const row = try e.query(q, null, try e.blockOf(t));
            parts = if (parts) |before| try e.concat(before, row) else row;
        }
        return parts orelse e.diag.fail("there are no columns to summarize", .{});
    }

    fn quantileOf(e: *Engine, arg: *const Expr, fraction: f64) Error!*const Expr {
        const more = try e.arena.create(Expr.More);
        more.* = .{ .function = aggregation.find("quantile_disc").?, .args = try e.arena.dupe(*const Expr, &.{arg}), .constant = try e.node_(.{ .double = fraction }) };
        return e.node_(.{ .aggregate = .{ .func = .other, .arg = null, .more = more } });
    }

    fn node_(e: *Engine, x: Expr) Error!*const Expr {
        const node = try e.arena.create(Expr);
        node.* = x;
        return node;
    }

    /// One group for each row of the result, and in it an aggregate for each value of a column.
    fn pivot(e: *Engine, x: @FieldType(sql.From, "pivot"), names: ?*const Names) Error!*const Table {
        const arena = e.arena;
        const t = try e.subquery(x.select, names);
        const on_text = try e.node_(.{ .cast = .{ .value = x.on, .type = .{ .kind = .varchar } } });
        const Value = struct { name: []const u8, condition: *const Expr };
        var values: std.ArrayList(Value) = .empty;
        if (x.values) |list| {
            for (list) |item| {
                const v = item.expr;
                const name = if (v.named) v.name else name: {
                    const b = try e.blockOf(t);
                    const text = try b.value(try e.node_(.{ .cast = .{ .value = v.expr, .type = .{ .kind = .varchar } } }));
                    break :name b.textOf(text) orelse return e.diag.fail("PIVOT needs constants in IN", .{});
                };
                try values.append(arena, .{ .name = name, .condition = try operation(arena, .eq, x.on, v.expr) });
            }
        } else {
            const q = try arena.create(sql.Select);
            q.* = .{
                .distinct = true,
                .items = try arena.dupe(sql.SelectItem, &.{ .{ .expr = .{ .expr = x.on, .name = "a", .named = true } }, .{ .expr = .{ .expr = on_text, .name = "b", .named = true } } }),
                .where = try e.node_(.{ .not = try e.node_(.{ .is_null = x.on }) }),
                .order_by = try arena.dupe(sql.OrderItem, &.{.{ .expr = try e.node_(.{ .number = .{ .value = 1, .scale = 0 } }) }}),
            };
            const all = try e.query(q, null, try e.blockOf(t));
            if (all.rows > 1000) return e.diag.fail("PIVOT finds more than 1000 values. List the ones that matter after IN", .{});
            for (0..all.rows) |i| {
                const text = Found.textAt(all.columns[1], i);
                try values.append(arena, .{ .name = text, .condition = try operation(arena, .eq, on_text, try e.node_(.{ .string = text })) });
            }
        }
        var items: std.ArrayList(sql.SelectItem) = .empty;
        if (x.group) |group_| {
            for (group_) |name| try items.append(arena, .{ .expr = .{ .expr = try e.node_(.{ .column = .{ .name = name } }), .name = name, .named = false } });
        } else {
            const b = try e.blockOf(t);
            var used: References = .{ .block = b, .columns = try arena.alloc(bool, t.columns.len) };
            @memset(used.columns, false);
            try used.visit(x.on);
            for (x.using) |item| try used.visit(item.expr.expr);
            for (t.columns, used.columns, 0..) |c, u, i| if (!u) try items.append(arena, .{ .expr = .{ .expr = try e.node_(.{ .place = .{ .relation = 0, .column = i } }), .name = c.name, .named = false } });
        }
        const keys = items.items.len;
        const count = [_]sql.SelectItem{.{ .expr = .{ .expr = try e.node_(.{ .aggregate = .{ .func = .count, .arg = null } }), .name = "count_star()", .named = false } }};
        const using = if (x.using.len > 0) x.using else &count;
        for (values.items) |v| for (using) |item| {
            const name = if (using.len == 1 and !item.expr.named) v.name else try std.fmt.allocPrint(arena, "{s}_{s}", .{ v.name, item.expr.name });
            try items.append(arena, .{ .expr = .{ .expr = try sql.filtered(arena, item.expr.expr, v.condition), .name = name, .named = true } });
        };
        const q = try arena.create(sql.Select);
        q.* = .{ .items = items.items, .group_all = keys > 0 };
        if (items.items.len == 0) return e.diag.fail("PIVOT finds no values", .{});
        return e.query(q, null, try e.blockOf(t));
    }

    pub fn blockOf(e: *Engine, t: *const Table) Error!*Block {
        const b = try e.arena.create(Block);
        b.* = .{ .e = e, .names = null, .outer = e.outer };
        _ = try b.addRelation(.{ .name = "", .table = t, .kind = .inner });
        return b;
    }

    fn allNull(c: table.Column, rows: usize) bool {
        const valid = c.valid orelse return rows == 0;
        for (0..rows) |i| if (table.getBit(valid, i)) return false;
        return true;
    }

    /// The rows of two tables, one after the other.
    fn concat(e: *Engine, left: *const Table, right: *const Table) Error!*const Table {
        const arena = e.arena;
        if (left.columns.len != right.columns.len) return e.diag.fail("both sides need the same number of columns", .{});
        const types = try arena.alloc(Type, left.columns.len);
        const names = try arena.alloc([]const u8, left.columns.len);
        for (types, names, left.columns, right.columns) |*t, *name, l, r| {
            name.* = l.name;
            t.* = if (allNull(l, left.rows)) (if (allNull(r, right.rows) and left.rows > 0) l.type else r.type) else if (allNull(r, right.rows)) l.type else try e.common(l.type, r.type);
        }
        const parts = [2]*const Table{ try e.convert(left, types, names), try e.convert(right, types, names) };
        const columns = try arena.alloc([]const ?table.Column, types.len);
        for (columns, 0..) |*c, i| {
            const both = try arena.alloc(?table.Column, 2);
            for (both, parts) |*to, part| to.* = part.columns[i];
            c.* = both;
        }
        const result = try stack(e, &parts, columns, false);
        for (result.columns, names) |*c, name| c.name = name;
        return result;
    }

    fn beside(e: *Engine, left: *const Table, right: *const Table) Error!*const Table {
        const arena = e.arena;
        const result = try arena.create(Table);
        result.* = .{ .name = "", .columns = try arena.alloc(table.Column, left.columns.len + right.columns.len), .rows = right.rows };
        @memcpy(result.columns[0..left.columns.len], left.columns);
        @memcpy(result.columns[left.columns.len..], right.columns);
        return result;
    }

    fn pile(e: *Engine, left: *const Table, right: *const Table) Error!*const Table {
        return e.concat(left, right);
    }

    /// The type that holds the values of both.
    fn common(e: *Engine, x: Type, y: Type) Error!Type {
        if (try boxed.common(e.arena, x, y)) |t| return t;
        return e.diag.fail("{s} and {s} have no common type", .{ x.word(), y.word() });
    }

    fn setOperation(e: *Engine, op: sql.SetOp, all: bool, left: *const Table, right: *const Table) Error!*const Table {
        const both = try e.concat(left, right);
        if (op == .@"union") return if (all) both else distinct(e, both);
        // Every row is noted with the side it comes from. NULLs are equal here, as in groups.
        const arena = e.arena;
        const n = both.columns.len;
        const tagged = try arena.create(Table);
        tagged.* = .{ .name = "", .columns = try arena.alloc(table.Column, n + 1), .rows = both.rows };
        @memcpy(tagged.columns[0..n], both.columns);
        const side: table.Values = try .alloc(arena, both.rows, 0, 1);
        @memset(side.w8[0..left.rows], 0);
        @memset(side.w8[left.rows..], 1);
        tagged.columns[n] = .{ .name = "", .type = .{ .kind = .bigint }, .values = side, .min = 0, .max = 1 };
        if (n > run.max_keys) return e.diag.fail("this supports up to {d} columns", .{run.max_keys});
        const b = try e.blockOf(tagged);
        const keys = try arena.alloc(NodeIndex, n);
        for (keys, 0..) |*k, i| k.* = try b.columnNode(0, i);
        const arg = try b.columnNode(0, n);
        const t = try grouped_(e, b, keys, &.{ .{ .func = .min, .arg = arg, .distinct = false }, .{ .func = .max, .arg = arg, .distinct = false } }, &.{}, null, &.{});
        const after = try e.blockOf(t);
        const least = try after.columnNode(0, n);
        const most = try after.columnNode(0, n + 1);
        try after.conjuncts.append(arena, try after.compare(.eq, least, try after.constantNode(.{ .kind = .bigint }, 0)));
        try after.conjuncts.append(arena, try after.compare(.eq, most, try after.constantNode(.{ .kind = .bigint }, if (op == .intersect) 1 else 0)));
        const names = try arena.alloc([]const u8, n);
        for (names, keys, both.columns, 0..) |*name, *k, c, i| {
            name.* = c.name;
            k.* = try after.columnNode(0, i);
        }
        return after.collect(keys, names);
    }

    fn constants(e: *Engine, rows: []const []const *const Expr) Error!*const Table {
        const arena = e.arena;
        const one = try arena.create(Table);
        one.* = .{ .name = "", .columns = &.{}, .rows = 1 };
        const result = try arena.create(Table);
        result.* = .{ .name = "", .columns = try arena.alloc(table.Column, rows[0].len), .rows = rows.len };
        const cells = try arena.alloc(?i64, rows.len);
        for (result.columns, 0..) |*c, i| {
            const b = try e.blockOf(one);
            const nodes = try arena.alloc(NodeIndex, rows.len);
            for (nodes, rows) |*node, row| node.* = try b.value(row[i]);
            const conditions = try arena.alloc(NodeIndex, rows.len - 1);
            @memset(conditions, try b.boolean(false));
            const n = b.at(try b.case(conditions, nodes)); // this gives all of them the same type
            var min: i64 = std.math.maxInt(i64);
            var max: i64 = std.math.minInt(i64);
            var nulls = false;
            for (cells, nodes) |*cell, node| {
                cell.* = try b.valueOf(node);
                if (cell.*) |v| {
                    min = @min(min, v);
                    max = @max(max, v);
                } else nulls = true;
            }
            if (min > max) {
                min = 0;
                max = 0;
            }
            c.* = .{ .name = try std.fmt.allocPrint(arena, "col{d}", .{i}), .type = n.type, .strings = n.strings, .min = min, .max = max };
            c.values = try .alloc(arena, rows.len, min, max);
            switch (c.values) {
                inline else => |to| for (to, cells) |*x, cell| {
                    x.* = @intCast(cell orelse min);
                },
            }
            if (nulls) {
                const bits = try arena.alloc(u64, table.bitWords(rows.len));
                @memset(bits, std.math.maxInt(u64));
                for (cells, 0..) |cell, k| if (cell == null) table.clearBit(bits, k);
                c.valid = bits;
            }
        }
        return result;
    }

    /// `from` is what the FROM clause means, if somebody has worked that out already.
    fn query(e: *Engine, q: *const sql.Select, names: ?*const Names, from: ?*const Block) Error!*const Table {
        const scope = try e.with(q, names);
        const b = from orelse try e.open(q, scope);
        return finish(e, b, q);
    }

    /// The same query with what LIMIT and OFFSET turned out to be.
    fn limited(e: *Engine, q: *const sql.Select, names: ?*const Names) Error!*const sql.Select {
        if (q.limit_by == null and q.offset_by == null) return q;
        const result = try e.arena.create(sql.Select);
        result.* = q.*;
        result.limit_by = null;
        result.offset_by = null;
        for ([_]?*const Expr{ q.limit_by, q.offset_by }, 0..) |by, i| {
            const count = try e.node_(.{ .cast = .{ .value = by orelse continue, .type = .{ .kind = .bigint } } });
            const one: sql.Select = .{ .items = try e.arena.dupe(sql.SelectItem, &.{.{ .expr = .{ .expr = count, .name = "", .named = false } }}) };
            const t = try e.query(&one, names, null);
            // NULL is no limit.
            if (t.rows != 1 or allNull(t.columns[0], 1)) continue;
            const v = boxedCell(&t.columns[0], 0).int;
            const n = std.math.cast(usize, v) orelse return e.diag.fail("LIMIT and OFFSET cannot be negative", .{});
            if (i == 0) result.limit = n else result.offset = n;
        }
        return result;
    }

    /// Runs the queries of WITH in front of a statement that changes a table.
    pub fn nameQueries(e: *Engine, given: []const sql.With) Error!void {
        const q: sql.Select = .{ .items = &.{}, .with = given };
        e.names = try e.with(&q, null);
    }

    /// Runs what WITH defines.
    fn with(e: *Engine, q: *const sql.Select, names: ?*const Names) Error!?*const Names {
        var scope = names;
        for (q.with) |w| {
            const next = try e.arena.create(Names);
            next.* = .{ .name = w.name, .table = undefined, .outer = scope };
            next.table = if (w.recursive) try e.recursive(w, scope, enoughRows(q, w.name)) else try e.rename(try e.query(w.select, scope, null), w.columns);
            scope = next;
        }
        return scope;
    }

    /// How many rows of `name` are enough for a query, if it only reads the first few.
    fn enoughRows(q: *const sql.Select, name: []const u8) usize {
        const all = std.math.maxInt(usize);
        const limit = q.limit orelse return all;
        if (q.from.len != 1 or q.from[0].* != .table or !std.ascii.eqlIgnoreCase(q.from[0].table.name, name)) return all;
        if (q.distinct or q.where != null or q.group_by.len > 0 or q.sets != null or q.group_all or q.having != null or q.qualify != null or q.order_by.len > 0) return all;
        for (q.items) |item| if (item == .expr and (hasAggregate(item.expr.expr) or hasWindow(item.expr.expr) or hasQuery(item.expr.expr) or sql.hasUnnest(item.expr.expr))) return all;
        return q.offset +| limit;
    }

    /// Runs `a UNION b`, where `b` reads the rows that the last step has found, until there are no more.
    fn recursive(e: *Engine, w: sql.With, scope: ?*const Names, enough: usize) Error!*const Table {
        const arena = e.arena;
        var used = false;
        var self: Names = .{ .name = w.name, .table = null, .outer = scope, .used = &used };
        const q = w.select;
        if (w.key.len > 0) return e.recursiveByKey(w, &self);
        const both = if (q.with.len == 0 and q.order_by.len == 0 and q.limit == null and q.offset == 0 and q.from.len == 1 and q.from[0].* == .set) q.from[0].set else null;
        // It does not have to be recursive.
        if (both == null or both.?.op != .@"union") return e.rename(try e.query(q, &self, null), w.columns);

        const left = try e.rename(try e.query(both.?.left, &self, null), w.columns);
        const types = try arena.alloc(Type, left.columns.len);
        const names = try arena.alloc([]const u8, left.columns.len);
        const lists = try arena.alloc(Found.List, left.columns.len);
        for (types, names, lists, left.columns) |*t, *name, *list, c| {
            t.* = c.type;
            name.* = c.name;
            list.* = .{};
        }
        var found: Found = .{ .gpa = e.gpa, .arena = arena, .types = types, .names = names, .columns = lists };
        defer found.deinit();
        _ = try found.add(left, both.?.all);
        self.table = try found.tableOf(arena, 0);

        // Two arenas take turns: a step reads what the one before has left.
        var arenas: [2]std.heap.ArenaAllocator = .{ .init(e.gpa), .init(e.gpa) };
        defer for (&arenas) |*a| a.deinit();
        var first: u32 = 0;
        var step: usize = 0;
        while (true) : (step += 1) {
            if (found.rows == first or found.rows >= enough) break;
            const now = &arenas[step % 2];
            _ = now.reset(.{ .retain_with_limit = 1 << 20 });
            first = found.rows;
            const rows = try e.recursiveStep(now.allocator(), both.?.right, &self, types, names);
            if (@as(usize, found.rows) + rows.rows >= vector.absent) return e.diag.fail("{s} gives too many rows", .{w.name});
            self.table = if (try found.add(rows, both.?.all)) rows else try found.tableOf(now.allocator(), first);
            if (!used) break; // more steps would only repeat it
        }
        return found.tableOf(arena, 0);
    }

    /// USING KEY: a row takes the place of the one with the same key. The next step reads the rows
    /// that this has changed.
    fn recursiveByKey(e: *Engine, w: sql.With, self: *Names) Error!*const Table {
        const arena = e.arena;
        const q = w.select;
        if (q.with.len > 0 or q.order_by.len > 0 or q.limit != null or q.offset > 0 or q.from.len != 1 or q.from[0].* != .set or q.from[0].set.op != .@"union")
            return e.diag.fail("USING KEY needs a UNION without ORDER BY and LIMIT", .{});
        const both = q.from[0].set;
        const first = try e.rename(try e.query(both.left, self, null), w.columns);
        const types = try arena.alloc(Type, first.columns.len);
        const names = try arena.alloc([]const u8, first.columns.len);
        for (types, names, first.columns) |*t, *name, c| {
            t.* = c.type;
            name.* = c.name;
        }
        const keys = try arena.alloc(usize, w.key.len);
        for (keys, w.key) |*k, name| k.* = first.find(name) orelse return e.diag.failAt(name, "{s} has no column {s}", .{ w.name, name });
        const rows = try arena.alloc(std.ArrayList(boxed.Cell), types.len);
        @memset(rows, .empty);
        var known: std.StringHashMapUnmanaged(u32) = .empty;
        var text: std.ArrayList(u8) = .empty;
        var step = first;
        while (step.rows > 0) {
            var changed: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
            for (step.columns) |*c| try e.fetch(c, step.rows);
            for (0..step.rows) |row| {
                text.clearRetainingCapacity();
                for (keys) |k| switch (boxedCell(&step.columns[k], row)) {
                    .null => try text.append(arena, 0),
                    .int => |v| {
                        try text.append(arena, 1);
                        try text.appendSlice(arena, std.mem.asBytes(&v));
                    },
                    .bytes => |x| {
                        try text.append(arena, 2);
                        try text.appendSlice(arena, std.mem.asBytes(&x.len));
                        try text.appendSlice(arena, x);
                    },
                };
                const place = try known.getOrPut(arena, text.items);
                if (!place.found_existing) {
                    place.key_ptr.* = try arena.dupe(u8, text.items);
                    place.value_ptr.* = @intCast(rows[0].items.len);
                    for (rows) |*list| try list.append(arena, .null);
                }
                const at = place.value_ptr.*;
                var other = !place.found_existing;
                for (rows, step.columns) |*list, *c| {
                    const new = boxedCell(c, row);
                    const old = list.items[at];
                    const same = switch (new) {
                        .null => old == .null,
                        .int => |v| old == .int and old.int == v,
                        .bytes => |x| old == .bytes and std.mem.eql(u8, old.bytes, x),
                    };
                    if (same) continue;
                    other = true;
                    list.items[at] = if (new == .bytes) .{ .bytes = try arena.dupe(u8, new.bytes) } else new;
                }
                if (other) try changed.put(arena, at, {});
            }
            if (changed.count() == 0) break;
            self.table = try tableOfCells(arena, types, names, rows, changed.keys());
            step = try e.recursiveStep(arena, both.right, self, types, names);
        }
        return tableOfCells(arena, types, names, rows, null);
    }

    /// A table from some of the cells, or all of them.
    fn tableOfCells(arena: Allocator, types: []const Type, names: []const []const u8, rows: []const std.ArrayList(boxed.Cell), only: ?[]const u32) Error!*const Table {
        const t = try arena.create(Table);
        t.* = .{ .name = "", .columns = try arena.alloc(table.Column, types.len), .rows = if (only) |x| x.len else if (rows.len > 0) rows[0].items.len else 0 };
        for (t.columns, types, names, rows) |*c, type_, name, list| {
            const cells = if (only) |x| some: {
                const some = try arena.alloc(boxed.Cell, x.len);
                for (some, x) |*to, i| to.* = list.items[i];
                break :some some;
            } else list.items;
            c.* = try columnOf(arena, type_, cells);
            c.name = name;
        }
        return t;
    }

    fn recursiveStep(e: *Engine, arena: Allocator, q: *const sql.Select, scope: *const Names, types: []const Type, names: []const []const u8) Error!*const Table {
        const before = .{ e.arena, e.keep, e.twins };
        defer e.arena, e.keep, e.twins = before;
        if (e.keep == null) e.keep = e.arena;
        e.arena = arena;
        e.twins = .empty;
        const t = try e.query(q, scope, null);
        if (t.columns.len != types.len) return e.diag.fail("both sides need the same number of columns", .{});
        return e.convert(t, types, names);
    }

    fn rename(e: *Engine, t: *const Table, names: []const []const u8) Error!*const Table {
        if (names.len == 0) return t;
        if (names.len > t.columns.len) return e.diag.fail("there are more names than columns", .{});
        const result = try e.arena.create(Table);
        result.* = .{ .name = t.name, .columns = try e.arena.dupe(table.Column, t.columns), .rows = t.rows };
        for (result.columns[0..names.len], names) |*c, name| c.name = name;
        return result;
    }

    fn open(e: *Engine, q: *const sql.Select, names: ?*const Names) Error!*Block {
        const b = try e.arena.create(Block);
        b.* = .{ .e = e, .names = names, .outer = e.outer };
        b.where = q.where;
        for (q.from) |item| {
            try b.addFrom(item);
            if (b.row_condition) |x| try b.on.append(e.arena, x);
            b.row_condition = null;
        }
        if (q.from.len == 0) {
            // SELECT 1 has one row.
            const one = try e.arena.create(Table);
            one.* = .{ .name = "", .columns = &.{}, .rows = 1 };
            _ = try b.addRelation(.{ .name = "", .table = one, .kind = .inner });
        }
        for (0..b.relations.items.len) |i| try e.fetchMany(b, i, q);
        return b;
    }

    /// Reads the columns of a Parquet file that a query names. It could read each when it gets
    /// there, but all at once is faster.
    fn fetchMany(e: *Engine, b: *const Block, relation: usize, q: *const sql.Select) Error!void {
        const t = b.relations.items[relation].table;
        const file = for (t.columns) |c| {
            const base = c.base orelse continue;
            if (base.parquet) |p| break if (p.files.len == 0) p.file else return;
        } else return;
        var used: References = .{ .block = b, .of = relation, .columns = try e.arena.alloc(bool, t.columns.len) };
        @memset(used.columns, false);
        try used.query(q);
        for (b.on.items) |x| try used.visit(x);
        var columns: std.ArrayList(*table.Column) = .empty;
        var leaves: std.ArrayList(u32) = .empty;
        for (t.columns, used.columns) |c, wanted| {
            const base = if (wanted) c.base orelse continue else continue;
            const p = base.parquet orelse continue;
            if (p.file != file or p.files.len > 0 or !file.canRead(p.leaf)) continue;
            try columns.append(e.arena, base);
            try leaves.append(e.arena, p.leaf);
        }
        if (columns.items.len < 2) return;
        const since = e.start();
        try file.loadMany(columns.items, leaves.items, e.pool);
        e.note(since, "read {d} rows of {d} columns from {s}", .{ t.rows, columns.items.len, file.path });
    }

    fn lookup(e: *Engine, name: []const u8, names: ?*const Names) Error!*const Table {
        var scope = names;
        while (scope) |s| : (scope = s.outer) if (std.ascii.eqlIgnoreCase(s.name, name)) {
            if (s.used) |used| used.* = true;
            return s.table orelse e.diag.fail("{s} can only read itself on the right side of UNION, without ORDER BY or LIMIT", .{name});
        };
        if (e.catalog.find(name)) |i| return e.viewOf(&e.catalog.tables[i]);
        const others = try e.arena.alloc([]const u8, e.catalog.tables.len);
        for (others, e.catalog.tables) |*o, t| o.* = t.name;
        return e.diag.missing("table", name, others);
    }

    /// A stored table as queries see it.
    pub fn viewOf(e: *Engine, t: *Table) Error!*const Table {
        const view = try e.arena.create(Table);
        view.* = .{ .name = t.name, .columns = try e.arena.dupe(table.Column, t.columns), .rows = t.rows };
        for (view.columns, t.columns) |*c, *base| {
            c.declared = if (c.type.kind == .timestamp) 64 else c.type.bits;
            // A FLOAT stays one.
            if (c.type.kind == .bigint) c.type.bits = 64;
            c.type = try zoning.within(e.zone(), e.arena, c.type);
            if (base.saved.from != null or base.parquet != null) c.base = base else if (c.type.kind == .varchar) c.strings = try e.stringsOf(base);
        }
        return view;
    }

    pub fn zone(e: *const Engine) *const zoning.Zone {
        return if (e.zones) |z| z.session else &zoning.utc;
    }

    fn stringsOf(e: *Engine, base: *table.Column) Error!*const Strings {
        const strings = try e.arena.create(Strings);
        strings.* = if (base.texts) |all| .{ .items = all, .repeats = &base.equal } else .{ .items = base.dictionary.keys(), .lookup = &base.dictionary };
        return strings;
    }

    /// Reads a column of a view from its file, unless that was done before.
    fn fetch(e: *Engine, c: *table.Column, rows: usize) Error!void {
        const base = c.base orelse return;
        if (c.window != null and rows == 0) {
            if (c.type.kind == .varchar) c.strings = &Block.no_strings;
            c.base = null;
            return;
        }
        if (base.saved.from) |store| {
            const since = e.start();
            if (c.window) |w| {
                const count = (rows + storage.group_rows - 1) / storage.group_rows;
                // Before this has read as much as the whole column, that is read, and stays.
                if (c.type.kind != .varchar and base.saved.partly + count <= base.saved.segments.items.len) {
                    const part = try store.loadPart(e.arena, base, w.first, rows, e.pool, e.diag);
                    base.saved.partly += count;
                    e.note(since, "read {d} of {d} rows of the column {s} from {s}", .{ rows, w.all, base.name, store.path });
                    c.values = part.values;
                    c.valid = part.valid;
                    c.min = part.min;
                    c.max = part.max;
                    c.base = null;
                    return;
                }
            }
            const all = if (c.window) |w| w.all else rows;
            try store.load(base, all, e.pool, e.diag);
            e.note(since, "read {d} rows of the column {s} from {s}", .{ all, base.name, store.path });
        }
        if (base.parquet) |p| {
            const since = e.start();
            if (p.files.len > 0) try files.loadColumn(e, base) else try p.file.load(base, p.leaf, e.pool, e.diag);
            e.note(since, "read {d} rows of the column {s} from {s}", .{ rows, base.name, p.file.path });
        }
        c.values = base.values;
        c.valid = base.valid;
        c.min = base.min;
        c.max = base.max;
        if (c.window) |w| c.cut(w.first, rows, w.all);
        if (c.type.kind == .varchar) c.strings = try e.stringsOf(base);
        c.base = null;
    }
};

/// Tables that WITH gives a name.
const Names = struct {
    name: []const u8,
    /// Null while the first part of a recursive query runs, which cannot read it yet.
    table: ?*const Table,
    outer: ?*const Names,
    /// Set once somebody reads it.
    used: ?*bool = null,
};

/// Rows that a recursive query has found so far. `gpa` has the lists, `arena` the strings.
const Found = struct {
    gpa: Allocator,
    arena: Allocator,
    types: []const Type,
    names: []const []const u8,
    columns: []List,
    rows: u32 = 0,
    /// If no row may be there twice: for each row its number, counted from 1, below the 32 bits of
    /// its hash. 0 is a free place. The size is a power of two.
    seen: []u64 = &.{},

    const List = struct {
        /// For strings the position in `texts`.
        values: std.ArrayList(i64) = .empty,
        valid: std.ArrayList(bool) = .empty,
        texts: std.ArrayList([]const u8) = .empty,
    };

    fn deinit(f: *Found) void {
        for (f.columns) |*c| {
            c.values.deinit(f.gpa);
            c.valid.deinit(f.gpa);
            c.texts.deinit(f.gpa);
        }
        f.gpa.free(f.seen);
    }

    /// Adds the rows of `t`, or only those that are new. Returns whether these were all.
    fn add(f: *Found, t: *const Table, all: bool) Allocator.Error!bool {
        if (t.rows == 0) return true;
        const ids: ?[]const u32 = if (all) null else try f.news(t);
        defer if (ids) |x| f.gpa.free(x);
        const n = if (ids) |x| x.len else t.rows;
        for (f.columns, t.columns, f.types) |*to, from, kind| {
            const valid = try to.valid.addManyAsSlice(f.gpa, n);
            if (from.valid) |bits| {
                for (valid, 0..) |*v, i| v.* = table.getBit(bits, if (ids) |x| x[i] else i);
            } else @memset(valid, true);
            const values = try to.values.addManyAsSlice(f.gpa, n);
            if (kind.kind == .varchar) {
                const texts = try to.texts.addManyAsSlice(f.gpa, n);
                @memset(texts, "");
                for (values, texts, valid, 0..) |*v, *text, there, i| {
                    v.* = @intCast(f.rows + i);
                    // The text goes away with the step that made it.
                    if (there) text.* = try f.arena.dupe(u8, textAt(from, if (ids) |x| x[i] else i));
                }
            } else switch (from.values) {
                inline else => |items| if (ids) |x| {
                    for (values, x) |*v, id| v.* = items[id];
                } else for (values, items[0..n]) |*v, item| {
                    v.* = item;
                },
            }
        }
        f.rows += @intCast(n);
        return n == t.rows;
    }

    fn textAt(c: table.Column, row: usize) []const u8 {
        return switch (c.values) {
            inline else => |items| c.strings.?.items[@intCast(items[row])],
        };
    }

    /// The rows of `t` that are not there yet, each once. Notes them as seen.
    fn news(f: *Found, t: *const Table) Allocator.Error![]const u32 {
        const hashes = try f.gpa.alloc(u64, t.rows);
        defer f.gpa.free(hashes);
        @memset(hashes, 0);
        for (t.columns, f.types) |c, kind| {
            for (hashes, 0..) |*h, i| {
                const valid = if (c.valid) |bits| table.getBit(bits, i) else true;
                const x: u64 = if (!valid) 0x9e37 else if (kind.kind == .varchar) std.hash.Wyhash.hash(1, textAt(c, i)) else switch (c.values) {
                    inline else => |items| @bitCast(@as(i64, items[i])),
                };
                const mixed = (h.* ^ x) *% 0x9e3779b97f4a7c15;
                h.* = mixed ^ (mixed >> 32);
            }
        }
        const most = f.rows + t.rows;
        if (most * 2 > f.seen.len) {
            const larger = try f.gpa.alloc(u64, std.math.ceilPowerOfTwoAssert(usize, @max(most * 4, 64)));
            @memset(larger, 0);
            for (f.seen) |entry| if (entry != 0) {
                var at: usize = @intCast(entry >> 32);
                while (larger[at & (larger.len - 1)] != 0) at += 1;
                larger[at & (larger.len - 1)] = entry;
            };
            f.gpa.free(f.seen);
            f.seen = larger;
        }
        const ids = try f.gpa.alloc(u32, t.rows);
        errdefer f.gpa.free(ids);
        var n: usize = 0;
        const mask = f.seen.len - 1;
        for (hashes, 0..) |h, i| {
            if (i + 16 < hashes.len) @prefetch(&f.seen[@as(u32, @truncate(hashes[i + 16])) & mask], .{ .rw = .write });
            const short: u32 = @truncate(h);
            var at: usize = short;
            const found = while (true) : (at += 1) {
                const entry = f.seen[at & mask];
                if (entry == 0) break false;
                if (entry >> 32 == short and f.same(t, ids, i, @as(u32, @truncate(entry)) - 1)) break true;
            };
            if (found) continue;
            f.seen[at & mask] = @as(u64, short) << 32 | (f.rows + n + 1);
            ids[n] = @intCast(i);
            n += 1;
        }
        return f.gpa.realloc(ids, n);
    }

    /// Whether row `i` of `t` is the row `seen`, which `ids` has if it is new too.
    fn same(f: *const Found, t: *const Table, ids: []const u32, i: usize, seen: usize) bool {
        for (f.columns, t.columns, f.types) |old, c, kind| {
            const valid = if (c.valid) |bits| table.getBit(bits, i) else true;
            const new = seen >= f.rows;
            const other = if (new) ids[seen - f.rows] else 0;
            const there = if (!new) old.valid.items[seen] else if (c.valid) |bits| table.getBit(bits, other) else true;
            if (valid != there) return false;
            if (!valid) continue;
            if (kind.kind == .varchar) {
                if (!std.mem.eql(u8, textAt(c, i), if (new) textAt(c, other) else old.texts.items[seen])) return false;
            } else switch (c.values) {
                inline else => |items| if (items[i] != (if (new) items[other] else old.values.items[seen])) return false,
            }
        }
        return true;
    }

    /// The rows from `first` on.
    fn tableOf(f: *const Found, arena: Allocator, first: u32) Allocator.Error!*const Table {
        const rows = f.rows - first;
        const result = try arena.create(Table);
        result.* = .{ .name = "", .columns = try arena.alloc(table.Column, f.columns.len), .rows = rows };
        for (result.columns, f.columns, f.types, f.names) |*to, from, t, name| {
            to.* = .{ .name = name, .type = t };
            const values = from.values.items[first..];
            const valid = from.valid.items[first..];
            const text = t.kind == .varchar;
            if (text) {
                const strings = try arena.create(Strings);
                const equal = try arena.create(table.Equal);
                equal.* = .unknown;
                strings.* = .{ .items = try arena.dupe([]const u8, from.texts.items[first..]), .repeats = equal, .temporary = true };
                to.strings = strings;
            }
            if (rows == 0) continue;
            const offset: i64 = if (text) first else 0;
            to.min, to.max = std.mem.minMax(i64, values);
            to.min -= offset;
            to.max -= offset;
            to.values = try .alloc(arena, rows, to.min, to.max);
            switch (to.values) {
                inline else => |items| for (items, values) |*v, x| {
                    v.* = @intCast(x - offset);
                },
            }
            if (std.mem.indexOfScalar(bool, valid, false) != null) {
                const bits = try arena.alloc(u64, table.bitWords(rows));
                @memset(bits, std.math.maxInt(u64));
                for (valid, 0..) |v, i| if (!v) table.clearBit(bits, i);
                to.valid = bits;
            }
        }
        return result;
    }
};

const Relation = struct {
    name: []const u8,
    table: *const Table,
    kind: run.JoinKind,
    /// Subqueries that became joins cannot be seen by name.
    visible: bool = true,
    /// Rows can be absent, after an outer join.
    optional: bool = false,
    on: ?*const Expr = null,
    /// Conditions on this relation alone.
    filters: std.ArrayList(NodeIndex) = .empty,
    /// For kinds other than inner: what must be equal, and what else must hold.
    outer_keys: std.ArrayList(NodeIndex) = .empty,
    inner_keys: std.ArrayList(NodeIndex) = .empty,
    residual: std.ArrayList(NodeIndex) = .empty,

    /// About how many rows the filters leave.
    expected: usize = 0,
    parent: ?usize = null,
    attached: bool = false,
    children: std.ArrayList(usize) = .empty,
};

const Edge = struct { a: usize, b: usize, a_key: NodeIndex, b_key: NodeIndex, used: bool = false };

/// Expressions of a subquery that are columns of its result.
const Alias = struct { expr: *const Expr, node: NodeIndex };

/// What a query groups by, and what it computes for each group.
/// An aggregate of `aggregation.list` with its arguments.
const Other = struct {
    function: *const aggregation.Function,
    args: []const NodeIndex,
    filter: ?NodeIndex,
    order: []const NodeIndex,
    /// The directions, where the columns count from the first one of `order`.
    directions: []const run.OrderKey,
    input: aggregation.Input,
    /// Without strings if they are new.
    info: run.ColumnInfo,
};

const Grouping = struct {
    block: *Block,
    keys: std.ArrayList(NodeIndex) = .empty,
    aggregates: std.ArrayList(Item) = .empty,
    items: []const sql.SelectItem,
    /// Which keys the groups have, for ROLLUP and the like. The result then has one more column with
    /// the number of the set.
    sets: []const Set = &.{},

    const Item = struct {
        func: sql.AggregateFn,
        arg: ?NodeIndex,
        distinct: bool,
        /// For `other`: what the query says, and what it became.
        expr: ?*const Expr = null,
        more: ?*const Other = null,
    };

    fn key(g: *Grouping, node: NodeIndex) Allocator.Error!void {
        for (g.keys.items) |k| if (k == node) return;
        try g.keys.append(g.block.e.arena, node);
    }

    fn aggregate(g: *Grouping, e: *const Expr) Error!usize {
        const a = e.aggregate;
        if (a.more) |m| {
            for (g.aggregates.items, 0..) |other, i| if (other.expr) |x| if (sql.equal(x, e)) return i;
            try g.aggregates.append(g.block.e.arena, .{ .func = .other, .arg = null, .distinct = false, .expr = e, .more = try g.block.otherAggregate(m) });
            return g.aggregates.items.len - 1;
        }
        const arg = if (a.arg) |x| try g.block.value(x) else null;
        if (a.func == .sum and arg != null and (g.block.at(arg.?).type.is(.wide) or g.block.at(arg.?).type.same(.{ .kind = .varchar, .form = .big }))) {
            for (g.aggregates.items, 0..) |other, i| if (other.expr) |x| if (sql.equal(x, e)) return i;
            const more: Expr.More = .{ .function = aggregation.find(if (g.block.at(arg.?).type.is(.big)) "big_sum" else "wide_sum").?, .args = try g.block.e.arena.dupe(*const Expr, &.{a.arg.?}), .distinct = a.distinct };
            try g.aggregates.append(g.block.e.arena, .{ .func = .other, .arg = null, .distinct = false, .expr = e, .more = try g.block.otherAggregate(&more) });
            return g.aggregates.items.len - 1;
        }
        const as_double = arg != null and ((a.func == .avg and Block.isLarge(g.block.at(arg.?).type)) or (a.func == .sum and g.block.at(arg.?).type.is(.big)));
        // A cast is another node each time.
        if (as_double) for (g.aggregates.items, 0..) |other, i| if (other.expr) |x| if (sql.equal(x, e)) return i;
        const item: Item = .{
            .func = a.func,
            .arg = if (as_double) try g.block.toDouble(arg.?) else arg,
            .expr = if (as_double) e else null,
            .distinct = a.distinct and a.func != .min and a.func != .max,
        };
        for (g.aggregates.items, 0..) |other, i| if (std.meta.eql(item, other)) return i;
        try g.aggregates.append(g.block.e.arena, item);
        return g.aggregates.items.len - 1;
    }

    /// Finds all aggregates in an expression.
    fn collect(g: *Grouping, e: *const Expr) Error!void {
        switch (e.*) {
            .aggregate => _ = try g.aggregate(e),
            else => try walk(e, g, collect),
        }
    }
};

/// Calls `f` for the parts of an expression, but not for subqueries.
pub fn walk(e: *const Expr, context: anytype, comptime f: fn (@TypeOf(context), *const Expr) Error!void) Error!void {
    switch (e.*) {
        .column, .columns, .place, .null, .boolean, .number, .double, .date, .timestamp, .string, .interval, .exists, .scalar => {},
        .binary => |x| {
            try f(context, x.left);
            try f(context, x.right);
        },
        .not, .is_null => |x| try f(context, x),
        .between => |x| {
            try f(context, x.value);
            try f(context, x.low);
            try f(context, x.high);
        },
        .case => |x| {
            if (x.operand) |o| try f(context, o);
            for (x.branches) |b| {
                try f(context, b.condition);
                try f(context, b.value);
            }
            if (x.otherwise) |o| try f(context, o);
        },
        .in_list => |x| {
            try f(context, x.value);
            for (x.items) |i| try f(context, i);
        },
        .in_query => |x| try f(context, x.value),
        .like => |x| {
            try f(context, x.value);
            try f(context, x.pattern);
        },
        .cast => |x| try f(context, x.value),
        .call => |x| for (x.args) |a| try f(context, a),
        .aggregate => |x| {
            if (x.arg) |a| try f(context, a);
            if (x.more) |m| try walkMore(m, context, f);
        },
        .window => |x| {
            if (x.more) |m| try walkMore(m, context, f);
            for (x.args) |a| try f(context, a);
            for (x.over.partition) |a| try f(context, a);
            for (x.over.order) |o| try f(context, o.expr);
            for (x.order) |o| try f(context, o.expr);
            if (x.over.frame.start.offset) |o| try f(context, o);
            if (x.over.frame.end.offset) |o| try f(context, o);
        },
    }
}

fn walkMore(m: *const Expr.More, context: anytype, comptime f: fn (@TypeOf(context), *const Expr) Error!void) Error!void {
    for (m.args) |a| try f(context, a);
    for (m.order) |o| try f(context, o.expr);
    if (m.filter) |x| try f(context, x);
    if (m.constant) |x| try f(context, x);
}

pub fn hasWindow(e: *const Expr) bool {
    var finder: struct {
        found: bool = false,
        fn visit(s: *@This(), x: *const Expr) Error!void {
            if (x.* == .window) s.found = true else try walk(x, s, visit);
        }
    } = .{};
    finder.visit(e) catch {};
    return finder.found;
}

/// Whether an expression may need the rows to be settled to build text for each of them. In WHERE,
/// it is better if the other conditions have dropped rows before.
/// Whether a function may be computed for each row, and not in vectors or for each string.
fn perRow(name: []const u8, args: []const *const Expr) bool {
    for ([_][]const u8{ "concat", "concat_ws", "random", "nextval", "to_days", "to_months", "to_years", "to_hours", "to_minutes", "to_seconds", "to_weeks", "unnest", "list_aggregate", "array_aggregate", sql.lambda }) |known| if (std.ascii.eqlIgnoreCase(known, name)) return true;
    if (nesting.find(name)) |op| if (!nesting.isShared(op, name)) return true;
    var varying: usize = 0;
    for (args) |a| {
        varying += @intFromBool(!isConstant(a));
        if (a.* == .call and a.call.name.ptr == sql.lambda.ptr) return true;
    }
    var text = false;
    var from: usize = 0;
    while (functions.find(name, args.len, from)) |i| : (from = i + 1) {
        if (varying > 1) return true;
        for (args, functions.list[i].takes) |a, kind| if (kind == .text and !isConstant(a)) {
            text = true;
        };
        if (!text and varying > 0) return true;
    }
    return false;
}

pub fn hasColumns(e: *const Expr) bool {
    var finder: struct {
        found: bool = false,
        fn visit(s: *@This(), x: *const Expr) Error!void {
            if (x.* == .column or x.* == .place) s.found = true else try walk(x, s, visit);
        }
    } = .{};
    finder.visit(e) catch {};
    return finder.found;
}

fn isConstant(e: *const Expr) bool {
    return switch (e.*) {
        .null, .boolean, .number, .double, .date, .timestamp, .string, .interval => true,
        else => false,
    };
}

fn buildsText(e: *const Expr) bool {
    var finder: struct {
        found: bool = false,
        fn visit(s: *@This(), x: *const Expr) Error!void {
            const builds = switch (x.*) {
                .binary => |y| y.op == .concat,
                .cast => |y| y.type.kind == .varchar,
                .call => |y| perRow(y.name, y.args),
                else => false,
            };
            if (builds) s.found = true else try walk(x, s, visit);
        }
    } = .{};
    finder.visit(e) catch {};
    return finder.found;
}

pub fn hasAggregate(e: *const Expr) bool {
    var finder: struct {
        found: bool = false,
        fn visit(s: *@This(), x: *const Expr) Error!void {
            if (x.* == .aggregate) s.found = true else try walk(x, s, visit);
        }
    } = .{};
    finder.visit(e) catch {};
    return finder.found;
}

/// The query around another one, whose names that one can use.
const Outer = struct {
    block: *Block,
    rows: Rows = .probe,
    /// Whether something has asked for a name while there was no row.
    touched: bool = false,
    reads: std.ArrayList(Read) = .empty,
    /// Lives as long as the rows outside. The arena of one run does not.
    arena: Allocator,

    const Rows = union(enum) {
        /// Nothing can be read yet: it is only asked whether something would be.
        probe,
        /// There is no row at all, so only the types count.
        none,
        row: usize,
        /// Each row inside belongs to one of these outside.
        all: []const u32,
    };
    const Read = struct { name: @FieldType(Expr, "column"), column: table.Column, node: ?NodeIndex = null };

    /// Values that have no name outside have one of these tables.
    const given = "\x00given";

    /// The values of a name for all rows outside.
    fn read(o: *Outer, name: @FieldType(Expr, "column")) Error!*Read {
        for (o.reads.items) |*r| if (sql.equal(r.name, name)) return r;
        const e = o.block.e;
        const before = .{ e.arena, e.keep, e.twins, e.outer };
        defer e.arena, e.keep, e.twins, e.outer = before;
        e.arena = o.arena;
        e.twins = .empty;
        e.outer = o.block.outer;
        const node = try o.block.value(try e.node_(.{ .column = name }));
        return o.add(name, node);
    }

    fn add(o: *Outer, name: @FieldType(Expr, "column"), node: NodeIndex) Error!*Read {
        const t = try o.block.evaluate(&.{node});
        try o.reads.append(o.arena, .{ .name = name, .column = t.columns[0] });
        return &o.reads.items[o.reads.items.len - 1];
    }

    /// The same for rows in which everything that was read is the same.
    fn key(o: *const Outer, row: usize, out: *std.ArrayList(u8)) Allocator.Error!void {
        out.clearRetainingCapacity();
        for (o.reads.items) |r| {
            const known = r.column.valid == null or table.getBit(r.column.valid.?, row);
            const v: i64 = if (!known) 0 else switch (r.column.values) {
                inline else => |items| items[row],
            };
            try out.append(o.arena, @intFromBool(known));
            try out.appendSlice(o.arena, std.mem.asBytes(&v));
        }
    }
};

/// What a subquery gives for each row outside. Equal rows share one of the results.
const Results = struct {
    e: *Engine,
    arena: Allocator,
    /// Which result each row has.
    of: []u32 = &.{},
    /// Where the rows of each result start.
    starts: std.ArrayList(u32) = .empty,
    rows: usize = 0,
    names: []const []const u8 = &.{},
    types: []Type = &.{},
    cells: []std.ArrayList(boxed.Cell) = &.{},

    fn take(r: *Results, t: *const Table) Error!void {
        const arena = r.arena;
        if (r.starts.items.len == 0) {
            const names = try arena.alloc([]const u8, t.columns.len);
            r.types = try arena.alloc(Type, t.columns.len);
            r.cells = try arena.alloc(std.ArrayList(boxed.Cell), t.columns.len);
            for (names, r.types, r.cells, t.columns) |*name, *to, *list, c| {
                name.* = try arena.dupe(u8, c.name);
                to.* = .{ .kind = .bigint, .bits = 0 };
                list.* = .empty;
            }
            r.names = names;
        }
        try r.starts.append(arena, @intCast(r.rows));
        if (r.rows + t.rows >= vector.absent) return error.OutOfMemory;
        r.rows += t.rows;
        for (r.types, r.cells, t.columns) |*to, *list, *c| {
            try r.e.fetch(c, t.rows);
            // What is only NULL has no say in the type, unless nothing else has.
            const empty = Engine.allNull(c.*, t.rows);
            const type_ = if (empty and !to.isUnknown()) to.* else try keepType(arena, c.type);
            if (!to.isUnknown() and !to.same(type_)) {
                const both = try boxed.common(arena, to.*, type_) orelse return r.e.diag.fail("the subquery gives {s} for some rows and {s} for others", .{ to.word(), type_.word() });
                for (list.items) |*cell| cell.* = if (cell.* == .null) .null else try boxed.cast(arena, to.*, both, cell.*) orelse .null;
                to.* = both;
            } else if (to.isUnknown()) to.* = type_;
            for (0..t.rows) |row| {
                const cell = boxedCell(c, row);
                try list.append(arena, switch (cell) {
                    .null => .null,
                    else => own: {
                        const x = if (c.type.same(to.*)) cell else try boxed.cast(arena, c.type, to.*, cell) orelse boxed.Cell.null;
                        break :own if (x == .bytes) .{ .bytes = try arena.dupe(u8, x.bytes) } else x;
                    },
                });
            }
        }
    }

    fn count(r: *const Results, i: usize) usize {
        return (if (i + 1 < r.starts.items.len) r.starts.items[i + 1] else r.rows) - r.starts.items[i];
    }

    fn tableOf(r: *const Results) Error!*const Table {
        const t = try r.arena.create(Table);
        t.* = .{ .name = "", .columns = try r.arena.alloc(table.Column, r.types.len), .rows = r.rows };
        for (t.columns, r.types, r.cells, r.names) |*c, type_, list, name| {
            c.* = try columnOf(r.arena, type_, list.items);
            c.name = name;
        }
        return t;
    }
};

/// A type whose parts live as long as the arena.
fn keepType(arena: Allocator, t: Type) Allocator.Error!Type {
    const from = t.parts orelse return t;
    const parts = try arena.create(table.Parts);
    const names = try arena.alloc([]const u8, from.names.len);
    for (names, from.names) |*to, name| to.* = try arena.dupe(u8, name);
    const types = try arena.alloc(Type, from.types.len);
    for (types, from.types) |*to, x| to.* = try keepType(arena, x);
    parts.* = from.*;
    parts.names = names;
    parts.types = types;
    var result = t;
    result.parts = parts;
    return result;
}

fn boxedCell(c: *const table.Column, row: usize) boxed.Cell {
    if (c.valid) |bits| if (!table.getBit(bits, row)) return .null;
    const v: i64 = switch (c.values) {
        inline else => |items| items[row],
    };
    return if (c.strings) |s| .{ .bytes = s.items[@intCast(v)] } else .{ .int = v };
}

/// The relations of one FROM clause, and the expressions over them.
pub const Block = struct {
    /// WHERE, for files that can leave out rows it would drop.
    where: ?*const Expr = null,
    e: *Engine,
    names: ?*const Names,
    nodes: std.ArrayList(Node) = .empty,
    relations: std.ArrayList(Relation) = .empty,
    /// Conditions from ON clauses of inner joins.
    on: std.ArrayList(*const Expr) = .empty,
    conjuncts: std.ArrayList(NodeIndex) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    aliases: []const Alias = &.{},
    /// What has been bound, since nodes with dictionaries of their own are never equal.
    bound: std.ArrayList(Alias) = .empty,
    /// Set if the relation is the result of grouping.
    grouping: ?*Grouping = null,
    /// Columns of joins with USING.
    merged: std.ArrayList(Merged) = .empty,
    /// The rows that are left of the relations so far, if they were joined already.
    settled: ?*const run.JoinTable = null,
    settled_set: Set = 0,
    /// Whether the settled rows are all rows of the first relation, in their order.
    in_order: bool = false,
    /// A relation with one row for each settled row, in the same order.
    aligned: ?usize = null,
    /// The SELECT list, for conditions that use its names.
    items: []const sql.SelectItem = &.{},
    /// Whether these names can stand for window functions.
    qualifying: bool = false,
    /// The relations that something still reads after the conditions without subqueries.
    referenced: Set = std.math.maxInt(Set),
    /// Joins the relation that was added last to the one whose lists it has.
    row_condition: ?*const Expr = null,
    busy: bool = false,
    /// Where names are looked up that no relation has.
    outer: ?*Outer = null,
    /// The block that this one is a copy of.
    origin: ?*const Block = null,

    fn fail(b: *Block, comptime fmt: []const u8, args: anytype) error{Sql} {
        return b.e.diag.fail(fmt, args);
    }

    fn addRelation(b: *Block, r: Relation) Error!usize {
        if (b.relations.items.len == 64) return b.fail("a query can join up to 64 tables", .{});
        try b.relations.append(b.e.arena, r);
        return b.relations.items.len - 1;
    }

    /// Two columns that count as one if a query names them without a table.
    const Merged = struct {
        name: []const u8,
        /// The one that `*` shows, and the one that it leaves out.
        shown: Place,
        hidden: Place,
        /// Where the value comes from. Null if it can come from both.
        source: ?Place,
    };

    fn placeOf(b: *Block, place: Place) Error!*const Expr {
        const e = try b.e.arena.create(Expr);
        e.* = .{ .place = .{ .relation = place.relation, .column = place.column } };
        return e;
    }

    /// The condition of a join. The right side is the last relation.
    fn joinCondition(b: *Block, j: @FieldType(sql.From, "join"), first: usize) Error!?*const Expr {
        const arena = b.e.arena;
        const last = b.relations.items.len - 1;
        const right = b.relations.items[last].table;
        var names: std.ArrayList([]const u8) = .empty;
        try names.appendSlice(arena, j.using);
        if (j.natural) {
            for (right.columns) |c| for (b.relations.items[first..last]) |r| if (r.table.find(c.name) != null) {
                try names.append(arena, c.name);
                break;
            };
            if (names.items.len == 0) return b.fail("a NATURAL JOIN needs columns with the same name", .{});
        }
        if (names.items.len == 0) return j.on;
        var result: ?*const Expr = null;
        for (names.items) |name| {
            const own: Place = .{ .relation = last, .column = right.find(name) orelse return b.fail("the right side of the join has no column {s}", .{name}) };
            // A column that was merged before is one column.
            var left: ?Place = null;
            for (b.relations.items[first..last], first..) |r, i| {
                const column = r.table.find(name) orelse continue;
                const place: Place = .{ .relation = i, .column = column };
                const hidden = for (b.merged.items) |m| {
                    if (std.meta.eql(m.hidden, place)) break true;
                } else false;
                if (hidden) continue;
                if (left != null) return b.fail("the column {s} is ambiguous", .{name});
                left = place;
            }
            var other = left orelse return b.fail("the left side of the join has no column {s}", .{name});
            var source: ?Place = if (j.kind == .full) null else if (j.kind == .right) own else other;
            const shown = other;
            for (b.merged.items, 0..) |m, i| if (std.meta.eql(m.shown, shown)) {
                if (j.kind == .full) return b.fail("USING after a FULL JOIN with USING on the same column is not supported yet", .{});
                if (j.kind != .right) source = m.source orelse m.shown;
                other = m.source orelse m.shown;
                _ = b.merged.orderedRemove(i);
                // Still hidden, but no longer what the name means.
                try b.merged.append(arena, .{ .name = "", .shown = m.shown, .hidden = m.hidden, .source = m.source });
                break;
            };
            try b.merged.append(arena, .{ .name = name, .shown = shown, .hidden = own, .source = source });
            const equal = try arena.create(Expr);
            equal.* = .{ .binary = .{ .op = .eq, .left = try b.placeOf(other), .right = try b.placeOf(own) } };
            if (result) |before| {
                const both_ = try arena.create(Expr);
                both_.* = .{ .binary = .{ .op = .@"and", .left = before, .right = equal } };
                result = both_;
            } else result = equal;
        }
        return result;
    }

    fn mergedColumn(b: *const Block, name: @FieldType(Expr, "column")) ?Merged {
        if (name.table != null) return null;
        for (b.merged.items) |m| if (std.ascii.eqlIgnoreCase(m.name, name.name)) return m;
        return null;
    }

    /// Runs a RIGHT or FULL JOIN of everything so far with the last relation. First as a left join,
    /// and then the rows of the right side that found no partner come after.
    fn outerJoin(b: *Block, full: bool) Error!void {
        const arena = b.e.arena;
        const last = b.relations.items.len - 1;
        for (b.on.items) |on| try b.addWhere(on);
        b.on = .empty;
        try b.settle(true);
        const joined = b.settled.?;
        const rows = b.relations.items[last].table.rows;
        const column = std.mem.indexOfScalar(u32, joined.relations, @intCast(last)).?;
        const found = try arena.alloc(u64, table.bitWords(rows));
        @memset(found, 0);
        var kept: usize = 0;
        if (joined.rows > 0) for (joined.ids[column]) |id| if (id != vector.absent) {
            found[id / 64] |= @as(u64, 1) << @intCast(id % 64);
            kept += 1;
        };
        if (full) kept = joined.rows;
        var missing: usize = rows;
        for (found) |word| missing -= @popCount(word);
        const ids = try arena.alloc([]u32, joined.relations.len);
        for (ids, 0..) |*to, k| {
            to.* = try arena.alloc(u32, kept + missing);
            var n: usize = 0;
            if (joined.rows > 0) if (full) {
                @memcpy(to.*[0..joined.rows], joined.ids[k]);
                n = joined.rows;
            } else for (joined.ids[k], joined.ids[column]) |id, partner| if (partner != vector.absent) {
                to.*[n] = id;
                n += 1;
            };
            if (k != column) {
                @memset(to.*[n..], vector.absent);
            } else for (0..rows) |row| if (!table.getBit(found, row)) {
                to.*[n] = @intCast(row);
                n += 1;
            };
        }
        const t = try arena.create(run.JoinTable);
        t.* = .{ .relations = joined.relations, .rows = kept + missing, .ids = ids };
        if (t.rows >= vector.absent) return error.OutOfMemory;
        b.settled = t;
        for (b.relations.items, 0..) |*r, i| {
            r.kind = .inner;
            r.optional = full or i != last;
        }
        // Columns can be NULL now that could not before.
        b.nodes = .empty;
        b.bound = .empty;
    }

    fn addFrom(b: *Block, item: *const sql.From) Error!void {
        const e = b.e;
        switch (item.*) {
            .table => |t| {
                var from = try e.lookup(t.name, b.names);
                var scope = b.names;
                // Only a stored table has the groups that its columns say.
                const stored_ = while (scope) |s| : (scope = s.outer) {
                    if (std.ascii.eqlIgnoreCase(s.name, t.name)) break false;
                } else true;
                if (b.where) |w| if (stored_ and t.columns.len == 0) {
                    from = try files.narrow(e, from, t.alias, w);
                };
                _ = try b.addRelation(.{ .name = t.alias, .table = try e.rename(from, t.columns), .kind = .inner });
            },
            .file => |x| _ = try b.addRelation(.{ .name = x.alias, .table = try e.rename(try files.read(e, item, b.where), x.columns), .kind = .inner }),
            .query => |q| {
                const lateral = q.select.unnests and b.relations.items.len > 0 and hasColumns(q.select.items[0].expr.expr);
                if (lateral) {
                    var reads: References = .{ .block = b };
                    try reads.visit(q.select.items[0].expr.expr);
                    if (@popCount(reads.set) != 1) return b.lateralJoin(item, null, false);
                    return b.unnestNext(q.select.items[0].expr.expr.call.args[0], q.alias, q.columns);
                }
                if (b.readsBefore(item)) return b.lateralJoin(item, null, false);
                _ = try b.addRelation(.{ .name = q.alias, .table = try e.rename(try e.subquery(q.select, b.names), q.columns), .kind = .inner });
            },
            .values => |v| _ = try b.addRelation(.{ .name = v.alias, .table = try e.rename(try e.constants(v.rows), v.columns), .kind = .inner }),
            .series => |x| {
                if (b.readsBefore(item)) return b.lateralJoin(item, null, false);
                _ = try b.addRelation(.{ .name = x.alias, .table = try e.rename(try e.series(x), x.columns), .kind = .inner });
            },
            .set => |x| {
                var left = try e.query(x.left, b.names, null);
                var right = try e.query(x.right, b.names, null);
                if (x.by_name) try e.matchNames(&left, &right);
                const result = if (x.all and x.op != .@"union") try e.withCounts(x.op, left, right) else try e.setOperation(x.op, x.all, left, right);
                _ = try b.addRelation(.{ .name = "", .table = result, .kind = .inner });
            },
            .summary => |x| {
                const t = try e.subquery(x.select, b.names);
                _ = try b.addRelation(.{ .name = "", .table = if (x.what == .describe) try e.describe(t.columns) else try e.summarize(t), .kind = .inner });
            },
            .system => |x| _ = try b.addRelation(.{ .name = "", .table = try e.system(x), .kind = .inner }),
            .pivot => |x| _ = try b.addRelation(.{ .name = "", .table = try e.pivot(x, b.names), .kind = .inner }),
            .join => |j| {
                const first = b.relations.items.len;
                const near = j.kind == .positional or j.kind == .asof or j.kind == .asof_left;
                // Which rows meet there depends on those that WHERE drops.
                const where = b.where;
                if (near) b.where = null;
                defer b.where = where;
                try b.addFrom(j.left);
                const special = j.kind != .inner or j.using.len > 0 or j.natural;
                if (special and j.right.* == .join) return b.fail("a join on the right side of an outer join, or one with USING, is not supported yet", .{});
                if (near) return b.nearJoin(j, first);
                const outer = j.kind == .right or j.kind == .full;
                if (b.readsBefore(j.right)) {
                    if (outer or special and j.kind != .left or j.using.len > 0 or j.natural) return b.fail("LATERAL is only supported with INNER, LEFT and CROSS JOIN, and ON", .{});
                    return b.lateralJoin(j.right, j.on, j.kind == .left);
                }
                if (outer and first > 0) return b.fail("a RIGHT or FULL JOIN must come first in FROM", .{});
                try b.addFrom(j.right);
                var on = if (special) try b.joinCondition(j, first) else j.on;
                if (b.row_condition) |x| {
                    if (outer) return b.fail("unnest on the right side of a RIGHT or FULL JOIN cannot read the left side", .{});
                    on = if (on) |y| try operation(e.arena, .@"and", x, y) else x;
                    b.row_condition = null;
                }
                if (j.kind == .inner) {
                    if (on) |x| try b.on.append(e.arena, x);
                    return;
                }
                const r = &b.relations.items[b.relations.items.len - 1];
                r.kind = .left;
                r.optional = true;
                r.on = on;
                if (outer) try b.outerJoin(j.kind == .full);
            },
        }
    }

    /// unnest(x) in FROM, where x is a column of a table before it, or made of its columns. Both
    /// get the number of the row, by which they are joined.
    fn unnestNext(b: *Block, list: *const Expr, alias: []const u8, names: []const []const u8) Error!void {
        const e = b.e;
        var reads: References = .{ .block = b };
        try reads.visit(list);
        if (@popCount(reads.set) == 0) {
            _ = try b.value(list); // says which column there is not
            return b.fail("unnest in FROM needs a list of a table before it", .{});
        }
        if (@popCount(reads.set) > 1) return b.fail("unnest in FROM can only read one table yet", .{});
        const i: usize = @ctz(reads.set);
        const r = &b.relations.items[i];
        const inner = try e.blockOf(r.table);
        inner.relations.items[0].name = r.name;
        const t = try inner.collect(&.{try inner.value(list)}, &.{"unnest"});
        const rows = try explode(e, t, &.{true});
        const own = r.table.columns.len;
        const numbered = try e.gather(r.table, try b.positions(r.table.rows), true);
        const name: []const []const u8 = if (names.len > 0) names else try e.arena.dupe([]const u8, &.{alias});
        if (name.len != 1) return b.fail("unnest gives one column", .{});
        rows.columns[0].name = name[0];
        b.relations.items[i].table = numbered;
        const k = try b.addRelation(.{ .name = alias, .table = rows, .kind = .inner });
        b.row_condition = try operation(e.arena, .eq, try b.placeOf(.{ .relation = i, .column = own }), try b.placeOf(.{ .relation = k, .column = 1 }));
    }

    /// Whether something in FROM needs the tables before it.
    fn readsBefore(b: *const Block, item: *const sql.From) bool {
        return b.relations.items.len > 0 and switch (item.*) {
            .query => |q| q.select.lateral,
            .series => |x| hasColumns(x.start) or hasColumns(x.end) or hasColumns(x.step),
            else => false,
        };
    }

    /// LATERAL: runs once for each different row of the tables before it. With `keep`, rows without
    /// a partner stay.
    fn lateralJoin(b: *Block, item: *const sql.From, on: ?*const Expr, keep: bool) Error!void {
        const e = b.e;
        const arena = e.arena;
        for (b.on.items) |x| try b.addWhere(x);
        b.on = .empty;
        const q = try arena.create(sql.Select);
        q.* = .{ .items = try arena.dupe(sql.SelectItem, &.{.{ .star = null }}), .from = try arena.dupe(*const sql.From, &.{item}), .where = if (keep) on else null };
        const results = try b.forEachRow(q, &.{}, false);
        const before = b.settled.?;
        var total: usize = 0;
        for (results.of) |i| total += @max(results.count(i), @intFromBool(keep));
        if (total >= vector.absent) return error.OutOfMemory;
        const n = b.relations.items.len;
        // The query has given the columns their names.
        const alias = switch (item.*) {
            inline .query, .series => |x| x.alias,
            else => "",
        };
        _ = try b.addRelation(.{ .name = alias, .table = try results.tableOf(), .kind = .inner, .optional = keep, .attached = true });
        const t = try arena.create(run.JoinTable);
        const all = try arena.alloc([]u32, before.relations.len + 1);
        for (all) |*ids| ids.* = try arena.alloc(u32, total);
        t.* = .{ .relations = try std.mem.concat(arena, u32, &.{ before.relations, &.{@as(u32, @intCast(n))} }), .rows = total, .ids = all };
        var at_: usize = 0;
        for (results.of, 0..) |i, row| {
            const count = results.count(i);
            for (0..@max(count, @intFromBool(keep))) |k| {
                for (all[0..before.relations.len], before.ids[0..before.relations.len]) |to, from| to[at_] = from[row];
                all[before.relations.len][at_] = if (count == 0) vector.absent else @intCast(results.starts.items[i] + k);
                at_ += 1;
            }
        }
        b.settled = t;
        b.settled_set |= single(n);
        b.in_order = false;
        b.aligned = null;
        // Rows are others now, so what was computed for them is not valid anymore.
        b.nodes = .empty;
        b.bound = .empty;
        if (!keep) if (on) |x| try b.on.append(arena, x);
    }

    /// Joins that find at most one row for each row of the left side, by its number. Both sides
    /// get a column with the number of the row, which `*` does not show.
    fn nearJoin(b: *Block, j: @FieldType(sql.From, "join"), first: usize) Error!void {
        const e = b.e;
        const left_n = b.relations.items.len - first;
        if (left_n == 0) return b.fail("only one table can be on the left side of this join yet", .{});
        try b.addFrom(j.right);
        if (b.relations.items.len != first + left_n + 1) return b.fail("only one table can be on the right side of this join yet", .{});
        if (left_n > 1) return b.nearJoinMany(j, first, left_n);
        const relations = b.relations.items[first..][0..2];
        var on_ = j.on;
        if (j.using.len > 0) {
            for (j.using) |name| {
                const left = try e.node_(.{ .column = .{ .table = relations[0].name, .name = name } });
                const right = try e.node_(.{ .column = .{ .table = relations[1].name, .name = name } });
                const same = try operation(e.arena, .eq, left, right);
                on_ = if (on_) |before| try operation(e.arena, .@"and", before, same) else same;
            }
            for (relations[0].table.columns) |c| {
                if (relations[1].table.find(c.name) == null) continue;
                const used = for (j.using) |name| {
                    if (std.ascii.eqlIgnoreCase(name, c.name)) break true;
                } else false;
                if (used) continue;
                const left = try e.node_(.{ .column = .{ .table = relations[0].name, .name = c.name } });
                const right = try e.node_(.{ .column = .{ .table = relations[1].name, .name = c.name } });
                const near = try operation(e.arena, .ge, left, right);
                on_ = if (on_) |before| try operation(e.arena, .@"and", before, near) else near;
            }
        }
        const left = relations[0].table;
        const right = relations[1].table;
        const none = vector.absent;
        const rows = if (j.kind == .positional) @max(left.rows, right.rows) else left.rows;
        const ids = try e.arena.alloc(u32, rows);
        for (ids, 0..) |*id, i| id.* = if (i < left.rows) @intCast(i) else none;
        const others = try e.arena.alloc(u32, rows);
        if (j.kind == .positional) {
            for (others, 0..) |*id, i| id.* = if (i < right.rows) @intCast(i) else none;
        } else try b.nearest(on_.?, first, others);
        relations[0].table = try e.gather(left, ids, j.kind == .positional);
        relations[1].table = try e.gather(right, others, j.kind == .positional);
        if (j.using.len > 0) _ = try b.joinCondition(j, first);
        const on = try operation(e.arena, .eq, try b.placeOf(.{ .relation = first, .column = left.columns.len }), try b.placeOf(.{ .relation = first + 1, .column = right.columns.len }));
        if (j.kind != .asof_left) return b.on.append(e.arena, on);
        relations[1].kind = .left;
        relations[1].optional = true;
        relations[1].on = on;
    }

    /// ASOF or POSITIONAL JOIN after the left side is already more than one table.
    fn nearJoinMany(b: *Block, j: @FieldType(sql.From, "join"), first: usize, left_n: usize) Error!void {
        const e = b.e;
        if (j.kind == .positional) return b.fail("only one table can be on the left side of this join yet", .{});
        if (j.using.len > 0) return b.fail("ASOF JOIN with USING is not supported yet", .{});
        const left = try e.arena.create(Block);
        left.* = .{ .e = e, .names = b.names, .outer = b.outer };
        for (b.relations.items[first..][0..left_n]) |r| _ = try left.addRelation(r);
        try left.settle(true);
        const settled = left.settled orelse return b.fail("only one table can be on the left side of this join yet", .{});
        const right = b.relations.items[first + left_n].table;
        const none = vector.absent;
        const others = try e.arena.alloc(u32, settled.rows);
        try b.nearestOn(j.on.?, left, first + left_n, others);
        for (b.relations.items[first..][0..left_n], 0..) |*r, i| {
            r.table = try e.gather(r.table, settled.ids[i][0..settled.rows], false);
        }
        const right_ids = try e.arena.alloc(u32, settled.rows);
        for (right_ids, others) |*id, row| id.* = if (row == none) none else row;
        b.relations.items[first + left_n].table = try e.gather(right, right_ids, false);
        const on = try operation(e.arena, .eq, try b.placeOf(.{ .relation = first, .column = b.relations.items[first].table.columns.len - 1 }), try b.placeOf(.{ .relation = first + left_n, .column = b.relations.items[first + left_n].table.columns.len - 1 }));
        if (j.kind != .asof_left) try b.on.append(e.arena, on) else {
            b.relations.items[first + left_n].kind = .left;
            b.relations.items[first + left_n].optional = true;
            b.relations.items[first + left_n].on = on;
        }
    }

    /// For each row of the left side the row of the right one that is nearest to it.
    fn nearest(b: *Block, on: *const Expr, first: usize, found: []u32) Error!void {
        const sides_: [2]*Block = .{ try b.e.blockOf(b.relations.items[first].table), try b.e.blockOf(b.relations.items[first + 1].table) };
        for (sides_, b.relations.items[first..][0..2]) |side, r| side.relations.items[0].name = r.name;
        try b.nearestOn(on, sides_[0], first + 1, found);
        sides_[0].relations.items[0].name = b.relations.items[first].name;
    }

    fn nearestOn(b: *Block, on: *const Expr, left: *Block, right_at: usize, found: []u32) Error!void {
        const e = b.e;
        const arena = e.arena;
        const sides_: [2]*Block = .{ left, try e.blockOf(b.relations.items[right_at].table) };
        sides_[1].relations.items[0].name = b.relations.items[right_at].name;
        var conditions: std.ArrayList(*const Expr) = .empty;
        try conjunctsOf(arena, on, &conditions);
        var nodes: [2]std.ArrayList(NodeIndex) = .{ .empty, .empty };
        var near: ?sql.BinaryOp = null;
        var last: [2]NodeIndex = undefined;
        for (conditions.items) |c| {
            const known = c.* == .binary and switch (c.binary.op) {
                .eq, .lt, .le, .gt, .ge => true,
                else => false,
            };
            if (!known) return b.fail("ASOF JOIN supports only = and one of >=, >, <= and <", .{});
            var pair = [2]*const Expr{ c.binary.left, c.binary.right };
            var op = c.binary.op;
            var only: References = .{ .block = sides_[0] };
            try only.visit(pair[0]);
            var other: References = .{ .block = sides_[1] };
            try other.visit(pair[0]);
            const swap = if (only.set != 0 and other.set != 0) ambiguous: {
                // The other side of the comparison may tell.
                var second: References = .{ .block = sides_[0] };
                try second.visit(pair[1]);
                break :ambiguous second.set != 0;
            } else only.set == 0;
            if (swap) {
                std.mem.swap(*const Expr, &pair[0], &pair[1]);
                op = switch (op) {
                    .lt => .gt,
                    .le => .ge,
                    .gt => .lt,
                    .ge => .le,
                    else => op,
                };
            }
            const own = [2]NodeIndex{ try sides_[0].value(pair[0]), try sides_[1].value(pair[1]) };
            if (op == .eq) {
                for (&nodes, own) |*list, node| try list.append(arena, node);
            } else {
                if (near != null) return b.fail("ASOF JOIN needs exactly one of >=, >, <= and <", .{});
                near = op;
                last = own;
            }
        }
        const op = near orelse return b.fail("ASOF JOIN needs exactly one of >=, >, <= and <", .{});
        var keys: [2]*const Table = undefined;
        for (&keys, sides_, &nodes, last) |*to, side, *list, node| {
            try list.append(arena, node);
            const names = try arena.alloc([]const u8, list.items.len);
            @memset(names, "");
            to.* = try side.collect(list.items, names);
        }
        // Both are sorted together. Then the last row of the right side is the nearest.
        const split = keys[0].rows;
        const joined = try e.concat(keys[0], keys[1]);
        const all = try e.blockOf(joined);
        const n = joined.columns.len;
        const columns = try arena.alloc(NodeIndex, n);
        for (columns, 0..) |*c, i| c.* = try all.canonical(try all.columnNode(0, i));
        const t = try arena.create(Table);
        t.* = (try all.evaluate(columns)).*;
        const more = try arena.alloc(table.Column, n + 1);
        @memcpy(more[0..n], t.columns);
        const side = try arena.alloc(i64, joined.rows);
        const left_first = op == .gt or op == .lt;
        for (side, 0..) |*s, i| s.* = @intFromBool((i < split) != left_first);
        more[n] = .{ .name = "", .type = .{ .kind = .bigint }, .values = .{ .w64 = side }, .max = 1 };
        t.columns = more;
        const down = op == .lt or op == .le;
        const order = try arena.alloc(run.OrderKey, n + 1);
        for (order, 0..) |*o, i| o.* = .{ .column = i, .descending = down and i == n - 1, .nulls_first = false };
        const rows = try run.sortedRows(e.gpa, arena, t, order, t.rows, e.pool);
        const flags = try window.boundaries(arena, e.pool, .{ .items = rows.items, .shifts = rows.shifts[0..@min(rows.shifts.len, n - 1)], .partition = t.columns[0 .. n - 1], .order = &.{}, .descending = false });
        var best: u32 = vector.absent;
        for (rows.items, flags, 0..) |item, flag, i| {
            if (n > 1 and flag & 1 != 0 or i == 0) best = vector.absent;
            const missing = for (t.columns[0..n]) |c| {
                if (c.valid) |v| if (!table.getBit(v, item.id)) break true;
            } else false;
            if (item.id < split) {
                found[item.id] = if (missing) vector.absent else best;
            } else if (!missing) best = @intCast(item.id - split);
        }
    }

    // --- Names

    const Place = struct { relation: usize, column: usize };

    fn resolve(b: *Block, name: @FieldType(Expr, "column")) Error!?Place {
        if (b.mergedColumn(name)) |m| return m.source orelse m.shown;
        var found: ?Place = null;
        for (b.relations.items, 0..) |r, i| {
            if (!r.visible) continue;
            if (name.table) |t| if (!std.ascii.eqlIgnoreCase(t, r.name)) continue;
            for (r.table.columns, 0..) |c, k| if (std.ascii.eqlIgnoreCase(c.name, name.name)) {
                if (found != null) return b.e.diag.failAt(name.name, "the column {s} is ambiguous", .{name.name});
                found = .{ .relation = i, .column = k };
            };
        }
        return found;
    }

    /// `a.b` can also be the field b of a column a.
    fn fieldOf(b: *Block, name: @FieldType(Expr, "column")) Error!?*const Expr {
        const of: @FieldType(Expr, "column") = .{ .name = name.table orelse return null };
        const place = try b.resolve(of) orelse return null;
        const whole = b.relations.items[place.relation].table.columns[place.column].type;
        if (whole.is(.json)) return try b.e.node_(.{ .call = .{ .name = "json_extract", .args = try b.e.arena.dupe(*const Expr, &.{ try b.e.node_(.{ .column = of }), try b.e.node_(.{ .string = name.name }) }) } });
        if (!whole.is(.record) and !whole.is(.choice)) return null;
        return try b.e.node_(.{ .call = .{ .name = "struct_extract", .args = try b.e.arena.dupe(*const Expr, &.{ try b.e.node_(.{ .column = of }), try b.e.node_(.{ .string = name.name }) }) } });
    }

    /// Whether a name is one of this query itself.
    fn sees(b: *Block, name: @FieldType(Expr, "column")) Error!bool {
        const own = if (b.grouping) |g| g.block else b;
        if (own.mergedColumn(name) != null) return true;
        return try own.resolve(name) != null or try own.fieldOf(name) != null;
    }

    /// A name of the query around this one. Null if that has no such name either.
    fn outside(b: *Block, name: @FieldType(Expr, "column")) Error!?NodeIndex {
        const o = b.outer orelse return null;
        const known = for (o.reads.items) |r| {
            if (sql.equal(r.name, name)) break true;
        } else false;
        if (!known and !try o.block.sees(name)) {
            const own = if (o.block.grouping) |g| g.block else o.block;
            const said = name.table == null and (namedItem(o.block.items, name.name) != null or namedItem(own.items, name.name) != null);
            const node = if (said) try o.block.value(try b.e.node_(.{ .column = name })) else try o.block.outside(name) orelse return null;
            const n = o.block.at(node);
            if (n.op == .constant or n.op == .null) return try b.add(n);
        }
        if (o.rows == .probe) {
            o.touched = true;
            return b.fail("{s} of the query outside cannot be used here", .{name.name});
        }
        const r = try o.read(name);
        switch (o.rows) {
            .probe => unreachable,
            .none => return try b.nullNode(r.column.type),
            .row => |row| return try b.cellNode(&r.column, row),
            .all => |ids| {
                if (r.node) |node| return node;
                const one = try b.e.arena.create(Table);
                one.* = .{ .name = "", .columns = try b.e.arena.dupe(table.Column, &.{r.column}), .rows = if (o.block.settled) |s| s.rows else 1 };
                const values = try b.e.gather(one, ids, true);
                const own = b.relations.items[0].table;
                const more = try b.e.arena.create(Table);
                more.* = .{ .name = own.name, .columns = try std.mem.concat(b.e.arena, table.Column, &.{ own.columns, values.columns[0..1] }), .rows = own.rows };
                more.columns[own.columns.len].name = hidden_name;
                b.relations.items[0].table = more;
                r.node = try b.columnNode(0, own.columns.len);
                return r.node.?;
            },
        }
    }

    /// The time when the query started.
    fn nowNamed(b: *Block, name: []const u8) Error!?NodeIndex {
        const is = std.ascii.eqlIgnoreCase;
        if (is(name, "current_time") or is(name, "get_current_time")) return try b.castTo((try b.nowNamed("now")).?, .{ .kind = .time }, true);
        const day = is(name, "current_date") or is(name, "today");
        if (!day and !is(name, "now") and !is(name, "current_timestamp") and !is(name, "get_current_timestamp") and !is(name, "current_localtimestamp") and !is(name, "localtimestamp") and !is(name, "transaction_timestamp")) return null;
        const e = b.e;
        if (e.now == null) e.now = @intCast(@divFloor(std.Io.Timestamp.now(e.io, .real).nanoseconds, 1000));
        const local = e.zone().toLocal(e.now.?);
        if (day) return try b.constantNode(.{ .kind = .date }, @divFloor(local, table.day_micros));
        const plain = is(name, "current_localtimestamp") or is(name, "localtimestamp");
        return try b.constantNode(if (plain) .{ .kind = .timestamp } else e.zone().typeOf(), if (plain) local else e.now.?);
    }

    fn noFunction(b: *Block, name: []const u8) error{Sql} {
        b.e.diag.missing("function", name, &known_functions) catch {};
        // The list is long, so only a similar name helps.
        if (std.mem.startsWith(u8, b.e.diag.hint, "There")) b.e.diag.hint = "";
        b.e.diag.message = std.fmt.bufPrint(&b.e.diag.buffer, "the function {s} is not supported", .{name}) catch "this function is not supported";
        return error.Sql;
    }

    fn noColumn(b: *Block, name: @FieldType(Expr, "column")) Error {
        var others: std.ArrayList([]const u8) = .empty;
        var tables: std.ArrayList([]const u8) = .empty;
        var known = name.table == null;
        for (b.relations.items) |r| {
            if (!r.visible) continue;
            if (r.name.len > 0) try tables.append(b.e.arena, r.name);
            if (name.table) |t| if (!std.ascii.eqlIgnoreCase(t, r.name)) continue;
            known = true;
            for (r.table.columns) |c| try others.append(b.e.arena, c.name);
        }
        if (!known) return b.e.diag.missing("table", name.table.?, tables.items);
        return b.e.diag.missing("column", name.name, others.items);
    }

    // --- Nodes

    /// Equal nodes become one, so that a vector computes them once.
    fn add(b: *Block, given: Node) Error!NodeIndex {
        var node = given;
        const Context = struct { nodes: []const Node, can_fail: *bool };
        node.eachInput(Context{ .nodes = b.nodes.items, .can_fail = &node.can_fail }, struct {
            fn check(c: Context, input: NodeIndex) void {
                c.can_fail.* = c.can_fail.* or c.nodes[input].can_fail;
            }
        }.check);
        for (b.nodes.items, 0..) |other, i| if (std.meta.eql(node, other)) return @intCast(i);
        try b.nodes.append(b.e.arena, node);
        return @intCast(b.nodes.items.len - 1);
    }

    pub fn at(b: *const Block, index: NodeIndex) Node {
        return b.nodes.items[index];
    }

    fn constantNode(b: *Block, t: Type, v: i64) Error!NodeIndex {
        return b.add(.{ .type = t, .op = .{ .constant = v }, .min = v, .max = v });
    }

    fn boolean(b: *Block, v: bool) Error!NodeIndex {
        return b.constantNode(.{ .kind = .boolean }, @intFromBool(v));
    }

    pub fn columnNode(b: *Block, relation: usize, column: usize) Error!NodeIndex {
        const r = &b.relations.items[relation];
        const c = &r.table.columns[column];
        try b.e.fetch(c, r.table.rows);
        return b.add(.{
            .type = c.type,
            .op = .{ .column = .{ .relation = @intCast(relation), .index = @intCast(column) } },
            .min = if (c.type.kind == .double) std.math.minInt(i64) else c.min,
            .max = if (c.type.kind == .double) std.math.maxInt(i64) else c.max,
            .nullable = c.valid != null or r.optional,
            .strings = c.strings,
        });
    }

    pub fn constantOf(b: *const Block, index: NodeIndex) ?i64 {
        return switch (b.at(index).op) {
            .constant => |v| v,
            else => null,
        };
    }

    /// The value of an expression that needs no table, or null for NULL.
    fn valueOf(b: *Block, index: NodeIndex) Error!?i64 {
        return switch (b.at(index).op) {
            .constant => |v| v,
            .null => null,
            .map => |x| if (try b.valueOf(x.arg)) |v| x.codes[@intCast(v)] else null,
            else => b.fail("only constants are supported in VALUES", .{}),
        };
    }

    fn textOf(b: *const Block, index: NodeIndex) ?[]const u8 {
        const n = b.at(index);
        const v = b.constantOf(index) orelse return null;
        return if (n.type.isText()) n.strings.?.items[@intCast(v)] else null;
    }

    /// Also the bytes of a value with another form.
    fn bytesOf(b: *const Block, index: NodeIndex) ?[]const u8 {
        const n = b.at(index);
        const v = b.constantOf(index) orelse return null;
        return if (n.type.kind == .varchar) n.strings.?.items[@intCast(v)] else null;
    }

    /// What functions for text take: names of an ENUM are texts too.
    fn textual(b: *Block, arg: NodeIndex) Error!NodeIndex {
        const n = b.at(arg);
        if (n.op == .null or n.type.isText()) return arg;
        if (n.type.is(.json)) return b.withType(arg, .{ .kind = .varchar });
        return if (n.type.is(.member)) b.toText(arg) else b.fail("{s} is not a string", .{n.type.word()});
    }

    /// Makes both sides the same type, if one of them has a form that the kernels do not know.
    fn settleTypes(b: *Block, left: *NodeIndex, right: *NodeIndex) Error!void {
        const l = b.at(left.*);
        const r = b.at(right.*);
        if (l.op == .null or r.op == .null) return;
        if (l.type.is(.interval) and r.type.is(.interval)) for ([_]*NodeIndex{ left, right }) |node| {
            node.* = try b.runFunction(&functions.span.length, &.{node.*});
        };
        if (l.type.same(r.type)) return;
        const zoned = l.type.isZoned() or r.type.isZoned();
        const single_ = (l.type.kind == .double and l.type.bits == 32) or (r.type.kind == .double and r.type.bits == 32);
        if (!l.type.isBoxed() and !r.type.isBoxed() and !single_ and !zoned) return;
        const t = if (l.type.isText() and !r.type.is(.member)) r.type else if (r.type.isText() and !l.type.is(.member)) l.type else try boxed.common(b.e.arena, l.type, r.type) orelse
            return b.fail("comparing {s} with {s} is not supported", .{ l.type.word(), r.type.word() });
        left.* = try b.castTo(left.*, t, true);
        right.* = try b.castTo(right.*, t, true);
    }

    fn isFloat(t: Type) bool {
        return t.kind == .double and t.bits == 32;
    }

    fn uses(b: *const Block, index: NodeIndex) Set {
        return switch (b.at(index).op) {
            .column => |c| single(c.relation),
            .constant, .null => 0,
            inline .arith, .float, .divide, .compare => |x| b.uses(x.left) | b.uses(x.right),
            .both, .either => |x| b.uses(x.left) | b.uses(x.right),
            inline .to_double, .math, .round, .time, .map, .parse, .limit, .from_double, .lookup => |x| b.uses(x.arg),
            .case => |x| {
                var set = b.uses(x.otherwise);
                for (x.branches) |branch| set |= b.uses(branch.condition) | b.uses(branch.value);
                return set;
            },
            .flag, .not, .is_null, .truth => |x| b.uses(x),
        };
    }

    // --- Expressions

    /// An expression whose result is a value.
    pub fn value(b: *Block, e: *const Expr) Error!NodeIndex {
        const node = try b.bind(e);
        const n = b.at(node);
        if (!n.isCondition() or n.op == .constant or n.op == .null) return node;
        return b.add(.{ .type = .{ .kind = .boolean }, .op = .{ .flag = node }, .min = 0, .max = 1, .nullable = n.nullable, .can_fail = n.can_fail });
    }

    /// An expression whose result is a condition.
    fn condition(b: *Block, e: *const Expr) Error!NodeIndex {
        const node = try b.bind(e);
        const n = b.at(node);
        if (n.isCondition()) return node;
        if (n.op == .null) return b.nullNode(.{ .kind = .boolean });
        if (n.type.kind != .boolean) return b.fail("a condition is needed, but this is {s}", .{n.type.word()});
        return b.add(.{ .type = n.type, .op = .{ .truth = node }, .min = 0, .max = 1, .nullable = n.nullable, .can_fail = n.can_fail });
    }

    pub fn nullNode(b: *Block, t: Type) Error!NodeIndex {
        return b.add(.{ .type = t, .op = .null, .min = 0, .max = 0, .nullable = true, .strings = if (t.kind == .varchar) &no_strings else null });
    }

    const no_strings: Strings = .{ .items = &.{""} };

    fn bind(b: *Block, e: *const Expr) Error!NodeIndex {
        for (b.aliases) |a| if (sql.equal(a.expr, e)) return a.node;
        for (b.bound.items) |a| if (sql.equal(a.expr, e)) return a.node;
        const node = if (b.grouping) |g| try b.bindGrouped(g, e) orelse try b.bindNew(e) else try b.bindNew(e);
        if (b.aliases.len == 0) switch (e.*) {
            .column => |c| if (b.mergedColumn(c) != null) try b.bound.append(b.e.arena, .{ .expr = e, .node = node }),
            // A second one would be another column, which is not the key of a group anymore.
            .binary => |x| if (x.op == .concat or b.at(node).op == .column or b.at(node).op == .parse) try b.bound.append(b.e.arena, .{ .expr = e, .node = node }),
            .string, .cast, .case, .call, .like, .in_list, .window, .exists, .in_query, .scalar => try b.bound.append(b.e.arena, .{ .expr = e, .node = node }),
            else => {},
        };
        return node;
    }

    fn bindNew(b: *Block, e: *const Expr) Error!NodeIndex {
        switch (e.*) {
            .column => |c| {
                if (b.mergedColumn(c)) |m| if (m.source == null)
                    return b.call("coalesce", &.{ try b.placeOf(m.shown), try b.placeOf(m.hidden) });
                const place = try b.resolve(c) orelse {
                    if (c.table == null) if (try b.nowNamed(c.name)) |node| return node;
                    if (c.table == null) for ([_][]const u8{ "current_schema", "current_catalog", "current_user", "session_user", "user", "current_role" }) |word| if (std.ascii.eqlIgnoreCase(c.name, word)) return (try b.fact(word, &.{})).?;
                    if (try b.fieldOf(c)) |e_| return b.value(e_);
                    const item = (if (c.table == null) namedItem(b.items, c.name) else null) orelse
                        return try b.outside(c) orelse b.noColumn(c);
                    if (hasWindow(item) and !b.qualifying) return b.fail("a window function is not allowed here", .{});
                    // Names inside of the item are those of tables.
                    const items = b.items;
                    defer b.items = items;
                    b.items = &.{};
                    return b.bind(item);
                };
                return b.columnNode(place.relation, place.column);
            },
            .place => |p| return b.columnNode(p.relation, p.column),
            .null => return b.nullNode(.{ .kind = .bigint }),
            .boolean => |v| return b.boolean(v),
            .number => |n| return b.constantNode(.{ .kind = if (n.scale == 0) .bigint else .decimal, .scale = n.scale }, n.value),
            .double => |v| return b.constantNode(.{ .kind = .double }, @bitCast(v + 0.0)),
            .date => |days| return b.constantNode(.{ .kind = .date }, days),
            .timestamp => |micros| return b.constantNode(.{ .kind = .timestamp }, micros),
            .string => |text| return b.textNode(text),
            .interval => |x| return b.boxedNode(.{ .kind = .varchar, .form = .interval }, &boxed.putInterval(boxed.make(x.months, x.days, x.micros) orelse return b.fail("an interval is out of range", .{}))),
            .aggregate => return b.fail("an aggregate is not allowed here", .{}),
            .columns => return b.fail("COLUMNS is only supported in the SELECT list, WHERE, GROUP BY, HAVING, QUALIFY and ORDER BY yet", .{}),
            .window => |x| return b.windowFunction(x),
            .binary => |x| return b.bindBinary(x.op, x.left, x.right),
            .not => |x| return b.negate(try b.condition(x)),
            .is_null => |x| {
                const arg = try b.bind(x);
                if (b.at(arg).op == .null) return b.boolean(true);
                if (!b.at(arg).nullable) return b.boolean(false);
                return b.add(.{ .type = .{ .kind = .boolean }, .op = .{ .is_null = arg }, .min = 0, .max = 1, .can_fail = b.at(arg).can_fail });
            },
            .between => |x| {
                const v = try b.value(x.value);
                return b.both(try b.compare(.ge, v, try b.value(x.low)), try b.compare(.le, v, try b.value(x.high)));
            },
            .case => |x| {
                const conditions = try b.e.arena.alloc(NodeIndex, x.branches.len);
                const values = try b.e.arena.alloc(NodeIndex, x.branches.len + 1);
                const operand = if (x.operand) |o| try b.value(o) else null;
                for (x.branches, conditions, values[0..x.branches.len]) |branch, *c, *v| {
                    c.* = if (operand) |o| try b.compare(.eq, o, try b.value(branch.condition)) else try b.condition(branch.condition);
                    v.* = try b.value(branch.value);
                }
                values[x.branches.len] = if (x.otherwise) |o| try b.value(o) else try b.nullNode(.{ .kind = .bigint });
                return b.case(conditions, values);
            },
            .in_list => |x| return b.bindList(x.value, x.items),
            .in_query => |x| return b.membership(x.query, x.value),
            .exists => |q| return b.membership(q, null),
            .scalar => |q| return b.scalar(q),
            .like => |x| {
                const pattern = switch (x.pattern.*) {
                    .string => |s| s,
                    else => return b.function("like", &.{ x.value, x.pattern }),
                };
                return b.lookup(try b.value(x.value), .{ .like = try .init(b.e.arena, pattern) });
            },
            .cast => |x| {
                const arg = try b.value(x.value);
                // The bits of an integer are as many as DuckDB has for it.
                const sized = x.type.is(.bits) and b.at(arg).type.kind == .bigint and b.at(arg).op != .null;
                return b.castTo(if (sized) try b.withType(arg, try b.declared(x.value)) else arg, x.type, x.strict);
            },
            .call => |x| return b.call(x.name, x.args),
        }
    }

    /// In a query with groups, everything is a key, an aggregate, or made of these.
    fn bindGrouped(b: *Block, g: *Grouping, e: *const Expr) Error!?NodeIndex {
        switch (e.*) {
            .aggregate => return try b.columnNode(0, g.keys.items.len + try g.aggregate(e)),
            .call => |c| if (std.ascii.eqlIgnoreCase(c.name, "grouping") or std.ascii.eqlIgnoreCase(c.name, "grouping_id")) return try b.groupingOf(g, c.args),
            .columns, .null, .boolean, .number, .double, .date, .timestamp, .string, .interval, .scalar, .exists, .in_query, .window => return null,
            .column => |c| if (try g.block.resolve(c) == null) {
                if (try g.block.fieldOf(c)) |e_| return try b.bind(e_);
                if (c.table == null) if (namedItem(g.items, c.name)) |item| if (!sql.equal(item, e)) return try b.bind(item);
                return try b.outside(c) orelse g.block.noColumn(c);
            },
            else => if (hasAggregate(e) or hasWindow(e)) return null,
        }
        // Subqueries inside of `e` are looked at when its parts are bound, unless all of it is a key.
        if (hasQuery(e)) {
            for (g.block.bound.items) |a| if (sql.equal(a.expr, e)) {
                for (g.keys.items, 0..) |k, i| if (k == a.node) return try b.columnNode(0, i);
            };
            return null;
        }
        const node = g.block.value(e) catch |err| {
            if (e.* == .column or err == error.OutOfMemory) return err;
            return null;
        };
        for (g.keys.items, 0..) |k, i| if (k == node) return try b.columnNode(0, i);
        if (e.* == .place) return b.fail("* cannot be used with GROUP BY", .{});
        if (e.* == .column) return b.fail("{s} must be in GROUP BY, or inside of an aggregate", .{e.column.name});
        return null;
    }

    /// One bit for each key, the last one lowest: 1 if the row is not grouped by it.
    fn groupingOf(b: *Block, g: *Grouping, args: []const *const Expr) Error!NodeIndex {
        if (args.len == 0 or args.len > 31) return b.fail("grouping needs between 1 and 31 columns of GROUP BY", .{});
        const codes = try b.e.arena.alloc(i32, @max(g.sets.len, 1));
        @memset(codes, 0);
        for (args) |arg| {
            const node = try g.block.value(arg);
            const key = std.mem.indexOfScalar(NodeIndex, g.keys.items, node) orelse return b.fail("grouping needs columns of GROUP BY", .{});
            for (codes, 0..) |*code, i| code.* = code.* * 2 + @intFromBool(i < g.sets.len and g.sets[i] >> @intCast(key) & 1 == 0);
        }
        if (g.sets.len == 0) return b.constantNode(.{ .kind = .bigint }, 0);
        const set = try b.columnNode(0, b.relations.items[0].table.columns.len - 1);
        return b.add(.{ .type = .{ .kind = .bigint }, .op = .{ .map = .{ .arg = set, .codes = codes } }, .min = 0, .max = std.mem.max(i32, codes) });
    }

    /// A constant with the bytes of `boxed.zig`.
    fn boxedNode(b: *Block, t: Type, bytes: []const u8) Error!NodeIndex {
        var n = b.at(try b.textNode(try b.e.arena.dupe(u8, bytes)));
        n.type = t;
        return b.add(n);
    }

    pub fn textNode(b: *Block, text: []const u8) Error!NodeIndex {
        const strings = try b.e.arena.create(Strings);
        const items = try b.e.arena.alloc([]const u8, 1);
        items[0] = text;
        strings.* = .{ .items = items };
        return b.add(.{ .type = .{ .kind = .varchar }, .op = .{ .constant = 0 }, .min = 0, .max = 0, .strings = strings });
    }

    fn isNumber(t: Type) bool {
        return t.kind == .bigint or t.kind == .decimal;
    }

    fn isNumeric(t: Type) bool {
        return boxed.isNumeric(t);
    }

    fn isLarge(t: Type) bool {
        return t.is(.wide) or t.is(.big);
    }

    fn toDouble(b: *Block, index: NodeIndex) Error!NodeIndex {
        const n = b.at(index);
        if (n.op == .null) return b.nullNode(.{ .kind = .double });
        if (n.type.kind == .double) {
            if (n.type.bits == 64) return index;
            // The same number with another type.
            var result = n;
            result.type.bits = 64;
            return b.add(result);
        }
        if (isLarge(n.type)) return b.convertTo(index, .{ .kind = .double }, true);
        if (!isNumber(n.type)) return b.fail("{s} is not a number", .{n.type.word()});
        if (b.constantOf(index)) |v| {
            const unit: f64 = @floatFromInt(table.pow10(n.type.scale));
            return b.constantNode(.{ .kind = .double }, @bitCast(@as(f64, @floatFromInt(v)) / unit));
        }
        return b.add(.{ .type = .{ .kind = .double }, .op = .{ .to_double = .{ .arg = index, .scale = n.type.scale } }, .nullable = n.nullable, .can_fail = n.can_fail });
    }

    fn rescale(b: *Block, index: NodeIndex, scale: u8) Error!NodeIndex {
        const n = b.at(index);
        if (n.type.scale == scale) return index;
        if (n.op == .null) return b.nullNode(.{ .kind = .decimal, .scale = scale });
        const factor = try b.constantNode(.{ .kind = .decimal, .scale = scale - n.type.scale }, table.pow10(scale - n.type.scale));
        return b.arith(.mul, index, factor);
    }

    /// Gives both sides the same type, so that equal values are equal integers.
    fn unify(b: *Block, left: *NodeIndex, right: *NodeIndex) Error!void {
        const l = b.at(left.*);
        const r = b.at(right.*);
        if (l.op == .null and l.type.kind != r.type.kind) left.* = try b.nullNode(r.type);
        if (r.op == .null and l.type.kind != r.type.kind) right.* = try b.nullNode(l.type);
        if (l.op == .null or r.op == .null) return;
        if (!l.type.same(r.type) and (l.type.isBoxed() or r.type.isBoxed() or isFloat(l.type) or isFloat(r.type) or l.type.isZoned() or r.type.isZoned())) {
            try b.settleTypes(left, right);
            return b.unify(left, right);
        }
        // DuckDB reads a string as a date where a date is expected.
        for ([_][2]*NodeIndex{ .{ left, right }, .{ right, left } }) |pair| {
            if (b.at(pair[0].*).type.kind == .date) if (b.textOf(pair[1].*)) |text| {
                pair[1].* = try b.constantNode(.{ .kind = .date }, table.readDate(text) orelse return b.fail("'{s}' is not a date", .{text}));
                return;
            };
            if (b.at(pair[0].*).type.kind == .timestamp) {
                if (b.textOf(pair[1].*)) |text| {
                    pair[1].* = try b.constantNode(.{ .kind = .timestamp }, table.readTimestamp(text) orelse return b.fail("'{s}' is not a timestamp", .{text}));
                    return;
                }
                if (b.at(pair[1].*).type.kind == .date) {
                    // Dates stay as they are if they are compared with a midnight.
                    if (b.constantOf(pair[0].*)) |v| if (@mod(v, table.day_micros) == 0) {
                        pair[0].* = try b.constantNode(.{ .kind = .date }, @divExact(v, table.day_micros));
                        return;
                    };
                    pair[1].* = try b.time(pair[1].*, .to_timestamp);
                    return;
                }
            }
        }
        if (isFloat(l.type) and isFloat(r.type)) return;
        if ((l.type.kind == .double and isNumeric(r.type)) or (r.type.kind == .double and isNumeric(l.type))) {
            left.* = try b.toDouble(left.*);
            right.* = try b.toDouble(right.*);
        } else if (isNumber(l.type) and isNumber(r.type)) {
            const scale = @max(l.type.scale, r.type.scale);
            left.* = try b.rescale(left.*, scale);
            right.* = try b.rescale(right.*, scale);
        } else if (l.type.kind == .varchar and r.type.kind == .varchar) {
            const a = l.strings.?;
            const c = r.strings.?;
            if (a == c or a.items.ptr == c.items.ptr) {
                left.* = try b.canonical(left.*);
                right.* = try b.canonical(right.*);
                return;
            }
            const arena = b.e.arena;
            if (a.lookup) |lookup_table| {
                const codes = try arena.alloc(i32, c.items.len);
                for (codes, c.items) |*code, item| code.* = if (lookup_table.getIndex(item)) |i| @intCast(i) else -1;
                right.* = try b.add(.{
                    .type = r.type,
                    .op = .{ .map = .{ .arg = right.*, .codes = codes } },
                    .min = -1,
                    .max = @intCast(a.items.len),
                    .nullable = r.nullable,
                    .can_fail = r.can_fail,
                    .strings = a,
                });
                return;
            }
            // Equal strings get one code, on whichever side they are.
            const since = b.e.start();
            const all = try arena.create(Strings);
            all.* = .{ .items = try std.mem.concat(arena, []const u8, &.{ a.items, c.items }) };
            const codes = switch (try table.findEqual(arena, b.e.pool, all.items)) {
                .codes => |codes| codes,
                else => none: {
                    const codes = try arena.alloc(i32, all.items.len);
                    for (codes, 0..) |*code, i| code.* = @intCast(i);
                    break :none codes;
                },
            };
            b.e.note(since, "  equal ones of {d} strings", .{all.items.len});
            for ([_]*NodeIndex{ left, right }, [_]Node{ l, r }, [_][]const i32{ codes[0..a.items.len], codes[a.items.len..] }) |node, n, own|
                node.* = try b.add(.{ .type = n.type, .op = .{ .map = .{ .arg = node.*, .codes = own } }, .min = 0, .max = @intCast(all.items.len -| 1), .nullable = n.nullable, .can_fail = n.can_fail, .strings = all });
        } else if (l.type.kind != r.type.kind and (l.type.kind == .varchar or r.type.kind == .varchar)) {
            // DuckDB reads the string as the other type.
            const text, const other = if (l.type.kind == .varchar) .{ left, r } else .{ right, l };
            text.* = try b.castTo(text.*, .{ .kind = other.type.kind, .scale = other.type.scale, .precision = if (other.type.kind == .decimal) 18 else 0 }, true);
        } else if (l.type.kind != r.type.kind)
            return b.fail("comparing {s} with {s} is not supported", .{ l.type.word(), r.type.word() });
    }

    fn bindBinary(b: *Block, op: sql.BinaryOp, left_expr: *const Expr, right_expr: *const Expr) Error!NodeIndex {
        switch (op) {
            .@"and" => return b.both(try b.condition(left_expr), try b.condition(right_expr)),
            .@"or" => return b.either(try b.condition(left_expr), try b.condition(right_expr)),
            .concat => {
                var parts: std.ArrayList(NodeIndex) = .empty;
                try b.concatParts(left_expr, &parts);
                try b.concatParts(right_expr, &parts);
                if (try b.joinValues(parts.items)) |node| return node;
                return b.joinTexts(parts.items, false);
            },
            .add, .sub => {
                // Constant intervals, and those that are made of numbers, need no value of their own.
                if (isLength(right_expr)) {
                    const moment = try b.value(left_expr);
                    if (b.at(moment).type.isZoned()) return (try b.specialArith(if (op == .add) .add else .sub, moment, try b.value(right_expr))).?;
                    if (b.isMoment(moment)) return if (right_expr.* == .interval) b.shift(moment, right_expr.interval, op == .sub) else if (try b.lengthOfTime(right_expr)) |by| b.shiftBy(moment, by, op == .sub) else (try b.specialArith(if (op == .add) .add else .sub, moment, try b.value(right_expr))).?;
                }
                if (op == .add and isLength(left_expr)) {
                    const moment = try b.value(right_expr);
                    if (b.isMoment(moment)) return if (left_expr.* == .interval) b.shift(moment, left_expr.interval, false) else if (try b.lengthOfTime(left_expr)) |by| b.shiftBy(moment, by, false) else (try b.specialArith(.add, moment, try b.value(left_expr))).?;
                }
            },
            else => {},
        }
        var left = try b.value(left_expr);
        var right = try b.value(right_expr);
        const kind: vector.CompareOp = switch (op) {
            .eq => .eq,
            .ne => .ne,
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            .add => return b.arith(.add, left, right),
            .sub => return b.arith(.sub, left, right),
            .mul => return b.arith(.mul, left, right),
            .div => {
                if (b.at(left).type.is(.interval)) return b.runFunction(&functions.span.div, &.{ left, try b.toDouble(right) });
                if (b.isSingle(left, right)) return b.toFloat(try b.float(.div, try b.toDouble(left), try b.toDouble(right)));
                left = try b.toDouble(left);
                right = try b.toDouble(right);
                return b.float(.div, left, right);
            },
            .pow => return b.float(.pow, try b.toDouble(left), try b.toDouble(right)),
            .int_div, .mod => {
                const by_double = b.at(left).type.kind == .double or b.at(right).type.kind == .double;
                if (!by_double and (b.at(left).type.is(.big) or b.at(right).type.is(.big))) if (try b.bigMath(if (op == .mod) &kinds.big.mod else &kinds.big.div, left, right)) |node| return node;
                if (!by_double and (b.at(left).type.is(.wide) or b.at(right).type.is(.wide))) return b.wideMath(if (op == .mod) &functions.wide.mod else &functions.wide.div, left, right);
                if (!by_double and (op == .mod or b.at(left).type.scale + b.at(right).type.scale == 0)) return b.divide(op == .mod, left, right);
                const names = if (op == .mod) "float_rest" else "float_divide";
                return b.runFunction(&functions.list[functions.find(names, 2, 0).?], &.{ try b.toDouble(left), try b.toDouble(right) });
            },
            .concat => unreachable,
            .@"and", .@"or" => unreachable,
        };
        return b.compare(kind, left, right);
    }

    /// A date or timestamp, or NULL.
    fn isMoment(b: *Block, node: NodeIndex) bool {
        const n = b.at(node);
        return n.op == .null or n.type.kind == .date or n.type.kind == .timestamp;
    }

    /// Whether the result is a FLOAT: one side is, and the other is no DOUBLE.
    fn isSingle(b: *Block, left: NodeIndex, right: NodeIndex) bool {
        const l = b.at(left).type;
        const r = b.at(right).type;
        return (isFloat(l) and (isFloat(r) or r.kind != .double)) or (isFloat(r) and l.kind != .double);
    }

    /// Rounds a DOUBLE to a FLOAT. What is too large becomes infinite.
    fn toFloat(b: *Block, arg: NodeIndex) Error!NodeIndex {
        const n = b.at(arg);
        const t: Type = .{ .kind = .double, .bits = 32 };
        if (n.op == .null) return b.nullNode(t);
        const node = try b.mathNode(arg, .single, 1);
        var result = b.at(node);
        result.type = t;
        return b.add(result);
    }

    /// Arithmetic with 128 bits.
    fn wideMath(b: *Block, f: *const functions.Function, left: NodeIndex, right: NodeIndex) Error!NodeIndex {
        const l = b.at(left);
        const r = b.at(right);
        for ([_]Node{ l, r }) |n| if (n.op != .null and !isNumber(n.type) and !n.type.is(.wide)) return b.fail("{s} is not a number", .{n.type.word()});
        var to = (try boxed.common(b.e.arena, l.type, r.type)).?;
        const scale: usize = if (f == &functions.wide.mul) @as(usize, l.type.scale) + r.type.scale else to.scale;
        if (scale > 38) return b.fail("a product with more than 38 decimals is not supported", .{});
        to = if (b.isUnsigned(left, right)) .unsigned else if (scale == 0 and !isDecimal(l.type) and !isDecimal(r.type)) .huge else .{ .kind = .varchar, .form = .wide, .precision = 38, .scale = @intCast(scale) };
        if (f == &functions.wide.div and scale > 0) return b.fail("// of decimals is not supported yet", .{});
        return b.runTo(f, &.{ left, right }, to, true);
    }

    /// Null if one side has digits after the point, which makes it a DOUBLE.
    fn bigMath(b: *Block, f: *const functions.Function, left: NodeIndex, right: NodeIndex) Error!?NodeIndex {
        const to = (try boxed.common(b.e.arena, b.at(left).type, b.at(right).type)) orelse return null;
        if (!to.is(.big)) return null;
        return try b.runTo(f, &.{ try b.castTo(left, to, true), try b.castTo(right, to, true) }, to, true);
    }

    /// Whether the result is a UBIGINT: both sides are, or one of them is a constant.
    fn isUnsigned(b: *Block, left: NodeIndex, right: NodeIndex) bool {
        var any = false;
        for ([_]NodeIndex{ left, right }) |node| {
            const n = b.at(node);
            if (n.type.is(.wide) and n.type.precision == Type.unsigned.precision) {
                any = true;
            } else if (n.type.kind != .bigint or (b.constantOf(node) orelse return false) < 0) return false;
        }
        return any;
    }

    /// The functions of `kind.zig`. Null if the values are of other types.
    fn kindly(b: *Block, name: []const u8, args: []const *const Expr) Error!?NodeIndex {
        const arena = b.e.arena;
        const is = std.ascii.eqlIgnoreCase;
        const text: Type = .{ .kind = .varchar };
        const bits: Type = .{ .kind = .varchar, .form = .bits };
        if (is(name, "union_value") and args.len > 0) {
            if (args.len != 2) return b.fail("union_value takes one member", .{});
            const arg = try b.value(args[1]);
            const parts = try arena.create(table.Parts);
            parts.* = .{ .names = try arena.dupe([]const u8, &.{args[0].string}), .types = try arena.dupe(Type, &.{b.typeOrUnknown(arg)}) };
            return try b.runTo(&kinds.union_value, &.{arg}, .{ .kind = .varchar, .form = .choice, .parts = parts }, true);
        }
        if (args.len == 1 and is(name, "make_timestamp_ns")) return try b.runTo(&kinds.nanos_make, &.{try b.value(args[0])}, .{ .kind = .varchar, .form = .nanos }, true);
        const names = [_][]const u8{ "union_tag", "union_extract", "struct_extract", "epoch_ns", "bits_and", "bits_or", "xor", "bits_not", "bits_left", "bits_right", "bit_count", "get_bit", "set_bit", "bit_length", "length", "len", "octet_length", "bit_position", "bitstring" };
        const mine = for (names) |n| {
            if (is(name, n)) break true;
        } else false;
        if (!mine or args.len == 0) return null;
        const nodes = try arena.alloc(NodeIndex, args.len);
        nodes[0] = try b.value(args[0]);
        if (is(name, "bitstring") and b.at(nodes[0]).type.isText()) nodes[0] = try b.castTo(nodes[0], bits, true);
        const t = b.at(nodes[0]).type;
        if (t.is(.json) and is(name, "struct_extract")) return try b.call("json_extract", args);
        const own = t.is(.choice) or t.is(.bits) or t.is(.nanos) or isLarge(t);
        if (!own and args.len < 2) return null;
        for (nodes[1..], args[1..]) |*node, arg| node.* = try b.value(arg);
        const second = if (args.len > 1) b.at(nodes[1]).type else t;
        if (t.is(.choice)) {
            const parts = t.parts.?;
            if (is(name, "union_tag") and args.len == 1) {
                const list = try arena.create(table.Parts);
                list.* = .{ .names = parts.names };
                return try b.runTo(&kinds.union_tag, nodes, .{ .kind = .varchar, .form = .member, .parts = list }, true);
            }
            if (args.len != 2 or (!is(name, "union_extract") and !is(name, "struct_extract"))) return null;
            const wanted = b.textOf(nodes[1]) orelse return b.fail("{s} needs the name of a member", .{name});
            for (parts.names, 0..) |n, i| if (is(n, wanted))
                return try b.runTo(&kinds.union_member, &.{ nodes[0], try b.constantNode(.{ .kind = .bigint }, @intCast(i)) }, parts.types[i], true);
            return b.fail("the union has no member {s}", .{wanted});
        }
        if (t.is(.nanos)) return if (is(name, "epoch_ns")) try b.runFunction(&kinds.nanos_epoch, nodes) else null;
        for (&kinds.bit_functions) |*f| if (is(f.name, name) and f.takes.len == args.len) {
            if (f.takes.len == 1 or f.takes[1] == .int) {
                if (!t.is(.bits) and !isLarge(t)) return null;
                if (t.is(.big)) nodes[0] = try b.castTo(nodes[0], .huge, true);
                return try b.runTo(f, nodes, b.at(nodes[0]).type, true);
            }
            const to: Type = if (t.is(.bits) or second.is(.bits)) bits else if (isLarge(t) or isLarge(second)) (if (b.isUnsigned(nodes[0], nodes[1])) .unsigned else .huge) else return null;
            for (nodes) |*node| node.* = try b.castTo(node.*, to, true);
            return try b.runTo(f, nodes, to, true);
        };
        if (is(name, "bit_position")) for (nodes) |*node| {
            if (b.at(node.*).type.same(text) and (t.is(.bits) or second.is(.bits))) node.* = try b.castTo(node.*, bits, true);
        };
        if (!b.at(nodes[0]).type.is(.bits) and !(is(name, "bit_count") and t.is(.wide))) return null;
        for (&kinds.of_bits) |*f| if (is(f.name, name) and f.takes.len == args.len)
            return if (f.gives == .any) try b.runTo(f, nodes, bits, true) else try b.runFunction(f, nodes);
        return null;
    }

    /// A value as JSON. A text has to be one already.
    fn documentOf(b: *Block, node: NodeIndex) Error!NodeIndex {
        const n = b.at(node);
        if (n.op == .null or n.type.isText() or n.type.is(.json)) return node;
        return b.runTo(&documents.from_value, &.{node}, documents.type_, true);
    }

    /// Functions of `document.zig`, and those with a path that gives several values.
    fn documented(b: *Block, name: []const u8, args: []const *const Expr) Error!?NodeIndex {
        const arena = b.e.arena;
        const is = std.ascii.eqlIgnoreCase;
        const text: Type = .{ .kind = .varchar };
        const json_type = documents.type_;
        const strict = is(name, "from_json_strict") or is(name, "json_transform_strict");
        const known = [_][]const u8{ "to_json", "row_to_json", "array_to_json", "json_quote", "json_object", "json_array", "json_group_object", "json_group_structure", "json_merge_patch", "json_structure", "json_contains", "json_pretty", "json_rows", "from_json", "json_transform", "json_keys" };
        const with_path = [_][]const u8{ "json_extract", "json_extract_path", "json_extract_string", "json_extract_path_text", "json_exists", "json_type", "json_array_length", "json_keys", "json_value" };
        if (args.len == 2) for (with_path) |n| if (is(name, n)) {
            if (args[1].* == .call and is(args[1].call.name, "list_value")) {
                const each = try arena.alloc(*const Expr, args[1].call.args.len);
                for (each, args[1].call.args) |*to, path| to.* = try b.e.node_(.{ .call = .{ .name = name, .args = try arena.dupe(*const Expr, &.{ args[0], path }) } });
                const list = try b.value(try b.e.node_(.{ .call = .{ .name = "list_value", .args = each } }));
                const missing = try b.isNull(try b.value(args[0]));
                if (b.constantOf(missing) == 0) return list;
                var values = [2]NodeIndex{ try b.nullNode(b.at(list).type), list };
                return try b.case(&.{missing}, &values);
            }
            const path = try b.value(args[1]);
            if (b.textOf(path)) |x| if (documents.isWild(x)) {
                const plain = is(name, "json_extract_string") or is(name, "json_extract_path_text");
                const found = is(name, "json_extract") or is(name, "json_extract_path");
                if (plain or found) return try b.runTo(&documents.all, &.{ try b.documentOf(try b.value(args[0])), path }, try nesting.listOf(arena, if (plain) text else json_type), true);
                const parts = try b.e.node_(.{ .call = .{ .name = "json_extract", .args = args } });
                const one = try b.e.node_(.{ .column = .{ .name = "part" } });
                const each = try b.e.node_(if (is(name, "json_exists")) .{ .boolean = true } else .{ .call = .{ .name = name, .args = try arena.dupe(*const Expr, &.{one}) } });
                const lambda = try b.e.node_(.{ .call = .{ .name = sql.lambda, .args = try arena.dupe(*const Expr, &.{ each, one }) } });
                return try b.value(try b.e.node_(.{ .call = .{ .name = "list_transform", .args = try arena.dupe(*const Expr, &.{ parts, lambda }) } }));
            };
            if (!is(name, "json_keys")) return null;
        };
        if (!strict) for (known) |n| {
            if (is(name, n)) break;
        } else return null;
        const nodes = try arena.alloc(NodeIndex, args.len);
        for (nodes, args) |*node, arg| node.* = try b.value(arg);
        if (is(name, "json_object")) {
            if (args.len % 2 != 0) return b.fail("json_object takes a key and a value in turns", .{});
            for (nodes, 0..) |node, i| if (i % 2 == 0 and !b.at(node).type.isText()) return b.fail("the keys of json_object must be VARCHAR", .{});
            return try b.runTo(&documents.object, nodes, json_type, true);
        }
        if (is(name, "json_array")) return try b.runTo(&documents.array, nodes, json_type, true);
        if (is(name, "json_merge_patch") and nodes.len > 1) {
            var all = try b.documentOf(nodes[0]);
            for (nodes[1..]) |node| all = try b.runTo(&documents.merge_patch, &.{ all, try b.documentOf(node) }, json_type, true);
            return all;
        }
        if (is(name, "json_rows")) {
            const pair = try arena.create(table.Parts);
            pair.* = .{ .names = &documents.row_names, .types = &documents.row_types };
            return try b.runTo(&documents.rows, &.{ try b.documentOf(nodes[0]), nodes[1], nodes[2] }, try nesting.listOf(arena, .{ .kind = .varchar, .form = .record, .parts = pair }), true);
        }
        if (strict or is(name, "from_json") or is(name, "json_transform")) {
            if (nodes.len != 2) return b.fail("{s} takes a value and a structure", .{name});
            const given = b.bytesOf(nodes[1]) orelse return b.fail("{s} needs a constant structure", .{name});
            const shape = json.only(given) catch return b.fail("the structure is not valid JSON", .{});
            const to = try documents.typeOf(arena, shape, b, typeNamed) orelse return b.fail("the structure has a mistake. An example is {{\"a\": \"INTEGER\", \"b\": [\"VARCHAR\"]}}", .{});
            return try b.runTo(&documents.transform, &.{try b.documentOf(nodes[0])}, to, strict);
        }
        const least: usize = if (is(name, "json_contains") or is(name, "json_merge_patch")) 2 else 1;
        if (nodes.len != least and !(nodes.len == 2 and is(name, "json_keys"))) return b.e.diag.failAt(name, "{s} does not take {d} values", .{ name, nodes.len });
        if (is(name, "json_group_object")) return try b.runTo(&documents.object_of, nodes, json_type, true);
        if (is(name, "json_group_structure")) return try b.runTo(&documents.structure_of, nodes, json_type, true);
        for ([_][]const u8{ "to_json", "row_to_json", "array_to_json", "json_quote" }) |n| if (is(name, n)) return try b.runTo(&documents.from_value, nodes, json_type, true);
        for (nodes) |*node| node.* = try b.documentOf(node.*);
        if (is(name, "json_contains")) return try b.runFunction(&documents.contains, nodes);
        if (is(name, "json_structure")) return try b.runTo(&documents.structure, nodes, json_type, true);
        if (is(name, "json_pretty")) return try b.runFunction(&documents.pretty, nodes);
        const of = if (nodes.len == 1) nodes[0] else try b.value(try b.e.node_(.{ .call = .{ .name = "json_extract", .args = args } }));
        return try b.runTo(&documents.keys, &.{of}, try nesting.listOf(arena, text), true);
    }

    fn typeNamed(b: *Block, name: []const u8) Error!Type {
        return sql.parseType(b.e.arena, b.e.diag, b.e.definitions, name);
    }

    fn isDecimal(t: Type) bool {
        return t.kind == .decimal or (t.is(.wide) and t.precision <= 38);
    }

    /// a || b for values that are no texts. Null if all of them are, or can be.
    fn joinValues(b: *Block, nodes: []const NodeIndex) Error!?NodeIndex {
        const nested_ = for (nodes) |node| {
            if (b.at(node).type.is(.list)) break true;
        } else false;
        if (nested_) {
            // Unlike list_concat, which leaves NULL out.
            for (nodes) |node| if (b.at(node).op == .null) return try b.nullNode(b.at(node).type);
            var all = nodes[0];
            for (nodes[1..]) |node| {
                const missing = try b.either(try b.isNull(all), try b.isNull(node));
                var values = [2]NodeIndex{ try b.nullNode(b.at(node).type), try b.nestedOf(.concat, &.{ all, node }) };
                all = try b.case(&.{missing}, &values);
            }
            return all;
        }
        const blobs = for (nodes) |node| {
            if (b.at(node).op != .null and b.at(node).type.is(.blob)) break true;
        } else false;
        if (!blobs) return null;
        var result = nodes[0];
        for (nodes[1..]) |node| result = try b.runFunction(&functions.join_bytes, &.{ try b.castTo(result, .{ .kind = .varchar, .form = .blob }, true), try b.castTo(node, .{ .kind = .varchar, .form = .blob }, true) });
        return result;
    }

    /// + - * for types that the kernels do not know. Null if they do.
    fn specialArith(b: *Block, op: vector.ArithOp, left: NodeIndex, right: NodeIndex) Error!?NodeIndex {
        const l = b.at(left).type;
        const r = b.at(right).type;
        const interval: Type = .{ .kind = .varchar, .form = .interval };
        if (l.is(.interval) or r.is(.interval)) {
            if (op == .mul) {
                const span, const by = if (l.is(.interval)) .{ left, right } else .{ right, left };
                return try b.runFunction(&functions.span.mul, &.{ span, try b.toDouble(by) });
            }
            // -x is 0 - x.
            if (op == .sub and b.constantOf(left) == 0 and l.kind == .bigint) return try b.runFunction(&functions.span.mul, &.{ right, try b.constantNode(.{ .kind = .double }, @bitCast(@as(f64, -1))) });
            const to, const by = if (r.is(.interval)) .{ left, right } else .{ right, left };
            const n = b.at(to);
            const given: Type = if (n.op == .null and n.type.kind == .bigint) .{ .kind = .timestamp } else n.type;
            const moment = given.kind == .timestamp or given.kind == .date;
            if ((given.is(.nanos) or given.is(.clock)) and (op == .add or r.is(.interval))) return try b.runTo(if (op == .add) &kinds.move.add else &kinds.move.sub, &.{ to, by }, given, true);
            if (given.isZoned() and (op == .add or r.is(.interval))) return try b.runTo(if (op == .add) &functions.span.add else &functions.span.sub, &.{ to, by }, given, true);
            if ((moment or given.kind == .time or given.is(.interval)) and (op == .add or r.is(.interval)))
                return try b.runTo(if (op == .add) &functions.span.add else &functions.span.sub, &.{ if (given.kind == .date) try b.time(to, .to_timestamp) else to, by }, if (moment) .{ .kind = .timestamp } else if (given.kind == .time) given else interval, true);
            return b.fail("{s} {s} {s} is not supported", .{ l.word(), @tagName(op), r.word() });
        }
        if (op == .sub and (l.isZoned() or r.isZoned()) and b.isMoment(left) and b.isMoment(right)) {
            var ends = [2]NodeIndex{ left, right };
            for (&ends) |*end| end.* = try b.castTo(end.*, .{ .kind = .timestamp, .form = .zoned }, true);
            return try b.runFunction(&functions.span.apart, &ends);
        }
        if (op == .sub and (l.kind == .timestamp or r.kind == .timestamp) and b.isMoment(left) and b.isMoment(right))
            return try b.runFunction(&functions.span.between, &.{ try b.time(left, .to_timestamp), try b.time(right, .to_timestamp) });
        if (op == .add and ((l.kind == .date and r.is(.clock)) or (l.is(.clock) and r.kind == .date)))
            return try b.withType(try b.runFunction(&kinds.date_and_clock, if (l.kind == .date) &.{ left, right } else &.{ right, left }), b.e.zone().typeOf());
        if (op == .add and l.kind == .date and r.kind == .time) return try b.runFunction(&functions.date_and_time, &.{ left, right });
        if (op == .add and l.kind == .time and r.kind == .date) return try b.runFunction(&functions.date_and_time, &.{ right, left });
        if (l.is(.nanos) or r.is(.nanos)) {
            const plain: Type = .{ .kind = .timestamp };
            return try b.specialArith(op, if (l.is(.nanos)) try b.castTo(left, plain, true) else left, if (r.is(.nanos)) try b.castTo(right, plain, true) else right);
        }
        if (l.is(.big) or r.is(.big)) {
            if (try b.bigMath(switch (op) {
                .add => &kinds.big.add,
                .sub => &kinds.big.sub,
                .mul => &kinds.big.mul,
            }, left, right)) |node| return node;
            return try b.float(switch (op) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
            }, try b.toDouble(left), try b.toDouble(right));
        }
        const large = op == .mul and isNumber(l) and isNumber(r) and l.scale + r.scale > 18;
        if (l.is(.wide) or r.is(.wide) or large) return try b.wideMath(switch (op) {
            .add => &functions.wide.add,
            .sub => &functions.wide.sub,
            .mul => &functions.wide.mul,
        }, left, right);
        return null;
    }

    fn divide(b: *Block, rest: bool, left_in: NodeIndex, right_in: NodeIndex) Error!NodeIndex {
        const scale = @max(b.at(left_in).type.scale, b.at(right_in).type.scale);
        for ([_]NodeIndex{ left_in, right_in }) |x| if (!isNumber(b.at(x).type) and b.at(x).op != .null)
            return b.fail("{s} of {s} is not supported yet", .{ if (rest) "%" else "//", b.at(x).type.word() });
        if (!rest and scale > 0) return b.fail("// of decimals is not supported yet", .{});
        const left = try b.rescale(left_in, scale);
        const right = try b.rescale(right_in, scale);
        const l = b.at(left);
        const r = b.at(right);
        const t: Type = .{ .kind = if (scale > 0) .decimal else .bigint, .scale = scale };
        if (l.op == .null or r.op == .null or b.constantOf(right) == 0) return b.nullNode(t);
        if (b.constantOf(left)) |x| if (b.constantOf(right)) |y| if (y != -1)
            return b.constantNode(t, if (rest) @rem(x, y) else @divTrunc(x, y));
        const low: i128, const high: i128 = .{ l.min, l.max };
        const largest = @max(high, -low);
        const bound = if (rest) @min(largest, @max(r.max, -@as(i128, r.min)) - 1) else largest;
        const overflow = !rest and l.min == std.math.minInt(i64) and r.min <= -1 and r.max >= -1;
        const same_sign = rest or r.min >= 0;
        return b.add(.{
            .type = t,
            .op = .{ .divide = .{ .rest = rest, .left = left, .right = right } },
            .min = if (same_sign and low >= 0) 0 else @intCast(@max(-bound, std.math.minInt(i64))),
            .max = if (same_sign and high <= 0) 0 else @intCast(@min(bound, std.math.maxInt(i64))),
            .can_fail = l.can_fail or r.can_fail or overflow,
            .nullable = l.nullable or r.nullable or (r.min <= 0 and r.max >= 0),
        });
    }

    /// The places of strings in alphabetical order, where strings of both sides share one order.
    fn rankBoth(b: *Block, left: *NodeIndex, right: *NodeIndex) Error!void {
        const arena = b.e.arena;
        const l = b.at(left.*);
        const r = b.at(right.*);
        const first = l.strings.?.items;
        const all = if (l.strings == r.strings) first else try std.mem.concat(arena, []const u8, &.{ first, r.strings.?.items });
        const order = try sorting.strings(arena, b.e.pool, all);
        const ranks = try arena.alloc(i32, all.len);
        var rank: i32 = 0;
        for (order, 0..) |item, i| {
            if (i > 0 and !std.mem.eql(u8, all[item.id], all[order[i - 1].id])) rank += 1;
            ranks[item.id] = rank;
        }
        for ([_]*NodeIndex{ left, right }, [_]Node{ l, r }, [_]usize{ 0, if (l.strings == r.strings) 0 else first.len }) |node, n, offset|
            node.* = try b.add(.{ .type = .{ .kind = .bigint }, .op = .{ .map = .{ .arg = node.*, .codes = ranks[offset..][0..n.strings.?.items.len] } }, .min = 0, .max = rank, .nullable = n.nullable });
    }

    /// Makes sure that equal strings have equal codes.
    fn canonical(b: *Block, arg: NodeIndex) Error!NodeIndex {
        const e = b.e;
        const n = b.at(arg);
        if (n.type.kind != .varchar or n.op == .null) return arg;
        const strings = n.strings.?;
        const equal = strings.repeats orelse return arg;
        if (equal.* == .unknown) {
            const since = e.start();
            equal.* = try table.findEqual(if (strings.temporary) e.keep orelse e.arena else e.gpa, e.pool, strings.items);
            e.note(since, "  equal ones of {d} strings", .{strings.items.len});
        }
        const twin = try e.twins.getOrPut(e.arena, strings);
        if (!twin.found_existing) {
            const same = try e.arena.create(Strings);
            same.* = .{ .items = strings.items };
            twin.value_ptr.* = same;
        }
        var result = n;
        result.strings = twin.value_ptr.*;
        if (equal.* == .codes) {
            result.op = .{ .map = .{ .arg = arg, .codes = equal.codes } };
            // The one that stands for the others can be anywhere.
            result.min = 0;
            result.max = @intCast(strings.items.len -| 1);
        }
        return b.add(result);
    }

    fn compare(b: *Block, op_in: vector.CompareOp, left_in: NodeIndex, right_in: NodeIndex) Error!NodeIndex {
        var op = op_in;
        var left = left_in;
        var right = right_in;
        // A constant goes to the right, where the kernels want it.
        if (b.constantOf(left) != null and b.constantOf(right) == null) {
            std.mem.swap(NodeIndex, &left, &right);
            op = switch (op) {
                .eq, .ne => op,
                .lt => .gt,
                .le => .ge,
                .gt => .lt,
                .ge => .le,
            };
        }
        try b.settleTypes(&left, &right);
        if (b.at(left).type.kind == .varchar) if (b.bytesOf(right)) |text| {
            if (b.bytesOf(left)) |other| return b.boolean(holds(op, std.mem.order(u8, other, text)));
            const n = b.at(left);
            if ((op != .eq and op != .ne) or n.strings.?.repeats != null) return b.lookup(left, .{ .compare = .{ .op = op, .text = text } });
            const code: i64 = if (n.strings.?.find(text)) |i|
                @intCast(i)
            else if (n.nullable or n.can_fail)
                -1
            else
                return b.boolean(op == .ne);
            right = try b.add(.{ .type = n.type, .op = .{ .constant = code }, .min = code, .max = code, .strings = n.strings });
        };
        // A constant with more decimals than the column is rounded, so that the column stays as it is.
        if (b.constantOf(right)) |c| {
            const n = b.at(left);
            const t = b.at(right).type;
            if (isNumber(n.type) and isNumber(t) and t.scale > n.type.scale and n.op != .null) {
                const unit = table.pow10(t.scale - n.type.scale);
                const between = @mod(c, unit) != 0;
                if (!between or (op != .eq and op != .ne)) {
                    right = try b.constantNode(n.type, @divFloor(c, unit));
                    if (between) op = switch (op) {
                        .lt => .le,
                        .ge => .gt,
                        else => op,
                    };
                } else if (!n.nullable and !n.can_fail) return b.boolean(op == .ne);
            }
        }
        if (op != .eq and op != .ne and b.at(left).type.kind == .varchar and b.at(right).type.kind == .varchar and
            b.at(left).op != .null and b.at(right).op != .null) try b.rankBoth(&left, &right);
        try b.unify(&left, &right);
        const l = b.at(left);
        const r = b.at(right);
        if (l.op == .null or r.op == .null) return b.nullNode(.{ .kind = .boolean });
        const can_fail = l.can_fail or r.can_fail;
        const double = l.type.kind == .double;
        if (!can_fail and !double and !l.nullable and !r.nullable) {
            const known: ?bool = switch (op) {
                .eq, .ne => if (l.max < r.min or l.min > r.max)
                    op == .ne
                else if (l.min == l.max and r.min == r.max) op == .eq else null,
                .lt => if (l.max < r.min) true else if (l.min >= r.max) false else null,
                .le => if (l.max <= r.min) true else if (l.min > r.max) false else null,
                .gt => if (l.min > r.max) true else if (l.max <= r.min) false else null,
                .ge => if (l.min >= r.max) true else if (l.max < r.min) false else null,
            };
            if (known) |v| return b.boolean(v);
        }
        return b.add(.{
            .type = .{ .kind = .boolean },
            .op = .{ .compare = .{ .op = op, .left = left, .right = right, .double = double } },
            .min = 0,
            .max = 1,
            .can_fail = can_fail,
            .nullable = l.nullable or r.nullable,
        });
    }

    fn both(b: *Block, left: NodeIndex, right: NodeIndex) Error!NodeIndex {
        return b.logic(true, left, right);
    }

    fn either(b: *Block, left: NodeIndex, right: NodeIndex) Error!NodeIndex {
        return b.logic(false, left, right);
    }

    fn logic(b: *Block, is_and: bool, left: NodeIndex, right: NodeIndex) Error!NodeIndex {
        const l = b.at(left);
        const r = b.at(right);
        // A constant side either decides or does not matter.
        if (b.constantOf(left)) |v| if ((v != 0) == is_and) return right else if (!r.can_fail) return left;
        if (b.constantOf(right)) |v| if ((v != 0) == is_and) return left else if (!l.can_fail) return right;
        return b.add(.{
            .type = .{ .kind = .boolean },
            .op = if (is_and) .{ .both = .{ .left = left, .right = right } } else .{ .either = .{ .left = left, .right = right } },
            .min = 0,
            .max = 1,
            .can_fail = l.can_fail or r.can_fail,
            .nullable = l.nullable or r.nullable,
        });
    }

    fn negate(b: *Block, arg: NodeIndex) Error!NodeIndex {
        const n = b.at(arg);
        if (b.constantOf(arg)) |v| return b.boolean(v == 0);
        if (n.op == .null) return arg;
        return b.add(.{ .type = n.type, .op = .{ .not = arg }, .min = 0, .max = 1, .can_fail = n.can_fail, .nullable = n.nullable });
    }

    fn float(b: *Block, op: vector.FloatOp, left: NodeIndex, right: NodeIndex) Error!NodeIndex {
        const l = b.at(left);
        const r = b.at(right);
        if (l.op == .null or r.op == .null) return b.nullNode(.{ .kind = .double });
        if (b.constantOf(left)) |x| if (b.constantOf(right)) |y| {
            const p = vector.asDouble(x);
            const q = vector.asDouble(y);
            return b.constantNode(.{ .kind = .double }, @bitCast(switch (op) {
                .add => p + q,
                .sub => p - q,
                .mul => p * q,
                .div => p / q,
                .pow => std.math.pow(f64, p, q),
            } + 0.0));
        };
        return b.add(.{ .type = .{ .kind = .double }, .op = .{ .float = .{ .op = op, .left = left, .right = right } }, .can_fail = l.can_fail or r.can_fail, .nullable = l.nullable or r.nullable });
    }

    fn arith(b: *Block, op: vector.ArithOp, left_in: NodeIndex, right_in: NodeIndex) Error!NodeIndex {
        var left = left_in;
        var right = right_in;
        if (op == .add and b.at(left).type.kind == .bigint and b.at(right).type.kind == .date) std.mem.swap(NodeIndex, &left, &right);
        const l = b.at(left).type;
        const r = b.at(right).type;
        if ((l.kind == .double or r.kind == .double) and !l.is(.interval) and !r.is(.interval)) {
            const result = try b.float(switch (op) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
            }, try b.toDouble(left), try b.toDouble(right));
            return if (b.isSingle(left, right)) b.toFloat(result) else result;
        }
        if (try b.specialArith(op, left, right)) |node| return node;
        var result: Type = .{ .kind = .bigint };
        if (l.kind == .date and op != .mul and (r.kind == .bigint or (r.kind == .date and op == .sub))) {
            result.kind = if (r.kind == .date) .bigint else .date;
        } else if (!isNumber(l) or !isNumber(r)) {
            return b.fail("{s} {s} {s} is not supported", .{ l.word(), @tagName(op), r.word() });
        } else if (op == .mul) {
            result.scale = l.scale + r.scale;
        } else {
            result.scale = @max(l.scale, r.scale);
            left = try b.rescale(left, result.scale);
            right = try b.rescale(right, result.scale);
        }
        if (result.scale > 0) result.kind = .decimal;
        const l_node = b.at(left);
        const r_node = b.at(right);
        if (l_node.op == .null or r_node.op == .null) return b.nullNode(result);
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
        if (b.constantOf(left) != null and b.constantOf(right) != null) {
            if (checked) return b.fail("a constant is out of range", .{});
            return b.constantNode(result, @intCast(min));
        }
        return b.add(.{
            .type = result,
            .op = .{ .arith = .{ .op = op, .left = left, .right = right, .checked = checked } },
            .min = @intCast(std.math.clamp(min, low, high)),
            .max = @intCast(std.math.clamp(max, low, high)),
            .can_fail = checked or l_node.can_fail or r_node.can_fail,
            .nullable = l_node.nullable or r_node.nullable,
        });
    }

    const Length = struct { months: NodeIndex, micros: NodeIndex };

    /// Whether `lengthOfTime` knows it.
    fn isLength(e: *const Expr) bool {
        if (e.* == .interval) return true;
        if (e.* != .call or e.call.args.len != 1 or e.call.name.len < 6) return false;
        const name = e.call.name;
        if (!std.ascii.startsWithIgnoreCase(name, "to_") or (name[name.len - 1] | 0x20) != 's') return false;
        return table.TimeUnit.named(name[3..]) != null;
    }

    /// An interval that is computed from numbers, such as to_days(n). Null if it is none.
    fn lengthOfTime(b: *Block, e: *const Expr) Error!?Length {
        if (e.* == .interval) return .{
            .months = try b.constantNode(.{ .kind = .bigint }, e.interval.months),
            .micros = try b.constantNode(.{ .kind = .bigint }, e.interval.days * table.day_micros + e.interval.micros),
        };
        if (e.* != .call or e.call.args.len != 1 or e.call.name.len < 6) return null;
        const name = e.call.name;
        if (!std.ascii.startsWithIgnoreCase(name, "to_") or (name[name.len - 1] | 0x20) != 's') return null;
        if (table.TimeUnit.named(name[3..])) |u| {
            const n = try b.value(e.call.args[0]);
            if (b.at(n).op != .null and b.at(n).type.kind != .bigint) return null;
            const zero = try b.constantNode(.{ .kind = .bigint }, 0);
            const amount = try b.arith(.mul, n, try b.constantNode(.{ .kind = .bigint }, u.micros() orelse u.months().?));
            return if (u.micros() != null) .{ .months = zero, .micros = amount } else .{ .months = amount, .micros = zero };
        }
        return null;
    }

    fn shiftBy(b: *Block, arg: NodeIndex, by: Length, minus: bool) Error!NodeIndex {
        const zero = try b.constantNode(.{ .kind = .bigint }, 0);
        const months = if (minus) try b.arith(.sub, zero, by.months) else by.months;
        const micros = if (minus) try b.arith(.sub, zero, by.micros) else by.micros;
        const f = &functions.list[functions.find("shift_time", 3, 0).?];
        return b.runFunction(f, &.{ try b.time(arg, .to_timestamp), months, micros });
    }

    /// Adds an interval to a date or timestamp. The result is a timestamp.
    fn shift(b: *Block, arg: NodeIndex, by: @FieldType(Expr, "interval"), minus: bool) Error!NodeIndex {
        const sign: i64 = if (minus) -1 else 1;
        const kind = b.at(arg).type.kind;
        if (b.at(arg).op == .null) return b.nullNode(.{ .kind = .timestamp });
        if (kind != .date and kind != .timestamp) return b.fail("an interval can only be added to a date or timestamp", .{});
        const limit: i64 = if (kind == .date) table.max_days else table.max_days * table.day_micros;
        if (b.at(arg).min < -limit or b.at(arg).max > limit) return b.shiftBy(arg, (try b.lengthOfTime(&.{ .interval = by })).?, minus);
        const from = if (by.months != 0) try b.time(arg, .{ .add_months = sign * by.months }) else try b.time(arg, .to_timestamp);
        const micros = sign * (by.days * table.day_micros + by.micros);
        if (micros == 0) return from;
        const n = b.at(from);
        const min = std.math.add(i64, n.min, micros) catch return b.fail("the timestamp is out of range", .{});
        const max = std.math.add(i64, n.max, micros) catch return b.fail("the timestamp is out of range", .{});
        if (b.constantOf(from) != null) return b.constantNode(.{ .kind = .timestamp }, min);
        return b.add(.{
            .type = .{ .kind = .timestamp },
            .op = .{ .arith = .{ .op = .add, .left = from, .right = try b.constantNode(.{ .kind = .bigint }, micros), .checked = false } },
            .min = min,
            .max = max,
            .nullable = n.nullable,
            .can_fail = n.can_fail,
        });
    }

    /// Something from a date or timestamp.
    fn time(b: *Block, arg: NodeIndex, what: table.TimeChange) Error!NodeIndex {
        const n = b.at(arg);
        const kind: table.Kind = switch (what) {
            .part, .dow, .isodow, .doy, .count => .bigint,
            .truncate, .add_months, .to_timestamp => .timestamp,
            .to_date, .last_day => .date,
        };
        if (n.op == .null) return b.nullNode(.{ .kind = kind });
        if (n.type.kind == .varchar) if (b.textOf(arg)) |text|
            return b.time(try b.constantNode(.{ .kind = .timestamp }, table.readTimestamp(text) orelse return b.fail("'{s}' is not a timestamp", .{text})), what);
        if (n.type.is(.nanos)) return b.time(try b.convertTo(arg, .{ .kind = .timestamp }, true), what);
        if (n.type.kind != .date and n.type.kind != .timestamp) return b.fail("{s} is not a date or timestamp", .{n.type.word()});
        if (n.type.isZoned()) {
            const plain: Type = .{ .kind = .timestamp };
            switch (what) {
                // Hours pass everywhere, but days start when they do there.
                .count => |unit| if (isShort(unit)) return b.time(try b.withType(try b.time(arg, .{ .truncate = unit }), plain), what),
                .truncate => |unit| switch (unit) {
                    .microsecond, .millisecond, .second => return b.withType(try b.time(try b.withType(arg, plain), what), n.type),
                    .minute => return b.runTo(&functions.span.minute, &.{arg}, n.type, true),
                    else => {},
                },
                else => {},
            }
            const local = try b.convertTo(arg, .{ .kind = .timestamp }, true);
            const result = try b.time(local, what);
            return if (what == .truncate or what == .add_months) b.convertTo(result, n.type, true) else result;
        }
        if (n.type.kind == kind and (what == .to_date or what == .to_timestamp)) return arg;
        const is_date = n.type.kind == .date;
        const limit: i64 = if (is_date) table.max_days else table.max_days * table.day_micros;
        // An empty input has a smallest value above its largest.
        if (n.min <= n.max and (n.min < -limit or n.max > limit)) {
            // Some may be infinite.
            const unit: table.TimeUnit, const months: i64 = switch (what) {
                .part, .count, .truncate => |unit| .{ unit, 0 },
                .add_months => |m| .{ .day, m },
                else => .{ .day, 0 },
            };
            const whole: Type = .{ .kind = .bigint };
            return b.runTo(&functions.change_any, &.{ arg, try b.constantNode(whole, @intFromEnum(what)), try b.constantNode(whole, @intFromEnum(unit)), try b.constantNode(whole, months) }, .{ .kind = kind }, true);
        }
        if (n.min > n.max) return b.nullNode(.{ .kind = kind });
        const Range = struct { i64, i64 };
        const min, const max = switch (what) {
            .dow => Range{ 0, 6 },
            .isodow => Range{ 1, 7 },
            .doy => Range{ 1, 366 },
            .part => |unit| switch (unit) {
                .microsecond => Range{ 0, 59_999_999 },
                .millisecond => Range{ 0, 59_999 },
                .second, .minute => Range{ 0, 59 },
                .hour => Range{ 0, 23 },
                .day => Range{ 1, 31 },
                .week => Range{ 1, 53 },
                .month => Range{ 1, 12 },
                .quarter => Range{ 1, 4 },
                .year, .decade, .century, .millennium => Range{ changeOne(what, is_date, n.min), changeOne(what, is_date, n.max) },
            },
            // The others keep the order.
            else => Range{ changeOne(what, is_date, n.min), changeOne(what, is_date, n.max) },
        };
        if (b.constantOf(arg)) |v| return b.constantNode(.{ .kind = kind }, changeOne(what, is_date, v));
        return b.add(.{
            .type = .{ .kind = kind },
            .op = .{ .time = .{ .what = what, .is_date = is_date, .arg = arg } },
            .min = min,
            .max = max,
            .nullable = n.nullable,
            .can_fail = n.can_fail,
        });
    }

    fn changeOne(what: table.TimeChange, is_date: bool, v: i64) i64 {
        return switch (what) {
            inline .part, .count, .truncate => |unit, tag| table.changeTime(tag, unit, 0, is_date, v),
            .add_months => |n| table.changeTime(.add_months, .day, n, is_date, v),
            inline else => |_, tag| table.changeTime(tag, .day, 0, is_date, v),
        };
    }

    /// Functions such as year(x) and dow(x), also as extract(year FROM x). Null if it is none.
    fn timePart(b: *Block, name: []const u8, arg_expr: *const Expr) Error!?NodeIndex {
        const is = std.ascii.eqlIgnoreCase;
        const what: table.TimeChange = what: {
            if (name.len > 2 and !is(name, "min")) if (table.TimeUnit.named(name)) |unit| break :what .{ .part = unit };
            if (is(name, "dow") or is(name, "dayofweek") or is(name, "weekday")) break :what .dow;
            if (is(name, "isodow")) break :what .isodow;
            if (is(name, "doy") or is(name, "dayofyear")) break :what .doy;
            if (is(name, "weekofyear")) break :what .{ .part = .week };
            if (is(name, "dayofmonth")) break :what .{ .part = .day };
            if (is(name, "last_day")) break :what .last_day;
            if (is(name, "epoch")) {
                const t = b.at(try b.value(arg_expr)).type;
                if (t.kind == .time or t.is(.interval)) return null;
                break :what .to_timestamp;
            }
            if (is(name, "dayname") or is(name, "monthname")) {
                const names: []const []const u8 = if (is(name, "dayname")) &write.weekdays else &write.months;
                const arg = try b.time(try b.value(arg_expr), if (is(name, "dayname")) .dow else .{ .part = .month });
                return try b.nameOf(arg, names, if (is(name, "dayname")) 0 else 1);
            }
            return null;
        };
        var given = try b.value(arg_expr);
        if (b.at(given).type.is(.clock)) given = try b.castTo(given, .{ .kind = .time }, true);
        const kind = b.at(given).type;
        if ((kind.kind == .time or kind.is(.interval)) and b.at(given).op != .null) {
            if (what != .part) return b.fail("{s} has no part {s}", .{ kind.word(), name });
            const f = &functions.list[functions.find("part_of", 2, 0).? + @intFromBool(kind.kind != .time)];
            return try b.runFunction(f, &.{ try b.textNode(@tagName(what.part)), given });
        }
        // Seconds are counted from 1970 in UTC.
        const counted = if (is(name, "epoch") and b.at(given).type.isZoned()) try b.withType(given, .{ .kind = .timestamp }) else given;
        const result = try b.time(counted, what);
        if (!is(name, "epoch")) return result;
        // Microseconds are seconds with 6 decimals.
        if (b.at(result).op == .null) return try b.nullNode(.{ .kind = .double });
        if (b.constantOf(result)) |v| return try b.toDouble(try b.constantNode(.{ .kind = .decimal, .scale = 6 }, v));
        const n = b.at(result);
        return try b.add(.{ .type = .{ .kind = .double }, .op = .{ .to_double = .{ .arg = result, .scale = 6 } }, .nullable = n.nullable, .can_fail = n.can_fail });
    }

    /// One of some names for each integer from `first` on.
    fn nameOf(b: *Block, arg: NodeIndex, names: []const []const u8, first: i64) Error!NodeIndex {
        const n = b.at(arg);
        if (n.op == .null) return b.nullNode(.{ .kind = .varchar });
        if (b.constantOf(arg)) |v| return b.textNode(names[@intCast(v - first)]);
        const codes = try b.e.arena.alloc(i32, names.len + @as(usize, @intCast(first)));
        for (codes, 0..) |*c, i| c.* = @intCast(i -| @as(usize, @intCast(first)));
        const strings = try b.e.arena.create(Strings);
        strings.* = .{ .items = names };
        return b.add(.{ .type = .{ .kind = .varchar }, .op = .{ .map = .{ .arg = arg, .codes = codes } }, .min = 0, .max = @intCast(names.len - 1), .nullable = n.nullable, .can_fail = n.can_fail, .strings = strings });
    }

    /// Text for a date by a pattern. Each day in the range of the values gets its text once.
    fn formatTime(b: *Block, arg_in: NodeIndex, pattern: []const u8) Error!NodeIndex {
        const arena = b.e.arena;
        if (b.at(arg_in).op == .null) return b.nullNode(.{ .kind = .varchar });
        const with_time = for ([_][]const u8{ "%H", "%M", "%S", "%f" }) |p| {
            if (std.mem.find(u8, pattern, p) != null) break true;
        } else false;
        const arg = try b.time(arg_in, if (with_time) .to_timestamp else .to_date);
        const n = b.at(arg);
        const unit: i64 = if (n.type.kind == .date) table.day_micros else 1;
        const first = b.constantOf(arg) orelse n.min;
        const endless = @max(-n.min, n.max) > @as(i64, if (n.type.kind == .date) table.max_days else table.max_days * table.day_micros);
        const count = if (endless) std.math.maxInt(i64) else if (b.constantOf(arg) != null) 1 else @divFloor(n.max - n.min, @divExact(table.day_micros, unit)) + 1;
        if (count > 1 << 20) return b.runFunction(&functions.list[functions.find("strftime", 2, 0).?], &.{ try b.time(arg, .to_timestamp), try b.textNode(pattern) });
        const items = try arena.alloc([]const u8, @intCast(count));
        for (items, 0..) |*item, i| {
            var out: std.Io.Writer.Allocating = .init(arena);
            const step = @as(i64, @intCast(i)) * table.day_micros;
            const ok = write.formatTime(&out.writer, pattern, first * unit + step, null) catch return error.OutOfMemory;
            if (ok == null) return b.fail("the pattern '{s}' of strftime is not supported yet", .{pattern});
            item.* = out.written();
        }
        if (b.constantOf(arg) != null) return b.textNode(items[0]);
        const day = try b.time(arg, .to_date);
        const offset = try b.arith(.sub, day, try b.constantNode(.{ .kind = .date }, b.at(day).min));
        const strings = try arena.create(Strings);
        var all: table.Dictionary = .empty;
        const codes = try arena.alloc(i32, items.len);
        for (codes, items) |*code, item| code.* = @intCast((try all.getOrPut(arena, item)).index);
        strings.* = .{ .items = all.keys() };
        return b.add(.{ .type = .{ .kind = .varchar }, .op = .{ .map = .{ .arg = offset, .codes = codes } }, .min = 0, .max = @intCast(all.count() - 1), .nullable = n.nullable, .can_fail = n.can_fail, .strings = strings });
    }

    fn unitNamed(b: *Block, e: *const Expr) Error!table.TimeUnit {
        const text = b.textOf(try b.value(e)) orelse return b.fail("the unit of time must be a constant string", .{});
        if (table.TimeUnit.named(text)) |u| return u;
        return b.fail("the unit of time '{s}' is not supported", .{text});
    }

    pub fn cast(b: *Block, arg: NodeIndex, to: Type) Error!NodeIndex {
        return b.castTo(arg, to, true);
    }

    /// What does not fit is an error if `strict`, and otherwise NULL.
    /// Whether it is as long everywhere, which days are not.
    fn isShort(unit: table.TimeUnit) bool {
        return switch (unit) {
            .microsecond, .millisecond, .second, .minute, .hour => true,
            else => false,
        };
    }

    /// The same values with another type, which has to mean the same.
    fn withType(b: *Block, arg: NodeIndex, t: Type) Error!NodeIndex {
        var n = b.at(arg);
        n.type = t;
        return b.add(n);
    }

    /// Reads the zones that texts name, before several threads look for them. Gives a number that
    /// says where they are.
    fn readZones(b: *Block, texts: NodeIndex) Error!NodeIndex {
        const e = b.e;
        const z = e.zones orelse return b.fail("this needs time zones", .{});
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        const one = [_][]const u8{b.textOf(texts) orelse ""};
        for (if (b.at(texts).strings != null and b.constantOf(texts) == null) b.at(texts).strings.?.items else &one) |text| {
            var words = std.mem.tokenizeScalar(u8, text, ' ');
            while (words.next()) |word| if (std.ascii.isAlphabetic(word[0]) and word.len < 60 and !(try seen.getOrPut(e.arena, word)).found_existing) {
                // Names of months are no zones, and are not looked for.
                if (word.len > 3 or std.ascii.isUpper(word[word.len - 1])) _ = try z.find(e.gpa, e.io, word);
            };
        }
        return b.constantNode(.{ .kind = .bigint }, @intCast(@intFromPtr(&z.list)));
    }

    /// The texts of a constant list. Null if it is something else.
    fn textsOf(b: *Block, node: NodeIndex) Error!?[]const []const u8 {
        const n = b.at(node);
        if (!n.type.is(.list) or !nesting.elementOf(n.type).isText()) return null;
        const bytes = b.bytesOf(node) orelse return null;
        const cells = try boxed.elementsOf(b.e.arena, n.type, bytes);
        const texts = try b.e.arena.alloc([]const u8, cells.len);
        for (texts, cells) |*to, cell| to.* = if (cell == .bytes) cell.bytes else return null;
        return texts;
    }

    /// How far the zone of the session is from UTC.
    fn offsetPart(b: *Block, part: []const u8, given: NodeIndex) Error!NodeIndex {
        if (b.at(given).type.is(.clock)) {
            const offset = try b.runFunction(&kinds.clock_offset, &.{given});
            const seconds = try b.constantNode(.{ .kind = .bigint }, if (part.len == "timezone".len) 1 else if (std.ascii.endsWithIgnoreCase(part, "hour")) 3600 else 60);
            const units = try b.divide(false, offset, seconds);
            return if (std.ascii.endsWithIgnoreCase(part, "minute")) b.divide(true, units, try b.constantNode(.{ .kind = .bigint }, 60)) else units;
        }
        if (!b.at(given).type.isZoned()) return b.fail("only a time with a zone has a {s}", .{part});
        const unit: i64, const most: i64 = if (part.len == "timezone".len) .{ 1, std.math.maxInt(i64) } else if (std.ascii.endsWithIgnoreCase(part, "hour")) .{ 3600, 100 } else .{ 60, 60 };
        const whole: Type = .{ .kind = .bigint };
        return b.runFunction(&functions.zone_offset, &.{ given, try b.constantNode(whole, unit), try b.constantNode(whole, most) });
    }

    /// Functions that say something about values, about their types or about the session.
    fn fact(b: *Block, name: []const u8, args: []const *const Expr) Error!?NodeIndex {
        const e = b.e;
        const arena = e.arena;
        const is = std.ascii.eqlIgnoreCase;
        const text: Type = .{ .kind = .varchar };
        const whole: Type = .{ .kind = .bigint };
        if (args.len == 0) {
            for ([_][2][]const u8{ .{ "current_schema", "main" }, .{ "current_database", "memory" }, .{ "current_catalog", "memory" }, .{ "current_user", "duckdb" }, .{ "session_user", "duckdb" }, .{ "user", "duckdb" }, .{ "current_role", "duckdb" }, .{ "version", "scaupdb" } }) |x| if (is(name, x[0])) return try b.textNode(x[1]);
            if (is(name, "uuidv4")) return try b.runFunction(&functions.random_uuid, &.{ try b.randomNumbers(), try b.randomNumbers() });
            if (is(name, "uuidv7")) return try b.runFunction(&formats.uuid_7, &.{ try b.withType((try b.nowNamed("now")).?, whole), try b.randomNumbers(), try b.randomNumbers() });
            return null;
        }
        const many: ?*const functions.Function = if (is(name, "format")) &formats.format else if (is(name, "printf")) &formats.printf else if (is(name, "hash")) &formats.hash else null;
        if (many) |f| {
            const nodes = try arena.alloc(NodeIndex, args.len);
            for (nodes, args) |*node, arg| node.* = try b.value(arg);
            if (f == &formats.hash) return try b.withType(try b.runFunction(f, nodes), .{ .kind = .bigint, .bits = 63 });
            nodes[0] = try b.textual(nodes[0]);
            return try b.runFunction(f, nodes);
        }
        if (is(name, "constant_or_null")) {
            const first = try b.value(args[0]);
            var missing = try b.boolean(false);
            for (args[1..]) |arg| missing = try b.either(missing, try b.isNull(try b.value(arg)));
            var both_ = [2]NodeIndex{ try b.nullNode(b.at(first).type), first };
            return try b.case(&.{missing}, &both_);
        }
        if (is(name, "regexp_extract") and args.len >= 3) if (try b.textsOf(try b.value(args[2]))) |fields| {
            // A field for each group.
            const all = try arena.alloc(*const Expr, fields.len * 2);
            for (fields, 0..) |field, i| {
                const own = try arena.dupe(*const Expr, args);
                own[2] = try e.node_(.{ .number = .{ .value = @intCast(i + 1), .scale = 0 } });
                all[i * 2] = try e.node_(.{ .string = field });
                all[i * 2 + 1] = try e.node_(.{ .call = .{ .name = name, .args = own } });
            }
            const all_fields = (try b.nested("struct_pack", all)).?;
            const missing = try b.isNull(try b.value(args[0]));
            if (b.constantOf(missing) == 0) return all_fields;
            var both_ = [2]NodeIndex{ try b.nullNode(b.at(all_fields).type), all_fields };
            return try b.case(&.{missing}, &both_);
        };
        if (is(name, "parse_path") and args.len <= 2) {
            const nodes = try arena.alloc(NodeIndex, args.len);
            for (nodes, args) |*node, arg| node.* = try b.textual(try b.value(arg));
            return try b.runTo(&formats.parts_of_path, nodes, try nesting.listOf(arena, text), true);
        }
        if (is(name, "trunc") and args.len == 2) {
            const x = try b.value(args[0]);
            const digits = try b.value(args[1]);
            var to = b.at(x).type;
            if (b.at(x).op == .null or b.at(digits).op == .null) return try b.nullNode(to);
            if (!boxed.isNumeric(to) or b.at(digits).type.kind != .bigint) return b.fail("trunc needs two numbers", .{});
            if (to.kind == .decimal or to.is(.wide)) if (b.constantOf(digits)) |n| {
                to.scale = @intCast(std.math.clamp(n, 0, to.scale));
                if (to.kind == .decimal and to.scale == 0) to = whole;
            };
            return try b.runTo(&formats.cut, &.{ x, digits }, to, true);
        }
        if (args.len != 1 and !std.ascii.startsWithIgnoreCase(name, "enum_range")) return null;
        if (is(name, "typeof")) return try b.textNode(try (try b.declared(args[0])).name(arena));
        if (is(name, "pg_typeof")) return try b.textNode(try std.ascii.allocLowerString(arena, try (try b.declared(args[0])).name(arena)));
        if (is(name, "error")) {
            // Rows have it, and not the query, so that a branch that nothing takes has no error.
            const settled = try b.fixRows();
            const lines = try arena.alloc(i64, settled.rows);
            for (lines, 0..) |*l, i| l.* = @intCast(i);
            const line = try b.attachColumn(.{ .name = "", .type = whole, .values = .{ .w64 = lines }, .min = 0, .max = @intCast(settled.rows -| 1) });
            return try b.runTo(&formats.failure, &.{ line, try b.toText(try b.value(args[0])) }, .{ .kind = .bigint, .bits = 0 }, true);
        }
        if (is(name, "uuid_extract_timestamp")) return try b.withType(try b.function(name, args), e.zone().typeOf());
        if (!std.ascii.startsWithIgnoreCase(name, "enum_")) return null;
        const first = try b.value(args[0]);
        const bounds = is(name, "enum_range_boundary") and args.len == 2;
        const last = if (bounds) try b.value(args[1]) else first;
        const t = if (b.at(first).type.is(.member)) b.at(first).type else b.at(last).type;
        if (!t.is(.member)) return b.fail("{s} needs a value of an enum", .{name});
        const names = t.parts.?.names;
        if (is(name, "enum_first")) return try b.textNode(names[0]);
        if (is(name, "enum_last")) return try b.textNode(names[names.len - 1]);
        if (is(name, "enum_code")) return try b.runFunction(&formats.place_in_enum, &.{first});
        if (!bounds and !is(name, "enum_range")) return null;
        var from: usize = 0;
        var to = names.len;
        if (bounds) for ([_]NodeIndex{ first, last }, 0..) |node, i| if (b.at(node).op != .null) {
            const bytes = b.bytesOf(node) orelse return b.fail("{s} needs constant values", .{name});
            const place = std.mem.readInt(u16, bytes[0..2], .big);
            if (i == 0) from = place else to = place + 1;
        };
        const nodes = try arena.alloc(NodeIndex, to -| from);
        for (nodes, from..) |*node, i| node.* = try b.textNode(names[i]);
        return try b.runTo(nesting.functionOf(.make), nodes, try nesting.listOf(arena, text), true);
    }

    /// The type of a value as DuckDB sees it, where constants and sums have another width than here.
    fn declared(b: *Block, x: *const Expr) Error!Type {
        const arena = b.e.arena;
        const is = std.ascii.eqlIgnoreCase;
        const narrow: Type = .{ .kind = .bigint, .bits = 32 };
        switch (x.*) {
            .number => |n| {
                if (n.scale == 0) return if (n.value >= std.math.minInt(i32) and n.value <= std.math.maxInt(i32)) narrow else .{ .kind = .bigint };
                var digits: u8 = 1;
                while (digits < 18 and @abs(n.value) >= table.pow10(digits)) digits += 1;
                return .{ .kind = .decimal, .scale = n.scale, .precision = @max(digits, n.scale + @intFromBool(n.scale == 0)) };
            },
            .cast => |c| return if (c.type.isZoned()) b.e.zone().typeOf() else c.type,
            .column => |c| if (try (if (b.grouping) |g| g.block else b).resolve(c)) |p| return (if (b.grouping) |g| g.block else b).relations.items[p.relation].table.columns[p.column].declaredType(),
            .binary => |o| switch (o.op) {
                .add, .sub, .mul, .mod, .int_div => {
                    const l = try b.declared(o.left);
                    const r = try b.declared(o.right);
                    if (l.kind == .bigint and r.kind == .bigint) {
                        // A constant takes the type of the other side.
                        if (o.right.* == .number and o.left.* != .number and l.bits > 0) return l;
                        if (o.left.* == .number and o.right.* != .number and r.bits > 0) return r;
                        return if (l.bits >= r.bits) l else r;
                    }
                },
                else => {},
            },
            .aggregate => |g| {
                if (g.func == .count) return .{ .kind = .bigint };
                const arg = if (g.arg) |a| try b.declared(a) else narrow;
                if (g.func == .min or g.func == .max) return arg;
                if (g.func == .sum and arg.kind == .bigint) return .huge;
                if (g.func == .sum and arg.kind == .decimal) return .{ .kind = .varchar, .form = .wide, .precision = 38, .scale = arg.scale };
                if (g.func == .avg) return .{ .kind = .double };
            },
            .call => |c| {
                if (is(c.name, "list_value") or is(c.name, "array_value")) {
                    var t: ?Type = null;
                    for (c.args) |arg| {
                        const own = try b.declared(arg);
                        t = if (t) |old| (if (old.kind == .bigint and own.kind == .bigint) (if (old.bits >= own.bits) old else own) else try boxed.common(arena, old, own) orelse old) else own;
                    }
                    const element = t orelse return b.typeOrUnknown(try b.value(x));
                    return if (is(c.name, "array_value")) arrayOf(arena, element, @intCast(c.args.len)) else nesting.listOf(arena, element);
                }
                if (is(c.name, "union_value") and c.args.len == 2) {
                    const parts = try arena.create(table.Parts);
                    parts.* = .{ .names = try arena.dupe([]const u8, &.{c.args[0].string}), .types = try arena.dupe(Type, &.{try b.declared(c.args[1])}) };
                    return .{ .kind = .varchar, .form = .choice, .parts = parts };
                }
                if (is(c.name, "struct_pack") or is(c.name, "row")) {
                    const step: usize = if (is(c.name, "row")) 1 else 2;
                    const types = try arena.alloc(Type, c.args.len / step);
                    const names = try arena.alloc([]const u8, if (step == 2) types.len else 0);
                    for (types, 0..) |*t, i| t.* = try b.declared(c.args[(i + 1) * step - 1]);
                    for (names, 0..) |*n, i| n.* = c.args[i * 2].string;
                    return nesting.recordOf(arena, names, types);
                }
            },
            else => {},
        }
        return b.typeOrUnknown(try b.value(x));
    }

    /// x AT TIME ZONE 'name': what the clocks there show at x, or when they show x.
    fn atZone(b: *Block, name: NodeIndex, arg: NodeIndex) Error!NodeIndex {
        const e = b.e;
        if (b.at(name).op == .null or b.at(arg).op == .null) return b.nullNode(.{ .kind = .timestamp });
        const text = b.textOf(name) orelse return b.fail("AT TIME ZONE needs a constant name", .{});
        const there = (if (e.zones) |z| try z.find(e.gpa, e.io, text) else null) orelse return b.fail("the time zone {s} is not known", .{text});
        if (b.at(arg).type.isZoned()) return b.castTo(try b.withType(arg, there.typeOf()), .{ .kind = .timestamp }, true);
        if (b.at(arg).type.kind == .varchar and b.textOf(arg) == null) return b.fail("AT TIME ZONE needs a timestamp", .{});
        return b.withType(try b.convertTo(try b.time(arg, .to_timestamp), there.typeOf(), true), e.zone().typeOf());
    }

    fn castTo(b: *Block, arg: NodeIndex, given: Type, strict: bool) Error!NodeIndex {
        const n = b.at(arg);
        // Types that a query names have no zone yet.
        const to = if (given.isZoned() and given.parts != null) given else try zoning.within(b.e.zone(), b.e.arena, given);
        if (n.op == .null) return b.nullNode(to);
        if (to.isText()) return b.toText(arg);
        if (n.type.same(to)) return arg;
        if (n.type.isBoxed() or to.isBoxed() or n.type.isZoned() or to.isZoned() or (to.kind == .timestamp and to.bits != 64) or (n.type.kind != .varchar and to.kind == .time)) {
            if (to.isZoned() and n.type.isText()) {
                // A text may name a zone.
                const named = for (if (b.constantOf(arg) == null) n.strings.?.items else &.{b.textOf(arg).?}) |text| {
                    const word = std.mem.trimEnd(u8, text, " ");
                    if (word.len > 17 and std.ascii.isAlphabetic(word[word.len - 1]) and !std.ascii.endsWithIgnoreCase(word, "z") and !std.ascii.endsWithIgnoreCase(word, "utc") and !std.ascii.endsWithIgnoreCase(word, "bc")) break true;
                } else false;
                if (named) return b.convertTo(try b.runFunction(&functions.offset_for_name, &.{ arg, try b.readZones(arg) }), to, strict);
            }
            if (!castable(n.type, to)) return b.fail("a cast from {s} to {s} is not supported", .{ n.type.word(), to.word() });
            return b.convertTo(arg, to, strict);
        }
        if (isFloat(to) and isNumber(n.type)) return b.toFloat(try b.toDouble(arg));
        if (isFloat(to) and n.type.kind == .double) return b.convertTo(arg, to, strict);
        if (n.type.kind == .varchar) return b.parse(arg, to, strict);
        if (n.type.kind == .double and isNumber(to)) {
            const range = to.range();
            const unit: f64 = @floatFromInt(table.pow10(to.scale));
            const half_even = to.kind == .bigint;
            if (b.constantOf(arg)) |v| {
                if (vector.fromDouble(vector.asDouble(v) * unit, half_even, range[0], range[1])) |x| return b.constantNode(to, x);
                if (!strict) return b.nullNode(to);
                return b.fail("a value cannot be cast to {s}, or does not fit in it", .{to.word()});
            }
            return b.add(.{
                .type = .{ .kind = to.kind, .scale = to.scale },
                .op = .{ .from_double = .{ .arg = arg, .unit = unit, .half_even = half_even, .min = range[0], .max = range[1], .strict = strict } },
                .min = range[0],
                .max = range[1],
                .nullable = n.nullable or !strict,
                .can_fail = n.can_fail or strict,
            });
        }
        if (to.kind == .double and isNumber(n.type)) return b.toDouble(arg);
        if (to.kind == .date) if (b.textOf(arg)) |text|
            return b.constantNode(.{ .kind = .date }, table.readDate(text) orelse return b.fail("'{s}' is not a date", .{text}));
        if (to.kind == .timestamp and n.type.kind == .date) return b.time(arg, .to_timestamp);
        if (to.kind == .date and n.type.kind == .timestamp) return b.time(arg, .to_date);
        if (isNumber(to) and isNumber(n.type)) {
            var result = arg;
            if (to.scale >= n.type.scale) {
                result = try b.rescale(arg, to.scale);
            } else {
                const divisor = table.pow10(n.type.scale - to.scale);
                result = try b.add(.{
                    .type = .{ .kind = to.kind, .scale = to.scale },
                    .op = .{ .round = .{ .arg = arg, .divisor = divisor } },
                    .min = @divFloor(n.min, divisor),
                    .max = @divFloor(n.max, divisor) + 1,
                    .nullable = n.nullable,
                    .can_fail = n.can_fail,
                });
            }
            const r = b.at(result);
            const range = to.range();
            if (r.min >= range[0] and r.max <= range[1]) return result;
            if (b.constantOf(result)) |v| if (v < range[0] or v > range[1]) {
                if (!strict) return b.nullNode(to);
                return b.fail("a value cannot be cast to {s}, or does not fit in it", .{to.word()});
            };
            return b.add(.{
                .type = r.type,
                .op = .{ .limit = .{ .arg = result, .min = range[0], .max = range[1], .strict = strict } },
                .min = std.math.clamp(r.min, range[0], range[1]),
                .max = std.math.clamp(r.max, range[0], range[1]),
                .nullable = r.nullable or !strict,
                .can_fail = r.can_fail or strict,
            });
        }
        if (n.type.kind == .timestamp and to.kind == .timestamp) return b.withType(arg, to);
        if (n.type.kind == to.kind) return arg;
        if (n.type.kind == .boolean and isNumeric(to)) {
            const condition_ = if (n.isCondition()) arg else try b.add(.{ .type = n.type, .op = .{ .truth = arg }, .min = 0, .max = 1, .nullable = n.nullable, .can_fail = n.can_fail });
            var values = [_]NodeIndex{ try b.constantNode(.{ .kind = .bigint }, 1), try b.constantNode(.{ .kind = .bigint }, 0), try b.nullNode(.{ .kind = .bigint }) };
            const number = if (n.nullable) try b.case(&.{ condition_, try b.negate(condition_) }, &values) else try b.case(&.{condition_}, values[0..2]);
            return b.castTo(number, to, strict);
        }
        if (to.kind == .boolean and isNumeric(n.type)) return b.compare(.ne, arg, try b.constantNode(.{ .kind = .bigint }, 0));
        return b.fail("a cast from {s} to {s} is not supported yet", .{ n.type.word(), to.word() });
    }

    /// Whether some values of a type are those of another. Which, the cast itself finds out.
    fn castable(from: Type, to: Type) bool {
        if (from.isText() or to.isText() or from.same(to) or from.isUnknown()) return true;
        if (kinds.known(from, to)) return kinds.castable(from, to);
        if (boxed.isNumeric(from) or from.kind == .boolean) return boxed.isNumeric(to) or to.kind == .boolean;
        if (from.kind == .timestamp or from.kind == .date) return to.kind == .timestamp or to.kind == .date or (to.kind == .time and from.kind == .timestamp);
        const a = from.parts orelse return false;
        const z = to.parts orelse return false;
        if (from.kind != .varchar or to.kind != .varchar or from.form != to.form or from.form == .member or a.types.len != z.types.len) return false;
        for (a.types, z.types) |x, y| if (!castable(x, y)) return false;
        return true;
    }

    /// Gives all values one type, if one of them has a form that the kernels do not know.
    fn settleAll(b: *Block, values: []NodeIndex) Error!void {
        var t: ?Type = null;
        const special = for (values) |v| {
            const n = b.at(v);
            if (n.op != .null and (n.type.isBoxed() or isFloat(n.type) or n.type.kind == .time or n.type.isZoned())) break true;
        } else false;
        if (!special) return;
        for (values) |v| if (b.at(v).op != .null and b.textOf(v) == null) {
            const own = b.at(v).type;
            t = if (t) |x| try boxed.common(b.e.arena, x, own) orelse return b.fail("a CASE cannot give {s} and {s}", .{ x.word(), own.word() }) else own;
        };
        for (values) |*v| if (b.at(v.*).op != .null) {
            v.* = try b.castTo(v.*, t.?, true);
        };
    }

    /// `values` has one more than `conditions`, for when none of them is true.
    fn case(b: *Block, conditions: []const NodeIndex, values: []NodeIndex) Error!NodeIndex {
        const arena = b.e.arena;

        try b.settleAll(values);
        // Constant strings next to dates or timestamps are such values too.
        const moment: ?table.Kind = for ([_]table.Kind{ .timestamp, .date }) |kind| {
            const found = for (values) |v| {
                if (b.at(v).type.kind == kind and b.at(v).op != .null) break true;
            } else false;
            if (found) break kind;
        } else null;
        if (moment) |kind| for (values) |*v| if (b.at(v.*).op != .null) if (b.textOf(v.*)) |text| {
            v.* = try b.castTo(try b.textNode(text), .{ .kind = kind }, true);
        };

        // All values get the same type.
        var common: ?Type = null;
        for (values) |v| {
            const n = b.at(v);
            if (n.op == .null) continue;
            const t = common orelse {
                common = n.type;
                continue;
            };
            if (t.same(n.type)) {
                continue;
            } else if (isNumber(t) and isNumber(n.type)) {
                if (n.type.scale > t.scale) common = n.type;
            } else if ((t.kind == .double and isNumber(n.type)) or (n.type.kind == .double and isNumber(t))) {
                common = .{ .kind = .double };
            } else if ((t.kind == .date and n.type.kind == .timestamp) or (t.kind == .timestamp and n.type.kind == .date)) {
                common = .{ .kind = .timestamp };
            } else if (t.kind != n.type.kind)
                return b.fail("a CASE cannot give {s} and {s}", .{ t.word(), n.type.word() });
        }
        const t = common orelse return b.nullNode(.{ .kind = .bigint });
        var strings: ?*const Strings = null;
        if (t.kind == .varchar) {
            var all: table.Dictionary = .empty;
            const merged = try arena.create(Strings);
            for (values) |*v| {
                const n = b.at(v.*);
                if (n.op == .null) continue;
                const codes = try arena.alloc(i32, n.strings.?.items.len);
                for (codes, n.strings.?.items) |*code, item| {
                    const entry = try all.getOrPut(arena, item);
                    code.* = @intCast(entry.index);
                }
                v.* = try b.add(.{ .type = n.type, .op = .{ .map = .{ .arg = v.*, .codes = codes } }, .min = 0, .max = @intCast(all.count() -| 1), .nullable = n.nullable, .strings = merged });
            }
            merged.* = .{ .items = all.keys() };
            strings = merged;
        }
        var node: Node = .{ .type = t, .op = undefined, .min = std.math.maxInt(i64), .max = std.math.minInt(i64), .strings = strings };
        for (values) |*v| {
            if (b.at(v.*).op == .null) {
                v.* = try b.nullNode(t);
            } else if (t.kind == .double) {
                if (!isFloat(t)) v.* = try b.toDouble(v.*);
            } else if (t.kind == .timestamp) {
                if (b.at(v.*).type.kind == .date) v.* = try b.time(v.*, .to_timestamp);
            } else if (isNumber(t)) v.* = try b.rescale(v.*, t.scale);
            const n = b.at(v.*);
            node.nullable = node.nullable or n.nullable;
            node.can_fail = node.can_fail or n.can_fail;
            node.min = @min(node.min, n.min);
            node.max = @max(node.max, n.max);
        }
        const list = try arena.alloc(vector.Branch, conditions.len);
        for (list, conditions, values[0..conditions.len]) |*to, c, v| {
            to.* = .{ .condition = c, .value = v };
            node.can_fail = node.can_fail or b.at(c).can_fail;
        }
        node.op = .{ .case = .{ .branches = list, .otherwise = values[conditions.len] } };
        return b.add(node);
    }

    fn bindList(b: *Block, value_expr: *const Expr, items: []const *const Expr) Error!NodeIndex {
        const v = try b.value(value_expr);
        if (b.at(v).type.isText() and b.constantOf(v) == null and b.at(v).op != .null) texts: {
            const texts = try b.e.arena.alloc([]const u8, items.len);
            for (texts, items) |*t, item| t.* = if (item.* == .string) item.string else break :texts;
            return b.lookup(v, .{ .any = texts });
        }
        var result = try b.boolean(false);
        for (items) |item| result = try b.either(result, try b.compare(.eq, v, try b.value(item)));
        return result;
    }

    fn call(b: *Block, name: []const u8, args: []const *const Expr) Error!NodeIndex {
        const is = std.ascii.eqlIgnoreCase;
        if (args.len == 0) if (try b.nowNamed(name)) |node| return node;
        if (name.ptr == sql.collate.ptr) return b.value(args[0]);
        if (args.len == 1 and is(name, "try")) return b.tryValue(args[0]);
        if (name.ptr == sql.row_in.ptr) {
            const from = args[0].exists.from[0].query;
            return b.value(try b.e.node_(.{ .call = .{ .name = sql.row_in_any, .args = try b.e.arena.dupe(*const Expr, &.{ try b.e.node_(.{ .scalar = from.select }), args[1] }) } }));
        }
        if (name.ptr == sql.row_in_any.ptr) return b.inByRow(args[0].scalar, args[1].call.args);
        if (sql.isUnnest(&.{ .call = .{ .name = name, .args = args } })) return b.e.diag.failAt(name, "unnest is only supported in the SELECT list and in FROM", .{});
        if (try b.kindly(name, args)) |node| return node;
        if (args.len == 1 and (is(name, "timezone_hour") or is(name, "timezone_minute"))) return b.offsetPart(name, try b.value(args[0]));
        if (try b.documented(name, args)) |node| return node;
        if (try b.nested(name, args)) |node| return node;
        if (is(name, "json") or is(name, "json_extract") or is(name, "json_extract_path")) return b.withType(try b.function(name, args), .{ .kind = .varchar, .form = .json });
        if (args.len == 0 and is(name, "random")) return b.randomNumbers();
        if (args.len == 1 and is(name, "repeatable")) return b.repeatableNumbers(try b.value(args[0]));
        if (args.len == 0 and (is(name, "uuid") or is(name, "gen_random_uuid"))) return b.runFunction(&functions.random_uuid, &.{ try b.randomNumbers(), try b.randomNumbers() });
        if (args.len == 1 and is(name, "age")) return b.runFunction(&functions.list[functions.find(name, 2, 0).?], &.{ try b.time((try b.nowNamed("current_date")).?, .to_timestamp), try b.time(try b.value(args[0]), .to_timestamp) });
        if (name.ptr == sql.default_value.ptr) return b.fail("DEFAULT is only a value of its own, in the VALUES of INSERT", .{});
        if (args.len == 1 and (is(name, "nextval") or is(name, "currval"))) {
            const of = b.textOf(try b.value(args[0])) orelse return b.fail("{s} needs the name of a sequence", .{name});
            if (is(name, "currval")) {
                const d = if (b.e.definitions) |d| d.find(.sequence, of) else null;
                const last = (d orelse return b.fail("there is no sequence {s}", .{of})).last;
                return b.constantNode(.{ .kind = .bigint }, last orelse return b.fail("the sequence {s} has not given a value yet", .{of}));
            }
            const settled = try b.fixRows();
            const values = try b.e.arena.alloc(i64, settled.rows);
            try b.e.advance(of, values);
            const min, const max = if (values.len > 0) std.mem.minMax(i64, values) else .{ 0, 0 };
            return b.attachColumn(.{ .name = "", .type = .{ .kind = .bigint }, .values = .{ .w64 = values }, .min = min, .max = max });
        }
        if (args.len == 2) {
            const operators = .{ .{ "add", .add }, .{ "subtract", .sub }, .{ "multiply", .mul }, .{ "divide", .int_div }, .{ "date_add", .add } };
            inline for (operators) |o| if (is(name, o[0])) return b.bindBinary(o[1], args[0], args[1]);
        }
        if (is(name, "concat_ws") and args.len > 1) {
            const nodes = try b.e.arena.alloc(NodeIndex, args.len);
            for (nodes, args) |*node, arg| node.* = try b.castTo(try b.value(arg), .{ .kind = .varchar }, true);
            return b.runFunction(&functions.concat_ws, nodes);
        }
        if (try b.fact(name, args)) |node| return node;
        if (args.len == 1 and is(name, "to_timestamp")) return b.withType(try b.function(name, args), b.e.zone().typeOf());
        if (args.len == 2 and (is(name, "strptime") or is(name, "try_strptime"))) {
            const patterns = try b.textsOf(try b.value(args[1])) orelse {
                const how = b.textOf(try b.value(args[1])) orelse return b.function(name, args);
                if (std.ascii.indexOfIgnoreCase(how, "%z") == null) return b.function(name, args);
                const text = try b.textual(try b.value(args[0]));
                const known = try b.readZones(text);
                const f = if (is(name, "strptime")) &functions.strptime_zoned else &functions.try_strptime_zoned;
                return b.withType(try b.runFunction(f, &.{ text, try b.value(args[1]), known }), b.e.zone().typeOf());
            };
            if (patterns.len == 0) return b.fail("{s} needs a format", .{name});
            const tries = try b.e.arena.alloc(*const Expr, patterns.len);
            for (tries, patterns, 1..) |*to, how, i| to.* = try b.e.node_(.{ .call = .{
                .name = if (i == patterns.len) name else "try_strptime",
                .args = try b.e.arena.dupe(*const Expr, &.{ args[0], try b.e.node_(.{ .string = how }) }),
            } });
            return b.call("coalesce", tries);
        }
        if (args.len == 2 and is(name, "timezone")) return b.atZone(try b.value(args[0]), try b.value(args[1]));
        if (args.len == 1 and is(name, "current_setting")) {
            const of = b.textOf(try b.value(args[0])) orelse return b.fail("current_setting needs a constant name", .{});
            if (is(of, "timezone")) return b.textNode(b.e.zone().name);
            if (is(of, "threads")) return b.constantNode(.{ .kind = .bigint }, @intCast(b.e.pool.wanted));
            return b.fail("the setting {s} is not supported", .{of});
        }
        if ((args.len == 2 or args.len == 3) and is(name, "time_bucket")) {
            const by = try b.lengthOfTime(args[0]) orelse return b.fail("time_bucket needs an interval first", .{});
            var t = try b.value(args[1]);
            const zoned = b.at(t).type.isZoned();
            const plain: Type = .{ .kind = .timestamp };
            var values: std.ArrayList(NodeIndex) = .empty;
            try values.appendSlice(b.e.arena, &.{ by.months, by.micros });
            const third = if (args.len == 3) try b.value(args[2]) else 0;
            const of = b.at(third).type;
            const by_zone = args.len == 3 and zoned and of.isText();
            // Buckets start at midnight in UTC, as in DuckDB, if no zone is given.
            if (by_zone) t = try b.atZone(third, t) else if (zoned) t = try b.withType(t, plain);
            const is_date = b.at(t).type.kind == .date;
            var at_ = try b.time(t, .to_timestamp);
            const moves = args.len == 3 and of.is(.interval);
            const f = &functions.list[functions.find("shift_time", 3, 0).?];
            if (moves) {
                const length = try b.lengthOfTime(args[2]) orelse return b.fail("time_bucket needs an interval of a known kind", .{});
                const zero = try b.constantNode(.{ .kind = .bigint }, 0);
                at_ = try b.runFunction(f, &.{ at_, try b.arith(.sub, zero, length.months), try b.arith(.sub, zero, length.micros) });
            }
            try values.append(b.e.arena, at_);
            const origin = args.len == 3 and !moves and !by_zone;
            if (origin) try values.append(b.e.arena, try b.time(if (of.isZoned()) try b.withType(third, plain) else third, .to_timestamp));
            var result = try b.runFunction(&functions.list[if (origin) functions.find("bucket_from", 4, 0).? else functions.find("bucket_of", 3, 0).?], values.items);
            if (moves) {
                const length = (try b.lengthOfTime(args[2])).?;
                result = try b.runFunction(f, &.{ result, length.months, length.micros });
            }
            if (by_zone) return b.atZone(third, result);
            if (zoned) return b.withType(result, b.e.zone().typeOf());
            return if (is_date) b.time(result, .to_date) else result;
        }
        if (args.len == 1) if (try b.timePart(name, args[0])) |node| return node;
        if (args.len == 2 and (is(name, "date_part") or is(name, "datepart"))) {
            if (try b.textsOf(try b.value(args[0]))) |parts| {
                // Several of them are a struct.
                const all = try b.e.arena.alloc(*const Expr, parts.len * 2);
                for (parts, 0..) |part, i| {
                    all[i * 2] = try b.e.node_(.{ .string = part });
                    all[i * 2 + 1] = try b.e.node_(.{ .call = .{ .name = "date_part", .args = try b.e.arena.dupe(*const Expr, &.{ all[i * 2], args[1] }) } });
                }
                return (try b.nested("struct_pack", all)).?;
            }
            const text = b.textOf(try b.value(args[0])) orelse return b.fail("the part of a date must be a constant string", .{});
            const part = if (table.TimeUnit.named(text)) |unit| @tagName(unit) else text;
            if (try b.timePart(part, args[1])) |node| return node;
            for ([_][]const u8{ "isoyear", "yearweek", "era", "julian", "epoch" }) |known| if (is(part, known)) return b.function(known, args[1..]);
            if (is(part, "timezone") or is(part, "timezone_hour") or is(part, "timezone_minute")) return b.offsetPart(part, try b.value(args[1]));
            return b.fail("the part '{s}' of a date is not supported", .{part});
        }
        if (args.len == 2 and (is(name, "date_trunc") or is(name, "datetrunc")))
            return if (is(b.textOf(try b.value(args[0])) orelse "", "isoyear")) b.function("start_of_isoyear", args[1..]) else b.time(try b.value(args[1]), .{ .truncate = try b.unitNamed(args[0]) });
        if (args.len == 3 and (is(name, "date_diff") or is(name, "datediff"))) {
            const unit = try b.unitNamed(args[0]);
            if (unit == .week) return b.function("week_diff", args[1..]);
            var ends = [2]NodeIndex{ try b.value(args[2]), try b.value(args[1]) };
            if (b.at(ends[0]).type.isZoned() or b.at(ends[1]).type.isZoned()) for (&ends) |*end| {
                end.* = try b.castTo(end.*, .{ .kind = .timestamp, .form = .zoned }, true);
            };
            return b.arith(.sub, try b.time(ends[0], .{ .count = unit }), try b.time(ends[1], .{ .count = unit }));
        }
        if (args.len == 2 and is(name, "strftime")) {
            const pattern = b.textOf(try b.value(args[1])) orelse
                return if (b.at(try b.value(args[0])).type.isZoned()) b.runFunction(&functions.strftime_zoned, &.{ try b.value(args[0]), try b.textual(try b.value(args[1])) }) else b.function(name, args);
            const arg = try b.value(args[0]);
            const with_time = for (pattern, 0..) |c, i| {
                if (i > 0 and pattern[i - 1] == '%' and std.mem.indexOfScalar(u8, "HMSfIpgn-cX", c) != null) break true;
            } else false;
            if (b.at(arg).type.isZoned()) return b.runFunction(&functions.strftime_zoned, &.{ arg, try b.textual(try b.value(args[1])) });
            // A day has one text, unless it says more than the day.
            if (with_time or b.at(arg).type.kind == .varchar or b.at(arg).type.isZoned()) return b.function(name, args);
            return b.formatTime(arg, pattern);
        }
        // Those below look for constants. Others are computed for each row.
        for ([_][]const u8{ "substring", "substr", "left", "right", "replace", "contains", "starts_with", "prefix", "ends_with", "suffix", "strpos", "instr", "position" }) |other|
            if (args.len > 1 and is(name, other)) for (args[1..]) |arg| {
                const n = b.at(try b.value(arg));
                if (n.op != .constant and n.op != .null) return b.function(name, args);
            };
        if (is(name, "coalesce")) {
            if (args.len == 0) return b.fail("coalesce needs an argument", .{});
            const conditions = try b.e.arena.alloc(NodeIndex, args.len - 1);
            const values = try b.e.arena.alloc(NodeIndex, args.len);
            for (values, args) |*v, arg| v.* = try b.value(arg);
            for (conditions, values[0..conditions.len]) |*c, v| {
                const n = b.at(v);
                c.* = if (n.op == .null)
                    try b.boolean(false)
                else if (!n.nullable)
                    try b.boolean(true)
                else
                    try b.negate(try b.add(.{ .type = .{ .kind = .boolean }, .op = .{ .is_null = v }, .min = 0, .max = 1, .can_fail = n.can_fail }));
            }
            return b.case(conditions, values);
        }
        if (is(name, "substring") or is(name, "substr")) {
            if (args.len != 2 and args.len != 3) return b.fail("substring needs two or three arguments", .{});
            const arg = try b.value(args[0]);
            const start = b.constantOf(try b.value(args[1]));
            const length: ?i64 = if (args.len == 3) b.constantOf(try b.value(args[2])) else std.math.maxInt(i32);
            const n = b.at(arg);
            if (n.type.kind != .varchar or start == null or length == null) return b.fail("substring needs a string and constant positions", .{});
            return b.change(arg, .{ .substring = .{ .start = start.?, .length = length.? } });
        }
        if (is(name, "concat")) {
            const values = try b.e.arena.alloc(NodeIndex, args.len);
            for (values, args) |*v, arg| v.* = try b.value(arg);
            return b.joinTexts(values, true);
        }
        if (args.len == 2 and (is(name, "left") or is(name, "right"))) {
            const arg = try b.value(args[0]);
            const count = b.constantOf(try b.value(args[1])) orelse return b.fail("{s} needs a constant number", .{name});
            if (count == std.math.minInt(i64)) return b.fail("the number is too large", .{});
            return b.change(arg, if (is(name, "left")) .{ .left = count } else .{ .right = count });
        }
        if (args.len == 3 and is(name, "replace")) {
            const from = b.textOf(try b.value(args[1]));
            const to = b.textOf(try b.value(args[2]));
            if (from == null or to == null) return b.fail("replace needs constant strings to look for and to insert", .{});
            return b.change(try b.value(args[0]), .{ .replace = .{ .from = from.?, .to = to.? } });
        }
        inline for (.{ .{ "contains", .contains }, .{ "starts_with", .start }, .{ "prefix", .start }, .{ "ends_with", .end }, .{ "suffix", .end } }) |f|
            if (args.len == 2 and is(name, f[0])) {
                const arg = try b.value(args[0]);
                const text = b.textOf(try b.value(args[1])) orelse return b.fail("{s} needs a constant string to look for", .{name});
                if (b.at(arg).op == .null) return b.nullNode(.{ .kind = .boolean });
                if (b.at(arg).type.kind != .varchar) return b.fail("{s} needs a string", .{name});
                return b.lookup(arg, .{ .part = .{ .where = f[1], .text = text } });
            };
        if (args.len == 2 and (is(name, "strpos") or is(name, "instr") or is(name, "position"))) {
            const text = b.textOf(try b.value(args[1])) orelse return b.fail("{s} needs a constant string to look for", .{name});
            return b.measure(try b.value(args[0]), text);
        }
        if (args.len == 1) {
            if (try b.math(name, args[0])) |node| return node;
            const Change = union(enum) { text: TextChange, length, abs };
            const what: Change = if (is(name, "upper") or is(name, "ucase")) .{ .text = .upper } else if (is(name, "lower") or is(name, "lcase")) .{ .text = .lower } else if (is(name, "trim")) .{ .text = .trim } else if (is(name, "ltrim")) .{ .text = .ltrim } else if (is(name, "rtrim")) .{ .text = .rtrim } else if (is(name, "reverse")) .{ .text = .reverse } else if (is(name, "length") or is(name, "len") or is(name, "char_length") or is(name, "character_length")) .length else if (is(name, "abs")) .abs else return b.function(name, args);
            const arg = try b.value(args[0]);
            const n = b.at(arg);
            switch (what) {
                .text => |t| return b.change(arg, t),
                .length => return b.measure(arg, null),
                .abs => {
                    if (n.op == .null) return arg;
                    if (n.type.is(.wide)) return b.runTo(&functions.wide.abs, &.{arg}, n.type, true);
                    if (n.type.is(.big)) return b.castTo(try b.call("abs", &.{try b.e.node_(.{ .cast = .{ .value = args[0], .type = .{ .kind = .double } } })}), .{ .kind = .double }, true);
                    const zero = try b.constantNode(.{ .kind = .bigint }, 0);
                    var both_ = [2]NodeIndex{ try b.arith(.sub, zero, arg), arg };
                    return b.case(&.{try b.compare(.lt, arg, zero)}, &both_);
                },
            }
        }
        if (is(name, "round") and args.len == 2) {
            const digits = b.constantOf(try b.value(args[1])) orelse return b.fail("round needs a constant number of digits", .{});
            return b.rounded(try b.value(args[0]), .half_up, digits);
        }
        if (is(name, "pi") and args.len == 0) return b.constantNode(.{ .kind = .double }, @bitCast(@as(f64, std.math.pi)));
        if (args.len == 2 and (is(name, "power") or is(name, "pow"))) return b.bindBinary(.pow, args[0], args[1]);
        if (args.len == 2 and is(name, "mod")) return b.bindBinary(.mod, args[0], args[1]);
        if (args.len == 2 and is(name, "ifnull")) return b.call("coalesce", args);
        if (args.len > 0 and (is(name, "greatest") or is(name, "least"))) {
            var best = try b.value(args[0]);
            for (args[1..]) |arg| {
                const other = try b.value(arg);
                // NULL only counts if there is nothing else.
                var both_ = [3]NodeIndex{ best, other, best };
                best = try b.case(&.{ try b.isNull(other), try b.either(try b.isNull(best), try b.compare(if (is(name, "least")) .lt else .gt, other, best)) }, &both_);
            }
            return best;
        }
        if (is(name, "nullif") and args.len == 2) {
            const arg = try b.value(args[0]);
            var both_ = [2]NodeIndex{ try b.nullNode(b.at(arg).type), arg };
            return b.case(&.{try b.compare(.eq, arg, try b.value(args[1]))}, &both_);
        }
        if (is(name, "if") and args.len == 3) {
            var both_ = [2]NodeIndex{ try b.value(args[1]), try b.value(args[2]) };
            return b.case(&.{try b.condition(args[0])}, &both_);
        }
        return b.function(name, args);
    }

    // --- Lists, structs and maps

    /// The functions of `list.zig`. Null if the name or the values are not theirs.
    fn nested(b: *Block, name: []const u8, args: []const *const Expr) Error!?NodeIndex {
        const arena = b.e.arena;
        const is = std.ascii.eqlIgnoreCase;
        if (is(name, "list_aggregate") or is(name, "array_aggregate") or is(name, "list_aggr") or is(name, "array_aggr")) {
            if (args.len < 2) return b.e.diag.failAt(name, "{s} does not take {d} values", .{ name, args.len });
            const what = b.textOf(try b.value(args[1])) orelse return b.fail("{s} needs the name of an aggregate", .{name});
            const op = nesting.aggregateNamed(what) orelse {
                const rest = try std.mem.concat(arena, *const Expr, &.{ args[0..1], args[2..] });
                return try b.aggregateLists(name, what, rest) orelse b.fail("{s} with {s} is not supported yet", .{ name, what });
            };
            const nodes = try arena.alloc(NodeIndex, args.len - 1);
            nodes[0] = try b.value(args[0]);
            for (nodes[1..], args[2..]) |*node, arg| node.* = try b.value(arg);
            return try b.nestedOf(op, nodes);
        }
        for ([_]struct { []const u8, Lambda }{
            .{ "list_transform", .transform }, .{ "list_apply", .transform }, .{ "array_transform", .transform }, .{ "array_apply", .transform }, .{ "apply", .transform },
            .{ "list_filter", .filter },       .{ "array_filter", .filter },  .{ "filter", .filter },             .{ "list_reduce", .reduce },    .{ "array_reduce", .reduce },
            .{ "reduce", .reduce },
        }) |x| if (is(name, x[0])) return try b.withLambda(name, x[1], args);
        if (try b.changedStruct(name, args)) |node| return node;
        const op = nesting.find(name) orelse
            return if (std.ascii.startsWithIgnoreCase(name, "list_")) b.aggregateLists(name, name["list_".len..], args) else null;
        if (op == .pack) {
            const named = !is(name, "row");
            const n = if (named) args.len / 2 else args.len;
            const nodes = try arena.alloc(NodeIndex, n);
            const types = try arena.alloc(Type, n);
            const fields = try arena.alloc([]const u8, if (named) n else 0);
            for (fields, 0..) |*field, i| {
                field.* = args[i * 2].string;
                for (fields[0..i]) |other| if (is(other, field.*)) return b.fail("the field {s} is there twice", .{other});
            }
            for (nodes, types, 0..) |*node, *t, i| {
                node.* = try b.value(args[if (named) i * 2 + 1 else i]);
                t.* = b.typeOrUnknown(node.*);
            }
            if (n == 0) return b.fail("a STRUCT needs a field", .{});
            return try b.runTo(nesting.functionOf(.pack), nodes, try nesting.recordOf(arena, fields, types), true);
        }
        const nodes = try arena.alloc(NodeIndex, args.len);
        if (is(name, "array_push_front") and args.len == 2) return b.nested("list_prepend", &.{ args[1], args[0] });
        if (nesting.isShared(op, name)) {
            if (args.len == 0) return null;
            const first = try b.value(args[0]);
            const t = b.at(first).type;
            if (b.at(first).op != .null and !t.is(.list) and !t.is(.map) and !t.is(.record)) {
                if (op == .extract and args.len == 2) return try b.function("substring", &.{ args[0], args[1], try b.e.node_(.{ .number = .{ .value = 1, .scale = 0 } }) });
                if (op == .slice and args.len == 3) {
                    const given = b.constantOf(try b.value(args[1])) orelse 0;
                    const from = if (given == nesting.no_start) 1 else given;
                    const end = b.constantOf(try b.value(args[2])) orelse 0;
                    if (!t.isText() or from < 1 or end < 0) return b.fail("a part of {s} needs two constant positions from its start", .{t.word()});
                    return try b.function("substring", &.{ args[0], try b.e.node_(.{ .number = .{ .value = from, .scale = 0 } }), try b.e.node_(.{ .number = .{ .value = @max(end -| from +| 1, 0), .scale = 0 } }) });
                }
                if (op == .times) return null;
                if (op != .concat) return if (op == .length and is(name, "len")) try b.call("length", args) else if (op == .length or op == .contains) null else b.fail("{s} of {s} is not supported", .{ name, t.word() });
                const any = for (args[1..]) |arg| {
                    if (b.at(try b.value(arg)).type.is(.list)) break true;
                } else false;
                if (!any) return null;
            }
            if (b.at(first).op == .null and (op == .length or op == .concat or op == .contains or op == .times)) return null;
        }
        for (nodes, args) |*node, arg| node.* = try b.value(arg);
        if (op == .make and nodes.len > most_arguments) {
            // Several lists, joined to one.
            try b.oneType(nodes);
            var all: ?NodeIndex = null;
            var from: usize = 0;
            while (from < nodes.len) : (from += most_arguments) {
                const some = try b.nestedOf(.make, nodes[from..@min(from + most_arguments, nodes.len)]);
                all = if (all) |x| try b.nestedOf(.concat, &.{ x, some }) else some;
            }
            return all;
        }
        const made = try b.nestedOf(op, nodes);
        if (op != .make or !is(name, "array_value") or nodes.len == 0) return made;
        return try b.withType(made, try arrayOf(arena, nesting.elementOf(b.at(made).type), @intCast(nodes.len)));
    }

    fn arrayOf(arena: Allocator, element: Type, size: u32) Error!Type {
        const t = try nesting.listOf(arena, element);
        @constCast(t.parts.?).size = size;
        return t;
    }

    /// struct_insert and struct_update, whose names and values come after the struct, struct_concat,
    /// and struct_keys. All are other ways to write a struct.
    fn changedStruct(b: *Block, name: []const u8, args: []const *const Expr) Error!?NodeIndex {
        const e = b.e;
        const arena = e.arena;
        const is = std.ascii.eqlIgnoreCase;
        const joins = is(name, "struct_concat");
        const inserts = is(name, "struct_insert");
        const keys = is(name, "struct_keys");
        if (!joins and !inserts and !keys and !is(name, "struct_update")) return null;
        if (args.len == 0 or (keys and args.len != 1)) return b.fail("{s} does not take {d} values", .{ name, args.len });
        var names: std.ArrayList([]const u8) = .empty;
        var values: std.ArrayList(*const Expr) = .empty;
        var unnamed: ?bool = null;
        for (if (joins) args else args[0..1]) |arg| {
            const node = try b.value(arg);
            const t = b.typeOrUnknown(node);
            if (!t.is(.record)) return b.fail("{s} needs a struct", .{name});
            const parts = t.parts.?;
            if (keys) {
                if (parts.names.len == 0) return b.fail("{s} needs a struct with names", .{name});
                const list = try arena.alloc(NodeIndex, parts.names.len);
                for (list, parts.names) |*to, n| to.* = try b.textNode(n);
                const all = try b.nestedOf(.make, list);
                const missing = try b.isNull(node);
                if (b.constantOf(missing) == 0) return all;
                var both_ = [2]NodeIndex{ try b.nullNode(b.at(all).type), all };
                return try b.case(&.{missing}, &both_);
            }
            if (unnamed) |u| if (u != (parts.names.len == 0)) return b.fail("{s} needs names for all fields, or for none", .{name});
            unnamed = parts.names.len == 0;
            for (parts.types, 0..) |_, i| {
                const key = if (parts.names.len > 0) try e.node_(.{ .string = parts.names[i] }) else try e.node_(.{ .number = .{ .value = @intCast(i + 1), .scale = 0 } });
                try names.append(arena, if (parts.names.len > 0) parts.names[i] else "");
                try values.append(arena, try e.node_(.{ .call = .{ .name = "struct_extract", .args = try arena.dupe(*const Expr, &.{ arg, key }) } }));
            }
        }
        if (!joins) {
            if (unnamed.?) return b.fail("{s} needs a struct with names", .{name});
            var i: usize = 1;
            while (i + 1 < args.len) : (i += 2) {
                const field = args[i].string;
                const old: ?usize = for (names.items, 0..) |n, k| {
                    if (is(n, field)) break k;
                } else null;
                if (old) |k| {
                    if (inserts) return b.fail("the field {s} is there twice", .{field});
                    values.items[k] = args[i + 1];
                    continue;
                }
                try names.append(arena, field);
                try values.append(arena, args[i + 1]);
            }
        }
        if (unnamed.?) return try b.nested("row", values.items);
        const all = try arena.alloc(*const Expr, 2 * names.items.len);
        for (names.items, values.items, 0..) |n, v, i| {
            all[2 * i] = try e.node_(.{ .string = n });
            all[2 * i + 1] = v;
        }
        return try b.nested("struct_pack", all);
    }

    /// Any aggregate over the elements of each list.
    fn aggregateLists(b: *Block, name: []const u8, what: []const u8, args: []const *const Expr) Error!?NodeIndex {
        const e = b.e;
        const arena = e.arena;
        const is = std.ascii.eqlIgnoreCase;
        var short = what;
        for ([_][2][]const u8{ .{ "bool_and", "min" }, .{ "bool_or", "max" }, .{ "stddev", "stddev_samp" }, .{ "variance", "var_samp" }, .{ "mean", "avg" }, .{ "approx_count_distinct", "count" } }) |x| if (is(what, x[0])) {
            short = x[1];
        };
        const which = aggregation.find(short) orelse return null;
        const f = &aggregation.list[which];
        if (args.len < 1 or f.args != 1) return b.fail("{s} does not take {d} values", .{ name, args.len });
        const given = try b.value(args[0]);
        const t = b.typeOrUnknown(given);
        if (t.isUnknown()) return try b.nullNode(.{ .kind = .bigint });
        if (!t.is(.list)) return b.fail("{s} of {s} is not supported", .{ name, t.word() });
        const settled = try b.evaluate(&.{given});
        var cells: std.ArrayList(boxed.Cell) = .empty;
        const ends = try arena.alloc([2]usize, settled.rows);
        for (ends, 0..) |*to, row| {
            const cell = boxedCell(&settled.columns[0], row);
            to[0] = cells.items.len;
            if (cell != .null) try cells.appendSlice(arena, try boxed.elementsOf(arena, t, cell.bytes));
            to[1] = cells.items.len;
        }
        const elements = try arena.create(Table);
        elements.* = .{ .name = "", .columns = try arena.alloc(table.Column, 1), .rows = cells.items.len };
        elements.columns[0] = try columnOf(arena, nesting.elementOf(t), cells.items);
        elements.columns[0].name = "x";
        const inner = try e.blockOf(elements);
        const x = try e.node_(.{ .column = .{ .name = "x" } });
        const o = try inner.otherAggregate(&.{ .function = which, .args = &.{x}, .constant = if (args.len > 1) args[1] else null, .distinct = is(what, "approx_count_distinct") });
        const values = try inner.evaluate(o.args);
        var in = try inputOf(arena, o, values, 0);
        const ids = try b.positions(cells.items.len);
        var c: functions.Context = .{ .arena = arena, .keep = arena };
        const results = try arena.alloc(boxed.Cell, ends.len);
        for (results, ends, 0..) |*to, range, row| {
            to.* = .null;
            if (boxedCell(&settled.columns[0], row) == .null) continue;
            in.ids = ids[range[0]..range[1]];
            const v = f.run(&c, &in) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Refused => return b.fail("{s}: {s}", .{ name, c.problem }),
            };
            to.* = switch (v) {
                .null => .null,
                .int => |i| if (o.info.strings) |s| .{ .bytes = s.items[@intCast(i)] } else .{ .int = i },
                .double => |d| .{ .int = @bitCast(d + 0.0) },
                .text => |text| .{ .bytes = text },
            };
        }
        return try b.attachColumn(try columnOf(arena, o.info.type, results));
    }

    const Lambda = enum { transform, filter, reduce };

    /// A function that calls a lambda for the elements of a list. The elements of all lists become
    /// the rows of one table, over which the lambda runs like any other expression.
    fn withLambda(b: *Block, name: []const u8, what: Lambda, args: []const *const Expr) Error!NodeIndex {
        const e = b.e;
        const arena = e.arena;
        const most: usize = if (what == .reduce) 3 else 2;
        if (args.len < 2 or args.len > most) return e.diag.failAt(name, "{s} does not take {d} values", .{ name, args.len });
        const call_ = args[1];
        if (call_.* != .call or call_.call.name.ptr != sql.lambda.ptr) return e.diag.failAt(name, "{s} needs a lambda, such as lambda x: x + 1", .{name});
        const body = call_.call.args[0];
        const own = call_.call.args[1..];
        const least: usize = if (what == .reduce) 2 else 1;
        if (own.len < least or own.len > least + 1) return e.diag.failAt(name, "the lambda of {s} takes {d} or {d} parameters", .{ name, least, least + 1 });
        const names = try arena.alloc([]const u8, own.len);
        for (names, own) |*to, x| to.* = x.column.name;

        const given = try b.value(args[0]);
        var t = b.typeOrUnknown(given);
        if (!t.isUnknown() and !t.is(.list)) return b.fail("{s} of {s} is not supported", .{ name, t.word() });
        // What is made of an array is a list.
        if (t.is(.list)) t = try nesting.listOf(arena, nesting.elementOf(t));
        const initial = if (args.len > 2) try b.value(args[2]) else null;
        const settled = try b.evaluate(if (initial) |x| &.{ given, x } else &.{given});
        const column = &settled.columns[0];
        const lists = try arena.alloc([]const boxed.Cell, settled.rows);
        const missing = try arena.alloc(bool, settled.rows);
        for (lists, missing, 0..) |*to, *none, row| {
            const cell = if (t.isUnknown()) boxed.Cell.null else boxedCell(column, row);
            none.* = cell == .null;
            to.* = if (cell == .null) &.{} else try boxed.elementsOf(arena, t, cell.bytes);
        }
        const element = nesting.elementOf(t);
        if (what == .reduce) return b.reduceLists(name, body, names, element, lists, missing, if (initial != null) &settled.columns[1] else null);

        var ids: std.ArrayList(u32) = .empty;
        var cells: std.ArrayList(boxed.Cell) = .empty;
        var places: std.ArrayList(boxed.Cell) = .empty;
        for (lists, 0..) |list, row| {
            try ids.appendNTimes(arena, @intCast(row), list.len);
            try cells.appendSlice(arena, list);
            if (own.len > 1) for (0..list.len) |i| try places.append(arena, .{ .int = @intCast(i + 1) });
        }
        if (cells.items.len >= vector.absent) return error.OutOfMemory;
        const found = try b.runLambda(body, names, &.{ element, .{ .kind = .bigint } }, &.{ cells.items, places.items }, ids.items, if (what == .filter) .{ .kind = .boolean } else null);
        const to = if (what == .filter) t else try nesting.listOf(arena, if (Engine.allNull(found.*, cells.items.len) and cells.items.len > 0) .{ .kind = .bigint, .bits = 0 } else found.type);
        if (to.isUnknown()) return b.nullNode(.{ .kind = .bigint });
        const results = try arena.alloc(boxed.Cell, lists.len);
        var at_: usize = 0;
        for (results, lists, missing) |*result, list, none| {
            defer at_ += list.len;
            if (none) {
                result.* = .null;
                continue;
            }
            var out: std.ArrayList(boxed.Cell) = .empty;
            for (list, at_..) |cell, i| {
                const new = boxedCell(found, i);
                if (what == .transform) try out.append(arena, new) else if (new == .int and new.int != 0) try out.append(arena, cell);
            }
            result.* = .{ .bytes = try nesting.encode(arena, nesting.elementOf(to), out.items) };
        }
        return b.attachColumn(try columnOf(arena, to, results));
    }

    /// What a lambda gives for each row of its parameters. `ids` are the rows of this block that
    /// they belong to, from which it can read columns.
    fn runLambda(b: *Block, body: *const Expr, names: []const []const u8, types: []const Type, cells: []const []const boxed.Cell, ids: []const u32, to: ?Type) Error!*const table.Column {
        const arena = b.e.arena;
        const t = try arena.create(Table);
        t.* = .{ .name = "", .columns = try arena.alloc(table.Column, names.len), .rows = ids.len };
        for (t.columns, names, types[0..names.len], cells[0..names.len]) |*c, name, type_, own| {
            c.* = try columnOf(arena, type_, own);
            c.name = name;
        }
        const inner = try b.e.blockOf(t);
        inner.relations.items[0].name = sql.lambda;
        const o = try arena.create(Outer);
        o.* = .{ .block = b, .arena = arena, .rows = .{ .all = ids } };
        inner.outer = o;
        inner.names = b.names;
        var node = try inner.value(body);
        if (to) |x| node = try inner.castTo(node, x, true);
        return &(try inner.evaluate(&.{node})).columns[0];
    }

    /// list_reduce: one step for all lists that are long enough.
    fn reduceLists(b: *Block, name: []const u8, body: *const Expr, names: []const []const u8, given: Type, given_lists: []const []const boxed.Cell, missing: []const bool, initial: ?*const table.Column) Error!NodeIndex {
        const arena = b.e.arena;
        var t = if (given.isUnknown()) Type{ .kind = .bigint } else given;
        if (initial) |c| if (!Engine.allNull(c.*, given_lists.len)) {
            t = try boxed.common(arena, t, c.type) orelse return b.fail("{s}: {s} and {s} have no type that both fit in", .{ name, t.word(), c.type.word() });
        };
        var lists = given_lists;
        if (!t.same(given)) {
            const other = try arena.alloc([]const boxed.Cell, lists.len);
            for (other, given_lists) |*to, list| {
                const own = try arena.alloc(boxed.Cell, list.len);
                for (own, list) |*x, cell| x.* = if (cell == .null) .null else try boxed.cast(arena, given, t, cell) orelse .null;
                to.* = own;
            }
            lists = other;
        }
        // What the lambda gives for two elements is what it always gives.
        const whole: Type = .{ .kind = .bigint };
        const first = (try b.runLambda(body, names, &.{ t, t, whole }, &.{ &.{}, &.{}, &.{} }, &.{}, null)).type;
        const to = if (first.isUnknown()) t else first;
        const states = try arena.alloc(boxed.Cell, lists.len);
        var longest: usize = 0;
        const taken: usize = @intFromBool(initial == null);
        for (states, lists, missing, 0..) |*state, list, none, row| {
            state.* = .null;
            if (none) continue;
            longest = @max(longest, list.len);
            const cell, const from = if (initial) |c| .{ boxedCell(c, row), c.type } else cell: {
                if (list.len == 0) return b.fail("{s} of an empty list needs a first value", .{name});
                break :cell .{ list[0], t };
            };
            if (cell != .null) state.* = try boxed.cast(arena, from, to, cell) orelse .null;
        }
        var step = taken;
        while (step < longest) : (step += 1) {
            var ids: std.ArrayList(u32) = .empty;
            var parts: [3]std.ArrayList(boxed.Cell) = @splat(.empty);
            for (lists, states, 0..) |list, state, row| if (step < list.len) {
                try ids.append(arena, @intCast(row));
                try parts[0].append(arena, state);
                try parts[1].append(arena, list[step]);
                try parts[2].append(arena, .{ .int = @intCast(step + 1) });
            };
            const found = try b.runLambda(body, names, &.{ to, t, whole }, &.{ parts[0].items, parts[1].items, parts[2].items }, ids.items, to);
            for (ids.items, 0..) |row, i| states[row] = boxedCell(found, i);
        }
        return b.attachColumn(try columnOf(arena, to, states));
    }

    fn typeOrUnknown(b: *Block, node: NodeIndex) Type {
        const n = b.at(node);
        return if (n.op == .null) .{ .kind = .bigint, .bits = 0 } else n.type;
    }

    /// Casts values to the type that all of them can have.
    fn oneType(b: *Block, nodes: []NodeIndex) Error!void {
        var t = b.typeOrUnknown(nodes[0]);
        for (nodes[1..]) |node| t = try b.jointType(t, null, node);
        for (nodes) |*node| if (b.at(node.*).op != .null) {
            node.* = try b.castTo(node.*, t, true);
        };
    }

    /// `t` and the type of a value. A constant text becomes what the others are.
    fn jointType(b: *Block, t: Type, first: ?NodeIndex, node: NodeIndex) Error!Type {
        const other = b.typeOrUnknown(node);
        if (!t.isUnknown() and b.textOf(node) != null and other.isText()) return t;
        if (first) |f| if (b.textOf(f) != null and !other.isUnknown()) return other;
        return try boxed.common(b.e.arena, t, other) orelse b.fail("{s} and {s} have no type that both fit in", .{ t.word(), other.word() });
    }

    fn nestedOf(b: *Block, op: nesting.Op, given: []const NodeIndex) Error!NodeIndex {
        const arena = b.e.arena;
        const f = nesting.functionOf(op);
        const whole: Type = .{ .kind = .bigint };
        const text: Type = .{ .kind = .varchar };
        const least: usize, const most: usize = switch (op) {
            .make => .{ 0, most_arguments },
            .resize => .{ 2, 3 },
            .grade_up => .{ 1, 3 },
            .concat, .zip, .merge => .{ 1, most_arguments },
            .pack => unreachable,
            .map, .extract, .field, .contains, .has_any, .has_all, .position, .append, .prepend, .split, .has_key, .where, .select, .intersect, .times, .distance, .cosine_similarity, .cosine_distance, .dot, .negative_dot, .cross, .lookup => .{ 2, 2 },
            .slice => .{ 3, 4 },
            .sort, .range, .series => .{ 1, 3 },
            .to_text => .{ 1, 2 },
            .split_pattern => .{ 2, 3 },
            .matches => .{ 2, 4 },
            .sort_down, .length, .reverse, .distinct, .unique, .flatten, .sum, .avg, .min, .max, .count, .product, .first, .last, .keys, .values, .entries, .pop_back, .pop_front, .from_entries => .{ 1, 1 },
        };
        if (given.len < least or given.len > most) return b.fail("{s} does not take {d} values", .{ f.name, given.len });
        const nodes = try arena.dupe(NodeIndex, given);
        // What is made of an array is a list.
        if (op != .make) for (nodes) |*node| if (b.at(node.*).type.is(.list) and b.at(node.*).type.parts.?.size > 0) {
            node.* = try b.withType(node.*, try nesting.listOf(arena, nesting.elementOf(b.at(node.*).type)));
        };
        if ((op == .range or op == .series) and nodes.len == 3 and b.at(nodes[2]).type.is(.interval)) {
            const zoned = b.at(nodes[0]).type.isZoned() or b.at(nodes[1]).type.isZoned();
            const own: Type = if (zoned) b.e.zone().typeOf() else .{ .kind = .timestamp };
            for (nodes[0..2]) |*node| node.* = if (zoned) try b.castTo(node.*, own, true) else try b.time(node.*, .to_timestamp);
            return b.runTo(&functions.times, &.{ nodes[0], nodes[1], nodes[2], try b.constantNode(.{ .kind = .boolean }, @intFromBool(op == .series)) }, try nesting.listOf(arena, own), true);
        }
        const at_: usize = if (op == .prepend) 1 else 0;
        const from_list = switch (op) {
            .make, .range, .series, .split, .split_pattern, .matches, .zip => false,
            else => true,
        };
        var t: Type = if (nodes.len > 0) b.typeOrUnknown(nodes[at_]) else whole;
        if (from_list and !t.isUnknown()) {
            const fits = switch (op) {
                .extract => t.is(.list) or t.is(.map) or t.is(.record),
                .field => t.is(.record),
                .length => t.is(.list) or t.is(.map),
                .keys, .values, .entries, .has_key, .merge, .lookup => t.is(.map),
                .concat => true,
                else => t.is(.list),
            };
            if (!fits) return b.fail("{s} of {s} is not supported", .{ f.name, t.word() });
        }
        var element = nesting.elementOf(t);
        const to: Type = switch (op) {
            .pack => unreachable,
            .make => make: {
                if (nodes.len > 0) try b.oneType(nodes);
                break :make try nesting.listOf(arena, for (nodes) |node| {
                    if (b.at(node).op != .null) break b.at(node).type;
                } else .{ .kind = .bigint, .bits = 0 });
            },
            .map => map: {
                const other = b.typeOrUnknown(nodes[1]);
                if (!other.is(.list)) return b.fail("a map needs a list of keys and a list of values", .{});
                break :map try nesting.mapOf(arena, element, nesting.elementOf(other));
            },
            .extract => extract: {
                if (t.isUnknown()) return b.nullNode(whole);
                if (t.is(.record)) return b.nestedOf(.field, nodes);
                if (t.is(.map)) {
                    const pair = element.parts.?.types;
                    nodes[1] = try b.castTo(nodes[1], pair[0], true);
                    break :extract pair[1];
                }
                if (b.at(nodes[1]).op != .null and b.at(nodes[1]).type.kind != .bigint) return b.fail("the position in a list must be a whole number", .{});
                break :extract element;
            },
            .field => field: {
                if (t.isUnknown()) return b.nullNode(whole);
                const parts = t.parts.?;
                const i = if (b.textOf(nodes[1])) |name| for (parts.names, 0..) |n, i| {
                    if (std.ascii.eqlIgnoreCase(n, name)) break i;
                } else return b.e.diag.missing("field", name, parts.names) else number: {
                    const n = b.constantOf(nodes[1]) orelse return b.fail("a field needs a constant name", .{});
                    if (b.at(nodes[1]).type.kind != .bigint or n < 1 or n > parts.types.len) return b.fail("the struct has {d} fields", .{parts.types.len});
                    break :number @as(usize, @intCast(n - 1));
                };
                nodes[1] = try b.constantNode(whole, @intCast(i));
                break :field parts.types[i];
            },
            .slice, .range, .series => slice: {
                for (nodes[if (op == .slice) 1 else 0..]) |node| if (b.at(node).op != .null and b.at(node).type.kind != .bigint) return b.fail("{s} needs whole numbers", .{f.name});
                break :slice if (op == .slice) t else try nesting.listOf(arena, whole);
            },
            .contains, .position, .append, .prepend => find: {
                const x = &nodes[1 - at_];
                element = try b.jointType(element, null, x.*);
                const all = try nesting.listOf(arena, element);
                if (b.at(nodes[at_]).op != .null) nodes[at_] = try b.castTo(nodes[at_], all, true);
                if (b.at(x.*).op != .null) x.* = try b.castTo(x.*, element, true);
                break :find switch (op) {
                    .contains => .{ .kind = .boolean },
                    .position => whole,
                    else => all,
                };
            },
            .resize => resize: {
                if (b.at(nodes[1]).op != .null and b.at(nodes[1]).type.kind != .bigint) return b.fail("{s} needs a whole number", .{f.name});
                if (nodes.len > 2 and b.at(nodes[2]).op != .null) {
                    element = try b.jointType(element, null, nodes[2]);
                    if (b.at(nodes[0]).op != .null) nodes[0] = try b.castTo(nodes[0], try nesting.listOf(arena, element), true);
                    nodes[2] = try b.castTo(nodes[2], element, true);
                }
                if (t.isUnknown()) return b.nullNode(whole);
                break :resize try nesting.listOf(arena, element);
            },
            .times => times: {
                if (t.isUnknown()) return b.nullNode(whole);
                if (b.at(nodes[1]).op != .null and b.at(nodes[1]).type.kind != .bigint) return b.fail("{s} needs a whole number", .{f.name});
                break :times t;
            },
            .where, .select => pick: {
                if (t.isUnknown() or b.at(nodes[1]).op == .null) return b.nullNode(t);
                nodes[1] = try b.castTo(nodes[1], try nesting.listOf(arena, if (op == .where) .{ .kind = .boolean } else whole), true);
                break :pick t;
            },
            .grade_up => grade: {
                for (nodes[1..]) |*node| node.* = try b.textual(node.*);
                break :grade try nesting.listOf(arena, whole);
            },
            .pop_back, .pop_front => t,
            .distance, .cosine_similarity, .cosine_distance, .dot, .negative_dot, .cross => vector_: {
                const single_: Type = .{ .kind = .double, .bits = 32 };
                var both_single = true;
                for (nodes) |node| {
                    const list = b.typeOrUnknown(node);
                    if (list.isUnknown()) continue;
                    const own = nesting.elementOf(list);
                    if (!list.is(.list) or !(boxed.isNumeric(own) or own.isUnknown())) return b.fail("{s} of {s} is not supported", .{ f.name, list.word() });
                    both_single = both_single and own.same(single_);
                }
                const of: Type = if (both_single) single_ else .{ .kind = .double };
                const list = try nesting.listOf(arena, of);
                for (nodes) |*node| {
                    if (b.at(node.*).op == .null) return b.nullNode(if (op == .cross) list else of);
                    node.* = try b.castTo(node.*, list, true);
                }
                if (op != .cross) break :vector_ of;
                break :vector_ try arrayOf(arena, of, 3);
            },
            .from_entries => entries: {
                if (t.isUnknown()) return b.nullNode(whole);
                if (!element.is(.record) or element.parts.?.types.len != 2) return b.fail("{s} needs a list of structs with two fields", .{f.name});
                break :entries try nesting.mapOf(arena, element.parts.?.types[0], element.parts.?.types[1]);
            },
            .merge => merge: {
                for (nodes[1..]) |node| {
                    const other = b.typeOrUnknown(node);
                    t = try boxed.common(arena, t, other) orelse return b.fail("{s} and {s} cannot be used together", .{ t.word(), other.word() });
                }
                if (t.isUnknown()) return b.nullNode(whole);
                for (nodes) |*node| if (b.at(node.*).op != .null) {
                    node.* = try b.castTo(node.*, t, true);
                };
                break :merge t;
            },
            .lookup => lookup: {
                if (t.isUnknown()) return b.nullNode(whole);
                const pair = element.parts.?.types;
                if (b.at(nodes[1]).op == .null) return b.nestedOf(.make, &.{});
                nodes[1] = try b.castTo(nodes[1], pair[0], true);
                break :lookup try nesting.listOf(arena, pair[1]);
            },
            .has_any, .has_all, .concat, .intersect => all: {
                for (nodes[1..]) |node| {
                    const other = b.typeOrUnknown(node);
                    t = try boxed.common(arena, t, other) orelse return b.fail("{s} and {s} cannot be used together", .{ t.word(), other.word() });
                }
                if (t.isUnknown()) return b.nullNode(t);
                if (!t.is(.list)) return b.fail("{s} of {s} is not supported", .{ f.name, t.word() });
                for (nodes) |*node| if (b.at(node.*).op != .null) {
                    node.* = try b.castTo(node.*, t, true);
                };
                break :all if (op == .concat or op == .intersect) t else .{ .kind = .boolean };
            },
            .has_key => key: {
                if (t.isUnknown()) return b.nullNode(.{ .kind = .boolean });
                nodes[1] = try b.castTo(nodes[1], element.parts.?.types[0], true);
                break :key .{ .kind = .boolean };
            },
            .sort, .sort_down, .reverse, .distinct => sort: {
                for (nodes[1..]) |*node| node.* = try b.textual(node.*);
                break :sort t;
            },
            .length, .unique, .count => whole,
            .flatten => if (element.is(.list)) element else if (element.isUnknown()) t else return b.fail("flatten needs a list of lists", .{}),
            .to_text => join: {
                for (nodes[1..]) |*node| node.* = try b.textual(node.*);
                break :join text;
            },
            .sum, .avg, .product => sum: {
                if (!element.isUnknown() and !boxed.isNumeric(element)) return b.fail("{s} of {s} is not supported", .{ f.name, element.word() });
                if (op != .sum or element.kind == .double) break :sum .{ .kind = .double };
                break :sum if (element.scale > 0 or (element.is(.wide) and element.precision < 39) or element.kind == .decimal) .{ .kind = .varchar, .form = .wide, .precision = 38, .scale = element.scale } else .huge;
            },
            .min, .max, .first, .last => element,
            .split, .split_pattern, .matches => split: {
                for (nodes, 0..) |*node, i| if (op != .matches or i != 2) {
                    node.* = try b.textual(node.*);
                } else if (b.at(node.*).type.kind != .bigint) return b.fail("the group must be a whole number", .{});
                break :split try nesting.listOf(arena, text);
            },
            .zip => zip: {
                const n = nodes.len - @intFromBool(nodes.len > 1 and b.at(nodes[nodes.len - 1]).type.kind == .boolean);
                const types = try arena.alloc(Type, n);
                for (types, nodes[0..n]) |*to, node| {
                    const list = b.typeOrUnknown(node);
                    if (!list.isUnknown() and !list.is(.list)) return b.fail("{s} of {s} is not supported", .{ f.name, list.word() });
                    to.* = nesting.elementOf(list);
                }
                break :zip try nesting.listOf(arena, try nesting.recordOf(arena, &.{}, types));
            },
            .keys, .values => half: {
                if (t.isUnknown()) return b.nullNode(t);
                break :half try nesting.listOf(arena, element.parts.?.types[@intFromBool(op == .values)]);
            },
            .entries => try nesting.listOf(arena, element),
        };
        return b.runTo(f, nodes, if (to.isUnknown()) whole else to, true);
    }

    /// Which quantile is meant. It counts from the largest value if it is below zero.
    fn fractionOf(b: *Block, name: []const u8, e: *const Expr) Error!f64 {
        const node = try b.toDouble(try b.value(e));
        const v = vector.asDouble(b.constantOf(node) orelse return b.fail("{s} needs a constant number", .{name}));
        return if (@abs(v) <= 1) v else b.fail("{s} needs a number between 0 and 1", .{name});
    }

    /// The type of what lies between two values.
    fn middleOf(t: Type) Type {
        return switch (t.kind) {
            .bigint => .{ .kind = .double },
            .date => .{ .kind = .timestamp },
            else => t,
        };
    }

    fn otherAggregate(b: *Block, m: *const Expr.More) Error!*const Other {
        const arena = b.e.arena;
        var f = &aggregation.list[m.function];
        if (f.needs == .whole and m.args.len == 1 and std.mem.startsWith(u8, f.name, "bit_")) {
            const t = b.at(try b.value(m.args[0])).type;
            if (t.is(.bits) or t.is(.wide)) f = &aggregation.list[aggregation.find(try std.fmt.allocPrint(arena, "bytes{s}", .{f.name[3..]})).?];
        }
        // A list instead of one quantile.
        if (f.constant == .fraction) if (m.constant) |c| if (c.* == .call and std.ascii.eqlIgnoreCase(c.call.name, "list_value")) {
            const which = try std.fmt.allocPrint(arena, "\x00{s}", .{f.name});
            f = &aggregation.list[aggregation.find(which).?];
        };
        if (m.args.len < f.args and !(m.args.len == 0 and std.mem.eql(u8, f.name, "count"))) return b.fail("{s} needs a value for each row", .{f.name});
        const args = try arena.alloc(NodeIndex, m.args.len);
        for (args, m.args, 0..) |*to, e, i| {
            var node = try b.value(e);
            if (f.gives == .text) node = try b.castTo(node, .{ .kind = .varchar }, true);
            const t = b.at(node).type;
            if (b.at(node).op != .null) switch (f.needs) {
                .any => {},
                .number => if (!isNumeric(t)) return b.fail("{s} of {s} is not supported", .{ f.name, t.word() }),
                .whole => if (t.kind != .bigint) return b.fail("{s} of {s} is not supported", .{ f.name, t.word() }),
            };
            if (isLarge(t) and f.needs == .number and f.gives != .wide and f.gives != .own and f.gives != .same) node = try b.toDouble(node);
            if (t.kind == .varchar and (f.gives != .text or m.distinct) and b.at(node).type.kind == .varchar) node = try b.canonical(node);
            if (b.at(node).type.kind == .varchar and f.compares == i) node = try sorted(b, node);
            to.* = node;
        }
        const order = try arena.alloc(NodeIndex, m.order.len);
        const directions = try arena.alloc(run.OrderKey, m.order.len);
        for (order, directions, m.order, 0..) |*to, *d, o, i| {
            to.* = try b.value(o.expr);
            d.* = .{ .column = i, .descending = o.descending, .nulls_first = o.nulls_first };
        }
        var input: aggregation.Input = .{ .ids = &.{}, .args = &.{}, .distinct = m.distinct, .nulls = f.nulls, .descending = m.descending };
        switch (f.constant) {
            .none => {},
            .separator => if (m.constant) |c| {
                const node = try b.value(c);
                input.separator = b.textOf(node) orelse return b.fail("{s} needs a constant separator", .{f.name});
            },
            .fraction => {
                input.fraction = try b.fractionOf(f.name, m.constant orelse return b.fail("{s} needs a number between 0 and 1", .{f.name}));
                if (input.fraction < 0) input.descending = !input.descending;
                input.fraction = @abs(input.fraction);
            },
            .fractions => {
                const given = m.constant.?.call.args;
                const fractions = try arena.alloc(f64, given.len);
                for (fractions, given) |*to, x| to.* = try b.fractionOf(f.name[1..], x);
                input.fractions = fractions;
            },
            .number => {
                const own = std.mem.trimStart(u8, f.name, "\x00");
                const given = if (m.constant) |x| b.constantOf(try b.value(x)) else null;
                const n = given orelse return b.fail("{s} needs a constant number of values", .{own});
                if (n < 1 or n >= 1_000_000) return b.fail("{s} gives 1 to 999999 values", .{own});
                input.most = @intCast(n);
            },
        }
        const t: Type = if (args.len > 0) b.at(args[0]).type else .{ .kind = .bigint };
        var info: run.ColumnInfo = .{ .name = "", .type = switch (f.gives) {
            .same, .own => t,
            .double => .{ .kind = .double },
            .int => .{ .kind = .bigint },
            .text => .{ .kind = .varchar },
            .wide => if (Block.isDecimal(t)) .{ .kind = .varchar, .form = .wide, .precision = 38, .scale = t.scale } else .huge,
            .middle => middleOf(t),
            .middles => try nesting.listOf(arena, middleOf(t)),
            .map => try nesting.mapOf(arena, t, .{ .kind = .bigint }),
            .list => try nesting.listOf(arena, b.typeOrUnknown(args[0])),
        } };
        if (args.len > 0 and !f.givesText()) info.strings = b.at(args[0]).strings;
        const other = try arena.create(Other);
        other.* = .{
            .function = f,
            .args = args,
            .filter = if (m.filter) |x| try b.value(x) else null,
            .order = order,
            .directions = directions,
            .input = input,
            .info = info,
        };
        if (info.type.kind != .varchar) other.info.strings = null;
        return other;
    }

    /// A number from 0 to 1 for each row.
    fn randomNumbers(b: *Block) Error!NodeIndex {
        const settled = try b.fixRows();
        const values = try b.e.arena.alloc(i64, settled.rows);
        var seed: [8]u8 = undefined;
        b.e.io.random(&seed);
        var random: std.Random.DefaultPrng = .init(std.mem.readInt(u64, &seed, .little));
        for (values) |*v| v.* = @bitCast(random.random().float(f64));
        return b.attachColumn(.{ .name = "", .type = .{ .kind = .double }, .values = .{ .w64 = values } });
    }

    /// The same numbers for the same seed, from the position of each row.
    fn repeatableNumbers(b: *Block, seed: NodeIndex) Error!NodeIndex {
        const n = b.constantOf(seed) orelse return b.fail("REPEATABLE needs a constant seed", .{});
        const settled = try b.fixRows();
        const values = try b.e.arena.alloc(i64, settled.rows);
        const ids = settled.ids[0];
        for (values, ids[0..settled.rows]) |*v, id| {
            var random: std.Random.DefaultPrng = .init(@as(u64, @bitCast(n)) *% 0x9e3779b97f4a7c15 +% id);
            v.* = @bitCast(random.random().float(f64));
        }
        return b.attachColumn(.{ .name = "", .type = .{ .kind = .double }, .values = .{ .w64 = values } });
    }

    /// One of `function.list`, for which the arguments are cast to what it takes.
    fn function(b: *Block, name: []const u8, args: []const *const Expr) Error!NodeIndex {
        const nodes = try b.e.arena.alloc(NodeIndex, args.len);
        var next: usize = 0;
        while (functions.find(name, args.len, next)) |i| : (next = i + 1) {
            const f = &functions.list[i];
            const fits = for (nodes, args, f.takes) |*node, arg, kind| {
                node.* = try b.value(arg);
                if (kind == .text and std.ascii.startsWithIgnoreCase(name, "json")) node.* = switch (b.at(node.*).type.form) {
                    .list, .record, .map => try b.runFunction(&functions.as_json, &.{node.*}),
                    else => node.*,
                };
                const n = b.at(node.*);
                if (n.op == .null) continue;
                const k = n.type.kind;
                const fit = switch (kind) {
                    .text => n.type.isText() or n.type.is(.member) or n.type.is(.json),
                    .time => k == .time or b.textOf(node.*) != null,
                    .blob => n.type.is(.blob),
                    .uuid => n.type.is(.uuid),
                    .interval => n.type.is(.interval),
                    .any => true,
                    .int => k == .bigint,
                    .double => k == .double or isNumber(n.type) or isLarge(n.type),
                    .date, .timestamp => k == .date or k == .timestamp or n.type.is(.nanos) or b.textOf(node.*) != null,
                    .boolean => k == .boolean,
                };
                if (!fit) break false;
            } else true;
            if (!fits) continue;
            const zoned = for (nodes) |node| {
                if (b.at(node).type.isZoned()) break true;
            } else false;
            const sub = std.ascii.eqlIgnoreCase(name, "date_sub") or std.ascii.eqlIgnoreCase(name, "datesub");
            const epoch = std.ascii.startsWithIgnoreCase(name, "epoch") or (zoned and sub and isShort(try b.unitNamed(args[0])));
            if (zoned and epoch) for (nodes, f.takes) |*node, kind| if (kind == .timestamp) {
                node.* = try b.castTo(node.*, .{ .kind = .timestamp, .form = .zoned }, true);
            };
            if (epoch and zoned) for (nodes) |*node| if (b.at(node.*).type.isZoned()) {
                node.* = try b.withType(node.*, .{ .kind = .timestamp });
            };
            for (nodes, f.takes) |*node, kind| node.* = switch (kind) {
                .text => try b.textual(node.*),
                .int, .boolean, .blob, .uuid, .interval, .any => node.*,
                .time => try b.castTo(node.*, .{ .kind = .time }, true),
                .double => try b.toDouble(node.*),
                .date => try b.time(node.*, .to_date),
                .timestamp => try b.time(node.*, .to_timestamp),
            };
            const result = try b.runFunction(f, nodes);
            return if (zoned and f.gives == .timestamp) b.castTo(result, .{ .kind = .timestamp, .form = .zoned }, true) else result;
        }
        if (functions.find(name, args.len, 0) != null) return b.e.diag.failAt(name, "{s} does not take such values", .{name});
        for (functions.list) |f| if (std.ascii.eqlIgnoreCase(f.name, name)) return b.e.diag.failAt(name, "{s} does not take {d} values", .{ name, args.len });
        return b.noFunction(name);
    }

    fn runFunction(b: *Block, f: *const functions.Function, nodes: []const NodeIndex) Error!NodeIndex {
        return b.runTo(f, nodes, switch (f.gives) {
            .text => .{ .kind = .varchar },
            .int => .{ .kind = .bigint },
            .double => .{ .kind = .double },
            .date => .{ .kind = .date },
            .timestamp => .{ .kind = .timestamp },
            .boolean => .{ .kind = .boolean },
            .time => .{ .kind = .time },
            .blob => .{ .kind = .varchar, .form = .blob },
            .uuid => .{ .kind = .varchar, .form = .uuid },
            .interval => .{ .kind = .varchar, .form = .interval },
            .any => unreachable, // its callers know
        }, true);
    }

    /// A cast that no kernel does.
    fn convertTo(b: *Block, arg: NodeIndex, to: Type, strict: bool) Error!NodeIndex {
        return b.runTo(&functions.cast, &.{arg}, to, strict);
    }

    fn runTo(b: *Block, f: *const functions.Function, nodes: []const NodeIndex, to: Type, strict: bool) Error!NodeIndex {
        const arena = b.e.arena;
        const types = try arena.alloc(Type, nodes.len);
        for (types, nodes) |*t, node| t.* = b.at(node).type;
        if (nodes.len > most_arguments) return b.fail("{s} takes up to {d} values", .{ f.name, most_arguments });
        const varying = try arena.alloc(bool, nodes.len);
        var changing: ?usize = null;
        var several = false;
        for (nodes, 0..) |node, i| {
            if (b.at(node).op == .null and !f.nulls) return b.nullNode(to);
            varying[i] = b.at(node).op != .null and b.constantOf(node) == null;
            if (!varying[i]) continue;
            several = several or changing != null;
            changing = i;
        }
        // A string is looked at once, however many rows have it.
        const once = !several and (changing == null or (b.at(nodes[changing.?]).type.kind == .varchar and !(f.nulls and b.at(nodes[changing.?]).nullable)));
        const constants = try arena.alloc(functions.Value, nodes.len);
        for (nodes, constants) |node, *c| c.* = if (b.constantOf(node)) |v| (if (b.at(node).strings) |s| .{ .text = s.items[@intCast(v)] } else valueOfNumber(b.at(node).type, v)) else .null;
        // What an operator needs is not known before, so everything stays that a condition may ask for.
        if (!once and f.name.len == 0 and b.settled == null) b.referenced = std.math.maxInt(Set);
        const t: ?*const Table = if (once) null else t: {
            var list: std.ArrayList(NodeIndex) = .empty;
            for (nodes, varying) |node, v| if (v) try list.append(arena, node);
            break :t try b.evaluate(list.items);
        };
        const rows = if (t) |x| x.rows else if (changing) |i| b.at(nodes[i]).strings.?.items.len else 1;
        const Job = struct {
            f: *const functions.Function,
            types: []const Type,
            to: Type,
            strict: bool,
            constants: []const functions.Value,
            varying: []const bool,
            t: ?*const Table,
            texts: ?[]const []const u8,
            from: usize,
            values: []i64,
            valid: []u64,
            items: [][]const u8,
            keep: std.heap.ArenaAllocator,
            arena: std.heap.ArenaAllocator,
            text: []u8 = &.{},
            size: usize = 0,
            min: i64 = std.math.maxInt(i64),
            max: i64 = std.math.minInt(i64),
            nulls: bool = false,
            problem: ?[]const u8 = null,
            failed: []u64 = &.{},
            memory: bool = false,

            fn work(j: *@This()) void {
                var c: functions.Context = .{ .arena = j.arena.allocator(), .keep = j.keep.allocator(), .types = j.types, .to = j.to, .strict = j.strict };
                j.all(&c) catch {
                    j.memory = true;
                };
            }

            fn all(j: *@This(), c: *functions.Context) functions.Error!void {
                var args: [most_arguments]functions.Value = undefined;
                for (j.values, 0..) |*v, i| {
                    const row = j.from + i;
                    var column: usize = 0;
                    v.* = 0;
                    const missing = for (j.constants, j.varying, args[0..j.constants.len]) |given, varies, *arg| {
                        arg.* = given;
                        if (!varies) continue;
                        if (j.texts) |texts| {
                            arg.* = .{ .text = texts[row] };
                            continue;
                        }
                        const x = &j.t.?.columns[column];
                        column += 1;
                        if (x.valid != null and !table.getBit(x.valid.?, row)) {
                            if (!j.f.nulls) break true;
                            continue;
                        }
                        const number: i64 = switch (x.values) {
                            inline else => |items| items[row],
                        };
                        arg.* = if (x.strings) |s| .{ .text = s.items[@intCast(number)] } else valueOfNumber(x.type, number);
                    } else false;
                    const result: functions.Value = if (missing) .null else j.f.run(c, args[0..j.constants.len]) catch |e| failed: {
                        if (e == error.OutOfMemory) return e;
                        // It only counts if the query needs this value.
                        if (j.problem == null) j.problem = c.problem;
                        if (j.failed.len == 0) {
                            j.failed = try c.keep.alloc(u64, table.bitWords(j.values.len));
                            @memset(j.failed, 0);
                        }
                        j.failed[i / 64] |= @as(u64, 1) << @intCast(i % 64);
                        break :failed .null;
                    };
                    switch (result) {
                        .null => {
                            table.clearBit(j.valid, i);
                            j.nulls = true;
                            if (j.items.len > 0) j.items[i] = "";
                        },
                        .int => |x| {
                            v.* = x;
                            j.min = @min(j.min, x);
                            j.max = @max(j.max, x);
                        },
                        .double => |x| v.* = @bitCast(x + 0.0),
                        .text => |x| {
                            j.items[i] = x;
                            j.size += x.len;
                        },
                    }
                }
            }

            fn move(j: *@This()) void {
                var at_: usize = 0;
                for (j.items) |*item| {
                    const place = j.text[at_..][0..item.len];
                    @memcpy(place, item.*);
                    at_ += item.len;
                    item.* = place;
                }
            }
        };
        const values = try arena.alloc(i64, rows);
        const valid = try arena.alloc(u64, table.bitWords(rows));
        @memset(valid, std.math.maxInt(u64));
        const items = try arena.alloc([]const u8, if (to.kind == .varchar) rows else 0);
        const jobs = try arena.alloc(Job, rows / text_rows + 1);
        for (jobs, 0..) |*j, i| {
            const from = i * text_rows;
            const end = @min(from + text_rows, rows);
            j.* = .{
                .f = f,
                .types = types,
                .to = to,
                .strict = strict,
                .constants = constants,
                .varying = varying,
                .t = t,
                .texts = if (once and changing != null) b.at(nodes[changing.?]).strings.?.items else null,
                .from = from,
                .values = values[from..end],
                .valid = valid[from / 64 ..],
                .items = if (items.len > 0) items[from..end] else &.{},
                .keep = .init(b.e.gpa),
                .arena = .init(b.e.gpa),
            };
        }
        defer for (jobs) |*j| {
            j.keep.deinit();
            j.arena.deinit();
        };
        const since = b.e.start();
        b.e.pool.parallel(Job, jobs, Job.work);
        var min: i64 = std.math.maxInt(i64);
        var max: i64 = std.math.minInt(i64);
        var nulls = false;
        var problem: ?[]const u8 = null;
        for (jobs) |*j| {
            if (j.memory) return error.OutOfMemory;
            if (j.problem) |p| problem = problem orelse try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ f.name, if (f.name.len > 0) ": " else "", p });
            min = @min(min, j.min);
            max = @max(max, j.max);
            nulls = nulls or j.nulls;
            j.text = try arena.alloc(u8, j.size);
        }
        if (changing == null) if (problem) |p| return b.fail("{s}", .{p});
        // Then another node has to know which NULLs are failures.
        const failed: []u64 = if (problem == null) &.{} else try arena.alloc(u64, table.bitWords(rows));
        if (failed.len > 0) {
            @memset(failed, 0);
            for (jobs) |*j| @memcpy(failed[j.from / 64 ..][0..j.failed.len], j.failed);
        }
        if (min > max) {
            min = 0;
            max = 0;
        }
        if (items.len > 0) b.e.pool.parallel(Job, jobs, Job.move);
        b.e.note(since, "  {s} for {d} {s}", .{ f.name, rows, if (once) "strings" else "rows" });
        var strings: ?*const Strings = null;
        if (to.kind == .varchar) {
            if (changing == null) return if (nulls) b.nullNode(to) else b.boxedNode(to, items[0]);
            const equal = try arena.create(table.Equal);
            equal.* = .unknown;
            const s = try arena.create(Strings);
            s.* = .{ .items = items, .repeats = equal, .temporary = true };
            strings = s;
            for (values, 0..) |*v, i| v.* = @intCast(i);
            min = 0;
            max = @intCast(rows -| 1);
        }
        if (changing == null) return if (nulls) b.nullNode(to) else b.constantNode(to, values[0]);
        if (problem != null and !once) {
            const lines = try arena.alloc(i64, rows);
            for (lines, 0..) |*l, i| l.* = @intCast(i);
            const line = try b.attachColumn(.{ .name = "", .type = .{ .kind = .bigint }, .values = .{ .w64 = lines }, .min = 0, .max = @intCast(rows -| 1) });
            return b.failing(line, failed, .{ .type = to, .op = .{ .parse = .{ .arg = line, .values = values, .valid = valid, .strict = false } }, .min = if (to.kind == .double) 0 else @min(min, 0), .max = if (to.kind == .double) 0 else @max(max, 0), .nullable = nulls, .strings = strings }, problem.?);
        }
        if (!once) return b.attachColumn(.{ .name = "", .type = to, .values = .{ .w64 = values }, .valid = if (nulls) valid else null, .min = min, .max = max, .strings = strings });
        const n = b.at(nodes[changing.?]);
        const result: Node = .{
            .type = to,
            .op = .{ .parse = .{ .arg = nodes[changing.?], .values = values, .valid = valid, .strict = false } },
            // Rows that are NULL have a 0.
            .min = if (to.kind == .double) 0 else @min(min, 0),
            .max = if (to.kind == .double) 0 else @max(max, 0),
            .nullable = n.nullable or nulls,
            .can_fail = n.can_fail,
            .strings = strings,
        };
        return if (problem) |p| b.failing(nodes[changing.?], failed, result, p) else b.add(result);
    }

    const most_arguments = 32;

    /// Values of which some are errors, if a query needs them.
    fn failing(b: *Block, arg: NodeIndex, failed: []const u64, given: Node, problem: []const u8) Error!NodeIndex {
        const arena = b.e.arena;
        var result = given;
        // NULLs that are no failures need another look.
        const parse_ = &result.op.parse;
        const valid = try arena.alloc(u64, failed.len);
        for (valid, failed) |*v, f| v.* = ~f;
        var real = false;
        for (parse_.valid[0..failed.len], failed) |v, f| real = real or ~v & ~f != 0;
        parse_.problem = problem;
        parse_.strict = true;
        result.can_fail = true;
        if (!real) {
            parse_.valid = valid;
            return b.add(result);
        }
        const zeros = try arena.alloc(i64, parse_.values.len);
        @memset(zeros, 0);
        const settled = try arena.alloc(u64, failed.len);
        for (settled, given.op.parse.valid[0..failed.len], failed) |*to, v, f| to.* = v | f;
        parse_.valid = valid;
        const value_ = try b.add(result);
        const present = try b.add(.{ .type = .{ .kind = .bigint }, .op = .{ .parse = .{ .arg = arg, .values = zeros, .valid = settled, .strict = false } }, .min = 0, .max = 0, .nullable = true });
        var values = [2]NodeIndex{ try b.nullNode(given.type), value_ };
        return b.case(&.{try b.isNull(present)}, &values);
    }

    fn valueOfNumber(t: Type, v: i64) functions.Value {
        return if (t.kind == .double) .{ .double = vector.asDouble(v) } else .{ .int = v };
    }

    /// A condition that is never NULL itself.
    fn isNull(b: *Block, arg: NodeIndex) Error!NodeIndex {
        const n = b.at(arg);
        if (n.op == .null) return b.boolean(true);
        if (!n.nullable) return b.boolean(false);
        return b.add(.{ .type = .{ .kind = .boolean }, .op = .{ .is_null = arg }, .min = 0, .max = 1 });
    }

    /// Functions of one number. Null if it is none.
    fn math(b: *Block, name: []const u8, arg_expr: *const Expr) Error!?NodeIndex {
        const is = std.ascii.eqlIgnoreCase;
        const rounding = .{ .{ "round", .half_up }, .{ "floor", .floor }, .{ "ceil", .ceil }, .{ "ceiling", .ceil }, .{ "trunc", .trunc } };
        inline for (rounding) |f| if (is(name, f[0])) return try b.rounded(try b.value(arg_expr), f[1], 0);
        inline for (.{ .{ "radians", std.math.pi / 180.0 }, .{ "degrees", 180.0 / std.math.pi } }) |f| if (is(name, f[0]))
            return try b.float(.mul, try b.toDouble(try b.value(arg_expr)), try b.constantNode(.{ .kind = .double }, @bitCast(@as(f64, f[1]))));
        if (is(name, "sign")) {
            const arg = try b.value(arg_expr);
            const zero = try b.constantNode(.{ .kind = .bigint }, 0);
            var values = [_]NodeIndex{ try b.constantNode(.{ .kind = .bigint }, -1), try b.constantNode(.{ .kind = .bigint }, 1), zero, try b.nullNode(.{ .kind = .bigint }) };
            const equal = try b.compare(.eq, arg, zero);
            return try b.case(&.{ try b.compare(.lt, arg, zero), try b.compare(.gt, arg, zero), equal }, &values);
        }
        const known = .{ .{ "sqrt", .sqrt }, .{ "cbrt", .cbrt }, .{ "exp", .exp }, .{ "ln", .ln }, .{ "log", .log10 }, .{ "log10", .log10 }, .{ "log2", .log2 }, .{ "sin", .sin }, .{ "cos", .cos }, .{ "tan", .tan }, .{ "asin", .asin }, .{ "acos", .acos }, .{ "atan", .atan }, .{ "sinh", .sinh }, .{ "cosh", .cosh }, .{ "tanh", .tanh }, .{ "asinh", .asinh }, .{ "acosh", .acosh }, .{ "atanh", .atanh }, .{ "cot", .cot }, .{ "gamma", .gamma }, .{ "lgamma", .lgamma }, .{ "even", .even } };
        inline for (known) |f| if (is(name, f[0])) return try b.mathNode(try b.toDouble(try b.value(arg_expr)), f[1], 1);
        return null;
    }

    fn mathNode(b: *Block, arg: NodeIndex, comptime op: vector.MathOp, unit: f64) Error!NodeIndex {
        const n = b.at(arg);
        if (n.op == .null) return arg;
        if (b.constantOf(arg)) |v| return b.constantNode(n.type, @bitCast(op.of(vector.asDouble(v), unit) + 0.0));
        return b.add(.{ .type = n.type, .op = .{ .math = .{ .op = op, .unit = unit, .arg = arg } }, .nullable = n.nullable });
    }

    /// A number with fewer digits after the point, or with zeros before it if `digits` is negative.
    fn rounded(b: *Block, arg: NodeIndex, comptime mode: vector.Rounding, digits: i64) Error!NodeIndex {
        const n = b.at(arg);
        if (n.op == .null) return arg;
        if (n.type.is(.wide)) {
            if (mode != .half_up) return b.rounded(try b.toDouble(arg), mode, digits);
            var to = n.type;
            to.scale = @intCast(std.math.clamp(digits, 0, n.type.scale));
            return b.runTo(&functions.wide.round, &.{ arg, try b.constantNode(.{ .kind = .bigint }, digits) }, to, true);
        }
        if (isFloat(n.type)) return b.toFloat(try b.rounded(try b.toDouble(arg), mode, digits));
        if (n.type.kind == .double) {
            const op: vector.MathOp = switch (mode) {
                .half_up => .round,
                .floor => .floor,
                .ceil => .ceil,
                .trunc => .trunc,
            };
            return b.mathNode(arg, op, std.math.pow(f64, 10, @floatFromInt(std.math.clamp(digits, -400, 400))));
        }
        if (!isNumber(n.type)) return b.fail("{s} is not a number", .{n.type.word()});
        if (digits >= n.type.scale) return arg;
        const scale: u8 = @intCast(@max(digits, 0));
        const to: Type = .{ .kind = if (scale == 0) .bigint else .decimal, .scale = scale };
        const dropped = n.type.scale - digits;
        if (dropped > 18) return b.constantNode(to, 0);
        const divisor = table.pow10(@intCast(dropped));
        const result = if (b.constantOf(arg)) |v| try b.constantNode(to, switch (mode) {
            .half_up => half: {
                const half = @divTrunc(divisor, 2);
                const rest = @rem(v, divisor);
                break :half @divTrunc(v, divisor) + @as(i64, @intFromBool(rest >= half)) - @intFromBool(rest <= -half);
            },
            else => vector.roundTo(mode, v, divisor),
        }) else try b.add(.{
            .type = to,
            .op = .{ .round = .{ .arg = arg, .divisor = divisor, .mode = mode } },
            .min = @divFloor(n.min, divisor),
            .max = @divFloor(n.max, divisor) + 1,
            .nullable = n.nullable,
        });
        return if (digits >= 0) result else b.arith(.mul, result, try b.constantNode(.{ .kind = .bigint }, table.pow10(@intCast(-digits))));
    }

    /// A new string for each different string.
    fn change(b: *Block, given: NodeIndex, what: TextChange) Error!NodeIndex {
        const arena = b.e.arena;
        const arg = try b.textual(given);
        const n = b.at(arg);
        if (n.op == .null) return b.nullNode(.{ .kind = .varchar });
        const from = n.strings.?.items;
        const Job = struct {
            from: []const []const u8,
            to: [][]const u8,
            what: *const TextChange,
            arena: std.heap.ArenaAllocator,
            err: ?TextChange.Error = null,
            /// How much text is new, and later the place for it.
            size: usize = 0,
            text: []u8 = &.{},

            fn work(j: *@This()) void {
                for (j.from, j.to) |item, *to| {
                    to.* = j.what.apply(j.arena.allocator(), item) catch |e| {
                        j.err = e;
                        return;
                    };
                    if (j.what.makesText() and to.ptr != item.ptr) j.size += to.len;
                }
            }

            fn move(j: *@This()) void {
                var start: usize = 0;
                for (j.from, j.to) |item, *to| if (to.ptr != item.ptr) {
                    const place = j.text[start..][0..to.len];
                    @memcpy(place, to.*);
                    start += to.len;
                    to.* = place;
                };
            }
        };
        const texts = try arena.alloc([]const u8, from.len);
        const jobs = try arena.alloc(Job, from.len / text_rows + 1);
        for (jobs, 0..) |*j, i| {
            const start = i * text_rows;
            const end = @min(start + text_rows, from.len);
            j.* = .{ .from = from[start..end], .to = texts[start..end], .what = &what, .arena = .init(b.e.gpa) };
        }
        defer for (jobs) |*j| j.arena.deinit();
        const since = b.e.start();
        b.e.pool.parallel(Job, jobs, Job.work);
        for (jobs) |j| if (j.err) |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooComplex => return b.fail("reverse does not support characters that consist of several yet", .{}),
        };
        if (what.makesText()) {
            // The result needs the text for longer than this function runs.
            for (jobs) |*j| j.text = try arena.alloc(u8, j.size);
            b.e.pool.parallel(Job, jobs, Job.move);
        }
        b.e.note(since, "  new text for {d} strings", .{from.len});
        if (b.constantOf(arg)) |v| return b.textNode(texts[@intCast(v)]);
        const strings = try arena.create(Strings);
        var result = n;
        result.strings = strings;
        if (from.len > 4096) {
            // Whoever needs to know which ones are equal now finds out.
            const equal = try arena.create(table.Equal);
            equal.* = .unknown;
            strings.* = .{ .items = texts, .repeats = equal, .temporary = true };
            return b.add(result);
        }
        var all: table.Dictionary = .empty;
        const codes = try arena.alloc(i32, from.len);
        for (codes, texts) |*code, text| code.* = @intCast((try all.getOrPut(arena, text)).index);
        strings.* = .{ .items = all.keys() };
        result.op = .{ .map = .{ .arg = arg, .codes = codes } };
        result.min = 0;
        result.max = @intCast(all.count() -| 1);
        return b.add(result);
    }

    /// How many characters strings have, or where a text starts in them: from 1, or 0 if nowhere.
    fn measure(b: *Block, given: NodeIndex, text: ?[]const u8) Error!NodeIndex {
        const arg = try b.textual(given);
        const n = b.at(arg);
        if (n.op == .null) return b.nullNode(.{ .kind = .bigint });
        const items = n.strings.?.items;
        const Job = struct {
            items: []const []const u8,
            to: []i32,
            text: ?[]const u8,
            max: i32 = 0,

            fn work(j: *@This()) void {
                for (j.items, j.to) |item, *to| {
                    to.* = @intCast(if (j.text) |x| (if (std.mem.find(u8, item, x)) |found| characters(item[0..found]) + 1 else 0) else characters(item));
                    j.max = @max(j.max, to.*);
                }
            }
        };
        const lengths = try b.e.arena.alloc(i32, items.len);
        const jobs = try b.e.arena.alloc(Job, items.len / text_rows + 1);
        for (jobs, 0..) |*j, i| {
            const from = i * text_rows;
            const end = @min(from + text_rows, items.len);
            j.* = .{ .items = items[from..end], .to = lengths[from..end], .text = text };
        }
        b.e.pool.parallel(Job, jobs, Job.work);
        var max: i32 = 0;
        for (jobs) |j| max = @max(max, j.max);
        return b.add(.{ .type = .{ .kind = .bigint }, .op = .{ .map = .{ .arg = arg, .codes = lengths } }, .min = 0, .max = max, .nullable = n.nullable });
    }

    /// The numbers, dates or booleans that strings stand for.
    fn parse(b: *Block, arg: NodeIndex, to: Type, strict: bool) Error!NodeIndex {
        const arena = b.e.arena;
        const n = b.at(arg);
        if (b.textOf(arg)) |text| {
            if (table.parseValue(text, to)) |v| return b.constantNode(to, v);
            return if (strict) b.fail("'{s}' cannot be cast to {s}", .{ text, to.word() }) else b.nullNode(to);
        }
        const items = n.strings.?.items;
        const Job = struct {
            items: []const []const u8,
            to: Type,
            values: []i64,
            valid: []u64,
            min: i64 = std.math.maxInt(i64),
            max: i64 = std.math.minInt(i64),
            failed: bool = false,

            fn work(j: *@This()) void {
                for (j.items, j.values, 0..) |item, *v, i| {
                    v.* = table.parseValue(item, j.to) orelse {
                        v.* = 0;
                        table.clearBit(j.valid, i);
                        j.failed = true;
                        continue;
                    };
                    j.min = @min(j.min, v.*);
                    j.max = @max(j.max, v.*);
                }
            }
        };
        const values = try arena.alloc(i64, items.len);
        const valid = try arena.alloc(u64, table.bitWords(items.len));
        @memset(valid, std.math.maxInt(u64));
        const jobs = try arena.alloc(Job, items.len / text_rows + 1);
        for (jobs, 0..) |*j, i| {
            const from = i * text_rows;
            const end = @min(from + text_rows, items.len);
            j.* = .{ .items = items[from..end], .to = to, .values = values[from..end], .valid = valid[from / 64 ..] };
        }
        b.e.pool.parallel(Job, jobs, Job.work);
        var min: i64 = std.math.maxInt(i64);
        var max: i64 = std.math.minInt(i64);
        var failed = false;
        for (jobs) |j| {
            min = @min(min, j.min);
            max = @max(max, j.max);
            failed = failed or j.failed;
        }
        if (min > max) {
            min = 0;
            max = 0;
        }
        return b.add(.{
            .type = .{ .kind = to.kind, .scale = to.scale },
            .op = .{ .parse = .{ .arg = arg, .values = values, .valid = valid, .strict = strict } },
            // Rows that fail have a 0.
            .min = if (to.kind == .double) 0 else @min(min, 0),
            .max = if (to.kind == .double) 0 else @max(max, 0),
            .nullable = n.nullable or (failed and !strict),
            .can_fail = n.can_fail or (failed and strict),
        });
    }

    /// Whether a value has so few texts that each gets a code of its own.
    fn hasFewTexts(n: Node) bool {
        return n.type.kind != .double and n.min >= 0 and n.max < 1 << 16;
    }

    fn toText(b: *Block, arg: NodeIndex) Error!NodeIndex {
        const arena = b.e.arena;
        const n = b.at(arg);
        if (n.type.isText()) return arg;
        if (n.op == .null) return b.nullNode(.{ .kind = .varchar });
        if (n.type.isBoxed() or n.type.isZoned()) return b.convertTo(arg, .{ .kind = .varchar }, true);
        if (b.constantOf(arg)) |v| return b.textNode(try textOfValue(arena, n.type, v));
        if (!hasFewTexts(n)) return b.joinTexts(&.{arg}, false);
        const items = try arena.alloc([]const u8, @intCast(n.max + 1));
        const codes = try arena.alloc(i32, items.len);
        for (items, codes, 0..) |*item, *code, i| {
            item.* = try textOfValue(arena, n.type, @intCast(i));
            code.* = @intCast(i);
        }
        const strings = try arena.create(Strings);
        strings.* = .{ .items = items };
        return b.add(.{ .type = .{ .kind = .varchar }, .op = .{ .map = .{ .arg = arg, .codes = codes } }, .min = 0, .max = n.max, .nullable = n.nullable, .can_fail = n.can_fail, .strings = strings });
    }

    /// The parts of a || b || c, in order.
    fn concatParts(b: *Block, e: *const Expr, parts: *std.ArrayList(NodeIndex)) Error!void {
        if (e.* == .binary and e.binary.op == .concat) {
            try b.concatParts(e.binary.left, parts);
            return b.concatParts(e.binary.right, parts);
        }
        try parts.append(b.e.arena, try b.value(e));
    }

    /// If there are few combinations of the values, each gets its text now. Null if there are many.
    fn combineTexts(b: *Block, values: []const NodeIndex, parts: []const TextPart) Error!?NodeIndex {
        const arena = b.e.arena;
        var count: usize = 1;
        for (values) |v| {
            const n = b.at(v);
            if (n.type.kind != .varchar and !hasFewTexts(n)) return null;
            count *|= if (n.type.kind == .varchar) n.strings.?.items.len else @intCast(n.max + 1);
        }
        if (count == 0 or count > 1 << 16) return null;
        // The codes of all values together count the combinations.
        const lists = try arena.alloc([]const []const u8, values.len);
        var code = try b.constantNode(.{ .kind = .bigint }, 0);
        for (values, lists) |v, *list| {
            const text = try b.toText(v);
            const n = b.at(text);
            list.* = n.strings.?.items;
            const same = try arena.alloc(i32, list.len);
            for (same, 0..) |*c, i| c.* = @intCast(i);
            const own = try b.add(.{ .type = .{ .kind = .bigint }, .op = .{ .map = .{ .arg = text, .codes = same } }, .min = 0, .max = @intCast(list.len - 1), .nullable = n.nullable, .can_fail = n.can_fail });
            code = try b.arith(.add, try b.arith(.mul, code, try b.constantNode(.{ .kind = .bigint }, @intCast(list.len))), own);
        }
        var all: table.Dictionary = .empty;
        const codes = try arena.alloc(i32, count);
        const at_ = try arena.alloc(usize, values.len);
        for (codes, 0..) |*to, i| {
            var rest = i;
            var k = values.len;
            while (k > 0) {
                k -= 1;
                at_[k] = rest % lists[k].len;
                rest /= lists[k].len;
            }
            var text: std.ArrayList(u8) = .empty;
            for (parts) |part| try text.appendSlice(arena, switch (part) {
                .text => |x| x,
                .column => |c| lists[c][at_[c]],
            });
            to.* = @intCast((try all.getOrPut(arena, text.items)).index);
        }
        const strings = try arena.create(Strings);
        strings.* = .{ .items = all.keys() };
        const n = b.at(code);
        return try b.add(.{ .type = .{ .kind = .varchar }, .op = .{ .map = .{ .arg = code, .codes = codes } }, .min = 0, .max = @intCast(all.count() - 1), .nullable = n.nullable, .can_fail = n.can_fail, .strings = strings });
    }

    /// Puts values together to one text. NULL makes it NULL, or counts as nothing.
    fn joinTexts(b: *Block, given: []const NodeIndex, skip_null: bool) Error!NodeIndex {
        const arena = b.e.arena;
        const nodes = try arena.dupe(NodeIndex, given);
        for (nodes) |*node| if (b.at(node.*).type.isBoxed() or b.at(node.*).type.isZoned()) {
            node.* = try b.toText(node.*);
        };
        var parts: std.ArrayList(TextPart) = .empty;
        var values: std.ArrayList(NodeIndex) = .empty;
        for (nodes) |node| {
            const n = b.at(node);
            if (n.op == .null) {
                if (skip_null) continue;
                return b.nullNode(.{ .kind = .varchar });
            }
            if (b.constantOf(node) != null) {
                const text = b.textOf(try b.toText(node)).?;
                if (parts.items.len > 0 and parts.items[parts.items.len - 1] == .text) {
                    const last = &parts.items[parts.items.len - 1];
                    last.* = .{ .text = try std.mem.concat(arena, u8, &.{ last.text, text }) };
                } else try parts.append(arena, .{ .text = text });
                continue;
            }
            try parts.append(arena, .{ .column = values.items.len });
            try values.append(arena, node);
        }
        if (values.items.len == 0) return b.textNode(if (parts.items.len == 0) "" else parts.items[0].text);
        if (values.items.len == 1) {
            const node = values.items[0];
            const n = b.at(node);
            if ((n.type.kind == .varchar or hasFewTexts(n)) and !(skip_null and n.nullable)) {
                const before = if (parts.items[0] == .text) parts.items[0].text else "";
                const last = parts.items[parts.items.len - 1];
                return b.change(try b.toText(node), .{ .around = .{ .before = before, .after = if (last == .text) last.text else "" } });
            }
        }
        if (!skip_null) if (try b.combineTexts(values.items, parts.items)) |node| return node;
        const t = try b.evaluate(values.items);
        const since = b.e.start();
        const Job = struct {
            t: *const Table,
            parts: []const TextPart,
            /// How much text the constants and the columns without strings can give for a row.
            most: usize,
            skip_null: bool,
            from: usize,
            items: [][]const u8,
            valid: ?[]u64,
            size: usize = 0,
            text: []u8 = &.{},

            fn measure(j: *@This()) void {
                j.size = j.items.len * j.most;
                for (j.t.columns) |*c| if (c.strings) |strings| switch (c.values) {
                    inline else => |codes| for (codes[j.from..][0..j.items.len], j.from..) |code, row| {
                        if (c.valid == null or table.getBit(c.valid.?, row)) j.size += strings.items[@intCast(code)].len;
                    },
                };
            }

            fn work(j: *@This()) void {
                var at_: usize = 0;
                for (j.items, j.from..) |*item, row| {
                    const start = at_;
                    for (j.parts) |part| switch (part) {
                        .text => |text| {
                            @memcpy(j.text[at_..][0..text.len], text);
                            at_ += text.len;
                        },
                        .column => |c| {
                            const column = &j.t.columns[c];
                            if (column.valid != null and !table.getBit(column.valid.?, row)) {
                                if (j.skip_null) continue;
                                at_ = start;
                                table.clearBit(j.valid.?, row);
                                break;
                            }
                            const v: i64 = switch (column.values) {
                                inline else => |items| items[row],
                            };
                            if (column.strings) |strings| {
                                const text = strings.items[@intCast(v)];
                                @memcpy(j.text[at_..][0..text.len], text);
                                at_ += text.len;
                            } else if (column.type.kind == .bigint) {
                                at_ += write.printInteger(j.text[at_..], v);
                            } else {
                                var w: std.Io.Writer = .fixed(j.text[at_..]);
                                // There is room for the longest text.
                                (if (column.type.kind == .double) write.writeFloating(&w, column.type, vector.asDouble(v)) else write.writeInteger(&w, column.type, v)) catch unreachable;
                                at_ += w.end;
                            }
                        },
                    };
                    item.* = j.text[start..at_];
                }
            }
        };
        const items = try arena.alloc([]const u8, t.rows);
        const nullable = !skip_null and for (t.columns) |c| {
            if (c.valid != null) break true;
        } else false;
        const valid: ?[]u64 = if (nullable) try arena.alloc(u64, table.bitWords(t.rows)) else null;
        if (valid) |v| @memset(v, std.math.maxInt(u64));
        var most: usize = 0;
        for (parts.items) |part| most += switch (part) {
            .text => |text| text.len,
            .column => |c| switch (t.columns[c].type.kind) {
                .varchar => 0,
                .double => 32,
                .date, .boolean, .time => 16,
                .timestamp => 32,
                // A sign, the digits, and for decimals a point and a zero in front.
                .bigint, .decimal => @max(std.math.log10_int(@max(@abs(t.columns[c].min), @abs(t.columns[c].max), 1)) + 1, t.columns[c].type.scale) + 3,
            },
        };
        const jobs = try arena.alloc(Job, t.rows / text_rows + 1);
        for (jobs, 0..) |*j, i| {
            const from = i * text_rows;
            j.* = .{ .t = t, .parts = parts.items, .most = most, .skip_null = skip_null, .from = from, .items = items[from..@min(from + text_rows, t.rows)], .valid = valid };
        }
        b.e.pool.parallel(Job, jobs, Job.measure);
        for (jobs) |*j| j.text = try arena.alloc(u8, j.size);
        b.e.pool.parallel(Job, jobs, Job.work);
        b.e.note(since, "  text for {d} rows", .{t.rows});

        const codes = try arena.alloc(i32, t.rows);
        for (codes, 0..) |*code, i| code.* = @intCast(i);
        const equal = try arena.create(table.Equal);
        equal.* = .unknown;
        const strings = try arena.create(Strings);
        strings.* = .{ .items = items, .repeats = equal, .temporary = true };
        return b.attachColumn(.{ .name = "", .type = .{ .kind = .varchar }, .values = .{ .w32 = codes }, .valid = valid, .max = @intCast(t.rows -| 1), .strings = strings });
    }

    /// A condition on a string is decided once for each different string.
    fn lookup(b: *Block, given: NodeIndex, what: StringTest) Error!NodeIndex {
        // Comparisons look at the bytes of any form.
        const arg = if (what == .compare) given else try b.textual(given);
        const n = b.at(arg);
        if (n.op == .null) return b.nullNode(.{ .kind = .boolean });
        const items = n.strings.?.items;
        const bits = try b.e.arena.alloc(u64, table.bitWords(items.len));
        const Job = struct {
            items: []const []const u8,
            bits: []u64,
            what: *const StringTest,

            fn work(j: *@This()) void {
                for (j.bits, 0..) |*word, w| {
                    word.* = 0;
                    for (j.items[w * 64 .. @min(w * 64 + 64, j.items.len)], 0..) |item, i|
                        word.* |= @as(u64, @intFromBool(j.what.check(item))) << @intCast(i);
                }
            }
        };
        const jobs = try b.e.arena.alloc(Job, std.math.clamp(items.len / 16384, 1, b.e.pool.size()));
        for (jobs, 0..) |*j, i| {
            const start = bits.len * i / jobs.len;
            const end = bits.len * (i + 1) / jobs.len;
            j.* = .{ .items = items[start * 64 .. @min(end * 64, items.len)], .bits = bits[start..end], .what = &what };
        }
        const since = b.e.start();
        b.e.pool.parallel(Job, jobs, Job.work);
        b.e.note(since, "  condition on {d} strings", .{items.len});
        return b.add(.{ .type = .{ .kind = .boolean }, .op = .{ .lookup = .{ .arg = arg, .bits = bits } }, .min = 0, .max = 1, .nullable = n.nullable, .can_fail = n.can_fail });
    }

    // --- Values that do not come from one row alone

    /// Makes sure that the rows so far are settled.
    fn fixRows(b: *Block) Error!*const run.JoinTable {
        const arena = b.e.arena;
        if (b.busy) return b.fail("this is not supported in the condition of an outer join yet", .{});
        try b.settle(true);
        if (b.settled) |t| return t;
        const rows = b.relations.items[0].table.rows;
        const t = try arena.create(run.JoinTable);
        t.* = .{ .relations = try arena.dupe(u32, &.{0}), .rows = rows, .ids = try arena.dupe([]u32, &.{try b.positions(rows)}) };
        b.relations.items[0].attached = true;
        b.settled = t;
        b.settled_set = single(0);
        b.in_order = true;
        return t;
    }

    fn positions(b: *Block, rows: usize) Allocator.Error![]u32 {
        const ids = try b.e.arena.alloc(u32, rows);
        for (ids, 0..) |*id, i| id.* = @intCast(i);
        return ids;
    }

    /// The values of some nodes for each settled row.
    fn evaluate(b: *Block, nodes: []const NodeIndex) Error!*const Table {
        const arena = b.e.arena;
        const settled = try b.fixRows();
        if (b.in_order) reuse: {
            // Columns that are there already need no copy.
            const columns = try arena.alloc(table.Column, nodes.len);
            for (columns, nodes) |*c, node| switch (b.at(node).op) {
                .column => |x| {
                    c.* = b.relations.items[x.relation].table.columns[x.index];
                    c.name = "";
                    c.strings = b.at(node).strings;
                },
                else => break :reuse,
            };
            const t = try arena.create(Table);
            t.* = .{ .name = "", .columns = columns, .rows = settled.rows };
            return t;
        }
        const p = try arena.create(run.Pipeline);
        p.* = .{ .nodes = b.nodes.items, .relations = try b.runtime(0), .rows = settled.rows, .steps = &.{}, .sink = .{ .collect = nodes }, .source = settled };
        const workers = try run.execute(b.e.gpa, arena, p, b.e.pool, b.e.diag);
        defer run.free(workers);
        const infos = try arena.alloc(run.ColumnInfo, nodes.len);
        for (infos, nodes) |*info, node| info.* = .{ .name = "", .type = b.at(node).type, .strings = b.at(node).strings };
        return b.tableOf(workers, infos);
    }

    /// A column with one value for each settled row, as if some table had it.
    fn attachColumn(b: *Block, c: table.Column) Error!NodeIndex {
        const arena = b.e.arena;
        const settled = b.settled.?;
        const t = try arena.create(Table);
        if (b.aligned) |i| {
            const r = &b.relations.items[i];
            t.* = .{ .name = "", .columns = try std.mem.concat(arena, table.Column, &.{ r.table.columns, &.{c} }), .rows = settled.rows };
            r.table = t;
            return b.columnNode(i, t.columns.len - 1);
        }
        t.* = .{ .name = "", .columns = try arena.dupe(table.Column, &.{c}), .rows = settled.rows };
        const i = try b.addRelation(.{ .name = "", .table = t, .kind = .inner, .visible = false, .attached = true });
        const more = try arena.create(run.JoinTable);
        more.* = settled.*;
        more.relations = try std.mem.concat(arena, u32, &.{ settled.relations, &.{@as(u32, @intCast(i))} });
        const ids = if (settled.rows == 0) &.{} else settled.ids;
        more.ids = try std.mem.concat(arena, []u32, &.{ ids, &.{try b.positions(settled.rows)} });
        b.settled = more;
        b.settled_set |= single(i);
        b.referenced |= single(i);
        b.aligned = i;
        return b.columnNode(i, 0);
    }

    fn windowFunction(b: *Block, x: @FieldType(Expr, "window")) Error!NodeIndex {
        if ((x.func == .sum or x.func == .avg) and x.args.len == 1) {
            const t = b.at(try b.value(x.args[0])).type;
            if (t.is(.wide)) return b.wideWindow(x);
        }
        const arena = b.e.arena;
        const func = x.func;
        const args = x.args;
        const over = x.over;
        const name = if (x.more) |m| aggregation.list[m.function].name else @tagName(func);
        _ = try b.fixRows();
        // First the keys of the partitions, then those of the order, then the arguments.
        var nodes: std.ArrayList(NodeIndex) = .empty;
        var order: std.ArrayList(run.OrderKey) = .empty;
        for (over.partition) |e| {
            try order.append(arena, .{ .column = nodes.items.len, .descending = false, .nulls_first = false });
            try nodes.append(arena, try b.canonical(try b.value(e)));
        }
        const partitions = nodes.items.len;
        for (over.order) |o| {
            try order.append(arena, .{ .column = nodes.items.len, .descending = o.descending, .nulls_first = o.nulls_first });
            try nodes.append(arena, try b.canonical(try b.value(o.expr)));
        }
        const orders = nodes.items.len;

        const least: usize, const most: usize = switch (func) {
            .row_number, .rank, .dense_rank, .percent_rank, .cume_dist => .{ 0, 0 },
            .ntile, .first_value, .last_value, .sum, .avg, .min, .max => .{ 1, 1 },
            .nth_value => .{ 2, 2 },
            .count => .{ 0, 1 },
            .lag, .lead => .{ 1, 3 },
            .other => .{ 0, 0 },
        };
        if (args.len < least or args.len > most) return b.fail("{s} does not take {d} arguments", .{ name, args.len });
        var call_: window.Call = .{ .function = func, .ignore_nulls = x.ignore_nulls };
        var offsets: ?NodeIndex = null;
        const counted: ?usize = switch (func) {
            .ntile => 0,
            .nth_value => 1,
            .lag, .lead => if (args.len > 1) 1 else null,
            else => null,
        };
        if (counted) |i| {
            const node = try b.value(args[i]);
            if (b.at(node).op != .null and b.at(node).type.kind != .bigint) return b.fail("{s} needs a whole number", .{name});
            if (b.constantOf(node)) |n| {
                if (n < 1 and func == .ntile) return b.fail("{s} needs a number above 0", .{name});
                call_.offset = n;
            } else offsets = try b.integerNode(node);
        }
        var result: table.Column = .{ .name = "", .type = .{ .kind = .bigint } };
        if (args.len > 0 and func != .ntile) {
            var arg = try b.value(args[0]);
            if (args.len == 3) {
                // Both get the same type, and the same codes for strings.
                var both_ = [2]NodeIndex{ try b.value(args[2]), arg };
                _ = try b.case(&.{try b.boolean(false)}, &both_);
                arg = both_[1];
                try nodes.append(arena, arg);
                try nodes.append(arena, both_[0]);
            } else {
                if ((func == .min or func == .max) and b.at(arg).type.kind == .varchar) arg = try sorted(b, arg);
                try nodes.append(arena, arg);
            }
            const n = b.at(arg);
            if (func == .sum and isFloat(n.type)) {
                arg = try b.toDouble(arg);
                nodes.items[nodes.items.len - 1] = arg;
            }
            if ((func == .sum or func == .avg) and !isNumber(n.type) and n.type.kind != .double and n.op != .null)
                return b.fail("{s} of {s} is not supported", .{ name, n.type.word() });
            if (func != .count) {
                result.type = b.at(arg).type;
                result.strings = n.strings;
            }
        }
        switch (func) {
            .avg, .percent_rank, .cume_dist => result.type = .{ .kind = .double },
            else => {},
        }
        call_.frame.mode = over.frame.mode;
        const extra = nodes.items.len;
        if (offsets) |n| try nodes.append(arena, n);
        // The place of what each bound needs for every row.
        var bounds: [2]?usize = .{ null, null };
        const ranked = func.isRank() and x.order.len == 0;
        inline for (.{ "start", "end" }, 0..) |side, i| {
            const from = @field(over.frame, side);
            const to = &@field(call_.frame, side);
            to.kind = from.kind;
            if (from.offset) |e| if (!ranked) {
                if (try b.frameOffset(e, over, if (over.order.len == 1) b.at(nodes.items[partitions]).type else null)) |n| {
                    to.offset = n;
                } else {
                    bounds[i] = nodes.items.len;
                    try b.frameLimit(e, over, from.kind == .preceding, &nodes);
                }
            };
        }

        call_.frame.exclude = over.frame.exclude;
        const other: ?*const Other = if (x.more) |m| try b.otherAggregate(m) else null;
        var others: usize = 0;
        if (other) |o| {
            others = nodes.items.len;
            try nodes.appendSlice(arena, o.args);
            if (o.filter) |f| try nodes.append(arena, f);
            result.type = o.info.type;
            result.strings = o.info.strings;
        }
        // Partitions first, so that they are at the same places as in the order of the window.
        const inner_order = if (x.more) |m| m.order else x.order;
        var inner: std.ArrayList(run.OrderKey) = .empty;
        const inner_from = nodes.items.len;
        if (inner_order.len > 0) {
            if (func == .dense_rank) return b.fail("dense_rank does not take ORDER BY in its arguments", .{});
            try inner.appendSlice(arena, order.items[0..partitions]);
            for (inner_order) |o| {
                try inner.append(arena, .{ .column = nodes.items.len, .descending = o.descending, .nulls_first = o.nulls_first });
                try nodes.append(arena, try b.canonical(try b.value(o.expr)));
            }
        }

        const t = try b.evaluate(nodes.items);
        if (other) |o| {
            call_.aggregate = o.function;
            call_.input = try inputOf(arena, o, t, others);
        }
        if (args.len > 0 and func != .ntile) call_.arg = &t.columns[orders];
        if (args.len == 3) call_.default = &t.columns[orders + 1];
        if (offsets != null) call_.offsets = &t.columns[extra];
        inline for (.{ "start", "end" }, 0..) |side, i| if (bounds[i]) |at_| {
            const to = &@field(call_.frame, side);
            if (over.frame.mode == .range) {
                to.limits = &t.columns[at_];
                to.keys = &t.columns[at_ + 1];
            } else to.offsets = &t.columns[at_];
        };
        const since = b.e.start();
        const rows = try run.sortedRows(b.e.gpa, arena, t, order.items, t.rows, b.e.pool);
        const in: window.Input = .{
            .items = rows.items,
            .shifts = rows.shifts,
            .partition = t.columns[0..partitions],
            .order = t.columns[partitions..orders],
            .descending = over.order.len > 0 and over.order[0].descending,
        };
        const flags = try window.boundaries(arena, b.e.pool, in);
        if (inner.items.len > 0) {
            const own = try run.sortedRows(b.e.gpa, arena, t, inner.items, t.rows, b.e.pool);
            call_.places = try window.placesOf(arena, b.e.pool, .{ .items = own.items, .shifts = own.shifts, .partition = in.partition, .order = t.columns[inner_from..], .descending = false });
        }
        const out = try window.compute(b.e.gpa, arena, b.e.pool, in, flags, call_);
        b.e.note(since, "  window function {s} on {d} rows", .{ name, t.rows });
        if (out.overflow) return b.wideWindow(x);
        if (out.problem) |p| return b.fail("{s}: {s}", .{ name, p });
        if (out.texts) |texts| result.strings = try newStrings(arena, texts);
        result.values = .{ .w64 = out.values };
        result.valid = out.valid;
        if (t.rows > 0) result.min, result.max = result.values.range();
        return b.attachColumn(result);
    }

    /// The same function, with sums of 128 bits.
    fn wideWindow(b: *Block, given: @FieldType(Expr, "window")) Error!NodeIndex {
        var x = given;
        const more = try b.e.arena.create(Expr.More);
        more.* = .{ .function = aggregation.find(if (given.func == .avg) "avg" else "wide_sum").?, .args = given.args };
        x.func = .other;
        x.args = &.{};
        x.more = more;
        return b.windowFunction(x);
    }

    /// Whole numbers of 64 bits, without a scale.
    fn integerNode(b: *Block, node: NodeIndex) Error!NodeIndex {
        return if (b.at(node).op == .null) b.castTo(node, .{ .kind = .bigint }, true) else node;
    }

    /// How far a frame reaches, in rows, groups, or units of the values. Null if that is not the
    /// same for all rows, or has no such unit.
    fn frameOffset(b: *Block, e: *const Expr, over: *const sql.Over, key: ?Type) Error!?i64 {
        if (over.frame.mode != .range) {
            const node = try b.value(e);
            if (b.at(node).op == .null or b.at(node).type.kind != .bigint) return b.fail("a frame needs a whole number of rows", .{});
            const n = b.constantOf(node) orelse return null;
            if (n < 0) return b.fail("the distance of a frame cannot be negative", .{});
            return n;
        }
        const t = key orelse return b.fail("RANGE with a distance needs one ORDER BY expression", .{});
        if (e.* == .interval and (t.kind == .date or t.kind == .timestamp)) {
            const x = e.interval;
            const micros = x.days * table.day_micros + x.micros;
            if (x.months != 0 or micros < 0) return null;
            // Between two dates there are only whole days.
            return if (t.kind == .date) @divFloor(micros, table.day_micros) else micros;
        }
        if (!isNumber(t)) return null;
        const node = try b.value(e);
        if (!isNumber(b.at(node).type) or b.at(node).type.scale > t.scale) return null;
        const n = b.constantOf(try b.rescale(node, t.scale)) orelse return null;
        if (n < 0) return b.fail("the distance of a frame cannot be negative", .{});
        return n;
    }

    /// Adds what a bound needs for each row: how many rows or groups, or for RANGE the last value
    /// inside and the value of the row to compare it with.
    fn frameLimit(b: *Block, e: *const Expr, over: *const sql.Over, preceding: bool, nodes: *std.ArrayList(NodeIndex)) Error!void {
        const arena = b.e.arena;
        if (over.frame.mode != .range) return nodes.append(arena, try b.value(e));
        const minus = preceding != over.order[0].descending;
        var limit = try b.value(try operation(arena, if (minus) .sub else .add, over.order[0].expr, e));
        var key = try b.value(over.order[0].expr);
        const t = b.at(key).type;
        if (t.kind == .varchar or t.kind == .boolean) return b.fail("RANGE with a distance is not supported for {s}", .{t.word()});
        // As in a comparison of both.
        try b.settleTypes(&limit, &key);
        try b.unify(&limit, &key);
        if (b.at(limit).type.kind == .varchar or !b.at(limit).type.same(b.at(key).type)) return b.fail("this distance does not fit the values of ORDER BY", .{});
        try nodes.appendSlice(arena, &.{ limit, key });
    }

    // --- Subqueries

    const Side = struct { inner: bool = false, outer: bool = false };

    /// Which columns an expression of a subquery uses: its own, or those of the query around it.
    fn sides(b: *Block, inner: *Block, e: *const Expr) Error!Side {
        const Finder = struct {
            outer: *Block,
            inner: *Block,
            side: Side = .{},

            fn visit(f: *@This(), x: *const Expr) Error!void {
                if (x.* != .column) return walk(x, f, visit);
                if (try f.inner.resolve(x.column) != null) {
                    f.side.inner = true;
                } else if (try f.outer.resolve(x.column) != null) f.side.outer = true;
            }
        };
        var finder: Finder = .{ .outer = b, .inner = inner };
        try finder.visit(e);
        return finder.side;
    }

    /// The conditions of a subquery, sorted by what they need.
    const Correlation = struct {
        own: ?*const Expr = null,
        outer_keys: std.ArrayList(*const Expr) = .empty,
        inner_keys: std.ArrayList(*const Expr) = .empty,
        rest: std.ArrayList(*const Expr) = .empty,

        fn add(c: *Correlation, b: *Block, inner: *Block, list: []const *const Expr) Error!void {
            const arena = b.e.arena;
            for (list) |e| {
                if (e.* == .binary and e.binary.op == .eq) {
                    const l = try b.sides(inner, e.binary.left);
                    const r = try b.sides(inner, e.binary.right);
                    if (!l.outer and l.inner and !r.inner) {
                        try c.inner_keys.append(arena, e.binary.left);
                        try c.outer_keys.append(arena, e.binary.right);
                        continue;
                    }
                    if (!l.inner and !r.outer and r.inner) {
                        try c.inner_keys.append(arena, e.binary.right);
                        try c.outer_keys.append(arena, e.binary.left);
                        continue;
                    }
                }
                if ((try b.sides(inner, e)).outer) {
                    try c.rest.append(arena, e);
                } else c.own = if (c.own) |own| try operation(arena, .@"and", own, e) else e;
            }
        }

        fn any(c: Correlation) bool {
            return c.outer_keys.items.len + c.rest.items.len > 0;
        }
    };

    fn correlate(b: *Block, inner: *Block, where: ?*const Expr) Error!Correlation {
        const arena = b.e.arena;
        var c: Correlation = .{};
        var list: std.ArrayList(*const Expr) = .empty;
        if (where) |w| try conjunctsOf(arena, w, &list);
        for (list.items) |given| {
            if (!(try b.sides(inner, given)).outer) {
                c.own = if (c.own) |own| try operation(arena, .@"and", own, given) else given;
                continue;
            }
            if (given.* == .binary and given.binary.op == .@"or") if (try commonParts(arena, given)) |parts| {
                // One of the parts may be a key.
                try c.add(b, inner, parts);
                continue;
            };
            try c.add(b, inner, &.{given});
        }
        return c;
    }

    /// Whether a row with the same key has another value: that is so if the smallest or the largest
    /// of the key is another one. Then the subquery needs just one row for each key, and the
    /// condition changes. Only if keys clearly repeat, since finding them has a price.
    fn anotherValue(b: *Block, inner: *Block, c: *Correlation) Error!bool {
        const arena = b.e.arena;
        if (c.rest.items.len != 1 or c.inner_keys.items.len != 1 or c.inner_keys.items[0].* != .column) return false;
        const e = c.rest.items[0];
        if (e.* != .binary or e.binary.op != .ne) return false;
        const swap = e.binary.left.* == .column and try inner.resolve(e.binary.left.column) != null;
        const own = if (swap) e.binary.left else e.binary.right;
        const other = if (swap) e.binary.right else e.binary.left;
        if (own.* != .column or (try b.sides(inner, other)).inner or try inner.resolve(own.column) == null) return false;
        var rows: usize = 0;
        for (inner.relations.items) |r| {
            if (r.kind == .inner) rows = @max(rows, r.table.rows);
        }
        const key = inner.at(try inner.value(c.inner_keys.items[0]));
        switch (key.type.kind) {
            .bigint, .date => if ((@as(i128, key.max) - key.min + 1) * 2 > rows) return false,
            else => return false,
        }
        switch (inner.at(try inner.value(own)).type.kind) {
            .bigint, .decimal, .date, .timestamp => {},
            else => return false,
        }
        const least = try b.e.node_(.{ .aggregate = .{ .func = .min, .arg = own } });
        const most = try b.e.node_(.{ .aggregate = .{ .func = .max, .arg = own } });
        c.rest.items[0] = try operation(arena, .@"or", try operation(arena, .ne, other, least), try operation(arena, .ne, other, most));
        return true;
    }

    /// EXISTS, or IN if there is a value, as a join.
    fn semiJoin(b: *Block, q: *const sql.Select, in: ?*const Expr, negated: bool) Error!void {
        const arena = b.e.arena;
        const names = try b.e.with(q, b.names);
        const inner = try b.e.open(q, names);
        var c = try b.correlate(inner, q.where);
        const plain = q.group_by.len == 0 and q.sets == null and q.having == null and q.qualify == null and q.limit == null and q.offset == 0 and for (q.items) |item| {
            if (item != .expr and in != null) break false;
            if (item == .expr and (hasAggregate(item.expr.expr) or hasWindow(item.expr.expr))) break false;
        } else true;
        if (c.any() and !plain) return b.onlyByRow();
        if (in != null and (q.items.len != 1 or (plain and q.items[0] != .expr))) return b.fail("the subquery of IN needs one column", .{});

        // NOT IN must still see the NULLs in the list.
        if (c.any()) try b.reduce(inner, c, 0);
        var relation: Relation = .{ .name = "", .table = undefined, .kind = if (negated) .anti else .semi, .visible = false };
        var items: std.ArrayList(sql.SelectItem) = .empty;
        var aliases: std.ArrayList(Alias) = .empty;
        if (!plain) {
            relation.table = try finish(b.e, inner, q);
            if (in != null and relation.table.columns.len != 1) return b.fail("the subquery of IN needs one column", .{});
        } else {
            if (in) |v| {
                try c.outer_keys.insert(arena, 0, v);
                try c.inner_keys.insert(arena, 0, q.items[0].expr.expr);
            }
            for (c.inner_keys.items) |k| try items.append(arena, .{ .expr = .{ .expr = k, .name = "", .named = false } });
            const grouped_keys = if (try b.anotherValue(inner, &c)) c.inner_keys.items else &.{};
            // The other conditions need columns of the subquery.
            const Collector = struct {
                inner: *Block,
                items: *std.ArrayList(sql.SelectItem),
                arena: Allocator,

                fn visit(f: *@This(), x: *const Expr) Error!void {
                    if (x.* == .aggregate) {} else if (x.* != .column) return walk(x, f, visit) else if (try f.inner.resolve(x.column) == null) return;
                    for (f.items.items) |item| if (sql.equal(item.expr.expr, x)) return;
                    try f.items.append(f.arena, .{ .expr = .{ .expr = x, .name = "", .named = false } });
                }
            };
            var collector: Collector = .{ .inner = inner, .items = &items, .arena = arena };
            for (c.rest.items) |e| try collector.visit(e);
            if (items.items.len == 0) {
                const one = try arena.create(Expr);
                one.* = .{ .number = .{ .value = 1, .scale = 0 } };
                try items.append(arena, .{ .expr = .{ .expr = one, .name = "", .named = false } });
            }
            const query = try arena.create(sql.Select);
            query.* = .{ .items = items.items, .where = c.own, .group_by = grouped_keys };
            relation.table = try b.e.query(query, names, inner);
        }
        if (in != null and negated) {
            // One NULL in the list, and nothing is known to be missing from it.
            const column = relation.table.columns[0];
            if (c.outer_keys.items.len > 1 or c.rest.items.len > 0) {
                if (column.valid != null) return b.onlyByRow();
            } else if (column.valid != null) return b.conjuncts.append(arena, try b.boolean(false));
            if (relation.table.rows > 0) {
                const v = try b.value(in.?);
                if (b.at(v).nullable) try b.conjuncts.append(arena, try b.negate(try b.add(.{ .type = .{ .kind = .boolean }, .op = .{ .is_null = v }, .min = 0, .max = 1 })));
            }
        }
        // Binding a key can settle the rows, and that must not join a relation without its keys.
        const outer_exprs = if (plain) c.outer_keys.items else if (in) |v| try arena.dupe(*const Expr, &.{v}) else &.{};
        const outers = try arena.alloc(NodeIndex, outer_exprs.len);
        for (outers, outer_exprs) |*outer, e| outer.* = try b.value(e);
        const index = try b.addRelation(relation);
        for (outers, 0..) |key, i| {
            var outer = key;
            var own = try b.columnNode(index, i);
            try b.unify(&outer, &own);
            const r = &b.relations.items[index];
            try r.outer_keys.append(arena, outer);
            try r.inner_keys.append(arena, own);
        }
        for (items.items, 0..) |item, i| if (item.expr.expr.* == .column or item.expr.expr.* == .aggregate)
            try aliases.append(arena, .{ .expr = item.expr.expr, .node = try b.columnNode(index, i) });
        b.aliases = aliases.items;
        defer b.aliases = &.{};
        if (c.rest.items.len == 0) return;
        for (c.rest.items) |e| if (buildsText(e) or hasQuery(e)) return b.onlyByRow();
        for (c.rest.items) |e| try b.relations.items[index].residual.append(arena, try b.condition(e));
    }

    /// EXISTS, or IN if there is a value, as a condition that can stand anywhere. The subquery gives
    /// each key once, and a left join tells whether a row has one.
    fn membership(b: *Block, q: *const sql.Select, in: ?*const Expr) Error!NodeIndex {
        return try b.attempt(joinedMembership, .{ q, in }) orelse if (in) |v| b.inByRow(q, &.{v}) else b.existsByRow(q);
    }

    fn joinedMembership(b: *Block, q: *const sql.Select, in: ?*const Expr) Error!NodeIndex {
        const arena = b.e.arena;
        const names = try b.e.with(q, b.names);
        const inner = try b.e.open(q, names);
        var c = try b.correlate(inner, q.where);
        const correlated = c.any();
        var t: *const Table = undefined;
        if (!correlated) {
            t = try finish(b.e, inner, q);
            if (in == null) return b.boolean(t.rows > 0);
            if (t.columns.len != 1) return b.fail("the subquery of IN needs one column", .{});
            if (t.rows == 0) return b.boolean(false);
        } else {
            const plain = q.group_by.len == 0 and q.sets == null and q.having == null and q.qualify == null and q.limit == null and q.offset == 0 and for (q.items) |item| {
                if (item != .expr and in != null) break false;
                if (item == .expr and (hasAggregate(item.expr.expr) or hasWindow(item.expr.expr))) break false;
            } else true;
            if (b.grouping == null and in == null and (!plain or c.rest.items.len > 0)) return b.markRows(q);
            if (!plain or b.grouping != null or c.rest.items.len > 0) return b.onlyByRow();
            if (in != null and q.items.len != 1) return b.fail("the subquery of IN needs one column", .{});
            try b.reduce(inner, c, 0);
            if (in) |v| {
                try c.outer_keys.append(arena, v);
                try c.inner_keys.append(arena, q.items[0].expr.expr);
            }
            const items = try arena.alloc(sql.SelectItem, c.inner_keys.items.len);
            for (items, c.inner_keys.items) |*to, k| to.* = .{ .expr = .{ .expr = k, .name = "", .named = false } };
            const query = try arena.create(sql.Select);
            query.* = .{ .items = items, .where = c.own };
            t = try b.e.query(query, names, inner);
        }
        const outer_exprs = if (correlated) c.outer_keys.items else try arena.dupe(*const Expr, &.{in.?});
        const outers = try arena.alloc(NodeIndex, outer_exprs.len);
        for (outers, outer_exprs) |*outer, e| outer.* = try b.value(e);
        // Different integers can be the same double, so they become one before repeats are dropped.
        const types = try arena.alloc(Type, outers.len);
        const no_names = try arena.alloc([]const u8, outers.len);
        for (types, no_names, t.columns, outers) |*to, *name, column, outer| {
            name.* = "";
            to.* = if (b.at(outer).type.kind == .double and isNumber(column.type)) .{ .kind = .double } else column.type;
        }
        t = try distinct(b.e, try b.e.convert(t, types, no_names));

        const last = outers.len - 1;
        const absent_known = in == null or t.columns[last].valid == null;
        if (correlated and in != null and (!absent_known or b.at(outers[last]).nullable))
            return b.onlyByRow();
        const index = try b.addRelation(.{ .name = "", .table = t, .kind = .left, .optional = true, .visible = false });
        b.referenced |= single(index);
        for (outers, 0..) |key, i| {
            var outer = key;
            var own = try b.columnNode(index, i);
            try b.unify(&outer, &own);
            const r = &b.relations.items[index];
            try r.outer_keys.append(arena, outer);
            try r.inner_keys.append(arena, own);
        }
        // A NULL is never equal, so a row that found something has a value here.
        const found = try b.negate(try b.isNull(try b.columnNode(index, 0)));
        if (correlated) return found;
        const no = if (absent_known) try b.boolean(false) else try b.nullNode(.{ .kind = .boolean });
        var values = [3]NodeIndex{ try b.boolean(true), try b.nullNode(.{ .kind = .boolean }), no };
        const missing = try b.isNull(outers[0]);
        if (absent_known and b.constantOf(missing) == 0) return found;
        return b.case(&.{ found, missing }, &values);
    }

    /// EXISTS with conditions that are not equalities. Notes which rows a join would keep.
    fn markRows(b: *Block, q: *const sql.Select) Error!NodeIndex {
        const arena = b.e.arena;
        const rows = (try b.fixRows()).rows;
        const row = try b.attachColumn(.{ .name = "", .type = .{ .kind = .bigint }, .values = .{ .w32 = @ptrCast(try b.positions(rows)) }, .max = @intCast(rows -| 1) });
        const other = try b.clone();
        try other.semiJoin(q, null, false);
        const kept = try other.collect(&.{row}, &.{""});
        const flags: table.Values = try .alloc(arena, rows, 0, 1);
        @memset(flags.w8, 0);
        if (kept.rows > 0) switch (kept.columns[0].values) {
            inline else => |items| for (items) |i| {
                flags.w8[@intCast(i)] = 1;
            },
        };
        const flag = try b.attachColumn(.{ .name = "", .type = .{ .kind = .boolean }, .values = flags, .max = 1 });
        return b.add(.{ .type = .{ .kind = .boolean }, .op = .{ .truth = flag }, .min = 0, .max = 1 });
    }

    /// A copy that can change without changing this one.
    fn clone(b: *Block) Error!*Block {
        const arena = b.e.arena;
        const block = try arena.create(Block);
        block.* = b.*;
        block.origin = b;
        block.nodes = try b.nodes.clone(arena);
        block.relations = try b.relations.clone(arena);
        block.conjuncts = try b.conjuncts.clone(arena);
        block.edges = try b.edges.clone(arena);
        block.bound = try b.bound.clone(arena);
        for (block.relations.items) |*r| inline for (.{ "filters", "outer_keys", "inner_keys", "residual", "children" }) |name| {
            @field(r, name) = try @field(r, name).clone(arena);
        };
        return block;
    }

    /// A subquery that stands for one value.
    fn scalar(b: *Block, q: *const sql.Select) Error!NodeIndex {
        return try b.attempt(joinedScalar, .{q}) orelse b.valueByRow(q, &.{});
    }

    fn joinedScalar(b: *Block, q: *const sql.Select) Error!NodeIndex {
        const arena = b.e.arena;
        if (q.items.len != 1 or q.items[0] != .expr) return b.fail("a subquery that is a value needs one column", .{});
        const names = try b.e.with(q, b.names);
        const inner = try b.e.open(q, names);
        const c = try b.correlate(inner, q.where);
        if (!c.any()) {
            const t = try finish(b.e, inner, q);
            if (t.rows > 1) return b.fail("a subquery that is a value gave more than one row", .{});
            return b.constantCell(t);
        }
        // Without an aggregate, there must be one row, or LIMIT 1 takes the first.
        var one = q.*;
        if (!hasAggregate(q.items[0].expr.expr) and !hasWindow(q.items[0].expr.expr) and !q.distinct and q.qualify == null and q.group_by.len == 0 and q.offset == 0 and q.percent == null and (q.limit == null or q.limit == 1)) {
            const more = try arena.create(Expr.More);
            more.* = .{ .function = aggregation.find("first").?, .args = try arena.dupe(*const Expr, &.{q.items[0].expr.expr}), .order = q.order_by };
            const first = try b.e.node_(.{ .aggregate = .{ .func = .other, .arg = null, .more = more } });
            one.items = try arena.dupe(sql.SelectItem, &.{.{ .expr = .{ .expr = first, .name = "", .named = false } }});
            one.order_by = &.{};
            one.limit = null;
        }
        return b.correlatedScalar(&one, inner, c, names, one.items.ptr != q.items.ptr and q.limit == null);
    }

    fn correlatedScalar(b: *Block, q: *const sql.Select, inner: *Block, c: Correlation, names: ?*const Names, single_row: bool) Error!NodeIndex {
        const arena = b.e.arena;
        const item = q.items[0].expr.expr;
        if (b.grouping != null or c.rest.items.len > 0 or q.group_by.len > 0 or q.sets != null or q.having != null or q.limit != null or !hasAggregate(item))
            return b.onlyByRow();
        // Without any rows, a count is 0 and not NULL.
        const nothing: ?NodeIndex = if (!hasCount(item)) null else nothing: {
            const no = try arena.create(Expr);
            no.* = .{ .boolean = false };
            const empty = try arena.create(sql.Select);
            empty.* = .{ .items = q.items, .where = no };
            break :nothing try b.constantCell(try b.e.query(empty, names, try b.e.open(q, names)));
        };
        try b.reduce(inner, c, 0);
        // One group for each value of what the outer query compares with.
        const keys = c.inner_keys.items.len;
        const items = try arena.alloc(sql.SelectItem, 1 + keys + @intFromBool(single_row));
        items[0] = q.items[0];
        if (single_row) items[1 + keys] = .{ .expr = .{ .expr = try b.e.node_(.{ .aggregate = .{ .func = .count, .arg = null } }), .name = "", .named = false } };
        for (items[1..][0..keys], c.inner_keys.items) |*to, k| to.* = .{ .expr = .{ .expr = k, .name = "", .named = false } };
        const query = try arena.create(sql.Select);
        query.* = .{ .items = items, .where = c.own, .group_by = c.inner_keys.items };
        const t = try b.e.query(query, names, inner);
        const outers = try arena.alloc(NodeIndex, c.outer_keys.items.len);
        for (outers, c.outer_keys.items) |*outer, e| outer.* = try b.value(e);
        const index = try b.addRelation(.{ .name = "", .table = t, .kind = .left, .optional = true, .visible = false });
        b.referenced |= single(index);
        for (outers, 1..) |key, i| {
            var outer = key;
            var own = try b.columnNode(index, i);
            try b.unify(&outer, &own);
            const r = &b.relations.items[index];
            try r.outer_keys.append(arena, outer);
            try r.inner_keys.append(arena, own);
        }
        var result = try b.columnNode(index, 0);
        if (single_row) {
            // Only an error if the outer query has a row for which there are several.
            const count = try b.columnNode(index, 1 + keys);
            if (b.at(count).max > 1) {
                const checked = try b.add(.{ .type = .{ .kind = .bigint }, .op = .{ .limit = .{ .arg = count, .min = 0, .max = 1, .strict = true, .problem = "a subquery that is a value gave more than one row" } }, .min = 0, .max = 2, .nullable = true, .can_fail = true });
                var values = [2]NodeIndex{ try b.nullNode(b.at(result).type), result };
                result = try b.case(&.{try b.compare(.gt, checked, try b.constantNode(.{ .kind = .bigint }, 1))}, &values);
            }
        }
        const default = nothing orelse return result;
        var values = [2]NodeIndex{ default, result };
        return b.case(&.{try b.isNull(try b.columnNode(index, 1))}, &values);
    }

    /// The first value of a table, or NULL if it is empty.
    fn constantCell(b: *Block, t: *const Table) Error!NodeIndex {
        const column = &t.columns[0];
        try b.e.fetch(column, t.rows);
        return if (t.rows == 0) b.nullNode(column.type) else b.cellNode(column, 0);
    }

    fn cellNode(b: *Block, column: *const table.Column, row: usize) Error!NodeIndex {
        return switch (boxedCell(column, row)) {
            .null => b.nullNode(column.type),
            .int => |v| b.constantNode(column.type, v),
            .bytes => |v| if (column.type.isText()) b.textNode(v) else b.boxedNode(column.type, v),
        };
    }

    // --- Subqueries that run once for each different row outside

    /// Says that only this way is left for a subquery.
    fn onlyByRow(b: *Block) error{Sql} {
        if (b.e.outer) |o| if (o.block == b or o.block == b.origin) {
            o.touched = true;
        };
        return b.fail("this kind of correlated subquery is not supported here", .{});
    }

    /// Tries `f`, which joins. If that cannot be done, everything is as it was, and the result is null.
    fn attempt(b: *Block, comptime f: anytype, args: anytype) Error!?@typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.payload {
        const e = b.e;
        const saved = try b.clone();
        var probe: Outer = .{ .block = b, .arena = e.arena };
        const before = e.outer;
        defer e.outer = before;
        e.outer = &probe;
        return @call(.auto, f, .{b} ++ args) catch |err| {
            if (err != error.Sql or !probe.touched) return err;
            b.* = saved.*;
            return null;
        };
    }

    /// Runs a query for each row outside, but only once for those in which what it reads is equal.
    /// With `forgiving`, a query that fails gives NULL.
    fn forEachRow(b: *Block, q: *const sql.Select, given: []const NodeIndex, forgiving: bool) Error!Results {
        const e = b.e;
        const arena = e.arena;
        const rows = (try b.fixRows()).rows;
        var o: Outer = .{ .block = b, .arena = arena };
        for (given, 0..) |node, i| _ = try o.add(.{ .table = Outer.given, .name = try std.fmt.allocPrint(arena, "{d}", .{i}) }, node);
        var results: Results = .{ .e = e, .arena = arena, .of = try arena.alloc(u32, rows) };
        var known: std.StringHashMapUnmanaged(u32) = .empty;
        var key: std.ArrayList(u8) = .empty;
        var step: std.heap.ArenaAllocator = .init(e.gpa);
        defer step.deinit();
        const since = e.start();
        var row: usize = 0;
        while (row < @max(rows, 1)) : (row += 1) {
            if (rows > 0) {
                try o.key(row, &key);
                if (known.get(key.items)) |i| {
                    results.of[row] = i;
                    continue;
                }
            }
            const reads = o.reads.items.len;
            o.rows = if (rows > 0) .{ .row = row } else .none;
            _ = step.reset(.{ .retain_with_limit = 1 << 20 });
            const before = .{ e.arena, e.keep, e.twins, e.outer };
            defer e.arena, e.keep, e.twins, e.outer = before;
            if (e.keep == null) e.keep = e.arena;
            e.arena = step.allocator();
            e.twins = .empty;
            e.outer = &o;
            if (e.query(q, b.names, null)) |t| {
                try results.take(t);
            } else |err| {
                if (!forgiving or err != error.Sql) return err;
                const nothing: sql.Select = .{ .items = try e.arena.dupe(sql.SelectItem, &.{.{ .expr = .{ .expr = try e.node_(.null), .name = "", .named = false } }}) };
                try results.take(try e.query(&nothing, null, null));
            }
            if (rows == 0) break;
            results.of[row] = @intCast(results.starts.items.len - 1);
            // Results from before do not say what they would be for other values of a new name.
            if (o.reads.items.len != reads) known.clearRetainingCapacity();
            try o.key(row, &key);
            try known.put(arena, try arena.dupe(u8, key.items), results.of[row]);
        }
        e.note(since, "  a subquery {d} times for {d} rows", .{ results.starts.items.len, rows });
        return results;
    }

    /// TRY(x): NULL for the rows in which x fails.
    fn tryValue(b: *Block, e: *const Expr) Error!NodeIndex {
        if (hasAggregate(e)) return b.fail("an aggregate inside of TRY is not supported", .{});
        const saved = try b.clone();
        const all = whole: {
            const node = b.value(e) catch |err| break :whole err;
            _ = b.fixRows() catch |err| break :whole err;
            const t = b.evaluate(&.{node}) catch |err| break :whole err;
            break :whole b.attachColumn(t.columns[0]);
        };
        return all catch |err| {
            // What is not there, or not known, is not a matter of the values.
            const message = b.e.diag.message;
            if (err != error.Sql or std.mem.indexOf(u8, message, "not supported") != null or std.mem.startsWith(u8, message, "there is no ")) return err;
            b.* = saved.*;
            const q = try b.e.arena.create(sql.Select);
            q.* = .{ .items = try b.e.arena.dupe(sql.SelectItem, &.{.{ .expr = .{ .expr = e, .name = "", .named = false } }}) };
            const results = try b.forEachRow(q, &.{}, true);
            return b.valueOfResults(&results);
        };
    }

    fn valueByRow(b: *Block, q: *const sql.Select, given: []const NodeIndex) Error!NodeIndex {
        const results = try b.forEachRow(q, given, false);
        return b.valueOfResults(&results);
    }

    fn valueOfResults(b: *Block, results: *const Results) Error!NodeIndex {
        if (results.types.len != 1) return b.fail("a subquery that is a value needs one column", .{});
        const cells = try b.e.arena.alloc(boxed.Cell, results.of.len);
        for (cells, results.of) |*cell, i| {
            const n = results.count(i);
            if (n > 1) return b.fail("a subquery that is a value gave more than one row", .{});
            cell.* = if (n == 0) .null else results.cells[0].items[results.starts.items[i]];
        }
        return b.attachColumn(try columnOf(b.e.arena, results.types[0], cells));
    }

    fn existsByRow(b: *Block, q: *const sql.Select) Error!NodeIndex {
        const results = try b.forEachRow(q, &.{}, false);
        const flags: table.Values = try .alloc(b.e.arena, results.of.len, 0, 1);
        for (flags.w8, results.of) |*to, i| to.* = @intFromBool(results.count(i) > 0);
        const flag = try b.attachColumn(.{ .name = "", .type = .{ .kind = .boolean }, .values = flags, .max = 1 });
        return b.add(.{ .type = .{ .kind = .boolean }, .op = .{ .truth = flag }, .min = 0, .max = 1 });
    }

    /// Whether values are in what a subquery gives. Where NULL makes that unknown, the result is NULL.
    fn inByRow(b: *Block, q: *const sql.Select, values: []const *const Expr) Error!NodeIndex {
        const e = b.e;
        const arena = e.arena;
        const nodes = try arena.alloc(NodeIndex, values.len);
        for (nodes, values) |*node, v| node.* = try b.value(v);
        const names = try arena.alloc([]const u8, values.len);
        var same: ?*const Expr = null;
        for (names, 0..) |*name, i| {
            name.* = try std.fmt.allocPrint(arena, "\x00in{d}", .{i});
            const x = try e.node_(.{ .column = .{ .table = Outer.given, .name = try std.fmt.allocPrint(arena, "{d}", .{i}) } });
            const one = try operation(arena, .eq, x, try e.node_(.{ .column = .{ .name = name.* } }));
            same = if (same) |s| try operation(arena, .@"and", s, one) else one;
        }
        const number = struct {
            fn of(engine: *Engine, v: i64) Error!*const Expr {
                return engine.node_(.{ .number = .{ .value = v, .scale = 0 } });
            }
        }.of;
        // The largest of 2 for equal, 1 for unknown and 0 for different.
        const rank = try e.node_(.{ .case = .{ .operand = null, .branches = try arena.dupe(Expr.Branch, &.{
            .{ .condition = same.?, .value = try number(e, 2) },
            .{ .condition = try e.node_(.{ .is_null = same.? }), .value = try number(e, 1) },
        }), .otherwise = try number(e, 0) } });
        const best = try e.node_(.{ .aggregate = .{ .func = .max, .arg = rank } });
        const from = try arena.create(sql.From);
        from.* = .{ .query = .{ .select = q, .alias = "", .columns = names } };
        const whole = try arena.create(sql.Select);
        whole.* = .{ .items = try arena.dupe(sql.SelectItem, &.{.{ .expr = .{ .expr = best, .name = "", .named = false } }}), .from = try arena.dupe(*const sql.From, &.{from}) };
        const found = try b.valueByRow(whole, nodes);
        const nothing = try b.isNull(found);
        var results = [4]NodeIndex{ try b.boolean(false), try b.boolean(true), try b.nullNode(.{ .kind = .boolean }), try b.boolean(false) };
        const bigint: Type = .{ .kind = .bigint };
        return b.case(&.{ nothing, try b.compare(.eq, found, try b.constantNode(bigint, 2)), try b.compare(.eq, found, try b.constantNode(bigint, 1)) }, &results);
    }

    // --- Conditions and joins

    fn addQualify(b: *Block, e: *const Expr) Error!void {
        b.qualifying = true;
        defer b.qualifying = false;
        try b.addWhere(e);
    }

    fn addWhere(b: *Block, e: *const Expr) Error!void {
        const arena = b.e.arena;
        var all: std.ArrayList(*const Expr) = .empty;
        try conjunctsOf(arena, e, &all);
        for (all.items) |*c| if (c.*.* == .call and c.*.call.name.ptr == sql.row_in.ptr) {
            c.* = c.*.call.args[0];
        };
        // Subqueries come last. A correlated one then only needs to look at what is left.
        var list: std.ArrayList(*const Expr) = .empty;
        for (0..5) |wanted| for (all.items) |c| {
            var inner = c;
            while (inner.* == .not) inner = inner.not;
            const rank: usize = if (inner.* == .in_query) 1 else if (inner.* == .exists) 3 else if (hasQuery(c)) 2 else if (buildsText(c)) 4 else 0;
            if (rank == wanted) try list.append(arena, c);
        };
        for (list.items) |c| {
            var inner = c;
            var negated = false;
            while (inner.* == .not) {
                inner = inner.not;
                negated = !negated;
            }
            switch (inner.*) {
                .exists => |q| if (try b.attempt(semiJoin, .{ q, null, negated }) == null) try b.conjuncts.append(arena, try b.condition(c)),
                .in_query => |x| if (try b.attempt(semiJoin, .{ x.query, x.value, negated }) == null) try b.conjuncts.append(arena, try b.condition(c)),
                .binary => |x| if (!negated and x.op == .@"or") {
                    try b.addAlternatives(c);
                } else try b.conjuncts.append(arena, try b.condition(c)),
                else => try b.conjuncts.append(arena, try b.condition(c)),
            }
        }
    }

    /// `(a AND b) OR (a AND c)` is `a AND (b OR c)`, where `a` may be a join. And where every
    /// alternative says something about one table, that already limits the table.
    fn addAlternatives(b: *Block, e: *const Expr) Error!void {
        const arena = b.e.arena;
        var branches: std.ArrayList(*const Expr) = .empty;
        try alternativesOf(arena, e, &branches);
        const lists = try arena.alloc(std.ArrayList(NodeIndex), branches.items.len);
        for (lists, branches.items) |*list, branch| {
            list.* = .empty;
            var parts: std.ArrayList(*const Expr) = .empty;
            try conjunctsOf(arena, branch, &parts);
            for (parts.items) |part| try list.append(arena, try b.condition(part));
        }
        for (lists[0].items) |c| {
            for (lists[1..]) |other| {
                if (std.mem.indexOfScalar(NodeIndex, other.items, c) == null) break;
            } else try b.conjuncts.append(arena, c);
        }
        var whole = try b.boolean(false);
        for (lists) |list| {
            var branch = try b.boolean(true);
            for (list.items) |c| branch = try b.both(branch, c);
            whole = try b.either(whole, branch);
        }
        try b.conjuncts.append(arena, whole);
        for (0..b.relations.items.len) |r| {
            var derived = try b.boolean(false);
            const complete = for (lists) |list| {
                var branch = try b.boolean(true);
                for (list.items) |c| if (b.uses(c) == single(r)) {
                    branch = try b.both(branch, c);
                };
                if (b.constantOf(branch) != null) break false;
                derived = try b.either(derived, branch);
            } else true;
            if (complete and !b.at(derived).can_fail) try b.conjuncts.append(arena, derived);
        }
    }

    /// Decides where every condition belongs.
    fn distribute(b: *Block) Error!void {
        const arena = b.e.arena;
        b.busy = true;
        for (0..b.relations.items.len) |i| {
            const on = b.relations.items[i].on orelse continue;
            b.relations.items[i].on = null;
            var list: std.ArrayList(*const Expr) = .empty;
            try conjunctsOf(arena, on, &list);
            for (list.items) |e| {
                const node = try b.condition(e);
                const r = &b.relations.items[i];
                if (b.uses(node) == single(i)) {
                    try r.filters.append(arena, node);
                    continue;
                }
                if (b.at(node).op == .compare and b.at(node).op.compare.op == .eq) {
                    const x = b.at(node).op.compare;
                    const flipped = b.uses(x.left) == single(i);
                    const own = if (flipped) x.left else x.right;
                    const other = if (flipped) x.right else x.left;
                    if (b.uses(own) == single(i) and b.uses(other) & single(i) == 0) {
                        try r.inner_keys.append(arena, own);
                        try r.outer_keys.append(arena, other);
                        continue;
                    }
                }
                try r.residual.append(arena, node);
            }
        }
        var rest: std.ArrayList(NodeIndex) = .empty;
        var seen: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
        for (b.conjuncts.items) |c| {
            if ((try seen.getOrPut(arena, c)).found_existing) continue;
            const node = b.at(c);
            if (b.constantOf(c)) |v| if (v != 0) continue;
            // A condition that is always false goes where it stops everything at once.
            const set = b.uses(c);
            const relations = b.relations.items;
            if (b.settled != null) {
                if (!try b.distributeLate(c)) try rest.append(arena, c);
                continue;
            }
            if (@popCount(set) == 1 and relations[@ctz(set)].kind == .inner) {
                try relations[@ctz(set)].filters.append(arena, c);
                continue;
            }
            if (node.op == .compare and node.op.compare.op == .eq) {
                const x = node.op.compare;
                const l = b.uses(x.left);
                const r = b.uses(x.right);
                if (@popCount(l) == 1 and @popCount(r) == 1 and l != r and
                    relations[@ctz(l)].kind == .inner and relations[@ctz(r)].kind == .inner)
                {
                    try b.edges.append(arena, .{ .a = @ctz(l), .b = @ctz(r), .a_key = x.left, .b_key = x.right });
                    continue;
                }
            }
            try rest.append(arena, c);
        }
        b.conjuncts = rest;
    }

    /// Finds the place of a condition on relations that come after what is joined already.
    fn distributeLate(b: *Block, c: NodeIndex) Error!bool {
        const arena = b.e.arena;
        const node = b.at(c);
        const relations = b.relations.items;
        const set = b.uses(c);
        if (set == 0) return false;
        const last = 63 - @clz(set);
        const r = &relations[last];
        if (r.attached or r.kind != .inner) return false;
        if (@popCount(set) == 1) {
            try r.filters.append(arena, c);
            return true;
        }
        if (node.op != .compare or node.op.compare.op != .eq) return false;
        const x = node.op.compare;
        const flipped = b.uses(x.left) == single(last);
        const own = if (flipped) x.left else x.right;
        const other = if (flipped) x.right else x.left;
        if (b.uses(own) != single(last) or b.uses(other) & single(last) != 0) return false;
        try r.inner_keys.append(arena, own);
        try r.outer_keys.append(arena, other);
        return true;
    }

    /// Whether some rows of `child` can have the same keys. A guess from the ranges of the keys.
    fn repeats(b: *const Block, child: usize, parent: usize) ?bool {
        var range: u128 = 1;
        var any = false;
        for (b.edges.items) |e| {
            const key = if (e.a == child and e.b == parent) e.a_key else if (e.b == child and e.a == parent) e.b_key else continue;
            any = true;
            const n = b.at(key);
            range *|= @as(u128, @intCast(@as(i128, n.max) - n.min + 1));
        }
        return if (any) range * 10 < @as(u128, b.relations.items[child].table.rows) * 9 else null;
    }

    fn attach(b: *Block, child: usize, parent: usize) Allocator.Error!void {
        const relations = b.relations.items;
        relations[child].attached = true;
        relations[child].parent = parent;
        try relations[parent].children.append(b.e.arena, child);
        if (relations[child].kind != .inner) return;
        for (b.edges.items) |*e| {
            const flipped = e.a == parent and e.b == child;
            if (!flipped and !(e.b == parent and e.a == child)) continue;
            try relations[child].inner_keys.append(b.e.arena, if (flipped) e.b_key else e.a_key);
            try relations[child].outer_keys.append(b.e.arena, if (flipped) e.a_key else e.b_key);
            e.used = true;
        }
    }

    /// Makes a tree of the joins. Its root is the largest table, which is scanned, while join
    /// tables are built from the others.
    fn arrange(b: *Block) Error!usize {
        const relations = b.relations.items;
        if (b.settled != null) {
            for (relations, 0..) |r, i| if (!r.attached) try b.attach(i, 0);
            return 0;
        }
        try b.estimate();
        var root: ?usize = null;
        for (relations, 0..) |r, i| {
            if (r.kind != .inner) continue;
            const best = if (root) |x| relations[x] else {
                root = i;
                continue;
            };
            if (r.expected > best.expected or (r.expected == best.expected and r.table.rows > best.table.rows)) root = i;
        }
        const top = root.?;
        relations[top].attached = true;
        var order: std.ArrayList(usize) = .empty;
        try order.append(b.e.arena, top);
        // First the joins that find at most one row, and only then the others.
        var allow_repeats = false;
        while (true) {
            var grown = false;
            var k: usize = 0;
            while (k < order.items.len) : (k += 1) for (relations, 0..) |r, i| {
                if (r.attached or r.kind != .inner) continue;
                const repeated = b.repeats(i, order.items[k]) orelse continue;
                if (repeated and !allow_repeats) continue;
                try b.attach(i, order.items[k]);
                try order.append(b.e.arena, i);
                grown = true;
                allow_repeats = false;
            };
            if (grown) continue;
            if (!allow_repeats) {
                allow_repeats = true;
                continue;
            }
            // Whatever is left has no condition with the rest.
            const other = for (relations, 0..) |r, i| {
                if (!r.attached and r.kind == .inner) break i;
            } else break;
            try b.attach(other, top);
            try order.append(b.e.arena, other);
            allow_repeats = false;
        }
        try b.addKeys(top);
        for (b.edges.items) |e| if (!e.used) try b.conjuncts.append(b.e.arena, try b.compare(.eq, e.a_key, e.b_key));
        for (relations, 0..) |*r, i| if (r.kind != .inner) {
            // Next to the one table that it needs, or else at the end.
            var needs: Set = 0;
            for (r.outer_keys.items) |k| needs |= b.uses(k);
            for (r.residual.items) |c| needs |= b.uses(c) & ~single(i);
            const near = @popCount(needs) == 1 and relations[@ctz(needs)].kind == .inner;
            try b.attach(i, if (near) @ctz(needs) else top);
        };
        return top;
    }

    /// If a join finds several rows for a key, an equality with a table that joins elsewhere becomes
    /// a part of the key, instead of a condition on all the pairs.
    fn addKeys(b: *Block, top: usize) Error!void {
        const relations = b.relations.items;
        // The one that waits for the others. Two of them could wait for each other.
        var waiting: ?usize = null;
        for (b.edges.items) |*e| {
            if (e.used) continue;
            for (relations[top].children.items) |c| {
                if (relations[c].kind != .inner or relations[c].inner_keys.items.len == 0 or (waiting orelse c) != c) continue;
                const inside = b.subtree(c);
                const a_in = inside & single(e.a) != 0;
                if (a_in == (inside & single(e.b) != 0) or !(b.repeats(c, top) orelse false)) continue;
                try relations[c].inner_keys.append(b.e.arena, if (a_in) e.a_key else e.b_key);
                try relations[c].outer_keys.append(b.e.arena, if (a_in) e.b_key else e.a_key);
                e.used = true;
                waiting = c;
                break;
            }
        }
    }

    /// The relations that are in the rows of a pipeline that starts with `r`.
    fn subtree(b: *const Block, r: usize) Set {
        var set = single(r);
        for (b.relations.items[r].children.items) |c| switch (b.relations.items[c].kind) {
            .inner, .left => set |= b.subtree(c),
            .semi, .anti => {},
        };
        return set;
    }

    /// Joins what there is so far, so that a correlated subquery can start from what is left.
    fn settle(b: *Block, again: bool) Error!void {
        const arena = b.e.arena;
        if ((b.settled != null and !again) or b.busy or (b.grouping != null and !again)) return;
        if (b.settled != null and b.conjuncts.items.len == 0) {
            for (b.relations.items) |r| {
                if (!r.attached) break;
            } else return;
        }
        if (b.relations.items.len == 1 and b.conjuncts.items.len == 0) return;
        try b.distribute();
        const root = try b.arrange();
        const set = (b.subtree(root) | b.settled_set) & b.referenced;
        const relations = try b.members(set);
        const workers = try b.runTree(root, .{ .build = .{ .keys = &.{}, .relations = relations } }, set, &.{});
        defer run.free(workers);
        b.settled = try run.joinTable(arena, b.e.pool, workers, relations, 0, 0);
        b.settled_set = set;
        b.in_order = false;
        b.aligned = null;
        b.edges.clearRetainingCapacity();
        for (b.relations.items) |*r| {
            r.children = .empty;
            r.filters = .empty;
        }
        b.busy = false;
    }

    /// Lets a subquery read only the keys that the query around it still has.
    fn reduce(b: *Block, inner: *Block, c: Correlation, from: usize) Error!void {
        try b.settle(false);
        const arena = b.e.arena;
        const settled = b.settled orelse return;
        var largest: usize = 0;
        for (inner.relations.items) |r| largest = @max(largest, r.table.rows);
        if (settled.rows > largest / 4) return;
        for (c.outer_keys.items[from..], c.inner_keys.items[from..]) |outer, own| {
            const node = try b.value(outer);
            // A subquery before this one may have added what the rows do not have yet.
            if (b.uses(node) & ~b.settled_set != 0) continue;
            // Binding the key can have added a column to the rows.
            const rows = b.settled.?;
            const p = try arena.create(run.Pipeline);
            p.* = .{ .nodes = b.nodes.items, .relations = try b.runtime(0), .rows = rows.rows, .steps = &.{}, .sink = .{ .collect = try arena.dupe(NodeIndex, &.{node}) }, .source = rows };
            const workers = try run.execute(b.e.gpa, arena, p, b.e.pool, b.e.diag);
            defer run.free(workers);
            const n = b.at(node);
            const t = try b.tableOf(workers, &.{.{ .name = "", .type = n.type, .strings = n.strings }});
            var left = try inner.value(own);
            const index = try inner.addRelation(.{ .name = "", .table = t, .kind = .semi, .visible = false });
            var right = try inner.columnNode(index, 0);
            try inner.unify(&left, &right);
            const r = &inner.relations.items[index];
            try r.outer_keys.append(arena, left);
            try r.inner_keys.append(arena, right);
        }
    }

    /// Tries the filters on some rows of each large relation.
    fn estimate(b: *Block) Error!void {
        const e = b.e;
        const arena = e.arena;
        const relations = b.relations.items;
        for (relations) |*r| r.expected = r.table.rows;
        if (relations.len == 1) return;
        const runs = 64;
        const length = 128;
        for (relations, 0..) |*r, i| {
            if (r.table.rows < 4 * runs * length) continue;
            var filter = try b.boolean(true);
            for (r.filters.items) |f| filter = try b.both(filter, f);
            if (b.constantOf(filter)) |v| {
                if (v == 0) r.expected = 0;
                continue;
            }
            if (b.at(filter).can_fail) continue;
            const ids = try arena.alloc(u32, runs * length);
            for (0..runs) |k| {
                const start = (r.table.rows - length) / (runs - 1) * k;
                for (ids[k * length ..][0..length], start..) |*id, row| id.* = @intCast(row);
            }
            const live = try arena.dupe(u32, &.{@as(u32, @intCast(i))});
            const some = try arena.create(run.JoinTable);
            some.* = .{ .relations = live, .rows = ids.len, .ids = try arena.dupe([]u32, &.{ids}) };
            const p = try arena.create(run.Pipeline);
            p.* = .{
                .nodes = b.nodes.items,
                .relations = try b.runtime(0),
                .rows = ids.len,
                .steps = try arena.dupe(run.Step, &.{.{ .what = .{ .filter = filter }, .live = live }}),
                .sink = .{ .build = .{ .keys = &.{}, .relations = &.{} } },
                .source = some,
            };
            const workers = try run.execute(e.gpa, arena, p, e.pool, e.diag);
            defer run.free(workers);
            var kept: usize = 0;
            for (workers) |w| kept += w.built_rows;
            // Even if no row of the sample is left, some others may be.
            r.expected = r.table.rows * (kept + 1) / (ids.len + 1);
        }
    }

    /// The relations as a pipeline sees them, where `root` has changed places with the first.
    fn runtime(b: *const Block, root: usize) Allocator.Error![]vector.Relation {
        const result = try b.e.arena.alloc(vector.Relation, b.relations.items.len);
        for (result, b.relations.items) |*to, from| to.* = .{ .columns = from.table.columns, .rows = from.table.rows, .optional = from.optional };
        if (b.settled == null) result[root].optional = false;
        std.mem.swap(vector.Relation, &result[0], &result[root]);
        return result;
    }

    fn tableOf(b: *Block, workers: []run.Worker, infos: []const run.ColumnInfo) Error!*Table {
        var chunks: std.ArrayList(run.Chunk) = .empty;
        for (workers) |w| try chunks.appendSlice(b.e.arena, w.chunks.items);
        std.mem.sort(run.Chunk, chunks.items, {}, struct {
            fn f(_: void, x: run.Chunk, y: run.Chunk) bool {
                return x.order < y.order;
            }
        }.f);
        return run.tableOf(b.e.arena, chunks.items, infos, b.e.pool);
    }

    fn joinUses(b: *const Block, child: usize) Set {
        var set: Set = 0;
        const r = &b.relations.items[child];
        for (r.outer_keys.items) |k| set |= b.uses(k);
        for (r.residual.items) |c| set |= b.uses(c);
        return set;
    }

    /// `a LEFT JOIN b ON a.k = b.k WHERE b.k IS NULL` keeps the rows of `a` that find nothing, if
    /// nobody reads `b`.
    fn keepUnmatched(b: *Block, c: usize, needs: Set, children: []const usize) void {
        const child = &b.relations.items[c];
        if (child.kind != .left or child.children.items.len > 0 or needs & single(c) != 0) return;
        for (children) |other| if (other != c and b.joinUses(other) & single(c) != 0) return;
        var found: ?usize = null;
        for (b.conjuncts.items, 0..) |x, i| {
            if (b.uses(x) & single(c) == 0) continue;
            const n = b.at(x);
            if (found != null or n.op != .is_null or std.mem.indexOfScalar(NodeIndex, child.inner_keys.items, n.op.is_null) == null) return;
            found = i;
        }
        _ = b.conjuncts.orderedRemove(found orelse return);
        child.kind = .anti;
    }

    const Joined = struct { child: usize, table: *const run.JoinTable, share: f64 };

    /// A key that must be in a join table, or the row would find no partner later anyway.
    const Hint = struct { keys: []const NodeIndex, table: *const run.JoinTable };

    /// Which join tables also say something about the rows of `c`: those with the same outer key.
    fn hintsFor(b: *Block, c: usize, joins: []const Joined) Error![]const Hint {
        const child = b.relations.items[c];
        var hints: std.ArrayList(Hint) = .empty;
        if (child.table.rows < 10_000) return hints.items;
        for (child.outer_keys.items, child.inner_keys.items) |outer, own| for (joins) |j| {
            const other = b.relations.items[j.child];
            if (other.kind != .inner and other.kind != .semi) continue;
            if (j.table.bits == null and j.table.rows > 0) continue;
            if (j.share > 0.5 or other.outer_keys.items.len != 1 or other.outer_keys.items[0] != outer) continue;
            if (b.uses(own) != single(c)) continue;
            try hints.append(b.e.arena, .{ .keys = try b.e.arena.dupe(NodeIndex, &.{own}), .table = j.table });
        };
        return hints.items;
    }

    /// The joins of `root` that ran already as hints for its rows, and about how many rows they keep.
    fn doneHints(b: *Block, root: usize, hints: []const Hint, joins: []const Joined) Error!struct { []const Hint, f64 } {
        var all: std.ArrayList(Hint) = .empty;
        try all.appendSlice(b.e.arena, hints);
        const have = if (root == 0 and b.settled != null) b.settled_set else single(root);
        var share: f64 = 1;
        for (joins) |j| {
            const child = b.relations.items[j.child];
            if ((child.kind != .inner and child.kind != .semi) or child.residual.items.len > 0 or child.outer_keys.items.len == 0 or j.share > 0.5) continue;
            var own = true;
            for (child.outer_keys.items) |k| own = own and b.uses(k) & ~have == 0 and !b.at(k).can_fail;
            if (!own) continue;
            share *= j.share;
            try all.append(b.e.arena, .{ .keys = child.outer_keys.items, .table = j.table });
        }
        return .{ all.items, share };
    }

    /// If few rows look for a match among many, notes their keys first. The large side then needs
    /// only the rows that have one of these.
    fn wantedKeys(b: *Block, root: usize, c: usize, source_rows: usize, share: f64, hints: []const Hint, known: []const Hint) Error!?Hint {
        const arena = b.e.arena;
        const relations = b.relations.items;
        const child = relations[c];
        const rows = child.table.rows;
        const settled = root == 0 and b.settled != null;
        const scanned = if (settled) source_rows else @min(relations[root].expected, source_rows);
        const expected: usize = @intFromFloat(@as(f64, @floatFromInt(scanned)) * share);
        if (rows < 10_000 or source_rows > rows) return null;
        // What the conditions and hints of the large side leave of it anyway.
        var left: f64 = @floatFromInt(@min(child.expected, rows));
        for (known) |h| {
            if (h.keys.len != 1) continue;
            const own = b.at(h.keys[0]);
            if (own.type.kind == .double) continue;
            const range: f64 = @floatFromInt(@max(@as(i128, own.max) - own.min + 1, 1));
            left *= @min(1, @as(f64, @floatFromInt(h.table.rows)) / range);
        }
        for (child.children.items) |g| {
            const other = relations[g];
            if (other.kind != .inner or other.outer_keys.items.len != 1) continue;
            const outer = b.at(other.outer_keys.items[0]);
            if (outer.type.kind == .double) continue;
            const range: f64 = @floatFromInt(@max(@as(i128, outer.max) - outer.min + 1, 1));
            left *= @min(1, @as(f64, @floatFromInt(other.expected)) / range);
        }
        if (@as(f64, @floatFromInt(expected)) > left / 4) return null;
        const have = if (settled) b.settled_set else single(root);
        var best: ?struct { outer: NodeIndex, own: NodeIndex, range: i128 } = null;
        var outers: std.ArrayList(NodeIndex) = .empty;
        var owns: std.ArrayList(NodeIndex) = .empty;
        for (child.outer_keys.items, child.inner_keys.items) |outer, own| {
            const n = b.at(outer);
            if (b.uses(outer) & ~have != 0 or b.uses(own) != single(c) or n.can_fail or b.at(own).can_fail or n.type.kind == .double) continue;
            try outers.append(arena, outer);
            try owns.append(arena, own);
            const range = @as(i128, n.max) - n.min + 1;
            if (range <= 0 or range > run.maxRange(source_rows, rows)) continue;
            // The key with the most values says the most.
            if (best == null or range > best.?.range) best = .{ .outer = outer, .own = own, .range = range };
        }
        if (outers.items.len == 0) return null;
        // Several keys together say more than one, if that one does not have many values.
        const together = outers.items.len > 1 and (best == null or best.?.range < @as(i128, expected) * 2);
        if (!together and best == null) return null;
        // The same scan comes again later, with all joins and conditions.
        const children = b.relations.items[root].children;
        const conjuncts = b.conjuncts;
        b.conjuncts = try conjuncts.clone(arena);
        b.relations.items[root].children = .empty;
        defer {
            b.relations.items[root].children = children;
            b.conjuncts = conjuncts;
        }
        if (together) {
            const workers = try b.runTree(root, .{ .build = .{ .keys = outers.items, .relations = &.{} } }, 0, hints);
            defer run.free(workers);
            return .{ .keys = owns.items, .table = try run.joinTable(arena, b.e.pool, workers, &.{}, outers.items.len, rows) };
        }
        const key = best.?;
        const n = b.at(key.outer);
        const bits = try arena.alloc(u64, table.bitWords(@intCast(key.range)));
        @memset(bits, 0);
        run.free(try b.runTree(root, .{ .mark = .{ .key = key.outer, .min = n.min, .bits = bits } }, 0, hints));
        const t = try arena.create(run.JoinTable);
        t.* = .{ .relations = &.{}, .min = n.min, .bits = bits, .only_keys = true };
        for (bits) |word| t.rows += @popCount(word);
        const own = b.at(key.own);
        if (t.rows * 2 > @as(i128, own.max) - own.min) return null;
        return .{ .keys = try arena.dupe(NodeIndex, &.{key.own}), .table = t };
    }

    /// The keys of one side of a join as a bitmap, or null if a key comes twice although it must
    /// not, or if there are too many possible keys.
    fn markKeys(b: *Block, c: usize, once: bool, probes: usize, hints: []const Hint) Error!?*const run.JoinTable {
        const arena = b.e.arena;
        const child = b.relations.items[c];
        if (child.residual.items.len > 0 or child.inner_keys.items.len != 1) return null;
        const key = b.at(child.inner_keys.items[0]);
        const range = @as(i128, key.max) - key.min + 1;
        if (key.can_fail or key.type.kind == .double or range <= 0 or range > run.maxRange(child.table.rows, probes)) return null;
        // If keys must repeat, there is no need to try.
        if (once and range * 10 < @as(i128, child.table.rows) * 9) return null;
        const bits = try arena.alloc(u64, table.bitWords(@intCast(range)));
        @memset(bits, 0);
        const conjuncts = if (once) try arena.dupe(NodeIndex, b.conjuncts.items) else &.{};
        var repeated: std.atomic.Value(bool) = .init(false);
        run.free(try b.runTree(c, .{ .mark = .{ .key = child.inner_keys.items[0], .min = key.min, .bits = bits, .repeated = if (once) &repeated else null } }, 0, hints));
        if (repeated.load(.monotonic)) {
            // The next try must check all conditions again.
            b.conjuncts.clearRetainingCapacity();
            try b.conjuncts.appendSlice(arena, conjuncts);
            return null;
        }
        const t = try arena.create(run.JoinTable);
        t.* = .{ .relations = &.{}, .min = key.min, .bits = bits, .only_keys = true };
        for (bits) |word| t.rows += @popCount(word);
        return t;
    }

    /// Runs one side of a join and makes it searchable. `needs` is what is read of its rows.
    fn runChild(b: *Block, c: usize, needs: Set, probes: usize, hints: []const Hint) Error!*const run.JoinTable {
        const arena = b.e.arena;
        const child = b.relations.items[c];
        // Often it only matters which keys exist.
        const exists = child.kind == .semi or child.kind == .anti;
        if (exists or (child.kind == .inner and b.subtree(c) & needs == 0))
            if (try b.markKeys(c, !exists, probes, hints)) |t| return t;
        const relations = try b.members(b.subtree(c) & needs);
        const workers = try b.runTree(c, .{ .build = .{ .keys = child.inner_keys.items, .relations = relations } }, needs, hints);
        defer run.free(workers);
        const since = b.e.start();
        const t = try run.joinTable(arena, b.e.pool, workers, relations, child.inner_keys.items.len, @max(probes, 1));
        b.e.note(since, "  join table of {d} rows", .{t.rows});
        return t;
    }

    /// Runs the pipeline that starts with `root`, after everything that it joins with. The sink
    /// reads the relations `needs`.
    fn runTree(b: *Block, root: usize, sink: run.Sink, needs: Set, hints: []const Hint) Error![]run.Worker {
        const e = b.e;
        const arena = e.arena;
        const r = &b.relations.items[root];
        // The others are scanned as always, to be joined with these rows.
        const source = if (root == 0) b.settled else null;
        const source_rows = if (source) |t| t.rows else r.table.rows;
        if (r.kind == .inner) for (r.children.items) |c| b.keepUnmatched(c, needs, r.children.items);
        const joins = try arena.alloc(Joined, r.children.items.len);
        // Small ones first. What they keep can make the large ones smaller.
        std.mem.sort(usize, r.children.items, b, struct {
            fn f(block: *Block, x: usize, y: usize) bool {
                return block.relations.items[x].expected < block.relations.items[y].expected;
            }
        }.f);
        for (joins, r.children.items, 0..) |*j, c, done_joins| {
            const child = b.relations.items[c];
            var used = needs;
            for (b.conjuncts.items) |x| used |= b.uses(x);
            for (r.children.items) |other| used |= b.joinUses(other);
            switch (sink) {
                .build => |x| for (x.keys) |k| {
                    used |= b.uses(k);
                },
                .mark => |x| used |= b.uses(x.key),
                else => {},
            }
            var known = try b.hintsFor(c, joins[0..done_joins]);
            const before, const share = try b.doneHints(root, hints, joins[0..done_joins]);
            if (try b.wantedKeys(root, c, source_rows, share, before, known)) |h| known = try std.mem.concat(arena, Hint, &.{ known, &.{h} });
            j.* = .{ .child = c, .table = try b.runChild(c, used, source_rows, known), .share = 0 };
            const rows: f64 = @floatFromInt(j.table.rows);
            const all: f64 = @floatFromInt(@max(child.table.rows, 1));
            j.share = switch (child.kind) {
                .inner => if (j.table.unique) rows / all else share: {
                    // About how many partners a row finds, if the keys are spread evenly.
                    var range: f64 = 1;
                    for (child.outer_keys.items) |k| {
                        const outer = b.at(k);
                        if (outer.type.kind == .double) break :share 1 + rows / all;
                        range *= @as(f64, @floatFromInt(outer.max)) - @as(f64, @floatFromInt(outer.min)) + 1;
                    }
                    const partners = rows / @max(range, 1);
                    break :share if (child.outer_keys.items.len > 1 and partners < 0.5) @max(partners, rows / all) else 1 + rows / all;
                },
                .semi => share: {
                    if (child.inner_keys.items.len != 1) break :share 0.9;
                    const outer = b.at(child.outer_keys.items[0]);
                    break :share @min(rows / (@as(f64, @floatFromInt(outer.max)) - @as(f64, @floatFromInt(outer.min)) + 1), 0.9);
                },
                .anti => 0.95,
                .left => 1,
            };
        }
        // Joins that keep few rows come first. Those that need columns of others wait for them.
        std.mem.sort(Joined, joins, {}, struct {
            fn f(_: void, x: Joined, y: Joined) bool {
                return x.share < y.share;
            }
        }.f);

        var steps: std.ArrayList(run.Step) = .empty;
        var have = if (source != null) b.settled_set else single(root);
        // The relation that is scanned becomes number 0 of the pipeline.
        const relations = try b.runtime(root);
        const nodes = try arena.dupe(Node, b.nodes.items);
        for (nodes) |*n| if (n.op == .column) {
            n.op.column.relation = swapped(n.op.column.relation, root);
        };

        var rows = source_rows;
        var filter = try b.boolean(true);
        for (r.filters.items) |f| filter = try b.both(filter, f);
        var late: std.ArrayList(NodeIndex) = .empty;
        // Conditions of WHERE say nothing about what a left join or a subquery looks for.
        if (r.kind == .inner) for (b.conjuncts.items) |c| {
            if (b.uses(c) & ~have == 0) filter = try b.both(filter, c) else try late.append(arena, c);
        };
        var stages: std.ArrayList(struct { filter: ?NodeIndex = null, probe: ?run.Probe = null, live: Set }) = .empty;
        var first: ?NodeIndex = null;
        if (b.constantOf(filter)) |v| {
            if (v == 0) rows = 0;
        } else if (b.at(filter).op == .null) {
            rows = 0;
        } else first = filter;
        for (hints) |h| try stages.append(arena, .{
            .probe = .{ .table = h.table, .keys = h.keys, .kind = .semi },
            .live = have,
        });

        const done = try arena.alloc(bool, joins.len);
        @memset(done, false);
        for (0..joins.len) |_| {
            var waits: Set = 0;
            const next = for (joins, done, 0..) |j, d, i| {
                if (d) continue;
                const child = b.relations.items[j.child];
                var wanted: Set = 0;
                for (child.outer_keys.items) |k| wanted |= b.uses(k);
                for (child.residual.items) |c| wanted |= b.uses(c) & ~single(j.child);
                if (wanted & ~have != 0) {
                    // A join that keeps few rows should not wait for those that it does not need.
                    if (waits == 0 and j.share < 0.5) waits = wanted & ~have;
                    continue;
                }
                if (waits != 0 and b.subtree(j.child) & waits == 0) {
                    const other = for (joins[i + 1 ..], done[i + 1 ..], i + 1..) |x, d2, k| {
                        if (!d2 and b.subtree(x.child) & waits != 0 and b.joinUses(x.child) & ~have & ~single(x.child) == 0) break k;
                    } else i;
                    break other;
                }
                break i;
            } else return b.fail("these joins depend on each other in a way that is not supported yet", .{});
            done[next] = true;
            const j = joins[next];
            // Looking at a bitmap costs less than most filters, if few rows are left after it.
            if (first) |f| if (j.share > 0.1 or j.table.bits == null) {
                try stages.append(arena, .{ .filter = f, .live = have });
                first = null;
            };
            const child = b.relations.items[j.child];
            var residual: ?NodeIndex = null;
            for (child.residual.items) |c| residual = if (residual) |x| try b.both(x, c) else c;
            try stages.append(arena, .{
                .probe = .{ .table = j.table, .keys = child.outer_keys.items, .kind = if (child.kind == .inner and j.table.only_keys) .semi else child.kind, .residual = residual },
                .live = have,
            });
            if (child.kind == .inner or child.kind == .left) have |= b.subtree(j.child);
            var k: usize = 0;
            while (k < late.items.len) {
                if (b.uses(late.items[k]) & ~have == 0) {
                    const c = late.swapRemove(k);
                    try stages.append(arena, .{ .filter = c, .live = have });
                } else k += 1;
            }
        }
        if (first) |f| try stages.append(arena, .{ .filter = f, .live = have });
        // Only positions that somebody still reads are copied from step to step.
        var later = needs;
        switch (sink) {
            .build => |x| for (x.keys) |k| {
                later |= b.uses(k);
            },
            .mark => |x| later |= b.uses(x.key),
            else => {},
        }
        var step = stages.items.len;
        while (step > 0) {
            step -= 1;
            const s = &stages.items[step];
            if (s.probe) |p| if (p.residual) |c| {
                later |= b.uses(c);
            };
            s.live &= later;
            if (s.filter) |f| later |= b.uses(f);
            if (s.probe) |p| for (p.keys) |k| {
                later |= b.uses(k);
            };
        }
        for (stages.items) |*s| {
            const live = try b.members(s.live);
            for (live) |*n| n.* = swapped(n.*, root);
            if (s.probe) |*p| {
                const t = try arena.create(run.JoinTable);
                t.* = p.table.*;
                const numbers = try arena.dupe(u32, t.relations);
                for (numbers) |*n| n.* = swapped(n.*, root);
                t.relations = numbers;
                p.table = t;
            }
            try steps.append(arena, .{ .what = if (s.filter) |f| .{ .filter = f } else .{ .probe = s.probe.? }, .live = live });
        }
        // Binding conditions together may have added nodes.
        var final: std.ArrayList(Node) = .empty;
        try final.appendSlice(arena, nodes);
        for (b.nodes.items[nodes.len..]) |n| {
            var node = n;
            if (node.op == .column) node.op.column.relation = swapped(node.op.column.relation, root);
            try final.append(arena, node);
        }
        var target = sink;
        if (target == .build) {
            const numbers = try arena.dupe(u32, target.build.relations);
            for (numbers) |*n| n.* = swapped(n.*, root);
            target.build.relations = numbers;
        }
        const p = try arena.create(run.Pipeline);
        p.* = .{ .nodes = final.items, .relations = relations, .rows = rows, .steps = steps.items, .sink = target, .source = source };
        // Conditions that this pipeline checks need no other place.
        if (r.kind == .inner) {
            b.conjuncts.clearRetainingCapacity();
            b.conjuncts.appendSliceAssumeCapacity(late.items);
        }
        const since = e.start();
        const workers = try run.execute(e.gpa, arena, p, e.pool, e.diag);
        if (since != null) {
            var text: std.Io.Writer.Allocating = .init(arena);
            for (steps.items) |x_step| switch (x_step.what) {
                .filter => text.writer.writeAll(" > filter") catch {},
                .probe => |x| text.writer.print(" > {s} {d}{s}", .{ @tagName(x.kind), x.table.rows, if (x.table.bits == null) " hash" else if (x.table.unique) "" else " repeated" }) catch {},
            };
            e.note(since, "{s}{s}: {d} rows{s} > {s}, {d} workers", .{ if (source != null) "rows left of " else "", r.table.name, rows, text.written(), @tagName(sink), workers.len });
        }
        return workers;
    }

    fn swapped(relation: u32, root: usize) u32 {
        if (relation == root) return 0;
        return if (relation == 0) @intCast(root) else relation;
    }

    fn members(b: *const Block, set: Set) Allocator.Error![]u32 {
        const list = try b.e.arena.alloc(u32, @popCount(set));
        var rest = set;
        for (list) |*r| {
            r.* = @ctz(rest);
            rest &= rest - 1;
        }
        return list;
    }

    /// Runs the block and gives the values of some nodes as a table.
    pub fn collect(b: *Block, nodes: []const NodeIndex, names: []const []const u8) Error!*const Table {
        const arena = b.e.arena;
        const infos = try arena.alloc(run.ColumnInfo, nodes.len);
        for (infos, nodes, names) |*info, node, name| info.* = .{ .name = name, .type = b.at(node).type, .strings = b.at(node).strings };

        // Columns of one table without conditions are there already.
        if (b.settled == null and b.relations.items.len == 1 and b.conjuncts.items.len == 0) {
            const t = b.relations.items[0].table;
            const view = try arena.create(Table);
            view.* = .{ .name = "", .columns = try arena.alloc(table.Column, nodes.len), .rows = t.rows };
            var rest: std.ArrayList(NodeIndex) = .empty;
            var places: std.ArrayList(usize) = .empty;
            for (view.columns, nodes, infos, 0..) |*c, node, info, i| switch (b.at(node).op) {
                .column => |x| {
                    c.* = t.columns[x.index];
                    c.name = info.name;
                    // The same codes can stand for other text, after a function.
                    c.strings = info.strings;
                },
                .constant => |v| {
                    c.* = .{ .name = info.name, .type = info.type, .strings = info.strings, .min = v, .max = v };
                    c.values = try .alloc(arena, t.rows, v, v);
                    switch (c.values) {
                        inline else => |items| @memset(items, @intCast(v)),
                    }
                },
                else => {
                    try rest.append(arena, node);
                    try places.append(arena, i);
                },
            };
            if (rest.items.len == 0) return view;
            const own = try arena.alloc(run.ColumnInfo, rest.items.len);
            for (own, places.items) |*to, i| to.* = infos[i];
            const workers = try b.runTree(try b.arrange(), .{ .collect = rest.items }, single(0), &.{});
            defer run.free(workers);
            for ((try b.tableOf(workers, own)).columns, places.items) |c, i| view.columns[i] = c;
            return view;
        }
        var needs: Set = 0;
        for (nodes) |n| needs |= b.uses(n);
        try b.distribute();
        const workers = try b.runTree(try b.arrange(), .{ .collect = nodes }, needs, &.{});
        defer run.free(workers);
        return b.tableOf(workers, infos);
    }
};

/// Finds the relations that expressions may read, also from inside of subqueries. Names there can
/// mean something else, which only makes the answer too large.
const References = struct {
    block: *const Block,
    set: Set = 0,
    /// Which columns of relation `of`, if someone asks.
    columns: []bool = &.{},
    of: usize = 0,

    fn visit(f: *References, e: *const Expr) Error!void {
        switch (e.*) {
            .place => |p| {
                f.set |= single(p.relation);
                if (p.relation == f.of and f.columns.len > 0) f.columns[p.column] = true;
            },
            .column => |c| for (f.block.relations.items, 0..) |r, i| {
                const of = if (c.table == null or std.ascii.eqlIgnoreCase(c.table.?, r.name)) c.name else c.table.?;
                if (r.table.find(of)) |k| {
                    f.set |= single(i);
                    if (i == f.of and f.columns.len > 0) f.columns[k] = true;
                }
            },
            .exists, .scalar => |q| try f.query(q),
            .in_query => |x| {
                try f.visit(x.value);
                try f.query(x.query);
            },
            else => try walk(e, f, visit),
        }
    }

    fn query(f: *References, q: *const sql.Select) Error!void {
        for (q.with) |w| try f.query(w.select);
        for (q.items) |*item| {
            var i: usize = 0;
            while (item.part(i)) |e| : (i += 1) try f.visit(e);
        }
        for (q.from) |item| try f.source(item);
        if (q.where) |e| try f.visit(e);
        for (q.group_by) |e| try f.visit(e);
        if (q.having) |e| try f.visit(e);
        if (q.qualify) |e| try f.visit(e);
        for (q.order_by) |o| try f.visit(o.expr);
        if (q.limit_by) |e| try f.visit(e);
        if (q.offset_by) |e| try f.visit(e);
    }

    fn source(f: *References, from: *const sql.From) Error!void {
        switch (from.*) {
            .table, .series, .file, .system => {},
            .query => |x| try f.query(x.select),
            .summary => |x| try f.query(x.select),
            .pivot => |x| try f.query(x.select),
            .values => |x| for (x.rows) |row| for (row) |e| try f.visit(e),
            .set => |x| {
                try f.query(x.left);
                try f.query(x.right);
            },
            .join => |x| {
                try f.source(x.left);
                try f.source(x.right);
                if (x.on) |on| try f.visit(on);
            },
        }
    }
};

const TextChange = union(enum) {
    /// `start` is as in SQL: from 1, or from the end if it is negative.
    substring: struct { start: i64, length: i64 },
    upper,
    lower,
    trim,
    ltrim,
    rtrim,
    reverse,
    /// So many characters, or all but so many.
    left: i64,
    right: i64,
    replace: struct { from: []const u8, to: []const u8 },
    around: struct { before: []const u8, after: []const u8 },

    const Error = Allocator.Error || error{TooComplex};

    /// Whether the result can be anything but a part of the old text.
    fn makesText(what: *const TextChange) bool {
        return switch (what.*) {
            .substring, .left, .right, .trim, .ltrim, .rtrim => false,
            .upper, .lower, .reverse, .replace, .around => true,
        };
    }

    fn apply(what: *const TextChange, arena: Allocator, item: []const u8) TextChange.Error![]const u8 {
        return switch (what.*) {
            .substring => |x| substring(item, if (x.start < 0) characters(item) + x.start else x.start - 1, x.length),
            .upper => try unicode.map(arena, item, unicode.upper),
            .lower => try unicode.map(arena, item, unicode.lower),
            .trim => std.mem.trim(u8, item, " "),
            .ltrim => std.mem.trimStart(u8, item, " "),
            .rtrim => std.mem.trimEnd(u8, item, " "),
            .around => |x| try std.mem.concat(arena, u8, &.{ x.before, item, x.after }),
            .left => |x| substring(item, 0, if (x >= 0) x else characters(item) + x),
            .right => |x| substring(item, if (x >= 0) characters(item) - x else -x, std.math.maxInt(i32)),
            .replace => |x| try replaced(arena, item, x.from, x.to),
            .reverse => text: {
                const text = try arena.alloc(u8, item.len);
                var i: usize = 0;
                while (i < item.len) {
                    const c, const n = unicode.decode(item[i..]);
                    if (unicode.joins(c)) return error.TooComplex;
                    i += n;
                    @memcpy(text[item.len - i ..][0..n], item[i - n ..][0..n]);
                }
                break :text text;
            },
        };
    }

    fn replaced(arena: Allocator, item: []const u8, from: []const u8, to: []const u8) Allocator.Error![]const u8 {
        if (from.len == 0) return item;
        var at = indexOf(item, 0, from) orelse return item;
        var text: std.ArrayList(u8) = .empty;
        var done: usize = 0;
        while (true) {
            try text.appendSlice(arena, item[done..at]);
            try text.appendSlice(arena, to);
            done = at + from.len;
            at = indexOf(item, done, from) orelse break;
        }
        try text.appendSlice(arena, item[done..]);
        return text.items;
    }
};

const TextPart = union(enum) { text: []const u8, column: usize };

/// How many texts a thread writes at a time. A multiple of 64, so that no two share a word of bits.
const text_rows = 16384;

fn textOfValue(arena: Allocator, t: Type, v: i64) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    (if (t.kind == .double) write.writeFloating(&out.writer, t, vector.asDouble(v)) else write.writeInteger(&out.writer, t, v)) catch return error.OutOfMemory;
    return out.written();
}

const StringTest = union(enum) {
    compare: struct { op: vector.CompareOp, text: []const u8 },
    like: Pattern,
    any: []const []const u8,
    part: struct { where: enum { start, end, contains }, text: []const u8 },

    fn check(t: *const StringTest, item: []const u8) bool {
        switch (t.*) {
            .compare => |c| return holds(c.op, std.mem.order(u8, item, c.text)),
            .like => |pattern| return pattern.matches(item),
            .part => |x| return switch (x.where) {
                .start => std.mem.startsWith(u8, item, x.text),
                .end => std.mem.endsWith(u8, item, x.text),
                .contains => std.mem.find(u8, item, x.text) != null,
            },
            .any => |texts| {
                for (texts) |text| if (std.mem.eql(u8, item, text)) return true;
                return false;
            },
        }
    }
};

fn holds(op: vector.CompareOp, order: std.math.Order) bool {
    return switch (op) {
        .eq => order == .eq,
        .ne => order != .eq,
        .lt => order == .lt,
        .le => order != .gt,
        .gt => order == .gt,
        .ge => order != .lt,
    };
}

fn characterLength(first: u8) usize {
    return std.unicode.utf8ByteSequenceLength(first) catch 1;
}

/// Looks for three bytes of a word in many places at once.
fn indexOf(text: []const u8, start: usize, word: []const u8) ?usize {
    if (word.len == 0) return start;
    if (text.len < start + word.len) return null;
    const places = text.len - word.len + 1; // where the word can start
    var i = start;
    inline for (.{ 32, 8 }) |lanes| {
        while (i < places and places >= lanes) {
            // The last block overlaps the one before.
            const block = @min(i, places - lanes);
            const Bytes = @Vector(lanes, u8);
            const Bits = std.meta.Int(.unsigned, lanes);
            const first_bytes: Bytes = text[block..][0..lanes].*;
            const middle_bytes: Bytes = text[block + word.len / 2 ..][0..lanes].*;
            const last_bytes: Bytes = text[block + word.len - 1 ..][0..lanes].*;
            var found = @as(Bits, @bitCast(first_bytes == @as(Bytes, @splat(word[0])))) &
                @as(Bits, @bitCast(middle_bytes == @as(Bytes, @splat(word[word.len / 2])))) &
                @as(Bits, @bitCast(last_bytes == @as(Bytes, @splat(word[word.len - 1])))) &
                @as(Bits, std.math.maxInt(Bits)) << @intCast(i - block);
            while (found != 0) : (found &= found - 1) {
                const at = block + @ctz(found);
                if (std.mem.eql(u8, text[at..][0..word.len], word)) return at;
            }
            i = block + lanes;
        }
    }
    while (i < places) : (i += 1) {
        if (text[i] == word[0] and std.mem.eql(u8, text[i..][0..word.len], word)) return i;
    }
    return null;
}

test indexOf {
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    var buffer: [90]u8 = undefined;
    for (0..20_000) |_| {
        const text = buffer[0..r.uintAtMost(usize, buffer.len)];
        for (text) |*c| c.* = 'a' + r.uintLessThan(u8, 3);
        var word: [4]u8 = undefined;
        for (&word) |*c| c.* = 'a' + r.uintLessThan(u8, 3);
        const w = word[0..r.intRangeAtMost(usize, 1, 4)];
        const start = r.uintAtMost(usize, text.len);
        try std.testing.expectEqual(std.mem.indexOfPos(u8, text, start, w), indexOf(text, start, w));
    }
}

/// A pattern of LIKE, where `%` stands for any text, and `_` for one character.
const Pattern = struct {
    text: []const u8,
    /// What stands between the `%`, if there is no `_`.
    parts: ?[]const []const u8 = null,

    fn init(arena: Allocator, text: []const u8) Allocator.Error!Pattern {
        if (std.mem.indexOfScalar(u8, text, '_') != null) return .{ .text = text };
        var parts: std.ArrayList([]const u8) = .empty;
        var split = std.mem.splitScalar(u8, text, '%');
        while (split.next()) |part| {
            // Between two others, an empty part says nothing.
            if (part.len == 0 and parts.items.len > 0 and split.peek() != null) continue;
            try parts.append(arena, part);
        }
        return .{ .text = text, .parts = parts.items };
    }

    fn matches(p: Pattern, text: []const u8) bool {
        const parts = p.parts orelse return like(text, p.text);
        const first = parts[0];
        if (parts.len == 1) return std.mem.eql(u8, text, first);
        if (first.len > 0 and !std.mem.startsWith(u8, text, first)) return false;
        var at = first.len;
        for (parts[1 .. parts.len - 1]) |part| at = (indexOf(text, at, part) orelse return false) + part.len;
        const last = parts[parts.len - 1];
        return last.len == 0 or (text.len - at >= last.len and std.mem.endsWith(u8, text, last));
    }
};

test Pattern {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var random: std.Random.DefaultPrng = .init(4);
    const r = random.random();
    for (0..50_000) |_| {
        var text: [8]u8 = undefined;
        for (&text) |*c| c.* = 'a' + r.uintLessThan(u8, 2);
        var pattern: [6]u8 = undefined;
        for (&pattern) |*c| c.* = "ab%%"[r.uintLessThan(usize, 4)];
        const t = text[0..r.uintAtMost(usize, text.len)];
        const p = try arena.allocator().dupe(u8, pattern[0..r.uintAtMost(usize, pattern.len)]);
        try std.testing.expectEqual(like(t, p), (try Pattern.init(arena.allocator(), p)).matches(t));
    }
}

/// Handles every pattern, one character at a time.
fn like(text: []const u8, pattern: []const u8) bool {
    return functions.like(text, pattern, null);
}

/// Some characters. `start` can lie before the text, and the length counts from there.
fn substring(text: []const u8, start: i64, length: i64) []const u8 {
    var from_at = start;
    var n = length;
    if (n < 0) {
        from_at +|= n;
        n = -n;
    }
    if (from_at < 0) {
        n +|= from_at;
        from_at = 0;
    }
    if (n <= 0) return text[0..0];
    const from = skip(text, from_at);
    return text[from .. from + skip(text[from..], n)];
}

/// How many bytes the first characters take.
fn skip(text: []const u8, count: i64) usize {
    var i: usize = 0;
    var left = count;
    while (left > 0 and i < text.len) : (left -= 1) i = @min(i + characterLength(text[i]), text.len);
    return i;
}

/// Every byte that does not continue a character starts one.
fn characters(text: []const u8) i64 {
    var n: i64 = 0;
    for (text) |c| n += @intFromBool(c & 0xc0 != 0x80);
    return n;
}

pub fn conjunctsOf(arena: Allocator, e: *const Expr, list: *std.ArrayList(*const Expr)) Allocator.Error!void {
    if (e.* == .binary and e.binary.op == .@"and") {
        try conjunctsOf(arena, e.binary.left, list);
        try conjunctsOf(arena, e.binary.right, list);
    } else try list.append(arena, e);
}

pub fn operation(arena: Allocator, op: sql.BinaryOp, left: *const Expr, right: *const Expr) Allocator.Error!*const Expr {
    const e = try arena.create(Expr);
    e.* = .{ .binary = .{ .op = op, .left = left, .right = right } };
    return e;
}

/// `(a AND b) OR (a AND c)` as the parts `a` and `b OR c`. Null if the alternatives share nothing.
fn commonParts(arena: Allocator, e: *const Expr) Allocator.Error!?[]const *const Expr {
    var branches: std.ArrayList(*const Expr) = .empty;
    try alternativesOf(arena, e, &branches);
    const lists = try arena.alloc(std.ArrayList(*const Expr), branches.items.len);
    for (lists, branches.items) |*list, branch| {
        list.* = .empty;
        try conjunctsOf(arena, branch, list);
    }
    var parts: std.ArrayList(*const Expr) = .empty;
    for (lists[0].items) |c| {
        for (lists[1..]) |other| {
            if (indexOfExpr(other.items, c) == null) break;
        } else try parts.append(arena, c);
    }
    if (parts.items.len == 0) return null;
    const common = parts.items.len;
    var rest: ?*const Expr = null;
    for (lists) |list| {
        var branch: ?*const Expr = null;
        for (list.items) |c| if (indexOfExpr(parts.items[0..common], c) == null) {
            branch = if (branch) |x| try operation(arena, .@"and", x, c) else c;
        };
        // Nothing more is asked here, so the others do not matter.
        const own = branch orelse return parts.items;
        rest = if (rest) |x| try operation(arena, .@"or", x, own) else own;
    }
    try parts.append(arena, rest.?);
    return parts.items;
}

fn indexOfExpr(list: []const *const Expr, e: *const Expr) ?usize {
    for (list, 0..) |x, i| if (sql.equal(x, e)) return i;
    return null;
}

fn alternativesOf(arena: Allocator, e: *const Expr, list: *std.ArrayList(*const Expr)) Allocator.Error!void {
    if (e.* == .binary and e.binary.op == .@"or") {
        try alternativesOf(arena, e.binary.left, list);
        try alternativesOf(arena, e.binary.right, list);
    } else try list.append(arena, e);
}

pub fn hasQuery(e: *const Expr) bool {
    var finder: struct {
        found: bool = false,
        fn visit(s: *@This(), x: *const Expr) Error!void {
            switch (x.*) {
                .exists, .scalar, .in_query => s.found = true,
                else => try walk(x, s, visit),
            }
        }
    } = .{};
    finder.visit(e) catch {};
    return finder.found;
}

fn hasCount(e: *const Expr) bool {
    var finder: struct {
        found: bool = false,
        fn visit(s: *@This(), x: *const Expr) Error!void {
            if (x.* == .aggregate and x.aggregate.func == .count) s.found = true;
            try walk(x, s, visit);
        }
    } = .{};
    finder.visit(e) catch {};
    return finder.found;
}

fn namedItem(items: []const sql.SelectItem, name: []const u8) ?*const Expr {
    for (items) |item| if (item == .expr and item.expr.named and std.ascii.eqlIgnoreCase(item.expr.name, name)) return item.expr.expr;
    return null;
}

/// Everything after FROM.
/// The columns that `*` stands for.
fn starItems(block: *Block, only: ?[]const u8, items: *std.ArrayList(sql.SelectItem)) Error!void {
    const arena = block.e.arena;
    for (block.relations.items, 0..) |r, relation| {
        if (!r.visible or (only != null and !std.ascii.eqlIgnoreCase(only.?, r.name))) continue;
        for (r.table.columns, 0..) |c, at| {
            if (c.name.ptr == hidden_name.ptr) continue;
            // Not by name, since two columns can have the same.
            const column = try arena.create(Expr);
            column.* = .{ .place = .{ .relation = relation, .column = at } };
            if (only == null) {
                const place: Block.Place = .{ .relation = relation, .column = at };
                const hidden = for (block.merged.items) |m| {
                    if (std.meta.eql(m.hidden, place)) break true;
                    if (m.name.len > 0 and std.meta.eql(m.shown, place)) column.* = .{ .column = .{ .name = m.name } };
                } else false;
                if (hidden) continue;
            }
            try items.append(arena, .{ .expr = .{ .expr = column, .name = c.name, .named = false } });
        }
    }
}

/// unnest of a struct gives a column for each field, and with a depth it goes into lists of lists.
fn unpackItems(block: *Block, items: *std.ArrayList(sql.SelectItem)) Error!void {
    for (items.items) |item| {
        if (item == .expr and sql.isUnnest(item.expr.expr)) break;
    } else return;
    var out: std.ArrayList(sql.SelectItem) = .empty;
    for (items.items) |item| {
        if (item != .expr or !sql.isUnnest(item.expr.expr) or item.expr.expr.call.args.len == 0) {
            try out.append(block.e.arena, item);
            continue;
        }
        const args = item.expr.expr.call.args;
        // Aggregates get their types later.
        const t: Type = if (hasAggregate(args[0]) or hasWindow(args[0])) .{ .kind = .bigint, .bits = 0 } else block.typeOrUnknown(try block.value(args[0]));
        const depth = if (args.len > 1) args[1].number.value else 1;
        try unpacked(block.e, item, args[0], t, depth, &out);
    }
    items.* = out;
}

fn unpacked(e: *Engine, item: sql.SelectItem, given: *const Expr, given_type: Type, given_depth: i64, out: *std.ArrayList(sql.SelectItem)) Error!void {
    var t = given_type;
    var depth = given_depth;
    var of = given;
    if (t.is(.list)) {
        while (depth > 1 and nesting.elementOf(t).is(.list)) : (depth -= 1) {
            of = try e.node_(.{ .call = .{ .name = "flatten", .args = try e.arena.dupe(*const Expr, &.{of}) } });
            t = nesting.elementOf(t);
        }
        of = try e.node_(.{ .call = .{ .name = "unnest", .args = try e.arena.dupe(*const Expr, &.{of}) } });
        t = nesting.elementOf(t);
        depth -= 1;
    } else if (!t.is(.record)) {
        of = try e.node_(.{ .call = .{ .name = "unnest", .args = try e.arena.dupe(*const Expr, &.{of}) } });
        depth = 0;
    }
    if (depth < 1 or !t.is(.record)) {
        var one = item;
        one.expr.expr = of;
        return out.append(e.arena, one);
    }
    const parts = t.parts.?;
    for (parts.types, 0..) |x, i| {
        const name = if (parts.names.len > 0) parts.names[i] else try std.fmt.allocPrint(e.arena, "element{d}", .{i + 1});
        const key = if (parts.names.len > 0) try e.node_(.{ .string = name }) else try e.node_(.{ .number = .{ .value = @intCast(i + 1), .scale = 0 } });
        const field = try e.node_(.{ .call = .{ .name = "struct_extract", .args = try e.arena.dupe(*const Expr, &.{ of, key }) } });
        const own: sql.SelectItem = .{ .expr = .{ .expr = field, .name = name, .named = false } };
        if (x.is(.record) and depth > 1) try unpacked(e, own, field, x, depth - 1, out) else try out.append(e.arena, own);
    }
}

/// `s.*` for the column `s`, which is a struct.
fn fieldItems(block: *Block, name: []const u8, items: *std.ArrayList(sql.SelectItem)) Error!void {
    const e = block.e;
    const column = try e.node_(.{ .column = .{ .name = name } });
    const place = try block.resolve(column.column) orelse return;
    const t = block.relations.items[place.relation].table.columns[place.column].type;
    if (!t.is(.record)) return;
    for (t.parts.?.names) |field| try items.append(e.arena, .{ .expr = .{
        .expr = try e.node_(.{ .call = .{ .name = "struct_extract", .args = try e.arena.dupe(*const Expr, &.{ column, try e.node_(.{ .string = field }) }) } }),
        .name = field,
        .named = false,
    } });
}

/// An expression for each column that COLUMNS or a changed `*` finds.
fn eachColumn(block: *Block, x: @FieldType(sql.SelectItem, "each"), items: *std.ArrayList(sql.SelectItem)) Error!void {
    const e = block.e;
    const arena = e.arena;
    const star = x.star;
    var all: std.ArrayList(sql.SelectItem) = .empty;
    try starItems(block, star.table, &all);
    for (star.exclude) |name| for (all.items) |item| {
        if (std.ascii.eqlIgnoreCase(item.expr.name, name)) break;
    } else return e.diag.failAt(name, "there is no column {s} to exclude", .{name});
    for (star.replace) |r| for (all.items) |item| {
        if (std.ascii.eqlIgnoreCase(item.expr.name, r.name)) break;
    } else return e.diag.failAt(r.name, "there is no column {s} to replace", .{r.name});
    var searcher: ?regex.Searcher = null;
    if (star.pattern) |p| {
        const text = block.textOf(try block.value(p)) orelse return e.diag.fail("COLUMNS needs a constant pattern", .{});
        const compiled = regex.Regex.init(arena, text, .{ .dot_all = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadPattern => return e.diag.fail("the regular expression of COLUMNS has an error", .{}),
        };
        searcher = try .init(arena, compiled);
    }
    const before = items.items.len;
    for (all.items) |item| {
        var name = item.expr.name;
        const left_out = for (star.exclude) |n| {
            if (std.ascii.eqlIgnoreCase(n, name)) break true;
        } else false;
        if (left_out) continue;
        if (searcher) |*s| if (!s.matches(name, 0)) continue;
        if (star.lambda) |l| {
            const b = try e.blockOf(&.{ .name = "", .columns = &.{}, .rows = 1 });
            var fill: Filler = .{ .arena = arena, .name = l.name, .by = try e.node_(.{ .string = name }) };
            const q = try arena.create(sql.Select);
            q.* = .{ .items = try arena.dupe(sql.SelectItem, &.{.{ .expr = .{ .expr = try fill.copy(*const Expr, l.condition), .name = "", .named = false } }}) };
            const cell = run.cellOf(&(try e.query(q, null, b)).columns[0], 0);
            if (cell == .null or cell.integer == 0) continue;
        }
        var column = item.expr.expr;
        for (star.replace) |r| if (std.ascii.eqlIgnoreCase(r.name, name)) {
            column = r.expr;
        };
        for (star.rename) |r| if (std.ascii.eqlIgnoreCase(r.from, name)) {
            name = r.to;
        };
        var fill: Filler = .{ .arena = arena, .name = null, .by = column };
        const simple = std.meta.activeTag(x.expr.*) == .columns;
        try items.append(arena, .{ .expr = .{ .expr = if (simple) column else try fill.copy(*const Expr, x.expr), .name = x.name orelse name, .named = x.name != null } });
    }
    if (items.items.len == before and !star.optional) return e.diag.fail("no column is left", .{});
}

fn hasStar(e: *const Expr) bool {
    var finder: struct {
        found: bool = false,
        fn visit(s: *@This(), x: *const Expr) Error!void {
            if (std.meta.activeTag(x.*) == .columns) s.found = true else try walk(x, s, visit);
        }
    } = .{};
    finder.visit(e) catch {};
    return finder.found;
}

fn starOf(e: *const Expr) ?*const sql.SelectItem.Star {
    const Finder = struct {
        star: ?*const sql.SelectItem.Star = null,
        fn visit(s: *@This(), x: *const Expr) Error!void {
            if (x.* == .columns) s.star = x.columns else try walk(x, s, visit);
        }
    };
    var finder: Finder = .{};
    finder.visit(e) catch {};
    return finder.star;
}

/// COLUMNS in a condition becomes the same condition for each column, joined by AND.
fn expandStar(block: *Block, e: *const Expr) Error!*const Expr {
    const star = starOf(e) orelse return e;
    var items: std.ArrayList(sql.SelectItem) = .empty;
    try eachColumn(block, .{ .expr = e, .star = star.* }, &items);
    var all: ?*const Expr = null;
    for (items.items) |item| all = if (all) |before| try operation(block.e.arena, .@"and", before, item.expr.expr) else item.expr.expr;
    return all orelse e;
}

fn expandStarList(block: *Block, keys: []const *const Expr) Error![]const *const Expr {
    var out: std.ArrayList(*const Expr) = .empty;
    for (keys) |key| {
        if (starOf(key)) |star| {
            var items: std.ArrayList(sql.SelectItem) = .empty;
            try eachColumn(block, .{ .expr = key, .star = star.* }, &items);
            for (items.items) |item| try out.append(block.e.arena, item.expr.expr);
        } else try out.append(block.e.arena, key);
    }
    return out.items;
}

fn expandStarOrder(block: *Block, keys: []const sql.OrderItem) Error![]const sql.OrderItem {
    var out: std.ArrayList(sql.OrderItem) = .empty;
    for (keys) |key| {
        if (starOf(key.expr)) |star| {
            var items: std.ArrayList(sql.SelectItem) = .empty;
            try eachColumn(block, .{ .expr = key.expr, .star = star.* }, &items);
            for (items.items) |item| {
                var one = key;
                one.expr = item.expr.expr;
                try out.append(block.e.arena, one);
            }
        } else try out.append(block.e.arena, key);
    }
    return out.items;
}

/// Copies an expression with something in the place of a name, or of COLUMNS. Subqueries stay.
const Filler = struct {
    arena: Allocator,
    name: ?[]const u8,
    by: *const Expr,

    fn copy(f: *Filler, comptime T: type, v: T) Allocator.Error!T {
        if (T == *const Expr) {
            if (f.name) |name| {
                if (v.* == .column and v.column.table == null and std.ascii.eqlIgnoreCase(v.column.name, name)) return f.by;
            } else if (std.meta.activeTag(v.*) == .columns) return f.by;
        }
        switch (@typeInfo(T)) {
            .pointer => |p| {
                if (p.child == u8 or p.child == sql.Select) return v;
                if (p.size == .one) {
                    const to = try f.arena.create(p.child);
                    to.* = try f.copy(p.child, v.*);
                    return to;
                }
                const list = try f.arena.alloc(p.child, v.len);
                for (list, v) |*to, from| to.* = try f.copy(p.child, from);
                return list;
            },
            .optional => |o| return if (v) |x| try f.copy(o.child, x) else null,
            .@"struct" => |st| {
                var result: T = v;
                inline for (st.fields) |field| @field(result, field.name) = try f.copy(field.type, @field(v, field.name));
                return result;
            },
            .@"union" => switch (v) {
                inline else => |x, tag| return @unionInit(T, @tagName(tag), try f.copy(@TypeOf(x), x)),
            },
            else => return v,
        }
    }
};

/// Runs a query with `unnest` in its list: first without it, and then with a row for each element.
const Exploding = struct {
    e: *Engine,
    /// What the query computes before that.
    items: std.ArrayList(sql.SelectItem) = .empty,
    is_list: std.ArrayList(bool) = .empty,
    /// For each item that was given, how it is made of them.
    made: std.ArrayList(*const Expr) = .empty,

    fn add(x: *Exploding, item: sql.SelectItem) Error!void {
        try x.made.append(x.e.arena, try x.replaced(item.expr.expr));
    }

    fn column(x: *Exploding, e: *const Expr, is_list: bool) Error!*const Expr {
        const i = for (x.items.items, x.is_list.items, 0..) |have, l, i| {
            if (l == is_list and sql.equal(have.expr.expr, e)) break i;
        } else new: {
            try x.items.append(x.e.arena, .{ .expr = .{ .expr = e, .name = "", .named = false } });
            try x.is_list.append(x.e.arena, is_list);
            break :new x.items.items.len - 1;
        };
        return x.e.node_(.{ .place = .{ .relation = 0, .column = i } });
    }

    fn replaced(x: *Exploding, e: *const Expr) Error!*const Expr {
        if (sql.isUnnest(e)) {
            if (e.call.args.len != 1) return x.e.diag.fail("unnest takes one list", .{});
            if (sql.hasUnnest(e.call.args[0])) return x.e.diag.fail("unnest inside of unnest is not supported yet", .{});
            return x.column(e.call.args[0], true);
        }
        if (!sql.hasUnnest(e)) return if (isConstant(e)) e else x.column(e, false);
        const new = switch (e.*) {
            .binary => |y| Expr{ .binary = .{ .op = y.op, .left = try x.replaced(y.left), .right = try x.replaced(y.right) } },
            .cast => |y| Expr{ .cast = .{ .value = try x.replaced(y.value), .type = y.type, .strict = y.strict } },
            .not => |y| Expr{ .not = try x.replaced(y) },
            .is_null => |y| Expr{ .is_null = try x.replaced(y) },
            .call => |y| call: {
                const args = try x.e.arena.alloc(*const Expr, y.args.len);
                for (args, y.args) |*to, arg| to.* = try x.replaced(arg);
                break :call Expr{ .call = .{ .name = y.name, .args = args } };
            },
            else => return x.e.diag.fail("unnest inside of such an expression is not supported yet", .{}),
        };
        return x.e.node_(new);
    }

    fn finish(x: *Exploding, t: *const Table, shown: []const sql.SelectItem) Error!*const Table {
        const arena = x.e.arena;
        const rows = try explode(x.e, t, x.is_list.items);
        const b = try x.e.blockOf(rows);
        const nodes = try arena.alloc(NodeIndex, shown.len);
        const names = try arena.alloc([]const u8, shown.len);
        for (nodes, names, x.made.items, shown) |*node, *name, e, item| {
            node.* = try b.value(e);
            name.* = item.expr.name;
        }
        return b.collect(nodes, names);
    }
};

/// A table in which some columns have the elements of their lists. The other columns repeat their
/// value, and a list that is shorter than another one of its row ends with NULLs.
fn explode(e: *Engine, t: *const Table, is_list: []const bool) Error!*const Table {
    const arena = e.arena;
    const elements = try arena.alloc([]const []const boxed.Cell, t.columns.len);
    const counts = try arena.alloc(usize, t.rows);
    @memset(counts, 0);
    for (elements, t.columns, is_list) |*to, *c, l| {
        to.* = &.{};
        if (!l) continue;
        if (!c.type.is(.list) and !allNulls(c, t.rows)) return e.diag.fail("unnest of {s} is not supported", .{c.type.word()});
        try e.fetch(c, t.rows);
        const all = try arena.alloc([]const boxed.Cell, t.rows);
        for (all, counts, 0..) |*cells, *n, row| {
            cells.* = &.{};
            if (!c.type.is(.list) or (c.valid != null and !table.getBit(c.valid.?, row))) continue;
            const code: usize = switch (c.values) {
                inline else => |items| @intCast(items[row]),
            };
            cells.* = try boxed.elementsOf(arena, c.type, c.strings.?.items[code]);
            n.* = @max(n.*, cells.len);
        }
        to.* = all;
    }
    var total: usize = 0;
    for (counts) |n| total += n;
    if (total >= vector.absent) return error.OutOfMemory;
    const ids = try arena.alloc(u32, total);
    var at: usize = 0;
    for (counts, 0..) |n, row| {
        @memset(ids[at..][0..n], @intCast(row));
        at += n;
    }
    // The numbers that `gather` adds are of use to those who join.
    const others = try e.gather(t, ids, true);
    const result = try arena.create(Table);
    result.* = .{ .name = "", .columns = try arena.dupe(table.Column, others.columns), .rows = total };
    const last = &result.columns[t.columns.len];
    last.values = .{ .w64 = try arena.alloc(i64, total) };
    for (last.values.w64, ids) |*to, id| to.* = id;
    last.min = 0;
    last.max = @intCast(t.rows);
    for (result.columns[0..t.columns.len], t.columns, elements, is_list) |*to, c, all, l| {
        if (!l) continue;
        const cells = try arena.alloc(boxed.Cell, total);
        at = 0;
        for (counts, all) |n, own| {
            @memcpy(cells[at..][0..own.len], own);
            @memset(cells[at + own.len ..][0 .. n - own.len], .null);
            at += n;
        }
        to.* = try columnOf(arena, nesting.elementOf(c.type), cells);
        to.name = c.name;
    }
    return result;
}

fn allNulls(c: *const table.Column, rows: usize) bool {
    const valid = c.valid orelse return rows == 0;
    for (0..rows) |i| if (table.getBit(valid, i)) return false;
    return true;
}

fn columnOf(arena: Allocator, given: Type, cells: []const boxed.Cell) Error!table.Column {
    const t: Type = if (given.isUnknown()) .{ .kind = .bigint } else given;
    var c: table.Column = .{ .name = "", .type = t };
    const values = try arena.alloc(i64, cells.len);
    const valid = try arena.alloc(u64, table.bitWords(cells.len));
    @memset(valid, std.math.maxInt(u64));
    const texts = try arena.alloc([]const u8, if (t.kind == .varchar) cells.len else 0);
    var nulls = false;
    for (cells, values, 0..) |cell, *v, i| {
        v.* = 0;
        if (texts.len > 0) {
            texts[i] = "";
            v.* = @intCast(i);
        }
        switch (cell) {
            .null => {
                nulls = true;
                table.clearBit(valid, i);
            },
            .int => |x| v.* = x,
            .bytes => |x| texts[i] = x,
        }
    }
    if (cells.len > 0) c.min, c.max = std.mem.minMax(i64, values);
    c.values = .{ .w64 = values };
    if (nulls) c.valid = valid;
    if (t.kind == .varchar) {
        const strings = try arena.create(Strings);
        const equal = try arena.create(table.Equal);
        equal.* = .unknown;
        strings.* = .{ .items = if (texts.len > 0) texts else &.{""}, .repeats = equal, .temporary = true };
        c.strings = strings;
    }
    return c;
}

/// The bits of the integer type that a column was declared with. Queries compute with 64.
fn widthOf(block: *Block, e: *const Expr) Error!u8 {
    const place: ?Block.Place = switch (e.*) {
        .column => |c| try block.resolve(c),
        .place => |p| .{ .relation = p.relation, .column = p.column },
        .cast => |x| return if (x.type.kind == .bigint) x.type.bits else 64,
        .number => |n| return if (n.scale == 0 and std.math.cast(i32, n.value) != null) 32 else 64,
        else => null,
    };
    const p = place orelse return 64;
    return block.relations.items[p.relation].table.columns[p.column].declared;
}

fn finish(e: *Engine, b: *const Block, given: *const sql.Select) Error!*const Table {
    const arena = e.arena;
    var q = try e.limited(given, b.names);
    const block = @constCast(b);
    const everything = for (q.items) |item| {
        if (item != .expr) break true;
    } else for (block.on.items) |on| {
        if (hasQuery(on) or buildsText(on)) break true;
    } else false;
    if (!everything) {
        var later: References = .{ .block = block };
        const rest: sql.Select = .{ .items = q.items, .group_by = q.group_by, .having = q.having, .qualify = q.qualify, .order_by = q.order_by };
        try later.query(&rest);
        if (q.where) |w| {
            var conditions: std.ArrayList(*const Expr) = .empty;
            try conjunctsOf(arena, w, &conditions);
            for (conditions.items) |c| if (hasQuery(c) or buildsText(c)) try later.visit(c);
        }
        // What was joined before for another subquery is there already.
        block.referenced = later.set | block.settled_set;
        for (block.relations.items, 0..) |r, i| if (!r.visible) {
            block.referenced |= single(i);
        };
    }
    for (block.on.items) |on| try block.addWhere(on);
    block.items = q.items;
    if (q.where) |w| {
        if (hasWindow(w)) return e.diag.fail("a window function is not allowed in WHERE", .{});
        if (hasAggregate(w)) return e.diag.fail("an aggregate is not allowed in WHERE", .{});
        try block.addWhere(try expandStar(block, w));
    }

    // `*` becomes the columns it stands for.
    var items: std.ArrayList(sql.SelectItem) = .empty;
    for (q.items) |item| switch (item) {
        .expr => try items.append(arena, item),
        .star => |only| {
            const before = items.items.len;
            try starItems(block, only, &items);
            if (items.items.len == before) if (only) |name| try fieldItems(block, name, &items);
            if (items.items.len == before) return e.diag.fail("there are no columns for *", .{});
        },
        .each => |x| try eachColumn(block, x, &items),
    };

    if (q.group_all) {
        var keys: std.ArrayList(*const Expr) = .empty;
        for (items.items) |item| if (!hasAggregate(item.expr.expr)) try keys.append(arena, item.expr.expr);
        const all = try arena.create(sql.Select);
        all.* = q.*;
        all.group_by = keys.items;
        q = all;
    } else if (q.group_by.len > 0) {
        const all = try arena.create(sql.Select);
        all.* = q.*;
        all.group_by = try expandStarList(block, q.group_by);
        q = all;
    }
    if (q.having) |h| {
        const all = try arena.create(sql.Select);
        all.* = q.*;
        all.having = try expandStar(block, h);
        q = all;
    }
    if (q.qualify) |x| {
        const all = try arena.create(sql.Select);
        all.* = q.*;
        all.qualify = try expandStar(block, x);
        q = all;
    }

    // ORDER BY can name a column of the result, count it, or be an expression.
    try unpackItems(block, &items);
    const visible = items.items.len;
    if (q.order_by.len > 0) {
        const all = try arena.create(sql.Select);
        all.* = q.*;
        all.order_by = try expandStarOrder(block, q.order_by);
        q = all;
    }
    if (q.order_by.len == 1 and q.order_by[0].all) {
        const keys = try arena.alloc(sql.OrderItem, visible);
        for (keys, 1..) |*k, n| {
            k.* = q.order_by[0];
            k.all = false;
            k.expr = try e.node_(.{ .number = .{ .value = @intCast(n), .scale = 0 } });
        }
        const all = try arena.create(sql.Select);
        all.* = q.*;
        all.order_by = keys;
        q = all;
    }
    const order = try arena.alloc(run.OrderKey, q.order_by.len);
    for (q.order_by, order) |o, *key| {
        if (o.all) return e.diag.fail("ORDER BY ALL must be the only one", .{});
        const index: usize = find: {
            if (o.expr.* == .number and o.expr.number.scale == 0) {
                const n = o.expr.number.value;
                if (n < 1 or n > visible) return e.diag.fail("ORDER BY {d} is out of range", .{n});
                break :find @intCast(n - 1);
            }
            if (o.expr.* == .column and o.expr.column.table == null) for (items.items[0..visible], 0..) |item, i|
                if (std.ascii.eqlIgnoreCase(item.expr.name, o.expr.column.name)) break :find i;
            for (items.items, 0..) |item, i| if (sql.equal(item.expr.expr, o.expr)) break :find i;
            if (q.distinct) return e.diag.fail("with DISTINCT, ORDER BY must be in the SELECT list", .{});
            try items.append(arena, .{ .expr = .{ .expr = o.expr, .name = "", .named = false } });
            break :find items.items.len - 1;
        };
        key.* = .{ .column = index, .descending = o.descending, .nulls_first = o.nulls_first };
    }

    const explodes = for (items.items) |item| {
        if (sql.hasUnnest(item.expr.expr)) break true;
    } else false;
    const shown = items.items;
    var exploding: Exploding = .{ .e = e };
    if (explodes) {
        // Windows and QUALIFY see the rows from before.
        if (q.qualify) |x| if (sql.hasUnnest(x)) return e.diag.fail("unnest inside of QUALIFY is not supported yet", .{});
        for (shown) |item| try exploding.add(item);
        items = .empty;
        try items.appendSlice(arena, exploding.items.items);
        const all = try arena.create(sql.Select);
        all.* = q.*;
        all.distinct = false;
        all.limit = null;
        all.percent = null;
        all.offset = 0;
        q = all;
    }
    const directions: []const run.OrderKey = if (explodes) &.{} else order;

    var grouped = q.group_by.len > 0 or q.sets != null or q.having != null or (q.qualify != null and hasAggregate(q.qualify.?));
    for (items.items) |item| grouped = grouped or hasAggregate(item.expr.expr);
    const names = try arena.alloc([]const u8, items.items.len);
    for (names, items.items) |*name, item| name.* = item.expr.name;
    const nodes = try arena.alloc(NodeIndex, items.items.len);
    var result: *const Table = undefined;
    if (grouped) {
        result = try group(e, block, q, items.items, directions, nodes, names);
    } else {
        for (nodes, items.items) |*node, item| node.* = try block.value(item.expr.expr);
        if (q.qualify) |x| try block.addQualify(x);
        if (q.distinct and nodes.len <= run.max_keys) {
            result = try e.rename(try grouped_(e, block, nodes, &.{}, &.{}, null, &.{}), names);
        } else result = try block.collect(nodes, names);
    }
    if (explodes) {
        result = try exploding.finish(result, shown);
        items = .empty;
        try items.appendSlice(arena, shown);
        q = given;
    }
    if (q.distinct and (explodes or grouped or nodes.len > run.max_keys)) result = try distinct(e, result);
    const limit: ?usize = if (q.percent) |p| @intFromFloat(@as(f64, @floatFromInt(result.rows)) * p / 100) else q.limit;
    if (order.len > 0 or limit != null or q.offset > 0) result = try run.sort(e.gpa, arena, result, order, q.offset, limit, e.pool);
    for (@constCast(result.columns)[0..visible], items.items[0..visible]) |*c, item| c.declared = try widthOf(block, item.expr.expr);
    if (visible < items.items.len) {
        const less = try arena.create(Table);
        less.* = .{ .name = "", .columns = result.columns[0..visible], .rows = result.rows };
        return less;
    }
    return result;
}

fn group(
    e: *Engine,
    block: *Block,
    q: *const sql.Select,
    items: []const sql.SelectItem,
    order: []const run.OrderKey,
    nodes: []NodeIndex,
    names: []const []const u8,
) Error!*const Table {
    const arena = e.arena;
    var g: Grouping = .{ .block = block, .items = items };
    const places = try arena.alloc(usize, q.group_by.len);
    for (q.group_by, places) |key, *place| {
        var expr = key;
        if (key.* == .number and key.number.scale == 0) {
            const n = key.number.value;
            if (n < 1 or n > items.len) return e.diag.fail("GROUP BY {d} is out of range", .{n});
            expr = items[@intCast(n - 1)].expr.expr;
        } else if (key.* == .column and key.column.table == null and try block.resolve(key.column) == null)
            expr = namedItem(items, key.column.name) orelse key;
        if (hasAggregate(expr)) return e.diag.fail("an aggregate is not allowed in GROUP BY", .{});
        const node = try block.value(expr);
        try g.key(node);
        place.* = std.mem.indexOfScalar(NodeIndex, g.keys.items, node).?;
    }
    if (g.keys.items.len > run.max_keys) return e.diag.fail("GROUP BY supports up to {d} columns", .{run.max_keys});
    if (q.sets) |sets| {
        const own = try arena.alloc(Set, sets.len);
        for (own, sets) |*to, set| {
            to.* = 0;
            for (places, 0..) |place, i| if (set >> @intCast(i) & 1 != 0) {
                to.* |= single(place);
            };
        }
        g.sets = own;
    }
    for (items) |item| try g.collect(item.expr.expr);
    if (q.having) |h| try g.collect(h);
    if (q.qualify) |x| try g.collect(x);

    // If the order follows from keys and aggregates, only the first groups are needed.
    var early: std.ArrayList(run.OrderKey) = .empty;
    const windows = q.qualify != null or for (items) |item| {
        if (hasWindow(item.expr.expr)) break true;
    } else false;
    const limited = q.limit != null and q.sets == null and q.having == null and !q.distinct and !windows and for (order) |key| {
        const expr = items[key.column].expr.expr;
        const column = if (expr.* == .aggregate)
            g.keys.items.len + try g.aggregate(expr)
        else if (hasAggregate(expr) or hasQuery(expr))
            break false
        else
            std.mem.indexOfScalar(NodeIndex, g.keys.items, try block.value(expr)) orelse break false;
        try early.append(arena, .{ .column = column, .descending = key.descending, .nulls_first = key.nulls_first });
    } else true;
    // Groups that HAVING drops for sure do not need to be written.
    var having: std.ArrayList(run.Having) = .empty;
    if (q.having) |h| {
        var conditions: std.ArrayList(*const Expr) = .empty;
        try conjunctsOf(arena, h, &conditions);
        for (conditions.items) |c| {
            if (c.* != .binary or c.binary.left.* != .aggregate or c.binary.right.* != .number) continue;
            const a = c.binary.left.aggregate;
            if (a.func == .avg or a.func.isSpread() or a.func == .other) continue;
            const op = std.meta.stringToEnum(vector.CompareOp, @tagName(c.binary.op)) orelse continue;
            if (a.func != .count and !Block.isNumber(block.at(try block.value(a.arg.?)).type)) continue;
            const number = c.binary.right.number;
            try having.append(arena, .{ .column = g.keys.items.len + try g.aggregate(c.binary.left), .op = op, .value = number.value, .scale = number.scale });
        }
    }
    const t = if (q.sets != null)
        try groupSets(e, block, &g)
    else
        try groups(e, block, &g, early.items, if (limited) q.limit.? +| q.offset else null, having.items);

    const after = try arena.create(Block);
    after.* = .{ .e = e, .names = block.names, .grouping = &g, .outer = block.outer };
    _ = try after.addRelation(.{ .name = "", .table = t, .kind = .inner });
    const aggregates = g.aggregates.items.len;
    if (q.having) |h| try after.addWhere(h);
    for (nodes, items) |*node, item| node.* = try after.value(item.expr.expr);
    if (q.qualify) |x| {
        after.items = items;
        try after.addQualify(x);
    }
    if (g.aggregates.items.len != aggregates) return e.diag.fail("this aggregate is not supported here", .{});
    return after.collect(nodes, names);
}

/// Groups the rows of a block: a table of the keys, then the aggregates.
fn groups(e: *Engine, block: *Block, g: *Grouping, order: []const run.OrderKey, limit: ?usize, having: []const run.Having) Error!*const Table {
    const arena = e.arena;
    for (g.aggregates.items) |a| if (a.func == .other) return separately(e, block, g);
    const distinct_arg: ?NodeIndex = for (g.aggregates.items) |a| {
        if (a.distinct) break a.arg;
    } else null;
    if (distinct_arg) |arg| {
        for (g.aggregates.items) |a| if (!a.distinct or a.arg != arg) return separately(e, block, g);
        // First without repeated values, and then the groups.
        const keys = try arena.alloc(NodeIndex, g.keys.items.len + 1);
        @memcpy(keys[0..g.keys.items.len], g.keys.items);
        keys[g.keys.items.len] = arg;
        const once = try grouped_(e, block, keys, &.{}, &.{}, null, &.{});
        const next = try arena.create(Block);
        next.* = .{ .e = e, .names = null, .outer = block.outer };
        _ = try next.addRelation(.{ .name = "", .table = once, .kind = .inner });
        const outer = try arena.alloc(NodeIndex, g.keys.items.len);
        for (outer, 0..) |*k, i| k.* = try next.columnNode(0, i);
        const list = try arena.dupe(Grouping.Item, g.aggregates.items);
        for (list) |*a| a.* = .{ .func = a.func, .arg = try next.columnNode(0, outer.len), .distinct = false };
        return grouped_(e, next, outer, list, order, limit, having);
    }
    if (try groupEarly(e, block, g)) |early| return grouped_(e, early.block, g.keys.items, early.aggregates, order, limit, having);
    return grouped_(e, block, g.keys.items, g.aggregates.items, order, limit, having);
}

/// Groups by several sets of keys. Small sets are made from the groups of a larger one, if there is
/// one that has all their keys. The last column of the result is the number of the set.
fn groupSets(e: *Engine, block: *Block, g: *Grouping) Error!*const Table {
    const arena = e.arena;
    const keys = g.keys.items.len;
    // What the groups of groups are made of.
    var items: std.ArrayList(Grouping.Item) = .empty;
    const Source = struct { first: usize, count: ?usize = null };
    const sources = try arena.alloc(Source, g.aggregates.items.len);
    const whole = for (g.aggregates.items, sources) |a, *source| {
        if (a.distinct or a.func.isSpread() or a.func == .other) break false;
        if (a.func != .avg) {
            source.* = .{ .first = try itemOf(arena, &items, a) };
            continue;
        }
        const n = block.at(a.arg.?);
        if (!Block.isNumber(n.type) and n.type.kind != .double and n.op != .null) return e.diag.fail("avg of {s} is not supported", .{n.type.word()});
        // An average exists even if the sum does not fit in 64 bits.
        const large = @as(u128, @max(@abs(n.min), @abs(n.max))) << 36 > std.math.maxInt(i64);
        source.* = .{
            .first = try itemOf(arena, &items, .{ .func = .sum, .arg = if (large) try block.toDouble(a.arg.?) else a.arg, .distinct = false }),
            .count = try itemOf(arena, &items, .{ .func = .count, .arg = a.arg, .distinct = false }),
        };
    } else true;

    const order = try arena.alloc(usize, g.sets.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, g.sets, struct {
        fn f(sets: []const Set, x: usize, y: usize) bool {
            return @popCount(sets[x]) > @popCount(sets[y]);
        }
    }.f);
    const parts = try arena.alloc(*const Table, g.sets.len);
    for (order, 0..) |i, at| {
        const set = g.sets[i];
        var from: ?usize = null;
        if (whole) for (order[0..at]) |other| {
            if (set & ~g.sets[other] == 0 and (from == null or parts[other].rows < parts[from.?].rows)) from = other;
        };
        if (from) |f| if (g.sets[f] == set) {
            parts[i] = parts[f];
            continue;
        };
        const own = try arena.alloc(NodeIndex, @popCount(set));
        var rest = set;
        if (from) |f| {
            const larger = try e.blockOf(parts[f]);
            for (own) |*k| {
                k.* = try larger.columnNode(0, @popCount(g.sets[f] & (rest & -%rest) - 1));
                rest &= rest - 1;
            }
            const again = try arena.dupe(Grouping.Item, items.items);
            for (again, @popCount(g.sets[f])..) |*a, column|
                a.* = .{ .func = if (a.func == .count) .sum else a.func, .arg = try larger.columnNode(0, column), .distinct = false };
            parts[i] = try grouped_(e, larger, own, again, &.{}, null, &.{});
            continue;
        }
        for (own) |*k| {
            k.* = g.keys.items[@ctz(rest)];
            rest &= rest - 1;
        }
        // The same rows are read more than once, unless all other sets come from this one.
        const once = whole and at == 0 and for (g.sets) |other| {
            if (other & ~set != 0) break false;
        } else true;
        if (g.sets.len > 1 and !once) try block.settle(true);
        block.busy = false;
        var part: Grouping = .{ .block = block, .items = g.items };
        try part.keys.appendSlice(arena, own);
        try part.aggregates.appendSlice(arena, if (whole) items.items else g.aggregates.items);
        parts[i] = try groups(e, block, &part, &.{}, null, &.{});
    }

    // Every part gets all columns, where keys that it does not have are missing.
    const columns = try arena.alloc([]?table.Column, keys + sources.len);
    for (columns) |*c| c.* = try arena.alloc(?table.Column, parts.len);
    for (parts, g.sets, 0..) |t, set, i| {
        const own = @popCount(set);
        for (columns[0..keys], 0..) |c, k| c[i] = if (set >> @intCast(k) & 1 != 0) t.columns[@popCount(set & single(k) - 1)] else null;
        const b = try e.blockOf(t);
        const nodes = try arena.alloc(NodeIndex, sources.len);
        const names = try arena.alloc([]const u8, sources.len);
        @memset(names, "");
        for (nodes, sources, g.aggregates.items, 0..) |*node, source, a, k| {
            if (!whole) {
                node.* = try b.columnNode(0, own + k);
                continue;
            }
            node.* = try b.columnNode(0, own + source.first);
            if (source.count) |count| node.* = try b.float(.div, try b.toDouble(node.*), try b.toDouble(try b.columnNode(0, own + count)));
            // The sum of no counts.
            if (a.func == .count and b.at(node.*).nullable) {
                var values = [2]NodeIndex{ try b.constantNode(.{ .kind = .bigint }, 0), node.* };
                node.* = try b.case(&.{try b.isNull(node.*)}, &values);
            }
        }
        const last = if (nodes.len > 0) try b.collect(nodes, names) else t;
        for (columns[keys..], 0..) |c, k| c[i] = last.columns[k];
    }
    return stack(e, parts, columns, true);
}

fn itemOf(arena: Allocator, items: *std.ArrayList(Grouping.Item), item: Grouping.Item) Allocator.Error!usize {
    for (items.items, 0..) |other, i| if (std.meta.eql(item, other)) return i;
    try items.append(arena, item);
    return items.items.len - 1;
}

/// Puts tables below each other, and may add a column with the number of the table. `columns` has for
/// each column its values in every table, or null if all of them are NULL.
fn stack(e: *Engine, parts: []const *const Table, columns: []const []const ?table.Column, numbered: bool) Error!*Table {
    const arena = e.arena;
    const result = try arena.create(Table);
    var rows: usize = 0;
    for (parts) |p| rows += p.rows;
    if (rows >= vector.absent) return error.OutOfMemory;
    result.* = .{ .name = "", .columns = try arena.alloc(table.Column, columns.len + @intFromBool(numbered)), .rows = rows };
    if (numbered) {
        const numbers = &result.columns[columns.len];
        numbers.* = .{ .name = "", .type = .{ .kind = .bigint }, .max = @intCast(parts.len -| 1) };
        numbers.values = try .alloc(arena, rows, 0, numbers.max);
        switch (numbers.values) {
            inline else => |items| {
                var start: usize = 0;
                for (parts, 0..) |p, i| {
                    @memset(items[start..][0..p.rows], @intCast(i));
                    start += p.rows;
                }
            },
        }
    }
    // One column of some rows of one table.
    const Job = struct {
        from: ?table.Column,
        to: *const table.Column,
        /// What is added to the codes of strings.
        offset: i64,
        first: usize,
        start: usize,
        n: usize,

        const size = 1 << 17;

        fn work(j: *@This()) void {
            switch (j.to.values) {
                inline else => |items| {
                    const own = items[j.start..][0..j.n];
                    const c = j.from orelse return @memset(own, @intCast(j.to.min));
                    switch (c.values) {
                        inline else => |values| {
                            const source = values[j.first..][0..j.n];
                            if (@TypeOf(values) == @TypeOf(items) and j.offset == 0) return @memcpy(own, source);
                            for (own, source) |*to, v| to.* = @intCast(v + j.offset);
                        },
                    }
                },
            }
        }
    };
    var jobs: std.ArrayList(Job) = .empty;
    for (columns, result.columns[0..columns.len]) |from, *to| {
        const offsets = try arena.alloc(i64, parts.len);
        @memset(offsets, 0);
        const first = for (from) |c| {
            if (c) |x| break x;
        } else table.Column{ .name = "", .type = .{ .kind = .bigint } };
        to.* = .{ .name = "", .type = first.type, .strings = first.strings };
        const same = for (from) |c| {
            if (c) |x| if (x.strings != first.strings) break false;
        } else true;
        if (!same) {
            var texts: std.ArrayList([]const u8) = .empty;
            for (from, offsets) |c, *offset| {
                offset.* = @intCast(texts.items.len);
                if (c) |x| if (x.strings) |strings| try texts.appendSlice(arena, strings.items);
            }
            const equal = try arena.create(table.Equal);
            equal.* = .unknown;
            const strings = try arena.create(Strings);
            strings.* = .{ .items = texts.items, .repeats = equal, .temporary = true };
            to.strings = strings;
        }
        var min: i64 = std.math.maxInt(i64);
        var max: i64 = std.math.minInt(i64);
        var nullable = false;
        for (from, parts, offsets) |c, p, offset| {
            if (p.rows == 0) continue;
            nullable = nullable or c == null or c.?.valid != null;
            if (c) |x| {
                min = @min(min, x.min + offset);
                max = @max(max, x.max + offset);
            }
        }
        if (min <= max) {
            to.min = min;
            to.max = max;
        }
        to.values = try .alloc(arena, rows, to.min, to.max);
        if (nullable) {
            const bits = try arena.alloc(u64, table.bitWords(rows));
            @memset(bits, std.math.maxInt(u64));
            var start: usize = 0;
            for (from, parts) |c, p| {
                if (c == null) {
                    table.clearBits(bits, start, p.rows, null);
                } else if (c.?.valid) |valid| table.clearBits(bits, start, p.rows, valid);
                start += p.rows;
            }
            to.valid = bits;
        }
        var start: usize = 0;
        for (from, parts, offsets) |c, p, offset| {
            var done: usize = 0;
            while (done < p.rows) : (done += Job.size)
                try jobs.append(arena, .{ .from = c, .to = to, .offset = offset, .first = done, .start = start + done, .n = @min(Job.size, p.rows - done) });
            start += p.rows;
        }
    }
    e.pool.parallel(Job, jobs.items, Job.work);
    return result;
}

/// Groups the right side of a LEFT JOIN by its keys before the join, if the aggregates read nothing
/// else and the keys repeat a lot. Returns a block with the result in place of the right side, and
/// the aggregates over that.
fn groupEarly(e: *Engine, original: *Block, g: *Grouping) Error!?struct { block: *Block, aggregates: []const Grouping.Item } {
    const arena = e.arena;
    if (g.keys.items.len == 0 or original.settled != null) return null;
    const right = for (original.relations.items, 0..) |r, i| {
        if (r.kind == .left and r.visible) break i;
    } else return null;
    // Names are still looked up in the original, so that one stays as it is.
    const block = try original.clone();
    try block.distribute();
    const r = &block.relations.items[right];
    if (r.residual.items.len > 0 or r.inner_keys.items.len == 0) return null;
    var range: u128 = 1;
    for (r.inner_keys.items) |k| {
        const n = block.at(k);
        if (n.can_fail or n.type.kind == .varchar or n.type.kind == .double) return null;
        range *|= @intCast(@as(i128, n.max) - n.min + 2);
    }
    if (range *| 4 > r.table.rows) return null;
    var others: Set = 0;
    for (g.keys.items) |k| others |= block.uses(k);
    for (block.conjuncts.items) |c| others |= block.uses(c);
    for (block.relations.items, 0..) |_, i| if (i != right) {
        others |= block.joinUses(i);
    };
    if (others & single(right) != 0) return null;
    for (g.aggregates.items) |a| {
        if (a.distinct or a.func == .avg or a.func.isSpread()) return null;
        const arg = a.arg orelse continue;
        const n = block.at(arg);
        if (block.uses(arg) != single(right) or n.can_fail) return null;
        if (a.func == .count) continue;
        if (n.type.kind == .varchar or n.type.kind == .double) return null;
        // A part of a sum must not fail where the whole sum would not.
        if (a.func == .sum and @as(u128, @max(@abs(n.min), @abs(n.max))) *| r.table.rows > std.math.maxInt(i64)) return null;
    }

    const inner = try e.blockOf(r.table);
    for (block.nodes.items) |n| {
        var node = n;
        if (node.op == .column and node.op.column.relation == right) {
            node.op.column.relation = 0;
            node.nullable = r.table.columns[node.op.column.index].valid != null;
        }
        // The positions of the nodes must stay the same, so equal ones are not looked for.
        try inner.nodes.append(arena, node);
    }
    inner.relations.items[0].filters = r.filters;
    const keys = r.inner_keys.items;
    const t = try grouped_(e, inner, keys, g.aggregates.items, &.{}, null, &.{});
    r.table = t;
    r.filters = .empty;
    r.inner_keys = .empty;
    for (keys, 0..) |_, i| try block.relations.items[right].inner_keys.append(arena, try block.columnNode(right, i));
    const result = try arena.dupe(Grouping.Item, g.aggregates.items);
    for (result, keys.len..) |*a, i| {
        const column = try block.columnNode(right, i);
        a.arg = column;
        if (a.func != .count) continue;
        // A row without a partner counts as one row, but has no values.
        const partner = try block.negate(try block.add(.{ .type = .{ .kind = .boolean }, .op = .{ .is_null = column }, .min = 0, .max = 1 }));
        const rows = try block.constantNode(.{ .kind = .bigint }, @intFromBool(g.aggregates.items[i - keys.len].arg == null));
        var values = [2]NodeIndex{ column, rows };
        a.* = .{ .func = .sum, .arg = try block.case(&.{partner}, &values), .distinct = false };
    }
    return .{ .block = block, .aggregates = result };
}

/// Computes the aggregates for each DISTINCT on their own. All results have the same groups, so in
/// the order of the keys they fit together.
/// What an aggregate reads, where its columns begin at `first`.
fn inputOf(arena: Allocator, o: *const Other, t: *const Table, first: usize) Allocator.Error!aggregation.Input {
    var input = o.input;
    const args = try arena.alloc(*const table.Column, o.args.len);
    for (args, t.columns[first..][0..o.args.len]) |*to, *c| to.* = c;
    input.args = args;
    if (o.filter != null) input.filter = &t.columns[first + o.args.len];
    return input;
}

fn newStrings(arena: Allocator, items: []const []const u8) Allocator.Error!*const Strings {
    const equal = try arena.create(table.Equal);
    equal.* = .unknown;
    const strings = try arena.create(Strings);
    strings.* = .{ .items = items, .repeats = equal, .temporary = true };
    return strings;
}

/// Groups for aggregates that read the values again. The groups come in the order of their keys.
fn readAgain(e: *Engine, block: *Block, keys: []const NodeIndex, others: []const Grouping.Item) Error!*const Table {
    const arena = e.arena;
    var nodes: std.ArrayList(NodeIndex) = .empty;
    for (keys) |k| try nodes.append(arena, try block.canonical(k));
    const firsts = try arena.alloc(usize, others.len);
    for (firsts, others) |*first, item| {
        const o = item.more.?;
        first.* = nodes.items.len;
        try nodes.appendSlice(arena, o.args);
        if (o.filter) |f| try nodes.append(arena, f);
        try nodes.appendSlice(arena, o.order);
    }
    const t = if (nodes.items.len > 0) try block.evaluate(nodes.items) else try block.evaluate(&.{try block.constantNode(.{ .kind = .bigint }, 0)});
    const result = try arena.create(Table);
    result.* = .{ .name = "", .columns = try arena.alloc(table.Column, keys.len + others.len) };
    const since = e.start();
    var plain: ?[]const sorting.Item = null;
    var starts: []const usize = &.{};
    for (others, firsts, 0..) |item, first, i| {
        const o = item.more.?;
        const order = try arena.alloc(run.OrderKey, keys.len + o.order.len);
        for (order[0..keys.len], 0..) |*k, c| k.* = .{ .column = c, .descending = false, .nulls_first = false };
        const own = first + o.args.len + @intFromBool(o.filter != null);
        for (order[keys.len..], o.directions) |*k, d| k.* = .{ .column = own + d.column, .descending = d.descending, .nulls_first = d.nulls_first };
        const rows = if (o.order.len == 0 and plain != null) plain.? else rows: {
            const r = try run.sortedRows(e.gpa, arena, t, order, t.rows, e.pool);
            if (starts.len == 0 and t.rows > 0) {
                const flags = try window.boundaries(arena, e.pool, .{ .items = r.items, .shifts = r.shifts[0..@min(r.shifts.len, keys.len)], .partition = t.columns[0..keys.len], .order = &.{}, .descending = false });
                var list: std.ArrayList(usize) = .empty;
                for (flags, 0..) |f, at| if (at == 0 or (f & 1 != 0 and keys.len > 0)) try list.append(arena, at);
                starts = list.items;
            }
            if (o.order.len == 0) plain = r.items;
            break :rows r.items;
        };
        // Without keys, there is a group even if it has no rows.
        const none = [1]usize{0};
        const groups_ = if (starts.len == 0 and keys.len == 0) &none else starts;
        if (i == 0) {
            result.rows = groups_.len;
            const heads = try arena.alloc(u32, groups_.len);
            if (keys.len > 0) for (heads, groups_) |*h, at| {
                h.* = rows[at].id;
            };
            for (result.columns[0..keys.len], t.columns[0..keys.len]) |*to, *from| to.* = try rowsOf(arena, from, heads);
        }
        result.columns[keys.len + i] = try aggregateGroups(e, o, try inputOf(arena, o, t, first), rows, groups_);
    }
    e.note(since, "  {d} groups, sorted", .{result.rows});
    return result;
}

fn rowsOf(arena: Allocator, from: *const table.Column, rows: []const u32) Allocator.Error!table.Column {
    const values = try arena.alloc(i64, rows.len);
    var valid: ?[]u64 = null;
    if (from.valid != null) {
        valid = try arena.alloc(u64, table.bitWords(rows.len));
        @memset(valid.?, std.math.maxInt(u64));
    }
    for (values, rows, 0..) |*v, row, i| {
        v.* = switch (from.values) {
            inline else => |items| items[row],
        };
        if (from.valid) |bits| if (!table.getBit(bits, row)) table.clearBit(valid.?, i);
    }
    return .{ .name = "", .type = from.type, .values = .{ .w64 = values }, .valid = valid, .min = from.min, .max = from.max, .strings = from.strings };
}

fn aggregateGroups(e: *Engine, o: *const Other, input: aggregation.Input, rows: []const sorting.Item, starts: []const usize) Error!table.Column {
    const arena = e.arena;
    const Job = struct {
        o: *const Other,
        input: aggregation.Input,
        ids: []const u32,
        starts: []const usize,
        from: usize,
        to: usize,
        values: []i64,
        nulls: []bool,
        texts: [][]const u8,
        scratch: std.heap.ArenaAllocator,
        keep: std.heap.ArenaAllocator,
        problem: ?[]const u8 = null,

        fn work(j: *@This()) void {
            var c: functions.Context = .{ .arena = j.scratch.allocator(), .keep = j.keep.allocator() };
            for (j.from..j.to) |i| {
                const end = if (i + 1 < j.starts.len) j.starts[i + 1] else j.ids.len;
                j.input.ids = j.ids[j.starts[i]..end];
                const v = j.o.function.run(&c, &j.input) catch |err| {
                    j.problem = if (err == error.Refused) c.problem else "";
                    return;
                };
                j.values[i] = 0;
                j.nulls[i] = v == .null;
                switch (v) {
                    .null => {},
                    .int => |x| j.values[i] = x,
                    .double => |x| j.values[i] = @bitCast(x + 0.0),
                    .text => |x| j.texts[i] = x,
                }
                _ = j.scratch.reset(.{ .retain_with_limit = 1 << 20 });
            }
        }
    };
    const ids = try arena.alloc(u32, rows.len);
    for (ids, rows) |*id, r| id.* = r.id;
    const n = starts.len;
    const values = try arena.alloc(i64, n);
    const nulls = try arena.alloc(bool, n);
    const texts = try arena.alloc([]const u8, if (o.function.givesText()) n else 0);
    @memset(texts, "");
    const jobs = try arena.alloc(Job, std.math.clamp(@min(n, rows.len / 4096), 1, e.pool.size() * 4));
    for (jobs, 0..) |*j, i| j.* = .{
        .o = o,
        .input = input,
        .ids = ids,
        .starts = starts,
        .from = n * i / jobs.len,
        .to = n * (i + 1) / jobs.len,
        .values = values,
        .nulls = nulls,
        .texts = texts,
        .scratch = .init(e.gpa),
        .keep = .init(e.gpa),
    };
    defer for (jobs) |*j| {
        j.scratch.deinit();
        j.keep.deinit();
    };
    e.pool.parallel(Job, jobs, Job.work);
    for (jobs) |j| if (j.problem) |p| return if (p.len == 0) error.OutOfMemory else e.diag.fail("{s}: {s}", .{ o.function.name, p });
    var result: table.Column = .{ .name = "", .type = o.info.type, .strings = o.info.strings };
    if (texts.len > 0) {
        for (texts, values, 0..) |*text, *v, i| {
            text.* = try arena.dupe(u8, text.*);
            v.* = @intCast(i);
        }
        result.strings = try newStrings(arena, texts);
    } else if (result.type.kind == .varchar and result.strings == null) result.strings = try newStrings(arena, &.{""});
    result.values = .{ .w64 = values };
    if (n > 0) result.min, result.max = std.mem.minMax(i64, values);
    if (std.mem.indexOfScalar(bool, nulls, true) != null) {
        const valid = try arena.alloc(u64, table.bitWords(n));
        @memset(valid, std.math.maxInt(u64));
        for (nulls, 0..) |missing, i| if (missing) table.clearBit(valid, i);
        result.valid = valid;
    }
    return result;
}

fn separately(e: *Engine, block: *Block, g: *Grouping) Error!*const Table {
    const arena = e.arena;
    try block.settle(true);
    const keys = g.keys.items.len;
    const order = try arena.alloc(run.OrderKey, keys);
    for (order, 0..) |*o, i| o.* = .{ .column = i, .descending = false, .nulls_first = false };
    const result = try arena.create(Table);
    result.* = .{ .name = "", .columns = try arena.alloc(table.Column, keys + g.aggregates.items.len) };
    const done = try arena.alloc(bool, g.aggregates.items.len);
    @memset(done, false);
    for (g.aggregates.items, 0..) |first, i| {
        if (done[i]) continue;
        var part: Grouping = .{ .block = block, .items = g.items, .keys = g.keys };
        var places: std.ArrayList(usize) = .empty;
        for (g.aggregates.items[i..], i..) |a, k| {
            if ((a.func == .other) != (first.func == .other)) continue;
            if (a.distinct != first.distinct or (a.distinct and a.arg != first.arg)) continue;
            done[k] = true;
            try part.aggregates.append(arena, a);
            try places.append(arena, keys + k);
        }
        block.busy = false;
        const t = if (first.func == .other) try readAgain(e, block, g.keys.items, part.aggregates.items) else try run.sort(e.gpa, arena, try groups(e, block, &part, &.{}, null, &.{}), order, 0, null, e.pool);
        result.rows = t.rows;
        @memcpy(result.columns[0..keys], t.columns[0..keys]);
        for (places.items, t.columns[keys..]) |to, c| result.columns[to] = c;
    }
    return result;
}

fn grouped_(e: *Engine, block: *Block, given_keys: []const NodeIndex, aggregates: []const Grouping.Item, order: []const run.OrderKey, limit: ?usize, having: []const run.Having) Error!*const Table {
    const arena = e.arena;
    var rows: u128 = 1;
    if (block.settled) |t| rows = @max(t.rows, 1);
    for (block.relations.items) |r| if ((r.kind == .inner or r.kind == .left) and !(block.settled != null and r.attached)) {
        rows *|= @max(r.table.rows, 1);
    };
    const plan = try arena.create(run.GroupPlan);
    const keys = try arena.alloc(NodeIndex, given_keys.len);
    for (keys, given_keys) |*k, given| k.* = try block.canonical(given);
    const plan_keys = try arena.alloc(run.Key, keys.len);
    const columns = try arena.alloc(run.GroupColumn, keys.len + aggregates.len);
    for (plan_keys, columns[0..keys.len], keys, 0..) |*key, *c, node, i| {
        const n = block.at(node);
        key.* = .{ .node = node, .min = n.min, .nullable = n.nullable };
        c.* = .{ .info = .{ .name = "", .type = n.type, .strings = n.strings }, .source = .{ .key = i } };
    }
    const whole = block.settled == null and block.relations.items.len == 1 and block.conjuncts.items.len == 0 and keys.len == 0 and block.relations.items[0].table.rows > 0;
    var states: std.ArrayList(run.State) = .empty;
    for (aggregates, columns[keys.len..]) |a, *c| {
        var result: run.Aggregate = .{ .func = a.func };
        var info: run.ColumnInfo = .{ .name = "", .type = .{ .kind = .bigint } };
        if (a.arg) |given| {
            var arg = if (a.func.isSpread()) try block.toDouble(given) else given;
            var n = block.at(arg);
            var text: ?*const Strings = null;
            if (n.nullable) result.count = try addState(arena, &states, .{ .kind = .count, .arg = arg });
            if (a.func != .count) {
                if (a.func == .min or a.func == .max) {
                    // Sorting all strings pays off if there are few.
                    if (n.type.kind == .varchar and n.op != .null and n.strings.?.items.len > 4096) {
                        text = n.strings;
                    } else if (n.type.kind == .varchar) {
                        arg = try sorted(block, arg);
                        n = block.at(arg);
                    }
                    if (whole and text == null and n.op == .column and !n.nullable and n.type.kind != .double) result.known = if (a.func == .min) n.min else n.max;
                } else if (!Block.isNumber(n.type) and n.type.kind != .double)
                    return e.diag.fail("{s} of {s} is not supported", .{ @tagName(a.func), n.type.word() });
                info.type = n.type;
                info.strings = n.strings;
                result.scale = n.type.scale;
                if (a.func == .avg or a.func.isSpread() or (a.func == .sum and n.type.kind == .double)) info.type = .{ .kind = .double };
                const double = n.type.kind == .double;
                const largest: u128 = @max(@abs(n.min), @abs(n.max));
                if (result.known == null) result.state = try addState(arena, &states, .{ .arg = arg, .strings = text, .kind = switch (a.func) {
                    .count, .other => unreachable,
                    .min => if (text != null) .min_text else if (double) .min_double else .min,
                    .max => if (text != null) .max_text else if (double) .max_double else .max,
                    .stddev_samp, .stddev_pop, .var_samp, .var_pop => .spread,
                    .sum, .avg => if (double) .sum_double else if (largest *| rows <= std.math.maxInt(i64)) .sum64 else .sum128,
                } });
            }
        }
        c.* = .{ .info = info, .source = .{ .aggregate = result } };
    }
    plan.* = .{ .keys = plan_keys, .states = states.items, .only_keys = aggregates.len == 0 and order.len == 0 and limit == null and having.len == 0 };
    try block.distribute();
    const root = try block.arrange();
    const base = block.relations.items[root].table;
    const clustered = block.settled == null and keys.len > 0 and block.at(keys[0]).op == .column and block.at(keys[0]).op.column.relation == root and
        isClustered(base.columns[block.at(keys[0]).op.column.index], base.rows);
    plan.arrange(block.nodes.items, if (block.settled) |t| t.rows else base.rows, clustered);
    var needs: Set = 0;
    for (keys) |k| needs |= block.uses(k);
    for (plan.states) |state| needs |= block.uses(state.arg);
    const workers = try block.runTree(root, .{ .groups = plan }, needs, &.{});
    defer run.free(workers);
    const since = e.start();
    const result = try run.groupTable(e.gpa, arena, workers, plan, columns, order, limit, having, e.pool, e.diag);
    e.note(since, "  {d} groups, {s}", .{ result.rows, if (plan.layout.paged) "paged" else if (plan.layout.direct != null) "direct" else "hash" });
    return result;
}

/// sum(x) and avg(x) share a state.
fn addState(arena: Allocator, states: *std.ArrayList(run.State), state: run.State) Allocator.Error!usize {
    for (states.items, 0..) |other, i| if (std.meta.eql(other, state)) return i;
    try states.append(arena, state);
    return states.items.len - 1;
}

/// The same strings, with codes in alphabetical order.
fn sorted(block: *Block, arg: NodeIndex) Error!NodeIndex {
    const arena = block.e.arena;
    const n = block.at(arg);
    if (n.op == .null) return arg;
    const items = n.strings.?.items;
    const order = try sorting.strings(arena, block.e.pool, items);
    const codes = try arena.alloc(i32, items.len);
    const list = try arena.alloc([]const u8, items.len);
    for (order, 0..) |from, to| {
        codes[from.id] = @intCast(to);
        list[to] = items[from.id];
    }
    const strings = try arena.create(Strings);
    strings.* = .{ .items = list };
    return block.add(.{ .type = n.type, .op = .{ .map = .{ .arg = arg, .codes = codes } }, .min = 0, .max = @intCast(items.len -| 1), .nullable = n.nullable, .strings = strings });
}

fn distinct(e: *Engine, t: *const Table) Error!*const Table {
    const block = try e.arena.create(Block);
    block.* = .{ .e = e, .names = null, .outer = e.outer };
    _ = try block.addRelation(.{ .name = "", .table = t, .kind = .inner });
    if (t.columns.len > run.max_keys) return e.diag.fail("DISTINCT supports up to {d} columns", .{run.max_keys});
    const keys = try e.arena.alloc(NodeIndex, t.columns.len);
    for (keys, 0..) |*k, i| k.* = try block.columnNode(0, i);
    const result = try grouped_(e, block, keys, &.{}, &.{}, null, &.{});
    const names = try e.arena.alloc([]const u8, t.columns.len);
    for (names, t.columns) |*name, c| name.* = c.name;
    return e.rename(result, names);
}

/// Whether rows that are close to each other have close values, judged by some samples.
fn isClustered(c: table.Column, rows: usize) bool {
    const samples = 16;
    const size = vector.vector_size;
    if (rows < samples * size) return false;
    var clustered: usize = 0;
    for (0..samples) |i| {
        const base = (rows - size) / (samples - 1) * i;
        switch (c.values) {
            inline else => |items| {
                const min, const max = std.mem.minMax(std.meta.Elem(@TypeOf(items)), items[base..][0..size]);
                clustered += @intFromBool((@as(i128, max) - min) * 64 <= @as(i128, c.max) - c.min);
            },
        }
    }
    return clustered >= samples - 2;
}

/// The name of columns that `*` leaves out.
const hidden_name = "\x00row";

const known_functions = names: {
    var names: [functions.list.len + aggregation.list.len][]const u8 = undefined;
    for (functions.list, 0..) |f, i| names[i] = f.name;
    for (aggregation.list, functions.list.len..) |f, i| names[i] = f.name;
    break :names sql.functions ++ names;
};
