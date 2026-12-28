//! Time zones: how far a place is from UTC at each time, from the files of the system.
const std = @import("std");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;

const second = 1_000_000;

pub const Zone = struct {
    name: []const u8,
    /// Types point to it, and so to their zone.
    parts: table.Parts,
    /// In order. Each is true from its second on.
    changes: []const Change = &.{},
    /// Before all of them.
    first: i32 = 0,
    /// After all of them.
    rule: ?Rule = null,

    pub fn typeOf(z: *const Zone) table.Type {
        return .{ .kind = .timestamp, .form = .zoned, .parts = &z.parts };
    }

    /// In seconds, for a time in seconds since 1970 in UTC.
    fn offsetAt(z: *const Zone, at: i64) i32 {
        const n = std.sort.upperBound(Change, z.changes, at, struct {
            fn f(wanted: i64, c: Change) std.math.Order {
                return std.math.order(wanted, c.at);
            }
        }.f);
        if (n == z.changes.len) if (z.rule) |r| return r.offsetAt(at);
        return if (n == 0) z.first else z.changes[n - 1].offset;
    }

    /// Microseconds of the clock there.
    pub fn toLocal(z: *const Zone, at: i64) i64 {
        return at +| @as(i64, z.offsetAt(@divFloor(at, second))) * second;
    }

    /// If a clock shows a time twice, this is the later one. A time that is left out is counted
    /// on from before.
    pub fn toUtc(z: *const Zone, local: i64) i64 {
        const at = @divFloor(local, second);
        const day = 86_400;
        const before = z.offsetAt(at -| day);
        const after = z.offsetAt(at +| day);
        const later = at -| after;
        return local -| @as(i64, if (z.offsetAt(later) == after) after else before) * second;
    }

    /// The same time of day some days later. A clock that shows this time twice shows it for the
    /// first time then, and one that leaves it out is ahead.
    pub fn addDays(z: *const Zone, at: i64, days: i64) i64 {
        const before = z.offsetAt(@divFloor(at, second));
        const moved = at +| days *| table.day_micros;
        const after = z.offsetAt(@divFloor(moved, second));
        if (before == after) return moved;
        const same = moved +| @as(i64, before - after) * second;
        const reached = @mod(z.toLocal(same), table.day_micros) == @mod(z.toLocal(at), table.day_micros);
        return if (!reached and before < after) moved else same;
    }

    /// Whole days of the calendar from one time to a later one.
    pub fn daysBetween(z: *const Zone, from: i64, to: i64) i64 {
        var days = @divFloor(to -| from, table.day_micros) + 1;
        while (days > 0 and z.addDays(from, days) > to) days -= 1;
        return days;
    }

    /// As +02 or -05:30.
    pub fn writeOffset(z: *const Zone, w: *std.Io.Writer, at: i64) std.Io.Writer.Error!void {
        const offset = z.offsetAt(@divFloor(at, second));
        const n = @abs(offset);
        try w.print("{c}{d:0>2}", .{ @as(u8, if (offset < 0) '-' else '+'), n / 3600 });
        if (n % 3600 != 0) try w.print(":{d:0>2}", .{n / 60 % 60});
        if (n % 60 != 0) try w.print(":{d:0>2}", .{n % 60});
    }
};

/// The type with this zone in all places that have one, inside of lists too.
pub fn within(z: *const Zone, arena: Allocator, t: table.Type) Allocator.Error!table.Type {
    if (t.isZoned()) return z.typeOf();
    const parts = t.parts orelse return t;
    if (!hasZone(t)) return t;
    const types = try arena.alloc(table.Type, parts.types.len);
    for (types, parts.types) |*to, x| to.* = try within(z, arena, x);
    const own = try arena.create(table.Parts);
    own.* = .{ .names = parts.names, .types = types, .size = parts.size };
    var result = t;
    result.parts = own;
    return result;
}

fn hasZone(t: table.Type) bool {
    if (t.isZoned()) return true;
    const parts = t.parts orelse return false;
    for (parts.types) |x| if (hasZone(x)) return true;
    return false;
}

const Change = struct { at: i64, offset: i32 };

pub const utc: Zone = .{ .name = "UTC", .parts = .{ .zone = &utc } };

/// The zone of a type. Columns in files do not say it.
pub fn of(t: table.Type) *const Zone {
    const parts = t.parts orelse return &utc;
    return parts.zone orelse &utc;
}

/// One of those that were read before. Null if it is none of them.
pub fn known(list: []const *const Zone, name: []const u8) ?*const Zone {
    for ([_][]const u8{ "UTC", "GMT", "Etc/UTC", "Z" }) |other| if (std.ascii.eqlIgnoreCase(name, other)) return &utc;
    for (list) |z| if (std.ascii.eqlIgnoreCase(z.name, name)) return z;
    return null;
}

/// What the end of a zone file says about all later years, such as CET-1CEST,M3.5.0,M10.5.0/3.
const Rule = struct {
    standard: i32,
    summer: i32 = 0,
    /// Null if there is no summer time.
    days: ?[2]Day = null,

    const Day = struct {
        kind: union(enum) {
            /// The nth weekday of a month. The fifth is the last one.
            month: struct { month: u8, week: u8, weekday: u8 },
            /// From 1, without February 29.
            julian: i64,
            /// From 0.
            day: i64,
        },
        /// Seconds after midnight on the clock of before.
        time: i32 = 2 * 3600,

        fn secondsIn(d: Day, year: i64) i64 {
            const start = table.daysOf(year, 1, 1);
            const day = switch (d.kind) {
                .julian => |n| start + n - 1 + @intFromBool(n >= 60 and table.daysOf(year, 3, 1) - start == 60),
                .day => |n| start + n,
                .month => |m| day: {
                    const first = table.daysOf(year, m.month, 1);
                    // 1970-01-01 was a Thursday.
                    const weekday = @mod(first + 4, 7);
                    var day = first + @mod(@as(i64, m.weekday) - weekday, 7) + 7 * (@as(i64, m.week) - 1);
                    const next = if (m.month == 12) table.daysOf(year + 1, 1, 1) else table.daysOf(year, m.month + 1, 1);
                    while (day >= next) day -= 7;
                    break :day day;
                },
            };
            return day * 86_400 + d.time;
        }
    };

    fn offsetAt(r: Rule, at: i64) i32 {
        const days = r.days orelse return r.standard;
        const year = table.dateFromDays(@divFloor(at +| r.standard, 86_400)).year;
        const start = days[0].secondsIn(year) - r.standard;
        const end = days[1].secondsIn(year) - r.summer;
        const summer = if (start < end) at >= start and at < end else at >= start or at < end;
        return if (summer) r.summer else r.standard;
    }

    fn parse(text: []const u8) ?Rule {
        var p: Text = .{ .rest = text };
        if (!p.name()) return null;
        var r: Rule = .{ .standard = -(p.time() orelse return null) };
        if (p.rest.len == 0) return r;
        if (!p.name()) return null;
        r.summer = r.standard + 3600;
        if (p.rest.len > 0 and p.rest[0] != ',') r.summer = -(p.time() orelse return null);
        var days: [2]Day = undefined;
        for (&days) |*d| d.* = p.day() orelse return null;
        if (p.rest.len > 0) return null;
        r.days = days;
        return r;
    }

    const Text = struct {
        rest: []const u8,

        fn accept(p: *Text, c: u8) bool {
            if (p.rest.len == 0 or p.rest[0] != c) return false;
            p.rest = p.rest[1..];
            return true;
        }

        fn name(p: *Text) bool {
            if (p.accept('<')) {
                const end = std.mem.indexOfScalar(u8, p.rest, '>') orelse return false;
                p.rest = p.rest[end + 1 ..];
                return true;
            }
            var n: usize = 0;
            while (n < p.rest.len and std.ascii.isAlphabetic(p.rest[n])) n += 1;
            p.rest = p.rest[n..];
            return n >= 3;
        }

        fn number(p: *Text, most: i32) ?i32 {
            var n: usize = 0;
            while (n < p.rest.len and std.ascii.isDigit(p.rest[n])) n += 1;
            const v = std.fmt.parseInt(i32, p.rest[0..n], 10) catch return null;
            p.rest = p.rest[n..];
            return if (v > most) null else v;
        }

        fn time(p: *Text) ?i32 {
            const minus = p.accept('-');
            if (!minus) _ = p.accept('+');
            var v = (p.number(167) orelse return null) * 3600;
            if (p.accept(':')) v += (p.number(59) orelse return null) * 60;
            if (p.accept(':')) v += p.number(59) orelse return null;
            return if (minus) -v else v;
        }

        fn day(p: *Text) ?Day {
            if (!p.accept(',')) return null;
            var d: Day = undefined;
            if (p.accept('M')) {
                const month = p.number(12) orelse return null;
                if (month == 0 or !p.accept('.')) return null;
                const week = p.number(5) orelse return null;
                if (week == 0 or !p.accept('.')) return null;
                d = .{ .kind = .{ .month = .{ .month = @intCast(month), .week = @intCast(week), .weekday = @intCast(p.number(6) orelse return null) } } };
            } else if (p.accept('J')) {
                d = .{ .kind = .{ .julian = p.number(365) orelse return null } };
            } else d = .{ .kind = .{ .day = p.number(365) orelse return null } };
            if (p.accept('/')) d.time = p.time() orelse return null;
            return d;
        }
    };
};

/// The zones that a database has used. They stay where they are until it ends.
pub const Zones = struct {
    list: std.ArrayList(*const Zone) = .empty,
    memory: std.heap.ArenaAllocator.State = .{},
    /// What SET TimeZone says.
    session: *const Zone = &utc,

    pub fn deinit(z: *Zones, gpa: Allocator) void {
        z.list.deinit(gpa);
        z.memory.promote(gpa).deinit();
    }

    /// Null if there is no zone of this name, or if the system has no files about zones.
    pub fn find(z: *Zones, gpa: Allocator, io: std.Io, name: []const u8) Allocator.Error!?*const Zone {
        if (known(z.list.items, name)) |old| return old;
        if (name.len == 0 or name.len > 60 or name[0] == '/' or std.mem.indexOf(u8, name, "..") != null) return null;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "/_+-", c) == null) return null;
        if (@import("builtin").os.tag == .freestanding) return null;
        var buffer: [100]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "/usr/share/zoneinfo/{s}", .{name}) catch return null;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
        defer gpa.free(bytes);
        try z.list.ensureUnusedCapacity(gpa, 1);
        var arena = z.memory.promote(gpa);
        defer z.memory = arena.state;
        const new = try read(arena.allocator(), bytes, name) orelse return null;
        z.list.appendAssumeCapacity(new);
        return new;
    }
};

/// Null if these are not the bytes of a zone file.
fn read(arena: Allocator, bytes: []const u8, name: []const u8) Allocator.Error!?*const Zone {
    // Its counts say how much memory is needed, and so they are checked first.
    if (bytes.len < 44) return null;
    var reader: std.Io.Reader = .fixed(bytes);
    var limited: std.heap.ArenaAllocator = .init(arena);
    defer limited.deinit();
    if (!countsFit(bytes)) return null;
    const file = std.tz.Tz.parse(limited.allocator(), &reader) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    const changes = try arena.alloc(Change, file.transitions.len);
    for (changes, file.transitions, 0..) |*to, from, i| {
        to.* = .{ .at = from.ts, .offset = from.timetype.offset };
        if (i > 0 and to.at <= changes[i - 1].at) return null;
    }
    // Nothing on earth is further from UTC than a day.
    for (file.timetypes) |t| if (@abs(@as(i64, t.offset)) > 86_400) return null;
    const new = try arena.create(Zone);
    new.* = .{ .name = try arena.dupe(u8, name), .parts = .{ .zone = new }, .changes = changes, .first = file.timetypes[0].offset };
    if (file.footer) |f| new.rule = Rule.parse(f);
    return new;
}

fn countsFit(bytes: []const u8) bool {
    var at: usize = 0;
    var size: usize = 4;
    for (0..2) |_| {
        if (bytes.len - at < 44) return false;
        const counts = bytes[at + 20 ..][0..24];
        var n: [6]usize = undefined;
        for (&n, 0..) |*to, i| {
            to.* = std.mem.readInt(u32, counts[i * 4 ..][0..4], .big);
            if (to.* > bytes.len) return false;
        }
        const total = 44 + n[3] * (size + 1) + n[4] * 6 + n[5] + n[2] * (size + 4) + n[1] + n[0];
        if (total > bytes.len - at) return false;
        if (bytes[at + 4] == 0) return true;
        at += total;
        size = 8;
    }
    return true;
}

test Rule {
    const testing = std.testing;
    const zurich: Zone = .{ .name = "", .parts = .{}, .first = 3600, .rule = Rule.parse("CET-1CEST,M3.5.0,M10.5.0/3").? };
    // 2060-07-01 and 2060-01-01 at noon in UTC.
    const july = table.readTimestamp("2060-07-01 12:00:00").?;
    const january = table.readTimestamp("2060-01-01 12:00:00").?;
    try testing.expectEqual(july + 7200 * second, zurich.toLocal(july));
    try testing.expectEqual(january + 3600 * second, zurich.toLocal(january));
    // The hour that is left out, and the one that is there twice.
    const cases = [_][2][]const u8{ .{ "2024-03-31 02:30:00", "2024-03-31 01:30:00" }, .{ "2024-10-27 02:30:00", "2024-10-27 01:30:00" }, .{ "2024-10-27 01:30:00", "2024-10-26 23:30:00" }, .{ "2024-03-31 03:00:00", "2024-03-31 01:00:00" } };
    for (cases) |c| try testing.expectEqual(table.readTimestamp(c[1]).?, zurich.toUtc(table.readTimestamp(c[0]).?));
    const south: Zone = .{ .name = "", .parts = .{}, .rule = Rule.parse("AEST-10AEDT,M10.1.0,M4.1.0/3").? };
    try testing.expectEqual(january + 11 * 3600 * second, south.toLocal(january));
    try testing.expectEqual(july + 10 * 3600 * second, south.toLocal(july));
    try testing.expectEqual(@as(i32, 12600), Rule.parse("<+0330>-3:30").?.standard);
    for ([_][]const u8{ "", "C", "CET", "CET-1CEST", "CET-1CEST,M3.5.0", "CET-1CEST,M13.5.0,M1.1.1", "CET-1CEST,M3.5.0,M10.5.0/3x", "<CET-1" }) |bad| try testing.expect(Rule.parse(bad) == null);
}

test "a damaged zone file does not crash" {
    const testing = std.testing;
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(testing.allocator);
    // Both halves have two kinds of time and two changes.
    for ([_]usize{ 4, 8 }) |size| {
        try file.appendSlice(testing.allocator, "TZif2" ++ "\x00" ** 15);
        for ([_]u32{ 0, 0, 0, 2, 2, 8 }) |n| try file.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, n)));
        for ([_]i64{ 1000, 2000 }) |at| try file.appendSlice(testing.allocator, std.mem.toBytes(std.mem.nativeToBig(i64, at))[8 - size ..]);
        try file.appendSlice(testing.allocator, &.{ 1, 0 });
        for ([_]i32{ 3600, 7200 }, 0..) |offset, i| {
            try file.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(i32, offset)));
            try file.appendSlice(testing.allocator, &.{ @intCast(i), @intCast(i * 4) });
        }
        try file.appendSlice(testing.allocator, "ABC\x00DEF\x00");
    }
    try file.appendSlice(testing.allocator, "\nCET-1CEST,M3.5.0,M10.5.0/3\n");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const right = (try read(arena.allocator(), file.items, "x")).?;
    try testing.expectEqual(@as(i32, 7200), right.offsetAt(1500));
    try testing.expectEqual(@as(i32, 3600), right.offsetAt(500));
    try testing.expect(right.rule != null);
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    const bytes = try testing.allocator.dupe(u8, file.items);
    defer testing.allocator.free(bytes);
    for (0..20000) |_| {
        @memcpy(bytes, file.items);
        for (0..r.intRangeAtMost(usize, 1, 4)) |_| bytes[r.uintLessThan(usize, bytes.len)] = r.int(u8);
        _ = arena.reset(.retain_capacity);
        const z = try read(arena.allocator(), bytes[0..r.intRangeAtMost(usize, 0, bytes.len)], "x") orelse continue;
        for ([_]i64{ 0, 1_500_000_000, std.math.minInt(i64), std.math.maxInt(i64), table.max_days * table.day_micros }) |at| {
            _ = z.toLocal(at);
            _ = z.toUtc(at);
        }
    }
}
