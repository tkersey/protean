//! Admission for adaptive Responses occurrences under an immutable task policy.
//! The authored program selects profiles and skills; this owner only verifies
//! that the exact request remains inside the frozen resource/feature universe.
const std = @import("std");
const contracts = @import("protean_contracts");
const registry = @import("registry.zig");
const values = @import("values.zig");
const json = @import("json.zig");
const responses = @import("responses.zig");
const https = @import("https.zig");
const storage = @import("store.zig");
const wire = @import("responses_contract.zig");

pub const Capture = struct { prepared: []const u8, raw: []const u8 };
pub const ModelResult = union(enum) { prepared: []u8, verdict: registry.CaptureVerdict };

pub const ProjectionCache = struct {
    const Slot = struct { task: @import("state.zig").TaskId, adapter: *const u8 };
    const Key = struct { binding: [32]u8, request: [32]u8 };
    pub const capacity = 8;
    pub const byte_capacity = 512 * 1024 * 1024;
    const Entry = struct {
        key: Key,
        stamp: u64,
        used: u64,
        retained: bool,
        arena: *std.heap.ArenaAllocator,
        projected: *const anyopaque,
        bytes: usize,

        fn deinit(self: Entry) void {
            const a = self.arena.child_allocator;
            self.arena.deinit();
            a.destroy(self.arena);
        }
    };
    entries: std.AutoHashMapUnmanaged(Slot, Entry) = .empty,
    clock: u64 = 0,
    retained_bytes: usize = 0,
    hits: u64 = 0,
    misses: u64 = 0,

    fn retain(
        cache: *ProjectionCache,
        a: std.mem.Allocator,
        stamp: u64,
        slot: Slot,
        key: Key,
        retained: bool,
        projected: anytype,
    ) !void {
        const arena = try a.create(std.heap.ArenaAllocator);
        errdefer a.destroy(arena);
        arena.* = .init(a);
        errdefer arena.deinit();
        const saved = try arena.allocator().create(@TypeOf(projected));
        saved.* = try projected.copy(arena.allocator());
        var bytes = @sizeOf(std.heap.ArenaAllocator) + arena.queryCapacity();
        const lists = [_]@TypeOf(arena.state.used_list){
            arena.state.used_list, arena.state.free_list,
        };
        for (lists) |first| {
            var cursor = first;
            while (cursor) |node| : (cursor = node.next) bytes += @sizeOf(@TypeOf(node.*));
        }
        if (cache.entries.fetchRemove(slot)) |previous| {
            cache.retained_bytes -= previous.value.bytes;
            previous.value.deinit();
        }
        if (bytes > byte_capacity) {
            arena.deinit();
            a.destroy(arena);
            return;
        }
        while (cache.entries.count() >= capacity or
            cache.retained_bytes + bytes > byte_capacity) cache.evictOldest();
        const entry = try cache.entries.getOrPut(a, slot);
        std.debug.assert(!entry.found_existing);
        cache.retained_bytes += bytes;
        entry.value_ptr.* = .{
            .key = key,
            .stamp = stamp,
            .used = cache.tick(),
            .retained = retained,
            .arena = arena,
            .projected = saved,
            .bytes = bytes,
        };
        std.debug.assert(cache.entries.count() <= capacity);
        std.debug.assert(cache.retained_bytes <= byte_capacity);
    }

    fn tick(cache: *ProjectionCache) u64 {
        cache.clock += 1;
        return cache.clock;
    }

    fn touch(cache: *ProjectionCache, entry: *Entry) void {
        entry.used = cache.tick();
    }

    fn evictOldest(cache: *ProjectionCache) void {
        std.debug.assert(cache.entries.count() > 0);
        var oldest: ?Slot = null;
        var used: u64 = std.math.maxInt(u64);
        var iterator = cache.entries.iterator();
        while (iterator.next()) |item| {
            if (item.value_ptr.used < used) {
                used = item.value_ptr.used;
                oldest = item.key_ptr.*;
            }
        }
        const removed = cache.entries.fetchRemove(oldest.?).?;
        cache.retained_bytes -= removed.value.bytes;
        removed.value.deinit();
    }

    pub fn deinit(cache: *ProjectionCache, a: std.mem.Allocator) void {
        var entries = cache.entries.valueIterator();
        while (entries.next()) |entry| entry.deinit();
        cache.entries.deinit(a);
        cache.* = .{};
    }
};

fn equal(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}
fn identifier(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    for (bytes) |byte| if (!std.ascii.isAlphanumeric(
        byte,
    ) and byte != '-' and byte != '_' and byte != '.') return false;
    return true;
}
fn sameReference(left: anytype, right: anytype) bool {
    return left.bytes == right.bytes and equal(&left.digest, &right.digest);
}
fn object(ctx: registry.ProjectionContext, ref: anytype, limit: usize) ![]u8 {
    if (ref.bytes == 0 or ref.bytes > limit) return error.Capacity;
    const bytes = try ctx.object(.{ .digest = ref.digest, .bytes = ref.bytes }, limit);
    errdefer ctx.allocator.free(bytes);
    if (bytes.len != ref.bytes or !equal(
        &storage.digest(bytes),
        &ref.digest,
    )) return error.InvalidArtifact;
    return bytes;
}

pub fn Admission(comptime P: type) type {
    return struct {
        pub const Policy = P.AdaptivePolicy;
        pub const Profile = @FieldType(Policy, "profiles").Child;
        pub const Selected = struct { profile: Profile, transport: responses.Settings };

        pub fn policy(a: std.mem.Allocator, bytes: []const u8) !Policy {
            const parsed = try json.parse(a, bytes, .{
                .bytes = bytes.len,
                .tokens = bytes.len,
                .members = bytes.len,
            });
            const value = try values.fromJson(
                Policy,
                a,
                json.get(parsed.value, "adaptive") orelse return error.InvalidConfiguration,
            );
            if (!equal(
                value.schema.bytes,
                P.adaptive_policy_identity,
            ) or value.audience.bytes.len == 0 or
                value.profiles.items.len == 0 or
                value.catalog.bytes == 0) return error.InvalidConfiguration;
            for (value.core_tools, value.permitted_tools) |core, permitted| if (core and
                !permitted)
                return error.InvalidConfiguration;
            for (value.profiles.items, 0..) |entry, index| {
                try validateProfile(value.endpoint.bytes, entry);
                for (value.profiles.items[0..index]) |earlier| if (equal(
                    earlier.id.bytes,
                    entry.id.bytes,
                )) return error.InvalidConfiguration;
            }
            return value;
        }

        pub fn validateProfile(endpoint: []const u8, entry: Profile) !void {
            if (!identifier(
                entry.id.bytes,
            ) or entry.model.bytes.len == 0 or contracts.exceeds(
                entry.model.bytes.len,
                P.representation.model_id_bytes,
            ) or
                !identifier(entry.opaque_family.bytes) or entry.efforts.items.len == 0 or
                entry.max_output_tokens == 0 or
                (P.representation.provider_response_bytes != null and
                    (entry.response_bytes == null or
                        entry.response_bytes.? > P.representation.provider_response_bytes.?)) or
                (entry.effort_update and
                    entry.reasoning_mode != .standard))
                return error.InvalidConfiguration;
            for (entry.efforts.items, 0..) |effort, n| {
                for (entry.efforts.items[0..n]) |earlier| {
                    if (effort == earlier) return error.InvalidConfiguration;
                }
            }
            _ = try (https.Config{
                .endpoint = endpoint,
                .token = "validation",
                .request_limit = entry.request_bytes,
                .response_limit = entry.response_bytes,
                .timeout_ms = entry.timeout_ms,
            }).validate();
        }

        pub fn profileDigest(a: std.mem.Allocator, profile: Profile) ![32]u8 {
            const encoded = try contracts.encodeOwned(Profile, a, profile);
            defer a.free(encoded);
            return storage.digest(encoded);
        }

        pub fn select(a: std.mem.Allocator, frozen: Policy, request: P.AdaptiveRequest) !Selected {
            return selectContract(a, frozen, request, .{});
        }

        pub fn selectContract(
            a: std.mem.Allocator,
            frozen: Policy,
            request: P.AdaptiveRequest,
            contract: contracts.ResponsesContract,
        ) !Selected {
            try wire.validate(contract);
            var selected: ?Profile = null;
            for (frozen.profiles.items) |entry| if (equal(
                entry.id.bytes,
                request.selection.profile_id.bytes,
            )) {
                selected = entry;
            };
            const entry = selected orelse return error.UnknownInferenceProfile;
            try wire.admitProfile(contract.route, entry);
            const selected_digest = try profileDigest(a, entry);
            if (!equal(
                &request.selection.profile_digest,
                &selected_digest,
            )) return error.IncompatibleProfile;
            var supported = false;
            for (entry.efforts.items) |effort| supported = supported or
                effort == request.selection.effective_effort;
            if (!supported) return error.UnsupportedEffort;
            const invocation = request.invocation;
            const reasoning = invocation.parameters.reasoning orelse
                return error.IncompatibleProfile;
            const top_effort = reasoning.effort orelse return error.IncompatibleProfile;
            supported = false;
            for (entry.efforts.items) |effort| supported = supported or effort == top_effort;
            if (!supported or
                (!entry.effort_update and
                    top_effort != request.selection.effective_effort) or
                reasoning.summary != null or
                !equal(invocation.model.bytes, entry.model.bytes) or
                invocation.parameters.max_output_tokens != entry.max_output_tokens or
                invocation.parameters.temperature != null or
                !equal(invocation.protocol.bytes, "agent.model.protocol.openai-responses-v2") or
                invocation.response_policy.store or
                invocation.response_policy.stream != (contract.route == .chatgpt_plan_sse) or
                invocation.response_policy.background or
                invocation.selection.parallel_calls or
                invocation.selection.maximum_calls > 1 or
                invocation.selection.minimum_calls > invocation.selection.maximum_calls or
                invocation.maximum_provider_response_bytes != entry.response_bytes or !std.meta.eql(
                invocation.normalization_limits,
                P.normalizationLimits(),
            )) return error.IncompatibleProfile;
            return .{ .profile = entry, .transport = .{
                .contract = contract,
                .endpoint = frozen.endpoint,
                .audience = frozen.audience,
                .model = entry.model,
                .effort = .{ .bytes = @tagName(top_effort) },
                .max_output_tokens = entry.max_output_tokens,
                .request_bytes = entry.request_bytes,
                .response_bytes = entry.response_bytes,
                .timeout_ms = entry.timeout_ms,
            } };
        }

        pub fn catalog(
            ctx: registry.ProjectionContext,
            frozen: Policy,
        ) !contracts.Decoded(P.AdaptiveCatalog) {
            const bytes = try object(
                ctx,
                frozen.catalog,
                std.math.cast(usize, frozen.catalog.bytes) orelse return error.Capacity,
            );
            defer ctx.allocator.free(bytes);
            var decoded = try contracts.decodeOwned(P.AdaptiveCatalog, ctx.allocator, bytes);
            errdefer decoded.deinit();
            try validateCatalog(frozen, decoded.value);
            return decoded;
        }

        /// Shared semantic admission for configuration and captured occurrences.
        /// Callers separately establish resource integrity and deployment limits.
        pub fn validateCatalog(frozen: Policy, value: P.AdaptiveCatalog) !void {
            const entries = value.skills.items;
            for (entries, 0..) |entry, index| {
                if (!identifier(entry.id.bytes) or !identifier(
                    entry.version.bytes,
                ) or entry.instructions.bytes == 0) return error.InvalidSkill;
                for (entries[0..index]) |earlier| if (equal(
                    entry.id.bytes,
                    earlier.id.bytes,
                )) return error.InvalidSkill;
                for (entry.tools, frozen.permitted_tools) |enabled, permitted| if (enabled and
                    !permitted)
                    return error.InvalidSkill;
            }
        }

        pub fn bind(
            ctx: registry.ProjectionContext,
            frozen: Policy,
            request: P.AdaptiveRequest,
            skills: P.AdaptiveCatalog,
        ) !Selected {
            if (!equal(&request.policy, &storage.digest(ctx.profile)) or !sameReference(
                request.plan.catalog,
                frozen.catalog,
            )) return error.IncompatibleProfile;
            const selected = try selectContract(
                ctx.allocator,
                frozen,
                request,
                try wire.read(ctx.allocator, ctx.profile),
            );
            var materialized = frozen.core_tools;
            var permitted = frozen.core_tools;
            for (request.plan.skills.items, 0..) |loaded, index| {
                var found: ?P.AdaptiveSkill = null;
                for (skills.skills.items) |entry| if (equal(
                    entry.id.bytes,
                    loaded.skill_id.bytes,
                ) and equal(entry.version.bytes, loaded.version.bytes)) {
                    found = entry;
                };
                const entry = found orelse return error.UnknownSkill;
                if (!sameReference(
                    entry.instructions,
                    loaded.resource,
                ) or loaded.introduced_at > request.plan.watermark) return error.InvalidSkill;
                for (request.plan.skills.items[0..index]) |earlier| if (equal(
                    earlier.skill_id.bytes,
                    loaded.skill_id.bytes,
                )) return error.InvalidSkill;
                const body = try object(
                    ctx,
                    entry.instructions,
                    std.math.cast(usize, entry.instructions.bytes) orelse return error.Capacity,
                );
                defer ctx.allocator.free(body);
                if (!std.unicode.utf8ValidateSlice(body)) return error.InvalidSkill;
                for (entry.tools, 0..) |enabled, ordinal| {
                    materialized[ordinal] = materialized[ordinal] or enabled;
                    permitted[ordinal] = permitted[ordinal] or (enabled and loaded.active);
                }
            }
            try bindDeclarations(ctx, request, materialized, permitted);
            return selected;
        }
        fn bindDeclarations(
            ctx: registry.ProjectionContext,
            request: P.AdaptiveRequest,
            materialized: [P.declaration_count]bool,
            permitted: [P.declaration_count]bool,
        ) !void {
            var tool_index: usize = 0;
            const declarations = P.allDeclarations().items;
            for (
                materialized,
                permitted,
                request.materialized,
                request.offered,
                0..,
            ) |defined, allowed, claimed, offered, ordinal| {
                if (defined != claimed or (offered and !allowed)) return error.InvalidDeclaration;
                if (defined) {
                    if (tool_index == request.invocation.tools.items.len)
                        return error.InvalidDeclaration;
                    const expected = try contracts.encodeOwned(
                        P.ToolDeclaration,
                        ctx.allocator,
                        declarations[ordinal],
                    );
                    defer ctx.allocator.free(expected);
                    const actual = try contracts.encodeOwned(
                        P.ToolDeclaration,
                        ctx.allocator,
                        request.invocation.tools.items[tool_index],
                    );
                    defer ctx.allocator.free(actual);
                    if (!equal(expected, actual)) return error.InvalidDeclaration;
                    tool_index += 1;
                }
            }
            if (tool_index != request.invocation.tools.items.len) return error.InvalidDeclaration;
        }
    };
}

/// The same native acquisition lifecycle as v5, with separately admitted
/// inference selection and explicit context epochs. No mutable profile or
/// transcript state is retained by this adapter.
pub fn Adapter(comptime P: type) type {
    return struct {
        const A = Admission(P);
        const testing = @import("builtin").is_test;
        pub var normalization_allocator: if (testing) ?std.mem.Allocator else void =
            if (testing) null else {};
        pub const Context = @import("adaptive_context.zig").Projection(P);
        pub const Prepared = P.AdaptivePrepared;
        pub fn declaration() registry.Declaration {
            return .{
                .identity = P.identity,
                .resource_role = "inference",
                .kind = .leaf,
                .inference = true,
                .background = true,
                .payload_schema = struct {
                    fn schema(a: std.mem.Allocator) ![]u8 {
                        return values.schemaBytes(P.AdaptiveRequest, a);
                    }
                }.schema,
                .resume_schema = struct {
                    fn schema(a: std.mem.Allocator) ![]u8 {
                        return values.schemaBytes(P.AdaptiveResult, a);
                    }
                }.schema,
                .capture = .{
                    .prepare = prepare,
                    .reject_preparation = rejectPreparation,
                    .acquire = acquire,
                    .interpret = interpret,
                    .dependencies = dependencies,
                },
            };
        }

        fn dependencies(a: std.mem.Allocator, objects: []const []const u8) ![]registry.Dependency {
            var references: registry.ProjectionReferences = .{ .allocator = a };
            defer references.deinit();
            if (objects.len == 0) return references.finish();
            const Ref = @FieldType(P.AdaptiveContext, "source_capture");
            for (objects[0 .. objects.len - 1]) |bytes| try references.object(
                P.HistoryChunk,
                Ref,
                bytes,
                @import("adaptive_history.zig").identity,
            );
            try references.object(
                P.AdaptiveContext,
                Ref,
                objects[objects.len - 1],
                P.adaptive_context_identity,
            );
            return references.finish();
        }

        pub fn offerGeneral(
            ctx: registry.ProjectionContext,
            bytes: []const u8,
            required: [P.declaration_count]bool,
        ) ![]u8 {
            var request = try contracts.decodeOwned(P.AdaptiveRequest, ctx.allocator, bytes);
            defer request.deinit();
            const policy = try A.policy(ctx.allocator, ctx.profile);
            var catalog = try A.catalog(ctx, policy);
            defer catalog.deinit();
            _ = try A.bind(ctx, policy, request.value, catalog.value);
            for (
                required,
                policy.core_tools,
                policy.permitted_tools,
                0..,
            ) |needed, defined, permitted, i| {
                if (needed and defined and permitted) request.value.offered[i] = true;
            }
            request.value.invocation.selection.maximum_calls = 1;
            return contracts.encodeOwned(P.AdaptiveRequest, ctx.allocator, request.value);
        }

        pub fn prepare(ctx: registry.ProjectionContext, bytes: []const u8) ![]u8 {
            return (try modelResult(ctx, bytes, null)).prepared;
        }

        pub fn projectionRejection(
            err: anyerror,
        ) ?@FieldType(@FieldType(P.Result, "preparation_rejected"), "code") {
            return switch (err) {
                error.StaleConsumer => .stale,
                error.ProjectionUnavailable,
                error.MissingArtifact,
                error.ArtifactUnavailable,
                => .unavailable,
                error.InvalidConsumer,
                error.ConsumerMismatch,
                error.InvalidProjection,
                error.InvalidProjectionSchema,
                error.InvalidSourceSlice,
                error.InvalidReference,
                => .invalid,
                error.Capacity => .oversized,
                else => null,
            };
        }

        pub fn rejectPreparation(
            ctx: registry.ProjectionContext,
            bytes: []const u8,
            err: anyerror,
        ) !?[]u8 {
            const code = projectionRejection(err) orelse return null;
            var request = try contracts.decodeOwned(P.AdaptiveRequest, ctx.allocator, bytes);
            defer request.deinit();
            const research = request.value.plan.research orelse return null;
            return try contracts.encodeOwned(P.AdaptiveResult, ctx.allocator, .{
                .result = .{ .preparation_rejected = .{ .code = code, .view = research.view } },
                .replay = null,
                .replay_status = .unsupported,
                .usage = null,
            });
        }

        const History = @import("adaptive_history.zig").History(P);
        const Replay = struct {
            history_base: ?History.Prefix,
            unchanged_prefix: bool,
            items: []const json.Value,
            origins: []const P.ContextOrigin,
            reasoning_skills: P.ReasoningSkills,
        };
        const Projected = struct {
            prepared: []u8,
            replay: Replay,

            fn copy(self: Projected, a: std.mem.Allocator) !Projected {
                const source = self.replay;
                const items = try a.alloc(json.Value, source.items.len);
                for (items, source.items) |*dst, item| dst.* = try json.copy(a, item);
                const origins = try a.dupe(P.ContextOrigin, source.origins);
                for (origins) |*origin| {
                    origin.reasoning_skills.items = try a.dupe(u64, origin.reasoning_skills.items);
                }
                return .{ .prepared = try a.dupe(u8, self.prepared), .replay = .{
                    .history_base = if (source.history_base) |base| .{
                        .fingerprints = try a.dupe([32]u8, base.fingerprints),
                        .checkpoints = try a.dupe(History.Checkpoint, base.checkpoints),
                    } else null,
                    .unchanged_prefix = source.unchanged_prefix,
                    .items = items,
                    .origins = origins,
                    .reasoning_skills = .{ .items = try a.dupe(
                        u64,
                        source.reasoning_skills.items,
                    ) },
                } };
            }
        };

        fn renderBound(
            ctx: registry.ProjectionContext,
            request: P.AdaptiveRequest,
            policy: A.Policy,
            selected: A.Selected,
            catalog: P.AdaptiveCatalog,
        ) !Projected {
            var projected = try Context.render(ctx, request, policy, selected, catalog);
            const a = ctx.allocator;
            try appendController(ctx, &projected);
            try appendTrial(ctx, &projected);
            var body = try wire.envelope(a, .{
                .route = selected.transport.contract.route,
                .model = selected.transport.model.bytes,
                .effort = selected.transport.effort.bytes,
                .reasoning_mode = @tagName(selected.profile.reasoning_mode),
                .reasoning_context = @tagName(selected.profile.reasoning_context),
                .max_output_tokens = selected.transport.max_output_tokens,
                .input = projected.input,
                .tools = projected.core_tools,
            });
            try appendToolChoice(a, &body, request);
            if (selected.profile.explicit_cache) {
                var cache = json.object();
                try json.put(a, &cache, "mode", json.string("explicit"));
                try json.put(a, &cache, "ttl", json.string("30m"));
                if (selected.profile.cache_diagnostics) {
                    if (projected.prior_response_id) |id|
                        try json.put(a, &cache, "comparison_response_id", json.string(id));
                }
                try json.put(a, &body, "prompt_cache_options", cache);
            }
            const rendered = try json.canonicalOptional(a, body, selected.transport.request_bytes);
            return .{
                .prepared = try contracts.encodeOwned(
                    Prepared,
                    a,
                    .{
                        .version = 2,
                        .request = request,
                        .body = .{ .bytes = rendered },
                        .selected_view = if (projected.selected_view) |view| .{
                            .digest = view.digest,
                            .bytes = view.bytes,
                        } else null,
                    },
                ),
                .replay = .{
                    .history_base = projected.history_base,
                    .unchanged_prefix = projected.unchanged_prefix,
                    .items = projected.history.array.items,
                    .origins = projected.origins.items,
                    .reasoning_skills = projected.reasoning_skills,
                },
            };
        }

        fn appendController(ctx: registry.ProjectionContext, projected: *Context.Rendered) !void {
            const a = ctx.allocator;
            if (ctx.controller) |controller| {
                const overlay = try ctx.object(
                    controller.overlay,
                    std.math.cast(usize, controller.overlay.bytes) orelse return error.Capacity,
                );
                defer a.free(overlay);
                var parsed = try json.parse(a, overlay, .{
                    .bytes = overlay.len,
                    .tokens = overlay.len,
                    .members = overlay.len,
                });
                defer parsed.deinit();
                inline for (.{ .{ "user", "user" }, .{ "control", "developer" } }) |part| {
                    const text = try json.canonical(
                        a,
                        json.get(
                            parsed.value,
                            part[0],
                        ) orelse return error.InvalidControllerBinding,
                    );
                    var message = json.object();
                    try json.put(a, &message, "role", json.string(part[1]));
                    var content: json.Value = .{ .array = .init(a) };
                    var item = json.object();
                    try json.put(a, &item, "type", json.string("input_text"));
                    try json.put(a, &item, "text", json.string(text));
                    try content.array.append(item);
                    try json.put(a, &message, "content", content);
                    try projected.input.array.append(message);
                }
            }
        }

        fn appendTrial(ctx: registry.ProjectionContext, projected: *Context.Rendered) !void {
            const a = ctx.allocator;
            if (ctx.trial) |trial| {
                const bytes = try ctx.object(
                    trial.view,
                    std.math.cast(usize, trial.view.bytes) orelse return error.Capacity,
                );
                defer a.free(bytes);
                var view = try contracts.decodeOwned(contracts.controller.OwnerView, a, bytes);
                defer view.deinit();
                var trial_context = json.object();
                try json.put(a, &trial_context, "role", json.string("isolated_controller_trial"));
                try json.put(
                    a,
                    &trial_context,
                    "authority",
                    json.string(
                        "Root commands are proposals only. This trial cannot adopt a " ++
                            "controller or change the live task.",
                    ),
                );
                try json.put(
                    a,
                    &trial_context,
                    "work",
                    json.string(try a.dupe(u8, &std.fmt.bytesToHex(trial.work, .lower))),
                );
                try json.put(
                    a,
                    &trial_context,
                    "frozen_task_view",
                    try @import("values.zig").toJson(contracts.controller.OwnerView, a, view.value),
                );
                var message = json.object();
                try json.put(a, &message, "role", json.string("developer"));
                try json.put(
                    a,
                    &message,
                    "content",
                    json.string(try json.canonical(a, trial_context)),
                );
                try projected.input.array.append(message);
            }
        }

        fn appendToolChoice(
            a: std.mem.Allocator,
            body: *json.Value,
            request: P.AdaptiveRequest,
        ) !void {
            var allowed: json.Value = .{ .array = .init(a) };
            for (request.offered, P.allDeclarations().items) |offered, tool| if (offered) {
                var item = json.object();
                try json.put(a, &item, "type", json.string("function"));
                try json.put(a, &item, "name", json.string(tool.name.bytes));
                try allowed.array.append(item);
            };
            const selection = request.invocation.selection;
            if (selection.maximum_calls == 0 or allowed.array.items.len == 0) {
                if (selection.minimum_calls != 0) return error.InvalidDeclaration;
                try json.put(a, body, "tool_choice", json.string("none"));
            } else {
                var choice = json.object();
                try json.put(a, &choice, "type", json.string("allowed_tools"));
                try json.put(
                    a,
                    &choice,
                    "mode",
                    json.string(if (selection.minimum_calls == 1) "required" else "auto"),
                );
                try json.put(a, &choice, "tools", allowed);
                try json.put(a, body, "tool_choice", choice);
            }
        }

        pub fn acquire(ctx: registry.Context, bytes: []const u8) !registry.Acquisition {
            ctx.checkCancellation() catch |err| return .{ .definitely_not_sent = err };
            var prepared = contracts.decodeOwned(
                Prepared,
                ctx.allocator,
                bytes,
            ) catch |err| return .{ .definitely_not_sent = err };
            defer prepared.deinit();
            if (prepared.value.version != 2 or !equal(
                &prepared.value.request.policy,
                &storage.digest(ctx.profile),
            )) return .{ .definitely_not_sent = error.IncompatibleProfile };
            const policy = A.policy(
                ctx.allocator,
                ctx.profile,
            ) catch |err| return .{
                .definitely_not_sent = err,
            };
            const contract = wire.read(ctx.allocator, ctx.profile) catch |err|
                return .{ .definitely_not_sent = err };
            const selected = A.selectContract(
                ctx.allocator,
                policy,
                prepared.value.request,
                contract,
            ) catch |err| return .{ .definitely_not_sent = err };
            // Selection is re-admitted under the frozen catalog at acquisition,
            // rather than reading the newest mutable launch configuration.
            const body = json.parseAsset(
                ctx.allocator,
                prepared.value.body.bytes,
                selected.transport.request_bytes orelse prepared.value.body.bytes.len,
            ) catch |err| return .{ .definitely_not_sent = err };
            validatePrepared(body.value, selected, prepared.value.request) catch |err| {
                return .{ .definitely_not_sent = err };
            };
            return responses.acquireSettings(ctx, selected.transport, prepared.value.body.bytes);
        }

        fn validatePrepared(
            body: json.Value,
            selected: A.Selected,
            request: P.AdaptiveRequest,
        ) !void {
            const reasoning = json.get(body, "reasoning") orelse
                return error.InvalidPreparedRequest;
            const maximum = json.get(body, "max_output_tokens");
            const plan = selected.transport.contract.route == .chatgpt_plan_sse;
            if (!jsonTextEquals(body, "model", selected.transport.model.bytes) or
                !jsonTextEquals(reasoning, "effort", selected.transport.effort.bytes))
                return error.InvalidPreparedRequest;
            if (plan) {
                inline for (.{ "mode", "context" }) |key|
                    if (json.get(reasoning, key) != null) return error.InvalidPreparedRequest;
                inline for (.{ "tools", "truncation", "background", "previous_response_id" }) |key|
                    if (json.get(body, key) != null) return error.InvalidPreparedRequest;
            } else if (!jsonTextEquals(
                reasoning,
                "mode",
                @tagName(selected.profile.reasoning_mode),
            ) or !jsonTextEquals(
                reasoning,
                "context",
                @tagName(selected.profile.reasoning_context),
            ) or !jsonTextEquals(body, "truncation", "disabled")) {
                return error.InvalidPreparedRequest;
            }
            if (selected.transport.max_output_tokens) |expected| {
                const actual = maximum orelse return error.InvalidPreparedRequest;
                if (actual != .number_string) return error.InvalidPreparedRequest;
                const tokens = json.numberInteger(
                    u32,
                    actual.number_string,
                ) catch return error.InvalidPreparedRequest;
                if (tokens != expected) return error.InvalidPreparedRequest;
            } else if (maximum != null) return error.InvalidPreparedRequest;
            const input = json.get(body, "input") orelse
                return error.InvalidPreparedRequest;
            const effective = Context.effectiveEffort(
                input,
                request.invocation.parameters.reasoning.?.effort.?,
            ) catch return error.InvalidPreparedRequest;
            if (effective != request.selection.effective_effort)
                return error.InvalidPreparedRequest;
            inline for (.{ "parallel_tool_calls", "store" }) |key| {
                const flag = json.get(body, key) orelse
                    return error.InvalidPreparedRequest;
                if (flag != .bool or flag.bool) return error.InvalidPreparedRequest;
            }
            const stream = json.get(body, "stream") orelse return error.InvalidPreparedRequest;
            if (stream != .bool or stream.bool != plan) return error.InvalidPreparedRequest;
            if (!plan) {
                const background = json.get(body, "background") orelse
                    return error.InvalidPreparedRequest;
                if (background != .bool or background.bool) return error.InvalidPreparedRequest;
            }
        }

        fn jsonTextEquals(value: json.Value, key: []const u8, expected: []const u8) bool {
            const child = json.get(value, key) orelse return false;
            return child == .string and equal(child.string, expected);
        }
        const Usage = @typeInfo(@FieldType(P.AdaptiveResult, "usage")).optional.child;
        const UsageObservation = struct { value: ?Usage, valid: bool };
        fn optionalCount(value: ?json.Value, valid: *bool) ?u64 {
            const item = value orelse return null;
            if (item == .null) return null;
            if (item != .number_string) {
                valid.* = false;
                return null;
            }
            return json.numberInteger(u64, item.number_string) catch {
                valid.* = false;
                return null;
            };
        }
        fn detail(value: json.Value, key: []const u8, name: []const u8, valid: *bool) ?u64 {
            const details = json.get(value, key) orelse return null;
            if (details == .null) return null;
            if (details != .object) {
                valid.* = false;
                return null;
            }
            return optionalCount(json.get(details, name), valid);
        }
        fn usage(body: json.Value) UsageObservation {
            const value = json.get(body, "usage") orelse return .{ .value = null, .valid = true };
            if (value == .null) return .{ .value = null, .valid = true };
            if (value != .object) return .{ .value = null, .valid = false };
            var valid = true;
            const observed: Usage = .{
                .input_tokens = optionalCount(json.get(value, "input_tokens"), &valid),
                .output_tokens = optionalCount(json.get(value, "output_tokens"), &valid),
                .cached_input_tokens = detail(
                    value,
                    "input_tokens_details",
                    "cached_tokens",
                    &valid,
                ),
                .cache_write_tokens = detail(
                    value,
                    "input_tokens_details",
                    "cache_write_tokens",
                    &valid,
                ),
                .reasoning_tokens = detail(
                    value,
                    "output_tokens_details",
                    "reasoning_tokens",
                    &valid,
                ),
            };
            if (observed.input_tokens) |input| {
                const cached = observed.cached_input_tokens orelse 0;
                const written = observed.cache_write_tokens orelse 0;
                if (cached > input or written > input -| cached) valid = false;
            }
            if (observed.output_tokens) |output| if ((observed.reasoning_tokens orelse
                0) > output)
            {
                valid = false;
            };
            return .{ .value = observed, .valid = valid };
        }
        fn encode(
            ctx: registry.ProjectionContext,
            result: P.AdaptiveResult,
            objects: []const []const u8,
        ) !registry.Projection {
            const bytes = try contracts.encodeOwned(P.AdaptiveResult, ctx.allocator, result);
            const tokens = if (result.usage) |available| available.output_tokens else null;
            if (contracts.exceeds(bytes.len, P.representation.maximum_adaptive_reply_bytes)) {
                ctx.allocator.free(bytes);
                return .{ .reply = try contracts.encodeOwned(P.AdaptiveResult, ctx.allocator, .{
                    .result = .{ .unsupported_response = .normalization_limit },
                    .replay = null,
                    .replay_status = .capacity,
                    .usage = result.usage,
                }), .objects = &.{}, .output_tokens = tokens };
            }
            return .{ .reply = bytes, .objects = objects, .output_tokens = tokens };
        }
        fn unsupported(
            ctx: registry.ProjectionContext,
            reason: @FieldType(P.Result, "unsupported_response"),
            observed: ?Usage,
        ) !registry.Projection {
            return encode(ctx, .{
                .result = .{ .unsupported_response = reason },
                .replay = null,
                .replay_status = if (reason == .normalization_limit) .capacity else .unsupported,
                .usage = observed,
            }, &.{});
        }

        pub fn interpret(
            ctx: registry.ProjectionContext,
            request_bytes: []const u8,
            prepared_bytes: []const u8,
            captured: []const u8,
        ) !registry.CaptureVerdict {
            return (try modelResult(ctx, request_bytes, .{
                .prepared = prepared_bytes,
                .raw = captured,
            })).verdict;
        }

        var projection_identity: u8 = 0;

        const Bound = struct {
            request: P.AdaptiveRequest,
            policy: A.Policy,
            selected: A.Selected,
            catalog: P.AdaptiveCatalog,

            fn render(input: Bound, ctx: registry.ProjectionContext) !Projected {
                return renderBound(ctx, input.request, input.policy, input.selected, input.catalog);
            }
        };

        fn modelResult(
            ctx: registry.ProjectionContext,
            bytes: []const u8,
            capture: ?Capture,
        ) !ModelResult {
            const memo = try storage.Store.projectionMemo(ctx);
            const owner = if (memo) |found| found.store else null;
            const retained = if (memo) |found| found.retained else false;
            return project(ctx, bytes, capture, owner, retained);
        }

        fn project(
            ctx: registry.ProjectionContext,
            bytes: []const u8,
            capture: ?Capture,
            owner: ?*storage.Store,
            retained: bool,
        ) !ModelResult {
            const a = ctx.allocator;
            var request = try contracts.decodeOwned(P.AdaptiveRequest, a, bytes);
            defer request.deinit();
            const policy = try A.policy(a, ctx.profile);
            var catalog = try A.catalog(ctx, policy);
            defer catalog.deinit();
            const selected = try A.bind(ctx, policy, request.value, catalog.value);
            const input: Bound = .{
                .request = request.value,
                .policy = policy,
                .selected = selected,
                .catalog = catalog.value,
            };
            const projection = try modelProjection(ctx, bytes, input, owner, retained);
            const projected = projection.value;
            const raw_capture = capture orelse return .{
                .prepared = if (projection.owned) projected.prepared else try a.dupe(
                    u8,
                    projected.prepared,
                ),
            };
            defer if (projection.owned) a.free(projected.prepared);
            if (!equal(projected.prepared, raw_capture.prepared)) return .{ .verdict = .refused };
            var raw = contracts.decodeOwned(responses.Raw, a, raw_capture.raw) catch |err|
                return .{ .verdict = try registry.CaptureVerdict.decodingFailure(err) };
            defer raw.deinit();
            return .{ .verdict = .{ .accepted = try interpretRaw(ctx, .{
                .request = request.value,
                .policy = policy,
                .catalog = catalog.value,
                .selected = selected,
                .projected = projected.replay,
                .prepared = raw_capture.prepared,
                .captured = raw_capture.raw,
            }, raw.value) } };
        }

        const ModelProjection = struct { value: Projected, owned: bool };

        fn modelProjection(
            ctx: registry.ProjectionContext,
            bytes: []const u8,
            input: Bound,
            owner: ?*storage.Store,
            retained: bool,
        ) !ModelProjection {
            const slot: ProjectionCache.Slot = .{
                .task = ctx.task,
                .adapter = &projection_identity,
            };
            const store = owner orelse return .{ .value = try input.render(ctx), .owned = true };
            const key: ProjectionCache.Key = .{
                .binding = Context.projectionBinding(
                    ctx,
                    input.policy.audience.bytes,
                    input.policy.catalog.digest,
                ),
                .request = storage.digest(bytes),
            };
            if (try lookup(store, slot, key, ctx, input, retained)) |saved|
                return .{ .value = saved, .owned = false };
            const projected = try input.render(ctx);
            store.projection_cache.retain(
                store.allocator,
                store.validationStamp(),
                slot,
                key,
                retained,
                projected,
            ) catch |err| switch (err) {
                error.OutOfMemory => return .{ .value = projected, .owned = true },
            };
            return .{ .value = projected, .owned = true };
        }

        fn lookup(
            store: *storage.Store,
            slot: ProjectionCache.Slot,
            key: ProjectionCache.Key,
            ctx: registry.ProjectionContext,
            input: Bound,
            retained: bool,
        ) !?Projected {
            const memo = &store.projection_cache;
            if (memo.entries.getPtr(slot)) |entry| {
                if (store.acceptsValidation(entry.stamp) and std.meta.eql(entry.key, key)) {
                    if (retained and !entry.retained) {
                        if (input.request.plan.prior) |ref| {
                            var reader: History.Reader = .{ .ctx = ctx };
                            defer reader.deinit();
                            const prior = try ctx.objects.context(
                                P,
                                ctx,
                                ref,
                                input.policy.audience.bytes,
                                input.catalog,
                                &reader,
                            );
                            prior.deinit();
                        }
                        entry.retained = true;
                    }
                    if (input.request.plan.research) |selection|
                        try @import("workspace_presentation.zig").recheck(ctx, selection.view);
                    memo.hits +|= 1;
                    memo.touch(entry);
                    const saved: *const Projected = @ptrCast(@alignCast(entry.projected));
                    return saved.*;
                }
            }
            memo.misses +|= 1;
            return null;
        }

        const Interpretation = struct {
            request: P.AdaptiveRequest,
            policy: A.Policy,
            catalog: P.AdaptiveCatalog,
            selected: A.Selected,
            projected: Replay,
            prepared: []const u8,
            captured: []const u8,
        };

        fn interpretRaw(
            ctx: registry.ProjectionContext,
            input: Interpretation,
            raw: responses.Raw,
        ) !registry.Projection {
            if (raw.status >= 200 and raw.status < 300) {
                if (!raw.identity_encoding) return unsupported(ctx, .unsupported_output_item, null);
                if (!std.unicode.utf8ValidateSlice(raw.body.bytes))
                    return unsupported(ctx, .invalid_utf8, null);
                if (contracts.exceeds(raw.body.bytes.len, input.selected.transport.response_bytes))
                    return unsupported(ctx, .normalization_limit, null);
            }
            const decoded = switch (try responses.decodeCapture(
                ctx.allocator,
                input.selected.transport.contract,
                raw,
            )) {
                .valid => |value| value,
                .invalid => |reason| return unsupported(ctx, reason, null),
            };
            if (decoded.failure) |failure| return encode(ctx, .{
                .result = .{ .provider_failure = failure },
                .replay = null,
                .replay_status = .unsupported,
                .usage = if (failure.kind == .http_status) null else usage(decoded.body).value,
            }, &.{});
            if (decoded.unsupported) |reason| return unsupported(
                ctx,
                if (reason == .status) .unsupported_status else .unsupported_output_item,
                usage(decoded.body).value,
            );
            return interpretBody(ctx, input, decoded.body);
        }

        fn interpretBody(
            ctx: registry.ProjectionContext,
            input: Interpretation,
            body: json.Value,
        ) !registry.Projection {
            const observed = usage(body);
            const output = json.get(body, "output").?;
            if (contracts.exceeds(
                output.array.items.len,
                P.representation.maximum_output_items,
            )) return unsupported(ctx, .normalization_limit, observed.value);
            const allocator = if (testing) normalization_allocator else null;
            const normalized = switch (try responses.OutputNormalizer(P).normalizeCapture(
                allocator orelse ctx.allocator,
                input.request.invocation,
                output,
            )) {
                .valid => |value| value,
                .invalid => |reason| return unsupported(ctx, reason, observed.value),
            };
            if (!observed.valid) return unsupported(ctx, .unsupported_output_item, observed.value);
            return completeInterpretation(ctx, input, body, output, normalized, observed.value);
        }

        fn completeInterpretation(
            ctx: registry.ProjectionContext,
            input: Interpretation,
            body: json.Value,
            output: json.Value,
            normalized: P.Result,
            observed: ?Usage,
        ) !registry.Projection {
            const replay = input.projected;
            const count = try std.math.add(usize, replay.items.len, output.array.items.len);
            var history: json.Value = .{ .array = try .initCapacity(ctx.allocator, count) };
            history.array.appendSliceAssumeCapacity(replay.items);
            var origins = try std.ArrayList(P.ContextOrigin).initCapacity(ctx.allocator, count);
            origins.appendSliceAssumeCapacity(replay.origins);
            for (output.array.items) |item| {
                history.array.appendAssumeCapacity(try responses.replayItem(ctx.allocator, item));
                const reasoning_item = jsonTextEquals(item, "type", "reasoning");
                origins.appendAssumeCapacity(.{
                    .watermark = input.request.plan.watermark,
                    .reasoning_skills = if (reasoning_item) replay.reasoning_skills else .{
                        .items = &.{},
                    },
                    .reasoning_tools = if (reasoning_item) input.request.materialized else @splat(
                        false,
                    ),
                });
            }
            var pending = Context.pending(
                ctx.allocator,
                history,
            ) catch |err| switch (err) {
                error.InvalidContext,
                error.InvalidParams,
                error.CallPairMismatch,
                error.MissingCallResult,
                error.UnsupportedResponse,
                => return unsupported(ctx, .unsupported_output_item, observed),
                error.OutOfMemory => return error.OutOfMemory,
            };
            pending.deinit();
            var response_id: ?contracts.Utf8 = null;
            if (json.get(body, "id")) |id| {
                if (id != .string or id.string.len == 0) return unsupported(
                    ctx,
                    .unsupported_output_item,
                    observed,
                );
                response_id = .{ .bytes = id.string };
            }
            return publishInterpretation(
                ctx,
                input,
                history,
                origins.items,
                response_id,
                normalized,
                observed,
            );
        }

        fn publishInterpretation(
            ctx: registry.ProjectionContext,
            input: Interpretation,
            history: json.Value,
            origins: []const P.ContextOrigin,
            response_id: ?contracts.Utf8,
            normalized: P.Result,
            observed: ?Usage,
        ) !registry.Projection {
            const watermark = try std.math.add(u64, input.request.plan.watermark, 1);
            var context: P.AdaptiveContext = undefined;
            context.schema = .{ .bytes = P.adaptive_context_identity };
            context.policy = input.request.policy;
            context.task = ctx.task;
            context.tenant = .{ .bytes = ctx.tenant };
            context.audience = input.policy.audience;
            context.selection = input.request.selection;
            context.top_effort = input.request.invocation.parameters.reasoning.?.effort.?;
            context.plan = input.request.plan;
            context.watermark = watermark;
            context.source_capture = .{
                .digest = storage.digest(input.captured),
                .bytes = input.captured.len,
            };
            context.source_request = .{
                .digest = storage.digest(input.prepared),
                .bytes = input.prepared.len,
            };
            context.response_id = response_id;
            var objects: std.ArrayList([]const u8) = .empty;
            const published = try @import("adaptive_history.zig").History(P).publish(
                ctx,
                input.projected.history_base,
                input.projected.unchanged_prefix,
                history,
                origins,
                input.request.plan,
                input.catalog,
            );
            context.history = published.root;
            try objects.appendSlice(ctx.allocator, published.objects);
            const artifact = try contracts.encodeOwned(P.AdaptiveContext, ctx.allocator, context);
            try objects.append(ctx.allocator, artifact);
            return encode(
                ctx,
                .{
                    .result = normalized,
                    .replay_status = .complete,
                    .usage = observed,
                    .replay = .{
                        .object = .{ .digest = storage.digest(artifact), .bytes = artifact.len },
                        .schema = .{ .bytes = P.adaptive_context_identity },
                        .policy = input.request.policy,
                        .selection = input.request.selection.profile_digest,
                        .task = ctx.task,
                        .tenant = .{ .bytes = ctx.tenant },
                        .audience = input.policy.audience,
                        .epoch = input.request.plan.epoch,
                        .watermark = watermark,
                        .eviction_generation = input.request.plan.eviction_generation,
                    },
                },
                try objects.toOwnedSlice(ctx.allocator),
            );
        }
    };
}

test "projection memo keeps at most capacity entries and evicts the least recently used task" {
    const a = std.testing.allocator;
    const Fixture = struct {
        value: u64,
        fn copy(self: @This(), _: std.mem.Allocator) !@This() {
            return self;
        }
    };
    var adapter: u8 = 0;
    var cache: ProjectionCache = .{};
    defer cache.deinit(a);
    const key: ProjectionCache.Key = .{ .binding = @splat(1), .request = @splat(2) };
    var task: u8 = 0;
    while (task <= ProjectionCache.capacity) : (task += 1) {
        const slot: ProjectionCache.Slot = .{ .task = @splat(task), .adapter = &adapter };
        try cache.retain(a, 7, slot, key, false, Fixture{ .value = task });
        if (task == 0) cache.touch(cache.entries.getPtr(slot).?);
        const first: ProjectionCache.Slot = .{ .task = @splat(0), .adapter = &adapter };
        if (task == 1) cache.touch(cache.entries.getPtr(first).?);
    }
    try std.testing.expectEqual(@as(u32, ProjectionCache.capacity), cache.entries.count());
    try std.testing.expect(cache.entries.contains(.{ .task = @splat(0), .adapter = &adapter }));
    try std.testing.expect(!cache.entries.contains(.{ .task = @splat(1), .adapter = &adapter }));
    var bytes: usize = 0;
    var entries = cache.entries.valueIterator();
    while (entries.next()) |entry| bytes += entry.bytes;
    try std.testing.expectEqual(bytes, cache.retained_bytes);
    const replaced: ProjectionCache.Slot = .{ .task = @splat(0), .adapter = &adapter };
    try cache.retain(a, 7, replaced, key, false, Fixture{ .value = 99 });
    try std.testing.expectEqual(@as(u32, ProjectionCache.capacity), cache.entries.count());
    const saved: *const Fixture = @ptrCast(@alignCast(cache.entries.get(replaced).?.projected));
    try std.testing.expectEqual(@as(u64, 99), saved.value);
}
