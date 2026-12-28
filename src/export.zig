//! Results into files, and a whole database into a folder that can make it again.
const std = @import("std");
const sql = @import("sql.zig");
const table = @import("table.zig");
const plan = @import("plan.zig");
const root = @import("root.zig");
const write = @import("write.zig");
const define = @import("define.zig");
const change = @import("change.zig");
const Allocator = std.mem.Allocator;
const Database = root.Database;
const Table = table.Table;
const Io = std.Io;

/// COPY ... TO.
pub fn copyTo(db: *Database, arena: Allocator, select: *const sql.Select, how: *const sql.Write) !void {
    var e = try db.engine(arena);
    var t = try e.select(select);
    if (how.delimiter == how.quote or how.delimiter == how.escape) return db.diag.fail("the delimiter must differ from quote and escape", .{});
    for (how.force_quote) |name| if (!std.mem.eql(u8, name, "*") and t.find(name) == null) return db.noColumn(arena, t, name);
    t = try fitting(&e, t, how.format, false);
    if (how.partition_by.len > 0) return partitions(db, &e, t, how);
    try toFile(db, t, how, how.path);
}

/// Parquet and Arrow files get some types in the form of others. If the values have to come `back`
/// from there, that is text, which a table reads as its own type again.
fn fitting(e: *plan.Engine, t: *const Table, format: sql.Format, back: bool) !*const Table {
    const what = switch (format) {
        .parquet => "Parquet",
        .arrow => "Arrow",
        .json => if (back) "JSON" else return t,
        .csv => return t,
    };
    const types = try e.arena.alloc(table.Type, t.columns.len);
    const names = try e.arena.alloc([]const u8, t.columns.len);
    for (types, names, t.columns) |*to, *name, c| {
        name.* = c.name;
        to.* = c.type;
        if (format == .json) {
            // JSON has a map as an object, whose keys have lost their type, and numbers with a point
            // are read as DOUBLE, which has 15 digits.
            if (hasMap(c.type) or c.type.is(.wide) or (c.type.kind == .decimal and c.type.precision > 15)) to.* = .{ .kind = .varchar };
            continue;
        }
        if (!c.type.isBoxed()) continue;
        if (format == .parquet) {
            if (!back) if (notInParquet(c.type)) |inner| return e.diag.fail("the column {s} has {s}, which {s} files cannot get yet. A cast to VARCHAR helps", .{ c.name, try inner.name(e.arena), what });
            to.* = if (back and !staysInParquet(c.type)) .{ .kind = .varchar } else try inParquet(e.arena, c.type);
            continue;
        }
        switch (c.type.form) {
            .text, .blob => {},
            else => if (back) {
                to.* = .{ .kind = .varchar };
            } else switch (c.type.form) {
                // As in DuckDB.
                .wide => if (format == .arrow and c.type.precision <= 38) {} else if (c.type.precision > 38) {
                    to.* = .{ .kind = .double };
                } else return e.diag.fail("the column {s} is {s}, which {s} files cannot get yet. A cast to DOUBLE or VARCHAR helps", .{ c.name, try c.type.name(e.arena), what }),
                .uuid, .member, .json, .bits => to.* = .{ .kind = .varchar },
                .big => to.* = .{ .kind = .double },
                .list, .record, .map => to.* = (if (format == .arrow) try forArrow(e.arena, c.type) else null) orelse return e.diag.fail("the column {s} is {s}, which {s} files cannot get yet. A cast to VARCHAR helps", .{ c.name, try c.type.name(e.arena), what }),
                else => return e.diag.fail("the column {s} is {s}, which {s} files cannot get yet. A cast to VARCHAR helps", .{ c.name, try c.type.name(e.arena), what }),
            },
        }
    }
    return e.convert(t, types, names);
}

/// Whether a value comes back from a Parquet file as it was.
fn staysInParquet(t: table.Type) bool {
    if (t.isUnknown()) return false;
    if (t.kind != .varchar) return true;
    switch (t.form) {
        .member, .interval => return false,
        .wide => return t.precision <= 38 or t.same(.unsigned),
        .big, .bits, .choice, .json, .clock, .nanos => return false,
        .list, .record, .map => {},
        else => return true,
    }
    const parts = t.parts orelse return false;
    if (t.form == .record and parts.names.len == 0) return false;
    for (parts.types) |x| if (!staysInParquet(x)) return false;
    return true;
}

/// A type inside of another that no type of Parquet files stands for without a loss.
fn notInParquet(t: table.Type) ?table.Type {
    if (t.is(.clock) or t.is(.nanos) or t.is(.choice)) return t;
    const parts = t.parts orelse return null;
    if (t.isZoned()) return null;
    for (parts.types) |x| if (notInParquet(x)) |found| return found;
    return null;
}

/// The type that a Parquet file has for another, as in DuckDB: ENUM is text, and HUGEINT is DOUBLE.
fn inParquet(arena: Allocator, t: table.Type) Allocator.Error!table.Type {
    if (t.is(.member)) return .{ .kind = .varchar };
    if (t.is(.json) or t.is(.bits)) return .{ .kind = .varchar };
    if (t.is(.big) or t.same(.huge)) return .{ .kind = .double };
    if (!t.is(.list) and !t.is(.record) and !t.is(.map)) return t;
    const own = t.parts orelse return t;
    const types = try arena.alloc(table.Type, own.types.len);
    for (types, own.types) |*to, x| to.* = try inParquet(arena, x);
    const parts = try arena.create(table.Parts);
    parts.* = .{ .names = own.names, .types = types };
    var result = t;
    result.parts = parts;
    return result;
}

/// The type that lists, structs and maps have in Arrow files. Null if one inside has none.
fn forArrow(arena: Allocator, t: table.Type) Allocator.Error!?table.Type {
    if (!t.isBoxed()) return t;
    switch (t.form) {
        .wide => return if (t.precision > 38) .{ .kind = .double } else t,
        .uuid, .member, .json, .bits => return .{ .kind = .varchar },
        .list, .record, .map => {
            const types = try arena.alloc(table.Type, t.parts.?.types.len);
            for (types, t.parts.?.types) |*to, x| to.* = try forArrow(arena, x) orelse return null;
            const parts = try arena.create(table.Parts);
            parts.* = .{ .names = t.parts.?.names, .types = types };
            var result = t;
            result.parts = parts;
            return result;
        },
        .big => return .{ .kind = .double },
        .interval, .choice, .clock, .nanos => return null,
        else => return t,
    }
}

fn hasMap(t: table.Type) bool {
    if (t.is(.map)) return true;
    const parts = t.parts orelse return false;
    for (parts.types) |x| if (hasMap(x)) return true;
    return false;
}

fn toFile(db: *Database, t: *const Table, how: *const sql.Write, path: []const u8) !void {
    write.file(db.allocator(), db.io, try db.workers(), t, how, path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NegativeInterval => return db.diag.fail("cannot write {s}: Parquet files have no negative intervals. A cast to VARCHAR helps", .{path}),
        error.NullInMapKey => return db.diag.fail("cannot write {s}: Parquet files have no maps with NULL as a key", .{path}),
        error.ValueOutOfRange => return db.diag.fail("cannot write {s}: it has a value that is too large for the type that its column has in Parquet files", .{path}),
        error.PageAbove2GB => return db.diag.fail("cannot write {s}: a column has more than 2 GB in one group. A smaller ROW_GROUP_SIZE helps", .{path}),
        else => return db.diag.fail("cannot write {s}: {s}", .{ path, @errorName(e) }),
    };
}

/// A folder for each value of some columns, such as year=2024/month=1.
fn partitions(db: *Database, e: *plan.Engine, t: *const Table, how: *const sql.Write) !void {
    const arena = e.arena;
    const by = try arena.alloc(usize, how.partition_by.len);
    for (by, how.partition_by) |*to, name| to.* = t.find(name) orelse return db.noColumn(arena, t, name);
    var rest: std.ArrayList(table.Column) = .empty;
    for (t.columns, 0..) |c, i| if (std.mem.indexOfScalar(usize, by, i) == null) try rest.append(arena, c);
    if (rest.items.len == 0) return db.diag.fail("PARTITION_BY takes all columns, so there is nothing left for the files", .{});
    const cwd = Io.Dir.cwd();
    if (!how.overwrite and !how.clear) if (cwd.openDir(db.io, how.path, .{ .iterate = true })) |dir| {
        defer dir.close(db.io);
        var entries = dir.iterate();
        const first = entries.next(db.io) catch |err| return db.diag.fail("cannot read {s}: {s}", .{ how.path, @errorName(err) });
        if (first != null) return db.diag.fail("{s} is not empty. OVERWRITE_OR_IGNORE writes into it anyway, and OVERWRITE deletes the files in it", .{how.path});
    } else |_| {};

    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(u32)) = .empty;
    var folder: Io.Writer.Allocating = .init(arena);
    for (0..t.rows) |row| {
        folder.clearRetainingCapacity();
        for (by) |i| {
            const c = &t.columns[i];
            encoded(&folder.writer, c.name) catch return error.OutOfMemory;
            folder.writer.writeByte('=') catch return error.OutOfMemory;
            if (c.valid != null and !table.getBit(c.valid.?, row)) {
                folder.writer.writeAll("__HIVE_DEFAULT_PARTITION__") catch return error.OutOfMemory;
            } else {
                var text: Io.Writer.Allocating = .init(arena);
                defer text.deinit();
                write.writePlain(&text.writer, c, row) catch return error.OutOfMemory;
                encoded(&folder.writer, text.written()) catch return error.OutOfMemory;
            }
            folder.writer.writeByte('/') catch return error.OutOfMemory;
        }
        const found = try groups.getOrPut(arena, folder.written());
        if (!found.found_existing) {
            found.key_ptr.* = try arena.dupe(u8, folder.written());
            found.value_ptr.* = .empty;
        }
        try found.value_ptr.append(arena, @intCast(row));
    }
    const left: Table = .{ .name = "", .columns = rest.items, .rows = t.rows };
    // Nothing is lost if the query fails, because all of it is done.
    if (how.clear) try clearFolder(db, arena, how.path);
    for (groups.keys(), groups.values()) |name, rows| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, how.path, "/"), name });
        cwd.createDirPath(db.io, path) catch |err| return db.diag.fail("cannot make the folder {s}: {s}", .{ path, @errorName(err) });
        const file = try std.fmt.allocPrint(arena, "{s}data_0.{s}{s}", .{ path, @tagName(how.format), if (how.format != .parquet and how.compression == .gzip) ".gz" else "" });
        try toFile(db, try e.rowsAt(&left, rows.items), how, file);
    }
}

/// Deletes the files in a folder and in the folders below it. The folders stay, as in DuckDB, and
/// links are deleted if they mean a file. What is behind a link to a folder is not in this folder,
/// so it stays, and so does the link.
fn clearFolder(db: *Database, arena: Allocator, path: []const u8) !void {
    if (std.mem.trimEnd(u8, path, "/").len == 0) return db.diag.fail("OVERWRITE does not delete the files in {s}", .{path});
    const dir = Io.Dir.cwd().openDir(db.io, path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return db.diag.fail("cannot open the folder {s}: {s}", .{ path, @errorName(e) }),
    };
    defer dir.close(db.io);
    clearBelow(db.io, arena, dir, 0) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return db.diag.fail("cannot delete all files in {s}: {s}", .{ path, @errorName(e) }),
    };
}

fn clearBelow(io: Io, arena: Allocator, dir: Io.Dir, depth: usize) !void {
    if (depth > 64) return error.NestedTooDeeply;
    // The folder must not change while it is read.
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
    for (names.items) |name| {
        switch ((try dir.statFile(io, name, .{ .follow_symlinks = false })).kind) {
            .directory => {
                const inner = try dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
                defer inner.close(io);
                try clearBelow(io, arena, inner, depth + 1);
            },
            .sym_link => {
                const target = dir.statFile(io, name, .{}) catch null; // it can lead to nowhere
                if (target == null or target.?.kind != .directory) try dir.deleteFile(io, name);
            },
            else => try dir.deleteFile(io, name),
        }
    }
}

test "OVERWRITE stays in its folder" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "t/a=1/deep", "t/empty", "outside" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][]const u8{ "t/a=1/x.csv", "t/a=1/deep/y", "t/.hidden", "outside/keep", "beside" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "a\n1\n" });
    try tmp.dir.symLink(io, "../outside", "t/folder", .{});
    try tmp.dir.symLink(io, "../outside/keep", "t/file", .{});
    try tmp.dir.symLink(io, "nowhere", "t/broken", .{});
    var db: Database = .{ .gpa = testing.allocator, .io = io, .threads = 1 };
    defer db.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/t", .{tmp.sub_path});
    const run_ = struct {
        fn run_(d: *Database, b: Allocator, text: []const u8) !void {
            var p = try d.parser(b, text);
            while (try p.next()) |statement| _ = try d.execute(b, statement);
        }
    }.run_;
    // A query that fails deletes nothing.
    try testing.expectError(error.Sql, run_(&db, a, try std.fmt.allocPrint(a, "COPY (SELECT 'x'::INTEGER AS a, 1 AS n) TO '{s}' (FORMAT csv, PARTITION_BY (a), OVERWRITE)", .{path})));
    try tmp.dir.access(io, "t/a=1/x.csv", .{});
    // The files of the folder can be what the query reads.
    try run_(&db, a, try std.fmt.allocPrint(a, "COPY (SELECT 2 AS a, a AS n FROM read_csv('{s}/a=1/x.csv', hive_partitioning = false)) TO '{s}' (FORMAT csv, PARTITION_BY (a), OVERWRITE)", .{ path, path }));
    for ([_][]const u8{ "t/a=1/x.csv", "t/a=1/deep/y", "t/.hidden", "t/file", "t/broken" }) |gone| try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, gone, .{ .follow_symlinks = false }));
    for ([_][]const u8{ "t/a=1/deep", "t/empty", "outside/keep", "beside", "t/folder/keep", "t/a=2/data_0.csv" }) |there| try tmp.dir.access(io, there, .{});
}

fn encoded(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    try std.Uri.Component.percentEncode(w, text, struct {
        fn plain(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
        }
    }.plain);
}

/// A name as SQL reads it.
fn writeName(w: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    const plain = for (name, 0..) |c, i| {
        if (!(std.ascii.isLower(c) or c == '_' or (i > 0 and std.ascii.isDigit(c)))) break false;
    } else name.len > 0 and !sql.isReserved(name);
    if (plain) return w.writeAll(name);
    try quoted(w, name, '"');
}

/// The name of a table, which can have a schema in front.
fn writeTableName(w: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    var parts = std.mem.splitScalar(u8, name, '.');
    try writeName(w, parts.first());
    while (parts.next()) |part| {
        try w.writeByte('.');
        try writeName(w, part);
    }
}

fn quoted(w: *Io.Writer, text: []const u8, quote: u8) Io.Writer.Error!void {
    try w.writeByte(quote);
    for (text) |c| {
        if (c == quote) try w.writeByte(quote);
        try w.writeByte(c);
    }
    try w.writeByte(quote);
}

fn writeNames(w: *Io.Writer, names: []const []const u8) Io.Writer.Error!void {
    try w.writeByte('(');
    for (names, 0..) |name, i| {
        if (i > 0) try w.writeAll(", ");
        try writeName(w, name);
    }
    try w.writeByte(')');
}

/// What makes a table that is there again, with its indexes and comments.
pub fn writeTable(w: *Io.Writer, arena: Allocator, t: *const Table) !void {
    try writeTableAlone(w, arena, t);
    for (t.rules.keys) |k| if (k.name.len > 0) try writeIndex(w, t, k.name, k.columns, true);
    for (t.rules.indexes) |i| try writeIndex(w, t, i.name, i.parts, false);
    for (t.rules.comments) |c| {
        try w.writeAll(if (c.column.len == 0) "COMMENT ON TABLE " else "COMMENT ON COLUMN ");
        try writeTableName(w, t.name);
        if (c.column.len > 0) {
            try w.writeByte('.');
            try writeName(w, c.column);
        }
        try w.writeAll(" IS ");
        try quoted(w, c.text, '\'');
        try w.writeAll(";\n");
    }
}

pub fn writeTableAlone(w: *Io.Writer, arena: Allocator, t: *const Table) !void {
    try w.writeAll("CREATE TABLE ");
    try writeTableName(w, t.name);
    try w.writeAll(" (");
    for (t.columns, 0..) |c, i| {
        if (i > 0) try w.writeAll(", ");
        try writeName(w, c.name);
        try w.print(" {s}", .{try c.type.name(arena)});
        if (t.rules.defaultOf(c.name)) |text| try w.print(" DEFAULT ({s})", .{text});
        if (t.rules.generatedOf(c.name)) |text| try w.print(" GENERATED ALWAYS AS ({s})", .{text});
        if (c.not_null) try w.writeAll(" NOT NULL");
    }
    for (t.rules.checks) |text| try w.print(", CHECK ({s})", .{text});
    for (t.rules.foreign) |f| {
        try w.writeAll(", FOREIGN KEY ");
        try writeNames(w, f.columns);
        try w.writeAll(" REFERENCES ");
        try writeTableName(w, f.table);
        try writeNames(w, f.keys);
    }
    for (t.rules.keys) |k| if (k.name.len == 0) {
        try w.writeAll(if (k.primary) ", PRIMARY KEY " else ", UNIQUE ");
        try writeNames(w, k.columns);
    };
    try w.writeAll(");\n");
}

/// The parts are names of columns, or expressions.
pub fn writeIndex(w: *Io.Writer, t: *const Table, name: []const u8, parts: []const []const u8, unique: bool) Io.Writer.Error!void {
    try w.writeAll(if (unique) "CREATE UNIQUE INDEX " else "CREATE INDEX ");
    try writeName(w, name);
    try w.writeAll(" ON ");
    try writeTableName(w, t.name);
    try w.writeByte('(');
    for (parts, 0..) |part, i| {
        if (i > 0) try w.writeAll(", ");
        if (t.find(part) != null) try writeName(w, part) else try w.print("({s})", .{part});
    }
    try w.writeAll(");\n");
}

fn writeDefinition(w: *Io.Writer, d: *const define.Definition) Io.Writer.Error!void {
    try writeDefinitionAlone(w, d);
    if (d.comment.len == 0) return;
    try w.writeAll("COMMENT ON VIEW ");
    try writeTableName(w, d.name);
    try w.writeAll(" IS ");
    try quoted(w, d.comment, '\'');
    try w.writeAll(";\n");
}

pub fn writeDefinitionAlone(w: *Io.Writer, d: *const define.Definition) Io.Writer.Error!void {
    switch (d.kind) {
        .schema => {
            try w.writeAll("CREATE SCHEMA ");
            try writeName(w, d.name);
        },
        .sequence => {
            const next = d.next orelse d.end;
            try w.writeAll("CREATE SEQUENCE ");
            try writeTableName(w, d.name);
            try w.print(" INCREMENT BY {d} MINVALUE {d} MAXVALUE {d} START {d}{s}", .{ d.step, if (d.step > 0) d.low else d.end, if (d.step > 0) d.end else d.low, next, if (d.cycle) " CYCLE" else " NO CYCLE" });
        },
        .view => {
            try w.writeAll("CREATE VIEW ");
            try writeTableName(w, d.name);
            if (d.names.len > 0) {
                try w.writeByte(' ');
                try writeNames(w, d.names);
            }
            try w.print(" AS {s}", .{d.text});
        },
        .macro, .table_macro => {
            try w.writeAll("CREATE MACRO ");
            try writeTableName(w, d.name);
            // The words of a table macro can go on after a comma, unless they are in parentheses.
            const apart = d.kind == .table_macro and d.more.len > 0;
            try writeForm(w, .{ .names = d.names, .defaults = d.defaults, .text = d.text }, d.kind, apart);
            for (d.more) |form| {
                try w.writeAll(", ");
                try writeForm(w, form, d.kind, apart);
            }
        },
        .type => {
            try w.writeAll("CREATE TYPE ");
            try writeTableName(w, d.name);
            try w.print(" AS {s}", .{d.text});
        },
        .prepared, .variable => return,
    }
    try w.writeAll(";\n");
}

fn writeForm(w: *Io.Writer, form: define.Definition.Form, kind: define.Kind, apart: bool) Io.Writer.Error!void {
    try w.writeByte('(');
    for (form.names, form.defaults, 0..) |name, default, i| {
        if (i > 0) try w.writeAll(", ");
        try writeName(w, name);
        if (default.len > 0) try w.print(" := {s}", .{default});
    }
    try w.print(") AS {s}{s}{s}{s}", .{ if (kind == .table_macro) "TABLE " else "", if (apart) "(" else "", form.text, if (apart) ")" else "" });
}

/// What makes the current database again, without its rows.
pub fn writeSchema(db: *Database, arena: Allocator, w: *Io.Writer) !void {
    const kinds = [_]define.Kind{ .schema, .type, .sequence, .macro, .table_macro, .view };
    for (kinds) |kind| {
        // Defaults of tables can use what comes before them, and views read tables.
        if (kind == .view) for (db.tables.items) |*t| if (t.store == db.current and !t.temporary) try writeTable(w, arena, t);
        for (db.definitions.list.items) |*d| if (d.kind == kind and d.store == db.current and !d.temporary) try writeDefinition(w, d);
    }
}

pub fn exportAll(db: *Database, arena: Allocator, path: []const u8, format: sql.Format) !void {
    for (db.definitions.list.items) |d| if (d.kind == .sequence and d.store == db.current and d.next == null) return db.diag.fail("the sequence {s} has no more values, which cannot be written", .{d.name});
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(db.io, path) catch |e| return db.diag.fail("cannot make the folder {s}: {s}", .{ path, @errorName(e) });
    const folder = std.mem.trimEnd(u8, path, "/");
    var schema: Io.Writer.Allocating = .init(arena);
    try writeSchema(db, arena, &schema.writer);
    var load: Io.Writer.Allocating = .init(arena);
    const w = &load.writer;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for (db.tables.items) |*t| {
        if (t.store != db.current or t.temporary) continue;
        // Names of tables can have characters that names of files cannot.
        const name = try std.ascii.allocLowerString(arena, t.name);
        for (name) |*c| if (!std.ascii.isAlphanumeric(c.*) and c.* != '-') {
            c.* = '_';
        };
        var free: []const u8 = name;
        var again: usize = 1;
        while (names.contains(free)) : (again += 1) free = try std.fmt.allocPrint(arena, "{s}_{d}", .{ name, again });
        try names.put(arena, free, {});
        const file = try std.fmt.allocPrint(arena, "{s}/{s}.{s}", .{ folder, free, @tagName(format) });
        var e = try db.engine(arena);
        const from = try arena.create(sql.From);
        from.* = .{ .table = .{ .name = t.name, .alias = t.name, .columns = &.{} } };
        if (t.store) |s| from.table.name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ s.name, t.name });
        const q = try arena.create(sql.Select);
        q.* = .{ .items = &.{.{ .star = null }}, .from = try arena.dupe(*const sql.From, &.{from}) };
        const plain = try change.plainColumns(arena, t);
        if (plain.len > 0) {
            const items = try arena.alloc(sql.SelectItem, plain.len);
            for (items, plain) |*item, own| {
                const e_ = try arena.create(sql.Expr);
                e_.* = .{ .column = .{ .name = own } };
                item.* = .{ .expr = .{ .expr = e_, .name = own, .named = true } };
            }
            q.items = items;
        }
        try toFile(db, try fitting(&e, try e.select(q), format, true), &.{ .path = file, .format = format }, file);
        try w.writeAll("COPY ");
        try writeTableName(w, t.name);
        try w.writeAll(" FROM ");
        try quoted(w, file, '\'');
        try w.writeAll(if (format == .csv) " (FORMAT csv, HEADER, ALLOW_QUOTED_NULLS false);\n" else try std.fmt.allocPrint(arena, " (FORMAT {s});\n", .{@tagName(format)}));
    }
    for ([_][]const u8{ "schema.sql", "load.sql" }, [_][]const u8{ schema.written(), load.written() }) |name, text| {
        const file = try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, name });
        cwd.writeFile(db.io, .{ .sub_path = file, .data = text }) catch |e| return db.diag.fail("cannot write {s}: {s}", .{ file, @errorName(e) });
    }
}

/// Runs the files of an export. They do all or nothing.
pub fn importAll(db: *Database, arena: Allocator, path: []const u8) sql.Error!void {
    const own = db.transaction == null;
    if (own) try db.begin();
    run(db, arena, path) catch |e| {
        if (own) try db.rollback();
        return e;
    };
    if (own) try db.commit();
}

fn run(db: *Database, arena: Allocator, path: []const u8) !void {
    // Names without a schema are in main there.
    const schema = db.schema;
    db.schema = "";
    defer db.schema = schema;
    for ([_][]const u8{ "schema.sql", "load.sql" }) |name| {
        const file = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, path, "/"), name });
        const text = Io.Dir.cwd().readFileAlloc(db.io, file, arena, .limited(1 << 28)) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else db.diag.fail("cannot read {s}: {s}", .{ file, @errorName(e) });
        var p = try db.parser(arena, text);
        while (try p.next()) |statement| switch (statement) {
            .create_table, .create_index, .comment, .define, .copy, .insert => _ = try db.run(arena, statement),
            else => return db.diag.fail("{s} has a statement that does not belong there: {s}", .{ file, @tagName(statement) }),
        };
    }
}
