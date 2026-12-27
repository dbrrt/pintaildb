const std = @import("std");
const scaupdb = @import("scaupdb");

const usage =
    \\usage: scaupdb [options] <file.sql>
    \\       scaupdb [options] -c "<sql>"
    \\
    \\  --database F  open the database file F, or make it, and use it
    \\  --threads N   threads for a query (default: all)
    \\  --repeat N    run every SELECT N times and print the last result
    \\  --profile     print the steps of every SELECT, with rows and milliseconds, to stderr
    \\  --timer       print the nanoseconds of every run to stderr
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var threads = std.Thread.getCpuCount() catch 1;
    var repeat: usize = 1;
    var timer = false;
    var profile = false;
    var text: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const more = i + 1 < args.len;
        if (std.mem.eql(u8, arg, "--timer")) {
            timer = true;
        } else if (std.mem.eql(u8, arg, "--profile")) {
            profile = true;
        } else if (more and (std.mem.eql(u8, arg, "--threads") or std.mem.eql(u8, arg, "--repeat"))) {
            i += 1;
            const n = std.fmt.parseInt(usize, args[i], 10) catch 0;
            if (n == 0) return fail("{s} needs a number above 0", .{arg});
            if (arg[2] == 't') threads = n else repeat = n;
        } else if (more and std.mem.eql(u8, arg, "--database")) {
            i += 1;
            path = args[i];
        } else if (more and std.mem.eql(u8, arg, "-c")) {
            i += 1;
            text = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-") and text == null) {
            text = std.Io.Dir.cwd().readFileAlloc(init.io, arg, init.arena.allocator(), .unlimited) catch |e|
                return fail("cannot read {s}: {s}", .{ arg, @errorName(e) });
        } else return fail("{s}", .{usage});
    }
    if (text == null) return fail("{s}", .{usage});

    var buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    var db: scaupdb.Database = .{ .gpa = init.gpa, .io = init.io, .threads = threads, .profile = profile };
    defer db.deinit();
    if (path) |p| open(&db, p) catch |e| return explain(&db, e);
    script(&db, init.io, text.?, repeat, timer, &stdout.interface) catch |e| {
        try stdout.interface.flush();
        return explain(&db, e);
    };
    try stdout.interface.flush();
    return 0;
}

fn open(db: *scaupdb.Database, path: []const u8) !void {
    try db.attach(path, null, false);
    try db.use(db.stores.items[0].name);
}

fn script(db: *scaupdb.Database, io: std.Io, text: []const u8, repeat: usize, timer: bool, out: *std.Io.Writer) !void {
    var parse_arena: std.heap.ArenaAllocator = .init(db.allocator());
    defer parse_arena.deinit();
    var parser = try db.parser(parse_arena.allocator(), text);
    while (true) {
        // Every run parses again, so that the time covers the whole query.
        const start = parser;
        var left = repeat;
        while (left > 0) : (left -= 1) {
            var arena: std.heap.ArenaAllocator = .init(db.allocator());
            defer arena.deinit();
            parser = start;
            const begin = std.Io.Timestamp.now(io, .awake);
            const statement = try parser.next() orelse return;
            const result = try db.execute(arena.allocator(), statement);
            const elapsed = begin.untilNow(io, .awake).toNanoseconds();
            if (timer) std.debug.print("{s} {d}\n", .{ @tagName(statement), elapsed });
            const r = result orelse break;
            if (left == 1) try r.writeCsv(out);
        }
    }
}

fn explain(db: *const scaupdb.Database, e: anyerror) u8 {
    if (e != error.Sql) return fail("{s}", .{@errorName(e)});
    var buffer: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    db.diag.write(&w) catch {};
    return fail("{s}", .{w.buffered()});
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print(fmt ++ "\n", args);
    return 1;
}
