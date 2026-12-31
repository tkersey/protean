const std = @import("std");
const contracts = @import("protean_contracts");
const builtin = @import("builtin");
const cert = @import("certification.zig");
const storage = @import("store.zig");
const namespace = @import("namespace.zig");
const Sha256 = @import("protean_content").Sha256;
const Certification = @import("kosmos").Diagnostics.Certification;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Digest = [32]u8;
const ahead_bytes_limit = 1 << 28;
const open_directory: Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
const create_file: Dir.CreateFileOptions = .{ .exclusive = true, .permissions = .fromMode(0o600) };

pub const promotion_limit = 4;
pub const promotion_publications = 1_000;
pub const promotion_sessions = 2;
pub const Fault = if (builtin.is_test)
    enum { none, pending, created, files, renamed }
else
    enum { none };

pub const Result = struct {
    entries: []const []const u8 = &.{},
    generation: ?[]const u8 = null,
    roots: ?[]const u8 = null,
    degraded_durability: ?bool = null,
};

const Entry = struct {
    name: []const u8,
    publications: u64,
    sessions: u64,
    since: u64,
};

const Manifest = struct {
    approved_root: []const u8,
    entries: []const Entry,
    format: []const u8 = "protean-promotion/1",
    previous: ?[]const u8,
};

const Ranking = struct {
    values: [promotion_limit]cert.ArtifactUsage = undefined,
    len: usize = 0,

    fn consider(self: *Ranking, value: cert.ArtifactUsage) void {
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            const prior = self.values[i];
            if (value.since > prior.since or (value.since == prior.since and
                std.mem.lessThan(u8, &value.artifact, &prior.artifact))) break;
        }
        if (i == self.values.len) return;
        self.len = @min(self.values.len, self.len + 1);
        @memmove(self.values[i + 1 .. self.len], self.values[i .. self.len - 1]);
        self.values[i] = value;
    }

    fn entries(self: *const Ranking, arena: Allocator) ![]Entry {
        const result = try arena.alloc(Entry, self.len);
        for (self.values[0..self.len], result) |value, *entry| entry.* = .{
            .name = try hex(arena, value.artifact),
            .publications = value.publications,
            .sessions = value.sessions,
            .since = value.since,
        };
        return result;
    }
};

fn hex(arena: Allocator, digest: Digest) ![]const u8 {
    return arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn artifactName(name: []const u8) !Digest {
    if (name.len != 64) return error.InvalidManifest;
    var digest: Digest = undefined;
    _ = std.fmt.hexToBytes(&digest, name) catch return error.InvalidManifest;
    if (!std.mem.eql(u8, name, &std.fmt.bytesToHex(digest, .lower))) return error.InvalidManifest;
    return digest;
}

const Qualification = struct { compiled: bool = false, excluded: bool = false };
const Qualifications = std.AutoHashMap(Digest, Qualification);

fn qualifications(arena: Allocator, owner: *cert.Owner) !Qualifications {
    var result = Qualifications.init(arena);
    const store = &owner.namespace.store;
    for (try owner.pairs(arena)) |value| {
        const found = try result.getOrPut(value.pair.artifact);
        if (!found.found_existing) found.value_ptr.* = .{};
        const qualification = found.value_ptr;
        if (value.executor == .compiled and value.compared_publications >= cert.probation)
            qualification.compiled = true;
        if (value.fenced != 0 or try owner.fenced(value.pair.toPair()))
            qualification.excluded = true;
    }
    var query = try store.database.prepare(
        "SELECT e.body,w.id FROM certification e LEFT JOIN certification w " ++
            "ON w.kind=? AND w.id=e.id WHERE e.kind=?",
        &.{
            .{ .integer = @backingInt(cert.Kind.exposure_window) },
            .{ .integer = @backingInt(cert.Kind.exposure) },
        },
    );
    defer query.deinit();
    while (try query.step() == .row) {
        const bytes = try query.bytes(0);
        if (bytes.len != @sizeOf(cert.Exposure)) return error.CorruptState;
        const exposure = std.mem.bytesToValue(cert.Exposure, bytes);
        if (exposure.suspect == 0 and query.isNull(1)) continue;
        if (result.getPtr(exposure.pair.artifact)) |item| item.excluded = true;
    }
    return result;
}

fn approvedRoot(owner: *cert.Owner, ref: @import("protean_content").Reference) !Digest {
    if (builtin.is_test) {
        if (owner.probe.promotion_root) |root| return root;
    }
    const bytes = try owner.namespace.store.object(owner.allocator, ref, null);
    defer owner.allocator.free(bytes);
    const runtime = try owner.host.admitRuntime(owner.allocator, bytes, ref.digest);
    const root = owner.host.approvedRootIdentity(runtime);
    try owner.host.releaseRuntime(runtime);
    return root;
}

fn select(arena: Allocator, owner: *cert.Owner, root: Digest, interval: u64) !Ranking {
    const qualified = try qualifications(arena, owner);
    const store = &owner.namespace.store;
    var query = try store.database.prepare("SELECT id,body FROM certification WHERE kind=?", &.{
        .{ .integer = @backingInt(cert.Kind.artifact_usage) },
    });
    defer query.deinit();
    var ranking: Ranking = .{};
    while (try query.step() == .row) {
        const bytes = try query.bytes(1);
        if (bytes.len != @sizeOf(cert.ArtifactUsage)) return error.CorruptState;
        var usage = std.mem.bytesToValue(cert.ArtifactUsage, bytes);
        if (!std.mem.eql(u8, &usage.artifact, try query.bytes(0))) return error.CorruptState;
        if (usage.publications < promotion_publications or usage.sessions < promotion_sessions or
            contracts.eql(root, usage.artifact)) continue;
        const q = qualified.get(usage.artifact) orelse continue;
        if (!q.compiled or q.excluded) continue;
        const ref = store.objectReference(usage.artifact, null) catch |err| switch (err) {
            error.MissingArtifact => continue,
            else => return err,
        };
        if (ref.bytes >= ahead_bytes_limit) continue;
        if (!contracts.eql(try approvedRoot(owner, ref), root)) continue;
        if (usage.interval != interval) usage.since = 0;
        ranking.consider(usage);
    }
    return ranking;
}

const Pending = struct { bytes: []const u8, watermark: cert.ExportState };

fn reserve(arena: Allocator, owner: *cert.Owner, source: cert.Source) !?Pending {
    const store = &owner.namespace.store;
    try store.begin();
    defer store.rollback();
    var mark = try owner.exportState();
    const kind = @backingInt(cert.Kind.pending_manifest);
    const id = cert.ExportState.id;
    if (mark.pending > mark.committed) {
        const bytes = try store.certification(arena, kind, id) orelse return error.CorruptState;
        return .{ .bytes = bytes, .watermark = mark };
    }
    const root = (try Certification.describePrepared(owner.host, source.prepared)).artifact;
    const ranking = try select(arena, owner, root, mark.pending);
    if (ranking.len == 0) return null;
    const bytes = try std.json.Stringify.valueAlloc(arena, Manifest{
        .approved_root = try hex(arena, root),
        .entries = try ranking.entries(arena),
        .previous = if (mark.committed == 0) null else try hex(arena, mark.generation),
    }, .{});
    mark.pending = try std.math.add(u64, mark.committed, 1);
    try store.putCertification(kind, id, bytes);
    try store.putCertification(@backingInt(cert.Kind.export_state), id, std.mem.asBytes(&mark));
    try owner.namespace.commit("promotion.pending");
    return .{ .bytes = bytes, .watermark = mark };
}

fn commit(owner: *cert.Owner, pending: Pending, digest: Digest) !void {
    const store = &owner.namespace.store;
    try store.begin();
    defer store.rollback();
    var mark = try owner.exportState();
    if (!contracts.eql(mark, pending.watermark)) return error.StaleExport;
    mark.committed = mark.pending;
    mark.generation = digest;
    const id = cert.ExportState.id;
    try store.putCertification(@backingInt(cert.Kind.export_state), id, std.mem.asBytes(&mark));
    try store.deleteCertification(@backingInt(cert.Kind.pending_manifest), id);
    try owner.namespace.commit("promotion.committed");
}

pub fn exportGeneration(
    arena: Allocator,
    owner: *cert.Owner,
    source: cert.Source,
    directory: []const u8,
    fault: Fault,
) !Result {
    if (!std.fs.path.isAbsolute(directory)) return error.InvalidArguments;
    var located = try locate(arena, owner, directory);
    defer located.found.close(owner.io);
    try outside(owner, located.found);
    const pending = try reserve(arena, owner, source) orelse return .{};
    if (builtin.is_test and fault == .pending) return error.Crash;
    const digest = storage.digest(pending.bytes);
    const id = try hex(arena, digest);
    const manifest = try std.json.parseFromSliceLeaky(Manifest, arena, pending.bytes, .{});
    if (manifest.entries.len == 0 or manifest.entries.len > promotion_limit or
        !std.mem.eql(u8, manifest.format, "protean-promotion/1")) return error.InvalidManifest;
    const entries = try arena.alloc([]const u8, manifest.entries.len);
    for (manifest.entries, entries, 0..) |entry, *name, i| {
        _ = try artifactName(entry.name);
        for (entries[0..i]) |prior|
            if (std.mem.eql(u8, prior, entry.name)) return error.InvalidManifest;
        name.* = entry.name;
    }
    const roots = try located.roots(arena, id);
    try located.create(owner, fault);
    try outside(owner, located.found);
    const parent = located.found;
    try namespace.lockExclusive(owner.io, .{
        .handle = parent.handle,
        .flags = .{ .nonblocking = false },
    });
    try publish(owner, parent, id, pending.bytes, entries, fault);
    if (builtin.is_test and fault == .renamed) return error.Crash;
    try commit(owner, pending, digest);
    return .{ .entries = entries, .generation = id, .roots = roots };
}

fn outside(owner: *cert.Owner, dir: Dir) !void {
    if (try namespace.contains(owner.namespace.directory, dir.handle))
        return error.InvalidArguments;
}

const Destination = struct {
    found: Dir,
    names: []const []const u8,
    existing: usize,

    fn roots(self: *const Destination, arena: Allocator, id: []const u8) ![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        try parts.append(arena, "/");
        try parts.appendSlice(arena, self.names);
        try parts.appendSlice(arena, &.{ id, "roots" });
        return std.fs.path.join(arena, parts.items);
    }

    fn create(self: *Destination, owner: *cert.Owner, fault: Fault) !void {
        const io = owner.io;
        for (self.names[self.existing..]) |name| {
            self.found.createDir(io, name, .fromMode(0o700)) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            if (builtin.is_test and fault == .created) return error.Crash;
            try descend(owner, &self.found, try self.found.openDir(io, name, open_directory));
            self.existing += 1;
        }
    }
};

fn descend(owner: *cert.Owner, found: *Dir, child: Dir) !void {
    errdefer child.close(owner.io);
    try owner.namespace.persist(found.handle);
    found.close(owner.io);
    found.* = child;
}

fn followLink(
    arena: Allocator,
    owner: *cert.Owner,
    current: *Dir,
    name: []const u8,
    target: Dir,
) !void {
    defer target.close(owner.io);
    const io = owner.io;
    var pending: std.ArrayList([]const u8) = .empty;
    try pending.append(arena, name);
    var followed: usize = 0;
    while (pending.pop()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (current.openDir(io, part, open_directory)) |child| {
            try descend(owner, current, child);
            continue;
        } else |err| switch (err) {
            error.SymLinkLoop, error.NotDir => {},
            else => return err,
        }
        const links_per_lookup = if (builtin.os.tag == .macos) 32 else 40;
        if (followed == links_per_lookup) return error.SymLinkLoop;
        followed += 1;
        var bytes: [Dir.max_path_bytes]u8 = undefined;
        const length = try current.readLink(io, part, &bytes);
        if (length == bytes.len) return error.NameTooLong;
        const path = try arena.dupe(u8, bytes[0..length]);
        if (std.fs.path.isAbsolute(path))
            try descend(owner, current, try Dir.openDirAbsolute(io, "/", open_directory));
        const start = pending.items.len;
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |component| try pending.append(arena, component);
        std.mem.reverse([]const u8, pending.items[start..]);
    }
    const identify = @import("durability.zig").identify;
    if (!contracts.eql(try identify(current.handle), try identify(target.handle)))
        return error.InvalidArguments;
}

fn descendExisting(arena: Allocator, owner: *cert.Owner, found: *Dir, name: []const u8) !bool {
    if (found.openDir(owner.io, name, open_directory)) |child| {
        try descend(owner, found, child);
    } else |err| switch (err) {
        error.FileNotFound => return false,
        error.NotDir, error.SymLinkLoop => {
            const target = found.openDir(owner.io, name, .{ .iterate = true }) catch |failure|
                switch (failure) {
                    error.FileNotFound => return error.InvalidArguments,
                    else => return failure,
                };
            try followLink(arena, owner, found, name, target);
        },
        else => return err,
    }
    return true;
}

fn locate(arena: Allocator, owner: *cert.Owner, path: []const u8) !Destination {
    const io = owner.io;
    var found = try Dir.openDirAbsolute(io, "/", .{ .iterate = true });
    errdefer found.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var existing: usize = 0;
    var components = std.mem.tokenizeScalar(u8, path, '/');
    while (components.next()) |name| {
        if (std.mem.eql(u8, name, ".")) continue;
        if (names.items.len != existing) {
            if (std.mem.eql(u8, name, "..")) {
                _ = names.pop();
            } else try names.append(arena, name);
            continue;
        }
        if (try descendExisting(arena, owner, &found, name)) existing += 1;
        try names.append(arena, name);
    }
    return .{ .found = found, .names = names.items, .existing = existing };
}

fn publish(
    owner: *cert.Owner,
    parent: Dir,
    id: []const u8,
    manifest: []const u8,
    entries: []const []const u8,
    fault: Fault,
) !void {
    const io = owner.io;
    const existing = parent.openDir(io, id, open_directory) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |generation| {
        defer generation.close(io);
        const file = try verifyAndPersist(owner, generation, manifest, entries);
        defer file.close(io);
        try owner.namespace.persistWith(parent.handle, file.handle);
    } else {
        var buffer: [80]u8 = undefined;
        const partial = try std.fmt.bufPrint(&buffer, ".{s}.partial", .{id});
        try parent.deleteTree(io, partial);
        try parent.createDir(io, partial, .fromMode(0o700));
        const generation = try parent.openDir(io, partial, open_directory);
        defer generation.close(io);
        const file = try writeGeneration(owner, generation, manifest, entries);
        defer file.close(io);
        if (builtin.is_test and fault == .files) return error.Crash;
        try parent.renamePreserve(partial, parent, id, io);
        try owner.namespace.persistWith(parent.handle, file.handle);
    }
}

const Sink = struct {
    io: std.Io,
    file: std.Io.File,

    pub fn write(self: Sink, bytes: []const u8) !void {
        try self.file.writeStreamingAll(self.io, bytes);
    }
};

fn writeGeneration(
    owner: *cert.Owner,
    generation: Dir,
    manifest: []const u8,
    entries: []const []const u8,
) !std.Io.File {
    const io = owner.io;
    const store = &owner.namespace.store;
    try generation.createDir(io, "roots", .fromMode(0o700));
    const roots = try generation.openDir(io, "roots", open_directory);
    defer roots.close(io);
    for (entries) |name| {
        const ref = try store.objectReference(try artifactName(name), null);
        const filename = name[0..64].* ++ ".kar";
        const file = try roots.createFile(io, filename, create_file);
        defer file.close(io);
        try store.writeObject(ref, Sink{ .file = file, .io = io });
        try owner.namespace.persist(file.handle);
    }
    const file = try generation.createFile(io, "manifest.json", create_file);
    errdefer file.close(io);
    try owner.namespace.persistWith(roots.handle, file.handle);
    try file.writeStreamingAll(io, manifest);
    try owner.namespace.persist(file.handle);
    try owner.namespace.persistWith(generation.handle, file.handle);
    return file;
}

fn entryKind(dir: Dir, io: std.Io, entry: Dir.Entry) !std.Io.File.Kind {
    if (entry.kind != .unknown) return entry.kind;
    return (try dir.statFile(io, entry.name, .{ .follow_symlinks = false })).kind;
}

fn verifyAndPersist(
    owner: *cert.Owner,
    generation: Dir,
    manifest: []const u8,
    names: []const []const u8,
) !std.Io.File {
    const io = owner.io;
    var children = generation.iterate();
    var count: usize = 0;
    while (try children.next(io)) |entry| {
        const kind = try entryKind(generation, io, entry);
        if (!(kind == .directory and std.mem.eql(u8, entry.name, "roots")) and
            !(kind == .file and std.mem.eql(u8, entry.name, "manifest.json")))
            return error.GenerationMismatch;
        count += 1;
    }
    if (count != 2) return error.GenerationMismatch;
    const file = try generation.openFile(io, "manifest.json", .{ .follow_symlinks = false });
    errdefer file.close(io);
    if ((try file.stat(io)).size != manifest.len) return error.GenerationMismatch;
    var scratch: [4096]u8 = undefined;
    var offset: usize = 0;
    while (offset < manifest.len) {
        const chunk = scratch[0..@min(scratch.len, manifest.len - offset)];
        if (try file.readPositionalAll(io, chunk, offset) != chunk.len or
            !std.mem.eql(u8, chunk, manifest[offset..][0..chunk.len]))
            return error.GenerationMismatch;
        offset += chunk.len;
    }
    const roots = try generation.openDir(io, "roots", open_directory);
    defer roots.close(io);
    var items = roots.iterate();
    var seen: usize = 0;
    while (try items.next(io)) |entry| {
        if (entry.name.len != 68 or !std.mem.endsWith(u8, entry.name, ".kar") or
            try entryKind(roots, io, entry) != .file) return error.GenerationMismatch;
        const name = entry.name[0..64];
        for (names) |expected| {
            if (std.mem.eql(u8, name, expected)) break;
        } else return error.GenerationMismatch;
        const artifact = try roots.openFile(io, entry.name, .{ .follow_symlinks = false });
        defer artifact.close(io);
        if (!contracts.eql(try artifactName(name), try fileDigest(io, artifact)))
            return error.GenerationMismatch;
        try owner.namespace.persist(artifact.handle);
        seen += 1;
    }
    if (seen != names.len) return error.GenerationMismatch;
    try owner.namespace.persistWith(roots.handle, file.handle);
    try owner.namespace.persist(file.handle);
    try owner.namespace.persistWith(generation.handle, file.handle);
    return file;
}

fn fileDigest(io: std.Io, file: std.Io.File) !Digest {
    var hash: Sha256 = .init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    const size = (try file.stat(io)).size;
    while (offset < size) {
        const chunk = buffer[0..@min(buffer.len, size - offset)];
        if (try file.readPositionalAll(io, chunk, offset) != chunk.len)
            return error.GenerationMismatch;
        hash.update(chunk);
        offset += chunk.len;
    }
    return hash.finalResult();
}
