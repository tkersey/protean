pub const Sha256 = @import("hash_abi.zig").Sha256;
pub const observation = @import("hash_abi.zig").observation;
pub const Reference = struct { digest: [32]u8, bytes: u64 };

pub fn digest(bytes: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    Sha256.hash(bytes, &result, .{});
    return result;
}

pub const Content = struct {
    bytes: []const u8,
    reference: Reference,

    pub fn of(bytes: []const u8) Content {
        return .{ .bytes = bytes, .reference = .{ .digest = digest(bytes), .bytes = bytes.len } };
    }
};
