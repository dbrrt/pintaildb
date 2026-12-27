//! A single-thread query entry for the browser. It does not open host files.
const std = @import("std");
const scaupdb = @import("scaupdb");

var gpa = std.heap.wasm_allocator;
var db: scaupdb.Database = undefined;
var ready = false;
var sql_buf: [64 * 1024]u8 = undefined;
var out_buf: [256 * 1024]u8 = undefined;
var out_len: usize = 0;
var err_buf: [2048]u8 = undefined;
var err_len: usize = 0;

fn ensure() void {
    if (ready) return;
    db = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .threads = 1 };
    ready = true;
}

export fn scaupdb_sql_ptr() [*]u8 {
    return &sql_buf;
}

export fn scaupdb_sql_cap() usize {
    return sql_buf.len;
}

export fn scaupdb_query(len: usize) i32 {
    ensure();
    out_len = 0;
    err_len = 0;
    if (len > sql_buf.len) {
        writeErr("the SQL is too long");
        return -1;
    }
    const sql = sql_buf[0..len];
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var parser = db.parser(arena.allocator(), sql) catch {
        writeDiagnostic();
        return -1;
    };
    var wrote = false;
    while (parser.next() catch {
        writeDiagnostic();
        return -1;
    }) |statement| {
        var run_arena: std.heap.ArenaAllocator = .init(gpa);
        defer run_arena.deinit();
        const result = db.execute(run_arena.allocator(), statement) catch |e| {
            if (e == error.Sql) writeDiagnostic() else writeErr(@errorName(e));
            return -1;
        };
        if (result) |r| {
            var writer: std.Io.Writer = .fixed(&out_buf);
            r.writeCsv(&writer) catch {
                writeErr("the result is too large");
                return -1;
            };
            out_len = writer.end;
            wrote = true;
        }
    }
    return if (wrote) @intCast(out_len) else 0;
}

export fn scaupdb_out_ptr() [*]const u8 {
    return &out_buf;
}

export fn scaupdb_err_ptr() [*]const u8 {
    return &err_buf;
}

export fn scaupdb_err_len() usize {
    return err_len;
}

fn writeErr(msg: []const u8) void {
    const n = @min(msg.len, err_buf.len);
    @memcpy(err_buf[0..n], msg[0..n]);
    err_len = n;
}

fn writeDiagnostic() void {
    var writer: std.Io.Writer = .fixed(&err_buf);
    db.diag.write(&writer) catch {};
    err_len = writer.end;
}
