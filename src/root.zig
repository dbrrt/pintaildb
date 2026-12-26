//! An analytical SQL database in Zig, with no dependency but the standard library.
const std = @import("std");
const sql = @import("sql.zig");
const table = @import("table.zig");
const exec = @import("exec.zig");
const Allocator = std.mem.Allocator;

pub const Result = exec.Result;
pub const Diagnostic = sql.Diagnostic;

pub const Database = struct {
    gpa: Allocator,
    io: std.Io,
    threads: usize = 1,
    tables: std.ArrayList(table.Table) = .empty,
    /// Says what went wrong after `error.Sql`.
    diag: Diagnostic = .{},

    pub fn deinit(db: *Database) void {
        for (db.tables.items) |*t| t.deinit(db.gpa);
        db.tables.deinit(db.gpa);
    }

    /// Runs one statement. A SELECT returns its result, which is valid until the
    /// arena is freed or the table changes.
    pub fn execute(db: *Database, arena: Allocator, statement: sql.Statement) !?Result {
        switch (statement) {
            .create_table => |c| try db.createTable(c.name, c.columns),
            .copy => |c| {
                const t = try db.find(c.name);
                const text = std.Io.Dir.cwd().readFileAlloc(db.io, c.path, db.gpa, .unlimited) catch |e|
                    return db.diag.fail("cannot read {s}: {s}", .{ c.path, @errorName(e) });
                defer db.gpa.free(text);
                try db.load(t, text, c.header, c.delimiter);
            },
            .select => |q| return try exec.select(db.gpa, arena, try db.find(q.from), q, db.threads, &db.diag),
        }
        return null;
    }

    pub fn parser(db: *Database, arena: Allocator, text: []const u8) !sql.Parser {
        return .init(arena, text, &db.diag);
    }

    fn load(db: *Database, t: *table.Table, text: []const u8, header: bool, delimiter: u8) !void {
        var bad: table.Table.BadRow = .{};
        t.appendCsv(db.gpa, text, header, delimiter, &bad) catch |e| switch (e) {
            error.BadValue => return db.diag.fail("line {d}: no valid value for {s}, or too many fields", .{ bad.line, bad.column }),
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn find(db: *Database, name: []const u8) !*table.Table {
        for (db.tables.items) |*t| if (std.ascii.eqlIgnoreCase(t.name, name)) return t;
        return db.diag.fail("there is no table {s}", .{name});
    }

    fn createTable(db: *Database, name: []const u8, defs: []const sql.ColumnDef) !void {
        for (db.tables.items) |t| if (std.ascii.eqlIgnoreCase(t.name, name))
            return db.diag.fail("the table {s} exists already", .{name});
        for (defs, 0..) |a, i| for (defs[0..i]) |b| if (std.ascii.eqlIgnoreCase(a.name, b.name))
            return db.diag.fail("the column {s} is there twice", .{a.name});
        try db.tables.ensureUnusedCapacity(db.gpa, 1);
        const owned_name = try db.gpa.dupe(u8, name);
        errdefer db.gpa.free(owned_name);
        const columns = try db.gpa.alloc(table.Column, defs.len);
        errdefer db.gpa.free(columns);
        var done: usize = 0;
        errdefer for (columns[0..done]) |c| db.gpa.free(c.name);
        for (columns, defs) |*c, def| {
            c.* = .{ .name = try db.gpa.dupe(u8, def.name), .type = def.type };
            done += 1;
        }
        db.tables.appendAssumeCapacity(.{ .name = owned_name, .columns = columns });
    }
};

const testing = std.testing;

const people =
    "CREATE TABLE t (k VARCHAR, n BIGINT, price DECIMAL(15,2), day DATE);";
const people_csv = "k,n,price,day\na,1,1.50,2020-01-01\nb,2,-2.25,2020-02-29\na,3,0.05,2021-12-31\n";

fn run(gpa: Allocator, threads: usize, csv: []const u8, query: []const u8, out: *std.Io.Writer) !void {
    var db: Database = .{ .gpa = gpa, .io = testing.io, .threads = threads };
    defer db.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var p = try db.parser(arena.allocator(), people);
    _ = try db.execute(arena.allocator(), (try p.next()).?);
    try db.load(&db.tables.items[0], csv, true, ',');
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
    try run(testing.allocator, 1, people_csv, query, &out.writer);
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
    try expectQuery("SELECT k FROM t", "k must be in GROUP BY: queries without aggregates are not supported yet");
    try expectQuery("SELECT median(n) FROM t", "the function median is not supported");
    try expectQuery("SELECT sum(k) FROM t", "sum of varchar is not supported");
    try expectQuery("SELECT sum(x) FROM t", "there is no column x in t");
    try expectQuery("SELECT count(*) FROM t WHERE n", "WHERE needs a condition");
    try expectQuery("SELECT count(*) FROM t JOIN u", "expected ; at byte 23, found JOIN");
    try expectQuery("SELECT sum(n * 9223372036854775807) FROM t", "a value does not fit in 64 bits");
}

test "damaged rows change nothing" {
    var db: Database = .{ .gpa = testing.allocator, .io = testing.io };
    defer db.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p = try db.parser(arena.allocator(), people);
    _ = try db.execute(arena.allocator(), (try p.next()).?);
    const t = &db.tables.items[0];
    for ([_][]const u8{ "a,1,1.5", "a,1,1.5,2020-01-01,x", "a,,1.5,2020-01-01", "a,1,1.555,2020-01-01", "\"a\",1,1.5,2020-01-01", "a,1,1,2020-02-30" }) |row| {
        const text = try std.fmt.allocPrint(arena.allocator(), "a,1,1.5,2020-01-01\n{s}\n", .{row});
        try testing.expectError(error.Sql, db.load(t, text, false, ','));
        try testing.expect(std.mem.startsWith(u8, db.diag.message, "line 2:"));
        for (t.columns) |c| try testing.expectEqual(0, c.values.items.len);
    }
}

test "threads agree with a plain loop" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var random: std.Random.DefaultPrng = .init(1);
    var csv: std.Io.Writer.Allocating = .init(a);
    try csv.writer.writeAll("k,n,price,day\n");
    const groups = 5000;
    var counts: [groups]i64 = @splat(0);
    var sums: [groups]i64 = @splat(0);
    for (0..200_001) |_| {
        const n = random.random().uintLessThan(usize, groups);
        const cents = random.random().intRangeAtMost(i64, 0, 100_000);
        try csv.writer.print("x,{d},{d}.{d:0>2},2020-01-01\n", .{ n, @as(u64, @intCast(cents)) / 100, @as(u64, @intCast(cents)) % 100 });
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
        try run(testing.allocator, threads, csv.written(), "SELECT n, count(*) AS c, sum(price) AS s FROM t WHERE price < 700 GROUP BY n ORDER BY n", &out.writer);
        try testing.expectEqualStrings(expected.written(), out.written());
    }
}

test "running out of memory leaks nothing" {
    const Case = struct {
        fn once(gpa: Allocator) !void {
            var buffer: [256]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            try run(gpa, 1, people_csv, "SELECT k, sum(price * n) AS s FROM t WHERE n < 3 GROUP BY k ORDER BY k", &out);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.once, .{});
}

test "damaged queries do not crash" {
    const query = "SELECT k, sum(price * (1 - n)) AS s, count(*) FROM t WHERE day <= DATE '2020-02-29' AND k <> 'b' GROUP BY k ORDER BY 2 DESC LIMIT 3";
    var random: std.Random.DefaultPrng = .init(2);
    const r = random.random();
    for (0..5000) |_| {
        var damaged = query.*;
        for (0..r.intRangeAtMost(usize, 1, 4)) |_|
            damaged[r.uintLessThan(usize, damaged.len)] = damaged[r.uintLessThan(usize, damaged.len)];
        if (std.ascii.indexOfIgnoreCase(&damaged, "select") != 0) continue;
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try run(testing.allocator, 1, people_csv, &damaged, &out.writer);
    }
}

test {
    _ = table;
}
