//! Statements that change tables, with the rules that a table has for its rows. Everything is
//! computed and checked before the first change, so that a statement does all or nothing.
const std = @import("std");
const sql = @import("sql.zig");
const table = @import("table.zig");
const plan = @import("plan.zig");
const root = @import("root.zig");
const define = @import("define.zig");
const lastPart = define.lastPart;
const Database = root.Database;
const Result = root.Result;
const Table = table.Table;
const Expr = sql.Expr;
const Allocator = std.mem.Allocator;
const Engine = plan.Engine;
const Error = sql.Error;
const same = std.ascii.eqlIgnoreCase;

fn node(arena: Allocator, x: Expr) Allocator.Error!*const Expr {
    const e = try arena.create(Expr);
    e.* = x;
    return e;
}

fn and_(arena: Allocator, a: ?*const Expr, b: *const Expr) Allocator.Error!*const Expr {
    return if (a) |x| plan.operation(arena, .@"and", x, b) else b;
}

/// New values for some columns of some rows.
const Update = struct { targets: []const usize, new: *const Table, ids: []const u32 };

/// What a statement will do to a table, once all of it is known.
const Pending = struct {
    updates: std.ArrayList(Update) = .empty,
    gone: []const u32 = &.{},
    added: std.ArrayList(*const Table) = .empty,
    /// Whether keys are checked at the end, because several clauses change them.
    keys_later: bool = false,

    fn apply(p: *const Pending, db: *Database, arena: Allocator, at: usize) !void {
        var rows: usize = p.gone.len;
        for (p.updates.items) |u| rows += u.ids.len;
        for (p.added.items) |t| rows += t.rows;
        if (rows == 0) return;
        try checkForeign(db, arena, at, p);
        const t = &db.tables.items[at];
        if (p.gone.len == 0 and p.added.items.len == 0) {
            for (p.updates.items) |u| try db.fetch(t, u.targets);
        } else try db.fetch(t, null);
        try db.touch(arena, at);
        try db.changing(t.store);
        const gpa = db.allocator();
        for (p.updates.items) |u| if (u.ids.len > 0) try table.change(gpa, t, u.targets, u.new, u.ids);
        // Rows that go would change the numbers of others.
        for (p.added.items) |new| try table.append(gpa, t, new);
        try table.remove(gpa, t, p.gone);
    }
};

fn allRows(arena: Allocator, rows: usize) Allocator.Error![]const u32 {
    const ids = try arena.alloc(u32, rows);
    for (ids, 0..) |*id, i| id.* = @intCast(i);
    return ids;
}

fn columnsOf(db: *Database, arena: Allocator, t: *const Table, names: []const []const u8) ![]const usize {
    const targets = try arena.alloc(usize, names.len);
    for (targets, names, 0..) |*to, name, i| {
        to.* = t.find(name) orelse return db.noColumn(arena, t, name);
        if (std.mem.indexOfScalar(usize, targets[0..i], to.*) != null) return db.diag.fail("the column {s} is there twice", .{name});
    }
    return targets;
}

fn pick(arena: Allocator, t: *const Table, at: []const usize) Allocator.Error!*const Table {
    const result = try arena.create(Table);
    result.* = .{ .name = t.name, .columns = try arena.alloc(table.Column, at.len), .rows = t.rows };
    for (result.columns, at) |*c, i| c.* = t.columns[i];
    return result;
}

/// DEFAULT of a column, or NULL.
fn defaultOf(db: *Database, arena: Allocator, t: *const Table, column: usize) !*const Expr {
    const text = t.rules.defaultOf(t.columns[column].name) orelse return node(arena, .null);
    const home = db.homeOf(t);
    return sql.parseExpr(arena, &db.diag, &home, text);
}

/// Whether a text of an expression reads a column.
pub fn reads(db: *Database, arena: Allocator, t: *const Table, text: []const u8, column: []const u8) !bool {
    for (try columnsIn(db, arena, t, text)) |name| if (same(name, column)) return true;
    return false;
}

fn columnsIn(db: *Database, arena: Allocator, t: *const Table, text: []const u8) ![]const []const u8 {
    const home = db.homeOf(t);
    var finder: struct {
        arena: Allocator,
        names: std.ArrayList([]const u8) = .empty,
        fn visit(f: *@This(), e: *const Expr) Error!void {
            if (e.* == .column) try f.names.append(f.arena, e.column.name) else try plan.walk(e, f, visit);
        }
    } = .{ .arena = arena };
    try finder.visit(try sql.parseExpr(arena, &db.diag, &home, text));
    return finder.names.items;
}

/// Computes the columns of whole rows whose values come from others.
fn withGenerated(db: *Database, e: *Engine, t: *const Table, rows: *const Table) !*const Table {
    if (t.rules.generated.len == 0) return rows;
    const arena = e.arena;
    var home = db.homeOf(t);
    const before = e.definitions;
    e.definitions = &home;
    defer e.definitions = before;
    var result = rows;
    for (t.rules.generated) |g| {
        const at = t.find(g.column).?;
        const value = try sql.parseExpr(arena, &db.diag, &home, g.text);
        const new = (try e.changes(&.{.{ .table = .{ .name = lastPart(t.name), .table = result } }}, null, &.{value}, t.columns[at .. at + 1])).new;
        const next = try arena.create(Table);
        next.* = .{ .name = result.name, .columns = try arena.dupe(table.Column, result.columns), .rows = result.rows };
        next.columns[at] = new.columns[0];
        next.columns[at].name = t.columns[at].name;
        result = next;
    }
    return result;
}

/// Finds out in which order generated columns can be computed, and their types if they have none.
pub fn settleGenerated(db: *Database, arena: Allocator, name: []const u8, store: @FieldType(Table, "store"), defs: []sql.ColumnDef, given: []const table.Rules.Default) ![]const table.Rules.Default {
    if (given.len == 0) return given;
    if (given.len == defs.len) return db.diag.fail("a table needs a column that is not generated", .{});
    var empty: Table = .{ .name = name, .store = store, .columns = try arena.alloc(table.Column, defs.len) };
    for (empty.columns, defs) |*to, d| to.* = .{ .name = d.name, .type = d.type };
    var home = db.homeOf(&empty);
    home.home.?.only = store != null;
    var e = try db.engine(arena);
    e.definitions = &home;
    const done = try arena.alloc(bool, given.len);
    @memset(done, false);
    var result: std.ArrayList(table.Rules.Default) = .empty;
    while (result.items.len < given.len) {
        const before = result.items.len;
        next: for (given, done) |g, *d| {
            if (d.*) continue;
            for (try columnsIn(db, arena, &empty, g.text)) |x| for (given, done) |other, there| if (!there and same(other.column, x)) continue :next;
            const value = try sql.parseExpr(arena, &db.diag, &home, g.text);
            const row = try e.returning(lastPart(name), try e.whole(&empty), &.{.{ .expr = .{ .expr = value, .name = "", .named = false } }});
            const at = empty.find(g.column).?;
            if (defs[at].type.isUnknown()) defs[at].type = row.columns[0].declaredType();
            empty.columns[at].type = defs[at].type;
            d.* = true;
            try result.append(arena, g);
        }
        if (result.items.len == before) return db.diag.fail("the generated columns of {s} need each other", .{name});
    }
    return result.items;
}

/// Finds the tables and keys that REFERENCES means.
pub fn settleForeign(db: *Database, arena: Allocator, name: []const u8, store: @FieldType(Table, "store"), temporary: bool, defs: []const sql.ColumnDef, rules: table.Rules) ![]const table.Rules.Foreign {
    const result = try arena.alloc(table.Rules.Foreign, rules.foreign.len);
    for (result, rules.foreign) |*to, f| {
        const place, const other = if (temporary) .{ null, f.table } else try db.target(arena, f.table);
        if (place != store) return db.diag.fail("a foreign key cannot refer to another database", .{});
        const itself = same(other, name);
        // It can be in main too.
        const found = if (itself) null else if (temporary) db.tableAt(null, f.table) else db.position(f.table);
        const parent = if (itself) null else &db.tables.items[found orelse return db.noTable(f.table)];
        if (parent) |t| if (t.store != store or t.temporary != temporary) return db.diag.fail("a foreign key cannot refer to another database", .{});
        const keys: []const []const u8 = if (f.keys.len > 0) f.keys else for (if (parent) |p| p.rules.keys else rules.keys) |k| {
            if (k.primary) break k.columns;
        } else return db.diag.fail("{s} has no PRIMARY KEY, so REFERENCES has to name columns", .{f.table});
        if (keys.len != f.columns.len) return db.diag.fail("the key of {s} has {d} columns, and not {d}", .{ f.table, keys.len, f.columns.len });
        const unique = for (if (parent) |p| p.rules.keys else rules.keys) |k| {
            if (k.name.len == 0 and k.columns.len == keys.len and for (keys) |x| {
                for (k.columns) |y| {
                    if (same(x, y)) break;
                } else break false;
            } else true) break true;
        } else false;
        if (!unique) return db.diag.fail("{s} has no PRIMARY KEY or UNIQUE of the columns that a foreign key refers to", .{f.table});
        for (f.columns, keys) |own, key| {
            const mine = for (defs) |d| {
                if (same(d.name, own)) break d.type;
            } else return db.diag.failAt(own, "there is no column {s} for the foreign key", .{own});
            const theirs = if (parent) |p| p.columns[p.find(key).?].type else for (defs) |d| {
                if (same(d.name, key)) break d.type;
            } else unreachable;
            if (!mine.same(theirs)) return db.diag.fail("{s} and {s}, which it refers to, have different types", .{ own, key });
        }
        to.* = .{ .columns = f.columns, .table = if (parent) |p| p.name else name, .keys = keys };
    }
    return result;
}

/// A table that refers to this one, other than itself. Those in the schema `except` do not count.
pub fn referrer(db: *const Database, t: *const Table, except: ?[]const u8) ?*const Table {
    for (db.tables.items) |*other| if (other != t and other.store == t.store and other.temporary == t.temporary) {
        if (except) |s| if (same(define.schemaOf(other.name), s)) continue;
        for (other.rules.foreign) |f| if (same(f.table, t.name)) return other;
    };
    return null;
}

fn touches(targets: []const usize, columns: []const usize) bool {
    for (columns) |c| if (std.mem.indexOfScalar(usize, targets, c) != null) return true;
    return false;
}

/// For each row of `rows`, whether a row of `others` has the same values.
fn matched(e: *Engine, others: *const Table, rows: *const Table) ![]const bool {
    const result = try e.arena.alloc(bool, rows.rows);
    @memset(result, false);
    if (rows.rows == 0 or others.rows == 0) return result;
    const all = try e.arena.alloc(usize, rows.columns.len);
    for (all, 0..) |*to, i| to.* = i;
    const pairs = try partners(e, others, rows, all);
    if (pairs.ids) |ids| {
        for (ids[1]) |id| result[id] = true;
    } else @memset(result, true);
    return result;
}

/// Foreign keys of this table and of those that refer to it.
fn checkForeign(db: *Database, arena: Allocator, at: usize, p: *const Pending) !void {
    const t = &db.tables.items[at];
    var e = try db.engine(arena);
    for (t.rules.foreign) |f| {
        const own = try columnsOf(db, arena, t, f.columns);
        const to = &db.tables.items[db.tableAt(t.store, f.table) orelse return db.noTable(f.table)];
        const at_keys = try columnsOf(db, arena, to, f.keys);
        var keys = try pick(arena, try stored(&e, to), at_keys);
        // Rows can refer to others of the same statement.
        if (to == t) for (p.added.items) |rows| {
            keys = try e.joined(keys, try pick(arena, rows, at_keys));
        };
        var new: std.ArrayList(*const Table) = .empty;
        for (p.added.items) |rows| try new.append(arena, try pick(arena, rows, own));
        for (p.updates.items) |u| if (touches(u.targets, own)) try new.append(arena, try pick(arena, try overlay(&e, try stored(&e, t), u.targets, u.new, u.ids, u.ids), own));
        for (new.items) |rows| for (try matched(&e, keys, rows), 0..) |there, i| if (!there) {
            const missing = for (rows.columns) |c| {
                if (c.valid) |v| if (!table.getBit(v, i)) break false;
            } else true;
            if (missing) return db.diag.fail("a row of {s} refers to a {s} that is not in {s}", .{ t.name, try std.mem.join(arena, ", ", f.keys), f.table });
        };
    }
    for (db.tables.items) |*other| if (other.store == t.store and other.temporary == t.temporary) for (other.rules.foreign) |f| if (same(f.table, t.name)) {
        const keys = try columnsOf(db, arena, t, f.keys);
        const theirs = try pick(arena, try stored(&e, other), try columnsOf(db, arena, other, f.columns));
        const own = try pick(arena, try stored(&e, t), keys);
        var old: std.ArrayList([]const u32) = .empty;
        try old.append(arena, p.gone);
        for (p.updates.items) |u| if (touches(u.targets, keys)) try old.append(arena, u.ids);
        for (old.items) |ids| for (try matched(&e, theirs, try e.rowsAt(own, ids))) |there| {
            if (there) return db.diag.fail("a row of {s} is still referred to by {s}", .{ t.name, other.name });
        };
    };
}

/// The rows of a table that is there, whatever its name means elsewhere.
fn stored(e: *Engine, t: *const Table) !*const Table {
    return e.stored(try define.Definitions.full(e.arena, t.store, t.name));
}

/// NOT NULL and CHECK, for whole rows.
fn checkRows(db: *Database, e: *Engine, t: *const Table, rows: *const Table) !void {
    for (t.columns, rows.columns) |c, new| if (c.not_null) try db.checkNoNull(c.name, new.valid, rows.rows);
    // Names in CHECK mean what they mean where the table is.
    var home = db.homeOf(t);
    const before = e.definitions;
    e.definitions = &home;
    defer e.definitions = before;
    for (t.rules.checks) |text| if (try e.breaks(t.name, rows, text)) return db.diag.fail("a row of {s} breaks CHECK ({s})", .{ t.name, text });
}

fn repeatedKey(db: *Database, arena: Allocator, t: *const Table, key: table.Rules.Key) error{ Sql, OutOfMemory } {
    return db.diag.fail("two rows of {s} would have the same {s}", .{ t.name, try std.mem.join(arena, ", ", key.columns) });
}

/// Rows of the table and new ones that have the same key.
fn partners(e: *Engine, before: *const Table, rows: *const Table, key: []const usize) !plan.Engine.Changes {
    const arena = e.arena;
    var on: ?*const Expr = null;
    for (key) |c| on = try and_(arena, on, try plan.operation(arena, .eq, try node(arena, .{ .place = .{ .relation = 0, .column = c } }), try node(arena, .{ .place = .{ .relation = 1, .column = c } })));
    return e.changes(&.{ .{ .table = .{ .name = "a", .table = before } }, .{ .table = .{ .name = "b", .table = rows } } }, on, &.{}, &.{});
}

/// The new rows that INSERT adds, and what it changes in others because of ON CONFLICT.
fn addRows(db: *Database, e: *Engine, name: []const u8, t: *const Table, given: *const Table, targets: []const usize, conflict: ?sql.Conflict, pending: *Pending) !*const Table {
    const arena = e.arena;
    var rows = given;
    const before = if (t.rules.keys.len > 0) try e.stored(name) else undefined;
    const drop = try arena.alloc(bool, rows.rows);
    @memset(drop, false);
    if (conflict) |c| {
        if (t.rules.keys.len == 0) return db.diag.fail("{s} has no PRIMARY KEY or UNIQUE, so there are no conflicts", .{t.name});
        if (c.action != .nothing and c.key.len == 0 and t.rules.keys.len > 1) return db.diag.fail("{s} has several keys. ON CONFLICT (columns) says which one is meant", .{t.name});
        var known = false;
        for (t.rules.keys) |key| {
            if (c.key.len > 0) {
                const match = key.columns.len == c.key.len and for (c.key) |x| {
                    for (key.columns) |y| {
                        if (same(x, y)) break;
                    } else break false;
                } else true;
                if (!match) continue;
            }
            known = true;
            const at = try columnsOf(db, arena, t, key.columns);
            const again = try e.repeated(try pick(arena, rows, at));
            const pairs = try partners(e, before, rows, at);
            for (drop, again) |*d, a| d.* = d.* or a;
            const ids = pairs.ids orelse continue;
            for (ids[1]) |id| drop[id] = true;
            if (c.action == .nothing) continue;
            // The first of several new rows with the same key counts.
            var first: std.ArrayList(u32) = .empty;
            for (0..rows.rows) |i| if (!again[i]) try first.append(arena, @intCast(i));
            const new = try e.rowsAt(rows, first.items);
            var columns = c.columns;
            var values = c.values;
            if (c.action == .replace) {
                var names: std.ArrayList([]const u8) = .empty;
                var exprs: std.ArrayList(*const Expr) = .empty;
                for (t.columns, 0..) |column, i| {
                    // What the statement does not name stays as it is.
                    if (std.mem.indexOfScalar(usize, at, i) != null or std.mem.indexOfScalar(usize, targets, i) == null) continue;
                    try names.append(arena, column.name);
                    try exprs.append(arena, try node(arena, .{ .place = .{ .relation = 1, .column = i } }));
                }
                columns = names.items;
                values = exprs.items;
            }
            if (columns.len == 0) continue;
            for (t.rules.keys) |k| for (k.columns) |x| for (columns) |y| if (c.action == .update and same(x, y)) return db.diag.fail("ON CONFLICT DO UPDATE cannot set {s}, which is part of a key", .{y});
            var on: ?*const Expr = c.where;
            for (at) |k| on = try and_(arena, on, try plan.operation(arena, .eq, try node(arena, .{ .place = .{ .relation = 0, .column = k } }), try node(arena, .{ .place = .{ .relation = 1, .column = k } })));
            const sources: []const Engine.Source = &.{ .{ .table = .{ .name = t.name, .table = before } }, .{ .table = .{ .name = "excluded", .table = new } } };
            _ = try setRows(db, e, name, t, sources, on, columns, values, pending);
        }
        if (!known) return db.diag.fail("{s} has no PRIMARY KEY or UNIQUE of these columns", .{t.name});
        var left: std.ArrayList(u32) = .empty;
        for (drop, 0..) |d, i| if (!d) try left.append(arena, @intCast(i));
        if (left.items.len < rows.rows) rows = try e.rowsAt(rows, left.items);
    }
    try checkRows(db, e, t, rows);
    if (!pending.keys_later and (conflict == null or t.rules.keys.len > 1)) for (t.rules.keys) |key| {
        const at = try columnsOf(db, arena, t, key.columns);
        for (try e.repeated(try pick(arena, rows, at))) |again| if (again) return repeatedKey(db, arena, t, key);
        const pairs = try partners(e, before, rows, at);
        if (if (pairs.ids) |ids| ids[0].len > 0 else before.rows > 0 and rows.rows > 0) return repeatedKey(db, arena, t, key);
    };
    try pending.added.append(arena, rows);
    return rows;
}

/// New values for the rows that fulfil a condition. Gives the rows as they will be.
fn setRows(db: *Database, e: *Engine, name: []const u8, t: *const Table, sources: []const Engine.Source, where: ?*const Expr, names: []const []const u8, given: []const *const Expr, pending: *Pending) !struct { ids: []const u32, rows: *const Table, targets: []const usize } {
    const arena = e.arena;
    var targets = try columnsOf(db, arena, t, names);
    for (names) |n| if (t.rules.generatedOf(n) != null) return db.diag.fail("{s} is a generated column, which cannot be set", .{n});
    var columns = try arena.alloc(table.Column, targets.len);
    const values = try arena.alloc(*const Expr, targets.len);
    for (columns, values, targets, given) |*c, *v, i, x| {
        c.* = t.columns[i];
        v.* = if (x.* == .column and x.column.table == null and same(x.column.name, "default")) try defaultOf(db, arena, t, i) else x;
    }
    const found = try e.changes(sources, where, values, columns);
    var ids = if (found.ids) |x| x[0] else try allRows(arena, t.rows);
    var new = found.new;
    if (sources.len > 1) {
        // A row can have several partners. The first one counts.
        const seen = try arena.alloc(bool, t.rows);
        @memset(seen, false);
        var first: std.ArrayList(u32) = .empty;
        var own: std.ArrayList(u32) = .empty;
        for (ids, 0..) |id, i| if (!seen[id]) {
            seen[id] = true;
            try first.append(arena, @intCast(i));
            try own.append(arena, id);
        };
        if (own.items.len < ids.len and targets.len > 0) new = try e.rowsAt(new, first.items);
        ids = own.items;
    }
    if (t.rules.generated.len > 0 and targets.len > 0 and ids.len > 0) {
        const full = try withGenerated(db, e, t, try overlay(e, try e.stored(name), targets, new, ids, ids));
        const more = try arena.alloc(usize, t.rules.generated.len);
        for (more, t.rules.generated) |*to, g| to.* = t.find(g.column).?;
        targets = try std.mem.concat(arena, usize, &.{ targets, more });
        const own = try arena.create(Table);
        own.* = .{ .name = "", .columns = try std.mem.concat(arena, table.Column, &.{ new.columns, (try pick(arena, full, more)).columns }), .rows = ids.len };
        new = own;
        columns = try arena.alloc(table.Column, targets.len);
        for (columns, targets) |*to, i| to.* = t.columns[i];
    }
    // Only a table with rules, or RETURNING, needs whole rows.
    for (columns, new.columns) |to, from| if (to.not_null) try db.checkNoNull(to.name, from.valid, ids.len);
    if (targets.len > 0 and ids.len > 0) {
        if (t.rules.checks.len > 0) try checkRows(db, e, t, try overlay(e, try e.stored(name), targets, new, ids, ids));
        if (!pending.keys_later) for (t.rules.keys) |key| {
            const at = try columnsOf(db, arena, t, key.columns);
            for (at) |k| {
                if (std.mem.indexOfScalar(usize, targets, k) != null) break;
            } else continue;
            const all = try overlay(e, try e.stored(name), targets, new, ids, try allRows(arena, t.rows));
            for (try e.repeated(try pick(arena, all, at))) |again| if (again) return repeatedKey(db, arena, t, key);
        };
    }
    if (targets.len > 0) try pending.updates.append(arena, .{ .targets = targets, .new = new, .ids = ids });
    return .{ .ids = ids, .rows = new, .targets = targets };
}

/// Rows of a table, some of them with new values.
fn overlay(e: *Engine, before: *const Table, targets: []const usize, new: *const Table, ids: []const u32, wanted: []const u32) !*const Table {
    const arena = e.arena;
    const place = try arena.alloc(u32, before.rows);
    // First all rows as they are, and then the new ones after them.
    for (place, 0..) |*p, i| p.* = @intCast(i);
    for (ids, 0..) |id, i| place[id] = @intCast(before.rows + i);
    const from = try arena.alloc(u32, wanted.len);
    for (from, wanted) |*to, id| to.* = place[id];
    const result = try arena.create(Table);
    result.* = (try e.rowsAt(before, wanted)).*;
    for (targets, new.columns) |target, c| {
        const both = try e.joined(try pick(arena, before, &.{target}), &.{ .name = "", .columns = try arena.dupe(table.Column, &.{c}), .rows = ids.len });
        result.columns[target] = (try e.rowsAt(both, from)).columns[0];
        result.columns[target].name = before.columns[target].name;
    }
    return result;
}

pub fn insert(db: *Database, arena: Allocator, i: sql.Insert) !?Result {
    const at = db.position(i.name) orelse return db.noTable(i.name);
    var e = try db.engine(arena);
    var pending: Pending = .{};
    const rows = try newRows(db, &e, i, &db.tables.items[at], &pending);
    const result: ?Result = if (i.returning.len > 0) returning: {
        // What was updated comes first.
        var all = rows;
        for (pending.updates.items) |u| all = try e.joined(try overlay(&e, try e.stored(i.name), u.targets, u.new, u.ids, u.ids), all);
        break :returning .{ .table = try e.returning(lastPart(db.tables.items[at].name), all, i.returning) };
    } else null;
    try pending.apply(db, arena, at);
    return result;
}

fn newRows(db: *Database, e: *Engine, i: sql.Insert, t: *const Table, pending: *Pending) !*const Table {
    const arena = e.arena;
    var names = i.columns;
    if (names.len == 0 and !i.by_name and i.select != null) names = try plainColumns(arena, t);
    var given: *const Table = &.{ .name = "", .columns = &.{}, .rows = 1 };
    if (i.select) |select| {
        const q = try fillDefaults(db, arena, t, names, select);
        if (i.by_name) {
            const result = try e.select(q);
            const own = try arena.alloc([]const u8, result.columns.len);
            for (own, result.columns) |*n, c| n.* = c.name;
            names = own;
            given = result;
        } else given = try e.select(q);
    }
    for (names) |n| if (t.rules.generatedOf(n) != null) return db.diag.fail("{s} is a generated column, which cannot be set", .{n});
    const targets = if (i.select == null) &.{} else if (names.len > 0) try columnsOf(db, arena, t, names) else targets: {
        const all = try arena.alloc(usize, t.columns.len);
        for (all, 0..) |*to, k| to.* = k;
        break :targets all;
    };
    const wanted = try arena.alloc(table.Column, targets.len);
    for (wanted, targets) |*c, k| c.* = t.columns[k];
    var rows = if (i.select == null) given else try e.fit(given, wanted);
    if (targets.len < t.columns.len or names.len > 0) {
        const values = try arena.alloc(*const Expr, t.columns.len);
        for (values, 0..) |*v, k| v.* = if (std.mem.indexOfScalar(usize, targets, k)) |from| try node(arena, .{ .place = .{ .relation = 0, .column = from } }) else try defaultOf(db, arena, t, k);
        rows = (try e.changes(&.{.{ .table = .{ .name = "", .table = rows } }}, null, values, t.columns)).new;
    }
    rows = try withGenerated(db, e, t, rows);
    return addRows(db, e, i.name, t, rows, targets, i.conflict, pending);
}

/// The columns that INSERT without names means. None if it is all of them.
pub fn plainColumns(arena: Allocator, t: *const Table) Allocator.Error![]const []const u8 {
    if (t.rules.generated.len == 0) return &.{};
    var names: std.ArrayList([]const u8) = .empty;
    for (t.columns) |c| if (t.rules.generatedOf(c.name) == null) try names.append(arena, c.name);
    return names.items;
}

/// The type of the column that a value is for, if that is a union.
fn unionAt(t: *const Table, names: []const []const u8, i: usize) ?table.Type {
    const column = if (names.len == 0) i else if (i < names.len) t.find(names[i]) orelse return null else return null;
    if (column >= t.columns.len or !t.columns[column].type.is(.choice)) return null;
    return t.columns[column].type;
}

/// Puts the defaults of the columns where VALUES has DEFAULT.
fn fillDefaults(db: *Database, arena: Allocator, t: *const Table, names: []const []const u8, q: *const sql.Select) !*const sql.Select {
    if (q.from.len != 1 or q.from[0].* != .values) return q;
    const isDefault = struct {
        fn f(e: *const Expr) bool {
            return e.* == .call and e.call.name.ptr == sql.default_value.ptr;
        }
    }.f;
    const values = q.from[0].values;
    var any = false;
    const rows = try arena.alloc([]const *const Expr, values.rows.len);
    for (rows, values.rows) |*to, row| {
        to.* = row;
        for (row, 0..) |x, i| {
            if (isDefault(x) or unionAt(t, names, i) != null) break;
        } else continue;
        any = true;
        const own = try arena.dupe(*const Expr, row);
        for (own, 0..) |*x, i| if (isDefault(x.*)) {
            const column = if (names.len == 0) i else if (i < names.len) t.find(names[i]) orelse return db.noColumn(arena, t, names[i]) else t.columns.len;
            if (column >= t.columns.len) return db.diag.fail("there are more values than columns", .{});
            x.* = try defaultOf(db, arena, t, column);
        } else if (unionAt(t, names, i)) |choice| {
            // Rows with other members have no type that fits all of them.
            x.* = try node(arena, .{ .cast = .{ .value = x.*, .type = choice } });
        };
        to.* = own;
    }
    if (!any) return q;
    const from = try arena.create(sql.From);
    from.* = .{ .values = .{ .rows = rows, .alias = values.alias, .columns = values.columns } };
    const result = try arena.create(sql.Select);
    result.* = q.*;
    result.from = try arena.dupe(*const sql.From, &.{from});
    return result;
}

/// UPDATE and DELETE.
pub fn change(db: *Database, arena: Allocator, c: @FieldType(sql.Statement, "change")) !?Result {
    const at = db.position(c.name) orelse return db.noTable(c.name);
    const t = &db.tables.items[at];
    var e = try db.engine(arena);
    try e.nameQueries(c.with);
    const sources = try arena.alloc(Engine.Source, 1 + c.from.len);
    sources[0] = .{ .table = .{ .name = c.alias orelse lastPart(t.name), .table = try e.stored(c.name) } };
    for (sources[1..], c.from) |*to, from| to.* = .{ .from = from };
    var pending: Pending = .{};
    const found = try setRows(db, &e, c.name, t, sources, c.where, c.columns, c.values, &pending);
    var result: ?Result = null;
    if (c.returning.len > 0) {
        const rows = if (c.columns.len == 0) try e.rowsAt(try e.stored(c.name), found.ids) else try overlay(&e, try e.stored(c.name), found.targets, found.rows, found.ids, found.ids);
        result = .{ .table = try e.returning(c.alias orelse lastPart(t.name), rows, c.returning) };
    }
    if (c.columns.len == 0) pending = .{ .gone = found.ids };
    try pending.apply(db, arena, at);
    return result;
}

/// The name of what MERGE reads.
fn sourceName(db: *Database, from: *const sql.From) ![]const u8 {
    const name = switch (from.*) {
        .table => |x| if (x.alias.len > 0) lastPart(x.alias) else lastPart(x.name),
        inline .query, .values, .series, .file => |x| x.alias,
        else => "",
    };
    return if (name.len > 0) name else db.diag.fail("MERGE needs a name for its source here", .{});
}

/// SELECT 1 FROM x WHERE condition
fn anyOf(arena: Allocator, from: *const sql.From, condition: *const Expr) !*const Expr {
    const q = try arena.create(sql.Select);
    const one = try node(arena, .{ .number = .{ .value = 1, .scale = 0 } });
    q.* = .{ .items = try arena.dupe(sql.SelectItem, &.{.{ .expr = .{ .expr = one, .name = "", .named = false } }}), .from = try arena.dupe(*const sql.From, &.{from}), .where = condition };
    return node(arena, .{ .exists = q });
}

/// Rows that a clause of MERGE took, for RETURNING.
fn marked(arena: Allocator, t: *const Table, rows: *const Table, action: usize) !*const Table {
    const names = [_][]const u8{ "UPDATE", "DELETE", "INSERT" };
    const strings = try arena.create(table.Strings);
    strings.* = .{ .items = try arena.dupe([]const u8, names[action .. action + 1]) };
    const codes = try arena.alloc(i64, rows.rows);
    @memset(codes, 0);
    const result = try arena.create(Table);
    result.* = .{ .name = t.name, .columns = try arena.alloc(table.Column, t.columns.len + 1), .rows = rows.rows };
    @memcpy(result.columns[0..t.columns.len], rows.columns[0..t.columns.len]);
    for (result.columns[0..t.columns.len], t.columns) |*c, own| c.name = own.name;
    result.columns[t.columns.len] = .{ .name = "merge_action", .type = .{ .kind = .varchar }, .values = .{ .w64 = codes }, .strings = strings };
    return result;
}

pub fn merge(db: *Database, arena: Allocator, m: sql.Merge) !?Result {
    const at = db.position(m.name) orelse return db.noTable(m.name);
    const t = &db.tables.items[at];
    var e = try db.engine(arena);
    try e.nameQueries(m.with);
    const alias = if (m.alias.ptr == m.name.ptr) lastPart(t.name) else m.alias;
    const before_rows = try e.stored(m.name);
    const sources: []const Engine.Source = &.{ .{ .table = .{ .name = alias, .table = before_rows } }, .{ .from = m.source } };
    const on = m.on orelse on: {
        const name = try sourceName(db, m.source);
        var all: ?*const Expr = null;
        for (m.using) |c| all = try and_(arena, all, try plan.operation(arena, .eq, try node(arena, .{ .column = .{ .table = alias, .name = c } }), try node(arena, .{ .column = .{ .table = name, .name = c } })));
        break :on all.?;
    };
    var pending: Pending = .{};
    const gone = try arena.alloc(bool, t.rows);
    @memset(gone, false);
    const target = try arena.create(sql.From);
    target.* = .{ .table = .{ .name = m.name, .alias = alias, .columns = &.{} } };
    const alone = try node(arena, .{ .not = try anyOf(arena, target, on) });
    const missing = try node(arena, .{ .not = try anyOf(arena, m.source, on) });

    // What the clauses without columns mean.
    const clauses = try arena.dupe(sql.Merge.Clause, m.clauses);
    for (clauses) |*c| if (c.all) {
        const q = try arena.create(sql.Select);
        q.* = .{ .items = &.{.{ .star = null }}, .from = try arena.dupe(*const sql.From, &.{m.source}), .limit = 0 };
        const found = try e.select(q);
        const names = try arena.alloc([]const u8, found.columns.len);
        for (names, found.columns) |*to, x| to.* = x.name;
        if (c.by_name) c.columns = names;
        if (c.action != .update) continue;
        if (!c.by_name) {
            const plain = try plainColumns(arena, t);
            const own = try arena.alloc([]const u8, if (plain.len > 0) plain.len else t.columns.len);
            for (own, 0..) |*to, i| to.* = if (plain.len > 0) plain[i] else t.columns[i].name;
            if (own.len != names.len) return db.diag.fail("{s} has {d} columns, but there are {d} values", .{ t.name, own.len, names.len });
            c.columns = own;
        }
        const from = try sourceName(db, m.source);
        const values = try arena.alloc(*const Expr, names.len);
        for (values, names) |*to, name| to.* = try node(arena, .{ .column = .{ .table = from, .name = name } });
        c.values = values;
    };
    if (clauses.len > 1) for (clauses) |c| if (c.action == .update) for (t.rules.keys) |key| for (key.columns) |x| for (c.columns) |y| if (same(x, y)) {
        pending.keys_later = true;
    };

    // Rows that a clause has taken do not get to the next one.
    var before: std.EnumArray(@FieldType(sql.Merge.Clause, "side"), ?*const Expr) = .initFill(null);
    var shown: ?*const Table = null;
    for (clauses) |c| {
        var where: *const Expr = switch (c.side) {
            .both => on,
            .source => alone,
            .target => missing,
        };
        const taken = before.getPtr(c.side);
        if (taken.*) |b| where = try and_(arena, where, b);
        if (c.condition) |only| {
            where = try and_(arena, where, only);
            // What is not true, which NULL is not either.
            const branches = try arena.dupe(Expr.Branch, &.{.{ .condition = only, .value = try node(arena, .{ .boolean = false }) }});
            taken.* = try and_(arena, taken.*, try node(arena, .{ .case = .{ .operand = null, .branches = branches, .otherwise = try node(arena, .{ .boolean = true }) } }));
        } else taken.* = try node(arena, .{ .boolean = false });
        const near = if (c.side == .target) sources[0..1] else sources;
        const rows: *const Table, const action: usize = switch (c.action) {
            .nothing => continue,
            .update => update: {
                const found = try setRows(db, &e, m.name, t, near, where, c.columns, c.values, &pending);
                if (m.returning.len == 0) continue;
                break :update .{ try overlay(&e, before_rows, found.targets, found.rows, found.ids, found.ids), 0 };
            },
            .delete => delete: {
                const ids = (try setRows(db, &e, m.name, t, near, where, &.{}, &.{}, &pending)).ids;
                for (ids) |id| gone[id] = true;
                break :delete .{ try e.rowsAt(before_rows, ids), 1 };
            },
            .insert => insert: {
                const q = try arena.create(sql.Select);
                const items = try arena.alloc(sql.SelectItem, c.values.len);
                for (items, c.values) |*item, v| item.* = .{ .expr = .{ .expr = v, .name = "", .named = false } };
                q.* = .{ .items = if (c.all) &.{.{ .star = null }} else items, .from = try arena.dupe(*const sql.From, &.{m.source}), .where = where };
                break :insert .{ try newRows(db, &e, .{ .name = m.name, .columns = c.columns, .select = q }, t, &pending), 2 };
            },
        };
        if (m.returning.len == 0 or rows.rows == 0) continue;
        const own = try marked(arena, t, rows, action);
        shown = if (shown) |s| try e.joined(s, own) else own;
    }
    var ids: std.ArrayList(u32) = .empty;
    var left: std.ArrayList(u32) = .empty;
    for (gone, 0..) |g, i| try (if (g) &ids else &left).append(arena, @intCast(i));
    if (pending.keys_later) {
        // All rows as they will be.
        var all = before_rows;
        for (pending.updates.items) |u| all = try overlay(&e, all, u.targets, u.new, u.ids, try allRows(arena, t.rows));
        all = try e.rowsAt(all, left.items);
        for (pending.added.items) |more| all = try e.joined(all, more);
        for (t.rules.keys) |key| for (try e.repeated(try pick(arena, all, try columnsOf(db, arena, t, key.columns)))) |again| if (again) return repeatedKey(db, arena, t, key);
    } else if (pending.added.items.len > 1) for (t.rules.keys) |key| {
        // Each clause was checked against the rows from before, and not against the others.
        var all = pending.added.items[0];
        for (pending.added.items[1..]) |more| all = try e.joined(all, more);
        for (try e.repeated(try pick(arena, all, try columnsOf(db, arena, t, key.columns)))) |again| if (again) return repeatedKey(db, arena, t, key);
    };
    pending.gone = ids.items;
    var result: ?Result = null;
    if (m.returning.len > 0) {
        const rows = shown orelse try marked(arena, t, try e.rowsAt(before_rows, &.{}), 0);
        // `*` does not show what happened.
        var items: std.ArrayList(sql.SelectItem) = .empty;
        for (m.returning) |item| {
            if (item != .star) {
                try items.append(arena, item);
                continue;
            }
            for (t.columns) |c| try items.append(arena, .{ .expr = .{ .expr = try node(arena, .{ .column = .{ .name = c.name } }), .name = c.name, .named = false } });
        }
        result = .{ .table = try e.returning(alias, rows, items.items) };
    }
    try pending.apply(db, arena, at);
    return result;
}

/// The rules of the schema that has an index with this name, or null.
fn indexed(db: *Database, store: @FieldType(Table, "store"), schema: []const u8, name: []const u8) ?usize {
    for (db.tables.items, 0..) |t, i| if (t.store == store and same(define.schemaOf(t.name), schema)) {
        for (t.rules.keys) |k| if (same(k.name, name)) return i;
        for (t.rules.indexes) |x| if (same(x.name, name)) return i;
    };
    return null;
}

pub fn createIndex(db: *Database, arena: Allocator, c: @FieldType(sql.Statement, "create_index")) !void {
    const at = db.position(c.table) orelse return db.noTable(c.table);
    const t = &db.tables.items[at];
    const name = lastPart(c.name);
    if (indexed(db, t.store, define.schemaOf(t.name), name) != null) return if (c.if_missing) {} else db.diag.fail("the index {s} exists already", .{name});
    var rules = t.rules;
    if (c.unique) {
        try checkKey(db, arena, t, c.table, c.parts);
        rules.keys = try std.mem.concat(arena, table.Rules.Key, &.{ rules.keys, &.{.{ .columns = c.parts, .primary = false, .name = name }} });
    } else {
        if (c.plain) _ = try columnsOf(db, arena, t, c.parts) else for (c.parts) |text| for (try columnsIn(db, arena, t, text)) |x| {
            if (t.find(x) == null) return db.noColumn(arena, t, x);
        };
        rules.indexes = try std.mem.concat(arena, table.Rules.Index, &.{ rules.indexes, &.{.{ .name = name, .parts = c.parts }} });
    }
    try db.touch(arena, at);
    try db.changing(t.store);
    try setRules(db, t, rules);
}

/// Whether the rows of a table can have this key.
fn checkKey(db: *Database, arena: Allocator, t: *const Table, name: []const u8, columns: []const []const u8) !void {
    const at = try columnsOf(db, arena, t, columns);
    var e = try db.engine(arena);
    for (try e.repeated(try pick(arena, try e.stored(name), at))) |again| if (again) return db.diag.fail("two rows of {s} have the same {s}", .{ t.name, try std.mem.join(arena, ", ", columns) });
}

pub fn dropIndex(db: *Database, arena: Allocator, given: []const u8, if_exists: bool) !void {
    const store, const full = try db.target(arena, given);
    const name = lastPart(full);
    const at = indexed(db, store, define.schemaOf(full), name) orelse return if (if_exists) {} else db.diag.fail("there is no index {s}", .{given});
    const t = &db.tables.items[at];
    var rules = t.rules;
    var keys: std.ArrayList(table.Rules.Key) = .empty;
    for (rules.keys) |k| if (!same(k.name, name)) try keys.append(arena, k);
    rules.keys = keys.items;
    var indexes: std.ArrayList(table.Rules.Index) = .empty;
    for (rules.indexes) |x| if (!same(x.name, name)) try indexes.append(arena, x);
    rules.indexes = indexes.items;
    try db.touch(arena, at);
    try db.changing(t.store);
    try setRules(db, t, rules);
}

pub fn comment(db: *Database, arena: Allocator, c: @FieldType(sql.Statement, "comment")) !void {
    if (c.view) {
        const v = db.definitions.find(.view, c.table) orelse return db.diag.fail("there is no view {s}", .{c.table});
        try db.changing(v.store);
        const own = try db.allocator().dupe(u8, c.text orelse "");
        db.allocator().free(v.comment);
        v.comment = own;
        return;
    }
    const at = db.position(c.table) orelse return db.noTable(c.table);
    const t = &db.tables.items[at];
    const column = if (c.column) |x| t.columns[t.find(x) orelse return db.noColumn(arena, t, x)].name else "";
    var rules = t.rules;
    var comments: std.ArrayList(table.Rules.Default) = .empty;
    for (rules.comments) |x| if (!same(x.column, column)) try comments.append(arena, x);
    if (c.text) |text| try comments.append(arena, .{ .column = column, .text = text });
    rules.comments = comments.items;
    try db.touch(arena, at);
    try db.changing(t.store);
    try setRules(db, t, rules);
}

/// Changing a column would break a foreign key.
fn checkApart(db: *Database, t: *const Table, column: []const u8) !void {
    for (t.rules.foreign) |f| for (f.columns) |c| if (same(c, column)) return db.diag.fail("{s} is part of a foreign key", .{column});
    for (db.tables.items) |*other| if (other.store == t.store and other.temporary == t.temporary) for (other.rules.foreign) |f| if (same(f.table, t.name)) for (f.keys) |k| {
        if (same(k, column)) return db.diag.fail("the table {s} refers to {s}", .{ other.name, column });
    };
}

fn without(arena: Allocator, list: []const table.Rules.Default, column: []const u8) ![]const table.Rules.Default {
    var result: std.ArrayList(table.Rules.Default) = .empty;
    for (list) |d| if (!same(d.column, column)) try result.append(arena, d);
    return result.items;
}

pub fn alter(db: *Database, arena: Allocator, name: []const u8, if_exists: bool, what: sql.Alteration) !void {
    const at = db.position(name) orelse return if (if_exists) {} else db.noTable(name);
    const gpa = db.allocator();
    const t = &db.tables.items[at];
    var e = try db.engine(arena);
    const find = struct {
        fn f(d: *Database, a: Allocator, x: *const Table, column: []const u8) !usize {
            return x.find(column) orelse d.noColumn(a, x, column);
        }
    }.f;
    switch (what) {
        .rename => |to| {
            if (referrer(db, t, null)) |other| return db.diag.fail("the table {s} refers to {s}", .{ other.name, t.name });
            for (t.rules.foreign) |f| if (same(f.table, t.name)) return db.diag.fail("{s} refers to itself", .{t.name});
            const point = std.mem.indexOfScalar(u8, t.name, '.');
            const full = if (point) |p| try std.mem.concat(arena, u8, &.{ t.name[0 .. p + 1], to }) else to;
            for (db.tables.items, 0..) |x, i| if (i != at and x.store == t.store and same(x.name, full)) return db.diag.fail("the table {s} exists already", .{full});
            if (db.definitions.at(.view, t.store, full) != null) return db.diag.fail("there is a view {s} already", .{full});
            const own = try gpa.dupe(u8, full);
            errdefer gpa.free(own);
            try db.touch(arena, at);
            try db.changing(t.store);
            gpa.free(t.name);
            t.name = own;
        },
        .rename_column => |x| {
            const i = try find(db, arena, t, x.from);
            if (t.find(x.to)) |other| if (other != i) return db.diag.fail("the column {s} exists already", .{x.to});
            try checkApart(db, t, x.from);
            // Rules name their columns.
            var rules = t.rules;
            const old_name = lastPart(t.name);
            inline for (.{ "defaults", "generated", "comments" }) |field| {
                const list = try arena.dupe(table.Rules.Default, @field(rules, field));
                for (list) |*d| {
                    if (same(d.column, x.from)) d.column = x.to;
                    if (comptime std.mem.eql(u8, field, "generated")) d.text = try sql.renameColumn(arena, &db.diag, d.text, old_name, x.from, x.to);
                }
                @field(rules, field) = list;
            }
            const checks = try arena.dupe([]const u8, rules.checks);
            for (checks) |*text| text.* = try sql.renameColumn(arena, &db.diag, text.*, old_name, x.from, x.to);
            rules.checks = checks;
            const keys = try arena.dupe(table.Rules.Key, rules.keys);
            for (keys) |*k| k.columns = try renamed(arena, k.columns, x.from, x.to);
            rules.keys = keys;
            const indexes = try arena.dupe(table.Rules.Index, rules.indexes);
            for (indexes) |*k| k.parts = try renamed(arena, k.parts, x.from, x.to);
            rules.indexes = indexes;
            const own = try gpa.dupe(u8, x.to);
            errdefer gpa.free(own);
            try db.touch(arena, at);
            try db.changing(t.store);
            try setRules(db, t, rules);
            gpa.free(t.columns[i].name);
            t.columns[i].name = own;
        },
        .not_null => |x| {
            const i = try find(db, arena, t, x.column);
            if (x.value) {
                try db.fetch(t, &.{i});
                try db.checkNoNull(t.columns[i].name, t.columns[i].valid, t.rows);
            } else for (t.rules.keys) |k| for (k.columns) |c| if (k.primary and same(c, x.column)) return db.diag.fail("{s} is part of the PRIMARY KEY", .{x.column});
            try db.touch(arena, at);
            try db.changing(t.store);
            t.columns[i].not_null = x.value;
        },
        .default => |x| {
            _ = try find(db, arena, t, x.column);
            var defaults: std.ArrayList(table.Rules.Default) = .empty;
            if (t.rules.generatedOf(x.column) != null) return db.diag.fail("{s} is a generated column", .{x.column});
            for (t.rules.defaults) |d| if (!same(d.column, x.column)) try defaults.append(arena, d);
            if (x.text) |text| {
                try defaults.append(arena, .{ .column = x.column, .text = text });
                try db.checkRules(arena, t, .{ .defaults = defaults.items[defaults.items.len - 1 ..] });
            }
            try db.touch(arena, at);
            try db.changing(t.store);
            var rules = t.rules;
            rules.defaults = defaults.items;
            try setRules(db, t, rules);
        },
        .primary_key => |columns| {
            for (t.rules.keys) |k| if (k.primary) return db.diag.fail("a table has only one PRIMARY KEY", .{});
            const targets = try columnsOf(db, arena, t, columns);
            try db.fetch(t, targets);
            for (targets) |i| try db.checkNoNull(t.columns[i].name, t.columns[i].valid, t.rows);
            try checkKey(db, arena, t, name, columns);
            var rules = t.rules;
            rules.keys = try std.mem.concat(arena, table.Rules.Key, &.{ rules.keys, &.{.{ .columns = columns, .primary = true }} });
            try db.touch(arena, at);
            try db.changing(t.store);
            try setRules(db, t, rules);
            for (targets) |i| t.columns[i].not_null = true;
        },
        // The others make all rows new.
        .add => |x| {
            if (t.find(x.column.name) != null) return if (x.if_missing) {} else db.diag.fail("the column {s} exists already", .{x.column.name});
            const home = db.homeOf(t);
            const value = if (x.default) |text| try sql.parseExpr(arena, &db.diag, &home, text) else try node(arena, .null);
            if (x.default) |text| try db.checkRules(arena, t, .{ .defaults = &.{.{ .column = x.column.name, .text = text }} });
            var rules = t.rules;
            if (x.default) |text| rules.defaults = try std.mem.concat(arena, table.Rules.Default, &.{ t.rules.defaults, &.{.{ .column = x.column.name, .text = text }} });
            const values = try arena.alloc(*const Expr, t.columns.len + 1);
            const defs = try arena.alloc(sql.ColumnDef, t.columns.len + 1);
            keep(arena, t, values[0..t.columns.len], defs[0..t.columns.len]) catch |err| return err;
            values[t.columns.len] = value;
            defs[t.columns.len] = x.column;
            try rebuild(db, &e, name, at, values, defs, rules);
        },
        .drop => |x| {
            const i = t.find(x.column) orelse return if (x.if_exists) {} else db.noColumn(arena, t, x.column);
            if (t.columns.len == 1) return db.diag.fail("{s} is the only column", .{x.column});
            for (t.rules.keys) |k| for (k.columns) |c| if (same(c, x.column)) return db.diag.fail("{s} is part of a key", .{x.column});
            try checkApart(db, t, x.column);
            for (t.rules.indexes) |k| for (k.parts) |text| if (try reads(db, arena, t, text, x.column)) return db.diag.fail("the index {s} uses {s}", .{ k.name, x.column });
            var rules = t.rules;
            rules.generated = try without(arena, rules.generated, x.column);
            for (rules.generated) |g| if (try reads(db, arena, t, g.text, x.column)) return db.diag.fail("the generated column {s} uses {s}", .{ g.column, x.column });
            if (rules.generated.len == t.columns.len - 1) return db.diag.fail("{s} is the only column that is not generated", .{x.column});
            // A condition of only this column goes with it.
            var checks: std.ArrayList([]const u8) = .empty;
            for (rules.checks) |text| {
                if (!try reads(db, arena, t, text, x.column)) {
                    try checks.append(arena, text);
                    continue;
                }
                for (try columnsIn(db, arena, t, text)) |other| if (!same(other, x.column)) return db.diag.fail("CHECK ({s}) uses {s} and other columns", .{ text, x.column });
            }
            rules.checks = checks.items;
            rules.defaults = try without(arena, rules.defaults, x.column);
            rules.comments = try without(arena, rules.comments, x.column);
            const values = try arena.alloc(*const Expr, t.columns.len);
            const defs = try arena.alloc(sql.ColumnDef, t.columns.len);
            try keep(arena, t, values, defs);
            std.mem.copyForwards(*const Expr, values[i .. values.len - 1], values[i + 1 ..]);
            std.mem.copyForwards(sql.ColumnDef, defs[i .. defs.len - 1], defs[i + 1 ..]);
            try rebuild(db, &e, name, at, values[0 .. values.len - 1], defs[0 .. defs.len - 1], rules);
        },
        .type => |x| {
            const i = try find(db, arena, t, x.column);
            for (t.rules.keys) |k| for (k.columns) |c| if (same(c, x.column)) return db.diag.fail("changing the type of a key is not supported yet", .{});
            try checkApart(db, t, x.column);
            for (t.rules.checks) |text| if (try reads(db, arena, t, text, x.column)) return db.diag.fail("CHECK ({s}) uses {s}", .{ text, x.column });
            for (t.rules.generated) |g| if (same(g.column, x.column) or try reads(db, arena, t, g.text, x.column)) return db.diag.fail("the generated column {s} uses {s}", .{ g.column, x.column });
            const values = try arena.alloc(*const Expr, t.columns.len);
            const defs = try arena.alloc(sql.ColumnDef, t.columns.len);
            try keep(arena, t, values, defs);
            if (x.value) |v| values[i] = v;
            defs[i].type = try db.keepType(x.type);
            try rebuild(db, &e, name, at, values, defs, t.rules);
        },
    }
}

fn keep(arena: Allocator, t: *const Table, values: []*const Expr, defs: []sql.ColumnDef) Allocator.Error!void {
    for (values, defs, t.columns, 0..) |*v, *d, c, i| {
        v.* = try node(arena, .{ .place = .{ .relation = 0, .column = i } });
        d.* = .{ .name = c.name, .type = c.type, .not_null = c.not_null };
    }
}

fn renamed(arena: Allocator, names: []const []const u8, from: []const u8, to: []const u8) Allocator.Error![]const []const u8 {
    const result = try arena.dupe([]const u8, names);
    for (result) |*n| if (same(n.*, from)) {
        n.* = to;
    };
    return result;
}

fn setRules(db: *Database, t: *Table, new: table.Rules) !void {
    const own = try new.copy(db.allocator());
    t.rules.deinit(db.allocator());
    t.rules = own;
}

/// Puts a new table in the place of one, with values computed from its rows.
fn rebuild(db: *Database, e: *Engine, name: []const u8, at: usize, values: []const *const Expr, defs: []const sql.ColumnDef, rules: table.Rules) !void {
    const arena = e.arena;
    const columns = try arena.alloc(table.Column, defs.len);
    for (columns, defs) |*c, d| c.* = .{ .name = d.name, .type = d.type };
    const old = &db.tables.items[at];
    const new = (try e.changes(&.{.{ .table = .{ .name = lastPart(old.name), .table = try e.stored(name) } }}, null, values, columns)).new;
    for (defs, new.columns) |d, c| if (d.not_null) try db.checkNoNull(d.name, c.valid, new.rows);
    try db.changing(old.store);
    var made = try db.newTable(old.name, defs, rules, old.store);
    errdefer made.deinit(db.allocator());
    made.temporary = old.temporary;
    if (old.rows > 0) try table.append(db.allocator(), &made, new);
    try db.replace(at, made);
}
