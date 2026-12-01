const std = @import("std");
const native = @import("protean_native");
const base = @import("native_certification.zig");
const any_pair = base.any_pair;
const expectCleanup = @import("workspace_test_support.zig").expectCleanup;
const certification = native.certification;
const Certification = native.kosmos.Diagnostics.Certification;
const p = native.placement;

const Fixture = base.IdentityFixture;

const Site = struct {
    namespace: native.Namespace,
    service: Fixture.Service,

    fn open(self: *Site, fixture: *Fixture, name: []const u8, hold: bool) !void {
        const parent = fixture.parent;
        self.namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path(name));
        errdefer expectCleanup(self.namespace.close());
        self.service = try fixture.open(&self.namespace, hold);
    }

    fn close(self: *Site, fixture: *Fixture) void {
        expectCleanup(self.service.close(fixture.arena.allocator()));
        expectCleanup(self.namespace.close());
    }

    fn owner(self: *Site) *certification.Owner {
        return self.service.certifier.?;
    }

    fn fence(self: *Site, pair: certification.Pair, witness: certification.Witness) !void {
        try self.namespace.store.begin();
        try self.owner().importFence(pair, witness);
        try self.namespace.commit("certification.test-notice");
    }
};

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
        if (std.meta.eql(value.task, task)) try list.append(a, value);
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
        try std.testing.expectEqual(sent.unchecked, received.unchecked);
        try std.testing.expectEqual(sent.unchecked, received.inherited);
        try std.testing.expectEqual(sent.suspect, received.suspect);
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

fn settleBorrowed(site: *Site, task: [16]u8, pair: certification.Pair) !void {
    var scratch = std.heap.ArenaAllocator.init(site.service.allocator);
    defer scratch.deinit();
    const owner = site.owner();
    const key = (try owner.lease()).?;
    const source = site.service.roots.source();
    const record = try base.armedRecord(scratch.allocator(), owner, source, key);
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    try owner.settle(.{ .task = task }, 1, .{
        .pair = pair,
        .attempt = .{ .key = key, .pair = pair, .record = record },
    }, source, null);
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
        try settleBorrowed(&later, exported.task, exported.pair);
        const before = (try exposures(parent, &later, exported.task));
        defer parent.free(before);
        try std.testing.expect(try base.drain(&later.service) > 0);
        const after = try exposures(parent, &later, exported.task);
        defer parent.free(after);
        try std.testing.expectEqual(before[0].unchecked - 1, after[0].unchecked);
        try std.testing.expectEqual(before[0].inherited, after[0].inherited);
        try std.testing.expect(after[0].inherited > 0);
        try later.fence(exported.pair, .{ .issuer = 5, .sequence = 7 });
        try std.testing.expect(try owner.suspected(.{ .task = exported.task }));
    }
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
        source: *Site,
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

fn identity(fixture: *Fixture, name: []const u8) !native.testing.state.Digest {
    const path = try fixture.path(name);
    var namespace = try native.Namespace.open(fixture.parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    return namespace.identity;
}

const Offered = struct { offer: p.Signed(p.Offer), bundle: []const u8 };

fn offer(fixture: *Fixture, source: *Site, task: [16]u8, name: []const u8) !Offered {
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

fn accept(fixture: *Fixture, placed: *Placed, destination: *Site, offered: Offered) !void {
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
    try std.testing.expect(try Certification.fenced(owner.host, pair));
    try std.testing.expectEqual(witness, (try owner.pairState(pair)).witness);
    _ = try noticed(a, &destination, notice);
    const fenced = try owner.fences(parent);
    defer parent.free(fenced);
    try std.testing.expectEqual(@as(usize, 1), fenced.len);
}

const InFlight = struct {
    task: [16]u8,
    job: certification.Job,
    slice: certification.Slice,
    balance: certification.Ledger,
};

fn funded(source: *Site) !InFlight {
    const a = std.testing.allocator;
    try base.warm(&source.service, a, certification.probation);
    _ = try base.drain(&source.service);
    source.owner().frozen = std.time.ns_per_s;
    const task = try base.submit(&source.service, a, "moving", base.text("move"));
    const job = try base.enqueueTaskSteps(&source.namespace, &source.service, .{ .task = task });
    try std.testing.expect(try source.service.certify());
    const slice = try source.owner().slice(try base.onlyJob(source.owner()));
    try std.testing.expect(slice.cursor_bytes > 0 and slice.number == 1);
    return .{
        .task = task,
        .job = job,
        .slice = slice,
        .balance = try source.owner().ledger(task),
    };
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
    first: enum { offer, abort_unsent },
) !FrozenAdaptive {
    const target = try identity(fixture, "adaptive-destination");
    var source: Site = undefined;
    try source.open(fixture, "adaptive-source", false);
    defer source.close(fixture);
    const before = try funded(&source);
    try placed.configure(&source, target, before.task);
    if (first == .abort_unsent) try abortBeforeOffer(&source, before, fixture.arena.allocator());
    const offered = try offer(fixture, &source, before.task, "adaptive.bundle");
    try std.testing.expect(!try source.service.certify());
    try cannotSelect(&source, before.task);
    return .{ .before = before, .offered = offered };
}

fn resumeTransferred(fixture: *Fixture, placed: *Placed, frozen: FrozenAdaptive) !void {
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
    try std.testing.expect(!try destination.service.certify());
    for (0..5) |_| {
        owner.frozen = owner.now() + 20 * std.time.ns_per_s;
        _ = try base.drain(&destination.service);
        const current = try owner.ledger(task);
        try std.testing.expect(current.spent + current.reserved <= current.earned);
        if (current.outstanding.empty()) break;
    } else return error.ReplayDidNotFinish;
    try std.testing.expectEqual(1, (try owner.pairState(before.job.pair.toPair())).agreements);
}

test "native_certification. controller placement transfers one adaptive right and cursor" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var placed: Placed = undefined;
    const frozen = try freezeAdaptiveSource(&fixture, &placed, .offer);
    try resumeTransferred(&fixture, &placed, frozen);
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
    try std.testing.expect(!try source.service.certify());
    owner.frozen = owner.now() + 20 * std.time.ns_per_s;
    try std.testing.expect(try source.service.certify());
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
    try std.testing.expectEqual(certification.Id.of(choice), selected.key);
    try std.testing.expectEqual(10, (try owner.ledger(task)).reserved);
    const certifier = owner.certifier();
    try destination.namespace.store.begin();
    defer destination.namespace.store.rollback();
    try certifier.surrender.?(certifier.context, .{ .task = task }, choice);
    try destination.namespace.refusals.flush(&destination.namespace);
    try std.testing.expect((try owner.ledger(task)).outstanding.empty());
    destination.namespace.store.rollback();
    try std.testing.expectEqual(selected.key, (try owner.ledger(task)).outstanding);
    try destination.namespace.barrier();
    try std.testing.expect((try owner.ledger(task)).outstanding.empty());
    try certifier.surrender.?(certifier.context, .{ .task = task }, choice);
    const returned = try owner.ledger(task);
    try std.testing.expect(returned.outstanding.empty());
    try std.testing.expectEqual(0, returned.reserved);
    try std.testing.expectEqual(0, returned.spent);
    try std.testing.expectEqual(null, try owner.selection(task));
}
