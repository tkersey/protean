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

fn qualify(namespace: *native.Namespace, pair: cert.Pair) !void {
    const usage: cert.ArtifactUsage = .{
        .artifact = pair.artifact,
        .publications = 1000,
        .sessions = 2,
        .since = 1000,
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
    try qualify(&namespace, pair);
    const directory = try proof.directory();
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
