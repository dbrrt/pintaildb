//! Threads that wait for work, so that a query does not start new ones for each of its steps.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Pool = struct {
    gpa: Allocator,
    io: std.Io,
    threads: []std.Thread,
    /// How many were asked for.
    wanted: usize,
    started: usize = 0,
    /// Changes when there is new work.
    turn: std.atomic.Value(u32) = .init(0),
    /// How many threads look at `job` right now. It must not change before this is 0.
    active: std.atomic.Value(u32) = .init(0),
    open: std.atomic.Value(bool) = .init(false),
    stop: bool = false,
    job: Job = undefined,

    const Job = struct {
        items: *anyopaque,
        count: usize,
        next: std.atomic.Value(usize),
        work: *const fn (items: *anyopaque, i: usize) void,
    };

    /// For `n` threads, one of which is the caller. If the system gives fewer, so be it.
    pub fn create(gpa: Allocator, io: std.Io, n: usize) Allocator.Error!*Pool {
        const p = try gpa.create(Pool);
        errdefer gpa.destroy(p);
        p.* = .{ .gpa = gpa, .io = io, .wanted = n, .threads = try gpa.alloc(std.Thread, n -| 1) };
        // A Wasm build is single-threaded, and spawn is a compile error there.
        if (builtin.single_threaded) {
            p.started = 0;
            return p;
        }
        for (p.threads, 0..) |*t, i| t.* = std.Thread.spawn(.{}, loop, .{p}) catch {
            p.started = i;
            return p;
        };
        p.started = p.threads.len;
        return p;
    }

    pub fn destroy(p: *Pool) void {
        p.stop = true;
        _ = p.turn.fetchAdd(1, .seq_cst);
        p.io.futexWake(u32, &p.turn.raw, std.math.maxInt(u32));
        for (p.threads[0..p.started]) |t| t.join();
        p.gpa.free(p.threads);
        p.gpa.destroy(p);
    }

    /// How many threads there are, with the caller.
    pub fn size(p: *const Pool) usize {
        return p.started + 1;
    }

    /// Runs `work` on every item and waits for the end. Only one thread may call this at a time.
    pub fn parallel(p: *Pool, comptime T: type, items: []T, comptime work: fn (*T) void) void {
        if (items.len <= 1 or p.started == 0) {
            for (items) |*item| work(item);
            return;
        }
        p.job = .{ .items = @ptrCast(items.ptr), .count = items.len, .next = .init(0), .work = struct {
            fn f(all: *anyopaque, i: usize) void {
                const list: [*]T = @ptrCast(@alignCast(all));
                work(&list[i]);
            }
        }.f };
        p.open.store(true, .seq_cst);
        _ = p.turn.fetchAdd(1, .seq_cst);
        p.io.futexWake(u32, &p.turn.raw, @intCast(@min(items.len - 1, p.started)));
        p.help();
        // Nobody new comes in, and those inside finish what they took.
        p.open.store(false, .seq_cst);
        var spins: usize = 0;
        while (true) {
            const active = p.active.load(.seq_cst);
            if (active == 0) return;
            spins += 1;
            if (spins < 1000) std.atomic.spinLoopHint() else p.io.futexWaitUncancelable(u32, &p.active.raw, active);
        }
    }

    fn help(p: *Pool) void {
        while (true) {
            const i = p.job.next.fetchAdd(1, .monotonic);
            if (i >= p.job.count) return;
            p.job.work(p.job.items, i);
        }
    }

    fn loop(p: *Pool) void {
        var seen: u32 = 0;
        while (true) {
            var spins: usize = 0;
            while (p.turn.load(.seq_cst) == seen) {
                // The next step of a query often comes within microseconds.
                spins += 1;
                if (spins < 2000) std.atomic.spinLoopHint() else p.io.futexWaitUncancelable(u32, &p.turn.raw, seen);
            }
            seen = p.turn.load(.seq_cst);
            if (p.stop) return;
            _ = p.active.fetchAdd(1, .seq_cst);
            if (p.open.load(.seq_cst)) p.help();
            if (p.active.fetchSub(1, .seq_cst) == 1) p.io.futexWake(u32, &p.active.raw, 1);
        }
    }
};

test "a pool runs every item once" {
    for ([_]usize{ 1, 2, 7 }) |n| {
        const p = try Pool.create(std.testing.allocator, std.testing.io, n);
        defer p.destroy();
        for (0..2000) |round| {
            var items: [20]usize = @splat(round);
            const used = items[0 .. round % 21];
            p.parallel(usize, used, struct {
                fn f(x: *usize) void {
                    x.* += 1;
                }
            }.f);
            for (used) |x| try std.testing.expectEqual(round + 1, x);
        }
    }
}
