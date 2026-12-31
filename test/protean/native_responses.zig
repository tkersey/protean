const horos_authoring = @import("horos").authoring;
const std = @import("std");
const protean = @import("protean");
const native = @import("protean_native");
const contracts = protean.contracts;
const P = protean.model_invocation.Profile(union(enum) { choose: struct {
    value: u64,
} }, .{.{ .name = "choose", .description = "Choose an exact integer." }}, .{
    .model_id_bytes = 128,
    .temperature_bytes = 32,
    .maximum_messages = 4,
    .message_bytes = 256,
    .maximum_output_items = 8,
    .call_id_bytes = 64,
    .arguments_json_bytes = 256,
    .result_text_bytes = 256,
    .provider_response_bytes = 4096,
});
const Adapter = native.adaptive_responses.Adapter(P);
const Q = protean.model_invocation.Profile(
    union(enum) { other: struct { flag: bool } },
    .{.{ .name = "other", .description = "Choose a flag." }},
    P.representation,
);
const PairInput = struct { first: P.AdaptiveRequest, second: Q.AdaptiveRequest };
const PairApplication = struct {
    pub fn emit(c: protean.Context) !@import("horos").source.Module {
        const b = c.builder;
        const unit = try horos_authoring.interop.schemaId(c.author, try c.schema(void));
        const first = try horos_authoring.interop.functionId(
            c.author,
            try protean.responders.defineModelObserved(P, c, try c.literal(void, {}), false),
        );
        const second = try horos_authoring.interop.functionId(
            c.author,
            try protean.responders.defineModelObserved(Q, c, try c.literal(void, {}), false),
        );
        const entry = try b.declare(&.{
            try horos_authoring.interop.schemaId(c.author, try c.schema(PairInput)),
        }, unit, &.{
            b.functions.items[first].effects[0],
            b.functions.items[second].effects[0],
        }, &.{});
        const input = try b.reference(b.parameter(entry, 0));
        const first_result = try b.variable(
            try horos_authoring.interop.schemaId(
                c.author,
                try c.schema(protean.responders.ModelObservation(P, false)),
            ),
        );
        const second_result = try b.variable(
            try horos_authoring.interop.schemaId(
                c.author,
                try c.schema(protean.responders.ModelObservation(Q, false)),
            ),
        );
        const offered = try horos_authoring.interop.valueId(
            c.author,
            try c.literal([1]bool, .{true}),
        );
        const call_first = try b.term(.{ .call = .{ .function = first, .arguments = &.{
            try b.primitive(
                try horos_authoring.interop.schemaId(c.author, try c.schema(P.AdaptiveRequest)),
                .field,
                &.{input},
                0,
            ),
            offered,
        } } });
        const call_second = try b.term(.{ .call = .{ .function = second, .arguments = &.{
            try b.primitive(
                try horos_authoring.interop.schemaId(c.author, try c.schema(Q.AdaptiveRequest)),
                .field,
                &.{input},
                1,
            ),
            offered,
        } } });
        try b.define(
            entry,
            try b.bind(
                first_result,
                call_first,
                try b.bind(second_result, call_second, try b.pure(try b.constant(void, {}))),
            ),
        );
        return b.module(entry, unit);
    }
};

test "native emitter binds authored model specializations to exact schemas and roles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const System = protean.system(.{
        .InitialArgs = PairInput,
        .Result = void,
        .Failure = void,
        .application = PairApplication,
    });
    var compiled = try protean.compile(a, System);
    defer compiled.deinit();
    const emit = @import("native_asset_writer");
    const identity = protean.model_invocation.semantic_identity;
    const first = .{
        .identity = identity,
        .resource_role = "first-provider",
        .Payload = P.AdaptiveRequest,
        .Reply = P.AdaptiveResult,
    };
    const second = .{
        .identity = identity,
        .resource_role = "second-provider",
        .Payload = Q.AdaptiveRequest,
        .Reply = Q.AdaptiveResult,
    };
    var first_handler = Adapter.declaration();
    first_handler.resource_role = first.resource_role;
    var second_handler = native.adaptive_responses.Adapter(Q).declaration();
    second_handler.resource_role = second.resource_role;
    var handlers = try native.Registry.init(a, &.{ first_handler, second_handler });
    defer handlers.deinit();
    inline for (.{ .{ first, second }, .{ second, first } }) |declarations| {
        const metadata = try emit.capabilityMetadata(declarations, a, compiled.program);
        try expectMetadata(handlers, metadata);
    }
    const shared_role = .{ .identity = identity, .resource_role = "shared-provider" };
    const shared = try emit.capabilityMetadata(.{ shared_role, shared_role }, a, compiled.program);
    try std.testing.expectEqual(2, shared.len);
    for (shared) |item| try std.testing.expectEqualStrings("shared-provider", item.resource_role);
    try std.testing.expectError(
        error.AmbiguousNativeCapability,
        emit.capabilityMetadata(
            .{ shared_role, .{ .identity = identity, .resource_role = "other-provider" } },
            a,
            compiled.program,
        ),
    );
    try std.testing.expectError(
        error.UndeclaredNativeCapability,
        emit.capabilityMetadata(.{ first, first }, a, compiled.program),
    );
}

test "Responses cancellation before transport is definitely not sent" {
    var cancelled = std.atomic.Value(bool).init(true);
    const authority: native.registry.Authority = .{
        .grants = &.{},
        .principal = "fixture",
        .tenant = "fixture",
        .inference = true,
    };
    const checks = try native.kosmos.Checks.create(
        native.evaluator.check_capacities,
    );
    defer checks.release();
    const ctx: native.registry.Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .authority = &authority,
        .task_id = "fixture",
        .profile = "{}",
        .environment = null,
        .checks = checks,
        .cancellation = &cancelled,
    };
    const result = try Adapter.acquire(ctx, "{}");
    try std.testing.expect(result == .definitely_not_sent);
    try std.testing.expectEqual(error.Canceled, result.definitely_not_sent);
}

fn digest(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}
const Objects = struct {
    items: std.ArrayList([]const u8) = .empty,
    denied: ?[32]u8 = null,
    bytes: ?[]const u8 = null,
    raw: ?[]const u8 = null,
    fn read(
        owner: *anyopaque,
        a: std.mem.Allocator,
        ref: native.registry.ObjectReference,
        limit: usize,
    ) ![]u8 {
        const self: *Objects = @ptrCast(@alignCast(owner));
        if (self.denied) |denied| if (std.mem.eql(
            u8,
            &denied,
            &ref.digest,
        )) return error.MissingArtifact;
        for (self.items.items) |bytes| {
            if (bytes.len <= limit and bytes.len == ref.bytes and std.mem.eql(
                u8,
                &digest(bytes),
                &ref.digest,
            )) return a.dupe(u8, bytes);
        }
        for ([_]?[]const u8{ self.bytes, self.raw }) |candidate| if (candidate) |bytes| {
            if (bytes.len <= limit and bytes.len == ref.bytes and std.mem.eql(
                u8,
                &digest(bytes),
                &ref.digest,
            )) return a.dupe(u8, bytes);
        };
        return error.MissingArtifact;
    }
};
fn invocation() P.Request {
    return .{
        .protocol = .{ .bytes = protean.model_invocation.protocol_identity },
        .model = .{ .bytes = "fixture-model" },
        .parameters = .{ .max_output_tokens = 4096, .temperature = null, .reasoning = .{
            .effort = .medium,
            .summary = null,
        } },
        .messages = .{ .items = &.{.{ .role = .user, .content = .{ .bytes = "inspect 雪" } }} },
        .tools = P.allDeclarations(),
        .selection = .{ .minimum_calls = 0, .maximum_calls = 1, .parallel_calls = false },
        .response_policy = .{
            .store = false,
            .stream = false,
            .background = false,
            .truncation = .disabled,
        },
        .normalization_limits = P.normalizationLimits(),
        .maximum_provider_response_bytes = 4096,
    };
}

test "adaptive admission binds selected profiles and skill permissions to the frozen policy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Admission = native.adaptive_responses.Admission(P);
    const body = "Inspect the invariant with actual source evidence.";
    const resource: protean.model_invocation.ArtifactReference = .{
        .digest = digest(body),
        .bytes = body.len,
    };
    const catalog_bytes = try contracts.encodeOwned(
        P.AdaptiveCatalog,
        a,
        .{ .skills = .{ .items = &.{.{
            .id = .{ .bytes = "invariant-review" },
            .version = .{ .bytes = "1" },
            .description = .{ .bytes = "Review invariants." },
            .instructions = resource,
            .tools = .{true},
        }} } },
    );
    var objects: Objects = .{ .bytes = catalog_bytes, .raw = body };
    const inference = admissionInference();
    const policy_bytes = try admissionPolicy(a, catalog_bytes, inference);
    const ctx: native.registry.ProjectionContext = .{
        .allocator = a,
        .task = @splat(7),
        .tenant = "fixture",
        .profile = policy_bytes,
        .objects = .validating(&objects, Objects.read),
    };
    const admitted = try Admission.policy(a, policy_bytes);
    var skills = try Admission.catalog(ctx, admitted);
    defer skills.deinit();
    try Admission.validateCatalog(admitted, skills.value);
    var denied = admitted;
    denied.permitted_tools = .{false};
    try std.testing.expectError(
        error.InvalidSkill,
        Admission.validateCatalog(denied, skills.value),
    );
    try std.testing.expectError(error.InvalidSkill, Admission.catalog(ctx, denied));
    var materialization = [_]protean.model_invocation.SkillMaterialization{.{
        .resource = resource,
        .skill_id = .{ .bytes = "invariant-review" },
        .version = .{ .bytes = "1" },
        .residency = .resident,
        .active = true,
        .introduced_at = 1,
    }};
    var adaptive = try admissionRequest(
        a,
        policy_bytes,
        inference,
        admitted.catalog,
        &materialization,
    );
    try checkAdmissionChanges(
        ctx,
        admitted,
        &adaptive,
        skills.value,
        &materialization,
        &objects,
        inference,
        policy_bytes,
    );
}

fn fixture(
    a: std.mem.Allocator,
    objects: *Objects,
    request_bytes: u32,
) !struct {
    profile: []const u8,
    request: P.AdaptiveRequest,
} {
    const catalog = try contracts.encodeOwned(
        P.AdaptiveCatalog,
        a,
        .{ .skills = .{ .items = &.{} } },
    );
    try objects.items.append(a, catalog);
    const inference = fixtureInference(request_bytes);
    const policy: P.AdaptivePolicy = .{
        .schema = .{ .bytes = P.adaptive_policy_identity },
        .endpoint = .{ .bytes = "https://example.test/v1/responses" },
        .audience = .{ .bytes = "fixture" },
        .profiles = .{ .items = &.{inference} },
        .catalog = .{ .digest = digest(catalog), .bytes = catalog.len },
        .core_tools = .{true},
        .permitted_tools = .{true},
    };
    var frozen = native.json.object();
    try native.json.put(
        a,
        &frozen,
        "adaptive",
        try native.values.toJson(P.AdaptivePolicy, a, policy),
    );
    const profile_bytes = try native.json.canonical(a, frozen);
    return .{ .profile = profile_bytes, .request = .{
        .invocation = invocation(),
        .policy = digest(profile_bytes),
        .selection = .{
            .profile_id = inference.id,
            .profile_digest = try native.adaptive_responses.Admission(P).profileDigest(
                a,
                inference,
            ),
            .effective_effort = .medium,
            .control_revision = 0,
        },
        .plan = .{
            .epoch = 0,
            .reason = .initial,
            .watermark = 0,
            .eviction_generation = 0,
            .prior = null,
            .catalog = policy.catalog,
            .skills = .{ .items = &.{} },
        },
        .materialized = .{true},
        .offered = .{true},
        .results = .{ .items = &.{} },
    } };
}

test "native Responses v1 independently specified capture corpus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var objects: Objects = .{};
    const initial = try fixture(a, &objects, 16384);
    const ctx: native.registry.ProjectionContext = .{
        .allocator = a,
        .task = @splat(7),
        .tenant = "fixture",
        .profile = initial.profile,
        .objects = .validating(&objects, Objects.read),
    };
    var handlers = try native.Registry.init(a, &.{Adapter.declaration()});
    defer handlers.deinit();
    const req = try contracts.encodeOwned(P.AdaptiveRequest, a, initial.request);
    const rendered = try Adapter.prepare(ctx, req);
    const corpus = try native.json.parse(a, @embedFile("native-responses-v1.json"), .{});
    var compared: usize = 0;
    const cases = corpus.value.object.get("cases").?.array.items;
    for (cases) |case| {
        if (try captureCase(ctx, &objects, initial.request, req, rendered, case)) compared += 1;
    }
    try std.testing.expectEqual(cases.len - 3, compared);
    var bad = initial.request;
    var tools = [_]P.ToolDeclaration{P.allDeclarations().items[0]};
    tools[0].strict = false;
    bad.invocation.tools = .{ .items = &tools };
    try std.testing.expectError(
        error.InvalidDeclaration,
        Adapter.prepare(ctx, try contracts.encodeOwned(P.AdaptiveRequest, a, bad)),
    );
    const too_small = try fixture(a, &objects, 1);
    var bounded = ctx;
    bounded.profile = too_small.profile;
    bad = too_small.request;
    try std.testing.expectError(
        error.Capacity,
        Adapter.prepare(bounded, try contracts.encodeOwned(P.AdaptiveRequest, a, bad)),
    );
    const throttled = try contracts.encodeOwned(
        native.responses.Raw,
        a,
        .{ .status = 429, .identity_encoding = true, .request_id = .{
            .bytes = "http_429",
        }, .body = .{ .bytes = "{}" } },
    );
    const failure = (try Adapter.interpret(ctx, req, rendered, throttled)).accepted;
    var http = try contracts.decodeOwned(P.AdaptiveResult, a, failure.reply);
    defer http.deinit();
    try std.testing.expectEqual(.http_status, http.value.result.provider_failure.kind);
    try std.testing.expectEqual(429, http.value.result.provider_failure.http_status);
}

fn captureCase(
    ctx: native.registry.ProjectionContext,
    objects: *Objects,
    initial: P.AdaptiveRequest,
    req: []const u8,
    rendered: []const u8,
    case: native.json.Value,
) !bool {
    const a = ctx.allocator;
    const name = case.object.get("name").?.string;
    const raw = try contracts.encodeOwned(
        native.responses.Raw,
        a,
        .{ .status = 200, .identity_encoding = true, .request_id = null, .body = .{
            .bytes = case.object.get("body").?.string,
        } },
    );
    const projection = (try Adapter.interpret(ctx, req, rendered, raw)).accepted;
    var result = try contracts.decodeOwned(P.AdaptiveResult, a, projection.reply);
    defer result.deinit();
    try std.testing.expectEqualStrings(
        case.object.get("result").?.string,
        @tagName(result.value.result),
    );
    try std.testing.expectEqualStrings(
        case.object.get("replay").?.string,
        @tagName(result.value.replay_status),
    );
    if (case.object.get("reason")) |reason| try std.testing.expectEqualStrings(
        reason.string,
        @tagName(result.value.result.unsupported_response),
    );
    try checkUsage(a, case, result.value, projection);
    try checkNamedResult(a, name, result.value, projection);
    if (std.mem.eql(u8, name, "exact integer call")) {
        try checkExactCall(ctx, objects, initial, rendered, raw, result.value, projection);
    }
    return checkWire(a, case, result.value);
}

fn checkUsage(
    a: std.mem.Allocator,
    case: native.json.Value,
    result: P.AdaptiveResult,
    projection: native.registry.Projection,
) !void {
    if (case.object.get("usage")) |expected| {
        const available = result.usage orelse return error.MissingUsage;
        try std.testing.expectEqual(
            try native.json.numberInteger(u64, expected.object.get("input_tokens").?.number_string),
            available.input_tokens.?,
        );
        try std.testing.expectEqual(
            try native.json.numberInteger(
                u64,
                expected.object.get("output_tokens").?.number_string,
            ),
            available.output_tokens.?,
        );
        try std.testing.expectEqual(
            try native.json.numberInteger(
                u64,
                expected.object.get("cached_input_tokens").?.number_string,
            ),
            available.cached_input_tokens.?,
        );
        try std.testing.expectEqual(available.output_tokens, projection.output_tokens);
        try std.testing.expect(result.replay == null and projection.objects.len == 0);
    }
    if (case.object.get("usage_partial")) |expected| {
        // v12 retains independently valid counters when another is malformed.
        // Its existing adaptive corpus independently specifies partial usage.
        const observed = try native.values.toJson(@TypeOf(result.usage), a, result.usage);
        try std.testing.expectEqualStrings(
            try native.json.canonical(a, expected),
            try native.json.canonical(a, observed),
        );
        try std.testing.expect(projection.output_tokens == null);
    }
    if (case.object.get("usage_absent") != null) {
        try std.testing.expect(result.usage == null);
        try std.testing.expect(projection.output_tokens == null);
    }
}

fn checkWire(a: std.mem.Allocator, case: native.json.Value, result: P.AdaptiveResult) !bool {
    if (case.object.get("result_wire")) |expected| {
        const encoded = try contracts.encodeOwned(P.Result, a, result.result);
        const hex = expected.string;
        const expected_bytes = try a.alloc(u8, hex.len / 2);
        _ = try std.fmt.hexToBytes(expected_bytes, hex);
        try std.testing.expectEqualSlices(u8, expected_bytes, encoded);
        return true;
    }
    return false;
}

fn checkNamedResult(
    a: std.mem.Allocator,
    name: []const u8,
    result: P.AdaptiveResult,
    projection: native.registry.Projection,
) !void {
    if (std.mem.eql(u8, name, "reasoning and phase")) {
        try std.testing.expect(result.usage == null);
        var chunk = try contracts.decodeOwned(P.HistoryChunk, a, projection.objects[0]);
        defer chunk.deinit();
        const reasoning = try native.json.parse(a, chunk.value.events.items[1].item.bytes, .{});
        const message = try native.json.parse(a, chunk.value.events.items[2].item.bytes, .{});
        try std.testing.expectEqualStrings(
            "opaque+/=",
            reasoning.value.object.get("encrypted_content").?.string,
        );
        try std.testing.expectEqualStrings(
            "commentary",
            message.value.object.get("phase").?.string,
        );
    }
    // Two supplied fields exceed this profile's one-field bound before
    // duplicate-field decoding. The fixed wire fixture independently asserts it too.
    if (std.mem.eql(u8, name, "duplicate arguments")) try std.testing.expectEqual(
        .capacity,
        result.result.output.items.items[0].function_call.decoded_action.invalid,
    );
    if (std.mem.eql(u8, name, "integral usage spellings")) {
        try std.testing.expectEqual(@as(u64, 12), result.usage.?.input_tokens.?);
        try std.testing.expectEqual(@as(u64, 7), result.usage.?.output_tokens.?);
        try std.testing.expectEqual(@as(?u64, 0), result.usage.?.cached_input_tokens);
        try std.testing.expectEqual(@as(?u64, 7), projection.output_tokens);
    }
}

fn checkExactCall(
    ctx: native.registry.ProjectionContext,
    objects: *Objects,
    initial: P.AdaptiveRequest,
    rendered: []const u8,
    raw: []const u8,
    result: P.AdaptiveResult,
    projection: native.registry.Projection,
) !void {
    const a = ctx.allocator;
    try std.testing.expectEqual(
        @as(u64, 9007199254740993),
        result.result.output.items.items[0].function_call.decoded_action.decoded.choose.value,
    );
    try std.testing.expectEqual(@as(?u64, 0), result.usage.?.cached_input_tokens);
    try objects.items.appendSlice(a, projection.objects);
    try objects.items.appendSlice(a, &.{ raw, rendered });
    var next = initial;
    next.plan.prior = result.replay;
    next.plan.watermark = result.replay.?.watermark;
    next.invocation.messages = .{ .items = &.{.{ .role = .user, .content = .{
        .bytes = "follow up",
    } }} };
    const missing = try contracts.encodeOwned(P.AdaptiveRequest, a, next);
    try std.testing.expectError(error.MissingCallResult, Adapter.prepare(ctx, missing));
    next.results = .{
        .items = &.{
            .{ .call_id = .{ .bytes = "call_1" }, .output = .{ .bytes = "acquired evidence" } },
        },
    };
    const paired = try Adapter.prepare(ctx, try contracts.encodeOwned(P.AdaptiveRequest, a, next));
    var prepared = try contracts.decodeOwned(Adapter.Prepared, a, paired);
    defer prepared.deinit();
    const parsed = try native.json.parse(a, prepared.value.body.bytes, .{});
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(4, input.len);
    try std.testing.expectEqualStrings(
        "function_call_output",
        input[2].object.get("type").?.string,
    );
    try std.testing.expectEqualStrings(
        "follow up",
        input[3].object.get("content").?.array.items[0].object.get("text").?.string,
    );
    try checkContinuationIdentity(ctx, objects, &next, raw, projection);
}

fn checkContinuationIdentity(
    ctx: native.registry.ProjectionContext,
    objects: *Objects,
    next: *P.AdaptiveRequest,
    raw: []const u8,
    projection: native.registry.Projection,
) !void {
    const a = ctx.allocator;
    next.policy[0] ^= 1;
    try std.testing.expectError(
        error.IncompatibleProfile,
        Adapter.prepare(ctx, try contracts.encodeOwned(P.AdaptiveRequest, a, next.*)),
    );
    next.policy[0] ^= 1;
    next.plan.prior.?.task[0] ^= 1;
    try std.testing.expectError(
        error.InvalidContext,
        Adapter.prepare(ctx, try contracts.encodeOwned(P.AdaptiveRequest, a, next.*)),
    );
    next.plan.prior.?.task[0] ^= 1;
    objects.denied = digest(raw);
    try std.testing.expectError(
        error.MissingArtifact,
        Adapter.prepare(ctx, try contracts.encodeOwned(P.AdaptiveRequest, a, next.*)),
    );
    objects.denied = null;
    var artifact = try contracts.decodeOwned(
        P.AdaptiveContext,
        a,
        projection.objects[projection.objects.len - 1],
    );
    defer artifact.deinit();
    artifact.value.task[0] ^= 1;
    const other_task = try contracts.encodeOwned(P.AdaptiveContext, a, artifact.value);
    objects.bytes = other_task;
    next.plan.prior.?.object.digest = digest(other_task);
    next.plan.prior.?.object.bytes = other_task.len;
    try std.testing.expectError(
        error.InvalidContext,
        Adapter.prepare(ctx, try contracts.encodeOwned(P.AdaptiveRequest, a, next.*)),
    );
    objects.bytes = null;
    try std.testing.expectError(
        error.MissingArtifact,
        Adapter.prepare(ctx, try contracts.encodeOwned(P.AdaptiveRequest, a, next.*)),
    );
}

fn admissionInference() protean.model_invocation.AdaptiveInferenceProfile {
    return .{
        .id = .{ .bytes = "analysis" },
        .model = .{ .bytes = "fixture-model" },
        .reasoning_mode = .standard,
        .reasoning_context = .current_turn,
        .efforts = .{ .items = &.{ .medium, .high } },
        .effort_update = false,
        .explicit_cache = true,
        .additional_tools = true,
        .cache_diagnostics = false,
        .opaque_family = .{ .bytes = "fixture" },
        .max_output_tokens = 4096,
        .request_bytes = 16384,
        .response_bytes = 4096,
        .timeout_ms = 1000,
    };
}

fn checkAdmissionChanges(
    ctx: native.registry.ProjectionContext,
    admitted: P.AdaptivePolicy,
    adaptive: *P.AdaptiveRequest,
    skills: P.AdaptiveCatalog,
    materialization: []protean.model_invocation.SkillMaterialization,
    objects: *Objects,
    inference: protean.model_invocation.AdaptiveInferenceProfile,
    policy_bytes: []const u8,
) !void {
    const Admission = native.adaptive_responses.Admission(P);
    const selected = try Admission.bind(ctx, admitted, adaptive.*, skills);
    try std.testing.expectEqualStrings("fixture-model", selected.transport.model.bytes);
    // Valid effort-only selection changes neither the policy nor resource set.
    adaptive.selection.effective_effort = .high;
    adaptive.invocation.parameters.reasoning.?.effort = .high;
    _ = try Admission.bind(ctx, admitted, adaptive.*, skills);
    adaptive.selection.effective_effort = .max;
    try std.testing.expectError(
        error.UnsupportedEffort,
        Admission.bind(ctx, admitted, adaptive.*, skills),
    );
    adaptive.selection.effective_effort = .high;
    adaptive.selection.profile_id.bytes = "unapproved";
    try std.testing.expectError(
        error.UnknownInferenceProfile,
        Admission.bind(ctx, admitted, adaptive.*, skills),
    );
    adaptive.selection.profile_id = inference.id;
    adaptive.policy[0] ^= 1;
    try std.testing.expectError(
        error.IncompatibleProfile,
        Admission.bind(ctx, admitted, adaptive.*, skills),
    );
    adaptive.policy = digest(policy_bytes);
    // Deactivation retains the definition but removes callable authority.
    materialization[0].active = false;
    try std.testing.expectError(
        error.InvalidDeclaration,
        Admission.bind(ctx, admitted, adaptive.*, skills),
    );
    adaptive.offered = .{false};
    _ = try Admission.bind(ctx, admitted, adaptive.*, skills);
    // An unloaded skill cannot justify retaining its exclusive definition.
    adaptive.plan.skills.items = &.{};
    try std.testing.expectError(
        error.InvalidDeclaration,
        Admission.bind(ctx, admitted, adaptive.*, skills),
    );
    adaptive.materialized = .{false};
    adaptive.invocation.tools.items = &.{};
    _ = try Admission.bind(ctx, admitted, adaptive.*, skills);
    adaptive.plan.skills.items = materialization;
    adaptive.materialized = .{true};
    adaptive.invocation.tools = P.allDeclarations();
    objects.raw = "Changed at the old source path.";
    try std.testing.expectError(
        error.MissingArtifact,
        Admission.bind(ctx, admitted, adaptive.*, skills),
    );
}

fn expectMetadata(handlers: native.Registry, metadata: anytype) !void {
    try std.testing.expectEqual(2, metadata.len);
    for (handlers.entries) |entry| {
        var matches: usize = 0;
        for (metadata) |item| if (std.mem.eql(
            u8,
            item.payload_sha256,
            &std.fmt.bytesToHex(digest(entry.payload_schema), .lower),
        ) and std.mem.eql(
            u8,
            item.resume_sha256,
            &std.fmt.bytesToHex(digest(entry.resume_schema), .lower),
        )) {
            try std.testing.expectEqualStrings(entry.declaration.identity, item.identity);
            try std.testing.expectEqualStrings(
                entry.declaration.resource_role,
                item.resource_role,
            );
            matches += 1;
        };
        try std.testing.expectEqual(1, matches);
    }
}

fn admissionPolicy(
    a: std.mem.Allocator,
    catalog_bytes: []const u8,
    inference: protean.model_invocation.AdaptiveInferenceProfile,
) ![]u8 {
    const policy: P.AdaptivePolicy = .{
        .schema = .{ .bytes = P.adaptive_policy_identity },
        .endpoint = .{ .bytes = "https://example.test/v1/responses" },
        .audience = .{ .bytes = "fixture" },
        .profiles = .{ .items = &.{inference} },
        .catalog = .{ .digest = digest(catalog_bytes), .bytes = catalog_bytes.len },
        .core_tools = .{false},
        .permitted_tools = .{true},
    };
    var frozen = native.json.object();
    try native.json.put(
        a,
        &frozen,
        "adaptive",
        try native.values.toJson(P.AdaptivePolicy, a, policy),
    );
    return native.json.canonical(a, frozen);
}

fn admissionRequest(
    a: std.mem.Allocator,
    policy_bytes: []const u8,
    inference: protean.model_invocation.AdaptiveInferenceProfile,
    catalog: protean.model_invocation.ArtifactReference,
    materialization: []protean.model_invocation.SkillMaterialization,
) !P.AdaptiveRequest {
    const Admission = native.adaptive_responses.Admission(P);
    return .{
        .invocation = invocation(),
        .policy = digest(policy_bytes),
        .selection = .{
            .profile_id = inference.id,
            .profile_digest = try Admission.profileDigest(a, inference),
            .effective_effort = .medium,
            .control_revision = 1,
        },
        .plan = .{
            .epoch = 0,
            .reason = .initial,
            .watermark = 1,
            .eviction_generation = 0,
            .prior = null,
            .catalog = catalog,
            .skills = .{ .items = materialization },
        },
        .materialized = .{true},
        .offered = .{true},
        .results = .{ .items = &.{} },
    };
}

fn fixtureInference(request_bytes: u32) protean.model_invocation.AdaptiveInferenceProfile {
    return .{
        .id = .{ .bytes = "analysis" },
        .model = .{ .bytes = "fixture-model" },
        .reasoning_mode = .standard,
        .reasoning_context = .current_turn,
        .efforts = .{ .items = &.{.medium} },
        .effort_update = false,
        .explicit_cache = false,
        .additional_tools = false,
        .cache_diagnostics = false,
        .opaque_family = .{ .bytes = "fixture" },
        .max_output_tokens = 4096,
        .request_bytes = request_bytes,
        .response_bytes = 4096,
        .timeout_ms = 1000,
    };
}
