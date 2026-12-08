const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const evaluator = @import("protean_evaluator");
const state = @import("../state.zig");
const workspace = @import("../workspace_state.zig");
const certification = @import("../certification.zig");
const Sha256 = @import("protean_content").Sha256;
const task_types = @import("types.zig");
const wp = @import("../workspace_projection.zig");
const Refused = evaluator.Driver.Refused;

pub const retries = 3;
pub const limit = 8;

pub const Turn = union(enum) {
    root: *const state.RootOperation,
    residual: *const state.ControllerResidual,
    work: *const workspace.Work,

    pub fn stored(self: Turn) ?state.CutRecord {
        return switch (self) {
            inline else => |row| row.cut,
        };
    }
    pub fn pending(self: Turn) ?state.OuterOperation {
        return switch (self) {
            .root => |row| row.pending,
            inline else => |row| row.outer_operation,
        };
    }
};

pub fn premises(task: state.Task, turn: Turn) state.Digest {
    var digest: Sha256 = .init(.{});
    digest.update(@tagName(turn));
    digest.update(&task.runtime_identity);
    digest.update(&task.profile.digest);
    switch (turn) {
        .root => {
            reference(&digest, task.controller_runtime);
            revision(&digest, task.realization_revision);
        },
        .residual => |row| {
            reference(&digest, row.runtime);
            digest.update(&row.controller);
        },
        .work => |row| {
            reference(&digest, row.runtime);
            revision(&digest, row.realization_revision);
        },
    }
    return digest.finalResult();
}

fn reference(digest: *Sha256, value: ?state.Reference) void {
    if (value) |held| digest.update(&held.digest) else digest.update("-");
}

fn revision(digest: *Sha256, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    digest.update(&bytes);
}

pub fn under(stored: ?state.CutRecord, premise: state.Digest, voided: bool) state.CutRecord {
    const held = stored orelse return .{ .premises = premise };
    if (voided or !contracts.eql(held.premises, premise)) return .{ .premises = premise };
    return held;
}

pub fn refused(record: state.CutRecord, value: Refused, cancel: bool) state.CutRecord {
    var next = record;
    next.refusals +|= 1;
    next.cancel = cancel;
    switch (value.origin) {
        .kosmos => |failure| {
            next.class = certification.cutClass(failure.err);
            next.@"error" = .of(@errorName(failure.err));
            next.reason = .of(failure.reason);
        },
        .cut => |cause| {
            next.class = .deterministic;
            next.@"error" = .of(cause.name);
            next.reason = .{};
        },
    }
    if (value.pair) |pair| next.pair = pairOf(pair);
    return next;
}

pub fn reopened(record: state.CutRecord, pair: ?state.CutPair) state.CutRecord {
    var next = record;
    next.reopens +|= 1;
    if (next.pair == null) next.pair = pair;
    if (next.reopens >= limit and (next.class orelse .transient) == .transient) {
        next.class = .unclassified;
        next.@"error" = .of("ReopenLimit");
        next.reason = .{};
    }
    return next;
}

pub fn refusalOf(prior: ?state.CutRecord, after: state.CutRecord) bool {
    if (after.class == null) return false;
    const bases = [_]?state.CutRecord{ prior, .{ .premises = after.premises } };
    for (bases) |candidate| {
        const base = candidate orelse continue;
        if (contracts.eql(base.premises, after.premises) and
            after.refusals == base.refusals +| 1 and
            after.reopens == base.reopens) return true;
    }
    return false;
}

pub fn reopenOf(prior: ?state.CutRecord, after: state.CutRecord) bool {
    const base = prior orelse return false;
    return contracts.eql(base.premises, after.premises) and
        after.refusals == base.refusals and after.reopens == base.reopens +| 1;
}

pub fn residualBlocks(record: state.CutRecord) bool {
    return decide(record, false, .refusal) == .blocks;
}

pub fn progressed(stored: ?state.CutRecord) ?state.CutRecord {
    var record = stored orelse return null;
    if (record.class == null) return null;
    record.reopens = 0;
    return record;
}

pub const Case = struct {
    record: ?state.CutRecord,
    cancelling: bool,
    cancel: bool,
    quantum: u64 = 0,
    sliced: bool = false,
};
pub const Moment = enum { refusal, reopen };
pub const Blocked = struct { @"error": state.CutName, class: state.CutClass, count: u32 };
pub const Verdict = union(enum) { runs, retries, abandons, blocks: Blocked };

pub fn verdict(case: Case, moment: Moment) Verdict {
    if (abandons(case)) return .abandons;
    const record = case.record orelse return .runs;
    const class = record.class orelse return .runs;
    switch (moment) {
        .refusal => if (retried(record)) return .retries,
        .reopen => if (!refuses(record)) return .runs,
    }
    return .{ .blocks = .{
        .@"error" = record.@"error",
        .class = class,
        .count = count(record),
    } };
}

fn decide(record: state.CutRecord, cancelling: bool, moment: Moment) Verdict {
    const case: Case = .{ .record = record, .cancelling = cancelling, .cancel = record.cancel };
    return verdict(case, moment);
}

fn retried(record: state.CutRecord) bool {
    return record.class == .transient and record.refusals < limit and
        record.refusals % retries != 0;
}

fn refuses(record: state.CutRecord) bool {
    const class = record.class orelse return false;
    return class != .transient or record.refusals >= limit;
}

pub fn abandonsRefused(record: state.CutRecord) bool {
    const case: Case = .{ .record = record, .cancelling = true, .cancel = record.cancel };
    return record.class != null and verdict(case, .reopen) == .abandons;
}

fn abandons(case: Case) bool {
    if (!case.cancelling or case.cancel) return false;
    const held = if (case.record) |record| record.class != null else false;
    return held or (case.sliced and case.quantum != 0);
}

fn cancels(row: anytype) bool {
    return row.cancellation != null and !row.cancellation_applied;
}

fn blocking(judged: Verdict) ?Blocked {
    return switch (judged) {
        .blocks => |held| held,
        else => null,
    };
}

pub fn settledTurn(record: state.CutRecord, turn: ?state.OuterOperation) ?state.OuterOperation {
    var kept = turn orelse return null;
    if (record.class == .transient) return kept;
    kept.attempt = null;
    kept.omission = null;
    return kept;
}

fn clearSlots(
    record: state.CutRecord,
    settlement: ?evaluator.Settlement,
    work: *workspace.Work,
) void {
    const key = certification.settledKey(settlement orelse return) orelse return;
    for (certification.workSlots(work)) |slot| {
        const turn = slot orelse continue;
        const attempt = certification.turnAttempt(turn.*) orelse continue;
        if (attempt.issuer == key.issuer and attempt.sequence == key.sequence)
            turn.* = settledTurn(record, turn.*);
    }
}

pub fn count(record: state.CutRecord) u32 {
    return if (record.class == .unclassified) record.reopens else record.refusals;
}

pub fn pairOf(pair: certification.Pair) state.CutPair {
    return .{ .artifact = pair.artifact, .compiler = pair.compiler, .code = pair.code };
}

fn pendingPair(turn: ?state.OuterOperation) ?state.CutPair {
    const held = turn orelse return null;
    if (held.attempt) |attempt|
        return .{
            .artifact = attempt.artifact,
            .compiler = attempt.compiler,
            .code = attempt.code,
        };
    if (held.omission) |omitted| return pairOf(omitted.pair);
    return null;
}

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Residuals = @import("controller_residuals.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Publication = @import("workspace_publication.zig").Operations(Types, Self);
        const store = Lifecycle.store;
        pub const Command = struct {
            operation_id: ?[]const u8 = null,
            request: state.Digest = @splat(0),
            command: ?workspace.PublicationCommand = null,
            work: ?workspace.Work = null,
        };
        pub const Outcome = struct { step: task_types.Step, admitted: ?task_types.Admission };

        pub fn current(self: *Self, parent: state.Task, turn: Turn) !state.CutRecord {
            const stored = turn.stored();
            return under(stored, premises(parent, turn), try voided(self, stored, turn.pending()));
        }

        fn voided(self: *Self, stored: ?state.CutRecord, turn: ?state.OuterOperation) !bool {
            const owner = self.certifier orelse return false;
            const record = stored orelse return false;
            for ([_]?state.CutPair{ record.pair, pendingPair(turn) }) |candidate| {
                const pair = candidate orelse continue;
                if (try owner.fenced(.{
                    .artifact = pair.artifact,
                    .compiler = pair.compiler,
                    .code = pair.code,
                })) return true;
            }
            return false;
        }

        fn raise(self: *Self, record: state.CutRecord) error{PublicationRefused} {
            self.scheduling.cut_refusal = record;
            return error.PublicationRefused;
        }

        pub fn admit(self: *Self, parent: state.Task, turn: Turn, cancelling: bool) !void {
            const record = try current(self, parent, turn);
            if (decide(record, cancelling, .reopen) == .blocks) return raise(self, record);
        }

        pub fn fenceOf(self: *Self) void {
            if (!self.scheduling.fence_decided) self.namespace.fence();
        }

        const Staged = struct {
            settlement: ?evaluator.Settlement,
            settling: ?evaluator.Settling,

            fn stage(staged: Staged, owner: ?*certification.Owner) !void {
                const settlement = staged.settlement orelse return;
                const held = staged.settling orelse return;
                const certifier = owner orelse return;
                try certifier.settleIn(held.subject, held.revision, settlement, held.image);
            }
        };

        pub fn refuseFirst(self: *Self, value: Refused) anyerror {
            self.scheduling.fence_decided = true;
            store(self).rollback();
            const driver = self.active.?.driver.driverOf();
            const staged: Staged = .{ .settlement = value.settlement, .settling = driver.settling() };
            defer if (staged.settlement) |held| if (staged.settling) |owner| owner.free(held);
            settleFirst(self, driver, staged) catch |err| {
                self.namespace.fence();
                return err;
            };
            return value.cause();
        }

        fn settleFirst(self: *Self, driver: *evaluator.Driver, staged: Staged) !void {
            if (staged.settlement) |held| if (self.certifier) |owner|
                try owner.registerSettlement(held, driver.source());
            try Lifecycle.endActive(self, .discard);
            if (staged.settlement == null or self.certifier == null) return;
            try store(self).begin();
            defer store(self).rollback();
            try staged.stage(self.certifier);
            try self.namespace.commit("certification.refusal");
        }

        pub fn refuseCut(
            self: *Self,
            a: std.mem.Allocator,
            subject: workspace.Subject,
            value: Refused,
            cancel: bool,
            command: Command,
        ) !Outcome {
            self.scheduling.fence_decided = false;
            return applyRefusal(self, a, subject, value, cancel, command) catch |err| {
                self.scheduling.fence_decided = true;
                return err;
            };
        }

        fn applyRefusal(
            self: *Self,
            a: std.mem.Allocator,
            subject: workspace.Subject,
            value: Refused,
            cancel: bool,
            command: Command,
        ) !Outcome {
            const driver = self.active.?.driver.driverOf();
            const staged: Staged = .{ .settlement = value.settlement, .settling = driver.settling() };
            defer if (staged.settlement) |held| if (staged.settling) |owner| owner.free(held);
            if (staged.settlement) |held| if (self.certifier) |owner|
                owner.registerSettlement(held, driver.source()) catch |err| {
                    self.namespace.fence();
                    return err;
                };
            Lifecycle.endActive(self, .discard) catch |err| {
                self.namespace.fence();
                return err;
            };
            errdefer if (staged.settlement != null) self.namespace.fence();
            var parent = try self.task(a, subject.task);
            defer parent.deinit();
            if (subject.work) |id|
                return refuseWork(self, a, parent.value, id, value, cancel, command, staged);
            if (subject.residual) |id|
                return refuseResidual(self, a, parent.value, id, value, cancel, staged);
            var saved = try Controller.rootOperation(self, a, parent.value);
            defer if (saved) |*held| held.deinit();
            var operation: state.RootOperation = if (saved) |held| held.value else .{
                .id = Controller.rootIdentity(parent.value.id),
                .task = parent.value.id,
                .execution_revision = parent.value.execution_revision,
                .pending = null,
            };
            const prior = try current(self, parent.value, .{ .root = &operation });
            const record = refused(prior, value, cancel);
            operation.pending = settledTurn(record, operation.pending);
            const v = decide(record, cancels(parent.value), .refusal);
            if (v == .abandons)
                return .{
                    .step = try abandonRoot(self, a, parent.value, operation, staged),
                    .admitted = null,
                };
            operation.cut = record;
            try store(self).begin();
            defer store(self).rollback();
            try Controller.putRootOperation(self, a, operation);
            try staged.stage(self.certifier);
            const blocked = switch (v) {
                .blocks => |held| held,
                else => return retry(self, subject, record),
            };
            var task = parent.value;
            task.revision = try std.math.add(u64, task.revision, 1);
            task.blocker = .publication_refused;
            task.schedule = .parked;
            try blockedEvent(self, a, &task, blocked);
            try Records.persist(self, a, task, parent.value.revision, "task.blocked", .preserve);
            Scheduling.runnableRemove(self, task.id);
            return .{ .step = .waiting, .admitted = null };
        }

        pub fn abandonWork(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            reason: state.Reason,
            operation_id: []const u8,
            request: state.Digest,
            command: workspace.PublicationCommand,
        ) !task_types.Admission {
            if (reason.bytes.len > 256 or !std.unicode.utf8ValidateSlice(reason.bytes))
                return error.InvalidParams;
            var work = initial;
            work.guard = null;
            if (work.cancellation == null) work.cancellation = reason;
            work.control_revision = try std.math.add(u64, work.control_revision, 1);
            work.execution_revision = try std.math.add(u64, work.execution_revision, 1);
            work.outer_operation = null;
            work.cut = null;
            work.blocker = null;
            work.schedule = .queued;
            try store(self).begin();
            defer store(self).rollback();
            try Lifecycle.requireCustody(self, a, parent.id, work.id);
            work.event_watermark = try std.math.add(u64, parent.event_high, 1);
            try Publication.writeWorkspaceWork(self, &work, .replace);
            const snapshot = try Records.snapshotRecord(
                self,
                workspace.Work,
                a,
                "workspace_work",
                work.id,
                parent.id,
            );
            const admitted = try Publication.workspaceCommit(
                self,
                a,
                parent,
                operation_id,
                request,
                work.id,
                .work,
                snapshot,
                command,
            );
            Scheduling.unpace(self, .{ .task = parent.id, .work = work.id });
            Scheduling.claim(self, parent.id);
            return admitted;
        }

        pub fn abandonRoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation: state.RootOperation,
            staged: Staged,
        ) !task_types.Step {
            if (self.active) |active| if (active.subject == .root and
                contracts.eql(active.task, parent.id)) try Lifecycle.endActive(self, .discard);
            var row = operation;
            var task = parent;
            const kept: state.RootCut = .from(task);
            task.revision = try std.math.add(u64, task.revision, 1);
            task.execution_revision = try std.math.add(u64, task.execution_revision, 1);
            if (task.blocker == .publication_refused) task.blocker = null;
            row.execution_revision = task.execution_revision;
            row.pending = null;
            row.cut = null;
            try store(self).begin();
            defer store(self).rollback();
            try Controller.putRootOperation(self, a, row);
            try staged.stage(self.certifier);
            try Records.subjectPublicationEvent(
                self,
                &task,
                .execution,
                "{}",
                &.{},
                &.{},
                null,
                null,
                .{ .before = kept, .after = kept },
            );
            const transition = "controller.turn-abandoned";
            try Records.persist(self, a, task, parent.revision, transition, .preserve);
            Scheduling.unpace(self, .{ .task = parent.id });
            return .progressed;
        }

        fn refuseResidual(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
            value: Refused,
            cancel: bool,
            staged: Staged,
        ) !Outcome {
            const subject: workspace.Subject = .{ .task = parent.id, .residual = id };
            const Residual = state.ControllerResidual;
            var saved = try Records.record(self, Residual, a, "controller_residual", id, parent.id);
            defer saved.deinit();
            var residual = saved.value;
            const prior = try current(self, parent, .{ .residual = &residual });
            const record = refused(prior, value, cancel);
            residual.cut = record;
            residual.outer_operation = settledTurn(record, residual.outer_operation);
            const blocked = blocking(decide(record, false, .refusal));
            if (blocked != null) {
                residual.blocker = .publication_refused;
                residual.schedule = .parked;
            }
            try store(self).begin();
            defer store(self).rollback();
            try Controller.putResidual(self, residual);
            try staged.stage(self.certifier);
            var task = parent;
            task.revision = try std.math.add(u64, task.revision, 1);
            if (blocked) |held| try blockedEvent(self, a, &task, held);
            try Residuals.residualProgressEvent(self, a, &task, residual);
            if (blocked == null) {
                const transient = "controller.cut-refused";
                try Records.persist(self, a, task, parent.revision, transient, .preserve);
                Scheduling.pace(self, subject, record.refusals);
                return .{ .step = .progressed, .admitted = null };
            }
            const transition = "controller.residual-held";
            try Records.persist(self, a, task, parent.revision, transition, .preserve);
            Scheduling.subjectRemove(self, subject);
            return .{ .step = .waiting, .admitted = null };
        }

        fn refuseWork(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
            value: Refused,
            cancel: bool,
            command: Command,
            staged: Staged,
        ) !Outcome {
            const subject: workspace.Subject = .{ .task = parent.id, .work = id };
            var saved = try self.workspaceWork(a, parent.id, id);
            defer saved.deinit();
            var work = saved.value;
            if (command.work) |initial| {
                work.control_revision = initial.control_revision;
                work.cancellation = initial.cancellation;
                if (work.cancellation != null) work.guard = null;
            }
            const record = refused(try current(self, parent, .{ .work = &work }), value, cancel);
            work.cut = record;
            work.outer_operation = settledTurn(record, work.outer_operation);
            clearSlots(record, value.settlement, &work);
            const v = decide(record, cancels(work), .refusal);
            const blocked = blocking(v);
            work.blocker = if (blocked == null) null else .publication_refused;
            work.schedule = if (blocked == null) .queued else .parked;
            try store(self).begin();
            defer store(self).rollback();
            try Lifecycle.requireCustody(self, a, parent.id, id);
            var task = parent;
            if (blocked) |held| try blockedEvent(self, a, &task, held);
            work.event_watermark = try std.math.add(u64, task.event_high, 1);
            try Publication.writeWorkspaceWork(self, &work, .replace);
            try staged.stage(self.certifier);
            const snapshot =
                try Records.snapshotRecord(self, workspace.Work, a, "workspace_work", id, task.id);
            const admitted = try Publication.workspaceCommit(
                self,
                a,
                task,
                command.operation_id,
                command.request,
                id,
                .work,
                snapshot,
                command.command,
            );
            if (blocked != null) return .{ .step = .waiting, .admitted = admitted };
            if (v == .retries) Scheduling.pace(self, subject, record.refusals);
            return .{ .step = .progressed, .admitted = admitted };
        }

        pub fn cancelRoot(self: *Self, a: std.mem.Allocator, value: *state.Task) !void {
            var saved = try Controller.rootOperation(self, a, value.*) orelse return;
            defer saved.deinit();
            const row = &saved.value;
            const record = try current(self, value.*, .{ .root = row });
            if (value.blocker == .publication_refused) value.blocker = null;
            if (row.pending != null and abandonsRefused(record)) {
                value.execution_revision = try std.math.add(u64, value.execution_revision, 1);
                row.execution_revision = value.execution_revision;
                row.pending = null;
                row.cut = null;
                try Controller.putRootOperation(self, a, row.*);
                const kept: state.RootCut = .from(value.*);
                const cut: state.RootPublication = .{ .before = kept, .after = kept };
                try Records.subjectPublicationEvent(
                    self,
                    value,
                    .execution,
                    "{}",
                    &.{},
                    &.{},
                    null,
                    null,
                    cut,
                );
                Scheduling.unpace(self, .{ .task = value.id });
                const active = self.active orelse return;
                if (active.subject != .root or !contracts.eql(active.task, value.id)) return;
                return Lifecycle.endActive(self, .discard);
            }
            if (row.pending == null or record.class != null) return;
            row.cut = try reopenedTurn(self, a, record, row.pending);
            try Controller.putRootOperation(self, a, row.*);
        }

        pub fn reopenedTurn(
            self: *Self,
            a: std.mem.Allocator,
            record: state.CutRecord,
            turn: ?state.OuterOperation,
        ) !state.CutRecord {
            var next = reopened(record, pendingPair(turn));
            if (next.class == .unclassified and record.class == null) {
                const pending = turn orelse return next;
                const bytes = try store(self).object(a, pending.control, null);
                defer a.free(bytes);
                var control = try contracts.decodeOwned(data.invocation.Control, a, bytes);
                defer control.deinit();
                next.cancel = control.value == .cancel;
            }
            return next;
        }

        pub fn gateCancel(self: *Self, a: std.mem.Allocator, value: state.Task) !void {
            var saved = try Controller.rootOperation(self, a, value) orelse return;
            defer saved.deinit();
            try admit(self, value, .{ .root = &saved.value }, true);
        }

        pub fn gateResume(self: *Self, a: std.mem.Allocator, value: state.Task) !void {
            var saved = try Controller.rootOperation(self, a, value) orelse return;
            defer saved.deinit();
            try admit(self, value, .{ .root = &saved.value }, cancels(value));
        }

        pub fn reopenRoot(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
        ) !?contracts.Decoded(state.RootOperation) {
            var saved = try Controller.rootOperation(self, a, value) orelse return null;
            errdefer saved.deinit();
            const row = &saved.value;
            const record = try current(self, value, .{ .root = row });
            if (row.pending == null and record.class == null) {
                saved.deinit();
                return null;
            }
            const next = try reopenedTurn(self, a, record, row.pending);
            row.cut = next;
            const blocked = blocking(decide(next, cancels(value), .reopen)) orelse
                return saved;
            var task = value;
            task.revision = try std.math.add(u64, task.revision, 1);
            task.blocker = .publication_refused;
            task.schedule = .parked;
            try store(self).begin();
            defer store(self).rollback();
            try Controller.putRootOperation(self, a, row.*);
            try blockedEvent(self, a, &task, blocked);
            const transition = "controller.reopen-limit";
            try Records.persist(self, a, task, value.revision, transition, .preserve);
            Scheduling.runnableRemove(self, task.id);
            return raise(self, next);
        }

        pub fn reopenTurns(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            root: ?state.RootOperation,
            eligible: *std.ArrayList(workspace.Subject),
        ) !void {
            if (root) |row| try Controller.putRootOperation(self, a, row);
            var works: std.ArrayList(contracts.Decoded(workspace.Work)) = .empty;
            defer {
                for (works.items) |*work| work.deinit();
                works.deinit(a);
            }
            for (eligible.items) |child| if (child.work) |id| {
                var work = try reopenWork(self, a, value.*, id) orelse continue;
                works.append(a, work) catch |err| {
                    work.deinit();
                    return err;
                };
                if (reopenedWork(work.value)) |held| try blockedEvent(self, a, value, held);
            };
            const publications = try a.alloc(state.WorkPublication, works.items.len);
            defer a.free(publications);
            for (works.items, publications) |*saved, *publication| {
                const work = &saved.value;
                work.event_watermark = try std.math.add(u64, value.event_high, 1);
                try Publication.writeWorkspaceWork(self, work, .replace);
                const ref = try wp.reference(a, .work, work.id);
                const observed = try Access.freezeWorkspaceWork(self, a, value.id, ref, false);
                const snapshot = try contracts.encodeOwned(workspace.WorkObservation, a, observed);
                defer a.free(snapshot);
                _ = try store(self).putObject(snapshot);
                publication.* = try Access.workPublication(a, observed);
            }
            try Records.publicationEvent(self, value, .resumed, "{}", publications, null);
            var kept: usize = @min(eligible.items.len, 1);
            for (eligible.items[kept..]) |child| {
                if (!try reopenChild(self, a, value, child, works.items)) continue;
                eligible.items[kept] = child;
                kept += 1;
            }
            eligible.shrinkRetainingCapacity(kept);
        }

        fn reopenWork(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
        ) !?contracts.Decoded(workspace.Work) {
            var saved = try self.workspaceWork(a, parent.id, id);
            errdefer saved.deinit();
            const work = &saved.value;
            const turn = work.outer_operation orelse {
                saved.deinit();
                return null;
            };
            const record = try current(self, parent, .{ .work = work });
            try Lifecycle.requireCustody(self, a, parent.id, id);
            work.cut = try reopenedTurn(self, a, record, turn);
            if (reopenedWork(work.*) != null) {
                work.blocker = .publication_refused;
                work.schedule = .parked;
            }
            return saved;
        }

        fn reopenedWork(work: workspace.Work) ?Blocked {
            return blocking(decide(work.cut.?, cancels(work), .reopen));
        }

        fn reopenChild(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            subject: workspace.Subject,
            works: []const contracts.Decoded(workspace.Work),
        ) !bool {
            if (subject.work) |id| {
                for (works) |work| {
                    if (contracts.eql(work.value.id, id)) return reopenedWork(work.value) == null;
                }
                return true;
            }
            const id = subject.residual orelse return true;
            const Residual = state.ControllerResidual;
            var saved =
                try Records.record(self, Residual, a, "controller_residual", id, parent.id);
            defer saved.deinit();
            const row = &saved.value;
            const record = try current(self, parent.*, .{ .residual = row });
            if (row.outer_operation == null and record.class == null) return true;
            row.cut = try reopenedTurn(self, a, record, row.outer_operation);
            const blocked = blocking(decide(row.cut.?, false, .reopen));
            if (blocked) |held| {
                row.blocker = .publication_refused;
                row.schedule = .parked;
                try blockedEvent(self, a, parent, held);
            }
            try Controller.putResidual(self, row.*);
            try Residuals.residualProgressEvent(self, a, parent, row.*);
            return blocked == null;
        }

        fn retry(self: *Self, subject: workspace.Subject, record: state.CutRecord) !Outcome {
            try self.namespace.commit("controller.cut-refused");
            Scheduling.pace(self, subject, record.refusals);
            return .{ .step = .progressed, .admitted = null };
        }

        fn blockedEvent(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            blocked: Blocked,
        ) !void {
            try Records.event(self, value, .blocked, try std.fmt.allocPrint(
                a,
                "{{\"error\":\"{s}\",\"class\":\"{s}\",\"count\":\"{d}\"}}",
                .{ blocked.@"error".text(), @tagName(blocked.class), blocked.count },
            ));
        }
    };
}
