const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const kosmos = @import("kosmos");
const evaluator = @import("protean_evaluator");
const certification = @import("../certification.zig");
const workspace = @import("../workspace_state.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const task_types = @import("types.zig");
const turn_verdict = @import("turn_verdict.zig");
const Admission = task_types.Admission;
const ControllerRuntimeCut = task_types.ControllerRuntimeCut;
const SelectedRuntime = task_types.SelectedRuntime;
const Work = task_types.Work;
const WorkspaceAdmission = task_types.WorkspaceAdmission;
const operation = task_types.operation;
const same = task_types.same;
const releaseRuntime = task_types.releaseRuntime;
const releasePrepared = task_types.releasePrepared;
const Sha256 = @import("../crypto.zig").Sha256;

fn inspectCapsule(
    _: *anyopaque,
    _: kosmos.Capsule.Reference,
    _: kosmos.Capsule.Record,
    _: kosmos.Capsule.Reference,
) kosmos.Capsule.ClaimError!void {}

pub fn checkCapsuleDependencies(
    contract: []const u8,
    artifact: kosmos.Capsule.Reference,
    guest: kosmos.Capsule.Reference,
    refs: []const kosmos.Capsule.Reference,
) !void {
    const rooted = same(contract, "kosmos.runtime-capsule/2");
    if (!rooted and !same(contract, "kosmos.runtime-capsule/1")) return error.InvalidRuntime;
    if (refs.len != @as(usize, if (rooted) 3 else 2) or
        !contracts.eql(refs[0], artifact) or !contracts.eql(refs[1], guest))
        return error.InvalidRuntime;
    if (rooted and refs[2].bytes == 0) return error.InvalidRuntime;
}

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const authorizeWorkspaceOccurrence = Access.authorizeWorkspaceOccurrence;
        const controllerAt = Controller.controllerAt;
        const controllerBinding = Controller.controllerBinding;
        const controllerEpochAt = Controller.controllerEpochAt;
        const controllerRuntime = Controller.controllerRuntime;
        const governedRuntime = Programs.governedRuntime;
        const observerAdvanceAllowed = Observers.observerAdvanceAllowed;
        const observerAdvanceAllowedFor = Observers.observerAdvanceAllowedFor;
        const observerSourceRevision = Observers.observerSourceRevision;
        const occurrenceImage = Root.occurrenceImage;
        const record = Records.record;
        const replay = Records.replay;
        const requireCustody = Lifecycle.requireCustody;
        const resident = Lifecycle.resident;
        const rootIdentity = Controller.rootIdentity;
        const rootImage = Controller.rootImage;
        const rootOperation = Controller.rootOperation;
        const rootProvenance = Controller.rootProvenance;
        const runtimeProvenance = Guards.runtimeProvenance;
        const runtimeWork = Programs.runtimeWork;
        const selectCapsuleRuntime = Snapshots.selectCapsuleRuntime;
        const snapshotRecord = Records.snapshotRecord;
        const store = Lifecycle.store;
        const validateCapsuleCheckpoint = Snapshots.validateCapsuleCheckpoint;
        const validateCapsuleOperation = Snapshots.validateCapsuleOperation;
        const validateCapsuleProvenance = Snapshots.validateCapsuleProvenance;
        const workspaceCommit = Publication.workspaceCommit;
        const workspaceParentStopped = Access.workspaceParentStopped;
        const workspaceResident = Execution.workspaceResident;
        const writeWorkspaceWork = Publication.writeWorkspaceWork;
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Execution = @import("workspace_execution.zig").Operations(Types, Self);
        const Guards = @import("workspace_guards.zig").Operations(Types, Self);
        const Observations = @import("workspace_observations.zig").Operations(Types, Self);
        const Observers = @import("workspace_observers.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Publication = @import("workspace_publication.zig").Operations(Types, Self);
        const Snapshots = @import("workspace_snapshots.zig").Operations(Types, Self);
        pub fn selectionRoot(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            reference: ?state.Reference,
            program: ?state.Digest,
        ) !state.Digest {
            return producerRoot(self, a, task, reference, program, .inspection);
        }
        fn producerRoot(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            reference: ?state.Reference,
            program: ?state.Digest,
            use: task_types.RuntimeUse,
        ) !state.Digest {
            if (reference) |ref| {
                var row =
                    try Programs.selectRuntime(self, a, task, ref.digest, program, use, .preserve);
                defer row.deinit();
                if (!contracts.eql(ref, try workspace.runtimeSelection(a, row.record.value)))
                    return error.InvalidRuntime;
                return row.host.approvedRootIdentity(row.admitted);
            }
            return packagedRoot(self);
        }
        fn packagedRoot(self: *Self) !state.Digest {
            const host = self.recordingHost();
            const packaged = try self.roots.retainRuntime();
            defer releaseRuntime(host, packaged);
            return host.approvedRootIdentity(packaged);
        }
        pub fn requireCompatibleRoots(
            self: *Self,
            a: std.mem.Allocator,
            source: state.Digest,
            target: state.Digest,
        ) !void {
            if (contracts.eql(source, target)) return;
            const family = try packagedRoot(self);
            const from = try rootFamily(self, a, family, source);
            const to = try rootFamily(self, a, family, target);
            if (!contracts.eql(from, to)) return error.IncompatibleRuntime;
        }
        fn rootFamily(
            self: *Self,
            a: std.mem.Allocator,
            packaged: state.Digest,
            root: state.Digest,
        ) !task_types.RootFamily {
            if (contracts.eql(root, packaged)) return .packaged;
            if (self.runtime_cache.families.get(root)) |checked|
                if (store(self).acceptsValidation(checked.stamp)) return checked.family;
            const family = try classifyRoot(self, a, root);
            self.runtime_cache.rememberFamily(self.allocator, root, .{
                .family = family,
                .stamp = store(self).validationStamp(),
            }) catch |err| switch (err) {
                error.OutOfMemory => return family,
            };
            return family;
        }
        fn classifyRoot(
            self: *Self,
            a: std.mem.Allocator,
            root: state.Digest,
        ) !task_types.RootFamily {
            const ref = try store(self).objectReference(root, null);
            const code = try store(self).object(a, ref, null);
            defer a.free(code);
            const build = @import("../workspace_build.zig");
            const host = try build.inspectionHost(self.allocator, self.roots.checks());
            defer build.destroyHost(host);
            const admitted = try host.admitRuntime(self.allocator, code, root);
            defer releaseRuntime(host, admitted);
            const manifest = try host.runtimeManifest(admitted, a);
            defer a.free(manifest.text);
            if (manifest.lineage != null or !same(
                manifest.horos_package,
                kosmos.Compiler.horos_package,
            )) return error.IncompatibleRuntime;
            if (same(manifest.policy, "kosmos.source-root/1"))
                return .{ .authored = manifest.source };
            if (!same(manifest.policy, "kosmos.source-lower/2") and
                !same(manifest.policy, "kosmos.source-lower/3"))
                return error.IncompatibleRuntime;
            const fact = try Programs.runtimeCompilerFact(a, ref, null);
            if (!store(self).acceptsValidation(self.checked_workspace_runtimes.get(fact)))
                try Programs.validateRuntimeCompiler(
                    self,
                    self.allocator,
                    ref,
                    null,
                    host,
                    admitted,
                    false,
                    store(self),
                );
            return .packaged;
        }
        pub fn validateProducer(
            self: *Self,
            a: std.mem.Allocator,
            runtime: kosmos.RuntimeArtifact,
            rec: kosmos.Capsule.Record,
        ) !void {
            try checkCapsuleDependencies(
                rec.contract,
                rec.artifact,
                rec.guest.image,
                rec.dependencies,
            );
            const root = try self.recordingHost().approvedRootIdentity(runtime);
            const family = rootFamily(self, a, try packagedRoot(self), root) catch |err|
                switch (err) {
                    error.IncompatibleRuntime => return error.InvalidArchive,
                    else => return err,
                };
            switch (family) {
                .packaged => if (rec.dependencies.len != 2) return error.InvalidArchive,
                .authored => {
                    if (rec.dependencies.len != 3) return error.InvalidArchive;
                    const producer = rec.dependencies[2];
                    if (!contracts.eql(root, producer.digest)) return error.InvalidArchive;
                    const ref = try store(self).objectReference(root, null);
                    if (ref.bytes != producer.bytes) return error.InvalidArchive;
                },
            }
        }
        pub fn workspaceRequestCut(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            command: @FieldType(wc.Work, "request_cut"),
        ) !Admission {
            const request = try operation(workspace.CutRequest, a, .{
                .task = task_id,
                .command = command,
            });
            if (try replay(self, a, operation_id, request)) |prior| return prior;
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            if (workspaceParentStopped(self, parent.value)) return error.InvalidState;
            var work = try runtimeWork(self, a, task_id, command.expected);
            defer work.deinit();
            if (work.value.terminal()) return error.InvalidState;
            try Observations.requireRuntimePolicy(self, a, task_id, work.value.runtime);
            if (command.level == .guest_cut and work.value.outer_operation != null)
                return error.GuestCutUnavailable;
            if (work.value.outer_operation) |pending| if (work.value.cancellation != null and
                !work.value.cancellation_applied and
                !try turn_verdict.pendingCancel(store(self), a, pending))
                return error.GuestCutUnavailable;
            const verdict = try Refusals.admit(
                self,
                a,
                &parent.value,
                .{ .work = &work.value },
                .{ .request_cut = true },
            );
            if (verdict == .abandons) return error.GuestCutUnavailable;
            try Refusals.requireWorkReady(self, &work.value);
            const driver = try workspaceResident(self, a, &parent.value, work.value);
            const kind: kosmos.Capsule.Kind = switch (command.level) {
                .guest_cut => .guest_cut,
                .outer_execution => .outer_execution,
            };
            const capsule_receipt =
                switch (try driver.publishCapsule(a, kind, runtimeProvenance(work.value))) {
                    .ok => |value| value,
                    .refused => |why| return refuseCutRequest(self, a, work.value, command, why),
                };
            defer a.free(capsule_receipt.capsule);
            if (parent.value.observers_present)
                try requireCutObservers(self, a, work.value, capsule_receipt.capsule);
            const code = switch (try driver.runtimeBytes(a)) {
                .ok => |bytes| bytes,
                .refused => |why| return refuseCutRequest(self, a, work.value, command, why),
            };
            defer a.free(code);
            return commitCutRequest(
                self,
                a,
                parent.value,
                &work.value,
                operation_id,
                request,
                command,
                capsule_receipt.capsule,
                code,
            );
        }
        fn commitCutRequest(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work: *workspace.Work,
            operation_id: []const u8,
            request: state.Digest,
            command: @FieldType(wc.Work, "request_cut"),
            capsule: []const u8,
            code: []const u8,
        ) !Admission {
            try store(self).begin();
            defer store(self).rollback();
            if (work.outer_operation) |pending| {
                work.runtime_capsule = pending.capsule;
                work.runtime_dependencies = pending.dependencies;
            } else {
                _ = try store(self).putObject(code);
                work.runtime_capsule = try store(self).putObject(capsule);
                work.runtime_dependencies = .{ .items = try capsuleDependencies(a, capsule) };
            }
            defer if (work.outer_operation == null) a.free(work.runtime_dependencies.items);
            work.control_revision = try std.math.add(u64, work.control_revision, 1);
            work.event_watermark = parent.event_high + 1;
            try writeWorkspaceWork(self, work, .replace);
            return workspaceCommit(
                self,
                a,
                parent,
                operation_id,
                request,
                work.id,
                .work,
                try snapshotRecord(self, workspace.Work, a, "workspace_work", work.id, parent.id),
                .{ .request_cut = command },
            );
        }
        fn requireCutObservers(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            capsule: []const u8,
        ) !void {
            var published = work;
            published.runtime_capsule = .{
                .digest = storage.digest(capsule),
                .bytes = capsule.len,
            };
            if (try observerSourceRevision(self, a, published, .outer_execution) !=
                try observerSourceRevision(self, a, work, .outer_execution))
                try observerAdvanceAllowedFor(self, a, work, .outer_execution);
        }
        fn refuseCutRequest(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            command: @FieldType(wc.Work, "request_cut"),
            refused: evaluator.Driver.Refused,
        ) anyerror {
            const subject: workspace.Subject = .{ .task = work.task, .work = work.id };
            const outcome = try Refusals.refuseCut(self, a, subject, refused, false, .{
                .work = work,
                .command = .{ .request_cut = command },
            });
            var parent = try self.task(a, work.task);
            defer parent.deinit();
            var updated = try self.workspaceWork(a, work.task, work.id);
            defer updated.deinit();
            const scoped =
                try Refusals.current(self, a, parent.value, .{ .work = &updated.value }, .{});
            Refusals.recordRefusal(self, scoped, outcome.record);
            return refused.cause();
        }
        pub fn controllerRuntimeAt(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            watermark: u64,
        ) !ControllerRuntimeCut {
            var result: ControllerRuntimeCut = .{};
            var rows = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.seq<=? ORDER BY e.seq",
                &.{ .{ .blob = &parent.id }, .{
                    .integer = std.math.cast(i64, watermark) orelse return error.InvalidArchive,
                } },
            );
            defer rows.deinit();
            while (try rows.step() == .row) {
                var event_value = try contracts.decodeOwned(state.Event, a, try rows.bytes(0));
                defer event_value.deinit();
                if (event_value.value.kind == .controller) {
                    result = .{ .runtime = try activationRuntime(self, a, event_value.value) };
                    continue;
                }
                const reference = event_value.value.workspace_command orelse continue;
                const bytes = try store(self).object(a, reference, null);
                defer a.free(bytes);
                var command = try contracts.decodeOwned(workspace.PublicationCommand, a, bytes);
                defer command.deinit();
                if (command.value != .realize_controller) continue;
                const selected = command.value.realize_controller;
                if (selected.cut.realization_revision != result.realization_revision)
                    return error.InvalidArchive;
                result = .{
                    .runtime = selected.runtime,
                    .realization_revision = try std.math.add(u64, result.realization_revision, 1),
                };
            }
            return result;
        }
        fn activationRuntime(
            self: *Self,
            a: std.mem.Allocator,
            event_value: state.Event,
        ) !?state.Reference {
            const residuals = event_value.subject_publications.items;
            if (residuals.len != 1) return error.InvalidArchive;
            const residual = residuals[0].residualOf() orelse return error.InvalidArchive;
            var succession = try record(
                self,
                state.ControllerSuccession,
                a,
                "controller_succession",
                residual.value.succession,
                event_value.task,
            );
            defer succession.deinit();
            if (succession.value.activation_event != event_value.seq) return error.InvalidArchive;
            return Controller.successionRuntime(self, a, succession.value);
        }
        pub fn validateControllerRealization(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            event_value: state.Event,
            selected: workspace.ControllerRealization,
            admission: WorkspaceAdmission,
        ) !void {
            if (!std.meta.eql(admission.work, rootIdentity(parent.id)) or event_value.seq == 0)
                return error.InvalidArchive;
            const cut = event_value.controller_read orelse return error.InvalidArchive;
            if (cut.event_watermark != event_value.seq - 1 or
                cut.execution_revision != selected.cut.execution_revision)
                return error.InvalidArchive;
            const receipt_body =
                try contracts.encodeOwned(workspace.ControllerRealization, a, selected);
            defer a.free(receipt_body);
            if (!std.meta.eql(admission.observation, @as(?state.Reference, .{
                .digest = storage.digest(receipt_body),
                .bytes = receipt_body.len,
            })))
                return error.InvalidArchive;
            const prior = try controllerRuntimeAt(self, a, parent, event_value.seq - 1);
            if (selected.cut.realization_revision != prior.realization_revision or
                selected.cut.epoch != try controllerEpochAt(self, a, parent, event_value.seq - 1) or
                !std.meta.eql(
                    selected.controller,
                    try controllerAt(self, a, parent, event_value.seq - 1),
                ) or
                selected.cut.execution_revision > parent.execution_revision)
                return error.InvalidArchive;
            try validateControllerRealizationExpectation(self, a, parent, selected, prior);
            if (selected.command.runtime == .selected) {
                if (selected.runtime == null or !std.meta.eql(
                    selected.runtime.?.digest,
                    try wp.identity(selected.command.runtime.selected, .runtime),
                )) return error.InvalidArchive;
            } else if (selected.runtime != null) return error.InvalidArchive;
            const guest = if (selected.controller) |id|
                (try controllerBinding(self, a, parent, id)).image
            else
                parent.image;
            if (selected.dependencies.items.len != 3 or
                !std.meta.eql(selected.dependencies.items[2], guest)) return error.InvalidArchive;
            try validateControllerRealizationCapsules(self, a, parent, selected, prior, guest);
        }
        fn validateControllerRealizationCapsules(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            selected: workspace.ControllerRealization,
            prior: ControllerRuntimeCut,
            guest: state.Reference,
        ) !void {
            try requireCompatibleRoots(
                self,
                a,
                try producerRoot(self, a, parent.id, prior.runtime, null, .inspection),
                try producerRoot(self, a, parent.id, selected.runtime, null, .inspection),
            );
            const bytes = try store(self).object(a, guest, null);
            defer a.free(bytes);
            const refs = [_]?state.Reference{ prior.runtime, selected.runtime };
            const capsules = [_]state.Reference{ selected.source, selected.target };
            const host = self.recordingHost();
            for (refs, capsules, selected.dependencies.items[0..2]) |ref, capsule_ref, code_ref| {
                const runtime = try controllerRuntime(self, a, parent.id, guest, ref);
                defer releaseRuntime(host, runtime);
                if (!contracts.eql(try host.artifactIdentity(runtime), code_ref.digest))
                    return error.InvalidArchive;
                const approval = try host.approval(runtime, a);
                const policy = approval.policy();
                const prepared =
                    try host.prepareWithRuntime(self.allocator, bytes, runtime, policy);
                defer releasePrepared(host, prepared);
                const capsule = try store(self).object(a, capsule_ref, null);
                defer a.free(capsule);
                var envelope = try task_types.readCapsule(a, capsule);
                defer envelope.deinit();
                const record_value = envelope.value.record;
                try validateProducer(self, a, runtime, record_value);
                try validateControllerRealizationProvenance(
                    parent,
                    selected,
                    record_value,
                    code_ref,
                );
                var context: u8 = 0;
                const candidate = try host.restoreCapsule(
                    prepared,
                    self.allocator,
                    capsule,
                    .{ .context = &context, .claim = inspectCapsule },
                    null,
                    policy,
                );
                defer host.discardResident(candidate) catch @panic("invalid validation candidate");
                const checkpoint = (try host.checkpoint(candidate, a)).state;
                defer a.free(checkpoint);
                if (!std.meta.eql(storage.digest(checkpoint), selected.checkpoint.digest) or
                    checkpoint.len != selected.checkpoint.bytes) return error.InvalidArchive;
            }
        }
        fn validateControllerRealizationProvenance(
            parent: state.Task,
            selected: workspace.ControllerRealization,
            record_value: kosmos.Capsule.Record,
            code_ref: state.Reference,
        ) !void {
            if (record_value.operation != null or
                !std.meta.eql(record_value.provenance.execution, rootIdentity(parent.id)) or
                !std.meta.eql(record_value.provenance.custody, storage.digest(&parent.id)) or
                record_value.provenance.publication == null or
                !std.meta.eql(
                    record_value.provenance.publication.?.digest,
                    selected.checkpoint.digest,
                ) or
                record_value.provenance.publication.?.bytes != selected.checkpoint.bytes or
                !std.meta.eql(record_value.artifact.digest, code_ref.digest) or
                record_value.artifact.bytes != code_ref.bytes) return error.InvalidArchive;
        }
        fn validateControllerRealizationExpectation(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            selected: workspace.ControllerRealization,
            prior: ControllerRuntimeCut,
        ) !void {
            switch (selected.command.expected) {
                .cut => |expected| if (!std.meta.eql(expected, selected.cut))
                    return error.InvalidArchive,
                .action => |expected| {
                    if (expected.epoch != selected.cut.epoch or
                        expected.realization_revision != selected.cut.realization_revision)
                        return error.InvalidArchive;
                    var historical = parent;
                    historical.controller = selected.controller;
                    historical.controller_epoch = selected.cut.epoch;
                    historical.execution_revision = selected.cut.execution_revision;
                    historical.realization_revision = selected.cut.realization_revision;
                    historical.controller_runtime = prior.runtime;
                    historical.checkpoint = selected.checkpoint;
                    historical.current_occurrence = selected.occurrence;
                    historical.controller_interaction = try wp.identity(
                        .{
                            .kind = .controller,
                            .id = expected.interaction,
                        },
                        .controller,
                    );
                    var current = try Records.read(
                        self,
                        a,
                        .occurrence,
                        selected.occurrence orelse return error.InvalidArchive,
                        parent.id,
                    );
                    defer current.deinit();
                    if (current.value.work != null or current.value.residual != null)
                        return error.InvalidArchive;
                    try validateControllerAction(
                        self,
                        a,
                        historical,
                        current.value,
                        selected.command,
                    );
                },
            }
        }
        fn controllerRealizationCut(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            parent: state.Task,
            command: @FieldType(wc.Work, "realize_controller"),
        ) !wc.ControllerCut {
            if (command.expected == .cut) return command.expected.cut;
            const expected = command.expected.action;
            const interaction_id =
                try wp.identity(.{ .kind = .controller, .id = expected.interaction }, .controller);
            if (parent.controller_interaction == null or
                !std.meta.eql(parent.controller_interaction.?, interaction_id) or
                parent.controller_epoch != expected.epoch or
                parent.realization_revision != expected.realization_revision)
                return error.StaleController;
            const id = parent.current_occurrence orelse return error.ControllerActionRequired;
            if (!same(operation_id, &std.fmt.bytesToHex(id, .lower)))
                return error.ControllerActionRequired;
            var current = try Records.read(self, a, .occurrence, id, parent.id);
            defer current.deinit();
            if ((current.value.state != .ready and current.value.state != .dispatching) or
                current.value.work != null or
                current.value.residual != null) return error.ControllerActionRequired;
            try validateControllerAction(self, a, parent, current.value, command);
            return .{
                .epoch = parent.controller_epoch,
                .execution_revision = parent.execution_revision,
                .realization_revision = parent.realization_revision,
            };
        }
        fn validateControllerAction(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            current: occurrence.Occurrence,
            command: @FieldType(wc.Work, "realize_controller"),
        ) !void {
            if (command.expected != .action) return error.ControllerActionRequired;
            const id = try wp.identity(
                .{
                    .kind = .controller,
                    .id = command.expected.action.interaction,
                },
                .controller,
            );
            var interaction = try record(
                self,
                state.ControllerInteraction,
                a,
                "controller_interaction",
                id,
                parent.id,
            );
            defer interaction.deinit();
            if (!std.meta.eql(
                parent.controller,
                @as(?state.Digest, interaction.value.controller),
            ) or
                interaction.value.epoch != command.expected.action.epoch or
                interaction.value.model == null) return error.StaleController;
            const bytes = try store(self).object(a, current.request_object, null);
            defer a.free(bytes);
            var request_value = try data.invocation.decode(data.invocation.Request, a, bytes);
            defer request_value.deinit();
            const entry = try self.handlers.resolve(
                request_value.value,
                try occurrenceImage(self, a, parent, current),
            );
            if (entry.declaration.kind != .workspace) return error.ControllerActionRequired;
            var authorized = try authorizeWorkspaceOccurrence(
                self,
                a,
                parent,
                current,
                entry,
                request_value.value.binding.payload,
            );
            defer authorized.deinit();
            if (authorized.value.command != .work or
                authorized.value.command.work != .realize_controller)
                return error.ControllerActionRequired;
            const actual = try contracts.encodeOwned(
                @TypeOf(command),
                a,
                authorized.value.command.work.realize_controller,
            );
            defer a.free(actual);
            const expected = try contracts.encodeOwned(@TypeOf(command), a, command);
            defer a.free(expected);
            if (!same(actual, expected)) return error.ControllerActionRequired;
        }
        const realization = @import("../realization.zig");
        const WorkCommand = @FieldType(wc.Work, "realize");
        const ControllerCommand = @FieldType(wc.Work, "realize_controller");
        const Pair = kosmos.Diagnostics.Certification.Pair;
        pub fn workspaceRealizeController(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            command: ControllerCommand,
        ) !Admission {
            const prior_issuer = self.owner_operation;
            if (command.expected == .action) self.owner_operation = operation_id;
            defer self.owner_operation = prior_issuer;
            const request = try operation(workspace.ControllerRealizeRequest, a, .{
                .task = task_id,
                .command = command,
            });
            const encoded = try contracts.encodeOwned(ControllerCommand, a, command);
            defer a.free(encoded);
            return realizeOrder(self, a, .{
                .kind = .controller,
                .operation = operation_id,
                .owner_issued = Records.ownerIssued(self, operation_id),
                .task = task_id,
                .request = request,
                .command = encoded,
            });
        }
        pub fn workspaceRealize(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            command: WorkCommand,
        ) !Admission {
            const request = try operation(workspace.RealizeRequest, a, .{
                .task = task_id,
                .work = try wp.identity(command.expected.work, .work),
                .execution = command.expected.execution_revision,
                .control = command.expected.control_revision,
                .realization = command.realization_revision,
                .runtime = try commandTarget(self, a, task_id, command),
            });
            const encoded = try contracts.encodeOwned(WorkCommand, a, command);
            defer a.free(encoded);
            return realizeOrder(self, a, .{
                .kind = .work,
                .operation = operation_id,
                .owner_issued = Records.ownerIssued(self, operation_id),
                .task = task_id,
                .request = request,
                .command = encoded,
            });
        }
        fn commandTarget(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            command: WorkCommand,
        ) !?state.Reference {
            if (command.runtime != .selected) return null;
            const id = try wp.identity(command.runtime.selected, .runtime);
            return try Programs.runtimeReference(self, a, task_id, id, null);
        }
        fn realizeOrder(self: *Self, a: std.mem.Allocator, order: realization.Order) !Admission {
            const ticket = ticketOf(order);
            if (try settled(self, a, order, ticket)) |prior| return prior;
            var view = try inspect(self, a, order);
            defer view.deinit();
            const eligible = try eligibility(self, a);
            defer a.free(eligible.fences);
            const key = try view.key(a, ticket, eligible.digest);
            if (self.preparations.current) |issuer| {
                if (try deferRealization(self, a, order, ticket, key, issuer, &view, eligible))
                    return error.PreparationPending;
            }
            const input = try view.input(self, a, eligible);
            defer freeInput(a, input);
            var direct: Direct = .{ .service = self, .a = a, .order = order, .view = &view };
            const reaper = self.roots.reaper();
            const outcome = realization.realize(self.allocator, input, direct.relay(), reaper);
            if (outcome == .decided and outcome.decided.decision == .uncertain)
                try Lifecycle.retireOwned(self, a, view.subject(), task_types.owns);
            return conclude(outcome, direct.admitted);
        }
        fn deferRealization(
            self: *Self,
            a: std.mem.Allocator,
            order: realization.Order,
            ticket: state.Digest,
            key: state.Digest,
            issuer: workspace.Subject,
            view: *View,
            eligible: Eligibility,
        ) !bool {
            if (comptime @import("builtin").single_threaded) return false;
            if (!self.realizations.vacant()) return true;
            const input = try view.input(self, a, eligible);
            defer freeInput(a, input);
            const subjects = [2]workspace.Subject{ issuer, view.subject() };
            self.realizations.start(order, ticket, key, subjects, input) catch |err| {
                if (err == error.Unthreaded) return false;
                return err;
            };
            return true;
        }
        fn ticketOf(order: realization.Order) state.Digest {
            var hash = Sha256.init(.{});
            hash.update("protean.realization.ticket/1\x00");
            hash.update(&.{@intFromBool(order.owner_issued)});
            hash.update(order.operation);
            hash.update(&[1]u8{0});
            hash.update(&order.request);
            var digest: state.Digest = undefined;
            hash.final(&digest);
            return digest;
        }
        fn settled(
            self: *Self,
            a: std.mem.Allocator,
            order: realization.Order,
            ticket: state.Digest,
        ) !?Admission {
            const local = if (self.workspace_replay == null)
                self.realizations.find(ticket)
            else
                null;
            const job = local orelse return replay(self, a, order.operation, order.request);
            if (!job.finished()) return error.PreparationPending;
            defer self.realizations.remove(job);
            if (job.receipt) |receipt| return firstDelivery(receipt, order.operation);
            if (try replay(self, a, order.operation, order.request)) |prior| return prior;
            const decided = switch (job.outcome) {
                .refused => |refusal| return refusal.raise(),
                .decided => |value| value,
            };
            if (decided.failure) |err| {
                if (err == error.StaleRealization) return null;
                return err;
            }
            std.debug.assert(decided.decision != .committed);
            return error.PublicationUncertain;
        }
        fn firstDelivery(receipt: state.Receipt, operation_id: []const u8) Admission {
            std.debug.assert(std.mem.eql(u8, receipt.client_operation_id.bytes, operation_id));
            var delivered = receipt;
            delivered.client_operation_id = .{ .bytes = operation_id };
            return .{ .receipt = delivered, .replayed = false };
        }
        fn conclude(outcome: realization.Outcome, admitted: ?Admission) !Admission {
            const decided = switch (outcome) {
                .refused => |refusal| return refusal.raise(),
                .decided => |value| value,
            };
            if (decided.failure) |err| return err;
            if (decided.decision != .committed) return error.PublicationUncertain;
            return admitted orelse error.CorruptState;
        }
        fn refusedSwitch(self: *Self, err: anyerror) realization.Decision {
            const decision: kosmos.Capsule.SwitchDecision =
                if (store(self).fenced) .uncertain else .rejected;
            return .{ .decision = decision, .failure = err };
        }
        const Direct = directType();
        fn directType() type {
            return struct {
                service: *Self,
                a: std.mem.Allocator,
                order: realization.Order,
                view: *View,
                admitted: ?Admission = null,

                fn relay(self: *Direct) realization.Relay {
                    return .{ .context = self, .publish = publish };
                }

                fn publish(
                    context: *anyopaque,
                    publication: realization.Publication,
                ) realization.Decision {
                    const self: *Direct = @ptrCast(@alignCast(context));
                    self.admitted = self.view.commit(
                        self.service,
                        self.a,
                        self.order,
                        publication,
                    ) catch |err| return refusedSwitch(self.service, err);
                    return .{ .decision = .committed };
                }
            };
        }
        pub fn serveRealizations(self: *Self, a: std.mem.Allocator) bool {
            var served = false;
            while (serveOneRealization(self, a)) served = true;
            return served;
        }
        pub fn serveOneRealization(self: *Self, a: std.mem.Allocator) bool {
            const request = self.realizations.take() orelse return false;
            const decision = decideSwitch(self, a, request.job, request.publication);
            self.realizations.answer(request, decision);
            return true;
        }
        fn decideSwitch(
            self: *Self,
            a: std.mem.Allocator,
            job: *realization.Job,
            publication: realization.Publication,
        ) realization.Decision {
            const admitted = commitJob(self, a, job, publication) catch |err| {
                if (err == error.StaleRealization) self.realizations.stale += 1;
                const refused = refusedSwitch(self, err);
                if (refused.decision == .uncertain)
                    Lifecycle.retireOwned(self, a, job.target, task_types.owns) catch |failure| {
                        std.log.err("uncertain switch release failed: {s}", .{@errorName(failure)});
                    };
                return refused;
            };
            return job.committed(admitted.receipt);
        }
        pub fn realizationPending(
            self: *Self,
            a: std.mem.Allocator,
            job: *const realization.Job,
        ) !bool {
            if (!job.order.owner_issued) return true;
            const issuer = job.issuer;
            if (issuer.work != null or issuer.residual != null or
                !same(&issuer.task, &job.order.task)) return false;
            var parent = try self.task(a, issuer.task);
            defer parent.deinit();
            const id = parent.value.current_occurrence orelse return false;
            if (!same(job.order.operation, &std.fmt.bytesToHex(id, .lower))) return false;
            var pending = try Records.read(self, a, .occurrence, id, issuer.task);
            defer pending.deinit();
            return pending.value.state == .ready and pending.value.work == null and
                pending.value.residual == null;
        }
        fn commitJob(
            self: *Self,
            a: std.mem.Allocator,
            job: *realization.Job,
            publication: realization.Publication,
        ) !Admission {
            const prior_issuer = self.owner_operation;
            self.owner_operation = if (job.order.owner_issued) job.order.operation else null;
            defer self.owner_operation = prior_issuer;
            if (!try realizationPending(self, a, job)) return error.StaleRealization;
            var view = inspect(self, a, job.order) catch return error.StaleRealization;
            defer view.deinit();
            const fresh = try eligibility(self, a);
            defer a.free(fresh.fences);
            const key = try view.key(a, ticketOf(job.order), fresh.digest);
            if (!contracts.eql(key, job.key)) return error.StaleRealization;
            return view.commit(self, a, job.order, publication);
        }
        const Eligibility = struct { issuer: ?u64, fences: []const Pair, digest: state.Digest };
        fn eligibility(self: *Self, a: std.mem.Allocator) !Eligibility {
            var hash = Sha256.init(.{});
            hash.update("protean.realization.eligibility/1\x00");
            var digest: state.Digest = undefined;
            const owner = self.certifier orelse {
                hash.final(&digest);
                return .{ .issuer = null, .fences = &.{}, .digest = digest };
            };
            const issuer = owner.keyIssuer();
            hash.update(std.mem.asBytes(&issuer));
            const listed = try owner.fences(a);
            defer a.free(listed);
            const fences = try a.alloc(Pair, listed.len);
            for (listed, fences) |value, *pair| {
                pair.* = value.pair.toPair();
                hash.update(&value.pair.artifact);
                hash.update(&value.pair.compiler);
                hash.update(&value.pair.code);
            }
            hash.final(&digest);
            return .{ .issuer = issuer, .fences = fences, .digest = digest };
        }
        fn freeInput(a: std.mem.Allocator, input: realization.Input) void {
            a.free(input.image.bytes);
            a.free(input.parked);
            a.free(input.source);
            a.free(input.target);
        }
        fn inspect(self: *Self, a: std.mem.Allocator, order: realization.Order) !View {
            return switch (order.kind) {
                .work => blk: {
                    var command = try contracts.decodeOwned(WorkCommand, a, order.command);
                    errdefer command.deinit();
                    break :blk .{ .work = .{
                        .command = command,
                        .inspected = try inspectWork(self, a, order.task, command.value),
                    } };
                },
                .controller => blk: {
                    var command = try contracts.decodeOwned(ControllerCommand, a, order.command);
                    errdefer command.deinit();
                    break :blk .{ .controller = .{
                        .command = command,
                        .inspected = try inspectController(self, a, order, command.value),
                    } };
                },
            };
        }
        const View = viewType();
        fn viewType() type {
            return union(realization.Kind) {
                work: struct { command: contracts.Decoded(WorkCommand), inspected: WorkView },
                controller: struct {
                    command: contracts.Decoded(ControllerCommand),
                    inspected: ControllerView,
                },

                fn deinit(self: *View) void {
                    switch (self.*) {
                        inline else => |*view| {
                            view.inspected.deinit();
                            view.command.deinit();
                        },
                    }
                }

                fn subject(self: *const View) workspace.Subject {
                    return switch (self.*) {
                        .work => |view| .{
                            .task = view.inspected.work.value.task,
                            .work = view.inspected.work.value.id,
                        },
                        .controller => |view| .{ .task = view.inspected.parent.value.id },
                    };
                }

                fn key(
                    self: *const View,
                    a: std.mem.Allocator,
                    ticket: state.Digest,
                    eligible: state.Digest,
                ) !state.Digest {
                    return switch (self.*) {
                        .work => |view| workKey(a, ticket, view.inspected.work.value, eligible),
                        .controller => |view| controllerKey(a, ticket, view.inspected, eligible),
                    };
                }

                fn input(
                    self: *View,
                    service: *Self,
                    a: std.mem.Allocator,
                    eligible: Eligibility,
                ) !realization.Input {
                    return switch (self.*) {
                        .work => |*view| workInput(service, a, &view.inspected, eligible),
                        .controller => |*view| controllerInput(
                            service,
                            a,
                            &view.inspected,
                            eligible,
                        ),
                    };
                }

                fn commit(
                    self: *View,
                    service: *Self,
                    a: std.mem.Allocator,
                    order: realization.Order,
                    publication: realization.Publication,
                ) !Admission {
                    return switch (self.*) {
                        .work => |*view| commitWork(
                            service,
                            a,
                            &view.inspected,
                            order,
                            publication,
                        ),
                        .controller => |*view| commitController(
                            service,
                            a,
                            &view.inspected,
                            view.command.value,
                            order,
                            publication,
                        ),
                    };
                }
            };
        }
        const WorkView = workViewType();
        fn workViewType() type {
            return struct {
                parent: contracts.Decoded(state.Task),
                work: contracts.Decoded(workspace.Work),
                selected: ?SelectedRuntime,
                target: ?state.Reference,
                host: *kosmos.Host,
                artifact: kosmos.RuntimeArtifact,

                fn deinit(self: *WorkView) void {
                    releaseRuntime(self.host, self.artifact);
                    if (self.selected) |*item| item.deinit();
                    self.work.deinit();
                    self.parent.deinit();
                }
            };
        }
        fn inspectWork(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            command: WorkCommand,
        ) !WorkView {
            var selected: ?SelectedRuntime = if (command.runtime == .selected) try governedRuntime(
                self,
                a,
                task_id,
                try wp.identity(command.runtime.selected, .runtime),
                null,
            ) else null;
            errdefer if (selected) |*item| item.deinit();
            var parent = try self.task(a, task_id);
            errdefer parent.deinit();
            if (workspaceParentStopped(self, parent.value)) return error.InvalidState;
            var work = try runtimeWork(self, a, task_id, command.expected);
            errdefer work.deinit();
            try requireRealizable(self, a, work.value, command, selected);
            const host = self.recordingHost();
            const artifact = if (selected) |item|
                try host.copyRuntime(item.admitted)
            else
                try self.roots.retainRuntime();
            errdefer releaseRuntime(host, artifact);
            const prior = try producerRoot(
                self,
                a,
                task_id,
                work.value.runtime,
                work.value.program,
                .inspection,
            );
            try requireCompatibleRoots(self, a, prior, try host.approvedRootIdentity(artifact));
            return .{
                .parent = parent,
                .work = work,
                .selected = selected,
                .target = if (selected) |item|
                    try workspace.runtimeSelection(a, item.record.value)
                else
                    null,
                .host = host,
                .artifact = artifact,
            };
        }
        fn requireRealizable(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            command: WorkCommand,
            selected: ?SelectedRuntime,
        ) !void {
            if (work.guard != null) return error.GuardActive;
            if (work.outer_operation != null) return error.GuestCutUnavailable;
            if (work.realization_revision != command.realization_revision)
                return error.StaleRevision;
            try observerAdvanceAllowed(self, a, work);
            const item = selected orelse return;
            if (contracts.eql(item.record.value.program, work.program)) return;
            var program = try self.workspaceProgram(a, work.task, work.program);
            defer program.deinit();
            var origin = try self.workspaceProgram(a, work.task, item.record.value.program);
            defer origin.deinit();
            if (!std.meta.eql(origin.value.description.image, program.value.description.image))
                return error.InvalidRuntime;
        }
        fn workKey(
            a: std.mem.Allocator,
            ticket: state.Digest,
            work: workspace.Work,
            eligible: state.Digest,
        ) !state.Digest {
            const row = try contracts.encodeOwned(workspace.Work, a, work);
            defer a.free(row);
            var hash = Sha256.init(.{});
            hash.update("protean.realization.work/1\x00");
            hash.update(&ticket);
            hash.update(&eligible);
            hash.update(row);
            var digest: state.Digest = undefined;
            hash.final(&digest);
            return digest;
        }
        fn workInput(
            self: *Self,
            a: std.mem.Allocator,
            view: *WorkView,
            eligible: Eligibility,
        ) !realization.Input {
            const work = view.work.value;
            const driver = try workspaceResident(self, a, &view.parent.value, work);
            if (driver.attemptOpen()) return error.GuestCutUnavailable;
            const provenance = runtimeProvenance(work);
            var program = try self.workspaceProgram(a, work.task, work.program);
            defer program.deinit();
            const image = try store(self).objectContent(a, program.value.description.image, null);
            errdefer a.free(image.bytes);
            const parked = switch (try driver.publishCapsule(a, .outer_execution, provenance)) {
                .ok => |receipt| receipt.capsule,
                .refused => |why| return driver.failed(why),
            };
            errdefer a.free(parked);
            const source = switch (try driver.runtimeBytes(a)) {
                .ok => |bytes| bytes,
                .refused => |why| return driver.failed(why),
            };
            errdefer a.free(source);
            return .{
                .image = image,
                .parked = parked,
                .source = source,
                .target = try view.host.encodeRuntime(view.artifact, a),
                .provenance = provenance,
                .issuer = eligible.issuer,
                .fences = eligible.fences,
                .checks = self.workChecks(),
            };
        }
        fn commitWork(
            self: *Self,
            a: std.mem.Allocator,
            view: *WorkView,
            order: realization.Order,
            publication: realization.Publication,
        ) !Admission {
            const work = view.work.value;
            try store(self).begin();
            defer store(self).rollback();
            const source_code = try store(self).putObject(publication.source_code);
            const target_code = try store(self).putObject(publication.target_code);
            const before = try store(self).putObject(publication.source);
            const after = try store(self).putObject(publication.target);
            var next = work;
            next.runtime = view.target;
            next.runtime_capsule = after;
            next.runtime_trace = null;
            next.runtime_dependencies = .{
                .items = try capsuleDependencies(a, publication.target),
            };
            defer a.free(next.runtime_dependencies.items);
            next.realization_revision = try std.math.add(u64, next.realization_revision, 1);
            next.control_revision = try std.math.add(u64, next.control_revision, 1);
            next.event_watermark = view.parent.value.event_high + 1;
            if (self.certifier) |owner| try owner.clearPendingDrop(
                certification.request_stage.Publisher.of(
                    .{ .task = next.task, .work = next.id },
                    .work,
                ),
            );
            try writeWorkspaceWork(self, &next, .replace);
            const dependencies = [_]state.Reference{
                source_code,
                target_code,
                next.runtime_dependencies.items[1],
            };
            const snapshot =
                try snapshotRecord(self, workspace.Work, a, "workspace_work", next.id, next.task);
            const admitted = try workspaceCommit(
                self,
                a,
                view.parent.value,
                order.operation,
                order.request,
                next.id,
                .work,
                snapshot,
                .{ .realize = .{
                    .execution = work.execution_revision,
                    .control = work.control_revision,
                    .realization = work.realization_revision,
                    .runtime = view.target,
                    .source = before,
                    .target = after,
                    .dependencies = .{ .items = &dependencies },
                } },
            );
            Scheduling.unpace(self, .{ .task = next.task, .work = next.id });
            return admitted;
        }
        const ControllerView = controllerViewType();
        fn controllerViewType() type {
            return struct {
                parent: contracts.Decoded(state.Task),
                cut: wc.ControllerCut,
                image: state.Reference,
                selected: ?SelectedRuntime,
                target: ?state.Reference,
                host: *kosmos.Host,
                artifact: kosmos.RuntimeArtifact,

                fn deinit(self: *ControllerView) void {
                    releaseRuntime(self.host, self.artifact);
                    if (self.selected) |*item| item.deinit();
                    self.parent.deinit();
                }
            };
        }
        fn inspectController(
            self: *Self,
            a: std.mem.Allocator,
            order: realization.Order,
            command: ControllerCommand,
        ) !ControllerView {
            try requireCustody(self, a, order.task, null);
            var parent = try self.task(a, order.task);
            errdefer parent.deinit();
            const cut = try requireControllerCut(self, a, order.operation, parent.value, command);
            const image = try rootImage(self, a, parent.value);
            var selected: ?SelectedRuntime = if (command.runtime == .selected)
                try governedRuntime(
                    self,
                    a,
                    order.task,
                    try wp.identity(command.runtime.selected, .runtime),
                    null,
                )
            else
                null;
            errdefer if (selected) |*item| item.deinit();
            const target = if (selected) |item|
                try workspace.runtimeSelection(a, item.record.value)
            else
                null;
            const host = self.recordingHost();
            const artifact = if (selected) |item| copied: {
                var program = try self.workspaceProgram(a, order.task, item.record.value.program);
                defer program.deinit();
                if (!contracts.eql(image, program.value.description.image))
                    return error.InvalidRuntime;
                break :copied try host.copyRuntime(item.admitted);
            } else try self.roots.retainRuntime();
            errdefer releaseRuntime(host, artifact);
            const next = try host.approvedRootIdentity(artifact);
            const prior = try producerRoot(
                self,
                a,
                order.task,
                parent.value.controller_runtime,
                null,
                .inspection,
            );
            try requireCompatibleRoots(self, a, prior, next);
            return .{
                .parent = parent,
                .cut = cut,
                .image = image,
                .selected = selected,
                .target = target,
                .host = host,
                .artifact = artifact,
            };
        }
        fn requireControllerCut(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            parent: state.Task,
            command: ControllerCommand,
        ) !wc.ControllerCut {
            if (workspaceParentStopped(self, parent)) return error.InvalidState;
            if (parent.controller_succession != null) return error.ControllerHandoffPending;
            const cut = try controllerRealizationCut(self, a, operation_id, parent, command);
            if (cut.epoch != parent.controller_epoch or
                cut.execution_revision != parent.execution_revision or
                cut.realization_revision != parent.realization_revision)
                return error.StaleRevision;
            var pending = try rootOperation(self, a, parent);
            defer if (pending) |*value| value.deinit();
            if (pending != null and pending.?.value.pending != null)
                return error.GuestCutUnavailable;
            if (self.namespace.services.holdsRoot(parent.id))
                return error.GuestCutUnavailable;
            try requireControllerRealizationOccurrence(self, a, parent, operation_id);
            return cut;
        }
        const ControllerCut = struct {
            controller: ?state.Digest,
            controller_epoch: u64,
            execution_revision: u64,
            realization_revision: u64,
            checkpoint: state.Reference,
            image: state.Digest,
            controller_runtime: ?state.Digest,
            current_occurrence: ?state.Digest,
        };
        fn controllerKey(
            a: std.mem.Allocator,
            ticket: state.Digest,
            view: ControllerView,
            eligible: state.Digest,
        ) !state.Digest {
            const parent = view.parent.value;
            const cut = try contracts.encodeOwned(ControllerCut, a, .{
                .controller = parent.controller,
                .controller_epoch = parent.controller_epoch,
                .execution_revision = parent.execution_revision,
                .realization_revision = parent.realization_revision,
                .checkpoint = parent.checkpoint,
                .image = view.image.digest,
                .controller_runtime = if (parent.controller_runtime) |ref| ref.digest else null,
                .current_occurrence = parent.current_occurrence,
            });
            defer a.free(cut);
            var hash = Sha256.init(.{});
            hash.update("protean.realization.controller/2\x00");
            hash.update(&ticket);
            hash.update(&eligible);
            hash.update(cut);
            var digest: state.Digest = undefined;
            hash.final(&digest);
            return digest;
        }
        fn controllerInput(
            self: *Self,
            a: std.mem.Allocator,
            view: *ControllerView,
            eligible: Eligibility,
        ) !realization.Input {
            const root = try resident(self, a, &view.parent.value);
            if (root.attemptOpen()) return error.GuestCutUnavailable;
            const provenance = rootProvenance(view.parent.value);
            const image = try store(self).objectContent(a, view.image, null);
            errdefer a.free(image.bytes);
            const parked = try root.parkCapsule(a, provenance);
            errdefer a.free(parked);
            const source = switch (try root.runtimeBytes(a)) {
                .ok => |bytes| bytes,
                .refused => |why| return root.failed(why),
            };
            errdefer a.free(source);
            return .{
                .image = image,
                .parked = parked,
                .source = source,
                .target = try view.host.encodeRuntime(view.artifact, a),
                .provenance = provenance,
                .issuer = eligible.issuer,
                .fences = eligible.fences,
                .checks = self.workChecks(),
            };
        }
        fn commitController(
            self: *Self,
            a: std.mem.Allocator,
            view: *ControllerView,
            command: ControllerCommand,
            order: realization.Order,
            publication: realization.Publication,
        ) !Admission {
            const parent = view.parent.value;
            try store(self).begin();
            defer store(self).rollback();
            const dependencies = [_]state.Reference{
                try store(self).putObject(publication.source_code),
                try store(self).putObject(publication.target_code),
                view.image,
            };
            const fact: workspace.ControllerRealization = .{
                .command = command,
                .cut = view.cut,
                .occurrence = parent.current_occurrence,
                .controller = parent.controller,
                .checkpoint = parent.checkpoint,
                .runtime = view.target,
                .source = try store(self).putObject(publication.source),
                .target = try store(self).putObject(publication.target),
                .dependencies = .{ .items = &dependencies },
            };
            const bytes = try contracts.encodeOwned(workspace.ControllerRealization, a, fact);
            defer a.free(bytes);
            const observation = try store(self).putObject(bytes);
            var next = parent;
            next.controller_runtime = view.target;
            next.realization_revision = try std.math.add(u64, next.realization_revision, 1);
            if (self.certifier) |owner| try owner.clearPendingDrop(.{ .task = next.id });
            const admitted = try workspaceCommit(
                self,
                a,
                next,
                order.operation,
                order.request,
                rootIdentity(next.id),
                .controller,
                observation,
                .{ .realize_controller = fact },
            );
            Scheduling.unpace(self, .{ .task = next.id });
            return admitted;
        }
        fn requireControllerRealizationOccurrence(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_id: []const u8,
        ) !void {
            if (parent.current_occurrence) |id| {
                var current = try Records.read(self, a, .occurrence, id, parent.id);
                defer current.deinit();
                if (current.value.state == .unknown) return error.UnresolvedDelivery;
                if (current.value.state == .dispatching) {
                    if (!same(operation_id, &std.fmt.bytesToHex(id, .lower)))
                        return error.UnresolvedDelivery;
                    const bytes =
                        try store(self).object(a, current.value.request_object, null);
                    defer a.free(bytes);
                    var request_value =
                        try data.invocation.decode(data.invocation.Request, a, bytes);
                    defer request_value.deinit();
                    const entry = try self.handlers.resolve(
                        request_value.value,
                        try occurrenceImage(self, a, parent, current.value),
                    );
                    if (entry.declaration.kind != .workspace) return error.UnresolvedDelivery;
                }
                if (current.value.residual != null or current.value.work != null)
                    return error.InvalidState;
            }
        }
        pub fn capsuleDependencies(a: std.mem.Allocator, bytes: []const u8) ![]state.Reference {
            var decoded = try task_types.readCapsule(a, bytes);
            defer decoded.deinit();
            const rec = decoded.value.record;
            try checkCapsuleDependencies(
                rec.contract,
                rec.artifact,
                rec.guest.image,
                rec.dependencies,
            );
            const refs = try a.alloc(state.Reference, rec.dependencies.len);
            for (refs, rec.dependencies) |*out, ref| out.* = .{
                .digest = ref.digest,
                .bytes = ref.bytes,
            };
            return refs;
        }
        pub fn validatePublishedCapsule(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            ref: state.Reference,
            expected_runtime: ?state.Reference,
        ) !void {
            return validatePublishedCapsuleTrace(self, a, work, ref, expected_runtime, null, null);
        }
        pub fn validatePublishedCapsuleTrace(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            ref: state.Reference,
            expected_runtime: ?state.Reference,
            trace: ?kosmos.Instrumentation.Output,
            pending_operation: ?workspace.OuterOperation,
        ) !void {
            const bytes = try store(self).object(a, ref, null);
            defer a.free(bytes);
            var envelope = try task_types.readCapsule(a, bytes);
            defer envelope.deinit();
            const record_value = envelope.value.record;
            try validateCapsuleProvenance(work, record_value);
            const image = try capsuleImage(self, a, work, record_value);
            defer a.free(image);
            const runtime_ref: state.Reference = .{
                .digest = record_value.artifact.digest,
                .bytes = record_value.artifact.bytes,
            };
            const code = try store(self).object(a, runtime_ref, null);
            defer a.free(code);
            const host = self.recordingHost();
            const selected = try selectCapsuleRuntime(self, a, work, runtime_ref, expected_runtime);
            defer releaseRuntime(host, selected);
            try validateProducer(self, a, selected, record_value);
            const approval = try host.approval(selected, a);
            // Kosmos always runs an authored root on the base evaluator. A saved
            // pair would incorrectly attribute the resumed turn to compiled code.
            if (approval.producer == .authored and
                turn_verdict.pendingPair(pending_operation) != null) return error.InvalidArchive;
            const policy = approval.policy();
            const prepared = try host.prepareWithRuntime(self.allocator, image, selected, policy);
            defer releasePrepared(host, prepared);
            try validateCapsuleOperation(
                self,
                a,
                work,
                ref,
                trace,
                pending_operation,
                record_value,
                envelope.value.command,
            );
            var context: u8 = 0;
            const candidate = try host.restoreCapsule(
                prepared,
                self.allocator,
                bytes,
                .{ .context = &context, .claim = inspectCapsule },
                null,
                policy,
            );
            defer host.discardResident(candidate) catch @panic("invalid validation candidate");
            if (pending_operation != null) return;
            try validateCapsuleCheckpoint(
                host.package(),
                a,
                work,
                candidate,
                selected,
                record_value,
                trace,
            );
        }
        fn capsuleImage(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            capsule: kosmos.Capsule.Record,
        ) ![]u8 {
            var program = try self.workspaceProgram(a, work.task, work.program);
            defer program.deinit();
            const image = program.value.description.image;
            if (!contracts.eql(capsule.guest.image.digest, image.digest) or
                capsule.guest.image.bytes != image.bytes)
                return error.InvalidArchive;
            return store(self).object(a, image, null);
        }
        pub fn validateOuterControl(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            pending: workspace.OuterOperation,
            encoded: []const u8,
        ) !void {
            const bytes = try store(self).object(a, pending.control, null);
            defer a.free(bytes);
            var accepted = try contracts.decodeOwned(data.invocation.Control, a, bytes);
            defer accepted.deinit();
            var issued = try task_types.readCapsuleCommand(a, encoded);
            defer issued.deinit();
            if (issued.value != .advance or issued.value.advance.quantum != pending.guest_quantum or
                (pending.guest_quantum == 0 and accepted.value != .reply))
                return error.InvalidArchive;
            const actual = issued.value.advance.control;
            switch (accepted.value) {
                .none => if (actual != .none or work.outcome_kind != .progressed)
                    return error.InvalidArchive,
                .resume_yield => if (actual != .resume_yield or work.outcome_kind != .yielded)
                    return error.InvalidArchive,
                .cancel => |reason| {
                    const saved = work.cancellation orelse return error.InvalidArchive;
                    if (actual != .cancel or reason != .text or !same(reason.text, saved.bytes) or
                        !data.record.equal(data.invocation.Reason, reason, actual.cancel))
                        return error.InvalidArchive;
                },
                .reply => |reply| {
                    if (actual != .answer or work.outcome_kind != .requested)
                        return error.InvalidArchive;
                    var response = try data.invocation.decode(data.invocation.Result, a, reply);
                    defer response.deinit();
                    var occurrence_value = try Records.read(
                        self,
                        a,
                        .occurrence,
                        work.current_occurrence orelse return error.InvalidArchive,
                        work.task,
                    );
                    defer occurrence_value.deinit();
                    const value = occurrence_value.value;
                    const acquisition = switch (value.state) {
                        .settled_reply => |acquired| acquired,
                        .admitted => |admitted| if (admitted ==
                            .reply) admitted.reply else return error.InvalidArchive,
                        else => return error.InvalidArchive,
                    };
                    if (!std.meta.eql(value.work, work.id) or
                        !std.meta.eql(value.request, response.value.request_identity) or
                        !std.meta.eql(acquisition.reply, storage.digest(reply)) or
                        !same(actual.answer, response.value.value)) return error.InvalidArchive;
                },
            }
        }
        pub fn validateRuntimeSwitch(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            item: state.WorkPublication,
            prior: state.WorkPublication,
            command: @FieldType(workspace.PublicationCommand, "realize"),
        ) !void {
            var current = try self.workspaceWork(a, task_id, item.work);
            defer current.deinit();
            var work = current.value;
            try requireCompatibleRoots(
                self,
                a,
                try producerRoot(self, a, task_id, prior.runtime, work.program, .inspection),
                try producerRoot(self, a, task_id, item.runtime, work.program, .inspection),
            );
            work.checkpoint = prior.checkpoint orelse return error.InvalidArchive;
            try validatePublishedCapsule(self, a, work, command.source, prior.runtime);
            try validatePublishedCapsule(self, a, work, command.target, item.runtime);
            const before_bytes = try store(self).object(a, command.source, null);
            defer a.free(before_bytes);
            const after_bytes = try store(self).object(a, command.target, null);
            defer a.free(after_bytes);
            var before = try task_types.readCapsule(a, before_bytes);
            defer before.deinit();
            var after = try task_types.readCapsule(a, after_bytes);
            defer after.deinit();
            const source_record = before.value.record;
            const target_record = after.value.record;
            if (source_record.kind != .guest_cut or target_record.kind != .guest_cut or
                !same(before.value.checkpoint, after.value.checkpoint) or
                !std.meta.eql(source_record.checkpoint.digest, work.checkpoint.digest) or
                source_record.checkpoint.bytes != work.checkpoint.bytes or
                source_record.guest_revision != target_record.guest_revision or
                source_record.outer_revision == std.math.maxInt(u64) or
                target_record.outer_revision != source_record.outer_revision + 1)
                return error.InvalidArchive;
            const dependencies = [_]state.Reference{
                .{ .digest = source_record.artifact.digest, .bytes = source_record.artifact.bytes },
                .{ .digest = target_record.artifact.digest, .bytes = target_record.artifact.bytes },
                .{
                    .digest = target_record.guest.image.digest,
                    .bytes = target_record.guest.image.bytes,
                },
            };
            if (command.dependencies.items.len != dependencies.len) return error.InvalidArchive;
            for (dependencies, command.dependencies.items) |wanted, actual| if (!std.meta.eql(
                wanted,
                actual,
            )) return error.InvalidArchive;
        }
    };
}
