//! Statements that change tables, with the rules that a table has for its rows. Everything is
//! computed and checked before the first change, so that a statement does all or nothing.
const std = @import("std");
const sql = @import("sql.zig");
const table = @import("table.zig");
const plan = @import("plan.zig");
const root = @import("root.zig");
const lastPart = @import("define.zig").lastPart;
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

    fn apply(p: *const Pending, db: *Database, arena: Allocator, at: usize) !void {
        var rows: usize = p.gone.len;
        for (p.updates.items) |u| rows += u.ids.len;
        for (p.added.items) |t| rows += t.rows;
        if (rows == 0) return;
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
    if (conflict == null or t.rules.keys.len > 1) for (t.rules.keys) |key| {
        const at = try columnsOf(db, arena, t, key.columns);
        for (try e.repeated(try pick(arena, rows, at))) |again| if (again) return repeatedKey(db, arena, t, key);
        const pairs = try partners(e, before, rows, at);
        if (if (pairs.ids) |ids| ids[0].len > 0 else before.rows > 0 and rows.rows > 0) return repeatedKey(db, arena, t, key);
    };
    try pending.added.append(arena, rows);
    return rows;
}

/// New values for the rows that fulfil a condition. Gives the rows as they will be.
fn setRows(db: *Database, e: *Engine, name: []const u8, t: *const Table, sources: []const Engine.Source, where: ?*const Expr, names: []const []const u8, given: []const *const Expr, pending: *Pending) !struct { ids: []const u32, rows: *const Table } {
    const arena = e.arena;
    const targets = try columnsOf(db, arena, t, names);
    const columns = try arena.alloc(table.Column, targets.len);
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
    // Only a table with rules, or RETURNING, needs whole rows.
    for (columns, new.columns) |to, from| if (to.not_null) try db.checkNoNull(to.name, from.valid, ids.len);
    if (targets.len > 0 and ids.len > 0) {
        if (t.rules.checks.len > 0) try checkRows(db, e, t, try overlay(e, name, targets, new, ids, ids));
        for (t.rules.keys) |key| {
            const at = try columnsOf(db, arena, t, key.columns);
            for (at) |k| {
                if (std.mem.indexOfScalar(usize, targets, k) != null) break;
            } else continue;
            const all = try overlay(e, name, targets, new, ids, try allRows(arena, t.rows));
            for (try e.repeated(try pick(arena, all, at))) |again| if (again) return repeatedKey(db, arena, t, key);
        }
    }
    if (targets.len > 0) try pending.updates.append(arena, .{ .targets = targets, .new = new, .ids = ids });
    return .{ .ids = ids, .rows = new };
}

/// Rows of a table, some of them with new values.
fn overlay(e: *Engine, name: []const u8, targets: []const usize, new: *const Table, ids: []const u32, wanted: []const u32) !*const Table {
    const arena = e.arena;
    const before = try e.stored(name);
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
        if (i.conflict != null and i.conflict.?.action != .nothing) return db.diag.fail("RETURNING with ON CONFLICT DO UPDATE is not supported yet", .{});
        break :returning .{ .table = try e.returning(db.tables.items[at].name, rows, i.returning) };
    } else null;
    try pending.apply(db, arena, at);
    return result;
}

fn newRows(db: *Database, e: *Engine, i: sql.Insert, t: *const Table, pending: *Pending) !*const Table {
    const arena = e.arena;
    var names = i.columns;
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
    return addRows(db, e, i.name, t, rows, targets, i.conflict, pending);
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
    const sources = try arena.alloc(Engine.Source, 1 + c.from.len);
    sources[0] = .{ .table = .{ .name = c.alias orelse lastPart(t.name), .table = try e.stored(c.name) } };
    for (sources[1..], c.from) |*to, from| to.* = .{ .from = from };
    var pending: Pending = .{};
    const found = try setRows(db, &e, c.name, t, sources, c.where, c.columns, c.values, &pending);
    var result: ?Result = null;
    if (c.returning.len > 0) {
        const rows = if (c.columns.len == 0) try e.rowsAt(try e.stored(c.name), found.ids) else try overlay(&e, c.name, pending.updates.items[0].targets, found.rows, found.ids, found.ids);
        result = .{ .table = try e.returning(c.alias orelse lastPart(t.name), rows, c.returning) };
    }
    if (c.columns.len == 0) pending = .{ .gone = found.ids };
    try pending.apply(db, arena, at);
    return result;
}

pub fn merge(db: *Database, arena: Allocator, m: sql.Merge) !void {
    const at = db.position(m.name) orelse return db.noTable(m.name);
    const t = &db.tables.items[at];
    var e = try db.engine(arena);
    const alias = if (m.alias.ptr == m.name.ptr) lastPart(t.name) else m.alias;
    const sources: []const Engine.Source = &.{ .{ .table = .{ .name = alias, .table = try e.stored(m.name) } }, .{ .from = m.source } };
    var pending: Pending = .{};
    const gone = try arena.alloc(bool, t.rows);
    @memset(gone, false);
    // Rows that a clause has taken do not get to the next one.
    var before = [2]?*const Expr{ null, null };
    const outside = try arena.create(sql.Select);
    const one = try node(arena, .{ .number = .{ .value = 1, .scale = 0 } });
    const target = try arena.create(sql.From);
    target.* = .{ .table = .{ .name = m.name, .alias = alias, .columns = &.{} } };
    outside.* = .{ .items = try arena.dupe(sql.SelectItem, &.{.{ .expr = .{ .expr = one, .name = "", .named = false } }}), .from = try arena.dupe(*const sql.From, &.{target}), .where = m.on };
    const alone = try node(arena, .{ .not = try node(arena, .{ .exists = outside }) });
    for (m.clauses) |c| {
        const side = @intFromBool(c.matched);
        var where: *const Expr = if (c.matched) m.on else alone;
        if (before[side]) |b| where = try and_(arena, where, b);
        if (c.condition) |only| {
            where = try and_(arena, where, only);
            // What is not true, which NULL is not either.
            const branches = try arena.dupe(Expr.Branch, &.{.{ .condition = only, .value = try node(arena, .{ .boolean = false }) }});
            before[side] = try and_(arena, before[side], try node(arena, .{ .case = .{ .operand = null, .branches = branches, .otherwise = try node(arena, .{ .boolean = true }) } }));
        } else before[side] = try node(arena, .{ .boolean = false });
        switch (c.action) {
            .nothing => {},
            .update => _ = try setRows(db, &e, m.name, t, sources, where, c.columns, c.values, &pending),
            .delete => for ((try setRows(db, &e, m.name, t, sources, where, &.{}, &.{}, &pending)).ids) |id| {
                gone[id] = true;
            },
            .insert => {
                const q = try arena.create(sql.Select);
                const items = try arena.alloc(sql.SelectItem, c.values.len);
                for (items, c.values) |*item, v| item.* = .{ .expr = .{ .expr = v, .name = "", .named = false } };
                q.* = .{ .items = if (c.all) &.{.{ .star = null }} else items, .from = try arena.dupe(*const sql.From, &.{m.source}), .where = where };
                _ = try newRows(db, &e, .{ .name = m.name, .columns = c.columns, .select = q }, t, &pending);
            },
        }
    }
    // Each clause was checked against the rows from before, and not against the others.
    for (t.rules.keys) |key| {
        const at_ = try columnsOf(db, arena, t, key.columns);
        var changed = false;
        for (pending.updates.items) |u| for (at_) |c| {
            changed = changed or std.mem.indexOfScalar(usize, u.targets, c) != null;
        };
        if (changed and pending.updates.items.len + pending.added.items.len > 1) return db.diag.fail("MERGE with several clauses, of which one changes the key of a table, is not supported yet", .{});
        if (pending.added.items.len < 2) continue;
        var all = pending.added.items[0];
        for (pending.added.items[1..]) |more| all = try e.joined(all, more);
        for (try e.repeated(try pick(arena, all, at_))) |again| if (again) return repeatedKey(db, arena, t, key);
    }
    var ids: std.ArrayList(u32) = .empty;
    for (gone, 0..) |g, i| if (g) try ids.append(arena, @intCast(i));
    pending.gone = ids.items;
    try pending.apply(db, arena, at);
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
            if (t.rules.checks.len > 0) return db.diag.fail("renaming columns of a table with CHECK is not supported yet", .{});
            // Rules name their columns.
            const defaults = try arena.dupe(table.Rules.Default, t.rules.defaults);
            for (defaults) |*d| if (same(d.column, x.from)) {
                d.column = x.to;
            };
            const keys = try arena.dupe(table.Rules.Key, t.rules.keys);
            for (keys) |*k| {
                const columns = try arena.dupe([]const u8, k.columns);
                for (columns) |*c| if (same(c.*, x.from)) {
                    c.* = x.to;
                };
                k.columns = columns;
            }
            const own = try gpa.dupe(u8, x.to);
            errdefer gpa.free(own);
            try db.touch(arena, at);
            try db.changing(t.store);
            try setRules(db, t, .{ .defaults = defaults, .checks = t.rules.checks, .keys = keys });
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
            for (t.rules.defaults) |d| if (!same(d.column, x.column)) try defaults.append(arena, d);
            if (x.text) |text| {
                try defaults.append(arena, .{ .column = x.column, .text = text });
                try db.checkRules(arena, t, .{ .defaults = defaults.items[defaults.items.len - 1 ..] });
            }
            try db.touch(arena, at);
            try db.changing(t.store);
            try setRules(db, t, .{ .defaults = defaults.items, .checks = t.rules.checks, .keys = t.rules.keys });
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
            if (t.rules.checks.len > 0) return db.diag.fail("dropping columns of a table with CHECK is not supported yet", .{});
            var rules = t.rules;
            var defaults: std.ArrayList(table.Rules.Default) = .empty;
            for (t.rules.defaults) |d| if (!same(d.column, x.column)) try defaults.append(arena, d);
            rules.defaults = defaults.items;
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
            if (t.rules.checks.len > 0) return db.diag.fail("changing types in a table with CHECK is not supported yet", .{});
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
