//! Frozen compiler work for the existing acquisition slot. No Store or Resident
//! crosses the worker boundary; only the owner can publish program custody.
const std = @import("std");
const jobs = @import("protean_jobs");
const RefusalScope = @import("kosmos").Scope;
const c = @import("protean_contracts");
const construction = @import("program_construction.zig");
const registry = @import("registry.zig");
const kosmos = @import("kosmos");
const data = @import("horos_data");
const state = @import("state.zig");
const CompilerFact = @import("tasks/types.zig").CompilerFact;
const releaseRuntime = @import("tasks/types.zig").releaseRuntime;

pub const ProgramInput = struct {
    source: c.Bytes(null),
    kind: c.workspace.SourceKind,
    catalog: ?c.Bytes(null),
    exposures: c.Vector(c.workspace.Exposure, null),
    controller: ?c.controller.Contract = null,
};
pub const DeriveInput = struct {
    ancestor: c.Bytes(null),
    guest: c.Bytes(null),
    program: state.Digest,
    proposal: c.Bytes(null),
    producer: ?state.Reference,
    root: state.Digest,
    checker: state.Name,
    subject: c.workspace.SemanticTarget,
    basis: @import("workspace_state.zig").ReadObservation,
};
pub const ValidateInput = struct {
    ancestor: c.Bytes(null),
    candidate: c.Bytes(null),
    image: c.Bytes(null),
    candidate_ref: state.Reference,
    program: state.Digest,
    guest: state.Reference,
    root: state.Digest,
    checker: state.Name,
};
pub const Input = union(enum) {
    program: ProgramInput,
    derive: DeriveInput,
    validate: ValidateInput,
};
pub const Compiled = struct {
    image: c.Bytes(null),
    interface: c.tool_construction.Interface,
    ports: c.Vector(construction.PortInterface, null),
    controller: ?c.controller.Descriptor = null,
    compiler_nanoseconds: u64 = 0,
};
pub const Rejection = struct {
    code: c.Utf8,
    phase: c.Utf8,
    function: ?u64,
    term: ?u64,
    value: ?u64,
    compiler_nanoseconds: u64 = 0,
};
pub const ContinuationDiagnostic = struct {
    domain: enum { source, target },
    detail: data.admission.ContinuationDiagnostic,
    block: ?u64,
    schema: ?u64,
};
pub const Output = union(enum) {
    compiled: Compiled,
    rejected: Rejection,
    derived: struct { artifact: c.Bytes(null), compiler_nanoseconds: u64 = 0 },
    validation: struct {
        outcome: c.workspace.ValidationOutcome,
        code: c.Utf8,
        compiler_nanoseconds: u64 = 0,
    },
    rejected_contract: struct {
        rejection: Rejection,
        continuation: ContinuationDiagnostic,
        compiler_nanoseconds: u64 = 0,
    },

    pub fn rejection(self: Output) ?Rejection {
        return switch (self) {
            .rejected => |failure| failure,
            .rejected_contract => |failure| blk: {
                var result = failure.rejection;
                result.compiler_nanoseconds = failure.compiler_nanoseconds;
                break :blk result;
            },
            else => null,
        };
    }
};

pub const DecodedOutput = struct {
    arena: std.heap.ArenaAllocator,
    value: Output,
    reason: ?c.Utf8,

    pub fn deinit(self: *DecodedOutput) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn decodeOutput(a: std.mem.Allocator, bytes: []const u8) !DecodedOutput {
    var consumed: usize = 0;
    var decoded = try c.decodePrefixOwned(Output, a, bytes, &consumed);
    errdefer decoded.deinit();
    const reason: ?c.Utf8 = if (consumed == bytes.len) null else blk: {
        const code = switch (decoded.value) {
            .rejected => |r| r.code,
            .validation => |v| if (v.outcome == .validated) return error.InvalidArchive else v.code,
            else => return error.InvalidArchive,
        };
        try kosmos.Report.validate(code.bytes, true);
        var text = try c.decodeBorrowed(c.Utf8, a, bytes[consumed..]);
        defer text.deinit();
        break :blk .{ .bytes = try decoded.arena.allocator().dupe(u8, text.value.bytes) };
    };
    return .{ .arena = decoded.arena, .value = decoded.value, .reason = reason };
}

pub fn decodable(a: std.mem.Allocator, bytes: []const u8) !bool {
    var output = decodeOutput(a, bytes) catch |err| {
        if (err == error.OutOfMemory) return err;
        return false;
    };
    output.deinit();
    return true;
}

fn encodeOutput(a: std.mem.Allocator, output: Output, reason: ?[]const u8) ![]u8 {
    const detail = reason orelse return c.encodeOwned(Output, a, output);
    const Report = struct { output: Output, reason: c.Utf8 };
    return c.encodeOwned(Report, a, .{ .output = output, .reason = .{ .bytes = detail } });
}

pub fn run(ctx: registry.Context, bytes: []const u8) ![]u8 {
    return runObserved(ctx, bytes, jobs.no_probe);
}

pub fn runObserved(ctx: registry.Context, bytes: []const u8, probe: jobs.Probe) ![]u8 {
    try ctx.checkCancellation();
    var input = try c.decodeOwned(Input, ctx.allocator, bytes);
    defer input.deinit();
    switch (input.value) {
        .program => |program| return runProgram(ctx, program),
        .derive => |proposal| return runDerive(ctx, proposal),
        .validate => |candidate| return runValidate(ctx, candidate, probe),
    }
}

pub fn validatedRuntime(
    a: std.mem.Allocator,
    prepared: []const u8,
    response: []const u8,
) !?CompilerFact {
    var input = try c.decodeOwned(Input, a, prepared);
    defer input.deinit();
    const selected = switch (input.value) {
        .validate => |value| value,
        .program, .derive => return null,
    };
    var output = try decodeOutput(a, response);
    defer output.deinit();
    if (output.value != .validation) return null;
    if (output.value.validation.outcome != .validated) return null;
    const content = @import("store.zig").Content;
    return .derivedRuntime(
        content.of(selected.candidate.bytes).reference,
        content.of(selected.ancestor.bytes).reference,
        selected.checker.bytes,
    );
}

fn runProgram(ctx: registry.Context, input: ProgramInput) ![]u8 {
    var diagnostic: construction.Diagnostic = .{};
    const started = std.Io.Clock.awake.now(ctx.io);
    var refusal: RefusalScope = .{};
    var built = refusal.run(compile, .{ ctx, input, &diagnostic }) catch |err| {
        if (err == error.Canceled or err == error.OutOfMemory) return err;
        const failure = refusal.caught(err);
        var rejection: Rejection = .{
            .code = .{ .bytes = failure.name() },
            .phase = .{ .bytes = @tagName(diagnostic.phase) },
            .function = diagnostic.source.function,
            .term = diagnostic.source.term,
            .value = diagnostic.source.value,
        };
        const duration = elapsed(ctx.io, started);
        if (diagnostic.source.continuation orelse diagnostic.source.target.continuation) |detail|
            return c.encodeOwned(Output, ctx.allocator, .{ .rejected_contract = .{
                .rejection = rejection,
                .continuation = .{
                    .domain = if (diagnostic.source.continuation != null) .source else .target,
                    .detail = detail,
                    .block = diagnostic.source.target.block,
                    .schema = diagnostic.source.target.schema,
                },
                .compiler_nanoseconds = duration,
            } });
        rejection.compiler_nanoseconds = duration;
        return encodeOutput(ctx.allocator, .{ .rejected = rejection }, failure.reason);
    };
    defer built.deinit();
    try ctx.checkCancellation();
    return c.encodeOwned(Output, ctx.allocator, .{ .compiled = .{
        .image = .{ .bytes = built.image },
        .interface = built.interface,
        .ports = .{ .items = built.ports },
        .controller = built.controller,
        .compiler_nanoseconds = elapsed(ctx.io, started),
    } });
}

fn elapsed(io: std.Io, started: std.Io.Timestamp) u64 {
    return std.math.cast(
        u64,
        @max(0, std.Io.Clock.awake.now(io).nanoseconds - started.nanoseconds),
    ) orelse std.math.maxInt(u64);
}

fn compile(
    ctx: registry.Context,
    input: ProgramInput,
    diagnostic: *construction.Diagnostic,
) !construction.Built {
    if (input.controller) |contract| {
        if (input.kind != .source_records or
            input.catalog != null or
            input.exposures.items.len != 0)
            return error.InvalidConstruction;
        return construction.buildController(
            ctx.allocator,
            input.source.bytes,
            contract,
            ctx.cancellation,
            diagnostic,
        );
    }
    if (input.kind == .source_records) {
        if (input.catalog != null) return error.InvalidConstruction;
        return construction.buildExposed(
            ctx.allocator,
            input.source.bytes,
            input.exposures.items,
            ctx.cancellation,
            diagnostic,
        );
    }
    if (input.kind == .source_derivation) {
        if (input.catalog != null) return error.InvalidConstruction;
        return construction.buildDerived(
            ctx.allocator,
            input.source.bytes,
            input.exposures.items,
            ctx.cancellation,
            diagnostic,
        );
    }
    diagnostic.phase = .authority;
    if (input.exposures.items.len != 0) return error.InvalidExposure;
    const catalog = input.catalog orelse return error.UnavailableCatalog;
    diagnostic.phase = .compilation;
    return construction.buildComponent(ctx.allocator, catalog.bytes, input.source.bytes);
}

fn runDerive(ctx: registry.Context, input: DeriveInput) ![]u8 {
    const started = std.Io.Clock.awake.now(ctx.io);
    var refusal: RefusalScope = .{};
    const bytes = refusal.run(derive, .{ ctx, input }) catch |err| {
        if (err == error.Canceled or err == error.OutOfMemory) return err;
        const failure = refusal.caught(err);
        return encodeOutput(ctx.allocator, .{ .rejected = .{
            .code = .{ .bytes = failure.name() },
            .phase = .{ .bytes = "construction" },
            .function = null,
            .term = null,
            .value = null,
            .compiler_nanoseconds = elapsed(ctx.io, started),
        } }, failure.reason);
    };
    defer ctx.allocator.free(bytes);
    return c.encodeOwned(Output, ctx.allocator, .{ .derived = .{
        .artifact = .{ .bytes = bytes },
        .compiler_nanoseconds = elapsed(ctx.io, started),
    } });
}

pub fn inspectionHost(a: std.mem.Allocator, checks: *kosmos.Checks) !*kosmos.Host {
    const capacities: kosmos.Host.Capacities = .{ .prepared = 0, .resident = 0, .runtime = 2 };
    return kosmos.Host.createWithChecks(a, capacities, checks);
}

pub fn destroyHost(host: *kosmos.Host) void {
    host.destroy() catch |err| {
        std.debug.panic("worker host destruction failed: {s}", .{@errorName(err)});
    };
}

fn admit(host: *kosmos.Host, a: std.mem.Allocator, bytes: []const u8) !kosmos.RuntimeArtifact {
    return host.admitRuntime(a, bytes, @import("store.zig").digest(bytes));
}

fn derive(ctx: registry.Context, input: DeriveInput) ![]u8 {
    const a = ctx.allocator;
    try ctx.checkCancellation();
    const host = try inspectionHost(a, ctx.checks);
    defer destroyHost(host);
    const ancestor = try admit(host, a, input.ancestor.bytes);
    const root = try host.approvedRootIdentity(ancestor);
    if (!c.eql(root, input.root))
        return error.InvalidRuntime;
    var proposal = try @import("source_records.zig").decodeRecord(
        construction.CandidateDocument,
        a,
        input.proposal.bytes,
    );
    defer proposal.deinit();
    if (proposal.value.version != 1) return error.UnsupportedVersion;
    const bytes = try host.deriveRecord(
        ancestor,
        a,
        input.guest.bytes,
        proposal.value.proposal,
        .{},
    );
    errdefer a.free(bytes);
    try ctx.checkCancellation();
    return bytes;
}

fn runValidate(ctx: registry.Context, input: ValidateInput, probe: jobs.Probe) ![]u8 {
    const started = std.Io.Clock.awake.now(ctx.io);
    var refusal: RefusalScope = .{ .capture_allocation = true };
    var code: []const u8 = "";
    var outcome: c.workspace.ValidationOutcome = .validated;
    refusal.run(validate, .{ ctx, input, probe }) catch |err| {
        code = refusal.caught(err).name();
        outcome = switch (@as(anyerror, err)) {
            error.OutOfMemory, error.Capacity, error.Limit => .resource_exhausted,
            error.Canceled => .interrupted,
            error.Unsupported => .unsupported_relation,
            error.ArtifactUnavailable => .unavailable_dependency,
            else => .rejected,
        };
    };
    return encodeOutput(ctx.allocator, .{ .validation = .{
        .outcome = outcome,
        .code = .{ .bytes = code },
        .compiler_nanoseconds = elapsed(ctx.io, started),
    } }, refusal.reason);
}

fn validate(ctx: registry.Context, input: ValidateInput, probe: jobs.Probe) !void {
    const a = ctx.allocator;
    try ctx.checkCancellation();
    const host = try inspectionHost(a, ctx.checks);
    defer destroyHost(host);
    const ancestor = try admit(host, a, input.ancestor.bytes);
    const candidate = try admit(host, a, input.candidate.bytes);
    const manifest = try host.runtimeManifest(candidate, a);
    defer a.free(manifest.text);
    const root = try host.approvedRootIdentity(ancestor);
    if (!c.eql(root, input.root) or
        !std.mem.eql(u8, manifest.policy, input.checker.bytes))
    {
        return error.InvalidRuntime;
    }
    try host.validateRuntimeAgainst(candidate, ancestor, a, .{});
    try ctx.checkCancellation();
    if (comptime @import("builtin").is_test) probe.pass(.building);
    warmPlan(a, ctx.checks, input.image.bytes, input.candidate.bytes);
}

pub fn warmPlan(
    a: std.mem.Allocator,
    checks: *kosmos.Checks,
    image: []const u8,
    code: []const u8,
) void {
    sharePlan(a, checks, image, code) catch return;
}

fn sharePlan(
    a: std.mem.Allocator,
    checks: *kosmos.Checks,
    image: []const u8,
    code: []const u8,
) !void {
    const capacities: kosmos.Host.Capacities = .{ .prepared = 1, .resident = 0, .runtime = 1 };
    const host = try kosmos.Host.createWithChecks(a, capacities, checks);
    defer destroyHost(host);
    const runtime = try admit(host, a, code);
    defer releaseRuntime(host, runtime);
    const prepared = try host.prepareWithRuntime(a, image, runtime, .{});
    try host.releasePrepared(prepared);
}

test "record only a propagated Kosmos refusal in the active workspace scope" {
    const Probe = struct {
        fn invalid() !void {
            _ = try kosmos.Capsule.read(std.testing.allocator, "");
        }
        fn recovered() !void {
            invalid() catch return error.InvalidInput;
        }
        fn nested() !void {
            {
                const prior = RefusalScope.exchange(null);
                defer _ = RefusalScope.exchange(prior);
                try std.testing.expectError(error.InvalidInput, invalid());
            }
            var inner: RefusalScope = .{};
            try std.testing.expectError(error.InvalidInput, inner.run(invalid, .{}));
            try std.testing.expect(inner.reason != null);
            return invalid();
        }
    };
    var scope: RefusalScope = .{};
    try std.testing.expectError(error.InvalidInput, scope.run(Probe.nested, .{}));
    try std.testing.expectEqualStrings(kosmos.Diagnostics.refusal(), scope.reason.?);
    try std.testing.expectError(error.InvalidInput, scope.run(Probe.recovered, .{}));
    try std.testing.expect(scope.reason == null);
    try std.testing.expectError(error.InvalidInput, Probe.invalid());
}

test "semantic derivation distinguishes cancellation and stable refusal from diagnostic text" {
    const a = std.testing.allocator;
    var cancelled = std.atomic.Value(bool).init(true);
    const checks = try kosmos.Checks.create(
        @import("protean_evaluator").check_capacities,
    );
    defer checks.release();
    const authority: registry.Authority = .{
        .grants = &.{},
        .principal = "test",
        .tenant = "test",
    };
    const ctx: registry.Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .authority = &authority,
        .task_id = "test",
        .profile = "test",
        .environment = null,
        .checks = checks,
        .cancellation = &cancelled,
    };
    const input: DeriveInput = .{
        .ancestor = .{ .bytes = "" },
        .guest = .{ .bytes = "" },
        .program = @splat(0),
        .proposal = .{ .bytes = "" },
        .producer = null,
        .root = @splat(0),
        .checker = .{ .bytes = "test" },
        .subject = .{ .controller = .{ .cut = .{ .epoch = 0, .execution_revision = 0 } } },
        .basis = .immutable,
    };
    try std.testing.expectError(error.Canceled, runDerive(ctx, input));
    cancelled.store(false, .release);
    const bytes = try runDerive(ctx, input);
    defer a.free(bytes);
    var saved = try decodeOutput(a, bytes);
    defer saved.deinit();
    try std.testing.expectEqualStrings("InvalidInput", saved.value.rejected.code.bytes);
    try std.testing.expect(saved.reason.?.bytes.len > 0);
    const host = try inspectionHost(a, checks);
    defer destroyHost(host);
    try std.testing.expectError(error.InvalidInput, admit(host, a, ""));
    try std.testing.expectEqualStrings(kosmos.Diagnostics.refusal(), saved.reason.?.bytes);
    const revised = try encodeOutput(a, saved.value, "another diagnostic");
    defer a.free(revised);
    var replayed = try decodeOutput(a, revised);
    defer replayed.deinit();
    try std.testing.expectEqualDeep(saved.value, replayed.value);
}

test "construction worker preserves continuation details and prior rejection encoding" {
    const a = std.testing.allocator;
    const source = @import("horos").source;
    var builder = source.Builder.init(a);
    defer builder.deinit();
    const original = try source.examples.logicalBranching(&builder);
    const valid_bytes = try constructionTestOutput(a, original);
    defer a.free(valid_bytes);
    var valid_output = try c.decodeOwned(Output, a, valid_bytes);
    defer valid_output.deinit();
    try std.testing.expectEqual(.compiled, std.meta.activeTag(valid_output.value));
    var module = original;
    const schemas = try a.dupe(data.program.Schema, original.schemas);
    defer a.free(schemas);
    module.schemas = schemas;
    const token = token: {
        for (module.handlers) |handler| for (handler.clauses) |clause| {
            if (schemas[@intCast(clause.resumption)].internal.resumption.use == .multi)
                break :token clause.resumption;
        };
        return error.MissingResumption;
    };
    schemas[@intCast(token)].internal.resumption.use = .reusable;
    try std.testing.expectEqual(.multi, original.schemas[@intCast(token)].internal.resumption.use);
    const admitted_schemas = try data.admission.schemas(a, module.schemas);
    defer a.free(admitted_schemas.minimum);
    defer a.free(admitted_schemas.exportable);
    const bytes = try constructionTestOutput(a, module);
    defer a.free(bytes);
    var output = try c.decodeOwned(Output, a, bytes);
    defer output.deinit();
    try std.testing.expectEqual(.rejected_contract, std.meta.activeTag(output.value));
    try std.testing.expectEqualStrings("InvalidEffect", output.value.rejection().?.code.bytes);
    try std.testing.expectEqual(.use, output.value.rejected_contract.continuation.detail.dimension);
    try std.testing.expectEqual(.target, output.value.rejected_contract.continuation.domain);
    try std.testing.expectEqual(token, output.value.rejected_contract.continuation.schema.?);
    const Previous = union(enum) {
        compiled: Compiled,
        rejected: Rejection,
        derived: @FieldType(Output, "derived"),
        validation: @FieldType(Output, "validation"),
    };
    const rejection = output.value.rejection().?;
    const previous = try c.encodeOwned(Previous, a, .{ .rejected = rejection });
    defer a.free(previous);
    const current = try c.encodeOwned(Output, a, .{ .rejected = rejection });
    defer a.free(current);
    try std.testing.expectEqualSlices(u8, previous, current);
}

fn constructionTestOutput(a: std.mem.Allocator, module: @import("horos").source.Module) ![]u8 {
    const text = try @import("source_records.zig").encode(a, module);
    defer a.free(text);
    const checks = try kosmos.Checks.create(
        @import("protean_evaluator").check_capacities,
    );
    defer checks.release();
    const authority: registry.Authority = .{
        .grants = &.{},
        .principal = "test",
        .tenant = "test",
    };
    return runProgram(.{
        .allocator = a,
        .io = std.testing.io,
        .authority = &authority,
        .task_id = "test",
        .profile = "test",
        .environment = null,
        .checks = checks,
    }, .{
        .source = .{ .bytes = text },
        .kind = .source_records,
        .catalog = null,
        .exposures = .{ .items = &.{} },
    });
}
