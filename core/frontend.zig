const std = @import("std");
const PipelineStage = @import("pipeline.zig").Stage;
const Allocator = std.mem.Allocator;
const List = std.ArrayList;

pub const Error = Allocator.Error || error{Syntax};
pub const Location = struct { line: usize, column: usize };
pub const Diagnostic = struct { loc: Location = .{ .line = 1, .column = 1 }, message: []const u8 = "", source: ?[]const u8 = null,
    /// The source ended before what it opened: more text could complete it.
    incomplete: bool = false,
};
pub const Source = struct {
    path: []const u8,
    text: []const u8,
    /// A cup of Grappa's home or an installed one: it runs as a cup however
    /// it is loaded, and a bare load then merges it, as with a compiled one.
    cup: bool = false,
};
pub const Loader = struct {
    context: *anyopaque,
    load: *const fn (*anyopaque, Allocator, []const u8, []const u8) Error!?Source,
    /// Resolves a compiled cup for `name`, returning its absolute path (null
    /// when none exists). Extensionless names prefer a sibling `<name>.cup`;
    /// an explicit `.cup` name (or absolute path) loads exactly that file.
    cup: ?*const fn (*anyopaque, Allocator, []const u8, []const u8) Error!?[]const u8 = null,
    /// The source of the Zig cup that `load name` takes, when the program is
    /// to link it in. Asked when `cup` and `load` find nothing.
    ext: ?*const fn (*anyopaque, Allocator, []const u8, []const u8) Error!?Source = null,
    /// Why `name` is not loaded when there is a source that needs compiling.
    /// Asked when `cup`, `load` and `ext` find nothing.
    missing: ?*const fn (*anyopaque, Allocator, []const u8, []const u8) Error!?[]const u8 = null,
    /// What `check` can read of a cup that `load name` takes: of the compiled
    /// one at the given path, or, without a path, of a Zig source.
    behind: ?*const fn (*anyopaque, Allocator, []const u8, []const u8, ?[]const u8) Error!Behind = null,
};
pub const Behind = union(enum) {
    /// No source, or one that cannot be read.
    unseen,
    /// The Grappa source of a compiled cup.
    grappa: Source,
    /// The texts of a Zig cup's sources.
    zig: []const []const u8,
};

pub const Kind = enum {
    end,
    newline,
    comma,
    dot,
    colon,
    lparen,
    rparen,
    lbracket,
    rbracket,
    identifier,
    path,
    query,
    integer,
    decimal,
    string,
    nil,
    yes,
    no,
    assign,
    default,
    add_assign,
    sub_assign,
    mul_assign,
    div_assign,
    rem_assign,
    plus,
    minus,
    star,
    slash,
    percent,
    power,
    inc,
    dec,
    not,
    bitnot,
    equal,
    unequal,
    lt,
    le,
    gt,
    ge,
    cmp,
    left,
    right,
    pipe,
    bit_or,
    caret,
    amp,
    raw,
    logical_and,
    logical_or,
    catch_op,
};

pub const Token = struct { kind: Kind, text: []const u8, loc: Location, start: usize, end: usize };

pub const Node = struct {
    loc: Location,
    data: union(enum) {
        nil,
        boolean: bool,
        integer: i64,
        decimal: f64,
        string: []const u8,
        sequence: []*Node,
        tuple: []*Node,
        licks: []*Node,
        lick: struct { name: *Node, attributes: ?*Node = null, inner: ?*Node = null },
        name: Message,
        command_send: struct { receiver: *Node, selector: []const u8, program: []const u8, arguments: [][]const u8, ordinary: ?*Node, forced: bool = false, cli_name: ?[]const u8 = null },
        command_receiver,
        index: struct { receiver: *Node, key: *Node },
        invoke: struct { callee: *Node, args: []*Node },
        unary: struct { op: Kind, operand: *Node },
        binary: struct { op: Kind, a: *Node, b: *Node },
        catch_expr: struct { operand: *Node, handler: *Node },
        pipeline: struct { source: *Node, stages: []Stage },
        assign: struct { op: Kind, target: *Node, value: *Node },
        increment: struct { target: *Node, amount: i32, prefix: bool },
        function: struct { params: []*Node, body: *Node },
        class: struct { parent: ?*Node, constructor: ?*Node },
        conditional: struct { initial: ?*Node, condition: *Node, yes: *Node, no: ?*Node },
        loop: struct { condition: ?*Node, body: *Node },
        return_: *Node,
        break_,
        continue_,
        load_as: struct { path: *Node, alias: []const u8 },
        @"export": []const []const u8,
    },

    pub const Message = struct {
        receiver: ?*Node = null,
        name: []const u8,
        args: ?[]*Node = null,
        path: bool = false,
        query: bool = false,
        argument_start: ?usize = null,
        argument_end: ?usize = null,
    };

    pub const Stage = struct { loc: Location, op: PipelineStage, argument: ?*Node };
};

const operators = .{
    .{ "<=>", Kind.cmp },       .{ "++", Kind.inc },         .{ "--", Kind.dec },
    .{ "**", Kind.power },      .{ "<<", Kind.left },        .{ ">>", Kind.right },
    .{ "==", Kind.equal },      .{ "!=", Kind.unequal },     .{ "<=", Kind.le },
    .{ ">=", Kind.ge },         .{ "&&", Kind.logical_and }, .{ "||", Kind.logical_or },
    .{ ":=", Kind.default },    .{ "+=", Kind.add_assign },  .{ "-=", Kind.sub_assign },
    .{ "*=", Kind.mul_assign }, .{ "/=", Kind.div_assign },  .{ "%=", Kind.rem_assign },
    .{ "|>", Kind.bit_or },
};

fn identStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c == '@' or c >= 0x80;
}

fn identBody(c: u8) bool {
    return identStart(c) or std.ascii.isDigit(c);
}

fn wordKind(word: []const u8) Kind {
    return std.StaticStringMap(Kind).initComptime(.{
        .{ "nil", .nil },         .{ "true", .yes },      .{ "false", .no },
        .{ "and", .logical_and }, .{ "or", .logical_or }, .{ "not", .not },
        .{ "catch", .catch_op },
    }).get(word) orelse .identifier;
}

pub fn tokenize(a: Allocator, src: []const u8, diagnostic: *Diagnostic) Error![]Token {
    var result: List(Token) = .empty;
    var i: usize = 0;
    var line: usize = 1;
    var line_start: usize = 0;
    while (i < src.len) {
        const start = i;
        const loc: Location = .{ .line = line, .column = i - line_start + 1 };
        const c = src[i];
        i += 1;
        var kind: Kind = undefined;
        if (c == ' ' or c == '\t' or c == '\x0b' or c == '\x0c') continue;
        if (c == '#') {
            while (i < src.len and src[i] != '\n' and src[i] != '\r') : (i += 1) {}
            continue;
        }
        if (c == '\n' or c == '\r') {
            if (c == '\r' and i < src.len and src[i] == '\n') i += 1;
            kind = .newline;
            line += 1;
            line_start = i;
        } else if (identStart(c) or (c == '/' and i < src.len and identStart(src[i]))) {
            if (c == '/') i += 1;
            while (i < src.len) {
                if (identBody(src[i])) {
                    i += 1;
                } else if ((src[i] == '.' or src[i] == ':') and i + 1 < src.len and identBody(src[i + 1])) {
                    i += 2;
                } else break;
            }
            if (i < src.len and src[i] == '?') i += 1;
            kind = if (c == '/') .path else wordKind(src[start..i]);
        } else if (std.ascii.isDigit(c)) {
            kind = .integer;
            if (c == '0' and i < src.len and (src[i] == 'x' or src[i] == 'X')) {
                i += 1;
                const digits = i;
                while (i < src.len and std.ascii.isHex(src[i])) : (i += 1) {}
                if (digits == i) {
                    diagnostic.* = .{ .loc = loc, .message = "expected hexadecimal digits" };
                    return error.Syntax;
                }
            } else {
                while (i < src.len and std.ascii.isDigit(src[i])) : (i += 1) {}
                if (i + 1 < src.len and src[i] == '.' and std.ascii.isDigit(src[i + 1])) {
                    kind = .decimal;
                    i += 1;
                    while (i < src.len and std.ascii.isDigit(src[i])) : (i += 1) {}
                }
                if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
                    var exponent = i + 1;
                    if (exponent < src.len and (src[exponent] == '+' or src[exponent] == '-')) exponent += 1;
                    if (exponent < src.len and std.ascii.isDigit(src[exponent])) {
                        kind = .decimal;
                        i = exponent;
                        while (i < src.len and std.ascii.isDigit(src[i])) : (i += 1) {}
                    }
                }
            }
        } else if (c == '\'' or c == '"') {
            var decoded: List(u8) = .empty;
            while (i < src.len) {
                const byte = src[i];
                i += 1;
                if (byte == c) {
                    if (c == '\'' and i < src.len and src[i] == '\'') {
                        i += 1;
                        try decoded.append(a, '\'');
                        continue;
                    }
                    break;
                }
                if (byte == '\n') {
                    line += 1;
                    line_start = i;
                }
                if (c != '"' or byte != '\\') {
                    try decoded.append(a, byte);
                    continue;
                }
                if (i == src.len) break;
                const escaped = src[i];
                i += 1;
                if (escaped == '\n') {
                    line += 1;
                    line_start = i;
                }
                if (escaped == 'u' or escaped == 'U') {
                    var first = i;
                    var last = i;
                    if (escaped == 'u') {
                        last = @min(i + 4, src.len);
                        i = last;
                    } else if (i < src.len and src[i] == '{') {
                        i += 1;
                        first = i;
                        while (i < src.len and std.ascii.isHex(src[i])) : (i += 1) {}
                        last = i;
                        if (i < src.len and src[i] == '}') i += 1 else last = first;
                    }
                    const cp = std.fmt.parseInt(u21, src[first..last], 16) catch {
                        diagnostic.* = .{ .loc = loc, .message = "invalid Unicode escape" };
                        return error.Syntax;
                    };
                    var encoded: [4]u8 = undefined;
                    const size = std.unicode.utf8Encode(cp, &encoded) catch {
                        diagnostic.* = .{ .loc = loc, .message = "invalid Unicode scalar" };
                        return error.Syntax;
                    };
                    try decoded.appendSlice(a, encoded[0..size]);
                } else {
                    try decoded.append(a, switch (escaped) {
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'b' => 8,
                        'f' => 12,
                        else => escaped,
                    });
                }
            } else {
                diagnostic.* = .{ .loc = loc, .message = "unterminated string", .incomplete = true };
                return error.Syntax;
            }
            if (i == 0 or src[i - 1] != c) {
                diagnostic.* = .{ .loc = loc, .message = "unterminated string", .incomplete = true };
                return error.Syntax;
            }
            try result.append(a, .{ .kind = .string, .text = try decoded.toOwnedSlice(a), .loc = loc, .start = start, .end = i });
            continue;
        } else {
            var compound: ?Kind = null;
            inline for (operators) |pair| {
                if (compound == null and std.mem.startsWith(u8, src[start..], pair[0])) {
                    compound = pair[1];
                    i = start + pair[0].len;
                }
            }
            kind = compound orelse switch (c) {
                ',' => .comma,
                '.' => .dot,
                ':' => .colon,
                '(' => .lparen,
                ')' => .rparen,
                '[' => .lbracket,
                ']' => .rbracket,
                '?' => .query,
                '=' => .assign,
                '+' => .plus,
                '-' => .minus,
                '*' => .star,
                '/' => .slash,
                '%' => .percent,
                '~' => .bitnot,
                '!' => .not,
                '<' => .lt,
                '>' => .gt,
                '|' => .pipe,
                '^' => .caret,
                '&' => .amp,
                else => .raw,
            };
        }
        try result.append(a, .{ .kind = kind, .text = src[start..i], .loc = loc, .start = start, .end = i });
    }
    try result.append(a, .{ .kind = .end, .text = "", .loc = .{ .line = line, .column = i - line_start + 1 }, .start = i, .end = i });
    return result.toOwnedSlice(a);
}

pub fn parse(a: Allocator, source: []const u8, diagnostic: *Diagnostic) Error!*Node {
    var parser: Parser = .{ .a = a, .source = source, .tokens = try tokenize(a, source, diagnostic), .diagnostic = diagnostic };
    return parser.sequence(.end, false, false);
}

const Parser = struct {
    a: Allocator,
    source: []const u8,
    tokens: []Token,
    diagnostic: *Diagnostic,
    pos: usize = 0,
    nesting: usize = 0,
    limit: usize = std.math.maxInt(usize),
    terminator: Kind = .end,

    fn token(p: *Parser) Token {
        var current = p.tokens[p.pos];
        if (p.pos == p.limit) current.kind = .end;
        return current;
    }
    fn ahead(p: *const Parser, index: usize) Token {
        var following = p.tokens[@min(index, p.tokens.len - 1)];
        if (index >= p.limit) following.kind = .end;
        return following;
    }
    fn take(p: *Parser) Token {
        const t = p.token();
        if (t.kind != .end) p.pos += 1;
        return t;
    }
    fn eat(p: *Parser, kind: Kind) bool {
        if (p.token().kind != kind) return false;
        _ = p.take();
        return true;
    }
    fn word(p: *Parser, text: []const u8) bool {
        return p.token().kind == .identifier and std.mem.eql(u8, p.token().text, text);
    }
    fn fail(p: *Parser, description: []const u8) Error {
        p.diagnostic.* = .{ .loc = p.token().loc, .message = description, .incomplete = p.token().kind == .end };
        return error.Syntax;
    }
    fn failAt(p: *Parser, loc: Location, description: []const u8) Error {
        p.diagnostic.* = .{ .loc = loc, .message = description };
        return error.Syntax;
    }
    fn expect(p: *Parser, k: Kind, description: []const u8) Error!void {
        if (!p.eat(k)) return p.fail(description);
    }
    fn lines(p: *Parser) void {
        while (p.eat(.newline)) {}
    }
    fn separators(p: *Parser) void {
        while (p.eat(.newline) or p.eat(.comma)) {}
    }

    fn make(p: *Parser, loc: Location, data: @FieldType(Node, "data")) Error!*Node {
        const result = try p.a.create(Node);
        result.* = .{ .loc = loc, .data = data };
        return result;
    }

    fn sequence(p: *Parser, until: Kind, is_tuple: bool, signature: bool) Error!*Node {
        const previous = p.terminator;
        p.terminator = until;
        defer p.terminator = previous;
        const loc = p.token().loc;
        var items: List(*Node) = .empty;
        p.separators();
        while (p.token().kind != until) {
            if (p.token().kind == .end) return p.fail("unclosed block or list");
            try items.append(p.a, try p.exprMode(1, true, signature));
            if (p.token().kind == until) break;
            if (!p.eat(.newline) and !p.eat(.comma)) return p.fail("expected a statement separator");
            p.separators();
        }
        _ = p.take();
        const slice = try items.toOwnedSlice(p.a);
        return p.make(loc, if (is_tuple) .{ .tuple = slice } else .{ .sequence = slice });
    }

    fn block(p: *Parser) Error!*Node {
        try p.expect(.colon, "expected ':' to start a block");
        return p.sequence(.dot, false, false);
    }

    fn paren(p: *Parser, allow_signature: bool) Error![]*Node {
        return (try p.parenthesized(allow_signature)).data.tuple;
    }

    fn parenthesized(p: *Parser, allow_signature: bool) Error!*Node {
        const signature = allow_signature and p.signatureAhead();
        try p.expect(.lparen, "expected '('");
        return p.sequence(.rparen, true, signature);
    }

    fn signatureAhead(p: *const Parser) bool {
        var level: usize = 0;
        var brackets: usize = 0;
        for (p.tokens[p.pos..], p.pos..) |t, index| switch (t.kind) {
            .lbracket => brackets += 1,
            .rbracket => brackets -|= 1,
            .lparen => if (brackets == 0) {
                level += 1;
            },
            .rparen => if (brackets == 0) {
                level -= 1;
                if (level == 0) return p.tokens[index + 1].kind == .colon;
            },
            .end => break,
            else => {},
        };
        return false;
    }

    fn expr(p: *Parser, min: u8, allow_block: bool) Error!*Node {
        return p.exprMode(min, allow_block, false);
    }

    fn exprMode(p: *Parser, min: u8, allow_block: bool, signature: bool) Error!*Node {
        p.nesting += 1;
        defer p.nesting -= 1;
        if (p.nesting > 256) return p.fail("expression nesting is too deep");
        return p.expressionTail(try p.atom(allow_block), min, allow_block, signature);
    }

    fn expressionTail(p: *Parser, prefix: *Node, min: u8, allow_block: bool, signature: bool) Error!*Node {
        var lhs = try p.chainTail(prefix, allow_block, if (!signature and min <= precedence(.pipe)) min else null);
        while (true) {
            const op = p.token();
            const binding = if (signature and op.kind == .pipe) precedence(.bit_or) else precedence(op.kind);
            if (binding < min) break;
            if (op.kind == .pipe and !signature) {
                lhs = try p.pipeline(lhs, allow_block);
                continue;
            }
            _ = p.take();
            p.lines();
            const assign = binding == 2;
            const rhs = try p.exprMode(binding + @as(u8, if (assign) 0 else 1), allow_block, signature);
            lhs = if (assign)
                try p.make(op.loc, .{ .assign = .{ .op = op.kind, .target = lhs, .value = rhs } })
            else if (op.kind == .catch_op)
                try p.make(op.loc, .{ .catch_expr = .{ .operand = lhs, .handler = rhs } })
            else
                try p.make(op.loc, .{ .binary = .{ .op = op.kind, .a = lhs, .b = rhs } });
        }
        return lhs;
    }

    fn pipeline(p: *Parser, source: *Node, allow_block: bool) Error!*Node {
        const loc = p.token().loc;
        var stages: List(Node.Stage) = .empty;
        while (p.eat(.pipe)) {
            if (stages.items.len != 0 and stages.items[stages.items.len - 1].op.isSink())
                return p.fail("a pipeline sink must be the last stage");
            p.lines();
            const name = p.token();
            if (name.kind != .identifier) return p.fail("expected a pipeline stage; use |> for bitwise OR");
            const op = std.meta.stringToEnum(PipelineStage, name.text) orelse return p.fail("unknown pipeline stage");
            const message_node = try p.message(null, allow_block);
            const args = message_node.data.name.args orelse &.{};
            if (args.len != @as(usize, if (op.isSink()) 0 else 1)) {
                p.diagnostic.* = .{ .loc = name.loc, .message = if (op.isSink()) "pipeline sink takes no arguments" else "pipeline stage takes one argument" };
                return error.Syntax;
            }
            try stages.append(p.a, .{ .op = op, .loc = name.loc, .argument = if (args.len == 0) null else args[0] });
        }
        return p.make(loc, .{ .pipeline = .{ .source = source, .stages = try stages.toOwnedSlice(p.a) } });
    }

    fn chain(p: *Parser, allow_block: bool) Error!*Node {
        return p.chainTail(try p.atom(allow_block), allow_block, null);
    }

    fn chainTail(p: *Parser, prefix: *Node, allow_block: bool, command_min: ?u8) Error!*Node {
        var lhs = prefix;
        while (true) {
            const t = p.token();
            if (p.word("else") or p.word("elsif")) break;
            // `as` can only be the load-as form after a bare `load`, never a message.
            if (p.aliasAhead() and loadHead(lhs)) return p.fail("load as requires a literal path");
            // A command name is separated from its receiver by whitespace. Paths are
            // joined by the tokenizer, so /usr/bin/true is one word, and a leading dot
            // continues into a relative program such as ./tool.
            if (command_min) |min| {
                // A literal argument separated from its message name by whitespace can
                // be the first word of a command. Keep the original send as the
                // ordinary parse so non-CLI receivers keep their existing meaning.
                if (lhs.data == .name) {
                    const msg = lhs.data.name;
                    if (msg.receiver == null and msg.args != null) if (msg.argument_start) |literal_at| {
                        if (literal_at > 0 and literal_at < p.pos) {
                            const name_token = p.tokens[literal_at - 1];
                            const name_text = if (name_token.kind == .path) name_token.text[1..] else name_token.text;
                            const command_word = switch (p.tokens[literal_at].kind) {
                                .yes, .no, .string, .lbracket => true,
                                else => false,
                            };
                            if (command_word and (name_token.kind == .identifier or name_token.kind == .path) and
                                std.mem.eql(u8, name_text, msg.name) and p.tokens[literal_at].start > name_token.end)
                            {
                                const ordinary_node = try p.a.create(Node);
                                ordinary_node.* = lhs.*;
                                ordinary_node.data.name.argument_start = null;
                                // The command receiver is the bare name only: keeping the
                                // arguments would make the interpreter and emitter evaluate
                                // the ordinary send twice (once as receiver, once as ordinary).
                                const receiver_node = try p.a.create(Node);
                                receiver_node.* = lhs.*;
                                receiver_node.data.name.args = null;
                                receiver_node.data.name.argument_start = null;
                                receiver_node.data.name.argument_end = null;
                                if (try p.commandSend(receiver_node, min, allow_block, literal_at, ordinary_node, msg.argument_end orelse p.pos)) |node| return node;
                            }
                        }
                    };
                }
                switch (t.kind) {
                    .identifier, .path, .yes, .no, .string, .lbracket => if (t.start > p.tokens[p.pos - 1].end) {
                        if (try p.commandSend(lhs, min, allow_block, p.pos, null, p.pos)) |node| return node;
                    },
                    .dot => if (t.start > p.tokens[p.pos - 1].end and p.commandPathContinues(p.pos)) {
                        if (try p.commandSend(lhs, min, allow_block, p.pos, null, p.pos)) |node| return node;
                    },
                    else => {},
                }
            }
            if (allow_block and p.word("if")) {
                _ = p.take();
                lhs = try p.conditional(t.loc, lhs);
            } else if (allow_block and p.word("Class")) {
                // `Pair Class` is inheritance; `Pair Class (l, r): …` would
                // otherwise read the parentheses as a call on the parent.
                if (p.tokens[p.pos + 1].kind == .lparen) return p.fail("expected ':' to start a block");
                _ = p.take();
                lhs = try p.classNode(t.loc, lhs);
            } else if (t.kind == .identifier or t.kind == .path or t.kind == .query) {
                lhs = try p.message(lhs, allow_block);
            } else if (t.kind == .lbracket) {
                _ = p.take();
                p.lines();
                const index_node = try p.expr(1, true);
                p.lines();
                try p.expect(.rbracket, "expected ']'");
                lhs = try p.make(t.loc, .{ .index = .{ .receiver = lhs, .key = index_node } });
            } else if (t.kind == .lparen) {
                lhs = try p.make(t.loc, .{ .invoke = .{ .callee = lhs, .args = try p.paren(false) } });
            } else if (t.kind == .inc or t.kind == .dec) {
                _ = p.take();
                lhs = try p.make(t.loc, .{ .increment = .{ .target = lhs, .amount = if (t.kind == .inc) 1 else -1, .prefix = false } });
            } else break;
        }
        return lhs;
    }

    fn commandBoundary(p: *const Parser, index: usize, word_start: usize) bool {
        if (index == p.limit) return true;
        const t = p.tokens[index];
        const inside_word = word_start != index;
        switch (t.kind) {
            .end, .newline, .comma, .colon, .lparen, .rparen, .lbracket, .rbracket, .pipe, .bit_or => return true,
            .assign, .default, .add_assign, .sub_assign, .mul_assign, .div_assign, .rem_assign => {
                const start = p.tokens[word_start].kind;
                if (!inside_word or (start != .minus and start != .dec)) return true;
            },
            else => {},
        }
        const next = p.tokens[index + 1];
        const word_continues = next.kind != .end and next.kind != .newline and next.start == t.end;
        if (t.kind == .dot and p.terminator == .dot and !p.commandPathContinues(index)) return true;
        if (!inside_word) {
            return switch (t.kind) {
                .equal, .unequal, .lt, .le, .gt, .ge, .cmp, .left, .right => true,
                .logical_and, .logical_or, .catch_op => true,
                .identifier => !word_continues and (std.mem.eql(u8, t.text, "if") or std.mem.eql(u8, t.text, "else") or
                    std.mem.eql(u8, t.text, "elsif") or std.mem.eql(u8, t.text, "Class")),
                else => false,
            };
        }
        return false;
    }

    fn commandPathContinues(p: *const Parser, dot: usize) bool {
        var slash = dot + 1;
        if (p.tokens[slash].kind == .dot and p.tokens[slash].start == p.tokens[dot].end) slash += 1;
        const next = p.tokens[slash];
        return slash < p.limit and next.start == p.tokens[slash - 1].end and (next.kind == .path or next.kind == .slash);
    }

    fn commandSend(p: *Parser, receiver: *Node, min: u8, allow_block: bool, start: usize, ordinary_prefix: ?*Node, ordinary_start: usize) Error!?*Node {
        if (p.nesting == 256) return null;
        const first = p.tokens[start];
        const bracket_program = first.kind == .lbracket;
        var end = start;
        var words: List([]const u8) = .empty;
        while (true) {
            const t = p.tokens[end];
            // '[' opens a command, and its matching ']' is the final operand of
            // Bash's test builtin rather than a Grappa boundary.
            const bracket_word = (t.kind == .lbracket and end == start) or (bracket_program and t.kind == .rbracket);
            if (!bracket_word and p.commandBoundary(end, end)) break;
            const word_start = end;
            end += 1;
            while (p.tokens[end].start == p.tokens[end - 1].end and !p.commandBoundary(end, word_start)) end += 1;
            if (end == word_start + 1) {
                try words.append(p.a, p.tokens[word_start].text);
            } else {
                var joined: List(u8) = .empty;
                for (p.tokens[word_start..end]) |piece| try joined.appendSlice(p.a, piece.text);
                try words.append(p.a, joined.items);
            }
        }
        // `as` after a bare `load` can only be the load-as form, even inside
        // the words of a command, so a non-literal `load` before it is a typo.
        if (loadHead(receiver)) for (start..end) |i| {
            if (p.tokens[i].kind == .identifier and std.mem.eql(u8, p.tokens[i].text, "as") and p.tokens[i + 1].kind == .identifier)
                return p.failAt(p.tokens[i].loc, "load as requires a literal path");
        };
        const single = words.items.len == 1 and end == start + 1;
        const program_only = switch (first.kind) {
            .yes, .no, .string, .lbracket => false,
            else => true,
        };
        if (words.items.len == 0 or (single and program_only)) return null;
        if (end != p.limit) {
            const boundary = p.tokens[end].kind;
            switch (boundary) {
                .lparen, .lbracket, .colon, .assign, .default, .add_assign, .sub_assign, .mul_assign, .div_assign, .rem_assign => return null,
                .newline => if (precedence(p.tokens[end - 1].kind) != 0) {
                    // A trailing operator can continue the Grappa expression on the next line.
                    var next = end + 1;
                    while (next < p.limit and p.tokens[next].kind == .newline) next += 1;
                    if (next < p.limit and p.tokens[next].kind != .end and p.tokens[next].kind != p.terminator) return null;
                },
                else => {},
            }
            const following = precedence(boundary);
            // Leave operators outside the alternate parse when the following operator binds more tightly.
            if (following > min) for (p.tokens[start..end]) |piece| {
                const binding = precedence(piece.kind);
                if (binding != 0 and binding < following) return null;
            };
        }

        // A quoted command name has no ordinary interpretation and always dispatches
        // as a command, including when it collides with a CLI control method.
        const forced = first.kind == .string;
        var regular: ?*Node = null;
        if (!forced or ordinary_prefix != null) {
            // Parse the same span as an ordinary expression for receivers with a matching method.
            var diagnostic: Diagnostic = .{};
            var ordinary = p.*;
            ordinary.pos = if (ordinary_prefix != null) ordinary_start else start;
            ordinary.limit = end;
            ordinary.diagnostic = &diagnostic;
            ordinary.nesting += 1;
            if (ordinary_prefix) |prefix| {
                regular = ordinary.expressionTail(prefix, min, allow_block, false) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    error.Syntax => null,
                };
                if (regular != null and ordinary.pos != end) regular = null;
            } else {
                const slot = try p.make(first.loc, .command_receiver);
                regular = ordinary.commandOrdinary(slot, min, allow_block) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    error.Syntax => null,
                };
            }
        }
        p.pos = end;
        return p.make(first.loc, .{ .command_send = .{
            .receiver = receiver,
            .selector = first.text,
            .program = words.items[0],
            .arguments = words.items[1..],
            .ordinary = regular,
            .forced = forced,
            .cli_name = if (ordinary_prefix != null and receiver.data == .name and
                receiver.data.name.args == null and receiver.data.name.receiver == null and
                !receiver.data.name.path and !receiver.data.name.query)
                receiver.data.name.name
            else
                null,
        } });
    }

    fn commandOrdinary(p: *Parser, receiver: *Node, min: u8, allow_block: bool) Error!?*Node {
        const first = try p.message(receiver, allow_block);
        const body = try p.expressionTail(first, min, allow_block, false);
        return if (p.pos == p.limit) body else null;
    }

    fn atom(p: *Parser, allow_block: bool) Error!*Node {
        const t = p.token();
        switch (t.kind) {
            .minus, .plus, .not, .bitnot => {
                _ = p.take();
                p.lines();
                const operand = if (t.kind == .not or t.kind == .bitnot) try p.chain(allow_block) else try p.atom(allow_block);
                return p.make(t.loc, .{ .unary = .{ .op = t.kind, .operand = operand } });
            },
            .inc, .dec => {
                _ = p.take();
                return p.make(t.loc, .{ .increment = .{ .target = try p.atom(false), .amount = if (t.kind == .inc) 1 else -1, .prefix = true } });
            },
            .lparen => {
                const list = try p.parenthesized(allow_block);
                if (allow_block and p.token().kind == .colon)
                    return p.make(t.loc, .{ .function = .{ .params = list.data.tuple, .body = try p.block() } });
                return list;
            },
            .lbracket => return p.lickList(),
            .colon => {
                if (!allow_block) return p.fail("expected an expression before ':'");
                return p.make(t.loc, .{ .function = .{ .params = &.{}, .body = try p.block() } });
            },
            .pipe => {
                _ = p.take();
                return p.sequence(.dot, false, false);
            },
            .identifier => {
                if (allow_block) {
                    if (p.word("if")) {
                        _ = p.take();
                        return p.conditional(t.loc, null);
                    }
                    if (p.word("Class")) {
                        _ = p.take();
                        return p.classNode(t.loc, null);
                    }
                    if (p.word("while") or p.word("loop")) {
                        _ = p.take();
                        const condition = if (std.mem.eql(u8, t.text, "while")) try p.conditionExpr() else null;
                        return p.make(t.loc, .{ .loop = .{ .condition = condition, .body = try p.block() } });
                    }
                    if (p.word("return")) {
                        _ = p.take();
                        const result = switch (p.token().kind) {
                            .dot, .end, .comma, .newline, .rparen => try p.make(t.loc, .nil),
                            else => try p.expr(1, false),
                        };
                        return p.make(t.loc, .{ .return_ = if (result.data == .tuple and result.data.tuple.len <= 1)
                            if (result.data.tuple.len == 1) result.data.tuple[0] else try p.make(t.loc, .nil)
                        else
                            result });
                    }
                    if (p.word("break")) {
                        _ = p.take();
                        return p.make(t.loc, .break_);
                    }
                    if (p.word("continue")) {
                        _ = p.take();
                        return p.make(t.loc, .continue_);
                    }
                    if (p.word("export") and p.exportAhead()) {
                        _ = p.take();
                        return p.exportList(t.loc);
                    }
                }
                return p.message(null, allow_block);
            },
            .path, .query => return p.message(null, allow_block),
            else => return p.literal(),
        }
    }

    fn literal(p: *Parser) Error!*Node {
        const t = p.take();
        return p.make(t.loc, switch (t.kind) {
            .nil => .nil,
            .yes => .{ .boolean = true },
            .no => .{ .boolean = false },
            .integer => .{ .integer = std.fmt.parseInt(i64, t.text, if (std.mem.startsWith(u8, t.text, "0x") or std.mem.startsWith(u8, t.text, "0X")) 0 else 10) catch return p.fail("integer is outside the supported range") },
            .decimal => .{ .decimal = std.fmt.parseFloat(f64, t.text) catch return p.fail("invalid decimal") },
            .string => .{ .string = t.text },
            else => return p.fail("expected an expression"),
        });
    }

    fn message(p: *Parser, receiver: ?*Node, allow_block: bool) Error!*Node {
        const query = p.eat(.query);
        if (query) p.lines();
        const t = p.take();
        var msg: Node.Message = .{ .receiver = receiver, .name = t.text, .query = query };
        if (t.kind == .path) {
            msg.path = true;
            msg.name = t.text[1..];
        } else if (t.kind != .identifier) return p.fail("expected a message name");
        if (!msg.path) {
            if (p.token().kind == .lparen) {
                const args = try p.paren(allow_block);
                msg.args = if (allow_block and p.token().kind == .colon)
                    try p.one(try p.make(t.loc, .{ .function = .{ .params = args, .body = try p.block() } }))
                else
                    args;
            } else if (isLiteral(p.token().kind)) {
                msg.argument_start = p.pos;
                const value = try p.literal();
                msg.argument_end = p.pos;
                msg.args = try p.one(value);
                if (allow_block and (p.token().kind == .lparen or p.token().kind == .colon)) {
                    const after_value = p.pos;
                    const params: []*Node = if (p.token().kind == .lparen) try p.paren(true) else &.{};
                    if (p.token().kind == .colon) {
                        const block_node = try p.make(t.loc, .{ .function = .{ .params = params, .body = try p.block() } });
                        const args = try p.a.alloc(*Node, 2);
                        args[0] = value;
                        args[1] = block_node;
                        msg.args = args;
                    } else p.pos = after_value;
                }
            } else if (receiver != null and std.mem.eql(u8, msg.name, "extend") and p.token().kind == .identifier and
                !p.word("if") and !p.word("else") and !p.word("elsif") and !p.word("Class"))
            {
                const mixin = p.take();
                msg.args = try p.one(try p.make(mixin.loc, .{ .name = .{ .name = mixin.text } }));
            } else if (receiver == null and !query and asyncWord(msg.name) and p.token().kind == .identifier and
                !p.word("if") and !p.word("else") and !p.word("elsif") and !p.word("Class"))
            {
                // `async work` and `await job` (plans/fibers-async.md R.2,
                // change 1): like `extend`, a bare name after the word is
                // the argument.
                const value = p.take();
                msg.args = try p.one(try p.make(value.loc, .{ .name = .{ .name = value.text } }));
            } else if (allow_block and p.token().kind == .colon) {
                msg.args = try p.one(try p.make(t.loc, .{ .function = .{ .params = &.{}, .body = try p.block() } }));
            } else if (p.token().kind == .lbracket and p.token().loc.column > t.loc.column + t.text.len) {
                msg.argument_start = p.pos;
                msg.args = (try p.lickList()).data.licks;
                msg.argument_end = p.pos;
            }
        }
        // `load "x" as y` is the one place `as` is a keyword. It is read
        // here, directly after the bare `load` message, before a chain can
        // turn `as` into a command word; any other `load` shape before `as`
        // is a typo of this form rather than a message send.
        if (receiver == null and !msg.path and !query and std.mem.eql(u8, msg.name, "load") and p.aliasAhead()) {
            if (!literalPath(msg)) return p.fail("load as requires a literal path");
            _ = p.take();
            const alias = p.take();
            if (!bareIdentifier(alias.text)) return p.failAt(alias.loc, "load as requires a name");
            return p.make(t.loc, .{ .load_as = .{ .path = msg.args.?[0], .alias = alias.text } });
        }
        return p.make(t.loc, .{ .name = msg });
    }

    /// The word `as` with a name after it.
    fn aliasAhead(p: *Parser) bool {
        return p.word("as") and p.ahead(p.pos + 1).kind == .identifier;
    }

    /// The two words that take a bare name as their argument.
    fn asyncWord(name: []const u8) bool {
        return std.mem.eql(u8, name, "async") or std.mem.eql(u8, name, "await");
    }

    /// An identifier token that is a plain name. The tokenizer folds a
    /// trailing `?` into the word, and such a word is a query, never a
    /// binding anyone could read back.
    fn bareIdentifier(text: []const u8) bool {
        return text[text.len - 1] != '?';
    }

    /// `load "x"` exactly: a bare `load` whose only argument is a string
    /// literal written without parentheses, the only `load` the `as` form
    /// accepts.
    fn literalPath(msg: Node.Message) bool {
        const args = msg.args orelse return false;
        return msg.argument_start != null and args.len == 1 and args[0].data == .string;
    }

    /// A message chain that starts with a bare `load`, seen through the
    /// postfix forms a command or a call wrap it in.
    fn loadHead(node: *const Node) bool {
        var cursor = node;
        while (true) switch (cursor.data) {
            .name => |msg| {
                const receiver = msg.receiver orelse return !msg.path and std.mem.eql(u8, msg.name, "load");
                cursor = receiver;
            },
            .command_send => |item| cursor = item.receiver,
            .invoke => |item| cursor = item.callee,
            .index => |item| cursor = item.receiver,
            else => return false,
        };
    }

    /// `export` opens an export statement only when a name follows it;
    /// every other `export` is an ordinary message.
    fn exportAhead(p: *Parser) bool {
        const next = p.ahead(p.pos + 1);
        if (next.kind != .identifier) return false;
        for ([_][]const u8{ "if", "else", "elsif", "Class", "while", "loop", "return", "break", "continue" }) |keyword| {
            if (std.mem.eql(u8, next.text, keyword)) return false;
        }
        return true;
    }

    /// The token after an exported name: the list's comma, a statement
    /// separator, the end of input, or a bracket or block terminator.
    fn exportSeparator(p: *const Parser, index: usize) bool {
        const kind = p.ahead(index).kind;
        return kind == .comma or kind == .newline or kind == .end or kind == .rbracket or kind == p.terminator;
    }

    /// `export A, b`: the names a loaded file or cup publishes. The list
    /// claims a comma only while another bare name follows it, so
    /// `export A, b = 1` still ends the list at the comma and starts the
    /// next statement there, as does a trailing comma.
    fn exportList(p: *Parser, loc: Location) Error!*Node {
        var names: List([]const u8) = .empty;
        while (true) {
            const name = p.take();
            if (!bareIdentifier(name.text)) return p.failAt(name.loc, "export expects a comma-separated list of names");
            try names.append(p.a, name.text);
            if (!p.exportSeparator(p.pos)) return p.fail("export expects a comma-separated list of names");
            if (p.token().kind != .comma) break;
            var next = p.pos + 1;
            while (p.ahead(next).kind == .newline) next += 1;
            if (p.ahead(next).kind != .identifier or !p.exportSeparator(next + 1)) break;
            p.pos = next;
        }
        return p.make(loc, .{ .@"export" = try names.toOwnedSlice(p.a) });
    }

    fn one(p: *Parser, value: *Node) Error![]*Node {
        const out = try p.a.alloc(*Node, 1);
        out[0] = value;
        return out;
    }

    fn conditionExpr(p: *Parser) Error!*Node {
        if (p.token().kind == .lparen) {
            const args = try p.paren(false);
            if (args.len == 0) return p.fail("expected a condition");
            const last = args[args.len - 1];
            // `if ((x))` asks for `x`, as an operator does: a tuple is always true.
            if (last.data == .tuple and last.data.tuple.len == 1 and last.data.tuple[0].data != .assign)
                return last.data.tuple[0];
            return last;
        }
        return p.expr(1, false);
    }

    fn conditional(p: *Parser, loc: Location, initial: ?*Node) Error!*Node {
        const condition = try p.conditionExpr();
        const yes = try p.block();
        const after_yes = p.pos;
        p.lines();
        const no = if (p.word("elsif")) blk: {
            _ = p.take();
            break :blk try p.conditional(loc, null);
        } else if (p.word("else")) blk: {
            _ = p.take();
            break :blk try p.block();
        } else blk: {
            p.pos = after_yes;
            break :blk null;
        };
        return p.make(loc, .{ .conditional = .{ .initial = initial, .condition = condition, .yes = yes, .no = no } });
    }

    fn classNode(p: *Parser, loc: Location, parent: ?*Node) Error!*Node {
        // The keyword is `Class`; lowercase `class` is an ordinary
        // identifier, so `(class="x")` is a named table with a `class` key.
        const params: []*Node = if (p.token().kind == .lparen) try p.paren(true) else &.{};
        const constructor = if (p.token().kind == .colon)
            try p.make(loc, .{ .function = .{ .params = params, .body = try p.block() } })
        else
            null;
        if (params.len != 0 and constructor == null) return p.fail("expected a class constructor body");
        return p.make(loc, .{ .class = .{ .parent = parent, .constructor = constructor } });
    }

    fn lickList(p: *Parser) Error!*Node {
        p.nesting += 1;
        defer p.nesting -= 1;
        if (p.nesting > 256) return p.fail("lick nesting is too deep");
        const t = p.take();
        var items: List(*Node) = .empty;
        p.separators();
        while (p.token().kind != .rbracket) {
            const name = p.take();
            if (name.kind == .end) return p.fail("unclosed lick");
            const tag = try p.make(name.loc, .{ .string = name.text });
            var attrs: ?*Node = null;
            var inner: ?*Node = null;
            if (p.eat(.lparen)) attrs = try p.sequence(.rparen, true, false);
            const value = p.token();
            if (!lickSeparator(value.kind)) {
                if (value.kind == .end) return p.fail("unclosed lick");
                const next = p.tokens[p.pos + 1].kind;
                inner = if (value.kind == .lbracket)
                    try p.lickList()
                else if (isLiteral(value.kind) and (lickSeparator(next) or next == .lparen))
                    try p.literal()
                else
                    try p.lickRaw();
            }
            if (attrs == null and p.eat(.lparen)) attrs = try p.sequence(.rparen, true, false);
            if (!lickSeparator(p.token().kind)) return p.fail("expected a lick separator");
            try items.append(p.a, try p.make(name.loc, .{ .lick = .{ .name = tag, .attributes = attrs, .inner = inner } }));
            p.separators();
        }
        _ = p.take();
        return p.make(t.loc, .{ .licks = try items.toOwnedSlice(p.a) });
    }

    fn lickRaw(p: *Parser) Error!*Node {
        const start = p.token();
        var end = start.end;
        var delimiters: [256]u8 = undefined;
        var depth: usize = 0;
        while (true) {
            const current = p.token();
            if (current.kind == .end) return p.fail("unclosed lick");
            if (depth == 0 and lickSeparator(current.kind)) {
                if (current.kind == .rbracket) break;
                var next = p.pos + 1;
                while (p.tokens[next].kind == .newline or p.tokens[next].kind == .comma) next += 1;
                if (lickDelimiter(p.tokens[next]) == 0 or std.mem.indexOfScalar(u8, "{([", lickDelimiter(p.tokens[next])) == null) break;
            }
            switch (lickDelimiter(current)) {
                '{', '(', '[' => |opening| {
                    if (depth == delimiters.len) return p.fail("lick nesting is too deep");
                    delimiters[depth] = switch (opening) {
                        '{' => '}',
                        '(' => ')',
                        '[' => ']',
                        else => unreachable,
                    };
                    depth += 1;
                },
                '}', ')', ']' => |closing| {
                    if (depth == 0 or delimiters[depth - 1] != closing) return p.fail("unmatched delimiter in lick");
                    depth -= 1;
                },
                else => {},
            }
            end = p.take().end;
        }
        return p.make(start.loc, .{ .string = p.source[start.start..end] });
    }
};

fn lickSeparator(kind: Kind) bool {
    return kind == .comma or kind == .newline or kind == .rbracket;
}

fn lickDelimiter(token: Token) u8 {
    return switch (token.kind) {
        .lparen, .rparen, .lbracket, .rbracket, .raw => token.text[0],
        else => 0,
    };
}

fn isLiteral(k: Kind) bool {
    return switch (k) {
        .integer, .decimal, .string, .yes, .no, .nil => true,
        else => false,
    };
}

fn precedence(k: Kind) u8 {
    return switch (k) {
        .logical_and, .logical_or => 1,
        .assign, .default, .add_assign, .sub_assign, .mul_assign, .div_assign, .rem_assign => 2,
        // catch binds tighter than assignment so `x = f() catch fallback`
        // assigns the recovered value; `or` keeps its historical looser level.
        .catch_op, .pipe => 3,
        .equal, .unequal, .cmp => 4,
        .lt, .le, .gt, .ge => 5,
        .bit_or, .caret => 6,
        .amp => 7,
        .left, .right => 8,
        .plus, .minus => 9,
        .star, .slash, .percent => 10,
        .power => 11,
        else => 0,
    };
}
