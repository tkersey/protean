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
const json = @import("../json.zig");
const Refused = evaluator.Driver.Refused;

pub const retries = 3;
pub const limit = 8;
pub const succession_cut = "{\"subject\":\"succession\"}";

pub const Turn = union(enum) {
    root: *state.RootOperation,
    residual: *state.ControllerResidual,
    work: *workspace.Work,
    succession: *state.ControllerSuccession,

    pub fn stored(self: Turn) ?state.CutRecord {
        return switch (self) {
            inline else => |row| row.cut,
        };
    }
    pub fn pending(self: Turn) ?state.OuterOperation {
        return switch (self) {
            .root => |row| row.pending,
            .succession => null,
            inline else => |row| row.outer_operation,
        };
    }
    fn subject(self: Turn, task: state.TaskId) workspace.Subject {
        return switch (self) {
            .root, .succession => .{ .task = task },
            .residual => |row| .{ .task = task, .residual = row.id },
            .work => |row| .{ .task = task, .work = row.id },
        };
    }
    fn facts(self: Turn, task: state.Task, input: Input, record: state.CutRecord) Facts {
        return .{
            .cancelling = input.cancel_command or switch (self) {
                .root, .succession => cancels(task),
                .residual => |row| !row.cancellation_applied,
                .work => |row| cancels(row.*),
            },
            .cancel = input.turn_cancel orelse record.cancel,
            .in_flight = input.in_flight,
            .restarts = self == .succession,
        };
    }
};

pub const Input = struct {
    cancel_command: bool = false,
    in_flight: bool = false,
    turn_cancel: ?bool = null,
};

pub fn premises(task: state.Task, turn: Turn, executable: state.Digest) state.Digest {
    var digest: Sha256 = .init(.{});
    digest.update(@tagName(turn));
    digest.update(&executable);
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
        .succession => |row| {
            optional(&digest, row.successor);
            optional(&digest, row.converter);
            digest.update(&row.policy.digest);
        },
    }
    return digest.finalResult();
}

fn reference(digest: *Sha256, value: ?state.Reference) void {
    if (value) |held| digest.update(&held.digest) else digest.update("-");
}

fn optional(digest: *Sha256, value: ?state.Digest) void {
    if (value) |held| digest.update(&held) else digest.update("-");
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

pub fn refusalJson(a: std.mem.Allocator, record: state.CutRecord) !json.Value {
    var result = json.object();
    try json.put(a, &result, "error", json.string(try a.dupe(u8, record.@"error".text())));
    try json.put(a, &result, "class", json.string(@tagName(record.class orelse .unclassified)));
    const counted = try std.fmt.allocPrint(a, "{d}", .{count(record)});
    try json.put(a, &result, "count", json.string(counted));
    try json.put(a, &result, "reason", json.string(try a.dupe(u8, record.reason.text())));
    return result;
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

pub fn refusalOf(prior: ?state.CutRecord, after: state.CutRecord, recomputed: state.Digest) bool {
    if (after.class == null) return false;
    const base = prior orelse baseOf(after, recomputed);
    return contracts.eql(base.premises, after.premises) and
        contracts.eql(base.executable, after.executable) and
        after.refusals == base.refusals +| 1 and after.reopens == base.reopens;
}

pub fn baseOf(after: state.CutRecord, recomputed: state.Digest) state.CutRecord {
    return .{ .premises = recomputed, .executable = after.executable };
}

pub fn reopenOf(prior: ?state.CutRecord, after: state.CutRecord, recomputed: state.Digest) bool {
    const base = prior orelse baseOf(after, recomputed);
    return contracts.eql(base.premises, after.premises) and
        contracts.eql(base.executable, after.executable) and
        after.refusals == base.refusals and after.reopens == base.reopens +| 1;
}

pub fn progressed(stored: ?state.CutRecord) ?state.CutRecord {
    var record = stored orelse return null;
    if (record.class == null) return null;
    record.reopens = 0;
    return record;
}

pub fn progress(cut: *?state.CutRecord) void {
    cut.* = progressed(cut.*);
}

pub const Moment = enum { refusal, reopen };
pub const Blocked = struct { @"error": state.CutName, class: state.CutClass, count: u32 };

pub const Facts = struct {
    cancelling: bool,
    cancel: bool,
    in_flight: bool = false,
    restarts: bool = false,
};

pub const Scoped = struct {
    record: state.CutRecord,
    stored: ?state.CutRecord,
    facts: Facts,

    pub fn lift(self: Scoped) ?state.CutRecord {
        const held = self.stored orelse return null;
        return if (contracts.eql(held, self.record)) null else self.record;
    }
};

pub const Verdict = union(enum) {
    runs,
    retries,
    abandons,
    blocks: Blocked,

    pub fn plan(scoped: Scoped, moment: Moment) Verdict {
        return decide(scoped.record, scoped.facts, moment);
    }

    pub fn refusal(
        scoped: Scoped,
        value: Refused,
        cancel: bool,
    ) struct { Verdict, state.CutRecord } {
        const record = refused(scoped.record, value, cancel);
        var facts = scoped.facts;
        facts.cancel = cancel;
        return .{ decide(record, facts, .refusal), record };
    }

    pub fn reopening(scoped: Scoped, next: state.CutRecord) Verdict {
        var facts = scoped.facts;
        facts.cancel = next.cancel;
        return decide(next, facts, .reopen);
    }

    pub fn validate(before: ?state.CutRecord, facts: Facts, moment: Moment) Verdict {
        const record = before orelse return decide(null, facts, moment);
        var held = facts;
        held.cancel = record.cancel;
        return decide(record, held, moment);
    }

    pub fn blocked(self: Verdict) ?Blocked {
        return switch (self) {
            .blocks => |held| held,
            else => null,
        };
    }
};

fn decide(stored: ?state.CutRecord, facts: Facts, moment: Moment) Verdict {
    if (facts.cancelling and facts.restarts) return .runs;
    const held = if (stored) |record| record.class != null else false;
    if (facts.cancelling and !facts.cancel and (held or facts.in_flight)) return .abandons;
    const record = stored orelse return .runs;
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

fn retried(record: state.CutRecord) bool {
    return record.class == .transient and record.refusals < limit and
        record.refusals % retries != 0;
}

fn refuses(record: state.CutRecord) bool {
    const class = record.class orelse return false;
    return class != .transient or record.refusals >= limit;
}

fn cancels(row: anytype) bool {
    return row.cancellation != null and !row.cancellation_applied;
}

pub fn cleanupRecorded(
    event: state.Event,
    residual: state.ControllerResidual,
    record: state.CutRecord,
) !bool {
    var buffer: [256]u8 = undefined;
    const marker = std.fmt.bufPrint(
        &buffer,
        "\"residual\":\"{s}\",\"control\":\"{d}\",\"premises\":\"{s}\"",
        .{
            std.fmt.bytesToHex(residual.id, .lower),
            residual.control_revision,
            std.fmt.bytesToHex(record.premises, .lower),
        },
    ) catch return error.CorruptState;
    return std.mem.indexOf(u8, event.data.bytes, marker) != null;
}

pub fn settledTurn(record: state.CutRecord, turn: ?state.OuterOperation) ?state.OuterOperation {
    var kept = turn orelse return null;
    if (record.class == .transient) return kept;
    kept.attempt = null;
    kept.omission = null;
    return kept;
}

pub fn apply(
    task: *state.Task,
    turn: Turn,
    moment: Moment,
    v: Verdict,
    record: state.CutRecord,
) !void {
    if (v == .abandons) return abandon(task, turn);
    switch (turn) {
        inline else => |row| row.cut = record,
    }
    const blocks = v == .blocks;
    switch (turn) {
        .root, .succession => if (blocks) {
            task.blocker = .publication_refused;
            task.schedule = .parked;
        },
        .residual => |row| if (blocks) {
            row.blocker = .publication_refused;
            row.schedule = .parked;
        },
        .work => |row| if (blocks or moment == .refusal) {
            row.blocker = if (blocks) .publication_refused else null;
            row.schedule = if (blocks) .parked else .queued;
        },
    }
}

pub fn abandon(task: *state.Task, turn: Turn) !void {
    switch (turn) {
        .succession => return error.CorruptState,
        .root => |row| {
            task.execution_revision = try std.math.add(u64, task.execution_revision, 1);
            row.execution_revision = task.execution_revision;
            row.pending = null;
            if (task.blocker == .publication_refused) task.blocker = null;
        },
        .residual => |row| {
            row.execution_revision = try std.math.add(u64, row.execution_revision, 1);
            row.outer_operation = null;
            if (row.blocker == .publication_refused) row.blocker = null;
        },
        .work => |row| {
            row.execution_revision = try std.math.add(u64, row.execution_revision, 1);
            row.outer_operation = null;
            row.guard = null;
            row.blocker = null;
            row.schedule = .queued;
            row.runtime_capsule = null;
            row.runtime_dependencies = .{ .items = &.{} };
        },
    }
    switch (turn) {
        inline else => |row| row.cut = null,
    }
}

fn settle(turn: Turn, record: state.CutRecord, settlement: ?evaluator.Settlement) void {
    switch (turn) {
        .root => |row| row.pending = settledTurn(record, row.pending),
        .succession => {},
        .residual => |row| row.outer_operation = settledTurn(record, row.outer_operation),
        .work => |row| {
            row.outer_operation = settledTurn(record, row.outer_operation);
            clearSlots(record, settlement, row);
        },
    }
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

pub const Reopened = struct {
    root: ?contracts.Decoded(state.RootOperation),
    boot: ?contracts.Decoded(state.ControllerSuccession),

    pub fn deinit(self: *Reopened) void {
        if (self.root) |*held| held.deinit();
        if (self.boot) |*held| held.deinit();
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

        pub fn current(self: *Self, parent: state.Task, turn: Turn, input: Input) !Scoped {
            const stored = turn.stored();
            const voids = try voided(self, stored, turn.pending());
            var record = under(stored, premises(parent, turn, parent.runtime_identity), voids);
            record.executable = parent.runtime_identity;
            return .{
                .record = record,
                .stored = stored,
                .facts = turn.facts(parent, input, record),
            };
        }

        pub fn scope(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            turn: Turn,
            input: Input,
        ) !Scoped {
            const scoped = try current(self, parent.*, turn, input);
            const lifted = scoped.lift() orelse return scoped;
            try store(self).begin();
            defer store(self).rollback();
            switch (turn) {
                .root => |row| {
                    var next = row.*;
                    next.cut = lifted;
                    try Controller.putRootOperation(self, a, next);
                    try self.namespace.commit("controller.cut-lifted");
                },
                .succession => |row| {
                    var next = row.*;
                    next.cut = lifted;
                    var task = parent.*;
                    task.revision = try std.math.add(u64, parent.revision, 1);
                    try putSuccession(self, a, &task, &next, try successionLift(self, a));
                    const transition = "controller.cut-lifted";
                    try Records.persist(self, a, task, parent.revision, transition, .preserve);
                    var saved = try self.task(a, parent.id);
                    defer saved.deinit();
                    parent.revision = saved.value.revision;
                    parent.event_high = saved.value.event_high;
                    parent.schedule = saved.value.schedule;
                },
                .work => |row| {
                    var next = row.*;
                    next.cut = lifted;
                    try Lifecycle.requireCustody(self, a, parent.id, next.id);
                    next.event_watermark = try std.math.add(u64, parent.event_high, 1);
                    try Publication.writeWorkspaceWork(self, &next, .replace);
                    const snapshot = try Records.snapshotRecord(
                        self,
                        workspace.Work,
                        a,
                        "workspace_work",
                        next.id,
                        parent.id,
                    );
                    try liftCommit(self, a, parent, next.id, .work, snapshot, next);
                },
                .residual => |row| {
                    var next = row.*;
                    next.cut = lifted;
                    try Controller.putResidual(self, next);
                    const snapshot = try Records.snapshotRecord(
                        self,
                        state.ControllerResidual,
                        a,
                        "controller_residual",
                        next.id,
                        parent.id,
                    );
                    try liftCommit(self, a, parent, next.id, .residual, snapshot, next);
                },
            }
            switch (turn) {
                inline else => |row| row.cut = lifted,
            }
            var scoped_after = scoped;
            scoped_after.stored = lifted;
            return scoped_after;
        }

        fn liftCommit(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            id: state.Digest,
            kind: @FieldType(contracts.workspace.Ref, "kind"),
            snapshot: state.Reference,
            row: anytype,
        ) !void {
            const command: workspace.PublicationCommand = .{ .lift = .{
                .execution = row.execution_revision,
                .control = row.control_revision,
            } };
            _ = try Publication.workspaceCommit(
                self,
                a,
                parent.*,
                null,
                @splat(0),
                id,
                kind,
                snapshot,
                command,
            );
            var saved = try self.task(a, parent.id);
            defer saved.deinit();
            parent.revision = saved.value.revision;
            parent.event_high = saved.value.event_high;
            parent.schedule = saved.value.schedule;
        }

        fn successionLift(self: *Self, a: std.mem.Allocator) !state.Reference {
            const command: workspace.PublicationCommand = .{ .lift = .{
                .execution = 0,
                .control = 0,
            } };
            const bytes = try contracts.encodeOwned(workspace.PublicationCommand, a, command);
            defer a.free(bytes);
            return store(self).putObject(bytes);
        }

        fn putSuccession(
            self: *Self,
            a: std.mem.Allocator,
            task: *state.Task,
            row: *const state.ControllerSuccession,
            command: ?state.Reference,
        ) !void {
            const Succession = state.ControllerSuccession;
            const kind = "controller_succession";
            try store(self).putRecord(Succession, kind, row.id, task.id, row.*);
            const snapshot = try Records.snapshotRecord(self, Succession, a, kind, row.id, task.id);
            const cut: state.CutPublication = .{ .id = row.id, .observation = snapshot };
            try Records.subjectPublicationEvent(
                self,
                task,
                .cut,
                succession_cut,
                &.{},
                &.{.{ .succession = cut }},
                command,
                null,
                null,
            );
        }

        pub fn liftSubject(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            subject: workspace.Subject,
        ) !void {
            if (subject.work) |id| {
                var saved = try self.workspaceWork(a, parent.id, id);
                defer saved.deinit();
                _ = try scope(self, a, parent, .{ .work = &saved.value }, .{});
            } else if (subject.residual) |id| {
                const Residual = state.ControllerResidual;
                var saved =
                    try Records.record(self, Residual, a, "controller_residual", id, parent.id);
                defer saved.deinit();
                _ = try scope(self, a, parent, .{ .residual = &saved.value }, .{});
            } else {
                var saved = try Controller.rootOperation(self, a, parent.*) orelse return;
                defer saved.deinit();
                _ = try scope(self, a, parent, .{ .root = &saved.value }, .{});
            }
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

        pub fn cutPublished(
            self: *Self,
            parent: state.Task,
            turn: Turn,
            before: ?state.CutRecord,
            after: state.CutRecord,
            lift: bool,
        ) !void {
            if (lift) return liftAdmitted(self, parent, turn, before, after);
            const recomputed = premises(parent, turn, after.executable);
            if (refusalOf(before, after, recomputed) or reopenOf(before, after, recomputed)) return;
            return error.InvalidArchive;
        }

        pub fn liftAdmitted(
            self: *Self,
            parent: state.Task,
            turn: Turn,
            before: ?state.CutRecord,
            after: state.CutRecord,
        ) !void {
            const prior = before orelse return error.InvalidArchive;
            const executable = after.executable;
            const recomputed = premises(parent, turn, executable);
            const fresh: state.CutRecord = .{ .premises = recomputed, .executable = executable };
            if (!contracts.eql(after, fresh)) return error.InvalidArchive;
            if (contracts.eql(prior.premises, recomputed) and
                !try voided(self, prior, turn.pending()) and
                !carried(self, prior, turn.pending())) return error.InvalidArchive;
        }

        fn carried(self: *Self, stored: state.CutRecord, turn: ?state.OuterOperation) bool {
            for ([_]?state.CutPair{ stored.pair, pendingPair(turn) }) |candidate| {
                const pair = candidate orelse continue;
                for (self.carried_fences) |fence| {
                    const sent: state.CutPair = .{
                        .artifact = fence.pair.artifact,
                        .compiler = fence.pair.compiler,
                        .code = fence.pair.code,
                    };
                    if (contracts.eql(sent, pair)) return true;
                }
            }
            return false;
        }

        fn raise(self: *Self, scoped: Scoped, record: state.CutRecord) error{PublicationRefused} {
            var cancelled = scoped;
            cancelled.record = record;
            cancelled.facts.cancelling = true;
            cancelled.facts.cancel = record.cancel;
            self.scheduling.cut_refusal = record;
            self.scheduling.cut_cancel_refused = Verdict.plan(cancelled, .reopen) == .blocks;
            return error.PublicationRefused;
        }

        pub fn admit(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            turn: Turn,
            input: Input,
        ) !void {
            const scoped = try scope(self, a, parent, turn, input);
            if (Verdict.plan(scoped, .reopen) == .blocks) return raise(self, scoped, scoped.record);
        }

        pub fn fenceOf(self: *Self) void {
            if (!self.scheduling.fence_decided) self.namespace.fence();
        }

        const Staged = struct {
            settlement: ?evaluator.Settlement,
            settling: ?evaluator.Settling,

            const none: Staged = .{ .settlement = null, .settling = null };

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
            const staged: Staged = .{
                .settlement = value.settlement,
                .settling = driver.settling(),
            };
            defer if (staged.settlement) |held| if (staged.settling) |owner| owner.free(held);
            settleFirst(self, driver, staged) catch |err| {
                self.namespace.fence();
                return err;
            };
            return value.cause();
        }

        pub fn refuseRequest(self: *Self, value: Refused) anyerror {
            const failure = refuseFirst(self, value);
            if (store(self).fenced) return failure;
            self.scheduling.cut_refusal = refused(.{ .premises = @splat(0) }, value, false);
            self.scheduling.cut_cancel_refused = true;
            return error.PublicationRefused;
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
            const staged: Staged = .{
                .settlement = value.settlement,
                .settling = driver.settling(),
            };
            defer if (staged.settlement) |held| if (staged.settling) |owner| owner.free(held);
            {
                var lifted = try self.task(a, subject.task);
                defer lifted.deinit();
                liftSubject(self, a, &lifted.value, subject) catch |err| {
                    self.namespace.fence();
                    return err;
                };
            }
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
            const task = parent.value;
            if (subject.work) |id| {
                var saved = try self.workspaceWork(a, task.id, id);
                defer saved.deinit();
                const work = &saved.value;
                if (command.work) |initial| {
                    work.control_revision = initial.control_revision;
                    work.cancellation = initial.cancellation;
                    if (work.cancellation != null) work.guard = null;
                }
                return refuse(self, a, task, .{ .work = work }, value, cancel, staged, command);
            }
            if (subject.residual) |id| {
                const Residual = state.ControllerResidual;
                const kind = "controller_residual";
                var saved = try Records.record(self, Residual, a, kind, id, task.id);
                defer saved.deinit();
                const turn: Turn = .{ .residual = &saved.value };
                return refuse(self, a, task, turn, value, cancel, staged, command);
            }
            var saved = try Controller.rootOperation(self, a, task);
            defer if (saved) |*held| held.deinit();
            var operation: state.RootOperation = if (saved) |held| held.value else .{
                .id = Controller.rootIdentity(task.id),
                .task = task.id,
                .execution_revision = task.execution_revision,
                .pending = null,
            };
            return refuse(self, a, task, .{ .root = &operation }, value, cancel, staged, command);
        }

        pub fn refuseBoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            succession: state.ControllerSuccession,
            value: Refused,
        ) !task_types.Step {
            var task = parent;
            var row = succession;
            const turn: Turn = .{ .succession = &row };
            _ = scope(self, a, &task, turn, .{}) catch |err| {
                self.namespace.fence();
                return err;
            };
            Lifecycle.endActive(self, .discard) catch |err| {
                self.namespace.fence();
                return err;
            };
            return (try refuse(self, a, task, turn, value, false, .none, .{})).step;
        }

        fn refuse(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            value: Refused,
            cancel: bool,
            staged: Staged,
            command: Command,
        ) !Outcome {
            const prior = try current(self, parent, turn, .{});
            const v, const record = Verdict.refusal(prior, value, cancel);
            settle(turn, record, value.settlement);
            var task = parent;
            try apply(&task, turn, .refusal, v, record);
            const refusals = record.refusals;
            return commit(self, a, parent, &task, turn, .refusal, v, refusals, staged, command);
        }

        fn commit(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            task: *state.Task,
            turn: Turn,
            moment: Moment,
            v: Verdict,
            refusals: u32,
            staged: Staged,
            command: Command,
        ) !Outcome {
            const subject = turn.subject(parent.id);
            const ends = v == .blocks or v == .abandons;
            const persists = turn == .residual or turn == .succession or (turn != .work and ends);
            if (persists) task.revision = try std.math.add(u64, parent.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            if (v.blocked()) |held| try blockedEvent(self, a, task, held);
            const admitted = try put(self, a, task, turn, v, staged, command);
            if (persists) {
                const transition = switch (v) {
                    .blocks => if (moment == .reopen)
                        "controller.reopen-limit"
                    else if (turn == .residual)
                        "controller.residual-held"
                    else
                        "task.blocked",
                    .abandons => "controller.turn-abandoned",
                    .retries, .runs => "controller.cut-refused",
                };
                try Records.persist(self, a, task.*, parent.revision, transition, .preserve);
            } else if (turn != .work) try self.namespace.commit("controller.cut-refused");
            switch (v) {
                .blocks => switch (turn) {
                    .root, .succession => Scheduling.runnableRemove(self, parent.id),
                    .residual => Scheduling.subjectRemove(self, subject),
                    .work => {},
                },
                .abandons => Scheduling.unpace(self, subject),
                .retries, .runs => Scheduling.pace(self, subject, refusals),
            }
            return .{ .step = if (v == .blocks) .waiting else .progressed, .admitted = admitted };
        }

        fn put(
            self: *Self,
            a: std.mem.Allocator,
            task: *state.Task,
            turn: Turn,
            v: Verdict,
            staged: Staged,
            command: Command,
        ) !?task_types.Admission {
            try putRow(self, a, task, turn);
            try staged.stage(self.certifier);
            switch (turn) {
                .root => if (v == .abandons) try abandonedEvent(self, task),
                .succession => {},
                .residual => |row| try Residuals.residualProgressEvent(self, a, task, row.*),
                .work => |row| {
                    const kind = "workspace_work";
                    const snapshot =
                        try Records.snapshotRecord(self, workspace.Work, a, kind, row.id, task.id);
                    return try Publication.workspaceCommit(
                        self,
                        a,
                        task.*,
                        command.operation_id,
                        command.request,
                        row.id,
                        .work,
                        snapshot,
                        command.command,
                    );
                },
            }
            return null;
        }

        fn abandonedEvent(self: *Self, task: *state.Task) !void {
            const kept: state.RootCut = .from(task.*);
            try Records.subjectPublicationEvent(
                self,
                task,
                .execution,
                "{}",
                &.{},
                &.{},
                null,
                null,
                .{ .before = kept, .after = kept },
            );
        }

        fn putRow(self: *Self, a: std.mem.Allocator, task: *state.Task, turn: Turn) !void {
            switch (turn) {
                .root => |row| try Controller.putRootOperation(self, a, row.*),
                .succession => |row| try putSuccession(self, a, task, row, null),
                .residual => |row| try Controller.putResidual(self, row.*),
                .work => |row| {
                    try Lifecycle.requireCustody(self, a, task.id, row.id);
                    row.event_watermark = try std.math.add(u64, task.event_high, 1);
                    try Publication.writeWorkspaceWork(self, row, .replace);
                },
            }
        }

        pub fn reopenTask(self: *Self, a: std.mem.Allocator, value: state.Task) !Reopened {
            var root = try reopenRoot(self, a, value);
            errdefer if (root) |*held| held.deinit();
            return .{ .root = root, .boot = try reopenBoot(self, a, value) };
        }

        fn reopenBoot(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
        ) !?contracts.Decoded(state.ControllerSuccession) {
            const id = value.controller_succession orelse return null;
            const Succession = state.ControllerSuccession;
            var saved =
                try Records.record(self, Succession, a, "controller_succession", id, value.id);
            errdefer saved.deinit();
            if (try reopenTurn(self, a, value, .{ .succession = &saved.value })) return saved;
            saved.deinit();
            return null;
        }

        pub fn cancelAbandons(self: *Self, parent: state.Task, value: *workspace.Work) !bool {
            if (value.outer_operation == null) return false;
            const input: Input = .{ .cancel_command = true };
            const scoped = try current(self, parent, .{ .work = value }, input);
            return Verdict.plan(scoped, .reopen) == .abandons;
        }

        pub fn abandonWork(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            reason: state.Reason,
            issued: Command,
        ) !task_types.Admission {
            try task_types.validReason(reason);
            var work = initial;
            if (work.cancellation == null) work.cancellation = reason;
            work.control_revision = try std.math.add(u64, work.control_revision, 1);
            var task = parent;
            const turn: Turn = .{ .work = &work };
            try abandon(&task, turn);
            const v: Verdict = .abandons;
            const done = try commit(self, a, parent, &task, turn, .refusal, v, 0, .none, issued);
            Scheduling.claim(self, parent.id);
            return done.admitted.?;
        }

        pub fn abandonRoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation: state.RootOperation,
        ) !task_types.Step {
            if (self.active) |active| if (active.subject == .root and
                contracts.eql(active.task, parent.id)) try Lifecycle.endActive(self, .discard);
            var row = operation;
            var task = parent;
            const turn: Turn = .{ .root = &row };
            try abandon(&task, turn);
            const v: Verdict = .abandons;
            return (try commit(self, a, parent, &task, turn, .reopen, v, 0, .none, .{})).step;
        }

        pub fn cancelRoot(self: *Self, a: std.mem.Allocator, value: *state.Task) !void {
            var saved = try Controller.rootOperation(self, a, value.*) orelse return;
            defer saved.deinit();
            const row = &saved.value;
            const turn: Turn = .{ .root = row };
            const scoped = try current(self, value.*, turn, .{ .cancel_command = true });
            if (value.blocker == .publication_refused) value.blocker = null;
            const v = Verdict.plan(scoped, .reopen);
            if (row.pending != null and v == .abandons) {
                try abandon(value, turn);
                try Controller.putRootOperation(self, a, row.*);
                try abandonedEvent(self, value);
                Scheduling.unpace(self, .{ .task = value.id });
                const active = self.active orelse return;
                if (active.subject != .root or !contracts.eql(active.task, value.id)) return;
                return Lifecycle.endActive(self, .discard);
            }
            if (row.pending == null or scoped.record.class != null) return;
            const next = try reopenedTurn(self, a, scoped.record, row.pending);
            try apply(value, turn, .reopen, v, next);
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

        pub fn gateCancel(self: *Self, a: std.mem.Allocator, value: *state.Task) !void {
            var saved = try Controller.rootOperation(self, a, value.*) orelse return;
            defer saved.deinit();
            try admit(self, a, value, .{ .root = &saved.value }, .{ .cancel_command = true });
        }

        pub fn gateResume(self: *Self, a: std.mem.Allocator, value: *state.Task) !void {
            if (value.controller_succession) |id| {
                const Succession = state.ControllerSuccession;
                var boot =
                    try Records.record(self, Succession, a, "controller_succession", id, value.id);
                defer boot.deinit();
                try admit(self, a, value, .{ .succession = &boot.value }, .{});
            }
            var saved = try Controller.rootOperation(self, a, value.*) orelse return;
            defer saved.deinit();
            try admit(self, a, value, .{ .root = &saved.value }, .{});
        }

        fn reopenRoot(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
        ) !?contracts.Decoded(state.RootOperation) {
            var saved = try Controller.rootOperation(self, a, value) orelse return null;
            errdefer saved.deinit();
            if (try reopenTurn(self, a, value, .{ .root = &saved.value })) return saved;
            saved.deinit();
            return null;
        }

        fn reopenTurn(self: *Self, a: std.mem.Allocator, value: state.Task, turn: Turn) !bool {
            const scoped = try current(self, value, turn, .{});
            const pending = turn.pending();
            if (pending == null and scoped.record.class == null) return false;
            const next = try reopenedTurn(self, a, scoped.record, pending);
            const v = Verdict.reopening(scoped, next);
            var task = value;
            try apply(&task, turn, .reopen, v, next);
            if (v != .blocks) return true;
            _ = try commit(self, a, value, &task, turn, .reopen, v, 0, .none, .{});
            return raise(self, scoped, next);
        }

        pub fn reopenTurns(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            rows: *Reopened,
            eligible: *std.ArrayList(workspace.Subject),
        ) !void {
            if (rows.root) |*row| try putRow(self, a, value, .{ .root = &row.value });
            if (rows.boot) |*row| try putRow(self, a, value, .{ .succession = &row.value });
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
                if (try reopenedWork(self, value.*, &work.value)) |held|
                    try blockedEvent(self, a, value, held);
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
            const scoped = try current(self, parent, .{ .work = work }, .{});
            try Lifecycle.requireCustody(self, a, parent.id, id);
            const next = try reopenedTurn(self, a, scoped.record, turn);
            var task = parent;
            try apply(&task, .{ .work = work }, .reopen, Verdict.reopening(scoped, next), next);
            return saved;
        }

        fn reopenedWork(self: *Self, parent: state.Task, work: *workspace.Work) !?Blocked {
            const scoped = try current(self, parent, .{ .work = work }, .{});
            return Verdict.plan(scoped, .reopen).blocked();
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
                    if (contracts.eql(work.value.id, id)) {
                        var row = work.value;
                        return try reopenedWork(self, parent.*, &row) == null;
                    }
                }
                return true;
            }
            const id = subject.residual orelse return true;
            const Residual = state.ControllerResidual;
            var saved =
                try Records.record(self, Residual, a, "controller_residual", id, parent.id);
            defer saved.deinit();
            const row = &saved.value;
            const scoped = try current(self, parent.*, .{ .residual = row }, .{});
            if (row.outer_operation == null and scoped.record.class == null) return true;
            const next = try reopenedTurn(self, a, scoped.record, row.outer_operation);
            const v = Verdict.reopening(scoped, next);
            try apply(parent, .{ .residual = row }, .reopen, v, next);
            if (v.blocked()) |held| try blockedEvent(self, a, parent, held);
            try Controller.putResidual(self, row.*);
            try Residuals.residualProgressEvent(self, a, parent, row.*);
            return v != .blocks;
        }

        pub fn cleanup(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
            issued: anytype,
        ) !bool {
            _ = issued catch |err| {
                if (err != error.PublicationRefused) return err;
                try cleanupBlocked(self, a, parent, residual);
                return false;
            };
            return true;
        }

        fn cleanupBlocked(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
        ) !void {
            const record = self.scheduling.cut_refusal;
            var task = parent;
            task.revision = try std.math.add(u64, task.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            try Records.event(self, &task, .blocked, try std.fmt.allocPrint(
                a,
                "{{\"error\":\"{s}\",\"class\":\"{s}\",\"count\":\"{d}\"," ++
                    "\"residual\":\"{s}\",\"control\":\"{d}\",\"premises\":\"{s}\"}}",
                .{
                    record.@"error".text(),
                    if (record.class) |class| @tagName(class) else "deterministic",
                    count(record),
                    std.fmt.bytesToHex(residual.id, .lower),
                    residual.control_revision,
                    std.fmt.bytesToHex(record.premises, .lower),
                },
            ));
            const transition = "controller.cleanup-blocked";
            try Records.persist(self, a, task, parent.revision, transition, .preserve);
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
