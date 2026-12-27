const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node.Index;
const Allocator = std.mem.Allocator;

fn matches(tree: *const Ast, token: Ast.TokenIndex, name: []const u8) bool {
    return std.mem.eql(u8, tree.tokenSlice(token), name);
}

fn breakTarget(tree: *const Ast, jump: Node) ?Node {
    const at = tree.nodeMainToken(jump);
    const label = tree.nodeData(jump).opt_token_and_opt_node[0].unwrap();
    var nearest: ?Node = null;
    for (1..tree.nodes.len) |i| {
        const node: Node = @fromBackingInt(@as(u32, @intCast(i)));
        const start = tree.nodeMainToken(node);
        if (start >= at) continue;
        if (nearest) |prior| if (start <= tree.nodeMainToken(prior)) continue;
        var buffer: [2]Node = undefined;
        const body = if (tree.fullFor(node)) |loop|
            loop.ast.then_expr
        else if (tree.fullWhile(node)) |loop|
            loop.ast.then_expr
        else if (label != null and tree.blockStatements(&buffer, node) != null)
            node
        else
            continue;
        if (label) |name| {
            const first = tree.firstToken(node);
            if (!matches(tree, first, tree.tokenSlice(name))) continue;
            if (at > tree.lastToken(node)) continue;
        } else if (at < tree.firstToken(body) or at > tree.lastToken(body)) continue;
        nearest = node;
    }
    return nearest;
}

fn isRefusal(tree: *const Ast, token: Ast.TokenIndex) bool {
    return matches(tree, token, "publication_refused") or
        matches(tree, token, "@\"publication_refused\"");
}

const Exit = struct { target: Node, value: Node };

fn refusal(a: Allocator, expression: []const u8) !bool {
    const source = try a.dupeSentinel(u8, expression, 0);
    std.mem.replaceScalar(u8, source, '\r', '\n');
    const tree = try Ast.parse(a, source, .{ .mode = .zon });
    if (tree.errors.len != 0) return error.InvalidBlockerExpression;
    var exits: std.ArrayList(Exit) = .empty;
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .@"break") continue;
        const jump: Node = @fromBackingInt(@as(u32, @intCast(i)));
        const value = tree.nodeData(jump).opt_token_and_opt_node[1].unwrap() orelse continue;
        const target = breakTarget(&tree, jump) orelse continue;
        try exits.append(a, .{ .target = target, .value = value });
    }
    var values: std.ArrayList(Node) = .empty;
    try values.append(a, tree.rootDecls()[0]);
    while (values.pop()) |node| {
        const token = tree.nodeMainToken(node);
        const data = tree.nodeData(node);
        var buffer: [2]Node = undefined;
        if (tree.fullIf(node)) |branch| {
            try values.append(a, branch.ast.then_expr);
            if (branch.ast.else_expr.unwrap()) |other| try values.append(a, other);
        } else if (tree.fullSwitch(node)) |choice| {
            for (choice.ast.cases) |case|
                try values.append(a, tree.fullSwitchCase(case).?.ast.target_expr);
        } else if (tree.builtinCallParams(&buffer, node)) |args| {
            if (args.len == 2 and matches(&tree, token, "@as")) try values.append(a, args[1]);
        } else switch (tree.nodeTag(node)) {
            .enum_literal => if (isRefusal(&tree, token)) return true,
            .field_access => if (isRefusal(&tree, data.node_and_token[1]))
                return true,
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
                for (exits.items) |exit| {
                    if (exit.target == node) try values.append(a, exit.value);
                }
            },
        }
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &in_buffer);
    var output = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    const bytes = try input.interface.allocRemaining(init.arena.allocator(), .unlimited);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var last: ?usize = null;
    var found: usize = 0;
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const row = try std.fmt.parseInt(usize, fields.next().?, 10);
        if (last == row) continue;
        const expression = fields.next() orelse return error.MissingExpression;
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        const message = fields.rest();
        if (expression.len != 0) {
            const writes = refusal(arena.allocator(), expression) catch |err| {
                std.log.err("cannot classify {s}", .{message});
                return err;
            };
            if (!writes) continue;
        }
        try output.interface.print("{s}\n", .{message});
        last = row;
        found += 1;
    }
    if (found != 0) {
        try output.interface.print("{d} added lines break the added-lines rules.\n", .{found});
        try output.interface.flush();
        std.process.exit(1);
    }
}
