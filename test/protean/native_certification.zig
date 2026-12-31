const std = @import("std");
const contracts = @import("protean").contracts;
const protean = @import("protean");
const horos = @import("horos");
const horos_authoring = @import("horos").authoring;
const native = @import("protean_native");
const fair = @import("native_tasks.zig");
const ownerManifest = @import("native_test_support.zig").ownerManifest;
const expectCleanup = @import("workspace_test_support.zig").expectCleanup;
const certification = native.certification;
const evaluator = @import("protean_launch");
const Certification = native.kosmos.Diagnostics.Certification;

pub const Types = struct {
    pub const application_id = "certification-test";
    pub const input_schema_id = "certification.input.v1";
    pub const output_schema_id = "certification.output.v1";
    pub const failure_schema_id = "certification.failure.v1";
    pub const message_schema_id = "certification.message.v1";
    pub const answer_schema_id = "certification.answer.v1";
    pub const Input = protean.contracts.Utf8;
    pub const Output = Input;
    pub const Failure = void;
    pub const Message = void;
};

const Identity = struct {
    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const input_schema = try horos_authoring.interop.schemaId(
            c.author,
            try c.schema(Types.Input),
        );
        const entry = try b.declare(&.{input_schema}, input_schema, &.{}, &.{});
        try b.define(entry, try b.pure(try b.reference(b.parameter(entry, 0))));
        return b.module(
            entry,
            try horos_authoring.interop.schemaId(c.author, try c.schema(void)),
        );
    }
};

test "native_certification. boot, residual and work resume only their own equal-ID stage" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("stage-roles"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const stages = certification.request_stage;
    const roles = [_]stages.Role{ .work, .boot, .residual };
    const subject: certification.Subject = .{
        .task = try submit(&service, a, "stage-roles", text("alias")),
        .work = @splat(1),
    };
    const source = service.roots.source();
    const basis = stages.Basis{ .revision = 1, .control = @splat(2), .control_revision = 3 };
    var outcome = "request".*;
    for (roles) |role| {
        try stages.saveFor(service.certifier.?, .of(subject, role), basis, source, .{
            .checkpoint = @tagName(role),
            .outcome = &outcome,
            .certified = .{ .pair = peerPair(1), .attempt = null },
        }, null);
    }

    const store = &namespace.store;
    for (roles) |role| {
        try store.begin();
        defer store.rollback();
        const publisher = stages.Publisher.of(subject, role);
        var saved = try stages.loadFor(a, store, publisher) orelse return error.LostStage;
        defer saved.deinit();
        for (roles) |candidate| {
            var value = evaluator.Driver.Publication{
                .checkpoint = @tagName(candidate),
                .outcome = &outcome,
            };
            var outer: ?stages.Outer = null;
            const resumed = try saved.value.recover(
                store,
                publisher,
                basis,
                source.image.digest,
                &value,
                &outer,
            );
            try std.testing.expectEqual(role == candidate, resumed);
        }
        try stages.consumeFor(store, publisher);
        for (roles) |other| {
            try std.testing.expectEqual(
                other != role,
                try stages.present(store, .of(subject, other)),
            );
        }
    }
    try store.begin();
    defer store.rollback();
    for (roles) |role| try stages.consumeFor(store, .of(subject, role));
    try namespace.commit("test.stage-roles");
}

const Launches = struct {
    held: [8]evaluator.Launched = undefined,
    count: usize = 0,

    fn core(
        self: *Launches,
        a: std.mem.Allocator,
        image: @FieldType(native.discovery.Application, "image"),
    ) !*evaluator.Roots {
        std.debug.assert(self.count < self.held.len);
        const launched = try evaluator.launch(a, image, .core);
        self.held[self.count] = launched;
        self.count += 1;
        return launched.roots;
    }

    fn close(self: *Launches) void {
        while (self.count > 0) {
            self.count -= 1;
            expectCleanup(self.held[self.count].close());
        }
    }
};

pub fn Fixture(comptime T: type, comptime Application: type) type {
    return struct {
        const Self = @This();
        pub const Service = native.tasks.Service(T);
        pub const Protocol = T;

        parent: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        image: []u8,
        manifest: []const u8,
        application: native.discovery.Application,
        handlers: native.Registry,
        grants: [3]native.registry.Grant,
        grant_count: usize,
        temporary: std.testing.TmpDir,
        root: []const u8,
        launches: Launches,

        pub fn init(
            self: *Self,
            parent: std.mem.Allocator,
            declarations: []const native.registry.Declaration,
        ) !void {
            std.debug.assert(declarations.len <= 3);
            self.* = .{
                .parent = parent,
                .arena = .init(parent),
                .image = undefined,
                .manifest = undefined,
                .application = undefined,
                .handlers = try native.Registry.init(parent, declarations),
                .grants = undefined,
                .grant_count = declarations.len,
                .temporary = std.testing.tmpDir(.{}),
                .root = undefined,
                .launches = .{},
            };
            const a = self.arena.allocator();
            var compiled = try protean.compile(a, protean.system(.{
                .InitialArgs = T.Input,
                .Result = T.Output,
                .Failure = void,
                .application = Application,
            }));
            defer compiled.deinit();
            const length = try horos.data.program_image.encodedLength(compiled.image());
            self.image = try a.alloc(u8, length);
            _ = try horos.data.program_image.encode(a, compiled.image(), self.image);
            const admitted = try horos.data.program_image.Admitted.decode(a, self.image);
            defer admitted.deinit();
            const identity = admitted.identity();
            self.manifest = try ownerManifest(a, self.image, identity, T.application_id);
            self.application = .{
                .arena = .init(parent),
                .metadata = .null,
                .manifest = .null,
                .manifest_id = "unit",
                .image = .of(self.image),
                .image_identity = identity,
            };
            const parsed =
                try native.json.parse(self.application.arena.allocator(), self.manifest, .{});
            self.application.manifest = parsed.value;
            var buffer: [4096]u8 = undefined;
            const used = try self.temporary.dir.realPath(std.testing.io, &buffer);
            self.root = try a.dupe(u8, buffer[0..used]);
            const granted = self.profile(false);
            for (self.grants[0..self.grant_count], self.handlers.entries) |*grant, entry|
                grant.* = .{
                    .identity = entry.declaration.identity,
                    .resource_role = entry.declaration.resource_role,
                    .resource_identity = try granted.resourceIdentity(a, identity),
                };
        }

        pub fn deinit(self: *Self) void {
            self.launches.close();
            self.application.deinit();
            self.handlers.deinit();
            self.temporary.cleanup();
            self.arena.deinit();
        }

        pub fn profile(self: *Self, hold: bool) native.tasks.Profile {
            return .{
                .id = "offline",
                .runtime_identity = @splat(42),
                .bytes = "certification-profile",
                .authority = .{
                    .grants = self.grants[0..self.grant_count],
                    .principal = "test",
                    .tenant = "test",
                },
                .certification_hold = hold,
            };
        }

        pub fn path(self: *Self, name: []const u8) ![]const u8 {
            return std.fmt.allocPrint(self.arena.allocator(), "{s}/{s}", .{ self.root, name });
        }

        pub fn open(self: *Self, namespace: *native.Namespace, hold: bool) !Service {
            var selected = self.profile(hold);
            selected.roots = try self.launches.core(self.parent, self.application.image);
            return Service.init(
                self.parent,
                std.testing.io,
                namespace,
                .{
                    .image = self.image,
                    .application = T.application_id,
                    .manifest = self.manifest,
                },
                &self.application,
                self.handlers,
                selected,
            );
        }
    };
}

pub const IdentityFixture = Fixture(Types, Identity);
pub const FairFixture = Fixture(fair.FairTypes, fair.FairApplication);

pub fn submit(service: anytype, parent: std.mem.Allocator, id: []const u8, input: anytype) ![16]u8 {
    var scratch = std.heap.ArenaAllocator.init(parent);
    defer scratch.deinit();
    return (try service.submit(scratch.allocator(), id, input)).receipt.task;
}

pub fn finish(service: anytype, parent: std.mem.Allocator, task: [16]u8) !void {
    for (0..64) |_| {
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        switch (try service.pump(frame.allocator())) {
            .work => |work| try perform(service, parent, frame.allocator(), work),
            else => {},
        }
        var value = try service.task(frame.allocator(), task);
        defer value.deinit();
        if (value.value.terminal()) return;
    }
    return error.UnfinishedTask;
}

pub fn perform(
    service: anytype,
    parent: std.mem.Allocator,
    frame: std.mem.Allocator,
    work: native.tasks.Work,
) !void {
    const io = std.testing.io;
    const worker = try native.testing.Worker.init(parent, io);
    defer expectCleanup(worker.deinit(parent));
    try worker.start(work, service, null);
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 5000;
    while (!worker.finished()) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.TestTimeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try worker.join();
    defer expectCleanup(worker.release());
    try service.completeWork(frame, work, worker.result.?);
}

pub fn complete(
    service: anytype,
    parent: std.mem.Allocator,
    id: []const u8,
    input: anytype,
) ![16]u8 {
    const task = try submit(service, parent, id, input);
    try finish(service, parent, task);
    return task;
}

pub fn drain(service: anytype) !u64 {
    var count: u64 = 0;
    while (try fundedCertify(service)) count += 1;
    return count;
}

pub fn fundedCertify(service: anytype) !bool {
    const owner = service.certifier orelse return false;
    if (service.namespace.store.fenced) return false;
    var funded: Funded = .{};
    return fundedWork(owner, .idle, &funded);
}

pub const Funded = struct {
    slices: u64 = 0,
    waits: u64 = 0,
    number: u64 = 0,
    right: u64 = 0,
    spent: u64 = 0,
    paid: u64 = 0,

    fn take(self: *Funded, pending: Pending) void {
        self.number = pending.slice.number;
        self.right = pending.slice.nanoseconds;
        self.spent = pending.job.spent;
        self.paid = pending.paid;
    }
};

pub fn fundedWork(
    owner: *certification.Owner,
    turn: certification.Owner.Turn,
    funded: *Funded,
) !bool {
    const a = std.testing.allocator;
    funded.* = .{};
    for (0..funded_waits + 1) |_| {
        const before = try adaptiveJobs(a, owner);
        defer a.free(before);
        if (before.len != 0) funded.take(before[0]);
        if (!try owner.work(turn)) {
            if (funded.slices == 0) return false;
            return error.AdaptiveRightNeverFunded;
        }
        const ran = for (before) |pending| {
            if (try sliceRan(owner, pending)) break pending;
        } else return true;
        funded.take(ran);
        funded.slices += 1;
        const deficit = try exhaustedDeficit(owner, ran) orelse return true;
        if (deficit == 0) continue;
        const instant = owner.frozen orelse return true;
        const held = owner.namespace.accounts.tasks.get(ran.job.task);
        const accrued = if (held) |account| @max(instant, account.accrued_at) else instant;
        funded.waits += 1;
        owner.frozen = accrued + deficit * 1000 / certification.sampling_permille;
    }
    return error.AdaptiveRightNeverFunded;
}

const funded_waits = 4;
const Pending = struct { job: certification.Job, slice: certification.Slice, paid: u64 };

fn adaptiveJobs(a: std.mem.Allocator, owner: *certification.Owner) ![]Pending {
    const queued = try owner.jobs(a);
    defer a.free(queued);
    var pending: std.ArrayList(Pending) = .empty;
    errdefer pending.deinit(a);
    for (queued) |job| {
        if (job.obligation != .adaptive or job.phase == .residual) continue;
        try pending.append(a, .{
            .job = job,
            .slice = try owner.slice(job),
            .paid = (try owner.ledger(job.task)).spent,
        });
    }
    return pending.toOwnedSlice(a);
}

fn queuedJob(owner: *certification.Owner, key: certification.Id) !?certification.Job {
    const a = std.testing.allocator;
    const queued = try owner.jobs(a);
    defer a.free(queued);
    for (queued) |job| if (contracts.eql(job.key, key)) return job;
    return null;
}

fn sliceRan(owner: *certification.Owner, before: Pending) !bool {
    const job = try queuedJob(owner, before.job.key) orelse return true;
    return job.runs != before.job.runs;
}

fn exhaustedDeficit(owner: *certification.Owner, before: Pending) !?u64 {
    const job = try queuedJob(owner, before.job.key) orelse return null;
    if (job.phase != .pending) return null;
    const right = try owner.slice(job);
    if (right.nanoseconds <= before.slice.nanoseconds) return null;
    return right.nanoseconds -| (try owner.ledger(job.task)).unspent();
}

pub fn rewrittenPair(a: std.mem.Allocator, owner: *certification.Owner) !certification.Pair {
    const states = try owner.pairs(a);
    defer a.free(states);
    if (states.len != 1) return error.MissingRewrittenPair;
    return states[0].pair.toPair();
}

pub fn text(bytes: []const u8) Types.Input {
    return .{ .bytes = bytes };
}

pub const marker = "tamper-marker";

pub fn flipMarker(record: []u8) void {
    const at = std.mem.lastIndexOf(u8, record, marker) orelse return;
    record[at] ^= 1;
}

pub fn mismatched(verdict: certification.Verdict) certification.Verdict {
    return switch (verdict) {
        .agreement => |agreed| .{ .mismatch = .{
            .key = agreed.key,
            .pair = agreed.pair.?,
            .step = 0,
            .field = .outcome,
        } },
        else => verdict,
    };
}

test "native_certification. publications settle first and certify in the background" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const task = try submit(&service, parent, "first", text("first"));
    const admitted = try owner.statistics(parent);
    try std.testing.expectEqual(@as(u64, 1), admitted.publications);
    try std.testing.expectEqual(@as(u64, 1), admitted.mandatory);
    try std.testing.expectEqual(@as(u64, 1), admitted.pending);
    try finish(&service, parent, task);
    _ = try complete(&service, parent, "second", text("second"));
    const published = try owner.statistics(parent);
    try std.testing.expect(published.publications >= 4);
    try std.testing.expectEqual(published.publications, published.mandatory);
    try std.testing.expectEqual(published.mandatory, published.pending);
    try std.testing.expectEqual(@as(u64, 0), published.agreements);
    try std.testing.expectEqual(published.pending, try drain(&service));
    const certified = try owner.statistics(parent);
    try std.testing.expectEqual(certified.publications, certified.agreements);
    try std.testing.expectEqual(@as(u64, 0), certified.pending);
    try std.testing.expectEqual(@as(u64, 0), certified.incomplete);
    try std.testing.expectEqual(@as(u64, 0), certified.overflow);
    try std.testing.expectEqual(@as(u64, 0), certified.lost);
    try std.testing.expect(certified.replay_nanoseconds > 0);
    const pair = try rewrittenPair(parent, owner);
    try namespace.store.begin();
    try owner.importFence(pair, .{});
    try namespace.commit("certification.test-fence");
    try std.testing.expectEqual(@as(u64, 0), (try owner.statistics(parent)).suspects);
}

test "native_certification. a probation comparison retries with its retained evidence" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    const a = fixture.arena.allocator();
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    _ = try submit(&service, a, "probation-retry", text("probation-retry"));
    const key = (try onlyJob(owner)).key;
    const before = (try owner.evidence(a, key)).?;
    {
        owner.probe.replay_allocator = std.testing.failing_allocator;
        defer owner.probe.replay_allocator = null;
        try std.testing.expectError(error.OutOfMemory, service.certify());
    }
    try std.testing.expectEqual(key, (try onlyJob(owner)).key);
    try std.testing.expectEqualSlices(u8, before, (try owner.evidence(a, key)).?);
    try std.testing.expect(try service.certify());
    try std.testing.expect(!try hasEvidence(owner, key));
    const after = try owner.statistics(a);
    try std.testing.expectEqual(@as(u64, 1), after.agreements);
    try std.testing.expectEqual(@as(u64, 0), after.incomplete);
}

test "native_certification. a probation agreement for another attempt counts as incomplete" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    const a = fixture.arena.allocator();
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    _ = try submit(&service, a, "foreign-probation", text("foreign-probation"));
    const key = (try onlyJob(owner)).key;
    owner.probe.verdict = foreignVerdict;
    defer owner.probe.verdict = null;
    try std.testing.expect(try service.certify());
    try std.testing.expect(!try hasEvidence(owner, key));
    const after = try owner.statistics(a);
    try std.testing.expectEqual(@as(u64, 0), after.agreements);
    try std.testing.expectEqual(@as(u64, 1), after.incomplete);
}

test "native_certification. an incomplete probation comparison stays in probation" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    const a = fixture.arena.allocator();
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    _ = try submit(&service, a, "incomplete-probation", text("incomplete-probation"));
    const job = try onlyJob(owner);
    try std.testing.expect(job.outcome == .publication);
    const before = try owner.pairState(job.pair.toPair());
    owner.probe.verdict = foreignVerdict;
    defer owner.probe.verdict = null;
    try std.testing.expect(try service.certify());
    const after = try owner.pairState(job.pair.toPair());
    try std.testing.expectEqual(before.incomplete + 1, after.incomplete);
    try std.testing.expectEqual(before.omitted_publications + 1, after.omitted_publications);
    try std.testing.expectEqual(
        before.first32_publications_compared,
        after.first32_publications_compared,
    );
}

test "native_certification. a background mismatch fences the pair and marks exposed subjects" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    var fenced_pair: certification.Pair = undefined;
    var exposed: [16]u8 = undefined;
    {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        const clean = try complete(&service, parent, "clean", text("clean"));
        try std.testing.expect(try drain(&service) > 0);
        exposed = try complete(&service, parent, "exposed", text(marker ++ "-a"));
        owner.probe.tamper = flipMarker;
        try std.testing.expect(try drain(&service) > 0);
        fenced_pair = try rewrittenPair(parent, owner);
        try std.testing.expect(try Certification.fenced(owner.host, fenced_pair));
        const value = try owner.pairState(fenced_pair);
        try std.testing.expectEqual(@as(u64, 1), value.fenced);
        try std.testing.expect(value.witness.sequence != 0);
        try std.testing.expect(try owner.suspected(.{ .task = exposed }));
        try std.testing.expect(!try owner.suspected(.{ .task = clean }));
    }
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    try std.testing.expect(try Certification.fenced(owner.host, fenced_pair));
    const before = (try owner.pairState(fenced_pair)).publications;
    _ = try complete(&service, parent, "base", text("base"));
    try std.testing.expectEqual(before, (try owner.pairState(fenced_pair)).publications);
    try std.testing.expect(try owner.suspected(.{ .task = exposed }));
    try std.testing.expectEqual(@as(u64, 0), try drain(&service));
}

test "native_certification. attempt keys claim a durable block at open and never repeat" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    var seen: [6]certification.Key = undefined;
    for (0..3) |round| {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        for (0..2) |index| seen[round * 2 + index] = (try owner.lease());
        const first = seen[round * 2];
        try std.testing.expectEqual(first.origin, seen[round * 2 + 1].origin);
        for (0..round) |prior|
            try std.testing.expect(!contracts.eql(first.origin, seen[prior * 2].origin));
    }
    for (seen[0 .. seen.len - 1], seen[1..]) |before, after| {
        try std.testing.expectEqual(before.issuer, after.issuer);
        try std.testing.expect(before.sequence < after.sequence);
    }
    try std.testing.expectEqual(seen[0].sequence + certification.lease_block, seen[2].sequence);
}

pub const LeaseTrace = struct {
    other: certification.Key,
    last: certification.Key,
};

pub fn interleaveLeases(first: *certification.Owner, second: *certification.Owner) !LeaseTrace {
    for (1..4) |sequence| try std.testing.expectEqual(sequence, (try first.lease()).sequence);
    const other = (try second.lease());
    return .{ .other = other, .last = (try first.lease()) };
}

test "native_certification. two owners share one claimed block and restart burns its suffix" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    const issued = issued: {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var first = try fixture.open(&namespace, false);
        defer expectCleanup(first.close(fixture.arena.allocator()));
        var second = try fixture.open(&namespace, false);
        defer expectCleanup(second.close(fixture.arena.allocator()));
        break :issued try interleaveLeases(first.certifier.?, second.certifier.?);
    };
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var recovered = try fixture.open(&namespace, false);
    defer expectCleanup(recovered.close(fixture.arena.allocator()));
    const next = (try recovered.certifier.?.lease());
    try std.testing.expectEqual(certification.lease_block + 1, next.sequence);
    try std.testing.expectEqual(4, issued.other.sequence);
    try std.testing.expectEqual(issued.other.sequence + 1, issued.last.sequence);
    try std.testing.expectEqual(issued.other.issuer, next.issuer);
    try std.testing.expectEqual(issued.other.origin, issued.last.origin);
    try std.testing.expect(!contracts.eql(issued.other.origin, next.origin));
}

test "native_certification. a final partial block ends at sequence exhaustion" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    for (0..3) |round| {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        if (round == 0) {
            try namespace.claimKeys(std.math.maxInt(u64) - 1);
            continue;
        }
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        if (round == 1)
            try std.testing.expectEqual(std.math.maxInt(u64), (try owner.lease()).sequence);
        try std.testing.expectError(error.SequenceExhausted, owner.lease());
    }
}

pub fn warm(service: anytype, parent: std.mem.Allocator, publications: u64) !void {
    const owner = service.certifier.?;
    var index: usize = 0;
    while ((try owner.statistics(parent)).publications < publications) : (index += 1) {
        var name: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&name, "warm-{d}", .{index});
        _ = try complete(service, parent, id, text(id));
    }
}

fn settleSelected(
    namespace: *native.Namespace,
    owner: *certification.Owner,
    source: certification.Source,
    subject: certification.Subject,
    key: certification.Key,
    pair: certification.Pair,
) !void {
    var captured = "invalid-capture".*;
    try namespace.store.begin();
    try owner.settle(subject, 1, .{
        .pair = pair,
        .attempt = .{ .key = key, .pair = pair, .record = &captured },
    }, source, null);
    try namespace.commit("certification.test-select");
}

fn expectBudget(owner: *certification.Owner, subject: certification.Subject) !void {
    const value = try owner.ledger(subject.task);
    try std.testing.expect(value.consumed() + value.reserved <= value.earned);
    const queued = try owner.jobs(std.testing.allocator);
    defer std.testing.allocator.free(queued);
    var outstanding: usize = 0;
    for (queued) |job| {
        if (job.obligation == .adaptive and contracts.eql(job.task, subject.task)) outstanding += 1;
    }
    if (try owner.selection(subject.task)) |selection| {
        try std.testing.expectEqual(value.outstanding, selection.key);
        outstanding += 1;
    }
    try std.testing.expect(outstanding <= 1);
    try std.testing.expectEqual(outstanding == 0, value.outstanding.empty());
}

const adaptive_subject: certification.Subject = .{ .task = @splat(7) };
const slice_charge = 1500 * std.time.ns_per_ms;

pub const any_pair: certification.Pair = std.mem.zeroes(certification.Pair);

fn reselect(
    owner: *certification.Owner,
    subject: certification.Subject,
    pair: certification.Pair,
    estimate: u64,
) !?certification.Key {
    for (0..64) |_| {
        owner.frozen = owner.now() + 10 * @max(estimate, slice_charge);
        if (try owner.adaptive(subject, pair, estimate, owner.now())) |key| return key;
    }
    return null;
}

test "native_certification. a selection whose attempt vanished in a crash returns its right" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const path = try fixture.path("vanished");
    var chosen: certification.Key = undefined;
    var estimate: u64 = undefined;
    var pair: certification.Pair = undefined;
    {
        var namespace = try native.Namespace.open(a, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        try warm(&service, a, certification.probation);
        _ = try drain(&service);
        pair = try rewrittenPair(a, owner);
        estimate = (try owner.pairState(pair)).estimate;
        owner.frozen = std.time.ns_per_s;
        const first = try owner.adaptive(adaptive_subject, pair, estimate, owner.now());
        try std.testing.expectEqual(null, first);
        chosen = (try reselect(owner, adaptive_subject, pair, estimate)).?;
    }
    var namespace = try native.Namespace.open(a, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const stranded = try owner.ledger(adaptive_subject.task);
    try std.testing.expectEqual(chosen, stranded.outstanding);
    owner.frozen = 1000 * std.time.ns_per_s;
    const replacement = (try reselect(owner, adaptive_subject, pair, estimate)) orelse
        return error.SelectionStranded;
    try std.testing.expect(!contracts.eql(chosen, replacement));
    const balance = try owner.ledger(adaptive_subject.task);
    try std.testing.expectEqual(replacement, balance.outstanding);
    try std.testing.expectEqual(estimate, balance.reserved);
    try std.testing.expectEqual(stranded.selections + 1, balance.selections);
    try std.testing.expectEqual(stranded.spent, balance.spent);
    try std.testing.expectEqual(
        replacement,
        (try owner.selection(adaptive_subject.task)).?.key,
    );
}

test "native_certification. a selection its driver released returns its right" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("released"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    try warm(&service, a, certification.probation);
    _ = try drain(&service);
    const pair = try rewrittenPair(a, owner);
    const estimate = (try owner.pairState(pair)).estimate;
    owner.frozen = std.time.ns_per_s;
    const first = try owner.adaptive(adaptive_subject, pair, estimate, owner.now());
    try std.testing.expectEqual(null, first);
    const chosen = (try reselect(owner, adaptive_subject, pair, estimate)).?;
    try std.testing.expectEqual(null, try reselect(owner, adaptive_subject, pair, estimate));
    try std.testing.expectEqual(
        chosen,
        (try owner.ledger(adaptive_subject.task)).outstanding,
    );
    const certifier = owner.certifier();
    certifier.release.?(certifier.context, chosen);
    try std.testing.expectEqual(
        chosen,
        (try owner.ledger(adaptive_subject.task)).outstanding,
    );
    const replacement = (try reselect(owner, adaptive_subject, pair, estimate)) orelse
        return error.SelectionStranded;
    try std.testing.expect(!contracts.eql(chosen, replacement));
    const balance = try owner.ledger(adaptive_subject.task);
    try std.testing.expectEqual(estimate, balance.reserved);
    try std.testing.expectEqual(2, balance.selections);
}

fn expectReclaimed(owner: *certification.Owner, task: [16]u8) !void {
    try std.testing.expectEqual(null, try owner.selection(task));
    const value = try owner.ledger(task);
    try std.testing.expect(value.outstanding.empty());
    try std.testing.expectEqual(0, value.reserved);
    try std.testing.expectEqual(1, value.closed);
}

test "native_certification. a closed task's selection returns its right once its driver is gone" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const path = try fixture.path("closed-live");
    const subjects = [_]certification.Subject{ .{ .task = @splat(41) }, .{ .task = @splat(42) } };
    {
        var namespace = try native.Namespace.open(a, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        try warm(&service, a, certification.probation);
        _ = try drain(&service);
        const pair = try rewrittenPair(a, owner);
        const estimate = (try owner.pairState(pair)).estimate;
        owner.frozen = std.time.ns_per_s;
        var keys: [subjects.len]certification.Key = undefined;
        for (subjects, &keys) |subject, *key| {
            _ = try owner.adaptive(subject, pair, estimate, owner.now());
            key.* = (try reselect(owner, subject, pair, estimate)).?;
            try namespace.store.begin();
            try owner.close(subject.task);
            try namespace.commit("certification.test-close-live");
            try std.testing.expect(try owner.selection(subject.task) != null);
            try std.testing.expectEqual(1, (try owner.ledger(subject.task)).closed);
        }
        _ = try service.certify();
        try std.testing.expect(try owner.selection(subjects[0].task) != null);
        const certifier = owner.certifier();
        certifier.release.?(certifier.context, keys[0]);
        _ = try service.certify();
        try expectReclaimed(owner, subjects[0].task);
        try std.testing.expect(try owner.selection(subjects[1].task) != null);
    }
    var namespace = try native.Namespace.open(a, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    _ = try service.certify();
    for (subjects) |subject| try expectReclaimed(owner, subject.task);
}

fn surrenderBySettlement(
    namespace: *native.Namespace,
    owner: *certification.Owner,
    source: certification.Source,
    subject: certification.Subject,
    pair: certification.Pair,
) !void {
    try namespace.store.begin();
    defer namespace.store.rollback();
    try owner.settle(subject, 1, .{ .pair = pair, .attempt = null }, source, null);
    try namespace.commit("certification.test-surrender");
}

const KeyEvents = struct {
    const Entry = struct { key: certification.Key, event: evaluator.KeyEvent };
    threadlocal var entries: std.ArrayList(Entry) = .empty;

    fn observe(key: certification.Key, event: evaluator.KeyEvent) void {
        entries.append(std.testing.allocator, .{ .key = key, .event = event }) catch
            @panic("key observation allocation failed");
    }

    fn start() void {
        std.debug.assert(evaluator.key_observer == null);
        evaluator.key_observer = observe;
    }

    fn stop() void {
        evaluator.key_observer = null;
        entries.deinit(std.testing.allocator);
        entries = .empty;
    }

    fn expect(expected: []const evaluator.KeyEvent) !void {
        try std.testing.expectEqual(expected.len, entries.items.len);
        const key = entries.items[0].key;
        var terminals: usize = 0;
        for (entries.items, expected) |entry, event| {
            try std.testing.expectEqual(key, entry.key);
            try std.testing.expectEqual(event, entry.event);
            if (entry.event == .settle or entry.event == .surrender) terminals += 1;
        }
        try std.testing.expectEqual(1, terminals);
    }
};

const SurrenderFault = struct {
    inner: evaluator.Certifier,
    selected: u32 = 0,
    surrendered: u32 = 0,
    failing: bool = true,

    fn certifier(self: *SurrenderFault) evaluator.Certifier {
        return .{
            .context = self,
            .select = select,
            .surrender = surrender,
            .release = release,
        };
    }
    fn of(context: *anyopaque) *SurrenderFault {
        return @ptrCast(@alignCast(context));
    }
    fn select(
        context: *anyopaque,
        subject: evaluator.Subject,
        pair: Certification.Pair,
        source: evaluator.Source,
    ) anyerror!evaluator.CaptureSelection {
        const self = of(context);
        self.selected += 1;
        return self.inner.select(self.inner.context, subject, pair, source);
    }
    fn surrender(
        context: *anyopaque,
        subject: evaluator.Subject,
        key: certification.Key,
    ) anyerror!void {
        const self = of(context);
        self.surrendered += 1;
        if (self.failing) return error.OutOfMemory;
        return self.inner.surrender.?(self.inner.context, subject, key);
    }
    fn release(context: *anyopaque, key: certification.Key) void {
        const self = of(context);
        self.inner.release.?(self.inner.context, key);
    }
};

const InitialRequest = struct {
    service: *OwnerService,
    frame: std.mem.Allocator,
    work: ?struct { task: [16]u8, program: [32]u8, input: []const u8 } = null,

    fn submit(self: InitialRequest, id: []const u8) !native.tasks.Admission {
        if (self.work) |w| return self.service.workspaceStart(
            self.frame,
            id,
            w.task,
            w.program,
            w.input,
            .{},
        );
        return self.service.submit(self.frame, id, .{ 30, 6 });
    }

    fn failSelection(self: InitialRequest, id: []const u8, expected: anyerror) !void {
        const owner = self.service.certifier.?;
        const allocator = owner.allocator;
        var fault = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        owner.allocator = fault.allocator();
        defer owner.allocator = allocator;
        evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .publish, .times = 1 };
        defer evaluator.kosmos_refusals = .{};
        try std.testing.expectError(expected, self.submit(id));
        try std.testing.expect(fault.has_induced_failure);
        try std.testing.expectEqual(0, evaluator.kosmos_refusals.fired);
    }
};

test "native_certification. failed initial selection permits retry unless discard fails" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    const started = try startWorkspace(&service, &owned, a);
    const work = (try service.workspaceWork(a, started.task, started.work)).value;
    const root: InitialRequest = .{ .service = &service, .frame = a };
    const child: InitialRequest = .{ .service = &service, .frame = a, .work = .{
        .task = started.task,
        .program = work.program,
        .input = try namespace.store.object(a, work.input, null),
    } };
    for ([_]InitialRequest{ root, child }, [_][]const u8{ "new-root", "new-child" }) |request, id| {
        try namespace.barrier();
        const head = namespace.store.head;
        const accounts = namespace.accounts.tasks.count();
        const custody = namespace.custody.count();
        try request.failSelection(id, error.OutOfMemory);
        try std.testing.expect(!namespace.store.fenced);
        try std.testing.expect(service.residents.active == null);
        try std.testing.expectEqualDeep(head, namespace.store.head);
        try std.testing.expectEqual(accounts, namespace.accounts.tasks.count());
        try std.testing.expectEqual(custody, namespace.custody.count());
        try std.testing.expect(!(try request.submit(id)).replayed);
        try std.testing.expect((try request.submit(id)).replayed);
    }
    try root.failSelection("discard", error.OutOfMemory);
    try std.testing.expect(service.residents.active == null);
    evaluator.teardown_faults = .{ .times = 1 };
    defer evaluator.teardown_faults = .{};
    try root.failSelection("discard", error.Busy);
    try std.testing.expectEqual(1, evaluator.teardown_faults.fired);
    try std.testing.expect(namespace.store.fenced);
    try service.roots.reaper().drain();
}

fn schedulingPairs(service: *IdentityFixture.Service) ![2]certification.Pair {
    const owner = service.certifier.?;
    const a = std.testing.allocator;
    try warm(service, a, certification.probation);
    _ = try drain(service);
    const steady = try rewrittenPair(a, owner);
    var rewritten = try owner.pairState(steady);
    rewritten.pair.code[0] ^= 1;
    try owner.namespace.store.begin();
    defer owner.namespace.store.rollback();
    try owner.namespace.store.putCertification(
        @backingInt(certification.Kind.pair),
        std.mem.asBytes(&rewritten.pair),
        std.mem.asBytes(&rewritten),
    );
    try owner.namespace.commit("test.post-probation-stream");
    return .{ steady, rewritten.pair.toPair() };
}

fn delegateBurst(service: anytype, pair: certification.Pair) !certification.Key {
    const owner = service.certifier.?;
    const ns = owner.namespace;
    const source = service.roots.source();
    const estimate = 100 * std.time.ns_per_ms;
    const controller: certification.Subject = .{ .task = omitted_subject.task };
    const state: certification.PairState = .{
        .pair = .of(pair),
        .publications = certification.probation,
        .ordinal = certification.probation,
        .mandatory = certification.probation,
        .compared_publications = certification.probation,
    };
    try ns.store.begin();
    try ns.store.putCertification(
        @backingInt(certification.Kind.pair),
        std.mem.asBytes(&state.pair),
        std.mem.asBytes(&state),
    );
    try ns.commit("test.post-probation-controller");
    owner.frozen = 1;
    _ = try owner.adaptive(controller, pair, estimate, owner.now());
    owner.frozen = 1 + 10 * slice_charge;
    const prior = (try owner.adaptive(controller, pair, estimate, owner.now())).?;
    try settleSelected(ns, owner, source, controller, prior, pair);
    var funded: Funded = .{};
    try std.testing.expect(try fundedWork(owner, .due, &funded));
    owner.frozen = owner.now() + 10 * (try owner.ledger(controller.task)).consumed();
    const chosen = (try owner.adaptive(controller, pair, estimate, owner.now())).?;
    try settleSelected(ns, owner, source, controller, chosen, pair);
    return chosen;
}

fn shortRewriteBurst(service: anytype, guest: *evaluator.Program) !void {
    try acquireQueuedRight(service, guest, 0);
}

fn acquireQueuedRight(service: anytype, guest: *evaluator.Program, spin: u64) !void {
    const a = std.testing.allocator;
    const ns = service.namespace;
    const owner = service.certifier.?;
    const task = omitted_subject.task;
    const id = try delegateBurst(service, any_pair);
    const old = try taskStream(ns, task, any_pair);
    const delegated = try owner.pairState(any_pair);
    for (0..certification.probation) |i| {
        owner.frozen = owner.now() + 100 * std.time.ns_per_ms;
        try std.testing.expect(try publishUnderPressure(service, guest, i + 1, true));
    }
    const start = owner.now();
    const balance = try owner.ledger(task);
    var selected: usize = 0;
    for (0..62) |i| {
        owner.frozen = owner.now() + 24 * std.time.ns_per_ms;
        selected += @intFromBool(try publishUnderPressure(service, guest, 33 + i, true));
    }
    if (selected == 0) return error.PendingControllerBlockedFundedBurst;
    try std.testing.expectEqual(1, selected);
    try std.testing.expect(owner.now() - start < 1500 * std.time.ns_per_ms);
    try std.testing.expectEqual(balance.spent, (try owner.ledger(task)).spent);
    try std.testing.expectEqual(null, try owner.evidence(a, id));
    const kind = @backingInt(certification.Kind.adaptive_surrender);
    const raw = try ns.store.certification(a, kind, std.mem.asBytes(&id)) orelse
        return error.MissingSurrenderDisposition;
    defer a.free(raw);
    const retired = std.mem.bytesToValue(certification.Job, raw);
    try std.testing.expectEqual(id, retired.key);
    try std.testing.expectEqual(0, retired.runs);
    try std.testing.expectEqual(balance.reserved, retired.estimate);
    const surrendered = try owner.pairState(any_pair);
    try std.testing.expectEqual(delegated.selected - 1, surrendered.selected);
    try std.testing.expectEqual(delegated.unchecked + 1, surrendered.unchecked);
    const debited = try taskStream(ns, task, any_pair);
    try std.testing.expectEqual(old.served - balance.reserved, debited.served);
    try expectBudget(owner, omitted_subject);
    const jobs = try owner.jobs(a);
    defer a.free(jobs);
    try std.testing.expectEqual(certification.probation + 1, jobs.len);
    const chosen = for (jobs) |job| {
        if (job.obligation == .adaptive) break job;
    } else return error.MissingRewriteJob;
    const pair = chosen.pair.toPair();
    try std.testing.expectEqual(omitted_subject.work.?, chosen.work);
    const history = try owner.pairState(pair);
    try std.testing.expectEqual(94, history.publications);
    try std.testing.expectEqual(32, history.mandatory);
    try std.testing.expectEqual(61, history.unchecked);
    try std.testing.expectEqual(1, history.selected);
    const controller: certification.Subject = .{ .task = task };
    for (0..8) |_| {
        owner.frozen = owner.now() + 24 * std.time.ns_per_ms;
        const next = try owner.adaptive(controller, any_pair, retired.estimate, owner.now());
        try std.testing.expectEqual(null, next);
    }
    try std.testing.expect(try owner.work(.due));
    try std.testing.expectEqual(1, (try owner.pairState(pair)).agreements);
    try std.testing.expectEqual(chosen.key, (try owner.ledger(task)).outstanding);
    owner.probe.spin = spin;
    var waits: u64 = 0;
    var funded: Funded = .{};
    while (try fundedWork(owner, .idle, &funded)) waits += funded.waits;
    owner.probe.spin = 0;
    try std.testing.expect(spin == 0 or waits > 0);
    try std.testing.expect((try owner.ledger(task)).outstanding.empty());
    try std.testing.expectEqual(33, (try owner.pairState(pair)).agreements);
}

test "native_certification. a short rewrite burst can acquire the queued controller right" {
    try withGuestProgram(shortRewriteBurst);
}

fn firstRewriteBurst(service: anytype, guest: *evaluator.Program) !void {
    const owner = service.certifier.?;
    const controller: certification.Subject = .{ .task = omitted_subject.task };
    const estimate = 100 * std.time.ns_per_ms;
    owner.frozen = 1;
    for (0..126) |_| {
        const key = try owner.adaptive(controller, any_pair, estimate, owner.now());
        try std.testing.expectEqual(null, key);
        owner.frozen = owner.now() + 100 * std.time.ns_per_ms;
    }
    for (0..certification.probation) |i| {
        try std.testing.expect(try publishUnderPressure(service, guest, i + 1, true));
        owner.frozen = owner.now() + 100 * std.time.ns_per_ms;
    }
    var selected: usize = 0;
    for (0..62) |i| {
        selected += @intFromBool(try publishUnderPressure(service, guest, 33 + i, true));
        owner.frozen = owner.now() + 24 * std.time.ns_per_ms;
    }
    if (selected == 0) return error.UnfundedAtEndOfRewrite;
    try std.testing.expectEqual(1, selected);
    const balance = try owner.ledger(controller.task);
    try std.testing.expect(balance.earned < 2 * std.time.ns_per_s);
    try std.testing.expectEqual(0, balance.spent);
    const rewrite = try rewrittenPair(std.testing.allocator, owner);
    try std.testing.expectEqual(1, (try owner.pairState(rewrite)).selected);
    try expectBudget(owner, controller);
    _ = try drain(service);
    try std.testing.expectEqual(33, (try owner.pairState(rewrite)).agreements);
    try expectBudget(owner, controller);
}

test "native_certification. the first rewrite samples before two seconds of credit accrue" {
    try withGuestProgram(firstRewriteBurst);
}

fn drainFundedStreamWork(owner: *certification.Owner) !certification.Ledger {
    const task = adaptive_subject.task;
    var balance = try owner.freezeBalance(task);
    while (!balance.outstanding.empty() and try owner.work(.due)) {
        balance = try owner.freezeBalance(task);
    }
    return balance;
}

fn paidOpportunity(service: *IdentityFixture.Service, pair: certification.Pair, work: bool) !u64 {
    const owner = service.certifier.?;
    const subject: certification.Subject = .{
        .task = adaptive_subject.task,
        .work = if (work) @splat(1) else null,
    };
    const estimate = @as(u64, if (work) 20 else 10) * std.time.ns_per_ms;
    const before = try drainFundedStreamWork(owner);
    const key = try owner.adaptive(subject, pair, estimate, owner.now());
    try expectBudget(owner, subject);
    if (key) |chosen| {
        try settleSelected(owner.namespace, owner, service.roots.source(), subject, chosen, pair);
        try expectBudget(owner, subject);
        try std.testing.expectEqual(estimate, (try owner.ledger(subject.task)).reserved);
        try std.testing.expect(try owner.work(.due));
        try std.testing.expect((try drainFundedStreamWork(owner)).spent > before.spent);
    } else try surrenderBySettlement(owner.namespace, owner, service.roots.source(), subject, pair);
    try expectBudget(owner, subject);
    return if (key != null) estimate else 0;
}

fn expectStreamShare(steady: u64, rewritten: u64, wall: u64, burst: u64) !void {
    const total = steady + rewritten;
    const expected: u64 = @intCast(@as(u128, total) * burst / (wall + burst));
    const lag = @max(expected, rewritten) - @min(expected, rewritten);
    if (lag > 20 * std.time.ns_per_ms)
        std.debug.print("served {d} and {d}, expected {d} ns\n", .{ steady, rewritten, expected });
    try std.testing.expect(lag <= 20 * std.time.ns_per_ms);
}

fn storedStream(namespace: *native.Namespace, pair: certification.Pair) !certification.Stream {
    return taskStream(namespace, adaptive_subject.task, pair);
}

pub fn taskStream(
    namespace: *native.Namespace,
    task: [16]u8,
    pair: certification.Pair,
) !certification.Stream {
    const a = std.testing.allocator;
    const id = certification.Stream.id(task, pair);
    const kind = @backingInt(certification.Kind.adaptive_stream);
    const raw = (try namespace.store.certification(a, kind, &id)).?;
    defer a.free(raw);
    return std.mem.bytesToValue(certification.Stream, raw);
}

fn checkStreamShares(spacing: u64, duration: u64) !void {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("funded-share"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const pairs = try schedulingPairs(&service);
    var other = try fixture.open(&namespace, false);
    defer expectCleanup(other.close(a));
    const start = 20 * std.time.ns_per_s;
    var steady: u64 = 0;
    var rewritten: u64 = 0;
    var tick: u64 = 0;
    const step = @min(std.time.ns_per_s, spacing);
    while (tick <= start + duration) : (tick += step) {
        service.certifier.?.frozen = tick + 1;
        other.certifier.?.frozen = tick + 1;
        if (tick % std.time.ns_per_s == 0)
            steady += try paidOpportunity(&service, pairs[0], false);
        if (tick >= start and (tick - start) % spacing == 0)
            rewritten += try paidOpportunity(&other, pairs[1], true);
        if (tick >= start and tick % std.time.ns_per_s == 0 and (tick - start) % spacing == 0)
            try expectStreamShare(steady, rewritten, tick, tick - start);
    }
    const walls = [_]u64{ start + duration, duration };
    for (pairs, [_]u64{ steady, rewritten }, walls) |pair, served, wall| {
        const row = try storedStream(&namespace, pair);
        try std.testing.expectEqual(served, row.served);
        try std.testing.expectEqual(wall, row.eligible);
    }
    try std.testing.expect(steady > 0 and rewritten > 0);
    const owner = service.certifier.?;
    owner.frozen = start + duration + 4 * @max(spacing, std.time.ns_per_s);
    const accrual = 1000 / certification.sampling_permille;
    var balance = try drainFundedStreamWork(owner);
    while (!balance.outstanding.empty()) {
        const right = try owner.slice(try onlyJob(owner));
        const needed = right.nanoseconds -| balance.unspent();
        try std.testing.expect(needed > 0);
        const spent = balance.spent;
        owner.frozen = owner.now() + needed * accrual;
        balance = try drainFundedStreamWork(owner);
        try std.testing.expect(balance.spent > spent);
    }
    const resumed = owner.now() + (slice_charge -| balance.unspent()) * accrual;
    owner.frozen = resumed;
    try std.testing.expect(try paidOpportunity(&service, pairs[0], false) > 0);
    other.certifier.?.frozen = resumed;
    _ = try paidOpportunity(&other, pairs[1], true);
    try std.testing.expectEqual(duration, (try storedStream(&namespace, pairs[1])).eligible);
}

test "native_certification. a dense rewritten burst receives its eligible share" {
    try checkStreamShares(std.time.ns_per_s / 4, 32 * std.time.ns_per_s);
}

test "native_certification. a sparse rewritten burst receives its eligible share" {
    try checkStreamShares(4 * std.time.ns_per_s, 128 * std.time.ns_per_s);
}

fn enqueueSteps(namespace: *native.Namespace, service: anytype) !certification.Job {
    try warm(service, std.testing.allocator, certification.probation);
    _ = try drain(service);
    return enqueueTaskSteps(namespace, service, adaptive_subject);
}

pub fn enqueueTaskSteps(
    namespace: *native.Namespace,
    service: anytype,
    subject: certification.Subject,
) !certification.Job {
    return fundedSteps(namespace, service, subject, slice_charge);
}

fn fundedSteps(
    namespace: *native.Namespace,
    service: anytype,
    subject: certification.Subject,
    credit: u64,
) !certification.Job {
    _ = try selectSteps(namespace, service, subject, credit);
    return onlyJob(service.certifier.?);
}

pub fn selectSteps(
    namespace: *native.Namespace,
    service: anytype,
    subject: certification.Subject,
    credit: u64,
) !certification.Key {
    return selectStepsAt(namespace, service, subject, credit, 1);
}

fn selectStepsAt(
    namespace: *native.Namespace,
    service: anytype,
    subject: certification.Subject,
    credit: u64,
    revision: u64,
) !certification.Key {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const owner = service.certifier.?;
    const pair = try rewrittenPair(a, owner);
    const estimate = (try owner.pairState(pair)).estimate;
    owner.frozen = std.time.ns_per_s;
    try std.testing.expectEqual(null, try owner.adaptive(subject, pair, estimate, owner.now()));
    owner.frozen = owner.now() + 10 * @max(credit, estimate);
    const key = try owner.adaptive(subject, pair, estimate, owner.now()) orelse
        return error.NoFundedFirstSlice;
    const source = service.roots.source();
    const record = try armedRecord(a, owner, source, key);
    try namespace.store.begin();
    defer namespace.store.rollback();
    try owner.settle(subject, revision, .{
        .pair = pair,
        .attempt = .{ .key = key, .pair = pair, .record = record },
    }, source, null);
    try namespace.commit("certification.test-steps");
    return key;
}

pub fn armedRecord(
    a: std.mem.Allocator,
    owner: *certification.Owner,
    source: evaluator.Source,
    key: certification.Key,
) ![]u8 {
    return armedRecordPayload(a, owner, source, key, "selected");
}

fn armedRecordPayload(
    a: std.mem.Allocator,
    owner: *certification.Owner,
    source: evaluator.Source,
    key: certification.Key,
    payload: []const u8,
) ![]u8 {
    const prepared = try owner.host.derive(source.prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(prepared));
    const arguments = try protean.contracts.encodeOwned(Types.Input, a, text(payload));
    const resident = try owner.host.start(prepared, a, arguments);
    defer expectCleanup(owner.host.discardResident(resident));
    try Certification.arm(owner.host, resident, key.raw());
    try owner.host.beginAdvance(resident, .none, 1);
    try std.testing.expectEqual(.suspended, try owner.host.pump(resident, 1));
    try std.testing.expect((try owner.host.pump(resident, std.math.maxInt(u64))) == .cut);
    const published = try owner.host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = 0,
    });
    return published.evidence.?.record;
}

pub fn onlyJob(owner: *certification.Owner) !certification.Job {
    const jobs = try owner.jobs(std.testing.allocator);
    defer std.testing.allocator.free(jobs);
    try std.testing.expectEqual(1, jobs.len);
    return jobs[0];
}

fn overlapProbation(service: anytype, guest: *evaluator.Program) !certification.Pair {
    const a = std.testing.allocator;
    const owner = service.certifier.?;
    for (1..certification.probation) |revision|
        try std.testing.expect(try publishUnderPressure(service, guest, revision, true));
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("overlap"));
    defer a.free(input);
    const early_subject: certification.Subject = .{ .task = @splat(93) };
    const early = try evaluator.Driver.start(
        a,
        guest,
        .{ .initial_args = input },
        service.execution(early_subject, 1),
    );
    defer expectCleanup(early.destroy());
    defer expectCleanup(early.discard());
    const publication = try early.drive(a, .none, 256);
    defer a.free(publication.outcome);
    const used = publication.certified orelse return error.MissingPair;
    const attempt = used.attempt orelse return error.MissingAttempt;
    try std.testing.expect(try publishUnderPressure(service, guest, 32, true));
    try service.namespace.store.begin();
    defer service.namespace.store.rollback();
    try owner.settle(early_subject, 1, used, try early.source(), null);
    try service.namespace.commit("test.overlap-probation");
    try std.testing.expectEqual(null, try owner.evidence(a, attempt.key));
    const row = try owner.pairState(used.pair);
    try std.testing.expectEqual(33, row.publications);
    try std.testing.expectEqual(32, row.mandatory);
    try std.testing.expectEqual(1, row.unchecked);
    try std.testing.expectEqual(0, row.overflow);
    return used.pair;
}

fn overlapLastProbationTurn(service: anytype, guest: *evaluator.Program) !void {
    const pair = try overlapProbation(service, guest);
    try std.testing.expect(!try publishUnderPressure(service, guest, 33, true));
    try std.testing.expectEqual(32, try drain(service));
    const row = try service.certifier.?.pairState(pair);
    try std.testing.expectEqual(32, row.first32_publications_compared);
}

test "native_certification. the last probation slot follows settlement order under overlap" {
    try withGuestProgram(overlapLastProbationTurn);
}

fn drainIncompleteOverlap(service: anytype, guest: *evaluator.Program) !void {
    const pair = try overlapProbation(service, guest);
    const owner = service.certifier.?;
    owner.probe.verdict = incompleteComparison;
    try std.testing.expect(try service.certify());
    owner.probe.verdict = null;
    try std.testing.expectEqual(31, try drain(service));
    const state = try owner.pairState(pair);
    try std.testing.expectEqual(31, state.compared_publications);
    try std.testing.expectEqual(1, state.omitted_publications);
    const reported_once = try owner.statistics(std.testing.allocator);
    try std.testing.expectEqual(32, reported_once.probation_publications);
}

fn replaceIncompletePublication(service: anytype, guest: *evaluator.Program) !void {
    try std.testing.expect(try publishUnderPressure(service, guest, 34, true));
    const owner = service.certifier.?;
    const job = try onlyJob(owner);
    try std.testing.expectEqual(.probation, job.obligation);
    try std.testing.expectEqual(.publication, job.outcome);
    try std.testing.expectEqual(1, try drain(service));
    try std.testing.expectEqual(32, (try owner.pairState(job.pair.toPair())).compared_publications);
    try std.testing.expect(!try publishUnderPressure(service, guest, 35, true));
    const after_replacement = try owner.statistics(std.testing.allocator);
    try std.testing.expectEqual(33, after_replacement.probation_publications);
}

test "native_certification. an incomplete comparison reopens a mandatory publication slot" {
    const a = std.testing.allocator;
    var resident: FairFixture = undefined;
    try resident.init(a, &fairDeclarations());
    defer resident.deinit();
    var target: IdentityFixture = undefined;
    try target.init(a, &.{});
    defer target.deinit();
    try guestSession(&resident, &target, drainIncompleteOverlap);
    try guestSession(&resident, &target, replaceIncompletePublication);
}

fn expectWithinWindow(owner: *certification.Owner, pair: certification.Pair) !void {
    const row = try owner.pairState(pair);
    const window = certification.probation + row.omitted_publications;
    try std.testing.expect(row.compared_publications + row.pending_publications <= window);
}

fn heldBesidePending(service: anytype, guest: *evaluator.Program) !void {
    try compareBesideHold(service, guest, false);
}

fn compareBesideHold(service: anytype, guest: *evaluator.Program, incomplete: bool) !void {
    const a = std.testing.allocator;
    const owner = service.certifier.?;
    for (1..certification.probation) |revision|
        try std.testing.expect(try publishUnderPressure(service, guest, revision, true));
    try std.testing.expectEqual(certification.probation - 1, try drain(service));
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("held"));
    defer a.free(input);
    const subject: certification.Subject = .{ .task = @splat(94) };
    const execution = service.execution(subject, 1);
    const driver = try evaluator.Driver.start(a, guest, .{ .initial_args = input }, execution);
    defer expectCleanup(driver.destroy());
    defer expectCleanup(driver.discard());
    const publication = try driver.drive(a, .none, 256);
    defer a.free(publication.outcome);
    const used = publication.certified orelse return error.MissingPair;
    const attempt = used.attempt orelse return error.MissingAttempt;
    try std.testing.expect(try publishUnderPressure(service, guest, certification.probation, true));
    var record: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(attempt.record, &record, .{});
    try service.namespace.store.begin();
    defer service.namespace.store.rollback();
    try owner.settle(subject, 1, used, try driver.source(), .{
        .cost = 1,
        .subject = subject,
        .key = attempt.key,
        .pair = used.pair,
        .record = record,
        .stage = .{ .digest = @splat(0), .revision = 1 },
    });
    try service.namespace.commit("test.held-beside-pending");
    try expectWithinWindow(owner, used.pair);
    const reserved = try owner.pairState(used.pair);
    try std.testing.expectEqual(1, reserved.pending_publications);
    try std.testing.expectEqual(certification.probation - 1, reserved.compared_publications);
    if (incomplete) owner.probe.verdict = incompleteComparison;
    try std.testing.expectEqual(1, try drain(service));
    owner.probe.verdict = null;
    try expectWithinWindow(owner, used.pair);
    const settled = try owner.pairState(used.pair);
    try std.testing.expectEqual(0, settled.pending_publications);
    if (incomplete) {
        try std.testing.expectEqual(certification.probation - 1, settled.compared_publications);
        try replaceIncompletePublication(service, guest);
    } else try std.testing.expectEqual(certification.probation, settled.compared_publications);
    const stats = try owner.statistics(a);
    try std.testing.expect(stats.probation_publications_compared <= stats.probation_publications);
}

test "native_certification. the count never exceeds the window" {
    try withGuestProgram(heldBesidePending);
}

test "native_certification. the replay debit includes the owner CPU storing its cursor" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("cursor-cpu"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const selected = try enqueueSteps(&namespace, &service);
    const before = try owner.pairState(selected.pair.toPair());
    const elapsed = 20 * std.time.ns_per_ms;
    owner.probe.cursor_cpu = elapsed;
    var turn: Funded = .{};
    try std.testing.expect(try fundedWork(owner, .idle, &turn));
    const charged = try onlyJob(owner);
    try std.testing.expect((try owner.slice(charged)).cursor_bytes > 0);
    try std.testing.expect(charged.spent - turn.paid >= owner.probe.slice_cost + elapsed);
    const balance = try owner.ledger(charged.task);
    try std.testing.expectEqual(charged.spent, balance.spent + balance.overrun);
    try std.testing.expect(balance.spent + balance.reserved <= balance.earned);
    const after = try owner.pairState(charged.pair.toPair());
    const total = after.replay_nanoseconds - before.replay_nanoseconds;
    try std.testing.expectEqual(charged.spent - selected.spent, total);
}

fn increment(_: native.Context, value: u32) !u32 {
    return value + 1;
}

fn present(ctx: native.Context, value: u32) !native.json.Value {
    return native.json.number(ctx.allocator, value);
}

pub fn fairDeclarations() [3]native.registry.Declaration {
    return .{
        native.leaf(u32, u32, .{ .identity = "fair.leaf.v1", .resource_role = "local" }, increment),
        native.question(u32, u32, .{
            .identity = "fair.question.v1",
            .resource_role = "user",
            .answer_schema_id = "fair.answer.v1",
        }, present),
        native.inbox.declaration(u32),
    };
}

fn stagedRootKey(a: std.mem.Allocator, ns: *native.Namespace, task: [16]u8) !certification.Id {
    var saved = try certification.request_stage.load(a, &ns.store, .{ .task = task }) orelse
        return error.MissingSealedRootRequest;
    defer saved.deinit();
    var root = try ns.store.decodedTask(a, task);
    defer root.deinit();
    try std.testing.expectEqual(@as(?u64, root.value.revision), saved.value.control_revision);
    return saved.value.key.?;
}

test "native_certification. a root comparison retries after replay allocation failure" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(a));
    const task = try submit(&service, parent, "retry-held", @as(u32, 1));
    service.certifier.?.probe.replay_allocator = std.testing.failing_allocator;
    try pendingHold(&service, parent, task);
    try std.testing.expect(!namespace.store.fenced);
    service.certifier.?.probe.replay_allocator = null;
    try finish(&service, parent, task);
    try std.testing.expectEqual(.completed, (try service.task(a, task)).value.outcome_kind);
    const after = try service.certifier.?.statistics(a);
    try std.testing.expectEqual(@as(u64, 1), after.holds);
    try std.testing.expectEqual(@as(u64, 1), after.agreements);
    try std.testing.expectEqual(@as(u64, 0), after.incomplete);
}

test "native_certification. a root defers when reading its suspects runs out of memory" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(a));
    const task = try submit(&service, parent, "suspect-read", @as(u32, 1));
    const other: certification.Subject = .{ .task = @splat(61) };
    try namespace.store.begin();
    try service.certifier.?.putExposure(other, any_pair, .{
        .task = other.task,
        .pair = .of(any_pair),
        .suspect = 1,
    });
    try namespace.commit("certification.test-other-suspect");
    service.certifier.?.probe.suspect_read_failure = error.OutOfMemory;
    try pendingHold(&service, parent, task);
    try std.testing.expect(!namespace.store.fenced);
    service.certifier.?.probe.suspect_read_failure = null;
    try finish(&service, parent, task);
    try std.testing.expectEqual(.completed, (try service.task(a, task)).value.outcome_kind);
    const after = try service.certifier.?.statistics(a);
    try std.testing.expectEqual(@as(u64, 1), after.holds);
    try std.testing.expectEqual(@as(u64, 1), after.agreements);
}

fn pendingHold(service: anytype, parent: std.mem.Allocator, task: [16]u8) !void {
    for (0..16) |_| {
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        _ = try service.pump(frame.allocator());
        var value = try service.task(frame.allocator(), task);
        defer value.deinit();
        try std.testing.expect(value.value.blocker != .denied);
        try std.testing.expectEqual(null, value.value.current_occurrence);
        try std.testing.expect(!value.value.terminal());
    }
}

const Store = @FieldType(native.Namespace, "store");

const omitted_subject: certification.Subject = .{ .task = @splat(47), .work = @splat(92) };

fn pinProgramSlots(service: anytype) !void {
    const owner = service.certifier.?;
    const source = service.roots.source();
    for (0..certification.program_capacity - 1) |index| {
        var artifact: [32]u8 = @splat(0xee);
        artifact[0] = @intCast(index);
        try std.testing.expect(try owner.register(artifact, source));
        try occupy(service.namespace, artifact, source.image.digest, index);
    }
}

fn freeProgramSlots(service: anytype, a: std.mem.Allocator) !void {
    const jobs = try service.certifier.?.jobs(a);
    defer a.free(jobs);
    try std.testing.expectEqual(certification.program_capacity - 1, jobs.len);
    try service.namespace.store.begin();
    defer service.namespace.store.rollback();
    for (jobs) |job| try service.namespace.store.deleteCertification(
        @backingInt(certification.Kind.job),
        std.mem.asBytes(&job.key),
    );
    try service.namespace.commit("certification.test-unpin");
}

fn publishUnderPressure(
    service: anytype,
    guest: *evaluator.Program,
    revision: u64,
    commit: bool,
) !bool {
    const a = std.testing.allocator;
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("pressure"));
    defer a.free(input);
    const driver = try evaluator.Driver.start(
        a,
        guest,
        .{ .initial_args = input },
        service.execution(omitted_subject, 1),
    );
    defer expectCleanup(driver.destroy());
    defer expectCleanup(driver.discard());
    const publication = try driver.drive(a, .none, 256);
    defer a.free(publication.outcome);
    const used = publication.certified orelse return error.MissingPair;
    if (!service.namespace.store.transaction) try service.namespace.store.begin();
    defer service.namespace.store.rollback();
    try service.certifier.?.settle(omitted_subject, revision, used, try driver.source(), null);
    if (commit) try service.namespace.commit("certification.test-pressure");
    return used.attempt != null;
}

fn withGuestProgram(comptime run: anytype) !void {
    const a = std.testing.allocator;
    var resident: FairFixture = undefined;
    try resident.init(a, &fairDeclarations());
    defer resident.deinit();
    var target: IdentityFixture = undefined;
    try target.init(a, &.{});
    defer target.deinit();
    try guestSession(&resident, &target, run);
}

fn guestSession(resident: *FairFixture, target: *IdentityFixture, comptime run: anytype) !void {
    const a = std.testing.allocator;
    var namespace = try native.Namespace.open(a, std.testing.io, try resident.path("turn"));
    defer expectCleanup(namespace.close());
    try namespace.store.begin();
    defer namespace.store.rollback();
    const image = try namespace.store.putObject(target.image);
    try std.testing.expectEqual(target.application.image.reference.digest, image.digest);
    try namespace.commit("test.admit-guest-image");
    var service = try resident.open(&namespace, false);
    defer expectCleanup(service.close(a));
    service.certifier.?.frozen = 1;
    const guest =
        try evaluator.Program.open(a, service.roots.host(), target.application.image, .core);
    defer expectCleanup(guest.close());
    try run(&service, guest);
}

fn splitTurn(service: anytype, guest: *evaluator.Program, comptime probationary: bool) !void {
    const a = std.testing.allocator;
    const owner = service.certifier.?;
    if (probationary) {
        try pinProgramSlots(service);
    } else {
        for (0..certification.probation) |i|
            try std.testing.expect(try publishUnderPressure(service, guest, i + 1, true));
    }
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("split"));
    defer a.free(input);
    const driver = try evaluator.Driver.start(
        a,
        guest,
        .{ .initial_args = input },
        service.execution(omitted_subject, 1),
    );
    defer expectCleanup(driver.destroy());
    defer expectCleanup(driver.discard());
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    try std.testing.expect(!try (try driver.pumpCut(1)).value(driver));
    if (probationary) {
        try freeProgramSlots(service, a);
    } else owner.frozen = owner.now() + 10 * slice_charge;
    try std.testing.expect(try (try driver.pumpCut(std.math.maxInt(u64))).value(driver));
    if (probationary) {
        const revision = try driver.outerRevision();
        const omission = driver.omission() orelse return error.MissingOmission;
        try std.testing.expectEqual(.no_program_slot, omission.reason);
        if (driver.publish(a, .{ .reply = "unsolicited" }, 0)) |result| {
            switch (result) {
                .published => |published| a.free(published.outcome),
                .refused => |refused| if (refused.settlement) |held| driver.settling().?.free(held),
            }
            return error.OverlappingPublication;
        } else |err| try std.testing.expectEqual(error.InvalidState, err);
        try std.testing.expect(driver.advancing());
        try std.testing.expectEqual(revision, try driver.outerRevision());
        const after = driver.omission() orelse return error.MissingOmission;
        try std.testing.expectEqual(omission, after);
    }
    const publication = try driver.drive(a, .none, 0);
    defer a.free(publication.outcome);
    const used = publication.certified orelse return error.MissingPair;
    try std.testing.expect(used.attempt == null);
    try service.namespace.store.begin();
    defer service.namespace.store.rollback();
    try owner.settle(omitted_subject, 33, used, try driver.source(), null);
    try service.namespace.commit("test.split-turn");
    const pair = try owner.pairState(used.pair);
    try std.testing.expectEqual(0, pair.selected);
    if (probationary) {
        try std.testing.expectEqual(.no_program_slot, used.missing);
        try std.testing.expectEqual(1, pair.ordinal);
        try std.testing.expectEqual(0, pair.refusals);
        try std.testing.expectEqual(1, pair.omitted_publications);
        try std.testing.expectEqual(0, pair.mandatory);
    } else {
        try std.testing.expectEqual(null, used.dropped);
        try std.testing.expectEqual(1, pair.unchecked);
        try std.testing.expectEqual(0, pair.overflow);
        try std.testing.expectEqual(1, (try owner.ledger(omitted_subject.task)).opportunities);
        try std.testing.expect(try publishUnderPressure(service, guest, 34, true));
    }
}

fn omittedSplit(service: anytype, guest: *evaluator.Program) !void {
    try splitTurn(service, guest, true);
}

test "native_certification. a split probation turn keeps its original omission at the cut" {
    try withGuestProgram(omittedSplit);
}

fn checkSlotPressure(service: anytype, guest: *evaluator.Program, recover: bool) !void {
    const a = std.testing.allocator;
    const owner = service.certifier.?;
    owner.frozen = std.time.ns_per_s;
    try pinProgramSlots(service);
    try std.testing.expect(!try publishUnderPressure(service, guest, 99, false));
    const rolled = try owner.statistics(a);
    try std.testing.expectEqual(0, rolled.pairs);
    const kind = @backingInt(certification.Kind.overflow);
    const rows = try service.namespace.store.certifications(a, kind);
    defer a.free(rows);
    defer for (rows) |row| a.free(row);
    try std.testing.expectEqual(0, rows.len);
    for (0..certification.probation) |index|
        try std.testing.expect(!try publishUnderPressure(service, guest, 100 + index, true));
    const pair = try rewrittenPair(a, owner);
    const before = try owner.pairState(pair);
    try std.testing.expectEqual(certification.probation, before.publications);
    try std.testing.expectEqual(certification.probation, before.overflow);
    try std.testing.expectEqual(0, before.mandatory);
    try std.testing.expectEqual(0, before.agreements);
    try freeProgramSlots(service, a);
    if (!recover) return;
    for (0..certification.probation) |index|
        try std.testing.expect(try publishUnderPressure(service, guest, 132 + index, true));
    try std.testing.expect(!try publishUnderPressure(service, guest, 164, true));
    const queued = try owner.pairState(pair);
    try std.testing.expectEqual(certification.probation, queued.mandatory);
    try std.testing.expectEqual(0, queued.agreements);
    try std.testing.expectEqual(certification.probation, try drain(service));
    const after = try owner.pairState(pair);
    try std.testing.expectEqual(certification.probation, after.agreements);
    try std.testing.expectEqual(certification.probation, after.overflow);
    for (0..64) |index| {
        owner.frozen = owner.now() + 10 * slice_charge;
        if (try publishUnderPressure(service, guest, 165 + index, true)) break;
    } else return error.NoFundedSelection;
    try std.testing.expectEqual(1, (try owner.pairState(pair)).selected);
    try std.testing.expectEqual(certification.probation, (try owner.pairState(pair)).mandatory);
}

fn attemptPair(attempt: native.testing.state.OpenAttempt) certification.Pair {
    return .{ .artifact = attempt.artifact, .compiler = attempt.compiler, .code = attempt.code };
}

fn parkedWork(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    parked: Parked,
) !native.workspace.Work {
    return (try service.workspaceWork(scratch, parked.task, parked.work)).value;
}

fn waitForWork(service: *OwnerService, work: native.workspace.Work) !void {
    const until = std.Io.Clock.awake.now(service.io).toMilliseconds() + 5_000;
    while (service.runnableWaits(.{ .task = work.task, .work = work.id })) {
        if (std.Io.Clock.awake.now(service.io).toMilliseconds() >= until) return error.TestTimeout;
        try service.io.sleep(.fromMilliseconds(1), .awake);
    }
}

pub fn pumpWork(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    work: native.workspace.Work,
) !void {
    try waitForWork(service, work);
    try pumpWorkNow(service, scratch, work);
}

fn pumpWorkNow(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    work: native.workspace.Work,
) !void {
    const revisions = .{ work.execution_revision, work.control_revision };
    const operation = try std.fmt.allocPrint(scratch, "pump-{d}-{d}", revisions);
    _ = service.workspacePump(scratch, operation, work.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, work.id),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
    }) catch |err| if (err != error.PublicationRefused) return err;
}

fn controlRefusedWork(
    service: *OwnerService,
    owned: *Owned,
    scratch: std.mem.Allocator,
    parked: Parked,
    fenced: bool,
    command: native.workspace.Command,
    reruns: bool,
) !void {
    const refused = (try service.workspaceWork(scratch, parked.task, parked.work)).value;
    try std.testing.expectEqual(.publication_refused, refused.blocker.?);
    try std.testing.expectEqual(.deterministic, refused.cut.?.class.?);
    try std.testing.expect(refused.outer_operation != null);
    if (fenced) {
        try service.namespace.store.begin();
        try service.certifier.?.importFence(attemptPair(parked.attempt), .{});
        try service.namespace.commit("certification.test-fence");
    }
    _ = try service.workspaceControl(
        scratch,
        "refused-turn-control",
        parked.task,
        parked.work,
        refused.execution_revision,
        refused.control_revision,
        command,
    );
    const after = (try service.workspaceWork(scratch, parked.task, parked.work)).value;
    if (fenced or command != .cancel) {
        try std.testing.expectEqual(reruns, rerunsWorkTurn(refused, after));
        if (fenced and after.outer_operation != null)
            try std.testing.expect(!contracts.eql(
                after.outer_operation.?.capsule,
                refused.outer_operation.?.capsule,
            ));
        try pumpWork(service, scratch, after);
        const path = try std.fmt.allocPrint(scratch, "{s}.rerun.bundle", .{owned.path});
        _ = try service.exportCheckpoint(scratch, parked.task, path);
        return;
    }
    try expectAbandonShape(refused, after);
    const path = try std.fmt.allocPrint(scratch, "{s}.abandon.bundle", .{owned.path});
    _ = try service.exportCheckpoint(scratch, parked.task, path);
    for (0..64) |_| {
        const current = (try service.workspaceWork(scratch, parked.task, parked.work)).value;
        if (current.cancellation_applied or current.terminal())
            return std.testing.expectEqual(reruns, rerunsWorkTurn(refused, current));
        try pumpWork(service, scratch, current);
    }
    return error.CancellationNotApplied;
}

fn expectAbandonShape(refused: native.workspace.Work, after: native.workspace.Work) !void {
    try std.testing.expectEqual(refused.execution_revision + 1, after.execution_revision);
    try std.testing.expectEqual(refused.control_revision + 1, after.control_revision);
    try std.testing.expect(contracts.eql(refused.checkpoint, after.checkpoint));
    try std.testing.expectEqual(refused.outcome_kind, after.outcome_kind);
    try std.testing.expectEqual(refused.guest_work, after.guest_work);
    try std.testing.expectEqual(null, after.outer_operation);
    try std.testing.expectEqual(null, after.cut);
    try std.testing.expectEqual(null, after.blocker);
    try std.testing.expectEqual(null, after.runtime_capsule);
    try std.testing.expectEqual(0, after.runtime_dependencies.items.len);
    try std.testing.expect(after.cancellation != null and !after.cancellation_applied);
}

fn rerunsWorkTurn(refused: native.workspace.Work, after: native.workspace.Work) bool {
    if (after.cancellation_applied) return false;
    if (after.terminal()) return after.outcome_kind != .cancelled;
    const pending = after.outer_operation orelse return true;
    return contracts.eql(pending.control, refused.outer_operation.?.control);
}

fn persistedSlotPressure(recover: bool) !void {
    const a = std.testing.allocator;
    var resident: FairFixture = undefined;
    try resident.init(a, &fairDeclarations());
    defer resident.deinit();
    var target: IdentityFixture = undefined;
    try target.init(a, &.{});
    defer target.deinit();
    const path = try resident.path("pressure");
    {
        var namespace = try native.Namespace.open(a, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try resident.open(&namespace, false);
        defer expectCleanup(service.close(a));
        const guest = try evaluator.Program.open(
            a,
            service.roots.host(),
            target.application.image,
            .core,
        );
        defer expectCleanup(guest.close());
        try checkSlotPressure(&service, guest, recover);
    }
    var namespace = try native.Namespace.open(a, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try resident.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const pair = try rewrittenPair(a, owner);
    const stats = try pingReport(&service, &resident, resident.arena.allocator());
    try std.testing.expectEqualStrings("32", try reported(stats, "first32_publications"));
    try std.testing.expectEqualStrings("0", try reported(stats, "first32_publications_compared"));
    const window = try reported(stats, "probation_publications");
    try std.testing.expectEqualStrings(if (recover) "64" else "32", window);
    const compared = try reported(stats, "probation_publications_compared");
    try std.testing.expectEqualStrings(if (recover) "32" else "0", compared);
    try std.testing.expectEqualStrings("32", try reported(stats, "probation_publications_omitted"));
    const rows = try namespace.store.certifications(a, @backingInt(certification.Kind.overflow));
    defer a.free(rows);
    defer for (rows) |row| a.free(row);
    try std.testing.expectEqual(certification.probation, rows.len);
    var seen: [certification.probation]bool = @splat(false);
    for (rows) |raw| {
        const row = std.mem.bytesToValue(certification.Overflow, raw);
        try std.testing.expectEqual(certification.Code.of(pair), row.pair);
        try std.testing.expectEqual(omitted_subject.task, row.task);
        try std.testing.expectEqual(1, row.has_work);
        try std.testing.expectEqual(omitted_subject.work.?, row.work);
        try std.testing.expectEqual(99 + row.ordinal, row.revision);
        try std.testing.expectEqual(.no_program_slot, row.boundary);
        try std.testing.expect(row.key.empty());
        try std.testing.expectEqual(0, row.bytes);
        try std.testing.expectEqual(certification.estimate_default, row.estimate);
        try std.testing.expectEqual(.publication, row.outcome);
        try std.testing.expectEqual(.probation, row.obligation);
        try std.testing.expect(row.ordinal >= 1 and row.ordinal <= certification.probation);
        try std.testing.expect(!seen[row.ordinal - 1]);
        seen[row.ordinal - 1] = true;
    }
}

test "native_certification. seventeenth pair resumes thirty-two mandatory captures after loss" {
    try persistedSlotPressure(true);
}

fn formerPin(code: certification.Code) certification.PairState {
    var former = code;
    former.compiler[0] ^= 0xff;
    return .{
        .pair = former,
        .ordinal = certification.probation,
        .publications = certification.probation,
        .agreements = certification.probation,
        .compared_publications = certification.probation,
        .first32_end_ordinal = certification.probation,
        .first32_publications_compared = certification.probation,
    };
}

fn restartedProbation(service: anytype, guest: *evaluator.Program) !void {
    const a = std.testing.allocator;
    const owner = service.certifier.?;
    const store = &service.namespace.store;
    const kind = @backingInt(certification.Kind.pair);
    owner.frozen = std.time.ns_per_s;
    try pinProgramSlots(service);
    for (0..certification.probation) |index|
        try std.testing.expect(!try publishUnderPressure(service, guest, 1 + index, true));
    const pair = try rewrittenPair(a, owner);
    const source = service.roots.source();
    const resident = try Certification.describePrepared(owner.host, source.prepared);
    var former: [certification.program_capacity + 1]certification.PairState = undefined;
    for (former[0 .. certification.program_capacity - 1], 0..) |*row, index| {
        var artifact: [32]u8 = @splat(0xee);
        artifact[0] = @intCast(index);
        row.* = formerPin(.{ .artifact = artifact, .compiler = pair.compiler, .code = pair.code });
    }
    former[certification.program_capacity - 1] =
        formerPin(.{ .artifact = resident.artifact, .compiler = pair.compiler, .code = pair.code });
    former[certification.program_capacity] = formerPin(.of(pair));
    try store.begin();
    for (&former) |*row| try store.putCertification(
        kind,
        std.mem.asBytes(&row.pair),
        std.mem.asBytes(row),
    );
    try service.namespace.commit("certification.test-former-pin");
    const omitted = try owner.pairState(pair);
    try std.testing.expectEqual(certification.probation, omitted.omitted_publications);
    try std.testing.expectEqual(0, omitted.mandatory);
    try std.testing.expectEqual(0, omitted.compared_publications);
    try freeProgramSlots(service, a);
    for (0..certification.probation) |index|
        try std.testing.expect(try publishUnderPressure(service, guest, 33 + index, true));
    const jobs = try owner.jobs(a);
    defer a.free(jobs);
    try std.testing.expectEqual(certification.probation, jobs.len);
    var first: u64 = std.math.maxInt(u64);
    for (jobs) |job| first = @min(first, job.ordinal);
    try std.testing.expectEqual(certification.probation + 1, first);
    try std.testing.expectEqual(certification.probation, try drain(service));
    const restarted = try owner.pairState(pair);
    try std.testing.expectEqual(certification.probation, restarted.mandatory);
    try std.testing.expectEqual(certification.probation, restarted.compared_publications);
    try std.testing.expectEqual(certification.probation, restarted.omitted_publications);
    for (&former) |*row| {
        const bytes = try store.certification(a, kind, std.mem.asBytes(&row.pair)) orelse
            return error.MissingFormerPin;
        defer a.free(bytes);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(row), bytes);
    }
}

test "native_certification. seventeen pairs restart probation under a new compiler" {
    try withGuestProgram(restartedProbation);
}

test "native_certification. skipped publications survive reopen at their settlement ordinals" {
    try persistedSlotPressure(false);
}

test "native_certification. a first selection inside a transaction receives its key" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("lease"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const guest = try evaluator.Program.open(
        a,
        service.roots.host(),
        fixture.application.image,
        .core,
    );
    defer expectCleanup(guest.close());
    try namespace.store.begin();
    defer namespace.store.rollback();
    try std.testing.expect(try publishUnderPressure(&service, guest, 1, true));
    const pair = try rewrittenPair(a, owner);
    const id = certification.Overflow.id(.of(pair), 1);
    const kind = @backingInt(certification.Kind.overflow);
    try std.testing.expect((try namespace.store.certification(a, kind, &id)) == null);
    try std.testing.expectEqual(0, (try owner.pairState(pair)).omitted_publications);
}

fn occupy(namespace: *native.Namespace, artifact: [32]u8, image: [32]u8, index: usize) !void {
    const job: certification.Job = .{
        .key = .{ .issuer = 1, .sequence = index + 1 },
        .pair = .{ .artifact = artifact, .compiler = @splat(0), .code = @splat(0) },
        .task = @splat(3),
        .has_work = 0,
        .work = @splat(0),
        .image = image,
        .ordinal = index + 1,
        .revision = 0,
        .obligation = .probation,
        .outcome = .publication,
        .estimate = 1,
        .bytes = 0,
    };
    try namespace.store.begin();
    try namespace.store.putCertification(
        @backingInt(certification.Kind.job),
        std.mem.asBytes(&job.key),
        std.mem.asBytes(&job),
    );
    try namespace.commit("certification.test-occupy");
}

fn baseTurn(verdict: certification.Verdict) certification.Verdict {
    return switch (verdict) {
        .agreement => |agreed| .{ .mismatch = .{
            .key = agreed.key,
            .pair = null,
            .step = 0,
            .field = .outcome,
        } },
        .mismatch => |m| .{ .mismatch = .{
            .key = m.key,
            .pair = null,
            .step = m.step,
            .field = m.field,
        } },
        .incomplete => verdict,
    };
}

test "native_certification. a background base-turn mismatch credits and fences nothing" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    const a = fixture.arena.allocator();
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    _ = try submit(&service, a, "base-probation", text("base-probation"));
    const job = try onlyJob(owner);
    const pair = job.pair.toPair();
    const before = try owner.pairState(pair);
    owner.probe.verdict = baseTurn;
    defer owner.probe.verdict = null;
    try std.testing.expect(try service.certify());
    try std.testing.expect(!try hasEvidence(owner, job.key));
    const after = try owner.pairState(pair);
    try std.testing.expectEqual(before.agreements, after.agreements);
    try std.testing.expectEqual(before.incomplete + 1, after.incomplete);
    try std.testing.expectEqual(before.omitted_publications + 1, after.omitted_publications);
    try std.testing.expectEqual(before.compared_publications, after.compared_publications);
    try std.testing.expectEqual(@as(u64, 0), after.fenced);
    try std.testing.expect(!try Certification.fenced(owner.host, pair));
    const row = try owner.unpaired(job.task, job.key) orelse return error.MissingWitness;
    try std.testing.expectEqual(job.key.sequence, row.witness.sequence);
    try std.testing.expectEqual(job.pair, row.pair);
    const fenced = try owner.fences(a);
    try std.testing.expectEqual(@as(usize, 0), fenced.len);
}

test "native_certification. a mismatch for a closed task writes one fence and marks it suspect" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    const a = fixture.arena.allocator();
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const task = try complete(&service, parent, "closed", text(marker ++ "-closed"));
    var closed = try service.task(a, task);
    defer closed.deinit();
    try std.testing.expect(closed.value.terminal());
    owner.probe.tamper = flipMarker;
    try std.testing.expect(try drain(&service) > 0);
    const fenced = try owner.fences(a);
    try std.testing.expectEqual(@as(usize, 1), fenced.len);
    try std.testing.expect(fenced[0].witness.sequence != 0);
    try std.testing.expect(try Certification.fenced(owner.host, fenced[0].pair.toPair()));
    try std.testing.expect(try owner.suspected(.{ .task = task }));
}

const workspace_sources = @import("workspace_sources.zig");
const workspace_support = @import("workspace_test_support.zig");
const OwnerTypes = workspace_support.OwnerTypes;
const OwnerService = native.tasks.Service(OwnerTypes);

const Owned = struct {
    parent: std.mem.Allocator,
    builder: horos.source.Builder,
    built: native.program_construction.Built,
    manifest: []const u8,
    application: native.discovery.Application,
    handlers: native.Registry,
    temporary: std.testing.TmpDir,
    path: []u8,
    launches: Launches,

    fn init(self: *Owned, parent: std.mem.Allocator) !void {
        self.parent = parent;
        self.launches = .{};
        self.builder = horos.source.Builder.init(parent);
        errdefer self.builder.deinit();
        self.built = try workspace_support.compile(
            parent,
            &self.builder,
            try workspace_sources.gcd(&self.builder),
        );
        errdefer self.built.deinit();
        const admitted = try horos.data.program_image.Admitted.decode(parent, self.built.image);
        defer admitted.deinit();
        self.application = .{
            .arena = .init(parent),
            .metadata = .null,
            .manifest = .null,
            .manifest_id = "certification-workspace",
            .image = .of(self.built.image),
            .image_identity = admitted.identity(),
        };
        const a = self.application.arena.allocator();
        self.manifest = try workspace_support.fixtureManifest(
            a,
            self.built.image,
            admitted.identity(),
            "certification-workspace",
        );
        self.application.manifest = (try native.json.parse(a, self.manifest, .{})).value;
        self.handlers = try native.Registry.init(parent, &.{});
        self.temporary = std.testing.tmpDir(.{});
        var buffer: [4096]u8 = undefined;
        const length = try self.temporary.dir.realPath(std.testing.io, &buffer);
        self.path = try std.fmt.allocPrint(parent, "{s}/state", .{buffer[0..length]});
    }

    fn deinit(self: *Owned) void {
        self.launches.close();
        self.parent.free(self.path);
        self.temporary.cleanup();
        self.handlers.deinit();
        self.application.deinit();
        self.built.deinit();
        self.builder.deinit();
    }

    fn assets(self: *Owned) native.discovery.Assets {
        return .{
            .image = self.built.image,
            .application = "certification-workspace",
            .manifest = self.manifest,
        };
    }

    pub fn service(self: *Owned, namespace: *native.Namespace) !OwnerService {
        const roots = try self.launches.core(self.parent, self.application.image);
        return self.serviceRoots(namespace, roots);
    }

    fn serviceRoots(
        self: *Owned,
        namespace: *native.Namespace,
        roots: ?*evaluator.Roots,
    ) !OwnerService {
        return OwnerService.init(
            self.parent,
            std.testing.io,
            namespace,
            self.assets(),
            &self.application,
            self.handlers,
            .{
                .id = "offline",
                .runtime_identity = @splat(42),
                .bytes = "certification-profile",
                .authority = .{ .grants = &.{}, .principal = "test", .tenant = "test" },
                .certification_hold = false,
                .roots = roots,
            },
        );
    }
};

const Parked = struct { task: [16]u8, work: [32]u8, attempt: native.testing.state.OpenAttempt };
const Started = struct { task: [16]u8, work: [32]u8 };

fn startWorkspace(service: *OwnerService, owned: *Owned, scratch: std.mem.Allocator) !Started {
    const submitted = try service.submit(scratch, "parent", .{ 25, 5 });
    const task = submitted.receipt.task;
    return startListWorkspace(service, &owned.builder, scratch, task);
}

pub fn startListWorkspace(
    service: anytype,
    builder: *horos.source.Builder,
    scratch: std.mem.Allocator,
    task: [16]u8,
) !Started {
    const document = try native.source_records.encode(
        scratch,
        try workspace_sources.listLength(builder),
    );
    var diagnostic: native.program_construction.Diagnostic = .{};
    const program = try service.workspaceBuild(scratch, "build", task, document, &diagnostic);
    const input = try scratch.alloc(u8, 32 * 9 + 1);
    var writer: horos.data.wire.Writer = .{ .output = input };
    for (0..32) |index| {
        try writer.natural(1);
        try writer.fixed(u64, @intCast(index));
    }
    try writer.natural(0);
    const started = try service.workspaceStart(
        scratch,
        "start",
        task,
        program.receipt.workspace.?,
        input,
        .{},
    );
    return .{ .task = task, .work = started.receipt.workspace.? };
}

pub fn startDisposal(
    service: anytype,
    a: std.mem.Allocator,
    task: [16]u8,
    comptime disposal: anytype,
) ![32]u8 {
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const source = try native.source_records.encode(a, try disposal(&builder));
    const reply = try service.workspaceCommand(a, "build", task, .{
        .program = .{ .build = .{
            .source = .{ .json_text = .{ .bytes = source } },
            .source_kind = .source_records,
            .exposures = .{ .items = &.{.{ .effect = 0, .class = .observation }} },
        } },
    });
    var program: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&program, reply.program.?.id.bytes);
    const start = try service.workspaceStart(a, "start", task, program, &.{}, .{});
    return start.receipt.workspace.?;
}

pub fn startCleanup(service: anytype, a: std.mem.Allocator, task: [16]u8) !Started {
    const id = try startDisposal(service, a, task, workspace_sources.yieldingDisposal);
    const work = (try service.workspaceWork(a, task, id)).value;
    _ = try service.workspaceControl(
        a,
        "cancel",
        task,
        id,
        work.execution_revision,
        work.control_revision,
        .{ .cancel = .{ .bytes = "stop" } },
    );
    return .{ .task = task, .work = id };
}

fn parkWorkspaceTurn(service: *OwnerService, owned: *Owned) !Parked {
    var arena = std.heap.ArenaAllocator.init(owned.parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    const started = try startWorkspace(service, owned, scratch);
    try advanceListWork(service, scratch, started);
    return parkStartedWorkspaceTurn(service, scratch, started);
}

pub fn advanceListWork(service: anytype, scratch: std.mem.Allocator, started: Started) !void {
    const task = started.task;
    const id = started.work;
    const before = try service.workspaceWork(scratch, task, id);
    _ = try service.workspaceControl(
        scratch,
        "advance",
        task,
        id,
        before.value.execution_revision,
        before.value.control_revision,
        .advance,
    );
}

pub fn parkStartedWorkspaceTurn(
    service: anytype,
    scratch: std.mem.Allocator,
    started: Started,
) !Parked {
    const task = started.task;
    const id = started.work;
    const before = try service.workspaceWork(scratch, task, id);
    _ = try service.workspacePump(scratch, "bounded", task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, id),
            .execution_revision = before.value.execution_revision,
            .control_revision = before.value.control_revision,
        },
        .base_quantum = 1,
    });
    const parked = try service.workspaceWork(scratch, task, id);
    const pending = parked.value.outer_operation orelse return error.TurnNotParked;
    const attempt = pending.attempt orelse return error.AttemptNotRetained;
    try std.testing.expect(service.namespace.attempt_keys.durable >= attempt.key.sequence);
    _ = try drain(service);
    return .{ .task = task, .work = id, .attempt = attempt };
}

fn hasEvidence(owner: *certification.Owner, key: certification.Id) !bool {
    const a = std.testing.allocator;
    const bytes = try owner.evidence(a, key) orelse return false;
    a.free(bytes);
    return true;
}

test "native_certification. sustained foreground load still certifies at the fairness floor" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    for (0..12) |index| {
        var name: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&name, "loaded-{d}", .{index});
        _ = try submit(&service, parent, id, text(id));
    }
    const queued = try owner.jobs(parent);
    defer parent.free(queued);
    try std.testing.expect(queued.len >= 3);
    std.mem.sort(certification.Job, queued, {}, struct {
        fn ordered(_: void, left: certification.Job, right: certification.Job) bool {
            return left.key.sequence < right.key.sequence;
        }
    }.ordered);
    const target = queued[2];
    try std.testing.expectEqual(.probation, target.obligation);
    var target_served = false;
    var session = try native.Session(Types).init(&service);
    defer expectCleanup(session.deinit());
    const step: u64 = 20_000_000;
    const cost = step / 20;
    owner.probe.cost = cost;
    const begun: u64 = 1_000_000_000;
    var instant = begun;
    var served: u64 = 0;
    var foreground: u64 = 0;
    for (0..4096) |_| {
        if (service.runnable.len == 0) break;
        owner.frozen = instant;
        if (!target_served) try std.testing.expect(try hasEvidence(owner, target.key));
        const before = (try owner.statistics(parent)).agreements;
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        try std.testing.expectEqual(.progressed, try session.advance(frame.allocator()));
        try awaitVerifier(&service);
        const certified = (try owner.statistics(parent)).agreements - before;
        if (!target_served and !try hasEvidence(owner, target.key)) {
            try std.testing.expectEqual(@as(u64, 1), certified);
            try std.testing.expect(service.runnable.len > 0);
            target_served = true;
        }
        served += certified;
        foreground += @intFromBool(certified == 0);
        instant += if (certified == 0) step else certified * cost;
    } else return error.UnfinishedLoad;
    try std.testing.expect(target_served);
    try std.testing.expect(served > 0);
    try std.testing.expect(foreground > 0);
    const elapsed = instant - begun;
    try std.testing.expect(served * cost <= elapsed / 1000 * certification.floor_permille + cost);
}

fn requestPing(
    service: anytype,
    fixture: anytype,
    a: std.mem.Allocator,
) !native.json.Value {
    const Protocol = @TypeOf(fixture.*).Protocol;
    var client: native.client.Client(Protocol) = .{ .service = service };
    var connection: native.testing.Connection(Protocol) = .{
        .application = &fixture.application,
        .instance = "certification-host",
        .artifact_identity = @splat(0),
        .client = &client,
        .initialized = true,
    };
    return connection.call(a, .{
        .id = .{ .integer = 1 },
        .method = .ping,
        .params = native.json.object(),
    });
}

fn pingReport(
    service: anytype,
    fixture: anytype,
    a: std.mem.Allocator,
) !native.json.Value {
    const response = try requestPing(service, fixture, a);
    const result = native.json.get(response, "result") orelse return error.MissingResult;
    return native.json.get(result, "certification") orelse error.MissingCertificationReport;
}

fn reported(report: native.json.Value, name: []const u8) ![]const u8 {
    return native.json.text(native.json.get(report, name) orelse return error.MissingField);
}

fn importPingSamples(held: *VerifierFixture, max: u64) !void {
    const state = native.testing.state;
    const archive = native.testing.certification_archive;
    const witness: state.ArchiveWitness = .{
        .issuer = max,
        .sequence = max,
        .step = max,
        .field = max,
    };
    var fences: [65]state.ArchiveFence = undefined;
    var exposures: [65]state.ArchiveExposure = undefined;
    for (&fences, &exposures, 0..) |*fence, *exposure, i| {
        const n: u8 = @intCast(i);
        fence.* = .{
            .pair = .{ .artifact = @splat(n), .compiler = @splat(5), .code = @splat(6) },
            .witness = witness,
        };
        exposure.* = .{
            .work = @splat(n),
            .pair = fence.pair,
            .uses = max,
            .fixed = .{ .first = max, .last = max, .count = max },
            .suspect = true,
            .witness = witness,
        };
    }
    const facts: state.ArchiveCertification = .{
        .hold = false,
        .stages = .{ .items = &.{} },
        .fences = .{ .items = &fences },
        .exposures = .{ .items = &exposures },
    };
    try archive.validate(facts);
    try archive.validateReplay(facts, null);
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    try archive.admitTransfer(held.service.certifier.?, @splat(9), facts, null, false);
    try held.namespace.commit("test.ping-samples");
}

fn pingBatch(held: *VerifierFixture, count: usize, width: usize, wide: bool) !void {
    const json = native.json;
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const a = frame.allocator();
    var client: native.client.Client(Types) = .{ .service = &held.service };
    var connection: native.testing.Connection(Types) = .{
        .application = &held.fixture.application,
        .instance = "01234567890123456789012345678901",
        .artifact_identity = @splat(0),
        .client = &client,
        .initialized = true,
    };
    var batch: json.Value = .{ .array = .init(a) };
    for (0..count) |i| {
        const id = try a.alloc(u8, width);
        @memset(id, @intCast(i));
        var call = json.object();
        try json.put(a, &call, "id", json.string(id));
        try json.put(a, &call, "jsonrpc", json.string("2.0"));
        try json.put(a, &call, "method", json.string("ping"));
        try json.put(a, &call, "params", json.object());
        try batch.array.append(call);
    }
    held.service.scheduling.owner_step_ns_max = 357;
    const encoded = (try connection.reply(a, batch)) orelse return error.MissingReply;
    const decoded = try json.parse(a, encoded, .{});
    const replies = decoded.value.array.items;
    try std.testing.expectEqual(count, replies.len);
    for (batch.array.items, replies, 0..) |call, reply, i| {
        try std.testing.expectEqualStrings(try reported(call, "id"), try reported(reply, "id"));
        const result = json.get(reply, "result") orelse return error.MissingResult;
        const scheduling = json.get(result, "scheduling").?;
        const peak = try reported(scheduling, "owner_step_ns_max");
        try std.testing.expectEqualStrings(if (i == 0) "357" else "0", peak);
        const report = json.get(result, "certification").?;
        try std.testing.expectEqualStrings("65", try reported(report, "fenced"));
        try std.testing.expectEqualStrings("65", try reported(report, "suspects"));
        for ([_][]const u8{ "fences", "suspected" }) |key| {
            const rows = json.get(report, key).?.array.items;
            if (wide and count == 16) {
                try std.testing.expect(rows.len > 0 and rows.len < 64);
            } else try std.testing.expectEqual(64, rows.len);
            for (rows, 0..) |row, j| {
                const artifact: [32]u8 = @splat(@intCast(j));
                const hex = std.fmt.bytesToHex(artifact, .lower);
                try std.testing.expectEqualStrings(&hex, try reported(row, "artifact"));
                const witness = json.get(row, "witness").?;
                const expected = if (wide) "18446744073709551615" else "7";
                try std.testing.expectEqualStrings(expected, try reported(witness, "field"));
            }
        }
    }
}

fn pingHistory(tape: *History.Tape, steps: u8) !void {
    var held: VerifierFixture = undefined;
    try held.init("ping-batch");
    defer held.deinit();
    const wide = try tape.choose(2) == 1;
    try importPingSamples(&held, if (wide) std.math.maxInt(u64) else 7);
    for (0..steps) |i| {
        try pingBatch(&held, 16 - i % 2, 1 + try tape.choose(128), wide);
    }
}

test "native_certification. generated ping batches preserve the measured sample prefixes" {
    try History.check(pingHistory, .ping, 2, &.{ 0, 2 });
}

fn expectReportedRatio(actual: u64, scaled: u128, denominator: u128) !void {
    if (denominator == 0) return std.testing.expectEqual(0, actual);
    const lower = try std.math.mul(u128, actual, denominator);
    try std.testing.expect(lower <= scaled);
    if (actual != std.math.maxInt(u64)) try std.testing.expect(scaled - lower < denominator);
}

test "native_certification. operator rates keep full precision until division" {
    var held: VerifierFixture = undefined;
    try held.init("operator-rates");
    defer held.deinit();
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    const limit = std.math.maxInt(u64);
    const edges = [_]u64{
        0,               1,                         3,
        limit / 1000,    limit / 1000 + 1,          limit / 100,
        limit / 100 + 1, 1_000_000_000_000_000_000, limit,
    };
    const pair_kind = @backingInt(certification.Kind.pair);
    const report_kind = @backingInt(certification.Kind.report);
    const ledger_kind = @backingInt(certification.Kind.ledger);
    for (edges) |n| {
        const pair: certification.PairState = .{
            .pair = .{ .artifact = @splat(1), .compiler = @splat(2), .code = @splat(3) },
            .ordinal = n,
            .publications = n,
        };
        const id = std.mem.asBytes(&pair.pair);
        try store.putCertification(pair_kind, id, std.mem.asBytes(&pair));
        for (edges) |d| {
            const report: certification.Report = .{ .base_publications = d };
            const ledger: certification.Ledger = .{
                .task = @splat(1),
                .earned = d,
                .spent = @min(n, d),
                .overrun = n -| d,
            };
            try store.putCertification(report_kind, "report", std.mem.asBytes(&report));
            try store.putCertification(ledger_kind, &ledger.task, std.mem.asBytes(&ledger));
            const stats = try owner.statistics(std.testing.allocator);
            const wide: u128 = n;
            try expectReportedRatio(stats.t_share_permille, wide * 1000, wide + d);
            try expectReportedRatio(stats.adaptive_rate_permille, wide * 100, d);
        }
    }
}

fn aggregateRates(
    count: u8,
    publications: u64,
    base: u64,
    earned: u64,
    spent: u64,
    overrun: u64,
) !certification.Statistics {
    var held: VerifierFixture = undefined;
    try held.init("aggregate-rates");
    defer held.deinit();
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    const report: certification.Report = .{ .base_publications = base };
    const report_kind = @backingInt(certification.Kind.report);
    const pair_kind = @backingInt(certification.Kind.pair);
    const ledger_kind = @backingInt(certification.Kind.ledger);
    try store.putCertification(report_kind, "report", std.mem.asBytes(&report));
    for (0..count) |i| {
        const byte: u8 = @intCast(i + 1);
        const pair: certification.PairState = .{
            .pair = .{ .artifact = @splat(byte), .compiler = @splat(2), .code = @splat(3) },
            .ordinal = publications,
            .publications = publications,
        };
        const ledger: certification.Ledger = .{
            .task = @splat(byte),
            .earned = earned,
            .spent = spent,
            .overrun = overrun,
        };
        try store.putCertification(pair_kind, std.mem.asBytes(&pair.pair), std.mem.asBytes(&pair));
        try store.putCertification(ledger_kind, &ledger.task, std.mem.asBytes(&ledger));
    }
    return held.service.certifier.?.statistics(std.testing.allocator);
}

test "native_certification. operator rates combine pairs before capping publication counts" {
    const unit: u64 = 1 << 62;
    const stats = try aggregateRates(2, 3 * unit, 2 * unit, 0, 0, 0);
    try std.testing.expectEqual(std.math.maxInt(u64), stats.publications);
    try std.testing.expectEqual(750, stats.t_share_permille);
}

test "native_certification. operator rates are invariant under replication of task accounts" {
    const unit: u64 = 1_000_000_000_000_000_000;
    for ([_]u8{ 1, 18, 19, 20, 40 }) |copies| {
        const stats = try aggregateRates(copies, 0, 0, unit, unit / 2, 0);
        try std.testing.expectEqual(50, stats.adaptive_rate_permille);
        if (copies > 18)
            try std.testing.expectEqual(std.math.maxInt(u64), stats.adaptive_earned_nanoseconds);
    }
}

test "native_certification. ping counts the full history and samples in key order" {
    var held: VerifierFixture = undefined;
    try held.init("ping-history");
    defer held.deinit();
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    for (0..97) |offset| {
        const n: u8 = @intCast(97 - offset);
        const pair: certification.Code = .{
            .artifact = @splat(42),
            .compiler = @splat(8),
            .code = @splat(n),
        };
        const witness: certification.Witness = .{ .issuer = 1, .sequence = n };
        const entry: certification.PairState = .{
            .pair = pair,
            .publications = n,
            .fenced = @intFromBool(n > 1),
            .witness = if (n > 1) witness else .{},
        };
        const id = std.mem.asBytes(&pair);
        const pair_kind = @backingInt(certification.Kind.pair);
        try store.putCertification(pair_kind, id, std.mem.asBytes(&entry));
        if (n == 1) continue;
        const item: certification.Exposure = .{
            .pair = pair,
            .task = @splat(n),
            .first = 1,
            .last = n,
            .uses = n,
            .unchecked = 1,
            .suspect = 1,
            .witness = witness,
        };
        const key = item.task ++ [1]u8{0} ++ item.work ++ id.*;
        const kind = @backingInt(certification.Kind.suspect);
        try store.putCertification(kind, &key, std.mem.asBytes(&item));
    }
    try held.namespace.commit("test.ping-history");
    var scratch: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const totals = try owner.statistics(fixed.allocator());
    try std.testing.expectEqual(97, totals.pairs);
    try std.testing.expectEqual(97 * 49, totals.publications);
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const report = try pingReport(&held.service, &held.fixture, frame.allocator());
    try std.testing.expectEqualStrings("96", try reported(report, "fenced"));
    try std.testing.expectEqualStrings("96", try reported(report, "suspects"));
    const fences = native.json.get(report, "fences").?.array.items;
    const suspects = native.json.get(report, "suspected").?.array.items;
    try std.testing.expectEqual(certification.report_limit, fences.len);
    try std.testing.expectEqual(fences.len, suspects.len);
    for (fences, suspects, 2..) |fence, suspect, n| {
        const uses = try reported(suspect, "uses");
        try std.testing.expectEqual(n, try std.fmt.parseInt(usize, uses, 10));
        try std.testing.expectEqualStrings(uses, try reported(fence, "publications"));
    }
}

test "native_certification. ping reports fences and suspect subjects to the operator" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    var frame = std.heap.ArenaAllocator.init(parent);
    defer frame.deinit();
    const a = frame.allocator();
    const clean = try pingReport(&service, &fixture, a);
    try std.testing.expectEqualStrings("0", try reported(clean, "fenced"));
    const none = native.json.get(clean, "suspected").?.array.items;
    try std.testing.expectEqual(@as(usize, 0), none.len);
    const exposed = try complete(&service, parent, "exposed", text(marker ++ "-report"));
    owner.probe.tamper = flipMarker;
    try std.testing.expect(try drain(&service) > 0);
    const report = try pingReport(&service, &fixture, a);
    try std.testing.expectEqualStrings("1", try reported(report, "fenced"));
    try std.testing.expectEqualStrings("1", try reported(report, "suspects"));
    const fences = native.json.get(report, "fences").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), fences.len);
    const pair = try rewrittenPair(parent, owner);
    try std.testing.expectEqualStrings(
        &std.fmt.bytesToHex(pair.code, .lower),
        try native.json.text(native.json.get(fences[0], "code").?),
    );
    const suspected = native.json.get(report, "suspected").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), suspected.len);
    try std.testing.expectEqualStrings(
        &std.fmt.bytesToHex(exposed, .lower),
        try native.json.text(native.json.get(suspected[0], "task_id").?),
    );
    const witness = native.json.get(suspected[0], "witness").?;
    try std.testing.expect(!std.mem.eql(u8, "0", try reported(witness, "sequence")));
}

fn admittedCheckpoint(service: anytype, a: std.mem.Allocator) ![]u8 {
    const task = try submit(service, a, "constructed", text("constructed"));
    var value = try service.task(a, task);
    defer value.deinit();
    return service.namespace.store.object(a, value.value.checkpoint, null);
}

fn drivenPair(
    service: anytype,
    fixture: *IdentityFixture,
    checkpoint: []const u8,
    execution: evaluator.Execution,
) !?certification.Pair {
    const a = std.testing.allocator;
    const host = service.roots.host();
    const runtime = try service.roots.retainRuntime();
    defer expectCleanup(native.kosmos.recordingHost(host).releaseRuntime(runtime));
    const driver = try evaluator.Driver.openSelected(
        a,
        host,
        fixture.application.image,
        .{ .state = checkpoint },
        runtime,
        execution,
    );
    defer expectCleanup(driver.destroy());
    defer expectCleanup(driver.discard());
    const publication = try driver.drive(a, .none, 256);
    a.free(publication.outcome);
    return (try driver.description()).pair;
}

test "native_certification. first-32 coverage counts only comparisons that ran" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    _ = try complete(&service, parent, "held", @as(u32, 1));
    const held = try owner.statistics(a);
    try std.testing.expectEqual(@as(u64, 1), held.holds);
    try std.testing.expect(held.pending > 0);
    try std.testing.expectEqual(@as(u64, 1), held.first32_publications_compared);
    const queued = try owner.jobs(a);
    try namespace.store.begin();
    for (queued) |job| {
        var lost = job;
        lost.image = @splat(0x5a);
        try namespace.store.putCertification(
            @backingInt(certification.Kind.job),
            std.mem.asBytes(&lost.key),
            std.mem.asBytes(&lost),
        );
    }
    try namespace.commit("certification.test-lose-origins");
    try std.testing.expectEqual(queued.len, try drain(&service));
    const settled = try owner.statistics(a);
    try std.testing.expectEqual(@as(u64, 0), settled.pending);
    try std.testing.expectEqual(held.incomplete + queued.len, settled.incomplete);
    try std.testing.expectEqual(@as(u64, 1), settled.first32_publications_compared);
}

test "native_certification. a driver executes rewritten code only under a certifying subject" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    var frame = std.heap.ArenaAllocator.init(parent);
    defer frame.deinit();
    const checkpoint = try admittedCheckpoint(&service, frame.allocator());
    const subject: certification.Subject = .{ .task = @splat(11) };
    const certified = try drivenPair(&service, &fixture, checkpoint, service.execution(subject, 1));
    try std.testing.expect(certified != null);
    try std.testing.expectEqual(null, try drivenPair(&service, &fixture, checkpoint, .reference));
}

test "native_certification. a fenced workspace turn restarts on base instead of publishing" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    const parked = try parkWorkspaceTurn(&service, &owned);
    const pair: certification.Pair = .{
        .artifact = parked.attempt.artifact,
        .compiler = parked.attempt.compiler,
        .code = parked.attempt.code,
    };
    try namespace.store.begin();
    try owner.importFence(pair, .{});
    try namespace.commit("certification.test-fence");
    const prior = try owner.pairState(pair);
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    const before = try service.workspaceWork(scratch, parked.task, parked.work);
    for (0..64) |round| {
        const current = try service.workspaceWork(scratch, parked.task, parked.work);
        if (current.value.outer_operation == null) break;
        const operation = try std.fmt.allocPrint(scratch, "fenced-{d}", .{round});
        _ = try service.workspacePump(scratch, operation, parked.task, .{
            .expected = .{
                .work = try workspace_support.workspaceRef(scratch, .work, parked.work),
                .execution_revision = current.value.execution_revision,
                .control_revision = current.value.control_revision,
            },
        });
    } else return error.TurnNotSettled;
    const after = try service.workspaceWork(scratch, parked.task, parked.work);
    try std.testing.expect(after.value.execution_revision > before.value.execution_revision);
    const published = try owner.pairState(pair);
    try std.testing.expectEqual(prior.ordinal, published.ordinal);
    try std.testing.expectEqual(prior.publications, published.publications);
    try std.testing.expect(!try owner.suspected(.{ .task = parked.task, .work = parked.work }));
}

fn settleRefusal(
    owner: *certification.Owner,
    subject: certification.Subject,
    revision: u64,
    settlement: evaluator.Refusal,
    source: certification.Source,
) !void {
    defer if (settlement == .captured) std.testing.allocator.free(settlement.captured.record);
    const origin = try owner.registerSettlement(settlement, source);
    defer if (origin) |held| held.deinit();
    const store = &owner.namespace.store;
    const image = source.image.digest;
    const borrowed = store.transaction;
    if (!borrowed) try store.begin();
    errdefer if (!borrowed) store.rollback();
    if (origin) |held| try held.bind(owner);
    try owner.settleIn(subject, revision, settlement, image);
    if (!borrowed) try owner.namespace.commit("certification.refusal");
}

fn capturedRefusal(
    owner: *certification.Owner,
    source: certification.Source,
    prepared: native.kosmos.Prepared,
    arguments: []const u8,
    key: certification.Key,
    pair: certification.Pair,
) !void {
    const a = std.testing.allocator;
    const resident = try owner.host.start(prepared, a, arguments);
    defer expectCleanup(owner.host.discardResident(resident));
    try Certification.arm(owner.host, resident, key.raw());
    const refused = owner.host.publish(resident, .{ .encoded = a }, .resume_yield, .{
        .quantum = 256,
        .checkpoint = .receipt,
    });
    if (refused) |published| {
        a.free(published.outcome.encoded);
        if (published.checkpoint) |checkpoint| a.free(checkpoint.state);
        return error.ExpectedSemanticRefusal;
    } else |err| try std.testing.expectEqual(error.InvalidState, native.kosmos.Scope.code(err));
    const bytes = (try Certification.takeRecord(owner.host, resident, a, key.raw())).?;
    try settleRefusal(owner, adaptive_subject, 1, .{ .captured = .{
        .key = key,
        .pair = pair,
        .record = bytes,
    } }, source);
}

test "native_certification. sixty-five selections inside one transaction all receive keys" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("keys"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const certifier = owner.certifier();
    const source = service.roots.source();
    const prepared = try owner.host.derive(source.prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(prepared));
    const pair = (try Certification.planned(owner.host, prepared)).?;
    const args = try protean.contracts.encodeOwned(Types.Input, a, text("refused"));
    defer a.free(args);
    const head = namespace.store.head;
    var keys: [certification.refusal_envelope + 1]certification.Key = undefined;
    try namespace.store.beginReadOnly();
    defer namespace.store.rollback();
    for (&keys, 1..) |*key, sequence| {
        key.* = switch (try certifier.select(certifier.context, adaptive_subject, pair, source)) {
            .selected => |selected| selected,
            .contingent, .omitted, .skipped => return error.SelectionWithoutKey,
        };
        try std.testing.expectEqual(sequence, key.sequence);
    }
    try std.testing.expectEqualDeep(head, namespace.store.head);
    namespace.store.rollback();
    const refused = keys[keys.len - 17 ..];
    for (refused) |key| try capturedRefusal(owner, source, prepared, args, key, pair);
    try namespace.barrier();
    for (refused) |key| try std.testing.expect(try hasEvidence(owner, key));
    try std.testing.expectEqual(refused.len, try drain(&service));
    const state = try owner.pairState(pair);
    try std.testing.expectEqual(refused.len, state.refusals);
    try std.testing.expectEqual(refused.len, state.compared_refusals);
}

pub fn workspaceQuestion(
    service: anytype,
    a: std.mem.Allocator,
    task: [16]u8,
    yielding: bool,
) ![32]u8 {
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    var module = try workspace_sources.binaryQuestion(&builder);
    if (yielding) {
        const unit = module.failure;
        const boolean = try builder.scalar(bool);
        const effect = builder.functions.items[@intCast(module.entry)].effects[0];
        const entry = try builder.declare(&.{unit}, boolean, &.{effect}, &.{});
        const ask = try builder.term(.{ .call = .{
            .function = module.entry,
            .arguments = &.{try builder.constant(void, {})},
        } });
        try builder.define(entry, try builder.term(.{ .yield_then = ask }));
        module = builder.module(entry, unit);
    }
    const encoded = try native.source_records.encode(a, module);
    const result = try service.workspaceCommand(a, "build-question", task, .{
        .program = .{ .build = .{
            .source = .{ .json_text = .{ .bytes = encoded } },
            .source_kind = .source_records,
            .exposures = .{ .items = &.{.{ .effect = 0, .class = .input }} },
        } },
    });
    return workspace_support.nativeIdentity(result.program orelse return error.NoQuestionProgram);
}

const HoldCase = enum { agreement, mismatch, suspect, base, incomplete, foreign, deferred };

var hold_comparisons: u64 = 0;

fn countComparison(verdict: certification.Verdict) certification.Verdict {
    hold_comparisons += 1;
    return verdict;
}

fn foreignComparison(verdict: certification.Verdict) certification.Verdict {
    var result = verdict;
    if (result == .agreement) result.agreement.key.sequence +%= 1;
    return result;
}

fn incompleteComparison(verdict: certification.Verdict) certification.Verdict {
    return switch (verdict) {
        .agreement => |v| .{ .incomplete = .{ .key = v.key, .reason = .capture } },
        else => verdict,
    };
}

const HeldArchive = struct {
    path: []const u8,
    task: [16]u8,
    work: [32]u8,
    first: native.workspace.Work,
};

fn checkWorkspaceHold(comptime check: HoldCase) !void {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    const exported = try exportHeldArchive(&owned, a, check);
    try verifyHeldArchive(&owned, a, exported);
}

fn exportHeldArchive(owned: *Owned, a: std.mem.Allocator, comptime check: HoldCase) !HeldArchive {
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const owner = service.certifier.?;
    owner.hold = true;
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, check == .suspect);
    if (check == .mismatch) owner.probe.verdict = mismatched;
    if (check == .incomplete) owner.probe.verdict = incompleteComparison;
    if (check == .foreign) owner.probe.verdict = foreignComparison;
    if (check == .deferred) owner.probe.replay_allocator = std.testing.failing_allocator;
    hold_comparisons = 0;
    if (check == .base or check == .suspect) owner.probe.verdict = countComparison;
    if (check == .base) {
        const pair = try rewrittenPair(a, owner);
        try namespace.store.begin();
        try owner.importFence(pair, .{});
        try namespace.commit("certification.test-base");
    }
    const before = try owner.statistics(a);
    const policy: native.workspace.RunPolicy = .{
        .stop = .terminal,
        .continuation = .owner_scheduled,
    };
    const started = try service.workspaceStart(a, "start", task, program, &.{}, policy);
    owner.probe.replay_allocator = null;
    try std.testing.expect(!namespace.store.fenced);
    const id = started.receipt.workspace.?;
    if (check == .suspect) {
        try fenceAfterYield(&service, a, task, id);
    }
    const first = (try service.workspaceWork(a, task, id)).value;
    const after = try owner.statistics(a);
    try std.testing.expectEqual(before.holds + @intFromBool(check == .agreement), after.holds);
    if (check == .agreement or check == .base) {
        try std.testing.expect(first.current_occurrence != null);
    } else {
        try std.testing.expectEqual(null, first.current_occurrence);
        try std.testing.expectEqual(.parked, first.schedule);
        try std.testing.expect(first.blocker != null);
        if (check == .deferred)
            try std.testing.expectEqual(.certification_deferred, first.blocker.?);
        if (check == .suspect or check == .incomplete)
            try std.testing.expectEqual(before.replay_nanoseconds, after.replay_nanoseconds);
        for (service.runnable.items(.subject)) |subject| {
            if (contracts.eql(subject.work, @as(?[32]u8, id))) return error.HeldWorkRunnable;
        }
    }
    const repeated = try service.workspaceStart(a, "start", task, program, &.{}, policy);
    try std.testing.expect(repeated.replayed);
    const again = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(first.current_occurrence, again.current_occurrence);
    try std.testing.expectEqual(after.holds, (try owner.statistics(a)).holds);
    if (check == .suspect or check == .base)
        try std.testing.expectEqual(@as(u64, 0), hold_comparisons);
    const path = try std.fmt.allocPrint(a, "{s}.bundle", .{owned.path});
    _ = try service.exportCheckpoint(a, task, path);
    if (check == .suspect) try disposeSuspect(&service, a, task, id, first);
    return .{ .path = path, .task = task, .work = id, .first = first };
}

fn disposeSuspect(
    service: *OwnerService,
    a: std.mem.Allocator,
    task: [16]u8,
    id: [32]u8,
    first: native.workspace.Work,
) !void {
    _ = try service.workspaceControl(
        a,
        "dispose-suspect",
        task,
        id,
        first.execution_revision,
        first.control_revision,
        .{ .cancel = .{ .bytes = "Operator disposition" } },
    );
    const disposed = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.cancelled, disposed.outcome_kind);
    try std.testing.expectEqual(null, disposed.current_occurrence);
}

fn fenceAfterYield(
    service: *OwnerService,
    a: std.mem.Allocator,
    task: [16]u8,
    id: [32]u8,
) !void {
    const owner = service.certifier.?;
    const namespace = service.namespace;
    const yielded = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.yielded, yielded.outcome_kind);
    const pair = try rewrittenPair(a, owner);
    try namespace.store.begin();
    try owner.importFence(pair, .{});
    try namespace.commit("certification.test-suspect");
    try std.testing.expect(try owner.suspected(.{ .task = task, .work = id }));
    _ = try service.workspaceControl(
        a,
        "advance-held",
        task,
        id,
        yielded.execution_revision,
        yielded.control_revision,
        .advance,
    );
}

fn verifyHeldArchive(owned: *Owned, a: std.mem.Allocator, exported: HeldArchive) !void {
    const first = exported.first;
    const path = try std.fmt.allocPrint(a, "{s}.destination", .{owned.path});
    var destination = try native.Namespace.open(owned.parent, std.testing.io, path);
    defer expectCleanup(destination.close());
    var imported = try owned.service(&destination);
    defer expectCleanup(imported.close(a));
    _ = try imported.importCheckpoint(a, "import-held", exported.path);
    const after = (try imported.workspaceWork(a, exported.task, exported.work)).value;
    try std.testing.expectEqual(first.blocker, after.blocker);
    try std.testing.expectEqual(first.current_occurrence, after.current_occurrence);
    try std.testing.expectEqual(first.checkpoint, after.checkpoint);
}

test "native_certification. incomplete workspace comparisons retain the unadvanced cut" {
    try checkWorkspaceHold(.incomplete);
}

pub var release_failures: u32 = 0;

pub fn exhaustRelease() anyerror!void {
    if (release_failures == 0) return;
    release_failures -= 1;
    return error.OutOfMemory;
}

pub const DeferredQuestion = struct {
    owned: Owned,
    arena: std.heap.ArenaAllocator,
    namespace: native.Namespace,
    service: OwnerService,
    task: [16]u8,
    program: [32]u8,
    running: bool,

    pub fn init(self: *DeferredQuestion) !void {
        try self.prepare();
        errdefer self.deinit();
        try self.launch();
    }

    pub fn prepare(self: *DeferredQuestion) !void {
        const parent = std.testing.allocator;
        try self.owned.init(parent);
        self.arena = .init(parent);
        self.running = false;
    }

    pub fn launch(self: *DeferredQuestion) !void {
        return self.launchQuestion(true);
    }

    fn launchQuestion(self: *DeferredQuestion, yielding: bool) !void {
        const parent = std.testing.allocator;
        self.namespace = try native.Namespace.open(parent, std.testing.io, self.owned.path);
        errdefer expectCleanup(self.namespace.close());
        self.service = try self.owned.service(&self.namespace);
        errdefer expectCleanup(self.service.close(parent));
        const a = self.arena.allocator();
        self.task = (try self.service.submit(a, "parent", .{ 25, 5 })).receipt.task;
        self.program = try workspaceQuestion(&self.service, a, self.task, yielding);
        release_failures = 0;
        self.service.certifier.?.probe.releasing = exhaustRelease;
        self.running = true;
    }

    pub fn shut(self: *DeferredQuestion) void {
        if (!self.running) return;
        self.running = false;
        self.service.certifier.?.probe.releasing = null;
        expectCleanup(self.service.close(std.testing.allocator));
        expectCleanup(self.namespace.close());
    }

    pub fn deinit(self: *DeferredQuestion) void {
        self.shut();
        self.arena.deinit();
        self.owned.deinit();
    }

    pub fn start(self: *DeferredQuestion, name: []const u8) ![32]u8 {
        const policy: native.workspace.RunPolicy = .{
            .stop = .terminal,
            .continuation = .owner_scheduled,
        };
        const a = self.arena.allocator();
        const started =
            try self.service.workspaceStart(a, name, self.task, self.program, &.{}, policy);
        return started.receipt.workspace.?;
    }

    pub fn advance(self: *DeferredQuestion, id: [32]u8, name: []const u8) !native.workspace.Work {
        const before = try self.work(id);
        _ = try self.service.workspaceControl(
            self.arena.allocator(),
            name,
            self.task,
            id,
            before.execution_revision,
            before.control_revision,
            .advance,
        );
        return self.work(id);
    }

    pub fn work(self: *DeferredQuestion, id: [32]u8) !native.workspace.Work {
        return (try self.service.workspaceWork(self.arena.allocator(), self.task, id)).value;
    }

    pub fn expectSettled(self: *DeferredQuestion) !void {
        const kind = @backingInt(certification.Kind.request_stage);
        const rows = try self.namespace.store.certifications(self.arena.allocator(), kind);
        try std.testing.expectEqual(@as(usize, 0), rows.len);
        try std.testing.expectEqual(@as(u32, 0), release_failures);
        try std.testing.expect(!self.namespace.store.fenced);
    }
};

fn foreignVerdict(verdict: Certification.Verdict) Certification.Verdict {
    var changed = verdict;
    switch (changed) {
        inline else => |*value| value.key.sequence +%= 1,
    }
    return changed;
}

fn readmitRefusal(service: *IdentityFixture.Service, overflow: u64) !void {
    const owner = service.certifier.?;
    const source = service.roots.source();
    const pair = try rewrittenPair(std.testing.allocator, owner);
    const key = (try owner.lease());
    try settleRefusal(owner, .{ .task = @splat(9) }, 1, .{ .captured = .{
        .key = key,
        .pair = pair,
        .record = try std.testing.allocator.dupe(u8, "retained"),
    } }, source);
    try service.namespace.barrier();
    try std.testing.expect(try hasEvidence(owner, key));
    const state = try owner.pairState(pair);
    try std.testing.expectEqual(overflow, state.overflow);
}

test "native_certification. many settlements in one transaction all count" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("arrival"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const source = service.roots.source();
    const planned = try owner.host.derive(source.prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(planned));
    const pair = (try Certification.planned(owner.host, planned)).?;
    var keys: [certification.pending_capacity]certification.Key = undefined;
    for (&keys) |*key| key.* = (try owner.lease());
    try namespace.store.begin();
    defer namespace.store.rollback();
    for (keys) |key| try settleRefusal(owner, adaptive_subject, 1, .{ .captured = .{
        .key = key,
        .pair = pair,
        .record = try a.dupe(u8, "refused"),
    } }, source);
    try namespace.stage("test.many-settlements");
    try readmitRefusal(&service, 0);
    try std.testing.expectEqual(keys.len + 1, (try owner.pairState(pair)).mandatory);
}

fn listInput(scratch: std.mem.Allocator, comptime length: usize) ![]u8 {
    const input = try scratch.alloc(u8, length * 9 + 1);
    var writer: horos.data.wire.Writer = .{ .output = input };
    for (0..length) |index| {
        try writer.natural(1);
        try writer.fixed(u64, @intCast(index));
    }
    try writer.natural(0);
    return input;
}

fn label(scratch: std.mem.Allocator, name: []const u8, index: usize) ![]u8 {
    return std.fmt.allocPrint(scratch, "{s}-{d}", .{ name, index });
}

fn advanceWork(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    started: Started,
    turn: usize,
) !void {
    const before = try service.workspaceWork(scratch, started.task, started.work);
    _ = try service.workspaceControl(
        scratch,
        try label(scratch, "turn", turn),
        started.task,
        started.work,
        before.value.execution_revision,
        before.value.control_revision,
        .advance,
    );
}

fn listWork(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    task: [16]u8,
    program: [32]u8,
    index: usize,
) !Started {
    const input = try listInput(scratch, 32);
    const name = try label(scratch, "start", index);
    const started = try service.workspaceStart(scratch, name, task, program, input, .{});
    return .{ .task = task, .work = started.receipt.workspace.? };
}

pub const VerifyHold = struct {
    var released: std.atomic.Value(bool) = .init(true);
    var entered: std.atomic.Value(u32) = .init(0);

    fn hold(_: native.testing.verification.Point) void {
        pause();
    }

    fn pause() void {
        if (entered.fetchAdd(1, .acq_rel) != 0) return;
        const io = std.testing.io;
        while (!released.load(.acquire)) io.sleep(.fromMilliseconds(1), .awake) catch return;
    }

    fn reset() void {
        entered.store(0, .release);
        released.store(false, .release);
    }

    pub fn arm() void {
        reset();
        native.testing.verification.gate = hold;
    }

    pub fn release() void {
        released.store(true, .release);
    }

    pub fn disarm() void {
        released.store(true, .release);
        native.testing.verification.gate = null;
    }

    pub fn reached() !void {
        const io = std.testing.io;
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
        while (entered.load(.acquire) == 0) {
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
                return error.VerifierDidNotStart;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }
};

pub fn awaitVerifier(service: anytype) !void {
    const owner = service.certifier.?;
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
    while (owner.verifier.running()) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
            return error.VerifierDidNotFinish;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    _ = try service.serveVerifications();
}

fn pumpOnce(service: anytype, parent: std.mem.Allocator) !void {
    var frame = std.heap.ArenaAllocator.init(parent);
    defer frame.deinit();
    switch (try service.pump(frame.allocator())) {
        .work => |work| try perform(service, parent, frame.allocator(), work),
        else => {},
    }
}

fn pumpUntilVerifying(service: anytype, parent: std.mem.Allocator) !void {
    for (0..64) |_| {
        if (service.certifier.?.verifier.running()) return VerifyHold.reached();
        try pumpOnce(service, parent);
    }
    return error.HoldNotIssued;
}

fn jobRow(owner: *certification.Owner, key: certification.Id) !?certification.Job {
    const jobs = try owner.jobs(std.testing.allocator);
    defer std.testing.allocator.free(jobs);
    for (jobs) |job| if (contracts.eql(job.key, key)) return job;
    return null;
}

fn firstProbation(owner: *certification.Owner) !certification.Job {
    const jobs = try owner.jobs(std.testing.allocator);
    defer std.testing.allocator.free(jobs);
    var first: ?certification.Job = null;
    for (jobs) |job| {
        if (job.obligation != .probation) continue;
        if (first == null or job.key.sequence < first.?.key.sequence) first = job;
    }
    return first orelse error.MissingProbationJob;
}

fn Opened(comptime Opening: type) type {
    const opened = @typeInfo(@TypeOf(Opening.open)).@"fn".return_type.?;
    return @typeInfo(opened).error_union.payload;
}

const VerifierFixture = struct {
    fixture: IdentityFixture,
    namespace: native.Namespace,
    service: Opened(IdentityFixture),

    fn init(self: *VerifierFixture, name: []const u8) !void {
        const parent = std.testing.allocator;
        try self.fixture.init(parent, &.{});
        errdefer self.fixture.deinit();
        const path = try self.fixture.path(name);
        self.namespace = try native.Namespace.open(parent, std.testing.io, path);
        errdefer expectCleanup(self.namespace.close());
        self.service = try self.fixture.open(&self.namespace, false);
    }

    fn deinit(self: *VerifierFixture) void {
        expectCleanup(self.service.close(self.fixture.arena.allocator()));
        expectCleanup(self.namespace.close());
        self.fixture.deinit();
    }
};

test "native_certification. a probation verdict for a run another owner took over credits nothing" {
    const parent = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("taken-replay");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    _ = try complete(service, parent, "taken", text("taken"));
    const target = try firstProbation(owner);
    const pair = target.pair.toPair();
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try std.testing.expect(try service.certify());
    try VerifyHold.reached();
    var taken = (try jobRow(owner, target.key)).?;
    taken.epoch = @splat(0x5a);
    taken.runs += 1;
    const store = &held.namespace.store;
    try store.begin();
    const kind = @backingInt(certification.Kind.job);
    try store.putCertification(kind, std.mem.asBytes(&taken.key), std.mem.asBytes(&taken));
    try held.namespace.commit("test.taken-run");
    const before = try owner.pairState(pair);
    VerifyHold.release();
    try awaitVerifier(service);
    const after = try owner.pairState(pair);
    try std.testing.expectEqual(before.agreements, after.agreements);
    try std.testing.expectEqual(before.pending_publications, after.pending_publications);
    try std.testing.expect(after.replay_nanoseconds > before.replay_nanoseconds);
    try std.testing.expectEqual(taken, (try jobRow(owner, target.key)).?);
}

const FairVerifier = struct {
    fixture: FairFixture,
    namespace: native.Namespace,
    service: Opened(FairFixture),
    session: native.Session(fair.FairTypes),

    fn init(self: *FairVerifier, name: []const u8, hold: bool) !void {
        const parent = std.testing.allocator;
        try self.fixture.init(parent, &fairDeclarations());
        errdefer self.fixture.deinit();
        const path = try self.fixture.path(name);
        self.namespace = try native.Namespace.open(parent, std.testing.io, path);
        errdefer expectCleanup(self.namespace.close());
        self.service = try self.fixture.open(&self.namespace, hold);
        errdefer expectCleanup(self.service.close(self.fixture.arena.allocator()));
        self.session = try native.Session(fair.FairTypes).init(&self.service);
    }

    fn deinit(self: *FairVerifier) void {
        if (self.service.session_attached) expectCleanup(self.session.deinit());
        expectCleanup(self.service.close(self.fixture.arena.allocator()));
        expectCleanup(self.namespace.close());
        self.fixture.deinit();
    }
};

const startYieldingWork = workspace_support.startYieldingWork;

fn finishRetry(held: *FairVerifier, task: [16]u8) !void {
    const owner = held.service.certifier.?;
    const before = owner.now();
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try pumpUntilVerifying(&held.service, std.testing.allocator);
    VerifyHold.release();
    owner.verifier.join();
    const index = owner.verifier.completed() orelse return error.MissingResult;
    const job = owner.verifier.active()[index].?;
    try std.testing.expectEqual(task, job.ticket.run.hold.publisher.task);
    job.result.finished.output = .{ .retry = .operational };
    const finished = owner.now();
    owner.frozen = finished + std.time.ns_per_s;
    defer owner.frozen = null;
    try std.testing.expect(try held.service.serveVerifications());
    const stage = held.namespace.store.request_holds.stages.get(.{ .task = task }) orelse
        return error.MissingHold;
    try std.testing.expect(stage.wall > 0 and stage.wall <= finished - before);
    try std.testing.expectEqual(1, stage.run.failures);
    try std.testing.expect(!stage.run.live);
}

test "native_certification. a child cannot erase a retry or its accrued cost" {
    var held: FairVerifier = undefined;
    try held.init("retry-child", true);
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    const a = held.fixture.arena.allocator();
    const task = try submit(service, a, "question", @as(u32, 2));
    const id = try startYieldingWork(service, a, task);
    owner.probe.cost = 17;
    try finishRetry(&held, task);
    const initial = (try service.workspaceWork(a, task, id)).value.execution_revision;
    service.runnable.cursor = service.runnable.find(.{ .task = task, .work = id }, 0).?;
    owner.probe.cost = 29;
    for (0..32) |_| {
        try awaitVerifier(service);
        try pumpOnce(service, std.testing.allocator);
        if ((try service.task(a, task)).value.current_occurrence == null) continue;
        if ((try service.workspaceWork(a, task, id)).value.execution_revision == initial) continue;
        try std.testing.expectEqual(46, (try owner.statistics(a)).hold_nanoseconds);
        return;
    }
    return error.MissingScheduledProgress;
}

test "native_certification. a paced comparison keeps priority and accrued cost" {
    var held: FairVerifier = undefined;
    try held.init("paced-comparison", true);
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    const a = held.fixture.arena.allocator();
    const task = try submit(service, a, "question", @as(u32, 2));
    const id = try startYieldingWork(service, a, task);
    owner.probe.cost = 17;
    try finishRetry(&held, task);
    const queue = service.runnable;
    const root: native.workspace.Subject = .{ .task = task };
    const index = queue.find(root, 0).?;
    try std.testing.expectEqual(0, queue.items(.comparison_after)[index]);
    const key = try stagedRootKey(a, &held.namespace, task);
    const before = (try service.workspaceWork(a, task, id)).value.execution_revision;
    owner.verifier.attach(null);
    defer owner.verifier.attach(held.session.mailbox);
    owner.probe.cost = 29;
    for (0..2) |_| {
        var failed = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        owner.probe.replay_allocator = failed.allocator();
        defer owner.probe.replay_allocator = null;
        const start = std.Io.Clock.awake.now(service.io).nanoseconds;
        try pumpOnce(service, a);
        try std.testing.expect(failed.has_induced_failure);
        try std.testing.expect(!service.verifying(root));
        const current = queue.find(root, 0).?;
        try std.testing.expect(queue.items(.comparison_after)[current] > start);
        queue.items(.comparison_after)[current] = std.math.maxInt(i96);
        queue.cursor = queue.find(.{ .task = task, .work = id }, 0).?;
        try std.testing.expectEqual(.idle, try service.pump(a));
        try std.testing.expect(service.shutdownWaiting());
        const child = (try service.workspaceWork(a, task, id)).value;
        try std.testing.expectEqual(before, child.execution_revision);
        try std.testing.expectEqual(key, try stagedRootKey(a, &held.namespace, task));
        queue.items(.comparison_after)[queue.find(root, 0).?] = 0;
    }
    owner.probe.cost = 41;
    try pumpOnce(service, a);
    try std.testing.expect((try service.task(a, task)).value.current_occurrence != null);
    try std.testing.expectEqual(17 + 2 * 29 + 41, (try owner.statistics(a)).hold_nanoseconds);
    for (0..8) |_| {
        try pumpOnce(service, a);
        const child = (try service.workspaceWork(a, task, id)).value;
        if (child.execution_revision > before) return;
    }
    return error.MissingScheduledProgress;
}

const Jobs = native.testing.jobs;

const JobThreads = struct {
    const site_count = @typeInfo(Jobs.Site).@"enum".field_names.len;

    var owner: std.Thread.Id = 0;
    var refusing: [site_count]bool = @splat(false);
    var started: [site_count]std.atomic.Value(u32) = @splat(.init(0));
    var threaded: [site_count]std.atomic.Value(u32) = @splat(.init(0));
    var owned: [site_count]std.atomic.Value(u32) = @splat(.init(0));

    fn reset(refused: []const Jobs.Site) void {
        owner = std.Thread.getCurrentId();
        refusing = @splat(false);
        for (refused) |site| refusing[@backingInt(site)] = true;
        for (0..site_count) |index| {
            started[index].store(0, .release);
            threaded[index].store(0, .release);
            owned[index].store(0, .release);
        }
    }

    fn spawn(site: Jobs.Site) std.Thread.SpawnError!void {
        _ = started[@backingInt(site)].fetchAdd(1, .acq_rel);
        if (refusing[@backingInt(site)]) return error.SystemResources;
    }

    fn ran(site: Jobs.Site) void {
        const index = @backingInt(site);
        if (std.Thread.getCurrentId() == owner) {
            _ = owned[index].fetchAdd(1, .acq_rel);
        } else {
            _ = threaded[index].fetchAdd(1, .acq_rel);
        }
    }

    fn preparing() void {
        ran(.preparation);
    }

    fn realizing() void {
        ran(.realization);
    }

    fn verifying(point: native.testing.verification.Point) void {
        ran(.verification);
        VerifyHold.hold(point);
    }

    fn count(values: *const [site_count]std.atomic.Value(u32), site: Jobs.Site) u32 {
        return values[@backingInt(site)].load(.acquire);
    }
};

fn expectDarwinReplayMapping() !void {
    const c = native.testing.native_c;
    const io = std.testing.io;
    const path = try std.process.executablePathAlloc(io, std.testing.allocator);
    defer std.testing.allocator.free(path);
    const executable = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer executable.close(io);
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const ordinary = try temporary.dir.createFile(io, "ordinary", .{});
    defer ordinary.close(io);
    var image: c.struct_protean_native_stat = undefined;
    try std.testing.expectEqual(0, c.protean_native_fstat(executable.handle, &image));
    try std.testing.expectEqual(0, c.protean_replay_initial_image(
        c.getpid(),
        image.st_dev,
        image.st_ino,
    ));
    try std.testing.expectEqual(0, c.protean_native_fstat(ordinary.handle, &image));
    try std.testing.expectEqual(c.PROTEAN_REPLAY_FOREIGN, c.protean_replay_initial_image(
        c.getpid(),
        image.st_dev,
        image.st_ino,
    ));
}

test "native_certification. capture spool storage is anonymous before its first write" {
    const c = native.testing.native_c;
    const stream = c.protean_native_spool() orelse return error.StorageUnavailable;
    defer _ = c.fclose(stream);
    const fd = c.fileno(stream);
    var file: c.struct_protean_native_stat = undefined;
    try std.testing.expectEqual(0, c.protean_native_fstat(fd, &file));
    try std.testing.expectEqual(0, file.st_nlink);
    try std.testing.expect(c.fcntl(fd, c.F_GETFD) & c.FD_CLOEXEC != 0);
}

const Launch = native.testing.native_c.struct_protean_replay_child;

test "native_certification. a replay of a replaced bound executable settles incomplete for origin" {
    if (@import("builtin").os.tag == .macos) try expectDarwinReplayMapping();
    const c = native.testing.native_c;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(io, .{ .sub_path = "image", .data = "bound" });
    try temporary.dir.writeFile(io, .{ .sub_path = "replacement", .data = "foreign" });
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    var named: [2][4200]u8 = undefined;
    const image = try std.fmt.bufPrintSentinel(&named[0], "{s}/image", .{buffer[0..length]}, 0);
    const replacement =
        try std.fmt.bufPrintSentinel(&named[1], "{s}/replacement", .{buffer[0..length]}, 0);
    try std.testing.expectEqual(0, c.protean_replay_bind(image.ptr));
    defer if (c.protean_replay_bind_running() != 0) @panic("replay image rebinding failed");
    try std.testing.expectEqual(0, c.rename(replacement.ptr, image.ptr));
    var child: Launch = undefined;
    try std.testing.expectEqual(0, c.protean_replay_launch(std.time.us_per_s, 4, &child));
    _ = c.close(child.channel);
    var cost: u64 = 0;
    try std.testing.expectEqual(c.PROTEAN_REPLAY_FOREIGN, c.protean_replay_wait(child, &cost));
    var stop: std.atomic.Value(bool) = .init(false);
    const finished = try native.testing.certification_runner.runUntil(std.testing.allocator, .{
        .key = .{ .issuer = 1, .sequence = 1 },
        .artifact = @splat(0),
        .authorized = @splat(0),
        .runtime = "",
        .image = "",
        .record = "",
        .cursor = "",
        .fuel = 1,
    }, std.time.us_per_s, 0, &stop);
    const settled: native.testing.certification_runner.Output = .{ .verdict = .{
        .incomplete = .{ .key = .{ .issuer = 1, .sequence = 1 }, .reason = .origin },
    } };
    try std.testing.expectEqualDeep(settled, finished.output);
}

fn refuseVerifierThreads() void {
    JobThreads.reset(&.{.verification});
    Jobs.probe = JobThreads.spawn;
    native.testing.verification.gate = JobThreads.verifying;
}

fn restoreVerifierThreads() void {
    Jobs.probe = null;
    native.testing.verification.gate = null;
}

test "native_certification. a probation run whose reservation never committed credits nothing" {
    const parent = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("unreserved-probation");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    _ = try complete(service, parent, "unreserved", text("unreserved"));
    const target = try firstProbation(owner);
    const pair = target.pair.toPair();
    const before = try owner.pairState(pair);
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    VerifyHold.arm();
    defer VerifyHold.disarm();
    owner.verifier.fail_prepare = true;
    try std.testing.expectError(error.OutOfMemory, service.certify());
    owner.verifier.fail_prepare = false;
    try std.testing.expect(!owner.verifier.running());
    try std.testing.expectEqual(target, (try jobRow(owner, target.key)).?);
    owner.probe.crash = .start;
    try std.testing.expectError(error.Crash, service.certify());
    owner.probe.crash = null;
    VerifyHold.release();
    try awaitVerifier(service);
    try std.testing.expectEqual(before.agreements, (try owner.pairState(pair)).agreements);
    try std.testing.expectEqual(target, (try jobRow(owner, target.key)).?);
    VerifyHold.arm();
    try std.testing.expect(try service.certify());
    try VerifyHold.reached();
    const reserved = (try jobRow(owner, target.key)).?;
    try std.testing.expectEqual(.running, reserved.phase);
    try std.testing.expectEqual(owner.epoch, reserved.epoch);
    try std.testing.expectEqual(target.runs + 1, reserved.runs);
    VerifyHold.release();
    try awaitVerifier(service);
    try std.testing.expectEqual(before.agreements + 1, (try owner.pairState(pair)).agreements);
    try std.testing.expectEqual(null, try jobRow(owner, target.key));
}

test "native_certification. a failed program derivation leaves its slot empty" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const path = try fixture.path("derive-fails");
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const source = service.roots.source();
    var held: [native.evaluator.host_capacities.prepared]@TypeOf(source.prepared) = undefined;
    var count: usize = 0;
    defer for (held[0..count]) |prepared| expectCleanup(owner.host.releasePrepared(prepared));
    for (&held) |*slot| {
        slot.* = owner.host.derive(source.prepared, .core) catch |err| {
            if (err != error.RegistryFull) return err;
            break;
        };
        count += 1;
    }
    try std.testing.expect(count > 0 and count < held.len);
    const artifact: [32]u8 = @splat(0xd7);
    try std.testing.expectError(error.RegistryFull, owner.register(artifact, source));
    try std.testing.expectError(error.RegistryFull, owner.register(artifact, source));
    count -= 1;
    expectCleanup(owner.host.releasePrepared(held[count]));
    try std.testing.expect(try owner.register(artifact, source));
}

fn peerPair(index: u8) certification.Pair {
    var pair: certification.Pair = .{
        .artifact = @splat(0x61),
        .compiler = @splat(0x62),
        .code = @splat(0x63),
    };
    pair.artifact[0] = index;
    return pair;
}

test "native_certification. shared roots stay attached until their last borrower closes" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const frame = fixture.arena.allocator();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("borrowers"));
    defer expectCleanup(namespace.close());
    for ([_]bool{ true, false }) |first_leaves| {
        var first = try fixture.open(&namespace, false);
        var first_live = true;
        defer if (first_live) expectCleanup(first.close(frame));
        const host = first.certifier.?.host;
        var second = try IdentityFixture.Service.init(
            a,
            std.testing.io,
            &namespace,
            first.assets,
            first.application,
            first.handlers,
            first.profile.*,
        );
        var second_live = true;
        defer if (second_live) expectCleanup(second.close(frame));
        try std.testing.expectEqual(host, second.certifier.?.host);
        const early = if (first_leaves) &first else &second;
        const late = if (first_leaves) &second else &first;
        try early.close(frame);
        first_live = !first_leaves;
        second_live = first_leaves;
        try std.testing.expect(Certification.attached(host));
        const pair = peerPair(if (first_leaves) 1 else 2);
        const owner = late.certifier.?;
        try std.testing.expect(!try owner.fenced(pair));
        try namespace.store.begin();
        try owner.importFence(pair, .{ .issuer = owner.keyIssuer(), .sequence = 2 });
        try namespace.commit("test.surviving-borrower");
        try std.testing.expect(try owner.fenced(pair));
        try late.close(frame);
        first_live = false;
        second_live = false;
        try std.testing.expect(!Certification.attached(host));
    }
}

test "native_certification. a peer's durable fences decide another service's release" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("peer-fences"));
    defer expectCleanup(namespace.close());
    var fencing = try fixture.open(&namespace, false);
    defer expectCleanup(fencing.close(fixture.arena.allocator()));
    var releasing = try fixture.open(&namespace, false);
    defer expectCleanup(releasing.close(fixture.arena.allocator()));
    try namespace.store.begin();
    for (0..65) |index| try fencing.certifier.?.importFence(peerPair(@intCast(index)), .{});
    try namespace.commit("test.peer-fences");
    const owner = releasing.certifier.?;
    const used: certification.Certified = .{ .pair = peerPair(65), .attempt = null };
    const subject: certification.Subject = .{ .task = @splat(0x65) };
    const source = releasing.roots.source();
    const image = source.image.digest;
    const released = try owner.checkRelease(subject, used, true, null, image, null);
    try std.testing.expect(released == .fenced);
    const gated = try owner.gate(subject, used, source, true, null);
    try std.testing.expect(gated == .fenced);
}

test "native_certification. a peer service leaves an in-flight probation replay alone" {
    const parent = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("peer-probation");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    _ = try complete(service, parent, "peer-probation", text("peer-probation"));
    const target = try firstProbation(owner);
    var peer = try held.fixture.open(&held.namespace, false);
    defer expectCleanup(peer.close(held.fixture.arena.allocator()));
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try std.testing.expect(try service.certify());
    try VerifyHold.reached();
    const issued = (try jobRow(owner, target.key)).?;
    try std.testing.expectEqual(.running, issued.phase);
    const live = try peer.certifier.?.statistics(held.fixture.arena.allocator());
    try std.testing.expectEqual(0, live.interrupted);
    try std.testing.expect(live.pending > 0);
    for (0..4) |_| _ = try peer.certify();
    try std.testing.expectEqual(@as(?certification.Job, issued), try jobRow(owner, target.key));
    VerifyHold.release();
    try awaitVerifier(service);
    try std.testing.expectEqual(null, try jobRow(owner, target.key));
}

const verification_testing = native.testing.verification;

fn failProbationRun(
    service: anytype,
    job: certification.Job,
    spin: u64,
    burn: u64,
) !void {
    try runProbation(service, job, .{
        .replay = .{
            .key = job.key,
            .artifact = job.pair.artifact,
            .authorized = @splat(0),
            .runtime = "",
            .image = "",
            .record = "",
            .cursor = "",
            .fuel = std.math.maxInt(u64),
            .spin = spin,
            .burn = burn,
        },
        .cpu_us = 10 * std.time.us_per_ms,
        .stalls = 0,
    });
}

fn runProbation(
    service: anytype,
    job: certification.Job,
    input: verification_testing.Input,
) !void {
    const owner = service.certifier.?;
    const ticket: certification.Ticket = .{
        .setup = 0,
        .issued = std.Io.Clock.awake.now(owner.io),
        .run = .{ .probation = job },
    };
    _ = (try owner.verifier.start(ticket, input)) orelse return error.VerifierUnavailable;
    try awaitVerifier(service);
}

fn reserveProbation(owner: *certification.Owner, key: certification.Id) !certification.Job {
    var running = (try jobRow(owner, key)) orelse return error.MissingProbationJob;
    running.phase = .running;
    running.epoch = owner.epoch;
    running.runs += 1;
    running.charged = running.estimate;
    const store = &owner.namespace.store;
    try store.begin();
    const kind = @backingInt(certification.Kind.job);
    try store.putCertification(kind, std.mem.asBytes(&running.key), std.mem.asBytes(&running));
    try owner.namespace.commit("test.reserve-probation");
    return running;
}

fn issuedRun(owner: *certification.Owner) !verification_testing.Input {
    for (owner.verifier.active()) |slot| if (slot) |run| return run.input;
    return error.MissingProbationRun;
}

fn expectPacedProbation(service: anytype, key: certification.Id) !void {
    const owner = service.certifier.?;
    const waiting = try jobRow(owner, key) orelse return error.MissingProbationJob;
    const jobs = try owner.jobs(std.testing.allocator);
    defer std.testing.allocator.free(jobs);
    for (0..jobs.len) |_| {
        if (!try service.certify()) break;
        const issued = try issuedRun(owner);
        try std.testing.expect(!contracts.eql(key, issued.replay.key));
        try awaitVerifier(service);
    } else return error.NoIdleTurn;
    try std.testing.expectEqual(@as(?certification.Job, waiting), try jobRow(owner, key));
}

test "native_certification. a probation replay that exhausts or hangs retries wider" {
    const parent = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("probation-escalation");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    _ = try complete(service, parent, "escalation", text("escalation"));
    const target = try firstProbation(owner);
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    try failProbationRun(service, target, 200, 0);
    try expectPacedProbation(service, target.key);
    try failProbationRun(service, target, 0, 10 * std.time.ms_per_s);
    try expectPacedProbation(service, target.key);
    try std.testing.expectEqual(target.key, (try firstProbation(owner)).key);
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try std.testing.expect(try owner.work(.due));
    try VerifyHold.reached();
    const reissued = try issuedRun(owner);
    try std.testing.expectEqual(target.key, reissued.replay.key);
    try std.testing.expectEqual(2 * verification_testing.whole_cpu_us, reissued.cpu_us);
    try std.testing.expectEqual(@as(u64, 1), reissued.stalls);
    VerifyHold.release();
    try awaitVerifier(service);
    try std.testing.expectEqual(null, try jobRow(owner, target.key));
}

test "native_certification. a probation replay closes incomplete once its limit stops growing" {
    const parent = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("probation-ceiling");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    _ = try complete(service, parent, "ceiling", text("ceiling"));
    const target = try firstProbation(owner);
    const pair = target.pair.toPair();
    const before = try owner.pairState(pair);
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    for (0..64) |_| {
        if (try jobRow(owner, target.key) == null) break;
        try failProbationRun(service, try reserveProbation(owner, target.key), 200, 0);
    }
    try std.testing.expectEqual(null, try jobRow(owner, target.key));
    const after = try owner.pairState(pair);
    try std.testing.expectEqual(before.incomplete + 1, after.incomplete);
    try std.testing.expectEqual(before.agreements, after.agreements);
}

fn laterProbation(owner: *certification.Owner, first: certification.Id) !certification.Job {
    const jobs = try owner.jobs(std.testing.allocator);
    defer std.testing.allocator.free(jobs);
    var later: ?certification.Job = null;
    for (jobs) |job| {
        if (job.obligation != .probation or contracts.eql(job.key, first)) continue;
        if (later == null or job.key.sequence < later.?.key.sequence) later = job;
    }
    return later orelse error.MissingProbationJob;
}

fn awaitStoppedVerifier(service: anytype) !void {
    const owner = service.certifier.?;
    owner.verifier.stopping.store(true, .release);
    VerifyHold.release();
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
    while (owner.verifier.running()) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
            return error.VerifierDidNotFinish;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    owner.verifier.stopping.store(false, .release);
    _ = try service.serveVerifications();
}

test "native_certification. an early kill gets an operational retry up to the hard CPU limit" {
    const c = native.testing.native_c;
    var child: Launch = undefined;
    try std.testing.expectEqual(0, c.protean_replay_launch(4 * std.time.us_per_s, 16, &child));
    defer _ = c.close(child.channel);
    const killed = std.c.kill(child.pid, .KILL);
    var cost: u64 = 0;
    const status = c.protean_replay_wait(child, &cost);
    try std.testing.expectEqual(0, killed);
    try std.testing.expectEqual(c.PROTEAN_REPLAY_KILLED, status);
    const failure = native.testing.replay_failure;
    const hard = 4 * std.time.ns_per_s -| native.testing.certification_runner.hard_kill_margin;
    const grant = 4 * std.time.us_per_s;
    for ([_]bool{ false, true }) |restricted| {
        try std.testing.expectEqual(.operational, failure(status, restricted, cost, grant));
        try std.testing.expectEqual(.operational, failure(status, restricted, hard - 1, grant));
    }
    try std.testing.expectEqual(.operational, failure(status, false, hard - 1, grant - 1));
    try std.testing.expectEqual(.restricted, failure(status, true, hard, grant));
    try std.testing.expectEqual(.exhausted, failure(status, false, hard, grant));
}

test "native_certification. a replay killed at a lower inherited CPU limit closes at once" {
    const failure = native.testing.replay_failure;
    const granted = 4 * std.time.us_per_s;
    const spent = 3 * std.time.ns_per_s;
    try std.testing.expectEqual(.restricted, failure(1, true, spent, granted));
    try std.testing.expectEqual(.exhausted, failure(1, false, spent, granted));
    try std.testing.expectEqual(.operational, failure(1, true, std.time.ns_per_ms, granted));
    try std.testing.expectEqual(.hung, failure(3, true, spent, granted));
    const a = std.testing.allocator;
    var replays: certification.Replays = .{};
    defer replays.deinit(a);
    const pair = peerPair(3);
    const key: certification.Key = .{ .issuer = 7, .sequence = 11 };
    try std.testing.expect(try replays.settle(a, key, pair, .{ .retry = .operational }) == .retry);
    const closed = try replays.settle(a, key, pair, .{ .retry = .restricted });
    try std.testing.expect(closed == .decided);
    try std.testing.expect(closed.decided == .incomplete);
    try std.testing.expectEqual(key.raw(), closed.decided.incomplete.key);
    try std.testing.expectEqual(.capture, closed.decided.incomplete.reason);
    const fresh = try replays.settle(a, key, pair, .{ .retry = .operational });
    try std.testing.expect(fresh == .retry);
}

fn failedEndEffect(effect: evaluator.EndEffect, surrender: bool) !void {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const root = try fixture.path("failed-end");
    var namespace = try native.Namespace.open(a, std.testing.io, root);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("failed-end"));
    defer a.free(input);
    const owner = service.certifier.?;
    var fault: SurrenderFault = .{ .inner = owner.certifier(), .failing = false };
    const execution: evaluator.Execution = .{ .certified = .{
        .certifier = fault.certifier(),
        .subject = omitted_subject,
        .revision = 1,
    } };
    const custody = owner.namespace.custody.count();
    const driver = try evaluator.Driver.openSelected(
        a,
        service.roots.host(),
        fixture.application.image,
        .{ .initial_args = input },
        null,
        execution,
    );
    defer expectCleanup(driver.destroy());
    evaluator.kosmos_refusals = .{ .site = .advance, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    switch (try driver.beginAdvance(.none, 256)) {
        .ok => return error.AdvanceAccepted,
        .refused => |refused| try std.testing.expect(refused.settlement == null),
    }
    try std.testing.expect(driver.attemptOpen());
    evaluator.teardown_faults = .{ .effect = effect, .times = 1 };
    defer evaluator.teardown_faults = .{};
    const surrendered = fault.surrendered + @intFromBool(surrender);
    if (surrender) {
        fault.failing = true;
        defer fault.failing = false;
        try std.testing.expectError(error.OutOfMemory, driver.discard());
        try std.testing.expect(driver.ending());
        try std.testing.expectEqual(surrendered, fault.surrendered);
        try std.testing.expectEqual(0, evaluator.teardown_faults.fired);
    }
    try std.testing.expectError(error.Busy, driver.discard());
    try std.testing.expect(driver.ending());
    try std.testing.expectEqual(surrendered + 1, fault.surrendered);
    try std.testing.expectError(error.InvalidState, driver.beginAdvance(.none, 256));
    try driver.discard();
    try std.testing.expectEqual(1, evaluator.teardown_faults.fired);
    try std.testing.expectEqual(surrendered + 1, fault.surrendered);
    try std.testing.expect(!driver.live() and !driver.ending());
    try std.testing.expectEqual(custody, owner.namespace.custody.count());
}

test "native_certification. failure after publication fences the lost work resident" {
    var fixture: DeferredQuestion = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = &fixture.service;
    const a = fixture.arena.allocator();
    _ = try drain(service);
    const start = try service.workspaceStart(a, "yield", fixture.task, fixture.program, &.{}, .{});
    const id = start.receipt.workspace.?;
    const yielded = try fixture.work(id);
    try std.testing.expectEqual(.yielded, yielded.outcome_kind);
    try std.testing.expect(!service.residents.active.?.driver.work.sliced());
    defer evaluator.owner_faults = .{};
    evaluator.owner_faults = .{ .times = 1 };
    try std.testing.expectError(error.OutOfMemory, service.workspaceControl(
        a,
        "cancel",
        fixture.task,
        id,
        yielded.execution_revision,
        yielded.control_revision,
        .{ .cancel = .{ .bytes = "stop" } },
    ));
    try std.testing.expectEqual(1, evaluator.owner_faults.fired);
    try std.testing.expect(fixture.namespace.store.fenced);
    try std.testing.expectError(error.StorageUnavailable, service.pump(a));
}

test "native_certification. a failed end resumes at a failed program release" {
    try failedEndEffect(.release, false);
}

test "native_certification. a failed end resumes at its private host's release" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("failed-private"));
    defer a.free(input);
    const host = try native.kosmos.Host.create(a, .{ .prepared = 2, .resident = 1, .runtime = 1 });
    var owned = true;
    defer if (owned) expectCleanup(host.destroy());
    const driver = try evaluator.Driver.openSelected(
        a,
        host.package(),
        fixture.application.image,
        .{ .initial_args = input },
        null,
        .reference,
    );
    defer expectCleanup(driver.destroy());
    driver.own(.{ .host = host });
    owned = false;
    evaluator.teardown_faults = .{ .effect = .private, .times = 1 };
    defer evaluator.teardown_faults = .{};
    try std.testing.expectError(error.Busy, driver.discard());
    try std.testing.expect(driver.ending());
    try driver.discard();
    try std.testing.expectEqual(1, evaluator.teardown_faults.fired);
    try std.testing.expect(!driver.live() and !driver.ending());
}

fn keyedJob(
    owner: *certification.Owner,
    a: std.mem.Allocator,
    key: certification.Id,
) !?certification.Job {
    var found: ?certification.Job = null;
    for (try owner.jobs(a)) |job| if (contracts.eql(job.key, key)) {
        try std.testing.expectEqual(null, found);
        found = job;
    };
    return found;
}

fn parkedPair(parked: Parked) certification.Pair {
    return .{
        .artifact = parked.attempt.artifact,
        .compiler = parked.attempt.compiler,
        .code = parked.attempt.code,
    };
}

const LiftTransfer = struct {
    const mac = "a377dc4ac846197c7c1d0dbcee3645a180e18b142b976bceb1800c8f804c6a64";
    const linux = "f6a11d017b3355b71176c5b8bd085112d1c2ea4d54cef468817b4f486c9fedf9";
    const darwin = @import("builtin").os.tag == .macos;

    fn fences(
        a: std.mem.Allocator,
        original: native.testing.state.ArchiveFence,
        writer_full: bool,
    ) ![]native.testing.state.ArchiveFence {
        const builtin = @import("builtin");
        const list = try a.alloc(native.testing.state.ArchiveFence, 65);
        for (list, 1..) |*entry, i| {
            entry.* = original;
            entry.pair.artifact[0] ^= @intCast(i);
        }
        const tier = if (darwin == writer_full) mac else linux;
        _ = try std.fmt.hexToBytes(&list[63].pair.compiler, tier);
        list[64] = list[63];
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for ([_][]const u8{
            "kosmos.base-compiler/2",
            &list[63].pair.compiler,
            "A",
            builtin.zig_version_string,
            @tagName(builtin.mode),
        }) |field| {
            var len: [8]u8 = undefined;
            std.mem.writeInt(u64, &len, field.len, .little);
            hash.update(&len);
            hash.update(field);
        }
        list[64].pair.compiler = hash.finalResult();
        return list;
    }

    fn write(
        owned: *Owned,
        source: *native.Namespace,
        task: [16]u8,
        writer_full: bool,
    ) !void {
        const archive = native.testing.archive;
        var arena = std.heap.ArenaAllocator.init(owned.parent);
        defer arena.deinit();
        const a = arena.allocator();
        const target = if (darwin) "x86_64-linux-musl" else "aarch64-macos-none";
        const build = try std.fmt.allocPrint(a, "{{\"target\":\"{s}\",{s}", .{
            target, owned.manifest[1..],
        });
        var manifest = try archive.prepare(a, &source.store, task, build, null);
        const carried = &manifest.certification.fences;
        try std.testing.expectEqual(1, carried.items.len);
        carried.items = try fences(a, carried.items[0], writer_full);
        const path = try std.fmt.allocPrint(a, "{s}.other", .{owned.path});
        _ = try archive.writePrepared(
            a,
            std.testing.io,
            &source.store,
            manifest,
            null,
            build,
            path,
            source,
        );
    }

    fn check(owned: *Owned, task: [16]u8, writer_full: bool) !void {
        var arena = std.heap.ArenaAllocator.init(owned.parent);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try std.fmt.allocPrint(a, "{s}.other", .{owned.path});
        const again = try std.fmt.allocPrint(a, "{s}.reexport", .{owned.path});
        {
            const local = try std.fmt.allocPrint(a, "{s}.receiver", .{owned.path});
            var destination = try native.Namespace.open(owned.parent, std.testing.io, local);
            defer expectCleanup(destination.close());
            var imported = try owned.service(&destination);
            defer expectCleanup(imported.close(owned.parent));
            imported.profile.runtime_identity = @splat(43);
            const result = imported.importCheckpoint(a, "relocated-lift", path);
            if (!writer_full) return std.testing.expectError(error.InvalidArchive, result);
            _ = try result;
            try imported.validateWorkspace(a, task);
            _ = try imported.exportCheckpoint(a, task, again);
        }
        const next = try std.fmt.allocPrint(a, "{s}.next", .{owned.path});
        var restored = try native.Namespace.open(owned.parent, std.testing.io, next);
        defer expectCleanup(restored.close());
        var second = try owned.service(&restored);
        defer expectCleanup(second.close(owned.parent));
        second.profile.runtime_identity = @splat(44);
        _ = try second.importCheckpoint(a, "reimport-lift", again);
        try second.validateWorkspace(a, task);
    }
};

test "native_certification. a recorded lift survives saturation only on the writer" {
    try refusedClientCut(.writer_full);
}

test "native_certification. receiver saturation cannot justify an unrecorded lift" {
    try refusedClientCut(.receiver_full);
}

const ClientCutEnd = enum { answered, cancelled, lifted, writer_full, receiver_full };

fn refusedClientCut(end: ClientCutEnd) !void {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    const task = try writeClientCut(&owned, end);
    if (end == .writer_full or end == .receiver_full)
        try LiftTransfer.check(&owned, task, end == .writer_full);
}

fn writeClientCut(owned: *Owned, end: ClientCutEnd) ![16]u8 {
    const parent = owned.parent;
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    const parked = try parkWorkspaceTurn(&service, owned);
    const held = try parkedWork(&service, scratch, parked);
    const key = parked.attempt.key;
    const owner = service.certifier.?;
    const prior = try owner.pairState(parkedPair(parked));
    _ = try requestParkedCut(&service, scratch, parked, held, "held-cut");
    const answered = try parkedWork(&service, scratch, parked);
    try std.testing.expectEqual(held.control_revision + 1, answered.control_revision);
    try std.testing.expect(answered.runtime_capsule != null);
    try std.testing.expect(contracts.eql(held.outer_operation, answered.outer_operation));
    try std.testing.expect(service.residents.active.?.driver.work.attemptOpen());
    try std.testing.expectEqual(null, try keyedJob(owner, scratch, key));
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .capsule, .times = 1 };
    const refused = requestParkedCut(&service, scratch, parked, answered, "refused-cut");
    try std.testing.expectError(error.InvalidInput, refused);
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expect(!namespace.store.fenced);
    const blocked = try parkedWork(&service, scratch, parked);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try std.testing.expect(blocked.cut != null);
    const job = try keyedJob(owner, scratch, key) orelse return error.SettlementLost;
    try std.testing.expectEqual(.refusal, job.outcome);
    try std.testing.expectEqual(prior.ordinal + 1, job.ordinal);
    try service.validateWorkspace(scratch, parked.task);
    switch (end) {
        .answered => {},
        .cancelled => {
            const stop: native.workspace.Command = .{ .cancel = .{ .bytes = "stop" } };
            try controlRefusedWork(&service, owned, scratch, parked, false, stop, false);
        },
        .lifted, .writer_full, .receiver_full => {
            try liftRefusedWork(&service, owned, scratch, parked);
            if (end != .lifted)
                try LiftTransfer.write(owned, &namespace, parked.task, end == .writer_full);
        },
    }
    return parked.task;
}

fn liftRefusedWork(
    service: *OwnerService,
    owned: *Owned,
    scratch: std.mem.Allocator,
    parked: Parked,
) !void {
    const refused = try parkedWork(service, scratch, parked);
    try service.namespace.store.begin();
    try service.certifier.?.importFence(attemptPair(parked.attempt), .{});
    try service.namespace.commit("certification.test-fence");
    try pumpWork(service, scratch, refused);
    const lifted = try parkedWork(service, scratch, parked);
    if (lifted.cut) |record| try std.testing.expectEqual(null, record.class);
    try std.testing.expect(lifted.blocker != .publication_refused);
    const lift = try liftRevisions(service, scratch, parked.task);
    try std.testing.expectEqual(refused.execution_revision, lift.execution);
    try std.testing.expectEqual(refused.control_revision, lift.control);
    try std.testing.expectEqual(refused.control_revision + 1, lifted.control_revision);
    try std.testing.expect(!service.namespace.store.fenced);
    try service.validateWorkspace(scratch, parked.task);
    const path = try std.fmt.allocPrint(scratch, "{s}.lift.bundle", .{owned.path});
    _ = try service.exportCheckpoint(scratch, parked.task, path);
}

fn liftRevisions(
    service: *OwnerService,
    a: std.mem.Allocator,
    task: [16]u8,
) !@FieldType(native.workspace.PublicationCommand, "lift") {
    const store = &service.namespace.store;
    var events = try store.database.prepare(
        "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WHE" ++
            "RE e.task=? ORDER BY e.seq",
        &.{.{ .blob = &task }},
    );
    defer events.deinit();
    while (try events.step() == .row) {
        const bytes = try events.bytes(0);
        const event_value = (try contracts.decodeOwned(native.testing.state.Event, a, bytes)).value;
        const ref = event_value.workspace_command orelse continue;
        const object = try store.object(a, ref, null);
        const command =
            (try contracts.decodeOwned(native.workspace.PublicationCommand, a, object)).value;
        switch (command) {
            .lift => |lift| return lift,
            else => {},
        }
    }
    return error.MissingLift;
}

fn requestParkedCut(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    parked: anytype,
    work: native.workspace.Work,
    operation: []const u8,
) !native.tasks.Admission {
    return service.workspaceRequestCut(scratch, operation, parked.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, parked.work),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .level = .outer_execution,
    });
}

const Tm1Work = enum { suspend_turn, publish_turn, hold, capacity };

fn tm1WorkSlot(path: Tm1Work) !void {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    const parked = if (path == .hold) blk: {
        const task = (try service.submit(scratch, "parent", .{ 25, 5 })).receipt.task;
        const program = try workspaceQuestion(&service, scratch, task, true);
        break :blk try tm1QuestionSlot(&service, scratch, task, program);
    } else try parkAdaptiveTurn(&service, &owned, scratch);
    const held = try parkedWork(&service, scratch, parked);
    const key = parked.attempt.key;
    try std.testing.expect(namespace.custody.contains(key));
    if (path == .hold) {
        owner.hold = true;
        evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .site = .pump, .times = 1 };
        defer evaluator.kosmos_refusals = .{};
        try s6cPumpQuantum(&service, scratch, held, 1048576);
        try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
        owner.hold = false;
        const next = try parkedWork(&service, scratch, parked);
        try std.testing.expectEqual(.certification_incomplete, next.blocker.?);
        try std.testing.expectEqual(null, next.outer_operation);
        var stage = try certification.request_stage.load(scratch, &namespace.store, .{
            .task = parked.task,
            .work = parked.work,
        }) orelse return error.MissingStagedEvidence;
        defer stage.deinit();
        try std.testing.expectEqual(null, stage.value.key);
        try std.testing.expect(!namespace.store.fenced);
    } else try tm1Drop(&service, scratch, parked, held, path);
    try namespace.barrier();
    try std.testing.expect(!namespace.custody.contains(key));
    if (try owner.selection(parked.task)) |chosen|
        try std.testing.expect(!contracts.eql(chosen.key, key));
    try std.testing.expect(!contracts.eql((try owner.ledger(parked.task)).outstanding, key));
    if (path == .hold) {
        try tm1HoldAcquire(&service, parked);
    } else {
        const started: Started = if (path == .capacity)
            try listWork(&service, scratch, parked.task, held.program, 2)
        else
            .{ .task = parked.task, .work = parked.work };
        const following = try parkNextAdaptiveTurn(&service, scratch, started);
        const fresh = following.attempt.key;
        try std.testing.expect(!contracts.eql(fresh, key));
        try std.testing.expect(contracts.eql((try owner.ledger(parked.task)).outstanding, fresh));
    }
    try workspace_support.expectKeyLinearity(&service, scratch);
    try service.validateWorkspace(scratch, parked.task);
}

fn tm1HoldAcquire(service: *OwnerService, parked: Parked) !void {
    const owner = service.certifier.?;
    try std.testing.expect(try owner.currentHold(parked.task));
    const subject: certification.Subject = .{ .task = parked.task, .work = parked.work };
    const pair = attemptPair(parked.attempt);
    const estimate = (try owner.pairState(pair)).estimate;
    owner.frozen = owner.now() + 1000 * slice_charge;
    const fresh = try owner.adaptive(subject, pair, estimate, owner.now()) orelse
        return error.NoAdaptiveSelection;
    try std.testing.expect(!contracts.eql(fresh, parked.attempt.key));
    try std.testing.expect(contracts.eql((try owner.ledger(parked.task)).outstanding, fresh));
    const chosen = try owner.selection(parked.task) orelse return error.SelectionLost;
    try std.testing.expect(chosen.has_work != 0);
    try std.testing.expectEqual(parked.work, chosen.work);
    try std.testing.expect(contracts.eql(chosen.key, fresh));
    const certifier = owner.certifier();
    try certifier.surrender.?(certifier.context, subject, fresh);
    try service.namespace.barrier();
}

fn tm1Drop(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    parked: Parked,
    held: native.workspace.Work,
    path: Tm1Work,
) !void {
    const key = parked.attempt.key;
    const owner = service.certifier.?;
    const pair = attemptPair(parked.attempt);
    const before = try owner.pairState(pair);
    evaluator.kosmos_refusals = .{
        .err = if (path == .capacity) error.Capacity else error.OutOfMemory,
        .site = .pump,
        .times = if (path == .capacity) 2 else 1,
    };
    defer evaluator.kosmos_refusals = .{};
    try std.testing.expectEqual(key, held.outer_operation.?.attempt.?.key);
    {
        KeyEvents.start();
        defer KeyEvents.stop();
        try s6cPumpQuantum(service, scratch, held, if (path == .suspend_turn) 1 else 1048576);
        var drops: u32 = 0;
        for (KeyEvents.entries.items) |entry|
            drops += @intFromBool(entry.event == .drop and contracts.eql(entry.key, key));
        try std.testing.expectEqual(1, drops);
    }
    const fires: u32 = if (path == .capacity) 2 else 1;
    try std.testing.expectEqual(fires, evaluator.kosmos_refusals.fired);
    try std.testing.expect(!service.namespace.store.fenced);
    const next = try parkedWork(service, scratch, parked);
    if (path == .suspend_turn) {
        const pending = next.outer_operation orelse return error.TurnNotParked;
        try std.testing.expectEqual(null, pending.attempt);
        const omission = pending.omission orelse return error.MissingOmission;
        const dropped = omission.dropped orelse return error.MissingDroppedKey;
        try std.testing.expect(contracts.eql(dropped.key, key));
        try std.testing.expect(dropped.bytes != 0);
    } else {
        if (path == .capacity) {
            try std.testing.expectEqual(.publication_refused, next.blocker.?);
            try std.testing.expectEqual(.deterministic, next.cut.?.class.?);
        } else try std.testing.expectEqual(null, next.outer_operation);
        const after = try owner.pairState(pair);
        try std.testing.expectEqual(before.ordinal + 1, after.ordinal);
        try std.testing.expectEqual(before.overflow + 1, after.overflow);
        try std.testing.expectEqual(before.omitted_publications, after.omitted_publications);
        try std.testing.expectEqual(before.omitted_refusals, after.omitted_refusals);
        const kind = @backingInt(certification.Kind.overflow);
        var count: u32 = 0;
        for (try service.namespace.store.certifications(scratch, kind)) |raw| {
            const row = std.mem.bytesToValue(certification.Overflow, raw);
            if (!contracts.eql(row.key, key)) continue;
            const outcome: certification.Outcome = if (path == .capacity)
                .refusal
            else
                .publication;
            try std.testing.expectEqual(outcome, row.outcome);
            try std.testing.expectEqual(.adaptive, row.obligation);
            try std.testing.expectEqual(.evidence_unavailable, row.boundary);
            try std.testing.expectEqual(after.pair, row.pair);
            try std.testing.expectEqual(after.ordinal, row.ordinal);
            try std.testing.expectEqual(held.execution_revision + 1, row.revision);
            try std.testing.expectEqual(parked.work, row.work);
            try std.testing.expect(row.bytes != 0);
            count += 1;
        }
        try std.testing.expectEqual(1, count);
    }
}

fn tm1QuestionSlot(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    task: [16]u8,
    program: [32]u8,
) !Parked {
    const owner = service.certifier.?;
    for (0..certification.probation + 2) |i| {
        owner.frozen = owner.now() + 1000 * slice_charge;
        const name = try label(scratch, "question-slot", i);
        const opened = try service.workspaceStart(scratch, name, task, program, &.{}, .{});
        const id = opened.receipt.workspace.?;
        const started: Started = .{ .task = task, .work = id };
        const yielded = try s6cWork(service, scratch, started);
        try std.testing.expectEqual(.yielded, yielded.outcome_kind);
        _ = try drain(service);
        owner.frozen = owner.now() + 1000 * slice_charge;
        try s6cPumpQuantum(service, scratch, yielded, 1);
        const held = try s6cWork(service, scratch, started);
        const pending = held.outer_operation orelse return error.TurnNotParked;
        if (try owner.selection(task)) |chosen| {
            const attempt = pending.attempt orelse return error.AttemptNotRetained;
            try std.testing.expect(chosen.has_work != 0);
            try std.testing.expectEqual(id, chosen.work);
            try std.testing.expect(contracts.eql(chosen.key, attempt.key));
            return .{ .task = task, .work = id, .attempt = attempt };
        }
        try s6cPumpQuantum(service, scratch, held, 1048576);
        _ = try drain(service);
    }
    return error.NoAdaptiveSelection;
}

test "native_certification. T-M1 a warm work's dropped slot key has its selection taken" {
    try tm1WorkSlot(.suspend_turn);
    try tm1WorkSlot(.publish_turn);
}

fn putBootSuccession(
    owner: *certification.Owner,
    task: [16]u8,
    id: [32]u8,
    phase: @FieldType(native.testing.state.ControllerSuccession, "phase"),
) !void {
    const a = owner.allocator;
    const store = &owner.namespace.store;
    var root = try store.decodedTask(a, task);
    defer root.deinit();
    var value = root.value;
    const prev = value.revision;
    value.revision += 1;
    value.controller_succession = id;
    value.controller = @splat(1);
    value.current_occurrence = @splat(2);
    try store.putTask(value, prev);
    const ref = try store.putObject("boot");
    if (try store.recordBytes(a, "occurrence", @splat(2), task)) |existing| {
        a.free(existing);
    } else {
        const handoff: [32]u8 = @splat(2);
        const body = try contracts.encodeOwned(native.testing.occurrence.Occurrence, a, .{
            .id = handoff,
            .task = task,
            .request = @splat(3),
            .request_object = ref,
        });
        defer a.free(body);
        const saved_occ = try store.putObject(body);
        try store.database.run("INSERT INTO records VALUES('occurrence',?,?,?)", &.{
            .{ .blob = &handoff }, .{ .blob = &task }, .{ .blob = &saved_occ.digest },
        });
    }
    const SuccessionRow = native.testing.state.ControllerSuccession;
    const row: SuccessionRow = .{
        .id = id,
        .task = task,
        .command = ref,
        .predecessor = @splat(1),
        .handoff = @splat(2),
        .checkpoint = value.checkpoint,
        .outcome = ref,
        .event_cut = value.event_high,
        .next_message = value.next_message,
        .policy = value.profile,
        .phase = phase,
    };
    if (try store.recordBytes(a, "controller_succession", id, task)) |existing| {
        a.free(existing);
        try store.putRecord(SuccessionRow, "controller_succession", id, task, row);
    } else {
        try store.createRecord(SuccessionRow, "controller_succession", id, task, row);
    }
}

fn warmAdaptiveWork(
    service: *OwnerService,
    owned: *Owned,
    scratch: std.mem.Allocator,
) !Started {
    const owner = service.certifier.?;
    const parked = try parkWorkspaceTurn(service, owned);
    const pair = attemptPair(parked.attempt);
    const warming: Started = .{ .task = parked.task, .work = parked.work };
    const program = (try parkedWork(service, scratch, parked)).program;
    for (0..certification.probation + 1) |turn| {
        _ = try drain(service);
        const state = try owner.pairState(pair);
        if (state.compared_publications >= certification.probation) {
            try std.testing.expectEqual(0, state.pending_publications);
            owner.frozen = owner.now();
            return listWork(service, scratch, warming.task, program, 1);
        }
        const value = try s6cWork(service, scratch, warming);
        try std.testing.expect(!value.terminal());
        try advanceWork(service, scratch, warming, turn);
    }
    return error.WorkPairDidNotCompleteProbation;
}

fn parkAdaptiveTurn(service: *OwnerService, owned: *Owned, scratch: std.mem.Allocator) !Parked {
    return parkNextAdaptiveTurn(service, scratch, try warmAdaptiveWork(service, owned, scratch));
}

fn parkNextAdaptiveTurn(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    started: Started,
) !Parked {
    const owner = service.certifier.?;
    for (0..32) |_| {
        owner.frozen = owner.now() + 1000 * slice_charge;
        try s6cPumpQuantum(service, scratch, try s6cWork(service, scratch, started), 1);
        const held = try s6cWork(service, scratch, started);
        if (try owner.selection(started.task)) |chosen| {
            try std.testing.expect(chosen.has_work != 0);
            try std.testing.expectEqual(started.work, chosen.work);
            const pending = held.outer_operation orelse return error.TurnNotParked;
            const attempt = pending.attempt orelse return error.AttemptNotRetained;
            try std.testing.expect(contracts.eql(chosen.key, attempt.key));
            return .{ .task = started.task, .work = started.work, .attempt = attempt };
        }
        try std.testing.expect(!held.terminal());
        if (held.outer_operation != null) try s6cPumpQuantum(service, scratch, held, 1048576);
        _ = try drain(service);
    }
    return error.NoAdaptiveSelection;
}

var suspend_fault: struct { armed: bool = false, fired: u32 = 0 } = .{};

fn failSuspendCommit(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
    if (!suspend_fault.armed or suspend_fault.fired != 0) return;
    if (!std.mem.eql(u8, transition, "workspace.publish")) return;
    suspend_fault.fired += 1;
    return error.InjectedFault;
}

const Suspended = struct { Parked, native.workspace.Work };

fn failedSuspend(owned: *Owned, scratch: std.mem.Allocator) !Suspended {
    const parent = owned.parent;
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const parked = try parkWorkspaceTurn(&service, owned);
    const held = try parkedWork(&service, scratch, parked);
    suspend_fault = .{ .armed = true };
    defer suspend_fault = .{};
    namespace.store.observe_transition = failSuspendCommit;
    defer namespace.store.observe_transition = null;
    const pumped = service.workspacePump(scratch, "failed-suspend", parked.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, parked.work),
            .execution_revision = held.execution_revision,
            .control_revision = held.control_revision,
        },
        .base_quantum = 1,
    });
    try std.testing.expect(std.meta.isError(pumped));
    try std.testing.expectEqual(1, suspend_fault.fired);
    try std.testing.expect(namespace.store.fenced);
    const active = service.residents.active orelse return error.MissingResident;
    const key = active.driver.work.slotKey() orelse return error.MissingAttempt;
    try std.testing.expectEqual(parked.attempt.key, key);
    return .{ parked, held };
}

test "native_certification. T-B9b a failed suspend commit after a pump fences and keeps its slot" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    const parked, const held = try failedSuspend(&owned, scratch);
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const committed = try parkedWork(&service, scratch, parked);
    try std.testing.expect(contracts.eql(held.outer_operation, committed.outer_operation));
    try std.testing.expectEqual(held.execution_revision, committed.execution_revision);
}

const handed_provenance: native.kosmos.Capsule.Provenance = .{
    .execution = @splat(3),
    .custody = @splat(4),
    .publication = null,
};

fn expectCustodyHeld(
    namespace: *native.Namespace,
    roots: *evaluator.Roots,
    root: *evaluator.Root,
) !void {
    var keys = namespace.custody.keyIterator();
    while (keys.next()) |held| {
        const key = held.*;
        const live = root.custodyKey();
        if (live != null and contracts.eql(live.?, key)) continue;
        if (roots.reaper().holdsKey(key)) continue;
        return error.UnheldCustody;
    }
}

test "native_certification. L1 a rebase moves a handed key with the root's driver" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const root_path = try fixture.path("handed-move");
    var namespace = try native.Namespace.open(a, std.testing.io, root_path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("handed-move"));
    defer a.free(input);
    const owner = service.certifier.?;
    const execution: evaluator.Execution = .{ .certified = .{
        .certifier = owner.certifier(),
        .subject = omitted_subject,
        .revision = 1,
    } };
    const roots = service.roots;
    const root = try roots.start(a, @splat(3), .{ .initial_args = input }, execution);
    defer {
        root.retire() catch |err| std.debug.panic("handed retire: {s}", .{@errorName(err)});
        root.destroy() catch |err| std.debug.panic("handed destroy: {s}", .{@errorName(err)});
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const publication = try root.complete(arena.allocator(), .{ .control = .none, .quantum = 256 });
    const certified = publication.certified orelse return error.MissingCertification;
    const attempt = certified.attempt orelse return error.MissingHandedKey;
    const expected = try arena.allocator().dupe(u8, attempt.record);
    const before = evaluator.rootDriver(root);
    const key = before.custodyKey() orelse return error.MissingHandedKey;
    try std.testing.expect(contracts.eql(key, attempt.key));
    try std.testing.expect(!before.attemptOpen() and before.live());
    const custody = namespace.custody.count();
    try expectCustodyHeld(&namespace, roots, root);
    const capsule = try root.parkCapsule(a, handed_provenance);
    defer a.free(capsule);
    const after = evaluator.rootDriver(root);
    try std.testing.expect(after != before);
    const moved = after.custodyKey() orelse return error.MissingHandedKey;
    try std.testing.expect(contracts.eql(key, moved));
    try std.testing.expect(!after.attemptOpen() and after.live());
    try std.testing.expect(!roots.reaper().holdsKey(key));
    try std.testing.expectEqual(custody, namespace.custody.count());
    try expectCustodyHeld(&namespace, roots, root);
    const settlement = root.rejected(certified) orelse return error.ExpectedRefusal;
    const settling = after.settling().?;
    defer settling.free(settlement);
    try std.testing.expect(settlement == .captured);
    try std.testing.expect(contracts.eql(key, settlement.captured.key));
    try std.testing.expectEqualSlices(u8, expected, settlement.captured.record);
    try std.testing.expectEqual(null, after.custodyKey());
    const origin = try owner.registerSettlement(settlement, try root.source());
    defer if (origin) |held| held.deinit();
    try namespace.store.begin();
    defer namespace.store.rollback();
    if (origin) |held| try held.bind(owner);
    try owner.settleIn(settling.subject, settling.revision, settlement, settling.image);
    try namespace.commit("certification.refusal");
    const job = try queuedJob(owner, key) orelse return error.MissingRefusalJob;
    try std.testing.expectEqual(.refusal, job.outcome);
    try std.testing.expectEqual(.probation, job.obligation);
}

test "native_certification. T-B16b a work suspend's copyRecord OutOfMemory drops the attempt" {
    try suspendDropped(.copy, 2);
    try suspendDropped(.runtime, 1);
}

fn suspendDropped(site: evaluator.RefusalSite, times: u32) !void {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    const parked = try parkWorkspaceTurn(&service, &owned);
    const held = try parkedWork(&service, scratch, parked);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .site = site, .times = times };
    defer evaluator.kosmos_refusals = .{};
    _ = try service.workspacePump(scratch, "suspend-dropped", parked.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, parked.work),
            .execution_revision = held.execution_revision,
            .control_revision = held.control_revision,
        },
        .base_quantum = 1,
    });
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expect(!namespace.store.fenced);
    const saved = try parkedWork(&service, scratch, parked);
    try std.testing.expectEqual(null, saved.cut);
    const pending = saved.outer_operation orelse return error.LostSuspension;
    try std.testing.expectEqual(null, pending.attempt);
    const omission = pending.omission orelse return error.LostOmission;
    const dropped = omission.dropped orelse return error.LostDroppedKey;
    try std.testing.expectEqual(parked.attempt.key, dropped.key);
    try service.validateWorkspace(scratch, parked.task);
    evaluator.kosmos_refusals = .{};
    if (site == .runtime) {
        try service.park(scratch);
        const task = (try service.task(scratch, parked.task)).value;
        _ = try service.resumeTask(scratch, "resume-dropped", parked.task, task.revision);
    }
    for (0..64) |_| {
        const current = try parkedWork(&service, scratch, parked);
        if (current.terminal()) break;
        try pumpWork(&service, scratch, current);
    } else return error.UnfinishedWork;
    try service.validateWorkspace(scratch, parked.task);
}

test "native_certification. T-m6 a fenced work's restart floors its first new capsule" {
    try fencedWorkRestart(false, true);
    try fencedWorkRestart(false, false);
    try fencedWorkRestart(true, true);
    try fencedWorkRestart(true, false);
}

pub fn pumpOneSlice(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    work: native.workspace.Work,
    operation: []const u8,
) !void {
    _ = try service.workspacePump(scratch, operation, work.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, work.id),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .base_quantum = 1,
    });
}

fn fencedWorkRestart(drop: bool, cold: bool) !void {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    const parked = try parkWorkspaceTurn(&service, &owned);
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    const Refusals = native.testing.turn_verdict.Operations(OwnerTypes, OwnerService);
    if (drop) {
        evaluator.kosmos_refusals = .{ .site = .copy, .err = error.OutOfMemory, .times = 1 };
        defer evaluator.kosmos_refusals = .{};
        const work = try parkedWork(&service, scratch, parked);
        try pumpOneSlice(&service, scratch, work, "suspend-omitted");
        try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    }
    const before = try service.workspaceWork(scratch, parked.task, parked.work);
    const dropped = before.value.outer_operation.?;
    try std.testing.expectEqual(drop, dropped.omission != null);
    try std.testing.expectEqual(!drop, dropped.attempt != null);
    const floor = (try Refusals.position(&service, scratch, dropped.capsule, 0)).at.revision + 1;
    const pair: certification.Pair = .{
        .artifact = parked.attempt.artifact,
        .compiler = parked.attempt.compiler,
        .code = parked.attempt.code,
    };
    try namespace.store.begin();
    try owner.importFence(pair, .{});
    try namespace.commit("certification.test-fence");
    const Lifecycle = native.testing.lifecycle.Operations(OwnerTypes, OwnerService);
    if (cold and service.residents.active != null) try Lifecycle.endActive(&service, .discard);
    if (!cold) try std.testing.expect(service.residents.active != null);
    evaluator.kosmos_calls = .{};
    var newer: usize = 0;
    for (0..64) |round| {
        const current = try service.workspaceWork(scratch, parked.task, parked.work);
        const pending = current.value.outer_operation orelse break;
        if (!contracts.eql(pending.capsule, dropped.capsule)) {
            const now = try Refusals.position(&service, scratch, pending.capsule, 0);
            try std.testing.expect(now.at.revision >= floor);
            try std.testing.expect(!try Refusals.fencedOperation(&service, pending));
            try std.testing.expectEqual(dropped.control, pending.control);
            try std.testing.expectEqual(dropped.guest_quantum, pending.guest_quantum);
            newer += 1;
            break;
        }
        const operation = try std.fmt.allocPrint(scratch, "floored-{d}", .{round});
        try pumpOneSlice(&service, scratch, current.value, operation);
    } else return error.TurnNotSettled;
    try std.testing.expect(newer > 0);
    try std.testing.expectEqual(1, evaluator.kosmos_calls.begin_advance);
    try service.validateWorkspace(scratch, parked.task);
}

fn s6cWork(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    started: Started,
) !native.workspace.Work {
    return (try service.workspaceWork(scratch, started.task, started.work)).value;
}

fn s6cPumpQuantum(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    work: native.workspace.Work,
    quantum: u64,
) !void {
    const operation = try std.fmt.allocPrint(scratch, "s6c-pump-{s}-{d}-{d}", .{
        std.fmt.bytesToHex(work.id, .lower),
        work.execution_revision,
        work.control_revision,
    });
    _ = service.workspacePump(scratch, operation, work.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, work.id),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .base_quantum = quantum,
    }) catch |err| if (err != error.PublicationRefused) return err;
}

test "native_certification. optional work digest distinguishes null from zero on the same pair" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("opt-digest"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const task: [16]u8 = @splat(0x41);
    const pair: certification.Pair = .{
        .artifact = @splat(0x51),
        .compiler = @splat(0x52),
        .code = @splat(0x53),
    };
    const code: certification.Code = .of(pair);
    const null_sub: certification.Subject = .{ .task = task, .work = null };
    const zero_sub: certification.Subject = .{ .task = task, .work = @splat(0) };
    const job1: certification.Job = .{
        .key = .{ .issuer = 7, .sequence = 1 },
        .pair = code,
        .task = task,
        .has_work = 0,
        .work = @splat(0),
        .image = @splat(0x61),
        .ordinal = 1,
        .revision = 1,
        .obligation = .adaptive,
        .outcome = .publication,
        .estimate = 1,
        .bytes = 1,
    };
    var job2 = job1;
    job2.key.sequence = 2;
    job2.has_work = 1;
    job2.ordinal = 2;
    job2.revision = 2;
    var null_exp: certification.Exposure = .{
        .task = task,
        .has_work = 0,
        .work = @splat(0),
        .pair = code,
        .uses = 1,
    };
    var zero_exp = null_exp;
    zero_exp.has_work = 1;
    try namespace.store.begin();
    try owner.inheritExposure(null_sub, pair, &null_exp, .{}, job1);
    try owner.inheritExposure(zero_sub, pair, &zero_exp, .{}, job2);
    try owner.releaseExposure(job2, true);
    try owner.importFence(pair, .{ .issuer = 9, .sequence = 3, .step = 1, .field = 1 });
    try namespace.commit("test.opt-digest");
    const got_null = (try owner.exposure(null_sub, pair)).?;
    const got_zero = (try owner.exposure(zero_sub, pair)).?;
    try std.testing.expectEqual(@as(u64, 0), got_null.has_work);
    try std.testing.expectEqual(@as(u64, 1), got_zero.has_work);
    try std.testing.expectEqual(@as(u64, 1), got_null.unchecked);
    try std.testing.expectEqual(@as(u64, 0), got_zero.unchecked);
    try std.testing.expect(try owner.suspected(null_sub));
    try std.testing.expect(!try owner.suspected(zero_sub));
    try namespace.store.begin();
    try owner.releaseExposure(job1, true);
    try namespace.commit("test.opt-digest-clear");
    try std.testing.expectEqual(@as(u64, 0), (try owner.exposure(null_sub, pair)).?.unchecked);
}

pub fn forkPublication(task: [16]u8, work: ?[32]u8) certification.Job {
    const pair: certification.Pair = .{
        .artifact = @splat(0x51),
        .compiler = @splat(0x52),
        .code = @splat(0x53),
    };
    return .{
        .key = .{ .issuer = 9 + @as(u64, task[0]), .sequence = 1 },
        .pair = .of(pair),
        .task = task,
        .has_work = @intFromBool(work != null),
        .work = work orelse @splat(0),
        .image = @splat(0x71),
        .ordinal = 1,
        .revision = 4,
        .obligation = .probation,
        .outcome = .publication,
        .estimate = 1,
        .bytes = 1,
    };
}

fn forkJob(task: [16]u8, revision: u64, work: bool) certification.Job {
    var job = forkPublication(task, if (work) @splat(0) else null);
    job.key.sequence = revision;
    job.ordinal = revision;
    job.revision = revision;
    return job;
}

fn seedExposureWindow(
    namespace: *native.Namespace,
    subject: certification.Subject,
    pair: certification.Pair,
    job: certification.Job,
) !void {
    const code: certification.Code = .of(pair);
    const work_bytes: [32]u8 = subject.work orelse @splat(0);
    const tagged = subject.task ++ [1]u8{@intFromBool(subject.work != null)} ++
        work_bytes ++ std.mem.asBytes(&code).*;
    const exposed: certification.Exposure = .{
        .task = subject.task,
        .has_work = @intFromBool(subject.work != null),
        .work = work_bytes,
        .pair = code,
        .uses = 2,
        .unchecked = 2,
        .first = job.revision,
        .last = job.revision + 1,
    };
    var window: certification.ExposureWindow = .{ .fixed = .{} };
    try window.track(job.key, job.revision);
    var second = job.key;
    second.sequence += 10;
    try window.track(second, job.revision + 1);
    try namespace.store.begin();
    try namespace.store.putCertification(
        @backingInt(certification.Kind.exposure),
        &tagged,
        std.mem.asBytes(&exposed),
    );
    try namespace.store.putCertification(
        @backingInt(certification.Kind.exposure_window),
        &tagged,
        std.mem.asBytes(&window),
    );
    try namespace.commit("test.exposure-window");
}

test "native_certification. an incomplete comparison keeps later jobs releasable" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("split"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const pair: certification.Pair = .{
        .artifact = @splat(0x41),
        .compiler = @splat(0x42),
        .code = @splat(0x43),
    };
    for (0..3) |i| {
        const work: ?[32]u8 = switch (i % 3) {
            0 => null,
            1 => @splat(0),
            else => @splat(17),
        };
        const subject: certification.Subject = .{
            .task = @splat(@intCast(i + 1)),
            .work = work,
        };
        var job: certification.Job = .{
            .key = .{ .issuer = 11, .sequence = i + 1 },
            .pair = .of(pair),
            .task = subject.task,
            .has_work = @intFromBool(subject.work != null),
            .work = work orelse @splat(0),
            .image = @splat(0x71),
            .ordinal = 1,
            .revision = 4,
            .obligation = .probation,
            .outcome = .publication,
            .estimate = 1,
            .bytes = 1,
        };
        try seedExposureWindow(&namespace, subject, pair, job);
        try namespace.store.begin();
        defer namespace.store.rollback();
        try owner.releaseExposure(job, false);
        try namespace.commit("test.incomplete");
        try std.testing.expectError(error.CorruptState, projectRemaining(owner, job));
        job.key.sequence += 10;
        job.revision += 1;
        try std.testing.expectEqual(@as(u64, 1), (try projectRemaining(owner, job)).?.count);
        try namespace.store.begin();
        try owner.releaseExposure(job, true);
        try namespace.commit("test.agreed");
        const value = (try owner.exposure(subject, pair)).?;
        try std.testing.expectEqual(1, value.unchecked);
        try std.testing.expectEqual(4, value.first);
        try std.testing.expectEqual(4, value.last);
        try std.testing.expectError(error.CorruptState, projectRemaining(owner, job));
    }
}

fn projectRemaining(owner: *certification.Owner, job: certification.Job) !?certification.Unchecked {
    const row = (try owner.exposure(job.subject(), job.pair.toPair())) orelse
        return error.CorruptState;
    const projected = try certification.Owner.project(&owner.namespace.store, row, job);
    if (projected.replay == null) return error.CorruptState;
    return if (projected.fixed.count == 0) null else projected.fixed;
}

fn replayOn(
    owner: *certification.Owner,
    subject: certification.Subject,
    job: certification.Job,
) !bool {
    const row = (try owner.exposure(subject, job.pair.toPair())) orelse return false;
    const projected = try certification.Owner.project(&owner.namespace.store, row, job);
    return projected.replay != null;
}

test "native_certification. replay distinguishes root and zero work windows" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("split-zero"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const pair: certification.Pair = .{
        .artifact = @splat(0x51),
        .compiler = @splat(0x52),
        .code = @splat(0x53),
    };
    for (0..2) |i| {
        const task: [16]u8 = @splat(@intCast(i + 1));
        const root: certification.Subject = .{ .task = task };
        const zero: certification.Subject = .{ .task = task, .work = @splat(0) };
        const split = if (i == 0) root else zero;
        const other = if (i == 0) zero else root;
        const job: certification.Job = .{
            .key = .{ .issuer = 31, .sequence = i + 1 },
            .pair = .of(pair),
            .task = task,
            .has_work = 1,
            .work = @splat(3),
            .image = @splat(0x71),
            .ordinal = 1,
            .revision = 4,
            .obligation = .probation,
            .outcome = .publication,
            .estimate = 1,
            .bytes = 1,
        };
        var sibling = job;
        sibling.key.issuer += 1;
        try seedExposureWindow(&namespace, split, pair, job);
        try seedExposureWindow(&namespace, other, pair, sibling);
        try settleTaggedSibling(owner, split, other, job, sibling);
        try namespace.store.begin();
        defer namespace.store.rollback();
        const row = (try owner.exposure(split, pair)).?;
        const projected = try certification.Owner.project(&namespace.store, row, job);
        try std.testing.expectEqual(job.key, projected.replay.?.key);
        try std.testing.expectEqual(job.revision, projected.replay.?.revision);
        try std.testing.expect(!try replayOn(owner, other, job));
        try std.testing.expectEqual(1, projected.fixed.count);
        try std.testing.expectEqual(5, projected.fixed.first);
        try owner.releaseExposure(job, true);
        try std.testing.expectEqual(1, (try owner.exposure(split, pair)).?.unchecked);
        try std.testing.expectEqual(2, (try owner.exposure(other, pair)).?.unchecked);
    }
}

fn settleTaggedSibling(
    owner: *certification.Owner,
    split: certification.Subject,
    other: certification.Subject,
    job: certification.Job,
    first: certification.Job,
) !void {
    try owner.namespace.store.begin();
    defer owner.namespace.store.rollback();
    var second = first;
    second.key.sequence += 10;
    second.revision += 1;
    try owner.releaseExposure(first, false);
    try owner.releaseExposure(second, false);
    try owner.releaseExposure(job, true);
    const pair = job.pair.toPair();
    const remaining = (try owner.exposure(split, pair)).?;
    try std.testing.expectEqual(1, remaining.unchecked);
    try std.testing.expectEqual(5, remaining.first);
    try std.testing.expectEqual(2, (try owner.exposure(other, pair)).?.unchecked);
}

fn fillSplitWindow(
    owner: *certification.Owner,
    subject: certification.Subject,
    pair: certification.Pair,
    retired: certification.Job,
) !void {
    try owner.releaseExposure(retired, false);
    var second = retired;
    second.key.sequence += 10;
    second.revision += 1;
    try owner.releaseExposure(second, false);
    var value = (try owner.exposure(subject, pair)).?;
    var live = retired;
    live.key.issuer += 1;
    const width = certification.probation + 1;
    for (0..width) |index| {
        if (index == certification.probation) live.obligation = .adaptive;
        live.key.sequence = index + 1;
        live.revision = index + 6;
        value.uses += 1;
        try owner.inheritExposure(subject, pair, &value, .{}, live);
        try owner.namespace.store.putCertification(
            @backingInt(certification.Kind.job),
            std.mem.asBytes(&live.key),
            std.mem.asBytes(&live),
        );
    }
    try std.testing.expectEqual(width + 2, value.unchecked);
    try std.testing.expectEqual(value.uses, value.unchecked);
    for (0..width) |index| {
        live.obligation = if (index == certification.probation) .adaptive else .probation;
        live.key.sequence = index + 1;
        live.revision = index + 6;
        try owner.releaseExposure(live, true);
        try owner.namespace.store.deleteCertification(
            @backingInt(certification.Kind.job),
            std.mem.asBytes(&live.key),
        );
    }
    const after = (try owner.exposure(subject, pair)).?;
    try std.testing.expectEqual(2, after.unchecked);
    try std.testing.expectEqual(4, after.first);
    try std.testing.expectEqual(5, after.last);
    try std.testing.expectError(error.CorruptState, projectRemaining(owner, retired));
}

fn keepPublication(owner: *certification.Owner, job: certification.Job) !void {
    try owner.namespace.store.putCertification(
        @backingInt(certification.Kind.job),
        std.mem.asBytes(&job.key),
        std.mem.asBytes(&job),
    );
}

fn retainForkJob(
    owner: *certification.Owner,
    window: *certification.ExposureWindow,
    job: certification.Job,
) !void {
    try keepPublication(owner, job);
    try window.track(job.key, job.revision);
}

fn writeTaggedFork(
    owner: *certification.Owner,
    value: certification.Exposure,
    window: ?certification.ExposureWindow,
) !void {
    const store = &owner.namespace.store;
    const id = value.task ++ [1]u8{@intCast(value.has_work)} ++
        value.work ++ std.mem.asBytes(&value.pair).*;
    try owner.putExposure(.{
        .task = value.task,
        .work = if (value.has_work == 0) null else value.work,
    }, value.pair.toPair(), value);
    if (window) |w| {
        const kind = @backingInt(certification.Kind.exposure_window);
        try store.putCertification(kind, &id, std.mem.asBytes(&w));
    }
}

fn recordForkAt(
    owner: *certification.Owner,
    task: [16]u8,
    revision: u64,
    residual: u64,
    fork: struct { id: u8 = 0, change: u8 = 1, event: u64 = 10 },
) !void {
    const State = native.testing.state;
    const store = &owner.namespace.store;
    const object = try store.putObject("fork");
    const initial: State.ControllerResidual = .{
        .id = @splat(fork.id),
        .task = task,
        .controller = @splat(9),
        .succession = @splat(fork.change),
        .initial_checkpoint = object,
        .checkpoint = object,
        .outcome = object,
        .outcome_kind = .requested,
        .current_occurrence = @splat(8),
        .execution_revision = revision,
    };
    var current = initial;
    current.execution_revision = residual;
    try store.createRecord(
        State.ControllerResidual,
        "controller_residual",
        initial.id,
        task,
        current,
    );
    const change: State.ControllerSuccession = .{
        .id = initial.succession,
        .task = task,
        .command = object,
        .predecessor = initial.controller,
        .handoff = initial.current_occurrence.?,
        .checkpoint = object,
        .outcome = object,
        .event_cut = 1,
        .next_message = 1,
        .policy = object,
        .phase = .activated,
        .activation_event = fork.event,
        .residual = initial.id,
    };
    try store.createRecord(
        State.ControllerSuccession,
        "controller_succession",
        change.id,
        task,
        change,
    );
    try store.putEvent(.{
        .task = task,
        .seq = change.activation_event.?,
        .revision = @max(fork.event, revision + 1),
        .kind = .controller,
        .data = .{ .bytes = "{\"operation\":\"" ++ "01010101010101010101010101010101" ++
            "01010101010101010101010101010101" ++
            "\",\"phase\":\"activated\",\"epoch\":\"2\"}" },
        .subject_publications = .{ .items = &.{.{ .residual = .{
            .value = .from(initial),
            .occurrence = null,
        } }} },
    });
}

fn compactShared(work: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("shared-capacity");
    defer held.deinit();
    const owner = held.service.certifier.?;
    const retired = forkJob(@splat(81), 4, work);
    const pair = retired.pair.toPair();
    const zero: certification.Subject = .{ .task = retired.task, .work = @splat(0) };
    const root: certification.Subject = .{ .task = retired.task };
    const subject = if (work) zero else root;
    try seedExposureWindow(&held.namespace, subject, pair, retired);
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const residual: [32]u8 = @splat(if (work) 16 else 0);
    const boot: [32]u8 = @splat(if (work) 0 else 16);
    try owner.activateController(retired.task, residual, boot);
    try fillSplitWindow(owner, subject, pair, retired);
    try expectShared(owner, zero, pair, 2);
    try owner.activateController(retired.task, residual, boot);
    try expectShared(owner, zero, pair, 2);
    const got = (try owner.exposure(zero, pair)).?;
    try std.testing.expectEqual(2, got.unchecked);
    try std.testing.expectEqual(4, got.first);
    try std.testing.expectEqual(5, got.last);
}

test "native_certification. retiring shared jobs keeps their overlap after slot reuse" {
    try compactShared(false);
    try compactShared(true);
}

fn checkPingFailure() !void {
    var held: VerifierFixture = undefined;
    try held.init("ping-failure");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    _ = try pingReport(&held.service, &held.fixture, a);
    const database = held.namespace.store.database;
    try database.exec("CREATE TEMP TABLE certification(unavailable)");
    const response = blk: {
        defer expectCleanup(database.exec("DROP TABLE temp.certification"));
        break :blk try requestPing(&held.service, &held.fixture, a);
    };
    try std.testing.expectEqual(1, native.json.get(response, "id").?.integer);
    const fault = native.json.get(response, "error") orelse return error.MissingFault;
    try std.testing.expectEqualStrings("StorageUnavailable", try reported(fault, "message"));
    _ = try pingReport(&held.service, &held.fixture, a);
}

test "native_certification. ping reports an unavailable certification store and recovers" {
    try checkPingFailure();
}

fn saturatedCopy(reverse: bool, fixed: u64, pending: u64) !void {
    var held: VerifierFixture = undefined;
    try held.init("saturated-fork");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    var window: certification.ExposureWindow = .{
        .fixed = .{ .count = fixed, .first = 1, .last = 1 },
    };
    const first = forkJob(task, 2, !reverse);
    for (0..pending) |i| {
        try retainForkJob(owner, &window, forkJob(task, i + 2, !reverse));
    }
    const total = fixed +| pending;
    var row: certification.Exposure = .{
        .task = task,
        .pair = first.pair,
        .has_work = @intFromBool(reverse),
        .first = 1,
        .last = pending + 1,
        .unchecked = total,
        .uses = total,
        .inherited = fixed,
    };
    row.shared = if (row.has_work == 1) fixed else 0;
    try writeTaggedFork(owner, row, window);
    row.has_work = 1 - row.has_work;
    row.shared = if (row.has_work == 1) fixed else 0;
    try writeTaggedFork(owner, row, window);
    const pair = row.pair.toPair();
    const before = (try owner.exposure(first.subject(), pair)).?;
    try std.testing.expectEqual(total, before.uses);
    try std.testing.expectEqual(total, before.unchecked);
    try owner.releaseExposure(first, true);
    const after = (try owner.exposure(first.subject(), pair)).?;
    try std.testing.expectEqual(total, after.uses);
    try std.testing.expectEqual(fixed +| (pending - 1), after.unchecked);
    try std.testing.expectEqual(1, after.first);
    try std.testing.expectEqual(if (pending == 1) @as(u64, 1) else pending + 1, after.last);
}

test "native_certification. shared publications survive saturated aggregate deduplication" {
    const limit = std.math.maxInt(u64);
    try saturatedCopy(true, limit, 1);
    try saturatedCopy(false, limit - 1, 2);
}

test "native_certification. shared publications retain exact counts up to saturation" {
    try saturatedCopy(true, 3, 1);
    try saturatedCopy(false, std.math.maxInt(u64) - 2, 2);
}

fn reciprocalFork(zero: bool, pending: bool, agree: bool, coincident: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("reciprocal-fork");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const work: [32]u8 = @splat(if (zero) 0 else 17);
    var job = forkJob(task, if (coincident) 1 else 2, true);
    job.work = work;
    const root = certification.Subject{ .task = task };
    const pair = job.pair.toPair();
    var row = certification.Exposure{
        .task = task,
        .pair = job.pair,
        .uses = 1,
        .unchecked = 1,
        .first = 1,
        .last = 1,
    };
    try writeTaggedFork(owner, row, null);
    row.has_work = 1;
    row.work = work;
    row.first = job.revision;
    row.last = job.revision;
    var window = certification.ExposureWindow{ .fixed = .{} };
    if (pending) try retainForkJob(owner, &window, job);
    try writeTaggedFork(owner, row, if (pending) window else null);
    try owner.activateController(task, work, work);
    for ([_]certification.Subject{ root, job.subject() }) |subject| {
        const value = (try owner.exposure(subject, pair)).?;
        try std.testing.expectEqual(2, value.uses);
        try std.testing.expectEqual(2, value.unchecked);
        try std.testing.expectEqual(1, value.first);
        try std.testing.expectEqual(job.revision, value.last);
        const keyed = pending and subject.work == null;
        try std.testing.expectEqual(@intFromBool(!keyed), value.inherited);
    }
    if (pending) {
        try std.testing.expect(try replayOn(owner, root, job));
        try owner.releaseExposure(job, agree);
    }
    const left = (try owner.exposure(root, pair)).?;
    const right = (try owner.exposure(job.subject(), pair)).?;
    const expected: u64 = if (pending and agree) 1 else 2;
    try std.testing.expectEqual(expected, left.unchecked);
    try std.testing.expectEqual(expected, right.unchecked);
    const common = (try certification.Owner.project(&owner.namespace.store, right, null)).shared;
    try std.testing.expectEqual(expected, common);
}

test "native_certification. reciprocal zero subjects retain distinct fixed uses and overlap" {
    try reciprocalFork(true, false, false, false);
    try reciprocalFork(true, true, false, true);
}

fn residentPublication(comptime boot: bool, comptime work: bool) !void {
    const a = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("resident-publication");
    defer held.deinit();
    const first = &held.service;
    try warm(first, a, certification.probation);
    _ = try drain(first);
    var second = try held.fixture.open(&held.namespace, false);
    defer expectCleanup(second.close(held.fixture.arena.allocator()));
    const owner = first.certifier.?;
    const task = try submit(first, a, "resident", text("resident"));
    const subject = certification.Subject{ .task = task, .work = @splat(0) };
    const pair = try rewrittenPair(a, owner);
    const estimate = (try owner.pairState(pair)).estimate;
    const role: certification.request_stage.Role =
        if (work) .work else if (boot) .boot else .residual;
    const execution = if (@hasDecl(@TypeOf(first.*), "executionFor"))
        first.executionFor(role, subject, 1)
    else
        first.execution(subject, 1);
    const certifier = execution.certified.certifier;
    const source = first.roots.source();
    owner.frozen = owner.now();
    const initial = try certifier.select(certifier.context, subject, pair, source);
    try std.testing.expect(initial == .skipped);
    owner.frozen = owner.now() + 10 * @max(estimate, slice_charge);
    const selected = try certifier.select(certifier.context, subject, pair, source);
    try std.testing.expect(selected == .selected);
    const key = selected.selected;
    try std.testing.expectEqual(key, (try owner.ledger(task)).outstanding);
    const peer = second.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try peer.settle(subject, 1, null, second.roots.source(), null);
    store.rollback();
    try std.testing.expectEqual(key, (try owner.ledger(task)).outstanding);
    try std.testing.expectEqual(estimate, (try owner.ledger(task)).reserved);
    try store.begin();
    try peer.settle(subject, 1, null, second.roots.source(), null);
    try held.namespace.commit("test.resident-publication");
    const after = try owner.ledger(task);
    if (work) {
        try std.testing.expectEqual(null, try owner.selection(task));
        try std.testing.expect(after.outstanding.empty());
        try std.testing.expectEqual(0, after.reserved);
    } else {
        try std.testing.expectEqual(key, after.outstanding);
        try std.testing.expectEqual(estimate, after.reserved);
        try std.testing.expectEqual(key, (try owner.selection(task)).?.key);
    }
    certifier.release.?(certifier.context, key);
    try store.begin();
    try owner.retireAttempt(subject, key);
    try held.namespace.commit("test.resident-retired");
    try std.testing.expectEqual(null, try owner.selection(task));
    try std.testing.expect((try owner.ledger(task)).outstanding.empty());
}

test "native_certification. work supersedes its own resident reservation across services" {
    try residentPublication(false, true);
}

fn failProbationVerdict(_: *Store, transition: []const u8) anyerror!void {
    if (std.mem.eql(u8, transition, "certification.verdict")) return error.InjectedFault;
}

fn rootAt(owner: *certification.Owner, task: [16]u8, epoch: u64, revision: u64) !void {
    const store = &owner.namespace.store;
    var held = try store.decodedTask(std.testing.allocator, task);
    defer held.deinit();
    var parent = held.value;
    parent.controller_epoch = epoch;
    parent.execution_revision = revision;
    parent.revision += 1;
    try store.putTask(parent, held.value.revision);
}

fn zeroWorkAt(
    owner: *certification.Owner,
    task: [16]u8,
    revision: u64,
) !void {
    const store = &owner.namespace.store;
    const ref = try store.putObject("work");
    const work: native.workspace.Work = .{
        .task = task,
        .id = @splat(0),
        .program = @splat(1),
        .input = ref,
        .checkpoint = ref,
        .outcome = ref,
        .outcome_kind = .requested,
        .execution_revision = revision,
        .control_revision = 1,
        .schedule = .parked,
        .event_watermark = 1,
        .policy = .{},
    };
    try store.createRecord(native.workspace.Work, "workspace_work", work.id, task, work);
}

fn reopenCoverage(owner: *certification.Owner) !void {
    var restored = try certification.Owner.init(
        owner.allocator,
        owner.namespace,
        owner.host,
        owner.io,
        owner.hold,
    );
    try restored.deinit();
}

fn expectShared(
    owner: *certification.Owner,
    work: certification.Subject,
    pair: certification.Pair,
    expected: u64,
) !void {
    const row = (try owner.exposure(work, pair)) orelse return error.MissingCopy;
    const actual = (try certification.Owner.project(&owner.namespace.store, row, null)).shared;
    try std.testing.expectEqual(expected, actual);
}

fn publishForkJob(owner: *certification.Owner, job: certification.Job) !void {
    const subject = job.subject();
    const pair = job.pair.toPair();
    var row = (try owner.exposure(subject, pair)) orelse certification.Exposure{
        .task = job.task,
        .pair = job.pair,
        .has_work = job.has_work,
        .work = job.work,
    };
    row.uses +|= 1;
    try owner.inheritExposure(subject, pair, &row, .{}, job);
}

fn sharedReplay(agree: bool, child_first: bool, shared: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("replay-membership");
    defer held.deinit();
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const first = forkJob(task, 1, false);
    const pending = forkJob(task, 2, false);
    const own = forkJob(task, 4, true);
    const later = forkJob(task, 5, false);
    const pair = first.pair.toPair();
    const child = own.subject();
    try store.begin();
    defer store.rollback();
    try publishForkJob(owner, first);
    try owner.releaseExposure(first, false);
    try publishForkJob(owner, pending);
    if (shared) {
        try owner.activateController(task, child.work.?, @splat(7));
    } else {
        var other = forkJob(task, 2, true);
        other.key.issuer += 1;
        try publishForkJob(owner, other);
        try owner.releaseExposure(other, false);
    }
    try publishForkJob(owner, own);
    try publishForkJob(owner, later);
    try std.testing.expectEqual(shared, try replayOn(owner, child, pending));
    try std.testing.expect(!try replayOn(owner, first.subject(), own));
    try std.testing.expect(!try replayOn(owner, child, later));
    try expectShared(owner, child, pair, if (shared) 2 else 0);
    if (child_first) try owner.releaseExposure(own, true);
    try owner.releaseExposure(pending, agree);
    if (!child_first) try owner.releaseExposure(own, true);
    const count: u64 = if (agree) 1 else 2;
    try expectShared(owner, child, pair, if (shared) count else 0);
    const left = (try owner.exposure(first.subject(), pair)).?;
    const right = (try owner.exposure(child, pair)).?;
    try std.testing.expectEqual(count + 1, left.unchecked);
    try std.testing.expectEqual(5, left.last);
    try std.testing.expectEqual(if (shared) count else 1, right.unchecked);
    try std.testing.expectEqual(if (shared) @as(u64, 1) else 2, right.first);
    try std.testing.expectEqual(if (shared and agree) @as(u64, 1) else 2, right.last);
    try owner.releaseExposure(later, true);
    try std.testing.expectEqual(count, (try owner.exposure(first.subject(), pair)).?.unchecked);
}

test "native_certification. growth on both sides preserves inherited replay membership" {
    try sharedReplay(true, false, true);
    try sharedReplay(false, true, true);
}

test "native_certification. an equal independent revision does not receive replay credit" {
    try sharedReplay(true, true, false);
    try sharedReplay(false, false, false);
}

fn recoveredWitness(work: bool, settle_first: bool, agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("first-witness");
    defer held.deinit();
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    const task = try submit(&held.service, std.testing.allocator, "fence", text("fence"));
    const job = forkJob(task, 1, work);
    const pair = job.pair.toPair();
    const first: certification.Witness = .{ .issuer = 1, .sequence = 1, .step = 1, .field = 2 };
    const child: certification.Subject = .{ .task = task, .work = @splat(0) };
    try store.begin();
    defer store.rollback();
    try publishForkJob(owner, job);
    try owner.importFence(pair, first);
    if (settle_first) try owner.releaseExposure(job, agree);
    if (work) {
        try owner.activateController(task, @splat(7), child.work.?);
    } else try owner.activateController(task, child.work.?, @splat(7));
    if (!settle_first) try owner.releaseExposure(job, agree);
    try owner.importFence(pair, .{ .issuer = 2, .sequence = 2, .step = 1, .field = 1 });
    try held.namespace.commit("test.first-witness");
    try reopenCoverage(owner);
    try std.testing.expect(try owner.suspected(.{ .task = task }));
    try std.testing.expect(try owner.suspected(child));
    const rows = try owner.suspects(owner.allocator);
    defer owner.allocator.free(rows);
    try std.testing.expectEqual(2, rows.len);
    try std.testing.expectEqual(rows.len, (try owner.statistics(owner.allocator)).suspects);
    try std.testing.expect(rows[0].has_work != rows[1].has_work);
    for (rows) |row| {
        try std.testing.expectEqualDeep(first, row.witness);
        try std.testing.expectEqual(@intFromBool(!agree), row.unchecked);
        const subject: certification.Subject = if (row.has_work == 1) child else .{ .task = task };
        try std.testing.expectEqualDeep(row, (try owner.exposure(subject, pair)).?);
    }
    try expectShared(owner, child, pair, @intFromBool(!agree));
}

test "native_certification. recovered root publication keeps the first covering witness" {
    try recoveredWitness(false, false, true);
    try recoveredWitness(false, true, false);
    try recoveredWitness(true, false, false);
    try recoveredWitness(true, true, true);
}

fn recordArrival(
    owner: *certification.Owner,
    task: [16]u8,
    transfer: ?[32]u8,
) !void {
    const store = &owner.namespace.store;
    const State = native.testing.state;
    const origin = State.Origin{
        .id = @splat(21),
        .task = task,
        .build = try store.putObject("previous build"),
        .native_identity = @splat(22),
        .source_revision = 10,
        .transfer = transfer,
    };
    try store.createRecord(State.Origin, "origin", origin.id, task, origin);
}

fn receivePublication(owner: *certification.Owner, row: certification.Exposure) !void {
    const subject: certification.Subject = .{
        .task = row.task,
        .work = if (row.has_work != 0) row.work else null,
    };
    const pair = row.pair.toPair();
    var saved = (try owner.exposure(subject, pair)) orelse certification.Exposure{
        .task = row.task,
        .has_work = row.has_work,
        .work = row.work,
        .pair = row.pair,
    };
    saved.uses +|= row.uses;
    saved.shared +|= row.shared;
    saved.suspect = row.suspect;
    saved.witness = row.witness;
    try owner.inheritExposure(subject, pair, &saved, .{
        .first = row.first,
        .last = row.last,
        .count = row.unchecked,
    }, null);
}

fn carriedOverlap(revision: u64, reverse: bool, fenced: bool, placement: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("carried-overlap");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "copy", text("copy"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    const job = forkJob(task, revision, true);
    var row: certification.Exposure = .{
        .task = task,
        .pair = job.pair,
        .unchecked = 2,
        .uses = 2,
        .last = revision,
        .inherited = 2,
    };
    if (fenced) {
        row.suspect = 1;
        row.witness = .{ .issuer = 4, .sequence = 9 };
    }
    var peer = row;
    peer.has_work = 1;
    peer.shared = 2;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 1, 4);
    try zeroWorkAt(owner, task, revision);
    try recordArrival(owner, task, if (placement) @splat(23) else null);
    if (reverse) try receivePublication(owner, peer);
    try receivePublication(owner, row);
    if (!reverse) try receivePublication(owner, peer);
    try held.namespace.commit("test.carried-overlap");
    const pair = job.pair.toPair();
    try expectShared(owner, job.subject(), pair, 2);
    try reopenCoverage(owner);
    try std.testing.expectEqualDeep(row, (try owner.exposure(.{ .task = task }, pair)).?);
    try std.testing.expectEqualDeep(peer, (try owner.exposure(job.subject(), pair)).?);
    try expectShared(owner, job.subject(), pair, 2);
}

test "native_certification. a second offline copy applies the stated overlap once" {
    try carriedOverlap(9, true, true, false);
    try carriedOverlap(9, false, false, false);
    try carriedOverlap(9, false, true, true);
    try carriedOverlap(9, false, true, false);
}

const SuspensionSite = enum { root, residual, work, guard };

fn saveSuspension(
    comptime site: SuspensionSite,
    comptime kind: []const u8,
    owner: *certification.Owner,
    task: [16]u8,
    id: [32]u8,
    pending: native.testing.state.OuterOperation,
) !void {
    const State = native.testing.state;
    const store = &owner.namespace.store;
    if (site == .root) return store.createRecord(State.RootOperation, kind, id, task, .{
        .id = id,
        .task = task,
        .execution_revision = 0,
        .pending = pending,
    });
    const T = if (site == .residual) State.ControllerResidual else native.workspace.Work;
    if (site == .residual) {
        try rootAt(owner, task, 2, 2);
        try recordForkAt(owner, task, 1, 1, .{ .event = 2 });
    } else try zeroWorkAt(owner, task, 1);
    const a = owner.allocator;
    const bytes = (try store.recordBytes(a, kind, id, task)).?;
    defer a.free(bytes);
    var row = try contracts.decodeOwned(T, a, bytes);
    defer row.deinit();
    if (site == .guard) {
        row.value.guard = .{
            .candidate = try store.putObject("candidate"),
            .code = try store.putObject("code"),
            .revision = 2,
            .initialized = true,
            .guest_quantum = pending.guest_quantum,
            .pending_control = pending.control,
            .candidate_segment = .{
                .checkpoint = try store.putObject("segment"),
                .observation = try store.putObject("observation"),
                .guest_work = 1,
            },
            .reference_operation = pending,
        };
    } else row.value.outer_operation = pending;
    try store.putTurnRecord(T, kind, id, task, row.value);
}

fn auditSuspension(comptime site: SuspensionSite, trace: bool, quantum: u64) !void {
    const State = native.testing.state;
    const kind = switch (site) {
        .root => "root_operation",
        .residual => "controller_residual",
        .work, .guard => "workspace_work",
    };
    var held: VerifierFixture = undefined;
    try held.init("suspension-layout");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const task = try submit(&held.service, std.testing.allocator, "layout", text("layout"));
    const id: [32]u8 = if (site == .root) State.controllerExecutionIdentity(task) else @splat(0);
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    const child = try store.putObject("capsule dependency");
    var sample = "attempt".*;
    const pending: State.OuterOperation = .{
        .capsule = try store.putObject("capsule"),
        .control = try store.putObject("control"),
        .dependencies = .{ .items = &.{child} },
        .guest_quantum = quantum,
        .attempt = if (trace) try owner.retain(.{
            .key = .{ .issuer = 5, .sequence = 8 },
            .pair = forkJob(task, 2, true).pair.toPair(),
            .record = &sample,
        }) else null,
    };
    try saveSuspension(site, kind, owner, task, id, pending);
    const bytes = (try store.recordBytes(a, kind, id, task)).?;
    try checkEmbeddedEdges(&held, native.testing.digest(bytes), child.digest);
}

test "native_certification. retention checks suspended root dependencies" {
    try auditSuspension(.root, false, 1);
}

fn embeddedWork(
    held: *VerifierFixture,
    comptime site: SuspensionSite,
    queued: bool,
    quantum: u64,
) !contracts.Decoded(native.workspace.Work) {
    const a = held.fixture.arena.allocator();
    const task = try submit(&held.service, std.testing.allocator, "embedded", text("embedded"));
    const store = &held.namespace.store;
    try store.begin();
    errdefer store.rollback();
    const id: [32]u8 = @splat(0);
    const owner = held.service.certifier.?;
    try saveSuspension(site, "workspace_work", owner, task, id, .{
        .capsule = try store.putObject("capsule"),
        .control = try store.putObject("control"),
        .dependencies = .{ .items = &.{try store.putObject("embedded dependency")} },
        .guest_quantum = quantum,
    });
    const bytes = (try store.recordBytes(a, "workspace_work", id, task)).?;
    var row = try contracts.decodeOwned(native.workspace.Work, a, bytes);
    errdefer row.deinit();
    row.value.schedule = if (queued) .queued else .parked;
    row.value.runtime = try store.putObject("runtime");
    if (site == .guard) row.value.event_watermark = 2;
    try store.putTurnRecord(native.workspace.Work, "workspace_work", id, task, row.value);
    return row;
}

fn checkEmbeddedEdges(held: *VerifierFixture, parent: [32]u8, child: [32]u8) !void {
    const store = &held.namespace.store;
    const handlers = held.fixture.handlers;
    const image = held.fixture.application.image_identity;
    _ = try store.auditRetention(handlers, image);
    try store.database.run("DELETE FROM dependencies WHERE parent=? AND child=?", &.{
        .{ .blob = &parent }, .{ .blob = &child },
    });
    try std.testing.expectEqual(1, try store.database.changes());
    try std.testing.expectError(error.CorruptState, store.auditRetention(handlers, image));
}

fn embeddedValue(semantic: bool, queued: bool, quantum: u64) !void {
    var held: VerifierFixture = undefined;
    try held.init("embedded-value");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const store = &held.namespace.store;
    var row = try embeddedWork(&held, .work, queued, quantum);
    defer row.deinit();
    defer store.rollback();
    const work = row.value;
    const observed: native.workspace.WorkObservation = .{ .work = work, .occurrence = null };
    const pending = work.outer_operation.?;
    const works = [_]?native.workspace.WorkObservation{observed};
    var origin: native.workspace.Derivation = .{
        .kind = .inspection,
        .sources = .{ .items = &.{} },
    };
    if (semantic) {
        const ref = try @import("workspace_test_support.zig").workspaceRef(a, .work, work.id);
        origin.semantic_source = .{
            .selection = .{
                .subject = .{ .work = .{
                    .expected = .{
                        .work = ref,
                        .execution_revision = work.execution_revision,
                        .control_revision = work.control_revision,
                    },
                    .realization_revision = work.realization_revision,
                } },
                .module = .{ .selected = .{} },
            },
            .basis = .{ .works = .{
                .works = .{ .items = &works },
                .event_watermark = work.event_watermark,
            } },
            .guest = try store.putObject("guest"),
            .runtime = work.runtime.?,
        };
    } else origin.inspection = .{
        .level = .outer_execution,
        .nodes = .{ .all = .{} },
        .observation = observed,
        .runtime_code = work.runtime.?,
    };
    const provenance = try contracts.encodeOwned(native.workspace.Derivation, a, origin);
    const desc: native.workspace.ValueArtifact = .{
        .schema = try store.putObject("schema"),
        .value = try store.putObject("value"),
        .provenance = try store.putObject(provenance),
    };
    const bytes = try contracts.encodeOwned(native.workspace.ValueArtifact, a, desc);
    const artifact = try store.putObject(bytes);
    const id = try native.workspace.custodyId(a, work.task, artifact.digest);
    try store.createRecord(native.workspace.Value, "workspace_value", id, work.task, .{
        .id = id,
        .task = work.task,
        .artifact = artifact,
        .description = desc,
        .derivation = origin,
    });
    const record = (try store.recordBytes(a, "workspace_value", id, work.task)).?;
    const child = pending.dependencies.items[0];
    try checkEmbeddedEdges(&held, native.testing.digest(record), child.digest);
}

test "native_certification. retention reads a suspended outer inspection" {
    try embeddedValue(false, false, 1);
}

test "native_certification. retention reads a suspended semantic source" {
    try embeddedValue(true, true, 129);
}

fn wideResume(held: *VerifierFixture) ![16]u8 {
    const State = native.testing.state;
    const Publication = native.testing.workspace_publication.Operations(
        Types,
        IdentityFixture.Service,
    );
    const a = held.fixture.arena.allocator();
    const store = &held.namespace.store;
    var row = try embeddedWork(held, .work, true, 1);
    defer row.deinit();
    defer store.rollback();
    var work = row.value;
    var root = try store.decodedTask(a, work.task);
    defer root.deinit();
    var next = root.value;
    next.revision += 1;
    next.event_high += 1;
    work.event_watermark = next.event_high;
    work.policy.continuation = .owner_scheduled;
    work.outcome_kind = .progressed;
    var first: State.WorkPublication = undefined;
    _ = try Publication.publishObservation(&held.service, a, work.task, work, &first);
    const size = (try contracts.encodeOwned(State.WorkPublication, a, first)).len;
    const budget = 384 * 1024;
    const rows = try a.alloc(State.WorkPublication, budget / size + 1);
    rows[0] = first;
    for (rows[1..], 1..) |*item, i| {
        std.mem.writeInt(u64, work.id[0..8], i, .big);
        _ = try Publication.publishObservation(&held.service, a, work.task, work, item);
    }
    const event: State.Event = .{
        .task = work.task,
        .seq = next.event_high,
        .revision = next.revision,
        .kind = .resumed,
        .data = .{ .bytes = "{}" },
        .workspace_publications = .{ .items = rows },
    };
    try std.testing.expect((try contracts.encodeOwned(State.Event, a, event)).len > budget);
    try store.putEvent(event);
    try store.putTask(next, root.value.revision);
    try held.namespace.commit("test.wide-resume");
    try held.service.park(a);
    return work.task;
}

test "native_certification. event pages advance past a wide resume" {
    var held: VerifierFixture = undefined;
    try held.init("wide-resume");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const task = try wideResume(&held);
    var client: native.client.Client(Types) = .{ .service = &held.service };
    client.subscriptions[0] = .{ .id = @splat(9), .task = task, .after = 0 };
    var cursor: u64 = 0;
    for ([_][]const u8{ "accepted", "resumed", "parked" }, 1..) |kind, seq| {
        const page = try client.events(a, task, cursor, 128);
        const items = page.object.get("events").?.array.items;
        try std.testing.expectEqual(1, items.len);
        const event = items[0];
        try std.testing.expectEqualStrings(kind, event.object.get("type").?.string);
        try std.testing.expect(event.object.get("workspace_publications") == null);
        if (seq == 2) try std.testing.expectEqual(0, event.object.get("data").?.object.count());
        try std.testing.expectEqual(seq, try native.json.decimal(u64, event.object.get("seq").?));
        cursor = try native.json.decimal(u64, page.object.get("next_after_seq").?);
        try std.testing.expectEqual(seq, cursor);
        try std.testing.expectEqual(seq < 3, page.object.get("has_more").?.bool);
        const notice = (try client.notification(a)).?;
        const pushed = notice.object.get("params").?.object.get("event").?;
        try std.testing.expectEqualStrings(
            try native.json.canonical(a, event),
            try native.json.canonical(a, pushed),
        );
    }
    try std.testing.expect(try client.notification(a) == null);
}

const ReportHistory = enum { current, observed };

fn disposalReport(history: ReportHistory, active: bool, audit_first: bool) !void {
    const p = native.placement;
    const Key = std.crypto.sign.Ed25519.KeyPair;
    const config: p.Configuration = .{
        .signing_key = try Key.generateDeterministic(@splat(31)),
        .peers = &.{},
    };
    const key = try Key.generateDeterministic(@splat(32));
    var held: VerifierFixture = undefined;
    try held.init("disposal-report");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const task = try submit(&held.service, std.testing.allocator, "report", text("report"));
    held.service.profile.placement = &config;
    defer held.service.profile.placement = null;
    const home: p.Site = .{
        .key = config.signing_key.public_key.toBytes(),
        .namespace = held.namespace.identity,
    };
    const remote: p.Site = .{ .key = key.public_key.toBytes(), .namespace = @splat(14) };
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try zeroWorkAt(held.service.certifier.?, task, 1);
    const subject: p.Subject = .{ .task = task, .work = @splat(0) };
    const controller = p.Custody.initial(.{ .task = task }, home);
    var away = p.Custody.initial(subject, remote);
    away.phase = .away;
    away.epoch = 1;
    for ([_]p.Custody{ controller, away }) |row|
        try store.createRecord(p.Custody, "placement_custody", row.id, task, row);
    const work_id: [64]u8 = @splat('0');
    const control: p.Control = .{
        .subject = subject,
        .controller = home,
        .controller_epoch = 0,
        .executor = remote,
        .custody_epoch = 1,
        .operation = .{ .bytes = "inspect" },
        .command = .{ .inspect = .{ .work = .{ .kind = .work, .id = .{ .bytes = &work_id } } } },
    };
    const report: p.Report = .{
        .control = try p.digest(p.Control, a, control),
        .executor = remote,
        .custody_epoch = 1,
        .reply = .{ .disposition = .observed, .observation_json = .{ .bytes = "{}" } },
        .work_state = .{
            .observed_at = 2,
            .execution_revision = 1,
            .control_revision = 1,
            .outcome = .completed,
            .cleanup_complete = true,
            .cancellation = null,
            .observer_active = active,
            .observed_attempt = if (history == .observed)
                .{ .open = .{ .issuer = 9, .sequence = 2 } }
            else
                .none,
        },
    };
    const id = p.controlId(control);
    try store.createRecord(p.ControlRecord, "placement_control", id, task, .{
        .id = id,
        .task = task,
        .control = try p.sign(p.Control, a, config.signing_key, control),
        .report = try p.sign(p.Report, a, key, report),
    });
    try checkDisposalReport(&held, task, active, audit_first);
}

fn checkDisposalReport(
    held: *VerifierFixture,
    task: [16]u8,
    active: bool,
    audit_first: bool,
) !void {
    const a = held.fixture.arena.allocator();
    const store = &held.namespace.store;
    const image = held.fixture.application.image_identity;
    if (audit_first) _ = try store.auditRetention(held.fixture.handlers, image);
    try std.testing.expectEqual(!active, try held.service.associatedWorkDisposed(a, task));
    if (!audit_first) _ = try store.auditRetention(held.fixture.handlers, image);
}

test "native_certification. disposal reads signed reports with and without observed attempts" {
    try disposalReport(.current, true, false);
    try disposalReport(.observed, false, true);
    try disposalReport(.observed, true, false);
    try disposalReport(.current, false, true);
}

fn finishProbationRetry(
    owner: *certification.Owner,
    job: certification.Job,
    paced: bool,
    incomplete: bool,
) !void {
    const runs = &owner.namespace.replays.runs;
    const pair = job.pair.toPair();
    const before = try owner.pairState(pair);
    if (incomplete) owner.probe.verdict = incompleteComparison;
    defer owner.probe.verdict = null;
    if (paced) {
        owner.namespace.store.observe_transition = failProbationVerdict;
        defer owner.namespace.store.observe_transition = null;
        try std.testing.expectError(error.InjectedFault, owner.work(.due));
        try std.testing.expectEqual(.running, (try jobRow(owner, job.key)).?.phase);
        try std.testing.expect(try hasEvidence(owner, job.key));
        try std.testing.expectEqual(before, try owner.pairState(pair));
        try std.testing.expectEqual(1, runs.get(job.key).?.failures);
    }
    try std.testing.expect(try owner.work(.due));
    try std.testing.expectEqual(null, try jobRow(owner, job.key));
    try std.testing.expect(!try hasEvidence(owner, job.key));
    const after = try owner.pairState(pair);
    try std.testing.expectEqual(before.agreements + @intFromBool(!incomplete), after.agreements);
    try std.testing.expectEqual(before.incomplete + @intFromBool(incomplete), after.incomplete);
    if (runs.contains(job.key)) return error.RetainedProbationRetry;
}

fn probationRetryLifetime(prepare: bool, detach: bool, paced: bool, incomplete: bool) !void {
    const a = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("retry-lifetime");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    _ = try submit(service, a, "retry", text("retry"));
    const job = try onlyJob(owner);
    const runs = &held.namespace.replays.runs;
    {
        var session = try native.Session(Types).init(service);
        defer expectCleanup(session.deinit());
        if (paced) {
            VerifyHold.arm();
            defer VerifyHold.disarm();
            try std.testing.expect(try service.certify());
            try awaitStoppedVerifier(service);
            try std.testing.expect(!try service.certify());
        }
        const pending = try onlyJob(owner);
        if (prepare) {
            owner.verifier.fail_prepare = true;
            defer owner.verifier.fail_prepare = false;
            try std.testing.expectError(error.OutOfMemory, owner.work(.due));
            try std.testing.expectEqual(pending, try onlyJob(owner));
        } else {
            refuseVerifierThreads();
            defer restoreVerifierThreads();
            try std.testing.expect(!try owner.work(.due));
            try std.testing.expectEqual(1, JobThreads.count(&JobThreads.started, .verification));
            try std.testing.expectEqual(pending.runs + 1, (try onlyJob(owner)).runs);
        }
        const retry = try onlyJob(owner);
        try std.testing.expectEqual(job.key, retry.key);
        try std.testing.expectEqual(.pending, retry.phase);
        try std.testing.expectEqual(0, retry.charged);
        if (paced) try std.testing.expectEqual(1, runs.get(job.key).?.failures);
        if (!detach) {
            var peer = try held.fixture.open(&held.namespace, false);
            defer expectCleanup(peer.close(held.fixture.arena.allocator()));
            if (!paced) return finishProbationRetry(peer.certifier.?, job, false, incomplete);
            _ = try submit(service, a, "other", text("other"));
            const other = try laterProbation(owner, job.key);
            owner.verifier.refused_until = 0;
            try std.testing.expect(try service.certify());
            try std.testing.expectEqual(other.key, (try issuedRun(owner)).replay.key);
            try finishProbationRetry(peer.certifier.?, job, true, incomplete);
            try std.testing.expect(runs.get(other.key).?.live);
            session.stop();
            try std.testing.expect(try peer.certify());
            try std.testing.expectEqual(null, try jobRow(owner, other.key));
            try std.testing.expectEqual(0, runs.count());
            return;
        }
    }
    try finishProbationRetry(owner, job, paced, incomplete);
}

test "native_certification. a peer retires only the completed probation retry" {
    try probationRetryLifetime(false, false, true, false);
}

test "native_certification. detached probation retires a failed preparation on incomplete" {
    try probationRetryLifetime(true, true, false, true);
}

const History = @import("lifecycle_history.zig");

const OwnerHistory = struct {
    fixture: *DeferredQuestion,
    model: History.Model = .{},
    root: ?native.testing.state.Receipt = null,
    child: ?native.testing.state.Receipt = null,
    checkpoint: ?native.testing.state.Reference = null,

    fn reopen(self: *OwnerHistory) !void {
        const f = self.fixture;
        f.shut();
        f.owned.launches.close();
        f.namespace = try native.Namespace.open(f.owned.parent, std.testing.io, f.owned.path);
        errdefer expectCleanup(f.namespace.close());
        f.service = try f.owned.service(&f.namespace);
        f.service.certifier.?.probe.releasing = exhaustRelease;
        f.running = true;
    }

    fn command(self: *OwnerHistory, child: bool) InitialRequest {
        const f = self.fixture;
        return .{
            .service = &f.service,
            .frame = f.arena.allocator(),
            .work = if (child) .{
                .task = f.task,
                .program = f.program,
                .input = &.{},
            } else null,
        };
    }

    fn admit(self: *OwnerHistory, child: bool) !void {
        const saved = if (child) &self.child else &self.root;
        const admitted = try self.command(child).submit(if (child) "child" else "task");
        try std.testing.expectEqual(saved.* != null, admitted.replayed);
        if (saved.*) |prior| return std.testing.expectEqualDeep(prior, admitted.receipt);
        saved.* = admitted.receipt;
    }

    fn failCommit(_: *Store, transition: []const u8) !void {
        if (std.mem.eql(u8, transition, "task.submit")) return error.InjectedFault;
    }

    fn interrupt(self: *OwnerHistory, action: History.Action) !void {
        const f = self.fixture;
        const child = action == .exhaust_work or action == .refuse_work;
        const request = self.command(child);
        const id = if (child) "child" else "task";
        switch (action) {
            .fail_commit => {
                f.namespace.store.observe_transition = failCommit;
                defer f.namespace.store.observe_transition = null;
                try std.testing.expectError(error.InjectedFault, request.submit(id));
                try std.testing.expect(f.namespace.store.fenced);
            },
            .exhaust_task, .exhaust_work => try request.failSelection(id, error.OutOfMemory),
            .refuse_task, .refuse_work => {
                evaluator.kosmos_refusals = .{
                    .err = error.InvalidInput,
                    .site = .publish,
                    .times = 1,
                };
                defer evaluator.kosmos_refusals = .{};
                try std.testing.expectError(error.PublicationRefused, request.submit(id));
                try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
            },
            else => unreachable,
        }
        if (action == .fail_commit) return self.reopen();
        try std.testing.expect(f.service.residents.active == null);
    }

    fn turn(self: *OwnerHistory, action: History.Action, index: usize) !void {
        const f = self.fixture;
        const a = f.arena.allocator();
        const id = try std.fmt.allocPrint(a, "turn-{d}", .{index});
        const current = try f.work(self.child.?.workspace.?);
        const cancel = action == .cancel or action == .defer_cancel;
        var first: ?native.testing.state.Receipt = null;
        for (0..2) |_| {
            const result = try f.service.workspaceControl(
                a,
                id,
                f.task,
                current.id,
                self.model.revision,
                current.control_revision,
                if (cancel) .{ .cancel = .{ .bytes = "stop" } } else .advance,
            );
            try std.testing.expectEqual(first != null, result.replayed);
            if (first) |prior| try std.testing.expectEqualDeep(prior, result.receipt);
            first = result.receipt;
        }
    }

    fn step(self: *OwnerHistory, action: History.Action, index: usize) !void {
        const f = self.fixture;
        defer release_failures = 0;
        release_failures = switch (action) {
            .defer_start, .defer_turn, .defer_cancel => 1,
            else => 0,
        };
        switch (action) {
            .submit => try self.admit(false),
            .start, .defer_start => try self.admit(true),
            .conflict => try std.testing.expectError(
                error.OperationConflict,
                f.service.submit(f.arena.allocator(), "task", .{ 3, 2 }),
            ),
            .reopen => try self.reopen(),
            .advance, .cancel, .defer_cancel, .defer_turn => try self.turn(action, index),
            else => try self.interrupt(action),
        }
        try std.testing.expectEqual(0, release_failures);
        self.model.completed(action);
        try self.observe();
    }

    fn observe(self: *OwnerHistory) !void {
        const f = self.fixture;
        const a = f.arena.allocator();
        try std.testing.expect(!f.namespace.store.fenced);
        const issued = try f.service.operationLookup(a, "task");
        const started = try f.service.operationLookup(a, "child");
        try std.testing.expectEqual(self.model.task, issued != null);
        try std.testing.expectEqual(self.model.work != .absent, started != null);
        if (issued) |receipt| try std.testing.expectEqualDeep(self.root.?, receipt.value);
        if (started) |receipt| {
            try std.testing.expectEqualDeep(self.child.?, receipt.value);
            try std.testing.expectEqual(f.task, receipt.value.task);
            try self.checkWork(try f.work(receipt.value.workspace.?));
        }
        try workspace_support.expectKeyLinearity(&f.service, a);
    }

    fn checkWork(self: *OwnerHistory, work: native.workspace.Work) !void {
        const m = self.model;
        try std.testing.expectEqual(m.revision, work.execution_revision);
        try std.testing.expectEqual(m.deferred, work.blocker == .certification_deferred);
        try std.testing.expectEqual(m.work == .cancelled, work.cancellation_applied);
        const waiting = m.work == .asked or m.work == .cancelling;
        try std.testing.expectEqual(waiting, work.current_occurrence != null);
        if (m.deferred and self.checkpoint != null)
            try std.testing.expectEqualDeep(self.checkpoint.?, work.checkpoint);
        self.checkpoint = work.checkpoint;
        switch (m.work) {
            .absent => unreachable,
            .initial => try std.testing.expectEqual(.parked, work.schedule),
            .yielded => try std.testing.expectEqual(.yielded, work.outcome_kind),
            .asked, .cancelling => try std.testing.expectEqual(.requested, work.outcome_kind),
            .cancelled => try std.testing.expectEqual(.cancelled, work.outcome_kind),
        }
    }
};

fn ownerHistory(tape: *History.Tape, steps: u8) !void {
    var fixture: DeferredQuestion = undefined;
    try fixture.init();
    defer fixture.deinit();
    var walk: OwnerHistory = .{ .fixture = &fixture };
    _ = try walk.command(true).submit("peer");
    for (0..steps) |i| try walk.step(try walk.model.select(tape), i);
    try walk.step(.submit, steps);
    try walk.step(.start, steps);
    for (0..3) |i| switch (walk.model.work) {
        .initial, .yielded, .cancelling => try walk.step(.advance, steps + i),
        .asked => try walk.step(.cancel, steps + i),
        .cancelled => break,
        .absent => unreachable,
    };
    try std.testing.expectEqual(.cancelled, walk.model.work);
    try walk.step(.reopen, steps);
    try walk.step(.submit, steps);
    try walk.step(.start, steps);
    try fixture.service.validateWorkspace(fixture.arena.allocator(), fixture.task);
    try fixture.expectSettled();
}

test "native_certification. generated owner histories preserve admission and publication" {
    try History.check(ownerHistory, .owner, 16, &.{ 810053, 810621, 818067 });
}

const PublicationHistory = struct {
    const work = [_]?[32]u8{ null, @splat(0), @splat(17) };
    const Event = struct {
        job: certification.Job,
        copies: [work.len]u64 = @splat(0),
        inherited: [work.len]bool = @splat(false),
        state: enum { pending, agreed, incomplete } = .pending,
    };

    owner: *certification.Owner,
    task: [16]u8,
    events: [certification.probation]Event = undefined,
    count: usize = 0,
    revisions: [work.len]u64 = @splat(0),

    fn publish(self: *PublicationHistory, slot: usize) !void {
        self.revisions[slot] += 1;
        var job = forkPublication(self.task, work[slot]);
        job.ordinal = self.count + 1;
        job.revision = self.revisions[slot];
        job.key = .{
            .issuer = if (slot == 2) 12 else 11,
            .sequence = job.revision,
            .origin = @splat(if (slot == 1) 8 else 7),
        };
        try publishForkJob(self.owner, job);
        self.events[self.count] = .{ .job = job };
        self.events[self.count].copies[slot] = 1;
        self.count += 1;
        try self.observe();
    }

    fn activate(self: *PublicationHistory, residual: usize, boot: usize) !void {
        try self.owner.activateController(self.task, work[residual].?, work[boot].?);
        var active: [work.len]bool = @splat(false);
        for (self.events[0..self.count]) |event| {
            if (event.state == .agreed) continue;
            for (event.copies, 0..) |copies, i| active[i] = active[i] or copies != 0;
        }
        for (self.events[0..self.count]) |*event| {
            const before = event.copies;
            for ([_]usize{ 0, boot }, [_]usize{ residual, 0 }) |from, to| {
                if (!active[from] or before[from] == 0) continue;
                if (before[to] == 0 and event.state == .incomplete) event.inherited[to] = true;
                event.copies[to] +|= before[from];
            }
        }
        try self.observe();
    }

    fn settle(self: *PublicationHistory, index: usize, agree: bool) !void {
        const event = &self.events[index];
        try std.testing.expectEqual(.pending, event.state);
        try self.owner.releaseExposure(event.job, agree);
        event.state = if (agree) .agreed else .incomplete;
        try self.observe();
    }

    fn projection(
        self: *const PublicationHistory,
        slot: usize,
        selected: ?usize,
    ) certification.Owner.Projection {
        var result: certification.Owner.Projection = .{ .fixed = .{}, .shared = 0 };
        for (self.events[0..self.count], 0..) |event, i| {
            if (event.copies[slot] == 0 or event.state == .agreed) continue;
            const revision = event.job.revision;
            if (selected == i and event.state == .pending) {
                result.replay = .{ .key = event.job.key, .revision = revision };
                continue;
            }
            if (slot != 0 and event.copies[0] != 0) result.shared += 1;
            const range = &result.fixed;
            if (range.count == 0 or revision < range.first) range.first = revision;
            if (revision > range.last) range.last = revision;
            range.count += 1;
        }
        return result;
    }

    fn observe(self: *const PublicationHistory) !void {
        const pair = self.events[0].job.pair;
        const store = &self.owner.namespace.store;
        for (work, 0..) |digest, slot| {
            const subject: certification.Subject = .{ .task = self.task, .work = digest };
            const actual = try self.owner.exposure(subject, pair.toPair());
            const all = self.projection(slot, null);
            var expected: certification.Exposure = .{
                .task = self.task,
                .has_work = @intFromBool(digest != null),
                .work = digest orelse @splat(0),
                .pair = pair,
                .first = all.fixed.first,
                .last = all.fixed.last,
                .unchecked = all.fixed.count,
            };
            for (self.events[0..self.count]) |event| {
                expected.uses +|= event.copies[slot];
                expected.inherited += @intFromBool(event.inherited[slot]);
                if (event.copies[slot] == 0 or event.state != .incomplete) continue;
                if (slot != 0 and event.copies[0] != 0) expected.shared += 1;
            }
            if (expected.uses == 0) {
                try std.testing.expectEqual(null, actual);
                continue;
            }
            const row = actual orelse return error.MissingPublication;
            try std.testing.expectEqualDeep(expected, row);
            try std.testing.expectEqualDeep(all, try certification.Owner.project(store, row, null));
            for (self.events[0..self.count], 0..) |event, i| {
                const projected = try certification.Owner.project(store, row, event.job);
                try std.testing.expectEqualDeep(self.projection(slot, i), projected);
            }
        }
    }

    fn step(self: *PublicationHistory, tape: *History.Tape) !void {
        var pending: [certification.probation]usize = undefined;
        var n: usize = 0;
        for (self.events[0..self.count], 0..) |event, i| {
            if (event.state != .pending) continue;
            pending[n] = i;
            n += 1;
        }
        const first_publish = 4 + 2 * n;
        const available: usize = if (self.count < self.events.len) work.len else 0;
        const action = try tape.choose(first_publish + available);
        if (action < 4) return self.activate(1 + action / 2, 1 + action % 2);
        if (action < first_publish) return self.settle(pending[(action - 4) / 2], action % 2 == 0);
        return self.publish(action - first_publish);
    }
};

fn accountingHistory(tape: *History.Tape, steps: u8) !void {
    var held: VerifierFixture = undefined;
    try held.init("publication-history");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "proofs", text("proofs"));
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    var history: PublicationHistory = .{ .owner = held.service.certifier.?, .task = task };
    try history.publish(0);
    try history.publish(1);
    for (0..steps) |_| try history.step(tape);
    for (history.events[0..history.count], 0..) |event, i| {
        if (event.state == .pending) try history.settle(i, i % 2 == 0);
    }
}

test "native_certification. generated publication histories preserve exact proof credit" {
    for ([_][]const u8{
        &.{ 4, 5 },
        &.{ 0, 4, 5 },
        &.{ 4, 0, 5 },
        &.{ 5, 0, 4 },
        &.{ 1, 2, 4, 5 },
        &.{ 10, 1, 2, 0, 4, 7, 5 },
    }) |prefix| {
        var tape = History.Tape.replay(prefix);
        errdefer tape.report();
        try accountingHistory(&tape, @intCast(prefix.len));
    }
    for ([_]usize{ 63, 64 }) |activations| {
        var choices: [65]u8 = @splat(0);
        choices[activations] = 8;
        var tape = History.Tape.replay(choices[0 .. activations + 1]);
        errdefer tape.report();
        try accountingHistory(&tape, @intCast(activations + 1));
    }
    try History.check(accountingHistory, .accounting, 12, &.{ 17, 101, 733 });
}

test "native_certification. E6 F8 Owner.close outside transaction keeps live account state" {
    const a = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("e6-f8-close");
    defer held.deinit();
    const owner = held.service.certifier.?;
    owner.frozen = owner.now();
    const task = try submit(&held.service, a, "e6-f8", text("e6-f8"));
    const subject: certification.Subject = .{ .task = task };
    try std.testing.expectEqual(
        null,
        try owner.adaptive(subject, any_pair, std.time.ns_per_ms, owner.now()),
    );
    owner.frozen = owner.now() + 10 * slice_charge;
    _ = try owner.adaptive(subject, any_pair, std.time.ns_per_ms, owner.now());
    try std.testing.expect(held.namespace.accounts.tasks.contains(task));
    try std.testing.expectError(error.InvalidState, owner.close(task));
    try std.testing.expect(held.namespace.accounts.tasks.contains(task));
    try std.testing.expectEqual(@as(u64, 0), (try owner.ledger(task)).closed);
}

test "native_certification. E7 F3 Owner.reconcile draws excess cost from reserved before overrun" {
    var held: VerifierFixture = undefined;
    try held.init("e7-f3-reconcile");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    try warm(service, std.testing.allocator, certification.probation);
    _ = try drain(service);
    const a = held.fixture.arena.allocator();
    const pair = try rewrittenPair(a, owner);
    const estimate = 2 * slice_charge;
    owner.frozen = std.time.ns_per_s;
    try std.testing.expectEqual(
        null,
        try owner.adaptive(adaptive_subject, pair, estimate, owner.now()),
    );
    owner.frozen = owner.now() + 20 * slice_charge;
    const key = try owner.adaptive(adaptive_subject, pair, estimate, owner.now()) orelse
        return error.NoFundedFirstSlice;
    const source = service.roots.source();
    const record = try armedRecordPayload(a, owner, source, key, "e7-f3");
    {
        try held.namespace.store.begin();
        defer held.namespace.store.rollback();
        try owner.settle(adaptive_subject, 1, .{
            .pair = pair,
            .attempt = .{ .key = key, .pair = pair, .record = record },
        }, source, null);
        try held.namespace.commit("test.e7-f3-seed");
    }
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    const job = try onlyJob(owner);
    const before = try owner.ledger(job.task);
    try std.testing.expectEqual(@as(u64, 0), before.available());
    try std.testing.expectEqual(estimate, before.reserved);
    const burned = 2000 * std.time.ns_per_ms;
    owner.probe.setup = burned;
    defer owner.probe.setup = 0;
    try std.testing.expect(try service.certify());
    try awaitVerifier(service);
    const after = try owner.ledger(job.task);
    try std.testing.expectEqual(@as(u64, 0), after.overrun);
    try std.testing.expect(after.spent >= burned);
    try std.testing.expect(after.reserved < slice_charge);
    try std.testing.expectEqual(estimate, after.spent + after.reserved);
    try std.testing.expect(after.spent + after.reserved <= after.earned);
}

test "native_certification. E7 F6 decided markers preserve exact mismatch and suspect blockers" {
    var held: VerifierFixture = undefined;
    try held.init("e7-f6-markers");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const service = &held.service;
    const owner = service.certifier.?;
    const store = &held.namespace.store;
    const task = try submit(service, std.testing.allocator, "e7-f6", text("e7-f6"));
    const boot_id: [32]u8 = @splat(0x76);
    const key: certification.Key = .{ .origin = @splat(7), .issuer = 1, .sequence = 6 };
    const pub_boot: certification.request_stage.Publisher = .{
        .task = task,
        .child = .{ .work = boot_id, .role = .boot },
    };
    const cases = [_]native.testing.state.Blocker{
        .certification_mismatch,
        .certification_suspect,
    };
    for (cases) |blocker| {
        try store.begin();
        defer store.rollback();
        try putBootSuccession(owner, task, boot_id, .preparing);
        var cur = try store.decodedTask(a, task);
        defer cur.deinit();
        var parked = cur.value;
        parked.revision += 1;
        parked.schedule = .parked;
        parked.blocker = blocker;
        try store.putTask(parked, cur.value.revision);
        try certification.request_stage.importParked(a, store, task, &.{.{
            .child = .{ .work = boot_id, .role = .boot },
            .key = key,
        }});
        try std.testing.expectEqual(
            blocker,
            (try certification.request_stage.markerBlocker(a, store, pub_boot)).?,
        );
        try std.testing.expect(contracts.eql(
            try certification.request_stage.stagedKey(a, store, pub_boot),
            @as(?certification.Key, key),
        ));
        try certification.request_stage.settleKey(store, pub_boot, key, .hold);
        try std.testing.expectEqual(
            null,
            try certification.request_stage.stagedKey(a, store, pub_boot),
        );
        try std.testing.expectEqual(
            blocker,
            (try certification.request_stage.markerBlocker(a, store, pub_boot)).?,
        );
        try held.namespace.commit("test.e7-f6-case");
    }
}

test "native_certification. E8 F1 retireStopped ignores 49-byte decided work markers" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    const task = (try service.submit(a, "e8-f1-task", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, true);
    const opened = try service.workspaceStart(a, "e8-f1-work", task, program, &.{}, .{});
    const work_id = opened.receipt.workspace.?;
    const key: certification.Key = .{ .origin = @splat(8), .issuer = 1, .sequence = 1 };
    const pub_work = certification.request_stage.Publisher.of(
        .{ .task = task, .work = work_id },
        .work,
    );
    const store = &ns.store;
    try store.begin();
    defer store.rollback();
    var work = try service.workspaceWork(a, task, work_id);
    defer work.deinit();
    work.value.schedule = .parked;
    work.value.blocker = .certification_mismatch;
    try store.putTurnRecord(native.workspace.Work, "workspace_work", work_id, task, work.value);
    try certification.request_stage.importParked(a, store, task, &.{.{
        .child = pub_work.child,
        .key = key,
    }});
    try certification.request_stage.retireStopped(owner, task, .terminal);
    try std.testing.expectEqual(
        .certification_mismatch,
        (try certification.request_stage.markerBlocker(a, store, pub_work)).?,
    );
    try ns.commit("test.e8-f1");
}

fn e18GraduatePair(
    namespace: *native.Namespace,
    owner: *certification.Owner,
    pair: certification.Pair,
) !void {
    var state = try owner.pairState(pair);
    state.publications = @max(state.publications, certification.probation);
    state.compared_publications = certification.probation;
    state.pending_publications = 0;
    const code = certification.Code.of(pair);
    try namespace.store.begin();
    defer namespace.store.rollback();
    try namespace.store.putCertification(
        @backingInt(certification.Kind.pair),
        std.mem.asBytes(&code),
        std.mem.asBytes(&state),
    );
    try namespace.commit("test.e18-graduate");
}

fn e18PrimeAdaptive(
    owner: *certification.Owner,
    subject: certification.Subject,
    pair: certification.Pair,
    estimate: u64,
) !void {
    const start: u64 = 1_000_000_000;
    owner.frozen = start;
    try std.testing.expectEqual(null, try owner.adaptive(subject, pair, estimate, start));
    try std.testing.expectEqual(null, try owner.adaptive(subject, pair, estimate, start));
    owner.frozen = start + 1000 * slice_charge;
}

test "native_certification. E18 F02 retried certification-decided work keeps selection live" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const owner = service.certifier.?;
    const task = (try service.submit(a, "e18-f02-parent", .{ 25, 5 })).receipt.task;
    const started = try startCleanup(&service, a, task);
    owner.hold = true;
    owner.probe.verdict = incompleteComparison;
    defer {
        owner.probe.verdict = null;
        owner.frozen = null;
    }
    const before = (try service.workspaceWork(a, task, started.work)).value;
    _ = try service.workspaceControl(
        a,
        "e18-f02-hold",
        task,
        started.work,
        before.execution_revision,
        before.control_revision,
        .advance,
    );
    owner.probe.verdict = null;
    const held = (try service.workspaceWork(a, task, started.work)).value;
    try std.testing.expectEqual(.certification_incomplete, held.blocker.?);
    try std.testing.expectEqual(null, held.outer_operation);
    const pair = try rewrittenPair(a, owner);
    _ = try drain(&service);
    try e18GraduatePair(&namespace, owner, pair);
    const subject: certification.Subject = .{ .task = task, .work = started.work };
    try e18PrimeAdaptive(owner, subject, pair, (try owner.pairState(pair)).estimate);
    _ = try service.workspacePump(a, "e18-f02-pump", task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(a, .work, started.work),
            .execution_revision = held.execution_revision,
            .control_revision = held.control_revision,
        },
        .base_quantum = 1,
    });
    const suspended = (try service.workspaceWork(a, task, started.work)).value;
    try std.testing.expectEqual(.certification_incomplete, suspended.blocker.?);
    const pending = suspended.outer_operation orelse return error.TurnNotParked;
    const attempt = pending.attempt orelse return error.AttemptNotRetained;
    const chosen = (try owner.selection(task)) orelse return error.LostSelection;
    try std.testing.expect(contracts.eql(attempt.key, chosen.key));
    try std.testing.expect(namespace.custody.contains(attempt.key));
}
