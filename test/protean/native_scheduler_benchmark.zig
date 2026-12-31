//! Opt-in measurement through the real task owner. Setup, commits and checks
//! are outside each timed idle scan; no timing threshold is a correctness gate.
const std = @import("std");
const protean = @import("protean");
const horos = @import("horos");
const native = @import("protean_native");
const fixtures = @import("native_tasks.zig");
const cleanup = @import("native_test_support.zig").cleanup;

fn increment(_: native.Context, value: u32) !u32 {
    return value + 1;
}

fn present(ctx: native.Context, value: u32) !native.json.Value {
    return native.json.number(ctx.allocator, value);
}

test "native scheduler backlog benchmark" {
    const a = std.heap.smp_allocator;
    const io = std.testing.io;
    var compiled = try protean.compile(
        a,
        protean.system(.{
            .InitialArgs = u32,
            .Result = u32,
            .Failure = void,
            .application = fixtures.FairApplication,
        }),
    );
    defer compiled.deinit();
    const image = try a.alloc(u8, try horos.data.program_image.encodedLength(compiled.image()));
    defer a.free(image);
    _ = try horos.data.program_image.encode(a, compiled.image(), image);
    var admitted = try horos.data.program_image.Admitted.decode(a, image);
    defer admitted.deinit();
    const manifest = try fixtures.ownerManifest(
        a,
        image,
        admitted.identity(),
        "scheduler-benchmark",
    );
    defer a.free(manifest);
    const assets: native.discovery.Assets = .{
        .image = image,
        .application = "scheduler-benchmark",
        .manifest = manifest,
    };
    var application: native.discovery.Application = .{
        .arena = .init(a),
        .metadata = .null,
        .manifest = .null,
        .manifest_id = "unit",
        .image = .of(image),
        .image_identity = admitted.identity(),
    };
    defer application.deinit();
    application.manifest = (try native.json.parse(
        application.arena.allocator(),
        manifest,
        .{},
    )).value;
    var handlers = try schedulerHandlers(a);
    defer handlers.deinit();
    var grants: [3]native.registry.Grant = undefined;
    const profile: native.tasks.Profile = .{ .id = "offline", .runtime_identity = @splat(
        42,
    ), .bytes = "scheduler-benchmark", .authority = .{
        .grants = &grants,
        .principal = "test",
        .tenant = "test",
    } };
    for (&grants, handlers.entries) |*grant, entry| grant.* = .{
        .identity = entry.declaration.identity,
        .resource_role = entry.declaration.resource_role,
        .resource_identity = try profile.resourceIdentity(a, application.image_identity),
    };

    for ([_]usize{ 256, 1024, 4096, 16384 }) |count| {
        try schedulerCase(a, io, assets, &application, handlers, profile, count);
    }
}

fn schedulerHandlers(a: std.mem.Allocator) !native.Registry {
    var leaf = native.leaf(
        u32,
        u32,
        .{ .identity = "fair.leaf.v1", .resource_role = "local" },
        increment,
    );
    leaf.background = true;
    return native.Registry.init(a, &.{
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

fn schedulerCase(
    a: std.mem.Allocator,
    io: std.Io,
    assets: native.discovery.Assets,
    application: *native.discovery.Application,
    handlers: native.Registry,
    profile: native.tasks.Profile,
    count: usize,
) !void {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &path_buffer);
    const path = try std.fmt.allocPrint(a, "{s}/state", .{path_buffer[0..length]});
    defer a.free(path);
    var namespace = try native.Namespace.open(a, io, path);
    defer cleanup("namespace close", namespace.close());
    const launched = try @import("protean_launch").launch(a, application.image, null);
    defer cleanup("roots close", launched.close());
    var launched_profile = profile;
    launched_profile.roots = launched.roots;
    var service = try native.tasks.Service(fixtures.FairTypes).init(
        a,
        io,
        &namespace,
        assets,
        application,
        handlers,
        launched_profile,
    );
    defer cleanup("service close", service.close(a));
    var setup = std.heap.ArenaAllocator.init(a);
    defer setup.deinit();
    const frame = setup.allocator();
    const held = try frame.alloc(native.tasks.Work, service.attempts.count_max);
    defer {
        for (0..held.len) |_| {
            const work = service.attempts.first() orelse break;
            cleanup("held work release", service.notSent(frame, work));
        }
        std.debug.assert(service.attempts.idle());
    }
    for (held, 0..) |*work, i| {
        const operation = try std.fmt.allocPrint(frame, "held-{d}", .{i});
        const id = (try service.submit(frame, operation, 1)).receipt.task;
        try std.testing.expect(try service.pump(frame) == .progressed);
        const step = try service.pump(frame);
        try std.testing.expect(step == .work);
        work.* = step.work;
        try std.testing.expectEqual(id, work.task);
    }
    try expectBacklog(&service, held, 0);
    const realization = launched.witness.realization();
    try measureScheduler(a, io, &service, &namespace, held, count, realization);
}

fn measureScheduler(
    a: std.mem.Allocator,
    io: std.Io,
    service: *native.tasks.Service(fixtures.FairTypes),
    namespace: *native.Namespace,
    held: []const native.tasks.Work,
    count: usize,
    realization: @import("protean_launch").Realization,
) !void {
    const ids = try a.alloc([16]u8, count);
    defer a.free(ids);
    for (ids, 0..) |*id, i| {
        var request = std.heap.ArenaAllocator.init(a);
        defer request.deinit();
        const operation = try std.fmt.allocPrint(request.allocator(), "waiting-{d}", .{i});
        id.* = (try service.submit(request.allocator(), operation, 1)).receipt.task;
    }
    var pumps: usize = 0;
    var pump_ns_max: i96 = 0;
    for (0..count) |_| {
        var request = std.heap.ArenaAllocator.init(a);
        defer request.deinit();
        const start = std.Io.Clock.awake.now(io).nanoseconds;
        try std.testing.expect(try service.pump(request.allocator()) == .progressed);
        pump_ns_max = @max(pump_ns_max, std.Io.Clock.awake.now(io).nanoseconds - start);
        pumps += 1;
    }
    try expectBacklog(service, held, count);
    std.debug.print(
        "scheduler_admission tasks={d} realization={s} pumps={d} pump_ns_max={d} held={d}\n",
        .{ count, @tagName(realization), pumps, pump_ns_max, held.len },
    );
    const head = namespace.store.head;
    for (0..8) |sample| {
        var request = std.heap.ArenaAllocator.init(a);
        defer request.deinit();
        const start = std.Io.Clock.awake.now(io).nanoseconds;
        const step = try service.pump(request.allocator());
        const elapsed = std.Io.Clock.awake.now(io).nanoseconds - start;
        try std.testing.expect(step == .idle);
        try std.testing.expectEqualDeep(head, namespace.store.head);
        try expectBacklog(service, held, count);
        // Sample zero warms the same read path on both implementations.
        if (sample != 0) std.debug.print("scheduler_idle tasks={d} sample={d} ns={d}\n", .{
            count,
            sample,
            elapsed,
        });
    }
    try expectWaitingTasks(a, service, namespace, ids);
}

fn expectBacklog(
    service: *native.tasks.Service(fixtures.FairTypes),
    held: []const native.tasks.Work,
    count: usize,
) !void {
    try std.testing.expectEqual(count, service.runnable.len);
    try std.testing.expectEqual(service.attempts.count_max, held.len);
    try std.testing.expectEqual(held.len, service.attempts.items.items.len);
    for (held) |work| try std.testing.expect(service.holdsAttempt(work));
}

fn expectWaitingTasks(
    a: std.mem.Allocator,
    service: *native.tasks.Service(fixtures.FairTypes),
    namespace: *native.Namespace,
    ids: []const [16]u8,
) !void {
    for (ids) |id| {
        var request = std.heap.ArenaAllocator.init(a);
        defer request.deinit();
        var task = try service.task(request.allocator(), id);
        defer task.deinit();
        try std.testing.expectEqual(1, task.value.execution_revision);
        try std.testing.expectEqual(.requested, task.value.outcome_kind);
        try std.testing.expectEqual(
            0,
            try namespace.store.capabilityAttempts(id, "fair.leaf.v1"),
        );
    }
}
