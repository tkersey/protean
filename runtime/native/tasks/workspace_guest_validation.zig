const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const evaluator = @import("protean_evaluator");
const kosmos = @import("kosmos");
const workspace = @import("../workspace_state.zig");
const task_types = @import("types.zig");
const CompilerFact = task_types.CompilerFact;
const Work = task_types.Work;
const same = task_types.same;

var guest_segment_proofs: @import("../guest_segment_proofs.zig") = .{};

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        pub fn retainGuestSegmentProof(key: state.Digest) void {
            guest_segment_proofs.retain(key);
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
        const Inspection = @import("workspace_inspection.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Replay = @import("workspace_replay.zig").Operations(Types, Self);
        pub fn validateWorkspaceGuestWork(
            self: *Self,
            task_id: state.TaskId,
            item: state.WorkPublication,
            prior: ?state.WorkPublication,
            command: ?workspace.PublicationCommand,
            prefix: *const @import("../workspace_observers.zig").PublicationPrefix,
        ) !void {
            var validation = GuestWorkValidation{
                .self = self,
                .task_id = task_id,
                .item = item,
                .prior = prior,
                .command = command,
                .prefix = prefix,
                .a = undefined,
                .work = undefined,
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
                    var observed = try contracts.decodeOwned(
                        workspace.WorkObservation,
                        ctx.a,
                        try store(ctx.self).acquiredObject(ctx.a, ctx.item.observation, null),
                    );
                    defer observed.deinit();
                    ctx.work = observed.value.work;
                    if (!std.meta.eql(ctx.work.task, ctx.task_id) or
                        !try samePublication(
                            ctx.a,
                            ctx.item,
                            try workPublication(ctx.a, observed.value),
                        ))
                        return error.InvalidArchive;
                    try ctx.identity();
                    defer if (ctx.frozen_control) |*decoded| decoded.deinit();

                    if (ctx.prior) |before| {
                        try ctx.initialControl(before, advanced or
                            !std.meta.eql(ctx.item.outer_operation, before.outer_operation));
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
                    try ctx.validateExecution(encoded_control);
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

                fn authorizeUnknownCancellation(
                    ctx: *@This(),
                    prior: workspace.WorkObservation,
                ) !void {
                    const command = ctx.command orelse return error.InvalidArchive;
                    if (command != .control or command.control.command != .cancel_unknown)
                        return error.InvalidArchive;
                    const selected = command.control.command.cancel_unknown;
                    const pending = prior.occurrence orelse return error.InvalidArchive;
                    if (pending.state != .unknown or
                        !std.meta.eql(selected.occurrence, pending.id) or
                        !std.meta.eql(selected.attempt, pending.state.unknown.id))
                        return error.InvalidArchive;
                }

                fn initialControl(
                    ctx: *@This(),
                    before: state.WorkPublication,
                    slice: bool,
                ) !void {
                    ctx.initial_checkpoint = try store(ctx.self).object(
                        ctx.a,
                        before.checkpoint orelse return error.InvalidArchive,
                        null,
                    );
                    ctx.quantum = ctx.prefix.guestQuantum(ctx.item.work);
                    var initial = try contracts.decodeOwned(
                        workspace.WorkObservation,
                        ctx.a,
                        try store(ctx.self).acquiredObject(ctx.a, before.observation, null),
                    );
                    defer initial.deinit();
                    if (!try samePublication(
                        ctx.a,
                        before,
                        try workPublication(ctx.a, initial.value),
                    ))
                        return error.InvalidArchive;
                    const pending = initial.value.work.outer_operation;
                    if (before.control.delivery == .unknown and pending == null)
                        try ctx.authorizeUnknownCancellation(initial.value);
                    const cancellation = ctx.item.control.cancellation;
                    const cancel_requested = if (ctx.command) |selected|
                        selected == .control and (selected.control.command == .cancel or
                            selected.control.command == .cancel_unknown)
                    else
                        false;
                    if (before.control.delivery == .settled_reply) {
                        try validateHistoricalOccurrence(ctx.self, ctx.a, initial.value);
                        const acquired = initial.value.occurrence orelse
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
                        (!before.control.cancellation_applied or cancel_requested))
                    {
                        ctx.control = .{ .cancel = .{ .text = cancellation.?.bytes } };
                    } else if (before.control.outcome == .yielded) ctx.control = .resume_yield;
                    if (pending) |operation_value| {
                        ctx.frozen_control = try contracts.decodeOwned(
                            data.invocation.Control,
                            ctx.a,
                            try store(ctx.self).object(ctx.a, operation_value.control, null),
                        );
                        if (!slice or !try abandons(
                            ctx.self,
                            ctx.a,
                            ctx.task_id,
                            ctx.item,
                            before,
                            ctx.frozen_control.?.value,
                            operation_value.guest_quantum,
                        )) {
                            ctx.quantum = operation_value.guest_quantum;
                            ctx.control = ctx.frozen_control.?.value;
                        }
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

                fn replay(
                    ctx: *@This(),
                    executable: task_types.Executable,
                    fact_key: state.Digest,
                ) !void {
                    if (comptime @import("builtin").is_test) ctx.self.guest_segment_replays += 1;
                    const host = ctx.self.recordingHost();
                    const grant = executable.grant();
                    const execution = if (ctx.initial_checkpoint) |checkpoint|
                        try host.restore(
                            executable.prepared,
                            ctx.self.allocator,
                            checkpoint,
                            executable.producer,
                            grant,
                        ).result
                    else
                        try host.start(
                            executable.prepared,
                            ctx.self.allocator,
                            try store(ctx.self).object(ctx.a, ctx.work.input, null),
                            grant,
                        ).result;
                    defer host.discardResident(execution) catch
                        @panic("invalid validation candidate");
                    const finished = if (executable.sliced() and ctx.quantum != 0) sliced: {
                        try host.beginAdvance(execution, ctx.control, ctx.quantum, grant).result;
                        var turn: SlicedTurn = .{ .resident = execution, .grant = grant };
                        while (true) if (try turn.slice(host, ctx.a)) |done| break :sliced done;
                    } else try host.publish(
                        execution,
                        .{ .encoded = ctx.a },
                        ctx.control,
                        .{ .quantum = ctx.quantum, .checkpoint = .receipt, .base_transitions = grant },
                    ).result;
                    const receipt = finished.checkpoint.?;
                    defer ctx.self.allocator.free(receipt.state);
                    if (finished.guest_work != ctx.item.guest_work) return error.InvalidArchive;
                    const outcome = finished.outcome.encoded;
                    const expected_checkpoint = ctx.item.checkpoint orelse
                        return error.InvalidArchive;
                    if (!std.meta.eql(
                        storage.digest(receipt.state),
                        expected_checkpoint.digest,
                    ) or
                        receipt.state.len != expected_checkpoint.bytes or
                        !std.meta.eql(storage.digest(outcome), ctx.work.outcome.digest) or
                        outcome.len != ctx.work.outcome.bytes)
                        return error.InvalidArchive;
                    retainGuestSegmentProof(fact_key);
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
                    defer task_types.releasePrepared(host, executable.prepared);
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
                    const fact_key = guestSegmentKey(segment_fact);
                    if (try validatedGuestSegment(
                        ctx.self,
                        fact_key,
                        segment_fact,
                        ctx.work.outcome,
                    )) return;
                    try ctx.replay(executable, fact_key);
                }
            };
        }
        /// Guest work of a work whose runtime is an approved source root runs
        /// in slices; the decision follows the runtime manifest, not policy.
        pub fn slicedWork(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            runtime: ?state.Reference,
        ) !bool {
            const ref = runtime orelse return false;
            var selected = try workspaceRuntime(self, a, task_id, ref.digest, null);
            defer selected.deinit();
            return evaluator.slicedRoot((try selected.host.approval(selected.admitted, a)).producer);
        }
        /// Whether a publication that runs a slice abandoned the pending turn
        /// of its prior publication (Execution.abandons).
        pub fn abandonedTurn(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            item: state.WorkPublication,
            before: state.WorkPublication,
        ) !bool {
            if (before.outer_operation == null or item.control.cancellation == null or
                before.control.cancellation_applied) return false;
            var initial = try contracts.decodeOwned(
                workspace.WorkObservation,
                a,
                try store(self).acquiredObject(a, before.observation, null),
            );
            defer initial.deinit();
            const pending = initial.value.work.outer_operation orelse return error.InvalidArchive;
            var frozen = try contracts.decodeOwned(
                data.invocation.Control,
                a,
                try store(self).object(a, pending.control, null),
            );
            defer frozen.deinit();
            return abandons(self, a, task_id, item, before, frozen.value, pending.guest_quantum);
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
            return item.control.cancellation != null and
                !before.control.cancellation_applied and frozen != .cancel and
                guest_quantum != 0 and try slicedWork(self, a, task_id, item.runtime);
        }
        /// A turn begun on a resident, run one pausable slice per call and
        /// published at its cut by a read-only zero-quantum observation.
        pub const SlicedTurn = struct {
            resident: kosmos.Resident,
            grant: ?u64,

            pub fn slice(turn: *SlicedTurn, host: *kosmos.Host, a: std.mem.Allocator) !?kosmos.Publication {
                const progress = try host.pump(turn.resident, evaluator.turn_slice).result;
                const cut = switch (progress) {
                    .suspended => return null,
                    .cut => |value| value,
                    .observation, .projection, .closed => return error.InvalidRuntimeProgress,
                };
                var published = try host.publish(
                    turn.resident,
                    .{ .encoded = a },
                    .none,
                    .{ .quantum = 0, .checkpoint = .receipt, .base_transitions = turn.grant },
                ).result;
                published.guest_work = cut.guest_work;
                return published;
            }
        };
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
            if (!guest_segment_proofs.contains(key)) return false;
            try store(self).objectRange(fact.input, 0, &.{});
            try store(self).objectRange(fact.output, 0, &.{});
            try store(self).objectRange(outcome, 0, &.{});
            return true;
        }
    };
}
