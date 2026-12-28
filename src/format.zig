//! Functions that write values as text by a pattern or a rule: format, printf, bar, format_bytes and
//! others, which take values of any type. The planner knows their names and what they give.
const std = @import("std");
const boxed = @import("boxed.zig");
const functions = @import("function.zig");
const table = @import("table.zig");
const unicode = @import("unicode.zig");
const write = @import("write.zig");
const Allocator = std.mem.Allocator;
const Context = functions.Context;
const Error = functions.Error;
const Function = functions.Function;
const Type = table.Type;
const Value = functions.Value;
const Writer = std.Io.Writer;

pub const format: Function = .{ .name = "format", .takes = &.{}, .gives = .text, .run = formatAll };
pub const printf: Function = .{ .name = "printf", .takes = &.{}, .gives = .text, .run = printAll };

/// A text wider than this is a mistake.
const widest = 1 << 20;

// --- One value

const Argument = union(enum) { int: i128, double: struct { value: f64, single: bool }, truth: bool, text: []const u8 };

fn argument(c: *Context, t: Type, v: Value) Error!Argument {
    if (t.is(.wide)) {
        const n = boxed.wideOf(v.text);
        return if (t.scale == 0) .{ .int = n } else .{ .double = .{ .value = boxed.doubleOf(n, t.scale), .single = false } };
    }
    return switch (t.kind) {
        .bigint => .{ .int = v.int },
        .boolean => .{ .truth = v.int != 0 },
        .decimal => .{ .double = .{ .value = boxed.doubleOf(v.int, t.scale), .single = false } },
        .double => .{ .double = .{ .value = v.double, .single = t.bits == 32 } },
        else => .{ .text = try printed(c, t, v) },
    };
}

fn printed(c: *Context, t: Type, v: Value) Error![]const u8 {
    if (t.isText()) return v.text;
    var out: Writer.Allocating = .init(c.arena);
    boxed.printCell(c.arena, &out.writer, t, switch (v) {
        .null => .null,
        .int => |x| .{ .int = x },
        .double => |x| .{ .int = @bitCast(x) },
        .text => |x| .{ .bytes = x },
    }) catch return error.OutOfMemory;
    return out.written();
}

const Spec = struct {
    fill: []const u8 = " ",
    side: enum { none, left, right, center, after_sign } = .none,
    sign: enum { minus, plus, space } = .minus,
    prefix: bool = false,
    width: usize = 0,
    precision: ?usize = null,
    /// What stands between thousands. Nothing if it is 0.
    thousands: u8 = 0,
    kind: u8 = 0,
};

/// Digits, with a sign or a prefix before them, in the width that they shall have.
fn put(c: *Context, out: *std.ArrayList(u8), s: Spec, head: []const u8, body: []const u8, number: bool) Error!void {
    const size = head.len + if (number) body.len else std.unicode.utf8CountCodepoints(body) catch body.len;
    const missing = s.width -| size;
    const before = switch (s.side) {
        .none => if (number) missing else 0,
        .left => 0,
        .right => missing,
        .center => missing / 2,
        .after_sign => 0,
    };
    for (0..before) |_| try out.appendSlice(c.arena, s.fill);
    try out.appendSlice(c.arena, head);
    if (s.side == .after_sign) for (0..missing) |_| try out.appendSlice(c.arena, s.fill);
    try out.appendSlice(c.arena, body);
    if (s.side != .after_sign) for (0..missing - before) |_| try out.appendSlice(c.arena, s.fill);
}

fn unfit(c: *Context, kind: u8, what: []const u8) Error {
    return c.refuse(try std.fmt.allocPrint(c.keep, "the format {c} is not one for {s}", .{ kind, what }));
}

fn one(c: *Context, out: *std.ArrayList(u8), given: Spec, value: Argument) Error!void {
    var s = given;
    switch (value) {
        .text => |text| {
            if (s.kind != 0 and s.kind != 's') return unfit(c, s.kind, "text");
            const end = if (s.precision) |n| unicode.first(text, n) else text.len;
            return put(c, out, s, "", text[0..end], false);
        },
        .truth => |v| {
            if (s.kind == 0 or s.kind == 's') return put(c, out, s, "", if (v) "true" else "false", false);
            return one(c, out, s, .{ .int = @intFromBool(v) });
        },
        .int => |v| {
            if (s.kind == 'c') {
                var buffer: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(std.math.cast(u21, v) orelse return unfit(c, 'c', "this number"), &buffer) catch return unfit(c, 'c', "this number");
                return put(c, out, s, "", buffer[0..n], false);
            }
            if (s.precision != null) return c.refuse("a whole number has no precision");
            const base: u8, const prefix: []const u8 = switch (s.kind) {
                0, 'd', 'n', 'i', 'u' => .{ 10, "" },
                'x' => .{ 16, "0x" },
                'X' => .{ 16, "0X" },
                'o' => .{ 8, "0" },
                'b' => .{ 2, "0b" },
                'B' => .{ 2, "0B" },
                else => return unfit(c, s.kind, "whole numbers"),
            };
            var buffer: [130]u8 = undefined;
            const digits = buffer[0..std.fmt.printInt(&buffer, @abs(v), base, if (s.kind == 'X') .upper else .lower, .{})];
            const head = try std.mem.concat(c.arena, u8, &.{ signOf(s, v < 0), if (s.prefix) prefix else "" });
            return put(c, out, s, head, try separated(c, digits, s.thousands), true);
        },
        .double => |d| {
            const x = @abs(d.value);
            const head = signOf(s, std.math.signbit(d.value) and !std.math.isNan(d.value));
            const upper = std.ascii.isUpper(s.kind);
            var body: std.ArrayList(u8) = .empty;
            if (!std.math.isFinite(x)) {
                if (std.mem.eql(u8, s.fill, "0")) s.fill = " ";
                try body.appendSlice(c.arena, if (std.math.isNan(x)) "nan" else "inf");
            } else switch (s.kind) {
                0 => if (s.precision) |n| try general(c, &body, x, @max(n, 1), true) else {
                    var w: Writer.Allocating = .init(c.arena);
                    write.writeFloating(&w.writer, .{ .kind = .double, .bits = if (d.single) 32 else 64 }, x) catch return error.OutOfMemory;
                    try body.appendSlice(c.arena, w.written());
                },
                'f', 'F' => try fixed(c, &body, x, s.precision orelse 6),
                'e', 'E' => try scientific(c, &body, x, s.precision orelse 6),
                'g', 'G' => try general(c, &body, x, @max(s.precision orelse 6, 1), false),
                else => return unfit(c, s.kind, "numbers with a fraction"),
            }
            if (upper) for (body.items) |*b| {
                b.* = std.ascii.toUpper(b.*);
            };
            return put(c, out, s, head, try separated(c, body.items, s.thousands), true);
        },
    }
}

fn signOf(s: Spec, negative: bool) []const u8 {
    return if (negative) "-" else switch (s.sign) {
        .minus => "",
        .plus => "+",
        .space => " ",
    };
}

fn separated(c: *Context, digits: []const u8, by: u8) Error![]const u8 {
    if (by == 0) return digits;
    const whole = std.mem.indexOfNone(u8, digits, "0123456789") orelse digits.len;
    var out: std.ArrayList(u8) = .empty;
    for (digits[0..whole], 0..) |d, i| {
        if (i > 0 and (whole - i) % 3 == 0) try out.append(c.arena, by);
        try out.append(c.arena, d);
    }
    try out.appendSlice(c.arena, digits[whole..]);
    return out.items;
}

/// x * 10^n, as a whole number. A half goes to the even one. Null if it has too many digits.
fn scaled(x: f64, n: i64) ?u128 {
    // Exact, as long as all bits of the product fit.
    var v: f128 = x;
    var ten: f128 = 1;
    for (0..@abs(n)) |_| ten *= 10;
    v = if (n < 0) v / ten else v * ten;
    if (v >= 0x1p112) return null;
    const whole = @floor(v);
    const rest = v - whole;
    const result: u128 = @intFromFloat(whole);
    return result + @intFromBool(rest > 0.5 or (rest == 0.5 and result % 2 == 1));
}

fn fixed(c: *Context, out: *std.ArrayList(u8), x: f64, digits: usize) Error!void {
    if (digits > 1000) return c.refuse("a precision goes up to 1000");
    // More digits than a number of this kind has are zeros, or close to it.
    const own = @min(digits, 30);
    const n = scaled(x, @intCast(own)) orelse {
        var buffer: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d:.0}", .{x}) catch return c.refuse("the number is too long");
        try out.appendSlice(c.arena, text);
        if (digits > 0) try out.append(c.arena, '.');
        return out.appendNTimes(c.arena, '0', digits);
    };
    var buffer: [48]u8 = undefined;
    const all = buffer[0..std.fmt.printInt(&buffer, n, 10, .lower, .{ .width = own + 1, .fill = '0' })];
    try out.appendSlice(c.arena, all[0 .. all.len - own]);
    if (digits == 0) return;
    try out.append(c.arena, '.');
    try out.appendSlice(c.arena, all[all.len - own ..]);
    try out.appendNTimes(c.arena, '0', digits - own);
}

const Digits = struct { text: [40]u8, len: usize, exponent: i64 };

/// The first digits of a number, and the power of ten of the first of them.
fn digitsOf(x: f64, given: usize) Digits {
    const n = @min(given, 30);
    var d: Digits = .{ .text = @splat('0'), .len = n, .exponent = 0 };
    if (x == 0) return d;
    d.exponent = @intFromFloat(@floor(@log10(x)));
    // The logarithm may be off by one, and so may be what rounding gives.
    for (0..4) |_| {
        const v = scaled(x, @as(i64, @intCast(n)) - 1 - d.exponent) orelse {
            d.exponent += 1;
            continue;
        };
        const size = std.fmt.printInt(&d.text, v, 10, .lower, .{});
        if (size == n) return d;
        d.exponent += if (size > n) 1 else -1;
    }
    return d;
}

fn exponent(c: *Context, out: *std.ArrayList(u8), n: i64) Error!void {
    try out.print(c.arena, "e{c}{d:0>2}", .{ @as(u8, if (n < 0) '-' else '+'), @abs(n) });
}

fn scientific(c: *Context, out: *std.ArrayList(u8), x: f64, digits: usize) Error!void {
    if (digits > 1000) return c.refuse("a precision goes up to 1000");
    const d = digitsOf(x, digits + 1);
    try out.append(c.arena, d.text[0]);
    if (digits > 0) {
        try out.append(c.arena, '.');
        try out.appendSlice(c.arena, d.text[1..d.len]);
        try out.appendNTimes(c.arena, '0', digits + 1 - d.len);
    }
    return exponent(c, out, d.exponent);
}

/// The shorter one of both, without zeros at the end. `whole` keeps the 0 of 3.0.
fn general(c: *Context, out: *std.ArrayList(u8), x: f64, digits: usize, whole: bool) Error!void {
    if (digits > 1000) return c.refuse("a precision goes up to 1000");
    const d = digitsOf(x, digits);
    const all = std.mem.trimEnd(u8, d.text[0..d.len], "0");
    const own = if (all.len == 0) d.text[0..1] else all;
    if (d.exponent < -4 or d.exponent >= @as(i64, @intCast(digits))) {
        try out.append(c.arena, own[0]);
        if (own.len > 1) {
            try out.append(c.arena, '.');
            try out.appendSlice(c.arena, own[1..]);
        }
        return exponent(c, out, d.exponent);
    }
    if (d.exponent < 0) {
        try out.appendSlice(c.arena, "0.");
        try out.appendNTimes(c.arena, '0', @intCast(-d.exponent - 1));
        return out.appendSlice(c.arena, own);
    }
    const before: usize = @intCast(d.exponent + 1);
    try out.appendSlice(c.arena, own[0..@min(before, own.len)]);
    try out.appendNTimes(c.arena, '0', before -| own.len);
    if (own.len > before) {
        try out.append(c.arena, '.');
        try out.appendSlice(c.arena, own[before..]);
    } else if (whole) try out.appendSlice(c.arena, ".0");
}

// --- Patterns

const Pattern = struct {
    c: *Context,
    text: []const u8,
    values: []const Value,
    at: usize = 0,
    next: usize = 0,
    /// Whether it names the values by their number. All of them have to do the same.
    numbered: ?bool = null,

    fn peek(p: *Pattern) u8 {
        return if (p.at < p.text.len) p.text[p.at] else 0;
    }

    fn accept(p: *Pattern, b: u8) bool {
        if (p.at >= p.text.len or p.text[p.at] != b) return false;
        p.at += 1;
        return true;
    }

    fn number(p: *Pattern) Error!?usize {
        const from = p.at;
        while (std.ascii.isDigit(p.peek())) p.at += 1;
        if (p.at == from) return null;
        const n = std.fmt.parseInt(usize, p.text[from..p.at], 10) catch widest + 1;
        return if (n > widest) p.c.refuse("a number in the pattern is too large") else n;
    }

    fn valueAt(p: *Pattern, given: ?usize) Error!Argument {
        if (p.numbered) |n| if (n != (given != null)) return p.c.refuse("a pattern names either all of its values by number, or none");
        p.numbered = given != null;
        const i = given orelse p.next;
        if (given == null) p.next += 1;
        if (i >= p.values.len) return p.c.refuse("the pattern needs more values than there are");
        return argument(p.c, p.c.types[i + 1], p.values[i]);
    }

    fn bad(p: *Pattern) Error {
        return p.c.refuse("the pattern has a mistake");
    }
};

fn formatAll(c: *Context, a: []const Value) Error!Value {
    var p: Pattern = .{ .c = c, .text = a[0].text, .values = a[1..] };
    var out: std.ArrayList(u8) = .empty;
    while (p.at < p.text.len) {
        const b = p.text[p.at];
        p.at += 1;
        if (b != '{' and b != '}') {
            try out.append(c.arena, b);
            continue;
        }
        if (p.accept(b)) {
            try out.append(c.arena, b);
            continue;
        }
        if (b == '}') return p.bad();
        const value = try p.valueAt(try p.number());
        var s: Spec = .{};
        if (p.accept(':')) {
            // A fill is one character before the side.
            if (p.at < p.text.len and p.text[p.at] != '}') {
                const n = unicode.decode(p.text[p.at..])[1];
                if (p.at + n < p.text.len) if (sideOf(p.text[p.at + n])) |side| {
                    s.fill = p.text[p.at..][0..n];
                    s.side = side;
                    p.at += n + 1;
                };
            }
            if (s.side == .none) if (sideOf(p.peek())) |side| {
                s.side = side;
                p.at += 1;
            };
            if (p.accept('+')) s.sign = .plus else if (p.accept(' ')) s.sign = .space else _ = p.accept('-');
            s.prefix = p.accept('#');
            if (p.accept('0') and s.side == .none) {
                s.fill = "0";
                s.side = .after_sign;
            }
            s.width = try p.number() orelse 0;
            if (p.accept(',')) s.thousands = ',' else if (p.accept('_')) s.thousands = '_' else if (p.peek() == 't' and p.at + 1 < p.text.len and p.text[p.at + 1] != '}') {
                s.thousands = p.text[p.at + 1];
                p.at += 2;
            }
            if (p.accept('.')) s.precision = try p.number() orelse return p.bad();
            if (p.peek() != '}') {
                s.kind = p.peek();
                p.at += 1;
                if (s.kind == 'c') return unfit(c, 'c', "format");
            }
        }
        if (!p.accept('}')) return p.bad();
        if (s.side == .after_sign and (value == .text or value == .truth and s.kind == 0)) return c.refuse("only numbers can have zeros before them");
        try one(c, &out, s, value);
    }
    return .{ .text = out.items };
}

fn sideOf(b: u8) ?@FieldType(Spec, "side") {
    return switch (b) {
        '<' => .left,
        '>' => .right,
        '^' => .center,
        '=' => .after_sign,
        else => null,
    };
}

fn printAll(c: *Context, a: []const Value) Error!Value {
    var p: Pattern = .{ .c = c, .text = a[0].text, .values = a[1..] };
    var out: std.ArrayList(u8) = .empty;
    while (p.at < p.text.len) {
        const b = p.text[p.at];
        p.at += 1;
        if (b != '%' or p.accept('%')) {
            try out.append(c.arena, b);
            continue;
        }
        var s: Spec = .{ .side = .right };
        // %2$s takes the second value.
        const from = p.at;
        var which = try p.number();
        if (which == null or !p.accept('$')) {
            which = null;
            p.at = from;
        } else if (which.? == 0) return p.bad();
        while (true) {
            switch (p.peek()) {
                '-' => s.side = .left,
                '+' => s.sign = .plus,
                ' ' => if (s.sign == .minus) {
                    s.sign = .space;
                },
                '#' => s.prefix = true,
                '0' => if (s.side != .left) {
                    s.fill = "0";
                    s.side = .after_sign;
                },
                ',', '_', '\'' => |x| s.thousands = if (x == '\'') ',' else x,
                else => break,
            }
            p.at += 1;
        }
        if (s.side == .left) s.fill = " ";
        if (p.accept('*')) {
            const n = try p.valueAt(null);
            if (n != .int or @abs(n.int) > widest) return p.bad();
            if (n.int < 0) s.side = .left;
            s.width = @intCast(@abs(n.int));
        } else s.width = try p.number() orelse 0;
        if (p.accept('.')) {
            if (p.accept('*')) {
                const n = try p.valueAt(null);
                if (n != .int or n.int < 0 or n.int > widest) return p.bad();
                s.precision = @intCast(n.int);
            } else s.precision = try p.number() orelse 0;
        }
        // How long the number is in C.
        while (std.mem.indexOfScalar(u8, "hljztL", p.peek()) != null and p.at < p.text.len) p.at += 1;
        if (p.at >= p.text.len) return p.bad();
        s.kind = p.peek();
        p.at += 1;
        const value = try p.valueAt(if (which) |n| n - 1 else null);
        if (s.kind == 'i' or s.kind == 'u') s.kind = 'd';
        if (std.mem.indexOfScalar(u8, "dxXoceEfFgGs", s.kind) == null) return p.bad();
        if (value == .text and s.side == .after_sign) s = .{ .side = .right, .width = s.width, .precision = s.precision, .kind = s.kind };
        try one(c, &out, s, value);
    }
    return .{ .text = out.items };
}

// --- Others

pub const others = [_]Function{
    .{ .name = "bar", .takes = &.{ .double, .double, .double }, .gives = .text, .run = bar },
    .{ .name = "bar", .takes = &.{ .double, .double, .double, .double }, .gives = .text, .run = bar },
    .{ .name = "from_binary", .takes = &.{.text}, .gives = .blob, .run = fromBinary },
    .{ .name = "unbin", .takes = &.{.text}, .gives = .blob, .run = fromBinary },
    .{ .name = "format_bytes", .takes = &.{.int}, .gives = .text, .run = sizeText(1024) },
    .{ .name = "formatReadableSize", .takes = &.{.int}, .gives = .text, .run = sizeText(1024) },
    .{ .name = "formatReadableDecimalSize", .takes = &.{.int}, .gives = .text, .run = sizeText(1000) },
    .{ .name = "nfc_normalize", .takes = &.{.text}, .gives = .text, .run = normalize },
    .{ .name = "length_grapheme", .takes = &.{.text}, .gives = .int, .run = lengthOfGraphemes },
    .{ .name = "left_grapheme", .takes = &.{ .text, .int }, .gives = .text, .run = leftGraphemes },
    .{ .name = "right_grapheme", .takes = &.{ .text, .int }, .gives = .text, .run = rightGraphemes },
    .{ .name = "substring_grapheme", .takes = &.{ .text, .int }, .gives = .text, .run = partOfGraphemes },
    .{ .name = "substring_grapheme", .takes = &.{ .text, .int, .int }, .gives = .text, .run = partOfGraphemes },
    .{ .name = "overlay", .takes = &.{ .text, .text, .int }, .gives = .text, .run = overlay },
    .{ .name = "overlay", .takes = &.{ .text, .text, .int, .int }, .gives = .text, .run = overlay },
    .{ .name = "uuid_extract_version", .takes = &.{.uuid}, .gives = .int, .run = uuidVersion },
    .{ .name = "uuid_extract_timestamp", .takes = &.{.uuid}, .gives = .timestamp, .run = uuidTime },
};

/// A list of texts.
pub const parts_of_path: Function = .{ .name = "parse_path", .takes = &.{}, .gives = .any, .run = partsOfPath };
pub const uuid_7: Function = .{ .name = "uuidv7", .takes = &.{ .int, .double, .double }, .gives = .uuid, .run = newUuid };
/// Of any values, with NULL among them.
pub const hash: Function = .{ .name = "hash", .takes = &.{}, .gives = .int, .nulls = true, .run = hashAll };
/// An error with the text of the last value, for each row that needs it.
pub const failure: Function = .{ .name = "error", .takes = &.{ .any, .text }, .gives = .any, .run = fail };
/// A number with some digits only. The other ones are cut off.
pub const cut: Function = .{ .name = "trunc", .takes = &.{ .any, .int }, .gives = .any, .run = cutOff };
pub const place_in_enum: Function = .{ .name = "enum_code", .takes = &.{.any}, .gives = .int, .run = placeInEnum };

fn bar(c: *Context, a: []const Value) Error!Value {
    const x = a[0].double;
    const min = a[1].double;
    const max = a[2].double;
    const most = if (a.len > 3) a[3].double else 80;
    if (!(most >= 1 and most <= 1000)) return c.refuse("the width of a bar goes from 1 to 1000");
    const width = if (std.math.isNan(x) or std.math.isNan(min) or std.math.isNan(max) or x <= min) 0 else if (x >= max) most else most * (x - min) / (max - min);
    if (!std.math.isFinite(width)) return c.refuse("a bar needs finite numbers");
    // Each character has eight steps.
    const steps: usize = @intFromFloat(width * 8);
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(c.arena, 0, steps / 8 * 3);
    for (0..steps / 8) |i| out.items[i * 3 ..][0..3].* = "█".*;
    var used = steps / 8;
    if (steps % 8 > 0) {
        used += 1;
        try out.appendSlice(c.arena, ([_][]const u8{ "▏", "▎", "▍", "▌", "▋", "▊", "▉" })[steps % 8 - 1]);
    }
    try out.appendNTimes(c.arena, ' ', @as(usize, @intFromFloat(most)) -| used);
    return .{ .text = out.items };
}

fn fromBinary(c: *Context, a: []const Value) Error!Value {
    const text = a[0].text;
    const out = try c.arena.alloc(u8, (text.len + 7) / 8);
    @memset(out, 0);
    // The last digit is the last bit.
    for (text, 0..) |d, i| {
        if (d != '0' and d != '1') return c.refuse("the text has other signs than 0 and 1");
        const from_end = text.len - 1 - i;
        out[out.len - 1 - from_end / 8] |= (d - '0') << @intCast(from_end % 8);
    }
    return .{ .text = out };
}

fn sizeText(comptime unit: u64) *const fn (*Context, []const Value) Error!Value {
    return struct {
        fn run(c: *Context, a: []const Value) Error!Value {
            const names = if (unit == 1024) [_][]const u8{ "KiB", "MiB", "GiB", "TiB", "PiB" } else [_][]const u8{ "kB", "MB", "GB", "TB", "PB" };
            const n = @abs(a[0].int);
            const sign: []const u8 = if (a[0].int < 0) "-" else "";
            if (n < unit) return .{ .text = try std.fmt.allocPrint(c.arena, "{s}{d} byte{s}", .{ sign, n, if (n == 1) "" else "s" }) };
            var size = unit;
            var i: usize = 0;
            while (i + 1 < names.len and n / unit >= size) : (i += 1) size *= unit;
            return .{ .text = try std.fmt.allocPrint(c.arena, "{s}{d}.{d} {s}", .{ sign, n / size, (n % size) * 10 / size, names[i] }) };
        }
    }.run;
}

fn normalize(c: *Context, a: []const Value) Error!Value {
    return .{ .text = try unicode.composed(c.arena, a[0].text) };
}

fn lengthOfGraphemes(_: *Context, a: []const Value) Error!Value {
    return .{ .int = @intCast(countGraphemes(a[0].text)) };
}

fn countGraphemes(text: []const u8) usize {
    var n: usize = 0;
    var at: usize = 0;
    while (at < text.len) : (n += 1) at += unicode.grapheme(text[at..]);
    return n;
}

fn skipGraphemes(text: []const u8, n: usize) usize {
    var at: usize = 0;
    var left = n;
    while (left > 0 and at < text.len) : (left -= 1) at += unicode.grapheme(text[at..]);
    return at;
}

fn sizeOf(n: i64) usize {
    return std.math.cast(usize, n) orelse std.math.maxInt(usize);
}

fn leftGraphemes(_: *Context, a: []const Value) Error!Value {
    const n = a[1].int;
    const text = a[0].text;
    return .{ .text = text[0..skipGraphemes(text, if (n >= 0) sizeOf(n) else countGraphemes(text) -| sizeOf(0 -| n))] };
}

fn rightGraphemes(_: *Context, a: []const Value) Error!Value {
    const n = a[1].int;
    const text = a[0].text;
    return .{ .text = text[skipGraphemes(text, if (n >= 0) countGraphemes(text) -| sizeOf(n) else sizeOf(0 -| n))..] };
}

fn partOfGraphemes(_: *Context, a: []const Value) Error!Value {
    const text = a[0].text;
    const from, const to = functions.partRange(@intCast(countGraphemes(text)), a[1].int, if (a.len > 2) a[2].int else null) orelse return .{ .text = "" };
    const at = skipGraphemes(text, from);
    return .{ .text = text[at..][0..skipGraphemes(text[at..], to - from)] };
}

fn overlay(c: *Context, a: []const Value) Error!Value {
    const text = a[0].text;
    const by = a[1].text;
    const start = a[2].int;
    if (start < 1) return c.refuse("overlay starts at 1 or later");
    const length = if (a.len > 3) a[3].int else @as(i64, @intCast(std.unicode.utf8CountCodepoints(by) catch by.len));
    const from = unicode.first(text, sizeOf(start - 1));
    const to = unicode.first(text, sizeOf(@max(start - 1 +| length, 0)));
    return .{ .text = try std.mem.concat(c.arena, u8, &.{ text[0..from], by, text[to..] }) };
}

fn uuidBytes(text: []const u8) ?[16]u8 {
    var digits: [32]u8 = undefined;
    var n: usize = 0;
    for (text) |b| if (b != '-') {
        if (n == digits.len) return null;
        digits[n] = b;
        n += 1;
    };
    var out: [16]u8 = undefined;
    if (n != digits.len) return null;
    _ = std.fmt.hexToBytes(&out, &digits) catch return null;
    return out;
}

fn uuidVersion(c: *Context, a: []const Value) Error!Value {
    const bytes = uuidBytes(a[0].text) orelse return c.refuse("this is no UUID");
    return .{ .int = bytes[6] >> 4 };
}

fn uuidTime(c: *Context, a: []const Value) Error!Value {
    const bytes = uuidBytes(a[0].text) orelse return c.refuse("this is no UUID");
    if (bytes[6] >> 4 != 7) return c.refuse("only a UUID of version 7 has a time");
    return .{ .int = @as(i64, std.mem.readInt(u48, bytes[0..6], .big)) * 1000 };
}

fn newUuid(c: *Context, a: []const Value) Error!Value {
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], std.hash.int(@as(u64, @bitCast(a[1].double))), .big);
    std.mem.writeInt(u64, bytes[8..], std.hash.int(@as(u64, @bitCast(a[2].double))), .big);
    std.mem.writeInt(u48, bytes[0..6], @truncate(@as(u64, @bitCast(@divFloor(a[0].int, 1000)))), .big);
    return functions.uuidText(c, bytes, 7);
}

fn partsOfPath(c: *Context, a: []const Value) Error!Value {
    const how = if (a.len > 1) a[1].text else "both_slash";
    const signs: []const u8 = if (std.mem.eql(u8, how, "both_slash")) "/\\" else if (std.mem.eql(u8, how, "backslash")) "\\" else if (std.mem.eql(u8, how, "forward_slash") or std.mem.eql(u8, how, "system")) "/" else return c.refuse("the separator is 'system', 'both_slash', 'forward_slash' or 'backslash'");
    const text = a[0].text;
    var out: std.ArrayList(u8) = .empty;
    const own: Type = .{ .kind = .varchar };
    if (text.len > 0 and std.mem.indexOfScalar(u8, signs, text[0]) != null) try boxed.append(c.arena, &out, own, .{ .bytes = text[0..1] });
    var parts = std.mem.tokenizeAny(u8, text, signs);
    while (parts.next()) |part| try boxed.append(c.arena, &out, own, .{ .bytes = part });
    try boxed.finish(c.arena, &out);
    return .{ .text = out.items };
}

fn hashAll(c: *Context, a: []const Value) Error!Value {
    var h: std.hash.Wyhash = .init(0);
    for (a, 0..) |v, i| switch (v) {
        .null => h.update("\x00NULL"),
        .text => |x| {
            h.update(x);
            h.update(std.mem.asBytes(&@as(u64, x.len)));
        },
        .double => |x| h.update(std.mem.asBytes(&(x + 0.0))),
        // 1 and 1.0 are equal, and so are their hashes.
        .int => |x| if (c.types[i].scale > 0) h.update(std.mem.asBytes(&(boxed.doubleOf(x, c.types[i].scale) + 0.0))) else h.update(std.mem.asBytes(&x)),
    };
    return .{ .int = @intCast(h.final() >> 1) };
}

fn fail(c: *Context, a: []const Value) Error!Value {
    return c.refuse(try c.keep.dupe(u8, a[1].text));
}

fn cutOff(c: *Context, a: []const Value) Error!Value {
    const t = c.types[0];
    const digits = std.math.clamp(a[1].int, -400, 400);
    if (t.kind == .double) {
        const x = a[0].double;
        const unit = std.math.pow(f64, 10, @floatFromInt(digits));
        const v = @trunc(x * unit) / unit;
        // So many digits that nothing is cut off.
        return .{ .double = if (std.math.isFinite(v)) v else if (digits > 0) x else 0 };
    }
    var v: i128 = if (a[0] == .text) boxed.wideOf(a[0].text) else a[0].int;
    const dropped = t.scale - digits;
    if (dropped > 0) {
        if (dropped > 38) return if (a[0] == .text) .{ .text = try c.arena.dupe(u8, &boxed.putWide(0)) } else .{ .int = 0 };
        const unit = boxed.power(@intCast(dropped));
        v = @divTrunc(v, unit) * unit;
        // Only the digits that the result has.
        v = @divTrunc(v, boxed.power(t.scale - c.to.scale));
    }
    return if (a[0] == .text) .{ .text = try c.arena.dupe(u8, &boxed.putWide(v)) } else .{ .int = @intCast(v) };
}

fn placeInEnum(c: *Context, a: []const Value) Error!Value {
    if (a[0].text.len < 2) return c.refuse("this is no value of an enum");
    return .{ .int = std.mem.readInt(u16, a[0].text[0..2], .big) };
}

// --- Tests

const testing = std.testing;

fn expectText(expected: ?[]const u8, f: Function, types: []const Type, values: []const Value) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var c: Context = .{ .arena = arena.allocator(), .keep = arena.allocator(), .types = types };
    const got = f.run(&c, values) catch |e| {
        if (expected == null and e == error.Refused) return;
        std.debug.print("{s}: {s}\n", .{ values[0].text, c.problem });
        return e;
    };
    try testing.expectEqualStrings(expected orelse "an error", got.text);
}

test "patterns" {
    const text: Type = .{ .kind = .varchar };
    const whole: Type = .{ .kind = .bigint };
    const double: Type = .{ .kind = .double };
    const D = struct { []const u8, ?[]const u8, f64 };
    for ([_]D{
        .{ "{:.1f}", "2.2", 2.25 },             .{ "{:.0f}", "0", 0.5 },               .{ "{:.0f}", "2", 1.5 },             .{ "{:08.3f}", "-003.142", -3.14159 },
        .{ "{:.3e}", "1.235e+04", 12345.678 },  .{ "{:e}", "1.500000e+00", 1.5 },      .{ "{:E}", "0.000000E+00", 0 },      .{ "{:g}", "0.0001", 0.0001 },
        .{ "{:g}", "1e-05", 0.00001 },          .{ "{:g}", "1e+06", 1e6 },             .{ "{:g}", "100000", 1e5 },          .{ "{:G}", "1E-10", 1e-10 },
        .{ "{:.3}", "3.14", 3.14159 },          .{ "{}", "1e+20", 1e20 },              .{ "{}", "1.0", 1 },                 .{ "{:,.2f}", "1,234,567.89", 1234567.891 },
        .{ "{:f}", "inf", std.math.inf(f64) },  .{ "{:.2e}", "9.99e+00", 9.994 },      .{ "{:.2e}", "1.00e+01", 9.996 },    .{ "{:.2f}", "100000000000000000000.00", 1e20 },
        .{ "{:d}", null, 1.5 },                 .{ "{:10.1f}|", "       1.5|", 1.5 },  .{ "{:<6}|", "1.5   |", 1.5 },
    }) |x| try expectText(x[1], format, &.{ text, double }, &.{ .{ .text = x[0] }, .{ .double = x[2] } });
    const N = struct { []const u8, ?[]const u8, i64 };
    for ([_]N{
        .{ "{:05d}", "00042", 42 }, .{ "{:x}", "ff", 255 },     .{ "{:#x}", "0xff", 255 },  .{ "{:b}", "101", 5 }, .{ "{:,}", "-1,234,567", -1234567 }, .{ "{:+d}", "+5", 5 },
        .{ "{{}}{}", "{}5", 5 },    .{ "{:*^5}", "**3**", 3 },  .{ "{:_}", "1_000", 1000 }, .{ "{", null, 1 },     .{ "}", null, 1 },               .{ "{:.2f}", null, 1 },
        .{ "{0}{0}", "77", 7 },     .{ "{0}{}", null, 7 },      .{ "{1}", null, 7 },        .{ "{:s}", null, 7 },  .{ "{:99999999999}", null, 7 },
    }) |x| try expectText(x[1], format, &.{ text, whole }, &.{ .{ .text = x[0] }, .{ .int = x[2] } });
    for ([_]N{
        .{ "%05d", "00003", 3 }, .{ "%x|%%", "ff|%", 255 }, .{ "%-4d|", "3   |", 3 }, .{ "%+i", "+3", 3 }, .{ "%lld", "3", 3 }, .{ "%c", "A", 65 },
        .{ "%s", null, 3 },      .{ "%", null, 3 },         .{ "%d %d", null, 3 },    .{ "%1$d%1$d", "33", 3 }, .{ "%0$d", null, 3 }, .{ "%q", null, 3 },
    }) |x| try expectText(x[1], printf, &.{ text, whole }, &.{ .{ .text = x[0] }, .{ .int = x[2] } });
    try expectText("[  a] ab", format, &.{ text, text }, &.{ .{ .text = "[{0:>3}] {0:.2}b" }, .{ .text = "a" } });
}

test "any pattern gives a text or an error" {
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    const signs = "{}{}{}%%%:<>^=+-# 0123456789,_.$*dxXobBcneEfFgGsthlü";
    for (0..20_000) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var buffer: [12]u8 = undefined;
        for (&buffer) |*b| b.* = signs[r.uintLessThan(usize, signs.len)];
        const types = [_]Type{ .{ .kind = .varchar }, .{ .kind = .bigint }, .{ .kind = .double }, .{ .kind = .varchar }, .{ .kind = .boolean } };
        const values = [_]Value{ .{ .text = buffer[0..r.uintAtMost(usize, buffer.len)] }, .{ .int = r.int(i64) }, .{ .double = @bitCast(r.int(u64)) }, .{ .text = "aü\xff" }, .{ .int = 1 } };
        var c: Context = .{ .arena = arena.allocator(), .keep = arena.allocator(), .types = &types };
        for ([_]Function{ format, printf }) |f| _ = f.run(&c, &values) catch |e| try testing.expect(e == error.Refused);
    }
}

test "graphemes and paths" {
    try testing.expectEqual(3, countGraphemes("🤦🏼‍♂️ab"));
    try testing.expectEqual(2, countGraphemes("🇨🇭🇩🇪"));
    try testing.expectEqual(2, countGraphemes("e\u{301}x"));
    try testing.expectEqual(0, countGraphemes(""));
}
