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
    try std.testing.expectEqual(certification.Id.of(chosen), stranded.outstanding);
    owner.frozen = 1000 * std.time.ns_per_s;
    const replacement = (try reselect(owner, adaptive_subject, pair, estimate)) orelse
        return error.SelectionStranded;
    try std.testing.expect(!contracts.eql(chosen, replacement));
    const balance = try owner.ledger(adaptive_subject.task);
    try std.testing.expectEqual(certification.Id.of(replacement), balance.outstanding);
    try std.testing.expectEqual(estimate, balance.reserved);
    try std.testing.expectEqual(stranded.selections + 1, balance.selections);
    try std.testing.expectEqual(stranded.spent, balance.spent);
    try std.testing.expectEqual(
        certification.Id.of(replacement),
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
        certification.Id.of(chosen),
        (try owner.ledger(adaptive_subject.task)).outstanding,
    );
    const certifier = owner.certifier();
    certifier.release.?(certifier.context, chosen);
    try std.testing.expectEqual(
        certification.Id.of(chosen),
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
        key: Certification.Key,
    ) anyerror!void {
        const self = of(context);
        self.surrendered += 1;
        if (self.failing) return error.OutOfMemory;
        return self.inner.surrender.?(self.inner.context, subject, key);
    }
    fn release(context: *anyopaque, key: Certification.Key) void {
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
    active_on_settle = start_service.?.active != null;
    start_fault += 1;
    return error.InjectedFault;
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
    try owner.retireAttempt(omitted_subject, key.toKey());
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
    const previous = try delegateBurst(service, any_pair);
    const id = certification.Id.of(previous);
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
        try std.testing.expectEqual(certification.Id.of(chosen), balance.outstanding);
        try std.testing.expectEqual(estimate, balance.reserved);
        try std.testing.expectEqual(1, balance.selections);
    }
    const source = first.roots.source();
    try settleSelected(&namespace, owners[0], source, adaptive_subject, chosen, pair);
    try retainLegacyReservation(&namespace, try owners[0].ledger(adaptive_subject.task));
    for (owners) |owner| {
        try std.testing.expect(!try owner.work(.due));
        const outstanding = try onlyJob(owner);
        try std.testing.expectEqual(0, outstanding.runs);
        try std.testing.expectEqual(chosen, outstanding.key.toKey());
        const balance = try owner.ledger(adaptive_subject.task);
        try std.testing.expectEqual(outstanding.key, balance.outstanding);
        try std.testing.expectEqual(estimate, balance.reserved);
        try std.testing.expectEqual(1, balance.selections);
        try expectBudget(owner, adaptive_subject);
    }
    try checkLegacyCharge(&namespace, owners[0], try onlyJob(owners[0]));
    try checkSharedWall(&namespace, owners, source, pair, slice_charge);
}

fn retainLegacyReservation(namespace: *native.Namespace, saved: certification.Ledger) !void {
    var balance = saved;
    balance.spent = balance.earned - balance.reserved;
    try namespace.store.begin();
    defer namespace.store.rollback();
    try namespace.store.putCertification(
        @backingInt(certification.Kind.ledger),
        &balance.task,
        std.mem.asBytes(&balance),
    );
    try namespace.commit("test.legacy-underfunded-first-slice");
}

fn checkLegacyCharge(
    namespace: *native.Namespace,
    owner: *certification.Owner,
    selected: certification.Job,
) !void {
    var legacy = selected;
    legacy.runs = 1;
    legacy.phase = .running;
    legacy.charged = legacy.estimate;
    var balance = try owner.ledger(legacy.task);
    balance.reserved -= legacy.estimate;
    balance.spent += legacy.estimate;
    try namespace.store.begin();
    try namespace.store.putCertification(
        @backingInt(certification.Kind.job),
        std.mem.asBytes(&legacy.key),
        std.mem.asBytes(&legacy),
    );
    try namespace.store.putCertification(
        @backingInt(certification.Kind.ledger),
        &legacy.task,
        std.mem.asBytes(&balance),
    );
    try namespace.commit("certification.test-legacy-charge");
    try std.testing.expect(try owner.work(.due));
    try std.testing.expect(!try owner.work(.due));
    const restored = try owner.ledger(legacy.task);
    try std.testing.expectEqual(balance.spent, restored.spent);
    try std.testing.expectEqual(legacy.estimate, restored.lost);
    try std.testing.expectEqual(legacy.key, restored.outstanding);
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
    const prepared = try owner.host.derive(source.prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(prepared));
    const arguments = try protean.contracts.encodeOwned(Types.Input, a, text("selected"));
    const resident = try owner.host.start(prepared, a, arguments);
    defer expectCleanup(owner.host.discardResident(resident));
    try Certification.arm(owner.host, resident, key);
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
        try std.testing.expectEqual(job.key.toKey(), slice.binding.key);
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
    try std.testing.expectEqual(null, try owner.evidence(a, .of(attempt.key)));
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
    try std.testing.expect(try hasEvidence(owner, .of(key)));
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
    try std.testing.expectEqual(1, try drain(service));
    try expectWithinWindow(owner, used.pair);
    const stats = try owner.statistics(a);
    try std.testing.expect(stats.probation_publications_compared <= stats.probation_publications);
}

test "native_certification. the count never exceeds the window" {
    try withGuestProgram(heldBesidePending);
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
    try std.testing.expectEqual(certification.Id.of(attempt.key), saved.value.key.?);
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
    const job = try jobRow(owner, .of(attempt.key)) orelse return error.MissingJob;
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
    _ = try (try driver.beginAdvance(.none, 256)).value();
    try std.testing.expect(!try (try driver.pumpCut(1)).value());
    if (probationary) {
        try freeProgramSlots(service, a);
    } else owner.frozen = owner.now() + 10 * slice_charge;
    try std.testing.expect(try (try driver.pumpCut(std.math.maxInt(u64))).value());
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
    _ = try (try driver.beginAdvance(.none, 256)).value();
    try std.testing.expect(try (try driver.pumpCut(std.math.maxInt(u64))).value());
    switch (try driver.publish(a, .{ .reply = "unsolicited" }, 0)) {
        .published => |publication| {
            a.free(publication.outcome);
            return error.ExpectedSemanticRefusal;
        },
        .refused => |refused| {
            try std.testing.expect(!certification.retryable(refused.cause()));
            const settlement = refused.settlement orelse return error.MissingSettlement;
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

fn attemptKey(attempt: native.testing.state.OpenAttempt) certification.Id {
    return .{ .issuer = attempt.issuer, .sequence = attempt.sequence };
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
    const key = attemptKey(parked.attempt);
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
        try std.testing.expect(!contracts.eql(attemptKey(kept), key));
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
    try std.testing.expect(contracts.eql(attemptKey(kept), attemptKey(parked.attempt)));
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

fn startCleanup(service: *OwnerService, a: std.mem.Allocator, task: [16]u8) !Started {
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const source = try native.source_records.encode(a, try workspace_sources.yieldingDisposal(
        &builder,
    ));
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
    const id = start.receipt.workspace.?;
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
    try std.testing.expect(service.namespace.attempt_keys.durable >= attempt.sequence);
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
    const pair = (try drivenPair(&service, &fixture, checkpoint, .parked)) orelse
        return error.MissingPair;
    const owner = service.certifier.?;
    try namespace.store.begin();
    try owner.importFence(pair, .{});
    try namespace.commit("certification.test-fence");
    const prior = try owner.pairState(pair);
    try std.testing.expectEqual(null, try drivenPair(&service, &fixture, checkpoint, .parked));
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
    try Certification.arm(owner.host, resident, key);
    const refused = owner.host.publish(resident, .{ .encoded = a }, .resume_yield, .{
        .quantum = 256,
        .checkpoint = .receipt,
    });
    if (refused) |published| {
        a.free(published.outcome.encoded);
        if (published.checkpoint) |checkpoint| a.free(checkpoint.state);
        return error.ExpectedSemanticRefusal;
    } else |err| try std.testing.expectEqual(error.InvalidState, native.kosmos.Scope.code(err));
    const bytes = (try Certification.takeRecord(owner.host, resident, a, key)).?;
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
    for (keys[0..limit]) |key| try std.testing.expect(try hasEvidence(owner, .of(key)));
    if (count > limit) {
        const id = certification.Overflow.id(.of(pair), limit + 1);
        const raw = (try namespace.store.certification(a, @backingInt(
            certification.Kind.overflow,
        ), &id)).?;
        defer a.free(raw);
        const row = std.mem.bytesToValue(certification.Overflow, raw);
        try std.testing.expectEqual(.probation_refusal_envelope, row.boundary);
        try std.testing.expectEqual(certification.Id.of(keys[limit]), row.key);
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
    for (refused) |key| try std.testing.expect(try hasEvidence(owner, .of(key)));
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
        const id = certification.Id.of(key);
        const raw = try namespace.store.certification(
            a,
            @backingInt(certification.Kind.overflow),
            &certification.Overflow.id(.of(pair), ordinal),
        ) orelse return error.MissingRefusalOverflow;
        defer a.free(raw);
        try std.testing.expectEqual(@sizeOf(certification.Overflow), raw.len);
        const row = std.mem.bytesToValue(certification.Overflow, raw);
        try std.testing.expectEqual(id, row.key);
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
        try std.testing.expect(try owner.evidence(a, id) == null);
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
    try std.testing.expectEqual(certification.Id.of(key), jobs[0].key);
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

fn interruptInitialRequest(owned: *Owned, a: std.mem.Allocator, fund: bool) !StagedQuestion {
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
    owner.probe.staged = failDrive;
    try std.testing.expectError(
        error.InjectedOwnerFailure,
        service.workspaceStart(a, "staged-question", task, program, &.{}, .{}),
    );
    const kind = @backingInt(certification.Kind.request_stage);
    const rows = try namespace.store.certifications(a, kind);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const stage = try protean.contracts.decodeOwned(certification.RequestStage, a, rows[0]);
    const key = stage.value.key orelse return error.MissingStagedEvidence;
    try std.testing.expect(stage.value.record.bytes.len != 0);
    try std.testing.expect(stage.value.outcome.bytes.len != 0);
    try std.testing.expect(stage.value.checkpoint.bytes.len != 0);
    return .{ .task = task, .program = program, .key = key };
}

var compared_key: ?certification.Id = null;

fn keepComparedKey(verdict: certification.Verdict) certification.Verdict {
    if (verdict == .agreement) compared_key = .of(verdict.agreement.key);
    return verdict;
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
    try owner.retireAttempt(subject, saved.key.toKey());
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
    compared_key = null;
    const owner = service.certifier.?;
    owner.probe.verdict = keepComparedKey;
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
        try ns.store.putCertification(kind, &(saved.task ++ staged.work), raw);
        try ns.commit("test.legacy-interrupted-start");
    }
    var ns = try native.Namespace.open(parent, std.testing.io, owned.path);
    defer expectCleanup(ns.close());
    var service = try owned.service(&ns);
    defer expectCleanup(service.close(parent));
    const remaining = try stages.parkedStages(a, &ns.store, saved.task);
    try std.testing.expectEqual(1, remaining.len);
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
    compared_key = null;
    owner.probe.verdict = keepComparedKey;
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

fn interruptWorkRequest(owned: *Owned, a: std.mem.Allocator) !InterruptedRequest {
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
        .continuation = .owner_scheduled,
    });
    const id = started.receipt.workspace.?;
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

test "native_certification. a work request retried after a crash compares its original attempt" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try interruptWorkRequest(&owned, a);
    var namespace = try native.Namespace.open(owned.parent, std.testing.io, owned.path);
    defer expectCleanup(namespace.close());
    var service = try owned.service(&namespace);
    defer expectCleanup(service.close(owned.parent));
    compared_key = null;
    service.certifier.?.probe.verdict = keepComparedKey;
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
}

test "native_certification. a work parked by a control before release takes its own hold" {
    var owned: Owned = undefined;
    try owned.init(std.testing.allocator);
    defer owned.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try interruptWorkRequest(&owned, a);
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
    compared_key = null;
    service.certifier.?.probe.verdict = keepComparedKey;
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

fn interruptSuspendedWork(owned: *Owned, a: std.mem.Allocator) !InterruptedRequest {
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
        .base_quantum = 1,
    });
    const suspended = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expect(suspended.outer_operation != null);
    try std.testing.expect(service.active != null);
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
        compared_key = null;
        staged_saves = 0;
        service.certifier.?.probe.verdict = keepComparedKey;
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
        const parent = std.testing.allocator;
        self.namespace = try native.Namespace.open(parent, std.testing.io, self.owned.path);
        errdefer expectCleanup(self.namespace.close());
        self.service = try self.owned.service(&self.namespace);
        errdefer expectCleanup(self.service.close(parent));
        const a = self.arena.allocator();
        self.task = (try self.service.submit(a, "parent", .{ 25, 5 })).receipt.task;
        self.program = try workspaceQuestion(&self.service, a, self.task, true);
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
    try std.testing.expect(try hasEvidence(owner, .of(key)));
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
    try std.testing.expectEqual(certification.Id.of(choice), reserved.outstanding);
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

const PlanHold = struct {
    var released: std.atomic.Value(bool) = .init(true);
    var entered: std.atomic.Value(u32) = .init(0);

    fn hold() void {
        _ = entered.fetchAdd(1, .acq_rel);
        for (0..1 << 36) |_| {
            if (released.load(.acquire)) return;
            std.atomic.spinLoopHint();
        }
    }
};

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

fn awaitPlanHold() !void {
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
    while (PlanHold.entered.load(.acquire) == 0) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
            return error.PlanBuildDidNotStart;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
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
    PlanHold.released.store(false, .release);
    PlanHold.entered.store(0, .release);
    native.testing.workspace_build.building = PlanHold.hold;
    defer native.testing.workspace_build.building = null;
    defer PlanHold.released.store(true, .release);
    const subject: native.workspace.Subject = .{ .task = task };
    service.preparations.current = subject;
    const pending = service.workspaceSpecialize(scratch, "specialize-held", task, program);
    service.preparations.current = null;
    try std.testing.expectError(error.PreparationPending, pending);
    _ = try service.preparations.advance();
    try awaitPlanHold();
    try advanceWork(service, scratch, peer, 0);
    try std.testing.expect(service.preparations.blocks(subject));
    try std.testing.expectEqual(builds, planBuilds(service));
    PlanHold.released.store(true, .release);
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
    const active = service.active orelse return error.MissingResident;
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
    const opened = (service.active orelse return error.MissingResident).driver;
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
    const kept = (service.active orelse return error.MissingResident).driver;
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

const SwitchHold = struct {
    var point: Switching.Point = .started;
    var released: std.atomic.Value(bool) = .init(true);
    var entered: std.atomic.Value(u32) = .init(0);

    fn hold(arrived: Switching.Point) void {
        if (arrived != point) return;
        _ = entered.fetchAdd(1, .acq_rel);
        for (0..1 << 36) |_| {
            if (released.load(.acquire)) return;
            std.atomic.spinLoopHint();
        }
    }

    fn arm(at: Switching.Point) void {
        point = at;
        entered.store(0, .release);
        released.store(false, .release);
        Switching.gate = hold;
    }

    fn disarm() void {
        released.store(true, .release);
        Switching.gate = null;
    }

    fn reached() !void {
        const io = std.testing.io;
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
        while (entered.load(.acquire) == 0) {
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
                return error.RealizationDidNotStart;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }
};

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
    SwitchHold.arm(.started);
    defer SwitchHold.disarm();
    try std.testing.expectError(
        error.PreparationPending,
        realizeDeferred(service, scratch, issuer, "approve-held", command),
    );
    try SwitchHold.reached();
    try std.testing.expect(service.realizations.blocks(issuer));
    try std.testing.expect(service.realizations.blocks(.{
        .task = agent.base.task,
        .work = agent.base.work,
    }));
    try advanceWork(service, scratch, peer, 0);
    try std.testing.expectEqualDeep(before, try fixture.work(agent.base));
    SwitchHold.released.store(true, .release);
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
    const driver = (service.active orelse return error.MissingResident).driver.work;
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
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const service = &fixture.service;
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    SwitchHold.arm(.publishing);
    defer SwitchHold.disarm();
    try std.testing.expectError(
        error.PreparationPending,
        realizeDeferred(service, scratch, issuer, "approve-shutdown", command),
    );
    try SwitchHold.reached();
    const job = try soleRealization(service);
    switch (order) {
        .closed_first => {
            service.realizations.close();
            SwitchHold.released.store(true, .release);
        },
        .queued_first => {
            SwitchHold.released.store(true, .release);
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
        SwitchHold.arm(.started);
        defer SwitchHold.disarm();
        try std.testing.expectError(
            error.PreparationPending,
            realizeDeferred(service, scratch, issuer, "approve-race", command),
        );
        try SwitchHold.reached();
        try applyRace(&fixture, race, agent);
        SwitchHold.released.store(true, .release);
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
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    SwitchHold.arm(.publishing);
    try std.testing.expectError(
        error.PreparationPending,
        realizeDeferred(&fixture.service, scratch, issuer, "approve-stopped", command),
    );
    try SwitchHold.reached();
    fixture.service.realizations.close();
    SwitchHold.disarm();
    try fixture.service.park(scratch);
    try fixture.reopen();
    try std.testing.expectEqualDeep(before, try fixture.work(agent.base));
    _ = try fixture.service.workspaceRealize(scratch, "approve-stopped", issuer.task, command);
    const after = try fixture.work(agent.base);
    try std.testing.expectEqual(before.realization_revision + 1, after.realization_revision);
}

fn releaseHoldLater(io: std.Io) void {
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 10_000;
    while (!SwitchHold.released.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) break;
        io.sleep(.fromMilliseconds(1), .awake) catch break;
    }
    SwitchHold.released.store(true, .release);
}

test "native_concurrency. a realization running at park is abandoned and switches after reopen" {
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const io = std.testing.io;
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    SwitchHold.arm(.started);
    defer SwitchHold.disarm();
    try std.testing.expectError(
        error.PreparationPending,
        realizeDeferred(&fixture.service, scratch, issuer, "approve-abandoned", command),
    );
    try SwitchHold.reached();
    const releaser = try std.Thread.spawn(.{}, releaseHoldLater, .{io});
    defer releaser.join();
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    try fixture.service.park(scratch);
    const parked = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    SwitchHold.disarm();
    try std.testing.expect(parked < 5_000);
    try fixture.reopen();
    try std.testing.expectEqualDeep(before, try fixture.work(agent.base));
    _ = try fixture.service.workspaceRealize(scratch, "approve-abandoned", issuer.task, command);
    const after = try fixture.work(agent.base);
    try std.testing.expectEqual(before.realization_revision + 1, after.realization_revision);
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

    fn preparing(_: [32]u8) void {
        ran(.preparation);
    }

    fn realizing(point: Switching.Point) void {
        if (point == .started) ran(.realization);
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
    const preparation = native.testing.preparation;
    var pool = preparation.Preparations.init(std.testing.allocator);
    defer pool.close();
    preparation.gate = JobThreads.preparing;
    defer preparation.gate = null;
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
    var fixture: SwitchFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const service = &fixture.service;
    const agent = try fixture.agent(0);
    const before = try fixture.work(agent.base);
    const command = try realizeCommand(scratch, before, agent.runtime);
    const issuer: native.workspace.Subject = .{ .task = agent.base.task };
    Switching.gate = JobThreads.realizing;
    defer Switching.gate = null;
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
            first.profile,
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
            .key = job.key.toKey(),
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
            .key = job.key.toKey(),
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
        try std.testing.expect(!contracts.eql(key.toKey(), issued.replay.key));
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
    try std.testing.expectEqual(target.key.toKey(), reissued.replay.key);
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
    var released: std.atomic.Value(bool) = .init(true);

    fn hold(_: verification_testing.Point) void {
        const io = std.testing.io;
        while (!released.load(.acquire)) io.sleep(.fromMilliseconds(1), .awake) catch return;
    }

    fn arm() void {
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
    try finishVerified(service, parent, task);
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
    try std.testing.expectEqual(later.key.toKey(), (try issuedRun(owner)).replay.key);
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
    try std.testing.expectEqual(key, closed.decided.incomplete.key);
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
    const host = try native.kosmos.Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 1 });
    var owned = true;
    defer if (owned) expectCleanup(host.destroy());
    const driver = try evaluator.Driver.openSelected(
        a,
        host.package(),
        fixture.application.image,
        .{ .initial_args = input },
        null,
        .parked,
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
    const key = attemptKey(parked.attempt);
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
    try std.testing.expect(!namespace.custody.contains(.{ key.issuer, key.sequence }));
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
        var manifest = try archive.prepare(a, &source.store, task, build);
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
    const key = attemptKey(parked.attempt);
    const owner = service.certifier.?;
    const prior = try owner.pairState(parkedPair(parked));
    _ = try requestParkedCut(&service, scratch, parked, held, "held-cut");
    const answered = try parkedWork(&service, scratch, parked);
    try std.testing.expectEqual(held.control_revision + 1, answered.control_revision);
    try std.testing.expect(answered.runtime_capsule != null);
    try std.testing.expect(contracts.eql(held.outer_operation, answered.outer_operation));
    try std.testing.expect(service.active.?.driver.work.attemptOpen());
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
    parked: Parked,
    work: native.workspace.Work,
    operation: []const u8,
) !void {
    _ = try service.workspaceRequestCut(scratch, operation, parked.task, .{
        .expected = .{
            .work = try workspace_support.workspaceRef(scratch, .work, parked.work),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .level = .outer_execution,
    });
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
    const key = attemptKey(attempt);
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
        try std.testing.expect(!contracts.eql(attemptKey(held), key));
    const job = try keyedJob(owner, a, key) orelse return error.SettlementLost;
    try std.testing.expectEqual(.refusal, job.outcome);
    try std.testing.expectEqual(prior.ordinal + 1, job.ordinal);
    try namespace.barrier();
    try std.testing.expect(!namespace.custody.contains(.{ key.issuer, key.sequence }));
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
    const key = attemptKey(parked.attempt);
    const before = try owner.ledger(parked.task);
    try std.testing.expectEqual(key, before.outstanding);
    try std.testing.expect(!ns.custody.contains(.{ key.issuer, key.sequence }));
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
    const key = attemptKey(parked.attempt);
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
    try std.testing.expect(!namespace.custody.contains(.{ key.issuer, key.sequence }));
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
    const key = attemptKey(parked.attempt);
    try std.testing.expect(namespace.custody.contains(.{ key.issuer, key.sequence }));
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
    try std.testing.expect(!namespace.custody.contains(.{ key.issuer, key.sequence }));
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
        const fresh = attemptKey(following.attempt);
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
    const id = certification.Id.of(fresh);
    try std.testing.expect(!contracts.eql(id, attemptKey(parked.attempt)));
    try std.testing.expect(contracts.eql((try owner.ledger(parked.task)).outstanding, id));
    const chosen = try owner.selection(parked.task) orelse return error.SelectionLost;
    try std.testing.expect(chosen.has_work != 0);
    try std.testing.expectEqual(parked.work, chosen.work);
    try std.testing.expect(contracts.eql(chosen.key, id));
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
    const key = attemptKey(parked.attempt);
    const owner = service.certifier.?;
    const pair = attemptPair(parked.attempt);
    const before = try owner.pairState(pair);
    evaluator.kosmos_refusals = .{
        .err = if (path == .capacity) error.Capacity else error.OutOfMemory,
        .site = .pump,
        .times = if (path == .capacity) 2 else 1,
    };
    defer evaluator.kosmos_refusals = .{};
    try std.testing.expectEqual(key, attemptKey(held.outer_operation.?.attempt.?));
    {
        KeyEvents.start();
        defer KeyEvents.stop();
        try s6cPumpQuantum(service, scratch, held, if (path == .suspend_turn) 1 else 1048576);
        var drops: u32 = 0;
        for (KeyEvents.entries.items) |entry|
            drops += @intFromBool(entry.event == .drop and contracts.eql(entry.key, key.toKey()));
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
        try std.testing.expect(contracts.eql(certification.Id.of(dropped.key), key));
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
            try std.testing.expect(contracts.eql(chosen.key, attemptKey(attempt)));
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
            try std.testing.expect(contracts.eql(chosen.key, attemptKey(attempt)));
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
    const driver = service.active.?.driver.work;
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
    const key = attemptKey(parked.attempt);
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
    const active = service.active orelse return error.MissingResident;
    const key = active.driver.work.slotKey() orelse return error.MissingAttempt;
    try std.testing.expectEqual(parked.attempt.issuer, key.issuer);
    try std.testing.expectEqual(parked.attempt.sequence, key.sequence);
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
        const key: certification.Key = .{ .issuer = held[0], .sequence = held[1] };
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
    const job = try queuedJob(owner, .of(key)) orelse return error.MissingRefusalJob;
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
    try std.testing.expectEqual(parked.attempt.issuer, dropped.key.issuer);
    try std.testing.expectEqual(parked.attempt.sequence, dropped.key.sequence);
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
    const key = attemptKey(parked.attempt);
    try workspace_support.expectKeyLinearity(&service, scratch);
    try std.testing.expect(!namespace.custody.contains(.{ key.issuer, key.sequence }));
    var named: usize = 0;
    for (try workspace_support.committedSlotKeys(&service, scratch)) |slot|
        named += @intFromBool(slot.issuer == key.issuer and slot.sequence == key.sequence);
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
    if (cold and service.active != null) try Lifecycle.endActive(&service, .discard);
    if (!cold) try std.testing.expect(service.active != null);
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
    if (service.active != null) try Lifecycle.endActive(&service, .discard);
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
    try std.testing.expect(service.active == null);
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

test "native_certification. L6 no refusal escapes the pump: guarded reference calls" {
    const sites = [_]evaluator.RefusalSite{
        .advance, .pump, .retain, .copy, .publish, .observe, .runtime,
    };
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
        fair.s6c_step_b.key = .{ chosen.key.issuer, chosen.key.sequence };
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

test "native_certification. live probation refusals restore capacity and upgrade rows" {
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
        const upgraded = try certification.PairState.fromRow(a, &namespace.store, raw[0..size]);
        try std.testing.expectEqual(certification.refusal_envelope, upgraded.pending_refusals);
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

fn seedLegacyExposureWindow(
    namespace: *native.Namespace,
    subject: certification.Subject,
    pair: certification.Pair,
    job: certification.Job,
    layout: enum { legacy, tagged_window, tagged_exposure, tagged },
) !void {
    const code: certification.Code = .of(pair);
    const work_bytes: [32]u8 = subject.work orelse @splat(0);
    const legacy_id = subject.task ++ work_bytes ++ std.mem.asBytes(&code).*;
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
    const second: certification.Id = .{
        .issuer = job.key.issuer,
        .sequence = job.key.sequence + 10,
    };
    try window.track(second, job.revision + 1);
    try namespace.store.begin();
    try namespace.store.putCertification(
        @backingInt(certification.Kind.exposure),
        if (layout == .tagged_exposure or layout == .tagged) &tagged else &legacy_id,
        std.mem.asBytes(&exposed),
    );
    try namespace.store.putCertification(
        @backingInt(certification.Kind.exposure_window),
        if (layout == .tagged_window or layout == .tagged) &tagged else &legacy_id,
        std.mem.asBytes(&window),
    );
    try namespace.commit("test.legacy-exposure-window");
}

test "native_certification. an incomplete legacy comparison keeps later jobs releasable" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("legacy-split"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const pair: certification.Pair = .{
        .artifact = @splat(0x41),
        .compiler = @splat(0x42),
        .code = @splat(0x43),
    };
    for (0..12) |i| {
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
        try seedLegacyExposureWindow(&namespace, subject, pair, job, switch (i / 3) {
            0 => .legacy,
            1 => .tagged_window,
            2 => .tagged_exposure,
            else => .tagged,
        });
        try namespace.store.begin();
        defer namespace.store.rollback();
        try owner.releaseExposure(job, false);
        try namespace.commit("test.incomplete");
        try std.testing.expectEqual(null, try owner.otherUnchecked(job));
        job.key.sequence += 10;
        job.revision += 1;
        try std.testing.expectEqual(@as(u64, 1), (try owner.otherUnchecked(job)).?.count);
        try namespace.store.begin();
        try owner.releaseExposure(job, true);
        try namespace.commit("test.agreed");
        const value = (try owner.exposure(subject, pair)).?;
        try std.testing.expectEqual(1, value.unchecked);
        try std.testing.expectEqual(4, value.first);
        try std.testing.expectEqual(4, value.last);
        try std.testing.expectEqual(null, try owner.otherUnchecked(job));
    }
}

fn accumulateLegacyUses(
    namespace: *native.Namespace,
    exposure: certification.Exposure,
    revisions: []const u64,
) !void {
    const tag: u8 = @intCast(exposure.has_work);
    const id = exposure.task ++ [1]u8{tag} ++ exposure.work ++ std.mem.asBytes(&exposure.pair).*;
    var value = exposure;
    value.uses += 1;
    for (revisions) |revision| {
        value.uses += 1;
        value.unchecked += 1;
        value.first = @min(value.first, revision);
        value.last = @max(value.last, revision);
    }
    try namespace.store.putCertification(
        @backingInt(certification.Kind.exposure),
        &id,
        std.mem.asBytes(&value),
    );
}

test "native_certification. later fixed uses subsume a stale legacy window without replay credit" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("later-fixed"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const pair: certification.Pair = .{
        .artifact = @splat(0x41),
        .compiler = @splat(0x42),
        .code = @splat(0x43),
    };
    const later = [_][]const u64{ &.{6}, &.{4}, &.{ 3, 7 } };
    for (0..9) |i| {
        const work: ?[32]u8 = switch (i % 3) {
            0 => null,
            1 => @splat(0),
            else => @splat(17),
        };
        const task: [16]u8 = @splat(@intCast(i + 1));
        const subject: certification.Subject = .{ .task = task, .work = work };
        const job: certification.Job = .{
            .key = .{ .issuer = 11, .sequence = i + 1 },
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
        try seedLegacyExposureWindow(&ns, subject, pair, job, .tagged_exposure);
        try ns.store.begin();
        defer ns.store.rollback();
        const revisions = later[i / 3];
        try accumulateLegacyUses(&ns, (try owner.exposure(subject, pair)).?, revisions);
        const prior = (try owner.exposure(subject, pair)).?;
        try owner.releaseExposure(job, true);
        try std.testing.expectEqual(null, try owner.replayCopies(job));
        try std.testing.expectEqualDeep(prior, (try owner.exposure(subject, pair)).?);
        try owner.activateController(task, @splat(18), work orelse @splat(19));
        const copy: certification.Subject = .{
            .task = task,
            .work = if (work == null) @splat(18) else null,
        };
        var value = (try owner.exposure(copy, pair)).?;
        try std.testing.expectEqual(prior.unchecked, value.unchecked);
        try std.testing.expectEqual(prior.first, value.first);
        try std.testing.expectEqual(prior.last, value.last);
        try owner.inheritExposure(copy, pair, &value, .{}, job);
        try owner.releaseExposure(job, true);
        try std.testing.expectEqual(prior.unchecked, (try owner.exposure(copy, pair)).?.unchecked);
    }
}

test "native_certification. replay distinguishes split windows with the same legacy key" {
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
        try seedLegacyExposureWindow(&namespace, split, pair, job, .tagged_exposure);
        try seedLegacyExposureWindow(&namespace, other, pair, sibling, .tagged);
        try settleTaggedSibling(owner, split, other, job, sibling);
        try namespace.store.begin();
        defer namespace.store.rollback();
        const ref = (try owner.replayCopies(job)) orelse return error.MissingReplayCopy;
        const bytes = try namespace.store.object(a, ref, null);
        defer a.free(bytes);
        var links = try protean.contracts.decodeOwned(certification.ExposureLinks, a, bytes);
        defer links.deinit();
        try std.testing.expectEqual(1, links.value.items.len);
        try std.testing.expectEqualDeep(split.work, links.value.items[0].work);
        try std.testing.expectEqual(1, links.value.items[0].rest.count);
        try std.testing.expectEqual(5, links.value.items[0].rest.first);
        try owner.releaseExposure(job, true);
        try std.testing.expectEqual(1, (try owner.exposure(split, pair)).?.unchecked);
        try std.testing.expectEqual(2, (try owner.exposure(other, pair)).?.unchecked);
        namespace.store.rollback();
        const tag: u8 = @intFromBool(other.work != null);
        const collision = task ++ [1]u8{tag} ++ @as([32]u8, @splat(0)) ++
            std.mem.asBytes(&job.pair).*;
        try namespace.store.begin();
        const kind = @backingInt(certification.Kind.exposure_window);
        try namespace.store.deleteCertification(kind, &collision);
        try std.testing.expectError(error.CorruptState, owner.releaseExposure(job, true));
        try accumulateLegacyUses(&namespace, (try owner.exposure(other, pair)).?, &.{6});
        try std.testing.expectError(error.CorruptState, owner.releaseExposure(job, true));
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

test "native_certification. putExposure migrates legacy exposure_window rows" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(a, std.testing.io, try fixture.path("legacy-win"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const task: [16]u8 = @splat(0x31);
    const pair1: certification.Pair = .{
        .artifact = @splat(0x41),
        .compiler = @splat(0x42),
        .code = @splat(0x43),
    };
    const pair2: certification.Pair = .{
        .artifact = @splat(0x51),
        .compiler = @splat(0x52),
        .code = @splat(0x53),
    };
    const sub: certification.Subject = .{ .task = task, .work = @splat(0x61) };
    const job1: certification.Job = .{
        .key = .{ .issuer = 11, .sequence = 1 },
        .pair = .of(pair1),
        .task = task,
        .has_work = 1,
        .work = sub.work.?,
        .image = @splat(0x71),
        .ordinal = 1,
        .revision = 4,
        .obligation = .adaptive,
        .outcome = .publication,
        .estimate = 1,
        .bytes = 1,
    };
    var job2 = job1;
    job2.key.sequence = 2;
    job2.pair = .of(pair2);
    try seedLegacyExposureWindow(&namespace, sub, pair1, job1, .legacy);
    try seedLegacyExposureWindow(&namespace, sub, pair2, job2, .legacy);
    try namespace.store.begin();
    var checked = (try owner.exposure(sub, pair1)).?;
    checked.uses +|= 1;
    try owner.putExposure(sub, pair1, checked);
    try owner.importFence(pair2, .{ .issuer = 12, .sequence = 1, .step = 1, .field = 1 });
    try namespace.commit("test.migrate-legacy-windows");
    try std.testing.expectEqual(@as(u64, 1), (try owner.otherUnchecked(job1)).?.count);
    try std.testing.expectEqual(@as(u64, 1), (try owner.otherUnchecked(job2)).?.count);
    try namespace.store.begin();
    try owner.releaseExposure(job1, true);
    try owner.releaseExposure(job2, true);
    try namespace.commit("test.release-migrated-windows");
    try std.testing.expectEqual(@as(u64, 1), (try owner.exposure(sub, pair1)).?.unchecked);
    try std.testing.expectEqual(@as(u64, 1), (try owner.exposure(sub, pair2)).?.unchecked);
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

        try seedLegacyExposureWindow(&namespace, subject, pair, job, .tagged_exposure);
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
    var value = (try owner.exposure(subject, pair)).?;
    var live = retired;
    live.key.issuer += 1;
    for (0..certification.probation) |index| {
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
    try std.testing.expectEqual(certification.probation + 2, value.unchecked);
    try std.testing.expectEqual(value.uses, value.unchecked);
    for (0..certification.probation) |index| {
        live.key.sequence = index + 1;
        live.revision = index + 6;
        try owner.releaseExposure(live, true);
    }
    const after = (try owner.exposure(subject, pair)).?;
    try std.testing.expectEqual(2, after.unchecked);
    try std.testing.expectEqual(4, after.first);
    try std.testing.expectEqual(5, after.last);
    try std.testing.expectEqual(null, try owner.otherUnchecked(retired));
}

test "native_certification. fixed coverage competes with equal split window totals" {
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
            .has_work = @intFromBool(split.work != null),
            .work = split.work orelse @splat(0),
            .image = @splat(0x71),
            .ordinal = 1,
            .revision = 4,
            .obligation = .probation,
            .outcome = .publication,
            .estimate = 1,
            .bytes = 1,
        };

        try seedLegacyExposureWindow(&namespace, split, pair, job, .tagged_exposure);
        try namespace.store.begin();
        defer namespace.store.rollback();
        var old = (try owner.exposure(split, pair)).?;
        const tag: u8 = @intFromBool(split.work != null);
        const id = task ++ [1]u8{tag} ++ old.work ++ std.mem.asBytes(&job.pair).*;
        var shadow: certification.ExposureWindow = .{
            .fixed = .{ .count = 2, .first = 4, .last = 5 },
        };
        var fresh = job;
        fresh.key.issuer += 2;
        try shadow.track(fresh.key, 6);
        try namespace.store.putCertification(
            @backingInt(certification.Kind.exposure_window),
            &id,
            std.mem.asBytes(&shadow),
        );
        try accumulateLegacyUses(&namespace, old, &.{6});
        old.has_work = @intFromBool(other.work != null);
        try owner.putExposure(other, pair, old);
        try std.testing.expectError(error.CorruptState, owner.replayCopies(job));
        try std.testing.expectError(error.CorruptState, owner.releaseExposure(job, true));
        try std.testing.expectEqual(2, (try owner.exposure(other, pair)).?.unchecked);
    }
}

test "native_certification. legacy key preserves evidence across both work tags" {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("old-tags"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    const layouts = std.enums.values(LegacyLayout);
    for (layouts, 0..) |layout, i| {
        if (layout.promotedOnly() or layout.orphaned()) continue;
        try legacyWorkTags(owner, @splat(@intCast(i * 2 + 1)), false, layout, .original);
        if (layout == .fixed or layout == .mixed or layout == .single or layout == .ping)
            try legacyWorkTags(owner, @splat(@intCast(i * 2 + 2)), true, layout, .original);
    }
    try warm(&service, a, certification.probation);
    _ = try drain(&service);
    for ([_]bool{ false, true }) |work| {
        for ([_]bool{ false, true }) |incomplete|
            try settleLegacyJob(&service, work, incomplete, true);
    }
}

const ForkWriter = enum {
    original,
    checked,
    fenced,
    moved_checked,
    moved_fenced,

    fn fencedByWriter(self: ForkWriter) bool {
        return self == .fenced or self == .moved_fenced;
    }
};

test "native_certification. settled fork promotion keeps archive counts valid" {
    try promotedForks(&.{.checked}, &.{.settled});
}

test "native_certification. independent fixed intervals survive a reused fork slot" {
    try promotedForks(&.{ .checked, .moved_checked }, &.{ .prior_equal, .prior_extends });
}

test "native_certification. promotion preserves replay across independent fixed intervals" {
    try promotedForks(&.{ .checked, .fenced }, &.{ .equal, .extends });
}

test "native_certification. retained own jobs survive a later publication in either order" {
    try promotedForks(&.{.checked}, &.{ .own_pending, .ordinary_pending, .mixed_pending });
}

test "native_certification. a folded inherited job clears only its linked revision" {
    try promotedForks(&.{.checked}, &.{ .copied_fixed, .copied_pending, .copied_incomplete });
}

test "native_certification. an orphan preserves ambiguous coverage across later uses" {
    try promotedForks(&.{.checked}, &.{ .shared_fixed, .shared_active });
    try promotedForks(&.{.checked}, &.{ .shared_retired, .retired_fixed });
}

test "native_certification. equal orphan ranges distinguish copies from independent uses" {
    try promotedForks(&.{.checked}, &.{ .equal_copy, .disposed_copy, .disposed_independent });
    try promotedForks(&.{.fenced}, &.{ .equal_copy, .equal_fixed });
}

test "native_certification. folded windows retain displaced publications" {
    try promotedForks(&.{.checked}, &.{ .folded, .folded_incomplete, .folded_active });
}

test "native_certification. root writes preserve a promoted single pending slot" {
    const layouts = [_]LegacyLayout{
        .prior_root, .prior_fixed, .checked_root, .unchecked_root, .reused,
    };
    try promotedForks(&.{ .checked, .moved_checked }, &layouts);
}

test "native_certification. relocated forks retain both sides of a root replay" {
    try promotedForks(&.{ .moved_checked, .moved_fenced }, &.{ .residual, .incomplete });
}

test "native_certification. promotions retain the publisher of each pending job" {
    try promotedForks(
        &.{ .checked, .fenced, .moved_checked, .moved_fenced },
        &.{ .single, .mixed },
    );
    try promotedForks(&.{.checked}, &.{.unrecorded});
}

test "native_certification. promoted fork metadata keeps the old replay window" {
    const layouts = [_]LegacyLayout{ .residual, .between, .fixed_after, .incomplete };
    try promotedForks(&.{ .checked, .fenced }, &layouts);
}

fn promotedForks(writers: []const ForkWriter, modes: []const LegacyLayout) !void {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("promoted-fork"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    var index: u8 = 0;
    for (writers) |writer| for (modes) |mode| {
        index += 1;
        try legacyWorkTags(service.certifier.?, @splat(index), false, mode, writer);
        if (mode == .mixed or mode == .single or mode.promotedOnly() or
            mode == .own_pending or mode == .mixed_pending or mode == .shared_fixed or
            mode == .shared_active or mode.retired())
        {
            index += 1;
            try legacyWorkTags(service.certifier.?, @splat(index), true, mode, writer);
        }
    };
}

const LegacyLayout = enum {
    fixed,
    mixed,
    single,
    residual,
    fixed_after,
    incomplete,
    between,
    rejoined,
    settled,
    reused,
    reused_incomplete,
    prior_root,
    prior_fixed,
    checked_root,
    unchecked_root,
    unrecorded,
    ping,
    prior_equal,
    prior_extends,
    equal,
    extends,
    folded,
    folded_incomplete,
    folded_active,
    own_pending,
    ordinary_pending,
    mixed_pending,
    copied_fixed,
    copied_pending,
    copied_incomplete,
    shared_fixed,
    shared_active,
    shared_retired,
    retired_fixed,
    equal_copy,
    equal_fixed,
    disposed_copy,
    disposed_independent,

    fn retired(self: LegacyLayout) bool {
        return self == .shared_retired or self == .retired_fixed;
    }

    fn orphaned(self: LegacyLayout) bool {
        return switch (self) {
            .own_pending, .ordinary_pending, .mixed_pending, .copied_fixed => true,
            .copied_pending, .copied_incomplete, .shared_fixed, .shared_active => true,
            .shared_retired, .retired_fixed, .equal_copy, .equal_fixed => true,
            .disposed_copy, .disposed_independent => true,
            else => false,
        };
    }

    fn reusesSlot(self: LegacyLayout) bool {
        return switch (self) {
            .reused, .reused_incomplete, .prior_root, .prior_fixed => true,
            .prior_equal, .prior_extends, .checked_root, .unchecked_root => true,
            else => false,
        };
    }

    fn promotedOnly(self: LegacyLayout) bool {
        return switch (self) {
            .equal, .extends, .folded, .folded_incomplete, .folded_active => true,
            else => false,
        };
    }
};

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

const Evolution = enum {
    independent,
    independent_later,
    disposed_later,
    unpromoted,
    unpromoted_fixed,
    residual_later,
    residual_earlier,
    root_later,
    root_first,
    root_extended,
    root_credited,
    shared_fixed,
    shared_checked,
    separate_fixed,

    fn independentUse(self: Evolution) bool {
        return self == .independent or self == .independent_later;
    }

    fn rootGrew(self: Evolution) bool {
        return self == .root_first or self == .root_later or self == .root_extended;
    }

    fn residualGrew(self: Evolution) bool {
        return self == .residual_earlier or self == .residual_later;
    }
};

test "native_certification. independent marked siblings keep distinct publications" {
    try evolveCoverage(&.{ .independent, .independent_later });
}

test "native_certification. a retired job cannot clear a longer independent sibling" {
    try evolveCoverage(&.{.disposed_later});
}

test "native_certification. an inherited window links before root promotion" {
    try evolveCoverage(&.{ .unpromoted_fixed, .unpromoted });
}

test "native_certification. an inherited window survives later residual use" {
    try evolveCoverage(&.{ .residual_later, .residual_earlier });
}

test "native_certification. a residual inherits both generations of pending jobs" {
    try evolveCoverage(&.{ .root_later, .root_first, .root_extended, .root_credited });
}

test "native_certification. fixed overlap survives materialization before activation" {
    try evolveCoverage(&.{ .shared_checked, .shared_fixed, .separate_fixed });
}

fn evolveCoverage(modes: []const Evolution) !void {
    const a = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var ns = try native.Namespace.open(a, std.testing.io, try fixture.path("evolve"));
    defer expectCleanup(ns.close());
    var service = try fixture.open(&ns, false);
    defer expectCleanup(service.close(a));
    const owner = service.certifier.?;
    var index: u8 = 0;
    for (modes) |mode| for ([_]bool{ true, false }) |agreed| {
        index += 1;
        var job = forkPublication(@splat(index), null);
        job.revision = if (mode == .unpromoted_fixed) 2 else 1;
        try ns.store.begin();
        defer ns.store.rollback();
        switch (mode) {
            .shared_fixed, .shared_checked, .separate_fixed => {
                try activateShared(owner, job, mode, agreed);
            },
            else => try settleEvolution(owner, job, mode, agreed),
        }
    };
}

pub fn seedShared(
    owner: *certification.Owner,
    job: certification.Job,
    mode: Evolution,
) !void {
    const task = job.task;
    const pair = job.pair.toPair();
    const root: certification.Subject = .{ .task = task };
    const zero: certification.Subject = .{ .task = task, .work = @splat(0) };
    var value: certification.Exposure = .{
        .task = task,
        .pair = job.pair,
        .uses = 2,
        .unchecked = 2,
        .first = 1,
        .last = 2,
    };
    if (mode == .separate_fixed) {
        value.uses += 1;
        try owner.putExposure(root, pair, value);
        value.uses -= 1;
        value.has_work = 1;
        value.inherited = 2;
        try owner.putExposure(zero, pair, value);
    } else {
        const key = task ++ value.work ++ std.mem.asBytes(&job.pair).*;
        try owner.namespace.store.putCertification(
            @backingInt(certification.Kind.exposure),
            &key,
            std.mem.asBytes(&value),
        );
        if (mode == .shared_checked) {
            var checked = (try owner.exposure(root, pair)).?;
            checked.uses += 1;
            try owner.putExposure(root, pair, checked);
        }
    }
}

fn activateShared(
    owner: *certification.Owner,
    job: certification.Job,
    mode: Evolution,
    reverse: bool,
) !void {
    const task = job.task;
    const pair = job.pair.toPair();
    const root: certification.Subject = .{ .task = task };
    const zero: certification.Subject = .{ .task = task, .work = @splat(0) };
    try seedShared(owner, job, mode);
    if (reverse) {
        try owner.activateController(task, @splat(0), @splat(16));
    } else try owner.activateController(task, @splat(16), @splat(0));
    const got = (try owner.exposure(if (reverse) zero else root, pair)).?;
    try std.testing.expectEqual(@as(u64, if (mode == .separate_fixed) 4 else 2), got.unchecked);
    try std.testing.expectEqual(1, got.first);
    try std.testing.expectEqual(2, got.last);
}

fn settleEvolution(
    owner: *certification.Owner,
    job: certification.Job,
    mode: Evolution,
    agreed: bool,
) !void {
    const independent = mode.independentUse();
    const retired = mode == .disposed_later;
    const root: certification.Subject = .{ .task = job.task };
    const zero: certification.Subject = .{ .task = job.task, .work = @splat(0) };
    const pair = job.pair.toPair();
    var next = job;
    next.key.sequence += 1;
    next.revision += 1;
    next.ordinal += 1;
    try writeEvolution(owner, job, next, mode);
    const copies = try owner.replayCopies(job);
    try std.testing.expectEqual(!independent and !retired, copies != null);
    if (copies != null) try expectLinkedRest(owner, job, mode);
    if (mode.rootGrew()) try std.testing.expect((try owner.replayCopies(next)) != null);
    if (mode == .root_later) try owner.releaseExposure(next, agreed);
    try owner.releaseExposure(job, agreed);
    if (mode == .root_first or mode == .root_extended) {
        try std.testing.expect((try owner.replayCopies(next)) != null);
        try owner.releaseExposure(next, agreed);
    }
    if (mode == .root_extended) {
        const last = laterJob(next);
        try std.testing.expectEqual(null, try owner.replayCopies(last));
        const held = (try owner.exposure(root, pair)).?;
        try std.testing.expectEqual(4, held.last);
        try owner.releaseExposure(last, true);
    }
    const own = (try owner.exposure(root, pair)).?;
    const other = (try owner.exposure(zero, pair)).?;
    const remain: u64 = if (agreed and !retired) 0 else if (mode.rootGrew()) 2 else 1;
    const fixed: u64 = @intFromBool(mode == .unpromoted_fixed);
    try std.testing.expectEqual(remain + fixed, own.unchecked);
    const separate: u64 = if (mode == .independent) 1 else 2;
    const extra: u64 = @intFromBool(mode.residualGrew() or mode == .root_credited);
    const count = if (independent or retired) separate else remain + fixed + extra;
    try std.testing.expectEqual(count, other.unchecked);
    try std.testing.expect(other.inherited <= other.unchecked);
    if (agreed and mode.residualGrew()) {
        const last: u64 = if (mode == .residual_earlier) 7 else 3;
        try std.testing.expectEqual(last, other.first);
        try std.testing.expectEqual(last, other.last);
    }
    if (agreed and fixed != 0) {
        try std.testing.expectEqual(1, other.first);
        try std.testing.expectEqual(1, other.last);
    }
    if (independent) try std.testing.expectEqual(1, other.suspect);
    if (!agreed and !independent and !retired) {
        try owner.activateController(job.task, @splat(18), @splat(0));
        try std.testing.expectEqual(count, (try owner.exposure(root, pair)).?.unchecked);
    }
}

fn expectLinkedRest(owner: *certification.Owner, job: certification.Job, mode: Evolution) !void {
    const a = owner.allocator;
    const ref = (try owner.replayCopies(job)) orelse return error.MissingReplayCopy;
    const bytes = try owner.namespace.store.object(a, ref, null);
    defer a.free(bytes);
    var links = try protean.contracts.decodeOwned(certification.ExposureLinks, a, bytes);
    defer links.deinit();
    try std.testing.expectEqual(1, links.value.items.len);
    const link = links.value.items[0];
    try std.testing.expectEqualDeep(@as([32]u8, @splat(0)), link.work.?);
    var expected: certification.Unchecked = .{};
    if (mode.rootGrew()) expected.add(2);
    if (mode == .unpromoted_fixed) expected.add(1);
    if (mode == .residual_earlier) expected.add(7);
    if (mode == .residual_later or mode == .root_credited) expected.add(3);
    try std.testing.expectEqualDeep(expected, link.rest);
}

fn laterJob(job: certification.Job) certification.Job {
    var later = job;
    later.key.sequence += 1;
    later.revision = 4;
    later.ordinal += 1;
    return later;
}

fn writeEvolution(
    owner: *certification.Owner,
    job: certification.Job,
    next: certification.Job,
    mode: Evolution,
) !void {
    const store = &owner.namespace.store;
    const old = job.task ++ job.work ++ std.mem.asBytes(&job.pair).*;
    const root = job.task ++ [1]u8{0} ++ job.work ++ std.mem.asBytes(&job.pair).*;
    const window = @backingInt(certification.Kind.exposure_window);
    var saved: certification.ExposureWindow = .{ .fixed = .{} };
    if (mode == .unpromoted_fixed) saved.fixed.add(1);
    try saved.track(job.key, job.revision);
    try store.putCertification(window, &old, std.mem.asBytes(&saved));
    if (mode != .disposed_later) try keepPublication(owner, job);
    var value: certification.Exposure = .{
        .task = job.task,
        .pair = job.pair,
        .uses = job.revision,
        .unchecked = job.revision,
        .first = 1,
        .last = job.revision,
    };
    const unpromoted = mode == .unpromoted or mode == .unpromoted_fixed;
    if (mode.independentUse()) {
        try promoteFork(owner, &old, value, .fenced);
        value.has_work = 1;
        if (mode == .independent_later) value.uses = 2;
        value.unchecked = value.uses;
        value.last = value.uses;
        return promoteFork(owner, &old, value, .fenced);
    }
    if (!unpromoted) value.uses += 1;
    if (mode == .residual_earlier) value.uses += 1;
    if (mode.rootGrew()) {
        try keepPublication(owner, next);
        var later: certification.ExposureWindow = .{ .fixed = .{} };
        later.fixed.add(1);
        try later.track(next.key, next.revision);
        if (mode == .root_extended) {
            const last = laterJob(next);
            try keepPublication(owner, last);
            try later.track(last.key, last.revision);
        }
        try store.putCertification(window, &root, std.mem.asBytes(&later));
        value.uses += 1;
        value.unchecked += 1;
        value.last = next.revision;
    }
    try writeSiblings(owner, value, mode, unpromoted);
}

fn writeSiblings(
    owner: *certification.Owner,
    before: certification.Exposure,
    mode: Evolution,
    unpromoted: bool,
) !void {
    const store = &owner.namespace.store;
    const old = before.task ++ before.work ++ std.mem.asBytes(&before.pair).*;
    const root = before.task ++ [1]u8{0} ++ before.work ++ std.mem.asBytes(&before.pair).*;
    const zero = before.task ++ [1]u8{1} ++ before.work ++ std.mem.asBytes(&before.pair).*;
    const exposure = @backingInt(certification.Kind.exposure);
    const key: []const u8 = if (unpromoted) &old else &root;
    var current = before;
    if (mode == .root_extended) {
        current.uses += 1;
        current.unchecked += 1;
        current.last = 4;
    }
    if (mode == .root_credited) current.uses += 1;
    try store.putCertification(exposure, key, std.mem.asBytes(&current));
    var value = before;
    if (mode == .root_credited) {
        value.uses += 1;
        value.unchecked += 1;
        value.last = 3;
    }
    value.has_work = 1;
    value.inherited = value.unchecked;
    if (mode == .disposed_later) {
        value.inherited = 0;
        value.uses = 2;
        value.unchecked = 2;
        value.last = 2;
    }
    if (mode.residualGrew()) {
        if (mode == .residual_earlier) value.uses -= 1;
        value.uses += 1;
        value.unchecked += 1;
        value.last = if (mode == .residual_earlier) 7 else 3;
    }
    try store.putCertification(exposure, &zero, std.mem.asBytes(&value));
}

fn legacyWorkTags(
    owner: *certification.Owner,
    task: [16]u8,
    reverse: bool,
    mode: LegacyLayout,
    writer: ForkWriter,
) !void {
    const root: certification.Subject = .{ .task = task };
    const zero: certification.Subject = .{ .task = task, .work = @splat(0) };
    const first = if (mode == .ordinary_pending)
        certification.Subject{ .task = task, .work = @splat(17) }
    else if (reverse) zero else root;
    const other = if (reverse) root else zero;
    const job = forkPublication(task, first.work);
    const pair = job.pair.toPair();
    try seedLegacyExposureWindow(owner.namespace, first, pair, job, .legacy);
    const store = &owner.namespace.store;
    try store.begin();
    defer store.rollback();
    if (mode.orphaned()) return orphanHistory(owner, job, mode, writer);
    if (mode.promotedOnly()) return checkOverlap(owner, job, other, mode, writer);
    switch (mode) {
        .ping => return checkLegacyPing(owner, job),
        .unrecorded => return checkUnrecorded(owner, job, other, writer),
        .fixed, .mixed, .single => {},
        else => return checkLegacyResidual(owner, job, mode, writer),
    }
    if (mode == .fixed) {
        const id = task ++ job.work ++ std.mem.asBytes(&job.pair).*;
        try store.deleteCertification(@backingInt(certification.Kind.exposure_window), &id);
    } else {
        try checkLegacyJobs(owner, job, mode == .mixed, writer);
    }
    try owner.importFence(pair, .{ .issuer = 7, .sequence = 1, .step = 1, .field = 2 });
    try std.testing.expect(try owner.suspected(first));
    const fenced = mode == .fixed or (mode == .mixed and writer.fencedByWriter());
    try std.testing.expectEqual(fenced, try owner.suspected(other));
    const left = (try owner.exposure(first, pair)).?;
    try std.testing.expectEqual(@as(u64, if (mode == .fixed) 2 else 1), left.unchecked);
    try std.testing.expectEqual(4, left.first);
    try std.testing.expectEqual(@as(u64, if (mode == .fixed) 5 else 4), left.last);
    if (mode == .fixed) {
        const inherited = (try owner.exposure(other, pair)).?;
        try std.testing.expectEqual(2, inherited.unchecked);
        try std.testing.expectEqual(2, inherited.inherited);
        try std.testing.expectEqualDeep(left.witness, inherited.witness);
    }
    store.rollback();
    const restored = (try owner.exposure(first, pair)).?;
    try std.testing.expectEqual(2, restored.unchecked);
    try std.testing.expect(!try owner.suspected(first));
    try std.testing.expect(!try owner.suspected(other));
}

fn keepPublication(owner: *certification.Owner, job: certification.Job) !void {
    try owner.namespace.store.putCertification(
        @backingInt(certification.Kind.job),
        std.mem.asBytes(&job.key),
        std.mem.asBytes(&job),
    );
}

fn orphanHistory(
    owner: *certification.Owner,
    first: certification.Job,
    mode: LegacyLayout,
    writer: ForkWriter,
) !void {
    var job = first;
    job.revision = switch (mode) {
        .copied_fixed, .copied_pending, .copied_incomplete => 4,
        .shared_retired, .retired_fixed => 4,
        .equal_fixed => 2,
        .shared_fixed, .shared_active => 5,
        else => 1,
    };
    const shared = mode == .shared_fixed or mode == .shared_active;
    const retired = mode.retired();
    const disposed = mode == .disposed_copy or mode == .disposed_independent;
    const inherited = mode == .copied_fixed or mode == .copied_pending or
        mode == .copied_incomplete;
    const mixed = mode == .mixed_pending;
    const id = job.task ++ job.work ++ std.mem.asBytes(&job.pair).*;
    var window: certification.ExposureWindow = .{ .fixed = .{} };
    if (shared or mode == .equal_fixed) window.fixed.add(1);
    if (shared) window.fixed.add(3);
    try window.track(job.key, job.revision);
    if (!retired and !disposed) try keepPublication(owner, job);
    var second = job;
    second.revision += 1;
    second.ordinal += 1;
    second.key.sequence += 1;
    second.has_work = 1 - job.has_work;
    if (retired or mixed) try window.track(second.key, second.revision);
    if (mixed) try keepPublication(owner, second);
    const store = &owner.namespace.store;
    try store.putCertification(
        @backingInt(certification.Kind.exposure_window),
        &id,
        std.mem.asBytes(&window),
    );
    const count: u64 = window.fixed.count + 1 + @as(u64, @intFromBool(mixed or retired));
    const old: certification.Exposure = .{
        .task = job.task,
        .has_work = if (inherited) 1 else job.has_work,
        .work = job.work,
        .pair = job.pair,
        .uses = count,
        .unchecked = count,
        .first = if (window.fixed.count != 0) 1 else job.revision,
        .last = if (mixed or retired) second.revision else job.revision,
        .inherited = @intFromBool(inherited),
    };
    try promoteFork(owner, &id, old, writer);
    if (disposed or mode == .equal_copy or mode == .equal_fixed)
        return equalOrphan(owner, old, job, mode, writer);
    try laterPublication(owner, old, job, second, mode);
}

fn equalOrphan(
    owner: *certification.Owner,
    old: certification.Exposure,
    job: certification.Job,
    mode: LegacyLayout,
    writer: ForkWriter,
) !void {
    const id = job.task ++ job.work ++ std.mem.asBytes(&job.pair).*;
    var twin = old;
    twin.has_work = 1;
    const copied = mode != .disposed_independent;
    twin.inherited = if (copied) old.unchecked else 0;
    if (writer == .fenced) {
        try promoteFork(owner, &id, twin, writer);
    } else {
        const key = job.task ++ [1]u8{1} ++ job.work ++ std.mem.asBytes(&job.pair).*;
        try owner.namespace.store.putCertification(
            @backingInt(certification.Kind.exposure),
            &key,
            std.mem.asBytes(&twin),
        );
    }
    const live = mode == .equal_copy or mode == .equal_fixed;
    try std.testing.expectEqual(live, (try owner.replayCopies(job)) != null);
    try owner.releaseExposure(job, true);
    for ([_]?[32]u8{ null, @splat(0) }) |work| {
        const subject: certification.Subject = .{ .task = job.task, .work = work };
        const value = (try owner.exposure(subject, job.pair.toPair())).?;
        try std.testing.expectEqual(old.unchecked - @intFromBool(live), value.unchecked);
        if (mode == .equal_fixed) {
            try std.testing.expectEqual(1, value.first);
            try std.testing.expectEqual(1, value.last);
        }
        try std.testing.expect(value.inherited <= value.unchecked);
        try std.testing.expectEqual(@as(u64, @intFromBool(writer == .fenced)), value.suspect);
    }
}

fn laterPublication(
    owner: *certification.Owner,
    old: certification.Exposure,
    job: certification.Job,
    second: certification.Job,
    mode: LegacyLayout,
) !void {
    const retired = mode.retired();
    const shared = retired or mode == .shared_fixed or mode == .shared_active;
    const mixed = mode == .mixed_pending;
    const copied = old.inherited != 0;
    const active = mode != .shared_fixed and mode != .copied_fixed and mode != .retired_fixed;
    const agreed = mode != .copied_incomplete;
    const pair = job.pair.toPair();
    var next = job;
    next.key.sequence += 2;
    next.ordinal += 2;
    next.has_work = old.has_work;
    next.revision = if (copied or mixed) 10 else if (shared) 7 else 3;
    try accumulateLegacyUses(owner.namespace, old, &.{next.revision});
    if (active) try trackLaterPublication(owner, old, next);
    const earlier = active and job.has_work != 0;
    if (earlier) try owner.releaseExposure(next, true);
    if (mixed) try owner.releaseExposure(second, true);
    if (shared) {
        const sibling = try owner.exposure(second.subject(), pair) orelse
            return error.MissingAmbiguousCoverage;
        try std.testing.expectEqual(2, sibling.unchecked);
        try std.testing.expectEqual(old.first, sibling.first);
        try std.testing.expectEqual(if (retired) @as(u64, 5) else 3, sibling.last);
    }
    try std.testing.expectEqual(copied, (try owner.replayCopies(job)) != null);
    if (!earlier and !copied and !retired) {
        const rest = try owner.otherUnchecked(job) orelse return error.MissingOwnReplay;
        try std.testing.expectEqual(next.revision, rest.last);
        try std.testing.expectEqual(@as(u64, if (shared) 3 else 1), rest.count);
    }
    try owner.releaseExposure(job, agreed);
    if (active and !earlier) try owner.releaseExposure(next, true);
    const remaining: u64 = @as(u64, @intFromBool(!active)) + @intFromBool(!agreed);
    const kept = (try owner.exposure(next.subject(), pair)).?;
    try std.testing.expectEqual(remaining + @as(u64, if (shared) 2 else 0), kept.unchecked);
    try std.testing.expect(kept.inherited <= kept.unchecked);
    if (copied) {
        const root = (try owner.exposure(job.subject(), pair)).?;
        try std.testing.expectEqual(@as(u64, @intFromBool(!agreed)), root.unchecked);
        if (remaining == 1)
            try std.testing.expectEqual(if (active) job.revision else 10, kept.first);
    }
    if (mixed) {
        const other = (try owner.exposure(second.subject(), pair)).?;
        try std.testing.expectEqual(0, other.unchecked);
    }
    if (shared) {
        try owner.importFence(pair, .{ .issuer = 7, .sequence = 1, .step = 1, .field = 2 });
        const sibling = (try owner.exposure(second.subject(), pair)).?;
        try std.testing.expectEqual(1, sibling.suspect);
        try std.testing.expectEqual(2, sibling.unchecked);
        try std.testing.expectEqual(old.first, sibling.first);
        try std.testing.expectEqual(if (retired) @as(u64, 5) else 3, sibling.last);
    }
}

fn trackLaterPublication(
    owner: *certification.Owner,
    old: certification.Exposure,
    next: certification.Job,
) !void {
    var later: certification.ExposureWindow = .{ .fixed = .{
        .first = old.first,
        .last = old.last,
        .count = old.unchecked,
    } };
    try later.track(next.key, next.revision);
    try keepPublication(owner, next);
    const tag = [1]u8{@intCast(old.has_work)};
    const key = old.task ++ tag ++ old.work ++ std.mem.asBytes(&old.pair).*;
    try owner.namespace.store.putCertification(
        @backingInt(certification.Kind.exposure_window),
        &key,
        std.mem.asBytes(&later),
    );
}

fn checkOverlap(
    owner: *certification.Owner,
    first: certification.Job,
    other: certification.Subject,
    mode: LegacyLayout,
    writer: ForkWriter,
) !void {
    const store = &owner.namespace.store;
    const id = first.task ++ first.work ++ std.mem.asBytes(&first.pair).*;
    const independent = mode == .equal or mode == .extends;
    var job = first;
    job.revision = if (independent) 1 else 2;
    if (!independent) job.has_work = 1 - first.has_work;
    var old: certification.Exposure = .{
        .task = first.task,
        .has_work = first.has_work,
        .pair = first.pair,
        .uses = job.revision,
        .unchecked = job.revision,
        .first = 1,
        .last = job.revision,
    };
    var window: certification.ExposureWindow = .{ .fixed = .{} };
    if (!independent) window.fixed.add(1);
    try window.track(job.key, job.revision);
    try store.putCertification(
        @backingInt(certification.Kind.job),
        std.mem.asBytes(&job.key),
        std.mem.asBytes(&job),
    );
    try store.putCertification(
        @backingInt(certification.Kind.exposure_window),
        &id,
        std.mem.asBytes(&window),
    );
    try promoteFork(owner, &id, old, writer);
    if (!independent) return checkFolded(owner, old, job, mode);
    old.has_work = 1 - first.has_work;
    if (mode == .extends) {
        old.uses = 2;
        old.unchecked = 2;
        old.last = 2;
    }
    const tag = [1]u8{@intCast(old.has_work)};
    const key = old.task ++ tag ++ old.work ++ std.mem.asBytes(&old.pair).*;
    const kind = @backingInt(certification.Kind.exposure);
    try store.putCertification(kind, &key, std.mem.asBytes(&old));
    try std.testing.expectEqual(null, try owner.replayCopies(job));
    try owner.releaseExposure(job, true);
    const pair = first.pair.toPair();
    try std.testing.expectEqualDeep(old, (try owner.exposure(other, pair)).?);
    try std.testing.expectEqual(0, (try owner.exposure(first.subject(), pair)).?.unchecked);
}

fn checkFolded(
    owner: *certification.Owner,
    old: certification.Exposure,
    job: certification.Job,
    mode: LegacyLayout,
) !void {
    const store = &owner.namespace.store;
    const pair = job.pair.toPair();
    const later: certification.Subject = .{
        .task = old.task,
        .work = if (old.has_work == 0) null else old.work,
    };
    try accumulateLegacyUses(owner.namespace, old, &.{10});
    if (mode == .folded_active) {
        var window: certification.ExposureWindow = .{
            .fixed = .{ .first = 1, .last = 2, .count = 2 },
        };
        var fresh = job;
        fresh.has_work = old.has_work;
        fresh.key.sequence += 1;
        fresh.revision = 10;
        fresh.ordinal += 1;
        try window.track(fresh.key, fresh.revision);
        const tag = [1]u8{@intCast(old.has_work)};
        const key = old.task ++ tag ++ old.work ++ std.mem.asBytes(&old.pair).*;
        try store.putCertification(
            @backingInt(certification.Kind.exposure_window),
            &key,
            std.mem.asBytes(&window),
        );
    }
    const row = try owner.exposure(job.subject(), pair) orelse return error.MissingPublisher;
    try std.testing.expectEqual(1, row.unchecked);
    try std.testing.expectEqual(2, row.first);
    const agreed = mode != .folded_incomplete;
    try owner.releaseExposure(job, agreed);
    const settled = (try owner.exposure(job.subject(), pair)).?;
    try std.testing.expectEqual(@as(u64, @intFromBool(!agreed)), settled.unchecked);
    const kept = (try owner.exposure(later, pair)).?;
    try std.testing.expectEqual(2, kept.unchecked);
    try std.testing.expectEqual(3, kept.uses);
    try std.testing.expectEqual(1, kept.first);
    try std.testing.expectEqual(10, kept.last);
    try owner.importFence(pair, .{ .issuer = 7, .sequence = 1, .step = 1, .field = 2 });
    try std.testing.expectEqual(!agreed, try owner.suspected(job.subject()));
    try std.testing.expect(try owner.suspected(later));
}

fn checkUnrecorded(
    owner: *certification.Owner,
    job: certification.Job,
    other: certification.Subject,
    writer: ForkWriter,
) !void {
    const store = &owner.namespace.store;
    const pair = job.pair.toPair();
    const id = job.task ++ job.work ++ std.mem.asBytes(&job.pair).*;
    var value = (try owner.exposure(job.subject(), pair)).?;
    value.unchecked = 1;
    value.uses = 1;
    value.last = value.first;
    var window: certification.ExposureWindow = .{ .fixed = .{} };
    try window.track(job.key, job.revision);
    try store.putCertification(
        @backingInt(certification.Kind.exposure_window),
        &id,
        std.mem.asBytes(&window),
    );
    if (writer == .original) {
        try store.putCertification(
            @backingInt(certification.Kind.exposure),
            &id,
            std.mem.asBytes(&value),
        );
    } else try promoteFork(owner, &id, value, writer);
    try std.testing.expectEqual(null, try owner.exposure(other, pair));
    try std.testing.expectEqual(null, try owner.replayCopies(job));
}

fn checkLegacyJobs(
    owner: *certification.Owner,
    first: certification.Job,
    mixed: bool,
    writer: ForkWriter,
) !void {
    const pair = first.pair.toPair();
    if (writer != .original) {
        const old = first.task ++ first.work ++ std.mem.asBytes(&first.pair).*;
        const value = (try owner.exposure(first.subject(), pair)).?;
        try promoteFork(owner, &old, value, writer);
    }
    var second = first;
    if (mixed) second.has_work = 1 - first.has_work;
    second.key.sequence += 10;
    second.revision += 1;
    second.ordinal += 1;
    for ([_]certification.Job{ first, second }) |job| {
        try owner.namespace.store.putCertification(
            @backingInt(certification.Kind.job),
            std.mem.asBytes(&job.key),
            std.mem.asBytes(&job),
        );
    }
    try std.testing.expectEqual(null, try owner.replayCopies(second));
    if (mixed) {
        const original = (try owner.exposure(first.subject(), pair)).?;
        const other = (try owner.exposure(second.subject(), pair)).?;
        const checked = writer != .original and !writer.fencedByWriter();
        try std.testing.expectEqual(@as(u64, if (checked) 2 else 1), original.uses);
        try std.testing.expectEqual(1, other.uses);
        try std.testing.expectEqual(4, original.first);
        try std.testing.expectEqual(5, other.first);
        try std.testing.expectEqual(writer.fencedByWriter(), try owner.suspected(second.subject()));
        try std.testing.expectEqualDeep(original.witness, other.witness);
    }
    const rest = try owner.otherUnchecked(second);
    if (mixed) {
        try std.testing.expectEqual(null, rest);
        const boot = second.subject().work orelse @as([32]u8, @splat(3));
        try owner.activateController(first.task, @splat(2), boot);
        try std.testing.expect(try owner.replayCopies(second) != null);
    } else try std.testing.expectEqual(1, rest.?.count);
    try owner.releaseExposure(second, true);
}

fn promoteFork(
    owner: *certification.Owner,
    old: []const u8,
    exposure: certification.Exposure,
    writer: ForkWriter,
) !void {
    const store = &owner.namespace.store;
    var value = exposure;
    const id = value.task ++ [1]u8{@intCast(value.has_work)} ++ value.work ++
        std.mem.asBytes(&value.pair).*;
    if (writer == .moved_checked or writer == .moved_fenced) {
        const window = @backingInt(certification.Kind.exposure_window);
        const bytes = (try store.certification(owner.allocator, window, old)).?;
        defer owner.allocator.free(bytes);
        try store.putCertification(window, &id, bytes);
        try store.deleteCertification(window, old);
    }
    if (!writer.fencedByWriter()) {
        value.uses += 1;
    } else {
        value.suspect = 1;
        value.witness = .{ .issuer = 7, .sequence = 1, .step = 1, .field = 2 };
        const suspect = @backingInt(certification.Kind.suspect);
        try store.putCertification(suspect, &id, std.mem.asBytes(&value));
    }
    const kind = @backingInt(certification.Kind.exposure);
    try store.putCertification(kind, &id, std.mem.asBytes(&value));
    try store.deleteCertification(kind, old);
}

fn expectForkRows(owner: *certification.Owner, task: [16]u8, writer: ForkWriter) !void {
    const a = owner.allocator;
    var rows = try certification.Owner.storedExposures(a, &owner.namespace.store, task);
    defer rows.deinit(a);
    try std.testing.expectEqual(2, rows.items.len);
    try std.testing.expect(rows.items[0].has_work != rows.items[1].has_work);
    for ([_]?native.testing.state.Digest{ null, @splat(0) }) |work|
        try std.testing.expectEqual(writer.fencedByWriter(), try owner.suspected(.{
            .task = task,
            .work = work,
        }));
    const suspects = try owner.suspects(a);
    defer a.free(suspects);
    try std.testing.expectEqual(@as(usize, if (writer.fencedByWriter()) 2 else 0), suspects.len);
}

fn checkLegacyResidual(
    owner: *certification.Owner,
    first: certification.Job,
    mode: LegacyLayout,
    writer: ForkWriter,
) !void {
    const pair = first.pair.toPair();
    const root = first.subject();
    const residual: certification.Subject = .{ .task = first.task, .work = @splat(0) };
    const id = first.task ++ first.work ++ std.mem.asBytes(&first.pair).*;
    const store = &owner.namespace.store;
    var prior = (try owner.exposure(root, pair)).?;
    prior.has_work = 1;
    prior.inherited = if (mode == .residual or mode == .rejoined) 2 else 1;
    if (mode.reusesSlot()) return checkReusedSlot(owner, first, prior, mode, writer);
    if (mode == .settled) {
        prior.uses = 1;
        prior.unchecked = 0;
        prior.first = 0;
        prior.last = 0;
        try store.deleteCertification(@backingInt(certification.Kind.exposure_window), &id);
    }
    try store.putCertification(
        @backingInt(certification.Kind.exposure),
        &id,
        std.mem.asBytes(&prior),
    );
    if (mode == .settled) {
        if (writer != .original) try promoteFork(owner, &id, prior, writer);
        return expectSettledFork(owner, first.task, if (writer == .original) 1 else 2);
    }
    try store.putCertification(
        @backingInt(certification.Kind.job),
        std.mem.asBytes(&first.key),
        std.mem.asBytes(&first),
    );
    var second = first;
    second.key.sequence += 10;
    second.revision += 1;
    second.ordinal += 1;
    if (mode == .fixed_after or mode == .incomplete) {
        var window: certification.ExposureWindow = .{ .fixed = .{} };
        try window.track(first.key, first.revision);
        window.fixed.add(first.revision + 1);
        try store.putCertification(
            @backingInt(certification.Kind.exposure_window),
            &id,
            std.mem.asBytes(&window),
        );
    } else {
        try store.putCertification(
            @backingInt(certification.Kind.job),
            std.mem.asBytes(&second.key),
            std.mem.asBytes(&second),
        );
    }
    if (writer != .original) try promoteFork(owner, &id, prior, writer);
    if (mode != .fixed_after and mode != .incomplete) {
        const copies = try owner.replayCopies(second);
        try std.testing.expectEqual(mode != .between, copies != null);
    }
    if (mode == .rejoined) try owner.activateController(first.task, @splat(2), @splat(0));
    if (writer != .original) try expectForkRows(owner, first.task, writer);
    try checkLegacyAgreement(owner, first, residual, mode);
    if (writer != .original) try expectForkRows(owner, first.task, writer);
}

fn expectSettledFork(owner: *certification.Owner, task: [16]u8, uses: u64) !void {
    const store = &owner.namespace.store;
    var rows = try certification.Owner.storedExposures(owner.allocator, store, task);
    defer rows.deinit(owner.allocator);
    try std.testing.expectEqual(1, rows.items.len);
    try std.testing.expectEqual(uses, rows.items[0].uses);
    try std.testing.expectEqual(0, rows.items[0].unchecked);
    try std.testing.expectEqual(0, rows.items[0].inherited);
}

fn checkLegacyAgreement(
    owner: *certification.Owner,
    first: certification.Job,
    residual: certification.Subject,
    mode: LegacyLayout,
) !void {
    const a = owner.allocator;
    const rest = try owner.otherUnchecked(first) orelse return error.MissingReplayCopy;
    try std.testing.expectEqual(1, rest.count);
    try std.testing.expectEqual(5, rest.first);
    const copies = try owner.replayCopies(first) orelse return error.MissingReplayCopy;
    const bytes = try owner.namespace.store.object(a, copies, null);
    defer a.free(bytes);
    var links = try contracts.decodeOwned(certification.ExposureLinks, a, bytes);
    defer links.deinit();
    try std.testing.expectEqual(@as(usize, if (mode == .rejoined) 2 else 1), links.value.items.len);
    for (links.value.items) |link| {
        try std.testing.expect(link.work != null);
        if (mode == .between) {
            try std.testing.expectEqual(0, link.rest.count);
        } else try std.testing.expectEqualDeep(rest, link.rest);
    }
    try owner.releaseExposure(first, mode != .incomplete);
    const pair = first.pair.toPair();
    for ([_]certification.Subject{ first.subject(), residual }) |subject| {
        const row = (try owner.exposure(subject, pair)) orelse return error.MissingReplayCopy;
        if (mode == .between and subject.work != null) {
            try std.testing.expectEqual(0, row.unchecked);
        } else {
            const incomplete = mode == .incomplete;
            try std.testing.expectEqual(@as(u64, if (incomplete) 2 else 1), row.unchecked);
            try std.testing.expectEqual(@as(u64, if (incomplete) 4 else 5), row.first);
            try std.testing.expectEqual(5, row.last);
        }
        try std.testing.expect(row.inherited <= row.unchecked);
    }
}

fn checkLegacyPing(owner: *certification.Owner, job: certification.Job) !void {
    const store = &owner.namespace.store;
    const id = job.task ++ job.work ++ std.mem.asBytes(&job.pair).*;
    const pair = job.pair.toPair();
    const a = owner.allocator;
    var prior = (try owner.exposure(job.subject(), pair)).?;
    prior.suspect = 1;
    prior.witness = .{ .issuer = 7, .sequence = 1, .step = 1, .field = 2 };
    try store.deleteCertification(@backingInt(certification.Kind.exposure_window), &id);
    for ([_]certification.Kind{ .exposure, .suspect }) |kind|
        try store.putCertification(@backingInt(kind), &id, std.mem.asBytes(&prior));
    var samples: certification.Owner.Samples = .{};
    defer samples.suspects.deinit(a);
    defer samples.fences.deinit(a);
    for (0..2) |pass| {
        try std.testing.expect(try owner.suspected(.{ .task = job.task }));
        try std.testing.expect(try owner.suspected(.{ .task = job.task, .work = @splat(0) }));
        const stats = try owner.summary(a, &samples);
        try std.testing.expectEqual(2, stats.suspects);
        const suspects = try owner.suspects(a);
        defer a.free(suspects);
        try std.testing.expectEqual(2, suspects.len);
        try std.testing.expectEqualDeep(suspects, samples.suspects.items);
        try std.testing.expect(suspects[0].has_work != suspects[1].has_work);
        for (suspects) |value| {
            try std.testing.expectEqualDeep(prior.witness, value.witness);
            try std.testing.expectEqual(2, value.unchecked);
            try std.testing.expectEqual(4, value.first);
            try std.testing.expectEqual(5, value.last);
        }
        if (pass == 0) try owner.putExposure(job.subject(), pair, prior);
    }
}

fn checkReusedSlot(
    owner: *certification.Owner,
    first: certification.Job,
    fork: certification.Exposure,
    mode: LegacyLayout,
    writer: ForkWriter,
) !void {
    const store = &owner.namespace.store;
    var next = first;
    next.key.sequence += 1;
    next.ordinal += 1;
    next.has_work = 1;
    next.revision = 5;
    const id = next.task ++ next.work ++ std.mem.asBytes(&next.pair).*;
    var value = fork;
    value.unchecked = 1;
    value.first = next.revision;
    var window: certification.ExposureWindow = .{ .fixed = .{} };
    try window.track(next.key, next.revision);
    try store.putCertification(
        @backingInt(certification.Kind.exposure),
        &id,
        std.mem.asBytes(&value),
    );
    try store.putCertification(
        @backingInt(certification.Kind.exposure_window),
        &id,
        std.mem.asBytes(&window),
    );
    try store.putCertification(
        @backingInt(certification.Kind.job),
        std.mem.asBytes(&next.key),
        std.mem.asBytes(&next),
    );
    if (writer != .original) try promoteFork(owner, &id, value, writer);
    try rootBeforeAgreement(owner, first, mode);
    const pair = first.pair.toPair();
    const root = try owner.exposure(first.subject(), pair);
    try std.testing.expectEqual(null, try owner.replayCopies(next));
    const agreed = mode != .reused_incomplete;
    try owner.releaseExposure(next, agreed);
    try std.testing.expectEqualDeep(root, try owner.exposure(first.subject(), pair));
    const row = (try owner.exposure(next.subject(), next.pair.toPair())).?;
    try std.testing.expectEqual(@as(u64, if (writer == .original) 2 else 3), row.uses);
    try std.testing.expectEqual(@as(u64, @intFromBool(!agreed)), row.unchecked);
    try std.testing.expectEqual(0, row.inherited);
}

fn rootBeforeAgreement(
    owner: *certification.Owner,
    first: certification.Job,
    mode: LegacyLayout,
) !void {
    const root = first.subject();
    const pair = first.pair.toPair();
    var value: certification.Exposure = .{ .task = first.task, .pair = first.pair, .uses = 1 };
    switch (mode) {
        .prior_root, .prior_fixed, .prior_equal, .prior_extends => {
            if (mode != .prior_root) {
                value.first = if (mode == .prior_fixed) 6 else 5;
                value.last = if (mode == .prior_equal) 5 else 6;
                value.unchecked = value.last - value.first + 1;
                value.uses = value.unchecked;
            }
            const id = value.task ++ [1]u8{0} ++ value.work ++ std.mem.asBytes(&value.pair).*;
            try owner.namespace.store.putCertification(
                @backingInt(certification.Kind.exposure),
                &id,
                std.mem.asBytes(&value),
            );
        },
        .checked_root => try owner.putExposure(root, pair, value),
        .unchecked_root => try owner.inheritExposure(root, pair, &value, .{
            .first = 6,
            .last = 6,
            .count = 1,
        }, null),
        else => return,
    }
    try std.testing.expectEqualDeep(value, (try owner.exposure(root, pair)).?);
}

fn settleLegacyJob(service: anytype, work: bool, incomplete: bool, legacy: bool) !void {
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
    if (legacy) try installLegacySlot(owner, job);
    const before = (try owner.exposure(subject, pair)).?;
    const sibling = try owner.exposure(other, pair);
    try std.testing.expectEqual(1, before.unchecked);
    try std.testing.expectEqual(job.revision, before.first);
    if (work or !legacy) {
        try std.testing.expectEqual(null, sibling);
    } else {
        try std.testing.expectEqual(1, sibling.?.uses);
        try std.testing.expectEqual(0, sibling.?.unchecked);
    }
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

fn installLegacySlot(owner: *certification.Owner, job: certification.Job) !void {
    const store = &owner.namespace.store;
    const id = job.task ++ job.work ++ std.mem.asBytes(&job.pair).*;
    const current = job.task ++ [1]u8{@intCast(job.has_work)} ++ id[job.task.len..].*;
    var row = (try owner.exposure(job.subject(), job.pair.toPair())).?;
    row.has_work = 1;
    row.inherited = job.has_work;
    row.uses = 2;
    var window: certification.ExposureWindow = .{ .fixed = .{} };
    try window.track(job.key, job.revision);
    try store.begin();
    defer store.rollback();
    for ([_]certification.Kind{ .exposure, .exposure_window }) |kind|
        try store.deleteCertification(@backingInt(kind), &current);
    try store.putCertification(
        @backingInt(certification.Kind.exposure),
        &id,
        std.mem.asBytes(&row),
    );
    try store.putCertification(
        @backingInt(certification.Kind.exposure_window),
        &id,
        std.mem.asBytes(&window),
    );
    try owner.namespace.commit("test.adaptive-legacy-slot");
}

fn suffixJob(sequence: u64, revision: u64, work: bool) certification.Job {
    var job = forkPublication(@splat(81), null);
    job.key.sequence = sequence;
    job.ordinal = sequence;
    job.revision = revision;
    job.has_work = @intFromBool(work);
    return job;
}

fn retainForkJob(
    owner: *certification.Owner,
    window: *certification.ExposureWindow,
    job: certification.Job,
) !void {
    try keepPublication(owner, job);
    try window.track(job.key, job.revision);
}

fn oldWindow(
    owner: *certification.Owner,
    first: certification.Job,
    saved: certification.ExposureWindow,
) !void {
    const old = first.task ++ first.work ++ std.mem.asBytes(&first.pair).*;
    const kind = @backingInt(certification.Kind.exposure_window);
    try owner.namespace.store.putCertification(kind, &old, std.mem.asBytes(&saved));
}

fn writeTaggedFork(
    owner: *certification.Owner,
    value: certification.Exposure,
    window: ?certification.ExposureWindow,
) !void {
    const store = &owner.namespace.store;
    const id = value.task ++ [1]u8{@intCast(value.has_work)} ++
        value.work ++ std.mem.asBytes(&value.pair).*;
    const exposure = @backingInt(certification.Kind.exposure);
    try store.putCertification(exposure, &id, std.mem.asBytes(&value));
    if (window) |w| {
        const kind = @backingInt(certification.Kind.exposure_window);
        try store.putCertification(kind, &id, std.mem.asBytes(&w));
    }
}

const ForkSuffix = struct {
    credited: bool,
    pending: bool,
    grew: bool,
    fixed_tail: bool = false,

    fn write(self: ForkSuffix, owner: *certification.Owner) !void {
        const first = suffixJob(1, 1, false);
        var saved: certification.ExposureWindow = .{ .fixed = .{} };
        try saved.track(first.key, 1);
        if (!self.credited) try keepPublication(owner, first);
        try oldWindow(owner, first, saved);
        var window: certification.ExposureWindow = .{ .fixed = .{} };
        window.fixed.add(1);
        if (!self.credited) try retainForkJob(owner, &window, suffixJob(2, 3, false));
        if (self.pending) {
            try retainForkJob(owner, &window, suffixJob(3, 5, false));
        } else window.fixed.add(5);
        try writeTaggedFork(owner, .{
            .task = first.task,
            .pair = first.pair,
            .uses = 4,
            .unchecked = if (self.credited) 2 else 3,
            .first = 1,
            .last = 5,
        }, if (self.credited and !self.pending) null else window);
        var residual: certification.ExposureWindow = .{
            .fixed = .{ .first = 1, .last = 3, .count = 2 },
        };
        if (self.grew) for (4..6) |revision| {
            if (self.fixed_tail and revision == 5) {
                residual.fixed.add(revision);
            } else try retainForkJob(owner, &residual, suffixJob(revision, revision, true));
        };
        try writeTaggedFork(owner, .{
            .task = first.task,
            .has_work = 1,
            .pair = first.pair,
            .uses = if (self.grew) 5 else 3,
            .unchecked = if (self.grew) 4 else 2,
            .first = 1,
            .last = if (self.grew) 5 else 3,
            .inherited = 2,
        }, if (self.grew) residual else null);
    }

    fn check(self: ForkSuffix, owner: *certification.Owner, agree: bool) !void {
        const copied = suffixJob(2, 3, false);
        const later = suffixJob(3, 5, false);
        const task = copied.task;
        const pair = copied.pair.toPair();
        try self.write(owner);
        if (self.pending) {
            try std.testing.expectEqual(null, try owner.replayCopies(later));
            try owner.releaseExposure(later, true);
        }
        if (!self.credited) {
            const links = (try owner.replayCopies(copied)) orelse return error.LostCopiedJob;
            const a = owner.allocator;
            const bytes = try owner.namespace.store.object(a, links, null);
            defer a.free(bytes);
            var data = try contracts.decodeOwned(certification.ExposureLinks, a, bytes);
            defer data.deinit();
            try std.testing.expectEqual(1, data.value.items.len);
            var rest: certification.Unchecked = .{};
            rest.add(1);
            if (self.grew) {
                rest.add(4);
                rest.add(5);
            }
            try std.testing.expectEqualDeep(rest, data.value.items[0].rest);
            try owner.releaseExposure(copied, agree);
        }
        if (self.grew) for (4..6) |revision| {
            if (self.fixed_tail and revision == 5) continue;
            const job = suffixJob(revision, revision, true);
            try std.testing.expectEqual(null, try owner.replayCopies(job));
            try owner.releaseExposure(job, true);
        };
        const value = (try owner.exposure(.{ .task = task, .work = @splat(0) }, pair)).?;
        const keep = self.credited or !agree;
        var remaining: certification.Unchecked = .{};
        remaining.add(1);
        if (keep) remaining.add(3);
        if (self.fixed_tail) remaining.add(5);
        try std.testing.expectEqual(remaining.count, value.unchecked);
        try std.testing.expectEqual(remaining.first, value.first);
        try std.testing.expectEqual(remaining.last, value.last);
        const root = (try owner.exposure(.{ .task = task }, pair)).?;
        var expected: certification.Unchecked = .{};
        expected.add(1);
        if (!self.credited and !agree) expected.add(3);
        if (!self.pending) expected.add(5);
        try std.testing.expectEqual(expected.count, root.unchecked);
        try std.testing.expectEqual(expected.last, root.last);
    }
};

fn exerciseForkSuffix(credited: bool, pending: bool, grew: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("suffix");
    defer held.deinit();
    for ([_]bool{ false, true }) |fixed_tail| {
        if (fixed_tail and !grew) continue;
        const suffix: ForkSuffix = .{
            .credited = credited,
            .pending = pending,
            .grew = grew,
            .fixed_tail = fixed_tail,
        };
        for ([_]bool{ true, false }) |agree| {
            try held.namespace.store.begin();
            defer held.namespace.store.rollback();
            try suffix.check(held.service.certifier.?, agree);
        }
    }
}

test "native_certification. later fixed root use preserves the residual replay" {
    try exerciseForkSuffix(false, false, false);
    try exerciseForkSuffix(false, false, true);
}

test "native_certification. later root job stays separate from residual growth" {
    try exerciseForkSuffix(false, true, false);
    try exerciseForkSuffix(false, true, true);
}

test "native_certification. later job does not replace a credited fork use" {
    try exerciseForkSuffix(true, true, false);
    try exerciseForkSuffix(true, true, true);
}

test "native_certification. later fixed use does not replace a credited fork use" {
    try exerciseForkSuffix(true, false, false);
    try exerciseForkSuffix(true, false, true);
}

fn recordForkRevision(owner: *certification.Owner, task: [16]u8, revision: u64) !void {
    return recordForkClocks(owner, task, revision, @max(7, revision));
}

fn recordForkClocks(
    owner: *certification.Owner,
    task: [16]u8,
    revision: u64,
    residual: u64,
) !void {
    try recordForkAt(owner, task, revision, residual, .{});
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

fn checkForkRevision(held: *VerifierFixture, task: [16]u8, revision: ?u64) !void {
    const owner = held.service.certifier.?;
    var first = suffixJob(1, 1, false);
    first.task = task;
    var next = suffixJob(3, 5, false);
    next.task = task;
    const pair = first.pair.toPair();
    const child: certification.Subject = .{ .task = task, .work = @splat(0) };
    var saved: certification.ExposureWindow = .{ .fixed = .{} };
    try retainForkJob(owner, &saved, first);
    try oldWindow(owner, first, saved);
    var root: certification.ExposureWindow = .{ .fixed = .{} };
    root.fixed.add(1);
    try retainForkJob(owner, &root, next);
    try writeTaggedFork(owner, .{
        .task = task,
        .pair = first.pair,
        .uses = 4,
        .unchecked = 2,
        .first = 1,
        .last = 5,
    }, root);
    var later: certification.ExposureWindow = .{
        .fixed = .{ .first = 1, .last = 7, .count = 3 },
    };
    var pending = suffixJob(4, 6, true);
    pending.task = task;
    try retainForkJob(owner, &later, pending);
    try writeTaggedFork(owner, .{
        .task = task,
        .pair = first.pair,
        .has_work = 1,
        .uses = 6,
        .unchecked = 4,
        .inherited = 2,
        .first = 1,
        .last = 7,
    }, later);
    if (revision) |cut| try recordForkRevision(owner, task, cut);
    const copied = revision == 5;
    try std.testing.expectEqual(copied, try owner.replayCopies(next) != null);
    try owner.releaseExposure(next, true);
    try std.testing.expectEqual(
        if (copied) @as(u64, 3) else 4,
        (try owner.exposure(child, pair)).?.unchecked,
    );
    try std.testing.expect(try owner.replayCopies(first) != null);
}

test "native_certification. the activation revision distinguishes identical fork ranges" {
    var held: VerifierFixture = undefined;
    try held.init("cut");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    for ([_]?u64{ 3, 5, null }) |revision| {
        try held.namespace.store.begin();
        defer held.namespace.store.rollback();
        try checkForkRevision(&held, task, revision);
    }
}

const ForkGrowth = enum { none, root_check, target_check, root_fixed };

fn displacedFork(tagged: bool, agree: bool, growth: ForkGrowth) !void {
    var held: VerifierFixture = undefined;
    try held.init("displaced");
    defer held.deinit();
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const job = suffixJob(1, 4, true);
    const pair = job.pair.toPair();
    const child: certification.Subject = .{ .task = job.task, .work = @splat(0) };
    var saved: certification.ExposureWindow = .{ .fixed = .{} };
    try retainForkJob(owner, &saved, job);
    var value: certification.Exposure = .{
        .task = job.task,
        .pair = job.pair,
        .first = 1,
        .last = 1,
        .unchecked = 1,
        .uses = 1,
    };
    var source = value;
    switch (growth) {
        .none => {},
        .root_check => source.uses += 1,
        .target_check => value.uses += 1,
        .root_fixed => {
            source.uses += 1;
            source.unchecked += 1;
            source.last = 6;
        },
    }
    try writeTaggedFork(owner, source, null);
    value.has_work = 1;
    value.inherited = 1;
    if (!tagged) try oldWindow(owner, job, saved);
    try writeTaggedFork(owner, value, if (tagged) saved else null);
    const root = (try owner.exposure(.{ .task = job.task }, pair)).?;
    try std.testing.expectEqual(1, try certification.Owner.archiveOverlap(
        &held.namespace.store,
        root,
    ));
    try std.testing.expectEqual(null, try owner.replayCopies(job));
    const before = (try owner.exposure(child, pair)).?;
    try std.testing.expectEqual(2, before.unchecked);
    try std.testing.expectEqual(1, before.first);
    try std.testing.expectEqual(4, before.last);
    try owner.releaseExposure(job, agree);
    const after = (try owner.exposure(child, pair)).?;
    try std.testing.expectEqual(1, after.inherited);
    try std.testing.expectEqual(if (agree) @as(u64, 1) else 2, after.unchecked);
    try std.testing.expectEqual(if (agree) @as(u64, 1) else 4, after.last);
    try std.testing.expectEqualDeep(root, (try owner.exposure(.{ .task = job.task }, pair)).?);
    try std.testing.expectEqual(1, try certification.Owner.archiveOverlap(
        &held.namespace.store,
        root,
    ));
}

test "native_certification. a replaced legacy target retains its publication" {
    for (std.enums.values(ForkGrowth)) |growth| {
        try displacedFork(false, true, growth);
        try displacedFork(false, false, growth);
    }
    for ([_]bool{ false, true }) |fixed| {
        for ([_]bool{ false, true }) |grew| {
            try mixedDisplacement(fixed, true, grew);
            try mixedDisplacement(fixed, false, grew);
        }
        try retiredPromotion(false, fixed);
        try retiredPromotion(true, fixed);
    }
}

test "native_certification. a replaced tagged target retains its publication" {
    for (std.enums.values(ForkGrowth)) |growth| {
        try displacedFork(true, true, growth);
        try displacedFork(true, false, growth);
    }
}

fn mixedDisplacement(fixed: bool, copied_first: bool, grew: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("mixed-displaced");
    defer held.deinit();
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const child = suffixJob(1, 4, true);
    const parent = suffixJob(2, 5, false);
    const shared = suffixJob(3, 6, false);
    const pair = child.pair.toPair();
    const root: certification.Subject = .{ .task = child.task };
    const zero: certification.Subject = .{ .task = child.task, .work = @splat(0) };
    var saved: certification.ExposureWindow = .{ .fixed = .{} };
    try retainForkJob(owner, &saved, child);
    if (fixed) saved.fixed.add(1) else try retainForkJob(owner, &saved, parent);
    try oldWindow(owner, child, saved);
    var current: certification.ExposureWindow = .{ .fixed = .{} };
    try retainForkJob(owner, &current, shared);
    var value: certification.Exposure = .{
        .task = child.task,
        .pair = child.pair,
        .first = 6,
        .last = 6,
        .unchecked = 1,
        .uses = 1,
    };
    if (grew) {
        value.uses = 2;
        value.unchecked = 2;
        value.first = 2;
        current.fixed.add(2);
    }
    var origin = value;
    if (grew) {
        current.fixed.add(7);
        origin.uses += 1;
        origin.unchecked += 1;
        origin.last = 7;
    }
    try writeTaggedFork(owner, origin, current);
    value.has_work = 1;
    value.inherited = value.unchecked;
    try writeTaggedFork(owner, value, null);
    const links = try owner.replayCopies(shared);
    if (grew and links == null) return error.MissingCopiedPrefix;
    const before = (try owner.exposure(root, pair)).?;
    try std.testing.expectEqual(if (grew) @as(u64, 4) else 2, before.unchecked);
    const earliest: u64 = if (fixed) 1 else if (grew) 2 else 5;
    try std.testing.expectEqual(earliest, before.first);
    const target = (try owner.exposure(zero, pair)).?;
    const count = value.unchecked + 1 + @as(u64, @intFromBool(fixed));
    try std.testing.expectEqual(count, target.unchecked);
    try std.testing.expect(links != null);
    try std.testing.expectEqual(null, try owner.replayCopies(child));
    if (!fixed) try std.testing.expectEqual(null, try owner.replayCopies(parent));
    if (copied_first) try owner.releaseExposure(shared, true);
    try owner.releaseExposure(child, true);
    if (!fixed) try owner.releaseExposure(parent, true);
    if (!copied_first) try owner.releaseExposure(shared, true);
    for ([_]certification.Subject{ root, zero }) |subject| {
        const remaining = (try owner.exposure(subject, pair)).?;
        const retained: u64 = if (!grew) 0 else if (subject.work == null) 2 else 1;
        try std.testing.expectEqual(retained + @intFromBool(fixed), remaining.unchecked);
        if (remaining.unchecked == 0) continue;
        try std.testing.expectEqual(earliest, remaining.first);
        const last: u64 = if (!grew) 1 else if (subject.work == null) 7 else 2;
        try std.testing.expectEqual(last, remaining.last);
    }
}

fn retiredPromotion(work: bool, fixed: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("retired-promotion");
    defer held.deinit();
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const first = suffixJob(1, 1, work);
    const next = suffixJob(2, 3, work);
    const pair = first.pair.toPair();
    var saved: certification.ExposureWindow = .{ .fixed = .{} };
    try saved.track(first.key, 1);
    try oldWindow(owner, first, saved);
    var current: certification.ExposureWindow = .{ .fixed = .{} };
    current.fixed.add(1);
    if (!fixed) try retainForkJob(owner, &current, next);
    var value: certification.Exposure = .{
        .task = first.task,
        .pair = first.pair,
        .has_work = first.has_work,
        .first = 1,
        .last = 3,
        .unchecked = 2,
        .uses = 3,
    };
    try writeTaggedFork(owner, value, if (fixed) null else current);
    value.has_work = @intFromBool(!work);
    value.last = 1;
    value.unchecked = 1;
    value.uses = 1;
    try writeTaggedFork(owner, value, null);
    if (fixed) {
        try owner.activateController(first.task, @splat(7), @splat(8));
    } else {
        try std.testing.expectEqual(null, try owner.replayCopies(next));
        try owner.releaseExposure(next, true);
    }
    for ([_]?[32]u8{ null, @splat(0) }) |digest| {
        const subject: certification.Subject = .{ .task = first.task, .work = digest };
        const remaining = (try owner.exposure(subject, pair)).?;
        const grew = fixed and (digest != null) == work;
        try std.testing.expectEqual(if (grew) @as(u64, 2) else 1, remaining.unchecked);
        try std.testing.expectEqual(1, remaining.first);
        try std.testing.expectEqual(if (grew) @as(u64, 3) else 1, remaining.last);
    }
}

fn importedFork(live: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("inherited-root");
    defer held.deinit();
    const owner = held.service.certifier.?;
    const carried = suffixJob(2, 2, false);
    const later = suffixJob(4, 4, false);
    const pair = carried.pair.toPair();
    const root: certification.Subject = .{ .task = carried.task };
    const zero: certification.Subject = .{ .task = carried.task, .work = @splat(0) };
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    var old: certification.ExposureWindow = .{ .fixed = .{} };
    old.fixed.add(1);
    try old.track(carried.key, 2);
    if (live) try keepPublication(owner, carried);
    try oldWindow(owner, carried, old);
    var window: certification.ExposureWindow = .{ .fixed = .{ .first = 1, .last = 2, .count = 2 } };
    try retainForkJob(owner, &window, later);
    try writeTaggedFork(owner, .{
        .task = root.task,
        .pair = carried.pair,
        .uses = 4,
        .unchecked = 3,
        .first = 1,
        .last = 4,
        .inherited = 1,
    }, window);
    try writeTaggedFork(owner, .{
        .task = root.task,
        .has_work = 1,
        .pair = carried.pair,
        .uses = 2,
        .unchecked = 2,
        .first = 1,
        .last = 2,
        .inherited = 2,
    }, null);
    try std.testing.expectEqual(3, (try owner.exposure(root, pair)).?.unchecked);
    try std.testing.expectEqual(null, try owner.replayCopies(later));
    if (live) {
        try std.testing.expect(try owner.replayCopies(carried) != null);
        try owner.releaseExposure(carried, true);
    }
    try owner.releaseExposure(later, true);
    for ([_]certification.Subject{ root, zero }) |subject| {
        const value = (try owner.exposure(subject, pair)).?;
        const remaining: u64 = if (live) 1 else 2;
        try std.testing.expectEqual(remaining, value.unchecked);
        try std.testing.expectEqual(1, value.first);
        try std.testing.expectEqual(remaining, value.last);
    }
}

test "native_certification. imported roots keep the original fork with and without a job" {
    try importedFork(false);
    try importedFork(true);
}

fn compactShared(work: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("shared-capacity");
    defer held.deinit();
    const owner = held.service.certifier.?;
    const retired = suffixJob(1, 4, work);
    const pair = retired.pair.toPair();
    const zero: certification.Subject = .{ .task = retired.task, .work = @splat(0) };
    const root: certification.Subject = .{ .task = retired.task };
    const subject = if (work) zero else root;
    try seedLegacyExposureWindow(&held.namespace, subject, pair, retired, .legacy);
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    try fillSplitWindow(owner, subject, pair, retired);
    try owner.activateController(retired.task, @splat(0), @splat(16));
    const got = (try owner.exposure(zero, pair)).?;
    try std.testing.expectEqual(2, got.unchecked);
    try std.testing.expectEqual(4, got.first);
    try std.testing.expectEqual(5, got.last);
}

test "native_certification. compacting shared retired jobs preserves their overlap" {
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

const ForkOrigin = enum { controller, legacy, imported, disjoint };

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
        .controller, .legacy => count,
        .imported, .disjoint => 0,
    };
    try seedFixedCopy(owner, pair, root, zero, mode, count);
    const before = (try owner.exposure(root, pair)).?;
    try std.testing.expectEqual(count, before.unchecked);
    const prior = (try owner.exposure(zero, pair)).?;
    try std.testing.expectEqual(count, prior.unchecked);
    try std.testing.expectEqual(common, try certification.Owner.archiveOverlap(
        &held.namespace.store,
        before,
    ));
    const key = try selectStepsAt(&held.namespace, &held.service, zero, slice_charge, 8);
    const job = (try queuedJob(owner, .{ .issuer = key.issuer, .sequence = key.sequence })).?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const pending = (try owner.exposure(zero, pair)).?;
    try std.testing.expectEqual(count + 1, pending.unchecked);
    const rest = (try owner.otherUnchecked(job)) orelse return error.LostCoverage;
    try std.testing.expectEqual(count, rest.count);
    try std.testing.expectEqual(prior.first, rest.first);
    try std.testing.expectEqual(prior.last, rest.last);
    try std.testing.expectEqual(null, try owner.replayCopies(job));
    try owner.releaseExposure(job, agree);
    const after = (try owner.exposure(zero, pair)).?;
    try std.testing.expectEqual(count + @as(u64, @intFromBool(!agree)), after.unchecked);
    try std.testing.expectEqualDeep(before, (try owner.exposure(root, pair)).?);
    try std.testing.expectEqual(common, try certification.Owner.archiveOverlap(
        &held.namespace.store,
        before,
    ));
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
    if (mode == .legacy or mode == .disjoint) {
        const old = root.task ++ source.work ++ std.mem.asBytes(&source.pair).*;
        try ns.store.putCertification(
            @backingInt(certification.Kind.exposure),
            &old,
            std.mem.asBytes(&source),
        );
    } else try owner.putExposure(root, pair, source);
    switch (mode) {
        .controller => try owner.activateController(root.task, @splat(0), @splat(16)),
        .legacy => {
            var promoted = (try owner.exposure(root, pair)).?;
            promoted.uses += 1;
            try owner.putExposure(root, pair, promoted);
        },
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

test "native_certification. a legacy root and disjoint fixed import stay independent" {
    try publishAfterCopy(.disjoint, false);
}

fn promotedMixedFork(child_first: bool, agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("copied-mixed");
    defer held.deinit();
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const parent = suffixJob(1, 1, false);
    const child = suffixJob(2, 2, true);
    const pair = parent.pair.toPair();
    var saved: certification.ExposureWindow = .{ .fixed = .{} };
    try retainForkJob(owner, &saved, parent);
    try retainForkJob(owner, &saved, child);
    try oldWindow(owner, parent, saved);
    var row: certification.Exposure = .{
        .task = parent.task,
        .pair = parent.pair,
        .uses = 3,
        .unchecked = 2,
        .first = 1,
        .last = 2,
    };
    try writeTaggedFork(owner, row, null);
    row.has_work = 1;
    row.inherited = 2;
    row.uses = 2;
    try writeTaggedFork(owner, row, null);
    try std.testing.expect(try owner.replayCopies(parent) != null);
    try std.testing.expectEqual(null, try owner.replayCopies(child));
    if (child_first) try owner.releaseExposure(child, agree);
    try owner.releaseExposure(parent, true);
    const root = (try owner.exposure(parent.subject(), pair)).?;
    try std.testing.expectEqual(0, root.unchecked);
    if (!child_first) {
        try std.testing.expectEqual(1, (try owner.exposure(child.subject(), pair)).?.unchecked);
        try owner.releaseExposure(child, agree);
    }
    const copy = (try owner.exposure(child.subject(), pair)).?;
    try std.testing.expectEqual(@as(u64, @intFromBool(!agree)), copy.unchecked);
    try std.testing.expectEqual(0, try certification.Owner.archiveOverlap(
        &held.namespace.store,
        root,
    ));
}

test "native_certification. a checked root promotes each legacy publisher once after a fork" {
    try promotedMixedFork(false, true);
}

const CreditedFork = struct {
    fixed: bool = true,
    live: []const u64 = &.{3},
    credited: u64 = 2,
    own: u64 = 4,
    suffix: []const u64 = &.{ 6, 7 },
    fixed_tail: bool = false,

    fn exercise(self: CreditedFork, agree: bool) !void {
        var held: VerifierFixture = undefined;
        try held.init("credited-fork");
        defer held.deinit();
        const owner = held.service.certifier.?;
        try held.namespace.store.begin();
        defer held.namespace.store.rollback();
        const child = suffixJob(9, self.own, true);
        const root: certification.Subject = .{ .task = child.task };
        const pair = child.pair.toPair();
        const common: u64 = @intFromBool(self.fixed);
        try self.seed(owner, child);
        const before = (try owner.exposure(root, pair)).?;
        const copied = (try owner.exposure(child.subject(), pair)).?;
        try std.testing.expectEqual(self.live.len + common + 2, copied.unchecked);
        try std.testing.expectEqual(self.live.len + common, try certification.Owner.archiveOverlap(
            &held.namespace.store,
            before,
        ));
        try std.testing.expectEqual(null, try owner.replayCopies(child));
        for (self.live) |revision| {
            const job = suffixJob(revision, revision, false);
            try std.testing.expect(try owner.replayCopies(job) != null);
            try owner.releaseExposure(job, true);
        }
        try owner.releaseExposure(child, agree);
        const after = (try owner.exposure(root, pair)).?;
        const residual = (try owner.exposure(child.subject(), pair)).?;
        try std.testing.expectEqual(self.suffix.len + common, after.unchecked);
        try std.testing.expectEqual(common + 1 + @intFromBool(!agree), residual.unchecked);
        try std.testing.expectEqual(common, try certification.Owner.archiveOverlap(
            &held.namespace.store,
            after,
        ));
    }

    fn seed(self: CreditedFork, owner: *certification.Owner, child: certification.Job) !void {
        var saved: certification.ExposureWindow = .{ .fixed = .{} };
        try retainForkJob(owner, &saved, child);
        var source: certification.ExposureWindow = .{ .fixed = .{} };
        var prefix: certification.Unchecked = .{};
        prefix.add(self.credited);
        if (self.fixed) {
            prefix.add(1);
            source.fixed.add(1);
        }
        for (self.live) |revision| {
            prefix.add(revision);
            try retainForkJob(owner, &source, suffixJob(revision, revision, false));
        }
        var current: certification.Unchecked = source.fixed;
        for (self.live) |revision| current.add(revision);
        for (self.suffix, 0..) |revision, index| {
            current.add(revision);
            if (index == 0 and self.fixed_tail) {
                source.fixed.add(revision);
            } else try retainForkJob(owner, &source, suffixJob(revision, revision, false));
        }
        try writeTaggedFork(owner, .{
            .task = child.task,
            .pair = child.pair,
            .uses = current.count + 1,
            .unchecked = current.count,
            .first = current.first,
            .last = current.last,
        }, source);
        try writeTaggedFork(owner, .{
            .task = child.task,
            .has_work = 1,
            .pair = child.pair,
            .uses = prefix.count,
            .unchecked = prefix.count,
            .inherited = prefix.count,
            .first = prefix.first,
            .last = prefix.last,
        }, saved);
    }
};

test "native_certification. a displaced copy keeps live keys after credit and growth" {
    try (CreditedFork{}).exercise(true);
    try (CreditedFork{ .suffix = &.{} }).exercise(false);
}

fn movedMixedWindow(keyed: bool, grew: bool, agree: bool, high: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("moved-mixed");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const revision: u64 = if (high) 100 else 2;
    var first = suffixJob(1, 1, false);
    var child = suffixJob(2, revision, true);
    var later = suffixJob(3, 3, false);
    var own = suffixJob(4, 4, true);
    for ([_]*certification.Job{ &first, &child, &later, &own }) |job| job.task = task;
    if (high) try recordForkRevision(owner, task, 1);
    const pair = first.pair.toPair();
    var source: certification.ExposureWindow = .{ .fixed = .{} };
    try retainForkJob(owner, &source, first);
    try retainForkJob(owner, &source, child);
    if (keyed) try retainForkJob(owner, &source, later) else source.fixed.add(3);
    try writeTaggedFork(owner, .{
        .task = first.task,
        .pair = first.pair,
        .uses = 3,
        .unchecked = 3,
        .first = 1,
        .last = @max(3, revision),
    }, source);
    var target: certification.ExposureWindow = .{
        .fixed = .{ .count = 2, .first = 1, .last = revision },
    };
    if (grew) try retainForkJob(owner, &target, own);
    const count: u64 = if (grew) 3 else 2;
    try writeTaggedFork(owner, .{
        .task = first.task,
        .pair = first.pair,
        .has_work = 1,
        .uses = count,
        .unchecked = count,
        .first = 1,
        .last = if (grew) @max(4, revision) else revision,
        .inherited = 2,
    }, if (grew) target else null);
    try std.testing.expect(try owner.replayCopies(first) != null);
    try std.testing.expectEqual(null, try owner.replayCopies(child));
    if (keyed) try std.testing.expectEqual(null, try owner.replayCopies(later));
    try owner.releaseExposure(first, agree);
    try owner.releaseExposure(child, true);
    const root = (try owner.exposure(first.subject(), pair)).?;
    const copy = (try owner.exposure(child.subject(), pair)).?;
    try std.testing.expectEqual(2 - @as(u64, @intFromBool(agree)), root.unchecked);
    try std.testing.expectEqual(3, root.last);
    try std.testing.expectEqual(count - 1 - @intFromBool(agree), copy.unchecked);
    if (grew) try std.testing.expectEqual(4, copy.last);
    try std.testing.expectEqual(@intFromBool(!agree), try certification.Owner.archiveOverlap(
        &held.namespace.store,
        root,
    ));
}

test "native_certification. a moved mixed window retains the fork and excludes later uses" {
    try movedMixedWindow(true, false, true, false);
    try movedMixedWindow(false, true, false, false);
    try movedMixedWindow(true, false, true, true);
}

fn mixedClocks(credited: bool, grew: bool, agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("mixed-clocks");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    var child = suffixJob(1, 100, true);
    var root = suffixJob(2, 3, false);
    var later = suffixJob(3, 5, false);
    var own = suffixJob(4, 4, true);
    for ([_]*certification.Job{ &child, &root, &later, &own }) |job| job.task = task;
    const pair = root.pair.toPair();
    var prior: certification.ExposureWindow = .{ .fixed = .{} };
    try retainForkJob(owner, &prior, child);
    try oldWindow(owner, child, prior);
    try recordForkRevision(owner, root.task, 3);
    var source: certification.ExposureWindow = .{ .fixed = .{} };
    source.fixed.add(100);
    if (credited) source.fixed.add(4) else try retainForkJob(owner, &source, root);
    if (grew) try retainForkJob(owner, &source, later);
    try writeTaggedFork(owner, .{
        .task = root.task,
        .pair = root.pair,
        .uses = @as(u64, 4) + @intFromBool(credited) + @intFromBool(grew),
        .unchecked = if (grew) 3 else 2,
        .first = if (credited) 4 else 3,
        .last = 100,
    }, if (grew or !credited) source else null);
    var copy: certification.ExposureWindow = .{ .fixed = .{ .count = 2, .first = 3, .last = 100 } };
    if (grew) try retainForkJob(owner, &copy, own);
    try writeTaggedFork(owner, .{
        .task = root.task,
        .pair = root.pair,
        .has_work = 1,
        .uses = if (grew) 5 else 4,
        .unchecked = if (grew) 3 else 2,
        .inherited = 2,
        .first = 3,
        .last = 100,
    }, if (grew) copy else null);
    const before = (try owner.exposure(root.subject(), pair)).?;
    try std.testing.expectEqual(@as(u64, 1) + @intFromBool(grew), before.unchecked);
    if (grew) try std.testing.expectEqual(null, try owner.replayCopies(later));
    if (!credited) {
        try std.testing.expect(try owner.replayCopies(root) != null);
        try owner.releaseExposure(root, true);
    }
    try owner.releaseExposure(child, agree);
    const after = (try owner.exposure(child.subject(), pair)).?;
    const left: u64 = @intFromBool(credited);
    try std.testing.expectEqual(left + @intFromBool(grew) + @intFromBool(!agree), after.unchecked);
    if (credited) try std.testing.expectEqual(3, after.first);
    if (!agree) try std.testing.expectEqual(100, after.last);
}

test "native_certification. independent clocks preserve only pre-activation jobs" {
    try mixedClocks(false, true, true);
}

test "native_certification. a credited mixed fork stays readable after a later fixed use" {
    try mixedClocks(true, false, true);
}

const ForkHistory = enum {
    straddled,
    credited,
    tagged_target,
    displaced_target,
    linked,
    reverse,
    interior,
    nested,
    coincident,
    both_grew,
    credited_growth,
    later_key,
    later_fixed,
    retired_edges,
    partial_edge,
    mixed_peak,
    moved_peak,
    displaced_peak,
    empty_after_credit,
    new_target_use,
    fenced_copy,
    orphan_root,
    grown_prefix,
    checked_copy,
    tagged_copy,

    const Location = enum { root, work, both };
    const Use = struct { revision: u64, where: Location, key: ?certification.Job = null };
    const Publications = struct {
        items: [6]Use = undefined,
        len: usize = 0,

        fn add(self: *Publications, revision: u64, where: Location, key: ?certification.Job) void {
            self.items[self.len] = .{ .revision = revision, .where = where, .key = key };
            self.len += 1;
        }

        fn check(self: *Publications, owner: *certification.Owner, job: certification.Job) !void {
            var root: certification.Unchecked = .{};
            var work: certification.Unchecked = .{};
            var overlap: u64 = 0;
            for (self.items[0..self.len]) |item| {
                if (item.where != .work) root.add(item.revision);
                if (item.where != .root) work.add(item.revision);
                if (item.where == .both) overlap += 1;
            }
            const pair = job.pair.toPair();
            const left = (try owner.exposure(.{ .task = job.task }, pair)).?;
            const right = (try owner.exposure(.{ .task = job.task, .work = @splat(0) }, pair)).?;
            const rows = [_]certification.Exposure{ left, right };
            for (rows, [_]certification.Unchecked{ root, work }) |row, expected| {
                try std.testing.expect(row.inherited <= row.unchecked);
                try std.testing.expect(row.unchecked <= row.uses);
                try std.testing.expectEqual(expected.count, row.unchecked);
                try std.testing.expectEqual(expected.first, row.first);
                try std.testing.expectEqual(expected.last, row.last);
            }
            const common = try certification.Owner.archiveOverlap(&owner.namespace.store, left);
            try std.testing.expectEqual(overlap, common);
        }

        fn settle(self: *Publications, owner: *certification.Owner, agree: bool, back: bool) !void {
            const first = for (self.items[0..self.len]) |item| {
                if (item.key) |job| break job;
            } else return error.MissingPublication;
            for (self.items[0..self.len]) |item| {
                const job = item.key orelse continue;
                const shared = try owner.replayCopies(job) != null;
                try std.testing.expectEqual(item.where == .both, shared);
            }
            try self.check(owner, first);
            var i: usize = 0;
            while (i < self.len) {
                const index = if (back) self.len - i - 1 else i;
                const item = &self.items[index];
                if (item.key) |job| {
                    try owner.releaseExposure(job, agree);
                    item.key = null;
                    if (agree) {
                        self.len -= 1;
                        const rest = self.items[index + 1 .. self.len + 1];
                        std.mem.copyForwards(Use, self.items[index..self.len], rest);
                    } else i += 1;
                    try self.check(owner, first);
                } else i += 1;
            }
        }
    };

    const Writer = struct {
        owner: *certification.Owner,
        task: [16]u8,
        ledger: *Publications,
        root: certification.ExposureWindow = .{ .fixed = .{} },
        work: certification.ExposureWindow = .{ .fixed = .{} },
        legacy: certification.ExposureWindow = .{ .fixed = .{} },

        fn keep(
            self: *Writer,
            window: *certification.ExposureWindow,
            revision: u64,
            work: bool,
            where: Location,
        ) !void {
            const job = jobAt(self.task, revision, work);
            try retainForkJob(self.owner, window, job);
            self.ledger.add(revision, where, job);
        }

        fn write(
            self: *Writer,
            cut: u64,
            source: certification.Exposure,
            copy: certification.Exposure,
        ) !void {
            try recordForkRevision(self.owner, self.task, cut);
            if (active(self.legacy)) {
                try oldWindow(self.owner, jobAt(self.task, 1, false), self.legacy);
            }
            try writeTaggedFork(self.owner, source, if (active(self.root)) self.root else null);
            try writeTaggedFork(self.owner, copy, if (active(self.work)) self.work else null);
        }

        fn active(window: certification.ExposureWindow) bool {
            for (window.pending) |entry| if (entry.revision != 0) return true;
            return false;
        }

        fn row(
            self: *Writer,
            work: bool,
            uses: u64,
            revisions: []const u64,
        ) certification.Exposure {
            var range: certification.Unchecked = .{};
            for (revisions) |revision| range.add(revision);
            return .{
                .task = self.task,
                .pair = jobAt(self.task, 1, false).pair,
                .has_work = @intFromBool(work),
                .uses = uses,
                .unchecked = range.count,
                .inherited = if (work) range.count else 0,
                .first = range.first,
                .last = range.last,
            };
        }

        fn mixed(self: *Writer, mode: ForkHistory) !void {
            if (mode == .partial_edge) {
                try self.keep(&self.root, 40, true, .work);
                try self.keep(&self.root, 7, false, .root);
                try self.keep(&self.work, 41, true, .work);
                self.ledger.add(5, .work, null);
                return self.write(
                    5,
                    self.row(false, 4, &.{ 7, 40 }),
                    self.row(true, 3, &.{ 5, 40 }),
                );
            }
            const moved = mode == .moved_peak;
            const displaced = mode == .displaced_peak;
            const high: u64 = if (moved) 9 else 10;
            const first: u64 = if (moved) 1 else 3;
            if (displaced) try self.keep(&self.root, 8, true, .work);
            try self.keep(&self.root, first, false, .both);
            if (moved) try self.keep(&self.root, 2, true, .work);
            self.root.fixed.add(high);
            self.ledger.add(high, .both, null);
            if (mode == .empty_after_credit or mode == .new_target_use) {
                const empty = mode == .empty_after_credit;
                if (!empty) {
                    try self.keep(&self.work, 11, true, .work);
                    try self.keep(&self.work, 12, true, .work);
                }
                var copy = self.row(true, if (empty) 3 else 4, if (empty) &.{} else &.{ 11, 12 });
                copy.inherited = 2;
                return self.write(3, self.row(false, 3, &.{ 3, 10 }), copy);
            }
            if (!moved) try self.keep(&self.work, 11, true, .work);
            self.root.fixed.add(5);
            self.ledger.add(5, .root, null);
            const prefix = if (moved)
                self.row(true, 3, &.{ 1, 2, 9 })
            else if (displaced)
                self.row(true, 4, &.{ 3, 8, 10 })
            else
                self.row(true, 3, &.{ 3, 10 });
            const source = if (moved)
                self.row(false, 4, &.{ 1, 2, 5, 9 })
            else if (displaced)
                self.row(false, 5, &.{ 3, 5, 8, 10 })
            else
                self.row(false, 4, &.{ 3, 5, 10 });
            try self.write(3, source, prefix);
        }

        fn orphan(self: *Writer, mode: ForkHistory) !void {
            if (mode == .fenced_copy) {
                try self.keep(&self.work, 1, false, .both);
                try self.keep(&self.work, 3, true, .work);
                try self.keep(&self.root, 5, false, .root);
                var source = self.row(false, 2, &.{5});
                var copy = self.row(true, 2, &.{ 1, 3 });
                source.suspect = 1;
                copy.suspect = 1;
                return self.write(1, source, copy);
            }
            if (mode == .orphan_root) {
                try self.keep(&self.legacy, 1, false, .root);
                self.ledger.add(11, .both, null);
                return self.write(11, self.row(false, 1, &.{11}), self.row(true, 1, &.{11}));
            }
            if (mode == .grown_prefix) {
                try self.keep(&self.legacy, 3, false, .both);
                self.ledger.add(5, .both, null);
                self.ledger.add(6, .root, null);
                const source = self.row(false, 4, &.{ 3, 5, 6 });
                return self.write(5, source, self.row(true, 3, &.{ 3, 5 }));
            }
            const short = mode == .checked_copy;
            const fixed: []const u64 = if (short) &.{5} else &.{ 1, 2 };
            for (fixed) |revision| self.legacy.fixed.add(revision);
            try self.keep(&self.legacy, if (short) 7 else 3, false, .both);
            try self.keep(&self.work, if (short) 9 else 1, true, .work);
            for (fixed) |revision| self.ledger.add(revision, .both, null);
            const copied: []const u64 = if (short) &.{ 5, 7 } else &.{ 1, 2, 3 };
            const source = self.row(false, copied.len + 1, copied);
            const copy = self.row(true, copied.len + 1, copied);
            try self.write(if (short) 7 else 4, source, copy);
        }
    };

    fn exercise(self: ForkHistory, agree: bool, back: bool) !void {
        var held: VerifierFixture = undefined;
        try held.init("fork-history");
        defer held.deinit();
        const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
        const owner = held.service.certifier.?;
        try held.namespace.store.begin();
        defer held.namespace.store.rollback();
        var ledger: Publications = .{};
        var writer = Writer{ .owner = owner, .task = task, .ledger = &ledger };
        switch (self) {
            .partial_edge,
            .mixed_peak,
            .moved_peak,
            .displaced_peak,
            .empty_after_credit,
            .new_target_use,
            => try writer.mixed(self),
            .fenced_copy,
            .orphan_root,
            .grown_prefix,
            .checked_copy,
            .tagged_copy,
            => try writer.orphan(self),
            .straddled,
            .credited,
            .both_grew,
            .credited_growth,
            => try self.changed(owner, task, &ledger),
            .later_key, .later_fixed, .retired_edges => try self.replaced(owner, task, &ledger),
            .tagged_target, .displaced_target, .coincident => try self.shadow(owner, task, &ledger),
            .linked, .reverse => try self.linkedCopy(owner, task, &ledger),
            .interior, .nested => try self.overwritten(owner, task, &ledger),
        }
        try ledger.settle(owner, agree, back);
    }

    fn jobAt(task: [16]u8, revision: u64, work: bool) certification.Job {
        var job = suffixJob(revision, revision, work);
        job.task = task;
        return job;
    }

    fn writeOld(owner: *certification.Owner, row: certification.Exposure) !void {
        const old = row.task ++ row.work ++ std.mem.asBytes(&row.pair).*;
        const kind = @backingInt(certification.Kind.exposure);
        try owner.namespace.store.putCertification(kind, &old, std.mem.asBytes(&row));
    }

    fn changed(
        self: ForkHistory,
        owner: *certification.Owner,
        task: [16]u8,
        out: *Publications,
    ) !void {
        const retired = self == .credited;
        const extra = self == .credited_growth;
        const root = jobAt(task, if (retired) 3 else 1, false);
        const child = jobAt(task, 2, true);
        try recordForkRevision(owner, task, if (extra) 4 else 3);
        var window: certification.ExposureWindow = .{ .fixed = .{} };
        if (retired) try retainForkJob(owner, &window, child);
        try retainForkJob(owner, &window, root);
        if (!retired) {
            try retainForkJob(owner, &window, child);
            window.fixed.add(3);
            window.fixed.add(5);
            out.add(3, .both, null);
            out.add(5, .root, null);
        } else out.add(1, .work, null);
        out.add(root.revision, .both, root);
        out.add(2, .work, child);
        var row: certification.Exposure = .{
            .task = task,
            .pair = root.pair,
            .first = 1,
            .last = 3,
            .uses = 3,
            .unchecked = 3,
            .inherited = 3,
            .has_work = 1,
        };
        if (extra) {
            row.inherited += 1;
            row.uses += 1;
            row.unchecked += 1;
            out.add(4, .work, null);
        }
        if (self == .both_grew or extra) {
            row.last = 6;
            row.uses += 1;
            row.unchecked += 1;
            out.add(6, .work, null);
        }
        try writeTaggedFork(owner, row, null);
        row.has_work = 0;
        row.inherited = 0;
        row.first = if (retired) 2 else 1;
        row.last = if (retired) 3 else 5;
        row.uses = if (retired) 3 else if (extra) 5 else 4;
        row.unchecked = if (retired) 2 else 4;
        try writeTaggedFork(owner, row, window);
    }

    fn replaced(
        self: ForkHistory,
        owner: *certification.Owner,
        task: [16]u8,
        out: *Publications,
    ) !void {
        const retired = self == .retired_edges;
        const cut: u64 = if (retired) 5 else 3;
        const high: u64 = if (retired) 40 else 100;
        const child = jobAt(task, high + 1, true);
        const later = jobAt(task, cut + 2, false);
        try recordForkRevision(owner, task, cut);
        var window: certification.ExposureWindow = .{ .fixed = .{} };
        try retainForkJob(owner, &window, child);
        var row: certification.Exposure = .{
            .task = task,
            .pair = child.pair,
            .has_work = 1,
            .first = cut,
            .last = high,
            .unchecked = 2,
            .inherited = 2,
            .uses = 3,
        };
        try writeTaggedFork(owner, row, window);
        out.add(cut, .work, null);
        out.add(high, if (retired) .work else .both, null);
        out.add(child.revision, .work, child);
        window = .{ .fixed = .{} };
        if (!retired) window.fixed.add(high);
        if (self == .later_fixed) {
            window.fixed.add(cut + 1);
            out.add(cut + 1, .root, null);
        }
        try retainForkJob(owner, &window, later);
        out.add(later.revision, .root, later);
        row.has_work = 0;
        row.inherited = 0;
        row.first = if (self == .later_fixed) cut + 1 else later.revision;
        row.last = if (retired) later.revision else high;
        row.unchecked = window.fixed.count + 1;
        row.uses = if (self == .later_fixed) 5 else 4;
        try writeTaggedFork(owner, row, window);
    }

    fn shadow(
        self: ForkHistory,
        owner: *certification.Owner,
        task: [16]u8,
        out: *Publications,
    ) !void {
        const local = jobAt(task, if (self == .coincident) 1 else 5, true);
        var saved: certification.ExposureWindow = .{ .fixed = .{} };
        try retainForkJob(owner, &saved, local);
        var row: certification.Exposure = .{
            .task = task,
            .pair = local.pair,
            .first = 1,
            .last = 1,
            .unchecked = 1,
            .uses = 1,
        };
        out.add(1, .both, null);
        out.add(local.revision, .work, local);
        if (self == .displaced_target) {
            const root = jobAt(task, 4, false);
            const child = jobAt(task, 3, true);
            var window: certification.ExposureWindow = .{ .fixed = .{} };
            window.fixed.add(1);
            window.fixed.add(2);
            try retainForkJob(owner, &window, child);
            try retainForkJob(owner, &window, root);
            row.last = 4;
            row.uses = 4;
            row.unchecked = 4;
            try writeTaggedFork(owner, row, window);
            out.add(2, .both, null);
            out.add(3, .work, child);
            out.add(4, .both, root);
        } else try writeOld(owner, row);
        try recordForkRevision(owner, task, row.last);
        row.has_work = 1;
        row.inherited = row.unchecked;
        try writeTaggedFork(owner, row, saved);
    }

    fn linkedCopy(
        self: ForkHistory,
        owner: *certification.Owner,
        task: [16]u8,
        out: *Publications,
    ) !void {
        const job = jobAt(task, 2, self == .reverse);
        var window: certification.ExposureWindow = .{ .fixed = .{} };
        window.fixed.add(1);
        try retainForkJob(owner, &window, job);
        var row: certification.Exposure = .{
            .task = task,
            .pair = job.pair,
            .has_work = job.has_work,
            .first = 1,
            .last = 2,
            .unchecked = 2,
            .uses = 2,
        };
        try writeOld(owner, row);
        try oldWindow(owner, job, window);
        row.has_work = 1 - row.has_work;
        row.inherited = 1;
        try writeTaggedFork(owner, row, window);
        out.add(1, .both, null);
        out.add(2, .both, job);
    }

    fn overwritten(
        self: ForkHistory,
        owner: *certification.Owner,
        task: [16]u8,
        out: *Publications,
    ) !void {
        const job = jobAt(task, 9, true);
        var window: certification.ExposureWindow = .{ .fixed = .{} };
        window.fixed.add(5);
        try retainForkJob(owner, &window, job);
        try oldWindow(owner, job, window);
        try recordForkRevision(owner, task, 5);
        var row: certification.Exposure = .{
            .task = task,
            .pair = job.pair,
            .has_work = 1,
            .first = 5,
            .last = 9,
            .unchecked = 2,
            .inherited = 2,
            .uses = 2,
            .suspect = 1,
        };
        try writeTaggedFork(owner, row, null);
        row.has_work = 0;
        row.inherited = 0;
        row.uses = 3;
        row.first = 7;
        row.last = if (self == .interior) 8 else 11;
        try writeTaggedFork(owner, row, null);
        out.add(5, .both, null);
        out.add(9, .work, job);
        out.add(7, .root, null);
        out.add(row.last, .root, null);
    }
};

test "native_certification. a work key outlives the root credit on the copied endpoint" {
    try ForkHistory.partial_edge.exercise(true, false);
}

test "native_certification. a later fixed root cannot replace an inherited high endpoint" {
    try ForkHistory.mixed_peak.exercise(true, false);
}

test "native_certification. a moved mixed key preserves the high fixed overlap" {
    try ForkHistory.moved_peak.exercise(true, false);
}

test "native_certification. a displaced work and its own later key preserve the fixed overlap" {
    try ForkHistory.displaced_peak.exercise(true, false);
}

test "native_certification. a work credit leaves the inherited prefix intact" {
    try ForkHistory.empty_after_credit.exercise(true, false);
}

test "native_certification. a later work use leaves the inherited prefix intact" {
    try ForkHistory.new_target_use.exercise(true, false);
}

test "native_certification. a fenced fork keeps each original replay link" {
    try ForkHistory.fenced_copy.exercise(true, false);
}

test "native_certification. a root job survives replacement of the legacy work header" {
    try ForkHistory.orphan_root.exercise(true, false);
}

test "native_certification. a peeled root key preserves fixed growth before and after activation" {
    try ForkHistory.grown_prefix.exercise(true, false);
}

test "native_certification. a checked promotion and a tagged work preserve the pending root" {
    try ForkHistory.checked_copy.exercise(true, false);
}

test "native_certification. a work window survives a checked root with multiple fixed uses" {
    try ForkHistory.tagged_copy.exercise(true, false);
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
    const first = ForkHistory.jobAt(task, 2, !reverse);
    for (0..pending) |i| {
        try retainForkJob(owner, &window, ForkHistory.jobAt(task, i + 2, !reverse));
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
    try ForkHistory.writeOld(owner, row);
    try oldWindow(owner, first, window);
    row.has_work = 1 - row.has_work;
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

test "native_certification. growth on both sides preserves inherited replay membership" {
    try ForkHistory.both_grew.exercise(true, false);
    try ForkHistory.both_grew.exercise(false, true);
}

test "native_certification. credited growth keeps independent replay links" {
    try ForkHistory.credited_growth.exercise(true, true);
    try ForkHistory.credited_growth.exercise(false, false);
}

test "native_certification. a newer key inside a mixed range stays on the root" {
    try ForkHistory.later_key.exercise(true, true);
    try ForkHistory.later_fixed.exercise(false, false);
}

test "native_certification. retired mixed endpoints exclude the next root key" {
    try ForkHistory.retired_edges.exercise(true, false);
    try ForkHistory.retired_edges.exercise(false, true);
}

test "native_certification. inherited links survive fixed growth past activation" {
    try ForkHistory.straddled.exercise(true, false);
}

test "native_certification. a credited prefix preserves other replay links" {
    try ForkHistory.credited.exercise(true, false);
}

test "native_certification. an overwritten work keeps its own window beside a legacy root" {
    try ForkHistory.tagged_target.exercise(true, false);
    try ForkHistory.coincident.exercise(true, false);
}

test "native_certification. a displaced job and an overwritten work retain distinct releases" {
    try ForkHistory.displaced_target.exercise(true, false);
}

test "native_certification. a linked sibling inherits fixed publications once" {
    try ForkHistory.linked.exercise(true, false);
    try ForkHistory.reverse.exercise(true, false);
}

test "native_certification. a later root may lie within earlier mixed clocks" {
    try ForkHistory.interior.exercise(true, false);
    try ForkHistory.nested.exercise(true, false);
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
    return keepComparedKey(countComparison(verdict));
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
    compared_key = null;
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

fn rewrittenFork(keyed: bool, retained: bool, agree: bool, reverse: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("rewritten-fork");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    if (retained) try writer.keep(&writer.work, 2, true, .work);
    if (keyed) {
        try writer.keep(&writer.root, 3, false, .both);
    } else {
        writer.root.fixed.add(3);
        ledger.add(3, .both, null);
    }
    if (retained) try writer.keep(&writer.work, 4, true, .work);
    try writer.keep(&writer.root, 5, false, .root);
    var copy = writer.row(true, if (retained) 2 else 1, if (retained) &.{ 2, 4 } else &.{});
    copy.inherited = 1;
    try writer.write(3, writer.row(false, 2, &.{ 3, 5 }), copy);
    try ledger.settle(owner, agree, reverse);
}

test "native_certification. later root publications preserve overwritten activation links" {
    try rewrittenFork(true, true, true, false);
    try rewrittenFork(true, false, false, true);
}

test "native_certification. a credited target retains the earlier fixed root publication" {
    try rewrittenFork(false, false, true, false);
    try rewrittenFork(false, true, false, true);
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
    var job = ForkHistory.jobAt(task, if (coincident) 1 else 2, true);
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
        try std.testing.expect(try owner.replayCopies(job) != null);
        try owner.releaseExposure(job, agree);
    }
    const left = (try owner.exposure(root, pair)).?;
    const right = (try owner.exposure(job.subject(), pair)).?;
    const expected: u64 = if (pending and agree) 1 else 2;
    try std.testing.expectEqual(expected, left.unchecked);
    try std.testing.expectEqual(expected, right.unchecked);
    const common = try certification.Owner.archiveOverlap(&owner.namespace.store, left);
    try std.testing.expectEqual(if (zero) expected else 0, common);
}

test "native_certification. one digest for boot and residual preserves the original windows" {
    try reciprocalFork(false, true, true, false);
    try reciprocalFork(false, false, false, true);
}

test "native_certification. reciprocal zero subjects retain distinct fixed uses and overlap" {
    try reciprocalFork(true, false, false, false);
    try reciprocalFork(true, true, false, true);
}

fn recordForkImport(owner: *certification.Owner, task: [16]u8) !void {
    return recordArrival(owner, task, @splat(23));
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

const ActivationTail = enum { waiting, credited, folded, transferred };

fn activationTail(mode: ActivationTail, grew: bool, agree: bool, reverse: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("activation-tail");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const transferred = mode == .transferred;
    try writer.keep(&writer.root, 3, false, if (transferred) .root else .both);
    if (mode == .waiting) try writer.keep(&writer.work, 8, true, .work);
    writer.work.fixed.add(4);
    ledger.add(4, .work, null);
    if (grew) {
        writer.root.fixed.add(5);
        ledger.add(5, .root, null);
    }
    const revisions: []const u64 = switch (mode) {
        .waiting => &.{ 4, 8 },
        .credited => &.{4},
        .folded, .transferred => &.{ 3, 4 },
    };
    if (transferred) {
        ledger.add(3, .work, null);
        try recordForkImport(owner, task);
    }
    var copy = writer.row(true, 2, revisions);
    copy.inherited = if (transferred) 2 else 1;
    try writer.write(3, if (grew)
        writer.row(false, 2, &.{ 3, 5 })
    else
        writer.row(false, 1, &.{3}), copy);
    try ledger.settle(owner, agree, reverse);
}

test "native_certification. fixed residual growth keeps the earlier root link" {
    try activationTail(.waiting, false, true, true);
    try activationTail(.waiting, true, false, false);
}

test "native_certification. boot credit before recovery leaves the root link pending" {
    try activationTail(.credited, false, true, false);
    try activationTail(.credited, true, false, true);
}

test "native_certification. a folded activation key and an unlinked transfer differ" {
    try activationTail(.folded, true, true, false);
    try activationTail(.transferred, true, true, false);
}

fn retiredActivation(surviving: bool, keyed: bool, checked: bool, agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("retired-activation");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const prefix: u64 = if (surviving) 2 else 1;
    if (surviving) ledger.add(2, .both, null);
    if (keyed) {
        try writer.keep(&writer.root, 4, false, .root);
    } else ledger.add(4, .root, null);
    var copy = writer.row(true, prefix, if (surviving) &.{2} else &.{});
    copy.inherited = prefix;
    const uses: u64 = if (checked) 3 else 1;
    try writer.write(2, writer.row(false, uses, &.{4}), copy);
    if (keyed) {
        try ledger.settle(owner, agree, false);
    } else try ledger.check(owner, ForkHistory.jobAt(task, 4, false));
}

test "native_certification. a retired activation excludes later root uses" {
    try retiredActivation(true, false, false, true);
    try retiredActivation(true, true, true, false);
}

test "native_certification. a fully credited activation keeps an empty residual" {
    try retiredActivation(false, false, false, true);
    try retiredActivation(false, true, false, true);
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
    var job = ForkHistory.jobAt(task, 3, from_work);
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
        try std.testing.expect(try owner.replayCopies(job) != null);
        try owner.releaseExposure(job, agree);
    }
    const left = (try owner.exposure(.{ .task = task }, pair)).?;
    const right = (try owner.exposure(.{ .task = task, .work = work }, pair)).?;
    const count: u64 = @intFromBool(!pending or !agree);
    try std.testing.expectEqual(count, left.unchecked);
    try std.testing.expectEqual(count, right.unchecked);
    const common = try certification.Owner.archiveOverlap(&owner.namespace.store, left);
    try std.testing.expectEqual(if (zero) count else 0, common);
}

test "native_certification. a checked boot receives pending root coverage" {
    try checkedActivation(false, false, true, true);
    try checkedActivation(true, false, false, false);
}

test "native_certification. a checked root contributes no uses back to the boot" {
    try checkedActivation(false, true, false, true);
    try checkedActivation(true, true, true, false);
}

fn migratedPrefix(later: bool, two: bool, checked: bool, tail: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("migrated-prefix");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    try recordForkRevision(owner, task, 5);
    if (two) ledger.add(4, .both, null);
    ledger.add(5, .both, null);
    const prefix: u64 = ledger.len;
    const retired = !two and checked and tail;
    const inherited = prefix + @intFromBool(retired);
    const uses = prefix + @as(u64, @intFromBool(checked)) + 1 + @intFromBool(retired);
    if (tail) ledger.add(6, .work, null);
    if (retired) ledger.add(7, .work, null);
    const all = [_]u64{ 4, 5, 6, 7 };
    const end: usize = if (retired) 4 else if (tail) 3 else 2;
    var copy = writer.row(true, uses, all[@intFromBool(!two)..end]);
    copy.inherited = inherited;
    try writeTaggedFork(owner, copy, null);
    if (later) {
        ledger.add(7, .root, null);
        try writeTaggedFork(owner, writer.row(false, 1, &.{7}), null);
    }
    const job = ForkHistory.jobAt(task, 7, false);
    const pair = job.pair.toPair();
    try std.testing.expect(try owner.exposure(job.subject(), pair) != null);
    try ledger.check(owner, job);
    try owner.importFence(pair, .{ .issuer = 7, .sequence = 1, .step = 1, .field = 2 });
    try std.testing.expect(try owner.suspected(job.subject()));
    try std.testing.expect(try owner.suspected(.{ .task = task, .work = @splat(0) }));
    try ledger.check(owner, job);
}

test "native_certification. a migrated residual restores an absent fixed root through a fence" {
    try migratedPrefix(false, false, false, true);
    try migratedPrefix(false, true, true, false);
}

test "native_certification. prior agreements do not retire fixed uses at activation" {
    try migratedPrefix(true, true, true, true);
    try migratedPrefix(true, true, false, true);
    try migratedPrefix(true, false, true, true);
}

fn migratedJob(work: bool, live: bool, independent: bool, agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("migrated-job");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const first = ForkHistory.jobAt(task, 2, work);
    const other = ForkHistory.jobAt(task, 2, !work);
    const subject = first.subject();
    const pair = first.pair.toPair();
    if (live) {
        try writer.keep(&writer.root, 2, work, if (work) .work else .root);
    } else {
        try writer.root.track(other.key, 2);
        ledger.add(2, .both, null);
    }
    try writer.keep(&writer.root, 3, work, if (work) .work else .root);
    var tagged = writer.row(work, 3, &.{ 2, 3 });
    tagged.inherited = 0;
    try writeTaggedFork(owner, tagged, writer.root);
    if (independent) {
        const id = task ++ std.mem.asBytes(&first.pair).*;
        const zero: u64 = 0;
        const kind = @backingInt(certification.Kind.exposure_overlap);
        try store.putCertification(kind, &id, std.mem.asBytes(&zero));
    }
    const shared = !live and !independent;
    const peer = try owner.exposure(other.subject(), pair);
    try std.testing.expectEqual(shared, peer != null);
    if (shared) {
        try ledger.settle(owner, agree, false);
    } else {
        try std.testing.expectEqual(2, (try owner.exposure(subject, pair)).?.unchecked);
        try std.testing.expectEqual(null, try owner.replayCopies(ForkHistory.jobAt(task, 3, work)));
    }
    try owner.importFence(pair, .{ .issuer = 7, .sequence = 1, .step = 1, .field = 2 });
    try std.testing.expect(try owner.suspected(subject));
    try std.testing.expectEqual(shared, try owner.suspected(other.subject()));
    if (shared) try ledger.check(owner, first);
}

test "native_certification. a migrated job without its record still covers the other subject" {
    try migratedJob(false, false, false, true);
    try migratedJob(true, false, false, false);
}

test "native_certification. explicit overlap and live jobs keep tagged windows independent" {
    try migratedJob(false, false, true, true);
    try migratedJob(true, true, false, true);
}

const FixedHistory = enum { linked, folded, overwritten, credited, retired };

fn fixedHistory(mode: FixedHistory, agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("fixed-history");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    var ledger: ForkHistory.Publications = .{};
    var w = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    switch (mode) {
        .linked, .folded => {
            try w.keep(&w.root, 3, false, .both);
            const linked = mode == .linked;
            ledger.add(1, if (linked) .both else .work, null);
            if (linked) {
                w.root.fixed.add(1);
                w.work.fixed.add(1);
                try w.work.track(ForkHistory.jobAt(task, 3, false).key, 3);
            } else {
                w.root.fixed.add(5);
                ledger.add(5, .root, null);
            }
            var copy = w.row(true, 2, &.{ 1, 3 });
            copy.inherited = if (linked) 1 else 2;
            try w.write(3, if (linked)
                w.row(false, 2, &.{ 1, 3 })
            else
                w.row(false, 3, &.{ 3, 5 }), copy);
        },
        .overwritten, .credited => {
            const active = mode == .overwritten;
            w.root.fixed.add(3);
            ledger.add(3, .both, null);
            try w.keep(&w.root, 5, false, .root);
            if (active) try w.keep(&w.work, 8, true, .work);
            w.work.fixed.add(4);
            ledger.add(4, .work, null);
            var copy = w.row(true, 2, if (active) &.{ 4, 8 } else &.{4});
            copy.inherited = 1;
            try w.write(3, w.row(false, 2, &.{ 3, 5 }), copy);
        },
        .retired => {
            ledger.add(2, .both, null);
            ledger.add(3, .work, null);
            ledger.add(4, .root, null);
            try w.write(2, w.row(false, 1, &.{4}), w.row(true, 3, &.{ 2, 3 }));
            return ledger.check(owner, ForkHistory.jobAt(task, 4, false));
        },
    }
    try ledger.settle(owner, agree, true);
}

test "native_certification. settlement keeps an existing link separate from fixed overlap" {
    try fixedHistory(.linked, true);
    try fixedHistory(.linked, false);
}

test "native_certification. a folded range excludes later fixed growth on the root" {
    try fixedHistory(.folded, true);
    try fixedHistory(.folded, false);
}

test "native_certification. a fixed activation survives later growth on the work" {
    try fixedHistory(.overwritten, true);
    try fixedHistory(.credited, false);
}

test "native_certification. work growth cannot replace a retired root prefix" {
    try fixedHistory(.retired, true);
}

fn mixedFixedTail(agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("mixed-fixed-tail");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    var ledger: ForkHistory.Publications = .{};
    var w = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const job = ForkHistory.jobAt(task, 3, false);
    try w.keep(&w.root, 3, false, .both);
    w.root.fixed.add(10);
    w.root.fixed.add(5);
    var copy = w.row(true, 3, &.{});
    copy.inherited = 2;
    try w.write(3, w.row(false, 4, &.{ 3, 5, 10 }), copy);
    try std.testing.expect(try owner.replayCopies(job) != null);
    const work = certification.Subject{ .task = task, .work = @splat(0) };
    const pair = job.pair.toPair();
    try std.testing.expectEqual(2, (try owner.exposure(work, pair)).?.unchecked);
    try owner.releaseExposure(job, agree);
    const right = (try owner.exposure(work, pair)).?;
    const left = (try owner.exposure(job.subject(), pair)).?;
    const shared: u64 = if (agree) 1 else 2;
    try std.testing.expectEqual(shared, right.unchecked);
    try std.testing.expectEqual(shared + 1, left.unchecked);
    try std.testing.expectEqual(shared, try certification.Owner.archiveOverlap(
        &held.namespace.store,
        left,
    ));
    try std.testing.expectEqual(10, right.last);
    try std.testing.expectEqual(if (agree) @as(u64, 5) else 3, right.first);
}

test "native_certification. mixed fixed clocks retain the independently linked publication" {
    try mixedFixedTail(true);
    try mixedFixedTail(false);
}

const AliasHolder = enum { resident, residual, marker };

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
    const key = certification.Id.of(chosen);
    const certifier = owner.certifier();
    if (holder != .resident) certifier.release.?(certifier.context, chosen);
    const store = &namespace.store;
    try store.begin();
    defer store.rollback();
    if (holder == .marker) {
        const old = subject.task ++ subject.work.?;
        const typed = old ++ [1]u8{2};
        const id: []const u8 = if (@hasDecl(certification.Owner, "settlePublication"))
            &typed
        else
            &old;
        try store.putCertification(@backingInt(certification.Kind.request_stage), id, &.{});
        try namespace.commit("test.empty-stage");
        const next = (try reselect(owner, subject, pair, estimate)) orelse
            return error.SelectionStranded;
        try std.testing.expect(!contracts.eql(chosen, next));
        try std.testing.expectEqual(
            certification.Id.of(next),
            (try owner.ledger(subject.task)).outstanding,
        );
        return;
    }
    if (holder == .residual) try retainAlias(owner, subject, chosen, pair);
    const source = service.roots.source();
    if (@hasDecl(certification.Owner, "settlePublication") and holder == .resident) {
        try owner.settlePublication(.of(subject, .boot), 1, null, source, null);
    } else try owner.settle(subject, 1, null, source, null);
    try std.testing.expectEqual(key, (try owner.ledger(subject.task)).outstanding);
    try std.testing.expectEqual(estimate, (try owner.ledger(subject.task)).reserved);
    try std.testing.expectEqual(key, (try owner.selection(subject.task)).?.key);
    try owner.retireAttempt(subject, chosen);
    try std.testing.expectEqual(key, (try owner.selection(subject.task)).?.key);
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

fn migratedActivation(live: bool, fixed: bool, retained: bool, reverse: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("migrated-activation");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    var ledger: ForkHistory.Publications = .{};
    var w = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const early = ForkHistory.jobAt(task, 3, false);
    const pair = early.pair.toPair();
    if (retained) {
        ledger.add(2, .both, null);
        w.work.fixed.add(2);
    }
    if (live) {
        try w.keep(&w.work, 3, false, .both);
    } else {
        try w.work.track(early.key, early.revision);
        ledger.add(early.revision, .both, null);
    }
    if (fixed) {
        w.work.fixed.add(4);
        ledger.add(4, .work, null);
    } else try w.keep(&w.work, 4, true, .work);
    try w.keep(&w.root, 5, false, .root);
    const revisions = [_]u64{ 2, 3, 4 };
    const start: usize = @intFromBool(!retained);
    var copy = w.row(true, 3 - start, revisions[start..]);
    copy.inherited = copy.uses - 1;
    try w.write(3, w.row(false, 1, &.{5}), copy);
    try ledger.settle(owner, true, reverse);
    try owner.importFence(pair, .{ .issuer = 7, .sequence = 1, .step = 1, .field = 2 });
    try std.testing.expectEqual(!live or retained, try owner.suspected(early.subject()));
    const work = certification.Subject{ .task = task, .work = @splat(0) };
    try std.testing.expectEqual(!live or retained or fixed, try owner.suspected(work));
    try ledger.check(owner, early);
}

test "native_certification. later publications cannot displace an inherited comparison" {
    try migratedActivation(false, false, false, true);
    try migratedActivation(true, false, true, false);
}

test "native_certification. later fixed uses stay separate from an inherited comparison" {
    try migratedActivation(true, true, false, true);
    try migratedActivation(false, true, true, false);
}

const PrefixRoot = enum { absent, checked, marked };

fn checkPrefixWitness(
    owner: *certification.Owner,
    root: certification.Exposure,
    copy: certification.Exposure,
) !void {
    const a = owner.allocator;
    const pair = copy.pair.toPair();
    const parent: certification.Subject = .{ .task = copy.task };
    const work: certification.Subject = .{ .task = copy.task, .work = copy.work };
    try std.testing.expectEqual(root.suspect != 0, try owner.suspected(parent));
    try std.testing.expect(try owner.suspected(work));
    const stored = try owner.exposure(parent, pair);
    if (root.uses == 0) {
        try std.testing.expectEqual(null, stored);
    } else {
        try std.testing.expectEqualDeep(root, stored.?);
        const common = try certification.Owner.archiveOverlap(&owner.namespace.store, stored.?);
        try std.testing.expectEqual(root.inherited, common);
    }
    try std.testing.expectEqualDeep(copy, (try owner.exposure(work, pair)).?);
    const suspects = try owner.suspects(a);
    defer a.free(suspects);
    try std.testing.expectEqual(1 + root.suspect, suspects.len);
    try std.testing.expectEqual(suspects.len, (try owner.statistics(a)).suspects);
    if (suspects.len == 2) try std.testing.expect(suspects[0].has_work != suspects[1].has_work);
    for (suspects) |row|
        try std.testing.expectEqualDeep(if (row.has_work == 0) root else copy, row);
}

fn prefixWitness(prior: PrefixRoot, revision: u64, migrate_work: bool) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture: IdentityFixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const path = try fixture.path("prefix-witness");
    var root: certification.Exposure = undefined;
    var copy: certification.Exposure = undefined;
    {
        var namespace = try native.Namespace.open(a, io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(a));
        const task = try submit(&service, a, "fork", text("fork"));
        const owner = service.certifier.?;
        const job = ForkHistory.jobAt(task, revision, true);
        const pair = job.pair.toPair();
        const parent: certification.Subject = .{ .task = task };
        root = .{ .task = task, .pair = job.pair, .uses = @intFromBool(prior != .absent) };
        if (prior == .marked) {
            root.first = 4;
            root.last = 4;
            root.unchecked = 1;
            root.suspect = 1;
            root.witness = .{ .issuer = 2, .sequence = 1, .step = 1, .field = 1 };
        }
        copy = .{
            .task = task,
            .pair = job.pair,
            .has_work = 1,
            .uses = 1,
            .first = revision,
            .last = revision,
            .unchecked = 1,
            .inherited = 1,
            .suspect = 1,
            .witness = .{ .issuer = 7, .sequence = 2, .step = 1, .field = 2 },
        };
        try namespace.store.begin();
        defer namespace.store.rollback();
        if (prior != .absent) try owner.putExposure(parent, pair, root);
        try owner.putExposure(job.subject(), pair, copy);
        try owner.importFence(pair, copy.witness);
        try recordForkRevision(owner, task, 2);
        if (revision <= 2) {
            root.uses += 1;
            root.unchecked += 1;
            root.inherited = 1;
            root.first = revision;
            if (prior != .marked) {
                root.last = revision;
                root.suspect = 1;
                root.witness = copy.witness;
            }
        }
        try checkPrefixWitness(owner, root, copy);
        const subject = if (migrate_work or root.uses == 0) job.subject() else parent;
        try owner.putExposure(subject, pair, (try owner.exposure(subject, pair)).?);
        try namespace.commit("test.prefix-migration");
    }
    var namespace = try native.Namespace.openExisting(a, io, path);
    defer expectCleanup(namespace.close());
    const roots = try fixture.launches.core(a, fixture.application.image);
    const host = native.kosmos.recordingHost(roots.host());
    var owner = try certification.Owner.init(a, &namespace, host, io, false);
    defer expectCleanup(owner.deinit());
    try checkPrefixWitness(&owner, root, copy);
}

test "native_certification. retired coverage keeps the original fence witness across migration" {
    try prefixWitness(.checked, 2, false);
    try prefixWitness(.checked, 3, true);
    try prefixWitness(.absent, 1, true);
    try prefixWitness(.marked, 2, true);
}

const ImportedRoot = enum { absent, later, credited, recorded };

fn importedPrefix(prior: ImportedRoot, cut: u64, tail: bool, migrate_work: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("imported-prefix");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const job = ForkHistory.jobAt(task, 4, true);
    const pair = job.pair.toPair();
    const parent: certification.Subject = .{ .task = task };
    const revisions: []const u64 = if (tail) &.{ 3, 4, 6 } else &.{ 3, 4 };
    const copy = writer.row(true, revisions.len, revisions);
    try writeTaggedFork(owner, copy, null);
    const restored = cut >= 3 and (prior == .absent or prior == .later);
    for (revisions) |rev| ledger.add(rev, if (restored and rev <= cut) .both else .work, null);
    if (prior == .later or prior == .credited) {
        ledger.add(7, .root, null);
        const uses: u64 = if (prior == .later) 1 else 3;
        try writeTaggedFork(owner, writer.row(false, uses, &.{7}), null);
    }
    if (prior == .recorded) {
        const key = task ++ std.mem.asBytes(&job.pair).*;
        const kind = @backingInt(certification.Kind.exposure_overlap);
        try store.putCertification(kind, &key, std.mem.asBytes(&@as(u64, 0)));
    }
    try recordForkImport(owner, task);
    try recordForkRevision(owner, task, cut);
    const has_root = restored or prior == .later or prior == .credited;
    try std.testing.expectEqual(has_root, try owner.exposure(parent, pair) != null);
    if (has_root) try ledger.check(owner, job);
    const witness: certification.Witness = .{ .issuer = 4, .sequence = 2, .step = 1, .field = 1 };
    try owner.importFence(pair, witness);
    try std.testing.expectEqual(has_root, try owner.suspected(parent));
    try std.testing.expect(try owner.suspected(job.subject()));
    const subject = if (migrate_work or !has_root) job.subject() else parent;
    try owner.putExposure(subject, pair, (try owner.exposure(subject, pair)).?);
    try std.testing.expectEqual(has_root, try owner.exposure(parent, pair) != null);
    if (has_root) {
        try ledger.check(owner, job);
        try std.testing.expectEqualDeep(witness, (try owner.exposure(parent, pair)).?.witness);
    }
}

test "native_certification. imported fixed coverage restores only missing root uses" {
    try importedPrefix(.absent, 4, false, true);
    try importedPrefix(.later, 4, true, false);
    try importedPrefix(.credited, 4, false, false);
    try importedPrefix(.recorded, 4, false, true);
    try importedPrefix(.absent, 2, false, true);
}

pub fn seedSingleFork(
    owner: *certification.Owner,
    job: certification.Job,
    separate: bool,
) !void {
    var row: certification.Exposure = .{
        .task = job.task,
        .pair = job.pair,
        .has_work = job.has_work,
        .uses = 1,
        .unchecked = 1,
        .first = job.revision,
        .last = job.revision,
    };
    var window: certification.ExposureWindow = .{ .fixed = .{} };
    try retainForkJob(owner, &window, job);
    try ForkHistory.writeOld(owner, row);
    try oldWindow(owner, job, window);
    row.has_work = 1 - job.has_work;
    if (separate) {
        var other = job;
        other.has_work = row.has_work;
        other.key.sequence += 1;
        window = .{ .fixed = .{} };
        try retainForkJob(owner, &window, other);
    }
    try writeTaggedFork(owner, row, window);
}

fn singleFork(work: bool, separate: bool, agree: bool, migrate: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("single-fork");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    const job = ForkHistory.jobAt(task, 4, work);
    try seedSingleFork(owner, job, separate);
    var ledger: ForkHistory.Publications = .{};
    if (separate) {
        var other = job;
        other.has_work = 1 - job.has_work;
        other.key.sequence += 1;
        ledger.add(4, if (work) .work else .root, job);
        ledger.add(4, if (work) .root else .work, other);
    } else ledger.add(4, .both, job);
    if (migrate) {
        const subject = job.subject();
        const pair = job.pair.toPair();
        try owner.putExposure(subject, pair, (try owner.exposure(subject, pair)).?);
    }
    try ledger.settle(owner, agree, work);
}

test "native_certification. a single legacy window shares keys with its tagged peer" {
    try singleFork(false, false, true, false);
    try singleFork(true, false, false, false);
    try singleFork(false, true, false, false);
    try singleFork(true, true, true, true);
}

fn recoveredWitness(work: bool, marked: bool, agree: bool, migrate_work: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("recovered-witness");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    try held.namespace.store.begin();
    defer held.namespace.store.rollback();
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const job = ForkHistory.jobAt(task, 1, work);
    const pair = job.pair.toPair();
    const parent: certification.Subject = .{ .task = task };
    const zero: certification.Subject = .{ .task = task, .work = @splat(0) };
    var root = writer.row(false, 1, &.{});
    var copy = writer.row(true, 1, &.{11});
    if (marked) {
        root.suspect = 1;
        root.witness = .{ .issuer = 1, .sequence = 1, .step = 1, .field = 2 };
    }
    try owner.putExposure(parent, pair, root);
    try owner.putExposure(zero, pair, copy);
    copy.witness = .{ .issuer = 2, .sequence = 2, .step = 1, .field = 1 };
    try owner.importFence(pair, copy.witness);
    copy.suspect = 1;
    try writer.keep(&writer.legacy, 1, work, if (work) .work else .root);
    try oldWindow(owner, job, writer.legacy);
    try recordForkRevision(owner, task, 11);
    ledger.add(11, .work, null);
    if (work) {
        copy.uses += 1;
        copy.first = 1;
        copy.unchecked += 1;
    } else {
        root.uses += 1;
        root.first = 1;
        root.last = 1;
        root.unchecked = 1;
        root.suspect = 1;
        if (!marked) root.witness = copy.witness;
    }
    try checkPrefixWitness(owner, root, copy);
    const subject = if (migrate_work) zero else parent;
    try owner.putExposure(subject, pair, (try owner.exposure(subject, pair)).?);
    try checkPrefixWitness(owner, root, copy);
    try ledger.settle(owner, agree, false);
}

test "native_certification. recovered root publication keeps the first covering witness" {
    try recoveredWitness(false, false, true, false);
    try recoveredWitness(false, true, false, true);
    try recoveredWitness(true, false, false, true);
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
            const key = chosen.key.toKey();
            const active = service.active orelse return error.MissingResident;
            try std.testing.expect(active.turn == null and active.root_control == null);
            try std.testing.expectEqual(key, active.driver.work.custodyKey().?);
            try std.testing.expect(namespace.custody.contains(.{ key.issuer, key.sequence }));
            try std.testing.expectEqual(0, namespace.refusals.count);
            return key;
        }
        return error.NoAdaptiveSelection;
    }
};

fn retainCloseRecheck(service: *OwnerService, scratch: std.mem.Allocator) !void {
    const a = service.allocator;
    const active = service.active.?;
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
    try std.testing.expect(!namespace.custody.contains(.{ key.issuer, key.sequence }));
    try std.testing.expectEqual(failure != .none, namespace.store.fenced);
}

test "native_certification. close retries after surrender fails before or during settlement" {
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

fn zeroWorkAt(owner: *certification.Owner, task: [16]u8, revision: u64) !void {
    return zeroWorkHistory(owner, task, revision, 0);
}

fn zeroWorkHistory(
    owner: *certification.Owner,
    task: [16]u8,
    revision: u64,
    realization: u64,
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
        .realization_revision = realization,
        .control_revision = 1,
        .schedule = .parked,
        .event_watermark = 1,
        .policy = .{},
    };
    try store.createRecord(native.workspace.Work, "workspace_work", work.id, task, work);
}

const ClockCase = enum { crowded, distinct, later, imported };

fn workspaceClocks(mode: ClockCase, work: bool, keyed: bool, agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("workspace-clocks");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    const job = ForkHistory.jobAt(task, 2, work);
    const pair = job.pair.toPair();
    const peer = ForkHistory.jobAt(task, 1, !work).subject();
    const later = mode == .later or mode == .distinct;
    const last: u64 = if (later) 3 else 1;
    const high: u64 = if (mode == .later) 2 else 3;
    try rootAt(owner, task, 0, if (!work) high else 3);
    try zeroWorkAt(owner, task, if (work) high else 3);
    if (mode == .imported) try recordForkImport(owner, task);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var row = writer.row(work, if (keyed) 3 else 2, &.{ 1, last });
    row.inherited = 0;
    row.suspect = 1;
    row.witness = .{ .issuer = 2, .sequence = 3, .field = 1, .step = 1 };
    var window: certification.ExposureWindow = .{
        .fixed = .{ .count = 2, .first = 1, .last = last },
    };
    if (keyed) {
        try retainForkJob(owner, &window, job);
        row.unchecked += 1;
        row.last = @max(last, job.revision);
    }
    try owner.putExposure(job.subject(), pair, row);
    if (keyed) try writeTaggedFork(owner, row, window);
    const mixed = mode == .crowded or mode == .later;
    try std.testing.expectEqual(mixed, try owner.suspected(peer));
    if (!mixed) {
        try std.testing.expect(try owner.exposure(peer, pair) == null);
        return;
    }
    ledger.add(1, .both, null);
    ledger.add(last, .both, null);
    if (keyed) ledger.add(job.revision, if (work) .work else .root, job);
    try ledger.check(owner, job);
    const recovered = (try owner.exposure(peer, pair)).?;
    try std.testing.expectEqualDeep(row.witness, recovered.witness);
    try owner.putExposure(peer, pair, recovered);
    if (keyed) try ledger.settle(owner, agree, false);
    try ledger.check(owner, job);
}

test "native_certification. a promoted fixed range must fit its workspace or root clock" {
    for ([_]bool{ false, true }) |work| {
        try workspaceClocks(.distinct, work, false, true);
        try workspaceClocks(.imported, work, true, true);
        try workspaceClocks(.crowded, work, false, true);
        try workspaceClocks(.crowded, work, true, false);
        try workspaceClocks(.later, work, true, true);
    }
}

fn residualClocks(advanced: bool, extra: bool, checked: bool, migrate_work: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("residual-clocks");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 1, 7);
    try recordForkClocks(owner, task, 3, if (advanced) 6 else 3);
    if (extra) try zeroWorkAt(owner, task, 7);
    const job = ForkHistory.jobAt(task, 6, true);
    const pair = job.pair.toPair();
    const parent: certification.Subject = .{ .task = task };
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var row = writer.row(true, if (checked) 4 else 2, &.{6});
    row.suspect = 1;
    row.witness = .{ .issuer = 2, .sequence = 3, .field = 1, .step = 1 };
    try owner.putExposure(job.subject(), pair, row);
    const mixed = !advanced and !extra;
    try std.testing.expectEqual(mixed, try owner.suspected(parent));
    if (!mixed) {
        try std.testing.expect(try owner.exposure(parent, pair) == null);
        return;
    }
    ledger.add(6, .both, null);
    try ledger.check(owner, job);
    const root = (try owner.exposure(parent, pair)).?;
    try std.testing.expectEqualDeep(row.witness, root.witness);
    const subject = if (migrate_work) job.subject() else parent;
    try owner.putExposure(subject, pair, (try owner.exposure(subject, pair)).?);
    try ledger.check(owner, job);
}

test "native_certification. post-activation fixed coverage outlives a stationary residual" {
    try residualClocks(true, false, false, false);
    try residualClocks(false, true, false, false);
    try residualClocks(false, false, false, true);
    try residualClocks(false, false, true, false);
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

fn advanceZero(
    comptime T: type,
    comptime kind: []const u8,
    owner: *certification.Owner,
    task: [16]u8,
    revision: u64,
) !void {
    const a = owner.allocator;
    const store = &owner.namespace.store;
    const bytes = (try store.recordBytes(a, kind, @splat(0), task)).?;
    defer a.free(bytes);
    var current = try contracts.decodeOwned(T, a, bytes);
    defer current.deinit();
    current.value.execution_revision = revision;
    try store.putTurnRecord(T, kind, @splat(0), task, current.value);
}

const ClockHistory = enum { distinct, crowded, unfenced, credited, single };

fn inspectClocks(
    owner: *certification.Owner,
    row: certification.Exposure,
    shared: bool,
) !void {
    const store = &owner.namespace.store;
    try store.beginReadOnly();
    defer store.rollback();
    var rows = try certification.Owner.storedExposures(owner.allocator, store, row.task);
    defer rows.deinit(owner.allocator);
    var subjects = [_]bool{ false, false };
    for (rows.items) |value| {
        if (!contracts.eql(row.pair, value.pair)) continue;
        try std.testing.expectEqualDeep(row.work, value.work);
        try std.testing.expect(value.has_work <= 1 and !subjects[value.has_work]);
        subjects[value.has_work] = true;
        try std.testing.expectEqual(row.unchecked, value.unchecked);
        try std.testing.expectEqual(row.first, value.first);
        try std.testing.expectEqual(row.last, value.last);
        try std.testing.expectEqualDeep(row.witness, value.witness);
        try std.testing.expectEqual(row.suspect, value.suspect);
        if (value.has_work == 0) {
            const common = try certification.Owner.archiveOverlap(store, value);
            try std.testing.expectEqual(if (shared) row.unchecked else 0, common);
        }
    }
    try std.testing.expect(subjects[row.has_work]);
    try std.testing.expectEqual(shared, subjects[1 - row.has_work]);
}

fn settledClocks(mode: ClockHistory, work: bool, activate: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("settled-clocks");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    const job = ForkHistory.jobAt(task, 2, work);
    const pair = job.pair.toPair();
    const peer = ForkHistory.jobAt(task, 1, !work).subject();
    const fixed: []const u64 = switch (mode) {
        .distinct, .unfenced => &.{ 2, 5, 3 },
        .crowded => &.{ 1, 1 },
        .credited => &.{ 4, 5 },
        .single => &.{5},
    };
    const high: u64 = if (mode == .distinct) 5 else 3;
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const credited = mode == .credited or mode == .single;
    var row = writer.row(work, fixed.len + @as(u64, @intFromBool(credited)), fixed);
    row.inherited = 0;
    if (mode != .unfenced) {
        row.suspect = 1;
        row.witness = .{ .issuer = 2, .sequence = 3, .field = 1, .step = 1 };
    }
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 0, if (work) 5 else high);
    try zeroWorkAt(owner, task, if (work) high else 5);
    try owner.putExposure(job.subject(), pair, row);
    try held.namespace.commit("test.legacy-clocks");
    if (inspect) try inspectClocks(owner, row, mode != .distinct);
    try reopenCoverage(owner);
    const head = store.head;
    try reopenCoverage(owner);
    try std.testing.expectEqualDeep(head, store.head);
    try store.begin();
    if (mode == .distinct) {
        try std.testing.expect(try owner.exposure(peer, pair) == null);
        return;
    }
    for (fixed) |revision| ledger.add(revision, .both, null);
    if (activate) {
        try owner.activateController(task, @splat(7), @splat(8));
        try rootAt(owner, task, 1, 6);
    } else if (mode == .unfenced) {
        const used: certification.Certified = .{ .pair = pair, .attempt = null };
        try owner.settle(job.subject(), 4, used, held.service.roots.source(), null);
        ledger.add(4, if (work) .work else .root, null);
    } else if (work) {
        try advanceZero(native.workspace.Work, "workspace_work", owner, task, 5);
    } else try rootAt(owner, task, 0, 5);
    if (mode == .unfenced) try owner.importFence(pair, .{ .issuer = 1, .sequence = 7 });
    try std.testing.expect(try owner.suspected(peer));
    try ledger.check(owner, job);
}

test "native_certification. mixed coverage survives activation before any peer write" {
    for ([_]bool{ false, true }) |work| {
        try settledClocks(.crowded, work, true, false);
        try settledClocks(.distinct, work, false, true);
    }
}

test "native_certification. an unfenced mixed prefix survives export and another use" {
    for ([_]bool{ false, true }) |work| {
        try settledClocks(.unfenced, work, false, false);
        try settledClocks(.unfenced, work, true, true);
    }
}

test "native_certification. a checked first use can leave only later peer revisions" {
    for ([_]bool{ false, true }) |work| {
        try settledClocks(.credited, work, false, true);
        try settledClocks(.single, work, true, false);
    }
}

fn settledResidual(extended: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("settled-residual");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 1, 7);
    try recordForkClocks(owner, task, 3, 3);
    const job = ForkHistory.jobAt(task, 6, true);
    const pair = job.pair.toPair();
    const parent: certification.Subject = .{ .task = task };
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const fixed: []const u64 = if (extended) &.{ 2, 3, 6 } else &.{6};
    var row = writer.row(true, fixed.len + 1, fixed);
    row.inherited = 1;
    row.suspect = 1;
    row.witness = .{ .issuer = 2, .sequence = 3, .field = 1, .step = 1 };
    try owner.putExposure(job.subject(), pair, row);
    try held.namespace.commit("test.legacy-residual");
    for (fixed) |revision| ledger.add(revision, .both, null);
    if (inspect) try ledger.check(owner, job);
    try reopenCoverage(owner);
    try store.begin();
    try advanceZero(native.testing.state.ControllerResidual, "controller_residual", owner, task, 6);
    try std.testing.expect(try owner.suspected(parent));
    try ledger.check(owner, job);
}

test "native_certification. advancing a residual preserves the earlier shared range" {
    try settledResidual(false, false);
    try settledResidual(true, true);
}

const SlotHistory = enum { separate, shared, admission, reserved, free, full };

fn publicationSlots(mode: SlotHistory, work: bool, agree: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("publication-slots");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    const pending = mode == .reserved or mode == .free or mode == .full;
    const shared = mode == .shared or mode == .reserved or mode == .full;
    const job = ForkHistory.jobAt(task, if (mode == .reserved) 1 else 2, work);
    const pair = job.pair.toPair();
    const peer = ForkHistory.jobAt(task, 1, !work).subject();
    const revisions: []const u64 = switch (mode) {
        .separate, .shared => &.{1},
        .admission => &.{0},
        .reserved, .free => &.{ 1, 3 },
        .full => &.{ 1, 2, 3 },
    };
    const limit: u64 = if (pending) 4 else 1;
    const uses: u64 = switch (mode) {
        .separate => if (work) 1 else 2,
        .shared => if (work) 2 else 3,
        .admission, .reserved, .free => 3,
        .full => 4,
    };
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var row = writer.row(work, uses, revisions);
    row.inherited = 0;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 0, limit);
    try zeroWorkAt(owner, task, limit);
    var window: certification.ExposureWindow = .{ .fixed = .{} };
    for (revisions) |revision| {
        window.fixed.add(revision);
        ledger.add(revision, .both, null);
    }
    if (pending) {
        try retainForkJob(owner, &window, job);
        row.unchecked += 1;
        ledger.add(job.revision, if (work) .work else .root, job);
    }
    try writeTaggedFork(owner, row, if (pending) window else null);
    try held.namespace.commit("test.publication-slots");
    if (!pending) try inspectClocks(owner, row, shared);
    try reopenCoverage(owner);
    try store.begin();
    if (!shared) {
        try std.testing.expect(try owner.exposure(peer, pair) == null);
        return;
    }
    try std.testing.expect(try owner.exposure(peer, pair) != null);
    if (pending) try ledger.settle(owner, agree, false);
    try ledger.check(owner, job);
    try owner.importFence(pair, .{ .issuer = 2, .sequence = 9 });
    try std.testing.expect(try owner.suspected(peer));
}

test "native_certification. checked uses occupy publication slots before a fence" {
    for ([_]bool{ false, true }) |work| {
        try publicationSlots(.separate, work, false);
        try publicationSlots(.shared, work, false);
    }
}

test "native_certification. admission cannot be an unchecked workspace use" {
    try publicationSlots(.admission, false, false);
}

test "native_certification. retained revisions reserve distinct publication slots" {
    for ([_]bool{ false, true }) |work| {
        try publicationSlots(.free, work, false);
        try publicationSlots(.reserved, work, true);
        try publicationSlots(.full, work, false);
    }
}

fn zeroBoot(owner: *certification.Owner, task: [16]u8) !void {
    const store = &owner.namespace.store;
    const State = native.testing.state;
    const object = try store.putObject("boot");
    const change: State.ControllerSuccession = .{
        .id = @splat(0),
        .task = task,
        .command = object,
        .predecessor = @splat(3),
        .handoff = @splat(8),
        .checkpoint = object,
        .outcome = object,
        .event_cut = 1,
        .next_message = 1,
        .policy = object,
        .phase = .activated,
        .activated_epoch = 1,
        .activation_event = 10,
        .residual = @splat(7),
    };
    try store.createRecord(
        State.ControllerSuccession,
        "controller_succession",
        change.id,
        task,
        change,
    );
}

const BootHistory = enum { copied, separate, released };

fn bootPublication(mode: BootHistory, export_first: bool, advance: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("boot-publication");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    const job = ForkHistory.jobAt(task, 9, true);
    const pair = job.pair.toPair();
    const shared = mode != .separate;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 1, if (mode == .released) 5 else 10);
    try zeroBoot(owner, task);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var boot = writer.row(true, 1, &.{9});
    boot.inherited = 0;
    var root = writer.row(false, 2, &.{ 1, 9 });
    root.inherited = @intFromBool(mode == .copied);
    try writeTaggedFork(owner, boot, null);
    try writeTaggedFork(owner, root, null);
    try held.namespace.commit("test.boot-publication");
    ledger.add(1, .root, null);
    ledger.add(9, if (shared) .both else .work, null);
    if (!shared) ledger.add(9, .root, null);
    if (export_first) try ledger.check(owner, job);
    try reopenCoverage(owner);
    const head = store.head;
    try reopenCoverage(owner);
    try std.testing.expectEqualDeep(head, store.head);
    try store.begin();
    if (advance) try rootAt(owner, task, 1, 12);
    try owner.activateController(task, @splat(0), @splat(4));
    const peer = (try owner.exposure(job.subject(), pair)).?;
    try std.testing.expectEqual(@as(u64, if (shared) 2 else 3), peer.unchecked);
    try std.testing.expectEqual(@as(u64, if (shared) 1 else 2), peer.inherited);
    try std.testing.expectEqual(2, try certification.Owner.archiveOverlap(store, root));
}

test "native_certification. a fixed boot copy is counted once at export" {
    try bootPublication(.copied, true, false);
}

test "native_certification. a boot copy survives a second activation" {
    try bootPublication(.copied, false, true);
    try bootPublication(.released, false, true);
}

test "native_certification. coincident boot and root revisions can be independent" {
    try bootPublication(.separate, true, true);
}

const LegacyRole = enum { preparing, rejected, early_work, independent };

fn historicalSuccession(
    owner: *certification.Owner,
    task: [16]u8,
    id: u8,
    phase: @FieldType(native.testing.state.ControllerSuccession, "phase"),
    epoch: ?u64,
) !void {
    return admittedSuccession(owner, task, id, phase, epoch, null);
}

fn admittedSuccession(
    owner: *certification.Owner,
    task: [16]u8,
    id: u8,
    phase: @FieldType(native.testing.state.ControllerSuccession, "phase"),
    epoch: ?u64,
    admission: ?u64,
) !void {
    try successionWithWork(owner, task, id, phase, epoch, admission, null, null);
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

fn checkHistoricalCoverage(
    owner: *certification.Owner,
    row: certification.Exposure,
    shared: bool,
    inspect: bool,
) !void {
    const store = &owner.namespace.store;
    const peer = ForkHistory.jobAt(row.task, 1, row.has_work == 0).subject();
    if (inspect) try inspectClocks(owner, row, shared);
    try reopenCoverage(owner);
    const head = store.head;
    try reopenCoverage(owner);
    try std.testing.expectEqualDeep(head, store.head);
    try store.begin();
    defer store.rollback();
    const pair = row.pair.toPair();
    try std.testing.expectEqual(shared, try owner.exposure(peer, pair) != null);
    try owner.importFence(pair, .{ .issuer = 4, .sequence = 2 });
    const subject = ForkHistory.jobAt(row.task, 1, row.has_work != 0).subject();
    try std.testing.expect(try owner.suspected(subject));
    try std.testing.expectEqual(shared, try owner.suspected(peer));
    if (!shared) return;
    const parent = (try owner.exposure(.{ .task = row.task }, pair)).?;
    const common = try certification.Owner.archiveOverlap(store, parent);
    try std.testing.expectEqual(row.unchecked, common);
}

fn legacyRole(mode: LegacyRole, imported: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("legacy-role");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const independent = mode == .independent;
    try store.begin();
    defer store.rollback();
    if (imported) {
        try recordForkImport(owner, task);
        try recordForkRevision(owner, task, 4);
        if (mode == .early_work or independent) {
            try zeroWorkAt(owner, task, if (independent) 4 else 2);
        }
    } else {
        try rootAt(owner, task, 0, 5);
        try zeroWorkAt(owner, task, 5);
    }
    if (mode == .preparing or mode == .rejected) {
        const State = native.testing.state;
        const phase: @FieldType(State.ControllerSuccession, "phase") =
            if (mode == .preparing) .preparing else .rejected;
        try historicalSuccession(owner, task, 0, phase, null);
    } else if (!imported) try historicalSuccession(owner, task, 0, .ready, null);
    const fixed: []const u64 = if (imported) &.{ 3, 4 } else &.{ 5, 5 };
    var row = writer.row(imported or independent, 2, fixed);
    if (!imported) row.inherited = 0;
    row.suspect = 1;
    row.witness = .{ .issuer = 4, .sequence = 2 };
    const subject = ForkHistory.jobAt(task, 1, row.has_work != 0).subject();
    try owner.putExposure(subject, row.pair.toPair(), row);
    try held.namespace.commit("test.legacy-role");
    try checkHistoricalCoverage(owner, row, !independent, inspect);
}

test "native_certification. inactive successions cannot hide workspace publications" {
    try legacyRole(.preparing, false, true);
    try legacyRole(.rejected, false, false);
}

test "native_certification. imported prefixes exclude roles unable to publish at the cut" {
    try legacyRole(.rejected, true, true);
    try legacyRole(.preparing, true, false);
    try legacyRole(.early_work, true, false);
}

test "native_certification. independent zero publishers retain separate coverage" {
    try legacyRole(.independent, true, true);
    try legacyRole(.independent, false, true);
}

const Occupation = enum { omitted, refusal, other, outside, retained, later, unrelated };

fn occupyHistory(owner: *certification.Owner, row: certification.Exposure, mode: Occupation) !void {
    if (mode != .omitted and mode != .refusal) {
        var second = row;
        second.pair.compiler = @splat(0x7a);
        second.pair.code = @splat(0x7b);
        if (mode == .unrelated) second.pair.artifact = @splat(0x7c);
        second.first = if (mode == .outside or mode == .later) 2 else 1;
        if (mode == .retained or mode == .later) {
            var window: certification.ExposureWindow = .{ .fixed = .{} };
            second.last = second.first + 1;
            second.unchecked = 2;
            for ([_]u64{ second.first, second.last }) |revision| {
                var job = ForkHistory.jobAt(row.task, revision, false);
                job.pair = second.pair;
                try retainForkJob(owner, &window, job);
            }
            return writeTaggedFork(owner, second, window);
        }
        second.uses = 1;
        second.last = second.first;
        return ForkHistory.writeOld(owner, second);
    }
    const omission: certification.Overflow = .{
        .key = .{},
        .pair = row.pair,
        .task = row.task,
        .ordinal = 2,
        .bytes = 0,
        .estimate = 1,
        .obligation = .probation,
        .outcome = if (mode == .omitted) .publication else .refusal,
        .has_work = 1,
        .work = @splat(0),
        .revision = 1,
        .boundary = .no_program_slot,
    };
    const id = certification.Overflow.id(row.pair, omission.ordinal);
    const kind = @backingInt(certification.Kind.overflow);
    try owner.namespace.store.putCertification(kind, &id, std.mem.asBytes(&omission));
}

fn occupiedPublication(mode: Occupation, high: bool, reverse: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("occupied-publication");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 0, if (high) 5 else if (mode == .outside) 2 else 1);
    try zeroWorkAt(owner, task, 1);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const row = writer.row(false, 2, &.{1});
    if (reverse) try occupyHistory(owner, row, mode);
    try writeTaggedFork(owner, row, null);
    if (!reverse) try occupyHistory(owner, row, mode);
    try held.namespace.commit("test.other-publisher");
    const shared = mode == .omitted or mode == .other or mode == .retained;
    try checkHistoricalCoverage(owner, row, shared, high);
}

test "native_certification. omitted publications identify the other contributor" {
    try occupiedPublication(.omitted, false, false);
    try occupiedPublication(.omitted, true, true);
}

test "native_certification. different pairs cannot share one publication slot" {
    try occupiedPublication(.other, false, true);
    try occupiedPublication(.other, true, false);
    try occupiedPublication(.retained, true, true);
}

test "native_certification. refusals and distinct slots do not imply a shared publication" {
    try occupiedPublication(.refusal, false, true);
    try occupiedPublication(.outside, false, false);
    try occupiedPublication(.later, true, false);
    try occupiedPublication(.unrelated, true, true);
}

fn laterBoot(mode: BootHistory, first: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("boot-history");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &owner.namespace.store;
    const job = ForkHistory.jobAt(task, 9, true);
    const shared = mode != .separate;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 2, if (mode == .released) 5 else 10);
    try historicalSuccession(owner, task, if (first) 0 else 2, .activated, 1);
    try historicalSuccession(owner, task, if (first) 2 else 0, .activated, 2);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var boot = writer.row(true, 1, &.{9});
    boot.inherited = 0;
    var root = writer.row(false, 2, &.{ 1, 9 });
    root.inherited = @intFromBool(mode == .copied);
    try writeTaggedFork(owner, boot, null);
    try writeTaggedFork(owner, root, null);
    try held.namespace.commit("test.boot-history");
    ledger.add(1, .root, null);
    ledger.add(9, if (shared) .both else .work, null);
    if (!shared) ledger.add(9, .root, null);
    if (inspect) try ledger.check(owner, job);
    try reopenCoverage(owner);
    try store.begin();
    try rootAt(owner, task, 2, 12);
    try ledger.check(owner, job);
    try owner.activateController(task, @splat(0), @splat(4));
    const peer = (try owner.exposure(job.subject(), job.pair.toPair())).?;
    try std.testing.expectEqual(@as(u64, if (shared) 2 else 3), peer.unchecked);
}

test "native_certification. later activations preserve an older boot overlap" {
    try laterBoot(.copied, true, true);
    try laterBoot(.released, true, false);
}

test "native_certification. a second boot copy survives recovery and export" {
    try laterBoot(.copied, false, false);
    try laterBoot(.released, false, true);
}

test "native_certification. separate boot histories stay distinct after two activations" {
    try laterBoot(.separate, true, false);
    try laterBoot(.separate, false, true);
}

const PublisherHistory = enum { earlier, activated, offline, independent };

fn publicationOrder(mode: PublisherHistory, work: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("publication-order");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, @intFromBool(mode == .activated), 5);
    try zeroWorkAt(owner, task, 5);
    switch (mode) {
        .earlier => try admittedSuccession(owner, task, 0, .ready, null, 6),
        .activated => try historicalSuccession(owner, task, 2, .activated, 1),
        .offline => try recordArrival(owner, task, null),
        .independent => try admittedSuccession(owner, task, 0, .ready, null, 2),
    }
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var row = writer.row(work, 2, &.{ 5, 5 });
    row.inherited = if (mode == .offline) 2 else 0;
    row.suspect = 1;
    row.witness = .{ .issuer = 2, .sequence = 8 };
    try owner.putExposure(ForkHistory.jobAt(task, 5, work).subject(), row.pair.toPair(), row);
    try held.namespace.commit("test.publication-order");
    try checkHistoricalCoverage(owner, row, mode != .independent, inspect);
}

test "native_certification. later adoption cannot account for earlier coincident uses" {
    try publicationOrder(.earlier, true, true);
    try publicationOrder(.independent, true, true);
}

test "native_certification. nonzero activation preserves earlier shared coverage" {
    try publicationOrder(.activated, true, false);
    try publicationOrder(.activated, false, true);
}

test "native_certification. offline inheritance preserves coincident publications" {
    try publicationOrder(.offline, false, true);
    try publicationOrder(.offline, true, false);
}

fn dormantResidual(credited: bool, advanced: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("dormant-residual");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 2, 7);
    try recordForkClocks(owner, task, 3, if (advanced) 6 else 3);
    try historicalSuccession(owner, task, 2, .activated, 2);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var row = if (credited) writer.row(true, 1, &.{}) else writer.row(true, 2, &.{6});
    row.suspect = 1;
    row.witness = .{ .issuer = 3, .sequence = 7 };
    if (credited) {
        try ForkHistory.writeOld(owner, row);
        const id = task ++ row.work ++ std.mem.asBytes(&row.pair).*;
        const suspect = @backingInt(certification.Kind.suspect);
        try store.putCertification(suspect, &id, std.mem.asBytes(&row));
    } else {
        const peer = ForkHistory.jobAt(task, 6, true).subject();
        try owner.putExposure(peer, row.pair.toPair(), row);
    }
    try held.namespace.commit("test.dormant-residual");
    if (inspect) try expectWitness(owner, row, !advanced);
    try reopenCoverage(owner);
    try expectWitness(owner, row, !advanced);
    try store.begin();
    const work = ForkHistory.jobAt(task, 6, true).subject();
    try owner.putExposure(work, row.pair.toPair(), (try owner.exposure(work, row.pair.toPair())).?);
    try held.namespace.commit("test.migrated-residual");
    try expectWitness(owner, row, !advanced);
}

fn expectWitness(owner: *certification.Owner, row: certification.Exposure, shared: bool) !void {
    const rows = try owner.suspects(owner.allocator);
    defer owner.allocator.free(rows);
    var seen = [_]bool{ false, false };
    for (rows) |value| {
        if (!contracts.eql(value.task, row.task) or !contracts.eql(value.pair, row.pair)) continue;
        try std.testing.expect(!seen[value.has_work]);
        seen[value.has_work] = true;
        try std.testing.expectEqualDeep(row.witness, value.witness);
        try std.testing.expectEqual(row.unchecked, value.unchecked);
    }
    try std.testing.expectEqual(shared, seen[0]);
    try std.testing.expect(seen[1]);
    try inspectClocks(owner, row, shared);
}

test "native_certification. later activations retain the stationary residual source" {
    try dormantResidual(false, false, true);
    try dormantResidual(false, true, false);
}

test "native_certification. credit before activation preserves suspicion without debt" {
    try dormantResidual(true, false, false);
    try dormantResidual(true, true, true);
}

const JointHistory = enum { fixed, pending, work_first, switched, unbound };

fn jointPublication(mode: JointHistory, reverse: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("joint-publication");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    const switched = mode == .switched or mode == .unbound;
    try rootAt(owner, task, 0, if (switched) 2 else 1);
    try zeroWorkHistory(owner, task, 2, @intFromBool(mode == .switched));
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var row = if (switched) writer.row(true, 2, &.{ 1, 2 }) else writer.row(false, 2, &.{1});
    row.inherited = 0;
    row.suspect = 1;
    row.witness = .{ .issuer = 4, .sequence = 5 };
    const subject = ForkHistory.jobAt(task, 1, switched).subject();
    if (reverse) try owner.putExposure(subject, row.pair.toPair(), row);
    var other = if (switched)
        writer.row(true, 1, &.{2})
    else
        writer.row(mode == .work_first, 2, &.{ 1, 2 });
    other.inherited = 0;
    other.pair.compiler = @splat(0x7a);
    other.pair.code = @splat(0x7b);
    if (switched) other.pair.artifact = @splat(0x7c);
    try ForkHistory.writeOld(owner, other);
    if (mode == .pending) {
        var window: certification.ExposureWindow = .{
            .fixed = .{ .count = 1, .first = 1, .last = 1 },
        };
        var job = ForkHistory.jobAt(task, 2, true);
        job.pair = other.pair;
        try retainForkJob(owner, &window, job);
        try oldWindow(owner, job, window);
    }
    if (!reverse) try owner.putExposure(subject, row.pair.toPair(), row);
    try held.namespace.commit("test.joint-publication");
    const shared = mode != .work_first and mode != .unbound;
    try checkHistoricalCoverage(owner, row, shared, inspect);
}

test "native_certification. a creator with a shorter clock occupies the only possible slot" {
    try jointPublication(.fixed, false, true);
    try jointPublication(.pending, true, false);
}

test "native_certification. realized work cannot publish twice at one execution revision" {
    try jointPublication(.switched, true, true);
}

test "native_certification. independent publishers do not occupy the competing slot" {
    try jointPublication(.work_first, true, false);
    try jointPublication(.unbound, false, true);
}

const CoexistingBoot = enum { distinct, covered, converted, agreed, released };

fn coexistingBoot(mode: CoexistingBoot, reverse: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("coexisting-boot");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    const distinct = mode == .distinct;
    try rootAt(owner, task, if (distinct) 2 else 1, 4);
    if (distinct) try historicalSuccession(owner, task, 2, .activated, 1);
    try historicalSuccession(owner, task, 0, .activated, if (distinct) 2 else 1);
    try zeroWorkAt(owner, task, 1);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const uses: u64 = if (mode == .converted or mode == .agreed) 2 else 1;
    var work = writer.row(true, uses, switch (mode) {
        .converted => &.{ 1, 9 },
        .distinct => &.{1},
        else => &.{9},
    });
    work.inherited = 0;
    var root = writer.row(false, 1 + uses, if (mode == .converted) &.{ 0, 1, 9 } else &.{ 1, 9 });
    root.inherited = if (mode == .released) 0 else if (mode == .converted) 2 else 1;
    if (reverse) try writeTaggedFork(owner, work, null);
    try writeTaggedFork(owner, root, null);
    if (!reverse) try writeTaggedFork(owner, work, null);
    try held.namespace.commit("test.coexisting-boot");
    const expected: u64 = if (distinct) 0 else work.unchecked;
    if (inspect) {
        const overlap = try certification.Owner.archiveOverlap(store, root);
        try std.testing.expectEqual(expected, overlap);
    }
    try reopenCoverage(owner);
    const head = store.head;
    try reopenCoverage(owner);
    try std.testing.expectEqualDeep(head, store.head);
    const common = try certification.Owner.archiveOverlap(store, root);
    try std.testing.expectEqual(expected, common);
}

test "native_certification. a zero boot copies contributing work without double counting" {
    try coexistingBoot(.converted, false, true);
    try coexistingBoot(.agreed, true, false);
    try coexistingBoot(.covered, false, false);
    try coexistingBoot(.released, true, true);
}

test "native_certification. a later workspace can coincide with an independent root" {
    try coexistingBoot(.distinct, false, true);
}

const CopyTiming = enum { converter, later, advanced };

fn conversionOverlap(early: bool, timing: CopyTiming, reverse: bool, inspect: bool) !void {
    const later = timing == .later;
    var held: VerifierFixture = undefined;
    try held.init("conversion-overlap");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, if (later) 2 else 1, 4);
    if (!later) try zeroWorkAt(owner, task, 1);
    const converter: [32]u8 = @splat(if (timing == .converter) 0 else 8);
    const a = held.fixture.arena.allocator();
    const prior = if (timing == .advanced)
        (try held.service.workspaceWork(a, task, @splat(0))).value
    else
        null;
    try successionWithWork(owner, task, 0, .activated, 1, 6, converter, prior);
    if (prior != null) try advanceZero(native.workspace.Work, "workspace_work", owner, task, 2);
    if (later) {
        try successionWithWork(owner, task, 2, .activated, 2, 12, @splat(7), null);
        try zeroWorkAt(owner, task, 1);
    }
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var work = writer.row(true, 2, &.{ 1, 9 });
    work.inherited = 0;
    var root = if (later)
        writer.row(false, 3, &.{ 1, 9, 15 })
    else
        writer.row(false, 2, &.{ 1, 9 });
    root.inherited = if (later) 2 else @intFromBool(early);
    if (reverse) try writeTaggedFork(owner, work, null);
    try writeTaggedFork(owner, root, null);
    if (!reverse) try writeTaggedFork(owner, work, null);
    try held.namespace.commit("test.conversion-overlap");
    const copied: u64 = if (later) 1 else 2;
    if (inspect) try expectCopied(owner, root, copied);
    try reopenCoverage(owner);
    try expectCopied(owner, root, copied);
    const head = store.head;
    try reopenCoverage(owner);
    try std.testing.expectEqualDeep(head, store.head);
}

fn expectCopied(owner: *certification.Owner, root: certification.Exposure, copied: u64) !void {
    const count = try certification.Owner.archiveOverlap(&owner.namespace.store, root);
    try std.testing.expectEqual(copied, count);
}

test "native_certification. a converter remains copied after late comparison" {
    try conversionOverlap(true, .converter, false, true);
    try conversionOverlap(false, .converter, true, false);
}

test "native_certification. a later work does not share a prior boot copy" {
    try conversionOverlap(true, .later, false, false);
    try conversionOverlap(true, .later, true, true);
}

test "native_certification. a snapshot keeps the earlier work copy after progress" {
    try conversionOverlap(true, .advanced, true, true);
    try conversionOverlap(false, .advanced, false, false);
}

const KeyedBootHistory = enum { current, unmarked, shorter };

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
    const key: certification.Key = .{
        .issuer = first.key.issuer,
        .sequence = first.key.sequence + 1,
    };
    const record = try armedRecord(held.fixture.arena.allocator(), owner, source, key);
    try store.begin();
    defer store.rollback();
    if (release_first) try owner.releaseExposure(first, agree);
    try owner.settlePublication(.of(boot, .boot), 9, .{
        .pair = pair,
        .attempt = .{ .key = key, .pair = pair, .record = record },
    }, source, null);
    const pending = (try queuedJob(owner, .of(key))).?;
    try owner.activateController(task, @splat(5), boot.work.?);
    try historicalSuccession(owner, task, 2, .activated, 1);
    try rootAt(owner, task, 1, 4);
    if (!release_first) try owner.releaseExposure(first, agree);
    try owner.releaseExposure(pending, false);
    if (history == .unmarked) {
        const id = task ++ std.mem.asBytes(&first.pair).*;
        try store.deleteCertification(@backingInt(certification.Kind.exposure_overlap), &id);
    }
    try zeroWorkAt(owner, task, if (history == .shorter) 8 else 9);
    try held.namespace.commit("test.keyed-boot");
    const root = (try owner.exposure(.{ .task = task }, pair)).?;
    try std.testing.expectEqual(if (agree) @as(u64, 1) else 2, root.unchecked);
    if (inspect) try expectCopied(owner, root, 0);
    try reopenCoverage(owner);
    try expectCopied(owner, root, 0);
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

test "native_certification. a boot copied before overlap tracking stays separate" {
    try keyedBoot(true, false, true, .unmarked);
    try keyedBoot(false, true, false, .unmarked);
}

const Omission = enum { root, residual, earlier };

fn forkOmission(revision: u64, origin: Omission, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("fork-omission");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 1, revision);
    try recordForkClocks(owner, task, 3, revision);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const earlier = origin == .earlier;
    const fixed: []const u64 = if (earlier) &.{ 3, revision } else &.{revision};
    var row = writer.row(true, 2 * revision - 6, fixed);
    row.inherited = 1;
    row.suspect = 1;
    row.witness = .{ .issuer = 8, .sequence = 5 };
    const omission: certification.Overflow = .{
        .key = .{},
        .pair = row.pair,
        .task = task,
        .ordinal = 8,
        .bytes = 0,
        .estimate = 1,
        .obligation = .probation,
        .outcome = .publication,
        .has_work = @intFromBool(origin == .residual),
        .work = @splat(0),
        .revision = if (earlier) 3 else revision,
        .boundary = .evidence_unavailable,
    };
    const id = certification.Overflow.id(row.pair, omission.ordinal);
    const kind = @backingInt(certification.Kind.overflow);
    try store.putCertification(kind, &id, std.mem.asBytes(&omission));
    try owner.putExposure(.{ .task = task, .work = @splat(0) }, row.pair.toPair(), row);
    try held.namespace.commit("test.fork-omission");
    if (inspect) try checkOmission(owner, row, origin);
    try reopenCoverage(owner);
    try checkOmission(owner, row, origin);
}

fn checkOmission(owner: *certification.Owner, row: certification.Exposure, origin: Omission) !void {
    if (origin != .earlier) return expectWitness(owner, row, origin == .root);
    const root = (try owner.exposure(.{ .task = row.task }, row.pair.toPair())).?;
    try std.testing.expectEqual(1, root.unchecked);
    try std.testing.expectEqual(3, root.first);
    try std.testing.expectEqual(3, root.last);
    try expectCopied(owner, root, 1);
}

test "native_certification. recorded root publication survives residual progress" {
    try forkOmission(5, .root, true);
    try forkOmission(6, .root, false);
}

test "native_certification. a preactivation omission does not copy a later residual publication" {
    try forkOmission(5, .earlier, true);
    try forkOmission(6, .earlier, false);
}

fn creditedFork(progress: u64, first: bool, inspect: bool, related: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("credited-fork");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 2, 6);
    try recordForkAt(owner, task, 1, 1, .{ .id = 6, .change = 2, .event = 6 });
    try recordForkClocks(owner, task, 3, progress);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var row = writer.row(true, 1, &.{});
    row.suspect = 1;
    row.witness = .{ .issuer = 8, .sequence = 9 };
    var prior = row;
    prior.work = @splat(6);
    if (!related) prior.pair.code = @splat(7);
    if (first) try oldWitness(owner, prior);
    try oldWitness(owner, row);
    if (!first) try oldWitness(owner, prior);
    try held.namespace.commit("test.credited-fork");
    if (inspect) try expectForkSource(owner, row, related);
    try reopenCoverage(owner);
    try expectForkSource(owner, row, related);
    const head = store.head;
    try reopenCoverage(owner);
    try std.testing.expectEqualDeep(head, store.head);
}

fn oldWitness(owner: *certification.Owner, row: certification.Exposure) !void {
    try ForkHistory.writeOld(owner, row);
    const id = row.task ++ row.work ++ std.mem.asBytes(&row.pair).*;
    const kind = @backingInt(certification.Kind.suspect);
    try owner.namespace.store.putCertification(kind, &id, std.mem.asBytes(&row));
}

fn expectForkSource(owner: *certification.Owner, row: certification.Exposure, prior: bool) !void {
    const pair = row.pair.toPair();
    const root = try owner.exposure(.{ .task = row.task }, pair);
    try std.testing.expectEqual(prior, root != null);
    if (root) |found| {
        try std.testing.expectEqual(0, found.unchecked);
        try std.testing.expectEqualDeep(row.witness, found.witness);
        try expectCopied(owner, found, 0);
    }
    for ([_]u8{ 0, 6 }) |id| {
        const item: certification.Subject = .{ .task = row.task, .work = @splat(id) };
        try std.testing.expect(try owner.suspected(item));
    }
}

test "native_certification. an earlier residual keeps the credited root witness" {
    try creditedFork(5, true, true, true);
    try creditedFork(6, false, false, true);
}

fn offlineSlots(same: bool, reverse: bool, inspect: bool, revision: u64) !void {
    var held: VerifierFixture = undefined;
    try held.init("offline-slots");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 0, revision);
    try zeroWorkAt(owner, task, revision);
    try recordArrival(owner, task, null);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var row = writer.row(false, 2, &.{revision});
    row.inherited = 1;
    row.suspect = 1;
    row.witness = .{ .issuer = 3, .sequence = 7 };
    var other = writer.row(!same, 1, &.{revision});
    other.inherited = 1;
    other.pair.compiler = @splat(0x7a);
    other.pair.code = @splat(0x7b);
    if (reverse) try writeTaggedFork(owner, other, null);
    try owner.putExposure(.{ .task = task }, row.pair.toPair(), row);
    if (!reverse) try writeTaggedFork(owner, other, null);
    try held.namespace.commit("test.offline-slots");
    if (inspect) try inspectClocks(owner, row, same);
    try reopenCoverage(owner);
    try inspectClocks(owner, row, same);
    try inspectClocks(owner, other, false);
}

test "native_certification. offline publishers still occupy the same revision" {
    try offlineSlots(true, false, true, 1);
    try offlineSlots(true, true, false, 2);
}

test "native_certification. independent roles keep their own settled publications" {
    try offlineSlots(false, true, true, 1);
    try forkOmission(5, .residual, false);
    try creditedFork(6, true, true, false);
    try keyedBoot(true, false, false, .shorter);
}

fn abandonedResidual(stop: bool, tagged: bool, newer: bool, id: u8) !void {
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
    const stale = task ++ @as([32]u8, @splat(id));
    const start = task ++ @as([32]u8, @splat(4));
    const address = start ++ [1]u8{1};
    const initial: []const u8 = if (tagged) &address else &start;
    const kind = @backingInt(certification.Kind.request_stage);
    const body = try savedRequest(a, task, id, if (newer) 3 else 2);
    try store.database.run("INSERT INTO certification VALUES(?,?,?)", &.{
        .{ .integer = kind }, .{ .blob = &stale }, .{ .blob = body },
    });
    try store.putCertification(kind, initial, try savedRequest(a, task, 4, 0));
    try held.namespace.commit("test.abandoned-residual");
    if (stop) try store.begin();
    const stages = certification.request_stage;
    try stages.retireStarts(owner, task, if (stop) .stop else .recovery);
    try std.testing.expectEqual(null, try store.certification(a, kind, initial));
    try std.testing.expectEqualSlices(u8, body, (try store.certification(a, kind, &stale)).?);
    try std.testing.expectError(error.CorruptState, stages.publisherOf(store, &stale, body));
    if (stop) {
        store.rollback();
        try std.testing.expect(try store.certification(a, kind, initial) != null);
    }
    try stages.retireStarts(owner, task, .recovery);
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
        .pair = ForkHistory.jobAt(task, 1, true).pair,
        .key = null,
        .record = .{ .bytes = "" },
    });
}

test "native_certification. start retirement preserves a superseded residual stage" {
    try abandonedResidual(false, true, true, 2);
    try abandonedResidual(true, false, false, 3);
}

const PublisherTrace = enum {
    copied_twice,
    coincident,
    settled,
    pending,
    switched,
    crossed,
    ordinary,
    fixed,
    offline,
};

fn putBootHistory(
    owner: *certification.Owner,
    row: certification.Exposure,
    index: u8,
    revision: u64,
    pending: bool,
) !void {
    try historicalSuccession(owner, row.task, index, .activated, index);
    var job = ForkHistory.jobAt(row.task, revision, true);
    job.work = @splat(index);
    job.pair = row.pair;
    var child = row;
    child.has_work = 1;
    child.work = job.work;
    child.first = revision;
    child.last = revision;
    child.unchecked = 1;
    child.uses = 1;
    child.inherited = row.inherited;
    try writeTaggedFork(owner, child, null);
    if (pending) {
        var window: certification.ExposureWindow = .{ .fixed = .{} };
        try retainForkJob(owner, &window, job);
        try oldWindow(owner, job, window);
    }
}

fn missedZero(owner: *certification.Owner, row: certification.Exposure) !void {
    const miss: certification.Overflow = .{
        .key = .{},
        .pair = row.pair,
        .task = row.task,
        .ordinal = row.uses + 1,
        .bytes = 0,
        .estimate = 1,
        .obligation = .probation,
        .outcome = .publication,
        .has_work = 1,
        .work = @splat(0),
        .revision = row.last,
        .boundary = .evidence_unavailable,
    };
    const id = certification.Overflow.id(row.pair, miss.ordinal);
    const kind = @backingInt(certification.Kind.overflow);
    try owner.namespace.store.putCertification(kind, &id, std.mem.asBytes(&miss));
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
    saved.suspect = row.suspect;
    saved.witness = row.witness;
    try owner.inheritExposure(subject, pair, &saved, .{
        .first = row.first,
        .last = row.last,
        .count = row.unchecked,
    }, null);
}

fn publishHistory(
    owner: *certification.Owner,
    row: certification.Exposure,
    trace: PublisherTrace,
    reverse: bool,
) !void {
    const store = &owner.namespace.store;
    if (trace == .coincident or trace == .pending) try missedZero(owner, row);
    const switched = trace == .switched or trace == .fixed or trace == .crossed;
    var second = row;
    if (switched) {
        var parent = try store.decodedTask(owner.allocator, row.task);
        defer parent.deinit();
        parent.value.realization_revision = 1;
        parent.value.revision += 1;
        try store.putTask(parent.value, parent.value.revision - 1);
        second.pair.artifact = @splat(0x78);
        second.pair.code = @splat(0x79);
        second.uses = if (trace == .crossed) 2 else 1;
        second.inherited = @intFromBool(trace == .fixed);
        if (trace == .crossed) {
            second.unchecked = 2;
            second.last = row.first + 3;
            try putBootHistory(owner, second, 1, row.first, false);
        }
        try writeTaggedFork(owner, second, null);
        const key = row.task ++ std.mem.asBytes(&second.pair).*;
        const kind = @backingInt(certification.Kind.exposure_overlap);
        try store.putCertification(kind, &key, &@as([8]u8, @splat(0)));
    }
    if (trace == .copied_twice) try putBootHistory(owner, row, 1, row.first, false);
    const index: u8 = if (trace == .copied_twice or trace == .crossed) 2 else 1;
    if (reverse) try putBootHistory(owner, second, index, second.last, trace == .pending);
    if (trace == .offline) {
        try receivePublication(owner, row);
        try recordArrival(owner, row.task, null);
    } else try owner.putExposure(.{ .task = row.task }, row.pair.toPair(), row);
    if (!reverse) try putBootHistory(owner, second, index, second.last, trace == .pending);
}

fn checkPublisher(owner: *certification.Owner, row: certification.Exposure, shared: bool) !void {
    const pair = row.pair.toPair();
    const root = (try owner.exposure(.{ .task = row.task }, pair)).?;
    const zero: certification.Subject = .{ .task = row.task, .work = @splat(0) };
    const value = try owner.exposure(zero, pair);
    try std.testing.expectEqual(shared, value != null);
    if (value) |work| {
        try std.testing.expectEqual(row.last, work.last);
        try std.testing.expectEqual(1, work.unchecked);
        try std.testing.expectEqualDeep(row.witness, work.witness);
    }
    try std.testing.expectEqual(row.unchecked, root.unchecked);
    try expectCopied(owner, root, if (shared) 1 else 0);
    try std.testing.expectEqual(shared and row.suspect != 0, try owner.suspected(zero));
}

fn creditedAdmission(held: *VerifierFixture) !certification.Code {
    const owner = held.service.certifier.?;
    const job = try onlyJob(owner);
    try std.testing.expectEqual(1, try drain(&held.service));
    try std.testing.expectEqual(1, (try owner.statistics(std.testing.allocator)).agreements);
    return job.pair;
}

fn publicationOwners(trace: PublisherTrace, revision: u64, reverse: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("publication-owners");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "owner", text("owner"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const mixed = trace == .coincident or trace == .pending or trace == .settled;
    const switched = trace == .switched or trace == .fixed or trace == .crossed;
    const twice = trace == .copied_twice;
    const crossed = trace == .crossed;
    const execution: u64 = if (crossed) revision - 2 else if (switched) revision else 4;
    const uses: u64 = switch (trace) {
        .coincident, .pending, .settled => revision + 1,
        .copied_twice, .ordinary => 5,
        .crossed => execution - 1,
        .switched, .fixed => revision,
        .offline => 2,
    };
    const fixed: []const u64 = if (twice)
        &.{ revision - 3, revision }
    else if (trace == .offline) &.{ 0, revision } else if (crossed)
        &.{revision - 3}
    else if (trace == .ordinary) &.{ 1, revision } else &.{revision};
    var row = writer.row(false, uses, fixed);
    if (switched) row.pair = try creditedAdmission(&held);
    if (mixed or trace == .offline) {
        row.suspect = 1;
        row.witness = .{ .issuer = 4, .sequence = 9 };
    }
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, if (twice or crossed) 2 else 1, execution);
    try zeroWorkAt(owner, task, revision);
    if (!mixed) {
        var other = writer.row(true, revision, &.{ 1, revision });
        other.inherited = 0;
        other.pair.artifact = @splat(0x66);
        other.pair.code = @splat(0x67);
        try writeTaggedFork(owner, other, null);
    }
    try publishHistory(owner, row, trace, reverse);
    try held.namespace.commit("test.publication-owners");
    if (inspect) try checkPublisher(owner, row, mixed);
    try reopenCoverage(owner);
    try checkPublisher(owner, row, mixed);
}

test "native_certification. distinct activated boots keep both copied publications" {
    try publicationOwners(.copied_twice, 10, false, true);
}

test "native_certification. a missed work publication outlives a coincident boot" {
    try publicationOwners(.coincident, 9, true, false);
}

test "native_certification. a pending boot cannot erase a missed work publication" {
    try publicationOwners(.pending, 9, false, true);
}

test "native_certification. an activated boot does not occupy a root execution slot" {
    try publicationOwners(.fixed, 9, true, true);
    try publicationOwners(.switched, 9, true, true);
}

test "native_certification. carrying a boot offline preserves independent work" {
    try publicationOwners(.offline, 9, false, true);
}

fn carriedOverlap(revision: u64, reverse: bool, fenced: bool, placement: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("carried-overlap");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "copy", text("copy"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var row = writer.row(false, 2, &.{ 0, revision });
    row.inherited = 2;
    if (fenced) {
        row.suspect = 1;
        row.witness = .{ .issuer = 4, .sequence = 9 };
    }
    var peer = row;
    peer.has_work = 1;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 1, 4);
    try zeroWorkAt(owner, task, revision);
    try recordArrival(owner, task, if (placement) @splat(23) else null);
    if (reverse) try receivePublication(owner, peer);
    try receivePublication(owner, row);
    if (!reverse) try receivePublication(owner, peer);
    try owner.inheritOverlap(task, row.pair, 2);
    try held.namespace.commit("test.carried-overlap");
    try expectCopied(owner, row, 2);
    try inspectClocks(owner, row, true);
    try reopenCoverage(owner);
    try inspectClocks(owner, row, true);
}

test "native_certification. a second offline copy applies the stated overlap once" {
    try carriedOverlap(9, true, true, false);
    try carriedOverlap(9, false, false, false);
    try carriedOverlap(9, false, true, true);
    try carriedOverlap(9, false, true, false);
}

fn inspectOldKeys(work: bool, checked: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("original-keys");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "history", text("history"));
    const owner = held.service.certifier.?;
    const store = &held.namespace.store;
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var row = writer.row(work, 2, if (checked) &.{2} else &.{ 1, 2 });
    row.inherited = 0;
    row.suspect = 1;
    row.witness = .{ .issuer = 6, .sequence = 7 };
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 0, 2);
    try zeroWorkAt(owner, task, 2);
    try oldWitness(owner, row);
    try held.namespace.commit("test.original-keys");
    if (inspect) try inspectClocks(owner, row, true);
    try reopenCoverage(owner);
    try inspectClocks(owner, row, true);
    const id = task ++ row.work ++ std.mem.asBytes(&row.pair).*;
    for ([_]certification.Kind{ .suspect, .exposure }) |kind| {
        const bytes = try store.certification(owner.allocator, @backingInt(kind), &id);
        defer if (bytes) |value| owner.allocator.free(value);
        try std.testing.expect(bytes != null);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&row), bytes.?);
    }
}

test "native_certification. inspecting coverage leaves the original keys readable" {
    try inspectOldKeys(true, false, true);
    try inspectOldKeys(false, true, false);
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

fn suspensionWitness(owner: *certification.Owner, task: [16]u8) !void {
    const row: certification.Exposure = .{
        .task = task,
        .has_work = 1,
        .pair = ForkHistory.jobAt(task, 1, true).pair,
        .uses = 1,
        .suspect = 1,
        .witness = .{ .issuer = 3, .sequence = 7 },
    };
    try ForkHistory.writeOld(owner, row);
    const id = task ++ row.work ++ std.mem.asBytes(&row.pair).*;
    const kind = @backingInt(certification.Kind.suspect);
    try owner.namespace.store.putCertification(kind, &id, std.mem.asBytes(&row));
    const root = try owner.exposure(.{ .task = task }, row.pair.toPair());
    try std.testing.expectEqualDeep(row.witness, (root orelse return error.MissingRoot).witness);
    try std.testing.expectEqual(0, root.?.unchecked);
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
            .pair = ForkHistory.jobAt(task, 2, true).pair.toPair(),
            .record = &sample,
        }) else null,
    };
    try saveSuspension(site, kind, owner, task, id, pending);
    const handlers = held.fixture.handlers;
    const image = held.fixture.application.image_identity;
    const current = try store.auditRetention(handlers, image);
    const full = (try store.recordBytes(a, kind, id, task)).?;
    const old = try priorOperationBytes(a, full, pending);
    try savePriorOperation(a, store, kind, id, task, pending);
    const original = native.testing.digest(old);
    const prior = try store.auditRetention(handlers, image);
    try std.testing.expectEqual(current.edges, prior.edges);
    try std.testing.expectEqual(current.objects, prior.objects);
    if (site == .residual) try suspensionWitness(owner, task);
    try std.testing.expectEqualSlices(u8, old, (try store.recordBytes(a, kind, id, task)).?);
    try store.database.run("DELETE FROM dependencies WHERE parent=? AND child=?", &.{
        .{ .blob = &original }, .{ .blob = &child.digest },
    });
    try std.testing.expectEqual(1, try store.database.changes());
    try std.testing.expectError(error.CorruptState, store.auditRetention(handlers, image));
}

test "native_certification. retention reads root suspensions saved before pair attribution" {
    try auditSuspension(.root, false, 1);
}

test "native_certification. an old suspended residual preserves the credited root witness" {
    try auditSuspension(.residual, false, 1);
}

test "native_certification. retention reads old workspace and guard suspensions" {
    try auditSuspension(.work, true, 1);
    try auditSuspension(.guard, false, 1);
}

fn priorOperationBytes(
    a: std.mem.Allocator,
    full: []const u8,
    pending: native.testing.state.OuterOperation,
) ![]u8 {
    const State = native.testing.state;
    const turn = try contracts.encodeOwned(State.OuterOperation, a, pending);
    defer a.free(turn);
    const pair = try contracts.encodeOwned(?State.CutPair, a, pending.pair);
    defer a.free(pair);
    const old = try std.mem.replaceOwned(u8, a, full, turn, turn[0 .. turn.len - pair.len]);
    errdefer a.free(old);
    try std.testing.expectEqual(full.len, old.len + pair.len);
    return old;
}

fn priorObject(
    a: std.mem.Allocator,
    store: *Store,
    full: []const u8,
    pending: native.testing.state.OuterOperation,
) !native.testing.state.Reference {
    const old = try priorOperationBytes(a, full, pending);
    defer a.free(old);
    const original = try store.putObject(old);
    const source = native.testing.digest(full);
    try store.database.run(
        "INSERT INTO dependencies SELECT ?,?,child,child_bytes FROM dependencies WHERE parent=?",
        &.{
            .{ .blob = &original.digest },
            .{ .integer = @intCast(original.bytes) },
            .{ .blob = &source },
        },
    );
    return original;
}

fn savePriorOperation(
    a: std.mem.Allocator,
    store: *Store,
    comptime kind: []const u8,
    id: [32]u8,
    task: [16]u8,
    pending: native.testing.state.OuterOperation,
) !void {
    const full = (try store.recordBytes(a, kind, id, task)).?;
    defer a.free(full);
    const original = try priorObject(a, store, full, pending);
    const source = native.testing.digest(full);
    try store.database.run("UPDATE records SET body=? WHERE body=?", &.{
        .{ .blob = &original.digest }, .{ .blob = &source },
    });
    try std.testing.expectEqual(1, try store.database.changes());
}

test "native_certification. settled work remains visible beside an unrelated boot" {
    try publicationOwners(.settled, 9, false, true);
}

test "native_certification. copied boots across the root clock leave execution slots free" {
    try publicationOwners(.crossed, 10, true, false);
}

test "native_certification. an execution and a copied boot can share the root range" {
    try publicationOwners(.ordinary, 9, true, true);
}

const SecondPair = enum { pending, settled, credited, repeated, partially_pending, mixed };

fn sharedAdmission(disposition: SecondPair, revision: u64, shared: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("shared-admission");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "slots", text("slots"));
    const owner = held.service.certifier.?;
    const admitted = try creditedAdmission(&held);
    const store = &owner.namespace.store;
    try store.begin();
    defer store.rollback();
    const repeated = disposition == .repeated or disposition == .partially_pending;
    const last = revision + @intFromBool(repeated);
    try rootAt(owner, task, 0, last);
    try zeroWorkAt(owner, task, 1);
    var parent = try store.decodedTask(owner.allocator, task);
    defer parent.deinit();
    parent.value.realization_revision = 1;
    parent.value.revision += 1;
    try store.putTask(parent.value, parent.value.revision - 1);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var first = writer.row(false, revision + @intFromBool(shared), &.{1});
    first.pair = admitted;
    first.suspect = 1;
    first.witness = .{ .issuer = 4, .sequence = 9 };
    const unresolved: []const u64 = switch (disposition) {
        .credited => &.{},
        .mixed => &.{1},
        .repeated, .partially_pending => &.{ revision, last },
        .settled, .pending => &.{revision},
    };
    var second = writer.row(false, if (repeated or disposition == .mixed) 2 else 1, unresolved);
    second.pair.artifact = @splat(0x78);
    second.pair.code = @splat(0x79);
    try ForkHistory.writeOld(owner, second);
    if (disposition == .pending or disposition == .partially_pending) {
        var window: certification.ExposureWindow = .{ .fixed = .{} };
        if (repeated) window.fixed.add(revision);
        var job = ForkHistory.jobAt(task, last, false);
        job.pair = second.pair;
        try retainForkJob(owner, &window, job);
        try oldWindow(owner, job, window);
    }
    try owner.putExposure(.{ .task = task }, first.pair.toPair(), first);
    try held.namespace.commit("test.shared-admission");
    if (inspect) try checkPublisher(owner, first, shared);
    try reopenCoverage(owner);
    try checkPublisher(owner, first, shared);
}

test "native_certification. another runtime occupies a slot outside the unresolved range" {
    try sharedAdmission(.settled, 2, true, true);
    try sharedAdmission(.pending, 3, true, false);
}

test "native_certification. a credited runtime still occupies a publication slot" {
    try sharedAdmission(.credited, 2, false, true);
    try sharedAdmission(.credited, 2, true, false);
}

test "native_certification. a second runtime can occupy multiple later revisions" {
    try sharedAdmission(.mixed, 2, false, true);
    try sharedAdmission(.repeated, 2, false, true);
    try sharedAdmission(.repeated, 2, true, false);
    try sharedAdmission(.partially_pending, 3, false, false);
    try sharedAdmission(.partially_pending, 3, true, true);
}

fn sparsePublications(shared: bool, reverse: bool, tail: u64) !void {
    var held: VerifierFixture = undefined;
    try held.init("sparse-publications");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "range", text("range"));
    const owner = held.service.certifier.?;
    const admitted = try creditedAdmission(&held);
    const store = &owner.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 0, tail);
    try zeroWorkAt(owner, task, 1);
    var parent = try store.decodedTask(owner.allocator, task);
    defer parent.deinit();
    parent.value.realization_revision = 3;
    parent.value.revision += 1;
    try store.putTask(parent.value, parent.value.revision - 1);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    var first = writer.row(false, 4, if (shared) &.{ 1, 1, 4 } else &.{ 1, 3, 4 });
    first.pair = admitted;
    first.suspect = 1;
    first.witness = .{ .issuer = 4, .sequence = 9 };
    const later = tail - 3 + @as(u64, @intFromBool(shared));
    const second = writer.row(false, later, if (shared) &.{ 2, 3, 5 } else &.{ 2, 5 });
    if (reverse) try ForkHistory.writeOld(owner, second);
    try owner.putExposure(.{ .task = task }, first.pair.toPair(), first);
    if (!reverse) try ForkHistory.writeOld(owner, second);
    try held.namespace.commit("test.sparse-publications");
    try checkHistoricalCoverage(owner, first, shared, false);
}

test "native_certification. settled revisions still occupy the interior of a sparse range" {
    try sparsePublications(false, true, 6);
    try sparsePublications(true, false, 6);
}

fn settledActivation(inherited: u64, still_pending: bool, inspect: bool) !void {
    var held: VerifierFixture = undefined;
    try held.init("settled-activation");
    defer held.deinit();
    const task = try submit(&held.service, std.testing.allocator, "fork", text("fork"));
    const owner = held.service.certifier.?;
    const store = &owner.namespace.store;
    try store.begin();
    defer store.rollback();
    try rootAt(owner, task, 1, 4);
    try recordForkClocks(owner, task, 3, 3);
    var ledger: ForkHistory.Publications = .{};
    var writer = ForkHistory.Writer{ .owner = owner, .task = task, .ledger = &ledger };
    const root = writer.row(false, 3, &.{ 1, 2, 3 });
    var child = writer.row(true, 3, &.{ 1, 2, 3 });
    child.inherited = inherited;
    var window: certification.ExposureWindow = .{ .fixed = .{} };
    window.fixed.add(1);
    window.fixed.add(2);
    const job = ForkHistory.jobAt(task, 3, false);
    if (still_pending) try retainForkJob(owner, &window, job);
    try writeTaggedFork(owner, root, if (still_pending) window else null);
    try writeTaggedFork(owner, child, if (still_pending) window else null);
    try held.namespace.commit("test.settled-activation");
    if (inspect) try expectCopied(owner, root, 3);
    try reopenCoverage(owner);
    try expectCopied(owner, root, 3);
    if (still_pending) {
        try store.begin();
        try owner.releaseExposure(job, false);
        try held.namespace.commit("test.late-comparison");
        try expectCopied(owner, root, 3);
    }
}

test "native_certification. incomplete residual comparisons remain shared after settling" {
    try settledActivation(2, true, true);
    try settledActivation(2, false, true);
}

test "native_certification. a residual can inherit only pending comparisons" {
    try settledActivation(0, false, false);
}

fn saveStatusTurn(
    held: *VerifierFixture,
    task: [16]u8,
    comptime site: SuspensionSite,
    prior: bool,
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
    if (prior) try savePriorOperation(a, store, kind, id, task, pending);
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
    prior: bool,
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
    try saveStatusTurn(&held, task, site, prior);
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

test "native_certification. status preserves a pre-pair blocked root refusal" {
    try statusSuspension(.root, true, false, false);
}

test "native_certification. status and recovery read a selected pre-pair residual" {
    try statusSuspension(.residual, true, false, false);
}

test "native_certification. status and cancellation preserve a pre-pair guard" {
    try statusSuspension(.guard, true, false, false);
}

test "native_certification. terminal cancellation checks a pre-pair guard before retry" {
    try statusSuspension(.guard, true, true, true);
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

fn checkEmbeddedEdges(held: *VerifierFixture, parent: [32]u8, child: [32]u8, edges: u64) !void {
    const store = &held.namespace.store;
    const handlers = held.fixture.handlers;
    const image = held.fixture.application.image_identity;
    const retained = try store.auditRetention(handlers, image);
    try std.testing.expectEqual(edges, retained.edges);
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
        .provenance = try store.putObject(try priorOperationBytes(a, provenance, pending)),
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
    const image = held.fixture.application.image_identity;
    const before = try store.auditRetention(held.fixture.handlers, image);
    try savePriorOperation(a, store, "workspace_value", id, work.task, pending);
    const old = (try store.recordBytes(a, "workspace_value", id, work.task)).?;
    const child = pending.dependencies.items[0];
    try checkEmbeddedEdges(&held, native.testing.digest(old), child.digest, before.edges);
}

fn priorGuardEvent(
    a: std.mem.Allocator,
    store: *Store,
    event: native.testing.state.Event,
    snapshot: []const u8,
) ![32]u8 {
    const State = native.testing.state;
    const publication = event.workspace_publications.items[0];
    const pending = publication.guard.?.reference_operation.?;
    const original = try priorObject(a, store, snapshot, pending);
    const current = native.testing.digest(try contracts.encodeOwned(State.Event, a, event));
    var old = event;
    var prior = publication;
    prior.observation = original.digest;
    old.workspace_publications.items = &.{prior};
    const bytes = try contracts.encodeOwned(State.Event, a, old);
    const ref = try store.putObject(try priorOperationBytes(a, bytes, pending));
    try store.database.run(
        "INSERT INTO dependencies SELECT ?,?,child,child_bytes FROM dependencies WHERE parent=?",
        &.{
            .{ .blob = &ref.digest },
            .{ .integer = @intCast(ref.bytes) },
            .{ .blob = &current },
        },
    );
    try store.database.run(
        "UPDATE dependencies SET child=?,child_bytes=? WHERE parent=? AND child=?",
        &.{
            .{ .blob = &original.digest },
            .{ .integer = @intCast(original.bytes) },
            .{ .blob = &ref.digest },
            .{ .blob = &publication.observation },
        },
    );
    try std.testing.expectEqual(1, try store.database.changes());
    try store.database.run("UPDATE events SET body=? WHERE body=?", &.{
        .{ .blob = &ref.digest }, .{ .blob = &current },
    });
    try std.testing.expectEqual(1, try store.database.changes());
    return ref.digest;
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
    const image = held.fixture.application.image_identity;
    const before = try store.auditRetention(held.fixture.handlers, image);
    try store.begin();
    const old = try priorGuardEvent(a, store, event, snapshot);
    if (page) {
        try held.namespace.commit("test.prior-guard-publication");
        const prior = try client.events(a, work.task, after, 2);
        try std.testing.expectEqualStrings(
            try native.json.canonical(a, current),
            try native.json.canonical(a, prior),
        );
        return;
    }
    const child = work.guard.?.reference_operation.?.dependencies.items[0];
    try checkEmbeddedEdges(&held, old, child.digest, before.edges);
}

test "native_certification. retention reads a suspended outer inspection before pair attribution" {
    try embeddedValue(false, false, 1);
}

test "native_certification. retention reads a suspended semantic source before pair attribution" {
    try embeddedValue(true, true, 129);
}

test "native_certification. retention checks guarded event dependencies before pair attribution" {
    try embeddedEvent(false, true, 1, 0);
}

test "native_certification. event pages expose guarded progress before pair attribution" {
    try embeddedEvent(true, false, 129, 1);
}

const StageHistory = enum { work, view, both, current, tagged };

fn saveBootStage(held: *VerifierFixture, task: [16]u8, tagged: bool) ![]const u8 {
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
            .construction_contract = .{ .bytes = "legacy" },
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
    const legacy = task ++ id;
    const boot = legacy ++ [1]u8{2};
    const kind = @backingInt(certification.Kind.request_stage);
    try store.putCertification(kind, if (tagged) &boot else &legacy, body);
    return body;
}

fn cancelBootStage(comptime site: SuspensionSite, history: StageHistory, quantum: u64) !void {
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
    const body = try saveBootStage(&held, task, history == .tagged);
    if (history != .current and history != .view)
        try savePriorOperation(a, store, "workspace_work", id, task, pending);
    if (history != .current and history != .work)
        try savePriorOperation(a, store, "controller_succession", id, task, pending);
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
    try cancelBootStage(.guard, .both, 1);
    try cancelBootStage(.work, .view, 1);
}

const ReportHistory = enum { prior, current, observed };

fn storedReport(
    a: std.mem.Allocator,
    store: *Store,
    record: native.placement.ControlRecord,
    key: std.crypto.sign.Ed25519.KeyPair,
    prior: bool,
) !void {
    const p = native.placement;
    var saved = record;
    const encoded = try contracts.encodeOwned(p.Report, a, record.report.?.value);
    defer a.free(encoded);
    const original = encoded[0 .. encoded.len - 1];
    if (prior) {
        try std.testing.expectEqual(0, encoded[original.len]);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("protean-placement/1/report\x00");
        hash.update(original);
        saved.report.?.signature = (try key.sign(&hash.finalResult(), null)).toBytes();
    }
    const kind = "placement_control";
    try store.createRecord(p.ControlRecord, kind, saved.id, saved.task, saved);
    if (!prior) return;
    const full = try contracts.encodeOwned(p.ControlRecord, a, saved);
    defer a.free(full);
    const old = try std.mem.replaceOwned(u8, a, full, encoded, original);
    defer a.free(old);
    try std.testing.expectEqual(full.len, old.len + 1);
    const ref = try store.putObject(old);
    try store.database.run("UPDATE records SET body=? WHERE kind=? AND id=?", &.{
        .{ .blob = &ref.digest }, .{ .text = kind }, .{ .blob = &saved.id },
    });
    try std.testing.expectEqual(1, try store.database.changes());
}

fn disposalReport(
    history: ReportHistory,
    active: bool,
    audit_first: bool,
) !void {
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
            .observed_attempt = if (history == .observed) .none else null,
        },
    };
    try storedReport(a, store, .{
        .id = p.controlId(control),
        .task = task,
        .control = try p.sign(p.Control, a, config.signing_key, control),
        .report = try p.sign(p.Report, a, key, report),
    }, key, history == .prior);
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

test "native_certification. disposal reads reports signed before observed attempts" {
    try disposalReport(.current, true, false);
    try disposalReport(.observed, false, true);
    try disposalReport(.prior, true, false);
    try disposalReport(.prior, false, true);
}
