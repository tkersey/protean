//! Verification-only source emission and read-only clone-phase inspection.
//! The full invocation/source-oracle peer remains in workspace_semantics.zig.
const std = @import("std");
const horos = @import("horos");
const native = @import("protean_native");
const kosmos = @import("kosmos");

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const mode = args.next() orelse return error.MissingMode;
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (std.mem.eql(u8, mode, "mobility")) {
        try emitMobility(a, &output.interface);
    } else if (std.mem.eql(u8, mode, "specialized-policy")) {
        try emitSpecializedPolicy(init, a, &args, &output.interface);
    } else if (std.mem.eql(u8, mode, "controller-converter")) {
        try emitControllerConverter(init, a, &args, &output.interface);
    } else if (std.mem.eql(u8, mode, "capsule-artifact")) {
        try emitCapsuleArtifact(init, a, &args, &output.interface);
    } else if (std.mem.eql(u8, mode, "capsule-phase")) {
        try emitCapsulePhase(init, a, &args, &output.interface);
    } else return error.InvalidMode;
    try output.interface.flush();
}

fn emitMobility(a: std.mem.Allocator, output: *std.Io.Writer) !void {
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const module = try @import("runtime_mobility_source.zig").build(&builder);
    const transport = try native.source_records.encode(a, module);
    try output.writeAll(try std.json.Stringify.valueAlloc(a, .{ .transport = transport }, .{}));
}

fn emitSpecializedPolicy(
    init: std.process.Init,
    a: std.mem.Allocator,
    args: *std.process.Args.Iterator,
    output: *std.Io.Writer,
) !void {
    const compiler_allocator = init.gpa;
    const kind = args.next() orelse return error.MissingKind;
    const source_path = args.next() orelse return error.MissingSource;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, source_path, a, .unlimited);
    var diagnostic: native.program_construction.Diagnostic = .{};
    var built = if (std.mem.eql(u8, kind, "component-recipe")) blk: {
        const catalog_path = args.next() orelse return error.MissingCatalog;
        const catalog = try std.Io.Dir.cwd().readFileAlloc(init.io, catalog_path, a, .unlimited);
        break :blk try native.program_construction.buildComponent(
            compiler_allocator,
            catalog,
            text,
        );
    } else if (std.mem.eql(u8, kind, "mobility"))
        try native.program_construction.buildExposed(compiler_allocator, text, &.{
            .{ .effect = 0, .class = .observation },
            .{ .effect = 1, .class = .input },
            .{ .effect = 2, .class = .observation },
        }, null, &diagnostic)
    else
        return error.InvalidKind;
    defer built.deinit();
    const host = try peerHost(compiler_allocator);
    defer destroyHost(host);
    const packaged = try host.prepare(compiler_allocator, built.image, kosmos.default_realization);
    const manifest = try host.runtimeManifest(
        try host.retainRuntime(packaged),
        compiler_allocator,
    );
    defer compiler_allocator.free(manifest.text);
    const bytes = try kosmos.Compiler.compile(compiler_allocator, built.image, .{
        .horos_package = manifest.horos_package,
        .hooks = .{ .control = false, .storage = false },
    });
    defer compiler_allocator.free(bytes);
    const identity = native.evaluator.referenceOf(bytes).digest;
    const selected = try host.admitRuntime(compiler_allocator, bytes, identity);
    try host.validateRuntime(selected, compiler_allocator);
    const root = try host.approvedRootIdentity(selected);
    try output.print("{{\"roots\":[\"{s}\"],\"checkers\":[\"{s}\"],\"guard\":false}}", .{
        std.fmt.bytesToHex(root, .lower),
        kosmos.Compiler.checker_identity,
    });
}

fn emitControllerConverter(
    init: std.process.Init,
    a: std.mem.Allocator,
    args: *std.process.Args.Iterator,
    output: *std.Io.Writer,
) !void {
    const source_path = args.next() orelse return error.MissingSource;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, source_path, a, .unlimited);
    var original = try native.source_records.decode(a, bytes);
    defer original.deinit();
    const module = original.module;
    const entry = module.functions[@intCast(module.entry)];
    const input = module.variables[@intCast(entry.parameters[0])];
    var schema = try @import("horos_data").schema.canonicalize(
        a,
        module.schemas,
        module.schemas[@intCast(input)].product[1],
    );
    defer schema.deinit();
    const private = schema.descriptor.root;
    const carry = schema.descriptor.types[@intCast(private)].sum[1];
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    try builder.schemas.appendSlice(builder.allocator(), schema.descriptor.types);
    const view = try @import("protean_contracts").schema(
        @import("protean_contracts").controller.OwnerView,
        &builder,
    );
    const converter_input = try builder.schema(.{ .product = &.{ carry, view } });
    const converter = try builder.declare(&.{converter_input}, private, &.{}, &.{});
    const retained = try builder.primitive(
        carry,
        .field,
        &.{try builder.reference(builder.parameter(converter, 0))},
        0,
    );
    try builder.define(
        converter,
        try builder.pure(try builder.primitive(private, .variant, &.{retained}, 1)),
    );
    try output.writeAll(
        try native.source_records.encode(a, builder.module(converter, try builder.scalar(void))),
    );
}

fn emitCapsuleArtifact(
    init: std.process.Init,
    a: std.mem.Allocator,
    args: *std.process.Args.Iterator,
    output: *std.Io.Writer,
) !void {
    const capsule_path = args.next() orelse return error.MissingCapsule;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, capsule_path, a, .unlimited);
    const artifact = (try kosmos.Capsule.read(a, bytes)).record.artifact;
    try output.print("{{\"digest\":\"{s}\",\"bytes\":{d}}}", .{
        std.fmt.bytesToHex(artifact.digest, .lower),
        artifact.bytes,
    });
}

fn emitCapsulePhase(
    init: std.process.Init,
    a: std.mem.Allocator,
    args: *std.process.Args.Iterator,
    output: *std.Io.Writer,
) !void {
    const runtime_path = args.next() orelse return error.MissingRuntime;
    const capsule_path = args.next() orelse return error.MissingCapsule;
    try capsulePhase(a, init.io, runtime_path, capsule_path, output);
}

/// Inspect immutable published objects without a restore verifier or authority.
pub fn capsulePhase(
    a: std.mem.Allocator,
    io: std.Io,
    runtime_path: []const u8,
    capsule_path: []const u8,
    output: *std.Io.Writer,
) !void {
    const runtime_bytes = try std.Io.Dir.cwd().readFileAlloc(io, runtime_path, a, .unlimited);
    const capsule_bytes = try std.Io.Dir.cwd().readFileAlloc(io, capsule_path, a, .unlimited);
    var runtime = try Runtime.init(a, runtime_bytes);
    defer runtime.deinit();
    const envelope = try kosmos.Capsule.read(a, capsule_bytes);
    if (envelope.record.kind != .outer_execution or envelope.record.operation == null or
        !std.meta.eql(
            envelope.record.artifact,
            native.evaluator.referenceOf(runtime_bytes),
        )) return error.InvalidPhase;
    const counted = try runtime.clones(a, envelope.checkpoint);
    try output.print(
        "{{\"clone_frames\":{d},\"clone_bindings\":{d}," ++
            "\"active_clone_frames\":{d},\"outer_revision\":\"{d}\"}}",
        .{
            counted.frames,
            counted.bindings,
            counted.active,
            envelope.record.outer_revision,
        },
    );
}

pub const Clones = struct { frames: usize = 0, bindings: usize = 0, active: usize = 0 };

pub const Runtime = struct {
    program: *horos.data.program_image.Admitted,
    anchors: @FieldType(kosmos.Compiler.Lowering, "anchors"),

    pub fn init(a: std.mem.Allocator, bytes: []const u8) !Runtime {
        const identity = native.evaluator.referenceOf(bytes).digest;
        const host = try peerHost(a);
        defer destroyHost(host);
        const image = try host.runtimeImage(try host.admitRuntime(a, bytes, identity), a);
        const source = (try kosmos.Compiler.exportSource(a, bytes, identity)).lowering;
        return .{
            .program = try horos.data.program_image.Admitted.decode(a, image),
            .anchors = source.anchors,
        };
    }
    pub fn deinit(self: *Runtime) void {
        self.program.deinit();
        self.* = undefined;
    }
    pub fn clones(self: *const Runtime, a: std.mem.Allocator, checkpoint: []const u8) !Clones {
        var state = try horos.data.state_image.decodeGraph(a, checkpoint);
        defer state.deinit();
        try horos.data.state_admission.validateAdmitted(a, self.program, state.state);
        var counted: Clones = .{};
        for (state.state.nodes) |node| {
            const block = switch (node.record) {
                .control => |control| control.block,
                .continuation => |continuation| continuation.source_block,
                else => continue,
            };
            const function = self.program.program().blocks[@intCast(block)].function;
            for (self.anchors) |anchor| {
                const cloning = anchor.role == .clone_rebase or anchor.role == .clone_context;
                if (!cloning or anchor.function != function) continue;
                counted.active += 1;
                const frame = node.activation orelse return error.MissingActivation;
                // Lowering can retire entry parameters after their last use.
                // The live continuation locals carry the updated cursor/map.
                // Require execution beyond entry and actual retained locals;
                // a matching declaration alone is not a mid-operation witness.
                if (frame.position == 0 or frame.bindings.len == 0) continue;
                counted.frames += 1;
                counted.bindings += frame.bindings.len;
            }
        }
        return counted;
    }
    pub fn rebasing(self: *const Runtime, a: std.mem.Allocator, checkpoint: []const u8) !bool {
        var state = try horos.data.state_image.decodeGraph(a, checkpoint);
        defer state.deinit();
        const current = state.state.roots.current orelse return false;
        const node = state.state.nodes[@intCast(current.id)];
        const frame = node.activation orelse return false;
        if (frame.position == 0) return false;
        const block = switch (node.record) {
            .control => |control| control.block,
            .continuation => |continuation| continuation.source_block,
            else => return false,
        };
        const function = self.program.program().blocks[@intCast(block)].function;
        for (self.anchors) |anchor| {
            if (anchor.role == .clone_rebase and anchor.function == function) return true;
        }
        return false;
    }
};

fn peerHost(a: std.mem.Allocator) !*kosmos.Host {
    return kosmos.Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 2 });
}

fn destroyHost(host: *kosmos.Host) void {
    host.destroy() catch |err| std.debug.panic("peer host destroy: {s}", .{@errorName(err)});
}
