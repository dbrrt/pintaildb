//! Changes a query before it is planned, so that subqueries and WITH compute only what is read.
//!
//! - Conditions on the result of a subquery are copied into it. If WITH is read in several places,
//!   it gets the conditions of all of them, joined by OR. The originals stay where they are.
//! - If the result is joined with a small table that has conditions, the subquery reads only rows
//!   with a key that is left there.
//! - Columns that nobody reads are dropped.
//! - An outer join becomes a smaller one if a condition drops the rows without a partner anyway.
//! - Where repeated rows do not matter, a joined table of which nothing is read becomes EXISTS.
//!
//! Only conditions that cannot fail, and that are not true for NULL, are copied. That makes it right
//! for the sides of outer joins too: a row that loses its partner has NULL there, and the original
//! condition drops it.
const std = @import("std");
const plan = @import("plan.zig");
const sql = @import("sql.zig");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Error = sql.Error;
const Expr = sql.Expr;
const From = sql.From;
const Select = sql.Select;

/// The query itself, or a changed copy of it.
pub fn rewrite(arena: Allocator, catalog: table.Catalog, q: *const Select) Error!*const Select {
    var copier: Copier = .{ .arena = arena };
    const copy = try copier.select(q);
    var r: Rewriter = .{ .arena = arena, .catalog = catalog };
    // The copies, in the order they were made. Few queries have more than some dozens.
    for (copier.derived.items, 0..) |a, i| for (copier.derived.items[i + 1 ..]) |b| if (a != b and sql.alike(a, b)) {
        try r.twins.put(arena, a, {});
        try r.twins.put(arena, b, {});
    };
    try r.query(copy, null, false);
    return copy;
}

/// Copies a tree, so that it can be changed in place. A subquery that is in it twice stays one.
const Copier = struct {
    arena: Allocator,
    done: std.AutoHashMapUnmanaged(*const Select, *Select) = .empty,
    /// Subqueries in FROM that group.
    derived: std.ArrayList(*const Select) = .empty,

    fn select(c: *Copier, q: *const Select) Allocator.Error!*Select {
        if (c.done.get(q)) |copy| return copy;
        const copy = try c.arena.create(Select);
        copy.* = try c.value(Select, q.*);
        try c.done.put(c.arena, q, copy);
        return copy;
    }

    fn value(c: *Copier, comptime T: type, v: T) Allocator.Error!T {
        switch (@typeInfo(T)) {
            .pointer => |p| {
                if (p.child == Select) return c.select(v);
                if (p.child == u8) return v;
                if (p.size == .one) {
                    const copy = try c.arena.create(p.child);
                    copy.* = try c.value(p.child, v.*);
                    return copy;
                }
                const copy = try c.arena.alloc(p.child, v.len);
                for (copy, v) |*to, from| to.* = try c.value(p.child, from);
                return copy;
            },
            .optional => |o| return if (v) |x| try c.value(o.child, x) else null,
            .@"struct" => |s| {
                var copy: T = v;
                inline for (s.fields) |f| @field(copy, f.name) = try c.value(f.type, @field(v, f.name));
                return copy;
            },
            .@"union" => switch (v) {
                inline else => |x, tag| {
                    const copy = @unionInit(T, @tagName(tag), try c.value(@TypeOf(x), x));
                    if (T == From and tag == .query and Rewriter.aggregates(copy.query.select)) try c.derived.append(c.arena, copy.query.select);
                    return copy;
                },
            },
            else => return v,
        }
    }
};

/// What a name of WITH stands for, and who reads it.
const Cte = struct {
    with: *sql.With,
    outer: ?*Cte,
    /// Null if they are not known.
    names: ?[]const []const u8,
    readers: usize = 0,
    /// For each reader its conditions, over the positions of the columns.
    conditions: std.ArrayList([]const *const Expr) = .empty,
    used: []bool = &.{},
    /// Whether repeated rows matter to no reader.
    once: bool = true,
};

const Leaf = struct {
    alias: []const u8,
    names: ?[]const []const u8,
    /// Whether FROM gives the columns other names.
    renamed: bool = false,
    what: union(enum) { base: *const table.Table, query: *From, cte: *Cte, set: *From, other },
};

const Place = struct { leaf: usize, column: usize };

/// What can be compared without a cast that changes the meaning.
const Class = enum { number, double, single, date, timestamp, zoned, time, varchar, boxed, boolean };

fn classOf(t: table.Type) Class {
    if (t.isBoxed()) return .boxed;
    if (t.kind == .double and t.bits == 32) return .single;
    return switch (t.kind) {
        .time => .time,
        .bigint, .decimal => .number,
        .double => .double,
        .date => .date,
        .timestamp => if (t.isZoned()) .zoned else .timestamp,
        .varchar => .varchar,
        .boolean => .boolean,
    };
}

const Rewriter = struct {
    arena: Allocator,
    catalog: table.Catalog,
    /// Subqueries that say the same as another. They run once, so they must stay the same.
    twins: std.AutoHashMapUnmanaged(*const Select, void) = .empty,

    fn query(r: *Rewriter, q: *Select, outer: ?*Cte, once: bool) Error!void {
        const arena = r.arena;
        const ctes = try arena.alloc(*Cte, q.with.len);
        var scope = outer;
        for (ctes, q.with) |*cte, *w| {
            cte.* = try r.define(@constCast(w), scope);
            cte.*.used = try arena.alloc(bool, if (cte.*.names) |n| n.len else 0);
            @memset(cte.*.used, false);
            scope = cte.*;
        }
        try r.body(q, scope, once);

        // The last ones first, since they read those before.
        var kept: usize = ctes.len;
        var i = ctes.len;
        while (i > 0) {
            i -= 1;
            const cte = ctes[i];
            const w = cte.with;
            if (cte.readers == 0) continue;
            const inner: *Select = @constCast(w.select);
            if (w.recursive) {
                try r.query(inner, cte, false);
            } else {
                try r.limit(cte, inner);
                if (cte.names) |names| if (try r.prune(inner, cte.used)) |left| {
                    w.columns = try pick(arena, names, left);
                };
                try r.query(inner, cte.outer, cte.once);
            }
            kept -= 1;
            // Only behind the ones that are still to come.
            @constCast(q.with)[kept] = w.*;
        }
        q.with = q.with[kept..];
    }

    fn define(r: *Rewriter, w: *sql.With, scope: ?*Cte) Error!*Cte {
        const cte = try r.arena.create(Cte);
        cte.* = .{ .with = w, .outer = scope, .names = if (w.recursive) null else try r.renamed(try r.namesOf(w.select, scope), w.columns) };
        return cte;
    }

    /// The scope of the parts of `q`, without noting who reads what.
    fn inside(r: *Rewriter, q: *const Select, outer: ?*Cte) Error!?*Cte {
        var scope = outer;
        for (q.with) |*w| scope = try r.define(@constCast(w), scope);
        return scope;
    }

    fn renamed(r: *Rewriter, names: ?[]const []const u8, new: []const []const u8) Error!?[]const []const u8 {
        const old = names orelse return null;
        if (new.len == 0) return old;
        if (new.len > old.len) return null;
        const result = try r.arena.dupe([]const u8, old);
        @memcpy(result[0..new.len], new);
        return result;
    }

    fn pick(arena: Allocator, names: []const []const u8, kept: []const usize) Error![]const []const u8 {
        const result = try arena.alloc([]const u8, kept.len);
        for (result, kept) |*to, i| to.* = names[i];
        return result;
    }

    // --- What a query is

    /// `a UNION b` and the like are `SELECT * FROM` them.
    fn setOf(q: *const Select) ?@FieldType(From, "set") {
        if (q.with.len > 0 or q.distinct or q.where != null or q.group_by.len > 0 or q.sets != null or q.group_all or q.having != null or q.qualify != null) return null;
        if (q.items.len != 1 or q.items[0] != .star or q.items[0].star != null or q.from.len != 1 or q.from[0].* != .set or q.from[0].set.by_name) return null;
        return q.from[0].set;
    }

    fn aggregates(q: *const Select) bool {
        if (q.group_by.len > 0 or q.sets != null or q.group_all or q.having != null) return true;
        if (q.qualify) |e| if (plan.hasAggregate(e)) return true;
        for (q.items) |*item| if (item.has(plan.hasAggregate)) return true;
        for (q.order_by) |o| if (plan.hasAggregate(o.expr)) return true;
        return false;
    }

    fn windows(q: *const Select) bool {
        if (q.qualify != null) return true;
        for (q.items) |*item| if (item.has(plan.hasWindow)) return true;
        for (q.order_by) |o| if (plan.hasWindow(o.expr)) return true;
        return false;
    }

    /// Whether every row of the result comes from one row of the FROM clause.
    fn isPlain(q: *const Select) bool {
        return q.limit == null and q.offset == 0 and !aggregates(q) and !windows(q);
    }

    // --- Names

    fn namesOf(r: *Rewriter, q: *const Select, outer: ?*Cte) Error!?[]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        var leaves: ?[]const Leaf = null;
        for (q.items) |item| switch (item) {
            .expr => |x| try names.append(r.arena, x.name),
            .each => return null,
            .star => |only| {
                if (leaves == null) leaves = try r.leavesOf(q, try r.inside(q, outer)) orelse return null;
                for (leaves.?) |leaf| {
                    if (only) |o| if (!std.ascii.eqlIgnoreCase(o, leaf.alias)) continue;
                    try names.appendSlice(r.arena, leaf.names orelse return null);
                }
            },
        };
        return names.items;
    }

    /// The tables of a FROM clause, in the order of their columns. Null if columns count as one.
    fn leavesOf(r: *Rewriter, q: *const Select, scope: ?*Cte) Error!?[]Leaf {
        var leaves: std.ArrayList(Leaf) = .empty;
        for (q.from) |item| if (!try r.addLeaves(&leaves, item, scope)) return null;
        return leaves.items;
    }

    fn addLeaves(r: *Rewriter, leaves: *std.ArrayList(Leaf), item: *const From, scope: ?*Cte) Error!bool {
        const leaf: Leaf = switch (item.*) {
            .table => |t| leaf: {
                var s = scope;
                while (s) |cte| : (s = cte.outer) if (std.ascii.eqlIgnoreCase(cte.with.name, t.name))
                    break :leaf .{ .alias = t.alias, .names = try r.renamed(cte.names, t.columns), .renamed = t.columns.len > 0, .what = .{ .cte = cte } };
                if (r.catalog.find(t.name)) |i| {
                    const base = &r.catalog.tables[i];
                    const names = try r.arena.alloc([]const u8, base.columns.len);
                    for (names, base.columns) |*to, c| to.* = c.name;
                    break :leaf .{ .alias = t.alias, .names = try r.renamed(names, t.columns), .renamed = t.columns.len > 0, .what = .{ .base = base } };
                }
                break :leaf .{ .alias = t.alias, .names = null, .what = .other };
            },
            .query => |x| .{ .alias = x.alias, .names = try r.renamed(try r.namesOf(x.select, scope), x.columns), .what = .{ .query = @constCast(item) } },
            .set => |x| if (x.by_name) return false else .{ .alias = "", .names = try r.namesOf(x.left, scope), .what = .{ .set = @constCast(item) } },
            .summary, .pivot, .system => return false,
            .join => |j| {
                if (j.natural or j.using.len > 0 or j.kind == .positional or j.kind == .asof or j.kind == .asof_left) return false;
                return try r.addLeaves(leaves, j.left, scope) and try r.addLeaves(leaves, j.right, scope);
            },
            .file => |x| .{ .alias = x.alias, .names = null, .what = .other },
            .values => |x| .{ .alias = x.alias, .names = null, .what = .other },
            .series => |x| .{ .alias = x.alias, .names = null, .what = .other },
        };
        try leaves.append(r.arena, leaf);
        return true;
    }

    /// Where a column comes from, if that is certain.
    fn resolve(leaves: []const Leaf, name: @FieldType(Expr, "column")) ?Place {
        var found: ?Place = null;
        for (leaves, 0..) |leaf, i| {
            if (name.table) |t| if (!std.ascii.eqlIgnoreCase(t, leaf.alias)) continue;
            for (leaf.names orelse return null, 0..) |n, k| if (std.ascii.eqlIgnoreCase(n, name.name)) {
                if (found != null) return null;
                found = .{ .leaf = i, .column = k };
            };
        }
        return found;
    }

    fn classAt(r: *Rewriter, leaves: []const Leaf, place: Place, scope: ?*Cte) Error!?Class {
        return switch (leaves[place.leaf].what) {
            .base => |t| classOf(t.columns[place.column].type),
            .query => |x| r.classOfColumn(x.query.select, place.column, scope),
            .cte => |cte| if (cte.with.recursive) null else r.classOfColumn(cte.with.select, place.column, cte.outer),
            .set => |x| r.classOfBoth(x.set, place.column, scope),
            .other => null,
        };
    }

    fn classOfBoth(r: *Rewriter, x: @FieldType(From, "set"), column: usize, scope: ?*Cte) Error!?Class {
        const left = try r.classOfColumn(x.left, column, scope) orelse return null;
        const right = try r.classOfColumn(x.right, column, scope) orelse return null;
        return if (left == right) left else null;
    }

    /// The type of a column of a result, if that is easy to say.
    fn classOfColumn(r: *Rewriter, q: *const Select, column: usize, outer: ?*Cte) Error!?Class {
        if (setOf(q)) |x| return r.classOfBoth(x, column, outer);
        const scope = try r.inside(q, outer);
        const leaves = try r.leavesOf(q, scope) orelse return null;
        const e = try r.columnOf(q, column, leaves) orelse return null;
        return switch (e.*) {
            .column => |c| r.classAt(leaves, resolve(leaves, c) orelse return null, scope),
            .number => .number,
            .string => .varchar,
            .date => .date,
            .timestamp => .timestamp,
            .cast => |x| classOf(x.type),
            else => null,
        };
    }

    /// The expression that gives a column of a result.
    fn columnOf(r: *Rewriter, q: *const Select, column: usize, leaves: []const Leaf) Error!?*const Expr {
        var left = column;
        for (q.items) |item| switch (item) {
            .expr => |x| {
                if (left == 0) return x.expr;
                left -= 1;
            },
            .each => return null,
            .star => |only| for (leaves) |leaf| {
                if (only) |o| if (!std.ascii.eqlIgnoreCase(o, leaf.alias)) continue;
                const names = leaf.names orelse return null;
                if (left < names.len) {
                    if (leaf.alias.len == 0) return null;
                    const e = try r.arena.create(Expr);
                    e.* = .{ .column = .{ .table = leaf.alias, .name = names[left] } };
                    return if (resolve(leaves, e.column) != null) e else null;
                }
                left -= names.len;
            },
        };
        return null;
    }

    // --- The parts of a query

    fn body(r: *Rewriter, q: *Select, scope: ?*Cte, once_outside: bool) Error!void {
        const arena = r.arena;
        const plain = isPlain(q);
        const once = plain and (once_outside or q.distinct);
        try r.fewerOuterJoins(q, scope);
        if (once) try r.partnersToExists(q, scope);

        var equalities: std.ArrayList([2]*const Expr) = .empty;
        var conditions: std.ArrayList(*const Expr) = .empty;
        if (q.where) |w| try plan.conjunctsOf(arena, w, &conditions);
        for (q.from) |item| try r.joins(item, true, &conditions, &equalities);
        for (conditions.items) |c| if (c.* == .binary and c.binary.op == .eq) try equalities.append(arena, .{ c.binary.left, c.binary.right });

        if (try r.leavesOf(q, scope)) |leaves| {
            const lists = try arena.alloc(std.ArrayList(*const Expr), leaves.len);
            @memset(lists, .empty);
            for (conditions.items) |c| {
                var leaf: ?usize = null;
                if (!isSafe(c) or !oneLeaf(leaves, c, &leaf)) continue;
                try lists[leaf.?].append(arena, try r.toPlaces(leaves, c));
            }
            // From `a = b` and a condition on `a` follows one on `b`.
            var grown = true;
            while (grown) {
                grown = false;
                for (equalities.items) |pair| for ([_][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |way| {
                    const from = pair[way[0]];
                    const to = pair[way[1]];
                    if (from.* != .column or to.* != .column) continue;
                    const a = resolve(leaves, from.column) orelse continue;
                    const b = resolve(leaves, to.column) orelse continue;
                    if (a.leaf == b.leaf) continue;
                    const class = try r.classAt(leaves, a, scope) orelse continue;
                    if (class != try r.classAt(leaves, b, scope)) continue;
                    for (try arena.dupe(*const Expr, lists[a.leaf].items)) |c| {
                        if (!onlyColumn(c, a.column)) continue;
                        const new = try r.move(c, b.column);
                        for (lists[b.leaf].items) |other| {
                            if (sql.equal(other, new)) break;
                        } else {
                            try lists[b.leaf].append(arena, new);
                            grown = true;
                        }
                    }
                };
            }
            try r.keysOfSmall(q, leaves, conditions.items, lists, scope);
            var names: Names = .{ .arena = arena };
            try names.query(q);
            for (leaves, lists) |*leaf, list| {
                const used = try arena.alloc(bool, if (leaf.names) |n| n.len else 0);
                for (used, 0..) |*u, i| u.* = names.has(leaf.alias, leaf.names.?[i]) or starts(q, leaf.alias);
                switch (leaf.what) {
                    .query => |item| {
                        const x = &item.query;
                        const inner: *Select = @constCast(x.select);
                        if (r.twins.contains(inner)) {
                            try r.query(inner, scope, false);
                            continue;
                        }
                        for (list.items) |c| if (try r.takes(inner, c, scope)) try r.push(inner, c, scope);
                        if (leaf.names) |n| if (try r.prune(inner, used)) |kept| {
                            x.columns = try pick(arena, n, kept);
                        };
                        try r.query(inner, scope, once);
                    },
                    .cte => |cte| {
                        cte.readers += 1;
                        cte.once = cte.once and once;
                        try cte.conditions.append(arena, list.items);
                        // Names given here count the columns, so none may go.
                        if (leaf.names == null or leaf.renamed) @memset(used, true);
                        for (cte.used, used) |*to, u| to.* = to.* or u;
                    },
                    .set => |item| try r.sides(item, scope, once),
                    .base, .other => {},
                }
            }
        } else for (q.from) |item| try r.readAll(item, scope);

        var finder: Subqueries = .{ .r = r, .scope = scope };
        for (q.items) |*item| {
            var i: usize = 0;
            while (item.part(i)) |e| : (i += 1) try finder.visit(e);
        }
        for (q.from) |item| try finder.conditionsOf(item);
        if (q.where) |e| try finder.visit(e);
        for (q.group_by) |e| try finder.visit(e);
        if (q.having) |e| try finder.visit(e);
        if (q.qualify) |e| try finder.visit(e);
        for (q.order_by) |o| try finder.visit(o.expr);
        if (q.limit_by) |e| try finder.visit(e);
        if (q.offset_by) |e| try finder.visit(e);
    }

    /// From `a.k = b.k AND b.x = 1` follows `a.k IN (SELECT k FROM b WHERE x = 1)`.
    fn keysOfSmall(r: *Rewriter, q: *const Select, leaves: []const Leaf, conditions: []const *const Expr, lists: []std.ArrayList(*const Expr), scope: ?*Cte) Error!void {
        const arena = r.arena;
        for (q.from) |item| if (!innerOnly(item)) return;
        for (conditions) |c| {
            if (c.* != .binary or c.binary.op != .eq or c.binary.left.* != .column or c.binary.right.* != .column) continue;
            for ([_][2]*const Expr{ .{ c.binary.left, c.binary.right }, .{ c.binary.right, c.binary.left } }) |way| {
                const to = resolve(leaves, way[0].column) orelse continue;
                const from = resolve(leaves, way[1].column) orelse continue;
                const small = leaves[from.leaf];
                if (to.leaf == from.leaf or small.what != .base or small.renamed or small.what.base.rows > 200_000) continue;
                switch (leaves[to.leaf].what) {
                    .query, .cte => {},
                    else => continue,
                }
                const class = try r.classAt(leaves, to, scope) orelse continue;
                if (class != try r.classAt(leaves, from, scope)) continue;
                var where: ?*const Expr = null;
                for (conditions) |other| {
                    var leaf: ?usize = null;
                    if (!isSafe(other) or !oneLeaf(leaves, other, &leaf) or leaf.? != from.leaf) continue;
                    where = if (where) |x| try plan.operation(arena, .@"and", x, other) else other;
                }
                const keys = try arena.create(Select);
                const table_ = try arena.create(From);
                const base = small.what.base;
                const name = if (base.store == r.catalog.current and r.catalog.schema.len == 0) base.name else try std.fmt.allocPrint(arena, "{s}.{s}", .{ table.databaseName(base.store), base.name });
                table_.* = .{ .table = .{ .name = name, .alias = small.alias, .columns = &.{} } };
                keys.* = .{
                    .items = try arena.dupe(sql.SelectItem, &.{.{ .expr = .{ .expr = way[1], .name = "", .named = false } }}),
                    .from = try arena.dupe(*const From, &.{table_}),
                    .where = where orelse continue,
                };
                const in = try arena.create(Expr);
                in.* = .{ .in_query = .{ .value = try placeExpr(arena, to.column), .query = keys } };
                try lists[to.leaf].append(arena, in);
            }
        }
    }

    fn innerOnly(item: *const From) bool {
        return item.* != .join or (item.join.kind == .inner and innerOnly(item.join.left) and innerOnly(item.join.right));
    }

    /// Whether a name can mean something else inside of a query.
    fn hasWith(q: *const Select) bool {
        if (setOf(q)) |x| return hasWith(x.left) or hasWith(x.right);
        return q.with.len > 0;
    }

    /// Whether `*` shows the columns of a table.
    fn starts(q: *const Select, alias: []const u8) bool {
        for (q.items) |item| if (item == .each or (item == .star and (item.star == null or std.ascii.eqlIgnoreCase(item.star.?, alias)))) return true;
        return false;
    }

    fn sides(r: *Rewriter, item: *From, scope: ?*Cte, once: bool) Error!void {
        const x = &item.set;
        const own = !x.all or (once and x.op == .@"union");
        try r.query(@constCast(x.left), scope, own);
        try r.query(@constCast(x.right), scope, own);
    }

    /// For a FROM clause that is not understood: everything in it may be read.
    fn readAll(r: *Rewriter, item: *const From, scope: ?*Cte) Error!void {
        switch (item.*) {
            .table => |t| {
                var s = scope;
                while (s) |cte| : (s = cte.outer) if (std.ascii.eqlIgnoreCase(cte.with.name, t.name)) {
                    cte.readers += 1;
                    cte.once = false;
                    try cte.conditions.append(r.arena, &.{});
                    return @memset(cte.used, true);
                };
            },
            .query => |x| try r.query(@constCast(x.select), scope, false),
            .summary => |x| try r.query(@constCast(x.select), scope, false),
            .pivot => |x| try r.query(@constCast(x.select), scope, false),
            .system => {},
            .set => try r.sides(@constCast(item), scope, false),
            .join => |j| {
                try r.readAll(j.left, scope);
                try r.readAll(j.right, scope);
            },
            .file, .values, .series => {},
        }
    }

    /// Conditions of inner joins count as those of WHERE, unless an outer join comes after.
    fn joins(r: *Rewriter, item: *const From, top: bool, conditions: *std.ArrayList(*const Expr), equalities: *std.ArrayList([2]*const Expr)) Error!void {
        if (item.* != .join) return;
        const j = item.join;
        const inner = top and j.kind == .inner;
        try r.joins(j.left, inner, conditions, equalities);
        try r.joins(j.right, inner, conditions, equalities);
        const on = j.on orelse return;
        if (inner) return plan.conjunctsOf(r.arena, on, conditions);
        var list: std.ArrayList(*const Expr) = .empty;
        try plan.conjunctsOf(r.arena, on, &list);
        for (list.items) |c| if (c.* == .binary and c.binary.op == .eq) try equalities.append(r.arena, .{ c.binary.left, c.binary.right });
    }

    /// `a LEFT JOIN b ON ... WHERE b.x = 1` is an inner join.
    fn fewerOuterJoins(r: *Rewriter, q: *Select, scope: ?*Cte) Error!void {
        const any = for (q.from) |item| {
            if (item.* == .join) break true;
        } else false;
        if (!any) return;
        const leaves = try r.leavesOf(q, scope) orelse return;
        // Each new inner join has conditions that can change the next one.
        var changed = true;
        while (changed) {
            changed = false;
            var conditions: std.ArrayList(*const Expr) = .empty;
            var others: std.ArrayList([2]*const Expr) = .empty;
            if (q.where) |w| try plan.conjunctsOf(r.arena, w, &conditions);
            for (q.from) |item| try r.joins(item, true, &conditions, &others);
            var first: usize = 0;
            for (q.from) |item| changed = shrink(@constCast(item), leaves, &first, conditions.items) or changed;
        }
    }

    /// `first` is the position of the first table of `item`, and then of the one after it.
    fn shrink(item: *From, leaves: []const Leaf, first: *usize, conditions: []const *const Expr) bool {
        if (item.* != .join) {
            first.* += 1;
            return false;
        }
        const j = &item.join;
        const start = first.*;
        var changed = shrink(@constCast(j.left), leaves, first, conditions);
        const middle = first.*;
        changed = shrink(@constCast(j.right), leaves, first, conditions) or changed;
        const before = j.kind;
        const has_left = needsRow(leaves, start, middle, conditions);
        const has_right = needsRow(leaves, middle, first.*, conditions);
        j.kind = switch (j.kind) {
            .inner => .inner,
            .left => if (has_right) .inner else .left,
            .right => if (has_left) .inner else .right,
            .full => if (has_left and has_right) .inner else if (has_left) .left else if (has_right) .right else .full,
            .positional, .asof, .asof_left => j.kind,
        };
        return changed or j.kind != before;
    }

    /// Whether some condition is never true if all columns of these tables are NULL.
    fn needsRow(leaves: []const Leaf, start: usize, end: usize, conditions: []const *const Expr) bool {
        for (conditions) |c| if (rejectsNull(leaves, start, end, c)) return true;
        return false;
    }

    fn rejectsNull(leaves: []const Leaf, start: usize, end: usize, e: *const Expr) bool {
        const Column = struct {
            fn isIn(l: []const Leaf, from: usize, to: usize, x: *const Expr) bool {
                if (x.* != .column) return false;
                const place = resolve(l, x.column) orelse return false;
                return place.leaf >= from and place.leaf < to;
            }
        };
        return switch (e.*) {
            .binary => |x| switch (x.op) {
                .eq, .ne, .lt, .le, .gt, .ge => Column.isIn(leaves, start, end, x.left) or Column.isIn(leaves, start, end, x.right),
                .@"and" => rejectsNull(leaves, start, end, x.left) or rejectsNull(leaves, start, end, x.right),
                .@"or" => rejectsNull(leaves, start, end, x.left) and rejectsNull(leaves, start, end, x.right),
                else => false,
            },
            .between => |x| Column.isIn(leaves, start, end, x.value),
            .in_list => |x| Column.isIn(leaves, start, end, x.value),
            .like => |x| Column.isIn(leaves, start, end, x.value),
            .not => |x| x.* == .is_null and Column.isIn(leaves, start, end, x.is_null),
            else => false,
        };
    }

    /// `SELECT DISTINCT a.x FROM a, b WHERE a.k = b.k` only asks whether `b` has the key.
    fn partnersToExists(r: *Rewriter, q: *Select, scope: ?*Cte) Error!void {
        const arena = r.arena;
        const leaves = try r.leavesOf(q, scope) orelse return;
        if (leaves.len != 2) return;
        var conditions: std.ArrayList(*const Expr) = .empty;
        var others: std.ArrayList([2]*const Expr) = .empty;
        if (q.where) |w| try plan.conjunctsOf(arena, w, &conditions);
        const items: [2]*const From = if (q.from.len == 2) q.from[0..2].* else items: {
            const j = q.from[0].join;
            if (j.kind != .inner) return;
            try r.joins(q.from[0], true, &conditions, &others);
            break :items .{ j.left, j.right };
        };
        var shown: [2]bool = .{ false, false };
        for (q.items) |item| if (item != .expr or !readsKnown(leaves, item.expr.expr, &shown)) return;
        for (q.order_by) |o| if (!readsKnown(leaves, o.expr, &shown)) return;
        const gone: usize = if (!shown[1]) 1 else if (!shown[0]) 0 else return;
        var stay: ?*const Expr = null;
        var inside_: ?*const Expr = null;
        var joined = false;
        for (conditions.items) |c| {
            var reads: [2]bool = .{ false, false };
            if (plan.hasQuery(c) or !readsKnown(leaves, c, &reads)) return;
            const to = if (reads[gone]) &inside_ else &stay;
            if (reads[0] and reads[1] and c.* == .binary and c.binary.op == .eq) {
                var left: [2]bool = .{ false, false };
                var right: [2]bool = .{ false, false };
                _ = readsKnown(leaves, c.binary.left, &left);
                _ = readsKnown(leaves, c.binary.right, &right);
                if (left[0] != left[1] and right[0] != right[1]) joined = true;
            }
            to.* = if (to.*) |x| try plan.operation(arena, .@"and", x, c) else c;
        }
        if (!joined) return;
        if (stay == null and try r.differentValues(q, leaves, items, 1 - gone, inside_.?)) return;
        const one = try arena.create(Expr);
        one.* = .{ .number = .{ .value = 1, .scale = 0 } };
        const partner = try arena.create(Select);
        partner.* = .{
            .items = try arena.dupe(sql.SelectItem, &.{.{ .expr = .{ .expr = one, .name = "", .named = false } }}),
            .from = try arena.dupe(*const From, &.{items[gone]}),
            .where = inside_,
        };
        const exists = try arena.create(Expr);
        exists.* = .{ .exists = partner };
        q.where = if (stay) |x| try plan.operation(arena, .@"and", x, exists) else exists;
        q.from = try arena.dupe(*const From, &.{items[1 - gone]});
    }

    /// `SELECT DISTINCT a.k FROM t a, t b WHERE a.k = b.k AND a.v <> b.v` asks for the keys with more
    /// than one value: `SELECT k FROM t GROUP BY k HAVING min(v) <> max(v)`.
    fn differentValues(r: *Rewriter, q: *Select, leaves: []const Leaf, items: [2]*const From, stays: usize, condition: *const Expr) Error!bool {
        const arena = r.arena;
        for (items) |item| if (item.* != .table or item.table.columns.len > 0) return false;
        if (!std.ascii.eqlIgnoreCase(items[0].table.name, items[1].table.name) or q.order_by.len > 0 or q.limit != null or q.offset > 0) return false;
        var parts: std.ArrayList(*const Expr) = .empty;
        try plan.conjunctsOf(arena, condition, &parts);
        if (parts.items.len != 2) return false;
        const Pair = struct {
            /// The same column of both, as the one that stays has it.
            fn of(l: []const Leaf, stay: usize, op: sql.BinaryOp, e: *const Expr) ?*const Expr {
                if (e.* != .binary or e.binary.op != op or e.binary.left.* != .column or e.binary.right.* != .column) return null;
                const a = resolve(l, e.binary.left.column) orelse return null;
                const b = resolve(l, e.binary.right.column) orelse return null;
                if (a.leaf == b.leaf or a.column != b.column) return null;
                return if (a.leaf == stay) e.binary.left else e.binary.right;
            }
        };
        const first: usize = if (Pair.of(leaves, stays, .eq, parts.items[0]) != null) 0 else 1;
        const key = Pair.of(leaves, stays, .eq, parts.items[first]) orelse return false;
        const value = Pair.of(leaves, stays, .ne, parts.items[1 - first]) orelse return false;
        // min and max have to know the type.
        if (leaves[stays].what != .base) return false;
        switch (classOf(leaves[stays].what.base.columns[resolve(leaves, value.column).?.column].type)) {
            .number, .double, .date, .timestamp, .zoned, .varchar => {},
            else => return false,
        }
        const wanted = resolve(leaves, key.column).?;
        for (q.items) |item| {
            const e = item.expr.expr;
            if (e.* != .column or !std.meta.eql(resolve(leaves, e.column), wanted)) return false;
        }
        const new = try arena.alloc(Expr, 4);
        new[0] = .{ .is_null = key };
        new[1] = .{ .not = &new[0] };
        new[2] = .{ .aggregate = .{ .func = .min, .arg = value } };
        new[3] = .{ .aggregate = .{ .func = .max, .arg = value } };
        q.where = &new[1];
        q.group_by = try arena.dupe(*const Expr, &.{key});
        q.having = try plan.operation(arena, .ne, &new[2], &new[3]);
        q.from = try arena.dupe(*const From, &.{items[stays]});
        return true;
    }

    /// Notes which tables an expression reads. False if that is not certain.
    fn readsKnown(leaves: []const Leaf, e: *const Expr, reads: []bool) bool {
        var finder: struct {
            leaves: []const Leaf,
            reads: []bool,
            known: bool = true,
            fn visit(f: *@This(), x: *const Expr) Error!void {
                switch (x.*) {
                    .column => |c| if (resolve(f.leaves, c)) |p| {
                        f.reads[p.leaf] = true;
                    } else {
                        f.known = false;
                    },
                    .exists, .scalar, .in_query => f.known = false,
                    else => try plan.walk(x, f, visit),
                }
            }
        } = .{ .leaves = leaves, .reads = reads };
        finder.visit(e) catch return false;
        return finder.known;
    }

    // --- Conditions

    fn isLiteral(e: *const Expr) bool {
        return switch (e.*) {
            .number, .double, .date, .timestamp, .string => true,
            .interval => true,
            .binary => |x| (x.op == .add or x.op == .sub) and isLiteral(x.left) and isLiteral(x.right),
            .cast => |x| isLiteral(x.value) and x.value.* != .cast,
            else => false,
        };
    }

    fn isOperand(e: *const Expr) bool {
        return e.* == .column or isLiteral(e);
    }

    /// Whether a condition cannot fail, and is not true if all its columns are NULL.
    fn isSafe(e: *const Expr) bool {
        return switch (e.*) {
            .binary => |x| switch (x.op) {
                .eq, .ne, .lt, .le, .gt, .ge => isOperand(x.left) and isOperand(x.right) and (x.left.* == .column or x.right.* == .column),
                .@"and", .@"or" => isSafe(x.left) and isSafe(x.right),
                else => false,
            },
            .between => |x| x.value.* == .column and isOperand(x.low) and isOperand(x.high),
            .in_list => |x| x.value.* == .column and for (x.items) |i| {
                if (!isLiteral(i)) break false;
            } else true,
            .like => |x| x.value.* == .column and x.pattern.* == .string,
            else => false,
        };
    }

    fn oneLeaf(leaves: []const Leaf, e: *const Expr, leaf: *?usize) bool {
        var reads: [64]bool = @splat(false);
        if (leaves.len > reads.len or !readsKnown(leaves, e, reads[0..leaves.len])) return false;
        for (reads[0..leaves.len], 0..) |read, i| if (read) {
            if (leaf.* != null) return false;
            leaf.* = i;
        };
        return leaf.* != null;
    }

    /// Copies a condition and replaces its columns.
    fn replace(r: *Rewriter, e: *const Expr, context: anytype) Error!*const Expr {
        const new = switch (e.*) {
            .column, .place => return context.of(e),
            .binary => |x| Expr{ .binary = .{ .op = x.op, .left = try r.replace(x.left, context), .right = try r.replace(x.right, context) } },
            .between => |x| Expr{ .between = .{ .value = try r.replace(x.value, context), .low = try r.replace(x.low, context), .high = try r.replace(x.high, context) } },
            .in_list => |x| Expr{ .in_list = .{ .value = try r.replace(x.value, context), .items = x.items } },
            .like => |x| Expr{ .like = .{ .value = try r.replace(x.value, context), .pattern = x.pattern } },
            .in_query => |x| Expr{ .in_query = .{ .value = try r.replace(x.value, context), .query = x.query } },
            else => return e,
        };
        const copy = try r.arena.create(Expr);
        copy.* = new;
        return copy;
    }

    fn placeExpr(arena: Allocator, column: usize) Error!*const Expr {
        const e = try arena.create(Expr);
        e.* = .{ .place = .{ .relation = 0, .column = column } };
        return e;
    }

    fn toPlaces(r: *Rewriter, leaves: []const Leaf, e: *const Expr) Error!*const Expr {
        return r.replace(e, struct {
            arena: Allocator,
            leaves: []const Leaf,
            fn of(c: @This(), x: *const Expr) Error!*const Expr {
                return placeExpr(c.arena, resolve(c.leaves, x.column).?.column);
            }
        }{ .arena = r.arena, .leaves = leaves });
    }

    fn move(r: *Rewriter, e: *const Expr, column: usize) Error!*const Expr {
        return r.replace(e, struct {
            arena: Allocator,
            column: usize,
            fn of(c: @This(), _: *const Expr) Error!*const Expr {
                return placeExpr(c.arena, c.column);
            }
        }{ .arena = r.arena, .column = column });
    }

    fn onlyColumn(e: *const Expr, column: usize) bool {
        var finder: struct {
            column: usize,
            only: bool = true,
            fn visit(f: *@This(), x: *const Expr) Error!void {
                if (x.* == .place) f.only = f.only and x.place.column == f.column else try plan.walk(x, f, visit);
            }
        } = .{ .column = column };
        finder.visit(e) catch return false;
        return finder.only;
    }

    /// Whether a condition on columns of the result means the same on the rows before.
    fn takes(r: *Rewriter, q: *const Select, condition: *const Expr, outer: ?*Cte) Error!bool {
        var finder: struct {
            r: *Rewriter,
            q: *const Select,
            outer: ?*Cte,
            all: bool = true,
            fn visit(f: *@This(), x: *const Expr) Error!void {
                if (x.* != .place) return plan.walk(x, f, visit);
                f.all = f.all and try f.r.takesColumn(f.q, x.place.column, f.outer);
            }
        } = .{ .r = r, .q = q, .outer = outer };
        if (plan.hasQuery(condition) and hasWith(q)) return false;
        try finder.visit(condition);
        return finder.all;
    }

    fn takesColumn(r: *Rewriter, q: *const Select, column: usize, outer: ?*Cte) Error!bool {
        if (q.limit != null or q.offset > 0) return false;
        if (setOf(q)) |x| return try r.classOfBoth(x, column, outer) != null and
            try r.takesColumn(x.left, column, outer) and try r.takesColumn(x.right, column, outer);
        if (q.sets != null or windows(q)) return false;
        const leaves = try r.leavesOf(q, try r.inside(q, outer)) orelse return false;
        const e = try r.columnOf(q, column, leaves) orelse return false;
        // A column of a query around this one would mean something else.
        const own = if (e.* == .column) resolve(leaves, e.column) orelse return false else null;
        if (own == null and !isLiteral(e)) return false;
        if (!aggregates(q) or q.group_all) return true;
        if (q.group_by.len == 0) return false;
        if (own == null) return true;
        for (q.group_by) |key| switch (key.*) {
            .column => |c| if (std.meta.eql(resolve(leaves, c), own)) return true,
            .number => |n| if (n.scale == 0 and n.value == column + 1) return true,
            else => {},
        };
        return false;
    }

    /// Adds a condition on columns of the result, which `takes` has checked, to WHERE.
    fn push(r: *Rewriter, q: *Select, condition: *const Expr, outer: ?*Cte) Error!void {
        if (setOf(q)) |x| {
            try r.push(@constCast(x.left), condition, outer);
            return r.push(@constCast(x.right), condition, outer);
        }
        const leaves = (try r.leavesOf(q, try r.inside(q, outer))).?;
        const own = try r.replace(condition, struct {
            r: *Rewriter,
            q: *const Select,
            leaves: []const Leaf,
            fn of(c: @This(), x: *const Expr) Error!*const Expr {
                return (try c.r.columnOf(c.q, x.place.column, c.leaves)).?;
            }
        }{ .r = r, .q = q, .leaves = leaves });
        q.where = if (q.where) |w| try plan.operation(r.arena, .@"and", w, own) else own;
    }

    /// Gives WITH the conditions of those who read it, if all of them have some.
    fn limit(r: *Rewriter, cte: *Cte, q: *Select) Error!void {
        // Long lists of alternatives cost more than they save.
        if (cte.conditions.items.len > 16) return;
        var any: ?*const Expr = null;
        for (cte.conditions.items, 0..) |list, i| {
            var all: ?*const Expr = null;
            // Inside of OR, a subquery costs more than it saves.
            for (list) |c| if (!(cte.conditions.items.len > 1 and plan.hasQuery(c)) and try r.takes(q, c, cte.outer)) {
                all = if (all) |x| try plan.operation(r.arena, .@"and", x, c) else c;
            };
            const own = all orelse return;
            const known = for (cte.conditions.items[0..i]) |other| {
                if (sql.equal(other, list)) break true;
            } else false;
            if (!known) any = if (any) |x| try plan.operation(r.arena, .@"or", x, own) else own;
        }
        if (any) |x| try r.push(q, x, cte.outer);
    }

    // --- Columns

    /// Drops the columns that are not used, and gives the positions of the others. Null if all stay.
    fn prune(r: *Rewriter, q: *Select, used: []const bool) Error!?[]const usize {
        const keep = try r.arena.dupe(bool, used);
        if (std.mem.indexOfScalar(bool, keep, false) == null) return null;
        if (!try r.canPrune(q, keep)) return null;
        // One column has to stay, or there would be no rows.
        if (std.mem.indexOfScalar(bool, keep, true) == null) keep[0] = true;
        var kept: std.ArrayList(usize) = .empty;
        for (keep, 0..) |k, i| if (k) try kept.append(r.arena, i);
        if (kept.items.len == keep.len) return null;
        try r.drop(q, kept.items);
        return kept.items;
    }

    /// Also marks the columns that the query itself needs.
    fn canPrune(r: *Rewriter, q: *const Select, keep: []bool) Error!bool {
        if (setOf(q)) |x| {
            if (x.op != .@"union" or !x.all or q.order_by.len > 0) return false;
            return try r.canPrune(x.left, keep) and try r.canPrune(x.right, keep);
        }
        if (q.distinct or q.group_all or q.items.len != keep.len) return false;
        for (q.items) |item| if (item != .expr) return false;
        // How many rows there are depends on these.
        for (q.items, keep) |item, *k| k.* = k.* or sql.hasUnnest(item.expr.expr);
        for (q.group_by) |e| if (e.* == .number) return false;
        for (q.order_by) |o| if (o.expr.* == .number) return false;
        // Other parts of the query can use the names of its columns.
        var names: Names = .{ .arena = r.arena };
        if (q.where) |e| try names.visit(e);
        for (q.group_by) |e| try names.visit(e);
        if (q.having) |e| try names.visit(e);
        if (q.qualify) |e| try names.visit(e);
        for (q.order_by) |o| try names.visit(o.expr);
        for (q.items, keep) |item, *k| if (item.expr.named and names.has("", item.expr.name)) {
            k.* = true;
        };
        // Without a key, it is the aggregate that makes it one row.
        if (q.group_by.len == 0 and q.sets == null) {
            const first = for (q.items, 0..) |item, i| {
                if (plan.hasAggregate(item.expr.expr)) break i;
            } else return true;
            for (q.items, keep) |item, k| {
                if (k and plan.hasAggregate(item.expr.expr)) break;
            } else keep[first] = true;
        }
        return true;
    }

    fn drop(r: *Rewriter, q: *Select, kept: []const usize) Error!void {
        if (setOf(q)) |x| {
            try r.drop(@constCast(x.left), kept);
            return r.drop(@constCast(x.right), kept);
        }
        const items = try r.arena.alloc(sql.SelectItem, kept.len);
        for (items, kept) |*to, i| to.* = q.items[i];
        q.items = items;
    }
};

/// Changes the subqueries inside of expressions.
const Subqueries = struct {
    r: *Rewriter,
    scope: ?*Cte,

    fn visit(s: *Subqueries, e: *const Expr) Error!void {
        switch (e.*) {
            .exists => |q| try s.r.query(@constCast(q), s.scope, true),
            .scalar => |q| try s.r.query(@constCast(q), s.scope, false),
            .in_query => |x| {
                try s.visit(x.value);
                try s.r.query(@constCast(x.query), s.scope, true);
            },
            else => try plan.walk(e, s, visit),
        }
    }

    fn conditionsOf(s: *Subqueries, item: *const From) Error!void {
        if (item.* != .join) return;
        try s.conditionsOf(item.join.left);
        try s.conditionsOf(item.join.right);
        if (item.join.on) |on| try s.visit(on);
    }
};

/// All names of columns in a query, also those in its subqueries. Some may mean other columns,
/// which only makes the list too long.
const Names = struct {
    arena: Allocator,
    list: std.ArrayList(@FieldType(Expr, "column")) = .empty,

    fn has(n: *const Names, alias: []const u8, name: []const u8) bool {
        for (n.list.items) |c| if (std.ascii.eqlIgnoreCase(c.name, name)) {
            const t = c.table orelse return true;
            if (std.ascii.eqlIgnoreCase(t, alias)) return true;
        } else if (c.table) |t| {
            // It can also be a field of a struct.
            if (std.ascii.eqlIgnoreCase(t, name)) return true;
        };
        return false;
    }

    fn visit(n: *Names, e: *const Expr) Error!void {
        switch (e.*) {
            .column => |c| try n.list.append(n.arena, c),
            .exists, .scalar => |q| try n.query(q),
            .in_query => |x| {
                try n.visit(x.value);
                try n.query(x.query);
            },
            else => try plan.walk(e, n, visit),
        }
    }

    fn query(n: *Names, q: *const Select) Error!void {
        for (q.with) |w| try n.query(w.select);
        for (q.items) |*item| {
            var i: usize = 0;
            while (item.part(i)) |e| : (i += 1) try n.visit(e);
        }
        for (q.from) |item| try n.source(item);
        if (q.where) |e| try n.visit(e);
        for (q.group_by) |e| try n.visit(e);
        if (q.having) |e| try n.visit(e);
        if (q.qualify) |e| try n.visit(e);
        for (q.order_by) |o| try n.visit(o.expr);
        if (q.limit_by) |e| try n.visit(e);
        if (q.offset_by) |e| try n.visit(e);
    }

    fn source(n: *Names, item: *const From) Error!void {
        switch (item.*) {
            .table, .series, .file, .values => {},
            .query => |x| if (x.select.unnests) try n.query(x.select),
            // Subqueries in FROM do not see the tables next to them.
            .set, .summary, .pivot, .system => {},
            .join => |x| {
                try n.source(x.left);
                try n.source(x.right);
                if (x.on) |on| try n.visit(on);
                for (x.using) |name| try n.list.append(n.arena, .{ .name = name });
            },
        }
    }
};
