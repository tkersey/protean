const std = @import("std");
const native = @import("protean_native");
const base = @import("native_certification.zig");
const expectCleanup = @import("workspace_test_support.zig").expectCleanup;
const certification = native.certification;
const Certification = native.kosmos.Diagnostics.Certification;
const p = native.placement;

const Fixture = base.IdentityFixture;

const Site = SiteOf(Fixture);

fn SiteOf(comptime F: type) type {
    return struct {
        const Self = @This();
        namespace: native.Namespace,
        service: F.Service,

        fn open(self: *Self, fixture: *F, name: []const u8, hold: bool) !void {
            const parent = fixture.parent;
            const path = try fixture.path(name);
            self.namespace = try native.Namespace.open(parent, std.testing.io, path);
            errdefer expectCleanup(self.namespace.close());
            self.service = try fixture.open(&self.namespace, hold);
        }

        fn close(self: *Self, fixture: *F) void {
            expectCleanup(self.service.close(fixture.arena.allocator()));
            expectCleanup(self.namespace.close());
        }

        fn owner(self: *Self) *certification.Owner {
            return self.service.certifier.?;
        }

        fn fence(self: *Self, pair: certification.Pair, witness: certification.Witness) !void {
            try self.namespace.store.begin();
            try self.owner().importFence(pair, witness);
            try self.namespace.commit("certification.test-notice");
        }
    };
}

fn exposures(a: std.mem.Allocator, site: *Site, task: [16]u8) ![]certification.Exposure {
    const rows = try site.namespace.store.certifications(
        a,
        @backingInt(certification.Kind.exposure),
    );
    defer {
        for (rows) |row| a.free(row);
        a.free(rows);
    }
    var list: std.ArrayList(certification.Exposure) = .empty;
    errdefer list.deinit(a);
    for (rows) |row| {
        const value = std.mem.bytesToValue(certification.Exposure, row);
        if (Wire.eql(value.task, task)) try list.append(a, value);
    }
    return list.toOwnedSlice(a);
}

fn exportTask(fixture: *Fixture, site: *Site, task: [16]u8, name: []const u8) ![]const u8 {
    const bundle = try fixture.path(name);
    _ = try site.service.exportCheckpoint(fixture.arena.allocator(), task, bundle);
    return bundle;
}

fn importTask(fixture: *Fixture, site: *Site, bundle: []const u8) !void {
    _ = try site.service.importCheckpoint(fixture.arena.allocator(), "import", bundle);
}

fn expectInherited(
    a: std.mem.Allocator,
    source: []const certification.Exposure,
    site: *Site,
    task: [16]u8,
) !void {
    const carried = try exposures(a, site, task);
    defer a.free(carried);
    try std.testing.expectEqual(source.len, carried.len);
    for (source, carried) |sent, received| {
        try std.testing.expectEqual(sent.pair, received.pair);
        try std.testing.expectEqual(sent.uses, received.uses);
        try std.testing.expectEqual(sent.unchecked, received.unchecked);
        try std.testing.expectEqual(sent.unchecked, received.inherited);
        try std.testing.expectEqual(sent.suspect, received.suspect);
        try std.testing.expectEqual(sent.witness, received.witness);
        try std.testing.expectEqual(sent.first, received.first);
        try std.testing.expectEqual(sent.last, received.last);
    }
}

test "native_certification. an archive carries exposure, suspect marks, fences and the hold" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var pair: certification.Pair = undefined;
    var witness: certification.Witness = undefined;
    var task: [16]u8 = undefined;
    var sent: []certification.Exposure = &.{};
    defer parent.free(sent);
    const bundle = bundle: {
        var source: Site = undefined;
        try source.open(&fixture, "source", true);
        defer source.close(&fixture);
        task = try base.complete(&source.service, parent, "exposed", base.text(base.marker));
        source.owner().probe.tamper = base.flipMarker;
        try std.testing.expect(try base.drain(&source.service) > 0);
        pair = try base.rewrittenPair(parent, source.owner());
        witness = (try source.owner().pairState(pair)).witness;
        try std.testing.expect(witness.sequence != 0);
        try std.testing.expect(try source.owner().suspected(.{ .task = task }));
        sent = try exposures(parent, &source, task);
        break :bundle try exportTask(&fixture, &source, task, "exposed.bundle");
    };
    {
        var destination: Site = undefined;
        try destination.open(&fixture, "destination", false);
        defer destination.close(&fixture);
        try importTask(&fixture, &destination, bundle);
        const owner = destination.owner();
        try std.testing.expect(try owner.suspected(.{ .task = task }));
        try std.testing.expect(try owner.fenced(pair));
        try std.testing.expect(try Certification.fenced(owner.host, pair));
        try std.testing.expectEqual(witness, (try owner.pairState(pair)).witness);
        try std.testing.expect(owner.holds(task));
        try expectInherited(parent, sent, &destination, task);
        _ = try base.complete(&destination.service, parent, "base", base.text("base"));
        try std.testing.expectEqual(@as(u64, 0), (try owner.pairState(pair)).publications);
    }
    var reopened: Site = undefined;
    try reopened.open(&fixture, "destination", false);
    defer reopened.close(&fixture);
    try std.testing.expect(try Certification.fenced(reopened.owner().host, pair));
    try std.testing.expect(reopened.owner().holds(task));
    try std.testing.expect(try reopened.owner().suspected(.{ .task = task }));
}

fn unrelatedPair(index: u8) certification.Pair {
    return .{ .artifact = @splat(0xd0), .compiler = @splat(index), .code = @splat(index) };
}

test "native_certification. an imported exposure the destination's fences cover arrives suspect" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const target = try identity(&fixture, "covered-destination");
    var placed: Placed = undefined;
    var pair: certification.Pair = undefined;
    var task: [16]u8 = undefined;
    const offered = offered: {
        var source: Site = undefined;
        try source.open(&fixture, "covered-source", false);
        defer source.close(&fixture);
        task = try base.complete(&source.service, parent, "covered", base.text("plain"));
        pair = try base.rewrittenPair(parent, source.owner());
        try std.testing.expect(!try source.owner().suspected(.{ .task = task }));
        try placed.configure(&source, target, task);
        break :offered try offer(&fixture, &source, task, "covered.bundle");
    };
    var destination: Site = undefined;
    try destination.open(&fixture, "covered-destination", false);
    defer destination.close(&fixture);
    const witness: certification.Witness = .{ .issuer = 9, .sequence = 65 };
    for (0..65) |index| try destination.fence(unrelatedPair(@intCast(index)), witness);
    const owner = destination.owner();
    try std.testing.expectEqual(@as(u64, 0), (try owner.pairState(pair)).fenced);
    try std.testing.expect(try owner.fenced(pair));
    try accept(&fixture, &placed, &destination, offered);
    try std.testing.expect(try owner.suspected(.{ .task = task }));
    const carried = try exposures(parent, &destination, task);
    defer parent.free(carried);
    try std.testing.expectEqual(@as(usize, 1), carried.len);
    try std.testing.expectEqual(@as(u64, 1), carried[0].suspect);
    try std.testing.expectEqual(witness, carried[0].witness);
}

const Placed = struct {
    source_key: std.crypto.sign.Ed25519.KeyPair,
    destination_key: std.crypto.sign.Ed25519.KeyPair,
    source_peers: [1]p.Peer,
    destination_peers: [1]p.Peer,
    source_config: p.Configuration,
    destination_config: p.Configuration,

    fn allow(_: *anyopaque, _: p.Subject, _: []const native.testing.state.Reference) !void {}

    fn configure(
        self: *Placed,
        source: anytype,
        destination: native.testing.state.Digest,
        task: [16]u8,
    ) !void {
        const a = source.service.allocator;
        self.source_key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(31));
        self.destination_key =
            try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(32));
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const template: p.Peer = .{
            .name = "source",
            .site = .{
                .key = self.source_key.public_key.bytes,
                .namespace = source.namespace.identity,
            },
            .native_build = source.service.profile.runtime_identity,
            .compatibility = try source.service.placementCompatibility(
                scratch.allocator(),
                .{ .task = task },
            ),
            .resource_binding = try source.service.resourceIdentity(scratch.allocator()),
            .disclosure_policy = @splat(33),
            .context = undefined,
            .disclose = allow,
        };
        self.source_peers = .{template};
        self.destination_peers = .{template};
        self.destination_peers[0].name = "destination";
        self.destination_peers[0].site = .{
            .key = self.destination_key.public_key.bytes,
            .namespace = destination,
        };
        self.source_config = .{ .signing_key = self.source_key, .peers = &self.destination_peers };
        self.destination_config =
            .{ .signing_key = self.destination_key, .peers = &self.source_peers };
        source.service.profile.placement = &self.source_config;
    }
};

fn identity(fixture: anytype, name: []const u8) !native.testing.state.Digest {
    const path = try fixture.path(name);
    var namespace = try native.Namespace.open(fixture.parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    return namespace.identity;
}

const Offered = struct { offer: p.Signed(p.Offer), bundle: []const u8 };

fn offer(fixture: anytype, source: anytype, task: [16]u8, name: []const u8) !Offered {
    const a = fixture.arena.allocator();
    const subject: p.Subject = .{ .task = task };
    const bundle = try fixture.path(name);
    const cut = try source.service.placementCut(a, subject);
    _ = try source.service.placementFreeze(a, subject, "destination", cut, @splat(34));
    return .{
        .offer = try source.service.placementOffer(a, subject, "destination", bundle),
        .bundle = bundle,
    };
}

fn accept(fixture: anytype, placed: *Placed, destination: anytype, offered: Offered) !void {
    destination.service.profile.placement = &placed.destination_config;
    const a = fixture.arena.allocator();
    const decision = try destination.service.placementAccept(
        a,
        "accept",
        "source",
        offered.offer,
        offered.bundle,
    );
    try std.testing.expect(decision.value.verdict == .accepted);
}

test "native_certification. hold growth failure preserves earlier staged decisions" {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var space = try native.Namespace.open(a, std.testing.io, try fixture.path("batch-holds"));
    defer expectCleanup(space.close());
    const prior = try space.sealedHead();
    try space.store.begin();
    const retained = try space.store.putObject("first");
    try space.stageHold(@splat(1));
    try space.stage("test.held");
    for (2..17) |i| try space.stageHold(@splat(@intCast(i)));
    try space.store.begin();
    const dropped = try space.store.putObject("second");
    for (17..65) |i| try space.stageHold(@splat(@intCast(i)));
    try space.staged_holds.ensureTotalCapacity(a, 64);
    var fault = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    {
        space.allocator = fault.allocator();
        defer space.allocator = a;
        try std.testing.expectError(error.OutOfMemory, space.commit("test.rejected"));
    }
    try std.testing.expect(fault.has_induced_failure);
    space.store.rollback();
    try space.barrier();
    const sealed = try space.sealedHead();
    try std.testing.expectEqual(prior.head.generation + 1, sealed.head.generation);
    const body = try space.store.object(a, retained, null);
    defer a.free(body);
    try std.testing.expectEqualStrings("first", body);
    try std.testing.expectError(error.MissingArtifact, space.store.object(a, dropped, null));
    for (1..65) |i| try std.testing.expectEqual(i < 17, space.hasHold(@splat(@intCast(i))));
}

const Wire = @import("protean").contracts;

fn incompleteStaged(verdict: certification.Verdict) certification.Verdict {
    return switch (verdict) {
        .agreement => |v| .{ .incomplete = .{ .key = v.key, .reason = .capture } },
        else => verdict,
    };
}

test "native_certification. a PrivateStageUnavailable import refused at its cut is recorded" {
    try refusedPrivateStage(false);
    try refusedPrivateStage(true);
}

fn refusedPrivateStage(sliced: bool) !void {
    const parent = std.testing.allocator;
    var fixture: base.FairFixture = undefined;
    try fixture.init(parent, &base.fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const target = try identity(&fixture, "staged-destination");
    var placed: Placed = undefined;
    var task: [16]u8 = undefined;
    const offered = offered: {
        var source: SiteOf(base.FairFixture) = undefined;
        try source.open(&fixture, "staged-source", true);
        defer source.close(&fixture);
        task = try base.submit(&source.service, parent, "staged", @as(u32, 1));
        source.owner().probe.verdict = incompleteStaged;
        try base.blockedTask(&source.service, parent, task);
        const subject: certification.Subject = .{ .task = task };
        const store = &source.namespace.store;
        const raw = (try certification.request_stage.bytes(a, store, subject)).?;
        try std.testing.expect(raw.len > 0);
        try placed.configure(&source, target, task);
        break :offered try offer(&fixture, &source, task, "staged.bundle");
    };
    var destination: SiteOf(base.FairFixture) = undefined;
    try destination.open(&fixture, "staged-destination", false);
    defer destination.close(&fixture);
    try accept(&fixture, &placed, &destination, offered);
    const owner = destination.owner();
    const service = &destination.service;
    const subject: certification.Subject = .{ .task = task };
    const store = &destination.namespace.store;
    const private = certification.request_stage.load(a, store, subject);
    try std.testing.expectError(error.PrivateStageUnavailable, private);
    const before = (try owner.statistics(a)).refusals;
    const parked = (try service.task(a, task)).value;
    _ = try service.resumeTask(a, "resume-staged", task, parked.revision);
    const held: ?certification.Id = if (sliced) blk: {
        try @import("native_tasks.zig").handTurn(service, &destination.namespace, a, task);
        const root = service.residents.active.?.driver.root;
        try std.testing.expect(root.attemptOpen());
        const key = root.custodyKey() orelse return error.MissingCaptureKey;
        try std.testing.expectEqual(owner.keyIssuer(), key.issuer);
        break :blk key;
    } else null;
    const refusals = native.evaluator.kosmosRefusals();
    defer refusals.* = .{};
    refusals.* = .{ .err = error.InvalidInput, .site = .publish, .times = 1 };
    for (0..64) |_| {
        if (refusals.fired != 0) break;
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        _ = try service.pump(frame.allocator());
    } else return error.FaultNotReached;
    try std.testing.expect(!destination.namespace.store.fenced);
    try destination.namespace.barrier();
    try std.testing.expectEqual(0, destination.namespace.refusals.count);
    try std.testing.expectEqual(before + 1, (try owner.statistics(a)).refusals);
    if (held) |key| {
        for (try owner.jobs(a)) |job| {
            if (!Wire.eql(job.key, key)) continue;
            try std.testing.expect(Wire.eql(task, job.task));
            try std.testing.expectEqual(.refusal, job.outcome);
            try std.testing.expect(job.bytes != 0);
            break;
        } else return error.MissingRefusalEvidence;
    }
}
