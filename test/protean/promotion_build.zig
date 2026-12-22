const std = @import("std");
const contracts = @import("protean").contracts;
const native = @import("protean_native");
const kosmos = native.kosmos;
const cert = native.certification;
const support = @import("workspace_test_support.zig");
const fixtures = @import("native_certification.zig");
const promotion = native.testing.promotion;
const io = std.testing.io;
const Allocator = std.mem.Allocator;
const proof = @import("promotion_proof.zig");

fn deriveChild(a: Allocator, service: anytype) ![]const u8 {
    const ancestor = try support.packagedRuntime(service.roots, a);
    const root = native.testing.digest(ancestor);
    const exported = try kosmos.Compiler.exportSource(a, ancestor, root, .{});
    const policy = service.profile.semantic_construction;
    service.profile.semantic_construction = .{
        .roots = &.{root},
        .checkers = &.{kosmos.Compiler.checker_identity},
    };
    defer service.profile.semantic_construction = policy;
    const proposal = try native.source_records.encodeRecord(
        native.program_construction.CandidateDocument,
        a,
        .{ .version = 1, .proposal = .{
            .selected = exported.source.lowering.selected.module,
            .steps = &.{},
        } },
    );
    var builder = @import("horos").source.Builder.init(a);
    defer builder.deinit();
    const module = try @import("workspace_sources.zig").gcd(&builder);
    const document = try native.source_records.encode(a, module);
    const task = try fixtures.submit(service, a, "promotion-owner", fixtures.text("parent"));
    const child = try @import("workspace_programs.zig").deriveValidationCandidate(
        service,
        a,
        task,
        document,
        proposal,
    );
    const validated = try service.workspaceCommand(a, "validate-child", task, .{
        .program = .{ .validate = .{ .candidate = child.candidate } },
    });
    try std.testing.expectEqual(.observed, validated.disposition);
    var candidate = try service.workspaceCandidate(a, task, try support.nativeIdentity(
        child.candidate,
    ));
    defer candidate.deinit();
    const code = candidate.value.description.code;
    try std.testing.expect(!contracts.eql(code.digest, root));
    return service.namespace.store.object(a, code, null);
}

fn qualify(namespace: *native.Namespace, pair: cert.Pair, publications: u64) !void {
    const usage: cert.ArtifactUsage = .{
        .artifact = pair.artifact,
        .publications = publications,
        .sessions = 2,
        .since = publications,
    };
    const state: cert.PairState = .{
        .pair = .of(pair),
        .publications = usage.publications,
        .compared_publications = cert.probation,
        .agreements = cert.probation,
        .executor = .compiled,
    };
    const db = &namespace.store;
    try db.begin();
    defer db.rollback();
    try db.putCertification(
        @backingInt(cert.Kind.pair),
        std.mem.asBytes(&state.pair),
        std.mem.asBytes(&state),
    );
    try db.putCertification(
        @backingInt(cert.Kind.artifact_usage),
        &pair.artifact,
        std.mem.asBytes(&usage),
    );
    try namespace.commit("promotion.build-proof");
}

fn qualifyOtherRoot(a: Allocator, service: anytype, image: []const u8) !void {
    const owner = service.certifier.?;
    const source = service.roots.source();
    const certification = kosmos.Diagnostics.Certification;
    const core = try certification.describePrepared(owner.host, source.prepared);
    const bytes = try kosmos.Compiler.compile(a, null, .{ .hooks = .{ .control = true } });
    try owner.namespace.store.begin();
    defer owner.namespace.store.rollback();
    const artifact = try owner.namespace.store.putObject(bytes);
    try owner.namespace.commit("promotion.generic-root");
    try std.testing.expect(!contracts.eql(core.artifact, artifact.digest));
    const host = owner.host;
    const runtime = try host.admitRuntime(a, bytes, artifact.digest);
    defer support.expectCleanup(host.releaseRuntime(runtime));
    try std.testing.expectEqual(artifact.digest, try host.approvedRootIdentity(runtime));
    const prepared = try host.prepareWithRuntime(a, image, runtime, .{});
    defer support.expectCleanup(host.releasePrepared(prepared));
    const input = try contracts.encodeOwned(fixtures.Types.Input, a, fixtures.text("control"));
    const resident = try host.start(prepared, a, input);
    defer support.expectCleanup(host.discardResident(resident));
    const desc = try certification.describeResident(host, resident);
    try std.testing.expectEqual(.compiled, desc.executor);
    const pair = desc.pair orelse return error.MissingPair;
    try std.testing.expectEqual(artifact.digest, pair.artifact);
    try qualify(owner.namespace, pair, promotion.promotion_publications + 1);
}

test "native_promotion. export one workspace child for the build proof" {
    var fixture: fixtures.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var namespace = try native.Namespace.open(std.testing.allocator, io, try fixture.path("state"));
    defer support.expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    const a = fixture.arena.allocator();
    defer support.expectCleanup(service.close(a));
    const child = try deriveChild(a, &service);
    const pair = try proof.runEmbedded(a, child, .compiled);
    const owner = service.certifier.?;
    const directory = try proof.directory();
    try qualifyOtherRoot(a, &service, fixture.image);
    const mark = try owner.exportState();
    const empty = try promotion.exportGeneration(
        a,
        owner,
        service.roots.source(),
        directory,
        .none,
    );
    try std.testing.expectEqual(0, empty.entries.len);
    try std.testing.expectEqualDeep(mark, try owner.exportState());
    try qualify(&namespace, pair, promotion.promotion_publications);
    const result = try promotion.exportGeneration(
        a,
        service.certifier.?,
        service.roots.source(),
        directory,
        .none,
    );
    try std.testing.expectEqual(1, result.entries.len);
    const expected = std.fmt.bytesToHex(pair.artifact, .lower);
    try std.testing.expectEqualStrings(&expected, result.entries[0]);
    const id = result.generation orelse return error.MissingGeneration;
    const roots = try std.fmt.allocPrint(a, "{s}/{s}/roots", .{ directory, id });
    try std.testing.expectEqualStrings(roots, result.roots.?);
}
