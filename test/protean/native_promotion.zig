const std = @import("std");
const contracts = @import("protean").contracts;
const native = @import("protean_native");
const base = @import("native_certification.zig");
const expectCleanup = @import("workspace_test_support.zig").expectCleanup;
const cert = native.certification;
const promotion = native.testing.promotion;
const durability = native.testing.durability;
const Certification = native.kosmos.Diagnostics.Certification;
const Digest = [32]u8;
const io = std.testing.io;
const cwd = std.Io.Dir.cwd;

const Site = struct {
    namespace: native.Namespace,
    service: base.IdentityFixture.Service,
    directory: []const u8,
    a: std.mem.Allocator,

    fn open(self: *Site, fixture: *base.IdentityFixture, path: []const u8, hold: bool) !void {
        self.a = fixture.arena.allocator();
        self.directory = try fixture.path("exports");
        self.namespace = try native.Namespace.open(std.testing.allocator, io, path);
        errdefer expectCleanup(self.namespace.close());
        self.service = try fixture.open(&self.namespace, hold);
    }

    fn close(self: *Site) void {
        expectCleanup(self.service.close(self.a));
        expectCleanup(self.namespace.close());
    }

    fn owner(self: *Site) *cert.Owner {
        return self.service.certifier.?;
    }

    fn run(self: *Site, fault: promotion.Fault) !promotion.Result {
        self.owner().probe.promotion_root = try self.approved();
        defer self.owner().probe.promotion_root = null;
        return promotion.exportGeneration(
            self.a,
            self.owner(),
            self.service.roots.source(),
            self.directory,
            fault,
        );
    }

    fn get(self: *Site, kind: cert.Kind, key: []const u8) !?[]u8 {
        return self.namespace.store.certification(self.a, @backingInt(kind), key);
    }

    fn put(self: *Site, kind: cert.Kind, key: []const u8, row: anytype) !void {
        try self.namespace.store.putCertification(@backingInt(kind), key, std.mem.asBytes(&row));
    }

    fn state(self: *Site) !cert.ExportState {
        const raw = (try self.get(.export_state, cert.ExportState.id)) orelse return .{};
        try std.testing.expectEqual(@sizeOf(cert.ExportState), raw.len);
        return std.mem.bytesToValue(cert.ExportState, raw);
    }

    fn current(self: *Site, artifact: Digest) !cert.ArtifactUsage {
        const raw = (try self.get(.artifact_usage, &artifact)) orelse return error.MissingUsage;
        try std.testing.expectEqual(@sizeOf(cert.ArtifactUsage), raw.len);
        return std.mem.bytesToValue(cert.ArtifactUsage, raw);
    }

    fn seed(self: *Site, content: []const u8, publications: u64) !Digest {
        const runtime = try self.namespace.store.putObject(content);
        try self.seedRows(runtime.digest, publications);
        return runtime.digest;
    }

    fn seedRows(self: *Site, artifact: Digest, publications: u64) !void {
        const pair = code(artifact);
        const usage: cert.ArtifactUsage = .{
            .artifact = artifact,
            .publications = publications,
            .sessions = 2,
            .since = publications,
            .interval = 0,
            .last_session = @splat(23),
        };
        try self.put(.artifact_usage, &artifact, usage);
        const pair_state: cert.PairState = .{
            .pair = pair,
            .ordinal = publications,
            .publications = publications,
            .compared_publications = cert.probation,
            .agreements = cert.probation,
            .executor = .compiled,
        };
        try self.put(.pair, std.mem.asBytes(&pair), pair_state);
    }

    fn publish(self: *Site, artifact: Digest, count: u64) !void {
        const pair = code(artifact).toPair();
        try self.namespace.store.begin();
        defer self.namespace.store.rollback();
        for (0..count) |index| try self.owner().settle(
            .{ .task = @splat(11) },
            index + 1,
            .{ .pair = pair, .attempt = null, .executor = .compiled },
            self.service.roots.source(),
            null,
        );
        try self.namespace.commit("promotion.test-publication");
    }

    fn approved(self: *Site) !Digest {
        const source = self.service.roots.source();
        return (try Certification.describePrepared(self.owner().host, source.prepared)).artifact;
    }
};

fn code(artifact: Digest) cert.Code {
    return .{ .artifact = artifact, .compiler = @splat(4), .code = @splat(9) };
}

fn read(a: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) ![]const u8 {
    return dir.readFileAlloc(io, name, a, .unlimited);
}

fn directoryCount(path: []const u8) !usize {
    var dir = try cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |_| count += 1;
    return count;
}

const Manifest = struct {
    format: []const u8,
    previous: ?[]const u8,
    approved_root: []const u8,
    entries: []const Entry,

    const Entry = struct {
        name: []const u8,
        publications: u64,
        sessions: u64,
        since: u64,
    };
};

const contents = [_][]const u8{ "red", "green", "blue", "gold", "silver" };

fn checkGeneration(
    site: *Site,
    result: promotion.Result,
    prior: ?[]const u8,
    indices: []const usize,
    added: [contents.len]u64,
) !void {
    const id = result.generation orelse return error.MissingGeneration;
    const generation = try std.fs.path.join(site.a, &.{ site.directory, id });
    const roots = try std.fs.path.join(site.a, &.{ generation, "roots" });
    try std.testing.expectEqualStrings(roots, result.roots.?);
    try std.testing.expectEqual(2, try directoryCount(generation));
    try std.testing.expectEqual(indices.len, try directoryCount(roots));
    var dir = try cwd().openDir(io, generation, .{});
    defer dir.close(io);
    const bytes = try read(site.a, dir, "manifest.json");
    var document = try native.json.parse(site.a, bytes, .{});
    defer document.deinit();
    try std.testing.expectEqualStrings(bytes, try native.json.canonical(site.a, document.value));
    const fingerprint = std.fmt.bytesToHex(native.testing.digest(bytes), .lower);
    try std.testing.expectEqualStrings(&fingerprint, id);
    const parsed = try std.json.parseFromSlice(Manifest, site.a, bytes, .{});
    defer parsed.deinit();
    const manifest = parsed.value;
    try std.testing.expectEqualStrings("protean-promotion/1", manifest.format);
    try std.testing.expectEqualDeep(prior, manifest.previous);
    const root = std.fmt.bytesToHex(try site.approved(), .lower);
    try std.testing.expectEqualStrings(&root, manifest.approved_root);
    try std.testing.expectEqual(indices.len, manifest.entries.len);
    try std.testing.expectEqual(indices.len, result.entries.len);
    for (indices, manifest.entries, result.entries) |index, entry, result_name| {
        const content = contents[index];
        const name = std.fmt.bytesToHex(native.testing.digest(content), .lower);
        try std.testing.expectEqualStrings(&name, result_name);
        try std.testing.expectEqualStrings(&name, entry.name);
        const file = "roots/" ++ name ++ ".kar";
        try std.testing.expectEqualStrings(content, try read(site.a, dir, file));
        try std.testing.expectEqual(1_600 + index * 100 + added[index], entry.publications);
        const since = if (prior == null) entry.publications else added[index];
        try std.testing.expectEqual(since, entry.since);
        try std.testing.expectEqual(@as(u64, if (added[index] == 0) 2 else 3), entry.sessions);
    }
}

fn checkWatermark(site: *Site, number: u64, generation: []const u8) !void {
    const stored = try site.state();
    try std.testing.expectEqual(number, stored.committed);
    try std.testing.expectEqual(number, stored.pending);
    try std.testing.expectEqualStrings(generation, &std.fmt.bytesToHex(stored.generation, .lower));
    try std.testing.expect(try site.get(.pending_manifest, cert.ExportState.id) == null);
}

test "native_promotion. top four by interval and digest-named generations preserve earlier roots" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    var artifacts: [contents.len]Digest = undefined;
    for (&artifacts, contents, 0..) |*artifact, content, index|
        artifact.* = try site.seed(content, 1_600 + index * 100);
    try site.namespace.commit("promotion.test-fixture");
    const first = try site.run(.none);
    try checkGeneration(&site, first, null, &.{ 4, 3, 2, 1 }, @splat(0));
    try checkWatermark(&site, 1, first.generation.?);
    try std.testing.expectEqual(1, try directoryCount(site.directory));
    const added = [5]u64{ 5, 4, 3, 2, 0 };
    for (artifacts, added) |artifact, count| {
        if (count != 0) try site.publish(artifact, count);
    }
    const second = try site.run(.none);
    try checkGeneration(&site, second, first.generation, &.{ 0, 1, 2, 3 }, added);
    try checkWatermark(&site, 2, second.generation.?);
    try std.testing.expect(!std.mem.eql(u8, first.generation.?, second.generation.?));
    try std.testing.expectEqual(2, try directoryCount(site.directory));
    try checkGeneration(&site, first, null, &.{ 4, 3, 2, 1 }, @splat(0));
}

test "native_promotion. equal interval counts break ties by ascending artifact digest" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    var ids: [contents.len][64]u8 = undefined;
    for (&ids, contents) |*id, content|
        id.* = std.fmt.bytesToHex(try site.seed(content, 1_000), .lower);
    try site.namespace.commit("promotion.test-ties");
    std.mem.sort([64]u8, &ids, {}, struct {
        fn before(_: void, left: [64]u8, right: [64]u8) bool {
            return std.mem.order(u8, &left, &right) == .lt;
        }
    }.before);
    const result = try site.run(.none);
    try std.testing.expectEqual(4, result.entries.len);
    for (result.entries, ids[0..4]) |name, id| try std.testing.expectEqualStrings(&id, name);
}

fn disqualified(site: *Site) !void {
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    const local = code(try site.seed("ledger fence", 1_000));
    var fenced = try site.owner().pairState(local.toPair());
    fenced.fenced = 1;
    try site.put(.pair, std.mem.asBytes(&local), fenced);
    const alternative = code(try site.seed("another compiler", 1_000));
    var other = alternative;
    other.compiler = @splat(77);
    try site.put(.pair, std.mem.asBytes(&other), cert.PairState{ .pair = other });
    try Certification.importFence(site.owner().host, other.toPair());
    try std.testing.expect(!try Certification.fenced(site.owner().host, alternative.toPair()));
    const suspect = code(try site.seed("suspect exposure", 1_000));
    const subject: cert.Subject = .{ .task = @splat(51) };
    try site.owner().putExposure(subject, suspect.toPair(), .{
        .task = subject.task,
        .pair = suspect,
        .suspect = 1,
    });
    const short = code(try site.seed("short probation", 1_000));
    var probation = try site.owner().pairState(short.toPair());
    probation.compared_publications = 31;
    probation.agreements = 31;
    try site.put(.pair, std.mem.asBytes(&short), probation);
    const one = try site.seed("one session", 1_000);
    var usage = try site.current(one);
    usage.sessions = 1;
    try site.put(.artifact_usage, &one, usage);
    _ = try site.seed("short traffic", 999);
    const root = try site.approved();
    try site.owner().bindOrigin(root, site.service.roots.source());
    _ = try site.namespace.store.objectReference(root, null);
    try site.seedRows(root, 1_000);
    try site.seedRows(native.testing.digest("absent object"), 1_000);
    try site.namespace.commit("promotion.test-disqualified");
}

fn expectEmpty(site: *Site) !void {
    const before = site.namespace.store.head;
    const result = try site.run(.none);
    try std.testing.expectEqual(0, result.entries.len);
    try std.testing.expect(result.generation == null and result.roots == null);
    try std.testing.expect(try site.get(.export_state, cert.ExportState.id) == null);
    try std.testing.expect(try site.get(.pending_manifest, cert.ExportState.id) == null);
    try std.testing.expectEqualDeep(before, site.namespace.store.head);
    try std.testing.expectError(error.FileNotFound, cwd().access(io, site.directory, .{}));
}

test "native_promotion. every fence and suspect vetoes otherwise eligible artifacts" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    try disqualified(&site);
    try expectEmpty(&site);
}

test "native_promotion. inherited comparisons block only their runtime until settlement" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    const owner = site.owner();
    const store = &site.namespace.store;
    try store.begin();
    defer store.rollback();
    const artifact = try site.seed("awaiting comparison", 1_000);
    const other = try site.seed("unrelated", 1_000);
    var job = base.forkPublication(@splat(42), null);
    job.pair.artifact = artifact;
    job.obligation = .adaptive;
    job.ordinal = cert.probation + 1;
    const pair = job.pair.toPair();
    var exposure = cert.Exposure{ .task = job.task, .pair = job.pair, .uses = 2 };
    try owner.inheritExposure(job.subject(), pair, &exposure, .{
        .count = 1,
        .first = 1,
        .last = 1,
    }, job);
    const residual: cert.Subject = .{ .task = job.task, .work = @splat(9) };
    try owner.activateController(job.task, residual.work.?, @splat(10));
    try site.namespace.commit("promotion.test-pending");
    const first = try site.run(.none);
    try std.testing.expectEqual(1, first.entries.len);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(other, .lower), first.entries[0]);

    try store.begin();
    try owner.releaseExposure(job, true);
    try site.namespace.commit("promotion.test-agree");
    for ([_]cert.Subject{ job.subject(), residual }) |subject| {
        const settled = (try owner.exposure(subject, pair)).?;
        try std.testing.expectEqual(1, settled.unchecked);
        try std.testing.expectEqual(0, settled.suspect);
    }
    const second = try site.run(.none);
    try std.testing.expectEqual(2, second.entries.len);
    const name = std.fmt.bytesToHex(artifact, .lower);
    try std.testing.expect(std.mem.eql(u8, second.entries[0], &name) or
        std.mem.eql(u8, second.entries[1], &name));
}

test "native_promotion. fence saturation vetoes a qualified and individually unlisted runtime" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    const qualified = code(try site.seed("otherwise eligible", 1_000));
    try site.namespace.commit("promotion.test-saturation");
    for (0..64) |index| try Certification.importFence(
        site.owner().host,
        code(@splat(@intCast(index))).toPair(),
    );
    try std.testing.expect(!try Certification.fenced(site.owner().host, qualified.toPair()));
    try Certification.importFence(site.owner().host, code(@splat(64)).toPair());
    try std.testing.expect(try Certification.fenced(site.owner().host, qualified.toPair()));
    try expectEmpty(&site);
}

test "native_promotion. probation of a pair whose executor was never observed does not qualify" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    const artifact = (try site.namespace.store.putObject("unobserved executor")).digest;
    try site.seedRows(artifact, 1_000);
    const pair = code(artifact);
    try site.put(.pair, std.mem.asBytes(&pair), cert.PairState{
        .pair = pair,
        .ordinal = 1_000,
        .publications = 1_000,
        .compared_publications = cert.probation,
        .agreements = cert.probation,
    });
    try site.namespace.commit("promotion.test-unobserved");
    try expectEmpty(&site);
}

test "native_promotion. probation counts only for pairs Kosmos ran on the compiled tier" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    _ = try base.complete(&site.service, site.a, "observed", base.text("observed"));
    const rewritten = try site.owner().pairState(try base.rewrittenPair(site.a, site.owner()));
    try std.testing.expectEqual(cert.Executor.compiled, rewritten.executor);
    const earlier = std.mem.asBytes(&rewritten)[0..@offsetOf(cert.PairState, "executor")];
    try std.testing.expectError(error.CorruptState, cert.PairState.fromRow(earlier));
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    const ahead = code(try site.seed("ahead of time only", 1_000));
    var only_ahead = try site.owner().pairState(ahead.toPair());
    only_ahead.executor = .ahead;
    try site.put(.pair, std.mem.asBytes(&ahead), only_ahead);
    const compiled = try site.seed("compiled tier", 1_000);
    try site.namespace.commit("promotion.test-executors");
    const result = try site.run(.none);
    try std.testing.expectEqual(1, result.entries.len);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(compiled, .lower), result.entries[0]);
}

fn seedCrash(site: *Site) !Digest {
    try site.namespace.store.begin();
    defer site.namespace.store.rollback();
    const artifact = try site.seed("recoverable", 1_000);
    try site.namespace.commit("promotion.test-recoverable");
    return artifact;
}

fn cleanGeneration(a: std.mem.Allocator) ![]const u8 {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    _ = try seedCrash(&site);
    return a.dupe(u8, (try site.run(.none)).generation.?);
}

fn crashBoundary(fault: promotion.Fault, expected: []const u8) !void {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    const final = try std.fs.path.join(fixture.arena.allocator(), &.{
        try fixture.path("exports"), expected,
    });
    var artifact: Digest = undefined;
    {
        var site: Site = undefined;
        try site.open(&fixture, path, false);
        defer site.close();
        artifact = try seedCrash(&site);
        try std.testing.expectError(error.Crash, site.run(fault));
        const watermark = try site.state();
        try std.testing.expectEqual(0, watermark.committed);
        try std.testing.expectEqual(1, watermark.pending);
        const manifest = (try site.get(.pending_manifest, cert.ExportState.id)).?;
        const digest = std.fmt.bytesToHex(native.testing.digest(manifest), .lower);
        try std.testing.expectEqualStrings(expected, &digest);
        if (fault == .renamed) {
            try cwd().access(io, final, .{});
        } else try std.testing.expectError(error.FileNotFound, cwd().access(io, final, .{}));
    }
    var site: Site = undefined;
    try site.open(&fixture, path, false);
    defer site.close();
    try site.publish(artifact, 3);
    const repaired = try site.run(.none);
    try std.testing.expectEqualStrings(expected, repaired.generation.?);
    try std.testing.expectEqual(1, try directoryCount(site.directory));
    try checkWatermark(&site, 1, expected);
    const usage = try site.current(artifact);
    try std.testing.expectEqual(1_003, usage.publications);
    try std.testing.expectEqual(3, usage.since);
    try std.testing.expectEqual(1, usage.interval);
    const next = try site.run(.none);
    try checkWatermark(&site, 2, next.generation.?);
    const next_manifest = try std.fs.path.join(site.a, &.{ next.roots.?, "..", "manifest.json" });
    const bytes = try read(site.a, cwd(), next_manifest);
    const parsed = try std.json.parseFromSlice(Manifest, site.a, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(expected, parsed.value.previous.?);
    try std.testing.expectEqual(3, parsed.value.entries[0].since);
}

test "native_promotion. crash boundaries repair one generation and preserve intervening uses" {
    const expected = try cleanGeneration(std.testing.allocator);
    defer std.testing.allocator.free(expected);
    for ([_]promotion.Fault{ .pending, .created, .files, .renamed }) |fault|
        try crashBoundary(fault, expected);
}

test "native_promotion. the returned roots path opens every exported entry" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    const artifact = try seedCrash(&site);
    site.directory = try fixture.path("state/./../absent/../exports");
    const exported = try site.run(.none);
    try std.testing.expectError(
        error.FileNotFound,
        cwd().access(io, try fixture.path("absent"), .{}),
    );
    var roots = try cwd().openDir(io, exported.roots.?, .{ .iterate = true });
    defer roots.close(io);
    var entries = roots.iterate();
    const expected = std.fmt.bytesToHex(artifact, .lower) ++ ".kar";
    const entry = (try entries.next(io)) orelse return error.MissingRoot;
    const info = try roots.statFile(io, entry.name, .{ .follow_symlinks = false });
    try std.testing.expectEqual(.file, info.kind);
    try std.testing.expectEqualStrings(expected, entry.name);
    try std.testing.expect(try entries.next(io) == null);
    const bytes = try read(site.a, roots, expected);
    try std.testing.expectEqualSlices(u8, &artifact, &native.testing.digest(bytes));
}

fn refuseInside(site: *Site, destinations: []const []const u8) !void {
    for (destinations) |destination| {
        site.directory = destination;
        try std.testing.expectError(error.InvalidArguments, site.run(.none));
        try std.testing.expect(try site.get(.export_state, cert.ExportState.id) == null);
        try std.testing.expect(try site.get(.pending_manifest, cert.ExportState.id) == null);
    }
}

test "native_promotion. destinations within the state directory are refused before reserving" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    try fixture.temporary.dir.symLink(io, path, "alias", .{ .is_directory = true });
    {
        var site: Site = undefined;
        try site.open(&fixture, path, false);
        defer site.close();
        _ = try seedCrash(&site);
        try refuseInside(&site, &.{
            path,
            try fixture.path("state/exports"),
            try fixture.path("alias"),
            try fixture.path("alias/nested/exports"),
            try fixture.path("absent/missing/../../state/exports"),
        });
        try std.testing.expectError(
            error.FileNotFound,
            cwd().access(io, try fixture.path("absent"), .{}),
        );
        site.directory = try fixture.path("state/../exports");
        const exported = try site.run(.none);
        try checkWatermark(&site, 1, exported.generation.?);
        try std.testing.expectEqual(1, try directoryCount(try fixture.path("exports")));
    }
    var reopened = try native.Namespace.open(std.testing.allocator, io, path);
    try reopened.close();
}

fn expectPendingMismatch(site: *Site, manifest: []const u8) !void {
    try std.testing.expectError(error.GenerationMismatch, site.run(.none));
    const watermark = try site.state();
    try std.testing.expectEqual(0, watermark.committed);
    try std.testing.expectEqual(1, watermark.pending);
    const pending = (try site.get(.pending_manifest, cert.ExportState.id)).?;
    try std.testing.expectEqualStrings(manifest, pending);
}

test "native_promotion. an export opens only an existing namespace and creates none" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const a = std.testing.allocator;
    const missing = try fixture.path("missing");
    try std.testing.expectError(
        error.MissingNamespace,
        native.Namespace.openExisting(a, io, missing),
    );
    try std.testing.expectError(error.FileNotFound, cwd().access(io, missing, .{}));
    try fixture.temporary.dir.createDir(io, "empty", .fromMode(0o700));
    const empty = try fixture.path("empty");
    try std.testing.expectError(
        error.MissingNamespace,
        native.Namespace.openExisting(a, io, empty),
    );
    try std.testing.expectEqual(0, try directoryCount(empty));
    var created = try native.Namespace.open(a, io, empty);
    try created.close();
    var existing = try native.Namespace.openExisting(a, io, empty);
    try existing.close();
}

test "native_promotion. two namespaces sharing a destination serialize the same generation" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const first_path = try fixture.path("first-state");
    const bytes = first_attempt: {
        var first: Site = undefined;
        try first.open(&fixture, first_path, false);
        defer first.close();
        _ = try seedCrash(&first);
        try std.testing.expectError(error.Crash, first.run(.files));
        break :first_attempt (try first.get(.pending_manifest, cert.ExportState.id)).?;
    };
    const id = std.fmt.bytesToHex(native.testing.digest(bytes), .lower);
    const marker = "." ++ id ++ ".partial/active-write";
    {
        var second: Site = undefined;
        try second.open(&fixture, try fixture.path("second-state"), false);
        defer second.close();
        _ = try seedCrash(&second);
        {
            var dir = try cwd().openDir(io, second.directory, .{ .iterate = true });
            defer dir.close(io);
            const file: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
            try std.testing.expect(try file.tryLock(io, .exclusive));
            try dir.writeFile(io, .{ .sub_path = marker, .data = "held" });
            try std.testing.expectError(error.Busy, second.run(.none));
            try std.testing.expectEqualStrings("held", try read(second.a, dir, marker));
            const pending = (try second.get(.pending_manifest, cert.ExportState.id)).?;
            try std.testing.expectEqualStrings(bytes, pending);
            try std.testing.expectEqual(0, (try second.state()).committed);
        }
        const result = try second.run(.none);
        try std.testing.expectEqualStrings(&id, result.generation.?);
        try checkWatermark(&second, 1, &id);
    }
    var first: Site = undefined;
    try first.open(&fixture, first_path, false);
    defer first.close();
    const replay = try first.run(.none);
    try std.testing.expectEqualStrings(&id, replay.generation.?);
    try checkWatermark(&first, 1, &id);
    try std.testing.expectEqual(1, try directoryCount(first.directory));
}

fn checkRestoredGeneration(site: *Site, dir: std.Io.Dir, root: []const u8) !promotion.Result {
    const file = try dir.openFile(io, root, .{});
    defer file.close(io);
    const roots = try dir.openDir(io, "roots", .{});
    defer roots.close(io);
    const manifest = try dir.openFile(io, "manifest.json", .{});
    defer manifest.close(io);
    const parent = try cwd().openDir(io, site.directory, .{});
    defer parent.close(io);
    const expected = [_]durability.Node{
        try durability.identify(file.handle),
        try durability.identify(roots.handle),
        try durability.identify(manifest.handle),
        try durability.identify(dir.handle),
        try durability.identify(parent.handle),
    };
    var trace: durability.Testing = .{};
    durability.Testing.active = &trace;
    defer durability.Testing.active = null;
    const result = try site.run(.none);
    var reached: usize = 0;
    for (trace.events[0..trace.count]) |event| {
        if (event.point == .seal and event.action == .write) {
            try std.testing.expectEqual(expected.len, reached);
            return result;
        }
        if (reached < expected.len and event.point == .external and event.action == .stable and
            contracts.eql(event.node, expected[reached])) reached += 1;
    }
    return error.MissingWatermarkCommit;
}

fn untypedEntries(
    context: ?*anyopaque,
    reader: *std.Io.Dir.Reader,
    entries: []std.Io.Dir.Entry,
) std.Io.Dir.Reader.Error!usize {
    const count = try io.vtable.dirRead(context, reader, entries);
    for (entries[0..count]) |*entry| entry.kind = .unknown;
    return count;
}

test "native_promotion. replay resolves unreported directory entry types without following links" {
    try replayGeneration(true);
}

test "native_promotion. replay requires the pending manifest and precisely its intact roots" {
    try replayGeneration(false);
}

fn replayGeneration(untyped: bool) !void {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    const artifact = try seedCrash(&site);
    try std.testing.expectError(error.Crash, site.run(.renamed));
    const original = site.owner().io;
    var table = original.vtable.*;
    if (untyped) table.dirRead = untypedEntries;
    site.owner().io.vtable = &table;
    defer site.owner().io = original;
    const manifest = (try site.get(.pending_manifest, cert.ExportState.id)).?;
    const id = std.fmt.bytesToHex(native.testing.digest(manifest), .lower);
    const path = try std.fs.path.join(site.a, &.{ site.directory, &id });
    var dir = try cwd().openDir(io, path, .{});
    defer dir.close(io);
    const root = "roots/" ++ std.fmt.bytesToHex(artifact, .lower) ++ ".kar";
    try dir.writeFile(io, .{ .sub_path = "manifest.json", .data = "{}" });
    try expectPendingMismatch(&site, manifest);
    try dir.writeFile(io, .{ .sub_path = "manifest.json", .data = manifest });
    try dir.writeFile(io, .{ .sub_path = "roots/extra.kar", .data = "foreign" });
    try expectPendingMismatch(&site, manifest);
    try dir.deleteFile(io, "roots/extra.kar");
    try dir.writeFile(io, .{ .sub_path = root, .data = "wrong bytes" });
    try expectPendingMismatch(&site, manifest);
    try dir.deleteFile(io, root);
    try expectPendingMismatch(&site, manifest);
    const target = try fixture.path("valid");
    try cwd().writeFile(io, .{ .sub_path = target, .data = "recoverable" });
    try dir.symLink(io, target, root, .{});
    try expectPendingMismatch(&site, manifest);
    try dir.deleteFile(io, root);
    try dir.writeFile(io, .{ .sub_path = root, .data = "recoverable" });
    const repaired = try checkRestoredGeneration(&site, dir, root);
    try std.testing.expectEqualStrings(&id, repaired.generation.?);
    try checkWatermark(&site, 1, &id);
}

fn workspaceBuild(site: *Site, task: [16]u8) !void {
    var builder = @import("horos").source.Builder.init(site.a);
    defer builder.deinit();
    const program = try @import("workspace_sources.zig").gcd(&builder);
    const bytes = try native.source_records.encode(site.a, program);
    const built = try site.service.workspaceCommand(site.a, "build-promotion-test", task, .{
        .program = .{ .build = .{
            .source = .{ .json_text = .{ .bytes = bytes } },
            .source_kind = .source_records,
            .exposures = .{ .items = &.{} },
        } },
    });
    try std.testing.expectEqual(.observed, built.disposition);
    try std.testing.expect(built.program != null);
}

fn taskCounts(site: *Site, label: []const u8, sessions: u64) !u64 {
    const task = try base.submit(&site.service, site.a, label, base.text(label));
    if (sessions == 1) try workspaceBuild(site, task);
    try base.finish(&site.service, site.a, task);
    _ = try base.complete(&site.service, site.a, label[1..], base.text(label));
    const pairs = try site.owner().pairs(site.a);
    const artifact = try site.approved();
    var publications: u64 = 0;
    for (pairs) |pair| {
        if (contracts.eql(pair.pair.artifact, artifact)) publications += pair.publications;
    }
    const usage = try site.current(artifact);
    try std.testing.expectEqual(publications, usage.publications);
    try std.testing.expectEqual(publications, usage.since);
    try std.testing.expectEqual(sessions, usage.sessions);
    try std.testing.expect(try site.get(.export_state, cert.ExportState.id) == null);
    try std.testing.expect(try site.get(.pending_manifest, cert.ExportState.id) == null);
    try std.testing.expectEqual(0, try directoryCount(site.directory));
    return publications;
}

test "native_promotion. real settled tasks count once per owner and workspace builds never export" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    try fixture.temporary.dir.createDir(io, "exports", .default_dir);
    var prior: u64 = undefined;
    {
        var site: Site = undefined;
        try site.open(&fixture, path, false);
        defer site.close();
        _ = try seedCrash(&site);
        prior = try taskCounts(&site, "first-task", 1);
        try std.testing.expect(prior >= 2);
    }
    var site: Site = undefined;
    try site.open(&fixture, path, true);
    defer site.close();
    try std.testing.expect(try taskCounts(&site, "second-task", 2) >= prior + 2);
}

test "native_promotion. rollback and overlapping owners count each committed session once" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("state"), false);
    defer site.close();
    var second = try fixture.open(&site.namespace, false);
    defer expectCleanup(second.close(site.a));
    const artifact = native.testing.digest("interleaved");
    const first = &site.service;
    const certified: cert.Certified = .{
        .pair = code(artifact).toPair(),
        .attempt = null,
        .executor = .compiled,
    };
    const task: cert.Subject = .{ .task = @splat(32) };
    try site.namespace.store.begin();
    try first.certifier.?.settle(task, 1, certified, first.roots.source(), null);
    site.namespace.store.rollback();
    try std.testing.expect(try site.get(.artifact_usage, &artifact) == null);
    const sequence = [_]*base.IdentityFixture.Service{ first, &second, first, &second };
    for (sequence, 0..) |service, index| {
        try site.namespace.store.begin();
        defer site.namespace.store.rollback();
        try service.certifier.?.settle(task, index + 1, certified, service.roots.source(), null);
        try site.namespace.commit("promotion.test-interleave");
        const current = try site.current(artifact);
        try std.testing.expectEqual(index + 1, current.publications);
        try std.testing.expectEqual(@min(index + 1, 2), current.sessions);
    }
}

fn importsPromotion(bytes: [:0]const u8) !bool {
    const a = std.testing.allocator;
    var tokens = std.zig.Tokenizer.init(bytes);
    var token = tokens.next();
    while (token.tag != .eof) : (token = tokens.next()) {
        if (token.tag != .builtin or
            !std.mem.eql(u8, bytes[token.loc.start..token.loc.end], "@import")) continue;
        if (tokens.next().tag != .l_paren) return error.InvalidImport;
        const path = tokens.next();
        if (path.tag != .string_literal) continue;
        const encoded = bytes[path.loc.start..path.loc.end];
        const literal = try std.zig.string_literal.parseAlloc(a, encoded);
        defer a.free(literal);
        if (std.mem.eql(u8, std.fs.path.basename(literal), "promotion.zig")) return true;
    }
    return false;
}

test "native_promotion. only the CLI host imports the export module in product source" {
    const a = std.testing.allocator;
    const inventory = try read(a, cwd(), "repo_zig_paths.txt");
    defer a.free(inventory);
    var paths = std.mem.tokenizeScalar(u8, inventory, '\n');
    var host_imports = false;
    while (paths.next()) |path| {
        if (std.mem.startsWith(u8, path, "test/")) continue;
        const source = try cwd().readFileAllocOptions(io, path, a, .unlimited, .of(u8), 0);
        defer a.free(source);
        if (!try importsPromotion(source)) continue;
        try std.testing.expectEqualStrings("runtime/native/host.zig", path);
        host_imports = true;
    }
    try std.testing.expect(host_imports);
}

test "native_promotion. dangling symlink destination rejects before pending state" {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    var site: Site = undefined;
    try site.open(&fixture, try fixture.path("dangling-state"), false);
    defer site.close();
    _ = try seedCrash(&site);
    try fixture.temporary.dir.symLink(io, "nowhere-target", "dangling-dest", .{});
    const dest = try fixture.path("dangling-dest");
    try std.testing.expectError(
        error.InvalidArguments,
        promotion.exportGeneration(
            site.a,
            site.service.certifier.?,
            site.service.roots.source(),
            dest,
            .none,
        ),
    );
    const watermark = try site.state();
    try std.testing.expectEqual(@as(u64, 0), watermark.pending);
    try std.testing.expectEqual(@as(u64, 0), watermark.committed);
}

fn lockFailure(comptime failure: std.Io.File.LockError) @TypeOf(io.vtable.fileTryLock) {
    return struct {
        fn refuse(
            _: ?*anyopaque,
            _: std.Io.File,
            lock: std.Io.File.Lock,
        ) std.Io.File.LockError!bool {
            std.debug.assert(lock == .exclusive);
            return failure;
        }
    }.refuse;
}

fn unavailableLock(destination: bool, unsupported: bool, reserved: bool) !void {
    var fixture: base.IdentityFixture = undefined;
    try fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const path = try fixture.path("state");
    var table = io.vtable.*;
    table.fileTryLock = if (unsupported)
        lockFailure(error.FileLocksUnsupported)
    else
        lockFailure(error.SystemResources);
    var failed = io;
    failed.vtable = &table;
    const expected: anyerror = if (unsupported)
        error.FileLocksUnsupported
    else
        error.SystemResources;
    if (!destination) {
        var original = try native.Namespace.open(std.testing.allocator, io, path);
        try original.close();
        const observed: ?anyerror = attempted: {
            const opened = if (reserved)
                native.Namespace.openExisting(std.testing.allocator, failed, path)
            else
                native.Namespace.open(std.testing.allocator, failed, path);
            var value = opened catch |err| break :attempted err;
            try value.close();
            break :attempted null;
        };
        try std.testing.expectEqual(@as(?anyerror, expected), observed);
        var reopened = try native.Namespace.openExisting(std.testing.allocator, io, path);
        try reopened.close();
        return;
    }
    var site: Site = undefined;
    try site.open(&fixture, path, false);
    defer site.close();
    _ = try seedCrash(&site);
    if (reserved) try std.testing.expectError(error.Crash, site.run(.pending));
    {
        const saved = site.owner().io;
        site.owner().io = failed;
        defer site.owner().io = saved;
        try std.testing.expectError(expected, site.run(.none));
    }
    try std.testing.expectEqual(0, (try site.state()).committed);
    try std.testing.expectEqual(0, try directoryCount(site.directory));
    const pending = (try site.get(.pending_manifest, cert.ExportState.id)).?;
    const digest = std.fmt.bytesToHex(native.testing.digest(pending), .lower);
    const completed = try site.run(.none);
    try std.testing.expectEqualStrings(&digest, completed.generation.?);
    try checkWatermark(&site, 1, &digest);
}

test "native_promotion. a destination lock failure preserves the pending generation" {
    try unavailableLock(true, true, false);
    try unavailableLock(true, false, true);
}

test "native_promotion. owner lock errors remain distinct from contention" {
    try unavailableLock(false, true, false);
    try unavailableLock(false, false, true);
}
