//! Files that a query reads: which ones a path with wildcards means, and how several become one
//! table. Folders such as year=2024 can be columns.
const std = @import("std");
const sql = @import("sql.zig");
const csv = @import("csv.zig");
const json = @import("json.zig");
const shape = @import("shape.zig");
const boxed = @import("boxed.zig");
const lists = @import("list.zig");
const plan = @import("plan.zig");
const table = @import("table.zig");
const storage = @import("store.zig");
const parquet = @import("parquet.zig");
const arrow = @import("arrow.zig");
const functions = @import("function.zig");
const Allocator = std.mem.Allocator;
const Engine = plan.Engine;
const Error = sql.Error;
const Table = table.Table;
const Type = table.Type;
const same = std.ascii.eqlIgnoreCase;
const Io = std.Io;
const Expr = sql.Expr;

/// Folders below folders that `**` looks into.
const max_depth = 64;

pub const OpenFile = struct {
    file: Io.File,
    source: csv.Source,

    pub fn open(io: Io, diag: *sql.Diagnostic, path: []const u8) error{Sql}!OpenFile {
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch |e|
            return diag.fail("cannot open {s}: {s}", .{ path, @errorName(e) });
        errdefer file.close(io);
        const size = file.length(io) catch |e|
            return diag.fail("cannot read {s}: {s}", .{ path, @errorName(e) });
        return .{ .file = file, .source = .{ .file = .{ .io = io, .file = file, .size = std.math.lossyCast(usize, size) } } };
    }
};

/// A file with text, which gzip may have packed. That text is on `gpa`.
pub const Text = struct {
    source: csv.Source,
    file: ?Io.File = null,
    unpacked: []u8 = &.{},

    pub fn open(gpa: Allocator, io: Io, diag: *sql.Diagnostic, path: []const u8) Error!Text {
        const opened = try OpenFile.open(io, diag, path);
        var ours = true;
        defer if (ours) opened.file.close(io);
        var start: [2]u8 = undefined;
        const size = opened.source.size();
        if (size >= 2) opened.source.read(0, &start) catch return diag.fail("{s} could not be read to its end", .{path});
        if (size < 2 or start[0] != 0x1f or start[1] != 0x8b) {
            ours = false;
            return .{ .source = opened.source, .file = opened.file };
        }
        const data = try gpa.alloc(u8, size);
        defer gpa.free(data);
        opened.source.read(0, data) catch return diag.fail("{s} could not be read to its end", .{path});
        const text = gunzip(gpa, data) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return diag.fail("{s} looks like a gzip file, but is damaged", .{path}),
        };
        return .{ .source = .{ .text = text }, .unpacked = text };
    }

    pub fn close(t: *const Text, gpa: Allocator, io: Io) void {
        if (t.file) |f| f.close(io);
        gpa.free(t.unpacked);
    }

    /// Leaves out the first lines.
    pub fn skip(t: *Text, lines: usize) error{ReadFailed}!void {
        var buffer: [4096]u8 = undefined;
        var at: usize = 0;
        var left = lines;
        const size = t.source.size();
        search: while (left > 0 and at < size) {
            const part = buffer[0..@min(buffer.len, size - at)];
            try t.source.read(at, part);
            for (part, 1..) |c, i| if (c == '\n') {
                left -= 1;
                if (left == 0) {
                    at += i;
                    break :search;
                }
            };
            at += part.len;
        }
        switch (t.source) {
            .text => |*x| x.* = x.*[at..],
            .file => |*x| {
                x.start += at;
                x.size -= at;
            },
        }
    }
};

/// A file can have several parts, one behind the other.
pub fn gunzip(gpa: Allocator, data: []const u8) error{ OutOfMemory, Damaged }![]u8 {
    var in: Io.Reader = .fixed(data);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    while (in.bufferedLen() > 0) {
        var d: std.compress.flate.Decompress = .init(&in, .gzip, window);
        _ = d.reader.streamRemaining(&out.writer) catch |e| return if (e == error.WriteFailed) error.OutOfMemory else error.Damaged;
    }
    return out.toOwnedSlice();
}

/// The files that some paths mean, each path in alphabetical order.
/// The files that a pattern matches, which can be none.
pub fn matching(e: *Engine, pattern: []const u8) Error![]const []const u8 {
    if (std.mem.indexOfAny(u8, pattern, "*?[") == null) {
        Io.Dir.cwd().access(e.io, pattern, .{}) catch return &.{};
        return e.arena.dupe([]const u8, &.{pattern});
    }
    return expand(e.arena, e.io, e.diag, &.{pattern}) catch |err| switch (err) {
        error.Sql => &.{},
        else => err,
    };
}

pub fn expand(arena: Allocator, io: Io, diag: *sql.Diagnostic, patterns: []const []const u8) Error![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (patterns) |pattern| {
        const first = found.items.len;
        try expandOne(arena, io, pattern, &found);
        if (found.items.len == first) return diag.fail("no files match {s}", .{pattern});
    }
    return found.items;
}

fn expandOne(arena: Allocator, io: Io, pattern: []const u8, found: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (std.mem.indexOfAny(u8, pattern, "*?[") == null) return found.append(arena, pattern);
    const first = found.items.len;
    if (Io.Dir.cwd().access(io, pattern, .{})) return found.append(arena, pattern) else |_| {}
    const absolute = std.mem.startsWith(u8, pattern, "/");
    var search: Search = .{ .arena = arena, .io = io, .found = found };
    try search.below(if (absolute) "/" else "", std.mem.trimStart(u8, pattern, "/"), 0);
    std.mem.sort([]const u8, found.items[first..], {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.before);
    // `**` can find a file in several ways.
    var kept = first;
    for (found.items[first..]) |path| {
        if (kept > first and std.mem.eql(u8, found.items[kept - 1], path)) continue;
        found.items[kept] = path;
        kept += 1;
    }
    found.shrinkRetainingCapacity(kept);
}

const Search = struct {
    arena: Allocator,
    io: Io,
    found: *std.ArrayList([]const u8),

    fn below(s: *Search, folder: []const u8, pattern: []const u8, depth: usize) Allocator.Error!void {
        if (depth > max_depth) return;
        const slash = std.mem.indexOfScalar(u8, pattern, '/');
        const part = pattern[0 .. slash orelse pattern.len];
        const rest = if (slash) |i| std.mem.trimStart(u8, pattern[i..], "/") else "";
        const cwd = Io.Dir.cwd();
        if (std.mem.indexOfAny(u8, part, "*?[") == null) {
            const path = try std.mem.concat(s.arena, u8, &.{ folder, part });
            if (rest.len > 0) return s.below(try std.mem.concat(s.arena, u8, &.{ path, "/" }), rest, depth + 1);
            if (cwd.access(s.io, path, .{})) try s.found.append(s.arena, path) else |_| {}
            return;
        }
        const everywhere = std.mem.eql(u8, part, "**");
        if (everywhere and rest.len > 0) try s.below(folder, rest, depth + 1);
        // What cannot be opened has no files for us.
        const dir = cwd.openDir(s.io, if (folder.len == 0) "." else folder, .{ .iterate = true }) catch return;
        defer dir.close(s.io);
        var entries = dir.iterate();
        while (entries.next(s.io) catch null) |entry| {
            if (!everywhere and !functions.glob(entry.name, part)) continue;
            const path = try std.mem.concat(s.arena, u8, &.{ folder, entry.name });
            var kind = entry.kind;
            if (kind == .sym_link or kind == .unknown) kind = if (cwd.statFile(s.io, path, .{})) |stat| stat.kind else |_| continue;
            if (kind != .directory) {
                if (rest.len == 0) try s.found.append(s.arena, path);
                continue;
            }
            // Links can lead back to where they are.
            if (everywhere and entry.kind == .sym_link) continue;
            const inner = try std.mem.concat(s.arena, u8, &.{ path, "/" });
            if (everywhere) try s.below(inner, pattern, depth + 1) else if (rest.len > 0) try s.below(inner, rest, depth + 1);
        }
    }
};

/// Columns that are not in the files themselves.
const Extra = struct {
    name: []const u8,
    type: Type,
    /// For each file, or null for NULL.
    values: []const ?[]const u8,
    /// The number of each row in its file, instead of values.
    numbers: bool = false,

    fn find(e: *Engine, paths: []const []const u8, how: *const sql.Read) Error![]const Extra {
        const arena = e.arena;
        var result: std.ArrayList(Extra) = .empty;
        if (how.row_number) try result.append(arena, .{ .name = "file_row_number", .type = .{ .kind = .bigint }, .values = &.{}, .numbers = true });
        if (how.filename) |name| {
            const values = try arena.alloc(?[]const u8, paths.len);
            for (values, paths) |*v, path| v.* = path;
            try result.append(arena, .{ .name = name, .type = .{ .kind = .varchar }, .values = values });
        }
        if (how.hive == false) return result.items;
        const keys = try foldersOf(arena, paths[0]);
        std.mem.sort([2][]const u8, keys, {}, struct {
            fn before(_: void, a: [2][]const u8, b: [2][]const u8) bool {
                return std.mem.lessThan(u8, a[0], b[0]);
            }
        }.before);
        const all = try arena.alloc([]?[]const u8, keys.len);
        for (all) |*values| values.* = try arena.alloc(?[]const u8, paths.len);
        for (paths, 0..) |path, i| {
            const own = try foldersOf(arena, path);
            var count: usize = 0;
            for (keys, all) |key, values| for (own) |x| if (std.mem.eql(u8, x[0], key[0])) {
                values[i] = if (std.mem.eql(u8, x[1], "__HIVE_DEFAULT_PARTITION__")) null else try decoded(arena, x[1]);
                count += 1;
                break;
            };
            if (count == keys.len and own.len == keys.len) continue;
            if (how.hive == true) return e.diag.fail("{s} and {s} are in different kinds of folders", .{ paths[0], path });
            return result.items;
        }
        for (keys, all) |key, values| {
            var kinds: csv.Kinds = .{};
            for (values) |v| if (v) |text| kinds.add(text);
            const kind = kinds.kind();
            try result.append(arena, .{ .name = key[0], .type = .{ .kind = if (kind == .bigint or kind == .date or kind == .timestamp) kind else .varchar }, .values = values });
        }
        return result.items;
    }

    /// The names and values of folders such as year=2024.
    fn foldersOf(arena: Allocator, path: []const u8) Allocator.Error![][2][]const u8 {
        var result: std.ArrayList([2][]const u8) = .empty;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (parts.peek() == null) break; // the file itself
            const i = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            if (i == 0 or std.mem.indexOfScalarPos(u8, part, i + 1, '=') != null) continue;
            for (result.items) |*x| {
                if (!std.mem.eql(u8, x[0], part[0..i])) continue;
                x[1] = part[i + 1 ..];
                break;
            } else try result.append(arena, .{ part[0..i], part[i + 1 ..] });
        }
        return result.items;
    }

    fn decoded(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
        return std.Uri.percentDecodeInPlace(try arena.dupe(u8, text));
    }
};

/// The columns that files have together.
const Schema = struct {
    names: std.ArrayList([]const u8) = .empty,
    types: std.ArrayList(Type) = .empty,

    fn find(s: *const Schema, name: []const u8) ?usize {
        for (s.names.items, 0..) |n, i| if (same(n, name)) return i;
        return null;
    }

    fn add(s: *Schema, arena: Allocator, name: []const u8, t: Type) Allocator.Error!void {
        try s.names.append(arena, name);
        try s.types.append(arena, t);
    }

    /// Those that files do not have come last, or take the place of one with the same name.
    fn addExtras(s: *Schema, arena: Allocator, extras: []const Extra) Allocator.Error!void {
        for (extras) |x| if (s.find(x.name)) |i| {
            s.types.items[i] = x.type;
        } else try s.add(arena, x.name, x.type);
    }
};

/// The table of a FROM item. Subqueries can run more than once, so it is kept.
pub fn read(e: *Engine, item: *const sql.From, where: ?*const Expr) Error!*const Table {
    for (e.files.items) |*f| if (f.item == item and (f.where == null or f.where == where)) return e.viewOf(&f.table);
    const x = &item.file;
    const paths = try expand(e.arena, e.io, e.diag, x.paths);
    const extras = try Extra.find(e, paths, &x.read);
    try e.files.ensureUnusedCapacity(e.gpa, 1);
    const file: plan.File = switch (x.format) {
        .csv => .{ .item = item, .table = try readCsv(e, paths, extras, &x.read) },
        .parquet => try openParquet(e, item, paths, extras, where),
        .json => .{ .item = item, .table = try readJson(e, paths, extras, &x.read) },
        .arrow => .{ .item = item, .table = try readArrow(e, paths, extras, &x.read) },
    };
    e.files.appendAssumeCapacity(file);
    return e.viewOf(&e.files.items[e.files.items.len - 1].table);
}

pub fn emptyTable(gpa: Allocator, names: []const []const u8, types: []const Type) Allocator.Error!Table {
    const columns = try gpa.alloc(table.Column, names.len);
    errdefer gpa.free(columns);
    var done: usize = 0;
    errdefer for (columns[0..done]) |c| gpa.free(c.name);
    for (columns, names, types) |*c, name, t| {
        c.* = .{ .name = try gpa.dupe(u8, name), .type = t };
        done += 1;
    }
    return .{ .name = "", .columns = columns };
}

/// The rows of one file as the table of all needs them.
fn arrange(e: *Engine, t: *const Table, names: []const []const u8, types: []const Type, extras: []const Extra, file: usize) Error!*const Table {
    const b = try e.blockOf(t);
    const nodes = try e.arena.alloc(@import("vector.zig").NodeIndex, names.len);
    for (nodes, names, types) |*node, name, to| {
        const extra = for (extras) |x| {
            if (same(x.name, name)) break x;
        } else null;
        if (extra) |x| {
            node.* = if (x.values[file]) |text| try b.cast(try b.textNode(text), to) else try b.nullNode(to);
        } else node.* = if (t.find(name)) |i| try b.cast(try b.columnNode(0, i), to) else try b.nullNode(to);
    }
    return b.collect(nodes, names);
}

fn sampleOf(e: *Engine, text: *const Text, path: []const u8) Error![]const u8 {
    const sample = try e.arena.alloc(u8, @min(text.source.size(), 1 << 20));
    text.source.read(0, sample) catch return e.diag.fail("{s} could not be read to its end", .{path});
    return sample;
}

/// What a CSV file has, with what the query says about it.
fn detect(e: *Engine, text: *const Text, path: []const u8, wanted: *const sql.Read) Error!csv.Format {
    const sample = try sampleOf(e, text, path);
    const format = try csv.detect(e.arena, sample, sample.len == text.source.size(), wanted) orelse
        return e.diag.fail("the lines of {s} have different numbers of fields. If the delimiter is not one of , | ; or a tab, give it with delim", .{path});
    const names = try e.arena.dupe([]const u8, format.names);
    const types = try e.arena.dupe(Type, format.types);
    if (wanted.columns.len > 0) {
        if (wanted.columns.len != names.len) return e.diag.fail("{s} has {d} columns, and not {d}", .{ path, names.len, wanted.columns.len });
        for (names, types, wanted.columns) |*n, *t, c| {
            n.* = c.name;
            t.* = c.type;
        }
    }
    if (wanted.names.len > names.len) return e.diag.fail("{s} has {d} columns, and not {d}", .{ path, names.len, wanted.names.len });
    @memcpy(names[0..wanted.names.len], wanted.names);
    for (names, 0..) |a, i| for (names[0..i]) |b| if (same(a, b)) return e.diag.fail("the column {s} is there twice", .{a});
    for (wanted.types, 0..) |c, i| {
        const at = if (c.name.len == 0) (if (i < names.len) i else return e.diag.fail("{s} has only {d} columns", .{ path, names.len })) else for (names, 0..) |n, k| {
            if (same(n, c.name)) break k;
        } else return e.diag.fail("{s} has no column {s}", .{ path, c.name });
        types[at] = c.type;
        format.empty[at] = false;
    }
    var result = format;
    result.names = names;
    result.types = types;
    return result;
}

fn openText(e: *Engine, path: []const u8, wanted: *const sql.Read) Error!Text {
    var text = try Text.open(e.gpa, e.io, e.diag, path);
    errdefer text.close(e.gpa, e.io);
    text.skip(wanted.skip) catch return e.diag.fail("{s} could not be read to its end", .{path});
    return text;
}

fn readCsv(e: *Engine, paths: []const []const u8, extras: []const Extra, wanted: *const sql.Read) Error!Table {
    const arena = e.arena;
    const formats = try arena.alloc(csv.Format, paths.len);
    var schema: Schema = .{};
    var empty: std.ArrayList(bool) = .empty;
    // Files are open one at a time, because there can be more than the system allows at once.
    var only: ?Text = null;
    defer if (only) |t| t.close(e.gpa, e.io);
    for (formats, paths, 0..) |*format, path, i| {
        const text = try openText(e, path, wanted);
        if (paths.len == 1) only = text;
        defer if (paths.len > 1) text.close(e.gpa, e.io);
        format.* = try detect(e, &text, path, wanted);
        for (format.names, format.types, format.empty) |name, t, none| if (schema.find(name)) |at| {
            const known = &schema.types.items[at];
            if (none) continue;
            if (empty.items[at]) known.* = t else if (!std.meta.eql(known.*, t)) {
                const numbers = (known.kind == .bigint and t.kind == .double) or (known.kind == .double and t.kind == .bigint);
                known.* = .{ .kind = if (numbers) .double else .varchar };
            }
            empty.items[at] = false;
        } else if (i == 0 or wanted.by_name) {
            try schema.add(arena, name, t);
            try empty.append(arena, none);
        };
        if (!wanted.by_name) for (schema.names.items) |name| {
            for (format.names) |n| {
                if (same(n, name)) break;
            } else return e.diag.fail("{s} has no column {s}, which {s} has. union_by_name = true gives NULL for it", .{ path, name, paths[0] });
        };
    }
    try schema.addExtras(arena, extras);

    var result = try emptyTable(e.gpa, schema.names.items, schema.types.items);
    errdefer result.deinit(e.gpa);
    for (formats, paths, 0..) |format, path, i| {
        const since = e.start();
        const text = only orelse try openText(e, path, wanted);
        defer if (only == null) text.close(e.gpa, e.io);
        const options: csv.Options = .{ .header = format.header, .dialect = format.dialect, .nulls = wanted.nulls, .quoted_nulls = wanted.quoted_nulls, .pool = e.pool };
        const direct = format.names.len == schema.names.items.len and extras.len == 0 and for (format.names, schema.names.items, schema.types.items) |a, b, t| {
            // The loader does not know how to read some types, so their texts are cast.
            if (!same(a, b) or t.isBoxed() or t.isZoned()) break false;
        } else true;
        const before = result.rows;
        if (direct) {
            try load(e.gpa, e.diag, &result, &text.source, options, path, wanted.skip);
        } else {
            const types = try arena.alloc(Type, format.names.len);
            for (types, format.names) |*t, name| t.* = of: {
                for (extras) |x| if (same(x.name, name)) break :of .{ .kind = .varchar };
                const to = if (schema.find(name)) |at| schema.types.items[at] else break :of .{ .kind = .varchar };
                break :of if (to.isBoxed() or to.isZoned()) .{ .kind = .varchar } else to;
            };
            var own = try emptyTable(e.gpa, format.names, types);
            defer own.deinit(e.gpa);
            try load(e.gpa, e.diag, &own, &text.source, options, path, wanted.skip);
            try table.append(e.gpa, &result, try arrange(e, try e.viewOf(&own), schema.names.items, schema.types.items, extras, i));
        }
        e.note(since, "read {d} rows of {s}", .{ result.rows - before, path });
    }
    return result;
}

fn readJson(e: *Engine, paths: []const []const u8, extras: []const Extra, wanted: *const sql.Read) Error!Table {
    const arena = e.arena;
    const since = e.start();
    const o = &wanted.json;
    if (!o.detects and wanted.columns.len == 0) return e.diag.fail("auto_detect = false needs columns", .{});
    var all: json.Collector = .{ .arena = arena, .layout = o.layout, .lenient = o.lenient };
    const texts = try arena.alloc([]const u8, paths.len);
    const ends = try arena.alloc(usize, paths.len);
    for (paths, texts, ends) |path, *text, *end| {
        const from = try Text.open(e.gpa, e.io, e.diag, path);
        defer from.close(e.gpa, e.io);
        const whole = try arena.alloc(u8, from.source.size());
        from.source.read(0, whole) catch return e.diag.fail("{s} could not be read to its end", .{path});
        all.add(whole) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return e.diag.fail("line {d} of {s}: {s}", .{ 1 + std.mem.count(u8, whole[0..all.at], "\n"), path, all.problem }),
        };
        text.* = whole;
        end.* = all.records.items.len;
    }
    const records = all.records.items;
    const rows = records.len;
    if (rows > std.math.maxInt(u32) - 1) return e.diag.fail("the files have more than 4 billion rows, which is not supported yet", .{});

    // The names in the files, which can differ from those of the columns.
    var keys: []const []const u8 = &.{};
    var forms: []const shape.Form = &.{};
    var schema: Schema = .{};
    // Whether the members of a row are its columns, or the row is the only column.
    var spread = true;
    if (wanted.columns.len > 0) {
        const own = try arena.alloc(shape.Form, wanted.columns.len);
        const names = try arena.alloc([]const u8, own.len);
        for (own, names, wanted.columns) |*form, *name, c| {
            form.* = try .of(arena, c.type);
            name.* = c.name;
            try schema.add(arena, c.name, c.type);
        }
        forms = own;
        keys = names;
        spread = o.records orelse (own.len > 1 or for (records) |r| {
            if (r[0] != '{' and r[0] != 'n') break false;
        } else true);
        if (!spread and own.len > 1) return e.diag.fail("records = false needs one column, and not {d}", .{own.len});
    } else {
        var found: shape.Shape = .{};
        var from: usize = 0;
        for (ends[0..@min(ends.len, o.sample_files)]) |end| {
            for (records[from..@min(end, from +| o.sample)]) |r| {
                var at: usize = 0;
                try found.add(arena, o, r, &at, 0);
            }
            from = end;
        }
        var maker: shape.Maker = .{ .arena = arena, .options = o, .zone = e.zone().typeOf() };
        const objects = found.objects > 0 and found.objects + found.nulls == found.count and o.max_depth > 0;
        const members = if (objects and o.records != false) maker.membersOf(&found, 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Misfit => return e.diag.fail("{s}", .{maker.problem}),
        } else null;
        spread = members != null and members.? == .fields;
        if (spread) {
            keys = found.fields.keys();
            forms = members.?.fields;
            for (keys, forms) |key, form| {
                // SQL does not tell a from A.
                var name = key;
                var n: usize = 1;
                while (schema.find(name) != null) : (n += 1) name = try std.fmt.allocPrint(arena, "{s}_{d}", .{ key, n });
                try schema.add(arena, name, form.type);
            }
        } else {
            if (o.records == true) return e.diag.fail("the rows of {s} are not objects that have the same names. records = 'auto' reads them too", .{paths[0]});
            const form = maker.formOf(&found, 0) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Misfit => return e.diag.fail("{s}", .{maker.problem}),
            };
            forms = try arena.dupe(shape.Form, &.{form});
            try schema.add(arena, "json", form.type);
        }
    }

    const own = forms.len;
    const builders = try arena.alloc(Builder, own);
    for (builders, forms) |*b, form| b.* = try .init(arena, form.type, rows);
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    var reader: shape.Reader = .{ .arena = scratch.allocator(), .options = o, .strict = wanted.columns.len == 0 and paths.len <= o.sample_files };
    const cells = try arena.alloc(boxed.Cell, own);
    const seen = try arena.alloc(bool, own);
    for (records, 0..) |record, i| {
        _ = scratch.reset(.retain_capacity);
        readRow(&reader, record, spread, keys, forms, cells, seen) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Misfit => {
                const file = for (ends, 0..) |end, k| {
                    if (i < end) break k;
                } else unreachable;
                const before = texts[file][0 .. @intFromPtr(record.ptr) - @intFromPtr(texts[file].ptr)];
                return e.diag.fail("line {d} of {s}: {s}", .{ 1 + std.mem.count(u8, before, "\n"), paths[file], reader.problem });
            },
        };
        for (builders, cells) |*b, cell| try b.put(arena, record, i, cell);
    }

    var columns: std.ArrayList(table.Column) = .empty;
    for (builders) |*b| try columns.append(arena, try b.finish(arena));
    // Nothing says what the type is, so it is that of a NULL in a table.
    for (schema.types.items) |*t| if (t.isUnknown()) {
        t.* = .{ .kind = .bigint, .bits = 32 };
    };
    try schema.addExtras(arena, extras);
    for (extras) |x| {
        const values = try arena.alloc(?[]const u8, rows);
        var from: usize = 0;
        for (ends, x.values) |to, v| {
            @memset(values[from..to], v);
            from = to;
        }
        const column = try rawColumn(arena, values);
        const at = schema.find(x.name).?;
        if (at < own) columns.items[at] = column else try columns.append(arena, column);
    }
    for (columns.items, schema.names.items) |*c, name| c.name = name;
    const found: Table = .{ .name = "", .columns = columns.items, .rows = rows };
    var result = try emptyTable(e.gpa, schema.names.items, schema.types.items);
    errdefer result.deinit(e.gpa);
    try table.append(e.gpa, &result, try e.convert(&found, schema.types.items, schema.names.items));
    e.note(since, "read {d} rows of {d} files", .{ rows, paths.len });
    return result;
}

/// The values of one row, which is a checked JSON value.
fn readRow(r: *shape.Reader, record: []const u8, spread: bool, keys: []const []const u8, forms: []const shape.Form, cells: []boxed.Cell, seen: []bool) shape.Error!void {
    @memset(cells, .null);
    var at: usize = 0;
    if (!spread) {
        cells[0] = try r.value(&forms[0], record, &at);
        return;
    }
    if (record[0] != '{') {
        if (record[0] == 'n' or r.options.lenient) return;
        return r.refuse(record, "is no object, as the other rows are");
    }
    @memset(seen, false);
    var members: json.Walk = .{ .text = record, .at = &at };
    var hint: usize = 0;
    while (members.next()) {
        const i = try r.place(keys, &hint, members.key);
        if (i != null and !seen[i.?]) {
            seen[i.?] = true;
            cells[i.?] = try r.value(&forms[i.?], record, &at);
            continue;
        }
        if (i != null and !r.options.lenient) return r.refuse(members.key, "is twice in an object");
        at = json.skip(record, at) catch record.len;
    }
}

/// Makes a column of single values.
const Builder = struct {
    type: Type,
    values: []i64,
    /// Of columns whose values are bytes.
    items: [][]const u8,
    valid: ?[]u64 = null,
    min: i64 = std.math.maxInt(i64),
    max: i64 = std.math.minInt(i64),

    fn init(arena: Allocator, t: Type, rows: usize) Allocator.Error!Builder {
        return .{ .type = t, .values = try arena.alloc(i64, rows), .items = try arena.alloc([]const u8, if (t.kind == .varchar) rows else 0) };
    }

    /// Bytes stay as they are if they are a part of `source`, which has to live as long as the column.
    fn put(b: *Builder, arena: Allocator, source: []const u8, i: usize, cell: boxed.Cell) Allocator.Error!void {
        const bytes = b.items.len > 0;
        if (bytes) {
            b.values[i] = @intCast(i);
            b.items[i] = "";
        }
        switch (cell) {
            .null => {
                if (b.valid == null) {
                    b.valid = try arena.alloc(u64, table.bitWords(b.values.len));
                    @memset(b.valid.?, std.math.maxInt(u64));
                }
                table.clearBit(b.valid.?, i);
            },
            .int => |v| {
                b.values[i] = v;
                b.min = @min(b.min, v);
                b.max = @max(b.max, v);
            },
            .bytes => |x| {
                const from = @intFromPtr(source.ptr);
                const ours = @intFromPtr(x.ptr) >= from and @intFromPtr(x.ptr) < from + source.len;
                b.items[i] = if (ours) x else try arena.dupe(u8, x);
            },
        }
    }

    fn finish(b: *Builder, arena: Allocator) Allocator.Error!table.Column {
        const n = b.values.len;
        if (b.type.kind == .varchar) {
            const strings = try arena.create(table.Strings);
            const equal = try arena.create(table.Equal);
            equal.* = .unknown;
            strings.* = .{ .items = b.items, .repeats = equal, .temporary = true };
            return .{ .name = "", .type = b.type, .values = .{ .w64 = b.values }, .max = @intCast(n -| 1), .strings = strings, .valid = b.valid };
        }
        if (b.min > b.max) {
            b.min = 0;
            b.max = 0;
        }
        if (b.valid) |valid| for (b.values, 0..) |*v, i| {
            if (!table.getBit(valid, i)) v.* = b.min;
        };
        return .{ .name = "", .type = b.type, .values = .{ .w64 = b.values }, .min = b.min, .max = b.max, .valid = b.valid };
    }
};

fn readArrow(e: *Engine, paths: []const []const u8, extras: []const Extra, wanted: *const sql.Read) Error!Table {
    const arena = e.arena;
    const since = e.start();
    const loaded = try arena.alloc(arrow.Loaded, paths.len);
    var done: usize = 0;
    defer for (loaded[0..done]) |*l| l.deinit();
    var schema: Schema = .{};
    for (loaded, paths, 0..) |*l, path, i| {
        const file = try Text.open(e.gpa, e.io, e.diag, path);
        defer file.close(e.gpa, e.io);
        l.* = try arrow.read(e.gpa, arena, e.pool, e.diag, file.source, path);
        done += 1;
        for (l.table.columns, 0..) |*c, k| {
            c.type = try inZone(arena, c.type, e.zone().typeOf());
            for (l.table.columns[0..k]) |other| if (same(c.name, other.name)) return e.diag.fail("the column {s} is twice in {s}", .{ c.name, path });
            if (schema.find(c.name)) |at| {
                const known = &schema.types.items[at];
                if (known.isUnknown()) known.* = c.type else if (!c.type.isUnknown() and !known.same(c.type)) known.* = wider(known.*, c.type);
            } else if (i == 0 or wanted.by_name) try schema.add(arena, c.name, c.type);
        }
        if (!wanted.by_name) for (schema.names.items) |name| if (l.table.find(name) == null)
            return e.diag.fail("{s} has no column {s}, which {s} has. union_by_name = true gives NULL for it", .{ path, name, paths[0] });
    }
    // Nothing says what the type is, so it is that of a NULL in a table.
    for (schema.types.items) |*t| if (t.isUnknown()) {
        t.* = .{ .kind = .bigint, .bits = 32 };
    };
    try schema.addExtras(arena, extras);
    var result = try emptyTable(e.gpa, schema.names.items, schema.types.items);
    errdefer result.deinit(e.gpa);
    for (loaded, 0..) |*l, i| try table.append(e.gpa, &result, try arrange(e, &l.table, schema.names.items, schema.types.items, extras, i));
    e.note(since, "read {d} rows of {d} files", .{ result.rows, paths.len });
    return result;
}

/// A type whose times with a zone have the one of the query.
fn inZone(arena: Allocator, t: Type, zone: Type) Allocator.Error!Type {
    if (t.isZoned()) return zone;
    if (t.kind != .varchar) return t;
    const parts = t.parts orelse return t;
    const types = try arena.alloc(Type, parts.types.len);
    for (types, parts.types) |*to, x| to.* = try inZone(arena, x, zone);
    const own = try arena.create(table.Parts);
    own.* = .{ .names = parts.names, .types = types, .zone = parts.zone };
    var result = t;
    result.parts = own;
    return result;
}

fn rawColumn(arena: Allocator, texts: []const ?[]const u8) Allocator.Error!table.Column {
    const items = try arena.alloc([]const u8, texts.len);
    const codes = try arena.alloc(i64, texts.len);
    for (items, codes, texts, 0..) |*item, *code, text, i| {
        item.* = text orelse "";
        code.* = @intCast(i);
    }
    const strings = try arena.create(table.Strings);
    const equal = try arena.create(table.Equal);
    equal.* = .unknown;
    strings.* = .{ .items = items, .repeats = equal, .temporary = true };
    return .{ .name = "", .type = .{ .kind = .varchar }, .values = .{ .w64 = codes }, .max = @intCast(texts.len -| 1), .strings = strings, .valid = try validOf(arena, texts) };
}

fn validOf(arena: Allocator, cells: []const ?[]const u8) Allocator.Error!?[]u64 {
    var valid: ?[]u64 = null;
    for (cells, 0..) |cell, i| if (cell == null) {
        if (valid == null) {
            valid = try arena.alloc(u64, table.bitWords(cells.len));
            @memset(valid.?, std.math.maxInt(u64));
        }
        table.clearBit(valid.?, i);
    };
    return valid;
}

/// Finds out the header and the delimiter of a file that COPY reads into a table.
pub fn formatFor(db: anytype, arena: Allocator, t: *const Table, names: []const []const u8, path: []const u8, how: *sql.Read) Error!void {
    var types: std.ArrayList(Type) = .empty;
    if (names.len == 0) for (t.columns) |c| try types.append(arena, c.type);
    // INSERT will complain about names that do not exist.
    for (names) |name| try types.append(arena, for (t.columns) |c| {
        if (same(c.name, name)) break c.type;
    } else .{ .kind = .varchar });
    const gpa = db.allocator();
    var text = try Text.open(gpa, db.io, &db.diag, path);
    defer text.close(gpa, db.io);
    text.skip(how.skip) catch return db.diag.fail("{s} could not be read to its end", .{path});
    const sample = try arena.alloc(u8, @min(text.source.size(), 1 << 16));
    text.source.read(0, sample) catch return db.diag.fail("{s} could not be read to its end", .{path});
    // The last line of a part may not be complete.
    const end = if (sample.len == text.source.size()) sample.len else 1 + (std.mem.lastIndexOfScalar(u8, sample, '\n') orelse sample.len - 1);
    try csv.formatFor(arena, sample[0..end], types.items, how);
}

/// Adds a CSV file to a table.
pub fn load(gpa: Allocator, diag: *sql.Diagnostic, t: *Table, source: *const csv.Source, options: csv.Options, path: []const u8, skipped: usize) Error!void {
    const d = options.dialect;
    if (std.ascii.isAlphanumeric(d.delimiter) or std.mem.indexOfScalar(u8, "-.\r\n", d.delimiter) != null)
        return diag.fail("this delimiter is not supported", .{});
    if (d.quote == d.delimiter or d.escape == d.delimiter) return diag.fail("the delimiter must differ from quote and escape", .{});
    if (d.quote == '\r' or d.escape == '\r') return diag.fail("this quote is not supported", .{});
    var bad: csv.BadRow = .{};
    csv.append(gpa, t, source.*, options, &bad) catch |e| switch (e) {
        error.BadValue => return if (path.len > 0)
            diag.fail("line {d} of {s}: no valid value for {s}, or too many fields", .{ bad.line + skipped, path, bad.column })
        else
            diag.fail("line {d}: no valid value for {s}, or too many fields", .{ bad.line + skipped, bad.column }),
        error.ReadFailed => return diag.fail("the file could not be read to its end", .{}),
        error.OutOfMemory => return error.OutOfMemory,
        error.Quoted => unreachable, // the loader handles it
    };
}

/// Only the footers are read now, and each column once something needs it.
fn openParquet(e: *Engine, item: *const sql.From, paths: []const []const u8, extras: []const Extra, where: ?*const Expr) Error!plan.File {
    const arena = e.arena;
    const wanted = &item.file.read;
    const files = try e.gpa.alloc(*parquet.File, paths.len);
    var done: usize = 0;
    errdefer {
        for (files[0..done]) |f| f.close();
        e.gpa.free(files);
    }
    var schema: Schema = .{};
    var rows: usize = 0;
    for (files, paths) |*to, path| {
        const since = e.start();
        const opened = try OpenFile.open(e.io, e.diag, path);
        to.* = try parquet.File.open(e.gpa, opened.source, path, e.diag);
        done += 1;
        const all = to.*.rows;
        // Rows are only counted right if all are there.
        if (where) |w| if (item.file.columns.len == 0 and !wanted.row_number) try leaveOut(e, to.*, item.file.alias, w);
        if (to.*.rows < all) e.note(since, "{d} of the {d} rows of {s} are in groups that cannot match", .{ all - to.*.rows, all, path });
        rows += to.*.rows;
        if (rows > std.math.maxInt(u32) - 1) return e.diag.fail("the files have more than 4 billion rows, which is not supported yet", .{});
        e.note(since, "opened {s} with {d} rows", .{ path, to.*.rows });
    }
    if (paths.len == 1 and extras.len == 0) return .{ .item = item, .where = where, .table = try files[0].makeTable(e.gpa), .parquet = files };

    const keep = files[0].arena.allocator();
    for (files, 0..) |f, i| {
        for (f.columns) |*c| {
            const own = c.node.type;
            const at = schema.find(c.name) orelse {
                if (i == 0 or wanted.by_name) try schema.add(arena, c.name, own);
                continue;
            };
            const known = &schema.types.items[at];
            // The first file says what the types are, unless all count the same.
            if (!wanted.by_name or known.same(own)) continue;
            const both = if (known.isBoxed() or own.isBoxed()) try boxed.common(arena, known.*, own) else null;
            known.* = both orelse wider(known.*, own);
        }
        if (!wanted.by_name) for (schema.names.items) |name| {
            _ = f.find(name) orelse return e.diag.fail("{s} has no column {s}, which {s} has. union_by_name = true gives NULL for it", .{ paths[i], name, paths[0] });
        };
    }
    try schema.addExtras(arena, extras);
    var result = try emptyTable(e.gpa, schema.names.items, schema.types.items);
    errdefer result.deinit(e.gpa);
    result.rows = rows;
    for (result.columns) |*c| {
        const extra: ?*const Extra = for (extras) |*x| {
            if (same(x.name, c.name)) break x;
        } else null;
        if (extra == null) {
            const parts = try keep.alloc(?u32, files.len);
            for (parts, files) |*p, f| p.* = f.find(c.name);
            c.parquet = .{ .file = files[0], .leaf = 0, .files = files, .leaves = parts };
            continue;
        }
        var whole = try emptyTable(e.gpa, &.{c.name}, &.{c.type});
        defer whole.deinit(e.gpa);
        for (files, 0..) |f, i| try table.append(e.gpa, &whole, if (extra.?.numbers) try numbersOf(arena, c.name, f.rows) else try arrange(e, &.{ .name = "", .columns = &.{}, .rows = f.rows }, &.{c.name}, &.{c.type}, extra.?[0..1], i));
        std.mem.swap(table.Column, c, &whole.columns[0]);
    }
    return .{ .item = item, .where = where, .table = result, .parquet = files };
}

/// 0, 1, 2 and so on.
fn numbersOf(arena: Allocator, name: []const u8, rows: usize) Allocator.Error!*const Table {
    const t = try arena.create(Table);
    t.* = .{ .name = "", .columns = try arena.alloc(table.Column, 1), .rows = rows };
    const c = &t.columns[0];
    c.* = .{ .name = name, .type = .{ .kind = .bigint } };
    if (rows == 0) return t;
    c.min = 0;
    c.max = @intCast(rows - 1);
    c.values = try .alloc(arena, rows, c.min, c.max);
    switch (c.values) {
        inline else => |items| for (items, 0..) |*v, i| {
            v.* = @intCast(i);
        },
    }
    return t;
}

/// The groups of a stored table that a query needs.
const Groups = struct {
    view: *const table.Table,
    first: usize,
    end: usize,

    fn find(g: *const Groups, name: []const u8) ?u32 {
        for (g.view.columns, 0..) |c, i| if (same(c.name, name)) return switch (c.type.kind) {
            .bigint, .decimal, .date, .timestamp, .time => @intCast(i),
            else => null,
        };
        return null;
    }

    fn typeOf(g: *const Groups, i: u32) Type {
        return g.view.columns[i].type;
    }

    /// Drops groups at both ends. Those between them stay, so that what is left is one piece.
    fn keep(g: *Groups, i: u32, min: ?i64, max: ?i64) void {
        const saved = &g.view.columns[i].saved;
        while (g.first < g.end and isOutside(saved.rangeOf(g.view.rows, g.first), min, max)) g.first += 1;
        while (g.first < g.end and isOutside(saved.rangeOf(g.view.rows, g.end - 1), min, max)) g.end -= 1;
    }

    fn isOutside(range: ?[2]i64, min: ?i64, max: ?i64) bool {
        const r = range orelse return false;
        return (min != null and r[1] < min.?) or (max != null and r[0] > max.?);
    }
};

/// The part of a stored table, as `viewOf` gives it, outside of which a condition is never true.
pub fn narrow(e: *Engine, view: *const table.Table, alias: []const u8, where: *const Expr) Error!*const table.Table {
    const size = storage.group_rows;
    if (view.rows <= size or e.window != null) return view;
    // What a query has made knows nothing of its groups.
    for (view.columns) |c| {
        if (c.saved.segments.items.len > 0) break;
    } else return view;
    const all = (view.rows + size - 1) / size;
    var groups: Groups = .{ .view = view, .first = 0, .end = all };
    try leaveOut(e, &groups, alias, where);
    if (groups.end - groups.first == all) return view;
    const first = groups.first * size;
    return partOf(e, view, first, @min(groups.end * size, view.rows) -| first);
}

/// Some rows of a view, from the beginning of a group on.
pub fn partOf(e: *Engine, view: *const table.Table, first: usize, rows: usize) Error!*const table.Table {
    const part = try e.arena.create(table.Table);
    part.* = view.*;
    part.rows = rows;
    part.columns = try e.arena.dupe(table.Column, view.columns);
    for (part.columns) |*c| {
        if (c.base == null) c.cut(if (rows == 0) 0 else first, rows, view.rows) else c.window = .{ .first = first, .all = view.rows };
    }
    return part;
}

/// Drops groups of rows for which a condition cannot be true, by their ranges.
fn leaveOut(e: *Engine, f: anytype, alias: []const u8, where: *const Expr) Error!void {
    switch (where.*) {
        .binary => |x| {
            if (x.op == .@"and") {
                try leaveOut(e, f, alias, x.left);
                return leaveOut(e, f, alias, x.right);
            }
            const swapped = x.left.* != .column;
            const column = if (swapped) x.right else x.left;
            const other = if (swapped) x.left else x.right;
            const leaf = leafOf(f, alias, column) orelse return;
            switch (x.op) {
                .eq, .lt, .le, .gt, .ge => {},
                else => return,
            }
            const low = x.op == .eq or (x.op == .gt or x.op == .ge) != swapped;
            const high = x.op == .eq or (x.op == .lt or x.op == .le) != swapped;
            const v = try limitOf(e, other, f.typeOf(leaf)) orelse return;
            f.keep(leaf, if (low) v[0] else null, if (high) v[1] else null);
        },
        .between => |x| {
            const leaf = leafOf(f, alias, x.value) orelse return;
            const t = f.typeOf(leaf);
            if (try limitOf(e, x.low, t)) |v| f.keep(leaf, v[0], null);
            if (try limitOf(e, x.high, t)) |v| f.keep(leaf, null, v[1]);
        },
        else => {},
    }
}

fn leafOf(f: anytype, alias: []const u8, e: *const Expr) ?u32 {
    if (e.* != .column) return null;
    if (e.column.table) |t| if (!same(t, alias)) return null;
    return f.find(e.column.name);
}

/// A constant as the type of a column has it. Between two values of that type, both are given.
fn limitOf(e: *Engine, x: *const Expr, to: Type) Error!?[2]i64 {
    if (!isConstant(x)) return null;
    const b = try e.arena.create(plan.Block);
    b.* = .{ .e = e, .names = null };
    // If it has an error, the query will say so later, or never needs it.
    const saved = e.diag.*;
    const node = b.value(x) catch |err| {
        e.diag.* = saved;
        return if (err == error.OutOfMemory) err else null;
    };
    const v = b.constantOf(node) orelse return null;
    const from = b.at(node).type;
    const number = struct {
        fn f(t: Type) bool {
            return t.kind == .bigint or t.kind == .decimal;
        }
    }.f;
    if (number(from) and number(to)) {
        if (to.scale >= from.scale) {
            const exact = std.math.mul(i64, v, table.pow10(to.scale - from.scale)) catch return null;
            return .{ exact, exact };
        }
        const unit = table.pow10(from.scale - to.scale);
        return .{ @divFloor(v, unit), std.math.divCeil(i64, v, unit) catch return null };
    }
    if (from.kind == to.kind and (to.kind == .date or to.kind == .timestamp)) return .{ v, v };
    if (from.kind == .date and to.kind == .timestamp) {
        const exact = std.math.mul(i64, v, table.day_micros) catch return null;
        return .{ exact, exact };
    }
    return null;
}

fn isConstant(e: *const Expr) bool {
    return switch (e.*) {
        .number, .date, .timestamp, .interval => true,
        .binary => |x| isConstant(x.left) and isConstant(x.right),
        .cast => |x| x.value.* == .string or isConstant(x.value),
        else => false,
    };
}

/// parquet_schema and parquet_metadata.
pub fn describe(e: *Engine, schema: bool, path: []const u8) Error!*const Table {
    const names: []const []const u8 = if (schema)
        &.{ "file_name", "name", "type", "type_length", "repetition_type", "num_children", "converted_type", "scale", "precision" }
    else
        &.{ "file_name", "row_group_id", "row_group_num_rows", "row_group_num_columns", "column_id", "num_values", "path_in_schema", "type", "stats_min", "stats_max", "stats_null_count", "compression", "total_compressed_size", "total_uncompressed_size" };
    const numbers: []const []const u8 = &.{ "num_children", "scale", "precision", "row_group_id", "row_group_num_rows", "row_group_num_columns", "column_id", "num_values", "stats_null_count", "total_compressed_size", "total_uncompressed_size" };
    var rows: std.ArrayList([]const ?[]const u8) = .empty;
    for (try expand(e.arena, e.io, e.diag, &.{path})) |one| {
        const opened = try OpenFile.open(e.io, e.diag, one);
        const f = try parquet.File.open(e.gpa, opened.source, one, e.diag);
        defer f.close();
        for (if (schema) try f.schemaRows(e.arena) else try f.chunkRows(e.arena)) |row| {
            const own = try e.arena.alloc(?[]const u8, row.len);
            // Names are part of the file, which closes now.
            for (own, row) |*to, text| to.* = if (text) |x| try e.arena.dupe(u8, x) else null;
            try rows.append(e.arena, own);
        }
    }
    const texts = try e.optionalTexts(names, rows.items);
    const types = try e.arena.alloc(Type, names.len);
    for (types, names) |*t, name| t.* = .{ .kind = for (numbers) |n| {
        if (std.mem.eql(u8, n, name)) break .bigint;
    } else .varchar };
    return e.convert(texts, types, names);
}

/// Whole files, each as one row. Files that are not there give none, as in DuckDB.
pub fn contents(e: *Engine, item: *const sql.From, text: bool) Error!*const Table {
    const arena = e.arena;
    var paths: std.ArrayList([]const u8) = .empty;
    var stats: std.ArrayList(Io.File.Stat) = .empty;
    var all: std.ArrayList([]const u8) = .empty;
    for (item.file.paths) |pattern| try expandOne(arena, e.io, pattern, &all);
    for (all.items) |path| {
        const stat = Io.Dir.cwd().statFile(e.io, path, .{}) catch continue;
        if (stat.kind == .directory) continue;
        try paths.append(arena, path);
        try stats.append(arena, stat);
    }
    const names = [_][]const u8{ "filename", "content", "size", "last_modified" };
    const types = [_]Type{ .{ .kind = .varchar }, .{ .kind = .varchar, .form = if (text) .text else .blob }, .{ .kind = .bigint }, e.zone().typeOf() };
    var columns: [names.len]Builder = undefined;
    for (&columns, types) |*c, t| c.* = try .init(arena, t, paths.items.len);
    for (paths.items, stats.items, 0..) |path, stat, i| {
        const opened = try OpenFile.open(e.io, e.diag, path);
        defer opened.file.close(e.io);
        const content = try arena.alloc(u8, opened.source.size());
        opened.source.read(0, content) catch return e.diag.fail("{s} could not be read to its end", .{path});
        if (text and !std.unicode.utf8ValidateSlice(content)) return e.diag.fail("{s} is not UTF-8. read_blob reads any file", .{path});
        const cells = [_]boxed.Cell{ .{ .bytes = path }, .{ .bytes = content }, .{ .int = @intCast(content.len) }, .{ .int = @intCast(@divFloor(stat.mtime.nanoseconds, 1000)) } };
        for (&columns, cells) |*c, cell| try c.put(arena, if (cell == .bytes) cell.bytes else "", i, cell);
    }
    return tableOf(arena, &names, &columns);
}

fn tableOf(arena: Allocator, names: []const []const u8, builders: []Builder) Allocator.Error!*const Table {
    const result = try arena.create(Table);
    result.* = .{ .name = "", .columns = try arena.alloc(table.Column, names.len), .rows = builders[0].values.len };
    for (result.columns, builders, names) |*to, *b, name| {
        to.* = try b.finish(arena);
        to.name = name;
    }
    return result;
}

/// What `detect` finds out about a CSV file, as one row, with a query that says all of it.
pub fn sniff(e: *Engine, item: *const sql.From) Error!*const Table {
    const arena = e.arena;
    const wanted = &item.file.read;
    const path = (try expand(arena, e.io, e.diag, item.file.paths))[0];
    const text = try openText(e, path, wanted);
    defer text.close(e.gpa, e.io);
    const format = try detect(e, &text, path, wanted);
    const sample = try sampleOf(e, &text, path);
    const line = std.mem.indexOfScalar(u8, sample, '\n') orelse 0;
    const new_line = if (line > 0 and sample[line - 1] == '\r') "\\r\\n" else "\\n";
    const quote: []const u8 = if ((wanted.quote orelse csv.no_quote) != csv.no_quote or format.quoted) try arena.dupe(u8, &.{format.dialect.quote}) else "";
    const escape: []const u8 = if ((wanted.escape orelse csv.no_quote) != csv.no_quote or format.escaped) try arena.dupe(u8, &.{format.dialect.escape}) else "";

    var given: Io.Writer.Allocating = .init(arena);
    var query: Io.Writer.Allocating = .init(arena);
    var list: std.ArrayList(u8) = .empty;
    const pair = try lists.recordOf(arena, &.{ "name", "type" }, &.{ .{ .kind = .varchar }, .{ .kind = .varchar } });
    describeFormat(arena, wanted, &format, path, quote, escape, new_line, &given.writer, &query.writer) catch return error.OutOfMemory;
    for (format.names, format.types) |name, t| {
        var own: std.ArrayList(u8) = .empty;
        try boxed.append(arena, &own, .{ .kind = .varchar }, .{ .bytes = name });
        try boxed.append(arena, &own, .{ .kind = .varchar }, .{ .bytes = try t.name(arena) });
        try boxed.append(arena, &list, pair, .{ .bytes = own.items });
    }
    try boxed.finish(arena, &list);
    const dates = hasDate(format.types);

    const none = "(empty)";
    const names = [_][]const u8{ "Delimiter", "Quote", "Escape", "NewLineDelimiter", "Comment", "SkipRows", "HasHeader", "Columns", "DateFormat", "TimestampFormat", "UserArguments", "Prompt" };
    const cells = [names.len]boxed.Cell{
        .{ .bytes = try arena.dupe(u8, &.{format.dialect.delimiter}) },
        .{ .bytes = if (quote.len > 0) quote else none },
        .{ .bytes = if (escape.len > 0) escape else none },
        .{ .bytes = new_line },
        .{ .bytes = none },
        .{ .int = @intCast(wanted.skip) },
        .{ .int = @intFromBool(format.header) },
        .{ .bytes = list.items },
        if (dates) .{ .bytes = "%Y-%m-%d" } else .null,
        .null,
        if (given.written().len > 0) .{ .bytes = given.written() } else .null,
        .{ .bytes = query.written() },
    };
    var columns: [names.len]Builder = undefined;
    for (&columns, cells, 0..) |*c, cell, i| {
        c.* = try .init(arena, switch (i) {
            5 => .{ .kind = .bigint, .bits = 65 },
            6 => .{ .kind = .boolean },
            7 => try lists.listOf(arena, pair),
            else => .{ .kind = .varchar },
        }, 1);
        try c.put(arena, "", 0, cell);
    }
    return tableOf(arena, &names, &columns);
}

fn hasDate(types: []const Type) bool {
    for (types) |t| if (t.kind == .date) return true;
    return false;
}

fn describeFormat(arena: Allocator, wanted: *const sql.Read, format: *const csv.Format, path: []const u8, quote: []const u8, escape: []const u8, new_line: []const u8, given: *Io.Writer, w: *Io.Writer) !void {
    // In the order of the alphabet, as in DuckDB.
    if (wanted.all_varchar) try given.writeAll("all_varchar=true, ");
    if (wanted.delimiter != null) try given.print("delim={s}, ", .{try quoted(arena, &.{format.dialect.delimiter})});
    if (wanted.escape != null) try given.print("escape={s}, ", .{try quoted(arena, escape)});
    if (wanted.header) |h| try given.print("header={}, ", .{h});
    if (wanted.nulls.len != 1 or wanted.nulls[0].len > 0) {
        try given.writeAll("nullstr=");
        if (wanted.nulls.len != 1) try given.writeByte('[');
        for (wanted.nulls, 0..) |text, i| try given.print("{s}{s}", .{ if (i > 0) ", " else "", try quoted(arena, text) });
        if (wanted.nulls.len != 1) try given.writeByte(']');
        try given.writeAll(", ");
    }
    if (wanted.quote != null) try given.print("quote={s}, ", .{try quoted(arena, quote)});
    if (wanted.skip > 0) try given.print("skip={d}, ", .{wanted.skip});
    given.end -|= 2; // it is all in memory

    try w.print("FROM read_csv({s}, auto_detect=false", .{try quoted(arena, path)});
    if (wanted.delimiter == null) try w.print(", delim={s}", .{try quoted(arena, &.{format.dialect.delimiter})});
    if (wanted.quote == null) try w.print(", quote={s}", .{try quoted(arena, quote)});
    if (wanted.escape == null) try w.print(", escape={s}", .{try quoted(arena, escape)});
    try w.print(", new_line='{s}'", .{new_line});
    if (wanted.skip == 0) try w.writeAll(", skip=0");
    try w.writeAll(", comment=''");
    if (wanted.header == null) try w.print(", header={}", .{format.header});
    try w.writeAll(", columns={");
    for (format.names, format.types, 0..) |name, t, i| try w.print("{s}{s}: {s}", .{ if (i > 0) ", " else "", try quoted(arena, name), try quoted(arena, try t.name(arena)) });
    try w.writeByte('}');
    if (hasDate(format.types)) try w.writeAll(", dateformat='%Y-%m-%d'");
    if (given.end > 0) try w.print(", {s}", .{given.buffered()});
    try w.writeAll(");");
}

/// Text as SQL has it.
fn quoted(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "'{s}'", .{try std.mem.replaceOwned(u8, arena, text, "'", "''")});
}

fn wider(a: Type, b: Type) Type {
    const text: Type = .{ .kind = .varchar };
    if (a.kind == b.kind and a.kind == .bigint) return .{ .kind = .bigint, .bits = if (a.isUnsigned() == b.isUnsigned()) @max(a.bits, b.bits) else 64 };
    const whole = struct {
        /// Digits before the point.
        fn digits(t: Type) u8 {
            return if (t.kind == .decimal) t.precision - t.scale else switch (t.bits) {
                8, 9 => 3,
                16, 17 => 5,
                32, 33 => 10,
                else => 19,
            };
        }
    }.digits;
    const numbers = (a.kind == .bigint or a.kind == .decimal or a.kind == .double) and (b.kind == .bigint or b.kind == .decimal or b.kind == .double);
    if (numbers) {
        const scale = @max(a.scale, b.scale);
        if (a.kind == .double or b.kind == .double or @max(whole(a), whole(b)) + scale > 18) return .{ .kind = .double };
        return .{ .kind = .decimal, .scale = scale, .precision = @max(whole(a), whole(b)) + scale };
    }
    if (a.isZoned() and (b.kind == .date or b.kind == .timestamp)) return a;
    if (b.isZoned() and (a.kind == .date or a.kind == .timestamp)) return b;
    const times = (a.kind == .date or a.kind == .timestamp) and (b.kind == .date or b.kind == .timestamp);
    return if (times) .{ .kind = .timestamp } else text;
}

/// Reads a column that several Parquet files have a part of.
pub fn loadColumn(e: *Engine, c: *table.Column) Error!void {
    const from = c.parquet.?;
    var whole = try emptyTable(e.gpa, &.{c.name}, &.{c.type});
    defer whole.deinit(e.gpa);
    const names = [_][]const u8{c.name};
    const types = [_]Type{c.type};
    for (from.files, from.leaves) |f, leaf| {
        if (f.rows == 0) continue;
        const i = leaf orelse {
            try table.append(e.gpa, &whole, try arrange(e, &.{ .name = "", .columns = &.{}, .rows = f.rows }, &names, &types, &.{}, 0));
            continue;
        };
        var one = try emptyTable(e.gpa, &names, &.{f.typeOf(i)});
        defer one.deinit(e.gpa);
        try f.load(&one.columns[0], i, e.pool, e.diag);
        one.rows = f.rows;
        try table.append(e.gpa, &whole, try arrange(e, try e.viewOf(&one), &names, &types, &.{}, 0));
    }
    std.mem.swap(table.Column, c, &whole.columns[0]);
    std.mem.swap([]const u8, &c.name, &whole.columns[0].name);
}

const testing = std.testing;

test "damaged gzip data does not crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const good = try @import("compress.zig").compress(arena.allocator(), .gzip, "a,b\n1,2\n" ** 50);
    const two = try std.mem.concat(arena.allocator(), u8, &.{ good, good });
    const text = try gunzip(testing.allocator, two);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("a,b\n1,2\n" ** 100, text);
    try testing.expectError(error.Damaged, gunzip(testing.allocator, good[0 .. good.len - 3]));
    var random: std.Random.DefaultPrng = .init(4);
    const r = random.random();
    for (0..500) |_| {
        const bad = try arena.allocator().dupe(u8, two);
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
        testing.allocator.free(gunzip(testing.allocator, bad) catch continue);
    }
}

fn copyBothWays(gpa: Allocator, folder: []const u8) !void {
    const Database = @import("root.zig").Database;
    var db: Database = .{ .gpa = gpa, .io = testing.io, .threads = 1 };
    defer db.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try std.mem.replaceOwned(u8, arena,
        \\CREATE TABLE t (k INTEGER, s VARCHAR);
        \\INSERT INTO t VALUES (1, 'a'), (2, NULL), (2, 'c');
        \\COPY t TO '@/t.csv.gz' (OVERWRITE_OR_IGNORE);
        \\COPY t TO '@/t.parquet';
        \\COPY t TO '@/parts' (FORMAT csv, PARTITION_BY (k), OVERWRITE_OR_IGNORE);
        \\COPY t FROM '@/t.csv.gz';
        \\SELECT count(*) FROM t;
        \\SELECT s FROM '@/t.parquet' WHERE k > 1;
        \\SELECT k, s, filename FROM read_csv('@/parts/*/*.csv', filename = true);
        \\COPY t TO '@/t.arrow' (COMPRESSION zstd);
        \\SELECT k, s, filename FROM read_arrow(['@/t.arrow', '@/t.arrow'], filename = true);
        \\COPY t TO '@/t.json';
        \\SELECT k, s, '{"a": [1, 2]}' ->> '$.a[0]' FROM '@/t.json';
        \\SELECT * EXCLUDE (s) FROM read_parquet(['@/t.parquet', '@/t.parquet'], file_row_number = true) WHERE file_row_number > 0;
        \\SELECT s FROM read_json('@/t.json', columns = {'s': 'VARCHAR', 'x': 'DATE'}, filename = true);
        \\COPY (SELECT k, {'a': [k, NULL], 'b': MAP {'x': s}} AS o FROM t) TO '@/n.arrow';
        \\SELECT o.a[1], o.b FROM '@/n.arrow';
        \\COPY (SELECT k, {'a': [k, NULL], 'b': s} AS o, DATE '2024-01-01' AS d FROM t) TO '@/n.json';
        \\SELECT o.a[1], o.b, d FROM read_json('@/n.json', sample_size = 1, ignore_errors = true);
        \\SELECT json FROM read_json('@/n.json', maximum_depth = 0);
        \\SELECT o->>'b' AS b FROM '@/n.json';
        \\COPY t TO '@/q.csv' (QUOTE '''', ESCAPE '\', FORCE_QUOTE *, NULLSTR 'nil');
        \\SELECT k, s FROM read_csv('@/q.csv', quote = '''', nullstr = 'nil', types = {'k': 'HUGEINT'});
        \\SELECT * FROM sniff_csv('@/q.csv', nullstr = 'nil');
        \\SELECT content, size FROM read_text('@/q.*');
        \\SELECT content, last_modified FROM read_blob(['@/t.csv.gz', '@/none']);
        \\COPY t TO '@/parts' (FORMAT csv, PARTITION_BY (k), OVERWRITE);
        \\EXPLAIN SELECT k, count(*) FROM t GROUP BY k ORDER BY k;
        \\EXPORT DATABASE '@/all' (FORMAT parquet);
        \\DROP TABLE t;
        \\IMPORT DATABASE '@/all';
        \\SELECT count(*) FROM t;
    , "@", folder);
    var p = try db.parser(arena, text);
    var last: ?i64 = null;
    while (p.next() catch |e| return told(&db, e)) |statement| {
        const result = db.execute(arena, statement) catch |e| return told(&db, e);
        if (result) |r| if (r.table.columns.len == 1 and r.table.rows == 1 and r.table.columns[0].type.kind == .bigint) {
            last = switch (r.table.columns[0].values) {
                inline else => |items| items[0],
            };
        };
    }
    try testing.expectEqual(6, last);
}

fn told(db: anytype, e: anyerror) anyerror {
    if (e == error.Sql) std.debug.print("{s}\n", .{db.diag.message});
    return e;
}

test "files in both directions, also when memory runs out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [200]u8 = undefined;
    const folder = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try copyBothWays(testing.allocator, folder);
    // Each run does everything up to the failure, so only some of them are tried.
    var at: usize = 0;
    while (at < 4000) : (at += 1 + at / 25) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at });
        copyBothWays(failing.allocator(), folder) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        if (!failing.has_induced_failure) break;
    }
}
