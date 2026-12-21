const std = @import("std");
const horos = @import("horos");
const native = @import("protean_native");
const contracts = @import("protean_contracts");
const t = @import("adaptive_types");
const recovery = @import("projection_recovery.zig");
const support = @import("workspace_test_support.zig");
const wc = contracts.workspace;
const Fixture = recovery.Fixture;
const Commands = native.testing.workspace_commands.Operations(t, native.tasks.Service(t));
const ns = native.testing.state;
const cleanup = @import("native_test_support.zig").cleanup;

fn projector(a: std.mem.Allocator, doublings: usize) ![]u8 {
    var b = horos.source.Builder.init(a);
    defer b.deinit();
    const input = try contracts.schema(wc.ProjectionInput(u64), &b);
    const result = try contracts.schema(wc.ProjectionResult(u64), &b);
    const blocks_schema = try contracts.schema(contracts.Vector(wc.PresentationBlock, null), &b);
    const entry = try b.declare(&.{input}, result, &.{}, &.{});
    const argument = try b.reference(b.parameter(entry, 0));
    const consumer = try b.primitive(try contracts.schema(wc.Ref, &b), .field, &.{argument}, 0);
    const payload = try b.primitive(try b.scalar(u64), .field, &.{argument}, 1);
    var blocks = try b.literal(.{
        .schema = blocks_schema,
        .bytes = try contracts.encodeOwned(
            contracts.Vector(wc.PresentationBlock, null),
            b.allocator(),
            .{ .items = &.{.{ .computed = .{} }} },
        ),
    });
    const bindings = try b.allocator().alloc(horos.source.Id, doublings);
    const expressions = try b.allocator().alloc(horos.source.Id, doublings);
    for (bindings, expressions) |*variable, *expression| {
        variable.* = try b.variable(blocks_schema);
        expression.* = try b.primitive(blocks_schema, .sequence_concat, &.{ blocks, blocks }, 0);
        blocks = try b.reference(variable.*);
    }
    const proposal = try b.primitive(
        try contracts.schema(wc.ProjectionProposal, &b),
        .product,
        &.{ consumer, blocks },
        0,
    );
    var body = try b.pure(try b.primitive(result, .product, &.{ proposal, payload }, 0));
    var remaining = doublings;
    while (remaining > 0) {
        remaining -= 1;
        body = try b.bind(bindings[remaining], try b.pure(expressions[remaining]), body);
    }
    try b.define(entry, body);
    return native.source_records.encode(a, b.module(entry, try b.scalar(void)));
}

fn completed(f: *Fixture, doublings: usize) !recovery.Run {
    const program = try f.buildSource(try projector(f.permanent, doublings), &.{});
    const consumer = try f.consumer();
    const input = try f.materialize(program.input_schema, try f.json(wc.ProjectionInput(u64), .{
        .consumer = consumer,
        .value = 73,
    }), &.{});
    return f.run(program.program, input);
}

const PublicationFailure = struct {
    backing: std.mem.Allocator,
    namespace: *native.Namespace,
    triggered: bool = false,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn alloc(pointer: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(pointer));
        if (self.namespace.store.transaction) {
            self.triggered = true;
            return null;
        }
        return self.backing.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(pointer: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(pointer));
        self.backing.rawFree(bytes, alignment, ra);
    }
};

fn counts(f: *Fixture) ![3]i64 {
    var query = try f.namespace.store.database.prepare(
        "SELECT (SELECT count(*) FROM objects)," ++
            "(SELECT count(*) FROM records),(SELECT count(*) FROM operations)",
        &.{},
    );
    defer query.deinit();
    try std.testing.expectEqual(.row, try query.step());
    return .{ try query.integer(0), try query.integer(1), try query.integer(2) };
}

fn authorized(f: *Fixture, result: wc.Ref) !native.workspace.Authorized {
    const proposal = try f.decode(wc.ProjectionResult(u64), result);
    const reference = try recovery.refId(proposal.proposal.consumer);
    const bytes = (try f.namespace.store.recordBytes(
        f.permanent,
        "workspace_reply",
        reference,
        f.task,
    )) orelse return error.MissingConsumerObservation;
    var observed = try contracts.decodeOwned(native.workspace.ReplyObservation, f.permanent, bytes);
    defer observed.deinit();
    return .{
        .command = .{ .context = .{ .select = .{ .projected = result } } },
        .consumer = observed.value.evidence.read.consumer.interface,
    };
}

fn beforePublication(f: *Fixture, command: native.workspace.Authorized) !void {
    const before = try counts(f);
    const head = f.namespace.store.head;
    var parent = try f.service.task(f.permanent, f.task);
    defer parent.deinit();
    var failure: PublicationFailure = .{ .backing = f.permanent, .namespace = &f.namespace };
    try std.testing.expectError(error.OutOfMemory, Commands.workspaceCommandFrom(
        &f.service,
        failure.allocator(),
        "projection-rollback",
        f.task,
        command,
        null,
    ));
    try std.testing.expect(failure.triggered);
    try std.testing.expect(!f.namespace.store.transaction and !f.namespace.store.fenced);
    try std.testing.expectEqualDeep(before, try counts(f));
    try std.testing.expectEqualDeep(head, f.namespace.store.head);
    var after = try f.service.task(f.permanent, f.task);
    defer after.deinit();
    try std.testing.expectEqualDeep(parent.value, after.value);
}

fn afterPublication(f: *Fixture, command: native.workspace.Authorized) !void {
    var failure: support.AfterCommitAllocator = .{
        .backing = f.permanent,
        .namespace = &f.namespace,
        .generation = f.namespace.store.head.generation,
    };
    try std.testing.expectError(error.OutOfMemory, Commands.workspaceCommandFrom(
        &f.service,
        failure.allocator(),
        "projection-committed",
        f.task,
        command,
        null,
    ));
    try std.testing.expect(failure.rejected != 0);
    try std.testing.expectEqual(failure.generation + 1, f.namespace.store.head.generation);
    const before = try counts(f);
    const head = f.namespace.store.head;
    const replay = try f.service.workspaceCommand(
        f.permanent,
        "projection-committed",
        f.task,
        command.command,
    );
    try std.testing.expectEqual(.observed, replay.disposition);
    try std.testing.expect(replay.selected_view != null);
    const observation = try native.json.parse(f.permanent, replay.observation_json.bytes, .{});
    try std.testing.expect(observation.value.object.get("replayed").?.bool);
    try std.testing.expectEqualDeep(before, try counts(f));
    try std.testing.expectEqualDeep(head, f.namespace.store.head);
}

const MissingView = struct {
    var active: ?*MissingView = null;

    fixture: *Fixture,
    original: native.registry.CaptureAdapter,
    view: wc.Ref,
    record_id: ns.Digest,
    after: u64,
    observations: u64 = 0,
    unavailable_captures: u64 = 0,

    fn prepare(ctx: native.registry.ProjectionContext, bytes: []const u8) ![]u8 {
        const self = active orelse return error.MissingFaultFixture;
        const hidden = try self.hide(ctx, bytes);
        defer if (hidden) self.restore();
        return self.original.prepare(ctx, bytes);
    }

    const Limited = struct {
        original: native.registry.ReadView,
        reads: usize = 0,

        fn read(source: *anyopaque, a: std.mem.Allocator, ref: ns.Reference, limit: usize) ![]u8 {
            const probe: *Limited = @ptrCast(@alignCast(source));
            const fault = active orelse return error.MissingFaultFixture;
            const db = fault.fixture.namespace.store.database;
            const saved = try db.blobLimit();
            try db.limitLength(1);
            defer cleanup("restore SQLite capacity", db.limitLength(@intCast(saved)));
            probe.reads += 1;
            return probe.original.object(a, ref, limit);
        }
    };

    fn capacity(
        self: *MissingView,
        ctx: native.registry.ProjectionContext,
        request: []const u8,
        ready: []const u8,
        capture: []const u8,
    ) !void {
        var probe = Limited{ .original = ctx.objects };
        var limited = ctx;
        limited.objects.source = &probe;
        limited.objects.read_object = Limited.read;
        try std.testing.expectError(
            error.Capacity,
            self.original.interpret(limited, request, ready, capture),
        );
        try std.testing.expect(probe.reads != 0);
        try std.testing.expect((try self.original.interpret(
            ctx,
            request,
            ready,
            capture,
        )) == .accepted);
    }

    fn interpret(
        ctx: native.registry.ProjectionContext,
        request: []const u8,
        prepared: []const u8,
        captured: []const u8,
    ) !native.registry.CaptureVerdict {
        const self = active orelse return error.MissingFaultFixture;
        const ready = try self.original.prepare(ctx, request);
        if (!std.mem.eql(u8, ready, prepared)) {
            const f = self.fixture;
            const acquisition = try self.original.acquire(.{
                .allocator = ctx.allocator,
                .io = f.io,
                .authority = &f.profile.authority,
                .task_id = &std.fmt.bytesToHex(f.task, .lower),
                .profile = f.profile.bytes,
                .environment = f.profile.environment,
                .checks = f.service.workChecks(),
            }, ready);
            try self.capacity(ctx, request, ready, acquisition.captured);
            try std.testing.expect(try self.hide(ctx, request));
            defer self.restore();
            try std.testing.expectError(
                error.ProjectionUnavailable,
                self.original.interpret(ctx, request, ready, acquisition.captured),
            );
            self.unavailable_captures += 1;
            return self.original.interpret(ctx, request, prepared, captured);
        }
        const hidden = try self.hide(ctx, request);
        defer if (hidden) self.restore();
        return self.original.interpret(ctx, request, prepared, captured);
    }

    fn hide(self: *MissingView, ctx: native.registry.ProjectionContext, bytes: []const u8) !bool {
        var input = try contracts.decodeOwned(t.Preparation, ctx.allocator, bytes);
        defer input.deinit();
        const selected = input.value.state.selected_view orelse return false;
        const cut = ctx.consumer_cut orelse return false;
        if (cut.event_watermark <= self.after or
            !std.mem.eql(u8, selected.id.bytes, self.view.id.bytes))
            return false;
        const store = &self.fixture.namespace.store;
        try std.testing.expect(store.projecting);
        try store.database.exec("SAVEPOINT projection_missing_view;");
        errdefer self.restore();
        try store.database.run(
            "DELETE FROM records WHERE kind='workspace_view' AND id=? AND task=?",
            &.{ .{ .blob = &self.record_id }, .{ .blob = &self.fixture.task } },
        );
        try std.testing.expectEqual(1, try store.database.changes());
        self.observations += 1;
        return true;
    }

    fn restore(self: *MissingView) void {
        cleanup("projection missing view rollback", self.fixture.namespace.store.database.exec(
            "ROLLBACK TO projection_missing_view; RELEASE projection_missing_view;",
        ));
    }
};

fn preparationEntry(f: *Fixture) !*native.registry.Entry {
    for (@constCast(f.handlers.entries)) |*entry| {
        if (std.mem.eql(u8, entry.declaration.identity, t.prepare_identity)) return entry;
    }
    return error.PreparationHandlerMissing;
}

const ProjectionCapacity = struct {
    const Phase = enum { study, inference };
    var active: ?*ProjectionCapacity = null;

    fixture: *Fixture,
    phase: Phase,
    original: native.registry.CaptureAdapter,
    inject: bool,
    view: ?ns.Digest = null,
    failure: ?anyerror = null,

    fn handler(f: *Fixture, phase: Phase) !*native.registry.Entry {
        if (phase == .study) return preparationEntry(f);
        for (@constCast(f.handlers.entries)) |*entry| {
            if (std.mem.eql(u8, entry.declaration.identity, t.P.identity)) return entry;
        }
        return error.InferenceHandlerMissing;
    }

    fn prepare(ctx: native.registry.ProjectionContext, bytes: []const u8) ![]u8 {
        const self = active orelse return error.MissingFaultFixture;
        if (self.view != null) return self.original.prepare(ctx, bytes);
        switch (self.phase) {
            .study => {
                var input = try contracts.decodeOwned(t.Preparation, ctx.allocator, bytes);
                defer input.deinit();
                const view = input.value.state.selected_view orelse
                    return self.original.prepare(ctx, bytes);
                self.view = try recovery.refId(view);
            },
            .inference => {
                var input = try contracts.decodeOwned(t.P.AdaptiveRequest, ctx.allocator, bytes);
                defer input.deinit();
                const plan = input.value.plan.research orelse
                    return self.original.prepare(ctx, bytes);
                self.view = try recovery.refId(plan.view);
            },
        }
        if (!self.inject) return self.original.prepare(ctx, bytes);
        const store = &self.fixture.namespace.store;
        try std.testing.expect(store.projecting);
        const db = store.database;
        const saved = try db.blobLimit();
        try db.limitLength(1);
        defer cleanup("restore SQLite capacity", db.limitLength(@intCast(saved)));
        return self.original.prepare(ctx, bytes) catch |err| {
            self.failure = err;
            return err;
        };
    }

    fn retry(self: *ProjectionCapacity, before: ns.Task, step: ?native.tasks.Step) !ns.Digest {
        const f = self.fixture;
        try std.testing.expect(self.failure != null and self.failure.? == error.Capacity);
        try std.testing.expect(f.service.attempts.first() == null);
        const after = (try f.service.task(f.permanent, f.task)).value;
        const id = before.current_occurrence orelse return error.MissingPendingOccurrence;
        try std.testing.expectEqualDeep(before.current_occurrence, after.current_occurrence);
        try std.testing.expectEqual(before.inference_attempts, after.inference_attempts);
        try std.testing.expectEqual(before.inference_request_bytes, after.inference_request_bytes);
        const store = &f.namespace.store;
        const saved = (try store.recordBytes(f.permanent, "occurrence", id, f.task)) orelse
            return error.MissingPendingOccurrence;
        const Occurrence = native.testing.occurrence.Occurrence;
        const pending = try contracts.decodeOwned(Occurrence, f.permanent, saved);
        try std.testing.expect(pending.value.state == .ready);
        if (step) |result| {
            try std.testing.expect(result == .waiting);
            try std.testing.expect(after.blocker == .capacity and after.schedule == .parked);
            try std.testing.expectEqual(before.event_high + 1, after.event_high);
            const events = try store.eventsAfter(f.permanent, f.task, before.event_high, 1);
            try std.testing.expectEqual(1, events.len);
            const event = try contracts.decodeOwned(ns.Event, f.permanent, events[0]);
            try std.testing.expectEqual(.blocked, event.value.kind);
            _ = try f.service.resumeTask(f.permanent, "projection-retry", f.task, after.revision);
        } else try std.testing.expectEqualDeep(before, after);
        return id;
    }
};

fn checkProjectionCapacity(phase: ProjectionCapacity.Phase, inject: bool) !void {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const selected = try completed(&f, 0);
    try f.send(.{ .context = .{ .command = .{ .select = .{ .projected = selected.result } } } });
    const entry = try ProjectionCapacity.handler(&f, phase);
    var fault: ProjectionCapacity = .{
        .fixture = &f,
        .phase = phase,
        .inject = inject,
        .original = entry.declaration.capture.?,
    };
    ProjectionCapacity.active = &fault;
    defer ProjectionCapacity.active = null;
    entry.declaration.capture.?.prepare = ProjectionCapacity.prepare;
    defer entry.declaration.capture = fault.original;
    var pending: ?ns.Digest = null;
    for (0..4096) |_| {
        var scratch = std.heap.ArenaAllocator.init(f.a);
        defer scratch.deinit();
        const a = scratch.allocator();
        const before = (try f.service.task(a, f.task)).value;
        const step: ?native.tasks.Step = f.service.pump(a) catch |err| switch (err) {
            error.Capacity => null,
            else => return err,
        };
        if (inject and fault.view != null and pending == null) {
            pending = try fault.retry(before, step);
            continue;
        }
        const result = step orelse return error.Capacity;
        if (result != .work) continue;
        const work = result.work;
        if (fault.view == null) {
            try std.testing.expect(!work.entry.declaration.inference);
            try f.complete(work);
            continue;
        }
        if (pending) |id| try std.testing.expectEqualDeep(id, work.occurrence);
        if (phase == .study) {
            try std.testing.expectEqualStrings(t.prepare_identity, work.entry.declaration.identity);
            const product = try contracts.decodeOwned(t.PreparationProduct, a, work.prepared.?);
            try std.testing.expect(product.value.result == .ready);
            try std.testing.expect(product.value.result.ready.request.plan.research != null);
            try f.complete(work);
            try f.next();
        } else {
            try std.testing.expect(work.entry.declaration.inference);
            f.pending = work;
            f.prepared = (try contracts.decodeOwned(
                t.P.AdaptivePrepared,
                f.permanent,
                work.prepared.?,
            )).value;
        }
        const view = f.prepared.selected_view orelse return error.MissingProjectedRequest;
        try std.testing.expectEqualDeep(fault.view.?, view.digest);
        const after = (try f.service.task(a, f.task)).value;
        try std.testing.expectEqual(before.inference_attempts + 1, after.inference_attempts);
        try std.testing.expectEqual(
            before.inference_request_bytes + f.pending.prepared.?.len,
            after.inference_request_bytes,
        );
        return;
    }
    return error.ProjectedPreparationDidNotDispatch;
}

fn projectionPreparationCapacity(inject: bool) !void {
    try checkProjectionCapacity(.study, inject);
}

fn projectionInferenceCapacity(inject: bool) !void {
    try checkProjectionCapacity(.inference, inject);
}

test "projected study preparation retries after temporary store capacity" {
    try projectionPreparationCapacity(true);
}

test "projected inference retries after temporary store capacity without rejection or charge" {
    try projectionInferenceCapacity(true);
}

const PreparationModes = struct {
    const Adapter = native.adaptive_responses.Adapter(t.P);
    var active: ?*PreparationModes = null;

    fixture: *Fixture,
    capacity: bool,
    original: native.registry.CaptureAdapter = undefined,
    checked: bool = false,

    fn install(self: *PreparationModes) !void {
        const entry = try preparationEntry(self.fixture);
        self.original = entry.declaration.capture.?;
        active = self;
        entry.declaration.capture.?.prepare = prepare;
    }

    fn restore(self: *PreparationModes) void {
        for (@constCast(self.fixture.handlers.entries)) |*entry| {
            if (std.mem.eql(u8, entry.declaration.identity, t.prepare_identity))
                entry.declaration.capture = self.original;
        }
        active = null;
    }

    fn prepare(ctx: native.registry.ProjectionContext, bytes: []const u8) ![]u8 {
        const self = active orelse return error.MissingPreparationModes;
        if (!self.checked) {
            var arena = std.heap.ArenaAllocator.init(ctx.allocator);
            defer arena.deinit();
            var probe = ctx;
            probe.allocator = arena.allocator();
            try self.check(probe, bytes);
            self.checked = true;
        }
        return self.original.prepare(ctx, bytes);
    }

    fn check(
        self: *PreparationModes,
        ctx: native.registry.ProjectionContext,
        bytes: []const u8,
    ) !void {
        var input = try contracts.decodeOwned(t.Preparation, ctx.allocator, bytes);
        defer input.deinit();
        try std.testing.expectEqual(.checked_responder_template, input.value.request_mode);
        const complete: t.Preparation = .{
            .state = input.value.state,
            .offered = input.value.offered,
            .control = input.value.control,
            .retained_calls = input.value.retained_calls,
        };
        try std.testing.expectEqual(.complete, complete.request_mode);
        const full_input = try contracts.encodeOwned(t.Preparation, ctx.allocator, complete);
        const full = try self.original.prepare(ctx, full_input);
        const compact = try self.original.prepare(ctx, bytes);
        var product = try contracts.decodeOwned(t.PreparationProduct, ctx.allocator, full);
        defer product.deinit();
        if (self.capacity) {
            try std.testing.expect(product.value.result == .rejected);
            try std.testing.expectEqual(.capacity, product.value.result.rejected);
            try std.testing.expectEqualSlices(u8, full, compact);
        } else {
            try std.testing.expect(compact.len < full.len);
            try checkReady(ctx, product.value, compact);
        }
        const full_capture = try self.replay(ctx, full_input, full);
        const compact_capture = try self.replay(ctx, bytes, compact);
        if (!self.capacity) {
            try std.testing.expect((try self.original.interpret(
                ctx,
                bytes,
                full,
                full_capture,
            )) == .refused);
            try std.testing.expect((try self.original.interpret(
                ctx,
                full_input,
                compact,
                compact_capture,
            )) == .refused);
        }
    }

    fn checkReady(
        ctx: native.registry.ProjectionContext,
        full: t.PreparationProduct,
        compact: []const u8,
    ) !void {
        try std.testing.expect(full.result == .ready);
        try std.testing.expect(full.result.ready.request.invocation.tools.items.len != 0);
        const request = try contracts.encodeOwned(
            t.P.AdaptiveRequest,
            ctx.allocator,
            full.result.ready.request,
        );
        try std.testing.expectEqualSlices(
            u8,
            request,
            try Adapter.offerGeneral(ctx, request, @splat(false)),
        );
        var expected = full;
        expected.result.ready.request.invocation.tools = .{ .items = &.{} };
        try std.testing.expectEqualSlices(
            u8,
            compact,
            try contracts.encodeOwned(t.PreparationProduct, ctx.allocator, expected),
        );
        const template = try contracts.encodeOwned(
            t.P.AdaptiveRequest,
            ctx.allocator,
            expected.result.ready.request,
        );
        try std.testing.expectError(
            error.InvalidDeclaration,
            Adapter.offerGeneral(ctx, template, @splat(false)),
        );
    }

    fn replay(
        self: *PreparationModes,
        ctx: native.registry.ProjectionContext,
        input: []const u8,
        prepared: []const u8,
    ) ![]const u8 {
        const f = self.fixture;
        const acquired = try self.original.acquire(.{
            .allocator = ctx.allocator,
            .io = f.io,
            .authority = &f.profile.authority,
            .task_id = &std.fmt.bytesToHex(f.task, .lower),
            .profile = f.profile.bytes,
            .environment = f.profile.environment,
            .checks = f.service.workChecks(),
        }, prepared);
        try std.testing.expect(acquired == .captured);
        const projected = (try self.original.interpret(
            ctx,
            input,
            prepared,
            acquired.captured,
        )).accepted;
        var product = try contracts.decodeOwned(t.PreparationProduct, ctx.allocator, prepared);
        defer product.deinit();
        try std.testing.expectEqualSlices(
            u8,
            projected.reply,
            try contracts.encodeOwned(t.PreparationResult, ctx.allocator, product.value.result),
        );
        if (product.value.receipt) |receipt| {
            try std.testing.expectEqual(@as(usize, 1), projected.objects.len);
            try std.testing.expectEqualSlices(u8, receipt.bytes, projected.objects[0]);
        } else try std.testing.expectEqual(@as(usize, 0), projected.objects.len);
        return acquired.captured;
    }
};

fn missingDependency(f: *Fixture, result: wc.Ref) !void {
    _ = try f.perform(.{ .context = .{ .command = .{ .select = .{ .projected = result } } } });
    const selected = f.prepared.selected_view orelse return error.MissingProjectedRequest;
    const original = try f.permanent.dupe(u8, f.pending.prepared.?);
    const before = (try f.service.task(f.permanent, f.task)).value;
    const entry = try preparationEntry(f);
    var fault: MissingView = .{
        .fixture = f,
        .original = entry.declaration.capture.?,
        .view = try support.workspaceRef(f.permanent, .view, selected.digest),
        .record_id = try native.workspace.custodyId(f.permanent, f.task, selected.digest),
        .after = before.event_high,
    };
    MissingView.active = &fault;
    defer MissingView.active = null;
    entry.declaration.capture.?.prepare = MissingView.prepare;
    entry.declaration.capture.?.interpret = MissingView.interpret;
    defer entry.declaration.capture = fault.original;
    const calls = f.calls;
    _ = try f.perform(.{ .context = .{ .command = .{ .inspect = .{ .page = .{} } } } });
    try std.testing.expect(fault.observations != 0);
    try std.testing.expect(fault.unavailable_captures != 0);
    try std.testing.expectEqual(calls + 1, f.calls);
    try std.testing.expectEqual(.projection_recovery, f.prepared.request.plan.reason);
    try std.testing.expect(f.prepared.selected_view == null);
    try std.testing.expect(f.prepared.request.plan.research == null);
    for ([_][]const u8{
        "Projection preparation rejected: unavailable.",
        "domain 41 revision 7",
        "An unavailable member is incomplete, never absent.",
    }) |text| try std.testing.expect(std.mem.indexOf(u8, f.prepared.body.bytes, text) != null);
    try requireRetainedPrepared(f, original);
    try std.testing.expect((try f.namespace.store.recordBytes(
        f.permanent,
        "workspace_view",
        fault.record_id,
        f.task,
    )) != null);
    const after = (try f.service.task(f.permanent, f.task)).value;
    try std.testing.expectEqual(before.inference_attempts + 1, after.inference_attempts);
    const attempt = f.pending.attempt;
    for (0..3) |_| {
        const step = try f.service.pump(f.permanent);
        try std.testing.expect(step != .work);
    }
    try std.testing.expectEqualDeep(attempt, f.pending.attempt);
    const unchanged = (try f.service.task(f.permanent, f.task)).value;
    try std.testing.expectEqual(after.inference_attempts, unchanged.inference_attempts);
    try std.testing.expect(!unchanged.terminal());
}

fn requireRetainedPrepared(f: *Fixture, original: []const u8) !void {
    var digest: ns.Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(original, &digest, .{});
    const saved = try f.namespace.store.object(f.permanent, .{
        .digest = digest,
        .bytes = original.len,
    }, null);
    try std.testing.expectEqualSlices(u8, original, saved);
}

test "projection publication preserves rollback and committed receipt under allocation failure" {
    var f: Fixture = undefined;
    try f.initOptions(.{ .begin = false });
    defer f.deinit();
    var modes: PreparationModes = .{ .fixture = &f, .capacity = false };
    try modes.install();
    defer modes.restore();
    try f.next();
    try std.testing.expect(modes.checked);
    const result = try completed(&f, 0);
    const original = try f.permanent.dupe(u8, f.pending.prepared.?);
    const command = try authorized(&f, result.result);
    try beforePublication(&f, command);
    try afterPublication(&f, command);
    try std.testing.expectEqualSlices(u8, original, f.pending.prepared.?);
    try missingDependency(&f, result.result);
    _ = try f.service.submit(f.permanent, "after-projection-fault", .{ .task = .{
        .bytes = "Independent task remains admissible after projection rollback.",
    } });
}

test "oversized expanded projection recovers once through an ordinary actual request" {
    var f: Fixture = undefined;
    try f.initOptions(.{ .request_bytes = 1024 * 1024 });
    defer f.deinit();
    const result = try completed(&f, 14);
    const before = f.calls;
    const observed = try f.perform(.{ .context = .{ .command = .{ .select = .{
        .projected = result.result,
    } } } });
    _ = try f.ref(observed, "view");
    try std.testing.expectEqual(before + 1, f.calls);
    try std.testing.expect(f.prepared.selected_view == null);
    try std.testing.expect(f.prepared.request.plan.research == null);
    try std.testing.expectEqual(.projection_recovery, f.prepared.request.plan.reason);
    try std.testing.expect(std.mem.indexOf(u8, f.prepared.body.bytes, "oversized") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        f.prepared.body.bytes,
        "domain 41 revision 7",
    ) != null);
    try std.testing.expect(f.prepared.body.bytes.len <= 1024 * 1024);
}

test "insufficient protected minimum parks without inference or fabricated completion" {
    var f: Fixture = undefined;
    try f.initOptions(.{ .request_bytes = 1, .begin = false });
    defer f.deinit();
    var modes: PreparationModes = .{ .fixture = &f, .capacity = true };
    try modes.install();
    defer modes.restore();
    for (0..16384) |_| {
        var parent = try f.service.task(f.permanent, f.task);
        defer parent.deinit();
        try std.testing.expectEqual(@as(u64, 0), parent.value.inference_attempts);
        try std.testing.expect(!parent.value.terminal());
        if (try f.service.pendingQuestion(f.permanent, f.task)) |saved| {
            try std.testing.expect(modes.checked);
            var question = saved;
            defer question.deinit();
            const prompt = try f.namespace.store.object(f.permanent, question.value.prompt, null);
            try std.testing.expect(std.mem.indexOf(u8, prompt, "request budget") != null);
            for (0..2) |_| {
                const idle = try f.service.pump(f.permanent);
                try std.testing.expect(idle == .waiting or idle == .idle);
            }
            var after = try f.service.task(f.permanent, f.task);
            defer after.deinit();
            try std.testing.expectEqual(@as(u64, 0), after.value.inference_attempts);
            return;
        }
        const step = try f.service.pump(f.permanent);
        if (step == .work) {
            try std.testing.expect(!step.work.entry.declaration.inference);
            try f.complete(step.work);
        }
    }
    return error.ProjectionMinimumDidNotPark;
}
