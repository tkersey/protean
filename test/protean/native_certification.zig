const std = @import("std");
const protean = @import("protean");
const horos = @import("horos");
const horos_authoring = @import("horos").authoring;
const native = @import("protean_native");
const ownerManifest = @import("native_test_support.zig").ownerManifest;
const expectCleanup = @import("workspace_test_support.zig").expectCleanup;
const certification = native.certification;

const Types = struct {
    pub const application_id = "certification-test";
    pub const input_schema_id = "certification.input.v1";
    pub const output_schema_id = "certification.output.v1";
    pub const failure_schema_id = "certification.failure.v1";
    pub const message_schema_id = "certification.message.v1";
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

const System = protean.system(.{
    .InitialArgs = Types.Input,
    .Result = Types.Output,
    .Failure = void,
    .application = Identity,
});

const Fixture = struct {
    parent: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    image: []u8,
    manifest: []const u8,
    identity: [32]u8,
    application: native.discovery.Application,
    handlers: native.Registry,
    temporary: std.testing.TmpDir,
    path: []const u8,

    fn init(self: *Fixture, parent: std.mem.Allocator) !void {
        self.* = .{
            .parent = parent,
            .arena = .init(parent),
            .image = undefined,
            .manifest = undefined,
            .identity = undefined,
            .application = undefined,
            .handlers = try native.Registry.init(parent, &.{}),
            .temporary = std.testing.tmpDir(.{}),
            .path = undefined,
        };
        const a = self.arena.allocator();
        var compiled = try protean.compile(a, System);
        defer compiled.deinit();
        self.image = try a.alloc(u8, try horos.data.program_image.encodedLength(compiled.image()));
        _ = try horos.data.program_image.encode(a, compiled.image(), self.image);
        const admitted = try horos.data.program_image.Admitted.decode(a, self.image);
        defer admitted.deinit();
        self.identity = admitted.identity();
        self.manifest = try ownerManifest(a, self.image, self.identity, Types.application_id);
        self.application = .{
            .arena = .init(parent),
            .metadata = .null,
            .manifest = .null,
            .manifest_id = "unit",
            .image = .of(self.image),
            .image_identity = self.identity,
        };
        self.application.manifest = (try native.json.parse(
            self.application.arena.allocator(),
            self.manifest,
            .{},
        )).value;
        var buffer: [4096]u8 = undefined;
        const length = try self.temporary.dir.realPath(std.testing.io, &buffer);
        self.path = try std.fmt.allocPrint(a, "{s}/state", .{buffer[0..length]});
    }

    fn deinit(self: *Fixture) void {
        self.application.deinit();
        self.handlers.deinit();
        self.temporary.cleanup();
        self.arena.deinit();
    }

    fn assets(self: *Fixture) native.discovery.Assets {
        return .{
            .image = self.image,
            .application = Types.application_id,
            .manifest = self.manifest,
        };
    }

    fn profile(hold: bool) native.tasks.Profile {
        return .{
            .id = "offline",
            .runtime_identity = @splat(42),
            .bytes = "certification-profile",
            .authority = .{ .grants = &.{}, .principal = "test", .tenant = "test" },
            .certification_hold = hold,
        };
    }
};

const Service = native.tasks.Service(Types);

fn complete(parent: std.mem.Allocator, service: *Service, text: []const u8) ![16]u8 {
    var scratch = std.heap.ArenaAllocator.init(parent);
    defer scratch.deinit();
    const accepted = try service.submit(scratch.allocator(), text, .{ .bytes = text });
    for (0..64) |_| {
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        _ = try service.pump(frame.allocator());
        var task = try service.task(frame.allocator(), accepted.receipt.task);
        defer task.deinit();
        if (task.value.terminal()) return accepted.receipt.task;
    }
    return error.UnfinishedTask;
}

fn rewrittenPair(a: std.mem.Allocator, owner: *certification.Owner) !certification.Pair {
    const states = try owner.pairs(a);
    defer a.free(states);
    if (states.len != 1) return error.MissingRewrittenPair;
    return states[0].pair.toPair();
}

test "native_certification. rewritten root publications settle compared probation ordinals" {
    const parent = std.testing.allocator;
    const io = std.testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(parent);
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, io, fixture.path);
    defer expectCleanup(namespace.close());
    var service = try Service.init(
        parent,
        io,
        &namespace,
        fixture.assets(),
        &fixture.application,
        fixture.handlers,
        Fixture.profile(false),
    );
    defer expectCleanup(service.close(fixture.arena.allocator()));
    _ = try complete(parent, &service, "first");
    _ = try complete(parent, &service, "second");
    const owner = service.certifier.?;
    const statistics = try owner.statistics(parent);
    try std.testing.expect(statistics.publications >= 2);
    try std.testing.expectEqual(statistics.publications, statistics.agreements);
    try std.testing.expectEqual(@as(u64, 0), statistics.incomplete);
    try std.testing.expectEqual(@as(u64, 0), statistics.fenced);
    try std.testing.expectEqual(@as(u64, 0), statistics.suspects);
    try std.testing.expectEqual(@as(u64, 0), statistics.lost);
}

const Fenced = struct { task: [16]u8, pair: certification.Pair, publications: u64 };

fn fenceExposedTask(parent: std.mem.Allocator, fixture: *Fixture) !Fenced {
    const io = std.testing.io;
    var namespace = try native.Namespace.open(parent, io, fixture.path);
    defer expectCleanup(namespace.close());
    var service = try Service.init(
        parent,
        io,
        &namespace,
        fixture.assets(),
        &fixture.application,
        fixture.handlers,
        Fixture.profile(false),
    );
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const task = try complete(parent, &service, "exposed");
    const owner = service.certifier.?;
    const pair = try rewrittenPair(parent, owner);
    try namespace.store.begin();
    try owner.settle(.{ .task = task }, 99, .{ .pair = pair, .disposition = .unchecked });
    try owner.importFence(pair, .{ .issuer = owner.issuer, .sequence = 1, .step = 2, .field = 3 });
    try namespace.commit("certification.test-fence");
    const suspects = try owner.suspects(parent);
    defer parent.free(suspects);
    try std.testing.expectEqual(@as(usize, 1), suspects.len);
    try std.testing.expectEqualSlices(u8, &task, &suspects[0].task);
    try std.testing.expectEqual(@as(u64, 99), suspects[0].first);
    try std.testing.expectEqual(@as(u64, 2), suspects[0].witness.step);
    const publications = (try owner.pairState(pair)).publications;
    return .{ .task = task, .pair = pair, .publications = publications };
}

test "native_certification. a fence survives reopen, reports exposed subjects and forces base" {
    const parent = std.testing.allocator;
    const io = std.testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(parent);
    defer fixture.deinit();
    const fenced = try fenceExposedTask(parent, &fixture);
    var namespace = try native.Namespace.open(parent, io, fixture.path);
    defer expectCleanup(namespace.close());
    var service = try Service.init(
        parent,
        io,
        &namespace,
        fixture.assets(),
        &fixture.application,
        fixture.handlers,
        Fixture.profile(false),
    );
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const Certification = native.kosmos.Diagnostics.Certification;
    try std.testing.expect(try Certification.fenced(owner.host, fenced.pair));
    _ = try complete(parent, &service, "base");
    const after = try owner.pairState(fenced.pair);
    try std.testing.expectEqual(fenced.publications, after.publications);
    try std.testing.expectEqual(@as(u64, 1), after.fenced);
    try std.testing.expect(try owner.suspected(.{ .task = fenced.task }));
}

test "native_certification. attempt keys continue after the high water their owner made durable" {
    const parent = std.testing.allocator;
    const io = std.testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(parent);
    defer fixture.deinit();
    var seen: [6]certification.Key = undefined;
    for (0..3) |round| {
        var namespace = try native.Namespace.open(parent, io, fixture.path);
        defer expectCleanup(namespace.close());
        var service = try Service.init(
            parent,
            io,
            &namespace,
            fixture.assets(),
            &fixture.application,
            fixture.handlers,
            Fixture.profile(false),
        );
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        for (0..2) |index| seen[round * 2 + index] = try owner.lease();
        if (round == 0) continue;
        try namespace.store.begin();
        try owner.persist();
        try namespace.commit("certification.test-lease");
    }
    try std.testing.expectEqual(seen[0].issuer, seen[5].issuer);
    try std.testing.expect(seen[0].sequence < seen[1].sequence);
    try std.testing.expectEqual(seen[0].sequence, seen[2].sequence);
    try std.testing.expect(seen[1].sequence < seen[4].sequence);
    try std.testing.expectEqual(seen[3].sequence + 1, seen[4].sequence);
    try std.testing.expect(seen[4].sequence < seen[5].sequence);
}

test "native_certification. task rights accrue a tenth of eligible wall and fund one selection" {
    const parent = std.testing.allocator;
    const io = std.testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(parent);
    defer fixture.deinit();
    var namespace = try native.Namespace.open(parent, io, fixture.path);
    defer expectCleanup(namespace.close());
    var service = try Service.init(
        parent,
        io,
        &namespace,
        fixture.assets(),
        &fixture.application,
        fixture.handlers,
        Fixture.profile(false),
    );
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const task = try complete(parent, &service, "funded");
    const owner = service.certifier.?;
    const start: u64 = 1_000_000_000;
    try std.testing.expect(!try owner.admit(task, 1_000_000, start));
    try std.testing.expect(!try owner.admit(task, 1_000_000, start + 5_000_000));
    try std.testing.expect(try owner.admit(task, 1_000_000, start + 10_000_000));
    try namespace.store.begin();
    try owner.charge(task, 1_000_000);
    try namespace.commit("certification.test-charge");
    try std.testing.expect(!try owner.admit(task, 1_000_000, start + 15_000_000));
    try std.testing.expect(try owner.admit(task, 1_000_000, start + 20_000_000));
    const ledger = try owner.ledger(task);
    try std.testing.expectEqual(@as(u64, 2_000_000), ledger.earned);
    try std.testing.expectEqual(@as(u64, 1_000_000), ledger.spent);
    try std.testing.expectEqual(@as(u64, 2), ledger.selections);
    try namespace.store.begin();
    try owner.close(task);
    try namespace.commit("certification.test-close");
    try std.testing.expectEqual(@as(u64, 0), (try owner.ledger(task)).accrued_at);
}
