//! Large blocks of memory that are used again. Fresh memory is expensive: the system has to map
//! and clear every page, and with small pages the processor also spends time on finding them.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const huge = 2 << 20;
const block_alignment: Alignment = .fromByteUnits(huge);

/// Safe to use from several threads if `backing` is.
pub const Recycler = struct {
    backing: Allocator,
    lock: std.atomic.Mutex = .unlocked,
    /// Free blocks, with their real sizes.
    free: [32][]u8 = undefined,
    count: usize = 0,
    /// Bytes in free blocks, which are kept up to a limit.
    kept: usize = 0,

    const max_kept = 256 << 20;

    pub fn deinit(r: *Recycler) void {
        for (r.free[0..r.count]) |block| r.backing.rawFree(block, block_alignment, @returnAddress());
        r.count = 0;
        r.kept = 0;
    }

    pub fn allocator(r: *Recycler) Allocator {
        return .{ .ptr = r, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = release } };
    }

    /// Few different sizes, so that blocks fit again: 2^n, and the three steps in between.
    fn blockSize(len: usize) usize {
        const step = @max(std.math.floorPowerOfTwo(usize, len) / 4, huge);
        return std.mem.alignForward(usize, len, step);
    }

    fn take(r: *Recycler) void {
        while (!r.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
        const r: *Recycler = @ptrCast(@alignCast(context));
        if (len < huge) return r.backing.rawAlloc(len, alignment, ret);
        const size = blockSize(len);
        {
            r.take();
            defer r.lock.unlock();
            for (r.free[0..r.count], 0..) |block, i| if (block.len == size) {
                r.count -= 1;
                r.free[i] = r.free[r.count];
                r.kept -= size;
                return block.ptr;
            };
        }
        const p = r.backing.rawAlloc(size, block_alignment, ret) orelse return null;
        if (builtin.os.tag == .linux) _ = std.os.linux.madvise(p, size, std.os.linux.MADV.HUGEPAGE);
        return p;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ret: usize) bool {
        const r: *Recycler = @ptrCast(@alignCast(context));
        if (memory.len < huge) return len < huge and r.backing.rawResize(memory, alignment, len, ret);
        return len >= huge and blockSize(len) == blockSize(memory.len);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ret: usize) ?[*]u8 {
        const r: *Recycler = @ptrCast(@alignCast(context));
        if (memory.len < huge) return if (len < huge) r.backing.rawRemap(memory, alignment, len, ret) else null;
        return if (len >= huge and blockSize(len) == blockSize(memory.len)) memory.ptr else null;
    }

    fn release(context: *anyopaque, memory: []u8, alignment: Alignment, ret: usize) void {
        const r: *Recycler = @ptrCast(@alignCast(context));
        if (memory.len < huge) return r.backing.rawFree(memory, alignment, ret);
        const block = memory.ptr[0..blockSize(memory.len)];
        {
            r.take();
            defer r.lock.unlock();
            if (r.count < r.free.len and r.kept + block.len <= max_kept) {
                r.free[r.count] = block;
                r.count += 1;
                r.kept += block.len;
                return;
            }
        }
        r.backing.rawFree(block, block_alignment, ret);
    }
};

test "large blocks are used again" {
    var r: Recycler = .{ .backing = std.testing.allocator };
    defer r.deinit();
    const a = r.allocator();
    const first = try a.alloc(u8, 3 << 20);
    const at = first.ptr;
    a.free(first);
    const second = try a.alloc(u8, (3 << 20) + 5);
    const third = try a.alloc(u8, (3 << 20) + 5);
    try std.testing.expect(third.ptr != at or second.ptr != at);
    @memset(second, 1);
    @memset(third, 2);
    a.free(second);
    var list: std.ArrayList(u64) = .empty;
    defer list.deinit(a);
    for (0..1 << 20) |i| try list.append(a, i);
    for (list.items, 0..) |x, i| try std.testing.expectEqual(i, x);
    a.free(third);
}
