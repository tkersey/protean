//! Private storage primitive for the standalone task owner. SQL is authored
//! here/in the store, never accepted from client or model data.
const std = @import("std");
const durability = @import("durability.zig");
const c = @import("native_c");
var in_use: std.atomic.Value(bool) = .init(false);
pub const Error = error{
    StorageUnavailable,
    CorruptState,
    Capacity,
    Constraint,
    AlreadyOpen,
    Closed,
    Busy,
    RecoveryRequired,
} || std.mem.Allocator.Error;

fn result(code: c_int) Error!void {
    if (code == c.SQLITE_CONSTRAINT_COMMITHOOK) return error.StorageUnavailable;
    return switch (code & 0xff) {
        c.SQLITE_OK => {},
        c.SQLITE_NOMEM, c.SQLITE_TOOBIG, c.SQLITE_FULL => error.Capacity,
        c.SQLITE_CORRUPT, c.SQLITE_NOTADB => error.CorruptState,
        c.SQLITE_CONSTRAINT => error.Constraint,
        c.SQLITE_BUSY, c.SQLITE_LOCKED => error.Busy,
        c.SQLITE_READONLY => if (code == c.SQLITE_READONLY_ROLLBACK)
            error.RecoveryRequired
        else
            error.StorageUnavailable,
        else => error.StorageUnavailable,
    };
}

pub const Param = union(enum) { text: []const u8, blob: []const u8, integer: i64, null };

const Step = enum { row, done };
const RowError = Error || error{RowTooLarge};

fn rowResult(code: c_int) RowError!void {
    if (code & 0xff == c.SQLITE_TOOBIG) return error.RowTooLarge;
    return result(code);
}

fn storageError(err: RowError) Error {
    return switch (err) {
        error.RowTooLarge => error.Capacity,
        else => |remaining| remaining,
    };
}

const Storage = struct {
    allocator: std.mem.Allocator,
    handle: ?*c.sqlite3,
    released: bool = false,
    statements: std.StringHashMapUnmanaged(?*c.sqlite3_stmt) = .empty,
    leases: usize = 0,
    device: durability.Device = .{},
    fenced: bool = false,

    fn lock(self: *Storage) ?*c.sqlite3_mutex {
        const mutex = c.sqlite3_db_mutex(self.handle.?);
        c.sqlite3_mutex_enter(mutex);
        return mutex;
    }

    fn step(self: *Storage, statement: *c.sqlite3_stmt) Error!Step {
        return self.stepRow(statement) catch |err| return storageError(err);
    }

    fn stepRow(self: *Storage, statement: *c.sqlite3_stmt) RowError!Step {
        const mutex = self.lock();
        defer c.sqlite3_mutex_leave(mutex);
        if (self.fenced and c.sqlite3_stmt_readonly(statement) == 0)
            return error.StorageUnavailable;
        const code = c.sqlite3_step(statement);
        switch (code) {
            c.SQLITE_ROW => return .row,
            c.SQLITE_DONE => return .done,
            else => {
                try rowResult(code);
                return error.StorageUnavailable;
            },
        }
    }

    fn clearStatements(self: *Storage) void {
        var values = self.statements.valueIterator();
        while (values.next()) |value| if (value.*) |stmt| {
            _ = c.sqlite3_finalize(stmt);
        };
        self.statements.deinit(self.allocator);
        self.statements = .empty;
    }
};

pub const Database = opaque {
    fn owner(self: *Database) *Storage {
        return @ptrCast(@alignCast(self));
    }
    fn handle(self: *Database) Error!*c.sqlite3 {
        return self.owner().handle orelse error.Closed;
    }

    /// One connection per native process, using SQLite's system allocator. The caller
    /// must acquire the namespace's OS lock before opening its database.
    pub fn open(a: std.mem.Allocator, path: []const u8, create: bool) Error!*Database {
        return openFlags(a, path, c.SQLITE_OPEN_READWRITE | (if (create) @as(
            c_int,
            c.SQLITE_OPEN_CREATE,
        ) else 0), null);
    }

    pub const Fallback = struct { directory: c_int, witness: c_int };
    pub fn openChecked(
        a: std.mem.Allocator,
        path: []const u8,
        fallback: ?Fallback,
        witnessed_device: durability.Device,
    ) Error!*Database {
        if (@import("builtin").os.tag != .macos) return open(a, path, false);
        return openFlags(a, path, c.SQLITE_OPEN_READWRITE, .{
            .fallback = fallback,
            .device = witnessed_device,
        });
    }

    pub const testing = if (@import("builtin").is_test) struct {
        pub var refused_full_syncs: u32 = 0;
    } else struct {};

    fn fullSync(fd: c_int, _: c_int, context: ?*anyopaque) callconv(.c) c_int {
        var refused = false;
        if (@import("builtin").is_test and testing.refused_full_syncs > 0) {
            testing.refused_full_syncs -= 1;
            refused = true;
        }
        const status = c.protean_native_full_sync(fd, @intFromBool(refused));
        const ordered: *durability.Device = @ptrCast(@alignCast(context.?));
        if (status == 1) ordered.degraded = true;
        return status;
    }

    const Checked = struct { fallback: ?Fallback, device: durability.Device };

    pub fn device(self: *Database) *durability.Device {
        return &self.owner().device;
    }

    pub fn fence(self: *Database) void {
        const storage = self.owner();
        const db = storage.handle orelse return;
        const mutex = storage.lock();
        defer c.sqlite3_mutex_leave(mutex);
        if (storage.fenced) return;
        _ = c.sqlite3_commit_hook(db, vetoCommit, null);
        const status = c.sqlite3_set_authorizer(db, authorize, null);
        std.debug.assert(status == c.SQLITE_OK);
        storage.fenced = true;
    }

    fn vetoCommit(_: ?*anyopaque) callconv(.c) c_int {
        return 1;
    }

    fn authorize(
        _: ?*anyopaque,
        action: c_int,
        operation: [*c]const u8,
        _: [*c]const u8,
        _: [*c]const u8,
        _: [*c]const u8,
    ) callconv(.c) c_int {
        if (action == c.SQLITE_TRANSACTION or action == c.SQLITE_SAVEPOINT) {
            const op = std.mem.span(operation);
            if (std.mem.eql(u8, op, "COMMIT") or std.mem.eql(u8, op, "RELEASE"))
                return c.SQLITE_DENY;
        }
        return c.SQLITE_OK;
    }

    fn degradedSync(fd: c_int, witness: c_int, context: ?*anyopaque) callconv(.c) c_int {
        const ordered: *durability.Device = @ptrCast(@alignCast(context.?));
        ordered.stabilize(fd, witness, .sqlite) catch return -1;
        return 0;
    }

    pub fn openCheckpointed(a: std.mem.Allocator, path: []const u8) Error!*Database {
        const hex = "0123456789abcdef";
        var uri: std.ArrayList(u8) = .empty;
        defer uri.deinit(a);
        try uri.appendSlice(a, "file:");
        for (path) |byte| {
            if (byte == 0) return error.StorageUnavailable;
            if (byte == '/') {
                try uri.append(a, '/');
            } else try uri.appendSlice(a, &.{ '%', hex[byte >> 4], hex[byte & 15] });
        }
        try uri.appendSlice(a, "?immutable=1");
        return openFlags(a, uri.items, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_URI, null);
    }

    pub fn configureNamespace(self: *Database, audit: bool) Error!void {
        if (@import("builtin").os.tag == .macos) {
            try self.exec("PRAGMA fullfsync=ON; PRAGMA checkpoint_fullfsync=ON;");
        }
        try self.expectMode("PRAGMA locking_mode=EXCLUSIVE", "exclusive");
        var enabled: c_int = 0;
        try result(c.sqlite3_db_config(
            try self.handle(),
            c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE,
            @as(c_int, 1),
            &enabled,
        ));
        if (enabled != 1) return error.StorageUnavailable;
        if (audit) try self.exec("PRAGMA query_only=ON;");
        try self.exec("PRAGMA synchronous=FULL;");
    }

    pub fn checkpoint(self: *Database) Error!void {
        const db = try self.handle();
        const mutex = self.owner().lock();
        defer c.sqlite3_mutex_leave(mutex);
        if (self.owner().fenced) return error.StorageUnavailable;
        var frames: c_int = -1;
        var copied: c_int = -1;
        try result(c.sqlite3_wal_checkpoint_v2(
            db,
            "main",
            c.SQLITE_CHECKPOINT_TRUNCATE,
            &frames,
            &copied,
        ));
        if (frames != 0 or copied != 0) return error.StorageUnavailable;
    }

    pub fn expectMode(
        self: *Database,
        comptime pragma: [:0]const u8,
        mode: []const u8,
    ) Error!void {
        var result_row = try self.prepare(pragma, &.{});
        defer result_row.deinit();
        if (try result_row.step() != .row or
            !std.mem.eql(u8, mode, try result_row.bytes(0)) or
            try result_row.step() != .done) return error.StorageUnavailable;
    }

    fn openFlags(
        a: std.mem.Allocator,
        path: []const u8,
        mode: c_int,
        checked: ?Checked,
    ) Error!*Database {
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.StorageUnavailable;
        if (in_use.cmpxchgStrong(
            false,
            true,
            .acquire,
            .monotonic,
        ) != null) return error.AlreadyOpen;
        errdefer in_use.store(false, .release);
        const storage = try a.create(Storage);
        errdefer a.destroy(storage);
        errdefer _ = c.sqlite3_shutdown();
        try result(c.sqlite3_initialize());
        if (c.sqlite3_libversion_number() != 3053004) return error.StorageUnavailable;
        if (@import("builtin").os.tag == .macos and checked != null)
            try result(c.protean_checked_vfs_register());
        const vfs: ?[*:0]const u8 = if (checked != null) c.PROTEAN_CHECKED_VFS else null;
        const name = try a.dupeSentinel(u8, path, 0);
        defer a.free(name);
        var db: ?*c.sqlite3 = null;
        const flags: c_int = mode | c.SQLITE_OPEN_FULLMUTEX;
        const opened = c.sqlite3_open_v2(name.ptr, &db, flags, vfs);
        errdefer if (db) |ptr| {
            _ = c.sqlite3_close(ptr);
        };
        try result(opened);
        const ptr = db orelse return error.StorageUnavailable;
        storage.* = .{ .allocator = a, .handle = ptr };
        if (@import("builtin").os.tag == .macos) if (checked) |selection| {
            storage.device = selection.device;
            const bound = selection.fallback orelse Fallback{ .directory = -1, .witness = -1 };
            try result(c.protean_checked_vfs_bind(
                ptr,
                bound.directory,
                bound.witness,
                if (selection.fallback != null) degradedSync else fullSync,
                &storage.device,
            ));
        };
        _ = c.sqlite3_extended_result_codes(ptr, 1);
        // Namespace authority excludes attaching other databases. Size and
        // allocation failures otherwise come from the actual SQLite/OS limits.
        _ = c.sqlite3_limit(ptr, c.SQLITE_LIMIT_ATTACHED, 0);
        return @ptrCast(storage);
    }

    pub fn close(self: *Database) Error!void {
        const storage = self.owner();
        const db = try self.handle();
        {
            const mutex = storage.lock();
            defer c.sqlite3_mutex_leave(mutex);
            if (storage.leases != 0) return error.Busy;
            storage.clearStatements();
        }
        // Reject live statements instead of deferring destruction past ownership.
        try result(c.sqlite3_close(db));
        storage.handle = null;
        try result(c.sqlite3_shutdown());
        storage.released = true;
        in_use.store(false, .release);
    }
    pub fn destroy(self: *Database) Error!void {
        const storage = self.owner();
        if (storage.handle != null or !storage.released) return error.Busy;
        storage.allocator.destroy(storage);
    }
    /// Query the linked SQLite library; this is not an application size policy.
    pub fn blobLimit(self: *Database) Error!usize {
        return @intCast(c.sqlite3_limit(try self.handle(), c.SQLITE_LIMIT_LENGTH, -1));
    }
    pub fn limitLength(self: *Database, bytes: u31) Error!void {
        _ = c.sqlite3_limit(try self.handle(), c.SQLITE_LIMIT_LENGTH, bytes);
    }
    pub fn changes(self: *Database) Error!u64 {
        return @intCast(c.sqlite3_changes64(try self.handle()));
    }

    pub fn inTransaction(self: *Database) bool {
        const db = self.owner().handle orelse return false;
        return c.sqlite3_get_autocommit(db) == 0;
    }

    pub fn openBlob(
        self: *Database,
        comptime table: [:0]const u8,
        comptime column: [:0]const u8,
        row: i64,
        writable: bool,
    ) Error!Blob {
        const db = try self.handle();
        const mutex = self.owner().lock();
        defer c.sqlite3_mutex_leave(mutex);
        if (writable and self.owner().fenced) return error.StorageUnavailable;
        var blob: ?*c.sqlite3_blob = null;
        try result(
            c.sqlite3_blob_open(
                db,
                "main",
                table.ptr,
                column.ptr,
                row,
                @intFromBool(writable),
                &blob,
            ),
        );
        return .{
            .handle = blob orelse return error.StorageUnavailable,
            .owner = self.owner(),
        };
    }

    /// Only static owner SQL enters sqlite3_exec. Values use bound parameters.
    pub fn exec(self: *Database, comptime sql: [:0]const u8) Error!void {
        if (comptime std.mem.indexOfScalar(u8, std.mem.trimEnd(u8, sql, "; \t\r\n"), ';') == null) {
            if (sql.len == 0) return;
            var statement = try self.prepare(sql, &.{});
            defer statement.deinit();
            while (try statement.step() == .row) {}
            return;
        }
        const db = try self.handle();
        const storage = self.owner();
        const mutex = storage.lock();
        defer c.sqlite3_mutex_leave(mutex);
        if (!storage.fenced) return result(c.sqlite3_exec(db, sql.ptr, null, null, null));
        var tail: [*c]const u8 = sql.ptr;
        while (tail[0] != 0) {
            var statement: ?*c.sqlite3_stmt = null;
            try result(c.sqlite3_prepare_v3(db, tail, -1, 0, &statement, &tail));
            const stmt = statement orelse continue;
            defer _ = c.sqlite3_finalize(stmt);
            while (try storage.step(stmt) == .row) {}
        }
    }
    pub fn prepare(
        self: *Database,
        comptime sql: [:0]const u8,
        params: []const Param,
    ) Error!Statement {
        var statement = try self.lease(sql);
        errdefer statement.deinit();
        bindParams(statement.handle, params) catch |err| return storageError(err);
        return statement;
    }

    fn lease(self: *Database, comptime sql: [:0]const u8) Error!Statement {
        const db = try self.handle();
        const mutex = self.owner().lock();
        defer c.sqlite3_mutex_leave(mutex);
        const owner_storage = self.owner();
        const slot = try owner_storage.statements.getOrPut(owner_storage.allocator, sql);
        if (!slot.found_existing) slot.value_ptr.* = null;
        const stmt = slot.value_ptr.* orelse try compile(db, sql);
        slot.value_ptr.* = null;
        owner_storage.leases += 1;
        return .{
            .handle = stmt,
            .owner = owner_storage,
            .sql = sql,
        };
    }

    fn compile(db: *c.sqlite3, comptime sql: [:0]const u8) Error!*c.sqlite3_stmt {
        var statement: ?*c.sqlite3_stmt = null;
        try result(
            c.sqlite3_prepare_v3(
                db,
                sql.ptr,
                @intCast(sql.len),
                c.SQLITE_PREPARE_PERSISTENT,
                &statement,
                null,
            ),
        );
        return statement orelse error.StorageUnavailable;
    }

    pub fn run(self: *Database, comptime sql: [:0]const u8, params: []const Param) Error!void {
        self.runRow(sql, params) catch |err| return storageError(err);
    }

    pub fn runRow(
        self: *Database,
        comptime sql: [:0]const u8,
        params: []const Param,
    ) RowError!void {
        var statement = try self.lease(sql);
        defer statement.deinit();
        try bindParams(statement.handle, params);
        if (try statement.owner.stepRow(statement.handle) != .done) return error.StorageUnavailable;
    }
};

fn bindParams(stmt: *c.sqlite3_stmt, params: []const Param) RowError!void {
    if (c.sqlite3_bind_parameter_count(stmt) != @as(c_int, @intCast(params.len)))
        return error.StorageUnavailable;
    for (params, 1..) |param, i| {
        const index: c_int = @intCast(i);
        try rowResult(switch (param) {
            .text => |bytes| c.sqlite3_bind_text64(
                stmt,
                index,
                if (bytes.len == 0) "" else bytes.ptr,
                bytes.len,
                c.SQLITE_STATIC,
                c.SQLITE_UTF8,
            ),
            .blob => |bytes| if (bytes.len == 0) c.sqlite3_bind_zeroblob64(
                stmt,
                index,
                0,
            ) else c.sqlite3_bind_blob64(
                stmt,
                index,
                bytes.ptr,
                bytes.len,
                c.SQLITE_STATIC,
            ),
            .integer => |value| c.sqlite3_bind_int64(stmt, index, value),
            .null => c.sqlite3_bind_null(stmt, index),
        });
    }
}

/// Incremental I/O avoids materializing a second complete payload in SQLite.
pub const Blob = struct {
    handle: *c.sqlite3_blob,
    owner: *Storage,

    pub fn close(self: *Blob) Error!void {
        const code = c.sqlite3_blob_close(self.handle);
        self.* = undefined;
        try result(code);
    }
    pub fn length(self: Blob) usize {
        return @intCast(c.sqlite3_blob_bytes(self.handle));
    }
    pub fn read(self: Blob, bytes: []u8, offset: usize) Error!void {
        if (offset > self.length() or bytes.len > self.length() - offset) return error.CorruptState;
        if (bytes.len != 0) try result(
            c.sqlite3_blob_read(self.handle, bytes.ptr, @intCast(bytes.len), @intCast(offset)),
        );
    }
    pub fn write(self: Blob, bytes: []const u8, offset: usize) Error!void {
        const mutex = self.owner.lock();
        defer c.sqlite3_mutex_leave(mutex);
        if (self.owner.fenced) return error.StorageUnavailable;
        if (offset > self.length() or bytes.len > self.length() - offset) return error.CorruptState;
        if (bytes.len != 0) try result(
            c.sqlite3_blob_write(self.handle, bytes.ptr, @intCast(bytes.len), @intCast(offset)),
        );
    }
};

/// Parameters and returned column slices are borrowed until finalization or the
/// next step. The Store consumes/copies them synchronously under its owner.
pub const Statement = struct {
    handle: *c.sqlite3_stmt,
    owner: *Storage,
    sql: []const u8,

    pub fn deinit(self: *Statement) void {
        const mutex = self.owner.lock();
        defer c.sqlite3_mutex_leave(mutex);
        const slot = self.owner.statements.getPtr(self.sql).?;
        if (slot.* == null) {
            _ = c.sqlite3_reset(self.handle);
            _ = c.sqlite3_clear_bindings(self.handle);
            slot.* = self.handle;
        } else {
            _ = c.sqlite3_finalize(self.handle);
        }
        self.owner.leases -= 1;
        self.* = undefined;
    }
    pub fn step(self: *Statement) Error!Step {
        return self.owner.step(self.handle);
    }
    pub fn integer(self: Statement, index: c_int) Error!i64 {
        if (c.sqlite3_column_type(
            self.handle,
            index,
        ) != c.SQLITE_INTEGER) return error.CorruptState;
        return c.sqlite3_column_int64(self.handle, index);
    }
    pub fn bytes(self: Statement, index: c_int) Error![]const u8 {
        const kind = c.sqlite3_column_type(self.handle, index);
        if (kind != c.SQLITE_BLOB and kind != c.SQLITE_TEXT) return error.CorruptState;
        const length = c.sqlite3_column_bytes(self.handle, index);
        if (length < 0) return error.CorruptState;
        if (length == 0) return &.{};
        const ptr = c.sqlite3_column_blob(self.handle, index) orelse return error.CorruptState;
        return @as([*]const u8, @ptrCast(ptr))[0..@intCast(length)];
    }
    pub fn isNull(self: Statement, index: c_int) bool {
        return c.sqlite3_column_type(self.handle, index) == c.SQLITE_NULL;
    }
};

test "cached statements have independent leases and preserve busy close" {
    const db = try Database.open(std.testing.allocator, ":memory:", true);
    defer db.destroy() catch @panic("test database still open");
    defer db.close() catch @panic("test statements still live");
    const query = "SELECT ?";
    const retained = blk: {
        var first = try db.prepare(query, &.{.{ .text = "first" }});
        defer first.deinit();
        try std.testing.expectError(error.Busy, db.close());
        var second = try db.prepare(query, &.{.{ .text = "second" }});
        defer second.deinit();
        try std.testing.expect(first.handle != second.handle);
        try std.testing.expectEqual(.row, try second.step());
        try std.testing.expectEqual(.row, try first.step());
        try std.testing.expectEqualStrings("first", try first.bytes(0));
        try std.testing.expectEqualStrings("second", try second.bytes(0));
        break :blk second.handle;
    };
    try std.testing.expectError(error.StorageUnavailable, db.prepare(query, &.{}));
    var reused = try db.prepare(query, &.{.null});
    defer reused.deinit();
    try std.testing.expectEqual(retained, reused.handle);
    try std.testing.expectEqual(.row, try reused.step());
    try std.testing.expect(reused.isNull(0));
}

const FenceFixture = struct {
    const update = "UPDATE payload SET content=x'62' RETURNING content";
    const select = "SELECT content FROM payload";

    fn open() !*Database {
        const db = try Database.open(std.testing.allocator, ":memory:", true);
        errdefer close(db);
        try db.exec("CREATE TABLE payload(content BLOB); INSERT INTO payload VALUES(x'61');");
        return db;
    }

    fn close(db: *Database) void {
        db.close() catch @panic("test database busy");
        db.destroy() catch @panic("test database still open");
    }

    fn check(db: *Database, expected: []const u8) !void {
        var query = try db.prepare(select, &.{});
        defer query.deinit();
        try std.testing.expectEqual(.row, try query.step());
        try std.testing.expectEqualStrings(expected, try query.bytes(0));
        try std.testing.expectEqual(.done, try query.step());
    }
};

test "fence lifecycle rejects transaction control compiled before or after the fence" {
    inline for (.{
        "/* leading */ cOmMiT TRANSACTION;",
        "-- leading\nEND;",
        "\x0cRELEASE SAVEPOINT edits;",
    }) |sql| {
        const db = try FenceFixture.open();
        defer FenceFixture.close(db);
        var issued = try db.prepare(sql, &.{});
        defer issued.deinit();
        try db.exec("SAVEPOINT edits;");
        try db.exec("UPDATE payload SET content=x'62';");
        db.fence();
        try std.testing.expectError(error.StorageUnavailable, issued.step());
        try std.testing.expectError(error.StorageUnavailable, db.exec(sql));
        try std.testing.expect(db.inTransaction());
        try FenceFixture.check(db, "b");
        try db.exec("/* undo */ ROLLBACK TO edits;");
        try FenceFixture.check(db, "a");
        try db.exec("ROLLBACK;");
        try std.testing.expect(!db.inTransaction());
    }
}

test "fence lifecycle vetoes implicit commits when a returning statement is released" {
    for ([_]bool{ false, true }) |fence| {
        for ([_]bool{ false, true }) |occupied| {
            const db = try FenceFixture.open();
            defer FenceFixture.close(db);
            {
                var issued = try db.prepare(FenceFixture.update, &.{});
                defer issued.deinit();
                if (occupied) {
                    var other = try db.prepare(FenceFixture.update, &.{});
                    other.deinit();
                }
                try std.testing.expectEqual(.row, try issued.step());
                if (fence) db.fence();
            }
            try FenceFixture.check(db, if (fence) "a" else "b");
        }
    }
}

test "fence lifecycle keeps issued blob reads and stops further writes" {
    const db = try FenceFixture.open();
    defer FenceFixture.close(db);
    try db.exec("BEGIN IMMEDIATE;");
    {
        var blob = try db.openBlob("payload", "content", 1, true);
        defer blob.close() catch @panic("test blob close");
        try blob.write("b", 0);
        db.fence();
        var bytes: [1]u8 = undefined;
        try blob.read(&bytes, 0);
        try std.testing.expectEqualStrings("b", &bytes);
        try std.testing.expectError(error.StorageUnavailable, blob.write("c", 0));
    }
    try db.exec("ROLLBACK;");
    try FenceFixture.check(db, "a");
}

test "fence lifecycle vetoes an implicit commit at blob close" {
    for ([_]bool{ false, true }) |fence| {
        const db = try FenceFixture.open();
        defer FenceFixture.close(db);
        var blob = try db.openBlob("payload", "content", 1, true);
        try blob.write("b", 0);
        if (fence) db.fence();
        const closed = blob.close();
        try FenceFixture.check(db, if (fence) "a" else "b");
        if (fence) try std.testing.expectError(error.StorageUnavailable, closed) else try closed;
    }
}

test "fence lifecycle allows read batches and rollback while denying fresh writes" {
    const db = try FenceFixture.open();
    defer FenceFixture.close(db);
    try db.exec("BEGIN; UPDATE payload SET content=x'62';");
    {
        var read = try db.prepare("SELECT content FROM payload UNION ALL SELECT x'63'", &.{});
        defer read.deinit();
        try std.testing.expectEqual(.row, try read.step());
        db.fence();
        try std.testing.expectEqual(.row, try read.step());
        try std.testing.expectEqualStrings("c", try read.bytes(0));
        try std.testing.expectEqual(.done, try read.step());
    }
    try std.testing.expectError(error.StorageUnavailable, db.exec("SELECT 1; /* x */ END;"));
    try std.testing.expect(db.inTransaction());
    try db.exec("SELECT 1; /* x */ ROLLBACK; SELECT 2;");
    try std.testing.expect(!db.inTransaction());
    try std.testing.expectError(
        error.StorageUnavailable,
        db.exec("SELECT 1; DELETE FROM payload;"),
    );
    try std.testing.expectError(
        error.StorageUnavailable,
        db.openBlob("payload", "content", 1, true),
    );
    try std.testing.expectError(error.StorageUnavailable, db.checkpoint());
    try FenceFixture.check(db, "a");
}
