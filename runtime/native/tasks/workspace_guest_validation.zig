const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const turn_verdict = @import("turn_verdict.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const evaluator = @import("protean_evaluator");
const kosmos = @import("kosmos");
const workspace = @import("../workspace_state.zig");
const task_types = @import("types.zig");
const CompilerFact = task_types.CompilerFact;
const Work = task_types.Work;
const same = task_types.same;
const Rechecks = @import("../guest_rechecks.zig");

var guest_segment_proofs: @import("../guest_segment_proofs.zig") = .{};

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        pub fn retainGuestSegmentProof(key: state.Digest) void {
            guest_segment_proofs.retain(key);
        }
        pub fn forgetGuestSegmentProofs() void {
            if (!@import("builtin").is_test) @compileError("test only");
            guest_segment_proofs = .{};
        }

        const executionRuntime = Inspection.executionRuntime;
        const workspaceRuntime = Programs.workspaceRuntime;
        const samePublication = Access.samePublication;
        const store = Lifecycle.store;
        const validateHistoricalOccurrence = Replay.validateHistoricalOccurrence;
        const workPublication = Access.workPublication;
        const workspaceProgram = Programs.workspaceProgram;
        const workspaceWork = Programs.workspaceWork;
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Execution = @import("workspace_execution.zig").Operations(Types, Self);
        const Inspection = @import("workspace_inspection.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Replay = @import("workspace_replay.zig").Operations(Types, Self);
        pub fn validateWorkspaceGuestWork(
            self: *Self,
            task_id: state.TaskId,
            item: state.WorkPublication,
            prior: ?state.WorkPublication,
            observed: *const workspace.WorkObservation,
            initial: ?*const workspace.WorkObservation,
            command: ?workspace.PublicationCommand,
            prefix: *const @import("../workspace_observers.zig").PublicationPrefix,
        ) !void {
            var validation = GuestWorkValidation{
                .self = self,
                .task_id = task_id,
                .item = item,
                .prior = prior,
                .observed = observed,
                .initial = initial,
                .command = command,
                .prefix = prefix,
                .a = undefined,
                .work = observed.work,
                .control = .none,
                .quantum = 256,
                .frozen_control = null,
                .initial_checkpoint = null,
            };
            return validation.run();
        }
        const GuestWorkValidation = guestWorkValidationType();
        fn guestWorkValidationType() type {
            return struct {
                self: *Self,
                task_id: state.TaskId,
                item: state.WorkPublication,
                prior: ?state.WorkPublication,
                observed: *const workspace.WorkObservation,
                initial: ?*const workspace.WorkObservation,
                command: ?workspace.PublicationCommand,
                prefix: *const @import("../workspace_observers.zig").PublicationPrefix,
                a: std.mem.Allocator,
                work: workspace.Work,
                control: data.invocation.Control,
                quantum: u64,
                frozen_control: ?contracts.Decoded(data.invocation.Control),
                initial_checkpoint: ?[]const u8,
                fn run(ctx: *@This()) !void {
                    const advanced =
                        if (ctx.prior) |before|
                            ctx.item.execution_revision !=
                                before.execution_revision
                        else
                            true;
                    const pending = ctx.item.outer_operation != null or
                        if (ctx.item.guard) |guard| guard.pending_control != null else false;
                    if (!advanced and !pending) return;
                    var arena = std.heap.ArenaAllocator.init(ctx.self.allocator);
                    defer arena.deinit();
                    ctx.a = arena.allocator();
                    if (!std.meta.eql(ctx.work.task, ctx.task_id) or
                        !try samePublication(
                            ctx.a,
                            ctx.item,
                            try workPublication(ctx.a, ctx.observed.*),
                        ))
                        return error.InvalidArchive;
                    try ctx.identity();
                    defer if (ctx.frozen_control) |*decoded| decoded.deinit();

                    if (ctx.prior) |before| {
                        try ctx.initialControl(before, advanced or
                            !contracts.eql(ctx.item.outer_operation, before.outer_operation));
                    } else if (state.Blocker.certification(ctx.item.control.blocker) or
                        try slicedWork(ctx.self, ctx.a, ctx.task_id, ctx.item.runtime))
                    {
                        ctx.quantum = 0;
                    }
                    if (ctx.quantum > 256) return error.InvalidArchive;
                    const encoded_control =
                        try contracts.encodeOwned(data.invocation.Control, ctx.a, ctx.control);
                    if (ctx.work.outer_operation) |operation_value| {
                        const retained =
                            try store(ctx.self).object(ctx.a, operation_value.control, null);
                        if (operation_value.guest_quantum != ctx.quantum or
                            !same(retained, encoded_control))
                            return error.InvalidArchive;
                    }
                    if (ctx.work.guard) |guard| if (guard.pending_control) |ref| {
                        const retained = try store(ctx.self).object(ctx.a, ref, null);
                        if (guard.guest_quantum != ctx.quantum or !same(retained, encoded_control))
                            return error.InvalidArchive;
                    };
                    if (!advanced) return;
                    if (ctx.initial) |before| if (before.occurrence) |request|
                        try ctx.validateConsumption(before.work, request);
                    try ctx.validateExecution(encoded_control);
                }

                fn validateConsumption(
                    ctx: *@This(),
                    prior: workspace.Work,
                    request: occurrence.Occurrence,
                ) !void {
                    const control = occurrence.controlOf(ctx.control) orelse
                        return error.InvalidArchive;
                    const cancelling = ctx.item.control.cancellation != null;
                    if (control == .cancel and cancelling and
                        (request.state == .ready or request.state == .not_sent) and
                        try storage.Cleanup.protectedAt(store(ctx.self), prior, request))
                        return ctx.historicalCancellation(prior, request);
                    try storage.Cleanup.replayAdvance(
                        store(ctx.self),
                        prior,
                        request,
                        control,
                        cancelling,
                    );
                }

                fn historicalCancellation(
                    ctx: *@This(),
                    prior: workspace.Work,
                    request: occurrence.Occurrence,
                ) !void {
                    const selected = if (ctx.command) |cmd|
                        cmd == .control and cmd.control.command == .cancel
                    else
                        false;
                    if (!selected and (prior.cancellation == null or prior.cancellation_applied))
                        return error.InvalidArchive;
                    if (!ctx.work.cancellation_applied or
                        !contracts.eql(request.work, prior.id) or
                        !contracts.eql(ctx.work.id, prior.id) or
                        contracts.eql(ctx.work.current_occurrence, request.id))
                        return error.InvalidArchive;
                    if (!contracts.eql(request.task, ctx.task_id)) return error.InvalidArchive;
                    try storage.Cleanup.replayCancellation(store(ctx.self), request);
                }

                fn identity(ctx: *@This()) !void {
                    var current =
                        try workspaceWork(ctx.self, ctx.a, ctx.task_id, ctx.item.work);
                    defer current.deinit();
                    inline for (.{
                        "program",
                        "input",
                        "input_value",
                        "origin_work",
                        "delegation",
                        "trial",
                    }) |field|
                        if (!std.meta.eql(@field(ctx.work, field), @field(current.value, field)))
                            return error.InvalidArchive;
                }

                fn initialControl(ctx: *@This(), before: state.WorkPublication, slice: bool) !void {
                    ctx.initial_checkpoint = try store(ctx.self).object(
                        ctx.a,
                        before.checkpoint orelse return error.InvalidArchive,
                        null,
                    );
                    ctx.quantum = try ctx.guestQuantum(before);
                    const initial = ctx.initial orelse return error.InvalidArchive;
                    if (!try samePublication(
                        ctx.a,
                        before,
                        try workPublication(ctx.a, initial.*),
                    ))
                        return error.InvalidArchive;
                    const pending = initial.work.outer_operation;
                    const unknown = before.control.delivery == .unknown and pending == null;
                    if (unknown and !try Execution.authorizesUnknown(
                        ctx.self,
                        ctx.a,
                        initial.*,
                        ctx.command,
                        ctx.work.event_watermark,
                    )) return error.InvalidArchive;
                    const cancellation = ctx.item.control.cancellation;
                    const cancel_requested = if (ctx.command) |selected|
                        selected == .control and selected.control.command.isCancellation()
                    else
                        false;
                    if (before.control.delivery == .settled_reply) {
                        try validateHistoricalOccurrence(ctx.self, ctx.a, initial.*);
                        const acquired = initial.occurrence orelse
                            return error.InvalidArchive;
                        const reply = switch (acquired.state) {
                            .settled_reply => |value| value.reply,
                            .admitted => |value| if (value ==
                                .reply) value.reply.reply else return error.InvalidArchive,
                            else => return error.InvalidArchive,
                        };
                        ctx.control = .{
                            .reply = try store(ctx.self).acquiredObject(ctx.a, reply, null),
                        };
                        if (cancellation != null and !before.control.cancellation_applied) {
                            ctx.quantum = 0;
                        }
                    } else if (cancellation != null and
                        (!before.control.cancellation_applied or cancel_requested or unknown))
                    {
                        ctx.control = .{ .cancel = .{ .text = cancellation.?.bytes } };
                    } else if (before.control.outcome == .yielded) ctx.control = .resume_yield;
                    if (pending) |operation_value| {
                        ctx.frozen_control = try contracts.decodeOwned(
                            data.invocation.Control,
                            ctx.a,
                            try store(ctx.self).object(ctx.a, operation_value.control, null),
                        );
                        const quantum = operation_value.guest_quantum;
                        try ctx.continuePending(before, quantum, slice);
                    } else if (cancellation == null)
                        if (before.guard) |guard|
                            if (guard.pending_control) |ref| {
                                ctx.frozen_control = try contracts.decodeOwned(
                                    data.invocation.Control,
                                    ctx.a,
                                    try store(ctx.self).object(ctx.a, ref, null),
                                );
                                ctx.control = ctx.frozen_control.?.value;
                                ctx.quantum = guard.guest_quantum;
                            };
                }

                fn guestQuantum(ctx: *@This(), before: state.WorkPublication) !u64 {
                    const current = ctx.prefix.guestQuantum(ctx.item.work);
                    const used = ctx.recordedQuantum() orelse return current;
                    if (used == current or before.outer_operation != null or
                        !ctx.prefix.offered(ctx.item.work, used)) return current;
                    if (ctx.self.carried_fences) |view| if (view.hold) |held|
                        return if (held) used else current;
                    const kind = @backingInt(@import("../certification.zig").Kind.policy);
                    const saved = try store(ctx.self).certification(ctx.a, kind, &ctx.task_id);
                    return if (saved != null) used else current;
                }

                fn recordedQuantum(ctx: *@This()) ?u64 {
                    if (ctx.work.outer_operation) |pending| return pending.guest_quantum;
                    if (ctx.work.guard) |guard| if (guard.pending_control != null)
                        return guard.guest_quantum;
                    const spans = ctx.work.outcome_kind == .requested and ctx.item.guest_work > 1;
                    return if (spans) 256 else null;
                }

                fn continuePending(
                    ctx: *@This(),
                    before: state.WorkPublication,
                    quantum: u64,
                    slice: bool,
                ) !void {
                    const frozen = ctx.frozen_control.?.value;
                    if (slice and try abandons(
                        ctx.self,
                        ctx.a,
                        ctx.task_id,
                        ctx.item,
                        before,
                        frozen,
                        quantum,
                    )) return;
                    ctx.quantum = quantum;
                    ctx.control = frozen;
                }

                fn validateExecution(ctx: *@This(), encoded_control: []const u8) !void {
                    var program =
                        try workspaceProgram(ctx.self, ctx.a, ctx.task_id, ctx.work.program);
                    defer program.deinit();
                    const input_reference = if (ctx.prior) |before|
                        before.checkpoint.?
                    else
                        ctx.work.input;
                    const host = ctx.self.recordingHost();
                    const executable =
                        try executionRuntime(ctx.self, ctx.self.allocator, ctx.work);
                    var owned: ?kosmos.Prepared = executable.prepared;
                    defer if (owned) |prepared| task_types.releasePrepared(host, prepared);
                    const segment_fact = guestSegmentFact(.{
                        .input = .{
                            .digest = input_reference.digest,
                            .bytes = input_reference.bytes,
                        },
                        .image = .{
                            .digest = program.value.description.image.digest,
                            .bytes = program.value.description.image.bytes,
                        },
                        .runtime = try task_types.preparedIdentity(host, executable.prepared),
                        .initial = ctx.prior == null,
                        .control = storage.digest(encoded_control),
                        .quantum = ctx.quantum,
                    }, ctx.work);
                    const validation: SegmentValidation = .{
                        .self = ctx.self,
                        .a = ctx.a,
                        .initial = if (ctx.initial_checkpoint) |bytes|
                            .{ .checkpoint = bytes }
                        else
                            .stored,
                        .control = ctx.control,
                        .quantum = ctx.quantum,
                        .fact = segment_fact,
                        .guest_work = ctx.item.guest_work,
                        .outcome = ctx.work.outcome,
                    };
                    return validation.run(executable, encoded_control, &owned);
                }
            };
        }
        pub fn validateResidualAdvance(
            self: *Self,
            a: std.mem.Allocator,
            executable: task_types.Executable,
            owned: *?kosmos.Prepared,
            image: state.Reference,
            input: state.Reference,
            control: data.invocation.Control,
            residual: state.ControllerResidual,
        ) !void {
            const encoded = try contracts.encodeOwned(data.invocation.Control, a, control);
            defer a.free(encoded);
            const quantum = storage.Cleanup.residual_quantum;
            const validation: SegmentValidation = .{
                .self = self,
                .a = a,
                .initial = .{ .checkpoint = try store(self).object(a, input, null) },
                .control = control,
                .quantum = quantum,
                .guest_work = null,
                .outcome = residual.outcome,
                .fact = .{
                    .kind = .guest_segment,
                    .input = input,
                    .output = residual.checkpoint,
                    .context = evaluator.recordDigest(struct {
                        domain: []const u8,
                        image: state.Reference,
                        runtime: kosmos.Digest,
                        producer: kosmos.ProducingRoot,
                        control: state.Digest,
                        quantum: u64,
                        outcome: state.Reference,
                    }, .{
                        .domain = "controller-residual-advance",
                        .image = image,
                        .runtime = try task_types.preparedIdentity(
                            self.recordingHost(),
                            executable.prepared,
                        ),
                        .producer = executable.producer,
                        .control = storage.digest(encoded),
                        .quantum = quantum,
                        .outcome = residual.outcome,
                    }),
                },
            };
            return validation.run(executable, encoded, owned);
        }
        pub fn validateBoot(
            self: *Self,
            a: std.mem.Allocator,
            executable: task_types.Executable,
            image: state.Reference,
            initial: []const u8,
            operation: state.ControllerSuccession,
        ) !void {
            var owned: ?kosmos.Prepared = executable.prepared;
            const host = self.recordingHost();
            defer if (owned) |prepared| task_types.releasePrepared(host, prepared);
            const boot = operation.boot orelse return error.InvalidArchive;
            const encoded = try contracts.encodeOwned(data.invocation.Control, a, .none);
            defer a.free(encoded);
            const context = .{
                .domain = @as([]const u8, "controller-boot"),
                .image = image,
                .runtime = try task_types.preparedIdentity(host, executable.prepared),
                .producer = executable.producer,
                .initial = storage.digest(initial),
                .quantum = @as(u64, 256),
                .outcome = boot.outcome,
            };
            const validation: SegmentValidation = .{
                .self = self,
                .a = a,
                .initial = .{ .arguments = initial },
                .control = .none,
                .quantum = context.quantum,
                .guest_work = null,
                .outcome = boot.outcome,
                .fact = .{
                    .kind = .guest_segment,
                    .input = operation.converted orelse return error.InvalidArchive,
                    .output = boot.checkpoint,
                    .context = evaluator.recordDigest(@TypeOf(context), context),
                },
            };
            return validation.run(executable, encoded, &owned);
        }
        const SegmentValidation = struct {
            self: *Self,
            a: std.mem.Allocator,
            initial: union(enum) { stored, arguments: []const u8, checkpoint: []const u8 },
            control: data.invocation.Control,
            quantum: u64,
            fact: CompilerFact,
            guest_work: ?u64,
            outcome: state.Reference,

            fn bytes(ctx: *const @This()) ![]const u8 {
                return switch (ctx.initial) {
                    .stored => try store(ctx.self).object(ctx.a, ctx.fact.input, null),
                    .arguments, .checkpoint => |value| value,
                };
            }

            fn run(
                ctx: *const @This(),
                executable: task_types.Executable,
                encoded_control: []const u8,
                owned: *?kosmos.Prepared,
            ) !void {
                const key = guestSegmentKey(ctx.fact);
                if (try validatedGuestSegment(ctx.self, key, ctx.fact, ctx.outcome)) return;
                if (executable.sliced() and ctx.quantum != 0 and
                    ctx.self.rechecks.collection.transfer != null)
                    return ctx.recheck(executable, key, encoded_control, owned);
                return ctx.replay(executable, key);
            }

            fn replay(
                ctx: *const @This(),
                executable: task_types.Executable,
                fact_key: state.Digest,
            ) !void {
                if (comptime @import("builtin").is_test) ctx.self.guest_segment_replays += 1;
                const host = ctx.self.recordingHost();
                const execution = if (ctx.initial == .checkpoint)
                    try host.restore(
                        executable.prepared,
                        ctx.self.allocator,
                        ctx.initial.checkpoint,
                        executable.producer,
                    )
                else
                    try host.start(
                        executable.prepared,
                        ctx.self.allocator,
                        try ctx.bytes(),
                    );
                defer host.discardResident(execution) catch
                    @panic("invalid validation candidate");
                const finished = if (executable.sliced() and ctx.quantum != 0) sliced: {
                    try host.beginAdvance(execution, ctx.control, ctx.quantum);
                    while (true) { // tiger: event-loop -- pump to the next execution cut
                        if (try sliceTurn(host, execution, ctx.a)) |done| break :sliced done;
                    }
                } else try host.publish(
                    execution,
                    .{ .encoded = ctx.a },
                    ctx.control,
                    .{ .quantum = ctx.quantum, .checkpoint = .receipt },
                );
                defer ctx.self.allocator.free(finished.checkpoint.?.state);
                defer ctx.a.free(finished.outcome.encoded);
                if (!sameSegment(
                    finished,
                    ctx.guest_work,
                    ctx.fact.output,
                    ctx.outcome,
                )) return error.InvalidArchive;
                retainGuestSegmentProof(fact_key);
            }

            fn recheck(
                ctx: *const @This(),
                executable: task_types.Executable,
                key: state.Digest,
                encoded_control: []const u8,
                owned: *?kosmos.Prepared,
            ) !void {
                const rechecks = &ctx.self.rechecks;
                if (rechecks.refusal(key)) |err| return err;
                const a = ctx.self.allocator;
                if (!try rechecks.reserve(a, key)) return;
                const initial = try a.dupe(u8, try ctx.bytes());
                errdefer a.free(initial);
                rechecks.jobs.appendAssumeCapacity(.{
                    .key = key,
                    .prepared = executable.prepared,
                    .producer = executable.producer,
                    .restore = ctx.initial == .checkpoint,
                    .initial = initial,
                    .control = try a.dupe(u8, encoded_control),
                    .quantum = ctx.quantum,
                    .guest_work = ctx.guest_work,
                    .checkpoint = ctx.fact.output,
                    .outcome = ctx.outcome,
                });
                owned.* = null;
            }
        };
        pub fn slicedWork(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            runtime: ?state.Reference,
        ) !bool {
            const ref = runtime orelse return false;
            var selected = try workspaceRuntime(self, a, task_id, ref.digest, null);
            defer selected.deinit();
            const approval = try selected.host.approval(selected.admitted, a);
            return evaluator.slicedRoot(approval.producer);
        }
        pub fn abandonedTurn(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            item: state.WorkPublication,
            before: state.WorkPublication,
            pending: state.OuterOperation,
        ) !bool {
            if (before.outer_operation == null or item.control.cancellation == null or
                before.control.cancellation_applied) return false;
            var frozen = try contracts.decodeOwned(
                data.invocation.Control,
                a,
                try store(self).object(a, pending.control, null),
            );
            defer frozen.deinit();
            const quantum = pending.guest_quantum;
            return abandons(self, a, task_id, item, before, frozen.value, quantum);
        }
        pub fn refusedUnderCancel(
            self: *Self,
            a: std.mem.Allocator,
            item: state.WorkPublication,
            observed: *const workspace.WorkObservation,
            prefix: *@import("../workspace_observers.zig").PublicationPrefix,
        ) !void {
            if (item.outer_operation == null or item.control.cancellation == null or
                item.control.cancellation_applied) return;
            const record = observed.work.cut orelse return;
            if (record.class == null) return;
            const Observers = @import("workspace_observers.zig").Operations(Types, Self);
            if (item.control.blocker == .observation_blocked and
                try Observers.observationBlockedAt(item, prefix)) return;
            const pending = observed.work.outer_operation orelse return error.InvalidArchive;
            var frozen = try contracts.decodeOwned(
                data.invocation.Control,
                a,
                try store(self).object(a, pending.control, null),
            );
            defer frozen.deinit();
            if (item.control.delivery == .settled_reply) {
                const saved = observed.occurrence orelse return error.InvalidArchive;
                if (saved.state != .settled_reply or frozen.value != .reply or
                    pending.guest_quantum != 0)
                    return error.InvalidArchive;
                const supplied = storage.digest(frozen.value.reply);
                if (!contracts.eql(supplied, saved.state.settled_reply.reply))
                    return error.InvalidArchive;
            } else if (frozen.value != .cancel) return error.InvalidArchive;
        }
        fn abandons(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            item: state.WorkPublication,
            before: state.WorkPublication,
            frozen: data.invocation.Control,
            guest_quantum: u64,
        ) !bool {
            var facts: turn_verdict.Facts = .{
                .cancelling = item.control.cancellation != null and
                    !before.control.cancellation_applied and
                    turn_verdict.deliveryCanCancel(before.control.delivery),
                .cancel = frozen == .cancel,
                .in_flight = guest_quantum != 0,
            };
            if (turn_verdict.Verdict.validate(null, facts, .reopen) != .abandons) return false;
            facts.in_flight = facts.in_flight and try slicedWork(self, a, task_id, item.runtime);
            return turn_verdict.Verdict.validate(null, facts, .reopen) == .abandons;
        }
        fn sameSegment(
            finished: kosmos.Publication,
            guest_work: ?u64,
            checkpoint: state.Reference,
            outcome: state.Reference,
        ) bool {
            const receipt = finished.checkpoint.?.state;
            const encoded = finished.outcome.encoded;
            return (guest_work == null or finished.guest_work == guest_work.?) and
                contracts.eql(storage.digest(receipt), checkpoint.digest) and
                receipt.len == checkpoint.bytes and
                contracts.eql(storage.digest(encoded), outcome.digest) and
                encoded.len == outcome.bytes;
        }
        pub fn pumpRecheck(self: *Self, a: std.mem.Allocator) !bool {
            const rechecks = &self.rechecks;
            const job = rechecks.next() orelse return false;
            const host = self.recordingHost();
            const matched = recheckSlice(self, host, a, job) catch |err| {
                if (err == error.OutOfMemory) return err;
                rechecks.finish(self.allocator, host, err);
                return true;
            } orelse {
                rechecks.pass();
                return true;
            };
            if (matched) retainGuestSegmentProof(job.key);
            rechecks.finish(self.allocator, host, if (matched) null else error.InvalidArchive);
            return true;
        }
        fn recheckSlice(
            self: *Self,
            host: *kosmos.Host,
            a: std.mem.Allocator,
            job: *Rechecks.Recheck,
        ) !?bool {
            const resident = job.resident orelse {
                var control = try contracts.decodeOwned(data.invocation.Control, a, job.control);
                defer control.deinit();
                const pending = if (job.restore)
                    try host.restore(job.prepared, self.allocator, job.initial, job.producer)
                else
                    try host.start(job.prepared, self.allocator, job.initial);
                errdefer host.discardResident(pending) catch
                    @panic("invalid re-check resident");
                try host.beginAdvance(pending, control.value, job.quantum);
                job.resident = pending;
                return null;
            };
            errdefer job.reset(host);
            const finished = try sliceTurn(host, resident, a) orelse return null;
            defer self.allocator.free(finished.checkpoint.?.state);
            defer a.free(finished.outcome.encoded);
            return sameSegment(finished, job.guest_work, job.checkpoint, job.outcome);
        }
        pub fn sliceTurn(
            host: *kosmos.Host,
            resident: kosmos.Resident,
            a: std.mem.Allocator,
        ) !?kosmos.Publication {
            const progress = try host.pump(resident, evaluator.turn_slice);
            const cut = switch (progress) {
                .suspended => return null,
                .cut => |value| value,
                .observation, .projection, .closed => return error.InvalidRuntimeProgress,
            };
            var published = try host.publish(
                resident,
                .{ .encoded = a },
                .none,
                .{ .quantum = 0, .checkpoint = .receipt },
            );
            published.guest_work = cut.guest_work;
            return published;
        }
        pub fn guestSegmentFact(
            segment: evaluator.Driver.Segment,
            work: workspace.Work,
        ) CompilerFact {
            return .{
                .kind = .guest_segment,
                .input = .{ .digest = segment.input.digest, .bytes = segment.input.bytes },
                .output = work.checkpoint,
                .context = evaluator.recordDigest(struct {
                    execution: evaluator.Driver.Segment,
                    guest_work: u64,
                    outcome: state.Reference,
                }, .{
                    .execution = segment,
                    .guest_work = work.guest_work,
                    .outcome = work.outcome,
                }),
            };
        }
        pub fn guestSegmentKey(fact: CompilerFact) state.Digest {
            return evaluator.recordDigest(CompilerFact, fact);
        }
        fn validatedGuestSegment(
            self: *Self,
            key: state.Digest,
            fact: CompilerFact,
            outcome: state.Reference,
        ) !bool {
            const cached = guest_segment_proofs.contains(key);
            if (!try self.rechecks.proven(self.allocator, key, cached)) return false;
            try store(self).objectRange(fact.input, 0, &.{});
            try store(self).objectRange(fact.output, 0, &.{});
            try store(self).objectRange(outcome, 0, &.{});
            return true;
        }
    };
}
