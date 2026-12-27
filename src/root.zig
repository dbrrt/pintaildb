//! An analytical SQL database in Zig, with no dependency but the standard library.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const Recycler = @import("memory.zig").Recycler;
const sql = @import("sql.zig");
const table = @import("table.zig");
const plan = @import("plan.zig");
const run = @import("run.zig");
const csv = @import("csv.zig");
const write = @import("write.zig");
const Store = @import("store.zig").Store;
const Allocator = std.mem.Allocator;

pub const Diagnostic = sql.Diagnostic;

/// Rows that a query gave. Valid until its arena is freed or the next statement runs.
pub const Result = struct {
    table: *const table.Table,

    pub fn writeCsv(r: Result, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return write.csv(w, r.table, .{});
    }
};

pub const Database = struct {
    gpa: Allocator,
    io: std.Io,
    /// Threads for a statement. May change between statements.
    threads: usize = 1,
    pool: ?*Pool = null,
    /// Memory of queries that is used again.
    recycler: Recycler = .{ .backing = undefined },
    /// Prints the time of every step of a query to stderr.
    profile: bool = false,
    tables: std.ArrayList(table.Table) = .empty,
    /// Files that the last statement has read. Its result can point into them.
    files: std.ArrayList(plan.File) = .empty,
    /// Databases that are files.
    stores: std.ArrayList(*Store) = .empty,
    /// Where names without a database are looked for. Null for the one in memory.
    current: ?*Store = null,
    /// The database that the statement has changed, and that must be written at its end.
    changed: ?*Store = null,
    /// Says what went wrong after `error.Sql`.
    diag: Diagnostic = .{},

    /// The threads start with the first statement that can use them.
    fn workers(db: *Database) Allocator.Error!*Pool {
        if (db.pool) |p| {
            if (p.wanted == db.threads) return p;
            p.destroy();
            db.pool = null;
        }
        db.pool = try .create(db.gpa, db.io, db.threads);
        return db.pool.?;
    }

    pub fn deinit(db: *Database) void {
        if (db.pool) |p| p.destroy();
        db.closeFiles();
        db.files.deinit(db.allocator());
        for (db.tables.items) |*t| t.deinit(db.allocator());
        db.tables.deinit(db.allocator());
        for (db.stores.items) |s| s.close();
        db.stores.deinit(db.allocator());
        db.recycler.deinit();
    }

    fn closeFiles(db: *Database) void {
        for (db.files.items) |*f| f.deinit(db.allocator());
        db.files.clearRetainingCapacity();
    }

    /// Memory of `gpa`, where large blocks are used again. An arena for `execute` is faster on it.
    pub fn allocator(db: *Database) Allocator {
        db.recycler.backing = db.gpa;
        return db.recycler.allocator();
    }

    /// Runs one statement. A SELECT returns its result, which is valid until the
    /// arena is freed or the next statement runs.
    ///
    /// What a statement changes in a database file is there for good once this returns. If it fails,
    /// the file has nothing of it.
    pub fn execute(db: *Database, arena: Allocator, statement: sql.Statement) !?Result {
        db.closeFiles();
        db.changed = null;
        const result = db.run(arena, statement) catch |e| {
            if (db.changed) |s| db.restore(s);
            return e;
        };
        if (db.changed) |s| s.commit(db.tables.items, try db.workers(), &db.diag) catch |e| {
            db.restore(s);
            return e;
        };
        return result;
    }

    /// Goes back to what the file has.
    fn restore(db: *Database, s: *Store) void {
        var ignored: Diagnostic = .{};
        const tables = s.tables(&ignored) catch {
            s.broken = true;
            return;
        };
        defer db.allocator().free(tables);
        db.tables.ensureUnusedCapacity(db.allocator(), tables.len) catch {
            for (tables) |*t| t.deinit(db.allocator());
            s.broken = true;
            return;
        };
        db.forget(s);
        db.tables.appendSliceAssumeCapacity(tables);
    }

    /// Drops the tables of a database file from memory.
    fn forget(db: *Database, s: *Store) void {
        var i: usize = 0;
        while (i < db.tables.items.len) if (db.tables.items[i].store == s) db.dropTable(i) else {
            i += 1;
        };
    }

    /// Opens a database file, or makes one if there is none.
    pub fn attach(db: *Database, path: []const u8, name: ?[]const u8, read_only: bool) !void {
        const as = name orelse std.fs.path.stem(path);
        if (as.len == 0 or std.mem.indexOfScalar(u8, as, '.') != null) return db.diag.fail("the database {s} needs a name without points: ATTACH '...' AS name", .{path});
        if (try db.database(as) != null) return db.diag.fail("there is a database {s} already", .{as});
        const gpa = db.allocator();
        try db.stores.ensureUnusedCapacity(gpa, 1);
        const s = try Store.open(gpa, db.io, &db.diag, as, path, read_only);
        errdefer s.close();
        const tables = try s.tables(&db.diag);
        defer gpa.free(tables);
        errdefer for (tables) |*t| t.deinit(gpa);
        try db.tables.appendSlice(gpa, tables);
        db.stores.appendAssumeCapacity(s);
    }

    /// Names without a database mean this one from now on.
    pub fn use(db: *Database, name: []const u8) !void {
        db.current = try db.database(name) orelse return db.diag.fail("there is no database {s}", .{name});
    }

    /// The outer null means that there is none, and the inner one the database in memory.
    fn database(db: *Database, name: []const u8) !??*Store {
        if (std.ascii.eqlIgnoreCase(name, "memory")) return @as(?*Store, null);
        for (db.stores.items) |s| if (std.ascii.eqlIgnoreCase(s.name, name)) return s;
        // Each database calls its schema so.
        if (std.ascii.eqlIgnoreCase(name, "main") or std.ascii.eqlIgnoreCase(name, "temp")) return db.diag.fail("a database cannot be called {s}", .{name});
        return null;
    }

    /// The database for a new table, and its name there.
    fn target(db: *Database, name: []const u8) !struct { ?*Store, []const u8 } {
        const point = std.mem.indexOfScalar(u8, name, '.') orelse return .{ db.current, name };
        const store = try db.database(name[0..point]) orelse return db.diag.fail("there is no database {s}", .{name[0..point]});
        return .{ store, name[point + 1 ..] };
    }

    /// Has to come before the first change to a table of this database.
    fn changing(db: *Database, store: ?*Store) !void {
        const s = store orelse return;
        if (s.read_only) return db.diag.fail("the database {s} is open for reading only", .{s.name});
        if (s.broken) return db.diag.fail("writing to {s} failed before. DETACH and ATTACH it again to see what it has", .{s.path});
        db.changed = s;
    }

    /// Reads columns from the database file, if they are only there.
    fn fetch(db: *Database, t: *table.Table, targets: ?[]const usize) !void {
        if (targets) |list| {
            for (list) |i| if (t.columns[i].saved.from) |s| try s.load(&t.columns[i], t.rows, try db.workers(), &db.diag);
        } else for (t.columns) |*c| if (c.saved.from) |s| try s.load(c, t.rows, try db.workers(), &db.diag);
    }

    fn run(db: *Database, arena: Allocator, statement: sql.Statement) !?Result {
        switch (statement) {
            .create_table => |c| if (try db.makeRoom(c.name, c.exists)) try db.createTable(c.name, c.columns),
            .attach => |a| {
                const name = a.name orelse std.fs.path.stem(a.path);
                if (a.if_missing and try db.database(name) != null) return null;
                try db.attach(a.path, a.name, a.read_only);
            },
            .detach => |d| {
                const found = try db.database(d.name) orelse return if (d.if_exists) null else db.diag.fail("there is no database {s}", .{d.name});
                const s = found orelse return db.diag.fail("the database in memory cannot be detached", .{});
                if (s == db.current) return db.diag.fail("{s} is the current database. USE another one before", .{d.name});
                db.forget(s);
                _ = db.stores.orderedRemove(std.mem.indexOfScalar(*Store, db.stores.items, s).?);
                s.close();
            },
            .use => |name| try db.use(name),
            // Every statement writes all that it changes.
            .checkpoint => {},
            .show_databases => {
                var e = try db.engine(arena);
                const rows = try arena.alloc([]const []const u8, db.stores.items.len + 1);
                rows[0] = &.{table.databaseName(null)};
                for (rows[1..], db.stores.items) |*row, s| row.* = try arena.dupe([]const u8, &.{s.name});
                return .{ .table = try e.texts(&.{"database_name"}, rows) };
            },
            .copy => |c| {
                const t = try db.find(c.name);
                const file = try plan.OpenFile.open(db.io, &db.diag, c.path);
                defer file.file.close(db.io);
                try db.fetch(t, null);
                try db.changing(t.store);
                try plan.load(db.allocator(), &db.diag, t, file.source, .{ .header = c.header, .delimiter = c.delimiter, .pool = try db.workers() });
            },
            .create_table_as => |c| {
                if (c.exists == .keep and db.position(c.name) != null) return null;
                var e = try db.engine(arena);
                const result = try e.select(c.select);
                const defs = try arena.alloc(sql.ColumnDef, result.columns.len);
                for (defs, result.columns) |*to, from| to.* = .{ .name = from.name, .type = from.declaredType(), .not_null = false };
                // The query may have read the table that is replaced, so that one goes last.
                const before = db.position(c.name);
                if (before != null and c.exists != .replace) return db.diag.fail("the table {s} exists already", .{c.name});
                try db.createTable(c.name, defs);
                errdefer {
                    var t = db.tables.pop().?;
                    t.deinit(db.allocator());
                }
                try table.append(db.allocator(), &db.tables.items[db.tables.items.len - 1], result);
                if (before) |at| db.dropTable(at);
            },
            .insert => |i| try db.insert(arena, i.name, i.columns, i.select),
            .copy_to => |c| {
                var e = try db.engine(arena);
                const result = try e.select(c.select);
                var style: write.Style = .file;
                style.header = c.header;
                style.delimiter = c.delimiter;
                write.csvFile(db.allocator(), db.io, try db.workers(), result, c.path, style) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return db.diag.fail("cannot write {s}: {s}", .{ c.path, @errorName(err) }),
                };
            },
            .drop_table => |d| {
                const at = db.position(d.name) orelse return if (d.if_exists) null else db.noTable(d.name);
                try db.changing(db.tables.items[at].store);
                db.dropTable(at);
            },
            .change => |c| {
                const t = try db.find(c.name);
                const targets = try arena.alloc(usize, c.columns.len);
                const columns = try arena.alloc(table.Column, c.columns.len);
                for (targets, columns, c.columns, 0..) |*to, *column, name, i| {
                    to.* = t.find(name) orelse return db.noColumn(arena, t, name);
                    if (std.mem.indexOfScalar(usize, targets[0..i], to.*) != null) return db.diag.fail("the column {s} is there twice", .{name});
                    column.* = t.columns[to.*];
                }
                var e = try db.engine(arena);
                const found = try e.changes(c.name, c.where, c.values, columns);
                const ids = found.ids orelse all: {
                    const ids = try arena.alloc(u32, t.rows);
                    for (ids, 0..) |*id, i| id.* = @intCast(i);
                    break :all ids;
                };
                if (c.columns.len == 0) {
                    try db.fetch(t, null);
                    try db.changing(t.store);
                    try table.remove(db.allocator(), t, ids);
                } else {
                    for (columns, found.new.columns) |to, from| if (to.not_null) try db.checkNoNull(to.name, from.valid, ids.len);
                    try db.fetch(t, targets);
                    try db.changing(t.store);
                    try table.change(db.allocator(), t, targets, found.new, ids);
                }
            },
            .explain => |q| {
                var notes: std.ArrayList([]const u8) = .empty;
                var e = try db.engine(arena);
                e.profile = db.io;
                e.notes = &notes;
                _ = try e.select(q);
                const rows = try arena.alloc([]const []const u8, notes.items.len);
                for (rows, notes.items) |*row, note| row.* = try arena.dupe([]const u8, &.{note});
                return .{ .table = try e.texts(&.{"step"}, rows) };
            },
            .show_tables => {
                var e = try db.engine(arena);
                var rows: std.ArrayList([]const []const u8) = .empty;
                for (db.tables.items) |t| if (t.store == db.current) try rows.append(arena, try arena.dupe([]const u8, &.{t.name}));
                return .{ .table = try e.texts(&.{"name"}, rows.items) };
            },
            .describe => |name| {
                const t = try db.find(name);
                var e = try db.engine(arena);
                return .{ .table = try e.describe(t.columns) };
            },
            .set_threads => |n| db.threads = n,
            .select => |q| {
                var e = try db.engine(arena);
                return .{ .table = try e.select(q) };
            },
        }
        return null;
    }

    fn engine(db: *Database, arena: Allocator) !plan.Engine {
        return .{ .gpa = db.allocator(), .io = db.io, .files = &db.files, .arena = arena, .pool = try db.workers(), .diag = &db.diag, .catalog = db.catalog(), .profile = if (db.profile) db.io else null };
    }

    fn catalog(db: *const Database) table.Catalog {
        return .{ .tables = db.tables.items, .current = db.current };
    }

    fn insert(db: *Database, arena: Allocator, name: []const u8, names: []const []const u8, q: *const sql.Select) !void {
        const t = try db.find(name);
        var e = try db.engine(arena);
        const wanted = try arena.alloc(table.Column, if (names.len > 0) names.len else t.columns.len);
        const places = try arena.alloc(?usize, t.columns.len);
        @memset(places, null);
        for (wanted, 0..) |*c, i| {
            const at = if (names.len == 0) i else t.find(names[i]) orelse return db.noColumn(arena, t, names[i]);
            if (places[at] != null) return db.diag.fail("the column {s} is there twice", .{names[i]});
            places[at] = i;
            c.* = t.columns[at];
        }
        const rows = try e.selectAs(q, wanted);
        const all: table.Table = .{ .name = "", .columns = try arena.alloc(table.Column, t.columns.len), .rows = rows.rows };
        for (all.columns, t.columns, places) |*to, c, place| {
            if (place) |i| to.* = rows.columns[i] else {
                // Columns that are not named become NULL.
                const zero: table.Values = .{ .w8 = try arena.alloc(i8, rows.rows) };
                @memset(zero.w8, 0);
                const valid = try arena.alloc(u64, table.bitWords(rows.rows));
                @memset(valid, 0);
                to.* = .{ .name = c.name, .type = c.type, .values = zero, .valid = valid, .strings = &.{ .items = &.{""} } };
            }
            if (c.not_null) try db.checkNoNull(c.name, to.valid, rows.rows);
        }
        try db.fetch(t, null);
        try db.changing(t.store);
        try table.append(db.allocator(), t, &all);
    }

    pub fn parser(db: *Database, arena: Allocator, text: []const u8) !sql.Parser {
        return .init(arena, text, &db.diag);
    }

    fn find(db: *Database, name: []const u8) !*table.Table {
        if (db.position(name)) |i| return &db.tables.items[i];
        return db.noTable(name);
    }

    fn noTable(db: *Database, name: []const u8) error{Sql} {
        // Without memory for all names, there are only fewer suggestions.
        var names: [64][]const u8 = undefined;
        const n = @min(names.len, db.tables.items.len);
        for (names[0..n], db.tables.items[0..n]) |*to, t| to.* = t.name;
        return db.diag.missing("table", name, names[0..n]);
    }

    fn noColumn(db: *Database, arena: Allocator, t: *const table.Table, name: []const u8) error{ Sql, OutOfMemory } {
        const names = try arena.alloc([]const u8, t.columns.len);
        for (names, t.columns) |*to, c| to.* = c.name;
        return db.diag.missing("column", name, names);
    }

    fn position(db: *const Database, name: []const u8) ?usize {
        return db.catalog().find(name);
    }

    fn dropTable(db: *Database, at: usize) void {
        var t = db.tables.orderedRemove(at);
        t.deinit(db.allocator());
    }

    fn checkNoNull(db: *Database, name: []const u8, valid: ?[]const u64, rows: usize) !void {
        const v = valid orelse return;
        for (0..rows) |i| if (!table.getBit(v, i)) return db.diag.fail("{s} must not be NULL", .{name});
    }

    /// Whether a new table should be created. Drops the one that it replaces.
    fn makeRoom(db: *Database, name: []const u8, exists: sql.IfExists) !bool {
        const at = db.position(name) orelse return true;
        switch (exists) {
            .fail => return db.diag.fail("the table {s} exists already", .{name}),
            .keep => return false,
            .replace => {
                try db.changing(db.tables.items[at].store);
                db.dropTable(at);
            },
        }
        return true;
    }

    fn createTable(db: *Database, full_name: []const u8, defs: []const sql.ColumnDef) !void {
        for (defs, 0..) |a, i| for (defs[0..i]) |b| if (std.ascii.eqlIgnoreCase(a.name, b.name))
            return db.diag.fail("the column {s} is there twice", .{a.name});
        const store, const name = try db.target(full_name);
        try db.changing(store);
        try db.tables.ensureUnusedCapacity(db.allocator(), 1);
        const owned_name = try db.allocator().dupe(u8, name);
        errdefer db.allocator().free(owned_name);
        const columns = try db.allocator().alloc(table.Column, defs.len);
        errdefer db.allocator().free(columns);
        var done: usize = 0;
        errdefer for (columns[0..done]) |c| db.allocator().free(c.name);
        for (columns, defs) |*c, def| {
            c.* = .{ .name = try db.allocator().dupe(u8, def.name), .type = def.type, .not_null = def.not_null };
            done += 1;
        }
        db.tables.appendAssumeCapacity(.{ .name = owned_name, .columns = columns, .store = store });
    }
};

const testing = std.testing;

const people =
    "CREATE TABLE t (k VARCHAR, n BIGINT, price DECIMAL(15,2), day DATE);";
const people_csv = "k,n,price,day\na,1,1.50,2020-01-01\nb,2,-2.25,2020-02-29\na,3,0.05,2021-12-31\n";

fn check(gpa: Allocator, threads: usize, data: []const u8, query: []const u8, out: *std.Io.Writer) !void {
    var db: Database = .{ .gpa = gpa, .io = testing.io, .threads = threads };
    defer db.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var p = try db.parser(arena.allocator(), people);
    _ = try db.execute(arena.allocator(), (try p.next()).?);
    try plan.load(db.allocator(), &db.diag, &db.tables.items[0], .{ .text = data }, .{ .header = true, .delimiter = ',', .pool = try db.workers(), .block_size = if (data.len < 1000) 7 else 1 << 16 });
    p = db.parser(arena.allocator(), query) catch |e| return explain(&db, e, out);
    const statement = p.next() catch |e| return explain(&db, e, out);
    const result = db.execute(arena.allocator(), statement.?) catch |e| return explain(&db, e, out);
    try result.?.writeCsv(out);
}

fn explain(db: *Database, e: anyerror, out: *std.Io.Writer) !void {
    if (e != error.Sql) return e;
    try out.writeAll(db.diag.message);
}

fn expectQuery(query: []const u8, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try check(testing.allocator, 1, people_csv, query, &out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "aggregates without groups" {
    try expectQuery("SELECT count(*), sum(price) AS s, avg(n), min(day), max(price) FROM t", "count(*),s,avg(n),min(day),max(price)\n3,-0.70,2,2020-01-01,1.50\n");
    try expectQuery("SELECT sum(price * (1 - 0.1)) AS s FROM t WHERE k = 'a' AND n BETWEEN 1 AND 2", "s\n1.350\n");
    try expectQuery("SELECT sum(-n + 10) AS s FROM t WHERE day < DATE '2020-01-01' + 366 OR n = 3", "s\n24\n");
    try expectQuery("SELECT count(*) AS c, sum(n) AS s FROM t WHERE k = 'nobody'", "c,s\n0,NULL\n");
    try expectQuery("SELECT sum(price) AS s FROM t WHERE k <> 'a'", "s\n-2.25\n");
}

test "groups, order and limit" {
    try expectQuery("SELECT k, count(*) AS c, sum(price) AS s FROM t GROUP BY k ORDER BY k DESC", "k,c,s\nb,1,-2.25\na,2,1.55\n");
    try expectQuery("SELECT k, sum(n) AS s FROM t GROUP BY k ORDER BY 2 DESC, k LIMIT 1", "k,s\na,4\n");
    try expectQuery("SELECT k, sum(n) AS s FROM t WHERE n > 5 GROUP BY k", "k,s\n");
}

test "what is not supported is refused by name" {
    try expectQuery("SELECT k, sum(n) FROM t", "k must be in GROUP BY, or inside of an aggregate");
    try expectQuery("SELECT histogram(n) FROM t", "the function histogram is not supported");
    try expectQuery("SELECT sum(k) FROM t", "sum of varchar is not supported");
    try expectQuery("SELECT sum(x) FROM t", "there is no column x");
    try expectQuery("SELECT count(*) FROM t WHERE n", "a condition is needed, but this is bigint");
    try expectQuery("SELECT count(*) FROM t ASOF JOIN t AS u ON true", "ASOF JOIN supports only = and one of >=, >, <= and <");
    try expectQuery("SELECT count(*) FROM t WHERE COLUMNS(*) = 1", "COLUMNS is only supported in the SELECT list yet");
    try expectQuery("SELECT sum(n * 9223372036854775807) FROM t", "a value does not fit in 64 bits");
    // Also if everything is constant, and only if a row needs it.
    try expectQuery("SELECT regexp_matches('a', '(')", "regexp_matches: the regular expression has an error, or needs something that is not supported");
    try expectQuery("SELECT count(*) AS n FROM t WHERE k ~ '('", "regexp_matches: the regular expression has an error, or needs something that is not supported");
    try expectQuery("SELECT CASE WHEN n < 0 THEN chr(n - 100) ELSE 'x' END AS c FROM t LIMIT 1", "c\nx\n");
}

test "short ways to write a query" {
    const t = "CREATE TABLE t AS SELECT * FROM (VALUES (1, 'x', 10), (1, 'y', 20), (2, 'x', 30)) v(a, k, n); ";
    inline for (.{
        .{ "FROM t ORDER BY ALL LIMIT 1", "a,k,n\n1,x,10\n" },
        .{ "FROM t SELECT CASE WHEN a = 1 THEN 1 ELSE 0 END AS c, total: n + 1, ORDER BY total LIMIT 50%", "c,total\n1,11\n" },
        .{ "SELECT * EXCLUDE (k) REPLACE (n * 2 AS n) RENAME (a AS b) FROM t ORDER BY n LIMIT 1", "b,n\n1,20\n" },
        .{ "SELECT max(COLUMNS('^[an]$')) FROM t", "a,n\n2,30\n" },
        .{ "SELECT * EXCLUDE (z) FROM t", "there is no column z to exclude" },
        .{ "SELECT DISTINCT ON (k) k, n FROM t ORDER BY k, n DESC", "k,n\nx,30\ny,20\n" },
        .{ "PIVOT t ON k USING sum(n) GROUP BY a ORDER BY a", "a,x,y\n1,10,20\n2,30,NULL\n" },
        .{ "SELECT * FROM (SELECT a, n FROM t WHERE n = 30) UNPIVOT (v FOR name IN (a, n)) ORDER BY v", "name,v\na,2\nn,30\n" },
        .{ "SELECT a, m FROM (VALUES (1), (2)) x(a), LATERAL (SELECT max(n) AS m FROM t WHERE t.a = x.a) ORDER BY a", "a,m\n1,20\n2,30\n" },
        .{ "SELECT x.b, t.n FROM (VALUES (15), (5)) x(b) ASOF LEFT JOIN t ON x.b >= t.n ORDER BY b", "b,n\n5,NULL\n15,10\n" },
        .{ "SELECT x.b, y.c FROM (VALUES (1), (2)) x(b) POSITIONAL JOIN (VALUES (7)) y(c) ORDER BY b", "b,c\n1,7\n2,NULL\n" },
        .{ "SELECT a FROM t SEMI JOIN (VALUES (2)) y(b) ON t.a = y.b", "a\n2\n" },
        .{ "SELECT n > ALL (SELECT 10) AS x FROM t ORDER BY n LIMIT 2", "x\nfalse\ntrue\n" },
        .{ "SELECT a, (SELECT n FROM t AS s WHERE s.a = t.a) AS n FROM t", "a subquery that is a value gave more than one row" },
        .{ "SELECT 1 AS a INTERSECT ALL SELECT 1 ORDER BY a", "a\n1\n" },
    }) |c| try expectScript(t ++ c[0], c[1]);
}

test "deeply nested and doubling queries are errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "SUMMARIZE ", "DESCRIBE ", "FROM (", "SELECT a: (", "PIVOT (", "UNPIVOT (", "SELECT COLUMNS(lambda c: (" }) |part| {
        const query = try a.alloc(u8, part.len * 20_000);
        for (query, 0..) |*c, i| c.* = part[i % part.len];
        var db: Database = .{ .gpa = testing.allocator, .io = testing.io, .threads = 1 };
        defer db.deinit();
        var p = try db.parser(a, query);
        try testing.expectError(error.Sql, p.next());
    }
    var query: std.Io.Writer.Allocating = .init(a);
    try query.writer.writeAll("SELECT * FROM (SELECT 1 AS c0) t");
    for (1..60) |i| try query.writer.print(", LATERAL (SELECT c{d} + c{d} AS c{d}) l{d}", .{ i - 1, i - 1, i, i });
    var db: Database = .{ .gpa = testing.allocator, .io = testing.io, .threads = 1 };
    defer db.deinit();
    var p = try db.parser(a, query.written());
    try testing.expectError(error.Sql, p.next());
}

/// Runs a query over two small tables with NULLs.
fn expectJoin(query: []const u8, expected: []const u8) !void {
    for ([_]usize{ 1, 3, 1, 3 }, 0..) |threads, round| {
        var db: Database = .{ .gpa = testing.allocator, .io = testing.io, .threads = threads };
        defer db.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.Io.Writer.Allocating = .init(a);
        var p = try db.parser(a, "CREATE TABLE t (id BIGINT, a BIGINT, s VARCHAR); CREATE TABLE u (a BIGINT, s VARCHAR, q DECIMAL(9,2))");
        while (try p.next()) |s| _ = try db.execute(a, s);
        for (db.tables.items, [_][]const u8{ "1,1,x\n2,2,\n3,,y\n4,2,\"x,\"\"\n\"\n5,7,z\n", "1,x,1.50\n2,y,\n2,x,2.25\n,z,9.00\n" }) |*t, text|
            try plan.load(db.allocator(), &db.diag, t, .{ .text = text }, .{ .header = false, .delimiter = ',', .pool = try db.workers(), .block_size = 4, .plain_from = if (round < 2) 1000 else 0 });
        run_: {
            p = db.parser(a, query) catch |e| break :run_ try explain(&db, e, &out.writer);
            const statement = p.next() catch |e| break :run_ try explain(&db, e, &out.writer);
            const result = db.execute(a, statement.?) catch |e| break :run_ try explain(&db, e, &out.writer);
            try result.?.writeCsv(&out.writer);
        }
        try testing.expectEqualStrings(expected, out.written());
    }
}

test "NULL in conditions, groups and results" {
    try expectJoin("SELECT * FROM t WHERE a <> 1", "id,a,s\n2,2,NULL\n4,2,\"x,\"\"\n\"\n5,7,z\n");
    try expectJoin("SELECT id FROM t WHERE NOT (a = 2 AND s = 'x')", "id\n1\n3\n4\n5\n");
    try expectJoin("SELECT id FROM t WHERE a NOT IN (1, NULL)", "id\n");
    try expectJoin("SELECT a, count(*) AS n, count(s) AS c FROM t GROUP BY a ORDER BY a", "a,n,c\n1,1,1\n2,2,1\n7,1,1\nNULL,1,1\n");
    try expectJoin("SELECT id, coalesce(a, 0) + 1 AS b, CASE WHEN s LIKE 'x%' THEN s END AS c FROM t WHERE id < 4", "id,b,c\n1,2,x\n2,3,NULL\n3,1,NULL\n");
}

test "strings that hardly repeat" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db: Database = .{ .gpa = testing.allocator, .io = testing.io, .threads = 3 };
    defer db.deinit();
    var p = try db.parser(a, people);
    _ = try db.execute(a, (try p.next()).?);
    var data: std.Io.Writer.Allocating = .init(a);
    // 20 000 strings, then each of the first 100 again.
    for (0..20_100) |i| try data.writer.print("s{d},{d},1,2020-01-01\n", .{ i % 20_000, i });
    const t = &db.tables.items[0];
    const options: csv.Options = .{ .header = false, .delimiter = ',', .pool = try db.workers(), .block_size = 5000 };
    try plan.load(db.allocator(), &db.diag, t, .{ .text = "s5,1,1,2020-01-01\nx,2,2,2020-01-01\n" }, options);
    try testing.expect(t.columns[0].texts == null);
    try plan.load(db.allocator(), &db.diag, t, .{ .text = data.written() }, options);
    try testing.expect(t.columns[0].texts != null);
    try plan.load(db.allocator(), &db.diag, t, .{ .text = "x,3,3,2020-01-01\n" }, options);
    for ([_][2][]const u8{
        .{ "SELECT count(DISTINCT k) AS n FROM t", "n\n20001\n" },
        .{ "SELECT k, count(*) AS n, sum(price) AS p FROM t GROUP BY k ORDER BY n DESC, k LIMIT 2", "k,n,p\ns5,3,3.00\ns0,2,2.00\n" },
        .{ "SELECT count(*) AS n FROM t WHERE k = 'x' OR k LIKE 's1234%'", "n\n13\n" },
        .{ "SELECT count(*) AS n FROM t a JOIN t b ON a.k = b.k", "n\n20309\n" },
        // The strings of the last rows stand for others that come first.
        .{ "SELECT k, count(*) AS n FROM (SELECT k FROM t WHERE n > 20098) AS z GROUP BY k", "k,n\ns99,1\n" },
    }) |case| {
        for (0..2) |_| {
            var out: std.Io.Writer.Allocating = .init(a);
            p = try db.parser(a, case[0]);
            const result = try db.execute(a, (try p.next()).?);
            try result.?.writeCsv(&out.writer);
            try testing.expectEqualStrings(case[1], out.written());
        }
    }
}

test "set operations, and DISTINCT next to other aggregates" {
    try expectJoin("SELECT a FROM t UNION SELECT a FROM u ORDER BY a", "a\n1\n2\n7\nNULL\n");
    try expectJoin("SELECT a FROM t INTERSECT SELECT a FROM u ORDER BY a", "a\n1\n2\nNULL\n");
    try expectJoin("SELECT s FROM t EXCEPT SELECT s FROM u WHERE s <> 'z' ORDER BY s", "s\n\"x,\"\"\n\"\nz\nNULL\n");
    try expectJoin("SELECT s FROM u UNION ALL VALUES ('new') ORDER BY s LIMIT 2", "s\nnew\nx\n");
    try expectJoin("SELECT count(DISTINCT a) AS a, count(*) AS n, count(DISTINCT s) AS s FROM t", "a,n,s\n3,5,4\n");
}

test "INSERT and CREATE TABLE AS" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db: Database = .{ .gpa = testing.allocator, .io = testing.io };
    defer db.deinit();
    var p = try db.parser(a,
        \\SET threads = 2;
        \\CREATE TABLE t (k VARCHAR, n SMALLINT NOT NULL, p DECIMAL(5,2));
        \\INSERT INTO t VALUES ('a', 1, 2.5), (NULL, 300, NULL);
        \\INSERT INTO t (n, k) SELECT n + 1, k || '!' FROM t;
        \\CREATE TABLE c AS SELECT k, n * 2 AS n FROM t WHERE k IS NOT NULL;
        \\INSERT INTO c SELECT * FROM c;
    );
    while (try p.next()) |s| _ = try db.execute(a, s);
    for ([_][2][]const u8{
        .{ "SELECT * FROM t", "k,n,p\na,1,2.50\nNULL,300,NULL\na!,2,NULL\nNULL,301,NULL\n" },
        .{ "SELECT k, sum(n) AS n FROM c GROUP BY k ORDER BY k", "k,n\na,4\na!,8\n" },
    }) |case| {
        var out: std.Io.Writer.Allocating = .init(a);
        p = try db.parser(a, case[0]);
        try (try db.execute(a, (try p.next()).?)).?.writeCsv(&out.writer);
        try testing.expectEqualStrings(case[1], out.written());
    }
    // What fails changes nothing.
    for ([_][2][]const u8{
        .{ "INSERT INTO t (k) VALUES ('x')", "n must not be NULL" },
        .{ "INSERT INTO t VALUES ('x', 40000, 1)", "a value cannot be cast to bigint, or does not fit in it" },
        .{ "INSERT INTO t VALUES ('x')", "the table needs 3 columns, but there are 1" },
        .{ "CREATE TABLE c AS SELECT 1", "the table c exists already" },
    }) |case| {
        p = try db.parser(a, case[0]);
        try testing.expectError(error.Sql, db.execute(a, (try p.next()).?));
        try testing.expectEqualStrings(case[1], db.diag.message);
        try testing.expectEqual(4, db.tables.items[0].rows);
        try testing.expectEqual(2, db.tables.items.len);
    }
}

test "UPDATE, DELETE and DROP" {
    try expectScript(
        \\CREATE TABLE t (k VARCHAR, s VARCHAR, n INTEGER NOT NULL);
        \\INSERT INTO t VALUES ('a', 'x', 1), (NULL, 'y', 2), ('c', NULL, 3), ('d', 'z', 4);
        \\UPDATE t SET s = k, k = s, n = n * 1000 WHERE n <> 2;
        \\UPDATE t SET s = 'new' || s WHERE s IS NOT NULL AND n > (SELECT min(n) FROM t);
        \\DELETE FROM t WHERE k IS NULL;
        \\SELECT k, s, n, min(n) AS OVER_ FROM t GROUP BY ALL ORDER BY n
    , "k,s,n,OVER_\nx,newa,1000,1000\nz,newd,4000,4000\n");
    // The largest value is known without a scan, also after changes.
    try expectScript("CREATE TABLE t AS SELECT * FROM range(100) x(i); DELETE FROM t WHERE i > 49 OR i < 3; UPDATE t SET i = 20 WHERE i = 49; SELECT min(i) AS a, max(i) AS b, count(*) AS n FROM t", "a,b,n\n3,48,47\n");
    try expectScript("CREATE TABLE t AS SELECT 1 AS i; CREATE OR REPLACE TABLE t AS SELECT i + 1 AS i FROM t; CREATE TABLE IF NOT EXISTS t (x DATE); SELECT * FROM t", "i\n2\n");
    try expectScript("CREATE TABLE t AS SELECT 1 AS i; TRUNCATE t; INSERT INTO t VALUES (5); SELECT * FROM t; ", "i\n5\n");
    try expectScript("CREATE TABLE t AS SELECT 1 AS i; DROP TABLE t; DROP TABLE IF EXISTS t; SELECT * FROM t", "there is no table t");
    try expectScript("CREATE TABLE t (i INTEGER NOT NULL); INSERT INTO t VALUES (1); UPDATE t SET i = NULL; SELECT 1", "i must not be NULL");
    try expectScript("CREATE TABLE t (i INTEGER, s VARCHAR); DESCRIBE t", "column_name,column_type,null,key,default,extra\ni,INTEGER,YES,NULL,NULL,NULL\ns,VARCHAR,YES,NULL,NULL,NULL\n");
}

/// Runs statements and compares what the last one gives, or the first error.
fn expectScript(script: []const u8, expected: []const u8) !void {
    for ([_]usize{ 1, 3 }) |threads| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var db: Database = .{ .gpa = testing.allocator, .io = testing.io, .threads = threads };
        defer db.deinit();
        var out: std.Io.Writer.Allocating = .init(a);
        var p = try db.parser(a, script);
        while (p.next() catch |e| failed: {
            try explain(&db, e, &out.writer);
            break :failed null;
        }) |statement| {
            const result = db.execute(a, statement) catch |e| {
                try explain(&db, e, &out.writer);
                break;
            };
            out.clearRetainingCapacity();
            if (result) |r| try r.writeCsv(&out.writer);
        }
        try testing.expectEqualStrings(expected, out.written());
    }
}

test "window functions" {
    try expectQuery("SELECT avg(CAST(4.1 AS DECIMAL(9,3))) AS a FROM t", "a\n4.1\n");
    try expectQuery("SELECT CAST(4.1 AS DECIMAL(9,3)) AS k, avg(CAST(4.1 AS DECIMAL(9,3))) AS a FROM t GROUP BY 1", "k,a\n4.100,4.1\n");
    try expectQuery("SELECT DISTINCT avg(CAST(4.1 AS DECIMAL(9,3))) OVER (ORDER BY n) AS a FROM t", "a\n4.1\n");
    const t = "CREATE TABLE t (g VARCHAR, i INTEGER, v INTEGER); INSERT INTO t VALUES ('a', 1, 10), ('b', 2, 5), ('a', 3, NULL), ('a', 4, 10), ('b', 5, 7); ";
    try expectScript(t ++ "SELECT i, row_number() OVER (PARTITION BY g ORDER BY i) AS n, rank() OVER (ORDER BY v) AS r, sum(v) OVER (ORDER BY i) AS s, lag(v, 1, 0) OVER w AS l FROM t WINDOW w AS (PARTITION BY g ORDER BY i) ORDER BY i", "i,n,r,s,l\n1,1,3,10,0\n2,1,1,15,0\n3,2,5,15,10\n4,3,3,25,NULL\n5,2,2,32,5\n");
    try expectScript(t ++ "SELECT i, max(v) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS m, count(*) OVER (ORDER BY v RANGE BETWEEN 2 PRECEDING AND CURRENT ROW) AS c FROM t ORDER BY i", "i,m,c\n1,10,2\n2,10,1\n3,10,1\n4,10,2\n5,10,2\n");
    try expectScript(t ++ "SELECT g, i FROM t QUALIFY row_number() OVER (PARTITION BY g ORDER BY i DESC) = 1 ORDER BY g", "g,i\na,4\nb,5\n");
    try expectScript(t ++ "SELECT g, sum(v) AS s, rank() OVER (ORDER BY sum(v) DESC) AS r FROM t GROUP BY g ORDER BY r", "g,s,r\na,20,1\nb,12,2\n");
    try expectScript(t ++ "SELECT count(*) AS n, max(r) AS m FROM (SELECT row_number() OVER (ORDER BY i) AS r FROM t WHERE i > 9) x", "n,m\n0,NULL\n");
    try expectScript(t ++ "SELECT i FROM t WHERE row_number() OVER (ORDER BY i) = 1", "a window function is not allowed in WHERE");
}

test "text" {
    const t = "CREATE TABLE t (i INTEGER, s VARCHAR, d DATE, p DECIMAL(8,2), x DOUBLE); INSERT INTO t VALUES (1, 'a', DATE '2024-02-03', 1.5, 2), (-2, NULL, NULL, -0.05, 1e20), (300, '17', DATE '2020-01-01', NULL, NULL); ";
    try expectScript(t ++ "SELECT i || '-' || s AS a, concat(s, ':', p) AS b, i::VARCHAR AS c, x::VARCHAR AS d, d::VARCHAR AS e FROM t", "a,b,c,d,e\n1-a,a:1.50,1,2.0,2024-02-03\nNULL,:-0.05,-2,1e+20,NULL\n300-17,17:,300,NULL,2020-01-01\n");
    try expectScript(t ++ "SELECT TRY_CAST(s AS INTEGER) AS a, TRY_CAST(i AS TINYINT) AS b, TRY_CAST(x AS BIGINT) AS c FROM t", "a,b,c\nNULL,1,2\nNULL,-2,NULL\n17,NULL,NULL\n");
    try expectScript(t ++ "SELECT CAST(s AS INTEGER) AS a FROM t WHERE i = 300", "a\n17\n");
    try expectScript(t ++ "SELECT CAST(s AS INTEGER) AS a FROM t", "a value cannot be cast to bigint, or does not fit in it");
    try expectScript(t ++ "SELECT CAST(i AS TINYINT) AS a FROM t", "a value cannot be cast to bigint, or does not fit in it");
    try expectScript(t ++ "SELECT count(*) AS n FROM t WHERE s || i = 'a1' AND i || d = '12024-02-03'", "n\n1\n");
    try expectScript("SELECT substring('hällo', -4, 2) AS a, substring('hello', 0, 2) AS b, left('hällo', -1) AS c, right('hällo', 4) AS d, replace('abcab', 'ab', 'x') AS e, strpos('hällo', 'l') AS f, contains('abc', 'bc') AS g", "a,b,c,d,e,f,g\näl,h,häll,ällo,xcx,3,true\n");
}

test "recursive queries" {
    try expectScript("WITH RECURSIVE t(a, b) AS (SELECT 1, 'x' UNION ALL SELECT a + 1, b || 'y' FROM t WHERE a < 4) SELECT * FROM t", "a,b\n1,x\n2,xy\n3,xyy\n4,xyyy\n");
    try expectScript("WITH RECURSIVE t AS (SELECT 1 AS n UNION SELECT (n * 2) % 7 FROM t) SELECT * FROM t", "n\n1\n2\n4\n");
    try expectScript("WITH RECURSIVE t AS (SELECT 1 AS n UNION ALL SELECT n + 1 FROM t) SELECT n FROM t LIMIT 3", "n\n1\n2\n3\n");
    try expectScript("WITH RECURSIVE t AS (SELECT n + 1 AS n FROM t) SELECT * FROM t", "t can only read itself on the right side of UNION, without ORDER BY or LIMIT");
    try expectScript("WITH RECURSIVE t AS (SELECT 9223372036854775806 AS n UNION ALL SELECT n + 1 FROM t) SELECT * FROM t", "a value does not fit in 64 bits");
}

test "reading files in FROM" {
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(testing.io, .{ .sub_path = "a.csv", .data = "id;name;day\n1;x;2024-01-05\n2;;2024-02-06\n" });
    try dir.dir.writeFile(testing.io, .{ .sub_path = "bad.csv", .data = "a,b\n1,2\n3\n" });
    var buffer: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{dir.sub_path});
    for ([_][3][]const u8{
        .{ "SELECT a.name, id + 1 AS n, year(day) AS y FROM '", "/a.csv'", "name,n,y\nx,2,2024\nNULL,3,2024\n" },
        .{ "SELECT count(*) AS n, min(column0) AS m FROM read_csv('", "/a.csv', header = false, all_varchar = true)", "n,m\n3,1\n" },
        .{ "WITH RECURSIVE t AS (SELECT 0 AS n UNION ALL SELECT n + 1 FROM t JOIN read_csv('", "/a.csv') f ON f.id = n + 1) SELECT max(n) AS m FROM t", "m\n2\n" },
        .{ "SELECT * FROM '", "/a.csv' WHERE id = 'x'", "'x' cannot be cast to bigint" },
        .{ "SELECT * FROM read_csv('", "/a.csv', skip = 1)", "read_csv does not support skip yet" },
    }) |c| {
        const script = try std.mem.concat(testing.allocator, u8, &.{ c[0], path, c[1] });
        defer testing.allocator.free(script);
        try expectScript(script, c[2]);
    }
}

test "reading Parquet files" {
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(testing.io, .{ .sub_path = "a.parquet", .data = @embedFile("testdata/zstd.parquet") });
    try dir.dir.writeFile(testing.io, .{ .sub_path = "a.data", .data = @embedFile("testdata/snappy.parquet") });
    try dir.dir.writeFile(testing.io, .{ .sub_path = "bad.parquet", .data = "PAR1 but not really PAR1" });
    var buffer: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{dir.sub_path});
    for ([_][3][]const u8{
        .{ "SELECT count(*) AS n, sum(id) AS id, sum(small) AS small, sum(price) AS price, max(day) AS day, max(us) AS us, sum(x) AS x, count(s) AS s, max(s) AS last, count(DISTINCT text) AS texts FROM '", "/a.parquet'", "n,id,small,price,day,us,x,s,last,texts\n300,44850,514,74550.50,2024-10-26,2024-01-16 23:43:00,5606.25,276,Zürich,300\n" },
        .{ "SELECT a.s, count(*) AS n FROM '", "/a.parquet' WHERE price < 0 GROUP BY a.s ORDER BY n, s", "s,n\nNULL,6\nBasel,21\nBern,22\nZürich,22\n" },
        .{ "SELECT text FROM read_parquet('", "/a.data') p WHERE p.id = 7", "text\nrow number 49\n" },
        .{ "SELECT count(*) AS n FROM '", "/a.parquet'", "n\n300\n" },
        .{ "CREATE TABLE t (id INTEGER, small BIGINT, price DECIMAL(12,3), day DATE, us TIMESTAMP, x DOUBLE, ok BOOLEAN, s VARCHAR, text VARCHAR); COPY t FROM '", "/a.data' (FORMAT parquet); SELECT id, small, price, ok, s FROM t WHERE id IN (0, 299)", "id,small,price,ok,s\n0,NULL,-50.000,NULL,NULL\n299,4,844.010,false,NULL\n" },
        .{ "SELECT * FROM read_parquet('", "/a.data', union_by_name = true)", "read_parquet does not support options yet" },
        .{ "COPY (SELECT 1 AS a) TO '", "/b.parquet'", "writing Parquet files is not supported yet" },
    }) |c| {
        const script = try std.mem.concat(testing.allocator, u8, &.{ c[0], path, c[1] });
        defer testing.allocator.free(script);
        try expectScript(script, c[2]);
    }
    const script = try std.mem.concat(testing.allocator, u8, &.{ "SELECT * FROM '", path, "/bad.parquet'" });
    defer testing.allocator.free(script);
    const message = try std.mem.concat(testing.allocator, u8, &.{ path, "/bad.parquet is not a Parquet file, or is damaged: the footer cannot be read" });
    defer testing.allocator.free(message);
    try expectScript(script, message);
}

test "timestamps" {
    try expectScript("CREATE TABLE t (a TIMESTAMP); INSERT INTO t VALUES ('2024-02-29 23:59:59.25'), (TIMESTAMP '1969-12-31 12:00:00'), (DATE '2024-01-01'), (NULL); SELECT a, a + INTERVAL 12 MONTH AS b, date_trunc('week', a) AS c, a::DATE AS d, hour(a) AS h FROM t", "a,b,c,d,h\n2024-02-29 23:59:59.25,2025-02-28 23:59:59.25,2024-02-26 00:00:00,2024-02-29,23\n1969-12-31 12:00:00,1970-12-31 12:00:00,1969-12-29 00:00:00,1969-12-31,12\n2024-01-01 00:00:00,2025-01-01 00:00:00,2024-01-01 00:00:00,2024-01-01,0\nNULL,NULL,NULL,NULL,NULL\n");
    try expectScript("SELECT TIMESTAMP '2024-01-01 25:00:00' AS a", "'2024-01-01 25:00:00' is not a timestamp");
    try expectScript("SELECT DATE '9999-12-31' + INTERVAL 300000 YEAR AS a", "an interval goes up to 100000 years");
    try expectScript("SELECT TIMESTAMP '2024-01-01 00:00:00' + INTERVAL 2000000000 DAY AS a", "an interval goes up to 100000 years");
    try expectScript("SELECT DATE '2024-01-01' + 40000000 + INTERVAL 1 DAY AS a", "a date or timestamp is out of range");
    try expectScript("SELECT strftime(TIMESTAMP '2024-05-07 03:04:05', '%Y/%m/%d %H:%M:%S') AS a, date_diff('month', DATE '2024-05-31', DATE '2024-06-01') AS b", "a,b\n2024/05/07 03:04:05,1\n");
}

test "joins" {
    try expectJoin("SELECT id, q FROM t JOIN u ON t.a = u.a ORDER BY id, q", "id,q\n1,1.50\n2,2.25\n2,NULL\n4,2.25\n4,NULL\n");
    try expectJoin("SELECT id, u.s FROM t LEFT JOIN u ON t.a = u.a AND q > 1 ORDER BY id", "id,s\n1,x\n2,x\n3,NULL\n4,x\n5,NULL\n");
    try expectJoin("SELECT count(*) AS n FROM t, u", "n\n20\n");
    try expectJoin("SELECT id, q FROM t RIGHT JOIN u ON t.a = u.a AND q > 1 ORDER BY id, q", "id,q\n1,1.50\n2,2.25\n4,2.25\nNULL,9.00\nNULL,NULL\n");
    try expectJoin("SELECT a, t.s, u.s FROM t FULL JOIN u USING (a) WHERE id IS NULL OR u.a IS NULL ORDER BY a", "a,s,s\n7,z,NULL\nNULL,y,NULL\nNULL,NULL,z\n");
    try expectJoin("SELECT * FROM t NATURAL JOIN u", "id,a,s,q\n1,1,x,1.50\n");
    try expectJoin("SELECT id FROM t, u WHERE t.a < u.a AND t.s = u.s", "id\n1\n");
}

test "subqueries" {
    try expectJoin("SELECT id FROM t WHERE a IN (SELECT a FROM u)", "id\n1\n2\n4\n");
    try expectJoin("SELECT id FROM t WHERE a NOT IN (SELECT a FROM u)", "id\n");
    try expectJoin("SELECT id FROM t WHERE NOT EXISTS (SELECT * FROM u WHERE u.a = t.a AND u.s <> t.s)", "id\n1\n2\n3\n5\n");
    try expectJoin("SELECT id FROM t WHERE id > (SELECT max(q) FROM u WHERE u.a = t.a)", "id\n4\n");
    try expectJoin("WITH g AS (SELECT a, sum(q) AS q FROM u GROUP BY a) SELECT (SELECT max(q) FROM g) AS m, count(*) AS n FROM g", "m,n\n9.00,3\n");
    try expectJoin("SELECT id FROM t WHERE a = (SELECT a FROM u)", "a subquery that is a value gave more than one row");
}

test "conditions and columns of subqueries" {
    // A condition on what is counted cannot move, one on the key can.
    try expectQuery("SELECT c FROM (SELECT n, count(*) AS c FROM t GROUP BY n) x WHERE n = 1 AND c > 0", "c\n1\n");
    // Without its only aggregate, the subquery would have a row for each row.
    try expectQuery("SELECT count(*) AS c FROM (SELECT 1 AS one, sum(n) AS s FROM t) x", "c\n1\n");
    // Names that count the columns keep them in place.
    try expectQuery("WITH c AS (SELECT k, n, n + 1 AS m FROM t WHERE n = 1) SELECT z FROM c AS r(x, y, z)", "z\n2\n");
    // Two readers with different conditions, and one that has none.
    try expectQuery("WITH c AS (SELECT n FROM t) SELECT x.n, y.n AS m FROM c x, c y WHERE x.n = 1 AND y.n = 2", "n,m\n1,2\n");
    try expectQuery("WITH c AS (SELECT n FROM t) SELECT count(*) AS a, (SELECT count(*) FROM c) AS b FROM c x WHERE x.n = 1", "a,b\n1,3\n");
    // The rows that lose their partner have NULL, and are dropped by the same condition.
    try expectQuery("SELECT x.n FROM (SELECT n FROM t) x LEFT JOIN (SELECT n FROM t) y ON x.n = y.n WHERE y.n = 2", "n\n2\n");
    try expectQuery("SELECT count(*) AS c FROM (SELECT n FROM t LIMIT 0) x WHERE n = 1", "c\n0\n");
}

test "text that is made from the codes of a column" {
    try expectQuery("SELECT x.a FROM (SELECT concat('p', k) AS a FROM t) x ORDER BY a LIMIT 1", "a\npa\n");
    try expectQuery("SELECT a, z FROM (SELECT concat('p', k) AS a, 0 AS z FROM t UNION ALL SELECT concat('q', k), 1 FROM t) x WHERE z = 1 ORDER BY a LIMIT 1", "a,z\nqa,1\n");
}

test "outer joins that lose their partners" {
    const join = "SELECT x.n, y.n AS m FROM (SELECT n FROM t WHERE n < 3) x {s} JOIN (SELECT n FROM t WHERE n > 1) y ON x.n = y.n {s} ORDER BY 1, 2";
    try expectQuery(std.fmt.comptimePrint(join, .{ "LEFT", "WHERE y.n > 0" }), "n,m\n2,2\n");
    try expectQuery(std.fmt.comptimePrint(join, .{ "LEFT", "WHERE y.n IS NULL" }), "n,m\n1,NULL\n");
    try expectQuery(std.fmt.comptimePrint(join, .{ "FULL", "WHERE x.n > 0" }), "n,m\n1,NULL\n2,2\n");
    try expectQuery(std.fmt.comptimePrint(join, .{ "FULL", "WHERE y.n > 0" }), "n,m\n2,2\nNULL,3\n");
    try expectQuery(std.fmt.comptimePrint(join, .{ "FULL", "WHERE x.n > 0 OR y.n > 0" }), "n,m\n1,NULL\n2,2\nNULL,3\n");
    try expectQuery("SELECT x.n FROM (SELECT n FROM t) x LEFT JOIN (SELECT n FROM t WHERE n > 1) y ON x.n = y.n WHERE y.n IS NULL", "n\n1\n");
}

test "damaged rows change nothing" {
    var db: Database = .{ .gpa = testing.allocator, .io = testing.io };
    defer db.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p = try db.parser(arena.allocator(), people);
    _ = try db.execute(arena.allocator(), (try p.next()).?);
    const t = &db.tables.items[0];
    for ([_][]const u8{ "a,1,1.5", "a,1,1.5,2020-01-01,x", "a,x,1.5,2020-01-01", "a,1,1.555,2020-01-01", "\"a\"b,1,1.5,2020-01-01", "a,1,1,2020-02-30" }) |row| {
        const text = try std.fmt.allocPrint(arena.allocator(), "a,1,1.5,2020-01-01\n{s}\n", .{row});
        for ([_]usize{ 1, 5, 19, 20, 1000 }) |block_size| {
            try testing.expectError(error.Sql, plan.load(db.allocator(), &db.diag, t, .{ .text = text }, .{ .header = false, .delimiter = ',', .pool = try db.workers(), .block_size = block_size }));
            try testing.expect(std.mem.startsWith(u8, db.diag.message, "line 2:"));
            try testing.expectEqual(0, t.rows);
        }
    }
}

test "threads agree with a plain loop" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var random: std.Random.DefaultPrng = .init(1);
    var data: std.Io.Writer.Allocating = .init(a);
    try data.writer.writeAll("k,n,price,day\n");
    const groups = 5000;
    var counts: [groups]i64 = @splat(0);
    var sums: [groups]i64 = @splat(0);
    for (0..200_001) |_| {
        const n = random.random().uintLessThan(usize, groups);
        const cents = random.random().intRangeAtMost(i64, 0, 100_000);
        try data.writer.print("x,{d},{d}.{d:0>2},2020-01-01\n", .{ n, @as(u64, @intCast(cents)) / 100, @as(u64, @intCast(cents)) % 100 });
        if (cents < 70_000) {
            counts[n] += 1;
            sums[n] += cents;
        }
    }
    var expected: std.Io.Writer.Allocating = .init(a);
    try expected.writer.writeAll("n,c,s\n");
    for (counts, sums, 0..) |c, s, n| if (c > 0)
        try expected.writer.print("{d},{d},{d}.{d:0>2}\n", .{ n, c, @as(u64, @intCast(s)) / 100, @as(u64, @intCast(s)) % 100 });
    for ([_]usize{ 1, 4 }) |threads| {
        var out: std.Io.Writer.Allocating = .init(a);
        try check(testing.allocator, threads, data.written(), "SELECT n, count(*) AS c, sum(price) AS s FROM t WHERE price < 700 GROUP BY n ORDER BY n", &out.writer);
        try testing.expectEqualStrings(expected.written(), out.written());
    }
}

test "lines are found in blocks of any size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "\n", "\r\n" }) |newline| for ([_]bool{ true, false }) |ends| {
        const text = try std.mem.concat(a, u8, &.{ "k,n,price,day", newline, "a,-9223372036854775808,-0.5,2020-01-01", newline, ",9223372036854775807,1234567890123.45,1969-12-31", newline, "long string,0,0,2020-01-01", if (ends) newline else "" });
        for (1..text.len + 2) |block_size| {
            var db: Database = .{ .gpa = testing.allocator, .io = testing.io, .threads = 1 + block_size % 3 };
            defer db.deinit();
            var p = try db.parser(a, people ++ "SELECT k, sum(n) AS n, sum(price) AS p, min(day) AS d FROM t GROUP BY k ORDER BY k");
            _ = try db.execute(a, (try p.next()).?);
            // A second load widens what the first one stored.
            try plan.load(db.allocator(), &db.diag, &db.tables.items[0], .{ .text = "a,1,0,2020-01-02\n" }, .{ .header = false, .delimiter = ',', .pool = try db.workers() });
            try plan.load(db.allocator(), &db.diag, &db.tables.items[0], .{ .text = text }, .{ .header = true, .delimiter = ',', .pool = try db.workers(), .block_size = block_size });
            var out: std.Io.Writer.Allocating = .init(a);
            const result = try db.execute(a, (try p.next()).?);
            try result.?.writeCsv(&out.writer);
            try testing.expectEqualStrings("k,n,p,d\na,-9223372036854775807,-0.50,2020-01-01\nlong string,0,0.00,2020-01-01\nNULL,9223372036854775807,1234567890123.45,1969-12-31\n", out.written());
        }
    };
}

test "sparse keys, negative keys and several keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Factor 1 is addressed directly, and the other one goes through the hash table.
    for ([_]i64{ 1, 1_000_000_007 }) |factor| {
        var data: std.Io.Writer.Allocating = .init(a);
        try data.writer.writeAll("k,n,price,day\n");
        const rows = 300_000;
        for (0..rows) |i| try data.writer.print("{s},{d},{d},2020-01-0{d}\n", .{
            if (i % 2 == 0) "even" else "odd", (@as(i64, @intCast(i % 3000)) - 1500) * factor, i % 7, 1 + i % 2,
        });
        for ([_]usize{ 1, 5 }) |threads| {
            var out: std.Io.Writer.Allocating = .init(a);
            try check(testing.allocator, threads, data.written(), "SELECT k, n, day, count(*) AS c, max(price) AS m, min(price) AS l, avg(price) AS a FROM t GROUP BY n, day, k ORDER BY n, k LIMIT 2", &out.writer);
            const expected = try std.fmt.allocPrint(a, "k,n,day,c,m,l,a\neven,{d},2020-01-01,100,6.00,0.00,", .{-1500 * factor});
            try testing.expect(std.mem.startsWith(u8, out.written(), expected));
            out.clearRetainingCapacity();
            try check(testing.allocator, threads, data.written(), "SELECT n, day, count(*) AS c FROM t GROUP BY n, day", &out.writer);
            try testing.expectEqual(3001, std.mem.count(u8, out.written(), "\n"));
            try testing.expectEqual(3000, std.mem.count(u8, out.written(), ",100\n"));
        }
    }
}

test "many keys that hardly repeat" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var data: std.Io.Writer.Allocating = .init(a);
    try data.writer.writeAll("k,n,price,day\n");
    // Every key comes twice, far apart, in an order that is not sorted.
    const half = 150_000;
    for (0..2 * half) |i| try data.writer.print("x,{d},{d},2020-01-01\n", .{ (i % half) * 7919 % half * 1_000_003, i / half + i % half });
    for ([_]usize{ 1, 4 }) |threads| {
        var out: std.Io.Writer.Allocating = .init(a);
        try check(testing.allocator, threads, data.written(), "SELECT n, count(*) AS c, sum(price) AS s, min(price) AS l, max(price) AS m FROM t GROUP BY n ORDER BY s, n LIMIT 2", &out.writer);
        try testing.expectEqualStrings("n,c,s,l,m\n0,2,1.00,0.00,1.00\n7919023757,2,3.00,1.00,2.00\n", out.written());
        out.clearRetainingCapacity();
        try check(testing.allocator, threads, data.written(), "SELECT n, count(*) AS c FROM t GROUP BY n", &out.writer);
        try testing.expectEqual(half, std.mem.count(u8, out.written(), ",2\n"));
    }
}

test "sorted keys with gaps" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var data: std.Io.Writer.Allocating = .init(a);
    try data.writer.writeAll("k,n,price,day\n");
    // Neighbouring morsels share groups, and one group is far from its place.
    const rows = 200_000;
    for (0..rows) |i| try data.writer.print("x,{d},{d},2020-01-01\n", .{ if (i == 7) 199_998 else i / 3 * 3, i % 3 });
    for ([_]usize{ 1, 4 }) |threads| {
        var out: std.Io.Writer.Allocating = .init(a);
        const query = "SELECT n, count(*) AS c, sum(price) AS s, min(price) AS l, max(price) AS m FROM t GROUP BY n ORDER BY ";
        try check(testing.allocator, threads, data.written(), query ++ "c DESC, n LIMIT 2", &out.writer);
        try testing.expectEqualStrings("n,c,s,l,m\n0,3,3.00,0.00,2.00\n3,3,3.00,0.00,2.00\n", out.written());
        out.clearRetainingCapacity();
        try check(testing.allocator, threads, data.written(), query ++ "c, n LIMIT 2", &out.writer);
        try testing.expectEqualStrings("n,c,s,l,m\n6,2,2.00,0.00,2.00\n0,3,3.00,0.00,2.00\n", out.written());
        out.clearRetainingCapacity();
        try check(testing.allocator, threads, data.written(), "SELECT n, count(*) AS c FROM t GROUP BY n", &out.writer);
        try testing.expectEqual(1 + (rows + 2) / 3, std.mem.count(u8, out.written(), "\n"));
    }
}

test "conditions decided by the range of a column" {
    try expectQuery("SELECT count(*) AS c FROM t WHERE n < 100 AND n >= 1", "c\n3\n");
    try expectQuery("SELECT count(*) AS c FROM t WHERE n > 3 OR price < -2.25", "c\n0\n");
    try expectQuery("SELECT count(*) AS c FROM t WHERE 2 <= n AND n <> 1000", "c\n2\n");
    try expectQuery("SELECT count(*) AS c FROM t WHERE 1 = 2", "c\n0\n");
    try expectQuery("SELECT count(*) AS c FROM t WHERE n * 9223372036854775807 > 0 AND n > 0", "a value does not fit in 64 bits");
    // What another condition or CASE passes over is no error.
    try expectQuery("SELECT count(*) AS c FROM t WHERE n * 9223372036854775807 > 0 OR n > 0", "c\n3\n");
    try expectQuery("SELECT count(*) AS c FROM t WHERE n = 1 AND n * 9223372036854775807 > 0", "c\n1\n");
    try expectQuery("SELECT sum(CASE WHEN n = 1 THEN n * 9223372036854775807 END) AS s FROM t", "s\n9223372036854775807\n");
    try expectQuery("SELECT sum(CASE WHEN n <> 1 THEN n * 9223372036854775807 END) AS s FROM t", "a value does not fit in 64 bits");
    try expectQuery("SELECT k, count(*) AS c FROM t GROUP BY k LIMIT 0", "k,c\n");
}

test "running out of memory leaks nothing" {
    const Case = struct {
        fn once(gpa: Allocator) !void {
            var buffer: [256]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            try check(gpa, 1, people_csv, "SELECT k, sum(price * n) AS s FROM t WHERE n < 3 GROUP BY k ORDER BY k", &out);
        }

        fn nested(gpa: Allocator) !void {
            var buffer: [256]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            try check(gpa, 1, people_csv, "WITH c AS (SELECT k, n, price FROM t UNION ALL SELECT k, 1, 0 FROM t) SELECT x.k FROM c x, c y WHERE x.n = y.n AND x.n = 1 ORDER BY x.k", &out);
        }

        fn changed(gpa: Allocator) !void {
            var buffer: [4096]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            try check(gpa, 1, people_csv, "PIVOT (SELECT * EXCLUDE (day) FROM t) ON k USING sum(n), string_agg(regexp_replace(k, 'a+', 'x'), '-') GROUP BY price", &out);
        }

        fn nearest(gpa: Allocator) !void {
            var buffer: [4096]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            try check(gpa, 1, people_csv, "SELECT upper(x.k), y.n FROM t x ASOF LEFT JOIN t y ON x.k = y.k AND x.day > y.day EXCEPT ALL SELECT 'A', 1", &out);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.once, .{});
    try testing.checkAllAllocationFailures(testing.allocator, Case.changed, .{});
    try testing.checkAllAllocationFailures(testing.allocator, Case.nearest, .{});
    try testing.checkAllAllocationFailures(testing.allocator, Case.nested, .{});
}

test "damaged queries do not crash" {
    const queries = [_][]const u8{
        "SELECT k, sum(price * (1 - n)) AS s, count(*) FROM t WHERE day <= DATE '2020-02-29' AND k <> 'b' GROUP BY k ORDER BY 2 DESC LIMIT 3",
        "SELECT * EXCLUDE (k) REPLACE (n + 1 AS n) RENAME (day AS d), COLUMNS('^p') * 2 AS x FROM t SEMI JOIN t AS u ON t.n = u.n ORDER BY ALL",
        "SELECT * FROM t PIVOT (max(price), min(n) AS m FOR k IN ('a', 'b') GROUP BY day) LIMIT 50%",
        "FROM (UNPIVOT (SELECT n, price FROM t) ON n, price INTO NAME k VALUE v) SELECT k: v, (1, n) = (n, 1)",
        "SELECT DISTINCT ON (k) k, l.m, n > ANY (SELECT 1) FROM t ASOF JOIN t AS u ON t.n >= u.n, LATERAL (SELECT t.n + 1 AS m) l",
    };
    var random: std.Random.DefaultPrng = .init(2);
    const r = random.random();
    for (queries) |query| for (0..1500) |_| {
        var buffer: [200]u8 = undefined;
        const damaged = buffer[0..query.len];
        @memcpy(damaged, query);
        for (0..r.intRangeAtMost(usize, 1, 4)) |_|
            damaged[r.uintLessThan(usize, damaged.len)] = damaged[r.uintLessThan(usize, damaged.len)];
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try check(testing.allocator, 1, people_csv, damaged, &out.writer);
    };
}

test {
    _ = table;
    _ = plan;
    _ = Pool;
    _ = Recycler;
    _ = csv;
    _ = write;
    _ = @import("sort.zig");
    _ = @import("rewrite.zig");
    _ = @import("store.zig");
    _ = @import("pack.zig");
    _ = @import("codec.zig");
    _ = @import("unicode.zig");
    _ = @import("regex.zig");
    _ = @import("function.zig");
    _ = @import("aggregate.zig");
    _ = @import("parquet.zig");
    _ = sql;
}
