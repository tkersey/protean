//! Shared manifest construction for native test fixtures.
const std = @import("std");

pub const QueryWork = struct {
    prefix: []const u8,
    steps: u64 = 0,
    queries: u32 = 0,
    database: ?*anyopaque = null,

    extern "c" fn sqlite3_db_handle(?*anyopaque) ?*anyopaque;
    extern "c" fn sqlite3_sql(?*anyopaque) ?[*:0]const u8;
    extern "c" fn sqlite3_stmt_status(?*anyopaque, c_int, c_int) c_int;
    extern "c" fn sqlite3_next_stmt(?*anyopaque, ?*anyopaque) ?*anyopaque;
    extern "c" fn sqlite3_trace_v2(
        ?*anyopaque,
        c_uint,
        ?*const fn (c_uint, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
        ?*anyopaque,
    ) c_int;

    pub fn start(self: *@This(), database: anytype) !void {
        var query = try database.prepare("SELECT 1", &.{});
        defer query.deinit();
        self.database = sqlite3_db_handle(query.handle);
        try std.testing.expect(self.database != null);
        var cached = sqlite3_next_stmt(self.database, null);
        while (cached) |statement| : (cached = sqlite3_next_stmt(self.database, statement))
            _ = sqlite3_stmt_status(statement, 4, 1);
        try std.testing.expectEqual(0, sqlite3_trace_v2(self.database, 2, observe, self));
    }

    pub fn stop(self: *@This()) void {
        std.debug.assert(sqlite3_trace_v2(self.database, 0, null, null) == 0);
        self.database = null;
    }

    pub fn reset(self: *@This()) void {
        self.steps = 0;
        self.queries = 0;
    }

    fn observe(
        _: c_uint,
        context: ?*anyopaque,
        statement: ?*anyopaque,
        _: ?*anyopaque,
    ) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const sql = std.mem.span(sqlite3_sql(statement) orelse return 0);
        if (!std.mem.startsWith(u8, sql, self.prefix)) return 0;
        self.queries += 1;
        self.steps += @intCast(sqlite3_stmt_status(statement, 4, 1));
        return 0;
    }
};

pub fn expectRetainedReceipt(a: std.mem.Allocator, namespace: anytype, expected: anytype) !void {
    var rows = try namespace.store.database.prepare(
        "SELECT o.body FROM operations p JOIN objects o ON o.digest=p.receipt " ++
            "WHERE p.task=? AND p.request=?",
        &.{ .{ .blob = &expected.task }, .{ .blob = &expected.request_digest } },
    );
    defer rows.deinit();
    try std.testing.expectEqual(.row, try rows.step());
    const encoded = try @import("protean").contracts.encodeOwned(@TypeOf(expected), a, expected);
    defer a.free(encoded);
    try std.testing.expectEqualSlices(u8, encoded, try rows.bytes(0));
    try std.testing.expectEqual(.done, try rows.step());
}

pub fn ownerManifest(
    a: std.mem.Allocator,
    image: []const u8,
    identity: [32]u8,
    application: []const u8,
) ![]u8 {
    var image_digest: [32]u8 = undefined;
    var assets_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(image, &image_digest, .{});
    std.crypto.hash.sha2.Sha256.hash(application, &assets_digest, .{});
    const image_hex = std.fmt.bytesToHex(image_digest, .lower);
    const identity_hex = std.fmt.bytesToHex(identity, .lower);
    const assets_hex = std.fmt.bytesToHex(assets_digest, .lower);
    return std.json.Stringify.valueAlloc(a, .{
        .format = "agent-native-build/v2",
        .native_host_contract = "unit-native-contract",
        .protocol = "agent-host/2.2",
        .client_mapping = "agent-client-values/1.1",
        .state_format = "agent-native-state/26",
        .optimize = "safe",
        .program_sha256 = @as([]const u8, &image_hex),
        .program_identity = @as([]const u8, &identity_hex),
        .application_assets_sha256 = @as([]const u8, &assets_hex),
        .dependencies = .{ .world = "unit-kosmos", .boundary = "unit-horos" },
        .compiler = .{ .version = "0.17.1" },
    }, .{});
}

pub fn cleanup(comptime operation: []const u8, result: anyerror!void) void {
    result catch |err| std.debug.panic("fixture {s} failed: {s}", .{ operation, @errorName(err) });
}
