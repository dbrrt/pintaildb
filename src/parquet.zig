//! Parquet files into columns.
//!
//! Opening a file reads only its footer. A column is decoded when a query needs it: threads first
//! read its chunks and find their pages, and then decode the pages, each into the narrowest
//! integers that hold it. At the end the pages are put behind each other. `nested.zig` puts the
//! parts of lists, structs and maps together.
//!
//! What is in a file is not trusted: sizes and positions are checked before they are used.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const Source = @import("csv.zig").Source;
const Diagnostic = @import("sql.zig").Diagnostic;
const codec = @import("codec.zig");
const boxed = @import("boxed.zig");
const listing = @import("list.zig");
const nested = @import("nested.zig");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Column = table.Column;
const Values = table.Values;

pub const Error = error{Sql} || Allocator.Error;
/// `Unsupported` comes with a text that says what.
const Failure = error{ Damaged, Unsupported, ReadFailed, WrongRange } || Allocator.Error;

/// Where a column that was not read yet comes from.
pub const Lazy = struct {
    file: *File,
    /// Which column of the file.
    leaf: u32,
    /// If a table is made of several files, all of them, and which column of each it is.
    files: []const *File = &.{},
    leaves: []const ?u32 = &.{},
};

/// How values are stored, by the numbers of the format.
const Physical = enum(u8) { boolean, int32, int64, int96, float, double, bytes, fixed };

/// How the bytes of a value become those of `boxed.zig`.
const Boxing = enum { none, uuid, interval, wide, unsigned };

const Leaf = struct {
    /// Its name, behind those of all that it is in.
    path: []const u8 = "",
    type: table.Type = .{ .kind = .varchar },
    physical: Physical = .int32,
    /// Bytes of a `fixed` value.
    width: usize = 0,
    boxing: Boxing = .none,
    /// The highest definition level: how many parts on the way to a value can be missing.
    definitions: u8 = 0,
    /// The highest repetition level: how many lists it is in.
    repetitions: u8 = 0,
    unsigned: bool = false,
    /// Timestamps are multiplied by this, or divided if it is negative.
    unit: i64 = 1,
    /// Why this column cannot be read.
    problem: ?[]const u8 = null,

    /// Whether one bit for each row does not say all.
    fn isDeep(l: *const Leaf) bool {
        return l.definitions > 1 or l.repetitions > 0;
    }

    /// The least bytes that a value has.
    fn size(l: *const Leaf) usize {
        return switch (l.physical) {
            .boolean => 0,
            .int32, .float, .bytes => 4,
            .int64, .double => 8,
            .int96 => 12,
            .fixed => l.width,
        };
    }
};

/// A column as a table has it: a leaf, or a tree of them.
const Top = struct {
    name: []const u8,
    node: nested.Node,
    problem: ?[]const u8,

    fn isFlat(t: *const Top) bool {
        return t.node.kind == .leaf;
    }
};

/// The levels of all entries of a leaf.
const Levels = struct {
    definitions: []u8 = &.{},
    repetitions: []u8 = &.{},

    fn free(l: *Levels, gpa: Allocator) void {
        gpa.free(l.definitions);
        gpa.free(l.repetitions);
        l.* = .{};
    }
};

const Chunk = struct {
    codec: i64 = 0,
    values: u64 = 0,
    size: u64 = 0,
    data: u64 = 0,
    dictionary: u64 = 0,
    /// The smallest and the largest value, as they are stored.
    min: []const u8 = "",
    max: []const u8 = "",
    elsewhere: bool = false,
    plain_size: u64 = 0,
    nulls: ?u64 = null,
};
const Group = struct { rows: usize = 0, chunks: []Chunk = &.{} };

/// An open file. It has to stay at its place.
pub const File = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    source: Source,
    path: []const u8,
    leaves: []const Leaf = &.{},
    /// The columns that a table of this file has.
    columns: []const Top = &.{},
    groups: []Group = &.{},
    rows: usize = 0,
    /// The tree of columns as the file has it.
    elements: []const Element = &.{},

    /// Closes the file of the source, also if this fails.
    pub fn open(gpa: Allocator, source: Source, path: []const u8, diag: *Diagnostic) Error!*File {
        const f = gpa.create(File) catch |e| {
            if (source == .file) source.file.file.close(source.file.io);
            return e;
        };
        f.* = .{ .gpa = gpa, .arena = .init(gpa), .source = source, .path = path };
        errdefer f.close();
        f.path = try f.arena.allocator().dupe(u8, path);
        var problem: []const u8 = "";
        f.readFooter(&problem) catch |e| return f.explain(e, "the footer", problem, diag);
        return f;
    }

    pub fn close(f: *File) void {
        switch (f.source) {
            .file => |x| x.file.close(x.io),
            .text => {},
        }
        f.arena.deinit();
        f.gpa.destroy(f);
    }

    fn explain(f: *const File, e: Failure, what: []const u8, problem: []const u8, diag: *Diagnostic) Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => diag.fail("{s} could not be read to its end", .{f.path}),
            error.Damaged, error.WrongRange => diag.fail("{s} is not a Parquet file, or is damaged: {s} cannot be read", .{ f.path, what }),
            error.Unsupported => diag.fail("{s} of {s} cannot be read: {s} not supported yet", .{ what, f.path, problem }),
        };
    }

    /// Which column has this name.
    pub fn find(f: *const File, name: []const u8) ?u32 {
        for (f.columns, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c.name, name)) return @intCast(i);
        return null;
    }

    /// A table whose columns are read once they are needed.
    pub fn makeTable(f: *File, gpa: Allocator) Allocator.Error!table.Table {
        const columns = try gpa.alloc(Column, f.columns.len);
        errdefer gpa.free(columns);
        var done: usize = 0;
        errdefer for (columns[0..done]) |c| gpa.free(c.name);
        for (columns, f.columns, 0..) |*c, top, i| {
            c.* = .{ .name = try gpa.dupe(u8, top.name), .type = top.node.type, .parquet = .{ .file = f, .leaf = @intCast(i) } };
            done += 1;
        }
        return .{ .name = "", .columns = columns, .rows = f.rows };
    }

    fn readFooter(f: *File, problem: *[]const u8) Failure!void {
        const arena = f.arena.allocator();
        const size = f.source.size();
        if (size < 12) return error.Damaged;
        var end: [8]u8 = undefined;
        try f.source.read(size - 8, &end);
        if (std.mem.eql(u8, end[4..], "PARE")) {
            problem.* = "encryption is";
            return error.Unsupported;
        }
        if (!std.mem.eql(u8, end[4..], "PAR1")) return error.Damaged;
        const length = std.mem.readInt(u32, end[0..4], .little);
        if (length > size - 12) return error.Damaged;
        const footer = try arena.alloc(u8, length);
        try f.source.read(size - 8 - length, footer);

        var t: Thrift = .{ .data = footer };
        var elements: std.ArrayList(Element) = .empty;
        var groups: std.ArrayList(Group) = .empty;
        var rows: i64 = -1;
        var last: i16 = 0;
        while (try t.field(&last)) |x| switch (x.id) {
            2 => for (0..try t.list(x, .structure)) |_| try elements.append(arena, try readElement(&t)),
            3 => rows = try t.integer(x),
            4 => for (0..try t.list(x, .structure)) |_| try groups.append(arena, try readGroup(&t, arena)),
            8 => {
                problem.* = "encryption is";
                return error.Unsupported;
            },
            else => try t.skip(x.type, 0),
        };
        f.groups = groups.items;
        f.elements = elements.items;
        try f.makeColumns(problem);
        var count: usize = 0;
        for (f.groups) |g| {
            if (g.chunks.len != f.leaves.len) return error.Damaged;
            count = std.math.add(usize, count, g.rows) catch return error.Damaged;
        }
        // As DuckDB, this goes by the groups, which their pages have to agree with.
        if (rows < 0) return error.Damaged;
        if (count >= std.math.maxInt(u32)) {
            problem.* = "more than 4 billion rows are";
            return error.Unsupported;
        }
        f.rows = count;
    }

    /// Walks the tree of columns, which is stored as a list.
    fn makeColumns(f: *File, problem: *[]const u8) Failure!void {
        const arena = f.arena.allocator();
        if (f.elements.len == 0) return error.Damaged;
        var columns: std.ArrayList(Top) = .empty;
        var tree: Tree = .{ .file = f, .arena = arena, .problem = problem };
        for (0..f.elements[0].children) |_| {
            if (tree.at >= f.elements.len) return error.Damaged;
            const name = f.elements[tree.at].name;
            tree.missing = null;
            const node = try tree.node(0, 0, "", 0);
            try columns.append(arena, .{ .name = try f.freeName(name, columns.items), .node = node, .problem = tree.missing });
        }
        if (tree.at != f.elements.len or columns.items.len == 0) return error.Damaged;
        f.leaves = tree.leaves.items;
        f.columns = columns.items;
    }

    /// Names differ in more than case, as in DuckDB.
    fn freeName(f: *File, name: []const u8, before: []const Top) Allocator.Error![]const u8 {
        var result = name;
        var again: usize = 0;
        while (for (before) |b| {
            if (std.ascii.eqlIgnoreCase(b.name, result)) break true;
        } else false) {
            again += 1;
            result = try std.fmt.allocPrint(f.arena.allocator(), "{s}_{d}", .{ name, again });
        }
        return result;
    }

    /// Whether `loadMany` reads it. All others are for `load`, which also says what is wrong.
    pub fn canRead(f: *const File, index: u32) bool {
        return f.columns[index].isFlat() and f.columns[index].problem == null;
    }

    pub fn typeOf(f: *const File, index: u32) table.Type {
        return f.columns[index].node.type;
    }

    /// Leaves out groups whose rows are all outside of what a query wants from a column. Has to
    /// come before anything is read. `min` and `max` have the type of the column.
    pub fn keep(f: *File, index: u32, min: ?i64, max: ?i64) void {
        if (!f.canRead(index)) return;
        const at = f.columns[index].node.first;
        const leaf = &f.leaves[at];
        var kept: usize = 0;
        var rows: usize = 0;
        for (f.groups) |g| {
            if (rangeOfChunk(leaf, &g.chunks[at])) |r| {
                if (r[0] <= r[1] and ((min != null and r[1] < min.?) or (max != null and r[0] > max.?))) continue;
            }
            f.groups[kept] = g;
            kept += 1;
            rows += g.rows;
        }
        f.groups = f.groups[0..kept];
        f.rows = rows;
    }

    /// What parquet_schema shows: for each part of the tree its name, type, width, repetition,
    /// number of children, converted type, scale and precision. Null for what is not there.
    pub fn schemaRows(f: *const File, arena: Allocator) Allocator.Error![]const []const ?[]const u8 {
        const rows = try arena.alloc([]const ?[]const u8, f.elements.len);
        const number = struct {
            fn print(a: Allocator, v: i64, there: bool) Allocator.Error!?[]const u8 {
                return if (there) try std.fmt.allocPrint(a, "{d}", .{v}) else null;
            }
        }.print;
        const converted = [_][]const u8{ "UTF8", "MAP", "MAP_KEY_VALUE", "LIST", "ENUM", "DECIMAL", "DATE", "TIME_MILLIS", "TIME_MICROS", "TIMESTAMP_MILLIS", "TIMESTAMP_MICROS", "UINT_8", "UINT_16", "UINT_32", "UINT_64", "INT_8", "INT_16", "INT_32", "INT_64", "JSON", "BSON", "INTERVAL" };
        for (rows, f.elements) |*row, e| {
            const decimal = e.converted == 5 or e.logical == 5;
            row.* = try arena.dupe(?[]const u8, &.{
                f.path,
                e.name,
                if (std.enums.fromInt(Physical, e.physical)) |p| nameOf(p) else null,
                try number(arena, e.width, e.width > 0),
                if (e.repetition == 1) "OPTIONAL" else if (e.repetition == 2) "REPEATED" else "REQUIRED",
                try number(arena, @intCast(e.children), e.children > 0),
                if (e.converted >= 0 and e.converted < converted.len) converted[@intCast(e.converted)] else null,
                try number(arena, e.scale, decimal),
                try number(arena, e.precision, decimal),
            });
        }
        return rows;
    }

    /// What parquet_metadata shows: a row for each column of each group.
    pub fn chunkRows(f: *const File, arena: Allocator) Allocator.Error![]const []const ?[]const u8 {
        var rows: std.ArrayList([]const ?[]const u8) = .empty;
        const print = std.fmt.allocPrint;
        for (f.groups, 0..) |g, i| for (g.chunks, f.leaves, 0..) |c, leaf, k| {
            const range = rangeOfChunk(&leaf, &c);
            var ends: [2]?[]const u8 = .{ null, null };
            for (&ends, 0..) |*to, side| {
                if (range) |r| {
                    var text: std.Io.Writer.Allocating = .init(arena);
                    @import("write.zig").writeInteger(&text.writer, leaf.type, r[side]) catch return error.OutOfMemory;
                    to.* = text.written();
                } else if (leaf.physical == .bytes and leaf.type.kind == .varchar and (c.min.len > 0 or c.max.len > 0)) {
                    const bytes = if (side == 0) c.min else c.max;
                    to.* = if (std.unicode.utf8ValidateSlice(bytes)) bytes else null;
                } else if (leaf.boxing != .none and leaf.problem == null and c.max.len > 0) {
                    var out: [boxing_size]u8 = undefined;
                    const value = box(&leaf, if (side == 0) c.min else c.max, &out) catch continue;
                    var text: std.Io.Writer.Allocating = .init(arena);
                    boxed.print(arena, &text.writer, leaf.type, value) catch return error.OutOfMemory;
                    to.* = text.written();
                }
            }
            const codecs = [_][]const u8{ "UNCOMPRESSED", "SNAPPY", "GZIP", "LZO", "BROTLI", "LZ4", "ZSTD", "LZ4_RAW" };
            try rows.append(arena, try arena.dupe(?[]const u8, &.{
                f.path,
                try print(arena, "{d}", .{i}),
                try print(arena, "{d}", .{g.rows}),
                try print(arena, "{d}", .{g.chunks.len}),
                try print(arena, "{d}", .{k}),
                try print(arena, "{d}", .{c.values}),
                leaf.path,
                nameOf(leaf.physical),
                ends[0],
                ends[1],
                if (c.nulls) |n| try print(arena, "{d}", .{n}) else null,
                if (c.codec >= 0 and c.codec < codecs.len) codecs[@intCast(c.codec)] else null,
                try print(arena, "{d}", .{c.size}),
                try print(arena, "{d}", .{c.plain_size}),
            }));
        };
        return rows.items;
    }

    fn nameOf(p: Physical) []const u8 {
        return switch (p) {
            .boolean => "BOOLEAN",
            .int32 => "INT32",
            .int64 => "INT64",
            .int96 => "INT96",
            .float => "FLOAT",
            .double => "DOUBLE",
            .bytes => "BYTE_ARRAY",
            .fixed => "FIXED_LEN_BYTE_ARRAY",
        };
    }

    /// The smallest and the largest integer of a chunk, if the footer has them.
    fn rangeOfChunk(leaf: *const Leaf, c: *const Chunk) ?[2]i64 {
        if (leaf.unsigned or leaf.unit != 1 or leaf.type.kind == .double or leaf.type.kind == .varchar or leaf.problem != null) return null;
        var ends: [2]i64 = undefined;
        for (&ends, [_][]const u8{ c.min, c.max }) |*to, bytes| to.* = switch (leaf.physical) {
            .int32 => if (bytes.len == 4) std.mem.readInt(i32, bytes[0..4], .little) else return null,
            .int64 => if (bytes.len == 8) std.mem.readInt(i64, bytes[0..8], .little) else return null,
            else => return null,
        };
        return ends;
    }

    /// Reads all values of a column.
    pub fn load(f: *File, c: *Column, index: u32, pool: *Pool, diag: *Diagnostic) Error!void {
        const top = &f.columns[index];
        const what = try std.fmt.allocPrint(f.arena.allocator(), "the column {s}", .{top.name});
        if (top.problem) |p| return f.explain(error.Unsupported, what, p, diag);
        if (top.isFlat()) try f.loadLeaf(c, top.node.first, null, what, pool, diag) else try f.loadNested(c, &top.node, what, pool, diag);
        c.parquet = null;
    }

    fn loadLeaf(f: *File, c: *Column, index: u32, levels: ?*Levels, what: []const u8, pool: *Pool, diag: *Diagnostic) Error!void {
        // If the range in the footer is wrong, the values are read again without it.
        for ([_]?[2]i64{ f.rangeOfLeaf(index), null }) |range| {
            var l: Load = .init(f, index, range, levels);
            defer l.deinit();
            l.run(c, index, pool) catch |e| if (e == error.WrongRange) continue else return f.explain(e, what, l.problem, diag);
            break;
        } else unreachable;
    }

    /// Reads the leaves of a list, a struct or a map as columns, and puts them together.
    fn loadNested(f: *File, c: *Column, node: *const nested.Node, what: []const u8, pool: *Pool, diag: *Diagnostic) Error!void {
        const gpa = f.gpa;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const infos = f.leaves[node.first..node.end];
        const indexes = try arena.alloc(u32, infos.len);
        const levels = try arena.alloc(Levels, infos.len);
        const pointers = try arena.alloc(*Column, infos.len);
        for (indexes, node.first..) |*index, i| {
            index.* = @intCast(i);
            if (f.entriesOf(index.*) == null) return f.explain(error.Unsupported, what, "a list with 4 billion elements is", diag);
        }
        @memset(levels, .{});
        defer for (levels) |*l| l.free(gpa);
        var parts: table.Table = .{ .name = "", .columns = try gpa.alloc(Column, infos.len), .rows = 0 };
        for (parts.columns, infos, indexes, pointers) |*part, leaf, index, *p| {
            part.* = .{ .name = "", .type = leaf.type, .parquet = .{ .file = f, .leaf = index } };
            p.* = part;
        }
        defer parts.deinit(gpa);
        try f.loadLeaves(pointers, indexes, levels, pool);
        const leaves = try arena.alloc(nested.Leaf, infos.len);
        for (leaves, parts.columns, infos, indexes, levels) |*to, *part, leaf, index, *l| {
            if (part.parquet != null) try f.loadLeaf(part, index, l, what, pool, diag);
            to.* = .{ .column = part, .count = f.entriesOf(index).?, .most = leaf.definitions, .repeated = leaf.repetitions > 0, .definitions = l.definitions, .repetitions = l.repetitions };
        }
        const own = try moved(arena, node, node.first);
        nested.assemble(gpa, pool, &own, leaves, f.rows, c) catch |e| return f.explain(e, what, "", diag);
    }

    /// The same tree, whose first leaf is 0.
    fn moved(arena: Allocator, node: *const nested.Node, by: u32) Allocator.Error!nested.Node {
        const children = try arena.alloc(nested.Node, node.children.len);
        for (children, node.children) |*to, *c| to.* = try moved(arena, c, by);
        var own = node.*;
        own.first -= by;
        own.end -= by;
        own.children = children;
        return own;
    }

    /// How many values and NULLs a leaf has, or null if a column cannot have so many.
    fn entriesOf(f: *const File, index: u32) ?usize {
        if (f.leaves[index].repetitions == 0) return f.rows;
        var count: usize = 0;
        for (f.groups) |g| count = std.math.add(usize, count, @intCast(g.chunks[index].values)) catch return null;
        return if (count < std.math.maxInt(u32)) count else null;
    }

    /// Reads several columns at once, so that no thread waits at the end of each. Leaves out those
    /// that fail, for `load` to say why.
    pub fn loadMany(f: *File, columns: []const *Column, indexes: []const u32, pool: *Pool) Allocator.Error!void {
        const leaves = try f.gpa.alloc(u32, indexes.len);
        defer f.gpa.free(leaves);
        for (leaves, indexes) |*leaf, index| leaf.* = f.columns[index].node.first;
        return f.loadLeaves(columns, leaves, null, pool);
    }

    fn loadLeaves(f: *File, columns: []const *Column, indexes: []const u32, levels: ?[]Levels, pool: *Pool) Allocator.Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(f.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const loads = try arena.alloc(Load, indexes.len);
        for (loads, indexes, 0..) |*l, index, i| l.* = .init(f, index, f.rangeOfLeaf(index), if (levels) |all| &all[i] else null);
        defer for (loads) |*l| l.deinit();
        for (loads, indexes) |*l, index| {
            l.start(index, pool) catch return error.OutOfMemory;
            l.whole = loads.len * l.parts.len >= 2 * l.workers.len;
        }
        const Reader = struct {
            loads: []Load,
            at: usize,

            fn read(r: *@This()) void {
                for (r.loads, 0..) |*l, i| {
                    const w = &l.workers[r.at];
                    // One column after the other uses the same memory.
                    if (i > 0) std.mem.swap(Memory, &w.memory, &r.loads[i - 1].workers[r.at].memory);
                    w.readParts();
                }
            }
        };
        const readers = try arena.alloc(Reader, pool.size());
        for (readers, 0..) |*r, i| r.* = .{ .loads = loads, .at = i };
        pool.parallel(Reader, readers, Reader.read);
        for (loads, columns) |*l, c| {
            l.check() catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else continue;
            l.finish(c, pool) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else continue;
            c.parquet = null;
        }
    }

    /// Between which values the footer says that all integers of a column are.
    fn rangeOfLeaf(f: *const File, index: u32) ?[2]i64 {
        // How many entries a list has is only certain after its pages are read.
        if (f.leaves[index].repetitions > 0) return null;
        var range: ?[2]i64 = null;
        for (f.groups) |g| {
            const ends = rangeOfChunk(&f.leaves[index], &g.chunks[index]) orelse return null;
            range = if (range) |r| .{ @min(r[0], ends[0]), @max(r[1], ends[1]) } else ends;
        }
        return if (range != null and range.?[0] <= range.?[1]) range else null;
    }
};

/// Makes the columns from the elements of the footer.
const Tree = struct {
    file: *const File,
    arena: Allocator,
    problem: *[]const u8,
    at: usize = 1,
    leaves: std.ArrayList(Leaf) = .empty,
    /// Why the current column cannot be read.
    missing: ?[]const u8 = null,

    const max_depth = 100;

    /// Reads one element with all that is in it, and `depth` others are around it. What they mean
    /// is as in DuckDB, which has fewer rules for old files than the format has.
    fn node(t: *Tree, definitions: u8, repetitions: u8, before: []const u8, depth: usize) Failure!nested.Node {
        if (depth == max_depth) {
            t.problem.* = "a column with more than 100 levels is";
            return error.Unsupported;
        }
        if (t.at >= t.file.elements.len) return error.Damaged;
        const e = &t.file.elements[t.at];
        t.at += 1;
        const repeated = e.repetition == 2;
        const own = definitions + @intFromBool(repeated or e.repetition == 1);
        const again = repetitions + @intFromBool(repeated);
        const path = if (depth == 0) e.name else try std.fmt.allocPrint(t.arena, "{s}, {s}", .{ before, e.name });
        const inside = if (e.children == 0) try t.leaf(e, own, again, path, depth) else try t.group(e, own, again, path, depth);
        if (!repeated) return inside;
        const element = try t.arena.create(nested.Node);
        element.* = inside;
        return .{ .type = try listing.listOf(t.arena, inside.type), .kind = .list, .there = definitions, .filled = own, .repeats = again, .first = inside.first, .end = inside.end, .children = element[0..1] };
    }

    fn leaf(t: *Tree, e: *const Element, definitions: u8, repetitions: u8, path: []const u8, depth: usize) Failure!nested.Node {
        const index: u32 = @intCast(t.leaves.items.len);
        var l = e.leaf();
        l.path = path;
        l.definitions = definitions;
        l.repetitions = repetitions;
        if (l.unsigned and l.physical == .int64 and t.isLarge(index)) {
            l.type = .huge;
            l.boxing = .unsigned;
        }
        // A list of nothing but NULL.
        if (depth > 0 and e.logical == 11) l.type = .unknown;
        t.missing = t.missing orelse l.problem;
        try t.leaves.append(t.arena, l);
        return .{ .type = l.type, .kind = .leaf, .there = definitions, .first = index, .end = index + 1 };
    }

    fn group(t: *Tree, e: *const Element, definitions: u8, repetitions: u8, path: []const u8, depth: usize) Failure!nested.Node {
        const elements = t.file.elements;
        if (e.children > elements.len - t.at) return error.Damaged;
        const children = try t.arena.alloc(nested.Node, e.children);
        const names = try t.arena.alloc([]const u8, e.children);
        const from = t.at;
        for (children, names) |*c, *name| {
            if (t.at >= elements.len) return error.Damaged;
            name.* = elements[t.at].name;
            c.* = try t.node(definitions, repetitions, path, depth + 1);
        }
        const repeated = e.repetition == 2;
        const around_list = e.children == 1 and elements[from].repetition == 2;
        const is_list = e.logical == 3 or (e.logical == 0 and e.converted == 3);
        const is_map = e.logical == 2 or (e.logical == 0 and (e.converted == 1 or e.converted == 2));
        if (is_map and !(repeated and e.children == 2)) {
            var map = children[0];
            if (!around_list or map.children[0].kind != .record or map.children[0].children.len != 2) {
                t.missing = t.missing orelse "a map of this kind is";
                return map;
            }
            const pair = try t.arena.create(nested.Node);
            pair.* = map.children[0];
            map.type = try listing.mapOf(t.arena, pair.children[0].type, pair.children[1].type);
            pair.type = map.type.parts.?.types[0];
            map.children = pair[0..1];
            return map;
        }
        // What is only there for the list is no struct.
        if (e.children == 1 and (repeated or (is_list and around_list))) return children[0];
        const types = try t.arena.alloc(table.Type, children.len);
        for (types, children) |*to, c| to.* = c.type;
        return .{ .type = try listing.recordOf(t.arena, names, types), .kind = .record, .there = definitions, .first = children[0].first, .end = children[children.len - 1].end, .children = children };
    }

    /// Whether the footer says that a column has integers that need all 64 bits.
    fn isLarge(t: *const Tree, index: u32) bool {
        for (t.file.groups) |g| {
            if (index < g.chunks.len and g.chunks[index].max.len == 8 and g.chunks[index].max[7] >= 128) return true;
        }
        return false;
    }
};

const Element = struct {
    name: []const u8 = "",
    physical: i64 = -1,
    width: i64 = 0,
    repetition: i64 = 0,
    children: usize = 0,
    converted: i64 = -1,
    scale: i64 = 0,
    precision: i64 = 0,
    logical: i16 = 0,
    /// Of a logical type: digits, bits, or the unit of a time.
    logical_scale: i64 = 0,
    logical_size: i64 = 0,
    signed: bool = true,
    /// Of a time: whether it counts in UTC.
    adjusted: bool = false,

    /// How the column is read.
    fn leaf(e: *const Element) Leaf {
        var l: Leaf = .{};
        l.physical = std.enums.fromInt(Physical, e.physical) orelse {
            l.problem = "its type is";
            return l;
        };
        if (l.physical == .fixed) {
            if (e.width < 1 or e.width > 1 << 20) l.problem = "its width is";
            l.width = @intCast(std.math.clamp(e.width, 1, 1 << 20));
        }
        const number = l.physical == .int32 or l.physical == .int64;
        // The old way to say it, if the new one is not there.
        const logical: i16 = if (e.logical != 0) e.logical else switch (e.converted) {
            0 => 1,
            4 => 4,
            5 => 5,
            6 => 6,
            7, 8 => 7,
            9, 10 => 8,
            11...18 => 10,
            19 => 12,
            20 => 99,
            21 => 100, // has no new form
            else => 0,
        };
        switch (logical) {
            1, 4, 12 => {
                if (l.physical != .bytes) l.problem = "text of this kind is";
            },
            5 => {
                const scale = if (e.logical != 0) e.logical_scale else e.scale;
                const precision = if (e.logical != 0) e.logical_size else e.precision;
                if (precision < 1 or precision > 38 or scale < 0 or scale > precision) {
                    l.problem = "DECIMAL above 38 digits is";
                } else if (precision > 18) {
                    l.type = .{ .kind = .varchar, .form = .wide, .precision = @intCast(precision), .scale = @intCast(scale) };
                    l.boxing = .wide;
                } else l.type = .{ .kind = .decimal, .precision = @intCast(precision), .scale = @intCast(scale) };
                if (!number and l.physical != .bytes and l.physical != .fixed) l.problem = "a decimal of this kind is";
            },
            6 => {
                l.type = .{ .kind = .date };
                if (l.physical != .int32) l.problem = "a date of this kind is";
            },
            7 => {
                l.type = .{ .kind = .time };
                l.unit = switch (if (e.logical != 0) e.logical_size else e.converted - 6) {
                    1 => 1000,
                    2 => 1,
                    else => -1000,
                };
                if (!number or l.unit < 0) l.problem = "a TIME of this kind is";
            },
            8 => {
                l.type = .{ .kind = .timestamp, .form = if (e.adjusted) .zoned else .text };
                const unit = if (e.logical != 0) e.logical_size else e.converted - 8;
                l.unit = switch (unit) {
                    1 => 1000,
                    2 => 1,
                    else => -1000,
                };
                if (l.physical != .int64) l.problem = "a timestamp of this kind is";
            },
            10 => {
                const bits = if (e.logical != 0) e.logical_size else @as(i64, 8) << @intCast((e.converted - 11) & 3);
                l.unsigned = if (e.logical != 0) !e.signed else e.converted < 15;
                l.type = .{ .kind = .bigint, .bits = switch (bits) {
                    8 => if (l.unsigned) 9 else 8,
                    16 => if (l.unsigned) 17 else 16,
                    32 => if (l.unsigned) 33 else 32,
                    else => if (l.unsigned) 63 else 64,
                } };
                if (!number) l.problem = "an integer of this kind is";
            },
            // A column of nothing but NULL.
            11 => l.type = .{ .kind = .bigint },
            0 => switch (l.physical) {
                .boolean => l.type = .{ .kind = .boolean },
                .int32 => l.type = .{ .kind = .bigint, .bits = 32 },
                .int64 => l.type = .{ .kind = .bigint },
                .int96 => {
                    l.type = .{ .kind = .timestamp };
                    l.unit = -1000;
                },
                .float, .double => l.type = .{ .kind = .double, .bits = if (l.physical == .float) 32 else 64 },
                .bytes => l.type = .{ .kind = .varchar, .form = .blob },
                .fixed => l.type = .{ .kind = .varchar, .form = .blob },
            },
            14 => {
                l.type = .{ .kind = .varchar, .form = .uuid };
                l.boxing = .uuid;
                if (l.physical != .fixed or l.width != 16) l.problem = "a UUID of this kind is";
            },
            100 => {
                l.type = .{ .kind = .varchar, .form = .interval };
                l.boxing = .interval;
                if (l.physical != .fixed or l.width != 12) l.problem = "an INTERVAL of this kind is";
            },
            else => l.problem = "its type is",
        }
        return l;
    }
};

fn readElement(t: *Thrift) Failure!Element {
    var e: Element = .{};
    var last: i16 = 0;
    while (try t.field(&last)) |x| switch (x.id) {
        1 => e.physical = try t.integer(x),
        2 => e.width = try t.integer(x),
        3 => e.repetition = try t.integer(x),
        4 => e.name = try t.text(x),
        5 => e.children = std.math.cast(usize, try t.integer(x)) orelse return error.Damaged,
        6 => e.converted = try t.integer(x),
        7 => e.scale = try t.integer(x),
        8 => e.precision = try t.integer(x),
        10 => {
            // A union: the number of the field is the type.
            try t.expect(x, .structure);
            var kind: i16 = 0;
            while (try t.field(&kind)) |y| {
                e.logical = y.id;
                try t.expect(y, .structure);
                var part: i16 = 0;
                while (try t.field(&part)) |z| switch (y.id) {
                    5 => if (z.id == 1) {
                        e.logical_scale = try t.integer(z);
                    } else if (z.id == 2) {
                        e.logical_size = try t.integer(z);
                    } else try t.skip(z.type, 0),
                    7, 8 => if (z.id == 1) {
                        e.adjusted = try t.truth(z);
                    } else if (z.id == 2) {
                        try t.expect(z, .structure);
                        var unit: i16 = 0;
                        while (try t.field(&unit)) |u| {
                            e.logical_size = u.id;
                            try t.skip(u.type, 0);
                        }
                    } else try t.skip(z.type, 0),
                    10 => if (z.id == 1) {
                        e.logical_size = try t.integer(z);
                    } else if (z.id == 2) {
                        e.signed = try t.truth(z);
                    } else try t.skip(z.type, 0),
                    else => try t.skip(z.type, 0),
                };
            }
        },
        else => try t.skip(x.type, 0),
    };
    return e;
}

fn readGroup(t: *Thrift, arena: Allocator) Failure!Group {
    var g: Group = .{};
    var chunks: std.ArrayList(Chunk) = .empty;
    var last: i16 = 0;
    while (try t.field(&last)) |x| switch (x.id) {
        1 => for (0..try t.list(x, .structure)) |_| {
            var c: Chunk = .{};
            var in_chunk: i16 = 0;
            while (try t.field(&in_chunk)) |y| switch (y.id) {
                1 => {
                    c.elsewhere = true;
                    _ = try t.text(y);
                },
                3 => {
                    try t.expect(y, .structure);
                    var in_meta: i16 = 0;
                    while (try t.field(&in_meta)) |z| switch (z.id) {
                        4 => c.codec = try t.integer(z),
                        5 => c.values = try t.size(z),
                        6 => c.plain_size = try t.size(z),
                        7 => c.size = try t.size(z),
                        9 => c.data = try t.size(z),
                        11 => c.dictionary = try t.size(z),
                        12 => {
                            try t.expect(z, .structure);
                            var in_range: i16 = 0;
                            while (try t.field(&in_range)) |v| switch (v.id) {
                                3 => c.nulls = try t.size(v),
                                5 => c.max = try t.text(v),
                                6 => c.min = try t.text(v),
                                else => try t.skip(v.type, 0),
                            };
                        },
                        else => try t.skip(z.type, 0),
                    };
                },
                else => try t.skip(y.type, 0),
            };
            try chunks.append(arena, c);
        },
        3 => g.rows = @intCast(try t.size(x)),
        else => try t.skip(x.type, 0),
    };
    g.chunks = chunks.items;
    return g;
}

/// The compact protocol of Thrift, in which footers and the heads of pages are written.
const Thrift = struct {
    data: []const u8,
    at: usize = 0,

    const Kind = enum(u4) { stop, yes, no, byte, short, int, long, double, binary, list, set, map, structure, _ };
    const Field = struct { id: i16, type: Kind };

    fn byte(t: *Thrift) error{Damaged}!u8 {
        if (t.at >= t.data.len) return error.Damaged;
        t.at += 1;
        return t.data[t.at - 1];
    }

    fn varint(t: *Thrift) error{Damaged}!u64 {
        var v: u64 = 0;
        for (0..10) |i| {
            const b = try t.byte();
            if (i == 9 and b > 1) return error.Damaged;
            v |= @as(u64, b & 127) << @intCast(7 * i);
            if (b < 128) return v;
        }
        return error.Damaged;
    }

    fn zigzag(t: *Thrift) error{Damaged}!i64 {
        const v = try t.varint();
        return @bitCast(v >> 1 ^ -%(v & 1));
    }

    fn bytes(t: *Thrift, n: u64) error{Damaged}![]const u8 {
        if (n > t.data.len - t.at) return error.Damaged;
        const result = t.data[t.at..][0..@intCast(n)];
        t.at += result.len;
        return result;
    }

    /// Null at the end of the struct.
    fn field(t: *Thrift, last: *i16) error{Damaged}!?Field {
        const b = try t.byte();
        const kind: Kind = @enumFromInt(b & 15);
        if (kind == .stop) return null;
        last.* = if (b >> 4 == 0)
            std.math.cast(i16, try t.zigzag()) orelse return error.Damaged
        else
            std.math.add(i16, last.*, b >> 4) catch return error.Damaged;
        return .{ .id = last.*, .type = kind };
    }

    fn expect(_: *const Thrift, x: Field, kind: Kind) error{Damaged}!void {
        if (x.type != kind) return error.Damaged;
    }

    fn integer(t: *Thrift, x: Field) error{Damaged}!i64 {
        return switch (x.type) {
            .byte => @as(i8, @bitCast(try t.byte())),
            .short, .int, .long => t.zigzag(),
            else => error.Damaged,
        };
    }

    fn size(t: *Thrift, x: Field) error{Damaged}!u64 {
        return std.math.cast(u64, try t.integer(x)) orelse error.Damaged;
    }

    fn truth(_: *const Thrift, x: Field) error{Damaged}!bool {
        return switch (x.type) {
            .yes => true,
            .no => false,
            else => error.Damaged,
        };
    }

    fn text(t: *Thrift, x: Field) error{Damaged}![]const u8 {
        try t.expect(x, .binary);
        return t.bytes(try t.varint());
    }

    /// The length of a list with such elements.
    fn list(t: *Thrift, x: Field, kind: Kind) error{Damaged}!usize {
        try t.expect(x, .list);
        const n, const found = try t.listHead();
        if (n > 0 and found != kind) return error.Damaged;
        return n;
    }

    fn listHead(t: *Thrift) error{Damaged}!struct { usize, Kind } {
        const b = try t.byte();
        const n = if (b >> 4 == 15) try t.varint() else b >> 4;
        // Every element takes a byte or more.
        if (n > t.data.len - t.at) return error.Damaged;
        return .{ @intCast(n), @enumFromInt(b & 15) };
    }

    fn skip(t: *Thrift, kind: Kind, depth: usize) error{Damaged}!void {
        if (depth > 32) return error.Damaged;
        switch (kind) {
            .yes, .no => {},
            .byte => _ = try t.byte(),
            .short, .int, .long => _ = try t.varint(),
            .double => _ = try t.bytes(8),
            .binary => _ = try t.bytes(try t.varint()),
            .list, .set => {
                const n, const inner = try t.listHead();
                for (0..n) |_| try t.skipElement(inner, depth);
            },
            .map => {
                const n = try t.varint();
                if (n == 0) return;
                if (n > t.data.len - t.at) return error.Damaged;
                const kinds = try t.byte();
                for (0..@intCast(n)) |_| {
                    try t.skipElement(@enumFromInt(kinds >> 4), depth);
                    try t.skipElement(@enumFromInt(kinds & 15), depth);
                }
            },
            .structure => {
                var last: i16 = 0;
                while (try t.field(&last)) |x| try t.skip(x.type, depth + 1);
            },
            else => return error.Damaged,
        }
    }

    /// Inside of lists, a boolean takes a byte.
    fn skipElement(t: *Thrift, kind: Kind, depth: usize) error{Damaged}!void {
        if (kind == .yes or kind == .no) _ = try t.byte() else try t.skip(kind, depth + 1);
    }
};

const Encoding = enum(u8) { plain = 0, plain_dictionary = 2, rle = 3, bit_packed = 4, delta = 5, delta_length = 6, delta_bytes = 7, dictionary = 8, split = 9 };

const PageHead = struct {
    type: i64 = -1,
    unpacked: usize = 0,
    size: usize = 0,
    values: usize = 0,
    encoding: i64 = -1,
    level_encoding: i64 = 3,
    repetition_encoding: i64 = 3,
    /// Of pages of version 2: the bytes of levels, which are never compressed.
    repetition: usize = 0,
    levels: usize = 0,
    compressed: bool = true,

    fn read(t: *Thrift) error{Damaged}!PageHead {
        var h: PageHead = .{};
        var last: i16 = 0;
        while (try t.field(&last)) |x| switch (x.id) {
            1 => h.type = try t.integer(x),
            2 => h.unpacked = @intCast(try t.size(x)),
            3 => h.size = @intCast(try t.size(x)),
            5, 7, 8 => {
                try t.expect(x, .structure);
                var part: i16 = 0;
                while (try t.field(&part)) |y| {
                    if (y.id == 1) {
                        h.values = @intCast(try t.size(y));
                    } else if (y.id == @as(i16, if (x.id == 8) 4 else 2)) {
                        h.encoding = try t.integer(y);
                    } else if (x.id == 5 and y.id == 3) {
                        h.level_encoding = try t.integer(y);
                    } else if (x.id == 5 and y.id == 4) {
                        h.repetition_encoding = try t.integer(y);
                    } else if (x.id == 8 and y.id == 5) {
                        h.levels = @intCast(try t.size(y));
                    } else if (x.id == 8 and y.id == 6) {
                        h.repetition = @intCast(try t.size(y));
                    } else if (x.id == 8 and y.id == 7) {
                        h.compressed = try t.truth(y);
                    } else try t.skip(y.type, 0);
                }
            },
            else => try t.skip(x.type, 0),
        };
        if (h.unpacked > std.math.maxInt(i32) or h.values > std.math.maxInt(i32)) return error.Damaged;
        return h;
    }
};

/// How codes of a page become codes of the column.
const Map = union(enum) { first: usize, codes: []const i64 };

const Part = struct {
    chunk: *const Chunk,
    /// Or entries, if it is in a list.
    rows: usize,
    first_row: usize,
    codec: codec.Codec = .none,
    bytes: []u8 = &.{},
    pages: std.ArrayList(Page) = .empty,
    /// The dictionary: numbers, or strings with the text they point into.
    numbers: []i64 = &.{},
    narrow: Values = .empty,
    /// Where the smallest and the largest of these numbers are.
    ends: [2]u32 = .{ 0, 0 },
    texts: [][]const u8 = &.{},
    text: []u8 = &.{},
    map: Map = .{ .first = 0 },

    /// The range of the whole dictionary, if a page has both ends of it. A dictionary may have
    /// numbers that no row has, and the range of a column has to be exact.
    fn rangeOfPage(p: *const Part, codes: []const u32) ?[2]i64 {
        for (p.ends) |at| if (std.mem.indexOfScalar(u32, codes, at) == null) return null;
        return .{ p.numbers[p.ends[0]], p.numbers[p.ends[1]] };
    }
};

const Page = struct {
    part: *Part,
    head: PageHead,
    body: []const u8,
    first_row: usize,
    values: Values = .empty,
    /// How many rows are not NULL.
    count: usize = 0,
    valid: ?[]u64 = null,
    /// Only there if `valid` does not say all.
    levels: Levels = .{},
    min: i64 = std.math.maxInt(i64),
    max: i64 = std.math.minInt(i64),
    /// Strings that did not come from the dictionary.
    texts: [][]const u8 = &.{},
    text: []u8 = &.{},
    map: Map = .{ .first = 0 },
};

/// The loading of one column.
const Load = struct {
    file: *File,
    leaf: *const Leaf,
    arena: std.heap.ArenaAllocator,
    parts: []Part = &.{},
    pages: []*Page = &.{},
    workers: []Worker = &.{},
    problem: []const u8 = "",
    whole: bool = false,
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    merged: Values = .empty,
    min: i64 = 0,
    /// If set, `merged` is there from the start, for values in this range.
    range: ?[2]i64,
    /// Or entries, if it is in a list.
    rows: usize,
    levels: ?*Levels,

    fn init(f: *File, index: u32, range: ?[2]i64, levels: ?*Levels) Load {
        return .{ .file = f, .leaf = &f.leaves[index], .arena = .init(f.gpa), .range = range, .rows = f.entriesOf(index).?, .levels = levels };
    }

    fn deinit(l: *Load) void {
        const gpa = l.file.gpa;
        for (l.parts) |*p| {
            gpa.free(p.bytes);
            gpa.free(p.numbers);
            p.narrow.free(gpa);
            gpa.free(p.texts);
            gpa.free(p.text);
            for (p.pages.items) |*page| {
                page.values.free(gpa);
                if (page.valid) |v| gpa.free(v);
                page.levels.free(gpa);
                gpa.free(page.texts);
                gpa.free(page.text);
            }
            p.pages.deinit(gpa);
        }
        for (l.workers) |*w| w.deinit();
        l.merged.free(gpa);
        l.arena.deinit();
    }

    fn work(l: *Load, pool: *Pool, comptime f: fn (*Worker) void) Failure!void {
        l.next.store(0, .monotonic);
        pool.parallel(Worker, l.workers, f);
        return l.check();
    }

    fn check(l: *Load) Failure!void {
        for (l.workers) |*w| if (w.err) |e| {
            l.problem = w.problem;
            return e;
        };
    }

    fn run(l: *Load, c: *Column, index: u32, pool: *Pool) Failure!void {
        try l.start(index, pool);
        try l.work(pool, Worker.readParts);
        try l.finish(c, pool);
    }

    /// Everything before the chunks are read.
    fn start(l: *Load, index: u32, pool: *const Pool) Allocator.Error!void {
        const gpa = l.file.gpa;
        const arena = l.arena.allocator();
        const parts = try arena.alloc(Part, l.file.groups.len);
        var row: usize = 0;
        for (parts, l.file.groups) |*p, g| {
            p.* = .{ .chunk = &g.chunks[index], .rows = if (l.leaf.repetitions > 0) @intCast(g.chunks[index].values) else g.rows, .first_row = row };
            row += p.rows;
        }
        l.parts = parts;
        const workers = try arena.alloc(Worker, pool.size());
        for (workers) |*w| w.* = .{ .load = l, .gpa = gpa };
        l.workers = workers;
        if (l.range) |r| l.merged = try .alloc(gpa, l.rows, r[0], r[1]);
        // With enough of them, a thread does one chunk after the other, and uses its memory again.
        l.whole = parts.len >= 2 * workers.len;
    }

    /// Everything after that.
    fn finish(l: *Load, c: *Column, pool: *Pool) Failure!void {
        const gpa = l.file.gpa;
        const arena = l.arena.allocator();
        const parts = l.parts;
        var pages: std.ArrayList(*Page) = .empty;
        for (parts) |*p| for (p.pages.items) |*page| try pages.append(arena, page);
        l.pages = pages.items;
        if (!l.whole) try l.work(pool, Worker.readPages);
        for (parts) |*p| if (p.codec != .none) {
            gpa.free(p.bytes);
            p.bytes = &.{};
        };

        // Nothing of the column changes before everything that can fail is done.
        const strings = l.leaf.type.kind == .varchar;
        var dictionary: table.Dictionary = .empty;
        errdefer table.freeDictionary(&dictionary, gpa);
        var texts: ?[]const []const u8 = null;
        errdefer if (texts) |t| gpa.free(t);
        var heap: table.Heap = .{};
        errdefer heap.pieces.deinit(gpa); // the text is still that of the pages
        var min: i64 = std.math.maxInt(i64);
        var max: i64 = std.math.minInt(i64);
        if (strings) {
            var count: usize = 0;
            var buffers: usize = 0;
            for (parts) |p| {
                count += p.texts.len;
                buffers += 2 + p.pages.items.len;
            }
            for (l.pages) |p| count += p.texts.len;
            if (count > 1 << 13 and count > l.rows / 2) {
                const all = try gpa.alloc([]const u8, count);
                texts = all;
                try heap.pieces.ensureTotalCapacity(gpa, buffers);
                var at: usize = 0;
                for (parts) |*p| {
                    at = putTexts(all, at, p.texts, &p.map);
                    for (p.pages.items) |*page| at = putTexts(all, at, page.texts, &page.map);
                }
            } else {
                for (parts) |*p| try internAll(gpa, arena, &dictionary, p.texts, &p.map);
                for (l.pages) |p| try internAll(gpa, arena, &dictionary, p.texts, &p.map);
                count = dictionary.count();
            }
            min = 0;
            max = @intCast(count -| 1);
        } else {
            for (l.pages) |p| if (p.count > 0) {
                min = @min(min, p.min);
                max = @max(max, p.max);
            };
            if (min > max) {
                min = 0;
                max = 0;
            }
        }
        if (l.range == null) l.merged = try .alloc(gpa, l.rows, min, max);
        l.min = min;
        if (l.levels) |levels| if (l.leaf.isDeep()) {
            levels.free(gpa);
            levels.definitions = try gpa.alloc(u8, l.rows);
            if (l.leaf.repetitions > 0) levels.repetitions = try gpa.alloc(u8, l.rows);
        };
        var valid: ?[]u64 = null;
        for (l.pages) |p| if (p.valid) |bits| {
            if (valid == null) {
                valid = try gpa.alloc(u64, table.bitWords(l.rows));
                @memset(valid.?, std.math.maxInt(u64));
            }
            table.clearBits(valid.?, p.first_row, p.head.values, bits);
        };
        l.work(pool, Worker.merge) catch unreachable; // it only copies

        if (texts != null) for (parts) |*p| {
            keep(&heap, &p.text);
            if (p.codec == .none) keep(&heap, &p.bytes);
            for (p.pages.items) |*page| keep(&heap, &page.text);
        };
        c.dictionary = dictionary;
        c.texts = texts;
        c.heap = heap;
        c.values = l.merged;
        l.merged = .empty;
        c.valid = valid;
        c.min = min;
        c.max = max;
    }

    fn keep(heap: *table.Heap, text: *[]u8) void {
        if (text.len > 0) heap.pieces.appendAssumeCapacity(text.*);
        text.* = &.{};
    }

    fn putTexts(all: [][]const u8, at: usize, texts: []const []const u8, map: *Map) usize {
        @memcpy(all[at..][0..texts.len], texts);
        map.* = .{ .first = at };
        return at + texts.len;
    }

    fn internAll(gpa: Allocator, arena: Allocator, dictionary: *table.Dictionary, texts: []const []const u8, map: *Map) Allocator.Error!void {
        const codes = try arena.alloc(i64, texts.len);
        for (codes, texts) |*code, text| code.* = try table.intern(dictionary, gpa, text);
        map.* = .{ .codes = codes };
    }
};

/// What a thread uses again for each chunk, and for each page.
const Memory = struct {
    decoder: ?*codec.Decoder = null,
    raw: std.ArrayList(u8) = .empty,
    buffer: std.ArrayList(u8) = .empty,
    wide: std.ArrayList(i64) = .empty,
    codes: std.ArrayList(u32) = .empty,
};

const Worker = struct {
    load: *Load,
    gpa: Allocator,
    memory: Memory = .{},
    err: ?Failure = null,
    problem: []const u8 = "",

    fn deinit(w: *Worker) void {
        const m = &w.memory;
        if (m.decoder) |d| {
            d.deinit(w.gpa);
            w.gpa.destroy(d);
        }
        m.raw.deinit(w.gpa);
        m.buffer.deinit(w.gpa);
        m.wide.deinit(w.gpa);
        m.codes.deinit(w.gpa);
    }

    fn unsupported(w: *Worker, what: []const u8) Failure {
        w.problem = what;
        return error.Unsupported;
    }

    fn sized(gpa: Allocator, comptime T: type, list: *std.ArrayList(T), n: usize) Allocator.Error![]T {
        list.clearRetainingCapacity();
        return list.addManyAsSlice(gpa, n);
    }

    fn each(w: *Worker, n: usize, comptime f: fn (*Worker, usize) Failure!void) void {
        const l = w.load;
        while (!l.failed.load(.monotonic)) {
            const i = l.next.fetchAdd(1, .monotonic);
            if (i >= n) return;
            f(w, i) catch |e| {
                w.err = e;
                l.failed.store(true, .monotonic);
            };
        }
    }

    fn readParts(w: *Worker) void {
        w.each(w.load.parts.len, readPart);
    }

    fn readPages(w: *Worker) void {
        w.each(w.load.pages.len, struct {
            fn f(x: *Worker, i: usize) Failure!void {
                try x.readPage(x.load.pages[i]);
            }
        }.f);
    }

    fn unpack(w: *Worker, with: codec.Codec, in: []const u8, out: []u8) Failure!void {
        if (w.memory.decoder == null) {
            w.memory.decoder = try w.gpa.create(codec.Decoder);
            w.memory.decoder.?.brotli = null;
        }
        try w.memory.decoder.?.prepare(w.gpa, with);
        try w.memory.decoder.?.decompress(with, in, out);
    }

    /// Reads a column chunk, its dictionary, and where its pages are.
    fn readPart(w: *Worker, i: usize) Failure!void {
        const p = &w.load.parts[i];
        const leaf = w.load.leaf;
        const chunk = p.chunk;
        if (p.rows == 0) return;
        if (chunk.elsewhere) return w.unsupported("data in another file is");
        p.codec = switch (chunk.codec) {
            0 => .none,
            1 => .snappy,
            2 => .gzip,
            6 => .zstd,
            7 => .lz4,
            4 => .brotli,
            5 => return w.unsupported("the old LZ4 compression is"),
            else => return w.unsupported("its compression is"),
        };
        const start = if (chunk.dictionary > 0 and chunk.dictionary < chunk.data) chunk.dictionary else chunk.data;
        const size = w.load.file.source.size();
        if (start > size or chunk.size > size - start) return error.Damaged;
        // Strings that are not compressed stay where they are.
        const passing = w.load.whole and !(p.codec == .none and leaf.type.kind == .varchar);
        p.bytes = if (passing) try sized(w.gpa, u8, &w.memory.raw, @intCast(chunk.size)) else try w.gpa.alloc(u8, @intCast(chunk.size));
        defer if (passing) {
            p.bytes = &.{};
        };
        try w.load.file.source.read(@intCast(start), p.bytes);

        var t: Thrift = .{ .data = p.bytes };
        var rows: usize = 0;
        while (rows < p.rows) {
            const head: PageHead = try .read(&t);
            const body = try t.bytes(head.size);
            switch (head.type) {
                0, 3 => {
                    if (head.values > p.rows - rows) return error.Damaged;
                    if (head.values == 0) continue;
                    try p.pages.append(w.gpa, .{ .part = p, .head = head, .body = body, .first_row = p.first_row + rows });
                    rows += head.values;
                },
                2 => {
                    if (p.numbers.len + p.texts.len > 0 or p.text.len > 0) return error.Damaged;
                    if (head.encoding != 0 and head.encoding != 2) return w.unsupported("the encoding of its dictionary is");
                    var data = body;
                    if (p.codec != .none) {
                        if (!p.codec.canGive(body.len, head.unpacked)) return error.Damaged;
                        p.text = try w.gpa.alloc(u8, head.unpacked);
                        try w.unpack(p.codec, body, p.text);
                        data = p.text;
                    }
                    // Booleans have no dictionary.
                    if (leaf.physical == .boolean or head.values > data.len / leaf.size()) return error.Damaged;
                    if (leaf.type.kind == .varchar) {
                        p.texts = try w.gpa.alloc([]const u8, head.values);
                        try plainBytes(leaf, data, p.texts);
                        if (leaf.type.isText()) try checkTexts(data, p.texts);
                        if (leaf.boxing != .none) {
                            const text = try w.boxAll(p.texts);
                            w.gpa.free(p.text);
                            p.text = text;
                        }
                    } else {
                        p.numbers = try w.gpa.alloc(i64, head.values);
                        try plainNumbers(leaf, data, p.numbers);
                        try w.settle(p.numbers);
                        if (p.numbers.len > 0) {
                            const min, const max = std.mem.minMax(i64, p.numbers);
                            for (&p.ends, [_]i64{ min, max }) |*at, v| at.* = @intCast(std.mem.indexOfScalar(i64, p.numbers, v).?);
                            p.narrow = try .alloc(w.gpa, p.numbers.len, min, max);
                            p.narrow.copyFrom(0, .{ .w64 = p.numbers });
                        }
                    }
                },
                else => {}, // an index, which nobody needs
            }
        }
        if (!w.load.whole) return;
        for (p.pages.items) |*page| try w.readPage(page);
    }

    fn readPage(w: *Worker, page: *Page) Failure!void {
        const part = page.part;
        const leaf = w.load.leaf;
        const head = &page.head;
        const n = head.values;
        var levels: []const u8 = &.{};
        var repetitions: []const u8 = &.{};
        var body = page.body;
        var size = head.unpacked;
        if (head.type == 3) {
            const skip = std.math.add(usize, head.levels, head.repetition) catch return error.Damaged;
            if (skip > body.len or skip > size) return error.Damaged;
            repetitions = body[0..head.repetition];
            levels = body[head.repetition..skip];
            body = body[skip..];
            size -= skip;
        }
        const strings = leaf.type.kind == .varchar;
        var data = body;
        if (part.codec != .none and head.compressed and size > 0) {
            if (!part.codec.canGive(body.len, size)) return error.Damaged;
            // Strings stay where they are, so their text needs memory of its own.
            const plain = strings and head.encoding != 2 and head.encoding != 8;
            const out = if (plain) try w.gpa.alloc(u8, size) else try sized(w.gpa, u8, &w.memory.buffer, size);
            if (plain) page.text = out;
            try w.unpack(part.codec, body, out);
            data = out;
        } else if (part.codec != .none and strings and head.encoding != 2 and head.encoding != 8) {
            page.text = try w.gpa.dupe(u8, body);
            data = page.text;
        }
        if (head.type == 0 and leaf.repetitions > 0) {
            if (head.repetition_encoding != 3) return w.unsupported("the encoding of its lists is");
            repetitions = try levelsOf(&data);
        }
        if (head.type == 0 and leaf.definitions > 0) {
            if (head.level_encoding != 3) return w.unsupported("the encoding of its NULLs is");
            levels = try levelsOf(&data);
        }
        page.count = n;
        if (leaf.definitions > 0) {
            const bits = try w.gpa.alloc(u64, table.bitWords(n));
            page.valid = bits;
            page.count = if (leaf.isDeep()) try w.readDeep(page, levels, repetitions, bits) else try readLevels(levels, n, bits);
            if (page.count == n) {
                w.gpa.free(bits);
                page.valid = null;
            }
        }
        const m = page.count;
        if (m == 0) return;
        if (strings and m == n and head.encoding != 2 and head.encoding != 8) {
            // Each row has its own string, so there is nothing to note.
            return w.readTexts(page, data);
        }
        if (head.encoding == 2 or head.encoding == 8) return w.readCodes(page, data);
        if (try w.readPlain(page, data)) return;
        const wide = try sized(w.gpa, i64, &w.memory.wide, n);
        try w.readValues(page, data, wide[0..m]);
        const min, const max = rangeOf(i64, wide[0..m]);
        page.min = min;
        page.max = max;
        if (page.valid) |bits| spread(i64, wide, m, bits);
        if (w.load.range) |r| {
            if (min < r[0] or max > r[1]) return error.WrongRange;
            return w.load.merged.copyFrom(page.first_row, .{ .w64 = wide });
        }
        page.values = try .alloc(w.gpa, n, min, max);
        page.values.copyFrom(0, .{ .w64 = wide });
    }

    /// The levels of a page that is a part of something nested. Returns how many values it has.
    fn readDeep(w: *Worker, page: *Page, definitions: []const u8, repetitions: []const u8, bits: []u64) Failure!usize {
        const leaf = w.load.leaf;
        const n = page.head.values;
        const codes = try sized(w.gpa, u32, &w.memory.codes, n);
        page.levels.definitions = try w.gpa.alloc(u8, n);
        try smallNumbers(definitions, leaf.definitions, codes, page.levels.definitions);
        if (leaf.repetitions > 0) {
            page.levels.repetitions = try w.gpa.alloc(u8, n);
            try smallNumbers(repetitions, leaf.repetitions, codes, page.levels.repetitions);
        }
        @memset(bits, 0);
        var count: usize = 0;
        for (page.levels.definitions, 0..) |d, i| if (d == leaf.definitions) {
            table.setBit(bits, i);
            count += 1;
        };
        return count;
    }

    /// Integers without a NULL that only have to be copied. False if they are something else.
    fn readPlain(w: *Worker, page: *Page, data: []const u8) Failure!bool {
        const leaf = w.load.leaf;
        const r = w.load.range orelse return false;
        const n = page.head.values;
        if (page.valid != null or page.head.encoding != 0 or leaf.unsigned or leaf.unit != 1) return false;
        const limits = switch (leaf.type.kind) {
            .bigint, .decimal => leaf.type.range(),
            else => return false,
        };
        switch (leaf.physical) {
            inline .int32, .int64 => |physical| {
                const T = if (physical == .int32) i32 else i64;
                if (data.len / @sizeOf(T) < n) return error.Damaged;
                var min: T = std.math.maxInt(T);
                var max: T = std.math.minInt(T);
                switch (w.load.merged) {
                    inline else => |all| for (all[page.first_row..][0..n], 0..) |*o, i| {
                        const v = std.mem.readInt(T, data[i * @sizeOf(T) ..][0..@sizeOf(T)], .little);
                        min = @min(min, v);
                        max = @max(max, v);
                        // Those that do not fit are found below.
                        o.* = if (@bitSizeOf(@TypeOf(o.*)) < @bitSizeOf(T)) @truncate(v) else v;
                    },
                }
                if (min < limits[0] or max > limits[1]) return error.Damaged;
                if (min < r[0] or max > r[1]) return error.WrongRange;
                page.min = min;
                page.max = max;
                return true;
            },
            else => return false,
        }
    }

    /// Makes room for the rows that are NULL, which get some value that is there.
    fn spread(comptime T: type, values: []T, count: usize, bits: []const u64) void {
        const some = values[0];
        // From the end, so that nothing is overwritten before it has moved.
        var k = count;
        var row = values.len;
        while (row > k) {
            row -= 1;
            if (table.getBit(bits, row)) {
                k -= 1;
                values[row] = values[k];
            } else values[row] = some;
        }
    }

    /// A page of positions in the dictionary.
    fn readCodes(w: *Worker, page: *Page, data: []const u8) Failure!void {
        const n = page.head.values;
        const part = page.part;
        if (data.len == 0 or data[0] > 32) return error.Damaged;
        const codes = try sized(w.gpa, u32, &w.memory.codes, n);
        try hybrid(data[1..], @intCast(data[0]), codes[0..page.count]);
        const strings = w.load.leaf.type.kind == .varchar;
        const count = if (strings) part.texts.len else part.numbers.len;
        if (largest(codes[0..page.count]) >= count) return error.Damaged;
        if (page.valid) |bits| spread(u32, codes, page.count, bits);
        if (strings) {
            page.values = try .alloc(w.gpa, n, 0, @intCast(count - 1));
            switch (page.values) {
                inline else => |out| for (out, codes) |*o, code| {
                    o.* = @intCast(code);
                },
            }
            return;
        }
        if (w.load.range) |r| {
            for (part.ends) |at| if (part.numbers[at] < r[0] or part.numbers[at] > r[1]) return error.WrongRange;
            switch (w.load.merged) {
                inline else => |all| {
                    const T = std.meta.Elem(@TypeOf(all));
                    const out = all[page.first_row..][0..n];
                    switch (part.narrow) {
                        inline else => |numbers| for (out, codes) |*o, code| {
                            o.* = @intCast(numbers[code]);
                        },
                    }
                    page.min, page.max = part.rangeOfPage(codes) orelse rangeOf(T, out);
                },
            }
            return;
        }
        switch (part.narrow) {
            inline else => |numbers, tag| {
                const out = try w.gpa.alloc(std.meta.Elem(@TypeOf(numbers)), n);
                page.values = @unionInit(Values, @tagName(tag), out);
                for (out, codes) |*o, code| o.* = numbers[code];
            },
        }
        page.min, page.max = part.rangeOfPage(codes) orelse switch (page.values) {
            inline else => |items| rangeOf(std.meta.Elem(@TypeOf(items)), items),
        };
    }

    /// The values of the rows that are not NULL. For strings, these are positions.
    fn readValues(w: *Worker, page: *Page, data: []const u8, out: []i64) Failure!void {
        const leaf = w.load.leaf;
        if (leaf.type.kind == .varchar) {
            try w.readTexts(page, data);
            for (out, 0..) |*o, i| o.* = @intCast(i);
            return;
        }
        const encoding = std.enums.fromInt(Encoding, page.head.encoding) orelse return w.unsupported("its encoding is");
        switch (encoding) {
            .plain_dictionary, .dictionary => unreachable, // see readCodes
            .plain => try plainNumbers(leaf, data, out),
            .rle => {
                if (leaf.physical != .boolean or data.len < 4) return error.Damaged;
                const length = std.mem.readInt(u32, data[0..4], .little);
                if (length > data.len - 4) return error.Damaged;
                const codes = try sized(w.gpa, u32, &w.memory.codes, out.len);
                try hybrid(data[4..][0..length], 1, codes);
                for (out, codes) |*o, code| o.* = code;
            },
            .delta => {
                if (leaf.physical != .int32 and leaf.physical != .int64) return error.Damaged;
                _ = try deltas(data, out);
                if (leaf.physical == .int32) for (out) |*o| {
                    const short: i32 = @truncate(o.*);
                    o.* = if (leaf.unsigned) @as(u32, @bitCast(short)) else short;
                };
            },
            .split => {
                const width: usize = switch (leaf.physical) {
                    .int32, .float => 4,
                    .int64, .double => 8,
                    .fixed => leaf.width,
                    else => return error.Damaged,
                };
                if (data.len / width != out.len or data.len % width != 0) return error.Damaged;
                const joined = try w.join(data, width);
                defer w.gpa.free(joined);
                try plainNumbers(leaf, joined, out);
            },
            .delta_length, .delta_bytes, .bit_packed => return w.unsupported("its encoding is"),
        }
        try w.settle(out);
    }

    /// Puts values together whose first bytes come first, then all second ones, and so on.
    fn join(w: *Worker, data: []const u8, width: usize) Allocator.Error![]u8 {
        const count = data.len / width;
        const joined = try w.gpa.alloc(u8, data.len);
        for (0..width) |b| for (data[b * count ..][0..count], 0..) |x, i| {
            joined[i * width + b] = x;
        };
        return joined;
    }

    /// The strings of a page without a dictionary, for the rows that are not NULL.
    fn readTexts(w: *Worker, page: *Page, data: []const u8) Failure!void {
        const leaf = w.load.leaf;
        page.texts = try w.gpa.alloc([]const u8, page.count);
        // What takes the place of the text of the page.
        var new: ?[]u8 = null;
        errdefer if (new) |x| w.gpa.free(x);
        switch (std.enums.fromInt(Encoding, page.head.encoding) orelse return w.unsupported("its encoding is")) {
            .plain => try plainBytes(leaf, data, page.texts),
            .delta_length => {
                if (leaf.physical != .bytes) return error.Damaged;
                try lengthTexts(data, try sized(w.gpa, i64, &w.memory.wide, page.count), page.texts);
            },
            .delta_bytes => {
                if (leaf.physical != .bytes and leaf.physical != .fixed) return error.Damaged;
                new = try w.prefixTexts(data, try sized(w.gpa, i64, &w.memory.wide, page.count), page.texts);
                if (leaf.physical == .fixed) for (page.texts) |text| if (text.len != leaf.width) return error.Damaged;
            },
            .split => {
                const width = leaf.size();
                if (leaf.physical == .bytes or data.len % width != 0 or data.len / width != page.count) return error.Damaged;
                new = try w.join(data, width);
                try plainBytes(leaf, new.?, page.texts);
            },
            .delta => {
                if (leaf.physical != .int64) return error.Damaged;
                const numbers = try sized(w.gpa, i64, &w.memory.wide, page.count);
                _ = try deltas(data, numbers);
                new = try w.gpa.alloc(u8, 8 * numbers.len);
                for (numbers, 0..) |v, i| std.mem.writeInt(i64, new.?[8 * i ..][0..8], v, .little);
                try plainBytes(leaf, new.?, page.texts);
            },
            .rle, .bit_packed => return w.unsupported("its encoding is"),
            .plain_dictionary, .dictionary => unreachable, // see readCodes
        }
        if (leaf.type.isText()) try checkTexts(new orelse data, page.texts);
        if (leaf.boxing != .none) {
            const all = try w.boxAll(page.texts);
            if (new) |x| w.gpa.free(x);
            new = all;
        }
        const text = new orelse return;
        w.gpa.free(page.text);
        page.text = text;
    }

    /// Gives all values their other form, which needs memory of its own.
    fn boxAll(w: *Worker, texts: [][]const u8) Failure![]u8 {
        const leaf = w.load.leaf;
        const size: usize = switch (leaf.boxing) {
            .none => unreachable,
            .uuid => 36,
            .interval => 32,
            .wide, .unsigned => 16,
        };
        const all = try w.gpa.alloc(u8, texts.len * size);
        errdefer w.gpa.free(all);
        for (texts, 0..) |*text, i| {
            var out: [boxing_size]u8 = undefined;
            const to = all[i * size ..][0..size];
            @memcpy(to, try box(leaf, text.*, &out));
            text.* = to;
        }
        return all;
    }

    /// Changes units, and checks that all values are in the range of the type.
    fn settle(w: *Worker, values: []i64) Failure!void {
        const leaf = w.load.leaf;
        switch (leaf.type.kind) {
            .timestamp => {
                if (leaf.unit > 1) {
                    for (values) |*v| v.* = std.math.mul(i64, v.*, leaf.unit) catch return error.Damaged;
                } else if (leaf.unit < 0) {
                    for (values) |*v| v.* = std.math.divExact(i64, v.*, -leaf.unit) catch return w.unsupported("a timestamp with nanoseconds is");
                }
                const limit = table.max_days * table.day_micros;
                for (values) |v| if (v > limit or v < -limit) return w.unsupported("a timestamp that far away is");
            },
            .date => for (values) |v| if (v > table.max_days or v < -table.max_days) return w.unsupported("a date that far away is"),
            .bigint, .decimal => {
                if (leaf.unsigned and leaf.physical == .int64) for (values) |v| if (v < 0) return w.unsupported("an integer above 63 bits is");
                const min, const max = leaf.type.range();
                const least, const most = rangeOf(i64, values);
                if (values.len > 0 and (least < min or most > max)) return error.Damaged;
            },
            .time => {
                if (leaf.unit > 1) for (values) |*v| {
                    v.* = std.math.mul(i64, v.*, leaf.unit) catch return error.Damaged;
                };
                for (values) |v| if (v < 0 or v > table.day_micros) return error.Damaged;
            },
            .varchar, .boolean, .double => {},
        }
    }

    /// Strings that say how much of the one before they repeat.
    fn prefixTexts(w: *Worker, data: []const u8, lengths: []i64, out: [][]const u8) Failure![]u8 {
        const prefixes = try w.gpa.alloc(i64, out.len);
        defer w.gpa.free(prefixes);
        const start = try deltas(data, prefixes);
        try lengthTexts(data[start..], lengths, out);
        var size: usize = 0;
        for (prefixes, out, 0..) |p, text, i| {
            const before = if (i == 0) 0 else @as(usize, @intCast(prefixes[i - 1])) + out[i - 1].len;
            if (p < 0 or p > before) return error.Damaged;
            size = std.math.add(usize, size, @as(usize, @intCast(p)) + text.len) catch return error.Damaged;
        }
        if (size > std.math.maxInt(i32)) return w.unsupported("a page above 2 GB is");
        const all = try w.gpa.alloc(u8, size);
        var at: usize = 0;
        var last: usize = 0;
        for (prefixes, out) |p, *text| {
            const n: usize = @intCast(p);
            @memcpy(all[at..][0..n], all[last..][0..n]);
            @memcpy(all[at + n ..][0..text.len], text.*);
            text.* = all[at..][0 .. n + text.len];
            last = at;
            at += text.len;
        }
        return all;
    }

    fn merge(w: *Worker) void {
        const l = w.load;
        while (true) {
            const i = l.next.fetchAdd(1, .monotonic);
            if (i >= l.pages.len) return;
            const p = l.pages[i];
            const n = p.head.values;
            if (l.levels) |levels| {
                if (p.levels.definitions.len > 0) @memcpy(levels.definitions[p.first_row..][0..n], p.levels.definitions);
                if (p.levels.repetitions.len > 0) @memcpy(levels.repetitions[p.first_row..][0..n], p.levels.repetitions);
            }
            switch (l.merged) {
                inline else => |all| {
                    const out = all[p.first_row..][0..n];
                    if (p.count == 0) {
                        @memset(out, @intCast(l.min));
                        continue;
                    }
                    if (l.leaf.type.kind != .varchar) {
                        if (l.range == null) l.merged.copyFrom(p.first_row, p.values);
                        continue;
                    }
                    const map = if (p.texts.len > 0) p.map else p.part.map;
                    if (p.texts.len == n) switch (map) {
                        .first => |first| for (out, first..) |*o, code| {
                            o.* = @intCast(code);
                        },
                        .codes => |new| for (out, new) |*o, code| {
                            o.* = @intCast(code);
                        },
                    } else switch (p.values) {
                        inline else => |codes| switch (map) {
                            .first => |first| for (out, codes) |*o, code| {
                                o.* = @intCast(@as(i64, code) + @as(i64, @intCast(first)));
                            },
                            .codes => |new| for (out, codes) |*o, code| {
                                o.* = @intCast(new[@intCast(code)]);
                            },
                        },
                    }
                },
            }
        }
    }
};

/// `data` is where the texts are.
fn checkTexts(data: []const u8, texts: []const []const u8) error{Damaged}!void {
    // Most data is ASCII, and its lengths are below 128 too. That needs no look at single texts.
    var all: u8 = 0;
    for (data) |b| all |= b;
    if (all < 128) return;
    for (texts) |text| if (!std.unicode.utf8ValidateSlice(text)) return error.Damaged;
}

fn largest(codes: []const u32) u32 {
    var max: u32 = 0;
    for (codes) |c| max = @max(max, c);
    return max;
}

/// The smallest and the largest value, without branches, so that it runs on many at once.
fn rangeOf(comptime T: type, values: []const T) struct { i64, i64 } {
    var min: T = std.math.maxInt(T);
    var max: T = std.math.minInt(T);
    for (values) |v| {
        min = @min(min, v);
        max = @max(max, v);
    }
    return .{ min, max };
}

fn plainNumbers(leaf: *const Leaf, data: []const u8, out: []i64) error{Damaged}!void {
    const width: usize = switch (leaf.physical) {
        .boolean => {
            if (data.len < (out.len + 7) / 8) return error.Damaged;
            for (out, 0..) |*o, i| o.* = data[i / 8] >> @intCast(i % 8) & 1;
            return;
        },
        .int32, .float => 4,
        .int64, .double => 8,
        .int96 => 12,
        .fixed => leaf.width,
        .bytes => {
            var at: usize = 0;
            for (out) |*o| {
                if (data.len - at < 4) return error.Damaged;
                const n = std.mem.readInt(u32, data[at..][0..4], .little);
                at += 4;
                if (n > data.len - at) return error.Damaged;
                o.* = try bigEndian(data[at..][0..n]);
                at += n;
            }
            return;
        },
    };
    if (data.len / width < out.len) return error.Damaged;
    switch (leaf.physical) {
        .int32 => if (leaf.unsigned) {
            for (out, 0..) |*o, i| o.* = std.mem.readInt(u32, data[i * 4 ..][0..4], .little);
        } else for (out, 0..) |*o, i| {
            o.* = std.mem.readInt(i32, data[i * 4 ..][0..4], .little);
        },
        .float => for (out, 0..) |*o, i| {
            const v: f32 = @bitCast(std.mem.readInt(u32, data[i * 4 ..][0..4], .little));
            o.* = @bitCast(@as(f64, v));
        },
        .int64, .double => for (out, 0..) |*o, i| {
            o.* = std.mem.readInt(i64, data[i * 8 ..][0..8], .little);
        },
        .int96 => for (out, 0..) |*o, i| {
            // Nanoseconds in the day, and the day by the Julian calendar.
            const nanos = std.mem.readInt(i64, data[i * 12 ..][0..8], .little);
            const day = @as(i64, std.mem.readInt(u32, data[i * 12 + 8 ..][0..4], .little)) - 2440588;
            const start = std.math.mul(i64, day, table.day_micros * 1000) catch return error.Damaged;
            o.* = std.math.add(i64, start, nanos) catch return error.Damaged;
        },
        .fixed => for (out, 0..) |*o, i| {
            o.* = try bigEndian(data[i * width ..][0..width]);
        },
        .boolean, .bytes => unreachable,
    }
}

/// An integer with a sign, whose first byte is the highest.
fn bigEndian(bytes: []const u8) error{Damaged}!i64 {
    if (bytes.len == 0) return 0;
    var v: i64 = if (bytes[0] >= 128) -1 else 0;
    for (bytes, 0..) |b, i| {
        // What does not fit into 64 bits must be nothing but the sign.
        if (i + 8 < bytes.len) {
            if (b != @as(u8, @truncate(@as(u64, @bitCast(v))))) return error.Damaged;
        } else {
            if (i + 8 == bytes.len and bytes.len > 8 and (b >= 128) != (v < 0)) return error.Damaged;
            v = v << 8 | b;
        }
    }
    return v;
}

const boxing_size = 36;

/// One value as `boxed.zig` has it.
fn box(leaf: *const Leaf, bytes: []const u8, out: *[boxing_size]u8) error{Damaged}![]const u8 {
    switch (leaf.boxing) {
        .none => return bytes,
        .uuid => {
            if (bytes.len != 16) return error.Damaged;
            var at: usize = 0;
            for (bytes, 0..) |b, i| {
                if (i == 4 or i == 6 or i == 8 or i == 10) {
                    out[at] = '-';
                    at += 1;
                }
                out[at..][0..2].* = std.fmt.hex(b);
                at += 2;
            }
            return out;
        },
        .interval => {
            if (bytes.len != 12) return error.Damaged;
            out[0..32].* = boxed.putInterval(.{
                .months = std.math.cast(i32, std.mem.readInt(u32, bytes[0..4], .little)) orelse return error.Damaged,
                .days = std.math.cast(i32, std.mem.readInt(u32, bytes[4..8], .little)) orelse return error.Damaged,
                .micros = @as(i64, std.mem.readInt(u32, bytes[8..12], .little)) * 1000,
            });
            return out[0..32];
        },
        .unsigned => {
            if (bytes.len != 8) return error.Damaged;
            out[0..16].* = boxed.putWide(std.mem.readInt(u64, bytes[0..8], .little));
            return out[0..16];
        },
        .wide => {
            var v: i128 = if (bytes.len > 0 and bytes[0] >= 128) -1 else 0;
            switch (leaf.physical) {
                .int32 => v = if (bytes.len == 4) std.mem.readInt(i32, bytes[0..4], .little) else return error.Damaged,
                .int64 => v = if (bytes.len == 8) std.mem.readInt(i64, bytes[0..8], .little) else return error.Damaged,
                // Its first byte is the highest.
                else => for (bytes) |b| {
                    v = (std.math.mul(i128, v, 256) catch return error.Damaged) | b;
                },
            }
            if (!boxed.fitsWide(v, leaf.type)) return error.Damaged;
            out[0..16].* = boxed.putWide(v);
            return out[0..16];
        },
    }
}

/// Takes the levels from the start of a page, where their length is in front.
fn levelsOf(data: *[]const u8) error{Damaged}![]const u8 {
    const all = data.*;
    if (all.len < 4) return error.Damaged;
    const length = std.mem.readInt(u32, all[0..4], .little);
    if (length > all.len - 4) return error.Damaged;
    data.* = all[4 + length ..];
    return all[4..][0..length];
}

/// Levels, none of which is above `most`.
fn smallNumbers(data: []const u8, most: u8, codes: []u32, out: []u8) error{Damaged}!void {
    try hybrid(data, @intCast(8 - @clz(most)), codes);
    if (largest(codes) > most) return error.Damaged;
    for (out, codes) |*o, code| o.* = @intCast(code);
}

/// Values of one size, or texts with their length in front.
fn plainBytes(leaf: *const Leaf, data: []const u8, out: [][]const u8) error{Damaged}!void {
    if (leaf.physical == .bytes) return plainTexts(data, out);
    const width = leaf.size();
    if (data.len / width < out.len) return error.Damaged;
    for (out, 0..) |*o, i| o.* = data[i * width ..][0..width];
}

fn plainTexts(data: []const u8, out: [][]const u8) error{Damaged}!void {
    var at: usize = 0;
    for (out) |*o| {
        if (data.len - at < 4) return error.Damaged;
        const n = std.mem.readInt(u32, data[at..][0..4], .little);
        at += 4;
        if (n > data.len - at) return error.Damaged;
        o.* = data[at..][0..n];
        at += n;
    }
}

/// First all lengths, then all text.
fn lengthTexts(data: []const u8, lengths: []i64, out: [][]const u8) error{Damaged}!void {
    var at = try deltas(data, lengths);
    for (out, lengths) |*o, n| {
        if (n < 0 or n > data.len - at) return error.Damaged;
        o.* = data[at..][0..@intCast(n)];
        at += o.len;
    }
}

/// `width` bits from the bit `at` on. The caller has checked that they are there.
inline fn bitsAt(data: []const u8, at: usize, width: u7) u64 {
    if (width == 0) return 0;
    const mask = ~@as(u64, 0) >> @intCast(64 - width);
    const from = at / 8;
    const shift: u6 = @intCast(at % 8);
    if (data.len - from >= 16) return @truncate(std.mem.readInt(u128, data[from..][0..16], .little) >> shift & mask);
    var bytes: [16]u8 = @splat(0);
    @memcpy(bytes[0 .. data.len - from], data[from..]);
    return @truncate(std.mem.readInt(u128, &bytes, .little) >> shift & mask);
}

/// Integers whose differences are packed in small blocks. Returns how many bytes they took.
fn deltas(data: []const u8, out: []i64) error{Damaged}!usize {
    var t: Thrift = .{ .data = data };
    const block = try t.varint();
    const minis = try t.varint();
    const count = try t.varint();
    if (count != out.len or minis == 0 or block > 1 << 20 or minis > block or block % minis != 0) return error.Damaged;
    const size: usize = @intCast(block / minis);
    if (size % 8 != 0) return error.Damaged;
    var v = try t.zigzag();
    if (out.len == 0) return t.at;
    out[0] = v;
    var i: usize = 1;
    while (i < out.len) {
        const least = try t.zigzag();
        const widths = try t.bytes(minis);
        for (widths) |width| {
            if (i == out.len) break;
            if (width > 64) return error.Damaged;
            const packed_ = try t.bytes(size / 8 * @as(usize, width));
            const n = @min(size, out.len - i);
            for (out[i..][0..n], 0..) |*o, k| {
                v = v +% least +% @as(i64, @bitCast(bitsAt(packed_, k * width, @intCast(width))));
                o.* = v;
            }
            i += n;
        }
    }
    return t.at;
}

/// Runs of one value, mixed with packed ones.
fn hybrid(data: []const u8, width: u6, out: []u32) error{Damaged}!void {
    // Runs can be as short as 8 values, so all that comes before the first one is done only once.
    return switch (width) {
        inline 0...25 => |w| hybridOf(w, w, data, out),
        else => hybridOf(null, width, data, out),
    };
}

fn hybridOf(comptime known: ?comptime_int, given: u6, data: []const u8, out: []u32) error{Damaged}!void {
    const width: usize = known orelse given;
    const short = 16;
    var t: Thrift = .{ .data = data };
    var i: usize = 0;
    while (i < out.len) {
        const head: u64 = if (t.at < data.len and data[t.at] < 128) head: {
            t.at += 1;
            break :head data[t.at - 1];
        } else try t.varint();
        if (head >> 1 == 0) return error.Damaged;
        if (head & 1 == 0) {
            const bytes = try t.bytes((width + 7) / 8);
            var v: u32 = 0;
            for (bytes, 0..) |b, k| v |= @as(u32, b) << @intCast(8 * k);
            const n: usize = @intCast(@min(head >> 1, out.len - i));
            // What is too much is written again after this.
            if (n <= short and out.len - i >= short) out[i..][0..short].* = @splat(v) else @memset(out[i..][0..n], v);
            i += n;
            continue;
        }
        const n: usize = @intCast(@min(std.math.mul(u64, head >> 1, 8) catch return error.Damaged, out.len - i));
        // The last run can end early.
        const size = @min(std.math.mul(u64, head >> 1, width) catch return error.Damaged, data.len - t.at);
        const start = t.at;
        const bytes = try t.bytes(size);
        if (n * width > bytes.len * 8) return error.Damaged;
        const to = out[i..][0..n];
        i += n;
        if (width == 0) {
            @memset(to, 0);
            continue;
        }
        if (known) |w| {
            // It can look at what comes after the run.
            const done = unpackMany(w, data[start..], to);
            for (to[done..], done..) |*o, k| o.* = @intCast(bitsAt(bytes, k * width, w));
            continue;
        }
        const mask: u64 = (@as(u64, 1) << given) - 1;
        // As long as 8 bytes can be read at once.
        const quick = if (bytes.len < 8) 0 else @min(n, (bytes.len - 8) * 8 / width);
        for (to[0..quick], 0..) |*o, k| {
            const at = k * width;
            o.* = @intCast(std.mem.readInt(u64, bytes[at / 8 ..][0..8], .little) >> @intCast(at % 8) & mask);
        }
        for (to[quick..], quick..) |*o, k| o.* = @intCast(bitsAt(bytes, k * width, given));
    }
}

/// Unpacks 8 at a time while there are 32 bytes to read. Returns how many.
inline fn unpackMany(comptime width: comptime_int, bytes: []const u8, out: []u32) usize {
    // Each integer lies within 4 bytes, which one shuffle puts into its place.
    const mask: [32]i32 = comptime mask: {
        @setEvalBranchQuota(10_000);
        var m: [32]i32 = undefined;
        for (0..8) |i| for (0..4) |b| {
            m[i * 4 + b] = i * width / 8 + b;
        };
        break :mask m;
    };
    const shifts: @Vector(8, u5) = comptime shifts: {
        var s: [8]u5 = undefined;
        for (0..8) |i| s[i] = i * width % 8;
        break :shifts s;
    };
    const ones: @Vector(8, u32) = @splat((1 << width) - 1);
    var i: usize = 0;
    var at: usize = 0;
    while (i + 8 <= out.len and at + 32 <= bytes.len) : (i += 8) {
        const raw: @Vector(32, u8) = bytes[at..][0..32].*;
        const v: @Vector(8, u32) = @bitCast(@shuffle(u8, raw, undefined, mask));
        out[i..][0..8].* = v >> shifts & ones;
        at += width;
    }
    return i;
}

test unpackMany {
    var random: std.Random.DefaultPrng = .init(4);
    var bytes: [400]u8 = undefined;
    random.random().bytes(&bytes);
    inline for (1..26) |width| {
        var out: [100]u32 = undefined;
        for (out[0..unpackMany(width, &bytes, &out)], 0..) |v, i| try testing.expectEqual(bitsAt(&bytes, i * width, width), v);
    }
}

test hybrid {
    const gpa = testing.allocator;
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for (0..33) |width| for (0..20) |_| {
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(gpa);
        var want: std.ArrayList(u32) = .empty;
        defer want.deinit(gpa);
        const limit: u64 = @as(u64, 1) << @intCast(width);
        for (0..r.intRangeAtMost(usize, 1, 12)) |_| {
            if (r.boolean()) {
                const n = r.intRangeAtMost(usize, 1, 40);
                const v: u32 = @intCast(r.uintLessThan(u64, limit));
                try data.append(gpa, @intCast(n << 1));
                for (0..(width + 7) / 8) |k| try data.append(gpa, @truncate(v >> @intCast(8 * k)));
                try want.appendNTimes(gpa, v, n);
            } else {
                const eights = r.intRangeAtMost(usize, 1, 9);
                try data.append(gpa, @intCast(eights << 1 | 1));
                var bits: u64 = 0;
                var have: usize = 0;
                for (0..8 * eights) |_| {
                    const v = r.uintLessThan(u64, limit);
                    try want.append(gpa, @intCast(v));
                    bits |= v << @intCast(have);
                    have += width;
                    while (have >= 8) : (have -= 8) {
                        try data.append(gpa, @truncate(bits));
                        bits >>= 8;
                    }
                }
            }
        }
        // The last run may have more than the page.
        const n = want.items.len - r.uintLessThan(usize, @min(8, want.items.len));
        const out = try gpa.alloc(u32, n);
        defer gpa.free(out);
        try hybrid(data.items, @intCast(width), out);
        try testing.expectEqualSlices(u32, want.items[0..n], out);
        // Damaged data gives an error or other values, and nothing outside is touched.
        const bad = try gpa.dupe(u8, data.items);
        defer gpa.free(bad);
        for (0..3) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
        hybrid(bad, @intCast(width), out) catch {};
        hybrid(bad[0 .. bad.len / 2], @intCast(width), out) catch {};
    };
}

/// One bit per row, 0 for NULL. Returns how many rows are not NULL.
fn readLevels(data: []const u8, n: usize, bits: []u64) error{Damaged}!usize {
    @memset(bits, 0);
    var t: Thrift = .{ .data = data };
    var i: usize = 0;
    var count: usize = 0;
    while (i < n) {
        const head = try t.varint();
        if (head >> 1 == 0) return error.Damaged;
        if (head & 1 == 0) {
            const v = try t.byte();
            if (v > 1) return error.Damaged;
            const run: usize = @intCast(@min(head >> 1, n - i));
            if (v == 1) {
                count += run;
                const end = i + run;
                while (i < end and i % 64 != 0) : (i += 1) table.setBit(bits, i);
                while (i + 64 <= end) : (i += 64) bits[i / 64] = std.math.maxInt(u64);
                while (i < end) : (i += 1) table.setBit(bits, i);
            } else i += run;
            continue;
        }
        const bytes = try t.bytes(@min(head >> 1, (n - i + 7) / 8));
        for (bytes) |b| {
            const k = @min(8, n - i);
            const v = b & @as(u8, @truncate((@as(u16, 1) << @intCast(k)) - 1));
            count += @popCount(v);
            bits[i / 64] |= @as(u64, v) << @intCast(i % 64);
            if (i % 64 > 56 and i / 64 + 1 < bits.len) bits[i / 64 + 1] |= @as(u64, v) >> @intCast(64 - i % 64);
            i += k;
        }
    }
    return count;
}

const testing = std.testing;
const fixtures = [_][]const u8{ @embedFile("testdata/zstd.parquet"), @embedFile("testdata/snappy.parquet"), @embedFile("testdata/gzip.parquet"), @embedFile("testdata/lz4.parquet"), @embedFile("testdata/none.parquet") };

/// Nested columns, Brotli, and pages of version 2.
const nested_fixture = @embedFile("testdata/nested.parquet");

/// Reads all columns of a file, and gives back a hash of their values.
fn readAll(gpa: Allocator, data: []const u8, threads: usize, together: bool, diag: *Diagnostic) Error!u64 {
    const pool = try Pool.create(gpa, testing.io, threads);
    defer pool.destroy();
    const f = try File.open(gpa, .{ .text = data }, "test", diag);
    defer f.close();
    var t = try f.makeTable(gpa);
    defer t.deinit(gpa);
    var hash: std.hash.Wyhash = .init(0);
    if (together) {
        var columns: std.ArrayList(*Column) = .empty;
        defer columns.deinit(gpa);
        var leaves: std.ArrayList(u32) = .empty;
        defer leaves.deinit(gpa);
        for (t.columns) |*c| if (f.canRead(c.parquet.?.leaf)) {
            try columns.append(gpa, c);
            try leaves.append(gpa, c.parquet.?.leaf);
        };
        try f.loadMany(columns.items, leaves.items, pool);
    }
    for (t.columns) |*c| {
        if (c.parquet) |x| try f.load(c, x.leaf, pool, diag);
        if (t.rows > 0 and c.valid == null) {
            // Queries read these instead of the values.
            const min, const max = c.values.range();
            std.debug.assert(min == c.min and max == c.max or c.type.kind == .varchar);
        }
        hash.update(c.name);
        for (0..t.rows) |i| {
            if (c.valid) |v| if (!table.getBit(v, i)) {
                hash.update("NULL");
                continue;
            };
            const v: i64 = switch (c.values) {
                inline else => |items| items[i],
            };
            std.debug.assert(v >= c.min and v <= c.max);
            if (c.type.kind == .varchar) hash.update(c.allTexts()[@intCast(v)]) else hash.update(std.mem.asBytes(&v));
        }
    }
    return hash.final();
}

test "every codec and encoding gives the same values" {
    var diag: Diagnostic = .{};
    const first = try readAll(testing.allocator, fixtures[0], 1, false, &diag);
    for (fixtures) |data| for ([_]usize{ 1, 3 }) |threads| for ([_]bool{ false, true }) |together| {
        try testing.expectEqual(first, try readAll(testing.allocator, data, threads, together, &diag));
    };
}

test "nested columns give the same values on any number of threads" {
    var diag: Diagnostic = .{};
    const first = try readAll(testing.allocator, nested_fixture, 1, false, &diag);
    try testing.expectEqual(first, try readAll(testing.allocator, nested_fixture, 3, true, &diag));
}

test "damaged Parquet files do not crash" {
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    for (fixtures ++ .{ nested_fixture, nested_fixture }) |data| {
        const copy = try testing.allocator.dupe(u8, data);
        defer testing.allocator.free(copy);
        for (0..300) |round| {
            @memcpy(copy, data);
            // Half of them only in the footer, where most of the structure is.
            const from = if (round % 2 == 0) 0 else data.len - 8 - std.mem.readInt(u32, data[data.len - 8 ..][0..4], .little);
            for (0..r.intRangeAtMost(usize, 1, 3)) |_| copy[r.intRangeLessThan(usize, from, data.len)] = r.int(u8);
            var diag: Diagnostic = .{};
            _ = readAll(testing.allocator, copy, 1, round % 4 < 2, &diag) catch |e| switch (e) {
                error.Sql, error.OutOfMemory => continue,
            };
        }
        for ([_]usize{ 0, 4, 11, 12, data.len / 2, data.len - 1 }) |n| {
            var diag: Diagnostic = .{};
            try testing.expectError(error.Sql, readAll(testing.allocator, data[0..n], 1, true, &diag));
        }
    }
}

test "running out of memory while reading a Parquet file leaks nothing" {
    const Case = struct {
        fn once(gpa: Allocator, data: []const u8, together: bool) !void {
            var diag: Diagnostic = .{};
            _ = try readAll(gpa, data, 1, together, &diag);
        }
    };
    for ([_][]const u8{ fixtures[0], fixtures[1], nested_fixture }) |data| for ([_]bool{ false, true }) |together| try testing.checkAllAllocationFailures(testing.allocator, Case.once, .{ data, together });
}
