//! Regular expressions in the syntax of RE2, without look around and references back. A search takes
//! time in proportion to the text and to the pattern, whatever they are.
const std = @import("std");
const unicode = @import("unicode.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{ BadPattern, OutOfMemory };
pub const Options = struct { ignore_case: bool = false, dot_all: bool = false, multiline: bool = false, literal: bool = false, whole: bool = false };

const Range = struct { u21, u21 };
const Assert = enum { text_start, text_end, line_start, line_end, word, not_word };
const Step = union(enum) {
    set: struct { ranges: []const Range, not: bool, fold: bool },
    /// Tries `first` before the other.
    split: struct { first: u32, second: u32 },
    jump: u32,
    save: u32,
    assert: Assert,
    done,
};

const Tree = union(enum) {
    nothing,
    set: @FieldType(Step, "set"),
    assert: Assert,
    all: []const *const Tree,
    any: []const *const Tree,
    repeat: struct { what: *const Tree, min: u32, max: ?u32, lazy: bool },
    group: struct { what: *const Tree, index: u32 },
};

const max_steps = 20_000;

pub const Regex = struct {
    steps: []const Step,
    /// With the whole match, which is the first.
    groups: u32,

    pub fn init(arena: Allocator, pattern: []const u8, options: Options) Error!Regex {
        var p: Parser = .{ .arena = arena, .text = pattern, .options = options };
        var tree = if (options.literal) try p.literal() else try p.alternatives();
        if (p.at < pattern.len) return error.BadPattern;
        if (options.whole) tree = try p.new(.{ .all = try arena.dupe(*const Tree, &.{ try p.new(.{ .assert = .text_start }), tree, try p.new(.{ .assert = .text_end }) }) });
        var e: Emitter = .{ .arena = arena };
        try e.emit(try p.new(.{ .group = .{ .what = tree, .index = 0 } }));
        try e.add(.done);
        return .{ .steps = e.steps.items, .groups = p.groups };
    }

    pub fn deinit(_: Regex) void {}
};

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    options: Options,
    at: usize = 0,
    groups: u32 = 1,
    depth: usize = 0,

    fn new(p: *Parser, t: Tree) Error!*const Tree {
        const node = try p.arena.create(Tree);
        node.* = t;
        return node;
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.at < p.text.len) p.text[p.at] else null;
    }

    fn take(p: *Parser, c: u8) bool {
        if (p.peek() != c) return false;
        p.at += 1;
        return true;
    }

    fn character(p: *Parser) Error!u21 {
        if (p.at == p.text.len) return error.BadPattern;
        const c, const n = unicode.decode(p.text[p.at..]);
        p.at += n;
        return c;
    }

    fn one(p: *Parser, c: u21) Error!*const Tree {
        return p.new(.{ .set = .{ .ranges = try p.arena.dupe(Range, &.{.{ c, c }}), .not = false, .fold = p.options.ignore_case } });
    }

    fn literal(p: *Parser) Error!*const Tree {
        var list: std.ArrayList(*const Tree) = .empty;
        while (p.at < p.text.len) try list.append(p.arena, try p.one(try p.character()));
        return p.new(.{ .all = list.items });
    }

    fn alternatives(p: *Parser) Error!*const Tree {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 100) return error.BadPattern;
        // Flags inside of a group end with it.
        const before = p.options;
        defer p.options = before;
        var list: std.ArrayList(*const Tree) = .empty;
        while (true) {
            try list.append(p.arena, try p.sequence());
            if (!p.take('|')) break;
        }
        return if (list.items.len == 1) list.items[0] else p.new(.{ .any = list.items });
    }

    fn sequence(p: *Parser) Error!*const Tree {
        var list: std.ArrayList(*const Tree) = .empty;
        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            var item = try p.atom() orelse continue;
            var repeated = false;
            while (p.peek()) |r| {
                var min: u32 = 0;
                var max: ?u32 = null;
                switch (r) {
                    '*' => p.at += 1,
                    '+' => {
                        p.at += 1;
                        min = 1;
                    },
                    '?' => {
                        p.at += 1;
                        max = 1;
                    },
                    '{' => {
                        const start = p.at;
                        p.at += 1;
                        if (p.number()) |n| {
                            min = n;
                            max = n;
                            if (p.take(',')) max = p.number();
                            if (p.take('}')) {
                                if (min > 1000 or (max orelse 0) > 1000 or (max != null and max.? < min)) return error.BadPattern;
                            } else p.at = start;
                        } else p.at = start;
                        if (p.at == start) {
                            // It stands for itself.
                            try list.append(p.arena, item);
                            p.at += 1;
                            item = try p.one('{');
                            repeated = false;
                            continue;
                        }
                    },
                    else => break,
                }
                if (repeated) return error.BadPattern; // as in RE2, a** is an error
                repeated = true;
                item = try p.new(.{ .repeat = .{ .what = item, .min = min, .max = max, .lazy = p.take('?') } });
            }
            try list.append(p.arena, item);
        }
        return if (list.items.len == 1) list.items[0] else p.new(.{ .all = list.items });
    }

    fn number(p: *Parser) ?u32 {
        const start = p.at;
        while (p.peek()) |c| : (p.at += 1) if (!std.ascii.isDigit(c)) break;
        return std.fmt.parseInt(u32, p.text[start..p.at], 10) catch null;
    }

    /// Null for flags, which match nothing by themselves.
    fn atom(p: *Parser) Error!?*const Tree {
        const c = try p.character();
        switch (c) {
            '(' => {
                if (p.take('?')) {
                    if (p.take('P') or p.peek() == '<') {
                        if (!p.take('<')) return error.BadPattern;
                        const end = std.mem.indexOfScalarPos(u8, p.text, p.at, '>') orelse return error.BadPattern;
                        if (end == p.at) return error.BadPattern;
                        for (p.text[p.at..end]) |x| if (!std.ascii.isAlphanumeric(x) and x != '_') return error.BadPattern;
                        p.at = end + 1;
                        return try p.group();
                    }
                    const before = p.options;
                    var on = true;
                    while (true) {
                        const flag = p.peek() orelse return error.BadPattern;
                        p.at += 1;
                        switch (flag) {
                            'i' => p.options.ignore_case = on,
                            's' => p.options.dot_all = on,
                            'm' => p.options.multiline = on,
                            '-' => on = false,
                            ')' => return null,
                            ':' => break,
                            else => return error.BadPattern,
                        }
                    }
                    const inner = try p.alternatives();
                    p.options = before;
                    if (!p.take(')')) return error.BadPattern;
                    return inner;
                }
                return try p.group();
            },
            ')' => return error.BadPattern,
            '*', '+', '?' => return error.BadPattern,
            '.' => return try p.new(.{ .set = .{ .ranges = if (p.options.dot_all) &.{} else &.{.{ '\n', '\n' }}, .not = true, .fold = false } }),
            '^' => return try p.new(.{ .assert = if (p.options.multiline) .line_start else .text_start }),
            '$' => return try p.new(.{ .assert = if (p.options.multiline) .line_end else .text_end }),
            '[' => return try p.class(),
            '\\' => {
                const next = p.peek() orelse return error.BadPattern;
                const assert: ?Assert = switch (next) {
                    'b' => .word,
                    'B' => .not_word,
                    'A' => .text_start,
                    'z' => .text_end,
                    else => null,
                };
                if (assert) |a| {
                    p.at += 1;
                    return try p.new(.{ .assert = a });
                }
                if (next == 'Q') {
                    const end = std.mem.indexOfPos(u8, p.text, p.at, "\\E") orelse p.text.len;
                    p.at += 1;
                    var list: std.ArrayList(*const Tree) = .empty;
                    while (p.at < end) try list.append(p.arena, try p.one(try p.character()));
                    if (p.at < p.text.len) p.at += 2;
                    return try p.new(.{ .all = list.items });
                }
                if (named(next)) |set| {
                    p.at += 1;
                    return try p.new(.{ .set = .{ .ranges = set[0], .not = set[1], .fold = false } });
                }
                return try p.one(try p.escaped());
            },
            else => return try p.one(c),
        }
    }

    fn group(p: *Parser) Error!*const Tree {
        const index = p.groups;
        p.groups += 1;
        const inner = try p.alternatives();
        if (!p.take(')')) return error.BadPattern;
        return p.new(.{ .group = .{ .what = inner, .index = index } });
    }

    /// \d and its like, and whether it is the opposite.
    fn named(c: u8) ?struct { []const Range, bool } {
        return switch (c) {
            'd', 'D' => .{ &.{.{ '0', '9' }}, c == 'D' },
            'w', 'W' => .{ &.{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } }, c == 'W' },
            's', 'S' => .{ &.{ .{ '\t', '\n' }, .{ '\x0c', '\r' }, .{ ' ', ' ' } }, c == 'S' },
            else => null,
        };
    }

    /// What follows a backslash.
    fn escaped(p: *Parser) Error!u21 {
        const c = try p.character();
        switch (c) {
            'n' => return '\n',
            't' => return '\t',
            'r' => return '\r',
            'f' => return 0x0c,
            'v' => return 0x0b,
            'a' => return 7,
            'x' => {
                const braces = p.take('{');
                const start = p.at;
                while (p.peek()) |h| : (p.at += 1) if (!std.ascii.isHex(h) or p.at - start == if (braces) @as(usize, 6) else 2) break;
                const v = std.fmt.parseInt(u21, p.text[start..p.at], 16) catch return error.BadPattern;
                if (v > 0x10ffff or (braces and !p.take('}')) or (!braces and p.at - start != 2)) return error.BadPattern;
                return v;
            },
            else => {
                // References back, \pL and others are not there.
                if (c < 0x80 and std.ascii.isAlphanumeric(@intCast(c))) return error.BadPattern;
                return c;
            },
        }
    }

    fn class(p: *Parser) Error!*const Tree {
        const not = p.take('^');
        var list: std.ArrayList(Range) = .empty;
        var first = true;
        while (first or p.peek() != ']') {
            first = false;
            if (std.mem.startsWith(u8, p.text[p.at..], "[:")) {
                const end = std.mem.indexOfPos(u8, p.text, p.at, ":]") orelse return error.BadPattern;
                const name = p.text[p.at + 2 .. end];
                p.at = end + 2;
                const posix = .{
                    .{ "alpha", &[_]Range{ .{ 'A', 'Z' }, .{ 'a', 'z' } } },                               .{ "digit", &[_]Range{.{ '0', '9' }} },
                    .{ "alnum", &[_]Range{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ 'a', 'z' } } },                .{ "upper", &[_]Range{.{ 'A', 'Z' }} },
                    .{ "lower", &[_]Range{.{ 'a', 'z' }} },                                                .{ "space", &[_]Range{ .{ '\t', '\r' }, .{ ' ', ' ' } } },
                    .{ "punct", &[_]Range{ .{ '!', '/' }, .{ ':', '@' }, .{ '[', '`' }, .{ '{', '~' } } },
                };
                inline for (posix) |x| {
                    if (std.mem.eql(u8, name, x[0])) {
                        try list.appendSlice(p.arena, x[1]);
                        break;
                    }
                } else return error.BadPattern;
                continue;
            }
            var low = try p.character();
            if (low == '\\') {
                if (named(p.peek() orelse return error.BadPattern)) |set| {
                    p.at += 1;
                    if (!set[1]) {
                        try list.appendSlice(p.arena, set[0]);
                    } else {
                        var from: u21 = 0;
                        for (set[0]) |r| {
                            if (r[0] > from) try list.append(p.arena, .{ from, r[0] - 1 });
                            from = r[1] + 1;
                        }
                        try list.append(p.arena, .{ from, 0x10ffff });
                    }
                    continue;
                }
                low = try p.escaped();
            }
            var high = low;
            if (p.peek() == '-' and p.at + 1 < p.text.len and p.text[p.at + 1] != ']') {
                p.at += 1;
                high = try p.character();
                if (high == '\\') high = try p.escaped();
                if (high < low) return error.BadPattern;
            }
            try list.append(p.arena, .{ low, high });
        }
        p.at += 1;
        return p.new(.{ .set = .{ .ranges = list.items, .not = not, .fold = p.options.ignore_case } });
    }
};

const Emitter = struct {
    arena: Allocator,
    steps: std.ArrayList(Step) = .empty,

    fn add(e: *Emitter, s: Step) Error!void {
        if (e.steps.items.len >= max_steps) return error.BadPattern;
        try e.steps.append(e.arena, s);
    }

    fn here(e: *const Emitter) u32 {
        return @intCast(e.steps.items.len);
    }

    fn setSplit(e: *Emitter, at: u32, lazy: bool, in: u32, out: u32) void {
        e.steps.items[at] = .{ .split = if (lazy) .{ .first = out, .second = in } else .{ .first = in, .second = out } };
    }

    fn emit(e: *Emitter, t: *const Tree) Error!void {
        switch (t.*) {
            .nothing => {},
            .set => |s| try e.add(.{ .set = s }),
            .assert => |a| try e.add(.{ .assert = a }),
            .all => |list| for (list) |x| try e.emit(x),
            .any => |list| {
                const ends = try e.arena.alloc(u32, list.len);
                for (list, ends, 0..) |x, *end, i| {
                    const split = e.here();
                    const last = i + 1 == list.len;
                    if (!last) try e.add(.done); // is set below
                    try e.emit(x);
                    end.* = e.here();
                    if (last) break;
                    try e.add(.done);
                    e.setSplit(split, false, split + 1, e.here());
                }
                for (ends[0 .. ends.len - 1]) |end| e.steps.items[end] = .{ .jump = e.here() };
            },
            .group => |g| {
                try e.add(.{ .save = g.index * 2 });
                try e.emit(g.what);
                try e.add(.{ .save = g.index * 2 + 1 });
            },
            .repeat => |r| {
                for (0..if (r.max == null) r.min -| 1 else r.min) |_| try e.emit(r.what);
                if (r.max) |max| {
                    const splits = try e.arena.alloc(u32, max - r.min);
                    for (splits) |*s| {
                        s.* = e.here();
                        try e.add(.done);
                        try e.emit(r.what);
                    }
                    for (splits) |s| e.setSplit(s, r.lazy, s + 1, e.here());
                } else {
                    // As in RE2, what can be empty goes on after it, and not into itself again.
                    const skip = e.here();
                    if (r.min == 0) try e.add(.done);
                    const again = e.here();
                    try e.emit(r.what);
                    const split = e.here();
                    try e.add(.done);
                    e.setSplit(split, r.lazy, again, e.here());
                    if (r.min == 0) e.setSplit(skip, r.lazy, again, e.here());
                }
            },
        }
    }
};

/// Searches with one expression. Each thread needs its own.
pub const Searcher = struct {
    regex: Regex,
    now: List,
    next: List,
    stack: []Task,
    seen: []u32,
    round: u32 = 0,
    /// Where the groups of the last match are. `none` for those that are not in it.
    found: []usize,
    slots: []usize,

    pub const none = std.math.maxInt(usize);
    const List = struct { steps: []u32, slots: []usize, n: usize = 0 };
    const Task = union(enum) { visit: u32, restore: struct { slot: u32, value: usize } };

    pub fn init(arena: Allocator, regex: Regex) Allocator.Error!Searcher {
        const n = regex.steps.len;
        const width = regex.groups * 2;
        const seen = try arena.alloc(u32, n);
        @memset(seen, 0);
        return .{
            .regex = regex,
            .now = .{ .steps = try arena.alloc(u32, n), .slots = try arena.alloc(usize, n * width) },
            .next = .{ .steps = try arena.alloc(u32, n), .slots = try arena.alloc(usize, n * width) },
            .stack = try arena.alloc(Task, 2 * n + 2),
            .seen = seen,
            .found = try arena.alloc(usize, width),
            .slots = try arena.alloc(usize, width),
        };
    }

    /// Whether the text has a match at or after `start`.
    pub fn matches(s: *Searcher, text: []const u8, start: usize) bool {
        return s.search(text, start, false);
    }

    /// Looks for the first match and fills `found`.
    pub fn find(s: *Searcher, text: []const u8, start: usize) bool {
        return s.search(text, start, true);
    }

    fn search(s: *Searcher, text: []const u8, start: usize, comptime places: bool) bool {
        var at = start;
        var matched = false;
        s.now.n = 0;
        while (true) {
            // The first match that starts wins, so there are no new starts after it.
            if (!matched) {
                if (s.now.n == 0) s.newRound();
                @memset(s.slots, none);
                s.follow(&s.now, 0, text, at, places);
            }
            if (s.now.n == 0) return matched;
            const c: ?u21, const size: usize = if (at < text.len) unicode.decode(text[at..]) else .{ null, 1 };
            s.next.n = 0;
            s.newRound();
            const width = s.found.len;
            for (s.now.steps[0..s.now.n], 0..) |step, i| switch (s.regex.steps[step]) {
                .set => |set| if (c) |x| if (inSet(set, x)) {
                    if (places) @memcpy(s.slots, s.now.slots[i * width ..][0..width]);
                    s.follow(&s.next, step + 1, text, at + size, places);
                },
                .done => {
                    if (!places) return true;
                    @memcpy(s.found, s.now.slots[i * width ..][0..width]);
                    matched = true;
                    break; // the rest is less wanted
                },
                else => unreachable,
            };
            std.mem.swap(List, &s.now, &s.next);
            if (c == null) return matched;
            at += size;
        }
    }

    fn newRound(s: *Searcher) void {
        s.round +%= 1;
        if (s.round == 0) {
            @memset(s.seen, 0);
            s.round = 1;
        }
    }

    /// Adds the steps that are reached without another character.
    fn follow(s: *Searcher, list: *List, first: u32, text: []const u8, at: usize, comptime places: bool) void {
        const width = s.found.len;
        var n: usize = 1;
        s.stack[0] = .{ .visit = first };
        while (n > 0) {
            n -= 1;
            var step = switch (s.stack[n]) {
                .visit => |x| x,
                .restore => |r| {
                    s.slots[r.slot] = r.value;
                    continue;
                },
            };
            while (true) {
                if (s.seen[step] == s.round) break;
                s.seen[step] = s.round;
                switch (s.regex.steps[step]) {
                    .jump => |to| step = to,
                    .split => |x| {
                        s.stack[n] = .{ .visit = x.second };
                        n += 1;
                        step = x.first;
                    },
                    .save => |slot| {
                        if (places) {
                            s.stack[n] = .{ .restore = .{ .slot = slot, .value = s.slots[slot] } };
                            n += 1;
                            s.slots[slot] = at;
                        }
                        step += 1;
                    },
                    .assert => |a| {
                        if (!holds(a, text, at)) break;
                        step += 1;
                    },
                    .set, .done => {
                        list.steps[list.n] = step;
                        if (places) @memcpy(list.slots[list.n * width ..][0..width], s.slots);
                        list.n += 1;
                        break;
                    },
                }
            }
        }
    }

    fn inSet(set: @FieldType(Step, "set"), c: u21) bool {
        const in = within(set.ranges, c) or (set.fold and (within(set.ranges, unicode.lower(c)) or within(set.ranges, unicode.upper(c))));
        return in != set.not;
    }

    fn within(ranges: []const Range, c: u21) bool {
        for (ranges) |r| if (c >= r[0] and c <= r[1]) return true;
        return false;
    }

    fn holds(a: Assert, text: []const u8, at: usize) bool {
        const word = struct {
            fn at_(t: []const u8, i: usize) bool {
                return i < t.len and (std.ascii.isAlphanumeric(t[i]) or t[i] == '_');
            }
        }.at_;
        return switch (a) {
            .text_start => at == 0,
            .text_end => at == text.len,
            .line_start => at == 0 or text[at - 1] == '\n',
            .line_end => at == text.len or text[at] == '\n',
            .word, .not_word => ((at > 0 and word(text, at - 1)) != word(text, at)) == (a == .word),
        };
    }
};

test Regex {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The pattern, the text, and the place of the first match with its groups.
    const cases = .{
        .{ "a+b", "xaaab", "1-5" },                   .{ "(a*)(b)?", "aa", "0-2 0-2 -" },
        .{ "a|ab", "ab", "0-1" },                     .{ "(a|ab)(c|bcd)", "abcd", "0-4 0-1 1-4" },
        .{ "a{2,3}", "aaaa", "0-3" },                 .{ "a{2,3}?", "aaaa", "0-2" },
        .{ "x{,2}", "x{,2}", "0-5" },                 .{ "\\bfoo\\b", "a foo b", "2-5" },
        .{ "^$", "", "0-0" },                         .{ "[^a-c]+", "abcxyz", "3-6" },
        .{ "[]a]+", "x]a", "1-3" },                   .{ "(?i)HeLLo", "say hello", "4-9" },
        .{ "\\w+@\\w+\\.com", "to a@b.com", "3-10" },
        .{ "ü.", "züri", "1-4" },
        .{ "(?:ab)+", "ababa", "0-4" },               .{ "(a+)+$", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaab", "no" },
        .{ "(|a)+", "aaa", "0-0 0-0" },               .{ "(|a)*", "aaa", "0-0 0-0" },
        .{ "(a|)+", "aaa", "0-3 2-3" },               .{ "\\x41[[:digit:]]", "A1", "0-2" },
    };
    inline for (cases) |c| {
        var s: Searcher = try .init(a, try .init(a, c[0], .{}));
        var out: std.Io.Writer.Allocating = .init(a);
        if (s.find(c[1], 0)) {
            for (0..s.regex.groups) |g| {
                if (g > 0) try out.writer.writeByte(' ');
                if (s.found[g * 2 + 1] == Searcher.none) try out.writer.writeByte('-') else try out.writer.print("{d}-{d}", .{ s.found[g * 2], s.found[g * 2 + 1] });
            }
        } else try out.writer.writeAll("no");
        try std.testing.expectEqualStrings(c[2], out.written());
        try std.testing.expectEqual(!std.mem.eql(u8, c[2], "no"), s.matches(c[1], 0));
    }
    for ([_][]const u8{ "(", ")", "a**", "[a", "\\1", "a{1001}", "*", "(?P<a", "\\", "[b-a]", "(?=a)" }) |bad|
        try std.testing.expectError(error.BadPattern, Regex.init(a, bad, .{}));
    // Damaged patterns are errors, or work.
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    for (0..20_000) |_| {
        var pattern: [12]u8 = undefined;
        for (&pattern) |*c| c.* = "ab()[]|*+?{}^$.\\d1,-:"[r.uintLessThan(usize, 21)];
        const regex = Regex.init(a, pattern[0..r.uintAtMost(usize, 12)], .{ .whole = r.boolean() }) catch continue;
        var s: Searcher = try .init(a, regex);
        const same = s.find("abba1", 0);
        try std.testing.expectEqual(same, s.matches("abba1", 0));
        _ = arena.reset(.retain_capacity);
    }
}
