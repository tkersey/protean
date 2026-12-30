const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const storage = @import("../store.zig");
const kosmos = @import("kosmos");
const json = @import("../json.zig");
const values = @import("../values.zig");
const workspace = @import("../workspace_state.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const construction = @import("../program_construction.zig");
const task_types = @import("types.zig");
const Admission = task_types.Admission;
const PreparedSemanticValue = task_types.PreparedSemanticValue;
const WorkspaceValueReference = task_types.WorkspaceValueReference;
const operation = task_types.operation;
const same = task_types.same;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const freezeWorkspaceWork = Access.freezeWorkspaceWork;
        const inspectionSelection = inspection_ops.inspectionSelection;
        const record = Records.record;
        const renderSemanticValue = Compiler.renderSemanticValue;
        const replay = Records.replay;
        const requireCustody = Lifecycle.requireCustody;
        const semanticRuntime = Observations.semanticRuntime;
        const store = Lifecycle.store;
        const validateDelegatedValue = inspection_ops.validateDelegatedValue;
        const workspaceCommit = Publication.workspaceCommit;
        const workspaceContentCustody = Programs.workspaceContentCustody;
        const workspaceInspectionBytes = inspection_ops.workspaceInspectionBytes;
        const workspaceOwnedDescriptor = Sources.workspaceOwnedDescriptor;
        const workspaceParentStopped = Access.workspaceParentStopped;
        const workspaceReadBasis = Replay.workspaceReadBasis;
        const workspaceSnapshotAccess = inspection_ops.workspaceSnapshotAccess;
        const workspaceSnapshotBytes = inspection_ops.workspaceSnapshotBytes;
        const Compiler = @import("compiler_preparation.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const inspection_ops = @import("workspace_inspection.zig").Operations(Types, Self);
        const Observations = @import("workspace_observations.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Publication = @import("workspace_publication.zig").Operations(Types, Self);
        const Replay = @import("workspace_replay.zig").Operations(Types, Self);
        const Snapshots = @import("workspace_snapshots.zig").Operations(Types, Self);
        const Sources = @import("workspace_sources.zig").Operations(Types, Self);
        const Projections = @import("workspace_projections.zig").Operations(Types, Self);
        pub fn workspaceContextMutation(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            command: wc.Context,
            snapshot: ?state.Reference,
            input: ?state.Reference,
            consumer: ?workspace.ConsumerInterface,
        ) !Admission {
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            const Request = workspace.ContextRequest;
            const request = try operation(Request, a, .{
                .task = task_id,
                .command = command,
                .snapshot = snapshot,
                .input = input,
            });
            const plain_selection = command == .select and command.select == .projected and
                consumer == null and !Records.ownerIssued(self, operation_id);
            const saved = if (plain_selection)
                try replaySelection(self, a, operation_id, request)
            else
                try replay(self, a, operation_id, request);
            if (saved) |prior|
                return replayContext(self, a, parent.value, command, consumer, prior);
            try requireCustody(self, a, task_id, null);
            if (workspaceParentStopped(self, parent.value)) return error.InvalidState;
            var compiler_facts: Compiler.CompilerFacts = .{ .allocator = self.allocator };
            defer compiler_facts.deinit();
            const prior_compiler_facts = self.compiler_facts;
            if (self.compiler_facts == null) self.compiler_facts = &compiler_facts;
            defer self.compiler_facts = prior_compiler_facts;
            const publication: Context = .{
                .parent = &parent.value,
                .operation_id = operation_id,
                .request = request,
                .context = .{ .command = command, .snapshot = snapshot, .input = input },
            };
            switch (command) {
                .materialize => return materializeWorkspaceContext(self, a, publication),
                .select => |selection| {
                    var projection = try Projections.select(
                        self,
                        a,
                        parent.value,
                        selection,
                        .{ .controller = .{} },
                        true,
                    );
                    defer projection.deinit();
                    try projection.requireController(consumer);
                    return publish(self, a, publication, .{ .view = projection.view });
                },
                else => return error.InvalidState,
            }
        }
        const Context = struct {
            parent: *const state.Task,
            operation_id: []const u8,
            request: state.Digest,
            context: @FieldType(workspace.PublicationCommand, "context"),
        };
        const Operand = union(enum) {
            retained: state.Reference,
            bytes: []const u8,

            fn write(item: Operand, db: *storage.Store) !state.Reference {
                return switch (item) {
                    .retained => |ref| ref,
                    .bytes => |bytes| db.putObject(bytes),
                };
            }
        };
        const Resolved = union(enum) {
            view: workspace.ViewArtifact,
            existing: state.Reference,
            value: struct {
                schema: Operand,
                payload: Operand,
                runtime: ?[]const u8 = null,
                derivation: workspace.Derivation,
            },

            fn write(
                result: *const Resolved,
                db: *storage.Store,
                a: std.mem.Allocator,
                task_id: state.TaskId,
            ) !state.Reference {
                switch (result.*) {
                    .view => |view| return writeView(db, a, task_id, view),
                    .existing => |ref| return ref,
                    .value => |value| {
                        if (value.runtime) |bytes| _ = try db.putObject(bytes);
                        return inspection_ops.writeValue(
                            db,
                            a,
                            task_id,
                            try value.schema.write(db),
                            try value.payload.write(db),
                            value.derivation,
                        );
                    },
                }
            }
        };
        fn publish(
            self: *Self,
            a: std.mem.Allocator,
            publication: Context,
            result: Resolved,
        ) !Admission {
            const db = store(self);
            try db.begin();
            defer db.rollback();
            const artifact = try result.write(db, a, publication.parent.id);
            return workspaceCommit(
                self,
                a,
                publication.parent.*,
                publication.operation_id,
                publication.request,
                artifact.digest,
                if (result == .view) .view else .value,
                artifact,
                .{ .context = publication.context },
            );
        }
        fn replaySelection(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            request: state.Digest,
        ) !?Admission {
            if (try replay(self, a, operation_id, request)) |saved| return saved;
            const prior = Records.issue(self, operation_id);
            defer self.owner_operation = prior;
            const owner = replay(self, a, operation_id, request) catch |err| switch (err) {
                error.OperationConflict => return null,
                else => return err,
            };
            if (owner) |saved| {
                if (saved.receipt.method == .workspace and saved.receipt.workspace_kind == .view)
                    return saved;
                a.free(saved.receipt.client_operation_id.bytes);
            }
            return null;
        }
        fn replayContext(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            command: wc.Context,
            consumer: ?workspace.ConsumerInterface,
            prior: Admission,
        ) !Admission {
            if (self.workspace_replay == null or command != .select or
                command.select != .projected) return prior;
            if (prior.receipt.workspace_kind != .view) return error.InvalidArchive;
            var admitted = try Projections.restore(
                self,
                a,
                parent,
                command.select.projected,
                .{ .controller = .{} },
                prior.receipt.workspace_observation orelse return error.InvalidArchive,
            );
            defer admitted.deinit();
            try admitted.requireController(consumer);
            return prior;
        }

        fn materializeWorkspaceContext(
            self: *Self,
            a: std.mem.Allocator,
            publication: Context,
        ) !Admission {
            const materialize = publication.context.command.materialize;
            const parent = publication.parent.*;
            switch (materialize.input) {
                .value => |value| return materializeDerivedContext(self, a, publication, value),
                .semantic_source => |selection| {
                    var prepared = try prepareSemanticValue(self, a, parent, selection);
                    defer prepared.deinit(a);
                    if (materialize.sources.items.len != 0) return error.InvalidMaterialization;
                    return publish(self, a, publication, .{ .value = .{
                        .schema = .{ .bytes = prepared.schema },
                        .payload = .{ .bytes = prepared.value },
                        .runtime = prepared.runtime,
                        .derivation = .{
                            .kind = .inspection,
                            .sources = .{ .items = &.{} },
                            .semantic_source = prepared.origin,
                        },
                    } });
                },
                .guest_view => |selection| {
                    if (materialize.sources.items.len != 0) return error.InvalidMaterialization;
                    return materializeGuestContext(self, a, publication, selection);
                },
                .authorized_input => {
                    if (materialize.sources.items.len != 0) return error.InvalidMaterialization;
                    return materializeAuthorizedContext(self, a, publication);
                },
                .snapshot => |selection| {
                    if (materialize.sources.items.len != 0) return error.InvalidMaterialization;
                    const source = publication.context.snapshot orelse return error.Denied;
                    const origin = try inspection_ops.workspaceSnapshotRange(
                        self,
                        a,
                        parent,
                        source,
                        selection,
                    );
                    const derived = try workspaceSnapshotBytes(self, a, origin);
                    defer a.free(derived.schema);
                    defer a.free(derived.value);
                    return publish(self, a, publication, .{ .value = .{
                        .schema = .{ .bytes = derived.schema },
                        .payload = .{ .bytes = derived.value },
                        .derivation = .{
                            .kind = .acquisition,
                            .sources = .{ .items = &.{} },
                            .acquisition = origin,
                        },
                    } });
                },
            }
        }
        pub fn publishWorkspaceView(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            view: workspace.ViewArtifact,
        ) !state.Reference {
            return writeView(store(self), a, task_id, view);
        }
        fn writeView(
            db: *storage.Store,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            view: workspace.ViewArtifact,
        ) !state.Reference {
            const bytes = try contracts.encodeOwned(workspace.ViewArtifact, a, view);
            defer a.free(bytes);
            const ref = try db.putObject(bytes);
            const key = try workspaceContentCustody(a, task_id, ref.digest);
            if (try db.recordBytes(a, "workspace_view", key, task_id)) |prior| {
                defer a.free(prior);
                const expected = try contracts.encodeOwned(workspace.View, a, .{
                    .id = key,
                    .task = task_id,
                    .artifact = ref,
                    .description = view,
                });
                defer a.free(expected);
                if (!same(prior, expected)) return error.CorruptState;
            } else try db.createRecord(
                workspace.View,
                "workspace_view",
                key,
                task_id,
                .{ .id = key, .task = task_id, .artifact = ref, .description = view },
            );
            return ref;
        }
        pub fn delegatedAnswerSources(
            self: *Self,
            a: std.mem.Allocator,
            delegation: workspace.Delegation,
        ) ![]state.Reference {
            const context = delegation.context orelse
                return a.dupe(state.Reference, delegation.inputs.items);
            const key = try workspaceContentCustody(a, delegation.task, context.digest);
            var saved = try record(self, workspace.View, a, "workspace_view", key, delegation.task);
            defer saved.deinit();
            if (!std.meta.eql(saved.value.id, key) or
                !std.meta.eql(saved.value.task, delegation.task) or
                !std.meta.eql(saved.value.artifact, context) or
                saved.value.description.version != 1) return error.CorruptState;
            const encoded =
                try contracts.encodeOwned(workspace.ViewArtifact, a, saved.value.description);
            defer a.free(encoded);
            const retained = try store(self).object(a, context, null);
            defer a.free(retained);
            if (!same(encoded, retained)) return error.CorruptState;
            const view = saved.value.description;
            const projection = view.projection orelse
                return a.dupe(state.Reference, view.values.items);
            const count = try std.math.add(usize, projection.values.items.len, 1);
            const sources = try a.alloc(state.Reference, count);
            sources[0] = projection.result;
            @memcpy(sources[1..], projection.values.items);
            return sources;
        }
        fn materializeGuestContext(
            self: *Self,
            a: std.mem.Allocator,
            publication: Context,
            selection: wc.GuestViewSelection,
        ) !Admission {
            const task_id = publication.parent.id;
            const observed =
                try freezeWorkspaceWork(self, a, task_id, selection.expected.work, false);
            try inspectionSelection(observed.work, selection);
            const prepared = try inspection_ops.prepareInspection(self, a, task_id, observed);
            defer task_types.releasePrepared(self.recordingHost(), prepared);
            const code = try inspection_ops.encodeInspection(self, a, prepared);
            defer a.free(code);
            const origin: workspace.Inspection = .{
                .level = selection.level,
                .observation = observed,
                .nodes = selection.nodes,
                .disclosure = selection.disclosure,
                .runtime_code = storage.Content.of(code).reference,
            };
            const derived = try inspection_ops.renderInspection(self, a, task_id, origin, prepared);
            defer a.free(derived.schema);
            defer a.free(derived.value);
            return publish(self, a, publication, .{ .value = .{
                .schema = .{ .bytes = derived.schema },
                .payload = .{ .bytes = derived.value },
                .runtime = code,
                .derivation = .{
                    .kind = .inspection,
                    .sources = .{ .items = &.{} },
                    .inspection = origin,
                },
            } });
        }
        fn materializeAuthorizedContext(
            self: *Self,
            a: std.mem.Allocator,
            publication: Context,
        ) !Admission {
            const ref = publication.context.input orelse return error.UnauthorizedInput;
            try workspaceSnapshotAccess(publication.parent.*, ref);
            const bytes = try store(self).object(a, ref, null);
            defer a.free(bytes);
            var decoded = try contracts.decodeOwned(contracts.tool_construction.Input, a, bytes);
            defer decoded.deinit();
            var descriptor = try data.schema.decode(a, decoded.value.schema.bytes);
            defer descriptor.deinit();
            try data.schema.validateValue(a, descriptor.descriptor, decoded.value.value.bytes);
            return publish(self, a, publication, .{ .value = .{
                .schema = .{ .bytes = decoded.value.schema.bytes },
                .payload = .{ .bytes = decoded.value.value.bytes },
                .derivation = .{
                    .kind = .acquisition,
                    .sources = .{ .items = &.{} },
                    .frozen_input = ref,
                },
            } });
        }
        fn materializeDerivedContext(
            self: *Self,
            a: std.mem.Allocator,
            publication: Context,
            input: wc.ValueInput,
        ) !Admission {
            const task_id = publication.parent.id;
            var sources: std.ArrayList(state.Reference) = .empty;
            defer sources.deinit(a);
            for (publication.context.command.materialize.sources.items) |ref| try sources.append(
                a,
                (try workspaceValueReference(self, a, task_id, ref)).artifact,
            );
            switch (input) {
                .reference => |ref| {
                    const origin = try workspaceValueReference(self, a, task_id, ref);
                    if (sources.items.len == 0)
                        return publish(self, a, publication, .{ .existing = origin.artifact });
                    try sources.append(a, origin.artifact);
                    return publish(self, a, publication, .{ .value = .{
                        .schema = .{ .retained = origin.schema },
                        .payload = .{ .retained = origin.value },
                        .derivation = .{
                            .kind = .judgment,
                            .sources = .{ .items = sources.items },
                        },
                    } });
                },
                .inline_json => |literal| {
                    const schema = try workspaceOwnedDescriptor(self, a, task_id, literal.schema);
                    const descriptor = try store(self).object(a, schema, null);
                    defer a.free(descriptor);
                    const text = literal.json_text.bytes;
                    var parsed = try json.parse(a, text, .{
                        .bytes = text.len,
                        .depth = text.len,
                        .tokens = text.len,
                        .members = text.len,
                    });
                    defer parsed.deinit();
                    const bytes = try @import("../dynamic_values.zig").encode(
                        a,
                        descriptor,
                        parsed.value,
                    );
                    defer a.free(bytes);
                    return publish(self, a, publication, .{ .value = .{
                        .schema = .{ .retained = schema },
                        .payload = .{ .bytes = bytes },
                        .derivation = .{
                            .kind = if (sources.items.len == 0) .hypothesis else .judgment,
                            .sources = .{ .items = sources.items },
                        },
                    } });
                },
            }
        }
        fn prepareSemanticValue(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            selection: @FieldType(wc.Materialization, "semantic_source"),
        ) !PreparedSemanticValue {
            const request: wc.Command = .{ .program = .{ .inspect = .{
                .target = .{ .semantic_source = .{
                    .subject = selection.subject,
                    .section = .{ .summary = .{} },
                } },
                .page = .{},
            } } };
            const basis_bytes = try workspaceReadBasis(self, a, parent, request, null, false);
            defer a.free(basis_bytes);
            var basis = try contracts.decodeOwned(workspace.ReadObservation, a, basis_bytes);
            errdefer basis.deinit();
            var resolved =
                try semanticRuntime(self, a, parent.id, selection.subject, basis.value);
            defer resolved.deinit();
            const runtime = try resolved.host.encodeRuntime(resolved.admitted, a);
            errdefer a.free(runtime);
            const derived =
                try renderSemanticValue(self, a, runtime, selection.module, selection.references);
            return .{
                .schema = derived.schema,
                .value = derived.value,
                .runtime = runtime,
                .basis = basis,
                .origin = .{
                    .selection = selection,
                    .basis = basis.value,
                    .guest = resolved.guest,
                    .runtime = .{ .digest = storage.digest(runtime), .bytes = runtime.len },
                },
            };
        }
        fn semanticValueBytes(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            origin: workspace.SemanticSource,
        ) !construction.SemanticValue {
            var resolved =
                try semanticRuntime(self, a, task_id, origin.selection.subject, origin.basis);
            defer resolved.deinit();
            if (!contracts.eql(origin.guest, resolved.guest) or !contracts.eql(
                origin.runtime.digest,
                try resolved.host.artifactIdentity(resolved.admitted),
            )) {
                return error.InvalidArchive;
            }
            const bytes = try store(self).object(a, origin.runtime, null);
            defer a.free(bytes);
            return renderSemanticValue(
                self,
                a,
                bytes,
                origin.selection.module,
                origin.selection.references,
            );
        }
        pub fn workspaceValueReference(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            ref: wc.Ref,
        ) !WorkspaceValueReference {
            return workspaceValueReferenceIn(self, a, task_id, ref, null);
        }
        pub fn workspaceValueReferenceIn(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            ref: wc.Ref,
            checked: ?*Snapshots.SnapshotValidation,
        ) !WorkspaceValueReference {
            const id = try wp.identity(ref, .value);
            const key = try workspaceContentCustody(a, task_id, id);
            var saved =
                try record(self, workspace.Value, a, "workspace_value", key, task_id);
            defer saved.deinit();
            try validateWorkspaceValueIdentity(a, task_id, key, id, saved.value);
            if (saved.value.derivation.semantic_source) |origin| {
                try validateSemanticValueOrigin(self, a, task_id, id, saved.value, checked, origin);
            } else if (saved.value.derivation.inspection) |origin| {
                try validateInspectionValueOrigin(self, a, task_id, saved.value, origin);
            } else if (saved.value.derivation.kind == .inspection) return error.InvalidArchive;
            if (saved.value.derivation.acquisition) |origin| {
                try validateAcquiredValueOrigin(self, a, task_id, saved.value, origin);
            } else if (saved.value.derivation.frozen_input) |frozen_ref| {
                try validateFrozenValueOrigin(self, a, task_id, saved.value, frozen_ref);
            } else if (saved.value.derivation.kind == .acquisition) return error.CorruptState;
            if (saved.value.derivation.delegation != null or saved.value.derivation.capture != null)
                try validateDelegatedValue(self, a, task_id, saved.value);
            const origin = saved.value.derivation;
            if (origin.program == null and
                origin.work == null and
                origin.acquisition == null and
                origin.frozen_input == null and
                origin.delegation == null and
                origin.capture == null and
                origin.inspection == null and
                origin.semantic_source == null)
            {
                const expected: @TypeOf(origin.kind) =
                    if (origin.sources.items.len == 0) .hypothesis else .judgment;
                if (origin.kind != expected) return error.InvalidArchive;
            }
            return .{
                .artifact = saved.value.artifact,
                .schema = saved.value.description.schema,
                .value = saved.value.description.value,
                .provenance = saved.value.description.provenance,
            };
        }
        fn validateSemanticValueOrigin(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            id: state.Digest,
            saved: workspace.Value,
            checked: ?*Snapshots.SnapshotValidation,
            origin: workspace.SemanticSource,
        ) !void {
            const d = saved.derivation;
            if (d.kind != .inspection or d.sources.items.len != 0 or d.program != null or
                d.work != null or d.acquisition != null or d.frozen_input != null or
                d.delegation != null or d.capture != null or d.inspection != null)
            {
                return error.InvalidArchive;
            }
            const fact: Snapshots.SnapshotValidation.Key = .{
                .kind = .semantic_source,
                .task = task_id,
                .identity = id,
            };
            const facts =
                if (checked) |context|
                    if (context.semantic_sources) context else null
                else
                    null;
            if (facts == null or !facts.?.facts.contains(fact)) {
                const derived = try semanticValueBytes(self, a, task_id, origin);
                defer a.free(derived.schema);
                defer a.free(derived.value);
                if (!std.meta.eql(saved.description.schema, state.Reference{
                    .digest = storage.digest(derived.schema),
                    .bytes = derived.schema.len,
                }) or !std.meta.eql(saved.description.value, state.Reference{
                    .digest = storage.digest(derived.value),
                    .bytes = derived.value.len,
                })) return error.InvalidArchive;
                if (facts) |validated| try validated.facts.put(validated.allocator, fact, .checked);
            }
        }
        fn validateInspectionValueOrigin(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            saved: workspace.Value,
            origin: workspace.Inspection,
        ) !void {
            const d = saved.derivation;
            if (d.kind != .inspection or
                d.sources.items.len != 0 or
                d.program != null or
                d.work != null or
                d.acquisition != null or
                d.frozen_input != null or
                d.delegation != null or
                d.capture != null)
                return error.InvalidArchive;
            const derived = try workspaceInspectionBytes(self, a, task_id, origin);
            defer a.free(derived.schema);
            defer a.free(derived.value);
            if (!std.meta.eql(saved.description.schema, state.Reference{
                .digest = storage.digest(derived.schema),
                .bytes = derived.schema.len,
            }) or
                !std.meta.eql(saved.description.value, state.Reference{
                    .digest = storage.digest(derived.value),
                    .bytes = derived.value.len,
                })) return error.InvalidArchive;
        }
        fn validateAcquiredValueOrigin(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            saved: workspace.Value,
            origin: workspace.SnapshotRange,
        ) !void {
            if (saved.derivation.kind != .acquisition or
                saved.derivation.sources.items.len != 0 or
                saved.derivation.program != null or
                saved.derivation.work != null or
                saved.derivation.frozen_input != null)
                return error.CorruptState;
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try workspaceSnapshotAccess(parent.value, origin.snapshot);
            const derived = try workspaceSnapshotBytes(self, a, origin);
            defer a.free(derived.schema);
            defer a.free(derived.value);
            if (!std.meta.eql(saved.description.schema, state.Reference{
                .digest = storage.digest(derived.schema),
                .bytes = derived.schema.len,
            }) or !std.meta.eql(saved.description.value, state.Reference{
                .digest = storage.digest(derived.value),
                .bytes = derived.value.len,
            })) return error.CorruptState;
        }
        fn validateFrozenValueOrigin(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            saved: workspace.Value,
            frozen_ref: state.Reference,
        ) !void {
            if (saved.derivation.kind != .acquisition or saved.derivation.sources.items.len != 0 or
                saved.derivation.program != null or saved.derivation.work != null)
                return error.CorruptState;
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try workspaceSnapshotAccess(parent.value, frozen_ref);
            const bytes = try store(self).object(a, frozen_ref, null);
            defer a.free(bytes);
            var input_value =
                try contracts.decodeOwned(contracts.tool_construction.Input, a, bytes);
            defer input_value.deinit();
            if (!std.meta.eql(saved.description.schema, state.Reference{
                .digest = storage.digest(input_value.value.schema.bytes),
                .bytes = input_value.value.schema.bytes.len,
            }) or !std.meta.eql(saved.description.value, state.Reference{
                .digest = storage.digest(input_value.value.value.bytes),
                .bytes = input_value.value.value.bytes.len,
            })) return error.CorruptState;
            var descriptor = try data.schema.decode(a, input_value.value.schema.bytes);
            defer descriptor.deinit();
            try data.schema.validateValue(a, descriptor.descriptor, input_value.value.value.bytes);
        }
        fn validateWorkspaceValueIdentity(
            a: std.mem.Allocator,
            task_id: state.TaskId,
            key: state.Digest,
            id: state.Digest,
            saved: workspace.Value,
        ) !void {
            if (!std.meta.eql(saved.task, task_id) or !std.meta.eql(saved.id, key) or
                !std.meta.eql(saved.artifact.digest, id))
                return error.CorruptState;
            const encoded =
                try contracts.encodeOwned(workspace.ValueArtifact, a, saved.description);
            defer a.free(encoded);
            const provenance = try contracts.encodeOwned(workspace.Derivation, a, saved.derivation);
            defer a.free(provenance);
            if (saved.description.version != 1 or !std.meta.eql(storage.digest(encoded), id) or
                encoded.len != saved.artifact.bytes or !std.meta.eql(
                storage.digest(provenance),
                saved.description.provenance.digest,
            )) return error.CorruptState;
        }
    };
}
