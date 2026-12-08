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

pub fn progressed(stored: ?state.CutRecord) ?state.CutRecord {
    var record = stored orelse return null;
    if (record.class == null) return null;
    record.reopens = 0;
    return record;
}

pub fn retried(record: state.CutRecord) bool {
    return record.class == .transient and record.refusals < limit and
        record.refusals % retries != 0;
}

pub fn refuses(record: state.CutRecord) bool {
    const class = record.class orelse return false;
    return class != .transient or record.refusals >= limit;
}

pub fn abandons(
    cancelling: bool,
    stored: ?state.CutRecord,
    frozen_cancel: bool,
    guest_quantum: u64,
    sliced: bool,
) bool {
    if (!cancelling or frozen_cancel) return false;
    const held = if (stored) |record| record.class != null else false;
    return held or (sliced and guest_quantum != 0);
}

pub fn settledTurn(record: state.CutRecord, turn: ?state.OuterOperation) ?state.OuterOperation {
    var kept = turn orelse return null;
    if (record.class == .transient) return kept;
    kept.attempt = null;
    kept.omission = null;
    return kept;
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

pub const Pacing = struct {
    entries: [16]?Entry = @splat(null),
    live: u8 = 0,
    const Entry = struct { subject: workspace.Subject, until: i96 };

    pub fn waits(self: *Pacing, subject: workspace.Subject, io: std.Io) bool {
        if (self.live == 0) return false;
        const held = self.slot(subject) orelse return false;
        if (now(io) < held.*.?.until) return true;
        self.drop(held);
        return false;
    }

    fn pace(self: *Pacing, subject: workspace.Subject, record: state.CutRecord, io: std.Io) void {
        const at = now(io);
        const held = self.slot(subject) orelse self.spare(at) orelse return;
        if (held.* == null) self.live += 1;
        const step: u6 = @intCast((record.refusals -| 1) % retries);
        const base: i96 = 100 * std.time.ns_per_ms;
        held.* = .{ .subject = subject, .until = at + @min(5 * std.time.ns_per_s, base << step) };
    }

    pub fn clear(self: *Pacing, subject: workspace.Subject) void {
        if (self.live == 0) return;
        if (self.slot(subject)) |held| self.drop(held);
    }

    fn drop(self: *Pacing, held: *?Entry) void {
        held.* = null;
        self.live -= 1;
    }

    fn slot(self: *Pacing, subject: workspace.Subject) ?*?Entry {
        for (&self.entries) |*held| if (held.*) |entry| {
            if (contracts.eql(entry.subject, subject)) return held;
        };
        return null;
    }

    fn spare(self: *Pacing, at: i96) ?*?Entry {
        for (&self.entries) |*held| if (held.* == null) return held;
        for (&self.entries) |*held| if (held.*.?.until <= at) {
            self.drop(held);
            return held;
        };
        return null;
    }

    fn now(io: std.Io) i96 {
        return std.Io.Clock.awake.now(io).nanoseconds;
    }
};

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
            if (!refuses(record)) return;
            if (abandons(cancelling, record, record.cancel, 0, false)) return;
            return raise(self, record);
        }

        pub fn refuseCut(
            self: *Self,
            a: std.mem.Allocator,
            subject: workspace.Subject,
            value: Refused,
            cancel: bool,
            command: Command,
        ) !Outcome {
            errdefer self.namespace.fence();
            try Lifecycle.release(self, a, .retire);
            var parent = try self.task(a, subject.task);
            defer parent.deinit();
            if (subject.work) |id|
                return refuseWork(self, a, parent.value, id, value, cancel, command);
            if (subject.residual) |id|
                return refuseResidual(self, a, parent.value, id, value, cancel);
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
            const cancelling = parent.value.cancellation != null and
                !parent.value.cancellation_applied;
            if (abandons(cancelling, record, cancel, 0, false))
                return .{
                    .step = try abandonRoot(self, a, parent.value, operation),
                    .admitted = null,
                };
            operation.cut = record;
            try store(self).begin();
            defer store(self).rollback();
            try Controller.putRootOperation(self, a, operation);
            if (retried(record)) return retry(self, subject, record);
            var task = parent.value;
            task.revision = try std.math.add(u64, task.revision, 1);
            task.blocker = .publication_refused;
            task.schedule = .parked;
            try blockedEvent(self, a, &task, record);
            try Records.persist(self, a, task, parent.value.revision, "task.blocked", .preserve);
            Scheduling.runnableRemove(self, task.id);
            return .{ .step = .waiting, .admitted = null };
        }

        pub fn abandonRoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation: state.RootOperation,
        ) !task_types.Step {
            var row = operation;
            try store(self).begin();
            defer store(self).rollback();
            row.pending = null;
            row.cut = null;
            try Controller.putRootOperation(self, a, row);
            try self.namespace.commit("controller.turn-abandoned");
            self.scheduling.cut_pacing.clear(.{ .task = parent.id });
            const active = self.active orelse return .progressed;
            if (active.subject != .root) return .progressed;
            if (!contracts.eql(active.task, parent.id)) return .progressed;
            try active.driver.root.lose();
            try Lifecycle.destroyActive(self);
            return .progressed;
        }

        fn refuseResidual(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
            value: Refused,
            cancel: bool,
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
            const retry_now = retried(record);
            if (!retry_now) {
                residual.blocker = .publication_refused;
                residual.schedule = .parked;
            }
            try store(self).begin();
            defer store(self).rollback();
            try Controller.putResidual(self, saved.value, residual);
            if (retry_now) return retry(self, subject, record);
            var task = parent;
            task.revision = try std.math.add(u64, task.revision, 1);
            try blockedEvent(self, a, &task, record);
            try Residuals.residualProgressEvent(self, a, &task, residual);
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
            const cancelling = work.cancellation != null and !work.cancellation_applied;
            const kept = retried(record) or abandons(cancelling, record, cancel, 0, false);
            work.blocker = if (kept) null else .publication_refused;
            work.schedule = if (kept) .queued else .parked;
            try store(self).begin();
            defer store(self).rollback();
            try Lifecycle.requireCustody(self, a, parent.id, id);
            var task = parent;
            if (!kept) try blockedEvent(self, a, &task, record);
            work.event_watermark = try std.math.add(u64, task.event_high, 1);
            try Publication.writeWorkspaceWork(self, &work, .{ .replace = saved.value });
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
            if (!kept) return .{ .step = .waiting, .admitted = admitted };
            if (retried(record)) self.scheduling.cut_pacing.pace(subject, record, self.io);
            return .{ .step = .progressed, .admitted = admitted };
        }

        pub fn cancelRoot(self: *Self, a: std.mem.Allocator, value: *state.Task) !void {
            var saved = try Controller.rootOperation(self, a, value.*) orelse return;
            defer saved.deinit();
            const row = &saved.value;
            const record = try current(self, value.*, .{ .root = row });
            if (value.blocker == .publication_refused) value.blocker = null;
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
            const cancelling = value.cancellation != null and !value.cancellation_applied;
            try admit(self, value, .{ .root = &saved.value }, cancelling);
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
            const cancelling = value.cancellation != null and !value.cancellation_applied;
            if (!refuses(next) or abandons(cancelling, next, next.cancel, 0, false)) return saved;
            var task = value;
            task.revision = try std.math.add(u64, task.revision, 1);
            task.blocker = .publication_refused;
            task.schedule = .parked;
            try store(self).begin();
            defer store(self).rollback();
            try Controller.putRootOperation(self, a, row.*);
            try blockedEvent(self, a, &task, next);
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
                const cut = work.value.cut.?;
                if (work.value.blocker != null) try blockedEvent(self, a, value, cut);
            };
            const publications = try a.alloc(state.WorkPublication, works.items.len);
            defer a.free(publications);
            for (works.items, publications) |*saved, *publication| {
                const work = &saved.value;
                work.event_watermark = try std.math.add(u64, value.event_high, 1);
                try Publication.writeWorkspaceWork(self, work, .{ .replace = work.* });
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
            if (refuses(work.cut.?)) {
                work.blocker = .publication_refused;
                work.schedule = .parked;
            }
            return saved;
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
                    if (contracts.eql(work.value.id, id)) return work.value.blocker == null;
                }
                return true;
            }
            const id = subject.residual orelse return true;
            const Residual = state.ControllerResidual;
            var saved =
                try Records.record(self, Residual, a, "controller_residual", id, parent.id);
            defer saved.deinit();
            const prior = saved.value;
            const row = &saved.value;
            const record = try current(self, parent.*, .{ .residual = row });
            if (row.outer_operation == null and record.class == null) return true;
            row.cut = try reopenedTurn(self, a, record, row.outer_operation);
            const blocks = refuses(row.cut.?);
            if (blocks) {
                row.blocker = .publication_refused;
                row.schedule = .parked;
                try blockedEvent(self, a, parent, row.cut.?);
            }
            try Controller.putResidual(self, prior, row.*);
            if (blocks) try Residuals.residualProgressEvent(self, a, parent, row.*);
            return !blocks;
        }

        fn retry(self: *Self, subject: workspace.Subject, record: state.CutRecord) !Outcome {
            try self.namespace.commit("controller.cut-refused");
            self.scheduling.cut_pacing.pace(subject, record, self.io);
            return .{ .step = .progressed, .admitted = null };
        }

        pub fn blockedEvent(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            record: state.CutRecord,
        ) !void {
            try Records.event(self, value, .blocked, try std.fmt.allocPrint(
                a,
                "{{\"error\":\"{s}\",\"class\":\"{s}\",\"count\":\"{d}\"}}",
                .{ record.@"error".text(), @tagName(record.class.?), count(record) },
            ));
        }
    };
}
