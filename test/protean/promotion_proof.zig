const std = @import("std");
const kosmos = @import("kosmos");
const contracts = @import("protean_contracts");
const Certification = kosmos.Diagnostics.Certification;
const Executor = @FieldType(Certification.Description, "executor");
const Allocator = std.mem.Allocator;
const io = std.testing.io;

pub fn directory() ![]const u8 {
    return std.testing.environ.getPosix("PROTEAN_PROMOTION_DIR") orelse
        error.MissingPromotionDirectory;
}

fn digestOf(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn cleanup(result: anyerror!void) void {
    result catch |err| std.debug.panic("promotion proof cleanup failed: {t}", .{err});
}

pub fn runEmbedded(a: Allocator, bytes: []const u8, expected: Executor) !Certification.Pair {
    const digest = digestOf(bytes);
    const exported = try kosmos.Compiler.exportSource(a, bytes, digest, .{});
    const own = exported.source.lowering.construction orelse return error.MissingOwnProgram;
    const host = try kosmos.Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 1 });
    defer cleanup(host.destroy());
    try Certification.attach(host, 1);
    defer cleanup(Certification.detach(host));
    const runtime = try host.admitRuntime(a, bytes, digest);
    defer cleanup(host.releaseRuntime(runtime));
    const prepared = try host.prepareWithRuntime(a, own.guest, runtime, .{});
    defer cleanup(host.releasePrepared(prepared));
    const input = try contracts.encodeOwned(struct { u64, u64 }, a, .{ 1071, 462 });
    const resident = try host.start(prepared, a, input, null).result;
    defer cleanup(host.discardResident(resident));
    const described = try Certification.describeResident(host, resident);
    try std.testing.expectEqual(expected, described.executor);
    try std.testing.expectEqual(digest, described.artifact);
    const result = try host.publish(resident, .{ .encoded = a }, .none, .{}).result;
    var output = try @import("horos_data").invocation.decode(
        @import("horos_data").invocation.Outcome,
        a,
        result.outcome.encoded,
    );
    defer output.deinit();
    try std.testing.expect(output.value == .completed);
    var answer = try contracts.decodeOwned(u64, a, output.value.completed);
    defer answer.deinit();
    try std.testing.expectEqual(@as(u64, 21), answer.value);
    return described.pair orelse error.MissingPair;
}

fn readChild(a: Allocator) ![]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, try directory(), .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    const first = try iter.next(io) orelse return error.MissingGeneration;
    try std.testing.expectEqual(.directory, first.kind);
    const generation = try a.dupe(u8, first.name);
    try std.testing.expect(try iter.next(io) == null);
    const manifest = try dir.readFileAlloc(io, try std.Io.Dir.path.join(a, &.{
        generation, "manifest.json",
    }), a, .unlimited);
    try std.testing.expectEqualStrings(
        &std.fmt.bytesToHex(digestOf(manifest), .lower),
        generation,
    );
    const Names = struct { entries: []const struct { name: []const u8 } };
    const parsed = try std.json.parseFromSlice(Names, a, manifest, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try std.testing.expectEqual(1, parsed.value.entries.len);
    const name = parsed.value.entries[0].name;
    const filename = try std.fmt.allocPrint(a, "{s}/roots/{s}.kar", .{ generation, name });
    const bytes = try dir.readFileAlloc(io, filename, a, .unlimited);
    const expected = std.fmt.bytesToHex(digestOf(bytes), .lower);
    try std.testing.expectEqualStrings(&expected, name);
    return bytes;
}

test "native_promotion. execute one exported entry on the ahead executor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try runEmbedded(a, try readChild(a), .ahead);
}
