const std = @import("std");
const contracts = @import("protean").contracts;
const native = @import("protean_native");
const base = @import("native_certification.zig");
const expectCleanup = @import("workspace_test_support.zig").expectCleanup;
const cert = native.certification;
const durability = native.testing.durability;
const Testing = durability.Testing;
const promotion = native.testing.promotion;
const io = std.testing.io;
const cwd = std.Io.Dir.cwd;

const Synced = struct { external: usize, last: usize, commit: usize };

fn synced(trace: *const Testing) !Synced {
    var result: Synced = .{ .external = 0, .last = 0, .commit = 0 };
    for (trace.events[0..trace.count], 1..) |event, index| {
        if (std.mem.eql(u8, @tagName(event.point), "external")) {
            try std.testing.expectEqual(.stable, event.action);
            result.external += 1;
            result.last = index;
        }
        if (event.point == .seal and event.action == .write) result.commit = index;
    }
    return result;
}

fn identity(path: []const u8) !durability.Node {
    var dir = try cwd().openDir(io, path, .{});
    defer dir.close(io);
    return durability.identify(dir.handle);
}

fn expectPathSynced(trace: *const Testing, destination: []const u8) !usize {
    const commit = (try synced(trace)).commit;
    var directories: usize = 0;
    var path: ?[]const u8 = destination;
    while (path) |prefix| : (path = std.fs.path.dirname(prefix)) {
        const node = try identity(prefix);
        for (trace.events[0..commit]) |event| {
            if (event.point == .external and contracts.eql(event.node, node)) break;
        } else {
            std.debug.print("{s} is not full-synced before the commit\n", .{prefix});
            return error.UnsyncedAncestor;
        }
        directories += 1;
    }
    return directories;
}

const Opened = struct {
    namespace: native.Namespace,
    service: base.IdentityFixture.Service,

    fn open(self: *Opened, fixture: *base.IdentityFixture) !void {
        self.namespace = try native.Namespace.open(
            std.testing.allocator,
            io,
            try fixture.path("state"),
        );
        errdefer expectCleanup(self.namespace.close());
        self.service = try fixture.open(&self.namespace, false);
    }

    fn close(self: *Opened, fixture: *base.IdentityFixture) void {
        expectCleanup(self.service.close(fixture.arena.allocator()));
        expectCleanup(self.namespace.close());
    }
};

fn eligible(opened: *Opened) !void {
    const owner = opened.service.certifier.?;
    const source = opened.service.roots.source();
    const certification = native.kosmos.Diagnostics.Certification;
    const description = try certification.describePrepared(owner.host, source.prepared);
    owner.probe.promotion_root = description.artifact;
    const store = &opened.namespace.store;
    try store.begin();
    defer store.rollback();
    const artifact = (try store.putObject("durable export")).digest;
    const pair: cert.Code = .{ .artifact = artifact, .compiler = @splat(4), .code = @splat(9) };
    try store.putCertification(@backingInt(cert.Kind.artifact_usage), &artifact, std.mem.asBytes(
        &cert.ArtifactUsage{
            .artifact = artifact,
            .publications = 1_000,
            .sessions = 2,
            .since = 1_000,
            .last_session = @splat(23),
        },
    ));
    const state: cert.PairState = .{
        .pair = pair,
        .ordinal = 1_000,
        .publications = 1_000,
        .compared_publications = cert.probation,
        .agreements = cert.probation,
        .executor = .compiled,
    };
    try store.putCertification(@backingInt(cert.Kind.pair), std.mem.asBytes(&pair), std.mem.asBytes(
        &state,
    ));
    try opened.namespace.commit("outside-outputs.test-eligible");
}

fn exportTo(
    opened: *Opened,
    a: std.mem.Allocator,
    destination: []const u8,
    fault: promotion.Fault,
) !promotion.Result {
    return promotion.exportGeneration(
        a,
        opened.service.certifier.?,
        opened.service.roots.source(),
        destination,
        fault,
    );
}

test "outside outputs. a promotion export full-syncs its files and directories before committing" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var opened: Opened = undefined;
    try opened.open(&fixture);
    defer opened.close(&fixture);
    try eligible(&opened);
    const destination = try fixture.path("exports/generations");
    var trace: Testing = .{};
    Testing.active = &trace;
    defer Testing.active = null;
    const result = try exportTo(&opened, fixture.arena.allocator(), destination, .none);
    try std.testing.expectEqual(1, result.entries.len);
    const counted = try synced(&trace);
    const directories = try expectPathSynced(&trace, destination);
    try std.testing.expectEqual(directories + 4, counted.external);
    try std.testing.expect(counted.last < counted.commit);
}

fn printed(fixture: *base.IdentityFixture, name: []const u8) !std.json.ObjectMap {
    const a = fixture.arena.allocator();
    const line = try cwd().readFileAlloc(io, try fixture.path(name), a, .unlimited);
    return (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
}

fn declares(result: std.json.ObjectMap) bool {
    const value = result.get("degraded_durability") orelse return false;
    return value == .bool and value.bool;
}

fn promoted(opened: *Opened, fixture: *base.IdentityFixture, destination: []const u8) !u8 {
    const out = try cwd().createFile(io, try fixture.path("promoted.json"), .{});
    defer out.close(io);
    return native.testing.promoteExport(
        base.Types,
        fixture.arena.allocator(),
        &opened.service,
        destination,
        out,
    );
}

fn checkpointed(opened: *Opened, fixture: *base.IdentityFixture, task: [16]u8) !u8 {
    const out = try cwd().createFile(io, try fixture.path("checkpointed.json"), .{});
    defer out.close(io);
    var client: native.client.Client(base.Types) = .{ .service = &opened.service };
    const id = std.fmt.bytesToHex(task, .lower);
    return native.testing.humanCommand(
        base.Types,
        fixture.parent,
        &opened.service,
        &client,
        .@"export-checkpoint",
        .{ .task_id = &id, .checkpoint_output = try fixture.path("refused.par") },
        "refused-checkpoint",
        out,
    );
}

const falls_back = @import("builtin").os.tag == .macos;

fn refusedExport(witnessed: bool) !void {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var trace: Testing = .{ .always = !witnessed };
    Testing.active = &trace;
    defer Testing.active = null;
    var opened: Opened = undefined;
    if (!witnessed and !falls_back)
        return std.testing.expectError(error.StorageUnavailable, opened.open(&fixture));
    try opened.open(&fixture);
    defer opened.close(&fixture);
    try eligible(&opened);
    trace = .{ .always = !witnessed };
    if (witnessed) trace.refuse = .initMany(&.{ .external, .witness });
    const destination = try fixture.path("exports/refused");
    const exported = promoted(&opened, &fixture, destination);
    trace.always = false;
    try std.testing.expectEqual(falls_back, opened.namespace.degradedDurability());
    if (witnessed) return std.testing.expectError(error.StorageUnavailable, exported);
    try std.testing.expectEqual(0, try exported);
    const result = try printed(&fixture, "promoted.json");
    try std.testing.expectEqual(1, result.get("entries").?.array.items.len);
    try std.testing.expect(declares(result));
    var declared: usize = 0;
    var cached: usize = 0;
    for (trace.events[0..trace.count]) |event| if (event.point == .external) switch (event.action) {
        .declared => declared += 1,
        .cached => cached += 1,
        else => return error.AcceptedRefusedSync,
    };
    try std.testing.expect(cached > 0);
    try std.testing.expectEqual(cached, declared);
}

fn refusedCheckpoint() !void {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var opened: Opened = undefined;
    try opened.open(&fixture);
    defer opened.close(&fixture);
    const service = &opened.service;
    const task = try base.complete(service, fixture.parent, "refused", base.text("refused"));
    try std.testing.expect(!opened.namespace.degradedDurability());
    var trace: Testing = .{ .refuse = .initOne(.external) };
    Testing.active = &trace;
    defer Testing.active = null;
    const exited = checkpointed(&opened, &fixture, task);
    try std.testing.expectEqual(falls_back, opened.namespace.degradedDurability());
    if (!falls_back) return std.testing.expectError(error.StorageUnavailable, exited);
    try std.testing.expectEqual(0, try exited);
    try std.testing.expect(declares(try printed(&fixture, "checkpointed.json")));
}

test "outside outputs. an injected full-sync refusal on an outside output" {
    try refusedExport(true);
    try refusedExport(false);
    try refusedCheckpoint();
}

test "outside outputs. a retried export full-syncs the destination directories a crash created" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var opened: Opened = undefined;
    try opened.open(&fixture);
    defer opened.close(&fixture);
    try eligible(&opened);
    const a = fixture.arena.allocator();
    const destination = try fixture.path("exports/generations");
    try std.testing.expectError(error.Crash, exportTo(&opened, a, destination, .created));
    try cwd().access(io, try fixture.path("exports"), .{});
    var trace: Testing = .{};
    Testing.active = &trace;
    defer Testing.active = null;
    const result = try exportTo(&opened, a, destination, .none);
    try std.testing.expectEqual(1, result.entries.len);
    _ = try expectPathSynced(&trace, destination);
    const counted = try synced(&trace);
    try std.testing.expect(counted.last < counted.commit);
}

test "outside outputs. a checkpoint archive full-syncs its file and directory" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var opened: Opened = undefined;
    try opened.open(&fixture);
    defer opened.close(&fixture);
    const service = &opened.service;
    const task = try base.complete(service, fixture.parent, "archived", base.text("archived"));
    var trace: Testing = .{};
    Testing.active = &trace;
    defer Testing.active = null;
    var frame = std.heap.ArenaAllocator.init(fixture.parent);
    defer frame.deinit();
    _ = try opened.service.exportCheckpoint(
        frame.allocator(),
        task,
        try fixture.path("checkpoint.par"),
    );
    try std.testing.expectEqual(3, (try synced(&trace)).external);
}

test "outside outputs. product code syncs only through the durability module" {
    const a = std.testing.allocator;
    const inventory = try cwd().readFileAlloc(io, "repo_zig_paths.txt", a, .unlimited);
    defer a.free(inventory);
    var paths = std.mem.tokenizeScalar(u8, inventory, '\n');
    var scanned: usize = 0;
    while (paths.next()) |path| {
        if (!std.mem.startsWith(u8, path, "runtime/native/") or
            std.mem.eql(u8, path, "runtime/native/durability.zig")) continue;
        const source = try cwd().readFileAllocOptions(io, path, a, .unlimited, .of(u8), 0);
        defer a.free(source);
        var tokens = std.zig.Tokenizer.init(source);
        var previous: std.zig.Token.Tag = .invalid;
        var token = tokens.next();
        while (token.tag != .eof) : (token = tokens.next()) {
            const text = source[token.loc.start..token.loc.end];
            if (token.tag == .identifier and (std.mem.eql(u8, text, "fsync") or
                std.mem.eql(u8, text, "fdatasync") or
                (previous == .period and std.mem.eql(u8, text, "sync"))))
            {
                const line = std.mem.count(u8, source[0..token.loc.start], "\n") + 1;
                std.debug.print("{s}:{d} syncs outside durability.zig\n", .{ path, line });
                return error.UnownedSync;
            }
            previous = token.tag;
        }
        scanned += 1;
    }
    try std.testing.expect(scanned > 0);
}

test "outside outputs. promotion persists nested symbolic link targets and keeps the spelling" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var opened: Opened = undefined;
    try opened.open(&fixture);
    defer opened.close(&fixture);
    try eligible(&opened);
    const dir = fixture.temporary.dir;
    try dir.createDirPath(io, "first/hop");
    try dir.createDirPath(io, "second/target");
    try dir.createDirPath(io, "second/skipped");
    try dir.symLink(io, "../../second/skipped/../target", "first/hop/link", .{
        .is_directory = true,
    });
    try dir.symLink(io, try fixture.path("first/hop/link"), "via", .{ .is_directory = true });
    const destination = try fixture.path("via/exports");
    var trace: Testing = .{};
    Testing.active = &trace;
    defer Testing.active = null;
    const result = try exportTo(&opened, fixture.arena.allocator(), destination, .none);
    try std.testing.expectEqual(1, result.entries.len);
    try std.testing.expect(std.mem.startsWith(u8, result.roots.?, destination));
    try cwd().access(io, result.roots.?, .{});
    _ = try expectPathSynced(&trace, destination);
    _ = try expectPathSynced(&trace, try fixture.path("first/hop"));
    _ = try expectPathSynced(&trace, try fixture.path("second/skipped"));
    _ = try expectPathSynced(&trace, try fixture.path("second/target"));
}
