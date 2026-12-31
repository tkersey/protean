const std = @import("std");
const native = @import("protean_native");
const contracts = @import("protean").contracts;
const support = @import("workspace_test_support.zig");
const p = native.placement;

const timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };

const Gate = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    fn acquire(ctx: native.Context, _: []const u8) !native.registry.Acquisition {
        const gate: *Gate = @ptrCast(@alignCast(ctx.environment.?));
        gate.entered.set(ctx.io);
        try gate.release.wait(ctx.io);
        return .{ .definitely_not_sent = error.Cancelled };
    }
};

const Peer = struct {
    sibling: p.Subject = undefined,
    directory: []const u8,
    key: std.crypto.sign.Ed25519.KeyPair,
};

fn peer(fixture: anytype) *Peer {
    return @ptrCast(@alignCast(fixture.profile.environment.?));
}

pub fn run(fixture: anytype) !void {
    const a = fixture.scratch;
    const root = fixture.path_buffer.*[0..fixture.length];
    const spool = try std.fmt.allocPrint(a, "{s}/spool", .{root});
    try std.Io.Dir.cwd().createDir(fixture.io, spool, .fromMode(0o700));
    const dest = &fixture.peers[0];
    dest.channel = .{
        .argv = &.{
            "/usr/bin/env",
            "node",
            "--input-type=module",
            "-e",
            @embedFile("placement_attempt_peer.mjs"),
            spool,
        },
        .remote_name = "src",
    };
    const prior = fixture.profile.placement.?;
    var source_config = prior.*;
    source_config.transport_directory = spool;
    const key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(74));
    var sites: Peer = .{ .directory = spool, .key = key };
    fixture.profile.placement = &source_config;
    fixture.service.profile.placement = &source_config;
    defer fixture.service.profile.placement = prior;
    defer fixture.profile.placement = prior;
    fixture.profile.environment = &sites;
    defer fixture.profile.environment = null;
    const original = fixture.service.handlers.entries;
    const entries = try a.dupe(native.registry.Entry, original);
    for (entries) |*entry| if (entry.declaration.inference) {
        entry.declaration.capture.?.acquire = Gate.acquire;
    };
    fixture.service.handlers.entries = entries;
    defer fixture.service.handlers.entries = original;
    defer support.expectCleanup(fixture.service.park(a));
    const programs = @import("workspace_programs.zig");
    try programs.delegatedAnswerCase(fixture, fixture.Scenario.model_unavailable);
}

pub fn beforeInterpretation(fixture: anytype, parent: anytype, built: anytype, _: anytype) !void {
    const a = fixture.scratch;
    const task = parent.receipt.task;
    const service = fixture.service;
    const sites = peer(fixture);
    const program = try support.nativeIdentity(built.program.?);
    const started = try service.workspaceStart(a, "remote-sibling", task, program, &.{}, .{});
    const subject: p.Subject = .{ .task = task, .work = started.receipt.workspace.? };
    sites.sibling = subject;
    fixture.peers[0].compatibility = try service.placementCompatibility(a, subject);
    const cut = try service.placementCut(a, subject);
    _ = try service.placementFreeze(a, subject, "destination", cut, @splat(182));
    const path = try std.fmt.allocPrint(a, "{s}/sibling.par", .{sites.directory});
    const offer = try service.placementOffer(a, subject, "destination", path);
    const intent = offer.value.intent;
    const decision = try p.sign(p.Decision, a, sites.key, .{
        .transfer = intent.transfer,
        .offer_digest = try p.digest(p.Offer, a, offer.value),
        .source = intent.source,
        .destination = intent.destination,
        .epoch = intent.epoch + 1,
        .verdict = .accepted,
    });
    try service.placementApplyDecision(a, subject, decision);
    try preparePeer(fixture, subject, intent);
}

pub fn afterDispatch(fixture: anytype, _: anytype, target: anytype, step: anytype) !void {
    const work = step.work;
    const service = fixture.service;
    defer if (service.attempts.holds(work)) support.expectCleanup(service.notSent(
        fixture.scratch,
        work,
    ));
    const worker = try native.testing.Worker.init(fixture.a, fixture.io);
    defer support.expectCleanup(worker.deinit(fixture.a));
    var gate: Gate = .{};
    const environment = service.profile.environment;
    service.profile.environment = &gate;
    defer service.profile.environment = environment;
    try worker.start(work, service, null);
    defer if (worker.future != null) {
        gate.release.set(fixture.io);
        worker.completion().waitUncancelable(fixture.io);
        support.expectCleanup(worker.join());
        support.expectCleanup(worker.release());
    };
    try gate.entered.waitTimeout(fixture.io, timeout);
    try expectWhileHeld(fixture, work, target);
    try std.testing.expect(!worker.finished());
    gate.release.set(fixture.io);
    try worker.completion().waitTimeout(fixture.io, timeout);
    try worker.join();
    defer support.expectCleanup(worker.release());
    try std.testing.expectEqual(.not_sent, worker.result.?);
    try service.completeWork(fixture.scratch, work, worker.result.?);
    try std.testing.expectEqual(.progressed, try service.pump(fixture.scratch));
    const current = (try service.placementStatus(fixture.scratch, .{
        .task = work.task,
        .work = work.subject_work,
    })) orelse return error.OwnPlacementDidNotStart;
    try std.testing.expectEqual(.frozen, current.phase);
    try std.testing.expectEqual(.move, service.placement_job.?.kind);
}

fn expectWhileHeld(fixture: anytype, work: native.tasks.Work, target: [32]u8) !void {
    const a = fixture.scratch;
    const service = fixture.service;
    const sites = peer(fixture);
    try std.testing.expect(!contracts.eql(sites.sibling.work, work.subject_work));
    try std.testing.expectEqual(sites.sibling.task, work.task);
    const archive = try std.fmt.allocPrint(a, "{s}/blocked.par", .{sites.directory});
    try std.testing.expectError(
        error.UnsettledOccurrence,
        service.exportCheckpoint(a, work.task, archive),
    );
    const subject = try support.workspaceRef(a, .work, work.subject_work.?);
    const moving = try service.workspaceCommand(a, "own-move", work.task, .{ .placement = .{
        .move = .{
            .operation = .{ .bytes = "move-after-release" },
            .subject = .{ .work = subject },
            .site = .{ .bytes = "destination" },
            .custody_epoch = 0,
        },
    } });
    try std.testing.expectEqual(.observed, moving.disposition);
    const remote = try support.workspaceRef(a, .work, sites.sibling.work.?);
    const command = try service.workspaceCommand(a, "sibling-control", work.task, .{ .placement = .{
        .control = .{
            .operation = .{ .bytes = "inspect-remote" },
            .command = .{ .inspect = .{ .work = remote } },
        },
    } });
    try std.testing.expectEqual(.observed, command.disposition);
    try std.testing.expectEqual(2, service.placement_pending.items.len);
    _ = try service.pump(a);
    const job = service.placement_job orelse return error.SiblingControlDidNotStart;
    try std.testing.expectEqual(.control, job.kind);
    try std.testing.expectEqual(1, service.placement_pending.items.len);
    const waiting = service.placement_pending.items[0];
    try std.testing.expectEqualDeep(work.subject_work, waiting.subject.work);

    for (0..5_000) |_| {
        if (job.job.finished.load(.acquire)) break;
        try fixture.io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expect(job.job.finished.load(.acquire));
    try expectPeerReceived(fixture, job.id);
    try std.testing.expectError(error.PeerRejected, job.job.result);
    _ = try service.pump(a);
    var delegated = try service.workspaceWork(a, work.task, target);
    defer delegated.deinit();
    _ = try service.workspaceControl(
        a,
        "park-target",
        work.task,
        target,
        delegated.value.execution_revision,
        delegated.value.control_revision,
        .park,
    );
    _ = try service.pump(a);
    try std.testing.expect(service.placement_job == null);
    try std.testing.expectEqual(1, service.placement_pending.items.len);
}

fn preparePeer(fixture: anytype, subject: p.Subject, intent: p.Intent) !void {
    const a = fixture.scratch;
    const sites = peer(fixture);
    const hello: p.Hello = .{
        .site = intent.destination,
        .native_build = intent.destination_native,
        .challenge = @splat(0),
    };
    const prefix = try contracts.encodeOwned(p.Hello, a, hello);
    try std.testing.expectEqualSlices(u8, &hello.challenge, prefix[prefix.len - 32 ..]);
    const notice = try p.sign(p.Notice, a, sites.key, .{
        .site = intent.destination,
        .fences = .{ .items = &.{} },
    });
    var config = native.json.object();
    const controller = (try fixture.service.placementStatus(a, .{ .task = subject.task })).?;
    const custody = try native.values.toJson(p.Custody, a, controller);
    try native.json.put(a, &config, "controller", custody);
    try native.json.put(a, &config, "notice", try native.values.toJson(@TypeOf(notice), a, notice));
    try native.json.put(a, &config, "hello", try native.values.toJson(p.Hello, a, hello));
    try native.json.put(a, &config, "subject", try native.values.toJson(p.Subject, a, subject));
    try native.json.put(a, &config, "version", native.json.string(native.protocol.version));
    const encoded = try std.fmt.allocPrint(a, "{x}", .{prefix[0 .. prefix.len - 32]});
    try native.json.put(a, &config, "prefix", native.json.string(encoded));
    try std.Io.Dir.cwd().writeFile(fixture.io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/protocol.json", .{sites.directory}),
        .data = try native.json.canonical(a, config),
    });
}

fn expectPeerReceived(fixture: anytype, control_id: [32]u8) !void {
    const a = fixture.scratch;
    const sites = peer(fixture);
    const path = try std.fmt.allocPrint(a, "{s}/received.json", .{sites.directory});
    const limit: std.Io.Limit = .limited((native.protocol.Limits{}).frame_bytes);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(fixture.io, path, a, limit);
    const message = (try native.json.parseAsset(a, bytes, bytes.len)).value;
    const received = try native.values.fromJson(p.Signed(p.Control), a, message);
    const config = fixture.profile.placement.?;
    try p.verify(p.Control, a, received, .{
        .key = config.signing_key.public_key.toBytes(),
        .namespace = fixture.namespace.identity,
    });
    try std.testing.expectEqualDeep(sites.sibling, received.value.subject);
    try std.testing.expectEqual(control_id, p.controlId(received.value));
}
