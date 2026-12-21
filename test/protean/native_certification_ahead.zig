const std = @import("std");
const contracts = @import("protean").contracts;
const native = @import("protean_native");
const base = @import("native_certification.zig");
const expectCleanup = @import("workspace_test_support.zig").expectCleanup;
const certification = native.certification;
const Certification = native.kosmos.Diagnostics.Certification;
const Fixture = base.IdentityFixture;

const RootPairs = struct { ahead: certification.Pair, compiled: certification.Pair, turn: u64 };

const triggering: certification.Witness = .{ .issuer = 7, .sequence = 11, .step = 13, .field = 17 };

fn rootPairs(fixture: *Fixture) !RootPairs {
    const parent = std.testing.allocator;
    var namespace = try native.Namespace.open(parent, std.testing.io, try fixture.path("scout"));
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    _ = try base.complete(&service, parent, "scout-ahead", base.text("scout-ahead"));
    const ahead = try base.rewrittenPair(parent, owner);
    const turn = (try owner.pairState(ahead)).publications;
    try std.testing.expect(turn > 0);
    try namespace.store.begin();
    try owner.importFence(ahead, .{});
    try namespace.commit("certification.test-scout-fence");
    _ = try base.complete(&service, parent, "scout-compiled", base.text("scout-compiled"));
    const states = try owner.pairs(parent);
    defer parent.free(states);
    try std.testing.expectEqual(@as(usize, 2), states.len);
    for (states) |value| {
        const pair = value.pair.toPair();
        if (contracts.eql(pair, ahead)) continue;
        try std.testing.expectEqualSlices(u8, &ahead.artifact, &pair.artifact);
        try std.testing.expect(!std.mem.eql(u8, &ahead.compiler, &pair.compiler));
        try std.testing.expectEqual(turn, value.publications);
        return .{ .ahead = ahead, .compiled = pair, .turn = turn };
    }
    return error.MissingCompiledPair;
}

fn unrelated(index: usize, compiler: [32]u8) certification.Pair {
    var artifact: [32]u8 = @splat(0xa5);
    std.mem.writeInt(u64, artifact[0..8], index, .little);
    return .{ .artifact = artifact, .compiler = compiler, .code = @splat(0) };
}

fn row(subject: certification.Subject, pair: certification.Pair, uses: u64) certification.Exposure {
    return .{
        .task = subject.task,
        .pair = .of(pair),
        .first = 1,
        .last = uses,
        .uses = uses,
        .unchecked = uses,
    };
}

fn expectMarked(
    owner: *certification.Owner,
    subject: certification.Subject,
    pair: certification.Pair,
    expected: certification.Exposure,
) !void {
    const stored = (try owner.exposure(subject, pair)) orelse return error.MissingExposure;
    try std.testing.expectEqual(certification.Code.of(pair), stored.pair);
    try std.testing.expectEqual(expected.uses, stored.uses);
    try std.testing.expectEqual(expected.unchecked, stored.unchecked);
    try std.testing.expectEqual(@as(u64, 1), stored.suspect);
    try std.testing.expectEqual(triggering, stored.witness);
}

test "ahead_certification. a compiled fence marks both of a subject's rows under their own keys" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const pairs = try rootPairs(&fixture);
    const path = try fixture.path("state");
    const sibling: certification.Subject = .{ .task = @splat(83) };
    const sibling_pair = unrelated(1, pairs.compiled.compiler);
    var subject: certification.Subject = undefined;
    var ahead_row: certification.Exposure = undefined;
    const compiled_row = blk: {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        subject = .{ .task = try base.complete(&service, parent, "ahead", base.text("ahead")) };
        ahead_row = (try owner.exposure(subject, pairs.ahead)) orelse return error.MissingExposure;
        try std.testing.expect(ahead_row.unchecked > 0);
        try std.testing.expectEqual(@as(u64, 0), ahead_row.suspect);
        const compiled = row(subject, pairs.compiled, ahead_row.uses + 2);
        try namespace.store.begin();
        try owner.putExposure(subject, pairs.compiled, compiled);
        try owner.putExposure(sibling, sibling_pair, row(sibling, sibling_pair, 1));
        try owner.importFence(pairs.compiled, triggering);
        try namespace.commit("certification.test-compiled-fence");
        break :blk compiled;
    };
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    try expectMarked(owner, subject, pairs.compiled, compiled_row);
    try expectMarked(owner, subject, pairs.ahead, ahead_row);
    try std.testing.expect(try owner.suspected(subject));
    const untouched = (try owner.exposure(sibling, sibling_pair)).?;
    try std.testing.expectEqual(@as(u64, 0), untouched.suspect);
    try std.testing.expect(!try owner.suspected(sibling));
    try std.testing.expect(try Certification.fenced(owner.host, pairs.ahead));
    const ahead_before = try owner.pairState(pairs.ahead);
    const compiled_before = try owner.pairState(pairs.compiled);
    _ = try base.complete(&service, parent, "base", base.text("base"));
    const ahead_after = try owner.pairState(pairs.ahead);
    const compiled_after = try owner.pairState(pairs.compiled);
    try std.testing.expectEqual(ahead_before.publications, ahead_after.publications);
    try std.testing.expectEqual(compiled_before.publications, compiled_after.publications);
}

test "ahead_certification. an ahead fence leaves the compiled pair its own count" {
    const parent = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(parent, &.{});
    defer fixture.deinit();
    const pairs = try rootPairs(&fixture);
    const path = try fixture.path("state");
    var ahead_subject: certification.Subject = undefined;
    var compiled_subject: certification.Subject = undefined;
    var ahead_row: certification.Exposure = undefined;
    {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        ahead_subject = .{ .task = try base.complete(&service, parent, "a", base.text("ahead")) };
        ahead_row = (try owner.exposure(ahead_subject, pairs.ahead)) orelse
            return error.MissingExposure;
        try namespace.store.begin();
        try owner.importFence(pairs.ahead, triggering);
        try namespace.commit("certification.test-ahead-fence");
        try std.testing.expect(!try owner.fenced(pairs.compiled));
        compiled_subject = .{ .task = try base.complete(&service, parent, "c", base.text("c")) };
    }
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    try expectMarked(owner, ahead_subject, pairs.ahead, ahead_row);
    const compiled = (try owner.exposure(compiled_subject, pairs.compiled)) orelse
        return error.MissingExposure;
    try std.testing.expectEqual(ahead_row.uses, compiled.uses);
    try std.testing.expectEqual(@as(u64, 0), compiled.suspect);
    try std.testing.expect(!try owner.suspected(compiled_subject));
    const state = try owner.pairState(pairs.compiled);
    try std.testing.expectEqual(@as(u64, 0), state.fenced);
    try std.testing.expectEqual(pairs.turn, state.publications);
    try std.testing.expectEqual(@as(u64, 1), (try owner.pairState(pairs.ahead)).fenced);
    try std.testing.expect(!try Certification.fenced(owner.host, pairs.compiled));
}

const Order = enum { compiled_first, ahead_first };

fn fenceRoot(owner: *certification.Owner, pairs: RootPairs, order: Order) !void {
    switch (order) {
        .compiled_first => {
            try owner.importFence(pairs.compiled, triggering);
            try owner.importFence(pairs.ahead, triggering);
        },
        .ahead_first => {
            try owner.importFence(pairs.ahead, triggering);
            try owner.importFence(pairs.compiled, triggering);
        },
    }
}

fn expectListed(
    owner: *certification.Owner,
    probe: certification.Pair,
    subject: certification.Subject,
    saturated: bool,
) !void {
    try std.testing.expectEqual(saturated, try owner.fenced(probe));
    const stored = (try owner.exposure(subject, probe)).?;
    try std.testing.expectEqual(@intFromBool(saturated), stored.suspect);
}

fn checkFenceOrder(fixture: *Fixture, pairs: RootPairs, order: Order, others: usize) !void {
    const parent = std.testing.allocator;
    const path = try fixture.path(try std.fmt.allocPrint(
        fixture.arena.allocator(),
        "{t}-{d}",
        .{ order, others },
    ));
    const subject: certification.Subject = .{ .task = @splat(91) };
    const probe = unrelated(others + 1, pairs.compiled.compiler);
    const saturated = others >= 64;
    {
        var namespace = try native.Namespace.open(parent, std.testing.io, path);
        defer expectCleanup(namespace.close());
        var service = try fixture.open(&namespace, false);
        defer expectCleanup(service.close(fixture.arena.allocator()));
        const owner = service.certifier.?;
        try namespace.store.begin();
        try owner.putExposure(subject, probe, row(subject, probe, 1));
        for (0..others) |index|
            try owner.importFence(unrelated(index, pairs.compiled.compiler), .{});
        try fenceRoot(owner, pairs, order);
        try namespace.commit("certification.test-fence-order");
        try expectListed(owner, probe, subject, saturated);
    }
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, false);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    try expectListed(service.certifier.?, probe, subject, saturated);
}

test "ahead_certification. fences in either order leave unrelated pairs open until saturation" {
    for ([_]Order{ .compiled_first, .ahead_first }) |order| {
        var fixture: Fixture = undefined;
        try fixture.init(std.testing.allocator, &.{});
        defer fixture.deinit();
        const pairs = try rootPairs(&fixture);
        try checkFenceOrder(&fixture, pairs, order, 63);
        try checkFenceOrder(&fixture, pairs, order, 64);
    }
}

test "ahead_certification. R18.5 ahead-only fence on reused held resident selects compiled pair" {
    const parent = std.testing.allocator;
    var scout: Fixture = undefined;
    try scout.init(parent, &.{});
    defer scout.deinit();
    const pairs = try rootPairs(&scout);
    var fixture: base.FairFixture = undefined;
    try fixture.init(parent, &base.fairDeclarations());
    defer fixture.deinit();
    const path = try fixture.path("reused-ahead-fence");
    var namespace = try native.Namespace.open(parent, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var service = try fixture.open(&namespace, true);
    defer expectCleanup(service.close(fixture.arena.allocator()));
    const owner = service.certifier.?;
    const task = try base.submit(&service, parent, "r18-5", @as(u32, 1));
    var frame = std.heap.ArenaAllocator.init(parent);
    defer frame.deinit();
    const work = blk: for (0..64) |_| {
        switch (try service.pump(frame.allocator())) {
            .work => |item| break :blk item,
            else => {},
        }
    } else return error.MissingWork;
    const subject: certification.Subject = .{ .task = task };
    try std.testing.expect(service.residents.active != null);
    try std.testing.expect(try owner.exposure(subject, pairs.ahead) != null);
    try namespace.store.begin();
    try owner.importFence(pairs.ahead, triggering);
    try namespace.commit("certification.test-r18-5-ahead-fence");
    try std.testing.expect(service.residents.active != null);
    try base.perform(&service, parent, frame.allocator(), work);
    try base.finish(&service, parent, task);
    _ = try base.drain(&service);
    const compiled = (try owner.exposure(subject, pairs.compiled)) orelse
        return error.MissingCompiledExposure;
    try std.testing.expect(compiled.uses > 0);
    const state = try owner.pairState(pairs.compiled);
    try std.testing.expectEqual(@as(u64, 0), state.omitted_publications);
    try std.testing.expect(state.compared_publications > 0);
}
