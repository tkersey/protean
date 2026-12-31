const kosmos = @import("kosmos");
const std = @import("std");
const turn_verdict = @import("turn_verdict.zig");
const certification = @import("../certification.zig");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const evaluator = @import("protean_evaluator");
const cuts = @import("certified_publication.zig");
const json = @import("../json.zig");
const values = @import("../values.zig");
const workspace = @import("../workspace_state.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const task_types = @import("types.zig");
const Admission = task_types.Admission;
const ControllerAdoption = task_types.ControllerAdoption;
const ControllerHandoff = task_types.ControllerHandoff;

const Publish = opaque {};

pub fn publishes(comptime T: type) bool {
    return T == Publish;
}
const ControllerSuccessionAdmission = task_types.ControllerSuccessionAdmission;
const Step = task_types.Step;
const Work = task_types.Work;
const operation = task_types.operation;
const same = task_types.same;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const blockedOccurrence = Root.blockedOccurrence;
        const compatible = ControllerState.compatible;
        const controllerBinding = ControllerState.controllerBinding;
        const controllerOverlay = Context.controllerOverlay;
        const controllerPermission = Context.controllerPermission;
        const controllerReply = ControllerProtocol.controllerReply;
        const controllerSelection = Context.controllerSelection;
        const controllerView = Context.controllerView;
        const ensureOwnershipCapacity = Scheduling.ensureOwnershipCapacity;
        const event = Records.event;
        const freeControllerViewWorks = Context.freeControllerViewWorks;
        const occurrenceSubject = Root.occurrenceSubject;
        const persist = Records.persist;
        const persistScheduled = Records.persistScheduled;
        const placementSite = Lifecycle.placementSite;
        const receipt = Records.receipt;
        const record = Records.record;
        const replay = Records.replay;
        const requireCustody = Lifecycle.requireCustody;
        const retire = Lifecycle.retire;
        const rootOperation = ControllerState.rootOperation;
        const runnableRemove = Scheduling.runnableRemove;
        const store = Lifecycle.store;
        const workspaceStartAdmitted = Start.workspaceStartAdmitted;
        const Activation = @import("controller_activation.zig").Operations(Types, Self);
        const Context = @import("controller_context.zig").Operations(Types, Self);
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);
        const ControllerProtocol = @import("controller_protocol.zig").Operations(Types, Self);
        const ControllerState = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Control = @import("workspace_control.zig").Operations(Types, Self);
        const Observations = @import("workspace_observations.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Start = @import("workspace_start.zig").Operations(Types, Self);
        fn saveControllerSuccession(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_value: state.ControllerSuccession,
        ) !Step {
            var value = parent;
            value.revision = try std.math.add(u64, value.revision, 1);
            if (operation_value.diagnostic != null) value.controller_succession = null;
            if (operation_value.diagnostic != null and state.Blocker.held(value.blocker))
                value.blocker = null;
            const parked = operation_value.diagnostic != null and
                operation_value.operator_admission != null and
                parent.cancellation == null;
            if (parked) value.schedule = .parked;
            try store(self).begin();
            defer store(self).rollback();
            try store(self).putRecord(
                state.ControllerSuccession,
                "controller_succession",
                operation_value.id,
                value.id,
                operation_value,
            );
            if (operation_value.diagnostic != null) if (self.certifier) |owner| {
                const publisher = certification.request_stage.Publisher.of(
                    .{ .task = value.id, .work = operation_value.id },
                    .boot,
                );
                try owner.clearPendingDrop(publisher);
            };
            try persist(self, a, value, parent.revision, "controller.preparation", .preserve);
            if (value.controller_succession == null)
                self.namespace.services.endPreparations(value.id);
            if (parked) Scheduling.removeRoot(self, value.id);
            return .progressed;
        }
        fn controllerPreparationFailure(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_value: state.ControllerSuccession,
            report: kosmos.Report,
        ) !Step {
            const err = report.failure;
            if (err == error.OutOfMemory or err == error.StorageUnavailable or
                err == error.CorruptState or err == error.CorruptObject)
                return err;
            return endControllerPreparation(self, a, parent, operation_value, .of(report));
        }
        const PreparationEnd = struct {
            phase: @FieldType(state.ControllerSuccession, "phase") = .failed,
            code: []const u8,
            reason: []const u8,

            fn of(report: kosmos.Report) PreparationEnd {
                return .{
                    .phase = switch (report.failure) {
                        error.Canceled, error.StaleInstructions, error.StaleController => .aborted,
                        else => .failed,
                    },
                    .code = report.name(),
                    .reason = report.reason orelse "",
                };
            }
        };
        fn endControllerPreparation(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_value: state.ControllerSuccession,
            end: PreparationEnd,
        ) !Step {
            var next = operation_value;
            next.phase = end.phase;
            next.diagnostic = .{
                .operation = next.id,
                .code = .{ .bytes = end.code },
                .observation = .{ .bytes = if (end.reason.len != 0) end.reason else end.code },
            };
            if (next.conversion_work) |id| {
                var work = try self.workspaceWork(a, parent.id, id);
                defer work.deinit();
                if (!work.value.terminal() and work.value.cancellation == null) {
                    const operation_id = try std.fmt.allocPrint(a, "controller:{s}:abort", .{
                        std.fmt.bytesToHex(next.id, .lower),
                    });
                    defer a.free(operation_id);
                    const prior_issuer = Records.issue(self, operation_id);
                    defer self.owner_operation = prior_issuer;
                    _ = try self.workspaceControl(
                        a,
                        operation_id,
                        parent.id,
                        id,
                        work.value.execution_revision,
                        work.value.control_revision,
                        .{ .cancel = .{ .bytes = "Controller preparation invalidated" } },
                    );
                }
            }
            var current = try self.task(a, parent.id);
            defer current.deinit();
            return saveControllerSuccession(self, a, current.value, next);
        }
        pub fn controllerCutCurrent(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_value: state.ControllerSuccession,
        ) !void {
            if (!std.meta.eql(parent.controller, operation_value.predecessor) or
                !std.meta.eql(parent.current_occurrence, operation_value.handoff) or !std.meta.eql(
                parent.checkpoint,
                operation_value.checkpoint,
            )) return error.StaleController;
            if (parent.next_message != operation_value.next_message or !std.meta.eql(
                parent.profile,
                operation_value.policy,
            )) return error.StaleInstructions;
            if (parent.cancellation != null) return error.Canceled;
            if (!try controllerPermission(self, a, parent)) return error.Unauthorized;
            try requireCustody(self, a, parent.id, null);
            if (self.profile.placement != null) {
                const p = @import("../placement.zig");
                const journal = @import("../placement_journal.zig");
                const site = try placementSite(self);
                try journal.requireSettled(store(self), a, .{ .task = parent.id }, site);
                var moves = try store(self).database.prepare(
                    "SELECT o.body FROM records r JOIN objects o ON o.digest=r.body W" ++
                        "HERE r.kind='placement_move' AND r.task=?",
                    &.{.{ .blob = &parent.id }},
                );
                defer moves.deinit();
                while (try moves.step() == .row) {
                    var moving = try contracts.decodeOwned(p.Move, a, try moves.bytes(0));
                    defer moving.deinit();
                    if (std.meta.eql(moving.value.owner, site) and moving.value.decision == null and
                        !moving.value.cancelled)
                        return error.UnsettledRemoteControl;
                }
            }
        }
        pub fn pumpControllerSuccession(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
        ) !Step {
            return @import("kosmos").Scope.recording(pumpSuccession, .{ self, a, parent, id });
        }
        fn pumpSuccession(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
        ) !Step {
            var saved = try record(
                self,
                state.ControllerSuccession,
                a,
                "controller_succession",
                id,
                parent.id,
            );
            defer saved.deinit();
            const operation_value = saved.value;
            if (operation_value.phase != .preparing and operation_value.phase != .ready)
                return error.CorruptState;
            controllerCutCurrent(self, a, parent, operation_value) catch |err|
                return controllerPreparationFailure(
                    self,
                    a,
                    parent,
                    operation_value,
                    kosmos.Scope.report(err),
                );
            if (operation_value.phase == .ready)
                return advanceControllerBoot(self, a, parent, operation_value, null);
            if (operation_value.conversion_work == null) {
                return startControllerConversion(self, a, parent, operation_value);
            }

            return pumpControllerConversion(self, a, parent, operation_value);
        }
        fn startControllerConversion(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_value: state.ControllerSuccession,
        ) !Step {
            const id = operation_value.id;

            const operation_id = try std.fmt.allocPrint(a, "controller:{s}:convert", .{
                std.fmt.bytesToHex(id, .lower),
            });
            defer a.free(operation_id);
            const prior_issuer = Records.issue(self, operation_id);
            defer self.owner_operation = prior_issuer;
            const input = try store(self).object(
                a,
                operation_value.conversion_input orelse return error.CorruptState,
                null,
            );
            defer a.free(input);
            _ = workspaceStartAdmitted(
                self,
                a,
                operation_id,
                parent.id,
                operation_value.converter orelse return error.CorruptState,
                input,
                .{ .stop = .terminal, .continuation = .owner_scheduled },
                null,
                null,
                null,
                .{ .none = .{} },
                operation_value,
                null,
            ) catch |err| {
                if (turn_verdict.recordedRefusal(&self.scheduling, err)) |refused|
                    return endControllerPreparation(self, a, parent, operation_value, .{
                        .code = try refused.@"error".text(),
                        .reason = try refused.reason.text(),
                    });
                return controllerPreparationFailure(
                    self,
                    a,
                    parent,
                    operation_value,
                    kosmos.Scope.report(err),
                );
            };
            return .progressed;
        }
        fn automaticConversion(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            check: union(enum) {
                enqueue: *workspace.Work,
                service: *const workspace.Work,
                history: struct { work: *const workspace.Work, at: u64 },
            },
        ) !enum { terminal, idle, blocked, retry } {
            const work: *const workspace.Work = switch (check) {
                inline .enqueue, .service => |row| row,
                .history => |past| past.work,
            };
            if (work.terminal()) return .terminal;
            if (work.current_occurrence != null) return .blocked;
            const blocker = work.blocker orelse return .idle;
            if (blocker != .certification_deferred) return .blocked;
            if (work.cancellation != null or work.policy.continuation != .owner_scheduled)
                return .idle;

            // The preparing owner checked its cut on entry. A queued child can outlive it.
            const at = switch (check) {
                .enqueue => parent.event_high,
                .service => if (try currentConversion(self, a, parent, work.id))
                    parent.event_high
                else
                    return .idle,
                .history => |past| if (try Access.workspaceStoppedAt(self, a, parent.id, past.at))
                    return .idle
                else
                    past.at,
            };
            if (try Recovery.workspaceExplicitlyParkedAt(self, a, work.*, at)) return .idle;

            // A refused client cut can leave the hold intact. Preview the child's next
            // turn here. At service pumpWorkCut owns reopening and publishes any lift
            // before progress, so history must use the record at the preceding event.
            if (work.cut) |cut| switch (check) {
                .enqueue => |row| {
                    const scoped = try Refusals.current(self, a, parent, .{ .work = row }, .{});
                    if (turn_verdict.Verdict.plan(scoped, .reopen) == .blocks) return .blocked;
                },
                .service => {},
                .history => if (turn_verdict.publicationVerdict(cut, .reopen) == .blocks)
                    return .blocked,
            };
            return .retry;
        }
        pub fn deferredConversion(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work: workspace.Work,
        ) !bool {
            return try automaticConversion(self, a, parent, .{ .service = &work }) == .retry;
        }
        fn currentConversion(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work_id: state.Digest,
        ) !bool {
            if (parent.cancellation != null or parent.terminal()) return false;
            const id = parent.controller_succession orelse return false;
            var saved = try record(
                self,
                state.ControllerSuccession,
                a,
                "controller_succession",
                id,
                parent.id,
            );
            defer saved.deinit();
            const operation_value = saved.value;
            if (operation_value.phase != .preparing or
                !contracts.eql(operation_value.conversion_work, @as(?state.Digest, work_id)))
                return false;
            controllerCutCurrent(self, a, parent, operation_value) catch |err| switch (err) {
                error.OutOfMemory,
                error.StorageUnavailable,
                error.CorruptState,
                error.CorruptObject,
                => return err,
                else => return false,
            };
            return true;
        }
        pub fn deferredConversionAt(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work: workspace.Work,
            watermark: u64,
        ) !bool {
            if (try automaticConversion(self, a, parent, .{
                .history = .{ .work = &work, .at = watermark },
            }) != .retry) return false;
            var saved = try conversionSuccession(self, a, parent.id, work.id) orelse return false;
            defer saved.deinit();
            const operation_value = saved.value;
            if (operation_value.phase == .rejected or operation_value.event_cut > watermark)
                return false;
            if (operation_value.activation_event) |at| if (watermark >= at) return false;
            const admitted_event = if (operation_value.operator_admission) |op| op.event else null;
            return successionCurrentAt(
                self,
                a,
                parent.id,
                operation_value.event_cut,
                watermark,
                admitted_event,
            );
        }
        fn conversionSuccession(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !?contracts.Decoded(state.ControllerSuccession) {
            var query = try store(self).database.prepare(
                "SELECT o.body FROM records r JOIN objects o ON o.digest=r.body WH" ++
                    "ERE r.kind='controller_succession' AND r.task=?",
                &.{.{ .blob = &task_id }},
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(
                    state.ControllerSuccession,
                    a,
                    try query.bytes(0),
                );
                if (contracts.eql(saved.value.conversion_work, @as(?state.Digest, work_id)))
                    return saved;
                saved.deinit();
            }
            return null;
        }
        fn successionCurrentAt(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            event_cut: u64,
            watermark: u64,
            admitted_event: ?u64,
        ) !bool {
            const start = std.math.cast(i64, event_cut) orelse return error.InvalidArchive;
            const end = std.math.cast(i64, watermark) orelse return error.InvalidArchive;
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.seq>? AND e.seq<=? ORDER BY e.seq",
                &.{ .{ .blob = &task_id }, .{ .integer = start }, .{ .integer = end } },
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer saved.deinit();
                if (saved.value.root_publication != null) return false;
                switch (saved.value.kind) {
                    .message_queued, .controller => return false,
                    .controller_requested => if (admitted_event == null or
                        saved.value.seq != admitted_event.?) return false,
                    else => {},
                }
            }
            return true;
        }
        fn pumpControllerConversion(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_value: state.ControllerSuccession,
        ) !Step {
            var conversion =
                try self.workspaceWork(a, parent.id, operation_value.conversion_work.?);
            defer conversion.deinit();
            switch (try automaticConversion(self, a, parent, .{ .enqueue = &conversion.value })) {
                .terminal => {},
                .idle => return .idle,
                .blocked => return controllerPreparationFailure(
                    self,
                    a,
                    parent,
                    operation_value,
                    .{ .failure = error.ControllerConversionBlocked },
                ),
                .retry => {
                    const subject: workspace.Subject = .{
                        .task = parent.id,
                        .work = conversion.value.id,
                    };
                    if (self.runnable.find(subject, 0)) |index| {
                        if (index < self.runnable.len) return .idle;
                    }
                    try Scheduling.subjectAdd(self, subject);
                    return .progressed;
                },
            }
            if (conversion.value.outcome_kind != .completed)
                return controllerPreparationFailure(
                    self,
                    a,
                    parent,
                    operation_value,
                    .{ .failure = if (conversion.value.outcome_kind == .cancelled)
                        error.ControllerConversionCanceled
                    else
                        error.ControllerConversionFailed },
                );
            const converted = conversion.value.result orelse return error.CorruptState;
            return advanceControllerBoot(self, a, parent, operation_value, converted);
        }
        fn advanceControllerBoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_value: state.ControllerSuccession,
            converted: ?state.Reference,
        ) !Step {
            const private_ref = switch (try Activation.advance(self, a, parent, operation_value)) {
                .previewing => return .progressed,
                .cleanup_pending => return controllerPreparationFailure(
                    self,
                    a,
                    parent,
                    operation_value,
                    .{ .failure = error.ControllerCleanupPending },
                ),
                .prepare => converted orelse return error.CorruptState,
                .activated => |step| return step,
            };
            const private = try store(self).object(a, private_ref, null);
            defer a.free(private);
            var successor = try self.workspaceProgram(
                a,
                parent.id,
                operation_value.successor orelse return error.CorruptState,
            );
            defer successor.deinit();
            const descriptor = successor.value.description.controller orelse
                return error.CorruptState;
            var schema = try data.schema.decode(a, descriptor.private_input.bytes);
            defer schema.deinit();
            try data.schema.validateValue(a, schema.descriptor, private);
            const anchor = try contracts.encodeOwned(contracts.controller.TaskAnchor, a, .{
                .task = parent.id,
            });
            defer a.free(anchor);
            const input = try std.mem.concat(a, u8, &.{ anchor, private });
            defer a.free(input);
            const image =
                try store(self).objectContent(a, successor.value.description.image, null);
            defer a.free(image.bytes);
            return driveControllerBoot(self, a, parent, operation_value, private_ref, input, image);
        }
        fn retryControllerBoot(
            self: *Self,
            a: std.mem.Allocator,
            publisher: certification.request_stage.Publisher,
            certified: ?evaluator.Certified,
            retry: bool,
        ) !Step {
            if (self.certifier) |owner| {
                const dropped = if (certified) |held| held.droppedOmission() else null;
                const recaptured = if (certified) |held| held.evidence() != null else false;
                try owner.syncPendingDrop(publisher, dropped, recaptured);
            }
            try retire(self, a);
            if (retry) return Scheduling.retryComparison(self, .{ .task = publisher.task });
            return .progressed;
        }
        fn commitControllerBoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: state.ControllerSuccession,
            private_ref: state.Reference,
            input: []const u8,
            publication: evaluator.Driver.Publication,
            source: evaluator.Source,
        ) !Step {
            const id = initial.id;
            const publisher = certification.request_stage.Publisher.of(
                .{ .task = parent.id, .work = id },
                .boot,
            );
            const held = if (self.certifier) |owner| owner.holds(parent.id) else false;
            const authored = self.residents.active.?.driver.work.sliced();
            var decided = try cuts.decide(Types, self, a, publication, null, authored);
            defer decided.deinit();
            var decision = try cuts.beginCut(
                Types,
                self,
                a,
                publisher,
                null,
                publication,
                false,
                if (held) .{
                    .revision = parent.execution_revision,
                    .control = id,
                    .control_revision = parent.revision,
                } else null,
                source,
                &decided,
            );
            defer decision.deinit();
            defer store(self).rollback();
            const released = switch (decision) {
                .release => |cut| cut,
                .restart, .retry => return retryControllerBoot(
                    self,
                    a,
                    publisher,
                    publication.certified,
                    decision == .retry,
                ),
                .hold => |blocker| return parkControllerBoot(self, a, parent, id, blocker),
                .refused => |*refused| {
                    if (refused.settles())
                        refused.settlement =
                            self.residents.active.?.driver.work.rejected(publication.certified);
                    return refusedBoot(self, a, parent, initial, refused.*);
                },
            };
            if (!validControllerBoot(released.decided, input)) {
                store(self).rollback();
                try retire(self, a);
                const report: kosmos.Report = .{ .failure = error.InvalidControllerBoot };
                return controllerPreparationFailure(self, a, parent, initial, report);
            }
            return publishControllerBoot(
                self,
                a,
                parent,
                initial,
                private_ref,
                released,
            );
        }
        fn publishControllerBoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: state.ControllerSuccession,
            private_ref: state.Reference,
            released: cuts.Released,
        ) !Step {
            var operation_value = initial;
            operation_value.converted = private_ref;
            operation_value.phase = .ready;
            operation_value.boot = .{
                .checkpoint = try store(self).putObject(released.publication.checkpoint),
                .outcome = try store(self).putObject(released.publication.outcome),
            };
            var value = parent;
            value.revision = try std.math.add(u64, value.revision, 1);
            try store(self).putRecord(
                state.ControllerSuccession,
                "controller_succession",
                operation_value.id,
                parent.id,
                operation_value,
            );
            try released.settle(self.certifier, &value);
            try persist(self, a, value, parent.revision, "controller.boot-ready", .preserve);
            self.namespace.services.endPreparations(value.id);
            try retire(self, a);
            return .progressed;
        }
        fn refusedBoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_value: state.ControllerSuccession,
            refused: evaluator.Driver.Refused,
        ) !Step {
            const transient = switch (refused.origin) {
                .kosmos => |failure| certification.cutClass(failure.err) == .transient,
                .cut => false,
            };
            if (transient and refused.settlement == null)
                return Refusals.refuseBoot(self, a, parent, operation_value, refused);
            const failure = Refusals.refuseFirst(self, refused);
            if (store(self).fenced) return failure;
            const report: kosmos.Report = switch (refused.origin) {
                .kosmos => |origin| .{
                    .failure = failure,
                    .reason = if (origin.reason.len != 0) origin.reason else null,
                },
                .cut => .{ .failure = failure },
            };
            return endControllerPreparation(self, a, parent, operation_value, .of(report));
        }
        fn parkControllerBoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
            blocker: state.Blocker,
        ) !Step {
            var latest = parent;
            try Lifecycle.displaceFor(self, a, &latest, .retire);
            var value = latest;
            value.revision = try std.math.add(u64, latest.revision, 1);
            value.schedule = .parked;
            value.blocker = blocker;
            try store(self).begin();
            defer store(self).rollback();
            try requireCustody(self, a, value.id, null);
            if (self.certifier) |owner| {
                const publisher = certification.request_stage.Publisher.of(
                    .{ .task = value.id, .work = id },
                    .boot,
                );
                try owner.clearPendingDrop(publisher);
            }
            try persist(self, a, value, latest.revision, "controller.boot-held", .preserve);
            runnableRemove(self, value.id);
            return .waiting;
        }
        const Boot = struct {
            task: state.TaskId,
            operation_id: state.Digest,
            image: storage.Content,
            cut_program: ?kosmos.Prepared = null,
            input: []const u8,
            runtime: kosmos.RuntimeArtifact,
            approval: kosmos.Approval,
            revision: u64,

            fn identity(boot: Boot, host: *kosmos.Host) !state.Digest {
                const key = .{
                    .task = boot.task,
                    .operation = boot.operation_id,
                    .image = boot.image.reference,
                    .input = storage.digest(boot.input),
                    .runtime = try host.artifactIdentity(boot.runtime),
                    .producer = boot.approval.producer,
                };
                return evaluator.recordDigest(@TypeOf(key), key);
            }
            fn open(boot: Boot, self: *Self, a: std.mem.Allocator) !*evaluator.Driver {
                const owner = self.recordingHost();
                const execution = self.executionFor(.boot, .{
                    .task = boot.task,
                    .work = boot.operation_id,
                }, boot.revision);
                if (boot.approval.producer != .authored) return evaluator.Driver.openSelected(
                    self.allocator,
                    owner.package(),
                    boot.image,
                    .{ .initial_args = boot.input },
                    boot.runtime,
                    execution,
                );
                const code = try owner.encodeRuntime(boot.runtime, a);
                defer a.free(code);
                const host = try kosmos.Host.createWithChecks(
                    self.allocator,
                    .{ .prepared = 1, .resident = 1, .runtime = 2 },
                    self.roots.checks(),
                );
                errdefer @import("../workspace_build.zig").destroyHost(host);
                const root = boot.approval.producer.authored.identity;
                const runtime = try host.admitRuntime(self.allocator, code, root);
                defer task_types.releaseRuntime(host, runtime);
                const driver = try evaluator.Driver.openSelected(
                    self.allocator,
                    host.package(),
                    boot.image,
                    .{ .initial_args = boot.input },
                    runtime,
                    execution,
                );
                driver.own(.{ .host = host });
                return driver;
            }
            fn start(
                boot: Boot,
                self: *Self,
                a: std.mem.Allocator,
                held: *?*task_types.PendingBoot,
            ) !*evaluator.Driver {
                if (held.*) |pending| {
                    if (same(&pending.key, &try boot.identity(self.recordingHost()))) {
                        const driver = pending.active.driver.work;
                        driver.revise(boot.revision);
                        self.residents.active = pending.active;
                        return driver;
                    }
                    pending.destroy();
                    held.* = null;
                    if (store(self).fenced) return error.StorageUnavailable;
                }
                const driver = try boot.open(self, a);
                Lifecycle.install(self, .{
                    .task = boot.task,
                    .subject = .{ .preparation = boot.operation_id },
                    .execution_revision = 0,
                    .driver = .{ .work = driver },
                });
                if (self.certifier) |owner| {
                    const publisher = certification.request_stage.Publisher.of(
                        .{ .task = boot.task, .work = boot.operation_id },
                        .boot,
                    );
                    errdefer Lifecycle.endActive(self, .discard) catch self.namespace.fence();
                    if (try owner.pendingDrop(publisher)) |saved| {
                        try driver.carryDropped(saved);
                    }
                }
                return driver;
            }
            fn step(
                boot: *Boot,
                self: *Self,
                a: std.mem.Allocator,
                driver: *evaluator.Driver,
                held: *?*task_types.PendingBoot,
            ) !?evaluator.Driver.Published {
                if (!driver.sliced()) return try driver.publish(a, .none, 256);
                if (!driver.advancing()) switch (try driver.beginAdvance(.none, 256)) {
                    .ok => {},
                    .refused => |value| return .{ .refused = value },
                };
                switch (try driver.pumpCut(self.roots.baseQuantum())) {
                    .refused => |value| return .{ .refused = value },
                    .ok => |done| if (done) {
                        boot.cut_program = try self.recordingHost().prepareWithRuntime(
                            self.allocator,
                            boot.image.bytes,
                            boot.runtime,
                            boot.approval.policy(),
                        );
                        return try driver.publish(a, .none, 0);
                    },
                }
                if (driver.droppedOmission()) |saved| if (self.certifier) |owner| {
                    const publisher = certification.request_stage.Publisher.of(
                        .{ .task = boot.task, .work = boot.operation_id },
                        .boot,
                    );
                    try owner.persistPendingDrop(publisher, saved);
                };
                const queue = self.runnable;
                const index = queue.find(.{ .task = boot.task }, 0) orelse
                    return error.CorruptState;
                if (index >= queue.len) return error.CorruptState;
                if (held.* == null) {
                    const key = try boot.identity(self.recordingHost());
                    const pending = try self.allocator.create(task_types.PendingBoot);
                    pending.* = .{
                        .allocator = self.allocator,
                        .reaper = self.roots.reaper(),
                        .key = key,
                        .active = self.residents.active.?,
                    };
                    held.* = pending;
                }
                queue.items(.boot)[index] = held.*;
                held.* = null;
                self.residents.active = null;
                return null;
            }
        };
        fn driveControllerBoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_value: state.ControllerSuccession,
            private_ref: state.Reference,
            input: []const u8,
            image: storage.Content,
        ) !Step {
            var latest = parent;
            try Lifecycle.displaceFor(self, a, &latest, .shelve);
            const host = self.recordingHost();
            const reference = try ControllerState.successionRuntime(self, a, operation_value);
            try Observations.requireRuntimePolicy(self, a, latest.id, reference);
            const runtime = try ControllerState.controllerRuntime(
                self,
                a,
                latest.id,
                image.reference,
                reference,
            );
            defer task_types.releaseRuntime(host, runtime);
            var boot: Boot = .{
                .task = latest.id,
                .operation_id = operation_value.id,
                .image = image,
                .input = input,
                .runtime = runtime,
                .approval = try host.approval(runtime, a),
                .revision = try std.math.add(u64, latest.revision, 1),
            };
            defer if (boot.cut_program) |prepared| task_types.releasePrepared(host, prepared);
            var held = self.runnable.takeBoot(latest.id);
            const driver = boot.start(self, a, &held) catch |err| {
                const report = kosmos.Scope.report(err);
                if (held) |pending| pending.destroy();
                return controllerPreparationFailure(self, a, latest, operation_value, report);
            };
            defer if (held) |pending| pending.allocator.destroy(pending);
            const published = boot.step(self, a, driver, &held) catch |err| {
                const report = kosmos.Scope.report(err);
                if (driver.sliced())
                    try Lifecycle.endActive(self, .discard)
                else
                    try retire(self, a);
                return controllerPreparationFailure(self, a, latest, operation_value, report);
            } orelse return .progressed;
            const publication = switch (published) {
                .published => |value| value,
                .refused => |refused| return refusedBoot(self, a, latest, operation_value, refused),
            };
            defer a.free(publication.outcome);
            const fallback = Refusals.guardPublication(self);
            errdefer fallback.failed();
            var source = try driver.source();
            if (boot.cut_program) |prepared| source.prepared = prepared;
            return commitControllerBoot(
                self,
                a,
                latest,
                operation_value,
                private_ref,
                input,
                publication,
                source,
            );
        }
        fn validControllerBoot(decided: cuts.Decided, input: []const u8) bool {
            const outcome = decided.outcome orelse return false;
            if (outcome.value != .requested) return false;
            const request = decided.request orelse return false;
            return same(
                request.value.binding.semantic_identity,
                contracts.controller.boot_identity,
            ) and same(request.value.binding.payload, input);
        }
        fn admitControllerSuccession(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            interaction: state.ControllerInteraction,
            command: wc.Adoption,
            operator: bool,
        ) !ControllerSuccessionAdmission {
            try validateControllerSuccessionAdmission(
                self,
                a,
                parent,
                interaction,
                command,
                operator,
            );
            const binding = try ControllerState.successorBinding(
                self,
                a,
                parent.id,
                command.successor,
            ) orelse return error.ArtifactUnavailable;
            try Observations.requireRuntimePolicy(self, a, parent.id, binding.runtime);
            const successor_id = binding.program;
            const converter_id = try wp.identity(command.converter, .program);
            var successor = try self.workspaceProgram(a, parent.id, successor_id);
            defer successor.deinit();
            _ = successor.value.description.controller orelse
                return error.InvalidControllerBinding;
            try validateControllerSelectedTrial(self, a, parent, command, successor_id);
            try validateControllerConversion(
                self,
                a,
                parent,
                interaction,
                successor.value,
                converter_id,
            );
            const carry = try store(self).object(a, interaction.carry, null);
            defer a.free(carry);
            const view = try controllerView(self, a, parent);
            defer a.free(view.bytes);
            errdefer freeControllerViewWorks(a, view.works);
            return .{
                .successor = successor_id,
                .converter = converter_id,
                .input = try std.mem.concat(a, u8, &.{ carry, view.bytes }),
                .works = view.works,
            };
        }
        fn validateControllerConversion(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            interaction: state.ControllerInteraction,
            successor: workspace.Program,
            converter_id: state.Digest,
        ) !void {
            var converter = try self.workspaceProgram(a, parent.id, converter_id);
            defer converter.deinit();
            const conversion = converter.value.description;
            if (conversion.controller != null or conversion.ports.items.len != 0 or
                (conversion.source_kind != .source_records and
                    conversion.source_kind != .component_recipe and
                    conversion.source_kind != .source_derivation))
                return error.ImpureControllerConversion;
            const carry_schema =
                try store(self).object(a, interaction.carry_schema, null);
            defer a.free(carry_schema);
            const expected_input =
                try @import("../controller_construction.zig").conversionSchema(a, carry_schema);
            defer a.free(expected_input);
            if (!std.meta.eql(conversion.input_schema.digest, storage.digest(expected_input)) or
                !std.meta.eql(
                    conversion.result_schema.digest,
                    storage.digest(successor.description.controller.?.private_input.bytes),
                )) return error.ControllerConversionSchemaMismatch;
            const result = try values.schemaBytes(Types.Output, a);
            defer a.free(result);
            const failure = try values.schemaBytes(Types.Failure, a);
            defer a.free(failure);
            if (!std.meta.eql(successor.description.result_schema.digest, storage.digest(result)) or
                !std.meta.eql(successor.description.failure_schema.digest, storage.digest(failure)))
                return error.ControllerResultSchemaMismatch;
        }
        fn validateControllerSelectedTrial(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            command: wc.Adoption,
            successor_id: state.Digest,
        ) !void {
            if (command.trial == .selected) {
                var work = try self.workspaceWork(
                    a,
                    parent.id,
                    try wp.identity(command.trial.selected, .work),
                );
                defer work.deinit();
                if (work.value.trial == null or work.value.outcome_kind != .completed or
                    !std.meta.eql(work.value.program, successor_id))
                    return error.IncompatibleControllerTrial;
                var trial = try record(
                    self,
                    workspace.Trial,
                    a,
                    "workspace_trial",
                    work.value.trial.?,
                    parent.id,
                );
                defer trial.deinit();
                if (!std.meta.eql(trial.value.policy, parent.profile))
                    return error.IncompatibleControllerTrial;
            }
        }
        fn validateControllerSuccessionAdmission(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            interaction: state.ControllerInteraction,
            command: wc.Adoption,
            operator: bool,
        ) !void {
            if (!try controllerPermission(self, a, parent)) return error.Unauthorized;
            _ = try controllerBinding(self, a, parent, interaction.controller);
            if (command.expected_controller_epoch != parent.controller_epoch or
                (!operator and interaction.epoch != parent.controller_epoch) or
                !same(
                    command.expected_handoff_identity.bytes,
                    &std.fmt.bytesToHex(interaction.id, .lower),
                ) or !std.meta.eql(parent.controller, interaction.controller))
                return error.StaleController;
            if ((!operator and parent.next_message != interaction.next_message) or
                !std.meta.eql(parent.profile, interaction.policy)) return error.StaleInstructions;
            if (parent.cancellation != null) return error.Canceled;
            try requireCustody(self, a, parent.id, null);
        }
        fn controllerHandoff(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: occurrence.Occurrence,
            response: []const u8,
        ) !ControllerHandoff {
            return kosmos.Scope.recording(selectHandoff, .{ self, a, initial, pending, response });
        }
        fn selectHandoff(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: occurrence.Occurrence,
            response: []const u8,
        ) !ControllerHandoff {
            const command = (try controllerSelection(self, a, initial, response)) orelse
                return .ordinary;
            const canonical = try contracts.encodeOwned(wc.Adoption, a, command);
            defer a.free(canonical);
            const id = initial.controller_interaction orelse return error.InvalidControllerBinding;
            if (try controllerHandoffReplay(self, a, initial, id, canonical)) |prior| return prior;
            var interaction = try record(
                self,
                state.ControllerInteraction,
                a,
                "controller_interaction",
                id,
                initial.id,
            );
            defer interaction.deinit();
            if (!std.meta.eql(interaction.value.handoff, pending.id))
                return error.InvalidControllerBinding;
            var operation_value: state.ControllerSuccession = .{
                .id = id,
                .task = initial.id,
                .command = undefined,
                .predecessor = interaction.value.controller,
                .handoff = pending.id,
                .checkpoint = initial.checkpoint,
                .outcome = initial.outcome,
                .event_cut = initial.event_high,
                .next_message = initial.next_message,
                .policy = initial.profile,
                .phase = .preparing,
            };
            defer freeControllerViewWorks(a, operation_value.view_works.items);
            var input: ?[]u8 = null;
            defer if (input) |bytes| a.free(bytes);
            if (admitControllerSuccession(
                self,
                a,
                initial,
                interaction.value,
                command,
                false,
            )) |admitted| {
                operation_value.successor = admitted.successor;
                operation_value.converter = admitted.converter;
                input = admitted.input;
                operation_value.view_works = .{ .items = admitted.works };
            } else |err| {
                if (err == error.OutOfMemory or err == error.StorageUnavailable or
                    err == error.CorruptState or err == error.CorruptObject)
                    return err;
                const report = kosmos.Scope.report(err);
                operation_value.phase = .rejected;
                operation_value.diagnostic = .{ .operation = id, .code = .{
                    .bytes = report.name(),
                }, .observation = .{ .bytes = report.reason orelse report.name() } };
            }
            return saveControllerHandoff(self, a, initial, &operation_value, canonical, input);
        }
        fn saveControllerHandoff(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            operation_value: *state.ControllerSuccession,
            canonical: []const u8,
            input: ?[]const u8,
        ) !ControllerHandoff {
            var value = initial;
            value.revision = try std.math.add(u64, value.revision, 1);
            if (operation_value.phase == .preparing) {
                value.controller_succession = operation_value.id;
            }
            try store(self).begin();
            defer store(self).rollback();
            operation_value.command = try store(self).putObject(canonical);
            if (input) |bytes| operation_value.conversion_input =
                try store(self).putObject(bytes);
            try store(self).createRecord(
                state.ControllerSuccession,
                "controller_succession",
                operation_value.id,
                initial.id,
                operation_value.*,
            );
            try persist(self, a, value, initial.revision, "controller.prepare", .preserve);
            return .progressed;
        }
        fn controllerHandoffReplay(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            id: state.Digest,
            canonical: []const u8,
        ) !?ControllerHandoff {
            if (try store(self).recordBytes(a, "controller_succession", id, initial.id)) |bytes| {
                defer a.free(bytes);
                var prior = try contracts.decodeOwned(state.ControllerSuccession, a, bytes);
                defer prior.deinit();
                if (!std.meta.eql(prior.value.command.digest, storage.digest(canonical)))
                    return error.OperationConflict;
                if (prior.value.diagnostic) |diagnostic| return .{
                    .diagnostic = .{ .operation = diagnostic.operation, .code = .{
                        .bytes = try a.dupe(u8, diagnostic.code.bytes),
                    }, .observation = .{
                        .bytes = try a.dupe(u8, diagnostic.observation.bytes),
                    } },
                };
                return .progressed;
            }
            return null;
        }
        fn controllerRecoveryCut(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
        ) !state.ControllerInteraction {
            if (parent.terminal() or parent.controller_succession != null or
                parent.cancellation != null)
                return error.ControllerRecoveryUnavailable;
            if (self.namespace.services.holdsRoot(parent.id))
                return error.ControllerRecoveryUnavailable;
            var outer = try rootOperation(self, a, parent);
            defer if (outer) |*saved| saved.deinit();
            if (outer != null and outer.?.value.pending != null)
                return error.ControllerRecoveryUnavailable;
            const current = parent.current_occurrence orelse
                return error.ControllerRecoveryUnavailable;
            var pending = try Records.read(self, a, .occurrence, current, parent.id);
            defer pending.deinit();
            if (pending.value.state != .ready and pending.value.state != .not_sent)
                return error.UnsettledOccurrence;
            _ = try occurrenceSubject(self, a, parent, pending.value);
            var route = try Records.read(self, a, .execution_route, current, parent.id);
            defer route.deinit();
            const id = parent.controller_interaction orelse
                return error.ControllerRecoveryUnavailable;
            if (!std.meta.eql(route.value.interaction, id))
                return error.ControllerRecoveryUnavailable;
            var saved = try record(
                self,
                state.ControllerInteraction,
                a,
                "controller_interaction",
                id,
                parent.id,
            );
            defer saved.deinit();
            if (!std.meta.eql(saved.value.model, current) and !std.meta.eql(
                saved.value.handoff,
                current,
            )) return error.ControllerRecoveryUnavailable;
            if (std.meta.eql(saved.value.model, current) and saved.value.handoff != null)
                return error.ControllerRecoveryUnavailable;
            return saved.value;
        }
        pub fn adoptController(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            expected_revision: u64,
            command: wc.Adoption,
        ) !Admission {
            const request = try operation(state.ControllerAdoptionRequest, a, .{
                .task = task_id,
                .revision = expected_revision,
                .command = command,
            });
            if (try replay(self, a, operation_id, request)) |prior| return prior;
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try compatible(self, parent.value);
            try requireCustody(self, a, task_id, null);
            if (parent.value.revision != expected_revision) return error.StaleRevision;
            const interaction = try controllerRecoveryCut(self, a, parent.value);
            var pending =
                try Records.read(self, a, .occurrence, parent.value.current_occurrence.?, task_id);
            defer pending.deinit();
            const admitted =
                try admitControllerSuccession(self, a, parent.value, interaction, command, true);
            defer a.free(admitted.input);
            defer freeControllerViewWorks(a, admitted.works);
            const encoded = try contracts.encodeOwned(wc.Adoption, a, command);
            defer a.free(encoded);
            var succession_id: state.Digest = undefined;
            try self.io.randomSecure(&succession_id);
            return publishControllerAdoption(self, a, .{
                .operation_id = operation_id,
                .task_id = task_id,
                .expected_revision = expected_revision,
                .request = request,
                .parent = parent.value,
                .interaction = interaction,
                .pending = pending.value,
                .admitted = admitted,
                .encoded = encoded,
                .succession_id = succession_id,
            });
        }
        fn publishControllerAdoption(
            self: *Self,
            a: std.mem.Allocator,
            cut: ControllerAdoption,
        ) !Admission {
            const event_data = try std.fmt.allocPrint(a, "{{\"operation\":\"{s}\"}}", .{
                std.fmt.bytesToHex(cut.succession_id, .lower),
            });
            defer a.free(event_data);
            try ensureOwnershipCapacity(self, cut.task_id);
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            var value = cut.parent;
            try Lifecycle.displaceFor(self, a, &value, .retire);
            if (value.revision != cut.expected_revision) return error.StaleRevision;
            value.revision = try std.math.add(u64, value.revision, 1);
            value.controller_succession = cut.succession_id;
            value.schedule = .queued;
            value.blocker = null;
            try store(self).begin();
            defer store(self).rollback();
            try storeControllerAdoption(self, cut, value);
            try event(self, &value, .controller_requested, event_data);
            const receipt_value = try receipt(
                self,
                a,
                .adopt,
                cut.operation_id,
                cut.request,
                value,
                .accepted,
                null,
                null,
            );
            try persistScheduled(
                self,
                a,
                value,
                cut.expected_revision,
                "controller.operator-prepare",
                .acquire,
                &.{.{ .task = cut.task_id }},
            );
            return receipt_value;
        }
        fn storeControllerAdoption(self: *Self, cut: ControllerAdoption, value: state.Task) !void {
            try store(self).createRecord(
                state.ControllerSuccession,
                "controller_succession",
                cut.succession_id,
                cut.task_id,
                .{
                    .id = cut.succession_id,
                    .task = cut.task_id,
                    .command = try store(self).putObject(cut.encoded),
                    .predecessor = cut.interaction.controller,
                    .handoff = cut.parent.current_occurrence.?,
                    .checkpoint = cut.parent.checkpoint,
                    .outcome = cut.parent.outcome,
                    .event_cut = cut.parent.event_high,
                    .next_message = cut.parent.next_message,
                    .policy = cut.parent.profile,
                    .successor = cut.admitted.successor,
                    .converter = cut.admitted.converter,
                    .conversion_input = try store(self).putObject(cut.admitted.input),
                    .view_works = .{ .items = cut.admitted.works },
                    .phase = .preparing,
                    .operator_admission = .{
                        .revision = value.revision,
                        .event = try std.math.add(u64, value.event_high, 1),
                        .occurrence = cut.pending,
                    },
                },
            );
        }
        pub fn dispatchController(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: occurrence.Occurrence,
            request: data.invocation.Request,
        ) !Step {
            var payload = controllerReply(
                self,
                a,
                initial,
                pending,
                request,
            ) catch |err| return blockControllerRequest(self, a, initial, pending, err);
            defer a.free(payload);
            if (same(request.binding.semantic_identity, contracts.controller.handoff_identity)) {
                switch (controllerHandoff(
                    self,
                    a,
                    initial,
                    pending,
                    payload[0 .. payload.len - 1],
                ) catch |err| return blockControllerRequest(self, a, initial, pending, err)) {
                    .ordinary => {},
                    .progressed => return .progressed,
                    .diagnostic => |diagnostic| {
                        const encoded = try contracts.encodeOwned(
                            ?contracts.controller.Diagnostic,
                            a,
                            diagnostic,
                        );
                        defer a.free(encoded);
                        const replacement = try std.mem.concat(a, u8, &.{
                            payload[0 .. payload.len - 1],
                            encoded,
                        });
                        a.free(payload);
                        payload = replacement;
                    },
                }
            }
            return publishControllerReply(self, a, initial, pending, request, payload);
        }
        fn publishControllerReply(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: occurrence.Occurrence,
            request: data.invocation.Request,
            payload: []const u8,
        ) !Step {
            const reply = try data.invocation.encodeOwned(data.invocation.Result, a, .{
                .request_identity = pending.request,
                .value = payload,
            });
            defer a.free(reply);
            var attempt: state.Digest = undefined;
            try self.io.randomSecure(&attempt);
            var value = initial;
            value.revision = try std.math.add(u64, value.revision, 1);
            value.schedule = .active;
            const db = store(self);
            try db.begin();
            defer db.rollback();
            const saved = try db.putObject(reply);
            try storeControllerOffer(self, a, initial, pending, request, payload, &value);
            _ = try db.settle(Publish, .{
                .id = pending.id,
                .task = value.id,
                .request = pending.request,
            }, .immediate, .{ .attempt = attempt, .reply = saved.digest });
            try persist(self, a, value, initial.revision, "controller.acquire", .preserve);
            return .progressed;
        }
        fn storeControllerOffer(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: occurrence.Occurrence,
            request: data.invocation.Request,
            payload: []const u8,
            value: *state.Task,
        ) !void {
            if (same(request.binding.semantic_identity, contracts.controller.offer_identity)) {
                const controller = initial.controller orelse return error.InvalidControllerBinding;
                const binding_value =
                    try controllerBinding(self, a, initial, controller);
                var program =
                    try self.workspaceProgram(a, initial.id, binding_value.program);
                defer program.deinit();
                var entry = for (self.handlers.entries) |item| {
                    if (item.declaration.controller_import == .deliberate) break item;
                } else return error.MissingCapability;
                entry.controller_envelope = true;
                const proposal = try entry.payload(a, payload);
                const overlay = try controllerOverlay(
                    self,
                    a,
                    initial,
                    controller,
                    pending.id,
                    initial.event_high,
                    initial.next_message,
                    initial.controller_epoch,
                );
                defer a.free(overlay);
                try store(self).createRecord(
                    state.ControllerInteraction,
                    "controller_interaction",
                    pending.id,
                    initial.id,
                    .{
                        .id = pending.id,
                        .task = initial.id,
                        .controller = controller,
                        .epoch = initial.controller_epoch,
                        .offered = try store(self).putObject(payload),
                        .carry = try store(self).putObject(payload[proposal.len..]),
                        .carry_schema = try store(self).putObject(
                            program.value.description.controller.?.carry.bytes,
                        ),
                        .overlay = try store(self).putObject(overlay),
                        .event_cut = initial.event_high,
                        .next_message = initial.next_message,
                        .policy = initial.profile,
                    },
                );
                value.controller_interaction = pending.id;
            }
        }
        pub fn blockControllerRequest(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: occurrence.Occurrence,
            err: anyerror,
        ) !Step {
            return switch (err) {
                error.CorruptState, error.CorruptObject, error.StorageUnavailable => err,
                error.OutOfMemory, error.Capacity => blockedOccurrence(
                    self,
                    a,
                    parent,
                    pending,
                    .capacity,
                ),
                error.Denied => blockedOccurrence(self, a, parent, pending, .denied),
                else => blockedOccurrence(self, a, parent, pending, .incompatible_profile),
            };
        }
        fn controllerOverlayCurrent(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            interaction: state.ControllerInteraction,
        ) !bool {
            if (interaction.next_message != parent.next_message or
                interaction.epoch != parent.controller_epoch) return false;
            const bytes = try store(self).object(a, interaction.overlay, null);
            defer a.free(bytes);
            var overlay = try json.parseAsset(a, bytes, bytes.len);
            defer overlay.deinit();
            const control = json.get(overlay.value, "control") orelse
                return error.InvalidControllerBinding;
            const target = try values.fromJson(
                wc.ControllerTarget,
                a,
                json.get(control, "realization_target") orelse
                    return error.InvalidControllerBinding,
            );
            if (target != .action) return error.InvalidControllerBinding;
            return target.action.realization_revision == parent.realization_revision;
        }
        pub fn refreshControllerOverlay(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: occurrence.Occurrence,
        ) !bool {
            if (pending.work != null or pending.residual != null) return false;
            var route = try Records.read(self, a, .execution_route, pending.id, parent.id);
            defer route.deinit();
            const id = route.value.interaction orelse return false;
            var saved = try record(
                self,
                state.ControllerInteraction,
                a,
                "controller_interaction",
                id,
                parent.id,
            );
            defer saved.deinit();
            if (!std.meta.eql(saved.value.model, pending.id) or !std.meta.eql(
                saved.value.controller,
                parent.controller orelse return error.InvalidControllerBinding,
            )) return error.InvalidControllerBinding;
            if (try controllerOverlayCurrent(self, a, parent, saved.value)) return false;
            if (pending.state != .ready) return error.UnsettledOccurrence;
            const overlay = try controllerOverlay(
                self,
                a,
                parent,
                saved.value.controller,
                id,
                parent.event_high,
                parent.next_message,
                parent.controller_epoch,
            );
            defer a.free(overlay);
            var value = parent;
            value.revision = try std.math.add(u64, parent.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            saved.value.overlay = try store(self).putObject(overlay);
            saved.value.next_message = parent.next_message;
            saved.value.event_cut = parent.event_high;
            saved.value.epoch = parent.controller_epoch;
            try store(self).putRecord(
                state.ControllerInteraction,
                "controller_interaction",
                id,
                parent.id,
                saved.value,
            );
            try persist(self, a, value, parent.revision, "controller.overlay", .preserve);
            return true;
        }
    };
}
