const std = @import("std");
const horos = @import("horos");
const protean = @import("protean");
const invocation = @import("invocation.zig");
const a = horos.authoring;
const contracts = protean.contracts;
const inspection = protean.tools.textInspection;

const Chunk = contracts.Bytes(inspection.chunk_bytes);
const Count = struct { bytes: Chunk, index: u64, count: u64 };
const Versions = struct { left: [32]u8, right: [32]u8, index: u64 };
const Form = enum { primitive, bytewise };
const CountFunction = *const a.Function(a.Signature(a.Shape(Count).contract.product, a.Shape(u64)));
const VersionFunction = *const a.Function(a.Signature(
    a.Shape(Versions).contract.product,
    a.Shape(bool),
));

fn emitter(c: *a.Context) !inspection.Emit {
    return .{
        .c = c,
        .unit = try c.schema(void),
        .integer = try c.schema(u64),
        .failure = try c.literalFailure(void, {}),
    };
}

fn bytewiseCounter(e: inspection.Emit) !CountFunction {
    const c = e.c;
    const function = try c.function("count LF bytes", .{
        .bytes = try c.schema(Chunk),
        .index = e.integer,
        .count = e.integer,
    }, e.integer, &.{});
    const body = try c.body(function);
    const value = try body.parameter("bytes");
    const index = try body.parameter("index");
    const count = try body.parameter("count");
    const active = try body.branch();
    const ended = try body.branch();
    const byte = try active.blobByte(value, index);
    const missing = try active.caseOf(byte, "none");
    const present = try active.caseOf(byte, "some");
    const some = present.body();
    const next = try some.checkedAdd(index, try some.constant(u64, 1), e.failure);
    const newline = try some.branch();
    const ordinary = try some.branch();
    const yes = try newline.call(function, .{
        .bytes = value,
        .index = next,
        .count = try newline.checkedAdd(count, try newline.constant(u64, 1), e.failure),
    });
    const no = try ordinary.call(function, .{ .bytes = value, .index = next, .count = count });
    const counted = try some.conditional(
        try some.equal(present.payload(), try some.constant(u8, inspection.line_feed)),
        try newline.ret(yes),
        try ordinary.ret(no),
    );
    const selected = try active.match(byte, .{
        .none = try missing.fail(e.integer, try missing.body().constant(void, {})),
        .some = try present.ret(counted),
    });
    try c.define(function, try body.ret(try body.conditional(
        try body.less(index, try body.blobLength(value)),
        try active.ret(selected),
        try ended.ret(count),
    )));
    return function;
}

fn versionFunction(e: inspection.Emit) !VersionFunction {
    const version = try e.c.schema([32]u8);
    return e.c.function("compare versions", .{
        .left = version,
        .right = version,
        .index = e.integer,
    }, try e.c.schema(bool), &.{});
}

fn primitiveVersions(e: inspection.Emit) !VersionFunction {
    const function = try versionFunction(e);
    const body = try e.c.body(function);
    try e.c.define(function, try body.ret(try body.equal(
        try body.parameter("left"),
        try body.parameter("right"),
    )));
    return function;
}

fn bytewiseVersions(e: inspection.Emit) !VersionFunction {
    const c = e.c;
    const boolean = try c.schema(bool);
    const function = try versionFunction(e);
    const body = try c.body(function);
    const left = try body.parameter("left");
    const right = try body.parameter("right");
    const index = try body.parameter("index");
    const active = try body.branch();
    const ended = try body.branch();
    const l = try active.sequenceGet(left, index);
    const l_none = try active.caseOf(l, "none");
    const l_some = try active.caseOf(l, "some");
    const r = try l_some.body().sequenceGet(right, index);
    const r_none = try l_some.body().caseOf(r, "none");
    const r_some = try l_some.body().caseOf(r, "some");
    const same = try r_some.body().branch();
    const different = try r_some.body().branch();
    const next = try same.call(function, .{
        .left = left,
        .right = right,
        .index = try same.checkedAdd(index, try same.constant(u64, 1), e.failure),
    });
    const compared = try r_some.body().conditional(
        try r_some.body().equal(l_some.payload(), r_some.payload()),
        try same.ret(next),
        try different.ret(try different.constant(bool, false)),
    );
    const right_match = try l_some.body().match(r, .{
        .none = try r_none.fail(boolean, try r_none.body().constant(void, {})),
        .some = try r_some.ret(compared),
    });
    const left_match = try active.match(l, .{
        .none = try l_none.fail(boolean, try l_none.body().constant(void, {})),
        .some = try l_some.ret(right_match),
    });
    try c.define(function, try body.ret(try body.conditional(
        try body.less(index, try body.constant(u64, 32)),
        try active.ret(left_match),
        try ended.ret(try ended.constant(bool, true)),
    )));
    return function;
}

const Subject = enum { count, versions };

fn prepare(
    allocator: std.mem.Allocator,
    comptime subject: Subject,
    form: Form,
) !invocation.Program {
    var builder = horos.source.Builder.init(allocator);
    defer builder.deinit();
    const c = try a.Context.init(&builder);
    const e = try emitter(c);
    const module = switch (subject) {
        .count => switch (form) {
            .primitive => try c.module(try inspection.counter(e), e.unit),
            .bytewise => try c.module(try bytewiseCounter(e), e.unit),
        },
        .versions => switch (form) {
            .primitive => try c.module(try primitiveVersions(e), e.unit),
            .bytewise => try c.module(try bytewiseVersions(e), e.unit),
        },
    };
    var compiled = try horos.program.compile(allocator, module);
    defer compiled.deinit();
    const length = try horos.data.program_image.encodedLength(compiled.image());
    const bytes = try allocator.alloc(u8, length);
    defer allocator.free(bytes);
    _ = try horos.data.program_image.encode(allocator, compiled.image(), bytes);
    return invocation.Program.init(allocator, bytes);
}

fn run(
    comptime Result: type,
    allocator: std.mem.Allocator,
    program: *const invocation.Program,
    args: anytype,
) !?Result {
    const input = try contracts.encodeOwned(@TypeOf(args), allocator, args);
    defer allocator.free(input);
    var execution = try invocation.Execution.start(program, allocator, input);
    defer execution.deinit();
    const arena = execution.arena.allocator();
    const published = try program.host.publish(
        execution.resident,
        .{ .encoded = arena },
        .none,
        .{ .checkpoint = .inline_state },
    );
    const output = try horos.data.invocation.decode(
        horos.data.invocation.Outcome,
        arena,
        published.outcome.encoded,
    );
    switch (output.value) {
        .completed => |bytes| {
            var decoded = try contracts.decodeOwned(Result, allocator, bytes);
            defer decoded.deinit();
            return decoded.value;
        },
        .failed => return null,
        else => return error.UnexpectedOutcome,
    }
}

fn lineFeeds(bytes: []const u8, index: u64, count: u64) u64 {
    if (index > bytes.len) return count;
    return count + std.mem.count(u8, bytes[@intCast(index)..], &.{inspection.line_feed});
}

fn generatedChunk(random: std.Random, buffer: []u8) []u8 {
    const length = random.uintAtMost(usize, buffer.len);
    const density = random.uintAtMost(u8, 4);
    for (buffer[0..length]) |*byte| {
        const feed = random.uintLessThan(u8, 4) < density;
        byte.* = if (feed) inspection.line_feed else random.int(u8);
    }
    return buffer[0..length];
}

test "native_owner_tests. guest line-feed spans count what the byte loop counted" {
    const allocator = std.testing.allocator;
    var primitive = try prepare(allocator, .count, .primitive);
    defer primitive.deinit();
    var bytewise = try prepare(allocator, .count, .bytewise);
    defer bytewise.deinit();
    var prng = std.Random.DefaultPrng.init(0x6c66_7370_616e);
    const random = prng.random();
    var buffer: [inspection.chunk_bytes]u8 = undefined;
    for (0..96) |case| {
        const bytes = generatedChunk(random, &buffer);
        const index = if (case % 8 == 0) bytes.len else random.uintAtMost(u64, bytes.len);
        const count = random.uintLessThan(u64, 1 << 32);
        const args: Count = .{ .bytes = .{ .bytes = bytes }, .index = index, .count = count };
        const expected = lineFeeds(bytes, index, count);
        try std.testing.expectEqual(@as(?u64, expected), try run(u64, allocator, &bytewise, args));
        try std.testing.expectEqual(@as(?u64, expected), try run(u64, allocator, &primitive, args));
    }
}

test "native_owner_tests. one guest equal compares versions as the element loop did" {
    const allocator = std.testing.allocator;
    var primitive = try prepare(allocator, .versions, .primitive);
    defer primitive.deinit();
    var bytewise = try prepare(allocator, .versions, .bytewise);
    defer bytewise.deinit();
    var prng = std.Random.DefaultPrng.init(0x7665_7273);
    const random = prng.random();
    for (0..48) |case| {
        var left: [32]u8 = undefined;
        random.bytes(&left);
        var right = left;
        const flip = random.intRangeAtMost(u8, 1, 255);
        if (case % 3 != 0) right[random.uintLessThan(usize, 32)] ^= flip;
        const args: Versions = .{ .left = left, .right = right, .index = 0 };
        const expected = std.mem.eql(u8, &left, &right);
        const old = try run(bool, allocator, &bytewise, args);
        const new = try run(bool, allocator, &primitive, args);
        try std.testing.expectEqual(@as(?bool, expected), old);
        try std.testing.expectEqual(@as(?bool, expected), new);
    }
}

const InspectionGuest = struct {
    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const allocator = b.arena.child_allocator;
        const object = try inspection.emit(allocator);
        defer allocator.free(object);
        const subject = try c.schema(inspection.Subject);
        const unit = try c.schema(void);
        const read = try a.interop.operationId(c.author, try c.external(
            inspection.read_identity,
            try c.schema(inspection.Read),
            try c.schema(inspection.Reply),
            .read,
        ));
        const close = try a.interop.operationId(c.author, try c.external(
            inspection.close_identity,
            subject,
            unit,
            .read,
        ));
        const tool = try protean.tools.declareCompiled(c, .{
            .instance = "text",
            .object = object,
            .entry = "inspect",
            .identity = inspection.name,
            .payload = try a.interop.schemaId(c.author, subject),
            .result = try a.interop.schemaId(c.author, try c.schema(inspection.Result)),
            .effects = &.{
                .{ .symbol = "read", .effect = read },
                .{ .symbol = "close", .effect = close },
            },
        });
        const main = try b.declare(&.{tool.payload}, tool.result, &.{ read, close }, &.{});
        const input = try b.reference(b.parameter(main, 0));
        try b.define(main, try protean.tools.perform(c, tool, input));
        return b.module(main, try a.interop.schemaId(c.author, unit));
    }
};

fn answerInspection(
    session: *invocation.Execution,
    identity: []const u8,
    expected: anytype,
    reply: anytype,
) !void {
    const protocol = horos.data.invocation;
    const allocator = session.arena.allocator();
    const outcome = try session.run(std.math.maxInt(u64));
    try std.testing.expect(outcome == .requested);
    var request = try protocol.decode(protocol.Request, allocator, outcome.requested.request);
    defer request.deinit();
    try std.testing.expectEqualStrings(identity, request.value.binding.semantic_identity);
    const payload = try contracts.encodeOwned(@TypeOf(expected), allocator, expected);
    try std.testing.expectEqualSlices(u8, payload, request.value.binding.payload);
    session.control = .{ .reply = try protocol.encodeOwned(protocol.Result, allocator, .{
        .request_identity = request.value.request_identity,
        .value = try contracts.encodeOwned(@TypeOf(reply), allocator, reply),
    }) };
}

test "native_owner_tests. emitted inspection checks every version byte and closes the subject" {
    const allocator = std.testing.allocator;
    var compiled = try protean.compile(allocator, protean.system(.{
        .InitialArgs = inspection.Subject,
        .Result = inspection.Result,
        .Failure = void,
        .application = InspectionGuest,
    }));
    defer compiled.deinit();
    const bytes = try compiled.encode(allocator);
    defer allocator.free(bytes);
    var program = try invocation.Program.init(allocator, bytes);
    defer program.deinit();
    const subject: inspection.Subject = .{
        .name = .{ .bytes = "sample" },
        .version = "0123456789abcdefghijklmnopqrstuv".*,
        .length = 4,
    };
    const input = try contracts.encodeOwned(inspection.Subject, allocator, subject);
    defer allocator.free(input);
    const read: inspection.Read = .{
        .subject = subject,
        .offset = 0,
        .maximum = inspection.chunk_bytes,
    };
    for (0..subject.version.len + 1) |case| {
        var session = try invocation.Execution.start(&program, allocator, input);
        defer session.deinit();
        var version = subject.version;
        if (case != 0) version[case - 1] ^= 0x80;
        const reply: inspection.Reply = .{ .chunk = .{
            .version = version,
            .offset = 0,
            .bytes = .{ .bytes = "a\nb\n" },
            .eof = true,
        } };
        try answerInspection(&session, inspection.read_identity, read, reply);
        try answerInspection(&session, inspection.close_identity, subject, {});
        const outcome = try session.run(std.math.maxInt(u64));
        try std.testing.expect(outcome == .completed);
        var result = try contracts.decodeOwned(inspection.Result, allocator, outcome.completed);
        defer result.deinit();
        const expected: inspection.Result = if (case == 0)
            .{ .ok = .{ .bytes = 4, .newlines = 2 } }
        else
            .invalid_reply;
        try std.testing.expectEqual(expected, result.value);
    }
}
