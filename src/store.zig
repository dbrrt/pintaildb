//! A database in one file.
//!
//! The file consists of blocks. The first two hold the same header, which says where the catalog
//! is. The catalog lists the tables, and for each column its segments: the values of up to
//! `group_rows` rows, or some of its strings. Tables and columns also have a list of properties,
//! such as a DEFAULT or a key, and after the tables come views, macros and so on. All of these
//! expressions and queries are SQL. Nothing that the header leads to is ever overwritten.
//! A statement writes what it changed to free blocks, then a new catalog, and then the headers, one
//! after the other. So if it is interrupted, the file still has all of the old or all of the new
//! content. What is free is not written down: it is what the catalog does not use.
//!
//! A small change does not wait for the disk twice. Only one header is written, together with all
//! that it leads to, and it has a list of these pieces with their checksums. If one of them did not
//! get to the disk, the other header still leads to the content before. When the file is closed, the
//! other header is written too.
//!
//! Whatever leads to a piece of the file also has its checksum. Even so, nothing here trusts what
//! it reads, since a file can come from anywhere.
const std = @import("std");
const builtin = @import("builtin");
const sql = @import("sql.zig");
const table = @import("table.zig");
const define = @import("define.zig");
const Pool = @import("pool.zig").Pool;
const packing = @import("pack.zig");
const symbol = @import("symbol.zig");
const Allocator = std.mem.Allocator;
const Column = table.Column;
const Table = table.Table;
const Diagnostic = sql.Diagnostic;
const Error = sql.Error;

const magic = "scaupdb\n";
/// Goes up with every change of the format.
const version = 6;
/// The oldest one that can still be read. It has no types with a form. Up to 4, strings are not
/// compressed. Up to 5, there are only tables, whose only rule is NOT NULL.
const oldest = 2;
const block_size = 4096;
/// A multiple of 64, so that a segment starts with a whole word of `valid`.
pub const group_rows = 1 << 17;
/// A segment of strings ends when it has this many strings, or bytes.
const text_count = 1 << 16;
const text_bytes = 1 << 20;
/// With more strings than this, a column no longer notes that they all differ.
const many_texts = if (builtin.is_test) 1 << 12 else 1 << 18;
/// Less text than this stays as it is.
const least_compressed = 4096;
const max_rows = std.math.maxInt(u32) - 1;
/// A change with more bytes than this waits until they are on the disk before it writes a header.
const small_change = 1 << 20;

/// The values of a group of rows.
pub const Segment = struct {
    /// 0 if the file does not have the current values.
    rows: u32 = 0,
    /// Bytes of the packed values. 0 if all are `min`.
    bytes: u32 = 0,
    /// Whether one bit for each row follows the values.
    nulls: bool = false,
    /// The range without what is behind NULL.
    min: i64 = 0,
    max: i64 = 0,
    block: u64 = 0,
    hash: u64 = 0,

    fn size(s: Segment) u64 {
        return s.bytes + if (s.nulls) table.bitWords(s.rows) * 8 else 0;
    }
};

/// Some strings: the length of each, packed, and then all of the text.
pub const TextSegment = struct {
    count: u32,
    bytes: u32,
    /// What the text takes in the file. If that is less than `bytes`, it is compressed.
    stored: u32 = 0,
    lengths: u32 = 0,
    block: u64 = 0,
    hash: u64 = 0,

    fn size(s: TextSegment) u64 {
        return @as(u64, s.lengths) + s.stored;
    }

    fn isFull(s: TextSegment) bool {
        return s.count >= text_count or s.bytes >= text_bytes;
    }
};

/// What the file has of a column.
pub const Saved = struct {
    /// Set while the values are only in the file.
    from: ?*Store = null,
    segments: std.ArrayList(Segment) = .empty,
    texts: std.ArrayList(TextSegment) = .empty,
    /// Whether the strings may repeat, for a column that is not loaded.
    plain: bool = false,
    /// How many segments queries have read that needed only some of them.
    partly: usize = 0,

    /// Between which values those of a group are, in a table with so many rows, or null if that is
    /// not known, such as after rows were added to it.
    pub fn rangeOf(s: *const Saved, rows: usize, group: usize) ?[2]i64 {
        if (group >= s.segments.items.len) return null;
        const x = s.segments.items[group];
        return if (x.rows != rowsIn(rows, group)) null else .{ x.min, x.max };
    }

    pub fn deinit(s: *Saved, gpa: Allocator) void {
        s.segments.deinit(gpa);
        s.texts.deinit(gpa);
    }

    /// The value of this row is another one now.
    pub fn touch(s: *Saved, row: usize) void {
        if (row / group_rows < s.segments.items.len) s.segments.items[row / group_rows].rows = 0;
    }

    /// All values from this row on are others now.
    pub fn touchFrom(s: *Saved, row: usize) void {
        s.segments.shrinkRetainingCapacity(@min(s.segments.items.len, row / group_rows));
    }
};

const Extent = struct {
    block: u64,
    count: u64,

    fn before(_: void, a: Extent, b: Extent) bool {
        return a.block < b.block;
    }
};

/// Something that was written with a header, and that may not have got to the disk with it.
const Piece = struct { block: u64, size: u64, hash: u64 };

const Header = struct {
    generation: u64,
    block: u64,
    size: u64,
    hash: u64,
    version: u32 = version,
    pieces: Pieces = .{},

    const Pieces = struct {
        items: [(block_size - 8 - 64) / 24]Piece = undefined,
        count: usize = 0,
    };

    fn write(h: Header, to: *[block_size]u8) void {
        @memset(to, 0);
        @memcpy(to[0..8], magic);
        std.mem.writeInt(u32, to[8..12], version, .little);
        std.mem.writeInt(u32, to[12..16], block_size, .little);
        inline for (.{ h.generation, h.block, h.size, h.hash }, 0..) |v, i| std.mem.writeInt(u64, to[16 + i * 8 ..][0..8], v, .little);
        std.mem.writeInt(u64, to[48..56], std.hash.Wyhash.hash(0, to[0..48]), .little);
        if (h.pieces.count == 0) return;
        std.mem.writeInt(u64, to[56..64], h.pieces.count, .little);
        for (h.pieces.items[0..h.pieces.count], 0..) |p, i| {
            inline for (.{ p.block, p.size, p.hash }, 0..) |v, k| std.mem.writeInt(u64, to[64 + i * 24 + k * 8 ..][0..8], v, .little);
        }
        std.mem.writeInt(u64, to[block_size - 8 ..], std.hash.Wyhash.hash(h.generation, to[0 .. block_size - 8]), .little);
    }

    fn read(from: *const [block_size]u8) error{ Damaged, Version }!Header {
        if (!std.mem.eql(u8, from[0..8], magic)) return error.Damaged;
        if (std.mem.readInt(u64, from[48..56], .little) != std.hash.Wyhash.hash(0, from[0..48])) return error.Damaged;
        const own = std.mem.readInt(u32, from[8..12], .little);
        if (own < oldest or own > version or std.mem.readInt(u32, from[12..16], .little) != block_size) return error.Version;
        var h: Header = undefined;
        h.version = own;
        h.pieces = .{};
        inline for (.{ "generation", "block", "size", "hash" }, 0..) |name, i| @field(h, name) = std.mem.readInt(u64, from[16 + i * 8 ..][0..8], .little);
        if (std.mem.allEqual(u8, from[56..], 0)) return h;
        const count = std.mem.readInt(u64, from[56..64], .little);
        if (count > h.pieces.items.len or std.mem.readInt(u64, from[block_size - 8 ..], .little) != std.hash.Wyhash.hash(h.generation, from[0 .. block_size - 8])) return error.Damaged;
        h.pieces.count = @intCast(count);
        for (h.pieces.items[0..h.pieces.count], 0..) |*p, i| {
            inline for (.{ "block", "size", "hash" }, 0..) |name, k| @field(p, name) = std.mem.readInt(u64, from[64 + i * 24 + k * 8 ..][0..8], .little);
        }
        return h;
    }
};

pub const Store = struct {
    gpa: Allocator,
    io: std.Io,
    file: std.Io.File,
    /// What SQL calls the database, and where it is. Both are on `gpa`.
    name: []const u8,
    path: []const u8,
    read_only: bool,
    generation: u64 = 0,
    /// The catalog that the header leads to.
    catalog: []u8 = &.{},
    catalog_block: u64 = 0,
    /// Free blocks before `end`, in order. All after it are free too.
    free: []Extent = &.{},
    end: u64 = 2,
    lock: std.atomic.Mutex = .unlocked,
    /// Of the catalog.
    version: u32 = version,
    /// The parts of the types of its columns.
    types: std.heap.ArenaAllocator.State = .{},
    /// Which header has the current content for sure, and whether the other one does not.
    slot: usize = 0,
    stale: bool = false,
    /// What was written since the last header. Its count goes on if there is no more room.
    fresh: Header.Pieces = .{},
    fresh_bytes: u64 = 0,
    /// Set if nobody knows which content the file has now.
    broken: bool = false,
    /// For tests: writing fails after this many times.
    writes_left: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),

    pub fn open(gpa: Allocator, io: std.Io, diag: *Diagnostic, name: []const u8, path: []const u8, read_only: bool) Error!*Store {
        if (builtin.cpu.arch.endian() != .little) return diag.fail("database files are not supported on this processor yet", .{});
        const s = try gpa.create(Store);
        errdefer gpa.destroy(s);
        const own_name = try gpa.dupe(u8, name);
        errdefer gpa.free(own_name);
        const own_path = try gpa.dupe(u8, path);
        errdefer gpa.free(own_path);
        const dir = std.Io.Dir.cwd();
        const opened = if (read_only)
            dir.openFile(io, path, .{ .lock = .shared, .lock_nonblocking = true })
        else
            dir.createFile(io, path, .{ .read = true, .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
        const file = opened catch |e| return if (e == error.WouldBlock)
            diag.fail("the database {s} is in use", .{path})
        else
            diag.fail("cannot open {s}: {s}", .{ path, @errorName(e) });
        s.* = .{ .gpa = gpa, .io = io, .file = file, .name = own_name, .path = own_path, .read_only = read_only };
        errdefer {
            file.close(io);
            gpa.free(s.catalog);
        }
        const size = file.length(io) catch |e| return diag.fail("cannot read {s}: {s}", .{ path, @errorName(e) });
        var headers: [2]?Header = @splat(null);
        var other_version = false;
        var blank = true;
        for (&headers, 0..) |*to, i| {
            var block: [block_size]u8 = undefined;
            const n = file.readPositionalAll(io, &block, i * block_size) catch |e| return diag.fail("cannot read {s}: {s}", .{ path, @errorName(e) });
            if (n < block_size) {
                blank = blank and std.mem.allEqual(u8, block[0..n], 0);
                continue;
            }
            to.* = Header.read(&block) catch |e| {
                blank = blank and std.mem.allEqual(u8, &block, 0);
                other_version = other_version or e == error.Version;
                continue;
            };
            blank = false;
        }
        // Also if the file was left while it was made.
        if (blank and size <= 3 * block_size and !read_only) {
            s.create() catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                return diag.fail("cannot write {s}: {s}", .{ path, @errorName(e) });
            };
            return s;
        }
        if (headers[0] == null and headers[1] == null) return if (other_version)
            diag.fail("{s} was written by another version of scaupdb, with a format that this one does not know", .{path})
        else
            diag.fail("{s} is not a scaupdb database, or its beginning is damaged", .{path});
        // The newest one. If both are, that without a list, since all of it is on the disk.
        s.slot = if (headers[0] == null) 1 else if (headers[1] == null) 0 else newest: {
            const a, const b = .{ &headers[0].?, &headers[1].? };
            if (a.generation != b.generation) break :newest @intFromBool(b.generation > a.generation);
            break :newest @intFromBool(b.pieces.count < a.pieces.count);
        };
        const other = &headers[s.slot ^ 1];
        s.stale = other.* == null or other.*.?.generation != headers[s.slot].?.generation;
        if (!try s.take(&headers[s.slot].?, size)) {
            // The change was interrupted, so it did not happen.
            if (headers[s.slot].?.pieces.count == 0 or other.* == null or !s.stale) return s.damaged(diag);
            s.slot ^= 1;
            if (!try s.take(&headers[s.slot].?, size)) return s.damaged(diag);
        }
        if (!read_only and s.version == version and (s.stale or headers[s.slot].?.pieces.count > 0 and other.*.?.pieces.count > 0)) s.settle() catch |e| return diag.fail("cannot write {s}: {s}", .{ path, @errorName(e) });
        return s;
    }

    /// Reads the catalog that a header leads to. Whether that and what came with it is all there.
    fn take(s: *Store, h: *const Header, size: u64) Allocator.Error!bool {
        const blocks = size / block_size;
        if (h.block < 2 or h.block > blocks or h.size > size - h.block * block_size) return false;
        const gpa = s.gpa;
        const catalog = try gpa.alloc(u8, @intCast(h.size));
        gpa.free(s.catalog);
        s.catalog = catalog;
        s.catalog_block = h.block;
        s.generation = h.generation;
        s.version = h.version;
        s.read(h.block * block_size, catalog) catch return false;
        if (hashOf(h.block, catalog) != h.hash) return false;
        for (h.pieces.items[0..h.pieces.count]) |p| {
            if (p.size > small_change or p.block > blocks or p.size > size - p.block * block_size) return false;
            const bytes = try gpa.alloc(u8, @intCast(p.size));
            defer gpa.free(bytes);
            s.read(p.block * block_size, bytes) catch return false;
            if (hashOf(p.block, bytes) != p.hash) return false;
        }
        return true;
    }

    /// Lets both headers lead to the current content, after a program was interrupted.
    fn settle(s: *Store) !void {
        try s.sync();
        try s.writeHeader(s.slot ^ 1, s.generation, .{});
        try s.sync();
        s.slot ^= 1;
        s.stale = false;
    }

    pub fn close(s: *Store) void {
        const gpa = s.gpa;
        if (!s.read_only and !s.broken and s.version == version) {
            // All that this header leads to is on the disk already, so nothing has to wait.
            if (s.stale) s.writeHeader(s.slot ^ 1, s.generation, .{}) catch {};
            s.shorten();
        }
        s.file.close(s.io);
        gpa.free(s.catalog);
        gpa.free(s.free);
        gpa.free(s.name);
        gpa.free(s.path);
        s.types.promote(gpa).deinit();
        gpa.destroy(s);
    }

    fn damaged(s: *const Store, diag: *Diagnostic) error{Sql} {
        return diag.fail("the database {s} is damaged", .{s.path});
    }

    /// Makes an empty database out of an empty file.
    fn create(s: *Store) !void {
        errdefer s.file.setLength(s.io, 0) catch {};
        s.catalog = try s.gpa.dupe(u8, &@as([8]u8, @splat(0)));
        s.catalog_block = 2;
        s.end = 3;
        try s.write(2 * block_size, s.catalog);
        try s.sync();
        s.slot = 1;
        try s.writeHeaders(false);
        // The name of the file has to last too. Not every system can do this, and some only for a
        // folder that was opened to be listed.
        const dir = std.Io.Dir.cwd().openDir(s.io, std.fs.path.dirname(s.path) orelse ".", .{ .iterate = true }) catch return;
        defer dir.close(s.io);
        const file: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        file.sync(s.io) catch {};
    }

    /// Makes the new content count. A small change writes one header, and waits once for the disk.
    /// Otherwise all else has to be there already, and the second header is there in case that the
    /// first one is lost.
    fn writeHeaders(s: *Store, small: bool) !void {
        const first = s.slot ^ 1;
        try s.writeHeader(first, s.generation + 1, if (small) s.fresh else .{});
        try s.sync();
        s.slot = first;
        s.stale = true;
        s.generation += 1;
        if (small) return;
        // The next change waits for this one too.
        s.writeHeader(first ^ 1, s.generation, .{}) catch return;
        s.stale = false;
    }

    fn writeHeader(s: *Store, slot: usize, generation: u64, pieces: Header.Pieces) !void {
        var block: [block_size]u8 align(8) = undefined;
        const h: Header = .{ .generation = generation, .block = s.catalog_block, .size = s.catalog.len, .hash = hashOf(s.catalog_block, s.catalog), .pieces = pieces };
        h.write(&block);
        try s.write(slot * block_size, &block);
    }

    /// Notes something that was written, for the header of a small change.
    fn note(s: *Store, piece: Piece) void {
        while (!s.lock.tryLock()) std.atomic.spinLoopHint();
        defer s.lock.unlock();
        if (s.fresh.count < s.fresh.items.len) s.fresh.items[s.fresh.count] = piece;
        s.fresh.count += 1;
        s.fresh_bytes += piece.size;
    }

    /// Gives the space behind the last block back, if it is known which one that is.
    fn shorten(s: *Store) void {
        if (s.end <= 2) return;
        const size = s.file.length(s.io) catch return;
        if (size > s.end * block_size) s.file.setLength(s.io, s.end * block_size) catch {};
    }

    fn write(s: *Store, offset: u64, bytes: []const u8) !void {
        if (builtin.is_test) try s.countWrite();
        try s.file.writePositionalAll(s.io, bytes, offset);
    }

    fn sync(s: *Store) !void {
        if (builtin.is_test) try s.countWrite();
        // Without the time of the last change, which costs more than the data here.
        if (builtin.os.tag == .linux) while (true) switch (std.os.linux.errno(std.os.linux.fdatasync(s.file.handle))) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.InputOutput,
        };
        try s.file.sync(s.io);
    }

    fn countWrite(s: *Store) !void {
        const left = s.writes_left.load(.monotonic);
        if (left == 0) return error.InputOutput;
        s.writes_left.store(left - 1, .monotonic);
    }

    fn read(s: *Store, offset: u64, to: []u8) error{ReadFailed}!void {
        const n = s.file.readPositionalAll(s.io, to, offset) catch return error.ReadFailed;
        if (n != to.len) return error.ReadFailed;
    }

    /// Finds free blocks, for one or more threads.
    fn allocate(s: *Store, bytes: u64) u64 {
        const count = blocksFor(bytes);
        while (!s.lock.tryLock()) std.atomic.spinLoopHint();
        defer s.lock.unlock();
        for (s.free) |*f| if (f.count >= count) {
            defer {
                f.block += count;
                f.count -= count;
            }
            return f.block;
        };
        defer s.end += count;
        return s.end;
    }

    /// What the catalog has.
    pub const Content = struct {
        tables: std.ArrayList(Table) = .empty,
        definitions: define.Definitions = .{},

        pub fn deinit(c: *Content, gpa: Allocator) void {
            for (c.tables.items) |*t| t.deinit(gpa);
            c.tables.deinit(gpa);
            c.definitions.deinit(gpa);
        }
    };

    /// The tables and definitions of the file. Values are read when somebody needs them.
    pub fn content(s: *Store, diag: *Diagnostic) Error!Content {
        const gpa = s.gpa;
        var result: Content = .{};
        errdefer result.deinit(gpa);
        s.decode(&result) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else s.damaged(diag);
        s.findFree(result.tables.items) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else s.damaged(diag);
        const size = s.file.length(s.io) catch return s.damaged(diag);
        if (s.end > blocksFor(size)) return s.damaged(diag);
        return result;
    }

    /// Notes which blocks no table uses.
    fn findFree(s: *Store, all: []const Table) error{ OutOfMemory, Damaged }!void {
        const gpa = s.gpa;
        var used: std.ArrayList(Extent) = .empty;
        defer used.deinit(gpa);
        try used.append(gpa, .{ .block = 0, .count = 2 });
        try used.append(gpa, .{ .block = s.catalog_block, .count = blocksFor(s.catalog.len) });
        for (all) |t| if (t.store == s) for (t.columns) |c| {
            for (c.saved.segments.items) |x| if (x.size() > 0) try used.append(gpa, .{ .block = x.block, .count = blocksFor(x.size()) });
            for (c.saved.texts.items) |x| try used.append(gpa, .{ .block = x.block, .count = blocksFor(x.size()) });
        };
        std.mem.sortUnstable(Extent, used.items, {}, Extent.before);
        var free: std.ArrayList(Extent) = .empty;
        defer free.deinit(gpa);
        var end: u64 = 0;
        for (used.items) |u| {
            if (u.block < end) return error.Damaged;
            if (u.block > end) try free.append(gpa, .{ .block = end, .count = u.block - end });
            end = std.math.add(u64, u.block, u.count) catch return error.Damaged;
        }
        // Later, positions in bytes must fit too.
        if (end > std.math.maxInt(u64) / block_size / 2) return error.Damaged;
        const owned = try free.toOwnedSlice(gpa);
        gpa.free(s.free);
        s.free = owned;
        s.end = end;
    }

    /// Writes what changed in the tables, and all definitions. If this fails, the file is as before,
    /// and both have to be read again.
    pub fn commit(s: *Store, all: []Table, definitions: *const define.Definitions, pool: *Pool, diag: *Diagnostic) Error!void {
        const gpa = s.gpa;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var jobs: std.ArrayList(Saver.Job) = .empty;
        s.fresh.count = 0;
        s.fresh_bytes = 0;
        for (all) |*t| if (t.store == s) for (t.columns) |*c| {
            if (c.saved.from == null) try findChanges(gpa, arena, t, c, &jobs);
        };
        var next: std.atomic.Value(usize) = .init(0);
        const savers = try arena.alloc(Saver, @max(1, @min(jobs.items.len, pool.size())));
        @memset(savers, .{ .store = s, .jobs = jobs.items, .next = &next });
        defer for (savers) |*x| {
            x.deinit();
        };
        pool.parallel(Saver, savers, Saver.run);
        for (savers) |x| if (x.err) |e| return s.failed(diag, e);

        const bytes = try s.encode(all, definitions);
        const block = s.allocate(bytes.len);
        // It is in the list too, which so always has something.
        s.note(.{ .block = block, .size = bytes.len, .hash = hashOf(block, bytes) });
        const small = s.fresh.count <= s.fresh.items.len and s.fresh_bytes <= small_change;
        {
            errdefer gpa.free(bytes);
            s.write(block * block_size, bytes) catch |e| return s.failed(diag, e);
            if (!small) s.sync() catch |e| return s.failed(diag, e);
        }
        const old = s.catalog;
        const old_block = s.catalog_block;
        s.catalog = bytes;
        s.catalog_block = block;
        s.writeHeaders(small) catch |e| {
            // One header can be there already, or not.
            s.broken = true;
            s.catalog = old;
            s.catalog_block = old_block;
            gpa.free(bytes);
            return s.failed(diag, e);
        };
        s.version = version;
        gpa.free(old);
        // Without memory for the list, no block is used again until the next time.
        s.findFree(all) catch {
            gpa.free(s.free);
            s.free = &.{};
        };
        // The next small change is faster in a file that stays as long as it is.
        if (!small) s.shorten();
    }

    fn failed(s: *Store, diag: *Diagnostic, e: anyerror) Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.OutOfRange => diag.fail("a date is too far away to be stored", .{}),
            error.TooLong => diag.fail("a string of 4 GB or more cannot be stored", .{}),
            else => diag.fail("cannot write {s}: {s}", .{ s.path, @errorName(e) }),
        };
    }

    fn encode(s: *Store, all: []const Table, definitions: *const define.Definitions) Allocator.Error![]u8 {
        const gpa = s.gpa;
        var out: Out = .{ .gpa = gpa };
        errdefer out.bytes.deinit(gpa);
        var count: u32 = 0;
        for (all) |t| count += @intFromBool(t.store == s);
        try out.int(u32, count);
        for (all) |t| if (t.store == s) {
            try out.text(t.name);
            try out.int(u32, @intCast(t.rows));
            try out.int(u32, @intCast(t.columns.len));
            for (t.columns) |c| {
                try out.text(c.name);
                const plain = if (c.saved.from == null) c.texts != null else c.saved.plain;
                try encodeType(&out, c.type);
                for ([_]bool{ c.not_null, plain }) |x| try out.int(u8, @intFromBool(x));
                // One for each group of rows, so their number is known.
                for (c.saved.segments.items) |x| {
                    try out.int(u8, @as(u8, @intFromBool(x.nulls)) | @as(u8, @intFromBool(x.bytes > 0)) << 1);
                    try out.int(i64, x.min);
                    if (x.bytes > 0) {
                        try out.int(i64, x.max);
                        try out.int(u32, x.bytes);
                    }
                    if (x.size() == 0) continue;
                    try out.int(u64, x.block);
                    try out.int(u64, x.hash);
                }
                try out.int(u32, @intCast(c.saved.texts.items.len));
                for (c.saved.texts.items) |x| {
                    try out.int(u32, x.count);
                    try out.int(u32, x.bytes);
                    try out.int(u32, x.stored);
                    try out.int(u32, x.lengths);
                    try out.int(u64, x.block);
                    try out.int(u64, x.hash);
                }
                try encodeColumnProperties(&out, &t, c.name);
            }
            try encodeTableProperties(&out, &t);
        };
        count = 0;
        for (definitions.list.items) |d| count += @intFromBool(d.store == s);
        try out.int(u32, count);
        for (definitions.list.items) |*d| if (d.store == s) try encodeDefinition(&out, d);
        return out.bytes.toOwnedSlice(gpa);
    }

    fn decode(s: *Store, to: *Content) error{ OutOfMemory, Damaged }!void {
        const gpa = s.gpa;
        const list = &to.tables;
        // Only until everything is copied.
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var in: In = .{ .bytes = s.catalog };
        for (0..try in.int(u32)) |_| {
            const name = try in.text();
            for (list.items) |t| if (std.ascii.eqlIgnoreCase(t.name, name)) return error.Damaged;
            const rows = try in.int(u32);
            const count = try in.int(u32);
            // Every column takes more than one byte.
            if (rows > max_rows or count > in.bytes.len or count == 0) return error.Damaged;
            try list.ensureUnusedCapacity(gpa, 1);
            const own_name = try gpa.dupe(u8, name);
            const columns = gpa.alloc(Column, count) catch |e| {
                gpa.free(own_name);
                return e;
            };
            @memset(columns, .{ .name = "", .type = .{ .kind = .bigint } });
            // From here on, the list owns the table.
            list.appendAssumeCapacity(.{ .name = own_name, .columns = columns, .rows = rows, .store = s });
            var rules: RuleLists = .{};
            for (columns, 0..) |*c, i| {
                const column_name = try in.text();
                for (columns[0..i]) |other| if (std.ascii.eqlIgnoreCase(other.name, column_name)) return error.Damaged;
                c.name = try gpa.dupe(u8, column_name);
                try s.decodeColumn(&in, c, rows);
                if (s.version > 5) try decodeColumnProperties(&in, arena, c.name, &rules);
            }
            if (s.version < 6) continue;
            try decodeTableProperties(&in, arena, columns, &rules);
            const own = try rules.finish().copy(gpa);
            list.items[list.items.len - 1].rules = own;
        }
        if (s.version > 5) for (0..try in.int(u32)) |_| {
            const d = try decodeDefinition(&in, arena, s);
            if (to.definitions.at(d.kind, s, d.name) != null) return error.Damaged;
            try to.definitions.put(gpa, d);
        };
        if (in.bytes.len > 0) return error.Damaged;
    }

    fn decodeColumn(s: *Store, in: *In, c: *Column, rows: u32) error{ OutOfMemory, Damaged }!void {
        const gpa = s.gpa;
        var arena = s.types.promote(gpa);
        defer s.types = arena.state;
        c.type = try decodeType(in, arena.allocator(), s.version, 0);
        c.not_null = try in.flag();
        c.saved.plain = try in.flag();
        c.saved.from = s;
        var min: i64 = std.math.maxInt(i64);
        var max: i64 = std.math.minInt(i64);
        for (0..groupsOf(rows)) |i| {
            const flags = try in.int(u8);
            if (flags > 3) return error.Damaged;
            var x: Segment = .{ .rows = rowsIn(rows, i), .nulls = flags & 1 != 0, .min = try in.int(i64) };
            x.max = x.min;
            if (flags & 2 != 0) {
                x.max = try in.int(i64);
                x.bytes = try in.int(u32);
                if (x.bytes == 0) return error.Damaged;
            }
            if (x.min > x.max or !isAllowed(c.type, x.min, x.max)) return error.Damaged;
            if (x.size() > 0) {
                x.block = try in.int(u64);
                x.hash = try in.int(u64);
            }
            min = @min(min, x.min);
            max = @max(max, x.max);
            try c.saved.segments.append(gpa, x);
        }
        if (rows > 0) {
            c.min = min;
            c.max = max;
        }
        const count = try in.int(u32);
        var strings: u64 = 0;
        for (0..count) |_| {
            var x: TextSegment = .{ .count = try in.int(u32), .bytes = try in.int(u32) };
            x.stored = if (s.version < 5) x.bytes else try in.int(u32);
            x.lengths = try in.int(u32);
            x.block = try in.int(u64);
            x.hash = try in.int(u64);
            if (x.count == 0 or x.stored > x.bytes or x.bytes > symbol.limit(x.stored)) return error.Damaged;
            strings += x.count;
            try c.saved.texts.append(gpa, x);
        }
        if (c.type.kind != .varchar) {
            if (count > 0) return error.Damaged;
        } else if (strings > std.math.maxInt(i32) or (rows > 0 and (c.min < 0 or c.max >= @max(strings, 1)))) return error.Damaged;
    }

    /// Reads the values of some rows, which begin and end with a group. If they are strings, only
    /// those near them are read, and the values are positions in `texts`.
    pub fn loadPart(s: *Store, arena: Allocator, c: *const Column, first: usize, rows: usize, pool: *Pool, diag: *Diagnostic) Error!struct { values: table.Values, valid: ?[]u64, min: i64, max: i64, texts: ?[]const []const u8 = null } {
        const segments = c.saved.segments.items[first / group_rows ..][0..groupsOf(rows)];
        var min: i64 = std.math.maxInt(i64);
        var max: i64 = std.math.minInt(i64);
        var nulls = false;
        var jobs: std.ArrayList(Loader.Job) = .empty;
        for (segments, 0..) |x, i| {
            try jobs.append(arena, .{ .values = .{ .segment = x, .first = i * group_rows } });
            min = @min(min, x.min);
            max = @max(max, x.max);
            nulls = nulls or x.nulls;
        }
        const values: table.Values = try .alloc(arena, rows, min, max);
        const valid: ?[]u64 = if (nulls) try arena.alloc(u64, table.bitWords(rows)) else null;
        if (c.type.kind != .varchar) {
            try s.runLoaders(arena, c, jobs.items, values, valid, pool, diag);
            return .{ .values = values, .valid = valid, .min = min, .max = max };
        }
        var start: usize = 0;
        var at: usize = 0;
        var near: std.ArrayList(TextSegment) = .empty;
        for (c.saved.texts.items) |x| {
            defer at += x.count;
            if (at + x.count <= min or at > max) continue;
            if (near.items.len == 0) start = at;
            try near.append(arena, x);
        }
        var count: usize = 0;
        for (near.items) |x| count += x.count;
        const texts = try arena.alloc([]const u8, @max(count, 1));
        texts[0] = "";
        at = 0;
        for (near.items) |x| {
            try jobs.append(arena, .{ .texts = .{ .segment = x, .piece = try arena.alloc(u8, x.bytes), .to = texts[at..][0..x.count] } });
            at += x.count;
        }
        try s.runLoaders(arena, c, jobs.items, values, valid, pool, diag);
        // Without any strings, no row can have one.
        if (count == 0) for (0..rows) |i| if (valid == null or table.getBit(valid.?, i))
            return diag.fail("the database {s} is damaged: the column {s} has no strings", .{ s.path, c.name });
        if (start > 0) switch (values) {
            inline else => |items| for (items) |*v| {
                v.* = @intCast(v.* - @as(i64, @intCast(start)));
            },
        };
        return .{ .values = values, .valid = valid, .min = min - @as(i64, @intCast(start)), .max = max - @as(i64, @intCast(start)), .texts = texts };
    }

    fn runLoaders(s: *Store, arena: Allocator, c: *const Column, jobs: []const Loader.Job, values: table.Values, valid: ?[]u64, pool: *Pool, diag: *Diagnostic) Error!void {
        var next: std.atomic.Value(usize) = .init(0);
        const loaders = try arena.alloc(Loader, @max(1, @min(jobs.len, pool.size())));
        @memset(loaders, .{ .store = s, .jobs = jobs, .next = &next, .values = values, .valid = valid });
        defer for (loaders) |*x| {
            x.buffer.deinit(s.gpa);
            x.lengths.deinit(s.gpa);
        };
        pool.parallel(Loader, loaders, Loader.run);
        for (loaders) |x| if (x.err) |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => diag.fail("the database {s} is damaged: the column {s} cannot be read", .{ s.path, c.name }),
        };
    }

    /// Reads the values of a column. If this fails, the column stays as it was.
    pub fn load(s: *Store, c: *Column, rows: usize, pool: *Pool, diag: *Diagnostic) Error!void {
        const gpa = s.gpa;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const segments = c.saved.segments.items;
        const texts = c.saved.texts.items;

        const values: table.Values = try .alloc(gpa, rows, c.min, c.max);
        errdefer values.free(gpa);
        const nulls = for (segments) |x| {
            if (x.nulls) break true;
        } else false;
        const valid: ?[]u64 = if (nulls) try gpa.alloc(u64, table.bitWords(rows)) else null;
        errdefer if (valid) |v| gpa.free(v);
        var count: usize = 0;
        for (texts) |x| count += x.count;
        const all = try gpa.alloc([]const u8, count);
        errdefer gpa.free(all);
        var heap: table.Heap = .{};
        errdefer heap.deinit(gpa);
        try heap.pieces.ensureTotalCapacity(gpa, texts.len);

        const jobs = try arena.alloc(Loader.Job, segments.len + texts.len);
        for (jobs[0..segments.len], segments, 0..) |*j, x, i| j.* = .{ .values = .{ .segment = x, .first = i * group_rows } };
        var at: usize = 0;
        for (jobs[segments.len..], texts) |*j, x| {
            const piece = try gpa.alloc(u8, x.bytes);
            heap.pieces.appendAssumeCapacity(piece);
            j.* = .{ .texts = .{ .segment = x, .piece = piece, .to = all[at..][0..x.count] } };
            at += x.count;
        }
        try s.runLoaders(arena, c, jobs, values, valid, pool, diag);

        // Without any strings, no row can have one.
        if (c.type.kind == .varchar and count == 0) for (0..rows) |i| if (valid == null or table.getBit(valid.?, i))
            return diag.fail("the database {s} is damaged: the column {s} has no strings", .{ s.path, c.name });
        // Many are not worth a hash table: if a query needs to know which are equal, it finds out.
        if (c.type.kind == .varchar and !c.saved.plain and count <= many_texts) {
            var dictionary: table.Dictionary = .empty;
            errdefer table.freeDictionary(&dictionary, gpa);
            try dictionary.ensureTotalCapacity(gpa, count);
            for (all) |text| {
                const own = try gpa.dupe(u8, text);
                const entry = dictionary.getOrPutAssumeCapacity(own);
                if (!entry.found_existing) continue;
                gpa.free(own);
                return diag.fail("the database {s} is damaged: the column {s} has a string twice", .{ s.path, c.name });
            }
            c.dictionary = dictionary;
            gpa.free(all);
            heap.deinit(gpa);
        } else if (c.type.kind == .varchar) {
            c.texts = all;
            c.heap = heap;
        } else gpa.free(all);
        c.values = values;
        c.valid = valid;
        c.saved.from = null;
    }
};

/// Finds the parts of a column that the file does not have.
fn findChanges(gpa: Allocator, arena: Allocator, t: *const Table, c: *Column, jobs: *std.ArrayList(Saver.Job)) Allocator.Error!void {
    const segments = &c.saved.segments;
    const groups = groupsOf(t.rows);
    if (segments.items.len > groups) segments.shrinkRetainingCapacity(groups);
    try segments.appendNTimes(gpa, .{}, groups - segments.items.len);
    for (segments.items, 0..) |x, i| if (x.rows != rowsIn(t.rows, i)) try jobs.append(arena, .{ .values = .{ .column = c, .index = i, .rows = rowsIn(t.rows, i) } });
    if (c.type.kind != .varchar) return;
    // Strings are only ever added at the end.
    const all = c.allTexts();
    const texts = &c.saved.texts;
    var at: usize = 0;
    for (texts.items) |x| at += x.count;
    if (at == all.len) return;
    if (texts.items.len > 0 and !texts.items[texts.items.len - 1].isFull()) at -= texts.pop().?.count;
    while (at < all.len) {
        const first = at;
        var bytes: u64 = 0;
        while (at < all.len and at - first < text_count and bytes < text_bytes) : (at += 1) {
            // The next one can be large. It then gets a segment of its own.
            if (at > first and bytes + all[at].len > std.math.maxInt(u32)) break;
            bytes += all[at].len;
        }
        try jobs.append(arena, .{ .texts = .{ .column = c, .index = texts.items.len, .items = all[first..at], .bytes = bytes } });
        try texts.append(gpa, .{ .count = @intCast(at - first), .bytes = std.math.lossyCast(u32, bytes) });
    }
}

/// Writes segments, each thread some.
const Saver = struct {
    store: *Store,
    jobs: []const Job,
    next: *std.atomic.Value(usize),
    buffer: std.ArrayList(u64) = .empty,
    clean: std.ArrayList(i64) = .empty,
    text: std.ArrayList(u8) = .empty,
    encoder: ?*symbol.Encoder = null,
    err: ?anyerror = null,

    fn deinit(w: *Saver) void {
        const gpa = w.store.gpa;
        w.buffer.deinit(gpa);
        w.clean.deinit(gpa);
        w.text.deinit(gpa);
        if (w.encoder) |e| gpa.destroy(e);
    }

    const Job = union(enum) {
        values: struct { column: *Column, index: usize, rows: u32 },
        texts: struct { column: *Column, index: usize, items: []const []const u8, bytes: u64 },
    };

    fn run(w: *Saver) void {
        while (true) {
            const i = w.next.fetchAdd(1, .monotonic);
            if (i >= w.jobs.len) return;
            const result = switch (w.jobs[i]) {
                .values => |j| w.saveValues(j.column, j.index, j.rows),
                .texts => |j| w.saveTexts(&j.column.saved.texts.items[j.index], j.items, j.bytes),
            };
            result catch |e| {
                w.err = e;
                // The others need not go on.
                w.next.store(w.jobs.len, .monotonic);
                return;
            };
        }
    }

    fn room(w: *Saver, bytes: u64) Allocator.Error![]u8 {
        w.buffer.clearRetainingCapacity();
        const words = try w.buffer.addManyAsSlice(w.store.gpa, @intCast((bytes + 7) / 8));
        return std.mem.sliceAsBytes(words)[0..@intCast(bytes)];
    }

    fn put(w: *Saver, bytes: []const u8) !struct { u64, u64 } {
        const block = w.store.allocate(bytes.len);
        try w.store.write(block * block_size, bytes);
        const hash = hashOf(block, bytes);
        w.store.note(.{ .block = block, .size = bytes.len, .hash = hash });
        return .{ block, hash };
    }

    fn saveValues(w: *Saver, c: *Column, index: usize, rows: u32) !void {
        const first = index * group_rows;
        var x: Segment = .{ .rows = rows };
        const valid: ?[]const u64 = if (c.valid) |v| v[first / 64 ..][0..table.bitWords(rows)] else null;
        if (valid) |v| x.nulls = for (v, 0..) |word, i| {
            const here = rows - i * 64;
            if (word | (if (here < 64) ~@as(u64, 0) << @intCast(here) else 0) != std.math.maxInt(u64)) break true;
        } else false;
        if (x.nulls) {
            // What is behind a NULL can be anything. The value before it takes no space.
            try w.clean.resize(w.store.gpa, rows);
            const out = w.clean.items;
            const start = for (0..rows) |i| {
                if (table.getBit(valid.?, i)) break i;
            } else rows;
            if (start == rows) @memset(out, 0) else switch (c.values) {
                inline else => |items| {
                    var last: i64 = items[first + start];
                    for (out, items[first..][0..rows], 0..) |*o, v, i| {
                        if (table.getBit(valid.?, i)) last = v;
                        o.* = last;
                    }
                },
            }
        }
        const bits = if (x.nulls) table.bitWords(rows) * 8 else 0;
        const bytes = try w.room(packing.limit(rows) + bits);
        const values: table.Values = if (x.nulls) .{ .w64 = w.clean.items } else c.values;
        switch (values) {
            inline else => |all| {
                const items = if (x.nulls) all else all[first..][0..rows];
                const min, const max = std.mem.minMax(std.meta.Elem(@TypeOf(items)), items);
                x.min = min;
                x.max = max;
                if (min != max) x.bytes = @intCast(packing.pack(std.meta.Elem(@TypeOf(items)), items, bytes));
            },
        }
        if (!isAllowed(c.type, x.min, x.max)) return error.OutOfRange;
        if (x.nulls) @memcpy(bytes[x.bytes..][0..bits], std.mem.sliceAsBytes(valid.?));
        if (x.size() > 0) x.block, x.hash = try w.put(bytes[0..@intCast(x.size())]);
        c.saved.segments.items[index] = x;
    }

    fn saveTexts(w: *Saver, to: *TextSegment, items: []const []const u8, size: u64) !void {
        if (size > std.math.maxInt(u32)) return error.TooLong;
        try w.clean.resize(w.store.gpa, items.len);
        for (w.clean.items, items) |*n, text| n.* = @intCast(text.len);
        const bytes = try w.room(packing.limit(items.len) + size);
        to.lengths = @intCast(packing.pack(i64, w.clean.items, bytes));
        const gpa = w.store.gpa;
        w.text.clearRetainingCapacity();
        try w.text.ensureTotalCapacity(gpa, @intCast(size));
        for (items) |text| w.text.appendSliceAssumeCapacity(text);
        const all = w.text.items;
        const out = bytes[to.lengths..][0..all.len];
        to.stored = @intCast(all.len);
        // It has to save enough to be worth the time.
        if (all.len >= least_compressed) {
            if (w.encoder == null) w.encoder = try gpa.create(symbol.Encoder);
            if (try w.encoder.?.compress(gpa, all, out[0 .. all.len - all.len / 8])) |n| to.stored = @intCast(n);
        }
        if (to.stored == all.len) @memcpy(out, all);
        to.block, to.hash = try w.put(bytes[0..@intCast(to.size())]);
    }
};

/// Reads segments, each thread some.
const Loader = struct {
    store: *Store,
    jobs: []const Job,
    next: *std.atomic.Value(usize),
    values: table.Values,
    valid: ?[]u64,
    buffer: std.ArrayList(u64) = .empty,
    lengths: std.ArrayList(i64) = .empty,
    err: ?anyerror = null,

    const Job = union(enum) {
        values: struct { segment: Segment, first: usize },
        texts: struct { segment: TextSegment, piece: []u8, to: [][]const u8 },
    };

    fn run(w: *Loader) void {
        while (true) {
            const i = w.next.fetchAdd(1, .monotonic);
            if (i >= w.jobs.len) return;
            const result = switch (w.jobs[i]) {
                .values => |j| w.loadValues(j.segment, j.first),
                .texts => |j| w.loadTexts(j.segment, j.piece, j.to),
            };
            result catch |e| {
                w.err = e;
                w.next.store(w.jobs.len, .monotonic);
                return;
            };
        }
    }

    fn get(w: *Loader, block: u64, size: u64, hash: u64) ![]u8 {
        w.buffer.clearRetainingCapacity();
        const words = try w.buffer.addManyAsSlice(w.store.gpa, @intCast((size + 7) / 8));
        const bytes = std.mem.sliceAsBytes(words)[0..@intCast(size)];
        try w.store.read(block * block_size, bytes);
        if (hashOf(block, bytes) != hash) return error.Damaged;
        return bytes;
    }

    fn loadValues(w: *Loader, x: Segment, first: usize) !void {
        const bytes: []const u8 = if (x.size() > 0) try w.get(x.block, x.size(), x.hash) else &.{};
        switch (w.values) {
            inline else => |all| {
                const out = all[first..][0..x.rows];
                if (x.bytes == 0) @memset(out, @intCast(x.min)) else {
                    try packing.unpack(std.meta.Elem(@TypeOf(out)), bytes[0..x.bytes], out);
                    const min, const max = std.mem.minMax(std.meta.Elem(@TypeOf(out)), out);
                    // Others rely on it.
                    if (min < x.min or max > x.max) return error.Damaged;
                }
            },
        }
        const valid = w.valid orelse return;
        const words = valid[first / 64 ..][0..table.bitWords(x.rows)];
        if (x.nulls) @memcpy(std.mem.sliceAsBytes(words), bytes[x.bytes..]) else @memset(words, std.math.maxInt(u64));
    }

    fn loadTexts(w: *Loader, x: TextSegment, piece: []u8, to: [][]const u8) !void {
        const bytes = try w.get(x.block, x.size(), x.hash);
        const text_ = bytes[x.lengths..];
        if (x.stored < x.bytes) try symbol.decompress(text_, piece) else @memcpy(piece, text_);
        try w.lengths.resize(w.store.gpa, to.len);
        try packing.unpack(i64, bytes[0..x.lengths], w.lengths.items);
        var start: usize = 0;
        for (to, w.lengths.items) |*text, n| {
            if (n < 0 or n > piece.len - start) return error.Damaged;
            text.* = piece[start..][0..@intCast(n)];
            start += @intCast(n);
        }
        if (start != piece.len) return error.Damaged;
    }
};

/// With the place, so that something else that was written there by mistake is noticed.
fn hashOf(block: u64, bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(block, bytes);
}

fn blocksFor(bytes: u64) u64 {
    return bytes / block_size + @intFromBool(bytes % block_size != 0);
}

fn groupsOf(rows: usize) usize {
    return (rows + group_rows - 1) / group_rows;
}

fn rowsIn(rows: usize, group: usize) u32 {
    return @intCast(@min(rows - group * group_rows, group_rows));
}

/// Whether the rest of the program can deal with such values.
fn isAllowed(t: table.Type, min: i64, max: i64) bool {
    return switch (t.kind) {
        .bigint, .decimal => min >= t.range()[0] and max <= t.range()[1],
        .boolean => min >= 0 and max <= 1,
        // More than a timestamp can have.
        .date => min >= -200_000_000 and max <= 200_000_000,
        .varchar => min >= 0,
        .time => min >= 0 and max <= table.day_micros,
        .timestamp, .double => true,
    };
}

/// These numbers are in files, and must not change.
fn kindCode(kind: table.Kind) u8 {
    return switch (kind) {
        .bigint => 1,
        .decimal => 2,
        .date => 3,
        .timestamp => 4,
        .varchar => 5,
        .boolean => 6,
        .double => 7,
        .time => 8,
    };
}

fn kindOf(code: u8) ?table.Kind {
    for (std.enums.values(table.Kind)) |k| if (kindCode(k) == code) return k;
    return null;
}

fn formCode(form: table.Form) u8 {
    return switch (form) {
        .text => 0,
        .blob => 1,
        .uuid => 2,
        .interval => 3,
        .wide => 4,
        .member => 5,
        .list => 6,
        .record => 7,
        .map => 8,
        .zoned => 9,
        .big => 10,
        .bits => 11,
        .choice => 12,
        .json => 13,
        .clock => 14,
        .nanos => 15,
    };
}

fn encodeType(out: *Out, t: table.Type) Allocator.Error!void {
    for ([_]u8{ kindCode(t.kind), t.scale, t.precision, t.bits, formCode(t.form) }) |x| try out.int(u8, x);
    // A zone is one of the session, not of the file.
    const parts = if (t.isZoned()) return else t.parts orelse return;
    // An array has its length where others have the number of names.
    try out.int(u32, if (t.is(.list)) parts.size else @intCast(parts.names.len));
    for (parts.names) |name| try out.text(name);
    try out.int(u32, @intCast(parts.types.len));
    for (parts.types) |x| try encodeType(out, x);
}

fn decodeType(in: *In, arena: Allocator, from: u32, depth: usize) error{ OutOfMemory, Damaged }!table.Type {
    if (depth > 200) return error.Damaged;
    var t: table.Type = .{ .kind = kindOf(try in.int(u8)) orelse return error.Damaged };
    t.scale = try in.int(u8);
    t.precision = try in.int(u8);
    t.bits = try in.int(u8);
    if (from > oldest) {
        const code = try in.int(u8);
        t.form = for (std.enums.values(table.Form)) |f| {
            if (formCode(f) == code) break f;
        } else return error.Damaged;
    }
    switch (t.kind) {
        .bigint => switch (t.bits) {
            8, 9, 16, 17, 32, 33, 63, 64 => if (t.scale != 0) return error.Damaged,
            // A list of nothing but NULL.
            0 => if (depth == 0) return error.Damaged,
            else => return error.Damaged,
        },
        .decimal => if (t.bits != 64 or t.precision < 1 or t.precision > 18 or t.scale > t.precision) return error.Damaged,
        .double => if ((t.bits != 64 and t.bits != 32) or t.scale != 0) return error.Damaged,
        .timestamp => if ((t.bits != 64 and (t.bits < 61 or t.bits > 62)) or t.scale != 0) return error.Damaged,
        else => if (t.bits != 64 or (t.scale != 0 and !t.is(.wide))) return error.Damaged,
    }
    if (t.is(.wide) and (t.precision < 1 or t.precision > 40 or t.scale > @min(t.precision, 38) or (t.precision > 38 and t.scale > 0))) return error.Damaged;
    if (t.is(.big) and t.precision != 18 and t.precision != 41) return error.Damaged;
    if (if (t.isZoned()) t.kind != .timestamp else t.kind != .varchar and t.form != .text) return error.Damaged;
    const names: usize, const types: usize = switch (t.form) {
        .member => .{ 1, 0 },
        .list => .{ 0, 1 },
        .map => .{ 0, 1 },
        .record, .choice => .{ 1, 1 },
        else => return t,
    };
    const parts = try arena.create(table.Parts);
    const n = try in.int(u32);
    // Each takes some bytes.
    const size = if (t.is(.list)) n else 0;
    if (size > table.max_array) return error.Damaged;
    if (size == 0 and (n > in.bytes.len or n > 1 << 16) or (names == 0 and n != size) or (t.form == .member and n == 0)) return error.Damaged;
    const own_names = try arena.alloc([]const u8, n - size);
    for (own_names) |*name| name.* = try arena.dupe(u8, try in.text());
    const m = try in.int(u32);
    if (m > in.bytes.len or (types == 0) != (m == 0) or (t.form != .record and t.form != .choice and m > 1)) return error.Damaged;
    if (t.form == .choice and (n != m or n == 0 or n > 256)) return error.Damaged;
    if (t.form == .record and n != 0 and n != m) return error.Damaged;
    const own_types = try arena.alloc(table.Type, m);
    for (own_types) |*x| x.* = try decodeType(in, arena, from, depth + 1);
    if (t.form == .map and (!own_types[0].is(.record) or own_types[0].parts.?.types.len != 2)) return error.Damaged;
    parts.* = .{ .names = own_names, .types = own_types, .size = size };
    t.parts = parts;
    return t;
}

/// What a column has besides its name, type and values. These numbers are in files, and must not
/// change. A new one needs a new version of the format, since older programs refuse the file then.
const ColumnProperty = enum(u8) { default = 1, generated = 2, comment = 3 };

/// The same for a table.
const TableProperty = enum(u8) { check = 1, primary_key = 2, unique = 3, foreign_key = 4, index = 5, unique_index = 6, generated_order = 7, comment = 8 };

/// The same for views, macros and so on.
const DefinitionProperty = enum(u8) { text = 1, names = 2, defaults = 3, sequence = 4, form = 5, comment = 6 };

fn encodeColumnProperties(out: *Out, t: *const Table, column: []const u8) Allocator.Error!void {
    for ([_]ColumnProperty{ .default, .generated, .comment }, [_]?[]const u8{ t.rules.defaultOf(column), t.rules.generatedOf(column), t.rules.commentOf(column) }) |tag, given| if (given) |text| {
        const at = try out.begin(tag);
        try out.text(text);
        out.end(at);
    };
    try out.int(u8, 0);
}

fn encodeTableProperties(out: *Out, t: *const Table) Allocator.Error!void {
    for (t.rules.checks) |text| {
        const at = try out.begin(TableProperty.check);
        try out.text(text);
        out.end(at);
    }
    for (t.rules.keys) |k| {
        const at = try out.begin(@as(TableProperty, if (k.primary) .primary_key else if (k.name.len > 0) .unique_index else .unique));
        if (k.name.len > 0) try out.text(k.name);
        try out.texts(k.columns);
        out.end(at);
    }
    for (t.rules.foreign) |f| {
        const at = try out.begin(TableProperty.foreign_key);
        try out.text(f.table);
        try out.texts(f.columns);
        try out.texts(f.keys);
        out.end(at);
    }
    for (t.rules.indexes) |i| {
        const at = try out.begin(TableProperty.index);
        try out.text(i.name);
        try out.texts(i.parts);
        out.end(at);
    }
    if (t.rules.generated.len > 1) {
        const at = try out.begin(TableProperty.generated_order);
        for (t.rules.generated) |g| try out.text(g.column);
        out.end(at);
    }
    if (t.rules.commentOf("")) |text| {
        const at = try out.begin(TableProperty.comment);
        try out.text(text);
        out.end(at);
    }
    try out.int(u8, 0);
}

fn encodeDefinition(out: *Out, d: *const define.Definition) Allocator.Error!void {
    try out.int(u8, definitionCode(d.kind));
    try out.text(d.name);
    if (d.text.len > 0) {
        const at = try out.begin(DefinitionProperty.text);
        try out.text(d.text);
        out.end(at);
    }
    for ([_]DefinitionProperty{ .names, .defaults }, [_][]const []const u8{ d.names, d.defaults }) |tag, list| if (list.len > 0) {
        const at = try out.begin(tag);
        try out.texts(list);
        out.end(at);
    };
    if (d.kind == .sequence) {
        const at = try out.begin(DefinitionProperty.sequence);
        for ([_]?i64{ d.next, d.last }) |v| {
            try out.int(u8, @intFromBool(v != null));
            try out.int(i64, v orelse 0);
        }
        for ([_]i64{ d.step, d.end, d.low, d.start }) |v| try out.int(i64, v);
        try out.int(u8, @intFromBool(d.cycle));
        out.end(at);
    }
    for (d.more) |form| {
        const at = try out.begin(DefinitionProperty.form);
        try out.texts(form.names);
        try out.texts(form.defaults);
        try out.text(form.text);
        out.end(at);
    }
    if (d.comment.len > 0) {
        const at = try out.begin(DefinitionProperty.comment);
        try out.text(d.comment);
        out.end(at);
    }
    try out.int(u8, 0);
}

/// The rules of a table while its properties are read.
const RuleLists = struct {
    defaults: std.ArrayList(table.Rules.Default) = .empty,
    checks: std.ArrayList([]const u8) = .empty,
    keys: std.ArrayList(table.Rules.Key) = .empty,
    foreign: std.ArrayList(table.Rules.Foreign) = .empty,
    generated: std.ArrayList(table.Rules.Default) = .empty,
    indexes: std.ArrayList(table.Rules.Index) = .empty,
    comments: std.ArrayList(table.Rules.Default) = .empty,

    fn finish(r: *const RuleLists) table.Rules {
        var result: table.Rules = .{};
        inline for (@typeInfo(RuleLists).@"struct".fields) |f| @field(result, f.name) = @field(r, f.name).items;
        return result;
    }
};

fn decodeColumnProperties(in: *In, arena: Allocator, column: []const u8, rules: *RuleLists) error{ OutOfMemory, Damaged }!void {
    var seen: std.EnumSet(ColumnProperty) = .empty;
    while (try in.property(ColumnProperty)) |given| {
        var p = given;
        if (seen.contains(p.tag)) return error.Damaged;
        seen.insert(p.tag);
        const list = switch (p.tag) {
            .default => &rules.defaults,
            .generated => &rules.generated,
            .comment => &rules.comments,
        };
        try list.append(arena, .{ .column = column, .text = try p.content.text() });
        if (p.content.bytes.len > 0) return error.Damaged;
    }
}

fn decodeTableProperties(in: *In, arena: Allocator, columns: []const Column, rules: *RuleLists) error{ OutOfMemory, Damaged }!void {
    while (try in.property(TableProperty)) |given| {
        var p = given;
        switch (p.tag) {
            .check => try rules.checks.append(arena, try p.content.text()),
            .foreign_key => {
                const name = try p.content.text();
                const own = try p.content.texts(arena);
                const keys = try p.content.texts(arena);
                if (name.len == 0 or own.len == 0 or own.len != keys.len) return error.Damaged;
                for (own) |x| for (columns) |c| {
                    if (std.ascii.eqlIgnoreCase(c.name, x)) break;
                } else return error.Damaged;
                try rules.foreign.append(arena, .{ .columns = own, .table = name, .keys = keys });
            },
            .index => {
                const name = try p.content.text();
                const parts = try p.content.texts(arena);
                if (name.len == 0 or parts.len == 0) return error.Damaged;
                try rules.indexes.append(arena, .{ .name = name, .parts = parts });
            },
            .generated_order => {
                const list = rules.generated.items;
                for (list, 0..) |*to, i| {
                    const name = try p.content.text();
                    const from = for (list[i..], i..) |g, k| {
                        if (std.ascii.eqlIgnoreCase(g.column, name)) break k;
                    } else return error.Damaged;
                    std.mem.swap(table.Rules.Default, to, &list[from]);
                }
            },
            .comment => {
                for (rules.comments.items) |c| if (c.column.len == 0) return error.Damaged;
                try rules.comments.append(arena, .{ .column = "", .text = try p.content.text() });
            },
            .primary_key, .unique, .unique_index => {
                const primary = p.tag == .primary_key;
                const own_name = if (p.tag == .unique_index) try p.content.text() else "";
                const names = try p.content.texts(arena);
                if (names.len == 0 or (p.tag == .unique_index and own_name.len == 0)) return error.Damaged;
                for (rules.keys.items) |k| if (primary and k.primary) return error.Damaged;
                for (names, 0..) |name, i| {
                    for (names[0..i]) |other| if (std.ascii.eqlIgnoreCase(other, name)) return error.Damaged;
                    const c = for (columns) |*c| {
                        if (std.ascii.eqlIgnoreCase(c.name, name)) break c;
                    } else return error.Damaged;
                    if (primary and !c.not_null) return error.Damaged;
                }
                try rules.keys.append(arena, .{ .columns = names, .primary = primary, .name = own_name });
            },
        }
        if (p.content.bytes.len > 0) return error.Damaged;
    }
}

/// What it has is still in the bytes of the catalog, or on `arena`.
fn decodeDefinition(in: *In, arena: Allocator, s: *Store) error{ OutOfMemory, Damaged }!define.Definition {
    const code = try in.int(u8);
    const kind = for (std.enums.values(define.Kind)) |k| {
        if (code != 0 and definitionCode(k) == code) break k;
    } else return error.Damaged;
    var d: define.Definition = .{ .kind = kind, .name = try in.text(), .store = s };
    if (d.name.len == 0) return error.Damaged;
    var has_values = false;
    var more: std.ArrayList(define.Definition.Form) = .empty;
    while (try in.property(DefinitionProperty)) |given| {
        var p = given;
        switch (p.tag) {
            .text => d.text = try p.content.text(),
            .names => d.names = try p.content.texts(arena),
            .defaults => d.defaults = try p.content.texts(arena),
            .sequence => {
                has_values = true;
                for ([_]*?i64{ &d.next, &d.last }) |to| {
                    const there = try p.content.flag();
                    const v = try p.content.int(i64);
                    to.* = if (there) v else null;
                }
                d.step = try p.content.int(i64);
                d.end = try p.content.int(i64);
                if (d.step == 0) return error.Damaged;
                const first = d.next orelse d.end;
                d.low = if (d.step > 0) @min(1, first) else @max(-1, first);
                d.start = first;
                // The version before did not have these.
                if (p.content.bytes.len > 0) {
                    d.low = try p.content.int(i64);
                    d.start = try p.content.int(i64);
                    d.cycle = try p.content.flag();
                }
                if (d.next) |n| if (if (d.step > 0) n > d.end or n < d.low else n < d.end or n > d.low) return error.Damaged;
                if (if (d.step > 0) d.low > d.end else d.low < d.end) return error.Damaged;
            },
            .form => {
                const form: define.Definition.Form = .{ .names = try p.content.texts(arena), .defaults = try p.content.texts(arena), .text = try p.content.text() };
                if (form.names.len != form.defaults.len) return error.Damaged;
                try more.append(arena, form);
            },
            .comment => d.comment = try p.content.text(),
        }
        if (p.content.bytes.len > 0) return error.Damaged;
    }
    if (has_values != (kind == .sequence)) return error.Damaged;
    if (more.items.len > 0 and kind != .macro and kind != .table_macro) return error.Damaged;
    d.more = more.items;
    // Each parameter has a default, which is nothing if there is none.
    if (d.defaults.len != if (kind == .macro or kind == .table_macro) d.names.len else 0) return error.Damaged;
    d.kept = .{ d.next, d.last };
    return d;
}

/// These numbers are in files, and must not change. 0 for what belongs to the session.
fn definitionCode(kind: define.Kind) u8 {
    return switch (kind) {
        .schema => 1,
        .type => 2,
        .sequence => 3,
        .macro => 4,
        .table_macro => 5,
        .view => 6,
        .prepared, .variable => 0,
    };
}

const Out = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn int(o: *Out, comptime T: type, v: T) Allocator.Error!void {
        std.mem.writeInt(T, try o.bytes.addManyAsArray(o.gpa, @sizeOf(T)), v, .little);
    }

    fn text(o: *Out, t: []const u8) Allocator.Error!void {
        try o.int(u32, @intCast(t.len));
        try o.bytes.appendSlice(o.gpa, t);
    }

    fn texts(o: *Out, list: []const []const u8) Allocator.Error!void {
        try o.int(u32, @intCast(list.len));
        for (list) |t| try o.text(t);
    }

    /// Starts a property: its number, how many bytes it takes, and then those. A 0 ends the list.
    fn begin(o: *Out, tag: anytype) Allocator.Error!usize {
        try o.int(u8, @intFromEnum(tag));
        try o.int(u32, 0);
        return o.bytes.items.len;
    }

    fn end(o: *Out, start: usize) void {
        std.mem.writeInt(u32, o.bytes.items[start - 4 ..][0..4], @intCast(o.bytes.items.len - start), .little);
    }
};

const In = struct {
    bytes: []const u8,

    fn take(in: *In, n: usize) error{Damaged}![]const u8 {
        if (n > in.bytes.len) return error.Damaged;
        defer in.bytes = in.bytes[n..];
        return in.bytes[0..n];
    }

    fn int(in: *In, comptime T: type) error{Damaged}!T {
        return std.mem.readInt(T, (try in.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn text(in: *In) error{Damaged}![]const u8 {
        return in.take(try in.int(u32));
    }

    fn texts(in: *In, arena: Allocator) error{ OutOfMemory, Damaged }![]const []const u8 {
        const n = try in.int(u32);
        // Each takes some bytes.
        if (n > in.bytes.len) return error.Damaged;
        const list = try arena.alloc([]const u8, n);
        for (list) |*to| to.* = try in.text();
        return list;
    }

    /// The next property, or null at the end of the list. One that is not known is an error: to
    /// ignore a rule would let wrong rows in.
    fn property(in: *In, comptime Tag: type) error{Damaged}!?struct { tag: Tag, content: In } {
        const code = try in.int(u8);
        if (code == 0) return null;
        const tag = std.enums.fromInt(Tag, code) orelse return error.Damaged;
        return .{ .tag = tag, .content = .{ .bytes = try in.text() } };
    }

    fn flag(in: *In) error{Damaged}!bool {
        const v = try in.int(u8);
        return if (v > 1) error.Damaged else v == 1;
    }
};

const testing = std.testing;
const Database = @import("root.zig").Database;

/// Runs statements, and gives all that they return as CSV.
fn runAll(db: *Database, text: []const u8, out: *std.Io.Writer) !void {
    var arena: std.heap.ArenaAllocator = .init(db.gpa);
    defer arena.deinit();
    var parser = try db.parser(arena.allocator(), text);
    while (try parser.next()) |statement| if (try db.execute(arena.allocator(), statement)) |r| try r.writeCsv(out);
}

/// A folder for a test, and what the test does with the file in it.
const Place = struct {
    dir: testing.TmpDir,
    buffer: [100]u8 = undefined,

    fn path(p: *Place) []const u8 {
        return std.fmt.bufPrint(&p.buffer, ".zig-cache/tmp/{s}/x.db", .{p.dir.sub_path}) catch unreachable;
    }

    /// Opens the file, runs statements on it, and closes it. The caller owns the result.
    fn run(p: *Place, gpa: Allocator, threads: usize, text: []const u8) ![]u8 {
        var db: Database = .{ .gpa = gpa, .io = testing.io, .threads = threads };
        defer db.deinit();
        try db.attach(p.path(), null, false);
        try db.use("x");
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try runAll(&db, text, &out.writer);
        return out.toOwnedSlice();
    }

    /// Opens the file, and compares what the last statement gives, or the first error.
    fn expectScript(p: *Place, script: []const u8, expected: []const u8) !void {
        var db: Database = .{ .gpa = testing.allocator, .io = testing.io, .threads = 2 };
        defer db.deinit();
        try db.attach(p.path(), null, false);
        try db.use("x");
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.Io.Writer.Allocating = .init(a);
        var parser = try db.parser(a, script);
        while (parser.next() catch |e| failed: {
            out.clearRetainingCapacity();
            if (e != error.Sql) return e;
            try out.writer.writeAll(db.diag.message);
            break :failed null;
        }) |statement| {
            out.clearRetainingCapacity();
            const result = db.execute(a, statement) catch |e| {
                if (e != error.Sql) return e;
                try out.writer.writeAll(db.diag.message);
                break;
            };
            if (result) |r| try r.writeCsv(&out.writer);
        }
        try testing.expectEqualStrings(expected, out.written());
    }

    fn expectSame(p: *Place, change: []const u8, query: []const u8) !void {
        // What the statements leave in memory must be what the file has later.
        const both = try std.mem.concat(testing.allocator, u8, &.{ change, ";", query });
        defer testing.allocator.free(both);
        const before = try p.run(testing.allocator, 3, both);
        defer testing.allocator.free(before);
        for ([_]usize{ 1, 4 }) |threads| {
            const after = try p.run(testing.allocator, threads, query);
            defer testing.allocator.free(after);
            try testing.expectEqualStrings(before, after);
        }
        try testing.expect(before.len > 20);
    }
};

test "a query that needs only some groups of a table" {
    var p: Place = .{ .dir = testing.tmpDir(.{}) };
    defer p.dir.cleanup();
    const gpa = testing.allocator;
    gpa.free(try p.run(gpa, 4, "CREATE TABLE t AS SELECT i::BIGINT AS id, CASE WHEN i % 7 = 0 THEN NULL ELSE i // 1000 END AS n, (i * 37 % 1000)::VARCHAR AS s, i / 4.0 AS m, i * 0.5e0 AS f, DATE '2020-01-01' + (i / 5000)::INTEGER AS d FROM range(700000) r(i)"));
    // The first of each pair can leave out groups, the second one says the same and cannot.
    const pairs = [_][2][]const u8{
        .{ "id >= 262144 AND id < 393216", "id + 0 >= 262144 AND id + 0 < 393216" },
        .{ "id > 650000", "id + 0 > 650000" },
        .{ "id = 131072", "id + 0 = 131072" },
        .{ "131071 >= id", "131071 >= id + 0" },
        .{ "id > 900000", "id + 0 > 900000" },
        .{ "n BETWEEN 300 AND 310", "n + 0 BETWEEN 300 AND 310" },
        .{ "m < 5.255", "m + 0 < 5.255" },
        .{ "d >= DATE '2020-04-20' AND s > '5'", "d + 0 >= DATE '2020-04-20' AND s > '5'" },
        .{ "id < 5 OR id > 699990", "id + 0 < 5 OR id + 0 > 699990" },
    };
    const changes = [_][]const u8{
        "",
        // The last group gets more rows, with values that its range in the file does not have.
        "INSERT INTO t SELECT i, i, 'new', i, i, DATE '2021-01-01' FROM range(-3, 3) r(i);",
        "UPDATE t SET id = 1000000 WHERE id = 5; UPDATE t SET n = 305 WHERE id = 600000;",
        "DELETE FROM t WHERE id BETWEEN 100000 AND 300000;",
        "ALTER TABLE t ADD COLUMN extra BIGINT;",
    };
    for (changes) |change| for ([_]bool{ false, true }) |all_loaded| {
        var texts: [2][]u8 = undefined;
        for (&texts, 0..) |*text, k| {
            var script: std.ArrayList(u8) = .empty;
            defer script.deinit(gpa);
            try script.appendSlice(gpa, "BEGIN;");
            if (all_loaded) try script.appendSlice(gpa, "SELECT count(n), count(s), sum(id), sum(m), sum(f), max(d) FROM t;");
            try script.appendSlice(gpa, change);
            for (pairs) |pair| try script.print(gpa, "SELECT count(*), count(n), sum(id), sum(n), min(s), max(s), count(DISTINCT s), sum(m), sum(f), min(d), max(d) FROM t WHERE {0s}; SELECT min(id), max(id), min(n), max(n) FROM t WHERE {0s}; SELECT * FROM t WHERE {0s} ORDER BY id, n LIMIT 3; WITH c AS (SELECT * FROM t WHERE {0s}) SELECT count(*), min(id) FROM c WHERE id > 131080; SELECT count(*), sum(other) FROM (SELECT id AS other FROM t) a LEFT JOIN t ON other = id + 1 WHERE {0s};", .{pair[k]});
            try script.appendSlice(gpa, "ROLLBACK");
            text.* = try p.run(gpa, 3, script.items);
        }
        defer for (texts) |text| gpa.free(text);
        try testing.expectEqualStrings(texts[1], texts[0]);
        try testing.expect(texts[0].len > 1000);
    };
}

const large_query =
    "SELECT * FROM t ORDER BY id LIMIT 5; SELECT * FROM t ORDER BY id DESC LIMIT 5;" ++
    "SELECT count(*), sum(id), sum(small), count(s), min(s), max(s), sum(length(s)), count(DISTINCT s), min(d), max(d), sum(x), count(b), sum(m), count(f), min(w) FROM t;" ++
    "SELECT f, count(*), sum(id) FROM t GROUP BY f ORDER BY f; SELECT * FROM e; SHOW TABLES; DESCRIBE t";
const large_tables = "CREATE TABLE e (a BIGINT NOT NULL, s VARCHAR);" ++
    "CREATE TABLE t AS SELECT range AS id, CAST(range % 100 AS TINYINT) AS small, CASE WHEN range % 7 > 0 THEN 'text ' || CAST(range AS VARCHAR) END AS s," ++
    "DATE '2000-01-01' + CAST(range % 5000 AS INTEGER) AS d, CAST(range AS DOUBLE) / 8 AS x, CASE WHEN range > 200000 THEN range % 2 = 0 END AS b," ++
    "CAST(range AS DECIMAL(15,2)) AS m, CASE WHEN range % 3 > 0 THEN CASE WHEN range % 2 = 0 THEN 'few' ELSE '' END END AS f, range * 5000000000 AS w FROM range(300000)";

test "a database has the same content after it was closed" {
    var p: Place = .{ .dir = testing.tmpDir(.{}) };
    defer p.dir.cleanup();
    try p.expectSame(large_tables, large_query);
    try p.expectSame("INSERT INTO t (id, s, f) VALUES (300000, 'new', 'other'), (300001, NULL, NULL)", large_query);
    try p.expectSame("UPDATE t SET s = 'changed', small = NULL WHERE id BETWEEN 131070 AND 131075", large_query);
}

test "a database has the same content after most of it was deleted" {
    var p: Place = .{ .dir = testing.tmpDir(.{}) };
    defer p.dir.cleanup();
    try p.expectSame(large_tables, large_query);
    try p.expectSame("DELETE FROM t WHERE id % 1000 = 999 AND id > 150000", large_query);
    try p.expectSame("INSERT INTO t SELECT id + 1000000, small, s, d, x, b, m, f, w FROM t WHERE id > 100000", large_query);
    try p.expectSame("DELETE FROM t WHERE id > 5; INSERT INTO e VALUES (1, NULL)", large_query);
    try p.expectSame("CREATE OR REPLACE TABLE t AS SELECT id + 1 AS id, small, s, d, x, b, m, f, w FROM t; DROP TABLE e; CREATE TABLE e (a INTEGER)", large_query);
    // The space of what is gone is used again.
    const file = try p.dir.dir.openFile(testing.io, "x.db", .{});
    defer file.close(testing.io);
    try testing.expect(try file.length(testing.io) < 60 * block_size);
}

test "a statement that is interrupted at any write has done all or nothing" {
    const query = "SELECT * FROM t ORDER BY a; SHOW TABLES; SELECT table_name, column_name, column_default FROM information_schema.columns";
    const changes = [_][]const u8{
        "INSERT INTO t VALUES (3, 'three'), (4, NULL)",
        "UPDATE t SET s = 'x' WHERE a = 1",
        "DELETE FROM t WHERE a = 2",
        "CREATE OR REPLACE TABLE t AS SELECT a + 1 AS a, s FROM t",
        "CREATE TABLE u (a BIGINT)",
        "CREATE VIEW v AS SELECT 1",
        "ALTER TABLE t ALTER s SET DEFAULT 'z'",
        "BEGIN; CREATE SCHEMA c; CREATE TABLE c.t (i INTEGER PRIMARY KEY); INSERT INTO c.t VALUES (1); DROP TABLE t; CREATE VIEW t AS SELECT i AS a FROM c.t; COMMIT",
    };
    for (changes) |change| {
        var stopped = true;
        var writes: usize = 0;
        while (stopped) : (writes += 1) {
            var p: Place = .{ .dir = testing.tmpDir(.{}) };
            defer p.dir.cleanup();
            const old = try p.run(testing.allocator, 1, "CREATE TABLE t (a BIGINT, s VARCHAR); INSERT INTO t VALUES (1, 'one'), (2, 'two');" ++ query);
            defer testing.allocator.free(old);
            var out: std.Io.Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            {
                var db: Database = .{ .gpa = testing.allocator, .io = testing.io };
                defer db.deinit();
                try db.attach(p.path(), null, false);
                try db.use("x");
                db.stores.items[0].writes_left.store(writes, .monotonic);
                stopped = if (runAll(&db, change, &out.writer)) false else |e| failed: {
                    try testing.expectEqual(error.Sql, e);
                    break :failed true;
                };
                try runAll(&db, query, &out.writer);
                // The program goes on with the old content, or the new one after a success.
                try testing.expectEqual(stopped, std.mem.eql(u8, old, out.written()));
                if (stopped and !db.stores.items[0].broken) {
                    db.stores.items[0].writes_left.store(1000, .monotonic);
                    try runAll(&db, "CREATE TABLE later (a BIGINT); DROP TABLE later", &out.writer);
                }
                if (db.stores.items[0].broken) try testing.expectError(error.Sql, runAll(&db, change, &out.writer));
            }
            const after = try p.run(testing.allocator, 1, query);
            defer testing.allocator.free(after);
            if (!stopped) try testing.expectEqualStrings(out.written(), after);
            if (std.mem.eql(u8, old, after)) continue;
            // Then it is what the change would have made.
            var fresh: Place = .{ .dir = testing.tmpDir(.{}) };
            defer fresh.dir.cleanup();
            const both = try std.mem.concat(testing.allocator, u8, &.{ "CREATE TABLE t (a BIGINT, s VARCHAR); INSERT INTO t VALUES (1, 'one'), (2, 'two');", change, ";", query });
            defer testing.allocator.free(both);
            const wanted = try fresh.run(testing.allocator, 1, both);
            defer testing.allocator.free(wanted);
            try testing.expectEqualStrings(wanted, after);
        }
        try testing.expect(writes > 2);
    }
}

test "a small change of which not everything got to the disk did not happen" {
    const query = "SELECT * FROM t ORDER BY a; SHOW TABLES";
    const changes = [_][]const u8{
        "INSERT INTO t VALUES (3, 'three'), (4, NULL)",
        "UPDATE t SET s = 'x' WHERE a = 1; DELETE FROM t WHERE a = 2",
        "CREATE TABLE u (a BIGINT); INSERT INTO t SELECT range + 5, 'text' || range FROM range(3000)",
        "BEGIN; CREATE VIEW v AS FROM t; INSERT INTO t VALUES (9, 'z'); DELETE FROM t WHERE a = 1; COMMIT",
    };
    const gpa = testing.allocator;
    for (changes) |change| {
        var p: Place = .{ .dir = testing.tmpDir(.{}) };
        defer p.dir.cleanup();
        gpa.free(try p.run(gpa, 1, "CREATE TABLE t (a BIGINT, s VARCHAR); INSERT INTO t VALUES (1, 'one'), (2, 'two')"));
        var contents: std.ArrayList([]u8) = .empty;
        var files: std.ArrayList([]u8) = .empty;
        defer for ([_]*std.ArrayList([]u8){ &contents, &files }) |list| {
            for (list.items) |x| gpa.free(x);
            list.deinit(gpa);
        };
        {
            var db: Database = .{ .gpa = gpa, .io = testing.io };
            defer db.deinit();
            try db.attach(p.path(), null, false);
            try db.use("x");
            var parts = std.mem.splitSequence(u8, change, "; ");
            const whole = std.mem.startsWith(u8, change, "BEGIN");
            var first = true;
            while (first or (!whole and parts.peek() != null)) : (first = false) {
                if (!first or whole) {
                    var none: std.Io.Writer.Discarding = .init(&.{});
                    if (first) try contents.append(gpa, try contentOf(&db, query));
                    if (first) try files.append(gpa, try p.dir.dir.readFileAlloc(testing.io, "x.db", gpa, .unlimited));
                    try runAll(&db, if (whole) change else parts.next().?, &none.writer);
                }
                try contents.append(gpa, try contentOf(&db, query));
                try files.append(gpa, try p.dir.dir.readFileAlloc(testing.io, "x.db", gpa, .unlimited));
            }
        }
        for (files.items[1..], files.items[0 .. files.items.len - 1], contents.items[1..], contents.items[0 .. contents.items.len - 1]) |new, old, wanted, before| {
            const image = try gpa.dupe(u8, new);
            defer gpa.free(image);
            var lost: usize = 0;
            for (0..blocksFor(new.len)) |i| {
                const at = i * block_size;
                const size = @min(block_size, new.len - at);
                const there = @min(size, old.len -| at);
                @memset(image[at..][0..size], 0);
                @memcpy(image[at..][0..there], old[@min(at, old.len)..][0..there]);
                defer @memcpy(image[at..][0..size], new[at..][0..size]);
                if (std.mem.eql(u8, image, new)) continue;
                lost += 1;
                try p.dir.dir.writeFile(testing.io, .{ .sub_path = "x.db", .data = image });
                // Twice, since the first time puts things in order.
                for (0..2) |_| {
                    const got = try p.run(gpa, 1, query);
                    defer gpa.free(got);
                    try testing.expectEqualStrings(before, got);
                }
            }
            try testing.expect(lost > 1);
            // With everything, it did happen, also without closing the file.
            try p.dir.dir.writeFile(testing.io, .{ .sub_path = "x.db", .data = new });
            const got = try p.run(gpa, 1, query);
            defer gpa.free(got);
            try testing.expectEqualStrings(wanted, got);
        }
    }
}

fn contentOf(db: *Database, query: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try runAll(db, query, &out.writer);
    return out.toOwnedSlice();
}

test "queries on a table in parts find the same" {
    const gpa = testing.allocator;
    var p: Place = .{ .dir = testing.tmpDir(.{}) };
    defer p.dir.cleanup();
    gpa.free(try p.run(gpa, 3, large_tables));
    const queries = [_][]const u8{
        "SELECT * FROM t WHERE id % 40000 = 7",
        "SELECT count(*), sum(id), count(s), min(s), max(f), avg(m), sum(x), min(d), avg(id), max(w), avg(small) FROM t",
        "SELECT small, count(*) AS c, sum(m), avg(m), min(s) FROM t GROUP BY small HAVING count(*) > 5 ORDER BY c DESC, small LIMIT 9",
        "SELECT id % 9000 AS k, count(b), max(s), avg(d - DATE '2000-01-01') FROM t GROUP BY k ORDER BY sum(id), k LIMIT 5",
        "SELECT s, count(*) FROM t GROUP BY ALL ORDER BY s DESC NULLS LAST LIMIT 5",
        "SELECT DISTINCT f, b FROM t ORDER BY ALL",
        "SELECT f, count(DISTINCT small), median(id) FROM t WHERE b GROUP BY 1 ORDER BY 1",
        "SELECT id AS z, s FROM t WHERE x > 100 ORDER BY small DESC, z LIMIT 4 OFFSET 2",
        "SELECT id, f FROM t LIMIT 3 OFFSET 200000",
        "SELECT sum(id), count(*) FROM t WHERE id < 0",
        "SELECT count(*) FROM t WHERE s LIKE '%99'",
        "SELECT sum(c) FROM (SELECT f, count(*) AS c FROM t GROUP BY f)",
        "SELECT id, sum(small) OVER (ORDER BY id) AS r FROM t ORDER BY id DESC LIMIT 2",
    };
    for (queries) |query| {
        var texts: [3][]u8 = undefined;
        for (&texts, [_][]const u8{ "none", "1kb", "2mb" }) |*text, limit| {
            const script = try std.fmt.allocPrint(gpa, "SET memory_limit = '{s}'; {s}", .{ limit, query });
            defer gpa.free(script);
            text.* = try p.run(gpa, 3, script);
        }
        defer for (texts) |text| gpa.free(text);
        try testing.expectEqualStrings(texts[0], texts[1]);
        try testing.expectEqualStrings(texts[0], texts[2]);
    }
    try p.expectScript("SET memory_limit = '1kb'; SELECT CAST(s AS INTEGER) FROM t", "a value cannot be cast to bigint, or does not fit in it");
}

test "running out of memory in a query in parts" {
    const gpa = testing.allocator;
    var p: Place = .{ .dir = testing.tmpDir(.{}) };
    defer p.dir.cleanup();
    gpa.free(try p.run(gpa, 1, "CREATE TABLE t AS SELECT range AS i, 'text ' || range % 5000 AS s FROM range(140000)"));
    for ([_][]const u8{
        "SET memory_limit = '1kb'; SELECT s, avg(i), count(*) FROM t GROUP BY s ORDER BY s LIMIT 3",
        "SET memory_limit = '1kb'; SELECT s, i FROM t WHERE i > 131000 ORDER BY i LIMIT 3",
    }) |script| {
        // Each of the first ones, and then some of the others.
        var index: usize = 0;
        while (true) : (index += 1 + index / 8) {
            var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = index });
            if (p.run(failing.allocator(), 1, script)) |got| gpa.free(got) else |e| try testing.expectEqual(error.OutOfMemory, e);
            if (!failing.has_induced_failure) break;
        }
        try testing.expect(index > 30);
    }
}

const small_tables = "CREATE TABLE t AS SELECT range AS a, 'text ' || CAST(range AS VARCHAR) AS s, CASE WHEN range % 3 > 0 THEN DATE '2020-01-01' + CAST(range AS INTEGER) END AS d FROM range(50);" ++
    "CREATE TABLE u (b BOOLEAN, m DECIMAL(9,2), x DOUBLE, i SMALLINT, k VARCHAR); INSERT INTO u VALUES (true, 1.5, 0.1, 7, 'a'), (false, NULL, NULL, -300, 'b'), (NULL, 2, 3, NULL, 'a');" ++
    "CREATE TABLE v (h HUGEINT, d DECIMAL(30,2), i INTERVAL, b BLOB, g UUID, f FLOAT, t TIME, n UINTEGER, m ENUM('x', 'y'), l INTEGER[], r STRUCT(p INTEGER, q VARCHAR));" ++
    "INSERT INTO v VALUES (1, 2.5, '1 day', 'ab', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 0.1, '10:00', 4000000000, 'y', '[1, 2]', '{''p'': 1, ''q'': z}'), (NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);";
const small_definitions = "CREATE TABLE w (i INTEGER PRIMARY KEY, j INTEGER DEFAULT f(3) CHECK (j <> 13), n INTEGER DEFAULT nextval('q'), UNIQUE (j, n), CHECK (n < i + 1000));";
const before_definitions = "CREATE SEQUENCE q START 5 INCREMENT 2 MAXVALUE 900; CREATE SEQUENCE shop.q; CREATE MACRO f(a, b := 4) AS a * b; CREATE MACRO g(n) AS TABLE SELECT * FROM range(n) r(v); CREATE TYPE mood AS ENUM ('sad', 'ok'); CREATE MACRO h(a) AS a, (a, b) AS a - b; CREATE SEQUENCE c MAXVALUE 2 CYCLE;";
const all_definitions = "CREATE SCHEMA shop;" ++ before_definitions ++ small_definitions ++ "CREATE TABLE shop.k (m mood DEFAULT 'ok', i INTEGER); CREATE VIEW o AS SELECT i, n FROM w; CREATE VIEW shop.o(a, b) AS FROM k;" ++
    "INSERT INTO w (i) VALUES (1), (2); INSERT INTO shop.k (i) VALUES (7);" ++
    "CREATE TABLE shop.p (i INTEGER PRIMARY KEY); CREATE TABLE shop.c (i INTEGER REFERENCES shop.p(i), g INTEGER AS (h + 1), h INTEGER AS (i * 2), e VARCHAR); INSERT INTO shop.p VALUES (1); INSERT INTO shop.c VALUES (1, 'x');" ++
    "CREATE UNIQUE INDEX u ON shop.c (e); CREATE INDEX x ON shop.c (i, (i + 1)); COMMENT ON TABLE shop.c IS 'about c'; COMMENT ON COLUMN shop.c.e IS 'about e'; COMMENT ON VIEW o IS 'about o';";
const definitions_query = "SELECT h(1), h(1, b := 5); SELECT comment FROM duckdb_views(); FROM duckdb_sequences(); FROM duckdb_functions() WHERE NOT internal; FROM duckdb_constraints(); FROM duckdb_indexes(); FROM w ORDER BY i; FROM o ORDER BY i; FROM shop.o; SELECT f(2), 'sad'::mood; FROM g(2); SELECT currval('q'); SHOW TABLES; FROM shop.c; SELECT * FROM information_schema.columns";
const definitions_change = "INSERT INTO w (i) VALUES (3) RETURNING *; SELECT currval('q'), nextval('shop.q'); INSERT INTO shop.c VALUES (NULL, 'y'); UPDATE shop.c SET i = NULL RETURNING *; DELETE FROM shop.p; ALTER TABLE shop.c RENAME e TO f";
const small_query = "SELECT * FROM v; SELECT h + 1, d * 2, i + i, f * 2, t + INTERVAL 1 HOUR, m > 'x' FROM v; SELECT * FROM t; SELECT * FROM u; SELECT k, count(*), min(i), sum(m) FROM u GROUP BY k ORDER BY k; SELECT year(d), max(s) FROM t WHERE d > DATE '2020-01-05' GROUP BY ALL";

test "definitions and rules stay in the file" {
    var p: Place = .{ .dir = testing.tmpDir(.{}) };
    defer p.dir.cleanup();
    try p.expectScript(all_definitions, "");
    const again = "two rows of w would have the same ";
    inline for (.{
        .{ "FROM w ORDER BY i", "i,j,n\n1,12,5\n2,12,7\n" },
        .{ "INSERT INTO w VALUES (1, 1, 1)", again ++ "i" },
        .{ "INSERT INTO w VALUES (9, 12, 7)", again ++ "j, n" },
        .{ "INSERT INTO w VALUES (9, 13, 1)", "a row of w breaks CHECK (j <> 13)" },
        .{ "INSERT INTO w VALUES (NULL, 1, 1)", "i must not be NULL" },
        // The value is gone, although the statement failed.
        .{ "SELECT nextval('q'), nextval('shop.q')", "nextval('q'),nextval('shop.q')\n9,1\n" },
        .{ "INSERT INTO w (i) VALUES (3); FROM w WHERE i = 3", "i,j,n\n3,12,11\n" },
        .{ "BEGIN; SELECT nextval('q'); DROP VIEW o; DROP TABLE w; CREATE VIEW w AS SELECT 1 AS z; CREATE OR REPLACE MACRO f(a) AS 0; DROP SCHEMA shop CASCADE; ROLLBACK", "" },
        .{ "SELECT nextval('q')", "nextval('q')\n15\n" },
        .{ "FROM o ORDER BY i DESC LIMIT 1", "i,n\n3,11\n" },
        .{ "INSERT INTO shop.k (i) VALUES (8); FROM shop.o ORDER BY b", "a,b\nok,7\nok,8\n" },
        .{ "SELECT f(2) AS x, f(2, b := 1) AS y, 'sad'::mood AS z", "x,y,z\n8,2,sad\n" },
        .{ "SELECT h(4) AS a, h(4, 1) AS b, nextval('c') AS c, nextval('c') AS d, nextval('c') AS e", "a,b,c,d,e\n4,3,1,2,1\n" },
        .{ "SELECT nextval('c') AS c, (SELECT max(comment) FROM duckdb_views()) AS o", "c,o\n2,about o\n" },
        .{ "FROM shop.c", "i,g,h,e\n1,3,2,x\n" },
        .{ "INSERT INTO shop.c VALUES (2, 'y')", "a row of shop.c refers to a i that is not in shop.p" },
        .{ "INSERT INTO shop.c VALUES (1, 'x')", "two rows of shop.c would have the same e" },
        .{ "CREATE INDEX shop.x ON shop.c (e)", "the index x exists already" },
        .{ "DROP INDEX shop.u; ALTER TABLE shop.c RENAME e TO f; INSERT INTO shop.c VALUES (1, 'x') RETURNING g, f", "g,f\n3,x\n" },
        .{ "INSERT INTO shop.c VALUES (NULL, 'x'); SELECT count(*) AS n FROM shop.c", "n\n3\n" },
        .{ "SELECT 'glad'::mood", "'glad' cannot be cast to ENUM('sad', 'ok')" },
        .{ "FROM g(2)", "v\n0\n1\n" },
        .{ "ALTER TABLE w ADD COLUMN s VARCHAR DEFAULT 'new'; ALTER TABLE w ALTER j SET DEFAULT 1; ALTER TABLE w RENAME TO w2; CREATE OR REPLACE VIEW o AS FROM w2", "" },
        .{ "INSERT INTO w2 (i) VALUES (4); FROM o WHERE i = 4", "i,j,n,s\n4,1,17,new\n" },
        .{ "INSERT INTO w2 VALUES (4, 1, 1, '')", "two rows of w2 would have the same i" },
        .{ "INSERT INTO w2 VALUES (5, 13, 1, '')", "a row of w2 breaks CHECK (j <> 13)" },
        .{ "DROP SCHEMA shop", "the schema shop has tables. DROP SCHEMA shop CASCADE drops them too" },
        .{ "DROP SCHEMA shop CASCADE; DROP VIEW o; DROP TYPE mood; DROP TABLE w2; DROP MACRO f; DROP SEQUENCE q", "" },
        .{ "SHOW TABLES", "name\n" },
        .{ "SELECT f(1)", "the function f is not supported" },
        .{ "SELECT nextval('q')", "there is no sequence q" },
        .{ "CREATE TABLE shop.k (i INTEGER)", "there is no database shop" },
    }) |c| try p.expectScript(c[0], c[1]);
}

test "a file of the version before is read, and written as a new one" {
    var p: Place = .{ .dir = testing.tmpDir(.{}) };
    defer p.dir.cleanup();
    try p.dir.dir.writeFile(testing.io, .{ .sub_path = "x.db", .data = @embedFile("testdata/version5.db") });
    try p.expectScript("FROM t", "a,s,m\n1,one,x\n2,NULL,y\n");
    try p.expectScript("INSERT INTO t VALUES (NULL, 'a', 'x')", "a must not be NULL");
    try p.expectScript("CREATE VIEW v AS SELECT max(a) AS n FROM t; ALTER TABLE t ALTER s SET DEFAULT 'later'", "");
    try p.expectScript("INSERT INTO t (a) VALUES (3); SELECT s, n FROM t, v WHERE a = n", "s,n\nlater,3\n");
}

// In parts, which can run at the same time.
test "a flipped byte in a database is noticed, or changes nothing: 1" {
    try flipBytes(0);
}

test "a flipped byte in a database is noticed, or changes nothing: 2" {
    try flipBytes(1);
}

test "a flipped byte in a database is noticed, or changes nothing: 3" {
    try flipBytes(2);
}

test "a flipped byte in a database is noticed, or changes nothing: 4" {
    try flipBytes(3);
}

fn flipBytes(part: usize) !void {
    var p: Place = .{ .dir = testing.tmpDir(.{}) };
    defer p.dir.cleanup();
    testing.allocator.free(try p.run(testing.allocator, 1, small_tables ++ all_definitions));
    const both = small_query ++ ";" ++ definitions_query;
    const bytes = try p.dir.dir.readFileAlloc(testing.io, "x.db", testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    const wanted = try p.run(testing.allocator, 1, both);
    defer testing.allocator.free(wanted);
    var noticed: usize = 0;
    for (0..bytes.len) |i| {
        // Most of the file is empty space behind small pieces.
        if (i % 4 != part or (bytes[i] == 0 and i % 41 != 0)) continue;
        bytes[i] ^= 0x41;
        defer bytes[i] ^= 0x41;
        try p.dir.dir.writeFile(testing.io, .{ .sub_path = "x.db", .data = bytes });
        if (p.run(testing.allocator, 1, both)) |got| {
            defer testing.allocator.free(got);
            try testing.expectEqualStrings(wanted, got);
        } else |e| {
            try testing.expectEqual(error.Sql, e);
            noticed += 1;
        }
    }
    try testing.expect(noticed > 125);
}

test "a damaged catalog with the right checksums does not crash" {
    var p: Place = .{ .dir = testing.tmpDir(.{}) };
    defer p.dir.cleanup();
    testing.allocator.free(try p.run(testing.allocator, 1, small_tables ++ all_definitions));
    const bytes = try p.dir.dir.readFileAlloc(testing.io, "x.db", testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    var h = try Header.read(bytes[0..block_size]);
    const start: usize = @intCast(h.block * block_size);
    const catalog = bytes[start..][0..@intCast(h.size)];
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    const original = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(original);
    for (0..3000) |round| {
        @memcpy(bytes, original);
        if (round < catalog.len * 2) {
            catalog[round / 2] = if (round % 2 == 0) catalog[round / 2] +% 1 else 0xff;
        } else for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
            catalog[r.uintLessThan(usize, catalog.len)] = if (r.boolean()) r.int(u8) else r.uintAtMost(u8, 8);
        }
        // A table with billions of equal rows is allowed, but takes too long here.
        h.hash = hashOf(h.block, catalog);
        for (0..2) |i| h.write(bytes[i * block_size ..][0..block_size]);
        try p.dir.dir.writeFile(testing.io, .{ .sub_path = "x.db", .data = bytes });
        var failing: LimitedAllocator = .{ .backing = testing.allocator };
        for ([_][]const u8{ small_query, definitions_query, definitions_change }) |query| if (p.run(failing.allocator(), 1, query)) |got| testing.allocator.free(got) else |e| switch (e) {
            error.Sql, error.OutOfMemory => {},
            else => return e,
        };
    }
}

/// Refuses large blocks.
const LimitedAllocator = struct {
    backing: Allocator,

    fn allocator(l: *LimitedAllocator) Allocator {
        return .{ .ptr = l, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn of(p: *anyopaque) Allocator {
        return @as(*LimitedAllocator, @ptrCast(@alignCast(p))).backing;
    }

    fn alloc(p: *anyopaque, len: usize, a: std.mem.Alignment, ret: usize) ?[*]u8 {
        return if (len > 1 << 24) null else of(p).rawAlloc(len, a, ret);
    }

    fn resize(p: *anyopaque, m: []u8, a: std.mem.Alignment, len: usize, ret: usize) bool {
        return len <= 1 << 24 and of(p).rawResize(m, a, len, ret);
    }

    fn remap(p: *anyopaque, m: []u8, a: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        return if (len > 1 << 24) null else of(p).rawRemap(m, a, len, ret);
    }

    fn free(p: *anyopaque, m: []u8, a: std.mem.Alignment, ret: usize) void {
        of(p).rawFree(m, a, ret);
    }
};

test "running out of memory leaves a database as it was" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: Allocator) !void {
            var p: Place = .{ .dir = testing.tmpDir(.{}) };
            defer p.dir.cleanup();
            errdefer |e| if (e == error.OutOfMemory) {
                // Whatever is there can be read.
                testing.allocator.free(p.run(testing.allocator, 1, "SHOW TABLES") catch @panic("the file is damaged"));
            };
            testing.allocator.free(try p.run(gpa, 1, "CREATE TABLE t (a BIGINT, s VARCHAR); INSERT INTO t VALUES (1, 'one'), (2, NULL)"));
            testing.allocator.free(try p.run(gpa, 1, "UPDATE t SET s = 'two' WHERE a = 2; SELECT * FROM t"));
            // This one is compressed.
            testing.allocator.free(try p.run(gpa, 1, "INSERT INTO t VALUES (3, repeat('carefully ', 500))"));
            testing.allocator.free(try p.run(gpa, 1, "SELECT count(s) FROM t"));
        }
    }.f, .{});
}

test "running out of memory leaves definitions whole" {
    const gpa = testing.allocator;
    const scripts = [_][]const u8{
        "BEGIN; CREATE SEQUENCE r; CREATE SCHEMA c; CREATE TABLE c.k (i INTEGER DEFAULT nextval('r') CHECK (i > 0), UNIQUE (i)); CREATE VIEW c.v AS FROM k; COMMIT; FROM v",
        "INSERT INTO k DEFAULT VALUES; CREATE OR REPLACE VIEW v AS SELECT i FROM k; FROM v",
        "BEGIN; INSERT INTO k DEFAULT VALUES; DROP VIEW v; CREATE SCHEMA c; ROLLBACK; FROM v",
        "ALTER TABLE k ALTER i SET DEFAULT 7; CREATE MACRO f(a) AS a + 1; DROP MACRO f; FROM v",
    };
    for (scripts) |script| {
        var index: usize = 0;
        while (true) : (index += 1) {
            var p: Place = .{ .dir = testing.tmpDir(.{}) };
            defer p.dir.cleanup();
            gpa.free(try p.run(gpa, 1, "CREATE SEQUENCE q; CREATE TABLE k (i INTEGER DEFAULT nextval('q')); INSERT INTO k DEFAULT VALUES; CREATE VIEW v AS FROM k"));
            // Not every failure is an error: a commit does not need the list of free blocks, and
            // ROLLBACK not the values that a sequence gave.
            var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = index });
            if (p.run(failing.allocator(), 1, script)) |got| gpa.free(got) else |e| switch (e) {
                error.OutOfMemory, error.Sql => {},
                else => return e,
            }
            try p.expectScript("SELECT min(i) AS i, currval('q') >= max(i) AS moved FROM v", "i,moved\n1,true\n");
            if (!failing.has_induced_failure) break;
        }
        try testing.expect(index > 20);
    }
}

test "what cannot be opened is refused" {
    var p: Place = .{ .dir = testing.tmpDir(.{}) };
    defer p.dir.cleanup();
    var db: Database = .{ .gpa = testing.allocator, .io = testing.io };
    defer db.deinit();
    try p.dir.dir.writeFile(testing.io, .{ .sub_path = "x.db", .data = "SELECT 1" });
    try testing.expectError(error.Sql, db.attach(p.path(), null, false));
    try testing.expect(std.mem.endsWith(u8, db.diag.message, "is not a scaupdb database, or its beginning is damaged"));
    var block: [2 * block_size]u8 = @splat(0);
    for (0..2) |i| {
        const to = block[i * block_size ..][0..block_size];
        (Header{ .generation = 1, .block = 2, .size = 4, .hash = 0 }).write(to);
        to[8] = version + 1;
        std.mem.writeInt(u64, to[48..56], std.hash.Wyhash.hash(0, to[0..48]), .little);
    }
    try p.dir.dir.writeFile(testing.io, .{ .sub_path = "x.db", .data = &block });
    try testing.expectError(error.Sql, db.attach(p.path(), null, false));
    try testing.expect(std.mem.indexOf(u8, db.diag.message, "another version") != null);
    try p.dir.dir.writeFile(testing.io, .{ .sub_path = "x.db", .data = "" });
    try db.attach(p.path(), null, false);
    try testing.expectError(error.Sql, db.attach(p.path(), "y", false));
    try testing.expect(std.mem.endsWith(u8, db.diag.message, "is in use"));
    try testing.expectError(error.Sql, db.attach("nothing/there.db", null, true));
}
