//! What a database knows besides its tables: views, macros, sequences and so on. They are kept as
//! the SQL that they were written in, and the parser puts them into the queries that use them.
const std = @import("std");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;

pub const Kind = enum { view, macro, table_macro, sequence, schema, prepared, variable, type };

pub const Definition = struct {
    kind: Kind,
    name: []const u8,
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

    fn copy(d: Definition, gpa: Allocator) Allocator.Error!Definition {
        var result = d;
        result.name = try gpa.dupe(u8, d.name);
        errdefer gpa.free(result.name);
        result.text = try gpa.dupe(u8, d.text);
        errdefer gpa.free(result.text);
        result.names = try copyList(gpa, d.names);
        errdefer freeList(gpa, result.names);
        result.defaults = try copyList(gpa, d.defaults);
        return result;
    }

    fn deinit(d: Definition, gpa: Allocator) void {
        gpa.free(d.name);
        gpa.free(d.text);
        freeList(gpa, d.names);
        freeList(gpa, d.defaults);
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

pub const Definitions = struct {
    list: std.ArrayList(Definition) = .empty,

    pub fn deinit(d: *Definitions, gpa: Allocator) void {
        for (d.list.items) |x| x.deinit(gpa);
        d.list.deinit(gpa);
        d.* = .{};
    }

    pub fn find(d: *const Definitions, kind: Kind, name: []const u8) ?*Definition {
        for (d.list.items) |*x| if (x.kind == kind and std.ascii.eqlIgnoreCase(x.name, name)) return x;
        return null;
    }

    /// Takes the place of one with the same kind and name.
    pub fn put(d: *Definitions, gpa: Allocator, given: Definition) Allocator.Error!void {
        try d.list.ensureUnusedCapacity(gpa, 1);
        const own = try given.copy(gpa);
        if (d.find(given.kind, given.name)) |old| {
            old.deinit(gpa);
            old.* = own;
        } else d.list.appendAssumeCapacity(own);
    }

    pub fn remove(d: *Definitions, gpa: Allocator, kind: Kind, name: []const u8) bool {
        for (d.list.items, 0..) |x, i| if (x.kind == kind and std.ascii.eqlIgnoreCase(x.name, name)) {
            _ = d.list.orderedRemove(i);
            x.deinit(gpa);
            return true;
        };
        return false;
    }

    pub fn copy(d: *const Definitions, gpa: Allocator) Allocator.Error!Definitions {
        var result: Definitions = .{};
        errdefer result.deinit(gpa);
        for (d.list.items) |x| try result.put(gpa, x);
        return result;
    }
};
