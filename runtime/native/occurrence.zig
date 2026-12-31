//! Standalone adaptation of mobility/custody.mjs's environmental occurrence
//! contract. Canonical Kosmos state remains opaque; no application phase lives
//! here. The Store publishes these transitions atomically with their artifacts.
const std = @import("std");
pub const Digest = [32]u8;
pub const TaskId = [16]u8;
pub const Error = error{
    StaleOccurrence,
    UnsettledOccurrence,
    CancellationPending,
    ReplyConflict,
    QuestionMismatch,
    InvalidControl,
};

pub const Attempt = struct { id: Digest };
pub const Waiting = struct { attempt: Digest, question: Digest, pending_digest: Digest };
pub const Answer = struct { question: Digest, pending_digest: Digest, digest: Digest };
pub const Acquired = struct { attempt: Digest, reply: Digest, answer: ?Answer = null };
pub const UnknownCancellation = struct { id: Digest, publication: u64 };
pub const Admitted = union(enum) {
    reply: Acquired,
    cancelled: ?Waiting,
    disposed: Attempt,
    cancelled_unknown: UnknownCancellation,
};
pub const State = union(enum) {
    ready,
    dispatching: Attempt,
    awaiting: Waiting,
    unknown: Attempt,
    settled_reply: Acquired,
    admitted: Admitted,
    not_sent: Attempt,
    captured: Attempt,
    refused: Attempt,
};
pub const Occurrence = struct {
    id: Digest,
    task: TaskId,
    request: Digest,
    state: State = .ready,
    request_object: @import("state.zig").Reference,
    work: ?Digest = null,
    residual: ?Digest = null,
    workspace_cut: ?u64 = null,

    pub fn binding(self: Occurrence, task: TaskId) Binding {
        return .{
            .id = self.id,
            .task = task,
            .work = self.work,
            .residual = self.residual,
            .request = self.request,
        };
    }
};
pub const Binding = struct {
    id: Digest,
    task: TaskId,
    work: ?Digest = null,
    residual: ?Digest = null,
    request: Digest,
};

fn equal(a: Digest, b: Digest) bool {
    return std.mem.eql(u8, &a, &b);
}
pub fn current(value: Occurrence, binding: Binding) Error!void {
    if (!equal(value.id, binding.id) or
        !std.mem.eql(u8, &value.task, &binding.task) or
        !equal(value.request, binding.request) or
        !std.meta.eql(value.work, binding.work) or
        !std.meta.eql(
            value.residual,
            binding.residual,
        ) or (value.work != null and value.residual != null)) return error.StaleOccurrence;
}

pub const Cancellation = enum { none, preempt, preserve };

pub fn dispatch(
    value: Occurrence,
    binding: Binding,
    attempt: Digest,
    cancellation: Cancellation,
) Error!Occurrence {
    try current(value, binding);
    if (value.state != .ready) return error.UnsettledOccurrence;
    if (cancellation == .preempt) return error.CancellationPending;
    var next = value;
    next.state = .{ .dispatching = .{ .id = attempt } };
    return next;
}

/// Register known human waiting directly from READY. No network operation or
/// process-local promise sits between admission and the durable question.
pub fn awaiting(
    value: Occurrence,
    binding: Binding,
    pending: Waiting,
    cancellation: Cancellation,
) Error!Occurrence {
    var next = try dispatch(value, binding, pending.attempt, cancellation);
    next.state = .{ .awaiting = pending };
    return next;
}

pub fn unknown(value: Occurrence, binding: Binding, attempt: Digest) Error!Occurrence {
    try current(value, binding);
    const prior = switch (value.state) {
        .dispatching, .unknown => |item| item.id,
        else => return error.UnsettledOccurrence,
    };
    if (!equal(prior, attempt)) return error.StaleOccurrence;
    var next = value;
    next.state = .{ .unknown = .{ .id = attempt } };
    return next;
}

/// Only an I/O owner with positive evidence that invocation never began may
/// publish this state. A timeout after invocation is UNKNOWN instead.
pub fn notSent(value: Occurrence, binding: Binding, attempt: Digest) Error!Occurrence {
    try current(value, binding);
    if (value.state != .dispatching or !equal(
        value.state.dispatching.id,
        attempt,
    )) return error.UnsettledOccurrence;
    var next = value;
    next.state = .{ .not_sent = .{ .id = attempt } };
    return next;
}

pub fn rearm(value: Occurrence, binding: Binding) Error!Occurrence {
    try current(value, binding);
    if (value.state != .not_sent) return error.UnsettledOccurrence;
    var next = value;
    next.state = .ready;
    return next;
}

pub fn nonTransmissionConsistent(value: State, attempt: Digest) bool {
    return switch (value) {
        .ready, .not_sent => true,
        .dispatching, .unknown, .captured, .refused => |current_attempt| !equal(
            current_attempt.id,
            attempt,
        ),
        .awaiting => |waiting| !equal(waiting.attempt, attempt),
        .settled_reply => |reply| !equal(reply.attempt, attempt),
        .admitted => |admitted| switch (admitted) {
            .reply => |reply| !equal(reply.attempt, attempt),
            .cancelled => |waiting| if (waiting) |pending|
                !equal(pending.attempt, attempt)
            else
                true,
            .disposed => |disposed| !equal(disposed.id, attempt),
            .cancelled_unknown => |cancel| !equal(cancel.id, attempt),
        },
    };
}

test "non-transmission evidence survives a successor but cannot contradict the same attempt" {
    const earlier: Digest = @splat(1);
    const later: Digest = @splat(2);
    const waiting: Waiting = .{
        .attempt = later,
        .question = @splat(3),
        .pending_digest = @splat(4),
    };
    const reply: Acquired = .{ .attempt = later, .reply = @splat(5) };
    for ([_]State{
        .{ .dispatching = .{ .id = later } },
        .{ .unknown = .{ .id = later } },
        .{ .captured = .{ .id = later } },
        .{ .awaiting = waiting },
        .{ .settled_reply = reply },
        .{ .admitted = .{ .reply = reply } },
        .{ .admitted = .{ .cancelled = waiting } },
        .{ .admitted = .{ .disposed = .{ .id = later } } },
    }) |value| {
        try std.testing.expect(nonTransmissionConsistent(value, earlier));
        try std.testing.expect(!nonTransmissionConsistent(value, later));
    }
    for ([_]State{
        .ready,
        .{ .not_sent = .{ .id = later } },
        .{ .admitted = .{ .cancelled = null } },
    }) |value| {
        try std.testing.expect(nonTransmissionConsistent(value, earlier));
        try std.testing.expect(nonTransmissionConsistent(value, later));
    }
}

pub fn settled(value: State) ?Acquired {
    return switch (value) {
        .settled_reply => |reply| reply,
        .admitted => |admitted| if (admitted == .reply) admitted.reply else null,
        else => null,
    };
}

pub fn unknownAttempt(value: State) ?Digest {
    return switch (value) {
        .unknown => |attempt| attempt.id,
        .admitted => |admitted| if (admitted == .cancelled_unknown)
            admitted.cancelled_unknown.id
        else
            null,
        else => null,
    };
}

pub fn uninterpretedCapture(value: State) ?Digest {
    return switch (value) {
        .captured, .refused => |attempt| attempt.id,
        .admitted => |admitted| if (admitted == .disposed) admitted.disposed.id else null,
        else => null,
    };
}

pub fn refused(value: Occurrence, binding: Binding, attempt: Digest) Error!Occurrence {
    try current(value, binding);
    if (value.state != .captured) return error.UnsettledOccurrence;
    if (!equal(value.state.captured.id, attempt)) return error.StaleOccurrence;
    var next = value;
    next.state = .{ .refused = value.state.captured };
    return next;
}

pub fn acquired(
    value: Occurrence,
    binding: Binding,
    attempt: Digest,
    reply: Digest,
) Error!Occurrence {
    try current(value, binding);
    const prior = switch (value.state) {
        .dispatching, .unknown, .captured => |item| item.id,
        .settled_reply => |saved| {
            if (!equal(saved.attempt, attempt) or saved.answer != null or !equal(
                saved.reply,
                reply,
            )) return error.ReplyConflict;
            return value;
        },
        else => return error.UnsettledOccurrence,
    };
    if (!equal(prior, attempt)) return error.StaleOccurrence;
    var next = value;
    next.state = .{ .settled_reply = .{ .attempt = attempt, .reply = reply } };
    return next;
}

/// Exact external bytes are durable, but no interpretation is admitted yet.
pub fn captured(value: Occurrence, binding: Binding, attempt: Digest) Error!Occurrence {
    try current(value, binding);
    if (value.state != .dispatching or !equal(
        value.state.dispatching.id,
        attempt,
    )) return error.UnsettledOccurrence;
    var next = value;
    next.state = .{ .captured = .{ .id = attempt } };
    return next;
}

/// The Service calls this only after compiled recovery has supplied evidence.
/// Ordinary capture, dispatch, cancel, and rearm cannot use this transition.
pub fn recoveredCapture(value: Occurrence, binding: Binding, attempt: Digest) Error!Occurrence {
    try current(value, binding);
    if (value.state != .unknown) return error.UnsettledOccurrence;
    if (!equal(value.state.unknown.id, attempt)) return error.StaleOccurrence;
    var next = value;
    next.state = .{ .captured = .{ .id = attempt } };
    return next;
}

/// Only the recovery admission owner may publish authoritative non-invocation
/// proof. This preserves the attempt; explicit resume creates its successor.
pub fn recoveredNotSent(value: Occurrence, binding: Binding, attempt: Digest) Error!Occurrence {
    try current(value, binding);
    if (value.state != .unknown) return error.UnsettledOccurrence;
    if (!equal(value.state.unknown.id, attempt)) return error.StaleOccurrence;
    var next = value;
    next.state = .{ .not_sent = .{ .id = attempt } };
    return next;
}

pub fn answered(
    value: Occurrence,
    binding: Binding,
    question: Digest,
    pending_digest: Digest,
    answer: Digest,
    reply: Digest,
    cancellation: Cancellation,
) Error!Occurrence {
    try current(value, binding);
    if (cancellation == .preempt) return error.CancellationPending;
    const pending = switch (value.state) {
        .awaiting => |item| item,
        // Historical answer replay belongs to the Store's immutable operation
        // receipt. It never revives or advances a different current occurrence.
        else => return error.QuestionMismatch,
    };
    if (!equal(pending.question, question) or
        !equal(pending.pending_digest, pending_digest))
    {
        return error.QuestionMismatch;
    }
    var next = value;
    next.state = .{ .settled_reply = .{ .attempt = pending.attempt, .reply = reply, .answer = .{
        .question = pending.question,
        .pending_digest = pending.pending_digest,
        .digest = answer,
    } } };
    return next;
}

pub const Control = union(enum) { reply: Digest, cancel, cancel_unknown: UnknownCancellation };

pub fn controlOf(control: @import("horos_data").invocation.Control) ?Control {
    return switch (control) {
        .reply => |reply| .{ .reply = @import("protean_content").digest(reply) },
        .cancel => .cancel,
        else => null,
    };
}

/// A received client message is not a Control. Only a durably acquired bound
/// reply or an admitted cancellation can retire an external occurrence.
pub fn consumed(
    value: Occurrence,
    binding: Binding,
    control: Control,
    cancellation: Cancellation,
) Error!Occurrence {
    try current(value, binding);
    var next = value;
    if (control != .reply and cancellation == .preserve) return error.UnsettledOccurrence;
    switch (control) {
        .reply => |reply| {
            if (value.state != .settled_reply or !equal(
                value.state.settled_reply.reply,
                reply,
            )) return error.UnsettledOccurrence;
            next.state = .{ .admitted = .{ .reply = value.state.settled_reply } };
        },
        .cancel_unknown => |selected| {
            if (cancellation == .none or value.work == null) return error.InvalidControl;
            if (value.state != .unknown) return error.UnsettledOccurrence;
            if (selected.publication == 0 or !equal(value.state.unknown.id, selected.id))
                return error.StaleOccurrence;
            next.state = .{ .admitted = .{ .cancelled_unknown = selected } };
        },
        .cancel => {
            if (cancellation == .none) return error.InvalidControl;
            next.state = .{ .admitted = switch (value.state) {
                .ready, .not_sent => .{ .cancelled = null },
                .awaiting => |pending| .{ .cancelled = pending },
                .refused => |attempt| .{ .disposed = attempt },
                else => return error.UnsettledOccurrence,
            } };
        },
    }
    return next;
}

test "unknown delivery cannot become dispatchable or cancelled without an acquired reply" {
    const binding: Binding = .{ .id = @splat(1), .task = @splat(2), .request = @splat(3) };
    const initial: Occurrence = .{
        .id = binding.id,
        .task = binding.task,
        .request = binding.request,
        .request_object = .{
            .digest = @splat(0),
            .bytes = 0,
        },
    };
    const sent = try dispatch(initial, binding, @splat(4), .none);
    const lost = try unknown(sent, binding, @splat(4));
    try std.testing.expectError(
        error.UnsettledOccurrence,
        dispatch(lost, binding, @splat(5), .none),
    );
    try std.testing.expectError(
        error.UnsettledOccurrence,
        consumed(lost, binding, .cancel, .preempt),
    );
    const saved = try acquired(lost, binding, @splat(4), @splat(6));
    try std.testing.expectError(
        error.ReplyConflict,
        acquired(saved, binding, @splat(4), @splat(7)),
    );
    try std.testing.expectEqualDeep(saved, try acquired(saved, binding, @splat(4), @splat(6)));
    const done = try consumed(saved, binding, .{ .reply = @splat(6) }, .preempt);
    try std.testing.expect(done.state == .admitted);
}

test "question acquisition binds the pending occurrence and serializes against cancellation" {
    const binding: Binding = .{ .id = @splat(1), .task = @splat(2), .request = @splat(3) };
    const initial: Occurrence = .{
        .id = binding.id,
        .task = binding.task,
        .request = binding.request,
        .request_object = .{
            .digest = @splat(0),
            .bytes = 0,
        },
    };
    const waiting = try awaiting(
        initial,
        binding,
        .{ .attempt = @splat(4), .question = @splat(5), .pending_digest = @splat(6) },
        .none,
    );
    try std.testing.expectError(
        error.QuestionMismatch,
        answered(waiting, binding, @splat(7), @splat(6), @splat(8), @splat(9), .none),
    );
    try std.testing.expectError(
        error.CancellationPending,
        answered(waiting, binding, @splat(5), @splat(6), @splat(8), @splat(9), .preempt),
    );
    const result = try answered(
        waiting,
        binding,
        @splat(5),
        @splat(6),
        @splat(8),
        @splat(9),
        .none,
    );
    try std.testing.expect(result.state == .settled_reply);
    try std.testing.expectError(
        error.UnsettledOccurrence,
        consumed(result, binding, .cancel, .preempt),
    );
    try std.testing.expect((try consumed(waiting, binding, .cancel, .preempt)).state == .admitted);
}

test "positive no-invocation evidence permits cancellation or explicit rearm" {
    const binding: Binding = .{ .id = @splat(1), .task = @splat(2), .request = @splat(3) };
    const initial: Occurrence = .{
        .id = binding.id,
        .task = binding.task,
        .request = binding.request,
        .request_object = .{
            .digest = @splat(0),
            .bytes = 0,
        },
    };
    const sent = try dispatch(initial, binding, @splat(4), .none);
    const stopped = try notSent(sent, binding, @splat(4));
    try std.testing.expect((try consumed(stopped, binding, .cancel, .preempt)).state == .admitted);
    try std.testing.expect((try rearm(stopped, binding)).state == .ready);
    try std.testing.expectError(
        error.UnsettledOccurrence,
        rearm(try unknown(sent, binding, @splat(4)), binding),
    );
    try std.testing.expectError(
        error.UnsettledOccurrence,
        acquired(stopped, binding, @splat(4), @splat(5)),
    );
}

test "durable raw capture advances through interpretation or cancellation, never redispatch" {
    const binding: Binding = .{ .id = @splat(1), .task = @splat(2), .request = @splat(3) };
    const initial: Occurrence = .{
        .id = binding.id,
        .task = binding.task,
        .request = binding.request,
        .request_object = .{
            .digest = @splat(0),
            .bytes = 0,
        },
    };
    const sent = try dispatch(initial, binding, @splat(4), .none);
    try std.testing.expectError(error.UnsettledOccurrence, captured(sent, binding, @splat(5)));
    const raw = try captured(sent, binding, @splat(4));
    try std.testing.expectError(
        error.UnsettledOccurrence,
        dispatch(raw, binding, @splat(5), .none),
    );
    try std.testing.expectError(error.InvalidControl, consumed(raw, binding, .cancel, .none));
    try std.testing.expectError(
        error.UnsettledOccurrence,
        consumed(raw, binding, .cancel, .preempt),
    );
    const rejected = try refused(raw, binding, @splat(4));
    try std.testing.expectEqualDeep(
        Admitted{ .disposed = .{ .id = @splat(4) } },
        (try consumed(rejected, binding, .cancel, .preempt)).state.admitted,
    );
    try std.testing.expectError(error.UnsettledOccurrence, unknown(raw, binding, @splat(4)));
    try std.testing.expectError(error.UnsettledOccurrence, notSent(raw, binding, @splat(4)));
    try std.testing.expectError(
        error.StaleOccurrence,
        acquired(raw, binding, @splat(5), @splat(6)),
    );
    const reply = try acquired(raw, binding, @splat(4), @splat(6));
    try std.testing.expect(
        (try consumed(reply, binding, .{ .reply = @splat(6) }, .preempt)).state == .admitted,
    );
}

test "recovery capture admission binds the original unknown attempt" {
    const binding: Binding = .{ .id = @splat(1), .task = @splat(2), .request = @splat(3) };
    const initial: Occurrence = .{
        .id = binding.id,
        .task = binding.task,
        .request = binding.request,
        .request_object = .{
            .digest = @splat(0),
            .bytes = 0,
        },
    };
    const sent = try dispatch(initial, binding, @splat(4), .none);
    try std.testing.expectError(
        error.UnsettledOccurrence,
        recoveredCapture(sent, binding, @splat(4)),
    );
    const lost = try unknown(sent, binding, @splat(4));
    try std.testing.expectError(error.UnsettledOccurrence, captured(lost, binding, @splat(4)));
    try std.testing.expectError(error.StaleOccurrence, recoveredCapture(lost, binding, @splat(5)));
    const recovered = try recoveredCapture(lost, binding, @splat(4));
    try std.testing.expect(recovered.state == .captured);
    try std.testing.expectError(
        error.UnsettledOccurrence,
        recoveredCapture(recovered, binding, @splat(4)),
    );
    try std.testing.expectEqualDeep(
        Admitted{ .disposed = .{ .id = @splat(4) } },
        (try consumed(
            try refused(recovered, binding, @splat(4)),
            binding,
            .cancel,
            .preempt,
        )).state.admitted,
    );
    try std.testing.expectError(error.UnsettledOccurrence, rearm(recovered, binding));
    try std.testing.expect(
        (try acquired(recovered, binding, @splat(4), @splat(6))).state == .settled_reply,
    );
}

test "root and child occurrence bindings cannot consume each other" {
    const child: Occurrence = .{
        .id = @splat(1),
        .task = @splat(2),
        .work = @splat(3),
        .request = @splat(4),
        .request_object = .{ .digest = @splat(5), .bytes = 0 },
    };
    const root: Binding = .{ .id = child.id, .task = child.task, .request = child.request };
    try std.testing.expectError(
        error.StaleOccurrence,
        dispatch(child, root, @splat(6), .none),
    );
    const correct: Binding = .{
        .id = child.id,
        .task = child.task,
        .work = child.work,
        .request = child.request,
    };
    _ = try dispatch(child, correct, @splat(6), .none);

    var sibling = correct;
    sibling.work = @splat(7);
    try std.testing.expectError(error.StaleOccurrence, dispatch(child, sibling, @splat(6), .none));

    var retired = child;
    retired.work = null;
    retired.residual = child.work;
    var residual = root;
    residual.residual = correct.work;
    _ = try dispatch(retired, residual, @splat(6), .none);
    try std.testing.expectError(error.StaleOccurrence, dispatch(child, residual, @splat(6), .none));
    try std.testing.expectError(
        error.StaleOccurrence,
        dispatch(retired, correct, @splat(6), .none),
    );
    residual.residual = @splat(7);
    try std.testing.expectError(
        error.StaleOccurrence,
        dispatch(retired, residual, @splat(6), .none),
    );

    retired.work = child.work;
    var dual = correct;
    dual.residual = retired.residual;
    try std.testing.expectError(error.StaleOccurrence, dispatch(retired, dual, @splat(6), .none));
}
