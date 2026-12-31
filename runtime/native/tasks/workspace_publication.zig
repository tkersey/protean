const std = @import("std");
const contracts = @import("protean_contracts");
const evaluator = @import("protean_evaluator");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const workspace = @import("../workspace_state.zig");
const certification = @import("../certification.zig");
const instrument = @import("../workspace_instrument.zig");
const wp = @import("../workspace_projection.zig");
const task_types = @import("types.zig");
const Admission = task_types.Admission;
const Work = task_types.Work;
const name = task_types.name;
const operation = task_types.operation;
const same = task_types.same;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const prepareCommit = prepareWorkspaceCommitPublication;
        const hasFrozenCustody = Lifecycle.hasFrozenCustody;
        const hasLocalCustody = Lifecycle.hasLocalCustody;
        const persistScheduled = Records.persistScheduled;
        const publicationReadsController = Replay.publicationReadsController;
        const replay = Records.replay;
        const requireCustody = Lifecycle.requireCustody;
        const residualPublication = Residuals.residualPublication;
        const store = Lifecycle.store;
        const subjectPublicationEvent = Records.subjectPublicationEvent;
        const unclaim = Scheduling.unclaim;
        const validateControllerInteraction = ControllerProtocol.validateControllerInteraction;
        const validateControllerResidual = Residuals.validateControllerResidual;
        const validateControllerSuccession = SuccessionValidation.validateControllerSuccession;
        const workspaceOuterCursor = Observers.workspaceOuterCursor;
        const workspaceParentStopped = Access.workspaceParentStopped;
        const workspaceRunnable = Execution.workspaceRunnable;
        const workspaceSettled = Tasks.workspaceSettled;
        const workspaceSnapshotAccess = Inspection.workspaceSnapshotAccess;
        const workspaceStartAdmitted = Start.workspaceStartAdmitted;
        const workspaceStoreProgram = Programs.workspaceStoreProgram;
        const workspaceValueReference = Contexts.workspaceValueReference;
        const ControllerProtocol = @import("controller_protocol.zig").Operations(Types, Self);
        const Residuals = @import("controller_residuals.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const SuccessionValidation = @import("succession_validation.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Contexts = @import("workspace_contexts.zig").Operations(Types, Self);
        const Projections = @import("workspace_projections.zig").Operations(Types, Self);
        const Execution = @import("workspace_execution.zig").Operations(Types, Self);
        const Inspection = @import("workspace_inspection.zig").Operations(Types, Self);
        const Observers = @import("workspace_observers.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Replay = @import("workspace_replay.zig").Operations(Types, Self);
        const Snapshots = @import("workspace_snapshots.zig").Operations(Types, Self);
        const Start = @import("workspace_start.zig").Operations(Types, Self);
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);

        pub fn commitControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            prior: workspace.WorkObservation,
            issued: Refusals.Command,
            observer: enum { free, blocked, supersedes },
        ) !?Admission {
            const command = issued.command.?;
            const selected = if (command == .control)
                command.control.command.cancellationReason()
            else
                null;
            var value = prior.work;
            const next = if (observer == .free)
                try Execution.retainedControl(self, a, prior, command, null) orelse return null
            else blk: {
                if (command != .control or command.control.command != .cancel)
                    return error.InvalidState;
                break :blk @import("work_continuation.zig").Next.observing(value);
            };
            if (selected) |reason| {
                value.floor = try Refusals.floorGuard(self, a, value.floor, value.guard);
                value.guard = null;
                value.cancellation = value.cancellation orelse reason;
                if (observer == .supersedes and value.cut.?.class == null)
                    @import("turn_verdict.zig").endOuter(&value, value.floor);
            } else if (command == .pump or command.control.command == .advance)
                try requireCustody(self, a, parent.id, value.id);
            value.control_revision = try std.math.add(u64, value.control_revision, 1);
            value.event_watermark = try std.math.add(u64, parent.event_high, 1);
            try store(self).begin();
            defer store(self).rollback();
            if (selected != null and (prior.work.cancellation == null or observer == .supersedes))
                try Execution.clearWorkPendingDrop(self, value.task, value.id);
            try next.install(store(self), &value);
            try writeWorkspaceWork(self, &value, .replace);
            const admitted = try workspaceCommit(
                self,
                a,
                parent,
                issued.operation_id,
                issued.request,
                value.id,
                .work,
                try Records.snapshotRecord(
                    self,
                    workspace.Work,
                    a,
                    "workspace_work",
                    value.id,
                    value.task,
                ),
                command,
            );
            if (selected != null) {
                const subject: workspace.Subject = .{ .task = value.task, .work = value.id };
                if (self.namespace.services.find(subject)) |active| active.cancel_requested = true;
            }
            return admitted;
        }
        pub fn workspaceCommit(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            operation_id: ?[]const u8,
            request: state.Digest,
            identity: state.Digest,
            kind: @FieldType(contracts.workspace.Ref, "kind"),
            observation: state.Reference,
            command: ?workspace.PublicationCommand,
        ) !Admission {
            return workspaceCommitRelated(
                self,
                a,
                try Revision.next(initial),
                operation_id,
                request,
                identity,
                kind,
                observation,
                null,
                command,
            );
        }
        pub const Revision = struct {
            initial: state.Task,
            current: state.Task,

            pub fn next(initial: state.Task) !Revision {
                var current = initial;
                current.revision = try std.math.add(u64, initial.revision, 1);
                return .{ .initial = initial, .current = current };
            }
        };

        pub fn workspaceCommitRelated(
            self: *Self,
            a: std.mem.Allocator,
            revision: Revision,
            operation_id: ?[]const u8,
            request: state.Digest,
            identity: state.Digest,
            kind: @FieldType(contracts.workspace.Ref, "kind"),
            observation: state.Reference,
            related: ?state.Digest,
            command: ?workspace.PublicationCommand,
        ) !Admission {
            const initial = revision.initial;
            var parent = revision.current;
            const event_data = try std.fmt.allocPrint(a, "{{\"workspace_id\":\"{s}\"}}", .{
                std.fmt.bytesToHex(identity, .lower),
            });
            defer a.free(event_data);
            var commit: WorkspaceCommitPublication = .{ .frozen = observation };
            defer if (commit.decoded_work) |*work| work.deinit();
            defer if (commit.related_work) |*work| work.deinit();
            const key = if (operation_id) |op| try Records.issuedKey(self, a, op) else null;
            var receipt_id: state.Digest = undefined;
            if (key != null and key.?.owner) {
                receipt_id = key.?.identity(request);
            } else try self.io.randomSecure(&receipt_id);
            try prepareCommit(self, a, parent.id, identity, kind, observation, related, &commit);
            try publishWorkspaceCommitEvent(
                self,
                a,
                initial,
                &parent,
                operation_id,
                event_data,
                command,
                &commit,
            );
            const saved: state.Receipt = .{
                .id = receipt_id,
                .client_operation_id = try name(operation_id orelse "workspace.progress"),
                .method = .workspace,
                .request_digest = request,
                .task = parent.id,
                .revision = parent.revision,
                .disposition = .accepted,
                .workspace = identity,
                .workspace_kind = kind,
                .workspace_observation = commit.frozen,
            };
            if (key) |issued| {
                const bytes = try contracts.encodeOwned(state.Receipt, a, saved);
                defer a.free(bytes);
                try store(self).putReceipt(issued.bytes(), request, bytes);
            }
            try scheduleWorkspaceCommit(
                self,
                a,
                parent,
                initial.revision,
                identity,
                kind,
                commit.decoded_work,
            );
            return .{ .receipt = saved, .replayed = false };
        }
        pub fn workspaceDelegate(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            authorized: workspace.Authorized,
        ) !Admission {
            const prior_issuer = Records.issue(self, operation_id);
            defer self.owner_operation = prior_issuer;
            const selection = authorized.command.work.delegate;
            const Request = workspace.DelegationRequest;
            const request = try operation(Request, a, .{ .task = task_id, .command = selection });
            if (try replay(self, a, operation_id, request)) |prior| return prior;
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            if (workspaceParentStopped(self, parent.value)) return error.InvalidState;
            const parent_occurrence = parent.value.current_occurrence orelse
                return error.InvalidDelegation;
            const operation_name = std.fmt.bytesToHex(parent_occurrence, .lower);
            if (!same(operation_id, &operation_name)) return error.InvalidDelegation;
            var original = try Records.read(self, a, .occurrence, parent_occurrence, task_id);
            defer original.deinit();
            if (original.value.work != null or original.value.state != .ready)
                return error.InvalidDelegation;
            const target_id = try wp.identity(selection.expected.work, .work);
            try requireCustody(self, a, task_id, target_id);
            var target = try self.workspaceWork(a, task_id, target_id);
            defer target.deinit();
            if (target.value.execution_revision != selection.expected.execution_revision or
                target.value.control_revision != selection.expected.control_revision)
                return error.StaleRevision;
            if (target.value.terminal() or target.value.cancellation != null)
                return error.InvalidState;
            const port_ref = target.value.current_port orelse return error.NoExposedPort;
            var port = try contracts.decodeOwned(
                workspace.Port,
                a,
                try store(self).object(a, port_ref, null),
            );
            defer port.deinit();
            try validateDelegatePort(self, a, task_id, selection, port.value);
            return publishWorkspaceDelegation(
                self,
                a,
                operation_id,
                task_id,
                authorized,
                parent.value,
                original.value,
                target.value,
                port.value,
                port_ref,
                request,
            );
        }
        pub fn resolveSchedule(
            self: *Self,
            work: *const workspace.Work,
            proposed: anytype,
        ) !void {
            const verdict = @import("turn_verdict.zig");
            if (!verdict.mayWaitForPort(work.*, proposed.schedule, proposed.blocker)) return;
            if (@TypeOf(proposed.*) == workspace.Work) {
                const id = work.current_occurrence orelse return error.CorruptState;
                var pending = try Records.read(self, self.allocator, .occurrence, id, work.task);
                defer pending.deinit();
                if (pending.value.state != .ready or
                    !try storage.Cleanup.protectedAt(store(self), work.*, pending.value)) return;
            } else {
                if (proposed.delivery != .ready or !try storage.Cleanup.active(store(self), work.*))
                    return;
            }
            proposed.schedule = .parked;
            if (proposed.blocker == .observation_blocked) proposed.blocker = null;
        }

        pub fn writeWorkspaceWork(
            self: *Self,
            work: *workspace.Work,
            mode: enum { create, replace, retained, guard, hold, refusal },
        ) !void {
            try resolveSchedule(self, work, work);
            if (mode != .guard) {
                try Lifecycle.dropTurn(self, .{ .task = work.task, .work = work.id });
                work.outer_cursor = try workspaceOuterCursor(work.*);
            }
            switch (mode) {
                .create => try store(self).createRecord(
                    workspace.Work,
                    "workspace_work",
                    work.id,
                    work.task,
                    work.*,
                ),
                .replace => try putWorkspaceWork(self, work.*, .ordinary),
                .retained, .guard => try putWorkspaceWork(self, work.*, .retained),
                .hold => try putWorkspaceWork(self, work.*, .hold),
                .refusal => try putWorkspaceWork(self, work.*, .refusal),
            }
        }
        fn putWorkspaceWork(
            self: *Self,
            work: workspace.Work,
            mode: enum { ordinary, retained, hold, refusal },
        ) !void {
            const Row = workspace.Work;
            const a = self.allocator;
            var prior: ?contracts.Decoded(Row) = if (self.certifier != null or mode != .refusal)
                try Programs.retainedWorkspaceWork(self, a, work.task, work.id)
            else
                null;
            defer if (prior) |*held| held.deinit();
            try store(self).putTurnRecord(Row, "workspace_work", work.id, work.task, work);
            const stored = prior orelse return;
            const advanced = stored.value.control_revision != work.control_revision;
            const stage = certification.request_stage;
            switch (mode) {
                .ordinary => if (advanced)
                    try stage.supersedeWork(self.namespace, self.certifier, work),
                .retained => try stage.retainWork(self.namespace, self.certifier, &work, advanced),
                .hold => if (state.Blocker.certificationDecided(work.blocker))
                    try stage.supersedeWork(self.namespace, self.certifier, work),
                .refusal => {},
            }
            const owner = self.certifier orelse return;
            const keys = certification.workAttempts;
            const before = keys(stored.value);
            const after = keys(work);
            try Lifecycle.discardDisplaced(
                self,
                .{ .task = work.task, .work = work.id },
                &before,
                &after,
            );
            const subject: certification.Subject = .{ .task = work.task, .work = work.id };
            try owner.retireDisplaced(subject, &before, &after);
        }
        pub fn observe(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
        ) !workspace.WorkObservation {
            var observed: workspace.WorkObservation = .{ .work = work, .occurrence = null };
            if (work.current_occurrence) |id| {
                var pending = try Records.read(self, a, .occurrence, id, work.task);
                defer pending.deinit();
                observed.occurrence = pending.value;
            }
            return observed;
        }
        pub fn publishObservation(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work: workspace.Work,
            publication: *state.WorkPublication,
        ) !state.Reference {
            if (!contracts.eql(task_id, work.task)) return error.InvalidState;
            const observed = try observe(self, a, work);
            const snapshot = try contracts.encodeOwned(workspace.WorkObservation, a, observed);
            defer a.free(snapshot);
            const frozen = try store(self).putObject(snapshot);
            publication.* = Access.publicationOf(observed, frozen.digest);
            return frozen;
        }
        fn prepareWorkspaceCommitPublication(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            identity: state.Digest,
            kind: @FieldType(contracts.workspace.Ref, "kind"),
            observation: state.Reference,
            related: ?state.Digest,
            publication: *WorkspaceCommitPublication,
        ) !void {
            if (kind == .work) {
                const bytes = try store(self).object(a, observation, null);
                defer a.free(bytes);
                publication.decoded_work = try contracts.decodeOwned(workspace.Work, a, bytes);
                publication.frozen = try publishObservation(
                    self,
                    a,
                    task_id,
                    publication.decoded_work.?.value,
                    &publication.publications[publication.publication_count],
                );
                publication.publication_count += 1;
            }
            if (kind == .residual) {
                var saved_residual =
                    try Records.read(self, a, .controller_residual, identity, task_id);
                defer saved_residual.deinit();
                publication.residuals[0] =
                    .{ .residual = try residualPublication(self, a, saved_residual.value) };
                publication.residual_count = 1;
            }
            if (related) |id| {
                publication.related_work = try Programs.retainedWorkspaceWork(self, a, task_id, id);
                _ = try publishObservation(
                    self,
                    a,
                    task_id,
                    publication.related_work.?.value,
                    &publication.publications[publication.publication_count],
                );
                publication.publication_count += 1;
            }
        }
        const WorkspaceCommitPublication = workspaceCommitPublicationType();
        fn workspaceCommitPublicationType() type {
            return struct {
                publications: [2]state.WorkPublication = undefined,
                publication_count: usize = 0,
                residuals: [1]state.SubjectPublication = undefined,
                residual_count: usize = 0,
                frozen: state.Reference,
                decoded_work: ?contracts.Decoded(workspace.Work) = null,
                related_work: ?contracts.Decoded(workspace.Work) = null,
            };
        }
        fn scheduleWorkspaceCommit(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial_revision: u64,
            identity: state.Digest,
            kind: @FieldType(contracts.workspace.Ref, "kind"),
            decoded_work: ?contracts.Decoded(workspace.Work),
        ) !void {
            var scheduled: [1]workspace.Subject = undefined;
            var scheduled_count: usize = 0;
            var stopped: ?workspace.Subject = null;
            if (decoded_work) |work| {
                const subject: workspace.Subject = .{ .task = parent.id, .work = work.value.id };
                if (try workspaceRunnable(self, a, parent, work.value)) {
                    scheduled[scheduled_count] = subject;
                    scheduled_count += 1;
                } else stopped = subject;
            } else if (kind == .residual) {
                var residual = try Records.read(self, a, .controller_residual, identity, parent.id);
                defer residual.deinit();
                const subject: workspace.Subject = .{ .task = parent.id, .residual = identity };
                if (residual.value.schedule == .queued) {
                    scheduled[scheduled_count] = subject;
                    scheduled_count += 1;
                } else stopped = subject;
            }
            const disposed = if (try hasLocalCustody(self, a, parent.id, null) or
                try hasFrozenCustody(self, a, parent.id, null))
                parent.terminal() and try self.taskCleanupComplete(a, parent)
            else
                try workspaceSettled(self, a, parent.id, .disposed, false);
            try persistScheduled(
                self,
                a,
                parent,
                initial_revision,
                "workspace.publish",
                .acquire,
                scheduled[0..scheduled_count],
            );
            if (stopped) |subject| Scheduling.withdraw(self, subject);
            if (disposed) unclaim(self, parent.id);
        }
        fn validateDelegatePort(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            selection: anytype,
            port: workspace.Port,
        ) !void {
            const selected_port = switch (selection.interpretation) {
                .model => |v| v.port,
                .snapshot => |v| v.port,
                .none => return error.InvalidDelegation,
            };
            const generation = switch (selection.interpretation) {
                .model => |v| v.generation,
                .snapshot => |v| v.generation,
                .none => unreachable,
            };
            if (!std.meta.eql(try wp.identity(selected_port, .port), port.id) or
                generation != port.generation or port.interface.class == .observation)
                return error.StaleOccurrence;
            var pending = try Records.read(self, a, .occurrence, port.occurrence, task_id);
            defer pending.deinit();
            if (pending.value.state != .ready) return error.UnsettledOccurrence;
        }
        fn delegationDigest(
            self: *Self,
            domain: []const u8,
            task_id: state.TaskId,
            operation_id: []const u8,
            request: state.Digest,
        ) state.Digest {
            const DelegationIdentity = struct {
                domain: []const u8,
                namespace: state.Digest,
                task: state.TaskId,
                operation: []const u8,
                request: state.Digest,
            };
            return evaluator.recordDigest(DelegationIdentity, .{
                .domain = domain,
                .namespace = self.namespace.identity,
                .task = task_id,
                .operation = operation_id,
                .request = request,
            });
        }

        fn delegationRecord(
            self: *Self,
            operation_id: []const u8,
            task_id: state.TaskId,
            authorized: workspace.Authorized,
            parent: state.Task,
            original: occurrence.Occurrence,
            target: workspace.Work,
            port: workspace.Port,
            port_ref: state.Reference,
            request: state.Digest,
            kind: instrument.Kind,
            inputs: []const state.Reference,
            context_ref: ?state.Reference,
        ) !workspace.Delegation {
            const selection = authorized.command.work.delegate;
            return .{
                .id = delegationDigest(
                    self,
                    "protean.delegation/1",
                    task_id,
                    operation_id,
                    request,
                ),
                .task = task_id,
                .parent_occurrence = parent.current_occurrence.?,
                .parent_request = original.request_object,
                .work = target.id,
                .instrument = delegationDigest(
                    self,
                    "protean.delegation-instrument/1",
                    task_id,
                    operation_id,
                    request,
                ),
                .program = port.program,
                .port = port_ref,
                .control_revision = try std.math.add(u64, target.control_revision, 1),
                .selection = selection.interpretation,
                .model = authorized.model,
                .snapshot = if (kind == .snapshot) authorized.snapshot else null,
                .inputs = .{ .items = inputs },
                .context = context_ref,
            };
        }

        fn publishWorkspaceDelegation(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            authorized: workspace.Authorized,
            parent: state.Task,
            original: occurrence.Occurrence,
            target: workspace.Work,
            port: workspace.Port,
            port_ref: state.Reference,
            request: state.Digest,
        ) !Admission {
            const selection = authorized.command.work.delegate;
            const kind: instrument.Kind =
                if (selection.interpretation == .model) .model else .snapshot;
            if (kind == .model and (authorized.model == null or !self.profile.authority.inference))
                return error.Denied;
            if (kind == .snapshot) try workspaceSnapshotAccess(
                parent,
                authorized.snapshot orelse return error.Denied,
            );
            const inputs = try prepareDelegatedInputs(self, a, task_id, selection);
            defer a.free(inputs);
            var context = try prepareDelegatedContext(self, a, parent, selection);
            defer if (context) |*selected| selected.deinit();
            if (context) |selected| try selected.requireModel(a, authorized.model);
            const view: ?workspace.ViewArtifact = if (context) |selected| selected.view else null;
            const context_ref = try delegatedViewReference(a, view);
            var built = try instrument.build(a, kind);
            defer built.deinit();
            try store(self).begin();
            defer store(self).rollback();
            const program = try publishDelegationProgram(self, a, task_id, parent, kind, built);
            const record_value = try delegationRecord(
                self,
                operation_id,
                task_id,
                authorized,
                parent,
                original,
                target,
                port,
                port_ref,
                request,
                kind,
                inputs,
                context_ref,
            );
            return startDelegatedInstrument(
                self,
                a,
                operation_id,
                task_id,
                program,
                record_value,
                request,
                selection,
                view,
            );
        }

        fn delegatedViewReference(
            a: std.mem.Allocator,
            view: ?workspace.ViewArtifact,
        ) !?state.Reference {
            const selected = view orelse return null;
            const bytes = try contracts.encodeOwned(workspace.ViewArtifact, a, selected);
            defer a.free(bytes);
            return .{ .digest = storage.digest(bytes), .bytes = bytes.len };
        }

        fn prepareDelegatedInputs(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            selection: @FieldType(contracts.workspace.Work, "delegate"),
        ) ![]state.Reference {
            const refs = if (selection.interpretation == .model)
                selection.interpretation.model.inputs.items
            else
                &.{};
            const inputs = try a.alloc(state.Reference, refs.len);
            errdefer a.free(inputs);
            for (refs, inputs) |ref, *out|
                out.* = (try workspaceValueReference(self, a, task_id, ref)).artifact;
            return inputs;
        }

        fn prepareDelegatedContext(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            selection: @FieldType(contracts.workspace.Work, "delegate"),
        ) !?Projections.Admitted {
            if (selection.interpretation != .model) return null;
            const model = selection.interpretation.model;
            const context = model.context orelse return null;
            if (model.inputs.items.len != 0) return error.InvalidDelegation;
            return try Projections.select(
                self,
                a,
                parent,
                context,
                Projections.delegatedTarget(selection),
                true,
            );
        }
        fn publishWorkspaceCommitEvent(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            parent: *state.Task,
            operation_id: ?[]const u8,
            event_data: []const u8,
            command: ?workspace.PublicationCommand,
            publication: *const WorkspaceCommitPublication,
        ) !void {
            const command_ref: ?state.Reference = if (command) |value| blk: {
                const bytes = try contracts.encodeOwned(workspace.PublicationCommand, a, value);
                defer a.free(bytes);
                break :blk try store(self).putObject(bytes);
            } else null;
            // Internal program publication is observed through the subsequent
            // work/delegation or captured build reply. Only work progress has
            // the retained publication facts needed for a journal projection.
            if (operation_id != null or publication.publication_count != 0 or
                publication.residual_count != 0)
                try subjectPublicationEvent(
                    self,
                    parent,
                    if (operation_id != null) .workspace else .workspace_progress,
                    event_data,
                    publication.publications[0..publication.publication_count],
                    publication.residuals[0..publication.residual_count],
                    command_ref,
                    if (command != null and
                        publicationReadsController(command.?)) .from(initial) else null,
                    null,
                );
        }
        fn publishDelegationProgram(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            parent: state.Task,
            kind: instrument.Kind,
            built: anytype,
        ) !state.Reference {
            const program = try workspaceStoreProgram(
                self,
                a,
                task_id,
                .of(instrument.identity),
                if (kind == .model) .instrument_model else .instrument_snapshot,
                null,
                &.{},
                .{
                    .image = .of(built.image),
                    .interface = built.interface,
                    .ports = .{ .items = &.{} },
                },
            );
            // This publication grants reusable immutable code, never execution.
            _ = try workspaceCommit(
                self,
                a,
                parent,
                null,
                @splat(0),
                program.digest,
                .program,
                program,
                null,
            );
            try store(self).rememberValidation(
                self.allocator,
                &self.checked_workspace_programs,
                program.digest,
            );
            return program;
        }
        fn startDelegatedInstrument(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            program: state.Reference,
            record_value: workspace.Delegation,
            request: state.Digest,
            selection: anytype,
            view: ?workspace.ViewArtifact,
        ) !Admission {
            const record_bytes = try contracts.encodeOwned(workspace.Delegation, a, record_value);
            defer a.free(record_bytes);
            const input = try contracts.encodeOwned(instrument.Input, a, .{ .delegation = .{
                .digest = storage.digest(record_bytes),
                .bytes = record_bytes.len,
            } });
            defer a.free(input);
            return workspaceStartAdmitted(
                self,
                a,
                operation_id,
                task_id,
                program.digest,
                input,
                .{ .stop = .terminal, .continuation = .owner_scheduled },
                null,
                .{
                    .record = record_value,
                    .view = view,
                    .request = request,
                    .policy = selection.policy,
                    .command = selection,
                },
                null,
                .{ .none = .{} },
                null,
                null,
            );
        }
        pub fn validateArchiveControllerRecord(
            self: *Self,
            parent: state.Task,
            row: state.ArchiveRecord,
            records: []const state.ArchiveRecord,
            checked: *Snapshots.SnapshotValidation,
        ) !void {
            switch (row.kind) {
                .controller_succession => try validateControllerSuccession(
                    self,
                    self.allocator,
                    parent,
                    row.id,
                    records,
                    checked,
                ),
                .controller_residual => try validateControllerResidual(
                    self,
                    self.allocator,
                    parent,
                    row.id,
                    records,
                ),

                .controller_interaction => try validateControllerInteraction(
                    self,
                    self.allocator,
                    parent,
                    row.id,
                    records,
                ),

                else => unreachable,
            }
        }
    };
}
