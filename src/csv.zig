//! CSV into the columns of a table, on several threads.
//!
//! The text is cut into blocks. A block owns the lines that start inside it, so threads need no
//! agreement about where lines begin. Quoted fields are not supported yet, and are refused.
const std = @import("std");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Table = table.Table;
const Values = table.Values;

pub const Source = union(enum) {
    text: []const u8,
    file: struct { io: std.Io, file: std.Io.File, size: usize },

    fn size(s: Source) usize {
        return switch (s) {
            .text => |t| t.len,
            .file => |f| f.size,
        };
    }

    fn read(s: Source, offset: usize, buffer: []u8) error{ReadFailed}!void {
        switch (s) {
            .text => |t| @memcpy(buffer, t[offset..][0..buffer.len]),
            .file => |f| {
                const n = f.file.readPositionalAll(f.io, buffer, offset) catch return error.ReadFailed;
                if (n != buffer.len) return error.ReadFailed; // the file got shorter
            },
        }
    }
};

pub const Options = struct {
    header: bool,
    delimiter: u8,
    threads: usize = 1,
    block_size: usize = 1 << 20,
};

pub const BadRow = struct { line: usize = 0, column: []const u8 = "" };
pub const Error = error{ BadValue, ReadFailed } || Allocator.Error;

/// One column of one block.
const Piece = struct { values: Values = .empty, min: i64 = 0, max: i64 = 0 };
const Block = struct { rows: usize = 0, first_row: usize = 0, worker: usize = 0, pieces: []Piece = &.{} };

const Load = struct {
    gpa: Allocator,
    table: *Table,
    source: Source,
    options: Options,
    blocks: []Block,
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
};

const Worker = struct {
    load: *Load,
    index: usize,
    dictionaries: []table.Dictionary,
    columns: []std.ArrayList(i64),
    /// The last string of each column and its code: values often repeat.
    last: []Last,
    buffer: std.ArrayList(u8) = .empty,
    err: ?Error = null,
    /// Where the damaged line starts.
    bad_offset: usize = 0,
    bad_column: usize = 0,

    const Last = struct { text: []const u8 = "", code: i64 = -1 };

    fn run(w: *Worker) void {
        const load = w.load;
        while (!load.failed.load(.monotonic)) {
            // Blocks are handed out in order, so every block before a damaged one is read too.
            const i = load.next.fetchAdd(1, .monotonic);
            if (i >= load.blocks.len) return;
            w.block(i) catch |e| {
                w.err = e;
                load.failed.store(true, .monotonic);
                return;
            };
        }
    }

    fn block(w: *Worker, i: usize) Error!void {
        const load = w.load;
        const gpa = load.gpa;
        const size = load.source.size();
        const start = i * load.options.block_size;
        const end = @min(start + load.options.block_size, size);
        // One byte more in front tells whether a line starts exactly here.
        const from = start -| 1;
        try w.fill(from, end - from);
        var position: usize = 0;
        if (i > 0 or load.options.header) {
            position = 1 + (std.mem.indexOfScalar(u8, w.buffer.items, '\n') orelse return);
        }
        // The last line may go on in the next blocks.
        var known = w.buffer.items.len;
        if (from + position >= end) return;
        while (w.buffer.items[known - 1] != '\n') {
            const at = from + known;
            if (at == size) {
                try w.buffer.append(gpa, '\n');
                break;
            }
            const more = @min(size - at, 4096);
            const into = try w.buffer.addManyAsSlice(gpa, more);
            try load.source.read(at, into);
            if (std.mem.indexOfScalar(u8, into, '\n')) |n| {
                w.buffer.shrinkRetainingCapacity(known + n + 1);
                break;
            }
            known += more;
        }

        for (w.columns) |*c| c.clearRetainingCapacity();
        const text = w.buffer.items;
        var rows: usize = 0;
        while (position < text.len) : (rows += 1) {
            const line = position;
            for (load.table.columns, 0..) |c, k| {
                const is_last = k + 1 == load.table.columns.len;
                position = w.field(c.type, k, text, position, is_last) catch |e| {
                    w.bad_offset = from + line;
                    w.bad_column = k;
                    return e;
                };
            }
        }

        const pieces = try gpa.alloc(Piece, w.columns.len);
        @memset(pieces, .{});
        load.blocks[i] = .{ .rows = rows, .worker = w.index, .pieces = pieces };
        if (rows == 0) return;
        for (pieces, w.columns) |*piece, c| {
            piece.min, piece.max = std.mem.minMax(i64, c.items);
            piece.values = try .alloc(gpa, rows, piece.min, piece.max);
            switch (piece.values) {
                inline else => |to| for (to, c.items) |*t, x| {
                    t.* = @intCast(x);
                },
            }
        }
    }

    fn fill(w: *Worker, offset: usize, n: usize) Error!void {
        w.buffer.clearRetainingCapacity();
        try w.load.source.read(offset, try w.buffer.addManyAsSlice(w.load.gpa, n));
    }

    /// Reads one field and returns where the next one starts. `text` ends with a newline.
    fn field(w: *Worker, t: table.Type, k: usize, text: []const u8, start: usize, is_last: bool) Error!usize {
        const gpa = w.load.gpa;
        const delimiter = w.load.options.delimiter;
        var i = start;
        var value: i64 = undefined;
        switch (t.kind) {
            .bigint, .decimal => {
                const negative = text[i] == '-';
                i += @intFromBool(negative);
                const first = i;
                var magnitude: u64 = 0;
                while (text[i] -% '0' < 10) : (i += 1) magnitude = magnitude *% 10 +% (text[i] - '0');
                var digits = i - first;
                var fraction: usize = 0;
                if (text[i] == '.' and t.kind == .decimal) {
                    const point = i + 1;
                    i = point;
                    while (text[i] -% '0' < 10) : (i += 1) magnitude = magnitude *% 10 +% (text[i] - '0');
                    fraction = i - point;
                    digits += fraction;
                }
                if (digits == 0 or fraction > t.scale) return error.BadValue;
                if (digits + (t.scale - fraction) <= 18) {
                    magnitude *= @intCast(table.pow10(@intCast(t.scale - fraction)));
                    value = @intCast(magnitude);
                    if (negative) value = -value;
                } else {
                    // Too long for the quick way, which would wrap around.
                    var wide: i128 = 0;
                    for (text[first..i]) |c| if (c != '.') {
                        wide = wide * 10 + (c - '0');
                        if (wide > std.math.maxInt(i64) + 1) return error.BadValue;
                    };
                    for (fraction..t.scale) |_| wide *= 10;
                    value = std.math.cast(i64, if (negative) -wide else wide) orelse return error.BadValue;
                }
                if (t.kind == .decimal and @abs(value) >= @abs(table.pow10(t.precision))) return error.BadValue;
            },
            .date => {
                if (text.len - i < 11) return error.BadValue;
                value = table.parseDate(text[i..][0..10]) orelse return error.BadValue;
                i += 10;
            },
            .varchar => {
                while (text[i] != '\n' and text[i] != delimiter) i += 1;
                var string = text[start..i];
                if (is_last and std.mem.endsWith(u8, string, "\r")) {
                    string.len -= 1;
                    i -= 1;
                }
                if (std.mem.startsWith(u8, string, "\"")) return error.BadValue;
                const last = &w.last[k];
                if (last.code < 0 or !std.mem.eql(u8, last.text, string)) {
                    last.code = try table.intern(&w.dictionaries[k], gpa, string);
                    last.text = w.dictionaries[k].keys()[@intCast(last.code)];
                }
                value = last.code;
            },
            .boolean, .double => unreachable, // not types of a table
        }
        if (is_last) {
            if (text[i] == '\r') i += 1;
            if (text[i] != '\n') return error.BadValue;
        } else if (text[i] != delimiter) return error.BadValue;
        try w.columns[k].append(gpa, value);
        return i + 1;
    }
};

/// Appends all rows of the source, or none of them when one is damaged.
pub fn append(gpa: Allocator, t: *Table, source: Source, options: Options, bad: *BadRow) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const blocks = try arena.alloc(Block, std.math.divCeil(usize, source.size(), options.block_size) catch unreachable);
    @memset(blocks, .{});
    defer for (blocks) |b| {
        for (b.pieces) |piece| piece.values.free(gpa);
        gpa.free(b.pieces);
    };
    var load: Load = .{ .gpa = gpa, .table = t, .source = source, .options = options, .blocks = blocks };
    const workers = try arena.alloc(Worker, std.math.clamp(blocks.len, 1, @max(options.threads, 1)));
    for (workers, 0..) |*w, i| {
        w.* = .{
            .load = &load,
            .index = i,
            .dictionaries = try arena.alloc(table.Dictionary, t.columns.len),
            .columns = try arena.alloc(std.ArrayList(i64), t.columns.len),
            .last = try arena.alloc(Worker.Last, t.columns.len),
        };
        @memset(w.dictionaries, .empty);
        @memset(w.columns, .empty);
        @memset(w.last, .{});
    }
    defer for (workers) |*w| {
        for (w.dictionaries) |*d| table.freeDictionary(d, gpa);
        for (w.columns) |*c| c.deinit(gpa);
        w.buffer.deinit(gpa);
    };
    table.parallel(Worker, workers, Worker.run);

    var first_bad: ?*Worker = null;
    for (workers) |*w| if (w.err) |e| {
        if (e != error.BadValue) return e;
        if (first_bad == null or w.bad_offset < first_bad.?.bad_offset) first_bad = w;
    };
    if (first_bad) |w| {
        bad.* = .{ .line = 1 + try countLines(source, w.bad_offset, &workers[0].buffer, gpa), .column = t.columns[w.bad_column].name };
        return error.BadValue;
    }
    for (workers) |*w| for (w.columns) |*c| c.clearAndFree(gpa);

    var rows = t.rows;
    for (blocks) |*b| {
        b.first_row = rows;
        rows += b.rows;
    }
    if (rows == t.rows) return;

    // Codes of the workers become codes of the table.
    const maps = try arena.alloc([]const []const i64, workers.len);
    for (maps, workers) |*of_worker, *w| {
        const of_column = try arena.alloc([]const i64, t.columns.len);
        for (of_column, t.columns, w.dictionaries) |*map, *c, d| {
            const codes = try arena.alloc(i64, d.count());
            for (codes, d.keys()) |*code, key| code.* = try table.intern(&c.dictionary, gpa, key);
            map.* = codes;
        }
        of_worker.* = of_column;
    }

    const merged = try arena.alloc(Piece, t.columns.len);
    var done: usize = 0;
    errdefer for (merged[0..done]) |m| m.values.free(gpa);
    for (merged, t.columns, 0..) |*m, c, k| {
        m.min = if (t.rows > 0) c.min else std.math.maxInt(i64);
        m.max = if (t.rows > 0) c.max else std.math.minInt(i64);
        if (c.type.kind == .varchar) {
            m.min = 0;
            m.max = @intCast(c.dictionary.count() - 1);
        } else for (blocks) |b| if (b.rows > 0) {
            m.min = @min(m.min, b.pieces[k].min);
            m.max = @max(m.max, b.pieces[k].max);
        };
        m.values = try .alloc(gpa, rows, m.min, m.max);
        done += 1;
    }

    var merge: Merge = .{ .blocks = blocks, .maps = maps, .table = t, .merged = merged };
    const mergers = try arena.alloc(*Merge, workers.len);
    @memset(mergers, &merge);
    for (merged, t.columns) |m, c| if (t.rows > 0) m.values.copyFrom(0, c.values);
    table.parallel(*Merge, mergers, Merge.run);
    for (merged, t.columns) |m, *c| {
        c.values.free(gpa);
        c.values = m.values;
        c.min = m.min;
        c.max = m.max;
    }
    t.rows = rows;
}

const Merge = struct {
    blocks: []const Block,
    maps: []const []const []const i64,
    table: *const Table,
    merged: []const Piece,
    next: std.atomic.Value(usize) = .init(0),

    fn run(shared: **Merge) void {
        const m = shared.*;
        while (true) {
            const i = m.next.fetchAdd(1, .monotonic);
            if (i >= m.blocks.len) return;
            const b = m.blocks[i];
            if (b.rows == 0) continue;
            for (m.merged, m.table.columns, b.pieces, m.maps[b.worker]) |to, c, piece, map| {
                if (c.type.kind != .varchar) {
                    to.values.copyFrom(b.first_row, piece.values);
                } else switch (to.values) {
                    inline else => |out| switch (piece.values) {
                        inline else => |codes| for (out[b.first_row..][0..b.rows], codes) |*o, code| {
                            o.* = @intCast(map[@intCast(code)]);
                        },
                    },
                }
            }
        }
    }
};

fn countLines(source: Source, end: usize, buffer: *std.ArrayList(u8), gpa: Allocator) Error!usize {
    var lines: usize = 0;
    var at: usize = 0;
    while (at < end) {
        buffer.clearRetainingCapacity();
        const part = try buffer.addManyAsSlice(gpa, @min(end - at, 1 << 16));
        try source.read(at, part);
        lines += std.mem.count(u8, part, "\n");
        at += part.len;
    }
    return lines;
}
