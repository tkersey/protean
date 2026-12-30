const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node.Index;
const Allocator = std.mem.Allocator;

fn identifier(a: Allocator, tree: *const Ast, token: Ast.TokenIndex) ![]const u8 {
    const spelling = tree.tokenSlice(token);
    if (std.mem.startsWith(u8, spelling, "@\""))
        return std.zig.string_literal.parseAlloc(a, spelling[1..]);
    return spelling;
}

fn contains(tree: *const Ast, node: Node, at: Ast.TokenIndex) bool {
    return tree.firstToken(node) <= at and at <= tree.lastToken(node);
}

fn breakTarget(a: Allocator, tree: *const Ast, jump: Node) !?Node {
    const at = tree.nodeMainToken(jump);
    const label = tree.nodeData(jump).opt_token_and_opt_node[0].unwrap();
    const name = if (label) |token| try identifier(a, tree, token) else null;
    var nearest: ?Node = null;
    for (1..tree.nodes.len) |i| {
        const node: Node = @fromBackingInt(@as(u32, @intCast(i)));
        const start = tree.nodeMainToken(node);
        if (start >= at) continue;
        if (nearest) |prior| if (start <= tree.nodeMainToken(prior)) continue;
        var buffer: [2]Node = undefined;
        const target = if (tree.fullFor(node)) |loop| target: {
            if (!contains(tree, loop.ast.then_expr, at) and
                !(label != null and inOptional(tree, loop.ast.else_expr, at))) continue;
            break :target loop.label_token;
        } else if (tree.fullWhile(node)) |loop| target: {
            if (!contains(tree, loop.ast.then_expr, at) and
                !inOptional(tree, loop.ast.cont_expr, at) and
                !(label != null and inOptional(tree, loop.ast.else_expr, at))) continue;
            break :target loop.label_token;
        } else if (label == null) {
            continue;
        } else if (tree.fullSwitch(node)) |choice| target: {
            for (choice.ast.cases) |case| {
                if (contains(tree, tree.fullSwitchCase(case).?.ast.target_expr, at))
                    break :target choice.label_token;
            }
            continue;
        } else if (tree.blockStatements(&buffer, node) != null and at <= tree.lastToken(node))
            tree.firstToken(node)
        else
            continue;
        if (name) |expected| {
            const actual = try identifier(a, tree, target orelse continue);
            if (!std.mem.eql(u8, actual, expected)) continue;
        }
        nearest = node;
    }
    return nearest;
}

fn inOptional(tree: *const Ast, node: Ast.Node.OptionalIndex, at: Ast.TokenIndex) bool {
    return contains(tree, node.unwrap() orelse return false, at);
}

fn parsedValue(tree: *const Ast) bool {
    if (tree.errors.len == 0) return true;
    if (tree.errors.len != 1) return false;
    const e = tree.errors[0];
    return e.tag == .expected_token and e.extra.expected_tag == .eof and
        tree.tokenTag(e.token + @intFromBool(e.token_is_prev)) == .keyword_else;
}

fn parseValue(a: Allocator, expression: []const u8) !Ast {
    const source = try a.dupeSentinel(u8, expression, 0);
    std.mem.replaceScalar(u8, source, '\r', '\n');
    return Ast.parse(a, source, .{ .mode = .zon });
}

fn ungroup(tree: *const Ast, expression: Node) Node {
    var node = expression;
    while (tree.nodeTag(node) == .grouped_expression) node = tree.nodeData(node).node_and_token[0];
    return node;
}

fn selector(a: Allocator, tree: *const Ast, node: Node) !?[]const u8 {
    if (tree.nodeTag(node) == .field_access)
        return try identifier(a, tree, tree.nodeData(node).node_and_token[1]);
    var buffer: [2]Node = undefined;
    const args = tree.builtinCallParams(&buffer, node) orelse return null;
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@field")) return null;
    if (args.len != 2) return error.InvalidFieldTarget;
    const name = ungroup(tree, args[1]);
    const literal = tree.tokenSlice(tree.nodeMainToken(name));
    return switch (tree.nodeTag(name)) {
        .string_literal => try std.zig.string_literal.parseAlloc(a, literal),
        .multiline_string_literal => if (tree.firstToken(name) == tree.lastToken(name))
            literal[2..]
        else
            null,
        else => null,
    };
}

fn violatesRule(a: Allocator, target: []const u8, expression: []const u8) !bool {
    if (target.len == 0) return expression.len == 0 or try refusal(a, expression);
    const tree = try parseValue(a, target);
    if (tree.errors.len != 0) return error.InvalidFieldTarget;
    const node = ungroup(&tree, tree.rootDecls()[0]);
    const field = if (tree.nodeTag(node) == .identifier)
        try identifier(a, &tree, tree.nodeMainToken(node))
    else
        try selector(a, &tree, node) orelse return false;
    if (std.mem.eql(u8, field, "blocker")) return refusal(a, expression);
    return std.mem.eql(u8, field, "cut_cancel_refused") or
        (tree.nodeTag(node) != .identifier and std.mem.eql(u8, field, "cut"));
}

const Exit = struct { target: Node, value: Node };

fn refusal(a: Allocator, expression: []const u8) !bool {
    const tree = try parseValue(a, expression);
    if (!parsedValue(&tree)) return error.InvalidBlockerExpression;
    var exits: std.ArrayList(Exit) = .empty;
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .@"break") continue;
        const jump: Node = @fromBackingInt(@as(u32, @intCast(i)));
        const value = tree.nodeData(jump).opt_token_and_opt_node[1].unwrap() orelse continue;
        const target = try breakTarget(a, &tree, jump) orelse continue;
        try exits.append(a, .{ .target = target, .value = value });
    }
    var values: std.ArrayList(Node) = .empty;
    try values.append(a, tree.rootDecls()[0]);
    while (values.pop()) |node| {
        for (exits.items) |exit| {
            if (exit.target == node) try values.append(a, exit.value);
        }
        const token = tree.nodeMainToken(node);
        const data = tree.nodeData(node);
        var buffer: [2]Node = undefined;
        if (try selector(a, &tree, node)) |field| {
            if (std.mem.eql(u8, field, "publication_refused")) return true;
        } else if (tree.fullIf(node)) |branch| {
            try values.append(a, branch.ast.then_expr);
            if (branch.ast.else_expr.unwrap()) |other| try values.append(a, other);
        } else if (tree.fullSwitch(node)) |choice| {
            for (choice.ast.cases) |case|
                try values.append(a, tree.fullSwitchCase(case).?.ast.target_expr);
        } else if (tree.builtinCallParams(&buffer, node)) |args| {
            if (args.len == 2 and std.mem.eql(u8, tree.tokenSlice(token), "@as"))
                try values.append(a, args[1]);
        } else switch (tree.nodeTag(node)) {
            .enum_literal => {
                if (std.mem.eql(u8, try identifier(a, &tree, token), "publication_refused"))
                    return true;
            },
            .grouped_expression, .unwrap_optional => try values.append(a, data.node_and_token[0]),
            .@"try", .@"comptime", .@"nosuspend" => try values.append(a, data.node),
            .@"catch", .@"orelse" => {
                try values.append(a, data.node_and_node[0]);
                try values.append(a, data.node_and_node[1]);
            },
            else => {
                const fallback = if (tree.fullFor(node)) |loop|
                    loop.ast.else_expr
                else if (tree.fullWhile(node)) |loop|
                    loop.ast.else_expr
                else
                    Ast.Node.OptionalIndex.none;
                if (fallback.unwrap()) |other| try values.append(a, other);
            },
        }
    }
    return false;
}

fn scanLine(a: Allocator, text: []const u8) ![]const u8 {
    const source = try a.dupeSentinel(u8, text, 0);
    var tokens = std.zig.Tokenizer.init(source);
    while (tokens.index < source.len) {
        const token = tokens.next();
        const bytes = source[token.loc.start..token.loc.end];
        switch (token.tag) {
            .string_literal, .char_literal, .multiline_string_literal_line => @memset(bytes, '_'),
            .identifier => {
                if (bytes[0] != '@') continue;
                const name = try std.zig.string_literal.parseAlloc(a, bytes[1..]);
                if (std.zig.isValidId(name)) {
                    @memset(bytes, ' ');
                    @memcpy(bytes[1..][0..name.len], name);
                } else {
                    @memset(bytes, '_');
                }
            },
            else => {},
        }
    }
    return source;
}

fn lexDiff(gpa: Allocator, input: *std.Io.Reader, out: *std.Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var row = std.Io.Writer.Allocating.init(gpa);
    defer row.deinit();
    var eof = false;
    while (!eof) {
        row.clearRetainingCapacity();
        _ = try input.streamDelimiterEnding(&row.writer, '\n');
        eof = input.bufferedLen() == 0;
        const line = row.written();
        if (line.len > 0 and std.mem.findScalar(u8, " +-", line[0]) != null and
            std.mem.findAny(u8, line, "\"'\\") != null)
        {
            const text = std.mem.trim(u8, line[1..], " \t\r");
            const code = try scanLine(arena.allocator(), text);
            try out.print("={s}\n", .{code});
            _ = arena.reset(.retain_capacity);
        }
        try out.writeAll(line);
        if (!eof) {
            input.toss(1);
            try out.writeByte('\n');
        }
    }
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &in_buffer);
    var output = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var args = init.minimal.args.iterate();
    _ = args.next();
    if (args.next()) |arg| {
        if (!std.mem.eql(u8, arg, "--lex") or args.next() != null) return error.UnexpectedArgument;
        return lexDiff(init.gpa, &input.interface, &output.interface);
    }
    const bytes = try input.interface.allocRemaining(init.arena.allocator(), .unlimited);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var last: ?usize = null;
    var found: usize = 0;
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const first = fields.next().?;
        if (std.mem.eql(u8, first, "review")) {
            try output.interface.print("{s}\n", .{fields.rest()});
            continue;
        }
        const row = try std.fmt.parseInt(usize, first, 10);
        if (last == row) continue;
        const target = fields.next() orelse return error.MissingTarget;
        const expression = fields.next() orelse return error.MissingExpression;
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        const message = fields.rest();
        const violation = violatesRule(arena.allocator(), target, expression) catch |err| {
            std.log.err("cannot classify {s}", .{message});
            return err;
        };
        if (!violation) continue;
        try output.interface.print("{s}\n", .{message});
        last = row;
        found += 1;
    }
    if (found != 0)
        try output.interface.print("{d} added lines break the added-lines rules.\n", .{found});
    try output.interface.flush();
    if (found != 0) std.process.exit(1);
}
