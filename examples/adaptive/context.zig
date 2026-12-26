//! Pure context construction with captured native preparation.
//! Selection stays authored; native dispatch remains the authority for work.
const std = @import("std");
const native = @import("protean_native");
const contracts = @import("protean_contracts");
const t = @import("application_types");
const P = t.P;
const work = @import("work.zig");
const A = native.adaptive_responses.Admission(P);
const Adapter = native.adaptive_responses.Adapter(P);
const Product = t.PreparationProduct;

fn equal(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}
fn digest(bytes: []const u8) [32]u8 {
    var value: [32]u8 = undefined;
    native.Sha256.hash(bytes, &value, .{});
    return value;
}
fn encodedEqual(a: std.mem.Allocator, comptime T: type, left: T, right: T) !bool {
    return equal(try contracts.encodeOwned(T, a, left), try contracts.encodeOwned(T, a, right));
}
fn profile(policy: P.AdaptivePolicy, id: []const u8) !A.Profile {
    for (policy.profiles.items) |entry| if (equal(id, entry.id.bytes)) return entry;
    return error.UnknownInferenceProfile;
}
pub fn instructions(
    a: std.mem.Allocator,
    policy: P.AdaptivePolicy,
    catalog: P.AdaptiveCatalog,
) !P.MessageText {
    // Metadata never includes the instruction bodies or resource filesystem paths.
    const Profile = struct {
        id: contracts.Text(64),
        model: contracts.Text(128),
        efforts: @FieldType(A.Profile, "efforts"),
    };
    const Skill = struct {
        id: contracts.Text(64),
        version: contracts.Text(64),
        description: contracts.Text(256),
    };
    const profiles = try a.alloc(Profile, policy.profiles.items.len);
    for (profiles, policy.profiles.items) |*out, entry| out.* = .{
        .id = entry.id,
        .model = entry.model,
        .efforts = entry.efforts,
    };
    const skills = try a.alloc(Skill, catalog.skills.items.len);
    for (skills, catalog.skills.items) |*out, entry| out.* = .{
        .id = entry.id,
        .version = entry.version,
        .description = entry.description,
    };
    const Catalog = struct {
        profiles: contracts.Vector(Profile, null),
        skills: contracts.Vector(Skill, null),
    };
    const metadata = try native.json.canonical(
        a,
        try native.values.toJson(Catalog, a, .{ .profiles = .{
            .items = profiles,
        }, .skills = .{ .items = skills } }),
    );
    const text = try std.fmt.allocPrint(a, "Approved catalog:\n{s}", .{metadata});
    return .{ .bytes = text };
}

pub fn declaration() native.Declaration {
    return .{
        .identity = t.prepare_identity,
        .resource_role = "context",
        .kind = .leaf,
        .background = true,
        .payload_schema = struct {
            fn schema(a: std.mem.Allocator) ![]u8 {
                return native.values.schemaBytes(t.Preparation, a);
            }
        }.schema,
        .resume_schema = struct {
            fn schema(a: std.mem.Allocator) ![]u8 {
                return native.values.schemaBytes(t.PreparationResult, a);
            }
        }.schema,
        .capture = .{
            .prepare = prepare,
            .acquire = acquire,
            .interpret = interpret,
            .dependencies = dependencies,
        },
    };
}

fn receiptText(
    a: std.mem.Allocator,
    receipt: t.ControlReceipt,
    control: t.controls.State,
) !P.ResultText {
    var value = try native.values.toJson(t.ControlReceipt, a, receipt);
    // Model-facing revision arguments are exact JSON integers, independent of
    // the machine protocol's decimal-string u64 mapping.
    inline for (.{
        "previous_revision",
        "next_revision",
        "context_epoch",
        "eviction_generation",
    }) |name| try native.json.put(
        a,
        &value,
        name,
        try native.json.number(a, @field(receipt, name)),
    );
    try native.json.put(
        a,
        &value,
        "takes_effect",
        native.json.string("next inference; no provider request has been executed by this control"),
    );
    try native.json.put(
        a,
        &value,
        "skills",
        try native.values.toJson(@FieldType(t.controls.State, "skills"), a, control.skills),
    );
    return .{ .bytes = try native.json.canonical(a, value) };
}

fn controlSource(
    ctx: native.registry.ProjectionContext,
    state: t.State,
    subject: t.ControlSubject,
    policy: P.AdaptivePolicy,
) !contracts.Decoded(P.AdaptiveContext) {
    const ref = state.replay orelse return error.InvalidContext;
    var prior = try Adapter.Context.open(ctx, ref, policy.audience.bytes);
    errdefer prior.deinit();
    if (!try encodedEqual(
        ctx.allocator,
        t.model.AdaptiveSelection,
        state.control.selection,
        prior.value.selection,
    ) or
        state.control.epoch != prior.value.plan.epoch or
        state.control.eviction_generation != prior.value.plan.eviction_generation or
        !try encodedEqual(
            ctx.allocator,
            @FieldType(t.controls.State, "skills"),
            state.control.skills,
            prior.value.plan.skills,
        )) return error.InvalidContext;
    try admitControlCall(ctx, state, subject, prior.value);
    return prior;
}

fn admitControlCall(
    ctx: native.registry.ProjectionContext,
    state: t.State,
    subject: t.ControlSubject,
    prior: P.AdaptiveContext,
) !void {
    const prepared_bytes = try ctx.object(
        .{ .digest = prior.source_request.digest, .bytes = prior.source_request.bytes },
        std.math.cast(usize, prior.source_request.bytes) orelse return error.Capacity,
    );
    var prepared = try contracts.decodeOwned(Adapter.Prepared, ctx.allocator, prepared_bytes);
    defer prepared.deinit();
    const capture = try ctx.object(
        .{ .digest = prior.source_capture.digest, .bytes = prior.source_capture.bytes },
        std.math.cast(usize, prior.source_capture.bytes) orelse return error.Capacity,
    );
    var raw = try contracts.decodeOwned(native.responses.Raw, ctx.allocator, capture);
    defer raw.deinit();
    const contract = try native.responses_contract.read(ctx.allocator, ctx.profile);
    const decoded = try native.responses.decode(ctx.allocator, contract, raw.value);
    if (decoded.failure != null or decoded.unsupported != null) return error.InvalidCapture;
    const response = decoded.body;
    const output = native.json.get(response, "output") orelse return error.InvalidCapture;
    const normalized = try native.responses.OutputNormalizer(P).normalize(
        ctx.allocator,
        prepared.value.request.invocation,
        output,
    );
    if (normalized != .output) return error.InvalidCapture;
    var found = false;
    for (normalized.output.items.items) |item| if (item == .function_call and equal(
        item.function_call.call_id.bytes,
        subject.call_id.bytes,
    )) {
        const call = item.function_call;
        if (found or
            call.tool_ordinal_claim >= P.declaration_count or
            !prepared.value.request.offered[call.tool_ordinal_claim] or
            call.decoded_action != .decoded)
            return error.InvalidCapture;
        try admitControlAction(state, subject, call.decoded_action.decoded);
        found = true;
    };
    if (!found) return error.InvalidCapture;
}
fn admitControlAction(state: t.State, subject: t.ControlSubject, action: t.Action) !void {
    const reason = switch (action) {
        .inference_set => |value| value.reason,
        .skill_set => |value| value.reason,
        else => return error.InvalidCapture,
    };
    if (!equal(reason.bytes, subject.reason.bytes)) return error.InvalidCapture;
    const expected = switch (action) {
        .inference_set => |command| command.expected_revision,
        .skill_set => |command| command.expected_revision,
        else => return error.InvalidCapture,
    };
    if (subject.proposal.disposition != .rejected and
        expected != state.control.selection.control_revision)
        return error.InvalidCapture;
    if (subject.proposal.disposition == .proposed and action == .inference_set and
        (!equal(
            subject.proposal.state.selection.profile_id.bytes,
            action.inference_set.profile_id.bytes,
        ) or
            subject.proposal.state.selection.effective_effort != action.inference_set.effort))
        return error.InvalidCapture;
}

fn resolveResult(ctx: native.registry.ProjectionContext, item: t.PendingResult) !P.ToolResult {
    const a = ctx.allocator;
    const content: []const u8 = switch (item.output) {
        .inline_text => |value| value.bytes,
        .report_rejection => |value| try native.json.canonical(
            a,
            try native.values.toJson(t.ReportRejection, a, value),
        ),
        .workspace => |value| try workspaceResultText(a, value),
        .work => |ref| blk: {
            var record = try work.open(ctx, ref);
            defer record.deinit();
            if (!equal(
                record.value.call_id.bytes,
                item.call_id.bytes,
            )) return error.InvalidWorkArtifact;
            break :blk try a.dupe(u8, record.value.model_text.bytes);
        },
        .control => |ref| blk: {
            const bytes = try ctx.object(
                .{ .digest = ref.digest, .bytes = ref.bytes },
                std.math.cast(usize, ref.bytes) orelse return error.Capacity,
            );
            var record = try contracts.decodeOwned(t.ReceiptArtifact, a, bytes);
            defer record.deinit();
            if (!equal(&record.value.receipt.task, &ctx.task) or !equal(
                record.value.receipt.call_id.bytes,
                item.call_id.bytes,
            )) return error.InvalidContext;
            break :blk try a.dupe(u8, record.value.model_text.bytes);
        },
    };
    return .{ .call_id = item.call_id, .output = .{ .bytes = content } };
}
fn workspaceResultText(a: std.mem.Allocator, value: t.WorkspaceResult) ![]const u8 {
    const bytes = value.reply.observation_json.bytes;
    const parsed = (try native.json.parse(a, bytes, .{
        .bytes = bytes.len,
        .depth = bytes.len,
        .tokens = bytes.len,
        .members = bytes.len,
    })).value;
    var response = native.json.object();
    try native.json.put(
        a,
        &response,
        "disposition",
        native.json.string(@tagName(value.reply.disposition)),
    );
    try native.json.put(a, &response, "observation", parsed);
    if (value.evidence_index) |index| try native.json.put(
        a,
        &response,
        "evidence_index",
        try native.json.number(a, index),
    );
    return native.json.canonical(a, response);
}

const PreparedControl = struct {
    state: t.controls.State,
    results: @FieldType(P.AdaptiveRequest, "results"),
    receipt: ?t.ControlReceipt = null,
    text: ?P.ResultText = null,
};
fn prepareControl(
    ctx: native.registry.ProjectionContext,
    state: t.State,
    subject: t.ControlSubject,
    policy: P.AdaptivePolicy,
) !PreparedControl {
    const a = ctx.allocator;
    var control = state.control;
    var prior = try controlSource(ctx, state, subject, policy);
    defer prior.deinit();
    if (subject.proposal.disposition == .proposed) {
        if (subject.proposal.rejection != .none) return error.InvalidContext;
        if (subject.proposal.state.selection.control_revision != try std.math.add(
            u64,
            control.selection.control_revision,
            1,
        )) return error.InvalidContext;
        control = subject.proposal.state;
    } else if (!try encodedEqual(
        a,
        t.controls.State,
        control,
        subject.proposal.state,
    )) return error.InvalidContext;
    const receipt: t.ControlReceipt = .{
        .task = ctx.task,
        .source = prior.value.source_capture,
        .call_id = subject.call_id,
        .previous_revision = state.control.selection.control_revision,
        .next_revision = control.selection.control_revision,
        .disposition = switch (subject.proposal.disposition) {
            .proposed => .admitted,
            .unchanged => .unchanged,
            .rejected => .rejected,
        },
        .rejection = subject.proposal.rejection,
        .previous_profile = state.control.selection.profile_id,
        .next_profile = control.selection.profile_id,
        .previous_model = (try profile(
            policy,
            state.control.selection.profile_id.bytes,
        )).model,
        .next_model = (try profile(policy, control.selection.profile_id.bytes)).model,
        .previous_effort = state.control.selection.effective_effort,
        .next_effort = control.selection.effective_effort,
        .context_epoch = control.epoch,
        .eviction_generation = control.eviction_generation,
    };
    const text = try receiptText(a, receipt, control);
    const items = try a.alloc(P.ToolResult, 1);
    items[0] = .{ .call_id = subject.call_id, .output = text };
    return .{ .state = control, .receipt = receipt, .text = text, .results = .{ .items = items } };
}

const PreparedTools = struct {
    materialized: [P.declaration_count]bool,
    offered: [P.declaration_count]bool,
    declarations: []P.ToolDeclaration,
};
fn prepareTools(
    a: std.mem.Allocator,
    policy: P.AdaptivePolicy,
    catalog: P.AdaptiveCatalog,
    control: t.controls.State,
    requested_tools: [P.declaration_count]bool,
) !PreparedTools {
    var materialized = policy.core_tools;
    var offered = policy.core_tools;
    for (control.skills.items) |loaded| for (catalog.skills.items) |skill| if (equal(
        loaded.skill_id.bytes,
        skill.id.bytes,
    )) {
        for (skill.tools, 0..) |enabled, ordinal| {
            materialized[ordinal] = materialized[ordinal] or enabled;
            offered[ordinal] = offered[ordinal] or (enabled and loaded.active);
        }
    };
    for (&offered, requested_tools, policy.permitted_tools) |*allowed, requested, permitted| {
        allowed.* = allowed.* and requested and permitted;
    }
    var declarations: std.ArrayList(P.ToolDeclaration) = .empty;
    for (materialized, P.allDeclarations().items) |defined, item| {
        if (defined) try declarations.append(a, item);
    }
    return .{
        .materialized = materialized,
        .offered = offered,
        .declarations = declarations.items,
    };
}

fn makeRequest(
    ctx: native.registry.ProjectionContext,
    input: t.Preparation,
    prepared_control: PreparedControl,
    selected: A.Profile,
    policy: P.AdaptivePolicy,
    tools: PreparedTools,
) !P.AdaptiveRequest {
    const contract = try native.responses_contract.read(ctx.allocator, ctx.profile);
    const control = prepared_control.state;
    const messages = input.state.messages;
    return .{
        .policy = digest(ctx.profile),
        .selection = control.selection,
        .materialized = tools.materialized,
        .offered = tools.offered,
        .results = prepared_control.results,
        .plan = .{
            .epoch = control.epoch,
            .reason = control.epoch_reason,
            .watermark = if (input.state.replay) |ref| ref.watermark else 0,
            .eviction_generation = control.eviction_generation,
            .prior = input.state.replay,
            .catalog = policy.catalog,
            .skills = control.skills,
            .research = if (input.state.selected_view) |view| .{
                .view = view,
                .selected_at = input.state.selected_view_at,
                .retained_calls = input.retained_calls,
            } else null,
        },
        .invocation = .{
            .protocol = .{ .bytes = t.model.protocol_identity },
            .model = .{ .bytes = selected.model.bytes },
            .parameters = .{
                .max_output_tokens = selected.max_output_tokens,
                .temperature = null,
                .reasoning = .{ .effort = control.top_effort, .summary = null },
            },
            .messages = messages,
            .tools = .{ .items = tools.declarations },
            .selection = .{ .minimum_calls = 1, .maximum_calls = 1, .parallel_calls = false },
            .response_policy = .{
                .store = false,
                .stream = contract.route == .chatgpt_plan_sse,
                .background = false,
                .truncation = .disabled,
            },
            .normalization_limits = P.normalizationLimits(),
            .maximum_provider_response_bytes = selected.response_bytes,
        },
    };
}

fn preparedProduct(
    a: std.mem.Allocator,
    request: P.AdaptiveRequest,
    pending: t.PendingResults,
    control: PreparedControl,
) !Product {
    var receipt_object: ?contracts.Bytes(null) = null;
    var receipt_ref: ?t.ReceiptReference = null;
    var next_results = pending;
    if (control.receipt) |value| {
        const bytes = try contracts.encodeOwned(t.ReceiptArtifact, a, .{
            .receipt = value,
            .model_text = control.text.?,
        });
        receipt_object = .{ .bytes = bytes };
        const ref = work.reference(bytes);
        receipt_ref = .{
            .object = ref,
            .previous_revision = value.previous_revision,
            .next_revision = value.next_revision,
            .disposition = value.disposition,
            .rejection = value.rejection,
            .next_profile = value.next_profile,
            .next_effort = value.next_effort,
            .context_epoch = value.context_epoch,
            .eviction_generation = value.eviction_generation,
        };
        const items = try a.alloc(t.PendingResult, 1);
        items[0] = .{ .call_id = value.call_id, .output = .{ .control = ref } };
        next_results = .{ .items = items };
    }
    return .{
        .result = .{ .ready = .{
            .request = request,
            .receipt = receipt_ref,
            .results = next_results,
        } },
        .receipt = receipt_object,
    };
}

pub fn initialInterface(
    ctx: native.registry.ProjectionContext,
    input: t.Preparation,
    source: native.registry.ObjectReference,
) !native.workspace.ConsumerInterface {
    if (input.state.replay != null or input.state.selected_view != null or input.control != null or
        input.state.model_calls != 0 or input.state.work_calls != 0 or
        input.state.results.items.len != 0 or input.request_mode != .complete)
        return error.InvalidConsumer;
    const a = ctx.allocator;
    const policy = try A.policy(a, ctx.profile);
    var catalog = try A.catalog(ctx, policy);
    defer catalog.deinit();
    const control = input.state.control;
    const profile_choice = try profile(policy, control.selection.profile_id.bytes);
    const tools = try prepareTools(a, policy, catalog.value, control, input.offered);
    const request = try makeRequest(ctx, input, .{
        .state = control,
        .results = .{ .items = &.{} },
    }, profile_choice, policy, tools);
    const selected = try A.bind(ctx, policy, request, catalog.value);
    const rendered = try Adapter.Context.render(ctx, request, policy, selected, catalog.value);
    return .{
        .request = source,
        .protected_identity = try native.adaptive_consumer.Protection(P).boundIdentity(
            a,
            request,
            rendered.history.array.items,
            rendered.origins.items,
        ),
        .model_profile = request.selection.profile_digest,
    };
}

fn evaluate(ctx: native.registry.ProjectionContext, input: t.Preparation) !Product {
    const a = ctx.allocator;
    if (input.state.replay == null and input.state.selected_view != null)
        try requireInitialProgram(ctx, input.state);
    const policy = try A.policy(a, ctx.profile);
    var catalog = try A.catalog(ctx, policy);
    defer catalog.deinit();
    const pending = input.state.results;
    const resolved = try a.alloc(P.ToolResult, pending.items.len);
    for (resolved, pending.items) |*out, item| {
        out.* = try resolveResult(ctx, item);
    }
    const prepared_control: PreparedControl = if (input.control) |subject|
        try prepareControl(ctx, input.state, subject, policy)
    else
        .{ .state = input.state.control, .results = .{ .items = resolved } };
    const control = prepared_control.state;
    const selected = try profile(policy, control.selection.profile_id.bytes);
    const tools = try prepareTools(a, policy, catalog.value, control, input.offered);
    var request = try makeRequest(ctx, input, prepared_control, selected, policy, tools);
    // Horos retains the computation and task facts. Continue its immutable
    // transcript; only the projection owner changes provider-visible material.
    _ = try Adapter.prepare(ctx, try contracts.encodeOwned(P.AdaptiveRequest, a, request));
    if (input.request_mode == .checked_responder_template)
        request.invocation.tools = .{ .items = &.{} };
    return preparedProduct(a, request, pending, prepared_control);
}
fn requireInitialProgram(ctx: native.registry.ProjectionContext, state: t.State) !void {
    var view = (try ctx.objects.workspaceView(ctx.allocator, state.selected_view.?)) orelse
        return error.ProjectionUnavailable;
    defer view.deinit();
    const projection = view.value.description.projection orelse return error.InvalidProjection;
    if (state.evidence.items.len != 1 or state.evidence.items[0] != .workspace or
        state.programs.items.len != 1) return error.InvalidProjection;
    const program = state.programs.items[0];
    const result = state.evidence.items[0].workspace;
    if (program.kind != .program or result.kind != .value or
        !equal(program.id.bytes, &std.fmt.bytesToHex(projection.program.digest, .lower)) or
        !equal(result.id.bytes, &std.fmt.bytesToHex(projection.result.digest, .lower)))
        return error.InvalidProjection;
    const observation = try ctx.object(projection.observation, std.math.maxInt(usize));
    var saved = try contracts.decodeOwned(
        native.workspace.ReplyObservation,
        ctx.allocator,
        observation,
    );
    defer saved.deinit();
    if (!std.meta.eql(saved.value.task, ctx.task) or saved.value.evidence != .read or
        saved.value.evidence.read != .consumer or
        !std.meta.eql(saved.value.evidence.read.consumer.interface.request, saved.value.request))
        return error.InvalidConsumer;
    const invoked = @import("horos_data").invocation;
    const source = try ctx.object(saved.value.request, std.math.maxInt(usize));
    var envelope = try invoked.decode(invoked.Request, ctx.allocator, source);
    defer envelope.deinit();
    var original = try contracts.decodeOwned(
        t.StudyWorkspaceRequest,
        ctx.allocator,
        envelope.value.binding.payload,
    );
    defer original.deinit();
    if (original.value != .initial_consumer) return error.InvalidConsumer;
    const before = original.value.initial_consumer.state;
    if (!equal(before.task.bytes, state.task.bytes) or
        !try encodedEqual(ctx.allocator, P.Messages, before.messages, state.messages))
        return error.StaleConsumer;
}

fn prepare(ctx: native.registry.ProjectionContext, bytes: []const u8) ![]u8 {
    return (try renderPreparation(ctx, bytes)).bytes;
}

const RenderedPreparation = struct { bytes: []u8, retry: ?anyerror };

fn renderPreparation(
    ctx: native.registry.ProjectionContext,
    bytes: []const u8,
) !RenderedPreparation {
    var input = try contracts.decodeOwned(t.Preparation, ctx.allocator, bytes);
    defer input.deinit();
    var retry: ?anyerror = null;
    const product = evaluate(ctx, input.value) catch |err| product: {
        if (ctx.objects.storeReported(err)) return err;
        const rejected = try preparationRejection(input.value, err);
        if (err == error.Capacity or (rejected.result == .projection_rejected and
            rejected.result.projection_rejected.code == .unavailable)) retry = err;
        break :product rejected;
    };
    return .{
        .bytes = try contracts.encodeOwned(Product, ctx.allocator, product),
        .retry = retry,
    };
}

fn preparationRejection(input: t.Preparation, err: anyerror) !Product {
    if (input.state.selected_view) |view| {
        const code = Adapter.projectionRejection(err);
        if (code) |reason| return .{
            .result = .{ .projection_rejected = .{ .code = reason, .view = view } },
            .receipt = null,
        };
    }
    return switch (err) {
        error.Capacity => Product{ .result = .{ .rejected = .capacity }, .receipt = null },
        error.UnknownSkill, error.InvalidSkill => Product{
            .result = .{ .rejected = .unknown_skill },
            .receipt = null,
        },
        error.UnknownInferenceProfile => Product{
            .result = .{ .rejected = .unknown_profile },
            .receipt = null,
        },
        error.UnsupportedEffort => Product{
            .result = .{ .rejected = .unsupported_effort },
            .receipt = null,
        },
        error.IncompatibleProfile => Product{
            .result = .{ .rejected = .invalid_operation },
            .receipt = null,
        },
        else => return err,
    };
}
fn acquire(ctx: native.Context, bytes: []const u8) !native.registry.Acquisition {
    ctx.checkCancellation() catch |err| return .{ .definitely_not_sent = err };
    return .{ .captured = try contracts.encodeOwned(t.PreparationCapture, ctx.allocator, .{
        .prepared = digest(bytes),
    }) };
}
fn dependencies(a: std.mem.Allocator, objects: []const []const u8) ![]native.registry.Dependency {
    if (objects.len > 1) return error.InvalidProjection;
    var references: native.registry.ProjectionReferences = .{ .allocator = a };
    defer references.deinit();
    if (objects.len != 0) try references.object(
        t.ReceiptArtifact,
        t.model.ArtifactReference,
        objects[0],
        null,
    );
    return references.finish();
}
fn interpret(
    ctx: native.registry.ProjectionContext,
    request: []const u8,
    prepared: []const u8,
    captured: []const u8,
) !native.registry.CaptureVerdict {
    var observation = contracts.decodeOwned(
        t.PreparationCapture,
        ctx.allocator,
        captured,
    ) catch |err|
        return native.registry.CaptureVerdict.decodingFailure(err);
    defer observation.deinit();
    if (!equal(&observation.value.prepared, &digest(prepared))) return .refused;
    const rendered = try renderPreparation(ctx, request);
    defer ctx.allocator.free(rendered.bytes);
    if (!equal(rendered.bytes, prepared))
        return if (rendered.retry) |failure| failure else .refused;
    var product = try contracts.decodeOwned(Product, ctx.allocator, prepared);
    defer product.deinit();
    const objects = try ctx.allocator.alloc(
        []const u8,
        @intFromBool(product.value.receipt != null),
    );
    if (product.value.receipt) |receipt| objects[0] = try ctx.allocator.dupe(u8, receipt.bytes);
    return .{ .accepted = .{
        .reply = try contracts.encodeOwned(
            t.PreparationResult,
            ctx.allocator,
            product.value.result,
        ),
        .objects = objects,
    } };
}
