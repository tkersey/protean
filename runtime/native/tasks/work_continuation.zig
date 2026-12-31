const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("../state.zig");
const storage = @import("../store.zig");
const occurrence = @import("../occurrence.zig");
const workspace = @import("../workspace_state.zig");

const Prior = workspace.WorkObservation;
const Pending = occurrence.Occurrence;

// A control can retain the request or renew the same unsent delivery. The
// publication and its replay both take their schedule from that successor.
pub const Next = struct {
    policy: workspace.RunPolicy,
    schedule: state.Schedule,
    blocker: ?state.Blocker,
    request: union(enum) { keep, renew: Pending } = .keep,

    pub fn park(work: workspace.Work) Next {
        return .{ .policy = work.policy, .schedule = .parked, .blocker = work.blocker };
    }

    pub fn observing(work: workspace.Work) Next {
        return .{ .policy = work.policy, .schedule = .queued, .blocker = .observation_blocked };
    }

    pub fn delegated(prior: Prior, control: workspace.ControlObservation) Next {
        var next = park(prior.work);
        next.schedule = control.schedule;
        next.policy = control.policy;
        if (prior.occurrence) |pending| {
            if (control.delivery == .ready) next.ready(pending);
        }
        return next;
    }

    fn ready(self: *Next, pending: Pending) void {
        if (pending.state == .not_sent) self.request = .{ .renew = pending };
    }

    pub fn install(self: Next, db: *storage.Store, work: *workspace.Work) !void {
        if (self.request == .renew) {
            const prior = self.request.renew;
            if (!contracts.eql(work.current_occurrence, prior.id) or
                !contracts.eql(prior.work, work.id)) return error.StaleOccurrence;
            _ = try db.change(prior.binding(work.task), .rearm);
        }
        work.policy = self.policy;
        work.schedule = self.schedule;
        work.blocker = self.blocker;
    }

    pub fn expect(
        self: Next,
        before: *const Prior,
        observed: *const Prior,
        expected: *workspace.ControlObservation,
    ) !void {
        const pending: ?Pending = switch (self.request) {
            .keep => before.occurrence,
            .renew => |prior| occurrence.rearm(prior, prior.binding(observed.work.task)) catch
                return error.InvalidArchive,
        };
        if (!contracts.eql(before.work.current_occurrence, observed.work.current_occurrence) or
            !contracts.eql(before.work.current_port, observed.work.current_port) or
            !contracts.eql(pending, observed.occurrence)) return error.InvalidArchive;
        expected.policy = self.policy;
        expected.schedule = self.schedule;
        expected.blocker = self.blocker;
        expected.delivery = if (pending) |item| std.meta.activeTag(item.state) else null;
    }
};

pub fn trial(db: *storage.Store, prior: Prior) !?Next {
    const work = prior.work;
    const pending = prior.occurrence orelse return null;
    if (work.trial == null or work.outer_operation != null or work.current_port != null or
        (pending.state != .ready and pending.state != .not_sent) or
        try storage.Cleanup.preempts(db, work)) return null;
    var next = Next.park(work);
    next.ready(pending);
    next.schedule = .queued;
    next.blocker = null;
    return next;
}

fn cleanup(db: *storage.Store, prior: Prior, next: *Next) !bool {
    const pending = prior.occurrence orelse return false;
    if (!try storage.Cleanup.protectedAt(db, prior.work, pending)) return false;
    if (prior.work.cancellation != null) next.ready(pending);
    return true;
}

pub fn cancel(db: *storage.Store, prior: Prior, authorized_unknown: bool) !?Next {
    const pending = prior.occurrence orelse return null;
    var next = Next.park(prior.work);
    switch (pending.state) {
        .dispatching => next.schedule = .active,
        .captured => {
            next.schedule = .queued;
            if (next.blocker == .publication_refused) next.blocker = null;
        },
        .unknown => if (authorized_unknown) {
            next.schedule = .queued;
            next.blocker = null;
        },
        .ready, .not_sent, .awaiting, .refused => {
            if (!try cleanup(db, prior, &next)) return null;
            if ((pending.state == .ready or next.request == .renew) and
                prior.work.current_port == null)
            {
                next.schedule = .queued;
                next.blocker = null;
            }
        },
        .admitted, .settled_reply => return null,
    }
    return next;
}

pub fn retire(row: anytype) void {
    row.schedule = .queued;
    row.blocker = null;
}

// Retirement progresses the refused turn. Only a fresh cancellation can
// also renew delivery. Advance, pump, resume and automatic retirement cannot.
pub fn retired(db: *storage.Store, prior: Prior, command: ?workspace.PublicationCommand) !Next {
    var next = Next.park(prior.work);
    retire(&next);
    if (command) |issued| {
        const pending = prior.occurrence orelse return next;
        if (issued == .control and issued.control.command == .cancel and
            prior.work.cancellation != null and pending.state == .not_sent)
            _ = try cleanup(db, prior, &next);
    }
    return next;
}
