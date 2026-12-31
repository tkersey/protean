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

pub fn certifyWithinBudget(service: anytype) !bool {
    const owner = service.certifier.?;
    const job = try onlyJob(owner);
    const right = try owner.slice(job);
    const covered = (try owner.ledger(job.task)).unspent() >= right.nanoseconds;
    try std.testing.expectEqual(covered, try fundedCertify(service));
    return covered;
}

const funded_waits = 4;
const funded_step = slice_charge * ((2 << funded_waits) - 1);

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

test "native_certification. resource exhaustion stays retryable through a refusal scope" {
    try std.testing.expect(certification.retryable(error.RegistryFull));
    try std.testing.expect(certification.retryable(error.Capacity));
    try std.testing.expect(certification.retryable(error.OutOfMemory));
    try std.testing.expect(!certification.retryable(error.InvalidInput));
    var scope: native.kosmos.Scope = .{ .failure = error.RegistryFull };
    const prior = native.kosmos.Scope.exchange(&scope);
    defer _ = native.kosmos.Scope.exchange(prior);
    try std.testing.expect(certification.retryable(error.CapturedWorkspaceRefusal));
    scope.failure = error.InvalidInput;
    try std.testing.expect(!certification.retryable(error.CapturedWorkspaceRefusal));
    const scoped = native.kosmos.Scope.code(error.CapturedWorkspaceRefusal);
    try std.testing.expectEqual(error.InvalidInput, scoped);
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

fn interruptAt(fixture: *IdentityFixture, point: certification.Point) !void {
    const parent = std.testing.allocator;
    const path = try fixture.path(@tagName(point));
    var publications: u64 = 0;
    {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        _ = try complete(&service, parent, "interrupted", text("interrupted"));
        const owner = service.certifier.?;
        publications = (try owner.statistics(parent)).publications;
        owner.probe.crash = point;
        try std.testing.expectError(error.Crash, service.certify());
    }
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const queued = try owner.jobs(parent);
    defer parent.free(queued);
    try std.testing.expectEqual(publications, queued.len);
    var running: u64 = 0;
    var interrupted: u64 = 0;
    for (queued) |job| if (job.phase == .running) {
        running += 1;
        interrupted += job.charged;
        try std.testing.expectEqual(@as(u64, 1), job.runs);
        try std.testing.expectEqual(job.estimate, job.charged);
    };
    try std.testing.expectEqual(@as(u64, @intFromBool(point != .start)), running);
    try std.testing.expectEqual(publications, try drain(&service));
    const resumed = try owner.statistics(parent);
    try std.testing.expectEqual(publications, resumed.publications);
    try std.testing.expectEqual(publications, resumed.agreements);
    try std.testing.expectEqual(interrupted, resumed.lost);
    try std.testing.expectEqual(@as(u64, 0), resumed.pending + resumed.interrupted);
    for (queued) |job| try std.testing.expectEqual(null, try owner.evidence(parent, job.key));
}

test "native_certification. a job interrupted at each point resumes once after restart" {
    var fixture: IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    inline for (.{ .start, .replay, .verdict }) |point| try interruptAt(&fixture, point);
}

fn failDrive() anyerror!void {
    return error.InjectedOwnerFailure;
}

test "native_certification. a publication lost before its owner commit leaves no job or ordinal" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    var task: [16]u8 = undefined;
    var first: certification.Id = undefined;
    {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        task = try submit(&service, parent, "lost", text("lost"));
        const admitted = try service.certifier.?.jobs(parent);
        defer parent.free(admitted);
        try std.testing.expectEqual(@as(usize, 1), admitted.len);
        first = admitted[0].key;
        service.root_drive_probe = failDrive;
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        try std.testing.expectError(error.InjectedOwnerFailure, service.pump(frame.allocator()));
    }
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const pair = try rewrittenPair(parent, owner);
    try std.testing.expectEqual(@as(u64, 1), (try owner.pairState(pair)).ordinal);
    {
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        var value = try service.task(frame.allocator(), task);
        defer value.deinit();
        _ = try service.resumeTask(frame.allocator(), "resume", task, value.value.revision);
    }
    try finish(&service, parent, task);
    const queued = try owner.jobs(parent);
    defer parent.free(queued);
    try std.testing.expectEqual(@as(usize, 2), queued.len);
    for (queued) |job| if (!contracts.eql(job.key, first)) {
        try std.testing.expect(job.key.sequence > first.sequence + 1);
        try std.testing.expectEqual(@as(u64, 2), job.ordinal);
    };
    try std.testing.expectEqual(@as(u64, 2), try drain(&service));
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

test "native_certification. adaptive selections stay within a tenth of task wall" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    try warm(&service, parent, certification.probation);
    _ = try drain(&service);
    const pair = try rewrittenPair(parent, owner);
    const estimate = (try owner.pairState(pair)).estimate;
    const subject: certification.Subject = .{ .task = @splat(7) };
    const interval = slice_charge;
    var instant: u64 = 1_000_000_000;
    var selected: u64 = 0;
    for (0..600) |round| {
        instant += interval;
        owner.frozen = instant;
        if (try owner.adaptive(subject, pair, estimate, instant)) |key| {
            try settleSelected(&namespace, owner, service.roots.source(), subject, key, pair);
            selected += 1;
        }
        try expectBudget(owner, subject);
        if (round % 7 == 0) _ = try drain(&service);
        try expectBudget(owner, subject);
    }
    try std.testing.expect(selected >= 10);
    const value = try owner.ledger(subject.task);
    try std.testing.expectEqual(selected, value.selections);
    try std.testing.expect(value.earned >= 590 * interval / 10);
}

test "native_certification. eligible wall credit omits the outage and counts the live wait" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    const estimate: u64 = 10_000_000_000;
    const subject: certification.Subject = .{ .task = @splat(77) };
    const last_live: u64 = 1_000_000_000;
    const earned: u64 = 10_000;
    {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        _ = try complete(&service, parent, "pair", text("pair"));
        const pair = try rewrittenPair(parent, owner);
        _ = try owner.adaptive(subject, any_pair, estimate, last_live - earned * 10);
        owner.frozen = last_live;
        _ = try owner.adaptive(subject, any_pair, estimate, last_live);
        try namespace.store.begin();
        defer namespace.store.rollback();
        const used: certification.Certified = .{ .pair = pair, .attempt = null };
        try owner.settle(subject, 1, used, service.roots.source(), null);
        try namespace.commit("test.eligible");
        try std.testing.expectEqual(earned, (try owner.ledger(subject.task)).earned);
    }
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const resumed = last_live + std.time.ns_per_day;
    try std.testing.expectEqual(earned, (try owner.ledger(subject.task)).earned);
    _ = try owner.adaptive(subject, any_pair, estimate, resumed);
    try std.testing.expectEqual(earned, (try owner.ledger(subject.task)).earned);
    _ = try owner.adaptive(subject, any_pair, estimate, resumed + 3 * std.time.ns_per_s);
    try std.testing.expectEqual(earned + 300_000_000, (try owner.ledger(subject.task)).earned);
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

test "native_certification. queued probation allows a funded first adaptive comparison" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("unmeasured"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    owner.frozen = 1;
    try warm(&service, a, certification.probation);
    const pair = try rewrittenPair(a, owner);
    const initial = try owner.pairState(pair);
    try std.testing.expectEqual(certification.probation, initial.mandatory);
    try std.testing.expectEqual(0, initial.replay_nanoseconds);
    const image = fixture.application.image;
    const guest = try evaluator.Program.open(a, service.roots.host(), image, .core);
    defer expectCleanup(guest.close());
    try std.testing.expect(!try publishUnderPressure(&service, guest, 1, true));
    owner.frozen = owner.now() + 10 * slice_charge;
    KeyEvents.start();
    defer KeyEvents.stop();
    try std.testing.expect(try publishUnderPressure(&service, guest, 2, true));
    try KeyEvents.expect(&.{ .arm, .hand, .settle });
    const queued = try owner.pairState(pair);
    try std.testing.expectEqual(1, queued.selected);
    try std.testing.expectEqual(0, queued.replay_nanoseconds);
    try expectBudget(owner, omitted_subject);
    _ = try drain(&service);
    const ledger = try owner.ledger(omitted_subject.task);
    try std.testing.expect(ledger.spent > 0);
    try expectBudget(owner, omitted_subject);
}

const AttemptExit = enum { retire, discard, lose };

fn busySelectionExit(comptime exit: AttemptExit) !void {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("busy-exit"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    owner.frozen = 1;
    try warm(&service, a, certification.probation);
    const image = fixture.application.image;
    const guest = try evaluator.Program.open(a, service.roots.host(), image, .core);
    defer expectCleanup(guest.close());
    try std.testing.expect(!try publishUnderPressure(&service, guest, 1, true));
    owner.frozen = owner.now() + 10 * slice_charge;
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("busy-exit"));
    defer a.free(input);
    const driver = try evaluator.Driver.start(
        a,
        guest,
        .{ .initial_args = input },
        service.execution(omitted_subject, 1),
    );
    defer expectCleanup(driver.destroy());
    KeyEvents.start();
    defer KeyEvents.stop();
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1 };
    if (driver.drive(a, .none, 256)) |publication| {
        a.free(publication.outcome);
        return error.ExpectedTransientRefusal;
    } else |err| try std.testing.expect(evaluator.transient(err));
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expect(driver.attemptOpen());
    const chosen = try owner.selection(omitted_subject.task) orelse
        return error.MissingSelection;
    const held = try owner.ledger(omitted_subject.task);
    try std.testing.expectEqual(held.outstanding, chosen.key);
    try std.testing.expect(held.reserved > 0);
    const pending = namespace.refusals.count;
    switch (exit) {
        .retire => try driver.retire(),
        .discard => try driver.discard(),
        .lose => try driver.lose(),
    }
    try std.testing.expectEqual(pending + 1, namespace.refusals.count);
    try namespace.barrier();
    try KeyEvents.expect(&.{ .arm, .surrender });
    try std.testing.expectEqual(null, try owner.selection(omitted_subject.task));
    const after = try owner.ledger(omitted_subject.task);
    try std.testing.expect(after.outstanding.empty());
    try std.testing.expectEqual(0, after.reserved);
    try expectBudget(owner, omitted_subject);
}

test "native_certification. a retired resident surrenders a transiently refused selection" {
    try busySelectionExit(.retire);
}

test "native_certification. a discarded resident surrenders a transiently refused selection" {
    try busySelectionExit(.discard);
}

test "native_certification. a lost resident surrenders a transiently refused selection" {
    try busySelectionExit(.lose);
}

test "native_certification. a discarded driver refuses to be lost" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("lost-ended"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const image = fixture.application.image;
    const guest = try evaluator.Program.open(a, service.roots.host(), image, .core);
    defer expectCleanup(guest.close());
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("lost-ended"));
    defer a.free(input);
    const driver = try evaluator.Driver.start(
        a,
        guest,
        .{ .initial_args = input },
        service.execution(omitted_subject, 1),
    );
    defer expectCleanup(driver.destroy());
    try driver.discard();
    try std.testing.expectError(error.InvalidState, driver.lose());
}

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

test "native_certification. a restarted driver whose surrender fails returns the failure" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const root = try fixture.path("restart-surrender");
    var namespace = try native.Namespace.open(a, std.testing.io, root);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("restart-surrender"));
    defer a.free(input);
    const owner = service.certifier.?;
    var fault: SurrenderFault = .{ .inner = owner.certifier() };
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
    defer fault.failing = false;
    evaluator.kosmos_refusals = .{ .site = .advance, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    switch (try driver.beginAdvance(.none, 256)) {
        .ok => return error.AdvanceAccepted,
        .refused => |refused| try std.testing.expect(refused.settlement == null),
    }
    try std.testing.expect(fault.selected > 0);
    const surrendered = fault.surrendered;
    try std.testing.expectError(error.OutOfMemory, driver.discard());
    try std.testing.expect(driver.ending());
    try std.testing.expectEqual(surrendered + 1, fault.surrendered);
    try std.testing.expectError(error.InvalidState, driver.beginAdvance(.none, 256));
    fault.failing = false;
    try driver.discard();
    try std.testing.expectEqual(surrendered + 2, fault.surrendered);
    try std.testing.expect(!driver.live() and !driver.ending());
    try std.testing.expectEqual(custody, owner.namespace.custody.count());
}

var start_fault: u32 = 0;
var start_service: ?*OwnerService = null;
var active_on_settle: ?bool = null;

fn failStartRefusal(_: *Store, transition: []const u8) anyerror!void {
    if (evaluator.refusals.fired == 0 or start_fault != 0) return;
    if (!std.mem.eql(u8, transition, "certification.refusal")) return;
    active_on_settle = start_service.?.residents.active != null;
    start_fault += 1;
    return error.InjectedFault;
}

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

test "native_certification. a start refusal whose settlement fails keeps its record" {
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
    const task = (try service.submit(scratch, "parent", .{ 25, 5 })).receipt.task;
    const document = try native.source_records.encode(
        scratch,
        try workspace_sources.listLength(&owned.builder),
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
    defer evaluator.refusals = .{};
    evaluator.refusals = .{ .cause = .producer, .times = 1 };
    start_fault = 0;
    start_service = &service;
    defer start_service = null;
    active_on_settle = null;
    namespace.store.observe_transition = failStartRefusal;
    defer namespace.store.observe_transition = null;
    const id = program.receipt.workspace.?;
    try std.testing.expectError(
        error.InjectedFault,
        service.workspaceStart(scratch, "start", task, id, input, .{}),
    );
    try std.testing.expectEqual(1, evaluator.refusals.fired);
    try std.testing.expectEqual(1, start_fault);
    try std.testing.expectEqual(false, active_on_settle.?);
}

test "native_certification. a refused submission retains no adaptive account" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("refused-account"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    try warm(&service, a, certification.probation);
    _ = try drain(&service);
    const before = ns.accounts.tasks.count();
    const kind = @backingInt(certification.Kind.ledger);
    const frame = fixture.arena.allocator();
    const saved = (try ns.store.certifications(frame, kind)).len;
    defer evaluator.kosmos_refusals = .{};
    for ([_][]const u8{ "reject-a", "reject-b" }) |id| {
        evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .publish, .times = 1 };
        try std.testing.expectError(error.PublicationRefused, submit(&service, a, id, text(id)));
        try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
        try ns.barrier();
        try std.testing.expectEqual(before, ns.accounts.tasks.count());
        try std.testing.expectEqual(saved, (try ns.store.certifications(frame, kind)).len);
    }
    _ = try complete(&service, a, "reject-a", text("reject-a"));
}

test "native_certification. an adaptive refusal whose key a writer clears keeps its job" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("writer"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    owner.frozen = 1;
    try warm(&service, a, certification.probation);
    _ = try drain(&service);
    const image = fixture.application.image;
    const guest = try evaluator.Program.open(a, service.roots.host(), image, .core);
    defer expectCleanup(guest.close());
    try std.testing.expect(!try publishUnderPressure(&service, guest, 1, true));
    owner.frozen = owner.now() + 10 * slice_charge;
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("writer"));
    defer a.free(input);
    const driver = try evaluator.Driver.start(
        a,
        guest,
        .{ .initial_args = input },
        service.execution(omitted_subject, 1),
    );
    defer expectCleanup(driver.destroy());
    errdefer expectCleanup(driver.discard());
    const publication = try driver.drive(a, .none, 256);
    a.free(publication.outcome);
    const settling = driver.settling().?;
    const settlement = driver.rejected(publication.certified) orelse return error.ExpectedRefusal;
    defer settling.free(settlement);
    try std.testing.expect(settlement == .captured);
    const origin = try owner.registerSettlement(settlement, try driver.source());
    defer if (origin) |held| held.deinit();
    try driver.discard();
    try namespace.store.begin();
    if (origin) |held| try held.bind(owner);
    try owner.settleIn(omitted_subject, 1, settlement, settling.image);
    try namespace.commit("certification.refusal");
    const key = (try owner.ledger(omitted_subject.task)).outstanding;
    try std.testing.expect(!key.empty());
    try namespace.store.begin();
    try owner.retireAttempt(omitted_subject, key);
    try namespace.commit("test.turn-writer");
    const jobs = try owner.jobs(a);
    defer a.free(jobs);
    var refused: usize = 0;
    for (jobs) |job| if (contracts.eql(job.key, key)) {
        try std.testing.expectEqual(.refusal, job.outcome);
        try std.testing.expectEqual(.adaptive, job.obligation);
        refused += 1;
    };
    try std.testing.expectEqual(1, refused);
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

test "native_certification. a retiring stream cannot take an unfundable first slice" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("first-slice"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const pairs = try schedulingPairs(&service);
    const work: certification.Subject = .{ .task = adaptive_subject.task, .work = @splat(1) };
    const estimate = std.time.ns_per_ms;
    owner.frozen = 1;
    try std.testing.expectEqual(null, try owner.adaptive(adaptive_subject, pairs[0], estimate, 1));
    owner.frozen = 1 + 10 * slice_charge - 10;
    if (try owner.adaptive(adaptive_subject, pairs[0], estimate, owner.now())) |early| {
        const source = service.roots.source();
        try settleSelected(&namespace, owner, source, adaptive_subject, early, pairs[0]);
        try std.testing.expect(!(try owner.work(.due)));
        try std.testing.expectEqual(null, try owner.selection(work.task));
        try std.testing.expect(!(try owner.ledger(work.task)).outstanding.empty());
        owner.frozen = owner.now() + 10;
        const blocked = try owner.adaptive(work, pairs[1], estimate, owner.now());
        try std.testing.expectEqual(null, blocked);
        std.debug.print("First slice unfunded. Settled right blocked the rewritten stream.\n", .{});
        return error.UnfundedSettledJobBlockedRewrittenStream;
    }
    try expectBudget(owner, work);
    owner.frozen = owner.now() + 10;
    const last = (try owner.adaptive(adaptive_subject, pairs[0], estimate, owner.now())).?;
    const source = service.roots.source();
    try settleSelected(&namespace, owner, source, adaptive_subject, last, pairs[0]);
    try expectBudget(owner, work);
    try std.testing.expectEqual(null, try owner.adaptive(work, pairs[1], estimate, owner.now()));
    var funded: Funded = .{};
    try std.testing.expect(try fundedWork(owner, .due, &funded));
    const steady_cost = (try owner.ledger(work.task)).consumed();
    try std.testing.expect(steady_cost > 0);
    owner.frozen = owner.now() + 10 * steady_cost;
    const chosen = (try owner.adaptive(work, pairs[1], estimate, owner.now())) orelse
        return error.FundedBurstStarved;
    try settleSelected(&namespace, owner, source, work, chosen, pairs[1]);
    try std.testing.expect(try fundedWork(owner, .due, &funded));
    try expectBudget(owner, work);
    try std.testing.expect((try owner.ledger(work.task)).consumed() > steady_cost);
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

fn slowShortRewriteBurst(service: anytype, guest: *evaluator.Program) !void {
    try acquireQueuedRight(service, guest, slow_replay_spin);
}

const slow_replay_spin = 800;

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

test "native_certification. a short rewrite burst's job completes after its first slice exhausts" {
    try withGuestProgram(slowShortRewriteBurst);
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

const Arbiter = struct {
    service: *IdentityFixture.Service,
    tick: u64 = 0,

    fn pair(stream: u8) certification.Pair {
        var result = any_pair;
        result.code[0] = stream;
        return result;
    }

    fn fund(self: *Arbiter) !void {
        const owner = self.service.certifier.?;
        owner.frozen = 1;
        const initial = try owner.adaptive(adaptive_subject, pair(255), 1, owner.now());
        try std.testing.expectEqual(null, initial);
        self.tick = 1 + 20 * slice_charge;
    }

    fn offer(self: *Arbiter, stream: u8) !bool {
        const owner = self.service.certifier.?;
        owner.frozen = self.tick;
        self.tick += std.time.ns_per_s;
        const estimate = std.time.ns_per_ms;
        const selected = try owner.adaptive(adaptive_subject, pair(stream), estimate, owner.now());
        const balance = try owner.ledger(adaptive_subject.task);
        try std.testing.expect(balance.available() > slice_charge);
        return selected != null;
    }

    fn finish(self: *Arbiter, stream: u8) !void {
        const owner = self.service.certifier.?;
        const source = self.service.roots.source();
        try surrenderBySettlement(owner.namespace, owner, source, adaptive_subject, pair(stream));
        try std.testing.expect((try owner.ledger(adaptive_subject.task)).outstanding.empty());
    }
};

fn checkPairedOpportunities(first: u8) !void {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("paired-arbiter"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    var arbiter: Arbiter = .{ .service = &service };
    try arbiter.fund();
    for ([_]u8{ first, 1 ^ first }) |stream| {
        try std.testing.expect(try arbiter.offer(stream));
        try std.testing.expect(!try arbiter.offer(stream));
        try arbiter.finish(stream);
    }
    var missed: usize = 0;
    for (0..40) |i| {
        const stream = first ^ @as(u8, @intCast(i / 2 % 2));
        const selected = try arbiter.offer(stream);
        if (i == 0) try std.testing.expectEqual(stream == 0, selected);
        if (selected) {
            try arbiter.finish(stream);
            missed = 0;
        } else missed += 1;
        try std.testing.expect(missed < 4);
    }
}

test "native_certification. alternating pairs of funded opportunities cannot yield forever" {
    try checkPairedOpportunities(1);
    try checkPairedOpportunities(0);
}

test "native_certification. funded shuffled stream rounds always contain a winner" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("shuffled-arbiter"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    var arbiter: Arbiter = .{ .service = &service };
    try arbiter.fund();
    var prng = std.Random.DefaultPrng.init(0xd1215ce7);
    var streams = [_]u8{ 0, 1, 2, 3, 4 };
    var missed: usize = 0;
    for (0..16) |_| {
        prng.random().shuffle(u8, &streams);
        var wins: usize = 0;
        for (streams) |stream| {
            if (try arbiter.offer(stream)) {
                try arbiter.finish(stream);
                wins += 1;
                missed = 0;
            } else missed += 1;
            try std.testing.expect(missed < 2 * streams.len - 1);
        }
        try std.testing.expect(wins > 0);
    }
}

test "native_certification. jittered funded bursts keep both streams selecting" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var prng = std.Random.DefaultPrng.init(0xd1215ce7);
    try checkRandomBursts(&fixture, prng.random(), .{ 3, 1 });
}

fn checkRandomBursts(fixture: *IdentityFixture, random: std.Random, streams: [2]u8) !void {
    const a = std.testing.allocator;
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("jittered-arbiter"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    var arbiter: Arbiter = .{ .service = &service };
    try arbiter.fund();
    for (streams) |stream| {
        try std.testing.expect(try arbiter.offer(stream));
        try std.testing.expect(!try arbiter.offer(stream));
        try arbiter.finish(stream);
        arbiter.tick -= random.uintLessThan(u64, 400 * std.time.ns_per_ms);
    }
    var missed: usize = 0;
    for (0..32) |i| {
        const stream = streams[i / 2 % streams.len];
        if (try arbiter.offer(stream)) {
            try arbiter.finish(stream);
            missed = 0;
        } else missed += 1;
        try std.testing.expect(missed < 4);
        if (i % 2 == 1) arbiter.tick -= random.uintLessThan(u64, 400 * std.time.ns_per_ms);
    }
}

test "native_certification. an idle expensive stream's window cannot hold back another stream" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("streams"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const subject: certification.Subject = .{ .task = @splat(9) };
    const expensive = any_pair;
    var cheap = any_pair;
    cheap.artifact = @splat(1);
    const cheap_estimate: u64 = 50 * std.time.ns_per_ms;
    const expensive_estimate: u64 = 1000 * std.time.ns_per_s;
    owner.frozen = std.time.ns_per_s;
    const first = try owner.adaptive(subject, cheap, cheap_estimate, owner.now());
    try std.testing.expectEqual(null, first);
    owner.frozen = owner.now() + 10 * slice_charge;
    _ = (try owner.adaptive(subject, cheap, cheap_estimate, owner.now())).?;
    const source = service.roots.source();
    try surrenderBySettlement(&namespace, owner, source, subject, cheap);
    owner.frozen = owner.now() + std.time.ns_per_s;
    try std.testing.expectEqual(
        null,
        try owner.adaptive(subject, expensive, expensive_estimate, owner.now()),
    );
    var waited: usize = 0;
    while (waited < 16) : (waited += 1) {
        owner.frozen = owner.now() + std.time.ns_per_s;
        if (try owner.adaptive(subject, cheap, cheap_estimate, owner.now()) != null) break;
    } else return error.StreamHeldBack;
    try surrenderBySettlement(&namespace, owner, source, subject, cheap);
    const balance = try owner.ledger(subject.task);
    try std.testing.expectEqual(2, balance.selections);
    try std.testing.expect(balance.outstanding.empty());
    const id = certification.Stream.id(subject.task, cheap);
    const row = (try owner.namespace.store.certification(
        a,
        @backingInt(certification.Kind.adaptive_stream),
        &id,
    )).?;
    defer a.free(row);
    const stored = std.mem.bytesToValue(certification.Stream, row);
    try std.testing.expectEqual(2, stored.selections);
    try std.testing.expectEqual(0, stored.target);
    owner.frozen = owner.now() + std.time.ns_per_s;
    try std.testing.expectEqual(
        null,
        try owner.adaptive(subject, expensive, expensive_estimate, owner.now()),
    );
    _ = (try owner.adaptive(subject, cheap, cheap_estimate, owner.now())) orelse
        return error.UnfundedPeerHeldBack;
    try surrenderBySettlement(&namespace, owner, source, subject, cheap);
    try expectBudget(owner, subject);
}

test "native_certification. expired stream rows leave the active arbitration set" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("expired"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const source = service.roots.source();
    const subject = adaptive_subject;
    owner.frozen = 1;
    for (0..12) |index| {
        var pair = any_pair;
        pair.code[0] = @intCast(index);
        for (0..2) |_| {
            owner.frozen = owner.now() + 100;
            try std.testing.expectEqual(null, try owner.adaptive(subject, pair, 1, owner.now()));
            try surrenderBySettlement(&namespace, owner, source, subject, pair);
        }
    }
    owner.frozen = owner.now() + 1000;
    var resumed = any_pair;
    resumed.code[0] = 0;
    try std.testing.expectEqual(null, try owner.adaptive(subject, resumed, 1, owner.now()));
    try surrenderBySettlement(&namespace, owner, source, subject, resumed);
    const account = namespace.accounts.tasks.get(subject.task).?;
    try std.testing.expectEqual(1, account.streams.count());
    const row = try storedStream(&namespace, resumed);
    try std.testing.expectEqual(3, row.opportunities);
    try std.testing.expectEqual(100, row.eligible);
    var single = any_pair;
    single.code[0] = 12;
    try std.testing.expectEqual(null, try owner.adaptive(subject, single, 1, owner.now()));
    try surrenderBySettlement(&namespace, owner, source, subject, single);
    owner.frozen = owner.now() + 1000;
    try std.testing.expectEqual(null, try owner.adaptive(subject, resumed, 1, owner.now()));
    try surrenderBySettlement(&namespace, owner, source, subject, resumed);
    try std.testing.expectEqual(1, namespace.accounts.tasks.get(subject.task).?.streams.count());
    try std.testing.expectEqual(null, try owner.adaptive(subject, single, 1, owner.now()));
    try surrenderBySettlement(&namespace, owner, source, subject, single);
    try std.testing.expectEqual(1000, (try storedStream(&namespace, single)).eligible);
}

test "native_certification. two services count every selection of one stream" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const path = try fixture.path("shared-stream");
    var pair: certification.Pair = undefined;
    {
        var namespace = try native.Namespace.open(a, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var first = try fixture.open(&namespace, false);
        defer expectCleanup(first.close(fixture.arena.allocator()));
        try warm(&first, a, certification.probation);
        _ = try drain(&first);
        var second = try fixture.open(&namespace, false);
        defer expectCleanup(second.close(fixture.arena.allocator()));
        const services = [_]*@TypeOf(first){ &first, &second };
        pair = try rewrittenPair(a, first.certifier.?);
        const estimate = (try first.certifier.?.pairState(pair)).estimate;
        for (services) |service| {
            const owner = service.certifier.?;
            owner.frozen = std.time.ns_per_s;
            const initial = try owner.adaptive(adaptive_subject, pair, estimate, owner.now());
            try std.testing.expectEqual(null, initial);
        }
        for (services) |service| {
            const owner = service.certifier.?;
            _ = (try reselect(owner, adaptive_subject, pair, estimate)) orelse
                return error.SelectionStranded;
            const source = service.roots.source();
            try surrenderBySettlement(&namespace, owner, source, adaptive_subject, pair);
        }
    }
    var namespace = try native.Namespace.open(a, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    try std.testing.expectEqual(2, (try owner.ledger(adaptive_subject.task)).selections);
    const id = certification.Stream.id(adaptive_subject.task, pair);
    const row = (try namespace.store.certification(
        a,
        @backingInt(certification.Kind.adaptive_stream),
        &id,
    )).?;
    defer a.free(row);
    try std.testing.expectEqual(2, std.mem.bytesToValue(certification.Stream, row).selections);
}

test "native_certification. two local services serialize the outstanding adaptive right" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("two-rights"));
    defer expectCleanup(namespace.close());
    var first = try fixture.open(&namespace, false);
    defer expectCleanup(first.close(fixture.arena.allocator()));
    try warm(&first, a, certification.probation);
    _ = try drain(&first);
    var second = try fixture.open(&namespace, false);
    defer expectCleanup(second.close(fixture.arena.allocator()));
    const owners = [_]*certification.Owner{ first.certifier.?, second.certifier.? };
    const pair = try rewrittenPair(a, owners[0]);
    const estimate = (try owners[0].pairState(pair)).estimate;
    try std.testing.expect(estimate < slice_charge);
    for (owners) |owner| {
        owner.frozen = std.time.ns_per_s;
        const initial = try owner.adaptive(adaptive_subject, pair, estimate, owner.now());
        try std.testing.expectEqual(null, initial);
        owner.frozen = owner.now() + 10 * slice_charge;
    }
    const chosen = (try owners[0].adaptive(adaptive_subject, pair, estimate, owners[0].now())).?;
    const competing = try owners[1].adaptive(adaptive_subject, pair, estimate, owners[1].now());
    try std.testing.expect((try owners[1].ledger(adaptive_subject.task)).available() >= estimate);
    try std.testing.expectEqual(null, competing);
    for (owners) |owner| {
        const balance = try owner.ledger(adaptive_subject.task);
        try std.testing.expectEqual(chosen, balance.outstanding);
        try std.testing.expectEqual(estimate, balance.reserved);
        try std.testing.expectEqual(1, balance.selections);
    }
    const source = first.roots.source();
    try settleSelected(&namespace, owners[0], source, adaptive_subject, chosen, pair);
    try retainUnderfundedReservation(&namespace, try owners[0].ledger(adaptive_subject.task));
    for (owners) |owner| {
        try std.testing.expect(!try owner.work(.due));
        const outstanding = try onlyJob(owner);
        try std.testing.expectEqual(0, outstanding.runs);
        try std.testing.expectEqual(chosen, outstanding.key);
        const balance = try owner.ledger(adaptive_subject.task);
        try std.testing.expectEqual(outstanding.key, balance.outstanding);
        try std.testing.expectEqual(estimate, balance.reserved);
        try std.testing.expectEqual(1, balance.selections);
        try expectBudget(owner, adaptive_subject);
    }
    try checkSharedWall(&namespace, owners, source, pair, slice_charge);
}

fn retainUnderfundedReservation(namespace: *native.Namespace, saved: certification.Ledger) !void {
    var balance = saved;
    balance.spent = balance.earned - balance.reserved;
    try namespace.store.begin();
    defer namespace.store.rollback();
    try namespace.store.putCertification(
        @backingInt(certification.Kind.ledger),
        &balance.task,
        std.mem.asBytes(&balance),
    );
    try namespace.commit("test.underfunded-first-slice");
}

fn checkSharedWall(
    namespace: *native.Namespace,
    owners: [2]*certification.Owner,
    source: certification.Source,
    pair: certification.Pair,
    estimate: u64,
) !void {
    const subject: certification.Subject = .{ .task = @splat(33) };
    const start = 100 * std.time.ns_per_s;
    const end = start + estimate * 10;
    for (owners) |owner| {
        owner.frozen = start;
        try std.testing.expectEqual(null, try owner.adaptive(subject, any_pair, estimate, start));
    }
    owners[0].frozen = end;
    const chosen = (try owners[0].adaptive(subject, any_pair, estimate, end)).?;
    try settleSelected(namespace, owners[0], source, subject, chosen, pair);
    const observed = try owners[1].ledger(subject.task);
    try std.testing.expectEqual(estimate, observed.earned);
    owners[1].frozen = end;
    try std.testing.expectEqual(null, try owners[1].adaptive(subject, any_pair, estimate, end));
    try std.testing.expectEqual(observed.earned, (try owners[1].ledger(subject.task)).earned);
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

test "native_certification. fifteen eligible seconds fund a real first replay slice" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("early-first-slice"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    try warm(&service, a, certification.probation);
    _ = try drain(&service);
    const owner = service.certifier.?;
    const credit = 1500 * std.time.ns_per_ms;
    const job = try fundedSteps(&ns, &service, adaptive_subject, credit);
    try std.testing.expectEqual(credit, (try owner.ledger(job.task)).earned);
    var funded: Funded = .{};
    try std.testing.expect(try fundedWork(owner, .idle, &funded));
    const paid = try owner.slice(try onlyJob(owner));
    try std.testing.expect(paid.cursor_bytes > 0);
    try std.testing.expect((owner.probe.child_cpu orelse 0) > 0);
    const balance = try owner.ledger(job.task);
    try std.testing.expect(balance.spent > 0 and balance.spent - funded.paid <= funded.right);
    try expectBudget(owner, adaptive_subject);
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

fn crashSlice(fixture: *IdentityFixture, path: []const u8) !certification.Slice {
    const a = std.testing.allocator;
    var namespace = try native.Namespace.open(a, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const job = try enqueueSteps(&namespace, &service);
    var funded: Funded = .{};
    try std.testing.expect(try fundedWork(owner, .idle, &funded));
    const prior = try owner.slice(try onlyJob(owner));
    try std.testing.expect(prior.cursor_bytes > 0);
    try std.testing.expect(prior.number >= 1);
    try expectBudget(owner, adaptive_subject);
    const first = try owner.ledger(job.task);
    try std.testing.expect(first.spent > funded.paid and first.spent - funded.paid < funded.right);
    owner.probe.crash = .verdict;
    if (first.unspent() < prior.nanoseconds) {
        try std.testing.expect(!try service.certify());
        owner.frozen = owner.now() + 10 * (prior.nanoseconds - first.unspent());
    }
    try std.testing.expectError(error.Crash, fundedWork(owner, .idle, &funded));
    try std.testing.expect(owner.probe.completed_cursor and owner.probe.slice_cost > 0);
    const running = try onlyJob(owner);
    const issued = try owner.slice(running);
    try std.testing.expectEqual(.running, running.phase);
    try std.testing.expectEqual(funded.number + 1, issued.number);
    try std.testing.expect(!contracts.eql(prior.worker_epoch, issued.worker_epoch));
    try std.testing.expectEqual(prior.authorized_cursor, issued.authorized_cursor);
    try std.testing.expectEqual(job.task, issued.task);
    try std.testing.expectEqual(job.key, issued.key);
    try std.testing.expectEqual(1, issued.fuel);
    const paid = try owner.ledger(job.task);
    try std.testing.expectEqual(funded.paid + issued.nanoseconds, paid.spent);
    try expectBudget(owner, adaptive_subject);
    return issued;
}

test "native_certification. a crash burns the issued replay slice and resumes the saved cursor" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const path = try fixture.path("adaptive-crash");
    const issued = try crashSlice(&fixture, path);
    var namespace = try native.Namespace.open(a, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    owner.frozen = 100 * std.time.ns_per_s;
    const before = try owner.ledger(issued.task);
    const running = try onlyJob(owner);
    const agreements = (try owner.pairState(running.pair.toPair())).agreements;
    try std.testing.expectEqual(issued, try owner.slice(running));
    try std.testing.expect(try service.certify());
    try std.testing.expect(!try service.certify());
    const suspended = try owner.ledger(issued.task);
    try std.testing.expectEqual(before.spent, suspended.spent);
    try std.testing.expectEqual(before.lost + issued.nanoseconds, suspended.lost);
    try std.testing.expectEqual(issued.key, suspended.outstanding);
    try std.testing.expectEqual(issued, try owner.slice(try onlyJob(owner)));
    try expectBudget(owner, adaptive_subject);
    for (0..8) |_| {
        const pending = try owner.slice(try onlyJob(owner));
        const balance = try owner.ledger(issued.task);
        const needed = @max(slice_charge, pending.nanoseconds -| balance.available());
        owner.frozen = owner.now() + 10 * needed;
        _ = try drain(&service);
        try expectBudget(owner, adaptive_subject);
        if ((try owner.ledger(issued.task)).outstanding.empty()) break;
    } else return error.ReplayDidNotFinish;
    const done = try owner.ledger(issued.task);
    try std.testing.expectEqual(suspended.lost, done.lost);
    try std.testing.expect(done.spent > suspended.spent);
    const final_pair = try owner.pairState(running.pair.toPair());
    try std.testing.expectEqual(agreements + 1, final_pair.agreements);
}

const Seam = native.testing.replay_seam;

const Observed = struct {
    allocator: std.mem.Allocator,
    slices: std.ArrayList(Range) = .empty,

    const Range = struct {
        binding: Certification.Binding,
        from: u64,
        next: u64,
        end: ?Certification.End,
        steps: []u64,
    };

    fn hook(self: *Observed) Seam.Observer {
        return .{ .context = self, .observe = take };
    }

    fn take(context: *anyopaque, slice: Seam.Slice) void {
        const self: *Observed = @ptrCast(@alignCast(context));
        const steps = self.allocator.alloc(u64, slice.records.len) catch @panic("out of memory");
        for (slice.records, steps) |record, *step| step.* = record.step;
        self.slices.append(self.allocator, .{
            .binding = slice.binding,
            .from = slice.from,
            .next = slice.next,
            .end = slice.end,
            .steps = steps,
        }) catch @panic("out of memory");
    }
};

const Run = struct { cursors: [][32]u8, agreements: u64 };

fn replayFunded(
    namespace: *native.Namespace,
    service: anytype,
    job: certification.Job,
    a: std.mem.Allocator,
) !Run {
    const owner = service.certifier.?;
    var cursors: std.ArrayList([32]u8) = .empty;
    owner.frozen = 100 * std.time.ns_per_s;
    const kind = @backingInt(certification.Kind.adaptive_cursor);
    for (0..32) |_| {
        const queued = try owner.jobs(a);
        if (queued.len == 0) break;
        const pending = try owner.slice(queued[0]);
        const balance = try owner.ledger(job.task);
        const needed = @max(slice_charge, pending.nanoseconds -| balance.available());
        owner.frozen = owner.now() + 10 * needed;
        _ = try fundedCertify(service);
        const cursor = try namespace.store.certification(a, kind, std.mem.asBytes(&job.key)) orelse
            continue;
        const fingerprint = sha256(cursor);
        if (cursors.items.len == 0 or !contracts.eql(cursors.getLast(), fingerprint))
            try cursors.append(a, fingerprint);
    } else return error.ReplayDidNotFinish;
    return .{
        .cursors = try cursors.toOwnedSlice(a),
        .agreements = (try owner.pairState(job.pair.toPair())).agreements,
    };
}

const Row = struct { kind: i64, id: []u8, body: []u8 };

fn certificationRows(a: std.mem.Allocator, store: anytype) ![]Row {
    var query = try store.database.prepare("SELECT kind,id,body FROM certification", &.{});
    defer query.deinit();
    var rows: std.ArrayList(Row) = .empty;
    while (try query.step() == .row) try rows.append(a, .{
        .kind = try query.integer(0),
        .id = try a.dupe(u8, try query.bytes(1)),
        .body = try a.dupe(u8, try query.bytes(2)),
    });
    return rows.toOwnedSlice(a);
}

fn restoreRows(namespace: *native.Namespace, rows: []const Row) !void {
    const store = &namespace.store;
    try store.begin();
    defer store.rollback();
    try store.database.exec("DELETE FROM certification");
    for (rows) |row| try store.putCertification(@intCast(row.kind), row.id, row.body);
    try namespace.commit("certification.test-restore");
}

test "native_certification. replay measurement tiles a sliced job and keeps verdict and cursor" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const path = try fixture.path("measured");
    var observed: Observed = .{ .allocator = a };
    const job, const saved, const evidence, const measured = measured: {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(a));
        const queued = try enqueueSteps(&namespace, &service);
        const rows = try certificationRows(a, &namespace.store);
        const captured = (try service.certifier.?.evidence(a, queued.key)).?;
        service.certifier.?.observer = observed.hook();
        const run = try replayFunded(&namespace, &service, queued, a);
        break :measured .{ queued, rows, captured, run };
    };
    {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        try restoreRows(&namespace, saved);
    }
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    try std.testing.expectEqual(job, try onlyJob(service.certifier.?));
    const plain = try replayFunded(&namespace, &service, job, a);
    try std.testing.expectEqual(measured.agreements, plain.agreements);
    try std.testing.expectEqual(measured.cursors.len, plain.cursors.len);
    for (measured.cursors, plain.cursors) |left, right| try std.testing.expectEqual(left, right);
    const slices = observed.slices.items;
    try std.testing.expect(slices.len >= 2);
    try std.testing.expectEqual(@as(u64, 0), slices[0].from);
    var previous: u64 = 0;
    for (slices, 1..) |slice, count| {
        try std.testing.expectEqual(count == slices.len, slice.end != null);
        try std.testing.expectEqual(job.key.raw(), slice.binding.key);
        try std.testing.expectEqual(sha256(evidence), slice.binding.capture);
        try std.testing.expectEqual(previous, slice.from);
        try std.testing.expect(slice.next >= slice.from);
        try std.testing.expectEqual(slice.next - slice.from, slice.steps.len);
        for (slice.steps, slice.from..) |step, expected|
            try std.testing.expectEqual(expected, step);
        previous = slice.next;
    }
    try std.testing.expect(previous > 0);
}

test "native_certification. the kernel stops an expensive slice and close keeps its residual" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const limited = try fixture.path("adaptive-limit");
    {
        var namespace = try native.Namespace.open(a, std.testing.io, limited);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        const selected = try enqueueSteps(&namespace, &service);
        const stopped = try stopBurningSlice(owner, &service, selected);
        var previous = stopped;
        var grant = try owner.slice(stopped);
        const advanced = for (0..6) |_| {
            const balance = try owner.ledger(previous.task);
            owner.frozen = owner.now() + 10 * (grant.nanoseconds -| balance.available());
            try std.testing.expect(try service.certify());
            const next = try onlyJob(owner);
            try std.testing.expectEqual(selected.key, next.key);
            const issued = try owner.slice(next);
            if (issued.cursor_bytes > 0) break next;
            try std.testing.expectEqual(grant.nanoseconds * 2, issued.nanoseconds);
            try std.testing.expect(next.spent > previous.spent);
            try std.testing.expect(next.spent - previous.spent <= grant.nanoseconds);
            previous = next;
            grant = issued;
        } else return error.ReplayDidNotAdvance;
        try std.testing.expect(advanced.spent - previous.spent > 2 * std.time.ns_per_s);
        try std.testing.expectEqual(slice_charge, (try owner.slice(advanced)).nanoseconds);
        try expectBudget(owner, adaptive_subject);
    }
    const path = try fixture.path("adaptive-close");
    var expected: certification.Job = undefined;
    {
        var namespace = try native.Namespace.open(a, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        const selected = try enqueueSteps(&namespace, &service);
        const pair = selected.pair.toPair();
        const before = try owner.pairState(pair);
        const stopped = try stopBurningSlice(owner, &service, selected);
        try namespace.store.begin();
        try owner.close(stopped.task);
        try namespace.commit("certification.test-close");
        try std.testing.expect(!try service.certify());
        expected = try onlyJob(owner);
        try std.testing.expectEqual(.residual, expected.phase);
        const after = try owner.pairState(pair);
        try std.testing.expectEqual(before.agreements, after.agreements);
        try std.testing.expectEqual(before.incomplete, after.incomplete);
        try std.testing.expectEqual(before.fenced, after.fenced);
    }
    var namespace = try native.Namespace.open(a, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    try std.testing.expectEqual(expected, try onlyJob(owner));
    try std.testing.expectEqual(1, (try owner.statistics(a)).residual);
    try std.testing.expect(!try service.certify());
}

test "native_certification. final funded replays release closed task accounts" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("final-jobs"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    try warm(&service, a, certification.probation);
    _ = try drain(&service);
    const owner = service.certifier.?;
    const probe: certification.Subject = .{ .task = @splat(80) };
    _ = try enqueueTaskSteps(&namespace, &service, probe);
    var steps: u64 = 0;
    for (0..32) |_| {
        if ((try owner.ledger(probe.task)).outstanding.empty()) break;
        owner.frozen = owner.now() + 10 * funded_step;
        steps += try drain(&service);
    } else return error.ReplayDidNotFinish;
    for ([_]u8{ 81, 82, 83 }) |token| {
        const subject: certification.Subject = .{ .task = @splat(token) };
        const job = try enqueueTaskSteps(&namespace, &service, subject);
        const pair = job.pair.toPair();
        const before = try owner.pairState(pair);
        owner.frozen = owner.now() + 10 * steps * funded_step;
        try namespace.store.begin();
        try owner.close(subject.task);
        try namespace.commit("certification.test-final-job");
        try std.testing.expect((try owner.ledger(subject.task)).closed != 0);
        try std.testing.expectEqual(job.key, (try owner.ledger(subject.task)).outstanding);
        try std.testing.expect((try drain(&service)) > 0);
        try std.testing.expectEqual(before.agreements + 1, (try owner.pairState(pair)).agreements);
        try std.testing.expect((try owner.ledger(subject.task)).outstanding.empty());
        try std.testing.expect(!namespace.accounts.tasks.contains(subject.task));
        _ = try owner.adaptive(subject, pair, before.estimate, owner.now());
        try std.testing.expect(!namespace.accounts.tasks.contains(subject.task));
    }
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

test "native_certification. full publication slots preserve independent refusal capture" {
    try withGuestProgram(refuseAtCapacity);
}

fn refuseAtCapacity(service: anytype, guest: *evaluator.Program) !void {
    const a = std.testing.allocator;
    const owner = service.certifier.?;
    for (1..certification.probation + 1) |revision|
        try std.testing.expect(try publishUnderPressure(service, guest, revision, true));
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("pressure"));
    defer a.free(input);
    const driver = try evaluator.Driver.start(
        a,
        guest,
        .{ .initial_args = input },
        service.execution(omitted_subject, 33),
    );
    defer expectCleanup(driver.destroy());
    defer expectCleanup(driver.discard());
    const publication = try driver.drive(a, .none, 256);
    defer a.free(publication.outcome);
    const used = publication.certified orelse return error.MissingPair;
    try std.testing.expectEqual(null, used.attempt);
    const refused = driver.rejected(used) orelse return error.NoSettlement;
    if (refused != .captured) return error.MissingAttempt;
    const key = refused.captured.key;
    try settleRefusal(owner, omitted_subject, 33, refused, try driver.source());
    try std.testing.expect(try hasEvidence(owner, key));
    const state = try owner.pairState(used.pair);
    try std.testing.expectEqual(32, state.pending_publications);
    try std.testing.expectEqual(1, state.probation_refusals);
    try std.testing.expectEqual(33, state.mandatory);
    try std.testing.expectEqual(0, state.overflow);
    try std.testing.expectEqual(33, try drain(service));
    const settled = try owner.pairState(used.pair);
    try std.testing.expectEqual(32, settled.compared_publications);
    try std.testing.expectEqual(1, settled.compared_refusals);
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

fn heldBesideIncomplete(service: anytype, guest: *evaluator.Program) !void {
    try compareBesideHold(service, guest, true);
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

test "native_certification. a matching hold cannot replace a later incomplete comparison" {
    try withGuestProgram(heldBesideIncomplete);
}

fn stopBurningSlice(
    owner: *certification.Owner,
    service: anytype,
    selected: certification.Job,
) !certification.Job {
    owner.probe.burn = 1;
    try std.testing.expect(try service.certify());
    const stopped = try onlyJob(owner);
    const retry = try owner.slice(stopped);
    try std.testing.expectEqual(selected.key, stopped.key);
    try std.testing.expectEqual(slice_charge * 2, retry.nanoseconds);
    try std.testing.expectEqual(0, retry.cursor_bytes);
    try std.testing.expect(stopped.spent > 0 and stopped.spent <= slice_charge);
    try std.testing.expectEqual(stopped.spent, (try owner.ledger(stopped.task)).spent);
    try std.testing.expect(!try service.certify());
    try expectBudget(owner, adaptive_subject);
    return stopped;
}

test "native_certification. a descheduled slice keeps its grant" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("descheduled"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const selected = try enqueueSteps(&namespace, &service);
    owner.probe.burn = 2 * std.time.ms_per_s;
    var funded: Funded = .{};
    try std.testing.expect(try fundedWork(owner, .idle, &funded));
    const after = try onlyJob(owner);
    try std.testing.expectEqual(selected.key, after.key);
    const issued = try owner.slice(after);
    try std.testing.expectEqual(slice_charge, issued.nanoseconds);
    try std.testing.expect(issued.cursor_bytes > 0);
    try std.testing.expect(after.spent - funded.spent < funded.right);
    try expectBudget(owner, adaptive_subject);
}

test "native_certification. a hung slice is charged in full and retries with a wider watchdog" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("hung"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const selected = try enqueueSteps(&namespace, &service);
    const watchdog = native.testing.replay_watchdog_factor;
    const spin = 300;
    owner.probe.spin = spin;
    owner.probe.burn = watchdog * std.time.ms_per_s + 500;
    try std.testing.expect(try service.certify());
    owner.probe.spin = 0;
    const child = owner.probe.child_cpu orelse return error.ChildCpuDiscarded;
    try std.testing.expect(child >= spin * std.time.ns_per_ms);
    const hung = try onlyJob(owner);
    const retry = try owner.slice(hung);
    try std.testing.expectEqual(slice_charge, retry.nanoseconds);
    try std.testing.expectEqual(0, retry.cursor_bytes);
    try std.testing.expectEqual(1, retry.stalls);
    try std.testing.expectEqual(selected.spent + slice_charge, hung.spent);
    try std.testing.expectEqual(hung.spent, (try owner.ledger(hung.task)).spent);
    const balance = try owner.ledger(hung.task);
    owner.frozen = owner.now() + 10 * (slice_charge -| balance.available());
    try std.testing.expect(try fundedCertify(&service));
    owner.probe.burn = 0;
    const resumed = try onlyJob(owner);
    const advanced = try owner.slice(resumed);
    try std.testing.expectEqual(slice_charge, advanced.nanoseconds);
    try std.testing.expect(advanced.cursor_bytes > 0);
    try std.testing.expectEqual(0, advanced.stalls);
    try expectBudget(owner, adaptive_subject);
}

test "native_certification. an independently killed slice keeps its grant" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("killed"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const selected = try enqueueSteps(&namespace, &service);
    owner.probe.kill = true;
    try std.testing.expect(try service.certify());
    owner.probe.kill = false;
    const killed = try onlyJob(owner);
    try std.testing.expectEqual(selected.key, killed.key);
    const retry = try owner.slice(killed);
    try std.testing.expectEqual(slice_charge, retry.nanoseconds);
    try std.testing.expectEqual(0, retry.cursor_bytes);
    try expectBudget(owner, adaptive_subject);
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

test "native_certification. a slice's parent setup is charged inside its debit" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("setup"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const selected = try enqueueSteps(&namespace, &service);
    const burned = 2500 * std.time.ns_per_ms;
    owner.probe.setup = burned;
    try std.testing.expect(try service.certify());
    owner.probe.setup = 0;
    const charged = try onlyJob(owner);
    try std.testing.expect(charged.spent - selected.spent >= burned);
    const issued = try owner.slice(charged);
    try std.testing.expectEqual(2 * slice_charge, issued.nanoseconds);
    try std.testing.expectEqual(0, issued.cursor_bytes);
    const balance = try owner.ledger(charged.task);
    try std.testing.expectEqual(charged.spent, balance.spent + balance.overrun);
    try std.testing.expect(balance.spent + balance.reserved <= balance.earned);
    try std.testing.expect(balance.overrun > 0);
}

test "native_certification. refusals before probation are mandatory within their envelope" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    try drainProbationRefusals(&fixture, path);
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(parent));
    const reopened = try service.certifier.?.statistics(parent);
    try std.testing.expectEqual(certification.refusal_envelope + 6, reopened.probation_refusals);
}

fn drainProbationRefusals(fixture: *IdentityFixture, path: []const u8) !void {
    const parent = std.testing.allocator;
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const source = service.roots.source();
    const planned = try owner.host.derive(source.prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(planned));
    const pair = (try Certification.planned(owner.host, planned)).?;
    const refusals = certification.refusal_envelope + 6;
    for (0..refusals) |_| {
        const key = (try owner.lease());
        const captured = try parent.dupe(u8, "refused-capture");
        try settleRefusal(owner, .{ .task = @splat(9) }, 1, .{ .captured = .{
            .key = key,
            .pair = pair,
            .record = captured,
        } }, source);
    }
    const refused = try owner.statistics(parent);
    try std.testing.expectEqual(refusals, refused.refusals);
    try std.testing.expectEqual(refusals, refused.probation_refusals);
    try std.testing.expectEqual(certification.refusal_envelope, refused.mandatory);
    try std.testing.expectEqual(@as(u64, 6), refused.overflow);
    try std.testing.expectEqual(@as(u64, 0), refused.publications);
    try std.testing.expectEqual(@as(u64, 0), refused.lost);
    try warm(&service, parent, certification.probation);
    const published = try owner.statistics(parent);
    try std.testing.expectEqual(certification.probation, published.publications);
    const mandatory = certification.refusal_envelope + certification.probation;
    try std.testing.expectEqual(mandatory, published.mandatory);
    _ = try complete(&service, parent, "after", text("after"));
    const after = try owner.statistics(parent);
    try std.testing.expectEqual(published.mandatory, after.mandatory);
    try std.testing.expectEqual(refusals + after.publications, (try owner.pairState(pair)).ordinal);
    try std.testing.expectEqual(after.pending, try drain(&service));
    const drained = try owner.statistics(parent);
    try std.testing.expectEqual(refusals, drained.probation_refusals);
    try std.testing.expectEqual(certification.refusal_envelope, drained.incomplete);
    try std.testing.expectEqual(certification.probation + drained.selected, drained.agreements);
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

pub fn blockedTask(service: anytype, parent: std.mem.Allocator, task: [16]u8) !void {
    for (0..16) |_| {
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        _ = try service.pump(frame.allocator());
        var value = try service.task(frame.allocator(), task);
        defer value.deinit();
        if (value.value.blocker == .denied) {
            try std.testing.expectEqual(null, value.value.current_occurrence);
            try std.testing.expect(!value.value.terminal());
            return;
        }
    }
    return error.UnheldRequest;
}

test "native_certification. a held request is released only after its own comparison agrees" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    _ = try complete(&service, parent, "held", @as(u32, 1));
    const released = try owner.statistics(parent);
    try std.testing.expectEqual(@as(u64, 1), released.holds);
    try std.testing.expect(released.hold_nanoseconds > 0);
    try std.testing.expectEqual(@as(u64, 1), released.agreements);
    try std.testing.expectEqual(released.publications, released.pending + released.holds);
    try std.testing.expectEqual(released.pending, try drain(&service));
    const certified = try owner.statistics(parent);
    try std.testing.expectEqual(certified.publications, certified.agreements);
}

var root_compared: ?certification.Id = null;

fn inspectSealedRoot(
    owner: *certification.Owner,
    subject: certification.Subject,
    candidate: certification.Certified,
) anyerror!void {
    try std.testing.expectEqual(null, subject.work);
    _ = try owner.namespace.sealedHead();
    var saved = try certification.request_stage.load(
        owner.allocator,
        &owner.namespace.store,
        subject,
    ) orelse return error.MissingSealedRootRequest;
    defer saved.deinit();
    const attempt = candidate.attempt.?;
    try std.testing.expectEqual(attempt.key, saved.value.key.?);
    try std.testing.expectEqualDeep(certification.Code.of(attempt.pair), saved.value.pair);
    try std.testing.expectEqualSlices(u8, attempt.record, saved.value.record.bytes);
    var root = try owner.namespace.store.decodedTask(owner.allocator, subject.task);
    defer root.deinit();
    try std.testing.expectEqual(root.value.execution_revision, saved.value.revision);
    try std.testing.expectEqual(null, root.value.current_occurrence);
    root_compared = saved.value.key;
}

test "native_certification. clean held roots avoid request stage reads" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(parent, std.testing.io, try fixture.path("clean"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const task = try complete(&service, parent, "no-request", text("no-request"));
    const owner = service.certifier.?;
    const subject: certification.Subject = .{ .task = task };
    const source = service.roots.source();
    const gate = try owner.gate(subject, null, source, true, null);
    try std.testing.expect(gate == .release);
    try ns.store.begin();
    defer ns.store.rollback();
    const rechecked = try owner.checkRelease(subject, null, true, null, source.image.digest, null);
    try std.testing.expect(rechecked == .release);
    try std.testing.expectEqual(0, ns.store.root_stages.reads);
}

test "native_certification. a rolled back stage deletion keeps another owner's root held" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var ns = try native.Namespace.open(parent, std.testing.io, try fixture.path("shared-stage"));
    defer expectCleanup(ns.close());
    var reader = try fixture.open(&ns, false);
    defer expectCleanup(reader.close(a));
    var writer = try fixture.open(&ns, true);
    defer expectCleanup(writer.close(a));
    const task = try submit(&reader, parent, "shared-stage", text("shared-stage"));
    const subject: certification.Subject = .{ .task = task };
    try std.testing.expect(!reader.certifier.?.holds(task));
    try certification.request_stage.save(writer.certifier.?, subject, .{
        .revision = 0,
        .control = @splat(23),
        .control_revision = 1,
    }, reader.roots.source(), .{
        .checkpoint = "held checkpoint",
        .outcome = try a.dupe(u8, "held request"),
        .certified = .{ .pair = any_pair, .attempt = null },
    }, null);
    try std.testing.expect(reader.certifier.?.holds(task));
    try ns.store.begin();
    defer ns.store.rollback();
    try certification.request_stage.consume(&ns.store, subject);
    try std.testing.expect(!try ns.store.root_stages.contains(&ns.store, task));
    ns.store.rollback();
    try blockedTask(&reader, parent, task);
    try std.testing.expect(ns.store.root_stages.reads > 0);
}

test "native_certification. a root compares a sealed request and consumes its stage" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    root_compared = null;
    service.certifier.?.probe.comparing = inspectSealedRoot;
    const task = try complete(&service, parent, "sealed-root", @as(u32, 1));
    try std.testing.expect(root_compared != null);
    const remaining = try certification.request_stage.bytes(
        parent,
        &namespace.store,
        .{ .task = task },
    );
    defer if (remaining) |bytes| parent.free(bytes);
    try std.testing.expectEqual(null, remaining);
    try std.testing.expectEqual(@as(u64, 1), (try service.certifier.?.statistics(parent)).holds);
}

test "native_certification. a resumed root replaces its staged attempt with its own hold" {
    try checkResumedRoot("staged-root", .staged);
}

test "native_certification. a resumed root takes its own hold before it sends" {
    try checkResumedRoot("agreed-root", .agreed);
}

fn checkResumedRoot(name: []const u8, point: Interruption) !void {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const path = try fixture.path("state");
    const task = try interruptHeldRoot(&fixture, path, name, point);
    var ns = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    const key = try stagedRootKey(a, &ns, task);
    var initial = try service.task(a, task);
    defer initial.deinit();
    const operation = try std.fmt.allocPrint(a, "resume-{s}", .{name});
    _ = try service.resumeTask(a, operation, task, initial.value.revision);
    root_compared = null;
    service.certifier.?.probe.comparing = inspectSealedRoot;
    try finish(&service, parent, task);
    const compared = root_compared orelse return error.MissingSealedRootRequest;
    try std.testing.expect(!contracts.eql(key, compared));
    const remaining = try certification.request_stage.bytes(a, &ns.store, .{ .task = task });
    try std.testing.expectEqual(null, remaining);
    try std.testing.expectEqual(.completed, (try service.task(a, task)).value.outcome_kind);
}

test "native_certification. a refused resumed root leaves no staged attempt behind" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const path = try fixture.path("state");
    const task = try interruptHeldRoot(&fixture, path, "refused-root", .staged);
    var ns = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    const initial = (try service.task(a, task)).value;
    _ = try service.resumeTask(a, "resume-refused", task, initial.revision);
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .publish, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    try std.testing.expectEqual(.waiting, try service.pump(a));
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const blocked = (try service.task(a, task)).value;
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    const stages = certification.request_stage;
    try std.testing.expectEqual(null, try stages.bytes(a, &ns.store, .{ .task = task }));
    try stages.requireParked(a, &ns.store, task);
}

test "native_certification. an unresumed held root releases its original attempt" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var ns = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, true);
    defer expectCleanup(service.close(a));
    const task = try submit(&service, parent, "unresumed-held", @as(u32, 1));
    service.certifier.?.probe.replay_allocator = std.testing.failing_allocator;
    try pendingHold(&service, parent, task);
    service.certifier.?.probe.replay_allocator = null;
    const key = try stagedRootKey(a, &ns, task);
    root_compared = null;
    service.certifier.?.probe.comparing = inspectSealedRoot;
    try finish(&service, parent, task);
    try std.testing.expectEqual(@as(?certification.Id, key), root_compared);
    try std.testing.expectEqual(@as(u64, 1), (try service.certifier.?.statistics(a)).holds);
}

test "native_certification. a message between hold and release discards the hold" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var ns = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, true);
    defer expectCleanup(service.close(a));
    const task = try submit(&service, parent, "messaged-held", @as(u32, 1));
    service.certifier.?.probe.replay_allocator = std.testing.failing_allocator;
    try pendingHold(&service, parent, task);
    service.certifier.?.probe.replay_allocator = null;
    const key = try stagedRootKey(a, &ns, task);
    _ = try service.message(a, "message-held", task, 7);
    root_compared = null;
    service.certifier.?.probe.comparing = inspectSealedRoot;
    try finish(&service, parent, task);
    const compared = root_compared orelse return error.MissingSealedRootRequest;
    try std.testing.expect(!contracts.eql(key, compared));
    const remaining = try certification.request_stage.bytes(a, &ns.store, .{ .task = task });
    try std.testing.expectEqual(null, remaining);
    try std.testing.expectEqual(@as(u64, 1), (try service.certifier.?.statistics(a)).holds);
}

test "native_certification. a stale stage before an unstaged turn is deleted uncompared" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var ns = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, true);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const task = try submit(&service, parent, "stale-unheld", @as(u32, 1));
    owner.probe.replay_allocator = std.testing.failing_allocator;
    try pendingHold(&service, parent, task);
    owner.probe.replay_allocator = null;
    var saved = try certification.request_stage.load(a, &ns.store, .{ .task = task }) orelse
        return error.MissingSealedRootRequest;
    defer saved.deinit();
    try ns.store.begin();
    try owner.importFence(saved.value.pair.toPair(), .{});
    try ns.commit("certification.test-stale-unheld");
    try blockedTask(&service, parent, task);
    try std.testing.expect(try certification.request_stage.bytes(a, &ns.store, .{
        .task = task,
    }) != null);
    var parked = try service.task(a, task);
    defer parked.deinit();
    _ = try service.resumeTask(a, "resume-stale-unheld", task, parked.value.revision);
    root_compared = null;
    owner.probe.comparing = inspectSealedRoot;
    try blockedTask(&service, parent, task);
    try std.testing.expectEqual(null, root_compared);
    const remaining = try certification.request_stage.bytes(a, &ns.store, .{ .task = task });
    try std.testing.expectEqual(null, remaining);
    var held = try service.task(a, task);
    defer held.deinit();
    try std.testing.expect(held.value.revision > parked.value.revision + 1);
    try std.testing.expectEqual(@as(u64, 0), (try owner.statistics(a)).holds);
}

const Interruption = enum { staged, agreed };

fn interruptHeldRoot(
    fixture: *FairFixture,
    path: []const u8,
    name: []const u8,
    point: Interruption,
) ![16]u8 {
    const parent = fixture.parent;
    var ns = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const task = try submit(&service, parent, name, @as(u32, 1));
    switch (point) {
        .staged => service.certifier.?.probe.staged = failDrive,
        .agreed => service.certifier.?.probe.agreed = failAgreed,
    }
    try std.testing.expectError(error.InjectedOwnerFailure, finish(&service, parent, task));
    return task;
}

fn failAgreed(_: *certification.Owner, _: certification.Held) anyerror!void {
    return error.InjectedOwnerFailure;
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

test "native_certification. an imported root keeps a private request held" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const archive = try fixture.path("held.par");
    var task: [16]u8 = undefined;
    {
        var ns = try native.Namespace.open(parent, std.testing.io, try fixture.path("source"));
        defer expectCleanup(ns.close());
        var service = try fixture.open(&ns, true);
        defer expectCleanup(service.close(a));
        task = try submit(&service, parent, "export-held-root", @as(u32, 1));
        service.certifier.?.probe.verdict = incompleteComparison;
        try blockedTask(&service, parent, task);
        const raw = (try certification.request_stage.bytes(a, &ns.store, .{ .task = task })).?;
        try std.testing.expect(raw.len > 0);
        _ = try service.exportCheckpoint(a, task, archive);
    }
    var ns = try native.Namespace.open(parent, std.testing.io, try fixture.path("destination"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    _ = try service.importCheckpoint(a, "import-held-root", archive);
    const subject: certification.Subject = .{ .task = task };
    const private = certification.request_stage.load(a, &ns.store, subject);
    try std.testing.expectError(error.PrivateStageUnavailable, private);
    var initial = try service.task(a, task);
    defer initial.deinit();
    try std.testing.expectError(
        error.CustodyNotLocal,
        service.resumeTask(a, "resume-imported-root", task, initial.value.revision),
    );
    try std.testing.expectEqual(.parked, initial.value.schedule);
    try std.testing.expectEqual(null, initial.value.current_occurrence);
    root_compared = null;
    const owner = service.certifier.?;
    owner.probe.comparing = inspectSealedRoot;
    const gate = try owner.gate(subject, null, service.roots.source(), true, null);
    try std.testing.expect(gate == .incomplete);
    try std.testing.expectEqual(null, root_compared);
    try std.testing.expectEqual(@as(u64, 0), (try owner.statistics(a)).holds);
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

test "native_certification. suspect lookup reads only the requested task and optional work" {
    const a = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(a, &fairDeclarations());
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const root: certification.Subject = .{ .task = @splat(0) };
    const zero: certification.Subject = .{ .task = @splat(1), .work = @splat(0) };
    const last: certification.Subject = .{ .task = @splat(255), .work = @splat(255) };
    const maximum: certification.Pair = .{
        .artifact = @splat(255),
        .compiler = @splat(255),
        .code = @splat(255),
    };
    try namespace.store.begin();
    defer namespace.store.rollback();
    for ([_]certification.Subject{ root, zero, last }) |subject| {
        const pair = if (subject.work == null) any_pair else maximum;
        try owner.putExposure(subject, pair, .{
            .task = subject.task,
            .work = subject.work orelse @splat(0),
            .has_work = @intFromBool(subject.work != null),
            .pair = .of(pair),
            .suspect = 1,
        });
    }
    try namespace.commit("certification.test-suspect-lookup");
    const allocator = owner.allocator;
    owner.allocator = std.testing.failing_allocator;
    defer owner.allocator = allocator;
    for ([_]certification.Subject{ root, zero, last }) |subject|
        try std.testing.expect(try owner.suspected(subject));
    try std.testing.expect(!try owner.suspected(.{ .task = root.task, .work = @splat(0) }));
    try std.testing.expect(!try owner.suspected(.{ .task = zero.task }));
    try std.testing.expect(!try owner.suspected(.{ .task = last.task, .work = @splat(254) }));
    try std.testing.expect(!try owner.suspected(.{ .task = @splat(2) }));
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

var cancel_fence: ?*certification.Owner = null;

fn fenceCancelTurn() anyerror!void {
    const owner = cancel_fence orelse return;
    cancel_fence = null;
    const pair = try rewrittenPair(owner.allocator, owner);
    try owner.namespace.store.begin();
    try owner.importFence(pair, .{});
    try owner.namespace.commit("certification.test-fence-cancel");
}

fn heldRootStage(a: std.mem.Allocator, ns: *native.Namespace, task: [16]u8) !?[]u8 {
    return certification.request_stage.bytes(a, &ns.store, .{ .task = task });
}

test "native_certification. a fence before a held root's cancel gate restarts the cancel" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var ns = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, true);
    defer expectCleanup(service.close(a));
    const task = try submit(&service, parent, "fenced-cancel", @as(u32, 1));
    service.certifier.?.probe.replay_allocator = std.testing.failing_allocator;
    try pendingHold(&service, parent, task);
    service.certifier.?.probe.replay_allocator = null;
    try std.testing.expect(try heldRootStage(a, &ns, task) != null);
    _ = try service.requestCancel(a, "cancel-fenced", task, "fenced cancel");
    cancel_fence = service.certifier.?;
    defer cancel_fence = null;
    service.root_drive_probe = fenceCancelTurn;
    defer service.root_drive_probe = null;
    try finish(&service, parent, task);
    try std.testing.expectEqual(null, cancel_fence);
    var done = try service.task(a, task);
    defer done.deinit();
    try std.testing.expect(done.value.cancellation_applied);
    try std.testing.expectEqual(null, try heldRootStage(a, &ns, task));
}

const Store = @FieldType(native.Namespace, "store");

fn failAdvance(_: *Store, transition: []const u8) anyerror!void {
    if (std.mem.eql(u8, transition, "world.advance")) return error.InjectedOwnerFailure;
}

test "native_certification. a cancel turn whose publication fails leaves no held stage" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const path = try fixture.path("state");
    var task: [16]u8 = undefined;
    {
        var ns = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(ns.close());
        var service = try fixture.open(&ns, true);
        defer expectCleanup(service.close(a));
        task = try submit(&service, parent, "failed-cancel", @as(u32, 1));
        service.certifier.?.probe.replay_allocator = std.testing.failing_allocator;
        try pendingHold(&service, parent, task);
        service.certifier.?.probe.replay_allocator = null;
        try std.testing.expect(try heldRootStage(a, &ns, task) != null);
        _ = try service.requestCancel(a, "cancel-failed", task, "failed cancel");
        ns.store.observe_transition = failAdvance;
        try std.testing.expectError(error.InjectedOwnerFailure, finish(&service, parent, task));
    }
    var ns = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(ns.close());
    try std.testing.expectEqual(null, try heldRootStage(a, &ns, task));
    var service = try fixture.open(&ns, true);
    defer expectCleanup(service.close(a));
    var queued = try service.task(a, task);
    defer queued.deinit();
    _ = try service.resumeTask(a, "resume-failed-cancel", task, queued.value.revision);
    try finish(&service, parent, task);
    var done = try service.task(a, task);
    defer done.deinit();
    try std.testing.expect(done.value.cancellation_applied);
    try std.testing.expectEqual(null, try heldRootStage(a, &ns, task));
}

fn blockAgain(
    ns: *native.Namespace,
    a: std.mem.Allocator,
    task: [16]u8,
    comptime reason: []const u8,
) !void {
    var root = try ns.store.decodedTask(a, task);
    defer root.deinit();
    var value = root.value;
    value.blocker = .denied;
    value.schedule = .parked;
    value.revision += 1;
    value.event_high += 1;
    try ns.store.begin();
    try ns.store.putEvent(.{
        .task = task,
        .seq = value.event_high,
        .revision = value.revision,
        .kind = .blocked,
        .data = .{ .bytes = "{\"reason\":\"" ++ reason ++ "\"}" },
    });
    try ns.store.putTask(value, root.value.revision);
    try ns.commit("test.root-blocked-again");
}

test "native_certification. a newer non-certification block keeps a held root from export" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var ns = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, true);
    defer expectCleanup(service.close(a));
    const task = try submit(&service, parent, "reblocked-root", @as(u32, 1));
    service.certifier.?.probe.verdict = incompleteComparison;
    try blockedTask(&service, parent, task);
    try std.testing.expect(try heldRootStage(a, &ns, task) != null);
    try blockAgain(&ns, a, task, "InvalidResultReference");
    const archive = try fixture.path("reblocked.par");
    try std.testing.expectError(
        error.UnsettledOccurrence,
        service.exportCheckpoint(a, task, archive),
    );
}

test "native_certification. a held comparison runs when every program slot is reserved" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("slots"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    _ = try complete(&service, parent, "slot-pair", text("slot-pair"));
    const pair = try rewrittenPair(parent, owner);
    const source = service.roots.source();
    var reserved: usize = 0;
    for (0..certification.program_capacity) |index| {
        var artifact: [32]u8 = @splat(0xee);
        artifact[0] = @intCast(index);
        if (!try owner.register(artifact, source)) break;
        reserved += 1;
        try occupy(&namespace, artifact, source.image.digest, index);
    }
    try std.testing.expect(reserved > 0);
    const unseen: certification.Source = .{
        .prepared = source.prepared,
        .image = .{ .digest = @splat(0xab), .bytes = source.image.bytes },
    };
    try std.testing.expect(!try owner.register(pair.artifact, unseen));
    const key = (try owner.lease());
    const record = try armedRecord(a, owner, source, key);
    const certified: certification.Certified = .{
        .pair = pair,
        .attempt = .{ .key = key, .pair = pair, .record = record },
    };
    const task = try submit(&service, parent, "slot-stage", text("slot-stage"));
    const subject: certification.Subject = .{ .task = task };
    const head: certification.request_stage.Head = .{
        .revision = 0,
        .control = @splat(23),
        .control_revision = 1,
    };
    const missing = try owner.gate(subject, certified, unseen, true, head);
    try std.testing.expect(missing == .incomplete);
    try certification.request_stage.save(owner, subject, .{
        .revision = head.revision,
        .control = head.control,
        .control_revision = head.control_revision,
    }, unseen, .{
        .checkpoint = "cut",
        .outcome = &.{},
        .certified = certified,
    }, null);
    owner.probe.comparing = changeProvisionalRecord;
    const gated = try owner.gate(subject, certified, unseen, true, head);
    owner.probe.comparing = null;
    try std.testing.expect(gated == .release);
    const changed = try owner.checkRelease(
        subject,
        certified,
        true,
        gated.release,
        unseen.image.digest,
        head,
    );
    try std.testing.expect(changed == .incomplete);
    record[0] ^= 0xff;
    try std.testing.expectEqual(key, gated.release.?.key);
    try checkStageChanges(owner, subject, certified, unseen, head, gated.release.?);
}

fn changeProvisionalRecord(
    _: *certification.Owner,
    _: certification.Subject,
    candidate: certification.Certified,
) anyerror!void {
    candidate.attempt.?.record[0] ^= 0xff;
}

fn checkStageChanges(
    owner: *certification.Owner,
    subject: certification.Subject,
    candidate: certification.Certified,
    source: certification.Source,
    head: certification.request_stage.Head,
    agreed: certification.Held,
) !void {
    const ns = owner.namespace;
    const store = &ns.store;
    const raw = (try certification.request_stage.bytes(owner.allocator, store, subject)).?;
    defer owner.allocator.free(raw);
    try store.begin();
    defer store.rollback();
    try certification.request_stage.consume(store, subject);
    const consumed = try owner.checkRelease(
        subject,
        candidate,
        true,
        agreed,
        source.image.digest,
        head,
    );
    try std.testing.expect(consumed == .incomplete);
    try ns.commit("test.remove-stage");
    try store.begin();
    try store.putCertification(@backingInt(certification.Kind.request_stage), &subject.task, raw);
    const provisional = try owner.gate(subject, candidate, source, true, head);
    try std.testing.expect(provisional == .incomplete);
    try ns.commit("test.restore-stage");
    var other = head;
    other.revision += 1;
    const stale = try owner.gate(subject, candidate, source, true, other);
    try std.testing.expect(stale == .incomplete);
    var resumed = head;
    resumed.control_revision = head.control_revision.? + 1;
    const superseded = try owner.gate(subject, candidate, source, true, resumed);
    try std.testing.expect(superseded == .incomplete);
}

const omitted_subject: certification.Subject = .{ .task = @splat(47), .work = @splat(92) };

fn pinnedOrigin(service: anytype, guest: *evaluator.Program, refusal: bool) !void {
    const a = std.testing.allocator;
    const owner = service.certifier.?;
    owner.hold = true;
    try pinProgramSlots(service);
    const input = try contracts.encodeOwned(Types.Input, a, text("pinned"));
    defer a.free(input);
    const driver = try evaluator.Driver.start(
        a,
        guest,
        .{ .initial_args = input },
        service.execution(omitted_subject, 1),
    );
    defer expectCleanup(driver.destroy());
    errdefer if (driver.live()) expectCleanup(driver.discard());
    const publication = try driver.drive(a, .none, 256);
    defer a.free(publication.outcome);
    const used = publication.certified orelse return error.MissingPair;
    const attempt = used.attempt orelse return error.MissingAttempt;
    const source = try driver.source();
    const artifact = used.pair.artifact;
    try std.testing.expect(!try owner.register(artifact, source));
    const ns = service.namespace;
    defer ns.store.rollback();
    if (refusal) {
        const settling = driver.settling().?;
        const rejected = driver.rejected(used) orelse return error.ExpectedRefusal;
        defer settling.free(rejected);
        const origin = try owner.registerSettlement(rejected, source) orelse
            return error.MissingOrigin;
        defer origin.deinit();
        try driver.discard();
        try ns.store.begin();
        try origin.bind(owner);
        try owner.settleIn(omitted_subject, 1, rejected, settling.image);
        try ns.commit("test.pinned-refusal");
    } else {
        try ns.store.begin();
        try owner.settle(omitted_subject, 1, used, source, null);
        try ns.commit("test.pinned-publication");
        try driver.discard();
    }
    const job = try jobRow(owner, attempt.key) orelse return error.MissingJob;
    try std.testing.expectEqual(refusal, job.outcome == .refusal);
    const stored = try owner.storedOrigin(a, artifact, job.image) orelse return error.LostOrigin;
    defer a.free(stored.image);
    defer a.free(stored.runtime);
    try std.testing.expectEqual(source.image.bytes, stored.image.len);
    try std.testing.expectEqual(artifact, native.testing.digest(stored.runtime));
}

fn pinnedRefusal(service: anytype, guest: *evaluator.Program) !void {
    try pinnedOrigin(service, guest, true);
}

fn pinnedPublication(service: anytype, guest: *evaluator.Program) !void {
    try pinnedOrigin(service, guest, false);
}

test "native_certification. held captures retain their origin when program slots are full" {
    try withGuestProgram(pinnedRefusal);
    try withGuestProgram(pinnedPublication);
}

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

fn skippedSplit(service: anytype, guest: *evaluator.Program) !void {
    try splitTurn(service, guest, false);
}

test "native_certification. a split probation turn keeps its original omission at the cut" {
    try withGuestProgram(omittedSplit);
}

test "native_certification. a split adaptive turn cannot select after funding arrives" {
    try withGuestProgram(skippedSplit);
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

fn omittedRefusal(service: anytype, guest: *evaluator.Program) !void {
    const a = std.testing.allocator;
    try pinProgramSlots(service);
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("refusal"));
    defer a.free(input);
    const driver = try evaluator.Driver.start(
        a,
        guest,
        .{ .initial_args = input },
        service.execution(omitted_subject, 1),
    );
    defer expectCleanup(driver.destroy());
    defer expectCleanup(driver.discard());
    switch (try driver.publish(a, .{ .reply = "unsolicited" }, 0)) {
        .published => |publication| {
            a.free(publication.outcome);
            return error.ExpectedSemanticRefusal;
        },
        .refused => |refused| {
            const settlement = refused.settlement orelse return error.MissingSettlement;
            if (settlement == .captured) {
                driver.settling().?.free(settlement);
                return error.UnexpectedCapture;
            }
            try std.testing.expectEqual(error.InvalidState, refused.cause());
            try std.testing.expect(!certification.retryable(refused.cause()));
            try std.testing.expect(refused.settles());
            try std.testing.expectEqual(.no_program_slot, settlement.missing.reason);
            const owner = service.certifier.?;
            try settleRefusal(owner, omitted_subject, 1, settlement, try driver.source());
        },
    }
    try freeProgramSlots(service, a);
    for (0..certification.probation) |i|
        try std.testing.expect(try publishUnderPressure(service, guest, i + 1, true));
    try std.testing.expectEqual(certification.probation, try drain(service));
    const owner = service.certifier.?;
    const pair = try rewrittenPair(a, owner);
    const state = try owner.pairState(pair);
    try std.testing.expectEqual(certification.probation, state.agreements);
    try std.testing.expectEqual(1, state.first32_refusals);
    try std.testing.expectEqual(0, state.first32_refusals_compared);
    try std.testing.expectEqual(1, state.omitted_refusals);
    try std.testing.expectEqual(33, state.ordinal);
    const kind = @backingInt(certification.Kind.overflow);
    const id = certification.Overflow.id(.of(pair), 1);
    const raw = try service.namespace.store.certification(a, kind, &id) orelse
        return error.MissingOmission;
    defer a.free(raw);
    const row = std.mem.bytesToValue(certification.Overflow, raw);
    try std.testing.expectEqual(.no_program_slot, row.boundary);
    try std.testing.expectEqual(.refusal, row.outcome);
    try std.testing.expectEqual(.probation, row.obligation);
    try std.testing.expectEqual(omitted_subject.task, row.task);
    try std.testing.expectEqual(omitted_subject.work.?, row.work);
    try std.testing.expectEqual(1, row.revision);
    try std.testing.expectEqual(0, row.bytes);
    try std.testing.expect(row.key.empty());
}

test "native_certification. an unarmed probation refusal keeps its ordinal and omission" {
    try withGuestProgram(omittedRefusal);
}

fn omittedSplitRefusal(service: anytype, guest: *evaluator.Program) !void {
    const a = std.testing.allocator;
    try pinProgramSlots(service);
    const input = try protean.contracts.encodeOwned(Types.Input, a, text("split-refusal"));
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
    try freeProgramSlots(service, a);
    try std.testing.expect(try (try driver.pumpCut(std.math.maxInt(u64))).value(driver));
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .publish, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    switch (try driver.publish(a, .none, 0)) {
        .published => |publication| {
            a.free(publication.outcome);
            return error.ExpectedSemanticRefusal;
        },
        .refused => |refused| {
            const settlement = refused.settlement orelse return error.MissingSettlement;
            if (settlement == .captured) {
                driver.settling().?.free(settlement);
                return error.UnexpectedCapture;
            }
            try std.testing.expectEqual(error.InvalidInput, refused.cause());
            try std.testing.expect(refused.settles());
            try std.testing.expectEqual(.no_program_slot, settlement.missing.reason);
            const owner = service.certifier.?;
            try settleRefusal(owner, omitted_subject, 1, settlement, try driver.source());
        },
    }
    const owner = service.certifier.?;
    const pair = try rewrittenPair(a, owner);
    const state = try owner.pairState(pair);
    try std.testing.expectEqual(1, state.ordinal);
    try std.testing.expectEqual(1, state.refusals);
    try std.testing.expectEqual(1, state.omitted_refusals);
    try std.testing.expectEqual(0, state.selected);
}

test "native_certification. a split unarmed probation refusal keeps its ordinal and omission" {
    try withGuestProgram(omittedSplitRefusal);
}

fn pinVacantSlots(service: anytype) !void {
    const owner = service.certifier.?;
    const source = service.roots.source();
    for (0..certification.program_capacity) |index| {
        var artifact: [32]u8 = @splat(0xee);
        artifact[0] = @intCast(index);
        if (!try owner.register(artifact, source)) return;
        try occupy(service.namespace, artifact, source.image.digest, index);
    }
    return error.SlotsNeverFilled;
}

fn refusedWorkTurn(pinned: bool) !void {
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
    const started = try startWorkspace(&service, &owned, scratch);
    try advanceListWork(&service, scratch, started);
    const before = try service.workspaceWork(scratch, started.task, started.work);
    if (pinned) {
        _ = try drain(&service);
        try pinVacantSlots(&service);
    }
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .times = 1 };
    _ = service.workspacePump(scratch, "refused", started.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, started.work),
            .execution_revision = before.value.execution_revision,
            .control_revision = before.value.control_revision,
        },
    }) catch |err| if (err != error.PublicationRefused) return err;
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const revision = before.value.execution_revision + 1;
    var refusals: usize = 0;
    if (pinned) {
        const kind = @backingInt(certification.Kind.overflow);
        for (try namespace.store.certifications(scratch, kind)) |raw| {
            const row = std.mem.bytesToValue(certification.Overflow, raw);
            if (row.outcome != .refusal or !contracts.eql(row.work, started.work)) continue;
            try std.testing.expectEqual(.no_program_slot, row.boundary);
            try std.testing.expectEqual(revision, row.revision);
            refusals += 1;
        }
    } else for (try service.certifier.?.jobs(scratch)) |job| {
        if (job.outcome != .refusal or !contracts.eql(job.work, started.work)) continue;
        try std.testing.expectEqual(revision, job.revision);
        refusals += 1;
    }
    try std.testing.expectEqual(1, refusals);
}

test "native_certification. a refused work turn's job carries the turn's revision" {
    try refusedWorkTurn(false);
}

test "native_certification. a dropped work refusal's omission carries the turn's revision" {
    try refusedWorkTurn(true);
}

fn capacityWorkTurn(pinned: bool) !void {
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
    const started = try startWorkspace(&service, &owned, scratch);
    try advanceListWork(&service, scratch, started);
    const before = try service.workspaceWork(scratch, started.task, started.work);
    if (pinned) {
        _ = try drain(&service);
        try pinVacantSlots(&service);
    }
    const times: u32 = if (pinned) 1 else 2;
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.Capacity, .times = times };
    _ = service.workspacePump(scratch, "capacity", started.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, started.work),
            .execution_revision = before.value.execution_revision,
            .control_revision = before.value.control_revision,
        },
    }) catch |err| if (err != error.PublicationRefused) return err;
    try std.testing.expectEqual(times, evaluator.kosmos_refusals.fired);
    const blocked = (try service.workspaceWork(scratch, started.task, started.work)).value;
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try std.testing.expectEqual(.deterministic, blocked.cut.?.class.?);
    const kind = @backingInt(certification.Kind.overflow);
    var refusals: usize = 0;
    for (try namespace.store.certifications(scratch, kind)) |raw| {
        const row = std.mem.bytesToValue(certification.Overflow, raw);
        if (row.outcome != .refusal or !contracts.eql(row.work, started.work)) continue;
        try std.testing.expectEqual(before.value.execution_revision + 1, row.revision);
        if (pinned) {
            try std.testing.expectEqual(.no_program_slot, row.boundary);
            try std.testing.expect(row.key.empty());
            try std.testing.expectEqual(0, row.bytes);
        } else {
            try std.testing.expectEqual(.evidence_unavailable, row.boundary);
            try std.testing.expect(!row.key.empty());
            try std.testing.expect(row.bytes > 0);
        }
        refusals += 1;
    }
    try std.testing.expectEqual(1, refusals);
}

test "native_certification. a Capacity refusal of a work turn keeps the dropped key and bytes" {
    try capacityWorkTurn(false);
}

test "native_certification. an unarmed work turn refused with Capacity takes an ordinal" {
    try capacityWorkTurn(true);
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

fn readvance(service: *OwnerService, scratch: std.mem.Allocator, parked: Parked) !void {
    const current = (try service.workspaceWork(scratch, parked.task, parked.work)).value;
    _ = try service.workspaceControl(
        scratch,
        "readvance",
        parked.task,
        parked.work,
        current.execution_revision,
        current.control_revision,
        .advance,
    );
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

fn expectBlockedRevision(service: *OwnerService, a: std.mem.Allocator, task: [16]u8) !void {
    const current = try service.task(a, task);
    var query = try service.namespace.store.database.prepare(
        "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body " ++
            "WHERE e.task=? ORDER BY e.seq DESC LIMIT 2",
        &.{.{ .blob = &task }},
    );
    defer query.deinit();
    for (0..2) |index| {
        try std.testing.expectEqual(.row, try query.step());
        var event = try contracts.decodeOwned(native.testing.state.Event, a, try query.bytes(0));
        defer event.deinit();
        try std.testing.expectEqual(current.value.revision, event.value.revision);
        try std.testing.expectEqual(current.value.event_high - index, event.value.seq);
        if (index == 1) try std.testing.expectEqual(.blocked, event.value.kind);
    }
}

test "native_certification. a refused parked work turn's settled key leaves the work row" {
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
    const owner = service.certifier.?;
    const key = parked.attempt.key;
    const prior = try owner.pairState(attemptPair(parked.attempt));
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .times = 1 };
    for (0..64) |_| {
        if (evaluator.kosmos_refusals.fired != 0) break;
        try pumpWork(&service, scratch, try parkedWork(&service, scratch, parked));
    } else return error.TurnNotRefused;
    var refused = (try service.workspaceWork(scratch, parked.task, parked.work)).value;
    try std.testing.expectEqual(.publication_refused, refused.blocker.?);
    try expectBlockedRevision(&service, scratch, parked.task);
    if (refused.outer_operation) |turn| if (turn.attempt) |kept|
        try std.testing.expect(!contracts.eql(kept.key, key));
    refused.cut.?.premises = @splat(0);
    try namespace.store.begin();
    const Work = native.workspace.Work;
    try namespace.store.putTurnRecord(Work, "workspace_work", refused.id, refused.task, refused);
    try namespace.commit("test.refusal-premises");
    try readvance(&service, scratch, parked);
    for (0..64) |_| {
        const current = (try service.workspaceWork(scratch, parked.task, parked.work)).value;
        if (current.execution_revision != refused.execution_revision) break;
        try pumpWork(&service, scratch, current);
    } else return error.TurnNotSettled;
    var settled: usize = 0;
    for (try owner.jobs(scratch)) |job| if (contracts.eql(job.key, key)) {
        try std.testing.expectEqual(.refusal, job.outcome);
        try std.testing.expectEqual(prior.ordinal + 1, job.ordinal);
        settled += 1;
    };
    try std.testing.expectEqual(1, settled);
    const after = try owner.pairState(attemptPair(parked.attempt));
    try std.testing.expectEqual(prior.ordinal + 2, after.ordinal);
}

test "native_certification. a refused work's turn cancelled after its pair's fence reruns" {
    try refusedParkedControl(true, .{ .cancel = .{ .bytes = "stop" } }, true);
}

test "native_certification. a refused work's turn cancelled without a fence is abandoned" {
    try refusedParkedControl(false, .{ .cancel = .{ .bytes = "stop" } }, false);
}

test "native_certification. a refused work's turn advanced after its pair's fence reruns" {
    try refusedParkedControl(true, .advance, true);
}

fn refusedParkedControl(fenced: bool, command: native.workspace.Command, reruns: bool) !void {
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
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .times = 1 };
    for (0..64) |_| {
        if (evaluator.kosmos_refusals.fired != 0) break;
        try pumpWork(&service, scratch, try parkedWork(&service, scratch, parked));
    } else return error.TurnNotRefused;
    try controlRefusedWork(&service, &owned, scratch, parked, fenced, command, reruns);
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

test "native_certification. a work turn deferred at its gate keeps its parked attempt" {
    try checkDeferredWork(false);
}

test "native_certification. T-m6 a deferred work turn keeps its previous refusal" {
    try checkDeferredWork(true);
}

fn checkDeferredWork(refuse_first: bool) !void {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    const path = try deferAndSettle(&owned, scratch, refuse_first);
    const target = try std.fmt.allocPrint(scratch, "{s}.destination", .{owned.path});
    var destination = try native.Namespace.open(parent, std.testing.io, target);
    defer expectCleanup(destination.close());
    var imported = try owned.service(&destination);
    defer expectCleanup(imported.close(parent));
    _ = try imported.importCheckpoint(scratch, "import-deferred", path);
}

fn deferAndSettle(owned: *Owned, scratch: std.mem.Allocator, refuse_first: bool) ![]const u8 {
    const parent = owned.parent;
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const parked = try parkWorkspaceTurn(&service, owned);
    if (refuse_first) {
        evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .pump, .times = 1 };
        defer evaluator.kosmos_refusals = .{};
        try pumpWork(&service, scratch, try parkedWork(&service, scratch, parked));
        try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    }
    service.certifier.?.probe.releasing = exhaustRelease;
    defer service.certifier.?.probe.releasing = null;
    release_failures = 1;
    defer release_failures = 0;
    const before = for (0..64) |_| {
        const current = try parkedWork(&service, scratch, parked);
        try pumpWork(&service, scratch, current);
        if (release_failures == 0) break current;
    } else return error.TurnNotDeferred;
    const deferred = (try service.workspaceWork(scratch, parked.task, parked.work)).value;
    try std.testing.expectEqual(.certification_deferred, deferred.blocker.?);
    if (refuse_first) {
        try std.testing.expectEqual(.transient, before.cut.?.class.?);
        try std.testing.expect(contracts.eql(before.cut, deferred.cut));
    }
    const kept = deferred.outer_operation.?.attempt.?;
    try std.testing.expect(contracts.eql(kept.key, parked.attempt.key));
    try settleParkedTurn(&service, parked);
    const path = try std.fmt.allocPrint(scratch, "{s}.bundle", .{owned.path});
    _ = try service.exportCheckpoint(scratch, parked.task, path);
    return path;
}

fn refusedStart(undecodable: bool) !void {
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
    const task = (try service.submit(scratch, "parent", .{ 25, 5 })).receipt.task;
    _ = try drain(&service);
    var diagnostic: native.program_construction.Diagnostic = .{};
    const document = try listDocument(&owned, scratch);
    const program = try service.workspaceBuild(scratch, "build", task, document, &diagnostic);
    const input = try listInput(scratch, 32);
    defer evaluator.outcomes = .{};
    defer evaluator.refusals = .{};
    if (undecodable)
        evaluator.outcomes = .{ .kind = .undecodable, .times = 1 }
    else
        evaluator.refusals = .{ .cause = .producer, .times = 1 };
    const workspace = program.receipt.workspace.?;
    if (service.workspaceStart(scratch, "start", task, workspace, input, .{})) |_| {
        return error.StartNotRefused;
    } else |_| {}
    try std.testing.expectEqual(1, evaluator.outcomes.fired + evaluator.refusals.fired);
    var refusals: usize = 0;
    for (try service.certifier.?.jobs(scratch)) |job| {
        if (job.outcome != .refusal or !contracts.eql(job.task, task)) continue;
        try std.testing.expectEqual(1, job.has_work);
        refusals += 1;
    }
    try std.testing.expectEqual(1, refusals);
}

test "native_certification. an undecodable work start settles its capture as a refusal" {
    try refusedStart(true);
}

test "native_certification. a work start of another producer settles its capture as a refusal" {
    try refusedStart(false);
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

test "native_certification. a held request with a mismatched comparison is never released" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const task = try submit(&service, parent, "mismatch", @as(u32, 1));
    owner.probe.verdict = mismatched;
    try blockedTask(&service, parent, task);
    const pair = try rewrittenPair(parent, owner);
    try std.testing.expect(try Certification.fenced(owner.host, pair));
    const value = try owner.statistics(parent);
    try std.testing.expectEqual(@as(u64, 1), value.fenced);
    try std.testing.expectEqual(@as(u64, 0), value.holds);
    try std.testing.expect(try owner.suspected(.{ .task = task }));
    try std.testing.expect(!namespace.store.fenced);
    owner.probe.verdict = null;
    const fresh = try complete(&service, parent, "after-held-rejection", @as(u32, 1));
    try std.testing.expect(!contracts.eql(fresh, task));
    var successor = try service.task(parent, fresh);
    defer successor.deinit();
    try std.testing.expectEqual(.completed, successor.value.outcome_kind);
}

fn breakEncoding(record: []u8) void {
    record[0] ^= 0xff;
}

test "native_certification. a held request with undecodable evidence stays held without a fence" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const task = try submit(&service, parent, "undecodable", @as(u32, 1));
    owner.probe.tamper = breakEncoding;
    defer owner.probe.tamper = null;
    try blockedTask(&service, parent, task);
    const pair = try rewrittenPair(parent, owner);
    try std.testing.expect(!try Certification.fenced(owner.host, pair));
    try std.testing.expect(!namespace.store.fenced);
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

test "native_certification. a held base-turn mismatch keeps its witness and the request private" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const task = try submit(&service, parent, "base-turn", @as(u32, 1));
    owner.probe.verdict = baseTurn;
    defer owner.probe.verdict = null;
    try blockedTask(&service, parent, task);
    const pair = try rewrittenPair(parent, owner);
    try std.testing.expect(!try Certification.fenced(owner.host, pair));
    const value = try owner.statistics(parent);
    try std.testing.expectEqual(@as(u64, 0), value.fenced);
    try std.testing.expectEqual(@as(u64, 0), value.holds);
    try std.testing.expect(!try owner.suspected(.{ .task = task }));
    var staged = try certification.request_stage.load(parent, &namespace.store, .{
        .task = task,
    }) orelse return error.MissingStagedEvidence;
    defer staged.deinit();
    const key = staged.value.key orelse return error.MissingStagedEvidence;
    const row = try owner.unpaired(task, key) orelse return error.MissingWitness;
    try std.testing.expectEqual(key.issuer, row.witness.issuer);
    try std.testing.expectEqual(key.sequence, row.witness.sequence);
    try std.testing.expectEqual(certification.Code.of(pair), row.pair);
    try std.testing.expect(!namespace.store.fenced);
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

fn sha256(bytes: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}

fn forgetOrigins(namespace: *native.Namespace) !void {
    const store = &namespace.store;
    try store.begin();
    defer store.rollback();
    try store.database.run(
        "DELETE FROM certification WHERE kind=?",
        &.{.{ .integer = @backingInt(certification.Kind.origin) }},
    );
    try namespace.commit("certification.test-forget-origins");
}

fn stageFirstHold(service: anytype, parent: std.mem.Allocator, task: [16]u8) !void {
    for (0..16) |_| {
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        _ = service.pump(frame.allocator()) catch |err| {
            if (err == error.InjectedOwnerFailure) return;
            return err;
        };
        var value = try service.task(frame.allocator(), task);
        defer value.deinit();
        if (value.value.terminal()) return error.UnheldRequest;
    }
    return error.UnheldRequest;
}

test "native_certification. a first hold killed after staging releases once after reopen" {
    firstHold() catch |err| {
        std.debug.print("first hold failed: {s}\n", .{@errorName(err)});
        return err;
    };
}

fn firstHold() !void {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const path = try fixture.path("state");
    const staged = staged: {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, true);
        defer expectCleanup(service.close(a));
        const owner = service.certifier.?;
        const task = try submit(&service, parent, "first-hold", @as(u32, 1));
        const queued = (try owner.jobs(a)).len;
        try forgetOrigins(&namespace);
        owner.probe.staged = failDrive;
        try stageFirstHold(&service, parent, task);
        try std.testing.expectEqual(queued, (try owner.jobs(a)).len);
        var saved = try certification.request_stage.load(a, &namespace.store, .{
            .task = task,
        }) orelse return error.MissingStagedEvidence;
        defer saved.deinit();
        try std.testing.expect(saved.value.key != null);
        break :staged .{ .task = task, .pair = saved.value.pair, .image = saved.value.image };
    };
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const stored = try owner.storedOrigin(a, staged.pair.artifact, staged.image) orelse
        return error.MissingOrigin;
    try std.testing.expectEqualSlices(
        u8,
        &staged.pair.artifact,
        &sha256(stored.runtime),
    );
    try std.testing.expectEqualSlices(u8, &staged.image, &sha256(stored.image));
    var parked = try service.task(a, staged.task);
    defer parked.deinit();
    _ = try service.resumeTask(a, "resume-first-hold", staged.task, parked.value.revision);
    try finish(&service, parent, staged.task);
    const released = try owner.statistics(parent);
    try std.testing.expectEqual(@as(u64, 1), released.holds);
    try std.testing.expectEqual(@as(u64, 0), released.fenced);
    const staging = @backingInt(certification.Kind.request_stage);
    const stages = try namespace.store.certifications(a, staging);
    try std.testing.expectEqual(@as(usize, 0), stages.len);
    var done = try service.task(a, staged.task);
    defer done.deinit();
    try std.testing.expectEqual(.completed, done.value.outcome_kind);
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

test "native_certification. a suspect start holds its request without replay and base releases" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const task = try submit(&service, parent, "suspect", @as(u32, 1));
    const pair = try rewrittenPair(parent, owner);
    try namespace.store.begin();
    try owner.importFence(pair, .{});
    try namespace.commit("certification.test-fence");
    try blockedTask(&service, parent, task);
    _ = try complete(&service, parent, "clean", @as(u32, 1));
    const value = try owner.statistics(parent);
    try std.testing.expectEqual(@as(u64, 0), value.holds);
    try std.testing.expectEqual(@as(u64, 0), value.replay_nanoseconds);
    try std.testing.expectEqual(@as(u64, 1), value.publications);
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

test "native_certification. a refused cleanup retains its control after losing a fenced capsule" {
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
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const started = try startCleanup(&service, a, task);
    const parked = try parkStartedWorkspaceTurn(&service, a, started);
    const work = (try service.workspaceWork(a, task, started.work)).value;
    try std.testing.expect(work.cancellation_applied and work.current_occurrence == null);
    try namespace.store.begin();
    try service.certifier.?.importFence(attemptPair(parked.attempt), .{});
    try namespace.commit("certification.test-fence");
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .pump, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    _ = try service.workspaceControl(
        a,
        "repeat",
        task,
        started.work,
        work.execution_revision,
        work.control_revision,
        .{ .cancel = .{ .bytes = "again" } },
    );
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const after = (try service.workspaceWork(a, task, started.work)).value;
    try std.testing.expectEqual(null, after.outer_operation);
    try std.testing.expectEqual(.deterministic, after.cut.?.class.?);
    try std.testing.expect(!after.cut.?.cancel);
    try service.validateWorkspace(a, task);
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

fn queuedPairs(a: std.mem.Allocator, owner: *certification.Owner) !usize {
    const queued = try owner.jobs(a);
    var distinct: std.AutoArrayHashMapUnmanaged(certification.Code, void) = .empty;
    for (queued) |job| try distinct.put(a, job.pair, {});
    return distinct.count();
}

test "native_certification. a mismatch for a parked work writes one fence and marks it suspect" {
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
    const owner = service.certifier.?;
    const task = (try service.submit(scratch, "parent", .{ 25, 5 })).receipt.task;
    _ = try drain(&service);
    const started = try startListWorkspace(&service, &owned.builder, scratch, task);
    try advanceListWork(&service, scratch, started);
    const before = try service.workspaceWork(scratch, task, started.work);
    _ = try service.workspacePump(scratch, "bounded", task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, started.work),
            .execution_revision = before.value.execution_revision,
            .control_revision = before.value.control_revision,
        },
        .base_quantum = 1,
    });
    const parked = try service.workspaceWork(scratch, task, started.work);
    try std.testing.expect(parked.value.outer_operation != null);
    const pairs = try queuedPairs(scratch, owner);
    try std.testing.expect(pairs > 0);
    owner.probe.verdict = mismatched;
    defer owner.probe.verdict = null;
    try std.testing.expect(try drain(&service) > 0);
    const fenced = try owner.fences(scratch);
    try std.testing.expectEqual(pairs, fenced.len);
    for (fenced) |value| {
        try std.testing.expect(value.witness.sequence != 0);
        try std.testing.expect(try Certification.fenced(owner.host, value.pair.toPair()));
    }
    try std.testing.expect(try owner.suspected(.{ .task = task, .work = started.work }));
}

fn settleParkedTurn(service: *OwnerService, parked: Parked) !void {
    const owner = service.certifier.?;
    const pair: certification.Pair = .{
        .artifact = parked.attempt.artifact,
        .compiler = parked.attempt.compiler,
        .code = parked.attempt.code,
    };
    const prior = try owner.pairState(pair);
    const issued = owner.namespace.attempt_keys.issued;
    var arena = std.heap.ArenaAllocator.init(owner.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    for (0..64) |round| {
        const current = try service.workspaceWork(scratch, parked.task, parked.work);
        if (current.value.outer_operation == null) break;
        const operation = try std.fmt.allocPrint(scratch, "resume-{d}", .{round});
        _ = try service.workspacePump(scratch, operation, parked.task, .{
            .expected = .{
                .work = try workspace_support.workspaceRef(scratch, .work, parked.work),
                .execution_revision = current.value.execution_revision,
                .control_revision = current.value.control_revision,
            },
        });
    } else return error.TurnNotSettled;
    const published = try owner.pairState(pair);
    try std.testing.expectEqual(prior.ordinal + 1, published.ordinal);
    try std.testing.expectEqual(prior.publications + 1, published.publications);
    try std.testing.expectEqual(prior.agreements, published.agreements);
    try std.testing.expectEqual(@as(u64, 1), try drain(service));
    const after = try owner.pairState(pair);
    try std.testing.expectEqual(prior.agreements + 1, after.agreements);
    try std.testing.expectEqual(prior.incomplete, after.incomplete);
    try std.testing.expectEqual(@as(u64, 0), after.fenced);
    try std.testing.expectEqual(issued, owner.namespace.attempt_keys.issued);
}

test "native_certification. a parked workspace turn settles its kept attempt once after eviction" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    const parked = parked: {
        var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
        defer expectCleanup(namespace.close());
        var service = try owned.service(&namespace);
        defer expectCleanup(service.close(parent));
        break :parked try parkWorkspaceTurn(&service, &owned);
    };
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    try settleParkedTurn(&service, parked);
}

test "native_certification. a live workspace turn stays armed after its open attempt is parked" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    try settleParkedTurn(&service, try parkWorkspaceTurn(&service, &owned));
}

fn workspaceJobs(owner: *certification.Owner) !u64 {
    const queued = try owner.jobs(std.testing.allocator);
    defer std.testing.allocator.free(queued);
    var count: u64 = 0;
    for (queued) |job| count += job.has_work;
    return count;
}

test "native_certification. a workspace job resumes after restart before its program runs again" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    const queued = queued: {
        var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
        defer expectCleanup(namespace.close());
        var service = try owned.service(&namespace);
        defer expectCleanup(service.close(parent));
        var arena = std.heap.ArenaAllocator.init(parent);
        defer arena.deinit();
        _ = try startWorkspace(&service, &owned, arena.allocator());
        break :queued try workspaceJobs(service.certifier.?);
    };
    try std.testing.expect(queued > 0);
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    try std.testing.expectEqual(queued, try workspaceJobs(owner));
    _ = try drain(&service);
    try std.testing.expectEqual(@as(u64, 0), try workspaceJobs(owner));
    const drained = try owner.statistics(parent);
    try std.testing.expectEqual(@as(u64, 0), drained.pending + drained.interrupted);
    try std.testing.expectEqual(@as(u64, 0), drained.incomplete);
    try std.testing.expectEqual(drained.publications, drained.agreements);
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

test "native_certification. operator rates include the full charge for an overrun" {
    const limit = std.math.maxInt(u64);
    const stats = try aggregateRates(1, 0, 0, limit, limit, limit);
    try std.testing.expectEqual(limit, stats.adaptive_spent_nanoseconds);
    try std.testing.expectEqual(200, stats.adaptive_rate_permille);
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

test "native_certification. the operator report carries coverage, holds, backlog and rights" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("report"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    var frame = std.heap.ArenaAllocator.init(parent);
    defer frame.deinit();
    const a = frame.allocator();
    try warm(&service, parent, certification.probation);
    const queued = try pingReport(&service, &fixture, a);
    try std.testing.expectEqualStrings("32", try reported(queued, "first32_publications"));
    const age = try reported(queued, "oldest_pending_age_nanoseconds");
    try std.testing.expect(!std.mem.eql(u8, "0", age));
    const high_water = try reported(queued, "evidence_high_water_bytes");
    try std.testing.expect(!std.mem.eql(u8, "0", high_water));
    try std.testing.expectEqualStrings(high_water, try reported(queued, "evidence_retained_bytes"));
    _ = try drain(&service);
    const drained = try pingReport(&service, &fixture, a);
    const compared = try reported(drained, "first32_publications_compared");
    try std.testing.expectEqualStrings("32", compared);
    const settled_age = try reported(drained, "oldest_pending_age_nanoseconds");
    try std.testing.expectEqualStrings("0", settled_age);
    try std.testing.expectEqualStrings("0", try reported(drained, "evidence_retained_bytes"));
    const kept = try reported(drained, "evidence_high_water_bytes");
    try std.testing.expectEqualStrings(high_water, kept);
    const share = try std.fmt.parseInt(u64, try reported(drained, "t_share_permille"), 10);
    try std.testing.expect(share > 0 and share <= 1000);
    for ([_][]const u8{
        "first32_refusals",    "first32_refusals_compared", "hold_wall_nanoseconds",
        "base_publications",   "adaptive_rate_permille",    "escrowed_rights",
        "overrun_nanoseconds", "adaptive_opportunities",
    }) |name| _ = try reported(drained, name);
    const pair = try rewrittenPair(parent, owner);
    const estimate = (try owner.pairState(pair)).estimate;
    owner.frozen = std.time.ns_per_s;
    const first = try owner.adaptive(adaptive_subject, pair, estimate, owner.now());
    try std.testing.expectEqual(null, first);
    _ = (try reselect(owner, adaptive_subject, pair, estimate)).?;
    const selected = try pingReport(&service, &fixture, a);
    try std.testing.expectEqualStrings("1", try reported(selected, "unreconciled_selections"));
    try std.testing.expectEqualStrings("1", try reported(selected, "adaptive_selections"));
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{d}", .{estimate}),
        try reported(selected, "unreconciled_reserved_nanoseconds"),
    );
    const earned = try reported(selected, "adaptive_earned_nanoseconds");
    try std.testing.expect(!std.mem.eql(u8, "0", earned));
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

test "a fence committed by import, then the fenced pair is armed or reopened" {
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
    const owner = service.certifier.?;
    const prepared = service.roots.source().prepared;
    const pair = (try Certification.planned(service.recordingHost(), prepared)) orelse
        return error.MissingPair;
    try namespace.store.begin();
    try owner.importFence(pair, .{});
    try namespace.commit("certification.test-fence");
    const prior = try owner.pairState(pair);
    try std.testing.expectEqual(
        null,
        try Certification.planned(service.recordingHost(), prepared),
    );
    const execution = service.execution(.{ .task = @splat(11) }, 1);
    try std.testing.expectEqual(null, try drivenPair(&service, &fixture, checkpoint, execution));
    const published = try owner.pairState(pair);
    try std.testing.expectEqual(prior.ordinal, published.ordinal);
    try std.testing.expectEqual(prior.publications, published.publications);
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

fn guardedQuestion(
    service: *OwnerService,
    a: std.mem.Allocator,
    roots: *[1][32]u8,
) !Started {
    selectedPolicy(service, roots);
    const task = (try service.submit(a, "guarded-parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(service, a, task, true);
    const code = try workspace_support.packagedRuntime(service.roots, a);
    roots[0] = native.testing.digest(code);
    const binding = try service.workspaceInstallRoot(a, task, program, code, roots[0]);
    const policy: native.workspace.RunPolicy = .{
        .stop = .terminal,
        .continuation = .owner_scheduled,
    };
    const started = try service.workspaceStart(a, "guarded-start", task, program, &.{}, policy);
    const id = started.receipt.workspace.?;
    const work = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.yielded, work.outcome_kind);
    _ = try service.workspaceGuard(a, "guard", task, .{ .guard = .{
        .expected = .{
            .work = try workspace_support.workspaceRef(a, .work, id),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .realization_revision = work.realization_revision,
        .candidate = try workspace_support.workspaceRef(a, .runtime, binding.digest),
    } });
    return .{ .task = task, .work = id };
}

fn pumpGuarded(
    service: *OwnerService,
    a: std.mem.Allocator,
    started: Started,
    name: []const u8,
    base_quantum: u64,
) !native.workspace.Work {
    const before = (try service.workspaceWork(a, started.task, started.work)).value;
    _ = try service.workspacePump(a, name, started.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(a, .work, started.work),
            .execution_revision = before.execution_revision,
            .control_revision = before.control_revision,
        },
        .base_quantum = base_quantum,
    });
    return (try service.workspaceWork(a, started.task, started.work)).value;
}

fn suspendGuardReference(
    service: *OwnerService,
    a: std.mem.Allocator,
    started: Started,
) !native.workspace.Work {
    for (0..16) |round| {
        const current = (try service.workspaceWork(a, started.task, started.work)).value;
        const guard = current.guard orelse return error.GuardUnavailable;
        if (guard.candidate_segment != null)
            return pumpGuarded(service, a, started, "reference-slice", 1);
        _ = try pumpGuarded(service, a, started, try label(a, "candidate", round), 1048576);
    }
    return error.CandidateSegmentMissing;
}

fn finishFencedReference(
    service: *OwnerService,
    a: std.mem.Allocator,
    started: Started,
    suspended: native.workspace.Work,
) !native.workspace.Work {
    for (0..16) |round| {
        const current = (try service.workspaceWork(a, started.task, started.work)).value;
        if (current.execution_revision != suspended.execution_revision) return current;
        if (current.guard.?.reference_operation == null) return current;
        _ = try pumpGuarded(service, a, started, try label(a, "fenced-reference", round), 65536);
    }
    return error.ReferenceDidNotFinish;
}

const GuardCheck = enum { fence, agreement, mismatch, incomplete };

fn fencedGuardedRequest(phase: *[]const u8, check: GuardCheck) !void {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    var roots: [1][32]u8 = .{@splat(0)};
    phase.* = "guard";
    const started = try guardedQuestion(&service, a, &roots);
    phase.* = "suspended reference";
    const suspended = try suspendGuardReference(&service, a, started);
    const guard = suspended.guard.?;
    const pending = guard.reference_operation orelse return error.ReferenceNotSuspended;
    const attempt = pending.attempt orelse return error.AttemptNotRetained;
    const pair: certification.Pair = .{
        .artifact = attempt.artifact,
        .compiler = attempt.compiler,
        .code = attempt.code,
    };
    if (check != .fence) {
        owner.hold = true;
        if (check == .mismatch) owner.probe.verdict = mismatched;
        if (check == .incomplete) owner.probe.verdict = incompleteComparison;
        const held = try finishFencedReference(&service, a, started, suspended);
        phase.* = "guarded hold";
        if (check == .agreement) {
            try std.testing.expectEqual(suspended.execution_revision + 1, held.execution_revision);
            try std.testing.expect(held.current_occurrence != null);
        } else {
            try std.testing.expectEqual(suspended.execution_revision, held.execution_revision);
            try std.testing.expectEqual(.parked, held.schedule);
            if (check == .mismatch) {
                try std.testing.expectEqual(.certification_mismatch, held.blocker.?);
            } else {
                try std.testing.expectEqual(.certification_incomplete, held.blocker.?);
            }
            try std.testing.expectEqual(guard.revision + 1, held.guard.?.revision);
            try std.testing.expectEqual(null, held.guard.?.reference_operation);
        }
        try std.testing.expect(!namespace.store.fenced);
        phase.* = "held validation";
        return service.validateWorkspace(a, started.task);
    }
    try namespace.store.begin();
    try owner.importFence(pair, .{});
    try namespace.commit("certification.test-guard-fence");
    const prior = try owner.pairState(pair);
    phase.* = "fenced reference";
    const after = try finishFencedReference(&service, a, started, suspended);
    phase.* = "agreement";
    try std.testing.expectEqual(suspended.execution_revision + 1, after.execution_revision);
    try std.testing.expect(after.current_occurrence != null);
    const agreed = after.guard orelse return error.GuardUnavailable;
    try std.testing.expectEqual(.agreed, agreed.disposition);
    try std.testing.expectEqual(guard.agreed_segments + 1, agreed.agreed_segments);
    try std.testing.expect(agreed.candidate_segment == null);
    try std.testing.expect(agreed.pending_control == null);
    try std.testing.expect(agreed.reference_operation == null);
    try std.testing.expectEqual(prior.publications, (try owner.pairState(pair)).publications);
    try std.testing.expect(!namespace.store.fenced);
    phase.* = "validation";
    try service.validateWorkspace(a, started.task);
}

test "native_certification. a fenced guarded request compares its stored segment again" {
    var phase: []const u8 = "setup";
    for (std.enums.values(GuardCheck)) |check| fencedGuardedRequest(&phase, check) catch |err| {
        std.debug.print("fenced guarded request: {s}: {s}\n", .{ phase, @errorName(err) });
        return err;
    };
}

const excess_refusals = 6;
const scheduled_revision: u64 = 7;

fn overflowSchedule(service: *IdentityFixture.Service) ![excess_refusals]certification.Key {
    const owner = service.certifier.?;
    const source = service.roots.source();
    const planned = try owner.host.derive(source.prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(planned));
    const pair = (try Certification.planned(owner.host, planned)).?;
    const limit: usize = certification.refusal_envelope;
    const before = try owner.pairState(pair);
    var keys: [certification.refusal_envelope + excess_refusals]certification.Key = undefined;
    for (keys[0 .. limit + excess_refusals]) |*k| k.* = (try owner.lease());
    for (keys[0 .. limit + excess_refusals], 1..) |key, ordinal| {
        const captured = try std.testing.allocator.alloc(u8, ordinal);
        @memset(captured, 0x3c);
        const subject: certification.Subject = .{ .task = @splat(9), .work = @splat(19) };
        try settleRefusal(owner, subject, scheduled_revision, .{ .captured = .{
            .key = key,
            .pair = pair,
            .record = captured,
        } }, source);
    }
    const state = try owner.pairState(pair);
    try std.testing.expectEqual(limit, state.mandatory);
    try std.testing.expectEqual(before.ordinal + limit + excess_refusals, state.ordinal);
    try std.testing.expectEqual(state.ordinal - before.ordinal, state.refusals);
    try std.testing.expectEqual(excess_refusals, state.overflow);
    try std.testing.expectEqual(before.agreements, state.agreements);
    return keys[limit..][0..excess_refusals].*;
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

fn probationRefusalBatch(comptime count: usize) !void {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("batch"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const source = service.roots.source();
    const prepared = try owner.host.derive(source.prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(prepared));
    const pair = (try Certification.planned(owner.host, prepared)).?;
    const args = try protean.contracts.encodeOwned(Types.Input, a, text("refused"));
    defer a.free(args);
    var keys: [count]certification.Key = undefined;
    for (&keys) |*key| key.* = (try owner.lease());
    for (keys) |key| try capturedRefusal(owner, source, prepared, args, key, pair);
    try namespace.barrier();
    const limit = @min(count, certification.refusal_envelope);
    for (keys[0..limit]) |key| try std.testing.expect(try hasEvidence(owner, key));
    if (count > limit) {
        const id = certification.Overflow.id(.of(pair), limit + 1);
        const raw = (try namespace.store.certification(a, @backingInt(
            certification.Kind.overflow,
        ), &id)).?;
        defer a.free(raw);
        const row = std.mem.bytesToValue(certification.Overflow, raw);
        try std.testing.expectEqual(.probation_refusal_envelope, row.boundary);
        try std.testing.expectEqual(keys[limit], row.key);
    }
    try std.testing.expectEqual(limit, try drain(&service));
    const state = try owner.pairState(pair);
    try std.testing.expectEqual(count, state.refusals);
    try std.testing.expectEqual(limit, state.compared_refusals);
    try std.testing.expectEqual(limit, state.agreements);
    try std.testing.expectEqual(count - limit, state.overflow);
}

test "native_certification. seventeen refusals awaiting settlement receive comparisons" {
    try probationRefusalBatch(17);
}

test "native_certification. sixty-five refusals awaiting settlement overflow at ordinal 65" {
    try probationRefusalBatch(65);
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

fn missingRefusal(
    owner: *certification.Owner,
    source: certification.Source,
    pair: certification.Pair,
    index: u8,
) !void {
    const revision = @as(u64, index) + 1;
    try settleRefusal(owner, .{ .task = @splat(index) }, revision, .{ .missing = .{
        .pair = pair,
        .reason = .key_lease_unavailable,
    } }, source);
}

test "native_certification. missing refusals bound resident metadata and keep their ordinals" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("missing"));
    defer expectCleanup(namespace.close());
    var primary = try fixture.open(&namespace, false);
    defer expectCleanup(primary.close(a));
    var secondary = try fixture.open(&namespace, false);
    defer expectCleanup(secondary.close(a));
    const owners = [2]*certification.Owner{ primary.certifier.?, secondary.certifier.? };
    const source = primary.roots.source();
    const prepared = try owners[0].host.derive(source.prepared, .core);
    defer expectCleanup(owners[0].host.releasePrepared(prepared));
    const pair = (try Certification.planned(owners[0].host, prepared)).?;
    const batch = 66;
    for (0..2) |round| {
        for (0..batch) |i| {
            try missingRefusal(owners[i % 2], source, pair, @intCast(round * batch + i));
        }
        try std.testing.expectEqual((round + 1) * batch, (try owners[0].pairState(pair)).refusals);
    }
    try namespace.barrier();
    const value = try owners[0].pairState(pair);
    try std.testing.expectEqual(2 * batch, value.refusals);
    try std.testing.expectEqual(value.refusals, value.overflow);
    const kind = @backingInt(certification.Kind.overflow);
    for (0..2 * batch) |i| {
        const raw = (try namespace.store.certification(
            a,
            kind,
            &certification.Overflow.id(.of(pair), i + 1),
        )).?;
        defer a.free(raw);
        const row = std.mem.bytesToValue(certification.Overflow, raw);
        try std.testing.expectEqual(@as([16]u8, @splat(@intCast(i))), row.task);
        try std.testing.expectEqual(.key_lease_unavailable, row.boundary);
        try std.testing.expectEqual(i + 1, row.revision);
    }
}

fn expectDurableOverflows() !void {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    const keys = initial: {
        var namespace = try native.Namespace.open(a, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(a));
        const keys = try overflowSchedule(&service);
        _ = try complete(&service, a, "continued", text("continued"));
        break :initial keys;
    };
    var namespace = try native.Namespace.open(a, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const pair = try rewrittenPair(a, owner);
    const state = try owner.pairState(pair);
    try std.testing.expect(state.publications > 0);
    try std.testing.expectEqual(state.publications + state.refusals, state.ordinal);
    try std.testing.expectEqual(excess_refusals, state.overflow);
    for (keys, state.refusals - keys.len + 1..) |key, ordinal| {
        const raw = try namespace.store.certification(
            a,
            @backingInt(certification.Kind.overflow),
            &certification.Overflow.id(.of(pair), ordinal),
        ) orelse return error.MissingRefusalOverflow;
        defer a.free(raw);
        try std.testing.expectEqual(@sizeOf(certification.Overflow), raw.len);
        const row = std.mem.bytesToValue(certification.Overflow, raw);
        try std.testing.expectEqual(key, row.key);
        try std.testing.expectEqual(certification.Code.of(pair), row.pair);
        try std.testing.expectEqual(@as([16]u8, @splat(9)), row.task);
        try std.testing.expectEqual(1, row.has_work);
        try std.testing.expectEqual(@as([32]u8, @splat(19)), row.work);
        try std.testing.expectEqual(scheduled_revision, row.revision);
        try std.testing.expectEqual(ordinal, row.ordinal);
        try std.testing.expectEqual(ordinal, row.bytes);
        try std.testing.expectEqual(certification.estimate_default, row.estimate);
        try std.testing.expectEqual(.refusal, row.outcome);
        try std.testing.expectEqual(.probation, row.obligation);
        try std.testing.expectEqual(.probation_refusal_envelope, row.boundary);
        try std.testing.expect(try owner.evidence(a, key) == null);
    }
}

test "native_certification. probation refusal overflow survives a publication and reopen" {
    try expectDurableOverflows();
}

test "native_certification. retrying a selected refusal settlement preserves one funded job" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("state"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    try warm(&service, a, certification.probation);
    _ = try drain(&service);
    const pair = try rewrittenPair(a, owner);
    const estimate = (try owner.pairState(pair)).estimate;
    const subject: certification.Subject = .{ .task = @splat(7) };
    var instant: u64 = 1;
    const key = for (0..certification.window_max) |_| {
        instant += 10 * @max(slice_charge, estimate);
        owner.frozen = instant;
        if (try owner.adaptive(subject, any_pair, estimate, instant)) |chosen| break chosen;
    } else return error.UnselectedOpportunity;
    const source = service.roots.source();
    try settleRefusal(owner, subject, 1, .{ .captured = .{
        .key = key,
        .pair = pair,
        .record = try a.dupe(u8, "invalid-capture"),
    } }, source);
    for (0..65) |i| try missingRefusal(owner, source, pair, @intCast(i + 50));
    try namespace.barrier();
    const jobs = try owner.jobs(a);
    defer a.free(jobs);
    try std.testing.expectEqual(1, jobs.len);
    try std.testing.expectEqual(key, jobs[0].key);
    try std.testing.expectEqual(.adaptive, jobs[0].obligation);
    try std.testing.expectEqual(.refusal, jobs[0].outcome);
    const ledger = try owner.ledger(subject.task);
    try std.testing.expectEqual(1, ledger.selections);
    try std.testing.expectEqual(estimate, ledger.reserved);
    try std.testing.expectEqual(jobs[0].key, ledger.outstanding);
    try std.testing.expectEqual(1, try owner.runnableJobs());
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

test "native_certification. workspace request agreement releases exactly one occurrence" {
    try checkWorkspaceHold(.agreement);
}

fn finishEarlierMismatch(owner: *certification.Owner, agreed: certification.Held) !void {
    const jobs = try owner.jobs(owner.allocator);
    defer owner.allocator.free(jobs);
    try std.testing.expectEqual(1, jobs.len);
    const earlier = jobs[0];
    try std.testing.expectEqual(.publication, earlier.outcome);
    try std.testing.expectEqual(agreed.subject, earlier.subject());
    try std.testing.expectEqual(agreed.pair, earlier.pair.toPair());
    try std.testing.expectEqual(agreed.key.issuer, earlier.key.issuer);
    try std.testing.expect(earlier.key.sequence < agreed.key.sequence);
    try std.testing.expect(!try Certification.fenced(owner.host, agreed.pair));
    owner.probe.verdict = mismatched;
    defer owner.probe.verdict = null;
    try std.testing.expect(try owner.work(.due));
    const pair = try owner.pairState(agreed.pair);
    try std.testing.expectEqual(earlier.key.sequence, pair.witness.sequence);
    try std.testing.expectEqual(earlier.key.issuer, pair.witness.issuer);
    try std.testing.expect(try Certification.fenced(owner.host, agreed.pair));
}

test "native_certification. an earlier mismatch fences an agreed workspace request before commit" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    owner.hold = true;
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, true);
    _ = try drain(&service);
    const started = try service.workspaceStart(a, "yield", task, program, &.{}, .{
        .stop = .terminal,
        .continuation = .owner_scheduled,
    });
    const id = started.receipt.workspace.?;
    const yielded = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.yielded, yielded.outcome_kind);
    owner.probe.agreed = finishEarlierMismatch;
    _ = try service.workspaceControl(
        a,
        "request",
        task,
        id,
        yielded.execution_revision,
        yielded.control_revision,
        .advance,
    );
    const held = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(null, held.current_occurrence);
    try std.testing.expectEqual(.parked, held.schedule);
    try std.testing.expectEqual(.certification_suspect, held.blocker.?);
    try std.testing.expectEqual(yielded.checkpoint, held.checkpoint);
    try std.testing.expectEqual(1, (try owner.statistics(a)).fenced);
}

test "native_certification. workspace request disagreement parks before occurrence creation" {
    try checkWorkspaceHold(.mismatch);
}

test "native_certification. clean base workspace requests commit without comparison" {
    try checkWorkspaceHold(.base);
}

test "native_certification. suspect workspace starts park without replaying the next request" {
    try checkWorkspaceHold(.suspect);
}

test "native_certification. incomplete workspace comparisons retain the unadvanced cut" {
    try checkWorkspaceHold(.incomplete);
}

test "native_certification. a foreign workspace request agreement cannot release this segment" {
    try checkWorkspaceHold(.foreign);
}

test "native_certification. a workspace start that cannot compare now parks without a fence" {
    try checkWorkspaceHold(.deferred);
}

const StagedQuestion = struct {
    task: [16]u8,
    program: [32]u8,
    key: certification.Id,
};

fn stageQuestion(owned: *Owned, a: std.mem.Allocator) !StagedQuestion {
    return interruptInitialRequest(owned, a, false);
}

fn failInitialRequest(
    owned: *Owned,
    a: std.mem.Allocator,
    fund: bool,
    comptime failure: enum { interrupt, unwind },
) !struct { task: [16]u8, program: [32]u8, sealed: native.Namespace.Sealed } {
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const owner = service.certifier.?;
    owner.hold = true;
    const task = (try service.submit(a, "staged-parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, false);
    if (fund) {
        owner.frozen = owner.now();
        for (0..certification.probation + 1) |i| {
            const operation = try label(a, "warm-question", i);
            _ = try service.workspaceStart(a, operation, task, program, &.{}, .{});
            _ = try drain(&service);
        }
        try std.testing.expect((try owner.ledger(task)).eligible != 0);
        owner.frozen = owner.now() + 100 * std.time.ns_per_s;
    }
    const Hook = struct {
        var active: ?*native.Namespace = null;
        var sealed: ?native.Namespace.Sealed = null;

        fn afterSave() anyerror!void {
            const space = active.?;
            sealed = try space.sealedHead();
            {
                const kind = @backingInt(certification.Kind.request_stage);
                var rows = try space.store.certificationRows(kind);
                defer rows.deinit();
                try std.testing.expect(try rows.step() == .row);
                try std.testing.expect(try rows.step() == .done);
            }
            if (failure == .interrupt) space.store.fence();
            return error.InjectedOwnerFailure;
        }
    };
    Hook.active = &namespace;
    defer Hook.active = null;
    defer Hook.sealed = null;
    owner.probe.staged = Hook.afterSave;
    try std.testing.expectError(
        error.InjectedOwnerFailure,
        service.workspaceStart(a, "staged-question", task, program, &.{}, .{}),
    );
    return .{
        .task = task,
        .program = program,
        .sealed = Hook.sealed orelse return error.MissingStagedEvidence,
    };
}

fn interruptInitialRequest(owned: *Owned, a: std.mem.Allocator, fund: bool) !StagedQuestion {
    const saved = try failInitialRequest(owned, a, fund, .interrupt);
    var namespace = try native.Namespace.openExisting(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    try std.testing.expectEqual(saved.sealed, try namespace.sealedHead());
    const kind = @backingInt(certification.Kind.request_stage);
    const rows = try namespace.store.certifications(a, kind);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const stage = try protean.contracts.decodeOwned(certification.RequestStage, a, rows[0]);
    const key = stage.value.key orelse return error.MissingStagedEvidence;
    try std.testing.expect(stage.value.record.bytes.len != 0);
    try std.testing.expect(stage.value.outcome.bytes.len != 0);
    try std.testing.expect(stage.value.checkpoint.bytes.len != 0);
    return .{ .task = saved.task, .program = saved.program, .key = key };
}

test "native_certification. a start that unwinds after staging removes its private request" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = try failInitialRequest(&owned, a, false, .unwind);
    var namespace = try native.Namespace.openExisting(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    const current = try namespace.sealedHead();
    try std.testing.expect(current.head.generation > saved.sealed.head.generation);
    const kind = @backingInt(certification.Kind.request_stage);
    try std.testing.expectEqual(0, (try namespace.store.certifications(a, kind)).len);
    try certification.request_stage.requireParked(a, &namespace.store, saved.task);
}

var compared_key: ?certification.Id = null;
var compared_verdict: ?Certification.Key = null;

fn observeComparison(owner: *certification.Owner) void {
    compared_key = null;
    compared_verdict = null;
    owner.probe.verdict = keepComparedVerdict;
    owner.probe.agreed = keepComparedKey;
}

fn keepComparedVerdict(verdict: certification.Verdict) certification.Verdict {
    if (verdict == .agreement) compared_verdict = verdict.agreement.key;
    return verdict;
}

fn keepComparedKey(_: *certification.Owner, held: certification.Held) !void {
    try std.testing.expectEqual(held.key.raw(), compared_verdict orelse return error.NoAgreement);
    compared_key = held.key;
}

test "native_certification. a staged selection survives without a workspace work row" {
    const a = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(a);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const saved = try stageQuestion(&owned, scratch);
    var ns = try native.Namespace.open(a, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const store = &ns.store;
    const rows = try store.certifications(scratch, @backingInt(certification.Kind.request_stage));
    const stage = try contracts.decodeOwned(certification.RequestStage, scratch, rows[0]);
    const work = stage.value.work;
    const subject: certification.Subject = .{ .task = saved.task, .work = work };
    const found = try store.recordBytes(scratch, "workspace_work", work, saved.task);
    try std.testing.expectEqual(null, found);
    const chosen: certification.Selection = .{ .has_work = 1, .work = work, .key = saved.key };
    const ledger: certification.Ledger = .{
        .task = saved.task,
        .earned = 100,
        .reserved = 1,
        .outstanding = saved.key,
    };
    try store.begin();
    defer store.rollback();
    try store.putCertification(
        @backingInt(certification.Kind.adaptive_selection),
        &saved.task,
        std.mem.asBytes(&chosen),
    );
    const kind = @backingInt(certification.Kind.ledger);
    try store.putCertification(kind, &saved.task, std.mem.asBytes(&ledger));
    try owner.retireAttempt(subject, saved.key);
    try ns.commit("test.keep-stage");
    try std.testing.expectEqual(chosen, (try owner.selection(saved.task)).?);
    try certification.request_stage.discard(&ns, owner, subject);
    try std.testing.expectEqual(null, try owner.selection(saved.task));
    try std.testing.expect((try owner.ledger(saved.task)).outstanding.empty());
}

test "native_certification. a private staged workspace request resumes its exact comparison" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = try stageQuestion(&owned, a);
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const owner = service.certifier.?;
    observeComparison(owner);
    const resumed = try service.workspaceStart(
        a,
        "staged-question",
        saved.task,
        saved.program,
        &.{},
        .{},
    );
    const work = (try service.workspaceWork(a, saved.task, resumed.receipt.workspace.?)).value;
    try std.testing.expect(work.current_occurrence != null);
    try std.testing.expectEqual(@as(?certification.Id, saved.key), compared_key);
    const kind = @backingInt(certification.Kind.request_stage);
    const rows = try namespace.store.certifications(a, kind);
    try std.testing.expectEqual(@as(usize, 0), rows.len);
    try std.testing.expectEqual(@as(u64, 1), (try owner.statistics(a)).holds);
}

var refused_restart: @TypeOf(evaluator.kosmos_refusals) = .{};

fn refuseRestart() anyerror!void {
    evaluator.kosmos_refusals = refused_restart;
    return error.OutOfMemory;
}

test "native_certification. a refused start leaves no staged request behind" {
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
    owner.hold = true;
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, false);
    const kind = @backingInt(certification.Kind.request_stage);
    defer evaluator.kosmos_refusals = .{};
    for ([_]@TypeOf(evaluator.kosmos_refusals.err){ error.InvalidInput, error.OutOfMemory }) |err| {
        refused_restart = .{ .err = err, .site = .publish, .times = std.math.maxInt(u32) };
        owner.probe.releasing = refuseRestart;
        try std.testing.expectError(
            error.PublicationRefused,
            service.workspaceStart(a, "refused-question", task, program, &.{}, .{}),
        );
        try std.testing.expect(evaluator.kosmos_refusals.fired != 0);
        try std.testing.expectEqual(0, (try ns.store.certifications(a, kind)).len);
        try certification.request_stage.requireParked(a, &ns.store, task);
        evaluator.kosmos_refusals = .{};
    }
    owner.probe.releasing = null;
    const started = try service.workspaceStart(a, "refused-question", task, program, &.{}, .{});
    const work = (try service.workspaceWork(a, task, started.receipt.workspace.?)).value;
    try std.testing.expect(work.current_occurrence != null);
    try service.validateWorkspace(a, task);
}

test "native_certification. a newer task cancellation resumes a held child cleanup" {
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
    owner.hold = true;
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const started = try startCleanup(&service, a, task);
    const cleaning = (try service.workspaceWork(a, task, started.work)).value;
    owner.probe.replay_allocator = std.testing.failing_allocator;
    _ = try service.workspaceControl(
        a,
        "request-cleanup",
        task,
        started.work,
        cleaning.execution_revision,
        cleaning.control_revision,
        .advance,
    );
    const held = (try service.workspaceWork(a, task, started.work)).value;
    try std.testing.expectEqual(.certification_deferred, held.blocker.?);
    try std.testing.expect(held.cancellation != null);
    owner.probe.replay_allocator = null;
    _ = try service.requestCancel(a, "cancel-parent", task, "Cancel");
    for (0..64) |_| _ = try service.pump(a);
    const resumed = (try service.workspaceWork(a, task, started.work)).value;
    try std.testing.expect(resumed.control_revision > held.control_revision);
    try std.testing.expect(resumed.current_occurrence != null);
    try service.validateWorkspace(a, task);
}

test "native_certification. parent completion releases a funded interrupted start" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = try interruptInitialRequest(&owned, a, true);
    var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    const choice = try owner.selection(saved.task) orelse return error.SelectionMissing;
    try std.testing.expectEqual(saved.key, choice.key);
    try std.testing.expect(choice.has_work != 0);
    const task = (try service.task(a, saved.task)).value;
    _ = try service.resumeTask(a, "resume-parent", saved.task, task.revision);
    try finish(&service, parent, saved.task);
    try expectReclaimed(owner, saved.task);
    try std.testing.expectEqual(null, try certification.request_stage.bytes(a, &ns.store, .{
        .task = saved.task,
        .work = choice.work,
    }));
    try std.testing.expectError(
        error.InvalidState,
        service.workspaceStart(a, "staged-question", saved.task, saved.program, &.{}, .{}),
    );
}

fn failParentCancel(_: *Store, transition: []const u8) !void {
    if (std.mem.eql(u8, transition, "task.cancel")) return error.InjectedOwnerFailure;
}

test "native_certification. parent cancellation retires an interrupted start but keeps a hold" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = try stageQuestion(&owned, a);
    const stages = certification.request_stage;
    const kind = @backingInt(certification.Kind.request_stage);
    {
        var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
        defer expectCleanup(ns.close());
        var service = try owned.service(&ns);
        defer expectCleanup(service.close(parent));
        const raw = (try ns.store.certifications(a, kind))[0];
        const staged = (try contracts.decodeOwned(certification.RequestStage, a, raw)).value;
        const subject: certification.Subject = .{ .task = saved.task, .work = staged.work };
        service.certifier.?.probe.verdict = incompleteComparison;
        const held = try service.workspaceStart(a, "held", saved.task, saved.program, &.{}, .{});
        const child: certification.Subject = .{
            .task = saved.task,
            .work = held.receipt.workspace,
        };
        const prior = (try stages.bytes(a, &ns.store, child)).?;
        ns.store.observe_transition = failParentCancel;
        try std.testing.expectError(
            error.InjectedOwnerFailure,
            service.requestCancel(a, "cancel", saved.task, "stopping"),
        );
        ns.store.observe_transition = null;
        try std.testing.expectEqualSlices(u8, raw, (try stages.bytes(a, &ns.store, subject)).?);
        _ = try service.requestCancel(a, "cancel", saved.task, "stopping");
        try std.testing.expectEqual(null, try stages.bytes(a, &ns.store, subject));
        try std.testing.expectEqualSlices(u8, prior, (try stages.bytes(a, &ns.store, child)).?);
        const path = try std.fmt.allocPrint(a, "{s}.bundle", .{owned.path});
        _ = try service.exportCheckpoint(a, saved.task, path);
        try ns.store.begin();
        defer ns.store.rollback();
        try ns.store.putCertification(kind, &(saved.task ++ staged.work ++ [1]u8{1}), raw);
        try ns.commit("test.interrupted-start");
    }
    var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(parent));
    const remaining = try stages.parkedStages(a, &ns.store, saved.task);
    try std.testing.expectEqual(1, remaining.len);
    try std.testing.expectEqual(.work, remaining[0].child.?.role);
}

fn matchesStagedTrace(
    saved: certification.RequestStage,
    publication: evaluator.Driver.Publication,
    outer: []u8,
) bool {
    return saved.matches(
        .{
            .revision = saved.revision,
            .control = saved.control,
            .control_revision = saved.control_revision,
        },
        saved.image,
        publication,
        .{ .allocator = std.testing.allocator, .bytes = outer },
    );
}

test "native_certification. a private staged workspace trace compares capsule bytes" {
    const original = "outer".*;
    var recovered = original;
    var outcome = "request".*;
    var capsule_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&original, &capsule_hash, .{});
    const trace: native.kosmos.Instrumentation.Output = .{
        .source = @splat(1),
        .realization = @splat(2),
        .guest = @splat(3),
        .guest_revision = 10,
        .trace = .{ .control = null, .storage = .{ .node_slots = 7, .blob_slots = 5 } },
    };
    const saved: certification.RequestStage = .{
        .task = @splat(4),
        .work = @splat(5),
        .revision = 6,
        .control = @splat(7),
        .control_revision = null,
        .image = @splat(8),
        .checkpoint = .{ .bytes = "checkpoint" },
        .outcome = .{ .bytes = &outcome },
        .trace = trace,
        .outer = capsule_hash,
        .guest_work = 9,
        .segment = null,
        .pair = .{ .artifact = @splat(10), .compiler = @splat(11), .code = @splat(12) },
        .key = .{ .issuer = 13, .sequence = 14 },
        .record = .{ .bytes = "record" },
    };
    var candidate: evaluator.Driver.Publication = .{
        .checkpoint = "checkpoint",
        .outcome = &outcome,
        .trace = trace,
        .guest_work = 9,
    };
    try std.testing.expect(matchesStagedTrace(saved, candidate, &recovered));
    recovered[1] ^= 1;
    try std.testing.expect(!matchesStagedTrace(saved, candidate, &recovered));
    recovered[1] ^= 1;
    candidate.trace.?.trace.storage.?.node_slots += 1;
    try std.testing.expect(!matchesStagedTrace(saved, candidate, &recovered));
}

test "native_certification. a refused cut request preserves the staged work hold" {
    for ([_]native.kosmos.Error{ error.OutOfMemory, error.InvalidState }) |failure| {
        try refusedHeldCut(failure, false);
        try refusedHeldCut(failure, true);
    }
}

fn holdParent(service: anytype, a: std.mem.Allocator, task: [16]u8) !void {
    const prior = (try service.task(a, task)).value;
    try certification.request_stage.save(service.certifier.?, .{ .task = task }, .{
        .revision = prior.execution_revision,
        .control = @splat(23),
        .control_revision = prior.revision,
    }, service.roots.source(), .{
        .checkpoint = "held checkpoint",
        .outcome = try a.dupe(u8, "held request"),
        .certified = .{ .pair = any_pair, .attempt = null },
    }, null);
    try blockAgain(service.namespace, a, task, "CertificationIncomplete");
}

fn refusedHeldCut(failure: native.kosmos.Error, parent_held: bool) !void {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try exportHeldArchive(&owned, a, .incomplete);
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const kind = @backingInt(certification.Kind.request_stage);
    if (parent_held) try holdParent(&service, a, held.task);
    try certification.request_stage.requireParked(a, &namespace.store, held.task);
    const before = try namespace.store.certifications(a, kind);
    try std.testing.expectEqual(@as(usize, 1) + @intFromBool(parent_held), before.len);
    evaluator.kosmos_refusals = .{ .err = failure, .site = .capsule, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    const reply = try service.workspaceCommand(a, "held-cut", held.task, .{
        .work = .{ .request_cut = .{
            .expected = .{
                .work = try workspace_support.workspaceRef(a, .work, held.work),
                .execution_revision = held.first.execution_revision,
                .control_revision = held.first.control_revision,
            },
            .level = .guest_cut,
        } },
    });
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expectEqual(.rejected, reply.disposition);
    const after = (try service.workspaceWork(a, held.task, held.work)).value;
    try std.testing.expectEqual(held.first.control_revision, after.control_revision);
    try std.testing.expectEqual(held.first.execution_revision, after.execution_revision);
    try std.testing.expectEqual(.parked, after.schedule);
    try std.testing.expectEqual(held.first.blocker, after.blocker);
    try std.testing.expectEqual(1, after.cut.?.refusals);
    try std.testing.expectEqualDeep(before, try namespace.store.certifications(a, kind));
    try certification.request_stage.requireParked(a, &namespace.store, held.task);
    try service.validateWorkspace(a, held.task);
    const path = try std.fmt.allocPrint(a, "{s}.after", .{owned.path});
    _ = try service.exportCheckpoint(a, held.task, path);
}

test "native_certification. an advanced incomplete workspace request takes its own hold" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try exportHeldArchive(&owned, a, .incomplete);
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const owner = service.certifier.?;
    const kind = @backingInt(certification.Kind.request_stage);
    const rows = try namespace.store.certifications(a, kind);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const stage = try protean.contracts.decodeOwned(certification.RequestStage, a, rows[0]);
    const key = stage.value.key orelse return error.MissingStagedEvidence;
    observeComparison(owner);
    for (0..2) |attempt| {
        const admission = try service.workspaceControl(
            a,
            "retry-incomplete",
            held.task,
            held.work,
            held.first.execution_revision,
            held.first.control_revision,
            .advance,
        );
        try std.testing.expectEqual(attempt == 1, admission.replayed);
        const work = (try service.workspaceWork(a, held.task, held.work)).value;
        try std.testing.expect(work.current_occurrence != null);
        try std.testing.expectEqual(held.first.execution_revision + 1, work.execution_revision);
        const compared = compared_key orelse return error.MissingStagedEvidence;
        try std.testing.expect(!contracts.eql(key, compared));
        try std.testing.expectEqual(@as(u64, 1), (try owner.statistics(a)).holds);
        const pending = try namespace.store.certifications(a, kind);
        try std.testing.expectEqual(@as(usize, 0), pending.len);
    }
}

const InterruptedRequest = struct {
    task: [16]u8,
    work: [32]u8,
    yielded: native.workspace.Work,
    key: certification.Id,
    control_revision: ?u64,
};

fn interruptWorkRequest(
    owned: *Owned,
    a: std.mem.Allocator,
    roots: ?*[1][32]u8,
) !InterruptedRequest {
    return interruptChild(owned, a, roots, .owner_scheduled);
}

fn interruptChild(
    owned: *Owned,
    a: std.mem.Allocator,
    roots: ?*[1][32]u8,
    continuation: @FieldType(native.workspace.RunPolicy, "continuation"),
) !InterruptedRequest {
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const owner = service.certifier.?;
    owner.hold = true;
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, true);
    _ = try drain(&service);
    const started = try service.workspaceStart(a, "yield", task, program, &.{}, .{
        .stop = .terminal,
        .continuation = continuation,
    });
    const plain: Started = .{ .task = task, .work = started.receipt.workspace.? };
    const id = if (roots) |selected| traced: {
        const bytes = try raw_kosmos.Compiler.compile(a, null, .{
            .hooks = .{ .control = true, .storage = true },
        });
        selected[0] = native.testing.digest(bytes);
        selectedPolicy(&service, selected);
        const built = try service.workspaceInstallRoot(a, task, program, bytes, selected[0]);
        const work = try selectedWork(&service, a, plain, "traced", program, built.digest);
        break :traced work.work;
    } else plain.work;
    const yielded = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.yielded, yielded.outcome_kind);
    owner.probe.staged = failDrive;
    try std.testing.expectError(error.InjectedOwnerFailure, service.workspaceControl(
        a,
        "request",
        task,
        id,
        yielded.execution_revision,
        yielded.control_revision,
        .advance,
    ));
    const subject: certification.Subject = .{ .task = task, .work = id };
    var saved = try certification.request_stage.load(a, &namespace.store, subject) orelse
        return error.MissingStagedEvidence;
    defer saved.deinit();
    if (roots != null)
        try std.testing.expect(saved.value.trace != null and saved.value.outer != null);
    const key = saved.value.key orelse return error.MissingStagedEvidence;
    return .{
        .task = task,
        .work = id,
        .yielded = yielded,
        .key = key,
        .control_revision = saved.value.control_revision,
    };
}

fn releasedOnce(
    service: *OwnerService,
    a: std.mem.Allocator,
    held: InterruptedRequest,
) !certification.Id {
    const work = (try service.workspaceWork(a, held.task, held.work)).value;
    try std.testing.expect(work.current_occurrence != null);
    try std.testing.expectEqual(held.yielded.execution_revision + 1, work.execution_revision);
    try std.testing.expectEqual(@as(u64, 1), (try service.certifier.?.statistics(a)).holds);
    const kind = @backingInt(certification.Kind.request_stage);
    try std.testing.expectEqual(0, (try service.namespace.store.certifications(a, kind)).len);
    return compared_key orelse error.MissingStagedEvidence;
}

test "native_certification. a terminal parent retires a staged explicit child request" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try interruptChild(&owned, a, null, .explicit_only);
    var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(parent));
    const task = (try service.task(a, held.task)).value;
    _ = try service.resumeTask(a, "resume-parent", held.task, task.revision);
    try finish(&service, parent, held.task);
    const child = (try service.workspaceWork(a, held.task, held.work)).value;
    try std.testing.expectEqual(.parked, child.schedule);
    try std.testing.expectEqual(null, child.current_occurrence);
    try std.testing.expectEqual(null, try certification.request_stage.bytes(a, &ns.store, .{
        .task = held.task,
        .work = held.work,
    }));
    try certification.request_stage.requireParked(a, &ns.store, held.task);
    try service.validateWorkspace(a, held.task);
}

test "native_certification. a deferred pump releases the original traced capsule on advance" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = &fixture.service;
    const a = fixture.arena.allocator();
    const owner = service.certifier.?;
    owner.hold = true;
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(service, a, task, true);
    _ = try drain(service);
    const start = try service.workspaceStart(a, "yield", task, program, &.{}, .{
        .stop = .terminal,
        .continuation = .explicit_only,
    });
    const plain: Started = .{ .task = task, .work = start.receipt.workspace.? };
    const bytes = try raw_kosmos.Compiler.compile(a, null, .{
        .hooks = .{ .control = true, .storage = true },
    });
    fixture.roots[0] = native.testing.digest(bytes);
    const runtime = try service.workspaceInstallRoot(a, task, program, bytes, fixture.roots[0]);
    const traced = try selectedWork(service, a, plain, "traced", program, runtime.digest);
    const yielded = try fixture.work(traced);
    owner.probe.replay_allocator = std.testing.failing_allocator;
    try requestPump(service, a, "pump", yielded, 1048576);
    owner.probe.replay_allocator = null;
    const deferred = try fixture.work(traced);
    try expectDeferredAt(deferred, yielded.execution_revision);
    var saved = try certification.request_stage.load(a, &fixture.namespace.store, .{
        .task = task,
        .work = traced.work,
    }) orelse return error.MissingStagedEvidence;
    defer saved.deinit();
    const kind = @backingInt(certification.Kind.request_outer);
    const rows = try fixture.namespace.store.certifications(a, kind);
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqual(saved.value.outer.?, native.testing.digest(rows[0]));
    try fixture.reopen();
    observeComparison(service.certifier.?);
    try advanceWork(service, a, traced, 1);
    const result = try fixture.work(traced);
    try std.testing.expectEqual(saved.value.key.?, compared_key.?);
    try std.testing.expect(result.current_occurrence != null);
    try std.testing.expectEqual(yielded.execution_revision + 1, result.execution_revision);
    const trace = result.runtime_trace.?;
    try std.testing.expectEqualDeep(saved.value.trace.?, trace.output);
    const published = try fixture.namespace.store.object(a, trace.capsule, null);
    try std.testing.expectEqualSlices(u8, rows[0], published);
    try std.testing.expectEqual(0, (try fixture.namespace.store.certifications(a, kind)).len);
    try service.validateWorkspace(a, task);
}

test "native_certification. a base retry survives interruption after stale stage removal" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(owned.parent);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try exportHeldArchive(&owned, a, .mismatch);
    const work = held.first;
    const plain: Started = .{ .task = work.task, .work = work.id };
    try std.testing.expectEqual(.certification_mismatch, work.blocker.?);
    for (0..2) |attempt| {
        var ns = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
        defer expectCleanup(ns.close());
        var service = try owned.service(&ns);
        defer expectCleanup(service.close(owned.parent));
        const owner = service.certifier.?;
        owner.hold = true;
        if (attempt == 0) {
            owner.probe.releasing = failDrive;
            try std.testing.expectError(error.InjectedOwnerFailure, advanceWork(
                &service,
                a,
                plain,
                1,
            ));
            continue;
        }
        const prior = (try service.workspaceWork(a, work.task, work.id)).value;
        try std.testing.expectEqualDeep(work, prior);
        try std.testing.expectEqual(null, try certification.request_stage.bytes(a, &ns.store, .{
            .task = work.task,
            .work = work.id,
        }));
        observeComparison(owner);
        try advanceWork(&service, a, plain, 1);
        const after = (try service.workspaceWork(a, work.task, work.id)).value;
        try std.testing.expect(after.current_occurrence != null);
        try expectPublishedAt(after, work.execution_revision + 1);
        try std.testing.expectEqual(null, compared_key);
        try service.validateWorkspace(a, work.task);
    }
}

test "native_certification. a work request retried after a crash compares its original attempt" {
    try retryWorkRequest(null, false);
}

test "native_certification. a traced request keeps its warm attempt after a cold restart" {
    var roots: [1][32]u8 = undefined;
    try retryWorkRequest(&roots, false);
}

test "native_certification. a new observer preserves the staged request and its allowance" {
    try retryWorkRequest(null, true);
}

test "native_certification. a refused retry preserves the staged request and its allowance" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try interruptWorkRequest(&owned, a, null);
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    _ = try observeInterruptedWork(&service, a, held.yielded, one_step_sample);
    observeComparison(service.certifier.?);
    const refused = try refuseWorkRetry(&service, a, held.yielded);
    try service.validateWorkspace(a, held.task);
    try retryRefusedWork(&service, a, refused);
    try std.testing.expectEqual(held.key, try releasedOnce(&service, a, held));
    try service.validateWorkspace(a, held.task);
}

test "native_certification. a park can occupy the revision of an interrupted pump" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    const work = (try interruptObservedPump(&owned, a)).source;
    var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(parent));
    const subject: certification.Subject = .{ .task = work.task, .work = work.id };
    var saved = try certification.request_stage.load(a, &ns.store, subject) orelse
        return error.MissingStagedEvidence;
    defer saved.deinit();
    const key = saved.value.key orelse return error.MissingStagedEvidence;
    _ = try service.workspaceControl(
        a,
        "park",
        work.task,
        work.id,
        work.execution_revision,
        work.control_revision,
        .park,
    );
    const parked = (try service.workspaceWork(a, work.task, work.id)).value;
    try std.testing.expectEqual(saved.value.control_revision.?, parked.control_revision);
    observeComparison(service.certifier.?);
    _ = try service.workspaceControl(
        a,
        "resume",
        work.task,
        work.id,
        parked.execution_revision,
        parked.control_revision,
        .advance,
    );
    try std.testing.expect(!contracts.eql(key, compared_key.?));
    try service.validateWorkspace(a, work.task);
}

test "native_certification. a stopped observer preserves the staged one-step allowance" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const observed = try interruptObservedPump(&owned, a);
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const task = observed.source.task;
    const observer = (try service.workspaceWork(a, task, observed.observer)).value;
    _ = try service.workspaceStopObserving(a, "stop", task, .{
        .work = try workspace_support.workspaceRef(a, .work, observer.id),
        .execution_revision = observer.execution_revision,
        .control_revision = observer.control_revision,
    });
    try requestPump(&service, a, "resume", observed.source, 1);
    const suspended = (try service.workspaceWork(a, task, observed.source.id)).value;
    try std.testing.expectEqual(1, suspended.outer_operation.?.guest_quantum);
    try service.validateWorkspace(a, task);
    try requestPump(&service, a, "finish", suspended, 65536);
    const finished = (try service.workspaceWork(a, task, observed.source.id)).value;
    try std.testing.expect(finished.current_occurrence != null);
    try service.validateWorkspace(a, task);
}

test "native_certification. a refused advance still replaces the parked attempt" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try exportHeldArchive(&owned, a, .incomplete);
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const subject: certification.Subject = .{ .task = held.task, .work = held.work };
    var saved = try certification.request_stage.load(a, &namespace.store, subject) orelse
        return error.MissingStagedEvidence;
    defer saved.deinit();
    const parked = saved.value.key orelse return error.MissingStagedEvidence;
    observeComparison(service.certifier.?);
    const refused = try refuseWorkRetry(&service, a, held.first);
    try std.testing.expectEqual(null, refused.blocker);
    const kind = @backingInt(certification.Kind.request_stage);
    try std.testing.expectEqual(0, (try namespace.store.certifications(a, kind)).len);
    try retryRefusedWork(&service, a, refused);
    const released = (try service.workspaceWork(a, held.task, held.work)).value;
    try std.testing.expect(released.current_occurrence != null);
    const compared = compared_key orelse return error.MissingStagedEvidence;
    try std.testing.expect(!contracts.eql(parked, compared));
    try service.validateWorkspace(a, held.task);
}

fn refuseWorkRetry(
    service: *OwnerService,
    a: std.mem.Allocator,
    work: native.workspace.Work,
) !native.workspace.Work {
    evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .publish, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    _ = try service.workspaceControl(
        a,
        "refused-request",
        work.task,
        work.id,
        work.execution_revision,
        work.control_revision,
        .advance,
    );
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const refused = (try service.workspaceWork(a, work.task, work.id)).value;
    try std.testing.expectEqual(1, refused.cut.?.refusals);
    try std.testing.expectEqual(work.execution_revision, refused.execution_revision);
    try std.testing.expectEqual(work.control_revision, refused.control_revision);
    return refused;
}

fn retryRefusedWork(
    service: *OwnerService,
    a: std.mem.Allocator,
    refused: native.workspace.Work,
) !void {
    try waitForWork(service, refused);
    for (0..256) |_| {
        const work = (try service.workspaceWork(a, refused.task, refused.id)).value;
        if (work.current_occurrence != null) return;
        _ = try service.pump(a);
    }
    return error.UnfinishedWork;
}

const ObservedPump = struct { source: native.workspace.Work, observer: [32]u8 };

fn interruptObservedPump(owned: *Owned, a: std.mem.Allocator) !ObservedPump {
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    service.certifier.?.hold = true;
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, true);
    _ = try drain(&service);
    const started = try service.workspaceStart(a, "yield", task, program, &.{}, .{
        .stop = .terminal,
        .continuation = .explicit_only,
    });
    const id = started.receipt.workspace.?;
    const yielded = (try service.workspaceWork(a, task, id)).value;
    const observer = try observeInterruptedWork(&service, a, yielded, one_step_sample);
    service.certifier.?.probe.staged = failDrive;
    for (0..64) |round| {
        const source = (try service.workspaceWork(a, task, id)).value;
        const operation = try label(a, "observed", round);
        requestPump(&service, a, operation, source, 65536) catch |err| {
            if (err != error.InjectedOwnerFailure) return err;
            return .{ .source = source, .observer = observer };
        };
    }
    return error.MissingStagedEvidence;
}

fn requestPump(
    service: *OwnerService,
    a: std.mem.Allocator,
    operation: []const u8,
    work: native.workspace.Work,
    base_quantum: u64,
) !void {
    _ = try service.workspacePump(a, operation, work.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(a, .work, work.id),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .base_quantum = base_quantum,
    });
}

const one_step_sample: contracts.workspace.ObserverPolicy = .{
    .delivery = .sampled,
    .granularity = .one_guest_step,
};

fn observeInterruptedWork(
    service: *OwnerService,
    a: std.mem.Allocator,
    work: native.workspace.Work,
    policy: contracts.workspace.ObserverPolicy,
) ![32]u8 {
    var seed = horos.source.Builder.init(a);
    defer seed.deinit();
    const number = try seed.scalar(u64);
    const entry = try seed.declare(&.{number}, number, &.{}, &.{});
    try seed.define(entry, try seed.pure(try seed.reference(seed.parameter(entry, 0))));
    const module = seed.module(entry, try seed.scalar(void));
    const program = try workspace_support.buildSourceModule(service, a, work.task, "seed", module);
    const input = try contracts.encodeOwned(u64, a, 1);
    const started = try service.workspaceStart(a, "seed-value", work.task, program, input, .{});
    const item = (try service.workspaceWork(a, work.task, started.receipt.workspace.?)).value;
    const acc = try workspace_support.workspaceRef(a, .value, item.input_value.?.digest);
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const observer = try workspace_support.buildSourceModule(
        service,
        a,
        work.task,
        "observer",
        try workspace_sources.cutObserver(&builder, false),
    );
    return workspace_support.observeSourceWork(
        service,
        a,
        "observe",
        work,
        observer,
        acc,
        .guest_cut,
        policy,
    );
}

test "native_certification. a refused observer successor keeps its fold and the host" {
    const times = std.math.maxInt(u32);
    try refuseObserverSuccessor(.{ .err = error.InvalidInput, .site = .publish, .times = times });
    try refuseObserverSuccessor(.{ .err = error.OutOfMemory, .site = .publish, .times = times });
}

fn refuseObserverSuccessor(
    refusal: @typeInfo(@TypeOf(native.evaluator.kosmosRefusals())).pointer.child,
) !void {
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
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, true);
    _ = try drain(&service);
    const started = try service.workspaceStart(a, "yield", task, program, &.{}, .{
        .stop = .terminal,
        .continuation = .owner_scheduled,
    });
    const source = (try service.workspaceWork(a, task, started.receipt.workspace.?)).value;
    const observer = try observeInterruptedWork(&service, a, source, .{
        .delivery = .sampled,
        .continuation = .owner_scheduled,
    });
    const folded = for (0..64) |_| {
        const work = (try service.workspaceWork(a, task, observer)).value;
        if (work.terminal()) break work;
        _ = try service.pump(a);
    } else return error.ObserverDidNotFinish;
    try std.testing.expectEqual(.completed, folded.outcome_kind);
    _ = try service.workspaceControl(
        a,
        "request",
        task,
        source.id,
        source.execution_revision,
        source.control_revision,
        .advance,
    );
    const failures = native.evaluator.kosmosRefusals();
    defer failures.* = .{};
    failures.* = refusal;
    for (service.runnable.items(.subject), 0..) |queued, index| {
        if (contracts.eql(queued.work, @as(?[32]u8, observer))) service.runnable.cursor = index;
    }
    try std.testing.expectEqual(.progressed, try service.pump(a));
    try std.testing.expect(failures.fired != 0);
    failures.* = .{};
    const after = (try service.workspaceWork(a, task, observer)).value;
    var expected = folded.observer.?;
    expected.incomplete = after.observer.?.incomplete;
    try std.testing.expectEqualDeep(expected, after.observer.?);
    try std.testing.expectEqual(.publication_refused, expected.incomplete.?.diagnostic);
    try std.testing.expectEqualDeep(folded.result_value, after.result_value);
    for (0..8) |_| _ = try service.pump(a);
    const settled = (try service.workspaceWork(a, task, observer)).value.observer.?;
    try std.testing.expectEqual(null, settled.successor);
    try std.testing.expectEqualDeep(expected.incomplete, settled.incomplete);
    try std.testing.expectEqual(.completed, (try service.task(a, task)).value.outcome_kind);
    try service.validateWorkspace(a, task);
}

fn retryWorkRequest(roots: ?*[1][32]u8, attach: bool) !void {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try interruptWorkRequest(&owned, a, roots);
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    if (roots) |selected| selectedPolicy(&service, selected);
    if (attach) _ = try observeInterruptedWork(&service, a, held.yielded, one_step_sample);
    observeComparison(service.certifier.?);
    const yielded = held.yielded;
    _ = try service.workspaceControl(
        a,
        "request",
        held.task,
        held.work,
        yielded.execution_revision,
        yielded.control_revision,
        .advance,
    );
    try std.testing.expectEqual(held.key, try releasedOnce(&service, a, held));
    if (attach) {
        try service.validateWorkspace(a, held.task);
        try namespace.store.begin();
        defer namespace.store.rollback();
        try namespace.store.deleteCertification(@backingInt(certification.Kind.policy), &held.task);
        try std.testing.expectError(error.InvalidArchive, service.validateWorkspace(a, held.task));
    }
}

test "native_certification. a work parked by a control before release takes its own hold" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try interruptWorkRequest(&owned, a, null);
    const yielded = held.yielded;
    try std.testing.expectEqual(@as(?u64, yielded.control_revision), held.control_revision);
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    _ = try service.workspaceControl(
        a,
        "park",
        held.task,
        held.work,
        yielded.execution_revision,
        yielded.control_revision,
        .park,
    );
    const parked = (try service.workspaceWork(a, held.task, held.work)).value;
    try std.testing.expectEqual(yielded.control_revision + 1, parked.control_revision);
    try std.testing.expectEqual(null, parked.blocker);
    observeComparison(service.certifier.?);
    _ = try service.workspaceControl(
        a,
        "request-after-park",
        held.task,
        held.work,
        parked.execution_revision,
        parked.control_revision,
        .advance,
    );
    try std.testing.expect(!contracts.eql(held.key, try releasedOnce(&service, a, held)));
}

fn suspendQuestion(
    service: *OwnerService,
    a: std.mem.Allocator,
    quantum: u32,
) !native.workspace.Work {
    const owner = service.certifier.?;
    owner.hold = true;
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(service, a, task, true);
    _ = try drain(service);
    const started = try service.workspaceStart(a, "yield", task, program, &.{}, .{
        .stop = .terminal,
        .continuation = .owner_scheduled,
    });
    const id = started.receipt.workspace.?;
    const yielded = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.yielded, yielded.outcome_kind);
    const work_ref = try workspace_support.workspaceRef(a, .work, id);
    _ = try service.workspacePump(a, "suspend", task, .{
        .expected = .{
            .work = work_ref,
            .execution_revision = yielded.execution_revision,
            .control_revision = yielded.control_revision,
        },
        .base_quantum = quantum,
    });
    const suspended = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expect(suspended.outer_operation != null);
    try std.testing.expect(service.residents.active != null);
    return suspended;
}

fn heldCancelHistory(tape: *History.Tape, steps: u8) !void {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(owned.parent);
    defer arena.deinit();
    const a = arena.allocator();
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const first = try suspendQuestion(&service, a, if (try tape.choose(2) == 0) 1 else 3);
    const count = 1 + try tape.choose(std.math.clamp(steps, 1, 7));
    try History.reopen(&service, a, first.task, count);
    const counted = (try service.workspaceWork(a, first.task, first.id)).value;
    try std.testing.expectEqual(count, counted.cut.?.reopens);
    const early = try tape.choose(2) != 0;
    const owner = service.certifier.?;
    owner.probe.verdict = incompleteComparison;
    if (early) _ = try service.workspaceControl(
        a,
        "cancel-before-hold",
        first.task,
        first.id,
        counted.execution_revision,
        counted.control_revision,
        .{ .cancel = .{ .bytes = "stop" } },
    );
    const prior = (try service.workspaceWork(a, first.task, first.id)).value;
    if (prior.outer_operation != null) _ = try service.workspacePump(a, "hold", first.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(a, .work, first.id),
            .execution_revision = prior.execution_revision,
            .control_revision = prior.control_revision,
        },
        .base_quantum = 65536,
    });
    owner.probe.verdict = null;
    const held = (try service.workspaceWork(a, first.task, first.id)).value;
    try std.testing.expectEqual(.certification_incomplete, held.blocker.?);
    try std.testing.expectEqual(null, held.outer_operation);
    try std.testing.expectEqualDeep(counted.checkpoint, held.checkpoint);
    try std.testing.expectEqual(early, held.cancellation != null);
    const probe = &evaluator.kosmos_refusals;
    if (!early) {
        try std.testing.expectEqual(count, held.cut.?.reopens);
        return History.cancelRecordedWork(&service, a, held, probe);
    }
    try std.testing.expect(!held.cancellation_applied and held.cut == null);
    try History.retryCancelledWork(&service, a, held, false, try tape.choose(2) != 0, probe);
}

test "native_certification. cancellation replaces a counted work turn after a hold" {
    try History.check(heldCancelHistory, .held_cancel, 7, &.{ 17, 32 });
}

fn interruptSuspendedWork(owned: *Owned, a: std.mem.Allocator) !InterruptedRequest {
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const owner = service.certifier.?;
    const suspended = try suspendQuestion(&service, a, 1);
    const task = suspended.task;
    const id = suspended.id;
    const work_ref = try workspace_support.workspaceRef(a, .work, id);
    owner.probe.staged = failDrive;
    try std.testing.expectError(error.InjectedOwnerFailure, service.workspacePump(a, "cut", task, .{
        .expected = .{
            .work = work_ref,
            .execution_revision = suspended.execution_revision,
            .control_revision = suspended.control_revision,
        },
        .base_quantum = 65536,
    }));
    const subject: certification.Subject = .{ .task = task, .work = id };
    var saved = try certification.request_stage.load(a, &namespace.store, subject) orelse
        return error.MissingStagedEvidence;
    defer saved.deinit();
    try std.testing.expect(saved.value.segment != null);
    return .{
        .task = task,
        .work = id,
        .yielded = suspended,
        .key = saved.value.key orelse return error.MissingStagedEvidence,
        .control_revision = saved.value.control_revision,
    };
}

var staged_saves: u32 = 0;

fn countStagedSave() !void {
    staged_saves += 1;
}

fn suspendFirstReply(fixture: *DeferredQuestion) !native.workspace.Work {
    const a = fixture.arena.allocator();
    const service = &fixture.service;
    const task = fixture.task;
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const module = try workspace_sources.alternatives(&builder, true);
    const encoded = try native.source_records.encode(a, module);
    const built = try service.workspaceCommand(a, "reply-program", task, .{
        .program = .{ .build = .{
            .source = .{ .json_text = .{ .bytes = encoded } },
            .source_kind = .source_records,
            .exposures = .{ .items = &.{
                .{ .effect = 0, .class = .observation },
                .{ .effect = 1, .class = .alternative },
            } },
        } },
    });
    const program = try workspace_support.nativeIdentity(built.program.?);
    const input = try contracts.encodeOwned(u64, a, 100);
    const started = try service.workspaceStart(a, "reply-work", task, program, input, .{});
    const id = started.receipt.workspace.?;
    const work = try fixture.work(id);
    const bytes = try fixture.namespace.store.object(a, work.current_port.?, null);
    const port = (try contracts.decodeOwned(native.workspace.Port, a, bytes)).value;
    const ref = workspace_support.workspaceRef;
    _ = try service.workspaceInteract(a, "reply-answer", task, .{
        .expected = .{
            .work = try ref(a, .work, id),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .port = try ref(a, .port, port.id),
        .generation = port.generation,
        .command = .{ .resume_value = .{ .inline_json = .{
            .schema = try ref(a, .schema, port.interface.argument.digest),
            .json_text = .{ .bytes = "{}" },
        } } },
    });
    try requestPump(service, a, "reply-slice", try fixture.work(id), 1);
    const suspended = try fixture.work(id);
    try std.testing.expect(suspended.outer_operation.?.guest_quantum > 0);
    return suspended;
}

test "native_certification. a deferred request reuses the suspended reply after cancellation" {
    var fixture: DeferredQuestion = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const owner = fixture.service.certifier.?;
    owner.hold = true;
    _ = try drain(&fixture.service);
    const before = try suspendFirstReply(&fixture);
    staged_saves = 0;
    owner.probe.staged = countStagedSave;
    owner.probe.replay_allocator = std.testing.failing_allocator;
    _ = try fixture.service.workspaceControl(
        a,
        "cancel-reply",
        before.task,
        before.id,
        before.execution_revision,
        before.control_revision,
        .{ .cancel = .{ .bytes = "stop" } },
    );
    owner.probe.replay_allocator = null;
    const held = try fixture.work(before.id);
    try expectDeferredAt(held, before.execution_revision);
    try std.testing.expect(held.cancellation != null and !held.cancellation_applied);
    try std.testing.expectEqualDeep(before.outer_operation, held.outer_operation);
    try std.testing.expectEqual(1, staged_saves);
    const stages = certification.request_stage;
    const subject: certification.Subject = .{ .task = held.task, .work = held.id };
    const store = &fixture.namespace.store;
    var saved = try stages.load(a, store, subject) orelse return error.MissingStagedEvidence;
    defer saved.deinit();
    const pending = held.outer_operation.?;
    try std.testing.expectEqual(pending.guest_quantum, saved.value.segment.?.quantum);
    const raw = try store.object(a, pending.control, null);
    const control = (try contracts.decodeOwned(horos.data.invocation.Control, a, raw)).value;
    try std.testing.expect(control == .reply);
    const publisher = stages.Publisher.of(subject, .work);
    var fresh = held;
    fresh.outer_operation = null;
    try std.testing.expect(saved.value.superseded(publisher, .forWork(fresh, control)));
    observeComparison(owner);
    const after = try fixture.advance(held.id, "retry-reply");
    try expectPublishedAt(after, held.execution_revision + 1);
    try std.testing.expectEqual(held.control_revision, after.control_revision);
    try std.testing.expectEqual(.requested, after.outcome_kind);
    try std.testing.expect(after.current_occurrence != null);
    try std.testing.expect(!contracts.eql(held.current_occurrence, after.current_occurrence));
    try std.testing.expectEqual(saved.value.key.?, compared_key.?);
    try std.testing.expectEqual(1, staged_saves);
    try fixture.expectSettled();
    try fixture.service.validateWorkspace(a, held.task);
}

test "native_certification. R16.2 cold reopened suspended work matches staged segment" {
    for ([_]bool{ false, true }) |change_control| {
        var owned: Owned = undefined;
        try owned.init(std.testing.allocator);
        defer owned.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const held = try interruptSuspendedWork(&owned, a);
        var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
        defer expectCleanup(namespace.close());
        var service = try owned.service(&namespace);
        defer expectCleanup(service.close(owned.parent));
        var current = held.yielded;
        if (change_control) {
            _ = try service.workspaceControl(
                a,
                "park",
                held.task,
                held.work,
                current.execution_revision,
                current.control_revision,
                .park,
            );
            current = (try service.workspaceWork(a, held.task, held.work)).value;
            const expected_control = held.yielded.control_revision + 1;
            try std.testing.expectEqual(expected_control, current.control_revision);
        }
        observeComparison(service.certifier.?);
        staged_saves = 0;
        service.certifier.?.probe.staged = countStagedSave;
        const work_ref = try workspace_support.workspaceRef(a, .work, held.work);
        _ = try service.workspacePump(a, "reopen-cut", held.task, .{
            .expected = .{
                .work = work_ref,
                .execution_revision = current.execution_revision,
                .control_revision = current.control_revision,
            },
            .base_quantum = 65536,
        });
        const actual = try releasedOnce(&service, a, held);
        try std.testing.expectEqual(held.key, actual);
        try std.testing.expectEqual(@as(u32, if (change_control) 1 else 0), staged_saves);
    }
}

test "native_certification. a held request must fit including the storage row" {
    var fixture: DeferredQuestion = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const owner = fixture.service.certifier.?;
    owner.hold = true;
    const store = &fixture.namespace.store;
    const source = try fixture.start("measure");
    const subject = try fixture.start("test-limit");
    const before = try fixture.work(subject);
    owner.probe.replay_allocator = std.testing.failing_allocator;
    const measured = try fixture.advance(source, "defer");
    owner.probe.replay_allocator = null;
    try expectDeferredAt(measured, before.execution_revision);
    const stage = certification.request_stage;
    const ref: certification.Subject = .{ .task = fixture.task, .work = source };
    const body = try stage.bytes(a, store, ref) orelse return error.MissingStage;
    var trial = try stage.load(a, store, ref) orelse return error.MissingStage;
    defer trial.deinit();
    try std.testing.expect(body.len > trial.value.outcome.bytes.len);
    try std.testing.expect(body.len > trial.value.checkpoint.bytes.len);
    const limit = try store.database.blobLimit();
    try store.database.limitLength(@intCast(body.len + 1));
    const after = try fixture.advance(subject, "request");
    try store.database.limitLength(@intCast(limit));
    try std.testing.expectEqual(before.execution_revision, after.execution_revision);
    try std.testing.expectEqual(.publication_refused, after.blocker.?);
    const refusal = after.cut.?;
    try std.testing.expectEqual(.deterministic, refusal.class.?);
    try std.testing.expectEqualStrings("Capacity", try refusal.@"error".text());
    try std.testing.expect(!store.fenced);
    try std.testing.expectEqual(null, try stage.bytes(a, store, .{
        .task = fixture.task,
        .work = subject,
    }));
    try fixture.service.validateWorkspace(a, fixture.task);
}

test "native_certification. an oversized refusal record omits only its evidence" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("evidence"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const source = service.roots.source();
    const prepared = try owner.host.derive(source.prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(prepared));
    const pair = (try Certification.planned(owner.host, prepared)).?;
    const message = try fixture.arena.allocator().alloc(u8, 32768);
    @memset(message, 'q');
    const args = try contracts.encodeOwned(Types.Input, a, text(message));
    defer a.free(args);
    try capturedRefusal(owner, source, prepared, args, try owner.lease(), pair);
    try namespace.barrier();
    const first = try onlyJob(owner);
    const key = try owner.lease();
    const db = namespace.store.database;
    const limit = try db.blobLimit();
    {
        try db.limitLength(@intCast(first.bytes + 1));
        defer expectCleanup(db.limitLength(@intCast(limit)));
        try capturedRefusal(owner, source, prepared, args, key, pair);
        try namespace.barrier();
    }
    try std.testing.expect(!namespace.store.fenced);
    try std.testing.expectEqual(first.key, (try onlyJob(owner)).key);
    try std.testing.expect(!try hasEvidence(owner, key));
    const raw = try namespace.store.certification(
        a,
        @backingInt(certification.Kind.overflow),
        &certification.Overflow.id(.of(pair), 2),
    ) orelse return error.MissingRefusalOverflow;
    defer a.free(raw);
    const row = std.mem.bytesToValue(certification.Overflow, raw);
    try std.testing.expectEqual(key, row.key);
    try std.testing.expectEqual(first.bytes, row.bytes);
    try std.testing.expectEqual(.evidence_unavailable, row.boundary);
    try std.testing.expectEqual(.refusal, row.outcome);
    try std.testing.expectEqual(1, try drain(&service));
    const state = try owner.pairState(pair);
    try std.testing.expectEqual(2, state.refusals);
    try std.testing.expectEqual(1, state.compared_refusals);
    try std.testing.expectEqual(1, state.omitted_refusals);
    try std.testing.expectEqual(1, state.agreements);
}

test "native_certification. a deferred workspace start agrees once capacity returns" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try exportHeldArchive(&owned, a, .deferred);
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    const owner = service.certifier.?;
    for (0..2) |attempt| {
        const admission = try service.workspaceControl(
            a,
            "retry-deferred",
            held.task,
            held.work,
            held.first.execution_revision,
            held.first.control_revision,
            .advance,
        );
        try std.testing.expectEqual(attempt == 1, admission.replayed);
        const work = (try service.workspaceWork(a, held.task, held.work)).value;
        try std.testing.expect(work.current_occurrence != null);
        try std.testing.expectEqual(@as(u64, 1), (try owner.statistics(a)).holds);
    }
    try std.testing.expect(!namespace.store.fenced);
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

pub fn expectDeferredAt(work: native.workspace.Work, revision: u64) !void {
    try std.testing.expectEqual(revision, work.execution_revision);
    try std.testing.expect(work.blocker != null);
    try std.testing.expectEqual(.certification_deferred, work.blocker.?);
    try std.testing.expectEqual(.parked, work.schedule);
}

pub fn expectPublishedAt(work: native.workspace.Work, revision: u64) !void {
    try std.testing.expectEqual(revision, work.execution_revision);
    try std.testing.expectEqual(null, work.blocker);
}

fn deferChildCancel(
    fixture: *DeferredQuestion,
    before: native.workspace.Work,
) !native.workspace.Work {
    release_failures = 1;
    defer release_failures = 0;
    _ = try fixture.service.workspaceControl(
        fixture.arena.allocator(),
        "defer-cancel",
        fixture.task,
        before.id,
        before.execution_revision,
        before.control_revision,
        .{ .cancel = .{ .bytes = "stop" } },
    );
    try std.testing.expectEqual(0, release_failures);
    const held = try fixture.work(before.id);
    try expectDeferredAt(held, before.execution_revision);
    try std.testing.expectEqual(before.control_revision + 1, held.control_revision);
    try std.testing.expectEqualStrings("stop", held.cancellation.?.bytes);
    return held;
}

const CleanupComparison = struct {
    var attempts: u32 = 0;

    fn count(_: []u8) void {
        attempts += 1;
    }

    fn advance(fixture: *DeferredQuestion) !void {
        const before = attempts;
        const service = &fixture.service;
        for (0..32) |i| {
            if (i == 12 or i == 24) try service.io.sleep(.fromMilliseconds(125), .awake);
            _ = try service.pump(fixture.arena.allocator());
            if (attempts != before) return;
        }
        return error.MissingCleanupComparison;
    }
};

test "native_certification. automatic cleanup retries preserve an unchanged deferred cut" {
    var fixture: DeferredQuestion = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const task = fixture.task;
    const service = &fixture.service;
    const owner = service.certifier.?;
    owner.hold = true;
    const id = (try startCleanup(service, a, task)).work;
    _ = try service.requestCancel(a, "stop-parent", task, "stop");
    const ack = try deferChildCancel(&fixture, try fixture.work(id));
    observeComparison(owner);
    owner.probe.tamper = CleanupComparison.count;
    owner.probe.replay_allocator = std.testing.failing_allocator;
    try CleanupComparison.advance(&fixture);
    const held = try fixture.work(id);
    try expectDeferredAt(held, ack.execution_revision);
    const before = (try service.task(a, task)).value;
    try std.testing.expect(before.terminal());
    const stage = certification.request_stage;
    const publisher = stage.Publisher.of(.{ .task = task, .work = id }, .work);
    const key = try stage.stagedKey(a, &fixture.namespace.store, publisher);
    try std.testing.expect(key != null);
    try CleanupComparison.advance(&fixture);
    try std.testing.expect(service.shutdownWaiting());
    const after = (try service.task(a, task)).value;
    try std.testing.expectEqual(before.event_high, after.event_high);
    try std.testing.expectEqual(before.revision, after.revision);
    try std.testing.expectEqualDeep(held, try fixture.work(id));
    owner.probe.replay_allocator = null;
    try CleanupComparison.advance(&fixture);
    try expectPublishedAt(try fixture.work(id), held.execution_revision + 1);
    try std.testing.expectEqual(key, compared_key);
    try fixture.expectSettled();
    try service.validateWorkspace(a, task);
}

test "native_certification. deferred cleanup resumes unless explicitly parked" {
    for ([_]bool{ false, true }) |park| {
        var fixture: DeferredQuestion = undefined;
        try fixture.init();
        defer fixture.deinit();
        const a = fixture.arena.allocator();
        const service = &fixture.service;
        service.certifier.?.hold = true;
        const task = fixture.task;
        const id = (try startCleanup(service, a, task)).work;
        const cleaning = try fixture.work(id);
        try std.testing.expect(cleaning.cancellation_applied and cleaning.outcome_kind == .yielded);
        _ = try service.requestCancel(a, "stop-parent", task, "stop");
        const held = try deferChildCancel(&fixture, cleaning);
        if (park) _ = try service.workspaceControl(
            a,
            "park",
            task,
            id,
            held.execution_revision,
            held.control_revision,
            .park,
        );
        const before = try fixture.work(id);
        for (0..16) |_| _ = try service.pump(a);
        const after = try fixture.work(id);
        if (park) {
            try std.testing.expectEqualDeep(before, after);
        } else {
            try expectPublishedAt(after, held.execution_revision + 1);
            try std.testing.expectEqual(held.control_revision, after.control_revision);
            try std.testing.expectEqual(.requested, after.outcome_kind);
            try std.testing.expect(after.cancellation_applied and after.current_occurrence != null);
        }
        try service.validateWorkspace(a, task);
    }
}

test "native_certification. advance retries a deferred cancellation of a ready request" {
    var fixture: DeferredQuestion = undefined;
    try fixture.init();
    defer fixture.deinit();
    const id = try fixture.start("start");
    const ready = try fixture.advance(id, "ask");
    try std.testing.expectEqual(.requested, ready.outcome_kind);
    try std.testing.expectError(error.WaitingInput, fixture.advance(id, "before-cancel"));
    const held = try deferChildCancel(&fixture, ready);
    try std.testing.expectEqual(ready.current_occurrence, held.current_occurrence);
    try std.testing.expect(!held.cancellation_applied);
    const after = try fixture.advance(id, "retry-cancel");
    try expectPublishedAt(after, held.execution_revision + 1);
    try std.testing.expectEqual(held.control_revision, after.control_revision);
    try std.testing.expectEqual(.cancelled, after.outcome_kind);
    try std.testing.expect(after.cancellation_applied and after.current_occurrence == null);
    try fixture.expectSettled();
    try fixture.service.validateWorkspace(fixture.arena.allocator(), fixture.task);
}

test "native_certification. an unstaged deferred workspace start publishes on its next advance" {
    var fixture: DeferredQuestion = undefined;
    try fixture.init();
    defer fixture.deinit();
    release_failures = 1;
    const id = try fixture.start("start");
    try expectDeferredAt(try fixture.work(id), 1);
    const yielded = try fixture.advance(id, "after-deferred-start");
    try expectPublishedAt(yielded, 2);
    try std.testing.expectEqual(.yielded, yielded.outcome_kind);
    try fixture.expectSettled();
}

const InitialRetry = enum { retry, rollback, replay, park };

fn retryInitialQuestion(history: InitialRetry, cost: u64) !void {
    var fixture: DeferredQuestion = undefined;
    try fixture.prepare();
    defer fixture.deinit();
    try fixture.launchQuestion(false);
    const service = &fixture.service;
    const a = fixture.arena.allocator();
    const owner = service.certifier.?;
    owner.hold = true;
    _ = try drain(service);
    observeComparison(owner);
    hold_comparisons = 0;
    owner.probe.verdict = trackComparison;
    owner.probe.cost = cost;
    if (history == .replay)
        owner.probe.replay_allocator = std.testing.failing_allocator
    else
        release_failures = 1;
    const id = try fixture.start("immediate");
    owner.probe.replay_allocator = null;
    const before = try fixture.work(id);
    try expectDeferredAt(before, 1);
    try std.testing.expectEqual(null, before.current_occurrence);
    try std.testing.expectEqual(0, release_failures);
    try std.testing.expectEqual(@as(u64, @intFromBool(history != .replay)), hold_comparisons);
    const stage = certification.request_stage;
    const store = &fixture.namespace.store;
    const publisher = stage.Publisher.of(.{ .task = before.task, .work = id }, .work);
    const key = try stage.stagedKey(a, store, publisher) orelse return error.MissingStagedEvidence;
    if (history != .replay) try std.testing.expectEqual(key, compared_key.?);
    if (history == .rollback) {
        try store.begin();
        defer store.rollback();
        try stage.consumeFor(store, publisher);
    }
    if (history == .park) {
        _ = try service.workspaceControl(
            a,
            "park",
            before.task,
            id,
            before.execution_revision,
            before.control_revision,
            .park,
        );
        try std.testing.expect(!store.request_holds.stages.contains(publisher));
    }
    owner.probe.cost = 41;
    const after = try fixture.advance(id, "resume");
    try expectPublishedAt(after, 2);
    try std.testing.expect(after.current_occurrence != null);
    try std.testing.expectEqual(history != .park, contracts.eql(key, compared_key.?));
    try std.testing.expectEqual(@as(u64, if (history == .park) 2 else 1), hold_comparisons);
    const expected = switch (history) {
        .park => 41,
        .replay => cost + 41,
        .retry, .rollback => cost,
    };
    try std.testing.expectEqual(expected, (try owner.statistics(a)).hold_nanoseconds);
    try fixture.expectSettled();
    try service.validateWorkspace(a, before.task);
}

test "native_certification. initial checkpoint retains an agreed request and its replay cost" {
    try retryInitialQuestion(.retry, 17);
    try retryInitialQuestion(.rollback, 23);
}

test "native_certification. initial checkpoint retains the cost of a deferred comparison" {
    try retryInitialQuestion(.replay, 31);
}

test "native_certification. initial checkpoint loses agreement on a later park" {
    try retryInitialQuestion(.park, 11);
}

test "native_certification. a deferred advance retains its agreement across observer changes" {
    var fixture: DeferredQuestion = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = &fixture.service;
    const a = fixture.arena.allocator();
    const owner = service.certifier.?;
    owner.hold = true;
    _ = try drain(service);
    const id = try fixture.start("start");
    const work = try fixture.work(id);
    observeComparison(owner);
    hold_comparisons = 0;
    owner.probe.verdict = trackComparison;
    staged_saves = 0;
    owner.probe.staged = countStagedSave;
    release_failures = 1;
    const held = try fixture.advance(id, "defer");
    try expectDeferredAt(held, work.execution_revision);
    const key = compared_key orelse return error.MissingStagedEvidence;
    _ = try observeInterruptedWork(service, a, held, one_step_sample);
    const requested = try fixture.advance(id, "retry");
    try expectPublishedAt(requested, work.execution_revision + 1);
    try std.testing.expect(requested.current_occurrence != null);
    try std.testing.expectEqual(key, compared_key.?);
    try std.testing.expectEqual(1, staged_saves);
    try std.testing.expectEqual(1, hold_comparisons);
    try fixture.expectSettled();
    try service.validateWorkspace(a, work.task);
}

test "native_certification. an unstaged deferred workspace request publishes on its next advance" {
    var fixture: DeferredQuestion = undefined;
    try fixture.init();
    defer fixture.deinit();
    const id = try fixture.start("start");
    const yielded = try fixture.work(id);
    try expectPublishedAt(yielded, 1);
    try std.testing.expectEqual(.yielded, yielded.outcome_kind);
    release_failures = 1;
    const deferred = try fixture.advance(id, "deferred-request");
    try expectDeferredAt(deferred, 1);
    try std.testing.expect(deferred.current_occurrence == null);
    const requested = try fixture.advance(id, "after-deferred-request");
    try expectPublishedAt(requested, 2);
    try std.testing.expect(requested.current_occurrence != null);
    try fixture.expectSettled();
}

fn childCpu() u64 {
    const usage = std.posix.getrusage(std.posix.rusage.CHILDREN);
    const seconds: u64 = @intCast(usage.utime.sec + usage.stime.sec);
    const micros: u64 = @intCast(usage.utime.usec + usage.stime.usec);
    return seconds * std.time.ns_per_s + micros * std.time.ns_per_us;
}

test "native_certification. a replay slice charges both parent and child CPU" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("meter"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const job = try enqueueSteps(&namespace, &service);
    const before = childCpu();
    try std.testing.expect(try service.certify());
    const child = childCpu() - before;
    const spent = (try owner.ledger(job.task)).spent;
    try std.testing.expect(child > 0);
    if (spent <= child + 2 * std.time.ns_per_us) {
        std.debug.print("replay ledger {d} ns, reaped child {d} ns\n", .{ spent, child });
        return error.ParentCpuUncharged;
    }
    try std.testing.expectEqual(spent, (try onlyJob(owner)).spent);
}

test "native_certification. a failed successor allocation retains the settled replay cursor" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("alloc"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const job = try enqueueSteps(&namespace, &service);
    owner.frozen = owner.now() + 200 * std.time.ns_per_s;
    const previous = for (0..6) |_| {
        try std.testing.expect(try fundedCertify(&service));
        const slice = try owner.slice(try onlyJob(owner));
        if (slice.cursor_bytes != 0) break slice;
    } else return error.ReplayDidNotAdvance;
    const prior = try owner.ledger(job.task);
    const pair = try owner.pairState(job.pair.toPair());
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    owner.probe.response_allocator = failing.allocator();
    try std.testing.expect(try fundedCertify(&service));
    owner.probe.response_allocator = null;
    try std.testing.expect(failing.has_induced_failure);
    const retry = try onlyJob(owner);
    const slice = try owner.slice(retry);
    try std.testing.expectEqual(.pending, retry.phase);
    try std.testing.expectEqual(job.key, retry.key);
    try std.testing.expectEqual(previous.authorized_cursor, slice.authorized_cursor);
    try std.testing.expectEqual(previous.cursor_bytes, slice.cursor_bytes);
    try std.testing.expect(try hasEvidence(owner, job.key));
    const paid = try owner.ledger(job.task);
    try std.testing.expectEqual(job.key, paid.outstanding);
    try std.testing.expect(paid.spent > prior.spent);
    const paused = try owner.pairState(job.pair.toPair());
    try std.testing.expectEqual(pair.incomplete, paused.incomplete);
    _ = try drain(&service);
    try std.testing.expect((try owner.ledger(job.task)).outstanding.empty());
    const done = try owner.pairState(job.pair.toPair());
    try std.testing.expectEqual(pair.agreements + 1, done.agreements);
}

fn foreignVerdict(verdict: Certification.Verdict) Certification.Verdict {
    var changed = verdict;
    switch (changed) {
        inline else => |*value| value.key.sequence +%= 1,
    }
    return changed;
}

test "native_certification. a slice verdict for another attempt closes the job as incomplete" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("foreign"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const job = try enqueueSteps(&namespace, &service);
    owner.frozen = owner.now() + 200 * std.time.ns_per_s;
    const pair = try owner.pairState(job.pair.toPair());
    owner.probe.slice_verdict = foreignVerdict;
    defer owner.probe.slice_verdict = null;
    for (0..16) |_| {
        _ = try fundedCertify(&service);
        if ((try owner.ledger(job.task)).outstanding.empty()) break;
    } else return error.ReplayDidNotFinish;
    const done = try owner.pairState(job.pair.toPair());
    try std.testing.expectEqual(pair.incomplete + 1, done.incomplete);
    try std.testing.expectEqual(pair.agreements, done.agreements);
    try std.testing.expect(!try hasEvidence(owner, job.key));
}

test "native_certification. a cursor that no longer authenticates closes the job as incomplete" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("tampered"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const job = try enqueueSteps(&namespace, &service);
    owner.frozen = owner.now() + 200 * std.time.ns_per_s;
    for (0..6) |_| {
        try std.testing.expect(try fundedCertify(&service));
        if ((try owner.slice(try onlyJob(owner))).cursor_bytes != 0) break;
    } else return error.ReplayDidNotAdvance;
    const pair = try owner.pairState(job.pair.toPair());
    const id = std.mem.asBytes(&job.key);
    const kind = @backingInt(certification.Kind.adaptive_cursor);
    const cursor = (try namespace.store.certification(a, kind, id)).?;
    defer a.free(cursor);
    cursor[cursor.len - 1] ^= 1;
    try namespace.store.begin();
    try namespace.store.putCertification(kind, id, cursor);
    try namespace.commit("test.cursor");
    try std.testing.expect(try fundedCertify(&service));
    try std.testing.expect((try owner.ledger(job.task)).outstanding.empty());
    const done = try owner.pairState(job.pair.toPair());
    try std.testing.expectEqual(pair.incomplete + 1, done.incomplete);
    try std.testing.expect(!try hasEvidence(owner, job.key));
}

test "native_certification. a truncated cursor closes the job as incomplete" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("truncated"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const job = try enqueueSteps(&namespace, &service);
    owner.frozen = owner.now() + 200 * std.time.ns_per_s;
    for (0..6) |_| {
        try std.testing.expect(try fundedCertify(&service));
        if ((try owner.slice(try onlyJob(owner))).cursor_bytes != 0) break;
    } else return error.ReplayDidNotAdvance;
    const pair = try owner.pairState(job.pair.toPair());
    const id = std.mem.asBytes(&job.key);
    const kind = @backingInt(certification.Kind.adaptive_cursor);
    const cursor = (try namespace.store.certification(a, kind, id)).?;
    defer a.free(cursor);
    try namespace.store.begin();
    try namespace.store.putCertification(kind, id, cursor[0 .. cursor.len - 1]);
    try namespace.commit("test.cursor");
    try std.testing.expect(try fundedCertify(&service));
    try std.testing.expect((try owner.ledger(job.task)).outstanding.empty());
    const done = try owner.pairState(job.pair.toPair());
    try std.testing.expectEqual(pair.incomplete + 1, done.incomplete);
    try std.testing.expect(!try hasEvidence(owner, job.key));
}

test "native_certification. a slice killed at an inherited CPU limit closes the job as incomplete" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("restricted"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const job = try enqueueSteps(&namespace, &service);
    owner.frozen = owner.now() + 200 * std.time.ns_per_s;
    const pair = try owner.pairState(job.pair.toPair());
    owner.probe.spin = 60 * std.time.ms_per_s;
    defer owner.probe.spin = 0;
    try std.testing.expect(try service.certify());
    const exhausted = try owner.slice(try onlyJob(owner));
    try std.testing.expectEqual(2 * slice_charge, exhausted.nanoseconds);
    owner.probe.cpu_limit = 1;
    defer owner.probe.cpu_limit = null;
    try std.testing.expect(try service.certify());
    try std.testing.expect((owner.probe.child_cpu orelse 0) >= std.time.ns_per_s / 2);
    try std.testing.expect((try owner.ledger(job.task)).outstanding.empty());
    const done = try owner.pairState(job.pair.toPair());
    try std.testing.expectEqual(pair.incomplete + 1, done.incomplete);
    try std.testing.expectEqual(pair.agreements, done.agreements);
    try std.testing.expect(!try hasEvidence(owner, job.key));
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

test "native_certification. draining a full probation refusal queue restores its capacity" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("drain"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    _ = try overflowSchedule(&service);
    try std.testing.expectEqual(certification.refusal_envelope, try drain(&service));
    try readmitRefusal(&service, excess_refusals);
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

test "native_certification. a superseding publication surrenders only its own subject right" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const path = try fixture.path("lost-settlement");
    const subject: certification.Subject = .{ .task = @splat(14), .work = @splat(8) };
    var namespace = try native.Namespace.open(a, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    try std.testing.expectEqual(null, try owner.adaptive(subject, any_pair, 10, 1));
    const funded = 1 + 10 * slice_charge;
    const choice = (try owner.adaptive(subject, any_pair, 10, funded)).?;
    const source = service.roots.source();
    const other: certification.Subject = .{ .task = subject.task };
    try std.testing.expectEqual(null, try owner.adaptive(other, any_pair, 1, funded + 100));
    try namespace.store.begin();
    defer namespace.store.rollback();
    try owner.settle(other, 1, null, source, null);
    try namespace.commit("test.other-subject");
    const reserved = try owner.ledger(subject.task);
    try std.testing.expectEqual(choice, reserved.outstanding);
    try std.testing.expectEqual(10, reserved.reserved);
    try namespace.store.begin();
    try owner.settle(subject, 1, null, source, null);
    namespace.store.rollback();
    try std.testing.expectEqual(reserved.outstanding, (try owner.ledger(subject.task)).outstanding);
    try namespace.store.begin();
    try owner.settle(subject, 1, null, source, null);
    try namespace.commit("test.superseded-selection");
    const returned = try owner.ledger(subject.task);
    try std.testing.expect(returned.outstanding.empty());
    try std.testing.expectEqual(0, returned.reserved);
    try std.testing.expectEqual(0, returned.spent);
    try std.testing.expectEqual(reserved.selections, returned.selections);
}

const raw_kosmos = @import("kosmos");

fn planBuilds(service: *OwnerService) u64 {
    return raw_kosmos.Diagnostics.checkStatistics(service.workChecks()).plans.builds;
}

fn listDocument(owned: *Owned, scratch: std.mem.Allocator) ![]u8 {
    return native.source_records.encode(scratch, try workspace_sources.listLength(&owned.builder));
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

fn selectedPolicy(service: *OwnerService, roots: *[1][32]u8) void {
    service.profile.semantic_construction = .{
        .roots = roots,
        .checkers = &.{raw_kosmos.Compiler.checker_identity},
        .guard = true,
    };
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

fn finishWork(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    started: Started,
    first: usize,
) ![]const u8 {
    for (first..first + 128) |turn| {
        const current = try service.workspaceWork(scratch, started.task, started.work);
        if (current.value.terminal()) {
            const result = current.value.result orelse return error.WorkFailed;
            return service.namespace.store.object(scratch, result, null);
        }
        try advanceWork(service, scratch, started, turn);
    }
    return error.WorkDidNotFinish;
}

fn selectedWork(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    started: Started,
    name: []const u8,
    program: [32]u8,
    runtime: [32]u8,
) !Started {
    const base = try service.workspaceWork(scratch, started.task, started.work);
    const input = base.value.input_value orelse return error.MissingInput;
    const reply = try service.workspaceCommand(scratch, name, started.task, .{ .work = .{
        .start = .{
            .program = try workspace_support.workspaceRef(scratch, .program, program),
            .input = .{
                .reference = try workspace_support.workspaceRef(scratch, .value, input.digest),
            },
            .policy = .{},
            .runtime = .{
                .selected = try workspace_support.workspaceRef(scratch, .runtime, runtime),
            },
        },
    } });
    if (reply.disposition != .observed) return error.SelectedStartRejected;
    const observed = reply.observation_json.bytes;
    const json = (try native.json.parseAsset(scratch, observed, observed.len)).value;
    const ref = try native.values.fromJson(
        protean.contracts.workspace.Ref,
        scratch,
        json.object.get("work") orelse return error.MissingWork,
    );
    var work: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&work, ref.id.bytes);
    return .{ .task = started.task, .work = work };
}

const Specialized = struct { base: Started, program: [32]u8, runtime: [32]u8 };

fn specializedAgent(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    document: []const u8,
    roots: *[1][32]u8,
    index: usize,
) !Specialized {
    const submitted = try service.submit(scratch, try label(scratch, "agent", index), .{ 25, 5 });
    const task = submitted.receipt.task;
    var diagnostic: native.program_construction.Diagnostic = .{};
    const built = try service.workspaceBuild(
        scratch,
        try label(scratch, "build", index),
        task,
        document,
        &diagnostic,
    );
    const program = built.receipt.workspace.?;
    const input = try listInput(scratch, 64);
    const base = try service.workspaceStart(
        scratch,
        try label(scratch, "base", index),
        task,
        program,
        input,
        .{},
    );
    const specialized = try service.workspaceSpecialize(
        scratch,
        try label(scratch, "specialize", index),
        task,
        program,
    );
    const cached = service.runtime_cache.latest() orelse return error.MissingRuntime;
    roots[0] = try service.roots.host().approvedRootIdentity(cached.artifact);
    return .{
        .base = .{ .task = task, .work = base.receipt.workspace.? },
        .program = program,
        .runtime = specialized.receipt.workspace.?,
    };
}

fn settlePreparation(service: *OwnerService, subject: native.workspace.Subject) !void {
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
    while (service.preparations.blocks(subject)) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
            return error.PreparationDidNotFinish;
        _ = try service.preparations.advance();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "native_concurrency. a held plan lets another subject run and is adopted by lookup" {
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
    try heldPlanBuild(&service, &owned, arena.allocator());
}

fn heldPlanBuild(service: *OwnerService, owned: *Owned, scratch: std.mem.Allocator) !void {
    var roots: [1][32]u8 = .{@splat(0)};
    selectedPolicy(service, &roots);
    const peer = try startWorkspace(service, owned, scratch);
    const task = (try service.submit(scratch, "specializing", .{ 25, 5 })).receipt.task;
    var diagnostic: native.program_construction.Diagnostic = .{};
    const document = try listDocument(owned, scratch);
    const built = try service.workspaceBuild(scratch, "build-held", task, document, &diagnostic);
    const program = built.receipt.workspace.?;
    const input = try listInput(scratch, 32);
    const base = try service.workspaceStart(scratch, "start-held", task, program, input, .{});
    const builds = planBuilds(service);
    var hold: Jobs.Hold = .{ .point = .building };
    service.preparations.probe.hold = &hold;
    defer {
        service.preparations.probe.hold = null;
        hold.drain();
    }
    const subject: native.workspace.Subject = .{ .task = task };
    service.preparations.current = subject;
    const pending = service.workspaceSpecialize(scratch, "specialize-held", task, program);
    service.preparations.current = null;
    try std.testing.expectError(error.PreparationPending, pending);
    _ = try service.preparations.advance();
    try hold.reached(300);
    try advanceWork(service, scratch, peer, 0);
    try std.testing.expect(service.preparations.blocks(subject));
    try std.testing.expectEqual(builds, planBuilds(service));
    hold.release();
    try settlePreparation(service, subject);
    const specialized = try service.workspaceSpecialize(scratch, "specialize-held", task, program);
    try std.testing.expectEqual(builds + 1, planBuilds(service));
    const hits = planHits(service);
    const cached = service.runtime_cache.latest() orelse return error.MissingRuntime;
    roots[0] = try service.roots.host().approvedRootIdentity(cached.artifact);
    const started: Started = .{ .task = task, .work = base.receipt.workspace.? };
    const runtime = specialized.receipt.workspace.?;
    const selected = try selectedWork(service, scratch, started, "held-start", program, runtime);
    try advanceWork(service, scratch, selected, 1);
    try std.testing.expectEqual(builds + 1, planBuilds(service));
    try std.testing.expect(planHits(service) > hits);
    const active = service.residents.active orelse return error.MissingResident;
    try std.testing.expectEqualDeep(selected.work, active.subject.work);
}

fn planHits(service: *OwnerService) u64 {
    return raw_kosmos.Diagnostics.checkStatistics(service.workChecks()).plans.hits;
}

test "native_concurrency. subjects alternating within the bound reopen and admit nothing" {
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
    try alternatingResidents(&service, &owned, arena.allocator());
}

fn alternatingResidents(service: *OwnerService, owned: *Owned, scratch: std.mem.Allocator) !void {
    var roots: [1][32]u8 = .{@splat(0)};
    selectedPolicy(service, &roots);
    const document = try listDocument(owned, scratch);
    const admissions = service.execution_runtime_admissions;
    var works: [2]Started = undefined;
    for (&works, 0..) |*work, index| {
        const agent = try specializedAgent(service, scratch, document, &roots, index);
        const name = try label(scratch, "selected", index);
        work.* = try selectedWork(service, scratch, agent.base, name, agent.program, agent.runtime);
    }
    try std.testing.expectEqual(admissions + 1, service.execution_runtime_admissions);
    const releases = service.scheduling.resident_releases;
    const opens = service.scheduling.resident_opens;
    for (0..100) |turn| try advanceWork(service, scratch, works[turn % 2], turn);
    try std.testing.expectEqual(releases, service.scheduling.resident_releases);
    try std.testing.expectEqual(opens, service.scheduling.resident_opens);
    try std.testing.expectEqual(admissions + 1, service.execution_runtime_admissions);
}

test "native_concurrency. a full resident table parks the oldest without an open attempt" {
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
    try boundedResidents(&service, &owned, arena.allocator());
}

fn boundedResidents(service: *OwnerService, owned: *Owned, scratch: std.mem.Allocator) !void {
    service.residents.limit = 3;
    const attempted = try parkWorkspaceTurn(service, owned);
    const opened = (service.residents.active orelse return error.MissingResident).driver;
    try std.testing.expect(opened.attemptOpen());
    var diagnostic: native.program_construction.Diagnostic = .{};
    const document = try listDocument(owned, scratch);
    const task = attempted.task;
    const built = try service.workspaceBuild(scratch, "build-bounded", task, document, &diagnostic);
    const program = built.receipt.workspace.?;
    var works: [3]Started = undefined;
    works[0] = try listWork(service, scratch, task, program, 1);
    works[1] = try listWork(service, scratch, task, program, 2);
    const evicted = try service.namespace.store.recordBytes(
        scratch,
        "workspace_work",
        works[0].work,
        works[0].task,
    ) orelse return error.MissingWork;
    const kept = (service.residents.active orelse return error.MissingResident).driver;
    works[2] = try listWork(service, scratch, task, program, 3);
    try advanceWork(service, scratch, works[2], 0);
    try std.testing.expectEqual(service.residents.limit, service.residents.count + 1);
    const second = service.residents.owner(.{ .task = works[1].task, .work = works[1].work }) orelse
        return error.SecondParked;
    try std.testing.expectEqual(kept, service.residents.entries[second].active.driver);
    const held = service.residents.owner(.{ .task = attempted.task, .work = attempted.work }) orelse
        return error.AttemptParked;
    try std.testing.expectEqual(opened, service.residents.entries[held].active.driver);
    try std.testing.expect(service.residents.owner(.{
        .task = works[0].task,
        .work = works[0].work,
    }) == null);
    const unchanged = try service.namespace.store.recordBytes(
        scratch,
        "workspace_work",
        works[0].work,
        works[0].task,
    ) orelse return error.MissingWork;
    try std.testing.expectEqualSlices(u8, evicted, unchanged);
    _ = try drain(service);
    try settleParkedTurn(service, attempted);
    const reopened = try finishWork(service, scratch, works[0], 100);
    const finished = try finishWork(service, scratch, works[1], 300);
    try std.testing.expectEqualSlices(u8, finished, reopened);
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

const Switching = native.testing.realization;
const RealizeCommand = @FieldType(protean.contracts.workspace.Work, "realize");

fn realizeCommand(
    scratch: std.mem.Allocator,
    work: native.workspace.Work,
    runtime: [32]u8,
) !RealizeCommand {
    return .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, work.id),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .realization_revision = work.realization_revision,
        .runtime = .{ .selected = try workspace_support.workspaceRef(scratch, .runtime, runtime) },
    };
}

fn realizeDeferred(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    issuer: native.workspace.Subject,
    name: []const u8,
    command: RealizeCommand,
) !native.tasks.Admission {
    service.preparations.current = issuer;
    defer service.preparations.current = null;
    return service.workspaceRealize(scratch, name, issuer.task, command);
}

fn settleRealization(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    subject: native.workspace.Subject,
) !void {
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
    while (service.realizations.blocks(subject)) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
            return error.RealizationDidNotFinish;
        _ = service.serveRealizations(scratch);
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

fn soleRealization(service: *OwnerService) !*Switching.Job {
    var found: ?*Switching.Job = null;
    for (service.realizations.jobs) |slot| if (slot) |job| {
        if (found != null) return error.ManyRealizations;
        found = job;
    };
    return found orelse error.MissingRealization;
}

fn awaitJob(job: *Switching.Job) !void {
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 10_000;
    while (!job.finished()) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
            return error.RealizationDidNotFinish;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

fn awaitQueued(service: *OwnerService, count: usize) !void {
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
    while (service.realizations.queued() < count) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
            return error.RealizationDidNotPublish;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

const SwitchFixture = struct {
    owned: Owned,
    namespace: native.Namespace,
    service: OwnerService,
    arena: std.heap.ArenaAllocator,
    roots: [1][32]u8,
    live: bool,

    fn init(self: *SwitchFixture) !void {
        self.roots = .{@splat(0)};
        self.live = true;
        try self.owned.init(std.testing.allocator);
        errdefer self.owned.deinit();
        self.namespace =
            try native.Namespace.open(self.owned.parent, std.testing.io, self.owned.path);
        errdefer expectCleanup(self.namespace.close());
        self.service = try self.owned.service(&self.namespace);
        self.arena = .init(self.owned.parent);
        selectedPolicy(&self.service, &self.roots);
    }

    fn deinit(self: *SwitchFixture) void {
        if (self.live) expectCleanup(self.service.close(self.owned.parent));
        expectCleanup(self.namespace.close());
        self.arena.deinit();
        self.owned.deinit();
    }

    fn reopen(self: *SwitchFixture) !void {
        expectCleanup(self.service.close(self.owned.parent));
        self.live = false;
        expectCleanup(self.namespace.close());
        self.namespace =
            try native.Namespace.open(self.owned.parent, std.testing.io, self.owned.path);
        self.service = try self.owned.service(&self.namespace);
        self.live = true;
        selectedPolicy(&self.service, &self.roots);
    }

    fn agent(self: *SwitchFixture, index: usize) !Specialized {
        const scratch = self.arena.allocator();
        const document = try listDocument(&self.owned, scratch);
        return specializedAgent(&self.service, scratch, document, &self.roots, index);
    }

    fn work(self: *SwitchFixture, started: Started) !native.workspace.Work {
        const scratch = self.arena.allocator();
        return (try self.service.workspaceWork(scratch, started.task, started.work)).value;
    }
};

test "native_certification. runtime receipts and pages describe a work trace refusal" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = &fixture.service;
    const a = fixture.arena.allocator();
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(service, a, task, true);
    _ = try drain(service);
    const start = try service.workspaceStart(a, "yield", task, program, &.{}, .{
        .stop = .terminal,
        .continuation = .explicit_only,
    });
    const plain: Started = .{ .task = task, .work = start.receipt.workspace.? };
    const hooks: contracts.workspace.RuntimeHooks = .{ .control = true, .storage = true };
    const built = try service.workspaceSpecializeWithHooks(a, "hooks", task, program, hooks);
    const cached = service.runtime_cache.latest() orelse return error.MissingRuntime;
    fixture.roots[0] = try service.roots.host().approvedRootIdentity(cached.artifact);
    const runtime = built.receipt.workspace.?;
    const replay = try service.workspaceCommand(a, "hooks", task, .{
        .program = .{ .specialize = .{
            .program = try workspace_support.workspaceRef(a, .program, program),
            .hooks = hooks,
        } },
    });
    const bytes = replay.observation_json.bytes;
    const receipt = (try native.json.parseAsset(a, bytes, bytes.len)).value;
    try std.testing.expect(receipt.object.get("replayed").?.bool);
    const policy = try native.json.text(receipt.object.get("trace_failure_policy").?);
    try std.testing.expectEqualStrings(
        "A Kosmos refusal rejects a start or preserves the work's last committed guest cut. " ++
            "Storage failure after publication fences the owner.",
        policy,
    );
    const ref = try workspace_support.workspaceRef(a, .runtime, runtime);
    const inspect = try service.workspaceCommand(a, "inspect", task, .{
        .program = .{ .inspect = .{ .target = .{ .program = ref }, .page = .{} } },
    });
    const read = inspect.observation_json.bytes;
    const page = (try native.json.parseAsset(a, read, read.len)).value;
    const body = try native.json.text(page.object.get("text").?);
    const row = (try native.json.parseAsset(a, body, body.len)).value;
    try std.testing.expectEqualStrings(policy, try native.json.text(
        row.object.get("trace_failure_policy").?,
    ));
    const selected = try selectedWork(service, a, plain, "traced", program, runtime);
    const before = try fixture.work(selected);
    try std.testing.expect(before.runtime_trace != null);
    evaluator.kosmos_refusals = .{ .site = .capsule, .err = error.InvalidInput, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    try advanceWork(service, a, selected, 1);
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const after = try fixture.work(selected);
    try std.testing.expectEqual(.publication_refused, after.blocker.?);
    try std.testing.expectEqualDeep(before.checkpoint, after.checkpoint);
    try std.testing.expectEqualDeep(before.runtime_trace, after.runtime_trace);
    try service.namespace.barrier();
    try service.validateWorkspace(a, task);
}

test "native_concurrency. a switch queued before session detach is delivered once" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const service = &fixture.service;
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(a, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    const id = "approve-detached";
    {
        var session = try native.Session(OwnerTypes).init(service);
        defer expectCleanup(session.deinit());
        try std.testing.expectError(
            error.PreparationPending,
            realizeDeferred(service, a, issuer, id, command),
        );
        try awaitQueued(service, 1);
        try std.testing.expectEqual(.none, try session.collect(a, false));
        var wake = [_]std.posix.pollfd{
            .{ .fd = session.wakeHandle(), .events = std.posix.POLL.IN, .revents = 0 },
        };
        try std.testing.expectEqual(0, try std.posix.poll(&wake, 0));
        const start = std.Io.Clock.awake.now(std.testing.io);
        try session.idleWait(.fromSeconds(5));
        const elapsed = start.durationTo(std.Io.Clock.awake.now(std.testing.io));
        try std.testing.expect(elapsed.toMilliseconds() < 4500);
        try std.testing.expectEqual(1, service.realizations.queued());
    }
    const job = try soleRealization(service);
    try std.testing.expectEqual(.progressed, try service.pump(a));
    try awaitJob(job);
    const first = try service.workspaceRealize(a, id, issuer.task, command);
    try std.testing.expect(!first.replayed);
    const again = try service.workspaceRealize(a, id, issuer.task, command);
    try std.testing.expect(again.replayed);
    try std.testing.expectEqualDeep(first.receipt, again.receipt);
    const after = try fixture.work(agent.base);
    try std.testing.expectEqual(before.realization_revision + 1, after.realization_revision);
}

test "native_certification. E5 C10 Session.idleWait wakes immediately for finished realization" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const service = &fixture.service;
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(a, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    var session = try native.Session(OwnerTypes).init(service);
    defer expectCleanup(session.deinit());
    try std.testing.expectError(
        error.PreparationPending,
        realizeDeferred(service, a, issuer, "e5-c10-realize", command),
    );
    try awaitQueued(service, 1);
    const job = try soleRealization(service);
    try std.testing.expectEqual(.progressed, try session.advance(a));
    try awaitJob(job);
    try std.testing.expectEqual(.none, try session.collect(a, false));
    const start = std.Io.Clock.awake.now(std.testing.io);
    try session.idleWait(.fromSeconds(5));
    const elapsed = start.durationTo(std.Io.Clock.awake.now(std.testing.io));
    try std.testing.expect(elapsed.toMilliseconds() < 4000);
}

test "native_concurrency. each direct pump commits one switch queued before detach" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const service = &fixture.service;
    const agents = [_]Specialized{ try fixture.agent(0), try fixture.agent(1) };
    const ids = [_][]const u8{ "approve-first", "approve-second" };
    var commands: [agents.len]RealizeCommand = undefined;
    {
        var session = try native.Session(OwnerTypes).init(service);
        defer expectCleanup(session.deinit());
        for (agents, ids, &commands) |agent, id, *command| {
            command.* = try realizeCommand(a, try fixture.work(agent.base), agent.runtime);
            const issuer: native.workspace.Subject = .{ .task = agent.base.task };
            try std.testing.expectError(
                error.PreparationPending,
                realizeDeferred(service, a, issuer, id, command.*),
            );
        }
        try awaitQueued(service, agents.len);
    }
    for (1..agents.len + 1) |count| {
        try std.testing.expectEqual(.progressed, try service.pump(a));
        var changed: usize = 0;
        for (agents, commands) |agent, command| {
            const work = try fixture.work(agent.base);
            if (work.realization_revision == command.realization_revision) continue;
            try std.testing.expectEqual(
                command.realization_revision + 1,
                work.realization_revision,
            );
            changed += 1;
        }
        try std.testing.expectEqual(count, changed);
        try std.testing.expectEqual(agents.len - count, service.realizations.queued());
    }
    for (service.realizations.jobs) |slot| if (slot) |job| try awaitJob(job);
    for (agents, ids, commands) |agent, id, command| {
        const first = try service.workspaceRealize(a, id, agent.base.task, command);
        try std.testing.expect(!first.replayed);
        const again = try service.workspaceRealize(a, id, agent.base.task, command);
        try std.testing.expect(again.replayed);
        try std.testing.expectEqualDeep(first.receipt, again.receipt);
    }
}

test "native_concurrency. a held realization lets another subject run and switches once" {
    var hold: Jobs.Hold = .{ .point = .started };
    defer hold.drain();
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const service = &fixture.service;
    const peer = try startWorkspace(service, &fixture.owned, scratch);
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    service.realizations.probe.hold = &hold;
    defer hold.release();
    try std.testing.expectError(
        error.PreparationPending,
        realizeDeferred(service, scratch, issuer, "approve-held", command),
    );
    try hold.reached(300);
    try std.testing.expect(service.realizations.blocks(issuer));
    try std.testing.expect(service.realizations.blocks(.{
        .task = agent.base.task,
        .work = agent.base.work,
    }));
    try advanceWork(service, scratch, peer, 0);
    try std.testing.expectEqualDeep(before, try fixture.work(agent.base));
    hold.release();
    try settleRealization(service, scratch, issuer);
    const admitted = try realizeDeferred(service, scratch, issuer, "approve-held", command);
    try std.testing.expect(!admitted.replayed);
    const after = try fixture.work(agent.base);
    try std.testing.expectEqual(before.realization_revision + 1, after.realization_revision);
    try std.testing.expect(after.runtime != null);
    const replayed = try service.workspaceRealize(scratch, "approve-held", issuer.task, command);
    try std.testing.expect(replayed.replayed);
    try advanceWork(service, scratch, agent.base, 1);
    const turned = try fixture.work(agent.base);
    try std.testing.expectEqual(after.execution_revision + 1, turned.execution_revision);
}

const SwitchOracle = struct {
    a: std.mem.Allocator,
    source: []u8 = &.{},
    target: []u8 = &.{},

    fn owner(self: *SwitchOracle) raw_kosmos.Capsule.SwitchOwner {
        return .{ .context = self, .publish = publish };
    }

    fn publish(
        context: *anyopaque,
        _: raw_kosmos.Capsule.Binding,
        source: []const u8,
        target: []const u8,
    ) raw_kosmos.Capsule.SwitchDecision {
        const self: *SwitchOracle = @ptrCast(@alignCast(context));
        self.source = self.a.dupe(u8, source) catch return .rejected;
        self.target = self.a.dupe(u8, target) catch return .rejected;
        return .rejected;
    }
};

test "native_concurrency. a realized switch stores the capsules of the in-place switch" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const service = &fixture.service;
    const agent = try fixture.agent(0);
    const host = service.recordingHost();
    const target = try host.copyRuntime(service.runtime_cache.latest().?.artifact);
    defer expectCleanup(host.releaseRuntime(target));
    try advanceWork(service, scratch, agent.base, 0);
    const work = try fixture.work(agent.base);
    const driver = (service.residents.active orelse return error.MissingResident).driver.work;
    var oracle: SwitchOracle = .{ .a = scratch };
    const decision = try driver.realize(target, .{
        .execution = work.id,
        .custody = native.testing.digest(&work.task),
        .publication = .{ .digest = work.checkpoint.digest, .bytes = work.checkpoint.bytes },
    }, oracle.owner());
    try std.testing.expectEqual(.rejected, decision);
    try std.testing.expect(oracle.target.len != 0);
    const command = try realizeCommand(scratch, work, agent.runtime);
    _ = try service.workspaceRealize(scratch, "approve-serial", agent.base.task, command);
    const store = &service.namespace.store;
    const after = try fixture.work(agent.base);
    try std.testing.expectEqualSlices(
        u8,
        oracle.target,
        try store.object(scratch, after.runtime_capsule.?, null),
    );
    try std.testing.expectEqualSlices(u8, oracle.source, try store.object(scratch, .{
        .digest = native.testing.digest(oracle.source),
        .bytes = oracle.source.len,
    }, null));
}

const ShutdownOrder = enum { closed_first, queued_first };

fn shutdownRace(order: ShutdownOrder) !void {
    var hold: Jobs.Hold = .{ .point = .publishing };
    defer hold.drain();
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const service = &fixture.service;
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    service.realizations.probe.hold = &hold;
    defer hold.release();
    try std.testing.expectError(
        error.PreparationPending,
        realizeDeferred(service, scratch, issuer, "approve-shutdown", command),
    );
    try hold.reached(300);
    const job = try soleRealization(service);
    switch (order) {
        .closed_first => {
            try std.testing.expectEqual(0, service.realizations.queued());
            service.realizations.close();
            hold.release();
        },
        .queued_first => {
            hold.release();
            try awaitQueued(service, 1);
            service.realizations.close();
        },
    }
    awaitJob(job) catch |err| {
        _ = service.serveRealizations(scratch);
        return err;
    };
    try std.testing.expectEqual(.rejected, job.outcome.decided.decision);
    try std.testing.expectEqual(error.Shutdown, job.outcome.decided.failure.?);
    const io = std.testing.io;
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    try service.park(scratch);
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - started < 5_000);
    try std.testing.expectEqualDeep(before, try fixture.work(agent.base));
}

test "native_concurrency. a switch enqueued after shutdown closes is rejected without waiting" {
    try shutdownRace(.closed_first);
}

test "native_concurrency. a switch queued before shutdown is rejected before the join" {
    try shutdownRace(.queued_first);
}

const Race = enum { revision, policy, cancel };

fn applyRace(fixture: *SwitchFixture, race: Race, agent: Specialized) !void {
    const scratch = fixture.arena.allocator();
    const service = &fixture.service;
    switch (race) {
        .revision => try advanceWork(service, scratch, agent.base, 50),
        .policy => fixture.roots[0] = @splat(0),
        .cancel => _ = try service.requestCancel(
            scratch,
            "race-cancel",
            agent.base.task,
            "race",
        ),
    }
}

fn raceRejection(race: Race, during: bool) ![]const u8 {
    var hold: Jobs.Hold = .{ .point = .started };
    defer hold.drain();
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const service = &fixture.service;
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    if (during) {
        service.realizations.probe.hold = &hold;
        defer hold.release();
        try std.testing.expectError(
            error.PreparationPending,
            realizeDeferred(service, scratch, issuer, "approve-race", command),
        );
        try hold.reached(300);
        try applyRace(&fixture, race, agent);
        hold.release();
        try settleRealization(service, scratch, issuer);
        try std.testing.expectEqual(@as(u64, 1), service.realizations.stale);
    } else try applyRace(&fixture, race, agent);
    const rejected = realizeDeferred(service, scratch, issuer, "approve-race", command);
    const after = try fixture.work(agent.base);
    try std.testing.expectEqual(before.realization_revision, after.realization_revision);
    try std.testing.expectEqualDeep(before.runtime, after.runtime);
    if (rejected) |_| return error.RaceSwitched else |err| return @errorName(err);
}

fn expectRaceRejection(race: Race) !void {
    const first = try raceRejection(race, false);
    const second = try raceRejection(race, true);
    errdefer std.debug.print("{s}: {s} then {s}\n", .{ @tagName(race), first, second });
    try std.testing.expectEqualStrings(first, second);
}

test "native_concurrency. a realization raced by a revision gives the revision's rejection first" {
    try expectRaceRejection(.revision);
}

test "native_concurrency. a realization raced by a policy revocation gives its rejection first" {
    try expectRaceRejection(.policy);
}

test "native_concurrency. a realization raced by a cancel gives the cancel's rejection first" {
    try expectRaceRejection(.cancel);
}

test "native_concurrency. a realization stopped before its switch keeps the stored work" {
    var hold: Jobs.Hold = .{ .point = .publishing };
    defer hold.drain();
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    fixture.service.realizations.probe.hold = &hold;
    defer hold.release();
    try std.testing.expectError(
        error.PreparationPending,
        realizeDeferred(&fixture.service, scratch, issuer, "approve-stopped", command),
    );
    try hold.reached(300);
    fixture.service.realizations.close();
    hold.release();
    try fixture.service.park(scratch);
    try fixture.reopen();
    try std.testing.expectEqualDeep(before, try fixture.work(agent.base));
    _ = try fixture.service.workspaceRealize(scratch, "approve-stopped", issuer.task, command);
    const after = try fixture.work(agent.base);
    try std.testing.expectEqual(before.realization_revision + 1, after.realization_revision);
}

test "native_concurrency. a realization running at park is abandoned and switches after reopen" {
    var hold: Jobs.Hold = .{ .point = .started, .release_seconds = 10 };
    defer hold.drain();
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const io = std.testing.io;
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    fixture.service.realizations.probe.hold = &hold;
    defer hold.release();
    try std.testing.expectError(
        error.PreparationPending,
        realizeDeferred(&fixture.service, scratch, issuer, "approve-abandoned", command),
    );
    try hold.reached(300);
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    try fixture.service.park(scratch);
    const parked = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    hold.release();
    try std.testing.expect(parked < 5_000);
    try fixture.reopen();
    try std.testing.expectEqualDeep(before, try fixture.work(agent.base));
    _ = try fixture.service.workspaceRealize(scratch, "approve-abandoned", issuer.task, command);
    const after = try fixture.work(agent.base);
    try std.testing.expectEqual(before.realization_revision + 1, after.realization_revision);
    hold.drain();
    try std.testing.expect(hold.shutdown_rejected);
}

test "native_concurrency. a committed switch reopens from the capsule the store holds" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    _ = try fixture.service.workspaceRealize(scratch, "approve-kept", agent.base.task, command);
    const committed = try fixture.work(agent.base);
    try fixture.reopen();
    const reopened = try fixture.work(agent.base);
    try std.testing.expectEqualDeep(committed, reopened);
    const capsule = reopened.runtime_capsule orelse return error.MissingCapsule;
    _ = try fixture.service.namespace.store.object(scratch, capsule, null);
    try advanceWork(&fixture.service, scratch, agent.base, 0);
    const turned = try fixture.work(agent.base);
    try std.testing.expectEqual(committed.execution_revision + 1, turned.execution_revision);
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

fn finishVerified(service: anytype, parent: std.mem.Allocator, task: [16]u8) !void {
    for (0..256) |_| {
        try pumpOnce(service, parent);
        try awaitVerifier(service);
        var value = try service.task(parent, task);
        defer value.deinit();
        if (value.value.terminal()) return;
    }
    return error.UnfinishedTask;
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

fn burnOwner(owner: *certification.Owner, nanoseconds: u64) u64 {
    const io = owner.io;
    const begun = std.Io.Clock.cpu_thread.now(io).nanoseconds;
    var spin: u64 = 0;
    while (std.Io.Clock.cpu_thread.now(io).nanoseconds - begun < nanoseconds) spin +%= 1;
    std.mem.doNotOptimizeAway(spin);
    return @intCast(std.Io.Clock.cpu_thread.now(io).nanoseconds - begun);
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

test "native_certification. a held probation replay lets peers publish and polls one run" {
    const parent = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("held-replay");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    _ = try complete(service, parent, "replayed", text("replayed"));
    const target = try firstProbation(owner);
    const pair = target.pair.toPair();
    const before = try owner.pairState(pair);
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try std.testing.expect(try service.certify());
    try VerifyHold.reached();
    const issued = (try jobRow(owner, target.key)).?;
    try std.testing.expectEqual(.running, issued.phase);
    try std.testing.expectEqual(owner.epoch, issued.epoch);
    for (0..16) |_| _ = try service.certify();
    try std.testing.expectEqual(issued, (try jobRow(owner, target.key)).?);
    _ = try complete(service, parent, "replayed-again", text("replayed-again"));
    _ = try complete(service, parent, "peer", text("peer"));
    try std.testing.expect(owner.verifier.running());
    try std.testing.expectEqual(issued, (try jobRow(owner, target.key)).?);
    VerifyHold.release();
    try awaitVerifier(service);
    try std.testing.expectEqual(null, try jobRow(owner, target.key));
    const after = try owner.pairState(pair);
    try std.testing.expectEqual(before.agreements + 1, after.agreements);
    try std.testing.expect(after.replay_nanoseconds > before.replay_nanoseconds);
    try std.testing.expect(after.publications >= before.publications + 2);
}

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

test "native_certification. an asynchronous slice charges its child, not other owner work" {
    var held: VerifierFixture = undefined;
    try held.init("async-meter");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    const job = try enqueueSteps(&held.namespace, service);
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    owner.probe.spin = 400;
    const opened = try owner.ledger(job.task);
    const children = childCpu();
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try std.testing.expect(try service.certify());
    try VerifyHold.reached();
    const reserved = try owner.ledger(job.task);
    const burned = burnOwner(owner, 600 * std.time.ns_per_ms);
    VerifyHold.release();
    try awaitVerifier(service);
    const child = childCpu() - children;
    const settled = try owner.ledger(job.task);
    const recorded = (settled.spent + settled.overrun) - (opened.spent + opened.overrun);
    try std.testing.expect(child >= 400 * std.time.ns_per_ms);
    if (recorded < child or recorded - child >= burned) {
        std.debug.print("recorded {d} ns, child {d} ns, owner {d} ns, reserved {d} ns\n", .{
            recorded,
            child,
            burned,
            reserved.spent - opened.spent,
        });
        return error.ReplayCostMisattributed;
    }
}

const SliceRun = struct {
    held: VerifierFixture,
    session: native.Session(Types),
    job: certification.Job,

    fn init(self: *SliceRun, name: []const u8) !void {
        try self.held.init(name);
        errdefer self.held.deinit();
        self.job = try enqueueSteps(&self.held.namespace, &self.held.service);
        self.session = try native.Session(Types).init(&self.held.service);
    }

    fn deinit(self: *SliceRun) void {
        expectCleanup(self.session.deinit());
        self.held.deinit();
    }

    fn issue(self: *SliceRun) !void {
        const owner = self.held.service.certifier.?;
        owner.probe.completed_cursor = false;
        const job = try onlyJob(owner);
        const grant = try owner.slice(job);
        const balance = try owner.ledger(job.task);
        owner.frozen = owner.now() + 10 * (grant.nanoseconds -| balance.available());
        defer owner.probe.setup = 0;
        try std.testing.expect(try self.held.service.certify());
    }

    fn settled(self: *SliceRun) !bool {
        try awaitVerifier(&self.held.service);
        const jobs = try self.held.service.certifier.?.jobs(std.testing.allocator);
        defer std.testing.allocator.free(jobs);
        return jobs.len == 0;
    }

    fn heldOrFinished(self: *SliceRun) !bool {
        const owner = self.held.service.certifier.?;
        const io = std.testing.io;
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
        while (owner.verifier.running()) {
            if (VerifyHold.entered.load(.acquire) != 0) return true;
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
                return error.VerifierDidNotFinish;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return false;
    }

    fn closeHeld(self: *SliceRun, mismatch: bool, before_child: bool) !void {
        const owner = self.held.service.certifier.?;
        const pair = self.job.pair.toPair();
        const before = try owner.pairState(pair);
        const issued = try onlyJob(owner);
        const right = try owner.slice(issued);
        try std.testing.expect(owner.verifier.running());
        try std.testing.expectEqual(.running, issued.phase);
        try std.testing.expectEqual(self.job.key, issued.key);
        try std.testing.expect(issued.charged != 0);
        const store = &self.held.namespace.store;
        try store.begin();
        errdefer store.rollback();
        try owner.close(self.job.task);
        try self.held.namespace.commit("test.close-during-replay");
        const closed = try owner.ledger(self.job.task);
        try std.testing.expect(closed.closed != 0);
        try std.testing.expectEqual(issued.key, closed.outstanding);
        if (mismatch) owner.probe.slice_verdict = mismatched;
        defer owner.probe.slice_verdict = null;
        VerifyHold.release();
        const done = try self.settled();
        const after = try owner.pairState(pair);
        const balance = try owner.ledger(self.job.task);
        try std.testing.expectEqual(before.agreements, after.agreements);
        try std.testing.expectEqual(before.incomplete, after.incomplete);
        try std.testing.expectEqual(closed.lost, balance.lost);
        try std.testing.expectEqual(@intFromBool(mismatch), after.fenced);
        const fences = try owner.fences(std.testing.allocator);
        defer std.testing.allocator.free(fences);
        try std.testing.expectEqual(@as(usize, @intFromBool(mismatch)), fences.len);
        if (done) return std.testing.expect(balance.outstanding.empty());
        try std.testing.expect(before_child and !owner.probe.completed_cursor);
        try std.testing.expectEqual(issued.key, balance.outstanding);
        const pending = try onlyJob(owner);
        try std.testing.expectEqual(issued.key, pending.key);
        try std.testing.expectEqual(.pending, pending.phase);
        try std.testing.expectEqual(0, pending.charged);
        const retry = try owner.slice(pending);
        try std.testing.expectEqual(right.authorized_cursor, retry.authorized_cursor);
        try std.testing.expectEqual(right.cursor_bytes, retry.cursor_bytes);
        try std.testing.expect(retry.nanoseconds >= right.nanoseconds);
        try std.testing.expect(retry.stalls >= right.stalls);
    }
};

const SliceSetup = struct {
    threadlocal var spent: u64 = 0;
    threadlocal var cost: u64 = 0;

    fn now(context: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        if (clock != .cpu_thread) return std.testing.io.vtable.now(context, clock);
        return .{ .nanoseconds = spent };
    }

    fn commit(_: *Store, transition: []const u8) anyerror!void {
        if (std.mem.eql(u8, transition, "certification.slice")) spent += cost;
    }

    fn issue(run: *SliceRun, cost_ns: u64) !?u64 {
        const owner = run.held.service.certifier.?;
        const store = &run.held.namespace.store;
        const prior = owner.io.vtable;
        var table = prior.*;
        table.now = now;
        spent = 0;
        cost = cost_ns;
        owner.io.vtable = &table;
        defer owner.io.vtable = prior;
        store.observe_transition = commit;
        defer store.observe_transition = null;
        try run.issue();
        try std.testing.expectEqual(cost_ns, spent);
        for (owner.verifier.active()) |slot| if (slot) |job| return job.input.cpu_us;
        return null;
    }
};

fn checkSliceLaunch(cost_ns: u64, retained: bool) !void {
    var run: SliceRun = undefined;
    try run.init("slice-setup");
    defer run.deinit();
    if (retained) try retainAdaptiveCursor(&run);
    const owner = run.held.service.certifier.?;
    const before = try onlyJob(owner);
    const right = try owner.slice(before);
    try std.testing.expectEqual(slice_charge, right.nanoseconds);
    try std.testing.expectEqual(retained, right.cursor_bytes != 0);
    const granted = try SliceSetup.issue(&run, cost_ns);
    _ = try run.settled();
    if (cost_ns <= 499_999_000) {
        const micros = granted orelse return error.MissingFundedWorker;
        const total = cost_ns + micros * std.time.ns_per_us;
        try std.testing.expect(total <= 500_000_000);
        try std.testing.expect(500_000_000 - total < std.time.ns_per_us);
        return;
    }
    try std.testing.expectEqual(null, granted);
    const pending = try onlyJob(owner);
    const retry = try owner.slice(pending);
    try std.testing.expectEqual(before.key, pending.key);
    try std.testing.expectEqual(.pending, pending.phase);
    try std.testing.expectEqual(0, pending.charged);
    try std.testing.expectEqual(before.spent + cost_ns, pending.spent);
    try std.testing.expectEqual(pending.spent, (try owner.ledger(pending.task)).consumed());
    try std.testing.expectEqual(right.number + 1, retry.number);
    try std.testing.expectEqual(2 * right.nanoseconds, retry.nanoseconds);
    try std.testing.expectEqual(right.authorized_cursor, retry.authorized_cursor);
    try std.testing.expectEqual(right.cursor_bytes, retry.cursor_bytes);
    try std.testing.expect(try hasEvidence(owner, pending.key));
}

test "native_certification. adaptive launch deducts setup through the slice commit" {
    try checkSliceLaunch(0, false);
    try checkSliceLaunch(125_000_001, false);
    try checkSliceLaunch(499_999_000, false);
}

test "native_certification. adaptive launch exhaustion widens without a worker" {
    try checkSliceLaunch(499_999_001, true);
    try checkSliceLaunch(500_000_000, false);
    try checkSliceLaunch(slice_charge + 1, false);
}

fn closeDuringReplay(name: []const u8, mismatch: bool, prior: ?usize) !usize {
    var run: SliceRun = undefined;
    try run.init(name);
    defer run.deinit();
    const owner = run.held.service.certifier.?;
    if (prior == null) owner.verifier.before_agreement = VerifyHold.pause;
    if (prior == null and !mismatch) owner.probe.setup = 500 * std.time.ns_per_ms;
    VerifyHold.reset();
    defer VerifyHold.disarm();
    var cursors: usize = 0;
    for (1..64) |_| {
        if (prior == cursors) VerifyHold.arm();
        try run.issue();
        if (try run.heldOrFinished()) {
            try run.closeHeld(mismatch, prior != null);
            return cursors;
        }
        try std.testing.expect(!try run.settled());
        if (owner.probe.completed_cursor) cursors += 1;
    }
    return error.ReplayDidNotFinish;
}

test "native_certification. a close during a held adaptive replay credits nothing and fences" {
    const steps = try closeDuringReplay("close-agreement", false, null);
    try std.testing.expect(steps > 0);
    try std.testing.expectEqual(steps, try closeDuringReplay("close-mismatch", true, null));
    try std.testing.expectEqual(steps, try closeDuringReplay("slice-count", false, steps));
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

fn finishBeside(held: *FairVerifier, parent: std.mem.Allocator, task: [16]u8) !void {
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 60_000;
    while (std.Io.Clock.awake.now(io).toMilliseconds() < deadline) {
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        const progress = try held.session.tick(frame.allocator());
        var value = try held.service.task(parent, task);
        defer value.deinit();
        if (value.value.terminal()) return;
        if (progress != .progressed) try held.session.idleWait(.fromMilliseconds(5));
    }
    return error.UnfinishedTask;
}

test "native_certification. a held hold comparison lets another task finish and releases once" {
    const parent = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("held-hold", true);
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    VerifyHold.arm();
    defer VerifyHold.disarm();
    const task = try submit(service, parent, "held-async", @as(u32, 1));
    try pumpUntilVerifying(service, parent);
    try std.testing.expect(service.verifying(.{ .task = task }));
    const peer = try submit(service, parent, "peer-async", @as(u32, 1));
    try finishBeside(&held, parent, peer);
    try std.testing.expect(owner.verifier.running());
    try std.testing.expect(service.verifying(.{ .task = task }));
    var waiting = try service.task(parent, task);
    defer waiting.deinit();
    try std.testing.expect(!waiting.value.terminal());
    try std.testing.expectEqual(@as(u64, 1), (try owner.statistics(parent)).holds);
    VerifyHold.release();
    try finishVerified(service, parent, task);
    try std.testing.expectEqual(@as(u64, 2), (try owner.statistics(parent)).holds);
    try std.testing.expectEqual(@as(u64, 0), owner.stale_holds);
    const remaining = try certification.request_stage.bytes(parent, &held.namespace.store, .{
        .task = task,
    });
    try std.testing.expectEqual(null, remaining);
}

test "native_certification. nine completed holds survive until each request settles" {
    const a = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("nine-completed-holds", true);
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    var tasks: [9][16]u8 = undefined;
    for (&tasks, 0..) |*task, i| {
        var name: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&name, "held-{d}", .{i});
        task.* = try submit(service, a, id, @as(u32, 1));
    }
    for (0..tasks.len) |i| {
        VerifyHold.arm();
        defer VerifyHold.disarm();
        try pumpUntilVerifying(service, a);
        VerifyHold.release();
        try awaitVerifier(service);
        try std.testing.expectEqual(i + 1, held.namespace.store.request_holds.stages.count());
    }
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try certification.request_stage.consume(store, .{ .task = tasks[0] });
    store.rollback();
    try std.testing.expectEqual(tasks.len, store.request_holds.stages.count());
    for (tasks) |task| {
        const stage = store.request_holds.stages.get(.{ .task = task }) orelse
            return error.MissingHold;
        try std.testing.expect(stage.verdict.? == .agreement);
    }
    VerifyHold.arm();
    VerifyHold.release();
    defer VerifyHold.disarm();
    for (tasks) |task| try finishVerified(service, a, task);
    try std.testing.expectEqual(0, VerifyHold.entered.load(.acquire));
    try std.testing.expectEqual(0, store.request_holds.stages.count());
    try std.testing.expectEqual(tasks.len, (try owner.statistics(a)).holds);
}

const startYieldingWork = workspace_support.startYieldingWork;

test "native_certification. a held root and its yielding child both advance" {
    var held: FairVerifier = undefined;
    try held.init("yielding-child", true);
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    const parent = std.testing.allocator;
    const a = held.fixture.arena.allocator();
    const task = try submit(service, parent, "question", @as(u32, 2));
    const work = try startYieldingWork(service, a, task);
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try pumpUntilVerifying(service, parent);
    const revision = (try service.task(a, task)).value.execution_revision;
    const initial = (try service.workspaceWork(a, task, work)).value;
    try std.testing.expectEqual(.yielded, initial.outcome_kind);
    try pumpOnce(service, parent);
    try std.testing.expectEqual(null, (try service.task(a, task)).value.current_occurrence);
    VerifyHold.release();
    try awaitVerifier(service);
    for (0..8) |_| {
        try pumpOnce(service, parent);
        const root = (try service.task(a, task)).value;
        const child = (try service.workspaceWork(a, task, work)).value;
        if (root.current_occurrence == null) continue;
        if (child.execution_revision == initial.execution_revision) continue;
        try std.testing.expect(child.execution_revision > initial.execution_revision);
        try std.testing.expectEqual(.yielded, child.outcome_kind);
        try std.testing.expectEqual(.requested, root.outcome_kind);
        try std.testing.expectEqual(revision + 1, root.execution_revision);
        try std.testing.expectEqual(0, owner.stale_holds);
        try std.testing.expectEqual(1, (try owner.statistics(a)).holds);
        return;
    }
    return error.MissingScheduledProgress;
}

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

test "native_certification. a revision supersedes a hold retry only on commit" {
    const a = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("hold-retry-revision", true);
    defer held.deinit();
    const service = &held.service;
    const task = try submit(service, a, "before-message", @as(u32, 1));
    try finishRetry(&held, task);
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try certification.request_stage.consume(store, .{ .task = task });
    store.rollback();
    const retry = store.request_holds.stages.get(.{ .task = task }).?;
    try std.testing.expectEqual(1, retry.run.failures);
    _ = try service.message(held.fixture.arena.allocator(), "after-retry", task, 7);
    try std.testing.expect(!store.request_holds.stages.contains(.{ .task = task }));
    try finishVerified(service, a, task);
    try std.testing.expectEqual(1, (try service.certifier.?.statistics(a)).holds);
}

test "native_certification. released hold time includes earlier replay attempts" {
    try releaseAfterRetry(false);
    try releaseAfterRetry(true);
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

fn releaseAfterRetry(detach: bool) !void {
    const a = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("hold-cost", true);
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    const task = try submit(service, a, "hold-cost", @as(u32, 1));
    owner.probe.cost = 17;
    try finishRetry(&held, task);
    const prior = held.namespace.store.request_holds.stages.get(.{ .task = task }).?.wall;
    if (detach) {
        try held.session.deinit();
        owner.frozen = owner.now();
    }
    defer owner.frozen = null;
    owner.probe.cost = 29;
    try finishVerified(service, a, task);
    const recorded = try owner.statistics(a);
    try std.testing.expectEqual(1, recorded.holds);
    try std.testing.expectEqual(46, recorded.hold_nanoseconds);
    try std.testing.expect(recorded.hold_wall_nanoseconds >= prior);
    if (detach) try std.testing.expectEqual(prior, recorded.hold_wall_nanoseconds);
    try std.testing.expectEqual(0, held.namespace.store.request_holds.stages.count());
}

test "native_certification. a staged verdict survives a deferred foreground release" {
    try retryForegroundHold(false, true, false, false);
}

test "native_certification. a failed foreground replay contributes its own charge" {
    try retryForegroundHold(true, false, false, false);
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

fn retryForegroundHold(fail: bool, defer_release: bool, replace: bool, reattach: bool) !void {
    const a = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("direct-retry", true);
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    const task = try submit(service, a, "hold", @as(u32, 1));
    owner.probe.cost = 17;
    try finishRetry(&held, task);
    const holds = &held.namespace.store.request_holds;
    const prior = holds.stages.get(.{ .task = task }).?.wall;
    try held.session.deinit();
    const key = try stagedRootKey(a, &held.namespace, task);
    hold_comparisons = 0;
    owner.probe.verdict = countComparison;
    owner.probe.cost = 29;
    if (fail) {
        var failed = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        owner.probe.replay_allocator = failed.allocator();
        defer owner.probe.replay_allocator = null;
        try pumpOnce(service, a);
        try std.testing.expect(failed.has_induced_failure);
        try std.testing.expectEqual(0, hold_comparisons);
    }
    if (defer_release) {
        release_failures = 1;
        owner.probe.releasing = exhaustRelease;
        defer owner.probe.releasing = null;
        try pumpOnce(service, a);
        try std.testing.expectEqual(0, release_failures);
        try std.testing.expectEqual(1, hold_comparisons);
    }
    try std.testing.expectEqual(key, try stagedRootKey(a, &held.namespace, task));
    try std.testing.expectEqual(0, (try owner.statistics(a)).holds);
    if (replace) _ = try service.message(held.fixture.arena.allocator(), "revision", task, 7);
    owner.probe.cost = 41;
    if (reattach) held.session = try native.Session(fair.FairTypes).init(service);
    owner.frozen = if (reattach) null else owner.now();
    defer owner.frozen = null;
    try finishVerified(service, a, task);
    const stats = try owner.statistics(a);
    const attempts: u64 = if (fail) 29 else 0;
    const cost: u64 = if (replace) 41 else 17 + attempts + @as(u64, if (defer_release) 29 else 41);
    try std.testing.expectEqual(1, stats.holds);
    try std.testing.expectEqual(0, holds.stages.count());
    try std.testing.expectEqual(cost, stats.hold_nanoseconds);
    if (!replace and (fail or defer_release))
        try std.testing.expect(stats.hold_wall_nanoseconds > prior);
    const comparisons: u64 = if (replace and defer_release) 2 else 1;
    if (!reattach) try std.testing.expectEqual(comparisons, hold_comparisons);
}

fn refuseFence(_: *Store, transition: []const u8) anyerror!void {
    if (std.mem.eql(u8, transition, "certification.fence")) return error.OutOfMemory;
}

test "native_certification. a held mismatch survives a rolled back fence transaction" {
    const a = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("held-rollback", true);
    defer held.deinit();
    const owner = held.service.certifier.?;
    VerifyHold.arm();
    defer VerifyHold.disarm();
    const task = try submit(&held.service, a, "held-rollback", @as(u32, 1));
    try pumpUntilVerifying(&held.service, a);
    VerifyHold.release();
    owner.verifier.join();
    const index = owner.verifier.completed() orelse return error.MissingResult;
    const job = owner.verifier.active()[index].?;
    const pending = job.ticket.run.hold;
    const output = &job.result.finished.output;
    try std.testing.expect(output.* == .verdict and output.verdict == .agreement);
    output.verdict = mismatched(output.verdict);
    const store = &held.namespace.store;
    {
        store.observe_transition = refuseFence;
        defer store.observe_transition = null;
        for (0..2) |_| {
            try std.testing.expectError(error.OutOfMemory, held.service.serveVerifications());
            try held.namespace.barrier();
            try std.testing.expect(held.service.verifying(.{ .task = task }));
            try std.testing.expectEqual(job, owner.verifier.active()[index].?);
            try std.testing.expectEqual(0, (try owner.pairState(pending.pair)).fenced);
        }
    }
    try std.testing.expect(try held.service.serveVerifications());
    try std.testing.expect(!try held.service.serveVerifications());
    const value = try owner.pairState(pending.pair);
    try std.testing.expectEqual(1, value.fenced);
    try std.testing.expectEqual(pending.key.issuer, value.witness.issuer);
    try std.testing.expectEqual(pending.key.sequence, value.witness.sequence);
    try std.testing.expect(!held.service.verifying(.{ .task = task }));
}

test "native_certification. a message between hold issue and verdict settles nothing" {
    const parent = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("messaged-async", true);
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const service = &held.service;
    const owner = service.certifier.?;
    VerifyHold.arm();
    defer VerifyHold.disarm();
    const task = try submit(service, parent, "messaged-async", @as(u32, 1));
    try pumpUntilVerifying(service, parent);
    const key = try stagedRootKey(a, &held.namespace, task);
    _ = try service.message(a, "message-async", task, 7);
    VerifyHold.release();
    try awaitVerifier(service);
    try std.testing.expectEqual(@as(u64, 1), owner.stale_holds);
    root_compared = null;
    owner.probe.comparing = inspectSealedRoot;
    defer owner.probe.comparing = null;
    try finishVerified(service, parent, task);
    const compared = root_compared orelse return error.MissingSealedRootRequest;
    try std.testing.expect(!contracts.eql(key, compared));
    const remaining = try certification.request_stage.bytes(a, &held.namespace.store, .{
        .task = task,
    });
    try std.testing.expectEqual(null, remaining);
    try std.testing.expectEqual(@as(u64, 1), (try owner.statistics(a)).holds);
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

fn providerPreparation(refused: bool) !void {
    var observer: Jobs.Hold = .{ .point = .{ .observe = JobThreads.preparing } };
    defer observer.drain();
    const preparation = native.testing.preparation;
    var pool = preparation.Preparations.init(std.testing.allocator);
    defer pool.close();
    pool.probe.hold = &observer;
    const checks = try raw_kosmos.Checks.create(native.evaluator.check_capacities);
    defer checks.release();
    const key: [32]u8 = @splat(5);
    pool.current = .{ .task = @splat(5) };
    try pool.request(key, .{ .compile = .{
        .image = "not an image",
        .hooks = .{},
        .checks = checks,
    } });
    pool.current = null;
    try std.testing.expect(try pool.advance());
    if (refused) {
        _ = try pool.advance();
        const ran = pool.lookup(key) orelse return error.PreparationNotInline;
        try std.testing.expect(ran == .refused);
        return;
    }
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
    while (pool.lookup(key) == null) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
            return error.PreparationDidNotFinish;
        _ = try pool.advance();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expect(pool.lookup(key).? == .refused);
}

fn providerRealization(refused: bool) !void {
    var observer: Jobs.Hold = .{ .point = .{ .observe = JobThreads.realizing } };
    defer observer.drain();
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const service = &fixture.service;
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    service.realizations.probe.hold = &observer;
    if (!refused) {
        try std.testing.expectError(
            error.PreparationPending,
            realizeDeferred(service, scratch, issuer, "approve-provider", command),
        );
        try settleRealization(service, scratch, issuer);
    }
    const admitted = try realizeDeferred(service, scratch, issuer, "approve-provider", command);
    try std.testing.expect(!admitted.replayed);
    const after = try fixture.work(agent.base);
    try std.testing.expectEqual(before.realization_revision + 1, after.realization_revision);
}

fn providerVerification() !void {
    const parent = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("provider-verify", true);
    defer held.deinit();
    const service = &held.service;
    VerifyHold.arm();
    defer VerifyHold.disarm();
    native.testing.verification.gate = JobThreads.verifying;
    const task = try submit(service, parent, "provider-verify", @as(u32, 1));
    try pumpUntilVerifying(service, parent);
    VerifyHold.release();
    try finishVerified(service, parent, task);
}

test "native_jobs. production jobs run on threads of their own" {
    JobThreads.reset(&.{});
    try providerPreparation(false);
    try providerRealization(false);
    try providerVerification();
    for ([_]Jobs.Site{ .preparation, .realization, .verification }) |site| {
        try std.testing.expect(JobThreads.count(&JobThreads.threaded, site) > 0);
        try std.testing.expectEqual(0, JobThreads.count(&JobThreads.owned, site));
    }
}

test "native_jobs. every job start passes through the job provider" {
    JobThreads.reset(&.{});
    Jobs.probe = JobThreads.spawn;
    defer Jobs.probe = null;
    try providerPreparation(false);
    try providerRealization(false);
    try providerVerification();
    for ([_]Jobs.Site{ .preparation, .realization, .verification }) |site| {
        const started = JobThreads.count(&JobThreads.started, site);
        try std.testing.expect(started > 0);
        try std.testing.expectEqual(started, JobThreads.count(&JobThreads.threaded, site));
        try std.testing.expectEqual(0, JobThreads.count(&JobThreads.owned, site));
    }
}

test "native_jobs. a refused job start prepares and realizes on the owner" {
    JobThreads.reset(&.{ .preparation, .realization });
    Jobs.probe = JobThreads.spawn;
    defer Jobs.probe = null;
    try providerPreparation(true);
    try providerRealization(true);
    for ([_]Jobs.Site{ .preparation, .realization }) |site| {
        try std.testing.expectEqual(1, JobThreads.count(&JobThreads.started, site));
        try std.testing.expectEqual(0, JobThreads.count(&JobThreads.threaded, site));
    }
}

fn awakeMilliseconds() i64 {
    return std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
}

fn stalledSlice(run: *SliceRun) !certification.Slice {
    const owner = run.held.service.certifier.?;
    owner.probe.burn = 60 * std.time.ms_per_s;
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try run.issue();
    try VerifyHold.reached();
    const issued = try owner.slice(try onlyJob(owner));
    VerifyHold.release();
    try std.testing.io.sleep(.fromMilliseconds(300), .awake);
    try std.testing.expect(owner.verifier.running());
    return issued;
}

fn stopAtDeadline(
    held: *VerifierFixture,
    session: *native.Session(Types),
    instance: []const u8,
) !void {
    const parent = std.testing.allocator;
    const owner = held.service.certifier.?;
    var client: native.client.Client(Types) = .{ .service = &held.service };
    var connection: native.testing.Connection(Types) = .{
        .application = &held.fixture.application,
        .instance = instance,
        .artifact_identity = @splat(0),
        .client = &client,
        .shutdown = .park,
    };
    var transport = try native.testing.Transport.init(parent, std.testing.io, connection.limits);
    defer transport.deinit();
    const start = transport.now();
    var loop: native.testing.HostLoop(Types) = .{
        .connection = &connection,
        .transport = &transport,
        .worker = session,
        .shutdown_at = start,
        .writable = false,
    };
    var frame = std.heap.ArenaAllocator.init(parent);
    defer frame.deinit();
    try loop.progress(frame.allocator(), start, .park);
    try std.testing.expect(loop.parked);
    try std.testing.expectEqual(null, try loop.shutdown(frame.allocator(), start, .park));
    const stopping = awakeMilliseconds();
    const deadline = start + connection.limits.output_stall_ms;
    try std.testing.expect(try loop.shutdown(frame.allocator(), deadline, .park) != null);
    try std.testing.expect(awakeMilliseconds() - stopping < 3000);
    try std.testing.expect(!owner.verifier.running());
    for (owner.verifier.active()) |slot| try std.testing.expectEqual(null, slot);
}

fn stopAdaptiveAtDeadline() !void {
    var run: SliceRun = undefined;
    try run.init("deadline-replay");
    defer run.deinit();
    const owner = run.held.service.certifier.?;
    defer owner.probe.burn = 0;
    const issued = try stalledSlice(&run);
    try stopAtDeadline(&run.held, &run.session, "deadline-replay");
    const job = try onlyJob(owner);
    try std.testing.expectEqual(.running, job.phase);
    try std.testing.expectEqual(issued, try owner.slice(job));
    try std.testing.expectEqual(issued.key, (try owner.ledger(job.task)).outstanding);
}

fn stopProbationAtDeadline() !void {
    var held: VerifierFixture = undefined;
    try held.init("deadline-probation");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    _ = try complete(service, std.testing.allocator, "stalled", text("stalled"));
    const target = try firstProbation(owner);
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    owner.probe.burn = 60 * std.time.ms_per_s;
    defer owner.probe.burn = 0;
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try std.testing.expect(try service.certify());
    try VerifyHold.reached();
    VerifyHold.release();
    try std.testing.io.sleep(.fromMilliseconds(300), .awake);
    try std.testing.expect(owner.verifier.running());
    try stopAtDeadline(&held, &session, "deadline-probation");
    try std.testing.expectEqual(.running, (try jobRow(owner, target.key)).?.phase);
}

test "native_jobs. the deadline stops an in-flight adaptive and an in-flight probation replay" {
    try stopAdaptiveAtDeadline();
    try stopProbationAtDeadline();
}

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

test "native_certification. auto-reaped workers are refused before launch" {
    const c = native.testing.native_c;
    const posix = std.posix;
    for ([_]bool{ false, true }) |ignore| {
        var policy = std.mem.zeroes(posix.Sigaction);
        policy.handler.handler = if (ignore) posix.SIG.IGN else null;
        policy.flags = if (ignore) 0 else posix.SA.NOCLDWAIT;
        var prior: posix.Sigaction = undefined;
        posix.sigaction(.CHLD, &policy, &prior);
        defer posix.sigaction(.CHLD, &prior, null);
        posix.sigaction(.CHLD, null, &policy);
        var child: c.struct_protean_replay_child = undefined;
        if (c.protean_replay_launch(std.time.us_per_s, 4, &child) == 0) {
            _ = c.close(child.channel);
            var cost: u64 = 0;
            _ = c.protean_replay_wait(child, &cost);
            return error.UnmeasurableWorker;
        }
        var current: posix.Sigaction = undefined;
        posix.sigaction(.CHLD, null, &current);
        try std.testing.expectEqual(policy.handler.handler, current.handler.handler);
        try std.testing.expectEqual(policy.flags, current.flags);
    }
}

test "native_certification. interrupt, hang-up and termination signals stop a replay worker" {
    const c = native.testing.native_c;
    for ([_]std.c.SIG{ .INT, .HUP, .TERM }) |signal| {
        var child: c.struct_protean_replay_child = undefined;
        try std.testing.expectEqual(0, c.protean_replay_launch(std.time.us_per_s, 4, &child));
        defer _ = c.close(child.channel);
        try std.testing.expectEqual(0, std.c.kill(child.pid, signal));
        var status: c_int = 0;
        try std.testing.expectEqual(child.pid, std.c.waitpid(child.pid, &status, 0));
        const raw: u32 = @bitCast(status);
        try std.testing.expect(std.c.W.IFSIGNALED(raw));
        try std.testing.expectEqual(signal, std.c.W.TERMSIG(raw));
    }
}

const Launch = native.testing.native_c.struct_protean_replay_child;

fn launchReplay(child: *Launch, done: *std.atomic.Value(bool)) void {
    const c = native.testing.native_c;
    if (c.protean_replay_launch(std.time.us_per_s, 4, child) == 0) done.store(true, .release);
}

fn openPipe(fds: *[2]c_int, done: *std.atomic.Value(bool)) void {
    if (native.testing.native_c.protean_native_pipe(fds) == 0) done.store(true, .release);
}

fn createDuringSpawn(
    child: *Launch,
    fds: *[2]c_int,
    launched: *std.atomic.Value(bool),
    opened: *std.atomic.Value(bool),
) !bool {
    const c = native.testing.native_c;
    c.protean_native_spawn_begin();
    var threads: [2]?std.Thread = .{ null, null };
    defer for (threads) |held| if (held) |thread| thread.join();
    defer c.protean_native_spawn_end();
    threads[0] = try std.Thread.spawn(.{}, launchReplay, .{ child, launched });
    threads[1] = try std.Thread.spawn(.{}, openPipe, .{ fds, opened });
    try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    return launched.load(.acquire) or opened.load(.acquire);
}

fn expectCloseOnExec(fd: c_int) !void {
    const c = native.testing.native_c;
    const flags = c.fcntl(fd, c.F_GETFD);
    try std.testing.expect(flags >= 0 and flags & c.FD_CLOEXEC != 0);
}

test "native_certification. a spawn holds back every launch descriptor until it forks" {
    const c = native.testing.native_c;
    var child: Launch = undefined;
    var fds: [2]c_int = .{ -1, -1 };
    var launched: std.atomic.Value(bool) = .init(false);
    var opened: std.atomic.Value(bool) = .init(false);
    const early = try createDuringSpawn(&child, &fds, &launched, &opened);
    defer if (opened.load(.acquire)) for (fds) |fd| {
        _ = c.close(fd);
    };
    defer if (launched.load(.acquire)) {
        _ = c.close(child.channel);
        var cost: u64 = 0;
        _ = c.protean_replay_wait(child, &cost);
    };
    try std.testing.expect(launched.load(.acquire) and opened.load(.acquire));
    for (fds) |fd| try expectCloseOnExec(fd);
    try expectCloseOnExec(child.channel);
    const flags = c.fcntl(child.channel, c.F_GETFL);
    try std.testing.expect(flags >= 0 and flags & c.O_NONBLOCK != 0);
    if (@import("builtin").os.tag == .macos) try std.testing.expect(!early);
}

fn launchBehindOutput(output: c_int, child: *Launch) !void {
    const c = native.testing.native_c;
    const saved = c.fcntl(c.STDOUT_FILENO, c.F_DUPFD_CLOEXEC, @as(c_int, 0));
    if (saved < 0) return error.DescriptorUnavailable;
    defer _ = c.close(saved);
    if (c.dup2(output, c.STDOUT_FILENO) < 0) return error.DescriptorUnavailable;
    defer _ = c.dup2(saved, c.STDOUT_FILENO);
    if (c.protean_replay_launch(std.time.us_per_s, 4, child) != 0)
        return error.WorkerUnavailable;
}

test "native_certification. a replay worker never holds the launcher's standard output open" {
    const c = native.testing.native_c;
    var fds: [2]c_int = .{ -1, -1 };
    try std.testing.expectEqual(0, c.protean_native_pipe(&fds));
    defer _ = c.close(fds[0]);
    var child: Launch = undefined;
    const launched = launchBehindOutput(fds[1], &child);
    _ = c.close(fds[1]);
    try launched;
    defer {
        _ = c.close(child.channel);
        var cost: u64 = 0;
        _ = c.protean_replay_wait(child, &cost);
    }
    var ready: c.struct_pollfd = .{ .fd = fds[0], .events = c.POLLIN, .revents = 0 };
    try std.testing.expectEqual(1, c.poll(&ready, 1, 2000));
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(0, c.read(fds[0], &byte, 1));
}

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

test "native_certification. a verification finished before an idle wait wakes the session" {
    const parent = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("idle-verify", true);
    defer held.deinit();
    const owner = held.service.certifier.?;
    VerifyHold.arm();
    defer VerifyHold.disarm();
    _ = try submit(&held.service, parent, "idle-verify", @as(u32, 1));
    try pumpUntilVerifying(&held.service, parent);
    var frame = std.heap.ArenaAllocator.init(parent);
    defer frame.deinit();
    _ = try held.session.collect(frame.allocator(), false);
    VerifyHold.release();
    const limit = awakeMilliseconds() + 300_000;
    while (owner.verifier.running()) {
        if (awakeMilliseconds() >= limit) return error.VerifierDidNotFinish;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    const waiting = awakeMilliseconds();
    try held.session.idleWait(.fromMilliseconds(5000));
    try std.testing.expect(awakeMilliseconds() - waiting < 1000);
}

const AfterCommit = struct {
    parent: std.mem.Allocator,
    head: *const u64,
    committed: u64,
    refused: u32 = 0,

    fn allocator(self: *AfterCommit) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .free = release,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
        } };
    }

    fn allocate(
        context: *anyopaque,
        length: usize,
        alignment: std.mem.Alignment,
        ra: usize,
    ) ?[*]u8 {
        const self: *AfterCommit = @ptrCast(@alignCast(context));
        if (self.head.* != self.committed) {
            self.refused += 1;
            return null;
        }
        return self.parent.rawAlloc(length, alignment, ra);
    }

    fn release(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *AfterCommit = @ptrCast(@alignCast(context));
        self.parent.rawFree(bytes, alignment, ra);
    }
};

test "native_concurrency. failed allocation after the switch commit keeps the first delivery" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const service = &fixture.service;
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    try std.testing.expectError(
        error.PreparationPending,
        realizeDeferred(service, scratch, issuer, "approve-refused", command),
    );
    const job = try soleRealization(service);
    try awaitQueued(service, 1);
    const head = &service.namespace.store.head.generation;
    var refusal: AfterCommit = .{ .parent = scratch, .head = head, .committed = head.* };
    errdefer std.debug.print("allocations refused after the commit: {d}\n", .{refusal.refused});
    try std.testing.expect(service.serveRealizations(refusal.allocator()));
    try std.testing.expect(head.* != refusal.committed);
    try awaitJob(job);
    const admitted = try realizeDeferred(service, scratch, issuer, "approve-refused", command);
    try std.testing.expectEqual(false, admitted.replayed);
    const after = try fixture.work(agent.base);
    try std.testing.expectEqual(before.realization_revision + 1, after.realization_revision);
    const replayed = try service.workspaceRealize(scratch, "approve-refused", issuer.task, command);
    try std.testing.expect(replayed.replayed);
}

const verified_cost: u64 = 1_000_000;

const OwnerVerified = struct {
    publications: u64,
    agreements: u64,
    incomplete: u64,
    holds: u64,
    hold_nanoseconds: u64,
    replay_nanoseconds: u64,
    fenced: u64,
    pending: u64,
    jobs: usize,

    fn of(owner: *certification.Owner) !OwnerVerified {
        const counted = try owner.statistics(std.testing.allocator);
        const queued = try owner.jobs(std.testing.allocator);
        defer std.testing.allocator.free(queued);
        try std.testing.expect(!owner.verifier.running());
        return .{
            .publications = counted.publications,
            .agreements = counted.agreements,
            .incomplete = counted.incomplete,
            .holds = counted.holds,
            .hold_nanoseconds = counted.hold_nanoseconds,
            .replay_nanoseconds = counted.replay_nanoseconds,
            .fenced = counted.fenced,
            .pending = counted.pending,
            .jobs = queued.len,
        };
    }
};

fn refuseVerifierThreads() void {
    JobThreads.reset(&.{.verification});
    Jobs.probe = JobThreads.spawn;
    native.testing.verification.gate = JobThreads.verifying;
}

fn restoreVerifierThreads() void {
    Jobs.probe = null;
    native.testing.verification.gate = null;
}

fn refusalPassed() !void {
    JobThreads.refusing = @splat(false);
    const backoff = native.testing.verification.refused_ms;
    try std.testing.io.sleep(.fromMilliseconds(backoff), .awake);
}

fn expectVerifiedByJob() !void {
    try std.testing.expect(JobThreads.count(&JobThreads.started, .verification) > 1);
    try std.testing.expect(JobThreads.count(&JobThreads.threaded, .verification) > 0);
    try std.testing.expectEqual(0, JobThreads.count(&JobThreads.owned, .verification));
}

fn serveUntilIdle(session: anytype, parent: std.mem.Allocator) !void {
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 60_000;
    while (std.Io.Clock.awake.now(io).toMilliseconds() < deadline) {
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        const progress = try session.tick(frame.allocator());
        const verifier = &session.service.certifier.?.verifier;
        const served = for (verifier.active()) |slot| {
            if (slot != null) break false;
        } else true;
        if (progress == .idle and !session.busy() and served) return;
        if (progress != .progressed) try session.idleWait(.fromMilliseconds(5));
    }
    return error.SessionDidNotSettle;
}

fn probationVerified(refused: bool) !OwnerVerified {
    const parent = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init(if (refused) "refused-probation" else "owner-probation");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    owner.probe.cost = verified_cost;
    _ = try complete(service, parent, "probation", text("probation"));
    const target = try firstProbation(owner);
    if (!refused) {
        _ = try drain(service);
        return OwnerVerified.of(owner);
    }
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    refuseVerifierThreads();
    defer restoreVerifierThreads();
    try std.testing.expect(!try service.certify());
    try std.testing.expectEqual(.pending, (try jobRow(owner, target.key)).?.phase);
    try refusalPassed();
    try serveUntilIdle(&session, parent);
    try expectVerifiedByJob();
    return OwnerVerified.of(owner);
}

fn holdVerified(refused: bool) !OwnerVerified {
    const parent = std.testing.allocator;
    if (!refused) {
        var fixture: FairFixture = undefined;
        try fixture.init(parent, &fairDeclarations());
        defer fixture.deinit();
        const path = try fixture.path("owner-hold");
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, true);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        service.certifier.?.probe.cost = verified_cost;
        _ = try complete(&service, parent, "held", @as(u32, 1));
        _ = try drain(&service);
        return OwnerVerified.of(service.certifier.?);
    }
    var held: FairVerifier = undefined;
    try held.init("refused-hold", true);
    defer held.deinit();
    held.service.certifier.?.probe.cost = verified_cost;
    refuseVerifierThreads();
    defer restoreVerifierThreads();
    const task = try submit(&held.service, parent, "held", @as(u32, 1));
    for (0..64) |_| try pumpOnce(&held.service, parent);
    var value = try held.service.task(parent, task);
    defer value.deinit();
    try std.testing.expect(!value.value.terminal());
    try refusalPassed();
    try finishBeside(&held, parent, task);
    try serveUntilIdle(&held.session, parent);
    try expectVerifiedByJob();
    return OwnerVerified.of(held.service.certifier.?);
}

const SliceVerified = struct {
    agreements: u64,
    incomplete: u64,
    reserved: u64,
    lost: u64,
    outstanding: certification.Id,
    charged: bool,
    jobs: usize,
};

fn fundSlice(owner: *certification.Owner) !bool {
    const queued = try owner.jobs(std.testing.allocator);
    defer std.testing.allocator.free(queued);
    if (queued.len == 0) return false;
    const grant = try owner.slice(queued[0]);
    const balance = try owner.ledger(queued[0].task);
    owner.frozen = owner.now() + 10 * (grant.nanoseconds -| balance.available());
    return true;
}

const AdaptiveTurns = struct {
    operational: bool = true,
    foreground: bool = false,
    due: bool = false,
    retained: bool = false,
};

fn adaptiveCursor(run: *SliceRun, purpose: enum { retain, inject }) !usize {
    const owner = run.held.service.certifier.?;
    const a = run.held.fixture.arena.allocator();
    for (0..funded_waits + 1) |_| {
        const before = try onlyJob(owner);
        var expected = try owner.slice(before);
        switch (purpose) {
            .retain => try run.issue(),
            .inject => try std.testing.expectEqual(.progressed, try run.session.advance(a)),
        }
        owner.verifier.join();
        const stalled = if (owner.verifier.completed()) |index| stalled: {
            const worker = owner.verifier.active()[index].?;
            switch (worker.result.finished.output) {
                .cursor => return index,
                .verdict => return error.ExpectedAdaptiveCursor,
                .retry => |reason| switch (reason) {
                    .hung => break :stalled true,
                    .exhausted => break :stalled false,
                    .operational, .restricted => return error.UnexpectedAdaptiveRetry,
                },
            }
        } else false;
        try std.testing.expect(!try run.settled());
        const after = try onlyJob(owner);
        const next = try owner.slice(after);
        expected.number += 1;
        expected.worker_epoch = next.worker_epoch;
        if (stalled) expected.stalls += 1 else expected.nanoseconds *= 2;
        try std.testing.expectEqual(expected, next);
        try std.testing.expectEqual(before.key, after.key);
        try std.testing.expectEqual(expected.number, after.runs);
        try std.testing.expectEqual(.pending, after.phase);
        try std.testing.expectEqual(0, after.charged);
        const paid = try owner.ledger(after.task);
        try std.testing.expectEqual(0, paid.lost);
        try std.testing.expectEqual(after.spent, paid.consumed());
        const needed = paid.consumed() + paid.reserved + 3 * next.nanoseconds;
        owner.frozen = owner.now() + 10 * (needed -| paid.earned);
    }
    return error.AdaptiveCursorNeverReached;
}

fn retainAdaptiveCursor(run: *SliceRun) !void {
    _ = try adaptiveCursor(run, .retain);
    try std.testing.expect(!try run.settled());
}

fn adaptiveTurns(turns: AdaptiveTurns) !void {
    var run: SliceRun = undefined;
    try run.init("adaptive-turns");
    defer run.deinit();
    const service = &run.held.service;
    const owner = service.certifier.?;
    const a = run.held.fixture.arena.allocator();
    if (turns.retained) try retainAdaptiveCursor(&run);
    try std.testing.expect(try fundSlice(owner));
    owner.frozen = owner.now() + 100 * std.time.ns_per_s;
    for ([_][]const u8{ "peer-one", "peer-two" }) |name| {
        const index = try adaptiveCursor(&run, .inject);
        const worker = owner.verifier.active()[index].?;
        const issued = try onlyJob(owner);
        const right = try owner.slice(issued);
        try std.testing.expectEqual(run.job.key, issued.key);
        try std.testing.expectEqual(turns.retained, right.cursor_bytes != 0);
        const output = &worker.result.finished.output;
        try std.testing.expect(output.* == .cursor);
        const digest = output.cursor.digest;
        if (turns.operational) {
            native.testing.verification.allocator.free(output.cursor.bytes);
            output.* = .{ .retry = .operational };
        }
        if (turns.due) {
            const repay = owner.floor.overrun + right.nanoseconds + certification.floor_burst;
            owner.frozen = owner.now() + 10 * repay;
        }
        const peer = if (turns.foreground) try submit(service, a, name, text(name)) else null;
        const progress = try run.session.advance(a);
        if (turns.due) try std.testing.expectEqual(certification.floor_burst, owner.floor.owed);
        if (peer) |task| {
            const state = (try service.task(a, task)).value;
            try std.testing.expectEqual(turns.operational or !turns.due, state.revision > 1);
        }
        if (turns.operational and !turns.foreground) {
            try std.testing.expectEqual(.idle, progress);
        } else try std.testing.expectEqual(.progressed, progress);
        const after = try onlyJob(owner);
        const next = try owner.slice(after);
        const paid = try owner.ledger(after.task);
        try std.testing.expectEqual(issued.key, after.key);
        try std.testing.expectEqual(issued.key, paid.outstanding);
        try std.testing.expect(after.spent > issued.spent);
        try std.testing.expectEqual(after.spent + after.charged, paid.consumed());
        try std.testing.expect(try hasEvidence(owner, after.key));
        if (!turns.operational) {
            try std.testing.expectEqual(digest, next.authorized_cursor);
            try std.testing.expectEqual(turns.due or !turns.foreground, after.phase == .running);
            return;
        }
        try std.testing.expectEqual(.pending, after.phase);
        try std.testing.expectEqual(right, next);
        try std.testing.expectEqual(0, after.charged);
        try std.testing.expectEqual(0, paid.lost);
        try std.testing.expect(paid.available() >= right.nanoseconds);
    }
}

test "native_certification. adaptive operational retries yield to foreground work and parking" {
    try adaptiveTurns(.{ .foreground = true, .due = true, .retained = true });
    try adaptiveTurns(.{});
}

fn refusedAdaptiveTurns(foreground: bool, due: bool, retained: bool) !void {
    var run: SliceRun = undefined;
    try run.init("refused-adaptive-turns");
    defer run.deinit();
    const service = &run.held.service;
    const owner = service.certifier.?;
    const a = run.held.fixture.arena.allocator();
    if (retained) try retainAdaptiveCursor(&run);
    const right = try owner.slice(try onlyJob(owner));
    try std.testing.expectEqual(retained, right.cursor_bytes != 0);
    owner.probe.child_cpu = null;
    refuseVerifierThreads();
    defer restoreVerifierThreads();
    _ = owner.due();
    for ([_][]const u8{ "peer-one", "peer-two" }, 1..) |name, attempt| {
        if (owner.verifier.refused_until != 0)
            owner.verifier.refused_until -= native.testing.verification.refused_ms;
        const repay = owner.floor.overrun + right.nanoseconds + certification.floor_burst;
        owner.frozen = owner.now() + 10 * repay;
        if (!due) _ = owner.due();
        const peer = if (foreground) try submit(service, a, name, text(name)) else null;
        const progress = try run.session.tick(a);
        const launches = if (due or !foreground) attempt else 0;
        try std.testing.expectEqual(launches, JobThreads.count(&JobThreads.started, .verification));
        try std.testing.expectEqual(0, JobThreads.count(&JobThreads.owned, .verification));
        try std.testing.expectEqual(null, owner.probe.child_cpu);
        if (peer) |task| {
            try std.testing.expectEqual(.progressed, progress);
            try std.testing.expect((try service.task(a, task)).value.revision > 1);
        } else if (attempt > 1) try std.testing.expectEqual(.idle, progress);
        const pending = try onlyJob(owner);
        const retry = try owner.slice(pending);
        const paid = try owner.ledger(pending.task);
        try std.testing.expectEqual(.pending, pending.phase);
        try std.testing.expectEqual(run.job.key, pending.key);
        try std.testing.expectEqual(run.job.key, paid.outstanding);
        try std.testing.expectEqual(0, pending.charged);
        try std.testing.expectEqual(right.number + launches, pending.runs);
        try std.testing.expectEqual(right.authorized_cursor, retry.authorized_cursor);
        try std.testing.expectEqual(right.cursor_bytes, retry.cursor_bytes);
        try std.testing.expectEqual(right.nanoseconds, retry.nanoseconds);
        try std.testing.expect(try hasEvidence(owner, pending.key));
    }
}

test "native_certification. repeated refused adaptive launches yield to peers and parking" {
    try refusedAdaptiveTurns(true, true, true);
    try refusedAdaptiveTurns(false, true, false);
}

test "native_certification. synchronous adaptive retries return idle and keep the next turn" {
    var run: SliceRun = undefined;
    try run.init("synchronous-retries");
    defer run.deinit();
    const owner = run.held.service.certifier.?;
    const a = run.held.fixture.arena.allocator();
    owner.verifier.attach(null);
    defer owner.verifier.attach(run.session.mailbox);
    _ = owner.due();
    owner.frozen = owner.now() + 10 * (owner.floor.overrun + 3 * slice_charge);
    for (1..3) |attempt| {
        const parent = std.testing.allocator;
        var failing = std.testing.FailingAllocator.init(parent, .{ .fail_index = 0 });
        owner.probe.response_allocator = failing.allocator();
        defer owner.probe.response_allocator = null;
        try std.testing.expectEqual(.idle, try run.session.advance(a));
        try std.testing.expect(failing.has_induced_failure);
        const pending = try onlyJob(owner);
        try std.testing.expectEqual(.pending, pending.phase);
        try std.testing.expectEqual(attempt, pending.runs);
        try std.testing.expectEqual(run.job.key, pending.key);
    }
    try std.testing.expectEqual(.progressed, try run.session.advance(a));
    try std.testing.expect((try owner.slice(try onlyJob(owner))).cursor_bytes != 0);
}

fn sliceVerified(refused: bool) !SliceVerified {
    const parent = std.testing.allocator;
    var run: SliceRun = undefined;
    try run.init(if (refused) "refused-slice" else "owner-slice");
    defer run.deinit();
    const owner = run.held.service.certifier.?;
    const pair = run.job.pair.toPair();
    const before = try owner.pairState(pair);
    const opened = try owner.ledger(run.job.task);
    if (!refused) owner.verifier.attach(null);
    defer if (!refused) owner.verifier.attach(run.session.mailbox);
    refuseVerifierThreads();
    defer restoreVerifierThreads();
    owner.probe.child_cpu = null;
    for (0..64) |_| {
        if (!try fundSlice(owner)) break;
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        try std.testing.expectEqual(.progressed, try run.session.advance(frame.allocator()));
        if (!refused) {
            try std.testing.expect(!owner.verifier.running());
            continue;
        }
        if (JobThreads.refusing[@backingInt(Jobs.Site.verification)]) {
            try std.testing.expectEqual(null, owner.probe.child_cpu);
            try refusalPassed();
        }
        _ = try run.settled();
    } else return error.ReplayDidNotFinish;
    if (refused) try expectVerifiedByJob();
    const after = try owner.pairState(pair);
    const settled = try owner.ledger(run.job.task);
    const queued = try owner.jobs(parent);
    defer parent.free(queued);
    return .{
        .agreements = after.agreements - before.agreements,
        .incomplete = after.incomplete - before.incomplete,
        .reserved = settled.reserved,
        .lost = settled.lost,
        .outstanding = settled.outstanding,
        .charged = settled.consumed() > opened.consumed(),
        .jobs = queued.len,
    };
}

fn expectDeferredJobs() !void {
    try std.testing.expectEqualDeep(try probationVerified(false), try probationVerified(true));
    try std.testing.expectEqualDeep(try holdVerified(false), try holdVerified(true));
    try std.testing.expectEqualDeep(try sliceVerified(false), try sliceVerified(true));
}

test "native_jobs. a refused start defers and later runs as a job, never on the owner thread" {
    expectDeferredJobs() catch |err| {
        std.debug.print("refused verifier start: {s}\n", .{@errorName(err)});
        return err;
    };
}

fn writeFormat33Job(fixture: *IdentityFixture, path: []const u8) !void {
    const parent = std.testing.allocator;
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    {
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        _ = try complete(&service, parent, "format-33", text("format-33"));
        _ = try firstProbation(service.certifier.?);
    }
    try namespace.database.exec("PRAGMA ignore_check_constraints=ON; UPDATE meta SET format=33;");
    try namespace.database.run(
        "UPDATE certification SET body=substr(body,1,length(body)-16) WHERE kind=?",
        &.{.{ .integer = @backingInt(certification.Kind.job) }},
    );
}

fn reopenedJobs(fixture: *IdentityFixture, path: []const u8) !usize {
    const parent = std.testing.allocator;
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const queued = try service.certifier.?.jobs(parent);
    defer parent.free(queued);
    return queued.len;
}

test "native_certification. a format 33 namespace with a pre-epoch job row refuses its format" {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const path = try fixture.path("format-33");
    try writeFormat33Job(&fixture, path);
    try std.testing.expectError(error.UnsupportedStateFormat, reopenedJobs(&fixture, path));
}

test "native_certification. a slice without a prepared verifier keeps its grant and cursor" {
    var run: SliceRun = undefined;
    try run.init("unprepared-slice");
    defer run.deinit();
    const owner = run.held.service.certifier.?;
    try std.testing.expect(try fundSlice(owner));
    const before = try owner.freezeBalance(run.job.task);
    const right = try owner.slice(run.job);
    owner.verifier.fail_prepare = true;
    try std.testing.expectError(error.OutOfMemory, owner.work(.idle));
    owner.verifier.fail_prepare = false;
    try std.testing.expect(!owner.verifier.running());
    try std.testing.expectEqual(run.job, try onlyJob(owner));
    try std.testing.expectEqual(right, try owner.slice(run.job));
    try std.testing.expectEqual(before, try owner.ledger(run.job.task));
    owner.probe.crash = .start;
    try std.testing.expectError(error.Crash, owner.work(.idle));
    owner.probe.crash = null;
    try std.testing.expect(!owner.verifier.running());
    try std.testing.expectEqual(run.job, try onlyJob(owner));
    try std.testing.expectEqual(right, try owner.slice(run.job));
    try std.testing.expectEqual(before, try owner.ledger(run.job.task));
    try run.issue();
    try std.testing.expectEqual(right.number + 1, (try onlyJob(owner)).runs);
    _ = try run.settled();
    try std.testing.expectEqual(before.lost, (try owner.ledger(run.job.task)).lost);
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

test "native_certification. peers see queued work and restore job totals after rollback" {
    const a = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("queue-visibility");
    defer held.deinit();
    const frame = held.fixture.arena.allocator();
    var service = try held.fixture.open(&held.namespace, false);
    defer expectCleanup(service.close(frame));
    const peer = service.certifier.?;
    const owner = held.service.certifier.?;
    peer.frozen = std.time.ns_per_s;
    try std.testing.expectEqual(.none, peer.due());
    _ = try complete(&held.service, a, "visible", text("visible"));
    const job = try firstProbation(owner);
    const expected = (try owner.statistics(frame)).pending;
    try std.testing.expect(expected > 0);
    peer.frozen = peer.now() + 10 * std.time.ns_per_s;
    try std.testing.expect(peer.due() != .none);
    try std.testing.expectEqual(expected, try peer.runnableJobs());
    const store = &held.namespace.store;
    const kind = @backingInt(certification.Kind.job);
    const id = std.mem.asBytes(&job.key);
    const before = try certification.JobTotals.current(store);
    try store.begin();
    defer store.rollback();
    try store.deleteCertification(kind, id);
    try std.testing.expectEqual(expected - 1, try peer.runnableJobs());
    const removed = try certification.JobTotals.current(store);
    try std.testing.expectEqual(before.retained - job.bytes, removed.retained);
    store.rollback();
    try std.testing.expectEqual(before, try certification.JobTotals.current(store));
    try std.testing.expectEqual(expected, try drain(&held.service));
    try std.testing.expectEqual(0, try peer.runnableJobs());
    try std.testing.expectEqual(.none, peer.due());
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

fn killProbationRun(service: anytype, job: certification.Job) !void {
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
            .kill = true,
        },
        .cpu_us = verification_testing.whole_cpu_us,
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

const FullVerifier = struct {
    var entered: std.atomic.Value(usize) = .init(0);
    var released: std.atomic.Value(bool) = .init(true);

    fn hold(_: verification_testing.Point) void {
        _ = entered.fetchAdd(1, .acq_rel);
        const io = std.testing.io;
        while (!released.load(.acquire)) io.sleep(.fromMilliseconds(1), .awake) catch return;
    }

    fn arm() void {
        entered.store(0, .release);
        released.store(false, .release);
        verification_testing.gate = hold;
    }

    fn disarm() void {
        released.store(true, .release);
        verification_testing.gate = null;
    }
};

fn occupyVerifier(owner: *certification.Owner) !void {
    for (0..verification_testing.jobs_max) |index| {
        const key: certification.Key = .{ .issuer = 1, .sequence = index + 1 };
        const ticket: certification.Ticket = .{
            .setup = 0,
            .issued = std.Io.Clock.awake.now(owner.io),
            .run = .{
                .hold = .{
                    .publisher = .{ .task = @splat(@intCast(0xc0 + index)) },
                    .key = key,
                    .pair = peerPair(@intCast(index)),
                    .record = @splat(0),
                    .binding = .{ .digest = @splat(0), .revision = 0 },
                },
            },
        };
        const input: verification_testing.Input = .{
            .replay = .{
                .key = key,
                .artifact = @splat(0),
                .authorized = @splat(0),
                .runtime = "",
                .image = "",
                .record = "",
                .cursor = "",
                .fuel = 1,
            },
            .cpu_us = 10 * std.time.us_per_ms,
            .stalls = 0,
        };
        _ = (try owner.verifier.start(ticket, input)) orelse return error.VerifierUnavailable;
    }
    try std.testing.expect(!owner.verifier.vacant());
}

var deferred_turns: u32 = 0;

fn countDeferredTurn(
    _: *certification.Owner,
    _: certification.Subject,
    _: certification.Certified,
) anyerror!void {
    deferred_turns += 1;
}

test "native_certification. a root waiting for a verifier slot does not rerun its turn" {
    const parent = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("full-verifier", true);
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    FullVerifier.arm();
    defer FullVerifier.disarm();
    try occupyVerifier(owner);
    deferred_turns = 0;
    owner.probe.comparing = countDeferredTurn;
    defer owner.probe.comparing = null;
    const task = try submit(service, parent, "full-verifier", @as(u32, 1));
    for (0..16) |_| try pumpOnce(service, parent);
    try std.testing.expectEqual(@as(u32, 1), deferred_turns);
    FullVerifier.disarm();
    try awaitVerifier(service);
    try std.testing.expectEqual(verification_testing.jobs_max, FullVerifier.entered.load(.acquire));
    try finishVerified(service, parent, task);
}

const VerifierWaitChange = enum { close_peer, collect_peer, rollback, direct };

fn checkVerifierWait(change: VerifierWaitChange) !void {
    const parent = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("full-verifier", true);
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    var peer = try held.fixture.open(&held.namespace, true);
    var peer_open = true;
    defer if (peer_open) expectCleanup(peer.close(held.fixture.arena.allocator()));
    var session = try native.Session(fair.FairTypes).init(&peer);
    defer if (peer_open and peer.session_attached) expectCleanup(session.deinit());
    if (change == .collect_peer) {
        try occupyVerifier(peer.certifier.?);
        peer.certifier.?.verifier.join();
    }
    FullVerifier.arm();
    defer FullVerifier.disarm();
    try occupyVerifier(owner);
    deferred_turns = 0;
    owner.probe.comparing = countDeferredTurn;
    defer owner.probe.comparing = null;
    const task = try submit(service, parent, "full-verifier", @as(u32, 1));
    for (0..16) |_| try pumpOnce(service, parent);
    try std.testing.expectEqual(@as(u32, 1), deferred_turns);
    try std.testing.expect(service.verifying(.{ .task = task }));
    switch (change) {
        .close_peer => {
            try session.deinit();
            try peer.close(held.fixture.arena.allocator());
            peer_open = false;
        },
        .collect_peer => try std.testing.expect(try peer.serveVerifications()),
        .rollback => {
            const db = &held.namespace.store;
            try db.begin();
            defer db.rollback();
            const stage = certification.request_stage;
            try stage.discardStaged(&held.namespace, owner, .{ .task = task });
        },
        .direct => {
            FullVerifier.disarm();
            try held.session.deinit();
            owner.verifier.refused_until = std.math.maxInt(i64);
            try std.testing.expect(!service.verifying(.{ .task = task }));
            return finishVerified(service, parent, task);
        },
    }
    try std.testing.expect(!owner.verifier.vacant());
    for (0..16) |_| try pumpOnce(service, parent);
    try std.testing.expect(!owner.verifier.vacant());
    try std.testing.expectEqual(@as(u32, 1), deferred_turns);
    FullVerifier.disarm();
    try awaitVerifier(service);
    try std.testing.expectEqual(verification_testing.jobs_max, FullVerifier.entered.load(.acquire));
    try finishVerified(service, parent, task);
}

test "native_certification. a root waiting for a verifier slot follows the pumping service" {
    for (std.enums.values(VerifierWaitChange)) |change| try checkVerifierWait(change);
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

test "native_certification. an operationally failing probation replay waits its turn and closes" {
    const parent = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("probation-operational");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    _ = try complete(service, parent, "operational", text("operational"));
    _ = try complete(service, parent, "operational-later", text("operational-later"));
    const target = try firstProbation(owner);
    const later = try laterProbation(owner, target.key);
    const pair = target.pair.toPair();
    const before = try owner.pairState(pair);
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    try killProbationRun(service, try reserveProbation(owner, target.key));
    try std.testing.expectEqual(.pending, (try jobRow(owner, target.key)).?.phase);
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try std.testing.expect(try service.certify());
    try VerifyHold.reached();
    try std.testing.expectEqual(later.key, (try issuedRun(owner)).replay.key);
    VerifyHold.release();
    try awaitVerifier(service);
    try std.testing.expectEqual(null, try jobRow(owner, later.key));
    try killProbationRun(service, try reserveProbation(owner, target.key));
    try std.testing.expectEqual(.pending, (try jobRow(owner, target.key)).?.phase);
    try killProbationRun(service, try reserveProbation(owner, target.key));
    try std.testing.expectEqual(null, try jobRow(owner, target.key));
    const after = try owner.pairState(pair);
    try std.testing.expectEqual(before.incomplete + 1, after.incomplete);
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

test "native_certification. a hold replay that fails operationally is issued again at the gate" {
    const parent = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("hold-operational", true);
    defer held.deinit();
    const service = &held.service;
    VerifyHold.arm();
    defer VerifyHold.disarm();
    const task = try submit(service, parent, "hold-operational", @as(u32, 1));
    try pumpUntilVerifying(service, parent);
    try awaitStoppedVerifier(service);
    try std.testing.expect(!service.verifying(.{ .task = task }));
    VerifyHold.arm();
    try pumpUntilVerifying(service, parent);
    VerifyHold.release();
    try finishVerified(service, parent, task);
    var finished = try service.task(parent, task);
    defer finished.deinit();
    try std.testing.expectEqual(.completed, finished.value.outcome_kind);
}

test "native_certification. a fence import that rolls back leaves the live host unchanged" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("rolled-fence"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const rolled = peerPair(1);
    const kept = peerPair(2);
    try namespace.store.begin();
    try owner.importFence(rolled, .{ .issuer = 3, .sequence = 4 });
    namespace.store.rollback();
    try std.testing.expect(!try Certification.fenced(owner.host, rolled));
    try std.testing.expect(!try owner.fenced(rolled));
    try namespace.store.begin();
    try owner.importFence(kept, .{ .issuer = 3, .sequence = 5 });
    try namespace.commit("test.kept-fence");
    try std.testing.expect(try owner.fenced(kept));
    try std.testing.expect(!try owner.fenced(rolled));
    try std.testing.expect(!try Certification.fenced(owner.host, rolled));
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

test "native_certification. a failed end resumes at a failed teardown without a second surrender" {
    try failedEndEffect(.teardown, false);
}

test "native_certification. a failed end resumes at a failed surrender, then its teardown, once" {
    try failedEndEffect(.teardown, true);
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

fn expectWorkWait(
    service: *OwnerService,
    a: std.mem.Allocator,
    prior: native.workspace.Work,
    work: native.workspace.Work,
) !void {
    const items = service.runnable.items(.subject);
    const index = for (items, 0..) |item, index| {
        if (contracts.eql(item.task, work.task) and item.work != null and
            contracts.eql(item.work.?, work.id)) break index;
    } else return error.WorkNotScheduled;
    const deadline = service.runnable.items(.until)[index];
    try std.testing.expect(deadline > 0);
    service.runnable.items(.until)[index] = std.math.maxInt(i96);
    try pumpWorkNow(service, a, prior);
    try std.testing.expectError(error.Overloaded, pumpWorkNow(service, a, work));
    try std.testing.expectError(error.Overloaded, service.workspaceControl(
        a,
        "early-advance",
        work.task,
        work.id,
        work.execution_revision,
        work.control_revision,
        .advance,
    ));
    try std.testing.expectError(error.Overloaded, service.workspaceRequestCut(
        a,
        "early-cut",
        work.task,
        .{
            .expected = .{
                .work = try workspace_support.workspaceRef(a, .work, work.id),
                .execution_revision = work.execution_revision,
                .control_revision = work.control_revision,
            },
            .level = .outer_execution,
        },
    ));
    const after = (try service.workspaceWork(a, work.task, work.id)).value;
    try std.testing.expect(contracts.eql(work, after));
    try std.testing.expectEqual(std.math.maxInt(i96), service.runnable.items(.until)[index]);
    service.runnable.items(.until)[index] = deadline;
}

test "native_certification. T-B7 a sliced work's transient refusal retries from its parked state" {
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
    const key = parked.attempt.key;
    const owner = service.certifier.?;
    const before = try owner.pairState(parkedPair(parked));
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .site = .pump, .times = 2 };
    defer evaluator.kosmos_refusals = .{};
    try pumpWork(&service, scratch, held);
    try std.testing.expectEqual(2, evaluator.kosmos_refusals.fired);
    const refused = try parkedWork(&service, scratch, parked);
    try std.testing.expect(!namespace.store.fenced);
    try std.testing.expectEqual(.transient, refused.cut.?.class.?);
    try std.testing.expect(contracts.eql(held.outer_operation, refused.outer_operation));
    try std.testing.expectEqual(held.execution_revision, refused.execution_revision);
    try expectWorkWait(&service, scratch, held, refused);
    const after = try owner.pairState(parkedPair(parked));
    try std.testing.expectEqual(before.ordinal, after.ordinal);
    try std.testing.expectEqual(before.refusals, after.refusals);
    try std.testing.expectEqual(before.overflow, after.overflow);
    try std.testing.expectEqual(before.unchecked, after.unchecked);
    try std.testing.expectEqual(null, try keyedJob(owner, scratch, key));
    try namespace.barrier();
    try std.testing.expect(!namespace.custody.contains(key));
    try service.validateWorkspace(scratch, parked.task);
    const job = for (0..64) |_| {
        if (try keyedJob(owner, scratch, key)) |job| break job;
        try pumpWork(&service, scratch, try parkedWork(&service, scratch, parked));
    } else return error.UnfinishedWork;
    try std.testing.expectEqual(.publication, job.outcome);
    try service.validateWorkspace(scratch, parked.task);
}

test "native_certification. a parked work's client cut is answered; a refused one settles once" {
    try refusedClientCut(.answered);
}

test "native_certification. a cancel abandons a refused client cut" {
    try refusedClientCut(.cancelled);
}

test "native_certification. a refused client cut lifts once its pair is fenced" {
    try refusedClientCut(.lifted);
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

test "native_certification. suspended cut clears on a decisive hold and replays its receipt" {
    try suspendedQuestionCut(false);
}

test "native_certification. suspended cut survives deferral until the same turn publishes" {
    try suspendedQuestionCut(true);
}

fn suspendedQuestionCut(deferred: bool) !void {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = &fixture.service;
    const a = fixture.arena.allocator();
    const first = try suspendQuestion(service, a, 1);
    const id: Started = .{ .task = first.task, .work = first.id };
    const cut = try requestParkedCut(service, a, id, first, "held-cut");
    const answered = try fixture.work(id);
    try expectSuspendedCut(first, answered);
    const probe = &service.certifier.?.probe;
    if (deferred) {
        probe.replay_allocator = std.testing.failing_allocator;
    } else probe.verdict = incompleteComparison;
    try requestPump(service, a, "hold", answered, 65536);
    probe.replay_allocator = null;
    probe.verdict = null;
    const held = try fixture.work(id);
    try std.testing.expect(contracts.eql(first.checkpoint, held.checkpoint));
    try std.testing.expectEqual(first.execution_revision, held.execution_revision);
    if (deferred) {
        try expectDeferredAt(held, first.execution_revision);
        try std.testing.expect(contracts.eql(answered.outer_operation, held.outer_operation));
        try std.testing.expect(contracts.eql(answered.runtime_capsule, held.runtime_capsule));
        const deps = answered.runtime_dependencies;
        try std.testing.expect(contracts.eql(deps, held.runtime_dependencies));
        try service.validateWorkspace(a, first.task);
        try requestPump(service, a, "continue", held, 65536);
        const published = try fixture.work(id);
        try expectPublishedAt(published, first.execution_revision + 1);
        try std.testing.expect(published.current_occurrence != null);
        try expectRetiredCut(published);
    } else {
        try std.testing.expectEqual(.certification_incomplete, held.blocker.?);
        try expectRetiredCut(held);
    }
    const replay = try requestParkedCut(service, a, id, first, "held-cut");
    try std.testing.expect(!cut.replayed and replay.replayed);
    try std.testing.expect(contracts.eql(cut.receipt, replay.receipt));
    const ref = replay.receipt.workspace_observation.?;
    const raw = try fixture.namespace.store.object(a, ref, null);
    const saved = (try contracts.decodeOwned(native.workspace.WorkObservation, a, raw)).value;
    try std.testing.expect(contracts.eql(answered, saved.work));
    try service.validateWorkspace(a, first.task);
    const path = try std.fmt.allocPrint(a, "{s}.cut.bundle", .{fixture.owned.path});
    _ = try service.exportCheckpoint(a, first.task, path);
}

fn expectSuspendedCut(before: native.workspace.Work, after: native.workspace.Work) !void {
    const pending = before.outer_operation orelse return error.TurnNotParked;
    try std.testing.expectEqual(before.execution_revision, after.execution_revision);
    try std.testing.expectEqual(before.control_revision + 1, after.control_revision);
    try std.testing.expect(contracts.eql(before.outer_operation, after.outer_operation));
    try std.testing.expect(contracts.eql(pending.capsule, after.runtime_capsule.?));
    try std.testing.expect(after.runtime_dependencies.items.len != 0);
    try std.testing.expect(contracts.eql(pending.dependencies, after.runtime_dependencies));
}

fn expectRetiredCut(work: native.workspace.Work) !void {
    try std.testing.expectEqual(null, work.outer_operation);
    try std.testing.expectEqual(null, work.runtime_capsule);
    try std.testing.expectEqual(0, work.runtime_dependencies.items.len);
}

test "native_certification. suspended cut after a cold fence reads the original capsule" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = &fixture.service;
    const a = fixture.arena.allocator();
    const parked = try parkWorkspaceTurn(service, &fixture.owned);
    const held = try parkedWork(service, a, parked);
    try fenceSuspendedCut(service, parked);
    const Lifecycle = native.testing.lifecycle.Operations(OwnerTypes, OwnerService);
    try Lifecycle.endActive(service, .discard);
    try std.testing.expect(service.residents.active == null);
    _ = try requestParkedCut(service, a, parked, held, "cold-cut");
    const answered = try parkedWork(service, a, parked);
    try expectSuspendedCut(held, answered);
    try service.validateWorkspace(a, parked.task);
    try pumpOneSlice(service, a, answered, "after-cold-cut");
    const restarted = try parkedWork(service, a, parked);
    try std.testing.expect(!contracts.eql(held.outer_operation, restarted.outer_operation));
    try std.testing.expectEqual(null, restarted.runtime_capsule);
    try std.testing.expectEqual(0, restarted.runtime_dependencies.items.len);
    try service.validateWorkspace(a, parked.task);
}

fn fenceSuspendedCut(service: *OwnerService, parked: Parked) !void {
    try service.namespace.store.begin();
    try service.certifier.?.importFence(parkedPair(parked), .{});
    try service.namespace.commit("certification.test-fence");
}

test "native_certification. suspended cut clears when a fenced publication is refused" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = &fixture.service;
    const a = fixture.arena.allocator();
    const parked = try parkWorkspaceTurn(service, &fixture.owned);
    const held = try parkedWork(service, a, parked);
    _ = try requestParkedCut(service, a, parked, held, "warm-cut");
    const answered = try parkedWork(service, a, parked);
    try expectSuspendedCut(held, answered);
    try fenceSuspendedCut(service, parked);
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .capsule, .times = 1 };
    const refused = requestParkedCut(service, a, parked, answered, "refused-cut");
    try std.testing.expectError(error.InvalidInput, refused);
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const blocked = try parkedWork(service, a, parked);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try std.testing.expectEqual(.deterministic, blocked.cut.?.class.?);
    try std.testing.expectEqual(answered.execution_revision, blocked.execution_revision);
    try expectRetiredCut(blocked);
    try service.validateWorkspace(a, parked.task);
}

test "native_certification. L12 a refusal under a guard reference key is recorded" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    var roots: [1][32]u8 = .{@splat(0)};
    const started = try guardedQuestion(&service, a, &roots);
    const suspended = try suspendGuardReference(&service, a, started);
    const pending = suspended.guard.?.reference_operation orelse
        return error.ReferenceNotSuspended;
    const attempt = pending.attempt orelse return error.AttemptNotRetained;
    const key = attempt.key;
    const prior = try owner.pairState(attemptPair(attempt));
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .pump, .times = 1 };
    const guarded = pumpGuarded(&service, a, started, "refused-reference", 65536);
    if (guarded) |_| {} else |err| if (err != error.PublicationRefused) return err;
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expect(!namespace.store.fenced);
    const refused = (try service.workspaceWork(a, started.task, started.work)).value;
    try std.testing.expectEqual(.publication_refused, refused.blocker.?);
    if (refused.guard) |guard| if (guard.reference_operation) |turn| if (turn.attempt) |held|
        try std.testing.expect(!contracts.eql(held.key, key));
    const job = try keyedJob(owner, a, key) orelse return error.SettlementLost;
    try std.testing.expectEqual(.refusal, job.outcome);
    try std.testing.expectEqual(prior.ordinal + 1, job.ordinal);
    try namespace.barrier();
    try std.testing.expect(!namespace.custody.contains(key));
    try service.validateWorkspace(a, started.task);
}

test "native_certification. a restored adaptive refusal transfers its reservation to one job" {
    const a = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(a);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const parked = blk: {
        var ns = try native.Namespace.open(a, std.testing.io, owned.path);
        defer expectCleanup(ns.close());
        var service = try owned.service(&ns);
        defer expectCleanup(service.close(a));
        break :blk try parkAdaptiveTurn(&service, &owned, scratch);
    };
    var ns = try native.Namespace.open(a, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const key = parked.attempt.key;
    const before = try owner.ledger(parked.task);
    try std.testing.expectEqual(key, before.outstanding);
    try std.testing.expect(!ns.custody.contains(key));
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .pump, .times = 1 };
    try pumpWork(&service, scratch, try parkedWork(&service, scratch, parked));
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try ns.barrier();
    try std.testing.expectEqual(null, try owner.selection(parked.task));
    const job = try keyedJob(owner, scratch, key) orelse return error.SettlementLost;
    try std.testing.expectEqual(.adaptive, job.obligation);
    try std.testing.expectEqual(.refusal, job.outcome);
    const after = try owner.ledger(parked.task);
    try std.testing.expectEqual(key, after.outstanding);
    try std.testing.expectEqual(before.reserved, after.reserved);
    try service.validateWorkspace(scratch, parked.task);
}

test "native_certification. T-B7 an adaptive key's transient work refusal retries from its park" {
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
    const parked = try parkAdaptiveTurn(&service, &owned, scratch);
    const held = try parkedWork(&service, scratch, parked);
    const pair = attemptPair(parked.attempt);
    const key = parked.attempt.key;
    const before = try owner.pairState(pair);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .site = .pump, .times = 2 };
    defer evaluator.kosmos_refusals = .{};
    try pumpWork(&service, scratch, held);
    try std.testing.expectEqual(2, evaluator.kosmos_refusals.fired);
    const refused = try parkedWork(&service, scratch, parked);
    try std.testing.expect(!namespace.store.fenced);
    try std.testing.expectEqual(.transient, refused.cut.?.class.?);
    try std.testing.expect(contracts.eql(held.outer_operation, refused.outer_operation));
    const after = try owner.pairState(pair);
    try std.testing.expectEqual(before.ordinal, after.ordinal);
    try std.testing.expectEqual(before.refusals, after.refusals);
    try std.testing.expectEqual(before.overflow, after.overflow);
    try std.testing.expectEqual(null, try keyedJob(owner, scratch, key));
    try namespace.barrier();
    try std.testing.expect(!namespace.custody.contains(key));
    const kept = try owner.selection(parked.task) orelse return error.SelectionLost;
    try std.testing.expect(contracts.eql(kept.key, key));
    try service.validateWorkspace(scratch, parked.task);
    const job = for (0..64) |_| {
        if (try keyedJob(owner, scratch, key)) |job| break job;
        try pumpWork(&service, scratch, try parkedWork(&service, scratch, parked));
    } else return error.UnfinishedWork;
    try std.testing.expectEqual(.publication, job.outcome);
    try std.testing.expectEqual(.adaptive, job.obligation);
    if (try owner.selection(parked.task)) |chosen|
        try std.testing.expect(!contracts.eql(chosen.key, key));
    try service.validateWorkspace(scratch, parked.task);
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

test "native_certification. T-M1 a held work releases its adaptive selection" {
    try tm1WorkSlot(.hold);
}

fn stageDeferredWork(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    task: [16]u8,
    program: [32]u8,
) !struct { work: [32]u8, key: certification.Key } {
    const owner = service.certifier.?;
    for (0..certification.probation + 2) |i| {
        owner.frozen = owner.now() + 1000 * slice_charge;
        const name = try label(scratch, "f4-deferred", i);
        const opened = try service.workspaceStart(scratch, name, task, program, &.{}, .{});
        const id = opened.receipt.workspace.?;
        const started: Started = .{ .task = task, .work = id };
        const yielded = try s6cWork(service, scratch, started);
        _ = try drain(service);
        owner.frozen = owner.now() + 1000 * slice_charge;
        owner.hold = true;
        owner.probe.replay_allocator = std.testing.failing_allocator;
        defer owner.probe.replay_allocator = null;
        try s6cPumpQuantum(service, scratch, yielded, 1048576);
        owner.probe.replay_allocator = null;
        owner.hold = false;
        const held = try s6cWork(service, scratch, started);
        if (held.blocker == .certification_deferred) {
            if (try owner.selection(task)) |chosen| {
                try std.testing.expectEqual(null, held.outer_operation);
                return .{ .work = id, .key = chosen.key };
            }
        }
        _ = try drain(service);
    }
    return error.NoAdaptiveSelection;
}

fn checkDecidedWorkReleasesSelection(park_deferred: bool) !void {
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
    const task = (try service.submit(scratch, "f4-parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, scratch, task, true);
    var work_id: [32]u8 = undefined;
    var key: certification.Key = undefined;
    if (park_deferred) {
        const staged = try stageDeferredWork(&service, scratch, task, program);
        work_id = staged.work;
        key = staged.key;
        const next = (try service.workspaceWork(scratch, task, work_id)).value;
        _ = try service.workspaceControl(
            scratch,
            "f4-park-deferred",
            task,
            work_id,
            next.execution_revision,
            next.control_revision,
            .park,
        );
    } else {
        const parked = try tm1QuestionSlot(&service, scratch, task, program);
        work_id = parked.work;
        key = parked.attempt.key;
        owner.hold = true;
        owner.probe.verdict = incompleteComparison;
        defer owner.probe.verdict = null;
        try s6cPumpQuantum(&service, scratch, try parkedWork(&service, scratch, parked), 1048576);
        owner.probe.verdict = null;
        const next = (try service.workspaceWork(scratch, task, work_id)).value;
        try std.testing.expectEqual(.certification_incomplete, next.blocker.?);
    }
    var stage = try certification.request_stage.load(scratch, &namespace.store, .{
        .task = task,
        .work = work_id,
    }) orelse return error.MissingStagedEvidence;
    defer stage.deinit();
    try std.testing.expect(contracts.eql(stage.value.key, @as(?certification.Key, key)));
    try namespace.barrier();
    try std.testing.expect(!namespace.custody.contains(key));
    try std.testing.expectEqual(null, try owner.selection(task));
    try std.testing.expect(!contracts.eql((try owner.ledger(task)).outstanding, key));
    try namespace.store.begin();
    defer namespace.store.rollback();
    try owner.close(task);
    try namespace.commit("test.f4-close");
    _ = try owner.work(.due);
    const stats = try owner.statistics(scratch);
    try std.testing.expectEqual(@as(u64, 0), stats.unreconciled_selections);
    try std.testing.expectEqual(@as(u64, 0), stats.unreconciled_reserved_nanoseconds);
    try service.validateWorkspace(scratch, task);
}

test "native_certification. decided and parked work stages release adaptive selections" {
    try checkDecidedWorkReleasesSelection(false);
    try checkDecidedWorkReleasesSelection(true);
}

fn putSyntheticStage(
    owner: *certification.Owner,
    publisher: certification.request_stage.Publisher,
    key: certification.Key,
    revision: u64,
    control_revision: ?u64,
) !void {
    const store = &owner.namespace.store;
    const a = owner.allocator;
    const Stage = certification.request_stage.Stage;
    const stage: Stage = .{
        .task = publisher.task,
        .work = if (publisher.child) |child| child.work else @splat(0),
        .revision = revision,
        .control = @splat(1),
        .control_revision = control_revision,
        .image = @splat(2),
        .checkpoint = .{ .bytes = "cp" },
        .outcome = .{ .bytes = "out" },
        .trace = null,
        .outer = null,
        .guest_work = 1,
        .segment = null,
        .pair = .of(any_pair),
        .key = key,
        .record = .{ .bytes = "rec" },
    };
    const encoded = try contracts.encodeOwned(Stage, a, stage);
    defer a.free(encoded);
    const kind = @backingInt(certification.Kind.request_stage);
    if (publisher.child) |child| {
        const tag: u8 = switch (child.role) {
            .work => 1,
            .boot => 2,
            .residual => 3,
        };
        const id = publisher.task ++ child.work ++ [1]u8{tag};
        try store.putCertification(kind, &id, encoded);
    } else try store.putCertification(kind, &publisher.task, encoded);
}

fn stageDeadResidual(
    owner: *certification.Owner,
    subject: certification.Subject,
    key: certification.Key,
) !void {
    const a = owner.allocator;
    const store = &owner.namespace.store;
    try retainAlias(owner, subject, key, any_pair);
    const T = native.testing.state.ControllerResidual;
    const raw = (try store.recordBytes(a, "controller_residual", subject.work.?, subject.task)).?;
    defer a.free(raw);
    var row = try contracts.decodeOwned(T, a, raw);
    defer row.deinit();
    row.value.outer_operation = null;
    row.value.schedule = .parked;
    row.value.blocker = .certification_incomplete;
    try store.putTurnRecord(T, "controller_residual", subject.work.?, subject.task, row.value);
    try putSyntheticStage(
        owner,
        .of(subject, .residual),
        key,
        row.value.execution_revision,
        row.value.control_revision,
    );
}

fn checkDeadPublisherStage(role: enum { root, boot, residual }) !void {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("f4-roles"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    owner.frozen = owner.now();
    const task = try submit(&service, a, "f4-role", text("f4-role"));
    const work_id: [32]u8 = @splat(7);
    const subject: certification.Subject = .{
        .task = task,
        .work = if (role == .root) null else work_id,
    };
    const estimate = std.time.ns_per_ms;
    try std.testing.expectEqual(null, try owner.adaptive(subject, any_pair, estimate, owner.now()));
    const key = (try reselect(owner, subject, any_pair, estimate)) orelse return error.NoSelection;
    owner.certifier().release.?(owner.certifier().context, key);
    const store = &ns.store;
    try store.begin();
    defer store.rollback();
    var current = try store.decodedTask(a, task);
    defer current.deinit();
    switch (role) {
        .root => try putSyntheticStage(
            owner,
            .{ .task = task },
            key,
            current.value.execution_revision,
            0,
        ),
        .boot => {
            try putBootSuccession(owner, task, work_id, .ready);
            try putSyntheticStage(
                owner,
                .of(subject, .boot),
                key,
                current.value.execution_revision,
                current.value.revision,
            );
        },
        .residual => try stageDeadResidual(owner, subject, key),
    }
    try owner.pruneSelection(task);
    try ns.commit("test.f4-prune");
    try std.testing.expectEqual(null, try owner.selection(task));
    const stats = try owner.statistics(a);
    try std.testing.expectEqual(@as(u64, 0), stats.unreconciled_selections);
    try std.testing.expectEqual(@as(u64, 0), stats.unreconciled_reserved_nanoseconds);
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

test "native_certification. stale root boot and decided residual stages release selections" {
    try checkDeadPublisherStage(.root);
    try checkDeadPublisherStage(.boot);
    try checkDeadPublisherStage(.residual);
}

test "native_certification. E5 C1 preparing boot stage and marker keep adaptive selection" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("e5-c1-boot"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    owner.frozen = owner.now();
    const task = try submit(&service, a, "e5-c1", text("e5-c1"));
    const id: [32]u8 = @splat(11);
    const subject: certification.Subject = .{ .task = task, .work = id };
    const estimate = std.time.ns_per_ms;
    try std.testing.expectEqual(null, try owner.adaptive(subject, any_pair, estimate, owner.now()));
    const key = (try reselect(owner, subject, any_pair, estimate)) orelse return error.NoSelection;
    owner.certifier().release.?(owner.certifier().context, key);
    const store = &ns.store;
    try store.begin();
    defer store.rollback();
    try putBootSuccession(owner, task, id, .preparing);
    var cur = try store.decodedTask(a, task);
    defer cur.deinit();
    try putSyntheticStage(
        owner,
        .of(subject, .boot),
        key,
        cur.value.execution_revision,
        cur.value.revision,
    );
    try owner.pruneSelection(task);
    try std.testing.expect(contracts.eql((try owner.selection(task)).?.key, key));
    const kind = @backingInt(certification.Kind.request_stage);
    const addr = task ++ id ++ [1]u8{2};
    try store.putCertification(kind, &addr, std.mem.asBytes(&key));
    const arrival = @backingInt(certification.Kind.adaptive_arrival);
    try store.putCertification(arrival, &task, std.mem.asBytes(&key));
    try owner.pruneSelection(task);
    try std.testing.expect(contracts.eql((try owner.selection(task)).?.key, key));
    try putBootSuccession(owner, task, id, .ready);
    try owner.pruneSelection(task);
    try std.testing.expectEqual(null, try owner.selection(task));
    try ns.commit("test.e5-c1");
}

test "native_certification. E5 C4 supersedeWork detaches imported work marker key" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    const task = (try service.submit(scratch, "e5-c4-parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, scratch, task, true);
    const staged = try stageDeferredWork(&service, scratch, task, program);
    const subject: certification.Subject = .{ .task = task, .work = staged.work };
    const publisher = certification.request_stage.Publisher.of(subject, .work);
    const store = &ns.store;
    try store.begin();
    defer store.rollback();
    const addr = task ++ staged.work ++ [1]u8{1};
    const stage_k = @backingInt(certification.Kind.request_stage);
    const arrival_k = @backingInt(certification.Kind.adaptive_arrival);
    try store.putCertification(stage_k, &addr, std.mem.asBytes(&staged.key));
    try store.putCertification(arrival_k, &task, std.mem.asBytes(&staged.key));
    try ns.commit("test.e5-c4-marker");
    const next = (try service.workspaceWork(scratch, task, staged.work)).value;
    _ = try service.workspaceControl(
        scratch,
        "e5-c4-park",
        task,
        staged.work,
        next.execution_revision,
        next.control_revision,
        .park,
    );
    try ns.barrier();
    try std.testing.expectEqual(null, try owner.selection(task));
    const got = try certification.request_stage.stagedKey(scratch, store, publisher);
    try std.testing.expectEqual(null, got);
    try std.testing.expectError(
        error.PrivateStageUnavailable,
        certification.request_stage.loadFor(scratch, store, publisher),
    );
}

test "native_certification. E5 C5 deferred workspaceStart keeps selection and base count" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    const task = (try service.submit(scratch, "e5-c5-parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, scratch, task, false);
    for (0..certification.probation + 2) |i| {
        owner.frozen = owner.now() + 1000 * slice_charge;
        const name = try label(scratch, "e5-c5-warm", i);
        _ = try service.workspaceStart(scratch, name, task, program, &.{}, .{});
        _ = try drain(&service);
    }
    const before_base = (try owner.statistics(scratch)).base_publications;
    for (0..6) |i| {
        owner.frozen = owner.now() + 1000 * slice_charge;
        owner.hold = true;
        owner.probe.replay_allocator = std.testing.failing_allocator;
        defer owner.probe.replay_allocator = null;
        const name = try label(scratch, "e5-c5-start", i);
        const opened = try service.workspaceStart(scratch, name, task, program, &.{}, .{});
        owner.probe.replay_allocator = null;
        owner.hold = false;
        const id = opened.receipt.workspace.?;
        const work = (try service.workspaceWork(scratch, task, id)).value;
        try std.testing.expectEqual(.certification_deferred, work.blocker.?);
        try std.testing.expectEqual(
            before_base,
            (try owner.statistics(scratch)).base_publications,
        );
        if (try owner.selection(task)) |chosen| {
            try std.testing.expect(contracts.eql(chosen.work, id));
            try std.testing.expect(contracts.eql((try owner.ledger(task)).outstanding, chosen.key));
            return;
        }
        _ = try drain(&service);
    }
    return error.NoAdaptiveSelection;
}

test "native_certification. E5 C6 service.park discards stale root stage for exportCheckpoint" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(parent));
    const owner = service.certifier.?;
    const task = (try service.submit(scratch, "e5-c6-root", .{ 25, 5 })).receipt.task;
    const store = &ns.store;
    try store.begin();
    defer store.rollback();
    var cur = try store.decodedTask(scratch, task);
    defer cur.deinit();
    const key: certification.Key = .{ .origin = @splat(5), .issuer = 1, .sequence = 7 };
    try putSyntheticStage(
        owner,
        .{ .task = task },
        key,
        cur.value.execution_revision,
        cur.value.revision,
    );
    try ns.commit("test.e5-c6-stage");
    try service.park(scratch);
    const out_path = try std.fmt.allocPrint(scratch, "{s}.e5-c6.archive", .{owned.path});
    _ = try service.exportCheckpoint(scratch, task, out_path);
}

test "native_certification. T-M1 a repeated Capacity records an adaptive work's dropped key" {
    try tm1WorkSlot(.capacity);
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

test "native_certification. a refused first work turn reaches its start command with the refusal" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const started = try startWorkspace(&service, &owned, a);
    const work = (try service.workspaceWork(a, started.task, started.work)).value;
    const input = work.input_value orelse return error.MissingInput;
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .publish, .times = 1 };
    const reply = try service.workspaceCommand(a, "refused-start", started.task, .{ .work = .{
        .start = .{
            .program = try workspace_support.workspaceRef(a, .program, work.program),
            .input = .{ .reference = try workspace_support.workspaceRef(a, .value, input.digest) },
            .policy = .{},
        },
    } });
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expect(!namespace.store.fenced);
    try std.testing.expectEqual(.rejected, reply.disposition);
    const observed = reply.observation_json.bytes;
    const value = (try native.json.parseAsset(a, observed, observed.len)).value;
    try std.testing.expectEqualStrings("PublicationRefused", value.object.get("error").?.string);
    const refusal = (value.object.get("refusal") orelse return error.RefusalMissing).object;
    try std.testing.expectEqualStrings("InvalidInput", refusal.get("error").?.string);
    try std.testing.expectEqualStrings("deterministic", refusal.get("class").?.string);
    try std.testing.expectEqualStrings("1", refusal.get("count").?.string);
    try std.testing.expect(refusal.get("reason").?.string.len != 0);
    var client: native.client.Client(OwnerTypes) = .{ .service = &service };
    try std.testing.expectEqualStrings("change_premises", client.refusalHint());
    try fair.expectFirstRefusal(&service.scheduling, .{
        .site = .publish,
        .fault = .{ .err = error.InvalidInput, .drops = false, .expect = .deterministic },
    });
    try service.validateWorkspace(a, started.task);
}

fn failSuspendCommit(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
    if (!suspend_fault.armed or suspend_fault.fired != 0) return;
    if (!std.mem.eql(u8, transition, "workspace.publish")) return;
    suspend_fault.fired += 1;
    return error.InjectedFault;
}

const Suspended = struct { Parked, native.workspace.Work };

fn failedRefusalRead(owned: *Owned, a: std.mem.Allocator) !Suspended {
    const parent = owned.parent;
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const parked = try parkWorkspaceTurn(&service, owned);
    const held = try parkedWork(&service, a, parked);
    const driver = service.residents.active.?.driver.work;
    evaluator.kosmos_refusals = .{ .site = .pump, .err = error.InvalidInput, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    const refusal = switch (try driver.pump(1)) {
        .ok => return error.MissingRefusal,
        .refused => |value| value,
    };
    const Turns = native.testing.turn_verdict.Operations(OwnerTypes, OwnerService);
    var failed = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, Turns.refuseCut(
        &service,
        failed.allocator(),
        .{ .task = parked.task, .work = parked.work },
        refusal,
        false,
        .{},
    ));
    try std.testing.expect(failed.has_induced_failure);
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expect(refusal.settlement != null);
    try std.testing.expect(namespace.store.fenced);
    return .{ parked, held };
}

test "native_certification. failed first refusal read restarts with the committed attempt" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    const parked, const original = try failedRefusalRead(&owned, a);
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    const restored = try parkedWork(&service, a, parked);
    try std.testing.expect(contracts.eql(original.outer_operation, restored.outer_operation));
    try std.testing.expectEqual(original.execution_revision, restored.execution_revision);
    try std.testing.expectEqual(null, restored.cut);
    const key = parked.attempt.key;
    try std.testing.expectEqual(null, try jobRow(service.certifier.?, key));
    try pumpWork(&service, a, restored);
    try namespace.barrier();
    try workspace_support.expectKeyLinearity(&service, a);
    try service.validateWorkspace(a, parked.task);
}

test "native_certification. a prior admission refusal cannot excuse failed work publication" {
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
    const parked = try parkWorkspaceTurn(&service, &owned);
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .publish, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    try std.testing.expectError(
        error.PublicationRefused,
        service.submit(a, "rejected-after-park", .{ 25, 5 }),
    );
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expect(!namespace.store.fenced);
    suspend_fault = .{ .armed = true };
    defer suspend_fault = .{};
    namespace.store.observe_transition = failSuspendCommit;
    defer namespace.store.observe_transition = null;
    try std.testing.expectError(error.InjectedFault, readvance(&service, a, parked));
    try std.testing.expectEqual(1, suspend_fault.fired);
    try std.testing.expect(namespace.store.fenced);
}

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

fn suspendRefusal(site: evaluator.RefusalSite, fault: native.kosmos.Error, times: u32) !void {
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
    evaluator.kosmos_refusals = .{ .err = fault, .site = site, .times = times };
    defer evaluator.kosmos_refusals = .{};
    _ = service.workspacePump(scratch, "suspend-refused", parked.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, parked.work),
            .execution_revision = held.execution_revision,
            .control_revision = held.control_revision,
        },
        .base_quantum = 1,
    }) catch |err| if (err != error.PublicationRefused) return err;
    try std.testing.expectEqual(times, evaluator.kosmos_refusals.fired);
    try std.testing.expect(!namespace.store.fenced);
    const refused = try parkedWork(&service, scratch, parked);
    try std.testing.expectEqual(.transient, refused.cut.?.class.?);
    try std.testing.expectEqualStrings(@errorName(fault), try refused.cut.?.@"error".text());
    try std.testing.expect(contracts.eql(held.outer_operation, refused.outer_operation));
    try std.testing.expectEqual(held.execution_revision, refused.execution_revision);
    try service.validateWorkspace(scratch, parked.task);
    for (0..64) |_| {
        const current = try parkedWork(&service, scratch, parked);
        if (current.terminal()) break;
        try pumpWork(&service, scratch, current);
    } else return error.UnfinishedWork;
    try std.testing.expectEqual(null, (try parkedWork(&service, scratch, parked)).cut);
    try service.validateWorkspace(scratch, parked.task);
}

test "native_certification. T-B9a a work suspend's retainCapsule OutOfMemory twice is a refusal" {
    try suspendRefusal(.retain, error.OutOfMemory, 2);
}

test "native_certification. T-B16 a work suspend's copyRecord RegistryFull is a refusal" {
    try suspendRefusal(.copy, error.RegistryFull, 1);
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

test "native_certification. L1 a parked work's slot key has one holder at each barrier" {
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
    const key = parked.attempt.key;
    try workspace_support.expectKeyLinearity(&service, scratch);
    try std.testing.expect(!namespace.custody.contains(key));
    var named: usize = 0;
    for (try workspace_support.committedSlotKeys(&service, scratch)) |slot|
        named += @intFromBool(contracts.eql(slot, key));
    try std.testing.expectEqual(1, named);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .site = .pump, .times = 2 };
    defer evaluator.kosmos_refusals = .{};
    try pumpWork(&service, scratch, try parkedWork(&service, scratch, parked));
    try namespace.barrier();
    try workspace_support.expectKeyLinearity(&service, scratch);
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

test "native_certification. a fenced capsule cannot renew the restarted turn's retry budget" {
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
    const parked = try parkWorkspaceTurn(&service, &owned);
    const held = try parkedWork(&service, a, parked);
    try namespace.store.begin();
    try service.certifier.?.importFence(parkedPair(parked), .{});
    try namespace.commit("certification.test-fence");
    const Lifecycle = native.testing.lifecycle.Operations(OwnerTypes, OwnerService);
    if (service.residents.active != null) try Lifecycle.endActive(&service, .discard);
    defer evaluator.kosmos_refusals = .{};
    for (1..4) |attempt| {
        const before = try parkedWork(&service, a, parked);
        try waitForWork(&service, before);
        const operation = try std.fmt.allocPrint(a, "restart-refusal-{d}", .{attempt});
        evaluator.kosmos_refusals = .{ .site = .pump, .err = error.Busy, .times = 1 };
        try pumpOneSlice(&service, a, before, operation);
        try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
        const after = try parkedWork(&service, a, parked);
        try std.testing.expect(contracts.eql(held.outer_operation, after.outer_operation));
        const cut = after.cut orelse return error.MissingRefusal;
        try std.testing.expectEqual(.transient, cut.class.?);
        try std.testing.expectEqual(attempt, cut.refusals);
        try std.testing.expectEqual(attempt == 3, after.blocker == .publication_refused);
        try service.validateWorkspace(a, parked.task);
    }
}

fn fencedWorkRefusal(guarded: bool, site: evaluator.RefusalSite, retry: bool) !void {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const service = &fixture.service;
    const before = if (guarded) guard: {
        const started = try guardedQuestion(service, a, &fixture.roots);
        break :guard try suspendGuardReference(service, a, started);
    } else try parkedWork(service, a, try parkWorkspaceTurn(service, &fixture.owned));
    const pending = (if (guarded) before.guard.?.reference_operation else before.outer_operation).?;
    const Refusals = native.testing.turn_verdict.Operations(OwnerTypes, OwnerService);
    var pos = try Refusals.position(service, a, pending.capsule, 0);
    defer pos.deinit();
    const floor = pos.at.revision + 1;
    const parked: Parked = .{
        .task = before.task,
        .work = before.id,
        .attempt = pending.attempt.?,
    };
    try fenceSuspendedCut(service, parked);
    try fixture.reopen();
    defer evaluator.kosmos_refusals = .{};
    var work = try parkedWork(service, a, parked);
    if (retry) {
        evaluator.kosmos_refusals = .{ .site = site, .err = error.Busy, .times = 1 };
        try pumpOneSlice(service, a, work, "restart-transient");
        try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
        work = try parkedWork(service, a, parked);
        try std.testing.expectEqual(.transient, work.cut.?.class.?);
        try std.testing.expectEqual(pending.capsule, work.cut.?.at.?.capsule.?);
        try waitForWork(service, work);
    }
    evaluator.kosmos_refusals = .{ .site = site, .err = error.InvalidInput, .times = 1 };
    try pumpOneSlice(service, a, work, "restart-permanent");
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const after = try parkedWork(service, a, parked);
    try std.testing.expectEqual(before.checkpoint, after.checkpoint);
    try std.testing.expectEqual(.publication_refused, after.blocker.?);
    try std.testing.expectEqual(.deterministic, after.cut.?.class.?);
    try std.testing.expectEqual(floor, after.floor.?);
    try expectRetiredCut(after);
    if (guarded) {
        try std.testing.expectEqual(null, after.guard.?.reference_operation);
        try std.testing.expectEqual(before.guard.?.revision + 1, after.guard.?.revision);
        try std.testing.expect(contracts.eql(
            before.guard.?.candidate_segment,
            after.guard.?.candidate_segment,
        ));
    }
    const stamp = after.cut.?.at.?;
    if (retry) {
        try std.testing.expectEqual(work.cut.?.at.?, stamp);
    } else {
        try std.testing.expectEqual(null, stamp.capsule);
        try std.testing.expectEqual(floor, stamp.origin);
        try std.testing.expectEqual(floor + @as(u64, @intFromBool(site == .pump)), stamp.revision);
    }
    try service.validateWorkspace(a, parked.task);
}

test "native_certification. a retired fenced work stamps progress from its restart floor" {
    for ([_]bool{ false, true }) |guarded| {
        for ([_]evaluator.RefusalSite{ .advance, .pump }) |site| {
            try fencedWorkRefusal(guarded, site, false);
            try fencedWorkRefusal(guarded, site, true);
        }
    }
}

test "native_certification. a reused work resident stamps a refused advance from its checkpoint" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const service = &fixture.service;
    const started = try startWorkspace(service, &fixture.owned, a);
    const initial = try fixture.work(started);
    const resident = service.residents.active orelse return error.MissingResident;
    try std.testing.expectEqual(started.work, resident.subject.work);
    const opens = service.scheduling.resident_opens;
    try advanceListWork(service, a, started);
    const published = try fixture.work(started);
    try std.testing.expectEqual(initial.execution_revision + 1, published.execution_revision);
    try std.testing.expect(!published.terminal());
    try std.testing.expectEqual(null, published.outer_operation);
    try std.testing.expectEqual(null, published.cut);
    try std.testing.expectEqual(resident.driver.work, service.residents.active.?.driver.work);

    evaluator.kosmos_refusals = .{ .site = .advance, .err = error.Busy, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    try s6cPumpQuantum(service, a, published, 1);
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expectEqual(opens, service.scheduling.resident_opens);
    const refused = try fixture.work(started);
    try std.testing.expectEqual(published.execution_revision, refused.execution_revision);
    try std.testing.expectEqual(published.checkpoint, refused.checkpoint);
    try std.testing.expectEqual(null, refused.outer_operation);
    const cut = refused.cut orelse return error.MissingRefusal;
    try std.testing.expectEqual(.transient, cut.class.?);
    try std.testing.expectEqualStrings("Busy", try cut.@"error".text());
    const stamp = cut.at orelse return error.MissingPosition;
    try std.testing.expectEqual(null, stamp.capsule);
    try std.testing.expectEqual(1, stamp.revision);

    try service.park(a);
    const task = (try service.task(a, started.task)).value;
    _ = try service.resumeTask(a, "resume-work", started.task, task.revision);
    const resumed = try fixture.work(started);
    try std.testing.expectEqual(1, resumed.cut.?.reopens);
    try std.testing.expectEqual(stamp, resumed.cut.?.at.?);
    try waitForWork(service, resumed);
    try pumpOneSlice(service, a, resumed, "progress-work");
    const progressed = try fixture.work(started);
    const pending = progressed.outer_operation orelse return error.TurnNotParked;
    try std.testing.expectEqual(pending.capsule, progressed.cut.?.at.?.capsule.?);
    try std.testing.expect(progressed.cut.?.at.?.revision > stamp.revision);
    try std.testing.expectEqual(0, progressed.cut.?.reopens);
    try service.validateWorkspace(a, started.task);
}

test "native_certification. T-N2 a sliced work's transient plan makes no Kosmos call" {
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
    evaluator.kosmos_refusals = .{ .err = error.RegistryFull, .site = .pump, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_calls = .{};
    _ = service.workspacePump(scratch, "plan-calls", parked.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, parked.work),
            .execution_revision = held.execution_revision,
            .control_revision = held.control_revision,
        },
        .base_quantum = 1,
    }) catch |err| if (err != error.PublicationRefused) return err;
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expectEqual(0, evaluator.kosmos_calls.retain_capsule);
    try std.testing.expectEqual(0, evaluator.kosmos_calls.copy_record);
    try std.testing.expectEqual(0, evaluator.kosmos_calls.begin_advance);
    try std.testing.expect(!namespace.store.fenced);
    const refused = try parkedWork(&service, scratch, parked);
    try std.testing.expectEqual(.transient, refused.cut.?.class.?);
    try std.testing.expect(contracts.eql(held.outer_operation, refused.outer_operation));
    try service.validateWorkspace(scratch, parked.task);
}

const s6c_work_sites = [_]evaluator.RefusalSite{
    .advance, .adopt, .pump, .publish, .retain, .copy, .runtime,
};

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

fn s6cWorkReach(
    service: *OwnerService,
    owned: *Owned,
    scratch: std.mem.Allocator,
    cell: fair.S6cCell,
    restored: ?Parked,
) !Started {
    if (cell.site == .advance) {
        const started = try startWorkspace(service, owned, scratch);
        try advanceListWork(service, scratch, started);
        const before = try s6cWork(service, scratch, started);
        evaluator.kosmos_refusals = cell.injection();
        try s6cPumpQuantum(service, scratch, before, 1);
        return started;
    }
    const parked = restored orelse try parkWorkspaceTurn(service, owned);
    const started: Started = .{ .task = parked.task, .work = parked.work };
    evaluator.kosmos_refusals = cell.injection();
    if (cell.site == .retain or cell.site == .copy or cell.site == .runtime) {
        try s6cPumpQuantum(service, scratch, try s6cWork(service, scratch, started), 1);
        return started;
    }
    for (0..64) |_| {
        if (evaluator.kosmos_refusals.fired == cell.fires()) return started;
        try pumpWork(service, scratch, try s6cWork(service, scratch, started));
    }
    return error.FaultNotReached;
}

fn s6cWorkServes(
    service: *OwnerService,
    scratch: std.mem.Allocator,
    started: Started,
    cell: fair.S6cCell,
) !void {
    evaluator.kosmos_refusals = .{};
    try service.validateWorkspace(scratch, started.task);
    if (cell.expect() == .deterministic) {
        const blocked = try s6cWork(service, scratch, started);
        try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
        return;
    }
    for (0..64) |_| {
        const current = try s6cWork(service, scratch, started);
        if (current.terminal()) break;
        try pumpWork(service, scratch, current);
    } else return error.UnfinishedWork;
    try std.testing.expectEqual(null, (try s6cWork(service, scratch, started)).cut);
    try service.validateWorkspace(scratch, started.task);
}

fn s6cRestoredWork(owned: *Owned, cell: fair.S6cCell) !?Parked {
    if (cell.site != .adopt) return null;
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    return try parkWorkspaceTurn(&service, owned);
}

fn s6cL6Work(cell: fair.S6cCell) !void {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    const restored = try s6cRestoredWork(&owned, cell);
    var namespace = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(parent));
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    defer evaluator.kosmos_refusals = .{};
    const started = try s6cWorkReach(&service, &owned, scratch, cell, restored);
    try std.testing.expectEqual(cell.fires(), evaluator.kosmos_refusals.fired);
    try std.testing.expect(!namespace.store.fenced);
    try fair.s6cExpectRecord((try s6cWork(&service, scratch, started)).cut, cell);
    try s6cWorkServes(&service, scratch, started, cell);
}

fn s6cL6WorkStart(cell: fair.S6cCell) !void {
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
    defer evaluator.kosmos_refusals = .{};
    const task = (try service.submit(scratch, "s6c-parent", .{ 25, 5 })).receipt.task;
    const document = try native.source_records.encode(
        scratch,
        try workspace_sources.listLength(&owned.builder),
    );
    var diagnostic: native.program_construction.Diagnostic = .{};
    const program = try service.workspaceBuild(scratch, "s6c-build", task, document, &diagnostic);
    const input = try scratch.alloc(u8, 32 * 9 + 1);
    var writer: horos.data.wire.Writer = .{ .output = input };
    for (0..32) |index| {
        try writer.natural(1);
        try writer.fixed(u64, @intCast(index));
    }
    try writer.natural(0);
    evaluator.kosmos_refusals = cell.injection();
    try std.testing.expectError(error.PublicationRefused, service.workspaceStart(
        scratch,
        "s6c-start",
        task,
        program.receipt.workspace.?,
        input,
        .{},
    ));
    try fair.expectFirstRefusal(&service.scheduling, cell);
    try std.testing.expectEqual(cell.fires(), evaluator.kosmos_refusals.fired);
    try std.testing.expect(!namespace.store.fenced);
    try std.testing.expect(service.residents.active == null);
    evaluator.kosmos_refusals = .{};
    const started = try startWorkspace(&service, &owned, scratch);
    try advanceListWork(&service, scratch, started);
    const busy: fair.S6cCell = .{ .site = .publish, .fault = fair.s6c_faults[3] };
    try s6cWorkServes(&service, scratch, started, busy);
}

test "native_certification. L6 no refusal escapes the pump: work and work-start cells" {
    var failed: u32 = 0;
    for (fair.s6c_faults) |fault| {
        for (s6c_work_sites) |site| {
            const cell: fair.S6cCell = .{ .site = site, .fault = fault };
            s6cL6Work(cell) catch |err| {
                cell.report("work", err);
                failed += 1;
            };
        }
        const first: fair.S6cCell = .{ .site = .publish, .fault = fault };
        s6cL6WorkStart(first) catch |err| {
            first.report("work-start", err);
            failed += 1;
        };
    }
    try std.testing.expectEqual(0, failed);
}

fn s6cGuardRefusal(cell: fair.S6cCell) !void {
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
    var roots: [1][32]u8 = .{@splat(0)};
    const started = try guardedQuestion(&service, a, &roots);
    for (0..16) |round| {
        const pending = try s6cWork(&service, a, started);
        if (pending.guard.?.candidate_segment != null) break;
        _ = try pumpGuarded(&service, a, started, try label(a, "candidate", round), 1048576);
    } else return error.CandidateSegmentMissing;
    const quantum: u64 = switch (cell.site) {
        .copy, .retain, .runtime => 1,
        else => 1048576,
    };
    evaluator.kosmos_refusals = cell.injection();
    defer evaluator.kosmos_refusals = .{};
    const result = pumpGuarded(&service, a, started, "guard-refusal", quantum);
    if (result) |_| {} else |err| if (err != error.PublicationRefused) return err;
    try std.testing.expectEqual(cell.fires(), evaluator.kosmos_refusals.fired);
    try std.testing.expect(!namespace.store.fenced);
    const refused = try s6cWork(&service, a, started);
    try fair.s6cExpectRecord(refused.cut, cell);
    evaluator.kosmos_refusals = .{};
    if (cell.expect() == .deterministic) {
        try std.testing.expectEqual(.publication_refused, refused.blocker.?);
    } else {
        try waitForWork(&service, refused);
        const next = try pumpGuarded(&service, a, started, "guard-retry", 1048576);
        try std.testing.expect(next.execution_revision > refused.execution_revision);
        try std.testing.expectEqual(null, next.cut);
        try std.testing.expectEqual(.agreed, next.guard.?.disposition);
    }
    try service.validateWorkspace(a, started.task);
}

fn s6cGuardRefusals(sites: []const evaluator.RefusalSite) !void {
    var failed: u32 = 0;
    for (fair.s6c_faults) |fault| for (sites) |site| {
        const cell: fair.S6cCell = .{ .site = site, .fault = fault };
        s6cGuardRefusal(cell) catch |err| {
            cell.report("guard", err);
            failed += 1;
        };
    };
    try std.testing.expectEqual(0, failed);
}

test "native_certification. L6 no refusal escapes the pump: guarded reference calls: execution" {
    try s6cGuardRefusals(&.{ .advance, .pump });
}

test "native_certification. L6 no refusal escapes the pump: guarded reference calls: quantum 1" {
    try s6cGuardRefusals(&.{ .retain, .copy, .runtime });
}

test "native_certification. L6 no refusal escapes the pump: guarded reference calls: publication" {
    try s6cGuardRefusals(&.{ .publish, .observe });
}

var s6c_adaptive: struct {
    cell: ?fair.S6cFenceCell = null,
    owner: ?*certification.Owner = null,
    task: [16]u8 = @splat(0),
    work: ?[32]u8 = null,
    selected: u32 = 0,
} = .{};

fn s6cAdaptiveTransition(store: *Store, transition: []const u8) anyerror!void {
    const held = &s6c_adaptive;
    const cell = held.cell orelse return;
    if (held.selected == 0 and std.mem.eql(u8, transition, "certification.selection")) {
        const chosen = try held.owner.?.selection(held.task) orelse return error.MissingSelection;
        try std.testing.expectEqual(@intFromBool(held.work != null), chosen.has_work);
        if (held.work) |id| try std.testing.expectEqual(id, chosen.work);
        held.selected += 1;
        fair.s6c_step_b.key = chosen.key;
        cell.inject();
        return;
    }
    try fair.s6cFailStepB(store, transition);
}

fn s6cAdaptiveStep(service: anytype, parent: std.mem.Allocator, task: [16]u8) !bool {
    var frame = std.heap.ArenaAllocator.init(parent);
    defer frame.deinit();
    const a = frame.allocator();
    switch (try service.pump(a)) {
        .work => |work| try perform(service, parent, a, work),
        else => {},
    }
    var value = try service.task(a, task);
    defer value.deinit();
    return value.value.terminal();
}

fn s6cAdaptiveStopped(cell: fair.S6cFenceCell) anyerror {
    return switch (cell.failure) {
        .record => error.InjectedFault,
        .teardown => error.Busy,
        .none => error.Unfaulted,
    };
}

fn s6cL9Adaptive(cell: fair.S6cFenceCell) !void {
    const parent = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const path = try fixture.path("s6c-adaptive");
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const scratch = arena.allocator();
    const owner = service.certifier.?;
    try warm(&service, parent, certification.probation);
    _ = try drain(&service);
    var instant = owner.now();
    owner.frozen = instant;
    defer fair.s6cClearFence();
    const task = try submit(&service, parent, "s6c-adaptive", text("s6c-adaptive"));
    if (cell.cancelling) _ = try service.requestCancel(scratch, "s6c-cancelling", task, "stop");
    s6c_adaptive = .{ .cell = cell, .owner = owner, .task = task };
    defer s6c_adaptive = .{};
    fair.s6c_step_b.namespace = &namespace;
    namespace.store.observe_transition = s6cAdaptiveTransition;
    defer namespace.store.observe_transition = null;
    const stopped = for (0..64) |_| {
        instant += 1000 * slice_charge;
        owner.frozen = instant;
        const finished = s6cAdaptiveStep(&service, parent, task) catch |err| break err;
        if (cell.failure == .none and fair.s6c_step_b.seen != 0) break error.Unfaulted;
        if (fair.S6cFenceCell.faulted() != 0) return error.FaultSwallowed;
        if (finished) return error.NoAdaptiveSelection;
    } else return error.FaultNotReached;
    try s6cCheckAdaptive(&service, scratch, cell, stopped);
}

fn s6cCheckAdaptive(
    service: anytype,
    scratch: std.mem.Allocator,
    cell: fair.S6cFenceCell,
    stopped: anyerror,
) !void {
    const namespace = service.namespace;
    try std.testing.expectEqual(s6cAdaptiveStopped(cell), stopped);
    const step = fair.s6c_step_b;
    try std.testing.expectEqual(1, s6c_adaptive.selected);
    try std.testing.expectEqual(1, evaluator.refusals.fired + evaluator.kosmos_refusals.fired);
    try std.testing.expectEqual(@intFromBool(cell.failure != .none), fair.S6cFenceCell.faulted());
    try std.testing.expectEqual(cell.fenced(), namespace.store.fenced);
    if (cell.failure != .teardown) {
        try std.testing.expectEqual(1, step.seen);
        try std.testing.expect(step.arrived != step.mapped);
        if (!cell.settles()) try std.testing.expect(step.arrived);
    }
    if (namespace.store.fenced) return;
    try namespace.barrier();
    try std.testing.expect(!namespace.custody.contains(step.key.?));
    try std.testing.expectEqual(0, namespace.refusals.count);
    try workspace_support.expectKeyLinearity(service, scratch);
}

fn s6cL9AdaptiveWork(cell: fair.S6cFenceCell) !void {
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
    const started = try warmAdaptiveWork(&service, &owned, scratch);
    _ = try drain(&service);
    const owner = service.certifier.?;
    s6c_adaptive = .{ .cell = cell, .owner = owner, .task = started.task, .work = started.work };
    defer s6c_adaptive = .{};
    defer fair.s6cClearFence();
    fair.s6c_step_b.namespace = &namespace;
    namespace.store.observe_transition = s6cAdaptiveTransition;
    defer namespace.store.observe_transition = null;
    const stopped = for (0..32) |turn| {
        owner.frozen = owner.now() + 1000 * slice_charge;
        const work = try s6cWork(&service, scratch, started);
        if (work.terminal()) return error.NoAdaptiveSelection;
        const command: native.workspace.Command = if (cell.cancelling)
            .{ .cancel = .{ .bytes = "stop" } }
        else
            .advance;
        _ = service.workspaceControl(
            scratch,
            try label(scratch, "adaptive-work-control", turn),
            started.task,
            started.work,
            work.execution_revision,
            work.control_revision,
            command,
        ) catch |err| {
            if (err == error.PublicationRefused and fair.s6c_step_b.seen == 1)
                break error.Unfaulted;
            break err;
        };
        if (cell.failure == .none and fair.s6c_step_b.seen != 0) break error.Unfaulted;
        if (fair.S6cFenceCell.faulted() != 0) return error.FaultSwallowed;
    } else return error.FaultNotReached;
    try s6cCheckAdaptive(&service, scratch, cell, stopped);
}

test "native_certification. L9 the fence matrix: adaptive root cells and T-N1" {
    try s6cAdaptiveMatrix(s6cL9Adaptive, "root");
}

test "native_certification. L9 the fence matrix: adaptive work cells" {
    try s6cAdaptiveMatrix(s6cL9AdaptiveWork, "work");
}

fn s6cAdaptiveMatrix(comptime check: anytype, subject: []const u8) !void {
    var failed: u32 = 0;
    const classes = [_]fair.S6cClass{ .kosmos_transient, .kosmos_deterministic, .owner_certified };
    for (classes) |class| for ([_]fair.S6cFailure{ .record, .teardown, .none }) |failure| {
        for ([_]bool{ false, true }) |cancelling| {
            const cell: fair.S6cFenceCell = .{
                .class = class,
                .failure = failure,
                .cancelling = cancelling,
                .key = .adaptive,
            };
            check(cell) catch |err| {
                cell.report(subject, err);
                failed += 1;
            };
        }
    };
    try std.testing.expectEqual(0, failed);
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

test "native_certification. live probation refusals restore capacity and reject partial rows" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("live-refusal"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    _ = try overflowSchedule(&service);
    const pair = try rewrittenPair(a, owner);
    const full = try owner.pairState(pair);
    try std.testing.expectEqual(certification.refusal_envelope, full.pending_refusals);
    const raw = std.mem.asBytes(&full);
    inline for (.{
        @offsetOf(certification.PairState, "pending_refusals"),
        @offsetOf(certification.PairState, "executor"),
        @offsetOf(certification.PairState, "pending_publications"),
    }) |size| {
        try std.testing.expectError(
            error.CorruptState,
            certification.PairState.fromRow(raw[0..size]),
        );
    }
    const other: certification.Pair = .{
        .artifact = @splat(0x71),
        .compiler = @splat(0x72),
        .code = @splat(0x73),
    };
    const residual: certification.Job = .{
        .key = .{ .issuer = 99, .sequence = 1 },
        .pair = .of(other),
        .task = @splat(0x74),
        .has_work = 0,
        .work = @splat(0),
        .image = @splat(0x75),
        .ordinal = 1,
        .revision = 1,
        .obligation = .probation,
        .outcome = .refusal,
        .phase = .residual,
        .estimate = 1,
        .bytes = 1,
    };
    try namespace.store.begin();
    const job_kind = @backingInt(certification.Kind.job);
    try namespace.store.putCertification(
        job_kind,
        std.mem.asBytes(&residual.key),
        std.mem.asBytes(&residual),
    );
    try namespace.commit("test.unrelated-residual");
    try std.testing.expectEqual(certification.refusal_envelope, try drain(&service));
    try std.testing.expectEqual(@as(u64, 0), (try owner.pairState(pair)).pending_refusals);
    try readmitRefusal(&service, excess_refusals);
    try std.testing.expectEqual(@as(u64, 1), (try owner.pairState(pair)).pending_refusals);
    const stats = try owner.statistics(a);
    try std.testing.expectEqual(
        certification.refusal_envelope + excess_refusals + 1,
        stats.probation_refusals,
    );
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

test "native_certification. staged fence and hold stay isolated until barrier seals" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("stage-iso"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const task: [16]u8 = @splat(0x44);
    const pair: certification.Pair = .{
        .artifact = @splat(0x54),
        .compiler = @splat(0x55),
        .code = @splat(0x56),
    };
    try namespace.store.begin();
    try owner.adoptHold(task);
    namespace.store.rollback();
    try std.testing.expect(!owner.holds(task));
    try namespace.store.begin();
    try owner.importFence(pair, .{ .issuer = 5, .sequence = 1, .step = 1, .field = 1 });
    try namespace.stage("test.staged-fence");
    try std.testing.expect(!try owner.fenced(pair));
    try namespace.barrier();
    try std.testing.expect(try owner.fenced(pair));
}

test "native_certification. drainVerifications requires quiescent and summary counts lost" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("lost-stat"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const task: [16]u8 = @splat(0x61);
    const pair: certification.Pair = .{
        .artifact = @splat(0x71),
        .compiler = @splat(0x72),
        .code = @splat(0x73),
    };
    try namespace.store.begin();
    defer namespace.store.rollback();
    try std.testing.expectError(error.Busy, owner.drainVerifications());
    const ledger: certification.Ledger = .{ .task = task, .lost = 42 };
    try namespace.store.putCertification(
        @backingInt(certification.Kind.ledger),
        &task,
        std.mem.asBytes(&ledger),
    );
    const prob: certification.Job = .{
        .key = .{ .issuer = 3, .sequence = 1 },
        .pair = .of(pair),
        .task = task,
        .has_work = 0,
        .work = @splat(0),
        .image = @splat(1),
        .ordinal = 1,
        .revision = 1,
        .obligation = .probation,
        .outcome = .publication,
        .estimate = 1,
        .lost = 17,
        .bytes = 1,
    };
    var adapt = prob;
    adapt.key.sequence = 2;
    adapt.obligation = .adaptive;
    adapt.lost = 42;
    try namespace.store.putCertification(
        @backingInt(certification.Kind.job),
        std.mem.asBytes(&prob.key),
        std.mem.asBytes(&prob),
    );
    try namespace.store.putCertification(
        @backingInt(certification.Kind.job),
        std.mem.asBytes(&adapt.key),
        std.mem.asBytes(&adapt),
    );
    try namespace.commit("test.lost-rows");
    const stats = try owner.statistics(a);
    try std.testing.expectEqual(@as(u64, 59), stats.lost);
}

test "native_certification. close persists ineligible ledger and expose marks staged fences" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("e2-cert"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const task: [16]u8 = @splat(0x62);
    try namespace.store.begin();
    try owner.close(task);
    try namespace.commit("test.close-ineligible");
    const kind = @backingInt(certification.Kind.ledger);
    const saved = (try namespace.store.certification(a, kind, &task)).?;
    defer a.free(saved);
    const size = @sizeOf(certification.Ledger);
    try std.testing.expectEqual(size, saved.len);
    const ledger = std.mem.bytesToValue(certification.Ledger, saved[0..size]);
    try std.testing.expectEqual(@as(u8, 1), ledger.closed);
    const sub: certification.Subject = .{ .task = @splat(0x63) };
    const pair: certification.Pair = .{
        .artifact = @splat(0x74),
        .compiler = @splat(0x75),
        .code = @splat(0x76),
    };
    const certified: native.evaluator.Certified = .{
        .pair = pair,
        .attempt = null,
        .executor = .compiled,
    };
    try namespace.store.begin();
    try owner.importFence(pair, .{ .issuer = 5, .sequence = 2, .step = 1, .field = 1 });
    try namespace.stage("test.stage-fence-expose");
    try namespace.stageHold(sub.task);
    try namespace.stageHold(sub.task);
    try std.testing.expectEqual(@as(usize, 1), namespace.staged_holds.items.len);
    try namespace.store.begin();
    try owner.settle(sub, 1, certified, service.roots.source(), null);
    try namespace.commit("test.expose-under-staged-fence");
    try std.testing.expect(try owner.suspected(sub));
}

test "native_certification. expose covers indirect pair under staged fence" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("e4-cert"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const fenced_pair: certification.Pair = .{
        .artifact = @splat(0x81),
        .compiler = @splat(0x82),
        .code = @splat(0x83),
    };
    const sibling_pair: certification.Pair = .{
        .artifact = @splat(0x81),
        .compiler = @splat(0x82),
        .code = @splat(0x84),
    };
    const sub: certification.Subject = .{ .task = @splat(0x85) };
    const certified: native.evaluator.Certified = .{
        .pair = sibling_pair,
        .attempt = null,
        .executor = .compiled,
    };
    try namespace.store.begin();
    try owner.importFence(fenced_pair, .{ .issuer = 6, .sequence = 1, .step = 1, .field = 1 });
    try namespace.stage("test.stage-indirect-fence");
    try namespace.store.begin();
    try owner.settle(sub, 1, certified, service.roots.source(), null);
    try namespace.commit("test.expose-under-staged-indirect-fence");
    try std.testing.expect(try owner.suspected(sub));
}

test "native_certification. split windows retain retired uses without exhausting live slots" {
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

    for (0..3) |i| {
        const task: [16]u8 = @splat(@intCast(i + 1));
        const subject: certification.Subject = .{ .task = task, .work = switch (i) {
            0 => null,
            1 => @splat(0),
            else => @splat(3),
        } };
        const job: certification.Job = .{
            .key = .{ .issuer = 31, .sequence = i + 1 },
            .pair = .of(pair),
            .task = task,
            .has_work = @intFromBool(subject.work != null),
            .work = subject.work orelse @splat(0),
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
        try fillSplitWindow(owner, subject, pair, job);
    }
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

test "native_certification. adaptive jobs settle independently for root and zero work" {
    var held: VerifierFixture = undefined;
    try held.init("adaptive-work-tags");
    defer held.deinit();
    try warm(&held.service, std.testing.allocator, certification.probation);
    _ = try drain(&held.service);
    for ([_]bool{ false, true }) |work| {
        for ([_]bool{ false, true }) |incomplete|
            try settleTaggedJob(&held.service, work, incomplete);
    }
}

fn settleTaggedJob(service: anytype, work: bool, incomplete: bool) !void {
    const owner = service.certifier.?;
    const ns = service.namespace;
    const root = certification.Subject{ .task = @splat(0x41 + @as(u8, @intFromBool(work)) +
        @as(u8, @intFromBool(incomplete)) * 2) };
    const zero = certification.Subject{ .task = root.task, .work = @splat(0) };
    const subject = if (work) zero else root;
    const other = if (work) root else zero;
    _ = try selectStepsAt(ns, service, subject, slice_charge, if (work) 5 else 1);
    const job = try onlyJob(owner);
    const pair = job.pair.toPair();
    const before = (try owner.exposure(subject, pair)).?;
    const sibling = try owner.exposure(other, pair);
    try std.testing.expectEqual(1, before.unchecked);
    try std.testing.expectEqual(job.revision, before.first);
    try std.testing.expectEqual(null, sibling);
    if (incomplete) owner.probe.slice_verdict = incompleteComparison;
    defer owner.probe.slice_verdict = null;
    const agreements = (try owner.pairState(pair)).agreements;
    for (0..64) |_| {
        if (!try fundSlice(owner)) break;
        try std.testing.expect(try fundedCertify(service));
    } else return error.ReplayDidNotFinish;
    const confirmed = (try owner.pairState(pair)).agreements;
    try std.testing.expectEqual(agreements + @intFromBool(!incomplete), confirmed);
    const after = (try owner.exposure(subject, pair)).?;
    try std.testing.expectEqual(before.uses, after.uses);
    try std.testing.expectEqual(@as(u64, @intFromBool(incomplete)), after.unchecked);
    try std.testing.expectEqual(if (incomplete) job.revision else 0, after.first);
    try std.testing.expectEqual(after.first, after.last);
    try std.testing.expectEqualDeep(sibling, try owner.exposure(other, pair));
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

const ForkOrigin = enum { controller, imported, disjoint };

fn publishAfterCopy(mode: ForkOrigin, agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("copy-publication");
    defer held.deinit();
    const owner = held.service.certifier.?;
    const a = held.fixture.arena.allocator();
    try warm(&held.service, a, certification.probation);
    _ = try drain(&held.service);
    const pair = try rewrittenPair(a, owner);
    const root: certification.Subject = .{ .task = @splat(82) };
    const zero: certification.Subject = .{ .task = root.task, .work = @splat(0) };
    const count: u64 = if (mode == .disjoint) 1 else 2;
    const common: u64 = switch (mode) {
        .controller => count,
        .imported, .disjoint => 0,
    };
    try seedFixedCopy(owner, pair, root, zero, mode, count);
    const before = (try owner.exposure(root, pair)).?;
    try std.testing.expectEqual(count, before.unchecked);
    const prior = (try owner.exposure(zero, pair)).?;
    try std.testing.expectEqual(count, prior.unchecked);
    try expectShared(owner, zero, pair, common);
    const key = try selectStepsAt(&held.namespace, &held.service, zero, slice_charge, 8);
    const job = (try queuedJob(owner, key)).?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const pending = (try owner.exposure(zero, pair)).?;
    try std.testing.expectEqual(count + 1, pending.unchecked);
    const rest = (try projectRemaining(owner, job)) orelse return error.LostCoverage;
    try std.testing.expectEqual(count, rest.count);
    try std.testing.expectEqual(prior.first, rest.first);
    try std.testing.expectEqual(prior.last, rest.last);
    try std.testing.expect(!try replayOn(owner, root, job));
    try owner.releaseExposure(job, agree);
    const after = (try owner.exposure(zero, pair)).?;
    try std.testing.expectEqual(count + @as(u64, @intFromBool(!agree)), after.unchecked);
    try std.testing.expectEqualDeep(before, (try owner.exposure(root, pair)).?);
    try expectShared(owner, zero, pair, common);
}

fn seedFixedCopy(
    owner: *certification.Owner,
    pair: certification.Pair,
    root: certification.Subject,
    zero: certification.Subject,
    mode: ForkOrigin,
    count: u64,
) !void {
    const ns = owner.namespace;
    try ns.store.begin();
    defer ns.store.rollback();
    const source: certification.Exposure = .{
        .task = root.task,
        .pair = .of(pair),
        .uses = count,
        .unchecked = count,
        .first = 1,
        .last = count,
    };
    try owner.putExposure(root, pair, source);
    switch (mode) {
        .controller => try owner.activateController(root.task, @splat(0), @splat(16)),
        .imported, .disjoint => {
            var value: certification.Exposure = .{
                .task = zero.task,
                .has_work = 1,
                .uses = count,
                .pair = source.pair,
            };
            const start: u64 = if (mode == .disjoint) 5 else 1;
            try owner.inheritExposure(zero, pair, &value, .{
                .first = start,
                .last = start + count - 1,
                .count = count,
            }, null);
        },
    }
    try ns.commit("certification.test-fixed-copy");
}

test "native_certification. a copied residual can publish its own keyed revision" {
    try publishAfterCopy(.controller, true);
}

test "native_certification. a root and disjoint fixed import stay independent" {
    try publishAfterCopy(.disjoint, false);
    try publishAfterCopy(.imported, true);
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

fn holdCancellation(service: *OwnerService, a: std.mem.Allocator) !native.workspace.Work {
    const owner = service.certifier.?;
    const task = (try service.submit(a, "parent", .{ 25, 5 })).receipt.task;
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const module = try workspace_sources.requestingDisposal(&builder);
    const encoded = try native.source_records.encode(a, module);
    const built = try service.workspaceCommand(a, "build-disposal", task, .{
        .program = .{ .build = .{
            .source = .{ .json_text = .{ .bytes = encoded } },
            .source_kind = .source_records,
            .exposures = .{ .items = &.{.{ .effect = 0, .class = .observation }} },
        } },
    });
    const program = try workspace_support.nativeIdentity(built.program.?);
    const started = try service.workspaceStart(a, "start", task, program, &.{}, .{});
    const id = started.receipt.workspace.?;
    const work = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.yielded, work.outcome_kind);
    owner.hold = true;
    owner.probe.verdict = incompleteComparison;
    _ = try service.workspaceControl(
        a,
        "cancel",
        task,
        id,
        work.execution_revision,
        work.control_revision,
        .{ .cancel = .{ .bytes = "cancel" } },
    );
    const held = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.certification_incomplete, held.blocker.?);
    try std.testing.expect(held.cancellation != null and !held.cancellation_applied);
    try std.testing.expectEqual(null, held.outer_operation);
    try std.testing.expectEqual(work.execution_revision, held.execution_revision);
    return held;
}

fn trackComparison(verdict: certification.Verdict) certification.Verdict {
    return keepComparedVerdict(countComparison(verdict));
}

fn abandonedStage(failure: native.kosmos.Error) !void {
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
    const held = try holdCancellation(&service, a);
    const stage = certification.request_stage;
    const subject: certification.Subject = .{ .task = held.task, .work = held.id };
    var prior = (try stage.load(a, &namespace.store, subject)).?;
    defer prior.deinit();
    const previous = prior.value.key.?;
    const kind = @backingInt(certification.Kind.request_stage);
    const rows = try namespace.store.certifications(a, kind);
    try std.testing.expectEqual(1, rows.len);
    evaluator.kosmos_refusals = .{ .err = failure, .site = .capsule, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    const reply = try service.workspaceCommand(a, "held-cut", held.task, .{
        .work = .{ .request_cut = .{
            .expected = .{
                .work = try workspace_support.workspaceRef(a, .work, held.id),
                .execution_revision = held.execution_revision,
                .control_revision = held.control_revision,
            },
            .level = .guest_cut,
        } },
    });
    try std.testing.expectEqual(.rejected, reply.disposition);
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const refused = (try service.workspaceWork(a, held.task, held.id)).value;
    try std.testing.expect(!refused.cut.?.cancel);
    try std.testing.expectEqualDeep(rows, try namespace.store.certifications(a, kind));
    try waitForWork(&service, refused);
    _ = try service.workspaceControl(
        a,
        "advance",
        held.task,
        held.id,
        refused.execution_revision,
        refused.control_revision,
        .advance,
    );
    const queued = (try service.workspaceWork(a, held.task, held.id)).value;
    try std.testing.expectEqual(.queued, queued.schedule);
    try std.testing.expectEqual(held.execution_revision + 1, queued.execution_revision);
    try std.testing.expectEqual(0, (try namespace.store.certifications(a, kind)).len);
    try certification.request_stage.requireParked(a, &namespace.store, held.task);
    try service.validateWorkspace(a, held.task);
    hold_comparisons = 0;
    observeComparison(service.certifier.?);
    service.certifier.?.probe.verdict = trackComparison;
    try pumpWork(&service, a, queued);
    try std.testing.expect(!contracts.eql(previous, compared_key.?));
    const completed = (try service.workspaceWork(a, held.task, held.id)).value;
    try std.testing.expectEqual(1, hold_comparisons);
    try std.testing.expect(completed.cancellation_applied);
    try std.testing.expectEqual(.requested, completed.outcome_kind);
    try std.testing.expectEqual(0, (try namespace.store.certifications(a, kind)).len);
}

test "native_certification. abandoning a refused cancellation retires its held request" {
    try abandonedStage(error.Busy);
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

test "native_certification. one digest for boot and residual preserves the original windows" {
    try reciprocalFork(false, true, true, false);
    try reciprocalFork(false, false, false, true);
}

test "native_certification. reciprocal zero subjects retain distinct fixed uses and overlap" {
    try reciprocalFork(true, false, false, false);
    try reciprocalFork(true, true, false, true);
}

fn checkedActivation(zero: bool, from_work: bool, pending: bool, agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("checked-activation");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const work: [32]u8 = @splat(if (zero) 0 else 17);
    var job = forkJob(task, 3, from_work);
    if (from_work) job.work = work;
    const pair = job.pair.toPair();
    var checked = certification.Exposure{ .task = task, .pair = job.pair, .uses = 1 };
    var active = checked;
    const child = if (from_work) &active else &checked;
    child.has_work = 1;
    child.work = work;
    active.first = job.revision;
    active.last = job.revision;
    active.unchecked = 1;
    active.suspect = @intFromBool(!pending);
    var window = certification.ExposureWindow{ .fixed = .{} };
    if (pending) try retainForkJob(owner, &window, job);
    try writeTaggedFork(owner, active, if (pending) window else null);
    try writeTaggedFork(owner, checked, null);
    try owner.activateController(task, work, work);
    const target = certification.Subject{ .task = task, .work = if (from_work) null else work };
    const receiver = (try owner.exposure(target, pair)).?;
    try std.testing.expectEqual(2, receiver.uses);
    try std.testing.expectEqual(1, receiver.unchecked);
    try std.testing.expectEqual(active.suspect, receiver.suspect);
    try std.testing.expectEqual(@intFromBool(!pending), receiver.inherited);
    try std.testing.expectEqual(1, (try owner.exposure(job.subject(), pair)).?.uses);
    if (pending) {
        try std.testing.expect(try replayOn(owner, target, job));
        try owner.releaseExposure(job, agree);
    }
    const left = (try owner.exposure(.{ .task = task }, pair)).?;
    const right = (try owner.exposure(.{ .task = task, .work = work }, pair)).?;
    const count: u64 = @intFromBool(!pending or !agree);
    try std.testing.expectEqual(count, left.unchecked);
    try std.testing.expectEqual(count, right.unchecked);
    const common = (try certification.Owner.project(&owner.namespace.store, right, null)).shared;
    try std.testing.expectEqual(count, common);
}

test "native_certification. a checked boot receives pending root coverage" {
    try checkedActivation(false, false, true, true);
    try checkedActivation(true, false, false, false);
}

test "native_certification. a checked root contributes no uses back to the boot" {
    try checkedActivation(false, true, false, true);
    try checkedActivation(true, true, true, false);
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

test "native_certification. work preserves a resident residual reservation before retention" {
    try residentPublication(false, false);
}

test "native_certification. work preserves a resident boot reservation before retention" {
    try residentPublication(true, false);
}

test "native_certification. work supersedes its own resident reservation across services" {
    try residentPublication(false, true);
}

const AliasHolder = enum { resident, residual, marker, related, unrelated };

fn reserveAlias(holder: AliasHolder) !void {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("alias-holder"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    owner.frozen = owner.now();
    const task = try submit(&service, a, "alias", text("alias"));
    const subject = certification.Subject{ .task = task, .work = @splat(0) };
    const pair = any_pair;
    const estimate = std.time.ns_per_ms;
    try std.testing.expectEqual(null, try owner.adaptive(subject, pair, estimate, owner.now()));
    const chosen = (try reselect(owner, subject, pair, estimate)) orelse return error.NoSelection;
    const certifier = owner.certifier();
    if (holder != .resident) certifier.release.?(certifier.context, chosen);
    const store = &namespace.store;
    try store.begin();
    defer store.rollback();
    if (holder == .related or holder == .unrelated)
        return arrivingSelection(owner, subject, chosen, holder == .related);
    if (holder == .marker) {
        const id = subject.task ++ subject.work.? ++ [1]u8{2};
        try store.putCertification(@backingInt(certification.Kind.request_stage), &id, &.{});
        try namespace.commit("test.empty-stage");
        const next = (try reselect(owner, subject, pair, estimate)) orelse
            return error.SelectionStranded;
        try std.testing.expect(!contracts.eql(chosen, next));
        try std.testing.expectEqual(
            next,
            (try owner.ledger(subject.task)).outstanding,
        );
        return;
    }
    if (holder == .residual) try retainAlias(owner, subject, chosen, pair);
    const source = service.roots.source();
    if (holder == .resident) {
        try owner.settlePublication(.of(subject, .boot), 1, null, source, null);
    } else try owner.settle(subject, 1, null, source, null);
    try std.testing.expectEqual(chosen, (try owner.ledger(subject.task)).outstanding);
    try std.testing.expectEqual(estimate, (try owner.ledger(subject.task)).reserved);
    try std.testing.expectEqual(chosen, (try owner.selection(subject.task)).?.key);
    try owner.retireAttempt(subject, chosen);
    try std.testing.expectEqual(chosen, (try owner.selection(subject.task)).?.key);
    if (holder == .resident) {
        certifier.release.?(certifier.context, chosen);
    } else {
        const T = native.testing.state.ControllerResidual;
        const id = subject.work.?;
        const raw = (try store.recordBytes(a, "controller_residual", id, subject.task)).?;
        defer a.free(raw);
        var held = try contracts.decodeOwned(T, a, raw);
        defer held.deinit();
        held.value.outer_operation = null;
        try store.putTurnRecord(T, "controller_residual", id, subject.task, held.value);
    }
    try owner.retireAttempt(subject, chosen);
    try std.testing.expectEqual(null, try owner.selection(subject.task));
}

fn arrivingSelection(
    owner: *certification.Owner,
    subject: certification.Subject,
    key: certification.Id,
    related: bool,
) !void {
    const store = &owner.namespace.store;
    const task = subject.task;
    const work = subject.work.?;
    try retainAlias(owner, subject, key, any_pair);
    const T = native.testing.state.ControllerResidual;
    const raw = (try store.recordBytes(owner.allocator, "controller_residual", work, task)).?;
    defer owner.allocator.free(raw);
    var held = try contracts.decodeOwned(T, owner.allocator, raw);
    defer held.deinit();
    held.value.outer_operation = null;
    held.value.schedule = .parked;
    held.value.blocker = .certification_deferred;
    try store.putTurnRecord(T, "controller_residual", work, task, held.value);
    var arriving_key = key;
    if (!related) arriving_key.sequence += 1;
    const publisher = certification.request_stage.Publisher.of(subject, .residual);
    try certification.request_stage.importParked(owner.allocator, store, task, &.{
        .{ .child = publisher.child, .key = arriving_key },
    });
    try store.putCertification(
        @backingInt(certification.Kind.adaptive_arrival),
        &task,
        std.mem.asBytes(&key),
    );
    try owner.reconcileRemoteWork(subject, .{
        .observed_at = 3,
        .execution_revision = 5,
        .control_revision = 7,
        .outcome = .completed,
        .cleanup_complete = true,
        .cancellation = null,
        .observed_attempt = .none,
    });
    try std.testing.expectEqual(related, (try owner.selection(task)) != null);
    try certification.request_stage.discardStaged(owner.namespace, owner, publisher);
    try std.testing.expectEqual(null, try owner.selection(task));
}

test "native_certification. only a matching residual marker retains an arriving selection" {
    try reserveAlias(.related);
    try reserveAlias(.unrelated);
}

test "native_certification. E5 C2 residual marker keeps post-terminal and drops decided hold" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("e5-c2-res"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    owner.frozen = owner.now();
    const task = try submit(&service, a, "e5-c2", text("e5-c2"));
    const subject: certification.Subject = .{ .task = task, .work = @splat(0) };
    const estimate = std.time.ns_per_ms;
    try std.testing.expectEqual(null, try owner.adaptive(subject, any_pair, estimate, owner.now()));
    const key = (try reselect(owner, subject, any_pair, estimate)) orelse return error.NoSelection;
    owner.certifier().release.?(owner.certifier().context, key);
    const store = &ns.store;
    try store.begin();
    defer store.rollback();
    try retainAlias(owner, subject, key, any_pair);
    const T = native.testing.state.ControllerResidual;
    const raw = (try store.recordBytes(a, "controller_residual", subject.work.?, task)).?;
    defer a.free(raw);
    var held = try contracts.decodeOwned(T, a, raw);
    defer held.deinit();
    held.value.outer_operation = null;
    held.value.schedule = .parked;
    held.value.blocker = .certification_deferred;
    try store.putTurnRecord(T, "controller_residual", subject.work.?, task, held.value);
    const publisher = certification.request_stage.Publisher.of(subject, .residual);
    try certification.request_stage.importParked(a, store, task, &.{
        .{ .child = publisher.child, .key = key },
    });
    const arrival = @backingInt(certification.Kind.adaptive_arrival);
    try store.putCertification(arrival, &task, std.mem.asBytes(&key));
    var root = try store.decodedTask(a, task);
    defer root.deinit();
    var done = root.value;
    const prev = done.revision;
    done.revision += 1;
    done.outcome_kind = .completed;
    try store.putTask(done, prev);
    try owner.pruneSelection(task);
    try std.testing.expect(contracts.eql((try owner.selection(task)).?.key, key));
    held.value.blocker = .certification_incomplete;
    try store.putTurnRecord(T, "controller_residual", subject.work.?, task, held.value);
    try owner.pruneSelection(task);
    try std.testing.expectEqual(null, try owner.selection(task));
    try ns.commit("test.e5-c2");
}

fn retainAlias(
    owner: *certification.Owner,
    subject: certification.Subject,
    key: certification.Key,
    pair: certification.Pair,
) !void {
    const T = native.testing.state.ControllerResidual;
    const store = &owner.namespace.store;
    const ref = try store.putObject("retained");
    var evidence = "sample".*;
    const row = T{
        .id = subject.work.?,
        .task = subject.task,
        .controller = @splat(1),
        .succession = @splat(2),
        .initial_checkpoint = ref,
        .checkpoint = ref,
        .outcome = ref,
        .outcome_kind = .requested,
        .current_occurrence = @splat(3),
        .execution_revision = 4,
        .outer_operation = .{
            .capsule = ref,
            .control = ref,
            .dependencies = .{ .items = &.{} },
            .guest_quantum = 1,
            .attempt = try owner.retain(.{ .key = key, .pair = pair, .record = &evidence }),
        },
    };
    try store.createRecord(T, "controller_residual", row.id, row.task, row);
}

test "native_certification. a boot cannot retire a resident work reservation" {
    try reserveAlias(.resident);
}

test "native_certification. starting work preserves a suspended residual reservation" {
    try reserveAlias(.residual);
}

test "native_certification. an empty boot marker cannot strand a local selection" {
    try reserveAlias(.marker);
}

fn failProbationVerdict(_: *Store, transition: []const u8) anyerror!void {
    if (std.mem.eql(u8, transition, "certification.verdict")) return error.InjectedFault;
}

fn probationRollbackBalance(point: enum { start, finish }) !void {
    var held: VerifierFixture = undefined;
    try held.init("probation-balance");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    owner.frozen = std.time.ns_per_s;
    const task = try submit(service, std.testing.allocator, "balance", text("balance"));
    const job = try onlyJob(owner);
    try std.testing.expectEqual(task, job.task);
    try std.testing.expectEqual(.probation, job.obligation);
    try std.testing.expectEqual(.pending, job.phase);
    const subject = job.subject();
    const pair = job.pair.toPair();
    const before = try owner.pairState(pair);
    const estimate = std.time.ns_per_s;
    try std.testing.expectEqual(null, try owner.adaptive(subject, pair, estimate, owner.now()));
    owner.frozen = owner.now() + std.time.ns_per_ms;
    try std.testing.expectEqual(null, try owner.adaptive(subject, pair, estimate, owner.now()));
    const live = try owner.ledger(task);
    try std.testing.expectEqual(100_000, live.earned);
    try std.testing.expectEqual(2, live.opportunities);
    var expected = job;
    switch (point) {
        .start => {
            owner.probe.crash = .start;
            defer owner.probe.crash = null;
            try std.testing.expectError(error.Crash, service.certify());
        },
        .finish => {
            held.namespace.store.observe_transition = failProbationVerdict;
            defer held.namespace.store.observe_transition = null;
            try std.testing.expectError(error.InjectedFault, service.certify());
            expected.phase = .running;
            expected.epoch = owner.epoch;
            expected.runs = 1;
            expected.charged = job.estimate;
        },
    }
    try std.testing.expect(!held.namespace.store.transaction);
    try std.testing.expectEqual(expected, try onlyJob(owner));
    try std.testing.expectEqual(before, try owner.pairState(pair));
    try std.testing.expect(try hasEvidence(owner, job.key));
    const after = try owner.ledger(task);
    try std.testing.expectEqual(100_000, after.earned);
    try std.testing.expectEqual(live, after);
    try std.testing.expect(try service.certify());
    try std.testing.expectEqual(null, try jobRow(owner, job.key));
    try std.testing.expectEqual(before.agreements + 1, (try owner.pairState(pair)).agreements);
    owner.frozen = owner.now() + std.time.ns_per_ms;
    try std.testing.expectEqual(null, try owner.adaptive(subject, pair, estimate, owner.now()));
    const resumed = try owner.ledger(task);
    try std.testing.expectEqual(200_000, resumed.earned);
    try std.testing.expectEqual(3, resumed.opportunities);
}

test "native_certification. probation start rollback preserves live adaptive credit" {
    try probationRollbackBalance(.start);
}

test "native_certification. probation finish rollback preserves live adaptive credit" {
    try probationRollbackBalance(.finish);
}

const CloseFailure = enum { none, reserve, settlement };

const CloseAllocators = struct {
    service: std.testing.FailingAllocator = .init(std.testing.allocator, .{}),
    storage: std.testing.FailingAllocator = .init(std.testing.allocator, .{}),

    threadlocal var pending: *CloseAllocators = undefined;

    fn exhaust(a: *std.testing.FailingAllocator) void {
        a.has_induced_failure = false;
        a.fail_index = a.alloc_index;
    }

    fn restore(self: *CloseAllocators) void {
        self.service.fail_index = std.math.maxInt(usize);
        self.storage.fail_index = std.math.maxInt(usize);
    }

    fn select(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
        if (!std.mem.eql(u8, transition, "certification.selection")) return;
        exhaust(&pending.service);
        exhaust(&pending.storage);
    }

    fn hold(
        self: *CloseAllocators,
        service: *OwnerService,
        owned: *Owned,
        scratch: std.mem.Allocator,
    ) !certification.Key {
        const owner = service.certifier.?;
        const namespace = service.namespace;
        const started = try warmAdaptiveWork(service, owned, scratch);
        for (0..32) |_| {
            owner.frozen = owner.now() + 1000 * slice_charge;
            const work = try s6cWork(service, scratch, started);
            try std.testing.expectEqual(0, namespace.refusals.entries.capacity);
            pending = self;
            namespace.store.observe_transition = select;
            const result = s6cPumpQuantum(service, scratch, work, 1);
            namespace.store.observe_transition = null;
            self.restore();
            if (!self.service.has_induced_failure) {
                try result;
                const held = try s6cWork(service, scratch, started);
                try std.testing.expect(!held.terminal());
                if (held.outer_operation != null)
                    try s6cPumpQuantum(service, scratch, held, 1048576);
                _ = try drain(service);
                continue;
            }
            try std.testing.expectError(error.OutOfMemory, result);
            try std.testing.expect(self.storage.has_induced_failure);
            try std.testing.expect(!namespace.store.fenced);
            const chosen = try owner.selection(started.task) orelse return error.MissingSelection;
            try std.testing.expectEqual(started.work, chosen.work);
            const key = chosen.key;
            const active = service.residents.active orelse return error.MissingResident;
            try std.testing.expect(active.turn == null and active.root_control == null);
            try std.testing.expectEqual(key, active.driver.work.custodyKey().?);
            try std.testing.expect(namespace.custody.contains(key));
            try std.testing.expectEqual(0, namespace.refusals.count);
            return key;
        }
        return error.NoAdaptiveSelection;
    }
};

fn retainCloseRecheck(service: *OwnerService, scratch: std.mem.Allocator) !void {
    const a = service.allocator;
    const active = service.residents.active.?;
    const work = try s6cWork(service, scratch, .{
        .task = active.task,
        .work = active.subject.work,
    });
    var program = try service.workspaceProgram(scratch, work.task, work.program);
    defer program.deinit();
    try service.rechecks.jobs.ensureUnusedCapacity(a, 1);
    const executable = try service.prepareStoredProgram(scratch, program.value.description.image);
    errdefer expectCleanup(service.recordingHost().releasePrepared(executable.prepared));
    const initial = try service.namespace.store.object(a, work.input, null);
    errdefer a.free(initial);
    service.rechecks.jobs.appendAssumeCapacity(.{
        .key = work.id,
        .prepared = executable.prepared,
        .producer = executable.producer,
        .restore = false,
        .initial = initial,
        .control = try contracts.encodeOwned(horos.data.invocation.Control, a, .none),
        .quantum = 256,
        .guest_work = work.guest_work,
        .checkpoint = work.checkpoint,
        .outcome = work.outcome,
    });
}

fn closeAfterSelection(supplied: bool, retain_job: bool, failure: CloseFailure) !void {
    var allocators: CloseAllocators = .{};
    var owned: Owned = undefined;
    try owned.init(allocators.service.allocator());
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var namespace = try native.Namespace.open(
        allocators.storage.allocator(),
        std.testing.io,
        owned.path,
    );
    defer expectCleanup(namespace.close());
    var service = if (supplied)
        try owned.service(&namespace)
    else
        try owned.serviceRoots(&namespace, null);
    const key = setup: {
        errdefer expectCleanup(service.close(scratch));
        try std.testing.expectEqual(!supplied, service.owns_roots);
        const held = try allocators.hold(&service, &owned, scratch);
        if (retain_job) try retainCloseRecheck(&service, scratch);
        try std.testing.expectEqual(1, namespace.fences.borrowers.count());
        break :setup held;
    };
    KeyEvents.start();
    defer KeyEvents.stop();
    if (failure != .none) {
        const fault = if (failure == .reserve) &allocators.storage else &allocators.service;
        CloseAllocators.exhaust(fault);
        const result = service.close(scratch);
        allocators.restore();
        try std.testing.expectError(error.OutOfMemory, result);
        try std.testing.expect(fault.has_induced_failure);
        try std.testing.expect(namespace.store.fenced);
        if (failure == .reserve) {
            try std.testing.expectEqual(0, KeyEvents.entries.items.len);
            try std.testing.expectEqual(1, namespace.fences.borrowers.count());
            try std.testing.expect(service.certifier != null);
        } else {
            try KeyEvents.expect(&.{.surrender});
            try std.testing.expectEqual(0, namespace.fences.borrowers.count());
            if (service.certifier != null) return error.RetainedReleasedCertifier;
            try std.testing.expectEqual(0, service.rechecks.jobs.capacity);
            try std.testing.expectEqual(0, service.rechecks.jobs.items.len);
        }
    }
    try service.close(scratch);
    try KeyEvents.expect(&.{.surrender});
    try std.testing.expectEqual(key, KeyEvents.entries.items[0].key);
    try std.testing.expectEqual(0, namespace.fences.borrowers.count());
    try std.testing.expectEqual(0, namespace.refusals.count);
    try std.testing.expect(namespace.refusals.owners == null);
    try std.testing.expect(!namespace.custody.contains(key));
    try std.testing.expectEqual(failure != .none, namespace.store.fenced);
}

test "native_selected. close retries after surrender fails before or during settlement" {
    try closeAfterSelection(true, false, .none);
    try closeAfterSelection(false, true, .reserve);
    try closeAfterSelection(true, true, .settlement);
    try closeAfterSelection(false, false, .settlement);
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

fn successionWithWork(
    owner: *certification.Owner,
    task: [16]u8,
    id: u8,
    phase: @FieldType(native.testing.state.ControllerSuccession, "phase"),
    epoch: ?u64,
    admission: ?u64,
    converter: ?[32]u8,
    snapshot: ?native.workspace.Work,
) !void {
    const State = native.testing.state;
    const store = &owner.namespace.store;
    const ref = try store.putObject("succession");
    const change: State.ControllerSuccession = .{
        .id = @splat(id),
        .task = task,
        .command = ref,
        .predecessor = @splat(3),
        .handoff = @splat(8),
        .checkpoint = ref,
        .outcome = ref,
        .event_cut = 1,
        .next_message = 1,
        .policy = ref,
        .phase = phase,
        .conversion_work = converter,
        .view_works = if (snapshot) |work|
            .{ .items = &.{.{ .work = work, .occurrence = null }} }
        else
            .{ .items = &.{} },
        .operator_admission = if (admission) |revision| .{
            .revision = revision,
            .event = 2,
            .occurrence = .{
                .id = @splat(8),
                .task = task,
                .request = @splat(4),
                .request_object = ref,
            },
        } else null,
        .boot = if (phase == .activated or phase == .ready)
            .{ .checkpoint = ref, .outcome = ref }
        else
            null,
        .activated_epoch = epoch,
        .activation_event = if (epoch) |e| e * 10 else null,
        .residual = if (epoch) |e| @splat(@intCast(e + 4)) else null,
    };
    try store.createRecord(
        State.ControllerSuccession,
        "controller_succession",
        change.id,
        task,
        change,
    );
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

pub fn seedSharedTransfer(owner: *certification.Owner, task: [16]u8) !certification.Job {
    var job = forkPublication(task, null);
    for ([_]u8{ 1, 3, 4, 5, 6, 2, 7 }) |index| {
        if (index == 2) try owner.activateController(task, @splat(0), @splat(0));
        job.pair.code = @splat(index);
        for ([_]bool{ false, true }) |child| {
            if (index != 2 and index != 7 and child != (index == 6)) continue;
            job.has_work = @intFromBool(child);
            job.key.issuer = 91 + job.has_work;
            const revisions: []const u64 = if (index < 5) &.{ 1, 2 } else &.{4};
            for (revisions) |revision| {
                job.revision = revision;
                job.key.sequence = 10 * @as(u64, index) + revision;
                try publishForkJob(owner, job);
                if (index < 4) try owner.releaseExposure(job, false);
            }
            if (index == 1) {
                const pair = job.pair.toPair();
                var checked = (try owner.exposure(job.subject(), pair)).?;
                checked.uses += 1;
                try owner.putExposure(job.subject(), pair, checked);
            }
        }
    }
    return job;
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

test "native_certification. distinct activated boots keep both copied publications" {
    var held: VerifierFixture = undefined;
    try held.init("distinct-boots");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "boots", text("boots"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    const first = forkJob(task, 4, true);
    var second = first;
    second.work = @splat(2);
    second.key.sequence += 1;
    const pair = first.pair.toPair();
    const root: certification.Subject = .{ .task = task };
    const residual: certification.Subject = .{ .task = task, .work = @splat(3) };
    try store.begin();
    defer store.rollback();
    try publishForkJob(owner, first);
    try owner.activateController(task, @splat(1), first.work);
    try publishForkJob(owner, second);
    try owner.activateController(task, residual.work.?, second.work);
    try std.testing.expectEqual(2, (try owner.exposure(root, pair)).?.unchecked);
    for ([_]certification.Subject{ first.subject(), residual, second.subject() }) |subject| {
        try expectShared(owner, subject, pair, 1);
        try std.testing.expectEqual(1, (try owner.exposure(subject, pair)).?.unchecked);
    }
    try owner.releaseExposure(second, false);
    try owner.releaseExposure(first, true);
    try held.namespace.commit("test.distinct-boots");
    try reopenCoverage(owner);
    try std.testing.expectEqual(1, (try owner.exposure(root, pair)).?.unchecked);
    try expectShared(owner, first.subject(), pair, 0);
    try expectShared(owner, residual, pair, 0);
    try expectShared(owner, second.subject(), pair, 1);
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

const KeyedBootHistory = enum { current, shorter };

fn keyedBoot(agree: bool, release_first: bool, inspect: bool, history: KeyedBootHistory) !void {
    var held: VerifierFixture = undefined;
    try held.init("keyed-boot");
    defer held.deinit();
    const service = &held.service;
    const task = try submit(service, std.testing.allocator, "keyed", text("keyed"));
    const owner = service.certifier.?;
    const store = &held.namespace.store;
    const first = try onlyJob(owner);
    const pair = first.pair.toPair();
    const source = service.roots.source();
    const boot: certification.Subject = .{ .task = task, .work = @splat(2) };
    const key = try owner.lease();
    try std.testing.expectEqual(first.key.origin, key.origin);
    const record = try armedRecord(held.fixture.arena.allocator(), owner, source, key);
    try store.begin();
    defer store.rollback();
    if (release_first) try owner.releaseExposure(first, agree);
    try owner.settlePublication(.of(boot, .boot), 9, .{
        .pair = pair,
        .attempt = .{ .key = key, .pair = pair, .record = record },
    }, source, null);
    const pending = (try queuedJob(owner, key)).?;
    try owner.activateController(task, @splat(5), boot.work.?);
    try successionWithWork(owner, task, 2, .activated, 1, null, null, null);
    try rootAt(owner, task, 1, 4);
    if (!release_first) try owner.releaseExposure(first, agree);
    try owner.releaseExposure(pending, false);
    try zeroWorkAt(owner, task, if (history == .shorter) 8 else 9);
    try held.namespace.commit("test.keyed-boot");
    const root = (try owner.exposure(.{ .task = task }, pair)).?;
    try std.testing.expectEqual(if (agree) @as(u64, 1) else 2, root.unchecked);
    if (inspect) try expectShared(owner, boot, pair, 1);
    try reopenCoverage(owner);
    try expectShared(owner, boot, pair, 1);
    try std.testing.expect(try owner.exposure(.{ .task = task, .work = @splat(0) }, pair) == null);
    try store.begin();
    try owner.importFence(pair, .{ .issuer = 7, .sequence = 2 });
    try std.testing.expect(try owner.suspected(boot));
    try std.testing.expect(!try owner.suspected(.{ .task = task, .work = @splat(0) }));
}

test "native_certification. an incomplete boot stays separate from a later workspace" {
    try keyedBoot(true, true, true, .current);
    try keyedBoot(false, false, false, .current);
}

test "native_certification. a copied boot stays separate from a shorter workspace" {
    try keyedBoot(true, false, true, .shorter);
    try keyedBoot(false, true, false, .shorter);
}

fn abandonedResidual(stop: bool, newer: bool, id: u8) !void {
    var held: VerifierFixture = undefined;
    try held.init("abandoned-residual");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "retry", text("retry"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    const a = held.fixture.arena.allocator();
    try store.begin();
    defer store.rollback();
    try owner.adoptHold(task);
    try recordForkAt(owner, task, 1, 4, .{ .id = id, .change = id });
    const stale = task ++ @as([32]u8, @splat(id)) ++ [1]u8{3};
    const start = task ++ @as([32]u8, @splat(4));
    const address = start ++ [1]u8{1};
    const initial = &address;
    const kind = @backingInt(certification.Kind.request_stage);
    const body = try savedRequest(a, task, id, if (newer) 3 else 2);
    try store.database.run("INSERT INTO certification VALUES(?,?,?)", &.{
        .{ .integer = kind }, .{ .blob = &stale }, .{ .blob = body },
    });
    try store.putCertification(kind, initial, try savedRequest(a, task, 4, 0));
    try held.namespace.commit("test.abandoned-residual");
    if (stop) try store.begin();
    const stages = certification.request_stage;
    try stages.retireStopped(owner, task, if (stop) .stop else .recovery);
    try std.testing.expectEqual(null, try store.certification(a, kind, initial));
    try std.testing.expectEqualSlices(u8, body, (try store.certification(a, kind, &stale)).?);
    try std.testing.expectEqual(.residual, (try stages.publisherOf(&stale)).roleOf());
    if (stop) {
        store.rollback();
        try std.testing.expect(try store.certification(a, kind, initial) != null);
    }
    try stages.retireStopped(owner, task, .recovery);
    try std.testing.expectEqual(null, try store.certification(a, kind, initial));
}

fn savedRequest(a: std.mem.Allocator, task: [16]u8, work: u8, revision: u64) ![]const u8 {
    return contracts.encodeOwned(certification.RequestStage, a, .{
        .task = task,
        .work = @splat(work),
        .revision = revision,
        .control = @splat(5),
        .control_revision = if (revision == 0) null else 1,
        .image = @splat(3),
        .checkpoint = .{ .bytes = "checkpoint" },
        .outcome = .{ .bytes = "outcome" },
        .trace = null,
        .outer = null,
        .guest_work = 1,
        .segment = null,
        .pair = forkJob(task, 1, true).pair,
        .key = null,
        .record = .{ .bytes = "" },
    });
}

test "native_certification. start retirement preserves a superseded residual stage" {
    try abandonedResidual(false, true, 2);
    try abandonedResidual(true, false, 3);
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

fn settledActivation(inherited: u64, still_pending: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("settled-activation");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 1, 4);
    try recordForkAt(owner, task, 3, 3, .{});
    const child: certification.Subject = .{ .task = task, .work = @splat(0) };
    const job = forkJob(task, 3, false);
    const pair = job.pair.toPair();
    for (1..4) |revision| {
        const item = forkJob(task, revision, false);
        try publishForkJob(owner, item);
        if (revision <= inherited) try owner.releaseExposure(item, false);
    }
    try owner.activateController(task, child.work.?, @splat(1));
    try std.testing.expectEqual(inherited, (try owner.exposure(child, pair)).?.inherited);
    for (1..4) |revision| {
        if (revision <= inherited or (still_pending and revision == 3)) continue;
        try owner.releaseExposure(forkJob(task, revision, false), false);
    }
    try held.namespace.commit("test.settled-activation");
    if (inspect) try expectShared(owner, child, pair, 3);
    try reopenCoverage(owner);
    try expectShared(owner, child, pair, 3);
    if (still_pending) {
        try store.begin();
        try owner.releaseExposure(job, false);
        try held.namespace.commit("test.late-comparison");
        try expectShared(owner, child, pair, 3);
    }
    try std.testing.expectEqual(3, (try owner.exposure(child, pair)).?.shared);
}

test "native_certification. incomplete residual comparisons remain shared after settling" {
    try settledActivation(2, true, true);
    try settledActivation(2, false, true);
}

test "native_certification. a residual can inherit only pending comparisons" {
    try settledActivation(0, false, false);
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

test "native_certification. retention checks suspended residual dependencies" {
    try auditSuspension(.residual, false, 1);
}

test "native_certification. retention checks suspended workspace and guard dependencies" {
    try auditSuspension(.work, true, 1);
    try auditSuspension(.guard, false, 1);
}

fn saveStatusTurn(
    held: *VerifierFixture,
    task: [16]u8,
    comptime site: SuspensionSite,
) !void {
    const State = native.testing.state;
    const kind = switch (site) {
        .root => "root_operation",
        .residual => "controller_residual",
        .work, .guard => "workspace_work",
    };
    const id: [32]u8 = if (site == .root) State.controllerExecutionIdentity(task) else @splat(0);
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    const a = held.fixture.arena.allocator();
    try store.begin();
    defer store.rollback();
    const pending: State.OuterOperation = .{
        .capsule = try store.putObject("capsule"),
        .control = try store.putObject("control"),
        .dependencies = .{ .items = &.{} },
        .guest_quantum = 256,
    };
    var saved = try store.decodedTask(a, task);
    defer saved.deinit();
    var value = saved.value;
    switch (site) {
        .root => {
            value.revision += 1;
            value.blocker = .publication_refused;
            try store.putTask(value, saved.value.revision);
            try store.createRecord(State.RootOperation, kind, id, task, .{
                .id = id,
                .task = task,
                .execution_revision = value.execution_revision,
                .pending = pending,
                .cut = .{
                    .premises = @splat(7),
                    .executable = value.runtime_identity,
                    .class = .transient,
                    .refusals = 3,
                    .@"error" = .of("Busy"),
                    .at = .{ .capsule = pending.capsule, .revision = 1 },
                },
            });
        },
        .residual => try store.createRecord(State.ControllerResidual, kind, id, task, .{
            .id = id,
            .task = task,
            .controller = @splat(9),
            .succession = @splat(1),
            .initial_checkpoint = value.checkpoint,
            .checkpoint = value.checkpoint,
            .outcome = value.outcome,
            .outcome_kind = value.outcome_kind,
            .current_occurrence = null,
            .execution_revision = 1,
            .cancellation_applied = true,
            .outer_operation = pending,
        }),
        .work, .guard => try saveSuspension(site, kind, owner, task, id, pending),
    }
    try held.namespace.commit("test.status-turn");
}

fn retryStatusCancel(
    a: std.mem.Allocator,
    client: *native.client.Client(Types),
    task: [16]u8,
) !void {
    var params = native.json.object();
    const hex = std.fmt.bytesToHex(task, .lower);
    try native.json.put(a, &params, "task_id", native.json.string(&hex));
    try native.json.put(a, &params, "client_operation_id", native.json.string("stop"));
    try native.json.put(a, &params, "reason", native.json.string("retire"));
    const first = try client.call(a, .@"task.cancel", params);
    const retry = try client.call(a, .@"task.cancel", params);
    try std.testing.expect(!first.object.get("replayed").?.bool);
    try std.testing.expect(retry.object.get("replayed").?.bool);
    for ([_][]const u8{ "receipt_id", "revision" }) |field|
        try std.testing.expectEqualStrings(
            first.object.get(field).?.string,
            retry.object.get(field).?.string,
        );
    try std.testing.expectEqualStrings("retire", retry.object.get("cancellation").?.string);
    const blocker = retry.object.get("blocker").?.string;
    try std.testing.expectEqualStrings("incompatible_profile", blocker);
    try std.testing.expect(!retry.object.get("associated_work_disposed").?.bool);
    try std.testing.expectEqual(.idle, try client.service.pump(a));
}

fn statusSuspension(
    comptime site: SuspensionSite,
    result_first: bool,
    terminal: bool,
) !void {
    var held: VerifierFixture = undefined;
    try held.init("status-turn");
    defer held.deinit();
    const service = &held.service;
    const a = held.fixture.arena.allocator();
    const task = try submit(service, std.testing.allocator, "old", text("old"));
    if (terminal) try finish(service, std.testing.allocator, task);
    try service.park(a);
    try saveStatusTurn(&held, task, site);
    service.profile.runtime_identity = @splat(43);
    var client: native.client.Client(Types) = .{ .service = service };
    const hex = std.fmt.bytesToHex(task, .lower);
    var params = native.json.object();
    try native.json.put(a, &params, "task_id", native.json.string(&hex));
    service.profile.authority.disclosure = false;
    try std.testing.expectError(error.Denied, client.call(a, .@"task.status", params));
    service.profile.authority.disclosure = true;
    var saved = try service.task(a, task);
    defer saved.deinit();
    try std.testing.expectError(
        error.IncompatibleProfile,
        service.resumeTask(a, "resume", task, saved.value.revision),
    );
    if (terminal) try retryStatusCancel(a, &client, task);
    for ([_]bool{ result_first, !result_first }) |result| {
        const method: native.protocol.Method = if (result) .@"task.result" else .@"task.status";
        const residual = std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower);
        if (site == .residual and !result)
            try native.json.put(a, &params, "residual_id", native.json.string(&residual));
        const response = try client.call(a, method, params);
        const get = native.json.get;
        const disposed = get(response, "associated_work_disposed").?.bool;
        try std.testing.expectEqual(site == .root, disposed);
        if (result) try std.testing.expectEqual(terminal, get(response, "ready").?.bool);
        if (site == .root) {
            try std.testing.expectEqualStrings("blocked", get(response, "status").?.string);
            const refusal = get(response, "refusal") orelse return error.MissingRefusal;
            try std.testing.expectEqualStrings("Busy", get(refusal, "error").?.string);
            try std.testing.expectEqualStrings("transient", get(refusal, "class").?.string);
            try std.testing.expectEqualStrings("3", get(refusal, "count").?.string);
        }
        if (site == .residual and !result) {
            try std.testing.expectEqualStrings(&residual, get(response, "residual_id").?.string);
            try std.testing.expect(get(response, "recovery").? == .null);
            _ = params.object.swapRemove("residual_id");
        }
    }
    if (!terminal and (site == .work or site == .guard)) try retryStatusCancel(a, &client, task);
}

test "native_certification. status preserves a blocked root refusal" {
    try statusSuspension(.root, false, false);
}

test "native_certification. status and recovery read a selected residual" {
    try statusSuspension(.residual, false, false);
}

test "native_certification. status and cancellation preserve a guard" {
    try statusSuspension(.guard, false, false);
    try statusSuspension(.work, true, false);
}

test "native_certification. terminal cancellation checks a guard before retry" {
    try statusSuspension(.guard, true, true);
    try statusSuspension(.work, false, true);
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

fn embeddedEvent(page: bool, queued: bool, quantum: u64, after: u64) !void {
    var held: VerifierFixture = undefined;
    try held.init("embedded-guard");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const store = &held.namespace.store;
    var row = try embeddedWork(&held, .guard, queued, quantum);
    defer row.deinit();
    defer store.rollback();
    const work = row.value;
    const observed: native.workspace.WorkObservation = .{ .work = work, .occurrence = null };
    const snapshot = try contracts.encodeOwned(native.workspace.WorkObservation, a, observed);
    const frozen = try store.putObject(snapshot);
    var root = try store.decodedTask(a, work.task);
    defer root.deinit();
    var next = root.value;
    next.revision += 1;
    next.event_high += 1;
    try std.testing.expectEqual(work.event_watermark, next.event_high);
    const data = try std.fmt.allocPrint(a, "{{\"workspace_id\":\"{s}\"}}", .{
        std.fmt.bytesToHex(work.id, .lower),
    });
    const event: native.testing.state.Event = .{
        .task = work.task,
        .seq = next.event_high,
        .revision = next.revision,
        .kind = .workspace_progress,
        .data = .{ .bytes = data },
        .workspace_publications = .{ .items = &.{.{
            .work = work.id,
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
            .runtime = work.runtime,
            .checkpoint = work.checkpoint,
            .observation = frozen.digest,
            .control = .from(observed),
            .guard = work.guard,
        }} },
    };
    try store.putEvent(event);
    try store.putTask(next, root.value.revision);
    try held.namespace.commit("test.guard-publication");
    var client: native.client.Client(Types) = .{ .service = &held.service };
    const current = try client.events(a, work.task, after, 2);
    const items = current.object.get("events").?.array.items;
    try std.testing.expectEqual(2 - after, items.len);
    const last = items[items.len - 1].object;
    try std.testing.expectEqualStrings("workspace_progress", last.get("type").?.string);
    try std.testing.expectEqualStrings(data, try native.json.canonical(a, last.get("data").?));
    try std.testing.expectEqualStrings("2", current.object.get("next_after_seq").?.string);
    if (page) {
        const end = try client.events(a, work.task, next.event_high, 2);
        try std.testing.expectEqual(0, end.object.get("events").?.array.items.len);
        try std.testing.expect(!end.object.get("has_more").?.bool);
    }
    const encoded = try contracts.encodeOwned(native.testing.state.Event, a, event);
    const child = work.guard.?.reference_operation.?.dependencies.items[0];
    try store.begin();
    try checkEmbeddedEdges(&held, native.testing.digest(encoded), child.digest);
}

test "native_certification. retention reads a suspended outer inspection" {
    try embeddedValue(false, false, 1);
}

test "native_certification. retention reads a suspended semantic source" {
    try embeddedValue(true, true, 129);
}

test "native_certification. retention checks guarded event dependencies" {
    try embeddedEvent(false, true, 1, 0);
}

test "native_certification. event pages expose guarded progress" {
    try embeddedEvent(true, false, 129, 1);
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

fn saveBootStage(held: *VerifierFixture, task: [16]u8) ![]const u8 {
    const a = held.fixture.arena.allocator();
    const store = &held.namespace.store;
    const owner = held.service.certifier.?;
    const id: [32]u8 = @splat(0);
    const snapshot = (try held.service.workspaceWork(a, task, id)).value;
    try successionWithWork(owner, task, 0, .preparing, null, 1, @splat(8), snapshot);
    const Succession = native.testing.state.ControllerSuccession;
    const raw = (try store.recordBytes(a, "controller_succession", id, task)).?;
    var change = try contracts.decodeBorrowed(Succession, a, raw);
    defer change.deinit();
    const image = try store.putObject("boot image");
    const program = try native.workspace.custodyId(a, task, image.digest);
    try store.createRecord(native.workspace.Program, "workspace_program", program, task, .{
        .id = program,
        .task = task,
        .artifact = image,
        .description = .{
            .source = image,
            .source_kind = .source_records,
            .construction_contract = .{ .bytes = "stage" },
            .authoring_identity = @splat(3),
            .image = image,
            .input_schema = image,
            .result_schema = image,
            .failure_schema = image,
        },
    });
    change.value.successor = image.digest;
    try store.putRecord(Succession, "controller_succession", id, task, change.value);
    var parent = try store.decodedTask(a, task);
    defer parent.deinit();
    var root = parent.value;
    root.controller_succession = id;
    root.execution_revision = 2;
    root.revision += 1;
    root.schedule = .parked;
    root.blocker = .certification_incomplete;
    try store.putTask(root, parent.value.revision);
    const Stage = certification.RequestStage;
    const request = try savedRequest(a, task, 0, root.execution_revision);
    var saved = try contracts.decodeBorrowed(Stage, a, request);
    defer saved.deinit();
    saved.value.control = id;
    saved.value.control_revision = parent.value.revision;
    saved.value.image = image.digest;
    const body = try contracts.encodeOwned(Stage, a, saved.value);
    const boot = task ++ id ++ [1]u8{2};
    const kind = @backingInt(certification.Kind.request_stage);
    try store.putCertification(kind, &boot, body);
    return body;
}

fn cancelBootStage(comptime site: SuspensionSite, quantum: u64) !void {
    var held: VerifierFixture = undefined;
    try held.init("boot-stage");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const task = try submit(&held.service, std.testing.allocator, "boot", text("boot"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    const id: [32]u8 = @splat(0);
    try store.begin();
    defer store.rollback();
    try owner.adoptHold(task);
    const pending: native.testing.state.OuterOperation = .{
        .capsule = try store.putObject("capsule"),
        .control = try store.putObject("control"),
        .dependencies = .{ .items = &.{} },
        .guest_quantum = quantum,
    };
    try saveSuspension(site, "workspace_work", owner, task, id, pending);
    const body = try saveBootStage(&held, task);
    try held.namespace.commit("test.boot-stage");
    const work = (try store.recordBytes(a, "workspace_work", id, task)).?;
    const view = (try store.recordBytes(a, "controller_succession", id, task)).?;
    held.service.profile.runtime_identity = @splat(43);
    _ = try held.service.requestCancel(a, "stop", task, "stop");
    var after = try held.service.task(a, task);
    defer after.deinit();
    try std.testing.expectEqual(.incompatible_profile, after.value.blocker.?);
    try std.testing.expectEqual(.parked, after.value.schedule);
    try std.testing.expectEqualStrings("stop", after.value.cancellation.?.bytes);
    const stages = certification.request_stage;
    const subject: certification.Subject = .{ .task = task, .work = id };
    const boot = try stages.bytesFor(a, store, .of(subject, .boot));
    try std.testing.expectEqualSlices(u8, body, boot orelse return error.LostBootStage);
    try std.testing.expectEqual(null, try stages.bytes(a, store, subject));
    const kind = @backingInt(certification.Kind.request_stage);
    try std.testing.expectEqual(null, try store.certification(a, kind, &(task ++ id)));
    const retained = (try store.recordBytes(a, "workspace_work", id, task)).?;
    const saved = (try store.recordBytes(a, "controller_succession", id, task)).?;
    try std.testing.expectEqualSlices(u8, work, retained);
    try std.testing.expectEqualSlices(u8, view, saved);
}

test "native_certification. incompatible cancellation preserves a boot stage sharing a work id" {
    try cancelBootStage(.guard, 1);
    try cancelBootStage(.work, 1);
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

test "native_certification. E6 F4 task.resume and cancel clear stages and parkedBoot checks phase" {
    const parent = std.testing.allocator;
    var held: FairVerifier = undefined;
    try held.init("e6-f4", true);
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const service = &held.service;
    const owner = service.certifier.?;
    const task = try submit(service, parent, "e6-f4", @as(u32, 1));
    const boot_id: [32]u8 = @splat(0x5c);
    const key: certification.Key = .{ .origin = @splat(7), .issuer = 1, .sequence = 9 };
    const store = &held.namespace.store;
    {
        try store.begin();
        defer store.rollback();
        try putBootSuccession(owner, task, boot_id, .ready);
        var cur = try store.decodedTask(a, task);
        defer cur.deinit();
        var parked = cur.value;
        parked.revision += 1;
        parked.schedule = .parked;
        parked.blocker = .certification_deferred;
        try store.putTask(parked, cur.value.revision);
        try std.testing.expectError(
            error.InvalidArchive,
            certification.request_stage.importParked(a, store, task, &.{.{
                .child = .{ .work = boot_id, .role = .boot },
                .key = key,
            }}),
        );
        try putBootSuccession(owner, task, boot_id, .preparing);
        const root_stage = @backingInt(certification.Kind.request_stage);
        try store.putCertification(root_stage, &task, std.mem.asBytes(&key));
        const boot_addr = task ++ boot_id ++ [1]u8{2};
        try store.putCertification(root_stage, &boot_addr, std.mem.asBytes(&key));
        try held.namespace.commit("test.e6-f4-markers");
    }
    held.fixture.application.controller = .{
        .source = held.fixture.application.image,
        .descriptor = "",
    };
    const before = (try service.task(a, task)).value;
    _ = try service.resumeTask(a, "e6-f4-resume", task, before.revision);
    try std.testing.expectEqual(
        null,
        try certification.request_stage.stagedKey(a, store, .{ .task = task }),
    );
    const boot_pub: certification.request_stage.Publisher = .{
        .task = task,
        .child = .{ .work = boot_id, .role = .boot },
    };
    try std.testing.expectEqual(
        null,
        try certification.request_stage.stagedKey(a, store, boot_pub),
    );
    try std.testing.expectError(
        error.PrivateStageUnavailable,
        certification.request_stage.loadFor(a, store, boot_pub),
    );
    _ = try service.message(a, "e6-f4-msg", task, 7);
    try std.testing.expectEqual(
        null,
        try certification.request_stage.loadFor(a, store, boot_pub),
    );
}

test "native_certification. E6 F5 terminal root closes after putTask and prunes held work" {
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
    const task = (try service.submit(a, "e6-f5", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, true);
    const staged = try stageDeferredWork(&service, a, task, program);
    try std.testing.expect(try owner.selection(task) != null);
    const store = &ns.store;
    try store.begin();
    defer store.rollback();
    try owner.pruneSelection(task);
    try std.testing.expect(try owner.selection(task) != null);
    var cur = try store.decodedTask(a, task);
    defer cur.deinit();
    var done = cur.value;
    done.revision += 1;
    done.outcome_kind = .completed;
    done.schedule = .parked;
    try store.putTask(done, cur.value.revision);
    try certification.request_stage.retireStopped(owner, task, .terminal);
    try owner.close(task);
    try ns.commit("test.e6-f5-close");
    try std.testing.expectEqual(null, try owner.selection(task));
    const ledger = try owner.ledger(task);
    try std.testing.expect(ledger.closed != 0 and ledger.outstanding.empty());
    try std.testing.expectEqual(@as(u64, 0), ledger.reserved);
    _ = staged;
}

test "native_certification. E6 F7 selectAttempt preserves post-probation adaptive when slots full" {
    const a = std.testing.allocator;
    var held: VerifierFixture = undefined;
    try held.init("e6-f7-slots");
    defer held.deinit();
    const first = &held.service;
    try warm(first, a, certification.probation);
    _ = try drain(first);
    const owner = first.certifier.?;
    const task = try submit(first, a, "e6-f7", text("e6-f7"));
    const pair = try rewrittenPair(a, owner);
    const estimate = (try owner.pairState(pair)).estimate;
    const other: certification.Pair = .{
        .artifact = @splat(0x77),
        .compiler = pair.compiler,
        .code = pair.code,
    };
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    var pstate = try owner.pairState(other);
    pstate.compared_publications = certification.probation;
    pstate.estimate = estimate;
    try store.putCertification(
        @backingInt(certification.Kind.pair),
        std.mem.asBytes(&pstate.pair),
        std.mem.asBytes(&pstate),
    );
    var seed_idx: usize = 0;
    while (seed_idx < owner.programs.len) : (seed_idx += 1) {
        if (owner.programs[seed_idx] != null) continue;
        var art: [32]u8 = @splat(@intCast(seed_idx + 1));
        owner.programs[seed_idx] = .{
            .artifact = art,
            .image = first.roots.source().image,
            .prepared = first.roots.source().prepared,
            .owned = false,
        };
        _ = &art;
    }
    try held.namespace.commit("test.e6-f7-fill");
    const exec = first.execution(.{ .task = task }, 1);
    const certifier = exec.certified.certifier;
    owner.frozen = owner.now();
    try std.testing.expect(
        try certifier.select(certifier.context, .{ .task = task }, other, first.roots.source()) ==
            .skipped,
    );
    owner.frozen = owner.now() + 10 * @max(estimate, slice_charge);
    const selected =
        try certifier.select(certifier.context, .{ .task = task }, other, first.roots.source());
    try std.testing.expect(selected == .selected);
    certifier.release.?(certifier.context, selected.selected);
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

test "native_certification. E6 F10 takeSelection clears residual and boot own resident selection" {
    const a = std.testing.allocator;
    inline for ([_]certification.request_stage.Role{ .residual, .boot }) |role| {
        var held: VerifierFixture = undefined;
        try held.init(if (role == .residual) "e6-f10-res" else "e6-f10-boot");
        defer held.deinit();
        const first = &held.service;
        try warm(first, a, certification.probation);
        _ = try drain(first);
        const owner = first.certifier.?;
        const task = try submit(first, a, "e6-f10", text("e6-f10"));
        const subject: certification.Subject = .{ .task = task, .work = @splat(0) };
        const pair = try rewrittenPair(a, owner);
        const estimate = (try owner.pairState(pair)).estimate;
        const exec = first.executionFor(role, subject, 1);
        const certifier = exec.certified.certifier;
        const source = first.roots.source();
        owner.frozen = owner.now();
        try std.testing.expect(
            try certifier.select(certifier.context, subject, pair, source) == .skipped,
        );
        owner.frozen = owner.now() + 10 * @max(estimate, slice_charge);
        const selected = try certifier.select(certifier.context, subject, pair, source);
        try std.testing.expect(selected == .selected);
        const key = selected.selected;
        defer certifier.release.?(certifier.context, key);
        const store = &held.namespace.store;
        try store.begin();
        defer store.rollback();
        try owner.settlePublication(.of(subject, role), 1, null, source, null);
        try held.namespace.commit("test.e6-f10");
        try std.testing.expectEqual(null, try owner.selection(task));
        try std.testing.expect((try owner.ledger(task)).outstanding.empty());
    }
}

test "native_certification. E6 F11 oversized adaptive cursor settles incomplete" {
    var held: VerifierFixture = undefined;
    try held.init("e6-f11-cursor");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    try warm(service, std.testing.allocator, certification.probation);
    _ = try drain(service);
    const a = held.fixture.arena.allocator();
    const pair = try rewrittenPair(a, owner);
    const estimate = (try owner.pairState(pair)).estimate;
    owner.frozen = std.time.ns_per_s;
    try std.testing.expectEqual(
        null,
        try owner.adaptive(adaptive_subject, pair, estimate, owner.now()),
    );
    owner.frozen = owner.now() + 10 * @max(slice_charge, estimate);
    const key = try owner.adaptive(adaptive_subject, pair, estimate, owner.now()) orelse
        return error.NoFundedFirstSlice;
    const big: [4096]u8 = @splat('x');
    const source = service.roots.source();
    const record = try armedRecordPayload(a, owner, source, key, &big);
    {
        try held.namespace.store.begin();
        defer held.namespace.store.rollback();
        try owner.settle(adaptive_subject, 1, .{
            .pair = pair,
            .attempt = .{ .key = key, .pair = pair, .record = record },
        }, source, null);
        try held.namespace.commit("test.e6-f11-seed");
    }
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    const job = try onlyJob(owner);
    const before = try owner.pairState(job.pair.toPair());
    owner.probe.completed_cursor = false;
    const grant = try owner.slice(job);
    const balance = try owner.ledger(job.task);
    owner.frozen = owner.now() + 10 * (grant.nanoseconds -| balance.available());
    try std.testing.expect(try service.certify());
    owner.verifier.join();
    const idx = owner.verifier.completed() orelse return error.MissingResult;
    const cursor_len = owner.verifier.active()[idx].?.result.finished.output.cursor.bytes.len;
    try std.testing.expect(cursor_len > @sizeOf(certification.ExposureWindow));
    const db = held.namespace.store.database;
    const limit = try db.blobLimit();
    defer expectCleanup(db.limitLength(@intCast(limit)));
    try db.limitLength(@intCast(cursor_len - 1));
    try awaitVerifier(service);
    try db.limitLength(@intCast(limit));
    const after = try owner.pairState(job.pair.toPair());
    try std.testing.expectEqual(before.incomplete + 1, after.incomplete);
    const left = try owner.jobs(std.testing.allocator);
    defer std.testing.allocator.free(left);
    try std.testing.expectEqual(@as(usize, 0), left.len);
    try std.testing.expect((try owner.ledger(job.task)).outstanding.empty());
}

test "native_certification. E7 F2 bootCurrent checks cut and cancel discards compatible boot" {
    var held: VerifierFixture = undefined;
    try held.init("e7-f2-boot");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const service = &held.service;
    const owner = service.certifier.?;
    const store = &held.namespace.store;
    const task = try submit(service, std.testing.allocator, "e7-f2", text("e7-f2"));
    const boot_id: [32]u8 = @splat(0x72);
    const key: certification.Key = .{ .origin = @splat(7), .issuer = 1, .sequence = 2 };
    const boot_pub: certification.request_stage.Publisher = .{
        .task = task,
        .child = .{ .work = boot_id, .role = .boot },
    };
    {
        try store.begin();
        defer store.rollback();
        try putBootSuccession(owner, task, boot_id, .preparing);
        const cur = (try store.decodedTask(a, task)).value;
        try std.testing.expect(try certification.request_stage.bootCurrent(a, store, cur, boot_id));
        var wrong_ctl = cur;
        wrong_ctl.controller = @splat(9);
        try std.testing.expect(
            !try certification.request_stage.bootCurrent(a, store, wrong_ctl, boot_id),
        );
        var cancelled = cur;
        cancelled.cancellation = .{ .bytes = "stop" };
        try std.testing.expect(
            !try certification.request_stage.bootCurrent(a, store, cancelled, boot_id),
        );
        const addr = task ++ boot_id ++ [1]u8{2};
        const kind = @backingInt(certification.Kind.request_stage);
        try store.putCertification(kind, &addr, std.mem.asBytes(&key));
        try held.namespace.commit("test.e7-f2-seed");
    }
    held.fixture.application.controller = .{
        .source = held.fixture.application.image,
        .descriptor = "",
    };
    _ = try service.requestCancel(a, "e7-f2-cancel", task, "stop");
    try std.testing.expectEqual(
        null,
        try certification.request_stage.loadFor(a, store, boot_pub),
    );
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

test "native_certification. E7 F7 parkedStages omits forfeited key from stale work stage" {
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
    const task = (try service.submit(a, "e7-f7", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, true);
    const staged = try stageDeferredWork(&service, a, task, program);
    const work = (try service.workspaceWork(a, task, staged.work)).value;
    _ = try service.workspaceControl(
        a,
        "e7-f7-park",
        task,
        staged.work,
        work.execution_revision,
        work.control_revision,
        .park,
    );
    const subject: certification.Subject = .{ .task = task, .work = staged.work };
    const pub_work = certification.request_stage.Publisher.of(subject, .work);
    const local_key = try certification.request_stage.stagedKey(a, &ns.store, pub_work);
    try std.testing.expect(local_key != null);
    const exported = try certification.request_stage.parkedStages(a, &ns.store, task);
    defer a.free(exported);
    var found = false;
    for (exported) |entry| {
        const child = entry.child orelse continue;
        if (child.role == .work and contracts.eql(child.work, staged.work)) {
            try std.testing.expectEqual(null, entry.key);
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "native_certification. E7 F8 deferred work retry preserves RequestStage on transient refusal" {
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
    const task = (try service.submit(a, "e7-f8", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, true);
    const staged = try stageDeferredWork(&service, a, task, program);
    const subject: certification.Subject = .{ .task = task, .work = staged.work };
    const work = (try service.workspaceWork(a, task, staged.work)).value;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .publish, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    _ = try service.workspaceControl(
        a,
        "e7-f8-retry",
        task,
        staged.work,
        work.execution_revision,
        work.control_revision,
        .advance,
    );
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    var saved = try certification.request_stage.load(a, &ns.store, subject);
    defer if (saved) |*s| s.deinit();
    try std.testing.expect(saved != null);
    try std.testing.expect(contracts.eql(saved.?.value.key, @as(?certification.Key, staged.key)));
}

test "native_certification. a refused explicit pump retires the old hold and replays" {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}.bundle", .{owned.path});
    {
        var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
        defer expectCleanup(ns.close());
        var service = try owned.service(&ns);
        defer expectCleanup(service.close(parent));
        const task = (try service.submit(a, "held-parent", .{ 25, 5 })).receipt.task;
        const program = try workspaceQuestion(&service, a, task, true);
        const staged = try stageDeferredWork(&service, a, task, program);
        const before = (try service.workspaceWork(a, task, staged.work)).value;
        try std.testing.expectEqual(.certification_deferred, before.blocker);
        try std.testing.expectEqual(.explicit_only, before.policy.continuation);
        try refuseExplicitPump(&service, a, before);
        _ = try service.exportCheckpoint(a, task, path);
        const after = (try service.workspaceWork(a, task, staged.work)).value;
        try std.testing.expectEqual(null, after.blocker);
        try std.testing.expectEqual(null, try certification.request_stage.load(a, &ns.store, .{
            .task = task,
            .work = staged.work,
        }));
        for (1..9) |count| {
            const current = (try service.task(a, task)).value;
            _ = try service.resumeTask(a, try label(a, "reopen", count), task, current.revision);
            const row = (try service.workspaceWork(a, task, staged.work)).value;
            try std.testing.expectEqual(.parked, row.schedule);
            try std.testing.expectEqual(count, row.cut.?.reopens);
            try std.testing.expectEqual(count == 8, row.blocker == .publication_refused);
        }
        try service.validateWorkspace(a, task);
    }
    const target = try std.fmt.allocPrint(a, "{s}.destination", .{owned.path});
    var dest = try native.Namespace.open(parent, std.testing.io, target);
    defer expectCleanup(dest.close());
    var imported = try owned.service(&dest);
    defer expectCleanup(imported.close(parent));
    _ = try imported.importCheckpoint(a, "retry-import", path);
}

fn refuseExplicitPump(
    service: *OwnerService,
    a: std.mem.Allocator,
    work: native.workspace.Work,
) !void {
    evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .publish, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    try s6cPumpQuantum(service, a, work, 1048576);
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const row = (try service.workspaceWork(a, work.task, work.id)).value;
    try std.testing.expectEqual(.parked, row.schedule);
    try std.testing.expectEqual(work.control_revision + 1, row.control_revision);
    try std.testing.expectEqual(work.execution_revision, row.execution_revision);
    try std.testing.expectEqual(1, row.cut.?.refusals);
}

fn interruptGuardPump(
    owned: *Owned,
    a: std.mem.Allocator,
    roots: *[1][32]u8,
) !native.workspace.Work {
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    service.certifier.?.hold = true;
    const started = try guardedQuestion(&service, a, roots);
    service.certifier.?.probe.staged = failDrive;
    for (0..16) |round| {
        const row = (try service.workspaceWork(a, started.task, started.work)).value;
        requestPump(&service, a, try label(a, "interrupt-guard", round), row, 1048576) catch |err| {
            if (err != error.InjectedOwnerFailure) return err;
            return row;
        };
    }
    return error.MissingStagedEvidence;
}

fn retryShorterPump(guarded: bool) !void {
    const parent = std.testing.allocator;
    var owned: Owned = undefined;
    try owned.init(parent);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    var roots: [1][32]u8 = .{@splat(0)};
    const work = if (guarded)
        try interruptGuardPump(&owned, a, &roots)
    else
        (try interruptObservedPump(&owned, a)).source;
    var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(parent));
    if (guarded) selectedPolicy(&service, &roots);
    const subject: certification.Subject = .{ .task = work.task, .work = work.id };
    const stage = certification.request_stage;
    const raw = try stage.bytes(a, &ns.store, subject) orelse return error.MissingStage;
    const original = (try contracts.decodeOwned(certification.RequestStage, a, raw)).value;
    const key = original.key orelse return error.MissingStagedEvidence;
    try std.testing.expectEqual(work.control_revision + 1, original.control_revision);
    observeComparison(service.certifier.?);
    try requestPump(&service, a, "shorter", work, 1);
    const after = (try service.workspaceWork(a, work.task, work.id)).value;
    const pending = if (guarded) after.guard.?.reference_operation.? else after.outer_operation.?;
    try std.testing.expectEqual(original.control, pending.control.digest);
    try std.testing.expectEqual(original.segment.?.quantum, pending.guest_quantum);
    try std.testing.expectEqual(work.execution_revision, after.execution_revision);
    try std.testing.expectEqual(original.control_revision, after.control_revision);
    try std.testing.expectEqual(null, compared_key);
    const kept = try stage.bytes(a, &ns.store, subject);
    try advanceWork(&service, a, .{ .task = work.task, .work = work.id }, 1);
    try std.testing.expectEqual(key, compared_key);
    try std.testing.expectEqualSlices(u8, raw, kept orelse return error.MissingStage);
    const final = (try service.workspaceWork(a, work.task, work.id)).value;
    try std.testing.expect(final.current_occurrence != null);
    try std.testing.expectEqual(work.execution_revision + 1, final.execution_revision);
    try std.testing.expectEqual(null, try stage.bytes(a, &ns.store, subject));
    try service.validateWorkspace(a, work.task);
}

test "native_certification. shorter pump preserves interrupted work comparison" {
    try retryShorterPump(false);
}

test "native_certification. shorter pump preserves interrupted guard comparison" {
    try retryShorterPump(true);
}

test "native_certification. a refused retry of an interrupted pump keeps the matching attempt" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const work = (try interruptObservedPump(&owned, a)).source;
    var ns = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(owned.parent));
    const subject: certification.Subject = .{ .task = work.task, .work = work.id };
    const publisher = certification.request_stage.Publisher.of(subject, .work);
    const key = try certification.request_stage.stagedKey(a, &ns.store, publisher);
    try std.testing.expect(key != null);
    try refuseExplicitPump(&service, a, work);
    const after = (try service.workspaceWork(a, work.task, work.id)).value;
    const kept = try certification.request_stage.stagedKey(a, &ns.store, publisher);
    try std.testing.expectEqual(key, kept);
    observeComparison(service.certifier.?);
    try waitForWork(&service, after);
    _ = try service.workspaceControl(
        a,
        "retry",
        after.task,
        after.id,
        after.execution_revision,
        after.control_revision,
        .advance,
    );
    try std.testing.expectEqual(key, compared_key);
    try service.validateWorkspace(a, work.task);
}

fn cutInterruptedPump(
    retried: bool,
    failure: ?native.kosmos.Error,
) !void {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const work = (try interruptObservedPump(&owned, a)).source;
    var ns = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(owned.parent));
    const stages = certification.request_stage;
    const subject: certification.Subject = .{ .task = work.task, .work = work.id };
    const initial = try stages.bytes(a, &ns.store, subject) orelse return error.MissingStage;
    const stage = (try contracts.decodeOwned(certification.RequestStage, a, initial)).value;
    const key = stage.key orelse return error.MissingStagedEvidence;
    try std.testing.expectEqual(work.control_revision + 1, stage.control_revision);
    if (retried) try refuseExplicitPump(&service, a, work);
    const before = (try service.workspaceWork(a, work.task, work.id)).value;
    try waitForWork(&service, before);
    if (failure) |err| evaluator.kosmos_refusals = .{ .err = err, .site = .capsule, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    const reply = try service.workspaceCommand(a, "cut", work.task, .{
        .work = .{ .request_cut = .{
            .expected = .{
                .work = try workspace_support.workspaceRef(a, .work, work.id),
                .execution_revision = before.execution_revision,
                .control_revision = before.control_revision,
            },
            .level = .outer_execution,
        } },
    });
    try std.testing.expectEqual(@intFromBool(failure != null), evaluator.kosmos_refusals.fired);
    try std.testing.expectEqual(failure != null, reply.disposition == .rejected);
    const after = (try service.workspaceWork(a, work.task, work.id)).value;
    try std.testing.expectEqual(before.execution_revision, after.execution_revision);
    const revision = before.control_revision + @intFromBool(failure == null);
    try std.testing.expectEqual(revision, after.control_revision);
    const remaining = try stages.bytes(a, &ns.store, subject);
    if (failure == null or failure.? == error.InvalidInput) {
        try std.testing.expectEqual(failure != null, after.blocker == .publication_refused);
        try std.testing.expectEqual(null, remaining);
    } else {
        try std.testing.expectEqual(null, after.blocker);
        try std.testing.expectEqualSlices(u8, initial, remaining orelse return error.LostAttempt);
        try waitForWork(&service, after);
        observeComparison(service.certifier.?);
        if (retried) {
            _ = try service.workspaceControl(
                a,
                "advance",
                work.task,
                work.id,
                after.execution_revision,
                after.control_revision,
                .advance,
            );
        } else try requestPump(&service, a, "retry", after, 65536);
        try std.testing.expectEqual(key, compared_key);
    }
    try service.validateWorkspace(a, work.task);
}

test "native_certification. a client cut at an interrupted pump keeps its proposed attempt" {
    for ([_]native.kosmos.Error{ error.Busy, error.RegistryFull }) |failure|
        try cutInterruptedPump(false, failure);
}

test "native_certification. a client cut at an interrupted pump keeps its retry attempt" {
    for ([_]native.kosmos.Error{ error.Busy, error.RegistryFull }) |failure|
        try cutInterruptedPump(true, failure);
}

test "native_certification. a client cut at an interrupted pump retires on commit or block" {
    for ([_]bool{ false, true }) |retried| {
        try cutInterruptedPump(retried, null);
        try cutInterruptedPump(retried, error.InvalidInput);
    }
}

test "native_certification. E7 F9 explicit_only work.pump discards stage on transient refusal" {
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
    const task = (try service.submit(a, "e7-f9", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, true);
    const started = try service.workspaceStart(a, "e7-f9-start", task, program, &.{}, .{
        .continuation = .explicit_only,
    });
    const work_id = started.receipt.workspace.?;
    const work = (try service.workspaceWork(a, task, work_id)).value;
    const subject: certification.Subject = .{ .task = task, .work = work_id };
    owner.hold = true;
    defer owner.hold = false;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .publish, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    try s6cPumpQuantum(&service, a, work, 1048576);
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    var saved = try certification.request_stage.load(a, &ns.store, subject);
    defer if (saved) |*s| s.deinit();
    try std.testing.expectEqual(null, saved);
}

test "native_certification. E7 F10 delegated suspended and guarded work stay parked on cert hold" {
    const Exec = native.testing.workspace_execution.Operations(OwnerTypes, OwnerService);
    const Guards = native.testing.workspace_guards.Operations(OwnerTypes, OwnerService);
    const Access = native.testing.workspace_access.Operations(OwnerTypes, OwnerService);
    var work: native.workspace.Work = undefined;
    work.cancellation = null;
    work.policy = .{ .continuation = .owner_scheduled };
    const guard: native.workspace.Guard = .{
        .candidate = .{ .digest = @splat(1), .bytes = 1 },
        .code = .{ .digest = @splat(2), .bytes = 1 },
        .revision = 1,
        .disposition = .agreed,
    };
    for ([_]native.testing.state.Blocker{
        .certification_deferred,
        .certification_incomplete,
        .certification_mismatch,
        .certification_suspect,
    }) |blocker| {
        work.blocker = blocker;
        try std.testing.expectEqual(.parked, Exec.suspendedSchedule(work, true, null));
        try std.testing.expectEqual(.parked, Guards.guardSchedule(guard, work.policy, blocker));
        const obs: native.workspace.ControlObservation = .{
            .schedule = .queued,
            .blocker = blocker,
            .policy = work.policy,
            .cancellation = null,
            .cancellation_applied = false,
            .outcome = .yielded,
            .instrument = false,
            .port = false,
            .delivery = null,
        };
        const delegated = Access.delegatedControl(obs, false, null, work.policy);
        try std.testing.expectEqual(.parked, delegated.schedule);
        work.cancellation = .{ .bytes = "stop" };
        try std.testing.expectEqual(.parked, Exec.suspendedSchedule(work, false, null));
        work.cancellation = null;
    }
    work.blocker = null;
    try std.testing.expectEqual(.queued, Exec.suspendedSchedule(work, false, null));
    try std.testing.expectEqual(.queued, Guards.guardSchedule(guard, work.policy, null));
}

test "native_jobs. E7 F15 HostLoop.shutdown queues server.closed before waiting for replays" {
    var held: VerifierFixture = undefined;
    try held.init("e7-f15-shutdown");
    defer held.deinit();
    const service = &held.service;
    const owner = service.certifier.?;
    _ = try complete(service, std.testing.allocator, "e7-f15", text("e7-f15"));
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try std.testing.expect(try service.certify());
    try VerifyHold.reached();
    var client: native.client.Client(Types) = .{ .service = service };
    var connection: native.testing.Connection(Types) = .{
        .application = &held.fixture.application,
        .instance = "e7-f15",
        .artifact_identity = @splat(0),
        .client = &client,
        .initialized = true,
        .shutdown = .park,
    };
    const parent = std.testing.allocator;
    var transport = try native.testing.Transport.init(parent, std.testing.io, connection.limits);
    defer transport.deinit();
    const start = transport.now();
    var loop: native.testing.HostLoop(Types) = .{
        .connection = &connection,
        .transport = &transport,
        .worker = &session,
        .shutdown_at = start,
        .writable = true,
    };
    var frame = std.heap.ArenaAllocator.init(parent);
    defer frame.deinit();
    try loop.progress(frame.allocator(), start, .park);
    try std.testing.expect(loop.parked);
    try std.testing.expectEqual(null, try loop.shutdown(frame.allocator(), start, .park));
    try std.testing.expect(loop.closed_notice);
    VerifyHold.release();
    owner.verifier.join();
    try std.testing.expect(session.verifying());
    try std.testing.expectEqual(null, try loop.shutdown(frame.allocator(), start, .park));
    try std.testing.expect(!session.verifying());
    try std.testing.expect(loop.progressed);
}

test "native_jobs. E8 F2 HostLoop.shutdown exits cleanly at deadline after flushed closed notice" {
    var held: VerifierFixture = undefined;
    try held.init("e8-f2-deadline");
    defer held.deinit();
    const service = &held.service;
    _ = try complete(service, std.testing.allocator, "e8-f2", text("e8-f2"));
    var session = try native.Session(Types).init(service);
    defer expectCleanup(session.deinit());
    VerifyHold.arm();
    defer VerifyHold.disarm();
    try std.testing.expect(try service.certify());
    try VerifyHold.reached();
    var client: native.client.Client(Types) = .{ .service = service };
    var connection: native.testing.Connection(Types) = .{
        .application = &held.fixture.application,
        .instance = "e8-f2",
        .artifact_identity = @splat(0),
        .client = &client,
        .initialized = true,
        .shutdown = .park,
    };
    const parent = std.testing.allocator;
    var transport = try native.testing.Transport.init(parent, std.testing.io, connection.limits);
    defer transport.deinit();
    const start = transport.now();
    var loop: native.testing.HostLoop(Types) = .{
        .connection = &connection,
        .transport = &transport,
        .worker = &session,
        .shutdown_at = start,
        .writable = true,
    };
    var frame = std.heap.ArenaAllocator.init(parent);
    defer frame.deinit();
    try loop.progress(frame.allocator(), start, .park);
    try std.testing.expectEqual(null, try loop.shutdown(frame.allocator(), start, .park));
    try std.testing.expect(loop.closed_notice);
    transport.count = 0;
    VerifyHold.release();
    const code = try loop.shutdown(
        frame.allocator(),
        start + connection.limits.output_stall_ms,
        .park,
    );
    try std.testing.expectEqual(@as(?u8, 0), code);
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

test "native_certification. E8 F6 parkedStages omits forfeited keys for decided and stale boot" {
    var held: VerifierFixture = undefined;
    try held.init("e8-f6-boot");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const service = &held.service;
    const owner = service.certifier.?;
    const store = &held.namespace.store;
    const task = try submit(service, std.testing.allocator, "e8-f6", text("e8-f6"));
    const boot_id: [32]u8 = @splat(0x86);
    const key: certification.Key = .{ .origin = @splat(8), .issuer = 1, .sequence = 6 };
    const pub_boot: certification.request_stage.Publisher = .{
        .task = task,
        .child = .{ .work = boot_id, .role = .boot },
    };
    try store.begin();
    defer store.rollback();
    try putBootSuccession(owner, task, boot_id, .preparing);
    var cur = try store.decodedTask(a, task);
    defer cur.deinit();
    var parked = cur.value;
    parked.revision += 1;
    parked.schedule = .parked;
    parked.blocker = .certification_incomplete;
    try store.putTask(parked, cur.value.revision);
    try putSyntheticStage(owner, pub_boot, key, parked.execution_revision, parked.revision);
    const decided_stages = try certification.request_stage.parkedStages(a, store, task);
    defer a.free(decided_stages);
    try std.testing.expectEqual(@as(usize, 1), decided_stages.len);
    try std.testing.expectEqual(null, decided_stages[0].key);
    parked.blocker = .certification_deferred;
    const stale_rev = parked.revision;
    parked.revision += 1;
    try store.putTask(parked, stale_rev);
    const stale_stages = try certification.request_stage.parkedStages(a, store, task);
    defer a.free(stale_stages);
    try std.testing.expectEqual(@as(usize, 1), stale_stages.len);
    try std.testing.expectEqual(null, stale_stages[0].key);
    try held.namespace.commit("test.e8-f6");
}

test "native_certification. E8 F7a carriedArrival forfeits dead and keeps terminal residual" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("e8-f7a"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    owner.frozen = owner.now();
    const task = try submit(&service, a, "e8-f7a", text("e8-f7a"));
    const subject: certification.Subject = .{ .task = task, .work = @splat(0x87) };
    const estimate = std.time.ns_per_ms;
    try std.testing.expectEqual(null, try owner.adaptive(subject, any_pair, estimate, owner.now()));
    const key = (try reselect(owner, subject, any_pair, estimate)) orelse return error.NoSelection;
    owner.certifier().release.?(owner.certifier().context, key);
    const store = &ns.store;
    const arrival = @backingInt(certification.Kind.adaptive_arrival);
    {
        try store.begin();
        defer store.rollback();
        try store.putCertification(arrival, &task, std.mem.asBytes(&key));
        try owner.pruneSelection(task);
        try std.testing.expectEqual(null, try owner.selection(task));
        try ns.commit("test.e8-f7a-empty");
    }
    const key2 = (try reselect(owner, subject, any_pair, estimate)) orelse return error.NoSelection;
    owner.certifier().release.?(owner.certifier().context, key2);
    try store.begin();
    defer store.rollback();
    try store.putCertification(arrival, &task, std.mem.asBytes(&key2));
    try retainAlias(owner, subject, key2, any_pair);
    const T = native.testing.state.ControllerResidual;
    const raw = (try store.recordBytes(a, "controller_residual", subject.work.?, task)).?;
    defer a.free(raw);
    var res = try contracts.decodeOwned(T, a, raw);
    defer res.deinit();
    res.value.outer_operation = null;
    try store.putTurnRecord(T, "controller_residual", subject.work.?, task, res.value);
    var root = try store.decodedTask(a, task);
    defer root.deinit();
    var done = root.value;
    const prev = done.revision;
    done.revision += 1;
    done.outcome_kind = .completed;
    try store.putTask(done, prev);
    try owner.pruneSelection(task);
    try std.testing.expect(contracts.eql((try owner.selection(task)).?.key, key2));
    res.value.blocker = .certification_incomplete;
    try store.putTurnRecord(T, "controller_residual", subject.work.?, task, res.value);
    try owner.pruneSelection(task);
    try std.testing.expectEqual(null, try owner.selection(task));
    try ns.commit("test.e8-f7a");
}

test "native_certification. E8 F7b equal-ID work sibling preserves unbacked residual arrival" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("e8-f7b"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    owner.frozen = owner.now();
    const task = try submit(&service, a, "e8-f7b", text("e8-f7b"));
    const id: [32]u8 = @splat(0x88);
    const subject: certification.Subject = .{ .task = task, .work = id };
    const estimate = std.time.ns_per_ms;
    try std.testing.expectEqual(null, try owner.adaptive(subject, any_pair, estimate, owner.now()));
    const key = (try reselect(owner, subject, any_pair, estimate)) orelse return error.NoSelection;
    owner.certifier().release.?(owner.certifier().context, key);
    const store = &ns.store;
    try store.begin();
    defer store.rollback();
    try retainAlias(owner, subject, key, any_pair);
    const T = native.testing.state.ControllerResidual;
    const raw = (try store.recordBytes(a, "controller_residual", id, task)).?;
    defer a.free(raw);
    var res = try contracts.decodeOwned(T, a, raw);
    defer res.deinit();
    res.value.outer_operation = null;
    try store.putTurnRecord(T, "controller_residual", id, task, res.value);
    const Work = native.workspace.Work;
    const ref = res.value.checkpoint;
    try store.createRecord(Work, "workspace_work", id, task, .{
        .id = id,
        .task = task,
        .program = @splat(1),
        .input = ref,
        .checkpoint = ref,
        .outcome = ref,
        .outcome_kind = .completed,
        .execution_revision = 2,
        .control_revision = 1,
        .schedule = .parked,
        .policy = .{},
        .event_watermark = 1,
    });
    const arrival = @backingInt(certification.Kind.adaptive_arrival);
    try store.putCertification(arrival, &task, std.mem.asBytes(&key));
    try owner.pruneSelection(task);
    try std.testing.expect(contracts.eql((try owner.selection(task)).?.key, key));
    const source = service.roots.source();
    try owner.settlePublication(.of(subject, .work), 2, null, source, null);
    try std.testing.expect(contracts.eql((try owner.selection(task)).?.key, key));
    try ns.commit("test.e8-f7b");
}

test "native_certification. E8 F8 root_stages remove stays coherent across rollback and commit" {
    var held: VerifierFixture = undefined;
    try held.init("e8-f8-roots");
    defer held.deinit();
    const service = &held.service;
    const store = &held.namespace.store;
    const task = try submit(service, std.testing.allocator, "e8-f8", text("e8-f8"));
    const stage_kind = @backingInt(certification.Kind.request_stage);
    try store.begin();
    try store.putCertification(stage_kind, &task, &.{});
    try held.namespace.commit("test.e8-f8-seed");
    try std.testing.expect(try store.root_stages.contains(store, task));
    try store.begin();
    try store.database.run(
        "DELETE FROM certification WHERE kind=? AND substr(id,1,16)=?",
        &.{ .{ .integer = stage_kind }, .{ .blob = &task } },
    );
    store.root_stages.remove(store, task);
    try std.testing.expect(!try store.root_stages.contains(store, task));
    store.rollback();
    try std.testing.expect(try store.root_stages.contains(store, task));
    try store.begin();
    try store.database.run(
        "DELETE FROM certification WHERE kind=? AND substr(id,1,16)=?",
        &.{ .{ .integer = stage_kind }, .{ .blob = &task } },
    );
    store.root_stages.remove(store, task);
    try held.namespace.commit("test.e8-f8-delete");
    try std.testing.expect(!try store.root_stages.contains(store, task));
}

test "native_certification. E8 F10 refused initial work start discards staged RequestStage" {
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
    const task = (try service.submit(a, "e8-f10-task", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(&service, a, task, false);
    const Hook = struct {
        fn onCompare(
            _: *certification.Owner,
            _: certification.Subject,
            _: certification.Certified,
        ) anyerror!void {
            native.evaluator.kosmosRefusals().* = .{
                .err = error.InvalidInput,
                .site = .publish,
                .times = 1,
            };
        }
    };
    const owner = service.certifier.?;
    owner.hold = true;
    owner.probe.replay_allocator = std.testing.failing_allocator;
    owner.probe.comparing = Hook.onCompare;
    defer {
        owner.hold = false;
        owner.probe.replay_allocator = null;
        owner.probe.comparing = null;
        native.evaluator.kosmosRefusals().* = .{};
    }
    const policy: native.workspace.RunPolicy = .{
        .stop = .terminal,
        .continuation = .owner_scheduled,
    };
    try std.testing.expectError(
        error.PublicationRefused,
        service.workspaceStart(a, "e8-f10-fail", task, program, &.{}, policy),
    );
    const rows = try ns.store.certifications(a, @backingInt(certification.Kind.request_stage));
    try std.testing.expectEqual(@as(usize, 0), rows.len);
    try certification.request_stage.requireParked(a, &ns.store, task);
}

fn carriedResidual(
    store: *Store,
    subject: certification.Subject,
) !native.testing.state.ControllerResidual {
    const ref = try store.putObject("carried");
    const T = native.testing.state.ControllerResidual;
    const row: T = .{
        .id = subject.work.?,
        .task = subject.task,
        .controller = @splat(1),
        .succession = @splat(2),
        .initial_checkpoint = ref,
        .checkpoint = ref,
        .outcome = ref,
        .outcome_kind = .yielded,
        .current_occurrence = null,
        .execution_revision = 4,
    };
    try store.createRecord(T, "controller_residual", row.id, row.task, row);
    return row;
}

test "native_certification. E9 F4 closeResidual and reclaimClosedTask keep carried residual" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("e9-f4"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    owner.frozen = owner.now();
    const task = try submit(&service, a, "e9-f4", text("e9-f4"));
    const id: [32]u8 = @splat(0x94);
    const subject: certification.Subject = .{ .task = task, .work = id };
    const estimate = std.time.ns_per_ms;
    try std.testing.expectEqual(null, try owner.adaptive(subject, any_pair, estimate, owner.now()));
    const key = (try reselect(owner, subject, any_pair, estimate)) orelse return error.NoSelection;
    owner.certifier().release.?(owner.certifier().context, key);
    const store = &ns.store;
    try store.begin();
    defer store.rollback();
    _ = try carriedResidual(store, subject);
    var root = try store.decodedTask(a, task);
    defer root.deinit();
    var done = root.value;
    done.revision += 1;
    done.outcome_kind = .completed;
    try store.putTask(done, root.value.revision);
    const arrival = @backingInt(certification.Kind.adaptive_arrival);
    try store.putCertification(arrival, &task, std.mem.asBytes(&key));
    try owner.close(task);
    try std.testing.expect(contracts.eql((try owner.selection(task)).?.key, key));
    try ns.commit("test.e9-f4-close");
    _ = try owner.work(.idle);
    try std.testing.expect(contracts.eql((try owner.selection(task)).?.key, key));
}

test "native_certification. E9 F5 reconcileRemoteWork preserves sibling and confirmed arrival" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("e9-f5"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    owner.frozen = owner.now();
    const task = try submit(&service, a, "e9-f5", text("e9-f5"));
    const id: [32]u8 = @splat(0x95);
    const subject: certification.Subject = .{ .task = task, .work = id };
    const estimate = std.time.ns_per_ms;
    try std.testing.expectEqual(null, try owner.adaptive(subject, any_pair, estimate, owner.now()));
    const key = (try reselect(owner, subject, any_pair, estimate)) orelse return error.NoSelection;
    owner.certifier().release.?(owner.certifier().context, key);
    const store = &ns.store;
    try store.begin();
    defer store.rollback();
    var res = try carriedResidual(store, subject);
    const Work = native.workspace.Work;
    const ref = res.checkpoint;
    try store.createRecord(Work, "workspace_work", id, task, .{
        .id = id,
        .task = task,
        .program = @splat(1),
        .input = ref,
        .checkpoint = ref,
        .outcome = ref,
        .outcome_kind = .yielded,
        .execution_revision = 2,
        .control_revision = 1,
        .schedule = .parked,
        .policy = .{},
        .event_watermark = 1,
    });
    const arrival = @backingInt(certification.Kind.adaptive_arrival);
    try store.putCertification(arrival, &task, std.mem.asBytes(&key));
    const empty_obs: native.placement.WorkState = .{
        .observed_at = 1,
        .execution_revision = 2,
        .control_revision = 1,
        .outcome = .yielded,
        .cleanup_complete = false,
        .cancellation = null,
        .observed_attempt = .none,
    };
    try owner.reconcileRemoteWork(subject, empty_obs);
    try std.testing.expectEqual(key, (try owner.selection(task)).?.key);
    res.outcome_kind = .completed;
    res.execution_revision += 1;
    try store.putTurnRecord(@TypeOf(res), "controller_residual", id, task, res);
    var open_obs = empty_obs;
    open_obs.observed_attempt = .{ .open = key };
    try owner.reconcileRemoteWork(subject, open_obs);
    try std.testing.expectEqual(key, (try owner.selection(task)).?.key);
    try owner.reconcileRemoteWork(subject, empty_obs);
    try std.testing.expectEqual(null, try owner.selection(task));
    try ns.commit("test.e9-f5");
}

test "native_certification. E9 F6 RequestHolds.comparingRoot covers boot and retires on putTask" {
    var held: VerifierFixture = undefined;
    try held.init("e9-f6-boot");
    defer held.deinit();
    const a = held.fixture.arena.allocator();
    const store = &held.namespace.store;
    const task = try submit(&held.service, std.testing.allocator, "e9-f6", text("e9-f6"));
    const boot_id: [32]u8 = @splat(0x96);
    const boot_pub: certification.request_stage.Publisher = .{
        .task = task,
        .child = .{ .work = boot_id, .role = .boot },
    };
    const key: certification.Id = .{ .origin = @splat(9), .issuer = 1, .sequence = 6 };
    try store.request_holds.stages.put(store.allocator, boot_pub, .{
        .key = key,
        .binding = .{ .digest = @splat(1), .revision = 1 },
        .started = true,
    });
    try std.testing.expect(store.request_holds.comparingRoot(task));
    try store.begin();
    defer store.rollback();
    var cur = try store.decodedTask(a, task);
    defer cur.deinit();
    var next = cur.value;
    next.revision += 1;
    try store.putTask(next, cur.value.revision);
    try held.namespace.commit("test.e9-f6-bump");
    try std.testing.expect(!store.request_holds.comparingRoot(task));
}

const E17F01Fence = struct {
    var owner: ?*certification.Owner = null;
    var pair: ?certification.Pair = null;
    var key: ?certification.Key = null;
    var fired = false;

    fn onKey(observed: certification.Key, event: evaluator.KeyEvent) void {
        if (fired or event != .hand) return;
        const wanted = key orelse return;
        if (!contracts.eql(observed, wanted)) return;
        const current = owner orelse return;
        const target = pair orelse return;
        current.namespace.fences.committed.?.commit(target);
        fired = true;
    }
};

fn e17TamperCandidateSegment(
    service: *OwnerService,
    a: std.mem.Allocator,
    started: Started,
) !void {
    const store = &service.namespace.store;
    var row = (try service.workspaceWork(a, started.task, started.work)).value;
    row.guard.?.candidate_segment.?.guest_work += 1;
    try store.begin();
    defer store.rollback();
    try store.putTurnRecord(
        native.workspace.Work,
        "workspace_work",
        started.work,
        started.task,
        row,
    );
    try service.namespace.commit("test.e17-f01-tamper");
}

const E17WorkOmitted = struct {
    rows: usize = 0,
    bytes: u64 = 0,
    outcome: ?certification.Outcome = null,
    key: ?certification.Key = null,
};

fn e17WorkOverflowRows(
    store: *Store,
    a: std.mem.Allocator,
    task: [16]u8,
    work_id: [32]u8,
) !E17WorkOmitted {
    var found: E17WorkOmitted = .{};
    const kind = @backingInt(certification.Kind.overflow);
    for (try store.certifications(a, kind)) |raw| {
        const row = std.mem.bytesToValue(certification.Overflow, raw);
        if (!contracts.eql(row.task, task) or row.has_work == 0 or
            !contracts.eql(row.work, work_id)) continue;
        found.rows += 1;
        found.bytes = row.bytes;
        found.outcome = row.outcome;
        found.key = row.key;
    }
    return found;
}

fn e17F01FencedAndMiscompiled(miscompiled: bool) !void {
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
    var roots: [1][32]u8 = .{@splat(0)};
    const started = try guardedQuestion(&service, a, &roots);
    const suspended = try suspendGuardReference(&service, a, started);
    const attempt = suspended.guard.?.reference_operation.?.attempt.?;
    const pair: certification.Pair = .{
        .artifact = attempt.artifact,
        .compiler = attempt.compiler,
        .code = attempt.code,
    };
    try e17TamperCandidateSegment(&service, a, started);
    const opens_before = service.scheduling.resident_opens;
    const prior_pubs = (try owner.pairState(pair)).publications;
    if (miscompiled) {
        owner.probe.verdict = mismatched;
    } else {
        E17F01Fence.owner = owner;
        E17F01Fence.pair = pair;
        E17F01Fence.key = attempt.key;
        E17F01Fence.fired = false;
        evaluator.key_observer = E17F01Fence.onKey;
    }
    defer {
        owner.probe.verdict = null;
        evaluator.key_observer = null;
        E17F01Fence.owner = null;
        E17F01Fence.pair = null;
        E17F01Fence.key = null;
    }
    const after = try pumpGuarded(&service, a, started, "e17-f01-ref", 1048576);
    if (!miscompiled) try std.testing.expect(E17F01Fence.fired);
    if (miscompiled) try std.testing.expect(try owner.fenced(pair));
    try std.testing.expect(service.scheduling.resident_opens > opens_before);
    try std.testing.expectEqual(prior_pubs, (try owner.pairState(pair)).publications);
    try std.testing.expectEqual(.diverged, after.guard.?.disposition);
}

fn e17F01RefusableCut() !void {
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
    var roots: [1][32]u8 = .{@splat(0)};
    const started = try guardedQuestion(&service, a, &roots);
    _ = try suspendGuardReference(&service, a, started);
    try e17TamperCandidateSegment(&service, a, started);
    evaluator.outcomes = .{ .kind = .undecodable, .times = 1 };
    defer evaluator.outcomes = .{};
    const after = try pumpGuarded(&service, a, started, "e17-f01-refuse", 1048576);
    try std.testing.expectEqual(@as(u32, 1), evaluator.outcomes.fired);
    try std.testing.expectEqual(.publication_refused, after.blocker.?);
    try std.testing.expectEqual(.incomplete, after.guard.?.disposition);
    try std.testing.expectEqual(.deterministic, after.cut.?.class.?);
}

fn e17F01DivergeDropAcrossUnguard() !void {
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
    var roots: [1][32]u8 = .{@splat(0)};
    const started = try guardedQuestion(&service, a, &roots);
    const suspended = try suspendGuardReference(&service, a, started);
    const armed_key = suspended.guard.?.reference_operation.?.attempt.?.key;
    try e17TamperCandidateSegment(&service, a, started);
    evaluator.kosmos_refusals = .{ .site = .pump, .err = error.OutOfMemory, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    const diverged = try pumpGuarded(&service, a, started, "e17-f01-drop", 1048576);
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    evaluator.kosmos_refusals = .{};
    try std.testing.expectEqual(.diverged, diverged.guard.?.disposition);
    const publisher = certification.request_stage.Publisher.of(
        .{ .task = started.task, .work = started.work },
        .work,
    );
    const saved = ((try owner.pendingDrop(publisher)) orelse
        return error.MissingPendingDrop).dropped orelse return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(armed_key, saved.key);
    try std.testing.expect(saved.bytes > 0);
    const pre = try e17WorkOverflowRows(&namespace.store, a, started.task, started.work);
    try std.testing.expectEqual(@as(usize, 0), pre.rows);
    _ = try service.workspaceGuard(a, "e17-f01-unguard", started.task, .{ .unguard = .{
        .expected = .{
            .work = try workspace_support.workspaceRef(a, .work, started.work),
            .execution_revision = diverged.execution_revision,
            .control_revision = diverged.control_revision,
        },
        .guard_revision = diverged.guard.?.revision,
    } });
    try std.testing.expect(try owner.pendingDrop(publisher) != null);
    const unguarded = (try service.workspaceWork(a, started.task, started.work)).value;
    _ = try service.workspaceControl(
        a,
        "e17-f01-advance",
        started.task,
        started.work,
        unguarded.execution_revision,
        unguarded.control_revision,
        .advance,
    );
    for (0..32) |_| {
        const cur = (try service.workspaceWork(a, started.task, started.work)).value;
        if (cur.execution_revision > suspended.execution_revision) break;
        _ = try service.pump(a);
    } else return error.UnfinishedWork;
    try std.testing.expectEqual(null, try owner.pendingDrop(publisher));
    const post = try e17WorkOverflowRows(&namespace.store, a, started.task, started.work);
    try std.testing.expectEqual(@as(usize, 1), post.rows);
    try std.testing.expectEqual(.publication, post.outcome.?);
    try std.testing.expectEqualDeep(armed_key, post.key.?);
    try std.testing.expectEqual(saved.bytes, post.bytes);
    try workspace_support.expectKeyLinearity(&service, a);
}

test "native_certification. E17 F01 guard divergence gates fenced and miscompiled references" {
    try e17F01FencedAndMiscompiled(false);
    try e17F01FencedAndMiscompiled(true);
    try e17F01RefusableCut();
    try e17F01DivergeDropAcrossUnguard();
}

const E17F18Defer = struct {
    var fired = false;

    fn deferOnce(
        owner: *certification.Owner,
        _: certification.Subject,
        _: certification.Certified,
    ) anyerror!void {
        owner.probe.comparing = null;
        fired = true;
        return error.Busy;
    }
};

fn e17HoldDeferredCancel(service: *OwnerService, a: std.mem.Allocator) !native.workspace.Work {
    const owner = service.certifier.?;
    const task = (try service.submit(a, "e17-f18-parent", .{ 25, 5 })).receipt.task;
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const module = try workspace_sources.requestingDisposal(&builder);
    const encoded = try native.source_records.encode(a, module);
    const built = try service.workspaceCommand(a, "e17-f18-build", task, .{
        .program = .{ .build = .{
            .source = .{ .json_text = .{ .bytes = encoded } },
            .source_kind = .source_records,
            .exposures = .{ .items = &.{.{ .effect = 0, .class = .observation }} },
        } },
    });
    const program = try workspace_support.nativeIdentity(built.program.?);
    const started = try service.workspaceStart(a, "e17-f18-start", task, program, &.{}, .{});
    const id = started.receipt.workspace.?;
    const work = (try service.workspaceWork(a, task, id)).value;
    owner.hold = true;
    E17F18Defer.fired = false;
    owner.probe.comparing = E17F18Defer.deferOnce;
    defer owner.probe.comparing = null;
    _ = try service.workspaceControl(
        a,
        "e17-f18-cancel",
        task,
        id,
        work.execution_revision,
        work.control_revision,
        .{ .cancel = .{ .bytes = "cancel" } },
    );
    try std.testing.expect(E17F18Defer.fired);
    const held = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.certification_deferred, held.blocker.?);
    try std.testing.expect(held.cancellation != null and !held.cancellation_applied);
    try std.testing.expectEqual(null, held.outer_operation);
    return held;
}

fn e17F18TriggerRefusedCut(
    service: *OwnerService,
    a: std.mem.Allocator,
    held: native.workspace.Work,
    rows: []const []const u8,
) !native.workspace.Work {
    const kind = @backingInt(certification.Kind.request_stage);
    evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .capsule, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    const reply = try service.workspaceCommand(a, "e17-f18-cut", held.task, .{
        .work = .{ .request_cut = .{
            .expected = .{
                .work = try workspace_support.workspaceRef(a, .work, held.id),
                .execution_revision = held.execution_revision,
                .control_revision = held.control_revision,
            },
            .level = .guest_cut,
        } },
    });
    try std.testing.expectEqual(.rejected, reply.disposition);
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    evaluator.kosmos_refusals = .{};
    const refused = (try service.workspaceWork(a, held.task, held.id)).value;
    try std.testing.expectEqual(.certification_deferred, refused.blocker.?);
    try std.testing.expect(!refused.cut.?.cancel);
    try std.testing.expectEqualDeep(rows, try service.namespace.store.certifications(a, kind));
    return refused;
}

fn e17F18RefusedRequestCutKeepsStage(use_advance: bool) !void {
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
    const held = try e17HoldDeferredCancel(&service, a);
    const stage = certification.request_stage;
    const subject: certification.Subject = .{ .task = held.task, .work = held.id };
    var prior = (try stage.load(a, &namespace.store, subject)).?;
    defer prior.deinit();
    const key_k = prior.value.key.?;
    const kind = @backingInt(certification.Kind.request_stage);
    const rows = try namespace.store.certifications(a, kind);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const refused = try e17F18TriggerRefusedCut(&service, a, held, rows);
    try waitForWork(&service, refused);
    hold_comparisons = 0;
    observeComparison(service.certifier.?);
    service.certifier.?.probe.verdict = trackComparison;
    defer service.certifier.?.probe.verdict = null;
    if (use_advance) {
        _ = try service.workspaceControl(
            a,
            "e17-f18-adv",
            held.task,
            held.id,
            refused.execution_revision,
            refused.control_revision,
            .advance,
        );
    } else {
        for (0..32) |_| {
            _ = try service.pump(a);
            const cur = (try service.workspaceWork(a, held.task, held.id)).value;
            if (cur.execution_revision > held.execution_revision) break;
        } else return error.UnfinishedWork;
    }
    const completed = (try service.workspaceWork(a, held.task, held.id)).value;
    try std.testing.expectEqual(held.execution_revision + 1, completed.execution_revision);
    try std.testing.expectEqual(held.control_revision, completed.control_revision);
    try std.testing.expect(completed.cancellation_applied);
    try std.testing.expectEqual(.requested, completed.outcome_kind);
    try std.testing.expectEqual(@as(u64, 1), hold_comparisons);
    try std.testing.expectEqualDeep(key_k, compared_key.?);
    try std.testing.expectEqual(@as(usize, 0), (try namespace.store.certifications(a, kind)).len);
    try service.validateWorkspace(a, held.task);
}

test "native_certification. E17 F18 refused request_cut keeps deferred stage on retry" {
    try e17F18RefusedRequestCutKeepsStage(false);
    try e17F18RefusedRequestCutKeepsStage(true);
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

fn e18ClearWorkBackoff(service: *OwnerService, task: [16]u8, work: [32]u8) void {
    const subject: native.workspace.Subject = .{ .task = task, .work = work };
    if (service.namespace.services.delayed(subject)) |idx| {
        _ = service.namespace.services.delays.swapRemove(idx);
    }
    if (service.runnable.find(subject, 0)) |idx| {
        service.runnable.rows.items(.until)[idx] = 0;
        service.runnable.rows.items(.pair)[idx] = null;
        if (idx < service.runnable.len) service.runnable.items(.comparison_after)[idx] = 0;
    }
}

fn e18AuthoredRoot(service: *OwnerService, a: std.mem.Allocator) ![]u8 {
    const packaged = try workspace_support.packagedRuntime(service.roots, a);
    const exported = try raw_kosmos.Compiler.exportSource(
        a,
        packaged,
        native.testing.digest(packaged),
        .{},
    );
    const lowering = exported.source.lowering;
    var helpers: [4]u64 = undefined;
    for (lowering.helpers, &helpers) |helper, *entry| entry.* = helper.source.module.entry;
    return raw_kosmos.Compiler.compileRoot(a, .{
        .module = lowering.generic.module,
        .roles = lowering.generic_roles,
        .entries = lowering.generic_entries,
        .helpers = helpers,
    }, .{});
}

fn e18AuthoredDisposal(
    fixture: *SwitchFixture,
    a: std.mem.Allocator,
    task: [16]u8,
) !Started {
    const base_id = try startDisposal(
        &fixture.service,
        a,
        task,
        workspace_sources.yieldingDisposal,
    );
    const program = (try fixture.service.workspaceWork(a, task, base_id)).value.program;
    const bytes = try e18AuthoredRoot(&fixture.service, a);
    fixture.roots[0] = native.testing.digest(bytes);
    const runtime =
        try fixture.service.workspaceInstallRoot(a, task, program, bytes, fixture.roots[0]);
    const sliced = try selectedWork(
        &fixture.service,
        a,
        .{ .task = task, .work = base_id },
        "e18-f01-sliced",
        program,
        runtime.digest,
    );
    const started = (try fixture.service.workspaceWork(a, task, sliced.work)).value;
    _ = try fixture.service.workspaceControl(
        a,
        "e18-f01-enter",
        task,
        sliced.work,
        started.execution_revision,
        started.control_revision,
        .advance,
    );
    return sliced;
}

fn e18CrossServiceCustodyDisplacement() !void {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service_a = try owned.service(&namespace);
    defer expectCleanup(service_a.close(owned.parent));
    var service_b = try owned.service(&namespace);
    defer expectCleanup(service_b.close(owned.parent));
    const owner_a = service_a.certifier.?;
    const owner_b = service_b.certifier.?;
    defer {
        owner_a.frozen = null;
        owner_b.frozen = null;
    }
    const started = try startWorkspace(&service_a, &owned, a);
    const task = started.task;
    const work_id = started.work;
    try advanceListWork(&service_a, a, started);
    _ = try drain(&service_a);
    const pair = try rewrittenPair(a, owner_a);
    try e18GraduatePair(&namespace, owner_a, pair);
    const subject: certification.Subject = .{ .task = task, .work = work_id };
    const estimate = (try owner_a.pairState(pair)).estimate;
    try e18PrimeAdaptive(owner_a, subject, pair, estimate);
    const initial = (try service_a.workspaceWork(a, task, work_id)).value;
    _ = try service_a.workspacePump(a, "e18-f01-pump", task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(a, .work, work_id),
            .execution_revision = initial.execution_revision,
            .control_revision = initial.control_revision,
        },
        .base_quantum = 1,
    });
    const active = service_a.residents.active orelse return error.MissingResident;
    const key_k = active.driver.work.slotKey() orelse return error.NoSelection;
    try std.testing.expect(namespace.custody.contains(key_k));
    try std.testing.expect(contracts.eql(key_k, (try owner_a.selection(task)).?.key));
    const parked = (try service_b.workspaceWork(a, task, work_id)).value;
    _ = try service_b.workspaceControl(
        a,
        "e18-f01-advance",
        task,
        work_id,
        parked.execution_revision,
        parked.control_revision,
        .advance,
    );
    const after = (try service_b.workspaceWork(a, task, work_id)).value;
    try std.testing.expect(!after.terminal());
    try std.testing.expectEqual(null, service_a.residents.active);
    try std.testing.expectEqual(
        null,
        service_a.residents.owner(.{ .task = task, .work = work_id }),
    );
    try std.testing.expect(!namespace.custody.contains(key_k));
    try std.testing.expectEqual(null, try owner_b.selection(task));
    _ = try drain(&service_b);
    owner_b.frozen = owner_a.frozen;
    const next = (try reselect(owner_b, subject, pair, estimate)) orelse return error.NoSelection;
    owner_b.certifier().release.?(owner_b.certifier().context, next);
    try std.testing.expect(!contracts.eql(key_k, next));
}

fn e18CrossServiceTurnDisplacement() !void {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var service_b = try fixture.owned.service(&fixture.namespace);
    defer expectCleanup(service_b.close(fixture.owned.parent));
    selectedPolicy(&service_b, &fixture.roots);
    const task = (try fixture.service.submit(a, "e18-f01-turn", .{ 25, 5 })).receipt.task;
    const sliced = try e18AuthoredDisposal(&fixture, a, task);
    const initial = (try fixture.service.workspaceWork(a, task, sliced.work)).value;
    var parent = (try fixture.service.task(a, task)).value;
    const Exec = native.testing.workspace_execution.Operations(OwnerTypes, OwnerService);
    _ = try Exec.workspaceResident(&fixture.service, a, &parent, initial);
    try fixture.service.runnable.ensureUnusedCapacity(fixture.service.allocator, 1);
    _ = try Exec.workspacePumpWork(&fixture.service, a, parent, initial, 1, null, @splat(0), null);
    const active = fixture.service.residents.active orelse return error.MissingResident;
    try std.testing.expect(active.turn != null);
    _ = try service_b.workspaceControl(
        a,
        "e18-f01-turn-cancel",
        task,
        sliced.work,
        initial.execution_revision,
        initial.control_revision,
        .{ .cancel = .{ .bytes = "displace-turn" } },
    );
    const after = (try service_b.workspaceWork(a, task, sliced.work)).value;
    try std.testing.expect(!after.terminal());
    try std.testing.expectEqual(null, fixture.service.residents.active);
    try std.testing.expectEqual(
        null,
        fixture.service.residents.owner(.{ .task = task, .work = sliced.work }),
    );
}

fn e18CrossServiceDisplacement() !void {
    try e18CrossServiceCustodyDisplacement();
    try e18CrossServiceTurnDisplacement();
}

const E18AdaptiveBoot = struct { driver: *evaluator.Driver, key: certification.Key };

fn e18OpenAdaptiveBoot(
    service: *Opened(FairFixture),
    a: std.mem.Allocator,
    image: @FieldType(native.discovery.Application, "image"),
    task: [16]u8,
    boot_id: [32]u8,
) !E18AdaptiveBoot {
    const owner = service.certifier.?;
    const input = try contracts.encodeOwned(u32, a, 0);
    const driver = try evaluator.Driver.open(
        service.allocator,
        service.roots.host(),
        image,
        .{ .initial_args = input },
        .{ .certified = .{
            .certifier = owner.certifierFor(.boot),
            .subject = .{ .task = task, .work = boot_id },
            .revision = 2,
        } },
    );
    errdefer expectCleanup(driver.destroy());
    errdefer if (driver.live()) expectCleanup(driver.discard());
    switch (try driver.beginAdvance(.none, 1)) {
        .ok => {},
        .refused => return error.AdvanceRefused,
    }
    const key = driver.custodyKey() orelse return error.NoSelection;
    return .{ .driver = driver, .key = key };
}

fn e18InstallPendingBoot(
    service: *Opened(FairFixture),
    task: [16]u8,
    boot_id: [32]u8,
    driver: *evaluator.Driver,
) !void {
    const idx = service.runnable.find(.{ .task = task }, 0) orelse return error.MissingRunnable;
    const BootPtr = @typeInfo(@TypeOf(service.runnable.items(.boot)[0])).optional.child;
    const BootSlot = @typeInfo(BootPtr).pointer.child;
    const pending = try service.allocator.create(BootSlot);
    pending.* = .{
        .allocator = service.allocator,
        .reaper = service.roots.reaper(),
        .key = @splat(0x15),
        .active = .{
            .task = task,
            .subject = .{ .preparation = boot_id },
            .execution_revision = 0,
            .driver = .{ .work = driver },
        },
    };
    service.runnable.items(.boot)[idx] = pending;
}

fn e18BootInvalidation(cancel: bool) !void {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const name = if (cancel) "e18-f15-cancel" else "e18-f15-msg";
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path(name));
    defer expectCleanup(namespace.close());
    var service_a = try fixture.open(&namespace, false);
    defer expectCleanup(service_a.close(a));
    var service_b = try fixture.open(&namespace, false);
    defer expectCleanup(service_b.close(a));
    const owner_a = service_a.certifier.?;
    const owner_b = service_b.certifier.?;
    defer owner_a.frozen = null;
    const task = try submit(&service_a, parent, "e18-f15", @as(u32, 0));
    const boot_id: [32]u8 = @splat(0x15);
    {
        try namespace.store.begin();
        defer namespace.store.rollback();
        try putBootSuccession(owner_a, task, boot_id, .preparing);
        try namespace.commit("test.e18-f15-boot");
    }
    fixture.application.controller = .{
        .source = fixture.application.image,
        .descriptor = "",
    };
    const source = service_a.roots.source();
    const prepared = try owner_a.host.derive(source.prepared, .core);
    defer expectCleanup(owner_a.host.releasePrepared(prepared));
    const pair = (try Certification.planned(owner_a.host, prepared)) orelse
        return error.MissingPair;
    try e18GraduatePair(&namespace, owner_a, pair);
    const estimate = (try owner_a.pairState(pair)).estimate;
    try e18PrimeAdaptive(owner_a, .{ .task = task, .work = boot_id }, pair, estimate);
    const boot = try e18OpenAdaptiveBoot(&service_a, a, fixture.application.image, task, boot_id);
    e18InstallPendingBoot(&service_a, task, boot_id, boot.driver) catch |err| {
        if (boot.driver.live()) expectCleanup(boot.driver.discard());
        expectCleanup(boot.driver.destroy());
        return err;
    };
    try std.testing.expectEqual(
        certification.request_stage.Role.boot,
        namespace.custody.get(boot.key).?,
    );
    try std.testing.expect(contracts.eql(boot.key, (try owner_a.selection(task)).?.key));
    if (cancel) {
        _ = try service_b.requestCancel(a, "e18-f15-stop", task, "stop");
    } else {
        _ = try service_b.message(a, "e18-f15-msg", task, 7);
    }
    if (service_a.runnable.find(.{ .task = task }, 0)) |slot| {
        if (slot < service_a.runnable.len)
            try std.testing.expectEqual(null, service_a.runnable.items(.boot)[slot]);
    }
    try std.testing.expect(!namespace.custody.contains(boot.key));
    try std.testing.expectEqual(null, try owner_b.selection(task));
}

test "native_certification. E18 F01 F15 cross-service displacement and boot invalidation" {
    try e18CrossServiceDisplacement();
    try e18BootInvalidation(false);
    try e18BootInvalidation(true);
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

const E18F23Mode = enum { different_request, non_request, refusal };
const E18F23Setup = struct { work: native.workspace.Work, pair: certification.Pair };

fn e18F23MutateStageOutcome(
    namespace: *native.Namespace,
    a: std.mem.Allocator,
    subject: certification.Subject,
) !void {
    const store = &namespace.store;
    var saved = (try certification.request_stage.load(a, store, subject)) orelse
        return error.MissingStage;
    defer saved.deinit();
    const mutated = try a.dupe(u8, saved.value.outcome.bytes);
    mutated[0] ^= 1;
    var next = saved.value;
    next.outcome = .{ .bytes = mutated };
    const body = try contracts.encodeOwned(certification.RequestStage, a, next);
    const addr = subject.task ++ subject.work.? ++ [1]u8{1};
    try store.begin();
    defer store.rollback();
    try store.putCertification(@backingInt(certification.Kind.request_stage), &addr, body);
    try namespace.commit("test.e18-f23-mutate");
}

fn e18F23StageNonRequest(
    service: *OwnerService,
    owned: *Owned,
    a: std.mem.Allocator,
) !E18F23Setup {
    const owner = service.certifier.?;
    const started = try startWorkspace(service, owned, a);
    _ = try drain(service);
    const pair = try rewrittenPair(a, owner);
    const work = (try service.workspaceWork(a, started.task, started.work)).value;
    const key = try owner.lease();
    const control: horos.data.invocation.Control = if (work.outcome_kind == .yielded)
        .resume_yield
    else
        .none;
    const basis = certification.request_stage.Basis.forWork(work, control);
    const body = try contracts.encodeOwned(certification.RequestStage, a, .{
        .task = started.task,
        .work = started.work,
        .revision = basis.revision,
        .control = basis.control,
        .control_revision = basis.control_revision,
        .image = @splat(2),
        .checkpoint = .{ .bytes = "cp" },
        .outcome = .{ .bytes = "req" },
        .trace = null,
        .outer = null,
        .guest_work = 1,
        .segment = null,
        .pair = .of(pair),
        .key = key,
        .record = .{ .bytes = "rec" },
    });
    const addr = started.task ++ started.work ++ [1]u8{1};
    try service.namespace.store.begin();
    defer service.namespace.store.rollback();
    try owner.adoptHold(started.task);
    try service.namespace.store.putCertification(
        @backingInt(certification.Kind.request_stage),
        &addr,
        body,
    );
    try owner.importFence(pair, .{});
    try service.namespace.commit("test.e18-f23-non-req");
    return .{ .work = work, .pair = pair };
}

fn e18F23StageRequest(
    service: *OwnerService,
    a: std.mem.Allocator,
    mutate: bool,
) !E18F23Setup {
    const owner = service.certifier.?;
    const task = (try service.submit(a, "e18-f23-parent", .{ 25, 5 })).receipt.task;
    const program = try workspaceQuestion(service, a, task, true);
    const started = try service.workspaceStart(a, "e18-f23-start", task, program, &.{}, .{});
    const id = started.receipt.workspace.?;
    _ = try drain(service);
    owner.hold = true;
    E17F18Defer.fired = false;
    owner.probe.comparing = E17F18Defer.deferOnce;
    defer owner.probe.comparing = null;
    const before = (try service.workspaceWork(a, task, id)).value;
    _ = try service.workspaceControl(
        a,
        "e18-f23-stage",
        task,
        id,
        before.execution_revision,
        before.control_revision,
        .advance,
    );
    try std.testing.expect(E17F18Defer.fired);
    const held = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.certification_deferred, held.blocker.?);
    const subject: certification.Subject = .{ .task = task, .work = id };
    var saved = (try certification.request_stage.load(a, &service.namespace.store, subject)) orelse
        return error.MissingStage;
    defer saved.deinit();
    const pair = saved.value.pair.toPair();
    if (mutate) try e18F23MutateStageOutcome(service.namespace, a, subject);
    try service.namespace.store.begin();
    defer service.namespace.store.rollback();
    try owner.importFence(pair, .{});
    try service.namespace.commit("test.e18-f23-fence");
    return .{ .work = held, .pair = pair };
}

fn e18F23Case(mode: E18F23Mode) !void {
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
    const setup = switch (mode) {
        .different_request => try e18F23StageRequest(&service, a, true),
        .refusal => try e18F23StageRequest(&service, a, false),
        .non_request => try e18F23StageNonRequest(&service, &owned, a),
    };
    const subject: certification.Subject = .{ .task = setup.work.task, .work = setup.work.id };
    try std.testing.expect(!try owner.suspected(subject));
    try std.testing.expect(try owner.fenced(setup.pair));
    owner.hold = true;
    e18ClearWorkBackoff(&service, setup.work.task, setup.work.id);
    if (mode == .refusal) evaluator.outcomes = .{ .kind = .needs_capacity, .times = 1 };
    defer evaluator.outcomes = .{};
    _ = try service.workspaceControl(
        a,
        "e18-f23-retry",
        setup.work.task,
        setup.work.id,
        setup.work.execution_revision,
        setup.work.control_revision,
        .advance,
    );
    if (mode == .refusal) try std.testing.expectEqual(@as(u32, 1), evaluator.outcomes.fired);
    const after = (try service.workspaceWork(a, setup.work.task, setup.work.id)).value;
    try std.testing.expectEqual(.certification_mismatch, after.blocker.?);
    try std.testing.expectEqual(.parked, after.schedule);
    try std.testing.expectEqual(null, after.current_occurrence);
    try std.testing.expectEqual(null, after.cut);
    try std.testing.expect(
        try certification.request_stage.present(&namespace.store, .of(subject, .work)),
    );
}

test "native_certification. E18 F23 deferred held mismatch holds CertificationMismatch" {
    try e18F23Case(.different_request);
    try e18F23Case(.non_request);
    try e18F23Case(.refusal);
}

test "native_certification. E18 F08 F11 F19 held task rearms fallback despite fenced drop" {
    const parent = std.testing.allocator;
    var fixture: FairFixture = undefined;
    try fixture.init(parent, &fairDeclarations());
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("e18-f08"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const source = service.roots.source();
    const prepared = try owner.host.derive(source.prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(prepared));
    const p2 = (try Certification.planned(owner.host, prepared)) orelse return error.MissingPair;
    var p1 = p2;
    p1.compiler[0] ^= 1;
    p1.code[0] ^= 1;
    const task = try submit(&service, parent, "e18-f08", @as(u32, 1));
    const dropped_key = try owner.lease();
    try owner.persistPendingDrop(.{ .task = task }, .{
        .pair = p1,
        .reason = .evidence_unavailable,
        .dropped = .{ .key = dropped_key, .bytes = 32 },
    });
    try std.testing.expect(try owner.pendingDrop(.{ .task = task }) != null);
    {
        try namespace.store.begin();
        defer namespace.store.rollback();
        try owner.importFence(p1, .{});
        try namespace.commit("test.e18-f08-fence");
    }
    try std.testing.expect(try owner.fenced(p1));
    try std.testing.expect(!try owner.fenced(p2));
    const Lifecycle = native.testing.lifecycle.Operations(fair.FairTypes, @TypeOf(service));
    if (service.residents.active != null) try Lifecycle.endActive(&service, .discard);
    hold_comparisons = 0;
    observeComparison(owner);
    owner.probe.verdict = trackComparison;
    defer {
        owner.probe.verdict = null;
        owner.probe.agreed = null;
    }
    const work = blk: for (0..16) |_| {
        switch (try service.pump(a)) {
            .work => |item| break :blk item,
            else => {},
        }
    } else return error.MissingWork;
    defer expectCleanup(service.completeWork(a, work, .not_sent));
    var saved = try service.task(a, task);
    defer saved.deinit();
    try std.testing.expectEqual(null, saved.value.blocker);
    try std.testing.expectEqual(.requested, saved.value.outcome_kind);
    try std.testing.expect(saved.value.current_occurrence != null);
    try std.testing.expectEqual(@as(u64, 1), hold_comparisons);
    try std.testing.expect(!contracts.eql(dropped_key, compared_key.?));
    try std.testing.expectEqual(null, try owner.pendingDrop(.{ .task = task }));
    const state = try owner.pairState(p2);
    try std.testing.expect(state.holds >= 1 and state.agreements >= 1);
    try std.testing.expectEqual(@as(u64, 0), state.omitted_publications);
}

fn e18F31RefusedDeferredCancel(use_advance: bool) !void {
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
    const held = try e17HoldDeferredCancel(&service, a);
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .site = .capsule, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    const reply = try service.workspaceCommand(a, "e18-f31-cut", held.task, .{
        .work = .{ .request_cut = .{
            .expected = .{
                .work = try workspace_support.workspaceRef(a, .work, held.id),
                .execution_revision = held.execution_revision,
                .control_revision = held.control_revision,
            },
            .level = .guest_cut,
        } },
    });
    try std.testing.expectEqual(.rejected, reply.disposition);
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    evaluator.kosmos_refusals = .{};
    const refused = (try service.workspaceWork(a, held.task, held.id)).value;
    try std.testing.expectEqual(.certification_deferred, refused.blocker.?);
    try std.testing.expectEqual(.deterministic, refused.cut.?.class.?);
    try std.testing.expect(!refused.cut.?.cancel);
    e18ClearWorkBackoff(&service, held.task, held.id);
    if (use_advance) {
        _ = try service.workspaceControl(
            a,
            "e18-f31-adv",
            held.task,
            held.id,
            refused.execution_revision,
            refused.control_revision,
            .advance,
        );
        const queued = (try service.workspaceWork(a, held.task, held.id)).value;
        try std.testing.expectEqual(.queued, queued.schedule);
        try std.testing.expectEqual(null, queued.blocker);
        try std.testing.expectEqual(null, queued.cut);
        try std.testing.expectEqual(held.execution_revision + 1, queued.execution_revision);
    }
    for (0..32) |_| {
        _ = try service.pump(a);
        const cur = (try service.workspaceWork(a, held.task, held.id)).value;
        if (cur.cancellation_applied and cur.cut == null) break;
    } else return error.WedgedDeferredCancel;
    const settled = (try service.workspaceWork(a, held.task, held.id)).value;
    try std.testing.expectEqual(null, settled.cut);
    try std.testing.expectEqual(null, settled.blocker);
    try std.testing.expect(settled.cancellation_applied);
    try std.testing.expectEqual(.requested, settled.outcome_kind);
    try std.testing.expectEqual(held.execution_revision + 2, settled.execution_revision);
    const kind = @backingInt(certification.Kind.request_stage);
    try std.testing.expectEqual(@as(usize, 0), (try namespace.store.certifications(a, kind)).len);
    try service.validateWorkspace(a, held.task);
}

test "native_certification. E18 F31 F34 blocking request_cut on deferred cancel abandons" {
    try e18F31RefusedDeferredCancel(false);
    try e18F31RefusedDeferredCancel(true);
}

const GuardRetry = enum { deferred, fenced, suspect, superseded };

fn deferredGuardRefusal(mode: GuardRetry, bad_bytes: bool) !void {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = &fixture.service;
    const a = fixture.arena.allocator();
    const owner = service.certifier.?;
    const store = &fixture.namespace.store;
    const started = try guardedQuestion(service, a, &fixture.roots);
    if (mode == .fenced) _ = try drain(service);
    _ = try suspendGuardReference(service, a, started);
    owner.hold = true;
    E17F18Defer.fired = false;
    owner.probe.comparing = E17F18Defer.deferOnce;
    defer owner.probe.comparing = null;
    try advanceWork(service, a, started, 1);
    try std.testing.expect(E17F18Defer.fired);
    const held = try fixture.work(started);
    try std.testing.expectEqual(.certification_deferred, held.blocker.?);
    const subject: certification.Subject = .{ .task = started.task, .work = started.work };
    const stage = certification.request_stage;
    var saved = try stage.load(a, store, subject) orelse return error.MissingStage;
    defer saved.deinit();
    try std.testing.expectEqual(held.control_revision, saved.value.control_revision);
    if (mode != .deferred) {
        try store.begin();
        defer store.rollback();
        try owner.importFence(saved.value.pair.toPair(), .{});
        try fixture.namespace.commit("test.guard-fence");
    }
    const suspect = mode == .suspect or mode == .superseded;
    try std.testing.expectEqual(suspect, try owner.suspected(subject));
    e18ClearWorkBackoff(service, started.task, started.work);
    evaluator.outcomes = .{
        .kind = if (bad_bytes) .undecodable else .needs_capacity,
        .times = 1,
    };
    defer evaluator.outcomes = .{};
    if (mode == .superseded) {
        _ = try pumpGuarded(service, a, started, "supersede", 1048576);
    } else try advanceWork(service, a, started, 2);
    try std.testing.expectEqual(1, evaluator.outcomes.fired);
    const after = try fixture.work(started);
    try std.testing.expectEqual(.parked, after.schedule);
    try std.testing.expectEqual(null, after.current_occurrence);
    try std.testing.expectEqual(held.execution_revision, after.execution_revision);
    try std.testing.expectEqual(
        held.control_revision + @intFromBool(mode == .superseded),
        after.control_revision,
    );
    if (mode == .fenced or mode == .suspect) {
        const expected: native.testing.state.Blocker = if (suspect)
            .certification_suspect
        else
            .certification_mismatch;
        try std.testing.expectEqual(expected, after.blocker.?);
        try std.testing.expectEqual(null, after.cut);
        var kept = try stage.load(a, store, subject) orelse return error.MissingStage;
        defer kept.deinit();
        var retired = saved.value;
        retired.control_revision = null;
        try std.testing.expect(contracts.eql(retired, kept.value));
    } else {
        try std.testing.expectEqual(.publication_refused, after.blocker.?);
        try std.testing.expectEqual(.deterministic, after.cut.?.class.?);
        try std.testing.expect(!try stage.present(store, .of(subject, .work)));
    }
    try service.validateWorkspace(a, started.task);
}

test "native_certification. guarded refusals keep suspect or mismatched stages on retry" {
    for (std.enums.values(GuardRetry)) |mode| for ([_]bool{ false, true }) |bad_bytes| {
        try deferredGuardRefusal(mode, bad_bytes);
    };
}

const GuardHistory = enum {
    absent,
    undecided,
    fenced,
    suspect,
    settled,
    imported,
    retired,
    miscompiled,
};

fn alterReference(observation: *native.kosmos.RuntimeObservation) void {
    native.testing.workspace_guards.observe_reference = null;
    observation.guest_work ^= 1;
}

fn guardDisagreementSetup(fixture: *SwitchFixture, history: GuardHistory) !Started {
    const service = &fixture.service;
    const owner = service.certifier.?;
    const store = &fixture.namespace.store;
    const a = fixture.arena.allocator();
    const started = try guardedQuestion(service, a, &fixture.roots);
    if (history != .suspect) _ = try drain(service);
    _ = try suspendGuardReference(service, a, started);
    owner.hold = true;
    if (history == .absent) return started;
    {
        owner.probe.replay_allocator = std.testing.failing_allocator;
        defer owner.probe.replay_allocator = null;
        try advanceWork(service, a, started, 1);
    }
    const held = try fixture.work(started);
    try std.testing.expectEqual(.certification_deferred, held.blocker.?);
    const subject: certification.Subject = .{ .task = started.task, .work = started.work };
    const stage = certification.request_stage;
    var saved = try stage.load(a, store, subject) orelse return error.MissingStage;
    defer saved.deinit();
    try std.testing.expectEqual(held.control_revision, saved.value.control_revision);
    e18ClearWorkBackoff(service, started.task, started.work);
    switch (history) {
        .absent => unreachable,
        .undecided => {},
        .miscompiled => owner.probe.verdict = mismatched,
        .fenced, .suspect, .retired, .imported => {
            try store.begin();
            defer store.rollback();
            if (history == .imported) {
                const parked = try stage.parkedStages(a, store, started.task);
                try stage.importParked(a, store, started.task, parked);
            } else try owner.importFence(saved.value.pair.toPair(), .{});
            try fixture.namespace.commit("test.guard-retry");
            try std.testing.expectEqual(history == .suspect, try owner.suspected(subject));
            if (history == .retired) {
                try advanceWork(service, a, started, 2);
                const row = try fixture.work(started);
                try std.testing.expectEqual(.certification_mismatch, row.blocker.?);
            }
        },
        .settled => {
            const publisher = stage.Publisher.of(subject, .work);
            const run = store.request_holds.stages.getPtr(publisher) orelse
                return error.MissingComparison;
            try std.testing.expect(run.started and run.verdict == null);
            try std.testing.expectEqual(saved.value.key, run.key);
            run.verdict = .{ .mismatch = .{
                .key = run.key.raw(),
                .pair = saved.value.pair.toPair(),
                .step = 0,
                .field = .outcome,
            } };
            try std.testing.expect(owner.settledHoldMismatch(publisher, saved.value));
        },
    }
    return started;
}

fn guardedDisagreement(history: GuardHistory, supersede: bool) !void {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = &fixture.service;
    const store = &fixture.namespace.store;
    const a = fixture.arena.allocator();
    const started = try guardDisagreementSetup(&fixture, history);
    defer service.certifier.?.probe.verdict = null;
    const before = try fixture.work(started);
    const subject: certification.Subject = .{ .task = started.task, .work = started.work };
    const stages = certification.request_stage;
    const prior = try stages.parkedStages(a, store, started.task);
    const guards = native.testing.workspace_guards;
    guards.observe_reference = alterReference;
    defer guards.observe_reference = null;
    if (supersede) {
        _ = try pumpGuarded(service, a, started, "supersede", 1048576);
    } else try advanceWork(service, a, started, 3);
    try std.testing.expectEqual(null, guards.observe_reference);
    const after = try fixture.work(started);
    try std.testing.expectEqual(null, after.current_occurrence);
    try std.testing.expectEqual(.parked, after.schedule);
    try std.testing.expectEqual(before.execution_revision, after.execution_revision);
    const revision = before.control_revision + @intFromBool(supersede);
    try std.testing.expectEqual(revision, after.control_revision);
    const expected: ?native.testing.state.Blocker = if (supersede and history != .imported)
        null
    else switch (history) {
        .absent, .retired => null,
        .suspect => .certification_suspect,
        .undecided, .imported => .certification_incomplete,
        .fenced, .settled, .miscompiled => .certification_mismatch,
    };
    try std.testing.expectEqual(expected, after.blocker);
    const parked = try stages.parkedStages(a, store, started.task);
    try std.testing.expectEqual(@intFromBool(expected != null), parked.len);
    if (expected == null) {
        try std.testing.expectEqual(.diverged, after.guard.?.disposition);
    } else {
        try std.testing.expectEqual(.incomplete, after.guard.?.disposition);
        try std.testing.expectEqual(null, after.guard.?.reference_operation);
        try std.testing.expect(prior.len == 1);
        if (history == .imported) {
            try std.testing.expectError(
                error.PrivateStageUnavailable,
                stages.load(a, store, subject),
            );
        } else {
            var kept = try stages.load(a, store, subject) orelse return error.MissingStage;
            defer kept.deinit();
            try std.testing.expectEqual(null, kept.value.control_revision);
            try std.testing.expectEqual(prior[0].key, kept.value.key);
            if (history == .miscompiled)
                try std.testing.expect(try service.certifier.?.fenced(kept.value.pair.toPair()));
        }
    }
    try service.validateWorkspace(a, started.task);
}

test "native_certification. guarded disagreement preserves the current request decision" {
    for (std.enums.values(GuardHistory)) |history| for ([_]bool{ false, true }) |supersede| {
        if (history == .miscompiled and supersede) continue;
        errdefer std.debug.print("guard history {s}, supersede={}\n", .{
            @tagName(history),
            supersede,
        });
        try guardedDisagreement(history, supersede);
    };
}
