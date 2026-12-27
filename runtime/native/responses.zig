//! Responses transport and normalization. All actions remain ordinary proposals
//! for the existing checked responder; this adapter never dispatches tools.
const std = @import("std");
const contracts = @import("protean_contracts");
const registry = @import("registry.zig");
const json = @import("json.zig");
const https = @import("https.zig");
const storage = @import("store.zig");
const secureZero = @import("crypto.zig").secureZero;
pub const route = @import("responses_contract.zig");
const siwc = @import("siwc.zig");

pub const Settings = struct {
    endpoint: contracts.Text(2048),
    audience: contracts.Text(128),
    model: contracts.Text(128),
    effort: contracts.Text(16),
    max_output_tokens: ?u32,
    request_bytes: ?u32,
    response_bytes: ?u32,
    timeout_ms: ?u32,
    contract: contracts.ResponsesContract = .{},
};
pub const Source = union(enum) {
    unavailable,
    api_key_file: []const u8,
    controlled_test: []const u8,
    chatgpt_plan: struct { selection: *siwc.Selection, binding: [32]u8 },
};
pub const Environment = struct {
    source: Source = .unavailable,
    approved_endpoint: []const u8,
    trust_root: ?[]const u8 = null,
    resources: []const []const u8 = &.{},
};
pub const Raw = contracts.CapturedResponse;
pub const DecodedResponse = struct {
    body: json.Value,
    failure: ?contracts.ProviderFailure = null,
    unsupported: ?enum { status, output } = null,
};

pub fn Content(comptime T: type) type {
    return union(enum) {
        valid: T,
        invalid: @import("protean").model_invocation.UnsupportedResponse,
    };
}

pub fn decodeCapture(
    a: std.mem.Allocator,
    contract: contracts.ResponsesContract,
    raw: Raw,
) error{ OutOfMemory, WriteFailed, IncompatibleResponsesContract }!Content(DecodedResponse) {
    const decoded = decode(a, contract, raw) catch |err| return .{ .invalid = switch (err) {
        error.Capacity => .normalization_limit,
        error.UnsupportedResponseEncoding,
        error.InvalidResponseFormat,
        error.InvalidResponseMediaType,
        error.UnsupportedResponse,
        => .unsupported_output_item,
        error.InvalidJson,
        error.DuplicateKey,
        error.InvalidParams,
        error.InvalidResponse,
        error.ResponseIdentityMismatch,
        error.InvalidEventOrder,
        error.DuplicateOutputIndex,
        error.InvalidTerminalStatus,
        error.OutputMismatch,
        error.UnfinalizedOutput,
        error.DuplicateOutputIdentity,
        error.ConflictingEventType,
        error.TrailingStreamBytes,
        error.MissingTerminalResponse,
        => .malformed_json,
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => return error.WriteFailed,
        error.IncompatibleResponsesContract => return error.IncompatibleResponsesContract,
    } };
    return .{ .valid = decoded };
}

pub fn decode(
    a: std.mem.Allocator,
    contract: contracts.ResponsesContract,
    raw: Raw,
) !DecodedResponse {
    try route.validate(contract);
    if (raw.version != 2) return error.InvalidResponseFormat;
    if (raw.format != route.format(contract.route)) return error.InvalidResponseFormat;
    std.debug.assert(raw.version == 2 and raw.format == route.format(contract.route));
    if (raw.status < 200 or raw.status >= 300) {
        const body = parseBody(a, raw.body.bytes) catch |err| switch (err) {
            error.InvalidJson, error.DuplicateKey, error.Capacity => .null,
            error.OutOfMemory => return err,
        };
        return .{ .body = body, .failure = .{
            .kind = .http_status,
            .http_status = raw.status,
            .recovery = recovery(contract.route, raw.status, body),
        } };
    }
    if (!raw.identity_encoding) return error.UnsupportedResponseEncoding;
    var body: json.Value = undefined;
    var failure: ?contracts.ProviderFailureKind = null;
    if (raw.format == .sse) {
        if (raw.media_type) |media| if (!@import("responses_sse.zig").eventStream(media.bytes))
            return error.InvalidResponseMediaType;
        const decoded = try @import("responses_sse.zig").decode(a, raw.body.bytes);
        body = decoded.response;
        failure = switch (decoded.terminal) {
            .completed => null,
            .failed => .response_failed,
            .incomplete => .response_incomplete,
            .error_event => .stream_error,
        };
    } else {
        body = try parseBody(a, raw.body.bytes);
        if (is(body, "status", "failed")) failure = .response_failed;
        if (is(body, "status", "incomplete")) failure = .response_incomplete;
    }
    if (failure) |kind| return .{ .body = body, .failure = .{
        .kind = kind,
        .http_status = 0,
        .recovery = recovery(contract.route, raw.status, body),
    } };
    if (!is(body, "status", "completed") or
        (json.get(body, "error") orelse return .{ .body = body, .unsupported = .status }) != .null)
        return .{ .body = body, .unsupported = .status };
    const output = json.get(body, "output") orelse
        return .{ .body = body, .unsupported = .status };
    if (output != .array) return .{ .body = body, .unsupported = .output };
    for (output.array.items) |item| _ = replayItem(a, item) catch |err| switch (err) {
        error.InvalidParams, error.UnsupportedResponse => return .{
            .body = body,
            .unsupported = .output,
        },
    };
    std.debug.assert(is(body, "status", "completed") and output == .array);
    return .{ .body = body };
}

fn parseBody(a: std.mem.Allocator, bytes: []const u8) !json.Value {
    return (try json.parse(a, bytes, .{
        .bytes = bytes.len,
        .tokens = bytes.len,
        .members = bytes.len,
    })).value;
}

fn recovery(
    selected: contracts.ResponsesRoute,
    status: u16,
    body: json.Value,
) contracts.ProviderRecovery {
    if (selected == .api_key_json) return .none;
    const object = json.get(body, "error") orelse body;
    const code = text(object, "code") catch "";
    if (equal(code, "subscription_sharing_usage_limit_exceeded")) return .usage_limit;
    if (equal(code, "subscription_sharing_usage_unavailable")) return .transient;
    if (equal(code, "subscription_sharing_invalid_user")) return .authentication;
    if (code.len != 0) return .none;
    if (status == 401) return .authentication;
    if (status == 429 or status == 500 or status == 502 or status == 503 or status == 504)
        return .transient;
    return .none;
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn field(value: json.Value, key: []const u8) !json.Value {
    return json.get(value, key) orelse error.UnsupportedResponse;
}
fn text(value: json.Value, key: []const u8) ![]const u8 {
    return json.text(try field(value, key));
}
fn is(value: json.Value, key: []const u8, expected: []const u8) bool {
    return equal(text(value, key) catch return false, expected);
}
fn only(value: json.Value, keys: []const []const u8) !void {
    if (value != .object) return error.UnsupportedResponse;
    for (value.object.keys()) |key| {
        var found = false;
        for (keys) |allowed| found = found or equal(key, allowed);
        if (!found) return error.UnsupportedResponse;
    }
}
fn list(a: std.mem.Allocator) json.Value {
    return .{ .array = .init(a) };
}
const ArgumentError = error{
    WrongType,
    UnknownField,
    MissingField,
    IntegerRange,
    Capacity,
} || std.mem.Allocator.Error;
inline fn argument(comptime T: type, a: std.mem.Allocator, value: json.Value) ArgumentError!T {
    @setEvalBranchQuota(100_000);
    if (comptime contracts.json.isText(T)) {
        if (value != .string) return error.WrongType;
        if (contracts.exceeds(value.string.len, T.max_length)) return error.Capacity;
        return .{ .bytes = value.string };
    }
    if (comptime contracts.native.wrapped(T) and T.protean_value_kind == .vector) {
        if (value != .array) return error.WrongType;
        if (contracts.exceeds(value.array.items.len, T.max_length)) return error.Capacity;
        const items = try a.alloc(T.Child, value.array.items.len);
        errdefer a.free(items);
        for (items, value.array.items) |*item, child| item.* = try argument(T.Child, a, child);
        return .{ .items = items };
    }
    return switch (@typeInfo(T)) {
        .optional => try argumentOptional(T, a, value),
        .int => try argumentInteger(T, value),
        .bool => if (value == .bool) value.bool else error.WrongType,
        .@"enum" => blk: {
            if (value != .string) return error.WrongType;
            inline for (@typeInfo(
                T,
            ).@"enum".field_names) |name| if (equal(
                value.string,
                name,
            )) break :blk @field(
                T,
                name,
            );
            return error.WrongType;
        },
        .@"struct" => try argumentStruct(T, a, value),
        .@"union" => try argumentUnion(T, a, value),
        else => @compileError("unsupported model argument"),
    };
}

fn argumentOptional(
    comptime T: type,
    a: std.mem.Allocator,
    value: json.Value,
) ArgumentError!T {
    const info = @typeInfo(T).optional;

    if (value == .null) return null;
    if (comptime !contracts.json.taggedOptional(T))
        return try argument(info.child, a, value);
    if (value != .object) return error.WrongType;
    for (value.object.keys()) |key|
        if (!equal(key, "tag") and !equal(key, "value")) return error.UnknownField;
    const tag = value.object.get("tag") orelse return error.MissingField;
    if (tag != .string or !equal(tag.string, "some")) return error.WrongType;
    return try argument(
        info.child,
        a,
        value.object.get("value") orelse return error.MissingField,
    );
}

fn argumentInteger(comptime T: type, value: json.Value) ArgumentError!T {
    if (value != .number_string) return error.WrongType;
    // The shared model contract first classifies an exact i64/u64
    // JSON integer, then applies the field's narrower range. A
    // nonintegral/outside-carrier number is a type error, not overflow
    // of an otherwise admitted integer field.
    if (value.number_string[0] == '-') {
        const number = json.numberInteger(
            i64,
            value.number_string,
        ) catch return error.WrongType;
        if (number < 0 and @typeInfo(T).int.signedness == .unsigned) return error.WrongType;
        return std.math.cast(T, number) orelse error.IntegerRange;
    }
    const number = json.numberInteger(
        u64,
        value.number_string,
    ) catch return error.WrongType;
    return std.math.cast(T, number) orelse error.IntegerRange;
}

fn argumentStruct(
    comptime T: type,
    a: std.mem.Allocator,
    value: json.Value,
) ArgumentError!T {
    const info = @typeInfo(T).@"struct";

    if (value != .object) return error.WrongType;
    for (value.object.keys()) |key| {
        var found = false;
        inline for (info.field_names) |name| found = found or equal(key, name);
        if (!found) return error.UnknownField;
    }
    var result: T = undefined;
    inline for (info.field_names, info.field_types) |name, FieldType| @field(
        result,
        name,
    ) = try argument(
        FieldType,
        a,
        value.object.get(name) orelse return error.MissingField,
    );
    return result;
}

fn argumentUnion(comptime T: type, a: std.mem.Allocator, value: json.Value) ArgumentError!T {
    const info = @typeInfo(T).@"union";

    if (value != .object) return error.WrongType;
    for (value.object.keys()) |key| if (!equal(key, "tag") and
        !equal(key, "value")) return error.UnknownField;
    const tag = value.object.get("tag") orelse return error.MissingField;
    const payload = value.object.get("value") orelse return error.MissingField;
    if (tag != .string) return error.WrongType;
    inline for (info.field_names, info.field_types) |name, Child| {
        if (equal(
            tag.string,
            name,
        )) return @unionInit(
            T,
            name,
            try argument(Child, a, payload),
        );
    }
    return error.WrongType;
}

test "nullable model arguments preserve nested absence" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(?u64, null), try argument(?u64, a, .null));
    var present = try json.parse(a, "{\"tag\":\"some\",\"value\":null}", .{});
    defer present.deinit();
    const nested = try argument(??u64, a, present.value);
    try std.testing.expect(nested != null);
    try std.testing.expect(nested.? == null);
    var number = try json.parse(a, "42", .{});
    defer number.deinit();
    try std.testing.expectEqual(@as(?u64, 42), try argument(?u64, a, number.value));
}

/// Provider output grammar shared by the sole v13 adapter and pure recovery.
pub fn OutputNormalizer(comptime P: type) type {
    return struct {
        const ScanError = std.json.Scanner.NextError || std.json.Scanner.AllocError;

        fn malformed(err: ScanError) error{OutOfMemory}!P.DecodedAnswer {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.SyntaxError,
                error.UnexpectedEndOfInput,
                error.BufferUnderrun,
                error.ValueTooLong,
                => .{ .invalid = .malformed },
            };
        }

        fn inspectArguments(a: std.mem.Allocator, arguments: []const u8) !?P.DecodedAnswer {
            // Admission bounds count supplied fields, including duplicates,
            // before typed decoding, as in the retained shared contract.
            var scanner = std.json.Scanner.initCompleteInput(a, arguments);
            defer scanner.deinit();
            if ((scanner.next() catch |err| return try malformed(
                err,
            )) != .object_begin) return .{ .invalid = .malformed };
            var fields: usize = 0;
            const limits = P.normalizationLimits();
            while ((scanner.peekNextTokenType() catch |err| return try malformed(
                err,
            )) != .object_end) : (fields += 1) {
                if (fields == limits.maximum_argument_fields) return .{ .invalid = .capacity };
                const token = scanner.nextAllocMax(
                    a,
                    .alloc_if_needed,
                    arguments.len,
                ) catch |err| return try malformed(err);
                const key = switch (token) {
                    .string, .allocated_string => |bytes| bytes,
                    else => return .{ .invalid = .malformed },
                };
                defer if (token == .allocated_string) a.free(token.allocated_string);
                if (key.len > limits.maximum_argument_name_bytes) return .{ .invalid = .malformed };
                scanner.skipValue() catch |err| return try malformed(err);
            }
            _ = scanner.next() catch |err| return try malformed(err);
            if ((scanner.next() catch |err| return try malformed(
                err,
            )) != .end_of_document) return .{ .invalid = .malformed };
            return null;
        }

        fn decodeAction(
            a: std.mem.Allocator,
            name: []const u8,
            arguments: []const u8,
        ) !P.DecodedAnswer {
            if (try inspectArguments(a, arguments)) |invalid| return invalid;
            const parsed = json.parse(a, arguments, .{
                .bytes = P.representation.arguments_json_bytes orelse arguments.len,
                .tokens = arguments.len,
                .members = arguments.len,
            }) catch |err| return .{ .invalid = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.DuplicateKey => .duplicate_field,
                error.Capacity => .capacity,
                error.InvalidJson => .malformed,
            } };
            inline for (@typeInfo(P.AnswerType).@"union".field_names, @typeInfo(
                P.AnswerType,
            ).@"union".field_types, 0..) |tag, T, index| {
                if (equal(name, P.allDeclarations().items[index].name.bytes)) {
                    const child = if (@typeInfo(T) == .@"enum") blk: {
                        if (parsed.value != .object or parsed.value.object.count() != 1) return .{
                            .invalid = .unknown_field,
                        };
                        break :blk parsed.value.object.get(
                            "value",
                        ) orelse return .{
                            .invalid = .missing_field,
                        };
                    } else parsed.value;
                    const value = argument(
                        T,
                        a,
                        child,
                    ) catch |err| return .{ .invalid = switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.WrongType => .wrong_type,
                        error.UnknownField => .unknown_field,
                        error.MissingField => .missing_field,
                        error.IntegerRange => .integer_range,
                        error.Capacity => .capacity,
                    } };
                    return .{ .decoded = @unionInit(P.AnswerType, tag, value) };
                }
            }
            return .{ .invalid = .unknown_field };
        }

        fn normalizeCall(
            a: std.mem.Allocator,
            invocation: P.Request,
            item: json.Value,
        ) !P.OutputItem {
            const call_id = try text(item, "call_id");
            const name = try text(item, "name");
            const args = try text(item, "arguments");
            if (call_id.len == 0 or contracts.exceeds(
                call_id.len,
                P.representation.call_id_bytes,
            ) or name.len > P.ToolName.max_length.? or contracts.exceeds(
                args.len,
                P.representation.arguments_json_bytes,
            )) return error.Capacity;
            var ordinal: u32 = std.math.maxInt(u32);
            for (invocation.tools.items) |tool| if (equal(tool.name.bytes, name)) {
                ordinal = tool.action_ordinal;
            };
            return .{ .function_call = .{
                .call_id = .{ .bytes = call_id },
                .name = .{ .bytes = name },
                .arguments_json = .{ .bytes = args },
                .tool_ordinal_claim = ordinal,
                .decoded_action = if (ordinal == std.math.maxInt(
                    u32,
                )) .{
                    .invalid = .unknown_field,
                } else try decodeAction(
                    a,
                    name,
                    args,
                ),
            } };
        }

        fn normalizeMessage(
            a: std.mem.Allocator,
            item: json.Value,
            refusal: *?[]const u8,
        ) !?P.OutputItem {
            var joined: std.ArrayList(u8) = .empty;
            const content = try field(item, "content");
            for (content.array.items) |part| {
                if (is(part, "type", "refusal")) {
                    if (refusal.* != null or joined.items.len != 0) return error.MixedRefusal;
                    refusal.* = try text(part, "refusal");
                } else {
                    if (refusal.* != null) return error.MixedRefusal;
                    try joined.appendSlice(a, try text(part, "text"));
                }
            }
            if (contracts.exceeds(
                joined.items.len,
                P.representation.result_text_bytes,
            )) return error.Capacity;
            if (refusal.* == null) return .{ .message = .{
                .role = .assistant,
                .content = .{ .bytes = joined.items },
            } };
            return null;
        }

        fn normalizeReasoning(a: std.mem.Allocator, item: json.Value) !P.OutputItem {
            var joined: std.ArrayList(u8) = .empty;
            const summary = try field(item, "summary");
            for (summary.array.items, 0..) |part, index| {
                if (index != 0) try joined.append(a, '\n');
                try joined.appendSlice(a, try text(part, "text"));
            }
            if (contracts.exceeds(
                joined.items.len,
                P.representation.result_text_bytes,
            )) return error.Capacity;
            return .{ .reasoning = .{ .summary = .{
                .bytes = joined.items,
            } } };
        }

        pub fn normalizeCapture(
            a: std.mem.Allocator,
            invocation: P.Request,
            output: json.Value,
        ) !Content(P.Result) {
            const result = normalize(a, invocation, output) catch |err| return .{
                .invalid = switch (err) {
                    error.Capacity => .normalization_limit,
                    error.MixedRefusal => .mixed_refusal,
                    error.UnsupportedResponse,
                    error.InvalidParams,
                    error.InvalidValue,
                    error.InvalidUtf8,
                    error.InvalidLength,
                    => .unsupported_output_item,
                    error.OutOfMemory,
                    error.Truncated,
                    error.InvalidFamily,
                    error.UnsupportedFamily,
                    error.UnsupportedVersion,
                    error.InvalidFlags,
                    error.NonCanonical,
                    error.InvalidTag,
                    error.InvalidBuffers,
                    error.RelationLimit,
                    => return err,
                },
            };
            return .{ .valid = result };
        }

        /// Output grammar and exact argument codec. Policy and context admission
        /// belong to the v13 adapter.
        pub fn normalize(
            a: std.mem.Allocator,
            invocation: P.Request,
            output: json.Value,
        ) !P.Result {
            std.debug.assert(output == .array);
            var items: std.ArrayList(P.OutputItem) = .empty;
            var calls: usize = 0;
            var refusal: ?[]const u8 = null;
            for (output.array.items) |item| {
                _ = try replayItem(a, item);
                if (is(item, "type", "function_call")) {
                    calls += 1;
                    if (calls > 1) return error.UnsupportedResponse;
                    try items.append(a, try normalizeCall(a, invocation, item));
                } else if (is(item, "type", "message")) {
                    if (try normalizeMessage(a, item, &refusal)) |message|
                        try items.append(a, message);
                } else {
                    try items.append(a, try normalizeReasoning(a, item));
                }
            }
            if (refusal) |message| {
                for (items.items) |item| if (item != .reasoning) return error.MixedRefusal;
                if (contracts.exceeds(
                    message.len,
                    P.representation.result_text_bytes,
                )) return error.Capacity;
                return .{ .refusal = .{ .bytes = message } };
            }
            const encoded = try contracts.encodeOwned(P.OutputItems, a, .{ .items = items.items });
            return .{ .output = .{
                .items = .{ .items = items.items },
                .normalized_output_digest = storage.digest(encoded),
            } };
        }
    };
}

/// Transport only: callers derive these settings from their frozen policy and
/// exact prepared occurrence. This never changes Context.profile or chooses a
/// fallback model after ambiguous delivery.
pub fn acquireSettings(
    ctx: registry.Context,
    config: Settings,
    rendered: []const u8,
) !registry.Acquisition {
    ctx.checkCancellation() catch |err| return .{ .definitely_not_sent = err };
    const environment: *const Environment = @ptrCast(
        @alignCast(ctx.environment orelse return .{
            .definitely_not_sent = error.MissingCredential,
        }),
    );
    if (!equal(
        config.endpoint.bytes,
        environment.approved_endpoint,
    ) or !ctx.authority.inference or ctx.authority.revoked or !ctx.authority.disclosure) return .{
        .definitely_not_sent = error.Denied,
    };
    route.validate(config.contract) catch |err|
        return .{ .definitely_not_sent = err };
    if (config.contract.route == .chatgpt_plan_sse and
        !equal(config.endpoint.bytes, route.endpoint))
        return .{ .definitely_not_sent = error.InvalidInferenceDestination };
    var lease = acquireCredential(ctx, environment, config) catch |err|
        return .{ .definitely_not_sent = err };
    defer lease.deinit();
    checkCredentialInput(ctx, environment, rendered, lease.token) catch |err|
        return .{ .definitely_not_sent = err };
    ctx.checkCancellation() catch |err| return .{ .definitely_not_sent = err };
    if (!ctx.authority.inference or ctx.authority.revoked or !ctx.authority.disclosure)
        return .{ .definitely_not_sent = error.Denied };
    if (environment.source == .chatgpt_plan and
        !lease.valid(environment.source.chatgpt_plan.selection.nowSeconds()))
        return .{ .definitely_not_sent = error.ExpiredSiwcCredential };
    std.debug.assert(equal(config.endpoint.bytes, environment.approved_endpoint));
    std.debug.assert(ctx.authority.inference and !ctx.authority.revoked and
        ctx.authority.disclosure);
    std.debug.assert(config.contract.route != .chatgpt_plan_sse or
        equal(config.endpoint.bytes, route.endpoint));
    std.debug.assert(lease.token.len > 0);
    return captureHttp(ctx, config, environment.trust_root, rendered, lease.token);
}

fn acquireCredential(ctx: registry.Context, env: *const Environment, config: Settings) !siwc.Lease {
    const a = ctx.allocator;
    return switch (env.source) {
        .unavailable => error.MissingCredential,
        .controlled_test => |token| if (config.contract.route == .api_key_json)
            .{ .allocator = a, .token = try a.dupe(u8, token), .expires_at = std.math.maxInt(i64) }
        else
            error.CredentialBindingMismatch,
        .api_key_file => |path| blk: {
            if (config.contract.route != .api_key_json) return error.CredentialBindingMismatch;
            const bytes = try @import("configuration.zig").readFile(a, ctx.io, path, null, true);
            defer {
                secureZero(u8, bytes);
                a.free(bytes);
            }
            const token = std.mem.trim(u8, bytes, "\r\n");
            if (token.len == 0) return error.InvalidCredential;
            for (token) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidCredential;
            break :blk .{
                .allocator = a,
                .token = try a.dupe(u8, token),
                .expires_at = std.math.maxInt(i64),
            };
        },
        .chatgpt_plan => |selected| blk: {
            if (config.contract.route != .chatgpt_plan_sse or config.contract.binding == null or
                !equal(&selected.binding, &config.contract.binding.?))
                return error.CredentialBindingMismatch;
            var catalog = try selected.selection.models(a, ctx.cancellation);
            defer catalog.deinit();
            if (!catalog.contains(config.model.bytes)) return error.ChatGPTModelUnavailable;
            break :blk try selected.selection.credential(a, selected.binding, ctx.cancellation);
        },
    };
}

fn checkCredentialInput(
    ctx: registry.Context,
    env: *const Environment,
    rendered: []const u8,
    token: []const u8,
) !void {
    if (std.mem.indexOf(u8, ctx.profile, token) != null) return error.UnsafeCredentialFile;
    var profile = json.parseAsset(ctx.allocator, ctx.profile, ctx.profile.len) catch |err|
        switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
    if (profile) |*parsed| {
        defer parsed.deinit();
        if (try containsCredential(ctx.allocator, parsed.value, token))
            return error.UnsafeCredentialFile;
    }
    var body = try json.parseAsset(ctx.allocator, rendered, rendered.len);
    defer body.deinit();
    if (try containsCredential(ctx.allocator, body.value, token)) return error.UnsafeCredentialFile;
    for (env.resources) |bytes| if (std.mem.indexOf(u8, bytes, token) != null)
        return error.UnsafeCredentialFile;
}

fn captureHttp(
    ctx: registry.Context,
    config: Settings,
    trust_root: ?[]const u8,
    rendered: []const u8,
    token: []const u8,
) !registry.Acquisition {
    std.debug.assert(config.endpoint.bytes.len > 0 and token.len > 0);
    std.debug.assert(ctx.authority.inference and !ctx.authority.revoked and
        ctx.authority.disclosure);
    std.debug.assert(config.contract.route != .chatgpt_plan_sse or
        equal(config.endpoint.bytes, route.endpoint));
    return switch (https.post(ctx.allocator, ctx.io, .{
        .endpoint = config.endpoint.bytes,
        .token = token,
        .trust_root = trust_root,
        .request_limit = config.request_bytes,
        .response_limit = config.response_bytes,
        .timeout_ms = config.timeout_ms,
        .format = @fromBackingInt(@intCast(@backingInt(route.format(config.contract.route)))),
    }, rendered)) {
        .definitely_not_sent => |err| .{ .definitely_not_sent = err },
        .unknown => |err| .{ .unknown = err },
        .captured => |raw| blk: {
            defer raw.deinit(ctx.allocator);
            break :blk .{ .captured = try contracts.encodeOwned(Raw, ctx.allocator, .{
                .status = raw.status,
                .identity_encoding = raw.identity_encoding,
                .request_id = if (raw.request_id) |id| .{ .bytes = id } else null,
                .body = .{ .bytes = raw.body },
                .format = @fromBackingInt(@intCast(@backingInt(raw.format))),
                .media_type = if (raw.media_type) |value| .{ .bytes = value } else null,
                .content_encoding = if (raw.content_encoding) |value| .{ .bytes = value } else null,
            }) };
        },
    };
}

pub fn replayItem(
    _: std.mem.Allocator,
    item: json.Value,
) error{ UnsupportedResponse, InvalidParams }!json.Value {
    if (is(item, "type", "function_call")) {
        try replayCall(item);
    } else if (is(item, "type", "reasoning")) {
        try replayReasoning(item);
    } else if (is(item, "type", "message")) {
        try replayMessage(item);
    } else return error.UnsupportedResponse;
    if (json.get(
        item,
        "id",
    )) |id| if (id != .string or id.string.len == 0) return error.UnsupportedResponse;
    return item;
}

fn replayCall(item: json.Value) !void {
    try only(item, &.{ "type", "id", "call_id", "name", "arguments", "status" });
    if (!is(item, "status", "completed") or
        (try text(item, "call_id")).len == 0 or
        (try text(item, "name")).len == 0)
    {
        return error.UnsupportedResponse;
    }
    _ = try text(item, "arguments");
}

fn replayReasoning(item: json.Value) !void {
    try only(item, &.{ "type", "id", "summary", "content", "encrypted_content", "status" });
    if (json.get(item, "status") != null and
        !is(item, "status", "completed"))
    {
        return error.UnsupportedResponse;
    }
    if ((try text(item, "encrypted_content")).len == 0) return error.UnsupportedResponse;
    // Responses may return optional reasoning content even when it is
    // empty. Validate its documented shape and retain the original item;
    // content is private replay material, not a public reasoning summary.
    if (json.get(item, "content")) |content| if (content != .null) {
        if (content != .array) return error.UnsupportedResponse;
        for (content.array.items) |part| {
            try only(part, &.{ "type", "text" });
            if (!is(part, "type", "reasoning_text")) return error.UnsupportedResponse;
            _ = try text(part, "text");
        }
    };
    const summary = try field(item, "summary");
    if (summary != .array) return error.UnsupportedResponse;
    for (summary.array.items) |part| {
        try only(part, &.{ "type", "text" });
        if (!is(part, "type", "summary_text")) return error.UnsupportedResponse;
        _ = try text(part, "text");
    }
}

fn replayMessage(item: json.Value) !void {
    try only(item, &.{ "type", "id", "status", "role", "content", "phase" });
    if (!is(item, "status", "completed") or
        !is(item, "role", "assistant"))
    {
        return error.UnsupportedResponse;
    }
    if (json.get(item, "phase")) |phase| if (phase != .null and !equal(
        try json.text(phase),
        "commentary",
    ) and !equal(
        try json.text(phase),
        "final_answer",
    )) return error.UnsupportedResponse;
    const content = try field(item, "content");
    if (content != .array or content.array.items.len == 0) return error.UnsupportedResponse;
    for (content.array.items) |part| {
        if (is(part, "type", "output_text")) {
            try only(part, &.{ "type", "text", "annotations", "logprobs" });
            _ = try text(part, "text");
            inline for (.{
                "annotations",
                "logprobs",
            }) |key| if (json.get(
                part,
                key,
            )) |annotations| {
                if (annotations != .array or
                    annotations.array.items.len != 0)
                {
                    return error.UnsupportedResponse;
                }
            };
        } else if (is(part, "type", "refusal")) {
            try only(part, &.{ "type", "refusal" });
            _ = try text(part, "refusal");
        } else return error.UnsupportedResponse;
    }
}

pub fn containsCredential(
    allocator: std.mem.Allocator,
    value: json.Value,
    token: []const u8,
) !bool {
    const Frame = struct {
        values: []const json.Value,
        keys: ?[]const []const u8 = null,
        index: usize = 0,
    };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    const root = [_]json.Value{value};
    try stack.append(allocator, .{ .values = &root });
    while (stack.items.len != 0) {
        const frame = &stack.items[stack.items.len - 1];
        if (frame.index == frame.values.len) {
            _ = stack.pop();
            continue;
        }
        const child = frame.values[frame.index];
        if (frame.keys) |keys| {
            if (std.mem.indexOf(u8, keys[frame.index], token) != null) return true;
        }
        frame.index += 1;
        switch (child) {
            .string => |bytes| if (std.mem.indexOf(u8, bytes, token) != null) {
                return true;
            },
            .array => |items| try stack.append(allocator, .{ .values = items.items }),
            .object => |fields| try stack.append(allocator, .{
                .values = fields.values(),
                .keys = fields.keys(),
            }),
            else => {},
        }
    }
    return false;
}
