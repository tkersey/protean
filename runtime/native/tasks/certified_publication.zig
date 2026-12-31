const std = @import("std");
const data = @import("horos_data");
const evaluator = @import("protean_evaluator");
const certification = @import("../certification.zig");
const state = @import("../state.zig");

const stage = @import("request_stage.zig");
const contracts = @import("protean_contracts");

const Driver = evaluator.Driver;
const Outcome = data.invocation.Outcome;
const Request = data.invocation.Request;

pub fn cancellationAfter(value: anytype, control: data.invocation.Control) ?state.Reason {
    if (!value.cancellation_applied and control != .cancel) return null;
    if (@TypeOf(value) == state.ControllerResidual)
        return .{ .bytes = @import("../store.zig").Cleanup.superseded.cancel.text };
    return value.cancellation.?;
}

pub const Decided = struct {
    cancellation_applied: bool = false,
    outcome: ?data.invocation.Owned(Outcome) = null,
    request: ?data.invocation.Owned(Request) = null,
    cause: ?evaluator.Cut = null,
    name: []const u8 = "",

    pub fn deinit(self: *Decided) void {
        if (self.outcome) |*held| held.deinit();
        if (self.request) |*held| held.deinit();
        self.* = .{};
    }

    pub fn refuse(self: *Decided, cause: evaluator.Cut, err: anyerror) void {
        self.cause = cause;
        self.name = @errorName(err);
    }
};

pub fn decide(
    comptime Types: type,
    service: anytype,
    a: std.mem.Allocator,
    publication: Driver.Publication,
    reason: ?state.Reason,
    authored: bool,
) !Decided {
    var decided: Decided = .{};
    errdefer decided.deinit();
    if (Driver.cutOf(publication.owned)) |cause| {
        decided.refuse(cause, Driver.failure(cause));
        return decided;
    }
    decided.outcome = data.invocation.decode(Outcome, a, publication.outcome) catch |err| {
        if (err == error.OutOfMemory) return err;
        decided.refuse(.undecodable, err);
        return decided;
    };
    switch (decided.outcome.?.value) {
        .needs_capacity => decided.refuse(.capacity, error.Capacity),
        .requested => |pending| decided.request =
            data.invocation.decode(Request, a, pending.request) catch |err| {
                if (err == error.OutOfMemory) return err;
                decided.refuse(.undecodable, err);
                return decided;
            },
        else => {},
    }
    if (decided.cause != null) return decided;
    const largest = @max(publication.outcome.len, publication.checkpoint.len);
    if (!try service.namespace.store.objectFits(largest))
        decided.refuse(.oversize, error.Capacity);
    if (decided.cause != null) return decided;
    const outcome = decided.outcome.?.value;
    if (!authored and reason == null and outcome != .cancelled and outcome != .failed)
        return decided;
    const Checkpoint = @import("checkpoint.zig").Operations(Types, @TypeOf(service.*));
    Checkpoint.validateCancellation(a, .{
        .cancellation_applied = reason != null,
        .cancellation = reason,
    }, outcome, publication.checkpoint) catch |err| {
        if (err == error.OutOfMemory) return err;
        decided.refuse(.undecodable, err);
        return decided;
    };
    decided.cancellation_applied = reason != null;
    return decided;
}

pub fn refusal(
    decided: *Decided,
    publication: Driver.Publication,
    staging: Staging,
) ?Driver.Refused {
    if (staging == .oversize) decided.refuse(.oversize, error.Capacity);
    const cause = decided.cause orelse return null;
    return .{
        .origin = .{ .cut = .{
            .cause = cause,
            .name = decided.name,
            .settles = Driver.rejectionSettles(publication.certified),
        } },
        .pair = if (publication.certified) |certified| certified.pair else null,
    };
}

pub fn Result(comptime Types: type) type {
    return struct {
        output: ?contracts.Decoded(Types.Output) = null,
        failure: ?contracts.Decoded(Types.Failure) = null,

        pub fn deinit(self: *@This()) void {
            if (self.output) |*held| held.deinit();
            if (self.failure) |*held| held.deinit();
        }
    };
}

pub fn decideRoot(
    comptime Types: type,
    service: anytype,
    a: std.mem.Allocator,
    publication: Driver.Publication,
    result: *Result(Types),
    initial: state.Task,
    control: data.invocation.Control,
) !Decided {
    const selected = initial.controller_runtime != null or service.roots.producer() == .authored;
    const reason = cancellationAfter(initial, control);
    var decided = try decide(Types, service, a, publication, reason, selected);
    errdefer decided.deinit();
    if (decided.cause != null) return decided;
    const length = switch (decided.outcome.?.value) {
        .completed => |bytes| try measured(Types.Output, a, bytes, &result.output, &decided),
        .failed => |failed| try measured(Types.Failure, a, failed.value, &result.failure, &decided),
        else => return decided,
    };
    if (length) |held| if (!try service.namespace.store.objectFits(held))
        decided.refuse(.oversize, error.Capacity);
    return decided;
}

fn measured(
    comptime T: type,
    a: std.mem.Allocator,
    bytes: []const u8,
    decoded: *?contracts.Decoded(T),
    decided: *Decided,
) !?usize {
    decoded.* = contracts.decodeOwned(T, a, bytes) catch |err| {
        if (err == error.OutOfMemory) return err;
        decided.refuse(.undecodable, err);
        return null;
    };
    return @import("../values.zig").jsonLength(T, decoded.*.?.value) catch |err| {
        if (err == error.OutOfMemory) return err;
        decided.refuse(.undecodable, err);
        return null;
    };
}

pub const Released = struct {
    publisher: stage.Publisher,
    source: evaluator.Source,
    recovered: ?contracts.Decoded(stage.Stage) = null,
    outer: ?stage.Outer = null,
    publication: Driver.Publication,
    live: ?certification.Certified,
    comparison: ?certification.Held = null,
    decided: Decided = .{},
    fresh_stage: bool = false,

    // Settlement uses the released evidence, which may have been recovered.
    // Rejection below must still return the driver's own live capture.
    pub fn settle(self: *const Released, certifier: ?*certification.Owner, row: anytype) !void {
        const owner = certifier orelse return;
        const task = @TypeOf(row.*) == state.Task;
        const boot = self.publisher.roleOf() == .boot;
        const publisher: stage.Publisher = if (task)
            if (boot) .of(.{
                .task = row.id,
                .work = row.controller_succession orelse return error.CorruptState,
            }, .boot) else .{ .task = row.id }
        else
            .of(.{ .task = row.task, .work = row.id }, switch (@TypeOf(row.*)) {
                state.ControllerResidual => .residual,
                @import("../workspace_state.zig").Work => .work,
                else => @compileError("unknown publication owner"),
            });
        if (!contracts.eql(self.publisher, publisher)) return error.CorruptState;
        try owner.settlePublication(
            self.publisher,
            if (task and boot) row.revision else row.execution_revision,
            self.publication.certified,
            self.source,
            self.comparison,
        );
    }

    pub fn reject(self: Released, driver: *Driver, why: Driver.Refused) Driver.Refused {
        var refused = why;
        if (refused.settles()) refused.settlement = driver.rejected(self.live);
        return refused;
    }

    fn deinit(self: *Released) void {
        if (self.recovered) |*saved| saved.deinit();
        if (self.outer) |outer| outer.deinit();
    }

    pub fn outcome(self: Released) Outcome {
        return self.decided.outcome.?.value;
    }

    fn take(self: *Released, comparison: ?certification.Held, decided: *Decided) Decision {
        self.comparison = comparison;
        self.decided = decided.*;
        decided.* = .{};
        const result = self.*;
        self.recovered = null;
        self.outer = null;
        return .{ .release = result };
    }
};

pub const Decision = union(enum) {
    release: Released,
    hold: state.Blocker,
    restart,
    retry,
    refused: Driver.Refused,

    pub fn deinit(self: *Decision) void {
        if (self.* == .release) {
            self.release.deinit();
            self.release.decided.deinit();
        }
    }
};

pub fn begin(
    comptime Types: type,
    service: anytype,
    a: std.mem.Allocator,
    publisher: stage.Publisher,
    custody: ?state.Digest,
    publication: evaluator.Driver.Publication,
    guarded: bool,
    basis: stage.Basis,
    reason: ?state.Reason,
) !Decision {
    const driver = service.residents.active.?.driver.work;
    var decided = try decide(Types, service, a, publication, reason, driver.sliced());
    defer decided.deinit();
    return beginCut(
        Types,
        service,
        a,
        publisher,
        custody,
        publication,
        guarded,
        basis,
        try driver.source(),
        &decided,
    );
}

fn stagedMismatch(
    owner: *certification.Owner,
    publisher: stage.Publisher,
    saved: stage.Stage,
) !?state.Blocker {
    if (try owner.suspected(publisher.subject())) return .certification_suspect;
    if (try owner.fenced(saved.pair.toPair()) or
        owner.settledHoldMismatch(publisher, saved)) return .certification_mismatch;
    return null;
}

fn unavailableHold(
    a: std.mem.Allocator,
    store: *@import("../store.zig").Store,
    publisher: stage.Publisher,
    basis: stage.Basis,
) !state.Blocker {
    if (try stage.markerBlocker(a, store, publisher)) |held| return held;
    if (state.Blocker.certificationDecided(basis.blocker)) return basis.blocker.?;
    return .certification_incomplete;
}

pub fn stagedHold(
    service: anytype,
    a: std.mem.Allocator,
    publisher: stage.Publisher,
    basis: stage.Basis,
    cut: union(enum) { refusal: bool, disagreement: state.Blocker },
) !?state.Blocker {
    if (basis.foundation) return null;
    if (cut == .refusal and (service.certifier == null or (basis.cancel and !cut.refusal)))
        return null;
    const store = &service.namespace.store;
    var saved = (stage.loadFor(a, store, publisher) catch |err| {
        if (err != error.PrivateStageUnavailable) return err;
        if (cut == .refusal) return null;
        return try unavailableHold(a, store, publisher, basis);
    }) orelse return null;
    defer saved.deinit();
    if (saved.value.superseded(publisher, basis)) return null;
    if (service.certifier) |owner|
        if (try stagedMismatch(owner, publisher, saved.value)) |blocker| return blocker;
    return if (cut == .disagreement) cut.disagreement else null;
}

pub fn beginCut(
    comptime Types: type,
    service: anytype,
    a: std.mem.Allocator,
    publisher: stage.Publisher,
    custody: ?state.Digest,
    publication: evaluator.Driver.Publication,
    guarded: bool,
    basis: ?stage.Basis,
    source: evaluator.Source,
    decided: *Decided,
) !Decision {
    const store = &service.namespace.store;
    const requested = if (decided.outcome) |held| held.value == .requested else false;
    var cut: Released = .{
        .publisher = publisher,
        .source = source,
        .publication = publication,
        .live = publication.certified,
    };
    defer cut.deinit();
    const prepared = if (decided.cause != null) blk: {
        if (basis) |b| {
            const hold = stagedHold(service, a, publisher, b, .{
                .refusal = requested,
            }) catch |err| {
                if (certification.deferrable(err)) return .retry;
                return err;
            };
            if (hold) |blocker| return .{ .hold = blocker };
        }
        break :blk Staging.absent;
    } else if (basis) |b|
        prepare(service, a, publisher, &cut, b, source, requested) catch |err| {
            if (certification.deferrable(err)) return .retry;
            return err;
        }
    else
        Staging.absent;
    if (prepared == .hold) return .{ .hold = prepared.hold };
    if (prepared == .refused) return .{ .refused = prepared.refused };
    const rejected = refusal(decided, publication, prepared);
    const storable = rejected == null;
    const staged = prepared == .staged;
    const gate = try beginGate(
        Types,
        service,
        a,
        publisher,
        custody,
        cut.publication.certified,
        source,
        requested,
        guarded,
        if (basis) |b| .{
            .revision = b.revision,
            .control = b.control,
            .control_revision = b.control_revision,
        } else null,
        storable,
    );
    if (gate != .release) {
        if (staged and gate == .fenced) return .{ .hold = .certification_mismatch };
        return denied(gate);
    }
    if (rejected) |refused| return .{ .refused = refused };
    errdefer store.rollback();
    if (staged) try stage.consumeFor(store, publisher);
    return cut.take(gate.release, decided);
}

const Staging = union(enum) {
    absent,
    staged,
    oversize,
    hold: state.Blocker,
    refused: evaluator.Driver.Refused,
};

fn captureOuter(
    service: anytype,
    a: std.mem.Allocator,
    subject: certification.Subject,
    cut: *Released,
) !?evaluator.Driver.Refused {
    if (cut.publication.trace == null) return null;
    const driver = service.residents.active.?.driver.work;
    switch (try stage.Outer.capture(a, driver, subject, cut.publication)) {
        .ok => |outer| {
            cut.outer = outer;
            return null;
        },
        .refused => |why| return why,
    }
}

fn recoverPrepared(
    service: anytype,
    a: std.mem.Allocator,
    owner: *certification.Owner,
    publisher: stage.Publisher,
    cut: *Released,
    basis: stage.Basis,
    source: evaluator.Source,
    requested: bool,
) !?Staging {
    const saved = cut.recovered.?;
    const subject = publisher.subject();
    const store = &service.namespace.store;
    if (try stagedMismatch(owner, publisher, saved.value)) |blocker|
        return .{ .hold = blocker };
    if (store.batch != null) try owner.namespace.barrier();
    if (requested) if (try captureOuter(service, a, subject, cut)) |why|
        return .{ .refused = why };
    if (!requested or !try saved.value.recover(
        store,
        publisher,
        basis,
        source.image.digest,
        &cut.publication,
        &cut.outer,
    )) return .{ .hold = .certification_incomplete };
    cut.publication.certified = saved.value.certified(cut.publication.certified);
    return null;
}

fn prepare(
    service: anytype,
    a: std.mem.Allocator,
    publisher: stage.Publisher,
    cut: *Released,
    basis: stage.Basis,
    source: evaluator.Source,
    requested: bool,
) !Staging {
    const subject = publisher.subject();
    const store = &service.namespace.store;
    var missing = false;
    if (!basis.foundation) cut.recovered = stage.loadFor(a, store, publisher) catch |err| blk: {
        if (err != error.PrivateStageUnavailable) return err;
        missing = true;
        break :blk null;
    };
    const stale = if (cut.recovered) |saved| saved.value.superseded(publisher, basis) else false;
    if (stale) {
        cut.recovered.?.deinit();
        cut.recovered = null;
    }
    if (basis.cancel and !requested) {
        const existing = cut.recovered != null or missing or stale;
        if (cut.recovered) |*saved| saved.deinit();
        cut.recovered = null;
        if (existing) try stage.discardFor(service.namespace, service.certifier, publisher);
        return .absent;
    }
    const decided = state.Blocker.certificationDecided(basis.blocker);
    const work = publisher.child != null and publisher.roleOf() == .work;
    if (missing) return .{ .hold = try unavailableHold(a, store, publisher, basis) };
    var staged = cut.recovered != null or stale;
    if (service.certifier) |owner| if (!basis.foundation) {
        if (cut.recovered != null) {
            if (try recoverPrepared(
                service,
                a,
                owner,
                publisher,
                cut,
                basis,
                source,
                requested,
            )) |res| return res;
        } else if (!stale and decided and !work) {
            return .{ .hold = basis.blocker.? };
        } else if (requested and cut.publication.certified != null and
            try owner.currentHold(subject.task))
        {
            if (try captureOuter(service, a, subject, cut)) |why| return .{ .refused = why };
            stage.saveFor(owner, publisher, basis, source, cut.publication, cut.outer) catch |err| {
                if (err == error.RowTooLarge) return .oversize;
                return err;
            };
            if (@import("builtin").is_test) if (owner.probe.staged) |interrupt| try interrupt();
            cut.fresh_stage = true;
            staged = true;
        } else if (stale) {
            try stage.discardFor(owner.namespace, owner, publisher);
            staged = false;
        }
    };
    return if (staged) .staged else .absent;
}

pub fn beginGate(
    comptime Types: type,
    service: anytype,
    a: std.mem.Allocator,
    publisher: stage.Publisher,
    custody: ?state.Digest,
    certified: ?evaluator.Certified,
    source: evaluator.Source,
    requested: bool,
    guarded: bool,
    head: ?stage.Head,
    open: bool,
) !certification.Gate {
    const owner = service.certifier;
    const gate: certification.Gate = if (owner) |o| try o.gateFor(
        publisher,
        certified,
        source,
        requested and open,
        head,
    ) else .{ .release = null };
    const checked = if (gate == .fenced and guarded and !requested and open)
        certification.Gate{ .release = null }
    else
        gate;
    switch (checked) {
        .release => |comparison| {
            if (!open) return checked;
            if (@import("builtin").is_test) if (comparison) |agreement| {
                if (owner.?.probe.agreed) |interleave| try interleave(owner.?, agreement);
            };
            const store = &service.namespace.store;
            try store.begin();
            errdefer store.rollback();
            const Lifecycle = @import("lifecycle.zig").Operations(Types, @TypeOf(service.*));
            try Lifecycle.requireCustody(service, a, publisher.task, custody);
            if (owner) |o| {
                const rechecked = o.checkReleaseFor(
                    publisher,
                    certified,
                    requested,
                    comparison,
                    source.image.digest,
                    head,
                );
                const fresh = rechecked catch |err| {
                    if (!certification.deferrable(err)) return err;
                    store.rollback();
                    return .deferred;
                };
                if (fresh != .release and !(guarded and !requested and fresh == .fenced)) {
                    store.rollback();
                    return fresh;
                }
            }
            return .{ .release = comparison };
        },
        else => return checked,
    }
}

fn denied(gate: certification.Gate) Decision {
    return switch (gate) {
        .mismatch => .{ .hold = .certification_mismatch },
        .suspect => .{ .hold = .certification_suspect },
        .incomplete => .{ .hold = .certification_incomplete },
        .fenced => .restart,
        .deferred => .retry,
        .release => unreachable,
    };
}
