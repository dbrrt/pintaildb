//! Queries on a table of a database file whose columns do not fit in memory.
//!
//! The query runs on one part of the table after the other, and each part is gone before the next
//! one is read. What it finds in the parts is put together by a last query. If the query groups,
//! each part has its own groups, with a sum and a count for an average, and the last query groups
//! these again. Otherwise a part gives its rows, and where that is not enough, only the columns
//! and rows that the query needs.
const std = @import("std");
const sql = @import("sql.zig");
const table = @import("table.zig");
const files = @import("files.zig");
const storage = @import("store.zig");
const plan = @import("plan.zig");
const Allocator = std.mem.Allocator;
const Engine = plan.Engine;
const Error = sql.Error;
const Expr = sql.Expr;
const Select = sql.Select;
const Table = table.Table;
const Type = table.Type;

/// The rows of a table that a query sees.
pub const Window = struct { table: *const Table, first: usize, rows: usize };

/// What the last query calls the rows of the parts. No name in SQL looks like this.
const all_parts = "\x00parts";
/// Groups of parts are put together before there are more than this, and twice as many as before.
const many_groups = if (@import("builtin").is_test) 1 << 12 else 1 << 20;

/// Runs a query in parts if it needs that. Null if not, or if it is not of a kind that can.
pub fn run(e: *Engine, q: *const Select, names: ?*const plan.Names) Error!?*const Table {
    if (e.memory_limit == 0 or e.window != null or e.keep != null or e.outer != null) return null;
    if (q.from.len != 1 or q.from[0].* != .table or q.unnests or q.lateral) return null;
    const from = q.from[0].table;
    if (from.columns.len > 0) return null;
    var scope = names;
    while (scope) |s| : (scope = s.outer) if (std.ascii.eqlIgnoreCase(s.name, from.name)) return null;
    const t = &e.catalog.tables[e.catalog.find(from.name) orelse return null];
    if (t.store == null or t.rows <= storage.group_rows) return null;

    var needed: Needed = .{ .t = t, .q = q, .used = try e.arena.alloc(bool, t.columns.len) };
    @memset(needed.used, false);
    try needed.query();
    if (needed.special) return null;
    var bytes: u64 = 0;
    for (t.columns, needed.used) |*c, used| if (used) {
        bytes += missing(c, t.rows);
    };
    if (bytes == 0) return null;
    var loaded: u64 = 0;
    for (e.catalog.tables) |x| if (x.store != null) for (x.columns) |*c| if (c.saved.from == null) {
        loaded += size(c, x.rows);
    };
    if (bytes +| loaded <= e.memory_limit) return null;

    const groups = (t.rows + storage.group_rows - 1) / storage.group_rows;
    const step = std.math.clamp(@as(u64, @intFromFloat(@as(f64, @floatFromInt(e.memory_limit / 4)) / @as(f64, @floatFromInt(bytes)) * @as(f64, @floatFromInt(groups)))), 1, groups);
    const since = e.start();
    defer e.note(since, "{s}: {d} rows in parts of {d}", .{ t.name, t.rows, step * storage.group_rows });
    var r: Runner = .{ .e = e, .t = t, .q = q, .names = names, .step = @intCast(step * storage.group_rows), .merged = .init(e.gpa) };
    defer r.merged.deinit();
    if (try r.grouped()) |result| return result;
    return try r.rows(&needed);
}

/// What a column takes in memory.
fn size(c: *const table.Column, rows: usize) u64 {
    const width: u64 = inline for (.{ i8, i16, i32 }) |T| {
        if (c.min >= std.math.minInt(T) and c.max <= std.math.maxInt(T)) break @sizeOf(T);
    } else 8;
    var bytes = rows * width;
    for (c.saved.segments.items) |x| if (x.nulls) {
        bytes += rows / 8;
        break;
    };
    for (c.saved.texts.items) |x| bytes += x.bytes + @as(u64, x.count) * @sizeOf([]const u8);
    return bytes;
}

fn missing(c: *const table.Column, rows: usize) u64 {
    return if (c.saved.from != null) size(c, rows) else 0;
}

/// Finds the columns that a query reads.
const Needed = struct {
    t: *const Table,
    q: *const Select,
    used: []bool,
    /// Whether it has something that needs all rows at once, or that this does not know.
    special: bool = false,

    fn query(n: *Needed) Error!void {
        const q = n.q;
        n.special = q.qualify != null or q.limit_by != null or q.offset_by != null or q.with.len > 0;
        for (q.items) |*item| {
            // They can stand for any columns.
            if (item.* != .expr) @memset(n.used, true);
            var i: usize = 0;
            while (item.part(i)) |x| : (i += 1) try n.visit(x);
        }
        try n.others();
        if (q.where) |w| try n.visit(w);
    }

    /// What is not in the items or in WHERE.
    fn others(n: *Needed) Error!void {
        for ([_][]const *const Expr{ n.q.group_by, n.q.distinct_on }) |list| for (list) |x| try n.visit(x);
        if (n.q.having) |x| try n.visit(x);
        for (n.q.order_by) |o| try n.visit(o.expr);
    }

    fn visit(n: *Needed, x: *const Expr) Error!void {
        switch (x.*) {
            .window, .exists, .scalar, .in_query => n.special = true,
            .columns, .place => @memset(n.used, true),
            .column => |c| {
                // `a.b` can be a field of the column a.
                const own = n.t.find(c.name);
                const whole = if (c.table) |name| n.t.find(name) else null;
                for ([_]?usize{ own, whole }) |at| if (at) |i| {
                    n.used[i] = true;
                };
                if (own != null or whole != null) return;
                for (n.q.items) |item| if (item == .expr and std.ascii.eqlIgnoreCase(item.expr.name, c.name)) return;
                @memset(n.used, true);
            },
            else => try plan.walk(x, n, visit),
        }
    }
};

const Runner = struct {
    e: *Engine,
    t: *const Table,
    q: *const Select,
    names: ?*const plan.Names,
    step: usize,
    /// The columns of what the parts give.
    types: []const Type = &.{},
    found: std.ArrayList(*const Table) = .empty,
    found_rows: usize = 0,
    /// Has what `found` leads to while groups are put together again and again.
    merged: std.heap.ArenaAllocator,

    /// Runs a query on each part. With `merge`, that query puts what the parts gave together.
    fn each(r: *Runner, q: *const Select, merge: ?*const Select, enough: usize) Error!void {
        const e = r.e;
        r.found = .empty;
        r.found_rows = 0;
        r.types = &.{};
        var after_merge: usize = 0;
        var first: usize = 0;
        while (first < r.t.rows and r.found_rows < enough) : (first += r.step) {
            var arena: std.heap.ArenaAllocator = .init(e.gpa);
            defer arena.deinit();
            var part = r.inside(arena.allocator());
            part.window = .{ .table = r.t, .first = first, .rows = @min(r.step, r.t.rows - first) };
            const t = try part.query(q, r.names, null);
            e.now = part.now;
            try r.keep(&part, if (merge == null) e.arena else r.merged.allocator(), t);
            if (merge) |again| if (r.found_rows > @max(many_groups, 2 * after_merge)) {
                var other: std.heap.ArenaAllocator = .init(e.gpa);
                errdefer other.deinit();
                var inner = r.inside(arena.allocator());
                const groups = try inner.query(again, try r.together(&inner), null);
                r.found = .empty;
                r.found_rows = 0;
                try r.keep(&inner, other.allocator(), groups);
                r.merged.deinit();
                r.merged = other;
                after_merge = r.found_rows;
            };
        }
        if (merge == null) return;
        // The result can have texts of the parts, so they have to last as long as it.
        const names = try r.together(e);
        const all = names.table.?;
        r.found = .empty;
        r.found_rows = 0;
        try r.keep(e, e.arena, all);
    }

    /// An engine whose memory does not last.
    fn inside(r: *const Runner, arena: Allocator) Engine {
        var part = r.e.*;
        part.arena = arena;
        part.twins = .empty;
        part.shared = .empty;
        part.profile = null;
        part.notes = null;
        return part;
    }

    /// Copies a result, so that the memory it is in can go.
    fn keep(r: *Runner, e: *Engine, arena: Allocator, given: *const Table) Error!void {
        // Every part has the same types, and only these lead to memory that stays.
        if (r.types.len == 0) {
            const types = try r.e.arena.alloc(Type, given.columns.len);
            for (types, given.columns) |*to, *c| to.* = try c.declaredType().copy(r.e.arena);
            r.types = types;
        }
        if (given.rows == 0 and r.found.items.len > 0) return;
        const names = try e.arena.alloc([]const u8, given.columns.len);
        for (names, given.columns) |*name, c| name.* = c.name;
        const t = try e.convert(given, r.types, names);
        for (t.columns) |*c| try e.fetch(c, t.rows);
        const own = try arena.create(Table);
        own.* = try files.emptyTable(arena, names, r.types);
        try table.append(arena, own, t);
        for (own.columns, t.columns) |*to, from| {
            to.declared = from.declared;
            if (to.type.kind == .varchar) to.strings = try plan.newStrings(arena, if (own.rows > 0) to.dictionary.keys() else &.{""});
        }
        // Later parts can replace this one's memory, but the list lasts as long as the query.
        try r.found.append(r.e.arena, own);
        r.found_rows += own.rows;
    }

    /// What the parts gave as a table with a name.
    fn together(r: *Runner, e: *Engine) Error!*const plan.Names {
        const parts = r.found.items;
        const columns = try e.arena.alloc([]const ?table.Column, r.types.len);
        for (columns, 0..) |*c, i| {
            const own = try e.arena.alloc(?table.Column, parts.len);
            for (own, parts) |*to, p| to.* = p.columns[i];
            c.* = own;
        }
        const t = try plan.stack(e, parts, columns, false);
        for (t.columns, parts[0].columns) |*to, from| {
            to.name = from.name;
            to.declared = from.declared;
        }
        const names = try e.arena.create(plan.Names);
        names.* = .{ .name = all_parts, .table = t, .outer = null };
        return names;
    }

    fn sourceOf(r: *const Runner) Allocator.Error![]const *const sql.From {
        const from = try r.e.arena.create(sql.From);
        from.* = .{ .table = .{ .name = all_parts, .alias = r.q.from[0].table.alias, .columns = &.{} } };
        return r.e.arena.dupe(*const sql.From, &.{from});
    }

    /// The query on the rows of all parts.
    fn rows(r: *Runner, needed: *Needed) Error!*const Table {
        const e = r.e;
        const arena = e.arena;
        const q = r.q;
        var part = q.*;
        var last = q.*;
        last.where = null;
        last.from = try r.sourceOf();
        const groups = q.group_by.len > 0 or q.group_all or q.sets != null or q.having != null or for (q.items) |*item| {
            if (item.has(plan.hasAggregate)) break true;
        } else false;
        const simple = !groups and !q.distinct and q.distinct_on.len == 0 and q.percent == null;
        const enough = if (simple) q.offset +| (q.limit orelse std.math.maxInt(usize)) else std.math.maxInt(usize);
        if (simple and q.order_by.len == 0) {
            // Each part gives rows of the result.
            part.offset = 0;
            if (q.limit != null) part.limit = enough;
            try r.each(&part, null, enough);
            last.items = &.{.{ .star = null }};
            return e.query(&last, try r.together(e), null);
        }
        // What only WHERE reads is not needed after it.
        @memset(needed.used, false);
        needed.q = &last;
        try needed.query();
        var items: std.ArrayList(sql.SelectItem) = .empty;
        for (r.t.columns, needed.used) |c, used| if (used) {
            try items.append(arena, .{ .expr = .{ .expr = try r.column(c.name), .name = c.name, .named = true } });
        };
        // Such as count(*) of the rows that WHERE keeps.
        if (items.items.len == 0) try items.append(arena, .{ .expr = .{ .expr = try e.node_(.{ .number = .{ .value = 1, .scale = 0 } }), .name = "\x00one", .named = true } });
        part = .{ .items = items.items, .from = q.from, .where = q.where };
        if (simple and q.limit != null) if (try r.plainOrder()) |order| {
            // No other rows of a part can be among the first ones of all.
            part.order_by = order;
            part.limit = enough;
        };
        try r.each(&part, null, std.math.maxInt(usize));
        return e.query(&last, try r.together(e), null);
    }

    fn column(r: *const Runner, name: []const u8) Error!*const Expr {
        return r.e.node_(.{ .column = .{ .name = name } });
    }

    /// ORDER BY without names and numbers of items. Null if it is not that simple.
    fn plainOrder(r: *const Runner) Error!?[]const sql.OrderItem {
        const order = try r.e.arena.dupe(sql.OrderItem, r.q.order_by);
        for (order) |*o| {
            if (o.all) return null;
            o.expr = r.meant(o.expr) orelse return null;
            if (sql.hasUnnest(o.expr)) return null;
        }
        for (r.q.items) |*item| if (item.has(sql.hasUnnest)) return null;
        return order;
    }

    /// What an expression of ORDER BY or GROUP BY stands for. In GROUP BY, columns come before the
    /// names of items.
    fn meant(r: *const Runner, x: *const Expr) ?*const Expr {
        const items = r.q.items;
        if (x.* == .number and x.number.scale == 0) {
            const n = x.number.value;
            if (n < 1 or n > items.len) return null;
            for (items[0..@intCast(n)]) |item| if (item != .expr) return null;
            return items[@intCast(n - 1)].expr.expr;
        }
        if (x.* == .column and x.column.table == null) for (items) |item| {
            if (item == .expr and std.ascii.eqlIgnoreCase(item.expr.name, x.column.name)) return item.expr.expr;
        };
        return x;
    }

    /// The query with groups that are made for each part first. Null if that is not possible.
    fn grouped(r: *Runner) Error!?*const Table {
        const e = r.e;
        const arena = e.arena;
        const q = r.q;
        if (q.sets != null or q.distinct_on.len > 0) return null;
        for (q.items) |*item| if (item.* != .expr or item.has(sql.hasUnnest)) return null;
        const has = for (q.items) |item| {
            if (plan.hasAggregate(item.expr.expr)) break true;
        } else false;
        if (!has and q.group_by.len == 0 and !q.group_all and !q.distinct) return null;

        var keys: std.ArrayList(*const Expr) = .empty;
        for (q.group_by) |k| try keys.append(arena, if (k.* == .column and r.t.find(k.column.name) != null) k else r.meant(k) orelse return null);
        if (q.group_all or (!has and q.group_by.len == 0)) for (q.items) |item| if (!plan.hasAggregate(item.expr.expr)) try keys.append(arena, item.expr.expr);
        for (keys.items) |k| if (plan.hasAggregate(k)) return null;

        var m: Mapper = .{ .r = r, .keys = keys.items };
        _ = try m.query();
        if (!m.known) return null;
        var items: std.ArrayList(sql.SelectItem) = .empty;
        var again: std.ArrayList(sql.SelectItem) = .empty;
        const own_keys = try arena.alloc(*const Expr, keys.items.len);
        for (keys.items, own_keys, 0..) |k, *own, i| {
            const name = try Mapper.nameOf(arena, 'k', i);
            own.* = try r.column(name);
            try items.append(arena, .{ .expr = .{ .expr = k, .name = name, .named = true } });
            try again.append(arena, .{ .expr = .{ .expr = own.*, .name = name, .named = true } });
        }
        for (m.partial.items, 0..) |x, i| {
            const name = try Mapper.nameOf(arena, 's', i);
            try items.append(arena, .{ .expr = .{ .expr = x, .name = name, .named = true } });
            try again.append(arena, .{ .expr = .{ .expr = try m.whole(i), .name = name, .named = true } });
        }
        if (items.items.len == 0) return null;
        const part: Select = .{ .items = items.items, .from = q.from, .where = q.where, .group_by = keys.items };
        const merge: Select = .{ .items = again.items, .from = try r.sourceOf(), .group_by = own_keys };
        const before = e.diag.*;
        r.each(&part, if (keys.items.len > 0) &merge else null, std.math.maxInt(usize)) catch |err| {
            if (err != error.Sql or r.found.items.len > 0) return err;
            // Such as the average of something that has no sum. Then the rows are needed.
            e.diag.* = before;
            return null;
        };
        const names = try r.together(e);
        // An average divides what the decimals stand for only once, as it does without parts.
        const t = names.table.?;
        const columns = try arena.alloc(table.Column, t.columns.len + m.partial.items.len);
        @memcpy(columns[0..t.columns.len], t.columns);
        for (columns[t.columns.len..], t.columns[keys.items.len..], 0..) |*to, c, i| {
            to.* = c;
            to.name = try Mapper.nameOf(arena, 'r', i);
            to.type.scale = 0;
        }
        const wide = try arena.create(Table);
        wide.* = .{ .name = "", .columns = columns, .rows = t.rows };
        const found = try arena.create(plan.Names);
        found.* = .{ .name = all_parts, .table = wide, .outer = null };
        m.types = r.types[keys.items.len..];
        var last = try m.query();
        last.where = null;
        last.from = try r.sourceOf();
        last.group_all = false;
        last.group_by = if (has or q.group_by.len > 0 or q.group_all) own_keys else &.{};
        return try e.query(&last, found, null);
    }
};

/// Makes expressions over the groups of all parts from those of the query.
const Mapper = struct {
    r: *Runner,
    keys: []const *const Expr,
    /// What each part computes.
    partial: std.ArrayList(*const Expr) = .empty,
    /// Its types, once the parts have run.
    types: ?[]const Type = null,
    known: bool = true,

    fn nameOf(arena: Allocator, letter: u8, i: usize) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "\x00{c}{d}", .{ letter, i });
    }

    fn query(m: *Mapper) Error!Select {
        const arena = m.r.e.arena;
        var q = m.r.q.*;
        const items = try arena.dupe(sql.SelectItem, q.items);
        for (items) |*item| item.expr.expr = try m.expr(item.expr.expr);
        q.items = items;
        if (q.having) |h| q.having = try m.named(h);
        const order = try arena.dupe(sql.OrderItem, q.order_by);
        for (order) |*o| {
            if (o.all or m.r.meant(o.expr) != o.expr) continue;
            // A number or a name of an item stays, all else is over the groups.
            if (o.expr.* == .number) m.known = false;
            o.expr = try m.named(o.expr);
        }
        q.order_by = order;
        return q;
    }

    /// Here names of items are possible too, if no column has them.
    fn named(m: *Mapper, x: *const Expr) Error!*const Expr {
        if (x.* == .column and x.column.table == null and m.r.t.find(x.column.name) == null) return m.expr(m.r.meant(x) orelse x);
        return m.expr(x);
    }

    fn isKey(m: *const Mapper, key: *const Expr, x: *const Expr) bool {
        if (key.* != .column or x.* != .column) return sql.equal(key, x);
        if (!std.ascii.eqlIgnoreCase(key.column.name, x.column.name)) return false;
        const alias = m.r.q.from[0].table.alias;
        for ([_]?[]const u8{ key.column.table, x.column.table }) |name| if (name) |n| if (!std.ascii.eqlIgnoreCase(n, alias)) return sql.equal(key, x);
        return true;
    }

    fn expr(m: *Mapper, x: *const Expr) Error!*const Expr {
        for (m.keys, 0..) |k, i| if (m.isKey(k, x)) return m.r.column(try nameOf(m.r.e.arena, 'k', i));
        switch (x.*) {
            .aggregate => return m.aggregate(x),
            // HAVING can have such a name inside of something.
            .column => {
                m.known = false;
                return x;
            },
            else => {},
        }
        const copy = try m.r.e.arena.create(Expr);
        copy.* = try m.inside(Expr, x.*);
        return copy;
    }

    fn inside(m: *Mapper, comptime T: type, v: T) Error!T {
        if (T == Type) return v;
        switch (@typeInfo(T)) {
            .pointer => |p| {
                if (T == *const Expr) return m.expr(v);
                if (p.child == u8 or p.child == Select or p.child == table.Type) return v;
                const arena = m.r.e.arena;
                if (p.size == .one) {
                    const copy = try arena.create(p.child);
                    copy.* = try m.inside(p.child, v.*);
                    return copy;
                }
                const copy = try arena.alloc(p.child, v.len);
                for (copy, v) |*to, from| to.* = try m.inside(p.child, from);
                return copy;
            },
            .optional => |o| return if (v) |x| try m.inside(o.child, x) else null,
            .@"struct" => |s| {
                var copy: T = v;
                inline for (s.fields) |f| @field(copy, f.name) = try m.inside(f.type, @field(v, f.name));
                return copy;
            },
            .@"union" => switch (v) {
                inline else => |x, tag| return @unionInit(T, @tagName(tag), try m.inside(@TypeOf(x), x)),
            },
            else => return v,
        }
    }

    fn aggregate(m: *Mapper, x: *const Expr) Error!*const Expr {
        const e = m.r.e;
        const a = x.aggregate;
        if (a.distinct or a.more != null) {
            m.known = false;
            return x;
        }
        switch (a.func) {
            .count, .sum, .min, .max => return m.whole(try m.find(a.func, a.arg)),
            .avg => {
                const sum = try m.find(.sum, a.arg);
                const count = try m.find(.count, a.arg);
                const types = m.types orelse return x;
                const t = types[sum];
                const double: Type = .{ .kind = .double };
                const n = try e.node_(.{ .aggregate = .{ .func = .sum, .arg = try m.r.column(try nameOf(e.arena, 's', count)) } });
                if (t.kind == .double) return e.node_(.{ .binary = .{ .op = .div, .left = try m.whole(sum), .right = n } });
                const raw = try e.node_(.{ .aggregate = .{ .func = .sum, .arg = try m.r.column(try nameOf(e.arena, 'r', sum)) } });
                var unit: f64 = 1;
                for (0..t.scale) |_| unit *= 10;
                return e.node_(.{ .binary = .{
                    .op = .div,
                    .left = try e.node_(.{ .cast = .{ .value = raw, .type = double } }),
                    .right = try e.node_(.{ .binary = .{ .op = .mul, .left = try e.node_(.{ .cast = .{ .value = n, .type = double } }), .right = try e.node_(.{ .double = unit }) } }),
                } });
            },
            else => {
                m.known = false;
                return x;
            },
        }
    }

    /// The place of what the parts compute.
    fn find(m: *Mapper, func: sql.AggregateFn, arg: ?*const Expr) Error!usize {
        const x = try m.r.e.node_(.{ .aggregate = .{ .func = func, .arg = arg } });
        for (m.partial.items, 0..) |other, i| if (sql.equal(other, x)) return i;
        try m.partial.append(m.r.e.arena, x);
        return m.partial.items.len - 1;
    }

    /// The value for all parts from those of each.
    fn whole(m: *Mapper, i: usize) Error!*const Expr {
        const e = m.r.e;
        const func = m.partial.items[i].aggregate.func;
        const arg = try m.r.column(try nameOf(e.arena, 's', i));
        const x = try e.node_(.{ .aggregate = .{ .func = if (func == .count) .sum else func, .arg = arg } });
        return if (func == .count) e.node_(.{ .cast = .{ .value = x, .type = .{ .kind = .bigint } } }) else x;
    }
};

/// How much memory a setting allows. Null if there is no limit, and an error if it is not a size.
pub fn parseSize(text: []const u8, all: u64) error{ NoNumber, NoUnit }!?u64 {
    const s = std.mem.trim(u8, text, " \t");
    if (std.mem.startsWith(u8, s, "-") or std.ascii.eqlIgnoreCase(s, "none") or std.ascii.eqlIgnoreCase(s, "null")) return null;
    const end = std.mem.indexOfNone(u8, s, "0123456789.") orelse s.len;
    const n = std.fmt.parseFloat(f64, s[0..end]) catch return error.NoNumber;
    const unit = std.mem.trim(u8, s[end..], " \t");
    if (std.mem.eql(u8, unit, "%")) return std.math.lossyCast(u64, @as(f64, @floatFromInt(all)) / 100 * n);
    if (std.ascii.eqlIgnoreCase(unit, "b") or std.ascii.eqlIgnoreCase(unit, "byte") or std.ascii.eqlIgnoreCase(unit, "bytes")) return std.math.lossyCast(u64, n);
    if (unit.len == 0) return error.NoUnit;
    const power = std.mem.indexOfScalar(u8, "kmgt", std.ascii.toLower(unit[0])) orelse return error.NoUnit;
    const rest = unit[1..];
    const base: f64 = if (rest.len == 0 or std.ascii.eqlIgnoreCase(rest, "b")) 1000 else if (std.ascii.eqlIgnoreCase(rest, "ib")) 1024 else return error.NoUnit;
    return std.math.lossyCast(u64, n * std.math.pow(f64, base, @floatFromInt(power + 1)));
}

/// `476.8 MiB`, with what is after the first digit cut off.
pub fn sizeText(arena: Allocator, bytes: u64) Allocator.Error![]const u8 {
    if (bytes == 0) return "none";
    if (bytes < 1024) return std.fmt.allocPrint(arena, "{d} bytes", .{bytes});
    var unit: usize = 0;
    var left = bytes;
    while (left >= 1 << 20 and unit < 4) : (unit += 1) left >>= 10;
    return std.fmt.allocPrint(arena, "{d}.{d} {s}", .{ left >> 10, (left & 1023) * 10 >> 10, ([_][]const u8{ "KiB", "MiB", "GiB", "TiB", "PiB" })[unit] });
}

test parseSize {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "500MB", "476.8 MiB" }, .{ "1.5 GiB", "1.5 GiB" }, .{ "100kb", "97.6 KiB" }, .{ "2tb", "1.8 TiB" },
        .{ "50%", "500 bytes" },   .{ "7 bytes", "7 bytes" }, .{ "3m", "2.8 MiB" },
    }) |x| try testing.expectEqualStrings(x[1], try sizeText(arena.allocator(), (try parseSize(x[0], 1000)).?));
    for ([_][]const u8{ "-1", "none", " NONE " }) |x| try testing.expectEqual(null, try parseSize(x, 1000));
    for ([_][]const u8{ "", "abc", "1.2.3GB" }) |x| try testing.expectError(error.NoNumber, parseSize(x, 1000));
    for ([_][]const u8{ "5", "5 xb", "5kbb", "5 k b" }) |x| try testing.expectError(error.NoUnit, parseSize(x, 1000));
}
