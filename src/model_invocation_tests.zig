const std = @import("std");
const horos = @import("horos");
const contracts = @import("protean_contracts");
const invocation = @import("model_invocation.zig");

const limits: invocation.Limits = .{
    .model_id_bytes = 32,
    .temperature_bytes = 64,
    .maximum_messages = 4,
    .message_bytes = 256,
    .maximum_output_items = 8,
    .call_id_bytes = 64,
    .arguments_json_bytes = 1024,
    .result_text_bytes = 256,
    .provider_response_bytes = 4096,
};
const FixtureAnswer = union(enum(u32)) {
    choose: struct {
        text: contracts.Text(16),
        signed: i64,
        unsigned: u64,
        enabled: bool,
        mode: enum(u32) { low = 9, high = 3 },
    } = 7,
    decline: enum(u32) { no = 3, later = 9 } = 31,
};
const Fixture = invocation.Profile(FixtureAnswer, .{
    .{ .name = "choose", .description = "Propose a typed answer." },
    .{ .name = "decline", .description = "Decline the question." },
}, limits);

test "typed model declaration and protected responder share one operation" {
    var builder = horos.source.Builder.init(std.testing.allocator);
    defer builder.deinit();
    var registry = @import("admission.zig").Registry.init(std.testing.allocator);
    defer registry.deinit();
    const context = try @import("authoring.zig").Context.init(&builder, &registry);
    const operation = try Fixture.declare(context);
    const effect = try horos.authoring.interop.operationId(context.author, operation);
    const response = try @import("responders.zig").defineModelObserved(
        Fixture,
        context,
        try context.literal(void, {}),
        false,
    );
    const function = try horos.authoring.interop.functionId(context.author, response);
    try std.testing.expectEqualSlices(
        horos.source.Id,
        &.{effect},
        builder.functions.items[function].effects,
    );
    try std.testing.expectEqual(
        effect,
        try horos.authoring.interop.operationId(context.author, try Fixture.declare(context)),
    );
    try std.testing.expectEqual(effect, try Fixture.source.declare(&builder));
    const entry = try context.author.function(
        "unprotected model call",
        .{ .request = try context.schema(Fixture.AdaptiveRequest) },
        try context.schema(Fixture.AdaptiveResult),
        .{operation},
    );
    const body = try context.author.body(entry);
    try context.author.define(
        entry,
        try body.ret(try body.perform(operation, try body.parameter("request"))),
    );
    const module = try context.author.module(entry, try context.schema(void));
    try std.testing.expectError(error.ProtectedEffectBypass, @import("admission.zig").verify(
        std.testing.allocator,
        module,
        &registry,
    ));
}

test "model declarations preserve logical tags and derive strict schemas/codecs" {
    const declarations = Fixture.allDeclarations().items;
    try std.testing.expectEqual(2, declarations.len);
    try std.testing.expectEqual(7, declarations[0].action_tag);
    try std.testing.expectEqual(1, declarations[1].action_ordinal);
    try std.testing.expectEqual(31, declarations[1].action_tag);
    const fields = declarations[0].argument_codec.items;
    try std.testing.expectEqual(5, fields.len);
    try std.testing.expectEqual(16, fields[0].maximum_bytes);
    try std.testing.expect(
        std.mem.indexOf(u8, declarations[0].input_schema_json.bytes, "\"maxLength\":16") != null,
    );
    try std.testing.expectEqualSlices(u32, &.{ 9, 3 }, fields[4].enum_tags.items);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            declarations[0].input_schema_json.bytes,
            "18446744073709551615",
        ) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            declarations[0].input_schema_json.bytes,
            "\"additionalProperties\":false",
        ) != null,
    );
}

test "normalized Answer uses sum ordinal while enum payload keeps explicit tags" {
    const result: Fixture.Result = .{ .output = .{
        .items = .{ .items = &.{.{ .function_call = .{
            .call_id = .{ .bytes = "call" },
            .name = .{ .bytes = "decline" },
            .arguments_json = .{ .bytes = "{\"value\":\"later\"}" },
            .tool_ordinal_claim = 1,
            .decoded_action = .{ .decoded = .{ .decline = .later } },
        } }} },
        .normalized_output_digest = @as([32]u8, @splat(0)),
    } };
    const bytes = try contracts.encodeOwned(Fixture.Result, std.testing.allocator, result);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 0 }, bytes[0..3]);
    var restored = try contracts.decodeOwned(Fixture.Result, std.testing.allocator, bytes);
    defer restored.deinit();
    const call = restored.value.output.items.items[0].function_call;
    try std.testing.expectEqual(.later, call.decoded_action.decoded.decline);
    try std.testing.expectEqual(1, call.tool_ordinal_claim);
}

test "question answer equality follows the active tag and borrowed text" {
    const Question = invocation.Question(contracts.Text(8), "answer", "Answer briefly.", limits);
    const Answers = [2]?Question.DecodedAnswer;
    const copy = try std.testing.allocator.dupe(u8, "yes");
    defer std.testing.allocator.free(copy);
    const original: Question.AnswerType = .{ .answer = .{ .value = .{ .bytes = "yes" } } };
    const left: Answers = .{ null, .{ .decoded = original } };
    for (0..copy.len + 1) |length| {
        const text: contracts.Text(8) = .{ .bytes = copy[0..length] };
        const other: Question.AnswerType = .{ .answer = .{ .value = text } };
        const right: Answers = .{ null, .{ .decoded = other } };
        try std.testing.expectEqual(length == copy.len, contracts.eql(left, right));
        try std.testing.expectEqual(length == copy.len, contracts.eql(right, left));
        for (copy[0..length]) |*byte| {
            byte.* ^= 1;
            try std.testing.expect(!contracts.eql(right, left));
            byte.* ^= 1;
        }
    }
    try std.testing.expect(!contracts.eql(left, .{ null, null }));
    try std.testing.expect(!contracts.eql(left, .{ null, .{ .invalid = .malformed } }));
}

test "contract equality compares wide answer variants" {
    const Answer = comptime blk: {
        const types: [1024]type = @splat(u8);
        const Row = @Tuple(&types);
        const names = @typeInfo(Row).@"struct".field_names;
        @setEvalBranchQuota(2 * types.len);
        break :blk @Union(.auto, std.meta.FieldEnum(Row), names, &types, &@splat(.{}));
    };
    const last: Answer = .{ .@"1023" = 7 };
    try std.testing.expect(contracts.eql(last, last));
    try std.testing.expect(!contracts.eql(last, .{ .@"1023" = 8 }));
    try std.testing.expect(!contracts.eql(last, .{ .@"0" = 7 }));
}

test "contract equality distinguishes errors at each result layer" {
    const Payload = struct {
        pub const Element = u8;
        bytes: []const Element,
    };
    const Inner = error{ Closed, Malformed }!Payload;
    const Outer = error{Closed}!Inner;
    const copy = try std.testing.allocator.dupe(u8, "ok");
    defer std.testing.allocator.free(copy);
    const values = [_]Outer{
        error.Closed,
        @as(Inner, error.Closed),
        @as(Inner, error.Malformed),
        @as(Inner, Payload{ .bytes = "ok" }),
        @as(Inner, Payload{ .bytes = copy }),
    };
    for (values, 0..) |a, i| for (values, 0..) |b, j| {
        try std.testing.expectEqual(i == j or (i >= 3 and j >= 3), contracts.eql(a, b));
    };
    const closed: error{Closed}!noreturn = error.Closed;
    try std.testing.expect(contracts.eql(closed, closed));
}

test "model effect is ordinary and a typed question requires no executable tool" {
    const Question = invocation.Question(i64, "answer", "Answer the integer question.", limits);
    var builder = horos.source.Builder.init(std.testing.allocator);
    defer builder.deinit();
    var registry = @import("admission.zig").Registry.init(std.testing.allocator);
    defer registry.deinit();
    const context = try @import("authoring.zig").Context.init(&builder, &registry);
    const operation = try Question.declare(context);
    const first = try horos.authoring.interop.operationId(context.author, operation);
    try std.testing.expectEqual(
        first,
        try horos.authoring.interop.operationId(context.author, try Question.declare(context)),
    );
    try std.testing.expectEqualStrings(
        invocation.semantic_identity,
        builder.effects.items[@intCast(first)].identity,
    );
    const request = try contracts.schema(Question.AdaptiveRequest, &builder);
    const result = try contracts.schema(Question.AdaptiveResult, &builder);
    try std.testing.expectEqual(request, builder.effects.items[@intCast(first)].payload);
    try std.testing.expectEqual(result, builder.effects.items[@intCast(first)].result);
    try std.testing.expect(builder.effects.items[@intCast(first)].external);
    const facts = try horos.data.admission.schemas(std.testing.allocator, builder.schemas.items);
    defer std.testing.allocator.free(facts.minimum);
    defer std.testing.allocator.free(facts.exportable);
    try std.testing.expectEqualStrings("answer", Question.allDeclarations().items[0].name.bytes);
}

test "v12 is the sole model effect and retains current context bindings" {
    const reference: invocation.AdaptiveContextReference = .{
        .object = .{ .digest = @splat(1), .bytes = 1024 * 1024 },
        .schema = .{ .bytes = invocation.adaptive_context_semantic_identity },
        .policy = @splat(2),
        .selection = @splat(4),
        .task = @splat(3),
        .tenant = .{ .bytes = "tenant" },
        .audience = .{ .bytes = "principal" },
        .epoch = 2,
        .watermark = 37,
        .eviction_generation = 1,
    };
    const result: Fixture.AdaptiveResult = .{
        .result = .{ .refusal = .{ .bytes = "no" } },
        .replay = reference,
        .replay_status = .complete,
        .usage = null,
    };
    const encoded = try contracts.encodeOwned(
        Fixture.AdaptiveResult,
        std.testing.allocator,
        result,
    );
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(encoded.len < 256);
    var decoded = try contracts.decodeOwned(Fixture.AdaptiveResult, std.testing.allocator, encoded);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(reference, decoded.value.replay.?);
    var builder = horos.source.Builder.init(std.testing.allocator);
    defer builder.deinit();
    var registry = @import("admission.zig").Registry.init(std.testing.allocator);
    defer registry.deinit();
    const context = try @import("authoring.zig").Context.init(&builder, &registry);
    const operation = try Fixture.declare(context);
    const effect = try horos.authoring.interop.operationId(context.author, operation);
    try std.testing.expectEqualStrings(
        "agent.model.invoke.v13",
        builder.effects.items[@intCast(effect)].identity,
    );
    try std.testing.expectEqual(
        effect,
        try horos.authoring.interop.operationId(context.author, try Fixture.declare(context)),
    );
    try std.testing.expectEqual(@as(usize, 1), builder.effects.items.len);
    try std.testing.expectEqual(
        try contracts.schema(Fixture.AdaptiveRequest, &builder),
        builder.effects.items[@intCast(effect)].payload,
    );
    try std.testing.expectEqual(
        try contracts.schema(Fixture.AdaptiveResult, &builder),
        builder.effects.items[@intCast(effect)].result,
    );
}

test "nested tool codecs describe bounded vectors without changing flat field codecs" {
    const Nested = invocation.Profile(union(enum) {
        propose: struct {
            rows: contracts.Vector(
                struct { label: contracts.Text(8), mode: enum(u32) { first = 7, second = 19 } },
                2,
            ),
        },
    }, .{.{ .name = "propose", .description = "Propose rows." }}, limits);
    const tool = Nested.allDeclarations().items[0];
    try std.testing.expectEqual(@as(usize, 4), tool.argument_codec.items.len);
    try std.testing.expectEqual(.sequence, tool.argument_codec.items[0].field.kind);
    try std.testing.expectEqual(@as(?u64, 2), tool.argument_codec.items[0].maximum_items);
    try std.testing.expectEqual(@as(u32, 1), tool.argument_codec.items[0].children);
    try std.testing.expectEqual(.product, tool.argument_codec.items[1].field.kind);
    try std.testing.expectEqual(@as(u32, 2), tool.argument_codec.items[1].children);
    try std.testing.expectEqualSlices(
        u32,
        &.{ 7, 19 },
        tool.argument_codec.items[3].field.enum_tags.items,
    );
    try std.testing.expectEqual(@as(u32, 1), Nested.normalizationLimits().maximum_argument_fields);
    try std.testing.expect(
        std.mem.indexOf(u8, tool.input_schema_json.bytes, "\"maxItems\":2") != null,
    );
    // Existing flat consumers still receive their six-field metadata records.
    try std.testing.expectEqual(
        @as(usize, 6),
        @typeInfo(Fixture.ArgumentCodec.Child).@"struct".field_names.len,
    );
}

test "bounded tool arguments support nested union payloads" {
    const Nested = invocation.Profile(union(enum) {
        choose: struct { option: union(enum) { left: bool, right: u8 } },
    }, .{
        .{ .name = "choose", .description = "Choose a value." },
    }, .{
        .arguments_json_bytes = 256,
    });
    const tool = Nested.allDeclarations().items[0];
    try std.testing.expectEqual(
        @as(?u32, 256),
        Nested.normalizationLimits().maximum_arguments_bytes,
    );
    try std.testing.expect(std.mem.indexOf(u8, tool.input_schema_json.bytes, "\"anyOf\"") != null);
}

test "optional model inputs retain nullable schemas and nested codec structure" {
    const Optional = invocation.Profile(union(enum) {
        observe: struct { selection: ?struct { node: u64 } },
    }, .{.{ .name = "observe", .description = "Select disclosed input." }}, limits);
    const tool = Optional.allDeclarations().items[0];
    try std.testing.expectEqual(@as(usize, 3), tool.argument_codec.items.len);
    try std.testing.expectEqual(.optional, tool.argument_codec.items[0].field.kind);
    try std.testing.expectEqual(@as(u32, 1), tool.argument_codec.items[0].children);
    try std.testing.expectEqual(.product, tool.argument_codec.items[1].field.kind);
    try std.testing.expectEqual(.unsigned_integer, tool.argument_codec.items[2].field.kind);
    try std.testing.expect(
        std.mem.indexOf(u8, tool.input_schema_json.bytes, "\"type\":\"null\"") != null,
    );
}

test "guest snapshot disclosure remains an explicit model boolean" {
    const Selected = invocation.Profile(union(enum) {
        disclose: contracts.workspace.Disclosure,
    }, .{.{ .name = "disclose", .description = "Select guest data." }}, .{});
    const tool = Selected.allDeclarations().items[0];
    try std.testing.expect(std.mem.indexOf(
        u8,
        tool.input_schema_json.bytes,
        "\"snapshot\":{\"type\":\"boolean\"}",
    ) != null);
    const last = tool.argument_codec.items[tool.argument_codec.items.len - 1];
    try std.testing.expectEqualStrings("snapshot", last.field.name.bytes);
    try std.testing.expectEqual(.boolean, last.field.kind);
    const defaults: contracts.workspace.Disclosure = .{};
    try std.testing.expect(!defaults.snapshot);
}
