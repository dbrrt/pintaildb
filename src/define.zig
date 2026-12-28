//! What a database knows besides its tables: views, macros, sequences and so on. They are kept as
//! the SQL that they were written in, and the parser puts them into the queries that use them.
const std = @import("std");
const table = @import("table.zig");
const Store = @import("store.zig").Store;
const Database = @import("root.zig").Database;
const Allocator = std.mem.Allocator;
const same = std.ascii.eqlIgnoreCase;

pub const Kind = enum { view, macro, table_macro, sequence, schema, prepared, variable, type };

pub const Definition = struct {
    kind: Kind,
    /// `schema.name`, or only the name in the schema main.
    name: []const u8,
    /// The database file that it belongs to. Null for the database in memory, and for what belongs
    /// to the session: prepared statements and variables.
    store: ?*Store = null,
    /// Found without the name of its database, whatever the current one is.
    temporary: bool = false,
    /// Set until the end of the transaction that has made it.
    fresh: bool = false,
    /// A query, an expression, the name of a type, or the value of a variable. `null_text` for NULL.
    text: []const u8 = "",
    /// Columns of a view, or parameters of a macro.
    names: []const []const u8 = &.{},
    /// For each parameter the value that it has without an argument, or nothing.
    defaults: []const []const u8 = &.{},
    /// The type of a variable.
    type: table.Type = .{ .kind = .varchar },
    missing: bool = false,
    /// The next value of a sequence, which is null after the last one.
    next: ?i64 = null,
    last: ?i64 = null,
    step: i64 = 1,
    end: i64 = std.math.maxInt(i64),
    /// Where a sequence starts again after its end, if it has CYCLE.
    low: i64 = 1,
    start: i64 = 1,
    cycle: bool = false,
    /// Other forms of a macro, with other parameters.
    more: []const Form = &.{},
    /// What COMMENT ON says about a view.
    comment: []const u8 = "",
    /// `next` and `last` of a sequence as its file has them.
    kept: [2]?i64 = .{ null, null },

    pub const Form = struct {
        names: []const []const u8,
        defaults: []const []const u8,
        text: []const u8,

        fn copy(form: Form, gpa: Allocator) Allocator.Error!Form {
            const text = try gpa.dupe(u8, form.text);
            errdefer gpa.free(text);
            const names = try copyList(gpa, form.names);
            errdefer freeList(gpa, names);
            return .{ .names = names, .defaults = try copyList(gpa, form.defaults), .text = text };
        }

        fn deinit(form: Form, gpa: Allocator) void {
            gpa.free(form.text);
            freeList(gpa, form.names);
            freeList(gpa, form.defaults);
        }
    };

    /// Whether the file does not know yet which values the sequence gave.
    pub fn hasMoved(d: *const Definition) bool {
        return d.kind == .sequence and d.store != null and d.next != d.kept[0];
    }

    /// The schema that it is in, or nothing for main.
    pub fn schema(d: *const Definition) []const u8 {
        return schemaOf(d.name);
    }

    pub fn copy(d: Definition, gpa: Allocator) Allocator.Error!Definition {
        var result = d;
        result.name = try gpa.dupe(u8, d.name);
        errdefer gpa.free(result.name);
        result.text = try gpa.dupe(u8, d.text);
        errdefer gpa.free(result.text);
        result.names = try copyList(gpa, d.names);
        errdefer freeList(gpa, result.names);
        result.defaults = try copyList(gpa, d.defaults);
        errdefer freeList(gpa, result.defaults);
        result.comment = try gpa.dupe(u8, d.comment);
        errdefer gpa.free(result.comment);
        const more = try gpa.alloc(Form, d.more.len);
        errdefer gpa.free(more);
        var done: usize = 0;
        errdefer for (more[0..done]) |form| form.deinit(gpa);
        for (more, d.more) |*to, form| {
            to.* = try form.copy(gpa);
            done += 1;
        }
        result.more = more;
        return result;
    }

    pub fn deinit(d: Definition, gpa: Allocator) void {
        gpa.free(d.name);
        gpa.free(d.text);
        freeList(gpa, d.names);
        freeList(gpa, d.defaults);
        gpa.free(d.comment);
        for (d.more) |form| form.deinit(gpa);
        gpa.free(d.more);
    }
};

fn copyList(gpa: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const result = try gpa.alloc([]const u8, list.len);
    var done: usize = 0;
    errdefer {
        for (result[0..done]) |x| gpa.free(x);
        gpa.free(result);
    }
    for (result, list) |*to, from| {
        to.* = try gpa.dupe(u8, from);
        done += 1;
    }
    return result;
}

fn freeList(gpa: Allocator, list: []const []const u8) void {
    for (list) |x| gpa.free(x);
    gpa.free(list);
}

/// `shop` of `shop.k`, and nothing of `k`.
pub fn schemaOf(name: []const u8) []const u8 {
    return name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse 0];
}

/// `k` of `shop.k`.
pub fn lastPart(name: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, name, '.')) |i| name[i + 1 ..] else name;
}

/// Where the text of a view or of a rule was written. Its names are looked for here first.
pub const Home = struct {
    store: ?*Store,
    schema: []const u8 = "",
    /// Whether they must be here. Otherwise the session comes next.
    only: bool = false,
};

pub const Definitions = struct {
    list: std.ArrayList(Definition) = .empty,
    /// Which databases and tables there are.
    database: ?*const Database = null,
    home: ?Home = null,

    pub fn deinit(d: *Definitions, gpa: Allocator) void {
        for (d.list.items) |x| x.deinit(gpa);
        d.list.deinit(gpa);
        d.* = .{};
    }

    /// The same ones for a text that belongs somewhere. They share the list.
    pub fn within(d: *const Definitions, home: Home) Definitions {
        var result = d.*;
        result.home = home;
        return result;
    }

    /// The one with this name in this database, whatever the current one is.
    pub fn at(d: *const Definitions, kind: Kind, store: ?*const Store, name: []const u8) ?*Definition {
        for (d.list.items) |*x| if (x.kind == kind and x.store == store and same(x.name, name)) return x;
        return null;
    }

    /// The one that a name stands for.
    pub fn find(d: *const Definitions, kind: Kind, name: []const u8) ?*Definition {
        if (kind == .prepared or kind == .variable) return d.at(kind, null, name);
        var places = d.placesOf(name);
        while (places.next()) |place| {
            for (d.list.items) |*x| if (x.kind == kind and place.has(x.store, x.temporary, x.name)) return x;
            // A table hides views that are further away.
            if (kind == .view and d.home != null and d.tableAt(place) != null) return null;
        }
        return null;
    }

    /// The table that a name in the text of a view stands for, with its database, or null if there
    /// is none.
    pub fn tableNamed(d: *const Definitions, arena: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        var places = d.placesOf(name);
        while (places.next()) |place| if (d.tableAt(place)) |t| return try full(arena, t.store, t.name);
        return null;
    }

    /// A name that means the same in every database.
    pub fn full(arena: Allocator, store: ?*const Store, name: []const u8) Allocator.Error![]const u8 {
        return std.mem.concat(arena, u8, &.{ table.databaseName(store), ".", name });
    }

    fn tableAt(d: *const Definitions, place: Place) ?*const table.Table {
        const db = d.database orelse return null;
        for (db.tables.items) |*t| if (place.has(t.store, t.temporary, t.name)) return t;
        return null;
    }

    /// The schema of names without one, or nothing for main.
    pub fn schemaNow(d: *const Definitions) []const u8 {
        return if (d.database) |db| db.schema else "";
    }

    /// The database that a name for something new is in, and the rest of the name. Null if there is
    /// no such database or schema.
    pub fn split(d: *const Definitions, arena: Allocator, name: []const u8) Allocator.Error!?struct { ?*Store, []const u8 } {
        const current = if (d.database) |db| db.current else null;
        const first = schemaOf(name);
        if (first.len == 0 and d.schemaNow().len > 0) return .{ current, try std.mem.concat(arena, u8, &.{ d.schemaNow(), ".", name }) };
        if (first.len == 0 or d.at(.schema, current, first) != null) return .{ current, name };
        const rest = name[first.len + 1 ..];
        const inner = schemaOf(rest);
        const store: ?*Store = if (same(first, table.databaseName(null))) null else for (if (d.database) |db| db.stores.items else &.{}) |s| {
            if (same(s.name, first)) break s;
        } else return null;
        return if (inner.len > 0 and d.at(.schema, store, inner) == null) null else .{ store, rest };
    }

    /// A place where a name can be.
    const Place = struct {
        in: union(enum) { store: ?*const Store, database: []const u8, temporary },
        schema: []const u8 = "",
        name: []const u8,

        fn has(p: Place, store: ?*const Store, temporary: bool, name: []const u8) bool {
            switch (p.in) {
                .store => |s| if (s != store) return false,
                .database => |n| if (same(n, "temp")) {
                    if (!temporary) return false;
                } else if (!same(n, table.databaseName(store))) return false,
                .temporary => if (!temporary) return false,
            }
            if (p.schema.len == 0) return same(name, p.name);
            return name.len == p.schema.len + 1 + p.name.len and name[p.schema.len] == '.' and same(name[0..p.schema.len], p.schema) and same(name[p.schema.len + 1 ..], p.name);
        }
    };

    const Places = struct {
        d: *const Definitions,
        name: []const u8,
        step: usize = 0,

        fn next(p: *Places) ?Place {
            while (p.step < 6) {
                defer p.step += 1;
                const only = p.d.home != null and p.d.home.?.only;
                switch (p.step) {
                    0 => if (p.d.home) |h| if (h.schema.len > 0) return .{ .in = .{ .store = h.store }, .schema = h.schema, .name = p.name },
                    1 => if (p.d.home) |h| return .{ .in = .{ .store = h.store }, .name = p.name },
                    2 => if (!only and p.d.schemaNow().len > 0) return .{ .in = .{ .store = p.d.database.?.current }, .schema = p.d.schemaNow(), .name = p.name },
                    3 => if (!only) return .{ .in = .{ .store = if (p.d.database) |db| db.current else null }, .name = p.name },
                    4 => if (!only) return .{ .in = .temporary, .name = p.name },
                    else => {
                        const first = schemaOf(p.name);
                        if (first.len == 0 or (only and !same(first, table.databaseName(p.d.home.?.store)))) return null;
                        const rest = p.name[first.len + 1 ..];
                        return .{ .in = .{ .database = first }, .name = if (same(schemaOf(rest), "main")) rest["main.".len..] else rest };
                    },
                }
            }
            return null;
        }
    };

    fn placesOf(d: *const Definitions, name: []const u8) Places {
        // The name of a sequence in a text can have the schema main.
        const main = same(schemaOf(name), "main");
        return .{ .d = d, .name = if (main) name["main.".len..] else name, .step = @intFromBool(main) };
    }

    /// Takes the place of one with the same kind, database and name.
    pub fn put(d: *Definitions, gpa: Allocator, given: Definition) Allocator.Error!void {
        try d.list.ensureUnusedCapacity(gpa, 1);
        const own = try given.copy(gpa);
        if (d.at(given.kind, given.store, given.name)) |old| {
            old.deinit(gpa);
            old.* = own;
        } else d.list.appendAssumeCapacity(own);
    }

    pub fn removeAt(d: *Definitions, gpa: Allocator, i: usize) void {
        d.list.orderedRemove(i).deinit(gpa);
    }

    pub fn remove(d: *Definitions, gpa: Allocator, kind: Kind, store: ?*const Store, name: []const u8) void {
        for (d.list.items, 0..) |x, i| if (x.kind == kind and x.store == store and same(x.name, name)) return d.removeAt(gpa, i);
    }

    /// Forgets all that belongs to a database file.
    pub fn removeStore(d: *Definitions, gpa: Allocator, store: *const Store) void {
        var i: usize = 0;
        while (i < d.list.items.len) if (d.list.items[i].store == store) d.removeAt(gpa, i) else {
            i += 1;
        };
    }

    pub fn copy(d: *const Definitions, gpa: Allocator) Allocator.Error!Definitions {
        var result: Definitions = .{ .database = d.database, .home = d.home };
        errdefer result.deinit(gpa);
        try result.list.ensureTotalCapacity(gpa, d.list.items.len);
        for (d.list.items) |x| result.list.appendAssumeCapacity(try x.copy(gpa));
        return result;
    }

    /// A sequence never gives a value again that it gave before, also if what used the value was
    /// undone. `before` has the sequences as they were until now.
    pub fn moveOn(d: *Definitions, before: *const Definitions) void {
        for (d.list.items) |*x| if (x.kind == .sequence) {
            const old = before.at(.sequence, x.store, x.name) orelse continue;
            if (old.fresh) continue; // another one with the same name
            x.next = old.next;
            x.last = old.last;
        };
    }
};
