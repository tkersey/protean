//! Process-death fixture. The independent controller kills this test runner at
//! observable owner/adapter boundaries; no graceful close or test-only owner
//! mutation substitutes for losing the process and its worker.
const std = @import("std");
const protean = @import("protean");
const horos = @import("horos");
const native = @import("protean_native");
const fixtures = @import("native_tasks.zig");
const C = protean.contracts;
const State = native.testing.state;
const Occurrence = native.testing.occurrence.Occurrence;
const Service = native.tasks.Service(fixtures.FairTypes);

const Witness = struct {
    task: [16]u8,
    occurrence: [32]u8,
    attempt: [32]u8 = @splat(0),
    recovery: ?[32]u8 = null,
    revision: u64 = 0,
    request_bytes: u64 = 0,
    lease_issuer: u64 = 0,
    lease_end: u64 = 0,
    child: ?[32]u8 = null,
    target: ?[32]u8 = null,
};
var witness: Witness = undefined;
var phase: []const u8 = undefined;
var process_io: std.Io = undefined;
var verifying = false;
var tracing = false;
var original_calls: usize = 0;
var lookup_calls: usize = 0;

fn emit(value: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(process_io, &buffer);
    try std.json.Stringify.value(
        value,
        .{ .emit_nonportable_numbers_as_strings = true },
        &out.interface,
    );
    try out.interface.writeByte('\n');
    try out.interface.flush();
}
fn stopAt(point: []const u8) !void {
    if (verifying or !std.mem.eql(u8, phase, point)) return;
    try emit(.{ .cut = phase, .witness = witness });
    while (true) { // tiger: event-loop -- await the harness crash signal
        try process_io.sleep(.fromSeconds(1), .awake);
    }
}
fn stopDriven() anyerror!void {
    try stopAt(if (witness.recovery == null) "original-driven" else "lookup-driven");
}
fn stopReconstruction(point: []const u8, task: [16]u8, operation: [32]u8) !void {
    witness = .{ .task = task, .occurrence = operation };
    try stopAt(point);
}
fn prepare(ctx: native.registry.ProjectionContext, bytes: []const u8) ![]u8 {
    return ctx.allocator.dupe(u8, bytes);
}
fn original(ctx: native.Context, _: []const u8) !native.registry.Acquisition {
    original_calls += 1;
    if (verifying) return error.OriginalEffectMustNotRun;
    try emit(.{ .invoked = "original" });
    try stopAt("original-invoked");
    return .{ .captured = try C.encodeOwned(u32, ctx.allocator, 99) };
}
fn lookup(
    ctx: native.Context,
    input: native.registry.RecoveryInput,
    _: []const u8,
    _: ?[]const u8,
) ![]u8 {
    lookup_calls += 1;
    if (verifying) return error.LookupMustNotRestart;
    try emit(.{ .invoked = "lookup" });
    try stopAt("lookup-invoked");
    return fixtures.LookupFixture.receipt(ctx.allocator, input, .capture);
}
fn interpret(
    ctx: native.registry.ProjectionContext,
    payload: []const u8,
    prepared: []const u8,
    raw: []const u8,
) !native.registry.CaptureVerdict {
    const result = try fixtures.LookupFixture.interpret(ctx, payload, prepared, raw);
    // The projection exists, but no owner transaction has published it yet.
    try stopAt(if (witness.recovery == null) "original-interpreted" else "lookup-interpreted");
    return result;
}
fn forbidden(_: native.Context, _: u32) !u32 {
    return error.OriginalEffectMustNotRun;
}
fn present(ctx: native.Context, input: u32) !native.json.Value {
    return native.json.number(ctx.allocator, input);
}
fn record(
    comptime T: type,
    a: std.mem.Allocator,
    namespace: *native.Namespace,
    comptime kind: []const u8,
    id: [32]u8,
) !C.Decoded(T) {
    const bytes = (try namespace.store.recordBytes(
        a,
        kind,
        id,
        witness.task,
    )) orelse return error.MissingRecord;
    defer a.free(bytes);
    return C.decodeOwned(T, a, bytes);
}

test "process-crash-controller-only" {
    const io = std.testing.io;
    process_io = io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try configureCrash(a);
    if (std.mem.startsWith(u8, phase, "storage-warm-"))
        try std.testing.expectError(error.StorageUnavailable, crashPass(a, io, path));
    return crashPass(a, io, path);
}

extern "c" fn setenv([*:0]const u8, [*:0]const u8, c_int) c_int;

fn armSubmitSync(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
    if (std.mem.eql(u8, transition, "task.submit") and setenv("PROTEAN_POWER_ARM", "1", 1) != 0)
        return error.TestEnvironment;
}

fn crashPass(a: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    if (std.mem.eql(u8, phase, "storage-open")) {
        var owner = try native.Namespace.open(std.testing.allocator, io, path);
        try emit(.{ .head = owner.store.head });
        try owner.close();
        return;
    }
    if (std.mem.startsWith(u8, phase, "child-")) return ChildCrash.execute(path);
    if (std.mem.eql(u8, phase, "lease-issued")) return leaseCrash(path);
    if (std.mem.startsWith(u8, phase, "controller-")) return controllerCrash(path);
    const prepared = try crashAssets(a);
    var application: native.discovery.Application = .{
        .arena = .init(std.testing.allocator),
        .metadata = .null,
        .manifest = .null,
        .manifest_id = "unit",
        .image = .of(prepared.assets.image),
        .image_identity = prepared.identity,
    };
    defer application.deinit();
    application.manifest = (try native.json.parse(
        application.arena.allocator(),
        prepared.assets.manifest,
        .{},
    )).value;
    var handlers = try crashHandlers();
    defer handlers.deinit();
    var grants: [3]native.registry.Grant = undefined;
    const profile = try crashProfile(a, &grants, handlers, application.image_identity);
    var namespace = try native.Namespace.open(std.testing.allocator, io, path);
    defer @import("native_test_support.zig").cleanup("namespace close", namespace.close());
    var service = try Service.init(
        std.testing.allocator,
        io,
        &namespace,
        prepared.assets,
        &application,
        handlers,
        profile,
    );
    defer @import("native_test_support.zig").cleanup("service close", service.close(a));
    if (std.mem.startsWith(u8, phase, "storage-warm-")) {
        namespace.store.observe_transition = armSubmitSync;
        const reply = try service.submit(a, "original", 1);
        try namespace.barrier();
        const bytes = try C.encodeOwned(State.Receipt, a, reply.receipt);
        defer a.free(bytes);
        return emit(.{
            .ack = namespace.store.head,
            .task = reply.receipt.task,
            .receipt = native.testing.digest(bytes),
            .replayed = reply.replayed,
        });
    }
    if (verifying) {
        if (std.mem.eql(u8, phase, "control-submitted")) {
            const replay = try service.submit(a, "original", 1);
            try std.testing.expect(replay.replayed);
            try std.testing.expectEqual(witness.task, replay.receipt.task);
        } else try verify(a, &service, &namespace);
        _ = try namespace.store.auditRetention(handlers, application.image_identity);
        try emit(.{ .verified = phase });
        return;
    }
    const work = try dispatchCrash(a, &service);
    return executeCrash(a, io, &service, work);
}

fn configureCrash(a: std.mem.Allocator) ![]const u8 {
    const env = std.testing.environ;
    tracing = env.getPosix("PROTEAN_POWER_TRACE") != null;
    const mode = env.getPosix("PROTEAN_CRASH_MODE") orelse return error.InvalidArguments;
    verifying = std.mem.eql(u8, mode, "verify");
    if (!verifying and !std.mem.eql(u8, mode, "crash")) return error.InvalidArguments;
    phase = env.getPosix("PROTEAN_CRASH_PHASE") orelse return error.InvalidArguments;
    if (verifying) {
        const bytes = env.getPosix("PROTEAN_CRASH_WITNESS") orelse return error.InvalidArguments;
        witness = (try std.json.parseFromSlice(Witness, a, bytes, .{})).value;
    }
    return env.getPosix("PROTEAN_CRASH_PATH") orelse error.InvalidArguments;
}

fn leaseCrash(path: []const u8) !void {
    const cert = @import("native_certification.zig");
    const a = std.testing.allocator;
    var fixture: cert.IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, path);
    defer @import("native_test_support.zig").cleanup("namespace close", namespace.close());
    if (verifying) {
        var service = try fixture.open(&namespace, false);
        defer @import("native_test_support.zig").cleanup("service close", service.close(a));
        const key = (try service.certifier.?.lease());
        try std.testing.expectEqual(witness.lease_issuer, key.issuer);
        try std.testing.expect(key.sequence > witness.lease_end);
        return emit(.{ .verified = phase, .sequence = key.sequence });
    }
    var first = try fixture.open(&namespace, false);
    defer @import("native_test_support.zig").cleanup("service close", first.close(a));
    var second = try fixture.open(&namespace, false);
    defer @import("native_test_support.zig").cleanup("service close", second.close(a));
    const issued = try cert.interleaveLeases(first.certifier.?, second.certifier.?);
    witness = .{
        .task = @splat(0),
        .occurrence = @splat(0),
        .lease_issuer = issued.last.issuer,
        .lease_end = native.certification.lease_block,
    };
    try stopAt("lease-issued");
}

fn controllerCrash(path: []const u8) !void {
    try @import("workspace_programs.zig").reconstructionContinuity(.{
        .path = path,
        .phase = phase,
        .verifying = verifying,
        .task = if (verifying) witness.task else @splat(0),
        .operation = if (verifying) witness.occurrence else @splat(0),
        .stop = stopReconstruction,
    }, .round_trip);
    try std.testing.expect(verifying);
    try emit(.{ .verified = phase });
}

const ChildCrash = struct {
    var namespace_path: []const u8 = undefined;
    fn execute(selected_path: []const u8) !void {
        namespace_path = selected_path;
        try @import("workspace_programs.zig").delegatedAnswerFixture(ChildCrash);
        try std.testing.expect(verifying);
        return emit(.{ .verified = phase });
    }
    pub fn path() []const u8 {
        return namespace_path;
    }
    fn childOccurrence(fixture: anytype) !C.Decoded(Occurrence) {
        return record(
            Occurrence,
            fixture.scratch,
            fixture.namespace,
            "occurrence",
            witness.occurrence,
        );
    }
    fn malformed() bool {
        return std.mem.eql(u8, phase, "child-malformed-dispatched");
    }
    fn malformedPreparation(ctx: native.registry.ProjectionContext, _: []const u8) ![]u8 {
        return ctx.allocator.dupe(u8, "invalid");
    }
    pub fn snapshotDeclaration() native.Declaration {
        var declaration = native.workspace_instrument.declaration(.snapshot);
        if (malformed()) declaration.capture.?.prepare = malformedPreparation;
        return declaration;
    }
    fn snapshot() bool {
        return std.mem.eql(u8, phase, "child-snapshot-dispatched");
    }
    pub fn run(fixture: anytype) !void {
        if (!verifying) return @import("workspace_programs.zig").delegatedAnswerCase(
            fixture,
            if (snapshot() or malformed()) fixture.Scenario.snapshot else fixture.Scenario.model,
        );
        var pending = try childOccurrence(fixture);
        defer pending.deinit();
        if (malformed()) {
            try verifyMalformed(fixture, pending.value);
            return verifyArchive(fixture);
        }
        if (snapshot()) {
            try verifySnapshot(fixture, pending.value);
            return verifyArchive(fixture);
        }
        if (pending.value.state != .admitted) {
            try std.testing.expectEqual(.unknown, std.meta.activeTag(pending.value.state));
            try cancelUnknown(fixture);
        }
        var settled = try childOccurrence(fixture);
        defer settled.deinit();
        const prior = settled.value.state.admitted.cancelled_unknown;
        try std.testing.expectEqual(witness.attempt, prior.id);
        var child = try fixture.service.workspaceWork(
            fixture.scratch,
            witness.task,
            witness.child.?,
        );
        defer child.deinit();
        try std.testing.expectEqual(.cancelled, child.value.outcome_kind);
        try std.testing.expect(child.value.answer_value == null);
        try verifyArchive(fixture);
    }
    fn verifyMalformed(fixture: anytype, pending: Occurrence) !void {
        const a = fixture.scratch;
        var capture = try record(State.Capture, a, fixture.namespace, "capture", witness.attempt);
        defer capture.deinit();
        try std.testing.expectEqual(.definitely_not_sent, capture.value.disposition);
        try std.testing.expect(capture.value.response == null);
        var child = try fixture.service.workspaceWork(a, witness.task, witness.child.?);
        defer child.deinit();
        if (pending.state != .admitted) {
            try std.testing.expectEqual(witness.attempt, pending.state.not_sent.id);
            _ = try fixture.service.workspaceControl(
                a,
                "cancel-malformed",
                witness.task,
                witness.child.?,
                child.value.execution_revision,
                child.value.control_revision,
                .{ .cancel = .{ .bytes = "malformed" } },
            );
        }
        var settled = try fixture.service.workspaceWork(a, witness.task, witness.child.?);
        defer settled.deinit();
        try std.testing.expectEqual(.cancelled, settled.value.outcome_kind);
    }
    fn verifyArchive(fixture: anytype) !void {
        const archive = try std.fmt.allocPrint(fixture.scratch, "{s}/verified", .{
            fixture.path_buffer[0..fixture.length],
        });
        _ = try fixture.service.exportCheckpoint(fixture.scratch, witness.task, archive);
    }
    pub fn afterDispatch(fixture: anytype, parent: anytype, target: anytype, step: anytype) !void {
        try fixture.namespace.barrier();
        witness = .{
            .task = parent.receipt.task,
            .occurrence = step.work.occurrence,
            .attempt = step.work.attempt,
            .child = step.work.subject_work.?,
            .target = target,
        };
        try stopAt(phase);
    }
    fn verifySnapshot(fixture: anytype, initial: Occurrence) !void {
        const a = fixture.scratch;
        if (initial.state != .admitted) {
            try std.testing.expectEqual(.captured, std.meta.activeTag(initial.state));
            try std.testing.expectEqual(witness.attempt, initial.state.captured.id);
            var root = try fixture.service.task(a, witness.task);
            defer root.deinit();
            _ = try fixture.service.resumeTask(
                a,
                "resume-snapshot",
                witness.task,
                root.value.revision,
            );
            for (0..256) |_| {
                var target = try fixture.service.workspaceWork(a, witness.task, witness.target.?);
                defer target.deinit();
                if (target.value.outcome_kind == .completed) break;
                switch (try fixture.service.pump(a)) {
                    .idle => return error.SnapshotDidNotSettle,
                    .progressed, .waiting => {},
                    .work => return error.UnexpectedWorkerDispatch,
                }
            } else return error.SnapshotDidNotSettle;
        }
        var pending = try childOccurrence(fixture);
        defer pending.deinit();
        try std.testing.expectEqual(witness.attempt, pending.value.state.admitted.reply.attempt);
        var target = try fixture.service.workspaceWork(a, witness.task, witness.target.?);
        defer target.deinit();
        try std.testing.expectEqual(.completed, target.value.outcome_kind);
        var raw = try record(State.Capture, a, fixture.namespace, "capture", witness.attempt);
        defer raw.deinit();
        try std.testing.expectEqual(.complete, raw.value.disposition);
        const encoded = try fixture.namespace.store.object(a, raw.value.response.?, null);
        var output = try C.decodeOwned(native.workspace_instrument.Output, a, encoded);
        defer output.deinit();
        var answer = try C.decodeOwned(C.Utf8, a, output.value.answer.bytes);
        defer answer.deinit();
        try std.testing.expectEqualStrings(fixture.text, answer.value.bytes);
    }
    fn cancelUnknown(fixture: anytype) !void {
        const a = fixture.scratch;
        var child = try fixture.service.workspaceWork(a, witness.task, witness.child.?);
        defer child.deinit();
        var client: native.client.Client(@TypeOf(fixture.service.*).ApplicationTypes) =
            .{ .service = fixture.service };
        var selected = native.json.object();
        inline for (.{
            .{ "work_id", witness.child.? },
            .{ "occurrence_id", witness.occurrence },
            .{ "attempt_id", witness.attempt },
        }) |field| {
            const id = try a.dupe(u8, &std.fmt.bytesToHex(field[1], .lower));
            try native.json.put(a, &selected, field[0], native.json.string(id));
        }
        inline for (.{ "execution_revision", "control_revision" }) |field| {
            const text = try std.fmt.allocPrint(a, "{d}", .{@field(child.value, field)});
            try native.json.put(a, &selected, field, native.json.string(text));
        }
        var params = native.json.object();
        const task = try a.dupe(u8, &std.fmt.bytesToHex(witness.task, .lower));
        try native.json.put(a, &params, "task_id", native.json.string(task));
        const op = native.json.string("cancel-unknown");
        try native.json.put(a, &params, "client_operation_id", op);
        try native.json.put(a, &params, "unknown_child", selected);
        const admitted = try client.call(a, .@"task.cancel", params);
        try std.testing.expect(!admitted.object.get("replayed").?.bool);
        const replay = try client.call(a, .@"task.cancel", params);
        try std.testing.expect(replay.object.get("replayed").?.bool);
    }
};

fn crashAssets(a: std.mem.Allocator) !struct {
    assets: native.discovery.Assets,
    identity: [32]u8,
} {
    var compiled = try protean.compile(
        std.testing.allocator,
        protean.system(.{
            .InitialArgs = u32,
            .Result = u32,
            .Failure = void,
            .application = fixtures.FairApplication,
        }),
    );
    defer compiled.deinit();
    const image = try a.alloc(u8, try horos.data.program_image.encodedLength(compiled.image()));
    _ = try horos.data.program_image.encode(std.testing.allocator, compiled.image(), image);
    const admitted = try horos.data.program_image.Admitted.decode(std.testing.allocator, image);
    defer admitted.deinit();
    const manifest = try fixtures.ownerManifest(a, image, admitted.identity(), "crash-owner");
    const assets: native.discovery.Assets = .{
        .image = image,
        .application = "crash-owner",
        .manifest = manifest,
    };
    return .{ .assets = assets, .identity = admitted.identity() };
}

fn crashHandlers() !native.Registry {
    var leaf = native.leaf(
        u32,
        u32,
        .{ .identity = "fair.leaf.v1", .resource_role = "local", .inference = true },
        forbidden,
    );
    leaf.capture = .{
        .prepare = prepare,
        .acquire = original,
        .interpret = interpret,
        .dependencies = native.registry.opaqueProjection,
    };
    leaf.invoke = null;
    leaf.background = true;
    leaf.recovery = .{ .identity = "signed-fixture-receipt.v1", .version = 1, .lookup = .{
        .acquire = lookup,
        .verify = fixtures.LookupFixture.verify,
    } };
    return native.Registry.init(std.testing.allocator, &.{
        leaf,
        native.question(
            u32,
            u32,
            .{
                .identity = "fair.question.v1",
                .resource_role = "user",
                .answer_schema_id = "fair.answer.v1",
            },
            present,
        ),
        native.inbox.declaration(u32),
    });
}

fn crashProfile(
    a: std.mem.Allocator,
    grants: *[3]native.registry.Grant,
    handlers: native.Registry,
    image_identity: [32]u8,
) !native.tasks.Profile {
    const profile: native.tasks.Profile = .{ .id = "crash", .runtime_identity = @splat(
        42,
    ), .bytes = "frozen-profile", .authority = .{
        .grants = grants,
        .principal = "test",
        .tenant = "test",
        .inference = true,
    } };
    for (grants, handlers.entries) |*grant, entry| grant.* = .{
        .identity = entry.declaration.identity,
        .resource_role = entry.declaration.resource_role,
        .resource_identity = try profile.resourceIdentity(a, image_identity),
    };
    return profile;
}

fn dispatchCrash(a: std.mem.Allocator, service: *Service) !native.tasks.Work {
    const submitted = try service.submit(a, "original", 1);
    witness = .{ .task = submitted.receipt.task, .occurrence = @splat(0) };
    if (tracing) try emit(.{ .ack = service.namespace.store.head });
    try stopAt("control-submitted");
    for (0..20) |_| {
        _ = try service.pump(a);
        var task = try service.task(a, submitted.receipt.task);
        defer task.deinit();
        if (task.value.current_occurrence) |id| {
            witness = .{ .task = submitted.receipt.task, .occurrence = id };
            break;
        }
    } else return error.MissingOccurrence;
    if (std.mem.eql(u8, phase, "original-ready")) try service.namespace.barrier();
    try stopAt("original-ready");
    var work = (try service.pump(a)).work;
    witness.attempt = work.attempt;
    if (tracing) try emit(.{ .dispatch = service.namespace.store.head, .attempt = work.attempt });
    var before = try service.task(a, witness.task);
    defer before.deinit();
    witness.request_bytes = before.value.inference_request_bytes;
    if (std.mem.startsWith(u8, phase, "lookup-")) {
        try service.unknown(a, work);
        var unknown = try service.task(a, witness.task);
        defer unknown.deinit();
        witness.revision = unknown.value.revision;
        const recovery = try service.reconcile(
            a,
            "recover",
            witness.task,
            witness.revision,
            witness.occurrence,
            witness.attempt,
            .lookup,
        );
        witness.recovery = recovery.receipt.reconciliation.?;
        try stopAt("lookup-admitted");
        work = (try service.pump(a)).work;
        try stopAt("lookup-dispatched");
    } else try stopAt("original-dispatched");
    return work;
}

fn executeCrash(
    a: std.mem.Allocator,
    io: std.Io,
    service: *Service,
    work: native.tasks.Work,
) !void {
    const worker = try native.testing.Worker.init(a, io);
    try worker.start(work, service, null);
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 5000;
    while (!worker.finished()) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.WorkerTimeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try worker.join();
    try stopAt(if (witness.recovery == null) "original-acquired" else "lookup-acquired");
    try service.completeWork(a, work, worker.result orelse return error.MissingReply);
    try worker.release();
    try worker.deinit(a);
    try stopAt("original-unpublished");
    if (std.mem.endsWith(u8, phase, "-captured") or std.mem.endsWith(u8, phase, "-interpreted"))
        try service.namespace.barrier();
    try stopAt(if (witness.recovery == null) "original-captured" else "lookup-captured");
    _ = try service.pump(a);
    if (std.mem.endsWith(u8, phase, "-settled") or std.mem.endsWith(u8, phase, "-driven"))
        try service.namespace.barrier();
    try stopAt(if (witness.recovery == null) "original-settled" else "lookup-settled");
    service.root_drive_probe = stopDriven;
    _ = try service.pump(a);
    try stopAt(if (witness.recovery == null) "original-completed" else "lookup-completed");
    if (tracing and std.mem.eql(u8, phase, "storage-effect")) {
        try service.namespace.barrier();
        return emit(.{ .ack = service.namespace.store.head });
    }
    return error.UnknownCut;
}

fn verify(a: std.mem.Allocator, service: *Service, namespace: *native.Namespace) !void {
    try std.testing.expect(try service.pump(a) == .idle);
    var task = try service.task(a, witness.task);
    defer task.deinit();
    var occurrence = try record(Occurrence, a, namespace, "occurrence", witness.occurrence);
    defer occurrence.deinit();
    const ready = std.mem.endsWith(u8, phase, "-ready");
    const captured = std.mem.endsWith(
        u8,
        phase,
        "-captured",
    ) or std.mem.endsWith(
        u8,
        phase,
        "-interpreted",
    );
    const settled = std.mem.endsWith(u8, phase, "-settled") or
        std.mem.endsWith(u8, phase, "-driven");
    const completed = std.mem.endsWith(u8, phase, "-completed");
    const unknown = !ready and !captured and !settled and !completed;
    const expected: std.meta.Tag(
        @TypeOf(occurrence.value.state),
    ) = if (ready)
        .ready
    else if (captured)
        .captured
    else if (settled)
        .settled_reply
    else if (completed)
        .admitted
    else
        .unknown;
    try std.testing.expectEqual(expected, std.meta.activeTag(occurrence.value.state));
    try std.testing.expectEqual(@as(u64, if (ready) 0 else 1), task.value.inference_attempts);
    try std.testing.expectEqual(witness.request_bytes, task.value.inference_request_bytes);
    try std.testing.expectEqual(
        @as(u64, if (settled or completed) 7 else 0),
        task.value.inference_output_tokens,
    );
    try std.testing.expect((try service.submit(a, "original", 1)).replayed);
    try verifyCapture(a, service, namespace, captured, settled, completed);
    try verifyRecovery(a, service, captured, unknown);

    if (unknown) {
        try std.testing.expectError(
            error.UnsettledOccurrence,
            service.resumeTask(a, "resume", witness.task, task.value.revision),
        );
    } else if (captured or settled) {
        _ = try service.resumeTask(a, "resume", witness.task, task.value.revision);
        for (0..6) |_| try std.testing.expect(try service.pump(a) != .work);
    }
    if (captured or settled or completed) {
        var final = try service.task(a, witness.task);
        defer final.deinit();
        try std.testing.expect(final.value.outcome_kind == .completed);
        try std.testing.expectEqual(7, final.value.inference_output_tokens);
        const result = try namespace.store.object(a, final.value.result.?, null);
        var decoded = try C.decodeOwned(u32, a, result);
        defer decoded.deinit();
        try std.testing.expectEqual(99, decoded.value);
    }
    try std.testing.expectEqual(0, original_calls);
    try std.testing.expectEqual(0, lookup_calls);
    try std.testing.expect(try service.pump(a) == .idle);
}

fn verifyCapture(
    a: std.mem.Allocator,
    service: *Service,
    namespace: *native.Namespace,
    captured: bool,
    settled: bool,
    completed: bool,
) !void {
    if (captured or settled or completed) {
        var raw = try record(State.Capture, a, namespace, "capture", witness.attempt);
        defer raw.deinit();
        try std.testing.expect(raw.value.disposition == .complete);
        try std.testing.expectEqual(settled or completed, raw.value.projection != null);
        const bytes = try namespace.store.object(a, raw.value.response.?, null);
        try std.testing.expectEqualSlices(u8, try C.encodeOwned(u32, a, 99), bytes);
        try std.testing.expectError(
            error.ArtifactUnavailable,
            service.projectedArtifact(a, witness.task, raw.value.response.?.digest),
        );
    }
}

fn verifyRecovery(a: std.mem.Allocator, service: *Service, captured: bool, unknown: bool) !void {
    if (witness.recovery) |id| {
        var recovery = try service.reconciliation(a, witness.task, id);
        defer recovery.deinit();
        if (unknown) {
            try std.testing.expect(
                recovery.value.outcome == .unresolved and
                    recovery.value.outcome.unresolved == .interrupted,
            );
        } else if (captured) {
            try std.testing.expect(recovery.value.outcome == .capture_admitted);
        } else try std.testing.expect(recovery.value.outcome == .reply_settled);
        try std.testing.expect(
            (try service.reconcile(
                a,
                "recover",
                witness.task,
                witness.revision,
                witness.occurrence,
                witness.attempt,
                .lookup,
            )).replayed,
        );
        try std.testing.expectError(
            error.ArtifactUnavailable,
            service.projectedArtifact(a, witness.task, recovery.value.original_occurrence.digest),
        );
    }
}
