const std = @import("std");
const scaupdb = @import("scaupdb");

const version = "0.0.1";
const usage =
    \\usage: scaupdb [options] [file.sql]
    \\
    \\Runs the statements of a file, of -c, or from standard input. Without any of them, it reads
    \\what you type, statement by statement.
    \\
    \\  -c "<sql>"    run these statements
    \\  --database F  open the database file F, or make it, and use it
    \\  --format X    how results look: csv, json, markdown or table. Also -csv, -json, -markdown
    \\                (default: csv, and table for what you type)
    \\  --shell       read line by line, with .tables, .schema, .format, .help and .quit
    \\  --threads N   threads for a query (default: all)
    \\  --repeat N    run every SELECT N times and print the last result
    \\  --profile     print the steps of every SELECT, with rows and milliseconds, to stderr
    \\  --timer       print the nanoseconds of every run to stderr
    \\  --version     print the version
    \\  --help        print this
;
const commands =
    \\.tables          the tables and views
    \\.schema [NAME]   the statements that make them
    \\.format X        csv, json, markdown or table
    \\.read FILE       run the statements of a file
    \\.quit            leave, like .exit
    \\
    \\Everything else is SQL, and runs at the semicolon.
    \\
;
const Format = scaupdb.Result.Format;

const Session = struct {
    db: scaupdb.Database,
    io: std.Io,
    out: *std.Io.Writer,
    format: Format = .csv,
    repeat: usize = 1,
    timer: bool = false,

    fn script(s: *Session, text: []const u8) !void {
        const db = &s.db;
        var parse_arena: std.heap.ArenaAllocator = .init(db.allocator());
        defer parse_arena.deinit();
        var parser = try db.parser(parse_arena.allocator(), text);
        while (true) {
            // Every run parses again, so that the time covers the whole query.
            const start = parser;
            var left = s.repeat;
            while (left > 0) : (left -= 1) {
                var arena: std.heap.ArenaAllocator = .init(db.allocator());
                defer arena.deinit();
                parser = start;
                const begin = std.Io.Timestamp.now(s.io, .awake);
                const statement = try parser.next() orelse return;
                const result = try db.execute(arena.allocator(), statement);
                const elapsed = begin.untilNow(s.io, .awake).toNanoseconds();
                if (s.timer) std.debug.print("{s} {d}\n", .{ @tagName(statement), elapsed });
                const r = result orelse break;
                if (left == 1) try r.print(db.allocator(), s.out, s.format);
            }
        }
    }

    /// Reads statements and dot commands line by line. Errors do not end it. Gives how many
    /// there were.
    fn shell(s: *Session, in: *std.Io.Reader, prompts: bool) !usize {
        const gpa = s.db.gpa;
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        var errors: usize = 0;
        while (true) {
            if (prompts) try s.out.writeAll(if (text.written().len == 0) "scaupdb> " else "    ...> ");
            try s.out.flush();
            const before = text.written().len;
            _ = try in.streamDelimiterEnding(&text.writer, '\n');
            const at_end = in.bufferedLen() == 0;
            if (!at_end) {
                in.toss(1);
                try text.writer.writeByte('\n');
            }
            const line = std.mem.trim(u8, text.written()[before..], " \t\r\n");
            if (std.mem.trim(u8, text.written()[0..before], " \t\r\n").len == 0 and std.mem.startsWith(u8, line, ".")) {
                const go_on = s.command(line) catch |e| again: {
                    errors += 1;
                    try s.out.flush();
                    _ = explain(&s.db, e);
                    break :again true;
                };
                text.clearRetainingCapacity();
                if (!go_on) break;
            } else if (at_end or endsStatement(text.written())) {
                s.script(text.written()) catch |e| {
                    errors += 1;
                    try s.out.flush();
                    _ = explain(&s.db, e);
                };
                text.clearRetainingCapacity();
            }
            if (at_end) break;
        }
        if (prompts) try s.out.writeByte('\n');
        return errors;
    }

    /// Whether the shell goes on after it.
    fn command(s: *Session, line: []const u8) !bool {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const name = words.next().?;
        const given = std.mem.trim(u8, words.rest(), " \t;");
        const is = std.mem.eql;
        if (is(u8, name, ".quit") or is(u8, name, ".exit")) return false;
        var arena_state: std.heap.ArenaAllocator = .init(s.db.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (is(u8, name, ".help")) {
            try s.out.writeAll(commands);
        } else if (is(u8, name, ".tables")) {
            for (try s.db.tableNames(arena)) |table| try s.out.print("{s}\n", .{table});
        } else if (is(u8, name, ".schema")) {
            var all: std.Io.Writer.Allocating = .init(arena);
            try s.db.writeSchema(arena, &all.writer);
            var statements = std.mem.tokenizeSequence(u8, all.written(), ";\n");
            while (statements.next()) |statement| {
                const start = statement[0 .. std.mem.indexOfScalar(u8, statement, '(') orelse statement.len];
                if (given.len == 0 or std.ascii.findIgnoreCase(start, given) != null) try s.out.print("{s};\n", .{statement});
            }
        } else if (is(u8, name, ".format") or is(u8, name, ".mode")) {
            s.format = std.meta.stringToEnum(Format, given) orelse return s.db.diag.fail("the formats are csv, json, markdown and table", .{});
        } else if (is(u8, name, ".read")) {
            const text = std.Io.Dir.cwd().readFileAlloc(s.io, given, arena, .unlimited) catch |e|
                return s.db.diag.fail("cannot read {s}: {s}", .{ given, @errorName(e) });
            try s.script(text);
        } else return s.db.diag.fail("there is no command {s}. .help lists them", .{name});
        return true;
    }
};

/// Whether the text has a semicolon at its end that is not inside of quotes or a comment.
fn endsStatement(text: []const u8) bool {
    var i: usize = 0;
    var ends = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (std.ascii.isWhitespace(c)) continue;
        if (std.mem.startsWith(u8, text[i..], "--")) {
            i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse return ends;
        } else if (std.mem.startsWith(u8, text[i..], "/*")) {
            i = 1 + (std.mem.indexOfPos(u8, text, i + 2, "*/") orelse return false);
        } else if (c == '\'' or c == '"') {
            i = std.mem.indexOfScalarPos(u8, text, i + 1, c) orelse return false;
            ends = false;
        } else ends = c == ';';
    }
    return ends;
}

test endsStatement {
    for ([_][]const u8{ "SELECT 1;", "SELECT ';'; -- done", "SELECT 1; /* ; */\n", "SELECT 'it''s';" }) |t| try std.testing.expect(endsStatement(t));
    for ([_][]const u8{ "", "SELECT 1", "SELECT ';", "SELECT 1 -- ;", "SELECT 1; /* a", "SELECT 1; SELECT" }) |t| try std.testing.expect(!endsStatement(t));
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var threads = std.Thread.getCpuCount() catch 1;
    var profile = false;
    var interactive = false;
    var format: ?Format = null;
    var text: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    var s: Session = .{ .db = undefined, .io = init.io, .out = out };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const more = i + 1 < args.len;
        const is = std.mem.eql;
        if (is(u8, arg, "--timer")) {
            s.timer = true;
        } else if (is(u8, arg, "--profile")) {
            profile = true;
        } else if (is(u8, arg, "--shell")) {
            interactive = true;
        } else if (is(u8, arg, "--version")) {
            try out.print("scaupdb {s}\n", .{version});
            try out.flush();
            return 0;
        } else if (is(u8, arg, "--help") or is(u8, arg, "-h")) {
            try out.writeAll(usage ++ "\n");
            try out.flush();
            return 0;
        } else if (is(u8, arg, "-csv") or is(u8, arg, "-json") or is(u8, arg, "-markdown") or is(u8, arg, "-table")) {
            format = std.meta.stringToEnum(Format, arg[1..]).?;
        } else if (more and is(u8, arg, "--format")) {
            i += 1;
            format = std.meta.stringToEnum(Format, args[i]) orelse return fail("--format needs csv, json, markdown or table", .{});
        } else if (more and (is(u8, arg, "--threads") or is(u8, arg, "--repeat"))) {
            i += 1;
            const n = std.fmt.parseInt(usize, args[i], 10) catch 0;
            if (n == 0) return fail("{s} needs a number above 0", .{arg});
            if (arg[2] == 't') threads = n else s.repeat = n;
        } else if (more and is(u8, arg, "--database")) {
            i += 1;
            path = args[i];
        } else if (more and is(u8, arg, "-c")) {
            i += 1;
            text = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-") and text == null) {
            text = std.Io.Dir.cwd().readFileAlloc(init.io, arg, init.arena.allocator(), .unlimited) catch |e|
                return fail("cannot read {s}: {s}", .{ arg, @errorName(e) });
        } else return fail("{s}", .{usage});
    }

    const stdin = std.Io.File.stdin();
    var in_buffer: [16 * 1024]u8 = undefined;
    var reader = stdin.readerStreaming(init.io, &in_buffer);
    const person = text == null and (stdin.isTty(init.io) catch false);
    if (text == null and !person and !interactive) {
        text = reader.interface.allocRemaining(init.arena.allocator(), .unlimited) catch |e| return fail("cannot read the statements: {s}", .{@errorName(e)});
    }
    s.format = format orelse if (person) .table else .csv;
    s.db = .{ .gpa = init.gpa, .io = init.io, .threads = threads, .profile = profile };
    defer s.db.deinit();
    if (path) |p| open(&s.db, p) catch |e| return explain(&s.db, e);
    if (text) |t| s.script(t) catch |e| {
        try out.flush();
        return explain(&s.db, e);
    };
    if (text == null or interactive) {
        if (person) try out.print("scaupdb {s}. .help lists the commands, .quit leaves.\n", .{version});
        const errors = try s.shell(&reader.interface, person);
        try out.flush();
        // A program that sends statements wants to know. A person has seen it.
        return @intFromBool(errors > 0 and !person);
    }
    try out.flush();
    return 0;
}

fn open(db: *scaupdb.Database, path: []const u8) !void {
    try db.attach(path, null, false);
    try db.use(db.stores.items[0].name);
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
