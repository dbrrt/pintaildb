//! SQL text to syntax tree. Everything is allocated in the arena passed to `Parser`.
const std = @import("std");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;

pub const BinaryOp = enum { add, sub, mul, eq, ne, lt, le, gt, ge, @"and", @"or" };
pub const AggregateFn = enum { count, sum, avg, min, max };

pub const Expr = union(enum) {
    column: []const u8,
    /// An integer literal has scale 0.
    number: struct { value: i64, scale: u8 },
    date: i64,
    string: []const u8,
    binary: struct { op: BinaryOp, left: *const Expr, right: *const Expr },
    /// Only `count(*)` has no argument.
    aggregate: struct { func: AggregateFn, arg: ?*const Expr },
};

pub const SelectItem = struct { expr: *const Expr, name: []const u8 };
pub const OrderItem = struct {
    key: union(enum) { position: usize, name: []const u8 },
    descending: bool,
};
pub const Select = struct {
    items: []const SelectItem,
    from: []const u8,
    where: ?*const Expr,
    group_by: []const []const u8,
    order_by: []const OrderItem,
    limit: ?usize,
};
pub const ColumnDef = struct { name: []const u8, type: table.Type };
pub const Statement = union(enum) {
    create_table: struct { name: []const u8, columns: []const ColumnDef },
    copy: struct { name: []const u8, path: []const u8, header: bool, delimiter: u8 },
    select: Select,
};

pub const Error = error{Sql} || Allocator.Error;

/// The text of the last error, for the person who wrote the query.
pub const Diagnostic = struct {
    buffer: [256]u8 = undefined,
    message: []const u8 = "",

    pub fn fail(d: *Diagnostic, comptime fmt: []const u8, args: anytype) error{Sql} {
        d.message = std.fmt.bufPrint(&d.buffer, fmt, args) catch d.buffer[0..];
        return error.Sql;
    }
};

const Token = struct {
    tag: enum { word, number, string, symbol, end },
    text: []const u8,
};

const max_depth = 200;
/// Long chains such as a + a + ... make deep trees without nesting.
const max_operators = 2000;

pub const Parser = struct {
    arena: Allocator,
    source: []const u8,
    diag: *Diagnostic,
    pos: usize = 0,
    token: Token = .{ .tag = .end, .text = "" },
    depth: usize = 0,
    operators: usize = 0,

    pub fn init(arena: Allocator, source: []const u8, diag: *Diagnostic) Error!Parser {
        var p: Parser = .{ .arena = arena, .source = source, .diag = diag };
        try p.advance();
        return p;
    }

    /// The next statement, or null at the end of the text.
    pub fn next(p: *Parser) Error!?Statement {
        while (try p.accept(";")) {}
        if (p.token.tag == .end) return null;
        p.operators = 0;
        const statement: Statement = if (try p.accept("create"))
            try p.createTable()
        else if (try p.accept("copy"))
            try p.copy()
        else if (try p.accept("select"))
            .{ .select = try p.select() }
        else
            return p.unexpected("CREATE TABLE, COPY or SELECT");
        if (p.token.tag != .end) try p.expect(";");
        return statement;
    }

    fn createTable(p: *Parser) Error!Statement {
        try p.expect("table");
        const name = try p.identifier();
        try p.expect("(");
        var columns: std.ArrayList(ColumnDef) = .empty;
        while (true) {
            const column = try p.identifier();
            const kind: table.Type = if (try p.accept("bigint"))
                .{ .kind = .bigint }
            else if (try p.accept("date"))
                .{ .kind = .date }
            else if (try p.accept("varchar"))
                .{ .kind = .varchar }
            else if (try p.accept("decimal")) decimal: {
                try p.expect("(");
                const precision = try p.unsigned();
                try p.expect(",");
                const scale = try p.unsigned();
                try p.expect(")");
                if (precision < 1 or precision > 18 or scale > precision)
                    return p.diag.fail("DECIMAL({d},{d}) is not supported: the precision goes up to 18", .{ precision, scale });
                break :decimal .{ .kind = .decimal, .scale = @intCast(scale), .precision = @intCast(precision) };
            } else return p.unexpected("BIGINT, DECIMAL, DATE or VARCHAR");
            if (try p.accept("not")) try p.expect("null");
            try columns.append(p.arena, .{ .name = column, .type = kind });
            if (!try p.accept(",")) break;
        }
        try p.expect(")");
        return .{ .create_table = .{ .name = name, .columns = columns.items } };
    }

    fn copy(p: *Parser) Error!Statement {
        const name = try p.identifier();
        try p.expect("from");
        const path = try p.string();
        var header = false;
        var delimiter: u8 = ',';
        if (try p.accept("(")) {
            while (true) {
                if (try p.accept("header")) {
                    header = true;
                } else if (try p.accept("delimiter")) {
                    const text = try p.string();
                    if (text.len != 1) return p.diag.fail("the delimiter must be one byte", .{});
                    delimiter = text[0];
                } else return p.unexpected("HEADER or DELIMITER");
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
        }
        return .{ .copy = .{ .name = name, .path = path, .header = header, .delimiter = delimiter } };
    }

    fn select(p: *Parser) Error!Select {
        var items: std.ArrayList(SelectItem) = .empty;
        while (true) {
            const start = p.pos - p.token.text.len;
            const e = try p.expr();
            const end = p.pos - p.token.text.len;
            const name = if (try p.accept("as"))
                try p.identifier()
            else if (e.* == .column)
                e.column
            else
                std.mem.trim(u8, p.source[start..end], " \t\r\n");
            try items.append(p.arena, .{ .expr = e, .name = name });
            if (!try p.accept(",")) break;
        }
        try p.expect("from");
        const from = try p.identifier();
        const where = if (try p.accept("where")) try p.expr() else null;

        var group_by: std.ArrayList([]const u8) = .empty;
        if (try p.accept("group")) {
            try p.expect("by");
            while (true) {
                try group_by.append(p.arena, try p.identifier());
                if (!try p.accept(",")) break;
            }
        }
        var order_by: std.ArrayList(OrderItem) = .empty;
        if (try p.accept("order")) {
            try p.expect("by");
            while (true) {
                var item: OrderItem = .{ .key = undefined, .descending = false };
                item.key = if (p.token.tag == .number)
                    .{ .position = try p.unsigned() }
                else
                    .{ .name = try p.identifier() };
                if (try p.accept("desc")) item.descending = true else _ = try p.accept("asc");
                try order_by.append(p.arena, item);
                if (!try p.accept(",")) break;
            }
        }
        const limit = if (try p.accept("limit")) try p.unsigned() else null;
        return .{
            .items = items.items,
            .from = from,
            .where = where,
            .group_by = group_by.items,
            .order_by = order_by.items,
            .limit = limit,
        };
    }

    fn expr(p: *Parser) Error!*const Expr {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > max_depth) return p.diag.fail("the expression is nested too deeply", .{});
        var left = try p.conjunction();
        while (try p.accept("or")) left = try p.binary(.@"or", left, try p.conjunction());
        return left;
    }

    fn conjunction(p: *Parser) Error!*const Expr {
        var left = try p.comparison();
        while (try p.accept("and")) left = try p.binary(.@"and", left, try p.comparison());
        return left;
    }

    fn comparison(p: *Parser) Error!*const Expr {
        const left = try p.sum();
        if (try p.accept("between")) {
            const low = try p.sum();
            try p.expect("and");
            const high = try p.sum();
            return p.binary(.@"and", try p.binary(.ge, left, low), try p.binary(.le, left, high));
        }
        const ops = .{ .{ "=", .eq }, .{ "<>", .ne }, .{ "!=", .ne }, .{ "<=", .le }, .{ ">=", .ge }, .{ "<", .lt }, .{ ">", .gt } };
        inline for (ops) |op| if (try p.accept(op[0])) return p.binary(op[1], left, try p.sum());
        return left;
    }

    fn sum(p: *Parser) Error!*const Expr {
        var left = try p.product();
        while (true) {
            if (try p.accept("+")) {
                left = try p.binary(.add, left, try p.product());
            } else if (try p.accept("-")) {
                left = try p.binary(.sub, left, try p.product());
            } else return left;
        }
    }

    fn product(p: *Parser) Error!*const Expr {
        var left = try p.primary();
        while (try p.accept("*")) left = try p.binary(.mul, left, try p.primary());
        return left;
    }

    fn primary(p: *Parser) Error!*const Expr {
        if (try p.accept("(")) {
            const inner = try p.expr();
            try p.expect(")");
            return inner;
        }
        if (try p.accept("-")) {
            p.depth += 1;
            defer p.depth -= 1;
            if (p.depth > max_depth) return p.diag.fail("the expression is nested too deeply", .{});
            return p.binary(.sub, try p.new(.{ .number = .{ .value = 0, .scale = 0 } }), try p.primary());
        }
        switch (p.token.tag) {
            .number => {
                const text = p.token.text;
                const parsed = table.parseDecimal(text) orelse
                    return p.diag.fail("the number {s} is not supported", .{text});
                try p.advance();
                return p.new(.{ .number = .{ .value = parsed.value, .scale = parsed.scale } });
            },
            .string => return p.new(.{ .string = try p.string() }),
            .word => {
                const name = try p.identifier();
                if (std.ascii.eqlIgnoreCase(name, "date") and p.token.tag == .string) {
                    const text = try p.string();
                    return p.new(.{ .date = table.parseDate(text) orelse
                        return p.diag.fail("'{s}' is not a date", .{text}) });
                }
                if (!try p.accept("(")) return p.new(.{ .column = name });
                const func = for (std.enums.values(AggregateFn)) |f| {
                    if (std.ascii.eqlIgnoreCase(name, @tagName(f))) break f;
                } else return p.diag.fail("the function {s} is not supported", .{name});
                const arg = if (func == .count and try p.accept("*")) null else try p.expr();
                try p.expect(")");
                return p.new(.{ .aggregate = .{ .func = func, .arg = arg } });
            },
            else => return p.unexpected("an expression"),
        }
    }

    fn new(p: *Parser, e: Expr) Error!*const Expr {
        const node = try p.arena.create(Expr);
        node.* = e;
        return node;
    }

    fn binary(p: *Parser, op: BinaryOp, left: *const Expr, right: *const Expr) Error!*const Expr {
        p.operators += 1;
        if (p.operators > max_operators) return p.diag.fail("the query has too many operators", .{});
        return p.new(.{ .binary = .{ .op = op, .left = left, .right = right } });
    }

    fn identifier(p: *Parser) Error![]const u8 {
        const reserved = [_][]const u8{ "select", "from", "where", "group", "order", "by", "limit", "and", "or", "as", "between", "not" };
        if (p.token.tag != .word) return p.unexpected("a name");
        for (reserved) |word| if (std.ascii.eqlIgnoreCase(word, p.token.text)) return p.unexpected("a name");
        const text = p.token.text;
        try p.advance();
        return text;
    }

    fn unsigned(p: *Parser) Error!usize {
        if (p.token.tag != .number) return p.unexpected("a number");
        const value = std.fmt.parseInt(usize, p.token.text, 10) catch return p.unexpected("a whole number");
        try p.advance();
        return value;
    }

    fn string(p: *Parser) Error![]const u8 {
        if (p.token.tag != .string) return p.unexpected("a string");
        const raw = p.token.text[1 .. p.token.text.len - 1];
        try p.advance();
        return std.mem.replaceOwned(u8, p.arena, raw, "''", "'");
    }

    fn accept(p: *Parser, text: []const u8) Error!bool {
        if (p.token.tag != .word and p.token.tag != .symbol) return false;
        if (!std.ascii.eqlIgnoreCase(p.token.text, text)) return false;
        try p.advance();
        return true;
    }

    fn expect(p: *Parser, comptime text: []const u8) Error!void {
        if (!try p.accept(text)) return p.unexpected(text);
    }

    fn unexpected(p: *Parser, wanted: []const u8) error{Sql} {
        const found = if (p.token.tag == .end) "the end" else p.token.text[0..@min(p.token.text.len, 60)];
        return p.diag.fail("expected {s} at byte {d}, found {s}", .{ wanted, p.pos - p.token.text.len, found });
    }

    fn advance(p: *Parser) Error!void {
        const s = p.source;
        while (p.pos < s.len) {
            if (std.ascii.isWhitespace(s[p.pos])) {
                p.pos += 1;
            } else if (std.mem.startsWith(u8, s[p.pos..], "--")) {
                p.pos = std.mem.indexOfScalarPos(u8, s, p.pos, '\n') orelse s.len;
            } else break;
        }
        const start = p.pos;
        if (start == s.len) {
            p.token = .{ .tag = .end, .text = "" };
            return;
        }
        var end = start + 1;
        const c = s[start];
        if (std.ascii.isAlphabetic(c) or c == '_') {
            while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '_')) end += 1;
            p.token = .{ .tag = .word, .text = s[start..end] };
        } else if (std.ascii.isDigit(c)) {
            while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == '.')) end += 1;
            p.token = .{ .tag = .number, .text = s[start..end] };
        } else if (c == '\'') {
            while (true) {
                end = std.mem.indexOfScalarPos(u8, s, end, '\'') orelse
                    return p.diag.fail("the string at byte {d} has no end", .{start});
                end += 1;
                if (end < s.len and s[end] == '\'') end += 1 else break;
            }
            p.token = .{ .tag = .string, .text = s[start..end] };
        } else {
            for ([_][]const u8{ "<=", ">=", "<>", "!=" }) |two| {
                if (std.mem.startsWith(u8, s[start..], two)) end = start + 2;
            }
            p.token = .{ .tag = .symbol, .text = s[start..end] };
        }
        p.pos = end;
    }
};
