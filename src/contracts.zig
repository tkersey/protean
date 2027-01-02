//! Pure Protean value support over Horos native contracts and canonical value bytes.
//! This module imports no source compiler, evaluator, or process framing codec.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
pub const native = data.schema.native;
const wire = data.wire;
/// Pure JSON projections share this module identity with the ordinary codecs.
pub const json = @import("model_json.zig");
pub const workspace = @import("workspace_contracts.zig");
pub const controller = @import("controller_contracts.zig");
pub const tool_construction = @import("tool_construction_contracts.zig");

/// Immutable HTTP capture retained separately from model result projections.
pub const ResponseFormat = enum { json, sse };
pub const ResponsesRoute = enum { api_key_json, chatgpt_plan_sse };
pub const ProviderRecovery = enum { none, authentication, usage_limit, transient };
pub const ProviderFailureKind = enum {
    http_status,
    response_failed,
    response_incomplete,
    stream_error,
};
pub const ProviderFailure = struct {
    kind: ProviderFailureKind,
    http_status: u16,
    recovery: ProviderRecovery = .none,
};
pub const ResponsesContract = struct {
    version: u32 = 1,
    route: ResponsesRoute = .api_key_json,
    binding: ?[32]u8 = null,
};
pub const CapturedResponse = struct {
    status: u16,
    identity_encoding: bool,
    request_id: ?Utf8,
    body: Bytes(null),
    format: ResponseFormat = .json,
    media_type: ?Utf8 = null,
    content_encoding: ?Utf8 = null,
    version: u32 = 2,
};

/// Frozen read-only repository bytes; validation and capture belong to each
/// environment, while the record itself has one shared wire definition.
pub const RepositorySnapshotFile = struct {
    path: Utf8,
    sha256: [32]u8,
    contents: Bytes(null),
};
pub const RepositorySnapshot = struct {
    version: u32,
    excluded_entries: u64,
    files: Vector(RepositorySnapshotFile, null),
};

/// One ordinary inbox result shared by authoring and native environments.
/// The message identity and value stay bound across saved-reply recovery.
pub const inbox_semantic_identity = "agent.input.inbox.v1";
pub fn InboxReply(comptime Message: type) type {
    return union(enum) {
        empty: void,
        message: struct { id: Text(128), value: Message },
    };
}

/// Optional representation bounds never encode infinity as a numeric sentinel.
pub fn exceeds(length: usize, maximum: anytype) bool {
    return if (maximum) |limit| length > limit else false;
}

pub fn eql(a: anytype, b: @TypeOf(a)) bool {
    return Equality(@TypeOf(a)).compare(a, b);
}

fn Equality(comptime T: type) type {
    return struct {
        const compare = switch (@typeInfo(T)) {
            inline .@"struct", .@"union" => |info| blk: {
                @setEvalBranchQuota(fieldQuota(info.field_types.len));
                for (info.field_types) |Field| _ = Equality(Field).compare;
                break :blk if (@typeInfo(T) == .@"struct") product else variant;
            },
            inline .array, .pointer => |info| blk: {
                if (@typeInfo(T) == .pointer and info.size != .slice) rejectIdentity();
                _ = Equality(info.child).compare;
                break :blk elements;
            },
            .optional => |info| blk: {
                _ = Equality(info.child).compare;
                break :blk optional;
            },
            .error_union => |info| blk: {
                _ = Equality(info.payload).compare;
                break :blk result;
            },
            .vector => |info| blk: {
                _ = Equality(info.child).compare;
                break :blk std.meta.eql;
            },
            .type, .@"opaque", .@"fn", .frame, .@"anyframe", .spirv => rejectIdentity(),
            .undefined => @compileError("contracts.eql cannot compare undefined values"),
            .void,
            .bool,
            .noreturn,
            .int,
            .float,
            .comptime_float,
            .comptime_int,
            .null,
            .error_set,
            .@"enum",
            .enum_literal,
            => std.meta.eql,
        };

        fn rejectIdentity() noreturn {
            @compileError("contracts.eql cannot compare identity of " ++
                @typeName(T) ++ "; compare identity with ==");
        }

        fn fieldQuota(count: usize) u32 {
            return @intCast(@min(std.math.maxInt(u32), count *| 4 +| 8));
        }

        fn product(a: T, b: T) bool {
            const fields = @typeInfo(T).@"struct";
            @setEvalBranchQuota(comptime fieldQuota(fields.field_types.len));
            inline for (fields.field_names, fields.field_types) |name, Field| {
                if (!Equality(Field).compare(@field(a, name), @field(b, name))) return false;
            }
            return true;
        }

        fn variant(a: T, b: T) bool {
            @setEvalBranchQuota(comptime fieldQuota(@typeInfo(T).@"union".field_types.len));
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                inline else => |value, tag| Equality(@TypeOf(value)).compare(
                    value,
                    @field(b, @tagName(tag)),
                ),
            };
        }

        fn elements(a: T, b: T) bool {
            if (a.len != b.len) return false;
            const Child = std.meta.Elem(T);
            if (!@inComptime() and @sizeOf(Child) == 0) return true;
            for (a, b) |left, right| if (!Equality(Child).compare(left, right)) return false;
            return true;
        }

        fn optional(a: T, b: T) bool {
            const left = a orelse return b == null;
            return Equality(@TypeOf(left)).compare(left, b orelse return false);
        }

        fn result(a: T, b: T) bool {
            const left = a catch |err| {
                if (b) |_| return false else |other| return err == other;
            };
            return Equality(@TypeOf(left)).compare(left, b catch return false);
        }
    };
}

pub const Error = wire.Error || std.mem.Allocator.Error || error{InvalidValue};
pub const Descriptor = data.schema.Descriptor;

pub const Text = native.Text;
pub const Bytes = native.Bytes;
pub const Utf8 = native.Utf8;
pub const Vector = native.Vector;

/// Raw schema catalogs are a deliberate data/compiler integration boundary.
/// Ordinary application authoring uses its Context.schema(T) typed result.
pub fn schema(comptime T: type, builder: anytype) !p.Id {
    return native.lower(native.info(T), builder);
}

/// Canonical export of an explicit (including recursive) public schema catalog.
/// Upstream admission rejects internal resources and every containing schema.
pub fn descriptorOwned(
    allocator: std.mem.Allocator,
    types: []const p.Schema,
    root: p.Id,
) data.schema.Error!data.schema.Owned {
    return data.schema.canonicalize(allocator, types, root);
}

pub fn encodeOwned(comptime T: type, allocator: std.mem.Allocator, value: T) Error![]u8 {
    @setEvalBranchQuota(100_000);
    var measure: wire.Writer = .{};
    try write(T, value, &measure);
    const bytes = try allocator.alloc(u8, measure.position);
    errdefer allocator.free(bytes);
    var output: wire.Writer = .{ .output = bytes };
    try write(T, value, &output);
    return bytes;
}

/// Owns decoded containers. decodeOwned also owns byte/text slices;
/// decodeBorrowed keeps those slices in its caller-owned immutable input.
pub fn Decoded(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };
}

pub fn decodeOwned(
    comptime T: type,
    allocator: std.mem.Allocator,
    bytes: []const u8,
) Error!Decoded(T) {
    return decode(T, allocator, bytes, false);
}

pub fn decodePrefixOwned(
    comptime T: type,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    consumed: *usize,
) Error!Decoded(T) {
    @setEvalBranchQuota(100_000);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var input: wire.Reader = .{ .input = bytes };
    const value = try read(T, arena.allocator(), &input, false);
    consumed.* = input.position;
    return .{ .arena = arena, .value = value };
}

/// Uses the same value admission as decodeOwned, borrowing only byte/text
/// payloads. The immutable input must outlive the decoded value and its views.
pub fn decodeBorrowed(
    comptime T: type,
    allocator: std.mem.Allocator,
    bytes: []const u8,
) Error!Decoded(T) {
    return decode(T, allocator, bytes, true);
}

fn decode(
    comptime T: type,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    comptime borrow_bytes: bool,
) Error!Decoded(T) {
    @setEvalBranchQuota(100_000);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var input: wire.Reader = .{ .input = bytes };
    const value = try read(T, arena.allocator(), &input, borrow_bytes);
    try input.finish();
    return .{ .arena = arena, .value = value };
}

fn checkBlob(comptime T: type, bytes: []const u8) Error!void {
    if (T.max_length) |maximum| if (bytes.len > maximum) return error.InvalidValue;
    if (T.protean_value_kind == .text and !std.unicode.utf8ValidateSlice(bytes))
        return error.InvalidUtf8;
}

inline fn write(comptime T: type, value: T, output: *wire.Writer) Error!void {
    _ = comptime native.info(T);
    if (comptime native.wrapped(T)) {
        if (T.protean_value_kind == .vector) {
            if (@as(
                ?u64,
                T.max_length,
            )) |maximum| if (value.items.len > maximum) return error.InvalidValue;
            return writeSlice(T.Child, value.items, output);
        }
        try checkBlob(T, value.bytes);
        return output.bytes(value.bytes);
    }
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try output.byte(@intFromBool(value)),
        .int => {
            try output.fixed(T, value);
        },
        .@"enum" => {
            try output.fixed(u32, @intCast(@backingInt(value)));
        },
        .@"struct" => try writeProduct(T, value, output),
        .@"union" => try writeSum(T, value, output),
        .optional => try writeOptional(T, value, output),
        .array => try writeArray(T, value, output),
        .pointer => |info| {
            try writeSlice(info.child, value, output);
        },
        else => @compileError("Unsupported Protean portable value type: " ++ @typeName(T)),
    }
}

fn writeProduct(comptime T: type, value: T, output: *wire.Writer) Error!void {
    @setEvalBranchQuota(100_000);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field_name, FieldType|
        try write(FieldType, @field(value, field_name), output);
}

fn writeSum(comptime T: type, value: T, output: *wire.Writer) Error!void {
    @setEvalBranchQuota(100_000);
    const info = @typeInfo(T).@"union";
    inline for (info.field_names, info.field_types, 0..) |field_name, FieldType, index| {
        if (std.meta.activeTag(value) == @field(info.tag_type.?, field_name)) {
            try output.natural(index);
            try write(FieldType, @field(value, field_name), output);
            return;
        }
    }
}

fn writeOptional(comptime T: type, value: T, output: *wire.Writer) Error!void {
    const info = @typeInfo(T).optional;
    try output.natural(if (value == null) 0 else 1);
    if (value) |present| try write(info.child, present, output);
}

fn writeArray(comptime T: type, value: T, output: *wire.Writer) Error!void {
    const info = @typeInfo(T).array;
    for (value) |element| try write(info.child, element, output);
}

fn writeSlice(comptime T: type, values: []const T, output: *wire.Writer) Error!void {
    try output.natural(values.len);
    if (T == u8) return output.put(values);
    if (comptime minimumSize(T) == 0) return;
    for (values) |element| try write(T, element, output);
}

/// The minimum wire size lets hostile collection counts reject before allocation.
fn minimumSize(comptime T: type) usize {
    return minimumContract(native.info(T));
}
inline fn minimumContract(comptime shape: native.Info) usize {
    return switch (shape) {
        .unit => 0,
        .boolean => 1,
        .integer => |T| @sizeOf(T),
        .enumeration => 4,
        .product => |Fields| blk: {
            var size: usize = 0;
            inline for (@typeInfo(
                Fields,
            ).@"struct".field_types) |Child| size += minimumContract(Child.contract);
            break :blk size;
        },
        .array => |array| array.length * minimumContract(array.element.contract),
        .sum, .sequence, .text, .bytes => 1,
    };
}

inline fn read(
    comptime T: type,
    allocator: std.mem.Allocator,
    input: *wire.Reader,
    comptime borrow_bytes: bool,
) Error!T {
    _ = comptime native.info(T);
    if (comptime native.wrapped(T)) {
        if (T.protean_value_kind == .vector) {
            const count = try input.count();
            if (@as(?u64, T.max_length)) |maximum| if (count > maximum) return error.InvalidValue;
            return .{ .items = try readElements(T.Child, allocator, input, count, borrow_bytes) };
        }
        const bytes = try input.bytes();
        try checkBlob(T, bytes);
        return .{ .bytes = if (borrow_bytes) bytes else try allocator.dupe(u8, bytes) };
    }
    return switch (@typeInfo(T)) {
        .void => {},
        .bool => switch (try input.byte()) {
            0 => false,
            1 => true,
            else => error.InvalidValue,
        },
        .int => blk: {
            break :blk input.fixed(T);
        },
        .@"enum" => readEnum(T, input),
        .@"struct" => readProduct(T, allocator, input, borrow_bytes),
        .@"union" => readSum(T, allocator, input, borrow_bytes),
        .optional => readOptional(T, allocator, input, borrow_bytes),
        .array => readArray(T, allocator, input, borrow_bytes),
        .pointer => |info| blk: {
            break :blk readElements(info.child, allocator, input, try input.count(), borrow_bytes);
        },
        else => @compileError("Unsupported Protean portable value type: " ++ @typeName(T)),
    };
}

fn readProduct(
    comptime T: type,
    allocator: std.mem.Allocator,
    input: *wire.Reader,
    comptime borrow_bytes: bool,
) Error!T {
    @setEvalBranchQuota(100_000);
    const info = @typeInfo(T).@"struct";
    var result: T = undefined;
    inline for (info.field_names, info.field_types) |field_name, FieldType|
        @field(result, field_name) = try read(FieldType, allocator, input, borrow_bytes);
    return result;
}

fn readSum(
    comptime T: type,
    allocator: std.mem.Allocator,
    input: *wire.Reader,
    comptime borrow_bytes: bool,
) Error!T {
    @setEvalBranchQuota(100_000);
    const info = @typeInfo(T).@"union";
    const tag = try input.natural();
    inline for (info.field_names, info.field_types, 0..) |field_name, FieldType, index| {
        if (tag == index) return @unionInit(
            T,
            field_name,
            try read(FieldType, allocator, input, borrow_bytes),
        );
    }
    return error.InvalidValue;
}

fn readOptional(
    comptime T: type,
    allocator: std.mem.Allocator,
    input: *wire.Reader,
    comptime borrow_bytes: bool,
) Error!T {
    const info = @typeInfo(T).optional;
    return switch (try input.natural()) {
        0 => null,
        1 => try read(info.child, allocator, input, borrow_bytes),
        else => error.InvalidValue,
    };
}

fn readArray(
    comptime T: type,
    allocator: std.mem.Allocator,
    input: *wire.Reader,
    comptime borrow_bytes: bool,
) Error!T {
    const info = @typeInfo(T).array;
    var result: T = undefined;
    for (&result) |*element| element.* = try read(info.child, allocator, input, borrow_bytes);
    return result;
}

fn readElements(
    comptime T: type,
    allocator: std.mem.Allocator,
    input: *wire.Reader,
    count: usize,
    comptime borrow_bytes: bool,
) Error![]T {
    const minimum = comptime minimumSize(T);
    if (minimum > 0 and count > (input.input.len - input.position) / minimum)
        return error.Truncated;
    _ = std.math.mul(usize, count, @sizeOf(T)) catch return error.InvalidLength;
    const result = try allocator.alloc(T, count);
    if (comptime minimum == 0) return result;
    for (result) |*element| element.* = try read(T, allocator, input, borrow_bytes);
    return result;
}

fn readEnum(comptime T: type, input: *wire.Reader) Error!T {
    const tag = try input.fixed(u32);
    inline for (@typeInfo(T).@"enum".field_names, @typeInfo(
        T,
    ).@"enum".field_values) |field_name, field_value| {
        if (tag == field_value) return @field(T, field_name);
    }
    return error.InvalidValue;
}
