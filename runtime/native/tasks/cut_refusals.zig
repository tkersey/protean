//! A publication refused at a resident cut is an outcome of the turn that
//! tried it, never a process failure. The owner counts it on the subject's
//! own turn row (the root operation, the residual, or the work), retries a
//! transient refusal of a root or residual a few times in process, and
//! blocks the subject when a retry cannot help. A reopen of the same turn
//! under the same premises is refused once the count says a retry cannot help.
const std = @import("std");
const kosmos = @import("kosmos");
const evaluator = @import("protean_evaluator");
const state = @import("../state.zig");
const workspace = @import("../workspace_state.zig");
const certification = @import("../certification.zig");
const Sha256 = @import("protean_content").Sha256;
const task_types = @import("types.zig");
const Refused = evaluator.Driver.Refused;

/// In-process tries of a transient refusal before the subject blocks.
pub const retries = 3;
/// Refusals, or reopens without guest progress, after which a reopen is refused.
pub const limit = 8;

/// This process's tries of each refused turn and the wait before its next.
/// Nothing here is durable; with no slot free, the refused subject blocks.
pub const Backoffs = struct {
    entries: [16]?Entry = @splat(null),
    const Entry = struct { subject: workspace.Subject, until: i96 = 0, tries: u32 = 0 };

    pub fn waits(self: *Backoffs, subject: workspace.Subject, io: std.Io) bool {
        const held = self.slot(subject) orelse return false;
        return now(io) < held.*.?.until;
    }

    /// Count a try and wait 100 ms doubled per earlier try, at most 5 s.
    /// False once `retries` tries are spent or no slot is free.
    fn hold(self: *Backoffs, subject: workspace.Subject, io: std.Io) bool {
        const at = now(io);
        const held = self.slot(subject) orelse self.spare(at) orelse return false;
        var entry = held.* orelse Entry{ .subject = subject };
        entry.tries += 1;
        if (entry.tries >= retries) {
            held.* = null;
            return false;
        }
        const base: i96 = 100 * std.time.ns_per_ms;
        entry.until = at + @min(5 * std.time.ns_per_s, base << @intCast(entry.tries - 1));
        held.* = entry;
        return true;
    }

    pub fn clear(self: *Backoffs, subject: workspace.Subject) void {
        if (self.slot(subject)) |held| held.* = null;
    }

    fn slot(self: *Backoffs, subject: workspace.Subject) ?*?Entry {
        for (&self.entries) |*held| if (held.*) |entry| {
            if (std.meta.eql(entry.subject, subject)) return held;
        };
        return null;
    }

    /// An empty slot, else one whose wait has passed; its subject's tries
    /// then start again, still bounded by the durable count.
    fn spare(self: *Backoffs, at: i96) ?*?Entry {
        for (&self.entries) |*held| if (held.* == null) return held;
        for (&self.entries) |*held| if (held.*.?.until <= at) {
            held.* = null;
            return held;
        };
        return null;
    }

    fn now(io: std.Io) i96 {
        return std.Io.Clock.awake.now(io).nanoseconds;
    }
};

/// The executable (with the Kosmos it links), profile, controller runtime and
/// realization a refusal depends on; never a process's epoch, lease or session.
pub fn premises(value: state.Task) state.Digest {
    var digest: Sha256 = .init(.{});
    digest.update(&value.runtime_identity);
    digest.update(&value.profile.digest);
    if (value.controller_runtime) |runtime| digest.update(&runtime.digest) else digest.update("-");
    var revision: [8]u8 = undefined;
    std.mem.writeInt(u64, &revision, value.realization_revision, .little);
    digest.update(&revision);
    return digest.finalResult();
}

/// A reopen of a refused turn runs it again only while a retry can help.
pub fn gate(value: state.Task, row: anytype) !void {
    const held = row.refusal orelse return;
    if (!std.meta.eql(held.premises, premises(value))) return;
    if (held.class != .transient or held.count >= limit) return error.PublicationRefused;
}

/// Count a resume or cancel that reopens a turn in flight. Deaths no refusal
/// classified end here: after `limit` reopens without guest progress the
/// turn carries an unclassified refusal, and true says it blocks.
pub fn reopened(value: state.Task, row: anytype) bool {
    const pending = if (@hasField(@TypeOf(row.*), "pending")) row.pending else row.outer_operation;
    if (pending == null and row.refusal == null) return false;
    row.reopens +|= 1;
    if (row.reopens < limit) return false;
    row.refusal = .{
        .count = row.reopens,
        .@"error" = .{ .bytes = "ReopenLimit" },
        .reason = .{ .bytes = "" },
        .class = .unclassified,
        .premises = premises(value),
    };
    return true;
}

/// The turn ended (committed, rejected, restarted or abandoned).
pub fn settle(row: anytype) void {
    row.refusal = null;
    if (@hasField(@TypeOf(row.*), "reopens")) row.reopens = 0;
}

fn next(prior: ?state.CutRefusal, refused: Refused, premise: state.Digest) state.CutRefusal {
    const same = if (prior) |held| std.meta.eql(held.premises, premise) else false;
    return .{
        .count = if (same) prior.?.count +| 1 else 1,
        .@"error" = .{ .bytes = @errorName(kosmos.Scope.code(refused.err)) },
        .reason = .{ .bytes = refused.reason[0..@min(refused.reason.len, 128)] },
        .class = certification.cutClass(refused.err),
        .premises = premise,
    };
}

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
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
            /// The work as the command left it before its turn ran.
            work: ?workspace.Work = null,
        };
        pub const Outcome = struct { step: task_types.Step, admitted: ?task_types.Admission };

        /// The owner of every refused cut: keep the turn (a live root driver
        /// rewrites its pending turn, any other leaves it), count the refusal
        /// on the subject's turn row, then retry after a backoff or block.
        pub fn refuseCut(
            self: *Self,
            a: std.mem.Allocator,
            subject: workspace.Subject,
            refused: Refused,
            command: Command,
        ) !Outcome {
            try Lifecycle.release(self, a, .retire);
            var parent = try self.task(a, subject.task);
            defer parent.deinit();
            if (subject.work) |id| return refuseWork(self, a, parent.value, id, refused, command);
            if (subject.residual) |id| return refuseResidual(self, a, parent.value, id, refused);
            var saved = try Controller.rootOperation(self, a, parent.value);
            defer if (saved) |*held| held.deinit();
            // A turn never retained gets its row from its first refusal.
            var operation: state.RootOperation = if (saved) |held| held.value else .{
                .id = Controller.rootIdentity(parent.value.id),
                .task = parent.value.id,
                .execution_revision = parent.value.execution_revision,
                .pending = null,
            };
            const record = count(self, subject, &operation, refused, parent.value, true);
            try store(self).begin();
            defer store(self).rollback();
            try Controller.putRootOperation(self, a, operation);
            if (!record.block) return retried(self);
            var value = parent.value;
            value.revision = try std.math.add(u64, value.revision, 1);
            value.blocker = .publication_refused;
            value.schedule = .parked;
            try blockedEvent(self, a, &value, record.refusal);
            try Records.persist(self, a, value, parent.value.revision, "task.blocked", .preserve);
            Scheduling.runnableRemove(self, value.id);
            return .{ .step = .waiting, .admitted = null };
        }
        fn refuseResidual(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
            refused: Refused,
        ) !Outcome {
            const subject: workspace.Subject = .{ .task = parent.id, .residual = id };
            var saved = try Records.record(
                self,
                state.ControllerResidual,
                a,
                "controller_residual",
                id,
                parent.id,
            );
            defer saved.deinit();
            var residual = saved.value;
            const record = count(self, subject, &residual, refused, parent, true);
            if (record.block) {
                residual.blocker = .publication_refused;
                residual.schedule = .parked;
            }
            try store(self).begin();
            defer store(self).rollback();
            try store(self).putRecord(
                state.ControllerResidual,
                "controller_residual",
                id,
                parent.id,
                residual,
            );
            if (!record.block) return retried(self);
            var value = parent;
            value.revision = try std.math.add(u64, value.revision, 1);
            try blockedEvent(self, a, &value, record.refusal);
            try Residuals.residualProgressEvent(self, a, &value, residual);
            const transition = "controller.residual-held";
            try Records.persist(self, a, value, parent.revision, transition, .preserve);
            Scheduling.subjectRemove(self, subject);
            return .{ .step = .waiting, .admitted = null };
        }
        fn refuseWork(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
            refused: Refused,
            command: Command,
        ) !Outcome {
            const subject: workspace.Subject = .{ .task = parent.id, .work = id };
            var saved = try self.workspaceWork(a, parent.id, id);
            defer saved.deinit();
            var work = saved.value;
            // As at a certification hold, the command's own changes stand.
            if (command.work) |initial| {
                work.control_revision = initial.control_revision;
                work.cancellation = initial.cancellation;
                if (work.cancellation != null) work.guard = null;
            }
            // Every write of a work is a publication, so it is never retried
            // in process: its refusal blocks it at once with its turn kept.
            const record = count(self, subject, &work, refused, parent, false);
            work.blocker = .publication_refused;
            work.schedule = .parked;
            try store(self).begin();
            defer store(self).rollback();
            try Lifecycle.requireCustody(self, a, parent.id, id);
            var value = parent;
            try blockedEvent(self, a, &value, record.refusal);
            work.event_watermark = try std.math.add(u64, value.event_high, 1);
            try Publication.writeWorkspaceWork(self, &work, .replace);
            const snapshot =
                try Records.snapshotRecord(self, workspace.Work, a, "workspace_work", id, value.id);
            const admitted = try Publication.workspaceCommit(
                self,
                a,
                value,
                command.operation_id,
                command.request,
                id,
                .work,
                snapshot,
                command.command,
            );
            return .{ .step = .waiting, .admitted = admitted };
        }
        /// A cancel ends a refused root turn: its key is decided, and the
        /// cancel runs from the last committed checkpoint under a fresh key.
        /// It counts as a reopen of any other pending turn.
        pub fn cancelPending(self: *Self, a: std.mem.Allocator, value: *state.Task) !void {
            var saved = try Controller.rootOperation(self, a, value.*) orelse return;
            defer saved.deinit();
            const row = &saved.value;
            if (row.refusal == null and !reopened(value.*, row))
                return Controller.putRootOperation(self, a, row.*);
            if (row.pending) |turn| if (turn.attempt) |attempt| if (self.certifier) |owner|
                try owner.retireAttempt(.{ .task = value.id }, attempt);
            row.pending = null;
            settle(row);
            try Controller.putRootOperation(self, a, row.*);
            if (value.blocker == .publication_refused) value.blocker = null;
            self.scheduling.cut_backoffs.clear(.{ .task = value.id });
            const active = self.active orelse return;
            if (active.subject != .root or !std.meta.eql(active.task, value.id)) return;
            try active.driver.root.lose();
            try Lifecycle.destroyActive(self);
        }
        /// A resume of a root turn refused while a retry cannot help.
        pub fn gateResume(self: *Self, a: std.mem.Allocator, value: state.Task) !void {
            var saved = try Controller.rootOperation(self, a, value) orelse return;
            defer saved.deinit();
            try gate(value, saved.value);
        }
        /// Count a resume as a reopen of each turn in flight, dropping from
        /// `eligible` what the backstop blocks instead (all, for the root).
        pub fn reopenTurns(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            eligible: *std.ArrayList(workspace.Subject),
        ) !void {
            if (try Controller.rootOperation(self, a, value.*)) |held| {
                var saved = held;
                defer saved.deinit();
                const blocks = reopened(value.*, &saved.value);
                try Controller.putRootOperation(self, a, saved.value);
                if (blocks) {
                    value.schedule = .parked;
                    value.blocker = .publication_refused;
                    eligible.clearRetainingCapacity();
                    return blockedEvent(self, a, value, saved.value.refusal.?);
                }
            }
            var kept: usize = @min(eligible.items.len, 1);
            for (eligible.items[kept..]) |child| {
                if (!try reopenChild(self, a, value, child)) continue;
                eligible.items[kept] = child;
                kept += 1;
            }
            eligible.shrinkRetainingCapacity(kept);
        }
        /// A resume reopens a residual's turn in flight; false when the
        /// backstop keeps it blocked instead. A work's reopens are not counted:
        /// a work record changes only by a publication.
        fn reopenChild(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            subject: workspace.Subject,
        ) !bool {
            const id = subject.residual orelse return true;
            const Residual = state.ControllerResidual;
            var saved =
                try Records.record(self, Residual, a, "controller_residual", id, parent.id);
            defer saved.deinit();
            const row = &saved.value;
            const reopens = row.reopens;
            const blocks = reopened(parent.*, row);
            if (row.reopens == reopens) return true;
            if (blocks) {
                row.blocker = .publication_refused;
                row.schedule = .parked;
                try blockedEvent(self, a, parent, row.refusal.?);
            }
            try store(self).putRecord(Residual, "controller_residual", id, parent.id, row.*);
            if (blocks) try Residuals.residualProgressEvent(self, a, parent, row.*);
            return !blocks;
        }
        const Counted = struct { refusal: state.CutRefusal, block: bool };
        /// Count the refusal on the turn row; a count that starts again (the
        /// turn committed, or its premises changed) starts the tries again.
        fn count(
            self: *Self,
            subject: workspace.Subject,
            row: anytype,
            refused: Refused,
            parent: state.Task,
            retry: bool,
        ) Counted {
            const refusal = next(row.refusal, refused, premises(parent));
            row.refusal = refusal;
            if (refusal.count == 1) self.scheduling.cut_backoffs.clear(subject);
            const block = !retry or refusal.class != .transient or refusal.count >= limit or
                !self.scheduling.cut_backoffs.hold(subject, self.io);
            if (block) self.scheduling.cut_backoffs.clear(subject);
            return .{ .refusal = refusal, .block = block };
        }
        fn retried(self: *Self) !Outcome {
            try self.namespace.commit("controller.cut-refused");
            return .{ .step = .progressed, .admitted = null };
        }
        pub fn blockedEvent(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            refusal: state.CutRefusal,
        ) !void {
            try Records.event(self, value, .blocked, try std.fmt.allocPrint(
                a,
                "{{\"error\":\"{s}\",\"class\":\"{s}\",\"count\":\"{d}\"}}",
                .{ refusal.@"error".bytes, @tagName(refusal.class), refusal.count },
            ));
        }
    };
}
