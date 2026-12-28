//! Lists, structs and maps of Parquet files, which stores each of their parts as a column of its
//! own.
//!
//! Next to the values, such a column has two small numbers for each entry. The definition level says
//! how much of the way down to the value is there, and the repetition level says which of the lists
//! on this way goes on. A row starts where the repetition level is 0.
//!
//! What is in a file is not trusted: columns that do not fit together give an error.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const boxed = @import("boxed.zig");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;

const Error = error{Damaged} || Allocator.Error;

/// A part of a column, down to the leaves, which have the values.
pub const Node = struct {
    type: table.Type,
    kind: enum { leaf, record, list },
    /// From this definition level on, it is not NULL.
    there: u8,
    /// Of a list: from this definition level on it has an element, and at this repetition level it
    /// goes on.
    filled: u8 = 0,
    repeats: u8 = 0,
    /// The first of its leaves, and the one behind the last.
    first: u32,
    end: u32,
    children: []const Node = &.{},

    fn depth(n: *const Node) usize {
        var most: usize = 0;
        for (n.children) |*c| most = @max(most, c.depth());
        return most + 1;
    }
};

/// The entries of a leaf. NULL stands for all that has no value.
pub const Leaf = struct {
    column: *const table.Column,
    count: usize,
    /// The highest definition level, which those with a value have.
    most: u8,
    repeated: bool,
    /// Only there if `most` is above 1, or if it is repeated.
    definitions: []const u8 = &.{},
    repetitions: []const u8 = &.{},

    fn definition(l: *const Leaf, i: usize) u8 {
        if (l.definitions.len > 0) return l.definitions[i];
        return if (l.most == 0 or (l.column.valid != null and !table.getBit(l.column.valid.?, i))) 0 else 1;
    }
};

const block_rows = 2048;

/// Finds where the blocks of rows start in one leaf.
const Search = struct {
    leaf: *const Leaf,
    rows: usize,
    starts: []usize,
    damaged: bool = false,

    fn work(s: *Search) void {
        if (!s.leaf.repeated) {
            for (s.starts, 0..) |*start, i| start.* = @min(i * block_rows, s.rows);
            s.damaged = s.leaf.count != s.rows;
            return;
        }
        var row: usize = 0;
        for (s.leaf.repetitions, 0..) |r, i| {
            if (r != 0) continue;
            if (row % block_rows == 0 and row < s.rows) s.starts[row / block_rows] = i;
            row += 1;
        }
        s.starts[s.starts.len - 1] = s.leaf.count;
        s.damaged = row != s.rows or (s.leaf.count > 0 and s.leaf.repetitions[0] != 0);
    }
};

const Block = struct {
    gpa: Allocator,
    node: *const Node,
    leaves: []const Leaf,
    /// The next entry of each leaf, and where the rows of the block end.
    at: []usize,
    ends: []usize,
    /// One for each level of the tree.
    buffers: []std.ArrayList(u8),
    first_row: usize,
    /// The bytes of the rows. Before all are there, `texts` has only their lengths.
    bytes: std.ArrayList(u8) = .empty,
    texts: [][]const u8,
    nulls: std.ArrayList(u32) = .empty,
    err: ?Error = null,

    fn deinit(b: *Block) void {
        for (b.buffers) |*x| x.deinit(b.gpa);
        b.bytes.deinit(b.gpa);
        b.nulls.deinit(b.gpa);
    }

    fn work(b: *Block) void {
        b.make() catch |e| {
            b.err = e;
        };
    }

    fn make(b: *Block) Error!void {
        for (b.texts, b.first_row..) |*text, row| {
            const before = b.bytes.items.len;
            if (!try b.fill(b.node, 0, &b.bytes)) try b.nulls.append(b.gpa, @intCast(row));
            text.* = "";
            text.len = b.bytes.items.len - before;
            // All leaves have to be at the end of the row.
            for (b.leaves, b.at, b.ends) |*l, at, end| if (l.repeated and at < end and l.repetitions[at] != 0) return error.Damaged;
        }
        for (b.at, b.ends) |at, end| if (at != end) return error.Damaged;
        const own = try b.bytes.toOwnedSlice(b.gpa);
        b.bytes = .fromOwnedSlice(own);
        var at: usize = 0;
        for (b.texts) |*text| {
            text.* = own[at..][0..text.len];
            at += text.len;
        }
    }

    /// Takes the next value from the leaves. Its bytes are only good until the next one of the same
    /// level.
    fn cell(b: *Block, node: *const Node, level: usize) Error!boxed.Cell {
        const own = &b.leaves[node.first];
        if (node.kind == .leaf) {
            const i = b.at[node.first];
            if (i >= b.ends[node.first]) return error.Damaged;
            b.at[node.first] += 1;
            if (own.definition(i) < node.there) return .null;
            const v = switch (own.column.values) {
                inline else => |items| @as(i64, items[i]),
            };
            return if (node.type.kind == .varchar) .{ .bytes = own.column.allTexts()[@intCast(v)] } else .{ .int = v };
        }
        const out = &b.buffers[level];
        out.clearRetainingCapacity();
        return if (try b.fill(node, level, out)) .{ .bytes = out.items } else .null;
    }

    /// Adds the bytes of a value that has parts. False if it is NULL.
    fn fill(b: *Block, node: *const Node, level: usize, out: *std.ArrayList(u8)) Error!bool {
        const own = &b.leaves[node.first];
        const i = b.at[node.first];
        if (i >= b.ends[node.first]) return error.Damaged;
        const definition = own.definition(i);
        if (definition < node.there) {
            try b.skip(node);
            return false;
        }
        if (node.kind == .record) {
            for (node.children) |*c| try boxed.append(b.gpa, out, c.type, try b.cell(c, level + 1));
            return true;
        }
        const child = &node.children[0];
        if (definition < node.filled) try b.skip(node) else while (true) {
            try boxed.append(b.gpa, out, child.type, try b.cell(child, level + 1));
            const next = b.at[node.first];
            if (next >= b.ends[node.first] or own.repetitions[next] != node.repeats) break;
        }
        try boxed.finish(b.gpa, out);
        return true;
    }

    /// What is not there has one entry in every leaf.
    fn skip(b: *Block, node: *const Node) Error!void {
        for (b.at[node.first..node.end], b.ends[node.first..node.end]) |*at, end| {
            if (at.* >= end) return error.Damaged;
            at.* += 1;
        }
    }
};

/// Puts the leaves of a column together. `c` changes only if all goes well.
pub fn assemble(gpa: Allocator, pool: *Pool, node: *const Node, leaves: []const Leaf, rows: usize, c: *table.Column) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count = std.math.divCeil(usize, rows, block_rows) catch unreachable;
    const searches = try arena.alloc(Search, leaves.len);
    for (searches, leaves) |*s, *l| s.* = .{ .leaf = l, .rows = rows, .starts = try arena.alloc(usize, count + 1) };
    pool.parallel(Search, searches, Search.work);
    for (searches) |s| if (s.damaged) return error.Damaged;

    const texts = try gpa.alloc([]const u8, rows);
    errdefer gpa.free(texts);
    const levels = node.depth();
    const blocks = try arena.alloc(Block, count);
    for (blocks, 0..) |*b, i| {
        const first = i * block_rows;
        b.* = .{ .gpa = gpa, .node = node, .leaves = leaves, .at = try arena.alloc(usize, leaves.len), .ends = try arena.alloc(usize, leaves.len), .buffers = try arena.alloc(std.ArrayList(u8), levels), .first_row = first, .texts = texts[first..@min(rows, first + block_rows)] };
        for (b.at, b.ends, searches) |*at, *end, s| {
            at.* = s.starts[i];
            end.* = s.starts[i + 1];
        }
        @memset(b.buffers, .empty);
    }
    defer for (blocks) |*b| b.deinit();
    pool.parallel(Block, blocks, Block.work);
    for (blocks) |b| if (b.err) |e| return e;

    const values: table.Values = try .alloc(gpa, rows, 0, @intCast(rows -| 1));
    errdefer values.free(gpa);
    switch (values) {
        inline else => |items| for (items, 0..) |*to, i| {
            to.* = @intCast(i);
        },
    }
    var valid: ?[]u64 = null;
    errdefer if (valid) |v| gpa.free(v);
    for (blocks) |b| for (b.nulls.items) |row| {
        if (valid == null) {
            valid = try gpa.alloc(u64, table.bitWords(rows));
            @memset(valid.?, std.math.maxInt(u64));
        }
        table.clearBit(valid.?, row);
    };
    var heap: table.Heap = .{};
    try heap.pieces.ensureTotalCapacity(gpa, count);
    for (blocks) |*b| {
        if (b.bytes.items.len > 0) heap.pieces.appendAssumeCapacity(b.bytes.items);
        b.bytes = .empty;
    }
    c.texts = texts;
    c.heap = heap;
    c.values = values;
    c.valid = valid;
    c.min = 0;
    c.max = @intCast(rows -| 1);
}
