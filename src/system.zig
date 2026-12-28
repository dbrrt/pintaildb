//! What a database says about itself: its tables, columns, functions, settings and so on.
//!
//! All of it is made as text first, and the query that reads it gives columns their types.
const std = @import("std");
const sql = @import("sql.zig");
const table = @import("table.zig");
const plan = @import("plan.zig");
const files = @import("files.zig");
const define = @import("define.zig");
const output = @import("export.zig");
const aggregation = @import("aggregate.zig");
const nesting = @import("list.zig");
const memory_ = @import("parts.zig");
const Allocator = std.mem.Allocator;
const Table = table.Table;
const Engine = plan.Engine;
const Error = sql.Error;
const What = sql.System.What;
const same = std.ascii.eqlIgnoreCase;

pub const Column = struct {
    name: []const u8,
    kind: enum { text, int, whole, truth, texts } = .text,
};

/// Columns with other types than text have to be cast. Those of files have their types already.
pub fn columnsOf(what: What) []const Column {
    return switch (what) {
        .tables => &.{ .{ .name = "table_catalog" }, .{ .name = "table_schema" }, .{ .name = "table_name" }, .{ .name = "table_type" } },
        .columns => &.{ .{ .name = "table_catalog" }, .{ .name = "table_schema" }, .{ .name = "table_name" }, .{ .name = "column_name" }, .{ .name = "ordinal_position", .kind = .int }, .{ .name = "column_default" }, .{ .name = "is_nullable" }, .{ .name = "data_type" } },
        .table_info => &.{ .{ .name = "cid", .kind = .int }, .{ .name = "name" }, .{ .name = "type" }, .{ .name = "notnull", .kind = .truth }, .{ .name = "dflt_value" }, .{ .name = "pk", .kind = .truth } },
        .duckdb_tables => &.{ .{ .name = "database_name" }, .{ .name = "schema_name" }, .{ .name = "table_name" }, .{ .name = "comment" }, .{ .name = "internal", .kind = .truth }, .{ .name = "temporary", .kind = .truth }, .{ .name = "has_primary_key", .kind = .truth }, .{ .name = "estimated_size", .kind = .whole }, .{ .name = "column_count", .kind = .whole }, .{ .name = "index_count", .kind = .whole }, .{ .name = "check_constraint_count", .kind = .whole }, .{ .name = "sql" } },
        .duckdb_columns => &.{ .{ .name = "database_name" }, .{ .name = "schema_name" }, .{ .name = "table_name" }, .{ .name = "column_name" }, .{ .name = "column_index", .kind = .int }, .{ .name = "comment" }, .{ .name = "internal", .kind = .truth }, .{ .name = "column_default" }, .{ .name = "is_nullable", .kind = .truth }, .{ .name = "data_type" }, .{ .name = "character_maximum_length", .kind = .int }, .{ .name = "numeric_precision", .kind = .int }, .{ .name = "numeric_precision_radix", .kind = .int }, .{ .name = "numeric_scale", .kind = .int }, .{ .name = "is_generated", .kind = .truth }, .{ .name = "generation_expression" } },
        .duckdb_views => &.{ .{ .name = "database_name" }, .{ .name = "schema_name" }, .{ .name = "view_name" }, .{ .name = "comment" }, .{ .name = "internal", .kind = .truth }, .{ .name = "temporary", .kind = .truth }, .{ .name = "sql" } },
        .duckdb_indexes => &.{ .{ .name = "database_name" }, .{ .name = "schema_name" }, .{ .name = "index_name" }, .{ .name = "table_name" }, .{ .name = "comment" }, .{ .name = "is_unique", .kind = .truth }, .{ .name = "is_primary", .kind = .truth }, .{ .name = "expressions" }, .{ .name = "sql" } },
        .duckdb_sequences => &.{ .{ .name = "database_name" }, .{ .name = "schema_name" }, .{ .name = "sequence_name" }, .{ .name = "comment" }, .{ .name = "temporary", .kind = .truth }, .{ .name = "start_value", .kind = .whole }, .{ .name = "min_value", .kind = .whole }, .{ .name = "max_value", .kind = .whole }, .{ .name = "increment_by", .kind = .whole }, .{ .name = "cycle", .kind = .truth }, .{ .name = "last_value", .kind = .whole }, .{ .name = "sql" } },
        .duckdb_schemas => &.{ .{ .name = "database_name" }, .{ .name = "schema_name" }, .{ .name = "comment" }, .{ .name = "internal", .kind = .truth }, .{ .name = "sql" } },
        .duckdb_databases => &.{ .{ .name = "database_name" }, .{ .name = "path" }, .{ .name = "comment" }, .{ .name = "internal", .kind = .truth }, .{ .name = "type" }, .{ .name = "readonly", .kind = .truth } },
        .duckdb_constraints => &.{ .{ .name = "database_name" }, .{ .name = "schema_name" }, .{ .name = "table_name" }, .{ .name = "constraint_type" }, .{ .name = "constraint_text" }, .{ .name = "expression" }, .{ .name = "constraint_column_names", .kind = .texts }, .{ .name = "constraint_name" }, .{ .name = "referenced_table" }, .{ .name = "referenced_column_names", .kind = .texts } },
        .duckdb_types => &.{ .{ .name = "database_name" }, .{ .name = "schema_name" }, .{ .name = "type_name" }, .{ .name = "type_size", .kind = .whole }, .{ .name = "logical_type" }, .{ .name = "type_category" }, .{ .name = "internal", .kind = .truth }, .{ .name = "labels", .kind = .texts } },
        .duckdb_functions => &.{ .{ .name = "database_name" }, .{ .name = "schema_name" }, .{ .name = "function_name" }, .{ .name = "function_type" }, .{ .name = "parameters", .kind = .texts }, .{ .name = "macro_definition" }, .{ .name = "internal", .kind = .truth } },
        .duckdb_settings => &.{ .{ .name = "name" }, .{ .name = "value" }, .{ .name = "description" }, .{ .name = "input_type" }, .{ .name = "scope" } },
        .glob => &.{.{ .name = "file" }},
        .parquet_schema, .parquet_metadata, .read_text, .read_blob, .sniff_csv => &.{},
    };
}

/// The functions that a query can read in FROM and that say something about the database.
pub fn named(name: []const u8) ?What {
    for ([_]What{ .duckdb_tables, .duckdb_columns, .duckdb_views, .duckdb_indexes, .duckdb_sequences, .duckdb_schemas, .duckdb_databases, .duckdb_constraints, .duckdb_types, .duckdb_functions, .duckdb_settings }) |what| {
        if (same(name, @tagName(what))) return what;
    }
    return null;
}

const Rows = struct {
    arena: Allocator,
    list: std.ArrayList([]const ?[]const u8) = .empty,

    fn add(r: *Rows, values: anytype) Error!void {
        const row = try r.arena.alloc(?[]const u8, values.len);
        inline for (row, values) |*to, v| to.* = try r.textOf(v);
        try r.list.append(r.arena, row);
    }

    fn textOf(r: *Rows, v: anytype) Error!?[]const u8 {
        const T = @TypeOf(v);
        return switch (@typeInfo(T)) {
            .null => null,
            .optional => if (v) |x| r.textOf(x) else null,
            .bool => if (v) "true" else "false",
            .int => try std.fmt.allocPrint(r.arena, "{d}", .{v}),
            else => if (T == []const []const u8) try r.listOf(v) else v,
        };
    }

    /// A list as the cast from text reads it.
    fn listOf(r: *Rows, names: []const []const u8) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.append(r.arena, '[');
        for (names, 0..) |name, i| {
            try out.appendSlice(r.arena, if (i > 0) ", '" else "'");
            for (name) |c| {
                if (c == '\'' or c == '\\') try out.append(r.arena, '\\');
                try out.append(r.arena, c);
            }
            try out.append(r.arena, '\'');
        }
        try out.append(r.arena, ']');
        return out.items;
    }
};

const Place = struct { database: []const u8, schema: []const u8, name: []const u8 };

fn placeOf(store: anytype, temporary: bool, name: []const u8) Place {
    const schema = define.schemaOf(name);
    return .{ .database = if (temporary) "temp" else table.databaseName(store), .schema = if (schema.len > 0) schema else "main", .name = define.lastPart(name) };
}

fn optional(text: []const u8) ?[]const u8 {
    return if (text.len > 0) text else null;
}

/// What a function of export.zig writes, without the end of the line.
fn written(arena: Allocator, comptime f: anytype, args: anytype) Error![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    @call(.auto, f, .{&w.writer} ++ args) catch return error.OutOfMemory;
    return std.mem.trimEnd(u8, w.written(), "\n");
}

pub fn read(e: *Engine, what: sql.System) Error!*const Table {
    const arena = e.arena;
    var rows: Rows = .{ .arena = arena };
    const empty: []const define.Definition = &.{};
    const definitions = if (e.definitions) |d| d.list.items else empty;
    switch (what.what) {
        .glob => for (try files.matching(e, what.name)) |path| try rows.add(.{path}),
        .sniff_csv => return files.sniff(e, what.file.?),
        .read_text, .read_blob => return files.contents(e, what.file.?, what.what == .read_text),
        .parquet_schema, .parquet_metadata => return files.describe(e, what.what == .parquet_schema, what.name),
        .table_info => {
            const t = &e.catalog.tables[e.catalog.find(what.name) orelse return e.diag.fail("there is no table {s}", .{what.name})];
            for (t.columns, 0..) |c, i| {
                const key = for (t.rules.keys) |k| {
                    if (!k.primary) continue;
                    if (for (k.columns) |x| {
                        if (same(x, c.name)) break true;
                    } else false) break true;
                } else false;
                try rows.add(.{ i, c.name, try c.type.name(arena), c.not_null, t.rules.defaultOf(c.name), key });
            }
        },
        .tables => {
            for (e.catalog.tables) |*t| {
                const p = placeOf(t.store, t.temporary, t.name);
                try rows.add(.{ p.database, p.schema, p.name, if (t.temporary) @as([]const u8, "LOCAL TEMPORARY") else "BASE TABLE" });
            }
            for (definitions) |x| if (x.kind == .view) {
                const p = placeOf(x.store, x.temporary, x.name);
                try rows.add(.{ p.database, p.schema, p.name, "VIEW" });
            };
        },
        .columns, .duckdb_columns => for (e.catalog.tables) |*t| for (t.columns, 1..) |c, i| {
            const p = placeOf(t.store, t.temporary, t.name);
            const name = try c.type.name(arena);
            if (what.what == .columns) {
                try rows.add(.{ p.database, p.schema, p.name, c.name, i, t.rules.defaultOf(c.name), if (c.not_null) @as([]const u8, "NO") else "YES", name });
                continue;
            }
            const size = precisionOf(name);
            try rows.add(.{ p.database, p.schema, p.name, c.name, i, t.rules.commentOf(c.name), false, t.rules.defaultOf(c.name), !c.not_null, name, null, size[0], size[1], size[2], t.rules.generatedOf(c.name) != null, t.rules.generatedOf(c.name) });
        },
        .duckdb_tables => for (e.catalog.tables) |*t| {
            const p = placeOf(t.store, t.temporary, t.name);
            const primary = for (t.rules.keys) |k| {
                if (k.primary) break true;
            } else false;
            try rows.add(.{ p.database, p.schema, p.name, t.rules.commentOf(""), false, t.temporary, primary, t.rows, t.columns.len, t.rules.keys.len + t.rules.indexes.len, t.rules.checks.len, try written(arena, output.writeTableAlone, .{ arena, t }) });
        },
        .duckdb_views => for (definitions) |*x| if (x.kind == .view) {
            const p = placeOf(x.store, x.temporary, x.name);
            try rows.add(.{ p.database, p.schema, p.name, optional(x.comment), false, x.temporary, try written(arena, output.writeDefinitionAlone, .{x}) });
        },
        .duckdb_indexes => for (e.catalog.tables) |*t| {
            const p = placeOf(t.store, t.temporary, t.name);
            for (t.rules.keys) |k| if (k.name.len > 0) try rows.add(.{ p.database, p.schema, k.name, p.name, null, true, false, try inBrackets(arena, k.columns), try written(arena, output.writeIndex, .{ t, k.name, k.columns, true }) });
            for (t.rules.indexes) |x| try rows.add(.{ p.database, p.schema, x.name, p.name, null, false, false, try inBrackets(arena, x.parts), try written(arena, output.writeIndex, .{ t, x.name, x.parts, false }) });
        },
        .duckdb_sequences => for (definitions) |*x| if (x.kind == .sequence) {
            const p = placeOf(x.store, x.temporary, x.name);
            const up = x.step > 0;
            try rows.add(.{ p.database, p.schema, p.name, null, x.temporary, x.start, if (up) x.low else x.end, if (up) x.end else x.low, x.step, x.cycle, x.last, try written(arena, output.writeDefinitionAlone, .{x}) });
        },
        .duckdb_schemas => {
            try rows.add(.{ "memory", "main", null, true, null });
            if (e.definitions) |d| if (d.database) |db| for (db.stores.items) |s| try rows.add(.{ s.name, "main", null, true, null });
            for (definitions) |x| if (x.kind == .schema) try rows.add(.{ table.databaseName(x.store), x.name, null, false, null });
        },
        .duckdb_databases => {
            try rows.add(.{ "memory", null, null, false, "scaupdb", false });
            if (e.definitions) |d| if (d.database) |db| for (db.stores.items) |s| try rows.add(.{ s.name, s.path, null, false, "scaupdb", s.read_only });
        },
        .duckdb_constraints => for (e.catalog.tables) |*t| try constraints(e, &rows, t),
        .duckdb_types => {
            for (types) |t| try rows.add(.{ "system", "main", t[0], if (t[1] == 0) null else @as(?u8, t[1]), t[2], optional(t[3]), true, null });
            for (definitions) |x| if (x.kind == .type) {
                const p = placeOf(x.store, x.temporary, x.name);
                const own = try sql.parseType(arena, e.diag, e.definitions, x.text);
                const labels: ?[]const []const u8 = if (own.form == .member) own.parts.?.names else null;
                try rows.add(.{ p.database, p.schema, p.name, null, x.text[0 .. std.mem.indexOfAny(u8, x.text, "( [") orelse x.text.len], null, false, labels });
            };
        },
        .duckdb_functions => {
            var known: std.StringHashMapUnmanaged(void) = .empty;
            for (&plan.known_functions) |name| if (!(try known.getOrPut(arena, name)).found_existing) {
                const kind: []const u8 = if (isAggregate(name)) "aggregate" else "scalar";
                try rows.add(.{ "system", "main", name, kind, null, null, true });
            };
            for (&nesting.names) |x| if (!(try known.getOrPut(arena, x[0])).found_existing) try rows.add(.{ "system", "main", x[0], "scalar", null, null, true });
            for ([_][]const u8{ "row_number", "rank", "dense_rank", "percent_rank", "cume_dist", "ntile", "lag", "lead", "first_value", "last_value", "nth_value" }) |name| try rows.add(.{ "system", "main", name, "window", null, null, true });
            for ([_][]const u8{ "range", "generate_series", "repeat", "glob", "json_each", "json_tree", "read_csv", "read_csv_auto", "read_json", "read_json_auto", "read_ndjson", "read_parquet", "read_text", "read_blob", "sniff_csv", "parquet_schema", "parquet_metadata", "query", "query_table" }) |name| try rows.add(.{ "system", "main", name, "table", null, null, true });
            for (definitions) |x| if (x.kind == .macro or x.kind == .table_macro) {
                const p = placeOf(x.store, x.temporary, x.name);
                const kind: []const u8 = @tagName(x.kind);
                try rows.add(.{ p.database, p.schema, p.name, kind, x.names, x.text, false });
                for (x.more) |form| try rows.add(.{ p.database, p.schema, p.name, kind, form.names, form.text, false });
            };
        },
        .duckdb_settings => {
            const memory = try memory_.sizeText(arena, e.memory_limit);
            for ([_][]const u8{ "max_memory", "memory_limit" }) |name| try rows.add(.{ name, memory, "How much of the columns of database files may be in memory at once", "VARCHAR", "GLOBAL" });
            try rows.add(.{ "schema", schemaNow(e), "The schema of names without one", "VARCHAR", "LOCAL" });
            try rows.add(.{ "search_path", schemaNow(e), "Where names without a schema are looked for", "VARCHAR", "LOCAL" });
            try rows.add(.{ "threads", e.pool.wanted, "The number of threads that a query uses", "BIGINT", "GLOBAL" });
            try rows.add(.{ "TimeZone", e.zone().name, "The time zone of the session", "VARCHAR", "GLOBAL" });
        },
    }
    const columns = columnsOf(what.what);
    const names = try arena.alloc([]const u8, columns.len);
    for (names, columns) |*to, c| to.* = c.name;
    for (rows.list.items) |row| std.debug.assert(row.len == names.len);
    return e.optionalTexts(names, rows.list.items);
}

/// The schema of names without one.
pub fn schemaNow(e: *const Engine) []const u8 {
    return if (e.catalog.schema.len > 0) e.catalog.schema else "main";
}

fn isAggregate(name: []const u8) bool {
    for ([_][]const u8{ "count", "sum", "avg", "min", "max", "stddev", "variance" }) |x| if (same(x, name)) return true;
    for (&aggregation.list) |f| if (same(f.name, name)) return true;
    return false;
}

fn inBrackets(arena: Allocator, parts: []const []const u8) Error![]const u8 {
    return std.fmt.allocPrint(arena, "[{s}]", .{try std.mem.join(arena, ", ", parts)});
}

/// The digits, their base, and how many of them come after the point.
fn precisionOf(name: []const u8) [3]?u32 {
    for ([_]struct { []const u8, u32 }{ .{ "TINYINT", 8 }, .{ "SMALLINT", 16 }, .{ "INTEGER", 32 }, .{ "BIGINT", 64 }, .{ "HUGEINT", 128 }, .{ "FLOAT", 24 }, .{ "DOUBLE", 53 } }) |x| {
        if (std.mem.eql(u8, x[0], name)) return .{ x[1], 2, 0 };
    }
    if (std.mem.startsWith(u8, name, "DECIMAL(") and name[name.len - 1] == ')') {
        const comma = std.mem.indexOfScalar(u8, name, ',') orelse return @splat(null);
        const digits = std.fmt.parseInt(u32, name["DECIMAL(".len..comma], 10) catch return @splat(null);
        return .{ digits, 10, std.fmt.parseInt(u32, name[comma + 1 .. name.len - 1], 10) catch null };
    }
    return @splat(null);
}

const ColumnFinder = struct {
    arena: Allocator,
    names: std.ArrayList([]const u8) = .empty,

    fn visit(f: *ColumnFinder, x: *const sql.Expr) Error!void {
        if (x.* != .column) return plan.walk(x, f, visit);
        for (f.names.items) |n| if (same(n, x.column.name)) return;
        try f.names.append(f.arena, x.column.name);
    }
};

fn constraints(e: *Engine, rows: *Rows, t: *const Table) Error!void {
    const arena = e.arena;
    const p = placeOf(t.store, t.temporary, t.name);
    const none: []const []const u8 = &.{};
    const print = std.fmt.allocPrint;
    for (t.rules.checks) |text| {
        var finder: ColumnFinder = .{ .arena = arena };
        try finder.visit(try sql.parseExpr(arena, e.diag, e.definitions, text));
        const names = finder.names.items;
        try rows.add(.{ p.database, p.schema, p.name, "CHECK", try print(arena, "CHECK(({s}))", .{text}), try print(arena, "({s})", .{text}), @as([]const []const u8, names), try nameOf(arena, p.name, names, "check"), null, none });
    }
    for (t.rules.keys) |k| if (k.name.len == 0) {
        const kind: []const u8 = if (k.primary) "PRIMARY KEY" else "UNIQUE";
        try rows.add(.{ p.database, p.schema, p.name, kind, try print(arena, "{s}({s})", .{ kind, try std.mem.join(arena, ", ", k.columns) }), null, k.columns, try nameOf(arena, p.name, k.columns, if (k.primary) "pkey" else "key"), null, none });
    };
    for (t.rules.foreign) |f| {
        const own = try std.mem.join(arena, ", ", f.columns);
        const text = try print(arena, "FOREIGN KEY ({s}) REFERENCES {s}({s})", .{ own, f.table, try std.mem.join(arena, ", ", f.keys) });
        try rows.add(.{ p.database, p.schema, p.name, "FOREIGN KEY", text, null, f.columns, try nameOf(arena, p.name, try std.mem.concat(arena, []const u8, &.{ f.columns, f.keys }), "fkey"), define.lastPart(f.table), f.keys });
    }
    for (t.columns) |*c| if (c.not_null) {
        const names: []const []const u8 = try arena.dupe([]const u8, &.{c.name});
        try rows.add(.{ p.database, p.schema, p.name, "NOT NULL", "NOT NULL", null, names, try nameOf(arena, p.name, names, "not_null"), null, none });
    };
}

fn nameOf(arena: Allocator, name: []const u8, columns: []const []const u8, end: []const u8) Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}_{s}_{s}", .{ name, try std.mem.join(arena, "_", columns), end });
}

/// Name, bytes or 0, the type itself, and its category.
const types = [_]struct { []const u8, u8, []const u8, []const u8 }{
    .{ "JSON", 16, "VARCHAR", "STRING" },
    .{ "array", 0, "ARRAY", "COMPOSITE" },
    .{ "bigint", 8, "BIGINT", "NUMERIC" },
    .{ "bignum", 16, "BIGNUM", "" },
    .{ "binary", 16, "BLOB", "" },
    .{ "bit", 16, "BIT", "" },
    .{ "bitstring", 16, "BIT", "" },
    .{ "blob", 16, "BLOB", "" },
    .{ "bool", 1, "BOOLEAN", "BOOLEAN" },
    .{ "boolean", 1, "BOOLEAN", "BOOLEAN" },
    .{ "bpchar", 16, "VARCHAR", "STRING" },
    .{ "bytea", 16, "BLOB", "" },
    .{ "char", 16, "VARCHAR", "STRING" },
    .{ "date", 4, "DATE", "DATETIME" },
    .{ "datetime", 8, "TIMESTAMP", "DATETIME" },
    .{ "dec", 0, "DECIMAL", "NUMERIC" },
    .{ "decimal", 0, "DECIMAL", "NUMERIC" },
    .{ "double", 8, "DOUBLE", "NUMERIC" },
    .{ "enum", 0, "ENUM", "" },
    .{ "float", 4, "FLOAT", "NUMERIC" },
    .{ "float4", 4, "FLOAT", "NUMERIC" },
    .{ "float8", 8, "DOUBLE", "NUMERIC" },
    .{ "guid", 16, "UUID", "" },
    .{ "hugeint", 16, "HUGEINT", "NUMERIC" },
    .{ "int", 4, "INTEGER", "NUMERIC" },
    .{ "int1", 1, "TINYINT", "NUMERIC" },
    .{ "int128", 16, "HUGEINT", "NUMERIC" },
    .{ "int16", 2, "SMALLINT", "NUMERIC" },
    .{ "int2", 2, "SMALLINT", "NUMERIC" },
    .{ "int32", 4, "INTEGER", "NUMERIC" },
    .{ "int4", 4, "INTEGER", "NUMERIC" },
    .{ "int64", 8, "BIGINT", "NUMERIC" },
    .{ "int8", 8, "BIGINT", "NUMERIC" },
    .{ "integer", 4, "INTEGER", "NUMERIC" },
    .{ "integral", 4, "INTEGER", "NUMERIC" },
    .{ "interval", 16, "INTERVAL", "DATETIME" },
    .{ "list", 16, "LIST", "COMPOSITE" },
    .{ "logical", 1, "BOOLEAN", "BOOLEAN" },
    .{ "long", 8, "BIGINT", "NUMERIC" },
    .{ "map", 16, "MAP", "COMPOSITE" },
    .{ "numeric", 0, "DECIMAL", "NUMERIC" },
    .{ "nvarchar", 16, "VARCHAR", "STRING" },
    .{ "oid", 8, "BIGINT", "NUMERIC" },
    .{ "real", 4, "FLOAT", "NUMERIC" },
    .{ "row", 0, "STRUCT", "COMPOSITE" },
    .{ "short", 2, "SMALLINT", "NUMERIC" },
    .{ "signed", 4, "INTEGER", "NUMERIC" },
    .{ "smallint", 2, "SMALLINT", "NUMERIC" },
    .{ "string", 16, "VARCHAR", "STRING" },
    .{ "struct", 0, "STRUCT", "COMPOSITE" },
    .{ "text", 16, "VARCHAR", "STRING" },
    .{ "time with time zone", 8, "TIME WITH TIME ZONE", "DATETIME" },
    .{ "time", 8, "TIME", "DATETIME" },
    .{ "timestamp with time zone", 8, "TIMESTAMP WITH TIME ZONE", "DATETIME" },
    .{ "timestamp", 8, "TIMESTAMP", "DATETIME" },
    .{ "timestamp_ms", 8, "TIMESTAMP_MS", "DATETIME" },
    .{ "timestamp_ns", 8, "TIMESTAMP_NS", "DATETIME" },
    .{ "timestamp_s", 8, "TIMESTAMP_S", "DATETIME" },
    .{ "timestamp_us", 8, "TIMESTAMP", "DATETIME" },
    .{ "timestamptz", 8, "TIMESTAMP WITH TIME ZONE", "DATETIME" },
    .{ "timetz", 8, "TIME WITH TIME ZONE", "DATETIME" },
    .{ "tinyint", 1, "TINYINT", "NUMERIC" },
    .{ "ubigint", 8, "UBIGINT", "NUMERIC" },
    .{ "uhugeint", 16, "UHUGEINT", "NUMERIC" },
    .{ "uint128", 16, "UHUGEINT", "NUMERIC" },
    .{ "uint16", 2, "USMALLINT", "NUMERIC" },
    .{ "uint32", 4, "UINTEGER", "NUMERIC" },
    .{ "uint64", 8, "UBIGINT", "NUMERIC" },
    .{ "uint8", 1, "UTINYINT", "NUMERIC" },
    .{ "uinteger", 4, "UINTEGER", "NUMERIC" },
    .{ "union", 0, "UNION", "COMPOSITE" },
    .{ "usmallint", 2, "USMALLINT", "NUMERIC" },
    .{ "utinyint", 1, "UTINYINT", "NUMERIC" },
    .{ "uuid", 16, "UUID", "" },
    .{ "varbinary", 16, "BLOB", "" },
    .{ "varchar", 16, "VARCHAR", "STRING" },
    .{ "varint", 16, "BIGNUM", "" },
};

test "every type in the list can be named" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diag: sql.Diagnostic = .{};
    for (types) |t| {
        // These need others inside.
        const compound = for ([_][]const u8{ "array", "enum", "list", "map", "row", "struct", "union" }) |x| {
            if (std.mem.eql(u8, x, t[0])) break true;
        } else false;
        if (compound) continue;
        const own = try sql.parseType(arena.allocator(), &diag, null, t[0]);
        if (std.mem.eql(u8, t[0], "JSON")) continue;
        try std.testing.expectStringStartsWith(try own.name(arena.allocator()), t[2]);
    }
}
