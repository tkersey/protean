//! Private local namespace and process-crash seal. This is not distributed
//! custody: an archive import needs new admission; copying this directory is
//! rejected by its bound directory device/inode and OS principal.
const std = @import("std");
const contracts = @import("protean_contracts");
const evaluator = @import("protean_evaluator");
const PublisherRole = @import("tasks/request_stage.zig").Role;
const durability = @import("durability.zig");
const sqlite = @import("sqlite.zig");
const journal = @import("store.zig");
const c = @import("native_c");
const Sha256 = @import("protean_content").Sha256;
pub const AuditReport = @import("namespace_audit.zig").Report;
pub const ApplicationDecoder = @import("namespace_audit.zig").Decoder;
pub const ApplicationAuditValue = @import("namespace_audit.zig").Value;

fn regular(fd: c_int) !c.struct_protean_native_stat {
    var stat: c.struct_protean_native_stat = undefined;
    if (c.protean_native_fstat(fd, &stat) != 0) return error.StorageUnavailable;
    if (stat.st_mode & c.S_IFMT != c.S_IFREG or
        stat.st_mode & 0o077 != 0 or
        stat.st_uid != c.geteuid() or
        stat.st_nlink != 1)
    {
        return error.UnsafeStatePath;
    }
    return stat;
}
fn openFile(dir: c_int, name: [:0]const u8, flags: c_int) !c_int {
    const fd = c.openat(
        dir,
        name.ptr,
        flags | c.O_NONBLOCK | c.O_NOFOLLOW | c.O_CLOEXEC,
        @as(c_uint, 0o600),
    );
    if (fd < 0) return switch (std.c.errno(fd)) {
        .NOENT => error.FileNotFound,
        .EXIST => error.AlreadyExists,
        else => error.UnsafeStatePath,
    };
    errdefer _ = c.close(fd);
    _ = try regular(fd);
    return fd;
}
fn trustedParent(fd: c_int) !c.struct_protean_native_stat {
    var stat: c.struct_protean_native_stat = undefined;
    if (c.protean_native_fstat(fd, &stat) != 0) return error.StorageUnavailable;
    // SQLite opens a pathname after descriptor-based namespace admission.
    // An untrusted writer must not be able to replace any admitted ancestor in
    // that interval. Root and this OS principal are the launch trust boundary;
    // sticky /tmp is allowed, ordinary shared writable parents are not.
    if (stat.st_uid != 0 and stat.st_uid != c.geteuid()) return error.UnsafeStatePath;
    if (stat.st_mode & 0o022 != 0 and stat.st_mode & c.S_ISVTX == 0) return error.UnsafeStatePath;
    return stat;
}

const identity_name: [:0]const u8 = std.fmt.comptimePrint("identity.{d}", .{journal.format});
const creation_marker: [:0]const u8 = std.fmt.comptimePrint("creating.{d}", .{journal.format});
const entries = [_][:0]const u8{
    "state.sqlite",
    "state.sqlite-wal",
    "state.sqlite-journal",
    "seal",
    identity_name,
    "owner.lock",
    creation_marker,
};
fn inspectDirectory(a: std.mem.Allocator, io: std.Io, fd: c_int, validate_files: bool) !bool {
    const directory: std.Io.Dir = .{ .handle = fd };
    var iterator = directory.iterate();
    var count: usize = 0;
    var has_lock = false;
    var has_marker = false;
    while (try iterator.next(io)) |entry| {
        var known = false;
        for (entries) |name| known = known or std.mem.eql(u8, name, entry.name);
        if (!known) {
            if (std.mem.eql(u8, entry.name, "creating") or
                std.mem.eql(u8, entry.name, "identity") or
                std.mem.eql(u8, entry.name, "seal.next") or
                std.mem.startsWith(u8, entry.name, "creating.") or
                std.mem.startsWith(u8, entry.name, "identity."))
            {
                return error.UnsupportedStateFormat;
            }
            return error.UnsafeStatePath;
        }
        count += 1;
        has_marker = has_marker or std.mem.eql(u8, entry.name, creation_marker);
        has_lock = has_lock or std.mem.eql(u8, entry.name, "owner.lock");
        if (validate_files) {
            const name = try a.dupeSentinel(u8, entry.name, 0);
            defer a.free(name);
            const file = try openFile(fd, name, c.O_RDONLY);
            _ = c.close(file);
        }
    }
    if (count != 0 and !has_lock and !(has_marker and count == 1)) return error.CorruptState;
    return count != 0;
}
fn exists(dir: c_int, name: [:0]const u8) !bool {
    const fd = openFile(dir, name, c.O_RDONLY) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    _ = c.close(fd);
    return true;
}

fn readExact(fd: c_int, out: []u8) !void {
    const stat = try regular(fd);
    if (stat.st_size != out.len) return error.CorruptState;
    return readAt(fd, out, 0);
}

fn readAt(fd: c_int, out: []u8, start: usize) !void {
    var offset: usize = 0;
    while (offset < out.len) {
        const n = c.pread(fd, out[offset..].ptr, out.len - offset, @intCast(start + offset));
        if (n < 0 and std.c.errno(n) == .INTR) continue;
        if (n <= 0) return error.StorageUnavailable;
        offset += @intCast(n);
    }
}
fn writeAt(fd: c_int, bytes: []const u8, start: usize) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = c.pwrite(fd, bytes[offset..].ptr, bytes.len - offset, @intCast(start + offset));
        if (n < 0 and std.c.errno(n) == .INTR) continue;
        if (n <= 0) return error.StorageUnavailable;
        offset += @intCast(n);
    }
}

// Relative SQLite paths are expanded by its VFS. Check the physical cwd's
// ancestors too, so a writable parent cannot replace that expanded pathname.
fn trustedAncestry(start: c_int) !void {
    var current = c.openat(start, ".", c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
    if (current < 0) return error.StorageUnavailable;
    defer _ = c.close(current);
    for (0..4096) |_| {
        const stat = try trustedParent(current);
        const parent = c.openat(current, "..", c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
        if (parent < 0) return error.StorageUnavailable;
        var parent_stat: c.struct_protean_native_stat = undefined;
        if (c.protean_native_fstat(parent, &parent_stat) != 0) {
            _ = c.close(parent);
            return error.StorageUnavailable;
        }
        if (stat.st_dev == parent_stat.st_dev and stat.st_ino == parent_stat.st_ino) {
            _ = c.close(parent);
            return;
        }
        _ = c.close(current);
        current = parent;
    }
    return error.UnsafeStatePath;
}

pub fn contains(directory: c_int, candidate: c_int) !bool {
    var boundary: c.struct_protean_native_stat = undefined;
    if (c.protean_native_fstat(directory, &boundary) != 0) return error.StorageUnavailable;
    var current = c.openat(candidate, ".", c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
    if (current < 0) return error.StorageUnavailable;
    defer _ = c.close(current);
    for (0..4096) |_| {
        var stat: c.struct_protean_native_stat = undefined;
        if (c.protean_native_fstat(current, &stat) != 0) return error.StorageUnavailable;
        if (stat.st_dev == boundary.st_dev and stat.st_ino == boundary.st_ino) return true;
        const parent = c.openat(current, "..", c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
        if (parent < 0) return error.StorageUnavailable;
        var parent_stat: c.struct_protean_native_stat = undefined;
        if (c.protean_native_fstat(parent, &parent_stat) != 0) {
            _ = c.close(parent);
            return error.StorageUnavailable;
        }
        if (parent_stat.st_dev == stat.st_dev and parent_stat.st_ino == stat.st_ino) {
            _ = c.close(parent);
            return false;
        }
        _ = c.close(current);
        current = parent;
    }
    return error.UnsafeStatePath;
}

const Opening = durability.Device;

/// Descriptor-based path admission shared by state namespaces and archives.
/// The caller owns the returned descriptor. Only namespaces create a final dir.
pub fn openDirectory(
    a: std.mem.Allocator,
    path: []const u8,
    create_final: bool,
    private_final: bool,
) !c_int {
    var opening: Opening = .{};
    return walkDirectory(a, path, create_final, private_final, &opening) catch |err|
        if (err == error.FileNotFound) error.UnsafeStatePath else err;
}

fn walkDirectory(
    a: std.mem.Allocator,
    path: []const u8,
    create_final: bool,
    private_final: bool,
    opening: *Opening,
) !c_int {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.UnsafeStatePath;
    // Walk every component without following symlinks. Only the selected
    // final directory may be created; no ambient parent tree is modified.
    var components = std.mem.tokenizeScalar(u8, path, '/');
    var check = components;
    while (check.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.UnsafeStatePath;
    }
    var dir = c.open(if (path[0] == '/') "/" else ".", c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
    if (dir < 0) return error.StorageUnavailable;
    errdefer _ = c.close(dir);
    try trustedAncestry(dir);
    var component = components.next();
    while (component) |part| {
        const parent = try trustedParent(dir);
        const next = components.next();
        if (!std.mem.eql(u8, part, ".")) {
            const name = try a.dupeSentinel(u8, part, 0);
            defer a.free(name);
            var child = c.openat(
                dir,
                name.ptr,
                c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC,
            );
            if (child < 0 and create_final and next == null and std.c.errno(child) == .NOENT) {
                if (c.mkdirat(dir, name.ptr, 0o700) != 0) return error.StorageUnavailable;
                child = c.openat(
                    dir,
                    name.ptr,
                    c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC,
                );
            }
            if (child < 0) {
                const absent = (!create_final or next == null) and std.c.errno(child) == .NOENT;
                return if (absent) error.FileNotFound else error.UnsafeStatePath;
            }
            errdefer _ = c.close(child);
            if (create_final and next == null) {
                // Retry an interrupted mkdir's barrier. A mounted volume cannot
                // have been created by mkdir here or be flushed through this parent.
                if (parent.st_dev == (try durability.identify(child)).device)
                    try opening.stabilize(dir, dir, .opening);
            }
            _ = c.close(dir);
            dir = child;
        }
        component = next;
    }
    var stat: c.struct_protean_native_stat = undefined;
    if (c.protean_native_fstat(dir, &stat) != 0) return error.StorageUnavailable;
    if (private_final) {
        if (stat.st_mode & 0o077 != 0 or stat.st_uid != c.geteuid()) return error.UnsafeStatePath;
    } else _ = try trustedParent(dir);
    return dir;
}

pub const HeldWitness = struct {
    directory: c_int,
    lock: c_int,

    pub const capacity = 64;
    const start = 4096;
    const magic = "AGNHS001";
    const attempts_start = 56;
    const Bytes = [attempts_start + capacity * 32 + 32]u8;

    fn open(dir: c_int) !c_int {
        const fd = try openFile(dir, "seal", c.O_RDWR);
        errdefer _ = c.close(fd);
        if ((try regular(fd)).st_size != Namespace.seal_size) return error.CorruptState;
        return fd;
    }

    fn sealed(fd: c_int) !journal.Head {
        var latest: ?journal.Head = null;
        for (0..2) |index| if (try Namespace.readSlot(fd, index)) |head| {
            if (latest == null or head.generation > latest.?.generation) latest = head;
        };
        return latest orelse error.CorruptState;
    }

    pub fn record(
        self: HeldWitness,
        device: *durability.Device,
        attempts: []const [32]u8,
    ) !void {
        std.debug.assert(attempts.len != 0 and attempts.len <= capacity);
        const fd = try open(self.directory);
        defer _ = c.close(fd);
        const head = try sealed(fd);
        var bytes: Bytes = @splat(0);
        @memcpy(bytes[0..8], magic);
        std.mem.writeInt(u64, bytes[8..16], head.generation, .little);
        @memcpy(bytes[16..48], &head.digest);
        std.mem.writeInt(u64, bytes[48..56], attempts.len, .little);
        for (attempts, 0..) |attempt, index|
            @memcpy(bytes[attempts_start + index * 32 ..][0..32], &attempt);
        Sha256.hash(bytes[0 .. bytes.len - 32], bytes[bytes.len - 32 ..][0..32], .{});
        durability.observe(.held, .write);
        try writeAt(fd, &bytes, start);
        try device.stabilize(fd, self.lock, .held);
    }

    fn held(fd: c_int, bytes: *const Bytes) !usize {
        if (!std.mem.eql(u8, bytes[0..8], magic)) return 0;
        var checksum: [32]u8 = undefined;
        Sha256.hash(bytes[0 .. bytes.len - 32], &checksum, .{});
        if (!std.mem.eql(u8, bytes[bytes.len - 32 ..], &checksum)) return 0;
        const count = std.mem.readInt(u64, bytes[48..56], .little);
        if (count > capacity) return 0;
        const head = try sealed(fd);
        if (std.mem.readInt(u64, bytes[8..16], .little) != head.generation or
            !std.mem.eql(u8, bytes[16..48], &head.digest)) return 0;
        return @intCast(count);
    }

    fn adopt(namespace: *Namespace) !void {
        const fd = try open(namespace.directory);
        defer _ = c.close(fd);
        var bytes: Bytes = undefined;
        try readAt(fd, &bytes, start);
        if (std.mem.allEqual(u8, &bytes, 0)) return;
        var attempts: [capacity][32]u8 = undefined;
        const count = try held(fd, &bytes);
        for (attempts[0..count], 0..) |*attempt, index|
            attempt.* = bytes[attempts_start + index * 32 ..][0..32].*;
        try namespace.store.adoptHeldSends(attempts[0..count]);
        const erased: Bytes = @splat(0);
        durability.observe(.held, .write);
        try writeAt(fd, &erased, start);
        try namespace.stabilize(fd, namespace.lock, .held);
    }
};

const KeyClaim = struct {
    high_water: u64 = 0,
    serial: u64 = 0,

    const start = 8192;
    const stride = 4096;
    const magic = "AGNKC001";
    const Bytes = [56]u8;

    fn read(fd: c_int, index: usize) !?KeyClaim {
        var bytes: Bytes = undefined;
        try readAt(fd, &bytes, start + index * stride);
        if (!std.mem.eql(u8, bytes[0..8], magic)) return null;
        var checksum: [32]u8 = undefined;
        Sha256.hash(bytes[0..24], &checksum, .{});
        if (!std.mem.eql(u8, bytes[24..56], &checksum)) return null;
        const serial = std.mem.readInt(u64, bytes[16..24], .little);
        if (serial % 2 != index) return null;
        return .{ .high_water = std.mem.readInt(u64, bytes[8..16], .little), .serial = serial };
    }

    fn latest(fd: c_int) !KeyClaim {
        var claim: KeyClaim = .{};
        for (0..2) |index| if (try read(fd, index)) |saved| {
            if (saved.serial > claim.serial) claim = saved;
        };
        return claim;
    }

    fn write(fd: c_int, high_water: u64) !void {
        const prior = try latest(fd);
        if (high_water < prior.high_water) return error.CorruptState;
        const serial = try std.math.add(u64, prior.serial, 1);
        var bytes: Bytes = undefined;
        @memcpy(bytes[0..8], magic);
        std.mem.writeInt(u64, bytes[8..16], high_water, .little);
        std.mem.writeInt(u64, bytes[16..24], serial, .little);
        Sha256.hash(bytes[0..24], bytes[24..56], .{});
        durability.observe(.keys, .write);
        try writeAt(fd, &bytes, start + @as(usize, @intCast(serial % 2)) * stride);
    }
};

pub fn lockExclusive(io: std.Io, file: std.Io.File) !void {
    if (!try file.tryLock(io, .exclusive)) return error.Busy;
}

pub const Namespace = struct {
    pub const AuditTaskView = @import("namespace_audit.zig").AuditTaskView;

    allocator: std.mem.Allocator,
    directory: c_int,
    lock: c_int,
    database: *sqlite.Database,
    store: journal.Store,
    event_history_generation: u64 = 0,
    services: @import("tasks/types.zig").Services = .{},
    replay_active: @import("certification.zig").Occupancy = .{},
    fences: @import("certification.zig").FenceLog = .{},
    replays: @import("certification.zig").Replays = .{},
    identity: [32]u8,
    accounts: @import("certification.zig").Accounts = .{},
    held_tasks: std.AutoHashMapUnmanaged([16]u8, void) = .empty,
    pending_holds: std.ArrayList([16]u8) = .empty,
    staged_holds: std.ArrayList([16]u8) = .empty,
    holds_epoch: u64 = 0,
    pending_evicts: std.ArrayList([16]u8) = .empty,
    staged_evicts: std.ArrayList([16]u8) = .empty,
    evicts_epoch: u64 = 0,
    attempt_keys: @import("certification.zig").AttemptKeys = .{},
    refusals: @import("certification.zig").Refusals = .{},
    custody: std.AutoHashMapUnmanaged(evaluator.AttemptKey, PublisherRole) = .empty,
    settled: std.ArrayList(evaluator.AttemptKey) = .empty,
    settled_epoch: u64 = 0,
    outside: std.AutoHashMapUnmanaged(u64, durability.Device) = .empty,
    close_status: union(enum) { owned: ?anyerror, released: ?anyerror } = .{ .owned = null },

    pub fn audit(
        a: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        handlers: @import("registry.zig").Registry,
        decoder: ?ApplicationDecoder,
    ) !AuditReport {
        var owner = try openReadOnly(a, io, path);
        defer owner.close() catch |err| {
            std.log.err("namespace audit cleanup failed: {s}", .{@errorName(err)});
        };
        return @import("namespace_audit.zig").verify(&owner.store, handlers, decoder);
    }

    fn openReadOnly(a: std.mem.Allocator, io: std.Io, path: []const u8) !Namespace {
        const dir = try openDirectory(a, path, false, true);
        errdefer _ = c.close(dir);
        _ = try inspectDirectory(a, io, dir, false);
        const lock = try openFile(dir, "owner.lock", c.O_RDONLY);
        errdefer _ = c.close(lock);
        try lockExclusive(io, .{ .handle = lock, .flags = .{ .nonblocking = true } });
        _ = try inspectDirectory(a, io, dir, true);
        if (!try created(dir, lock)) return error.RecoveryRequired;
        var stat: c.struct_protean_native_stat = undefined;
        if (c.protean_native_fstat(dir, &stat) != 0) return error.StorageUnavailable;
        const identity_file = try openFile(dir, identity_name, c.O_RDONLY);
        defer _ = c.close(identity_file);
        var identity_bytes: [64]u8 = undefined;
        try readExact(identity_file, &identity_bytes);
        const identity = try validateIdentity(identity_bytes, stat);
        if (try exists(dir, creation_marker) or try exists(dir, "state.sqlite-journal"))
            return error.RecoveryRequired;
        const has_wal = try exists(dir, "state.sqlite-wal");
        const wal_header = try admitDatabase(dir, .read);
        const name = try std.fmt.allocPrint(a, "{s}/state.sqlite", .{path});
        defer a.free(name);
        const database = if (has_wal)
            try sqlite.Database.open(a, name, false)
        else
            try sqlite.Database.openCheckpointed(a, name);
        errdefer {
            database.close() catch |err| {
                std.log.err("namespace audit database cleanup failed: {s}", .{@errorName(err)});
            };
            database.destroy() catch |err| {
                std.log.err("namespace audit database destruction failed: {s}", .{@errorName(err)});
            };
        }
        try database.configureNamespace(true);
        var store = try journal.Store.initReadOnly(a, database, identity);
        errdefer store.deinit();
        if (has_wal) {
            try database.expectMode("PRAGMA journal_mode", "wal");
        } else if (!wal_header) return error.RecoveryRequired;
        try store.beginReadOnly();
        errdefer store.rollback();
        const self: Namespace = .{
            .allocator = a,
            .directory = dir,
            .lock = lock,
            .database = database,
            .store = store,
            .identity = identity,
        };
        if (try sealNeedsRecovery(dir, store.head)) return error.RecoveryRequired;
        return self;
    }

    pub fn open(a: std.mem.Allocator, io: std.Io, path: []const u8) !Namespace {
        return openAdmitting(a, io, path, .create);
    }

    pub fn openExisting(a: std.mem.Allocator, io: std.Io, path: []const u8) !Namespace {
        return openAdmitting(a, io, path, .existing);
    }

    fn openAdmitting(
        a: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        admission: enum { create, existing },
    ) !Namespace {
        var opening: Opening = .{};
        const creating = admission == .create;
        const dir = walkDirectory(a, path, creating, true, &opening) catch |err|
            return if (err == error.FileNotFound) error.MissingNamespace else err;
        errdefer _ = c.close(dir);
        var stat: c.struct_protean_native_stat = undefined;
        if (c.protean_native_fstat(dir, &stat) != 0) return error.StorageUnavailable;
        _ = try inspectDirectory(a, io, dir, false);
        const lock_flags: c_int = if (creating) c.O_RDWR | c.O_CREAT else c.O_RDWR;
        const lock = openFile(dir, "owner.lock", lock_flags) catch |err|
            return if (err == error.FileNotFound) error.MissingNamespace else err;
        errdefer _ = c.close(lock);
        try lockExclusive(io, .{ .handle = lock, .flags = .{ .nonblocking = true } });
        _ = try inspectDirectory(a, io, dir, true);
        const fresh = !try created(dir, lock);
        if (fresh and !creating) return error.MissingNamespace;
        if (fresh) try prepareCreation(dir, lock, &opening);
        const identity = try acquireIdentity(io, dir, stat, fresh, &opening);
        if (@import("builtin").os.tag == .macos)
            try opening.stabilize(lock, dir, .probe);
        _ = try admitDatabase(dir, if (fresh) .create else .write);
        const name = try std.fmt.allocPrint(a, "{s}/state.sqlite", .{path});
        defer a.free(name);
        const fallback: ?sqlite.Database.Fallback = if (opening.degraded)
            .{ .directory = dir, .witness = lock }
        else
            null;
        const database = try sqlite.Database.openChecked(a, name, fallback, opening);
        errdefer {
            database.close() catch |err| {
                std.log.err("namespace database cleanup failed: {s}", .{@errorName(err)});
            };
            database.destroy() catch |err| {
                std.log.err("namespace database destruction failed: {s}", .{@errorName(err)});
            };
        }
        try database.configureNamespace(false);
        var self: Namespace = .{
            .allocator = a,
            .directory = dir,
            .lock = lock,
            .database = database,
            .store = try openStore(a, database, dir, fresh, identity),
            .identity = identity,
        };
        errdefer self.store.deinit();
        self.store.send_gate.io = io;
        self.store.held_sends.seal = .{ .directory = dir, .lock = lock };
        if (!fresh) try HeldWitness.adopt(&self);
        try self.recover(io, fresh);
        return self;
    }

    fn openStore(
        a: std.mem.Allocator,
        database: *sqlite.Database,
        dir: c_int,
        fresh: bool,
        identity: [32]u8,
    ) !journal.Store {
        const admitted: ?journal.Head = if (fresh) null else head: {
            var candidate = try journal.Store.initReadOnly(a, database, identity);
            defer candidate.deinit();
            _ = try sealNeedsRecovery(dir, candidate.head);
            break :head candidate.head;
        };
        try database.expectMode("PRAGMA journal_mode=WAL", "wal");
        var store = try journal.Store.init(a, database, fresh, identity);
        errdefer store.deinit();
        if (admitted) |head| if (!contracts.eql(head, store.head)) return error.CorruptState;
        return store;
    }

    fn admitDatabase(dir: c_int, access: enum { create, write, read }) !bool {
        const flags: c_int = switch (access) {
            .create => c.O_RDWR | c.O_CREAT | c.O_EXCL,
            .write => c.O_RDWR,
            .read => c.O_RDONLY,
        };
        const fd = try openFile(dir, "state.sqlite", flags);
        defer _ = c.close(fd);
        if (access == .create or (try regular(fd)).st_size < 20) return false;
        var versions: [2]u8 = undefined;
        try readAt(fd, &versions, 18);
        return std.mem.eql(u8, &versions, &.{ 2, 2 });
    }

    fn created(dir: c_int, lock: c_int) !bool {
        const lock_size = (try regular(lock)).st_size;
        if (lock_size == 8) {
            var marker: [8]u8 = undefined;
            try readExact(lock, &marker);
            if (std.mem.eql(u8, &marker, "AGNREADY")) return true;
        }
        if (try exists(dir, creation_marker)) return false;
        if (lock_size != 0 or try exists(dir, identity_name)) return error.CorruptState;
        return false;
    }

    fn prepareCreation(dir: c_int, lock: c_int, opening: *Opening) !void {
        const partial = try exists(dir, creation_marker);
        for ([_][:0]const u8{
            identity_name,
            "state.sqlite",
            "state.sqlite-wal",
            "state.sqlite-journal",
            "seal",
        }) |name| {
            if (!try exists(dir, name)) continue;
            if (!partial) return error.CorruptState;
            if (c.unlinkat(dir, name.ptr, 0) != 0) return error.StorageUnavailable;
        }
        if (!partial) {
            const marker = try openFile(dir, creation_marker, c.O_WRONLY | c.O_CREAT | c.O_EXCL);
            _ = c.close(marker);
        }
        try opening.stabilize(dir, lock, .opening);
    }

    fn acquireIdentity(
        io: std.Io,
        dir: c_int,
        stat: c.struct_protean_native_stat,
        fresh: bool,
        opening: *Opening,
    ) ![32]u8 {
        const identity_file = try openFile(dir, identity_name, if (fresh)
            @as(c_int, c.O_RDWR | c.O_CREAT | c.O_EXCL)
        else
            c.O_RDONLY);
        defer _ = c.close(identity_file);
        var identity_bytes: [64]u8 = undefined;
        if (fresh) {
            @memcpy(identity_bytes[0..8], "AGNNS001");
            try io.randomSecure(identity_bytes[8..40]);
            std.mem.writeInt(u64, identity_bytes[40..48], @intCast(stat.st_dev), .little);
            std.mem.writeInt(u64, identity_bytes[48..56], @intCast(stat.st_ino), .little);
            std.mem.writeInt(u64, identity_bytes[56..64], @intCast(stat.st_uid), .little);
            try writeAt(identity_file, &identity_bytes, 0);
            try opening.stabilize(identity_file, dir, .opening);
        } else {
            try readExact(identity_file, &identity_bytes);
            _ = try validateIdentity(identity_bytes, stat);
        }
        return identity_bytes[8..40].*;
    }

    fn validateIdentity(bytes: [64]u8, stat: c.struct_protean_native_stat) ![32]u8 {
        if (!std.mem.eql(u8, bytes[0..8], "AGNNS001") or
            std.mem.readInt(u64, bytes[40..48], .little) != stat.st_dev or
            std.mem.readInt(u64, bytes[48..56], .little) != stat.st_ino or
            std.mem.readInt(u64, bytes[56..64], .little) != stat.st_uid)
        {
            return error.ForeignNamespace;
        }
        return bytes[8..40].*;
    }

    const slot_stride = 65536;
    const seal_size = 2 * slot_stride;
    const Slot = [112]u8;

    pub fn degradedDurability(self: *const Namespace) bool {
        return self.database.device().degraded;
    }

    fn stabilize(self: *Namespace, fd: c_int, witness: c_int, point: durability.Point) !void {
        try self.database.device().stabilize(fd, witness, point);
    }

    pub fn persist(self: *Namespace, fd: c_int) !void {
        return self.persistWith(fd, fd);
    }

    pub fn persistWith(self: *Namespace, fd: c_int, witness: c_int) !void {
        const device = (try durability.identify(fd)).device;
        if (device == (try durability.identify(self.lock)).device)
            return self.stabilize(fd, self.lock, .external);
        const local = fd == witness or device == (try durability.identify(witness)).device;
        const entry = try self.outside.getOrPutValue(self.allocator, device, .{});
        const primary = self.database.device();
        defer primary.degraded = primary.degraded or entry.value_ptr.degraded;
        try entry.value_ptr.stabilize(fd, if (local) witness else fd, .external);
    }

    fn recover(self: *Namespace, io: std.Io, fresh: bool) !void {
        const dir = self.directory;
        try self.database.checkpoint();
        const wal = try openFile(dir, "state.sqlite-wal", c.O_RDWR);
        defer _ = c.close(wal);
        try self.stabilize(wal, self.lock, .head);
        try self.stabilize(dir, self.lock, .head);
        if (fresh) {
            const fd = try openFile(self.directory, "seal", c.O_WRONLY | c.O_CREAT | c.O_EXCL);
            defer _ = c.close(fd);
            const page: [4096]u8 = @splat(0);
            for (0..seal_size / page.len) |index| try writeAt(fd, &page, index * page.len);
            try self.writeSlot(fd);
            try self.stabilize(dir, fd, .seal_entry);
        } else try self.seal();
        durability.observe(.ready, .write);
        try writeAt(self.lock, "AGNREADY", 0);
        try self.stabilize(self.lock, wal, .ready);
        durability.observe(.removal, .write);
        if (c.unlinkat(dir, creation_marker.ptr, 0) != 0 and std.c.errno(-1) != .NOENT)
            return error.StorageUnavailable;
        try self.stabilize(dir, self.lock, .removal);
        try @import("certification.zig").AttemptKeys.claim(self, io);
        try self.store.confirmSealed(self.store.head);
    }

    pub fn keyClaim(self: *Namespace) !u64 {
        const fd = try HeldWitness.open(self.directory);
        defer _ = c.close(fd);
        return (try KeyClaim.latest(fd)).high_water;
    }

    pub fn claimKeys(self: *Namespace, high_water: u64) !void {
        if (self.store.fenced) return error.StorageUnavailable;
        const fd = try HeldWitness.open(self.directory);
        defer _ = c.close(fd);
        try KeyClaim.write(fd, high_water);
        try self.stabilize(fd, self.lock, .keys);
    }

    fn readSlot(fd: c_int, index: usize) !?journal.Head {
        var bytes: Slot = undefined;
        try readAt(fd, &bytes, index * slot_stride);
        if (!std.mem.eql(u8, bytes[0..8], "AGNHD002")) return null;
        var checksum: [32]u8 = undefined;
        Sha256.hash(bytes[0..80], &checksum, .{});
        if (!std.mem.eql(u8, bytes[80..112], &checksum)) return null;
        const generation = std.mem.readInt(u64, bytes[8..16], .little);
        if (generation % 2 != index) return null;
        return .{
            .generation = generation,
            .parent = bytes[16..48].*,
            .digest = bytes[48..80].*,
        };
    }

    fn sealNeedsRecovery(dir: c_int, current: journal.Head) !bool {
        const fd = try openFile(dir, "seal", c.O_RDONLY);
        defer _ = c.close(fd);
        if ((try regular(fd)).st_size != seal_size) return error.CorruptState;
        var latest: ?journal.Head = null;
        for (0..2) |index| {
            if (try readSlot(fd, index)) |head| {
                if (latest == null or head.generation > latest.?.generation) latest = head;
            }
        }
        const sealed = latest orelse return error.CorruptState;
        if (sealed.generation == current.generation) {
            if (!contracts.eql(sealed, current)) return error.CorruptState;
            return false;
        }
        if (current.generation > 0 and current.generation - 1 == sealed.generation and
            std.mem.eql(u8, &sealed.digest, &current.parent)) return true;
        return error.RollbackDetected;
    }

    fn writeSlot(self: *Namespace, fd: c_int) !void {
        const head = self.store.head;
        var bytes: Slot = undefined;
        @memcpy(bytes[0..8], "AGNHD002");
        std.mem.writeInt(u64, bytes[8..16], head.generation, .little);
        @memcpy(bytes[16..48], &head.parent);
        @memcpy(bytes[48..80], &head.digest);
        Sha256.hash(bytes[0..80], bytes[80..112], .{});
        durability.observe(.seal, .write);
        try writeAt(fd, &bytes, @as(usize, @intCast(head.generation % 2)) * slot_stride);
        try self.stabilize(fd, self.lock, .seal);
    }

    fn seal(self: *Namespace) !void {
        errdefer self.store.fence();
        const fd = try openFile(self.directory, "seal", c.O_WRONLY);
        defer _ = c.close(fd);
        if ((try regular(fd)).st_size != seal_size) return error.CorruptState;
        try self.writeSlot(fd);
    }
    pub fn commit(self: *Namespace, transition: []const u8) !void {
        try self.stage(transition);
        try self.barrier();
    }

    pub fn stage(self: *Namespace, transition: []const u8) !void {
        try self.refusals.flush(self);
        try self.fences.confirm(self.allocator, &self.store);
        try self.fences.ensurePending(self.allocator);
        const epoch = self.store.transition_epoch;
        if (self.holds_epoch == epoch)
            try self.reserveStagedHolds(self.pending_holds.items.len);
        if (self.evicts_epoch == epoch)
            try self.staged_evicts.ensureUnusedCapacity(
                self.allocator,
                self.pending_evicts.items.len,
            );
        try self.store.stage(transition);
        self.refusals.acceptStage();
        self.fences.stagePending();
        if (self.holds_epoch == epoch)
            self.staged_holds.appendSliceAssumeCapacity(self.pending_holds.items);
        self.pending_holds.clearRetainingCapacity();
        if (self.evicts_epoch == epoch)
            self.staged_evicts.appendSliceAssumeCapacity(self.pending_evicts.items);
        self.pending_evicts.clearRetainingCapacity();
        if (self.settled_epoch == epoch) {
            for (self.settled.items) |id| {
                if (self.custody.remove(id)) evaluator.observeKey(id, .settle);
            }
        }
        self.settled.clearRetainingCapacity();
    }

    fn reserveStagedHolds(self: *Namespace, additional: usize) !void {
        const staged = try std.math.add(usize, self.staged_holds.items.len, additional);
        const count = std.math.cast(u32, staged) orelse return error.Capacity;
        const total = try std.math.add(u32, self.held_tasks.count(), count);
        try self.staged_holds.ensureTotalCapacity(self.allocator, staged);
        try self.held_tasks.ensureTotalCapacity(self.allocator, total);
    }

    pub fn stageHold(self: *Namespace, task: [16]u8) !void {
        if (self.hasHold(task)) return;
        if (!self.store.transaction and self.store.batch == null) {
            try self.held_tasks.put(self.allocator, task, {});
            return;
        }
        if (!self.store.transaction) {
            try self.reserveStagedHolds(1);
            self.staged_holds.appendAssumeCapacity(task);
            return;
        }
        if (self.holds_epoch != self.store.transition_epoch) {
            self.pending_holds.clearRetainingCapacity();
            self.holds_epoch = self.store.transition_epoch;
        }
        try self.pending_holds.append(self.allocator, task);
    }

    pub fn hasHold(self: *const Namespace, task: [16]u8) bool {
        if (self.held_tasks.contains(task)) return true;
        for (self.staged_holds.items) |held| if (std.mem.eql(u8, &held, &task)) return true;
        if (self.store.transaction and self.holds_epoch == self.store.transition_epoch) {
            for (self.pending_holds.items) |held| if (std.mem.eql(u8, &held, &task)) return true;
        }
        return false;
    }

    pub fn stageAccountEvict(self: *Namespace, task: [16]u8) !void {
        if (!self.store.transaction and self.store.batch == null) {
            self.accounts.remove(self.allocator, task);
            return;
        }
        if (!self.store.transaction) {
            for (self.staged_evicts.items) |held| if (std.mem.eql(u8, &held, &task)) return;
            try self.staged_evicts.append(self.allocator, task);
            return;
        }
        if (self.evicts_epoch != self.store.transition_epoch) {
            self.pending_evicts.clearRetainingCapacity();
            self.evicts_epoch = self.store.transition_epoch;
        }
        for (self.pending_evicts.items) |held| if (std.mem.eql(u8, &held, &task)) return;
        try self.pending_evicts.append(self.allocator, task);
    }

    fn discardPending(self: *Namespace) void {
        self.fences.discardPending();
        self.pending_holds.clearRetainingCapacity();
        self.staged_holds.clearRetainingCapacity();
        self.pending_evicts.clearRetainingCapacity();
        self.staged_evicts.clearRetainingCapacity();
    }

    pub fn settleCustody(self: *Namespace, id: evaluator.AttemptKey) !void {
        if (!self.custody.contains(id)) return;
        if (self.settled_epoch != self.store.transition_epoch) {
            self.settled.clearRetainingCapacity();
            self.settled_epoch = self.store.transition_epoch;
        }
        try self.settled.append(self.allocator, id);
    }

    pub const Sealed = struct { head: journal.Head };

    pub fn sealedHead(self: *const Namespace) error{Unsealed}!Sealed {
        const store = &self.store;
        if (store.fenced or store.transaction or store.projecting or store.batch != null)
            return error.Unsealed;
        const generation = store.sealed_generation orelse return error.Unsealed;
        if (generation != store.head.generation) return error.Unsealed;
        return .{ .head = store.head };
    }

    pub fn barrier(self: *Namespace) !void {
        if (self.store.fenced) return error.StorageUnavailable;
        if (self.store.transaction or self.store.projecting) return error.Busy;
        if (self.refusals.count != 0) {
            try self.store.begin();
            errdefer self.store.rollback();
            try self.stage("certification.refusal");
        }
        if (self.store.batch == null) return;
        errdefer self.discardPending();
        _ = try self.store.flush();
        errdefer self.store.fence();
        try self.publishSeal();
        self.fences.publishCommitted();
        for (self.staged_holds.items) |task| self.held_tasks.putAssumeCapacity(task, {});
        self.staged_holds.clearRetainingCapacity();
        for (self.staged_evicts.items) |task| self.accounts.remove(self.allocator, task);
        self.staged_evicts.clearRetainingCapacity();
        if (self.store.dispatching) |dispatch| {
            std.debug.assert(dispatch.sealed_at.* == 0);
            dispatch.sealed_at.* = self.store.sealed_generation.?;
        }
        self.refusals.clear();
        try @import("certification.zig").AttemptKeys.cover(self);
    }

    fn publishSeal(self: *Namespace) !void {
        try self.seal();
        try self.store.confirmSealed(self.store.head);
    }

    pub fn fence(self: *Namespace) void {
        self.store.closeSends();
        self.store.rollback();
        if (!self.store.fenced) self.barrier() catch |err| {
            std.log.warn("fence could not seal the preceding batch: {s}", .{@errorName(err)});
        };
        self.store.fence();
        self.discardPending();
    }
    /// The task owner joins all workers and retires residents first.
    pub fn close(self: *Namespace) !void {
        if (self.close_status == .owned) {
            self.store.rollback();
            if (!self.store.fenced) self.barrier() catch |err| {
                self.close_status.owned = self.close_status.owned orelse err;
            };
            if (self.store.fenced) {
                self.store.discardBatch();
                self.discardPending();
            }
            try self.database.close();
            try self.database.destroy();
            self.store.deinit();
            self.services.delays.deinit(self.allocator);
            self.refusals.deinit(self.allocator);
            self.accounts.deinit(self.allocator);
            self.held_tasks.deinit(self.allocator);
            self.pending_holds.deinit(self.allocator);
            self.staged_holds.deinit(self.allocator);
            self.pending_evicts.deinit(self.allocator);
            self.staged_evicts.deinit(self.allocator);
            self.replays.deinit(self.allocator);
            self.fences.deinit(self.allocator);
            self.custody.deinit(self.allocator);
            self.settled.deinit(self.allocator);
            self.outside.deinit(self.allocator);
            _ = c.close(self.lock);
            _ = c.close(self.directory);
            const failure = self.close_status.owned;
            self.* = undefined;
            self.close_status = .{ .released = failure };
        }
        if (self.close_status.released) |err| return err;
    }
};

fn auditSnapshot(a: std.mem.Allocator, path: []const u8) ![32]u8 {
    const dir = try openDirectory(a, path, false, true);
    defer _ = c.close(dir);
    var hash = Sha256.init(.{});
    for ([_][:0]const u8{
        "owner.lock",
        identity_name,
        "state.sqlite",
        "state.sqlite-journal",
        "seal",
        "state.sqlite-wal",
        "state.sqlite-shm",
        creation_marker,
        "identity",
        "creating",
        "identity.36",
        "creating.36",
        "identity.37",
        "creating.37",
        "identity.38",
        "creating.38",
        "identity.39",
        "creating.39",
        "seal.next",
    }) |name| {
        hash.update(name);
        const fd = openFile(dir, name, c.O_RDONLY) catch |err| switch (err) {
            error.FileNotFound => {
                hash.update(&.{0});
                continue;
            },
            else => return err,
        };
        defer _ = c.close(fd);
        hash.update(&.{1});
        const stat = try regular(fd);
        const bytes = try a.alloc(u8, @intCast(stat.st_size));
        defer a.free(bytes);
        try readExact(fd, bytes);
        hash.update(bytes);
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return digest;
}

test "namespace read-only audit preserves bytes and refuses missing paths and live ownership" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/audit", .{buffer[0..length]});
    defer a.free(path);
    var handlers = try @import("registry.zig").Registry.init(a, &.{});
    defer handlers.deinit();
    try std.testing.expectError(
        error.UnsafeStatePath,
        Namespace.audit(a, io, path, handlers, null),
    );
    const missing = c.openat(temporary.dir.handle, "audit", c.O_RDONLY | c.O_DIRECTORY);
    if (missing >= 0) _ = c.close(missing);
    try std.testing.expect(missing < 0 and std.c.errno(missing) == .NOENT);
    var owner = try Namespace.open(a, io, path);
    var live = true;
    defer if (live) owner.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectError(error.Busy, Namespace.audit(a, io, path, handlers, null));
    try owner.close();
    live = false;
    const before = try auditSnapshot(a, path);
    const report = try Namespace.audit(a, io, path, handlers, null);
    try std.testing.expectEqual(0, report.tasks);
    try std.testing.expectEqual(.not_assessed, report.application_readability);
    try std.testing.expectEqual(.not_assessed, report.continuation_compatibility);
    try std.testing.expectEqualSlices(u8, &before, &try auditSnapshot(a, path));
}

test "namespace read-only audit preserves seal gaps for normal recovery" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/audit-gap", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    var live = true;
    defer if (live) owner.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    try owner.store.begin();
    _ = try owner.store.commit("unsealed");
    try owner.close();
    live = false;
    const before = try auditSnapshot(a, path);
    var handlers = try @import("registry.zig").Registry.init(a, &.{});
    defer handlers.deinit();
    try std.testing.expectError(
        error.RecoveryRequired,
        Namespace.audit(a, io, path, handlers, null),
    );
    try std.testing.expectEqualSlices(u8, &before, &try auditSnapshot(a, path));
    owner = try Namespace.open(a, io, path);
    live = true;
    try std.testing.expectEqual(1, owner.store.head.generation);
    try owner.close();
    live = false;
    _ = try Namespace.audit(a, io, path, handlers, null);
}

test "namespace read-only audit leaves incompatible native state untouched" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/audit-format", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    var live = true;
    defer if (live) owner.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    try owner.database.exec("PRAGMA ignore_check_constraints=ON; UPDATE meta SET format=0;");
    try owner.database.expectMode("PRAGMA journal_mode=DELETE", "delete");
    try owner.close();
    live = false;
    try expectRefusal(path, error.UnsupportedStateFormat);
}

fn expectRefusal(path: []const u8, reason: anyerror) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const before = try auditSnapshot(a, path);
    var handlers = try @import("registry.zig").Registry.init(a, &.{});
    defer handlers.deinit();
    try std.testing.expectError(reason, Namespace.audit(a, io, path, handlers, null));
    try std.testing.expectEqualSlices(u8, &before, &try auditSnapshot(a, path));
    try std.testing.expectError(reason, Namespace.openExisting(a, io, path));
    try std.testing.expectEqualSlices(u8, &before, &try auditSnapshot(a, path));
    try std.testing.expectError(reason, Namespace.open(a, io, path));
    try std.testing.expectEqualSlices(u8, &before, &try auditSnapshot(a, path));
}

test "namespace refuses retired identities and creation markers before modifying storage" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    for ([_]u32{ 22, 35, 36, 37, 38, 39 }) |version| {
        const path = try std.fmt.allocPrint(a, "{s}/retired-{d}", .{ buffer[0..length], version });
        defer a.free(path);
        var owner = try Namespace.open(a, io, path);
        var live = true;
        defer if (live) owner.close() catch @panic("retired fixture close");
        try owner.database.exec("PRAGMA ignore_check_constraints=ON;");
        try owner.database.run("UPDATE meta SET format=?", &.{.{ .integer = version }});
        if (version == 22) try owner.database.expectMode("PRAGMA journal_mode=DELETE", "delete");
        try owner.close();
        live = false;
        const dir: std.Io.Dir = .{ .handle = try openDirectory(a, path, false, true) };
        defer dir.close(io);
        if (version == 22) {
            (try dir.createFile(io, "owner.lock", .{})).close(io);
            try expectRefusal(path, error.CorruptState);
        }
        const names: [2][:0]const u8 = switch (version) {
            36 => .{ "identity.36", "creating.36" },
            37 => .{ "identity.37", "creating.37" },
            38 => .{ "identity.38", "creating.38" },
            39 => .{ "identity.39", "creating.39" },
            else => .{ "identity", "creating" },
        };
        const retired, const marker = names;
        try dir.rename(identity_name, dir, retired, io);
        if (version == 22) {
            try createHotJournal(a, io, path);
            try std.testing.expect(try exists(dir.handle, "state.sqlite-journal"));
        } else try std.testing.expect(try exists(dir.handle, "state.sqlite-wal"));
        try expectRefusal(path, error.UnsupportedStateFormat);
        try dir.deleteFile(io, retired);
        (try dir.createFile(io, "owner.lock", .{})).close(io);
        _ = c.close(try openFile(dir.handle, marker, c.O_WRONLY | c.O_CREAT | c.O_EXCL));
        try expectRefusal(path, error.UnsupportedStateFormat);
    }
}

fn crashWithHotJournal(path: [:0]const u8) noreturn {
    var database: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(path.ptr, &database, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK)
        c._exit(11);
    const handle = database orelse c._exit(12);
    if (c.sqlite3_exec(
        handle,
        "PRAGMA locking_mode=EXCLUSIVE; PRAGMA journal_mode=DELETE; " ++
            "PRAGMA synchronous=FULL; BEGIN IMMEDIATE; UPDATE meta SET generation=1;",
        null,
        null,
        null,
    ) != c.SQLITE_OK) c._exit(13);
    if (c.sqlite3_db_cacheflush(handle) != c.SQLITE_OK) c._exit(14);
    c._exit(0);
}

fn createHotJournal(a: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const name = try std.fmt.allocPrintSentinel(a, "{s}/state.sqlite", .{path}, 0);
    defer a.free(name);
    const pid = c.fork();
    if (pid < 0) return error.StorageUnavailable;
    if (pid == 0) crashWithHotJournal(name);
    try expectChildExit(io, pid);
}

fn expectChildExit(io: std.Io, pid: c.pid_t) !void {
    var child: std.process.Child = .{
        .id = pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
    defer if (child.id) |pending| {
        _ = c.kill(pending, c.SIGKILL);
        const termination: ?std.process.Child.Term = child.wait(io) catch null;
        _ = termination;
    };
    const termination = try child.wait(io);
    try std.testing.expect(termination == .exited);
    try std.testing.expectEqual(0, termination.exited);
}

test "namespace read-only audit preserves a hot rollback journal for normal recovery" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/audit-journal", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    var live = true;
    defer if (live) owner.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    try owner.close();
    live = false;
    try createHotJournal(a, io, path);
    const before = try auditSnapshot(a, path);
    var handlers = try @import("registry.zig").Registry.init(a, &.{});
    defer handlers.deinit();
    try std.testing.expectError(
        error.RecoveryRequired,
        Namespace.audit(a, io, path, handlers, null),
    );
    try std.testing.expectEqualSlices(u8, &before, &try auditSnapshot(a, path));
    owner = try Namespace.open(a, io, path);
    live = true;
    try std.testing.expectEqual(0, owner.store.head.generation);
    try owner.close();
    live = false;
    _ = try Namespace.audit(a, io, path, handlers, null);
}

fn expectExclusiveDatabaseLock(io: std.Io, directory: c_int) !void {
    const child = c.fork();
    if (child < 0) return error.StorageUnavailable;
    if (child == 0) {
        const fd = c.openat(directory, "state.sqlite", c.O_RDONLY);
        if (fd < 0) c._exit(11);
        var lock = std.mem.zeroes(c.struct_flock);
        lock.l_type = c.F_RDLCK;
        lock.l_whence = c.SEEK_SET;
        const result = c.fcntl(fd, c.F_SETLK, &lock);
        if (result == 0) c._exit(12);
        switch (std.c.errno(result)) {
            .ACCES, .AGAIN => c._exit(0),
            else => c._exit(13),
        }
    }
    try expectChildExit(io, child);
}

test "namespace excludes a second owner and recovers the SQLite commit to seal gap" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/private state λ", .{buffer[0..length]});
    defer a.free(path);
    var first = try Namespace.open(a, io, path);
    var live = true;
    defer if (live) first.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectError(error.Busy, Namespace.open(a, io, path));
    try expectExclusiveDatabaseLock(io, first.directory);
    try first.store.begin();
    const ref = try first.store.putObject("acquired before disconnect");
    _ = try first.store.commit("acquire");
    {
        var statement = try first.database.prepare("SELECT 1", &.{});
        defer statement.deinit();
        try std.testing.expectError(error.Busy, first.close());
    }
    // Deliberately leave the old seal, as a kill between commit and rename does.
    try first.close();
    live = false;
    var recovered = try Namespace.open(a, io, path);
    defer recovered.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectEqual(1, recovered.store.head.generation);
    const bytes = try recovered.store.object(a, ref, 1024);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("acquired before disconnect", bytes);
    try recovered.store.begin();
    _ = try recovered.store.putObject("after recovery");
    try recovered.commit("after-recovery");
    try std.testing.expectEqual(2, recovered.store.head.generation);
}

test "busy close retains a failed seal through statement release" {
    try expectFailedClose(true);
}

test "a failed close releases ownership when no statement is live" {
    try expectFailedClose(false);
}

fn expectFailedClose(busy: bool) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/state", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    try owner.store.begin();
    try owner.stage("pending");
    try std.testing.expectEqual(0, c.linkat(owner.directory, "seal", owner.directory, "link", 0));
    if (busy) {
        var statement = try owner.database.prepare("SELECT 1", &.{});
        defer statement.deinit();
        try std.testing.expectError(error.Busy, owner.close());
        try std.testing.expect(owner.close_status == .owned);
        try std.testing.expect(owner.store.fenced);
        try std.testing.expectEqual(0, c.unlinkat(owner.directory, "link", 0));
        try std.testing.expectError(error.Busy, Namespace.open(a, io, path));
    }
    try std.testing.expectError(error.UnsafeStatePath, owner.close());
    try std.testing.expect(owner.close_status == .released);
    if (!busy) try temporary.dir.deleteFile(io, "state/link");
    var recovered = try Namespace.open(a, io, path);
    defer recovered.close() catch @panic("close");
    try std.testing.expectEqual(1, recovered.store.head.generation);
    try std.testing.expectError(error.UnsafeStatePath, owner.close());
}

test "busy close keeps the refusal buffer until the database closes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/state", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    try owner.refusals.entries.ensureUnusedCapacity(a, 1);
    const reserved = owner.refusals.entries.allocatedSlice();
    {
        var statement = try owner.database.prepare("SELECT 1", &.{});
        defer statement.deinit();
        try std.testing.expectError(error.Busy, owner.close());
        try std.testing.expectEqual(reserved.ptr, owner.refusals.entries.items.ptr);
        try std.testing.expectEqual(reserved.len, owner.refusals.entries.capacity);
        try std.testing.expectEqual(.row, try statement.step());
    }
    try owner.close();
    try std.testing.expect(owner.close_status == .released);
    var reopened = try Namespace.open(a, io, path);
    try reopened.close();
}

test "namespace refuses a database older than its published seal" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/state", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    var live = true;
    defer if (live) owner.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    const original = owner.store.head;
    try owner.store.begin();
    try owner.commit("one");
    // Inject a stale database generation without rolling back its external seal.
    owner.store.invalidateIntegrity();
    try owner.database.run("UPDATE meta SET generation=0,parent=?,head=? WHERE singleton=1", &.{ .{
        .blob = &original.parent,
    }, .{ .blob = &original.digest } });
    try owner.close();
    live = false;
    try std.testing.expectError(error.RollbackDetected, Namespace.open(a, io, path));
}

test "namespace rejects an ancestor another principal could replace" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    if (c.mkdirat(temporary.dir.handle, "shared", 0o700) != 0) return error.StorageUnavailable;
    if (c.fchmodat(temporary.dir.handle, "shared", 0o777, 0) != 0) return error.StorageUnavailable;
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/shared/state", .{buffer[0..length]});
    defer a.free(path);
    try std.testing.expectError(error.UnsafeStatePath, Namespace.open(a, io, path));
}

test "seal failure invalidates custody after SQL commit and recovery publishes the same head" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/seal-failure", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    var live = true;
    defer if (live) owner.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    const epoch = try owner.store.publicationEpoch();
    try owner.store.begin();
    const object = try owner.store.putObject("durable but not yet sealed");
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.linkat(owner.directory, "seal", owner.directory, "seal.link", 0),
    );
    try std.testing.expectError(error.UnsafeStatePath, owner.commit("seal-failure"));
    const committed = owner.store.head;
    try std.testing.expectEqual(@as(u64, 1), committed.generation);
    try std.testing.expectEqual(epoch + 1, owner.store.integrity_epoch);
    try std.testing.expect(owner.store.fenced and !owner.store.transaction);
    try std.testing.expectError(error.StorageUnavailable, owner.store.publicationEpoch());
    try std.testing.expectError(error.StorageUnavailable, owner.store.begin());
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.unlinkat(owner.directory, "seal.link", 0),
    );
    try owner.close();
    live = false;
    var recovered = try Namespace.open(a, io, path);
    defer recovered.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectEqualDeep(committed, recovered.store.head);
    _ = try recovered.store.publicationEpoch();
    const bytes = try recovered.store.object(a, object, null);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("durable but not yet sealed", bytes);
}

fn requireOrdering(
    trace: *const durability.Testing,
    cached: durability.Point,
    next: durability.Point,
) !void {
    const events = trace.events[0..trace.count];
    for (events, 0..) |event, index| {
        if (event.point != cached or event.action != .declared) continue;
        const sequence = events[index..];
        try std.testing.expect(sequence.len >= 4);
        const fallback: durability.Event = .{ .point = cached, .action = .cached };
        try std.testing.expectEqualDeep(fallback, sequence[1]);
        const witness: durability.Event = .{
            .point = .witness,
            .action = if (trace.always) .cached else .stable,
        };
        try std.testing.expectEqualDeep(witness, sequence[2]);
        for (sequence[3..]) |later| {
            if (later.action == .write) return std.testing.expectEqual(next, later.point);
        }
    }
    return error.MissingOrderingPoint;
}

fn checkCreationOrder(path: []const u8, everywhere: bool) !void {
    var trace: durability.Testing = .{
        .refuse = .initMany(&.{ .seal_entry, .ready }),
        .always = everywhere,
    };
    durability.Testing.active = &trace;
    defer durability.Testing.active = null;
    var owner = try Namespace.open(std.testing.allocator, std.testing.io, path);
    defer owner.close() catch |err| std.debug.panic("close: {s}", .{@errorName(err)});
    try std.testing.expect(owner.degradedDurability());
    if (everywhere) try requireOrdering(&trace, .sqlite, .seal);
    try requireOrdering(&trace, .seal_entry, .ready);
    try requireOrdering(&trace, .ready, .removal);
}

test "the ready write and creation unlink follow the seal entry and ready syncs" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(std.testing.io, &buffer);
    for ([_]bool{ false, true }) |everywhere| {
        const a = std.testing.allocator;
        const path = try std.fmt.allocPrint(a, "{s}/refusal-{}", .{
            buffer[0..length],
            everywhere,
        });
        defer a.free(path);
        try checkCreationOrder(path, everywhere);
    }
}

test "a known full-sync device with two refusals stops before the ready write" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(std.testing.io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/double-refusal", .{buffer[0..length]});
    defer a.free(path);
    var trace: durability.Testing = .{ .refuse = .initMany(&.{ .seal_entry, .witness }) };
    durability.Testing.active = &trace;
    defer durability.Testing.active = null;
    if (Namespace.open(a, std.testing.io, path)) |opened| {
        var owner = opened;
        try owner.close();
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.StorageUnavailable, err);
    try std.testing.expectEqual(@as(usize, 0), trace.refuse.count());
    for (trace.events[0..trace.count]) |event| {
        try std.testing.expect(event.point != .ready or event.action != .write);
    }
}

test "a degraded namespace drains a refused SQLite sync before writing the seal" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(std.testing.io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/degraded-wal", .{buffer[0..length]});
    defer a.free(path);
    var trace: durability.Testing = .{ .refuse = .initMany(&.{.probe}) };
    durability.Testing.active = &trace;
    defer durability.Testing.active = null;
    var owner = try Namespace.open(a, std.testing.io, path);
    defer owner.close() catch |err| std.debug.panic("close: {s}", .{@errorName(err)});
    try std.testing.expect(owner.degradedDurability());
    try owner.store.begin();
    _ = try owner.store.putObject("degraded WAL");
    trace.count = 0;
    trace.refuse.insert(.sqlite);
    try owner.commit("refused");
    try requireOrdering(&trace, .sqlite, .seal);
}

test "a refused full sync fails the WAL commit before its seal can lead its head" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/refused-full-sync", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    var live = true;
    defer if (live) owner.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    try std.testing.expect(!owner.degradedDurability());
    try owner.store.begin();
    _ = try owner.store.putObject("sealed before the refusal");
    try owner.commit("before-refusal");
    const sealed = owner.store.head;
    try owner.store.begin();
    _ = try owner.store.putObject("refused full sync");
    sqlite.Database.testing.refused_full_syncs = 1;
    defer sqlite.Database.testing.refused_full_syncs = 0;
    try std.testing.expectError(error.StorageUnavailable, owner.commit("refused"));
    try std.testing.expectEqual(@as(u32, 0), sqlite.Database.testing.refused_full_syncs);
    try std.testing.expect(owner.degradedDurability());
    try std.testing.expect(owner.store.fenced);
    const seal = try openFile(owner.directory, "seal", c.O_RDONLY);
    defer _ = c.close(seal);
    const current = try Namespace.readSlot(seal, sealed.generation % 2);
    try std.testing.expectEqualDeep(sealed, current.?);
    if (try Namespace.readSlot(seal, (sealed.generation + 1) % 2)) |other|
        try std.testing.expect(other.generation < sealed.generation);
    try owner.close();
    live = false;
    var recovered = try Namespace.open(a, io, path);
    defer recovered.close() catch |err| {
        std.debug.panic("test namespace cleanup failed: {s}", .{@errorName(err)});
    };
    try std.testing.expect(recovered.store.head.generation >= sealed.generation);
}

test "staged transitions recover their sealed prefix on a fencing failure" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var bytes: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &bytes);
    const path = try std.fmt.allocPrint(a, "{s}/batch", .{bytes[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    const base = owner.store.head;
    try owner.store.begin();
    const kept = try owner.store.putObject("sealed predecessor");
    try owner.stage("first");
    try std.testing.expectEqual(base, owner.store.head);
    try std.testing.expectError(error.InvalidState, owner.store.publicationEpoch());
    try owner.store.begin();
    const rejected = try owner.store.putObject("ordinary rejection");
    try std.testing.expectError(error.Constraint, owner.database.exec(
        "INSERT INTO objects(digest,body) VALUES(zeroblob(1),x'42')",
    ));
    owner.store.rollback();
    try std.testing.expect(!owner.store.fenced);
    try owner.store.begin();
    const failed = try owner.store.putObject("fencing failure");
    owner.fence();
    try std.testing.expectError(error.StorageUnavailable, owner.barrier());
    try owner.close();
    var recovered = try Namespace.open(a, io, path);
    defer recovered.close() catch @panic("close");
    try std.testing.expectEqual(base.generation + 1, recovered.store.head.generation);
    try std.testing.expectEqual(base.digest, recovered.store.head.parent);
    const actual = try recovered.store.object(a, kept, null);
    defer a.free(actual);
    try std.testing.expectEqualStrings("sealed predecessor", actual);
    try std.testing.expectError(error.MissingArtifact, recovered.store.object(a, rejected, null));
    try std.testing.expectError(error.MissingArtifact, recovered.store.object(a, failed, null));
}

test "discarded SQLite transactions cannot return a staged acknowledgement" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var bytes: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &bytes);
    const path = try std.fmt.allocPrint(a, "{s}/lost", .{bytes[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    const base = owner.store.head;
    try owner.store.begin();
    const lost = try owner.store.putObject("discarded batch");
    try owner.stage("first");
    try owner.store.begin();
    try std.testing.expectError(error.Constraint, owner.database.exec(
        "INSERT OR ROLLBACK INTO objects(digest,body) VALUES(zeroblob(1),x'42')",
    ));
    owner.fence();
    try std.testing.expectError(error.StorageUnavailable, owner.barrier());
    try owner.close();
    var recovered = try Namespace.open(a, io, path);
    defer recovered.close() catch @panic("close");
    try std.testing.expectEqual(base, recovered.store.head);
    try std.testing.expectError(error.MissingArtifact, recovered.store.object(a, lost, null));
}

test "audit of a checkpointed WAL database leaves the sidecar absent" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/%checkpoint?#", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    try owner.store.begin();
    try owner.commit("before-checkpoint");
    try owner.database.exec("PRAGMA wal_checkpoint(TRUNCATE);");
    try owner.close();
    const dir = try openDirectory(a, path, false, true);
    defer _ = c.close(dir);
    const wal = try openFile(dir, "state.sqlite-wal", c.O_RDONLY);
    defer _ = c.close(wal);
    try std.testing.expectEqual(0, (try regular(wal)).st_size);
    try std.testing.expectEqual(0, c.unlinkat(dir, "state.sqlite-wal", 0));
    var handlers = try @import("registry.zig").Registry.init(a, &.{});
    defer handlers.deinit();
    const before = try auditSnapshot(a, path);
    _ = try Namespace.audit(a, io, path, handlers, null);
    try std.testing.expectEqualSlices(u8, &before, &try auditSnapshot(a, path));
    try std.testing.expect(!try exists(dir, "state.sqlite-shm"));
}

test "a torn new seal slot recovers only through the surviving parent" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/torn", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    try owner.store.begin();
    try owner.commit("first");
    const head = owner.store.head;
    const seal_fd = try openFile(owner.directory, "seal", c.O_RDWR);
    defer _ = c.close(seal_fd);
    try writeAt(seal_fd, &@as([32]u8, @splat(0)), Namespace.slot_stride + 80);
    try owner.close();
    owner = try Namespace.open(a, io, path);
    try std.testing.expectEqualDeep(head, owner.store.head);
    try std.testing.expect(!try Namespace.sealNeedsRecovery(owner.directory, owner.store.head));
    try owner.close();
    try writeAt(seal_fd, "torn", Namespace.slot_stride);
    try writeAt(seal_fd, "torn", 0);
    try std.testing.expectError(error.CorruptState, Namespace.open(a, io, path));
}

test "bootstrap recovers unacknowledged creation and preserves an acknowledged identity" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/partial", .{buffer[0..length]});
    defer a.free(path);
    const dir = try openDirectory(a, path, true, true);
    defer _ = c.close(dir);
    _ = c.close(try openFile(dir, creation_marker, c.O_WRONLY | c.O_CREAT | c.O_EXCL));
    var owner = try Namespace.open(a, io, path);
    const identity = owner.identity;
    try owner.store.begin();
    try owner.commit("acknowledged");
    const head = owner.store.head;
    try owner.close();
    _ = c.close(try openFile(dir, creation_marker, c.O_WRONLY | c.O_CREAT | c.O_EXCL));
    owner = try Namespace.open(a, io, path);
    try std.testing.expectEqual(identity, owner.identity);
    try std.testing.expectEqualDeep(head, owner.store.head);
    try std.testing.expect(!try exists(dir, creation_marker));
    try owner.close();
}

test "close seals pending transitions and a failed commit cannot publish them" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var bytes: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &bytes);
    const path = try std.fmt.allocPrint(a, "{s}/flush", .{bytes[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    try owner.store.begin();
    const kept = try owner.store.putObject("close barrier");
    try owner.stage("capture");
    try owner.store.begin();
    try owner.stage("interpretation");
    try owner.close();

    owner = try Namespace.open(a, io, path);
    const base = owner.store.head;
    try std.testing.expectEqual(1, base.generation);
    try owner.store.begin();
    const lost = try owner.store.putObject("failed commit");
    try owner.stage("quantum");
    try owner.store.begin();
    try owner.database.exec("PRAGMA defer_foreign_keys=ON;");
    try owner.database.exec("INSERT INTO local_admissions(task) VALUES(zeroblob(16));");
    try std.testing.expectError(error.Constraint, owner.commit("dispatch"));
    try std.testing.expect(owner.store.fenced);
    try owner.close();

    owner = try Namespace.open(a, io, path);
    defer owner.close() catch @panic("close");
    try std.testing.expectEqual(base, owner.store.head);
    try std.testing.expectError(error.MissingArtifact, owner.store.object(a, lost, null));
    const actual = try owner.store.object(a, kept, null);
    defer a.free(actual);
    try std.testing.expectEqualStrings("close barrier", actual);
}

test "retrying state creation still stabilizes an existing directory entry" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const a = std.testing.allocator;
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(std.testing.io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/state", .{buffer[0..length]});
    defer a.free(path);
    try std.testing.expectEqual(0, c.mkdirat(temporary.dir.handle, "state", 0o700));
    var trace: durability.Testing = .{};
    durability.Testing.active = &trace;
    defer durability.Testing.active = null;
    const fd = try openDirectory(a, path, true, true);
    defer _ = c.close(fd);
    try std.testing.expect(trace.count > 0);
    try std.testing.expectEqual(.opening, trace.events[0].point);
}

test "directory refusal drains on the same device through the namespace lock" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/same-device", .{buffer[0..length]});
    defer a.free(path);
    var owner = try Namespace.open(a, io, path);
    defer owner.close() catch @panic("test namespace close");
    const directory = temporary.dir.handle;
    var trace: durability.Testing = .{ .unsupported = try durability.identify(directory) };
    durability.Testing.active = &trace;
    defer durability.Testing.active = null;
    try owner.persist(directory);
    try std.testing.expect(owner.degradedDurability());
    try std.testing.expectEqual(3, trace.count);
    try std.testing.expectEqual(.witness, trace.events[2].point);
    try std.testing.expectEqual(.stable, trace.events[2].action);
}
