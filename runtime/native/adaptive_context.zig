//! Deterministic input projection. Original captures remain immutable; epochs
//! preserve ordered replay while revising only incompatible or evicted material.
const std = @import("std");
const contracts = @import("protean_contracts");
const registry = @import("registry.zig");
const json = @import("json.zig");
const responses = @import("responses.zig");
const storage = @import("store.zig");
const Sha256 = @import("protean_content").Sha256;

/// Process-local semantic facts, owned and retired by Store. Only the pure
/// validator below inserts entries; portable records never encode this cache.
pub const Cache = struct {
    const Key = struct { validator: *const u8, binding: [32]u8, reference: [32]u8 };
    const Entry = struct { root: registry.ObjectReference, epoch: u64, bytes: []u8 };
    entries: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    hits: u64 = 0,
    misses: u64 = 0,
    ancestry_bytes: u64 = 0,
    history_bytes: u64 = 0,
    object_reads: u64 = 0,
    object_bytes: u64 = 0,

    pub fn deinit(self: *Cache, a: std.mem.Allocator) void {
        var values = self.entries.valueIterator();
        while (values.next()) |entry| a.free(entry.bytes);
        self.entries.deinit(a);
        self.* = .{};
    }
};

fn equal(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}
fn same(left: anytype, right: anytype) bool {
    return std.meta.eql(left, right);
}
fn encodedEqual(a: std.mem.Allocator, comptime T: type, left: T, right: T) !bool {
    const lhs = try contracts.encodeOwned(T, a, left);
    defer a.free(lhs);
    const rhs = try contracts.encodeOwned(T, a, right);
    defer a.free(rhs);
    return equal(lhs, rhs);
}
fn field(item: json.Value, key: []const u8) !json.Value {
    return json.get(item, key) orelse error.InvalidContext;
}
fn kind(item: json.Value, expected: []const u8) bool {
    const value = json.get(item, "type") orelse return false;
    return value == .string and equal(value.string, expected);
}
fn list(a: std.mem.Allocator) json.Value {
    return .{ .array = .init(a) };
}
fn only(value: json.Value, keys: []const []const u8) !void {
    if (value != .object) return error.InvalidContext;
    for (value.object.keys()) |key| {
        var allowed = false;
        for (keys) |candidate| allowed = allowed or equal(key, candidate);
        if (!allowed) return error.InvalidContext;
    }
}
fn inputPart(part: json.Value) !void {
    try only(part, &.{ "type", "text", "prompt_cache_breakpoint" });
    if (!kind(part, "input_text")) return error.InvalidContext;
    _ = try json.text(try field(part, "text"));
    if (json.get(part, "prompt_cache_breakpoint")) |marker| {
        try only(marker, &.{"mode"});
        if (!equal(
            try json.text(try field(marker, "mode")),
            "explicit",
        )) return error.InvalidContext;
    }
}
fn read(ctx: registry.ProjectionContext, reference: anytype) ![]u8 {
    if (reference.bytes == 0) return error.InvalidContext;
    const limit = std.math.cast(usize, reference.bytes) orelse return error.Capacity;
    const bytes = try ctx.object(.{ .digest = reference.digest, .bytes = reference.bytes }, limit);
    errdefer ctx.allocator.free(bytes);
    if (bytes.len != reference.bytes or !equal(
        &storage.digest(bytes),
        &reference.digest,
    )) return error.InvalidContext;
    return bytes;
}

pub fn Projection(comptime P: type) type {
    return struct {
        const History = @import("adaptive_history.zig").History(P);
        const Admission = @import("adaptive_responses.zig").Admission(P);
        const Ref = @typeInfo(@FieldType(P.AdaptiveResult, "replay")).optional.child;
        // Address identity is unique to this exact P instantiation, including
        // declaration order and codec meaning. It is never serialized.
        var validator_identity: u8 = 0;
        const Types = ProjectionTypes(P);
        const Validation = Types.Validation;
        const RenderState = Types.RenderState;
        pub const ValidatedContext = opaque {
            pub fn value(self: *const ValidatedContext) P.AdaptiveContext {
                const owned: *const Validation = @ptrCast(@alignCast(self));
                return owned.decoded.value;
            }
            pub fn deinit(self: *ValidatedContext) void {
                const owned: *Validation = @ptrCast(@alignCast(self));
                const a = owned.allocator;
                owned.decoded.deinit();
                a.destroy(owned);
            }
        };
        pub const Rendered = Types.Rendered;

        fn binding(ctx: registry.ProjectionContext, reference: Ref, audience: []const u8) !void {
            if (!equal(reference.schema.bytes, P.adaptive_context_identity) or
                !equal(&reference.policy, &storage.digest(ctx.profile)) or
                !equal(&reference.task, &ctx.task) or
                !equal(reference.tenant.bytes, ctx.tenant) or
                !equal(reference.audience.bytes, audience))
                return error.InvalidContext;
        }

        pub fn open(
            ctx: registry.ProjectionContext,
            reference: Ref,
            audience: []const u8,
        ) !contracts.Decoded(P.AdaptiveContext) {
            try binding(ctx, reference, audience);
            const bytes = try read(ctx, reference.object);
            defer ctx.allocator.free(bytes);
            var decoded = try contracts.decodeOwned(P.AdaptiveContext, ctx.allocator, bytes);
            errdefer decoded.deinit();
            const value = decoded.value;
            if (!equal(value.schema.bytes, reference.schema.bytes) or
                !equal(&value.policy, &reference.policy) or
                !equal(&value.task, &reference.task) or
                !equal(value.tenant.bytes, reference.tenant.bytes) or
                !equal(value.audience.bytes, reference.audience.bytes) or
                !equal(&value.selection.profile_digest, &reference.selection) or
                value.plan.epoch != reference.epoch or
                value.watermark != reference.watermark or
                value.plan.eviction_generation != reference.eviction_generation or
                value.plan.watermark == std.math.maxInt(
                    u64,
                ) or value.watermark != value.plan.watermark + 1) return error.InvalidContext;
            // These reads make loss of audit dependencies an error even when
            // an epoch deliberately does not replay their prompt material.
            const raw = try read(ctx, value.source_capture);
            defer ctx.allocator.free(raw);
            const prepared = try read(ctx, value.source_request);
            defer ctx.allocator.free(prepared);
            // A root cannot select a different catalog, epoch, or profile
            // from the exact request retained as its source evidence.
            var source = try contracts.decodeOwned(P.AdaptivePrepared, ctx.allocator, prepared);
            defer source.deinit();
            const request = source.value.request;
            const frozen = try Admission.policy(ctx.allocator, ctx.profile);
            if (source.value.version != 2 or !equal(&request.policy, &value.policy) or
                !same(request.plan.catalog, frozen.catalog) or
                !try encodedEqual(ctx.allocator, @TypeOf(value.plan), value.plan, request.plan) or
                !try encodedEqual(
                    ctx.allocator,
                    @TypeOf(value.selection),
                    value.selection,
                    request.selection,
                ) or
                request.invocation.parameters.reasoning == null or
                request.invocation.parameters.reasoning.?.effort != value.top_effort)
                return error.InvalidContext;
            _ = try Admission.selectContract(
                ctx.allocator,
                frozen,
                request,
                try @import("responses_contract.zig").read(ctx.allocator, ctx.profile),
            );
            return decoded;
        }
        fn bindingHash(
            ctx: registry.ProjectionContext,
            audience: []const u8,
            catalog_digest: [32]u8,
        ) Sha256 {
            var hash = Sha256.init(.{});
            hash.update(&ctx.task);
            hash.update(&storage.digest(ctx.tenant));
            hash.update(&storage.digest(ctx.profile));
            hash.update(&storage.digest(audience));
            hash.update(&catalog_digest);
            hash.update(&.{
                @intFromBool(ctx.application != null),
                @intFromBool(ctx.controller != null),
                @intFromBool(ctx.trial != null),
            });
            if (ctx.application) |application| hash.update(&application);
            if (ctx.controller) |controller| {
                hash.update(&controller.binding);
                hash.update(&controller.program);
            }
            if (ctx.trial) |trial| {
                hash.update(&trial.work);
                hash.update(&trial.view.digest);
            }
            return hash;
        }

        pub fn projectionBinding(
            ctx: registry.ProjectionContext,
            audience: []const u8,
            catalog_digest: [32]u8,
        ) [32]u8 {
            var hash = bindingHash(ctx, audience, catalog_digest);
            hash.update(&.{@intFromBool(ctx.execution != null)});
            if (ctx.execution) |execution| hash.update(&execution);
            if (ctx.controller) |controller| {
                hash.update(std.mem.asBytes(&controller.epoch));
                hash.update(&controller.overlay.digest);
                hash.update(std.mem.asBytes(&controller.overlay.bytes));
            }
            if (ctx.trial) |trial| hash.update(std.mem.asBytes(&trial.view.bytes));
            return hash.finalResult();
        }

        fn validationKey(
            ctx: registry.ProjectionContext,
            reference: Ref,
            audience: []const u8,
            catalog_digest: [32]u8,
        ) !Cache.Key {
            try binding(ctx, reference, audience);
            const encoded = try contracts.encodeOwned(Ref, ctx.allocator, reference);
            defer ctx.allocator.free(encoded);
            var hash = bindingHash(ctx, audience, catalog_digest);
            return .{
                .validator = &validator_identity,
                .binding = hash.finalResult(),
                .reference = storage.digest(encoded),
            };
        }

        /// The ReadView supplies an owner only after checking its snapshot,
        /// seal, cold retention audit, application and integrity epoch. All
        /// semantic admission lives here; no caller can assert a cached result.
        pub fn validate(
            ctx: registry.ProjectionContext,
            reference: Ref,
            audience: []const u8,
            catalog: P.AdaptiveCatalog,
            reader: *History.Reader,
            owner: ?*storage.Store,
        ) !*ValidatedContext {
            const a = ctx.allocator;
            const catalog_bytes = try contracts.encodeOwned(P.AdaptiveCatalog, a, catalog);
            defer a.free(catalog_bytes);
            const catalog_digest = storage.digest(catalog_bytes);
            const frozen = try Admission.policy(a, ctx.profile);
            if (catalog_bytes.len != frozen.catalog.bytes or !equal(
                &catalog_digest,
                &frozen.catalog.digest,
            ) or
                !equal(audience, frozen.audience.bytes)) return error.InvalidContext;

            var staged: std.ArrayList(Pending) = .empty;
            defer {
                for (staged.items) |entry| a.free(entry.bytes);
                staged.deinit(a);
            }
            var first: ?contracts.Decoded(P.AdaptiveContext) = null;
            errdefer if (first) |*decoded| decoded.deinit();
            var links = std.heap.ArenaAllocator.init(a);
            defer links.deinit();
            try validateAncestry(
                ctx,
                reference,
                audience,
                catalog,
                reader,
                owner,
                catalog_digest,
                &staged,
                &first,
                links.allocator(),
            );
            const result = try a.create(Validation);
            errdefer a.destroy(result);
            if (owner) |store| {
                try reader.checkRetention(store);
                try publishContexts(a, store, staged.items);
            }
            result.* = .{
                .allocator = a,
                .decoded = first.?,
                .root = .{ .digest = reference.object.digest, .bytes = reference.object.bytes },
                .epoch = if (owner) |store| store.integrity_epoch else null,
            };
            return @ptrCast(result);
        }

        const Pending = struct { key: Cache.Key, root: registry.ObjectReference, bytes: []u8 };

        fn cachedContext(current: Ref, key: Cache.Key, owner: ?*storage.Store) !?[]const u8 {
            if (owner) |store| {
                if (store.context_cache.entries.get(key)) |entry| {
                    if (entry.epoch != store.integrity_epoch or
                        entry.root.bytes != current.object.bytes or
                        !equal(
                            &entry.root.digest,
                            &current.object.digest,
                        )) return error.InvalidState;
                    store.context_cache.hits +|= 1;
                    return entry.bytes;
                }
                store.context_cache.misses +|= 1;
            }
            return null;
        }
        fn validateAncestry(
            ctx: registry.ProjectionContext,
            reference: Ref,
            audience: []const u8,
            catalog: P.AdaptiveCatalog,
            reader: *History.Reader,
            owner: ?*storage.Store,
            catalog_digest: [32]u8,
            staged: *std.ArrayList(Pending),
            first: *?contracts.Decoded(P.AdaptiveContext),
            links: std.mem.Allocator,
        ) !void {
            const a = ctx.allocator;
            var cursor: ?Ref = reference;
            while (cursor) |current| {
                const key = try validationKey(ctx, current, audience, catalog_digest);
                if (try cachedContext(current, key, owner)) |bytes| {
                    if (first.* == null) first.* = try contracts.decodeOwned(
                        P.AdaptiveContext,
                        a,
                        bytes,
                    );
                    break;
                }
                var decoded = try open(ctx, current, audience);
                var transferred = false;
                defer if (!transferred) decoded.deinit();
                const value = decoded.value;
                try reader.validate(value.history, value.plan, catalog);
                if (owner) |store| try stageContext(ctx, current, key, value, store, staged);
                cursor = value.plan.prior;
                if (cursor) |*parent| {
                    if (parent.watermark != value.plan.watermark) return error.InvalidContext;
                    // Ancestor decoders are released as we walk, so own the
                    // incoming reference's variable fields for the next step.
                    parent.schema.bytes = try links.dupe(u8, parent.schema.bytes);
                    parent.tenant.bytes = try links.dupe(u8, parent.tenant.bytes);
                    parent.audience.bytes = try links.dupe(u8, parent.audience.bytes);
                }
                if (first.* == null) {
                    first.* = decoded;
                    transferred = true;
                }
            }
        }
        fn stageContext(
            ctx: registry.ProjectionContext,
            current: Ref,
            key: Cache.Key,
            value: P.AdaptiveContext,
            store: *storage.Store,
            staged: *std.ArrayList(Pending),
        ) !void {
            const a = ctx.allocator;
            store.context_cache.ancestry_bytes +|= current.object.bytes +|
                value.source_capture.bytes +| value.source_request.bytes;
            try store.checkDependencies(
                P.AdaptiveContext,
                @TypeOf(current.object),
                .{ .digest = current.object.digest, .bytes = current.object.bytes },
                value,
            );
            const bytes = try contracts.encodeOwned(P.AdaptiveContext, a, value);
            errdefer a.free(bytes);
            try staged.append(a, .{
                .key = key,
                .root = .{ .digest = current.object.digest, .bytes = current.object.bytes },
                .bytes = bytes,
            });
        }
        fn publishContexts(
            a: std.mem.Allocator,
            store: *storage.Store,
            staged: []const Pending,
        ) !void {
            // Prepare every allocation before publishing any new fact.
            // Failure preserves pre-existing ancestor entries and leaves
            // no reusable partial verification of this chain.
            var owned: std.ArrayList(Pending) = .empty;
            defer owned.deinit(a);
            errdefer for (owned.items) |entry| store.allocator.free(entry.bytes);
            for (staged) |entry| {
                const bytes = try store.allocator.dupe(u8, entry.bytes);
                errdefer store.allocator.free(bytes);
                try owned.append(a, .{ .key = entry.key, .root = entry.root, .bytes = bytes });
            }
            try store.context_cache.entries.ensureUnusedCapacity(
                store.allocator,
                std.math.cast(u32, owned.items.len) orelse return error.Capacity,
            );
            for (owned.items) |entry| store.context_cache.entries.putAssumeCapacityNoClobber(
                entry.key,
                .{ .root = entry.root, .epoch = store.integrity_epoch, .bytes = entry.bytes },
            );
        }
        fn tool(a: std.mem.Allocator, declaration: P.ToolDeclaration) !json.Value {
            var item = json.object();
            try json.put(a, &item, "type", json.string("function"));
            try json.put(a, &item, "name", json.string(declaration.name.bytes));
            try json.put(a, &item, "description", json.string(declaration.description.bytes));
            try json.put(
                a,
                &item,
                "parameters",
                try json.parseInto(a, declaration.input_schema_json.bytes, .{}),
            );
            try json.put(a, &item, "strict", .{ .bool = true });
            return item;
        }
        fn message(
            a: std.mem.Allocator,
            role: []const u8,
            text: []const u8,
            marked: bool,
        ) !json.Value {
            var part = json.object();
            try json.put(a, &part, "type", json.string("input_text"));
            try json.put(a, &part, "text", json.string(text));
            if (marked) {
                var marker = json.object();
                try json.put(a, &marker, "mode", json.string("explicit"));
                try json.put(a, &part, "prompt_cache_breakpoint", marker);
            }
            var content = list(a);
            try content.array.append(part);
            var item = json.object();
            try json.put(a, &item, "role", json.string(role));
            try json.put(a, &item, "content", content);
            return item;
        }
        fn sameSkill(left: anytype, right: anytype) bool {
            return equal(left.skill_id.bytes, right.skill_id.bytes) and
                equal(left.version.bytes, right.version.bytes) and
                same(left.resource, right.resource) and
                left.residency == right.residency and
                left.introduced_at == right.introduced_at;
        }
        fn excluded(prior: P.AdaptiveContext, request: P.AdaptiveRequest) bool {
            for (prior.plan.skills.items) |old| {
                var retained = false;
                for (request.plan.skills.items) |current| if (sameSkill(old, current)) {
                    retained = !(old.residency == .transient and old.active and !current.active);
                };
                if (!retained) return true;
            }
            return false;
        }

        /// Check call/result pairing independently of normalization. Call IDs
        /// scope an unsettled exchange; an ID reused after settlement is not an
        /// idempotency key for a later acquired response.
        /// Incremental grammar validation retains only unresolved call IDs.
        /// It owns those IDs so chunk parsers can release each item immediately.
        pub const Sequence = SequenceFor(P);

        pub fn pending(a: std.mem.Allocator, items: json.Value) !Sequence {
            if (items != .array) return error.InvalidContext;
            var sequence = Sequence.init(a);
            errdefer sequence.deinit();
            for (items.array.items) |item| try sequence.push(item);
            return sequence;
        }

        /// Origin is an explicit owner claim. Text equality can verify that
        /// claim, but never creates it for an ordinary acquired message.
        pub fn eventOrigin(
            a: std.mem.Allocator,
            item: json.Value,
            origin: P.ContextOrigin,
            plan: @FieldType(P.AdaptiveRequest, "plan"),
            catalog: P.AdaptiveCatalog,
        ) !void {
            const reasoning = kind(item, "reasoning");
            if (!reasoning) {
                if (origin.reasoning_skills.items.len != 0) return error.InvalidContext;
                for (origin.reasoning_tools) |seen| if (seen) return error.InvalidContext;
            }
            try residentOrigin(item, origin, plan, catalog);
            try reasoningOrigin(origin, plan, catalog);
            if (kind(item, "additional_tools")) try toolsOrigin(a, item, plan, catalog);
        }

        fn residentOrigin(
            item: json.Value,
            origin: P.ContextOrigin,
            plan: @FieldType(P.AdaptiveRequest, "plan"),
            catalog: P.AdaptiveCatalog,
        ) !void {
            if (origin.resident_skill) |index| {
                if (index >= catalog.skills.items.len or json.get(item, "type") != null or
                    !equal(
                        try json.text(try field(item, "role")),
                        "developer",
                    )) return error.InvalidContext;
                const skill = catalog.skills.items[@intCast(index)];
                var admitted = false;
                for (plan.skills.items) |loaded| {
                    if (loaded.residency == .resident and
                        loaded.introduced_at == origin.watermark and
                        equal(loaded.skill_id.bytes, skill.id.bytes) and
                        equal(loaded.version.bytes, skill.version.bytes) and
                        same(loaded.resource, skill.instructions)) admitted = true;
                }
                if (!admitted) return error.InvalidContext;
                const content = try field(item, "content");
                if (content != .array or content.array.items.len != 1) return error.InvalidContext;
                try inputPart(content.array.items[0]);
                const text = try json.text(try field(content.array.items[0], "text"));
                if (text.len != skill.instructions.bytes or !equal(
                    &storage.digest(text),
                    &skill.instructions.digest,
                )) return error.InvalidContext;
            }
        }

        fn reasoningOrigin(
            origin: P.ContextOrigin,
            plan: @FieldType(P.AdaptiveRequest, "plan"),
            catalog: P.AdaptiveCatalog,
        ) !void {
            for (origin.reasoning_skills.items) |index| {
                if (index >= catalog.skills.items.len) return error.InvalidContext;
                const skill = catalog.skills.items[@intCast(index)];
                var exposed = false;
                for (plan.skills.items) |loaded| {
                    if ((loaded.residency == .resident or
                        loaded.active) and
                        loaded.introduced_at <= origin.watermark and
                        equal(loaded.skill_id.bytes, skill.id.bytes) and
                        equal(loaded.version.bytes, skill.version.bytes) and
                        same(loaded.resource, skill.instructions)) exposed = true;
                }
                if (!exposed) return error.InvalidContext;
            }
        }

        fn toolsOrigin(
            a: std.mem.Allocator,
            item: json.Value,
            plan: @FieldType(P.AdaptiveRequest, "plan"),
            catalog: P.AdaptiveCatalog,
        ) !void {
            const definitions = try field(item, "tools");
            if (definitions != .array) return error.InvalidContext;
            var seen: [P.declaration_count]bool = @splat(false);
            for (definitions.array.items) |definition| {
                const index = try ordinal(try json.text(try field(definition, "name")));
                if (seen[index]) return error.InvalidContext;
                seen[index] = true;
                var materialized = false;
                for (plan.skills.items) |loaded| for (catalog.skills.items) |skill| {
                    if (skill.tools[index] and equal(loaded.skill_id.bytes, skill.id.bytes) and
                        equal(loaded.version.bytes, skill.version.bytes) and same(
                        loaded.resource,
                        skill.instructions,
                    )) materialized = true;
                };
                if (!materialized) return error.InvalidContext;
                const expected = try json.canonical(
                    a,
                    try tool(a, P.allDeclarations().items[index]),
                );
                defer a.free(expected);
                const actual = try json.canonical(a, definition);
                defer a.free(actual);
                if (!equal(expected, actual)) return error.InvalidContext;
            }
        }

        fn ordinal(name: []const u8) !usize {
            return declarationOrdinal(name) orelse error.InvalidContext;
        }

        fn declarationOrdinal(name: []const u8) ?usize {
            for (P.allDeclarations().items, 0..) |declaration, index| if (equal(
                name,
                declaration.name.bytes,
            )) return index;
            return null;
        }

        fn fillOrigins(
            a: std.mem.Allocator,
            origins: *std.ArrayList(P.ContextOrigin),
            count: usize,
            watermark: u64,
        ) !void {
            while (origins.items.len < count) try origins.append(a, .{ .watermark = watermark });
        }

        pub fn effectiveEffort(
            input: json.Value,
            top: @FieldType(@FieldType(P.AdaptiveRequest, "selection"), "effective_effort"),
        ) !@TypeOf(top) {
            if (input != .array) return error.InvalidContext;
            var effective = top;
            for (input.array.items) |item| if (kind(item, "configuration_update")) {
                effective = std.meta.stringToEnum(
                    @TypeOf(top),
                    try json.text(try field(try field(item, "reasoning"), "effort")),
                ) orelse return error.InvalidContext;
            };
            return effective;
        }

        fn stripMarker(item: *json.Value) void {
            const key: []const u8 = if (kind(
                item.*,
                "function_call_output",
            )) "output" else "content";
            if (item.object.getPtr(key)) |parts| if (parts.* == .array) {
                for (parts.array.items) |*part| if (part.* == .object) {
                    _ = part.object.swapRemove("prompt_cache_breakpoint");
                };
            };
        }

        fn revise(
            ctx: registry.ProjectionContext,
            history: *json.Value,
            origins: *std.ArrayList(P.ContextOrigin),
            old: P.AdaptiveContext,
            request: P.AdaptiveRequest,
            catalog: P.AdaptiveCatalog,
            explicit_cache: bool,
            changed_view: bool,
        ) !void {
            const a = ctx.allocator;
            const changed_profile = !equal(
                &old.selection.profile_digest,
                &request.selection.profile_digest,
            );
            const removed_skills = try a.alloc(bool, catalog.skills.items.len);
            @memset(removed_skills, false);
            for (old.plan.skills.items) |skill| {
                var retained = false;
                for (request.plan.skills.items) |next| if (sameSkill(skill, next)) {
                    retained = !(skill.residency == .transient and skill.active and !next.active);
                };
                if (!retained) for (catalog.skills.items, 0..) |entry, index| {
                    if (equal(entry.id.bytes, skill.skill_id.bytes)) removed_skills[index] = true;
                };
            }
            var kept = list(a);
            var kept_origins: std.ArrayList(P.ContextOrigin) = .empty;
            var changed = false;
            for (history.array.items, origins.items) |value, origin| {
                var item = value;
                var retain = try retainEvent(
                    item,
                    origin,
                    request,
                    catalog,
                    removed_skills,
                    changed_profile,
                    changed_view,
                );
                if (kind(item, "additional_tools")) {
                    try reviseTools(a, &item, request, &changed, &retain);
                }
                if (!retain) {
                    changed = true;
                    continue;
                }
                // After a necessary edit, old suffix breakpoints describe new
                // prefixes. Keep eligible markers before the edit and select
                // one current suffix boundary below instead of rewriting all.
                if (changed or !explicit_cache) stripMarker(&item);
                try kept.array.append(item);
                try kept_origins.append(a, origin);
            }
            history.* = kept;
            origins.* = kept_origins;
        }

        fn retainEvent(
            item: json.Value,
            origin: P.ContextOrigin,
            request: P.AdaptiveRequest,
            catalog: P.AdaptiveCatalog,
            removed_skills: []const bool,
            changed_profile: bool,
            changed_view: bool,
        ) !bool {
            var retain = true;
            if (origin.resident_skill) |index| {
                if (index >= catalog.skills.items.len) return error.InvalidContext;
                retain = false;
                for (request.plan.skills.items) |skill| if (skill.residency == .resident and
                    equal(
                        skill.skill_id.bytes,
                        catalog.skills.items[index].id.bytes,
                    ) and skill.introduced_at == origin.watermark)
                {
                    retain = true;
                };
            }
            var removed_definition = false;
            for (origin.reasoning_tools, request.materialized) |seen, defined| {
                removed_definition = removed_definition or (seen and !defined);
            }
            var removed_reasoning_skill = false;
            for (origin.reasoning_skills.items) |index| {
                if (index >= removed_skills.len) return error.InvalidContext;
                removed_reasoning_skill = removed_reasoning_skill or removed_skills[
                    @intCast(index)
                ];
            }
            if (kind(item, "reasoning") and
                (changed_view or changed_profile or
                    removed_reasoning_skill or
                    removed_definition)) retain = false;
            if (kind(item, "configuration_update") and changed_profile) retain = false;
            return retain;
        }

        fn reviseTools(
            a: std.mem.Allocator,
            item: *json.Value,
            request: P.AdaptiveRequest,
            changed: *bool,
            retain: *bool,
        ) !void {
            const original = try field(item.*, "tools");
            var tools = list(a);
            for (original.array.items) |definition| if (request.materialized[
                try ordinal(try json.text(try field(definition, "name")))
            ]) {
                try tools.array.append(definition);
            };
            if (tools.array.items.len != original.array.items.len) {
                changed.* = true;
                if (tools.array.items.len == 0) retain.* = false else try json.put(
                    a,
                    item,
                    "tools",
                    tools,
                );
            }
        }

        fn selectResearch(
            a: std.mem.Allocator,
            history: *json.Value,
            origins: *std.ArrayList(P.ContextOrigin),
            selection: @typeInfo(
                @FieldType(@FieldType(P.AdaptiveRequest, "plan"), "research"),
            ).optional.child,
            protected_controller: bool,
        ) !void {
            const selected_at = selection.selected_at;
            var calls: std.StringHashMap(bool) = .init(a);
            defer calls.deinit();
            var kept = list(a);
            var kept_origins: std.ArrayList(P.ContextOrigin) = .empty;
            for (history.array.items, origins.items) |value, origin| {
                var item = value;
                var retain = true;
                if (kind(item, "function_call")) {
                    const name = try json.text(try field(item, "name"));
                    var control = if (protected_controller) false else if (declarationOrdinal(
                        name,
                    )) |index| P.retained_control_calls[index] else false;
                    for (selection.retained_calls.items) |retained| if (equal(
                        name,
                        retained.bytes,
                    )) {
                        control = true;
                        break;
                    };
                    retain = control or origin.watermark >= selected_at - 1;
                    const id = try json.text(try field(item, "call_id"));
                    if (calls.contains(id)) return error.CallPairMismatch;
                    try calls.put(id, retain);
                } else if (kind(item, "function_call_output")) {
                    const pair = calls.fetchRemove(
                        try json.text(try field(item, "call_id")),
                    ) orelse return error.CallPairMismatch;
                    retain = pair.value;
                } else if (json.get(item, "role")) |role| {
                    if (equal(
                        try json.text(role),
                        "assistant",
                    )) retain = origin.watermark >= selected_at - 1;
                }
                if (!retain) continue;
                stripMarker(&item);
                try kept.array.append(item);
                try kept_origins.append(a, origin);
            }
            if (calls.count() != 0) return error.MissingCallResult;
            history.* = kept;
            origins.* = kept_origins;
        }

        pub fn render(
            ctx: registry.ProjectionContext,
            request: P.AdaptiveRequest,
            frozen: P.AdaptivePolicy,
            selected: Admission.Selected,
            catalog: P.AdaptiveCatalog,
        ) !Rendered {
            const a = ctx.allocator;
            var state: RenderState = .{ .history = list(a) };
            var reader: History.Reader = .{ .ctx = ctx };
            defer reader.deinit();
            var previous: ?*ValidatedContext = null;
            defer if (previous) |saved| saved.deinit();
            if (request.plan.prior) |ref| {
                previous = try ctx.objects.context(
                    P,
                    ctx,
                    ref,
                    frozen.audience.bytes,
                    catalog,
                    &reader,
                );
                try loadPrevious(
                    ctx,
                    request,
                    selected,
                    catalog,
                    &reader,
                    previous.?.value(),
                    &state,
                );
            } else {
                if (request.plan.epoch != 0 or request.plan.watermark != 0 or
                    request.plan.eviction_generation != 0 or request.plan.reason != .initial)
                    return error.InvalidContext;
                if (request.plan.research) |first|
                    if (first.selected_at != 0) return error.InvalidContext;
                try settle(a, &state.history, request, selected.profile.explicit_cache);
                try fillOrigins(a, &state.origins, state.history.array.items.len, 0);
            }
            try appendCurrent(a, request, selected, previous, &state);
            const core = try renderTools(ctx, request, frozen, selected, catalog, &state);
            if (selected.profile.explicit_cache) try markLatest(a, &state.history, state.new_start);
            const maximum = selected.transport.request_bytes;
            const presentation = try renderSelection(ctx, request, maximum, &state);
            const input = try renderInput(
                ctx,
                request,
                state.history,
                state.origins.items,
                presentation.text,
            );
            const reasoning_skills = try exposedSkills(a, request, catalog, state.origins.items);
            return .{
                .history_base = state.history_base,
                .unchanged_prefix = state.same_epoch,
                .history = state.history,
                .origins = state.origins,
                .reasoning_skills = reasoning_skills,
                .input = input,
                .core_tools = core,
                .prior_response_id = try priorResponseId(a, state.same_profile, previous),
                .prior_request = if (previous) |saved| saved.value().source_request else null,
                .selected_view = presentation.view,
            };
        }

        fn renderSelection(
            ctx: registry.ProjectionContext,
            request: P.AdaptiveRequest,
            maximum: ?u32,
            rendered: *const RenderState,
        ) !@import("workspace_presentation.zig").Rendered {
            const selection = request.plan.research orelse return .{};
            return @import("workspace_presentation.zig").render(ctx, selection.view, .{
                .controller = .{
                    .protected_identity = try @import("adaptive_consumer.zig").Protection(P)
                        .boundIdentity(
                        ctx.allocator,
                        request,
                        rendered.history.array.items,
                        rendered.origins.items,
                    ),
                    .model_profile = request.selection.profile_digest,
                    .initial = request.plan.prior == null,
                },
            }, if (maximum) |limit| @as(u64, limit) else null);
        }

        fn priorResponseId(
            a: std.mem.Allocator,
            same_profile: bool,
            previous: ?*ValidatedContext,
        ) !?[]const u8 {
            if (same_profile) {
                if (previous.?.value().response_id) |id| return try a.dupe(u8, id.bytes);
            }
            return null;
        }

        fn loadPrevious(
            ctx: registry.ProjectionContext,
            request: P.AdaptiveRequest,
            selected: Admission.Selected,
            catalog: P.AdaptiveCatalog,
            reader: *History.Reader,
            old: P.AdaptiveContext,
            state: *RenderState,
        ) !void {
            const a = ctx.allocator;
            if (request.plan.watermark != old.watermark or
                request.selection.control_revision < old.selection.control_revision)
                return error.InvalidContext;
            state.same_epoch = request.plan.epoch == old.plan.epoch;
            state.same_profile = equal(
                &request.selection.profile_digest,
                &old.selection.profile_digest,
            );
            const changed_view = try priorTransition(
                a,
                old,
                request,
                state.same_epoch,
                state.same_profile,
            );
            const loaded = try reader.load(old.history, old.plan, catalog);
            state.history_base = loaded.prefix();
            state.history = loaded.items;
            state.origins = loaded.origins;
            state.new_start = state.history.array.items.len;
            try settle(a, &state.history, request, selected.profile.explicit_cache);
            try fillOrigins(
                a,
                &state.origins,
                state.history.array.items.len,
                request.plan.watermark,
            );
            if (!state.same_epoch) {
                if (changed_view and request.plan.research != null) try selectResearch(
                    a,
                    &state.history,
                    &state.origins,
                    request.plan.research.?,
                    ctx.controller != null,
                );
                try revise(
                    ctx,
                    &state.history,
                    &state.origins,
                    old,
                    request,
                    catalog,
                    selected.profile.explicit_cache,
                    changed_view,
                );
                state.new_start = 0;
                while (state.new_start < state.origins.items.len and
                    state.origins.items[state.new_start].watermark < request.plan.watermark)
                {
                    state.new_start += 1;
                }
            }
        }

        fn priorTransition(
            a: std.mem.Allocator,
            old: P.AdaptiveContext,
            request: P.AdaptiveRequest,
            same_epoch: bool,
            same_profile: bool,
        ) !bool {
            const removing = excluded(old, request);
            const changed_view = !try encodedEqual(
                a,
                @TypeOf(request.plan.research),
                old.plan.research,
                request.plan.research,
            );
            if (request.plan.reason == .projection_recovery and request.plan.research != null)
                return error.InvalidContext;
            if (changed_view) {
                if (request.plan.research == null) {
                    if (same_epoch or (request.plan.reason != .view_change and
                        request.plan.reason != .projection_recovery))
                        return error.InvalidContext;
                } else try validateResearchTransition(request, same_epoch);
            } else if (!same_epoch and
                request.plan.reason == .view_change)
                return error.InvalidContext;
            return validatePriorEpoch(
                old,
                request,
                same_epoch,
                same_profile,
                removing,
                changed_view,
            );
        }

        fn validateResearchTransition(request: P.AdaptiveRequest, same_epoch: bool) !void {
            const selection = request.plan.research orelse return error.InvalidContext;
            if (same_epoch or
                request.plan.reason != .view_change or
                selection.selected_at != request.plan.watermark or
                selection.selected_at == 0 or
                selection.view.kind != .view or
                selection.view.id.bytes.len != 64)
                return error.InvalidContext;
            var identity: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(
                &identity,
                selection.view.id.bytes,
            ) catch return error.InvalidContext;
        }

        fn validatePriorEpoch(
            old: P.AdaptiveContext,
            request: P.AdaptiveRequest,
            same_epoch: bool,
            same_profile: bool,
            removing: bool,
            changed_view: bool,
        ) !bool {
            if (same_epoch) {
                if (removing or
                    request.plan.eviction_generation != old.plan.eviction_generation or
                    !same_profile or
                    request.invocation.parameters.reasoning.?.effort.? != old.top_effort or
                    request.plan.reason != old.plan.reason) return error.InvalidContext;
            } else {
                if (request.plan.epoch != try std.math.add(u64, old.plan.epoch, 1) or
                    request.plan.eviction_generation != try std.math.add(
                        u64,
                        old.plan.eviction_generation,
                        @intFromBool(removing),
                    )) return error.InvalidContext;
                if (same_profile and
                    request.plan.reason == .eviction and
                    request.invocation.parameters.reasoning.?.effort.? != old.top_effort)
                    return error.InvalidContext;
            }
            return changed_view;
        }

        fn appendCurrent(
            a: std.mem.Allocator,
            request: P.AdaptiveRequest,
            selected: Admission.Selected,
            previous: ?*ValidatedContext,
            state: *RenderState,
        ) !void {
            if (state.same_epoch and
                request.selection.effective_effort != previous.?.value().selection.effective_effort)
            {
                if (!selected.profile.effort_update) return error.IncompatibleProfile;
                if (state.history.array.items.len != 0 and kind(
                    state.history.array.items[state.history.array.items.len - 1],
                    "configuration_update",
                )) return error.InvalidContext;
                var update = json.object();
                var reasoning = json.object();
                try json.put(
                    a,
                    &reasoning,
                    "effort",
                    json.string(@tagName(request.selection.effective_effort)),
                );
                try json.put(a, &update, "type", json.string("configuration_update"));
                try json.put(a, &update, "reasoning", reasoning);
                try state.history.array.append(update);
            }
            const effective = try effectiveEffort(
                state.history,
                request.invocation.parameters.reasoning.?.effort.?,
            );
            if (effective != request.selection.effective_effort) return error.IncompatibleProfile;
            for (request.invocation.messages.items, 0..) |item, index| {
                try state.history.array.append(try message(
                    a,
                    @tagName(item.role),
                    item.content.bytes,
                    selected.profile.explicit_cache and previous == null and index == 0,
                ));
            }
            try fillOrigins(
                a,
                &state.origins,
                state.history.array.items.len,
                request.plan.watermark,
            );
        }

        fn renderTools(
            ctx: registry.ProjectionContext,
            request: P.AdaptiveRequest,
            frozen: P.AdaptivePolicy,
            selected: Admission.Selected,
            catalog: P.AdaptiveCatalog,
            state: *RenderState,
        ) !json.Value {
            const a = ctx.allocator;
            var defined = frozen.core_tools;
            var core = list(a);
            for (frozen.core_tools, P.allDeclarations().items) |enabled, declaration| {
                if (enabled) try core.array.append(try tool(a, declaration));
            }
            for (state.history.array.items) |item| if (kind(item, "additional_tools")) {
                if (!selected.profile.additional_tools) return error.IncompatibleProfile;
                for ((try field(item, "tools")).array.items) |definition| defined[
                    try ordinal(try json.text(try field(definition, "name")))
                ] = true;
            };
            try appendSkills(ctx, request, selected, catalog, state, &defined);
            return core;
        }

        fn appendSkills(
            ctx: registry.ProjectionContext,
            request: P.AdaptiveRequest,
            selected: Admission.Selected,
            catalog: P.AdaptiveCatalog,
            state: *RenderState,
            defined: *[P.declaration_count]bool,
        ) !void {
            const a = ctx.allocator;
            for (request.plan.skills.items) |loaded| {
                var index: ?u64 = null;
                for (catalog.skills.items, 0..) |entry, i| if (equal(
                    loaded.skill_id.bytes,
                    entry.id.bytes,
                )) {
                    index = @intCast(i);
                };
                const skill_index = index orelse return error.InvalidContext;
                var additions = list(a);
                for (catalog.skills.items[skill_index].tools, 0..) |enabled, i| {
                    if (enabled and !defined[i]) try additions.array.append(
                        try tool(a, P.allDeclarations().items[i]),
                    );
                    defined[i] = defined[i] or enabled;
                }
                if (additions.array.items.len != 0) {
                    if (!selected.profile.additional_tools) return error.IncompatibleProfile;
                    var addition = json.object();
                    try json.put(a, &addition, "type", json.string("additional_tools"));
                    try json.put(a, &addition, "role", json.string("developer"));
                    try json.put(a, &addition, "tools", additions);
                    try state.history.array.append(addition);
                    try fillOrigins(
                        a,
                        &state.origins,
                        state.history.array.items.len,
                        request.plan.watermark,
                    );
                }
                var retained = false;
                for (state.origins.items) |origin| if (origin.resident_skill == skill_index and
                    origin.watermark == loaded.introduced_at)
                {
                    retained = true;
                };
                if (loaded.residency == .resident and !retained) {
                    const body = try read(ctx, loaded.resource);
                    try state.history.array.append(try message(a, "developer", body, false));
                    try state.origins.append(a, .{
                        .watermark = loaded.introduced_at,
                        .resident_skill = skill_index,
                    });
                }
            }
        }

        fn renderInput(
            ctx: registry.ProjectionContext,
            request: P.AdaptiveRequest,
            history: json.Value,
            origins: []const P.ContextOrigin,
            presentation: ?[]const u8,
        ) !json.Value {
            const a = ctx.allocator;
            var input = list(a);
            var inserted = presentation == null;
            var calls: usize = 0;
            const selected_at = if (request.plan.research) |selection| selection.selected_at else 0;
            for (history.array.items, origins) |item, origin| {
                if (!inserted and calls == 0 and origin.watermark >= selected_at -| 1) {
                    try input.array.append(try message(a, "user", presentation.?, false));
                    inserted = true;
                }
                try input.array.append(item);
                if (kind(item, "function_call")) calls = try std.math.add(usize, calls, 1);
                if (kind(item, "function_call_output")) {
                    if (calls == 0) return error.CallPairMismatch;
                    calls -= 1;
                }
            }
            if (calls != 0) return error.MissingCallResult;
            if (!inserted) try input.array.append(try message(a, "user", presentation.?, false));
            for (request.plan.skills.items) |loaded| if (loaded.residency == .transient and
                loaded.active)
            {
                const body = try read(ctx, loaded.resource);
                try input.array.append(try message(a, "developer", body, false));
            };
            return input;
        }

        fn exposedSkills(
            a: std.mem.Allocator,
            request: P.AdaptiveRequest,
            catalog: P.AdaptiveCatalog,
            origins: []const P.ContextOrigin,
        ) !P.ReasoningSkills {
            const exposed = try a.alloc(bool, catalog.skills.items.len);
            @memset(exposed, false);
            for (origins) |origin| for (origin.reasoning_skills.items) |index| {
                if (index >= exposed.len) return error.InvalidContext;
                exposed[@intCast(index)] = true;
            };
            for (request.plan.skills.items) |loaded| if (loaded.residency == .resident or
                loaded.active)
            {
                for (catalog.skills.items, 0..) |entry, index| if (equal(
                    entry.id.bytes,
                    loaded.skill_id.bytes,
                )) {
                    exposed[index] = true;
                };
            };
            var observed_skills: std.ArrayList(u64) = .empty;
            for (exposed, 0..) |seen, index| if (seen) try observed_skills.append(
                a,
                @intCast(index),
            );
            const reasoning_skills: P.ReasoningSkills = .{ .items = observed_skills.items };
            return reasoning_skills;
        }

        fn markLatest(a: std.mem.Allocator, history: *json.Value, start: usize) !void {
            var index = history.array.items.len;
            while (index > start) {
                index -= 1;
                const item = &history.array.items[index];
                if (item.* != .object) return error.InvalidContext;
                const key: []const u8 = if (kind(
                    item.*,
                    "function_call_output",
                )) "output" else if (json.get(
                    item.*,
                    "type",
                ) == null) "content" else continue;
                const parts = item.object.getPtr(key) orelse continue;
                if (parts.* != .array or parts.array.items.len == 0) continue;
                const part = &parts.array.items[parts.array.items.len - 1];
                if (!kind(part.*, "input_text")) continue;
                var marker = json.object();
                try json.put(a, &marker, "mode", json.string("explicit"));
                try json.put(a, part, "prompt_cache_breakpoint", marker);
                return;
            }
        }

        fn settle(
            a: std.mem.Allocator,
            history: *json.Value,
            request: P.AdaptiveRequest,
            explicit_cache: bool,
        ) !void {
            var calls = try pending(a, history.*);
            defer calls.deinit();
            for (request.results.items) |result| {
                if (!calls.remove(result.call_id.bytes)) return error.CallPairMismatch;
                var item = json.object();
                try json.put(a, &item, "type", json.string("function_call_output"));
                try json.put(a, &item, "call_id", json.string(result.call_id.bytes));
                const output = if (explicit_cache) blk: {
                    var part = json.object();
                    try json.put(a, &part, "type", json.string("input_text"));
                    try json.put(a, &part, "text", json.string(result.output.bytes));
                    var parts = list(a);
                    try parts.array.append(part);
                    break :blk parts;
                } else json.string(result.output.bytes);
                try json.put(a, &item, "output", output);
                try history.array.append(item);
            }
            if (calls.count() != 0) return error.MissingCallResult;
        }
    };
}

fn SequenceFor(comptime P: type) type {
    return struct {
        const Sequence = @This();
        calls: std.StringHashMap(void),
        previous_update: bool = false,

        pub fn init(a: std.mem.Allocator) Sequence {
            return .{ .calls = std.StringHashMap(void).init(a) };
        }
        pub fn deinit(self: *Sequence) void {
            var keys = self.calls.keyIterator();
            while (keys.next()) |key| self.calls.allocator.free(key.*);
            self.calls.deinit();
        }
        pub fn count(self: Sequence) u32 {
            return self.calls.count();
        }
        pub fn remove(self: *Sequence, id: []const u8) bool {
            const entry = self.calls.fetchRemove(id) orelse return false;
            self.calls.allocator.free(entry.key);
            return true;
        }
        fn additionalTools(item: json.Value) !void {
            try only(item, &.{ "type", "role", "tools" });
            if (!equal(
                try json.text(try field(item, "role")),
                "developer",
            )) return error.InvalidContext;
            const tools = try field(item, "tools");
            if (tools != .array or
                tools.array.items.len == 0 or
                tools.array.items.len > P.declaration_count)
                return error.InvalidContext;
            for (tools.array.items) |declaration| {
                try only(declaration, &.{
                    "type",
                    "name",
                    "description",
                    "parameters",
                    "strict",
                });
                if (!kind(declaration, "function") or
                    (try field(declaration, "parameters")) != .object or
                    (try field(declaration, "strict")) != .bool or !(try field(
                    declaration,
                    "strict",
                )).bool) return error.InvalidContext;
                _ = try json.text(try field(declaration, "name"));
                _ = try json.text(try field(declaration, "description"));
            }
        }
        fn configurationUpdate(self: *Sequence, item: json.Value) !void {
            if (self.previous_update) return error.InvalidContext;
            try only(item, &.{ "type", "reasoning" });
            const reasoning = try field(item, "reasoning");
            try only(reasoning, &.{"effort"});
            _ = std.meta.stringToEnum(
                @FieldType(@FieldType(P.AdaptiveRequest, "selection"), "effective_effort"),
                try json.text(try field(reasoning, "effort")),
            ) orelse return error.InvalidContext;
        }
        fn inputMessage(item: json.Value) !void {
            try only(item, &.{ "role", "content" });
            const role = try json.text(try field(item, "role"));
            if (!equal(role, "system") and
                !equal(role, "developer") and
                !equal(role, "user") and
                !equal(role, "assistant"))
                return error.InvalidContext;
            const content = try field(item, "content");
            if (content != .array or
                content.array.items.len != 1)
                return error.InvalidContext;
            try inputPart(content.array.items[0]);
        }
        pub fn push(self: *Sequence, item: json.Value) !void {
            const a = self.calls.allocator;
            if (item != .object) return error.InvalidContext;
            if (kind(item, "function_call")) {
                _ = try responses.replayItem(a, item);
                const id = try json.text(try field(item, "call_id"));
                if (self.calls.contains(id)) return error.InvalidContext;
                const owned = try a.dupe(u8, id);
                errdefer a.free(owned);
                try self.calls.put(owned, {});
            } else if (kind(item, "function_call_output")) {
                try only(item, &.{ "type", "call_id", "output" });
                const output = try field(item, "output");
                if (output == .array) {
                    if (output.array.items.len != 1) return error.InvalidContext;
                    try inputPart(output.array.items[0]);
                } else _ = try json.text(output);
                if (!self.remove(
                    try json.text(try field(item, "call_id")),
                )) return error.CallPairMismatch;
            } else if (kind(item, "additional_tools") or
                kind(item, "configuration_update") or
                json.get(item, "type") == null)
            {
                if (self.calls.count() != 0) return error.MissingCallResult;
                if (kind(item, "additional_tools")) {
                    try additionalTools(item);
                } else if (kind(item, "configuration_update")) {
                    try self.configurationUpdate(item);
                } else {
                    try inputMessage(item);
                }
            } else {
                _ = try responses.replayItem(a, item);
            }
            self.previous_update = kind(item, "configuration_update");
        }
    };
}

fn ProjectionTypes(comptime P: type) type {
    return struct {
        const History = @import("adaptive_history.zig").History(P);
        const Validation = struct {
            allocator: std.mem.Allocator,
            decoded: contracts.Decoded(P.AdaptiveContext),
            root: registry.ObjectReference,
            epoch: ?u64,
        };
        pub const Rendered = struct {
            history_base: ?History.Prefix,
            unchanged_prefix: bool,
            /// Committed events, without the transient material of this call.
            history: json.Value,
            origins: std.ArrayList(P.ContextOrigin),
            reasoning_skills: P.ReasoningSkills,
            /// Exact chronological provider input, including transient suffix.
            input: json.Value,
            core_tools: json.Value,
            prior_response_id: ?[]const u8,
            prior_request: ?@FieldType(P.AdaptiveContext, "source_request"),
            selected_view: ?registry.ObjectReference = null,
        };
        const RenderState = struct {
            history: json.Value,
            origins: std.ArrayList(P.ContextOrigin) = .empty,
            history_base: ?History.Prefix = null,
            same_epoch: bool = false,
            same_profile: bool = false,
            new_start: usize = 0,
        };
    };
}
