const std = @import("std");
const contracts = @import("protean").contracts;
const protean = @import("protean");
const horos = @import("horos");
const horos_authoring = @import("horos").authoring;
const native = @import("protean_native");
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

pub fn warm(service: anytype, parent: std.mem.Allocator, publications: u64) !void {
    const owner = service.certifier.?;
    var index: usize = 0;
    while ((try owner.statistics(parent)).publications < publications) : (index += 1) {
        var name: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&name, "warm-{d}", .{index});
        _ = try complete(service, parent, id, text(id));
    }
}

const adaptive_subject: certification.Subject = .{ .task = @splat(7) };
const slice_charge = 1500 * std.time.ns_per_ms;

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

const omitted_subject: certification.Subject = .{ .task = @splat(47), .work = @splat(92) };

fn peerPair(index: u8) certification.Pair {
    var pair: certification.Pair = .{
        .artifact = @splat(0x61),
        .compiler = @splat(0x62),
        .code = @splat(0x63),
    };
    pair.artifact[0] = index;
    return pair;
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
