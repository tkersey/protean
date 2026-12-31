const std = @import("std");
const native = @import("protean_native");
const base = @import("native_certification.zig");
const History = @import("lifecycle_history.zig");
const any_pair = base.any_pair;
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

const Unchecked = struct { task: [16]u8, pair: certification.Pair, bundle: []const u8 };

fn uncheckedExport(fixture: *Fixture) !Unchecked {
    const parent = fixture.parent;
    var source: Site = undefined;
    try source.open(fixture, "unchecked-source", false);
    defer source.close(fixture);
    const task = try base.complete(&source.service, parent, "unchecked", base.text("plain"));
    const pair = try base.rewrittenPair(parent, source.owner());
    const rows = try exposures(parent, &source, task);
    defer parent.free(rows);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expect(rows[0].unchecked > 0);
    try std.testing.expectEqual(@as(u64, 0), rows[0].suspect);
    const bundle = try exportTask(fixture, &source, task, "unchecked.bundle");
    return .{ .task = task, .pair = pair, .bundle = bundle };
}

fn settleBorrowed(
    site: *Site,
    task: [16]u8,
    pair: certification.Pair,
    revision: u64,
    checked: bool,
) !void {
    var scratch = std.heap.ArenaAllocator.init(site.service.allocator);
    defer scratch.deinit();
    const owner = site.owner();
    const key = (try owner.lease());
    const source = site.service.roots.source();
    const record = try base.armedRecord(scratch.allocator(), owner, source, key);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(record, &digest, .{});
    const held: ?certification.Held = if (checked) .{
        .cost = 1,
        .subject = .{ .task = task },
        .key = key,
        .pair = pair,
        .record = digest,
        .stage = .{ .digest = @splat(0), .revision = revision },
    } else null;
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    try owner.settle(.{ .task = task }, revision, .{
        .pair = pair,
        .attempt = .{ .key = key, .pair = pair, .record = record },
    }, source, held);
    try site.namespace.commit("certification.test-suffix");
}

test "native_certification. inherited exposure survives an agreeing suffix and later notices" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const exported = try uncheckedExport(&fixture);
    {
        var later: Site = undefined;
        try later.open(&fixture, "later-notice", false);
        defer later.close(&fixture);
        try importTask(&fixture, &later, exported.bundle);
        const owner = later.owner();
        try std.testing.expect(!try owner.suspected(.{ .task = exported.task }));
        _ = try base.complete(&later.service, parent, "local", base.text("local"));
        const original = (try owner.exposure(.{ .task = exported.task }, exported.pair)).?;
        try settleBorrowed(&later, exported.task, exported.pair, original.last + 7, false);
        const before = (try exposures(parent, &later, exported.task));
        defer parent.free(before);
        try std.testing.expect(try base.drain(&later.service) > 0);
        const after = try exposures(parent, &later, exported.task);
        defer parent.free(after);
        try std.testing.expectEqual(before[0].unchecked - 1, after[0].unchecked);
        try std.testing.expectEqual(before[0].inherited, after[0].inherited);
        try std.testing.expectEqual(original.first, after[0].first);
        try std.testing.expectEqual(original.last, after[0].last);
        try std.testing.expect(after[0].inherited > 0);
        try later.fence(exported.pair, .{ .issuer = 5, .sequence = 7 });
        try std.testing.expect(try owner.suspected(.{ .task = exported.task }));
    }
}

fn publishUnchecked(site: *Site, task: [16]u8, pair: certification.Pair, revision: u64) !void {
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    try site.owner().settle(.{ .task = task }, revision, .{
        .pair = pair,
        .attempt = null,
    }, site.service.roots.source(), null);
    try site.namespace.commit("test.unchecked");
}

test "native_certification. agreements contract both ends around an unchecked revision" {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const task: [16]u8 = @splat(42);
    const subject: certification.Subject = .{ .task = task };
    const pair = create: {
        var site: Site = undefined;
        try site.open(&fixture, "ranges", false);
        defer site.close(&fixture);
        _ = try base.complete(&site.service, a, "plain", base.text("a"));
        const pair = try base.rewrittenPair(a, site.owner());
        _ = try base.drain(&site.service);
        try settleBorrowed(&site, task, pair, 2, false);
        try publishUnchecked(&site, task, pair, 7);
        try settleBorrowed(&site, task, pair, 11, false);
        try settleBorrowed(&site, task, pair, 15, true);
        const row = (try site.owner().exposure(subject, pair)).?;
        try std.testing.expectEqual(4, row.uses);
        try std.testing.expectEqual(3, row.unchecked);
        try std.testing.expectEqual(2, row.first);
        try std.testing.expectEqual(11, row.last);
        break :create pair;
    };
    var site: Site = undefined;
    try site.open(&fixture, "ranges", false);
    defer site.close(&fixture);
    try std.testing.expectEqual(2, try base.drain(&site.service));
    const remaining = (try site.owner().exposure(subject, pair)).?;
    try std.testing.expectEqual(1, remaining.unchecked);
    try std.testing.expectEqual(7, remaining.first);
    try std.testing.expectEqual(7, remaining.last);
}

test "native_certification. a late exposure keeps its first fence witness at capacity" {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, "late", false);
    defer site.close(&fixture);
    const pair = unrelatedPair(3);
    const subject: certification.Subject = .{ .task = @splat(44) };
    const witness: certification.Witness = .{ .issuer = 3, .sequence = 8, .step = 11 };
    try site.fence(pair, witness);
    const max = std.math.maxInt(u64);
    try site.namespace.store.begin();
    try site.owner().putExposure(subject, pair, .{
        .task = subject.task,
        .pair = .of(pair),
        .first = 17,
        .last = 17,
        .uses = max,
        .unchecked = max,
        .inherited = max,
    });
    try site.namespace.commit("test.full-exposure");
    try publishUnchecked(&site, subject.task, pair, 2);
    try site.fence(pair, .{ .issuer = 4, .sequence = 12 });
    const rows = try site.owner().suspects(a);
    defer a.free(rows);
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqual(witness, rows[0].witness);
    try std.testing.expectEqual(max, rows[0].uses);
    try std.testing.expectEqual(max, rows[0].unchecked);
    try std.testing.expectEqual(2, rows[0].first);
    try std.testing.expectEqual(17, rows[0].last);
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

test "native_certification. a failed hold allocation cannot acknowledge a placement retry" {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const target = try identity(&fixture, "held-destination");
    var placed: Placed = undefined;
    var task: [16]u8 = undefined;
    const offered = offered: {
        var source: Site = undefined;
        try source.open(&fixture, "held-source", true);
        defer source.close(&fixture);
        task = try base.complete(&source.service, a, "held", base.text(base.marker));
        try placed.configure(&source, target, task);
        break :offered try offer(&fixture, &source, task, "held.bundle");
    };
    var destination: Site = undefined;
    try destination.open(&fixture, "held-destination", false);
    defer destination.close(&fixture);
    const space = &destination.namespace;
    const prior = try space.sealedHead();
    try space.pending_holds.ensureUnusedCapacity(a, 1);
    try space.staged_holds.ensureUnusedCapacity(a, 1);
    try space.pending_evicts.ensureUnusedCapacity(a, 1);
    try space.staged_evicts.ensureUnusedCapacity(a, 1);
    var fault = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    {
        space.allocator = fault.allocator();
        defer space.allocator = a;
        try std.testing.expectError(error.OutOfMemory, accept(
            &fixture,
            &placed,
            &destination,
            offered,
        ));
    }
    try std.testing.expect(fault.has_induced_failure);
    try std.testing.expectEqual(prior, try space.sealedHead());
    try std.testing.expect(!space.hasHold(task));
    try std.testing.expect(try destination.service.operationLookup(a, "accept") == null);
    try accept(&fixture, &placed, &destination, offered);
    const sealed = try space.sealedHead();
    try std.testing.expect(sealed.head.generation > prior.head.generation);
    try std.testing.expect(space.hasHold(task));
    try accept(&fixture, &placed, &destination, offered);
    try std.testing.expectEqual(sealed, try space.sealedHead());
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

test "native_certification. a placement move carries suspect marks, fences and the hold" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const target = try identity(&fixture, "placed-destination");
    var placed: Placed = undefined;
    var pair: certification.Pair = undefined;
    var task: [16]u8 = undefined;
    const offered = offered: {
        var source: Site = undefined;
        try source.open(&fixture, "placed-source", true);
        defer source.close(&fixture);
        task = try base.complete(&source.service, parent, "moved", base.text(base.marker));
        source.owner().probe.tamper = base.flipMarker;
        try std.testing.expect(try base.drain(&source.service) > 0);
        pair = try base.rewrittenPair(parent, source.owner());
        try std.testing.expect(try source.owner().suspected(.{ .task = task }));
        try placed.configure(&source, target, task);
        break :offered try offer(&fixture, &source, task, "moved.bundle");
    };
    var destination: Site = undefined;
    try destination.open(&fixture, "placed-destination", false);
    defer destination.close(&fixture);
    try accept(&fixture, &placed, &destination, offered);
    const owner = destination.owner();
    try std.testing.expect(try owner.suspected(.{ .task = task }));
    try std.testing.expect(try owner.fenced(pair));
    try std.testing.expect(try Certification.fenced(owner.host, pair));
    try std.testing.expect(owner.holds(task));
}

test "native_certification. a destination's known fence marks an accepted exposure suspect" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const target = try identity(&fixture, "noticed-destination");
    var placed: Placed = undefined;
    var pair: certification.Pair = undefined;
    var task: [16]u8 = undefined;
    const offered = offered: {
        var source: Site = undefined;
        try source.open(&fixture, "noticed-source", false);
        defer source.close(&fixture);
        task = try base.complete(&source.service, parent, "exposed", base.text("plain"));
        pair = try base.rewrittenPair(parent, source.owner());
        try std.testing.expect(!try source.owner().suspected(.{ .task = task }));
        try placed.configure(&source, target, task);
        break :offered try offer(&fixture, &source, task, "exposed.bundle");
    };
    var destination: Site = undefined;
    try destination.open(&fixture, "noticed-destination", false);
    defer destination.close(&fixture);
    try destination.fence(pair, .{ .issuer = 5, .sequence = 9 });
    try accept(&fixture, &placed, &destination, offered);
    const marked = try exposures(parent, &destination, task);
    defer parent.free(marked);
    try std.testing.expectEqual(@as(usize, 1), marked.len);
    try std.testing.expectEqual(@as(u64, 1), marked[0].suspect);
    try std.testing.expectEqual(@as(u64, 9), marked[0].witness.sequence);
    try std.testing.expect(!destination.owner().holds(task));
}

fn reopen(fixture: *Fixture, site: *Site, name: []const u8, config: *const p.Configuration) !void {
    try site.open(fixture, name, false);
    site.service.profile.placement = config;
}

fn noticed(
    a: std.mem.Allocator,
    destination: *Site,
    notice: p.Signed(p.Notice),
) !p.Signed(p.Notice) {
    const answer = try destination.service.placementRequest(a, .{ .notice = notice });
    return native.values.fromJson(p.Signed(p.Notice), a, answer);
}

const Route = struct {
    fixture: *Fixture,
    site: Site,
    current: ?usize,
    peers: [3]p.Peer,
    configs: [3]p.Configuration,

    const names = [3][]const u8{ "home", "away", "third" };

    fn start(self: *Route, fixture: *Fixture) ![16]u8 {
        const a = fixture.arena.allocator();
        self.fixture = fixture;
        self.current = null;
        var namespaces: [3]p.Digest = undefined;
        for (&namespaces, names) |*id, name| id.* = try identity(fixture, name);
        try self.site.open(fixture, names[0], false);
        self.current = 0;
        errdefer self.close();
        const owner = &self.site.service;
        const task = try base.submit(owner, a, "outbound", base.text("carried"));
        const compatible = try owner.placementCompatibility(a, .{ .task = task });
        const resources = try owner.resourceIdentity(a);
        for (namespaces, 0..) |namespace, i| {
            const key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(
                @splat(@intCast(31 + i)),
            );
            self.peers[i] = .{
                .name = names[i],
                .site = .{ .key = key.public_key.bytes, .namespace = namespace },
                .native_build = owner.profile.runtime_identity,
                .compatibility = compatible,
                .resource_binding = resources,
                .disclosure_policy = @splat(33),
                .context = self,
                .disclose = Placed.allow,
            };
            self.configs[i] = .{ .signing_key = key, .peers = &self.peers };
        }
        owner.profile.placement = &self.configs[0];
        return task;
    }

    fn close(self: *Route) void {
        if (self.current == null) return;
        self.site.close(self.fixture);
        const launches = &self.fixture.launches;
        std.debug.assert(launches.count == 1);
        launches.count -= 1;
        expectCleanup(launches.held[launches.count].close());
        self.current = null;
    }

    fn at(self: *Route, index: usize) !*Site {
        if (self.current != index) {
            self.close();
            try reopen(self.fixture, &self.site, names[index], &self.configs[index]);
            self.current = index;
        }
        return &self.site;
    }

    fn propose(self: *Route, from: usize, to: usize, task: [16]u8, leg: u8) !Offered {
        const a = self.fixture.arena.allocator();
        const source = &(try self.at(from)).service;
        const subject: p.Subject = .{ .task = task };
        const cut = try source.placementCut(a, subject);
        _ = try source.placementFreeze(a, subject, names[to], cut, @splat(leg));
        const id = try std.fmt.allocPrint(a, "transfer-{d}", .{leg});
        const bundle = try self.fixture.path(id);
        return .{
            .offer = try source.placementOffer(a, subject, names[to], bundle),
            .bundle = bundle,
        };
    }

    fn move(self: *Route, from: usize, to: usize, task: [16]u8, leg: u8) !void {
        const offered = try self.propose(from, to, task, leg);
        try self.complete(from, to, offered, leg);
    }

    fn moveChild(
        self: *Route,
        from: usize,
        to: usize,
        child: p.Subject,
        leg: u8,
        transfer: u8,
    ) !void {
        const a = self.fixture.arena.allocator();
        const source = &(try self.at(from)).service;
        const compatible = try source.placementCompatibility(a, child);
        const saved = self.peers[to].compatibility;
        self.peers[to].compatibility = compatible;
        defer self.peers[to].compatibility = saved;
        const cut = try source.placementCut(a, child);
        _ = try source.placementFreeze(a, child, names[to], cut, @splat(transfer));
        const name = try std.fmt.allocPrint(a, "child-{d}", .{transfer});
        const bundle = try self.fixture.path(name);
        const offered: Offered = .{
            .offer = try source.placementOffer(a, child, names[to], bundle),
            .bundle = bundle,
        };
        try self.complete(from, to, offered, leg);
    }

    fn receive(
        self: *Route,
        from: usize,
        to: usize,
        packet: Offered,
        leg: u8,
    ) !p.Signed(p.Decision) {
        const a = self.fixture.arena.allocator();
        const receiver = &(try self.at(to)).service;
        const id = try std.fmt.allocPrint(a, "accept-{d}", .{leg});
        const signed = receiver.placementAccept(
            a,
            id,
            names[from],
            packet.offer,
            packet.bundle,
        ) catch |err| {
            std.debug.print("placement {s} to {s}, epoch {d}: {t}\n", .{
                names[from], names[to], leg, err,
            });
            return err;
        };
        try std.testing.expectEqual(.accepted, signed.value.verdict);
        try std.testing.expectEqual(@as(u64, leg), signed.value.epoch);
        const local = (try receiver.placementStatus(a, packet.offer.value.intent.subject)).?;
        try local.requireLocal(self.peers[to].site);
        try std.testing.expectEqual(signed.value.epoch, local.epoch);
        try std.testing.expectEqualDeep(signed, try receiver.placementAccept(
            a,
            id,
            names[from],
            packet.offer,
            packet.bundle,
        ));
        return signed;
    }

    fn complete(self: *Route, from: usize, to: usize, packet: Offered, leg: u8) !void {
        const signed = try self.receive(from, to, packet, leg);
        const source = &(try self.at(from)).service;
        try source.placementApplyDecision(
            self.fixture.arena.allocator(),
            packet.offer.value.intent.subject,
            signed,
        );
    }
};

const PlacementHistory = struct {
    const Outcome = enum { accept, delay, refuse, abort };
    const Restart = enum { frozen, offered, decided, applied };
    const Pending = struct {
        from: usize,
        to: usize,
        epoch: u64,
        offered: p.Signed(p.Offer),
        signed: p.Signed(p.Decision),
        restart: Restart,
    };

    route: *Route,
    subject: p.Subject,
    initial: p.Cut,
    holder: usize = 0,
    epoch: u64 = 0,
    pending: ?Pending = null,

    fn observe(
        self: *PlacementHistory,
        a: std.mem.Allocator,
        index: usize,
        epoch: u64,
        phase: @FieldType(p.Custody, "phase"),
        owner: usize,
    ) !p.Custody {
        const site = try self.route.at(index);
        const service = &site.service;
        const status = try service.placementStatus(a, self.subject) orelse
            return error.MissingCustody;
        try std.testing.expectEqual(phase, status.phase);
        try std.testing.expectEqualDeep(self.route.peers[owner].site, status.owner);
        try std.testing.expectEqual(epoch + @as(u64, @intFromBool(phase == .away)), status.epoch);
        const task = self.subject.task;
        var row = try service.task(a, task);
        defer row.deinit();
        try std.testing.expect(!row.value.terminal());
        try std.testing.expectEqual(epoch, row.value.controller_epoch);
        var expected = self.initial;
        expected.control += epoch;
        try std.testing.expectEqualDeep(expected, try service.placementCut(a, self.subject));
        const authority = try site.owner().budgetAuthority(task);
        try std.testing.expectEqual(phase == .local, authority.local());
        if (phase != .local) try std.testing.expectError(
            error.CustodyNotLocal,
            service.resumeTask(a, "resume-copy", task, row.value.revision),
        );
        return status;
    }

    fn acknowledge(self: *PlacementHistory, a: std.mem.Allocator) !void {
        const sent = self.pending orelse return;
        const before = try self.observe(a, sent.from, sent.epoch, .frozen, sent.from);
        try std.testing.expectEqualDeep(sent.offered, before.offer.?);
        try std.testing.expectEqual(null, before.decision);
        const sender = try self.route.at(sent.from);
        try sender.service.placementApplyDecision(a, self.subject, sent.signed);
        if (sent.restart == .applied) self.route.close();
        const source = try self.route.at(sent.from);
        const head = try source.namespace.sealedHead();
        try source.service.placementApplyDecision(a, self.subject, sent.signed);
        try std.testing.expectEqual(head, try source.namespace.sealedHead());
        const accepted = sent.signed.value.verdict == .accepted;
        const after = try self.observe(
            a,
            sent.from,
            sent.epoch,
            if (accepted) .away else .local,
            if (accepted) sent.to else sent.from,
        );
        try std.testing.expectEqualDeep(sent.signed, after.decision.?);
        self.pending = null;
    }

    fn decide(
        self: *PlacementHistory,
        a: std.mem.Allocator,
        to: usize,
        id: []const u8,
        packet: Offered,
        outcome: Outcome,
        restart: Restart,
    ) !void {
        const from = self.holder;
        const peer = Route.names[from];
        const sent = packet.offer;
        if (self.pending != null and self.pending.?.from == to and outcome != .refuse) {
            const waiting = try self.route.at(to);
            const head = try waiting.namespace.sealedHead();
            try std.testing.expectError(
                error.NonEmptyNamespace,
                waiting.service.placementAccept(a, id, peer, sent, packet.bundle),
            );
            try std.testing.expectEqual(head, try waiting.namespace.sealedHead());
        }
        try self.acknowledge(a);
        const receiver = &(try self.route.at(to)).service;
        const signed = if (outcome == .refuse)
            try receiver.placementRefuse(a, peer, sent, .withdrawn)
        else
            try receiver.placementAccept(a, id, peer, sent, packet.bundle);
        try std.testing.expectEqual(self.epoch + 1, signed.value.epoch);
        try std.testing.expectEqualDeep(sent.value.intent.transfer, signed.value.transfer);
        if (restart == .decided) self.route.close();
        const target = try self.route.at(to);
        const head = try target.namespace.sealedHead();
        const retry = if (outcome == .refuse)
            try target.service.placementAccept(a, id, peer, sent, packet.bundle)
        else
            try target.service.placementRefuse(a, peer, sent, .withdrawn);
        try std.testing.expectEqualDeep(signed, retry);
        try std.testing.expectEqual(head, try target.namespace.sealedHead());
        self.pending = .{
            .from = from,
            .to = to,
            .epoch = self.epoch,
            .offered = sent,
            .signed = signed,
            .restart = restart,
        };
        if (outcome == .refuse) {
            try std.testing.expect(signed.value.verdict == .refused);
            try std.testing.expectEqual(.withdrawn, signed.value.verdict.refused);
        } else {
            try std.testing.expect(signed.value.verdict == .accepted);
            self.holder = to;
            self.epoch += 1;
            const arrived = try self.observe(a, to, self.epoch, .local, to);
            try std.testing.expectEqualDeep(signed, arrived.decision.?);
        }
        if (outcome != .delay) try self.acknowledge(a);
    }

    fn leg(self: *PlacementHistory, tape: *History.Tape, number: u8) !void {
        var frame = std.heap.ArenaAllocator.init(self.route.fixture.parent);
        defer frame.deinit();
        const a = frame.allocator();
        const from = self.holder;
        const path = try tape.choose(8);
        const to = (from + 1 + path % 2) % Route.names.len;
        const restart: Restart = @fromBackingInt(@intCast(path / 2));
        const outcome: Outcome = @fromBackingInt(@intCast(try tape.choose(4)));
        const peer = Route.names[to];
        const transfer: p.Digest = @splat(number);
        const source = &(try self.route.at(from)).service;
        const cut = try source.placementCut(a, self.subject);
        const intent = try source.placementFreeze(a, self.subject, peer, cut, transfer);
        try std.testing.expectEqualDeep(self.subject, intent.subject);
        try std.testing.expectEqualDeep(cut, intent.cut);
        try std.testing.expectEqual(self.epoch, intent.epoch);
        if (restart == .frozen) self.route.close();
        const frozen = try self.observe(a, from, self.epoch, .frozen, from);
        try std.testing.expectEqual(null, frozen.offer);
        const sender = &(try self.route.at(from)).service;
        try std.testing.expectEqualDeep(
            intent,
            try sender.placementFreeze(a, self.subject, peer, cut, transfer),
        );
        if (outcome == .abort) {
            try sender.placementAbortUnsent(a, self.subject, transfer);
            if (restart == .applied) self.route.close();
            const local = try self.observe(a, from, self.epoch, .local, from);
            try std.testing.expectEqual(null, local.intent);
            return;
        }
        const id = try std.fmt.allocPrint(a, "leg-{d}", .{number});
        const bundle = try self.route.fixture.path(id);
        const sent = try sender.placementOffer(a, self.subject, peer, bundle);
        try std.testing.expectEqualDeep(intent, sent.value.intent);
        if (restart == .offered) self.route.close();
        const offered = try self.observe(a, from, self.epoch, .frozen, from);
        try std.testing.expectEqualDeep(sent, offered.offer.?);
        const waiting = &(try self.route.at(from)).service;
        try std.testing.expectError(
            error.InvalidTransfer,
            waiting.placementAbortUnsent(a, self.subject, transfer),
        );
        try std.testing.expectEqualDeep(
            sent,
            try waiting.placementOffer(a, self.subject, peer, bundle),
        );
        try self.decide(a, to, id, .{ .offer = sent, .bundle = bundle }, outcome, restart);
    }
};

fn placementHistory(tape: *History.Tape, legs: u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const subject: p.Subject = .{ .task = task };
    var history: PlacementHistory = .{
        .route = &route,
        .subject = subject,
        .initial = try route.site.service.placementCut(a, subject),
    };
    for (0..legs) |index| try history.leg(tape, @intCast(index + 1));
    try history.acknowledge(a);
    const holder = try route.at(history.holder);
    const archive = try exportTask(&fixture, holder, task, "copy");
    const revision = history.initial.control + history.epoch;
    _ = try holder.service.resumeTask(a, "resume-holder", task, revision);
    try base.finish(&holder.service, fixture.parent, task);
    var output = (try holder.service.applicationValue(a, task, .result)) orelse
        return error.MissingResult;
    defer output.deinit();
    const parsed = try native.json.parse(a, output.bytes, .{});
    defer parsed.deinit();
    const result = try native.values.fromJson(base.Types.Output, a, parsed.value);
    try std.testing.expectEqualStrings("carried", result.bytes);
    route.close();
    var copy: Site = undefined;
    try copy.open(&fixture, "offline", false);
    defer copy.close(&fixture);
    try importTask(&fixture, &copy, archive);
    try std.testing.expect(!(try copy.owner().budgetAuthority(task)).local());
    try std.testing.expectError(
        error.CustodyNotLocal,
        copy.service.resumeTask(a, "resume-copy", task, revision + 1),
    );
}

test "native_certification. terminal cancellation binds its first effective receipt across moves" {
    try terminalCancelHistory(true);
    try terminalCancelHistory(false);
}

fn terminalCancelHistory(historical: bool) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const site = try route.at(0);
    const home = &site.service;
    var builder = @import("horos").source.Builder.init(a);
    defer builder.deinit();
    const unit = try builder.scalar(void);
    const entry = try builder.declare(&.{unit}, unit, &.{}, &.{});
    try builder.define(entry, try builder.pure(try builder.constant(void, {})));
    const document = try native.source_records.encode(a, builder.module(entry, unit));
    var diagnostic: native.program_construction.Diagnostic = .{};
    const built = try home.workspaceBuild(a, "build", task, document, &diagnostic);
    const started = try home.workspaceStart(a, "start", task, built.receipt.workspace.?, &.{}, .{});
    const child: p.Subject = .{ .task = task, .work = started.receipt.workspace.? };
    const work = (try home.workspaceWork(a, task, child.work.?)).value;
    try std.testing.expectEqual(.completed, work.outcome_kind);
    try base.finish(home, fixture.parent, task);
    try std.testing.expectEqual(.completed, (try home.task(a, task)).value.outcome_kind);
    try std.testing.expect(try home.associatedWorkDisposed(a, task));
    const first = if (historical) try home.requestCancel(a, "first", task, "A") else null;
    try std.testing.expect((try home.task(a, task)).value.cancellation == null);
    route.peers[1].compatibility = try home.placementCompatibility(a, child);
    const cut = try home.placementCut(a, child);
    _ = try home.placementFreeze(a, child, "away", cut, @splat(25));
    try std.testing.expect(!try home.associatedWorkDisposed(a, task));
    const initial = first orelse try home.requestCancel(a, "first", task, "A");
    const second = try home.requestCancel(a, "second", task, "B");
    const reason = if (historical) "B" else "A";
    try std.testing.expectEqualStrings(reason, (try home.task(a, task)).value.cancellation.?.bytes);
    try home.placementAbortUnsent(a, child, @splat(25));
    try std.testing.expect(try home.associatedWorkDisposed(a, task));
    _ = try home.requestCancel(a, "third", task, "C");
    const bundle = try exportTask(&fixture, site, task, "thawed.bundle");
    const next = try home.placementCut(a, child);
    _ = try home.placementFreeze(a, child, "away", next, @splat(26));
    try home.placementAbortUnsent(a, child, @splat(26));
    route.close();
    var copy: Site = undefined;
    try copy.open(&fixture, "offline", false);
    defer copy.close(&fixture);
    try importTask(&fixture, &copy, bundle);
    const restored = &copy.service;
    for ([_]native.tasks.Admission{ initial, second }, [_][]const u8{ "A", "B" }) |prior, text| {
        const id = prior.receipt.client_operation_id.bytes;
        const replay = try restored.requestCancel(a, id, task, text);
        try std.testing.expect(replay.replayed);
        try std.testing.expectEqual(.cancellation_requested, prior.receipt.disposition);
        const lookup = (try restored.operationLookup(a, id)).?;
        try std.testing.expectEqualDeep(prior.receipt, lookup.value);
        try std.testing.expectEqualDeep(prior.receipt, replay.receipt);
        try std.testing.expectError(
            error.OperationConflict,
            restored.requestCancel(a, id, task, "C"),
        );
    }
    const saved = (try restored.task(a, task)).value;
    try std.testing.expectEqual(.completed, saved.outcome_kind);
    try std.testing.expectEqualStrings(reason, saved.cancellation.?.bytes);
    _ = try exportTask(&fixture, &copy, task, "restored.bundle");
}

test "native_certification. generated placement histories preserve execution custody" {
    try History.check(placementHistory, .placement, 3, &.{44675});
}

fn failOffer(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
    if (std.mem.eql(u8, transition, "placement.offer")) return error.OutOfMemory;
}

fn interruptOffer(route: *Route, subject: p.Subject, path: []const u8) !void {
    const a = route.fixture.arena.allocator();
    route.site.namespace.store.observe_transition = failOffer;
    defer route.site.namespace.store.observe_transition = null;
    try std.testing.expectError(
        error.OutOfMemory,
        route.site.service.placementOffer(a, subject, "away", path),
    );
}

fn interruptedOutgoing(foreign: bool) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const io = std.testing.io;
    var route: Route = undefined;
    const subject: p.Subject = .{ .task = try route.start(&fixture) };
    defer route.close();
    const spool = try fixture.path("spool");
    const dir = fixture.temporary.dir;
    try dir.createDir(io, "spool", .fromMode(0o700));
    route.configs[0].transport_directory = spool;
    const transfer: p.Digest = @splat(19);
    const name = try std.fmt.allocPrint(a, "spool/outgoing-{s}.par", .{
        std.fmt.bytesToHex(transfer, .lower),
    });
    const path = try fixture.path(name);
    const source = &route.site.service;
    const cut = try source.placementCut(a, subject);
    _ = try source.placementFreeze(a, subject, "away", cut, transfer);
    try interruptOffer(&route, subject, path);
    route.close();
    const temporary = "spool/.protean-archive-0123456789abcdef0123456789abcdef";
    const other = "spool/.protean-archive-00000000000000000000000000000000";
    try dir.writeFile(io, .{ .sub_path = other, .data = "another export" });
    if (!foreign) try dir.hardLink(name, dir, temporary, io, .{});
    const retry = &(try route.at(0)).service;
    try retry.recoverPlacementFiles(a);
    try dir.access(io, name, .{});
    try std.testing.expectEqual(null, (try retry.placementStatus(a, subject)).?.offer);
    const offered = try retry.placementOffer(a, subject, "away", path);
    const signed = try route.receive(0, 1, .{ .offer = offered, .bundle = path }, 1);
    const sender = &(try route.at(0)).service;
    if (foreign) {
        const extra = "spool/unrelated";
        try dir.hardLink(name, dir, extra, io, .{});
        try std.testing.expectError(
            error.UnsafeStatePath,
            sender.placementApplyDecision(a, subject, signed),
        );
        try dir.access(io, name, .{});
        try dir.deleteFile(io, extra);
    } else try sender.placementApplyDecision(a, subject, signed);
    route.close();
    const recovered = &(try route.at(0)).service;
    try recovered.recoverPlacementFiles(a);
    const status = (try recovered.placementStatus(a, subject)).?;
    try std.testing.expectEqualDeep(signed, status.decision.?);
    try std.testing.expectError(error.FileNotFound, dir.access(io, name, .{}));
    try std.testing.expectError(error.FileNotFound, dir.access(io, temporary, .{}));
    try dir.access(io, other, .{});
}

test "native_certification. interrupted outgoing publication retires both names after retry" {
    try interruptedOutgoing(false);
}

test "native_certification. outgoing retirement refuses an unrelated hard link" {
    try interruptedOutgoing(true);
}

fn earnedAway(site: *Site, task: [16]u8) !certification.Ledger {
    const owner = site.owner();
    owner.frozen = std.time.ns_per_s;
    const selection = try owner.adaptive(.{ .task = task }, any_pair, 1, owner.now());
    try std.testing.expectEqual(null, selection);
    owner.frozen = owner.now() + std.time.ns_per_s;
    const balance = try owner.freezeBalance(task);
    try std.testing.expect(balance.earned > 0);
    return balance;
}

fn expectOutboundAcceptance(
    home: *Site,
    a: std.mem.Allocator,
    task: [16]u8,
    signed: p.Signed(p.Decision),
    requested: bool,
) !void {
    const id = signed.value.transfer;
    const bytes = try home.namespace.store.recordBytes(a, "placement_move", id, task);
    var move = try Wire.decodeOwned(p.Move, a, bytes orelse return error.MissingMove);
    defer move.deinit();
    try std.testing.expect(!move.value.cancelled);
    try std.testing.expectEqual(requested, move.value.withdraw_requested);
    try std.testing.expectEqualDeep(signed, move.value.decision orelse return error.LostDecision);
}

fn queueDeparture(route: *Route, task: [16]u8) !p.Digest {
    const fixture = route.fixture;
    const a = fixture.arena.allocator();
    const spool = try fixture.path("outgoing");
    try std.Io.Dir.cwd().createDir(std.testing.io, spool, .fromMode(0o700));
    route.configs[0].transport_directory = spool;
    route.peers[1].channel = .{ .argv = &.{"peer"}, .remote_name = "home" };
    const source = &(try route.at(0)).service;
    const operation = "queued-outbound";
    const transfer = p.operationId(route.peers[0].site, task, operation, .move);
    const reply = try source.workspaceCommand(a, "move-controller", task, .{ .placement = .{
        .move = .{
            .operation = .{ .bytes = operation },
            .subject = .{ .controller = .{} },
            .site = .{ .bytes = "away" },
            .custody_epoch = 0,
        },
    } });
    try std.testing.expectEqual(.observed, reply.disposition);
    return transfer;
}

fn unsentOutgoing(action: enum { abort, withdraw, foreign }) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const io = std.testing.io;
    const dir = fixture.temporary.dir;
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const transfer: p.Digest = if (action == .withdraw) try queueDeparture(&route, task) else blk: {
        try dir.createDir(io, "outgoing", .fromMode(0o700));
        route.configs[0].transport_directory = try fixture.path("outgoing");
        break :blk @splat(19);
    };
    const subject: p.Subject = .{ .task = task };
    const source = &route.site.service;
    const cut = try source.placementCut(a, subject);
    _ = try source.placementFreeze(a, subject, "away", cut, transfer);
    const name = try std.fmt.allocPrint(a, "outgoing/outgoing-{s}.par", .{
        std.fmt.bytesToHex(transfer, .lower),
    });
    const temporary = "outgoing/.protean-archive-0123456789abcdef0123456789abcdef";
    const other = "outgoing/.protean-archive-00000000000000000000000000000000";
    const external = std.fs.path.basename(name);
    try dir.writeFile(io, .{ .sub_path = other, .data = "another export" });
    try interruptOffer(&route, subject, try fixture.path(external));
    if (action == .foreign) {
        try dir.writeFile(io, .{
            .sub_path = name,
            .data = "unrelated",
            .flags = .{ .permissions = .fromMode(0o600) },
        });
    } else {
        try interruptOffer(&route, subject, try fixture.path(name));
        try dir.access(io, name, .{});
        if (action == .abort) try dir.hardLink(name, dir, temporary, io, .{});
    }
    if (action == .withdraw)
        try source.placementWithdraw(a, task, transfer)
    else
        try source.placementAbortUnsent(a, subject, transfer);
    if (action != .foreign)
        try std.testing.expectError(error.FileNotFound, dir.access(io, name, .{}));
    try std.testing.expectError(error.FileNotFound, dir.access(io, temporary, .{}));
    route.close();
    const reopened = &(try route.at(0)).service;
    try reopened.recoverPlacementFiles(a);
    const local = (try reopened.placementStatus(a, subject)).?;
    try local.requireLocal(route.peers[0].site);
    try std.testing.expectEqual(null, local.intent);
    if (action == .foreign) {
        const contents = try dir.readFileAlloc(io, name, a, .limited(32));
        try std.testing.expectEqualStrings("unrelated", contents);
    } else try std.testing.expectError(error.FileNotFound, dir.access(io, name, .{}));
    try std.testing.expectError(error.FileNotFound, dir.access(io, temporary, .{}));
    try dir.access(io, other, .{});
    try dir.access(io, external, .{});
}

test "native_certification. aborting an unsent offer retires both outgoing names" {
    try unsentOutgoing(.abort);
}

test "native_certification. withdrawing a frozen move retires its unsent archive" {
    try unsentOutgoing(.withdraw);
}

test "native_certification. unsent abort preserves unrelated bytes at the outgoing name" {
    try unsentOutgoing(.foreign);
}

fn queuedDeparture(route: *Route, task: [16]u8) !p.Signed(p.Decision) {
    const fixture = route.fixture;
    const a = fixture.arena.allocator();
    const transfer = try queueDeparture(route, task);
    const source = &(try route.at(0)).service;
    const subject = p.Subject{ .task = task };
    const cut = try source.placementCut(a, subject);
    const head = source.namespace.store.head;
    try std.testing.expectError(
        error.OperationConflict,
        source.placementFreeze(a, subject, "third", cut, transfer),
    );
    try std.testing.expectEqual(head, source.namespace.store.head);
    _ = try source.placementFreeze(a, subject, "away", cut, transfer);
    const bundle = try fixture.path("queued-bundle");
    const offered = try source.placementOffer(a, subject, "away", bundle);
    const accepted = try route.receive(0, 1, .{ .offer = offered, .bundle = bundle }, 1);
    const departed = try route.at(0);
    try departed.service.placementApplyDecision(a, subject, accepted);
    return accepted;
}

test "native_certification. a queued controller move stays accepted on return" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const accepted = try queuedDeparture(&route, task);
    const transfer = accepted.value.transfer;
    const departed = try route.at(0);
    try departed.service.placementWithdraw(a, task, transfer);
    try expectOutboundAcceptance(departed, a, task, accepted, true);
    try route.move(1, 0, task, 2);
    const home = try route.at(0);
    try expectOutboundAcceptance(home, a, task, accepted, true);
    try home.service.placementWithdraw(a, task, transfer);
    try expectOutboundAcceptance(home, a, task, accepted, true);
    try route.move(0, 2, task, 3);
}

test "native_certification. an onward proof preserves the queued departure and return" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const accepted = try queuedDeparture(&route, task);
    const onward = try route.propose(1, 2, task, 2);
    try route.complete(1, 2, onward, 2);
    const subject = p.Subject{ .task = task };
    const away = &(try route.at(1)).service;
    const next = (try away.placementStatus(a, subject)).?.decision.?;
    const home = try route.at(0);
    try home.service.placementFollowController(a, "away", "third", onward.offer, next);
    route.close();
    const reopened = try route.at(0);
    const learned = (try reopened.service.placementStatus(a, subject)).?;
    try std.testing.expectEqualDeep(next, learned.decision.?);
    try reopened.service.placementWithdraw(a, task, accepted.value.transfer);
    try expectOutboundAcceptance(reopened, a, task, accepted, false);
    try route.move(2, 0, task, 3);
    try expectOutboundAcceptance(try route.at(0), a, task, accepted, false);
    try route.move(0, 1, task, 4);
}

test "native_certification. a returned task finishes at home and carries its exposure onward" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const pair = try base.rewrittenPair(a, (try route.at(0)).owner());
    try route.move(0, 1, task, 1);
    const witness: certification.Witness = .{ .issuer = 5, .sequence = 7 };
    const departed = try route.at(0);
    try departed.fence(pair, witness);
    const notice = try departed.service.placementNotice(a);
    const away = try route.at(1);
    _ = try noticed(a, away, notice);
    const sent = try exposures(a, away, task);
    try std.testing.expectEqual(1, sent.len);
    try std.testing.expect(sent[0].unchecked > 0 and sent[0].suspect == 1);
    const balance = try earnedAway(away, task);
    try route.move(1, 0, task, 2);
    const home = try route.at(0);
    try std.testing.expectEqual(balance, try home.owner().ledger(task));
    try expectInherited(a, sent, home, task);
    var returned = try home.service.task(a, task);
    defer returned.deinit();
    try std.testing.expect(!returned.value.terminal());
    _ = try home.service.resumeTask(a, "resume-return", task, returned.value.revision);
    try base.finish(&home.service, parent, task);
    var finished = try home.service.task(a, task);
    defer finished.deinit();
    try std.testing.expectEqual(.completed, finished.value.outcome_kind);
    try std.testing.expect(finished.value.execution_revision > returned.value.execution_revision);
    const closed = try home.owner().ledger(task);
    try route.move(0, 2, task, 3);
    const third = try route.at(2);
    try std.testing.expectEqual(closed, try third.owner().ledger(task));
    try expectInherited(a, sent, third, task);
    try std.testing.expectEqual(witness, (try third.owner().pairState(pair)).witness);
    try std.testing.expect(try third.owner().fenced(pair));
    try std.testing.expect(try Certification.fenced(third.owner().host, pair));
}

test "native_certification. rejected returns preserve the departure until a later site returns it" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const subject: p.Subject = .{ .task = task };
    try route.move(0, 1, task, 1);
    try route.move(1, 2, task, 2);
    const returning = try route.propose(2, 0, task, 3);
    const home = try route.at(0);
    const before = (try home.service.placementStatus(a, subject)).?;
    try std.testing.expectEqual(.away, before.phase);
    try std.testing.expectEqual(.accepted, before.decision.?.value.verdict);
    try std.testing.expectEqual(1, before.epoch);
    const head = try home.namespace.sealedHead();
    var original = try home.service.task(a, task);
    defer original.deinit();
    const exposure = try exposures(a, home, task);
    try std.testing.expectEqual(1, exposure.len);
    const Change = enum { stale_epoch, wrong_cut };
    for ([_]Change{ .stale_epoch, .wrong_cut }) |change| {
        var changed = returning.offer.value;
        const rejection = switch (change) {
            .stale_epoch => blk: {
                changed.intent.epoch = 0;
                break :blk error.NonEmptyNamespace;
            },
            .wrong_cut => blk: {
                changed.intent.cut.control += 1;
                break :blk error.InvalidTransfer;
            },
        };
        const signed = try p.sign(p.Offer, a, route.configs[2].signing_key, changed);
        try std.testing.expectError(rejection, home.service.placementAccept(
            a,
            "accept-3",
            Route.names[2],
            signed,
            returning.bundle,
        ));
        try std.testing.expectEqual(head, try home.namespace.sealedHead());
        const custody = (try home.service.placementStatus(a, subject)).?;
        try std.testing.expectEqualDeep(before, custody);
        var kept = try home.service.task(a, task);
        defer kept.deinit();
        try std.testing.expectEqualDeep(original.value, kept.value);
        try std.testing.expectEqualDeep(exposure, try exposures(a, home, task));
    }
    try route.complete(2, 0, returning, 3);
}

fn submitFixed(site: *Site, a: std.mem.Allocator, comptime byte: u8) ![16]u8 {
    const io = site.service.io;
    var table = io.vtable.*;
    table.randomSecure = struct {
        fn taskId(_: ?*anyopaque, buffer: []u8) std.Io.RandomSecureError!void {
            if (buffer.len != 16) return std.testing.io.randomSecure(buffer);
            @memset(buffer, byte);
        }
    }.taskId;
    site.service.io.vtable = &table;
    defer site.service.io = io;
    return base.submit(&site.service, a, "local", base.text("local"));
}

fn refuseOccupied(comptime occupant: u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const target = try identity(&fixture, "destination");
    var placed: Placed = undefined;
    const offered = offered: {
        var source: Site = undefined;
        try source.open(&fixture, "source", false);
        defer source.close(&fixture);
        const incoming = try submitFixed(&source, a, 1);
        try placed.configure(&source, target, incoming);
        break :offered try offer(&fixture, &source, incoming, "incoming.bundle");
    };
    var destination: Site = undefined;
    try destination.open(&fixture, "destination", false);
    defer destination.close(&fixture);
    destination.service.profile.placement = &placed.destination_config;
    const existing = try submitFixed(&destination, a, occupant);
    try destination.service.park(a);
    const subject: p.Subject = .{ .task = existing };
    const before = (try destination.service.placementStatus(a, subject)).?;
    try before.requireLocal(placed.destination_peers[0].site);
    const head = destination.namespace.store.head;
    try std.testing.expectError(error.NonEmptyNamespace, accept(
        &fixture,
        &placed,
        &destination,
        offered,
    ));
    try std.testing.expectEqual(head, destination.namespace.store.head);
    const after = (try destination.service.placementStatus(a, subject)).?;
    try std.testing.expectEqualDeep(before, after);
}

test "native_certification. placement refuses a different task or the same task still local" {
    try refuseOccupied(2);
    try refuseOccupied(1);
}

test "native_certification. a return is refused while the outbound decision is pending" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const subject: p.Subject = .{ .task = task };
    const outbound = try route.propose(0, 1, task, 1);
    _ = try route.receive(0, 1, outbound, 1);
    const returning = try route.propose(1, 0, task, 2);
    const home = try route.at(0);
    const prior = (try home.service.placementStatus(a, subject)).?;
    try std.testing.expectEqual(.frozen, prior.phase);
    try std.testing.expectEqual(null, prior.decision);
    const head = home.namespace.store.head;
    try std.testing.expectError(error.NonEmptyNamespace, home.service.placementAccept(
        a,
        "return",
        Route.names[1],
        returning.offer,
        returning.bundle,
    ));
    try std.testing.expectEqual(head, home.namespace.store.head);
    try std.testing.expectEqualDeep(prior, (try home.service.placementStatus(a, subject)).?);
}

test "native_certification. a returning controller is refused while home keeps a child" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const subject: p.Subject = .{ .task = task };
    const child = try startHomeChild(&route, task);
    try route.move(0, 1, task, 1);
    const returning = try route.propose(1, 0, task, 2);
    const home = try route.at(0);
    const kept = (try home.service.workspaceWork(a, task, child.work.?)).value;
    const custody = (try home.service.placementStatus(a, child)).?;
    try std.testing.expectEqual(.local, custody.phase);
    try custody.requireLocal(route.peers[0].site);
    const prior = (try home.service.placementStatus(a, subject)).?;
    try std.testing.expectEqual(.away, prior.phase);
    const head = home.namespace.store.head;
    try std.testing.expectError(error.ChildCustodyRetained, home.service.placementAccept(
        a,
        "return",
        Route.names[1],
        returning.offer,
        returning.bundle,
    ));
    try std.testing.expectEqual(head, home.namespace.store.head);
    try std.testing.expectEqualDeep(prior, (try home.service.placementStatus(a, subject)).?);
    try std.testing.expectEqualDeep(
        kept,
        (try home.service.workspaceWork(a, task, child.work.?)).value,
    );
    try route.moveChild(0, 2, child, 1, 3);
    const decision = try route.receive(1, 0, returning, 2);
    try inspectReturnedChild(&route, child, returning.offer, decision);
}

fn inspectReturnedChild(
    route: *Route,
    child: p.Subject,
    returning: p.Signed(p.Offer),
    decision: p.Signed(p.Decision),
) !void {
    const a = route.fixture.arena.allocator();
    const executor = &(try route.at(2)).service;
    try executor.placementFollowController(a, "away", "home", returning, decision);
    const home = &(try route.at(0)).service;
    const support = @import("workspace_test_support.zig");
    const command = try home.placementControl(a, "returned-inspect", child.task, .{
        .inspect = .{ .work = try support.workspaceRef(a, .work, child.work.?) },
    });
    var control = try Wire.decodeOwned(p.Signed(p.Control), a, command);
    defer control.deinit();
    try std.testing.expectEqualDeep(route.peers[2].site, control.value.value.executor);
    try std.testing.expectEqual(1, control.value.value.custody_epoch);
    const remote = &(try route.at(2)).service;
    const response = try remote.placementExecuteControl(a, "home", control.value);
    var report = try Wire.decodeOwned(p.Signed(p.Report), a, response);
    defer report.deinit();
    try p.matchReport(a, control.value.value, &.{}, report.value);
    const controller = &(try route.at(0)).service;
    const id = p.controlId(control.value.value);
    try controller.placementApplyReport(a, child.task, id, report.value);
}

test "native_certification. returning controllers preserve home child replies across reopen" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const child = try startYieldingChild(&route, task, true);
    try route.move(0, 1, task, 1);
    const source = &(try route.at(0)).service;
    const work = (try source.workspaceWork(a, task, child.work.?)).value;
    const support = @import("workspace_test_support.zig");
    const command: Wire.workspace.Command = .{ .work = .{ .park = .{
        .work = try support.workspaceRef(a, .work, work.id),
        .execution_revision = work.execution_revision,
        .control_revision = work.control_revision,
    } } };
    const id = "home-park";
    const original = try source.workspaceCommand(a, id, task, command);
    try std.testing.expectEqual(.observed, original.disposition);
    const admitted = (try source.operationLookup(a, id)).?.value;
    const expected = try source.workspaceCommand(a, id, task, command);
    const returning = try route.propose(1, 0, task, 2);
    try route.moveChild(0, 2, child, 1, 3);
    _ = try route.receive(1, 0, returning, 2);
    route.close();
    const home = try route.at(0);
    const service = &home.service;
    const head = home.namespace.store.head;
    const current = (try service.workspaceWork(a, task, work.id)).value;
    try std.testing.expectEqual(work.control_revision, current.control_revision);
    try std.testing.expectEqualDeep(admitted, (try service.operationLookup(a, id)).?.value);
    try std.testing.expectEqualDeep(expected, try service.workspaceCommand(a, id, task, command));
    try std.testing.expectError(error.OperationConflict, service.workspaceControl(
        a,
        id,
        task,
        work.id,
        work.execution_revision,
        work.control_revision,
        .advance,
    ));
    try std.testing.expectError(error.CustodyNotLocal, service.workspaceControl(
        a,
        "fresh-park",
        task,
        work.id,
        work.execution_revision,
        work.control_revision,
        .park,
    ));
    try std.testing.expectEqual(head, home.namespace.store.head);
    _ = try service.exportCheckpoint(a, task, try fixture.path("returned-controller"));
    const db = &home.namespace.store;
    try db.database.exec(
        "DELETE FROM dependencies WHERE parent IN (SELECT receipt FROM returned_receipts)",
    );
    try std.testing.expect(try db.database.changes() > 0);
    try std.testing.expectError(
        error.CorruptState,
        db.auditRetention(service.handlers, service.application.image_identity),
    );
    try std.testing.expect(db.fenced);
}

fn subscribeAfter(
    client: *native.client.Client(base.Types),
    a: std.mem.Allocator,
    task_id: []const u8,
    after: u64,
) ![]const u8 {
    const json = native.json;
    var params = json.object();
    try json.put(a, &params, "task_id", json.string(task_id));
    try json.put(a, &params, "after_seq", json.string(try std.fmt.allocPrint(a, "{d}", .{after})));
    const reply = try client.call(a, .@"task.subscribe", params);
    return reply.object.get("subscription_id").?.string;
}

fn expectNotificationRetry(
    client: *native.client.Client(base.Types),
    a: std.mem.Allocator,
) !void {
    var preview = client.*;
    var measure = std.testing.FailingAllocator.init(a, .{});
    _ = (try preview.notification(measure.allocator())) orelse return error.MissingNotification;
    var fault = std.testing.FailingAllocator.init(a, .{ .fail_index = measure.alloc_index - 1 });
    const before = client.subscriptions;
    try std.testing.expectError(error.OutOfMemory, client.notification(fault.allocator()));
    try std.testing.expectEqualDeep(before, client.subscriptions);
}

fn expectSubscribedEvent(
    client: *native.client.Client(base.Types),
    a: std.mem.Allocator,
    id: []const u8,
    seq: u64,
    kind: []const u8,
) !void {
    const notice = (try client.notification(a)) orelse return error.MissingEvent;
    try std.testing.expectEqualStrings("task.event", notice.object.get("method").?.string);
    const params = notice.object.get("params").?.object;
    try std.testing.expectEqualStrings(id, params.get("subscription_id").?.string);
    const event = params.get("event").?.object;
    try std.testing.expectEqual(seq, try native.json.decimal(u64, event.get("seq").?));
    try std.testing.expectEqualStrings(kind, event.get("type").?.string);
}

test "native_certification. controller return expires divergent subscriptions" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const child = try startYieldingChild(&route, task, true);
    try route.move(0, 1, task, 1);
    const source = &(try route.at(0)).service;
    const cut = (try source.task(a, task)).value.event_high;
    for ([_][]const u8{ "park-one", "park-two", "park-three" }) |operation| {
        const work = (try source.workspaceWork(a, task, child.work.?)).value;
        _ = try source.workspaceControl(
            a,
            operation,
            task,
            work.id,
            work.execution_revision,
            work.control_revision,
            .park,
        );
    }
    const returning = try route.propose(1, 0, task, 2);
    try route.moveChild(0, 2, child, 1, 3);
    const home = &(try route.at(0)).service;
    var client: native.client.Client(base.Types) = .{ .service = home };
    const hex = std.fmt.bytesToHex(task, .lower);
    const advanced = try subscribeAfter(&client, a, &hex, cut);
    try expectNotificationRetry(&client, a);
    try expectSubscribedEvent(&client, a, advanced, cut + 1, "workspace");
    const ids = [_][]const u8{
        advanced,
        try subscribeAfter(&client, a, &hex, cut + 2),
        try subscribeAfter(&client, a, &hex, cut + 3),
    };
    _ = try route.receive(1, 0, returning, 2);
    const current = (try home.task(a, task)).value;
    try std.testing.expectEqual(cut + 2, current.event_high);
    try expectNotificationRetry(&client, a);
    var closed: [ids.len]bool = @splat(false);
    for (ids) |_| {
        const notice = (try client.notification(a)) orelse return error.MissingClosure;
        const method = notice.object.get("method").?.string;
        try std.testing.expectEqualStrings("subscription.closed", method);
        const params = notice.object.get("params").?.object;
        try std.testing.expectEqualStrings("CursorExpired", params.get("reason").?.string);
        try std.testing.expectEqualStrings(&hex, params.get("task_id").?.string);
        const first = try native.json.decimal(u64, params.get("earliest_available_seq").?);
        const last = try native.json.decimal(u64, params.get("high_water_seq").?);
        try std.testing.expectEqual(current.event_floor, first);
        try std.testing.expectEqual(current.event_high, last);
        const id = params.get("subscription_id").?.string;
        for (ids, 0..) |expected, i| {
            if (!std.mem.eql(u8, expected, id)) continue;
            try std.testing.expect(!closed[i]);
            closed[i] = true;
            break;
        } else return error.UnknownSubscription;
    }
    try std.testing.expect(try client.notification(a) == null);
    const fresh = try subscribeAfter(&client, a, &hex, cut);
    try expectSubscribedEvent(&client, a, fresh, cut + 1, "imported");
    try expectSubscribedEvent(&client, a, fresh, cut + 2, "imported");
    try std.testing.expect(try client.notification(a) == null);
}

test "native_certification. conflicting admissions leave the departed task intact" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const child = try startYieldingChild(&route, task, true);
    try route.move(0, 1, task, 1);
    const source = &(try route.at(0)).service;
    const work = (try source.workspaceWork(a, task, child.work.?)).value;
    const id = "same-operation";
    const local = try source.workspaceControl(
        a,
        id,
        task,
        work.id,
        work.execution_revision,
        work.control_revision,
        .park,
    );
    try route.moveChild(0, 2, child, 1, 3);
    const away = &(try route.at(1)).service;
    const remote = try away.workspaceStart(a, id, task, work.program, &.{}, .{});
    const returning = try route.propose(1, 0, task, 2);
    const home = try route.at(0);
    try std.testing.expect(!try home.namespace.store.hasReturnedReceipts());
    const head = home.namespace.store.head;
    try std.testing.expectError(error.OperationConflict, home.service.placementAccept(
        a,
        "return",
        Route.names[1],
        returning.offer,
        returning.bundle,
    ));
    try std.testing.expectEqual(head, home.namespace.store.head);
    try std.testing.expect(!try home.namespace.store.hasReturnedReceipts());
    const saved = (try home.service.operationLookup(a, id)).?.value;
    try std.testing.expectEqualDeep(local.receipt, saved);
    const original = &(try route.at(1)).service;
    try std.testing.expectEqualDeep(remote.receipt, (try original.operationLookup(a, id)).?.value);
}

test "native_certification. a returning controller reports the active home child" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const child = try startYieldingChild(&route, task, true);
    try route.move(0, 1, task, 1);
    const returning = try route.propose(1, 0, task, 2);
    const home = try route.at(0);
    const service = &home.service;
    const work = (try service.workspaceWork(a, task, child.work.?)).value;
    _ = try service.workspaceControl(
        a,
        "advance",
        task,
        work.id,
        work.execution_revision,
        work.control_revision,
        .advance,
    );
    try std.testing.expect(service.residents.active != null or service.residents.count != 0);
    const kept = (try service.workspaceWork(a, task, work.id)).value;
    const head = home.namespace.store.head;
    try std.testing.expectError(error.ChildCustodyRetained, service.placementAccept(
        a,
        "return",
        Route.names[1],
        returning.offer,
        returning.bundle,
    ));
    try std.testing.expectEqual(head, home.namespace.store.head);
    try std.testing.expectEqualDeep(kept, (try service.workspaceWork(a, task, work.id)).value);
}

test "native_certification. a returning controller is refused while home keeps a finished child" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const child = try startHomeChild(&route, task);
    const home = try route.at(0);
    const started = (try home.service.workspaceWork(a, task, child.work.?)).value;
    _ = try home.service.workspaceControl(
        a,
        "finish-home-child",
        task,
        child.work.?,
        started.execution_revision,
        started.control_revision,
        .{ .cancel = .{ .bytes = "Finish the home child" } },
    );
    const finished = (try home.service.workspaceWork(a, task, child.work.?)).value;
    try std.testing.expect(finished.terminal());
    const compatible = try home.service.placementCompatibility(a, .{ .task = task });
    for (&route.peers) |*peer| peer.compatibility = compatible;
    try route.move(0, 1, task, 1);
    const returning = try route.propose(1, 0, task, 2);
    const departed = try route.at(0);
    const head = departed.namespace.store.head;
    try std.testing.expectError(error.ChildCustodyRetained, departed.service.placementAccept(
        a,
        "return",
        Route.names[1],
        returning.offer,
        returning.bundle,
    ));
    try std.testing.expectEqual(head, departed.namespace.store.head);
}

fn startHomeChild(route: *Route, task: [16]u8) !p.Subject {
    return startYieldingChild(route, task, false);
}

fn startYieldingChild(route: *Route, task: [16]u8, yielding: bool) !p.Subject {
    const a = route.fixture.arena.allocator();
    const home = &(try route.at(0)).service;
    const program = try base.workspaceQuestion(home, a, task, yielding);
    const started = try home.workspaceStart(a, "home-child", task, program, &.{}, .{});
    const child: p.Subject = .{ .task = task, .work = started.receipt.workspace.? };
    const work = (try home.workspaceWork(a, task, child.work.?)).value;
    try std.testing.expect(!work.terminal());
    const compatible = try home.placementCompatibility(a, .{ .task = task });
    for (&route.peers) |*peer| peer.compatibility = compatible;
    return child;
}

test "native_certification. a later source fence reaches a moved subject through a notice" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const target = try identity(&fixture, "notice-destination");
    var placed: Placed = undefined;
    var task: [16]u8 = undefined;
    const offered = offered: {
        var source: Site = undefined;
        try source.open(&fixture, "notice-source", false);
        defer source.close(&fixture);
        task = try base.complete(&source.service, parent, "moved", base.text(base.marker));
        try placed.configure(&source, target, task);
        break :offered try offer(&fixture, &source, task, "notice.bundle");
    };
    {
        var destination: Site = undefined;
        try destination.open(&fixture, "notice-destination", false);
        defer destination.close(&fixture);
        try accept(&fixture, &placed, &destination, offered);
        try std.testing.expect(!try destination.owner().suspected(.{ .task = task }));
    }
    var pair: certification.Pair = undefined;
    var witness: certification.Witness = undefined;
    const notice = notice: {
        var source: Site = undefined;
        try reopen(&fixture, &source, "notice-source", &placed.source_config);
        defer source.close(&fixture);
        source.owner().probe.tamper = base.flipMarker;
        try std.testing.expect(try base.drain(&source.service) > 0);
        pair = try base.rewrittenPair(parent, source.owner());
        witness = (try source.owner().pairState(pair)).witness;
        const departed = try source.owner().fences(parent);
        defer parent.free(departed);
        try std.testing.expectEqual(@as(usize, 1), departed.len);
        try std.testing.expect(try Certification.fenced(source.owner().host, pair));
        break :notice try source.service.placementNotice(a);
    };
    var destination: Site = undefined;
    try reopen(&fixture, &destination, "notice-destination", &placed.destination_config);
    defer destination.close(&fixture);
    var forged = notice;
    forged.signature[0] ^= 1;
    if (noticed(a, &destination, forged)) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expect(!try destination.owner().suspected(.{ .task = task }));
    const answer = try noticed(a, &destination, notice);
    try p.verify(p.Notice, a, answer, placed.destination_peers[0].site);
    const owner = destination.owner();
    try std.testing.expect(try owner.suspected(.{ .task = task }));
    try std.testing.expect(try owner.fenced(pair));
    try std.testing.expect(try Certification.fenced(owner.host, pair));
    try std.testing.expectEqual(witness, (try owner.pairState(pair)).witness);
    _ = try noticed(a, &destination, notice);
    const fenced = try owner.fences(parent);
    defer parent.free(fenced);
    try std.testing.expectEqual(@as(usize, 1), fenced.len);
}

const InFlight = struct {
    task: [16]u8,
    prior: certification.Exposure,
    job: certification.Job,
    slice: certification.Slice,
    balance: certification.Ledger,
};

fn queued(source: *Site) !InFlight {
    const a = std.testing.allocator;
    try base.warm(&source.service, a, certification.probation);
    _ = try base.drain(&source.service);
    source.owner().frozen = std.time.ns_per_s;
    const task = try base.submit(&source.service, a, "moving", base.text("move"));
    const pair = try base.rewrittenPair(a, source.owner());
    const prior = (try source.owner().exposure(.{ .task = task }, pair)).?;
    try std.testing.expectEqual(1, prior.uses);
    try std.testing.expectEqual(1, prior.unchecked);
    try std.testing.expectEqual(prior.first, prior.last);
    const job = try base.enqueueTaskSteps(&source.namespace, &source.service, .{ .task = task });
    return .{
        .task = task,
        .prior = prior,
        .job = job,
        .slice = try source.owner().slice(job),
        .balance = try source.owner().ledger(task),
    };
}

fn funded(source: *Site) !InFlight {
    var before = try queued(source);
    var turn: base.Funded = .{};
    try std.testing.expect(try base.fundedWork(source.owner(), .idle, &turn));
    before.slice = try source.owner().slice(try base.onlyJob(source.owner()));
    try std.testing.expect(before.slice.cursor_bytes > 0 and before.slice.number == turn.slices);
    before.balance = try source.owner().ledger(before.task);
    return before;
}

fn cannotSelect(site: *Site, task: [16]u8) !void {
    const owner = site.owner();
    for (0..3) |_| {
        owner.frozen = owner.now() + 100 * std.time.ns_per_s;
        const selection = try owner.adaptive(.{ .task = task }, any_pair, 1, owner.now());
        try std.testing.expectEqual(null, selection);
    }
}
const FrozenAdaptive = struct { before: InFlight, offered: Offered };

fn freezeAdaptiveSource(
    fixture: *Fixture,
    placed: *Placed,
    first: enum { offer, abort_unsent, unchecked_suffix, copies },
) !FrozenAdaptive {
    const target = try identity(fixture, "adaptive-destination");
    var source: Site = undefined;
    try source.open(fixture, "adaptive-source", false);
    defer source.close(fixture);
    const before = try funded(&source);
    try placed.configure(&source, target, before.task);
    if (first == .copies) {
        for (0..2) |index| {
            if (index == 1)
                try publishUnchecked(&source, before.task, before.job.pair.toPair(), 11);
            try source.namespace.store.begin();
            defer source.namespace.store.rollback();
            try source.owner().activateController(before.task, @splat(@intCast(index)), @splat(8));
            try source.namespace.commit("test.activate");
        }
    }
    if (first == .unchecked_suffix) {
        try publishUnchecked(&source, before.task, before.job.pair.toPair(), 7);
        try publishUnchecked(&source, before.task, before.job.pair.toPair(), 11);
    }
    if (first == .abort_unsent) try abortBeforeOffer(&source, before, fixture.arena.allocator());
    const offered = try offer(fixture, &source, before.task, "adaptive.bundle");
    const moved = try source.owner().pairState(before.job.pair.toPair());
    try std.testing.expectEqual(0, moved.selected);
    try std.testing.expect(!try source.service.certify());
    try cannotSelect(&source, before.task);
    return .{ .before = before, .offered = offered };
}

fn freezeQueued(fixture: *Fixture, placed: *Placed, burned: u64) !FrozenAdaptive {
    const target = try identity(fixture, "adaptive-destination");
    var source: Site = undefined;
    try source.open(fixture, "adaptive-source", false);
    defer source.close(fixture);
    for (0..burned) |_| _ = try source.owner().lease();
    const before = try queued(&source);
    try placed.configure(&source, target, before.task);
    return .{
        .before = before,
        .offered = try offer(fixture, &source, before.task, "adaptive.bundle"),
    };
}

fn seedReplaySite(fixture: *Fixture, name: []const u8, comptime first: u8) ![32]u8 {
    var io = std.testing.io;
    var table = io.vtable.*;
    table.randomSecure = struct {
        fn draw(_: ?*anyopaque, buffer: []u8) std.Io.RandomSecureError!void {
            if (buffer.len != 32) return std.testing.io.randomSecure(buffer);
            @memset(buffer, 0x42);
            buffer[0] = first;
            buffer[31] = first;
        }
    }.draw;
    io.vtable = &table;
    var space = try native.Namespace.open(fixture.parent, io, try fixture.path(name));
    defer expectCleanup(space.close());
    return space.identity;
}

const RecordedReplay = struct {
    job: certification.Job,
    evidence: []const u8,

    fn read(a: std.mem.Allocator, site: *Site, job: certification.Job) !RecordedReplay {
        const bytes = try site.owner().evidence(a, job.key) orelse return error.MissingEvidence;
        try std.testing.expectEqual(job.bytes, bytes.len);
        try std.testing.expectEqual(.publication, job.outcome);
        return .{ .job = job, .evidence = bytes };
    }
};

const TransferKeys = struct {
    local: RecordedReplay,
    moved: RecordedReplay,

    fn pending(self: TransferKeys, a: std.mem.Allocator, site: *Site) !void {
        const owner = site.owner();
        const jobs = try owner.jobs(a);
        try std.testing.expectEqual(2, jobs.len);
        for ([_]RecordedReplay{ self.local, self.moved }) |before| {
            const job = for (jobs) |job| {
                if (job.obligation == before.job.obligation) break job;
            } else return error.MissingReplay;
            try std.testing.expectEqual(before.job, job);
            const retained = try RecordedReplay.read(a, site, job);
            try std.testing.expectEqualSlices(u8, before.evidence, retained.evidence);
        }
        const job = self.moved.job;
        const balance = try owner.ledger(job.task);
        try std.testing.expectEqual(job.key, balance.outstanding);
        try std.testing.expectEqual(job.estimate, balance.reserved);
        try std.testing.expectEqual(0, balance.spent);
        const exposure = (try owner.exposure(job.subject(), job.pair.toPair())).?;
        try std.testing.expectEqual(2, exposure.unchecked);
        try std.testing.expectEqual(1, exposure.inherited);
    }

    fn settle(self: TransferKeys, a: std.mem.Allocator, site: *Site) !void {
        try self.pending(a, site);
        const owner = site.owner();
        const job = self.moved.job;
        const local = self.local.job;
        const pair = job.pair.toPair();
        const balance = try owner.ledger(job.task);
        owner.frozen = std.time.ns_per_s;
        try std.testing.expect(try site.service.certify());
        try std.testing.expectEqual(job, try base.onlyJob(owner));
        try std.testing.expectEqual(null, try owner.evidence(a, local.key));
        const retained = (try owner.evidence(a, job.key)).?;
        try std.testing.expectEqualSlices(u8, self.moved.evidence, retained);
        try std.testing.expectEqual(balance, try owner.ledger(job.task));
        if (!Wire.eql(local.task, job.task)) {
            const row = (try owner.exposure(local.subject(), pair)).?;
            try std.testing.expectEqual(0, row.unchecked);
        }
        for (0..5) |_| {
            owner.frozen = owner.now() + 20 * std.time.ns_per_s;
            _ = try base.drain(&site.service);
            if ((try owner.ledger(job.task)).outstanding.empty()) break;
        } else return error.ReplayDidNotFinish;
        const settled = try owner.ledger(job.task);
        try std.testing.expectEqual(0, settled.reserved);
        try std.testing.expect(settled.spent > 0 and settled.spent <= settled.earned);
        try std.testing.expectEqual(0, (try owner.jobs(a)).len);
        try std.testing.expectEqual(null, try owner.evidence(a, job.key));
        const state = try owner.pairState(pair);
        try std.testing.expectEqual(2, state.agreements);
        try std.testing.expectEqual(1, state.compared_publications);
        try std.testing.expectEqual(1, state.selected);
        const left = (try owner.exposure(job.subject(), pair)).?;
        try std.testing.expectEqual(1, left.unchecked);
        try std.testing.expectEqual(1, left.inherited);
        try std.testing.expectEqual(local.revision, left.first);
        try std.testing.expectEqual(left.first, left.last);
    }
};

fn receiveBeforePublication(fixture: *Fixture, collide: bool) !void {
    const a = fixture.arena.allocator();
    const target = try identity(fixture, "away");
    {
        var source: Site = undefined;
        try source.open(fixture, "home", false);
        defer source.close(fixture);
        try base.warm(&source.service, fixture.parent, certification.probation);
        _ = try base.drain(&source.service);
    }
    var placed: Placed = undefined;
    var moved: RecordedReplay = undefined;
    const offered = offered: {
        var source: Site = undefined;
        try source.open(fixture, "home", false);
        defer source.close(fixture);
        const before = try queued(&source);
        moved = try RecordedReplay.read(a, &source, before.job);
        try placed.configure(&source, target, before.task);
        break :offered try offer(fixture, &source, before.task, "moving.bundle");
    };
    var keys: TransferKeys = undefined;
    {
        var receiver: Site = undefined;
        try receiver.open(fixture, "away", false);
        defer receiver.close(fixture);
        try accept(fixture, &placed, &receiver, offered);
        const owner = receiver.owner();
        try std.testing.expectEqual(moved.job, try base.onlyJob(owner));
        const next = receiver.namespace.attempt_keys.issued + 1;
        try std.testing.expectEqual(next, moved.job.key.sequence);
        const task = try base.submit(&receiver.service, a, "local", base.text("local"));
        try std.testing.expect(!Wire.eql(task, moved.job.task));
        const jobs = try owner.jobs(a);
        const job = for (jobs) |job| {
            if (Wire.eql(job.task, task)) break job;
        } else return error.MissingProbation;
        try std.testing.expectEqual(.probation, job.obligation);
        try std.testing.expectEqual(moved.job.key.sequence, job.key.sequence);
        try std.testing.expectEqual(collide, moved.job.key.issuer == job.key.issuer);
        keys = .{ .local = try RecordedReplay.read(a, &receiver, job), .moved = moved };
        try keys.pending(a, &receiver);
    }
    var reopened: Site = undefined;
    try reopen(fixture, &reopened, "away", &placed.destination_config);
    defer reopened.close(fixture);
    try keys.settle(a, &reopened);
}

fn returnAfterPublication(fixture: *Fixture, collide: bool) !void {
    const a = fixture.arena.allocator();
    _ = try identity(fixture, "home");
    var route: Route = undefined;
    const task = try route.start(fixture);
    defer route.close();
    const origin = try route.at(0);
    const local = try RecordedReplay.read(a, origin, try base.onlyJob(origin.owner()));
    try std.testing.expectEqual(.probation, local.job.obligation);
    try std.testing.expectEqual(task, local.job.task);
    const outbound = try route.propose(0, 1, task, 1);
    const decision = try route.receive(0, 1, outbound, 1);
    const away = try route.at(1);
    try base.warm(&away.service, fixture.parent, certification.probation);
    _ = try base.drain(&away.service);
    const departed = try route.at(0);
    try departed.service.placementApplyDecision(a, .{ .task = task }, decision);
    const source = try route.at(1);
    try std.testing.expectEqual(local.job.key.sequence, source.namespace.attempt_keys.issued + 1);
    const job = try base.enqueueTaskSteps(&source.namespace, &source.service, .{ .task = task });
    try std.testing.expectEqual(local.job.key.sequence, job.key.sequence);
    try std.testing.expectEqual(collide, local.job.key.issuer == job.key.issuer);
    try std.testing.expect(job.revision != local.job.revision);
    const keys: TransferKeys = .{
        .local = local,
        .moved = try RecordedReplay.read(a, source, job),
    };
    const inbound = try route.propose(1, 0, task, 2);
    const receiver = try route.at(0);
    try std.testing.expectEqual(local.job, try base.onlyJob(receiver.owner()));
    const accepted = try route.receive(1, 0, inbound, 2);
    try keys.pending(a, receiver);
    const sender = try route.at(1);
    try sender.service.placementApplyDecision(a, .{ .task = task }, accepted);
    try keys.settle(a, try route.at(0));
}

fn checkTransferKeys(receive_first: bool, collide: bool) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const home = try seedReplaySite(&fixture, "home", 0x20);
    const away = if (collide)
        try seedReplaySite(&fixture, "away", 0x21)
    else
        try seedReplaySite(&fixture, "away", 0x22);
    try std.testing.expect(!Wire.eql(home, away));
    const first = std.mem.readInt(u64, home[0..8], .little) | 1;
    const second = std.mem.readInt(u64, away[0..8], .little) | 1;
    try std.testing.expectEqual(collide, first == second);
    if (receive_first) return receiveBeforePublication(&fixture, collide);
    return returnAfterPublication(&fixture, collide);
}

test "native_certification. separate sites may have equal namespace bytes" {
    for ([_]bool{ false, true }) |receive_first| {
        var fixture: Fixture = undefined;
        try fixture.init(std.testing.allocator, &.{});
        defer fixture.deinit();
        const home = try seedReplaySite(&fixture, "home", 0x20);
        const away = try seedReplaySite(&fixture, "away", 0x20);
        try std.testing.expectEqual(home, away);
        if (receive_first) {
            try receiveBeforePublication(&fixture, true);
        } else {
            try returnAfterPublication(&fixture, true);
        }
    }
}

test "native_certification. a local publication after transfer keeps independent replay keys" {
    try checkTransferKeys(true, false);
    try checkTransferKeys(true, true);
}

test "native_certification. a returning replay keeps the home publication at the same wire key" {
    try checkTransferKeys(false, false);
    try checkTransferKeys(false, true);
}

fn resumeTransferred(
    fixture: *Fixture,
    placed: *Placed,
    frozen: FrozenAdaptive,
) !certification.Exposure {
    var destination: Site = undefined;
    try destination.open(fixture, "adaptive-destination", false);
    defer destination.close(fixture);
    try accept(fixture, placed, &destination, frozen.offered);
    const owner = destination.owner();
    const before = frozen.before;
    const task = before.task;
    try std.testing.expect((try owner.budgetAuthority(task)).local());
    const resumed = try base.onlyJob(owner);
    try std.testing.expectEqual(before.job.key, resumed.key);
    try std.testing.expectEqual(before.slice, try owner.slice(resumed));
    const received = try owner.ledger(task);
    try std.testing.expectEqual(before.balance.spent, received.spent);
    try std.testing.expectEqual(before.balance.earned, received.earned);
    try std.testing.expectEqual(before.balance.outstanding, received.outstanding);
    owner.frozen = std.time.ns_per_s;
    _ = try base.certifyWithinBudget(&destination.service);
    for (0..5) |_| {
        owner.frozen = owner.now() + 20 * std.time.ns_per_s;
        _ = try base.drain(&destination.service);
        const current = try owner.ledger(task);
        try std.testing.expect(current.spent + current.reserved <= current.earned);
        if (current.outstanding.empty()) break;
    } else return error.ReplayDidNotFinish;
    const settled = try owner.pairState(before.job.pair.toPair());
    try std.testing.expectEqual(1, settled.agreements);
    try std.testing.expectEqual(1, settled.selected);
    const stats = try owner.statistics(fixture.arena.allocator());
    try std.testing.expectEqual(0, stats.evidence_retained_bytes);
    try std.testing.expect(before.job.bytes > 0);
    try std.testing.expectEqual(before.job.bytes, stats.evidence_high_water_bytes);
    return (try owner.exposure(resumed.subject(), resumed.pair.toPair())).?;
}

test "native_certification. controller placement transfers one adaptive right and cursor" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var placed: Placed = undefined;
    const frozen = try freezeAdaptiveSource(&fixture, &placed, .offer);
    const cleared = try resumeTransferred(&fixture, &placed, frozen);
    const prior = frozen.before.prior;
    try std.testing.expectEqual(2, cleared.uses);
    try std.testing.expectEqual(prior.unchecked, cleared.unchecked);
    try std.testing.expectEqual(prior.unchecked, cleared.inherited);
    try std.testing.expectEqual(prior.first, cleared.first);
    try std.testing.expectEqual(prior.last, cleared.last);
    {
        var source: Site = undefined;
        try source.open(&fixture, "adaptive-source", false);
        defer source.close(&fixture);
        try std.testing.expect(!try source.service.certify());
        try cannotSelect(&source, frozen.before.task);
    }
    var copy: Site = undefined;
    try copy.open(&fixture, "adaptive-unsigned", false);
    defer copy.close(&fixture);
    try importTask(&fixture, &copy, frozen.offered.bundle);
    try std.testing.expect(!(try copy.owner().budgetAuthority(frozen.before.task)).local());
    try std.testing.expect(!try copy.service.certify());
    try cannotSelect(&copy, frozen.before.task);
    const job = frozen.before.job;
    const carried = (try copy.owner().exposure(job.subject(), job.pair.toPair())).?;
    try std.testing.expectEqual(2, carried.inherited);
    try std.testing.expectEqual(2, carried.unchecked);
}

test "native_certification. a moved agreement clears its copies and preserves other revisions" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var placed: Placed = undefined;
    const frozen = try freezeAdaptiveSource(&fixture, &placed, .copies);
    const root = try resumeTransferred(&fixture, &placed, frozen);
    try std.testing.expectEqual(2, root.unchecked);
    const task = frozen.before.task;
    const pair = frozen.before.job.pair.toPair();
    {
        var site: Site = undefined;
        try site.open(&fixture, "adaptive-destination", false);
        defer site.close(&fixture);
        const first = (try site.owner().exposure(.{ .task = task, .work = @splat(0) }, pair)).?;
        try std.testing.expectEqual(1, first.unchecked);
        try std.testing.expectEqual(frozen.before.prior.first, first.first);
        try std.testing.expectEqual(first.first, first.last);
        const second = (try site.owner().exposure(.{ .task = task, .work = @splat(1) }, pair)).?;
        try std.testing.expectEqual(2, second.unchecked);
        try std.testing.expectEqual(root.first, second.first);
        try std.testing.expectEqual(11, second.last);
    }
    var copy: Site = undefined;
    try copy.open(&fixture, "copy-with-links", false);
    defer copy.close(&fixture);
    try importTask(&fixture, &copy, frozen.offered.bundle);
    const kept = (try copy.owner().exposure(.{ .task = task, .work = @splat(0) }, pair)).?;
    try std.testing.expectEqual(2, kept.unchecked);
    try std.testing.expectEqual(2, kept.inherited);
}

test "native_certification. a moved agreement clears only its own revision" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var placed: Placed = undefined;
    const frozen = try freezeAdaptiveSource(&fixture, &placed, .unchecked_suffix);
    const remaining = try resumeTransferred(&fixture, &placed, frozen);
    try std.testing.expectEqual(4, remaining.uses);
    try std.testing.expectEqual(3, remaining.unchecked);
    try std.testing.expectEqual(3, remaining.inherited);
    try std.testing.expectEqual(frozen.before.prior.first, remaining.first);
    try std.testing.expectEqual(11, remaining.last);
    var copy: Site = undefined;
    try copy.open(&fixture, "copy-with-suffix", false);
    defer copy.close(&fixture);
    try importTask(&fixture, &copy, frozen.offered.bundle);
    const job = frozen.before.job;
    const kept = (try copy.owner().exposure(job.subject(), job.pair.toPair())).?;
    try std.testing.expectEqual(4, kept.unchecked);
    try std.testing.expectEqual(4, kept.inherited);
    try std.testing.expectEqual(@min(job.revision, frozen.before.prior.first), kept.first);
    try std.testing.expectEqual(11, kept.last);
}

fn abortBeforeOffer(source: *Site, before: InFlight, a: std.mem.Allocator) !void {
    const subject: p.Subject = .{ .task = before.task };
    const cut = try source.service.placementCut(a, subject);
    const transfer: [32]u8 = @splat(71);
    _ = try source.service.placementFreeze(a, subject, "destination", cut, transfer);
    try cannotSelect(source, before.task);
    try source.service.placementAbortUnsent(a, subject, transfer);
    const restored = try base.onlyJob(source.owner());
    try std.testing.expectEqual(before.slice, try source.owner().slice(restored));
    try std.testing.expectEqual(before.balance, try source.owner().ledger(before.task));
}

fn failFreeze(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
    if (std.mem.eql(u8, transition, "placement.freeze")) return error.OutOfMemory;
}

fn queueEscrowMove(
    fixture: anytype,
    source: anytype,
    target: [32]u8,
    placed: *Placed,
    task: [16]u8,
) ![32]u8 {
    const a = fixture.arena.allocator();
    try placed.configure(source, target, task);
    placed.destination_peers[0].channel = .{ .argv = &.{"peer"}, .remote_name = "source" };
    const spool = try fixture.path("moves");
    try std.Io.Dir.cwd().createDir(std.testing.io, spool, .fromMode(0o700));
    placed.source_config.transport_directory = spool;
    const service = &source.service;
    const request = "escrow-move";
    try queueControllerMove(service, a, task, "request", request);
    return p.operationId(placed.source_peers[0].site, task, request, .move);
}

fn queueControllerMove(
    service: anytype,
    a: std.mem.Allocator,
    task: [16]u8,
    command: []const u8,
    request: []const u8,
) !void {
    const parent = (try service.task(a, task)).value;
    const reply = try service.workspaceCommand(a, command, task, .{ .placement = .{
        .move = .{
            .operation = .{ .bytes = request },
            .subject = .{ .controller = .{} },
            .site = .{ .bytes = "destination" },
            .custody_epoch = parent.controller_epoch,
        },
    } });
    if (reply.disposition != .observed) std.debug.print("{s}\n", .{reply.observation_json.bytes});
    try std.testing.expectEqual(.observed, reply.disposition);
}

test "native_certification. a controller runs while a sibling transfer occupies the slot" {
    const parent = std.testing.allocator;
    var fixture: base.FairFixture = undefined;
    try fixture.init(parent, &base.fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const target = try identity(&fixture, "destination");
    var source: SiteOf(base.FairFixture) = undefined;
    try source.open(&fixture, "source", false);
    defer source.close(&fixture);
    var peer = try fixture.open(&source.namespace, false);
    defer expectCleanup(peer.close(a));
    const service = &source.service;
    const task = try base.submit(&peer, parent, "scheduled", @as(u32, 0));
    const other = try base.submit(service, parent, "sibling", @as(u32, 0));
    var placed: Placed = undefined;
    _ = try queueEscrowMove(&fixture, &source, target, &placed, task);
    peer.profile.placement = &placed.source_config;
    try queueControllerMove(service, a, other, "second", "second-move");
    source.namespace.replay_active.active = .{
        .key = .{ .issuer = 99, .sequence = 1 },
        .task = task,
    };
    defer source.namespace.replay_active.active = null;
    _ = try service.pump(a);
    const running = service.placement_job orelse return error.SiblingNotDispatched;
    try std.testing.expectEqual(other, running.subject.task);
    source.namespace.replay_active.active = null;
    try std.testing.expect(source.namespace.services.waitingToFreeze(task));
    const initial = (try peer.task(a, task)).value;
    for (0..8) |_| {
        _ = try peer.pump(a);
        const next = (try peer.task(a, task)).value;
        if (next.execution_revision > initial.execution_revision) return;
    }
    return error.ControllerNotScheduled;
}

test "native_certification. a queued controller waits for one peer replay slice" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const target = try identity(&fixture, "adaptive-destination");
    var source: Site = undefined;
    try source.open(&fixture, "adaptive-source", false);
    defer source.close(&fixture);
    const before = try queued(&source);
    const task = before.task;
    const service = &source.service;
    var placed: Placed = undefined;
    const transfer = try queueEscrowMove(&fixture, &source, target, &placed, task);
    var peer = try fixture.open(&source.namespace, false);
    defer expectCleanup(peer.close(a));
    peer.profile.placement = &placed.source_config;
    const owner = peer.certifier.?;
    owner.frozen = source.owner().now() + 100 * std.time.ns_per_s;
    var session = try native.Session(base.Types).init(&peer);
    defer expectCleanup(session.deinit());
    base.VerifyHold.arm();
    defer base.VerifyHold.disarm();
    try std.testing.expect(try peer.certify());
    try base.VerifyHold.reached();
    const current = (try service.task(a, task)).value;
    _ = try service.pump(a);
    try std.testing.expectEqual(1, service.placement_pending.items.len);
    try std.testing.expectEqual(transfer, service.placement_pending.items[0].id);
    try std.testing.expectEqual(current.revision, (try service.task(a, task)).value.revision);
    try std.testing.expect(source.namespace.replay_active.holds(before.job.key));
    try std.testing.expect((try owner.budgetAuthority(task)).local());
    base.VerifyHold.release();
    try base.awaitVerifier(&peer);
    const waiting = try base.onlyJob(owner);
    try std.testing.expectEqual(before.job.key, waiting.key);
    try std.testing.expectEqual(1, waiting.runs);
    const next = try owner.slice(waiting);
    try std.testing.expect((try owner.ledger(task)).unspent() >= next.nanoseconds);
    try std.testing.expect(!try peer.certify());
    try std.testing.expectEqual(waiting, try base.onlyJob(owner));
    try peer.placementWithdraw(a, task, transfer);
    try std.testing.expect(try peer.certify());
    try base.awaitVerifier(&peer);
    try std.testing.expectEqual(.progressed, try service.pump(a));
    try std.testing.expectEqual(0, service.placement_pending.items.len);
    try std.testing.expect((try owner.budgetAuthority(task)).local());
}

test "native_certification. failed freeze and unsent withdrawal preserve the controller account" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const target = try identity(&fixture, "adaptive-destination");
    var source: Site = undefined;
    try source.open(&fixture, "adaptive-source", false);
    defer source.close(&fixture);
    const before = try queued(&source);
    const task = before.task;
    var placed: Placed = undefined;
    const transfer = try queueEscrowMove(&fixture, &source, target, &placed, task);
    const service = &source.service;
    const subject: p.Subject = .{ .task = task };
    const owner = source.owner();
    owner.frozen = owner.now() + std.time.ns_per_s;
    const balance = try owner.freezeBalance(task);
    try std.testing.expect(balance.earned > before.balance.earned);
    const pair = before.job.pair.toPair();
    const charged = try base.taskStream(&source.namespace, task, pair);
    const cut = try service.placementCut(a, subject);
    {
        source.namespace.store.observe_transition = failFreeze;
        defer source.namespace.store.observe_transition = null;
        try std.testing.expectError(
            error.OutOfMemory,
            service.placementFreeze(a, subject, "destination", cut, transfer),
        );
    }
    try std.testing.expectEqual(balance, try owner.ledger(task));
    try std.testing.expectEqual(charged, try base.taskStream(&source.namespace, task, pair));
    try std.testing.expectEqual(before.job, try base.onlyJob(owner));
    _ = try service.placementFreeze(a, subject, "destination", cut, transfer);
    try std.testing.expect(!(try owner.budgetAuthority(task)).local());
    const removed = try base.taskStream(&source.namespace, task, pair);
    try std.testing.expectEqual(charged.served - before.job.estimate, removed.served);
    owner.frozen = owner.now() + 100 * std.time.ns_per_s;
    for (0..2) |_| {
        try service.placementWithdraw(a, task, transfer);
        try std.testing.expect((try owner.budgetAuthority(task)).local());
        try std.testing.expectEqual(balance, try owner.freezeBalance(task));
        try std.testing.expectEqual(charged, try base.taskStream(&source.namespace, task, pair));
        try std.testing.expectEqual(before.job, try base.onlyJob(owner));
        try std.testing.expectEqual(before.slice, try owner.slice(before.job));
    }
}

test "native_certification. a signed refusal restores the escrowed adaptive right once" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var placed: Placed = undefined;
    const frozen = try freezeAdaptiveSource(&fixture, &placed, .abort_unsent);
    const before = frozen.before;
    const frame = fixture.arena.allocator();
    const decision = decision: {
        var destination: Site = undefined;
        try destination.open(&fixture, "adaptive-destination", false);
        defer destination.close(&fixture);
        destination.service.profile.placement = &placed.destination_config;
        break :decision try destination.service.placementRefuse(
            frame,
            "source",
            frozen.offered.offer,
            .withdrawn,
        );
    };
    var source: Site = undefined;
    try source.open(&fixture, "adaptive-source", false);
    defer source.close(&fixture);
    source.service.profile.placement = &placed.source_config;
    for (0..2) |_| try source.service.placementApplyDecision(
        frame,
        .{ .task = before.task },
        decision,
    );
    const owner = source.owner();
    const restored = try base.onlyJob(owner);
    try std.testing.expectEqual(before.job.key, restored.key);
    try std.testing.expectEqual(before.slice, try owner.slice(restored));
    try std.testing.expectEqual(before.balance, try owner.ledger(before.task));
    try std.testing.expectEqual(1, (try owner.pairState(before.job.pair.toPair())).selected);
    if (!try base.certifyWithinBudget(&source.service)) {
        owner.frozen = owner.now() + 20 * std.time.ns_per_s;
        try std.testing.expect(try base.fundedCertify(&source.service));
    }
}

test "native_certification. a destination surrenders a moved job that never ran" {
    try movedJobArbitration(false);
    try movedJobArbitration(true);
}

fn movedJobArbitration(historical: bool) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var placed: Placed = undefined;
    const frozen = try freezeQueued(&fixture, &placed, 0);
    const moved = frozen.before.job;
    const task = frozen.before.task;
    var destination: Site = undefined;
    try destination.open(&fixture, "adaptive-destination", false);
    defer destination.close(&fixture);
    const pair = moved.pair.toPair();
    const served: certification.Stream = .{
        .task = task,
        .pair = moved.pair,
        .served = if (historical) moved.estimate else 0,
    };
    const store = &destination.namespace.store;
    if (historical) {
        try store.begin();
        try store.putCertification(
            @backingInt(certification.Kind.adaptive_stream),
            &certification.Stream.id(task, pair),
            std.mem.asBytes(&served),
        );
        try destination.namespace.commit("test.served-stream");
    }
    try accept(&fixture, &placed, &destination, frozen.offered);
    try std.testing.expectEqual(
        served.served + moved.estimate,
        (try base.taskStream(&destination.namespace, task, pair)).served,
    );
    const owner = destination.owner();
    const other = if (historical) unrelatedPair(1) else std.mem.zeroes(certification.Pair);
    owner.frozen = std.time.ns_per_s;
    try std.testing.expectEqual(null, try owner.adaptive(.{ .task = task }, other, 1, owner.now()));
    owner.frozen = owner.now() + std.time.ns_per_s;
    _ = try owner.adaptive(.{ .task = task }, other, 1, owner.now()) orelse
        return error.MovedJobKept;
    const kind = @backingInt(certification.Kind.adaptive_surrender);
    const id = std.mem.asBytes(&moved.key);
    const retired = try store.certification(std.testing.allocator, kind, id);
    std.testing.allocator.free(retired orelse return error.MissingSurrenderDisposition);
    const surrendered = try owner.pairState(pair);
    try std.testing.expectEqual(0, surrendered.selected);
    try std.testing.expectEqual(1, surrendered.unchecked);
    try std.testing.expectEqual(
        served.served,
        (try base.taskStream(&destination.namespace, task, pair)).served,
    );
}

test "native_certification. service credit near u64 saturation preserves exact arbitration" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var placed: Placed = undefined;
    const frozen = try freezeQueued(&fixture, &placed, 0);
    const moved = frozen.before.job;
    const task = frozen.before.task;
    var destination: Site = undefined;
    try destination.open(&fixture, "adaptive-destination", false);
    defer destination.close(&fixture);
    const pair = moved.pair.toPair();
    const initial: u64 = std.math.maxInt(u64) - 5;
    const legacy_len = @offsetOf(certification.Stream, "served_high");
    const seeded: certification.Stream = .{ .task = task, .pair = moved.pair, .served = initial };
    try std.testing.expectError(
        error.CorruptState,
        certification.Stream.fromRow(std.mem.asBytes(&seeded)[0..legacy_len]),
    );
    const decoded = try certification.Stream.fromRow(std.mem.asBytes(&seeded));
    try std.testing.expectEqual(@as(u128, initial), decoded.totalServed());
    const store = &destination.namespace.store;
    try store.begin();
    try store.putCertification(
        @backingInt(certification.Kind.adaptive_stream),
        &certification.Stream.id(task, pair),
        std.mem.asBytes(&seeded),
    );
    try destination.namespace.commit("test.saturated-stream");
    try accept(&fixture, &placed, &destination, frozen.offered);
    const expected_added: u128 = @as(u128, initial) + moved.estimate;
    try std.testing.expectEqual(
        expected_added,
        (try base.taskStream(&destination.namespace, task, pair)).totalServed(),
    );
    const owner = destination.owner();
    const other = unrelatedPair(1);
    owner.frozen = std.time.ns_per_s;
    try std.testing.expectEqual(null, try owner.adaptive(.{ .task = task }, other, 1, owner.now()));
    owner.frozen = owner.now() + std.time.ns_per_s;
    _ = try owner.adaptive(.{ .task = task }, other, 1, owner.now()) orelse
        return error.MovedJobKept;
    const restored = try base.taskStream(&destination.namespace, task, pair);
    try std.testing.expectEqual(@as(u128, initial), restored.totalServed());
    try std.testing.expectEqual(initial, restored.served);
    try std.testing.expectEqual(@as(u64, 0), restored.served_high);
}

test "native_certification. a moved job sharing a running local slice's sequence still freezes" {
    try freezeBesideRunning(false);
    try freezeBesideRunning(true);
}

fn freezeBesideRunning(collide: bool) !void {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var placed: Placed = undefined;
    if (collide) {
        _ = try seedReplaySite(&fixture, "adaptive-source", 0x20);
        _ = try seedReplaySite(&fixture, "adaptive-destination", 0x21);
    }
    _ = try identity(&fixture, "adaptive-source");
    const frozen = try freezeQueued(&fixture, &placed, 1 << 12);
    const moved = frozen.before.job;
    const task = frozen.before.task;
    var destination: Site = undefined;
    try destination.open(&fixture, "adaptive-destination", false);
    defer destination.close(&fixture);
    try accept(&fixture, &placed, &destination, frozen.offered);
    const service = &destination.service;
    const owner = destination.owner();
    const epoch = (try owner.budgetAuthority(task)).epoch;
    try destination.namespace.store.begin();
    try owner.setBudgetAuthority(task, epoch, false);
    try destination.namespace.commit("test.withhold-moved");
    try base.warm(service, a, certification.probation);
    _ = try base.drain(service);
    owner.frozen = std.time.ns_per_s;
    const local = try base.submit(service, a, "local", base.text("local"));
    for (0..1 << 16) |_| {
        const key = try owner.lease();
        if (key.sequence + 1 == moved.key.sequence) break;
    } else return error.SequenceUnreached;
    const selected: certification.Subject = .{ .task = local };
    const credit = 1500 * std.time.ns_per_ms;
    const running = try base.selectSteps(&destination.namespace, service, selected, credit);
    try std.testing.expectEqual(moved.key.sequence, running.sequence);
    try std.testing.expectEqual(collide, moved.key.issuer == running.issuer);
    try std.testing.expect(!Wire.eql(moved.key, running));
    var session = try native.Session(base.Types).init(service);
    defer expectCleanup(session.deinit());
    base.VerifyHold.arm();
    defer base.VerifyHold.disarm();
    try std.testing.expect(try service.certify());
    try base.VerifyHold.reached();
    try std.testing.expect(destination.namespace.replay_active.holds(running));
    try std.testing.expect(!destination.namespace.replay_active.holds(moved.key));
    try destination.namespace.store.begin();
    try owner.setBudgetAuthority(task, epoch, true);
    try destination.namespace.commit("test.return-moved");
    const pair = moved.pair.toPair();
    const held = try owner.pairState(pair);
    const frame = fixture.arena.allocator();
    const subject: p.Subject = .{ .task = task };
    const cut = try service.placementCut(frame, subject);
    _ = try service.placementFreeze(frame, subject, "source", cut, @splat(35));
    try std.testing.expectEqual(held.selected - 1, (try owner.pairState(pair)).selected);
    base.VerifyHold.release();
    try base.awaitVerifier(service);
}

test "native_certification. a transferred account keeps sampling at the counter limit" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const target = try identity(&fixture, "adaptive-destination");
    var placed: Placed = undefined;
    const max = std.math.maxInt(u64);
    var task: [16]u8 = undefined;
    const offered = transfer: {
        var source: Site = undefined;
        try source.open(&fixture, "adaptive-source", false);
        defer source.close(&fixture);
        task = try base.submit(&source.service, std.testing.allocator, "full", base.text("x"));
        try placed.configure(&source, target, task);
        const ledger: certification.Ledger = .{
            .task = task,
            .eligible = 1,
            .earned = 5 * std.time.ns_per_s,
            .opportunities = max,
            .selections = max,
        };
        const store = &source.namespace.store;
        try store.begin();
        const kind = @backingInt(certification.Kind.ledger);
        try store.putCertification(kind, &task, std.mem.asBytes(&ledger));
        try source.namespace.commit("test.full-ledger");
        break :transfer try offer(&fixture, &source, task, "full.bundle");
    };
    var destination: Site = undefined;
    try destination.open(&fixture, "adaptive-destination", false);
    defer destination.close(&fixture);
    try accept(&fixture, &placed, &destination, offered);
    const owner = destination.owner();
    const imported = try owner.ledger(task);
    try std.testing.expectEqual(max, imported.opportunities);
    try std.testing.expectEqual(max, imported.selections);
    const key = try owner.adaptive(.{ .task = task }, any_pair, 1, owner.now()) orelse
        return error.NoSelection;
    const next = try owner.ledger(task);
    try std.testing.expectEqual(key, next.outstanding);
    try std.testing.expectEqual(1, next.reserved);
    try std.testing.expectEqual(max, next.opportunities);
    try std.testing.expectEqual(max, next.selections);
}

test "native_certification. a transfer grant rejects overdrawn spending with zero reserved" {
    var grant: native.testing.archive.Grant = .{
        .transfer = @splat(1),
        .ledger = .{ .task = @splat(2), .earned = 20, .spent = 20 },
    };
    try grant.validate();
    grant.ledger.spent += 1;
    try std.testing.expectError(error.InvalidTransfer, grant.validate());
}

test "native_certification. a transfer grant carries a replay whose spending ran into overrun" {
    const key: certification.Id = .{ .issuer = 3, .sequence = 4 };
    const task: [16]u8 = @splat(2);
    var grant: native.testing.archive.Grant = .{
        .transfer = @splat(1),
        .ledger = .{
            .task = task,
            .earned = 20,
            .spent = 20,
            .overrun = 5,
            .outstanding = key,
            .eligible = 1,
            .selections = 1,
        },
        .selected = .{
            .job = .{
                .key = key,
                .pair = std.mem.zeroes(certification.Code),
                .task = task,
                .has_work = 0,
                .work = @splat(0),
                .image = @splat(0),
                .ordinal = 1,
                .revision = 0,
                .obligation = .adaptive,
                .outcome = .publication,
                .estimate = 1,
                .spent = 25,
                .runs = 1,
                .bytes = 0,
            },
            .slice = .{ .task = task, .key = key, .number = 1 },
            .evidence = null,
            .cursor = null,
            .origin = null,
        },
    };
    try grant.validate();
    grant.selected.?.job.spent += 1;
    try std.testing.expectError(error.InvalidTransfer, grant.validate());
}

test "native_certification. placement carries a selection made before settlement" {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const target = try identity(&fixture, "pending-destination");
    var placed: Placed = undefined;
    var task: [16]u8 = undefined;
    var choice: certification.Key = undefined;
    const offered = offered: {
        var source: Site = undefined;
        try source.open(&fixture, "pending-source", false);
        defer source.close(&fixture);
        task = try base.submit(&source.service, a, "pending", base.text("move"));
        const owner = source.owner();
        const subject: certification.Subject = .{ .task = task };
        owner.frozen = std.time.ns_per_s;
        try std.testing.expectEqual(null, try owner.adaptive(subject, any_pair, 10, owner.now()));
        owner.frozen = owner.now() + 20 * std.time.ns_per_s;
        choice = (try owner.adaptive(subject, any_pair, 10, owner.now())).?;
        try placed.configure(&source, target, task);
        const offered = try offer(&fixture, &source, task, "pending.bundle");
        try cannotSelect(&source, task);
        break :offered offered;
    };
    var destination: Site = undefined;
    try destination.open(&fixture, "pending-destination", false);
    defer destination.close(&fixture);
    try accept(&fixture, &placed, &destination, offered);
    const owner = destination.owner();
    const selected = (try owner.selection(task)).?;
    try std.testing.expectEqual(choice, selected.key);
    try std.testing.expectEqual(10, (try owner.ledger(task)).reserved);
    const subject: certification.Subject = .{ .task = task };
    try destination.namespace.store.begin();
    defer destination.namespace.store.rollback();
    try owner.retireAttempt(subject, choice);
    try std.testing.expect((try owner.ledger(task)).outstanding.empty());
    destination.namespace.store.rollback();
    try std.testing.expectEqual(selected.key, (try owner.ledger(task)).outstanding);
    const next = for (0..8) |_| {
        owner.frozen = owner.now() + 100 * std.time.ns_per_s;
        if (try owner.adaptive(subject, any_pair, 1, owner.now())) |key| break key;
    } else return error.CarriedSelectionHeld;
    const replaced = try owner.ledger(task);
    try std.testing.expectEqual(next, replaced.outstanding);
    try std.testing.expectEqual(1, replaced.reserved);
    try std.testing.expectEqual(0, replaced.spent);
    try std.testing.expectEqual(replaced.outstanding, (try owner.selection(task)).?.key);
}

const Moving = struct { subject: p.Subject, key: certification.Id, pair: certification.Pair };
const Wire = @import("protean").contracts;

fn selectedWork(
    source: *Site,
    a: std.mem.Allocator,
    task: [16]u8,
) !Moving {
    const owner = source.owner();
    var builder = @import("horos").source.Builder.init(a);
    defer builder.deinit();
    const started = try base.startListWorkspace(&source.service, &builder, a, task);
    try base.advanceListWork(&source.service, a, started);
    const subject: certification.Subject = .{ .task = task, .work = started.work };
    const prepared = (try source.service.residents.active.?.driver.work.source()).prepared;
    const pair = (try Certification.planned(owner.host, prepared)).?;
    _ = try base.drain(&source.service);
    var state = try owner.pairState(pair);
    try std.testing.expect(state.compared_publications > 0);
    try completeProbation(source, &state);
    owner.frozen = owner.now();
    const initial = try owner.adaptive(subject, pair, state.estimate, owner.now());
    try std.testing.expectEqual(null, initial);
    owner.frozen = owner.now() + 100 * std.time.ns_per_s;
    const parked = try base.parkStartedWorkspaceTurn(&source.service, a, started);
    const selected = (try owner.selection(task)) orelse return error.MissingSelection;
    try std.testing.expectEqual(parked.attempt.key, selected.key);
    return .{
        .subject = .{ .task = task, .work = started.work },
        .key = selected.key,
        .pair = pair,
    };
}

const WorkTransfer = struct { moving: Moving, offer: Offered };

fn offerWork(fixture: *Fixture, placed: *Placed) !WorkTransfer {
    const target = try identity(fixture, "moving-destination");
    const a = fixture.arena.allocator();
    var source: Site = undefined;
    try source.open(fixture, "moving-source", false);
    defer source.close(fixture);
    const task = try base.submit(&source.service, a, "moving", base.text("moving"));
    const moving = try selectedWork(&source, a, task);
    try placed.configure(&source, target, task);
    const cut = try source.service.placementCut(a, moving.subject);
    _ = try source.service.placementFreeze(a, moving.subject, "destination", cut, @splat(53));
    const bundle = try fixture.path("work.bundle");
    const signed = try source.service.placementOffer(a, moving.subject, "destination", bundle);
    return .{ .moving = moving, .offer = .{ .offer = signed, .bundle = bundle } };
}

fn acceptWork(fixture: *Fixture, placed: *Placed, transfer: WorkTransfer) !p.Signed(p.Decision) {
    const a = fixture.arena.allocator();
    var destination: Site = undefined;
    try reopen(fixture, &destination, "moving-destination", &placed.destination_config);
    defer destination.close(fixture);
    const decision = try destination.service.placementAccept(
        a,
        "accept-work",
        "source",
        transfer.offer.offer,
        transfer.offer.bundle,
    );
    try std.testing.expectEqual(.accepted, decision.value.verdict);
    return decision;
}

fn issueInspections(
    fixture: *Fixture,
    placed: *Placed,
    moving: Moving,
    decision: p.Signed(p.Decision),
) ![2]p.Signed(p.Control) {
    const a = fixture.arena.allocator();
    var source: Site = undefined;
    try reopen(fixture, &source, "moving-source", &placed.source_config);
    defer source.close(fixture);
    const subject = moving.subject;
    try source.service.placementApplyDecision(a, subject, decision);
    try std.testing.expectEqual(.away, (try source.service.placementStatus(a, subject)).?.phase);
    try cannotSelect(&source, subject.task);
    try std.testing.expectEqual(moving.key, (try source.owner().ledger(subject.task)).outstanding);
    const support = @import("workspace_test_support.zig");
    const reference = try support.workspaceRef(a, .work, subject.work.?);
    var commands: [2]p.Signed(p.Control) = undefined;
    for (&commands, [_][]const u8{ "open-inspection", "settled-inspection" }) |*command, name| {
        const wire = try source.service.placementControl(a, name, subject.task, .{
            .inspect = .{ .work = reference },
        });
        command.* = (try Wire.decodeOwned(p.Signed(p.Control), a, wire)).value;
    }
    return commands;
}

fn settleMovedWork(
    fixture: *Fixture,
    placed: *Placed,
    moving: Moving,
    commands: [2]p.Signed(p.Control),
    mismatch: bool,
) ![2]p.Signed(p.Report) {
    const a = fixture.arena.allocator();
    var destination: Site = undefined;
    try reopen(fixture, &destination, "moving-destination", &placed.destination_config);
    defer destination.close(fixture);
    const task = moving.subject.task;
    const work = moving.subject.work.?;
    const support = @import("workspace_test_support.zig");
    var reports: [2]p.Signed(p.Report) = undefined;
    for (commands, &reports, 0..) |control, *report, index| {
        if (index == 1) {
            const remote = try destination.service.workspaceWork(a, task, work);
            _ = try destination.service.workspacePump(a, "finish", task, .{ .expected = .{
                .work = try support.workspaceRef(a, .work, work),
                .execution_revision = remote.value.execution_revision,
                .control_revision = remote.value.control_revision,
            }, .base_quantum = 1048576 });
            const owner = destination.owner();
            try std.testing.expect(owner.keyIssuer() != moving.key.issuer);
            const jobs = try owner.jobs(a);
            try std.testing.expectEqual(1, jobs.len);
            try std.testing.expectEqual(moving.key, jobs[0].key);
            if (mismatch) owner.probe.verdict = base.mismatched;
            defer owner.probe.verdict = null;
            try std.testing.expectEqual(1, try base.drain(&destination.service));
            const coverage = try owner.pairState(moving.pair);
            try std.testing.expectEqual(@as(u64, @intFromBool(!mismatch)), coverage.agreements);
            try std.testing.expectEqual(mismatch, try owner.fenced(moving.pair));
            try std.testing.expectEqual(mismatch, coverage.fenced != 0);
            if (mismatch) {
                try std.testing.expectEqual(moving.key.issuer, coverage.witness.issuer);
                try std.testing.expectEqual(moving.key.sequence, coverage.witness.sequence);
            }
        }
        const wire = try destination.service.placementExecuteControl(a, "source", control);
        report.* = (try Wire.decodeOwned(p.Signed(p.Report), a, wire)).value;
    }
    try std.testing.expect(reports[1].value.work_state.?.execution_revision >
        reports[0].value.work_state.?.execution_revision);
    return reports;
}

test "native_certification. moved work keeps its selection until its signed settlement" {
    try movedSettlement(false);
}

test "native_certification. moved work fences mismatches under the original attempt" {
    try movedSettlement(true);
}

test "native_certification. work reports preserve a blocked root cancellation" {
    try blockedCancellationReport(false, true);
}

fn blockedCancellationReport(settled_first: bool, replay: bool) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var placed: Placed = undefined;
    const transfer = try offerWork(&fixture, &placed);
    const decision = try acceptWork(&fixture, &placed, transfer);
    const moving = transfer.moving;
    const task = moving.subject.task;
    const commands = try issueInspections(&fixture, &placed, moving, decision);
    const reports = try settleMovedWork(&fixture, &placed, moving, commands, false);
    var source: Site = undefined;
    try reopen(&fixture, &source, "moving-source", &placed.source_config);
    defer source.close(&fixture);
    const service = &source.service;
    service.dispatch_gate = .held;
    _ = try service.requestCancel(a, "stop-moving", task, "stop");
    const refusals = native.evaluator.kosmosRefusals();
    defer refusals.* = .{};
    refusals.* = .{ .err = error.Busy, .times = 3 };
    for (0..64) |_| {
        for (service.runnable.items(.until)) |*until| until.* = 0;
        _ = try service.pump(a);
        if (refusals.fired == 3) break;
    } else return error.TurnNotRefused;
    const blocked = (try service.task(a, task)).value;
    try std.testing.expect(!blocked.terminal() and blocked.cancellation != null);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try std.testing.expectEqual(.parked, blocked.schedule);
    try std.testing.expectEqual(0, service.runnable.len);
    for ([_]usize{ @intFromBool(settled_first), @intFromBool(!settled_first) }) |index| {
        const id = p.controlId(commands[index].value);
        try service.placementApplyReport(a, task, id, reports[index]);
        if (replay) try service.placementApplyReport(a, task, id, reports[index]);
        for (0..4) |_| {
            if (try service.pump(a) == .idle) break;
        } else return error.ReportDidNotSettle;
        const held = (try service.task(a, task)).value;
        try std.testing.expectEqual(blocked.execution_revision, held.execution_revision);
        try std.testing.expectEqual(blocked.revision, held.revision);
        try std.testing.expectEqual(.publication_refused, held.blocker.?);
        try std.testing.expectEqual(0, service.runnable.len);
    }
    try std.testing.expect((try source.owner().ledger(task)).outstanding.empty());
    _ = try service.resumeTask(a, "resume-moving", task, blocked.revision);
    try base.finish(service, fixture.parent, task);
    const cancelled = (try service.task(a, task)).value;
    try std.testing.expectEqual(.cancelled, cancelled.outcome_kind);
    try std.testing.expect(cancelled.cancellation_applied);
    try service.validateWorkspace(a, task);
}

fn movedSettlement(mismatch: bool) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var placed: Placed = undefined;
    const transfer = try offerWork(&fixture, &placed);
    const decision = try acceptWork(&fixture, &placed, transfer);
    const moving = transfer.moving;
    const task = moving.subject.task;
    const commands = try issueInspections(&fixture, &placed, moving, decision);
    const reports = try settleMovedWork(&fixture, &placed, moving, commands, mismatch);
    var source: Site = undefined;
    try reopen(&fixture, &source, "moving-source", &placed.source_config);
    defer source.close(&fixture);
    const owner = source.owner();
    try source.service.placementApplyReport(a, task, p.controlId(commands[0].value), reports[0]);
    try cannotSelect(&source, task);
    const reserved = try owner.ledger(task);
    try std.testing.expectEqual(moving.key, reserved.outstanding);
    const id = p.controlId(commands[1].value);
    for (0..2) |_| try source.service.placementApplyReport(a, task, id, reports[1]);
    const returned = try owner.ledger(task);
    try std.testing.expectEqual(null, try owner.selection(task));
    try std.testing.expect(returned.outstanding.empty());
    try std.testing.expectEqual(0, returned.reserved);
    try std.testing.expectEqual(reserved.selections, returned.selections);
    try std.testing.expectEqual(reserved.spent, returned.spent);
    owner.frozen = owner.now() + 100 * std.time.ns_per_s;
    try std.testing.expect(try owner.adaptive(.{ .task = task }, any_pair, 1, owner.now()) != null);
}

fn issueNamedInspections(
    fixture: *Fixture,
    placed: *Placed,
    moving: Moving,
    decision: p.Signed(p.Decision),
    names: []const []const u8,
) ![]p.Signed(p.Control) {
    const a = fixture.arena.allocator();
    var source: Site = undefined;
    try reopen(fixture, &source, "moving-source", &placed.source_config);
    defer source.close(fixture);
    const subject = moving.subject;
    try source.service.placementApplyDecision(a, subject, decision);
    try cannotSelect(&source, subject.task);
    const support = @import("workspace_test_support.zig");
    const reference = try support.workspaceRef(a, .work, subject.work.?);
    const commands = try a.alloc(p.Signed(p.Control), names.len);
    for (commands, names) |*command, name| {
        const wire = try source.service.placementControl(a, name, subject.task, .{
            .inspect = .{ .work = reference },
        });
        command.* = (try Wire.decodeOwned(p.Signed(p.Control), a, wire)).value;
    }
    return commands;
}

fn refuseMovedWork(
    fixture: *Fixture,
    placed: *Placed,
    moving: Moving,
    commands: []const p.Signed(p.Control),
) ![]p.Signed(p.Report) {
    const a = fixture.arena.allocator();
    var destination: Site = undefined;
    try reopen(fixture, &destination, "moving-destination", &placed.destination_config);
    defer destination.close(fixture);
    const task = moving.subject.task;
    const work = moving.subject.work.?;
    const support = @import("workspace_test_support.zig");
    const eval = native.testing.evaluator;
    defer eval.kosmosRefusals().* = .{};
    const reports = try a.alloc(p.Signed(p.Report), commands.len);
    for (commands, reports, 0..) |control, *report, index| {
        if (index == 0 or index == 2) {
            if (index == 2) try std.testing.io.sleep(.fromMilliseconds(110), .awake);
            const remote = try destination.service.workspaceWork(a, task, work);
            eval.kosmosRefusals().* = .{
                .err = if (index == 0) error.Busy else error.Capacity,
                .times = if (index == 0) 1 else 2,
            };
            const op = if (index == 0) "transient-refusal" else "deterministic-refusal";
            _ = try destination.service.workspacePump(a, op, task, .{ .expected = .{
                .work = try support.workspaceRef(a, .work, work),
                .execution_revision = remote.value.execution_revision,
                .control_revision = remote.value.control_revision,
            }, .base_quantum = 1048576 });
        }
        const wire = try destination.service.placementExecuteControl(a, "source", control);
        report.* = (try Wire.decodeOwned(p.Signed(p.Report), a, wire)).value;
    }
    return reports;
}

test "native_certification. moved work forfeits on deterministic refusal at unchanged revision" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var placed: Placed = undefined;
    const transfer = try offerWork(&fixture, &placed);
    const decision = try acceptWork(&fixture, &placed, transfer);
    const moving = transfer.moving;
    const task = moving.subject.task;
    const names = [_][]const u8{ "transient-check", "repeat-check", "deterministic-check" };
    const commands = try issueNamedInspections(&fixture, &placed, moving, decision, &names);
    const reports = try refuseMovedWork(&fixture, &placed, moving, commands);
    const transient_state = reports[0].value.work_state.?;
    const settled_state = reports[2].value.work_state.?;
    try std.testing.expectEqual(
        transient_state.execution_revision,
        settled_state.execution_revision,
    );
    try std.testing.expectEqual(
        p.ObservedAttempt{ .open = moving.key },
        transient_state.observed_attempt,
    );
    try std.testing.expectEqual(p.ObservedAttempt.none, settled_state.observed_attempt);
    var source: Site = undefined;
    try reopen(&fixture, &source, "moving-source", &placed.source_config);
    defer source.close(&fixture);
    const owner = source.owner();
    try source.service.placementApplyReport(a, task, p.controlId(commands[0].value), reports[0]);
    try cannotSelect(&source, task);
    try std.testing.expectEqual(moving.key, (try owner.ledger(task)).outstanding);
    try source.service.placementApplyReport(a, task, p.controlId(commands[2].value), reports[2]);
    try std.testing.expectEqual(null, try owner.selection(task));
    try std.testing.expect((try owner.ledger(task)).outstanding.empty());
    try std.testing.expectEqual(@as(u64, 0), (try owner.ledger(task)).reserved);
    try source.service.placementApplyReport(a, task, p.controlId(commands[1].value), reports[1]);
    try std.testing.expectEqual(null, try owner.selection(task));
    owner.frozen = owner.now() + 100 * std.time.ns_per_s;
    try std.testing.expect(try owner.adaptive(.{ .task = task }, any_pair, 1, owner.now()) != null);
}

const StageRetry = struct {
    sliced: bool,
    count: u8,
};

const DeferredCase = union(enum) {
    start,
    request,
    staged: StageRetry,
    suspended,
    refused_cut,
    refused_cancel,
};

fn suspendStaged(fixture: *base.DeferredQuestion) ![32]u8 {
    const a = fixture.arena.allocator();
    const service = &fixture.service;
    const owner = service.certifier.?;
    owner.hold = true;
    _ = try base.drain(service);
    const id = try fixture.start("yield");
    try base.pumpOneSlice(service, a, try fixture.work(id), "suspend");
    const suspended = try fixture.work(id);
    const key = suspended.outer_operation.?.attempt.?.key;
    owner.probe.replay_allocator = std.testing.failing_allocator;
    defer owner.probe.replay_allocator = null;
    try base.pumpWork(service, a, suspended);
    const held = try fixture.work(id);
    try base.expectDeferredAt(held, suspended.execution_revision);
    try std.testing.expectEqual(key, held.outer_operation.?.attempt.?.key);
    try std.testing.expectEqual(key, (try stagedAttempt(fixture, id)).?);
    return id;
}

fn refuseSuspendedCut(fixture: *base.DeferredQuestion) ![32]u8 {
    const support = @import("workspace_test_support.zig");
    const stage = certification.request_stage;
    const a = fixture.arena.allocator();
    const id = try suspendStaged(fixture);
    const held = try fixture.work(id);
    const subject: certification.Subject = .{ .task = held.task, .work = id };
    const store = &fixture.namespace.store;
    var saved = (try stage.load(a, store, subject)).?;
    defer saved.deinit();
    const probe = native.evaluator.kosmosRefusals();
    defer probe.* = .{};
    probe.* = .{ .err = error.InvalidInput, .site = .capsule, .times = 1 };
    const result = fixture.service.workspaceRequestCut(a, "held-cut", held.task, .{
        .expected = .{
            .work = try support.workspaceRef(a, .work, id),
            .execution_revision = held.execution_revision,
            .control_revision = held.control_revision,
        },
        .level = .outer_execution,
    });
    try std.testing.expectError(error.InvalidInput, result);
    try std.testing.expectEqual(1, probe.fired);
    const after = try fixture.work(id);
    try base.expectDeferredAt(after, held.execution_revision);
    try std.testing.expectEqual(held.control_revision, after.control_revision);
    try std.testing.expectEqual(null, after.outer_operation.?.attempt);
    var kept = try stage.load(a, store, subject) orelse return error.MissingStagedEvidence;
    defer kept.deinit();
    saved.value.key = null;
    try std.testing.expectEqualDeep(saved.value, kept.value);
    return id;
}

fn deferredWork(fixture: *base.DeferredQuestion, case: DeferredCase) ![32]u8 {
    if (case == .suspended) return suspendStaged(fixture);
    if (case == .refused_cut) return refuseSuspendedCut(fixture);
    if (case == .start) {
        base.release_failures = 1;
        const started = try fixture.start("start-deferred");
        try base.expectDeferredAt(try fixture.work(started), 1);
        return started;
    }
    const requested = try fixture.start("start-request");
    try base.expectPublishedAt(try fixture.work(requested), 1);
    if (case == .staged or case == .refused_cancel) {
        const owner = fixture.service.certifier.?;
        owner.hold = true;
        owner.probe.verdict = incompleteStaged;
        const held = try fixture.advance(requested, "held-request");
        try std.testing.expectEqual(.certification_incomplete, held.blocker.?);
        const a = fixture.arena.allocator();
        try certification.request_stage.requireParked(a, &fixture.namespace.store, fixture.task);
        return requested;
    }
    base.release_failures = 1;
    try base.expectDeferredAt(try fixture.advance(requested, "deferred-request"), 1);
    return requested;
}

fn stagedAttempt(fixture: *base.DeferredQuestion, id: [32]u8) !?certification.Id {
    var stage = try certification.request_stage.load(
        fixture.arena.allocator(),
        &fixture.namespace.store,
        .{ .task = fixture.task, .work = id },
    ) orelse return error.MissingStagedEvidence;
    defer stage.deinit();
    return stage.value.key;
}

fn refuseMovedStage(
    service: anytype,
    a: std.mem.Allocator,
    before: native.workspace.Work,
    key: certification.Id,
) !void {
    try std.testing.expectEqual(key, before.outer_operation.?.attempt.?.key);
    const stage = certification.request_stage;
    const child: certification.Subject = .{ .task = before.task, .work = before.id };
    const store = &service.namespace.store;
    try std.testing.expectEqual(key, (try stage.stagedKey(a, store, .of(child, .work))).?);
    const probe = native.evaluator.kosmosRefusals();
    defer probe.* = .{};
    probe.* = .{ .err = error.InvalidInput, .site = .pump, .times = 1 };
    try base.pumpWork(service, a, before);
    try std.testing.expectEqual(1, probe.fired);
    const after = (try service.workspaceWork(a, before.task, before.id)).value;
    try std.testing.expectEqual(.publication_refused, after.blocker.?);
    try std.testing.expectEqual(null, after.outer_operation.?.attempt);
    try std.testing.expectError(error.PrivateStageUnavailable, stage.load(a, store, child));
    const parked = stage.requireParked(a, store, before.task);
    try std.testing.expectError(error.UnsettledOccurrence, parked);
}

const DeferredDestination = struct {
    path: []const u8,
    identity: native.testing.state.Digest,
};

fn launchDeferredMove(fixture: *base.DeferredQuestion) !DeferredDestination {
    const a = fixture.arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}.destination", .{fixture.owned.path});
    const target = target: {
        var namespace = try native.Namespace.open(std.testing.allocator, std.testing.io, path);
        defer expectCleanup(namespace.close());
        break :target namespace.identity;
    };
    try fixture.launch();
    return .{ .path = path, .identity = target };
}

fn offerDeferredMove(
    fixture: *base.DeferredQuestion,
    placed: *Placed,
    target: DeferredDestination,
    subject: p.Subject,
) !Offered {
    const a = fixture.arena.allocator();
    try placed.configure(fixture, target.identity, fixture.task);
    const bundle = try std.fmt.allocPrint(a, "{s}.bundle", .{fixture.owned.path});
    const cut = try fixture.service.placementCut(a, subject);
    _ = try fixture.service.placementFreeze(a, subject, "destination", cut, @splat(34));
    const offered = try fixture.service.placementOffer(a, subject, "destination", bundle);
    fixture.shut();
    return .{ .offer = offered, .bundle = bundle };
}

fn moveDeferred(case: DeferredCase) !void {
    var fixture: base.DeferredQuestion = undefined;
    try fixture.prepare();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const target = try launchDeferredMove(&fixture);
    const id = try deferredWork(&fixture, case);
    const unstaged = case == .start or case == .request;
    const source = if (unstaged) null else try stagedAttempt(&fixture, id);
    if (unstaged) try fixture.expectSettled();
    var placed: Placed = undefined;
    const subject: p.Subject = .{ .task = fixture.task, .work = id };
    const sent = try offerDeferredMove(&fixture, &placed, target, subject);
    const path = target.path;
    var namespace = try native.Namespace.open(std.testing.allocator, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var destination = try fixture.owned.service(&namespace);
    defer expectCleanup(destination.close(std.testing.allocator));
    destination.profile.placement = &placed.destination_config;
    const decision = try destination.placementAccept(
        a,
        "accept",
        "source",
        sent.offer,
        sent.bundle,
    );
    try std.testing.expectEqual(.accepted, decision.value.verdict);
    const before = (try destination.workspaceWork(a, fixture.task, id)).value;
    if (case == .suspended or case == .refused_cut) {
        const stage = certification.request_stage;
        const child: certification.Subject = .{ .task = fixture.task, .work = id };
        const store = &namespace.store;
        try std.testing.expectError(error.PrivateStageUnavailable, stage.load(a, store, child));
        if (case == .suspended) try refuseMovedStage(&destination, a, before, source.?);
        try destination.validateWorkspace(a, fixture.task);
        try expectMarkerReport(&destination, a, &placed, subject, decision.value.epoch, null);
        if (case == .suspended) try abandonMovedTurn(&destination, a, before);
        return;
    }
    if (case == .refused_cancel) return refuseMovedCancel(&destination, a, before);
    if (case == .staged) {
        try expectMarkerReport(&destination, a, &placed, subject, decision.value.epoch, null);
        return retryUnavailable(&destination, a, before, case.staged);
    }
    try base.expectDeferredAt(before, 1);
    _ = try destination.workspaceControl(
        a,
        "moved-advance",
        fixture.task,
        id,
        before.execution_revision,
        before.control_revision,
        .advance,
    );
    try base.expectPublishedAt((try destination.workspaceWork(a, fixture.task, id)).value, 2);
    const kind = @backingInt(certification.Kind.request_stage);
    const rows = try namespace.store.certifications(a, kind);
    try std.testing.expectEqual(@as(usize, 0), rows.len);
}

fn dropAtDeferral(
    fixture: *base.DeferredQuestion,
    sliced: bool,
    fault: native.kosmos.Error,
) !native.workspace.Work {
    const a = fixture.arena.allocator();
    const id = try fixture.start("drop-start");
    if (sliced) try base.pumpOneSlice(&fixture.service, a, try fixture.work(id), "drop-slice");
    const current = try fixture.work(id);
    try std.testing.expectEqual(sliced, current.outer_operation != null);
    const probe = native.evaluator.kosmosRefusals();
    defer probe.* = .{};
    probe.* = .{ .err = fault, .site = .pump, .times = 1 };
    base.release_failures = 1;
    defer base.release_failures = 0;
    try base.pumpWork(&fixture.service, a, current);
    try std.testing.expectEqual(1, probe.fired);
    const work = try fixture.work(id);
    try base.expectDeferredAt(work, current.execution_revision);
    try std.testing.expectEqualDeep(current.outer_operation, work.outer_operation);
    try fixture.expectSettled();
    return work;
}

fn checkDropSettlement(
    service: anytype,
    a: std.mem.Allocator,
    before: native.workspace.Work,
    prior: native.evaluator.Omission,
    outcome: certification.Outcome,
) !void {
    const probe = native.evaluator.kosmosRefusals();
    defer probe.* = .{};
    if (outcome == .refusal) {
        probe.* = .{ .site = .publish, .err = error.InvalidInput, .times = 1 };
    }
    const result = try service.workspaceControl(
        a,
        "moved-advance",
        before.task,
        before.id,
        before.execution_revision,
        before.control_revision,
        .advance,
    );
    try std.testing.expectEqual(.accepted, result.receipt.disposition);
    try std.testing.expect(!result.replayed);
    const after = (try service.workspaceWork(a, before.task, before.id)).value;
    if (outcome == .refusal) {
        try std.testing.expectEqual(before.execution_revision, after.execution_revision);
        try std.testing.expectEqual(1, probe.fired);
        try std.testing.expectEqual(.deterministic, after.cut.?.class.?);
        try std.testing.expectEqual(1, after.cut.?.refusals);
    } else {
        try base.expectPublishedAt(after, before.execution_revision + 1);
        try std.testing.expectEqual(.requested, after.outcome_kind);
    }
    const lost = prior.dropped.?;
    const store = &service.namespace.store;
    const rows = try store.certifications(a, @backingInt(certification.Kind.overflow));
    const jobs = try service.certifier.?.jobs(a);
    if (before.outer_operation != null or (outcome == .publication and jobs.len != 0)) {
        try std.testing.expectEqual(0, rows.len);
        try std.testing.expectEqual(1, jobs.len);
        const job = jobs[0];
        if (before.outer_operation != null) {
            try std.testing.expectEqual(lost.key, job.key);
        } else try std.testing.expect(!job.key.empty() and !Wire.eql(lost.key, job.key));
        try std.testing.expect(job.bytes > 0);
        try std.testing.expectEqual(outcome, job.outcome);
        try std.testing.expectEqual(certification.Code.of(prior.pair), job.pair);
        try std.testing.expectEqual(before.task, job.task);
        try std.testing.expectEqual(1, job.has_work);
        try std.testing.expectEqual(before.id, job.work);
    } else {
        try std.testing.expectEqual(0, jobs.len);
        try std.testing.expectEqual(1, rows.len);
        const row = std.mem.bytesToValue(certification.Overflow, rows[0]);
        try std.testing.expectEqual(lost.bytes, row.bytes);
        try std.testing.expectEqual(lost.key, row.key);
        try std.testing.expectEqual(certification.Code.of(prior.pair), row.pair);
        try std.testing.expectEqual(before.task, row.task);
        try std.testing.expectEqual(1, row.has_work);
        try std.testing.expectEqual(before.id, row.work);
        try std.testing.expectEqual(before.execution_revision + 1, row.revision);
        try std.testing.expectEqual(outcome, row.outcome);
        try std.testing.expectEqual(.evidence_unavailable, row.boundary);
    }
    const pending = try store.certifications(a, @backingInt(certification.Kind.pending_drop));
    try std.testing.expectEqual(0, pending.len);
    try service.validateWorkspace(a, before.task);
}

fn moveDeferredDrop(
    sliced: bool,
    fault: native.kosmos.Error,
    outcome: certification.Outcome,
) !void {
    var fixture: base.DeferredQuestion = undefined;
    try fixture.prepare();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const target = try launchDeferredMove(&fixture);
    const work = try dropAtDeferral(&fixture, sliced, fault);
    const publisher = certification.request_stage.Publisher.of(
        .{ .task = work.task, .work = work.id },
        .work,
    );
    const prior = try fixture.service.certifier.?.pendingDrop(publisher) orelse
        return error.MissingSourceDrop;
    const lost = prior.dropped orelse return error.MissingDroppedReport;
    try std.testing.expect(lost.bytes > 0);
    if (work.outer_operation) |pending| {
        try std.testing.expectEqual(lost.key, pending.attempt.?.key);
        try std.testing.expectEqual(null, pending.omission);
    }
    var placed: Placed = undefined;
    const subject: p.Subject = .{ .task = work.task, .work = work.id };
    const sent = try offerDeferredMove(&fixture, &placed, target, subject);
    var arrival: ?native.evaluator.Omission = null;
    const decision = accept_drop: {
        const path = target.path;
        var namespace = try native.Namespace.open(std.testing.allocator, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.owned.service(&namespace);
        defer expectCleanup(service.close(std.testing.allocator));
        service.profile.placement = &placed.destination_config;
        const signed = try service.placementAccept(a, "accept", "source", sent.offer, sent.bundle);
        try std.testing.expectEqual(.accepted, signed.value.verdict);
        arrival = try service.certifier.?.pendingDrop(publisher);
        break :accept_drop signed;
    };
    {
        const path = fixture.owned.path;
        var namespace = try native.Namespace.open(std.testing.allocator, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.owned.service(&namespace);
        defer expectCleanup(service.close(std.testing.allocator));
        service.profile.placement = &placed.source_config;
        try service.placementApplyDecision(a, subject, decision);
        const status = (try service.placementStatus(a, subject)).?;
        try std.testing.expectEqual(.away, status.phase);
    }
    var namespace = try native.Namespace.open(std.testing.allocator, std.testing.io, target.path);
    defer expectCleanup(namespace.close());
    var service = try fixture.owned.service(&namespace);
    defer expectCleanup(service.close(std.testing.allocator));
    service.profile.placement = &placed.destination_config;
    const owner = service.certifier.?;
    const before = (try service.workspaceWork(a, work.task, work.id)).value;
    try base.expectDeferredAt(before, work.execution_revision);
    try std.testing.expectEqualDeep(work.outer_operation, before.outer_operation);
    try std.testing.expect(!owner.holds(work.task));
    const reopened = try owner.pendingDrop(publisher);
    try std.testing.expectEqual(null, try owner.pendingDrop(.{ .task = work.task }));
    try std.testing.expectEqual(null, try owner.pendingDrop(.of(publisher.subject(), .boot)));
    try std.testing.expectEqual(null, try owner.pendingDrop(.of(publisher.subject(), .residual)));
    const zero: certification.Subject = .{ .task = work.task, .work = @splat(0) };
    try std.testing.expectEqual(null, try owner.pendingDrop(.of(zero, .work)));
    try checkDropSettlement(&service, a, before, prior, outcome);
    try std.testing.expectEqualDeep(prior, arrival orelse return error.MissingArrivalDrop);
    try std.testing.expectEqualDeep(prior, reopened orelse return error.MissingReopenedDrop);
}

test "native_certification. placement carries a deferred work drop through settlement" {
    for ([_]certification.Outcome{ .refusal, .publication }) |outcome| {
        try moveDeferredDrop(false, error.Capacity, outcome);
        try moveDeferredDrop(true, error.OutOfMemory, outcome);
    }
}

test "native_certification. refused suspended cut keeps a stage without an open key" {
    try moveDeferred(.refused_cut);
}

test "native_certification. refused moved pump closes its key and keeps the marker" {
    try moveDeferred(.suspended);
}

fn abandonMovedTurn(service: anytype, a: std.mem.Allocator, prior: native.workspace.Work) !void {
    const work = (try service.workspaceWork(a, prior.task, prior.id)).value;
    try std.testing.expectEqual(.publication_refused, work.blocker);
    const stage = certification.request_stage;
    const subject: certification.Subject = .{ .task = work.task, .work = work.id };
    const store = &service.namespace.store;
    try std.testing.expectError(error.PrivateStageUnavailable, stage.load(a, store, subject));
    _ = try service.workspaceControl(
        a,
        "abandon-moved",
        work.task,
        work.id,
        work.execution_revision,
        work.control_revision,
        .{ .cancel = .{ .bytes = "stop" } },
    );
    const after = (try service.workspaceWork(a, work.task, work.id)).value;
    try std.testing.expectEqual(work.execution_revision + 1, after.execution_revision);
    try std.testing.expect(after.cancellation != null);
    try std.testing.expectEqual(null, after.blocker);
    try std.testing.expectEqual(null, try stage.load(a, store, subject));
    try stage.requireParked(a, store, work.task);
    try service.validateWorkspace(a, work.task);
}

test "native_certification. a refused cancellation cannot consume a moved request" {
    try moveDeferred(.refused_cancel);
}

fn refuseMovedCancel(service: anytype, a: std.mem.Allocator, work: native.workspace.Work) !void {
    const stage = certification.request_stage;
    const subject: certification.Subject = .{ .task = work.task, .work = work.id };
    const store = &service.namespace.store;
    try std.testing.expectError(error.PrivateStageUnavailable, stage.load(a, store, subject));
    const probe = native.evaluator.refusals();
    defer probe.* = .{};
    probe.* = .{ .cause = .undecodable, .times = 1 };
    _ = service.workspaceControl(
        a,
        "cancel-moved",
        work.task,
        work.id,
        work.execution_revision,
        work.control_revision,
        .{ .cancel = .{ .bytes = "stop" } },
    ) catch |err| if (err != error.PublicationRefused) return err;
    try std.testing.expectEqual(1, probe.fired);
    const refused = (try service.workspaceWork(a, work.task, work.id)).value;
    try std.testing.expectEqual(work.execution_revision, refused.execution_revision);
    try std.testing.expectEqual(.publication_refused, refused.blocker);
    try std.testing.expectEqual(1, refused.cut.?.refusals);
    try std.testing.expectError(error.PrivateStageUnavailable, stage.load(a, store, subject));
    const parked = stage.requireParked(a, store, work.task);
    try std.testing.expectError(error.UnsettledOccurrence, parked);
    try service.validateWorkspace(a, work.task);
}

test "native_certification. moved unavailable stage stays held after repeated refusals" {
    for ([_]bool{ false, true }) |sliced|
        try moveDeferred(.{ .staged = .{ .sliced = sliced, .count = 3 } });
}

fn expectMarkerReport(
    service: anytype,
    a: std.mem.Allocator,
    placed: *const Placed,
    subject: p.Subject,
    epoch: u64,
    source: ?certification.Id,
) !void {
    const support = @import("workspace_test_support.zig");
    const stage = certification.request_stage;
    const publisher = stage.Publisher.of(.{ .task = subject.task, .work = subject.work }, .work);
    const key = try stage.stagedKey(a, &service.namespace.store, publisher);
    const command = try p.sign(p.Control, a, placed.source_key, .{
        .subject = subject,
        .controller = placed.source_peers[0].site,
        .controller_epoch = 0,
        .executor = placed.destination_peers[0].site,
        .custody_epoch = epoch,
        .operation = .{ .bytes = "held-marker" },
        .command = .{ .inspect = .{
            .work = try support.workspaceRef(a, .work, subject.work.?),
        } },
    });
    const wire = try service.placementExecuteControl(a, "source", command);
    var report = try Wire.decodeOwned(p.Signed(p.Report), a, wire);
    defer report.deinit();
    try p.matchReport(a, command.value, &.{}, report.value);
    const observed = report.value.value.work_state.?.observed_attempt;
    const expected: p.ObservedAttempt = if (source) |id| .{ .open = id } else .none;
    try std.testing.expectEqual(expected, observed);
    try std.testing.expectEqual(source, key);
}

fn retryUnavailable(
    service: anytype,
    a: std.mem.Allocator,
    before: native.workspace.Work,
    retry: StageRetry,
) !void {
    const store = &service.namespace.store;
    const subject: certification.Subject = .{ .task = before.task, .work = before.id };
    const stage = certification.request_stage;
    try std.testing.expectError(error.PrivateStageUnavailable, stage.load(a, store, subject));
    if (retry.sliced) try base.pumpOneSlice(service, a, before, "suspend");
    var work = (try service.workspaceWork(a, before.task, before.id)).value;
    try std.testing.expectEqual(retry.sliced, work.outer_operation != null);
    const pending = work.outer_operation;
    const failures = native.evaluator.kosmosRefusals();
    defer failures.* = .{};
    for (0..retry.count) |i| {
        failures.* = .{ .err = error.Busy, .site = .pump, .times = 1 };
        try base.pumpWork(service, a, work);
        try std.testing.expectEqual(1, failures.fired);
        work = (try service.workspaceWork(a, before.task, before.id)).value;
        try std.testing.expectEqual(i + 1, work.cut.?.refusals);
        try std.testing.expectEqualDeep(pending, work.outer_operation);
    }
    if (retry.count == 3) try std.testing.expectEqual(.publication_refused, work.blocker.?);
    const prior = work.cut;
    failures.* = .{};
    try base.pumpWork(service, a, work);
    const held = (try service.workspaceWork(a, before.task, before.id)).value;
    try std.testing.expectEqual(before.execution_revision, held.execution_revision);
    try std.testing.expectEqualDeep(prior, held.cut);
    try service.validateWorkspace(a, held.task);
    try std.testing.expectEqual(null, held.current_occurrence);
    try std.testing.expectEqual(null, held.outer_operation);
    try std.testing.expectEqual(.parked, held.schedule);
    try std.testing.expectEqual(.certification_incomplete, held.blocker.?);
    try stage.requireParked(a, store, held.task);
    try std.testing.expectError(error.PrivateStageUnavailable, stage.load(a, store, subject));
}

test "native_certification. moved deferred unstaged work publishes on its next advance" {
    try moveDeferred(.start);
    try moveDeferred(.request);
}

fn incompleteStaged(verdict: certification.Verdict) certification.Verdict {
    return switch (verdict) {
        .agreement => |v| .{ .incomplete = .{ .key = v.key, .reason = .capture } },
        else => verdict,
    };
}

fn cancelMovedChild(route: *Route, task: [16]u8) !p.Signed(p.Control) {
    const support = @import("workspace_test_support.zig");
    const a = route.fixture.arena.allocator();
    const service = &(try route.at(0)).service;
    var builder = @import("horos").source.Builder.init(a);
    defer builder.deinit();
    const program = try @import("workspace_sources.zig").requestingDisposal(&builder);
    const encoded = try native.source_records.encode(a, program);
    const built = try service.workspaceCommand(a, "build", task, .{
        .program = .{ .build = .{
            .source = .{ .json_text = .{ .bytes = encoded } },
            .source_kind = .source_records,
            .exposures = .{ .items = &.{.{ .effect = 0, .class = .observation }} },
        } },
    });
    const id = try support.nativeIdentity(built.program.?);
    const started = try service.workspaceStart(a, "start", task, id, &.{}, .{});
    const work = (try service.workspaceWork(a, task, started.receipt.workspace.?)).value;
    try std.testing.expectEqual(.yielded, work.outcome_kind);
    try base.finish(service, route.fixture.parent, task);
    try route.moveChild(0, 1, .{ .task = task, .work = work.id }, 1, 3);
    route.peers[1].channel = .{ .argv = &.{"/usr/bin/false"}, .remote_name = "home" };
    const home = &(try route.at(0)).service;
    const bytes = try home.placementControl(a, "cancel-child", task, .{ .cancel = .{
        .expected = .{
            .work = try support.workspaceRef(a, .work, work.id),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .reason = .{ .bytes = "stop" },
    } });
    return (try Wire.decodeOwned(p.Signed(p.Control), a, bytes)).value;
}

fn nextCleanup(route: *Route, task: [16]u8) !?p.Signed(p.Control) {
    const a = route.fixture.arena.allocator();
    const home = try route.at(0);
    for (0..4) |_| {
        _ = try home.service.pump(a);
        const queue = home.service.placement_pending.items;
        if (queue.len == 0) continue;
        try std.testing.expectEqual(1, queue.len);
        const id = queue[0].id;
        const bytes = try home.namespace.store.recordBytes(a, "placement_control", id, task);
        const pending = (try Wire.decodeOwned(p.ControlRecord, a, bytes.?)).value;
        try std.testing.expectEqual(null, pending.report);
        return pending.control;
    }
    return null;
}

fn applyCleanup(
    route: *Route,
    command: p.Signed(p.Control),
    comparison: enum { incomplete, deferred, agreement },
) !p.WorkState {
    const a = route.fixture.arena.allocator();
    const task = command.value.subject.task;
    const remote = try route.at(1);
    const owner = remote.owner();
    owner.hold = true;
    switch (comparison) {
        .incomplete => owner.probe.verdict = incompleteStaged,
        .deferred => owner.probe.replay_allocator = std.testing.failing_allocator,
        .agreement => {},
    }
    const bytes = try remote.service.placementExecuteControl(a, "home", command);
    owner.probe.verdict = null;
    owner.probe.replay_allocator = null;
    const report = (try Wire.decodeOwned(p.Signed(p.Report), a, bytes)).value;
    try std.testing.expectEqual(.observed, report.value.reply.disposition);
    const observed = report.value.work_state.?;
    const work = (try remote.service.workspaceWork(a, task, command.value.subject.work.?)).value;
    try std.testing.expectEqual(.parked, work.schedule);
    switch (comparison) {
        .incomplete => try std.testing.expectEqual(.certification_incomplete, work.blocker.?),
        .deferred => try std.testing.expectEqual(.certification_deferred, work.blocker.?),
        .agreement => try std.testing.expect(work.current_occurrence != null),
    }
    try std.testing.expect(observed.cancellation != null and !observed.cleanup_complete);
    try remote.service.validateWorkspace(a, task);
    const home = &(try route.at(0)).service;
    for (0..2) |_| try home.placementApplyReport(a, task, p.controlId(command.value), report);
    try std.testing.expect(try home.shutdownIncomplete(a));
    return observed;
}

test "native_certification. a moved cleanup cannot retry comparison from a marker" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const original = try route.at(0);
    original.owner().hold = true;
    try original.service.park(a);
    const id = (try base.startCleanup(&original.service, a, task)).work;
    const child = (try original.service.workspaceWork(a, task, id)).value;
    try std.testing.expect(child.cancellation_applied);
    original.owner().probe.replay_allocator = std.testing.failing_allocator;
    _ = try original.service.workspaceControl(
        a,
        "request-cleanup",
        task,
        id,
        child.execution_revision,
        child.control_revision,
        .advance,
    );
    original.owner().probe.replay_allocator = null;
    const held = (try original.service.workspaceWork(a, task, id)).value;
    try base.expectDeferredAt(held, child.execution_revision);
    const stage = certification.request_stage;
    const publisher = stage.Publisher.of(.{ .task = task, .work = id }, .work);
    const key = try stage.stagedKey(a, &original.namespace.store, publisher);
    try std.testing.expect(key != null);
    try route.moveChild(0, 1, .{ .task = task, .work = id }, 1, 3);
    route.peers[1].channel = .{ .argv = &.{"/usr/bin/false"}, .remote_name = "home" };
    const home = &(try route.at(0)).service;
    const parent = (try home.task(a, task)).value;
    _ = try home.resumeTask(a, "finish-parent", task, parent.revision);
    try base.finish(home, fixture.parent, task);
    for (0..2) |i| {
        const command = try nextCleanup(&route, task) orelse return error.MissingCleanup;
        if (i == 0) {
            try std.testing.expect(command.value.command == .inspect);
        } else try std.testing.expect(command.value.command == .pump);
        const remote = try route.at(1);
        const bytes = try remote.service.placementExecuteControl(a, "home", command);
        const report = (try Wire.decodeOwned(p.Signed(p.Report), a, bytes)).value;
        try std.testing.expectEqual(.observed, report.value.reply.disposition);
        const observed = report.value.work_state.?.observed_attempt;
        if (i == 0) {
            try std.testing.expectEqual(p.ObservedAttempt{ .open = key.? }, observed);
        } else try std.testing.expectEqual(p.ObservedAttempt.none, observed);
        const controller = try route.at(0);
        try controller.service.placementApplyReport(a, task, p.controlId(command.value), report);
    }
    try std.testing.expectEqual(null, try nextCleanup(&route, task));
    try std.testing.expect(try (try route.at(0)).service.shutdownIncomplete(a));
    const remote = try route.at(1);
    const stopped = (try remote.service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.certification_incomplete, stopped.blocker.?);
    try std.testing.expectEqual(held.execution_revision, stopped.execution_revision);
    try std.testing.expectEqual(null, try stage.stagedKey(a, &remote.namespace.store, publisher));
    try std.testing.expectError(
        error.PrivateStageUnavailable,
        stage.load(a, &remote.namespace.store, .{ .task = task, .work = id }),
    );
    try remote.service.validateWorkspace(a, task);
}

test "native_certification. remote cleanup waits on a decision and retries a deferral" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const stop = try cancelMovedChild(&route, task);
    var held = try applyCleanup(&route, stop, .incomplete);
    for ([_][]const u8{ "cancel-parent", "cancel-again" }, 0..) |id, i| {
        try std.testing.expect(held.explicitly_parked and !held.parkSettled());
        try std.testing.expectEqual(null, try nextCleanup(&route, task));
        const home = &(try route.at(0)).service;
        try std.testing.expect(try home.shutdownIncomplete(a));
        _ = try home.requestCancel(a, id, task, "stop");
        const cancel = (try nextCleanup(&route, task)) orelse return error.MissingCancellation;
        try std.testing.expect(cancel.value.command == .cancel);
        try std.testing.expect(cancel.value.cleanup_request != null);
        held = try applyCleanup(&route, cancel, if (i == 0) .incomplete else .deferred);
    }
    try std.testing.expect(!held.explicitly_parked);
    const pump = (try nextCleanup(&route, task)) orelse return error.MissingCleanupPump;
    try std.testing.expect(pump.value.command == .pump);
    const resumed = try applyCleanup(&route, pump, .agreement);
    try std.testing.expect(resumed.execution_revision > held.execution_revision);
    try std.testing.expectEqual(.requested, resumed.outcome);
}

fn inspectRemoteWork(
    route: *Route,
    task: [16]u8,
    work_id: [32]u8,
    op_id: []const u8,
) !p.WorkState {
    const support = @import("workspace_test_support.zig");
    const a = route.fixture.arena.allocator();
    const ctrl_bytes = try (try route.at(0)).service.placementControl(a, op_id, task, .{
        .inspect = .{ .work = try support.workspaceRef(a, .work, work_id) },
    });
    const ctrl = (try Wire.decodeOwned(p.Signed(p.Control), a, ctrl_bytes)).value;
    const rep_bytes = try (try route.at(1)).service.placementExecuteControl(a, "home", ctrl);
    const report = (try Wire.decodeOwned(p.Signed(p.Report), a, rep_bytes)).value;
    try (try route.at(0)).service.placementApplyReport(a, task, p.controlId(ctrl.value), report);
    return report.value.work_state.?;
}

fn startMovedCancelledWork(route: *Route, task: [16]u8) !p.Signed(p.Control) {
    const support = @import("workspace_test_support.zig");
    const a = route.fixture.arena.allocator();
    const service = &(try route.at(0)).service;
    var builder = @import("horos").source.Builder.init(a);
    defer builder.deinit();
    const program = try @import("workspace_sources.zig").requestingDisposal(&builder);
    const encoded = try native.source_records.encode(a, program);
    const built = try service.workspaceCommand(a, "build-f1", task, .{
        .program = .{ .build = .{
            .source = .{ .json_text = .{ .bytes = encoded } },
            .source_kind = .source_records,
            .exposures = .{ .items = &.{.{ .effect = 0, .class = .observation }} },
        } },
    });
    const id = try support.nativeIdentity(built.program.?);
    const started = try service.workspaceStart(a, "start-f1", task, id, &.{}, .{});
    const work = (try service.workspaceWork(a, task, started.receipt.workspace.?)).value;
    try std.testing.expectEqual(.yielded, work.outcome_kind);
    try route.moveChild(0, 1, .{ .task = task, .work = work.id }, 1, 3);
    const home = &(try route.at(0)).service;
    const parent = (try home.task(a, task)).value;
    _ = try home.resumeTask(a, "finish-f1", task, parent.revision);
    try base.finish(home, route.fixture.parent, task);
    route.peers[1].channel = .{ .argv = &.{"/usr/bin/false"}, .remote_name = "home" };
    const bytes = try home.placementControl(a, "cancel-child-f1", task, .{ .cancel = .{
        .expected = .{
            .work = try support.workspaceRef(a, .work, work.id),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .reason = .{ .bytes = "stop" },
    } });
    return (try Wire.decodeOwned(p.Signed(p.Control), a, bytes)).value;
}

test "native_certification. remote cleanup respects explicit-only delegation and park advance" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const stop = try startMovedCancelledWork(&route, task);
    const work_id = stop.value.subject.work.?;
    const deferred = try applyCleanup(&route, stop, .deferred);
    try std.testing.expect(!deferred.explicitly_parked);
    {
        const remote = try route.at(1);
        const before = (try remote.service.workspaceWork(a, task, work_id)).value;
        _ = try remote.service.workspaceControl(
            a,
            "delegate-explicit-only",
            task,
            work_id,
            before.execution_revision,
            before.control_revision,
            .{ .delegate = .{ .continuation = .explicit_only, .stop = .terminal } },
        );
    }
    const delegated = try inspectRemoteWork(&route, task, work_id, "inspect-delegated");
    try std.testing.expect(delegated.explicitly_parked);
    try std.testing.expectEqual(null, try nextCleanup(&route, task));
    _ = try (try route.at(0)).service.requestCancel(a, "cancel-parent-f1", task, "stop");
    const cancel = (try nextCleanup(&route, task)) orelse return error.MissingCancellation;
    const re_deferred = try applyCleanup(&route, cancel, .deferred);
    try std.testing.expect(!re_deferred.explicitly_parked);
    {
        const remote = try route.at(1);
        const after_cancel = (try remote.service.workspaceWork(a, task, work_id)).value;
        _ = try remote.service.workspaceControl(
            a,
            "park-remote-f1",
            task,
            work_id,
            after_cancel.execution_revision,
            after_cancel.control_revision,
            .park,
        );
        const parked = (try remote.service.workspaceWork(a, task, work_id)).value;
        remote.owner().hold = true;
        remote.owner().probe.replay_allocator = std.testing.failing_allocator;
        _ = try remote.service.workspaceControl(
            a,
            "advance-after-park-f1",
            task,
            work_id,
            parked.execution_revision,
            parked.control_revision,
            .advance,
        );
        remote.owner().probe.replay_allocator = null;
    }
    const advanced = try inspectRemoteWork(&route, task, work_id, "inspect-advanced");
    try std.testing.expect(advanced.explicitly_parked);
    try std.testing.expectEqual(null, try nextCleanup(&route, task));
}

var executor_defer_failures: u32 = 0;

fn failExecutorRelease() anyerror!void {
    if (executor_defer_failures == 0) return;
    executor_defer_failures -= 1;
    return error.Busy;
}

fn moveYieldingCancellationChild(route: *Route, task: [16]u8) ![32]u8 {
    const support = @import("workspace_test_support.zig");
    const a = route.fixture.arena.allocator();
    const service = &(try route.at(0)).service;
    var builder = @import("horos").source.Builder.init(a);
    defer builder.deinit();
    const program = try @import("workspace_sources.zig").yieldingCancellation(&builder);
    const encoded = try native.source_records.encode(a, program);
    const built = try service.workspaceCommand(a, "build-cancel-child", task, .{
        .program = .{ .build = .{
            .source = .{ .json_text = .{ .bytes = encoded } },
            .source_kind = .source_records,
            .exposures = .{ .items = &.{} },
        } },
    });
    const id = try support.nativeIdentity(built.program.?);
    const started = try service.workspaceStart(a, "start-cancel-child", task, id, &.{}, .{});
    const work = (try service.workspaceWork(a, task, started.receipt.workspace.?)).value;
    try std.testing.expectEqual(.yielded, work.outcome_kind);
    try route.moveChild(0, 1, .{ .task = task, .work = work.id }, 1, 3);
    route.peers[1].channel = .{ .argv = &.{"/usr/bin/false"}, .remote_name = "home" };
    return work.id;
}

fn prepareExecutorCancel(
    route: *Route,
    task: [16]u8,
    work_id: [32]u8,
    via_remote: bool,
) !?p.Signed(p.Control) {
    const support = @import("workspace_test_support.zig");
    const a = route.fixture.arena.allocator();
    const before = (try (try route.at(1)).service.workspaceWork(a, task, work_id)).value;
    if (!via_remote) return null;
    const home = &(try route.at(0)).service;
    const bytes = try home.placementControl(a, "remote-cancel-child", task, .{ .cancel = .{
        .expected = .{
            .work = try support.workspaceRef(a, .work, work_id),
            .execution_revision = before.execution_revision,
            .control_revision = before.control_revision,
        },
        .reason = .{ .bytes = "remote-stop" },
    } });
    return (try Wire.decodeOwned(p.Signed(p.Control), a, bytes)).value;
}

fn verifyExecutorDeferredCancel(
    remote: anytype,
    a: std.mem.Allocator,
    task: [16]u8,
    work_id: [32]u8,
    explicit_park: bool,
) !void {
    const held = (try remote.service.workspaceWork(a, task, work_id)).value;
    try std.testing.expect(!held.terminal());
    try std.testing.expect(held.cancellation != null);
    try std.testing.expectEqual(.certification_deferred, held.blocker.?);
    try std.testing.expect(try remote.service.shutdownIncomplete(a));
    if (explicit_park) {
        _ = try remote.service.workspaceControl(
            a,
            "park-executor-cancel",
            task,
            work_id,
            held.execution_revision,
            held.control_revision,
            .park,
        );
        for (0..8) |_| try std.testing.expectEqual(.idle, try remote.service.pump(a));
        const still = (try remote.service.workspaceWork(a, task, work_id)).value;
        try std.testing.expect(!still.terminal());
        try std.testing.expectEqual(.parked, still.schedule);
        try remote.service.validateWorkspace(a, task);
        return;
    }
    for (0..64) |_| {
        _ = try remote.service.pump(a);
        const cur = (try remote.service.workspaceWork(a, task, work_id)).value;
        if (cur.terminal()) {
            try std.testing.expectEqual(.cancelled, cur.outcome_kind);
            try std.testing.expect(!try remote.service.shutdownIncomplete(a));
            try remote.service.validateWorkspace(a, task);
            return;
        }
    }
    return error.ExecutorDeferredCancelStranded;
}

fn executorDeferredCancelCase(via_remote: bool, explicit_park: bool) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const work_id = try moveYieldingCancellationChild(&route, task);
    const remote_cancel = try prepareExecutorCancel(&route, task, work_id, via_remote);
    const remote = try route.at(1);
    if (remote_cancel == null) {
        const before = (try remote.service.workspaceWork(a, task, work_id)).value;
        _ = try remote.service.workspaceControl(
            a,
            "claim-executor-child",
            task,
            work_id,
            before.execution_revision,
            before.control_revision,
            .{ .delegate = .{ .stop = .terminal, .continuation = .owner_scheduled } },
        );
        try std.testing.expect(remote.service.owned.items.len != 0);
    }
    executor_defer_failures = 1;
    defer executor_defer_failures = 0;
    remote.owner().probe.releasing = failExecutorRelease;
    defer remote.owner().probe.releasing = null;
    if (remote_cancel) |command| {
        const bytes = try remote.service.placementExecuteControl(a, "home", command);
        const report = (try Wire.decodeOwned(p.Signed(p.Report), a, bytes)).value;
        try std.testing.expectEqual(.observed, report.value.reply.disposition);
    } else {
        try remote.service.cancelOwned(a, "executor-shutdown", "host requested cancellation");
    }
    remote.owner().probe.releasing = null;
    try std.testing.expectEqual(@as(u32, 0), executor_defer_failures);
    try verifyExecutorDeferredCancel(remote, a, task, work_id, explicit_park);
}

test "native_certification. non-controller executor retries deferred child cancellation" {
    try executorDeferredCancelCase(false, false);
    try executorDeferredCancelCase(true, false);
    try executorDeferredCancelCase(true, true);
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

fn noticeCall(a: std.mem.Allocator, value: p.Request, id: native.json.Value) !native.json.Value {
    const json = native.json;
    var args = json.object();
    try json.put(a, &args, "request", try native.values.toJson(p.Request, a, value));
    var call = json.object();
    try json.put(a, &call, "jsonrpc", json.string("2.0"));
    try json.put(a, &call, "id", id);
    try json.put(a, &call, "method", json.string("placement"));
    try json.put(a, &call, "params", args);
    return call;
}

const FramedNoticeLink = struct {
    destination: *Site,
    fail_on_stage: ?usize = null,
    fail_on_chunk: ?usize = null,
    calls: usize = 0,
    notice_calls: usize = 0,
    stage_calls: usize = 0,
    chunk_calls: usize = 0,

    pub fn request(self: *@This(), a: std.mem.Allocator, value: p.Request) !native.json.Value {
        self.calls += 1;
        switch (value) {
            .notice => self.notice_calls += 1,
            .notice_stage => {
                self.stage_calls += 1;
                if (self.fail_on_stage) |stop| if (self.stage_calls == stop)
                    return error.PeerDisconnected;
            },
            .notice_chunk => {
                self.chunk_calls += 1;
                if (self.fail_on_chunk) |stop| if (self.chunk_calls == stop)
                    return error.PeerDisconnected;
            },
            else => {},
        }
        const json = native.json;
        const call = try noticeCall(a, value, json.string("18446744073709551615"));
        const encoded = try json.canonical(a, call);
        if (encoded.len + 1 > (native.protocol.Limits{}).frame_bytes) return error.FrameTooLarge;
        var parsed = try json.parse(a, encoded, .{});
        defer parsed.deinit();
        const params = json.get(parsed.value, "params") orelse return error.InvalidPeer;
        const raw_req = json.get(params, "request") orelse return error.InvalidPeer;
        const decoded = try native.values.fromJson(p.Request, a, raw_req);
        const result = try self.destination.service.placementRequest(a, decoded);
        var envelope = json.object();
        try json.put(a, &envelope, "jsonrpc", json.string("2.0"));
        try json.put(a, &envelope, "id", json.string("18446744073709551615"));
        try json.put(a, &envelope, "result", result);
        const reply_bytes = try json.frame(a, envelope);
        const limit = (native.protocol.Limits{}).frame_bytes;
        if (reply_bytes.len + 1 > limit) return error.FrameTooLarge;
        var parsed_reply = try json.parseAsset(a, reply_bytes, reply_bytes.len);
        defer parsed_reply.deinit();
        return json.copy(a, json.get(parsed_reply.value, "result") orelse return error.InvalidPeer);
    }
};

fn seedSiteFences(site: *Site, a: std.mem.Allocator, count: usize, tag: u8) !void {
    const owner = site.owner();
    const rows = try a.alloc(certification.Owner.Notice, count);
    defer a.free(rows);
    for (rows, 1..) |*entry, i| {
        var artifact: [32]u8 = @splat(tag);
        std.mem.writeInt(u64, artifact[0..8], i, .big);
        entry.* = .{
            .pair = .{ .artifact = artifact, .compiler = @splat(66), .code = @splat(27) },
            .witness = .{ .issuer = 11, .sequence = i, .step = 2, .field = 1 },
        };
    }
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    try owner.admitFences(rows);
    try site.namespace.commit("test.seed-fences");
}

fn prepareNoticePair(
    fixture: *Fixture,
    placed: *Placed,
    src_name: []const u8,
    dst_name: []const u8,
    source_count: usize,
    tag: u8,
) !p.PreparedNotice {
    const target = try identity(fixture, dst_name);
    var source: Site = undefined;
    try source.open(fixture, src_name, false);
    defer source.close(fixture);
    const task = try base.complete(
        &source.service,
        fixture.parent,
        "pair",
        base.text(base.marker),
    );
    try placed.configure(&source, target, task);
    try seedSiteFences(&source, fixture.parent, source_count, tag);
    return source.service.placementPreparedNotice(fixture.arena.allocator());
}

fn reconcileFramed(
    link: *FramedNoticeLink,
    a: std.mem.Allocator,
    peer: p.Site,
    prepared: p.PreparedNotice,
) !p.Signed(p.Notice) {
    return native.testing.placement_transport.reconcileThrough(
        link,
        a,
        peer,
        prepared.notice,
        prepared.transfer,
        null,
    );
}

fn expectFenceCount(site: *Site, parent: std.mem.Allocator, expected: usize) !void {
    const rows = try site.owner().fences(parent);
    defer parent.free(rows);
    try std.testing.expectEqual(expected, rows.len);
}

fn checkNoticeQuadrant(
    source_count: usize,
    destination_count: usize,
    expect_inline: bool,
    expect_chunks: bool,
) !void {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var placed: Placed = undefined;
    const prepared = try prepareNoticePair(
        &fixture,
        &placed,
        "notice-q-src",
        "notice-q-dst",
        source_count,
        71,
    );
    const received = received: {
        var destination: Site = undefined;
        try reopen(&fixture, &destination, "notice-q-dst", &placed.destination_config);
        defer destination.close(&fixture);
        try seedSiteFences(&destination, parent, destination_count, 72);
        var link: FramedNoticeLink = .{ .destination = &destination };
        const reply = try reconcileFramed(&link, a, placed.destination_peers[0].site, prepared);
        try std.testing.expectEqual(expect_inline, link.notice_calls != 0);
        try std.testing.expectEqual(expect_chunks, link.chunk_calls != 0);
        try expectFenceCount(&destination, parent, source_count + destination_count);
        break :received reply;
    };
    var source: Site = undefined;
    try reopen(&fixture, &source, "notice-q-src", &placed.source_config);
    defer source.close(&fixture);
    try source.service.placementNoticed(a, received);
    try expectFenceCount(&source, parent, source_count + destination_count);
}

test "native_certification_transfer. bounded placement notices reconcile all size combinations" {
    try checkNoticeQuadrant(1, 1, true, false);
    try checkNoticeQuadrant(1, 600, true, true);
    try checkNoticeQuadrant(3000, 1, false, true);
    try checkNoticeQuadrant(600, 600, false, true);
}

fn noticeBatchFrame(a: std.mem.Allocator, batch: native.json.Value) ![]const native.json.Value {
    const limits: native.protocol.Limits = .{};
    const encoded = try native.json.frame(a, batch);
    const parsed = try native.json.parseInto(a, encoded, .{
        .bytes = limits.frame_bytes - 1,
        .tokens = limits.json_tokens,
        .depth = limits.json_depth,
        .members = limits.object_members,
    });
    try std.testing.expectEqual(limits.batch_elements, parsed.array.items.len);
    return parsed.array.items;
}

fn noticeAcknowledgement(
    a: std.mem.Allocator,
    result: native.json.Value,
    staged: bool,
) !p.NoticeStageReply {
    const json = native.json;
    if (staged) return native.values.fromJson(p.NoticeStageReply, a, result);
    const body = json.get(result, "value") orelse return error.InvalidPeer;
    if (json.get(body, "fences") != null)
        return .{ .notice = try native.values.fromJson(p.Signed(p.Notice), a, result) };
    return .{ .transfer = try native.values.fromJson(p.Signed(p.NoticeTransfer), a, result) };
}

fn sendNoticeBatch(
    a: std.mem.Allocator,
    destination: *Site,
    batch: native.json.Value,
) ![]const native.json.Value {
    const json = native.json;
    const limits: native.protocol.Limits = .{};
    const calls = try noticeBatchFrame(a, batch);
    try native.protocol.batchPreflight(calls, limits);
    var client: native.client.Client(base.Types) = .{
        .service = &destination.service,
        .batch = true,
    };
    var replies: json.Value = .{ .array = .init(a) };
    for (calls) |call| {
        const admitted = native.protocol.admit(call, limits, true);
        try std.testing.expect(admitted == .call);
        const rpc = admitted.call;
        const result = try client.call(a, rpc.method, rpc.params);
        try replies.array.append(try native.protocol.response(a, rpc.id, result));
    }
    return noticeBatchFrame(a, replies);
}

fn noticeBatchChunk(
    a: std.mem.Allocator,
    destination: *Site,
    site: p.Site,
    digest: p.Digest,
) ![]const u8 {
    var link: FramedNoticeLink = .{ .destination = destination };
    const chunk = try link.request(a, .{ .notice_chunk = .{
        .site = site,
        .digest = digest,
        .offset = 0,
    } });
    return (try native.values.fromJson(Wire.Bytes(p.notice_chunk_bytes), a, chunk)).bytes;
}

fn checkNoticeBatch(
    destination: *Site,
    request: p.Request,
    expected: p.Signed(p.Notice),
) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = native.json;
    var batch: json.Value = .{ .array = .init(a) };
    for (0..(native.protocol.Limits{}).batch_elements) |i|
        try batch.array.append(try noticeCall(a, request, try json.number(a, i)));
    const bytes = try Wire.encodeOwned(p.Signed(p.Notice), a, expected);
    const digest = p.noticePayloadDigest(bytes);
    var pull = false;
    for (try sendNoticeBatch(a, destination, batch)) |reply| {
        const result = json.get(reply, "result") orelse return error.InvalidPeer;
        try std.testing.expect(try json.fits(a, result, json.projection_limits));
        switch (try noticeAcknowledgement(a, result, request == .notice_stage)) {
            .staged => return error.IncompleteNotice,
            .notice => |notice| try std.testing.expectEqualDeep(expected, notice),
            .transfer => |transfer| {
                try p.verify(p.NoticeTransfer, a, transfer, expected.value.site);
                try std.testing.expectEqualDeep(digest, transfer.value.digest);
                try std.testing.expectEqual(bytes.len, transfer.value.bytes);
                pull = true;
            },
        }
    }
    if (!pull) return;
    const site = switch (request) {
        .notice => |v| v.value.site,
        .notice_stage => |v| v.transfer.value.site,
        else => unreachable,
    };
    const received = try noticeBatchChunk(a, destination, site, digest);
    try std.testing.expectEqualSlices(u8, bytes, received);
}

fn stagedNoticeRequest(
    a: std.mem.Allocator,
    placed: *const Placed,
    notice: p.Signed(p.Notice),
) !p.Request {
    const payload = try Wire.encodeOwned(p.Signed(p.Notice), a, notice);
    return .{ .notice_stage = .{
        .transfer = try p.sign(p.NoticeTransfer, a, placed.source_key, .{
            .site = notice.value.site,
            .digest = p.noticePayloadDigest(payload),
            .bytes = payload.len,
        }),
        .offset = 0,
        .bytes = .{ .bytes = payload },
    } };
}

test "native_certification_transfer. batched placement notice acknowledgements fit one frame" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var placed: Placed = undefined;
    const sent = try prepareNoticePair(&fixture, &placed, "batch-src", "batch-dst", 1, 73);
    const staged = try stagedNoticeRequest(a, &placed, sent.notice);
    var destination: Site = undefined;
    try reopen(&fixture, &destination, "batch-dst", &placed.destination_config);
    defer destination.close(&fixture);
    for ([_]usize{ 30, 31, 64 }) |count| {
        try seedSiteFences(&destination, parent, count, 73);
        const expected = try destination.service.placementNotice(a);
        try std.testing.expectEqual(count, expected.value.fences.items.len);
        var link: FramedNoticeLink = .{ .destination = &destination };
        const single = try reconcileFramed(&link, a, placed.destination_peers[0].site, sent);
        try std.testing.expectEqualDeep(expected, single);
        try std.testing.expectEqual(count > 30, link.chunk_calls != 0);
        try checkNoticeBatch(&destination, .{ .notice = sent.notice }, expected);
        try checkNoticeBatch(&destination, staged, expected);
        try expectFenceCount(&destination, parent, count);
    }
}

test "native_certification_transfer. distinct same-peer notice snapshots survive batch retries" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const json = native.json;
    const size = (native.protocol.Limits{}).batch_elements;
    var placed: Placed = undefined;
    const sent = try prepareNoticePair(&fixture, &placed, "batch-src", "batch-dst", size, 74);
    const source = sent.notice.value.site;
    const incoming = sent.notice.value.fences.items;
    try std.testing.expectEqual(size, incoming.len);
    var destination: Site = undefined;
    try reopen(&fixture, &destination, "batch-dst", &placed.destination_config);
    defer destination.close(&fixture);
    try seedSiteFences(&destination, parent, 30, 75);
    const initial = try destination.service.placementNotice(a);
    try std.testing.expectEqual(@as(usize, 30), initial.value.fences.items.len);
    const expected = try std.mem.concat(a, native.testing.state.ArchiveFence, &.{
        initial.value.fences.items,
        incoming,
    });
    var batch: json.Value = .{ .array = .init(a) };
    for (0..size) |i| {
        const notice = try p.sign(p.Notice, a, placed.source_key, .{
            .site = source,
            .fences = .{ .items = incoming[i..][0..1] },
        });
        const request: p.Request = if (i % 2 == 0)
            .{ .notice = notice }
        else
            try stagedNoticeRequest(a, &placed, notice);
        try batch.array.append(try noticeCall(a, request, try json.number(a, i)));
    }
    const replies = try sendNoticeBatch(a, &destination, batch);
    try expectFenceCount(&destination, parent, 30 + size);
    for (0..2) |_| {
        for (replies, 0..) |reply, i| {
            const id = json.get(reply, "id") orelse return error.InvalidPeer;
            try std.testing.expect(native.protocol.equalId(try json.number(a, i), id));
            const result = json.get(reply, "result") orelse return error.InvalidPeer;
            try std.testing.expect(try json.fits(a, result, json.projection_limits));
            const ack = try noticeAcknowledgement(a, result, i % 2 != 0);
            try std.testing.expect(ack == .transfer);
            try p.verify(p.NoticeTransfer, a, ack.transfer, initial.value.site);
            const transfer = ack.transfer.value;
            const bytes = try noticeBatchChunk(a, &destination, source, transfer.digest);
            try std.testing.expectEqual(transfer.bytes, bytes.len);
            try std.testing.expectEqualDeep(transfer.digest, p.noticePayloadDigest(bytes));
            var decoded = try Wire.decodeOwned(p.Signed(p.Notice), a, bytes);
            defer decoded.deinit();
            try p.verify(p.Notice, a, decoded.value, initial.value.site);
            const fences = decoded.value.value.fences.items;
            try std.testing.expectEqual(31 + i, fences.len);
            for (expected[0..fences.len]) |wanted| {
                for (fences) |actual| {
                    if (Wire.eql(wanted, actual)) break;
                } else return error.MissingFence;
            }
        }
    }
}

test "native_certification_transfer. interrupted chunked notices retry without partial installs" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var placed: Placed = undefined;
    const first = try prepareNoticePair(
        &fixture,
        &placed,
        "notice-retry-src",
        "notice-retry-dst",
        600,
        81,
    );
    const grown = grown: {
        var source: Site = undefined;
        try reopen(&fixture, &source, "notice-retry-src", &placed.source_config);
        defer source.close(&fixture);
        try seedSiteFences(&source, parent, 5, 83);
        break :grown try source.service.placementPreparedNotice(a);
    };
    const peer = placed.destination_peers[0].site;
    const received = received: {
        var destination: Site = undefined;
        try reopen(&fixture, &destination, "notice-retry-dst", &placed.destination_config);
        defer destination.close(&fixture);
        try seedSiteFences(&destination, parent, 600, 82);
        var fail_upload: FramedNoticeLink = .{ .destination = &destination, .fail_on_stage = 2 };
        try std.testing.expectError(
            error.PeerDisconnected,
            reconcileFramed(&fail_upload, a, peer, first),
        );
        try std.testing.expectEqual(@as(usize, 2), fail_upload.stage_calls);
        try expectFenceCount(&destination, parent, 600);

        var fail_pull: FramedNoticeLink = .{ .destination = &destination, .fail_on_chunk = 2 };
        try std.testing.expectError(
            error.PeerDisconnected,
            reconcileFramed(&fail_pull, a, peer, grown),
        );
        try std.testing.expectEqual(@as(usize, 2), fail_pull.chunk_calls);
        var clean: FramedNoticeLink = .{ .destination = &destination };
        const reply = try reconcileFramed(&clean, a, peer, grown);
        try expectFenceCount(&destination, parent, 1205);
        break :received reply;
    };
    var source: Site = undefined;
    try reopen(&fixture, &source, "notice-retry-src", &placed.source_config);
    defer source.close(&fixture);
    try expectFenceCount(&source, parent, 605);
    try source.service.placementNoticed(a, received);
    try expectFenceCount(&source, parent, 1205);
}

test "native_certification_transfer. chunked notice admission rejects forgery and snapshot mixing" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var placed: Placed = undefined;
    const prepared = try prepareNoticePair(
        &fixture,
        &placed,
        "notice-forged-src",
        "notice-forged-dst",
        600,
        91,
    );
    const transfer = prepared.transfer.?;
    const raw = try Wire.encodeOwned(p.Signed(p.Notice), a, prepared.notice);

    var destination: Site = undefined;
    try reopen(&fixture, &destination, "notice-forged-dst", &placed.destination_config);
    defer destination.close(&fixture);
    var forged = transfer;
    forged.value.digest[0] ^= 1;
    try std.testing.expectError(
        error.SignatureVerificationFailed,
        destination.service.placementRequest(a, .{ .notice_stage = .{
            .transfer = forged,
            .offset = 0,
            .bytes = .{ .bytes = raw[0..p.notice_chunk_bytes] },
        } }),
    );
    const bad = try a.dupe(u8, raw);
    bad[bad.len - 1] ^= 1;
    var off: usize = 0;
    while (off < bad.len) {
        const len = @min(p.notice_chunk_bytes, bad.len - off);
        const call = destination.service.placementRequest(a, .{ .notice_stage = .{
            .transfer = transfer,
            .offset = off,
            .bytes = .{ .bytes = bad[off..][0..len] },
        } });
        if (off + len == bad.len) {
            try std.testing.expectError(error.InvalidTransfer, call);
        } else _ = try call;
        off += len;
    }
    try std.testing.expectError(
        error.InvalidTransfer,
        destination.service.placementRequest(a, .{ .notice_chunk = .{
            .site = placed.source_peers[0].site,
            .digest = @splat(9),
            .offset = 0,
        } }),
    );
    const dst_fences = try destination.owner().fences(parent);
    defer parent.free(dst_fences);
    try std.testing.expectEqual(@as(usize, 0), dst_fences.len);
}

pub fn checkSharedTransfer() !void {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var task: [16]u8 = undefined;
    var job: certification.Job = undefined;
    const bundle = bundle: {
        var source: Site = undefined;
        try source.open(&fixture, "source", true);
        defer source.close(&fixture);
        task = try base.complete(&source.service, a, "exposed", base.text("plain"));
        try source.namespace.store.begin();
        job = try base.seedSharedTransfer(source.owner(), task);
        try source.namespace.commit("test.shared");
        break :bundle try exportTask(&fixture, &source, task, "overlap.bundle");
    };
    var destination: Site = undefined;
    try destination.open(&fixture, "destination", false);
    defer destination.close(&fixture);
    try importTask(&fixture, &destination, bundle);
    const owner = destination.owner();
    const zero: certification.Subject = .{ .task = task, .work = @splat(0) };
    try destination.namespace.store.begin();
    defer destination.namespace.store.rollback();
    for ([_]u8{ 1, 2, 3, 4, 5, 6, 7 }) |index| {
        job.pair.code = @splat(index);
        const carried = (try owner.exposure(zero, job.pair.toPair())).?;
        const multiple: u64 = if (index < 5) 2 else 1;
        const shared = if (index == 2 or index == 7) 0 else multiple;
        try std.testing.expectEqual(shared, carried.shared);
        try std.testing.expectEqual(multiple, carried.unchecked);
    }
    try owner.activateController(task, @splat(0), @splat(16));
    for ([_]u8{ 2, 1, 3, 4 }) |index| {
        job.pair.code = @splat(index);
        const value = (try owner.exposure(zero, job.pair.toPair())).?;
        try std.testing.expectEqual(if (index == 2) @as(u64, 4) else 2, value.unchecked);
        try std.testing.expectEqual(1, value.first);
        try std.testing.expectEqual(2, value.last);
    }
    for ([_]u8{ 5, 6, 7 }) |index| {
        job.pair.code = @splat(index);
        const value = (try owner.exposure(zero, job.pair.toPair())).?;
        try std.testing.expectEqual(if (index == 7) @as(u64, 2) else 1, value.unchecked);
        try std.testing.expectEqual(job.revision, value.first);
        try std.testing.expectEqual(job.revision, value.last);
    }
}

test "native_certification. transfer preserves shared coverage and independent equals" {
    try checkSharedTransfer();
}

fn eligibleRoot(site: *Site) !certification.Pair {
    const owner = site.owner();
    const guest = try owner.host.derive(site.service.roots.source().prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(guest));
    const pair = (try Certification.planned(owner.host, guest)).?;
    var state = try owner.pairState(pair);
    try completeProbation(site, &state);
    return pair;
}

fn completeProbation(site: *Site, state: *certification.PairState) !void {
    const more = certification.probation - state.compared_publications;
    state.compared_publications += more;
    state.publications += more;
    state.ordinal += more;
    state.mandatory += more;
    state.agreements += more;
    state.first32_publications_compared += more;
    state.first32_end_ordinal = state.ordinal;
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    try site.namespace.store.putCertification(
        @backingInt(certification.Kind.pair),
        std.mem.asBytes(&state.pair),
        std.mem.asBytes(state),
    );
    try site.namespace.commit("test.checked-pair");
}

fn returnedSelection(legs: u8, warm: bool) !void {
    try movedSelection(legs, warm, false);
}

fn movedSelection(legs: u8, warm: bool, replace: bool) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const subject: certification.Subject = .{ .task = task };
    const origin = try route.at(0);
    const initial_owner = origin.owner();
    const pair = try eligibleRoot(origin);
    initial_owner.frozen = std.time.ns_per_s;
    const first = try initial_owner.adaptive(subject, pair, 10, initial_owner.now());
    try std.testing.expectEqual(null, first);
    initial_owner.frozen = initial_owner.now() + 20 * std.time.ns_per_s;
    var key = (try initial_owner.adaptive(subject, pair, 10, initial_owner.now())).?;
    const reserve = (try initial_owner.ledger(task)).reserved;
    try std.testing.expectEqual(10, reserve);
    var data = try base.armedRecord(a, initial_owner, origin.service.roots.source(), key);
    for (0..legs) |i| try route.move(i % 2, 1 - i % 2, task, @intCast(i + 1));
    const home = try route.at(legs % 2);
    if (legs % 2 != 0) try std.testing.expectEqual(pair, try eligibleRoot(home));
    const owner = home.owner();
    if (warm) {
        owner.frozen = std.time.ns_per_s;
        const unfunded = std.math.maxInt(u64);
        try std.testing.expectEqual(null, try owner.adaptive(subject, pair, unfunded, owner.now()));
    }
    try std.testing.expectEqual(key, (try owner.selection(task)).?.key);
    try std.testing.expectEqual(reserve, (try owner.ledger(task)).reserved);
    if (replace) {
        const previous = key;
        key = for (0..8) |_| {
            owner.frozen = owner.now() + 100 * std.time.ns_per_s;
            if (try owner.adaptive(subject, pair, reserve, owner.now())) |next| break next;
        } else return error.CarriedSelectionHeld;
        try std.testing.expect(!Wire.eql(key, previous));
        data = try base.armedRecord(a, owner, home.service.roots.source(), key);
    }
    try home.namespace.store.begin();
    defer home.namespace.store.rollback();
    try owner.settle(subject, 1, .{
        .pair = pair,
        .attempt = .{ .key = key, .pair = pair, .record = data },
    }, home.service.roots.source(), null);
    try home.namespace.commit("test.pending-selection");
    const jobs = try owner.jobs(a);
    const job = for (jobs) |job| {
        if (Wire.eql(job.key, key)) break job;
    } else return error.MissingSettledSelection;
    try std.testing.expectEqual(.adaptive, job.obligation);
    try std.testing.expectEqual(reserve, job.estimate);
    const charged = try base.taskStream(&home.namespace, task, pair);
    try std.testing.expectEqual(reserve, charged.totalServed());
    const contender = std.mem.zeroes(certification.Pair);
    owner.frozen = std.time.ns_per_s;
    const initial = try owner.adaptive(.{ .task = task }, contender, 1, owner.now());
    try std.testing.expectEqual(null, initial);
    owner.frozen = owner.now() + std.time.ns_per_s;
    _ = try owner.adaptive(.{ .task = task }, contender, 1, owner.now()) orelse
        return error.ReturnedReservationBlocked;
    const stream = try base.taskStream(&home.namespace, task, pair);
    try std.testing.expectEqual(0, stream.totalServed());
}

test "native_certification. a returned pending selection yields before the first slice" {
    try returnedSelection(2, false);
    try returnedSelection(1, true);
    try returnedSelection(0, false);
}

test "native_certification. a fresh selection settles after replacing a pending arrival" {
    try movedSelection(1, false, true);
    try movedSelection(1, true, true);
}

const PublicationHistory = struct {
    const Claim = struct {
        revision: u64,
        members: [3]bool = @splat(false),
        state: enum { pending, fixed, credited },
    };

    const Coverage = struct {
        uses: u64 = 0,
        inherited: u64 = 0,
        suspect: bool = false,
    };

    const law = "docs/native-single-binary.md#publication-coverage";
    const witness = certification.Witness{ .issuer = 18, .sequence = 12, .step = 1 };
    const root = 0;

    site: *Site,
    task: [16]u8,
    children: [2]u8,
    job: certification.Job,
    claims: [6]Claim = undefined,
    length: usize = 0,
    rows: [3]Coverage = @splat(.{}),

    fn subject(self: *const PublicationHistory, index: usize) certification.Subject {
        return .{
            .task = self.task,
            .work = if (index == root) null else @splat(self.children[index - 1]),
        };
    }

    fn add(self: *PublicationHistory, index: usize, revision: u64, pending: bool) !void {
        const owner = self.site.owner();
        const target = self.subject(index);
        const pair = self.job.pair.toPair();
        if (pending) {
            var row: certification.Exposure = .{
                .task = target.task,
                .pair = self.job.pair,
                .work = self.job.work,
                .has_work = self.job.has_work,
                .uses = 1,
            };
            try owner.inheritExposure(target, pair, &row, .{}, self.job);
        } else {
            try owner.settle(target, revision, .{
                .pair = pair,
                .attempt = null,
            }, self.site.service.roots.source(), null);
        }
        const claim = &self.claims[self.length];
        claim.* = .{ .revision = revision, .state = if (pending) .pending else .fixed };
        claim.members[index] = true;
        self.rows[index].uses += 1;
        self.length += 1;
        try self.check();
    }

    fn outstanding(self: *const PublicationHistory, index: usize) bool {
        for (self.claims[0..self.length]) |claim| {
            if (claim.members[index] and claim.state != .credited) return true;
        }
        return false;
    }

    fn activate(self: *PublicationHistory, residual: usize, boot: usize) !void {
        try self.site.owner().activateController(
            self.task,
            self.subject(residual).work.?,
            self.subject(boot).work.?,
        );
        const before = self.rows;
        const out = self.outstanding(root) or before[root].suspect;
        const into = self.outstanding(boot) or before[boot].suspect;
        for (self.claims[0..self.length]) |*claim| {
            const was = claim.members;
            if (out and was[root]) claim.members[residual] = true;
            if (into and was[boot]) claim.members[root] = true;
            if (claim.state != .fixed) continue;
            for (claim.members, was, &self.rows) |has, had, *row| {
                if (has and !had) row.inherited += 1;
            }
        }
        if (out) {
            self.rows[residual].uses += before[root].uses;
            self.rows[residual].suspect = before[residual].suspect or before[root].suspect;
        }
        if (into) {
            self.rows[root].uses += before[boot].uses;
            self.rows[root].suspect = before[root].suspect or before[boot].suspect;
        }
        try self.check();
    }

    fn resolve(self: *PublicationHistory, agreement: bool) !void {
        try self.site.owner().releaseExposure(self.job, agreement);
        self.claims[0].state = if (agreement) .credited else .fixed;
        try self.check();
    }

    fn fence(self: *PublicationHistory) !void {
        try self.site.owner().importFence(self.job.pair.toPair(), witness);
        for (&self.rows, 0..) |*row, index| {
            if (self.outstanding(index)) row.suspect = true;
        }
        try self.check();
    }

    fn check(self: *const PublicationHistory) !void {
        const owner = self.site.owner();
        for (self.rows, 0..) |expected, index| {
            const target = self.subject(index);
            const actual = try owner.exposure(target, self.job.pair.toPair());
            if (expected.uses == 0) {
                try std.testing.expectEqual(null, actual);
                continue;
            }
            const row = actual orelse return error.MissingExposure;
            var count: u64 = 0;
            var low: u64 = std.math.maxInt(u64);
            var high: u64 = 0;
            for (self.claims[0..self.length]) |claim| {
                if (!claim.members[index] or claim.state == .credited) continue;
                count += 1;
                low = @min(low, claim.revision);
                high = @max(high, claim.revision);
            }
            try std.testing.expectEqual(expected.uses, row.uses);
            try std.testing.expectEqual(expected.inherited, row.inherited);
            try std.testing.expectEqual(count, row.unchecked);
            try std.testing.expectEqual(if (count == 0) 0 else low, row.first);
            try std.testing.expectEqual(high, row.last);
            try std.testing.expectEqual(expected.suspect, row.suspect == 1);
            try std.testing.expectEqual(expected.suspect, try owner.suspected(target));
            if (expected.suspect) try std.testing.expectEqual(witness, row.witness);
        }
    }

    fn run(site: *Site, task: [16]u8, seed: usize) !void {
        errdefer std.debug.print("{s} seed={d}\n", .{ law, seed });
        const a: u8 = if (seed & 1 == 0) 0 else 9;
        const b: u8 = 17;
        const selected = (seed / 2) % 3;
        const work: ?[32]u8 = switch (selected) {
            root => null,
            1 => @splat(a),
            else => @splat(b),
        };
        var model: PublicationHistory = .{
            .site = site,
            .task = task,
            .children = .{ a, b },
            .job = base.forkPublication(task, work),
        };
        const plan = seed / 6;
        const boundary = (plan / 8) % 3;
        const agree = (plan / 24) & 1 == 1;
        const store = &site.namespace.store;
        try store.begin();
        defer store.rollback();
        try model.add(selected, model.job.revision, true);
        for (0..3) |i| {
            if ((plan >> @intCast(i)) & 1 != 0)
                try model.add(i, if (i == selected) 5 else 4, false);
        }
        if (boundary == 0) try model.resolve(agree);
        try model.activate(1, 2);
        if (boundary == 1) try model.resolve(agree);
        try model.add((selected + 1) % 3, 7, false);
        if (plan >= 48) try model.fence();
        try model.activate(2, 1);
        if (boundary == 2) try model.resolve(agree);
        if (plan < 48) try model.fence();
    }
};

pub fn publicationHistories(start: usize, stride: usize) !void {
    try std.testing.expect(start < 576 and stride != 0);
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, "forward", false);
    defer site.close(&fixture);
    const task = try base.complete(&site.service, fixture.parent, "model", base.text("plain"));
    var seed = start;
    while (seed < 576) : (seed += stride) {
        try PublicationHistory.run(&site, task, seed);
        try std.testing.expectEqual(null, try site.owner().exposure(
            .{ .task = task },
            base.forkPublication(task, null).pair.toPair(),
        ));
    }
}

test "native_certification. publication histories preserve membership through returning copies" {
    try publicationHistories(0, 1);
}

fn compareReturning(site: *Site, job: certification.Job, agree: bool) !void {
    const owner = site.owner();
    try std.testing.expectEqual(job.key, (try base.onlyJob(owner)).key);
    if (!agree) owner.probe.verdict = incompleteStaged;
    defer owner.probe.verdict = null;
    try std.testing.expectEqual(1, try base.drain(&site.service));
    const state = try owner.pairState(job.pair.toPair());
    try std.testing.expectEqual(1, if (agree) state.agreements else state.incomplete);
}

fn returnToRoot(site: *Site, task: [16]u8) !void {
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    try site.owner().activateController(task, @splat(17), @splat(9));
    try site.namespace.commit("test.return");
}

fn returningReplay(early: bool, agree: bool) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    var job: certification.Job = undefined;
    const bundle = blk: {
        try site.open(&fixture, "source", false);
        defer site.close(&fixture);
        const task = try base.submit(&site.service, fixture.parent, "return", base.text("plain"));
        job = try base.onlyJob(site.owner());
        try std.testing.expectEqual(task, job.task);
        try std.testing.expect(job.outcome == .publication and job.has_work == 0);
        try site.namespace.store.begin();
        defer site.namespace.store.rollback();
        try site.owner().activateController(task, @splat(9), @splat(17));
        try site.owner().settle(.{ .task = task, .work = @splat(9) }, job.revision, .{
            .pair = job.pair.toPair(),
            .attempt = null,
        }, site.service.roots.source(), null);
        try site.namespace.commit("test.copy");
        if (early) try compareReturning(&site, job, agree);
        break :blk if (agree) null else try exportTask(&fixture, &site, task, "return.bundle");
    };
    if (bundle) |path| {
        const task = job.task;
        var copy: Site = undefined;
        try copy.open(&fixture, "copy", false);
        defer copy.close(&fixture);
        try importTask(&fixture, &copy, path);
        try std.testing.expectEqual(0, try base.drain(&copy.service));
        try returnToRoot(&copy, task);
        const root = (try copy.owner().exposure(job.subject(), job.pair.toPair())).?;
        try std.testing.expectEqual(2, root.inherited);
        try std.testing.expectEqual(2, root.unchecked);
    }
    {
        try site.open(&fixture, "source", false);
        defer site.close(&fixture);
        try returnToRoot(&site, job.task);
        if (!early) try compareReturning(&site, job, agree);
    }
    try site.open(&fixture, "source", false);
    defer site.close(&fixture);
    const pair = job.pair.toPair();
    const root = (try site.owner().exposure(job.subject(), pair)).?;
    try std.testing.expectEqual(3, root.uses);
    try std.testing.expectEqual(1, root.inherited);
    try std.testing.expectEqual(if (agree) @as(u64, 1) else 2, root.unchecked);
    try std.testing.expectEqual(job.revision, root.first);
    try std.testing.expectEqual(job.revision, root.last);
    const child: certification.Subject = .{ .task = job.task, .work = @splat(9) };
    const returned = (try site.owner().exposure(child, pair)).?;
    try std.testing.expectEqual(2, returned.uses);
    try std.testing.expectEqual(root.unchecked, returned.unchecked);
    try std.testing.expectEqual(0, try base.drain(&site.service));
}

test "native_certification. a returning replay preserves independent use across reopen" {
    for ([_]bool{ false, true }) |early| {
        try returningReplay(early, false);
        try returningReplay(early, true);
    }
}

fn archiveAtLimit(shared: u64, work: bool, revision: u64, digest: u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const saved = blk: {
        var site: Site = undefined;
        try site.open(&fixture, "source", false);
        defer site.close(&fixture);
        const task = try base.complete(&site.service, fixture.parent, "limits", base.text("plain"));
        const owner = site.owner();
        const root: certification.Subject = .{ .task = task };
        const child: certification.Subject = .{ .task = task, .work = @splat(digest) };
        const pair = base.forkPublication(task, null).pair;
        try site.namespace.store.begin();
        defer site.namespace.store.rollback();
        try owner.putExposure(root, pair.toPair(), .{
            .task = task,
            .pair = pair,
            .first = 2,
            .last = 2,
            .uses = shared,
            .unchecked = shared,
            .inherited = shared,
        });
        try owner.activateController(task, child.work.?, @splat(17));
        try owner.settle(if (work) child else root, revision, .{
            .pair = pair.toPair(),
            .attempt = null,
        }, site.service.roots.source(), null);
        try site.namespace.commit("test.coverage");
        const bundle = try exportTask(&fixture, &site, task, "saturated.bundle");
        break :blk .{ .root = root, .child = child, .pair = pair, .bundle = bundle };
    };
    var copy: Site = undefined;
    try copy.open(&fixture, "copy", false);
    defer copy.close(&fixture);
    try importTask(&fixture, &copy, saved.bundle);
    for ([_]certification.Subject{ saved.root, saved.child }) |subject| {
        const row = (try copy.owner().exposure(subject, saved.pair.toPair())).?;
        const added = (subject.work != null) == work;
        try std.testing.expectEqual(shared +| @as(u64, @intFromBool(added)), row.unchecked);
        try std.testing.expectEqual(if (subject.work != null) shared else 0, row.shared);
        try std.testing.expectEqual(if (added) @min(2, revision) else 2, row.first);
        try std.testing.expectEqual(if (added) @max(2, revision) else 2, row.last);
    }
}

test "native_certification. shared counts at the limit keep independent revision bounds" {
    try archiveAtLimit(std.math.maxInt(u64), true, 3, 0);
    try archiveAtLimit(std.math.maxInt(u64), false, 1, 9);
    try archiveAtLimit(std.math.maxInt(u64) - 1, true, 3, 9);
}

const JointHistory = struct {
    const Exchange = struct { command: p.Signed(p.Control), report: p.Signed(p.Report) };
    const workspaceRef = @import("workspace_test_support.zig").workspaceRef;

    route: *Route,
    child: p.Subject,
    executor: usize = 0,
    model: History.Model = .{},
    checkpoint: ?native.testing.state.Reference = null,
    occurrence: ?p.Digest = null,

    fn controlRevision(self: *const JointHistory) u64 {
        return if (self.model.work == .cancelling or self.model.work == .cancelled) 2 else 1;
    }

    fn observe(self: *JointHistory, a: std.mem.Allocator, published: bool) !void {
        const site = try self.route.at(self.executor);
        const row = (try site.service.workspaceWork(a, self.child.task, self.child.work.?)).value;
        const m = self.model;
        const asking = m.work == .asked or m.work == .cancelling;
        const done = m.work == .cancelled;
        const outcome: @FieldType(p.WorkState, "outcome") = if (done)
            .cancelled
        else if (asking)
            .requested
        else
            .yielded;
        try std.testing.expectEqual(outcome, row.outcome_kind);
        try std.testing.expectEqual(self.controlRevision(), row.control_revision);
        try std.testing.expectEqual(done, row.cancellation_applied);
        try std.testing.expectEqual(asking, row.current_occurrence != null);
        try std.testing.expectEqual(m.work == .cancelling or done, row.cancellation != null);
        if (row.cancellation) |reason| try std.testing.expectEqualStrings("stop", reason.bytes);
        if (m.deferred) {
            try base.expectDeferredAt(row, m.revision);
        } else try base.expectPublishedAt(row, m.revision);
        if (!published) {
            try std.testing.expectEqualDeep(self.checkpoint.?, row.checkpoint);
            try std.testing.expectEqual(self.occurrence, row.current_occurrence);
        }
        self.checkpoint = row.checkpoint;
        self.occurrence = row.current_occurrence;
    }

    fn exchange(
        self: *JointHistory,
        a: std.mem.Allocator,
        name: []const u8,
        work: Wire.workspace.Work,
    ) !Exchange {
        const home = &(try self.route.at(0)).service;
        const wire = try home.placementControl(a, name, self.child.task, work);
        const command = (try Wire.decodeOwned(p.Signed(p.Control), a, wire)).value;
        try std.testing.expectEqualDeep(self.child, command.value.subject);
        const executor = self.route.peers[self.executor].site;
        try std.testing.expectEqualDeep(executor, command.value.executor);
        try std.testing.expectEqual(1, command.value.custody_epoch);
        const remote = try self.route.at(self.executor);
        remote.owner().probe.releasing = base.exhaustRelease;
        defer remote.owner().probe.releasing = null;
        const bytes = try remote.service.placementExecuteControl(a, "home", command);
        const report = (try Wire.decodeOwned(p.Signed(p.Report), a, bytes)).value;
        try p.matchReport(a, command.value, &.{}, report);
        try std.testing.expectEqual(.observed, report.value.reply.disposition);
        const state = report.value.work_state orelse return error.MissingWorkState;
        try std.testing.expectEqual(self.model.revision, state.execution_revision);
        try std.testing.expectEqual(self.controlRevision(), state.control_revision);
        try std.testing.expectEqual(self.model.work == .cancelled, state.cleanup_complete);
        const row = (try remote.service.workspaceWork(a, self.child.task, self.child.work.?)).value;
        try std.testing.expectEqual(row.outcome_kind, state.outcome);
        try std.testing.expectEqualDeep(row.cancellation, state.cancellation);
        return .{ .command = command, .report = report };
    }

    fn apply(self: *JointHistory, a: std.mem.Allocator, pair: Exchange, done: bool) !void {
        const site = try self.route.at(0);
        const home = &site.service;
        const id = p.controlId(pair.command.value);
        try home.placementApplyReport(a, self.child.task, id, pair.report);
        const head = try site.namespace.sealedHead();
        try home.placementApplyReport(a, self.child.task, id, pair.report);
        try std.testing.expectEqual(head, try site.namespace.sealedHead());
        try std.testing.expectEqual(done, try home.associatedWorkDisposed(a, self.child.task));
    }

    fn transfer(self: *JointHistory, a: std.mem.Allocator, to: usize) !Exchange {
        const task = self.child.task;
        const id = self.child.work.?;
        const before = try self.route.site.service.placementCut(a, self.child);
        try self.route.moveChild(0, to, self.child, 1, 3);
        self.executor = to;
        const home = &(try self.route.at(0)).service;
        try std.testing.expectError(error.CustodyNotLocal, home.workspaceControl(
            a,
            "departed",
            task,
            id,
            self.model.revision,
            self.controlRevision(),
            .advance,
        ));
        try self.observe(a, false);
        const remote = &(try self.route.at(to)).service;
        try std.testing.expectEqualDeep(before, try remote.placementCut(a, self.child));
        const parent = (try remote.task(a, task)).value;
        try std.testing.expectError(
            error.CustodyNotLocal,
            remote.resumeTask(a, "copy", task, parent.revision),
        );
        const delayed = try self.exchange(a, "inspect", .{ .inspect = .{
            .work = try workspaceRef(a, .work, id),
        } });
        const controller = &(try self.route.at(0)).service;
        const root: p.Subject = .{ .task = task };
        const cut = try controller.placementCut(a, root);
        try std.testing.expectError(
            error.UnsettledRemoteControl,
            controller.placementFreeze(a, root, Route.names[3 - to], cut, @splat(4)),
        );
        return delayed;
    }

    fn turn(self: *JointHistory, action: History.Action, index: usize) !void {
        var arena = std.heap.ArenaAllocator.init(self.route.fixture.parent);
        defer arena.deinit();
        const a = arena.allocator();
        const name = try std.fmt.allocPrint(a, "turn-{d}", .{index});
        const expected: Wire.workspace.Expected = .{
            .work = try workspaceRef(a, .work, self.child.work.?),
            .execution_revision = self.model.revision,
            .control_revision = self.controlRevision(),
        };
        const cancel = action == .cancel or action == .defer_cancel;
        const command: Wire.workspace.Work = if (cancel)
            .{ .cancel = .{ .expected = expected, .reason = .{ .bytes = "stop" } } }
        else
            .{ .advance = expected };
        self.model.completed(action);
        base.release_failures = @intFromBool(self.model.deferred);
        defer base.release_failures = 0;
        if (self.executor == 0) {
            const site = try self.route.at(0);
            site.owner().probe.releasing = base.exhaustRelease;
            defer site.owner().probe.releasing = null;
            const reply = try site.service.workspaceCommand(a, name, self.child.task, .{
                .work = command,
            });
            try std.testing.expectEqual(.observed, reply.disposition);
        } else {
            const pair = try self.exchange(a, name, command);
            try self.apply(a, pair, false);
        }
        try std.testing.expectEqual(0, base.release_failures);
        try self.observe(a, !self.model.deferred);
    }
};

fn jointHistory(tape: *History.Tape, steps: u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const child = try startYieldingChild(&route, task, true);
    var walk: JointHistory = .{ .route = &route, .child = child };
    walk.model.completed(.start);
    try walk.observe(a, true);
    var delayed: ?JointHistory.Exchange = null;
    for (0..@as(usize, steps) + 3) |index| {
        const options: []const ?History.Action = switch (walk.model.work) {
            .yielded => if (delayed == null)
                &.{ null, .advance, .defer_turn }
            else
                &.{ .advance, .defer_turn },
            .asked => if (delayed == null)
                &.{ null, .defer_cancel }
            else
                &.{ .cancel, .defer_cancel },
            .cancelling => if (delayed == null) &.{null} else &.{.advance},
            .cancelled => break,
            else => unreachable,
        };
        const pick = if (index < steps and options.len > 1) try tape.choose(options.len) else 0;
        if (options[pick]) |action| {
            try walk.turn(action, index);
        } else delayed = try walk.transfer(a, 1 + try tape.choose(2));
    }
    try std.testing.expectEqual(.cancelled, walk.model.work);
    const old = delayed.?;
    route.close();
    const remote = &(try route.at(walk.executor)).service;
    const bytes = try remote.placementExecuteControl(a, "home", old.command);
    const replay = (try Wire.decodeOwned(p.Signed(p.Report), a, bytes)).value;
    try std.testing.expectEqualDeep(old.report, replay);
    try walk.observe(a, false);
    try remote.validateWorkspace(a, task);
    try walk.apply(a, old, true);
    route.close();
    const home = &(try route.at(0)).service;
    try std.testing.expect(try home.associatedWorkDisposed(a, task));
    const parent = (try home.task(a, task)).value;
    _ = try home.resumeTask(a, "continue", task, parent.revision);
    try base.finish(home, fixture.parent, task);
    const finished = (try home.task(a, task)).value;
    try std.testing.expectEqual(.completed, finished.outcome_kind);
    try std.testing.expect(try home.taskCleanupComplete(a, finished));
}

test "native_certification. E5 C3 remote observed_attempt ignores decided and parked work stages" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const stop = try startMovedCancelledWork(&route, task);
    const work_id = stop.value.subject.work.?;
    const deferred = try applyCleanup(&route, stop, .deferred);
    try std.testing.expect(!deferred.explicitly_parked);
    const key: certification.Key = .{ .origin = @splat(9), .issuer = 1, .sequence = 42 };
    const stage_k = @backingInt(certification.Kind.request_stage);
    const addr = task ++ work_id ++ [1]u8{1};
    {
        const remote = try route.at(1);
        const before = (try remote.service.workspaceWork(a, task, work_id)).value;
        try remote.namespace.store.begin();
        defer remote.namespace.store.rollback();
        try remote.namespace.store.putCertification(stage_k, &addr, std.mem.asBytes(&key));
        try remote.namespace.commit("test.e5-c3-marker");
        _ = try remote.service.workspaceControl(
            a,
            "e5-c3-park",
            task,
            work_id,
            before.execution_revision,
            before.control_revision,
            .park,
        );
    }
    const parked = try inspectRemoteWork(&route, task, work_id, "e5-c3-inspect-parked");
    try std.testing.expectEqual(.none, parked.observed_attempt);
    {
        const remote = try route.at(1);
        var held = (try remote.service.workspaceWork(a, task, work_id)).value;
        try remote.namespace.store.begin();
        defer remote.namespace.store.rollback();
        try remote.namespace.store.putCertification(stage_k, &addr, std.mem.asBytes(&key));
        held.blocker = .certification_incomplete;
        try remote.namespace.store.putTurnRecord(
            native.workspace.Work,
            "workspace_work",
            work_id,
            task,
            held,
        );
        try remote.namespace.commit("test.e5-c3-decided");
    }
    const decided = try inspectRemoteWork(&route, task, work_id, "e5-c3-inspect-decided");
    try std.testing.expectEqual(.none, decided.observed_attempt);
}

test "native_certification. generated child histories preserve custody through progress" {
    var tape = History.Tape.replay(&.{ 2, 0, 1, 0, 1 });
    errdefer tape.report();
    try jointHistory(&tape, 5);
    try History.check(jointHistory, .joint, 5, &.{810001});
}

test "native_certification. E6 F6 service.park preserves frozen placement custody controller" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var route: Route = undefined;
    const task = try route.start(&fixture);
    defer route.close();
    const source = try route.at(0);
    const subject: p.Subject = .{ .task = task };
    const before_task = (try source.service.task(a, task)).value;
    const cut = try source.service.placementCut(a, subject);
    const intent = try source.service.placementFreeze(a, subject, Route.names[1], cut, @splat(66));
    try source.service.park(a);
    const after_task = (try source.service.task(a, task)).value;
    const after_cut = try source.service.placementCut(a, subject);
    try std.testing.expectEqual(before_task.revision, after_task.revision);
    try std.testing.expectEqual(before_task.event_high, after_task.event_high);
    try std.testing.expectEqual(before_task.schedule, after_task.schedule);
    try std.testing.expectEqualDeep(intent.cut, after_cut);
}

const ExhaustCpuClock = struct {
    var ticks: i96 = 0;
    var step: i96 = 0;

    fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        if (clock != .cpu_thread) return clock.now(std.testing.io);
        ticks += step;
        return .{ .nanoseconds = ticks };
    }
};

fn expectOversizedGrantRejected(a: std.mem.Allocator, cap: u64) !void {
    const runner = native.testing.certification_runner;
    const oversized = cap + std.time.ns_per_s / 2;
    try std.testing.expectEqual(cap, runner.maximum_charge);
    try std.testing.expect(runner.validCharge(cap));
    try std.testing.expect(!runner.validCharge(oversized));
    const key: certification.Id = .{ .issuer = 3, .sequence = 4 };
    const task: [16]u8 = @splat(2);
    var grant: native.testing.archive.Grant = .{
        .transfer = @splat(1),
        .ledger = .{
            .task = task,
            .earned = cap,
            .outstanding = key,
            .eligible = 1,
            .selections = 1,
        },
        .selected = .{
            .job = .{
                .key = key,
                .pair = std.mem.zeroes(certification.Code),
                .task = task,
                .has_work = 0,
                .work = @splat(0),
                .image = @splat(0),
                .ordinal = 1,
                .revision = 0,
                .obligation = .adaptive,
                .outcome = .publication,
                .estimate = 1,
                .runs = 1,
                .bytes = 0,
            },
            .slice = .{ .task = task, .key = key, .number = 1, .nanoseconds = cap },
            .evidence = null,
            .cursor = null,
            .origin = null,
        },
    };
    const valid_wire = try grant.encode(a);
    defer a.free(valid_wire);
    try std.testing.expectEqualDeep(grant, try native.testing.archive.Grant.decode(a, valid_wire));
    grant.selected.?.slice.nanoseconds = oversized;
    try std.testing.expectError(error.InvalidTransfer, grant.validate());
    const bad_wire = try Wire.encodeOwned(native.testing.archive.Grant, a, grant);
    defer a.free(bad_wire);
    try std.testing.expectError(
        error.InvalidTransfer,
        native.testing.archive.Grant.decode(a, bad_wire),
    );
}

fn seedCappedAdaptive(
    site: *Site,
    parent: std.mem.Allocator,
    arena: std.mem.Allocator,
    initial_charge: u64,
    cap: u64,
) !certification.Job {
    const task = try base.submit(&site.service, parent, "e16-f1", base.text("e16-f1"));
    _ = try base.drain(&site.service);
    const owner = site.owner();
    const pair = try eligibleRoot(site);
    const subject: certification.Subject = .{ .task = task };
    owner.frozen = std.time.ns_per_s;
    try std.testing.expectEqual(null, try owner.adaptive(subject, pair, 10, owner.now()));
    owner.frozen = owner.now() + 20 * std.time.ns_per_s;
    const key = try owner.adaptive(subject, pair, 10, owner.now()) orelse
        return error.NoSelection;
    const record = try base.armedRecord(arena, owner, site.service.roots.source(), key);
    const store = &site.namespace.store;
    {
        try store.begin();
        defer store.rollback();
        try owner.settle(subject, 1, .{
            .pair = pair,
            .attempt = .{ .key = key, .pair = pair, .record = record },
        }, site.service.roots.source(), null);
        try site.namespace.commit("test.e16-f1-settle");
    }
    owner.certifier().release.?(owner.certifier().context, key);
    const job = try base.onlyJob(owner);
    const cursor_body = "cursor";
    var cursor_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cursor_body, &cursor_digest, .{});
    var right = try owner.slice(job);
    right.nanoseconds = initial_charge;
    right.authorized_cursor = cursor_digest;
    right.cursor_bytes = cursor_body.len;
    var balance = try owner.ledger(task);
    balance.earned = 30 * cap;
    balance.reserved = 10 * cap;
    const id = std.mem.asBytes(&job.key);
    try store.begin();
    defer store.rollback();
    try store.putCertification(
        @backingInt(certification.Kind.adaptive_slice),
        id,
        std.mem.asBytes(&right),
    );
    try store.putCertification(
        @backingInt(certification.Kind.adaptive_cursor),
        id,
        cursor_body,
    );
    try store.putCertification(
        @backingInt(certification.Kind.ledger),
        &task,
        std.mem.asBytes(&balance),
    );
    try site.namespace.commit("test.e16-f1-seed");
    return job;
}

test "native_certification. E16 F1 oversized grants reject and capped exhaustion closes" {
    const parent = std.testing.allocator;
    const runner = native.testing.certification_runner;
    const cap: u64 = 100_000_000 * std.time.ns_per_s + runner.accounting_margin;
    try expectOversizedGrantRejected(parent, cap);
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, "e16-f1", false);
    defer site.close(&fixture);
    const near_cap = cap - std.time.ns_per_s;
    const job = try seedCappedAdaptive(&site, parent, fixture.arena.allocator(), near_cap, cap);
    const owner = site.owner();
    const before_pair = try owner.pairState(job.pair.toPair());
    const saved_io = owner.io;
    var table = saved_io.vtable.*;
    table.now = ExhaustCpuClock.now;
    ExhaustCpuClock.ticks = 0;
    ExhaustCpuClock.step = cap;
    owner.io.vtable = &table;
    defer {
        owner.io = saved_io;
        ExhaustCpuClock.ticks = 0;
        ExhaustCpuClock.step = 0;
    }
    try std.testing.expect(try site.service.certify());
    const after_double = try owner.slice(try base.onlyJob(owner));
    try std.testing.expectEqual(cap, after_double.nanoseconds);
    const mid = try owner.ledger(job.task);
    try std.testing.expectEqual(job.key, mid.outstanding);
    try std.testing.expect(mid.reserved > 0);
    try std.testing.expect(try site.service.certify());
    const jobs = try owner.jobs(parent);
    defer parent.free(jobs);
    try std.testing.expectEqual(@as(usize, 0), jobs.len);
    const done = try owner.ledger(job.task);
    try std.testing.expect(done.outstanding.empty());
    try std.testing.expectEqual(@as(u64, 0), done.reserved);
    const done_pair = try owner.pairState(job.pair.toPair());
    try std.testing.expectEqual(before_pair.incomplete + 1, done_pair.incomplete);
    const id = std.mem.asBytes(&job.key);
    for ([_]certification.Kind{ .evidence, .adaptive_cursor, .adaptive_slice }) |kind| {
        if (try site.namespace.store.certification(parent, @backingInt(kind), id)) |bytes| {
            parent.free(bytes);
            return error.TestUnexpectedResult;
        }
    }
}

fn selectWorkKey(
    owner: *certification.Owner,
    subject: certification.Subject,
    estimate: u64,
) !certification.Key {
    for (0..8) |_| {
        owner.frozen = owner.now() + 100 * std.time.ns_per_s;
        if (try owner.adaptive(subject, any_pair, estimate, owner.now())) |key| {
            owner.certifier().release.?(owner.certifier().context, key);
            return key;
        }
    }
    return error.NoSelection;
}

fn openWorkRow(
    task: [16]u8,
    id: [32]u8,
    ref: native.testing.state.Reference,
    key: certification.Key,
    cancellation: ?native.testing.state.Reason,
) native.workspace.Work {
    return .{
        .id = id,
        .task = task,
        .program = @splat(1),
        .outer_operation = .{
            .capsule = ref,
            .dependencies = .{ .items = &.{} },
            .control = ref,
            .guest_quantum = 1,
            .attempt = .{
                .key = key,
                .artifact = any_pair.artifact,
                .compiler = any_pair.compiler,
                .code = any_pair.code,
                .record = ref,
            },
        },
        .input = ref,
        .checkpoint = ref,
        .outcome = ref,
        .outcome_kind = .yielded,
        .execution_revision = 2,
        .control_revision = 1,
        .schedule = .parked,
        .policy = .{},
        .cancellation = cancellation,
        .event_watermark = 1,
    };
}

fn expectForfeitedSelection(owner: *certification.Owner, task: [16]u8) !void {
    try std.testing.expectEqual(null, try owner.selection(task));
    const balance = try owner.ledger(task);
    try std.testing.expect(balance.outstanding.empty());
    try std.testing.expectEqual(@as(u64, 0), balance.reserved);
}

fn expectHeldSelection(
    owner: *certification.Owner,
    task: [16]u8,
    key: certification.Key,
    estimate: u64,
) !void {
    try std.testing.expectEqual(key, (try owner.selection(task)).?.key);
    const balance = try owner.ledger(task);
    try std.testing.expectEqual(key, balance.outstanding);
    try std.testing.expectEqual(estimate, balance.reserved);
}

fn remoteOpenState(key: certification.Key, cancellation: ?native.testing.state.Reason) p.WorkState {
    return .{
        .observed_at = 1,
        .execution_revision = 2,
        .control_revision = 1,
        .outcome = .yielded,
        .cleanup_complete = false,
        .cancellation = cancellation,
        .observed_attempt = .{ .open = key },
    };
}

fn completeTaskRecord(site: *Site, a: std.mem.Allocator, task: [16]u8) !void {
    const store = &site.namespace.store;
    var root = try store.decodedTask(a, task);
    defer root.deinit();
    var done = root.value;
    const prev = done.revision;
    done.revision += 1;
    done.outcome_kind = .completed;
    try store.putTask(done, prev);
}

fn replaceOpenWork(
    site: *Site,
    task: [16]u8,
    work_id: [32]u8,
    ref: native.testing.state.Reference,
    key: certification.Key,
    cancellation: ?native.testing.state.Reason,
) !void {
    try site.namespace.store.putTurnRecord(
        native.workspace.Work,
        "workspace_work",
        work_id,
        task,
        openWorkRow(task, work_id, ref, key, cancellation),
    );
}

test "native_certification. E16 F4 terminal task forfeits non-cancelled work selection" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, "e16-f4", false);
    defer site.close(&fixture);
    const owner = site.owner();
    const store = &site.namespace.store;
    owner.frozen = owner.now();
    const task = try base.submit(&site.service, parent, "e16-f4", base.text("e16-f4"));
    const work_id: [32]u8 = @splat(0xe4);
    const subject: certification.Subject = .{ .task = task, .work = work_id };
    const estimate = std.time.ns_per_ms;
    const k1 = try selectWorkKey(owner, subject, estimate);
    try expectHeldSelection(owner, task, k1, estimate);
    var ref: native.testing.state.Reference = undefined;
    {
        try store.begin();
        defer store.rollback();
        ref = try store.putObject("e16-f4-work");
        try store.createRecord(
            native.workspace.Work,
            "workspace_work",
            work_id,
            task,
            openWorkRow(task, work_id, ref, k1, null),
        );
        try owner.pruneSelection(task);
        try expectHeldSelection(owner, task, k1, estimate);
        try completeTaskRecord(&site, parent, task);
        try owner.pruneSelection(task);
        try expectForfeitedSelection(owner, task);
        try site.namespace.commit("test.e16-f4-parked");
    }
    const k2 = try selectWorkKey(owner, subject, estimate);
    try expectHeldSelection(owner, task, k2, estimate);
    {
        try store.begin();
        defer store.rollback();
        try replaceOpenWork(&site, task, work_id, ref, k2, null);
        try owner.reconcileRemoteWork(subject, remoteOpenState(k2, null));
        try expectForfeitedSelection(owner, task);
        try site.namespace.commit("test.e16-f4-remote");
    }
    const k3 = try selectWorkKey(owner, subject, estimate);
    try expectHeldSelection(owner, task, k3, estimate);
    const reason: native.testing.state.Reason = .{ .bytes = "stop" };
    try store.begin();
    defer store.rollback();
    try replaceOpenWork(&site, task, work_id, ref, k3, reason);
    try owner.pruneSelection(task);
    try expectHeldSelection(owner, task, k3, estimate);
    try owner.reconcileRemoteWork(subject, remoteOpenState(k3, reason));
    try expectHeldSelection(owner, task, k3, estimate);
    try site.namespace.commit("test.e16-f4-cancelled");
}

const RemoteSites = struct {
    home_key: std.crypto.sign.Ed25519.KeyPair,
    remote_key: std.crypto.sign.Ed25519.KeyPair,
    home: p.Site,
    remote: p.Site,

    fn init(namespace_id: [32]u8) !RemoteSites {
        const Key = std.crypto.sign.Ed25519.KeyPair;
        const home_key = try Key.generateDeterministic(@splat(41));
        const remote_key = try Key.generateDeterministic(@splat(42));
        return .{
            .home_key = home_key,
            .remote_key = remote_key,
            .home = .{ .key = home_key.public_key.toBytes(), .namespace = namespace_id },
            .remote = .{ .key = remote_key.public_key.toBytes(), .namespace = @splat(0x52) },
        };
    }
};

fn awayWorkRow(
    task: [16]u8,
    id: [32]u8,
    ref: native.testing.state.Reference,
    outcome_kind: native.testing.state.Outcome,
) native.workspace.Work {
    return .{
        .id = id,
        .task = task,
        .program = @splat(1),
        .outer_operation = null,
        .input = ref,
        .checkpoint = ref,
        .outcome = ref,
        .outcome_kind = outcome_kind,
        .execution_revision = 2,
        .control_revision = 1,
        .schedule = .parked,
        .policy = .{},
        .cancellation = null,
        .event_watermark = 1,
    };
}

fn seedAwayCarriedWork(
    site: *Site,
    task: [16]u8,
    work_id: [32]u8,
    key: certification.Key,
    estimate: u64,
    sites: RemoteSites,
    create_controller: bool,
) !native.testing.state.Reference {
    const store = &site.namespace.store;
    try store.begin();
    defer store.rollback();
    const ref = try store.putObject("e17-f11-work");
    try store.createRecord(
        native.workspace.Work,
        "workspace_work",
        work_id,
        task,
        awayWorkRow(task, work_id, ref, .yielded),
    );
    if (create_controller) {
        const controller = p.Custody.initial(.{ .task = task }, sites.home);
        try store.createRecord(p.Custody, "placement_custody", controller.id, task, controller);
    }
    var away = p.Custody.initial(.{ .task = task, .work = work_id }, sites.remote);
    away.phase = .away;
    away.epoch = 1;
    try store.createRecord(p.Custody, "placement_custody", away.id, task, away);
    const chosen: certification.Selection = .{ .key = key, .has_work = 1, .work = work_id };
    var balance = try site.owner().ledger(task);
    balance.earned = @max(balance.earned, 100 * std.time.ns_per_s);
    balance.eligible = 1;
    balance.selections +|= 1;
    balance.outstanding = key;
    balance.reserved = estimate;
    try store.putCertification(
        @backingInt(certification.Kind.adaptive_selection),
        &task,
        std.mem.asBytes(&chosen),
    );
    try store.putCertification(
        @backingInt(certification.Kind.adaptive_arrival),
        &task,
        std.mem.asBytes(&key),
    );
    try store.putCertification(
        @backingInt(certification.Kind.ledger),
        &task,
        std.mem.asBytes(&balance),
    );
    try site.namespace.commit("test.e17-f11-seed");
    return ref;
}

fn putRemoteWorkReport(
    site: *Site,
    a: std.mem.Allocator,
    task: [16]u8,
    work_id: [32]u8,
    sites: RemoteSites,
    op_name: []const u8,
    observed_at: u64,
    attempt: p.ObservedAttempt,
) !void {
    const store = &site.namespace.store;
    const work_hex: [64]u8 = @splat('0');
    const control: p.Control = .{
        .subject = .{ .task = task, .work = work_id },
        .controller = sites.home,
        .controller_epoch = 0,
        .executor = sites.remote,
        .custody_epoch = 1,
        .operation = .{ .bytes = op_name },
        .command = .{ .inspect = .{ .work = .{ .kind = .work, .id = .{ .bytes = &work_hex } } } },
    };
    const report: p.Report = .{
        .control = try p.digest(p.Control, a, control),
        .executor = sites.remote,
        .custody_epoch = 1,
        .reply = .{ .disposition = .observed, .observation_json = .{ .bytes = "{}" } },
        .work_state = .{
            .observed_at = observed_at,
            .execution_revision = 2,
            .control_revision = 1,
            .outcome = .yielded,
            .cleanup_complete = false,
            .cancellation = null,
            .observed_attempt = attempt,
        },
    };
    const id = p.controlId(control);
    try store.begin();
    defer store.rollback();
    try store.createRecord(p.ControlRecord, "placement_control", id, task, .{
        .id = id,
        .task = task,
        .control = try p.sign(p.Control, a, sites.home_key, control),
        .report = try p.sign(p.Report, a, sites.remote_key, report),
    });
    try site.namespace.commit("test.e17-f11-report");
}

fn expectAdaptiveBusy(
    site: *Site,
    subject: certification.Subject,
    pair: certification.Pair,
) !void {
    const owner = site.owner();
    const certifier = owner.certifier();
    const source = site.service.roots.source();
    for (0..8) |_| {
        owner.frozen = owner.now() + 100 * std.time.ns_per_s;
        try std.testing.expectEqual(null, try owner.adaptive(subject, pair, 1, owner.now()));
        owner.frozen = owner.now() + 100 * std.time.ns_per_s;
        const selected = try certifier.select(certifier.context, subject, pair, source);
        try std.testing.expect(selected == .skipped);
    }
}

fn expectAdaptiveReplaces(
    site: *Site,
    subject: certification.Subject,
    pair: certification.Pair,
    prior: certification.Key,
) !certification.Key {
    const owner = site.owner();
    const certifier = owner.certifier();
    const source = site.service.roots.source();
    for (0..8) |_| {
        owner.frozen = owner.now() + 100 * std.time.ns_per_s;
        const picked = try certifier.select(certifier.context, subject, pair, source);
        if (picked == .selected) {
            try std.testing.expect(!Wire.eql(picked.selected, prior));
            certifier.release.?(certifier.context, picked.selected);
            return picked.selected;
        }
    }
    return error.CarriedSelectionHeld;
}

test "native_certification. E17 F11 remote away carried work selection stays busy" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var site: Site = undefined;
    try site.open(&fixture, "e17-f11", false);
    defer site.close(&fixture);
    const owner = site.owner();
    owner.frozen = std.time.ns_per_s;
    const task = try base.submit(&site.service, parent, "e17-f11", base.text("e17-f11"));
    const pair = try eligibleRoot(&site);
    const sites = try RemoteSites.init(site.namespace.identity);
    const estimate = std.time.ns_per_ms;
    const w1: [32]u8 = @splat(0xf1);
    const s1: certification.Subject = .{ .task = task, .work = w1 };
    const k1: certification.Key = .{ .issuer = 7, .sequence = 11, .origin = @splat(0x11) };
    _ = try seedAwayCarriedWork(&site, task, w1, k1, estimate, sites, true);
    try expectAdaptiveBusy(&site, s1, pair);
    try expectHeldSelection(owner, task, k1, estimate);
    try putRemoteWorkReport(&site, a, task, w1, sites, "op-open", 2, .{ .open = k1 });
    try expectAdaptiveBusy(&site, s1, pair);
    try expectHeldSelection(owner, task, k1, estimate);
    try putRemoteWorkReport(&site, a, task, w1, sites, "op-none", 3, .none);
    const k2 = try expectAdaptiveReplaces(&site, s1, pair, k1);
    try std.testing.expectEqual(k2, (try owner.selection(task)).?.key);
    const w2: [32]u8 = @splat(0xf2);
    const s2: certification.Subject = .{ .task = task, .work = w2 };
    const k3: certification.Key = .{ .issuer = 7, .sequence = 13, .origin = @splat(0x13) };
    const ref2 = try seedAwayCarriedWork(&site, task, w2, k3, estimate, sites, false);
    try expectAdaptiveBusy(&site, s2, pair);
    try expectHeldSelection(owner, task, k3, estimate);
    {
        try site.namespace.store.begin();
        defer site.namespace.store.rollback();
        try site.namespace.store.putTurnRecord(
            native.workspace.Work,
            "workspace_work",
            w2,
            task,
            awayWorkRow(task, w2, ref2, .completed),
        );
        try site.namespace.commit("test.e17-f11-term");
    }
    const k4 = try expectAdaptiveReplaces(&site, s2, pair, k3);
    try std.testing.expectEqual(k4, (try owner.selection(task)).?.key);
}

fn selectShelvedWorkKey(
    owner: *certification.Owner,
    subject: certification.Subject,
    pair: certification.Pair,
    estimate: u64,
) !certification.Key {
    for (0..8) |_| {
        owner.frozen = owner.now() + 100 * std.time.ns_per_s;
        if (try owner.adaptive(subject, pair, estimate, owner.now())) |key| return key;
    }
    return error.NoSelection;
}

fn openWorkRowPair(
    task: [16]u8,
    id: [32]u8,
    ref: native.testing.state.Reference,
    key: certification.Key,
    pair: certification.Pair,
    cancellation: ?native.testing.state.Reason,
) native.workspace.Work {
    var row = openWorkRow(task, id, ref, key, cancellation);
    row.outer_operation.?.attempt.?.artifact = pair.artifact;
    row.outer_operation.?.attempt.?.compiler = pair.compiler;
    row.outer_operation.?.attempt.?.code = pair.code;
    return row;
}

fn seedShelvedWork(
    site: *Site,
    task: [16]u8,
    work_id: [32]u8,
    pair: certification.Pair,
    estimate: u64,
    cancellation: ?native.testing.state.Reason,
) !certification.Key {
    const owner = site.owner();
    const subject: certification.Subject = .{ .task = task, .work = work_id };
    const key = try selectShelvedWorkKey(owner, subject, pair, estimate);
    try std.testing.expectEqual(
        certification.request_stage.Role.work,
        site.namespace.custody.get(key).?,
    );
    const store = &site.namespace.store;
    try store.begin();
    defer store.rollback();
    const ref = try store.putObject("e17-f13-work");
    try store.createRecord(
        native.workspace.Work,
        "workspace_work",
        work_id,
        task,
        openWorkRowPair(task, work_id, ref, key, pair, cancellation),
    );
    try site.namespace.commit("test.e17-f13-seed");
    return key;
}

fn expectFencedShelvedForfeits(
    site: *Site,
    task: [16]u8,
    subject: certification.Subject,
    k1: certification.Key,
    live_pair: certification.Pair,
    estimate: u64,
) !void {
    const owner = site.owner();
    const store = &site.namespace.store;
    try std.testing.expect(site.namespace.custody.contains(k1));
    {
        try store.begin();
        defer store.rollback();
        try owner.pruneSelection(task);
        try expectForfeitedSelection(owner, task);
    }
    {
        try store.begin();
        defer store.rollback();
        try owner.retireAttempt(subject, k1);
        try expectForfeitedSelection(owner, task);
    }
    try expectHeldSelection(owner, task, k1, estimate);
    const k1_next = for (0..8) |_| {
        owner.frozen = owner.now() + 100 * std.time.ns_per_s;
        if (try owner.adaptive(subject, live_pair, 1, owner.now())) |next| break next;
    } else return error.CarriedSelectionHeld;
    try std.testing.expect(!Wire.eql(k1_next, k1));
}

test "native_certification. E17 F13 shelved committed work custody forfeits on close and fence" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, "e17-f13", false);
    defer site.close(&fixture);
    const owner = site.owner();
    const store = &site.namespace.store;
    owner.frozen = std.time.ns_per_s;
    const estimate = std.time.ns_per_ms;
    var fenced_pair = any_pair;
    fenced_pair.compiler = @splat(0xa1);
    var live_pair = any_pair;
    live_pair.compiler = @splat(0xa2);
    const t1 = try base.submit(&site.service, parent, "e17-f13-a", base.text("e17-f13-a"));
    const w1: [32]u8 = @splat(0xd1);
    const s1: certification.Subject = .{ .task = t1, .work = w1 };
    const k1 = try seedShelvedWork(&site, t1, w1, fenced_pair, estimate, null);
    for (0..4) |_| {
        owner.frozen = owner.now() + 100 * std.time.ns_per_s;
        try std.testing.expectEqual(null, try owner.adaptive(s1, live_pair, 1, owner.now()));
    }
    try site.fence(fenced_pair, .{ .issuer = 1, .sequence = 1, .step = 1, .field = 1 });
    try expectFencedShelvedForfeits(&site, t1, s1, k1, live_pair, estimate);
    const t2 = try base.submit(&site.service, parent, "e17-f13-b", base.text("e17-f13-b"));
    const w2: [32]u8 = @splat(0xd2);
    const k2 = try seedShelvedWork(&site, t2, w2, live_pair, estimate, null);
    {
        try store.begin();
        defer store.rollback();
        try completeTaskRecord(&site, parent, t2);
        try owner.close(t2);
        try site.namespace.commit("test.e17-f13-close");
    }
    try std.testing.expect(site.namespace.custody.contains(k2));
    try expectForfeitedSelection(owner, t2);
    try std.testing.expectEqual(@as(u64, 1), (try owner.ledger(t2)).closed);
    const t3 = try base.submit(&site.service, parent, "e17-f13-c", base.text("e17-f13-c"));
    const w3: [32]u8 = @splat(0xd3);
    const reason: native.testing.state.Reason = .{ .bytes = "stop" };
    const k3 = try seedShelvedWork(&site, t3, w3, live_pair, estimate, reason);
    try store.begin();
    defer store.rollback();
    try completeTaskRecord(&site, parent, t3);
    try owner.pruneSelection(t3);
    try owner.close(t3);
    try site.namespace.commit("test.e17-f13-cancelled");
    try std.testing.expect(site.namespace.custody.contains(k3));
    try expectHeldSelection(owner, t3, k3, estimate);
}

fn expectOverflowMatches(
    site: *Site,
    a: std.mem.Allocator,
    pair: certification.Pair,
    ordinal: u64,
    key: certification.Key,
    bytes: u64,
) !void {
    const id = certification.Overflow.id(.of(pair), ordinal);
    const raw = try site.namespace.store.certification(
        a,
        @backingInt(certification.Kind.overflow),
        &id,
    ) orelse return error.MissingOverflow;
    defer a.free(raw);
    try std.testing.expectEqual(@sizeOf(certification.Overflow), raw.len);
    const row = std.mem.bytesToValue(certification.Overflow, raw);
    try std.testing.expectEqual(key, row.key);
    try std.testing.expectEqual(bytes, row.bytes);
}

fn settlePendingDropCases(
    site: *Site,
    parent: std.mem.Allocator,
    a: std.mem.Allocator,
    pub_work: certification.request_stage.Publisher,
    pair: certification.Pair,
) !void {
    const owner = site.owner();
    const store = &site.namespace.store;
    const source = site.service.roots.source();
    const k2 = try owner.lease();
    const drop2: native.evaluator.Omission = .{
        .pair = pair,
        .reason = .unpaired_drop,
        .dropped = .{ .key = k2, .bytes = 88 },
    };
    try owner.persistPendingDrop(pub_work, drop2);
    const captured = try base.armedRecord(a, owner, source, k2);
    {
        try store.begin();
        defer store.rollback();
        try owner.settlePublication(pub_work, 3, .{
            .pair = pair,
            .attempt = .{ .key = k2, .pair = pair, .record = captured },
        }, source, null);
        try site.namespace.commit("test.e17-drop-captured");
    }
    try std.testing.expectEqual(null, try owner.pendingDrop(pub_work));
    try std.testing.expectEqual(@as(u64, 1), (try owner.pairState(pair)).overflow);
    try owner.persistPendingDrop(pub_work, drop2);
    {
        try store.begin();
        defer store.rollback();
        try owner.settleTurn(
            pub_work,
            4,
            .{ .missing = .{ .pair = pair, .reason = .evidence_unavailable } },
            source.image.digest,
            .release,
        );
        try site.namespace.commit("test.e17-drop-refusal");
    }
    try std.testing.expectEqual(null, try owner.pendingDrop(pub_work));
    const after_ref = try owner.pairState(pair);
    try std.testing.expectEqual(@as(u64, 2), after_ref.overflow);
    try expectOverflowMatches(site, parent, pair, after_ref.ordinal, k2, 88);
    {
        try store.begin();
        defer store.rollback();
        const bad: [48 + 96 + 16]u8 = @splat(0xff);
        try store.putCertification(
            @backingInt(certification.Kind.pending_drop),
            &pub_work.task,
            &bad,
        );
        try std.testing.expectError(
            error.CorruptState,
            owner.pendingDrop(.{ .task = pub_work.task }),
        );
    }
}

test "native_certification. E17 pending_drop lifecycle and settlement" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var site: Site = undefined;
    try site.open(&fixture, "e17-drop", false);
    defer site.close(&fixture);
    const owner = site.owner();
    const store = &site.namespace.store;
    const task = try base.submit(&site.service, parent, "e17-drop", base.text("e17-drop"));
    const pair = try eligibleRoot(&site);
    const pub_root: certification.request_stage.Publisher = .{ .task = task };
    const w1: [32]u8 = @splat(0xc1);
    const pub_work = certification.request_stage.Publisher.of(
        .{ .task = task, .work = w1 },
        .work,
    );
    const k1 = try owner.lease();
    const drop1: native.evaluator.Omission = .{
        .pair = pair,
        .reason = .evidence_unavailable,
        .dropped = .{ .key = k1, .bytes = 77 },
    };
    try owner.persistPendingDrop(pub_root, .{ .pair = pair, .reason = .evidence_unavailable });
    try std.testing.expectEqual(null, try owner.pendingDrop(pub_root));
    try owner.persistPendingDrop(pub_root, drop1);
    try std.testing.expectEqualDeep(drop1, (try owner.pendingDrop(pub_root)).?);
    try std.testing.expectEqual(null, try owner.pendingDrop(pub_work));
    const source = site.service.roots.source();
    {
        try store.begin();
        defer store.rollback();
        try owner.settlePublication(pub_root, 1, null, source, null);
        try site.namespace.commit("test.e17-drop-base");
    }
    try std.testing.expectEqual(null, try owner.pendingDrop(pub_root));
    try std.testing.expectEqual(@as(u64, 0), (try owner.pairState(pair)).overflow);
    try owner.persistPendingDrop(pub_work, drop1);
    {
        try store.begin();
        defer store.rollback();
        try owner.settlePublication(
            pub_work,
            2,
            .{ .pair = pair, .attempt = null },
            source,
            null,
        );
        try site.namespace.commit("test.e17-drop-missing");
    }
    try std.testing.expectEqual(null, try owner.pendingDrop(pub_work));
    const after_pub = try owner.pairState(pair);
    try std.testing.expectEqual(@as(u64, 1), after_pub.overflow);
    try expectOverflowMatches(&site, parent, pair, after_pub.ordinal, k1, 77);
    try settlePendingDropCases(&site, parent, a, pub_work, pair);
    try expectPendingDropRestore(owner, pub_root, pair, drop1, k1);
}

fn expectPendingDropRestore(
    owner: *certification.Owner,
    pub_root: certification.request_stage.Publisher,
    pair: certification.Pair,
    drop1: native.evaluator.Omission,
    k1: certification.Key,
) !void {
    try owner.persistPendingDrop(pub_root, drop1);
    try owner.syncPendingDrop(pub_root, null, true);
    try std.testing.expectEqual(null, try owner.pendingDrop(pub_root));
    var other_pair = pair;
    other_pair.compiler[0] ^= 1;
    const base_res = certification.Owner.restoreOmission(null, null, drop1).?;
    try std.testing.expectEqual(.unpaired_drop, base_res.reason);
    try std.testing.expectEqualDeep(drop1.dropped, base_res.dropped);
    const pair_res = certification.Owner.restoreOmission(
        null,
        .{ .pair = other_pair, .reason = .evidence_unavailable },
        drop1,
    ).?;
    try std.testing.expectEqualDeep(other_pair, pair_res.pair);
    try std.testing.expectEqual(.evidence_unavailable, pair_res.reason);
    try std.testing.expectEqualDeep(drop1.dropped, pair_res.dropped);
    const saved_res = certification.Owner.restoreOmission(
        .{ .pair = other_pair, .reason = .unpaired_drop, .dropped = .{ .key = k1, .bytes = 5 } },
        null,
        drop1,
    ).?;
    try std.testing.expectEqual(@as(u64, 5), saved_res.dropped.?.bytes);
}
