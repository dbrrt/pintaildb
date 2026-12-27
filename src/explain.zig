//! What a query does, without running it. The order of the joins, and how they work, is decided
//! from the real sizes while it runs, so only EXPLAIN ANALYZE can tell them.
const std = @import("std");
const sql = @import("sql.zig");
const Allocator = std.mem.Allocator;

pub const Lines = struct {
    arena: Allocator,
    list: std.ArrayList([]const []const u8) = .empty,
    depth: usize = 0,

    fn add(l: *Lines, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const text = try std.fmt.allocPrint(l.arena, fmt, args);
        const line = try l.arena.alloc(u8, 2 * l.depth + text.len);
        @memset(line[0 .. 2 * l.depth], ' ');
        @memcpy(line[2 * l.depth ..], text);
        try l.list.append(l.arena, try l.arena.dupe([]const u8, &.{line}));
    }

    fn below(l: *Lines, q: *const sql.Select) Allocator.Error!void {
        l.depth += 1;
        defer l.depth -= 1;
        try l.query(q);
    }

    fn several(l: *Lines, comptime what: []const u8, n: usize, comptime thing: []const u8) Allocator.Error!void {
        if (n > 0) try l.add(what ++ ": {d} " ++ thing ++ "{s}", .{ n, if (n == 1) "" else "s" });
    }

    pub fn query(l: *Lines, q: *const sql.Select) Allocator.Error!void {
        for (q.with) |w| {
            try l.add("{s} {s}", .{ if (w.recursive) "repeat" else "with", w.name });
            try l.below(w.select);
        }
        for (q.from) |item| try l.from(item);
        if (q.from.len > 1) try l.add("join {d} tables", .{q.from.len});
        if (q.where) |w| try l.several("filter", conjuncts(w), "condition");
        var aggregates = q.having != null;
        var windows = q.qualify != null;
        for (q.items) |*item| {
            aggregates = aggregates or item.has(@import("plan.zig").hasAggregate);
            windows = windows or item.has(@import("plan.zig").hasWindow);
        }
        if (q.group_all) try l.add("group by all other columns", .{}) else if (q.group_by.len > 0) try l.several("group", q.group_by.len, "key") else if (aggregates) try l.add("aggregate all rows", .{});
        if (q.having) |h| try l.several("filter groups", conjuncts(h), "condition");
        if (windows) try l.add("window functions", .{});
        if (q.qualify) |x| try l.several("filter windows", conjuncts(x), "condition");
        if (q.distinct or q.distinct_on.len > 0) try l.add("distinct", .{});
        try l.several("sort", q.order_by.len, "key");
        if (q.limit) |n| try l.add("limit {d}", .{n});
        if (q.percent) |n| try l.add("limit {d} %", .{n});
        if (q.offset > 0) try l.add("skip {d}", .{q.offset});
    }

    fn from(l: *Lines, item: *const sql.From) Allocator.Error!void {
        switch (item.*) {
            .table => |x| try l.add("read {s}", .{x.name}),
            .file => |x| for (x.paths) |path| try l.add("read {s}", .{path}),
            .query => |x| {
                try l.add("subquery {s}", .{x.alias});
                try l.below(x.select);
            },
            .values => |x| try l.several("values", x.rows.len, "row"),
            .series => |x| try l.add("{s}", .{x.name}),
            .system => |x| try l.add("{s}", .{@tagName(x.what)}),
            .set => |x| {
                try l.add("{s}{s}", .{ @tagName(x.op), if (x.all) " all" else "" });
                try l.below(x.left);
                try l.below(x.right);
            },
            .summary => |x| {
                try l.add("{s}", .{@tagName(x.what)});
                try l.below(x.select);
            },
            .pivot => |x| {
                try l.add("pivot", .{});
                try l.below(x.select);
            },
            .join => |x| {
                try l.from(x.left);
                try l.from(x.right);
                try l.add("{s} join", .{@tagName(x.kind)});
            },
        }
    }

    fn conjuncts(e: *const sql.Expr) usize {
        return if (e.* == .binary and e.binary.op == .@"and") conjuncts(e.binary.left) + conjuncts(e.binary.right) else 1;
    }
};
