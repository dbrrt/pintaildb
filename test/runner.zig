//! Runs every n-th unit test, so that `zig build test` can run several parts at the same time. The
//! checks are those of Zig's own runner: errors, leaks and logged errors all fail.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

pub const std_options: std.Options = .{ .logFn = log };
pub const panic = std.debug.FullPanic(panicked);

/// A test that takes longer gets a line of its own.
const slow_seconds = 10;

var logged: usize = 0;
var current: []const u8 = "no test";

pub fn main(init: std.process.Init.Minimal) !void {
    var buffer: [8192]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const args = try init.args.toSlice(fixed.allocator());
    const part = if (args.len > 2) try std.fmt.parseInt(usize, args[1], 10) else 0;
    const parts = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 1;
    // Also names each test before it starts, to find one that never ends.
    const verbose = args.len > 3 and std.mem.eql(u8, args[3], "-v");
    const clock = std.Io.Threaded.global_single_threaded.io();

    var failed: usize = 0;
    for (builtin.test_functions, 0..) |t, i| {
        if (i % parts != part) continue;
        current = t.name;
        if (verbose) std.debug.print("{s}\n", .{t.name});
        testing.allocator_instance = .{};
        testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
        testing.log_level = .warn;
        testing.environ = init.environ;
        const start = std.Io.Clock.awake.now(clock);
        const result = t.func();
        if (result) |_| {} else |e| if (e != error.SkipZigTest) {
            failed += 1;
            std.debug.print("{s}: FAIL ({t})\n", .{ t.name, e });
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
        }
        testing.io_instance.deinit();
        if (testing.allocator_instance.deinit() == .leak) {
            failed += 1;
            std.debug.print("{s}: LEAK\n", .{t.name});
        }
        const seconds = start.durationTo(std.Io.Clock.awake.now(clock)).toSeconds();
        if (seconds >= slow_seconds) std.debug.print("{s}: {d} s\n", .{ t.name, seconds });
    }
    if (logged > 0) std.debug.print("{d} errors were logged\n", .{logged});
    if (failed > 0 or logged > 0) std.process.exit(1);
}

fn panicked(message: []const u8, address: ?usize) noreturn {
    std.debug.print("{s}: CRASH\n", .{current});
    std.debug.defaultPanic(message, address);
}

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (level == .err) logged += 1;
    if (@intFromEnum(level) <= @intFromEnum(testing.log_level)) std.debug.print("[" ++ @tagName(scope) ++ "] " ++ format ++ "\n", args);
}
