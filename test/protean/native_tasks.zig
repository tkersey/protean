const horos_authoring = @import("horos").authoring;
const std = @import("std");
const contracts = @import("protean").contracts;
const law_image_length: usize = if (@import("builtin").zig_backend == .stage2_llvm) 4096 else 1024;
const protean = @import("protean");
const horos = @import("horos");
const native = @import("protean_native");
const kosmos = @import("kosmos");
const AllocationBudget = @import("allocation_budget.zig").Budget;
const expectCleanup = @import("workspace_test_support.zig").expectCleanup;

test "recursive participant native execution restores repeated typed demand" {
    try @import("recursive_participant.zig").nativeExecution(kosmos);
}

const protocol = horos.data.invocation;
const evaluator = @import("protean_launch");

const Launch = struct {
    selection: ?evaluator.Realization = null,
    launched: ?evaluator.Launched = null,
    pace: ?u64 = null,

    fn roots(
        self: *Launch,
        a: std.mem.Allocator,
        image: @FieldType(native.discovery.Application, "image"),
        profile: *native.tasks.Profile,
    ) !void {
        if (self.launched == null) {
            self.launched = try evaluator.launch(a, image, self.selection);
            if (self.pace) |base_quantum| self.launched.?.roots.pace(base_quantum);
        }
        profile.roots = self.launched.?.roots;
    }

    fn select(
        self: *Launch,
        a: std.mem.Allocator,
        image: @FieldType(native.discovery.Application, "image"),
        profile: *native.tasks.Profile,
        selection: ?evaluator.Realization,
    ) !void {
        self.close();
        self.selection = selection;
        try self.roots(a, image, profile);
    }

    fn witness(self: *Launch) *evaluator.Witness {
        return self.launched.?.witness;
    }

    fn close(self: *Launch) void {
        const owned = self.launched orelse return;
        self.launched = null;
        owned.close() catch |err| {
            std.debug.panic("launched roots close failed: {s}", .{@errorName(err)});
        };
    }
};
const Inbox = protean.inbox.Profile(u32);
const T = struct {
    pub const application_id = "task-owner-test";
    pub const input_schema_id = "task-owner.input.v1";
    pub const output_schema_id = "task-owner.output.v1";
    pub const failure_schema_id = "task-owner.failure.v1";
    pub const message_schema_id = "task-owner.message.v1";
    pub const Input = u32;
    pub const Padding = protean.contracts.Bytes(64 * 1024);
    pub const Output = struct { answer: u32, inbox: Inbox.Reply, padding: Padding };
    pub const Failure = void;
    pub const Message = u32;
};
fn MessageContract(comptime application: []const u8, comptime message: []const u8) type {
    return struct {
        pub const application_id = application;
        pub const input_schema_id = T.input_schema_id;
        pub const output_schema_id = T.output_schema_id;
        pub const failure_schema_id = T.failure_schema_id;
        pub const message_schema_id = message;
        pub const Input = T.Input;
        pub const Output = T.Output;
        pub const Failure = T.Failure;
        pub const Message = T.Message;
    };
}
const Application = struct {
    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const number = try horos_authoring.interop.schemaId(c.author, try c.schema(u32));
        const output = try horos_authoring.interop.schemaId(c.author, try c.schema(T.Output));
        const leaf = try horos_authoring.interop.operationId(
            c.author,
            try c.external(
                "task-owner.increment.v1",
                try horos_authoring.interop.schema(c.author, number),
                try horos_authoring.interop.schema(c.author, number),
                .read,
            ),
        );
        const question = try horos_authoring.interop.operationId(
            c.author,
            try c.external(
                "task-owner.question.v1",
                try horos_authoring.interop.schema(c.author, number),
                try horos_authoring.interop.schema(c.author, number),
                .read,
            ),
        );
        const inbox = try horos_authoring.interop.operationId(c.author, try Inbox.declare(c));
        const entry = try b.declare(&.{number}, output, &.{ leaf, question, inbox }, &.{});
        const incremented = try b.variable(number);
        const answer = try b.variable(number);
        const message = try b.variable(
            try horos_authoring.interop.schemaId(c.author, try c.schema(Inbox.Reply)),
        );
        const padding = try horos_authoring.interop.valueId(
            c.author,
            try c.literal(T.Padding, .{ .bytes = &@as([64 * 1024]u8, @splat('x')) }),
        );
        const result = try b.primitive(
            output,
            .product,
            &.{ try b.reference(answer), try b.reference(message), padding },
            0,
        );
        try b.define(
            entry,
            try b.bind(
                incremented,
                try b.term(.{ .perform = .{
                    .effect = leaf,
                    .payload = try b.reference(b.parameter(entry, 0)),
                } }),
                try b.bind(
                    answer,
                    try b.term(.{ .perform = .{
                        .effect = question,
                        .payload = try b.reference(incremented),
                    } }),
                    try b.bind(
                        message,
                        try b.term(.{ .perform = .{
                            .effect = inbox,
                            .payload = try b.constant(void, {}),
                        } }),
                        try b.term(.{ .yield_then = try b.pure(result) }),
                    ),
                ),
            ),
        );
        return b.module(entry, try horos_authoring.interop.schemaId(c.author, try c.schema(void)));
    }
};
fn increment(_: native.Context, input: u32) !u32 {
    return input + 1;
}
fn present(ctx: native.Context, input: u32) !native.json.Value {
    try std.testing.expectEqualStrings("fixed-profile", ctx.profile);
    const configured: *const u32 = @ptrCast(
        @alignCast(ctx.environment orelse return error.MissingConfiguration),
    );
    try std.testing.expectEqual(37, configured.*);
    if (input == 42) {
        var dense: native.json.Value = .{ .array = .init(ctx.allocator) };
        for (0..10_000) |_| try dense.array.append(.{ .integer = 0 });
        return dense;
    }
    if (input == 43) {
        var deep: native.json.Value = .null;
        for (0..32) |_| {
            var parent: native.json.Value = .{ .array = .init(ctx.allocator) };
            try parent.array.append(deep);
            deep = parent;
        }
        return deep;
    }
    if (input == 44) {
        const text = try ctx.allocator.alloc(u8, 128 * 1024);
        @memset(text, 'q');
        return native.json.string(text);
    }
    return native.json.number(ctx.allocator, input);
}
const CapturingIncrement = struct {
    var interpretations: usize = 0;
    var fault: ?HostFault = null;
    var storage_probe: ?*StorageProbe = null;
    const StorageProbe = struct {
        owner: *native.Namespace,
        ref: native.testing.state.Reference,
        secondary: bool,
        observed: bool = false,

        fn run(self: *StorageProbe, ctx: native.registry.ProjectionContext) !void {
            const store = &self.owner.store;
            const limit = try store.database.blobLimit();
            if (!self.secondary) try store.database.exec(
                \\CREATE TEMP VIEW dependencies AS SELECT zeroblob(2048) AS parent_bytes,
                \\2048 AS child_bytes, zeroblob(32) AS parent, zeroblob(32) AS child
            );
            try store.database.limitLength(1024);
            const result = self.read(ctx);
            try store.database.limitLength(@intCast(limit));
            if (!self.secondary) try store.database.exec("DROP VIEW temp.dependencies");
            return result;
        }

        fn read(self: *StorageProbe, ctx: native.registry.ProjectionContext) !void {
            const store = &self.owner.store;
            if (self.secondary) {
                const bytes = ctx.object(self.ref, self.ref.bytes) catch |err| {
                    if (err != error.Capacity) return err;
                    const missing = ctx.objects.workspaceView(ctx.allocator, .{
                        .kind = .view,
                        .id = .{ .bytes = "" },
                    }) catch |other| {
                        if (other != error.InvalidReference) return other;
                        self.observed = true;
                        return err;
                    };
                    _ = missing;
                    return error.ExpectedMissingView;
                };
                ctx.allocator.free(bytes);
            } else {
                const RefType = @TypeOf(self.ref);
                const parent: RefType = .{ .digest = @splat(0), .bytes = 2048 };
                store.checkDependencies(RefType, RefType, parent, parent) catch |err| {
                    if (err != error.Capacity) return err;
                    self.observed = true;
                    return err;
                };
            }
            return error.ExpectedStorageFailure;
        }
    };
    var dependency_pending = false;
    var dependency_error: ?anyerror = null;
    var exhausted = false;
    const HostFault = enum {
        allocation,
        read,
        independent,
        schema,
        dependencies,
        json_limit,
        read_limit,
        adapter_busy,
    };
    fn prepare(ctx: native.registry.ProjectionContext, payload: []const u8) ![]u8 {
        var value = try protean.contracts.decodeOwned(u32, ctx.allocator, payload);
        defer value.deinit();
        return std.fmt.allocPrint(ctx.allocator, "increment:{d}", .{value.value});
    }
    fn invoke(ctx: native.Context, bytes: []const u8) !native.registry.Acquisition {
        if (!std.mem.eql(u8, bytes, "increment:20")) return error.InvalidPreparedRequest;
        return .{ .captured = try ctx.allocator.dupe(u8, "raw-response:21") };
    }
    fn interpret(
        ctx: native.registry.ProjectionContext,
        payload: []const u8,
        rendered: []const u8,
        raw: []const u8,
    ) !native.registry.CaptureVerdict {
        interpretations += 1;
        const expected_request = std.mem.eql(u8, rendered, "increment:20");
        const expected_response = std.mem.eql(u8, raw, "raw-response:21");
        if (!expected_request or !expected_response) return .refused;
        var value = try protean.contracts.decodeOwned(u32, ctx.allocator, payload);
        defer value.deinit();
        if (value.value != 20) return .refused;
        if (exhausted) return error.OutOfMemory;
        if (storage_probe) |probe| try probe.run(ctx);
        if (fault) |kind| try hostFault(ctx, kind);
        const replay = try ctx.allocator.alloc(u8, 2 * 1024 * 1024);
        @memset(replay, 'R');
        const objects = try ctx.allocator.alloc([]const u8, 1);
        objects[0] = replay;
        const reply = try protean.contracts.encodeOwned(u32, ctx.allocator, 21);
        dependency_pending = fault == .dependencies;
        return .{ .accepted = .{
            .reply = if (fault == .schema) reply[0..0] else reply,
            .objects = objects,
        } };
    }
    fn hostFault(
        ctx: native.registry.ProjectionContext,
        kind: HostFault,
    ) !void {
        switch (kind) {
            .schema, .dependencies => return,
            .json_limit => {
                var parsed = try native.json.parse(ctx.allocator, "[0]", .{ .bytes = 2 });
                parsed.deinit();
            },
            .read_limit => {
                _ = try ctx.object(.{ .digest = @splat(0), .bytes = 2 }, 1);
            },
            .adapter_busy => return error.Busy,
            .independent => {
                var failing = std.heap.FixedBufferAllocator.init(&.{});
                _ = failing.allocator().alloc(u8, 2 * 1024 * 1024) catch
                    return error.InvalidCapture;
            },
            .allocation => {
                _ = ctx.allocator.alloc(u8, 1 << 52) catch return error.InvalidCapture;
            },
            .read => {
                _ = ctx.object(.{ .digest = @splat(0), .bytes = 2 }, 1) catch
                    return error.InvalidCapture;
            },
        }
        return error.InvalidCapture;
    }
    fn dependencies(
        a: std.mem.Allocator,
        objects: []const []const u8,
    ) ![]native.registry.Dependency {
        if (dependency_pending) {
            dependency_pending = false;
            return dependency_error orelse error.InvalidCapture;
        }
        return native.registry.opaqueProjection(a, objects);
    }
};

test "durable owner replays work, binds answers, and consumes queued input once" {
    const a = std.testing.allocator;
    var compiled = try protean.compile(
        a,
        protean.system(.{
            .InitialArgs = T.Input,
            .Result = T.Output,
            .Failure = T.Failure,
            .application = Application,
        }),
    );
    defer compiled.deinit();
    const image = try a.alloc(u8, try horos.data.program_image.encodedLength(compiled.image()));
    defer a.free(image);
    _ = try horos.data.program_image.encode(a, compiled.image(), image);
    ownerRecovery(false, image) catch |err| {
        std.debug.print("direct owner recovery: {s}\n", .{@errorName(err)});
        return err;
    };
    ownerRecovery(true, image) catch |err| {
        std.debug.print("captured owner recovery: {s}\n", .{@errorName(err)});
        return err;
    };
}

pub const ownerManifest = @import("native_test_support.zig").ownerManifest;

// Rehash a well-formed archive while removing one semantic fact. Keep every
// other object, sequence, revision and operation receipt unchanged.
const ArchiveFactChange = enum {
    cancellation_omitted,
    cancellation_reason,
    terminal_cancellation_omitted,
    terminal_cancellation_reason,
    checkpoint_cancellation_reason,
    checkpoint_cancellation_bytes,
    terminal_omitted,
    message_not_consumed,
};
fn omitArchiveFact(
    a: std.mem.Allocator,
    io: std.Io,
    task: anytype,
    source: []const u8,
    destination: []const u8,
    change: ArchiveFactChange,
) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, source, a, .limited(16 * 1024 * 1024));
    const schema_length = std.mem.readInt(u32, bytes[8..12], .little);
    const manifest_length = std.mem.readInt(u32, bytes[12..16], .little);
    const start = 32 + schema_length;
    const decoded = try protean.contracts.decodeOwned(
        native.testing.state.Archive,
        a,
        bytes[start..][0..manifest_length],
    );
    try std.testing.expectEqual(native.testing.state.Archive.wire_version, decoded.value.version);
    var archive = decoded.value;
    const Reference = @TypeOf(archive.task);
    const Blob = struct { reference: Reference, bytes: []const u8 };
    var blobs: std.ArrayList(Blob) = .empty;
    var offset: usize = start + manifest_length;
    for (archive.objects.items) |reference| {
        const length: usize = @intCast(reference.bytes);
        try blobs.append(a, .{ .reference = reference, .bytes = bytes[offset..][0..length] });
        offset += length;
    }
    const replacement = switch (change) {
        .checkpoint_cancellation_reason,
        .checkpoint_cancellation_bytes,
        => try archiveCheckpointFact(a, &archive, task, &blobs, change),
        .cancellation_omitted,
        .cancellation_reason,
        .terminal_cancellation_omitted,
        .terminal_cancellation_reason,
        => try archiveCancellationFact(a, &archive, task, change),
        .terminal_omitted, .message_not_consumed => try archiveEventFact(
            a,
            &archive,
            task,
            &blobs,
            change,
        ),
    };
    try replaceArchiveBlob(a, &blobs, replacement);
    const references = try a.alloc(Reference, blobs.items.len);
    var body: std.ArrayList(u8) = .empty;
    for (blobs.items, references) |blob, *reference| {
        reference.* = blob.reference;
        try body.appendSlice(a, blob.bytes);
    }
    archive.objects.items = references;
    try writeArchive(a, io, archive, bytes, start, body.items, destination);
}

fn ArchiveReplacement(comptime Reference: type) type {
    return struct { target: *Reference, bytes: []const u8 };
}

const ArchiveWorkspacePublication = struct {
    work: [32]u8,
    execution_revision: u64,
    control_revision: u64,
    observation: [32]u8,
    control: struct {
        policy: struct { stop: enum {
            next_slice,
            next_exposed_event,
            terminal,
        }, continuation: enum {
            explicit_only,
            owner_scheduled,
        } },
        schedule: enum { queued, active, parked },
        blocker: ?enum {
            missing_capability,
            denied,
            capacity,
            missing_artifact,
            incompatible_profile,
            unavailable_environment,
        },
        cancellation: ?protean.contracts.Text(256),
        cancellation_applied: bool,
        outcome: enum { progressed, yielded, requested, completed, failed, cancelled },
        instrument: bool,
        port: bool,
        delivery: ?enum {
            ready,
            dispatching,
            awaiting,
            unknown,
            settled_reply,
            admitted,
            not_sent,
            captured,
        },
    },
};

fn ArchiveFactEvent(comptime Reference: type) type {
    return struct {
        task: [16]u8,
        seq: u64,
        revision: u64,
        kind: enum {
            accepted,
            input_required,
            input_accepted,
            message_queued,
            message_consumed,
            message_not_consumed,
            cancellation_requested,
            parked,
            resumed,
            blocked,
            delivery_unknown,
            completed,
            failed,
            cancelled,
            imported,
            reconciled,
            workspace,
            workspace_progress,
            workspace_read,
            controller,
            controller_requested,
            execution,
            preparation,
            preparation_rejected,
            cut,
        },
        data: protean.contracts.Bytes(48 * 1024),
        workspace_publications: protean.contracts.Vector(ArchiveWorkspacePublication, null),
        workspace_command: ?Reference,
        subject_publications: protean.contracts.Vector(
            native.testing.state.SubjectPublication,
            null,
        ),
        controller_read: ?struct { event_watermark: u64, execution_revision: u64 },
        root_publication: ?native.testing.state.RootPublication,
        preparation_attempt: ?Reference,
        preparation_rejection: ?native.testing.state.PreparationRejection,
    };
}

fn archiveCheckpointFact(
    a: std.mem.Allocator,
    archive: anytype,
    task: anytype,
    blobs: anytype,
    change: ArchiveFactChange,
) !ArchiveReplacement(@TypeOf(archive.task)) {
    try std.testing.expect(
        !task.terminal() and task.cancellation_applied and task.cancellation != null,
    );
    const checkpoint = for (blobs.items) |blob| {
        if (std.meta.eql(blob.reference, task.checkpoint)) break blob.bytes;
    } else return error.MissingCheckpoint;
    var graph = try horos.data.state_image.decodeGraph(a, checkpoint);
    defer graph.deinit();
    const nodes = try a.dupe(horos.data.process_state.Node, graph.state.nodes);
    defer a.free(nodes);
    graph.state.nodes = nodes;
    var cursor = graph.state.roots.exit orelse return error.MissingCancellation;
    while (nodes[@intCast(cursor.id)].record.exit.outer) |outer| cursor = outer;
    nodes[
        @intCast(cursor.id)
    ].record.exit.cancellation = if (change == .checkpoint_cancellation_reason)
        .{ .text = "different kernel reason" }
    else
        .{ .bytes = task.cancellation.?.bytes };
    const changed_checkpoint = try horos.data.state_image.emit(a, graph.state);
    var changed = task;
    std.crypto.hash.sha2.Sha256.hash(changed_checkpoint, &changed.checkpoint.digest, .{});
    changed.checkpoint.bytes = changed_checkpoint.len;
    for (blobs.items) |*blob| if (std.meta.eql(blob.reference, task.checkpoint)) {
        blob.* = .{ .reference = changed.checkpoint, .bytes = changed_checkpoint };
    };
    return .{
        .bytes = try protean.contracts.encodeOwned(@TypeOf(task), a, changed),
        .target = &archive.task,
    };
}

fn archiveCancellationFact(
    a: std.mem.Allocator,
    archive: anytype,
    task: anytype,
    change: ArchiveFactChange,
) !ArchiveReplacement(@TypeOf(archive.task)) {
    const terminal = switch (change) {
        .terminal_cancellation_omitted, .terminal_cancellation_reason => true,
        else => false,
    };
    try std.testing.expect(
        task.terminal() == terminal and task.cancellation != null and
            task.cancellation_applied == terminal,
    );
    var changed = task;
    const omitted = change == .cancellation_omitted or change == .terminal_cancellation_omitted;
    changed.cancellation = if (omitted) null else .{ .bytes = "unacknowledged replacement" };
    if (terminal and omitted) changed.cancellation_applied = false;
    return .{
        .bytes = try protean.contracts.encodeOwned(@TypeOf(task), a, changed),
        .target = &archive.task,
    };
}

fn archiveEventFact(
    a: std.mem.Allocator,
    archive: anytype,
    task: anytype,
    blobs: anytype,
    change: ArchiveFactChange,
) !ArchiveReplacement(@TypeOf(archive.task)) {
    const Event = ArchiveFactEvent(@TypeOf(archive.task));
    const events = try a.dupe(@TypeOf(archive.events.items[0]), archive.events.items);
    archive.events.items = events;
    var selected: ?ArchiveReplacement(@TypeOf(archive.task)) = null;
    events_loop: for (events) |*row| {
        for (blobs.items) |blob| {
            if (!std.mem.eql(u8, &blob.reference.digest, &row.body.digest)) continue;
            var event = (try protean.contracts.decodeOwned(Event, a, blob.bytes)).value;
            try std.testing.expectEqual(@as(usize, 0), event.workspace_publications.items.len);
            try std.testing.expectEqual(@as(usize, 0), event.subject_publications.items.len);
            if (change == .message_not_consumed) {
                if (event.kind != .message_not_consumed) break;
            } else {
                const terminal = event.kind == .completed or
                    event.kind == .failed or event.kind == .cancelled;
                if (!terminal) break;
                try std.testing.expectEqualStrings(
                    @tagName(task.outcome_kind),
                    @tagName(event.kind),
                );
            }
            event.kind = .blocked;
            event.data.bytes = "{}";
            selected = .{
                .bytes = try protean.contracts.encodeOwned(Event, a, event),
                .target = &row.body,
            };
            break :events_loop;
        }
    }
    try std.testing.expect(selected != null);
    return selected.?;
}

fn replaceArchiveBlob(a: std.mem.Allocator, blobs: anytype, replacement: anytype) !void {
    _ = a;
    const Blob = @TypeOf(blobs.items[0]);
    const previous = replacement.target.*;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(replacement.bytes, &digest, .{});
    replacement.target.* = .{ .digest = digest, .bytes = replacement.bytes.len };
    var replaced = false;
    for (blobs.items) |*blob| if (std.mem.eql(u8, &blob.reference.digest, &previous.digest)) {
        blob.* = .{ .reference = replacement.target.*, .bytes = replacement.bytes };
        replaced = true;
    };
    try std.testing.expect(replaced);
    std.mem.sort(Blob, blobs.items, {}, struct {
        fn less(_: void, left: Blob, right: Blob) bool {
            return std.mem.order(u8, &left.reference.digest, &right.reference.digest) == .lt;
        }
    }.less);
}

fn writeArchive(
    a: std.mem.Allocator,
    io: std.Io,
    archive: anytype,
    bytes: []const u8,
    start: usize,
    body: []const u8,
    destination: []const u8,
) !void {
    const manifest = try protean.contracts.encodeOwned(@TypeOf(archive), a, archive);
    var header: [32]u8 = bytes[0..32].*;
    std.mem.writeInt(u32, header[12..16], @intCast(manifest.len), .little);
    std.mem.writeInt(u32, header[16..20], @intCast(archive.objects.items.len), .little);
    std.mem.writeInt(u64, header[24..32], body.len, .little);
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(a, &header);
    try output.appendSlice(a, bytes[32..start]);
    try output.appendSlice(a, manifest);
    try output.appendSlice(a, body);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = destination, .data = output.items, .flags = .{
        .permissions = .fromMode(0o600),
    } });
}

// Independently rewrite the ordinary archive envelope. This fixture's captured
// increment has one fixed replay object and two fixed adapter byte strings;
// retained canonical requests/replies stay in the object inventory.
fn omitIncrementEvidence(
    a: std.mem.Allocator,
    io: std.Io,
    source: []const u8,
    destination: []const u8,
) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, source, a, .limited(64 * 1024 * 1024));
    const schema_length = std.mem.readInt(u32, bytes[8..12], .little);
    const manifest_length = std.mem.readInt(u32, bytes[12..16], .little);
    const start = 32 + schema_length;
    var decoded = try protean.contracts.decodeOwned(
        native.testing.state.Archive,
        a,
        bytes[start..][0..manifest_length],
    );
    defer decoded.deinit();
    try std.testing.expectEqual(native.testing.state.Archive.wire_version, decoded.value.version);
    var archive = decoded.value;
    var removed: std.ArrayList([32]u8) = .empty;
    for ([_][]const u8{ "increment:20", "raw-response:21" }) |raw| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        try removed.append(a, digest);
    }
    const replay = try a.alloc(u8, 2 * 1024 * 1024);
    @memset(replay, 'R');
    var replay_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(replay, &replay_digest, .{});
    try removed.append(a, replay_digest);
    var records: std.ArrayList(@TypeOf(archive.records.items[0])) = .empty;
    var count: usize = 0;
    for (archive.records.items) |row| {
        if (row.kind == .attempt or row.kind == .capture) {
            try removed.append(a, row.body.digest);
            count += @intFromBool(row.kind == .capture);
        } else try records.append(a, row);
    }
    try std.testing.expectEqual(2, count);
    archive.records.items = records.items;
    var objects: std.ArrayList(@TypeOf(archive.objects.items[0])) = .empty;
    var body: std.ArrayList(u8) = .empty;
    var offset: usize = start + manifest_length;
    for (archive.objects.items) |reference| {
        const length: usize = @intCast(reference.bytes);
        var keep = true;
        for (removed.items) |digest| if (std.mem.eql(u8, &digest, &reference.digest)) {
            keep = false;
            break;
        };
        if (keep) {
            try objects.append(a, reference);
            try body.appendSlice(a, bytes[offset..][0..length]);
        }
        offset += length;
    }
    archive.objects.items = objects.items;
    try writeArchive(a, io, archive, bytes, start, body.items, destination);
}

fn checkCaptureImport(
    a: std.mem.Allocator,
    frame: std.mem.Allocator,
    io: std.Io,
    service: *native.tasks.Service(T),
    namespace: *native.Namespace,
    service_live: *bool,
    namespace_live: *bool,
    source_path: []const u8,
    directory: []const u8,
    task_id: [16]u8,
    label: []const u8,
) !void {
    errdefer std.debug.print("capture archive boundary: {s}\n", .{label});
    const assets = service.assets;
    const application = service.application;
    const handlers = service.handlers;
    const profile = service.profile.*;
    const valid = try std.fmt.allocPrint(frame, "{s}/{s}.bundle", .{ directory, label });
    const invalid = try std.fmt.allocPrint(frame, "{s}/{s}-omitted.bundle", .{ directory, label });
    const target = try std.fmt.allocPrint(frame, "{s}/{s}-import", .{ directory, label });
    _ = try service.exportCheckpoint(frame, task_id, valid);
    try omitIncrementEvidence(frame, io, valid, invalid);
    try service.close(frame);
    service_live.* = false;
    try namespace.close();
    namespace_live.* = false;
    try expectCapturedArchiveImport(
        a,
        frame,
        io,
        target,
        invalid,
        valid,
        assets,
        application,
        handlers,
        profile,
    );
    namespace.* = try native.Namespace.open(a, io, source_path);
    namespace_live.* = true;
    service.* = try native.tasks.Service(T).init(
        a,
        io,
        namespace,
        assets,
        application,
        handlers,
        profile,
    );
    service_live.* = true;
    var task = try service.task(frame, task_id);
    defer task.deinit();
    _ = try service.resumeTask(frame, label, task_id, task.value.revision);
}

fn expectCapturedArchiveImport(
    a: std.mem.Allocator,
    frame: std.mem.Allocator,
    io: std.Io,
    target: []const u8,
    invalid: []const u8,
    valid: []const u8,
    assets: native.discovery.Assets,
    application: *const native.discovery.Application,
    handlers: native.Registry,
    profile: native.tasks.Profile,
) !void {
    var destination = try native.Namespace.open(a, io, target);
    defer expectCleanup(destination.close());
    var imported = try native.tasks.Service(T).init(
        a,
        io,
        &destination,
        assets,
        application,
        handlers,
        profile,
    );
    defer expectCleanup(imported.close(frame));
    try std.testing.expectError(
        error.InvalidArchive,
        imported.importCheckpoint(frame, "import", invalid),
    );
    const admitted = try imported.importCheckpoint(frame, "import", valid);
    var task = try imported.task(frame, admitted.receipt.task);
    defer task.deinit();
    try std.testing.expectError(
        error.CustodyNotLocal,
        imported.resumeTask(frame, "resume-copied-capture", task.value.id, task.value.revision),
    );
    try std.testing.expectEqual(.idle, try imported.pump(frame));
}

fn rejectRequeuedHistory(
    a: std.mem.Allocator,
    service: *native.tasks.Service(T),
    namespace: *native.Namespace,
    value: anytype,
    message_id: [32]u8,
    directory: []const u8,
) !void {
    try std.testing.expectEqual(.yielded, value.outcome_kind);
    const path = try std.fmt.allocPrint(a, "{s}/consumed-yield.bundle", .{directory});
    _ = try service.exportCheckpoint(a, value.id, path);
    // Independent wire record shape; deliberately bypass the producer to model
    // an internally inconsistent but rehashed archive at a nonterminal boundary.
    const Message = struct {
        id: [32]u8,
        task: [16]u8,
        ordinal: u64,
        schema_id: @TypeOf(value.message_schema_id),
        value: @TypeOf(value.input),
        disposition: enum { queued, acquired, consumed, not_consumed },
        occurrence: ?[32]u8,
    };
    const bytes = (try namespace.store.recordBytes(a, "message", message_id, value.id)).?;
    var decoded = try protean.contracts.decodeOwned(Message, a, bytes);
    defer decoded.deinit();
    try std.testing.expectEqual(.consumed, decoded.value.disposition);
    decoded.value.disposition = .queued;
    decoded.value.occurrence = null;
    var requeued = value;
    requeued.messages.items = &.{message_id};
    const original_task_bytes = try namespace.store.taskBytes(a, value.id);
    try namespace.store.begin();
    defer namespace.store.rollback();
    const original_message = try namespace.store.putObject(bytes);
    const original_task = try namespace.store.putObject(original_task_bytes);
    const message = try namespace.store.putObject(
        try protean.contracts.encodeOwned(Message, a, decoded.value),
    );
    const task = try namespace.store.putObject(
        try protean.contracts.encodeOwned(@TypeOf(value), a, requeued),
    );
    // This witness changes lifecycle facts, not reference closure. Keep the
    // exact original dependencies so export reaches the lifecycle validator.
    namespace.store.invalidateIntegrity();
    try copyArchiveDependencies(&namespace.store, original_message, message);
    try copyArchiveDependencies(&namespace.store, original_task, task);
    try namespace.store.database.run(
        "UPDATE records SET body=? WHERE kind='message' AND id=?",
        &.{ .{ .blob = &message.digest }, .{ .blob = &message_id } },
    );
    try namespace.store.database.run("UPDATE tasks SET body=? WHERE id=?", &.{ .{
        .blob = &task.digest,
    }, .{ .blob = &value.id } });
    // Export intentionally requires a settled transaction. Commit the synthetic
    // corruption, then restore the exact original references after the check.
    try namespace.commit("test.requeued-history");
    defer expectCleanup(
        restoreConsumedHistory(namespace, value.id, message_id, original_message, original_task),
    );
    try std.testing.expectError(error.InvalidArchive, service.exportCheckpoint(a, value.id, path));
}

fn copyArchiveDependencies(
    store: anytype,
    old: native.testing.state.Reference,
    new: native.testing.state.Reference,
) !void {
    try store.database.run(
        "INSERT OR IGNORE INTO dependencies SELECT ?,?,child,child_bytes " ++
            "FROM dependencies WHERE parent=?",
        &.{
            .{ .blob = &new.digest },
            .{ .integer = @intCast(new.bytes) },
            .{ .blob = &old.digest },
        },
    );
}

fn restoreConsumedHistory(
    namespace: *native.Namespace,
    task_id: [16]u8,
    message_id: [32]u8,
    original_message: native.testing.state.Reference,
    original_task: native.testing.state.Reference,
) !void {
    try namespace.store.begin();
    namespace.store.invalidateIntegrity();
    try namespace.store.database.run(
        "UPDATE records SET body=? WHERE kind='message' AND id=?",
        &.{ .{ .blob = &original_message.digest }, .{ .blob = &message_id } },
    );
    try namespace.store.database.run("UPDATE tasks SET body=? WHERE id=?", &.{ .{
        .blob = &original_task.digest,
    }, .{ .blob = &task_id } });
    try namespace.commit("test.restore-consumed-history");
}

fn ownerRecovery(captured: bool, image: []const u8) !void {
    var fixture: OwnerRecoveryFixture = .{ .captured = captured, .image = image };
    defer fixture.deinit();
    errdefer std.debug.print("owner recovery phase: {s}\n", .{fixture.phase});
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initProfile();
    try fixture.initOwner();
    try fixture.submit();
    try fixture.acquire();
    try fixture.restart();
    try fixture.resumeOwner();
    try fixture.captureBoundaries();
    try fixture.answer();
    try fixture.settleInbox();
    try fixture.completedValue();
    try fixture.answerReplay();
    try fixture.publicResult();
    try fixture.resultBytes();
    try fixture.publicHistory();
    try fixture.disclosure();
    try fixture.cancelUnsent();
    try fixture.cancelledArchive();
    try fixture.captureFailures();
    try fixture.eventPagination();
}

const OwnerRecoveryFixture = struct {
    captured: bool,
    image: []const u8,
    phase: []const u8 = "owner admission/restart",
    a: std.mem.Allocator = std.testing.allocator,
    io: std.Io = std.testing.io,
    admitted_image: *horos.data.program_image.Admitted = undefined,
    manifest: []u8 = undefined,
    assets: native.discovery.Assets = undefined,
    application: native.discovery.Application = undefined,
    handlers: native.Registry = undefined,
    grants: [3]native.registry.Grant = undefined,
    configured: u32 = undefined,
    resource_set: [65][]const u8 = undefined,
    profile: native.tasks.Profile = undefined,
    temporary: std.testing.TmpDir = undefined,
    path_buffer: [4096]u8 = undefined,
    length: usize = undefined,
    path: []u8 = undefined,
    namespace: native.Namespace = undefined,
    namespace_live: bool = false,
    service: native.tasks.Service(T) = undefined,
    service_live: bool = false,
    arena: std.heap.ArenaAllocator = undefined,
    frame: std.mem.Allocator = undefined,
    accepted: native.tasks.Admission = undefined,
    queued_message: native.tasks.Admission = undefined,
    retried: bool = undefined,
    question: protean.contracts.Decoded(native.testing.state.Question) = undefined,
    answered: native.tasks.Admission = undefined,
    completed: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    decoded: protean.contracts.Decoded(T.Output) = undefined,
    client: native.client.Client(T) = undefined,
    params: native.json.Value = undefined,
    read_params: native.json.Value = undefined,
    result_reference: native.json.Value = undefined,
    history: []native.json.Value = undefined,
    no_send: native.tasks.Admission = undefined,
    cancelled: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    cancelled_archive: []const u8 = undefined,
    omitted_message: []const u8 = undefined,
    admitted_image_live: bool = false,
    manifest_live: bool = false,
    application_live: bool = false,
    handlers_live: bool = false,
    temporary_live: bool = false,
    path_live: bool = false,
    arena_live: bool = false,
    question_live: bool = false,
    completed_live: bool = false,
    decoded_live: bool = false,
    cancelled_live: bool = false,

    fn initAssets(self: *OwnerRecoveryFixture) !void {
        self.phase = "owner admission/restart";
        self.admitted_image = try horos.data.program_image.Admitted.decode(self.a, self.image);
        self.admitted_image_live = true;
        self.manifest = try ownerManifest(
            self.a,
            self.image,
            self.admitted_image.identity(),
            "owner-unit-test",
        );
        self.manifest_live = true;
        self.assets = .{
            .image = self.image,
            .application = "owner-unit-test",
            .manifest = self.manifest,
        };
        // Asset/discovery admission is independently tested by the subprocess peer.
        self.application = .{
            .arena = .init(self.a),
            .metadata = .null,
            .manifest = .null,
            .manifest_id = "unit",
            .image = .of(self.image),
            .image_identity = self.admitted_image.identity(),
        };
        self.application_live = true;
        self.application.manifest = (try native.json.parse(
            self.application.arena.allocator(),
            self.manifest,
            .{},
        )).value;
    }

    fn initHandlers(self: *OwnerRecoveryFixture) !void {
        var increment_declaration = native.leaf(
            u32,
            u32,
            .{ .identity = "task-owner.increment.v1", .resource_role = "local" },
            increment,
        );
        if (self.captured) {
            increment_declaration.background = true;
            increment_declaration.capture = .{
                .prepare = CapturingIncrement.prepare,
                .acquire = CapturingIncrement.invoke,
                .interpret = CapturingIncrement.interpret,
                .dependencies = CapturingIncrement.dependencies,
            };
            increment_declaration.invoke = null;
        }
        self.handlers = try native.Registry.init(self.a, &.{
            increment_declaration,
            native.question(
                u32,
                u32,
                .{
                    .identity = "task-owner.question.v1",
                    .resource_role = "user",
                    .answer_schema_id = "task-owner.answer.v1",
                },
                present,
            ),
            native.inbox.declaration(u32),
        });
        self.handlers_live = true;
    }

    fn initProfile(self: *OwnerRecoveryFixture) !void {
        self.grants = undefined;
        for (&self.grants, self.handlers.entries) |*grant, entry| grant.* = .{
            .identity = entry.declaration.identity,
            .resource_role = entry.declaration.resource_role,
            .resource_identity = self.application.image_identity,
        };
        self.configured = 37;
        self.resource_set = @splat("immutable snapshot bytes");
        self.profile = .{
            .id = "offline",
            .runtime_identity = @splat(42),
            .bytes = "fixed-profile",
            .environment = &self.configured,
            .resources = &self.resource_set,
            .authority = .{ .grants = &self.grants, .principal = "test", .tenant = "test" },
        };
        const oversized_resources: [66][]const u8 = @splat("immutable snapshot bytes");
        var oversized_profile = self.profile;
        oversized_profile.resources = &oversized_resources;
        try std.testing.expect(
            !std.mem.eql(
                u8,
                &(try self.profile.resourceIdentity(self.a, self.application.image_identity)),
                &(try oversized_profile.resourceIdentity(self.a, self.application.image_identity)),
            ),
        );
        for (&self.grants) |*grant| grant.resource_identity = try self.profile.resourceIdentity(
            self.a,
            self.application.image_identity,
        );
    }

    fn initOwner(self: *OwnerRecoveryFixture) !void {
        self.temporary = std.testing.tmpDir(.{});
        self.temporary_live = true;
        self.path_buffer = undefined;
        self.length = try self.temporary.dir.realPath(self.io, &self.path_buffer);
        self.path = try std.fmt.allocPrint(
            self.a,
            "{s}/state",
            .{self.path_buffer[0..self.length]},
        );
        self.path_live = true;
        try self.openOwner();
        self.arena = std.heap.ArenaAllocator.init(self.a);
        self.arena_live = true;
        self.frame = self.arena.allocator();
    }

    fn submit(self: *OwnerRecoveryFixture) !void {
        self.accepted = try self.service.submit(self.frame, "submit", 20);
        const duplicate = try self.service.submit(self.frame, "submit", 20);
        try std.testing.expect(duplicate.replayed);
        try std.testing.expectEqualSlices(u8, &self.accepted.receipt.task, &duplicate.receipt.task);
        try std.testing.expectError(
            error.OperationConflict,
            self.service.submit(self.frame, "submit", 21),
        );
        // Queuing typed input does not execute under the current launch profile.
        // A compatible application can accept it before restoring the task profile.
        self.service.profile.bytes = "another launch profile";
        self.queued_message = try self.service.message(
            self.frame,
            "message",
            self.accepted.receipt.task,
            9,
        );
        self.service.profile.bytes = self.profile.bytes;
    }

    fn acquire(self: *OwnerRecoveryFixture) !void {
        var calls: usize = 0;
        self.retried = false;
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            if (step == .work) {
                if (!try self.acquireIncrement(step.work)) continue;
                calls += 1;
                break;
            }
        }
        try std.testing.expectEqual(1, calls);
        try std.testing.expectEqual(
            @as(u32, if (self.captured) 2 else 1),
            try self.namespace.store.capabilityAttempts(
                self.accepted.receipt.task,
                "task-owner.increment.v1",
            ),
        );
        try std.testing.expectEqual(
            @as(u32, 0),
            try self.namespace.store.capabilityAttempts(
                self.accepted.receipt.task,
                "another-capability",
            ),
        );
    }

    fn acquireIncrement(self: *OwnerRecoveryFixture, work: native.tasks.Work) !bool {
        const ctx: native.Context = .{
            .allocator = self.frame,
            .io = self.io,
            .authority = &self.profile.authority,
            .task_id = "test",
            .profile = self.profile.bytes,
            .environment = self.profile.environment,
            .checks = self.service.workChecks(),
        };
        if (self.captured and !self.retried) {
            try self.service.notSent(self.frame, work);
            const archive_path = try std.fmt.allocPrint(
                self.frame,
                "{s}/not-sent.bundle",
                .{self.path_buffer[0..self.length]},
            );
            _ = try self.service.exportCheckpoint(
                self.frame,
                self.accepted.receipt.task,
                archive_path,
            );
            var stopped = try self.service.task(self.frame, self.accepted.receipt.task);
            defer stopped.deinit();
            _ = try self.service.resumeTask(
                self.frame,
                "retry-not-sent",
                self.accepted.receipt.task,
                stopped.value.revision,
            );
            self.retried = true;
            return false;
        }
        var request = try protocol.decode(protocol.Request, self.frame, work.request);
        defer request.deinit();
        const reply = if (work.entry.declaration.capture) |adapter| (try adapter.acquire(
            ctx,
            work.prepared.?,
        )).captured else try work.entry.declaration.invoke.?(
            ctx,
            request.value.binding.payload,
        );
        try self.service.acquire(self.frame, work, reply);
        if (self.captured) {
            const saved = (try self.namespace.store.recordBytes(
                self.frame,
                "capture",
                work.attempt,
                work.task,
            )) orelse return error.MissingRawCapture;
            try std.testing.expect(saved.len != 0);
        }
        return true;
    }

    fn restart(self: *OwnerRecoveryFixture) !void {
        // Restart at durable acquisition, before Kosmos consumes the reply.
        try self.closeOwner();
        self.namespace = try native.Namespace.open(self.a, self.io, self.path);
        self.namespace_live = true;
        try std.testing.expectEqual(
            @as(u32, if (self.captured) 2 else 1),
            try self.namespace.store.capabilityAttempts(
                self.accepted.receipt.task,
                "task-owner.increment.v1",
            ),
        );
        // Both fixtures preserve the exact image and value types. Independently
        // changing either nominal application or message identity must still reject
        // new input, while retaining access to the old task and its queued message.
        inline for (.{
            MessageContract("another-application", T.message_schema_id),
            MessageContract(T.application_id, "another-message-schema"),
        }) |Other| {
            var other = try native.tasks.Service(Other).init(
                self.a,
                self.io,
                &self.namespace,
                self.assets,
                &self.application,
                self.handlers,
                self.profile,
            );
            defer expectCleanup(other.close(self.frame));
            var visible = try other.task(self.frame, self.accepted.receipt.task);
            defer visible.deinit();
            try std.testing.expectEqual(1, visible.value.messages.items.len);
            const generation = self.namespace.store.head.generation;
            try std.testing.expectError(
                error.IncompatibleProfile,
                other.message(self.frame, "foreign-message", self.accepted.receipt.task, 10),
            );
            try std.testing.expectEqual(generation, self.namespace.store.head.generation);
        }
        self.service = try native.tasks.Service(T).init(
            self.a,
            self.io,
            &self.namespace,
            self.assets,
            &self.application,
            self.handlers,
            self.profile,
        );
        self.service_live = true;
    }

    fn resumeOwner(self: *OwnerRecoveryFixture) !void {
        const frozen = try self.service.frozenInputs(self.frame, self.accepted.receipt.task);
        try std.testing.expectEqual(65, frozen.resources.len);
        try std.testing.expectEqualStrings(self.profile.bytes, frozen.profile);
        try std.testing.expectEqualStrings(self.profile.resources[0], frozen.resources[0]);
        try std.testing.expect(try self.service.pump(self.frame) == .idle);
        var status = try self.service.task(self.frame, self.accepted.receipt.task);
        defer status.deinit();
        self.service.profile.runtime_identity = @splat(43);
        try std.testing.expectError(
            error.IncompatibleProfile,
            self.service.resumeTask(
                self.frame,
                "resume",
                self.accepted.receipt.task,
                status.value.revision,
            ),
        );
        self.service.profile.runtime_identity = self.profile.runtime_identity;
        self.service.profile.resources = &.{"changed snapshot bytes"};
        try std.testing.expectError(
            error.IncompatibleProfile,
            self.service.resumeTask(
                self.frame,
                "resume",
                self.accepted.receipt.task,
                status.value.revision,
            ),
        );
        self.service.profile.resources = self.profile.resources;
        _ = try self.service.resumeTask(
            self.frame,
            "resume",
            self.accepted.receipt.task,
            status.value.revision,
        );
    }

    fn captureBoundaries(self: *OwnerRecoveryFixture) !void {
        if (self.captured) {
            // Recover/interpret the raw acquisition, then test the settled boundary
            // before Kosmos consumes it, using the non-inference adapter fixture.
            try std.testing.expect(try self.service.pump(self.frame) == .progressed);
            try checkCaptureImport(
                self.a,
                self.frame,
                self.io,
                &self.service,
                &self.namespace,
                &self.service_live,
                &self.namespace_live,
                self.path,
                self.path_buffer[0..self.length],
                self.accepted.receipt.task,
                "settled-capture",
            );
        }
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            try std.testing.expect(step != .work);
            if (step == .waiting) break;
        }
        if (self.captured) {
            try checkCaptureImport(
                self.a,
                self.frame,
                self.io,
                &self.service,
                &self.namespace,
                &self.service_live,
                &self.namespace_live,
                self.path,
                self.path_buffer[0..self.length],
                self.accepted.receipt.task,
                "historical-capture",
            );
        }
    }

    fn answer(self: *OwnerRecoveryFixture) !void {
        self.question = (try self.service.pendingQuestion(
            self.frame,
            self.accepted.receipt.task,
        )) orelse return error.ExpectedQuestion;
        self.question_live = true;
        try std.testing.expectError(
            error.StaleInteraction,
            self.service.respond(
                self.frame,
                "unknown-question",
                self.accepted.receipt.task,
                @splat(0),
                self.question.value.revision,
                self.question.value.request_digest,
                "task-owner.answer.v1",
                .{ .number_string = "7" },
            ),
        );
        self.answered = try self.service.respond(
            self.frame,
            "answer",
            self.accepted.receipt.task,
            self.question.value.id,
            self.question.value.revision,
            self.question.value.request_digest,
            "task-owner.answer.v1",
            .{ .number_string = "7" },
        );
        try std.testing.expect(!self.answered.replayed);
    }

    fn settleInbox(self: *OwnerRecoveryFixture) !void {
        var imported_inbox = false;
        var checked_consumed_history = false;
        var queue_client: native.client.Client(T) = .{ .service = &self.service };
        var queue_params = native.json.object();
        try native.json.put(
            self.frame,
            &queue_params,
            "task_id",
            native.json.string(
                try self.frame.dupe(u8, &std.fmt.bytesToHex(self.accepted.receipt.task, .lower)),
            ),
        );
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            try std.testing.expect(step != .work);
            if (!imported_inbox) {
                const queue = (try queue_client.call(
                    self.frame,
                    .@"task.status",
                    queue_params,
                )).object.get(
                    "pending_messages",
                ).?.array.items;
                if (queue.len != 0 and std.mem.eql(
                    u8,
                    queue[0].object.get("disposition").?.string,
                    "acquired",
                )) {
                    try self.importAcquiredInbox();
                    imported_inbox = true;
                }
            }
            if (!checked_consumed_history) {
                var saved = try self.service.task(self.frame, self.accepted.receipt.task);
                defer saved.deinit();
                if (saved.value.outcome_kind == .yielded) {
                    try rejectRequeuedHistory(
                        self.frame,
                        &self.service,
                        &self.namespace,
                        saved.value,
                        self.queued_message.receipt.message.?,
                        self.path_buffer[0..self.length],
                    );
                    checked_consumed_history = true;
                }
            }
            if (step == .idle) break;
        }
        try std.testing.expect(checked_consumed_history);
        try std.testing.expect(imported_inbox);
        try std.testing.expectEqual(self.captured, self.retried);
    }

    fn importAcquiredInbox(self: *OwnerRecoveryFixture) !void {
        self.phase = "export acquired inbox";
        const archive_path = try std.fmt.allocPrint(
            self.frame,
            "{s}/acquired-inbox.bundle",
            .{self.path_buffer[0..self.length]},
        );
        _ = try self.service.exportCheckpoint(
            self.frame,
            self.accepted.receipt.task,
            archive_path,
        );
        const imported_path = try std.fmt.allocPrint(
            self.frame,
            "{s}/imported-inbox",
            .{self.path_buffer[0..self.length]},
        );
        // The native SQLite heap admits one connection per process.
        // Park and close the source before opening the copied state.
        try self.closeOwner();
        try self.verifyImportedInbox(archive_path, imported_path);
        self.phase = "reopen original owner";
        try self.openOwner();
        var parked = try self.service.task(self.frame, self.accepted.receipt.task);
        defer parked.deinit();
        _ = try self.service.resumeTask(
            self.frame,
            "resume-after-inbox-export",
            self.accepted.receipt.task,
            parked.value.revision,
        );
        self.phase = "finish original owner";
    }

    fn verifyImportedInbox(
        self: *OwnerRecoveryFixture,
        archive_path: []const u8,
        imported_path: []const u8,
    ) !void {
        self.phase = "open acquired inbox destination";
        var imported_namespace = try native.Namespace.open(self.a, self.io, imported_path);
        defer expectCleanup(imported_namespace.close());
        var imported_service = try native.tasks.Service(T).init(
            self.a,
            self.io,
            &imported_namespace,
            self.assets,
            &self.application,
            self.handlers,
            self.profile,
        );
        defer expectCleanup(imported_service.close(self.frame));
        self.phase = "import acquired inbox";
        const imported = try imported_service.importCheckpoint(
            self.frame,
            "import-acquired",
            archive_path,
        );
        var saved = try imported_service.task(self.frame, imported.receipt.task);
        defer saved.deinit();
        self.phase = "resume acquired inbox";
        try std.testing.expectError(
            error.CustodyNotLocal,
            imported_service.resumeTask(
                self.frame,
                "resume-imported",
                imported.receipt.task,
                saved.value.revision,
            ),
        );
        try std.testing.expectEqual(.idle, try imported_service.pump(self.frame));
        var copied_message = try protean.contracts.decodeOwned(
            native.testing.state.Message,
            self.frame,
            (try imported_namespace.store.recordBytes(
                self.frame,
                "message",
                self.queued_message.receipt.message.?,
                imported.receipt.task,
            )).?,
        );
        defer copied_message.deinit();
        try std.testing.expectEqual(.acquired, copied_message.value.disposition);
    }

    fn completedValue(self: *OwnerRecoveryFixture) !void {
        self.completed = try self.service.task(self.frame, self.accepted.receipt.task);
        self.completed_live = true;
        try std.testing.expect(self.completed.value.terminal());
        const result = try self.namespace.store.object(
            self.frame,
            self.completed.value.result.?,
            128 * 1024,
        );
        self.decoded = try protean.contracts.decodeOwned(T.Output, self.frame, result);
        self.decoded_live = true;
        try std.testing.expectEqual(7, self.decoded.value.answer);
        try std.testing.expect(self.decoded.value.inbox == .message);
        try std.testing.expectEqual(9, self.decoded.value.inbox.message.value);
        try std.testing.expectEqualStrings(
            &std.fmt.bytesToHex(self.queued_message.receipt.message.?, .lower),
            self.decoded.value.inbox.message.id.bytes,
        );
    }

    fn answerReplay(self: *OwnerRecoveryFixture) !void {
        const replayed_answer = try self.service.respond(
            self.frame,
            "answer",
            self.accepted.receipt.task,
            self.question.value.id,
            self.question.value.revision,
            self.question.value.request_digest,
            "task-owner.answer.v1",
            .{ .number_string = "7" },
        );
        try std.testing.expect(replayed_answer.replayed);
        try std.testing.expectEqualSlices(
            u8,
            &self.answered.receipt.id,
            &replayed_answer.receipt.id,
        );
        try std.testing.expectError(
            error.AnswerConflict,
            self.service.respond(
                self.frame,
                "answer-conflict",
                self.accepted.receipt.task,
                self.question.value.id,
                self.question.value.revision,
                self.question.value.request_digest,
                "task-owner.answer.v1",
                .{ .number_string = "8" },
            ),
        );
        try std.testing.expect((try self.service.submit(self.frame, "submit", 20)).replayed);
        self.service.profile.bytes = "changed alias target";
        try std.testing.expect((try self.service.submit(self.frame, "submit", 20)).replayed);
        self.service.profile.bytes = self.profile.bytes;
        try std.testing.expectError(
            error.OperationConflict,
            self.service.requestCancel(self.frame, "submit", self.accepted.receipt.task, "cancel"),
        );
    }

    fn publicResult(self: *OwnerRecoveryFixture) !void {
        self.client = .{ .service = &self.service };
        self.params = native.json.object();
        try native.json.put(
            self.frame,
            &self.params,
            "task_id",
            native.json.string(
                try self.frame.dupe(u8, &std.fmt.bytesToHex(self.accepted.receipt.task, .lower)),
            ),
        );
        const public_result = try self.client.call(self.frame, .@"task.result", self.params);
        try std.testing.expect(public_result.object.get("ready").?.bool);
        try std.testing.expectEqualStrings(
            "completed",
            public_result.object.get("status").?.string,
        );
        const public_outcome = public_result.object.get("outcome").?;
        try std.testing.expect(public_outcome.object.get("value") == null);
        self.result_reference = public_outcome.object.get("value_ref").?;
    }

    fn resultBytes(self: *OwnerRecoveryFixture) !void {
        self.read_params = native.json.object();
        try native.json.put(
            self.frame,
            &self.read_params,
            "task_id",
            self.params.object.get("task_id").?,
        );
        try native.json.put(
            self.frame,
            &self.read_params,
            "artifact_id",
            self.result_reference.object.get("artifact_id").?,
        );
        try native.json.put(self.frame, &self.read_params, "length", native.json.string("32768"));
        var reconstructed: std.array_list.Managed(u8) = .init(self.frame);
        var complete = false;
        while (reconstructed.items.len < 128 * 1024) {
            try native.json.put(
                self.frame,
                &self.read_params,
                "offset",
                native.json.string(
                    try std.fmt.allocPrint(self.frame, "{d}", .{reconstructed.items.len}),
                ),
            );
            const chunk = try self.client.call(self.frame, .@"artifact.read", self.read_params);
            const encoded = chunk.object.get("data").?.string;
            const decoder = std.base64.url_safe_no_pad.Decoder;
            const bytes = try self.frame.alloc(u8, try decoder.calcSizeForSlice(encoded));
            try decoder.decode(bytes, encoded);
            try std.testing.expect(bytes.len > 0);
            try reconstructed.appendSlice(bytes);
            try std.testing.expect(reconstructed.items.len <= 128 * 1024);
            if (chunk.object.get("eof").?.bool) {
                complete = true;
                break;
            }
        }
        try std.testing.expect(complete);
        try std.testing.expectEqualSlices(
            u8,
            try native.json.canonical(
                self.frame,
                try native.values.toJson(T.Output, self.frame, self.decoded.value),
            ),
            reconstructed.items,
        );
    }

    fn publicHistory(self: *OwnerRecoveryFixture) !void {
        if (!self.captured) try largeArtifactBatch(&self.service, self.accepted.receipt.task);
        const events = try self.client.events(self.frame, self.accepted.receipt.task, 0, 128);
        self.history = events.object.get("events").?.array.items;
        var consumed: usize = 0;
        var completed_events: usize = 0;
        for (self.history) |event| {
            const kind = event.object.get("type").?.string;
            if (std.mem.eql(u8, kind, "message_consumed")) consumed += 1;
            if (std.mem.eql(u8, kind, "completed")) completed_events += 1;
        }
        try std.testing.expectEqual(1, consumed);
        try std.testing.expectEqual(1, completed_events);
        try std.testing.expectError(
            error.InvalidParams,
            self.client.events(
                self.frame,
                self.accepted.receipt.task,
                self.completed.value.event_high + 1,
                128,
            ),
        );
    }

    fn disclosure(self: *OwnerRecoveryFixture) !void {
        self.service.profile.authority.disclosure = false;
        try std.testing.expectError(
            error.Denied,
            self.client.call(self.frame, .@"task.result", self.params),
        );
        try std.testing.expectError(
            error.Denied,
            self.client.call(self.frame, .@"artifact.read", self.read_params),
        );
        _ = self.read_params.object.swapRemove("task_id");
        try std.testing.expectError(
            error.Denied,
            self.client.call(self.frame, .@"artifact.read", self.read_params),
        );
        try std.testing.expectError(error.Denied, self.service.submit(self.frame, "submit", 20));
        self.service.profile.authority.disclosure = true;
    }

    fn cancelUnsent(self: *OwnerRecoveryFixture) !void {
        self.no_send = try self.service.submit(self.frame, "no-send", 20);
        var dispatched: ?native.tasks.Work = null;
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            if (step == .work) {
                dispatched = step.work;
                break;
            }
        }
        try std.testing.expect(dispatched != null);
        try self.service.notSent(self.frame, dispatched.?);
        _ = try self.service.message(
            self.frame,
            "message-before-cancel",
            self.no_send.receipt.task,
            11,
        );
        try self.checkOverflowQueue();
        _ = try self.service.requestCancel(
            self.frame,
            "cancel-no-send",
            self.no_send.receipt.task,
            "stop before invocation",
        );
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            try std.testing.expect(step != .work);
            if (step == .idle) break;
        }
    }

    fn checkOverflowQueue(self: *OwnerRecoveryFixture) !void {
        for (0..16) |i| _ = try self.service.message(
            self.frame,
            try std.fmt.allocPrint(self.frame, "queued-beyond-old-limit-{d}", .{i}),
            self.no_send.receipt.task,
            @intCast(i),
        );
        var overflow_queue_params = native.json.object();
        try native.json.put(
            self.frame,
            &overflow_queue_params,
            "task_id",
            native.json.string(
                try self.frame.dupe(u8, &std.fmt.bytesToHex(self.no_send.receipt.task, .lower)),
            ),
        );
        const queue_status = try self.client.call(
            self.frame,
            .@"task.status",
            overflow_queue_params,
        );
        try std.testing.expectEqualStrings(
            "17",
            queue_status.object.get("pending_message_count").?.string,
        );
        try std.testing.expectEqual(
            16,
            queue_status.object.get("pending_messages").?.array.items.len,
        );
        try std.testing.expect(queue_status.object.get("pending_messages_truncated").?.bool);
        const queued_history = try self.client.events(
            self.frame,
            self.no_send.receipt.task,
            0,
            128,
        );
        var queue_events: usize = 0;
        for (queued_history.object.get("events").?.array.items) |event| {
            if (std.mem.eql(
                u8,
                event.object.get("type").?.string,
                "message_queued",
            )) queue_events += 1;
        }
        try std.testing.expectEqual(17, queue_events);
    }

    fn cancelledArchive(self: *OwnerRecoveryFixture) !void {
        self.cancelled = try self.service.task(self.frame, self.no_send.receipt.task);
        self.cancelled_live = true;
        try std.testing.expectEqual(.cancelled, self.cancelled.value.outcome_kind);
        self.cancelled_archive = try std.fmt.allocPrint(self.frame, "{s}/not-consumed.bundle", .{
            self.path_buffer[0..self.length],
        });
        _ = try self.service.exportCheckpoint(
            self.frame,
            self.no_send.receipt.task,
            self.cancelled_archive,
        );
        self.omitted_message = try std.fmt.allocPrint(
            self.frame,
            "{s}/not-consumed-omitted.bundle",
            .{self.path_buffer[0..self.length]},
        );
        try omitArchiveFact(
            self.frame,
            self.io,
            self.cancelled.value,
            self.cancelled_archive,
            self.omitted_message,
            .message_not_consumed,
        );
        try self.closeOwner();
        {
            const target = try std.fmt.allocPrint(self.frame, "{s}/not-consumed-import", .{
                self.path_buffer[0..self.length],
            });
            var destination = try native.Namespace.open(self.a, self.io, target);
            defer expectCleanup(destination.close());
            var imported = try native.tasks.Service(T).init(
                self.a,
                self.io,
                &destination,
                self.assets,
                &self.application,
                self.handlers,
                self.profile,
            );
            defer expectCleanup(imported.close(self.frame));
            try std.testing.expectError(
                error.InvalidArchive,
                imported.importCheckpoint(self.frame, "import-settlement", self.omitted_message),
            );
            const admitted = try imported.importCheckpoint(
                self.frame,
                "import-settlement",
                self.cancelled_archive,
            );
            try std.testing.expectEqualSlices(
                u8,
                &self.no_send.receipt.task,
                &admitted.receipt.task,
            );
        }
        try self.openOwner();
    }

    fn captureFailures(self: *OwnerRecoveryFixture) !void {
        if (!self.captured) return;
        try self.disposeRefusedCapture(try self.uninterpretableCapture());
        try self.interpretBeforeCancellation();
        for (std.enums.values(CapturingIncrement.HostFault)) |kind| {
            try self.transientInterpretation(kind);
        }
        for ([_]anyerror{
            error.Busy,
            error.Capacity,
            error.Closed,
            error.Constraint,
            error.AlreadyOpen,
            error.RecoveryRequired,
        }) |err| {
            CapturingIncrement.dependency_error = err;
            defer CapturingIncrement.dependency_error = null;
            try self.transientInterpretation(.dependencies);
        }
        try self.ownerFailuresPropagate();
        try self.failedCapturePublication();
    }

    const RefusedCapture = struct { task: [16]u8, occurrence: [32]u8, attempt: [32]u8 };

    fn uninterpretableCapture(self: *OwnerRecoveryFixture) !RefusedCapture {
        const uninterpretable = try self.service.submit(self.frame, "uninterpretable-capture", 20);
        var captured_work: ?native.tasks.Work = null;
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            if (step == .work) {
                captured_work = step.work;
                break;
            }
        }
        try std.testing.expect(captured_work != null);
        const invalid_raw = "captured bytes that cannot be interpreted";
        const capture_id = captured_work.?.attempt;
        try self.service.acquire(self.frame, captured_work.?, invalid_raw);
        const interpretations = CapturingIncrement.interpretations;
        try self.closeOwner();
        try self.openOwner();
        try std.testing.expectEqual(interpretations, CapturingIncrement.interpretations);
        var pending_capture = try self.service.task(self.frame, uninterpretable.receipt.task);
        defer pending_capture.deinit();
        _ = try self.service.resumeTask(
            self.frame,
            "interpret-retained-capture",
            uninterpretable.receipt.task,
            pending_capture.value.revision,
        );
        try std.testing.expect(try self.service.pump(self.frame) == .waiting);
        const saved_capture = (try self.namespace.store.recordBytes(
            self.frame,
            "capture",
            capture_id,
            uninterpretable.receipt.task,
        )).?;
        const Ref = @TypeOf(pending_capture.value.profile);
        const Captured = struct {
            task: [16]u8,
            occurrence: [32]u8,
            attempt: [32]u8,
            request: Ref,
            response: ?Ref,
            disposition: enum { complete, definitely_not_sent, unknown },
            projection: ?struct {
                reply: Ref,
                objects: protean.contracts.Vector(Ref, null),
                output_tokens: ?u64,
            },
            reconciliation: ?[32]u8,
        };
        var decoded_capture = try protean.contracts.decodeOwned(
            Captured,
            self.frame,
            saved_capture,
        );
        defer decoded_capture.deinit();
        try std.testing.expect(decoded_capture.value.projection == null);
        try std.testing.expectEqualStrings(
            invalid_raw,
            try self.namespace.store.object(self.frame, decoded_capture.value.response.?, null),
        );
        _ = try self.namespace.store.auditRetention(
            self.handlers,
            self.application.image_identity,
        );
        try std.testing.expect(!self.namespace.store.fenced);
        return .{
            .task = uninterpretable.receipt.task,
            .occurrence = pending_capture.value.current_occurrence.?,
            .attempt = capture_id,
        };
    }

    fn occurrenceRecord(
        self: *OwnerRecoveryFixture,
        task: [16]u8,
        id: [32]u8,
    ) !native.testing.occurrence.Occurrence {
        const bytes = (try self.namespace.store.recordBytes(
            self.frame,
            "occurrence",
            id,
            task,
        )) orelse return error.MissingOccurrence;
        return (try protean.contracts.decodeOwned(
            native.testing.occurrence.Occurrence,
            self.frame,
            bytes,
        )).value;
    }

    fn disposeRefusedCapture(self: *OwnerRecoveryFixture, refused: RefusedCapture) !void {
        try std.testing.expect(
            (try self.occurrenceRecord(refused.task, refused.occurrence)).state == .refused,
        );
        const interpretations = CapturingIncrement.interpretations;
        _ = try self.service.requestCancel(
            self.frame,
            "dispose-refused-capture",
            refused.task,
            "dispose the refused capture",
        );
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            try std.testing.expect(step != .work);
            if (step == .idle) break;
        }
        try std.testing.expectEqual(interpretations, CapturingIncrement.interpretations);
        var disposed = try self.service.task(self.frame, refused.task);
        defer disposed.deinit();
        try std.testing.expectEqual(.cancelled, disposed.value.outcome_kind);
        try std.testing.expectEqualDeep(
            native.testing.occurrence.Admitted{ .disposed = .{ .id = refused.attempt } },
            (try self.occurrenceRecord(refused.task, refused.occurrence)).state.admitted,
        );
        _ = try self.namespace.store.auditRetention(
            self.handlers,
            self.application.image_identity,
        );
        try std.testing.expect(!self.namespace.store.fenced);
        try self.importDisposedCapture(refused.task);
    }

    fn importDisposedCapture(self: *OwnerRecoveryFixture, task: [16]u8) !void {
        const root = self.path_buffer[0..self.length];
        const bundle = try std.fmt.allocPrint(self.frame, "{s}/disposed.bundle", .{root});
        _ = try self.service.exportCheckpoint(self.frame, task, bundle);
        try self.closeOwner();
        {
            const target = try std.fmt.allocPrint(self.frame, "{s}/disposed-import", .{root});
            var destination = try native.Namespace.open(self.a, self.io, target);
            defer expectCleanup(destination.close());
            var imported = try native.tasks.Service(T).init(
                self.a,
                self.io,
                &destination,
                self.assets,
                &self.application,
                self.handlers,
                self.profile,
            );
            defer expectCleanup(imported.close(self.frame));
            const admitted =
                try imported.importCheckpoint(self.frame, "import-disposed", bundle);
            try std.testing.expectEqualSlices(u8, &task, &admitted.receipt.task);
        }
        try self.openOwner();
    }

    fn interpretBeforeCancellation(self: *OwnerRecoveryFixture) !void {
        const launched = try evaluator.launch(self.a, self.application.image, null);
        defer expectCleanup(launched.close());
        var profile = self.profile;
        profile.roots = launched.roots;
        var service = try native.tasks.Service(T).init(
            self.a,
            self.io,
            &self.namespace,
            self.assets,
            &self.application,
            self.handlers,
            profile,
        );
        defer expectCleanup(service.close(self.frame));
        const interpretable = try service.submit(self.frame, "cancelled-capture", 20);
        var captured_work: ?native.tasks.Work = null;
        for (0..32) |_| {
            const step = try service.pump(self.frame);
            if (step == .work) {
                captured_work = step.work;
                break;
            }
        }
        try std.testing.expect(captured_work != null);
        try service.acquire(self.frame, captured_work.?, "raw-response:21");
        var pending = try service.task(self.frame, interpretable.receipt.task);
        defer pending.deinit();
        const occurrence_id = pending.value.current_occurrence.?;
        _ = try service.requestCancel(
            self.frame,
            "cancel-interpretable-capture",
            interpretable.receipt.task,
            "interpretation precedes cancellation",
        );
        try self.expectSkippedInterpretationRejected(interpretable.receipt.task);
        var recorder: native.testing.root_turns.Recorder = .{
            .allocator = self.a,
            .store = &self.namespace.store,
        };
        defer recorder.deinit();
        launched.witness.observe(recorder.observer());
        defer launched.witness.observe(null);
        for (0..32) |_| {
            try self.namespace.barrier();
            const step = try service.pump(self.frame);
            if (recorder.failure) |err| return err;
            for (recorder.underived.items) |turn|
                if (turn.omission == .no_turn_due) return error.CancellationWithoutRefusal;
            try std.testing.expect(step != .work);
            if (step == .idle) break;
        } else return error.PumpDidNotSettle;
        const settled = try self.occurrenceRecord(interpretable.receipt.task, occurrence_id);
        try std.testing.expect(settled.state == .admitted and settled.state.admitted == .reply);
        try std.testing.expectEqualSlices(
            u8,
            &captured_work.?.attempt,
            &settled.state.admitted.reply.attempt,
        );
    }

    fn expectSkippedInterpretationRejected(self: *OwnerRecoveryFixture, task: [16]u8) !void {
        try self.namespace.barrier();
        var recorder: native.testing.root_turns.Recorder = .{
            .allocator = self.a,
            .store = &self.namespace.store,
        };
        defer recorder.deinit();
        const observer = recorder.observer();
        observer.handoff(observer.context, task, .{ .advance = .{
            .control = .{ .cancel = .{ .text = "interpretation precedes cancellation" } },
            .quantum = 0,
        } });
        if (recorder.failure) |err| return err;
        try std.testing.expectEqual(1, recorder.underived.items.len);
        try std.testing.expectEqual(.no_turn_due, recorder.underived.items[0].omission);
    }

    fn pumpUntilIdle(self: *OwnerRecoveryFixture) !void {
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            try std.testing.expect(step != .work);
            if (step == .idle) return;
        }
        return error.PumpDidNotSettle;
    }

    fn transientInterpretation(
        self: *OwnerRecoveryFixture,
        kind: CapturingIncrement.HostFault,
    ) !void {
        const label = if (CapturingIncrement.dependency_error) |err|
            @errorName(err)
        else
            @tagName(kind);
        const submitted = try self.service.submit(
            self.frame,
            try std.fmt.allocPrint(self.frame, "transient-{s}-capture", .{label}),
            20,
        );
        const task = submitted.receipt.task;
        var captured_work: ?native.tasks.Work = null;
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            if (step == .work) {
                captured_work = step.work;
                break;
            }
        }
        try std.testing.expect(captured_work != null);
        try self.service.acquire(self.frame, captured_work.?, "raw-response:21");
        const occurrence_id = captured_work.?.occurrence;
        CapturingIncrement.fault = kind;
        defer CapturingIncrement.fault = null;
        _ = try self.service.requestCancel(
            self.frame,
            try std.fmt.allocPrint(self.frame, "cancel-transient-{s}", .{label}),
            task,
            "a host fault is not a refusal",
        );
        const interpretations = CapturingIncrement.interpretations;
        try self.pumpUntilIdle();
        try std.testing.expectEqual(interpretations + 1, CapturingIncrement.interpretations);
        const pending = try self.occurrenceRecord(task, occurrence_id);
        try std.testing.expect(pending.state == .captured);
        try std.testing.expectEqual(captured_work.?.attempt, pending.state.captured.id);
        var parked = try self.service.task(self.frame, task);
        defer parked.deinit();
        try std.testing.expect(!parked.value.terminal());
        try std.testing.expectEqual(.parked, parked.value.schedule);
        try std.testing.expect(parked.value.blocker == .unavailable_environment);
        CapturingIncrement.fault = null;
        _ = try self.service.resumeTask(
            self.frame,
            try std.fmt.allocPrint(self.frame, "resume-transient-{s}", .{label}),
            task,
            parked.value.revision,
        );
        try self.pumpUntilIdle();
        const settled = try self.occurrenceRecord(task, occurrence_id);
        try std.testing.expect(settled.state == .admitted and settled.state.admitted == .reply);
        try std.testing.expectEqual(captured_work.?.attempt, settled.state.admitted.reply.attempt);
        var result = try horos.data.invocation.decode(
            horos.data.invocation.Result,
            self.frame,
            try self.namespace.store.acquiredObject(
                self.frame,
                settled.state.admitted.reply.reply,
                null,
            ),
        );
        defer result.deinit();
        var reply = try protean.contracts.decodeOwned(u32, self.frame, result.value.value);
        defer reply.deinit();
        try std.testing.expectEqual(21, reply.value);
        try std.testing.expect(!self.namespace.store.fenced);
    }

    fn storageFailure(
        self: *OwnerRecoveryFixture,
        task: [16]u8,
        occurrence_id: [32]u8,
        secondary: bool,
    ) !void {
        const store = &self.namespace.store;
        const ref = blk: {
            try store.begin();
            errdefer store.rollback();
            const blob: [2048]u8 = @splat('x');
            const object = try store.putObject(&blob);
            try self.namespace.commit("test.storage-probe");
            break :blk object;
        };
        var probe = CapturingIncrement.StorageProbe{
            .owner = &self.namespace,
            .ref = ref,
            .secondary = secondary,
        };
        CapturingIncrement.storage_probe = &probe;
        defer CapturingIncrement.storage_probe = null;
        self.expectInterpretationError(task, occurrence_id, error.Capacity) catch |err| {
            try std.testing.expect(probe.observed);
            if (err == error.TestExpectedError) return error.StorageFaultParked;
            return err;
        };
        try std.testing.expect(probe.observed);
    }

    fn ownerFailuresPropagate(self: *OwnerRecoveryFixture) !void {
        const submitted = try self.service.submit(self.frame, "owner-failure-capture", 20);
        const task = submitted.receipt.task;
        var captured_work: ?native.tasks.Work = null;
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            if (step == .work) {
                captured_work = step.work;
                break;
            }
        }
        try std.testing.expect(captured_work != null);
        try self.service.acquire(self.frame, captured_work.?, "raw-response:21");
        const work = captured_work.?;
        CapturingIncrement.exhausted = true;
        defer CapturingIncrement.exhausted = false;
        try self.expectInterpretationError(task, work.occurrence, error.OutOfMemory);
        CapturingIncrement.exhausted = false;
        for ([_]anyerror{
            error.OutOfMemory,
            error.StorageUnavailable,
            error.CorruptState,
            error.MissingArtifact,
            error.IncompatibleProfile,
            error.InvalidState,
        }) |err| {
            CapturingIncrement.fault = .dependencies;
            defer CapturingIncrement.fault = null;
            CapturingIncrement.dependency_error = err;
            defer CapturingIncrement.dependency_error = null;
            try self.expectInterpretationError(task, work.occurrence, err);
        }
        const database = self.namespace.store.database;
        const limit = try database.blobLimit();
        const interpretations = CapturingIncrement.interpretations;
        try database.limitLength(1024 * 1024);
        const retention = self.expectInterpretationError(task, work.occurrence, error.Capacity);
        try database.limitLength(@intCast(limit));
        try retention;
        try std.testing.expectEqual(interpretations + 1, CapturingIncrement.interpretations);
        for ([_]bool{ false, true }) |secondary|
            try self.storageFailure(task, work.occurrence, secondary);
        const bytes = (try self.namespace.store.recordBytes(
            self.frame,
            "capture",
            work.attempt,
            task,
        )).?;
        const Capture = native.testing.state.Capture;
        const original = (try protean.contracts.decodeOwned(Capture, self.frame, bytes)).value;
        var corrupted = original;
        corrupted.request = original.response.?;
        try self.rewriteCapture(task, work.attempt, corrupted);
        try self.expectInterpretationError(task, work.occurrence, error.CorruptState);
        try self.rewriteCapture(task, work.attempt, original);
        try self.pumpUntilIdle();
        const settled = try self.occurrenceRecord(task, work.occurrence);
        try std.testing.expect(settled.state == .admitted and settled.state.admitted == .reply);
        try std.testing.expect(!self.namespace.store.fenced);
    }

    fn expectInterpretationError(
        self: *OwnerRecoveryFixture,
        task: [16]u8,
        occurrence_id: [32]u8,
        expected: anyerror,
    ) !void {
        const failure = for (0..32) |_| {
            const step = self.service.pump(self.frame) catch |err| break err;
            try std.testing.expect(step != .work);
            if (step == .idle) return error.TestExpectedError;
        } else return error.PumpDidNotSettle;
        try std.testing.expectEqual(expected, failure);
        try std.testing.expect((try self.occurrenceRecord(task, occurrence_id)).state == .captured);
        var current = try self.service.task(self.frame, task);
        defer current.deinit();
        try std.testing.expect(current.value.schedule != .parked);
        try std.testing.expectEqual(null, current.value.blocker);
        try std.testing.expect(!self.namespace.store.fenced);
    }

    fn rewriteCapture(
        self: *OwnerRecoveryFixture,
        task: [16]u8,
        attempt: [32]u8,
        capture: native.testing.state.Capture,
    ) !void {
        try self.namespace.store.begin();
        try self.namespace.store.putRecord(
            native.testing.state.Capture,
            "capture",
            attempt,
            task,
            capture,
        );
        try self.namespace.commit("test.capture-record");
    }

    fn failedCapturePublication(self: *OwnerRecoveryFixture) !void {
        const failing = try self.service.submit(self.frame, "capture-publication-failure", 20);
        var pending: ?native.tasks.Work = null;
        for (0..32) |_| {
            const step = try self.service.pump(self.frame);
            if (step == .work) {
                pending = step.work;
                break;
            }
        }
        try std.testing.expect(pending != null);
        // Freeze the actual database at its current page count. A large raw
        // response needs more pages and must fail before it is acknowledged.
        try self.namespace.store.database.exec("PRAGMA max_page_count=1;");
        const raw = try self.frame.alloc(u8, 1024 * 1024);
        @memset(raw, 0x5a);
        try std.testing.expectError(
            error.Capacity,
            self.service.acquire(self.frame, pending.?, raw),
        );
        try std.testing.expect(self.namespace.store.fenced);
        try self.closeOwner();
        try self.openOwner();
        var unknown = try self.service.task(self.frame, failing.receipt.task);
        defer unknown.deinit();
        try std.testing.expectEqual(
            .unknown,
            try self.service.status(self.frame, unknown.value),
        );
        try std.testing.expectError(
            error.UnsettledOccurrence,
            self.service.resumeTask(
                self.frame,
                "must-not-reissue",
                failing.receipt.task,
                unknown.value.revision,
            ),
        );
        try std.testing.expectEqual(
            1,
            try self.namespace.store.capabilityAttempts(
                failing.receipt.task,
                "task-owner.increment.v1",
            ),
        );
    }

    fn eventPagination(self: *OwnerRecoveryFixture) !void {
        if (!self.captured) {
            try questionReferenceWitness(self.frame, &self.service);
            // Exercise the stored-event projection's byte domain without another
            // application image. Lifecycle production is exercised above; these
            // schema-shaped historical rows isolate pagination and batch framing.
            var large_data = found: {
                for (self.history) |event| {
                    if (std.mem.eql(
                        u8,
                        event.object.get("type").?.string,
                        "input_required",
                    )) break :found event.object.get("data").?;
                }
                return error.ExpectedQuestion;
            };
            const prompt = try self.frame.alloc(u8, 32 * 1024 - 2);
            @memset(prompt, 'q');
            try native.json.put(self.frame, &large_data, "prompt", native.json.string(prompt));
            const event_data = try native.json.canonical(self.frame, large_data);
            var paged = self.completed.value;
            paged.revision += 1;
            try self.namespace.store.begin();
            defer self.namespace.store.rollback();
            for (0..40) |_| {
                paged.event_high += 1;
                try self.namespace.store.putEvent(
                    .{
                        .task = paged.id,
                        .seq = paged.event_high,
                        .revision = paged.revision,
                        .kind = .input_required,
                        .data = .{ .bytes = event_data },
                    },
                );
            }
            try self.namespace.store.putTask(paged, self.completed.value.revision);
            try self.namespace.commit("pagination-domain");
            var cursor = self.completed.value.event_high;
            var seen: usize = 0;
            while (cursor < paged.event_high) {
                var page_arena = std.heap.ArenaAllocator.init(self.a);
                defer page_arena.deinit();
                const pa = page_arena.allocator();
                const page = try self.client.events(pa, paged.id, cursor, 128);
                const next = try native.json.decimal(u64, page.object.get("next_after_seq").?);
                try std.testing.expect(next > cursor);
                seen += page.object.get("events").?.array.items.len;
                var batch: native.json.Value = .{ .array = .init(pa) };
                var id: [128]u8 = @splat(1); // maximum-length, heavily escaped IDs
                for (0..16) |index| {
                    id[0] = @intCast(index + 32);
                    try batch.array.append(
                        try native.protocol.response(
                            pa,
                            native.json.string(try pa.dupe(u8, &id)),
                            page,
                        ),
                    );
                }
                try std.testing.expect(
                    (try native.json.canonical(pa, batch)).len + 1 <= 1024 * 1024,
                );
                cursor = next;
            }
            try std.testing.expectEqual(40, seen);
            try self.checkClosureRetry(paged);
        }
    }

    fn checkClosureRetry(self: *OwnerRecoveryFixture, task: native.testing.state.Task) !void {
        var client: native.client.Client(T) = .{ .service = &self.service };
        const id: [16]u8 = @splat(9);
        client.subscriptions[0] = .{
            .id = id,
            .task = task.id,
            .after = 0,
            .history_generation = self.namespace.event_history_generation +% 1,
        };
        const closed = try checkNotificationRetry(self.frame, &client);
        try std.testing.expectEqualStrings(
            "subscription.closed",
            closed.object.get("method").?.string,
        );
        const params = closed.object.get("params").?.object;
        try std.testing.expectEqualStrings("CursorExpired", params.get("reason").?.string);
        try std.testing.expectEqualStrings(
            &std.fmt.bytesToHex(id, .lower),
            params.get("subscription_id").?.string,
        );
        try std.testing.expectEqualStrings(
            &std.fmt.bytesToHex(task.id, .lower),
            params.get("task_id").?.string,
        );
        try std.testing.expectEqual(
            task.event_floor,
            try native.json.decimal(u64, params.get("earliest_available_seq").?),
        );
        try std.testing.expectEqual(
            task.event_high,
            try native.json.decimal(u64, params.get("high_water_seq").?),
        );
        try std.testing.expect(client.subscriptions[0] == null);
        try std.testing.expect((try client.notification(self.frame)) == null);
    }

    fn closeOwner(self: *OwnerRecoveryFixture) !void {
        try self.service.close(self.frame);
        self.service_live = false;
        try self.namespace.close();
        self.namespace_live = false;
    }

    fn openOwner(self: *OwnerRecoveryFixture) !void {
        self.namespace = try native.Namespace.open(self.a, self.io, self.path);
        self.namespace_live = true;
        self.service = try native.tasks.Service(T).init(
            self.a,
            self.io,
            &self.namespace,
            self.assets,
            &self.application,
            self.handlers,
            self.profile,
        );
        self.service_live = true;
    }

    fn deinit(self: *OwnerRecoveryFixture) void {
        if (self.cancelled_live) self.cancelled.deinit();
        if (self.decoded_live) self.decoded.deinit();
        if (self.completed_live) self.completed.deinit();
        if (self.question_live) self.question.deinit();
        if (self.arena_live) self.arena.deinit();
        if (self.service_live) expectCleanup(self.service.close(self.a));
        if (self.namespace_live) expectCleanup(self.namespace.close());
        if (self.path_live) self.a.free(self.path);
        if (self.temporary_live) self.temporary.cleanup();
        if (self.handlers_live) self.handlers.deinit();
        if (self.application_live) self.application.deinit();
        if (self.manifest_live) self.a.free(self.manifest);
        if (self.admitted_image_live) self.admitted_image.deinit();
    }
};

fn questionReferenceWitness(a: std.mem.Allocator, service: *native.tasks.Service(T)) !void {
    var client: native.client.Client(T) = .{ .service = service, .batch = true };
    for ([_]u32{ 41, 42, 43 }) |input| try questionReferenceInput(a, service, &client, input);
}

fn questionReferenceInput(
    a: std.mem.Allocator,
    service: *native.tasks.Service(T),
    client: *native.client.Client(T),
    input: u32,
) !void {
    const admitted = try service.submit(
        a,
        try std.fmt.allocPrint(a, "question-ref-{d}", .{input}),
        input,
    );
    try presentReferenceQuestion(a, service);
    var saved = (try service.pendingQuestion(
        a,
        admitted.receipt.task,
    )) orelse return error.ExpectedQuestion;
    defer saved.deinit();
    var params = native.json.object();
    try native.json.put(
        a,
        &params,
        "task_id",
        native.json.string(try a.dupe(u8, &std.fmt.bytesToHex(admitted.receipt.task, .lower))),
    );
    const status = try client.call(a, .@"task.status", params);
    const question = status.object.get("question").?;
    try std.testing.expect(question.object.get("prompt") == null);
    const ref = question.object.get("prompt_ref").?;
    try checkQuestionReferenceChannels(a, service, client, admitted.receipt.task, status, ref);
    try native.json.put(a, &params, "artifact_id", ref.object.get("artifact_id").?);
    try native.json.put(a, &params, "question_id", ref.object.get("question_id").?);
    try native.json.put(a, &params, "offset", native.json.string("0"));
    try native.json.put(a, &params, "length", native.json.string("32768"));
    try readQuestionReference(a, client, params, input);
    try native.json.put(
        a,
        &params,
        "artifact_id",
        native.json.string(
            try a.dupe(u8, &std.fmt.bytesToHex(saved.value.request.digest, .lower)),
        ),
    );
    try std.testing.expectError(
        error.ArtifactUnavailable,
        client.call(a, .@"artifact.read", params),
    );
    try native.json.put(a, &params, "artifact_id", ref.object.get("artifact_id").?);
    _ = params.object.swapRemove("question_id");
    try std.testing.expectError(
        error.ArtifactUnavailable,
        client.call(a, .@"artifact.read", params),
    );
    _ = try service.requestCancel(
        a,
        try std.fmt.allocPrint(a, "question-ref-cancel-{d}", .{input}),
        admitted.receipt.task,
        "finished witness",
    );
    for (0..16) |_| {
        const step = try service.pump(a);
        try std.testing.expect(step != .work);
        if (step == .idle) break;
    }
}

fn presentReferenceQuestion(a: std.mem.Allocator, service: *native.tasks.Service(T)) !void {
    var calls: usize = 0;
    for (0..16) |_| {
        const step = try service.pump(a);
        if (step == .work) {
            var request = try protocol.decode(protocol.Request, a, step.work.request);
            defer request.deinit();
            const ctx: native.Context = .{
                .allocator = a,
                .io = service.io,
                .authority = &service.profile.authority,
                .task_id = "test",
                .profile = service.profile.bytes,
                .environment = service.profile.environment,
                .checks = service.workChecks(),
            };
            const reply = try step.work.entry.declaration.invoke.?(
                ctx,
                request.value.binding.payload,
            );
            try service.acquire(a, step.work, reply);
            calls += 1;
        }
        if (step == .waiting or step == .idle) break;
    }
    try std.testing.expectEqual(1, calls);
}

fn checkNotificationRetry(
    a: std.mem.Allocator,
    client: *native.client.Client(T),
) !native.json.Value {
    const before = client.subscriptions[0];
    var count = std.testing.FailingAllocator.init(a, .{});
    const expected = (try client.notification(count.allocator())).?;
    const after = client.subscriptions[0];
    try std.testing.expect(count.allocations > 0);

    client.subscriptions[0] = before;
    var fail = std.testing.FailingAllocator.init(a, .{ .fail_index = count.allocations - 1 });
    try std.testing.expectError(error.OutOfMemory, client.notification(fail.allocator()));
    try std.testing.expectEqualDeep(before, client.subscriptions[0]);
    const retried = (try client.notification(a)).?;
    try std.testing.expectEqualStrings(
        try native.json.canonical(a, expected),
        try native.json.canonical(a, retried),
    );
    try std.testing.expectEqualDeep(after, client.subscriptions[0]);
    return retried;
}

fn checkQuestionReferenceChannels(
    a: std.mem.Allocator,
    service: *native.tasks.Service(T),
    client: *native.client.Client(T),
    task_id: [16]u8,
    status: native.json.Value,
    ref: native.json.Value,
) !void {
    const page = try client.events(a, task_id, 0, 128);
    var found = false;
    for (page.object.get("events").?.array.items) |event| {
        if (!std.mem.eql(u8, event.object.get("type").?.string, "input_required")) continue;
        found = true;
        const data_value = event.object.get("data").?;
        try std.testing.expect(data_value.object.get("prompt") == null);
        try std.testing.expectEqualStrings(
            try native.json.canonical(a, ref),
            try native.json.canonical(a, data_value.object.get("prompt_ref").?),
        );
    }
    try std.testing.expect(found);
    try std.testing.expect(!page.object.get("has_more").?.bool);
    var subscribed: native.client.Client(T) = .{ .service = service };
    subscribed.subscriptions[0] = .{ .id = @splat(9), .task = task_id, .after = 0 };
    var retry = subscribed;
    const first = try checkNotificationRetry(a, &retry);
    try std.testing.expectEqualStrings("task.event", first.object.get("method").?.string);
    try std.testing.expectEqualStrings(
        try native.json.canonical(a, page.object.get("events").?.array.items[0]),
        try native.json.canonical(a, first.object.get("params").?.object.get("event").?),
    );
    try std.testing.expectEqual(1, retry.subscriptions[0].?.after);
    var notified = false;
    while (try subscribed.notification(a)) |notification| {
        _ = try native.json.parse(a, try native.json.frame(a, notification), .{});
        const event = notification.object.get("params").?.object.get("event").?;
        if (std.mem.eql(u8, event.object.get("type").?.string, "input_required")) {
            notified = true;
            try std.testing.expectEqualStrings(
                try native.json.canonical(a, ref),
                try native.json.canonical(
                    a,
                    event.object.get("data").?.object.get("prompt_ref").?,
                ),
            );
        }
    }
    try std.testing.expect(notified);
    var replies: native.json.Value = .{ .array = .init(a) };
    for (0..16) |i| try replies.array.append(
        try native.protocol.response(
            a,
            try native.json.number(a, i),
            if (i % 2 == 0) status else page,
        ),
    );
    _ = try native.json.parse(a, try native.json.frame(a, replies), .{});
}

fn readQuestionReference(
    a: std.mem.Allocator,
    client: *native.client.Client(T),
    initial_params: native.json.Value,
    input: u32,
) !void {
    var params = initial_params;
    var decoded: std.ArrayList(u8) = .empty;
    var chunks: usize = 0;
    const chunks_expected: usize = if (input == 43) 5 else 1;
    for (0..chunks_expected) |chunk_index| {
        const chunk = try client.call(a, .@"artifact.read", params);
        const text = chunk.object.get("data").?.string;
        const bytes = try a.alloc(
            u8,
            try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(text),
        );
        try std.base64.url_safe_no_pad.Decoder.decode(bytes, text);
        try decoded.appendSlice(a, bytes);
        chunks += 1;
        const eof = chunk.object.get("eof").?.bool;
        try std.testing.expectEqual(chunk_index + 1 == chunks_expected, eof);
        if (eof) break;
        try native.json.put(a, &params, "offset", chunk.object.get("next_offset").?);
    }
    try std.testing.expectEqual(@as(usize, if (input == 43) 5 else 1), chunks);
    // Build expected bytes independently of the JSON encoder/projection.
    const expected = try a.alloc(
        u8,
        if (input == 41) 20_001 else if (input == 42) 68 else 128 * 1024 + 2,
    );
    if (input == 41) {
        expected[0] = '[';
        for (0..10_000) |i| {
            expected[1 + i * 2] = '0';
            expected[2 + i * 2] = if (i == 9999) ']' else ',';
        }
    } else if (input == 42) {
        @memset(expected[0..32], '[');
        @memcpy(expected[32..36], "null");
        @memset(expected[36..], ']');
    } else {
        expected[0] = '"';
        @memset(expected[1 .. expected.len - 1], 'q');
        expected[expected.len - 1] = '"';
    }
    try std.testing.expectEqualSlices(u8, expected, decoded.items);
}

fn largeArtifactBatch(service: *native.tasks.Service(T), task_id: [16]u8) !void {
    const a = std.testing.allocator;
    const store = &service.namespace.store;
    const bytes = try a.alloc(u8, 3 * 1024 * 1024);
    defer a.free(bytes);
    @memset(bytes, 'x');
    bytes[0] = '"';
    bytes[bytes.len - 1] = '"';
    const id: [32]u8 = @splat(173);
    // Isolate the reader's allocation domain with an independently encoded
    // synthetic publication. Real authored large results are qualified below.
    var task = try service.task(a, task_id);
    defer task.deinit();
    const original_task = try store.taskBytes(a, task_id);
    defer a.free(original_task);
    const installed = try installLargeArtifact(service, a, task_id, id, bytes, original_task);
    const reference = installed.reference;
    const original_reference = installed.original_reference;
    defer expectCleanup(removeLargeArtifact(service, task_id, id, original_reference));
    try publishLargeArtifact(service, a, task_id, id, task.value, reference);
    try checkLargeArtifactBudget(service, a, task_id, id, bytes, reference);
}

const ArtifactInstallation = struct {
    reference: native.testing.state.Reference,
    original_reference: native.testing.state.Reference,
};

fn installLargeArtifact(
    service: *native.tasks.Service(T),
    a: std.mem.Allocator,
    task_id: [16]u8,
    id: [32]u8,
    bytes: []const u8,
    original_task: []const u8,
) !ArtifactInstallation {
    const store = &service.namespace.store;
    try store.begin();
    defer store.rollback();
    const reference = try store.putObject(bytes);
    const original_reference = try store.putObject(original_task);

    const Artifact = struct {
        id: [32]u8,
        task: ?[16]u8,
        value: @TypeOf(reference),
        media_type: protean.contracts.Text(128),
        schema_id: ?protean.contracts.Text(128),
    };
    const encoded = try protean.contracts.encodeOwned(
        Artifact,
        a,
        .{ .id = id, .task = task_id, .value = reference, .media_type = .{
            .bytes = "application/json",
        }, .schema_id = .{ .bytes = "artifact-test.json.v1" } },
    );
    defer a.free(encoded);
    const record = try store.putObject(encoded);
    store.invalidateIntegrity();
    try store.database.run("INSERT INTO records VALUES('artifact',?,?,?)", &.{ .{
        .blob = &id,
    }, .{ .blob = &task_id }, .{ .blob = &record.digest } });
    try service.namespace.commit("test.large-artifact");
    return .{ .reference = reference, .original_reference = original_reference };
}

fn removeLargeArtifact(
    service: *native.tasks.Service(T),
    task_id: [16]u8,
    id: [32]u8,
    original_reference: native.testing.state.Reference,
) !void {
    const store = &service.namespace.store;
    try store.begin();
    store.invalidateIntegrity();
    try store.database.run(
        "DELETE FROM records WHERE kind='artifact' AND id=? AND task=?",
        &.{ .{ .blob = &id }, .{ .blob = &task_id } },
    );
    try store.database.run("UPDATE tasks SET body=? WHERE id=?", &.{ .{
        .blob = &original_reference.digest,
    }, .{ .blob = &task_id } });
    try service.namespace.commit("test.remove-large-artifact");
}

fn publishLargeArtifact(
    service: *native.tasks.Service(T),
    a: std.mem.Allocator,
    task_id: [16]u8,
    id: [32]u8,
    task: anytype,
    reference: native.testing.state.Reference,
) !void {
    const store = &service.namespace.store;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const frame = scratch.allocator();
    var client: native.client.Client(T) = .{ .service = service };
    var params = native.json.object();
    try native.json.put(
        frame,
        &params,
        "task_id",
        native.json.string(try frame.dupe(u8, &std.fmt.bytesToHex(task_id, .lower))),
    );
    try native.json.put(
        frame,
        &params,
        "artifact_id",
        native.json.string(try frame.dupe(u8, &std.fmt.bytesToHex(id, .lower))),
    );
    try native.json.put(frame, &params, "offset", native.json.string("0"));
    try native.json.put(frame, &params, "length", native.json.string("1"));
    try std.testing.expectError(
        error.ArtifactUnavailable,
        client.call(frame, .@"artifact.read", params),
    );
    // A record alone is not publication. This fixture explicitly supplies
    // the task-owned public root, then restores the original after reading.
    var published = task;
    published.result_artifact = id;
    published.client_result = reference;
    const body = try protean.contracts.encodeOwned(@TypeOf(published), frame, published);
    try store.begin();
    defer store.rollback();
    const stored = try store.putObject(body);
    try store.database.run("UPDATE tasks SET body=? WHERE id=?", &.{ .{
        .blob = &stored.digest,
    }, .{ .blob = &task_id } });
    try service.namespace.commit("test.publish-large-artifact");
}

fn checkLargeArtifactBudget(
    service: *native.tasks.Service(T),
    a: std.mem.Allocator,
    task_id: [16]u8,
    id: [32]u8,
    bytes: []const u8,
    reference: native.testing.state.Reference,
) !void {
    // Test-local allocation pressure proves bounded chunk reads. These bytes
    // are not a production SQLite, worker, or host heap policy.
    var budget: AllocationBudget = .{ .parent = a, .limit = 64 * 1024 * 1024 };
    const bounded = budget.allocator();
    const reservation = try bounded.alloc(u8, 32 * 1024 * 1024);
    defer bounded.free(reservation);
    const original_allocator = service.allocator;
    service.allocator = bounded;
    defer service.allocator = original_allocator;
    var arena = std.heap.ArenaAllocator.init(bounded);
    defer arena.deinit();
    const frame = arena.allocator();
    try readLargeArtifactBatch(service, frame, task_id, id, bytes, reference);
    try std.testing.expect(!budget.failed);
    try std.testing.expect(budget.peak < 48 * 1024 * 1024);
}

fn readLargeArtifactBatch(
    service: *native.tasks.Service(T),
    frame: std.mem.Allocator,
    task_id: [16]u8,
    id: [32]u8,
    bytes: []const u8,
    reference: native.testing.state.Reference,
) !void {
    var client: native.client.Client(T) = .{ .service = service, .batch = true };
    var responses: std.array_list.Managed(native.json.Value) = .init(frame);
    for (0..16) |i| {
        var params = native.json.object();
        try native.json.put(
            frame,
            &params,
            "task_id",
            native.json.string(try frame.dupe(u8, &std.fmt.bytesToHex(task_id, .lower))),
        );
        try native.json.put(
            frame,
            &params,
            "artifact_id",
            native.json.string(try frame.dupe(u8, &std.fmt.bytesToHex(id, .lower))),
        );
        try native.json.put(
            frame,
            &params,
            "offset",
            native.json.string(try std.fmt.allocPrint(frame, "{d}", .{i * 32768})),
        );
        try native.json.put(frame, &params, "length", native.json.string("32768"));
        const chunk = try client.call(frame, .@"artifact.read", params);
        var decoded: [32768]u8 = undefined;
        try std.base64.url_safe_no_pad.Decoder.decode(&decoded, chunk.object.get("data").?.string);
        try std.testing.expectEqualSlices(u8, bytes[i * 32768 ..][0..32768], &decoded);
        try std.testing.expectEqualStrings(
            &std.fmt.bytesToHex(reference.digest, .lower),
            chunk.object.get("sha256").?.string,
        );
        try std.testing.expectEqual(
            (i + 1) * 32768,
            try native.json.decimal(usize, chunk.object.get("next_offset").?),
        );
        try std.testing.expectEqual(
            bytes.len,
            try native.json.decimal(usize, chunk.object.get("total_bytes").?),
        );
        try std.testing.expect(!chunk.object.get("eof").?.bool);
        try responses.append(
            try native.protocol.response(frame, try native.json.number(frame, i), chunk),
        );
    }
    const wire = try native.json.canonical(frame, .{ .array = responses });
    try std.testing.expect(wire.len + 1 <= (native.protocol.Limits{}).frame_bytes);
}

test "an inbox identity cannot be redeclared with a different message contract" {
    const a = std.testing.allocator;
    var b = horos.source.Builder.init(a);
    defer b.deinit();
    var registry = protean.admission.Registry.init(a);
    defer registry.deinit();
    const ctx = try protean.Context.init(&b, &registry);
    try std.testing.expectEqual(
        try horos_authoring.interop.operationId(ctx.author, try Inbox.declare(ctx)),
        try horos_authoring.interop.operationId(ctx.author, try Inbox.declare(ctx)),
    );
    try std.testing.expectError(
        error.InvalidInboxContract,
        protean.inbox.Profile(u64).declare(ctx),
    );
}

fn LargeResultContract(comptime escaped: bool) type {
    return struct {
        pub const application_id = "large-result-test";
        pub const input_schema_id = "large-result.input.v1";
        pub const output_schema_id = "large-result.output.v1";
        pub const failure_schema_id = "large-result.failure.v1";
        pub const message_schema_id = "large-result.message.v1";
        pub const Input = bool;
        pub const Output = if (escaped) protean.contracts.Text(
            1024 * 1024,
        ) else protean.contracts.Bytes(1024 * 1024);
        pub const Failure = Output;
        pub const Message = void;
        pub const escaped_text = escaped;
        pub const payload = @as([900 * 1024]u8, @splat(if (escaped) 0 else 'x'));
    };
}
fn LargeResultProgram(comptime Types: type) type {
    return struct {
        pub fn emit(c: protean.Context) !horos.source.Module {
            const b = c.builder;
            const bytes = try horos_authoring.interop.schemaId(
                c.author,
                try c.schema(Types.Output),
            );
            const entry = try b.declare(&.{
                try horos_authoring.interop.schemaId(c.author, try c.schema(bool)),
            }, bytes, &.{}, &.{});
            const payload = try horos_authoring.interop.valueId(
                c.author,
                try c.literal(
                    Types.Output,
                    if (@hasDecl(Types, "dense"))
                        .{ .items = &Types.payload }
                    else
                        .{ .bytes = &Types.payload },
                ),
            );
            try b.define(entry, try b.term(.{ .conditional = .{
                .condition = try b.reference(b.parameter(entry, 0)),
                .when_true = try b.term(.{ .fail = payload }),
                .when_false = try b.pure(payload),
            } }));
            return b.module(entry, bytes);
        }
    };
}

test "large completed and failed result batches retain responses without payload scratch" {
    try largeResultWitness(LargeResultContract(false));
}

test "escaped terminal text survives publication reads restart and import within the host budget" {
    try largeResultWitness(LargeResultContract(true));
}

test "dense short results use exact references across batches restart and import" {
    const Dense = struct {
        pub const application_id = "dense-result-test";
        pub const input_schema_id = "dense-result.input.v1";
        pub const output_schema_id = "dense-result.output.v1";
        pub const failure_schema_id = "dense-result.failure.v1";
        pub const message_schema_id = "dense-result.message.v1";
        pub const Input = bool;
        pub const Output = protean.contracts.Vector(u8, 10_000);
        pub const Failure = Output;
        pub const Message = void;
        pub const escaped_text = false;
        pub const dense = true;
        pub const payload = @as([10_000]u8, @splat(0));
    };
    try largeResultWitness(Dense);
}

fn largeResultWitness(comptime Types: type) !void {
    const harness = std.testing.allocator;
    var compiled = try protean.compile(
        harness,
        protean.system(.{
            .InitialArgs = bool,
            .Result = Types.Output,
            .Failure = Types.Failure,
            .application = LargeResultProgram(Types),
        }),
    );
    defer compiled.deinit();
    const image = try harness.alloc(
        u8,
        try horos.data.program_image.encodedLength(compiled.image()),
    );
    defer harness.free(image);
    _ = try horos.data.program_image.encode(harness, compiled.image(), image);
    const admitted_image = try horos.data.program_image.Admitted.decode(harness, image);
    defer admitted_image.deinit();
    const manifest = try ownerManifest(
        harness,
        image,
        admitted_image.identity(),
        "large-result-test",
    );
    defer harness.free(manifest);
    const encoded = try largeResultWire(Types, harness);
    defer harness.free(encoded);
    var expected_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(encoded, &expected_digest, .{});
    try largeResultRuntime(
        Types,
        harness,
        image,
        manifest,
        admitted_image.identity(),
        encoded,
        expected_digest,
    );
}

fn largeResultWire(comptime Types: type, allocator: std.mem.Allocator) ![]u8 {
    // Independent wire oracle: canonical base64url or one six-byte JSON escape per NUL.
    const dense = @hasDecl(Types, "dense");
    const size = if (dense) Types.payload.len * 2 + 1 else if (Types.escaped_text)
        Types.payload.len * 6 + 2
    else
        std.base64.url_safe_no_pad.Encoder.calcSize(Types.payload.len) + 2;
    const encoded = try allocator.alloc(u8, size);
    errdefer allocator.free(encoded);
    encoded[0] = '"';
    encoded[encoded.len - 1] = '"';
    if (dense) {
        encoded[0] = '[';
        for (0..Types.payload.len) |i| {
            encoded[1 + i * 2] = '0';
            encoded[2 + i * 2] = if (i + 1 == Types.payload.len) ']' else ',';
        }
        try std.testing.expect(encoded.len < 60 * 1024);
    } else if (Types.escaped_text) {
        for (0..Types.payload.len) |i| @memcpy(encoded[1 + i * 6 ..][0..6], "\\u0000");
        try std.testing.expect(encoded.len > 4 * 1024 * 1024);
    } else _ = std.base64.url_safe_no_pad.Encoder.encode(
        encoded[1 .. encoded.len - 1],
        &Types.payload,
    );
    return encoded;
}

const LargeResultEnvironment = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    assets: native.discovery.Assets,
    application: *native.discovery.Application,
    handlers: native.Registry,
    profile: native.tasks.Profile,
    path: []const u8,
    directory: []const u8,
    budget: *AllocationBudget,
};

const LargeResults = struct { ids: [2][16]u8, artifacts: [2][32]u8 };

fn largeResultRuntime(
    comptime Types: type,
    harness: std.mem.Allocator,
    image: []const u8,
    manifest: []const u8,
    image_identity: [32]u8,
    encoded: []const u8,
    expected_digest: [32]u8,
) !void {
    // Authoring/image bytes above model build-time work and embedded read-only
    // assets. All runtime owners below share the real 64MiB allocation budget.
    var budget: AllocationBudget = .{ .parent = harness, .limit = 64 * 1024 * 1024 };
    errdefer std.debug.print("large-result memory: live={d} peak={d} required={d} limit={d}\n", .{
        budget.live,
        budget.peak,
        budget.required,
        budget.limit,
    });
    const a = budget.allocator();
    const io = std.testing.io;
    // SQLite is charged by Namespace.open. Reserve only the absent process
    // worker and input framer, then actually admit the large resource set.
    const process_reservation = try a.alloc(u8, 17 * 1024 * 1024);
    defer a.free(process_reservation);
    const resource = try a.alloc(u8, 16 * 1024 * 1024);
    defer a.free(resource);
    @memset(resource, 'r');
    const assets: native.discovery.Assets = .{
        .image = image,
        .application = "large-result-test",
        .manifest = manifest,
    };
    var application: native.discovery.Application = .{
        .arena = .init(a),
        .metadata = .null,
        .manifest = .null,
        .manifest_id = "unit",
        .image = .of(image),
        .image_identity = image_identity,
    };
    defer application.deinit();
    const metadata_allocator = application.arena.allocator();
    application.manifest = (try native.json.parse(metadata_allocator, manifest, .{})).value;
    var handlers = try native.Registry.init(a, &.{});
    defer handlers.deinit();
    const profile: native.tasks.Profile = .{
        .id = "offline",
        .runtime_identity = @splat(43),
        .bytes = "large-result-profile",
        .resources = &.{resource},
        .authority = .{ .grants = &.{}, .principal = "test", .tenant = "test" },
    };
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &path_buffer);
    const path = try std.fmt.allocPrint(a, "{s}/state", .{path_buffer[0..length]});
    defer a.free(path);
    try largeResultOwners(Types, .{
        .allocator = a,
        .io = io,
        .assets = assets,
        .application = &application,
        .handlers = handlers,
        .profile = profile,
        .path = path,
        .directory = path_buffer[0..length],
        .budget = &budget,
    }, encoded, expected_digest, resource.len);
}

fn largeResultOwners(
    comptime Types: type,
    env: LargeResultEnvironment,
    encoded: []const u8,
    expected_digest: [32]u8,
    resource_bytes: usize,
) !void {
    const a = env.allocator;
    const io = env.io;
    const path = env.path;
    const assets = env.assets;
    const application = env.application;
    const handlers = env.handlers;
    const profile = env.profile;
    var namespace = try native.Namespace.open(a, io, path);
    var namespace_live = true;
    defer if (namespace_live) expectCleanup(namespace.close());
    var service = try native.tasks.Service(Types).init(
        a,
        io,
        &namespace,
        assets,
        application,
        handlers,
        profile,
    );
    var service_live = true;
    defer if (service_live) expectCleanup(service.close(a));
    const results = try largeResultAdmissions(
        Types,
        a,
        &service,
        encoded,
        expected_digest,
        resource_bytes,
    );
    try largeResultResponses(Types, a, &service, env.budget, results, encoded, expected_digest);
    if (Types.escaped_text or @hasDecl(Types, "dense")) try largeResultArchives(
        Types,
        env,
        &service,
        &namespace,
        &service_live,
        &namespace_live,
        results,
        encoded,
        expected_digest,
    );
    try std.testing.expect(!env.budget.failed);
    try std.testing.expect(env.budget.peak <= env.budget.limit);
}

fn largeResultAdmissions(
    comptime Types: type,
    a: std.mem.Allocator,
    service: *native.tasks.Service(Types),
    encoded: []const u8,
    expected_digest: [32]u8,
    resource_bytes: usize,
) !LargeResults {
    const dense = @hasDecl(Types, "dense");
    var ids: [2][16]u8 = undefined;
    var artifacts: [2][32]u8 = undefined;
    for (&ids, &artifacts, 0..) |*id, *artifact, index| {
        {
            var admission = std.heap.ArenaAllocator.init(a);
            defer admission.deinit();
            const submitted = try service.submit(
                admission.allocator(),
                if (index == 0) "complete" else "fail",
                index != 0,
            );
            id.* = submitted.receipt.task;
        }
        {
            var advance = std.heap.ArenaAllocator.init(a);
            defer advance.deinit();
            try std.testing.expect(try service.pump(advance.allocator()) == .progressed);
        }
        var terminal = try service.task(a, id.*);
        defer terminal.deinit();
        const expected: @TypeOf(
            terminal.value.outcome_kind,
        ) = if (index == 0) .completed else .failed;
        try std.testing.expectEqual(expected, terminal.value.outcome_kind);
        try std.testing.expect(terminal.value.checkpoint.bytes <= 1024 * 1024);
        try std.testing.expect(terminal.value.result.?.bytes >= Types.payload.len);
        try std.testing.expectEqual(resource_bytes, terminal.value.resources.items[0].bytes);
        try std.testing.expectEqualSlices(
            u8,
            &expected_digest,
            &terminal.value.client_result.?.digest,
        );
        try std.testing.expectEqual(encoded.len, terminal.value.client_result.?.bytes);
        if (dense) {
            try std.testing.expect(terminal.value.result_artifact == null);
            artifact.* = terminal.value.client_result.?.digest;
        } else artifact.* = terminal.value.result_artifact.?;
    }
    return .{ .ids = ids, .artifacts = artifacts };
}

fn largeResultResponses(
    comptime Types: type,
    a: std.mem.Allocator,
    service: *native.tasks.Service(Types),
    budget: *AllocationBudget,
    results: LargeResults,
    encoded: []const u8,
    expected_digest: [32]u8,
) !void {
    var client: native.client.Client(Types) = .{ .service = service, .batch = true };
    var responses_arena = std.heap.ArenaAllocator.init(a);
    defer responses_arena.deinit();
    const frame = responses_arena.allocator();
    const baseline = budget.live;
    var responses: std.array_list.Managed(native.json.Value) = .init(frame);
    for (0..32) |i| {
        const index = i % 2;
        var params = native.json.object();
        try native.json.put(
            frame,
            &params,
            "task_id",
            native.json.string(try frame.dupe(u8, &std.fmt.bytesToHex(results.ids[index], .lower))),
        );
        const result = try client.call(frame, .@"task.result", params);
        try responses.append(
            try native.protocol.response(frame, try native.json.number(frame, i), result),
        );
        try std.testing.expect(budget.live - baseline < 512 * 1024);
    }
    // Check every retained response after subsequent calls have reclaimed
    // and reused temporary storage, including both failure and success.
    for (responses.items, 0..) |response, i|
        try expectLargeResultResponse(Types, response, i, results, encoded, expected_digest);
    try std.testing.expect(
        (try native.json.canonical(frame, .{
            .array = responses,
        })).len + 1 <= (native.protocol.Limits{}).frame_bytes,
    );
    _ = try native.json.parse(frame, try native.json.frame(frame, .{
        .array = responses,
    }), .{});
}

fn expectLargeResultResponse(
    comptime Types: type,
    response: native.json.Value,
    i: usize,
    results: LargeResults,
    encoded: []const u8,
    expected_digest: [32]u8,
) !void {
    const index = i % 2;
    const result = response.object.get("result").?;
    try std.testing.expect(result.object.get("ready").?.bool);
    try std.testing.expectEqualStrings(
        &std.fmt.bytesToHex(results.ids[index], .lower),
        result.object.get("task_id").?.string,
    );
    const outcome = result.object.get("outcome").?;
    try std.testing.expectEqualStrings(
        if (index == 0) "completed" else "failed",
        outcome.object.get("type").?.string,
    );
    try std.testing.expectEqualStrings(
        if (index == 0) Types.output_schema_id else Types.failure_schema_id,
        outcome.object.get("schema_id").?.string,
    );
    try std.testing.expect(outcome.object.get("value") == null);
    const reference = outcome.object.get("value_ref").?;
    try std.testing.expectEqualStrings(
        &std.fmt.bytesToHex(results.artifacts[index], .lower),
        reference.object.get("artifact_id").?.string,
    );
    try std.testing.expectEqualStrings(
        &std.fmt.bytesToHex(expected_digest, .lower),
        reference.object.get("sha256").?.string,
    );
    try std.testing.expectEqual(
        encoded.len,
        try native.json.decimal(usize, reference.object.get("bytes").?),
    );
    if (index == 1) try std.testing.expect(outcome.object.get("cleanup_complete").?.bool);
}

fn largeResultArchives(
    comptime Types: type,
    env: LargeResultEnvironment,
    service: *native.tasks.Service(Types),
    namespace: *native.Namespace,
    service_live: *bool,
    namespace_live: *bool,
    results: LargeResults,
    encoded: []const u8,
    expected_digest: [32]u8,
) !void {
    const a = env.allocator;
    const io = env.io;
    const path = env.path;
    const assets = env.assets;
    const application = env.application;
    const handlers = env.handlers;
    const profile = env.profile;
    const directory = env.directory;
    // Reopen the actual persisted terminal tasks before reading/exporting.
    try service.close(a);
    service_live.* = false;
    try namespace.close();
    namespace_live.* = false;
    namespace.* = try native.Namespace.open(a, io, path);
    namespace_live.* = true;
    service.* = try native.tasks.Service(Types).init(
        a,
        io,
        namespace,
        assets,
        application,
        handlers,
        profile,
    );
    service_live.* = true;
    for (results.ids, results.artifacts, 0..) |id, artifact, index| {
        try checkResultChunks(Types, a, service, id, artifact, encoded, expected_digest);
        var export_arena = std.heap.ArenaAllocator.init(a);
        defer export_arena.deinit();
        const archive_path = try std.fmt.allocPrint(
            export_arena.allocator(),
            "{s}/result-{d}.bundle",
            .{ directory, index },
        );
        _ = try service.exportCheckpoint(export_arena.allocator(), id, archive_path);
    }
    try service.close(a);
    service_live.* = false;
    try namespace.close();
    namespace_live.* = false;
    for (results.ids, results.artifacts, 0..) |id, artifact, index|
        try importLargeResult(Types, env, id, artifact, index, encoded, expected_digest);
}

fn importLargeResult(
    comptime Types: type,
    env: LargeResultEnvironment,
    id: [16]u8,
    artifact: [32]u8,
    index: usize,
    encoded: []const u8,
    expected_digest: [32]u8,
) !void {
    const a = env.allocator;
    const io = env.io;
    const directory = env.directory;
    const assets = env.assets;
    const application = env.application;
    const handlers = env.handlers;
    const profile = env.profile;
    var import_arena = std.heap.ArenaAllocator.init(a);
    defer import_arena.deinit();
    const scratch = import_arena.allocator();
    const archive_path = try std.fmt.allocPrint(scratch, "{s}/result-{d}.bundle", .{
        directory,
        index,
    });
    const destination = try std.fmt.allocPrint(scratch, "{s}/imported-{d}", .{
        directory,
        index,
    });
    var imported_namespace = try native.Namespace.open(a, io, destination);
    defer expectCleanup(imported_namespace.close());
    var imported_service = try native.tasks.Service(Types).init(
        a,
        io,
        &imported_namespace,
        assets,
        application,
        handlers,
        profile,
    );
    defer expectCleanup(imported_service.close(a));
    {
        var admission = std.heap.ArenaAllocator.init(a);
        defer admission.deinit();
        const receipt = try imported_service.importCheckpoint(
            admission.allocator(),
            "import-result",
            archive_path,
        );
        try std.testing.expectEqualSlices(u8, &id, &receipt.receipt.task);
    }
    try checkResultChunks(
        Types,
        a,
        &imported_service,
        id,
        artifact,
        encoded,
        expected_digest,
    );
}
fn checkResultChunks(
    comptime Types: type,
    a: std.mem.Allocator,
    service: *native.tasks.Service(Types),
    id: [16]u8,
    artifact: [32]u8,
    expected: []const u8,
    expected_digest: [32]u8,
) !void {
    var client: native.client.Client(Types) = .{ .service = service };
    var offset: usize = 0;
    var reached_eof = false;
    while (offset <= expected.len) {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const frame = arena.allocator();
        var params = native.json.object();
        try native.json.put(
            frame,
            &params,
            "task_id",
            native.json.string(try frame.dupe(u8, &std.fmt.bytesToHex(id, .lower))),
        );
        try native.json.put(
            frame,
            &params,
            "artifact_id",
            native.json.string(try frame.dupe(u8, &std.fmt.bytesToHex(artifact, .lower))),
        );
        try native.json.put(
            frame,
            &params,
            "offset",
            native.json.string(try std.fmt.allocPrint(frame, "{d}", .{offset})),
        );
        try native.json.put(frame, &params, "length", native.json.string("32768"));
        const response = try client.call(frame, .@"artifact.read", params);
        const text = response.object.get("data").?.string;
        const size = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(text);
        var decoded: [32768]u8 = undefined;
        try std.base64.url_safe_no_pad.Decoder.decode(decoded[0..size], text);
        try std.testing.expectEqualSlices(u8, expected[offset..][0..size], decoded[0..size]);
        offset += size;
        try std.testing.expectEqual(
            offset,
            try native.json.decimal(usize, response.object.get("next_offset").?),
        );
        try std.testing.expectEqual(
            expected.len,
            try native.json.decimal(usize, response.object.get("total_bytes").?),
        );
        try std.testing.expectEqualStrings(
            &std.fmt.bytesToHex(expected_digest, .lower),
            response.object.get("sha256").?.string,
        );
        try std.testing.expect(
            (try native.json.canonical(
                frame,
                response,
            )).len + 1 <= (native.protocol.Limits{}).frame_bytes,
        );
        if (response.object.get("eof").?.bool) {
            reached_eof = true;
            break;
        }
        try std.testing.expect(size != 0);
    }
    try std.testing.expectEqual(expected.len, offset);
    try std.testing.expect(reached_eof);
}

const CleanupTypes = struct {
    pub const application_id = "cleanup-owner-test";
    pub const input_schema_id = "cleanup.input.v1";
    pub const output_schema_id = "cleanup.output.v1";
    pub const failure_schema_id = "cleanup.failure.v1";
    pub const message_schema_id = "cleanup.message.v1";
    pub const Input = bool;
    pub const Output = void;
    pub const Failure = void;
    pub const Message = void;
};
const CleanupApplication = struct {
    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const unit = try horos_authoring.interop.schemaId(c.author, try c.schema(void));
        const boolean = try horos_authoring.interop.schemaId(c.author, try c.schema(bool));
        const entry = try b.declare(&.{boolean}, unit, &.{}, &.{});
        const body = try b.declare(&.{}, unit, &.{}, &.{});
        // Stop inside protect before selecting failure versus cancellation.
        try b.define(
            body,
            try b.term(.{ .yield_then = try b.term(.{ .fail = try b.constant(void, {}) }) }),
        );
        const exit_info = try horos.source.library.cleanup.exitInfo(b, unit);
        const cleanup = try b.declare(&.{exit_info}, unit, &.{}, &.{});
        try b.define(cleanup, try b.term(.{ .yield_then = try b.term(.{ .conditional = .{
            .condition = try b.reference(b.parameter(entry, 0)),
            .when_true = try b.term(.{ .fail = try b.constant(void, {}) }),
            .when_false = try b.pure(try b.constant(void, {})),
        } }) }));
        const body_type = try b.schema(
            .{
                .internal = .{
                    .computation = .{ .parameters = &.{}, .result = unit, .effects = &.{} },
                },
            },
        );
        const cleanup_type = try b.schema(.{ .internal = .{ .computation = .{ .parameters = &.{
            exit_info,
        }, .result = unit, .effects = &.{}, .capture_bound = &.{boolean} } } });
        try b.define(
            entry,
            try b.term(.{ .protect = .{
                .body = try b.lambda(body, body_type),
                .cleanup = try b.lambda(cleanup, cleanup_type),
            } }),
        );
        return b.module(entry, unit);
    }
};

test "applied cancellation awaits cleanup input without recreating runnable work" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var compiled = try protean.compile(a, CleanupQuestionSystem);
    defer compiled.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const frame = arena.allocator();
    const image = try frame.alloc(u8, try horos.data.program_image.encodedLength(compiled.image()));
    _ = try horos.data.program_image.encode(a, compiled.image(), image);
    const admitted = try horos.data.program_image.Admitted.decode(a, image);
    defer admitted.deinit();
    const manifest = try ownerManifest(frame, image, admitted.identity(), "cleanup-question");
    const assets: native.discovery.Assets = .{
        .image = image,
        .application = "cleanup-question",
        .manifest = manifest,
    };
    var application: native.discovery.Application = undefined;
    try prepareTestApplication(&application, a, image, manifest, admitted.identity());
    defer application.deinit();
    var handlers = try cleanupQuestionRegistry(a);
    defer handlers.deinit();
    var grants: [1]native.registry.Grant = undefined;
    const profile: native.tasks.Profile = .{ .id = "offline", .runtime_identity = @splat(
        42,
    ), .bytes = "cleanup-question-profile", .authority = .{
        .grants = &grants,
        .principal = "test",
        .tenant = "test",
    } };
    grants[0] = .{
        .identity = handlers.entries[0].declaration.identity,
        .resource_role = "user",
        .resource_identity = try profile.resourceIdentity(frame, application.image_identity),
    };
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &path_buffer);
    const path = try std.fmt.allocPrint(frame, "{s}/state", .{path_buffer[0..length]});
    var namespace = try native.Namespace.open(a, io, path);
    defer expectCleanup(namespace.close());
    var service = try native.tasks.Service(FairTypes).init(
        a,
        io,
        &namespace,
        assets,
        &application,
        handlers,
        profile,
    );
    defer expectCleanup(service.close(frame));
    try exerciseCleanupQuestion(frame, &service);
}

const CleanupQuestionApplication = struct {
    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const number = try b.scalar(u32);
        const unit = try b.scalar(void);
        const question = try horos_authoring.interop.operationId(
            c.author,
            try c.external("fair.question.v1", try c.schema(u32), try c.schema(u32), .read),
        );
        const entry = try b.declare(&.{number}, number, &.{question}, &.{});
        const body = try b.declare(&.{}, number, &.{question}, &.{});
        try b.define(
            body,
            try b.term(.{ .perform = .{
                .effect = question,
                .payload = try b.constant(u32, 1),
            } }),
        );
        const exit_info = try horos.source.library.cleanup.exitInfo(b, unit);
        const cleanup = try b.declare(&.{exit_info}, unit, &.{question}, &.{});
        const answer = try b.variable(number);
        try b.define(
            cleanup,
            try b.bind(
                answer,
                try b.term(.{ .perform = .{
                    .effect = question,
                    .payload = try b.constant(u32, 2),
                } }),
                try b.pure(try b.constant(void, {})),
            ),
        );
        const body_type = try b.schema(
            .{
                .internal = .{
                    .computation = .{ .parameters = &.{}, .result = number, .effects = &.{
                        question,
                    } },
                },
            },
        );
        const cleanup_type = try b.schema(.{ .internal = .{ .computation = .{ .parameters = &.{
            exit_info,
        }, .result = unit, .effects = &.{question} } } });
        try b.define(
            entry,
            try b.term(.{ .protect = .{
                .body = try b.lambda(body, body_type),
                .cleanup = try b.lambda(cleanup, cleanup_type),
            } }),
        );
        return b.module(entry, unit);
    }
};
const CleanupQuestionSystem = protean.system(.{
    .InitialArgs = u32,
    .Result = u32,
    .Failure = void,
    .application = CleanupQuestionApplication,
});

fn cleanupQuestionRegistry(a: std.mem.Allocator) !native.Registry {
    return native.Registry.init(a, &.{
        native.question(
            u32,
            u32,
            .{
                .identity = "fair.question.v1",
                .resource_role = "user",
                .answer_schema_id = "fair.answer.v1",
            },
            FairCapture.present,
        ),
    });
}

fn exerciseCleanupQuestion(
    frame: std.mem.Allocator,
    service: *native.tasks.Service(FairTypes),
) !void {
    const submitted = try service.submit(frame, "asking", 11);
    for (0..64) |_| {
        if (try service.pump(frame) == .waiting) break;
    } else return error.QuestionNotReached;
    var ordinary = (try service.pendingQuestion(frame, submitted.receipt.task)).?;
    defer ordinary.deinit();
    _ = try service.requestCancel(frame, "cancel-asking", submitted.receipt.task, "stop");
    for (0..64) |_| {
        if (try service.pump(frame) == .waiting) break;
    } else return error.CleanupQuestionNotReached;
    var cleanup = (try service.pendingQuestion(frame, submitted.receipt.task)).?;
    defer cleanup.deinit();
    try std.testing.expect(!std.meta.eql(ordinary.value.id, cleanup.value.id));
    var waiting = try service.task(frame, submitted.receipt.task);
    defer waiting.deinit();
    try std.testing.expect(waiting.value.cancellation_applied);
    try std.testing.expectEqual(.active, waiting.value.schedule);
    try std.testing.expectEqual(.waiting_input, try service.status(frame, waiting.value));
    for (0..4) |_| {
        try std.testing.expectEqual(.idle, try service.pump(frame));
        try std.testing.expectEqual(0, service.runnable.len);
        try std.testing.expectEqual(1, service.owned.items.len);
        try std.testing.expect(try service.shutdownIncomplete(frame));
    }
    try service.park(frame);
    _ = try service.respond(
        frame,
        "cleanup-answer",
        submitted.receipt.task,
        cleanup.value.id,
        cleanup.value.revision,
        cleanup.value.request_digest,
        "fair.answer.v1",
        .{ .number_string = "7" },
    );
    for (0..64) |_| {
        _ = try service.pump(frame);
        var current = try service.task(frame, submitted.receipt.task);
        defer current.deinit();
        if (current.value.terminal()) {
            try std.testing.expectEqual(.cancelled, current.value.outcome_kind);
            try std.testing.expect(try service.taskCleanupComplete(frame, current.value));
            break;
        }
    } else return error.CleanupNotCompleted;
    try std.testing.expectEqual(.idle, try service.pump(frame));
    try std.testing.expect(!try service.shutdownIncomplete(frame));
}

test "applied cancellation awaits the same natural cleanup question across reopen" {
    var f: FairSchedulingFixture = .{};
    defer f.deinit();
    try f.initAssetsWith(CleanupQuestionApplication);
    try f.initHandlers();
    try f.initOwner();
    const a = f.frame;
    const service = &f.service;
    const id = (try service.submit(a, "asking", 11)).receipt.task;
    try RootCleanup.drain(&f);
    const ordinary = (try service.pendingQuestion(a, id)) orelse return error.MissingQuestion;
    _ = try service.respond(
        a,
        "body",
        id,
        ordinary.value.id,
        ordinary.value.revision,
        ordinary.value.request_digest,
        "fair.answer.v1",
        .{ .number_string = "5" },
    );
    try RootCleanup.drain(&f);
    const cleanup = (try service.pendingQuestion(a, id)) orelse return error.MissingQuestion;
    try std.testing.expect(!contracts.eql(cleanup.value.occurrence, ordinary.value.occurrence));
    _ = try service.requestCancel(a, "stop", id, "stop");
    try RootCleanup.drain(&f);
    try sessionPublicationReopen(&f);
    const reopened = (try service.pendingQuestion(a, id)) orelse return error.MissingQuestion;
    try std.testing.expectEqualDeep(cleanup.value, reopened.value);
    const answer = try QuestionOrder.answer(&f, cleanup.value);
    try std.testing.expect(!answer.replayed);
    try RootCleanup.drain(&f);
    const task = (try service.task(a, id)).value;
    try std.testing.expectEqual(.cancelled, task.outcome_kind);
    try std.testing.expect(try service.taskCleanupComplete(a, task));
    const saved = try fairOccurrenceRecord(&f, id, cleanup.value.occurrence);
    try std.testing.expect(saved.state == .admitted and saved.state.admitted == .reply);
    const admitted = saved.state.admitted.reply.answer orelse return error.MissingAnswer;
    try std.testing.expectEqualDeep(cleanup.value.id, admitted.question);
    try std.testing.expectEqualDeep(cleanup.value.pending_digest, admitted.pending_digest);
    const replay = try QuestionOrder.answer(&f, cleanup.value);
    try std.testing.expect(replay.replayed and contracts.eql(answer.receipt, replay.receipt));
}

test "receipt lookup retains unsent natural cleanup through cancellation until resume" {
    var f: FairSchedulingFixture = .{};
    defer f.deinit();
    var lookup: LookupFixture = .{ .kind = .not_sent };
    try RootCleanup.init(&f, null, &lookup);
    const a = f.frame;
    const service = &f.service;
    const id = (try service.submit(a, "root", 11)).receipt.task;
    _ = try RootCleanup.capture(&f, id, 1, false);
    const work = try RootCleanup.dispatch(&f, id, 2);
    try RootCleanup.proveUnsent(&f, work, &lookup);
    try RootCleanup.drain(&f);
    const held = try fairOccurrence(&f, id);
    try std.testing.expectEqualDeep(work.occurrence, held.id);
    try std.testing.expect(held.state == .not_sent);
    try std.testing.expectEqualDeep(work.attempt, held.state.not_sent.id);
    const paused = (try service.task(a, id)).value;
    try std.testing.expectEqual(.parked, paused.schedule);
    try std.testing.expectEqual(.unavailable_environment, paused.blocker.?);
    try std.testing.expectEqual(.blocked, try service.status(a, paused));
    try std.testing.expectEqual(.idle, try service.pump(a));
    try std.testing.expectEqualDeep(held, try fairOccurrence(&f, id));
    _ = try service.resumeTask(a, "resume", id, paused.revision);
    const resumed = try RootCleanup.capture(&f, id, 2, false);
    try std.testing.expectEqualDeep(held.id, resumed.id);
    try std.testing.expectEqualDeep(held.request, resumed.request);
    try std.testing.expect(!contracts.eql(work.attempt, resumed.state.captured.id));
    try RootCleanup.drain(&f);
    const task = (try service.task(a, id)).value;
    try std.testing.expectEqual(.cancelled, task.outcome_kind);
    try std.testing.expect(try service.taskCleanupComplete(a, task));
    const saved = try fairOccurrenceRecord(&f, id, held.id);
    try std.testing.expect(saved.state == .admitted and saved.state.admitted == .reply);
    try std.testing.expectEqualDeep(resumed.state.captured.id, saved.state.admitted.reply.attempt);
}

test "receipt lookup retains cancellation priority over an unsent body request" {
    var f: FairSchedulingFixture = .{};
    defer f.deinit();
    var lookup: LookupFixture = .{ .kind = .not_sent };
    try RootCleanup.init(&f, null, &lookup);
    const a = f.frame;
    const service = &f.service;
    const id = (try service.submit(a, "root", 11)).receipt.task;
    const body = try RootCleanup.dispatch(&f, id, 1);
    try RootCleanup.proveUnsent(&f, body, &lookup);
    const ready = (try service.task(a, id)).value;
    try std.testing.expectEqual(.queued, ready.schedule);
    try std.testing.expect(ready.blocker == null);
    const cleanup = try RootCleanup.capture(&f, id, 2, false);
    try std.testing.expect(!contracts.eql(body.occurrence, cleanup.id));
    const cancelled = try fairOccurrenceRecord(&f, id, body.occurrence);
    try std.testing.expect(cancelled.state == .admitted and cancelled.state.admitted == .cancelled);
    try std.testing.expect(cancelled.state.admitted.cancelled == null);
    try RootCleanup.drain(&f);
    const final = (try service.task(a, id)).value;
    try std.testing.expectEqual(.cancelled, final.outcome_kind);
    try std.testing.expect(try service.taskCleanupComplete(a, final));
    const saved = try fairOccurrenceRecord(&f, id, cleanup.id);
    try std.testing.expect(saved.state == .admitted and saved.state.admitted == .reply);
    try std.testing.expectEqualDeep(cleanup.state.captured.id, saved.state.admitted.reply.attempt);
}

test "durable owner replays cancellation without reissuing refused cleanup" {
    try RootCleanup.run(.{ .renew = true });
    try RootCleanup.run(.{ .cancel_first = true, .reopen = true });
    try RootCleanup.run(.{ .ordinary = true, .reopen = true });
    try RootCleanup.run(.{ .ordinary = true, .cancel_first = true, .renew = true });
}

const RootCleanup = struct {
    const Occurrence = native.testing.occurrence.Occurrence;
    const capability = "fair.question.v1";

    ordinary: bool = false,
    cancel_first: bool = false,
    reopen: bool = false,
    renew: bool = false,

    fn init(
        f: *FairSchedulingFixture,
        comptime rejection: ?[2]bool,
        lookup: ?*LookupFixture,
    ) !void {
        try f.initAssetsWith(CleanupQuestionApplication);
        f.leaf = native.leaf(u32, u32, .{
            .identity = capability,
            .resource_role = "user",
            .background = true,
            .inference = rejection != null,
        }, increment);
        f.leaf.capture = .{
            .prepare = if (rejection) |local|
                AttemptIdentity.adapter(local)
            else
                FairCapture.prepare,
            .reject_preparation = if (rejection != null) AttemptIdentity.reject else null,
            .acquire = FairCapture.acquire,
            .interpret = interpret,
            .dependencies = native.registry.opaqueProjection,
        };
        f.leaf.invoke = null;
        if (lookup != null) f.leaf.recovery = .{
            .identity = "signed-fixture-receipt.v1",
            .version = 1,
            .lookup = .{ .acquire = LookupFixture.lookup, .verify = LookupFixture.verify },
        };
        f.handlers = try native.Registry.init(f.a, &.{f.leaf});
        f.handlers_ready = true;
        f.profile = .{
            .id = "offline",
            .runtime_identity = @splat(42),
            .bytes = "cleanup-capture-profile",
            .environment = lookup,
            .authority = .{
                .grants = f.grants[0..1],
                .inference = rejection != null,
                .principal = "test",
                .tenant = "test",
            },
        };
        f.grants[0] = .{
            .identity = capability,
            .resource_role = "user",
            .resource_identity = try f.profile.resourceIdentity(f.a, f.application.image_identity),
        };
        try f.initOwner();
        f.held_cleanup = true;
    }

    fn interpret(
        ctx: native.registry.ProjectionContext,
        payload: []const u8,
        prepared: []const u8,
        raw: []const u8,
    ) !native.registry.CaptureVerdict {
        if (std.mem.eql(u8, raw, "refuse")) return .refused;
        return FairCapture.interpret(ctx, payload, prepared, raw);
    }

    fn dispatch(f: *FairSchedulingFixture, id: [16]u8, payload: u32) !native.tasks.Work {
        const a = f.frame;
        const work = for (0..64) |_| {
            const step = try f.service.pump(a);
            if (step == .work) break step.work;
        } else return error.MissingRootDispatch;
        try std.testing.expectEqualDeep(id, work.task);
        try std.testing.expect(work.subject_work == null and work.subject_residual == null);
        try std.testing.expectEqualStrings(capability, work.entry.declaration.identity);
        const expected = try contracts.encodeOwned(u32, a, payload);
        try std.testing.expectEqualSlices(u8, expected, work.prepared.?);
        return work;
    }

    fn capture(f: *FairSchedulingFixture, id: [16]u8, payload: u32, refuse: bool) !Occurrence {
        const a = f.frame;
        const work = try dispatch(f, id, payload);
        const raw: []const u8 = if (refuse) "refuse" else try contracts.encodeOwned(u32, a, 99);
        try f.service.acquire(a, work, raw);
        const saved = try fairOccurrence(f, id);
        try std.testing.expectEqualDeep(work.occurrence, saved.id);
        try std.testing.expect(saved.state == .captured);
        try std.testing.expectEqualDeep(work.attempt, saved.state.captured.id);
        return saved;
    }

    fn proveUnsent(
        f: *FairSchedulingFixture,
        work: native.tasks.Work,
        lookup: *LookupFixture,
    ) !void {
        const a = f.frame;
        const service = &f.service;
        const id = work.task;
        try service.unknown(a, work);
        _ = try service.requestCancel(a, "stop", id, "stop");
        const pending = (try service.task(a, id)).value;
        try std.testing.expect(pending.cancellation != null and !pending.cancellation_applied);
        const admission = try service.reconcile(
            a,
            "proof",
            id,
            pending.revision,
            work.occurrence,
            work.attempt,
            .lookup,
        );
        try finishRecoveryWorker(f.a, f.io, a, service);
        try std.testing.expectEqual(1, lookup.calls.load(.acquire));
        const proof = (try service.reconciliation(a, id, admission.receipt.reconciliation.?)).value;
        try std.testing.expect(proof.outcome == .not_sent and proof.provenance == .authoritative);
        try std.testing.expectEqualDeep(work.occurrence, proof.occurrence);
        try std.testing.expectEqualDeep(work.attempt, proof.attempt);
    }

    fn run(options: RootCleanup) !void {
        var f: FairSchedulingFixture = .{};
        defer f.deinit();
        try init(&f, null, null);
        const a = f.frame;
        const service = &f.service;
        const id = (try service.submit(a, "root", 11)).receipt.task;
        const body = try capture(&f, id, 1, options.ordinary);
        const target = if (options.ordinary) body else try capture(&f, id, 2, true);
        if (!options.ordinary) {
            const first = try fairOccurrenceRecord(&f, id, body.id);
            try std.testing.expect(first.state == .admitted and first.state.admitted == .reply);
            const reply = first.state.admitted.reply;
            try std.testing.expectEqualDeep(body.state.captured.id, reply.attempt);
            try std.testing.expect(!contracts.eql(body.id, target.id));
        }
        var refused = target;
        refused.state = .{ .refused = target.state.captured };
        if (!options.cancel_first) {
            try std.testing.expectEqual(.waiting, try service.pump(a));
            try std.testing.expectEqualDeep(refused, try fairOccurrence(&f, id));
        }
        if (options.reopen) {
            try sessionPublicationReopen(&f);
            const expected = if (options.cancel_first) target else refused;
            try std.testing.expectEqualDeep(expected, try fairOccurrence(&f, id));
        }
        _ = try service.requestCancel(a, "stop", id, "stop");
        if (options.cancel_first) {
            try std.testing.expect(try service.pump(a) != .work);
            try std.testing.expectEqualDeep(refused, try fairOccurrence(&f, id));
        }
        if (options.ordinary) {
            const cleanup = try capture(&f, id, 2, false);
            if (options.renew) _ = try service.requestCancel(a, "again", id, "again");
            try finish(&f, refused, cleanup);
        } else {
            try parked(&f, refused);
            if (options.renew) _ = try service.requestCancel(a, "again", id, "again");
            try parked(&f, refused);
        }
        try std.testing.expect((try service.requestCancel(a, "stop", id, "stop")).replayed);
        try std.testing.expectEqual(2, try f.namespace.store.capabilityAttempts(id, capability));
        try service.validateWorkspace(a, id);
    }

    fn drain(f: *FairSchedulingFixture) !void {
        for (0..32) |_| {
            const step = try f.service.pump(f.frame);
            if (step == .work) return error.UnexpectedCleanupDispatch;
            if (step == .idle) return;
        }
        return error.CleanupDidNotQuiesce;
    }

    fn parked(f: *FairSchedulingFixture, refused: Occurrence) !void {
        try drain(f);
        const a = f.frame;
        const task = (try f.service.task(a, refused.task)).value;
        try std.testing.expect(!task.terminal());
        try std.testing.expectEqualStrings("stop", task.cancellation.?.bytes);
        try std.testing.expectEqual(.parked, task.schedule);
        try std.testing.expectEqual(.blocked, try f.service.status(a, task));
        try std.testing.expectEqualDeep(refused, try fairOccurrence(f, refused.task));
        try std.testing.expect(!try f.service.taskCleanupComplete(a, task));
        try std.testing.expect(try f.service.shutdownIncomplete(a));
        try std.testing.expectEqual(.idle, try f.service.pump(a));
        try std.testing.expectEqualDeep(task, (try f.service.task(a, task.id)).value);
    }

    fn finish(f: *FairSchedulingFixture, refused: Occurrence, cleanup: Occurrence) !void {
        try drain(f);
        const a = f.frame;
        const id = refused.task;
        const task = (try f.service.task(a, id)).value;
        try std.testing.expectEqual(.cancelled, task.outcome_kind);
        try std.testing.expect(try f.service.taskCleanupComplete(a, task));
        try std.testing.expect(!try f.service.shutdownIncomplete(a));
        var expected = refused;
        expected.state = .{ .admitted = .{ .disposed = refused.state.refused } };
        try std.testing.expectEqualDeep(expected, try fairOccurrenceRecord(f, id, refused.id));
        const last = try fairOccurrenceRecord(f, id, cleanup.id);
        try std.testing.expect(last.state == .admitted and last.state.admitted == .reply);
        const reply = last.state.admitted.reply;
        try std.testing.expectEqualDeep(cleanup.state.captured.id, reply.attempt);
    }
};

test "derived attempt index separates preparation rejections from provider attempts" {
    try AttemptIdentity.run(.{ true, false }, true);
    try AttemptIdentity.run(.{ false, true }, false);
    try AttemptIdentity.run(.{ true, true }, true);
}

const AttemptIdentity = struct {
    const Task = native.testing.state.Task;

    const Prepare = *const fn (native.registry.ProjectionContext, []const u8) anyerror![]u8;

    fn adapter(comptime local: [2]bool) Prepare {
        return struct {
            fn prepare(ctx: native.registry.ProjectionContext, payload: []const u8) ![]u8 {
                var parsed = try contracts.decodeOwned(u32, ctx.allocator, payload);
                defer parsed.deinit();
                if (local[parsed.value - 1]) return error.StaleConsumer;
                return ctx.allocator.dupe(u8, payload);
            }
        }.prepare;
    }

    fn reject(ctx: native.registry.ProjectionContext, _: []const u8, err: anyerror) !?[]u8 {
        if (err != error.StaleConsumer) return err;
        return try contracts.encodeOwned(u32, ctx.allocator, 99);
    }

    fn ready(f: *FairSchedulingFixture, task: [16]u8) !Task {
        for (0..64) |_| {
            const row = (try f.service.task(f.frame, task)).value;
            if (row.current_occurrence != null and (try fairOccurrence(f, task)).state == .ready)
                return row;
            try std.testing.expect(try f.service.pump(f.frame) != .work);
        }
        return error.MissingRootDispatch;
    }

    fn issue(f: *FairSchedulingFixture, row: Task, attempt: [32]u8, local: bool) !void {
        const saved = f.service.io;
        var table = saved.vtable.*;
        table.randomSecure = RecoveryEpoch.draw;
        f.service.io.vtable = &table;
        defer f.service.io = saved;
        RecoveryEpoch.next = attempt;
        defer RecoveryEpoch.next = null;

        const step = try f.service.pump(f.frame);
        try std.testing.expect(RecoveryEpoch.next == null);
        if (local) {
            try std.testing.expect(step == .progressed);
            const acquired = (try fairOccurrence(f, row.id)).state.settled_reply;
            try std.testing.expectEqualDeep(attempt, acquired.attempt);
        } else {
            try std.testing.expect(step == .work);
            try std.testing.expectEqualDeep(attempt, step.work.attempt);
            const reply = try contracts.encodeOwned(u32, f.frame, 99);
            try f.service.acquire(f.frame, step.work, reply);
        }
    }

    fn run(comptime local: [2]bool, reopen: bool) !void {
        var f: FairSchedulingFixture = .{};
        defer f.deinit();
        try RootCleanup.init(&f, local, null);
        const id = (try f.service.submit(f.frame, "disjoint", 1)).receipt.task;
        const prior: [32]u8 = @splat(7);
        try issue(&f, try ready(&f, id), prior, local[0]);
        if (reopen) {
            try sessionPublicationReopen(&f);
            const task = (try f.service.task(f.frame, id)).value;
            _ = try f.service.resumeTask(f.frame, "resume", id, task.revision);
        }
        const next = try ready(&f, id);
        const head = f.namespace.store.head;
        const before = try fairOccurrence(&f, id);
        try std.testing.expectError(error.Constraint, issue(&f, next, prior, local[1]));
        try std.testing.expectEqualDeep(head, f.namespace.store.head);
        try std.testing.expectEqualDeep(next, (try f.service.task(f.frame, id)).value);
        try std.testing.expectEqualDeep(before, try fairOccurrence(&f, id));
        try std.testing.expect(f.service.attempts.first() == null);
        try issue(&f, next, @splat(8), local[1]);
        try RootCleanup.drain(&f);
        const result = (try f.service.task(f.frame, id)).value;
        try std.testing.expectEqual(.completed, result.outcome_kind);
        const total: u64 = @as(u64, @intFromBool(!local[0])) + @intFromBool(!local[1]);
        try std.testing.expectEqual(total, result.inference_attempts);
        try f.service.validateWorkspace(f.frame, id);
    }
};

const CleanupArchiveOwners = struct {
    assets: native.discovery.Assets,
    application: *const native.discovery.Application,
    handlers: native.Registry,
    profile: native.tasks.Profile,
};

const CleanupArchives = struct {
    label: []const u8,
    valid: []const u8,
    invalid: []const u8,
    changed_reason: []const u8,
    erased_terminal: []const u8,
    terminal_control: bool,
};

fn checkCleanupArchiveFact(
    a: std.mem.Allocator,
    frame: std.mem.Allocator,
    io: std.Io,
    service: *native.tasks.Service(CleanupTypes),
    namespace: *native.Namespace,
    service_live: *bool,
    namespace_live: *bool,
    source: []const u8,
    directory: []const u8,
    id: [16]u8,
    pending: bool,
) !void {
    const owners: CleanupArchiveOwners = .{
        .assets = service.assets,
        .application = service.application,
        .handlers = service.handlers,
        .profile = service.profile.*,
    };
    if (pending) _ = try service.requestCancel(frame, "later-cancel", id, "different later reason");
    var task = try service.task(frame, id);
    defer task.deinit();
    const archives = try cleanupArchiveVariants(
        frame,
        io,
        service,
        task.value,
        directory,
        id,
        pending,
    );
    try service.close(frame);
    service_live.* = false;
    try namespace.close();
    namespace_live.* = false;
    try importCleanupArchiveFact(
        a,
        frame,
        io,
        owners,
        archives,
        task.value,
        directory,
        id,
        pending,
    );
    namespace.* = try native.Namespace.open(a, io, source);
    namespace_live.* = true;
    service.* = try native.tasks.Service(CleanupTypes).init(
        a,
        io,
        namespace,
        owners.assets,
        owners.application,
        owners.handlers,
        owners.profile,
    );
    service_live.* = true;
    if (pending) try resumePendingCleanupOriginal(frame, service, id);
}

fn cleanupArchiveVariants(
    frame: std.mem.Allocator,
    io: std.Io,
    service: *native.tasks.Service(CleanupTypes),
    original: anytype,
    directory: []const u8,
    id: [16]u8,
    pending: bool,
) !CleanupArchives {
    const label = if (pending) "pending-control" else @tagName(original.outcome_kind);
    const valid = try std.fmt.allocPrint(frame, "{s}/{s}-valid.bundle", .{ directory, label });
    const invalid = try std.fmt.allocPrint(frame, "{s}/{s}-omitted.bundle", .{ directory, label });
    _ = try service.exportCheckpoint(frame, id, valid);
    try omitArchiveFact(
        frame,
        io,
        original,
        valid,
        invalid,
        if (pending) .cancellation_omitted else .terminal_omitted,
    );
    const changed_reason = try std.fmt.allocPrint(frame, "{s}/{s}-reason.bundle", .{
        directory,
        label,
    });
    if (pending) try omitArchiveFact(
        frame,
        io,
        original,
        valid,
        changed_reason,
        .cancellation_reason,
    );
    const erased_terminal = try std.fmt.allocPrint(frame, "{s}/{s}-erased-control.bundle", .{
        directory,
        label,
    });
    const terminal_control = original.terminal() and original.cancellation != null;
    if (terminal_control) try terminalCleanupVariants(
        frame,
        io,
        original,
        valid,
        erased_terminal,
        changed_reason,
    );
    return .{
        .label = label,
        .valid = valid,
        .invalid = invalid,
        .changed_reason = changed_reason,
        .erased_terminal = erased_terminal,
        .terminal_control = terminal_control,
    };
}

fn terminalCleanupVariants(
    frame: std.mem.Allocator,
    io: std.Io,
    original: anytype,
    valid: []const u8,
    erased_terminal: []const u8,
    changed_reason: []const u8,
) !void {
    try omitArchiveFact(
        frame,
        io,
        original,
        valid,
        erased_terminal,
        .terminal_cancellation_omitted,
    );
    try omitArchiveFact(
        frame,
        io,
        original,
        valid,
        changed_reason,
        .terminal_cancellation_reason,
    );
}

fn importCleanupArchiveFact(
    a: std.mem.Allocator,
    frame: std.mem.Allocator,
    io: std.Io,
    owners: CleanupArchiveOwners,
    archives: CleanupArchives,
    original: anytype,
    directory: []const u8,
    id: [16]u8,
    pending: bool,
) !void {
    const target = try std.fmt.allocPrint(
        frame,
        "{s}/{s}-admission",
        .{ directory, archives.label },
    );
    var destination = try native.Namespace.open(a, io, target);
    defer expectCleanup(destination.close());
    var imported = try native.tasks.Service(CleanupTypes).init(
        a,
        io,
        &destination,
        owners.assets,
        owners.application,
        owners.handlers,
        owners.profile,
    );
    defer expectCleanup(imported.close(frame));
    try rejectCleanupArchives(frame, &imported, archives, pending);
    // The failed admission publishes neither namespace state nor the
    // operation ID; the original copy must succeed in the same namespace.
    const admitted = try imported.importCheckpoint(frame, "import-fact", archives.valid);
    try std.testing.expectEqualSlices(u8, &id, &admitted.receipt.task);
    var restored = try imported.task(frame, id);
    defer restored.deinit();
    if (pending) {
        try expectPendingCleanupCopy(frame, &imported, &destination, restored.value, id);
    } else {
        try expectTerminalCleanupCopy(frame, &imported, original, restored.value, id);
    }
}

fn rejectCleanupArchives(
    frame: std.mem.Allocator,
    imported: *native.tasks.Service(CleanupTypes),
    archives: CleanupArchives,
    pending: bool,
) !void {
    try std.testing.expectError(
        error.InvalidArchive,
        imported.importCheckpoint(frame, "import-fact", archives.invalid),
    );
    if (pending) try std.testing.expectError(
        error.InvalidArchive,
        imported.importCheckpoint(frame, "import-fact", archives.changed_reason),
    );
    if (archives.terminal_control) {
        try std.testing.expectError(
            error.InvalidArchive,
            imported.importCheckpoint(frame, "import-fact", archives.erased_terminal),
        );
        try std.testing.expectError(
            error.InvalidArchive,
            imported.importCheckpoint(frame, "import-fact", archives.changed_reason),
        );
    }
}

fn expectPendingCleanupCopy(
    frame: std.mem.Allocator,
    imported: *native.tasks.Service(CleanupTypes),
    destination: *native.Namespace,
    restored: anytype,
    id: [16]u8,
) !void {
    try std.testing.expect(!restored.cancellation_applied);
    try std.testing.expectEqualStrings("test cancellation", restored.cancellation.?.bytes);
    const imported_head = destination.store.head;
    try std.testing.expect(
        (try imported.requestCancel(frame, "cancel-0", id, "test cancellation")).replayed,
    );
    try std.testing.expect(
        (try imported.requestCancel(
            frame,
            "later-cancel",
            id,
            "different later reason",
        )).replayed,
    );
    try std.testing.expectError(
        error.CustodyNotLocal,
        imported.requestCancel(frame, "copied-new-cancel", id, "test cancellation"),
    );
    try std.testing.expectError(
        error.OperationConflict,
        imported.requestCancel(frame, "cancel-0", id, "different reason"),
    );
    try std.testing.expectError(
        error.CustodyNotLocal,
        imported.resumeTask(frame, "resume-control", id, restored.revision),
    );
    try std.testing.expectEqual(.idle, try imported.pump(frame));
    try std.testing.expectEqualDeep(imported_head, destination.store.head);
}

fn expectTerminalCleanupCopy(
    frame: std.mem.Allocator,
    imported: *native.tasks.Service(CleanupTypes),
    original: anytype,
    restored: anytype,
    id: [16]u8,
) !void {
    try std.testing.expectEqual(original.outcome_kind, restored.outcome_kind);
    var client: native.client.Client(CleanupTypes) = .{ .service = imported };
    const events = try client.events(frame, id, 0, 128);
    var count: usize = 0;
    for (events.object.get("events").?.array.items) |event| {
        if (std.mem.eql(
            u8,
            @tagName(original.outcome_kind),
            event.object.get("type").?.string,
        )) count += 1;
    }
    try std.testing.expectEqual(1, count);
}

fn resumePendingCleanupOriginal(
    frame: std.mem.Allocator,
    service: *native.tasks.Service(CleanupTypes),
    id: [16]u8,
) !void {
    try std.testing.expect(
        (try service.requestCancel(frame, "cancel-0", id, "test cancellation")).replayed,
    );
    try std.testing.expect(
        (try service.requestCancel(
            frame,
            "later-cancel",
            id,
            "different later reason",
        )).replayed,
    );
    var current = try service.task(frame, id);
    defer current.deinit();
    _ = try service.resumeTask(frame, "resume-pending-original", id, current.value.revision);
}
test "terminal cleanup failures retain shutdown ownership without runnable work" {
    const a = std.testing.allocator;
    var compiled = try protean.compile(
        a,
        protean.system(.{
            .InitialArgs = bool,
            .Result = void,
            .Failure = void,
            .application = CleanupApplication,
        }),
    );
    defer compiled.deinit();
    const image = try a.alloc(u8, try horos.data.program_image.encodedLength(compiled.image()));
    defer a.free(image);
    _ = try horos.data.program_image.encode(a, compiled.image(), image);
    const admitted_image = try horos.data.program_image.Admitted.decode(a, image);
    defer admitted_image.deinit();
    const manifest = try ownerManifest(a, image, admitted_image.identity(), "cleanup-test");
    defer a.free(manifest);
    try terminalCleanupRuntime(a, image, manifest, admitted_image.identity());
}

fn terminalCleanupRuntime(
    a: std.mem.Allocator,
    image: []const u8,
    manifest: []const u8,
    image_identity: [32]u8,
) !void {
    const io = std.testing.io;
    const assets: native.discovery.Assets = .{
        .image = image,
        .application = "cleanup-test",
        .manifest = manifest,
    };
    var application: native.discovery.Application = .{
        .arena = .init(a),
        .metadata = .null,
        .manifest = .null,
        .manifest_id = "unit",
        .image = .of(image),
        .image_identity = image_identity,
    };
    defer application.deinit();
    application.manifest = (try native.json.parse(
        application.arena.allocator(),
        manifest,
        .{},
    )).value;
    var handlers = try native.Registry.init(a, &.{});
    defer handlers.deinit();
    const profile: native.tasks.Profile = .{ .id = "offline", .runtime_identity = @splat(
        42,
    ), .bytes = "cleanup-profile", .authority = .{
        .grants = &.{},
        .principal = "test",
        .tenant = "test",
    } };
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &path_buffer);
    const path = try std.fmt.allocPrint(a, "{s}/state", .{path_buffer[0..length]});
    defer a.free(path);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const frame = arena.allocator();
    var owner: TerminalCleanupOwner = .{
        .a = a,
        .io = io,
        .frame = frame,
        .path = path,
        .directory = path_buffer[0..length],
        .config = .{
            .assets = assets,
            .application = &application,
            .handlers = handlers,
            .profile = profile,
        },
    };
    defer owner.deinit();
    try frozenCleanupWitness(&owner);
    try owner.open();
    var client: native.client.Client(CleanupTypes) = .{ .service = &owner.service };
    // Successful cleanup releases ownership. Failed cleanup stays owned beyond
    // the former fixed sixteen-task quota without adding runnable work.
    for (0..22) |index| try terminalCleanupCase(&owner, &client, index);
    try retainedCleanupOwnership(&owner);
}

const TerminalCleanupOwner = struct {
    a: std.mem.Allocator,
    frame: std.mem.Allocator,
    io: std.Io,
    config: CleanupArchiveOwners,
    path: []const u8,
    directory: []const u8,
    namespace: native.Namespace = undefined,
    service: native.tasks.Service(CleanupTypes) = undefined,
    namespace_live: bool = false,
    service_live: bool = false,

    fn open(owner: *@This()) !void {
        owner.namespace = try native.Namespace.open(owner.a, owner.io, owner.path);
        owner.namespace_live = true;
        owner.service = try native.tasks.Service(CleanupTypes).init(
            owner.a,
            owner.io,
            &owner.namespace,
            owner.config.assets,
            owner.config.application,
            owner.config.handlers,
            owner.config.profile,
        );
        owner.service_live = true;
    }

    fn close(owner: *@This()) !void {
        try owner.service.close(owner.frame);
        owner.service_live = false;
        try owner.namespace.close();
        owner.namespace_live = false;
    }

    fn deinit(owner: *@This()) void {
        if (owner.service_live) expectCleanup(owner.service.close(owner.a));
        if (owner.namespace_live) expectCleanup(owner.namespace.close());
    }
};

fn frozenCleanupWitness(owner: *TerminalCleanupOwner) !void {
    const probe_path = try std.fmt.allocPrint(owner.frame, "{s}/frozen-cleanup", .{
        owner.directory,
    });
    var probe_namespace = try native.Namespace.open(owner.a, owner.io, probe_path);
    defer expectCleanup(probe_namespace.close());
    var probe = try native.tasks.Service(CleanupTypes).init(
        owner.a,
        owner.io,
        &probe_namespace,
        owner.config.assets,
        owner.config.application,
        owner.config.handlers,
        owner.config.profile,
    );
    defer expectCleanup(probe.close(owner.frame));
    const submitted = try probe.submit(owner.frame, "failed-cleanup", true);
    for (0..3) |_| try std.testing.expectEqual(.progressed, try probe.pump(owner.frame));
    var terminal = try probe.task(owner.frame, submitted.receipt.task);
    defer terminal.deinit();
    try std.testing.expectEqual(.failed, terminal.value.outcome_kind);
    try std.testing.expect(terminal.value.cancellation == null);
    try std.testing.expect(!try probe.taskCleanupComplete(owner.frame, terminal.value));
    try std.testing.expectEqual(@as(usize, 1), probe.owned.items.len);
    try std.testing.expectEqual(.idle, try probe.pump(owner.frame));
    const source_key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(43));
    const destination_key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(
        @splat(44),
    );
    const peer = try frozenCleanupPeer(
        owner,
        &probe,
        submitted.receipt.task,
        destination_key.public_key.bytes,
    );
    const config: native.placement.Configuration = .{
        .signing_key = source_key,
        .peers = &.{peer},
    };
    probe.profile.placement = &config;
    try frozenCleanupPlacement(owner, &probe, submitted.receipt.task, terminal.value);
}

fn frozenCleanupPeer(
    owner: *TerminalCleanupOwner,
    probe: *native.tasks.Service(CleanupTypes),
    id: [16]u8,
    destination_key: [32]u8,
) !native.placement.Peer {
    const p = native.placement;
    const subject: p.Subject = .{ .task = id };
    const Allow = struct {
        fn disclose(
            _: *anyopaque,
            _: p.Subject,
            _: []const native.testing.state.Reference,
        ) !void {}
    };
    return .{
        .name = "destination",
        .site = .{ .key = destination_key, .namespace = @splat(45) },
        .native_build = owner.config.profile.runtime_identity,
        .compatibility = try probe.placementCompatibility(owner.frame, subject),
        .resource_binding = try owner.config.profile.resourceIdentity(
            owner.frame,
            owner.config.application.image_identity,
        ),
        .disclosure_policy = @splat(46),
        .context = undefined,
        .disclose = Allow.disclose,
    };
}

fn frozenCleanupPlacement(
    owner: *TerminalCleanupOwner,
    probe: *native.tasks.Service(CleanupTypes),
    id: [16]u8,
    terminal: anytype,
) !void {
    const subject: native.placement.Subject = .{ .task = id };
    try std.testing.expect(try probe.shutdownIncomplete(owner.frame));
    _ = try probe.placementFreeze(
        owner.frame,
        subject,
        "destination",
        try probe.placementCut(owner.frame, subject),
        @splat(47),
    );
    try std.testing.expectEqual(.frozen, (try probe.placementStatus(owner.frame, subject)).?.phase);
    try std.testing.expect(try probe.shutdownIncomplete(owner.frame));
    try std.testing.expect(!try probe.taskCleanupComplete(owner.frame, terminal));
    try std.testing.expectEqual(.idle, try probe.pump(owner.frame));
    try probe.placementAbortUnsent(owner.frame, subject, @splat(47));
    try std.testing.expectEqual(.local, (try probe.placementStatus(owner.frame, subject)).?.phase);
    try std.testing.expect(try probe.shutdownIncomplete(owner.frame));
    try std.testing.expectEqual(.idle, try probe.pump(owner.frame));
}

fn terminalCleanupCase(
    owner: *TerminalCleanupOwner,
    client: *native.client.Client(CleanupTypes),
    index: usize,
) !void {
    const cleanup_fails = index >= 2;
    const cancel = index % 2 == 0;
    const operation = try std.fmt.allocPrint(owner.frame, "cleanup-{d}", .{index});
    const submitted = try owner.service.submit(owner.frame, operation, cleanup_fails);
    try std.testing.expect(try owner.service.pump(owner.frame) == .progressed);
    var yielded = try owner.service.task(owner.frame, submitted.receipt.task);
    defer yielded.deinit();
    try std.testing.expectEqual(.yielded, yielded.value.outcome_kind);
    if (cancel) _ = try owner.service.requestCancel(
        owner.frame,
        try std.fmt.allocPrint(owner.frame, "cancel-{d}", .{index}),
        submitted.receipt.task,
        "test cancellation",
    );
    if (index == 0) try checkCleanupArchiveFact(
        owner.a,
        owner.frame,
        owner.io,
        &owner.service,
        &owner.namespace,
        &owner.service_live,
        &owner.namespace_live,
        owner.path,
        owner.directory,
        submitted.receipt.task,
        true,
    );
    try std.testing.expect(try owner.service.pump(owner.frame) == .progressed);
    var cleaning = try owner.service.task(owner.frame, submitted.receipt.task);
    defer cleaning.deinit();
    try std.testing.expectEqual(.yielded, cleaning.value.outcome_kind);
    try std.testing.expectEqual(cancel, cleaning.value.cancellation_applied);
    if (index == 0) try appliedCleanupArchive(owner, submitted.receipt.task, cleaning.value);
    try std.testing.expect(try owner.service.pump(owner.frame) == .progressed);
    var terminal = try owner.service.task(owner.frame, submitted.receipt.task);
    defer terminal.deinit();
    try expectTerminalCleanup(
        owner,
        client,
        index,
        operation,
        submitted.receipt.task,
        terminal.value,
    );
}

fn appliedCleanupArchive(
    owner: *TerminalCleanupOwner,
    id: [16]u8,
    cleaning: anytype,
) !void {
    // Exercise a real applied-but-unfinished cancellation, not a flag
    // invented by the archive mutator. One SQLite owner at a time.
    const archive_path = try std.fmt.allocPrint(owner.frame, "{s}/cleanup.bundle", .{
        owner.directory,
    });
    _ = try owner.service.exportCheckpoint(owner.frame, id, archive_path);
    var forged_archives: [2][]const u8 = undefined;
    for ([_]ArchiveFactChange{
        .checkpoint_cancellation_reason,
        .checkpoint_cancellation_bytes,
    }, &forged_archives) |change, *forged_path| {
        forged_path.* = try std.fmt.allocPrint(owner.frame, "{s}/{s}.bundle", .{
            owner.directory,
            @tagName(change),
        });
        try omitArchiveFact(
            owner.frame,
            owner.io,
            cleaning,
            archive_path,
            forged_path.*,
            change,
        );
    }
    try owner.close();
    try importAppliedCleanup(owner, id, archive_path, forged_archives);
    try owner.open();
    _ = try owner.service.resumeTask(
        owner.frame,
        "resume-original-cleanup",
        id,
        cleaning.revision,
    );
}

fn importAppliedCleanup(
    owner: *TerminalCleanupOwner,
    id: [16]u8,
    archive_path: []const u8,
    forged_archives: [2][]const u8,
) !void {
    const destination = try std.fmt.allocPrint(owner.frame, "{s}/imported-cleanup", .{
        owner.directory,
    });
    var imported_namespace = try native.Namespace.open(owner.a, owner.io, destination);
    defer expectCleanup(imported_namespace.close());
    var imported_service = try native.tasks.Service(CleanupTypes).init(
        owner.a,
        owner.io,
        &imported_namespace,
        owner.config.assets,
        owner.config.application,
        owner.config.handlers,
        owner.config.profile,
    );
    defer expectCleanup(imported_service.close(owner.frame));
    for (forged_archives) |forged_path| try std.testing.expectError(
        error.InvalidArchive,
        imported_service.importCheckpoint(owner.frame, "import-cleanup", forged_path),
    );
    const admitted = try imported_service.importCheckpoint(
        owner.frame,
        "import-cleanup",
        archive_path,
    );
    try std.testing.expectEqualSlices(u8, &id, &admitted.receipt.task);
    var imported_task = try imported_service.task(owner.frame, admitted.receipt.task);
    defer imported_task.deinit();
    try std.testing.expect(imported_task.value.cancellation_applied);
    try std.testing.expectError(
        error.CustodyNotLocal,
        imported_service.resumeTask(
            owner.frame,
            "resume-cleanup",
            admitted.receipt.task,
            imported_task.value.revision,
        ),
    );
    try std.testing.expectEqual(.idle, try imported_service.pump(owner.frame));
    try std.testing.expect(
        !try imported_service.taskCleanupComplete(owner.frame, imported_task.value),
    );
}

fn expectTerminalCleanup(
    owner: *TerminalCleanupOwner,
    client: *native.client.Client(CleanupTypes),
    index: usize,
    operation: []const u8,
    id: [16]u8,
    terminal: anytype,
) !void {
    const cleanup_fails = index >= 2;
    const cancel = index % 2 == 0;
    const expected: @TypeOf(terminal.outcome_kind) = if (cancel) .cancelled else .failed;
    try std.testing.expectEqual(expected, terminal.outcome_kind);
    if (index < 2) {
        // Cancellation after a terminal failure is a historical receipt,
        // not a newly pending control. Preserve that valid null-intent case.
        if (!cancel) {
            _ = try owner.service.requestCancel(
                owner.frame,
                "cancel-after-terminal",
                id,
                "too late",
            );
            var after = try owner.service.task(owner.frame, id);
            defer after.deinit();
            try std.testing.expect(after.value.cancellation == null);
        }
        try checkCleanupArchiveFact(
            owner.a,
            owner.frame,
            owner.io,
            &owner.service,
            &owner.namespace,
            &owner.service_live,
            &owner.namespace_live,
            owner.path,
            owner.directory,
            id,
            false,
        );
    }
    try std.testing.expectEqual(
        !cleanup_fails,
        try owner.service.taskCleanupComplete(owner.frame, terminal),
    );
    try std.testing.expect(try owner.service.pump(owner.frame) == .idle);
    try std.testing.expectEqual(cleanup_fails, try owner.service.shutdownIncomplete(owner.frame));
    try std.testing.expectEqual(if (cleanup_fails) index - 1 else 0, owner.service.owned.items.len);
    var params = native.json.object();
    try native.json.put(
        owner.frame,
        &params,
        "task_id",
        native.json.string(try owner.frame.dupe(u8, &std.fmt.bytesToHex(id, .lower))),
    );
    const result = try client.call(owner.frame, .@"task.result", params);
    try std.testing.expect(result.object.get("ready").?.bool);
    try std.testing.expectEqual(
        !cleanup_fails,
        result.object.get("outcome").?.object.get("cleanup_complete").?.bool,
    );
    try std.testing.expect(
        (try owner.service.submit(owner.frame, operation, cleanup_fails)).replayed,
    );
}

fn retainedCleanupOwnership(owner: *TerminalCleanupOwner) !void {
    _ = try owner.service.submit(owner.frame, "beyond-former-owned-quota", false);
    try owner.service.park(owner.frame);
    try std.testing.expect(try owner.service.shutdownIncomplete(owner.frame));
    // Reopening does not reacquire old work; its durable result stays honest.
    const retained_id = owner.service.owned.items[0];
    try owner.service.close(owner.frame);
    owner.service_live = false;
    owner.service = try native.tasks.Service(CleanupTypes).init(
        owner.a,
        owner.io,
        &owner.namespace,
        owner.config.assets,
        owner.config.application,
        owner.config.handlers,
        owner.config.profile,
    );
    owner.service_live = true;
    var retained = try owner.service.task(owner.frame, retained_id);
    defer retained.deinit();
    try std.testing.expect(!try owner.service.taskCleanupComplete(owner.frame, retained.value));
    try std.testing.expect(try owner.service.pump(owner.frame) == .idle);
}
test "completed result beyond the former wire-read ceiling remains publicly retrievable" {
    try withLargeUtf8Owner(completeLargeUtf8Result);
}

test "root cut refusal: a result too large to store blocks before the cut's transaction" {
    try withLargeUtf8Owner(refuseOversizeResult);
}

fn refuseOversizeResult(
    _: std.mem.Allocator,
    a: std.mem.Allocator,
    service: *native.tasks.Service(LargeUtf8Types),
) !void {
    try expectResultCut(a, service, "oversize-result", 64 * 1024, "", false);
    try expectResultCut(a, service, "last-fitting-result", 43_684, "x", true);
    try expectResultCut(a, service, "one-over-result", 43_684, "xx", false);
    try expectResultCut(a, service, "oversize-row", 43_690, "", false);
}

fn expectResultCut(
    a: std.mem.Allocator,
    service: *native.tasks.Service(LargeUtf8Types),
    operation: []const u8,
    zeros: usize,
    suffix: []const u8,
    fits: bool,
) !void {
    const text = try a.alloc(u8, zeros + suffix.len);
    @memset(text[0..zeros], 0);
    @memcpy(text[zeros..], suffix);
    const accepted = try service.submit(a, operation, .{ .bytes = text });
    const id = accepted.receipt.task;
    var initial = try service.task(a, id);
    defer initial.deinit();
    const db = service.namespace.store.database;
    const limit = try db.blobLimit();
    try db.limitLength(256 * 1024);
    defer expectCleanup(db.limitLength(@intCast(limit)));
    for (0..4096) |_| {
        if (try service.pump(a) == .idle) break;
    } else return error.TurnNotSettled;
    var current = try service.task(a, id);
    defer current.deinit();
    try std.testing.expect(!service.namespace.store.fenced);
    if (fits) {
        try std.testing.expectEqual(.completed, current.value.outcome_kind);
        const result = current.value.client_result.?;
        try std.testing.expectEqual(262_107, result.bytes);
        const bytes = try service.namespace.store.object(a, result, null);
        const expected = try native.json.canonical(a, .{ .string = text });
        try std.testing.expectEqualStrings(expected, bytes);
        return;
    }
    try std.testing.expectEqual(.publication_refused, current.value.blocker.?);
    try std.testing.expectEqual(initial.value.execution_revision, current.value.execution_revision);
    try std.testing.expectEqualDeep(initial.value.checkpoint, current.value.checkpoint);
    try std.testing.expectEqualDeep(initial.value.outcome, current.value.outcome);
    try std.testing.expectEqual(null, current.value.client_result);
    const refusal = (try rootRow(service.namespace, a, id)).cut.?;
    try std.testing.expectEqual(.deterministic, refusal.class.?);
    try std.testing.expectEqualStrings("Capacity", try refusal.@"error".text());
}

test "T-B12 an admission's first turn is refused through the cut decision's closed set" {
    try withLargeUtf8Owner(refuseFirstTurnCauses);
}

fn refuseFirstTurnCauses(
    _: std.mem.Allocator,
    a: std.mem.Allocator,
    service: *native.tasks.Service(LargeUtf8Types),
) !void {
    defer evaluator.outcomes = .{};
    evaluator.outcomes = .{ .kind = .undecodable, .times = 1 };
    const undecodable = service.submit(a, "undecodable-first-turn", .{ .bytes = "first" });
    try std.testing.expectError(error.PublicationRefused, undecodable);
    try expectCutRefusal(&service.scheduling, "Truncated");
    try std.testing.expectEqual(1, evaluator.outcomes.fired);
    try std.testing.expect(!service.namespace.store.fenced);
    try std.testing.expect(service.residents.active == null);
    const owner = service.certifier.?;
    const prepared = try owner.host.derive(service.roots.source().prepared, .core);
    defer expectCleanup(owner.host.releasePrepared(prepared));
    const pair = (try evaluator.Certification.planned(owner.host, prepared)).?;
    try service.namespace.store.begin();
    try owner.importFence(pair, .{});
    try service.namespace.commit("certification.test-fence");
    const text = try a.alloc(u8, 64 * 1024);
    @memset(text, 0);
    try service.namespace.store.database.limitLength(32 * 1024);
    const oversize = service.submit(a, "oversize-first-turn", .{ .bytes = text });
    try std.testing.expectError(error.PublicationRefused, oversize);
    try expectCutRefusal(&service.scheduling, "Capacity");
    try std.testing.expect(!service.namespace.store.fenced);
    try std.testing.expect(service.residents.active == null);
}

fn expectCutRefusal(scheduling: anytype, cause: []const u8) !void {
    const record = scheduling.cut_refusal;
    try std.testing.expectEqualStrings(cause, try record.@"error".text());
    try std.testing.expectEqual(.deterministic, record.class.?);
    try std.testing.expectEqualStrings("", try record.reason.text());
    try std.testing.expect(scheduling.cut_cancel_refused);
}

fn withLargeUtf8Owner(
    comptime exercise: fn (
        std.mem.Allocator,
        std.mem.Allocator,
        *native.tasks.Service(LargeUtf8Types),
    ) anyerror!void,
) !void {
    const parent = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    var compiled = try protean.compile(a, LargeUtf8System);
    defer compiled.deinit();
    const image = try a.alloc(u8, try horos.data.program_image.encodedLength(compiled.image()));
    _ = try horos.data.program_image.encode(a, compiled.image(), image);
    const admitted_image = try horos.data.program_image.Admitted.decode(a, image);
    defer admitted_image.deinit();
    const manifest = try ownerManifest(a, image, admitted_image.identity(), "large-result-test");
    const assets: native.discovery.Assets = .{
        .image = image,
        .application = "large-result-test",
        .manifest = manifest,
    };
    var application: native.discovery.Application = undefined;
    try prepareTestApplication(&application, parent, image, manifest, admitted_image.identity());
    defer application.deinit();
    var handlers = try native.Registry.init(parent, &.{});
    defer handlers.deinit();
    const profile: native.tasks.Profile = .{ .id = "offline", .runtime_identity = @splat(
        42,
    ), .bytes = "large-result-profile", .authority = .{
        .grants = &.{},
        .principal = "test",
        .tenant = "test",
    } };
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &path);
    var namespace = try native.Namespace.open(
        parent,
        io,
        try std.fmt.allocPrint(a, "{s}/state", .{path[0..length]}),
    );
    defer expectCleanup(namespace.close());
    var service = try native.tasks.Service(LargeUtf8Types).init(
        parent,
        io,
        &namespace,
        assets,
        &application,
        handlers,
        profile,
    );
    defer expectCleanup(service.close(a));
    try exercise(parent, a, &service);
}

const LargeUtf8Types = struct {
    pub const application_id = "large-result-test";
    pub const input_schema_id = "large-result.input.v1";
    pub const output_schema_id = "large-result.output.v1";
    pub const failure_schema_id = "large-result.failure.v1";
    pub const message_schema_id = "large-result.message.v1";
    pub const Input = protean.contracts.Utf8;
    pub const Output = Input;
    pub const Failure = void;
    pub const Message = void;
};
const LargeUtf8Identity = struct {
    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const input_schema = try horos_authoring.interop.schemaId(
            c.author,
            try c.schema(LargeUtf8Types.Input),
        );
        const entry = try b.declare(&.{input_schema}, input_schema, &.{}, &.{});
        try b.define(entry, try b.pure(try b.reference(b.parameter(entry, 0))));
        return b.module(
            entry,
            try horos_authoring.interop.schemaId(c.author, try c.schema(void)),
        );
    }
};
const LargeUtf8System = protean.system(.{
    .InitialArgs = LargeUtf8Types.Input,
    .Result = LargeUtf8Types.Output,
    .Failure = void,
    .application = LargeUtf8Identity,
});

fn prepareTestApplication(
    application: *native.discovery.Application,
    parent: std.mem.Allocator,
    image: []const u8,
    manifest: []const u8,
    identity: [32]u8,
) !void {
    application.* = .{
        .arena = .init(parent),
        .metadata = .null,
        .manifest = .null,
        .manifest_id = "unit",
        .image = .of(image),
        .image_identity = identity,
    };
    application.manifest = (try native.json.parse(
        application.arena.allocator(),
        manifest,
        .{},
    )).value;
}

fn completeLargeUtf8Result(
    parent: std.mem.Allocator,
    a: std.mem.Allocator,
    service: *native.tasks.Service(LargeUtf8Types),
) !void {
    const text = try a.alloc(u8, 4 * 1024 * 1024 + 1);
    @memset(text, 'x');
    const accepted = try service.submit(a, "large-result", .{ .bytes = text });
    while (true) { // tiger: event-loop -- pump until the submitted task ends
        var frame = std.heap.ArenaAllocator.init(parent);
        defer frame.deinit();
        const step = try service.pump(frame.allocator());
        try std.testing.expect(step != .work);
        var task = try service.task(frame.allocator(), accepted.receipt.task);
        defer task.deinit();
        if (task.value.terminal()) {
            try std.testing.expect(task.value.result.?.bytes > 4 * 1024 * 1024);
            break;
        }
    }
    try inspectLargeUtf8Result(parent, a, service, accepted.receipt.task, text);
}

fn inspectLargeUtf8Result(
    parent: std.mem.Allocator,
    a: std.mem.Allocator,
    service: *native.tasks.Service(LargeUtf8Types),
    task_id: [16]u8,
    text: []const u8,
) !void {
    var client: native.client.Client(LargeUtf8Types) = .{ .service = service };
    var params = native.json.object();
    try native.json.put(
        a,
        &params,
        "task_id",
        native.json.string(try a.dupe(u8, &std.fmt.bytesToHex(task_id, .lower))),
    );
    // The response view must fit independently of the multi-megabyte wire value.
    var response_budget: AllocationBudget = .{ .parent = parent, .limit = 256 * 1024 };
    var response_arena = std.heap.ArenaAllocator.init(response_budget.allocator());
    defer response_arena.deinit();
    const result = try client.call(response_arena.allocator(), .@"task.result", params);
    try std.testing.expect(result.object.get("ready").?.bool);
    const outcome = result.object.get("outcome").?;
    try std.testing.expect(outcome.object.get("value") == null);
    const ref = outcome.object.get("value_ref").?;
    var expected_hash = std.crypto.hash.sha2.Sha256.init(.{});
    expected_hash.update("\"");
    expected_hash.update(text);
    expected_hash.update("\"");
    var expected: [32]u8 = undefined;
    expected_hash.final(&expected);
    try std.testing.expectEqualStrings(
        &std.fmt.bytesToHex(expected, .lower),
        ref.object.get("sha256").?.string,
    );
    try native.json.put(a, &params, "artifact_id", ref.object.get("artifact_id").?);
    try native.json.put(a, &params, "length", native.json.string("32768"));
    try readLargeUtf8Edges(a, &client, &params, text);
}

fn readLargeUtf8Edges(
    a: std.mem.Allocator,
    client: *native.client.Client(LargeUtf8Types),
    params: *native.json.Value,
    text: []const u8,
) !void {
    for ([_]usize{ 0, text.len + 2 - 32768 }) |offset| {
        try native.json.put(
            a,
            params,
            "offset",
            native.json.string(try std.fmt.allocPrint(a, "{d}", .{offset})),
        );
        const chunk = try client.call(a, .@"artifact.read", params.*);
        var decoded: [32768]u8 = undefined;
        try std.base64.url_safe_no_pad.Decoder.decode(&decoded, chunk.object.get("data").?.string);
        try std.testing.expectEqual(
            text.len + 2,
            try native.json.decimal(usize, chunk.object.get("total_bytes").?),
        );
        for (decoded, 0..) |byte, index| try std.testing.expectEqual(
            @as(u8, if (offset + index == 0 or offset + index == text.len + 1) '"' else 'x'),
            byte,
        );
    }
}

pub const FairTypes = struct {
    pub const application_id = "fair-owner-test";
    pub const input_schema_id = "fair.input.v1";
    pub const output_schema_id = "fair.output.v1";
    pub const failure_schema_id = "fair.failure.v1";
    pub const message_schema_id = "fair.message.v1";
    pub const Input = u32;
    pub const Output = u32;
    pub const Failure = void;
    pub const Message = u32;
};
pub const FairApplication = struct {
    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const number = try b.scalar(u32);
        const boolean = try b.scalar(bool);
        const unit = try b.scalar(void);
        const leaf = try horos_authoring.interop.operationId(
            c.author,
            try c.external("fair.leaf.v1", try c.schema(u32), try c.schema(u32), .read),
        );
        const question = try horos_authoring.interop.operationId(
            c.author,
            try c.external("fair.question.v1", try c.schema(u32), try c.schema(u32), .read),
        );
        const inbox = try horos_authoring.interop.operationId(c.author, try Inbox.declare(c));
        const entry = try b.declare(&.{number}, number, &.{ leaf, question, inbox }, &.{});
        const input = try b.reference(b.parameter(entry, 0));
        var body = try b.term(.{ .yield_then = try b.pure(input) });
        const ignored = try b.variable(
            try horos_authoring.interop.schemaId(c.author, try c.schema(Inbox.Reply)),
        );
        const paths = [_]horos.data.program.Id{
            try b.term(.{
                .yield_then = try b.term(.{ .call = .{ .function = entry, .arguments = &.{
                    input,
                } } }),
            }),
            try b.term(.{ .perform = .{ .effect = leaf, .payload = input } }),
            try b.term(.{ .perform = .{ .effect = question, .payload = input } }),
            try b.bind(
                ignored,
                try b.term(.{ .perform = .{
                    .effect = inbox,
                    .payload = try b.constant(void, {}),
                } }),
                try b.pure(input),
            ),
        };
        for (paths, 0..) |path, selector| body = try b.term(.{ .conditional = .{
            .condition = try b.primitive(
                boolean,
                .equal,
                &.{ input, try b.constant(u32, @intCast(selector)) },
                0,
            ),
            .when_true = path,
            .when_false = body,
        } });
        try b.define(entry, body);
        return b.module(entry, unit);
    }
};
const FairGate = struct {
    held: [2]?[32]u8 = .{ null, null },
    released: [2]std.atomic.Value(bool) = .{ .init(false), .init(false) },
    entered: std.atomic.Value(u32) = .init(0),
    open: std.atomic.Value(bool) = .init(false),
    release_event: ?*std.Io.Event = null,

    fn hold(self: *FairGate, slot: usize, task: [16]u8) void {
        self.held[slot] = std.fmt.bytesToHex(task, .lower);
    }

    fn release(self: *FairGate, slot: usize) void {
        self.released[slot].store(true, .release);
    }

    fn slotOf(self: *const FairGate, task_id: []const u8) ?usize {
        for (self.held, 0..) |held, slot| if (held) |hex| {
            if (std.mem.eql(u8, &hex, task_id)) return slot;
        };
        return null;
    }

    fn pass(self: *FairGate, ctx: native.Context) !void {
        const slot = self.slotOf(ctx.task_id) orelse return;
        _ = self.entered.fetchAdd(1, .acq_rel);
        if (self.release_event) |event| return event.waitUncancelable(ctx.io);
        for (0..60_000) |_| {
            if (self.open.load(.acquire) or self.released[slot].load(.acquire)) return;
            try ctx.checkCancellation();
            try ctx.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }
};
const FairCapture = struct {
    var preparations: usize = 0;
    var acquisitions: usize = 0;
    var gate: FairGate = .{ .open = .init(true) };
    fn prepare(ctx: native.registry.ProjectionContext, payload: []const u8) ![]u8 {
        preparations += 1;
        return ctx.allocator.dupe(u8, payload);
    }
    fn acquire(ctx: native.Context, _: []const u8) !native.registry.Acquisition {
        _ = @atomicRmw(usize, &acquisitions, .Add, 1, .monotonic);
        try gate.pass(ctx);
        return .{ .captured = try protean.contracts.encodeOwned(u32, ctx.allocator, 99) };
    }
    fn interpret(
        ctx: native.registry.ProjectionContext,
        _: []const u8,
        _: []const u8,
        raw: []const u8,
    ) !native.registry.CaptureVerdict {
        return .{ .accepted = .{ .reply = try ctx.allocator.dupe(u8, raw) } };
    }
    fn present(ctx: native.Context, input: u32) !native.json.Value {
        return native.json.number(ctx.allocator, input);
    }
};

test "launch realization selects the service program outside the durable profile" {
    try law(launchRealizationLaw());
}

fn launchRealizationLaw() !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const yielder = try fixture.service.submit(fixture.frame, "relaunched-yielder", 0);
    try std.testing.expect(try fixture.service.pump(fixture.frame) == .progressed);
    var execution: u64 = 1;
    for ([_]evaluator.Realization{ .direct, .lockstep, .core }) |selected| {
        execution = try relaunchYielder(&fixture, yielder.receipt.task, selected, execution);
    }
    try std.testing.expectEqual(4, execution);
    const root = fixture.service.residents.active.?.driver.root;
    try std.testing.expectEqual(.core, try fixture.launch.witness().rootRealization(root));
}

const RepeatedRequest = struct {
    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const number = try b.scalar(u32);
        const leaf = try horos_authoring.interop.operationId(
            c.author,
            try c.external("fair.leaf.v1", try c.schema(u32), try c.schema(u32), .read),
        );
        const entry = try b.declare(&.{number}, number, &.{leaf}, &.{});
        const input = try b.reference(b.parameter(entry, 0));
        try b.define(entry, try b.bind(
            try b.variable(number),
            try b.term(.{ .perform = .{ .effect = leaf, .payload = input } }),
            try b.term(.{ .call = .{ .function = entry, .arguments = &.{input} } }),
        ));
        return b.module(entry, try b.scalar(void));
    }
};

test "T-m6 root repeating a request at the same checkpoint consumes only the prior reply" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssetsWith(RepeatedRequest);
    try fixture.initHandlers();
    try fixture.initOwner();
    const id = try settledFairReply(&fixture, "repeat");
    const prior = try fairOccurrence(&fixture, id);
    const service = &fixture.service;
    const a = fixture.frame;
    var first = try service.task(a, id);
    defer first.deinit();
    try std.testing.expectEqual(.progressed, try service.pump(a));
    var next = try service.task(a, id);
    defer next.deinit();
    try std.testing.expectEqualDeep(first.value.checkpoint, next.value.checkpoint);
    try std.testing.expectEqual(first.value.execution_revision + 1, next.value.execution_revision);
    try expectConsumedReply(&fixture, id, prior);
    const pending = try fairOccurrence(&fixture, id);
    try std.testing.expect(!contracts.eql(prior.id, pending.id));
    try std.testing.expectEqualDeep(prior.request, pending.request);
    try std.testing.expect(pending.state == .ready);
    try service.validateWorkspace(a, id);
}

test "T-m6 root repeating a yield preserves a committed execution at the same checkpoint" {
    try law(repeatedYield(0, 2, false, false));
}

fn repeatedYield(input: u32, turns: u64, park: bool, reopen: bool) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const service = &fixture.service;
    const frame = fixture.frame;
    const id = (try service.submit(frame, "yield", input)).receipt.task;
    try std.testing.expect(try service.pump(frame) == .progressed);
    var first = try service.task(frame, id);
    defer first.deinit();
    try std.testing.expectEqual(1, first.value.execution_revision);
    if (park) try service.park(frame);
    if (park or reopen) {
        var held = try service.task(frame, id);
        defer held.deinit();
        _ = try service.resumeTask(frame, "again", id, held.value.revision);
    }
    for (1..turns) |_| try std.testing.expect(try service.pump(frame) == .progressed);
    var last = try service.task(frame, id);
    defer last.deinit();
    try std.testing.expectEqual(turns, last.value.execution_revision);
    const repeated = contracts.eql(first.value.checkpoint, last.value.checkpoint);
    try std.testing.expectEqual(input == 0, repeated);
    try service.validateWorkspace(frame, id);
}

fn relaunchYielder(
    fixture: *FairSchedulingFixture,
    id: [16]u8,
    selected: evaluator.Realization,
    execution: u64,
) !u64 {
    try fixture.service.close(fixture.a);
    fixture.service_live = false;
    try fixture.launch.select(fixture.a, fixture.application.image, &fixture.profile, selected);
    fixture.service = try native.tasks.Service(FairTypes).init(
        fixture.failing.allocator(),
        fixture.io,
        &fixture.namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        fixture.profile,
    );
    fixture.service_live = true;
    try std.testing.expectEqual(selected, fixture.launch.witness().realization());
    var saved = try fixture.service.task(fixture.frame, id);
    defer saved.deinit();
    try std.testing.expectEqual(execution, saved.value.execution_revision);
    const operation = try std.fmt.allocPrint(fixture.frame, "resume-{s}", .{@tagName(selected)});
    _ = try fixture.service.resumeTask(fixture.frame, operation, id, saved.value.revision);
    try std.testing.expect(try fixture.service.pump(fixture.frame) == .progressed);
    var advanced = try fixture.service.task(fixture.frame, id);
    defer advanced.deinit();
    try std.testing.expectEqual(execution + 1, advanced.value.execution_revision);
    return execution + 1;
}

test "public session owns worker lifetime and publishes acquired results" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer session.deinit() catch @panic("session left busy");
    try std.testing.expectError(error.Busy, native.Session(FairTypes).init(&fixture.service));
    try std.testing.expectError(error.Busy, fixture.service.close(fixture.a));
    const accepted = try fixture.service.submit(fixture.frame, "session-read", 1);
    var found = (try fixture.service.operationLookup(fixture.frame, "session-read")).?;
    defer found.deinit();
    try std.testing.expectEqual(accepted.receipt.task, found.value.task);
    var input = (try fixture.service.applicationValue(
        fixture.frame,
        accepted.receipt.task,
        .input,
    )).?;
    defer input.deinit();
    try std.testing.expectEqual(.contract, input.encoding);
    var decoded = try protean.contracts.decodeOwned(u32, fixture.frame, input.bytes);
    defer decoded.deinit();
    try std.testing.expectEqual(1, decoded.value);
    try std.testing.expectError(
        error.OperationConflict,
        fixture.service.submit(fixture.frame, "session-read", 2),
    );
    fixture.service.dispatch_gate = .held;
    for (0..8) |_| _ = try session.tick(fixture.frame);
    try std.testing.expectEqual(0, FairCapture.acquisitions);
    try std.testing.expect(!session.busy());
    fixture.service.dispatch_gate = .unrestricted;
    const deadline = std.Io.Clock.awake.now(fixture.io).toMilliseconds() + 5000;
    while (std.Io.Clock.awake.now(fixture.io).toMilliseconds() < deadline) {
        _ = try session.tick(fixture.frame);
        var value = try fixture.service.task(fixture.frame, accepted.receipt.task);
        defer value.deinit();
        if (value.value.terminal()) {
            try std.testing.expectEqual(.completed, value.value.outcome_kind);
            try std.testing.expect(!session.busy());
            try std.testing.expectEqual(1, FairCapture.acquisitions);
            var output = (try fixture.service.applicationValue(
                fixture.frame,
                accepted.receipt.task,
                .result,
            )).?;
            defer output.deinit();
            try std.testing.expectEqual(.json, output.encoding);
            try std.testing.expectEqualStrings("99", output.bytes);
            try session.park(fixture.frame);
            return;
        }
    }
    return error.SessionDidNotComplete;
}

fn stageBoundaryFixture(fixture: *FairSchedulingFixture) !u64 {
    const namespace = &fixture.namespace;
    const generation = namespace.store.head.generation;
    try namespace.store.begin();
    defer namespace.store.rollback();
    try namespace.stage("boundary.fixture");
    try std.testing.expect(namespace.store.sealed_generation == null);
    return generation + 1;
}

fn stageAfterEagerCut(fixture: *FairSchedulingFixture, previous: u64) !bool {
    const sealed = try fixture.namespace.sealedHead();
    if (sealed.head.generation == previous) return false;
    try std.testing.expectEqual(previous + 1, sealed.head.generation);
    // Eager cuts seal immediately. A separate pending write must still block observers.
    _ = try stageBoundaryFixture(fixture);
    return true;
}

test "public session seals outward reads before notification cursors and keeps views private" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    const admitted = try fixture.service.submit(fixture.frame, "boundary-reads", 4);
    const id = admitted.receipt.task;
    const namespace = &fixture.namespace;
    const a = fixture.frame;
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service };
    const first = try stageBoundaryFixture(&fixture);
    var page = try fixture.service.taskPage(a, null, 1);
    defer page.deinit();
    try std.testing.expectEqual(1, page.tasks.len);
    try std.testing.expect(try client.notification(a) == null);
    try std.testing.expect(namespace.store.sealed_generation == null);
    var params = native.json.object();
    try native.json.put(a, &params, "task_id", native.json.string(
        try a.dupe(u8, &std.fmt.bytesToHex(id, .lower)),
    ));
    const status = try client.call(a, .@"task.status", params);
    try std.testing.expectEqual(
        namespace.degradedDurability(),
        status.object.get("degraded_durability").?.bool,
    );
    try std.testing.expectEqual(first, namespace.store.sealed_generation.?);
    const second = try stageBoundaryFixture(&fixture);
    client.subscriptions[0] = .{ .id = @splat(9), .task = id, .after = 0 };
    try std.testing.expect(try client.notification(a) != null);
    try std.testing.expect(client.subscriptions[0].?.after > 0);
    try std.testing.expectEqual(second, namespace.store.sealed_generation.?);
    const third = try stageBoundaryFixture(&fixture);
    _ = try client.admission(a, admitted);
    try std.testing.expectEqual(third, namespace.store.sealed_generation.?);
    const fourth = try stageBoundaryFixture(&fixture);
    const path = try std.fmt.allocPrint(a, "{s}/export.par", .{
        fixture.path_buffer[0..fixture.length],
    });
    _ = try fixture.service.exportCheckpoint(a, id, path);
    try std.testing.expectEqual(fourth, namespace.store.sealed_generation.?);
    const fifth = try stageBoundaryFixture(&fixture);
    try session.idleWait(.fromMilliseconds(0));
    try std.testing.expectEqual(fifth, namespace.store.sealed_generation.?);
    const sixth = try stageBoundaryFixture(&fixture);
    try native.json.put(a, &params, "client_operation_id", native.json.string("boundary-cancel"));
    _ = try client.call(a, .@"task.cancel", params);
    try std.testing.expectEqual(sixth, namespace.store.sealed_generation.?);
}

test "public session seals an expired subscription before reporting its range" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssetsWith(GeneratedQuantaApplication);
    try fixture.initHandlers();
    try fixture.initOwner();
    const a = fixture.frame;
    const service = &fixture.service;
    const namespace = &fixture.namespace;
    var session = try native.Session(FairTypes).init(service);
    defer expectCleanup(session.deinit());
    const task = (try service.submit(a, "expired-range", 896)).receipt.task;
    const before = (try service.task(a, task)).value.event_high;
    var client: native.client.Client(FairTypes) = .{ .service = service };
    var params = native.json.object();
    const hex = std.fmt.bytesToHex(task, .lower);
    try native.json.put(a, &params, "task_id", native.json.string(&hex));
    try native.json.put(a, &params, "after_seq", native.json.string("0"));
    try std.testing.expectError(
        error.OutOfMemory,
        client.call(std.testing.failing_allocator, .@"task.subscribe", params),
    );
    try std.testing.expect(try client.notification(a) == null);
    const reply = try client.call(a, .@"task.subscribe", params);
    const id = reply.object.get("subscription_id").?.string;
    namespace.event_history_generation = namespace.store.head.generation;
    for (0..16) |_| {
        const previous = namespace.store.head.generation;
        try std.testing.expectEqual(.progressed, try session.advance(a));
        if (try stageAfterEagerCut(&fixture, previous)) break;
    } else return error.NoStagedEvent;
    const staged = (try service.task(a, task)).value;
    try std.testing.expect(staged.event_high > before);
    try std.testing.expectError(error.Unsealed, namespace.sealedHead());
    const notice = (try client.notification(a)) orelse return error.MissingClosure;
    try std.testing.expectEqualStrings("subscription.closed", notice.object.get("method").?.string);
    const fields = notice.object.get("params").?.object;
    try std.testing.expectEqualStrings(id, fields.get("subscription_id").?.string);
    const last = try native.json.decimal(u64, fields.get("high_water_seq").?);
    try std.testing.expectEqual(staged.event_high, last);
    _ = try namespace.sealedHead();
    try std.testing.expect(try client.notification(a) == null);
}

test "public session seals a waiting turn while another subject remains runnable" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    const question = try fixture.service.submit(fixture.frame, "waiting-subject", 2);
    for (0..32) |_| {
        if (try session.advance(fixture.frame) == .waiting) break;
    } else return error.QuestionNotReached;
    _ = try fixture.service.submit(fixture.frame, "other-subject", 4);
    try fixture.service.runnable.append(fixture.service.allocator, .{ .subject = .{
        .task = question.receipt.task,
    } });
    fixture.service.runnable.cursor = fixture.service.runnable.len - 1;
    const expected = try stageBoundaryFixture(&fixture);
    try std.testing.expectEqual(.waiting, try session.advance(fixture.frame));
    try std.testing.expect(fixture.service.runnable.len > 0);
    try std.testing.expectEqual(expected, fixture.namespace.store.sealed_generation.?);
}

test "public session rounds a positive sub-millisecond idle wait up to a millisecond" {
    const wait = native.Session(FairTypes).waitMilliseconds;
    try std.testing.expectEqual(0, wait(.zero));
    try std.testing.expectEqual(0, wait(.fromNanoseconds(-1)));
    try std.testing.expectEqual(1, wait(.fromNanoseconds(1)));
    try std.testing.expectEqual(1, wait(.fromMicroseconds(999)));
    try std.testing.expectEqual(1, wait(.fromMilliseconds(1)));
    try std.testing.expectEqual(2, wait(.fromMicroseconds(1001)));
    try std.testing.expectEqual(std.math.maxInt(c_int), wait(.fromSeconds(1 << 40)));
}

test "public session keeps advancing after a peer seals a pending write between cuts" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssetsWith(GeneratedQuantaApplication);
    try fixture.initHandlers();
    try fixture.initOwner();
    const a = fixture.frame;
    const namespace = &fixture.namespace;
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    const task = (try fixture.service.submit(a, "peer-quantum", 896)).receipt.task;
    for (0..16) |_| {
        const previous = namespace.store.head.generation;
        try std.testing.expectEqual(.progressed, try session.advance(a));
        if (try stageAfterEagerCut(&fixture, previous)) break;
    } else return error.NoStagedEvent;
    const generation = namespace.store.head.generation;
    var staged = try fixture.service.task(a, task);
    defer staged.deinit();
    const revision = staged.value.execution_revision;
    try std.testing.expectError(error.Unsealed, namespace.sealedHead());
    {
        try namespace.store.begin();
        defer namespace.store.rollback();
        try std.testing.expectError(error.Busy, peerService(&fixture));
    }
    try std.testing.expectError(error.Unsealed, namespace.sealedHead());
    {
        var peer = try peerService(&fixture);
        defer expectCleanup(peer.close(a));
        try std.testing.expectEqual(generation + 1, (try namespace.sealedHead()).head.generation);
        var observed = try peer.task(a, task);
        defer observed.deinit();
        try std.testing.expectEqual(revision, observed.value.execution_revision);
        try std.testing.expectEqual(staged.value.event_high, observed.value.event_high);
    }
    for (0..2) |_| {
        try std.testing.expectEqual(.progressed, try session.advance(a));
        var next = try fixture.service.task(a, task);
        defer next.deinit();
        if (next.value.execution_revision == revision) {
            try std.testing.expectEqual(staged.value.event_high, next.value.event_high);
            continue;
        }
        try std.testing.expectEqual(revision + 1, next.value.execution_revision);
        try std.testing.expectEqual(staged.value.event_high + 1, next.value.event_high);
        return;
    }
    return error.MissingSuccessor;
}

test "public session seals each pure quantum cut, dispatch and capture" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssetsWith(GeneratedQuantaApplication);
    try fixture.initHandlers();
    try fixture.initOwner();
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    const admitted = try fixture.service.submit(fixture.frame, "quantum-batch", 320);
    const base = fixture.namespace.store.head.generation;
    var first: ?u64 = null;
    for (0..1024) |_| {
        try std.testing.expectEqual(.progressed, try session.advance(fixture.frame));
        if (session.busy()) break;
        var saved = try fixture.service.task(fixture.frame, admitted.receipt.task);
        defer saved.deinit();
        if (saved.value.outcome_kind == .progressed) {
            if (first == null) first = saved.value.execution_revision;
            const sealed = try fixture.namespace.sealedHead();
            const expected = base + saved.value.execution_revision;
            try std.testing.expectEqual(expected, sealed.head.generation);
        }
    } else return error.DispatchNotReached;
    try session.idleWait(.fromMilliseconds(5000));
    try std.testing.expect(session.slots[0].worker.?.finished());
    const store = &fixture.namespace.store;
    var saved = try fixture.service.task(fixture.frame, admitted.receipt.task);
    defer saved.deinit();
    try std.testing.expect(saved.value.execution_revision > (first orelse return error.MissingCut));
    const dispatch = base + saved.value.execution_revision + 1;
    try std.testing.expectEqual(dispatch, store.sealed_generation.?);
    try std.testing.expectEqual(.completed, try session.collect(fixture.frame, false));
    try std.testing.expectEqual(dispatch + 1, store.sealed_generation.?);
    try session.idleWait(.fromMilliseconds(0));
    try std.testing.expectEqual(dispatch + 1, store.sealed_generation.?);
}

test "public session owns worker lifetime across retryable publication failure" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const placement: native.placement.Configuration = .{
        .signing_key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(46)),
        .peers = &.{},
    };
    fixture.service.profile.placement = &placement;
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer session.deinit() catch @panic("session left busy");
    const id = try sessionPublicationReady(&fixture, &session);
    const before = fixture.namespace.store.head;
    const work = fixture.service.attempts.first().?;
    var failing = std.testing.FailingAllocator.init(fixture.frame, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, session.collect(failing.allocator(), false));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqualDeep(before, fixture.namespace.store.head);
    try std.testing.expect(!fixture.namespace.store.fenced);
    try std.testing.expect(session.busy() and session.slots[0].publication == .joined);
    try std.testing.expect(session.slots[0].worker.?.future == null);
    const slot = session.slots[0].worker.?;
    try std.testing.expect(slot.result != null and slot.result.? == .acquired);
    const retained = fixture.service.attempts.first().?;
    try std.testing.expectEqualSlices(u8, &work.attempt, &retained.attempt);
    try std.testing.expectEqualSlices(u8, work.request, retained.request);
    try std.testing.expectError(error.Busy, session.deinit());
    try std.testing.expectEqual(.completed, try session.collect(fixture.frame, false));
    try std.testing.expect(!session.busy() and fixture.service.attempts.idle());
    for (0..8) |_| _ = try session.tick(fixture.frame);
    var value = try fixture.service.task(fixture.frame, id);
    defer value.deinit();
    try std.testing.expectEqual(.completed, value.value.outcome_kind);
    try std.testing.expectEqual(1, FairCapture.acquisitions);
    try std.testing.expectEqual(1, try fixture.namespace.store.capabilityAttempts(
        id,
        "fair.leaf.v1",
    ));
}

test "public session owns worker lifetime across concurrent publication retries" {
    for ([_]usize{ 1, 2 }) |failures| {
        try retryPublications(failures, .tick);
        try retryPublications(failures, .split);
    }
}

fn retryPublications(failures: usize, mode: enum { tick, split }) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const placement: native.placement.Configuration = .{
        .signing_key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(46)),
        .peers = &.{},
    };
    fixture.service.profile.placement = &placement;
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    defer sessionDrain(&fixture, &session);
    const frame = fixture.frame;
    const ids = [_][16]u8{
        (try fixture.service.submit(frame, "retry-a", 1)).receipt.task,
        (try fixture.service.submit(frame, "retry-b", 1)).receipt.task,
    };
    for (0..16) |_| {
        _ = try session.advance(frame);
        if (session.slots[1].worker) |second| if (second.future != null) break;
    } else return error.WorkerLaunchNotReached;
    try session.barrier();
    for (session.slots[0..2]) |slot| {
        try slot.worker.?.completion().waitTimeout(fixture.io, SendHandoff.timeout);
    }
    for (0..failures) |i| {
        var failing = std.testing.FailingAllocator.init(frame, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, session.collect(failing.allocator(), false));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(.joined, session.slots[i].publication);
    }
    for (0..ids.len) |i| {
        const progress = switch (mode) {
            .tick => try session.tick(frame),
            .split => step: {
                try std.testing.expectEqual(.completed, try session.collect(frame, false));
                break :step try session.advance(frame);
            },
        };
        if (i == 0) try std.testing.expectEqual(.waiting, progress);
        try std.testing.expectEqual(i == 0, session.busy());
        try session.barrier();
        const published = (failures + i) % ids.len;
        try std.testing.expectEqual(1, try fairCaptures(&fixture, ids[published]));
        try std.testing.expectEqual(i, try fairCaptures(&fixture, ids[1 - published]));
    }
    for (ids) |id| {
        try sessionUntilTerminal(&fixture, &session, id);
        try std.testing.expectEqual(1, try fairCaptures(&fixture, id));
    }
    try std.testing.expect(fixture.service.attempts.idle());
    try std.testing.expectEqual(2, FairCapture.acquisitions);
}

test "public session owns worker lifetime after consumed publication failure" {
    for ([_]SessionPublicationFailure{ .allocation, .storage }) |failure| {
        var fixture: FairSchedulingFixture = .{};
        defer fixture.deinit();
        try fixture.initAssets();
        try fixture.initHandlers();
        try fixture.initOwner();
        var session = try native.Session(FairTypes).init(&fixture.service);
        var session_live = true;
        defer if (session_live) session.deinit() catch @panic("session left busy");
        const id = try sessionPublicationReady(&fixture, &session);
        const before = fixture.namespace.store.head;
        try sessionPublicationFail(&fixture, &session, failure);
        try std.testing.expectEqualDeep(before, fixture.namespace.store.head);
        try std.testing.expect(fixture.namespace.store.fenced and fixture.service.attempts.idle());
        try std.testing.expect(!session.busy() and session.slots[0].publication == .none);
        try std.testing.expect(session.slots[0].worker.?.result == null);
        try std.testing.expectEqual(.none, try session.collect(fixture.frame, false));
        try std.testing.expectError(error.StorageUnavailable, session.tick(fixture.frame));
        try session.deinit();
        session_live = false;
        try sessionPublicationReopen(&fixture);
        session = try native.Session(FairTypes).init(&fixture.service);
        session_live = true;
        for (0..8) |_| _ = try session.tick(fixture.frame);
        var value = try fixture.service.task(fixture.frame, id);
        defer value.deinit();
        try std.testing.expectEqual(
            .unknown,
            try fixture.service.status(fixture.frame, value.value),
        );
        try std.testing.expectEqual(1, FairCapture.acquisitions);
        try std.testing.expectEqual(1, try fixture.namespace.store.capabilityAttempts(
            id,
            "fair.leaf.v1",
        ));
        try std.testing.expect(!session.busy());
    }
}

const SessionLaunchFailure = struct {
    var failing: ?*std.testing.FailingAllocator = null;
    var calls: u32 = 0;

    fn concurrent(
        _: ?*anyopaque,
        _: usize,
        _: std.mem.Alignment,
        _: []const u8,
        _: std.mem.Alignment,
        _: *const fn (*const anyopaque, *anyopaque) void,
    ) std.Io.ConcurrentError!*std.Io.AnyFuture {
        calls += 1;
        if (failing) |allocator| allocator.fail_index = allocator.alloc_index;
        return error.ConcurrencyUnavailable;
    }
};

test "public session owns worker lifetime after failed launch and publication" {
    const failures = [_]enum { uninterrupted, retryable, consumed }{
        .uninterrupted, .retryable, .consumed,
    };
    for (failures) |failure| {
        var fixture: FairSchedulingFixture = .{};
        defer fixture.deinit();
        try fixture.initAssets();
        try fixture.initHandlers();
        try fixture.initOwner();
        const placement: native.placement.Configuration = .{
            .signing_key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(46)),
            .peers = &.{},
        };
        if (failure == .retryable) fixture.service.profile.placement = &placement;
        var failing = std.testing.FailingAllocator.init(fixture.frame, .{});
        SessionLaunchFailure.failing = if (failure == .uninterrupted) null else &failing;
        defer SessionLaunchFailure.failing = null;
        SessionLaunchFailure.calls = 0;
        var vtable = fixture.io.vtable.*;
        vtable.concurrent = SessionLaunchFailure.concurrent;
        fixture.service.io.vtable = &vtable;
        var session = try native.Session(FairTypes).init(&fixture.service);
        var session_live = true;
        defer if (session_live) expectCleanup(session.deinit());
        const accepted = try fixture.service.submit(fixture.frame, "session-launch-failure", 1);
        for (0..8) |_| {
            _ = session.advance(failing.allocator()) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                break;
            };
            if (SessionLaunchFailure.calls != 0) break;
        } else return error.WorkerLaunchNotReached;
        try std.testing.expectEqual(1, SessionLaunchFailure.calls);
        try std.testing.expectEqual(failure != .uninterrupted, failing.has_induced_failure);
        try std.testing.expectEqual(0, FairCapture.acquisitions);
        try std.testing.expect(session.slots[0].worker.?.future == null);
        try std.testing.expectEqual(failure == .consumed, fixture.namespace.store.fenced);
        try std.testing.expectEqual(failure == .retryable, !fixture.service.attempts.idle());
        try std.testing.expectEqual(failure == .retryable, session.busy());
        if (failure == .retryable) {
            try std.testing.expectEqual(.unstarted, session.slots[0].publication);
            try std.testing.expectError(error.Busy, session.deinit());
            try std.testing.expectEqual(.completed, try session.collect(fixture.frame, false));
        }
        try std.testing.expect(!session.busy() and fixture.service.attempts.idle());
        try std.testing.expectEqual(.none, session.slots[0].publication);
        try std.testing.expectEqual(.none, try session.collect(fixture.frame, false));
        if (failure == .consumed) {
            const pending = fencedAttempt(accepted.receipt.task, session.slots[0].worker.?);
            session_live = false;
            try session.deinit();
            try expectReopenedUnsent(&fixture, pending);
        } else {
            var task = try fixture.service.task(fixture.frame, accepted.receipt.task);
            defer task.deinit();
            try std.testing.expectEqual(
                .blocked,
                try fixture.service.status(fixture.frame, task.value),
            );
            try session.park(fixture.frame);
        }
    }
}

fn fairTerminal(fixture: *FairSchedulingFixture, id: [16]u8) !bool {
    var value = try fixture.service.task(fixture.frame, id);
    defer value.deinit();
    return value.value.terminal();
}

fn fairCaptures(fixture: *FairSchedulingFixture, id: [16]u8) !u64 {
    var query = try fixture.namespace.store.database.prepare(
        "SELECT count(*) FROM records WHERE kind='capture' AND task=?",
        &.{.{ .blob = &id }},
    );
    defer query.deinit();
    if (try query.step() != .row) return error.CorruptState;
    return @intCast(try query.integer(0));
}

fn sessionUntilHeld(
    fixture: *FairSchedulingFixture,
    session: *native.Session(FairTypes),
    count: u32,
) !void {
    const deadline = std.Io.Clock.awake.now(fixture.io).toMilliseconds() + 5000;
    while (std.Io.Clock.awake.now(fixture.io).toMilliseconds() < deadline) {
        _ = try session.tick(fixture.frame);
        if (FairCapture.gate.entered.load(.acquire) >= count) return;
        try session.idleWait(.fromMilliseconds(1));
    }
    return error.HeldAcquisitionNotReached;
}

fn sessionUntilTerminal(
    fixture: *FairSchedulingFixture,
    session: *native.Session(FairTypes),
    id: [16]u8,
) !void {
    const deadline = std.Io.Clock.awake.now(fixture.io).toMilliseconds() + 5000;
    while (std.Io.Clock.awake.now(fixture.io).toMilliseconds() < deadline) {
        _ = try session.tick(fixture.frame);
        if (try fairTerminal(fixture, id)) return;
        try session.idleWait(.fromMilliseconds(1));
    }
    return error.SessionDidNotComplete;
}

fn sessionDrain(fixture: *FairSchedulingFixture, session: *native.Session(FairTypes)) void {
    FairCapture.gate.open.store(true, .release);
    for (0..20_000) |_| {
        if (!session.busy()) return;
        _ = session.tick(fixture.frame) catch return;
        session.idleWait(.fromMilliseconds(1)) catch return;
    }
}

fn submitHeld(fixture: *FairSchedulingFixture, slot: usize) ![16]u8 {
    const name = try std.fmt.allocPrint(fixture.frame, "held-agent-{d}", .{slot});
    const id = (try fixture.service.submit(fixture.frame, name, 1)).receipt.task;
    FairCapture.gate.hold(slot, id);
    return id;
}

test "public session wakes only its moved owner after a held acquisition" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const Session = native.Session(FairTypes);
    var spare = try @FieldType(Session, "mailbox").init();
    defer spare.deinit();
    var storage = try Session.init(&fixture.service);
    var moved: Session = undefined;
    var owner = &storage;
    defer expectCleanup(owner.deinit());
    var release: std.Io.Event = .unset;
    FairCapture.gate = .{ .release_event = &release };
    defer FairCapture.gate.release_event = null;
    defer sessionDrain(&fixture, owner);
    defer release.set(fixture.io);
    const task = try submitHeld(&fixture, 0);
    try sessionUntilHeld(&fixture, owner, 1);
    try std.testing.expectEqual(.none, try owner.collect(fixture.frame, false));
    const handle = owner.wakeHandle();
    moved = storage;
    owner = &moved;
    storage = undefined;
    storage.mailbox = spare;
    try std.testing.expectEqual(handle, owner.wakeHandle());
    var descriptors = [_]std.posix.pollfd{
        .{ .fd = owner.wakeHandle(), .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = storage.mailbox.read_fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    try std.testing.expectEqual(0, try std.posix.poll(&descriptors, 0));
    release.set(fixture.io);
    try std.testing.expectEqual(1, try std.posix.poll(&descriptors, 5000));
    try std.testing.expectEqual(std.posix.POLL.IN, descriptors[0].revents);
    try std.testing.expectEqual(0, descriptors[1].revents);
    try std.testing.expectEqual(.completed, try owner.collect(fixture.frame, false));
    try std.testing.expectEqual(0, try std.posix.poll(&descriptors, 0));
    try std.testing.expect(!owner.busy());
    try std.testing.expectEqual(1, FairCapture.acquisitions);
    try std.testing.expectEqual(1, try fairCaptures(&fixture, task));
}

fn cancelShutdown(fixture: *FairSchedulingFixture, session: *native.Session(FairTypes)) !u8 {
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service };
    var connection: native.testing.Connection(FairTypes) = .{
        .application = &fixture.application,
        .artifact_identity = fixture.application.image_identity,
        .instance = "cancel-shutdown",
        .client = &client,
        .shutdown = .cancel,
    };
    var transport = try native.testing.Transport.init(fixture.a, fixture.io, connection.limits);
    defer transport.deinit();
    var loop: native.testing.HostLoop(FairTypes) = .{
        .connection = &connection,
        .transport = &transport,
        .worker = session,
        .shutdown_at = transport.now(),
    };
    for (0..128) |_| {
        try loop.progress(fixture.frame, transport.now(), .cancel);
        if (loop.parked) return loop.code;
    }
    return error.ShutdownDidNotSettle;
}

test "cancel shutdown settles the ready task when another delivery is unknown" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    var first: [16]u8 = undefined;
    var second: [16]u8 = undefined;
    {
        var session = try native.Session(FairTypes).init(&fixture.service);
        defer expectCleanup(session.deinit());
        defer sessionDrain(&fixture, &session);
        FairCapture.gate = .{};
        first = try submitHeld(&fixture, 0);
        try sessionUntilHeld(&fixture, &session, 1);
        second = (try fixture.service.submit(fixture.frame, "ready-to-cancel", 1)).receipt.task;
        fixture.service.dispatch_gate = .held;
        _ = try session.advance(fixture.frame);
        try std.testing.expect((try fairOccurrence(&fixture, second)).state == .ready);
        const worker = session.slots[0].worker.?;
        worker.cancel();
        const deadline = std.Io.Clock.awake.now(fixture.io).toMilliseconds() + 5000;
        while (!worker.finished()) {
            if (std.Io.Clock.awake.now(fixture.io).toMilliseconds() >= deadline)
                return error.WorkerDidNotFinish;
            try session.idleWait(.fromMilliseconds(1));
        }
        try std.testing.expectEqual(@as(u8, 2), try cancelShutdown(&fixture, &session));
    }
    try sessionPublicationReopen(&fixture);
    try std.testing.expect((try fairOccurrence(&fixture, first)).state == .unknown);
    var a = try fixture.service.task(fixture.frame, first);
    defer a.deinit();
    try std.testing.expect(!a.value.terminal());
    var b = try fixture.service.task(fixture.frame, second);
    defer b.deinit();
    try std.testing.expectEqual(.cancelled, b.value.outcome_kind);
    try std.testing.expectEqual(1, FairCapture.acquisitions);
}

test "public session completes another agent while held acquisitions are outstanding" {
    for ([_]u32{ 1, 2 }) |held_count| {
        var fixture: FairSchedulingFixture = .{};
        defer fixture.deinit();
        try fixture.initAssets();
        try fixture.initHandlers();
        try fixture.initOwner();
        var session = try native.Session(FairTypes).init(&fixture.service);
        defer expectCleanup(session.deinit());
        defer sessionDrain(&fixture, &session);
        FairCapture.gate = .{};
        var held: [2][16]u8 = undefined;
        for (0..held_count) |slot| held[slot] = try submitHeld(&fixture, slot);
        try sessionUntilHeld(&fixture, &session, held_count);
        const free = try fixture.service.submit(fixture.frame, "free-agent", 1);
        try sessionUntilTerminal(&fixture, &session, free.receipt.task);
        try std.testing.expectEqual(held_count, FairCapture.gate.entered.load(.acquire));
        for (held[0..held_count]) |id| try std.testing.expect(!try fairTerminal(&fixture, id));
        var output = (try fixture.service.applicationValue(
            fixture.frame,
            free.receipt.task,
            .result,
        )).?;
        defer output.deinit();
        try std.testing.expectEqualStrings("99", output.bytes);
        FairCapture.gate.open.store(true, .release);
        for (held[0..held_count]) |id| try sessionUntilTerminal(&fixture, &session, id);
        try std.testing.expectEqual(held_count + 1, FairCapture.acquisitions);
        try session.park(fixture.frame);
    }
}

test "public session publishes reverse-order completions once and refuses a duplicate" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    defer sessionDrain(&fixture, &session);
    FairCapture.gate = .{};
    const first = try submitHeld(&fixture, 0);
    const second = try submitHeld(&fixture, 1);
    try sessionUntilHeld(&fixture, &session, 2);
    const first_work = fixture.service.attempts.find(.{ .task = first }).?.*;
    const second_work = fixture.service.attempts.find(.{ .task = second }).?.*;
    FairCapture.gate.release(1);
    try sessionUntilTerminal(&fixture, &session, second);
    try std.testing.expect(!try fairTerminal(&fixture, first));
    FairCapture.gate.release(0);
    try sessionUntilTerminal(&fixture, &session, first);
    for ([_][16]u8{ first, second }) |id| try std.testing.expectEqual(1, try fairCaptures(
        &fixture,
        id,
    ));
    const head = fixture.namespace.store.head;
    for ([_]native.tasks.Work{ first_work, second_work }) |work| try std.testing.expectError(
        error.StaleOccurrence,
        fixture.service.completeWork(fixture.frame, work, .{ .acquired = "duplicate" }),
    );
    try std.testing.expectEqualDeep(head, fixture.namespace.store.head);
    for ([_][16]u8{ first, second }) |id| try std.testing.expectEqual(1, try fairCaptures(
        &fixture,
        id,
    ));
    try std.testing.expectEqual(2, FairCapture.acquisitions);
}

test "public session cancels only the requested agent among outstanding acquisitions" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    defer sessionDrain(&fixture, &session);
    FairCapture.gate = .{};
    const cancelled = try submitHeld(&fixture, 0);
    const kept = try submitHeld(&fixture, 1);
    try sessionUntilHeld(&fixture, &session, 2);
    _ = try fixture.service.requestCancel(
        fixture.frame,
        "cancel-one-agent",
        cancelled,
        "cancel one agent",
    );
    const deadline = std.Io.Clock.awake.now(fixture.io).toMilliseconds() + 5000;
    while (fixture.service.attempts.find(.{ .task = cancelled }) != null) {
        if (std.Io.Clock.awake.now(fixture.io).toMilliseconds() >= deadline)
            return error.CancellationNotSettled;
        _ = try session.tick(fixture.frame);
        try session.idleWait(.fromMilliseconds(1));
    }
    try std.testing.expect(fixture.service.attempts.find(.{ .task = kept }) != null);
    FairCapture.gate.release(1);
    try sessionUntilTerminal(&fixture, &session, kept);
    var value = try fixture.service.task(fixture.frame, kept);
    defer value.deinit();
    try std.testing.expectEqual(.completed, value.value.outcome_kind);
    try std.testing.expectEqual(1, try fairCaptures(&fixture, kept));
    try std.testing.expectEqual(0, try fairCaptures(&fixture, cancelled));
}

test "public session exports a settled agent while another acquisition is held" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    defer sessionDrain(&fixture, &session);
    FairCapture.gate = .{};
    const held = try submitHeld(&fixture, 0);
    try sessionUntilHeld(&fixture, &session, 1);
    const settled = try fixture.service.submit(fixture.frame, "settled-agent", 4);
    try sessionUntilTerminal(&fixture, &session, settled.receipt.task);
    const path = try std.fmt.allocPrint(fixture.frame, "{s}/settled.par", .{
        fixture.path_buffer[0..fixture.length],
    });
    _ = try fixture.service.exportCheckpoint(fixture.frame, settled.receipt.task, path);
    const unsettled = try std.fmt.allocPrint(fixture.frame, "{s}/held.par", .{
        fixture.path_buffer[0..fixture.length],
    });
    try std.testing.expectError(
        error.UnsettledOccurrence,
        fixture.service.exportCheckpoint(fixture.frame, held, unsettled),
    );
}

const SealFault = enum { unusable, unsynced };

fn unsealedDispatchRows(fixture: *FairSchedulingFixture) !i64 {
    var rows = try fixture.namespace.store.database.prepare(
        "SELECT count(*) FROM unsealed_dispatches",
        &.{},
    );
    defer rows.deinit();
    if (try rows.step() != .row) return error.MissingCount;
    return rows.integer(0);
}

fn failSealOfDispatch(
    fixture: *FairSchedulingFixture,
    session: *native.Session(FairTypes),
    seal_fault: SealFault,
) !void {
    const a = fixture.frame;
    switch (seal_fault) {
        .unusable => {
            try fixture.temporary.dir.hardLink(
                "state/seal",
                fixture.temporary.dir,
                "state/seal.link",
                fixture.io,
                .{},
            );
            defer expectCleanup(fixture.temporary.dir.deleteFile(fixture.io, "state/seal.link"));
            try std.testing.expectError(error.UnsafeStatePath, session.advance(a));
        },
        .unsynced => {
            const durability = native.testing.durability;
            var trace: durability.Testing = .{ .refuse = .initMany(&.{ .seal, .witness }) };
            durability.Testing.active = &trace;
            defer durability.Testing.active = null;
            try std.testing.expectError(error.StorageUnavailable, session.advance(a));
            const drains = @import("builtin").os.tag.isDarwin();
            const left: @TypeOf(trace.refuse) = if (drains) .empty else .initOne(.witness);
            try std.testing.expect(left.eql(trace.refuse));
        },
    }
}

fn refuseUnsealedWorkerStart(seal_fault: SealFault) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const a = fixture.frame;
    const service = &fixture.service;
    const accepted = try service.submit(a, "unsealed-worker", 1);
    {
        var session = try native.Session(FairTypes).init(service);
        defer expectCleanup(session.deinit());
        service.dispatch_gate = .held;
        for (0..8) |_| _ = try session.tick(a);
        service.dispatch_gate = .unrestricted;
        try failSealOfDispatch(&fixture, &session, seal_fault);
        try std.testing.expect(fixture.namespace.store.fenced);
        try std.testing.expectError(error.Unsealed, fixture.namespace.sealedHead());
        try std.testing.expect(!session.busy() and service.attempts.idle());
        try std.testing.expectEqual(0, FairCapture.acquisitions);
        try std.testing.expectEqual(0, try unsealedDispatchRows(&fixture));
    }
    try sessionPublicationReopen(&fixture);
    var task = try service.task(a, accepted.receipt.task);
    defer task.deinit();
    const id = task.value.current_occurrence orelse return error.MissingOccurrence;
    const bytes = (try fixture.namespace.store.recordBytes(a, "occurrence", id, task.value.id)).?;
    var saved = try protean.contracts.decodeOwned(native.testing.occurrence.Occurrence, a, bytes);
    defer saved.deinit();
    var page = try service.attemptPage(a, task.value.id, task.value.revision, null, 1);
    defer page.deinit();
    try std.testing.expectEqual(1, page.attempts.len);
    switch (seal_fault) {
        .unusable => {
            try std.testing.expect(saved.value.state == .unknown);
            try std.testing.expectEqualDeep(saved.value.state.unknown.id, page.attempts[0].id);
        },
        .unsynced => {
            try std.testing.expect(saved.value.state == .not_sent);
            try std.testing.expectEqualDeep(saved.value.state.not_sent.id, page.attempts[0].id);
            const capture = page.attempts[0].capture orelse
                return error.MissingNonTransmissionEvidence;
            try std.testing.expectEqual(.definitely_not_sent, capture.disposition);
        },
    }
    try std.testing.expectEqual(1, try fixture.namespace.store.capabilityAttempts(
        task.value.id,
        "fair.leaf.v1",
    ));
    try std.testing.expectEqual(0, FairCapture.acquisitions);
    const head = try fixture.namespace.sealedHead();
    try std.testing.expectEqualDeep(fixture.namespace.store.head, head.head);
}

test "public session refuses a worker start on an unsealed head and reopens it unknown" {
    try refuseUnsealedWorkerStart(.unusable);
}

test "public session commits nothing after a failed dispatch seal and reopens it not sent" {
    try refuseUnsealedWorkerStart(.unsynced);
}

const SendHandoff = struct {
    const Session = native.Session(FairTypes);
    const Worker = native.testing.Worker;
    const timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(30) } };

    fn start(
        fixture: *FairSchedulingFixture,
        session: *Session,
        probe: *Worker.SendProbe,
    ) ![16]u8 {
        const worker = session.slots[0].worker.?;
        worker.send_probe = probe;
        const admission = try fixture.service.submit(fixture.frame, "outbound", 1);
        for (0..16) |_| {
            _ = try session.advance(fixture.frame);
            if (worker.future != null) break;
        } else return error.WorkerLaunchNotReached;
        try probe.before.waitTimeout(fixture.io, timeout);
        const head = try fixture.namespace.sealedHead();
        const issued = try fixture.service.attempts.retained(worker.work);
        try std.testing.expect(issued.started and issued.sealed_at > 0);
        try std.testing.expect(issued.sealed_at <= head.head.generation);
        try std.testing.expectEqual(0, @atomicLoad(usize, &FairCapture.acquisitions, .acquire));
        return admission.receipt.task;
    }

    fn expectHeld(io: std.Io, worker: *Worker, probe: *Worker.SendProbe) !void {
        const Wait = std.Io.Event.WaitTimeoutError!void;
        const Observation = union(enum) { held: Wait, finished: Wait };
        var buffer: [2]Observation = undefined;
        var first = std.Io.Select(Observation).init(io, &buffer);
        defer first.cancelDiscard();
        try first.concurrent(.held, std.Io.Event.waitTimeout, .{ &probe.held, io, timeout });
        try first.concurrent(.finished, std.Io.Event.waitTimeout, .{ &worker.done, io, timeout });
        switch (try first.await()) {
            .held => |ready| try ready,
            .finished => |ready| {
                try ready;
                return error.WorkerFinishedBeforeSeal;
            },
        }
    }

    fn hand(
        fixture: *FairSchedulingFixture,
        worker: *Worker,
        probe: *Worker.SendProbe,
        task: [16]u8,
    ) !void {
        FairCapture.gate = .{};
        FairCapture.gate.hold(0, task);
        probe.proceed.set(fixture.io);
        for (0..30_000) |_| {
            if (FairCapture.gate.entered.load(.acquire) == 1) break;
            try fixture.io.sleep(.fromMilliseconds(1), .awake);
        } else return error.SendNotHanded;
        try std.testing.expect(!worker.finished());
        try std.testing.expectEqual(1, @atomicLoad(usize, &FairCapture.acquisitions, .acquire));
    }

    fn close(fixture: *FairSchedulingFixture, session: *Session, probe: *Worker.SendProbe) void {
        for (0..FairCapture.gate.released.len) |slot| FairCapture.gate.release(slot);
        probe.proceed.set(fixture.io);
        if (!fixture.namespace.store.fenced) expectCleanup(session.barrier());
        for (session.slots) |*slot| {
            const worker = slot.worker orelse continue;
            if (worker.future == null) continue;
            if (!worker.finished()) worker.cancel();
            expectCleanup(worker.completion().waitTimeout(fixture.io, timeout));
        }
        for (session.slots) |_| {
            if (!session.busy()) break;
            _ = session.collect(fixture.frame, false) catch |err| switch (err) {
                error.StorageUnavailable => blk: {
                    std.debug.assert(fixture.namespace.store.fenced);
                    break :blk .none;
                },
                else => std.debug.panic("worker cleanup failed: {t}", .{err}),
            };
        }
        expectCleanup(session.deinit());
    }
};

test "public session holds an authorized send until staged work seals" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    var probe: native.testing.Worker.SendProbe = .{};
    var session = try SendHandoff.Session.init(&fixture.service);
    defer SendHandoff.close(&fixture, &session, &probe);
    const task = try SendHandoff.start(&fixture, &session, &probe);
    _ = try fixture.service.submit(fixture.frame, "independent-question", 2);
    for (0..16) |_| {
        const previous = fixture.namespace.store.head.generation;
        try std.testing.expect(try fixture.service.pump(fixture.frame) == .progressed);
        if (try stageAfterEagerCut(&fixture, previous)) break;
    } else return error.PeerDidNotStage;
    try std.testing.expectError(error.Unsealed, fixture.namespace.sealedHead());
    const worker = session.slots[0].worker.?;
    probe.proceed.set(fixture.io);
    try SendHandoff.expectHeld(fixture.io, worker, &probe);
    try std.testing.expect(!worker.finished());
    try std.testing.expectEqual(0, @atomicLoad(usize, &FairCapture.acquisitions, .acquire));
    try session.barrier();
    try worker.completion().waitTimeout(fixture.io, SendHandoff.timeout);
    try std.testing.expectEqual(.completed, try session.collect(fixture.frame, false));
    try std.testing.expectEqual(1, FairCapture.acquisitions);
    try std.testing.expectEqual(1, try fairCaptures(&fixture, task));
}

fn progressWithSend(waiting: bool) !void {
    const input: u32 = 896;
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssetsWith(GeneratedQuantaApplication);
    try fixture.initHandlers();
    try fixture.initOwner();
    var probe: native.testing.Worker.SendProbe = .{};
    var session = try SendHandoff.Session.init(&fixture.service);
    defer SendHandoff.close(&fixture, &session, &probe);
    const task = try SendHandoff.start(&fixture, &session, &probe);
    const worker = session.slots[0].worker.?;
    const a = fixture.frame;
    const peer = (try fixture.service.submit(a, "pure-peer", input)).receipt.task;
    const store = &fixture.namespace.store;
    for (0..16) |_| {
        const previous = store.head.generation;
        try std.testing.expectEqual(.progressed, try session.tick(a));
        if (try stageAfterEagerCut(&fixture, previous)) break;
    } else return error.PeerDidNotStage;
    const base = store.head.generation;
    var before = try fixture.service.task(a, peer);
    defer before.deinit();
    try std.testing.expectEqual(.progressed, before.value.outcome_kind);
    try std.testing.expectError(error.Unsealed, fixture.namespace.sealedHead());
    if (waiting) {
        probe.proceed.set(fixture.io);
        try SendHandoff.expectHeld(fixture.io, worker, &probe);
    }
    try std.testing.expect(!worker.finished());
    try std.testing.expectEqual(0, @atomicLoad(usize, &FairCapture.acquisitions, .acquire));
    const step = try session.tick(a);
    try std.testing.expectEqual(.progressed, step);
    var after = try fixture.service.task(a, peer);
    defer after.deinit();
    try std.testing.expectEqual(.progressed, after.value.outcome_kind);
    try std.testing.expectEqual(
        before.value.execution_revision + 1,
        after.value.execution_revision,
    );
    if (!waiting) {
        try std.testing.expectEqual(base + 1, (try fixture.namespace.sealedHead()).head.generation);
        try session.barrier();
        probe.proceed.set(fixture.io);
    }
    const sealed = try fixture.namespace.sealedHead();
    try std.testing.expectEqual(base + 1, sealed.head.generation);
    try worker.completion().waitTimeout(fixture.io, SendHandoff.timeout);
    try std.testing.expectEqual(.completed, try session.collect(a, false));
    try std.testing.expectEqual(1, FairCapture.acquisitions);
    try std.testing.expectEqual(1, try fairCaptures(&fixture, task));
    try std.testing.expectEqual(0, try fairCaptures(&fixture, peer));
}

test "public session seals pure progress for a waiting send" {
    try progressWithSend(false);
    try progressWithSend(true);
}

const FencedAttempt = struct { task: [16]u8, occurrence: [32]u8, attempt: [32]u8 };

const Handoff = enum { held, handed };

fn fenceAuthorizedSend(fixture: *FairSchedulingFixture, handoff: Handoff) !FencedAttempt {
    var probe: native.testing.Worker.SendProbe = .{};
    var session = try SendHandoff.Session.init(&fixture.service);
    defer SendHandoff.close(fixture, &session, &probe);
    const task = try SendHandoff.start(fixture, &session, &probe);
    if (handoff == .handed)
        try SendHandoff.hand(fixture, session.slots[0].worker.?, &probe, task);
    _ = try fixture.service.submit(fixture.frame, "denied-peer", 0);
    try fixture.namespace.store.database.exec("PRAGMA query_only=ON;");
    errdefer if (!fixture.namespace.store.fenced) {
        expectCleanup(fixture.namespace.store.database.exec("PRAGMA query_only=OFF;"));
    };
    for (0..16) |_| {
        const step = fixture.service.pump(fixture.frame) catch |err| {
            try std.testing.expectEqual(error.StorageUnavailable, err);
            break;
        };
        try std.testing.expect(step == .progressed);
    } else return error.MissingStorageFault;
    try std.testing.expect(fixture.namespace.store.fenced);
    const worker = session.slots[0].worker.?;
    const pending: FencedAttempt = .{
        .task = task,
        .occurrence = worker.work.occurrence,
        .attempt = worker.work.attempt,
    };
    probe.proceed.set(fixture.io);
    FairCapture.gate.release(0);
    try worker.completion().waitTimeout(fixture.io, SendHandoff.timeout);
    try std.testing.expectEqual(@intFromBool(handoff == .handed), FairCapture.acquisitions);
    const Outcome = @TypeOf(std.meta.activeTag(worker.result.?));
    const outcome: Outcome = if (handoff == .handed) .acquired else .not_sent;
    try std.testing.expectEqual(outcome, std.meta.activeTag(worker.result.?));
    if (session.collect(fixture.frame, false)) |result| {
        try std.testing.expectEqual(.completed, result);
    } else |err| try std.testing.expectEqual(error.StorageUnavailable, err);
    try std.testing.expect(!session.busy());
    return pending;
}

test "public session prevents an authorized send after a storage fence" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    _ = try fenceAuthorizedSend(&fixture, .held);
}

test "public session reopens a fenced unsent attempt as definitely not sent" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const pending = try fenceAuthorizedSend(&fixture, .held);
    try expectReopenedUnsent(&fixture, pending);
}

fn expectReopenedUnsent(fixture: *FairSchedulingFixture, pending: FencedAttempt) !void {
    try sessionPublicationReopen(fixture);
    const a = fixture.frame;
    var task = try fixture.service.task(a, pending.task);
    defer task.deinit();
    try std.testing.expectEqual(pending.occurrence, task.value.current_occurrence.?);
    const saved = try fairOccurrenceRecord(fixture, pending.task, pending.occurrence);
    var page = try fixture.service.attemptPage(a, pending.task, task.value.revision, null, 1);
    defer page.deinit();
    try std.testing.expectEqual(1, page.attempts.len);
    try std.testing.expectEqual(pending.attempt, page.attempts[0].id);
    try std.testing.expectEqual(.not_sent, std.meta.activeTag(saved.state));
    try std.testing.expectEqual(pending.attempt, saved.state.not_sent.id);
    const capture = page.attempts[0].capture orelse return error.MissingNonTransmissionEvidence;
    try std.testing.expectEqual(.definitely_not_sent, capture.disposition);
    try std.testing.expectEqual(0, FairCapture.acquisitions);
}

test "public session reopens a send handed before the fence as unknown" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const pending = try fenceAuthorizedSend(&fixture, .handed);
    try sessionPublicationReopen(&fixture);
    var task = try fixture.service.task(fixture.frame, pending.task);
    defer task.deinit();
    try std.testing.expectEqual(pending.occurrence, task.value.current_occurrence.?);
    const saved = try fairOccurrenceRecord(&fixture, pending.task, pending.occurrence);
    try std.testing.expectEqual(.unknown, std.meta.activeTag(saved.state));
    try std.testing.expectEqual(pending.attempt, saved.state.unknown.id);
    try std.testing.expectEqual(1, FairCapture.acquisitions);
}

const FencedPair = struct { held: FencedAttempt, handed: FencedAttempt };

fn fencedAttempt(task: [16]u8, worker: *native.testing.Worker) FencedAttempt {
    return .{ .task = task, .occurrence = worker.work.occurrence, .attempt = worker.work.attempt };
}

fn handPeerSend(
    fixture: *FairSchedulingFixture,
    session: *SendHandoff.Session,
) !*SendHandoff.Worker {
    const task = (try fixture.service.submit(fixture.frame, "handed-peer", 1)).receipt.task;
    FairCapture.gate.hold(1, task);
    const worker = for (0..16) |_| {
        _ = try session.advance(fixture.frame);
        const launched = session.slots[1].worker orelse continue;
        if (launched.future != null) break launched;
    } else return error.WorkerLaunchNotReached;
    try std.testing.expectEqual(task, worker.work.task);
    for (0..30_000) |_| {
        if (FairCapture.gate.entered.load(.acquire) == 1) break;
        try fixture.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.SendNotHanded;
    try std.testing.expect(!worker.finished());
    try std.testing.expectEqual(1, @atomicLoad(usize, &FairCapture.acquisitions, .acquire));
    return worker;
}

fn fenceTwoAgentSends(fixture: *FairSchedulingFixture) !FencedPair {
    var probe: native.testing.Worker.SendProbe = .{};
    var session = try SendHandoff.Session.init(&fixture.service);
    defer SendHandoff.close(fixture, &session, &probe);
    FairCapture.gate = .{};
    const task = try SendHandoff.start(fixture, &session, &probe);
    const held = session.slots[0].worker.?;
    const handed = try handPeerSend(fixture, &session);
    _ = try fixture.service.submit(fixture.frame, "denied-peer", 0);
    try fixture.namespace.store.database.exec("PRAGMA query_only=ON;");
    errdefer if (!fixture.namespace.store.fenced) {
        expectCleanup(fixture.namespace.store.database.exec("PRAGMA query_only=OFF;"));
    };
    for (0..16) |_| {
        const step = fixture.service.pump(fixture.frame) catch |err| {
            try std.testing.expectEqual(error.StorageUnavailable, err);
            break;
        };
        try std.testing.expect(step == .progressed);
    } else return error.MissingStorageFault;
    try std.testing.expect(fixture.namespace.store.fenced);
    const pending: FencedPair = .{
        .held = fencedAttempt(task, held),
        .handed = fencedAttempt(handed.work.task, handed),
    };
    probe.proceed.set(fixture.io);
    FairCapture.gate.release(1);
    try held.completion().waitTimeout(fixture.io, SendHandoff.timeout);
    try handed.completion().waitTimeout(fixture.io, SendHandoff.timeout);
    try std.testing.expectEqual(1, FairCapture.acquisitions);
    try std.testing.expectEqual(.not_sent, std.meta.activeTag(held.result.?));
    try std.testing.expectEqual(.acquired, std.meta.activeTag(handed.result.?));
    for (0..2) |_| {
        if (session.collect(fixture.frame, false)) |result| {
            try std.testing.expectEqual(.completed, result);
        } else |err| try std.testing.expectEqual(error.StorageUnavailable, err);
    }
    try std.testing.expect(!session.busy());
    return pending;
}

test "public session sends nothing after a fence with two agents in flight" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const pending = try fenceTwoAgentSends(&fixture);
    try sessionPublicationReopen(&fixture);
    const a = fixture.frame;
    var held = try fixture.service.task(a, pending.held.task);
    defer held.deinit();
    try std.testing.expectEqual(pending.held.occurrence, held.value.current_occurrence.?);
    const unsent = try fairOccurrenceRecord(&fixture, pending.held.task, pending.held.occurrence);
    try std.testing.expectEqual(.not_sent, std.meta.activeTag(unsent.state));
    try std.testing.expectEqual(pending.held.attempt, unsent.state.not_sent.id);
    var page = try fixture.service.attemptPage(a, pending.held.task, held.value.revision, null, 1);
    defer page.deinit();
    try std.testing.expectEqual(1, page.attempts.len);
    try std.testing.expectEqual(pending.held.attempt, page.attempts[0].id);
    const capture = page.attempts[0].capture orelse return error.MissingNonTransmissionEvidence;
    try std.testing.expectEqual(.definitely_not_sent, capture.disposition);
    var handed = try fixture.service.task(a, pending.handed.task);
    defer handed.deinit();
    try std.testing.expectEqual(pending.handed.occurrence, handed.value.current_occurrence.?);
    const sent = try fairOccurrenceRecord(&fixture, pending.handed.task, pending.handed.occurrence);
    try std.testing.expectEqual(.unknown, std.meta.activeTag(sent.state));
    try std.testing.expectEqual(pending.handed.attempt, sent.state.unknown.id);
    try std.testing.expectEqual(1, FairCapture.acquisitions);
}

fn allowDisclosure(
    _: *anyopaque,
    _: native.placement.Subject,
    _: []const native.testing.state.Reference,
) !void {}

test "public session placement freezes only settled occurrences so its import recovers none" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const a = fixture.frame;
    const p = native.placement;
    const task = (try fixture.service.submit(a, "unsettled", 1)).receipt.task;
    try std.testing.expect(try fixture.service.pump(a) == .progressed);
    const work = (try fixture.service.pump(a)).work;
    const subject: p.Subject = .{ .task = task };
    const key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(61));
    var context: u8 = 0;
    const peers = [_]p.Peer{.{
        .name = "away",
        .site = .{ .key = key.public_key.toBytes(), .namespace = @splat(62) },
        .native_build = fixture.service.profile.runtime_identity,
        .compatibility = try fixture.service.placementCompatibility(a, subject),
        .resource_binding = try fixture.service.resourceIdentity(a),
        .disclosure_policy = @splat(63),
        .context = &context,
        .disclose = allowDisclosure,
    }};
    const config: p.Configuration = .{ .signing_key = key, .peers = &peers };
    fixture.service.profile.placement = &config;
    defer fixture.service.profile.placement = null;
    const cut = try fixture.service.placementCut(a, subject);
    try std.testing.expectError(
        error.UnsettledOccurrence,
        fixture.service.placementFreeze(a, subject, "away", cut, @splat(64)),
    );
    try fixture.service.notSent(a, work);
    const settled = try fairOccurrenceRecord(&fixture, task, work.occurrence);
    try std.testing.expectEqual(.not_sent, std.meta.activeTag(settled.state));
}

fn peerDispatch(open_late: bool, cancel: bool) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const a = fixture.frame;
    const service = &fixture.service;
    var peer = if (!open_late) try peerService(&fixture) else null;
    defer if (peer) |*other| expectCleanup(other.close(a));
    const id = (try service.submit(a, "peer-dispatch", 1)).receipt.task;
    const work = for (0..8) |_| {
        const step = try service.pump(a);
        if (step == .work) break step.work;
    } else return error.DispatchNotReached;
    errdefer if (service.holdsAttempt(work)) expectCleanup(service.notSent(a, work));
    if (open_late) peer = try peerService(&fixture);
    const other = &peer.?;
    const status = try other.status(a, (try other.task(a, id)).value);
    try std.testing.expectError(error.StaleOccurrence, other.notSent(a, work));
    if (cancel) _ = try other.requestCancel(a, "cancel-dispatch", id, "stop");
    const signaled = try service.shouldCancelWork(work);
    const completion = service.notSent(a, work);
    try std.testing.expectEqual(.running, status);
    try std.testing.expectEqual(cancel, signaled);
    try completion;
    try std.testing.expect(!fixture.namespace.store.fenced);
    const saved = try fairOccurrenceRecord(&fixture, id, work.occurrence);
    try std.testing.expectEqual(.not_sent, std.meta.activeTag(saved.state));
}

test "worker start rejects foreign completion after a peer opens during dispatch" {
    try peerDispatch(true, false);
}

test "worker start rejects foreign completion and accepts cancellation through a peer" {
    try peerDispatch(false, true);
}

test "worker start rejects unsealed and stale attempts and executes the retained dispatch" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const service = &fixture.service;
    _ = try service.submit(fixture.frame, "retained-dispatch", 1);
    const work = for (0..8) |_| {
        const step = try service.pump(fixture.frame);
        if (step == .work) break step.work;
    } else return error.DispatchNotReached;
    const worker = try native.testing.Worker.init(fixture.a, fixture.io);
    defer expectCleanup(worker.deinit(fixture.a));
    {
        var forged = work;
        forged.task[0] ^= 1;
        forged.attempt[0] ^= 1;
        forged.sealed_at = fixture.namespace.store.sealed_generation.?;
        _ = try service.attempts.insert(forged);
        defer service.attempts.discard(forged);
        try std.testing.expectError(
            error.Unsealed,
            worker.start(forged, service, null),
        );
    }
    _ = try stageBoundaryFixture(&fixture);
    try std.testing.expectError(error.Unsealed, worker.start(work, service, null));
    try std.testing.expect(worker.future == null);
    try fixture.namespace.barrier();
    var swapped = work;
    swapped.attempt[0] ^= 1;
    try std.testing.expectError(
        error.StaleOccurrence,
        worker.start(swapped, service, null),
    );
    try std.testing.expect(worker.future == null);
    swapped = work;
    swapped.request = "";
    try worker.start(swapped, service, null);
    try awaitLookup(fixture.io, worker);
    defer expectCleanup(worker.release());
    try service.completeWork(fixture.frame, work, worker.result.?);
    try std.testing.expectEqual(1, FairCapture.acquisitions);
}

fn preparationUntilReady(
    pool: *native.testing.preparation.Preparations,
    io: std.Io,
    key: [32]u8,
) !void {
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
    while (std.Io.Clock.awake.now(io).toMilliseconds() < deadline) {
        _ = try pool.advance();
        if (pool.lookup(key) != null) return;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.PreparationDidNotFinish;
}

test "public session preparation defers each waiting subject until one shared job finishes" {
    var hold: native.testing.jobs.Hold = .{ .point = .started };
    defer hold.drain();
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    const preparation = native.testing.preparation;
    var pool = preparation.Preparations.init(fixture.a);
    defer pool.close();
    pool.probe.hold = &hold;
    defer hold.release();
    const checks = try kosmos.Checks.create(native.evaluator.check_capacities);
    defer checks.release();
    const key: [32]u8 = @splat(7);
    const first: native.workspace.Subject = .{ .task = @splat(1) };
    const second: native.workspace.Subject = .{ .task = @splat(2) };
    for ([_]native.workspace.Subject{ first, second }) |subject| {
        pool.current = subject;
        try pool.request(key, .{ .compile = .{
            .image = "not an image",
            .hooks = .{},
            .checks = checks,
        } });
    }
    pool.current = null;
    try std.testing.expect(pool.blocks(first) and pool.blocks(second));
    try std.testing.expect(try pool.advance());
    try hold.reached(10);
    _ = try pool.advance();
    try std.testing.expect(pool.lookup(key) == null and pool.blocks(first));
    hold.release();
    try preparationUntilReady(&pool, fixture.io, key);
    try std.testing.expect(!pool.blocks(first) and !pool.blocks(second));
    try std.testing.expectEqual(1, pool.started);
    try std.testing.expect(pool.lookup(key).? == .refused);
}

test "public session preparation close abandons a held job without joining it" {
    var hold: native.testing.jobs.Hold = .{ .point = .started };
    defer hold.drain();
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    const preparation = native.testing.preparation;
    var pool = preparation.Preparations.init(fixture.a);
    var open = true;
    defer if (open) pool.close();
    pool.probe.hold = &hold;
    defer hold.release();
    const checks = try kosmos.Checks.create(native.evaluator.check_capacities);
    defer checks.release();
    pool.current = .{ .task = @splat(3) };
    try pool.request(@splat(9), .{ .compile = .{
        .image = "not an image",
        .hooks = .{},
        .checks = checks,
    } });
    pool.current = null;
    try std.testing.expect(try pool.advance());
    try hold.reached(10);
    const started = std.Io.Clock.awake.now(fixture.io);
    open = false;
    pool.close();
    const elapsed = started.durationTo(std.Io.Clock.awake.now(fixture.io));
    try std.testing.expect(elapsed.toMilliseconds() < 1_000);
    try std.testing.expect(!hold.released.isSet());
}

const ColdSection = struct {
    const Reply = protean.contracts.workspace.Reply;

    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const number = try b.scalar(u32);
        const effect = try horos_authoring.interop.operationId(c.author, try c.external(
            "cold-section",
            try c.schema(u32),
            try c.schema(Reply),
            .read,
        ));
        const entry = try b.declare(&.{number}, number, &.{effect}, &.{});
        const input = try b.reference(b.parameter(entry, 0));
        const reply = try horos_authoring.interop.schemaId(c.author, try c.schema(Reply));
        try b.define(entry, try b.bind(
            try b.variable(reply),
            try b.term(.{ .perform = .{ .effect = effect, .payload = input } }),
            try b.pure(input),
        ));
        return b.module(entry, try b.scalar(void));
    }

    fn authorize(ctx: native.registry.ProjectionContext, _: []const u8) ![]u8 {
        return protean.contracts.encodeOwned(native.workspace.Authorized, ctx.allocator, .{
            .command = .{ .program = .{ .inspect = .{
                .target = .{ .semantic_source = .{
                    .subject = .{ .controller = .{ .cut = .{
                        .epoch = 0,
                        .execution_revision = 1,
                    } } },
                    .section = .{ .selected = .{} },
                } },
                .page = .{ .maximum = 32 },
            } } },
        });
    }

    fn payload(a: std.mem.Allocator) ![]u8 {
        return native.values.schemaBytes(u32, a);
    }

    fn replySchema(a: std.mem.Allocator) ![]u8 {
        return native.values.schemaBytes(Reply, a);
    }
};

test "cancel shutdown settles a task waiting for a held source render before reopen" {
    try cancelDuringRender(false);
    try cancelDuringRender(true);
}

fn cancelDuringRender(through_peer: bool) !void {
    var hold: native.testing.jobs.Hold = .{ .point = .started };
    defer hold.drain();
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssetsWith(ColdSection);
    try fixture.initHandlersWith(.{
        .identity = "cold-section",
        .resource_role = "workspace",
        .kind = .workspace,
        .payload_schema = ColdSection.payload,
        .resume_schema = ColdSection.replySchema,
        .workspace = ColdSection.authorize,
    });
    try fixture.initOwner();
    const root = (try fixture.service.submit(fixture.frame, "read-cold-section", 0)).receipt.task;
    fixture.service.preparations.probe.hold = &hold;
    defer hold.release();
    {
        var session = try native.Session(FairTypes).init(&fixture.service);
        defer expectCleanup(session.deinit());
        for (0..8) |_| {
            _ = try session.advance(fixture.frame);
            if (fixture.service.preparations.running.items.len != 0) break;
        }
        try std.testing.expect(fixture.service.preparations.blocks(.{ .task = root }));
        try hold.reached(10);
        if (through_peer) {
            try session.barrier();
            {
                var peer = try peerService(&fixture);
                defer expectCleanup(peer.close(fixture.frame));
                _ = try peer.requestCancel(fixture.frame, "stop-render", root, "stop");
            }
            for (0..16) |_| {
                _ = try session.tick(fixture.frame);
                try session.barrier();
                var saved = try fixture.service.task(fixture.frame, root);
                defer saved.deinit();
                if (saved.value.terminal()) break;
            } else return error.CancellationBlockedByRender;
        } else try std.testing.expectEqual(0, try cancelShutdown(&fixture, &session));
    }
    try sessionPublicationReopen(&fixture);
    var saved = try fixture.service.task(fixture.frame, root);
    defer saved.deinit();
    try std.testing.expectEqual(.cancelled, saved.value.outcome_kind);
    try std.testing.expect(!hold.released.isSet());
}

test "direct pump delivers a cold render after public session detach" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssetsWith(ColdSection);
    try fixture.initHandlersWith(.{
        .identity = "cold-section",
        .resource_role = "workspace",
        .kind = .workspace,
        .payload_schema = ColdSection.payload,
        .resume_schema = ColdSection.replySchema,
        .workspace = ColdSection.authorize,
    });
    try fixture.initOwner();
    const a = fixture.frame;
    const service = &fixture.service;
    const root = (try service.submit(a, "detached-source", 0)).receipt.task;
    {
        var session = try native.Session(FairTypes).init(service);
        defer expectCleanup(session.deinit());
        for (0..8) |_| {
            const step = try session.advance(a);
            if (service.preparations.blocks(.{ .task = root })) {
                try std.testing.expect(step != .idle);
                break;
            }
        } else return error.NoPreparation;
    }
    for (0..16) |_| {
        _ = try service.pump(a);
        var task = try service.task(a, root);
        defer task.deinit();
        if (task.value.outcome_kind == .completed) return;
    }
    return error.NoRenderDelivery;
}

test "public session wakes from an idle wait when a source render finishes" {
    var hold: native.testing.jobs.Hold = .{ .point = .started };
    defer hold.drain();
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssetsWith(ColdSection);
    try fixture.initHandlersWith(.{
        .identity = "cold-section",
        .resource_role = "workspace",
        .kind = .workspace,
        .payload_schema = ColdSection.payload,
        .resume_schema = ColdSection.replySchema,
        .workspace = ColdSection.authorize,
    });
    try fixture.initOwner();
    _ = (try fixture.service.submit(fixture.frame, "wake-cold-section", 0)).receipt.task;
    fixture.service.preparations.probe.hold = &hold;
    defer hold.release();
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    for (0..8) |_| {
        _ = try session.advance(fixture.frame);
        if (fixture.service.preparations.running.items.len != 0) break;
    }
    try std.testing.expectEqual(1, fixture.service.preparations.running.items.len);
    const job = fixture.service.preparations.running.items[0];
    try hold.reached(10);
    _ = try session.collect(fixture.frame, false);
    hold.release();
    const limit = std.Io.Clock.awake.now(fixture.io).toMilliseconds() + 60_000;
    while (job.phase.load(.acquire) != .finished) {
        if (std.Io.Clock.awake.now(fixture.io).toMilliseconds() >= limit)
            return error.PreparationDidNotFinish;
        try fixture.io.sleep(.fromMilliseconds(1), .awake);
    }
    const waiting = std.Io.Clock.awake.now(fixture.io).toMilliseconds();
    try session.idleWait(.fromMilliseconds(5000));
    const waited = std.Io.Clock.awake.now(fixture.io).toMilliseconds() - waiting;
    try std.testing.expect(waited < 1000);
}

test "public session wakes for a source render completed after thread refusal" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssetsWith(ColdSection);
    try fixture.initHandlersWith(.{
        .identity = "cold-section",
        .resource_role = "workspace",
        .kind = .workspace,
        .payload_schema = ColdSection.payload,
        .resume_schema = ColdSection.replySchema,
        .workspace = ColdSection.authorize,
    });
    try fixture.initOwner();
    const a = fixture.frame;
    const service = &fixture.service;
    const root = (try service.submit(a, "inline-cold-section", 0)).receipt.task;
    var session = try native.Session(FairTypes).init(service);
    defer expectCleanup(session.deinit());
    const jobs = native.testing.jobs;
    jobs.probe = struct {
        fn refuse(_: jobs.Site) std.Thread.SpawnError!void {
            return error.SystemResources;
        }
    }.refuse;
    defer jobs.probe = null;
    var wake = [_]std.posix.pollfd{
        .{ .fd = session.wakeHandle(), .events = std.posix.POLL.IN, .revents = 0 },
    };
    for (0..8) |_| {
        try std.testing.expectEqual(.none, try session.collect(a, false));
        try std.testing.expectEqual(0, try std.posix.poll(&wake, 0));
        _ = try session.advance(a);
        if (service.preparations.running.items.len != 0) break;
    } else return error.NoPreparation;
    const job = service.preparations.running.items[0];
    try std.testing.expect(job.thread == null and job.phase.load(.acquire) == .finished);
    try std.testing.expect(service.preparations.blocks(.{ .task = root }));
    try std.testing.expect(!session.busy() and !session.verifying());
    try std.testing.expectEqual(1, try std.posix.poll(&wake, 0));
    try std.testing.expectEqual(std.posix.POLL.IN, wake[0].revents);
    try session.idleWait(.fromMilliseconds(1000));
    try std.testing.expectEqual(.none, try session.collect(a, false));
    try std.testing.expectEqual(0, try std.posix.poll(&wake, 0));
    _ = try session.advance(a);
    try std.testing.expect(!service.preparations.blocks(.{ .task = root }));
}

test "public session returns from an idle wait whose duration is negative" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    const Mailbox = @TypeOf(session.mailbox);
    const Wake = struct {
        returned: std.atomic.Value(bool) = .init(false),

        fn later(wake: *@This(), io: std.Io, mailbox: *const Mailbox) void {
            for (0..2000) |_| {
                if (wake.returned.load(.acquire)) break;
                io.sleep(.fromMilliseconds(1), .awake) catch break;
            }
            mailbox.signal();
        }
    };
    var wake: Wake = .{};
    const waker = try std.Thread.spawn(.{}, Wake.later, .{ &wake, fixture.io, &session.mailbox });
    defer waker.join();
    defer wake.returned.store(true, .release);
    const waiting = std.Io.Clock.awake.now(fixture.io).toMilliseconds();
    try session.idleWait(.fromMilliseconds(-5));
    const waited = std.Io.Clock.awake.now(fixture.io).toMilliseconds() - waiting;
    try std.testing.expect(waited < 1000);
}

fn collectPreparationJobs(pool: *native.testing.preparation.Preparations) !void {
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 10_000;
    while (pool.running.items.len != 0) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.Timeout;
        _ = try pool.advance();
        if (pool.running.items.len != 0) try io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "last preparation cancellation drops queued input and unclaimed results" {
    var pool = native.testing.preparation.Preparations.init(std.testing.allocator);
    defer pool.close();
    const first: native.workspace.Subject = .{ .task = @splat(1) };
    const second: native.workspace.Subject = .{ .task = @splat(2) };
    const key: [32]u8 = @splat(3);
    const checks = try kosmos.Checks.create(native.evaluator.check_capacities);
    defer checks.release();
    const request: native.testing.preparation.Request = .{ .compile = .{
        .image = "invalid image",
        .hooks = .{},
        .checks = checks,
    } };
    for ([_]native.workspace.Subject{ first, second }) |subject| {
        pool.current = subject;
        try pool.request(key, request);
    }
    pool.cancelWait(first);
    try std.testing.expect(pool.blocks(second));
    try std.testing.expectEqual(1, pool.queued.items.len);
    pool.cancelWait(second);
    try std.testing.expectEqual(0, pool.budget.?.used.load(.monotonic));
    try std.testing.expect(!try pool.advance());
    try std.testing.expectEqual(0, pool.started);
    for (0..3) |i| {
        pool.current = first;
        try pool.request(key, request);
        try std.testing.expect(try pool.advance());
        pool.cancelWait(first);
        pool.current = null;
        if (i == 1) {
            pool.current = second;
            try pool.request(key, request);
        }
        if (i == 2) {
            const reclaimed = try pool.prepare(key, request);
            defer reclaimed.deinit();
            try std.testing.expect(reclaimed.value == .refused);
        }
        try collectPreparationJobs(&pool);
        if (i == 1) {
            try std.testing.expectEqual(1, pool.deliveries.items.len);
            pool.cancelWait(second);
            try std.testing.expectEqual(0, pool.deliveries.items.len);
        }
        if (i != 2) try std.testing.expect(pool.lookup(key) == null);
        try std.testing.expectEqual(i + 1, pool.started);
    }
}

test "public session prepared source sections page identically to streamed rendering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const records = native.source_records;
    const document: records.Document = .{
        .version = 1,
        .module = try native.kosmos.Programs.exampleGuestAnalysis(a),
    };
    const text = try records.serializeRecord(records.Document, a, document);
    try std.testing.expect(text.len > 48 * 1024);
    const offsets = [_]u64{
        0, 1, text.len / 3, text.len / 2, text.len - 1, text.len, text.len + 1,
    };
    for (offsets) |offset| {
        for ([_]u32{ 1, 7, 4096, 48 * 1024 }) |maximum| {
            const page: protean.contracts.workspace.Page = .{
                .offset = offset,
                .maximum = maximum,
            };
            const streamed = records.pageRecord(records.Document, a, document, page);
            const prepared = native.testing.workspace_projection.page(a, text, page);
            if (streamed) |value| {
                try std.testing.expectEqualStrings(
                    try native.json.canonical(a, value),
                    try native.json.canonical(a, try prepared),
                );
            } else |err| try std.testing.expectError(err, prepared);
        }
    }
}

const PreparationPool = native.testing.preparation.Preparations;
const PreparationRequest = native.testing.preparation.Request;

fn sourceRequest(checks: *kosmos.Checks, runtime: []const u8, key: u8) PreparationRequest {
    return .{ .render = .{
        .runtime = runtime,
        .guest = .{ .bytes = key, .digest = @splat(key) },
        .section = .{ .summary = .{} },
        .checks = checks,
    } };
}

fn expectPreparationBytes(pool: *PreparationPool) !void {
    var queued: u64 = 0;
    for (pool.queued.items) |entry| queued += entry.request.size();
    var retained: u64 = 0;
    for (pool.ready.items) |entry| {
        if (entry.outcome == .bytes) retained += entry.outcome.bytes.len;
    }
    try std.testing.expectEqual(retained, pool.bytes);
    try std.testing.expect(queued + retained <= pool.bytes_max);
    if (pool.budget) |budget|
        try std.testing.expect(budget.used.load(.monotonic) <= pool.bytes_max);
}

fn checkPreparationText(
    a: std.mem.Allocator,
    request: PreparationRequest,
    bytes: []const u8,
) !void {
    const reference = try request.execute(a);
    try std.testing.expect(reference == .bytes);
    defer a.free(reference.bytes);
    try std.testing.expectEqualSlices(u8, reference.bytes, bytes);
}

fn inspectedSection(
    fixture: *FairSchedulingFixture,
    task: native.testing.state.Task,
) ![]const u8 {
    const reply = try fixture.service.workspaceCommand(fixture.frame, "read-shared", task.id, .{
        .program = .{ .inspect = .{
            .target = .{ .semantic_source = .{
                .subject = .{ .controller = .{ .cut = .{
                    .epoch = task.controller_epoch,
                    .execution_revision = task.execution_revision,
                } } },
                .section = .{ .summary = .{} },
            } },
            .page = .{ .maximum = 97, .offset = 11 },
        } },
    });
    try std.testing.expectEqual(.observed, reply.disposition);
    return reply.observation_json.bytes;
}

test "a synchronous section read shares the pending render and its page bytes" {
    var hold: native.testing.jobs.Hold = .{ .point = .reader, .release_seconds = 60 };
    defer hold.drain();
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const task = (try fixture.service.submit(fixture.frame, "shared-render", 0)).receipt.task;
    var record = try fixture.service.task(fixture.frame, task);
    defer record.deinit();
    const pool = fixture.service.preparations;
    const expected = try inspectedSection(&fixture, record.value);
    pool.abandon();
    const started = pool.started;
    pool.current = .{ .task = task };
    try std.testing.expectError(error.PreparationPending, inspectedSection(&fixture, record.value));
    pool.current = null;
    pool.probe.hold = &hold;
    defer hold.release();
    try std.testing.expect(try pool.advance());
    try hold.reached(10);
    const actual = try inspectedSection(&fixture, record.value);
    try std.testing.expect(hold.reader_seen);
    try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expectEqual(started + 1, pool.started);
    pool.current = .{ .task = task };
    try std.testing.expectEqualStrings(expected, try inspectedSection(&fixture, record.value));
    try std.testing.expectEqual(0, pool.deliveries.items.len);
    try std.testing.expectEqual(started + 1, pool.started);
    pool.current = null;
}

test "queued preparation inputs share the byte limit with results held for readers" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const pool = fixture.service.preparations;
    const support = @import("workspace_test_support.zig");
    const runtime = try support.packagedRuntime(fixture.service.roots, fixture.frame);
    const checks = fixture.service.roots.checks();
    pool.bytes_max = runtime.len * 2;
    for ([_]u8{ 1, 2 }) |key| {
        pool.current = .{ .task = @splat(key) };
        try pool.request(@splat(key), sourceRequest(checks, runtime, key));
        try expectPreparationBytes(pool);
    }
    pool.current = .{ .task = @splat(3) };
    const third = sourceRequest(checks, runtime, 3);
    try std.testing.expectError(error.PreparationCapacity, pool.request(@splat(3), third));
    const immediate = try pool.prepare(@splat(3), third);
    defer immediate.deinit();
    try std.testing.expect(immediate.owned);
    try checkPreparationText(fixture.a, third, immediate.value.bytes);
    try expectPreparationBytes(pool);
    pool.current = null;
    const deadline = std.Io.Clock.awake.now(fixture.io).toMilliseconds() + 300_000;
    while (pool.waiting.items.len != 0) {
        _ = try pool.advance();
        try expectPreparationBytes(pool);
        if (std.Io.Clock.awake.now(fixture.io).toMilliseconds() >= deadline) return error.Timeout;
        try fixture.io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(2, pool.deliveries.items.len);
    try std.testing.expect(pool.bytes > 0);
    pool.bytes_max = pool.bytes;
    const last = sourceRequest(checks, runtime, 4);
    const uncached = try pool.prepare(@splat(4), last);
    defer uncached.deinit();
    try std.testing.expect(uncached.owned);
    try checkPreparationText(fixture.a, last, uncached.value.bytes);
    try expectPreparationBytes(pool);
    for ([_]u8{ 1, 2 }) |key| {
        pool.current = .{ .task = @splat(key) };
        const delivered = pool.lookup(@splat(key)).?;
        try checkPreparationText(fixture.a, sourceRequest(checks, runtime, key), delivered.bytes);
        try expectPreparationBytes(pool);
    }
    try std.testing.expectEqual(0, pool.deliveries.items.len);
    pool.current = null;
}

test "read-only namespace task audit preserves retained bindings and callback order" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    fixture.profile.resources = &.{ "audit-resource-one", "audit-resource-two" };
    for (&fixture.grants) |*grant| grant.resource_identity = try fixture.profile.resourceIdentity(
        fixture.a,
        fixture.application.image_identity,
    );
    try fixture.initOwner();
    const pending = try fixture.service.submit(fixture.frame, "audit-pending", 2);
    const completed = try fixture.service.submit(fixture.frame, "audit-completed", 4);
    for (0..8) |_| try std.testing.expect(try fixture.service.pump(fixture.frame) != .work);
    var first = try fixture.service.task(fixture.frame, pending.receipt.task);
    defer first.deinit();
    var second = try fixture.service.task(fixture.frame, completed.receipt.task);
    defer second.deinit();
    try std.testing.expect(!first.value.terminal() and second.value.terminal());
    try std.testing.expectEqual(2, first.value.resources.items.len);
    const head = fixture.namespace.store.head;
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.namespace.close();
    fixture.namespace_live = false;
    var audit: NamespaceTaskAudit = .{ .expected = .{ first.value, second.value } };
    try audit.check(&fixture);
    fixture.namespace = try native.Namespace.open(fixture.a, fixture.io, fixture.path);
    fixture.namespace_live = true;
    try std.testing.expectEqualDeep(head, fixture.namespace.store.head);
}

test "derived attempt index preserves sealed history and read-only admission" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const admitted = try fixture.service.submit(fixture.frame, "index-terminal", 4);
    for (0..8) |_| try std.testing.expect(try fixture.service.pump(fixture.frame) != .work);
    var task = try fixture.service.task(fixture.frame, admitted.receipt.task);
    defer task.deinit();
    try std.testing.expect(task.value.terminal());
    const head = fixture.namespace.store.head;
    const identity = fixture.namespace.identity;
    const seal = try indexSeal(&fixture);
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.namespace.store.database.exec("DROP INDEX attempt_tasks;");
    try fixture.namespace.close();
    fixture.namespace_live = false;
    try checkUnindexedAudit(&fixture);
    fixture.namespace = try native.Namespace.open(fixture.a, fixture.io, fixture.path);
    fixture.namespace_live = true;
    try checkIndexAdmission(&fixture);
    try openIndexService(&fixture);
    try expectAttemptIndex(&fixture, true);
    try std.testing.expectEqualDeep(head, fixture.namespace.store.head);
    try std.testing.expectEqualDeep(identity, fixture.namespace.identity);
    try expectSealPreserved(seal, try indexSeal(&fixture));
    var current = try fixture.service.task(fixture.frame, admitted.receipt.task);
    defer current.deinit();
    try std.testing.expectEqualDeep(task.value, current.value);
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    const indexed = try namespaceAuditBytes(&fixture);
    try openIndexService(&fixture);
    try std.testing.expectEqualSlices(u8, &indexed, &try namespaceAuditBytes(&fixture));
    try fixture.namespace.store.begin();
    defer fixture.namespace.store.rollback();
    try fixture.namespace.commit("test.derived-index.next-transition");
    try std.testing.expectEqual(head.generation + 1, fixture.namespace.store.head.generation);
}

const IndexSeal = struct {
    rest: []u8,
    claims: [2]KeyClaim,

    const KeyClaim = struct { high_water: u64, serial: u64 };
    const claim_start = 8192;
    const claim_stride = 4096;
    const claim_bytes = 56;

    fn latest(self: IndexSeal) KeyClaim {
        return if (self.claims[0].serial > self.claims[1].serial)
            self.claims[0]
        else
            self.claims[1];
    }
};

fn indexSeal(fixture: *FairSchedulingFixture) !IndexSeal {
    const seal = try std.Io.Dir.cwd().readFileAlloc(
        fixture.io,
        try std.fmt.allocPrint(fixture.frame, "{s}/seal", .{fixture.path}),
        fixture.frame,
        .unlimited,
    );
    try std.testing.expectEqual(2 * 65536, seal.len);
    var result: IndexSeal = .{ .rest = seal, .claims = undefined };
    for (&result.claims, 0..) |*claim, index| {
        const offset = IndexSeal.claim_start + index * IndexSeal.claim_stride;
        const record = seal[offset..][0..IndexSeal.claim_bytes];
        claim.* = .{
            .high_water = std.mem.readInt(u64, record[8..16], .little),
            .serial = std.mem.readInt(u64, record[16..24], .little),
        };
        @memset(record, 0);
    }
    try std.testing.expect(result.latest().serial > 0);
    return result;
}

fn expectSealPreserved(before: IndexSeal, after: IndexSeal) !void {
    try std.testing.expectEqualSlices(u8, before.rest, after.rest);
    for (before.claims, after.claims) |old, new| {
        try std.testing.expect(new.serial >= old.serial);
        try std.testing.expect(new.high_water >= old.high_water);
    }
    try std.testing.expect(after.latest().serial > before.latest().serial);
    try std.testing.expect(after.latest().high_water > before.latest().high_water);
}

fn checkUnindexedAudit(fixture: *FairSchedulingFixture) !void {
    const before = try namespaceAuditBytes(fixture);
    try std.testing.expectError(error.UnsupportedApplicationSchema, native.Namespace.audit(
        fixture.a,
        fixture.io,
        fixture.path,
        fixture.handlers,
        .{ .validate = rejectIndexHistoricalValue },
    ));
    try std.testing.expectEqualSlices(u8, &before, &try namespaceAuditBytes(fixture));
    const report = try native.Namespace.audit(
        fixture.a,
        fixture.io,
        fixture.path,
        fixture.handlers,
        null,
    );
    try std.testing.expectEqual(1, report.tasks);
    try std.testing.expectEqualSlices(u8, &before, &try namespaceAuditBytes(fixture));
}

fn rejectIndexHistoricalValue(_: ?*anyopaque, _: native.NamespaceApplicationValue) !void {
    return error.UnsupportedApplicationSchema;
}

fn checkIndexAdmission(fixture: *FairSchedulingFixture) !void {
    try expectAttemptIndex(fixture, false);
    const before = try namespaceAuditBytes(fixture);
    fixture.profile.authority.revoked = true;
    try std.testing.expectError(error.Denied, openIndexService(fixture));
    fixture.profile.authority.revoked = false;
    try std.testing.expectEqualSlices(u8, &before, &try namespaceAuditBytes(fixture));
    try fixture.namespace.store.database.exec("PRAGMA query_only=ON;");
    try std.testing.expectError(
        error.StorageUnavailable,
        fixture.namespace.store.installAttemptIndex(),
    );
    try fixture.namespace.store.database.exec("PRAGMA query_only=OFF;");
    try std.testing.expect(!fixture.namespace.store.transaction);
    try std.testing.expect(!fixture.namespace.store.fenced);
    try expectAttemptIndex(fixture, false);
    try std.testing.expectEqualSlices(u8, &before, &try namespaceAuditBytes(fixture));
}

fn openIndexService(fixture: *FairSchedulingFixture) !void {
    fixture.service = try native.tasks.Service(FairTypes).init(
        fixture.a,
        fixture.io,
        &fixture.namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        fixture.profile,
    );
    fixture.service_live = true;
}

fn expectAttemptIndex(fixture: *FairSchedulingFixture, exists: bool) !void {
    var row = try fixture.namespace.store.database.prepare(
        "SELECT count(*) FROM sqlite_schema WHERE type='index' AND name='attempt_tasks'",
        &.{},
    );
    defer row.deinit();
    try std.testing.expectEqual(.row, try row.step());
    try std.testing.expectEqual(@as(i64, @intFromBool(exists)), try row.integer(0));
}

const NamespaceTaskAudit = struct {
    expected: [2]native.testing.state.Task,
    values: [2]u32 = @splat(0),
    tasks: [2]u32 = @splat(0),
    reject_value: bool = false,
    reject_task: bool = false,

    fn check(self: *@This(), fixture: *FairSchedulingFixture) !void {
        const before = try namespaceAuditBytes(fixture);
        self.reject_task = true;
        try std.testing.expectError(error.UnsupportedExecutionBinding, native.Namespace.audit(
            fixture.a,
            fixture.io,
            fixture.path,
            fixture.handlers,
            .{ .context = self, .validate = validate, .task = observe },
        ));
        try std.testing.expectEqual(1, self.tasks[0] + self.tasks[1]);
        try std.testing.expectEqualSlices(u8, &before, &try namespaceAuditBytes(fixture));
        self.reset();
        const report = try native.Namespace.audit(
            fixture.a,
            fixture.io,
            fixture.path,
            fixture.handlers,
            .{ .context = self, .validate = validate, .task = observe },
        );
        try std.testing.expectEqual(2, report.tasks);
        try std.testing.expectEqual(1, report.nonterminal_tasks);
        try std.testing.expectEqual(.verified, report.application_readability);
        try std.testing.expectEqual(.not_assessed, report.continuation_compatibility);
        try std.testing.expectEqualDeep([_]u32{ 1, 1 }, self.tasks);
        try std.testing.expectEqualDeep([_]u32{ 1, 3 }, self.values);
        self.reset();
        _ = try native.Namespace.audit(
            fixture.a,
            fixture.io,
            fixture.path,
            fixture.handlers,
            .{ .context = self, .validate = validate },
        );
        try std.testing.expectEqualDeep([_]u32{ 0, 0 }, self.tasks);
        try std.testing.expectEqualDeep([_]u32{ 1, 3 }, self.values);
        self.reset();
        self.reject_value = true;
        try std.testing.expectError(error.UnsupportedApplicationSchema, native.Namespace.audit(
            fixture.a,
            fixture.io,
            fixture.path,
            fixture.handlers,
            .{ .context = self, .validate = validate, .task = observe },
        ));
        try std.testing.expectEqualDeep([_]u32{ 0, 0 }, self.tasks);
        try std.testing.expectEqualSlices(u8, &before, &try namespaceAuditBytes(fixture));
    }

    fn reset(self: *@This()) void {
        self.values = @splat(0);
        self.tasks = @splat(0);
        self.reject_value = false;
        self.reject_task = false;
    }

    fn index(self: *const @This(), task: [16]u8) !usize {
        for (self.expected, 0..) |expected, offset| {
            if (std.mem.eql(u8, &expected.id, &task)) return offset;
        }
        return error.UnexpectedAuditTask;
    }

    fn validate(context: ?*anyopaque, value: native.NamespaceApplicationValue) !void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (self.reject_value) return error.UnsupportedApplicationSchema;
        const offset = try self.index(value.task);
        try std.testing.expectEqual(0, self.tasks[offset]);
        try std.testing.expectEqualStrings(FairTypes.application_id, value.application_id);
        const number = if (value.encoding == .contract) blk: {
            var decoded = try protean.contracts.decodeOwned(
                u32,
                std.testing.allocator,
                value.bytes,
            );
            defer decoded.deinit();
            break :blk decoded.value;
        } else try std.fmt.parseInt(u32, value.bytes, 10);
        try std.testing.expectEqual(@as(u32, if (offset == 0) 2 else 4), number);
        try std.testing.expectEqualStrings(
            if (value.kind == .input) FairTypes.input_schema_id else FairTypes.output_schema_id,
            value.schema_id,
        );
        self.values[offset] += 1;
    }

    fn observe(context: ?*anyopaque, view: native.Namespace.AuditTaskView) !void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const offset = try self.index(view.task);
        const expected = self.expected[offset];
        try std.testing.expectEqual(0, self.tasks[offset]);
        try std.testing.expectEqual(
            @as(u32, if (expected.terminal()) 3 else 1),
            self.values[offset],
        );
        try std.testing.expectEqual(expected.revision, view.revision);
        try std.testing.expectEqual(expected.terminal(), view.terminal);
        try std.testing.expectEqualStrings(expected.application_id.bytes, view.application_id);
        try std.testing.expectEqualStrings(expected.principal.bytes, view.principal);
        try std.testing.expectEqualStrings(expected.tenant.bytes, view.tenant);
        try std.testing.expectEqualDeep(expected.image, view.image);
        try std.testing.expectEqualDeep(expected.profile, view.profile);
        try std.testing.expectEqualDeep(expected.resources.items, view.resources);
        try std.testing.expectEqualSlices(u8, &expected.runtime_identity, &view.runtime_identity);
        try std.testing.expectEqual(expected.controller != null, view.has_controller);
        self.tasks[offset] += 1;
        if (self.reject_task) return error.UnsupportedExecutionBinding;
    }
};

fn namespaceAuditBytes(fixture: *FairSchedulingFixture) ![32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{
        "owner.lock",
        std.fmt.comptimePrint("identity.{d}", .{native.testing.state_format}),
        "state.sqlite",
        "state.sqlite-journal",
        "seal",
        "state.sqlite-wal",
        std.fmt.comptimePrint("creating.{d}", .{native.testing.state_format}),
    }) |name| {
        hash.update(name);
        const path = try std.fmt.allocPrint(fixture.frame, "{s}/{s}", .{ fixture.path, name });
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            fixture.io,
            path,
            fixture.a,
            .unlimited,
        ) catch |err| switch (err) {
            error.FileNotFound => {
                hash.update(&.{0});
                continue;
            },
            else => return err,
        };
        defer fixture.a.free(bytes);
        hash.update(&.{1});
        hash.update(bytes);
    }
    var result: [32]u8 = undefined;
    hash.final(&result);
    return result;
}

const SessionPublicationFailure = enum { allocation, storage };

fn sessionPublicationReady(
    fixture: *FairSchedulingFixture,
    session: *native.Session(FairTypes),
) ![16]u8 {
    const accepted = try fixture.service.submit(fixture.frame, "session-publication", 1);
    for (0..8) |_| {
        _ = try session.advance(fixture.frame);
        if (session.slots[0].worker.?.future != null) break;
    } else return error.SessionDidNotStart;
    try session.idleWait(.fromMilliseconds(5000));
    if (!session.slots[0].worker.?.finished()) return error.SessionDidNotFinish;
    try std.testing.expectEqual(1, FairCapture.acquisitions);
    return accepted.receipt.task;
}

fn sessionPublicationFail(
    fixture: *FairSchedulingFixture,
    session: *native.Session(FairTypes),
    failure: SessionPublicationFailure,
) !void {
    switch (failure) {
        .allocation => {
            var failing = std.testing.FailingAllocator.init(fixture.frame, .{ .fail_index = 0 });
            try std.testing.expectError(
                error.OutOfMemory,
                session.collect(failing.allocator(), false),
            );
            try std.testing.expect(failing.has_induced_failure);
        },
        .storage => {
            try fixture.namespace.store.database.exec("PRAGMA query_only=ON;");
            defer expectCleanup(fixture.namespace.store.database.exec("PRAGMA query_only=OFF;"));
            try std.testing.expectError(
                error.StorageUnavailable,
                session.collect(fixture.frame, false),
            );
        },
    }
}

fn sessionPublicationReopen(fixture: *FairSchedulingFixture) !void {
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.namespace.close();
    fixture.namespace_live = false;
    fixture.namespace = try native.Namespace.open(fixture.a, fixture.io, fixture.path);
    fixture.namespace_live = true;
    fixture.service = try native.tasks.Service(FairTypes).init(
        fixture.failing.allocator(),
        fixture.io,
        &fixture.namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        fixture.profile,
    );
    fixture.service_live = true;
}

test "round robin progresses peers and cancellation while one worker is held" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    try fixture.initialRound();
    try fixture.holdWorker();
    try fixture.queuePeers();
    try fixture.observePeers();
    try fixture.answerPeer();
    try fixture.finishWorker();
    try fixture.resumeRound();
    try fixture.recoverFenced();
}

test "public session task pages preserve scoped ownership and cursor progress" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const first = try fixture.service.submit(fixture.frame, "page-first", 1);
    const second = try fixture.service.submit(fixture.frame, "page-second", 2);
    const principal = fixture.service.profile.authority.principal;
    fixture.service.profile.authority.principal = "different-page-principal";
    _ = try fixture.service.submit(fixture.frame, "page-foreign", 3);
    try std.testing.expect(
        (try fixture.service.operationLookup(fixture.frame, "page-first")) == null,
    );
    fixture.service.profile.authority.principal = principal;
    try std.testing.expectError(
        error.InvalidParams,
        fixture.service.taskPage(fixture.frame, null, 0),
    );
    var cursor: ?native.testing.state.TaskId = null;
    var observed: [2]native.testing.state.TaskId = undefined;
    var count: usize = 0;
    for (0..4) |_| {
        var page = try fixture.service.taskPage(fixture.a, cursor, 1);
        defer page.deinit();
        try std.testing.expect(page.tasks.len <= 1);
        for (page.tasks) |id| {
            try std.testing.expect(count < observed.len);
            observed[count] = id;
            count += 1;
        }
        if (page.next) |next| {
            if (cursor) |previous| {
                try std.testing.expect(std.mem.order(u8, &previous, &next) == .lt);
            }
            cursor = next;
        } else break;
    } else return error.TaskPageDidNotTerminate;
    try std.testing.expectEqual(2, count);
    try std.testing.expect(std.mem.order(u8, &observed[0], &observed[1]) == .lt);
    for ([_]native.testing.state.TaskId{ first.receipt.task, second.receipt.task }) |expected| {
        try std.testing.expect(std.meta.eql(expected, observed[0]) or
            std.meta.eql(expected, observed[1]));
    }
    try std.testing.checkAllAllocationFailures(fixture.a, checkOwnedTaskPage, .{&fixture.service});
    try checkTaskPageWork(&fixture);
}

fn checkTaskPageWork(fixture: *FairSchedulingFixture) !void {
    for (0..64) |i| {
        _ = try fixture.service.submit(
            fixture.frame,
            try std.fmt.allocPrint(fixture.frame, "page-scale-{d}", .{i}),
            4,
        );
    }
    var trace: @import("native_test_support.zig").QueryWork = .{
        .prefix = "SELECT id FROM tasks ",
    };
    try trace.start(fixture.namespace.store.database);
    defer trace.stop();
    var page = try fixture.service.taskPage(fixture.a, @splat(255), 1);
    defer page.deinit();
    try std.testing.expectEqual(0, page.tasks.len);
    try std.testing.expect(page.next == null);
    try std.testing.expectEqual(1, trace.queries);
    try std.testing.expect(trace.steps <= 32);
}

fn checkOwnedTaskPage(a: std.mem.Allocator, service: *native.tasks.Service(FairTypes)) !void {
    var page = try service.taskPage(a, null, 3);
    defer page.deinit();
    try std.testing.expectEqual(2, page.tasks.len);
}

test "public session gates computed effects using durably admitted controls" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    fixture.service.dispatch_gate = .{ .selected = .{
        .context = &fixture.service,
        .permits = admissionReceiptGate,
    } };
    const accepted = try fixture.service.submit(fixture.frame, "gated-read", 1);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    _ = try fixture.service.submit(fixture.frame, "gate-pause", 4);
    for (0..8) |_| try std.testing.expect(try fixture.service.pump(fixture.frame) != .work);
    try std.testing.expectEqual(0, try fixture.namespace.store.capabilityAttempts(
        accepted.receipt.task,
        "fair.leaf.v1",
    ));
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.namespace.close();
    fixture.namespace_live = false;
    fixture.namespace = try native.Namespace.open(fixture.a, fixture.io, fixture.path);
    fixture.namespace_live = true;
    fixture.service = try native.tasks.Service(FairTypes).init(
        fixture.a,
        fixture.io,
        &fixture.namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        fixture.profile,
    );
    fixture.service_live = true;
    fixture.service.dispatch_gate = .{ .selected = .{
        .context = &fixture.service,
        .permits = admissionReceiptGate,
    } };
    var task = try fixture.service.task(fixture.frame, accepted.receipt.task);
    defer task.deinit();
    _ = try fixture.service.resumeTask(
        fixture.frame,
        "gated-read-resume",
        accepted.receipt.task,
        task.value.revision,
    );
    for (0..8) |_| try std.testing.expect(try fixture.service.pump(fixture.frame) != .work);
    _ = try fixture.service.submit(fixture.frame, "gate-resume", 4);
    for (0..8) |_| {
        const progress = try fixture.service.pump(fixture.frame);
        if (progress != .work) continue;
        try std.testing.expectEqual(accepted.receipt.task, progress.work.task);
        try fixture.service.acquire(
            fixture.frame,
            progress.work,
            try protean.contracts.encodeOwned(u32, fixture.frame, 99),
        );
        return;
    }
    return error.EligibleWorkDidNotResume;
}

fn admissionReceiptGate(
    context: *anyopaque,
    a: std.mem.Allocator,
    request: native.tasks.DispatchRequest,
) !bool {
    const service: *native.tasks.Service(FairTypes) = @ptrCast(@alignCast(context));
    try std.testing.expectEqual(.acquisition, request.kind);
    try std.testing.expectEqualStrings("fair.leaf.v1", request.capability);
    var pause = (try service.operationLookup(a, "gate-pause")) orelse return true;
    defer pause.deinit();
    var resume_receipt = (try service.operationLookup(a, "gate-resume")) orelse return false;
    defer resume_receipt.deinit();
    return true;
}

const FairSchedulingFixture = struct {
    a: std.mem.Allocator = std.testing.allocator,
    io: std.Io = std.testing.io,
    compiled: horos.source.Compiled = undefined,
    image: []u8 = undefined,
    admitted: *horos.data.program_image.Admitted = undefined,
    manifest: []u8 = undefined,
    assets: native.discovery.Assets = undefined,
    application: native.discovery.Application = undefined,
    leaf: native.registry.Declaration = undefined,
    handlers: native.Registry = undefined,
    grants: [3]native.registry.Grant = undefined,
    profile: native.tasks.Profile = undefined,
    launch: Launch = .{},
    temporary: std.testing.TmpDir = undefined,
    path_buffer: [4096]u8 = undefined,
    length: usize = undefined,
    path: []u8 = undefined,
    namespace: native.Namespace = undefined,
    namespace_live: bool = false,
    failing: std.testing.FailingAllocator = undefined,
    service: native.tasks.Service(FairTypes) = undefined,
    service_live: bool = false,
    arena: std.heap.ArenaAllocator = undefined,
    frame: std.mem.Allocator = undefined,
    first: native.tasks.Admission = undefined,
    second: native.tasks.Admission = undefined,
    second_turn: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    newcomer: native.tasks.Admission = undefined,
    still_queued: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    slow: native.tasks.Admission = undefined,
    held: native.tasks.Work = undefined,
    original_slow: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    client: native.client.Client(FairTypes) = undefined,
    slow_params: native.json.Value = undefined,
    queued: native.tasks.Admission = undefined,
    infinite: native.tasks.Admission = undefined,
    finite: native.tasks.Admission = undefined,
    question: native.tasks.Admission = undefined,
    inbox: native.tasks.Admission = undefined,
    cancelled: native.tasks.Admission = undefined,
    unchanged_slow: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    live: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    asked: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    active_question: protean.contracts.Decoded(native.testing.state.Question) = undefined,
    answered: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    raw: []u8 = undefined,
    finished: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    park_first: native.tasks.Admission = undefined,
    park_second: native.tasks.Admission = undefined,
    resumed_first: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    resumed_second: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    rollback: native.tasks.Admission = undefined,
    no_dispatch: native.tasks.Admission = undefined,
    recovered: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    compiled_ready: bool = false,
    image_ready: bool = false,
    admitted_ready: bool = false,
    manifest_ready: bool = false,
    application_ready: bool = false,
    handlers_ready: bool = false,
    temporary_ready: bool = false,
    path_ready: bool = false,
    arena_ready: bool = false,
    second_turn_ready: bool = false,
    still_queued_ready: bool = false,
    original_slow_ready: bool = false,
    unchanged_slow_ready: bool = false,
    live_ready: bool = false,
    asked_ready: bool = false,
    active_question_ready: bool = false,
    answered_ready: bool = false,
    finished_ready: bool = false,
    resumed_first_ready: bool = false,
    resumed_second_ready: bool = false,
    recovered_ready: bool = false,
    held_cleanup: bool = false,

    fn initAssets(self: *@This()) !void {
        try self.initAssetsWith(FairApplication);
    }

    fn initAssetsWith(self: *@This(), comptime Program: type) !void {
        FairCapture.preparations = 0;
        FairCapture.acquisitions = 0;
        FairCapture.gate = .{ .open = .init(true) };
        self.compiled = try protean.compile(
            self.a,
            protean.system(.{
                .InitialArgs = u32,
                .Result = u32,
                .Failure = void,
                .application = Program,
            }),
        );
        self.compiled_ready = true;
        self.image = try self.a.alloc(
            u8,
            try horos.data.program_image.encodedLength(self.compiled.image()),
        );
        self.image_ready = true;
        _ = try horos.data.program_image.encode(self.a, self.compiled.image(), self.image);
        self.admitted = try horos.data.program_image.Admitted.decode(self.a, self.image);
        self.admitted_ready = true;
        self.manifest = try ownerManifest(
            self.a,
            self.image,
            self.admitted.identity(),
            "fair-owner",
        );
        self.manifest_ready = true;
        self.assets = .{
            .image = self.image,
            .application = "fair-owner",
            .manifest = self.manifest,
        };
        self.application = .{
            .arena = .init(self.a),
            .metadata = .null,
            .manifest = .null,
            .manifest_id = "unit",
            .image = .of(self.image),
            .image_identity = self.admitted.identity(),
        };
        self.application_ready = true;
        self.application.manifest = (try native.json.parse(
            self.application.arena.allocator(),
            self.manifest,
            .{},
        )).value;
    }

    fn initHandlers(self: *@This()) !void {
        self.leaf = native.leaf(
            u32,
            u32,
            .{ .identity = "fair.leaf.v1", .resource_role = "local" },
            increment,
        );
        self.leaf.capture = .{
            .prepare = FairCapture.prepare,
            .acquire = FairCapture.acquire,
            .interpret = FairCapture.interpret,
            .dependencies = native.registry.opaqueProjection,
        };
        self.leaf.invoke = null;
        self.leaf.background = true;
        try self.initHandlersWith(self.leaf);
    }

    fn initHandlersWith(self: *@This(), first: native.Declaration) !void {
        self.handlers = try native.Registry.init(self.a, &.{
            first,
            native.question(
                u32,
                u32,
                .{
                    .identity = "fair.question.v1",
                    .resource_role = "user",
                    .answer_schema_id = "fair.answer.v1",
                },
                FairCapture.present,
            ),
            native.inbox.declaration(u32),
        });
        self.handlers_ready = true;
        self.grants = undefined;
        self.profile = .{ .id = "offline", .runtime_identity = @splat(
            42,
        ), .bytes = "fair-profile", .authority = .{
            .grants = &self.grants,
            .principal = "test",
            .tenant = "test",
        } };
        for (&self.grants, self.handlers.entries) |*grant, entry| grant.* = .{
            .identity = entry.declaration.identity,
            .resource_role = entry.declaration.resource_role,
            .resource_identity = try self.profile.resourceIdentity(
                self.a,
                self.application.image_identity,
            ),
        };
    }

    fn initOwner(self: *@This()) !void {
        self.temporary = std.testing.tmpDir(.{});
        self.temporary_ready = true;
        self.path_buffer = undefined;
        self.length = try self.temporary.dir.realPath(self.io, &self.path_buffer);
        self.path = try std.fmt.allocPrint(
            self.a,
            "{s}/state",
            .{self.path_buffer[0..self.length]},
        );
        self.path_ready = true;
        self.namespace = try native.Namespace.open(self.a, self.io, self.path);
        self.namespace_live = true;
        self.failing = std.testing.FailingAllocator.init(self.a, .{});
        try self.launch.roots(self.a, self.application.image, &self.profile);
        self.service = try native.tasks.Service(FairTypes).init(
            self.failing.allocator(),
            self.io,
            &self.namespace,
            self.assets,
            &self.application,
            self.handlers,
            self.profile,
        );
        self.service_live = true;
        self.arena = std.heap.ArenaAllocator.init(self.a);
        self.arena_ready = true;
        self.frame = self.arena.allocator();
    }

    fn initialRound(self: *@This()) !void {
        self.first = try self.service.submit(self.frame, "first-yielder", 0);
        self.second = try self.service.submit(self.frame, "second-yielder", 0);
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        for ([_][16]u8{ self.first.receipt.task, self.second.receipt.task }) |id| {
            var task = try self.service.task(self.frame, id);
            defer task.deinit();
            try std.testing.expectEqual(1, task.value.execution_revision);
        }
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        self.second_turn = try self.service.task(self.frame, self.second.receipt.task);
        self.second_turn_ready = true;
        try std.testing.expectEqual(1, self.second_turn.value.execution_revision);
        // Admission appends behind already queued continuations, even across a
        // round boundary. A stream of newcomers cannot postpone an older peer.
        self.newcomer = try self.service.submit(self.frame, "new-yielder", 0);
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        self.still_queued = try self.service.task(self.frame, self.newcomer.receipt.task);
        self.still_queued_ready = true;
        try std.testing.expectEqual(0, self.still_queued.value.execution_revision);
        _ = try self.service.requestCancel(
            self.frame,
            "cancel-first",
            self.first.receipt.task,
            "stop",
        );
        _ = try self.service.requestCancel(
            self.frame,
            "cancel-second",
            self.second.receipt.task,
            "stop",
        );
        _ = try self.service.requestCancel(
            self.frame,
            "cancel-new",
            self.newcomer.receipt.task,
            "stop",
        );
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        try std.testing.expect(try self.service.pump(self.frame) == .idle);
    }

    fn holdWorker(self: *@This()) !void {
        self.slow = try self.service.submit(self.frame, "slow", 1);
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        self.held = (try self.service.pump(self.frame)).work;
        self.original_slow = try self.service.task(self.frame, self.slow.receipt.task);
        self.original_slow_ready = true;
        // The held worker is released even when a later assertion fails.
        self.held_cleanup = true;
        self.client = .{ .service = &self.service };
        self.slow_params = native.json.object();
        try native.json.put(
            self.frame,
            &self.slow_params,
            "task_id",
            native.json.string(
                try self.frame.dupe(u8, &std.fmt.bytesToHex(self.slow.receipt.task, .lower)),
            ),
        );
        try std.testing.expectEqualStrings(
            "running",
            (try self.client.call(
                self.frame,
                .@"task.status",
                self.slow_params,
            )).object.get(
                "status",
            ).?.string,
        );
    }

    fn queuePeers(self: *@This()) !void {
        self.queued = try self.service.submit(self.frame, "queued-leaf", 1);
        {
            var task = try self.service.task(self.frame, self.queued.receipt.task);
            defer task.deinit();
            try std.testing.expectEqual(.queued, try self.service.status(self.frame, task.value));
        }
        self.infinite = try self.service.submit(self.frame, "yielding-forever", 0);
        self.finite = try self.service.submit(self.frame, "finite", 4);
        self.question = try self.service.submit(self.frame, "question", 2);
        self.inbox = try self.service.submit(self.frame, "inbox", 3);
        self.cancelled = try self.service.submit(self.frame, "cancelled", 4);
        _ = try self.service.message(self.frame, "slow-followup", self.slow.receipt.task, 11);
        _ = try self.service.message(self.frame, "inbox-message", self.inbox.receipt.task, 7);
        _ = try self.service.requestCancel(
            self.frame,
            "cancel",
            self.cancelled.receipt.task,
            "stop",
        );
        var concurrent: usize = 0;
        for (0..35) |_| switch (try self.service.pump(self.frame)) {
            .work => |work| {
                concurrent += 1;
                try std.testing.expectEqualSlices(u8, &self.queued.receipt.task, &work.task);
                const reply = try protean.contracts.encodeOwned(u32, self.frame, 98);
                try self.service.acquire(self.frame, work, reply);
            },
            else => {},
        };
        try std.testing.expectEqual(1, concurrent);
        try std.testing.expectEqual(2, FairCapture.preparations);
        try std.testing.expectEqual(
            1,
            try self.namespace.store.capabilityAttempts(self.queued.receipt.task, "fair.leaf.v1"),
        );
    }

    fn observePeers(self: *@This()) !void {
        self.unchanged_slow = try self.service.task(self.frame, self.slow.receipt.task);
        self.unchanged_slow_ready = true;
        try std.testing.expectEqualDeep(
            self.original_slow.value.checkpoint,
            self.unchanged_slow.value.checkpoint,
        );
        try std.testing.expectEqual(
            self.original_slow.value.execution_revision,
            self.unchanged_slow.value.execution_revision,
        );
        try std.testing.expect(
            self.unchanged_slow.value.revision > self.original_slow.value.revision,
        );
        try std.testing.expectEqualStrings(
            "running",
            (try self.client.call(
                self.frame,
                .@"task.status",
                self.slow_params,
            )).object.get(
                "status",
            ).?.string,
        );
        inline for (.{
            .{ self.finite.receipt.task, .completed },
            .{ self.inbox.receipt.task, .completed },
            .{ self.queued.receipt.task, .completed },
            .{ self.cancelled.receipt.task, .cancelled },
        }) |expected| {
            var task = try self.service.task(self.frame, expected[0]);
            defer task.deinit();
            try std.testing.expectEqual(expected[1], task.value.outcome_kind);
        }
        self.live = try self.service.task(self.frame, self.infinite.receipt.task);
        self.live_ready = true;
        try std.testing.expect(self.live.value.execution_revision > 1);
        self.asked = try self.service.task(self.frame, self.question.receipt.task);
        self.asked_ready = true;
        try std.testing.expectEqual(
            .waiting_input,
            try self.service.status(self.frame, self.asked.value),
        );
    }

    fn answerPeer(self: *@This()) !void {
        self.active_question = (try self.service.pendingQuestion(
            self.frame,
            self.question.receipt.task,
        )).?;
        self.active_question_ready = true;
        _ = try self.service.respond(
            self.frame,
            "answer",
            self.question.receipt.task,
            self.active_question.value.id,
            self.active_question.value.revision,
            self.active_question.value.request_digest,
            "fair.answer.v1",
            .{ .number_string = "73" },
        );
        for (0..8) |_| try std.testing.expect(try self.service.pump(self.frame) != .work);
        self.answered = try self.service.task(self.frame, self.question.receipt.task);
        self.answered_ready = true;
        try std.testing.expectEqual(.completed, self.answered.value.outcome_kind);
    }

    fn finishWorker(self: *@This()) !void {
        // Every callback dimension is checked before the current worker is touched.
        inline for (.{ "owner_epoch", "task", "occurrence", "attempt" }) |field| {
            var stale = self.held;
            @field(stale, field)[0] ^= 1;
            try std.testing.expectError(
                error.StaleOccurrence,
                self.service.acquire(self.frame, stale, &.{}),
            );
            const retained = self.service.attempts.first().?;
            try std.testing.expectEqualSlices(u8, &self.held.attempt, &retained.attempt);
        }
        _ = try self.service.requestCancel(
            self.frame,
            "cancel-infinite",
            self.infinite.receipt.task,
            "stop",
        );
        for (0..8) |_| try std.testing.expect(try self.service.pump(self.frame) != .work);
        self.raw = try protean.contracts.encodeOwned(u32, self.frame, 99);
        try self.service.acquire(self.frame, self.held, self.raw);
        try std.testing.expectError(
            error.StaleOccurrence,
            self.service.acquire(self.frame, self.held, self.raw),
        );
        for (0..8) |_| try std.testing.expect(try self.service.pump(self.frame) != .work);
        self.finished = try self.service.task(self.frame, self.slow.receipt.task);
        self.finished_ready = true;
        try std.testing.expectEqual(.completed, self.finished.value.outcome_kind);
        try std.testing.expectEqualStrings(
            "completed",
            (try self.client.call(
                self.frame,
                .@"task.status",
                self.slow_params,
            )).object.get(
                "status",
            ).?.string,
        );
        try std.testing.expectEqual(2, FairCapture.preparations);
        try std.testing.expectEqual(
            1,
            try self.namespace.store.capabilityAttempts(self.slow.receipt.task, "fair.leaf.v1"),
        );
        try std.testing.expect(try self.service.pump(self.frame) == .idle);
    }

    fn resumeRound(self: *@This()) !void {
        // Park across a partial round, then resume in the opposite order using the
        // same owner. Old scheduling position must not survive the empty queue.
        self.park_first = try self.service.submit(self.frame, "park-first", 0);
        self.park_second = try self.service.submit(self.frame, "park-second", 0);
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        try self.service.park(self.frame);
        inline for (.{
            .{ self.park_second.receipt.task, "resume-second" },
            .{ self.park_first.receipt.task, "resume-first" },
        }) |item| {
            var task = try self.service.task(self.frame, item[0]);
            defer task.deinit();
            _ = try self.service.resumeTask(self.frame, item[1], item[0], task.value.revision);
        }
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        self.resumed_first = try self.service.task(self.frame, self.park_first.receipt.task);
        self.resumed_first_ready = true;
        self.resumed_second = try self.service.task(self.frame, self.park_second.receipt.task);
        self.resumed_second_ready = true;
        try std.testing.expectEqual(1, self.resumed_first.value.execution_revision);
        try std.testing.expectEqual(1, self.resumed_second.value.execution_revision);
        _ = try self.service.requestCancel(
            self.frame,
            "cancel-park-first",
            self.park_first.receipt.task,
            "stop",
        );
        _ = try self.service.requestCancel(
            self.frame,
            "cancel-park-second",
            self.park_second.receipt.task,
            "stop",
        );
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        try std.testing.expect(try self.service.pump(self.frame) == .progressed);
        try std.testing.expect(try self.service.pump(self.frame) == .idle);
    }

    fn recoverFenced(self: *@This()) !void {
        // Stop writes only after both admissions. A quantum may publish to Kosmos,
        // but its failed store publication must fence every task and retain custody.
        self.rollback = try self.service.submit(self.frame, "rollback-quantum", 4);
        self.no_dispatch = try self.service.submit(self.frame, "fenced-leaf", 1);
        try self.namespace.store.database.exec("PRAGMA query_only=ON;");
        try std.testing.expectError(error.StorageUnavailable, self.service.pump(self.frame));
        try std.testing.expect(self.namespace.store.fenced);
        try std.testing.expect(self.service.residents.active != null);
        try std.testing.expectError(error.StorageUnavailable, self.service.pump(self.frame));
        try std.testing.expectEqual(2, FairCapture.preparations);
        try self.namespace.store.database.exec("PRAGMA query_only=OFF;");
        // Closing the fenced owner transfers its last receipt with no allocation.
        self.failing.fail_index = self.failing.alloc_index;
        self.failing.resize_fail_index = self.failing.resize_index;
        try self.service.close(self.frame);
        self.service_live = false;
        self.failing.fail_index = std.math.maxInt(usize);
        self.failing.resize_fail_index = std.math.maxInt(usize);
        try self.namespace.close();
        self.namespace_live = false;
        self.namespace = try native.Namespace.open(self.a, self.io, self.path);
        self.namespace_live = true;
        self.service = try native.tasks.Service(FairTypes).init(
            self.failing.allocator(),
            self.io,
            &self.namespace,
            self.assets,
            &self.application,
            self.handlers,
            self.profile,
        );
        self.service_live = true;
        self.recovered = try self.service.task(self.frame, self.rollback.receipt.task);
        self.recovered_ready = true;
        try std.testing.expectEqual(0, self.recovered.value.execution_revision);
        try std.testing.expectEqual(.progressed, self.recovered.value.outcome_kind);
        try std.testing.expectEqual(
            0,
            try self.namespace.store.capabilityAttempts(
                self.no_dispatch.receipt.task,
                "fair.leaf.v1",
            ),
        );
        try std.testing.expect(try self.service.pump(self.frame) == .idle);
    }
    fn deinit(self: *@This()) void {
        self.failing.fail_index = std.math.maxInt(usize);
        self.failing.resize_fail_index = std.math.maxInt(usize);
        if (self.recovered_ready) self.recovered.deinit();
        if (self.resumed_second_ready) self.resumed_second.deinit();
        if (self.resumed_first_ready) self.resumed_first.deinit();
        if (self.finished_ready) self.finished.deinit();
        if (self.answered_ready) self.answered.deinit();
        if (self.active_question_ready) self.active_question.deinit();
        if (self.asked_ready) self.asked.deinit();
        if (self.live_ready) self.live.deinit();
        if (self.unchanged_slow_ready) self.unchanged_slow.deinit();
        if (self.held_cleanup and self.service_live) {
            for (0..self.service.attempts.count_max) |_| {
                const work = self.service.attempts.first() orelse break;
                expectCleanup(self.service.notSent(self.frame, work));
            }
        }
        if (self.original_slow_ready) self.original_slow.deinit();
        if (self.still_queued_ready) self.still_queued.deinit();
        if (self.second_turn_ready) self.second_turn.deinit();
        if (self.arena_ready) self.arena.deinit();
        if (self.service_live) expectCleanup(self.service.close(self.a));
        self.launch.close();
        if (self.namespace_live) expectCleanup(self.namespace.close());
        if (self.path_ready) self.a.free(self.path);
        if (self.temporary_ready) self.temporary.cleanup();
        if (self.handlers_ready) self.handlers.deinit();
        if (self.application_ready) self.application.deinit();
        if (self.manifest_ready) self.a.free(self.manifest);
        if (self.admitted_ready) self.admitted.deinit();
        if (self.image_ready) self.a.free(self.image);
        if (self.compiled_ready) self.compiled.deinit();
    }
};

pub const LookupFixture = struct {
    const C = protean.contracts;
    const State = native.testing.state;
    const Kind = enum { capture, not_sent, inconclusive, unavailable, rejected };
    const Body = struct { binding: [32]u8, kind: Kind, raw: C.Bytes(null) };
    const Evidence = struct { body: Body, signature: [32]u8 };
    hold: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(u32) = .init(0),
    kind: Kind = .capture,

    fn binding(a: std.mem.Allocator, input: native.registry.RecoveryInput) ![32]u8 {
        const Bound = struct {
            task: [16]u8,
            occurrence: [32]u8,
            attempt: [32]u8,
            request_identity: [32]u8,
            request: State.Reference,
            prepared: ?State.Reference,
            profile: State.Reference,
            resources: C.Vector(State.Reference, null),
            capability: C.Text(128),
            inference: bool,
        };
        const bytes = try C.encodeOwned(Bound, a, .{
            .task = input.task,
            .occurrence = input.occurrence,
            .attempt = input.attempt,
            .request_identity = input.request_identity,
            .request = input.request,
            .prepared = input.prepared,
            .profile = input.profile,
            .resources = .{ .items = input.resources },
            .capability = .{ .bytes = input.capability },
            .inference = input.inference,
        });
        defer a.free(bytes);
        var result: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
        return result;
    }
    fn sign(a: std.mem.Allocator, body: Body) ![32]u8 {
        const bytes = try C.encodeOwned(Body, a, body);
        defer a.free(bytes);
        var mac: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(
            &mac,
            bytes,
            "private synthetic receipt authority",
        );
        return mac;
    }
    pub fn receipt(a: std.mem.Allocator, input: native.registry.RecoveryInput, kind: Kind) ![]u8 {
        return receiptValue(a, input, kind, 99);
    }
    fn receiptValue(
        a: std.mem.Allocator,
        input: native.registry.RecoveryInput,
        kind: Kind,
        value: u32,
    ) ![]u8 {
        const raw = try C.encodeOwned(u32, a, value);
        defer a.free(raw);
        const body: Body = .{
            .binding = try binding(a, input),
            .kind = kind,
            .raw = .{ .bytes = raw },
        };
        return C.encodeOwned(Evidence, a, .{ .body = body, .signature = try sign(a, body) });
    }
    fn lookup(
        ctx: native.Context,
        input: native.registry.RecoveryInput,
        _: []const u8,
        _: ?[]const u8,
    ) ![]u8 {
        const self: *LookupFixture = @ptrCast(@alignCast(ctx.environment.?));
        _ = self.calls.fetchAdd(1, .acq_rel);
        self.started.store(true, .release);
        while (self.hold.load(.acquire)) {
            try ctx.checkCancellation();
            try ctx.io.sleep(.fromMilliseconds(1), .awake);
        }
        return receipt(ctx.allocator, input, self.kind);
    }
    const verification_failures = [_]anyerror{
        error.StorageUnavailable,
        error.CorruptState,
        error.Busy,
        error.InvalidState,
        error.OutOfMemory,
        error.Capacity,
        error.VerifierReadFailed,
    };

    pub fn verify(
        ctx: native.registry.ProjectionContext,
        input: native.registry.RecoveryInput,
        bytes: []const u8,
    ) !native.registry.RecoveryFinding {
        // Inject failures after the owner admitted the original bindings. The
        // final case deliberately has no special meaning to the task owner.
        for (verification_failures) |failure| if (std.mem.eql(
            u8,
            bytes,
            @errorName(failure),
        )) return failure;
        var decoded = C.decodeOwned(Evidence, ctx.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory, error.Capacity => return err,
            else => return .rejected,
        };
        defer decoded.deinit();
        if (!std.meta.eql(
            decoded.value.signature,
            try sign(ctx.allocator, decoded.value.body),
        ) or !std.meta.eql(
            decoded.value.body.binding,
            try binding(ctx.allocator, input),
        )) return .rejected;
        return switch (decoded.value.body.kind) {
            .capture => .{ .capture = try ctx.allocator.dupe(u8, decoded.value.body.raw.bytes) },
            .not_sent => .not_sent,
            .inconclusive => .inconclusive,
            .unavailable => .unavailable,
            .rejected => .rejected,
        };
    }
    fn forbidden(_: native.Context, _: []const u8) !native.registry.Acquisition {
        return error.OriginalEffectMustNotRun;
    }
    pub fn interpret(
        ctx: native.registry.ProjectionContext,
        _: []const u8,
        _: []const u8,
        raw: []const u8,
    ) !native.registry.CaptureVerdict {
        var value = try C.decodeOwned(u32, ctx.allocator, raw);
        defer value.deinit();
        if (value.value != 99) return .refused;
        return .{ .accepted = .{ .reply = try ctx.allocator.dupe(u8, raw), .output_tokens = 7 } };
    }
};

fn lookupUnknown(
    service: *native.tasks.Service(FairTypes),
    a: std.mem.Allocator,
    id: []const u8,
) !native.tasks.Work {
    _ = try service.submit(a, id, 1);
    for (0..20) |_| {
        const step = try service.pump(a);
        if (step == .work) {
            // Return only stable IDs; the service owns and releases all bytes.
            var work = step.work;
            try service.unknown(a, work);
            work.request = &.{};
            work.prepared = null;
            work.profile = &.{};
            return work;
        }
    }
    return error.MissingWork;
}

fn awaitLookup(io: std.Io, worker: *native.testing.Worker) !void {
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 5000;
    while (!worker.finished()) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.TestTimeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try worker.join();
}

test "retained captures and recovery remain readable under a different current image" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const frame = arena.allocator();
    const Successor = struct {
        pub fn emit(c: protean.Context) !horos.source.Module {
            const b = c.builder;
            const number = try b.scalar(u32);
            const entry = try b.declare(&.{number}, number, &.{}, &.{});
            try b.define(entry, try b.pure(try b.reference(b.parameter(entry, 0))));
            return b.module(entry, try b.scalar(void));
        }
    };
    var compiled = try protean.compile(
        a,
        protean.system(.{
            .InitialArgs = u32,
            .Result = u32,
            .Failure = void,
            .application = FairApplication,
        }),
    );
    defer compiled.deinit();
    var successor = try protean.compile(
        a,
        protean.system(.{
            .InitialArgs = u32,
            .Result = u32,
            .Failure = void,
            .application = Successor,
        }),
    );
    defer successor.deinit();
    const old_image = try frame.alloc(
        u8,
        try horos.data.program_image.encodedLength(compiled.image()),
    );
    _ = try horos.data.program_image.encode(a, compiled.image(), old_image);
    const new_image = try frame.alloc(
        u8,
        try horos.data.program_image.encodedLength(successor.image()),
    );
    _ = try horos.data.program_image.encode(a, successor.image(), new_image);
    for ([_]RetainedCaptureCase{ .captured, .pure_reply, .verified_capture }) |scenario|
        try retainedCaptureScenario(a, io, frame, old_image, new_image, scenario);
}

const RetainedCaptureRecovery = struct {
    fn rederive(
        ctx: native.registry.RederivationContext,
        _: native.registry.RecoveryInput,
        payload: []const u8,
        _: ?[]const u8,
    ) !native.registry.RederivationFinding {
        var input = try protean.contracts.decodeOwned(u32, ctx.allocator, payload);
        defer input.deinit();
        return .{
            .result = try protean.contracts.encodeOwned(u32, ctx.allocator, input.value + 1),
        };
    }
};

const RetainedCaptureCase = enum { captured, pure_reply, verified_capture };
const RetainedCaptureObservation = struct {
    task_id: [16]u8 = undefined,
    params: native.json.Value = native.json.object(),
    original_status: []const u8 = undefined,
    original_result: []const u8 = undefined,
};

fn retainedPrepare(ctx: native.registry.ProjectionContext, payload: []const u8) ![]u8 {
    const Prepared = struct {
        cut: native.registry.ConsumerCut,
        payload: contracts.Bytes(null),
    };
    return contracts.encodeOwned(Prepared, ctx.allocator, .{
        .cut = ctx.consumer_cut orelse return error.MissingConsumerCut,
        .payload = .{ .bytes = payload },
    });
}

fn retainedCaptureHandlers(a: std.mem.Allocator, scenario: RetainedCaptureCase) !native.Registry {
    var leaf = native.leaf(
        u32,
        u32,
        .{ .identity = "fair.leaf.v1", .resource_role = "local" },
        increment,
    );
    if (scenario == .pure_reply) {
        leaf.recovery = .{
            .identity = "pure-increment.recovery.v1",
            .version = 1,
            .rederive = RetainedCaptureRecovery.rederive,
        };
    } else {
        leaf.capture = .{
            .prepare = if (scenario == .verified_capture)
                retainedPrepare
            else
                FairCapture.prepare,
            .acquire = FairCapture.acquire,
            .interpret = FairCapture.interpret,
            .dependencies = native.registry.opaqueProjection,
        };
        leaf.invoke = null;
        leaf.background = true;
        if (scenario == .verified_capture) leaf.recovery = .{
            .identity = "signed-fixture-receipt.v1",
            .version = 1,
            .lookup = .{ .acquire = LookupFixture.lookup, .verify = LookupFixture.verify },
        };
    }
    return native.Registry.init(a, &.{
        leaf,
        native.question(
            u32,
            u32,
            .{
                .identity = "fair.question.v1",
                .resource_role = "user",
                .answer_schema_id = "fair.answer.v1",
            },
            FairCapture.present,
        ),
        native.inbox.declaration(u32),
    });
}

fn retainedCaptureScenario(
    a: std.mem.Allocator,
    io: std.Io,
    frame: std.mem.Allocator,
    old_image: []const u8,
    new_image: []const u8,
    scenario: RetainedCaptureCase,
) !void {
    var handlers = try retainedCaptureHandlers(a, scenario);
    defer handlers.deinit();
    var grants: [3]native.registry.Grant = undefined;
    const profile: native.tasks.Profile = .{ .id = "retained", .runtime_identity = @splat(
        42,
    ), .bytes = "retained-profile", .authority = .{
        .grants = &grants,
        .principal = "test",
        .tenant = "test",
    } };
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(frame, "{s}/retained", .{buffer[0..length]});
    var observed: RetainedCaptureObservation = .{};
    for ([_][]const u8{ old_image, new_image }, 0..) |image, generation| {
        try retainedCaptureGeneration(
            a,
            io,
            frame,
            handlers,
            profile,
            path,
            image,
            generation,
            scenario,
            &grants,
            &observed,
        );
    }
}

fn retainedCaptureGeneration(
    a: std.mem.Allocator,
    io: std.Io,
    frame: std.mem.Allocator,
    handlers: native.Registry,
    profile: native.tasks.Profile,
    path: []const u8,
    image: []const u8,
    generation: usize,
    scenario: RetainedCaptureCase,
    grants: *[3]native.registry.Grant,
    observed: *RetainedCaptureObservation,
) !void {
    const admitted = try horos.data.program_image.Admitted.decode(a, image);
    defer admitted.deinit();
    const manifest = try ownerManifest(frame, image, admitted.identity(), "retained-owner");
    const assets: native.discovery.Assets = .{
        .image = image,
        .application = "retained-owner",
        .manifest = manifest,
    };
    var application: native.discovery.Application = .{
        .arena = .init(a),
        .metadata = .null,
        .manifest = .null,
        .manifest_id = "unit",
        .image = .of(image),
        .image_identity = admitted.identity(),
    };
    defer application.deinit();
    application.manifest = (try native.json.parse(
        application.arena.allocator(),
        manifest,
        .{},
    )).value;
    for (grants, handlers.entries) |*grant, entry| grant.* = .{
        .identity = entry.declaration.identity,
        .resource_role = entry.declaration.resource_role,
        .resource_identity = try profile.resourceIdentity(
            frame,
            application.image_identity,
        ),
    };
    var namespace = try native.Namespace.open(a, io, path);
    defer expectCleanup(namespace.close());
    var service = try native.tasks.Service(FairTypes).init(
        a,
        io,
        &namespace,
        assets,
        &application,
        handlers,
        profile,
    );
    defer expectCleanup(service.close(frame));
    var client: native.client.Client(FairTypes) = .{ .service = &service };
    if (generation == 0) {
        try produceRetainedCapture(a, io, frame, &service, &client, scenario, observed);
    } else {
        try checkRetainedCapture(frame, &service, &client, &namespace, observed);
    }
}

fn produceRetainedCapture(
    a: std.mem.Allocator,
    io: std.Io,
    frame: std.mem.Allocator,
    service: *native.tasks.Service(FairTypes),
    client: *native.client.Client(FairTypes),
    scenario: RetainedCaptureCase,
    observed: *RetainedCaptureObservation,
) !void {
    observed.task_id = (try service.submit(frame, "original", 1)).receipt.task;
    try std.testing.expect(try service.pump(frame) == .progressed);
    const work = (try service.pump(frame)).work;
    if (scenario == .captured) {
        try service.acquire(frame, work, try protean.contracts.encodeOwned(u32, frame, 99));
    } else {
        try recoverRetainedCapture(
            a,
            io,
            frame,
            service,
            scenario,
            observed.task_id,
            work,
        );
    }
    for (0..8) |_| try std.testing.expect(try service.pump(frame) != .work);
    var completed = try service.task(frame, observed.task_id);
    defer completed.deinit();
    try std.testing.expect(completed.value.outcome_kind == .completed);
    try native.json.put(
        frame,
        &observed.params,
        "task_id",
        native.json.string(try frame.dupe(u8, &std.fmt.bytesToHex(observed.task_id, .lower))),
    );
    observed.original_status = try native.json.canonical(
        frame,
        try client.call(frame, .@"task.status", observed.params),
    );
    observed.original_result = try native.json.canonical(
        frame,
        try client.call(frame, .@"task.result", observed.params),
    );
}

fn recoverRetainedCapture(
    a: std.mem.Allocator,
    io: std.Io,
    frame: std.mem.Allocator,
    service: *native.tasks.Service(FairTypes),
    scenario: RetainedCaptureCase,
    task_id: [16]u8,
    work: native.tasks.Work,
) !void {
    try service.unknown(frame, work);
    var unknown = try service.task(frame, task_id);
    defer unknown.deinit();
    _ = try service.reconcile(
        frame,
        "recover",
        task_id,
        unknown.value.revision,
        work.occurrence,
        work.attempt,
        if (scenario == .pure_reply) .rederive else .lookup,
    );
    if (scenario == .pure_reply) try finishRecoveryWorker(a, io, frame, service);
    if (scenario == .verified_capture) try finishRetainedCapture(frame, service);
}

fn finishRecoveryWorker(
    a: std.mem.Allocator,
    io: std.Io,
    frame: std.mem.Allocator,
    service: *native.tasks.Service(FairTypes),
) !void {
    const computation = (try service.pump(frame)).work;
    const worker = try native.testing.Worker.init(a, io);
    defer expectCleanup(worker.deinit(a));
    try worker.start(computation, service, null);
    try awaitLookup(io, worker);
    defer expectCleanup(worker.release());
    try service.completeWork(frame, computation, worker.result.?);
}

fn finishRetainedCapture(
    frame: std.mem.Allocator,
    service: *native.tasks.Service(FairTypes),
) !void {
    const lookup = (try service.pump(frame)).work;
    var record = try protean.contracts.decodeOwned(
        native.testing.state.Reconciliation,
        frame,
        lookup.recovery.?.body,
    );
    defer record.deinit();
    var request = try protocol.decode(protocol.Request, frame, lookup.request);
    defer request.deinit();
    try service.acquire(
        frame,
        lookup,
        try LookupFixture.receipt(
            frame,
            native.registry.RecoveryInput.fromReconciliation(
                record.value,
                request.value.request_identity,
                false,
            ),
            .capture,
        ),
    );
}

fn checkRetainedCapture(
    frame: std.mem.Allocator,
    service: *native.tasks.Service(FairTypes),
    client: *native.client.Client(FairTypes),
    namespace: *native.Namespace,
    observed: *const RetainedCaptureObservation,
) !void {
    try std.testing.expectEqualStrings(
        observed.original_status,
        try native.json.canonical(
            frame,
            try client.call(frame, .@"task.status", observed.params),
        ),
    );
    try std.testing.expectEqualStrings(
        observed.original_result,
        try native.json.canonical(
            frame,
            try client.call(frame, .@"task.result", observed.params),
        ),
    );
    var retained = try service.task(frame, observed.task_id);
    defer retained.deinit();
    try std.testing.expectError(
        error.IncompatibleProfile,
        service.resumeTask(
            frame,
            "incompatible-resume",
            observed.task_id,
            retained.value.revision,
        ),
    );
    try std.testing.expect(!namespace.store.fenced);
}
test "pure recovery without a capture adapter settles the original typed binding after restart" {
    try pureRecovery(.valid);
}

test "pure recovery preserves unresolved derivations and resource or custody failures" {
    for ([_]PureRecoveryCase{
        .rejected,
        .malformed,
        .unsupported,
        .unavailable,
        .inconclusive,
        .cancelled,
        .capacity,
        .allocation,
        .corrupt,
        .storage,
        .busy,
        .invalid_state,
        .unexpected,
    }) |scenario| try pureRecovery(scenario);
}

test "pure recovery work preserves peer progress cancellation and interrupted admission" {
    for ([_]PureRecoveryCase{
        .held,
        .held_cancel,
        .prior_cancel,
        .pending_cancel,
        .pending_cancel_failure,
        .interrupted,
    }) |scenario| try pureRecovery(scenario);
}

test "pure recovery stays queued when a peer service opens" {
    try openPureRecoveryPeer(.queued);
}

test "pure recovery keeps running when a peer service opens" {
    try openPureRecoveryPeer(.running);
}

test "pure recovery signals a running worker after peer cancellation" {
    try cancelPureRecovery(.peer, .signal);
}

test "pure recovery discards a valid result after owner cancellation" {
    try cancelPureRecovery(.owner, .late_result);
}

test "pure recovery discards a valid result after peer cancellation" {
    try cancelPureRecovery(.peer, .late_result);
}

test "pure recovery accepts queued cancellation from a different launch" {
    try cancelQueuedRecovery(true);
}

test "pure recovery accepts running cancellation from a different launch" {
    try cancelPureRecovery(.other_launch, .late_result);
}

fn cancelQueuedRecovery(other_launch: bool) !void {
    var fixture: PureRecoveryFixture = .{ .scenario = .pending_cancel };
    defer fixture.deinit();
    try fixture.prepare();
    var peer = try fixture.openService(other_launch);
    defer expectCleanup(peer.close(fixture.frame));
    try fixture.admit();
    _ = try peer.requestCancel(
        fixture.frame,
        "peer-before-worker",
        fixture.original.task,
        "interrupt recovery",
    );
    try fixture.expectInterrupted();
}

fn openPureRecoveryPeer(stage: enum { queued, running }) !void {
    var fixture: PureRecoveryFixture = .{ .scenario = .held };
    defer fixture.deinit();
    try fixture.prepare();
    try fixture.admit();
    if (stage == .running) try fixture.startHeldWorker();
    var peer = try fixture.openService(false);
    defer expectCleanup(peer.close(fixture.frame));
    var observed = try peer.reconciliation(
        fixture.frame,
        fixture.original.task,
        fixture.admitted.receipt.reconciliation.?,
    );
    defer observed.deinit();
    if (stage == .queued) {
        try std.testing.expectEqual(0, PureRecoveryFixture.Pure.derivations.load(.acquire));
        try std.testing.expectEqual(.pending, std.meta.activeTag(observed.value.outcome));
        try fixture.startHeldWorker();
    }
    PureRecoveryFixture.Pure.hold.store(false, .release);
    try fixture.joinWorker();
    const settled = fixture.settle();
    if (stage == .running)
        try std.testing.expectEqual(.pending, std.meta.activeTag(observed.value.outcome));
    try std.testing.expectEqual(.none, observed.value.provenance);
    try std.testing.expect(!try settled);
    try std.testing.expectEqual(1, PureRecoveryFixture.Pure.derivations.load(.acquire));
    try fixture.success();
}

fn cancelPureRecovery(
    issuer: enum { owner, peer, other_launch },
    completion: enum { signal, late_result },
) !void {
    var fixture: PureRecoveryFixture = .{ .scenario = .held_cancel };
    defer fixture.deinit();
    try fixture.prepare();
    var signaled = false;
    {
        var peer: ?native.tasks.Service(FairTypes) = if (issuer != .owner)
            try fixture.openService(issuer == .other_launch)
        else
            null;
        defer if (peer) |*other| expectCleanup(other.close(fixture.frame));
        try fixture.admit();
        try fixture.startHeldWorker();
        const service = if (peer) |*other| other else &fixture.service;
        _ = try service.requestCancel(
            fixture.frame,
            "cancel-rederivation",
            fixture.original.task,
            "stop new computation",
        );
        if (completion == .signal) signaled = try fixture.service.shouldCancelWork(fixture.work);
        if (signaled) {
            fixture.worker.cancel();
        } else PureRecoveryFixture.Pure.hold.store(false, .release);
        try fixture.joinWorker();
    }
    const raw = fixture.worker.result.?;
    const settled = fixture.settle();
    if (completion == .signal) {
        try std.testing.expect(signaled);
        try std.testing.expect(raw == .rederived and raw.rederived == .unavailable);
    } else {
        try std.testing.expect(raw == .rederived and raw.rederived == .result);
        try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0 }, raw.rederived.result);
    }
    try std.testing.expect(try settled);
    try std.testing.expectEqual(1, PureRecoveryFixture.Pure.derivations.load(.acquire));
}

const PureRecoveryCase = enum {
    valid,
    rejected,
    malformed,
    unsupported,
    unavailable,
    inconclusive,
    cancelled,
    capacity,
    allocation,
    corrupt,
    storage,
    busy,
    invalid_state,
    unexpected,
    held,
    held_cancel,
    prior_cancel,
    pending_cancel,
    pending_cancel_failure,
    interrupted,
};

fn pureRecovery(scenario: PureRecoveryCase) !void {
    var fixture: PureRecoveryFixture = .{ .scenario = scenario };
    defer fixture.deinit();
    errdefer std.debug.print("pure recovery scenario: {s}\n", .{@tagName(scenario)});
    try fixture.prepare();
    try fixture.admit();
    if (scenario == .pending_cancel or scenario == .pending_cancel_failure or
        scenario == .interrupted)
    {
        try fixture.pendingInterruption();
        return;
    }
    try fixture.startWorker();
    try fixture.heldPeerProgress();
    if (try fixture.failureSettlement()) return;
    if (try fixture.settle()) return;
    try fixture.success();
}

const PureRecoveryFixture = struct {
    scenario: PureRecoveryCase,
    a: std.mem.Allocator = std.testing.allocator,
    io: std.Io = std.testing.io,
    arena: std.heap.ArenaAllocator = undefined,
    frame: std.mem.Allocator = undefined,
    image: []u8 = undefined,
    admitted_image: *horos.data.program_image.Admitted = undefined,
    manifest: []u8 = undefined,
    assets: native.discovery.Assets = undefined,
    application: native.discovery.Application = undefined,
    handlers: native.Registry = undefined,
    grants: [3]native.registry.Grant = undefined,
    profile: native.tasks.Profile = undefined,
    temporary: std.testing.TmpDir = undefined,
    buffer: [4096]u8 = undefined,
    length: usize = undefined,
    path: []u8 = undefined,
    namespace: native.Namespace = undefined,
    service: native.tasks.Service(FairTypes) = undefined,
    original: native.tasks.Work = undefined,
    unknown: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    expected_revision: u64 = undefined,
    original_attempt: []const u8 = undefined,
    admitted: native.tasks.Admission = undefined,
    before: @FieldType(@FieldType(native.Namespace, "store"), "head") = undefined,
    work: native.tasks.Work = undefined,
    worker: *native.testing.Worker = undefined,
    recovery: protean.contracts.Decoded(native.testing.state.Reconciliation) = undefined,
    worker_started: bool = false,
    worker_releasable: bool = false,
    arena_live: bool = false,
    admitted_image_live: bool = false,
    application_live: bool = false,
    handlers_live: bool = false,
    temporary_live: bool = false,
    namespace_live: bool = false,
    service_live: bool = false,
    unknown_live: bool = false,
    worker_live: bool = false,
    recovery_live: bool = false,

    const Pure = struct {
        fn invoke(_: native.Context, _: u32) !u32 {
            return error.OriginalInvocationForbidden;
        }
        var derivations: std.atomic.Value(u32) = .init(0);
        var hold: std.atomic.Value(bool) = .init(false);
        fn rederive(
            ctx: native.registry.RederivationContext,
            _: native.registry.RecoveryInput,
            payload: []const u8,
            prepared: ?[]const u8,
        ) !native.registry.RederivationFinding {
            _ = derivations.fetchAdd(1, .acq_rel);
            try std.testing.expect(prepared == null);
            const selected = std.meta.stringToEnum(
                PureRecoveryCase,
                ctx.profile,
            ) orelse return error.InvalidProfile;
            while (hold.load(.acquire)) {
                try ctx.checkCancellation();
                std.atomic.spinLoopHint();
            }
            switch (selected) {
                .valid,
                .held,
                .held_cancel,
                .prior_cancel,
                .pending_cancel,
                .pending_cancel_failure,
                .interrupted,
                => {},
                .rejected => return .rejected,
                .malformed => return .{ .result = try ctx.allocator.dupe(u8, &.{0}) },
                .unsupported => return .unsupported,
                .unavailable => return .unavailable,
                .inconclusive => return .inconclusive,
                .cancelled => return error.Canceled,
                .capacity => return error.Capacity,
                .allocation => return error.OutOfMemory,
                .corrupt => return error.CorruptState,
                .storage => return error.StorageUnavailable,
                .busy => return error.Busy,
                .invalid_state => return error.InvalidState,
                .unexpected => return error.InjectedRederivationFailure,
            }
            var input = try protean.contracts.decodeOwned(u32, ctx.allocator, payload);
            defer input.deinit();
            return .{
                .result = try protean.contracts.encodeOwned(u32, ctx.allocator, input.value + 1),
            };
        }
    };

    fn initImage(self: *PureRecoveryFixture) !void {
        self.arena = std.heap.ArenaAllocator.init(self.a);
        self.arena_live = true;
        self.frame = self.arena.allocator();
        var compiled = try protean.compile(
            self.a,
            protean.system(.{
                .InitialArgs = u32,
                .Result = u32,
                .Failure = void,
                .application = FairApplication,
            }),
        );
        defer compiled.deinit();
        self.image = try self.frame.alloc(
            u8,
            try horos.data.program_image.encodedLength(compiled.image()),
        );
        _ = try horos.data.program_image.encode(self.a, compiled.image(), self.image);
        self.admitted_image = try horos.data.program_image.Admitted.decode(self.a, self.image);
        self.admitted_image_live = true;
        self.manifest = try ownerManifest(
            self.frame,
            self.image,
            self.admitted_image.identity(),
            "pure-recovery-owner",
        );
        self.assets = .{
            .image = self.image,
            .application = "pure-recovery-owner",
            .manifest = self.manifest,
        };
    }

    fn initApplication(self: *PureRecoveryFixture) !void {
        self.application = .{
            .arena = .init(self.a),
            .metadata = .null,
            .manifest = .null,
            .manifest_id = "unit",
            .image = .of(self.image),
            .image_identity = self.admitted_image.identity(),
        };
        self.application_live = true;
        self.application.manifest = (try native.json.parse(
            self.application.arena.allocator(),
            self.manifest,
            .{},
        )).value;
    }

    fn initHandlers(self: *PureRecoveryFixture) !void {
        Pure.derivations.store(0, .release);
        Pure.hold.store(self.scenario == .held or self.scenario == .held_cancel, .release);
        var leaf = native.leaf(
            u32,
            u32,
            .{ .identity = "fair.leaf.v1", .resource_role = "local" },
            Pure.invoke,
        );
        leaf.recovery = .{
            .identity = "pure-increment.recovery.v1",
            .version = 1,
            .rederive = Pure.rederive,
        };
        self.handlers = try native.Registry.init(self.a, &.{
            leaf,
            native.question(
                u32,
                u32,
                .{
                    .identity = "fair.question.v1",
                    .resource_role = "user",
                    .answer_schema_id = "fair.answer.v1",
                },
                FairCapture.present,
            ),
            native.inbox.declaration(u32),
        });
        self.handlers_live = true;
    }

    fn initProfile(self: *PureRecoveryFixture) !void {
        self.grants = undefined;
        self.profile = .{
            .id = "pure",
            .runtime_identity = @splat(42),
            .bytes = @tagName(self.scenario),
            .authority = .{ .grants = &self.grants, .principal = "test", .tenant = "test" },
        };
        for (&self.grants, self.handlers.entries) |*grant, entry| grant.* = .{
            .identity = entry.declaration.identity,
            .resource_role = entry.declaration.resource_role,
            .resource_identity = try self.profile.resourceIdentity(
                self.frame,
                self.application.image_identity,
            ),
        };
    }

    fn prepare(self: *PureRecoveryFixture) !void {
        try self.initImage();
        try self.initApplication();
        try self.initHandlers();
        try self.initProfile();
        self.temporary = std.testing.tmpDir(.{});
        self.temporary_live = true;
        self.buffer = undefined;
        self.length = try self.temporary.dir.realPath(self.io, &self.buffer);
        self.path = try std.fmt.allocPrint(self.frame, "{s}/pure", .{self.buffer[0..self.length]});
        try self.openOwner();
        self.original = try lookupUnknown(&self.service, self.frame, "pure-original");
        try self.closeOwner();
        try self.openOwner();
    }

    fn admit(self: *PureRecoveryFixture) !void {
        self.unknown = try self.service.task(self.frame, self.original.task);
        self.unknown_live = true;
        self.expected_revision = self.unknown.value.revision;
        if (self.scenario == .prior_cancel) {
            self.expected_revision = (try self.service.requestCancel(
                self.frame,
                "prior-cancel",
                self.original.task,
                "settle then cancel",
            )).receipt.revision;
        }
        self.original_attempt = (try self.namespace.store.recordBytes(
            self.frame,
            "attempt",
            self.original.attempt,
            self.original.task,
        )).?;
        self.admitted = try self.service.reconcile(
            self.frame,
            "pure-recover",
            self.original.task,
            self.expected_revision,
            self.original.occurrence,
            self.original.attempt,
            .rederive,
        );
        try std.testing.expectEqual(@as(u32, 0), Pure.derivations.load(.acquire));
        {
            var pending = try self.service.reconciliation(
                self.frame,
                self.original.task,
                self.admitted.receipt.reconciliation.?,
            );
            defer pending.deinit();
            try std.testing.expect(
                pending.value.outcome == .pending and pending.value.provenance == .none,
            );
        }
    }

    fn pendingInterruption(self: *PureRecoveryFixture) !void {
        if (self.scenario == .pending_cancel) {
            _ = try self.service.requestCancel(
                self.frame,
                "cancel-before-worker",
                self.original.task,
                "interrupt recovery",
            );
        } else if (self.scenario == .pending_cancel_failure) {
            try self.failCancellation();
        } else {
            try self.importInterrupted();
        }
        try self.expectInterrupted();
    }

    fn expectInterrupted(self: *PureRecoveryFixture) !void {
        var stopped = try self.service.reconciliation(
            self.frame,
            self.original.task,
            self.admitted.receipt.reconciliation.?,
        );
        defer stopped.deinit();
        try std.testing.expect(
            stopped.value.outcome == .unresolved and stopped.value.provenance == .none,
        );
        const expected: @TypeOf(
            stopped.value.outcome.unresolved,
        ) = if (self.scenario == .pending_cancel) .unavailable else .interrupted;
        try std.testing.expectEqual(expected, stopped.value.outcome.unresolved);
        try std.testing.expectEqual(@as(u32, 0), Pure.derivations.load(.acquire));
        try std.testing.expect(try self.service.pump(self.frame) == .idle);
        const replay = try self.service.reconcile(
            self.frame,
            "pure-recover",
            self.original.task,
            self.expected_revision,
            self.original.occurrence,
            self.original.attempt,
            .rederive,
        );
        try std.testing.expect(replay.replayed);
        try std.testing.expectEqualDeep(self.admitted.receipt, replay.receipt);
        _ = try self.namespace.store.auditRetention(
            self.handlers,
            self.application.image_identity,
        );
        return;
    }

    fn failCancellation(self: *PureRecoveryFixture) !void {
        // Advance allocation failure through admission until cancellation
        // commits. Earlier failures must roll back and remain retryable;
        // a failure after that commit must prevent recovery dispatch.
        const generation = self.namespace.store.head.generation;
        var fail_index: usize = 0;
        while (self.namespace.store.head.generation == generation) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(self.frame, .{
                .fail_index = fail_index,
            });
            _ = self.service.requestCancel(
                failing.allocator(),
                "cancel-before-worker",
                self.original.task,
                "interrupt recovery",
            ) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                if (self.namespace.store.head.generation == generation) {
                    try std.testing.expect(!self.namespace.store.fenced);
                    continue;
                }
                if (!self.namespace.store.fenced) std.debug.print(
                    "cancellation committed at allocation failure {d} " ++
                        "but recovery can still dispatch\n",
                    .{fail_index},
                );
                try std.testing.expect(self.namespace.store.fenced);
                try std.testing.expectError(
                    error.StorageUnavailable,
                    self.service.pump(self.frame),
                );
                try std.testing.expectError(
                    error.StorageUnavailable,
                    self.service.requestCancel(
                        self.frame,
                        "cancel-before-worker",
                        self.original.task,
                        "interrupt recovery",
                    ),
                );
                break;
            };
            return error.ExpectedAllocationFailureAfterCancellationCommit;
        }
        try self.closeOwner();
        try self.openOwner();
        const replay = try self.service.requestCancel(
            self.frame,
            "cancel-before-worker",
            self.original.task,
            "interrupt recovery",
        );
        try std.testing.expect(replay.replayed);
        var cancelled = try self.service.task(self.frame, self.original.task);
        defer cancelled.deinit();
        try std.testing.expectEqualStrings(
            "interrupt recovery",
            cancelled.value.cancellation.?.bytes,
        );
    }

    fn importInterrupted(self: *PureRecoveryFixture) !void {
        const archive = try std.fmt.allocPrint(self.frame, "{s}/pending-pure.agnx", .{
            self.buffer[0..self.length],
        });
        _ = try self.service.exportCheckpoint(self.frame, self.original.task, archive);
        try self.closeOwner();
        {
            const copy_path = try std.fmt.allocPrint(self.frame, "{s}/imported-pure", .{
                self.buffer[0..self.length],
            });
            var copy_namespace = try native.Namespace.open(self.a, self.io, copy_path);
            defer expectCleanup(copy_namespace.close());
            var copy = try native.tasks.Service(FairTypes).init(
                self.a,
                self.io,
                &copy_namespace,
                self.assets,
                &self.application,
                self.handlers,
                self.profile,
            );
            defer expectCleanup(copy.close(self.frame));
            _ = try copy.importCheckpoint(self.frame, "import-pure", archive);
            var copied = try copy.reconciliation(
                self.frame,
                self.original.task,
                self.admitted.receipt.reconciliation.?,
            );
            defer copied.deinit();
            try std.testing.expect(
                copied.value.outcome == .unresolved and
                    copied.value.outcome.unresolved == .interrupted,
            );
            try std.testing.expect(try copy.pump(self.frame) == .idle);
        }
        self.namespace = try native.Namespace.open(self.a, self.io, self.path);
        self.namespace_live = true;
        var bootstrap = self.profile;
        bootstrap.bytes = "bootstrap-before-frozen-inputs";
        self.service = try native.tasks.Service(FairTypes).init(
            self.a,
            self.io,
            &self.namespace,
            self.assets,
            &self.application,
            self.handlers,
            bootstrap,
        );
        self.service_live = true;
        var readable = try self.service.task(self.frame, self.original.task);
        defer readable.deinit();
        try std.testing.expectEqual(
            .unknown,
            try self.service.status(self.frame, readable.value),
        );
        self.service.profile.* = self.profile;
    }

    fn startWorker(self: *PureRecoveryFixture) !void {
        self.before = self.namespace.store.head;
        self.work = (try self.service.pump(self.frame)).work;
        self.worker = try native.testing.Worker.init(self.a, self.io);
        self.worker_live = true;
        try self.worker.start(self.work, &self.service, null);
        self.worker_started = true;
        try std.testing.expect(!try self.service.shouldCancelWork(self.work));
    }

    fn startHeldWorker(self: *PureRecoveryFixture) !void {
        try self.startWorker();
        try self.waitHeld();
    }

    fn waitHeld(self: *PureRecoveryFixture) !void {
        const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + 5000;
        while (Pure.derivations.load(.acquire) == 0) {
            if (std.Io.Clock.awake.now(
                self.io,
            ).toMilliseconds() >= deadline) return error.TestTimeout;
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
        try std.testing.expect(!self.worker.finished());
    }

    fn heldPeerProgress(self: *PureRecoveryFixture) !void {
        if (self.scenario == .held or self.scenario == .held_cancel) {
            try self.waitHeld();
            const peer = try self.service.submit(self.frame, "pure-peer", 4);
            const cancelled_peer = try self.service.submit(self.frame, "cancelled-peer", 0);
            _ = try self.service.requestCancel(
                self.frame,
                "peer-cancel",
                cancelled_peer.receipt.task,
                "peer only",
            );
            _ = try self.service.message(self.frame, "recovery-message", self.original.task, 7);
            try std.testing.expect(!try self.service.shouldCancelWork(self.work));
            for (0..8) |_| try std.testing.expect(try self.service.pump(self.frame) != .work);
            try self.peerStatuses(peer, cancelled_peer);
            try std.testing.expect(
                (try self.service.reconcile(
                    self.frame,
                    "pure-recover",
                    self.original.task,
                    self.expected_revision,
                    self.original.occurrence,
                    self.original.attempt,
                    .rederive,
                )).replayed,
            );
            try std.testing.expectEqual(@as(u32, 1), Pure.derivations.load(.acquire));
            if (self.scenario == .held_cancel) {
                _ = try self.service.requestCancel(
                    self.frame,
                    "cancel-rederivation",
                    self.original.task,
                    "stop new computation",
                );
                try std.testing.expect(try self.service.shouldCancelWork(self.work));
                self.worker.cancel();
            } else Pure.hold.store(false, .release);
        }
    }

    fn peerStatuses(
        self: *PureRecoveryFixture,
        peer: native.tasks.Admission,
        cancelled_peer: native.tasks.Admission,
    ) !void {
        var client: native.client.Client(FairTypes) = .{ .service = &self.service };
        for ([_]struct {
            id: [16]u8,
            status: []const u8,
        }{
            .{ .id = self.original.task, .status = "unknown" },
            .{ .id = peer.receipt.task, .status = "completed" },
            .{ .id = cancelled_peer.receipt.task, .status = "cancelled" },
        }) |observation| {
            var params = native.json.object();
            try native.json.put(
                self.frame,
                &params,
                "task_id",
                native.json.string(
                    try self.frame.dupe(u8, &std.fmt.bytesToHex(observation.id, .lower)),
                ),
            );
            try std.testing.expectEqualStrings(
                observation.status,
                (try client.call(self.frame, .@"task.status", params)).object.get(
                    "status",
                ).?.string,
            );
        }
    }

    fn joinWorker(self: *PureRecoveryFixture) !void {
        try awaitLookup(self.io, self.worker);
        self.worker_releasable = true;
    }

    fn failureSettlement(self: *PureRecoveryFixture) !bool {
        try self.joinWorker();
        const failed = switch (self.scenario) {
            .capacity, .allocation, .corrupt, .storage, .busy, .invalid_state, .unexpected => true,
            else => false,
        };
        if (failed) {
            const expected_error = switch (self.scenario) {
                .capacity => error.Capacity,
                .allocation => error.OutOfMemory,
                .corrupt => error.CorruptState,
                .storage => error.StorageUnavailable,
                .busy => error.Busy,
                .invalid_state => error.InvalidState,
                .unexpected => error.InjectedRederivationFailure,
                else => unreachable,
            };
            try std.testing.expectError(
                expected_error,
                self.service.completeWork(self.frame, self.work, self.worker.result.?),
            );
            try std.testing.expectEqualDeep(self.before, self.namespace.store.head);
            try std.testing.expect(self.namespace.store.fenced and self.service.attempts.idle());
            try self.closeOwner();
            try self.openOwner();
            var interrupted = try self.service.reconciliation(
                self.frame,
                self.original.task,
                self.admitted.receipt.reconciliation.?,
            );
            defer interrupted.deinit();
            try std.testing.expect(
                interrupted.value.outcome == .unresolved and
                    interrupted.value.outcome.unresolved == .interrupted,
            );
            try std.testing.expectEqualStrings(
                self.original_attempt,
                (try self.namespace.store.recordBytes(
                    self.frame,
                    "attempt",
                    self.original.attempt,
                    self.original.task,
                )).?,
            );
            return true;
        }
        return false;
    }

    fn settle(self: *PureRecoveryFixture) !bool {
        try self.service.completeWork(self.frame, self.work, self.worker.result.?);
        self.recovery = try self.service.reconciliation(
            self.frame,
            self.original.task,
            self.admitted.receipt.reconciliation.?,
        );
        self.recovery_live = true;
        if (self.scenario != .valid and self.scenario != .held and self.scenario != .prior_cancel) {
            try self.unresolvedOutcome();
            try self.closeOwner();
            try self.openOwner();
            const sealed = self.namespace.store.head;
            const replay = try self.service.reconcile(
                self.frame,
                "pure-recover",
                self.original.task,
                self.expected_revision,
                self.original.occurrence,
                self.original.attempt,
                .rederive,
            );
            try std.testing.expect(replay.replayed);
            try std.testing.expectEqualDeep(self.admitted.receipt, replay.receipt);
            try std.testing.expectEqualDeep(sealed, self.namespace.store.head);
            try std.testing.expect(try self.service.pump(self.frame) == .idle);
            _ = try self.namespace.store.auditRetention(
                self.handlers,
                self.application.image_identity,
            );
            return true;
        }
        return false;
    }

    fn unresolvedOutcome(self: *PureRecoveryFixture) !void {
        try std.testing.expect(
            self.recovery.value.outcome == .unresolved and
                self.recovery.value.provenance == .none,
        );
        const expected: @TypeOf(
            self.recovery.value.outcome.unresolved,
        ) = switch (self.scenario) {
            .rejected, .malformed => .rejected,
            .unsupported => .unsupported,
            .unavailable, .cancelled, .held_cancel => .unavailable,
            .inconclusive => .inconclusive,
            else => unreachable,
        };
        try std.testing.expectEqual(expected, self.recovery.value.outcome.unresolved);
        try std.testing.expectEqualStrings(
            self.original_attempt,
            (try self.namespace.store.recordBytes(
                self.frame,
                "attempt",
                self.original.attempt,
                self.original.task,
            )).?,
        );
        var unresolved = try self.service.task(self.frame, self.original.task);
        defer unresolved.deinit();
        try std.testing.expectEqual(
            .unknown,
            try self.service.status(self.frame, unresolved.value),
        );
        try std.testing.expectEqual(
            self.unknown.value.inference_attempts,
            unresolved.value.inference_attempts,
        );
        try std.testing.expectEqual(
            self.unknown.value.inference_request_bytes,
            unresolved.value.inference_request_bytes,
        );
        try std.testing.expectEqual(
            self.unknown.value.inference_output_tokens,
            unresolved.value.inference_output_tokens,
        );
        try std.testing.expectError(
            error.UnsettledOccurrence,
            self.service.resumeTask(
                self.frame,
                "cannot-reissue",
                self.original.task,
                unresolved.value.revision,
            ),
        );
    }

    fn success(self: *PureRecoveryFixture) !void {
        try std.testing.expect(
            self.recovery.value.outcome == .reply_settled and
                self.recovery.value.provenance == .rederived,
        );
        try std.testing.expect(
            self.recovery.value.prepared == null and self.recovery.value.original_capture == null,
        );
        var original_occurrence = try protean.contracts.decodeOwned(
            native.testing.occurrence.Occurrence,
            self.frame,
            try self.namespace.store.object(
                self.frame,
                self.recovery.value.original_occurrence,
                null,
            ),
        );
        defer original_occurrence.deinit();
        try std.testing.expect(original_occurrence.value.state == .unknown);
        var bound = try protocol.decode(
            protocol.Result,
            self.frame,
            try self.namespace.store.object(
                self.frame,
                self.recovery.value.outcome.reply_settled,
                null,
            ),
        );
        defer bound.deinit();
        try std.testing.expectEqualSlices(
            u8,
            &original_occurrence.value.request,
            &bound.value.request_identity,
        );
        try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0 }, bound.value.value);
        for (0..8) |_| try std.testing.expect(try self.service.pump(self.frame) != .work);
        var completed = try self.service.task(self.frame, self.original.task);
        defer completed.deinit();
        if (self.scenario == .prior_cancel) {
            try std.testing.expect(
                completed.value.outcome_kind == .cancelled and completed.value.cancellation_applied,
            );
        } else {
            try std.testing.expect(completed.value.outcome_kind == .completed);
            try std.testing.expectEqualSlices(
                u8,
                bound.value.value,
                try self.namespace.store.object(self.frame, completed.value.result.?, null),
            );
        }
        try std.testing.expectEqual(
            1,
            try self.namespace.store.capabilityAttempts(self.original.task, "fair.leaf.v1"),
        );
        try std.testing.expect(
            (try self.service.reconcile(
                self.frame,
                "pure-recover",
                self.original.task,
                self.expected_revision,
                self.original.occurrence,
                self.original.attempt,
                .rederive,
            )).replayed,
        );
        _ = try self.namespace.store.auditRetention(self.handlers, self.application.image_identity);
    }

    fn closeOwner(self: *PureRecoveryFixture) !void {
        try self.service.close(self.frame);
        self.service_live = false;
        try self.namespace.close();
        self.namespace_live = false;
    }

    fn openOwner(self: *PureRecoveryFixture) !void {
        self.namespace = try native.Namespace.open(self.a, self.io, self.path);
        self.namespace_live = true;
        self.service = try self.openService(false);
        self.service_live = true;
    }

    fn openService(
        self: *PureRecoveryFixture,
        other_launch: bool,
    ) !native.tasks.Service(FairTypes) {
        var profile = self.profile;
        if (other_launch) profile.runtime_identity[0] ^= 1;
        return native.tasks.Service(FairTypes).init(
            self.a,
            self.io,
            &self.namespace,
            self.assets,
            &self.application,
            self.handlers,
            profile,
        );
    }

    fn deinit(self: *PureRecoveryFixture) void {
        if (self.recovery_live) self.recovery.deinit();
        if (self.worker_releasable) expectCleanup(self.worker.release());
        if (self.worker_started and self.worker.future != null) {
            Pure.hold.store(false, .release);
            self.worker.cancel();
            expectCleanup(awaitLookup(self.io, self.worker));
            if (!self.service.attempts.idle()) expectCleanup(
                self.service.notSent(self.frame, self.work),
            );
            expectCleanup(self.worker.release());
        }
        if (self.worker_live) expectCleanup(self.worker.deinit(self.a));
        if (self.unknown_live) self.unknown.deinit();
        if (self.service_live) expectCleanup(self.service.close(self.frame));
        if (self.namespace_live) expectCleanup(self.namespace.close());
        if (self.temporary_live) self.temporary.cleanup();
        if (self.handlers_live) self.handlers.deinit();
        Pure.hold.store(false, .release);
        if (self.application_live) self.application.deinit();
        if (self.admitted_image_live) self.admitted_image.deinit();
        if (self.arena_live) self.arena.deinit();
    }
};
test "receipt lookup retains exclusive admission and verifies evidence through its worker" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var h: ReceiptLookupHarness = .{
        .a = a,
        .io = std.testing.io,
        .frame = arena.allocator(),
        .temporary = &temporary,
    };
    defer h.deinit();
    try h.prepareAssets();
    try h.prepareRegistry();
    try h.prepareOwner();
    const original = try h.admitOriginal();
    try h.expectInferenceObservation(original.work.task, .{ 1, 4, 0 });
    try h.exclusiveAdmission(original);
    try h.runGatedLookup(original);
    try h.settleOriginal(original);
    try h.expectInferenceObservation(original.work.task, .{ 1, 4, 7 });
    const interrupted = try h.exportInterrupted(original);
    try h.checkArchives(original, interrupted);
    try h.expectInferenceObservation(original.work.task, .{ 1, 4, 7 });
    try h.interruptedLookup(interrupted);
    try h.proveNotSent(interrupted);
    try h.expectInferenceObservation(interrupted.interrupted.work.task, .{ 1, 4, 0 });
    try h.rejectedLookups();
    try h.verificationFailures();
    try h.fencedLookup();
    try h.malformedCapture();
    try h.publicationFaults();
}

const LookupState = native.testing.state;
const LookupDispatchGate = struct {
    expected: native.tasks.DispatchRequest,
    allow: bool = false,
    calls: u32 = 0,

    fn permits(
        context: *anyopaque,
        _: std.mem.Allocator,
        request: native.tasks.DispatchRequest,
    ) !bool {
        const self: *@This() = @ptrCast(@alignCast(context));
        try std.testing.expectEqualDeep(self.expected, request);
        self.calls += 1;
        return self.allow;
    }
};
const LookupCase = struct {
    work: native.tasks.Work,
    revision: u64,
    admission: native.tasks.Admission,
    attempts: u64,
    request_bytes: u64,
};
const LookupArchives = struct {
    interrupted: LookupCase,
    pending: []const u8,
    settled: []const u8,
};
const LookupPublicationStage = enum { admission, capture, settlement };
const LookupPublicationFault = enum { write, commit, seal };
const LookupFaultWork = struct {
    recovery_id: ?LookupState.Digest = null,
    selected: ?native.tasks.Work = null,
    acquired: ?[]const u8 = null,
};
const ReceiptLookupHarness = struct {
    a: std.mem.Allocator,
    io: std.Io,
    frame: std.mem.Allocator,
    temporary: *std.testing.TmpDir,
    assets: native.discovery.Assets = undefined,
    application: native.discovery.Application = undefined,
    application_live: bool = false,
    leaf: native.Declaration = undefined,
    handlers: native.Registry = undefined,
    handlers_live: bool = false,
    fixture: LookupFixture = .{},
    grants: [3]native.registry.Grant = undefined,
    profile: native.tasks.Profile = undefined,
    directory: []const u8 = undefined,
    path: []const u8 = undefined,
    namespace: native.Namespace = undefined,
    namespace_live: bool = false,
    service: native.tasks.Service(FairTypes) = undefined,
    service_live: bool = false,
    lookup_probe: native.testing.Worker.SendProbe = .{},
    worker: ?*native.testing.Worker = null,
    original_work: native.tasks.Work = undefined,

    fn expectInferenceObservation(
        h: *ReceiptLookupHarness,
        task_id: LookupState.TaskId,
        expected: [3]u64,
    ) !void {
        var client: native.client.Client(FairTypes) = .{ .service = &h.service };
        var params = native.json.object();
        try native.json.put(h.frame, &params, "task_id", native.json.string(
            try h.frame.dupe(u8, &std.fmt.bytesToHex(task_id, .lower)),
        ));
        const head = h.namespace.store.head;
        for (0..2) |_| {
            const status = try client.call(h.frame, .@"task.status", params);
            const observed = status.object.get("inference_observation").?.object;
            try std.testing.expectEqual(3, observed.count());
            for ([_][]const u8{
                "admitted_attempts",
                "request_bytes",
                "known_output_tokens",
            }, expected) |field, value| try std.testing.expectEqualStrings(
                try std.fmt.allocPrint(h.frame, "{d}", .{value}),
                observed.get(field).?.string,
            );
        }
        try std.testing.expectEqualDeep(head, h.namespace.store.head);
    }

    fn deinit(h: *ReceiptLookupHarness) void {
        if (h.worker) |worker| {
            if (worker.future != null) {
                h.fixture.hold.store(false, .release);
                expectCleanup(awaitLookup(h.io, worker));
                expectCleanup(h.service.unknown(h.frame, h.original_work));
                expectCleanup(worker.release());
            }
            expectCleanup(worker.deinit(h.a));
        }
        if (h.service_live) expectCleanup(h.service.close(h.frame));
        if (h.namespace_live) expectCleanup(h.namespace.close());
        if (h.handlers_live) h.handlers.deinit();
        if (h.application_live) h.application.deinit();
    }
    fn closeOwner(h: *ReceiptLookupHarness) !void {
        try h.service.close(h.frame);
        h.service_live = false;
        try h.namespace.close();
        h.namespace_live = false;
    }
    fn openNamespace(h: *ReceiptLookupHarness) !void {
        h.namespace = try native.Namespace.open(h.a, h.io, h.path);
        h.namespace_live = true;
    }
    fn openService(h: *ReceiptLookupHarness) !void {
        h.service = try native.tasks.Service(FairTypes).init(
            h.a,
            h.io,
            &h.namespace,
            h.assets,
            &h.application,
            h.handlers,
            h.profile,
        );
        h.service_live = true;
    }
    fn prepareAssets(h: *ReceiptLookupHarness) !void {
        var compiled = try protean.compile(
            h.a,
            protean.system(.{
                .InitialArgs = u32,
                .Result = u32,
                .Failure = void,
                .application = FairApplication,
            }),
        );
        defer compiled.deinit();
        const image = try h.frame.alloc(
            u8,
            try horos.data.program_image.encodedLength(compiled.image()),
        );
        _ = try horos.data.program_image.encode(h.a, compiled.image(), image);
        const admitted_image = try horos.data.program_image.Admitted.decode(h.a, image);
        defer admitted_image.deinit();
        const manifest = try ownerManifest(
            h.frame,
            image,
            admitted_image.identity(),
            "lookup-owner",
        );
        h.assets = .{
            .image = image,
            .application = "lookup-owner",
            .manifest = manifest,
        };
        h.application = .{
            .arena = .init(h.a),
            .metadata = .null,
            .manifest = .null,
            .manifest_id = "unit",
            .image = .of(image),
            .image_identity = admitted_image.identity(),
        };
        h.application_live = true;
        h.application.manifest = (try native.json.parse(
            h.application.arena.allocator(),
            manifest,
            .{},
        )).value;
    }

    fn prepareRegistry(h: *ReceiptLookupHarness) !void {
        h.leaf = native.leaf(
            u32,
            u32,
            .{ .identity = "fair.leaf.v1", .resource_role = "local", .inference = true },
            increment,
        );
        h.leaf.capture = .{
            .prepare = FairCapture.prepare,
            .acquire = LookupFixture.forbidden,
            .interpret = LookupFixture.interpret,
            .dependencies = native.registry.opaqueProjection,
        };
        h.leaf.invoke = null;
        h.leaf.background = true;
        h.leaf.recovery = .{ .identity = "signed-fixture-receipt.v1", .version = 1, .lookup = .{
            .acquire = LookupFixture.lookup,
            .verify = LookupFixture.verify,
        } };
        h.handlers = try native.Registry.init(h.a, &.{
            h.leaf,
            native.question(
                u32,
                u32,
                .{
                    .identity = "fair.question.v1",
                    .resource_role = "user",
                    .answer_schema_id = "fair.answer.v1",
                },
                FairCapture.present,
            ),
            native.inbox.declaration(u32),
        });
        h.handlers_live = true;
    }

    fn prepareOwner(h: *ReceiptLookupHarness) !void {
        h.profile = .{ .id = "lookup", .runtime_identity = @splat(
            42,
        ), .bytes = "frozen-profile", .environment = &h.fixture, .authority = .{
            .grants = &h.grants,
            .principal = "test",
            .tenant = "test",
            .inference = true,
        } };
        for (&h.grants, h.handlers.entries) |*grant, entry| grant.* = .{
            .identity = entry.declaration.identity,
            .resource_role = entry.declaration.resource_role,
            .resource_identity = try h.profile.resourceIdentity(
                h.frame,
                h.application.image_identity,
            ),
        };
        var buffer: [4096]u8 = undefined;
        const length = try h.temporary.dir.realPath(h.io, &buffer);
        h.directory = try h.frame.dupe(u8, buffer[0..length]);
        h.path = try std.fmt.allocPrint(h.frame, "{s}/lookup", .{h.directory});
        try h.openNamespace();
        try h.openService();
    }

    fn admitOriginal(h: *ReceiptLookupHarness) !LookupCase {
        // A real reopen drops the original worker; the original effect callback
        // is forbidden throughout this fixture.
        const original = try lookupUnknown(&h.service, h.frame, "original");
        try h.closeOwner();
        try h.openNamespace();
        try h.openService();
        var before = try h.service.task(h.frame, original.task);
        defer before.deinit();
        const revision = before.value.revision;
        h.service.profile.authority.grants = &.{};
        const head = h.namespace.store.head;
        try std.testing.expectError(
            error.Denied,
            h.service.reconcile(
                h.frame,
                "lookup",
                original.task,
                revision,
                original.occurrence,
                original.attempt,
                .lookup,
            ),
        );
        try std.testing.expectEqualDeep(head, h.namespace.store.head);
        h.service.profile.authority.grants = &h.grants;
        const admission = try h.service.reconcile(
            h.frame,
            "lookup",
            original.task,
            revision,
            original.occurrence,
            original.attempt,
            .lookup,
        );
        return .{
            .work = original,
            .revision = revision,
            .admission = admission,
            .attempts = before.value.inference_attempts,
            .request_bytes = before.value.inference_request_bytes,
        };
    }

    fn exclusiveAdmission(h: *ReceiptLookupHarness, original_case: LookupCase) !void {
        const original = original_case.work;
        const revision = original_case.revision;
        const admission = original_case.admission;
        const id = admission.receipt.reconciliation.?;
        var pending = try h.service.reconciliation(h.frame, original.task, id);
        defer pending.deinit();
        try std.testing.expect(pending.value.outcome == .pending);
        try std.testing.expectEqual(0, h.fixture.calls.load(.acquire));
        try std.testing.expect(
            (try h.service.reconcile(
                h.frame,
                "lookup",
                original.task,
                revision,
                original.occurrence,
                original.attempt,
                .lookup,
            )).replayed,
        );
        try std.testing.expectError(
            error.OperationConflict,
            h.service.reconcile(
                h.frame,
                "lookup",
                original.task,
                revision,
                original.occurrence,
                original.attempt,
                .rederive,
            ),
        );
        try std.testing.expectError(
            error.UnsettledOccurrence,
            h.service.reconcile(
                h.frame,
                "competitor",
                original.task,
                admission.receipt.revision,
                original.occurrence,
                original.attempt,
                .lookup,
            ),
        );
    }

    fn runGatedLookup(h: *ReceiptLookupHarness, original_case: LookupCase) !void {
        const original = original_case.work;
        var gate: LookupDispatchGate = .{ .expected = .{
            .task = original.task,
            .work = original.subject_work,
            .residual = original.subject_residual,
            .identity = original_case.admission.receipt.reconciliation.?,
            .kind = .recovery_lookup,
            .capability = "fair.leaf.v1",
            .resource_role = "local",
            .inference = true,
        } };
        h.service.dispatch_gate = .{ .selected = .{
            .context = &gate,
            .permits = LookupDispatchGate.permits,
        } };
        defer h.service.dispatch_gate = .unrestricted;
        try h.expectHeldLookup(&gate);
        gate.allow = true;
        try h.runHeldLookup(original_case);
        try std.testing.expect(gate.calls > 2);
    }

    fn runHeldLookup(h: *ReceiptLookupHarness, original_case: LookupCase) !void {
        const original = original_case.work;
        const revision = original_case.revision;
        h.fixture.hold.store(true, .release);
        const work = (try h.service.pump(h.frame)).work;
        h.worker = try native.testing.Worker.init(h.a, h.io);
        h.original_work = work;
        try h.worker.?.start(work, &h.service, null);
        const deadline = std.Io.Clock.awake.now(h.io).toMilliseconds() + 5000;
        while (!h.fixture.started.load(.acquire)) {
            if (std.Io.Clock.awake.now(h.io).toMilliseconds() >= deadline) return error.TestTimeout;
            try h.io.sleep(.fromMilliseconds(1), .awake);
        }
        _ = try h.service.message(h.frame, "during-lookup", original.task, 11);
        _ = try h.service.requestCancel(h.frame, "cancel-during-lookup", original.task, "stop");
        const peer = try h.service.submit(h.frame, "lookup-peer", 4);
        for (0..6) |_| try std.testing.expect(try h.service.pump(h.frame) != .work);
        var peer_result = try h.service.task(h.frame, peer.receipt.task);
        defer peer_result.deinit();
        try std.testing.expect(peer_result.value.outcome_kind == .completed);
        try std.testing.expect(
            (try h.service.reconcile(
                h.frame,
                "lookup",
                original.task,
                revision,
                original.occurrence,
                original.attempt,
                .lookup,
            )).replayed,
        );
        try std.testing.expectEqual(1, h.fixture.calls.load(.acquire));
        h.fixture.hold.store(false, .release);
        try awaitLookup(h.io, h.worker.?);
        const evidence = (h.worker.?.result orelse return error.MissingEvidence).acquired;
        inline for (.{ "owner_epoch", "task", "occurrence", "attempt" }) |field| {
            var stale = work;
            @field(stale, field)[0] ^= 1;
            try std.testing.expectError(
                error.StaleOccurrence,
                h.service.acquire(h.frame, stale, evidence),
            );
        }
        var stale = work;
        stale.recovery.?.id[0] ^= 1;
        try std.testing.expectError(
            error.StaleOccurrence,
            h.service.acquire(h.frame, stale, evidence),
        );
        try h.service.acquire(h.frame, work, evidence);
        try h.worker.?.release();
        try std.testing.expectError(error.StaleOccurrence, h.service.acquire(h.frame, work, &.{}));
    }

    fn expectHeldLookup(h: *ReceiptLookupHarness, gate: *LookupDispatchGate) !void {
        const head = h.namespace.store.head;
        for (0..2) |_| try std.testing.expectEqual(.idle, try h.service.pump(h.frame));
        try std.testing.expectEqual(2, gate.calls);
        try std.testing.expectEqual(0, h.fixture.calls.load(.acquire));
        try std.testing.expect(h.service.attempts.idle());
        try std.testing.expectEqualDeep(head, h.namespace.store.head);
        var pending = try h.service.reconciliation(
            h.frame,
            gate.expected.task,
            gate.expected.identity,
        );
        defer pending.deinit();
        try std.testing.expectEqual(.pending, pending.value.outcome);
    }

    fn settleOriginal(h: *ReceiptLookupHarness, original_case: LookupCase) !void {
        const original = original_case.work;
        const revision = original_case.revision;
        const id = original_case.admission.receipt.reconciliation.?;
        var capture = try h.service.reconciliation(h.frame, original.task, id);
        defer capture.deinit();
        try std.testing.expect(
            capture.value.outcome == .capture_admitted and capture.value.provenance == .authentic,
        );
        try std.testing.expect(capture.value.evidence != null and capture.value.previous != null);
        try std.testing.expectError(
            error.ArtifactUnavailable,
            h.service.projectedArtifact(h.frame, original.task, capture.value.evidence.?.digest),
        );
        try std.testing.expectError(
            error.ArtifactUnavailable,
            h.service.projectedArtifact(
                h.frame,
                original.task,
                capture.value.outcome.capture_admitted.digest,
            ),
        );
        for (0..6) |_| try std.testing.expect(try h.service.pump(h.frame) != .work);
        var settled = try h.service.reconciliation(h.frame, original.task, id);
        defer settled.deinit();
        try std.testing.expect(settled.value.outcome == .reply_settled);
        var charged = try h.service.task(h.frame, original.task);
        defer charged.deinit();
        try std.testing.expectEqual(original_case.attempts, charged.value.inference_attempts);
        try std.testing.expectEqual(
            original_case.request_bytes,
            charged.value.inference_request_bytes,
        );
        try std.testing.expectEqual(7, charged.value.inference_output_tokens);
        try std.testing.expect(charged.value.cancellation != null);
        try std.testing.expect(
            (try h.service.reconcile(
                h.frame,
                "lookup",
                original.task,
                revision,
                original.occurrence,
                original.attempt,
                .lookup,
            )).replayed,
        );
        _ = try h.namespace.store.auditRetention(h.handlers, h.application.image_identity);
    }

    fn exportInterrupted(h: *ReceiptLookupHarness, original_case: LookupCase) !LookupArchives {
        const original = original_case.work;
        // Durable admission with no worker survives a restart as interrupted.
        const interrupted = try lookupUnknown(&h.service, h.frame, "interrupt-original");
        var interrupt_task = try h.service.task(h.frame, interrupted.task);
        defer interrupt_task.deinit();
        const admitted = try h.service.reconcile(
            h.frame,
            "interrupted-lookup",
            interrupted.task,
            interrupt_task.value.revision,
            interrupted.occurrence,
            interrupted.attempt,
            .lookup,
        );
        const pending_archive = try std.fmt.allocPrint(h.frame, "{s}/pending.agnx", .{h.directory});
        _ = try h.service.exportCheckpoint(h.frame, interrupted.task, pending_archive);
        const settled_archive = try std.fmt.allocPrint(h.frame, "{s}/settled.agnx", .{h.directory});
        _ = try h.service.exportCheckpoint(h.frame, original.task, settled_archive);
        try h.closeOwner();
        return .{
            .interrupted = .{
                .work = interrupted,
                .revision = interrupt_task.value.revision,
                .admission = admitted,
                .attempts = interrupt_task.value.inference_attempts,
                .request_bytes = interrupt_task.value.inference_request_bytes,
            },
            .pending = pending_archive,
            .settled = settled_archive,
        };
    }

    fn serviceAt(
        h: *ReceiptLookupHarness,
        ns: *native.Namespace,
        selected: native.Registry,
    ) !native.tasks.Service(
        FairTypes,
    ) {
        return native.tasks.Service(FairTypes).init(
            h.a,
            h.io,
            ns,
            h.assets,
            &h.application,
            selected,
            h.profile,
        );
    }

    fn rejectArchiveRegistry(
        h: *ReceiptLookupHarness,
        incompatible_handlers: native.Registry,
        archive_path: []const u8,
        index: usize,
    ) !void {
        const rejected_target = try std.fmt.allocPrint(h.frame, "{s}/rejected-{d}", .{
            h.directory,
            index,
        });
        var rejected_namespace = try native.Namespace.open(h.a, h.io, rejected_target);
        defer expectCleanup(rejected_namespace.close());
        var rejected = try h.serviceAt(&rejected_namespace, incompatible_handlers);
        defer expectCleanup(rejected.close(h.frame));
        const before_import = rejected_namespace.store.head;
        try std.testing.expectError(
            error.CorruptState,
            rejected.importCheckpoint(h.frame, "import-recovery", archive_path),
        );
        try std.testing.expectEqualDeep(before_import, rejected_namespace.store.head);
        _ = try rejected.submit(h.frame, "after-rejected-import", 4);
    }

    fn archiveOne(
        h: *ReceiptLookupHarness,
        original_case: LookupCase,
        archives: LookupArchives,
        archive_path: []const u8,
        index: usize,
    ) !void {
        var incompatible_leaf = h.leaf;
        incompatible_leaf.recovery.?.version += 1;
        var incompatible_handlers = try native.Registry.init(h.a, &.{
            incompatible_leaf,
            native.question(
                u32,
                u32,
                .{
                    .identity = "fair.question.v1",
                    .resource_role = "user",
                    .answer_schema_id = "fair.answer.v1",
                },
                FairCapture.present,
            ),
            native.inbox.declaration(u32),
        });
        defer incompatible_handlers.deinit();
        try h.rejectArchiveRegistry(incompatible_handlers, archive_path, index);
        try h.copyArchive(original_case, archives, incompatible_handlers, archive_path, index);
    }

    fn checkArchives(
        h: *ReceiptLookupHarness,
        original_case: LookupCase,
        archives: LookupArchives,
    ) !void {
        for ([_][]const u8{ archives.pending, archives.settled }, 0..) |archive_path, index| {
            try h.archiveOne(original_case, archives, archive_path, index);
        }
        try h.openNamespace();
        try h.openService();
    }

    fn copiedPending(
        h: *ReceiptLookupHarness,
        copied: anytype,
        recovery: anytype,
        task_id: LookupState.TaskId,
        archives: LookupArchives,
    ) !void {
        const interrupted = archives.interrupted.work;
        const admitted = archives.interrupted.admission;
        try std.testing.expect(
            recovery.value.outcome == .unresolved and
                recovery.value.outcome.unresolved == .interrupted,
        );
        const replayed = try copied.reconcile(
            h.frame,
            "interrupted-lookup",
            task_id,
            archives.interrupted.revision,
            interrupted.occurrence,
            interrupted.attempt,
            .lookup,
        );
        try std.testing.expect(replayed.replayed);
        try std.testing.expectEqualDeep(admitted.receipt, replayed.receipt);
        try std.testing.expectError(
            error.CustodyNotLocal,
            copied.reconcile(
                h.frame,
                "copied-new-lookup",
                task_id,
                archives.interrupted.revision,
                interrupted.occurrence,
                interrupted.attempt,
                .lookup,
            ),
        );
    }

    fn copiedSettled(
        h: *ReceiptLookupHarness,
        copied: anytype,
        recovery: anytype,
        task_id: LookupState.TaskId,
        original_case: LookupCase,
    ) !void {
        const original = original_case.work;
        const revision = original_case.revision;
        const admission = original_case.admission;
        try std.testing.expect(
            recovery.value.outcome == .reply_settled and recovery.value.provenance == .authentic,
        );
        try std.testing.expectError(
            error.ArtifactUnavailable,
            copied.projectedArtifact(h.frame, task_id, recovery.value.evidence.?.digest),
        );
        const replayed = try copied.reconcile(
            h.frame,
            "lookup",
            task_id,
            revision,
            original.occurrence,
            original.attempt,
            .lookup,
        );
        try std.testing.expect(replayed.replayed);
        try std.testing.expectEqualDeep(admission.receipt, replayed.receipt);
        try std.testing.expectError(
            error.CustodyNotLocal,
            copied.reconcile(
                h.frame,
                "copied-new-lookup",
                task_id,
                revision,
                original.occurrence,
                original.attempt,
                .lookup,
            ),
        );
    }

    fn copyArchive(
        h: *ReceiptLookupHarness,
        original_case: LookupCase,
        archives: LookupArchives,
        incompatible_handlers: native.Registry,
        archive_path: []const u8,
        index: usize,
    ) !void {
        const target = try std.fmt.allocPrint(h.frame, "{s}/import-{d}", .{
            h.directory,
            index,
        });
        var copied_namespace = try native.Namespace.open(h.a, h.io, target);
        defer expectCleanup(copied_namespace.close());
        var copied = try h.serviceAt(&copied_namespace, incompatible_handlers);
        defer expectCleanup(copied.close(h.frame));
        try std.testing.expectError(
            error.CorruptState,
            copied.importCheckpoint(h.frame, "import-recovery", archive_path),
        );
        // Select the compatible registry without reopening the rejected owner.
        // The failed operation ID must remain available for the valid retry.
        copied.handlers = h.handlers;
        _ = try copied.importCheckpoint(h.frame, "import-recovery", archive_path);
        try std.testing.expect(try copied.pump(h.frame) == .idle);
        const task_id = if (index == 0) archives.interrupted.work.task else original_case.work.task;
        const selected_admission = if (index == 0)
            archives.interrupted.admission
        else
            original_case.admission;
        const recovery_id = selected_admission.receipt.reconciliation.?;
        var recovery = try copied.reconciliation(h.frame, task_id, recovery_id);
        defer recovery.deinit();
        const copied_head = copied_namespace.store.head;
        if (index == 0) {
            try h.copiedPending(&copied, &recovery, task_id, archives);
        } else {
            try h.copiedSettled(&copied, &recovery, task_id, original_case);
        }
        try std.testing.expectEqualDeep(copied_head, copied_namespace.store.head);
        try @import("native_test_support.zig").expectRetainedReceipt(
            h.frame,
            &copied_namespace,
            selected_admission.receipt,
        );
        try std.testing.expectError(
            error.ArtifactUnavailable,
            copied.projectedArtifact(h.frame, task_id, recovery.value.original_occurrence.digest),
        );
        _ = try copied_namespace.store.auditRetention(h.handlers, h.application.image_identity);
        try std.testing.expectEqual(1, h.fixture.calls.load(.acquire));
    }

    fn interruptedLookup(h: *ReceiptLookupHarness, archives: LookupArchives) !void {
        const interrupted = archives.interrupted.work;
        const admitted = archives.interrupted.admission;
        var lost = try h.service.reconciliation(
            h.frame,
            interrupted.task,
            admitted.receipt.reconciliation.?,
        );
        defer lost.deinit();
        try std.testing.expect(
            lost.value.outcome == .unresolved and lost.value.outcome.unresolved == .interrupted,
        );
        try std.testing.expectEqual(1, h.fixture.calls.load(.acquire));
        try std.testing.expect(
            (try h.service.reconcile(
                h.frame,
                "interrupted-lookup",
                interrupted.task,
                archives.interrupted.revision,
                interrupted.occurrence,
                interrupted.attempt,
                .lookup,
            )).replayed,
        );
        try std.testing.expect(try h.service.pump(h.frame) == .idle);
    }

    fn proveNotSent(h: *ReceiptLookupHarness, archives: LookupArchives) !void {
        const interrupted = archives.interrupted.work;
        // A new explicit lookup can establish non-invocation. It does not dispatch
        // a new effect; only a later explicit resume could create another attempt.
        var resumed = try h.service.task(h.frame, interrupted.task);
        defer resumed.deinit();
        const proof_admission = try h.service.reconcile(
            h.frame,
            "proof-not-sent",
            interrupted.task,
            resumed.value.revision,
            interrupted.occurrence,
            interrupted.attempt,
            .lookup,
        );
        const proof_work = (try h.service.pump(h.frame)).work;
        h.fixture.kind = .not_sent;
        try h.worker.?.start(proof_work, &h.service, null);
        try awaitLookup(h.io, h.worker.?);
        try h.service.completeWork(h.frame, proof_work, h.worker.?.result.?);
        try h.worker.?.release();
        var proof = try h.service.reconciliation(
            h.frame,
            interrupted.task,
            proof_admission.receipt.reconciliation.?,
        );
        defer proof.deinit();
        try std.testing.expect(
            proof.value.outcome == .not_sent and proof.value.provenance == .authoritative,
        );
        try std.testing.expect(try h.service.pump(h.frame) == .idle);
        _ = try h.service.requestCancel(
            h.frame,
            "cancel-proven-not-sent",
            interrupted.task,
            "stop",
        );
        for (0..6) |_| try std.testing.expect(try h.service.pump(h.frame) != .work);
        var cancelled = try h.service.task(h.frame, interrupted.task);
        defer cancelled.deinit();
        try std.testing.expect(cancelled.value.outcome_kind == .cancelled);
        try std.testing.expectEqual(1, cancelled.value.inference_attempts);
        _ = try h.namespace.store.auditRetention(h.handlers, h.application.image_identity);
    }

    fn supplyRejectedLookup(h: *ReceiptLookupHarness, scenario: []const u8) !void {
        if (std.mem.eql(u8, scenario, "revoked")) {
            h.service.profile.authority.grants = &.{};
            try std.testing.expect(try h.service.pump(h.frame) == .progressed);
            h.service.profile.authority.grants = &h.grants;
        } else {
            const selected = (try h.service.pump(h.frame)).work;
            if (std.mem.eql(u8, scenario, "unavailable")) {
                // Failure to start/read the lookup is never historical proof
                // that the original invocation did not run.
                try h.service.notSent(h.frame, selected);
            } else {
                var record = try protean.contracts.decodeOwned(
                    LookupState.Reconciliation,
                    h.frame,
                    selected.recovery.?.body,
                );
                defer record.deinit();
                var request = try protocol.decode(protocol.Request, h.frame, selected.request);
                defer request.deinit();
                var input = native.registry.RecoveryInput.fromReconciliation(
                    record.value,
                    request.value.request_identity,
                    true,
                );
                if (std.mem.eql(u8, scenario, "foreign")) input.task[0] ^= 1;
                if (std.mem.eql(u8, scenario, "prepared")) input.prepared.?.digest[0] ^= 1;
                if (std.mem.eql(u8, scenario, "profile")) input.profile.digest[0] ^= 1;
                const kind: LookupFixture.Kind = if (std.mem.eql(
                    u8,
                    scenario,
                    "verifier-unavailable",
                )) .unavailable else std.meta.stringToEnum(
                    LookupFixture.Kind,
                    scenario,
                ) orelse .capture;
                const evidence_bytes = if (std.mem.eql(
                    u8,
                    scenario,
                    "fabricated",
                )) "fabricated receipt" else try LookupFixture.receipt(h.frame, input, kind);
                try h.service.acquire(h.frame, selected, evidence_bytes);
            }
        }
    }

    fn assertRejectedLookup(
        h: *ReceiptLookupHarness,
        scenario: []const u8,
        subject: native.tasks.Work,
        subject_task: anytype,
        operation_id: []const u8,
        accepted: native.tasks.Admission,
    ) !void {
        var result = try h.service.reconciliation(
            h.frame,
            subject.task,
            accepted.receipt.reconciliation.?,
        );
        defer result.deinit();
        try std.testing.expect(result.value.outcome == .unresolved);
        const reason = result.value.outcome.unresolved;
        if (std.mem.eql(
            u8,
            scenario,
            "unavailable",
        ) or std.mem.eql(
            u8,
            scenario,
            "verifier-unavailable",
        ) or std.mem.eql(
            u8,
            scenario,
            "revoked",
        )) {
            try std.testing.expect(reason == .unavailable);
        } else if (std.mem.eql(u8, scenario, "inconclusive")) {
            try std.testing.expect(reason == .inconclusive);
        } else try std.testing.expect(reason == .rejected);
        var unchanged = try h.service.task(h.frame, subject.task);
        defer unchanged.deinit();
        try std.testing.expectEqual(.unknown, try h.service.status(h.frame, unchanged.value));
        try std.testing.expectEqual(
            subject_task.value.inference_attempts,
            unchanged.value.inference_attempts,
        );
        try std.testing.expectEqual(
            subject_task.value.inference_request_bytes,
            unchanged.value.inference_request_bytes,
        );
        try std.testing.expectEqual(0, unchanged.value.inference_output_tokens);
        try std.testing.expect(
            (try h.service.reconcile(
                h.frame,
                operation_id,
                subject.task,
                subject_task.value.revision,
                subject.occurrence,
                subject.attempt,
                .lookup,
            )).replayed,
        );
        if (result.value.evidence) |proof_ref| try std.testing.expectError(
            error.ArtifactUnavailable,
            h.service.projectedArtifact(h.frame, subject.task, proof_ref.digest),
        );
    }

    fn rejectedLookup(h: *ReceiptLookupHarness, scenario: []const u8) !void {
        const subject = try lookupUnknown(&h.service, h.frame, scenario);
        var subject_task = try h.service.task(h.frame, subject.task);
        defer subject_task.deinit();
        const operation_id = try std.fmt.allocPrint(h.frame, "lookup-{s}", .{scenario});
        const accepted = try h.service.reconcile(
            h.frame,
            operation_id,
            subject.task,
            subject_task.value.revision,
            subject.occurrence,
            subject.attempt,
            .lookup,
        );
        try h.supplyRejectedLookup(scenario);
        try h.assertRejectedLookup(scenario, subject, &subject_task, operation_id, accepted);
    }

    fn rejectedLookups(h: *ReceiptLookupHarness) !void {
        for ([_][]const u8{
            "fabricated",
            "foreign",
            "prepared",
            "profile",
            "inconclusive",
            "verifier-unavailable",
            "rejected",
            "unavailable",
            "revoked",
        }) |scenario| {
            try h.rejectedLookup(scenario);
        }
        try std.testing.expectEqual(2, h.fixture.calls.load(.acquire));
        _ = try h.namespace.store.auditRetention(h.handlers, h.application.image_identity);
    }

    fn restoredVerificationFailure(
        h: *ReceiptLookupHarness,
        subject: native.tasks.Work,
        unknown: anytype,
        recovery_operation: []const u8,
        accepted: native.tasks.Admission,
    ) !void {
        var interrupted_result = try h.service.reconciliation(
            h.frame,
            subject.task,
            accepted.receipt.reconciliation.?,
        );
        defer interrupted_result.deinit();
        try std.testing.expect(
            interrupted_result.value.outcome == .unresolved and
                interrupted_result.value.outcome.unresolved == .interrupted,
        );
        var unchanged = try h.service.task(h.frame, subject.task);
        defer unchanged.deinit();
        try std.testing.expectEqual(.unknown, try h.service.status(h.frame, unchanged.value));
        try std.testing.expectEqual(
            unknown.value.inference_attempts,
            unchanged.value.inference_attempts,
        );
        try std.testing.expect(
            (try h.service.reconcile(
                h.frame,
                recovery_operation,
                subject.task,
                unknown.value.revision,
                subject.occurrence,
                subject.attempt,
                .lookup,
            )).replayed,
        );
        try std.testing.expect(try h.service.pump(h.frame) == .idle);
    }

    fn verificationFailure(h: *ReceiptLookupHarness, failure: anyerror) !void {
        const operation = try std.fmt.allocPrint(h.frame, "verify-{s}", .{@errorName(failure)});
        const subject = try lookupUnknown(&h.service, h.frame, operation);
        var unknown = try h.service.task(h.frame, subject.task);
        defer unknown.deinit();
        const recovery_operation = try std.fmt.allocPrint(h.frame, "recover-{s}", .{
            @errorName(failure),
        });
        const accepted = try h.service.reconcile(
            h.frame,
            recovery_operation,
            subject.task,
            unknown.value.revision,
            subject.occurrence,
            subject.attempt,
            .lookup,
        );
        const selected = (try h.service.pump(h.frame)).work;
        const before_failure = h.namespace.store.head;
        try std.testing.expectError(
            failure,
            h.service.acquire(h.frame, selected, @errorName(failure)),
        );
        try std.testing.expectEqualDeep(before_failure, h.namespace.store.head);
        try std.testing.expect(h.namespace.store.fenced);
        try std.testing.expect(h.service.attempts.idle());
        try h.closeOwner();
        try h.openNamespace();
        // Before owner recovery, the failed verification has committed no
        // completed outcome. Reopen subsequently records interruption, never
        // evidence rejection or an automatic replacement lookup.
        var retained = try protean.contracts.decodeOwned(
            LookupState.Reconciliation,
            h.frame,
            (try h.namespace.store.recordBytes(
                h.frame,
                "reconciliation",
                accepted.receipt.reconciliation.?,
                subject.task,
            )).?,
        );
        defer retained.deinit();
        try std.testing.expect(retained.value.outcome == .pending);
        try h.openService();
        try h.restoredVerificationFailure(subject, &unknown, recovery_operation, accepted);
    }

    fn verificationFailures(h: *ReceiptLookupHarness) !void {
        for (LookupFixture.verification_failures) |failure| {
            try h.verificationFailure(failure);
        }
        try std.testing.expectEqual(2, h.fixture.calls.load(.acquire));
    }

    fn fencedLookup(h: *ReceiptLookupHarness) !void {
        const fenced = try lookupUnknown(&h.service, h.frame, "fenced-original");
        var fenced_task = try h.service.task(h.frame, fenced.task);
        defer fenced_task.deinit();
        const fenced_admission = try h.service.reconcile(
            h.frame,
            "fenced-lookup",
            fenced.task,
            fenced_task.value.revision,
            fenced.occurrence,
            fenced.attempt,
            .lookup,
        );
        const fenced_work = (try h.service.pump(h.frame)).work;
        const sealed = h.namespace.store.head;
        const worker = h.worker.?;
        const probe = &h.lookup_probe;
        worker.send_probe = probe;
        h.original_work = fenced_work;
        try worker.start(fenced_work, &h.service, null);
        defer probe.proceed.set(h.io);
        try probe.before.waitTimeout(h.io, SendHandoff.timeout);
        h.namespace.store.fence();
        probe.proceed.set(h.io);
        try awaitLookup(h.io, worker);
        worker.send_probe = null;
        defer expectCleanup(worker.release());
        try std.testing.expectError(
            error.StorageUnavailable,
            h.service.acquire(h.frame, fenced_work, "late evidence"),
        );
        try std.testing.expectEqualDeep(sealed, h.namespace.store.head);
        try std.testing.expectEqual(2, h.fixture.calls.load(.acquire));
        try std.testing.expect(!worker.invoked);
        try std.testing.expectEqual(error.StorageUnavailable, worker.failure.?);
        try h.closeOwner();
        try h.openNamespace();
        try h.openService();
        var abandoned = try h.service.reconciliation(
            h.frame,
            fenced.task,
            fenced_admission.receipt.reconciliation.?,
        );
        defer abandoned.deinit();
        try std.testing.expect(
            abandoned.value.outcome == .unresolved and
                abandoned.value.outcome.unresolved == .interrupted,
        );
        try std.testing.expectError(
            error.StaleOccurrence,
            h.service.acquire(h.frame, fenced_work, "late evidence"),
        );
        const available = try h.service.recoveryAvailability(h.frame, fenced.task);
        try std.testing.expectEqual(fenced.attempt, available.?.attempt);
        try std.testing.expectEqual(fenced.occurrence, available.?.occurrence);
    }

    fn invalidCaptureEvidence(h: *ReceiptLookupHarness, malformed_work: native.tasks.Work) ![]u8 {
        var malformed_record = try protean.contracts.decodeOwned(
            LookupState.Reconciliation,
            h.frame,
            malformed_work.recovery.?.body,
        );
        defer malformed_record.deinit();
        var malformed_request = try protocol.decode(
            protocol.Request,
            h.frame,
            malformed_work.request,
        );
        defer malformed_request.deinit();
        return LookupFixture.receiptValue(
            h.frame,
            native.registry.RecoveryInput.fromReconciliation(
                malformed_record.value,
                malformed_request.value.request_identity,
                true,
            ),
            .capture,
            98,
        );
    }

    fn retryMalformedCapture(
        h: *ReceiptLookupHarness,
        malformed: native.tasks.Work,
        malformed_admission: native.tasks.Admission,
        rejected_capture: anytype,
    ) !void {
        var retained_capture = try h.service.reconciliation(
            h.frame,
            malformed.task,
            malformed_admission.receipt.reconciliation.?,
        );
        defer retained_capture.deinit();
        try std.testing.expectEqualDeep(
            rejected_capture.value.outcome,
            retained_capture.value.outcome,
        );
        var retry_capture = try h.service.task(h.frame, malformed.task);
        defer retry_capture.deinit();
        _ = try h.service.resumeTask(
            h.frame,
            "retry-invalid-capture",
            malformed.task,
            retry_capture.value.revision,
        );
        try std.testing.expect(try h.service.pump(h.frame) == .waiting);
        var still_unsettled = try h.service.task(h.frame, malformed.task);
        defer still_unsettled.deinit();
        try std.testing.expectEqual(0, still_unsettled.value.inference_output_tokens);
        try std.testing.expectEqual(1, still_unsettled.value.inference_attempts);
        _ = try h.namespace.store.auditRetention(h.handlers, h.application.image_identity);
    }

    fn malformedCapture(h: *ReceiptLookupHarness) !void {
        // Authentication does not certify interpretation. Retain the authentic
        // bytes and admission even when the original interpreter rejects them.
        const malformed = try lookupUnknown(&h.service, h.frame, "authentic-invalid-capture");
        var malformed_task = try h.service.task(h.frame, malformed.task);
        defer malformed_task.deinit();
        const malformed_admission = try h.service.reconcile(
            h.frame,
            "lookup-invalid-capture",
            malformed.task,
            malformed_task.value.revision,
            malformed.occurrence,
            malformed.attempt,
            .lookup,
        );
        const malformed_work = (try h.service.pump(h.frame)).work;
        const malformed_evidence = try h.invalidCaptureEvidence(malformed_work);
        try h.service.acquire(h.frame, malformed_work, malformed_evidence);
        try std.testing.expect(try h.service.pump(h.frame) == .waiting);
        var rejected_capture = try h.service.reconciliation(
            h.frame,
            malformed.task,
            malformed_admission.receipt.reconciliation.?,
        );
        defer rejected_capture.deinit();
        try std.testing.expect(
            rejected_capture.value.outcome == .capture_admitted and
                rejected_capture.value.provenance == .authentic,
        );
        const rejected_archive = try std.fmt.allocPrint(h.frame, "{s}/authentic-invalid.agnx", .{
            h.directory,
        });
        _ = try h.service.exportCheckpoint(h.frame, malformed.task, rejected_archive);
        try h.closeOwner();
        try h.openNamespace();
        try h.openService();
        try h.retryMalformedCapture(malformed, malformed_admission, &rejected_capture);
    }

    fn preparePublication(
        h: *ReceiptLookupHarness,
        stage: LookupPublicationStage,
        subject: native.tasks.Work,
        revision: u64,
        operation_id: []const u8,
    ) !LookupFaultWork {
        var recovery_id: ?LookupState.Digest = null;
        var selected: ?native.tasks.Work = null;
        var acquired: ?[]const u8 = null;
        if (stage != .admission) {
            const accepted = try h.service.reconcile(
                h.frame,
                operation_id,
                subject.task,
                revision,
                subject.occurrence,
                subject.attempt,
                .lookup,
            );
            recovery_id = accepted.receipt.reconciliation.?;
            selected = (try h.service.pump(h.frame)).work;
            var record = try protean.contracts.decodeOwned(
                LookupState.Reconciliation,
                h.frame,
                selected.?.recovery.?.body,
            );
            defer record.deinit();
            var request = try protocol.decode(protocol.Request, h.frame, selected.?.request);
            defer request.deinit();
            acquired = try LookupFixture.receipt(
                h.frame,
                native.registry.RecoveryInput.fromReconciliation(
                    record.value,
                    request.value.request_identity,
                    true,
                ),
                .capture,
            );
            if (stage == .settlement) try h.service.acquire(h.frame, selected.?, acquired.?);
        }
        return .{ .recovery_id = recovery_id, .selected = selected, .acquired = acquired };
    }

    fn installPublicationFault(
        h: *ReceiptLookupHarness,
        stage: LookupPublicationStage,
        fault: LookupPublicationFault,
    ) !void {
        const seal_failure = fault == .seal;
        if (seal_failure) {
            try h.temporary.dir.hardLink(
                "lookup/seal",
                h.temporary.dir,
                "lookup/seal.link",
                h.io,
                .{},
            );
        } else if (fault == .commit) {
            // A deferred foreign-key violation permits every statement
            // and fails the actual COMMIT. The temporary trigger affects
            // only this connection; its insert rolls back with the operation.
            // Use a declared deferred constraint: read-snapshot rollback
            // during admission resets PRAGMA defer_foreign_keys.
            try h.namespace.store.database.exec(
                \\CREATE TEMP TABLE recovery_parent(id INTEGER PRIMARY KEY);
                \\CREATE TEMP TABLE recovery_child(parent INTEGER REFERENCES recovery_parent(id) DEFERRABLE INITIALLY DEFERRED);
            );
            if (stage == .admission) {
                try h.namespace.store.database.exec(
                    \\CREATE TEMP TRIGGER recovery_commit_failure AFTER INSERT ON operations BEGIN
                    \\INSERT INTO recovery_child VALUES(1);
                    \\END;
                );
            } else try h.namespace.store.database.exec(
                \\CREATE TEMP TRIGGER recovery_commit_failure AFTER UPDATE OF body ON records WHEN NEW.kind='reconciliation' BEGIN
                \\INSERT INTO recovery_child VALUES(1);
                \\END;
            );
        } else try h.namespace.store.database.exec("PRAGMA query_only=ON;");
    }

    fn assertPublicationFailure(
        h: *ReceiptLookupHarness,
        stage: LookupPublicationStage,
        fault: LookupPublicationFault,
        subject: native.tasks.Work,
        revision: u64,
        operation_id: []const u8,
        work: LookupFaultWork,
    ) !void {
        const expected_error = switch (fault) {
            .write => error.StorageUnavailable,
            .commit => error.Constraint,
            .seal => error.UnsafeStatePath,
        };
        switch (stage) {
            .admission => try std.testing.expectError(
                expected_error,
                h.service.reconcile(
                    h.frame,
                    operation_id,
                    subject.task,
                    revision,
                    subject.occurrence,
                    subject.attempt,
                    .lookup,
                ),
            ),
            .capture => try std.testing.expectError(
                expected_error,
                h.service.acquire(h.frame, work.selected.?, work.acquired.?),
            ),
            .settlement => try std.testing.expectError(expected_error, h.service.pump(h.frame)),
        }
        try std.testing.expect(h.service.attempts.idle());
    }

    fn publicationHead(
        h: *ReceiptLookupHarness,
        fault: LookupPublicationFault,
        previous_head: anytype,
    ) !void {
        const seal_failure = fault == .seal;
        if (seal_failure) {
            try std.testing.expectEqual(
                previous_head.generation + 1,
                h.namespace.store.head.generation,
            );
            try std.testing.expect(h.namespace.store.fenced);
            try std.testing.expectError(error.StorageUnavailable, h.service.pump(h.frame));
            try h.temporary.dir.deleteFile(h.io, "lookup/seal.link");
        } else {
            try std.testing.expectEqualDeep(previous_head, h.namespace.store.head);
            if (fault == .commit) {
                try std.testing.expect(h.namespace.store.fenced);
                try std.testing.expectError(error.StorageUnavailable, h.service.pump(h.frame));
            } else try h.namespace.store.database.exec("PRAGMA query_only=OFF;");
        }
    }

    fn restoredOccurrence(
        h: *ReceiptLookupHarness,
        subject: native.tasks.Work,
        settled_reply: bool,
        captured_reply: bool,
    ) !void {
        const occurrence_bytes = (try h.namespace.store.recordBytes(
            h.frame,
            "occurrence",
            subject.occurrence,
            subject.task,
        )).?;
        var restored_occurrence = try protean.contracts.decodeOwned(
            native.testing.occurrence.Occurrence,
            h.frame,
            occurrence_bytes,
        );
        defer restored_occurrence.deinit();
        if (settled_reply) {
            try std.testing.expect(restored_occurrence.value.state == .settled_reply);
        } else if (captured_reply) {
            try std.testing.expect(restored_occurrence.value.state == .captured);
        } else try std.testing.expect(restored_occurrence.value.state == .unknown);
    }

    fn restoredReconciliation(
        h: *ReceiptLookupHarness,
        stage: LookupPublicationStage,
        fault: LookupPublicationFault,
        subject: native.tasks.Work,
        revision: u64,
        operation_id: []const u8,
        work: LookupFaultWork,
        settled_reply: bool,
        captured_reply: bool,
    ) !void {
        const seal_failure = fault == .seal;
        const replay = try h.service.reconcile(
            h.frame,
            operation_id,
            subject.task,
            revision,
            subject.occurrence,
            subject.attempt,
            .lookup,
        );
        try std.testing.expectEqual(stage != .admission or seal_failure, replay.replayed);
        if (work.recovery_id) |saved_id| try std.testing.expectEqualSlices(
            u8,
            &saved_id,
            &replay.receipt.reconciliation.?,
        );
        var restored_recovery = try h.service.reconciliation(
            h.frame,
            subject.task,
            replay.receipt.reconciliation.?,
        );
        defer restored_recovery.deinit();
        if (settled_reply) {
            try std.testing.expect(restored_recovery.value.outcome == .reply_settled);
        } else if (captured_reply) {
            try std.testing.expect(restored_recovery.value.outcome == .capture_admitted);
        } else if (replay.replayed) {
            try std.testing.expect(
                restored_recovery.value.outcome == .unresolved and
                    restored_recovery.value.outcome.unresolved == .interrupted,
            );
        } else {
            // The failed pre-commit admission left no receipt or work.
            // Its explicit retry is the first admitted lookup.
            try std.testing.expect(restored_recovery.value.outcome == .pending);
            try h.service.notSent(h.frame, (try h.service.pump(h.frame)).work);
        }
    }

    fn restoredPublication(
        h: *ReceiptLookupHarness,
        stage: LookupPublicationStage,
        fault: LookupPublicationFault,
        subject: native.tasks.Work,
        subject_task: anytype,
        operation_id: []const u8,
        work: LookupFaultWork,
    ) !void {
        const seal_failure = fault == .seal;
        try std.testing.expect(try h.service.pump(h.frame) == .idle);
        var restored_task = try h.service.task(h.frame, subject.task);
        defer restored_task.deinit();
        try std.testing.expectEqual(
            subject_task.value.inference_attempts,
            restored_task.value.inference_attempts,
        );
        try std.testing.expectEqual(
            subject_task.value.inference_request_bytes,
            restored_task.value.inference_request_bytes,
        );
        const settled_reply = stage == .settlement and seal_failure;
        const captured_reply = stage == .settlement or (stage == .capture and seal_failure);
        try std.testing.expectEqual(
            @as(u64, if (settled_reply) 7 else 0),
            restored_task.value.inference_output_tokens,
        );
        try h.restoredOccurrence(subject, settled_reply, captured_reply);
        try h.restoredReconciliation(
            stage,
            fault,
            subject,
            subject_task.value.revision,
            operation_id,
            work,
            settled_reply,
            captured_reply,
        );
        _ = try h.namespace.store.auditRetention(h.handlers, h.application.image_identity);
        try std.testing.expectEqual(2, h.fixture.calls.load(.acquire));
    }

    fn publicationFault(
        h: *ReceiptLookupHarness,
        stage: LookupPublicationStage,
        fault: LookupPublicationFault,
    ) !void {
        const label = try std.fmt.allocPrint(h.frame, "{s}-{s}", .{
            @tagName(stage),
            @tagName(fault),
        });
        const subject = try lookupUnknown(&h.service, h.frame, label);
        var subject_task = try h.service.task(h.frame, subject.task);
        defer subject_task.deinit();
        const operation_id = try std.fmt.allocPrint(h.frame, "lookup-{s}", .{label});
        const work = try h.preparePublication(
            stage,
            subject,
            subject_task.value.revision,
            operation_id,
        );
        const previous_head = h.namespace.store.head;
        try h.installPublicationFault(stage, fault);
        try h.assertPublicationFailure(
            stage,
            fault,
            subject,
            subject_task.value.revision,
            operation_id,
            work,
        );
        try h.publicationHead(fault, previous_head);
        try h.closeOwner();
        try h.openNamespace();
        try h.openService();
        try h.restoredPublication(stage, fault, subject, &subject_task, operation_id, work);
    }

    fn publicationFaults(h: *ReceiptLookupHarness) !void {
        for ([_]LookupPublicationStage{ .admission, .capture, .settlement }) |stage| {
            for ([_]LookupPublicationFault{ .write, .commit, .seal }) |fault| {
                try h.publicationFault(stage, fault);
            }
        }
    }
};

test "controller microprogress preserves park import and cancellation without a guest cut" {
    try law(microprogressLaw());
}

fn microprogressLaw() !void {
    try controllerMicroprogress(false);
}

test "controller outer capsule moves without compatibility acquiring an execution obligation" {
    try law(outerCapsuleLaw());
}

fn outerCapsuleLaw() !void {
    try controllerMicroprogress(true);
}

test "resident computation yields to queued peers at a cut or eight bounded owner turns" {
    try law(residentYieldLaw());
}

fn residentYieldLaw() !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try fixture.initImageWithLength(4096);
    try fixture.initApplication();
    try fixture.initPaths();
    try fixture.initOwner();
    try std.testing.expectEqual(.core, fixture.launch.witness().realization());
    const first = try fixture.service.submit(fixture.frame, "resident-first", 10);
    const peer = try fixture.service.submit(fixture.frame, "resident-peer", 20);
    try handRoot(&fixture, first.receipt.task);
    var retained_turns: u32 = 0;
    for (0..8) |turn| {
        try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
        try std.testing.expectEqual(first.receipt.task, fixture.service.residents.active.?.task);
        retained_turns += 1;
        if (fixture.service.residents.active.?.root_control == null or
            fixture.service.residents.active.?.driver.root.awaitingPublication()) break;
        if (turn == 0) _ = try fixture.service.submit(fixture.frame, "resident-newcomer", 30);
    }
    try std.testing.expect(retained_turns > 1);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(peer.receipt.task, fixture.service.residents.active.?.task);
    _ = try fixture.service.requestCancel(
        fixture.frame,
        "resident-cancel",
        first.receipt.task,
        "stop",
    );
    var cancelled = try fixture.service.task(fixture.frame, first.receipt.task);
    defer cancelled.deinit();
    try std.testing.expect(cancelled.value.cancellation != null);
}

fn controllerMicroprogress(comptime moving: bool) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = moving };
    defer fixture.deinit();
    try fixture.initImage();
    try fixture.initApplication();
    try fixture.initPaths();
    try fixture.initOwner();
    try std.testing.expectEqual(.core, fixture.launch.witness().realization());
    try fixture.captureProgress();
    try fixture.forgeRootOperation();
    try fixture.configurePlacement();
    try fixture.exportOwner();
    try fixture.importOwner();
    try fixture.admitTransfer();
    try fixture.cancelProgress();
    if (moving) return;
    try fixture.retryPublication();
    try fixture.lostPublication();
    try fixture.deferredPublications();
}

const microprogress_pace: u64 = 16384;

const ControllerMicroprogressFixture = struct {
    const p = native.placement;
    moving: bool,
    a: std.mem.Allocator = std.testing.allocator,
    io: std.Io = std.testing.io,
    arena: std.heap.ArenaAllocator = undefined,
    frame: std.mem.Allocator = undefined,
    image: []u8 = undefined,
    admitted: *horos.data.program_image.Admitted = undefined,
    manifest: []u8 = undefined,
    assets: native.discovery.Assets = undefined,
    application: native.discovery.Application = undefined,
    handlers: native.Registry = undefined,
    profile: native.tasks.Profile = undefined,
    launch: Launch = .{ .selection = .core, .pace = microprogress_pace },
    temporary: std.testing.TmpDir = undefined,
    path_buffer: [4096]u8 = undefined,
    length: usize = undefined,
    path: []u8 = undefined,
    copy_path: []u8 = undefined,
    bundle: []u8 = undefined,
    destination_identity: [32]u8 = undefined,
    completed_path: []u8 = undefined,
    completed_destination_identity: [32]u8 = undefined,
    namespace: native.Namespace = undefined,
    namespace_live: bool = false,
    service: native.tasks.Service(FairTypes) = undefined,
    service_live: bool = false,
    submitted: native.tasks.Admission = undefined,
    original: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    partial: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    root_record: protean.contracts.Decoded(native.testing.state.RootOperation) = undefined,
    root_original: native.testing.state.RootOperation = undefined,
    source_key: std.crypto.sign.Ed25519.KeyPair = undefined,
    destination_key: std.crypto.sign.Ed25519.KeyPair = undefined,
    source_site: p.Site = undefined,
    destination_site: p.Site = undefined,
    subject: p.Subject = undefined,
    compatibility: p.Compatibility = undefined,
    resources: [32]u8 = undefined,
    source_peer: p.Peer = undefined,
    destination_peer: p.Peer = undefined,
    source_config: p.Configuration = undefined,
    destination_config: p.Configuration = undefined,
    offer: ?p.Signed(p.Offer) = undefined,
    destination: native.Namespace = undefined,
    failing: std.testing.FailingAllocator = undefined,
    destination_profile: native.tasks.Profile = undefined,
    destination_launch: Launch = .{ .pace = microprogress_pace },
    imported: native.tasks.Service(FairTypes) = undefined,
    restored: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    retry: native.tasks.Admission = undefined,
    retried: protean.contracts.Decoded(native.testing.state.Task) = undefined,
    arena_live: bool = false,
    admitted_live: bool = false,
    application_live: bool = false,
    handlers_live: bool = false,
    temporary_live: bool = false,
    original_live: bool = false,
    partial_live: bool = false,
    root_record_live: bool = false,
    destination_live: bool = false,
    imported_live: bool = false,
    restored_live: bool = false,
    retried_live: bool = false,

    source_peers: [1]p.Peer = undefined,
    destination_peers: [1]p.Peer = undefined,
    completed_peers: [1]p.Peer = undefined,
    completed_source_config: p.Configuration = undefined,

    fn initImage(self: *ControllerMicroprogressFixture) !void {
        try self.initImageWithLength(256);
    }

    fn initImageWithLength(self: *ControllerMicroprogressFixture, comptime length: usize) !void {
        self.arena = std.heap.ArenaAllocator.init(self.a);
        self.arena_live = true;
        self.frame = self.arena.allocator();
        const Long = struct {
            pub fn emit(c: protean.Context) !horos.source.Module {
                const b = c.builder;
                const number = try b.scalar(u32);
                const entry = try b.declare(&.{number}, number, &.{}, &.{});
                var result = try b.reference(b.parameter(entry, 0));
                for (0..length) |_| result = try b.primitive(
                    number,
                    .integer_bit_xor,
                    &.{ result, try b.constant(u32, 1) },
                    0,
                );
                try b.define(entry, try b.pure(result));
                return b.module(entry, try b.scalar(void));
            }
        };
        var compiled = try protean.compile(
            self.a,
            protean.system(.{
                .InitialArgs = u32,
                .Result = u32,
                .Failure = void,
                .application = Long,
            }),
        );
        defer compiled.deinit();
        self.image = try self.frame.alloc(
            u8,
            try horos.data.program_image.encodedLength(compiled.image()),
        );
        _ = try horos.data.program_image.encode(self.a, compiled.image(), self.image);
        self.admitted = try horos.data.program_image.Admitted.decode(self.a, self.image);
        self.admitted_live = true;
        self.manifest = try ownerManifest(
            self.frame,
            self.image,
            self.admitted.identity(),
            "controller-microprogress",
        );
        self.assets = .{
            .image = self.image,
            .application = "controller-microprogress",
            .manifest = self.manifest,
        };
    }

    fn initApplication(self: *ControllerMicroprogressFixture) !void {
        self.application = .{
            .arena = .init(self.a),
            .metadata = .null,
            .manifest = .null,
            .manifest_id = "unit",
            .image = .of(self.image),
            .image_identity = self.admitted.identity(),
        };
        self.application_live = true;
        self.application.manifest = (try native.json.parse(
            self.application.arena.allocator(),
            self.manifest,
            .{},
        )).value;
        self.handlers = try native.Registry.init(self.a, &.{});
        self.handlers_live = true;
        self.profile = .{ .id = "offline", .runtime_identity = @splat(
            42,
        ), .bytes = "controller-profile", .authority = .{
            .grants = &.{},
            .principal = "test",
            .tenant = "test",
        } };
    }

    fn initPaths(self: *ControllerMicroprogressFixture) !void {
        self.temporary = std.testing.tmpDir(.{});
        self.temporary_live = true;
        self.path_buffer = undefined;
        self.length = try self.temporary.dir.realPath(self.io, &self.path_buffer);
        self.path = try std.fmt.allocPrint(
            self.frame,
            "{s}/source",
            .{self.path_buffer[0..self.length]},
        );
        self.copy_path = try std.fmt.allocPrint(
            self.frame,
            "{s}/copy",
            .{self.path_buffer[0..self.length]},
        );
        self.bundle = try std.fmt.allocPrint(
            self.frame,
            "{s}/outer.bundle",
            .{self.path_buffer[0..self.length]},
        );
        var initial_destination = try native.Namespace.open(self.a, self.io, self.copy_path);
        self.destination_identity = initial_destination.identity;
        try initial_destination.close();
        self.completed_path = try std.fmt.allocPrint(self.frame, "{s}/completed-copy", .{
            self.path_buffer[0..self.length],
        });
        self.completed_destination_identity = if (!self.moving) identity: {
            var completed_destination = try native.Namespace.open(
                self.a,
                self.io,
                self.completed_path,
            );
            const result = completed_destination.identity;
            try completed_destination.close();
            break :identity result;
        } else self.destination_identity;
    }

    fn initOwner(self: *ControllerMicroprogressFixture) !void {
        self.namespace = try native.Namespace.open(self.a, self.io, self.path);
        self.namespace_live = true;
        try self.launch.roots(self.a, self.application.image, &self.profile);
        self.service = try native.tasks.Service(FairTypes).init(
            self.a,
            self.io,
            &self.namespace,
            self.assets,
            &self.application,
            self.handlers,
            self.profile,
        );
        self.service_live = true;
    }

    fn captureProgress(self: *ControllerMicroprogressFixture) !void {
        self.submitted = try self.service.submit(self.frame, "long-controller", 10);
        self.original = try self.service.task(self.frame, self.submitted.receipt.task);
        self.original_live = true;
        try handRoot(self, self.submitted.receipt.task);
        try std.testing.expectEqual(.progressed, try self.service.pump(self.frame));
        self.partial = try self.service.task(self.frame, self.submitted.receipt.task);
        self.partial_live = true;
        try std.testing.expectEqual(
            self.original.value.execution_revision,
            self.partial.value.execution_revision,
        );
        try std.testing.expectEqualDeep(
            self.original.value.checkpoint,
            self.partial.value.checkpoint,
        );
        try self.service.park(self.frame);
        const root_rows = try self.namespace.store.archiveIndex(
            self.frame,
            self.submitted.receipt.task,
            .{ .digest = @splat(0), .bytes = 0 },
        );
        var outer_ref: ?@TypeOf(self.original.value.checkpoint) = null;
        for (root_rows.records.items) |row| if (row.kind == .root_operation) {
            outer_ref = row.body;
        };
        try std.testing.expect(outer_ref != null);
        const root_bytes = try self.namespace.store.object(self.frame, outer_ref.?, null);
        self.root_record = try protean.contracts.decodeOwned(
            native.testing.state.RootOperation,
            self.frame,
            root_bytes,
        );
        self.root_record_live = true;
        self.root_original = self.root_record.value;
        try std.testing.expect(self.root_original.pending != null);
    }

    fn forgeRootOperation(self: *ControllerMicroprogressFixture) !void {
        for (0..3) |mutation| {
            var forged = self.root_original;
            try self.namespace.store.begin();
            if (mutation == 0) {
                forged.pending.?.control = try self.namespace.store.putObject(
                    try protean.contracts.encodeOwned(protocol.Control, self.frame, .resume_yield),
                );
            } else if (mutation == 1) {
                forged.pending.?.guest_quantum += 1;
            } else {
                forged.pending.?.dependencies.items = &.{};
            }
            try self.namespace.store.putTurnRecord(
                native.testing.state.RootOperation,
                "root_operation",
                forged.id,
                forged.task,
                forged,
            );
            try self.namespace.commit("test.forge-controller-operation");
            try std.testing.expectError(
                error.InvalidArchive,
                self.service.exportCheckpoint(self.frame, self.submitted.receipt.task, self.bundle),
            );
            try self.namespace.store.begin();
            try self.namespace.store.putTurnRecord(
                native.testing.state.RootOperation,
                "root_operation",
                self.root_original.id,
                self.root_original.task,
                self.root_original,
            );
            try self.namespace.commit("test.restore-controller-operation");
        }
    }

    fn configurePlacement(self: *ControllerMicroprogressFixture) !void {
        self.source_key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(31));
        self.destination_key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(
            @splat(32),
        );
        self.source_site = .{
            .key = self.source_key.public_key.bytes,
            .namespace = self.namespace.identity,
        };
        self.destination_site = .{
            .key = self.destination_key.public_key.bytes,
            .namespace = self.destination_identity,
        };
        self.subject = .{ .task = self.submitted.receipt.task };
        try std.testing.expect(self.service.residents.active == null);
        self.compatibility = try self.service.placementCompatibility(self.frame, self.subject);
        try std.testing.expect(self.service.residents.active == null);
        self.resources = try self.profile.resourceIdentity(
            self.frame,
            self.application.image_identity,
        );
        const Allow = struct {
            fn disclose(
                _: *anyopaque,
                _: p.Subject,
                _: []const native.testing.state.Reference,
            ) !void {}
        };
        self.source_peer = .{
            .name = "source",
            .site = self.source_site,
            .native_build = self.profile.runtime_identity,
            .compatibility = self.compatibility,
            .resource_binding = self.resources,
            .disclosure_policy = @splat(33),
            .context = undefined,
            .disclose = Allow.disclose,
        };
        self.destination_peer = .{
            .name = "destination",
            .site = self.destination_site,
            .native_build = self.profile.runtime_identity,
            .compatibility = self.compatibility,
            .resource_binding = self.resources,
            .disclosure_policy = @splat(33),
            .context = undefined,
            .disclose = Allow.disclose,
        };
        self.source_peers = .{self.source_peer};
        self.destination_peers = .{self.destination_peer};
        self.source_config = .{
            .signing_key = self.source_key,
            .peers = &self.destination_peers,
        };
        self.destination_config = .{
            .signing_key = self.destination_key,
            .peers = &self.source_peers,
        };
    }

    fn exportOwner(self: *ControllerMicroprogressFixture) !void {
        self.offer = null;
        if (self.moving) {
            self.service.profile.placement = &self.source_config;
            _ = try self.service.requestCancel(
                self.frame,
                "cancel-before-controller-transfer",
                self.submitted.receipt.task,
                "interrupted",
            );
            const cut = try self.service.placementCut(self.frame, self.subject);
            try std.testing.expect(cut.outer != null);
            _ = try self.service.placementFreeze(
                self.frame,
                self.subject,
                "destination",
                cut,
                @splat(34),
            );
            try std.testing.expect(try self.service.shutdownIncomplete(self.frame));
            self.offer = try self.service.placementOffer(
                self.frame,
                self.subject,
                "destination",
                self.bundle,
            );
        } else _ = try self.service.exportCheckpoint(
            self.frame,
            self.submitted.receipt.task,
            self.bundle,
        );
        try self.service.close(self.frame);
        self.service_live = false;
        try self.namespace.close();
        self.namespace_live = false;
    }

    fn importOwner(self: *ControllerMicroprogressFixture) !void {
        self.destination = try native.Namespace.open(self.a, self.io, self.copy_path);
        self.destination_live = true;
        self.failing = std.testing.FailingAllocator.init(self.a, .{});
        self.destination_profile = self.profile;
        if (self.moving) self.destination_profile.placement = &self.destination_config;
        self.imported = try native.tasks.Service(FairTypes).init(
            self.failing.allocator(),
            self.io,
            &self.destination,
            self.assets,
            &self.application,
            self.handlers,
            self.destination_profile,
        );
        self.imported_live = true;
    }

    fn admitTransfer(self: *ControllerMicroprogressFixture) !void {
        if (self.moving) {
            const decision = try self.imported.placementAccept(
                self.frame,
                "outer-accept",
                "source",
                self.offer.?,
                self.bundle,
            );
            try std.testing.expect(decision.value.verdict == .accepted);
            var accepted_cut = self.offer.?.value.intent.cut;
            // Admission records its native receipt without advancing the guest.
            accepted_cut.control += 1;
            try std.testing.expectEqualDeep(
                accepted_cut,
                try self.imported.placementCut(self.frame, self.subject),
            );
        } else {
            _ = try self.imported.importCheckpoint(self.frame, "outer-import", self.bundle);
            try std.testing.expectError(
                error.CustodyNotLocal,
                self.imported.requestCancel(
                    self.frame,
                    "copy-cannot-cancel",
                    self.submitted.receipt.task,
                    "interrupted",
                ),
            );
            try self.closeDestination();
            try self.openDestination(self.path, self.destination_profile);
        }
    }

    fn cancelProgress(self: *ControllerMicroprogressFixture) !void {
        self.restored = try self.imported.task(self.frame, self.submitted.receipt.task);
        self.restored_live = true;
        try std.testing.expectEqualDeep(
            self.original.value.checkpoint,
            self.restored.value.checkpoint,
        );
        _ = try self.imported.requestCancel(
            self.frame,
            "cancel-during-physical-progress",
            self.submitted.receipt.task,
            "interrupted",
        );
        // Cancellation waits for the already accepted advance, then applies once.
        // The budget bounds this witness, not the lifetime of an admitted task.
        var completed = false;
        for (0..2048) |_| {
            try std.testing.expect(try self.imported.pump(self.frame) != .work);
            var current = try self.imported.task(self.frame, self.submitted.receipt.task);
            defer current.deinit();
            if (current.value.terminal()) {
                try std.testing.expectEqual(.cancelled, current.value.outcome_kind);
                try std.testing.expect(current.value.cancellation_applied);
                completed = true;
                break;
            }
        }
        try std.testing.expect(completed);
        _ = try self.imported.exportCheckpoint(
            self.frame,
            self.submitted.receipt.task,
            try std.fmt.allocPrint(
                self.frame,
                "{s}/cancelled.bundle",
                .{self.path_buffer[0..self.length]},
            ),
        );
    }

    fn retryPublication(self: *ControllerMicroprogressFixture) !void {
        self.retry = try self.imported.submit(self.frame, "retry-cut-publication", 12);
        try self.handImportedRoot(self.retry.receipt.task);
        try std.testing.expectEqual(.progressed, try self.imported.pump(self.frame));
        try std.testing.expect(self.imported.residents.active.?.root_control != null);
        try self.finishPhysicalCut();
        self.failing.fail_index = self.failing.alloc_index;
        self.failing.resize_fail_index = self.failing.resize_index;
        try std.testing.expectEqual(.progressed, try self.imported.pump(self.frame));
        try std.testing.expect(!self.destination.store.fenced);
        const id = self.retry.receipt.task;
        const refusal = (try rootRow(&self.destination, self.frame, id)).cut.?;
        try std.testing.expectEqual(.transient, refusal.class.?);
        try std.testing.expectEqualStrings("OutOfMemory", try refusal.@"error".text());
        self.failing.fail_index = std.math.maxInt(usize);
        self.failing.resize_fail_index = std.math.maxInt(usize);
        for (0..64) |_| {
            for (self.imported.runnable.items(.until)) |*until| until.* = 0;
            _ = try self.imported.pump(self.frame);
            var current = try self.imported.task(self.frame, id);
            defer current.deinit();
            if (current.value.execution_revision != 0) break;
        } else return error.TurnNotSettled;
        try std.testing.expect((try rootRow(&self.destination, self.frame, id)).cut == null);
        self.retried = try self.imported.task(self.frame, self.retry.receipt.task);
        self.retried_live = true;
        try std.testing.expectEqual(1, self.retried.value.execution_revision);
        if (self.imported.residents.active) |active| {
            try std.testing.expect(active.root_control == null);
            try std.testing.expect(!active.driver.root.awaitingPublication());
        }
    }

    fn lostPublication(self: *ControllerMicroprogressFixture) !void {
        for (0..256) |_| {
            if (try self.imported.pump(self.frame) == .idle) break;
        } else return error.TurnNotSettled;
        const lost = try self.imported.submit(self.frame, "lost-cut-publication", 12);
        const id = lost.receipt.task;
        try self.handImportedRoot(id);
        try self.finishPhysicalCut();
        defer evaluator.kosmos_refusals = .{};
        evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1 };
        try std.testing.expectEqual(.progressed, try self.imported.pump(self.frame));
        try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
        try std.testing.expect(!self.destination.store.fenced);
        try std.testing.expect(self.imported.residents.active == null);
        try self.imported.park(self.frame);
        const row = try rootRow(&self.destination, self.frame, id);
        try std.testing.expect(row.pending == null);
        try std.testing.expectEqual(.transient, row.cut.?.class.?);
        try self.closeDestination();
        try self.openDestination(self.path, self.destination_profile);
        var reopened = try self.imported.task(self.frame, id);
        defer reopened.deinit();
        try std.testing.expectEqual(0, reopened.value.execution_revision);
        const revision = reopened.value.revision;
        _ = try self.imported.resumeTask(self.frame, "lost-cut-resume", id, revision);
        for (0..64) |_| {
            var current = try self.imported.task(self.frame, id);
            defer current.deinit();
            if (current.value.execution_revision != 0) break;
            try std.testing.expect(try self.imported.pump(self.frame) != .idle);
        } else return error.TurnNotSettled;
        var published = try self.imported.task(self.frame, id);
        defer published.deinit();
        const retried = self.retried.value;
        try std.testing.expectEqual(retried.execution_revision, published.value.execution_revision);
        try std.testing.expectEqualDeep(retried.checkpoint, published.value.checkpoint);
        try std.testing.expectEqualDeep(retried.outcome, published.value.outcome);
        try std.testing.expect(!self.destination.store.fenced);
    }

    fn deferredPublications(self: *ControllerMicroprogressFixture) !void {
        for (0..3) |scenario| try self.deferredPublication(scenario);
    }

    fn deferredPublication(self: *ControllerMicroprogressFixture, scenario: usize) !void {
        try self.imported.park(self.frame);
        const operation_id = try std.fmt.allocPrint(
            self.frame,
            "deferred-root-{d}",
            .{scenario},
        );
        const deferred = try self.imported.submit(self.frame, operation_id, 14);
        const program = try self.buildDeferredProgram(scenario, deferred.receipt.task);
        try self.deferPhysicalPublication(deferred.receipt.task);
        var before = try self.imported.task(self.frame, deferred.receipt.task);
        defer before.deinit();
        if (scenario == 2) {
            try self.transferDeferred(deferred.receipt.task, before.value);
            return;
        }
        if (scenario == 0) try self.runDeferredChild(
            deferred.receipt.task,
            program.receipt.workspace.?,
        );
        try self.parkDeferred(scenario, deferred.receipt.task, before.value);
        try self.closeDestination();
        try self.openDestination(self.path, self.destination_profile);
        var reopened = try self.imported.task(self.frame, deferred.receipt.task);
        defer reopened.deinit();
        _ = try self.imported.resumeTask(
            self.frame,
            try std.fmt.allocPrint(self.frame, "deferred-resume-{d}", .{scenario}),
            deferred.receipt.task,
            reopened.value.revision,
        );
        try std.testing.expectEqual(.progressed, try self.imported.pump(self.frame));
        var published = try self.imported.task(self.frame, deferred.receipt.task);
        defer published.deinit();
        try std.testing.expectEqual(
            before.value.execution_revision + 1,
            published.value.execution_revision,
        );
        try std.testing.expect(!self.destination.store.fenced);
    }

    fn handImportedRoot(self: *ControllerMicroprogressFixture, task: [16]u8) !void {
        try handTurn(&self.imported, &self.destination, self.frame, task);
    }

    fn finishPhysicalCut(self: *ControllerMicroprogressFixture) !void {
        const root = self.imported.residents.active.?.driver.root;
        try std.testing.expect(!root.awaitingPublication());
        try self.launch.witness().finishCut(root);
        try std.testing.expect(root.awaitingPublication());
    }

    fn closeDestination(self: *ControllerMicroprogressFixture) !void {
        try self.imported.close(self.frame);
        self.imported_live = false;
        try self.destination.close();
        self.destination_live = false;
    }

    fn openDestination(
        self: *ControllerMicroprogressFixture,
        path: []const u8,
        profile: native.tasks.Profile,
    ) !void {
        self.destination = try native.Namespace.open(self.a, self.io, path);
        self.destination_live = true;
        self.imported = try native.tasks.Service(FairTypes).init(
            self.failing.allocator(),
            self.io,
            &self.destination,
            self.assets,
            &self.application,
            self.handlers,
            profile,
        );
        self.imported_live = true;
    }

    fn buildDeferredProgram(
        self: *ControllerMicroprogressFixture,
        scenario: usize,
        task: [16]u8,
    ) !native.tasks.Admission {
        var builder = horos.source.Builder.init(self.a);
        defer builder.deinit();
        const number = try builder.scalar(u32);
        const entry = try builder.declare(&.{number}, number, &.{}, &.{});
        try builder.define(
            entry,
            try builder.pure(try builder.reference(builder.parameter(entry, 0))),
        );
        const document = try native.source_records.encode(
            self.frame,
            builder.module(entry, try builder.scalar(void)),
        );
        var diagnostic: native.program_construction.Diagnostic = .{};
        return self.imported.workspaceBuild(
            self.frame,
            try std.fmt.allocPrint(self.frame, "deferred-build-{d}", .{scenario}),
            task,
            document,
            &diagnostic,
        );
    }

    fn deferPhysicalPublication(self: *ControllerMicroprogressFixture, task: [16]u8) !void {
        for (0..1024) |_| {
            if (self.imported.residents.active) |active|
                if (active.subject == .root and contracts.eql(active.task, task)) {
                    if (active.root_control != null) break;
                    try self.handImportedRoot(task);
                };
            try std.testing.expectEqual(.progressed, try self.imported.pump(self.frame));
        } else return error.TestUnexpectedResult;
        try self.finishPhysicalCut();
    }

    fn transferDeferred(
        self: *ControllerMicroprogressFixture,
        task: [16]u8,
        before: native.testing.state.Task,
    ) !void {
        self.completed_peers = .{self.destination_peer};
        self.completed_peers[0].site.namespace = self.completed_destination_identity;
        self.completed_source_config = .{
            .signing_key = self.source_key,
            .peers = &self.completed_peers,
        };
        self.imported.profile.placement = &self.completed_source_config;
        const moving_subject: p.Subject = .{ .task = task };
        const cut = try self.imported.placementCut(self.frame, moving_subject);
        try std.testing.expectEqual(before.execution_revision, cut.execution);
        try std.testing.expect(cut.outer != null);
        _ = try self.imported.placementFreeze(
            self.frame,
            moving_subject,
            "destination",
            cut,
            @splat(91),
        );
        const moved_path = try std.fmt.allocPrint(
            self.frame,
            "{s}/completed-outer.bundle",
            .{self.path_buffer[0..self.length]},
        );
        const moved_offer = try self.imported.placementOffer(
            self.frame,
            moving_subject,
            "destination",
            moved_path,
        );
        try std.testing.expectEqual(.idle, try self.imported.pump(self.frame));
        try self.closeDestination();
        try self.acceptDeferredTransfer(moving_subject, moved_offer, moved_path, before);
    }

    fn acceptDeferredTransfer(
        self: *ControllerMicroprogressFixture,
        moving_subject: p.Subject,
        moved_offer: p.Signed(p.Offer),
        moved_path: []const u8,
        before: native.testing.state.Task,
    ) !void {
        var receiver_profile = self.profile;
        receiver_profile.placement = &self.destination_config;
        try self.openDestination(self.completed_path, receiver_profile);
        const decision = try self.imported.placementAccept(
            self.frame,
            "completed-outer-accept",
            "source",
            moved_offer,
            moved_path,
        );
        try std.testing.expect(decision.value.verdict == .accepted);
        try std.testing.expectEqual(.idle, try self.imported.pump(self.frame));
        var admitted_task = try self.imported.task(self.frame, moving_subject.task);
        defer admitted_task.deinit();
        try std.testing.expectEqual(
            before.execution_revision,
            admitted_task.value.execution_revision,
        );
        _ = try self.imported.resumeTask(
            self.frame,
            "completed-outer-resume",
            moving_subject.task,
            admitted_task.value.revision,
        );
        try std.testing.expectEqual(.progressed, try self.imported.pump(self.frame));
        var received = try self.imported.task(self.frame, moving_subject.task);
        defer received.deinit();
        try std.testing.expectEqual(
            before.execution_revision + 1,
            received.value.execution_revision,
        );
        try std.testing.expect(!self.destination.store.fenced);
    }

    fn runDeferredChild(
        self: *ControllerMicroprogressFixture,
        task: [16]u8,
        program: [32]u8,
    ) !void {
        const child = try self.imported.workspaceStart(
            self.frame,
            "child-after-deferred-root",
            task,
            program,
            try protean.contracts.encodeOwned(u32, self.frame, 19),
            .{ .stop = .terminal, .continuation = .owner_scheduled },
        );
        var child_value = try self.imported.workspaceWork(
            self.frame,
            task,
            child.receipt.workspace.?,
        );
        defer child_value.deinit();
        try std.testing.expect(child_value.value.terminal());
    }

    fn parkDeferred(
        self: *ControllerMicroprogressFixture,
        scenario: usize,
        task: [16]u8,
        before: native.testing.state.Task,
    ) !void {
        try self.imported.park(self.frame);
        var parked = try self.imported.task(self.frame, task);
        defer parked.deinit();
        try std.testing.expectEqual(
            before.execution_revision,
            parked.value.execution_revision,
        );
        try std.testing.expectEqualDeep(before.checkpoint, parked.value.checkpoint);
        try std.testing.expectEqual(.parked, parked.value.schedule);
        try std.testing.expectEqual(.idle, try self.imported.pump(self.frame));
        _ = try self.imported.exportCheckpoint(
            self.frame,
            task,
            try std.fmt.allocPrint(self.frame, "{s}/deferred-{d}.bundle", .{
                self.path_buffer[0..self.length],
                scenario,
            }),
        );
    }

    fn deinit(self: *ControllerMicroprogressFixture) void {
        self.failing.fail_index = std.math.maxInt(usize);
        self.failing.resize_fail_index = std.math.maxInt(usize);
        if (self.retried_live) self.retried.deinit();
        if (self.restored_live) self.restored.deinit();
        if (self.imported_live) expectCleanup(self.imported.close(self.frame));
        self.destination_launch.close();
        if (self.destination_live) expectCleanup(self.destination.close());
        if (self.root_record_live) self.root_record.deinit();
        if (self.partial_live) self.partial.deinit();
        if (self.original_live) self.original.deinit();
        if (self.service_live) expectCleanup(self.service.close(self.frame));
        self.launch.close();
        if (self.namespace_live) expectCleanup(self.namespace.close());
        if (self.temporary_live) self.temporary.cleanup();
        if (self.handlers_live) self.handlers.deinit();
        if (self.application_live) self.application.deinit();
        if (self.admitted_live) self.admitted.deinit();
        if (self.arena_live) self.arena.deinit();
    }
};

const RealizationCut = struct {
    execution_revision: u64,
    checkpoint: [32]u8,
    outcome: [32]u8,
    outcome_kind: native.testing.state.Outcome,
    result: ?[32]u8,
    blocker: ?native.testing.state.Blocker,
    cancellation_applied: bool,
    occurrence: ?usize,
};

const RealizationRequest = struct {
    request: [32]u8,
    request_object: [32]u8,
    state: std.meta.Tag(native.testing.occurrence.State),
    replied: bool,
};

const RealizationTask = struct {
    id: [16]u8,
    cuts: std.ArrayList(RealizationCut) = .empty,
    occurrences: std.ArrayList([32]u8) = .empty,
    requests: std.ArrayList(RealizationRequest) = .empty,

    fn ordinal(self: *RealizationTask, a: std.mem.Allocator, id: [32]u8) !usize {
        for (self.occurrences.items, 0..) |item, index| {
            if (std.mem.eql(u8, &item, &id)) return index;
        }
        try self.occurrences.append(a, id);
        return self.occurrences.items.len - 1;
    }
};

const RealizationTranscript = struct {
    tasks: std.ArrayList(RealizationTask) = .empty,
    advances: usize = 0,
    outer_suspends: usize = 0,
    turns: usize = 0,

    const schema =
        \\CREATE TEMP TABLE realization_tasks(seq INTEGER PRIMARY KEY, body BLOB NOT NULL);
        \\CREATE TEMP TABLE realization_occurrences(seq INTEGER PRIMARY KEY, body BLOB NOT NULL);
        \\CREATE TEMP TABLE realization_labels(seq INTEGER PRIMARY KEY, generation INTEGER NOT NULL, label BLOB NOT NULL);
        \\CREATE TEMP TABLE realization_commits(seq INTEGER PRIMARY KEY, generation INTEGER NOT NULL, parent BLOB NOT NULL, head BLOB NOT NULL);
        \\CREATE TEMP TRIGGER realization_task_insert AFTER INSERT ON tasks BEGIN INSERT INTO realization_tasks(body) VALUES(NEW.body); END;
        \\CREATE TEMP TRIGGER realization_task_update AFTER UPDATE ON tasks BEGIN INSERT INTO realization_tasks(body) VALUES(NEW.body); END;
        \\CREATE TEMP TRIGGER realization_occurrence_insert AFTER INSERT ON records WHEN NEW.kind='occurrence' BEGIN INSERT INTO realization_occurrences(body) VALUES(NEW.body); END;
        \\CREATE TEMP TRIGGER realization_occurrence_update AFTER UPDATE ON records WHEN NEW.kind='occurrence' BEGIN INSERT INTO realization_occurrences(body) VALUES(NEW.body); END;
        \\CREATE TEMP TRIGGER realization_commit AFTER UPDATE ON meta BEGIN INSERT INTO realization_commits(generation,parent,head) VALUES(NEW.generation,NEW.parent,NEW.head); END;
    ;

    fn install(a: std.mem.Allocator, service: anytype, witness: *evaluator.Witness) !void {
        try installTrace(service.namespace);
        try observe(a, service, witness);
    }

    fn observe(a: std.mem.Allocator, service: anytype, witness: *evaluator.Witness) !void {
        const recorder = try a.create(native.testing.root_turns.Recorder);
        recorder.* = .{ .allocator = a, .store = &service.namespace.store };
        witness.observe(recorder.observer());
    }

    fn carry(
        carried: ?evaluator.Observer,
        to: anytype,
        witness: *evaluator.Witness,
    ) !void {
        try installTrace(to.namespace);
        const observer = carried orelse return error.UnobservedRootTurns;
        const Recorder = native.testing.root_turns.Recorder;
        const recorder: *Recorder = @ptrCast(@alignCast(observer.context));
        recorder.store = &to.namespace.store;
        witness.observe(observer);
    }

    fn collect(
        a: std.mem.Allocator,
        service: anytype,
        witness: *evaluator.Witness,
    ) !RealizationTranscript {
        const namespace = service.namespace;
        try namespace.barrier();
        var transcript: RealizationTranscript = .{};
        try transcript.collectTasks(a, namespace);
        try transcript.collectOccurrences(a, namespace);
        try transcript.collectCommits(namespace);
        transcript.turns = try expectDrivingFormsAgree(service, witness);
        try transcript.expectObserved(witness);
        try std.testing.expect(transcript.tasks.items.len != 0 and transcript.advances != 0);
        return transcript;
    }

    fn expectObserved(self: *const RealizationTranscript, witness: *evaluator.Witness) !void {
        const observer = witness.observer() orelse return error.UnobservedRootTurns;
        const Recorder = native.testing.root_turns.Recorder;
        const recorder: *Recorder = @ptrCast(@alignCast(observer.context));
        for (self.tasks.items) |item| {
            const cuts = item.cuts.items;
            if (cuts.len != 0 and cuts[0].execution_revision == 0)
                try expectAdmitted(recorder, item.id, cuts[0]);
            if (cuts.len < 2) continue;
            for (cuts[0 .. cuts.len - 1], cuts[1..]) |before, after| {
                if (after.execution_revision != before.execution_revision + 1) continue;
                if (recorded(recorder, item.id, before.execution_revision)) continue;
                std.debug.print("root turn {x} revision {d} committed without a handoff\n", .{
                    item.id,
                    before.execution_revision,
                });
                return error.UnderivedRootTurn;
            }
        }
    }

    fn recorded(
        recorder: *const native.testing.root_turns.Recorder,
        id: [16]u8,
        execution_revision: u64,
    ) bool {
        for (recorder.turns.items) |turn| {
            const derived = turn.derived;
            if (std.mem.eql(u8, &derived.task, &id) and !derived.admitted and
                derived.execution_revision == execution_revision) return true;
        }
        return false;
    }

    fn expectAdmitted(
        recorder: *const native.testing.root_turns.Recorder,
        id: [16]u8,
        first: RealizationCut,
    ) !void {
        for (recorder.turns.items) |turn| {
            if (!turn.derived.admitted or !std.mem.eql(u8, &turn.derived.task, &id)) continue;
            if (std.mem.eql(u8, &turn.checkpoint, &first.checkpoint) and
                std.mem.eql(u8, &turn.outcome, &first.outcome)) return;
            std.debug.print("root {x} admission published another cut than it stored\n", .{id});
            return error.UnderivedRootTurn;
        }
        std.debug.print("root {x} was admitted without an observed publication\n", .{id});
        return error.UnderivedRootTurn;
    }

    fn task(self: *RealizationTranscript, a: std.mem.Allocator, id: [16]u8) !*RealizationTask {
        for (self.tasks.items) |*item| if (std.mem.eql(u8, &item.id, &id)) return item;
        try self.tasks.append(a, .{ .id = id });
        return &self.tasks.items[self.tasks.items.len - 1];
    }

    fn collectTasks(
        self: *RealizationTranscript,
        a: std.mem.Allocator,
        namespace: *native.Namespace,
    ) !void {
        var query = try namespace.store.database.prepare(
            "SELECT o.body FROM realization_tasks t JOIN objects o ON o.digest=t.body " ++
                "ORDER BY t.seq",
            &.{},
        );
        defer query.deinit();
        while (try query.step() == .row) {
            const value = (try protean.contracts.decodeOwned(
                native.testing.state.Task,
                a,
                try query.bytes(0),
            )).value;
            const owner = try self.task(a, value.id);
            const cut: RealizationCut = .{
                .execution_revision = value.execution_revision,
                .checkpoint = value.checkpoint.digest,
                .outcome = value.outcome.digest,
                .outcome_kind = value.outcome_kind,
                .result = if (value.result) |result| result.digest else null,
                .blocker = value.blocker,
                .cancellation_applied = value.cancellation_applied,
                .occurrence = if (value.current_occurrence) |id| try owner.ordinal(a, id) else null,
            };
            const cuts = owner.cuts.items;
            if (cuts.len == 0 or !contracts.eql(cuts[cuts.len - 1], cut))
                try owner.cuts.append(a, cut);
        }
    }

    fn collectOccurrences(
        self: *RealizationTranscript,
        a: std.mem.Allocator,
        namespace: *native.Namespace,
    ) !void {
        var query = try namespace.store.database.prepare(
            "SELECT o.body FROM realization_occurrences r JOIN objects o ON o.digest=r.body " ++
                "ORDER BY r.seq",
            &.{},
        );
        defer query.deinit();
        while (try query.step() == .row) {
            const value = (try protean.contracts.decodeOwned(
                native.testing.occurrence.Occurrence,
                a,
                try query.bytes(0),
            )).value;
            try std.testing.expect(value.work == null and value.residual == null);
            const owner = try self.task(a, value.task);
            const index = try owner.ordinal(a, value.id);
            while (owner.requests.items.len <= index) try owner.requests.append(a, .{
                .request = @splat(0),
                .request_object = @splat(0),
                .state = .ready,
                .replied = false,
            });
            owner.requests.items[index] = .{
                .request = value.request,
                .request_object = value.request_object.digest,
                .state = std.meta.activeTag(value.state),
                .replied = switch (value.state) {
                    .settled_reply => true,
                    .admitted => |admitted| admitted == .reply,
                    else => false,
                },
            };
        }
    }

    fn installTrace(namespace: *native.Namespace) !void {
        try namespace.barrier();
        try namespace.store.database.exec(schema);
        namespace.store.observe_transition = recordTransition;
    }

    const Store = @FieldType(native.Namespace, "store");

    fn recordTransition(store: *Store, transition: []const u8) !void {
        try store.database.run("INSERT INTO realization_labels(generation,label) VALUES(?,?)", &.{
            .{ .integer = @intCast(store.head.generation + 1) },
            .{ .blob = transition },
        });
    }

    fn collectCommits(self: *RealizationTranscript, namespace: *native.Namespace) !void {
        var query = try namespace.store.database.prepare(
            "SELECT generation, parent, head FROM realization_commits ORDER BY seq",
            &.{},
        );
        defer query.deinit();
        while (try query.step() == .row) {
            const generation: u64 = @intCast(try query.integer(0));
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            hash.update("agent.native.store.batch.v1\x00");
            hash.update(try query.bytes(1));
            var encoded: [8]u8 = undefined;
            std.mem.writeInt(u64, &encoded, generation, .little);
            hash.update(&encoded);
            var labels = try namespace.store.database.prepare(
                "SELECT label FROM realization_labels WHERE generation=? ORDER BY seq",
                &.{.{ .integer = @intCast(generation) }},
            );
            defer labels.deinit();
            var count: usize = 0;
            while (try labels.step() == .row) {
                const label = try labels.bytes(0);
                std.mem.writeInt(u64, &encoded, label.len, .little);
                hash.update(&encoded);
                hash.update(label);
                if (std.mem.eql(u8, label, "world.advance")) self.advances += 1;
                if (std.mem.eql(u8, label, "controller.outer-suspend")) self.outer_suspends += 1;
                count += 1;
            }
            try std.testing.expect(count > 0);
            try std.testing.expectEqualSlices(u8, &hash.finalResult(), try query.bytes(2));
        }
    }

    fn expectEqual(expected: RealizationTranscript, actual: RealizationTranscript) !void {
        try std.testing.expectEqual(expected.tasks.items.len, actual.tasks.items.len);
        try std.testing.expectEqual(expected.advances, actual.advances);
        try std.testing.expectEqual(expected.turns, actual.turns);
        for (expected.tasks.items, actual.tasks.items) |left, right| {
            try std.testing.expect(left.cuts.items.len != 0);
            try std.testing.expectEqualDeep(left.cuts.items, right.cuts.items);
            try std.testing.expectEqualDeep(left.requests.items, right.requests.items);
        }
    }
};

fn expectDrivingFormsAgree(service: anytype, witness: *evaluator.Witness) !usize {
    const root_turns = native.testing.root_turns;
    const observer = witness.observer() orelse return error.UnobservedRootTurns;
    const recorder: *root_turns.Recorder = @ptrCast(@alignCast(observer.context));
    var replay = try root_turns.Replay.init(std.testing.allocator, service.application.image);
    defer replay.deinit();
    try expectRecordedFormsAgree(recorder, &replay, &service.namespace.store);
    return recorder.turns.items.len;
}

fn expectRecordedFormsAgree(
    recorder: *native.testing.root_turns.Recorder,
    replay: *native.testing.root_turns.Replay,
    store: anytype,
) !void {
    if (recorder.failure) |err| return err;
    for (recorder.underived.items) |turn| {
        std.debug.print("root turn {x} {s} published without a derived input: {s}\n", .{
            turn.task,
            @tagName(turn.form),
            @tagName(turn.omission),
        });
        return error.UnderivedRootTurn;
    }
    for (recorder.turns.items) |turn| {
        const found = try replay.check(0, turn, store, .both) orelse continue;
        const derived = turn.derived;
        std.debug.print("root turn {x} revision {d} {s} quantum {d} live {s} ", .{
            derived.task,
            derived.execution_revision,
            @tagName(derived.kind),
            turn.quantum(),
            @tagName(turn.form),
        });
        switch (found) {
            .handed => std.debug.print("was handed quantum {d} with {s} control\n", .{
                derived.handed_quantum,
                if (std.mem.eql(u8, derived.handed, derived.control)) "the derived" else "another",
            }),
            .replayed => |cut| std.debug.print("diverged on {s}\n", .{@tagName(cut.form)}),
        }
        return error.DrivingFormsDiverged;
    }
    try std.testing.expectEqual(recorder.turns.items.len, replay.replayed[0]);
    try std.testing.expectEqual(recorder.turns.items.len, replay.replayed[1]);
}

test "generated root workloads agree on both driving forms at every quantum" {
    try law(generatedQuantaLaw());
}

const generated_quanta_seeds = 2;
const generated_quanta_tasks = 6;
const generated_quanta_steps_max = 320;

fn generatedQuantaLaw() !void {
    var total: native.testing.root_turns.Quanta = .{};
    var selected: evaluator.Realization = undefined;
    for (0..generated_quanta_seeds) |seed| {
        errdefer std.debug.print("generated quanta seed {d}\n", .{seed});
        const measured = try generatedQuanta(seed);
        total.add(measured.quanta);
        selected = measured.realization;
    }
    std.debug.print("generated quanta {s}: {d} turns; {d} of {d} at quantum 256 " ++
        "change at 128; {d} of {d} at quantum 0 change at 256\n", .{
        @tagName(selected),
        total.turns,
        total.full_sensitive,
        total.full,
        total.zero_sensitive,
        total.zero,
    });
    if (total.full_sensitive == 0 or total.zero_sensitive == 0)
        return error.QuantumInsensitiveWorkload;
}

const GeneratedTask = struct { id: [16]u8, cancel: bool, cancelled: bool = false };

const GeneratedQuanta = struct {
    quanta: native.testing.root_turns.Quanta,
    realization: evaluator.Realization,
};

fn generatedQuanta(seed: u64) !GeneratedQuanta {
    const root_turns = native.testing.root_turns;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssetsWith(GeneratedQuantaApplication);
    try fixture.initHandlers();
    try fixture.initOwner();
    const witness = fixture.launch.witness();
    try RealizationTranscript.install(arena.allocator(), &fixture.service, witness);
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var tasks: [generated_quanta_tasks]GeneratedTask = undefined;
    for (&tasks, 0..) |*item, index| {
        const before = random.uintAtMost(u32, generated_quanta_steps_max);
        const after = random.uintAtMost(u32, generated_quanta_steps_max);
        const operation = try std.fmt.allocPrint(fixture.frame, "generated-{d}", .{index});
        const input = after * GeneratedQuantaApplication.after_stride + before;
        const admitted = try fixture.service.submit(fixture.frame, operation, input);
        item.* = .{ .id = admitted.receipt.task, .cancel = random.boolean() };
    }
    try driveGenerated(&fixture, &tasks);
    _ = try RealizationTranscript.collect(arena.allocator(), &fixture.service, witness);
    const observer = witness.observer().?;
    const recorder: *root_turns.Recorder = @ptrCast(@alignCast(observer.context));
    var replay = try root_turns.Replay.init(std.testing.allocator, fixture.application.image);
    defer replay.deinit();
    for (recorder.turns.items) |turn| {
        if (turn.derived.admitted) continue;
        try replay.measure(turn, &fixture.namespace.store);
    }
    return .{ .quanta = replay.quanta, .realization = witness.realization() };
}

fn driveGenerated(fixture: *FairSchedulingFixture, tasks: []GeneratedTask) !void {
    const raw = try protean.contracts.encodeOwned(u32, fixture.frame, 99);
    for (0..1 << 16) |_| {
        const step = try fixture.service.pump(fixture.frame);
        if (step == .work) try fixture.service.acquire(fixture.frame, step.work, raw);
        var finished = true;
        for (tasks) |*item| {
            var current = try fixture.service.task(fixture.frame, item.id);
            defer current.deinit();
            if (current.value.terminal()) continue;
            finished = false;
            if (!item.cancel or item.cancelled) continue;
            const pending = current.value.current_occurrence orelse continue;
            const reply = try fairOccurrenceRecord(fixture, item.id, pending);
            if (reply.state != .settled_reply) continue;
            const operation = try std.fmt.allocPrint(fixture.frame, "generated-cancel-{x}", .{
                item.id,
            });
            _ = try fixture.service.requestCancel(fixture.frame, operation, item.id, "stop");
            item.cancelled = true;
        }
        if (finished) return;
    }
    return error.UnfinishedGeneratedWorkload;
}

const GeneratedQuantaApplication = struct {
    const Id = horos.data.program.Id;
    const steps_mask: u32 = 1023;
    const after_stride: u32 = steps_mask + 1;

    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const number = try b.scalar(u32);
        const leaf = try horos_authoring.interop.operationId(
            c.author,
            try c.external("fair.leaf.v1", try c.schema(u32), try c.schema(u32), .read),
        );
        const finish = try b.declare(&.{number}, number, &.{}, &.{});
        const spin = try b.declare(&.{ number, number }, number, &.{leaf}, &.{});
        const entry = try b.declare(&.{number}, number, &.{leaf}, &.{});
        try b.define(finish, try countdown(b, finish, after_stride, try b.pure(try argument(
            b,
            finish,
            0,
        ))));
        const requested = try b.bind(
            try b.variable(number),
            try b.term(.{ .perform = .{
                .effect = leaf,
                .payload = try argument(b, spin, 1),
            } }),
            try b.term(.{ .call = .{
                .function = finish,
                .arguments = &.{try masked(b, try argument(b, spin, 1), ~steps_mask)},
            } }),
        );
        try b.define(spin, try countdown(b, spin, 1, requested));
        try b.define(entry, try b.term(.{ .call = .{
            .function = spin,
            .arguments = &.{
                try masked(b, try argument(b, entry, 0), steps_mask),
                try argument(b, entry, 0),
            },
        } }));
        return b.module(entry, try b.scalar(void));
    }

    fn argument(b: *horos.source.Builder, function: Id, index: usize) !Id {
        return b.reference(b.parameter(function, index));
    }

    fn masked(b: *horos.source.Builder, value: Id, mask: u32) !Id {
        return b.primitive(try b.scalar(u32), .integer_bit_and, &.{
            value,
            try b.constant(u32, mask),
        }, 0);
    }

    fn countdown(b: *horos.source.Builder, function: Id, stride: u32, done: Id) !Id {
        const parameters = b.functions.items[@intCast(function)].parameters.len;
        var arguments: [2]Id = undefined;
        arguments[0] = try b.value(.{ .schema = try b.scalar(u32), .expression = .{ .primitive = .{
            .opcode = .integer_sub,
            .operands = &.{ try argument(b, function, 0), try b.constant(u32, stride) },
            .failures = &.{.{
                .kind = .arithmetic_overflow,
                .value = try b.failureLiteral(try b.constant(void, {})),
            }},
        } } });
        for (1..parameters) |index| arguments[index] = try argument(b, function, index);
        return b.term(.{ .conditional = .{
            .condition = try b.primitive(
                try b.scalar(bool),
                .equal,
                &.{ try argument(b, function, 0), try b.constant(u32, 0) },
                0,
            ),
            .when_true = done,
            .when_false = try b.term(.{ .call = .{
                .function = function,
                .arguments = arguments[0..parameters],
            } }),
        } });
    }
};

fn law(outcome: anyerror!void) anyerror!void {
    outcome catch |err| {
        std.debug.print("law failed with error.{s}\n", .{@errorName(err)});
        return err;
    };
}

fn expectRealizationTranscripts(
    comptime scenario: fn (std.mem.Allocator, evaluator.Realization) anyerror!RealizationTranscript,
) !usize {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const reference = try scenario(a, .core);
    for ([_]evaluator.Realization{ .direct, .lockstep }) |selected| {
        errdefer std.debug.print("realization transcript diverged: {s}\n", .{@tagName(selected)});
        const candidate = try scenario(a, selected);
        try RealizationTranscript.expectEqual(reference, candidate);
        try std.testing.expectEqual(0, candidate.outer_suspends);
    }
    return reference.outer_suspends;
}

test "root publications agree across core direct and lockstep realizations" {
    try law(publicationAgreementLaw());
}

fn publicationAgreementLaw() !void {
    _ = try expectRealizationTranscripts(fairRoundTranscript);
    _ = try expectRealizationTranscripts(settledCancelTranscript);
    _ = try expectRealizationTranscripts(terminalTranscript);
}

test "direct root turns hand the resident to the next peer at every published cut" {
    try law(residentHandoffLaw());
}

fn residentHandoffLaw() !void {
    try std.testing.expectEqual(0, try expectRealizationTranscripts(residentTranscript));
}

test "root drive faults retry without a fence and post-drive storage faults fence" {
    try law(driveFaultLaw());
}

fn driveFaultLaw() !void {
    var reference: ?[5]SettledCut = null;
    for ([_]evaluator.Realization{ .core, .direct, .lockstep }) |selected| {
        errdefer std.debug.print("settled drive faults diverged: {s}\n", .{@tagName(selected)});
        const cuts = try settledFaults(selected);
        for (cuts[1..]) |cut| try std.testing.expectEqualDeep(cuts[0], cut);
        if (reference) |expected| try std.testing.expectEqualDeep(expected, cuts);
        reference = cuts;
    }
}

fn fairRealizationOwner(fixture: *FairSchedulingFixture, selected: evaluator.Realization) !void {
    try fixture.initAssets();
    try fixture.initHandlers();
    fixture.launch.selection = selected;
    try fixture.initOwner();
    try std.testing.expectEqual(selected, fixture.launch.witness().realization());
}

fn fairRoundTranscript(
    a: std.mem.Allocator,
    selected: evaluator.Realization,
) anyerror!RealizationTranscript {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, selected);
    const witness = fixture.launch.witness();
    try RealizationTranscript.install(a, &fixture.service, witness);
    try fixture.initialRound();
    if (fixture.service.residents.active) |active|
        try std.testing.expectEqual(selected, try witness.rootRealization(active.driver.root));
    try fixture.holdWorker();
    try fixture.queuePeers();
    try fixture.observePeers();
    try fixture.answerPeer();
    try fixture.finishWorker();
    try fixture.resumeRound();
    return RealizationTranscript.collect(a, &fixture.service, witness);
}

fn fairOccurrence(
    fixture: *FairSchedulingFixture,
    id: [16]u8,
) !native.testing.occurrence.Occurrence {
    var saved = try fixture.service.task(fixture.frame, id);
    defer saved.deinit();
    const current = saved.value.current_occurrence orelse return error.MissingOccurrence;
    return fairOccurrenceRecord(fixture, id, current);
}

fn fairOccurrenceRecord(
    fixture: *FairSchedulingFixture,
    id: [16]u8,
    occurrence_id: [32]u8,
) !native.testing.occurrence.Occurrence {
    const bytes = (try fixture.namespace.store.recordBytes(
        fixture.frame,
        "occurrence",
        occurrence_id,
        id,
    )) orelse return error.MissingOccurrence;
    return (try protean.contracts.decodeOwned(
        native.testing.occurrence.Occurrence,
        fixture.frame,
        bytes,
    )).value;
}

fn settledFairReply(fixture: *FairSchedulingFixture, operation: []const u8) ![16]u8 {
    const id = (try fixture.service.submit(fixture.frame, operation, 1)).receipt.task;
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    const step = try fixture.service.pump(fixture.frame);
    try std.testing.expect(step == .work);
    const raw = try protean.contracts.encodeOwned(u32, fixture.frame, 99);
    try fixture.service.acquire(fixture.frame, step.work, raw);
    for (0..4) |_| {
        if ((try fairOccurrence(fixture, id)).state == .settled_reply) return id;
        try std.testing.expect(try fixture.service.pump(fixture.frame) != .work);
    }
    return error.MissingSettledReply;
}

fn expectConsumedReply(
    fixture: *FairSchedulingFixture,
    id: [16]u8,
    pending: native.testing.occurrence.Occurrence,
) !void {
    const consumed = try fairOccurrenceRecord(fixture, id, pending.id);
    try std.testing.expect(consumed.state == .admitted and consumed.state.admitted == .reply);
    try std.testing.expectEqualDeep(
        pending.state.settled_reply.reply,
        consumed.state.admitted.reply.reply,
    );
    try std.testing.expectEqual(
        1,
        try fixture.namespace.store.capabilityAttempts(id, "fair.leaf.v1"),
    );
}

test "root cut refusal: cancellation through an incompatible profile preserves the reply" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    try fairRealizationOwner(&fixture, .direct);
    const a = fixture.frame;
    const service = &fixture.service;
    const task = try settledFairReply(&fixture, "owed-reply");
    const pending = try fairOccurrence(&fixture, task);
    try refuseShutdownReply(&fixture, task, false);
    const before = (try service.task(a, task)).value;
    service.profile.runtime_identity[0] ^= 1;
    _ = try service.requestCancel(a, "stop", task, "first");
    const parked = (try service.task(a, task)).value;
    try std.testing.expectEqual(.incompatible_profile, parked.blocker.?);
    try std.testing.expectEqual(.parked, parked.schedule);
    try std.testing.expectEqual(before.execution_revision + 1, parked.execution_revision);
    try std.testing.expectEqualDeep(pending, try fairOccurrence(&fixture, task));
    service.profile.runtime_identity[0] ^= 1;
    _ = try service.resumeTask(a, "resume", task, parked.revision);
    try std.testing.expectEqual(.progressed, try service.pump(a));
    try expectConsumedReply(&fixture, task, pending);
    try std.testing.expectEqual(.progressed, try service.pump(a));
    try std.testing.expectEqual(.cancelled, (try service.task(a, task)).value.outcome_kind);
    try service.validateWorkspace(a, task);
}

test "root cut refusal: pending cancellation counts reply retries and delivers exactly once" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    try fairRealizationOwner(&fixture, .direct);
    const frame = fixture.frame;
    const service = &fixture.service;
    const id = try settledFairReply(&fixture, "settled-retry");
    const pending = try fairOccurrence(&fixture, id);
    _ = try service.requestCancel(frame, "cancel-settled", id, "stop");
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 3 };
    for (1..4) |attempt| {
        for (service.runnable.items(.until)) |*until| until.* = 0;
        _ = try service.pump(frame);
        try std.testing.expectEqual(attempt, injectedFired());
        const row = try rootRow(&fixture.namespace, frame, id);
        try std.testing.expectEqual(1, row.execution_revision);
        try std.testing.expectEqual(attempt, row.cut.?.refusals);
        try std.testing.expect(!row.cut.?.cancel);
        try std.testing.expectEqualDeep(pending, try fairOccurrence(&fixture, id));
        try service.validateWorkspace(frame, id);
    }
    var blocked = try service.task(frame, id);
    defer blocked.deinit();
    try std.testing.expectEqual(.publication_refused, blocked.value.blocker.?);
    try std.testing.expectEqual(.idle, try service.pump(frame));
    _ = try service.resumeTask(frame, "resume-reply", id, blocked.value.revision);
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    try expectQuantumZeroReply(&fixture, id, pending);
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    var cancelled = try service.task(frame, id);
    defer cancelled.deinit();
    try std.testing.expectEqual(.cancelled, cancelled.value.outcome_kind);
    try std.testing.expectEqual(3, cancelled.value.execution_revision);
    try service.validateWorkspace(frame, id);
}

fn settledCancelTranscript(
    a: std.mem.Allocator,
    selected: evaluator.Realization,
) anyerror!RealizationTranscript {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, selected);
    const witness = fixture.launch.witness();
    try RealizationTranscript.install(a, &fixture.service, witness);
    const id = try settledFairReply(&fixture, "settled-cancel");
    const pending = try fairOccurrence(&fixture, id);
    _ = try fixture.service.requestCancel(fixture.frame, "cancel-settled", id, "stop");
    try std.testing.expectEqual(id, fixture.service.residents.active.?.task);
    try witness.observeStatistics(fixture.service.residents.active.?.driver.root);
    const replied = try fixture.service.pump(fixture.frame);
    _ = try expectDrivingFormsAgree(&fixture.service, witness);
    try std.testing.expectEqual(.progressed, replied);
    try expectQuantumZeroReply(&fixture, id, pending);
    const root = fixture.service.residents.active.?.driver.root;
    try std.testing.expectEqual(selected, try witness.rootRealization(root));
    try std.testing.expectEqual(0, (try witness.statistics(root)).transitions);
    const cancelling = try fixture.service.pump(fixture.frame);
    _ = try expectDrivingFormsAgree(&fixture.service, witness);
    try std.testing.expectEqual(.progressed, cancelling);
    var cancelled = try fixture.service.task(fixture.frame, id);
    defer cancelled.deinit();
    try std.testing.expectEqual(3, cancelled.value.execution_revision);
    try std.testing.expectEqual(.cancelled, cancelled.value.outcome_kind);
    try std.testing.expect(cancelled.value.cancellation_applied);
    return RealizationTranscript.collect(a, &fixture.service, witness);
}

fn expectQuantumZeroReply(
    fixture: *FairSchedulingFixture,
    id: [16]u8,
    pending: native.testing.occurrence.Occurrence,
) !void {
    var replied = try fixture.service.task(fixture.frame, id);
    defer replied.deinit();
    try std.testing.expectEqual(2, replied.value.execution_revision);
    try std.testing.expectEqual(.progressed, replied.value.outcome_kind);
    try std.testing.expect(!replied.value.cancellation_applied);
    try std.testing.expect(replied.value.current_occurrence == null);
    try expectConsumedReply(fixture, id, pending);
}

const RealizationTerminalTypes = struct {
    pub const application_id = "realization-terminal-test";
    pub const input_schema_id = "realization-terminal.input.v1";
    pub const output_schema_id = "realization-terminal.output.v1";
    pub const failure_schema_id = "realization-terminal.failure.v1";
    pub const message_schema_id = "realization-terminal.message.v1";
    pub const Input = bool;
    pub const Output = protean.contracts.Bytes(64);
    pub const Failure = Output;
    pub const Message = void;
    pub const payload = @as([16]u8, @splat('t'));
};

fn terminalTranscript(
    a: std.mem.Allocator,
    selected: evaluator.Realization,
) anyerror!RealizationTranscript {
    const Types = RealizationTerminalTypes;
    const harness = std.testing.allocator;
    var compiled = try protean.compile(harness, protean.system(.{
        .InitialArgs = bool,
        .Result = Types.Output,
        .Failure = Types.Failure,
        .application = LargeResultProgram(Types),
    }));
    defer compiled.deinit();
    const image = try a.alloc(u8, try horos.data.program_image.encodedLength(compiled.image()));
    _ = try horos.data.program_image.encode(harness, compiled.image(), image);
    const admitted = try horos.data.program_image.Admitted.decode(harness, image);
    defer admitted.deinit();
    const manifest = try ownerManifest(a, image, admitted.identity(), "realization-terminal");
    var application: native.discovery.Application = .{
        .arena = .init(harness),
        .metadata = .null,
        .manifest = .null,
        .manifest_id = "unit",
        .image = .of(image),
        .image_identity = admitted.identity(),
    };
    defer application.deinit();
    application.manifest = (try native.json.parse(
        application.arena.allocator(),
        manifest,
        .{},
    )).value;
    var handlers = try native.Registry.init(harness, &.{});
    defer handlers.deinit();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(std.testing.io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/state", .{buffer[0..length]});
    const assets: native.discovery.Assets = .{
        .image = image,
        .application = "realization-terminal",
        .manifest = manifest,
    };
    return terminalOwner(a, path, assets, &application, handlers, selected);
}

fn terminalOwner(
    a: std.mem.Allocator,
    path: []const u8,
    assets: native.discovery.Assets,
    application: *native.discovery.Application,
    handlers: native.Registry,
    selected: evaluator.Realization,
) !RealizationTranscript {
    var namespace = try native.Namespace.open(std.testing.allocator, std.testing.io, path);
    defer expectCleanup(namespace.close());
    var launch: Launch = .{ .selection = selected };
    defer launch.close();
    var profile: native.tasks.Profile = .{
        .id = "offline",
        .runtime_identity = @splat(44),
        .bytes = "realization-terminal",
        .authority = .{ .grants = &.{}, .principal = "test", .tenant = "test" },
    };
    try launch.roots(std.testing.allocator, application.image, &profile);
    var service = try native.tasks.Service(RealizationTerminalTypes).init(
        std.testing.allocator,
        std.testing.io,
        &namespace,
        assets,
        application,
        handlers,
        profile,
    );
    defer expectCleanup(service.close(a));
    try RealizationTranscript.install(a, &service, launch.witness());
    const expected = [_]native.testing.state.Outcome{ .completed, .failed };
    for ([_]bool{ false, true }, expected) |failing, outcome| {
        const operation = if (failing) "realization-failed" else "realization-completed";
        const submitted = try service.submit(a, operation, failing);
        try std.testing.expectEqual(.progressed, try service.pump(a));
        var terminal = try service.task(a, submitted.receipt.task);
        defer terminal.deinit();
        try std.testing.expectEqual(outcome, terminal.value.outcome_kind);
    }
    return RealizationTranscript.collect(a, &service, launch.witness());
}

fn residentTranscript(
    a: std.mem.Allocator,
    selected: evaluator.Realization,
) anyerror!RealizationTranscript {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try fixture.initImageWithLength(law_image_length);
    try fixture.initApplication();
    try fixture.initPaths();
    fixture.launch.selection = selected;
    try fixture.initOwner();
    const witness = fixture.launch.witness();
    try RealizationTranscript.install(a, &fixture.service, witness);
    const first = try fixture.service.submit(fixture.frame, "resident-first", 10);
    const peer = try fixture.service.submit(fixture.frame, "resident-peer", 20);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(first.receipt.task, fixture.service.residents.active.?.task);
    try expectResidentHandoff(&fixture, peer.receipt.task, selected);
    try fixture.service.park(fixture.frame);
    for ([_][16]u8{ first.receipt.task, peer.receipt.task }, 0..) |id, index| {
        var parked = try fixture.service.task(fixture.frame, id);
        defer parked.deinit();
        const operation = if (index == 0) "resume-resident-first" else "resume-resident-peer";
        _ = try fixture.service.resumeTask(fixture.frame, operation, id, parked.value.revision);
    }
    for (0..4096) |_| {
        if (try fixture.service.pump(fixture.frame) == .idle) break;
    } else return error.UnfinishedResidentRound;
    for ([_][16]u8{ first.receipt.task, peer.receipt.task }) |id| {
        var finished = try fixture.service.task(fixture.frame, id);
        defer finished.deinit();
        try std.testing.expectEqual(.completed, finished.value.outcome_kind);
        try std.testing.expect(finished.value.execution_revision > 2);
    }
    return RealizationTranscript.collect(a, &fixture.service, witness);
}

fn expectResidentHandoff(
    fixture: *ControllerMicroprogressFixture,
    peer: [16]u8,
    selected: evaluator.Realization,
) !void {
    const active = fixture.service.residents.active.?;
    const witness = fixture.launch.witness();
    try std.testing.expect(active.root_control == null and
        !active.driver.root.awaitingPublication());
    try std.testing.expectEqual(selected, try witness.rootRealization(active.driver.root));
    try witness.observeStatistics(active.driver.root);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(peer, fixture.service.residents.active.?.task);
    const retired = witness.retiredStatistics() orelse return error.ProjectedRetirement;
    try std.testing.expectEqual(0, retired.state_projections);
}

const SettledCut = struct {
    execution_revision: u64,
    checkpoint: [32]u8,
    outcome: [32]u8,
    outcome_kind: native.testing.state.Outcome,
    result: ?[32]u8,
};

const RootDriveProbe = struct {
    var fired = false;
    fn observe() anyerror!void {
        fired = true;
    }
};

const SettledFault = enum { frame, service };

fn settledFaults(selected: evaluator.Realization) ![5]SettledCut {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, selected);
    var cuts: [5]SettledCut = undefined;
    const clean = try settledFairReply(&fixture, "settled-clean");
    const clean_pending = try fairOccurrence(&fixture, clean);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    cuts[0] = try settledCut(&fixture, clean, clean_pending);
    inline for ([_]SettledFault{ .frame, .service }, 1..) |fault, index| {
        const id = try settledFairReply(&fixture, "settled-" ++ @tagName(fault));
        const pending = try fairOccurrence(&fixture, id);
        if (selected == .lockstep) {
            try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
        } else if (try faultSettledDrive(&fixture, fault, id, selected))
            try recoverSettled(&fixture, id, "resume-" ++ @tagName(fault));
        cuts[index] = try settledCut(&fixture, id, pending);
    }
    const id = try settledFairReply(&fixture, "settled-storage");
    const pending = try fairOccurrence(&fixture, id);
    try storageFaultSettledDrive(&fixture);
    try recoverSettled(&fixture, id, "resume-storage");
    cuts[3] = try settledCut(&fixture, id, pending);
    const lost = try settledFairReply(&fixture, "settled-published");
    const lost_pending = try fairOccurrence(&fixture, lost);
    try publicationFaultSettledDrive(&fixture, lost);
    try reopenSettled(&fixture, lost, "resume-published");
    cuts[4] = try settledCut(&fixture, lost, lost_pending);
    return cuts;
}

fn faultSettledDrive(
    fixture: *FairSchedulingFixture,
    fault: SettledFault,
    id: [16]u8,
    selected: evaluator.Realization,
) !bool {
    var frame = std.testing.FailingAllocator.init(fixture.frame, .{});
    const head = fixture.namespace.store.head;
    const pending = try fairOccurrence(fixture, id);
    fixture.service.root_drive_probe = RootDriveProbe.observe;
    defer fixture.service.root_drive_probe = null;
    var unfenced: usize = 0;
    for (0..1 << 16) |offset| {
        RootDriveProbe.fired = false;
        switch (fault) {
            .frame => frame.fail_index = frame.alloc_index + offset,
            .service => fixture.failing.fail_index = fixture.failing.alloc_index + offset,
        }
        const result = fixture.service.pump(frame.allocator());
        frame.fail_index = std.math.maxInt(usize);
        fixture.failing.fail_index = std.math.maxInt(usize);
        if (result) |step| {
            try std.testing.expect(step == .progressed);
            try std.testing.expect(unfenced != 0 and !fixture.namespace.store.fenced);
            if (!RootDriveProbe.fired) try retryRefusedDrive(fixture, id);
            return false;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        if (RootDriveProbe.fired) {
            try std.testing.expect(unfenced != 0 and fixture.namespace.store.fenced);
            return true;
        }
        try std.testing.expect(!fixture.namespace.store.fenced);
        try std.testing.expectEqualDeep(head, fixture.namespace.store.head);
        try std.testing.expectEqualDeep(pending, try fairOccurrence(fixture, id));
        if (fixture.service.residents.active) |active| try std.testing.expectEqual(
            selected,
            try fixture.launch.witness().rootRealization(active.driver.root),
        );
        unfenced += 1;
    }
    return error.UnfinishedSettledFaults;
}

fn retryRefusedDrive(fixture: *FairSchedulingFixture, id: [16]u8) !void {
    const refusal = (try rootRow(&fixture.namespace, fixture.frame, id)).cut.?;
    try std.testing.expectEqual(.transient, refusal.class.?);
    try std.testing.expectEqualStrings("OutOfMemory", try refusal.@"error".text());
    for (0..64) |_| {
        RootDriveProbe.fired = false;
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        _ = try fixture.service.pump(fixture.frame);
        if (RootDriveProbe.fired) break;
    } else return error.TurnNotSettled;
    try std.testing.expect(!fixture.namespace.store.fenced);
}

fn storageFaultSettledDrive(fixture: *FairSchedulingFixture) !void {
    try fixture.namespace.barrier();
    const head = fixture.namespace.store.head;
    try fixture.namespace.store.database.exec(
        \\CREATE TEMP TRIGGER realization_cut_failure BEFORE INSERT ON objects BEGIN SELECT RAISE(ABORT,'injected cut failure'); END;
    );
    RootDriveProbe.fired = false;
    fixture.service.root_drive_probe = RootDriveProbe.observe;
    defer fixture.service.root_drive_probe = null;
    if (fixture.service.pump(fixture.frame)) |_| {
        return error.MissingStorageFault;
    } else |err| try std.testing.expect(err != error.OutOfMemory);
    try std.testing.expect(RootDriveProbe.fired and fixture.namespace.store.fenced);
    try std.testing.expectEqualDeep(head, fixture.namespace.store.head);
}

fn publicationFaultSettledDrive(fixture: *FairSchedulingFixture, id: [16]u8) !void {
    var before = try fixture.service.task(fixture.frame, id);
    defer before.deinit();
    const pending = try fairOccurrence(fixture, id);
    defer evaluator.kosmos_refusals = .{};
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1 };
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expect(!fixture.namespace.store.fenced);
    var after = try fixture.service.task(fixture.frame, id);
    defer after.deinit();
    try std.testing.expectEqual(before.value.revision + 1, after.value.revision);
    try std.testing.expectEqual(before.value.execution_revision, after.value.execution_revision);
    try std.testing.expectEqualDeep(pending, try fairOccurrence(fixture, id));
    const refusal = (try rootRow(&fixture.namespace, fixture.frame, id)).cut.?;
    try std.testing.expectEqual(1, refusal.refusals);
    try std.testing.expectEqual(.transient, refusal.class.?);
    try std.testing.expectEqualStrings("Busy", try refusal.@"error".text());
    try fixture.service.park(fixture.frame);
}

fn recoverSettled(fixture: *FairSchedulingFixture, id: [16]u8, operation: []const u8) !void {
    const head = fixture.namespace.store.head;
    const effects = .{ FairCapture.preparations, FairCapture.acquisitions };
    try std.testing.expectError(error.StorageUnavailable, fixture.service.pump(fixture.frame));
    try std.testing.expectEqualDeep(head, fixture.namespace.store.head);
    try std.testing.expectEqual(effects[0], FairCapture.preparations);
    try std.testing.expectEqual(effects[1], FairCapture.acquisitions);
    try reopenSettled(fixture, id, operation);
}

fn reopenSettled(fixture: *FairSchedulingFixture, id: [16]u8, operation: []const u8) !void {
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.namespace.close();
    fixture.namespace_live = false;
    fixture.namespace = try native.Namespace.open(fixture.a, fixture.io, fixture.path);
    fixture.namespace_live = true;
    fixture.service = try native.tasks.Service(FairTypes).init(
        fixture.failing.allocator(),
        fixture.io,
        &fixture.namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        fixture.profile,
    );
    fixture.service_live = true;
    try std.testing.expect((try fairOccurrence(fixture, id)).state == .settled_reply);
    var saved = try fixture.service.task(fixture.frame, id);
    defer saved.deinit();
    _ = try fixture.service.resumeTask(fixture.frame, operation, id, saved.value.revision);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
}

fn settledCut(
    fixture: *FairSchedulingFixture,
    id: [16]u8,
    pending: native.testing.occurrence.Occurrence,
) !SettledCut {
    try expectConsumedReply(fixture, id, pending);
    var saved = try fixture.service.task(fixture.frame, id);
    defer saved.deinit();
    try std.testing.expect(saved.value.current_occurrence == null);
    try std.testing.expectEqual(2, saved.value.execution_revision);
    try std.testing.expectEqual(.completed, saved.value.outcome_kind);
    return .{
        .execution_revision = saved.value.execution_revision,
        .checkpoint = saved.value.checkpoint.digest,
        .outcome = saved.value.outcome.digest,
        .outcome_kind = saved.value.outcome_kind,
        .result = if (saved.value.result) |result| result.digest else null,
    };
}

test "an undeclared core-only call on a reused direct root is a detected fallback" {
    try law(reusedFallbackLaw());
}

fn reusedFallbackLaw() !void {
    for ([_]bool{ true, false }) |strict| try undeclaredFallback(strict);
}

test "an undeclared core-only call is detected when another task retires its root" {
    try law(crossTaskFallbackLaw());
}

fn crossTaskFallbackLaw() !void {
    for ([_]bool{ true, false }) |strict| try crossTaskFallback(strict);
}

test "a declared core episode that fails before conversion ends when its root is reused at home" {
    try law(failedEpisodeLaw());
}

fn failedEpisodeLaw() !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, .direct);
    const id = try directYielder(&fixture, "episode-yielder");
    try failRealizationBeforeConversion(&fixture, id);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(id, fixture.service.residents.active.?.task);
    const root = fixture.service.residents.active.?.driver.root;
    try std.testing.expectEqual(.direct, try fixture.launch.witness().rootRealization(root));
    try fixture.launch.witness().convertUndeclared(root);
    const head = fixture.namespace.store.head;
    try std.testing.expectError(
        error.UndeclaredRealizationFallback,
        fixture.service.pump(fixture.frame),
    );
    try std.testing.expectEqualDeep(head, fixture.namespace.store.head);
    fixture.launch.witness().require(false);
}

test "a declared controller realization returns the root to its home realization" {
    try law(controllerRealizationLaw());
}

const RootSwap = enum { rebase, rehome };

fn rootSwapCase(home: evaluator.Realization, swap: RootSwap, fault: ?evaluator.EndEffect) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer evaluator.teardown_faults = .{};
    try fairRealizationOwner(&fixture, home);
    const frame = fixture.frame;
    const service = &fixture.service;
    const id = (try service.submit(frame, "swap-yielder", 0)).receipt.task;
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    var saved = try service.task(frame, id);
    defer saved.deinit();
    const root = service.residents.active.?.driver.root;
    const witness = fixture.launch.witness();
    try std.testing.expectEqual(home, try witness.rootRealization(root));
    const provenance = s6bProvenance(saved.value);
    if (swap == .rehome) frame.free(try root.parkCapsule(frame, provenance));
    const previous = evaluator.rootDriver(root);
    try std.testing.expectEqual(null, previous.custodyKey());
    const reaper = service.roots.reaper();
    try std.testing.expect(reaper.empty());
    const before = try kosmos.Diagnostics.census(service.roots.host());
    if (fault == .private) previous.own(.{
        .host = try native.kosmos.Host.create(fixture.a, .{
            .prepared = 1,
            .resident = 1,
            .runtime = 1,
        }),
    });
    if (fault) |effect| evaluator.teardown_faults = .{ .effect = effect, .times = 1 };
    const result: anyerror!void = switch (swap) {
        .rebase => if (root.parkCapsule(frame, provenance)) |bytes|
            frame.free(bytes)
        else |err|
            err,
        .rehome => if (service.pump(frame)) |step|
            try std.testing.expectEqual(.progressed, step)
        else |err|
            err,
    };
    if (fault != null) {
        try std.testing.expectError(error.Busy, result);
        try std.testing.expectEqual(1, evaluator.teardown_faults.fired);
        try std.testing.expectEqual(.retire, evaluator.teardown_faults.requested_teardown.?);
        try std.testing.expect(reaper.holds(previous));
        try std.testing.expect(previous.ending());
    } else try result;
    try std.testing.expectEqual(root, service.residents.active.?.driver.root);
    try std.testing.expect(evaluator.rootDriver(root) != previous);
    const expected: evaluator.Realization = if (swap == .rebase) .core else home;
    try std.testing.expectEqual(expected, try witness.rootRealization(root));
    const after = try kosmos.Diagnostics.census(service.roots.host());
    const remained = fault == .teardown;
    const residents = before.resident + @as(@TypeOf(before.resident), @intFromBool(remained));
    try std.testing.expectEqual(residents, after.resident);
    try std.testing.expectEqual(remained, fixture.namespace.store.fenced);
    try reaper.drain();
    try std.testing.expect(reaper.empty());
    const cleaned = try kosmos.Diagnostics.census(service.roots.host());
    try std.testing.expectEqual(before.resident, cleaned.resident);
}

test "T-m6 a root swap fences only while the predecessor remains resident" {
    for ([_]evaluator.Realization{ .direct, .lockstep }) |home| {
        for (std.enums.values(RootSwap)) |swap| try rootSwapCase(home, swap, .teardown);
        try rootSwapCase(home, .rebase, null);
        try rootSwapCase(home, .rehome, .private);
    }
}

fn refusedRootSwap(fail_discard: bool) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    defer evaluator.teardown_faults = .{};
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    const id = (try service.submit(frame, "swap-attempt", 10)).receipt.task;
    var task = try service.task(frame, id);
    defer task.deinit();
    const root = try s6bOpenedRoot(&fixture, id);
    const previous = evaluator.rootDriver(root);
    evaluator.kosmos_refusals = .{ .site = .publish, .err = error.Busy, .times = 1 };
    const first = try root.completed(frame, native.testing.root_turns.request(.none, false));
    try std.testing.expect(first == .refused);
    try std.testing.expectEqual(error.Busy, first.refused.cause());
    try std.testing.expect(root.attemptOpen());
    const key = previous.custodyKey() orelse return error.MissingKey;
    const reaper = service.roots.reaper();
    try std.testing.expect(reaper.empty());
    const before = try kosmos.Diagnostics.census(service.roots.host());
    evaluator.kosmos_refusals = .{ .site = .copy, .err = error.RegistryFull, .times = 1 };
    if (fail_discard) evaluator.teardown_faults = .{ .times = 1 };
    const kept = try root.retainTurn(frame, s6bProvenance(task.value));
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expect(kept == .refused);
    try std.testing.expectEqual(error.RegistryFull, kept.refused.cause());
    try std.testing.expectEqualDeep(first.refused.pair, kept.refused.pair);
    try std.testing.expectEqual(null, kept.refused.settlement);
    try std.testing.expectEqual(previous, evaluator.rootDriver(root));
    try std.testing.expectEqualDeep(key, previous.custodyKey().?);
    try std.testing.expectEqual(.discard, evaluator.teardown_faults.requested_teardown.?);
    try std.testing.expectEqual(@intFromBool(fail_discard), evaluator.teardown_faults.fired);
    try std.testing.expectEqual(fail_discard, !reaper.empty());
    try std.testing.expect(!reaper.holds(previous));
    const after = try kosmos.Diagnostics.census(service.roots.host());
    try std.testing.expectEqual(@intFromBool(fail_discard), after.resident - before.resident);
    try std.testing.expectEqual(fail_discard, fixture.namespace.store.fenced);
    try reaper.drain();
    const cleaned = try kosmos.Diagnostics.census(service.roots.host());
    try std.testing.expectEqual(before.resident, cleaned.resident);
}

test "T-m6 a refused root swap fences a surviving successor and keeps the original refusal" {
    try refusedRootSwap(true);
    try refusedRootSwap(false);
}

fn controllerRealizationLaw() !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, .direct);
    const id = try directYielder(&fixture, "realize-home");
    var saved = try fixture.service.task(fixture.frame, id);
    defer saved.deinit();
    _ = try fixture.service.workspaceRealizeController(fixture.frame, "realize-packaged", id, .{
        .expected = .{ .cut = .{
            .epoch = saved.value.controller_epoch,
            .execution_revision = saved.value.execution_revision,
            .realization_revision = saved.value.realization_revision,
        } },
        .runtime = .{ .packaged = .{} },
    });
    const witness = fixture.launch.witness();
    const realized = fixture.service.residents.active.?.driver.root;
    try std.testing.expect(witness.coreEpisode(realized));
    try std.testing.expectEqual(.core, try witness.rootRealization(realized));
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(0, witness.fallbacks());
    const returned = fixture.service.residents.active.?.driver.root;
    try std.testing.expect(!witness.coreEpisode(returned));
    try std.testing.expectEqual(.direct, try witness.rootRealization(returned));
    var advanced = try fixture.service.task(fixture.frame, id);
    defer advanced.deinit();
    const execution = saved.value.execution_revision + 1;
    try std.testing.expectEqual(execution, advanced.value.execution_revision);
    const realization = saved.value.realization_revision + 1;
    try std.testing.expectEqual(realization, advanced.value.realization_revision);
}

test "a declared controller realization with a fenced publication releases its resident" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, .direct);
    const id = try directYielder(&fixture, "fenced-yielder");
    var saved = try fixture.service.task(fixture.frame, id);
    defer saved.deinit();
    try fixture.temporary.dir.hardLink(
        "state/seal",
        fixture.temporary.dir,
        "state/seal.link",
        fixture.io,
        .{},
    );
    try std.testing.expectError(error.UnsafeStatePath, fixture.service.workspaceRealizeController(
        fixture.frame,
        "fenced-realization",
        id,
        .{
            .expected = .{ .cut = .{
                .epoch = saved.value.controller_epoch,
                .execution_revision = saved.value.execution_revision,
                .realization_revision = saved.value.realization_revision,
            } },
            .runtime = .{ .packaged = .{} },
        },
    ));
    try std.testing.expect(fixture.namespace.store.fenced);
    try std.testing.expect(fixture.service.residents.active == null);
    const census = try kosmos.Diagnostics.census(fixture.service.roots.host());
    try std.testing.expectEqual(0, census.resident);
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.launch.launched.?.close();
    fixture.launch.launched = null;
}

test "a handed program turn pumps on the core while its root's home is direct" {
    try law(handedTurnLaw());
}

fn handedTurnLaw() !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try fixture.initImageWithLength(4096);
    try fixture.initApplication();
    try fixture.initPaths();
    fixture.launch.selection = .direct;
    try fixture.initOwner();
    const witness = fixture.launch.witness();
    try std.testing.expectEqual(.direct, witness.realization());
    const id = (try fixture.service.submit(fixture.frame, "core-home", 10)).receipt.task;
    const admitted = fixture.service.residents.active.?.driver.root;
    try std.testing.expectEqual(.direct, try witness.rootRealization(admitted));
    try handRoot(&fixture, id);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    const active = fixture.service.residents.active.?;
    try std.testing.expect(active.root_control != null);
    try std.testing.expectEqual(.core, try witness.rootRealization(active.driver.root));
    var current = try fixture.service.task(fixture.frame, id);
    defer current.deinit();
    try std.testing.expectEqual(0, current.value.execution_revision);
}

test "executor outward values agree across core direct and lockstep" {
    try law(executorOutwardLaw());
}

test "executor origin follows the image and the runtime" {
    const image = try outwardImage();
    var other = image;
    other[other.len - 1] +%= 1;
    for ([_]evaluator.Realization{ .core, .direct, .lockstep }) |selected| {
        const launched = try evaluator.launch(std.testing.allocator, .of(&image), selected);
        defer launched.close() catch |err| {
            std.debug.panic("origin roots close failed: {s}", .{@errorName(err)});
        };
        const roots = launched.roots;
        const host = roots.host();
        const runtime = try roots.retainRuntime();
        defer host.releaseRuntime(runtime) catch |err| {
            std.debug.panic("origin runtime release failed: {s}", .{@errorName(err)});
        };
        const packaged = try host.artifactIdentity(runtime);
        const own = evaluator.referenceOf(&image);
        const foreign = evaluator.referenceOf(&other);
        try std.testing.expectEqual(.program, roots.origin(own, null));
        try std.testing.expectEqual(.program, roots.origin(own, packaged));
        try std.testing.expectEqual(.selected, roots.origin(foreign, null));
        try std.testing.expectEqual(.selected, roots.origin(foreign, packaged));
    }
}

const OutwardCut = struct { checkpoint: [32]u8, outcome: [32]u8, revision: u64 };

const ExecutorOutward = struct {
    refused_revision: u64,
    admitted: OutwardCut,
    retained: kosmos.Capsule.Envelope,
    retained_control: protocol.Control,
    retained_quantum: u64,
    restored: OutwardCut,
    runtime: [32]u8,
    prepared: evaluator.Realization,
    decision: kosmos.Capsule.SwitchDecision,
    source: kosmos.Capsule.Envelope,
    target: kosmos.Capsule.Envelope,
    realized: OutwardCut,
    completed: OutwardCut,
};

const outward_provenance: kosmos.Capsule.Provenance = .{
    .execution = @splat(1),
    .custody = @splat(2),
    .publication = null,
};

fn executorOutwardLaw() !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const reference = try executorOutward(arena.allocator(), .core);
    for ([_]evaluator.Realization{ .direct, .lockstep }) |selected| {
        errdefer std.debug.print("executor outward values diverged: {s}\n", .{@tagName(selected)});
        const candidate = try executorOutward(arena.allocator(), selected);
        try std.testing.expectEqualDeep(reference, candidate);
    }
}

fn outwardImage() ![52]u8 {
    var image: [52]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &image,
        "41424c5f4250493303000000200000000000000001000001020a00000001000001000100" ++
            "00020000070100000000000000000000",
    );
    return image;
}

test "replay teardown discards an active lane without allocating" {
    var memory: AllocationBudget = .{
        .parent = std.testing.allocator,
        .limit = std.math.maxInt(usize),
    };
    const a = memory.allocator();
    const image = try outwardImage();
    {
        var replay = try native.testing.root_turns.Replay.init(a, .of(&image));
        defer replay.deinit();
        const entry = try replay.lanes.getOrPut(a, .{ .scope = 0, .task = @splat(1) });
        entry.value_ptr.* = .{ .{}, .{} };
        const lane = &entry.value_ptr[0];
        const driver = try evaluator.Driver.start(
            a,
            replay.core,
            .{ .initial_args = &.{ 1, 42 } },
            .reference,
        );
        lane.driver = driver;
        _ = try (try driver.beginAdvance(.none, 256)).value(driver);
        memory.limit = 0;
    }
    try std.testing.expect(!memory.failed);
    try std.testing.expectEqual(0, memory.live);
}

fn executorOutward(a: std.mem.Allocator, selected: evaluator.Realization) !ExecutorOutward {
    const image = try outwardImage();
    const launched = try evaluator.launch(std.testing.allocator, .of(&image), selected);
    defer launched.close() catch |err| {
        std.debug.panic("outward roots close failed: {s}", .{@errorName(err)});
    };
    const roots = launched.roots;
    const host = roots.host();
    const runtime = try roots.retainRuntime();
    defer host.releaseRuntime(runtime) catch |err| {
        std.debug.panic("outward runtime release failed: {s}", .{@errorName(err)});
    };
    var result: ExecutorOutward = undefined;
    const prepared = try roots.prepare(std.testing.allocator, &image);
    const probe = try host.start(prepared, std.testing.allocator, &.{ 1, 42 });
    result.prepared = try kosmos.Diagnostics.realization(host, probe);
    try host.releaseResident(probe);
    try host.releasePrepared(prepared);
    result.refused_revision = try refusedOutward(a, roots);
    const capsule = try retainedOutward(a, roots, &result);
    const restored = try roots.restore(
        std.testing.allocator,
        @splat(1),
        .of(&image),
        runtime,
        capsule,
        .{ .context = &result, .claim = acceptOutwardCapsule },
        .{ .control = .none, .quantum = 256, .cut_ready = false },
        .reference,
    );
    defer retireOutward(restored);
    const revision = result.retained.record.outer_revision;
    try std.testing.expectEqual(revision, try restored.outerRevision());
    result.restored = try steppedOutward(a, restored);
    const realized = try roots.start(std.testing.allocator, @splat(2), .{
        .initial_args = &.{ 1, 42 },
    }, .reference);
    defer retireOutward(realized);
    _ = try completedOutward(a, realized, .{ .control = .none, .quantum = 0 });
    result.runtime = outwardDigest(try (try realized.runtimeBytes(a)).value(realized));
    var publication: OutwardPublication = .{};
    result.decision = try realized.realize(runtime, outward_provenance, .{
        .context = &publication,
        .publish = OutwardPublication.publish,
    });
    result.source = try outwardCapsule(a, publication.source);
    result.target = try outwardCapsule(a, publication.target);
    result.realized = try completedOutward(a, realized, .{ .control = .none, .quantum = 256 });
    result.completed =
        try completedOutward(a, realized, .{ .control = .resume_yield, .quantum = 256 });
    return result;
}

fn refusedOutward(a: std.mem.Allocator, roots: *evaluator.Roots) !u64 {
    const root = try roots.start(std.testing.allocator, @splat(1), .{
        .initial_args = &.{ 1, 42 },
    }, .reference);
    defer retireOutward(root);
    const turn: evaluator.Request = .{ .control = .none, .quantum = 1 };
    _ = try root.complete(a, turn);
    const published = try root.outerRevision();
    try root.begin(turn);
    try std.testing.expectEqual(published, try root.outerRevision());
    evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .publish, .times = 1 };
    defer evaluator.kosmos_refusals = .{};
    try std.testing.expectError(error.Busy, root.step(a));
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const refused = try root.outerRevision();
    try std.testing.expectEqual(published, refused);
    return refused;
}

fn retainedOutward(
    a: std.mem.Allocator,
    roots: *evaluator.Roots,
    result: *ExecutorOutward,
) ![]u8 {
    const root = try roots.start(std.testing.allocator, @splat(1), .{
        .initial_args = &.{ 1, 42 },
    }, .reference);
    defer retireOutward(root);
    result.admitted = try completedOutward(a, root, .{ .control = .none, .quantum = 0 });
    try root.begin(.{ .control = .none, .quantum = 256 });
    const suspension = try (try root.retainTurn(a, outward_provenance)).value(root);
    defer suspension.deinit(a);
    result.retained = try outwardCapsule(a, suspension.capsule);
    try std.testing.expectEqual(result.retained.record.outer_revision, try root.outerRevision());
    result.retained_control = suspension.control;
    result.retained_quantum = suspension.quantum;
    const capsule = try a.dupe(u8, suspension.capsule);
    errdefer a.free(capsule);
    const retained = try (try evaluator.Driver.Retained.fromRoot(
        root,
        a,
        outward_provenance,
    )).value(root);
    defer retained.deinit(a);
    try std.testing.expectEqualSlices(u8, capsule, retained.capsule);
    try std.testing.expectEqualDeep(suspension.attempt, retained.attempt());
    try std.testing.expectEqualDeep(suspension.omission, retained.omission());
    const runtime = try (try root.runtimeBytes(a)).value(root);
    defer a.free(runtime);
    try std.testing.expectEqualSlices(u8, runtime, retained.code);
    return capsule;
}

const OutwardPublication = struct {
    source: []const u8 = &.{},
    target: []const u8 = &.{},
    buffer: [2][4096]u8 = undefined,

    fn publish(
        context: *anyopaque,
        source: []const u8,
        target: []const u8,
    ) kosmos.Capsule.SwitchDecision {
        const self: *OutwardPublication = @ptrCast(@alignCast(context));
        if (source.len > self.buffer[0].len or target.len > self.buffer[1].len) return .rejected;
        @memcpy(self.buffer[0][0..source.len], source);
        @memcpy(self.buffer[1][0..target.len], target);
        self.source = self.buffer[0][0..source.len];
        self.target = self.buffer[1][0..target.len];
        return .committed;
    }
};

fn acceptOutwardCapsule(
    _: *anyopaque,
    _: kosmos.Capsule.Reference,
    _: kosmos.Capsule.Record,
    _: kosmos.Capsule.Reference,
) kosmos.Capsule.ClaimError!void {}

fn outwardCapsule(a: std.mem.Allocator, bytes: []const u8) !kosmos.Capsule.Envelope {
    return kosmos.Capsule.read(a, bytes);
}

fn completedOutward(
    a: std.mem.Allocator,
    root: *evaluator.Root,
    turn: evaluator.Request,
) !OutwardCut {
    const turned = try root.complete(a, turn);
    return .{
        .checkpoint = outwardDigest(turned.checkpoint),
        .outcome = outwardDigest(turned.outcome),
        .revision = try root.outerRevision(),
    };
}

fn steppedOutward(a: std.mem.Allocator, root: *evaluator.Root) !OutwardCut {
    for (0..outward_steps_max) |_| {
        const turned = try root.step(a) orelse continue;
        return .{
            .checkpoint = outwardDigest(turned.checkpoint),
            .outcome = outwardDigest(turned.outcome),
            .revision = try root.outerRevision(),
        };
    }
    return error.UnfinishedTurn;
}

const outward_steps_max: usize = 1 << 20;

fn retireOutward(root: *evaluator.Root) void {
    root.retire() catch |err| std.debug.panic("outward retire failed: {s}", .{@errorName(err)});
    root.destroy() catch |err| std.debug.panic("outward destroy failed: {s}", .{@errorName(err)});
}

fn outwardDigest(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

test "legacy outer operations finish on the core and their next resident returns home" {
    try law(legacyOperationsLaw());
}

fn legacyOperationsLaw() !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{
        .{ legacyReopenTranscript, true },
        .{ legacyMoveTranscript, false },
    }) |scenario| {
        const reference = try scenario[0](a, .core);
        try std.testing.expectEqual(scenario[1], reference.outer_suspends != 0);
        for ([_]evaluator.Realization{ .direct, .lockstep }) |home| {
            errdefer std.debug.print("legacy operation diverged: {s}\n", .{@tagName(home)});
            const candidate = try scenario[0](a, home);
            try RealizationTranscript.expectEqual(reference, candidate);
            try std.testing.expectEqual(reference.outer_suspends, candidate.outer_suspends);
        }
    }
}

test "direct turns park export and move without an outer operation and import on the core" {
    try law(directPlacementLaw());
}

fn directPlacementLaw() !void {
    for ([_]evaluator.Realization{ .core, .direct }) |destination| {
        errdefer std.debug.print("direct placement failed: {s}\n", .{@tagName(destination)});
        try directPlacement(destination);
    }
}

const ImportValidationProbe = struct {
    var core: usize = 0;
    var other: usize = 0;
    var calls: usize = 0;
    var armed: ?*TransientAllocation = null;
    var offset: usize = 0;
    var witness: ?*evaluator.Witness = null;
    fn observe(driver: *evaluator.Driver) anyerror!void {
        const selected = try witness.?.driverRealization(driver);
        if (selected == .core) core += 1 else other += 1;
        calls += 1;
        const transient = armed orelse return;
        transient.fail_index =
            if (calls == 1) transient.index + offset else std.math.maxInt(usize);
    }
    fn reset() void {
        core = 0;
        other = 0;
        calls = 0;
    }
    fn expectCore() !void {
        try std.testing.expect(core != 0);
        try std.testing.expectEqual(0, other);
    }
};

fn directYielder(fixture: *FairSchedulingFixture, operation: []const u8) ![16]u8 {
    const id = (try fixture.service.submit(fixture.frame, operation, 0)).receipt.task;
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    const active = fixture.service.residents.active.?;
    const witness = fixture.launch.witness();
    try std.testing.expectEqual(id, active.task);
    try std.testing.expectEqual(.direct, witness.home(active.driver.root));
    try std.testing.expect(!witness.coreEpisode(active.driver.root) and
        active.root_control == null);
    try std.testing.expectEqual(.direct, try witness.rootRealization(active.driver.root));
    return id;
}

fn undeclaredFallback(strict: bool) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, .direct);
    const witness = fixture.launch.witness();
    try std.testing.expect(witness.strict());
    witness.require(strict);
    try expectHostFallbacks(&fixture, .initialize, "0");
    const id = try directYielder(&fixture, "fallback-yielder");
    const head = fixture.namespace.store.head;
    try witness.convertUndeclared(fixture.service.residents.active.?.driver.root);
    const converted = fixture.service.residents.active.?.driver.root;
    try std.testing.expectEqual(.core, try witness.rootRealization(converted));
    if (strict) {
        try std.testing.expectError(
            error.UndeclaredRealizationFallback,
            fixture.service.pump(fixture.frame),
        );
        try std.testing.expectEqualDeep(head, fixture.namespace.store.head);
        try std.testing.expectEqual(0, witness.fallbacks());
        try expectHostFallbacks(&fixture, .ping, "0");
        witness.require(false);
        return;
    }
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(1, witness.fallbacks());
    try expectHostFallbacks(&fixture, .ping, "1");
    try expectHostFallbacks(&fixture, .initialize, "1");
    try std.testing.expectEqual(id, fixture.service.residents.active.?.task);
    const returned = fixture.service.residents.active.?.driver.root;
    try std.testing.expectEqual(.direct, try witness.rootRealization(returned));
    var advanced = try fixture.service.task(fixture.frame, id);
    defer advanced.deinit();
    try std.testing.expectEqual(2, advanced.value.execution_revision);
}

test "an undeclared core-only root is detected before parkCapsule or realize declares its episode" {
    try law(declaringFallbackLaw());
}

const Declaration = enum { park, realize };

fn declaringFallbackLaw() !void {
    for ([_]Declaration{ .park, .realize }) |declaration| {
        for ([_]bool{ true, false }) |strict| try declaringFallback(declaration, strict);
    }
}

fn declaringFallback(declaration: Declaration, strict: bool) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, .direct);
    const witness = fixture.launch.witness();
    witness.require(strict);
    _ = try directYielder(&fixture, "declaring-yielder");
    const root = fixture.service.residents.active.?.driver.root;
    try witness.convertUndeclared(root);
    try std.testing.expectEqual(.core, try witness.rootRealization(root));
    const declared = declareEpisode(&fixture, root, declaration);
    if (strict) {
        witness.require(false);
        try std.testing.expectError(error.UndeclaredRealizationFallback, declared);
        try std.testing.expectEqual(0, witness.fallbacks());
        return;
    }
    try declared;
    try std.testing.expectEqual(1, witness.fallbacks());
}

fn declareEpisode(
    fixture: *FairSchedulingFixture,
    root: *evaluator.Root,
    declaration: Declaration,
) !void {
    switch (declaration) {
        .park => _ = try root.parkCapsule(fixture.frame, outward_provenance),
        .realize => {
            const roots = fixture.launch.launched.?.roots;
            const runtime = try roots.retainRuntime();
            defer roots.host().releaseRuntime(runtime) catch |err| {
                std.debug.panic("declared runtime release failed: {s}", .{@errorName(err)});
            };
            var context: u8 = 0;
            _ = try root.realize(runtime, outward_provenance, .{
                .context = &context,
                .publish = rejectSwitch,
            });
        },
    }
}

fn rejectSwitch(_: *anyopaque, _: []const u8, _: []const u8) kosmos.Capsule.SwitchDecision {
    return .rejected;
}

fn expectHostFallbacks(
    fixture: *FairSchedulingFixture,
    method: native.protocol.Method,
    expected: []const u8,
) !void {
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service };
    var connection: native.testing.Connection(FairTypes) = .{
        .application = &fixture.application,
        .instance = "fallback-host",
        .artifact_identity = @splat(0),
        .client = &client,
        .status = fixture.launch.witness().status(),
    };
    var params = native.json.object();
    var versions: std.array_list.Managed(native.json.Value) = .init(fixture.frame);
    try versions.append(native.json.string(native.protocol.version));
    try native.json.put(fixture.frame, &params, "protocol_versions", .{ .array = versions });
    if (method != .initialize) connection.initialized = true;
    const response = try connection.call(fixture.frame, .{
        .id = .{ .integer = 1 },
        .method = method,
        .params = if (method == .initialize) params else native.json.object(),
    });
    const result = native.json.get(response, "result") orelse return error.MissingResult;
    const fallbacks = native.json.get(result, "realization_fallbacks") orelse
        return error.MissingRealizationFallbacks;
    try std.testing.expectEqualStrings(expected, try native.json.text(fallbacks));
}

fn fencedFallback(strict: bool, convert: bool, closing: bool) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, .direct);
    const witness = fixture.launch.witness();
    witness.require(strict);
    defer witness.require(false);
    _ = try directYielder(&fixture, "fenced-fallback");
    if (convert) try witness.convertUndeclared(fixture.service.residents.active.?.driver.root);
    fixture.namespace.fence();
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(fixture.service));
    const result = if (closing)
        Lifecycle.release(&fixture.service, fixture.frame, .close)
    else
        Lifecycle.retireAll(&fixture.service, fixture.frame);
    if (strict and convert) {
        try std.testing.expectError(error.UndeclaredRealizationFallback, result);
        try std.testing.expect(fixture.service.residents.active.?.driver.live());
        try std.testing.expectEqual(0, witness.fallbacks());
        return;
    }
    try result;
    try std.testing.expectEqual(@as(u64, @intFromBool(convert)), witness.fallbacks());
    try std.testing.expect(fixture.service.residents.active == null);
}

test "undeclared core-only fallback: fenced retirement observes undeclared root conversion" {
    try law(fencedFallback(true, true, false));
}

test "undeclared core-only fallback: fenced closing counts a root conversion exactly once" {
    try law(fencedFallback(false, true, true));
}

test "undeclared core-only fallback: fenced retirement accepts a root still at home" {
    try law(fencedFallback(true, false, false));
}

fn crossTaskFallback(strict: bool) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, .direct);
    const witness = fixture.launch.witness();
    witness.require(strict);
    const first = (try fixture.service.submit(fixture.frame, "fallback-first", 0)).receipt.task;
    const second = (try fixture.service.submit(fixture.frame, "fallback-second", 0)).receipt.task;
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(first, fixture.service.residents.active.?.task);
    try witness.convertUndeclared(fixture.service.residents.active.?.driver.root);
    const converted = fixture.service.residents.active.?.driver.root;
    try std.testing.expectEqual(.core, try witness.rootRealization(converted));
    const head = fixture.namespace.store.head;
    if (strict) {
        try std.testing.expectError(
            error.UndeclaredRealizationFallback,
            fixture.service.pump(fixture.frame),
        );
        try std.testing.expectEqualDeep(head, fixture.namespace.store.head);
        try std.testing.expectEqual(first, fixture.service.residents.active.?.task);
        witness.require(false);
        return;
    }
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(1, witness.fallbacks());
    try expectHostFallbacks(&fixture, .ping, "1");
    try std.testing.expectEqual(second, fixture.service.residents.active.?.task);
    const returned = fixture.service.residents.active.?.driver.root;
    try std.testing.expectEqual(.direct, try witness.rootRealization(returned));
}

fn failRealizationBeforeConversion(fixture: *FairSchedulingFixture, id: [16]u8) !void {
    var saved = try fixture.service.task(fixture.frame, id);
    defer saved.deinit();
    const head = fixture.namespace.store.head;
    for (0..1 << 16) |offset| {
        fixture.failing.fail_index = fixture.failing.alloc_index + offset;
        const result = fixture.service.workspaceRealizeController(
            fixture.frame,
            "episode-realize",
            id,
            .{
                .expected = .{ .cut = .{
                    .epoch = saved.value.controller_epoch,
                    .execution_revision = saved.value.execution_revision,
                    .realization_revision = saved.value.realization_revision,
                } },
                .runtime = .{ .packaged = .{} },
            },
        );
        fixture.failing.fail_index = std.math.maxInt(usize);
        try std.testing.expectError(error.OutOfMemory, result);
        try std.testing.expect(!fixture.namespace.store.fenced);
        try std.testing.expectEqualDeep(head, fixture.namespace.store.head);
        const active = fixture.service.residents.active orelse continue;
        const witness = fixture.launch.witness();
        if (try witness.rootRealization(active.driver.root) == .direct) {
            try std.testing.expect(!witness.coreEpisode(active.driver.root));
            continue;
        }
        if (witness.coreEpisode(active.driver.root)) return;
    }
    return error.UnreachedEpisodeFault;
}

fn handRoot(fixture: *ControllerMicroprogressFixture, id: [16]u8) !void {
    try handTurn(&fixture.service, &fixture.namespace, fixture.frame, id);
}

pub fn handTurn(
    service: anytype,
    namespace: *native.Namespace,
    frame: std.mem.Allocator,
    id: [16]u8,
) !void {
    var saved = try service.task(frame, id);
    defer saved.deinit();
    try std.testing.expect(saved.value.current_occurrence == null);
    try std.testing.expect(saved.value.cancellation == null);
    if (service.residents.active) |previous| {
        try previous.driver.retire();
        try previous.driver.destroy();
        service.residents.active = null;
    }
    const checkpoint = try namespace.store.object(frame, saved.value.checkpoint, null);
    const root = try service.roots.start(
        service.allocator,
        id,
        .{ .state = checkpoint },
        service.execution(.{ .task = id }, saved.value.execution_revision + 1),
    );
    const control: protocol.Control =
        if (saved.value.outcome_kind == .yielded) .resume_yield else .none;
    const request = native.testing.root_turns.request(control, false);
    try root.begin(request);
    var custody: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&id, &custody, .{});
    const suspension = try (try root.retainTurn(service.allocator, .{
        .execution = native.testing.state.controllerExecutionIdentity(id),
        .custody = custody,
        .publication = .{
            .digest = saved.value.checkpoint.digest,
            .bytes = saved.value.checkpoint.bytes,
        },
    })).value(root);
    defer suspension.deinit(service.allocator);
    service.residents.active = .{
        .task = id,
        .execution_revision = saved.value.execution_revision,
        .realization_revision = saved.value.realization_revision,
        .driver = .{ .root = root },
        .root_control = try protean.contracts.encodeOwned(
            protocol.Control,
            service.allocator,
            control,
        ),
        .root_quantum = request.quantum,
    };
}

fn rootPending(namespace: *native.Namespace, frame: std.mem.Allocator, id: [16]u8) !bool {
    const identity = native.testing.state.controllerExecutionIdentity(id);
    const bytes = (try namespace.store.recordBytes(frame, "root_operation", identity, id)) orelse
        return false;
    const saved =
        try protean.contracts.decodeOwned(native.testing.state.RootOperation, frame, bytes);
    return saved.value.pending != null;
}

fn expectArchiveCut(frame: std.mem.Allocator, path: []const u8, id: [16]u8) !void {
    const archive = native.testing.archive;
    var reader = try archive.Reader.open(frame, path);
    defer reader.deinit();
    const identity = native.testing.state.controllerExecutionIdentity(id);
    const body = archive.record(reader.manifest.value, .root_operation, identity) orelse return;
    const bytes = try reader.object(frame, body, null);
    const saved =
        try protean.contracts.decodeOwned(native.testing.state.RootOperation, frame, bytes);
    try std.testing.expect(saved.value.pending == null);
}

fn resumeParked(service: anytype, frame: std.mem.Allocator, id: [16]u8) !void {
    var parked = try service.task(frame, id);
    defer parked.deinit();
    if (parked.value.schedule != .parked) return;
    _ = try service.resumeTask(frame, "resume-realization", id, parked.value.revision);
}

fn finishHome(
    service: anytype,
    witness: *evaluator.Witness,
    frame: std.mem.Allocator,
    id: [16]u8,
    home: evaluator.Realization,
) !void {
    for (0..4096) |_| {
        if (try service.pump(frame) == .idle) break;
        const active = service.residents.active orelse continue;
        if (active.root_control == null)
            try std.testing.expectEqual(home, try witness.rootRealization(active.driver.root));
    } else return error.UnfinishedHomeRound;
    try std.testing.expectEqual(0, witness.fallbacks());
    var finished = try service.task(frame, id);
    defer finished.deinit();
    try std.testing.expectEqual(.completed, finished.value.outcome_kind);
}

fn finishLegacy(
    service: anytype,
    witness: *evaluator.Witness,
    frame: std.mem.Allocator,
    id: [16]u8,
    home: evaluator.Realization,
) !void {
    try resumeParked(service, frame, id);
    for (0..4096) |_| {
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        const active = service.residents.active.?;
        try std.testing.expectEqual(.core, try witness.rootRealization(active.driver.root));
        try std.testing.expect(witness.coreEpisode(active.driver.root));
        var current = try service.task(frame, id);
        defer current.deinit();
        if (current.value.execution_revision != 0) break;
        try std.testing.expect(active.root_control != null);
    } else return error.UnfinishedLegacyOperation;
    try std.testing.expect(service.residents.active.?.root_control == null);
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    const returned = service.residents.active.?.driver.root;
    try std.testing.expectEqual(home, try witness.rootRealization(returned));
    if (home != .core) try std.testing.expect(!witness.coreEpisode(returned));
    try finishHome(service, witness, frame, id, home);
}

fn legacyOwner(fixture: *ControllerMicroprogressFixture) !void {
    try fixture.initImageWithLength(law_image_length);
    try fixture.initApplication();
    try fixture.initPaths();
    try fixture.initOwner();
    try std.testing.expectEqual(.core, fixture.launch.witness().realization());
}

fn legacyPark(fixture: *ControllerMicroprogressFixture) ![16]u8 {
    fixture.submitted = try fixture.service.submit(fixture.frame, "legacy-operation", 10);
    const id = fixture.submitted.receipt.task;
    try handRoot(fixture, id);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expect(fixture.service.residents.active.?.root_control != null);
    try fixture.service.park(fixture.frame);
    var parked = try fixture.service.task(fixture.frame, id);
    defer parked.deinit();
    try std.testing.expectEqual(0, parked.value.execution_revision);
    try std.testing.expect(try rootPending(&fixture.namespace, fixture.frame, id));
    return id;
}

test "legacy outer operations finish without a prior pair and return home inside the executor" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    const service = &fixture.service;
    const support = @import("workspace_test_support.zig");
    try support.requireUnpairedReference(service, service.roots.source().prepared);
    const task = try legacyPark(&fixture);
    const pending = (try rootRow(&fixture.namespace, fixture.frame, task)).pending.?;
    try std.testing.expect(pending.attempt == null and pending.omission == null);
    try reopenOnHome(&fixture, .direct);
    const witness = fixture.launch.witness();
    try finishLegacy(service, witness, fixture.frame, task, .direct);
    try std.testing.expectEqual(1, service.scheduling.resident_opens);
}

test "read-only namespace distinguishes a null pair from a missing field" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    const task = try legacyPark(&fixture);
    const a = fixture.frame;
    try fixture.service.close(a);
    fixture.service_live = false;
    const store = &fixture.namespace.store;
    const image = fixture.application.image_identity;
    _ = try store.auditRetention(fixture.handlers, image);
    const State = native.testing.state;
    const row = try rootRow(&fixture.namespace, a, task);
    const pending = row.pending.?;
    try std.testing.expect(pending.pair == null);
    const full = try contracts.encodeOwned(State.RootOperation, a, row);
    const turn = try contracts.encodeOwned(State.OuterOperation, a, pending);
    const prior = try std.mem.replaceOwned(u8, a, full, turn, turn[0 .. turn.len - 1]);
    try std.testing.expectEqual(full.len, prior.len + 1);
    const digest = native.testing.digest(full);
    {
        try store.begin();
        defer store.rollback();
        const body = try store.putObject(prior);
        try store.database.run(
            "INSERT INTO dependencies SELECT ?,?,child,child_bytes " ++
                "FROM dependencies WHERE parent=?",
            &.{
                .{ .blob = &body.digest },
                .{ .integer = @intCast(body.bytes) },
                .{ .blob = &digest },
            },
        );
        try store.database.run("UPDATE records SET body=? WHERE body=?", &.{
            .{ .blob = &body.digest }, .{ .blob = &digest },
        });
        try std.testing.expectEqual(1, try store.database.changes());
        try std.testing.expectError(error.Truncated, store.auditRetention(fixture.handlers, image));
        try std.testing.expect(store.fenced);
    }
    try fixture.namespace.close();
    fixture.namespace_live = false;
    fixture.namespace = try native.Namespace.open(fixture.a, fixture.io, fixture.path);
    fixture.namespace_live = true;
    _ = try fixture.namespace.store.auditRetention(fixture.handlers, image);
    try std.testing.expectEqualDeep(row, try rootRow(&fixture.namespace, a, task));
}

test "a retained root turn on a fenced pair restarts from its checkpoint" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    const owner = service.certifier.?;
    const identity = native.testing.state.controllerExecutionIdentity(id);
    const stored =
        (try fixture.namespace.store.recordBytes(frame, "root_operation", identity, id)).?;
    const retained =
        try protean.contracts.decodeOwned(native.testing.state.RootOperation, frame, stored);
    try std.testing.expectEqual(true, retained.value.pending.?.attempt != null);
    const attempt = retained.value.pending.?.attempt.?;
    const pair: native.certification.Pair = .{
        .artifact = attempt.artifact,
        .compiler = attempt.compiler,
        .code = attempt.code,
    };
    try fixture.namespace.store.begin();
    try owner.importFence(pair, .{});
    try fixture.namespace.commit("certification.test-fence");
    try resumeParked(service, frame, id);
    const fenced = try owner.pairState(pair);
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    try std.testing.expectEqual(false, try rootPending(&fixture.namespace, frame, id));
    if (service.residents.active) |active| if (contracts.eql(active.task, id))
        try std.testing.expect(!active.driver.root.attemptOpen());
    for (0..256) |_| {
        if (try service.pump(frame) == .idle) break;
        const active = service.residents.active orelse continue;
        if (contracts.eql(active.task, id))
            try std.testing.expect(!active.driver.root.attemptOpen());
    } else return error.TurnNotSettled;
    var finished = try service.task(frame, id);
    defer finished.deinit();
    try std.testing.expectEqual(.completed, finished.value.outcome_kind);
    try std.testing.expect(!try rootPending(&fixture.namespace, frame, id));
    const settled = try owner.pairState(pair);
    try std.testing.expectEqual(fenced.ordinal, settled.ordinal);
    try std.testing.expectEqual(fenced.publications, settled.publications);
    const key: native.certification.Id = attempt.key;
    if (try owner.selection(id)) |chosen| try std.testing.expect(!contracts.eql(chosen.key, key));
    const jobs = try owner.jobs(frame);
    for (jobs) |job| try std.testing.expect(!contracts.eql(job.key, key));
    try std.testing.expectError(error.AttemptFenced, owner.reopen(frame, attempt));
}

fn rootRow(
    namespace: *native.Namespace,
    frame: std.mem.Allocator,
    id: [16]u8,
) !native.testing.state.RootOperation {
    const identity = native.testing.state.controllerExecutionIdentity(id);
    const bytes = (try namespace.store.recordBytes(frame, "root_operation", identity, id)).?;
    const saved =
        try protean.contracts.decodeOwned(native.testing.state.RootOperation, frame, bytes);
    return saved.value;
}

fn settleRefusal(fixture: *ControllerMicroprogressFixture, id: [16]u8) !native.testing.state.Task {
    for (0..4096) |_| {
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        _ = try fixture.service.pump(fixture.frame);
        const current = (try fixture.service.task(fixture.frame, id)).value;
        if (current.blocker == .publication_refused or current.execution_revision != 0)
            return current;
    }
    return error.TurnNotSettled;
}

fn blockedTurn(fixture: *ControllerMicroprogressFixture, id: [16]u8) !native.testing.state.Task {
    for (0..4096) |_| {
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        _ = try fixture.service.pump(fixture.frame);
        const current = (try fixture.service.task(fixture.frame, id)).value;
        if (current.blocker == .publication_refused) return current;
    }
    return error.TurnNotBlocked;
}

const Injected = union(enum) {
    cut: evaluator.Cut,
    kosmos: kosmos.Error,
    pump: kosmos.Error,
    adopt: kosmos.Error,
};

fn refusedOwner(fixture: *ControllerMicroprogressFixture, injected: Injected, times: u32) ![16]u8 {
    try legacyOwner(fixture);
    const id = try legacyPark(fixture);
    switch (injected) {
        .cut => |cause| evaluator.refusals = .{ .cause = cause, .times = times },
        .kosmos => |err| evaluator.kosmos_refusals = .{ .err = err, .times = times },
        .pump => |err| evaluator.kosmos_refusals = .{ .err = err, .times = times, .site = .pump },
        .adopt => |err| evaluator.kosmos_refusals = .{ .err = err, .times = times, .site = .adopt },
    }
    try resumeParked(&fixture.service, fixture.frame, id);
    return id;
}

fn injectedFired() u32 {
    return evaluator.refusals.fired + evaluator.kosmos_refusals.fired;
}

fn clearInjections() void {
    evaluator.refusals = .{};
    evaluator.kosmos_refusals = .{};
    evaluator.outcomes = .{};
}

fn expectRefusalJson(
    value: native.json.Value,
    name: []const u8,
    class: []const u8,
    count: []const u8,
) !void {
    const get = native.json.get;
    try std.testing.expectEqualStrings(name, get(value, "error").?.string);
    try std.testing.expectEqualStrings(class, get(value, "class").?.string);
    try std.testing.expectEqualStrings(count, get(value, "count").?.string);
    try std.testing.expectEqualStrings("", get(value, "reason").?.string);
}

test "root cut refusal: both stored names must fit their fixed fields" {
    const Cut = native.testing.state.CutRecord;
    const Name = native.testing.state.CutName;
    const limit = @typeInfo(@FieldType(Name, "bytes")).array.len;
    const text: [limit]u8 = @splat('x');
    var cut: Cut = .{ .premises = @splat(0) };
    try cut.validateNames();
    cut.@"error" = .of(&text);
    cut.reason = .of(&text);
    try cut.validateNames();
    try std.testing.expectEqualSlices(u8, &text, try cut.@"error".text());
    try std.testing.expectEqualSlices(u8, &text, try cut.reason.text());
    inline for (.{ "error", "reason" }) |field| {
        var candidate = cut;
        @field(candidate, field).len = limit + 1;
        try std.testing.expectError(error.InvalidArchive, candidate.validateNames());
    }
}

test "root cut refusal: the reason Kosmos recorded survives the failure arm" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try std.testing.expectError(error.InvalidInput, kosmos.Capsule.read(std.testing.allocator, ""));
    const recorded = kosmos.Diagnostics.refusal();
    try std.testing.expect(recorded.len != 0);
    const id = try refusedOwner(&fixture, .{ .kosmos = error.InvalidInput }, std.math.maxInt(u32));
    const frame = fixture.frame;
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    const refusal = (try rootRow(&fixture.namespace, frame, id)).cut.?;
    try std.testing.expectEqualStrings(recorded, try refusal.reason.text());
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service };
    var params = native.json.object();
    const hex = try frame.dupe(u8, &std.fmt.bytesToHex(id, .lower));
    try native.json.put(frame, &params, "task_id", native.json.string(hex));
    const status = try client.call(frame, .@"task.status", params);
    const shown = native.json.get(status, "refusal").?;
    try std.testing.expectEqualStrings(recorded, native.json.get(shown, "reason").?.string);
}

test "root cut refusal: a deterministic one blocks the task and refuses its resume" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, std.math.maxInt(u32));
    const frame = fixture.frame;
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.parked, blocked.schedule);
    const refusal = (try rootRow(&fixture.namespace, frame, id)).cut.?;
    try std.testing.expectEqual(.deterministic, refusal.class.?);
    try std.testing.expectEqual(1, refusal.refusals);
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service };
    var params = native.json.object();
    const hex = try frame.dupe(u8, &std.fmt.bytesToHex(id, .lower));
    try native.json.put(frame, &params, "task_id", native.json.string(hex));
    const status = try client.call(frame, .@"task.status", params);
    const shown = native.json.get(status, "refusal").?;
    try expectRefusalJson(shown, "UnsupportedProducer", "deterministic", "1");
    try std.testing.expectError(
        error.PublicationRefused,
        fixture.service.resumeTask(frame, "refused-resume", id, blocked.revision),
    );
    try std.testing.expectEqualStrings("cancel_or_change_premises", client.refusalHint());
    const details = try native.client.refusalJson(frame, client.refusal());
    try expectRefusalJson(details, "UnsupportedProducer", "deterministic", "1");
    try std.testing.expectEqual(.idle, try fixture.service.pump(frame));
    try std.testing.expectEqual(1, injectedFired());
}

test "root cut refusal: a stale resume of a refused task is stale before it is refused" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, std.math.maxInt(u32));
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try std.testing.expectError(
        error.StaleRevision,
        fixture.service.resumeTask(fixture.frame, "stale-resume", id, blocked.revision - 1),
    );
}

const HeldAttempt = struct {
    key: native.certification.Id,
    pair: native.certification.Pair,
    before: native.certification.PairState,
};

fn heldAttempt(fixture: *ControllerMicroprogressFixture, id: [16]u8) !HeldAttempt {
    const attempt = (try rootRow(&fixture.namespace, fixture.frame, id)).pending.?.attempt.?;
    const pair: native.certification.Pair =
        .{ .artifact = attempt.artifact, .compiler = attempt.compiler, .code = attempt.code };
    return .{
        .key = attempt.key,
        .pair = pair,
        .before = try fixture.service.certifier.?.pairState(pair),
    };
}

fn expectUnsettled(fixture: *ControllerMicroprogressFixture, held: HeldAttempt) !void {
    const owner = fixture.service.certifier.?;
    const now = try owner.pairState(held.pair);
    try std.testing.expectEqual(held.before.ordinal, now.ordinal);
    try std.testing.expectEqual(held.before.refusals, now.refusals);
    try std.testing.expectEqual(held.before.overflow, now.overflow);
    for (try owner.jobs(fixture.frame)) |job|
        try std.testing.expect(!contracts.eql(job.key, held.key));
}

fn expectPublishedUnder(fixture: *ControllerMicroprogressFixture, held: HeldAttempt) !void {
    const owner = fixture.service.certifier.?;
    const after = try owner.pairState(held.pair);
    try std.testing.expectEqual(held.before.ordinal + 1, after.ordinal);
    try std.testing.expectEqual(held.before.publications + 1, after.publications);
    try std.testing.expectEqual(held.before.refusals, after.refusals);
    try std.testing.expectEqual(held.before.overflow, after.overflow);
    var published: ?native.certification.Job = null;
    for (try owner.jobs(fixture.frame)) |job| if (contracts.eql(job.key, held.key)) {
        try std.testing.expectEqual(null, published);
        published = job;
    };
    try std.testing.expectEqual(.publication, published.?.outcome);
    try std.testing.expectEqual(after.ordinal, published.?.ordinal);
    try std.testing.expect(try fixture.service.certify());
    try std.testing.expect(try fixture.service.certify());
    try std.testing.expect(!try fixture.service.certify());
    const compared = try owner.pairState(held.pair);
    try std.testing.expectEqual(compared.publications, compared.agreements);
    try std.testing.expectEqual(0, compared.incomplete);
    try std.testing.expectEqual(0, compared.fenced);
}

fn restartOwner(fixture: *ControllerMicroprogressFixture) !void {
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.namespace.close();
    fixture.namespace_live = false;
    fixture.namespace = try native.Namespace.open(fixture.a, fixture.io, fixture.path);
    fixture.namespace_live = true;
    fixture.service = try native.tasks.Service(FairTypes).init(
        fixture.a,
        fixture.io,
        &fixture.namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        fixture.profile,
    );
    fixture.service_live = true;
}

test "root cut refusal: a transient one that clears commits under the turn's original key" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 2);
    const held = try heldAttempt(&fixture, id);
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(2, injectedFired());
    try std.testing.expectEqual(null, settled.blocker);
    try std.testing.expectEqual(1, settled.execution_revision);
    try std.testing.expectEqual(null, (try rootRow(&fixture.namespace, fixture.frame, id)).cut);
    try expectPublishedUnder(&fixture, held);
}

test "root cut refusal: a blocked transient turn resumes under its key after a restart" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 3);
    const held = try heldAttempt(&fixture, id);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(3, injectedFired());
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try std.testing.expectEqual(null, fixture.service.residents.active);
    const parked = (try rootRow(&fixture.namespace, fixture.frame, id)).pending.?.attempt.?;
    try std.testing.expectEqual(held.key, parked.key);
    try expectUnsettled(&fixture, held);
    try restartOwner(&fixture);
    try expectUnsettled(&fixture, held);
    _ = try fixture.service.resumeTask(fixture.frame, "transient-restart", id, blocked.revision);
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(3, injectedFired());
    try std.testing.expectEqual(null, settled.blocker);
    try std.testing.expectEqual(1, settled.execution_revision);
    try expectPublishedUnder(&fixture, held);
}

test "root cut refusal: a cancel retires a blocked transient turn's key without settling it" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 3);
    const held = try heldAttempt(&fixture, id);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    _ = try fixture.service.requestCancel(fixture.frame, "transient-cancel", id, "stop");
    try pumpIdle(&fixture);
    try expectOutcome(&fixture, id, .cancelled);
    try std.testing.expectEqual(null, (try rootRow(&fixture.namespace, fixture.frame, id)).pending);
    const owner = fixture.service.certifier.?;
    const after = try owner.pairState(held.pair);
    try std.testing.expectEqual(held.before.refusals, after.refusals);
    try std.testing.expectEqual(held.before.overflow, after.overflow);
    try std.testing.expectEqual(
        after.publications - held.before.publications,
        after.ordinal - held.before.ordinal,
    );
    if (try owner.selection(id)) |chosen|
        try std.testing.expect(!contracts.eql(chosen.key, held.key));
    for (try owner.jobs(fixture.frame)) |job|
        try std.testing.expect(!contracts.eql(job.key, held.key));
}

test "root cut refusal: a deterministic one settles its job under the refused turn's revision" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.InvalidInput }, 1);
    const held = try heldAttempt(&fixture, id);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    var refused: ?native.certification.Job = null;
    for (try fixture.service.certifier.?.jobs(fixture.frame)) |job| {
        if (!contracts.eql(job.key, held.key)) continue;
        try std.testing.expectEqual(null, refused);
        refused = job;
    }
    try std.testing.expectEqual(.refusal, refused.?.outcome);
    try std.testing.expectEqual(held.before.ordinal + 1, refused.?.ordinal);
    try std.testing.expectEqual(blocked.execution_revision + 1, refused.?.revision);
}

fn expectRefusalSettled(
    fixture: *ControllerMicroprogressFixture,
    held: HeldAttempt,
    revision: u64,
) !void {
    const owner = fixture.service.certifier.?;
    const after = try owner.pairState(held.pair);
    try std.testing.expectEqual(held.before.ordinal + 1, after.ordinal);
    try std.testing.expectEqual(held.before.refusals + 1, after.refusals);
    var settled: usize = 0;
    for (try owner.jobs(fixture.frame)) |job| if (contracts.eql(job.key, held.key)) {
        try std.testing.expectEqual(.refusal, job.outcome);
        try std.testing.expectEqual(after.ordinal, job.ordinal);
        try std.testing.expectEqual(revision, job.revision);
        settled += 1;
    };
    const kind = @backingInt(native.certification.Kind.overflow);
    for (try fixture.namespace.store.certifications(fixture.frame, kind)) |raw| {
        const row = std.mem.bytesToValue(native.certification.Overflow, raw);
        if (!contracts.eql(row.key, held.key)) continue;
        try std.testing.expectEqual(.refusal, row.outcome);
        try std.testing.expectEqual(after.ordinal, row.ordinal);
        try std.testing.expectEqual(revision, row.revision);
        try std.testing.expect(row.bytes > 0);
        settled += 1;
    }
    try std.testing.expectEqual(1, settled);
}

test "root cut refusal: an owner refusal after publication settles the captured attempt" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, 1);
    const held = try heldAttempt(&fixture, id);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try expectRefusalSettled(&fixture, held, blocked.execution_revision + 1);
}

test "root cut refusal: a Kosmos refusal settles the captured attempt" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.InvalidInput }, 1);
    const held = try heldAttempt(&fixture, id);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try expectRefusalSettled(&fixture, held, blocked.execution_revision + 1);
}

test "root cut refusal: a Capacity refusal settles the reopened attempt with its key and bytes" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Capacity }, 2);
    const held = try heldAttempt(&fixture, id);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(2, injectedFired());
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try expectRefusalSettled(&fixture, held, blocked.execution_revision + 1);
    if ((try rootRow(&fixture.namespace, fixture.frame, id)).pending) |turn| {
        try std.testing.expectEqual(null, turn.attempt);
        try std.testing.expectEqual(null, turn.omission);
    }
}

test "root cut refusal: an OutOfMemory drop keeps the reopened attempt's key and bytes in its row" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.OutOfMemory }, 1);
    try expectDroppedPublication(&fixture, id);
}

test "root cut refusal: a Capacity drop at a pump retries and keeps the reopened attempt's key" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .pump = error.Capacity }, 1);
    try expectDroppedPublication(&fixture, id);
}

fn refusedCut(
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
) !native.testing.state.CutRecord {
    for (0..4096) |_| {
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        _ = try fixture.service.pump(fixture.frame);
        if ((try rootRow(&fixture.namespace, fixture.frame, id)).cut) |cut| return cut;
    }
    return error.TurnNotRefused;
}

test "root cut refusal: a transient refusal at the restore's adopt retries under the slot's key" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .adopt = error.Busy }, 1);
    const held = try heldAttempt(&fixture, id);
    const cut = try refusedCut(&fixture, id);
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expectEqual(1, cut.refusals);
    try std.testing.expectEqual(.transient, cut.class.?);
    try std.testing.expectEqualStrings("Busy", try cut.@"error".text());
    const parked = (try rootRow(&fixture.namespace, fixture.frame, id)).pending.?.attempt.?;
    try std.testing.expectEqual(held.key, parked.key);
    try expectUnsettled(&fixture, held);
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(null, settled.blocker);
    try std.testing.expectEqual(1, settled.execution_revision);
    try expectPublishedUnder(&fixture, held);
}

test "root cut refusal: a deterministic refusal at the restore's adopt blocks and settles once" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .adopt = error.InvalidInput }, 1);
    const held = try heldAttempt(&fixture, id);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    const row = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqual(.deterministic, row.cut.?.class.?);
    try std.testing.expectEqualStrings("InvalidInput", try row.cut.?.@"error".text());
    try std.testing.expectEqual(null, row.pending.?.attempt);
    const owner = fixture.service.certifier.?;
    const after = try owner.pairState(held.pair);
    try std.testing.expectEqual(held.before.ordinal + 1, after.ordinal);
    try std.testing.expectEqual(held.before.refusals + 1, after.refusals);
    for (try owner.jobs(fixture.frame)) |job|
        try std.testing.expect(!contracts.eql(job.key, held.key));
}

fn expectDroppedPublication(fixture: *ControllerMicroprogressFixture, id: [16]u8) !void {
    const held = try heldAttempt(fixture, id);
    const settled = try settleRefusal(fixture, id);
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expectEqual(null, settled.blocker);
    try std.testing.expectEqual(1, settled.execution_revision);
    const owner = fixture.service.certifier.?;
    const after = try owner.pairState(held.pair);
    try std.testing.expectEqual(held.before.ordinal + 1, after.ordinal);
    try std.testing.expectEqual(held.before.refusals, after.refusals);
    var omitted: usize = 0;
    const kind = @backingInt(native.certification.Kind.overflow);
    for (try fixture.namespace.store.certifications(fixture.frame, kind)) |raw| {
        const row = std.mem.bytesToValue(native.certification.Overflow, raw);
        if (!contracts.eql(row.task, id)) continue;
        try std.testing.expectEqual(.publication, row.outcome);
        try std.testing.expectEqual(after.ordinal, row.ordinal);
        try std.testing.expect(contracts.eql(row.key, held.key));
        try std.testing.expect(row.bytes > 0);
        omitted += 1;
    }
    try std.testing.expectEqual(1, omitted);
    for (try owner.jobs(fixture.frame)) |job|
        try std.testing.expect(!contracts.eql(job.key, held.key));
}

var refusal_commit_faults: u32 = 0;

fn failRefusalCommit(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
    if (!std.mem.eql(u8, transition, "task.blocked")) return;
    refusal_commit_faults += 1;
    return error.InjectedFault;
}

test "root cut refusal: a fault at the refusal's commit leaves the refused attempt settled once" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.InvalidInput }, 1);
    const held = try heldAttempt(&fixture, id);
    refusal_commit_faults = 0;
    fixture.namespace.store.observe_transition = failRefusalCommit;
    for (0..4096) |_| {
        _ = fixture.service.pump(fixture.frame) catch break;
        if (refusal_commit_faults != 0) break;
    } else return error.FaultNotReached;
    fixture.namespace.store.observe_transition = null;
    try std.testing.expectEqual(1, refusal_commit_faults);
    try std.testing.expectEqual(1, injectedFired());
    try restartOwner(&fixture);
    const restarted = (try fixture.service.task(fixture.frame, id)).value;
    _ = try fixture.service.resumeTask(fixture.frame, "fault-restart", id, restarted.revision);
    _ = try settleRefusal(&fixture, id);
    const after = try fixture.service.certifier.?.pairState(held.pair);
    try std.testing.expectEqual(held.before.ordinal + 1, after.ordinal);
    var keyed: usize = 0;
    for (try fixture.service.certifier.?.jobs(fixture.frame)) |job| {
        if (!contracts.eql(job.key, held.key)) continue;
        try std.testing.expectEqual(after.ordinal, job.ordinal);
        keyed += 1;
    }
    try std.testing.expectEqual(1, keyed);
}

test "root cut refusal: a prior publication leaves the same unhanded stamp across executors" {
    var reference: ?u64 = null;
    for ([_]evaluator.Realization{ .core, .direct, .lockstep }) |selected| {
        var fixture: ControllerMicroprogressFixture = .{ .moving = false };
        defer fixture.deinit();
        defer clearInjections();
        try fixture.initImageWithLength(law_image_length);
        try fixture.initApplication();
        try fixture.initPaths();
        fixture.launch.selection = selected;
        try fixture.initOwner();
        const frame = fixture.frame;
        const service = &fixture.service;
        const id = (try service.submit(frame, "prior-publication", 10)).receipt.task;
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        const active = service.residents.active orelse return error.MissingRoot;
        try std.testing.expectEqual(1, active.execution_revision);
        try std.testing.expectEqual(null, active.root_control);
        const witness = fixture.launch.witness();
        try std.testing.expectEqual(selected, try witness.rootRealization(active.driver.root));
        const position = try active.driver.root.outerRevision();
        evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .publish, .times = 1 };
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        try std.testing.expectEqual(1, injectedFired());
        const row = try rootRow(&fixture.namespace, frame, id);
        try std.testing.expectEqual(1, row.execution_revision);
        try std.testing.expectEqual(null, row.pending);
        try std.testing.expectEqual(.transient, row.cut.?.class.?);
        const stamp = row.cut.?.at.?;
        try std.testing.expectEqual(null, stamp.capsule);
        try std.testing.expectEqual(position, stamp.revision);
        if (reference) |expected| try std.testing.expectEqual(expected, stamp.revision);
        reference = stamp.revision;
    }
}

test "root cut refusal: a fresh program turn restarts from its checkpoint under a new key" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    fixture.submitted = try fixture.service.submit(fixture.frame, "fresh-transient", 10);
    const id = fixture.submitted.receipt.task;
    const first = fixture.namespace.attempt_keys.issued + 1;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1 };
    for (0..64) |_| {
        _ = try fixture.service.pump(fixture.frame);
        if (injectedFired() != 0) break;
    } else return error.TurnNotRefused;
    const row = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqual(.transient, row.cut.?.class.?);
    if (row.pending) |turn| try std.testing.expectEqual(null, turn.attempt);
    try fixture.namespace.barrier();
    try std.testing.expectEqual(0, fixture.namespace.custody.count());
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expectEqual(null, settled.blocker);
    try std.testing.expectEqual(1, settled.execution_revision);
    var published: usize = 0;
    for (try fixture.service.certifier.?.jobs(fixture.frame)) |job| {
        if (!contracts.eql(job.task, id) or job.key.sequence < first) continue;
        try std.testing.expect(job.key.sequence > first);
        try std.testing.expectEqual(.publication, job.outcome);
        published += 1;
    }
    try std.testing.expectEqual(1, published);
}

test "root cut refusal: transient ones block after three tries and refuse a resume after eight" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, std.math.maxInt(u32));
    var blocked = try settleRefusal(&fixture, id);
    for ([_]u32{ 3, 6, 8 }, 0..) |count, resumes| {
        try std.testing.expectEqual(count, injectedFired());
        const refusal = (try rootRow(&fixture.namespace, fixture.frame, id)).cut.?;
        try std.testing.expectEqual(.transient, refusal.class.?);
        try std.testing.expectEqual(count, refusal.refusals);
        try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
        if (resumes == 2) break;
        const operation = ([_][]const u8{ "transient-1", "transient-2" })[resumes];
        _ = try fixture.service.resumeTask(fixture.frame, operation, id, blocked.revision);
        blocked = try settleRefusal(&fixture, id);
    }
    try std.testing.expectError(
        error.PublicationRefused,
        fixture.service.resumeTask(fixture.frame, "spent", id, blocked.revision),
    );
}

test "root cut refusal: a cancel abandons the turn and runs from its checkpoint" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, 1);
    const frame = fixture.frame;
    const attempt = (try rootRow(&fixture.namespace, frame, id)).pending.?.attempt.?;
    _ = try settleRefusal(&fixture, id);
    _ = try fixture.service.requestCancel(frame, "refused-cancel", id, "stop");
    const row = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expect(row.pending == null and row.cut == null);
    const owner = fixture.service.certifier.?;
    const key: native.certification.Id =
        attempt.key;
    for (0..4096) |_| {
        if (try fixture.service.pump(frame) == .idle) break;
    } else return error.TurnNotSettled;
    var cancelled = try fixture.service.task(frame, id);
    defer cancelled.deinit();
    try std.testing.expectEqual(.cancelled, cancelled.value.outcome_kind);
    try std.testing.expectEqual(1, injectedFired());
    if (try owner.selection(id)) |chosen| try std.testing.expect(!contracts.eql(chosen.key, key));
    var settled: usize = 0;
    for (try owner.jobs(frame)) |job| if (contracts.eql(job.key, key)) {
        try std.testing.expectEqual(.refusal, job.outcome);
        settled += 1;
    };
    try std.testing.expectEqual(1, settled);
}

test "root cut refusal: the resume that reaches the reopen limit is refused" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    const frame = fixture.frame;
    for (0..cut_refusals_limit - 1) |n| {
        var parked = try fixture.service.task(frame, id);
        defer parked.deinit();
        const operation = try std.fmt.allocPrint(frame, "reopen-{d}", .{n});
        _ = try fixture.service.resumeTask(frame, operation, id, parked.value.revision);
        try fixture.service.park(frame);
    }
    var parked = try fixture.service.task(frame, id);
    defer parked.deinit();
    for (0..2) |_| {
        var current = try fixture.service.task(frame, id);
        defer current.deinit();
        try std.testing.expectError(
            error.PublicationRefused,
            fixture.service.resumeTask(frame, "reopen-limit", id, current.value.revision),
        );
    }
    var blocked = try fixture.service.task(frame, id);
    defer blocked.deinit();
    try std.testing.expectEqual(.publication_refused, blocked.value.blocker.?);
    try std.testing.expectEqual(parked.value.revision + 1, blocked.value.revision);
    const refusal = (try rootRow(&fixture.namespace, frame, id)).cut.?;
    try std.testing.expectEqual(.unclassified, refusal.class.?);
    try std.testing.expectEqual(cut_refusals_limit, refusal.reopens);
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service };
    const details = try native.client.refusalJson(frame, client.refusal());
    try expectRefusalJson(details, "ReopenLimit", "unclassified", "8");
}

const cut_refusals_limit = 8;

test "root cut refusal: cancelling before or at reopen eight publishes the abandonment" {
    try abandonedRoot(0, false, .keep);
    try abandonedRoot(cut_refusals_limit - 1, true, .keep);
}

test "T-m6 root cancellation cannot lose the prior capsule floor" {
    try abandonedRoot(cut_refusals_limit - 1, false, .clear);
}

const AbandonmentFloor = enum { keep, clear, reuse };

fn abandonedRoot(cancel: usize, transfer: bool, change: AbandonmentFloor) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    for (0..cut_refusals_limit) |n| {
        var saved = try service.task(frame, id);
        defer saved.deinit();
        try std.testing.expectEqual(0, saved.value.execution_revision);
        const operation = try std.fmt.allocPrint(frame, "reopen-{d}", .{n});
        if (n == cancel) {
            _ = try service.requestCancel(frame, operation, id, "stop");
        } else {
            _ = try service.resumeTask(frame, operation, id, saved.value.revision);
        }
        if (n + 1 < cut_refusals_limit) try service.park(frame);
    }
    var final = try service.task(frame, id);
    defer final.deinit();
    const row = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expectEqual(1, final.value.execution_revision);
    try std.testing.expectEqual(final.value.execution_revision, row.execution_revision);
    try std.testing.expect(row.pending == null and row.cut == null);
    try service.validateWorkspace(frame, id);
    const floor = row.floor orelse return error.MissingFloor;
    if (change != .keep) {
        var projected = row;
        projected.floor = if (change == .clear) null else floor - 1;
        try std.testing.expectError(error.InvalidArchive, s6bForgedRoot(&fixture, id, projected));
    }
    if (transfer) {
        try fixture.exportOwner();
        try fixture.importOwner();
        _ = try fixture.imported.importCheckpoint(frame, "cleared-root", fixture.bundle);
        try fixture.imported.validateWorkspace(frame, id);
        const copy = try rootRow(&fixture.destination, frame, id);
        try std.testing.expectEqual(floor, copy.floor.?);
    }
}

fn peerService(fixture: anytype) !native.tasks.Service(FairTypes) {
    return try native.tasks.Service(FairTypes).init(
        fixture.a,
        fixture.io,
        &fixture.namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        fixture.profile,
    );
}

fn liveRootProgress(reopens: usize, cancel: bool, through_peer: bool) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    var peer = if (through_peer) try peerService(&fixture) else null;
    defer if (peer) |*other| expectCleanup(other.close(frame));
    service.roots.pace(1);
    fixture.submitted = try service.submit(frame, "live-root", 10);
    const id = fixture.submitted.receipt.task;
    try handRoot(&fixture, id);
    if (reopens != 0) try service.park(frame);
    for (0..reopens) |i| {
        const task = (try service.task(frame, id)).value;
        const operation = try std.fmt.allocPrint(frame, "resume-live-{d}", .{i});
        _ = try service.resumeTask(frame, operation, id, task.revision);
    }
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    try std.testing.expect(service.residents.active.?.advanced);
    const revision = (try service.task(frame, id)).value.revision;
    const position = try service.residents.active.?.driver.root.outerRevision();
    const sender = if (peer) |*other| other else service;
    const admission = if (cancel)
        try sender.requestCancel(frame, "cancel-progress", id, "stop")
    else
        try sender.resumeTask(frame, "resume-progress", id, revision);
    try std.testing.expect(!admission.replayed);
    errdefer if (service.residents.active != null) {
        const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
        expectCleanup(Lifecycle.endActive(service, .discard));
    };
    if (!try rootPending(&fixture.namespace, frame, id)) return error.MissingLiveRoot;
    const row = try rootRow(&fixture.namespace, frame, id);
    const pending = row.pending.?;
    const cut = row.cut orelse return error.UncountedLiveRoot;
    try std.testing.expectEqual(1, cut.reopens);
    try std.testing.expectEqual(position, cut.at.?.revision);
    try std.testing.expect(contracts.eql(pending.capsule, cut.at.?.capsule.?));
    const repeated = if (cancel)
        try sender.requestCancel(frame, "cancel-progress", id, "stop")
    else
        try sender.resumeTask(frame, "resume-progress", id, revision);
    try std.testing.expect(repeated.replayed);
    const replay = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expect(contracts.eql(row, replay));
    try service.validateWorkspace(frame, id);
    try service.close(frame);
    fixture.service_live = false;
}

test "root cut refusal: a live suspension counts from its actual progress" {
    for ([_]usize{ 0, cut_refusals_limit - 1 }) |reopens| {
        try liveRootProgress(reopens, false, false);
    }
}

test "root cut refusal: a peer counts the first live suspension" {
    try liveRootProgress(0, false, true);
}

test "root cut refusal: a peer resumes a turn that progressed after seven reopens" {
    try liveRootProgress(cut_refusals_limit - 1, false, true);
}

test "root cut refusal: a peer cancels a turn that progressed after seven reopens" {
    try liveRootProgress(cut_refusals_limit - 1, true, true);
}

test "root cut refusal: services resume one suspended turn in sequence" {
    try alternateRoot(.step, false, 1);
}

test "root cut refusal: services close after a peer publishes the resumed turn" {
    try alternateRoot(.publish, false, 1);
}

test "root cut refusal: services park a turn running on a peer" {
    try alternateRoot(.park, true, 1);
}

test "root cut refusal: services share the delay after a suspension refusal" {
    try alternateRoot(.refuse, false, 1);
}

const NextRoot = enum { step, publish, park, refuse };

fn alternateRoot(action: NextRoot, reverse: bool, pace: u64) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    var peer = try peerService(&fixture);
    var peer_live = true;
    defer if (peer_live) expectCleanup(peer.close(frame));
    fixture.submitted = try service.submit(frame, "handed", 10);
    const id = fixture.submitted.receipt.task;
    try handRoot(&fixture, id);
    const initial = (try service.task(frame, id)).value;
    _ = try peer.resumeTask(frame, "take", id, initial.revision);
    const first = if (reverse) &peer else service;
    const second = if (reverse) service else &peer;
    first.roots.pace(pace);
    try std.testing.expectEqual(.progressed, try first.pump(frame));
    try std.testing.expect(first.residents.active.?.advanced);
    const at = try first.residents.active.?.driver.root.outerRevision();
    errdefer if (peer_live and fixture.service_live and first.residents.active != null) {
        const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
        expectCleanup(Lifecycle.endActive(first, .discard));
    };
    switch (action) {
        .step => {
            second.roots.pace(pace);
            try std.testing.expectEqual(.progressed, try second.pump(frame));
            const later = try second.residents.active.?.driver.root.outerRevision();
            try std.testing.expect(later > at);
            try std.testing.expect(first.residents.active == null);
        },
        .publish => {
            second.roots.pace(65536);
            for (0..24) |_| {
                if ((try second.task(frame, id)).value.execution_revision >
                    initial.execution_revision) break;
                _ = try second.pump(frame);
            } else return error.NoRootPublication;
            try first.close(frame);
            if (reverse) peer_live = false else fixture.service_live = false;
            try second.validateWorkspace(frame, id);
        },
        .park => {
            try second.park(frame);
            try std.testing.expectEqual(.parked, (try first.task(frame, id)).value.schedule);
            try std.testing.expectEqual(.idle, try first.pump(frame));
            try std.testing.expect(first.residents.active == null);
            try first.validateWorkspace(frame, id);
        },
        .refuse => try peerSuspensionRefusal(first, second, frame, id),
    }
}

fn peerSuspensionRefusal(
    first: anytype,
    second: anytype,
    frame: std.mem.Allocator,
    id: [16]u8,
) !void {
    const revision = (try second.task(frame, id)).value.revision;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .retain, .times = 1 };
    try std.testing.expectError(
        error.StaleRevision,
        second.resumeTask(frame, "retry", id, revision),
    );
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const one = first.runnable.find(.{ .task = id }, 0) orelse return error.LostRoot;
    const two = second.runnable.find(.{ .task = id }, 0) orelse return error.LostRoot;
    const deadline = second.runnable.rows.items(.until)[two];
    try std.testing.expect(deadline > 0);
    try std.testing.expectEqual(deadline, first.runnable.rows.items(.until)[one]);
    try first.validateWorkspace(frame, id);
}

test "root cut refusal: a live resume cannot overwrite a refusal at suspension" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    service.roots.pace(1);
    fixture.submitted = try service.submit(frame, "suspension-refusal", 10);
    const id = fixture.submitted.receipt.task;
    try handRoot(&fixture, id);
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    const revision = (try service.task(frame, id)).value.revision;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .retain, .times = 1 };
    try std.testing.expectError(
        error.StaleRevision,
        service.resumeTask(frame, "refusing-resume", id, revision),
    );
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const row = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expectEqual(1, row.cut.?.refusals);
    try std.testing.expectEqual(0, row.cut.?.reopens);
    try std.testing.expectEqual(revision + 1, (try service.task(frame, id)).value.revision);
    try service.validateWorkspace(frame, id);
}

test "root cut refusal: a fresh refused cancel survives abandonment and counts each reopen" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    fixture.submitted = try service.submit(frame, "fresh-cancel", 10);
    const id = fixture.submitted.receipt.task;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 2 };
    for (1..3) |attempt| {
        if (attempt == 2) _ = try service.requestCancel(frame, "cancel-root", id, "stop");
        for (0..4096) |_| {
            _ = try service.pump(frame);
            if (injectedFired() == attempt) break;
        } else return error.TurnNotRefused;
        const row = try rootRow(&fixture.namespace, frame, id);
        try std.testing.expectEqual(attempt - 1, row.execution_revision);
        try std.testing.expectEqual(attempt == 2, row.cut.?.cancel);
        try std.testing.expectEqual(1, row.cut.?.refusals);
        try std.testing.expect(row.pending == null);
        try service.validateWorkspace(frame, id);
    }
    for (1..cut_refusals_limit) |n| {
        const operation = try std.fmt.allocPrint(frame, "recancel-{d}", .{n});
        _ = try service.requestCancel(frame, operation, id, "stop");
        const row = try rootRow(&fixture.namespace, frame, id);
        try std.testing.expectEqual(n, row.cut.?.reopens);
    }
    try std.testing.expectError(
        error.PublicationRefused,
        service.requestCancel(frame, "recancel-limit", id, "stop"),
    );
    const refusal = (try rootRow(&fixture.namespace, frame, id)).cut.?;
    try std.testing.expectEqual(.unclassified, refusal.class.?);
    try std.testing.expectEqual(cut_refusals_limit, refusal.reopens);
    try std.testing.expect(refusal.cancel);
    try service.validateWorkspace(frame, id);
}

test "root cut refusal: a record restarts under new premises" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 1);
    const frame = fixture.frame;
    for (0..4096) |_| {
        if (injectedFired() == 1) break;
        _ = try fixture.service.pump(frame);
    } else return error.TurnNotSettled;
    for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
    try fixture.service.park(frame);
    var row = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expect(row.pending != null);
    try std.testing.expectEqual(1, row.cut.?.refusals);
    row.cut.?.premises = @splat(0);
    row.cut.?.refusals = cut_refusals_limit - 1;
    try fixture.namespace.store.begin();
    const RootOperation = native.testing.state.RootOperation;
    try fixture.namespace.store.putTurnRecord(RootOperation, "root_operation", row.id, id, row);
    try fixture.namespace.commit("test.refusal-premises");
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1 };
    var parked = try fixture.service.task(frame, id);
    defer parked.deinit();
    _ = try fixture.service.resumeTask(frame, "premises-resume", id, parked.value.revision);
    for (0..4096) |_| {
        if (injectedFired() == 1) break;
        _ = try fixture.service.pump(frame);
    } else return error.TurnNotSettled;
    try std.testing.expectEqual(1, (try rootRow(&fixture.namespace, frame, id)).cut.?.refusals);
}

fn fenceAttempt(fixture: *ControllerMicroprogressFixture, id: [16]u8) !void {
    const attempt = (try rootRow(&fixture.namespace, fixture.frame, id)).pending.?.attempt.?;
    try fencePair(fixture, .{
        .artifact = attempt.artifact,
        .compiler = attempt.compiler,
        .code = attempt.code,
    });
}

fn fencePair(fixture: *ControllerMicroprogressFixture, pair: native.certification.Pair) !void {
    try fixture.namespace.store.begin();
    try fixture.service.certifier.?.importFence(pair, .{});
    try fixture.namespace.commit("certification.test-fence");
}

fn pumpIdle(fixture: *ControllerMicroprogressFixture) !void {
    for (0..4096) |_| {
        if (try fixture.service.pump(fixture.frame) == .idle) return;
    }
    return error.TurnNotSettled;
}

fn expectOutcome(fixture: *ControllerMicroprogressFixture, id: [16]u8, kind: anytype) !void {
    var ended = try fixture.service.task(fixture.frame, id);
    defer ended.deinit();
    try std.testing.expectEqual(kind, ended.value.outcome_kind);
}

test "root cut refusal: a fenced root returns the retention result before reopening" {
    for ([_]bool{ false, true }) |cancel| {
        var fixture: ControllerMicroprogressFixture = .{ .moving = false };
        defer fixture.deinit();
        defer clearInjections();
        try legacyOwner(&fixture);
        const frame = fixture.frame;
        const service = &fixture.service;
        service.roots.pace(1);
        fixture.submitted = try service.submit(frame, "retain-fence", 10);
        const id = fixture.submitted.receipt.task;
        try handRoot(&fixture, id);
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        const pair = (try service.residents.active.?.driver.progressPair()).?;
        if (cancel) _ = try service.requestCancel(frame, "cancel", id, "stop");
        try fencePair(&fixture, pair);
        evaluator.kosmos_refusals = .{ .site = .retain, .err = error.Busy, .times = 1 };
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        try std.testing.expectEqual(1, injectedFired());
        try std.testing.expect(service.residents.active == null);
        if (!cancel) {
            const row = try rootRow(&fixture.namespace, frame, id);
            try std.testing.expectEqual(1, row.cut.?.refusals);
        }
        try service.validateWorkspace(frame, id);
    }
}

test "root cut refusal: a cancel received before a refused cut ends the turn" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, 1);
    _ = try fixture.service.requestCancel(fixture.frame, "early-cancel", id, "stop");
    try pumpIdle(&fixture);
    try expectOutcome(&fixture, id, .cancelled);
    try std.testing.expectEqual(1, injectedFired());
}

test "root cut refusal: a cancel commits before it abandons the turn" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, 1);
    const frame = fixture.frame;
    _ = try settleRefusal(&fixture, id);
    const before = try rootRow(&fixture.namespace, frame, id);
    try fixture.namespace.store.database.exec(
        \\CREATE TEMP TRIGGER cancel_commit_failure BEFORE INSERT ON events
        \\BEGIN SELECT RAISE(ABORT,'injected cancel failure'); END;
    );
    if (fixture.service.requestCancel(frame, "faulted-cancel", id, "stop")) |_| {
        return error.MissingStorageFault;
    } else |_| {}
    try fixture.namespace.store.database.exec("DROP TRIGGER cancel_commit_failure;");
    try std.testing.expect(contracts.eql(before, try rootRow(&fixture.namespace, frame, id)));
    _ = try fixture.service.requestCancel(frame, "retried-cancel", id, "stop");
    try pumpIdle(&fixture);
    try expectOutcome(&fixture, id, .cancelled);
    try std.testing.expectEqual(1, injectedFired());
}

test "root cut refusal: a cancel of a refused cancel turn is refused" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, std.math.maxInt(u32));
    const frame = fixture.frame;
    _ = try fixture.service.requestCancel(frame, "first-cancel", id, "stop");
    const blocked = try blockedTurn(&fixture, id);
    try std.testing.expectEqual(1, blocked.execution_revision);
    try std.testing.expect((try rootRow(&fixture.namespace, frame, id)).cut.?.cancel);
    const tries = injectedFired();
    try std.testing.expectError(
        error.PublicationRefused,
        fixture.service.requestCancel(frame, "second-cancel", id, "stop"),
    );
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service };
    try std.testing.expect(client.refusal().cancel);
    try std.testing.expectEqualStrings("change_premises", client.refusalHint());
    try std.testing.expectEqual(.idle, try fixture.service.pump(frame));
    try std.testing.expectEqual(tries, injectedFired());
}

test "root cut refusal: a premise change admits a turn blocked at the reopen limit" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    const frame = fixture.frame;
    for (0..cut_refusals_limit) |n| {
        var parked = try fixture.service.task(frame, id);
        defer parked.deinit();
        const operation = try std.fmt.allocPrint(frame, "limit-{d}", .{n});
        _ = fixture.service.resumeTask(frame, operation, id, parked.value.revision) catch |err| {
            try std.testing.expectEqual(error.PublicationRefused, err);
            try std.testing.expectEqual(cut_refusals_limit - 1, n);
            break;
        };
        try fixture.service.park(frame);
    } else return error.ReopenLimitMissed;
    var row = try rootRow(&fixture.namespace, frame, id);
    row.cut.?.premises = @splat(0);
    try fixture.namespace.store.begin();
    const RootOperation = native.testing.state.RootOperation;
    try fixture.namespace.store.putTurnRecord(RootOperation, "root_operation", row.id, id, row);
    try fixture.namespace.commit("test.reopen-premises");
    var blocked = try fixture.service.task(frame, id);
    defer blocked.deinit();
    _ = try fixture.service.resumeTask(frame, "new-premises", id, blocked.value.revision);
    try std.testing.expectEqual(1, (try rootRow(&fixture.namespace, frame, id)).cut.?.reopens);
}

test "root cut refusal: a record is void while its turn's pair is fenced" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, 1);
    const frame = fixture.frame;
    const held = try heldAttempt(&fixture, id);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try fencePair(&fixture, held.pair);
    _ = try fixture.service.resumeTask(frame, "fenced-resume", id, blocked.revision);
    try pumpIdle(&fixture);
    try expectOutcome(&fixture, id, .completed);
    try std.testing.expectEqual(1, injectedFired());
}

test "root cut refusal: refusal details need no storage" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, std.math.maxInt(u32));
    const frame = fixture.frame;
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectError(
        error.PublicationRefused,
        fixture.service.resumeTask(frame, "unstored-resume", id, blocked.revision),
    );
    fixture.namespace.fence();
    try std.testing.expectError(error.StorageUnavailable, fixture.namespace.barrier());
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service };
    const details = try native.client.refusalJson(frame, client.refusal());
    try expectRefusalJson(details, "UnsupportedProducer", "deterministic", "1");
}

test "root cut refusal: a controller runtime switch keeps a residual's count" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    const frame = fixture.frame;
    const task = (try fixture.service.task(frame, id)).value;
    const Residual = native.testing.state.ControllerResidual;
    const residual: Residual = .{
        .id = @splat(7),
        .task = id,
        .controller = @splat(8),
        .succession = @splat(9),
        .initial_checkpoint = task.checkpoint,
        .checkpoint = task.checkpoint,
        .outcome = task.outcome,
        .outcome_kind = task.outcome_kind,
        .current_occurrence = null,
        .execution_revision = 0,
        .outer_operation = (try rootRow(&fixture.namespace, frame, id)).pending,
    };
    const store = &fixture.namespace.store;
    try store.begin();
    try store.createRecord(Residual, "controller_residual", residual.id, id, residual);
    try fixture.namespace.commit("test.controller-residual");
    try expectResidualReopens(&fixture, id, residual.id, "residual-resume-1", 1);
    var switched = (try fixture.service.task(frame, id)).value;
    try std.testing.expect(switched.controller_runtime == null);
    switched.controller_runtime = switched.input;
    switched.revision += 1;
    try store.begin();
    try store.putTask(switched, switched.revision - 1);
    try fixture.namespace.commit("test.controller-runtime");
    try expectResidualReopens(&fixture, id, residual.id, "residual-resume-2", 2);
}

fn expectResidualReopens(
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
    residual: [32]u8,
    operation: []const u8,
    reopens: u32,
) !void {
    const frame = fixture.frame;
    const parked = (try fixture.service.task(frame, id)).value;
    _ = try fixture.service.resumeTask(frame, operation, id, parked.revision);
    try fixture.service.park(frame);
    const Residual = native.testing.state.ControllerResidual;
    const store = &fixture.namespace.store;
    const bytes = (try store.recordBytes(frame, "controller_residual", residual, id)).?;
    const saved = try protean.contracts.decodeOwned(Residual, frame, bytes);
    try std.testing.expectEqual(reopens, saved.value.cut.?.reopens);
}

var publish_fence: ?struct {
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
    pair: ?native.certification.Pair = null,
} = null;

fn fenceOnPublish() anyerror!void {
    const held = publish_fence orelse return;
    publish_fence = null;
    if (held.pair) |pair| {
        const active = held.fixture.service.residents.active orelse return error.MissingRoot;
        try std.testing.expectEqual(held.id, active.task);
        const driver = evaluator.rootDriver(active.driver.root);
        try std.testing.expect(!try driver.rewritten());
        return fencePair(held.fixture, pair);
    }
    try fenceAttempt(held.fixture, held.id);
}

test "root cut refusal: a fenced pair's undecodable output restarts on base" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    publish_fence = .{ .fixture = &fixture, .id = id };
    defer publish_fence = null;
    fixture.service.root_drive_probe = fenceOnPublish;
    defer fixture.service.root_drive_probe = null;
    evaluator.outcomes = .{ .kind = .undecodable, .times = 1 };
    try resumeParked(&fixture.service, fixture.frame, id);
    try pumpIdle(&fixture);
    try std.testing.expect(publish_fence == null);
    try std.testing.expectEqual(1, evaluator.outcomes.fired);
    try expectOutcome(&fixture, id, .completed);
}

test "root cut refusal: an abandoned turn exports after its pair is fenced" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, 1);
    const frame = fixture.frame;
    const attempt = (try rootRow(&fixture.namespace, frame, id)).pending.?.attempt.?;
    _ = try settleRefusal(&fixture, id);
    _ = try fixture.service.requestCancel(frame, "abandon-cancel", id, "stop");
    try pumpIdle(&fixture);
    try expectOutcome(&fixture, id, .cancelled);
    try fixture.namespace.store.begin();
    try fixture.service.certifier.?.importFence(.{
        .artifact = attempt.artifact,
        .compiler = attempt.compiler,
        .code = attempt.code,
    }, .{});
    try fixture.namespace.commit("certification.test-fence");
    _ = try fixture.service.exportCheckpoint(frame, id, fixture.bundle);
}

fn waitingSubjects(fixture: *ControllerMicroprogressFixture, until: i96) !void {
    const service = &fixture.service;
    try service.runnable.ensureUnusedCapacity(service.allocator, 16);
    for (0..16) |n| service.runnable.appendAssumeCapacity(.{
        .subject = .{ .task = @splat(@intCast(n + 1)) },
        .until = until,
    });
}

test "root cut refusal: sixteen waiting subjects still leave three tries" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, std.math.maxInt(u32));
    try waitingSubjects(&fixture, std.math.maxInt(i96));
    const runnable = fixture.service.runnable;
    for (0..4096) |_| {
        for (runnable.items(.subject), runnable.items(.until)) |subject, *until| {
            if (contracts.eql(subject, @as(@TypeOf(subject), .{ .task = id }))) until.* = 0;
        }
        _ = try fixture.service.pump(fixture.frame);
        var current = try fixture.service.task(fixture.frame, id);
        defer current.deinit();
        if (current.value.blocker == .publication_refused) break;
    } else return error.TurnNotSettled;
    try std.testing.expectEqual(3, injectedFired());
}

test "root cut refusal: an owner allocation failure after publication is not a refusal" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer evaluator.owner_faults = .{};
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    evaluator.owner_faults = .{ .times = 1 };
    try resumeParked(&fixture.service, fixture.frame, id);
    for (0..4096) |_| {
        _ = fixture.service.pump(fixture.frame) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            break;
        };
    } else return error.MissingOwnerFault;
    try std.testing.expectEqual(1, evaluator.owner_faults.fired);
    const record = (try rootRow(&fixture.namespace, fixture.frame, id)).cut;
    try std.testing.expect(record == null or record.?.class == null);
}

var refusal_fault: struct { transition: []const u8 = "", fired: u32 = 0 } = .{};

fn failRefusalTransition(
    _: *@FieldType(native.Namespace, "store"),
    transition: []const u8,
) !void {
    if (injectedFired() == 0 or refusal_fault.fired != 0) return;
    if (!std.mem.eql(u8, transition, refusal_fault.transition)) return;
    refusal_fault.fired += 1;
    return error.InjectedFault;
}

fn faultedRootRefusal(injected: Injected, transition: []const u8) !bool {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    _ = try refusedOwner(&fixture, injected, 1);
    refusal_fault = .{ .transition = transition };
    defer refusal_fault = .{};
    fixture.namespace.store.observe_transition = failRefusalTransition;
    defer fixture.namespace.store.observe_transition = null;
    for (0..4096) |_| {
        _ = fixture.service.pump(fixture.frame) catch break;
    } else return error.FaultNotReached;
    try std.testing.expectEqual(1, refusal_fault.fired);
    try std.testing.expectEqual(1, injectedFired());
    return fixture.namespace.store.fenced;
}

test "root cut refusal: a transient one whose record fails to commit leaves storage open" {
    const injected: Injected = .{ .kosmos = error.Busy };
    try std.testing.expect(!try faultedRootRefusal(injected, "controller.cut-refused"));
}

test "root cut refusal: a transient one whose resident fails to tear down fences storage" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    _ = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 1);
    const faults = &evaluator.teardown_faults;
    faults.* = .{ .times = 1 };
    defer faults.* = .{};
    for (0..4096) |_| {
        _ = fixture.service.pump(fixture.frame) catch break;
    } else return error.FaultNotReached;
    try std.testing.expectEqual(1, faults.fired);
    try std.testing.expectEqual(.discard, faults.requested_teardown.?);
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expect(fixture.namespace.store.fenced);
    const reaper = fixture.service.roots.reaper();
    try std.testing.expect(!reaper.empty());
    const surrenders = fixture.namespace.refusals.count;
    try reaper.drain();
    try std.testing.expect(reaper.empty());
    try std.testing.expectEqual(surrenders, fixture.namespace.refusals.count);
    try std.testing.expectEqual(1, faults.fired);
}

var abandoned_turns: u32 = 0;

fn countAbandon(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
    if (std.mem.eql(u8, transition, "controller.turn-abandoned")) abandoned_turns += 1;
}

fn fencedCancel(fence_first: bool) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, 1);
    const held = try heldAttempt(&fixture, id);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    if (fence_first) try fencePair(&fixture, held.pair);
    _ = try fixture.service.requestCancel(fixture.frame, "fenced-cancel", id, "stop");
    if (!fence_first) try fencePair(&fixture, held.pair);
    abandoned_turns = 0;
    fixture.namespace.store.observe_transition = countAbandon;
    defer fixture.namespace.store.observe_transition = null;
    try pumpIdle(&fixture);
    try std.testing.expectEqual(0, abandoned_turns);
    try std.testing.expectEqual(1, injectedFired());
}

test "root cut refusal: a cancel after its pair's fence reruns the turn" {
    try fencedCancel(true);
}

test "root cut refusal: a fence after a cancel reruns the turn" {
    try fencedCancel(false);
}

test "root cut refusal: sixteen waiting subjects still leave a backoff before each try" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, std.math.maxInt(u32));
    const clock = std.Io.Clock.awake;
    try waitingSubjects(&fixture, clock.now(fixture.io).nanoseconds + 60 * std.time.ns_per_s);
    for (0..4096) |_| {
        if (injectedFired() != 0) break;
        _ = try fixture.service.pump(fixture.frame);
    } else return error.FaultNotReached;
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expect(fixture.service.runnableWaits(.{ .task = id }));
}

test "root cut refusal: two OutOfMemory drops on a requested turn restart it without an omission" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    fixture.submitted = try fixture.service.submit(fixture.frame, "requested-drops", 10);
    const id = fixture.submitted.receipt.task;
    const first = fixture.namespace.attempt_keys.issued + 1;
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 2 };
    for (0..4096) |_| {
        if (evaluator.kosmos_refusals.fired == 2) break;
        _ = try fixture.service.pump(fixture.frame);
    } else return error.FaultNotReached;
    if ((try rootRow(&fixture.namespace, fixture.frame, id)).pending) |pending| {
        try std.testing.expectEqual(null, pending.omission);
        try std.testing.expectEqual(null, pending.attempt);
    }
    try fixture.namespace.barrier();
    try std.testing.expectEqual(0, fixture.namespace.custody.count());
    const settled = try settleRefusal(&fixture, id);
    var published: usize = 0;
    for (try fixture.service.certifier.?.jobs(fixture.frame)) |job| {
        if (!contracts.eql(job.task, id) or job.key.sequence < first) continue;
        try std.testing.expect(job.key.sequence > first);
        try std.testing.expectEqual(.publication, job.outcome);
        published += 1;
    }
    try std.testing.expectEqual(1, published);
    var rows: usize = 0;
    const kind = @backingInt(native.certification.Kind.overflow);
    for (try fixture.namespace.store.certifications(fixture.frame, kind)) |raw| {
        const row = std.mem.bytesToValue(native.certification.Overflow, raw);
        if (contracts.eql(row.task, id)) rows += 1;
    }
    try std.testing.expectEqual(1, settled.execution_revision);
    try std.testing.expectEqual(0, rows);
}

fn pumpFailure(fixture: *ControllerMicroprogressFixture, err: kosmos.Error, times: u32) ![16]u8 {
    const id = try refusedOwner(fixture, .{ .pump = err }, times);
    for (0..4096) |_| {
        if (injectedFired() == times) break;
        _ = fixture.service.pump(fixture.frame) catch |escaped| {
            std.debug.print("pump {s} x{d}: host failure {s}\n", .{
                @errorName(err),
                times,
                @errorName(escaped),
            });
            return escaped;
        };
    } else return error.FaultNotReached;
    return id;
}

test "root cut refusal: two OutOfMemory failures at a pump back off without failing the host" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try pumpFailure(&fixture, error.OutOfMemory, 2);
    try std.testing.expect(fixture.service.runnableWaits(.{ .task = id }));
}

test "root cut refusal: a semantic failure at a pump blocks its subject without failing the host" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try pumpFailure(&fixture, error.Limit, 1);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
}

test "root cut refusal: a cancel abandons a refused turn in its own transition" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, std.math.maxInt(u32));
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    const before = try rootRow(&fixture.namespace, fixture.frame, id);
    clearInjections();
    _ = try fixture.service.requestCancel(fixture.frame, "abandon-shape", id, "stop");
    const task = (try fixture.service.task(fixture.frame, id)).value;
    const after = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqual(blocked.revision + 1, task.revision);
    try std.testing.expectEqual(blocked.execution_revision + 1, task.execution_revision);
    try std.testing.expectEqual(before.execution_revision + 1, after.execution_revision);
    try std.testing.expect(contracts.eql(blocked.checkpoint, task.checkpoint));
    try std.testing.expect(contracts.eql(blocked.outcome, task.outcome));
    try std.testing.expectEqual(blocked.outcome_kind, task.outcome_kind);
    try std.testing.expectEqual(null, after.pending);
    try std.testing.expectEqual(null, after.cut);
    try std.testing.expectEqual(null, task.blocker);
    try std.testing.expect(task.cancellation != null and !task.cancellation_applied);
    const path = try std.fmt.allocPrint(fixture.frame, "{s}.abandon.bundle", .{fixture.path});
    _ = try fixture.service.exportCheckpoint(fixture.frame, id, path);
}

fn pointerFree(comptime Root: type) bool {
    return comptime blk: {
        var pending: []const type = &.{Root};
        break :blk for (0..256) |_| {
            if (pending.len == 0) break true;
            const Value = pending[0];
            pending = pending[1..];
            switch (@typeInfo(Value)) {
                .pointer => break false,
                .optional => |info| pending = pending ++ .{info.child},
                .array => |info| pending = pending ++ .{info.child},
                inline .@"struct", .@"union" => |info| pending = pending ++ info.field_types,
                else => {},
            }
        } else false;
    };
}

test "root cut refusal: a stored refusal record holds no pointers" {
    const State = native.testing.state;
    try std.testing.expect(comptime pointerFree(@FieldType(State.RootOperation, "cut")));
    try std.testing.expect(comptime pointerFree(@FieldType(State.ControllerResidual, "cut")));
    try std.testing.expect(comptime pointerFree(@FieldType(native.workspace.Work, "cut")));
}

fn reopenOnHome(fixture: *ControllerMicroprogressFixture, home: evaluator.Realization) !void {
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.launch.select(fixture.a, fixture.application.image, &fixture.profile, home);
    fixture.service = try native.tasks.Service(FairTypes).init(
        fixture.a,
        fixture.io,
        &fixture.namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        fixture.profile,
    );
    fixture.service_live = true;
    try std.testing.expectEqual(home, fixture.launch.witness().realization());
}

fn legacyReopenTranscript(
    a: std.mem.Allocator,
    home: evaluator.Realization,
) anyerror!RealizationTranscript {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    try RealizationTranscript.install(a, &fixture.service, fixture.launch.witness());
    const id = try legacyPark(&fixture);
    const observer = fixture.launch.witness().observer();
    try reopenOnHome(&fixture, home);
    const witness = fixture.launch.witness();
    witness.observe(observer);
    try finishLegacy(&fixture.service, witness, fixture.frame, id, home);
    return RealizationTranscript.collect(a, &fixture.service, witness);
}

fn legacyMoveTranscript(
    a: std.mem.Allocator,
    home: evaluator.Realization,
) anyerror!RealizationTranscript {
    var fixture: ControllerMicroprogressFixture = .{ .moving = true };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    try RealizationTranscript.install(a, &fixture.service, fixture.launch.witness());
    const id = try legacyPark(&fixture);
    try fixture.configurePlacement();
    try moveOwner(&fixture, home, true);
    const witness = fixture.destination_launch.witness();
    try finishLegacy(&fixture.imported, witness, fixture.frame, id, home);
    return RealizationTranscript.collect(a, &fixture.imported, witness);
}

fn moveOwner(
    fixture: *ControllerMicroprogressFixture,
    destination: evaluator.Realization,
    outer: bool,
) !void {
    fixture.service.profile.placement = &fixture.source_config;
    const observer = fixture.launch.witness().observer();
    const cut = try fixture.service.placementCut(fixture.frame, fixture.subject);
    try std.testing.expectEqual(outer, cut.outer != null);
    _ = try fixture.service.placementFreeze(
        fixture.frame,
        fixture.subject,
        "destination",
        cut,
        @splat(34),
    );
    fixture.offer = try fixture.service.placementOffer(
        fixture.frame,
        fixture.subject,
        "destination",
        fixture.bundle,
    );
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.namespace.close();
    fixture.namespace_live = false;
    fixture.failing = std.testing.FailingAllocator.init(fixture.a, .{});
    fixture.destination_profile = fixture.profile;
    try fixture.destination_launch.select(
        fixture.a,
        fixture.application.image,
        &fixture.destination_profile,
        destination,
    );
    fixture.destination_profile.placement = &fixture.destination_config;
    try fixture.openDestination(fixture.copy_path, fixture.destination_profile);
    const witness = fixture.destination_launch.witness();
    if (outer)
        try RealizationTranscript.carry(observer, &fixture.imported, witness)
    else
        try RealizationTranscript.install(fixture.frame, &fixture.imported, witness);
    fixture.imported.import_validation_probe = ImportValidationProbe.observe;
    ImportValidationProbe.witness = witness;
    ImportValidationProbe.reset();
    const decision = try fixture.imported.placementAccept(
        fixture.frame,
        "realization-accept",
        "source",
        fixture.offer.?,
        fixture.bundle,
    );
    try std.testing.expect(decision.value.verdict == .accepted);
    try ImportValidationProbe.expectCore();
}

fn directPlacement(destination: evaluator.Realization) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try fixture.initImageWithLength(4096);
    try fixture.initApplication();
    try fixture.initPaths();
    fixture.launch.selection = .direct;
    try fixture.initOwner();
    try RealizationTranscript.install(fixture.frame, &fixture.service, fixture.launch.witness());
    const id = try directPark(&fixture);
    try directExport(&fixture, id, destination);
    try fixture.configurePlacement();
    try moveOwner(&fixture, destination, false);
    var moved = try fixture.imported.task(fixture.frame, id);
    defer moved.deinit();
    try std.testing.expectEqual(2, moved.value.execution_revision);
    try std.testing.expect(!try rootPending(&fixture.destination, fixture.frame, id));
    try resumeParked(&fixture.imported, fixture.frame, id);
    const witness = fixture.destination_launch.witness();
    try finishHome(&fixture.imported, witness, fixture.frame, id, destination);
}

fn directPark(fixture: *ControllerMicroprogressFixture) ![16]u8 {
    fixture.submitted = try fixture.service.submit(fixture.frame, "direct-park", 10);
    const id = fixture.submitted.receipt.task;
    for (0..2) |_| {
        try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
        const active = fixture.service.residents.active.?;
        try std.testing.expect(active.root_control == null and active.outer_operation == null);
        const realization = try fixture.launch.witness().rootRealization(active.driver.root);
        try std.testing.expectEqual(.direct, realization);
    }
    try fixture.service.park(fixture.frame);
    var parked = try fixture.service.task(fixture.frame, id);
    defer parked.deinit();
    try std.testing.expectEqual(2, parked.value.execution_revision);
    try std.testing.expect(!try rootPending(&fixture.namespace, fixture.frame, id));
    const witness = fixture.launch.witness();
    const transcript = try RealizationTranscript.collect(fixture.frame, &fixture.service, witness);
    try std.testing.expectEqual(0, transcript.outer_suspends);
    try std.testing.expectEqual(2, transcript.advances);
    return id;
}

fn directExport(
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
    destination: evaluator.Realization,
) !void {
    const path = try std.fmt.allocPrint(fixture.frame, "{s}/direct-export.bundle", .{
        fixture.path_buffer[0..fixture.length],
    });
    _ = try fixture.service.exportCheckpoint(fixture.frame, id, path);
    try expectArchiveCut(fixture.frame, path, id);
    var source = try fixture.service.task(fixture.frame, id);
    defer source.deinit();
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.namespace.close();
    fixture.namespace_live = false;
    try importDirectArchive(fixture, destination, path, source.value);
    try fixture.initOwner();
}

const ImportFault = enum { service, validation };

fn importDirectArchive(
    fixture: *ControllerMicroprogressFixture,
    selection: evaluator.Realization,
    path: []const u8,
    source: native.testing.state.Task,
) !void {
    for ([_]ImportFault{ .service, .validation }) |fault| {
        const destination = try std.fmt.allocPrint(fixture.frame, "{s}/import-{s}", .{
            fixture.path_buffer[0..fixture.length],
            @tagName(fault),
        });
        try importArchiveUnderFaults(fixture, selection, destination, path, source, fault);
    }
}

fn importArchiveUnderFaults(
    fixture: *ControllerMicroprogressFixture,
    selection: evaluator.Realization,
    destination: []const u8,
    path: []const u8,
    source: native.testing.state.Task,
    fault: ImportFault,
) !void {
    var namespace = try native.Namespace.open(fixture.a, fixture.io, destination);
    defer expectCleanup(namespace.close());
    var failing: TransientAllocation = .{ .parent = fixture.a };
    var frame: TransientAllocation = .{ .parent = fixture.frame };
    var profile = fixture.profile;
    var launch: Launch = .{ .selection = selection };
    defer launch.close();
    try launch.roots(fixture.a, fixture.application.image, &profile);
    ImportValidationProbe.witness = launch.witness();
    var service = try native.tasks.Service(FairTypes).init(
        failing.allocator(),
        fixture.io,
        &namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        profile,
    );
    defer expectCleanup(service.close(fixture.frame));
    service.import_validation_probe = ImportValidationProbe.observe;
    ImportValidationProbe.reset();
    ImportValidationProbe.armed = if (fault == .validation) &frame else null;
    defer ImportValidationProbe.armed = null;
    const injected = if (fault == .validation) &frame else &failing;
    try importFaults(&service, injected, &namespace, frame.allocator(), path, fault);
    try ImportValidationProbe.expectCore();
    var imported = try service.task(fixture.frame, source.id);
    defer imported.deinit();
    try std.testing.expectEqualDeep(source.checkpoint, imported.value.checkpoint);
    try std.testing.expectEqualDeep(source.outcome, imported.value.outcome);
}

fn importFaults(
    service: *native.tasks.Service(FairTypes),
    injected: *TransientAllocation,
    namespace: *native.Namespace,
    frame: std.mem.Allocator,
    path: []const u8,
    fault: ImportFault,
) !void {
    const head = namespace.store.head;
    for (0..1 << 16) |offset| {
        ImportValidationProbe.calls = 0;
        ImportValidationProbe.offset = offset;
        if (fault == .service) injected.fail_index = injected.index + offset;
        const result = service.importCheckpoint(frame, "realization-import", path);
        injected.fail_index = std.math.maxInt(usize);
        const err = if (result) |_| return else |err| err;
        const validated = fault == .service or ImportValidationProbe.calls == 1;
        if (err == error.OutOfMemory and validated and !namespace.store.fenced and
            contracts.eql(head, namespace.store.head)) continue;
        std.debug.print("import fault {s} at {d}: {s}, validated {}, fenced {}\n", .{
            @tagName(fault),
            offset,
            @errorName(err),
            validated,
            namespace.store.fenced,
        });
        return error.ImportFaultNotRetryable;
    }
    return error.UnfinishedImportFaults;
}

test "T-B14 a failed validation-driver discard is reaped, fences, and close retries it" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try fixture.initImageWithLength(4096);
    try fixture.initApplication();
    try fixture.initPaths();
    fixture.launch.selection = .direct;
    try fixture.initOwner();
    try RealizationTranscript.install(fixture.frame, &fixture.service, fixture.launch.witness());
    const id = try directPark(&fixture);
    const root = fixture.path_buffer[0..fixture.length];
    const path = try std.fmt.allocPrint(fixture.frame, "{s}/reaped-export.bundle", .{root});
    _ = try fixture.service.exportCheckpoint(fixture.frame, id, path);
    try fixture.service.close(fixture.frame);
    fixture.service_live = false;
    try fixture.namespace.close();
    fixture.namespace_live = false;
    const destination = try std.fmt.allocPrint(fixture.frame, "{s}/import-reaped", .{root});
    var namespace = try native.Namespace.open(fixture.a, fixture.io, destination);
    defer expectCleanup(namespace.close());
    var profile = fixture.profile;
    var launch: Launch = .{ .selection = .direct };
    defer launch.close();
    try launch.roots(fixture.a, fixture.application.image, &profile);
    var service = try native.tasks.Service(FairTypes).init(
        fixture.a,
        fixture.io,
        &namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        profile,
    );
    var service_live = true;
    defer if (service_live) expectCleanup(service.close(fixture.frame));
    service.import_validation_probe = ReapedValidation.observe;
    ReapedValidation.calls = 0;
    defer evaluator.teardown_faults = .{};
    const imported = service.importCheckpoint(fixture.frame, "reaped-import", path);
    try std.testing.expect(std.meta.isError(imported));
    try std.testing.expectEqual(1, evaluator.teardown_faults.fired);
    try std.testing.expect(namespace.store.fenced);
    const reaper = service.roots.reaper();
    try std.testing.expect(!reaper.empty());
    service_live = false;
    try service.close(fixture.frame);
    try std.testing.expect(reaper.empty());
}

const ReapedValidation = struct {
    var calls: usize = 0;
    fn observe(_: *evaluator.Driver) anyerror!void {
        calls += 1;
        if (calls == 2) evaluator.teardown_faults = .{ .effect = .teardown, .times = 1 };
    }
};

var tm1_selections: u32 = 0;

fn tm1CountSelections(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
    if (std.mem.eql(u8, transition, "certification.selection")) tm1_selections += 1;
}

fn tm1AdaptiveSlot(
    fixture: *ControllerMicroprogressFixture,
    lifetime: enum { retained, retired },
) !struct { [16]u8, HeldAttempt } {
    try legacyOwner(fixture);
    const probe = try legacyPark(fixture);
    const pair = (try heldAttempt(fixture, probe)).pair;
    const owner = fixture.service.certifier.?;
    const certification = native.certification;
    const code: certification.Code = .of(pair);
    const passed: certification.PairState = .{
        .pair = code,
        .ordinal = certification.probation,
        .publications = certification.probation,
        .compared_publications = certification.probation,
        .agreements = certification.probation,
    };
    const store = &fixture.namespace.store;
    try store.begin();
    try store.putCertification(
        @backingInt(certification.Kind.pair),
        std.mem.asBytes(&code),
        std.mem.asBytes(&passed),
    );
    try fixture.namespace.commit("certification.test-probation");
    fixture.submitted = try fixture.service.submit(fixture.frame, "t-m1-operation", 10);
    const id = fixture.submitted.receipt.task;
    var instant = owner.now();
    owner.frozen = instant;
    const estimate = (try owner.pairState(pair)).estimate;
    try std.testing.expectEqual(null, try owner.adaptive(.{ .task = id }, pair, estimate, instant));
    instant += 150 * std.time.ns_per_s;
    owner.frozen = instant;
    try handRoot(fixture, id);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(fixture.service));
    switch (lifetime) {
        .retired => try fixture.service.park(fixture.frame),
        .retained => try std.testing.expect(!try Lifecycle.retainActive(
            &fixture.service,
            fixture.frame,
        )),
    }
    const held = try heldAttempt(fixture, id);
    const chosen = try owner.selection(id) orelse return error.NoAdaptiveSelection;
    try std.testing.expect(contracts.eql(chosen.key, held.key));
    try fixture.namespace.barrier();
    const custody = held.key;
    const mapped = fixture.namespace.custody.contains(custody);
    try std.testing.expectEqual(lifetime == .retained, mapped);
    return .{ id, held };
}

fn tm1ExpectTaken(fixture: *ControllerMicroprogressFixture, id: [16]u8, held: HeldAttempt) !void {
    const owner = fixture.service.certifier.?;
    if (try owner.selection(id)) |chosen|
        try std.testing.expect(!contracts.eql(chosen.key, held.key));
    try std.testing.expect(!contracts.eql((try owner.ledger(id)).outstanding, held.key));
    const custody = held.key;
    try std.testing.expect(!fixture.namespace.custody.contains(custody));
    try workspace_test_support.expectKeyLinearity(&fixture.service, fixture.frame);
}

test "root cut refusal: T-M1 a slot-named key's selection is taken once its slot clears" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id, const held = try tm1AdaptiveSlot(&fixture, .retired);
    const owner = fixture.service.certifier.?;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 3 };
    try resumeParked(&fixture.service, fixture.frame, id);
    const blocked = try blockedTurn(&fixture, id);
    try std.testing.expectEqual(3, injectedFired());
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    clearInjections();
    owner.frozen = owner.now() + 10_000 * std.time.ns_per_s;
    _ = try fixture.service.requestCancel(fixture.frame, "t-m1-cancel", id, "stop");
    tm1_selections = 0;
    fixture.namespace.store.observe_transition = tm1CountSelections;
    defer fixture.namespace.store.observe_transition = null;
    try pumpIdle(&fixture);
    try fixture.namespace.barrier();
    try std.testing.expect(tm1_selections >= 1);
    try tm1ExpectTaken(&fixture, id, held);
}

test "root cut refusal: T-M1 a root's slot key dropped in process has its selection taken" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id, const held = try tm1AdaptiveSlot(&fixture, .retained);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .site = .pump, .times = 1 };
    for (0..64) |_| {
        if (injectedFired() != 0) break;
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        _ = try fixture.service.pump(fixture.frame);
    } else return error.FaultNotReached;
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expect(!fixture.namespace.store.fenced);
    const custody = held.key;
    try std.testing.expect(!fixture.namespace.custody.contains(custody));
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(fixture.service));
    try std.testing.expect(!try Lifecycle.retainActive(&fixture.service, fixture.frame));
    try fixture.namespace.barrier();
    try tm1ExpectTaken(&fixture, id, held);
}

const TransientAllocation = struct {
    parent: std.mem.Allocator,
    index: usize = 0,
    fail_index: usize = std.math.maxInt(usize),

    fn allocator(self: *TransientAllocation) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *TransientAllocation = @ptrCast(@alignCast(context));
        defer self.index += 1;
        if (self.index == self.fail_index) return null;
        return self.parent.rawAlloc(len, alignment, ra);
    }
    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) bool {
        const self: *TransientAllocation = @ptrCast(@alignCast(context));
        return self.parent.rawResize(memory, alignment, len, ra);
    }
    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *TransientAllocation = @ptrCast(@alignCast(context));
        return self.parent.rawRemap(memory, alignment, len, ra);
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *TransientAllocation = @ptrCast(@alignCast(context));
        self.parent.rawFree(memory, alignment, ra);
    }
};

const ImageIdentityOwner = struct {
    image: []u8,
    identity: [32]u8,
    manifest: []u8,
    application: native.discovery.Application,
    handlers: native.Registry,
    grants: [3]native.registry.Grant,
    profile: native.tasks.Profile,

    fn init(
        self: *ImageIdentityOwner,
        a: std.mem.Allocator,
        frame: std.mem.Allocator,
        comptime Program: type,
    ) !void {
        try self.compile(a, frame, Program);
        try self.admit(a, frame);
    }

    fn compile(
        self: *ImageIdentityOwner,
        a: std.mem.Allocator,
        frame: std.mem.Allocator,
        comptime Program: type,
    ) !void {
        var compiled = try protean.compile(a, protean.system(.{
            .InitialArgs = u32,
            .Result = u32,
            .Failure = void,
            .application = Program,
        }));
        defer compiled.deinit();
        const length = try horos.data.program_image.encodedLength(compiled.image());
        self.image = try frame.alloc(u8, length);
        _ = try horos.data.program_image.encode(a, compiled.image(), self.image);
        var admitted = try horos.data.program_image.Admitted.decode(a, self.image);
        defer admitted.deinit();
        self.identity = admitted.identity();
        self.manifest = try ownerManifest(frame, self.image, self.identity, "image-identity");
    }

    fn admit(self: *ImageIdentityOwner, a: std.mem.Allocator, frame: std.mem.Allocator) !void {
        self.application = .{
            .arena = .init(a),
            .metadata = .null,
            .manifest = .null,
            .manifest_id = "unit",
            .image = .of(self.image),
            .image_identity = self.identity,
        };
        errdefer self.application.deinit();
        const parsed = try native.json.parse(
            self.application.arena.allocator(),
            self.manifest,
            .{},
        );
        self.application.manifest = parsed.value;
        var leaf = native.leaf(u32, u32, .{
            .identity = "fair.leaf.v1",
            .resource_role = "local",
        }, increment);
        leaf.background = true;
        self.handlers = try native.Registry.init(a, &.{
            leaf,
            native.question(u32, u32, .{
                .identity = "fair.question.v1",
                .resource_role = "user",
                .answer_schema_id = "fair.answer.v1",
            }, presentImageIdentityQuestion),
            native.inbox.declaration(u32),
        });
        errdefer self.handlers.deinit();
        self.profile = .{
            .id = "offline",
            .runtime_identity = @splat(42),
            .bytes = "image-identity",
            .resources = &.{"image-identity-resource"},
            .authority = .{ .grants = &self.grants, .principal = "test", .tenant = "test" },
        };
        const resource = try self.profile.resourceIdentity(frame, self.identity);
        for (&self.grants, self.handlers.entries) |*grant, entry| grant.* = .{
            .identity = entry.declaration.identity,
            .resource_role = entry.declaration.resource_role,
            .resource_identity = resource,
        };
    }

    fn deinit(self: *ImageIdentityOwner) void {
        self.handlers.deinit();
        self.application.deinit();
    }

    fn open(
        self: *ImageIdentityOwner,
        a: std.mem.Allocator,
        io: std.Io,
        namespace: *native.Namespace,
    ) !native.tasks.Service(FairTypes) {
        return .init(a, io, namespace, .{
            .image = self.image,
            .application = "image-identity",
            .manifest = self.manifest,
        }, &self.application, self.handlers, self.profile);
    }
};

const ImageIdentitySuccessor = struct {
    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const number = try b.scalar(u32);
        const entry = try b.declare(&.{number}, number, &.{}, &.{});
        try b.define(entry, try b.pure(try b.reference(b.parameter(entry, 0))));
        return b.module(entry, try b.scalar(void));
    }
};

fn presentImageIdentityQuestion(ctx: native.Context, value: u32) !native.json.Value {
    return native.json.number(ctx.allocator, value);
}

fn imageIdentityState(frame: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) ![]u8 {
    var buffer: [4096]u8 = undefined;
    const length = try dir.realPath(io, &buffer);
    return std.fmt.allocPrint(frame, "{s}/state", .{buffer[0..length]});
}

test "a loaded image is hashed once, verified once when stored, and residency checks reuse it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const frame = arena.allocator();
    var owner: ImageIdentityOwner = undefined;
    try owner.compile(a, frame, FairApplication);
    const observation = native.testing.digest_observation;
    observation.watch(&.{owner.image});
    defer observation.watch(&.{});
    try owner.admit(a, frame);
    defer owner.deinit();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var namespace =
        try native.Namespace.open(a, io, try imageIdentityState(frame, io, temporary.dir));
    defer expectCleanup(namespace.close());
    var service = try owner.open(a, io, &namespace);
    defer expectCleanup(service.close(frame));
    const loaded = observation.observed(0);
    const admitted = try service.submit(frame, "image-identity-yielder", 0);
    const stored = observation.observed(0);
    for (0..4) |_| try std.testing.expect(try service.pump(frame) == .progressed);
    _ = try service.message(frame, "image-identity-message", admitted.receipt.task, 7);
    _ = try service.submit(frame, "image-identity-resident", 0);
    try std.testing.expectEqual(stored, observation.observed(0));
    try std.testing.expectEqual(1, loaded);
    try std.testing.expectEqual(2, stored);
    var task = try service.task(frame, admitted.receipt.task);
    defer task.deinit();
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(owner.image, &expected, .{});
    try std.testing.expectEqual(expected, task.value.image.digest);
    try std.testing.expectEqual(owner.image.len, task.value.image.bytes);
}

test "a residency check rejects a task admitted under a different image" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const frame = arena.allocator();
    var original: ImageIdentityOwner = undefined;
    try original.init(a, frame, FairApplication);
    defer original.deinit();
    var successor: ImageIdentityOwner = undefined;
    try successor.compile(a, frame, ImageIdentitySuccessor);
    try std.testing.expect(!std.mem.eql(u8, original.image, successor.image));
    const observation = native.testing.digest_observation;
    observation.watch(&.{successor.image});
    defer observation.watch(&.{});
    try successor.admit(a, frame);
    defer successor.deinit();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var namespace =
        try native.Namespace.open(a, io, try imageIdentityState(frame, io, temporary.dir));
    defer expectCleanup(namespace.close());
    const task_id = admitted: {
        var service = try original.open(a, io, &namespace);
        defer expectCleanup(service.close(frame));
        break :admitted (try service.submit(frame, "image-identity-waiting", 3)).receipt.task;
    };
    {
        var service = try successor.open(a, io, &namespace);
        defer expectCleanup(service.close(frame));
        try std.testing.expectEqual(1, observation.observed(0));
        const generation = namespace.store.head.generation;
        try std.testing.expectError(
            error.IncompatibleProfile,
            service.message(frame, "image-identity-foreign", task_id, 7),
        );
        try std.testing.expectEqual(generation, namespace.store.head.generation);
        try std.testing.expectEqual(1, observation.observed(0));
    }
    var service = try original.open(a, io, &namespace);
    defer expectCleanup(service.close(frame));
    _ = try service.message(frame, "image-identity-accepted", task_id, 7);
}

test "a service refuses image bytes other than the ones its application admitted" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const frame = arena.allocator();
    var owner: ImageIdentityOwner = undefined;
    try owner.init(a, frame, FairApplication);
    defer owner.deinit();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var namespace =
        try native.Namespace.open(a, io, try imageIdentityState(frame, io, temporary.dir));
    defer expectCleanup(namespace.close());
    const copied = try frame.dupe(u8, owner.image);
    const altered = try frame.dupe(u8, owner.image);
    altered[altered.len - 1] ^= 1;
    for ([_][]const u8{ copied, altered, owner.image[0 .. owner.image.len - 1] }) |image| {
        const generation = namespace.store.head.generation;
        try std.testing.expectError(error.InvalidAssets, native.tasks.Service(FairTypes).init(
            a,
            io,
            &namespace,
            .{ .image = image, .application = "image-identity", .manifest = owner.manifest },
            &owner.application,
            owner.handlers,
            owner.profile,
        ));
        try std.testing.expectEqual(generation, namespace.store.head.generation);
    }
    var service = try owner.open(a, io, &namespace);
    defer expectCleanup(service.close(frame));
    _ = try service.submit(frame, "image-identity-admitted", 3);
}

test "image identity admission releases every acquisition when allocation fails" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var owner: ImageIdentityOwner = undefined;
    try owner.compile(a, arena.allocator(), FairApplication);
    try std.testing.checkAllAllocationFailures(a, admitImageIdentity, .{&owner});
}

test "a service derives its stored guest from the matching launch" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const frame = arena.allocator();
    var owner: ImageIdentityOwner = undefined;
    try owner.init(a, frame, FairApplication);
    defer owner.deinit();
    const other = try outwardImage();
    const foreign = try evaluator.launch(a, .of(&other), null);
    defer expectCleanup(foreign.close());
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var namespace =
        try native.Namespace.open(a, io, try imageIdentityState(frame, io, temporary.dir));
    defer expectCleanup(namespace.close());
    owner.profile.roots = foreign.roots;
    const generation = namespace.store.head.generation;
    try std.testing.expectError(error.InvalidAssets, owner.open(a, io, &namespace));
    try std.testing.expectEqual(generation, namespace.store.head.generation);

    const launched = try evaluator.launch(a, owner.application.image, null);
    defer expectCleanup(launched.close());
    owner.profile.roots = launched.roots;
    const host = launched.roots.host();
    var blocked = std.testing.FailingAllocator.init(a, .{});
    const prepared = retained: {
        var service = try owner.open(blocked.allocator(), io, &namespace);
        defer expectCleanup(service.close(frame));
        try std.testing.expectError(
            error.MissingArtifact,
            service.prepareStoredProgram(frame, owner.application.image.reference),
        );
        try namespace.store.begin();
        errdefer namespace.store.rollback();
        const ref = try namespace.store.putContent(owner.application.image);
        const other_ref = try namespace.store.putObject(&other);
        try namespace.commit("test.programs");
        const alternate = (try service.prepareStoredProgram(frame, other_ref)).prepared;
        defer expectCleanup(host.releasePrepared(alternate));
        const resident = try host.start(alternate, a, &.{ 1, 42 });
        try host.releaseResident(resident);
        blocked.fail_index = blocked.alloc_index;
        defer blocked.fail_index = std.math.maxInt(usize);
        const first = (try service.prepareStoredProgram(blocked.allocator(), ref)).prepared;
        defer expectCleanup(host.releasePrepared(first));
        const second = (try service.prepareStoredProgram(blocked.allocator(), ref)).prepared;
        errdefer expectCleanup(host.releasePrepared(second));
        try std.testing.expect(first != second);
        try std.testing.expect(!blocked.has_induced_failure);
        break :retained second;
    };
    defer expectCleanup(host.releasePrepared(prepared));
    const input = try protean.contracts.encodeOwned(FairTypes.Input, frame, 0);
    const resident = try host.start(prepared, a, input);
    try host.releaseResident(resident);
}

fn admitImageIdentity(a: std.mem.Allocator, owner: *ImageIdentityOwner) !void {
    var frame = std.heap.ArenaAllocator.init(a);
    defer frame.deinit();
    try owner.admit(a, frame.allocator());
    owner.deinit();
}

test "a write-protected checkpointed namespace audits through read-only access" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(a, "{s}/protected", .{buffer[0..length]});
    defer a.free(path);
    var owner = try native.Namespace.open(a, io, path);
    try owner.store.begin();
    try owner.commit("before-protection");
    try owner.database.exec("PRAGMA wal_checkpoint(TRUNCATE);");
    try owner.close();
    var dir = try temporary.dir.openDir(io, "protected", .{});
    defer dir.close(io);
    try dir.deleteFile(io, "state.sqlite-wal");
    try dir.setFilePermissions(io, "state.sqlite", .fromMode(0o400), .{});
    var handlers = try native.Registry.init(a, &.{});
    defer handlers.deinit();
    const report = try native.Namespace.audit(a, io, path, handlers, null);
    try std.testing.expectEqual(0, report.tasks);
    try std.testing.expectError(error.FileNotFound, dir.access(io, "state.sqlite-wal", .{}));
    try std.testing.expectError(error.FileNotFound, dir.access(io, "state.sqlite-shm", .{}));
}

test "contract equality compares separately decoded records by value" {
    const a = std.testing.allocator;
    const state = native.testing.state;
    const reference: state.Reference = .{ .digest = @splat(7), .bytes = 9 };
    const dependencies = [_]state.Reference{ reference, .{ .digest = @splat(8), .bytes = 3 } };
    const encoded = try contracts.encodeOwned(state.OuterOperation, a, .{
        .capsule = reference,
        .dependencies = .{ .items = &dependencies },
        .control = reference,
        .guest_quantum = 256,
    });
    defer a.free(encoded);
    var first = try contracts.decodeOwned(state.OuterOperation, a, encoded);
    defer first.deinit();
    var second = try contracts.decodeOwned(state.OuterOperation, a, encoded);
    defer second.deinit();
    try std.testing.expect(contracts.eql(first.value, second.value));
    const shared = first.value.dependencies.items.ptr == second.value.dependencies.items.ptr;
    try std.testing.expect(!shared);
    var changed = second.value;
    changed.guest_quantum = 1;
    try std.testing.expect(!contracts.eql(first.value, changed));
}

var s6b_fault: struct { transition: []const u8 = "", fired: u32 = 0 } = .{};

fn s6bFailTransition(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
    if (s6b_fault.fired != 0 or !std.mem.eql(u8, transition, s6b_fault.transition)) return;
    s6b_fault.fired += 1;
    return error.InjectedFault;
}

fn s6bRootCut(
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
) !?native.testing.state.CutRecord {
    const identity = native.testing.state.controllerExecutionIdentity(id);
    const store = &fixture.namespace.store;
    const bytes = (try store.recordBytes(fixture.frame, "root_operation", identity, id)) orelse
        return null;
    const saved =
        try protean.contracts.decodeOwned(native.testing.state.RootOperation, fixture.frame, bytes);
    return saved.value.cut;
}

fn s6bExpectParked(fixture: *ControllerMicroprogressFixture, id: [16]u8, held: HeldAttempt) !void {
    const parked = (try rootRow(&fixture.namespace, fixture.frame, id)).pending.?.attempt.?;
    try std.testing.expectEqual(held.key, parked.key);
}

test "root cut refusal: a fence after a failed settle records no refusal and parks the key" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.InvalidInput }, 1);
    const held = try heldAttempt(&fixture, id);
    s6b_fault = .{ .transition = "task.blocked" };
    defer s6b_fault = .{};
    fixture.namespace.store.observe_transition = s6bFailTransition;
    for (0..4096) |_| {
        _ = fixture.service.pump(fixture.frame) catch break;
        if (s6b_fault.fired != 0) break;
    } else return error.FaultNotReached;
    fixture.namespace.store.observe_transition = null;
    try std.testing.expectEqual(1, s6b_fault.fired);
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expect(fixture.namespace.store.fenced);
    try restartOwner(&fixture);
    try s6bExpectParked(&fixture, id, held);
    try expectUnsettled(&fixture, held);
    clearInjections();
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .times = 1 };
    const restarted = (try fixture.service.task(fixture.frame, id)).value;
    _ = try fixture.service.resumeTask(fixture.frame, "fenced-restart", id, restarted.revision);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try std.testing.expectEqual(1, injectedFired());
    const after = try fixture.service.certifier.?.pairState(held.pair);
    try std.testing.expectEqual(held.before.refusals + 1, after.refusals);
    try std.testing.expectEqual(held.before.ordinal + 1, after.ordinal);
    if ((try rootRow(&fixture.namespace, fixture.frame, id)).pending) |turn|
        try std.testing.expectEqual(null, turn.attempt);
}

fn s6bRequestedTransient(restart: bool) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 1);
    const held = try heldAttempt(&fixture, id);
    evaluator.kosmos_calls = .{};
    for (0..4096) |_| {
        if (injectedFired() != 0) break;
        _ = try fixture.service.pump(fixture.frame);
    } else return error.FaultNotReached;
    try std.testing.expectEqualDeep(
        @TypeOf(evaluator.kosmos_calls){ .adopt = 1 },
        evaluator.kosmos_calls,
    );
    try std.testing.expect(!fixture.namespace.store.fenced);
    try std.testing.expectEqual(.transient, (try s6bRootCut(&fixture, id)).?.class.?);
    try s6bExpectParked(&fixture, id, held);
    if (restart) {
        try restartOwner(&fixture);
        const restarted = (try fixture.service.task(fixture.frame, id)).value;
        const revision = restarted.revision;
        _ = try fixture.service.resumeTask(fixture.frame, "transient-restart", id, revision);
    }
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expectEqual(null, settled.blocker);
    try std.testing.expectEqual(1, settled.execution_revision);
    try expectPublishedUnder(&fixture, held);
}

test "root cut refusal: a requested root's transient publication refusal parks without advancing" {
    try s6bRequestedTransient(false);
}

test "root cut refusal: a requested root's transient refusal retries from checkpoint on restart" {
    try s6bRequestedTransient(true);
}

fn s6bWaits(fixture: *ControllerMicroprogressFixture, id: [16]u8) bool {
    return fixture.service.runnableWaits(.{ .task = id });
}

fn s6bDeadline(fixture: *ControllerMicroprogressFixture, id: [16]u8) ?*i96 {
    const runnable = fixture.service.runnable;
    for (runnable.items(.subject), runnable.items(.until)) |subject, *until| {
        if (contracts.eql(subject, @as(@TypeOf(subject), .{ .task = id }))) return until;
    }
    return null;
}

test "root cut refusal: seventeen subjects refused transiently each back off" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    var ids: [17][16]u8 = undefined;
    for (&ids, 0..) |*id, n| {
        const operation = try std.fmt.allocPrint(fixture.frame, "paced-{d}", .{n});
        id.* = (try fixture.service.submit(fixture.frame, operation, 10)).receipt.task;
    }
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = std.math.maxInt(u32) };
    var refused: [17]bool = @splat(false);
    var count: usize = 0;
    for (0..1 << 16) |_| {
        if (count == ids.len) break;
        const before = injectedFired();
        _ = try fixture.service.pump(fixture.frame);
        if (injectedFired() == before) continue;
        for (ids, &refused) |id, *seen| {
            if (seen.*) continue;
            const cut = try s6bRootCut(&fixture, id) orelse continue;
            if (cut.refusals == 0) continue;
            seen.* = true;
            count += 1;
            try std.testing.expect(s6bWaits(&fixture, id));
            (s6bDeadline(&fixture, id) orelse return error.MissingDeadline).* =
                std.math.maxInt(i96);
        }
    } else return error.FaultNotReached;
    try std.testing.expectEqual(ids.len, count);
}

fn s6bTransientWait(fixture: *ControllerMicroprogressFixture, id: [16]u8, fired: u32) !i96 {
    for (0..4096) |_| {
        if (s6bDeadline(fixture, id)) |until| until.* = 0;
        _ = try fixture.service.pump(fixture.frame);
        if (injectedFired() < fired) continue;
        const now = std.Io.Clock.awake.now(fixture.io).nanoseconds;
        const until = s6bDeadline(fixture, id) orelse return 0;
        return if (until.* == 0) 0 else until.* - now;
    }
    return error.FaultNotReached;
}

fn s6bExpectWait(waited: i96, milliseconds: i96) !void {
    const wanted = milliseconds * std.time.ns_per_ms;
    try std.testing.expect(waited <= wanted and waited > @divTrunc(wanted, 2));
}

test "root cut refusal: an unscheduled service waits after the issuer closes" {
    try lateRetry(true, false, false);
}

test "root cut refusal: a newly scheduled service inherits the remaining wait" {
    try lateRetry(false, true, true);
}

fn lateRetry(close: bool, resume_peer: bool, second: bool) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 2);
    const frame = fixture.frame;
    var peer = try peerService(&fixture);
    defer expectCleanup(peer.close(frame));
    try s6bExpectWait(try s6bTransientWait(&fixture, id, 1), 100);
    if (second) try s6bExpectWait(try s6bTransientWait(&fixture, id, 2), 200);
    const deadline = (s6bDeadline(&fixture, id) orelse return error.MissingDeadline).*;
    if (close) {
        try fixture.service.close(frame);
        fixture.service_live = false;
    }
    if (resume_peer) {
        const task = (try peer.task(frame, id)).value;
        _ = try peer.resumeTask(frame, "join-held", id, task.revision);
        const index = peer.runnable.find(.{ .task = id }, 0) orelse return error.MissingRunnable;
        try std.testing.expectEqual(deadline, peer.runnable.items(.until)[index]);
    } else {
        try std.testing.expectEqual(0, peer.runnable.len);
        try std.testing.expect(peer.runnableWaits(.{ .task = id }));
    }
    try std.testing.expect(!peer.runnableWaits(.{ .task = @splat(137) }));
    try peer.validateWorkspace(frame, id);
}

test "root cut refusal: transient waits follow the refusal count across resumes" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, std.math.maxInt(u32));
    try s6bExpectWait(try s6bTransientWait(&fixture, id, 1), 100);
    try s6bExpectWait(try s6bTransientWait(&fixture, id, 2), 200);
    try std.testing.expectEqual(0, try s6bTransientWait(&fixture, id, 3));
    const blocked = (try fixture.service.task(fixture.frame, id)).value;
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    _ = try fixture.service.resumeTask(fixture.frame, "paced-reopen", id, blocked.revision);
    try s6bExpectWait(try s6bTransientWait(&fixture, id, 4), 100);
    try fixture.service.park(fixture.frame);
    const parked = (try fixture.service.task(fixture.frame, id)).value;
    _ = try fixture.service.resumeTask(fixture.frame, "mid-reopen", id, parked.revision);
    try s6bExpectWait(try s6bTransientWait(&fixture, id, 5), 200);
    try std.testing.expectEqual(0, try s6bTransientWait(&fixture, id, 6));
    const again = (try fixture.service.task(fixture.frame, id)).value;
    try std.testing.expectEqual(.publication_refused, again.blocker.?);
}

fn s6bOverflowRows(fixture: *ControllerMicroprogressFixture, id: [16]u8) !usize {
    var rows: usize = 0;
    const kind = @backingInt(native.certification.Kind.overflow);
    for (try fixture.namespace.store.certifications(fixture.frame, kind)) |raw| {
        const row = std.mem.bytesToValue(native.certification.Overflow, raw);
        if (contracts.eql(row.task, id)) rows += 1;
    }
    return rows;
}

test "root cut refusal: a resumed root's slot-key drop then transient refusal keeps its evidence" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.OutOfMemory }, 2);
    const held = try heldAttempt(&fixture, id);
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(2, injectedFired());
    try std.testing.expectEqual(null, settled.blocker);
    try std.testing.expectEqual(1, settled.execution_revision);
    try std.testing.expect(!fixture.namespace.store.fenced);
    try expectPublishedUnder(&fixture, held);
    try std.testing.expectEqual(0, try s6bOverflowRows(&fixture, id));
}

fn s6bForgedRoot(
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
    row: native.testing.state.RootOperation,
) !void {
    var facts = try fixture.service.prepareWorkspaceValidation(id);
    defer facts.deinit();
    const store = &fixture.namespace.store;
    try store.begin();
    defer store.rollback();
    const identity = native.testing.state.controllerExecutionIdentity(id);
    const Row = native.testing.state.RootOperation;
    try store.putTurnRecord(Row, "root_operation", identity, id, row);
    const manifest = fixture.service.assets.manifest;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(manifest, &digest, .{});
    const index = try store.archiveIndex(fixture.frame, id, .{
        .digest = digest,
        .bytes = manifest.len,
    });
    const records = index.records.items;
    return fixture.service.validateWorkspaceRecordsPrepared(fixture.frame, id, records, &facts);
}

test "root cut refusal: an abandon whose final row keeps the refused cut fails validation" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .cut = .producer }, std.math.maxInt(u32));
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    const refused = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expect(!refused.cut.?.cancel);
    clearInjections();
    _ = try fixture.service.requestCancel(fixture.frame, "forged-abandon", id, "stop");
    const abandoned = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqual(null, abandoned.pending);
    try std.testing.expectEqual(null, abandoned.cut);
    try s6bForgedRoot(&fixture, id, abandoned);
    var stale = abandoned;
    stale.execution_revision -= 1;
    try std.testing.expectError(error.InvalidArchive, s6bForgedRoot(&fixture, id, stale));
    var kept = abandoned;
    kept.cut = refused.cut;
    try std.testing.expectError(error.InvalidArchive, s6bForgedRoot(&fixture, id, kept));
}

fn s6bParkedRefusal(site: evaluator.RefusalSite, err: kosmos.Error, times: u32) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    try resumeParked(&fixture.service, fixture.frame, id);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expect(fixture.service.residents.active.?.root_control != null);
    const parked = try rootRow(&fixture.namespace, fixture.frame, id);
    evaluator.kosmos_refusals = .{ .err = err, .times = times, .site = site };
    try fixture.service.park(fixture.frame);
    try std.testing.expectEqual(times, evaluator.kosmos_refusals.fired);
    try std.testing.expect(!fixture.namespace.store.fenced);
    const row = try rootRow(&fixture.namespace, fixture.frame, id);
    const record = row.cut.?;
    try std.testing.expectEqual(.transient, record.class.?);
    try std.testing.expectEqualStrings(@errorName(err), try record.@"error".text());
    try std.testing.expect(contracts.eql(parked.pending, row.pending));
    clearInjections();
    var refused = try fixture.service.task(fixture.frame, id);
    defer refused.deinit();
    if (refused.value.schedule == .parked)
        _ = try fixture.service.resumeTask(fixture.frame, "s6b-resume", id, refused.value.revision);
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(null, settled.blocker);
}

test "root cut refusal: retainCapsule OutOfMemory twice at a suspend is a refusal value" {
    try s6bParkedRefusal(.retain, error.OutOfMemory, 2);
}

test "T-m6 root a root bare lift with unchanged premises and an unfenced pair is rejected" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 3);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    const frame = fixture.frame;
    const row = try rootRow(&fixture.namespace, frame, id);
    const refused = row.cut.?;
    try std.testing.expectEqual(.transient, refused.class.?);
    try fixture.service.validateWorkspace(frame, id);
    var bare = row;
    bare.cut = .{ .premises = refused.premises, .executable = refused.executable };
    const store = &fixture.namespace.store;
    try store.begin();
    defer store.rollback();
    const Root = native.testing.state.RootOperation;
    try store.putTurnRecord(Root, "root_operation", bare.id, id, bare);
    try std.testing.expectError(
        error.InvalidArchive,
        fixture.service.validateWorkspace(frame, id),
    );
}

fn s6bForgeRootCut(
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
    row: native.testing.state.RootOperation,
) !void {
    try fixture.service.validateWorkspace(fixture.frame, id);
    const store = &fixture.namespace.store;
    try store.begin();
    defer store.rollback();
    const Root = native.testing.state.RootOperation;
    try store.putTurnRecord(Root, "root_operation", row.id, id, row);
    try std.testing.expectError(
        error.InvalidArchive,
        fixture.service.validateWorkspace(fixture.frame, id),
    );
}

test "T-m6 root a forged clear with the refused turn still present is rejected" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    try resumeParked(&fixture.service, fixture.frame, id);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    const parked = try rootRow(&fixture.namespace, fixture.frame, id);
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1, .site = .retain };
    try fixture.service.park(fixture.frame);
    clearInjections();
    const row = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqual(.transient, row.cut.?.class.?);
    try std.testing.expect(row.pending != null);
    try std.testing.expect(contracts.eql(parked.pending, row.pending));
    var cleared = row;
    cleared.cut = null;
    try s6bForgeRootCut(&fixture, id, cleared);
}

test "T-m6 root a forged reopen reset with no progress is rejected" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 3);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    _ = try fixture.service.resumeTask(fixture.frame, "t-m6-reopen", id, blocked.revision);
    const row = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expect(row.cut.?.reopens > 0);
    var reset = row;
    reset.cut.?.reopens = 0;
    try s6bForgeRootCut(&fixture, id, reset);
}

test "T-m6 root a transient block requires reopening before another refusal" {
    try blockedRootRetry(false, true);
    try blockedRootRetry(false, false);
}

fn blockedRootRetry(sixth: bool, reopen: bool) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const count: u32 = if (sixth) 6 else 3;
    const times = count + @as(u32, @intFromBool(reopen));
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, times);
    const frame = fixture.frame;
    const service = &fixture.service;
    var blocked = try settleRefusal(&fixture, id);
    if (sixth) {
        _ = try service.resumeTask(frame, "next-block", id, blocked.revision);
        blocked = try settleRefusal(&fixture, id);
    }
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try std.testing.expectEqual(count, injectedFired());
    var row = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expect(row.pending != null);
    try std.testing.expectEqual(count, row.cut.?.refusals);
    try service.validateWorkspace(frame, id);
    if (reopen) {
        _ = try service.resumeTask(frame, "next-retry", id, blocked.revision);
        _ = try s6bTransientWait(&fixture, id, count + 1);
        const next = try rootRow(&fixture.namespace, frame, id);
        try std.testing.expectEqual(count + 1, next.cut.?.refusals);
        try std.testing.expectEqual(row.cut.?.reopens + 1, next.cut.?.reopens);
        try std.testing.expect(contracts.eql(row.cut.?.at, next.cut.?.at));
        return service.validateWorkspace(frame, id);
    }
    const store = &fixture.namespace.store;
    const Row = native.testing.state.RootOperation;
    try store.begin();
    defer store.rollback();
    row.cut.?.refusals += 1;
    try store.putTurnRecord(Row, "root_operation", row.id, id, row);
    const snapshot = try store.putObject(try contracts.encodeOwned(Row, frame, row));
    var parent = blocked;
    parent.revision += 1;
    parent.event_high += 1;
    try store.putEvent(.{
        .task = id,
        .seq = parent.event_high,
        .revision = parent.revision,
        .kind = .cut,
        .data = .{ .bytes = native.testing.turn_verdict.root_cut },
        .subject_publications = .{ .items = &.{.{ .root = .{
            .id = row.id,
            .observation = snapshot,
        } }} },
    });
    try store.putTask(parent, blocked.revision);
    try std.testing.expectError(error.InvalidArchive, service.validateWorkspace(frame, id));
}

fn s6bFencePending(fixture: *ControllerMicroprogressFixture, id: [16]u8) !void {
    const row = try rootRow(&fixture.namespace, fixture.frame, id);
    const attempt = row.pending.?.attempt.?;
    const pair: native.certification.Pair = .{
        .artifact = attempt.artifact,
        .compiler = attempt.compiler,
        .code = attempt.code,
    };
    try fixture.namespace.store.begin();
    try fixture.service.certifier.?.importFence(pair, .{});
    try fixture.namespace.commit("certification.test-fence");
}

test "T-m6 root a fenced restart keeps the lifted cut and its at" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 3);
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    const frame = fixture.frame;
    clearInjections();
    try s6bFencePending(&fixture, id);
    _ = try fixture.service.resumeTask(frame, "t-m6-restart", id, blocked.revision);
    const lifted = (try rootRow(&fixture.namespace, frame, id)).cut.?;
    try std.testing.expectEqual(null, lifted.class);
    try std.testing.expectEqual(0, lifted.refusals);
    _ = try s6bOpenedRoot(&fixture, id);
    const restarted = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expectEqual(null, restarted.pending);
    try std.testing.expect(contracts.eql(restarted.cut, @as(?@TypeOf(lifted), lifted)));
    try fixture.service.validateWorkspace(frame, id);
}

const S6bDenied = struct { id: [16]u8, seen: u64 };

fn s6bSeen(fixture: *ControllerMicroprogressFixture, id: [16]u8, seen: u64) !u64 {
    const pending = (try rootRow(&fixture.namespace, fixture.frame, id)).pending orelse
        return seen;
    var at = try S6bWalk.Refusals.position(&fixture.service, fixture.frame, pending.capsule, 0);
    defer at.deinit();
    return @max(seen, at.at.revision);
}

fn s6bDeniedRoot(fixture: *ControllerMicroprogressFixture) !S6bDenied {
    const id = try refusedOwner(fixture, .{ .kosmos = error.Busy }, 1);
    const frame = fixture.frame;
    for (0..4096) |_| {
        if (injectedFired() != 0) break;
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        _ = try fixture.service.pump(frame);
    } else return error.UnrefusedRoot;
    const refused = (try rootRow(&fixture.namespace, frame, id)).cut.?;
    try std.testing.expectEqual(1, refused.refusals);
    return s6bDeny(fixture, id);
}

fn s6bDeny(fixture: *ControllerMicroprogressFixture, id: [16]u8) !S6bDenied {
    const frame = fixture.frame;
    const certification = native.certification;
    const task = (try fixture.service.task(frame, id)).value;
    try certification.request_stage.save(fixture.service.certifier.?, .{ .task = id }, .{
        .revision = task.execution_revision,
        .control = @splat(23),
        .control_revision = task.revision,
    }, fixture.service.roots.source(), .{
        .checkpoint = "held checkpoint",
        .outcome = try frame.dupe(u8, "held request"),
        .certified = .{ .pair = std.mem.zeroes(certification.Pair), .attempt = null },
    }, null);
    var seen = try s6bSeen(fixture, id, 0);
    for (0..4096) |_| {
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        _ = try fixture.service.pump(frame);
        const current = (try fixture.service.task(frame, id)).value;
        if (current.blocker == .denied) break;
        seen = try s6bSeen(fixture, id, seen);
    } else return error.UndeniedRoot;
    return .{ .id = id, .seen = seen };
}

test "T-m6 root a deny keeps the refused cut and its counts" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = (try s6bDeniedRoot(&fixture)).id;
    const row = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqual(null, row.pending);
    try std.testing.expectEqual(1, row.cut.?.refusals);
    try std.testing.expectEqual(.transient, row.cut.?.class.?);
    try fixture.service.validateWorkspace(fixture.frame, id);
}

test "T-m6 root Cancel abandons a refused turn after a deny" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = (try s6bDeniedRoot(&fixture)).id;
    const frame = fixture.frame;
    const denied = (try fixture.service.task(frame, id)).value;
    _ = try fixture.service.requestCancel(frame, "t-m6-deny-cancel", id, "Cancel it");
    const cancelled = (try fixture.service.task(frame, id)).value;
    try std.testing.expectEqual(denied.execution_revision + 1, cancelled.execution_revision);
    const row = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expectEqual(null, row.cut);
    try fixture.service.validateWorkspace(frame, id);
}

fn refuseRootPublication(fixture: *ControllerMicroprogressFixture) !void {
    evaluator.kosmos_refusals = .{ .site = .publish, .err = error.Busy, .times = 1 };
    defer clearInjections();
    for (0..32) |_| {
        _ = try fixture.service.pump(fixture.frame);
        if (injectedFired() != 0) break;
    } else return error.MissingRefusal;
    try std.testing.expectEqual(1, injectedFired());
}

fn restartCancelHistory(tape: *ScheduleHistory.Tape, steps: u8) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    const a = fixture.frame;
    const service = &fixture.service;
    const held = try heldAttempt(&fixture, id);
    const early = try tape.choose(2) != 0;
    if (early) try fencePair(&fixture, held.pair);
    const count = try tape.choose(std.math.clamp(steps, 1, 7));
    try ScheduleHistory.reopen(service, a, id, count);
    _ = try service.requestCancel(a, "stop", id, "stop");
    if (!early) try fencePair(&fixture, held.pair);
    var walk = try S6bWalk.of(&fixture, id);
    const prior = walk.row.cut.?;
    try std.testing.expectEqual(count + 1, prior.reopens);
    try std.testing.expectEqual(early, prior.pair == null);
    _ = try S6bWalk.Refusals.scope(service, a, &walk.parent, .{ .root = &walk.row }, .{});
    const root = try s6bOpenedRoot(&fixture, id);
    try std.testing.expect(!root.attemptOpen());
    try service.validateWorkspace(a, id);
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
    try Lifecycle.endActive(service, .discard);
    if (try tape.choose(2) != 0) {
        try restartOwner(&fixture);
        try ScheduleHistory.reopen(service, a, id, 1);
    }
    const recovered = try rootRow(&fixture.namespace, a, id);
    if (recovered.pending) |pending| {
        try std.testing.expectEqualDeep(walk.row.pending.?.control, pending.control);
        try refuseRootPublication(&fixture);
        const abandoned = try rootRow(&fixture.namespace, a, id);
        try std.testing.expectEqual(null, abandoned.cut);
        try std.testing.expectEqual(recovered.execution_revision + 1, abandoned.execution_revision);
    }
    try refuseRootPublication(&fixture);
    const refused = try rootRow(&fixture.namespace, a, id);
    try std.testing.expectEqual(prior.at.?.revision + 1, refused.floor.?);
    try std.testing.expect(refused.cut.?.cancel and refused.cut.?.reopens == 0);
    try ScheduleHistory.reopen(service, a, id, 1);
    const resumed = try rootRow(&fixture.namespace, a, id);
    try std.testing.expectEqual(1, resumed.cut.?.reopens);
    try service.validateWorkspace(a, id);
    for (service.runnable.items(.until)) |*until| until.* = 0;
    try pumpIdle(&fixture);
    try expectOutcome(&fixture, id, .cancelled);
}

test "root cut refusal: cancellation after restart has its own reopen count" {
    try ScheduleHistory.check(restartCancelHistory, .restart_cancel, 7, &.{32});
}

fn deniedCancelHistory(tape: *ScheduleHistory.Tape, steps: u8) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    const a = fixture.frame;
    const service = &fixture.service;
    const when = try tape.choose(3);
    const pending = when == 1;
    const last: u8 = if (pending) 6 else 7;
    const count = 1 + try tape.choose(std.math.clamp(steps, 1, last));
    try ScheduleHistory.reopen(service, a, id, count);
    if (pending) _ = try service.requestCancel(a, "pending", id, "stop");
    const prior = try rootRow(&fixture.namespace, a, id);
    try std.testing.expect(prior.pending != null and prior.cut.?.class == null);
    try std.testing.expectEqual(count + @as(usize, @intFromBool(pending)), prior.cut.?.reopens);
    const denied = try s6bDeny(&fixture, id);
    if (!pending) {
        const held = try rootRow(&fixture.namespace, a, id);
        try std.testing.expectEqual(null, held.pending);
        try std.testing.expectEqual(count, held.cut.?.reopens);
        const saved = service.profile.runtime_identity;
        defer service.profile.runtime_identity = saved;
        if (when == 2) service.profile.runtime_identity[0] ^= 1;
        _ = try service.requestCancel(a, "stop", id, "stop");
        if (when == 2) {
            const parked = (try service.task(a, id)).value;
            try std.testing.expectEqual(.incompatible_profile, parked.blocker.?);
        }
    }
    if (when != 0) {
        if (try tape.choose(2) == 0) {
            try s6bResume(&fixture, id);
        } else _ = try service.requestCancel(a, "stop-again", id, "stop");
    }
    try refuseRootPublication(&fixture);
    const refused = try rootRow(&fixture.namespace, a, id);
    try std.testing.expect(refused.floor.? > denied.seen);
    try std.testing.expectEqual(prior.execution_revision + 1, refused.execution_revision);
    try std.testing.expect(refused.cut.?.cancel and refused.cut.?.reopens == 0);
    try ScheduleHistory.reopen(service, a, id, 1);
    const retried = try rootRow(&fixture.namespace, a, id);
    try std.testing.expectEqual(1, retried.cut.?.reopens);
    try service.validateWorkspace(a, id);
}

test "T-m6 root cancellation has its own reopen count on either side of a denial" {
    try ScheduleHistory.check(deniedCancelHistory, .root_cancel, 7, &.{ 60, 40, 14 });
}

test "T-m6 root a premise change after a deny lifts the kept cut and keeps its at" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = (try s6bDeniedRoot(&fixture)).id;
    const frame = fixture.frame;
    const denied = (try rootRow(&fixture.namespace, frame, id)).cut.?;
    try std.testing.expect(denied.at != null);
    var switched = (try fixture.service.task(frame, id)).value;
    try std.testing.expect(switched.controller_runtime == null);
    switched.controller_runtime = switched.input;
    switched.revision += 1;
    const store = &fixture.namespace.store;
    try store.begin();
    try store.putTask(switched, switched.revision - 1);
    try fixture.namespace.commit("test.controller-runtime");
    _ = try fixture.service.resumeTask(frame, "t-m6-deny-lift", id, switched.revision);
    const lifted = (try rootRow(&fixture.namespace, frame, id)).cut.?;
    try std.testing.expectEqual(null, lifted.class);
    try std.testing.expectEqual(0, lifted.refusals);
    try std.testing.expect(!contracts.eql(lifted.premises, denied.premises));
    try std.testing.expect(contracts.eql(lifted.at, denied.at));
}

const S6bParked = struct {
    id: [16]u8,
    before: [3]native.testing.state.OuterOperation,
};

fn s6bResume(fixture: *ControllerMicroprogressFixture, id: [16]u8) !void {
    var parked = try fixture.service.task(fixture.frame, id);
    defer parked.deinit();
    if (parked.value.schedule != .parked) return;
    const revision = parked.value.revision;
    const operation = try std.fmt.allocPrint(fixture.frame, "t-m6-resume-{d}", .{revision});
    _ = try fixture.service.resumeTask(fixture.frame, operation, id, revision);
}

test "root cut refusal: cached work advances after its root cannot suspend" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const a = fixture.frame;
    const service = &fixture.service;
    const Service = @TypeOf(service.*);
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, Service);
    const Execution = native.testing.workspace_execution.Operations(FairTypes, Service);
    service.residents.limit = 2;
    const task = (try service.submit(a, "sibling-root", 10)).receipt.task;
    const id = try workspace_test_support.startYieldingWork(service, a, task);
    const work = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.yielded, work.outcome_kind);
    try Lifecycle.shelve(service, a);
    const subject: native.workspace.Subject = .{ .task = task, .work = id };
    try std.testing.expect(service.residents.owner(subject) != null);
    service.roots.pace(1);
    try handRoot(&fixture, task);
    service.runnable.cursor = service.runnable.find(.{ .task = task }, 0) orelse
        return error.MissingRoot;
    try std.testing.expectEqual(.progressed, try service.pump(a));
    const active = service.residents.active orelse return error.MissingRoot;
    try std.testing.expect(active.subject == .root and active.root_control != null);
    try std.testing.expect(active.advanced and contracts.eql(task, active.task));
    try std.testing.expect(service.residents.owner(subject) != null);
    const opens = service.scheduling.resident_opens;
    const before = (try service.task(a, task)).value;
    var parent = before;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .retain, .times = 1 };
    _ = try Execution.workspaceResident(service, a, &parent, work);
    const saved = (try service.task(a, task)).value;
    try std.testing.expectEqual(before.revision + 1, saved.revision);
    try std.testing.expectEqual(before.event_high + 1, saved.event_high);
    try std.testing.expectEqualDeep(saved, parent);
    const step = try Execution.workspaceAdvance(
        service,
        a,
        parent,
        work,
        .resume_yield,
        null,
        @splat(0),
        null,
    );
    const receipt = (step orelse return error.MissingChildPublication).receipt;
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try std.testing.expectEqual(opens, service.scheduling.resident_opens);
    try std.testing.expect(!fixture.namespace.store.fenced);
    const root = try rootRow(&fixture.namespace, a, task);
    const cut = root.cut orelse return error.MissingRootRefusal;
    try std.testing.expectEqual(1, cut.refusals);
    try std.testing.expectEqual(.transient, cut.class.?);
    try std.testing.expectEqualStrings("Busy", try cut.@"error".text());
    try std.testing.expectEqual(null, root.pending);
    const after = (try service.task(a, task)).value;
    const child = (try service.workspaceWork(a, task, work.id)).value;
    try std.testing.expectEqual(before.revision + 2, after.revision);
    try std.testing.expectEqual(before.event_high + 2, after.event_high);
    try std.testing.expectEqual(before.execution_revision, after.execution_revision);
    try std.testing.expectEqual(before.schedule, after.schedule);
    try std.testing.expectEqual(before.blocker, after.blocker);
    try std.testing.expectEqual(after.revision, receipt.revision);
    try std.testing.expectEqualDeep(work.id, receipt.workspace.?);
    try std.testing.expectEqual(after.event_high, child.event_watermark);
    try std.testing.expectEqual(work.execution_revision + 1, child.execution_revision);
    try std.testing.expectEqual(.yielded, child.outcome_kind);
    try service.validateWorkspace(a, task);
}

fn s6bOpenedRoot(fixture: *ControllerMicroprogressFixture, id: [16]u8) !*evaluator.Root {
    const service = &fixture.service;
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
    var task = (try service.task(fixture.frame, id)).value;
    return Lifecycle.resident(service, fixture.frame, &task);
}

fn s6bBeginSlices(fixture: *ControllerMicroprogressFixture, id: [16]u8) !void {
    const service = &fixture.service;
    const task = (try service.task(fixture.frame, id)).value;
    const root = try s6bOpenedRoot(fixture, id);
    if (service.residents.active.?.root_control == null) {
        const request = native.testing.root_turns.request(.none, false);
        try root.begin(request);
        service.residents.active.?.root_control = try contracts.encodeOwned(
            protocol.Control,
            service.allocator,
            request.control,
        );
        service.residents.active.?.root_quantum = request.quantum;
    }
    const turn = try (try root.retainTurn(service.allocator, s6bProvenance(task))).value(root);
    defer turn.deinit(service.allocator);
}

fn s6bProvenance(task: native.testing.state.Task) kosmos.Capsule.Provenance {
    var custody: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&task.id, &custody, .{});
    return .{
        .execution = native.testing.state.controllerExecutionIdentity(task.id),
        .custody = custody,
        .publication = .{ .digest = task.checkpoint.digest, .bytes = task.checkpoint.bytes },
    };
}

fn s6bSuspended(fixture: *ControllerMicroprogressFixture, id: [16]u8) !S6bWalk.Operation {
    try s6bResume(fixture, id);
    const before = try rootRow(&fixture.namespace, fixture.frame, id);
    if (before.pending == null) try s6bBeginSlices(fixture, id);
    for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try fixture.service.park(fixture.frame);
    const row = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqual(before.execution_revision, row.execution_revision);
    return row.pending.?;
}

fn s6bOwner(fixture: *ControllerMicroprogressFixture) !void {
    try legacyOwner(fixture);
    fixture.service.roots.pace(microprogress_pace / 8);
}

fn s6bBefore(fixture: *ControllerMicroprogressFixture) !S6bParked {
    try s6bOwner(fixture);
    const id = try legacyPark(fixture);
    var lives: S6bParked = .{ .id = id, .before = undefined };
    lives.before[0] = (try rootRow(&fixture.namespace, fixture.frame, id)).pending.?;
    for (lives.before[1..]) |*operation| operation.* = try s6bSuspended(fixture, id);
    try s6bFencePending(fixture, id);
    try s6bResume(fixture, id);
    _ = try s6bOpenedRoot(fixture, id);
    const restarted = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqual(null, restarted.pending);
    return lives;
}

const S6bPositions = struct {
    id: [16]u8,
    before: [3]native.testing.state.Reference,
    after: native.testing.state.OuterOperation,
};

fn s6bLives(fixture: *ControllerMicroprogressFixture) !S6bPositions {
    try s6bOwner(fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    const id = (try service.submit(frame, "t-m6-positions", 10)).receipt.task;
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    const task = (try service.task(frame, id)).value;
    try std.testing.expectEqual(1, task.execution_revision);
    const driver = evaluator.rootDriver(service.residents.active.?.driver.root);
    try (try driver.beginAdvance(.none, native.testing.root_turns.guest_quantum)).value(driver);
    var lives: S6bPositions = .{ .id = id, .before = undefined, .after = undefined };
    const store = &fixture.namespace.store;
    try store.begin();
    defer store.rollback();
    for (&lives.before) |*reference| {
        try std.testing.expect(!try (try driver.pumpCut(1)).value(driver));
        const bytes = try (try driver.retainCapsule(s6bProvenance(task))).value(driver);
        reference.* = try store.putObject(bytes);
    }
    try fixture.namespace.commit("test.retained-capsules");
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
    try Lifecycle.endActive(service, .discard);
    service.roots.pace(1);
    var walk: S6bWalk = try .of(fixture, id);
    const last = try walk.record(lives.before[2]);
    {
        try store.begin();
        defer store.rollback();
        var floored = walk.row;
        floored.floor = last.outer_revision + 1;
        const RootOp = native.testing.state.RootOperation;
        try store.putTurnRecord(RootOp, "root_operation", floored.id, id, floored);
        try fixture.namespace.commit("test.s6b-floor");
    }
    try s6bBeginSlices(fixture, id);
    for (0..64) |_| {
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        const next = evaluator.rootDriver(service.residents.active.?.driver.root);
        if (try next.outerRevision() > last.outer_revision) break;
    } else return error.NoLaterCapsule;
    try service.park(frame);
    lives.after = (try rootRow(&fixture.namespace, frame, id)).pending.?;
    return lives;
}

const S6bWalk = struct {
    const turns = native.testing.turn_verdict;
    const Refusals = turns.Operations(FairTypes, native.tasks.Service(FairTypes));
    const Cut = native.testing.state.CutRecord;
    const At = native.testing.state.CutAt;
    const Operation = native.testing.state.OuterOperation;

    service: *native.tasks.Service(FairTypes),
    frame: std.mem.Allocator,
    parent: native.testing.state.Task,
    row: native.testing.state.RootOperation,

    fn of(fixture: *ControllerMicroprogressFixture, id: [16]u8) !S6bWalk {
        return .{
            .service = &fixture.service,
            .frame = fixture.frame,
            .parent = (try fixture.service.task(fixture.frame, id)).value,
            .row = try rootRow(&fixture.namespace, fixture.frame, id),
        };
    }
    fn at(walk: *S6bWalk, reference: native.testing.state.Reference) !At {
        var held = try Refusals.position(walk.service, walk.frame, reference, 0);
        defer held.deinit();
        return held.at;
    }
    fn record(walk: *S6bWalk, reference: native.testing.state.Reference) !kosmos.Capsule.Record {
        const held = try Refusals.position(walk.service, walk.frame, reference, 0);
        return held.record().?;
    }
    fn refused(walk: *S6bWalk, held: native.testing.state.Reference, reopens: u32) !Cut {
        const executable = walk.parent.runtime_identity;
        return .{
            .premises = turns.premises(walk.parent, .{ .root = &walk.row }, executable),
            .executable = executable,
            .refusals = 1,
            .reopens = reopens,
            .class = .transient,
            .@"error" = .of("Busy"),
            .at = try walk.at(held),
        };
    }
    fn admitted(walk: *S6bWalk, last: Cut, after: Cut, lift: bool) !?turns.Moment {
        const turn: turns.Turn = .{ .root = &walk.row };
        return Refusals.cutAdmitted(walk.service, walk.frame, walk.parent, turn, last, after, lift);
    }
    fn carried(walk: *S6bWalk, last: Cut, kept: ?Cut) !void {
        const turn: turns.Turn = .{ .root = &walk.row };
        return Refusals.cutCarried(walk.service, walk.frame, walk.parent, turn, last, kept);
    }
};

fn checkRefusalText(
    walk: *S6bWalk,
    last: S6bWalk.Cut,
    moved: S6bWalk.Cut,
    after: S6bWalk.Cut,
    text_bytes: []const u8,
    valid: bool,
) !void {
    var prior = last;
    var carried = moved;
    var published = after;
    prior.reason = .of(text_bytes);
    carried.reason = prior.reason;
    published.reason = prior.reason;
    if (valid) {
        try walk.carried(prior, carried);
        try std.testing.expectEqual(.refusal, (try walk.admitted(last, published, false)).?);
        try std.testing.expectEqualStrings(text_bytes, try published.reason.text());
    } else {
        try std.testing.expectError(error.InvalidArchive, walk.admitted(last, published, false));
        try std.testing.expectError(error.InvalidArchive, walk.carried(prior, carried));
    }
}

test "T-m6 root a refusal after dropped progress keeps the progressed at and passes the walk" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const lives = try s6bLives(&fixture);
    var walk: S6bWalk = try .of(&fixture, lives.id);
    const c = try walk.record(lives.before[1]);
    const y = try walk.record(lives.before[2]);
    const z = try walk.record(lives.after.capsule);
    try std.testing.expect(S6bWalk.turns.follows(y, c));
    try std.testing.expect(z.guest_revision < c.guest_revision);
    try std.testing.expect(S6bWalk.turns.follows(z, y));
    const last = try walk.refused(lives.before[1], 2);
    var capsule = lives.after;
    capsule.capsule = lives.before[2];
    capsule.origin = 1;
    const service = walk.service;
    const moved = (try S6bWalk.Refusals.progressedAt(service, walk.frame, last, capsule, null)).?;
    try std.testing.expectEqual(0, moved.reopens);
    try std.testing.expect(contracts.eql(moved.at, @as(?S6bWalk.At, try walk.at(lives.before[2]))));
    var after = moved;
    after.refusals += 1;
    after.at = try S6bWalk.Refusals.stampTurn(service, walk.frame, moved.at, lives.after);
    try std.testing.expect(contracts.eql(after.at, moved.at));
    try std.testing.expectEqual(.refusal, (try walk.admitted(last, after, false)).?);
    try walk.carried(last, moved);
    try checkRefusalText(&walk, last, moved, after, "retry \u{2026}", true);
    try checkRefusalText(&walk, last, moved, after, "\xff", false);
    var truncated: [64]u8 = @splat('a');
    truncated[63] = 0xc2;
    try checkRefusalText(&walk, last, moved, after, &truncated, false);
    var stamped = after;
    stamped.at = try walk.at(lives.after.capsule);
    stamped.at.?.origin = lives.after.origin;
    try std.testing.expectError(error.InvalidArchive, walk.admitted(last, stamped, false));
}

test "T-m6 root seven reopens survive until a later comparable suspension" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const lives = try s6bLives(&fixture);
    var walk: S6bWalk = try .of(&fixture, lives.id);
    const first = try walk.refused(lives.before[1], 0);
    const debt: S6bWalk.Cut = .{
        .premises = first.premises,
        .executable = first.executable,
        .reopens = 7,
        .at = first.at,
    };
    try std.testing.expectError(error.InvalidArchive, walk.admitted(debt, first, false));
    try std.testing.expectError(error.InvalidArchive, walk.carried(debt, null));
    var later = lives.after;
    later.capsule = lives.before[2];
    later.origin = 1;
    const replay = S6bWalk.Refusals;
    const moved = (try replay.progressedAt(walk.service, walk.frame, debt, later, null)).?;
    try std.testing.expectEqual(0, moved.reopens);
    try std.testing.expectEqual(null, moved.class);
    try std.testing.expectEqualDeep(try walk.at(later.capsule), moved.at.?);
    try walk.carried(debt, moved);
    const accepted = try walk.refused(later.capsule, 0);
    try std.testing.expectEqual(.refusal, (try walk.admitted(debt, accepted, false)).?);
    const eighth = try replay.reopenedTurn(walk.service, walk.frame, debt, lives.after);
    try std.testing.expectEqual(.unclassified, eighth.class.?);
    try std.testing.expectEqual(.reopen, (try walk.admitted(debt, eighth, false)).?);
    var changed = eighth;
    changed.cancel = !eighth.cancel;
    try std.testing.expectError(error.InvalidArchive, walk.admitted(debt, changed, false));
}

test "T-m6 root a forged reset that names an unpublished earlier capsule is rejected" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const lives = try s6bLives(&fixture);
    var walk: S6bWalk = try .of(&fixture, lives.id);
    const last = try walk.refused(lives.before[2], 2);
    for ([_]native.testing.state.Reference{ lives.before[1], lives.after.capsule }) |named| {
        const origins = if (contracts.eql(named, lives.after.capsule))
            [_]u64{ 1, 2, lives.after.origin }
        else
            [_]u64{ 1, 1, 1 };
        for (origins) |origin| {
            var reset = last;
            reset.reopens = 0;
            reset.at = try walk.at(named);
            reset.at.?.origin = origin;
            try std.testing.expectError(error.InvalidArchive, walk.admitted(last, reset, false));
            try std.testing.expectError(error.InvalidArchive, walk.carried(last, reset));
            var refused = reset;
            refused.refusals += 1;
            try std.testing.expectError(error.InvalidArchive, walk.admitted(last, refused, false));
        }
    }
}

fn s6bEncoded(comptime Value: type, value: Value) !usize {
    const bytes = try protean.contracts.encodeOwned(Value, std.testing.allocator, value);
    defer std.testing.allocator.free(bytes);
    return bytes.len;
}

test "T-m6 root a lift after a later-lifetime capsule above the stamp passes the walk" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const lives = try s6bLives(&fixture);
    var walk: S6bWalk = try .of(&fixture, lives.id);
    const c = try walk.record(lives.before[2]);
    const x = try walk.record(lives.after.capsule);
    try std.testing.expect(x.outer_revision > c.outer_revision);
    try std.testing.expect(x.guest_revision < c.guest_revision);
    try std.testing.expect(contracts.eql(walk.row.pending, @as(?S6bWalk.Operation, lives.after)));
    var last = try walk.refused(lives.before[2], 0);
    const premises = last.premises;
    last.premises = @splat(9);
    const lifted: S6bWalk.Cut = .{
        .premises = premises,
        .executable = last.executable,
        .at = last.at,
    };
    try std.testing.expectEqual(null, try walk.admitted(last, lifted, true));
}

test "T-m6 root a strictly later capsule on a restarted floored resident resets reopens" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const lives = try s6bLives(&fixture);
    const service = &fixture.service;
    const frame = fixture.frame;
    var walk: S6bWalk = try .of(&fixture, lives.id);
    const prior = try walk.record(lives.before[2]);
    const last = try walk.refused(lives.before[2], 2);
    service.roots.pace(1);
    const rev = (try service.task(frame, lives.id)).value.revision;
    _ = try service.resumeTask(frame, "f3-resume", lives.id, rev);
    try s6bBeginSlices(&fixture, lives.id);
    const started = (try rootRow(&fixture.namespace, frame, lives.id)).pending.?.origin;
    const target = started + prior.outer_revision;
    for (0..64) |_| {
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        const next = evaluator.rootDriver(service.residents.active.?.driver.root);
        if (try next.outerRevision() > target) break;
    } else return error.NoLaterCapsule;
    try service.park(frame);
    const later_op = (try rootRow(&fixture.namespace, frame, lives.id)).pending.?;
    const later_rec = try walk.record(later_op.capsule);
    try std.testing.expect(later_rec.guest_revision < prior.guest_revision);
    try std.testing.expect(S6bWalk.turns.follows(later_rec, prior));
    const moved = (try S6bWalk.Refusals.progressedAt(service, frame, last, later_op, null)).?;
    try std.testing.expectEqual(0, moved.reopens);
    var expected = try walk.at(later_op.capsule);
    expected.origin = later_op.origin;
    try std.testing.expect(contracts.eql(moved.at, @as(?S6bWalk.At, expected)));
    try walk.carried(last, moved);
    var after = moved;
    after.refusals += 1;
    try std.testing.expectEqual(.refusal, (try walk.admitted(last, after, false)).?);
}

test "T-m6 root a refused publication stamps the restart floor before the next turn" {
    try restartStamp(1, .keep);
}

test "T-m6 root a fresh bare position cannot predate its known restart floor" {
    try restartStamp(1, .first);
}

test "T-m6 root a parked bare refusal fixes the retained floor" {
    try restartStamp(1, .drift);
}

test "T-m6 root an open retry cannot advance its restart floor by one" {
    try restartStamp(1, .retry_drift);
}

test "T-m6 root a pending turn excludes a restart floor" {
    try pendingRootPosition(.parked, .mixed, 2);
}

test "T-m6 root a blocked pending turn cannot silently restart" {
    try pendingRootPosition(.deterministic, .cancel, 1);
    try pendingRootPosition(.deterministic, .drop, 2);
    try pendingRootPosition(.transient, .drop, 1);
}

fn pendingRootPosition(
    phase: enum { parked, deterministic, transient },
    change: enum { keep, mixed, drop, cancel },
    gap: u64,
) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const id = switch (phase) {
        .parked => blk: {
            try legacyOwner(&fixture);
            break :blk try legacyPark(&fixture);
        },
        .deterministic => try refusedOwner(&fixture, .{ .adopt = error.InvalidInput }, 1),
        .transient => try refusedOwner(&fixture, .{ .kosmos = error.Busy }, 3),
    };
    if (phase != .parked) {
        const blocked = try settleRefusal(&fixture, id);
        try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
        try std.testing.expectEqual(if (phase == .transient) @as(u32, 3) else 1, injectedFired());
        clearInjections();
    }
    var walk = try S6bWalk.of(&fixture, id);
    const pending = walk.row.pending orelse return error.MissingPendingTurn;
    try std.testing.expectEqual(null, walk.row.floor);
    try std.testing.expectEqual(phase == .deterministic, pending.attempt == null);
    const revision = (try walk.at(pending.capsule)).revision;
    try s6bForgedRoot(&fixture, id, walk.row);
    var changed = walk.row;
    switch (change) {
        .keep => return,
        .mixed => {},
        .drop => {
            try std.testing.expect(phase != .parked);
            changed.pending = null;
        },
        .cancel => {
            _ = try walk.service.requestCancel(walk.frame, "pending-cancel", id, "stop");
            const abandoned = try rootRow(&fixture.namespace, walk.frame, id);
            try std.testing.expectEqual(null, abandoned.pending);
            try std.testing.expectEqual(revision + 1, abandoned.floor.?);
            return walk.service.validateWorkspace(walk.frame, id);
        },
    }
    changed.floor = try std.math.add(u64, revision, gap);
    try std.testing.expectError(error.InvalidArchive, s6bForgedRoot(&fixture, id, changed));
    try walk.service.validateWorkspace(walk.frame, id);
}

const RestartStamp = enum { keep, first, previous, drift, retry, retry_drift };

fn restartStamp(steps: usize, change: RestartStamp) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try s6bOwner(&fixture);
    const service = &fixture.service;
    const frame = fixture.frame;
    const id = (try service.submit(frame, "refused-restart", 10)).receipt.task;
    try handRoot(&fixture, id);
    try s6bPumps(&fixture, steps);
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
    try Lifecycle.release(service, frame, .retire);
    try s6bFencePending(&fixture, id);
    const root = try s6bOpenedRoot(&fixture, id);
    const restarted = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expectEqual(null, restarted.pending);
    try std.testing.expectEqual(null, restarted.cut);
    const floor = restarted.floor.?;
    try std.testing.expect(floor > 1);
    try std.testing.expectEqual(floor, try root.outerRevision());
    const retry = change == .retry or change == .retry_drift;
    if (retry) {
        evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1 };
    } else evaluator.refusals = .{ .cause = .producer, .times = 1 };
    _ = try service.pump(frame);
    try std.testing.expectEqual(1, injectedFired());
    const refused = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expectEqual(restarted.execution_revision, refused.execution_revision);
    try std.testing.expectEqual(null, refused.pending);
    const stamp = refused.cut.?.at.?;
    try std.testing.expectEqual(null, stamp.capsule);
    try std.testing.expectEqual(floor, stamp.revision);
    try service.validateWorkspace(frame, id);
    try std.testing.expectEqual(floor, stamp.origin);
    try std.testing.expectEqual(floor, refused.floor.?);
    if (retry) {
        try std.testing.expectEqual(.transient, refused.cut.?.class.?);
        try std.testing.expectEqual(1, refused.cut.?.refusals);
        try std.testing.expectEqual(null, (try service.task(frame, id)).value.blocker);
    }
    var walk = try S6bWalk.of(&fixture, id);
    const turn: S6bWalk.turns.Turn = .{ .root = &walk.row };
    const admit = S6bWalk.Refusals.cutAdmitted;
    var cut = refused.cut.?;
    const moment = try admit(service, frame, walk.parent, turn, null, cut, false);
    try std.testing.expectEqual(.refusal, moment.?);
    cut.at.?.origin = switch (change) {
        .keep, .retry => return,
        .first => 1,
        .previous => floor - 1,
        .drift, .retry_drift => {
            var changed = refused;
            if (!retry) try std.testing.expectEqual(.deterministic, refused.cut.?.class.?);
            changed.floor = floor + 1;
            try std.testing.expectError(error.InvalidArchive, s6bForgedRoot(&fixture, id, changed));
            return service.validateWorkspace(frame, id);
        },
    };
    walk.row.cut = cut;
    try std.testing.expectError(
        error.InvalidArchive,
        admit(service, frame, walk.parent, turn, null, cut, false),
    );
}

test "T-m6 root a fenced restart floors the next lifetime across a discarded driver" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const lives = try s6bBefore(&fixture);
    const frame = fixture.frame;
    var walk: S6bWalk = try .of(&fixture, lives.id);
    var highest: u64 = 0;
    for (lives.before) |held| {
        highest = @max(highest, (try walk.record(held.capsule)).outer_revision);
    }
    const floor = (try rootRow(&fixture.namespace, frame, lives.id)).floor.?;
    try std.testing.expectEqual(highest + 1, floor);
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(fixture.service));
    try Lifecycle.endActive(&fixture.service, .discard);
    try s6bBeginSlices(&fixture, lives.id);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(frame));
    const live_driver = evaluator.rootDriver(fixture.service.residents.active.?.driver.root);
    try std.testing.expect(try live_driver.outerRevision() >= floor);
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1, .site = .retain };
    try fixture.service.park(frame);
    clearInjections();
    const stamped = (try rootRow(&fixture.namespace, frame, lives.id)).cut.?.at.?;
    try std.testing.expect(contracts.eql(stamped, try walk.at(lives.before[2].capsule)));
    const first = try s6bSuspended(&fixture, lives.id);
    try std.testing.expect((try walk.record(first.capsule)).outer_revision > highest);
}

test "T-m6 root a deny floors the next lifetime above the dropped capsule" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const denied = try s6bDeniedRoot(&fixture);
    const frame = fixture.frame;
    const floor = (try rootRow(&fixture.namespace, frame, denied.id)).floor.?;
    try std.testing.expect(floor > denied.seen);
    const parked = (try fixture.service.task(frame, denied.id)).value;
    _ = try fixture.service.resumeTask(frame, "t-m6-deny-floor", denied.id, parked.revision);
    try s6bBeginSlices(&fixture, denied.id);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(frame));
    try fixture.service.park(frame);
    const first = (try rootRow(&fixture.namespace, frame, denied.id)).pending.?;
    var walk: S6bWalk = try .of(&fixture, denied.id);
    try std.testing.expect((try walk.record(first.capsule)).outer_revision >= floor);
}

test "T-m6 root a stamp with nothing pending holds until a capsule passes its revision" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try s6bOwner(&fixture);
    const frame = fixture.frame;
    const id = (try fixture.service.submit(frame, "t-m6-null-stamp", 10)).receipt.task;
    try s6bBeginSlices(&fixture, id);
    for (0..2) |_| {
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        try std.testing.expectEqual(.progressed, try fixture.service.pump(frame));
    }
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1, .site = .retain };
    try fixture.service.park(frame);
    clearInjections();
    const stamped = (try rootRow(&fixture.namespace, frame, id)).cut.?.at.?;
    try std.testing.expectEqual(null, stamped.capsule);
    try std.testing.expect(stamped.revision > 1);
    var walk: S6bWalk = try .of(&fixture, id);
    const early = try s6bSuspended(&fixture, id);
    const outer = (try walk.record(early.capsule)).outer_revision;
    try std.testing.expect(outer > 0 and outer <= stamped.revision);
    const held = (try rootRow(&fixture.namespace, frame, id)).cut.?;
    try std.testing.expect(contracts.eql(held.at, @as(?S6bWalk.At, stamped)));
    for (0..64) |_| {
        const next = try s6bSuspended(&fixture, id);
        if ((try walk.record(next.capsule)).outer_revision <= stamped.revision) continue;
        const moved = (try rootRow(&fixture.namespace, frame, id)).cut.?;
        const position: ?S6bWalk.At = try walk.at(next.capsule);
        try std.testing.expect(contracts.eql(moved.at, position));
        try std.testing.expectEqual(0, moved.reopens);
        try fixture.service.validateWorkspace(frame, id);
        return;
    }
    return error.NoLaterCapsule;
}

fn s6bPumps(fixture: *ControllerMicroprogressFixture, steps: usize) !void {
    for (0..steps) |_| {
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    }
}

fn s6bReplay(origin: usize, early: ?usize, deny: bool, stride: usize) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try s6bOwner(&fixture);
    const service = &fixture.service;
    const frame = fixture.frame;
    const id = (try service.submit(frame, "replay-count", 10)).receipt.task;
    try s6bBeginSlices(&fixture, id);
    try s6bPumps(&fixture, origin);
    if (early) |prefix| {
        evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1, .site = .retain };
        try service.park(frame);
        try std.testing.expectEqual(1, injectedFired());
        clearInjections();
        const refused = try rootRow(&fixture.namespace, frame, id);
        try std.testing.expectEqual(null, refused.cut.?.at.?.capsule);
        try s6bResume(&fixture, id);
        try s6bBeginSlices(&fixture, id);
        try s6bPumps(&fixture, prefix);
    }
    try service.park(frame);
    try s6bResume(&fixture, id);
    const kept = try rootRow(&fixture.namespace, frame, id);
    const anchor = kept.cut.?.at.?;
    try std.testing.expectEqual(early == null, anchor.capsule != null);
    if (deny) {
        _ = try s6bDeny(&fixture, id);
        try s6bResume(&fixture, id);
    } else {
        try s6bFencePending(&fixture, id);
    }
    _ = try s6bOpenedRoot(&fixture, id);
    const restarted = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expect(restarted.floor.? > 1);
    try std.testing.expect(contracts.eql(anchor, restarted.cut.?.at.?));
    var replayed: usize = 0;
    while (replayed <= origin) {
        try s6bResume(&fixture, id);
        const before = try rootRow(&fixture.namespace, frame, id);
        const lifting = replayed == 0 and !deny;
        const debt = if (lifting) 0 else before.cut.?.reopens;
        if (replayed != 0) try std.testing.expect(debt != 0);
        if (before.pending == null) try s6bBeginSlices(&fixture, id);
        const next = if (replayed == origin) 1 else @min(stride, origin - replayed);
        try s6bPumps(&fixture, next);
        replayed += next;
        try service.park(frame);
        const row = try rootRow(&fixture.namespace, frame, id);
        const later = replayed > origin;
        const cut = row.cut.?;
        try std.testing.expectEqual(later, !contracts.eql(anchor, cut.at.?));
        try std.testing.expectEqual(if (later) 0 else debt, cut.reopens);
        if (lifting) try std.testing.expectEqual(null, cut.pair);
        if (replayed == origin) try std.testing.expect(cut.reopens != 0);
        if (later) try std.testing.expect(contracts.eql(row.pending.?.capsule, cut.at.?.capsule.?));
    }
    try service.validateWorkspace(frame, id);
}

test "T-m6 root a raised restart floor cannot promote earlier or equal replay" {
    try s6bReplay(4, 1, false, 1);
    try s6bReplay(3, null, false, 1);
    try s6bReplay(3, 2, true, 1);
}

test "T-m6 sizes: an unset at or floor costs one byte" {
    const State = native.testing.state;
    try std.testing.expectEqual(1, try s6bEncoded(?State.CutAt, null));
    try std.testing.expectEqual(1, try s6bEncoded(?u64, null));
    const cut: State.CutRecord = .{ .premises = @splat(1) };
    const base = try s6bEncoded(State.CutRecord, cut);
    try std.testing.expectEqual(206, base);
    var stamped = cut;
    stamped.at = .{ .capsule = .{ .digest = @splat(2), .bytes = 3 }, .revision = 4 };
    try std.testing.expectEqual(base + 57, try s6bEncoded(State.CutRecord, stamped));
    stamped.at = .{ .revision = 4 };
    try std.testing.expectEqual(base + 17, try s6bEncoded(State.CutRecord, stamped));
    const root: State.RootOperation = .{
        .id = @splat(5),
        .task = @splat(6),
        .execution_revision = 0,
        .pending = null,
    };
    var floored = root;
    floored.floor = 7;
    const Root = State.RootOperation;
    try std.testing.expectEqual(try s6bEncoded(Root, root) + 8, try s6bEncoded(Root, floored));
}

test "root cut refusal: copyRecord RegistryFull at a suspend keeps the slot and retries" {
    try s6bParkedRefusal(.copy, error.RegistryFull, 1);
}

pub const S6cExpect = enum { transient, deterministic, absorbed };

pub const S6cFault = struct { err: kosmos.Error, drops: bool, expect: S6cExpect };

pub const s6c_faults = [_]S6cFault{
    .{ .err = error.InvalidInput, .drops = false, .expect = .deterministic },
    .{ .err = error.Capacity, .drops = true, .expect = .deterministic },
    .{ .err = error.OutOfMemory, .drops = true, .expect = .transient },
    .{ .err = error.Busy, .drops = false, .expect = .transient },
    .{ .err = error.RegistryFull, .drops = false, .expect = .transient },
};

pub const S6cCell = struct {
    site: evaluator.RefusalSite,
    fault: S6cFault,
    armed: bool = true,

    pub fn fires(self: S6cCell) u32 {
        return switch (self.site) {
            .adopt, .copy => 1,
            else => if (self.fault.drops and self.armed) 2 else 1,
        };
    }
    pub fn expect(self: S6cCell) S6cExpect {
        if (self.site == .copy and self.fault.drops) return .absorbed;
        return self.fault.expect;
    }
    pub fn injection(self: S6cCell) @TypeOf(evaluator.kosmos_refusals) {
        return .{ .err = self.fault.err, .site = self.site, .times = self.fires() };
    }
    pub fn report(self: S6cCell, subject: []const u8, err: anyerror) void {
        std.debug.print("L6 cell {s} {s} {s} x{d}: {s}\n", .{
            subject,
            @tagName(self.site),
            @errorName(self.fault.err),
            self.fires(),
            @errorName(err),
        });
        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
    }
};

pub fn s6cExpectRecord(record: anytype, cell: S6cCell) !void {
    switch (cell.expect()) {
        .absorbed => if (record) |held| try std.testing.expectEqual(null, held.class),
        .transient, .deterministic => |class| {
            const held = record orelse return error.MissingRefusalRecord;
            try std.testing.expectEqualStrings(@tagName(class), @tagName(held.class.?));
            const name = try held.@"error".text();
            try std.testing.expectEqualStrings(@errorName(cell.fault.err), name);
        },
    }
}

const s6c_root_sites = [_]evaluator.RefusalSite{
    .adopt, .pump, .publish, .retain, .copy, .runtime,
};

fn s6cRootReach(fixture: *ControllerMicroprogressFixture, id: [16]u8, cell: S6cCell) !void {
    const frame = fixture.frame;
    switch (cell.site) {
        .retain, .copy, .runtime => {
            try resumeParked(&fixture.service, frame, id);
            try std.testing.expectEqual(.progressed, try fixture.service.pump(frame));
            try std.testing.expect(fixture.service.residents.active.?.root_control != null);
            evaluator.kosmos_refusals = cell.injection();
            try fixture.service.park(frame);
        },
        .adopt, .pump, .publish, .advance => {
            evaluator.kosmos_refusals = cell.injection();
            try resumeParked(&fixture.service, frame, id);
            for (0..4096) |_| {
                if (evaluator.kosmos_refusals.fired == cell.fires()) break;
                _ = try fixture.service.pump(frame);
            } else return error.FaultNotReached;
        },
        .snapshot, .observe, .capsule, .take, .executing_pair => return error.FaultNotReached,
    }
}

fn s6cResume(fixture: *ControllerMicroprogressFixture, id: [16]u8, operation: []const u8) !void {
    var parked = try fixture.service.task(fixture.frame, id);
    defer parked.deinit();
    if (parked.value.schedule != .parked) return;
    _ = try fixture.service.resumeTask(fixture.frame, operation, id, parked.value.revision);
}

fn s6cRootServes(fixture: *ControllerMicroprogressFixture, id: [16]u8, cell: S6cCell) !void {
    clearInjections();
    if (cell.expect() != .deterministic) try s6cResume(fixture, id, "s6c-served");
    const settled = try settleRefusal(fixture, id);
    if (cell.expect() == .deterministic) {
        try std.testing.expectEqual(.publication_refused, settled.blocker.?);
        return;
    }
    try std.testing.expectEqual(null, settled.blocker);
    try std.testing.expect(settled.execution_revision != 0);
}

fn s6cL6Root(cell: S6cCell) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    try s6cRootReach(&fixture, id, cell);
    try std.testing.expectEqual(cell.fires(), evaluator.kosmos_refusals.fired);
    try std.testing.expect(!fixture.namespace.store.fenced);
    try s6cExpectRecord(try s6bRootCut(&fixture, id), cell);
    try s6cRootServes(&fixture, id, cell);
}

pub fn expectFirstRefusal(scheduling: anytype, cell: S6cCell) !void {
    const record = scheduling.cut_refusal;
    try std.testing.expectEqualStrings(@errorName(cell.fault.err), try record.@"error".text());
    try std.testing.expectEqualStrings(@tagName(cell.expect()), @tagName(record.class.?));
    try std.testing.expect((try record.reason.text()).len != 0);
    try std.testing.expectEqual(1, record.refusals);
    try std.testing.expect(scheduling.cut_cancel_refused);
}

test "a first task submit refusal requests changed premises on the wire" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const a = fixture.frame;
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service };
    var connection: native.testing.Connection(FairTypes) = .{
        .application = &fixture.application,
        .artifact_identity = fixture.application.image_identity,
        .instance = "first-turn",
        .client = &client,
        .initialized = true,
    };
    const json = native.json;
    var input = json.object();
    try json.put(a, &input, "schema_id", json.string(FairTypes.input_schema_id));
    try json.put(a, &input, "value", try json.number(a, 10));
    var params = json.object();
    try json.put(a, &params, "client_operation_id", json.string("first-turn-refusal"));
    try json.put(a, &params, "application_id", json.string(FairTypes.application_id));
    try json.put(a, &params, "profile_id", json.string(fixture.service.profile.id));
    try json.put(a, &params, "input", input);
    evaluator.kosmos_refusals = .{ .site = .publish, .err = error.InvalidInput, .times = 1 };
    const result = try connection.call(a, .{
        .id = .{ .integer = 1 },
        .method = .@"task.submit",
        .params = params,
    });
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const failure = json.get(result, "error") orelse return error.MissingFailure;
    const code = json.get(failure, "code") orelse return error.MissingCode;
    try std.testing.expectEqualStrings("-32012", code.number_string);
    const details = json.get(failure, "data") orelse return error.MissingDetails;
    const kind = try json.text(json.get(details, "kind").?);
    try std.testing.expectEqualStrings("PublicationRefused", kind);
    const recovery = try json.text(json.get(details, "recovery").?);
    try std.testing.expectEqualStrings("change_premises", recovery);
}

fn s6cL6FirstTurn(cell: S6cCell) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const owner = fixture.service.certifier.?;
    const before = (try owner.statistics(fixture.frame)).refusals;
    evaluator.kosmos_refusals = cell.injection();
    const refused = fixture.service.submit(fixture.frame, "s6c-first-turn", 10);
    try std.testing.expectError(error.PublicationRefused, refused);
    try expectFirstRefusal(&fixture.service.scheduling, cell);
    try std.testing.expectEqual(cell.fires(), evaluator.kosmos_refusals.fired);
    const settled = (try owner.statistics(fixture.frame)).refusals - before;
    try std.testing.expectEqual(@intFromBool(cell.expect() == .deterministic), settled);
    try std.testing.expect(!fixture.namespace.store.fenced);
    try std.testing.expectEqual(null, fixture.service.residents.active);
    clearInjections();
    fixture.submitted = try fixture.service.submit(fixture.frame, "s6c-after-first-turn", 10);
    try pumpIdle(&fixture);
    try expectOutcome(&fixture, fixture.submitted.receipt.task, .completed);
}

fn s6cServeTicks(session: anytype, fixture: *ControllerMicroprogressFixture, fires: u32) !void {
    for (0..4096) |_| {
        if (evaluator.kosmos_refusals.fired == fires) return;
        var frame = std.heap.ArenaAllocator.init(fixture.a);
        defer frame.deinit();
        _ = try session.tick(frame.allocator());
    }
    return error.FaultNotReached;
}

fn s6cL6Serve(cell: S6cCell) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer session.deinit() catch |err| std.debug.panic("s6c session: {s}", .{@errorName(err)});
    evaluator.kosmos_refusals = cell.injection();
    try resumeParked(&fixture.service, fixture.frame, id);
    try s6cServeTicks(&session, &fixture, cell.fires());
    try std.testing.expect(!fixture.namespace.store.fenced);
    try s6cExpectRecord(try s6bRootCut(&fixture, id), cell);
    clearInjections();
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service };
    var params = native.json.object();
    const hex = try fixture.frame.dupe(u8, &std.fmt.bytesToHex(id, .lower));
    try native.json.put(fixture.frame, &params, "task_id", native.json.string(hex));
    const status = try client.call(fixture.frame, .@"task.status", params);
    const shown = native.json.get(status, "refusal");
    if (cell.expect() == .deterministic) {
        const name = native.json.get(shown orelse return error.MissingRefusal, "error").?.string;
        try std.testing.expectEqualStrings(@errorName(cell.fault.err), name);
    } else try std.testing.expect(shown == null);
    fixture.submitted = try fixture.service.submit(fixture.frame, "s6c-served", 10);
    for (0..4096) |_| {
        var frame = std.heap.ArenaAllocator.init(fixture.a);
        defer frame.deinit();
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        if (try session.tick(frame.allocator()) == .idle) break;
    } else return error.SessionDidNotSettle;
    try expectOutcome(&fixture, fixture.submitted.receipt.task, .completed);
}

fn s6cRootCutOf(
    namespace: *native.Namespace,
    frame: std.mem.Allocator,
    id: [16]u8,
) !?native.testing.state.CutRecord {
    const identity = native.testing.state.controllerExecutionIdentity(id);
    const bytes = (try namespace.store.recordBytes(frame, "root_operation", identity, id)) orelse
        return null;
    const RootOperation = native.testing.state.RootOperation;
    return (try protean.contracts.decodeOwned(RootOperation, frame, bytes)).value.cut;
}

fn s6cL6Rehome(cell: S6cCell) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    try fairRealizationOwner(&fixture, .direct);
    const witness = fixture.launch.witness();
    witness.require(false);
    const frame = fixture.frame;
    const id = try directYielder(&fixture, "s6c-rehome");
    try witness.convertUndeclared(fixture.service.residents.active.?.driver.root);
    evaluator.kosmos_refusals = cell.injection();
    _ = try fixture.service.pump(frame);
    try std.testing.expectEqual(cell.fires(), evaluator.kosmos_refusals.fired);
    try std.testing.expect(!fixture.namespace.store.fenced);
    try s6cExpectRecord(try s6cRootCutOf(&fixture.namespace, frame, id), cell);
    clearInjections();
    const refused = (try fixture.service.task(frame, id)).value;
    if (cell.expect() == .deterministic) {
        try std.testing.expectEqual(.publication_refused, refused.blocker.?);
        return;
    }
    try std.testing.expectEqual(null, refused.blocker);
    for (0..64) |_| {
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        _ = try fixture.service.pump(frame);
        const active = fixture.service.residents.active orelse continue;
        if (!contracts.eql(active.task, id)) continue;
        if (try witness.rootRealization(active.driver.root) == .direct) break;
    } else return error.RootNotReturnedHome;
    try std.testing.expectEqual(null, (try fixture.service.task(frame, id)).value.blocker);
}

test "root cut refusal: L6 no refusal escapes the pump: root, first-turn and serve cells" {
    var failed: u32 = 0;
    for (s6c_faults) |fault| {
        for (s6c_root_sites) |site| {
            const cell: S6cCell = .{ .site = site, .fault = fault };
            s6cL6Root(cell) catch |err| {
                cell.report("root", err);
                failed += 1;
            };
        }
        const first: S6cCell = .{ .site = .publish, .fault = fault };
        s6cL6FirstTurn(first) catch |err| {
            first.report("first-turn", err);
            failed += 1;
        };
        const served: S6cCell = .{ .site = .pump, .fault = fault };
        s6cL6Serve(served) catch |err| {
            served.report("serve", err);
            failed += 1;
        };
        const rehome: S6cCell = .{ .site = .snapshot, .fault = fault, .armed = false };
        s6cL6Rehome(rehome) catch |err| {
            rehome.report("root-rehome", err);
            failed += 1;
        };
    }
    try std.testing.expectEqual(0, failed);
}

const workspace_test_support = @import("workspace_test_support.zig");

pub const S6cClass = enum {
    kosmos_transient,
    kosmos_deterministic,
    owner_certified,
    owner_uncertified,
};
pub const S6cFailure = enum { record, teardown, none };
pub const S6cKey = enum { slot, fresh, adaptive };

pub const S6cFenceCell = struct {
    class: S6cClass,
    failure: S6cFailure,
    cancelling: bool = false,
    key: S6cKey = .slot,

    pub fn settles(self: S6cFenceCell) bool {
        return self.class == .kosmos_deterministic or self.class == .owner_certified;
    }
    pub fn fenced(self: S6cFenceCell) bool {
        return switch (self.failure) {
            .teardown => true,
            .record => self.settles(),
            .none => false,
        };
    }
    pub fn inject(self: S6cFenceCell) void {
        switch (self.class) {
            .kosmos_transient => evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1 },
            .kosmos_deterministic => evaluator.kosmos_refusals = .{
                .err = error.InvalidInput,
                .times = 1,
            },
            .owner_certified, .owner_uncertified => evaluator.refusals = .{
                .cause = .producer,
                .times = 1,
            },
        }
        switch (self.failure) {
            .record => s6c_step_b.armed = true,
            .teardown => evaluator.teardown_faults = .{ .times = 1 },
            .none => {},
        }
    }
    pub fn faulted() u32 {
        return s6c_step_b.fired + evaluator.teardown_faults.fired;
    }
    pub fn named(self: S6cFenceCell) bool {
        return self.key == .adaptive and self.class == .kosmos_transient and
            self.failure == .record and !self.cancelling;
    }
    pub fn report(self: S6cFenceCell, subject: []const u8, err: anyerror) void {
        std.debug.print("L9 cell {s}{s} {s} {s} cancelling={} key={s}: {s}\n", .{
            if (self.named()) "T-N1 " else "",
            subject,
            @tagName(self.class),
            @tagName(self.failure),
            self.cancelling,
            @tagName(self.key),
            @errorName(err),
        });
        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
    }
};

pub var s6c_step_b: struct {
    armed: bool = false,
    first_turn: bool = false,
    fired: u32 = 0,
    seen: u32 = 0,
    namespace: ?*native.Namespace = null,
    key: ?native.certification.Key = null,
    mapped: bool = false,
    arrived: bool = false,
} = .{};

const s6c_step_b_transitions = [_][]const u8{
    "task.blocked",
    "controller.reopen-limit",
    "controller.residual-held",
    "controller.turn-abandoned",
    "controller.cut-refused",
    "workspace.publish",
};

fn s6cStepB(transition: []const u8) bool {
    if (s6c_step_b.first_turn) return std.mem.eql(u8, transition, "certification.refusal");
    for (s6c_step_b_transitions) |name| if (std.mem.eql(u8, name, transition)) return true;
    return false;
}

pub fn s6cFailStepB(_: *@FieldType(native.Namespace, "store"), transition: []const u8) !void {
    const held = &s6c_step_b;
    if (held.seen != 0 or injectedFired() == 0 or !s6cStepB(transition)) return;
    held.seen += 1;
    if (held.namespace) |namespace| if (held.key) |key| {
        held.mapped = namespace.custody.contains(key);
        for (namespace.refusals.entries.items) |pending| {
            held.arrived = held.arrived or contracts.eql(pending.key, key);
        }
    };
    if (!held.armed) return;
    held.fired += 1;
    return error.InjectedFault;
}

pub fn s6cClearFence() void {
    clearInjections();
    s6c_step_b = .{};
    evaluator.teardown_faults = .{};
}

fn s6cFenceSubject(fixture: *ControllerMicroprogressFixture, cell: S6cFenceCell) ![16]u8 {
    const frame = fixture.frame;
    const id = switch (cell.key) {
        .slot => try legacyPark(fixture),
        .fresh, .adaptive => fresh: {
            fixture.submitted = try fixture.service.submit(frame, "s6c-fresh", 10);
            break :fresh fixture.submitted.receipt.task;
        },
    };
    if (cell.cancelling) _ = try fixture.service.requestCancel(frame, "s6c-cancelling", id, "stop");
    if (cell.key == .slot) try resumeParked(&fixture.service, frame, id);
    return id;
}

fn s6cServed(fixture: *ControllerMicroprogressFixture, id: [16]u8) !void {
    try s6cResume(fixture, id, "s6c-after-fence");
    const before = (try fixture.service.task(fixture.frame, id)).value;
    for (0..4096) |_| {
        for (fixture.service.runnable.items(.until)) |*until| until.* = 0;
        _ = try fixture.service.pump(fixture.frame);
        const current = (try fixture.service.task(fixture.frame, id)).value;
        if (current.terminal() or current.blocker != null) return;
        if (current.execution_revision != before.execution_revision) return;
    }
    return error.TurnNotServed;
}

fn s6cFenceOwner(fixture: *ControllerMicroprogressFixture, class: S6cClass) !void {
    if (class != .owner_uncertified) return legacyOwner(fixture);
    try fixture.initImageWithLength(law_image_length);
    try fixture.initApplication();
    try fixture.initPaths();
    fixture.launch.selection = .direct;
    try fixture.initOwner();
    try std.testing.expectEqual(.direct, fixture.launch.witness().realization());
}

fn s6cL9Root(cell: S6cFenceCell) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer s6cClearFence();
    try s6cFenceOwner(&fixture, cell.class);
    const id = try s6cFenceSubject(&fixture, cell);
    const store = &fixture.namespace.store;
    store.observe_transition = s6cFailStepB;
    defer store.observe_transition = null;
    cell.inject();
    for (0..4096) |_| {
        _ = fixture.service.pump(fixture.frame) catch break;
        if (S6cFenceCell.faulted() != 0) return error.FaultSwallowed;
    } else return error.FaultNotReached;
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expectEqual(1, S6cFenceCell.faulted());
    try std.testing.expectEqual(cell.fenced(), store.fenced);
    const reaper = fixture.service.roots.reaper();
    if (cell.failure == .teardown) {
        try std.testing.expect(!reaper.empty());
        try reaper.drain();
    }
    if (store.fenced) return;
    try fixture.namespace.barrier();
    try std.testing.expectEqual(0, fixture.namespace.refusals.count);
    try workspace_test_support.expectKeyLinearity(&fixture.service, fixture.frame);
    s6cClearFence();
    try s6cServed(&fixture, id);
}

fn s6cL9Admission(cell: S6cFenceCell) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer s6cClearFence();
    try s6cFenceOwner(&fixture, cell.class);
    const store = &fixture.namespace.store;
    store.observe_transition = s6cFailStepB;
    defer store.observe_transition = null;
    cell.inject();
    s6c_step_b.first_turn = true;
    if (fixture.service.submit(fixture.frame, "s6c-admission", 10)) |_| {
        return error.AdmissionAccepted;
    } else |_| {}
    try std.testing.expectEqual(1, injectedFired());
    try std.testing.expectEqual(1, S6cFenceCell.faulted());
    try std.testing.expectEqual(cell.fenced(), store.fenced);
    const reaper = fixture.service.roots.reaper();
    if (cell.failure == .teardown) try reaper.drain();
    try std.testing.expect(reaper.empty());
}

test "root cut refusal: L9 the fence matrix: root and admission cells" {
    var failed: u32 = 0;
    for (std.enums.values(S6cClass)) |class| for ([_]S6cFailure{ .record, .teardown }) |failure| {
        for ([_]bool{ false, true }) |cancelling| for ([_]S6cKey{ .slot, .fresh }) |key| {
            if (class == .owner_uncertified and key == .slot) continue;
            const cell: S6cFenceCell = .{
                .class = class,
                .failure = failure,
                .cancelling = cancelling,
                .key = key,
            };
            s6cL9Root(cell) catch |err| {
                cell.report("root", err);
                failed += 1;
            };
        };
        const first: S6cFenceCell = .{ .class = class, .failure = failure };
        if (failure == .record and !first.settles()) continue;
        s6cL9Admission(first) catch |err| {
            first.report("admission", err);
            failed += 1;
        };
    };
    try std.testing.expectEqual(0, failed);
}

const S6cDrop = enum {
    continuing,
    slot_key,
    slot_report,
    fresh,
    capacity,
    restart,
    pair_change,
    pair_change_refusal,
    unpaired_refusal,
    fenced_paired_publish,
    fenced_paired_refusal,
    fenced_paired_transient,
};

const S6cOmitted = struct {
    rows: usize = 0,
    bytes: u64 = 0,
    outcome: ?native.certification.Outcome = null,
    key: ?native.certification.Key = null,
    pair: ?native.certification.Pair = null,
};

fn s6cOmitted(fixture: *ControllerMicroprogressFixture, id: [16]u8) !S6cOmitted {
    return rootOmissions(&fixture.namespace, fixture.frame, id);
}

fn rootOmissions(namespace: *native.Namespace, frame: std.mem.Allocator, id: [16]u8) !S6cOmitted {
    var found: S6cOmitted = .{};
    const kind = @backingInt(native.certification.Kind.overflow);
    for (try namespace.store.certifications(frame, kind)) |raw| {
        const row = std.mem.bytesToValue(native.certification.Overflow, raw);
        if (!contracts.eql(row.task, id)) continue;
        try std.testing.expect(row.bytes > 0);
        found.rows += 1;
        found.bytes = row.bytes;
        found.outcome = row.outcome;
        found.key = row.key;
        found.pair = row.pair.toPair();
    }
    return found;
}

const S6cDropped = struct {
    id: [16]u8,
    bytes: ?u64 = null,
    key: ?native.certification.Key = null,
    pair: ?native.certification.Pair = null,
};

fn s6cParkDrop(fixture: *ControllerMicroprogressFixture) !native.testing.state.RootOperation {
    try legacyOwner(fixture);
    fixture.submitted = try fixture.service.submit(fixture.frame, "legacy-operation", 10);
    const id = fixture.submitted.receipt.task;
    try handRoot(fixture, id);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 1, .site = .pump };
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    try fixture.service.park(fixture.frame);
    clearInjections();
    return rootRow(&fixture.namespace, fixture.frame, id);
}

fn s6cSaveDrop(
    fixture: *ControllerMicroprogressFixture,
    row: native.testing.state.RootOperation,
) !void {
    const store = &fixture.namespace.store;
    try store.begin();
    defer store.rollback();
    const RootOperation = native.testing.state.RootOperation;
    try store.putTurnRecord(RootOperation, "root_operation", row.id, row.task, row);
    try fixture.namespace.commit("test.s6c-pair-change");
}

fn s6cCarried(
    fixture: *ControllerMicroprogressFixture,
    case: S6cDrop,
    home: evaluator.Realization,
) !S6cDropped {
    var row = try s6cParkDrop(fixture);
    const id = row.task;
    const carried = row.pending.?.omission.?;
    const fenced = case == .fenced_paired_publish or
        case == .fenced_paired_refusal or case == .fenced_paired_transient;
    const changed = case == .pair_change or case == .pair_change_refusal or fenced;
    if (changed) {
        if (fenced) {
            row.pending.?.omission.?.pair.compiler = @splat(0x5c);
        } else {
            row.pending.?.omission.?.pair.code = @splat(0x5c);
        }
        try s6cSaveDrop(fixture, row);
        if (fenced) try fencePair(fixture, row.pending.?.omission.?.pair);
    }
    if (home != .core) try reopenOnHome(fixture, home);
    if (case == .restart) try restartOwner(fixture);
    if (case == .unpaired_refusal) {
        const support = @import("workspace_test_support.zig");
        const prepared = fixture.service.roots.source().prepared;
        try support.requireUnpairedReference(&fixture.service, prepared);
    }
    if (case != .restart and case != .fenced_paired_publish) evaluator.kosmos_refusals = .{
        .err = if (case == .pair_change_refusal or case == .unpaired_refusal or
            case == .fenced_paired_refusal)
            error.Capacity
        else
            error.Busy,
        .times = 1,
    };
    try resumeParked(&fixture.service, fixture.frame, id);
    return .{
        .id = id,
        .key = carried.dropped.?.key,
        .bytes = carried.dropped.?.bytes,
        .pair = if (fenced)
            carried.pair
        else if (changed)
            row.pending.?.omission.?.pair
        else
            null,
    };
}

fn s6cCheckFencedRefusal(
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
    expected_pair: native.certification.Pair,
) !void {
    const row = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqual(null, row.pending);
    try std.testing.expect(row.floor != null);
    const cut_pair = row.cut.?.pair orelse return error.MissingCutPair;
    try std.testing.expect(contracts.eql(cut_pair.artifact, expected_pair.artifact));
    try std.testing.expect(contracts.eql(cut_pair.compiler, expected_pair.compiler));
    try std.testing.expect(contracts.eql(cut_pair.code, expected_pair.code));
    try fixture.service.validateWorkspace(fixture.frame, id);
}

fn s6cCheckUnpairedRefusal(
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
    dropped: S6cDropped,
    omitted: S6cOmitted,
) !void {
    const row = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqual(null, row.cut.?.pair);
    try std.testing.expectEqual(0, omitted.rows);
    const pending = row.pending orelse return error.MissingPendingTurn;
    const saved = pending.omission orelse return error.MissingOmission;
    try std.testing.expect(contracts.eql(dropped.key.?, saved.dropped.?.key));
    try std.testing.expectEqual(dropped.bytes.?, saved.dropped.?.bytes);
    try fixture.service.validateWorkspace(fixture.frame, id);
}

fn s6cDropCase(case: S6cDrop, home: evaluator.Realization) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const dropped: S6cDropped = switch (case) {
        .continuing => .{ .id = try refusedOwner(&fixture, .{ .kosmos = error.OutOfMemory }, 1) },
        .slot_key => .{ .id = try refusedOwner(&fixture, .{ .kosmos = error.OutOfMemory }, 2) },
        .capacity => .{ .id = try refusedOwner(&fixture, .{ .kosmos = error.Capacity }, 2) },
        .fresh => fresh: {
            try legacyOwner(&fixture);
            fixture.submitted = try fixture.service.submit(fixture.frame, "s6c-fresh-drop", 10);
            evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 2 };
            break :fresh .{ .id = fixture.submitted.receipt.task };
        },
        .slot_report,
        .restart,
        .pair_change,
        .pair_change_refusal,
        .unpaired_refusal,
        .fenced_paired_publish,
        .fenced_paired_refusal,
        .fenced_paired_transient,
        => try s6cCarried(&fixture, case, home),
    };
    const id = dropped.id;
    const held: ?HeldAttempt = switch (case) {
        .continuing, .slot_key, .capacity => try heldAttempt(&fixture, id),
        else => null,
    };
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expect(!fixture.namespace.store.fenced);
    const omitted = try s6cOmitted(&fixture, id);
    switch (case) {
        .slot_key, .fresh => try std.testing.expectEqual(0, omitted.rows),
        .unpaired_refusal => {
            try std.testing.expectEqual(.publication_refused, settled.blocker.?);
            try s6cCheckUnpairedRefusal(&fixture, id, dropped, omitted);
        },
        .capacity, .pair_change_refusal, .fenced_paired_refusal => {
            try std.testing.expectEqual(.publication_refused, settled.blocker.?);
            try std.testing.expectEqual(1, omitted.rows);
            try std.testing.expectEqual(.refusal, omitted.outcome.?);
            const key = dropped.key orelse held.?.key;
            try std.testing.expect(contracts.eql(key, omitted.key.?));
            if (case == .fenced_paired_refusal)
                try s6cCheckFencedRefusal(&fixture, id, dropped.pair.?);
        },
        .continuing,
        .slot_report,
        .restart,
        .pair_change,
        .fenced_paired_publish,
        .fenced_paired_transient,
        => {
            try std.testing.expectEqual(1, settled.execution_revision);
            try std.testing.expectEqual(1, omitted.rows);
            try std.testing.expectEqual(.publication, omitted.outcome.?);
            const key = dropped.key orelse held.?.key;
            try std.testing.expect(contracts.eql(key, omitted.key.?));
            if (case == .fenced_paired_publish or case == .fenced_paired_transient)
                try fixture.service.validateWorkspace(fixture.frame, id);
        },
    }
    if (dropped.pair) |pair| try std.testing.expect(contracts.eql(pair, omitted.pair.?));
    if (dropped.bytes) |bytes| if (omitted.rows != 0)
        try std.testing.expectEqual(bytes, omitted.bytes);
}

const SavedDrop = enum { foreign, unpaired };

fn s6cSavedDrop(
    fixture: *ControllerMicroprogressFixture,
    saved: SavedDrop,
) !native.testing.state.RootOperation {
    var row = try s6cParkDrop(fixture);
    const omission = &row.pending.?.omission.?;
    switch (saved) {
        .foreign => omission.pair.compiler = @splat(0x5c),
        .unpaired => omission.reason = .unpaired_drop,
    }
    try s6cSaveDrop(fixture, row);
    return row;
}

fn s6cGateRestart(home: evaluator.Realization, discard: bool) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const row = try s6cSavedDrop(&fixture, .foreign);
    const id = row.task;
    const frame = fixture.frame;
    const service = &fixture.service;
    const omission = &row.pending.?.omission.?;
    const dropped = omission.dropped.?;
    if (home != .core) try reopenOnHome(&fixture, home);
    try resumeParked(service, frame, id);
    var walk: S6bWalk = try .of(&fixture, id);
    const pending = walk.row.pending.?;
    const revision = (try walk.record(pending.capsule)).outer_revision;
    try s6cFencePublication(&fixture, id, omission.pair);
    try std.testing.expect(try S6bWalk.Refusals.fencedOperation(service, pending));
    const kept = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expectEqualDeep(walk.row, kept);
    const active = service.residents.active orelse return error.MissingRoot;
    const driver = evaluator.rootDriver(active.driver.root);
    const carried = driver.omission() orelse return error.MissingOmission;
    try std.testing.expectEqualDeep(dropped, carried.dropped.?);
    const selected = (try driver.description()).pair orelse return error.MissingPair;
    try std.testing.expect(!contracts.eql(selected, omission.pair));
    try std.testing.expect(try active.driver.root.outerRevision() > revision);
    try std.testing.expectEqual(pending.guest_quantum, active.root_quantum);
    const control = try fixture.namespace.store.object(frame, pending.control, null);
    try std.testing.expectEqualSlices(u8, control, active.root_control.?);
    try std.testing.expectEqual(0, (try s6cOmitted(&fixture, id)).rows);
    if (discard) {
        const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
        try Lifecycle.endActive(service, .discard);
        try restartOwner(&fixture);
        const recovered = try rootRow(&fixture.namespace, frame, id);
        try std.testing.expectEqualDeep(kept, recovered);
        const current = (try service.task(frame, id)).value;
        _ = try service.resumeTask(frame, "gate-restart", id, current.revision);
        const resumed = try rootRow(&fixture.namespace, frame, id);
        try std.testing.expectEqualDeep(kept.pending, resumed.pending);
    }
    try s6cResolveRestart(&fixture, id, dropped);
}

fn s6cFencePublication(
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
    pair: native.certification.Pair,
) !void {
    const service = &fixture.service;
    try std.testing.expect(!try service.certifier.?.fenced(pair));
    publish_fence = .{ .fixture = fixture, .id = id, .pair = pair };
    defer publish_fence = null;
    service.root_drive_probe = fenceOnPublish;
    defer service.root_drive_probe = null;
    for (0..4096) |_| {
        try std.testing.expectEqual(.progressed, try service.pump(fixture.frame));
        if (publish_fence == null) break;
    } else return error.MissingPublication;
    try std.testing.expect(try service.certifier.?.fenced(pair));
}

fn s6cUnpairedGate() !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const row = try s6cSavedDrop(&fixture, .unpaired);
    const id = row.task;
    const frame = fixture.frame;
    const service = &fixture.service;
    try std.testing.expectEqual(null, S6bWalk.turns.pendingPair(row.pending));
    const owner = service.certifier.?;
    const Cert = native.kosmos.Diagnostics.Certification;
    const prepared = service.roots.source().prepared;
    const planned = try Cert.planned(owner.host, prepared) orelse return error.PairNotPlanned;
    try resumeParked(service, frame, id);
    const before = try owner.statistics(frame);
    try s6cFencePublication(&fixture, id, planned);
    const after = try owner.statistics(frame);
    try std.testing.expectEqual(before.base_publications + 1, after.base_publications);
    try std.testing.expectEqual(before.publications, after.publications);
    try std.testing.expectEqual(1, (try service.task(frame, id)).value.execution_revision);
    try std.testing.expectEqual(null, (try rootRow(&fixture.namespace, frame, id)).pending);
    try std.testing.expectEqual(0, (try s6cOmitted(&fixture, id)).rows);
    try service.validateWorkspace(frame, id);
}

fn s6cResolveRestart(
    fixture: *ControllerMicroprogressFixture,
    id: [16]u8,
    dropped: evaluator.Dropped,
) !void {
    const owner = fixture.service.certifier.?;
    const frame = fixture.frame;
    const before = try owner.statistics(frame);
    const settled = try settleRefusal(fixture, id);
    try std.testing.expectEqual(1, settled.execution_revision);
    try std.testing.expectEqual(null, (try rootRow(&fixture.namespace, frame, id)).pending);
    const after = try owner.statistics(frame);
    const reported = try s6cOmitted(fixture, id);
    if (after.base_publications > before.base_publications) {
        try std.testing.expectEqual(before.base_publications + 1, after.base_publications);
        try std.testing.expectEqual(0, reported.rows);
    } else {
        try std.testing.expectEqual(before.publications + 1, after.publications);
        try std.testing.expectEqual(1, reported.rows);
        try std.testing.expectEqual(.publication, reported.outcome.?);
        try std.testing.expectEqualDeep(dropped.key, reported.key.?);
        try std.testing.expectEqual(dropped.bytes, reported.bytes);
    }
    try fixture.service.validateWorkspace(frame, id);
}

test "root cut refusal: L3 a gate restart carries foreign and unpaired drops" {
    try s6cGateRestart(.core, false);
    try s6cGateRestart(.direct, true);
    try s6cUnpairedGate();
}

test "root cut refusal: L3 a restart snapshot failure leaves the dropped turn retryable" {
    for ([_]evaluator.Realization{ .direct, .lockstep }) |home|
        try s6cRetrySnapshot(home, error.OutOfMemory);
}

fn s6cRetrySnapshot(home: evaluator.Realization, failure: kosmos.Error) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const saved = try s6cCarried(&fixture, .fenced_paired_publish, home);
    const before = try rootRow(&fixture.namespace, fixture.frame, saved.id);
    evaluator.kosmos_refusals = .{ .err = failure, .times = 1, .site = .snapshot };
    try std.testing.expectError(failure, fixture.service.pump(fixture.frame));
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    clearInjections();
    try std.testing.expect(!fixture.namespace.store.fenced);
    const retained = try rootRow(&fixture.namespace, fixture.frame, saved.id);
    try std.testing.expectEqualDeep(before.pending, retained.pending);
    try std.testing.expectEqual(0, (try s6cOmitted(&fixture, saved.id)).rows);
    const settled = try settleRefusal(&fixture, saved.id);
    try std.testing.expectEqual(1, settled.execution_revision);
    const report = try s6cOmitted(&fixture, saved.id);
    try std.testing.expectEqual(1, report.rows);
    try std.testing.expectEqual(.publication, report.outcome.?);
    try std.testing.expectEqualDeep(saved.key, report.key);
    try std.testing.expectEqualDeep(saved.pair, report.pair);
    try std.testing.expectEqual(saved.bytes, report.bytes);
    try fixture.service.validateWorkspace(fixture.frame, saved.id);
}

fn suspendUnpairedDrop() !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const saved = try s6cCarried(&fixture, .unpaired_refusal, .core);
    clearInjections();
    fixture.service.roots.pace(1);
    try s6bBeginSlices(&fixture, saved.id);
    try std.testing.expectEqual(.progressed, try fixture.service.pump(fixture.frame));
    const active = fixture.service.residents.active orelse return error.MissingRoot;
    try std.testing.expect(active.advanced and active.root_control != null);
    try fixture.service.park(fixture.frame);
    const row = try rootRow(&fixture.namespace, fixture.frame, saved.id);
    const pending = row.pending orelse return error.MissingPendingTurn;
    const report = pending.omission orelse return error.MissingOmission;
    const dropped = report.dropped orelse return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(saved.key.?, dropped.key);
    try std.testing.expectEqual(saved.bytes.?, dropped.bytes);
    try std.testing.expectEqual(0, (try s6cOmitted(&fixture, saved.id)).rows);
    try fixture.service.validateWorkspace(fixture.frame, saved.id);
}

test "root cut refusal: L3 an unpaired publication has no dropped pair ordinal" {
    try suspendUnpairedDrop();
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const saved = try s6cCarried(&fixture, .unpaired_refusal, .core);
    try std.testing.expectEqual(0, evaluator.kosmos_refusals.fired);
    clearInjections();
    const settled = try settleRefusal(&fixture, saved.id);
    try std.testing.expectEqual(1, settled.execution_revision);
    try std.testing.expectEqual(0, (try s6cOmitted(&fixture, saved.id)).rows);
    try fixture.service.validateWorkspace(fixture.frame, saved.id);
}

test "root cut refusal: L3 a dropped report survives fenced recovery away from the core" {
    for ([_]evaluator.Realization{ .direct, .lockstep }) |home| {
        try s6cDropCase(.fenced_paired_publish, home);
        try s6cDropCase(.fenced_paired_refusal, home);
        try s6cDropCase(.fenced_paired_transient, home);
        try s6cDropCase(.slot_report, home);
    }
}

fn s6cRefusalSettlement(
    saved: SavedDrop,
    planned: bool,
    restart: bool,
    cause: evaluator.Cut,
) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const row = try s6cSavedDrop(&fixture, saved);
    const id = row.task;
    const omission = row.pending.?.omission.?;
    const dropped = omission.dropped.?;
    if (restart) try restartOwner(&fixture);
    const service = &fixture.service;
    if (!planned) {
        const support = @import("workspace_test_support.zig");
        try support.requireUnpairedReference(service, service.roots.source().prepared);
    }
    try resumeParked(service, fixture.frame, id);
    const resumed = try rootRow(&fixture.namespace, fixture.frame, id);
    try std.testing.expectEqualDeep(S6bWalk.turns.pendingPair(row.pending), resumed.cut.?.pair);
    evaluator.refusals = .{ .cause = cause, .times = 1 };
    const blocked = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(.publication_refused, blocked.blocker.?);
    try std.testing.expectEqual(1, evaluator.refusals.fired);
    const after = try rootRow(&fixture.namespace, fixture.frame, id);
    const pending = after.pending orelse return error.MissingPendingTurn;
    const reported = try s6cOmitted(&fixture, id);
    if (saved == .foreign) {
        try std.testing.expectEqual(1, reported.rows);
        try std.testing.expectEqual(.refusal, reported.outcome.?);
        try std.testing.expectEqualDeep(omission.pair, reported.pair.?);
        try std.testing.expectEqualDeep(dropped.key, reported.key.?);
        try std.testing.expectEqual(dropped.bytes, reported.bytes);
        try std.testing.expectEqual(null, pending.omission);
    } else {
        try std.testing.expectEqualDeep(resumed.cut.?.pair, after.cut.?.pair);
        try std.testing.expectEqual(0, reported.rows);
        const kept = pending.omission orelse return error.MissingOmission;
        try std.testing.expectEqualDeep(dropped, kept.dropped orelse return error.MissingDrop);
    }
    try service.validateWorkspace(fixture.frame, id);
}

test "root cut refusal: L3 a dropped report follows current settlement" {
    for (std.enums.values(SavedDrop)) |saved| {
        try s6cRefusalSettlement(saved, false, false, .oversize);
        try s6cRefusalSettlement(saved, true, false, .oversize);
    }
}

test "root cut refusal: L3 a dropped capture is reported exactly once" {
    var failed: u32 = 0;
    for (std.enums.values(S6cDrop)) |case| s6cDropCase(case, .core) catch |err| {
        const name = if (case == .pair_change) "T-B15 pair_change" else @tagName(case);
        std.debug.print("L3 cell {s}: {s}\n", .{ name, @errorName(err) });
        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
        failed += 1;
    };
    try std.testing.expectEqual(0, failed);
}

test "root cut refusal: L3 a dropped capture survives a one-call publication retry" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    fixture.submitted = try fixture.service.submit(fixture.frame, "legacy-operation", 10);
    const root = try s6bOpenedRoot(&fixture, fixture.submitted.receipt.task);
    const driver = evaluator.rootDriver(root);
    const quantum = native.testing.root_turns.guest_quantum;
    var exhausted = std.testing.FailingAllocator.init(fixture.frame, .{ .fail_index = 0 });
    const first = try driver.publish(exhausted.allocator(), .none, quantum);
    try std.testing.expect(first == .refused);
    try std.testing.expect(exhausted.has_induced_failure);
    try std.testing.expectEqual(error.OutOfMemory, first.refused.cause());
    try std.testing.expect(!first.refused.settles());
    try std.testing.expectEqual(null, first.refused.settlement);
    const omission = driver.omission() orelse return error.OmissionNotRecorded;
    const dropped = omission.dropped orelse return error.CaptureDidNotStart;
    try std.testing.expect(dropped.bytes > 0);
    const published = switch (try driver.publish(fixture.frame, .none, quantum)) {
        .refused => |value| return driver.failed(value),
        .published => |value| value,
    };
    defer fixture.frame.free(published.outcome);
    const certified = published.certified orelse return error.MissingCertification;
    if (certified.attempt != null) return error.DropReplacedByNewCapture;
    const carried = certified.dropped orelse return error.DropNotCarried;
    try std.testing.expectEqual(omission.pair, certified.pair);
    try std.testing.expectEqual(dropped.key, carried.key);
    try std.testing.expectEqual(dropped.bytes, carried.bytes);
    try std.testing.expectEqual(null, driver.omission());
}

test "T-m6 root later, follows, refusalOf and reopenOf enforce invariants" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const lives = try s6bLives(&fixture);
    var walk: S6bWalk = try .of(&fixture, lives.id);
    const c = try walk.record(lives.before[1]);
    var y = try walk.record(lives.before[2]);
    y.artifact.digest = @splat(0xaa);
    try std.testing.expect(S6bWalk.turns.follows(y, c));
    const cap_at = try walk.at(lives.before[1]);
    const null_at: S6bWalk.At = .{ .capsule = null, .revision = cap_at.revision + 100 };
    try std.testing.expect(!try S6bWalk.Refusals.later(
        walk.service,
        walk.frame,
        null_at,
        null,
        cap_at,
    ));
    const prior = try walk.refused(lives.before[1], 1);
    var next = prior;
    next.refusals += 1;
    const other_premises: [32]u8 = @splat(0x5a);
    try std.testing.expect(S6bWalk.turns.refusalOf(prior, next, prior.premises));
    try std.testing.expect(!S6bWalk.turns.refusalOf(prior, next, other_premises));
    var reopen = prior;
    reopen.reopens += 1;
    try std.testing.expect(S6bWalk.turns.reopenOf(prior, reopen, prior.premises));
    try std.testing.expect(!S6bWalk.turns.reopenOf(prior, reopen, other_premises));
    var blocked = prior;
    blocked.class = .deterministic;
    var after_blocked = blocked;
    after_blocked.refusals += 1;
    after_blocked.class = .transient;
    after_blocked.@"error" = .of("Busy");
    try std.testing.expect(!S6bWalk.turns.refusalOf(blocked, after_blocked, prior.premises));
    var bad_name = prior;
    bad_name.@"error" = .of("Bad\"Json");
    try std.testing.expect(!S6bWalk.turns.refusalOf(null, bad_name, prior.premises));
    var first = try walk.refused(lives.before[1], 0);
    try std.testing.expect(S6bWalk.turns.refusalOf(null, first, prior.premises));
    first.class = .deterministic;
    first.@"error" = .of("BadJson");
    try std.testing.expect(S6bWalk.turns.refusalOf(null, first, prior.premises));
    for ([_]u8{ '"', '\\', '\n', '\r', '\t' }) |byte| {
        for (0..first.@"error".len) |index| {
            var changed = first;
            changed.@"error".bytes[index] = byte;
            try std.testing.expect(!S6bWalk.turns.refusalOf(null, changed, prior.premises));
        }
    }
}

test "public session failed deinit detaches so service close does not wedge" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    try legacyOwner(&fixture);
    var session = try native.Session(FairTypes).init(&fixture.service);
    session.stop();
    try fixture.namespace.store.begin();
    try std.testing.expectError(error.Busy, session.deinit());
    fixture.namespace.store.rollback();
    try std.testing.expect(!fixture.service.session_attached);
}

fn shutdownWork(
    fixture: *FairSchedulingFixture,
    task: [16]u8,
    prior: bool,
) ![32]u8 {
    const a = fixture.frame;
    const service = &fixture.service;
    const id = try @import("native_certification.zig").startDisposal(
        service,
        a,
        task,
        @import("workspace_sources.zig").yieldingCancellation,
    );
    if (prior) {
        _ = try service.requestCancel(a, "earlier", task, "old");
        const first = (try service.workspaceWork(a, task, id)).value;
        _ = try service.workspaceControl(
            a,
            "cleanup",
            task,
            id,
            first.execution_revision,
            first.control_revision,
            .{ .cancel = .{ .bytes = "old" } },
        );
    }
    const work = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.yielded, work.outcome_kind);
    try std.testing.expectEqual(prior, work.cancellation_applied);
    return id;
}

fn refuseShutdownReply(fixture: *FairSchedulingFixture, task: [16]u8, prior: bool) !void {
    const service = &fixture.service;
    const a = fixture.frame;
    service.runnable.cursor = service.runnable.find(.{ .task = task }, 0) orelse
        return error.MissingRoot;
    evaluator.kosmos_refusals = .{ .site = .publish, .err = error.InvalidInput, .times = 1 };
    _ = try service.pump(a);
    try std.testing.expectEqual(1, injectedFired());
    clearInjections();
    const blocked = (try service.task(a, task)).value;
    try std.testing.expect(blocked.blocker == .publication_refused);
    try std.testing.expectEqual(prior, blocked.cancellation != null);
}

fn shutdownCancelHistory(tape: *ScheduleHistory.Tape, steps: u8) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    try fairRealizationOwner(&fixture, .direct);
    const a = fixture.frame;
    const service = &fixture.service;
    const task = try settledFairReply(&fixture, "shutdown-settled");
    const pending = try fairOccurrence(&fixture, task);
    try fixture.namespace.barrier();
    const refuse = try tape.choose(2) != 0;
    const setup = try tape.choose(4);
    const prior = setup == 3;
    const early = switch (setup) {
        0 => null,
        1 => try workspace_test_support.startYieldingWork(service, a, task),
        else => try shutdownWork(&fixture, task, prior),
    };
    if (refuse) try refuseShutdownReply(&fixture, task, prior);
    const id = early orelse try workspace_test_support.startYieldingWork(service, a, task);
    if (try tape.choose(2) != 0) {
        const child = (try service.workspaceWork(a, task, id)).value;
        _ = try service.workspaceControl(
            a,
            "park",
            task,
            id,
            child.execution_revision,
            child.control_revision,
            .park,
        );
    }
    try fixture.namespace.barrier();
    try service.cancelOwned(a, "local", "host cancel");
    const root = (try service.task(a, task)).value;
    try std.testing.expectEqual(@as(u64, if (refuse and !prior) 2 else 1), root.execution_revision);
    try std.testing.expectEqualDeep(pending, try fairOccurrence(&fixture, task));
    for (0..try tape.choose(@max(1, steps))) |_|
        try std.testing.expect(try service.pump(a) != .work);
    const stopped = (try service.workspaceWork(a, task, id)).value;
    try service.cancelOwned(a, "local", "host cancel");
    try std.testing.expectEqualDeep(stopped, (try service.workspaceWork(a, task, id)).value);
    if (refuse and setup >= 2 and !stopped.terminal())
        try std.testing.expectError(
            error.OperationConflict,
            service.cancelOwned(a, "local", "new"),
        );
    for (0..8) |_| {
        const step = try service.pump(a);
        try std.testing.expect(step != .work);
        if (step == .idle) break;
    }
    try std.testing.expectEqual(refuse and prior, try service.shutdownIncomplete(a));
    try sessionPublicationReopen(&fixture);
    const child = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.cancelled, child.outcome_kind);
    const reason = if (prior) "old" else "host cancel";
    try std.testing.expectEqualStrings(reason, child.cancellation.?.bytes);
    if (refuse and prior) {
        try std.testing.expectEqualDeep(pending, try fairOccurrence(&fixture, task));
    } else try expectConsumedReply(&fixture, task, pending);
    try service.validateWorkspace(a, task);
}

test "cancel shutdown settles local work while its parent owes a reply" {
    try ScheduleHistory.check(shutdownCancelHistory, .shutdown_cancel, 2, &.{ 3, 44, 50 });
}

test "cancel shutdown settles sibling past publication_refused task" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const first = (try fixture.service.submit(fixture.frame, "cxl-blocked-1", 10)).receipt.task;
    const second = (try fixture.service.submit(fixture.frame, "cxl-live-2", 11)).receipt.task;
    _ = try fixture.service.requestCancel(fixture.frame, "cxl-first", first, "stop");
    evaluator.kosmos_refusals = .{ .err = error.InvalidInput, .times = 1 };
    for (0..8) |_| {
        _ = try fixture.service.pump(fixture.frame);
        if ((try fixture.service.task(fixture.frame, first)).value.blocker == .publication_refused)
            break;
    }
    clearInjections();
    const parked = (try fixture.service.task(fixture.frame, first)).value;
    try std.testing.expectEqual(.publication_refused, parked.blocker.?);
    try fixture.service.cancelOwned(fixture.frame, "shutdown-1", "host cancel");
    const sibling = (try fixture.service.task(fixture.frame, second)).value;
    try std.testing.expect(sibling.cancellation != null);
}

fn retryClock(io: std.Io, comptime elapsed_ns: i96) std.Io.VTable {
    var table = io.vtable.*;
    table.now = struct {
        fn now(context: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock != .awake) return std.testing.io.vtable.now(context, clock);
            return .{ .nanoseconds = elapsed_ns };
        }
    }.now;
    return table;
}

test "cancel shutdown settles a parked child after its cancellation retry delay" {
    try pacedShutdownChild(true, true);
}

test "cancel shutdown settles a delayed child after accepting its parent cancellation" {
    try pacedShutdownChild(false, true);
    try pacedShutdownChild(false, false);
}

fn pacedShutdownChild(blocked: bool, park: bool) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    try fairRealizationOwner(&fixture, .direct);
    const a = fixture.frame;
    const service = &fixture.service;
    const task = try settledFairReply(&fixture, "delayed");
    const pending = try fairOccurrence(&fixture, task);
    const id = try shutdownWork(&fixture, task, true);
    const subject: native.workspace.Subject = .{ .task = task, .work = id };
    if (blocked) try refuseShutdownReply(&fixture, task, true);
    const work = (try service.workspaceWork(a, task, id)).value;
    var clock = retryClock(service.io, 0);
    service.io.vtable = &clock;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1 };
    _ = try service.workspaceControl(
        a,
        "busy-cancel",
        task,
        id,
        work.execution_revision,
        work.control_revision,
        .{ .cancel = .{ .bytes = "child" } },
    );
    try std.testing.expectEqual(1, injectedFired());
    clearInjections();
    const paced = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expect(paced.cut.?.cancel);
    if (park) _ = try service.workspaceControl(
        a,
        "park",
        task,
        id,
        paced.execution_revision,
        paced.control_revision,
        .park,
    );
    try service.cancelOwned(a, "local", "stop");
    try std.testing.expectEqual(blocked, service.shutdown_pending.contains(subject));
    if (blocked) {
        try std.testing.expect(service.shutdownWaiting());
        try std.testing.expectEqual(0, service.runnable.len);
    } else {
        try pumpPacedCleanup(service, a);
        try std.testing.expect(service.shutdownWaiting());
    }
    try std.testing.expect(service.runnableWaits(subject));
    clock = retryClock(fixture.io, 5 * std.time.ns_per_s);
    try std.testing.expect(!service.runnableWaits(subject));
    service.io = fixture.io;
    try std.testing.expect(service.shutdownWaiting());
    try pumpPacedCleanup(service, a);
    try std.testing.expect(!service.shutdownWaiting());
    try std.testing.expectEqual(blocked, try service.shutdownIncomplete(a));
    try sessionPublicationReopen(&fixture);
    const stopped = (try service.workspaceWork(a, task, id)).value;
    try std.testing.expectEqual(.cancelled, stopped.outcome_kind);
    try std.testing.expectEqualStrings("old", stopped.cancellation.?.bytes);
    if (blocked) try std.testing.expectEqualDeep(pending, try fairOccurrence(&fixture, task));
    try service.validateWorkspace(a, task);
}

fn pumpPacedCleanup(service: anytype, a: std.mem.Allocator) !void {
    for (0..24) |_| {
        const step = try service.pump(a);
        try std.testing.expect(step != .work);
        if (step == .idle) return;
    }
    return error.ShutdownDidNotSettle;
}

fn settlePacedRoot() !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const a = fixture.frame;
    const service = &fixture.service;
    const task = (try service.submit(a, "paced-shutdown-1", 10)).receipt.task;
    const clock = retryClock(service.io, 0);
    service.io.vtable = &clock;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1 };
    _ = try service.pump(a);
    try std.testing.expectEqual(1, injectedFired());
    clearInjections();
    try std.testing.expect(service.runnableWaits(.{ .task = task }));
    try std.testing.expect(service.shutdownWaiting());
    try service.cancelOwned(a, "paced", "host cancel");
    try std.testing.expect(!service.runnableWaits(.{ .task = task }));
    service.io = fixture.io;
    try std.testing.expect(try service.shutdownIncomplete(a));
    try pumpIdle(&fixture);
    try std.testing.expect(!service.shutdownWaiting());
    try std.testing.expect(!try service.shutdownIncomplete(a));
    try expectOutcome(&fixture, task, .cancelled);
    try restartOwner(&fixture);
    try expectOutcome(&fixture, task, .cancelled);
}

fn queueShutdownPreparations(
    fixture: *FairSchedulingFixture,
    subjects: [3]native.workspace.Subject,
    deliver: bool,
) !u64 {
    const service = &fixture.service;
    const pool = service.preparations;
    const runtime = try workspace_test_support.packagedRuntime(service.roots, fixture.frame);
    const checks = service.roots.checks();
    pool.abandon();
    for (subjects, [_]u8{ 1, 2, 2 }) |subject, key| {
        pool.current = subject;
        defer pool.current = null;
        try pool.request(@splat(key), sourceRequest(checks, runtime, key));
    }
    for (subjects) |subject| try std.testing.expect(pool.blocks(subject));
    try std.testing.expectEqual(2, pool.queued.items.len);
    try std.testing.expectEqual(2 * runtime.len, pool.budget.?.used.load(.monotonic));
    try std.testing.expect(service.shutdownWaiting());
    if (!deliver) return runtime.len;
    var shared_bytes: u64 = 0;
    for ([_]u8{ 1, 2 }) |key| {
        const result = try pool.prepare(@splat(key), sourceRequest(checks, runtime, key));
        defer result.deinit();
        try std.testing.expect(result.value == .bytes and result.value.bytes.len > 0);
        if (key == 2) shared_bytes = result.value.bytes.len;
    }
    try std.testing.expectEqual(0, pool.queued.items.len);
    try std.testing.expectEqual(0, pool.waiting.items.len);
    try std.testing.expectEqual(3, pool.deliveries.items.len);
    for (subjects) |subject| {
        for (pool.deliveries.items) |delivery| {
            if (contracts.eql(delivery.subject, subject) and !delivery.failed) break;
        } else return error.MissingPreparationDelivery;
    }
    try std.testing.expect(pool.bytes > shared_bytes);
    try std.testing.expectEqual(pool.bytes, pool.budget.?.used.load(.monotonic));
    return shared_bytes;
}

fn cancelSharedPreparation(deliver: bool, whole_task: bool) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fairRealizationOwner(&fixture, .direct);
    const a = fixture.frame;
    const service = &fixture.service;
    var peer = try peerService(&fixture);
    defer expectCleanup(peer.close(a));
    const task = (try service.submit(a, "source-root", 4)).receipt.task;
    const work = try workspace_test_support.startYieldingWork(service, a, task);
    const other = (try service.submit(a, "source-peer", 4)).receipt.task;
    const root: native.workspace.Subject = .{ .task = task };
    const child: native.workspace.Subject = .{ .task = task, .work = work };
    const kept: native.workspace.Subject = .{ .task = other };
    _ = try queueShutdownPreparations(&fixture, .{ root, child, kept }, deliver);
    if (whole_task) {
        _ = try peer.requestCancel(a, "stop-root", task, "stop");
    } else {
        var saved = try peer.workspaceWork(a, task, work);
        defer saved.deinit();
        _ = try peer.workspaceControl(
            a,
            "stop-child",
            task,
            work,
            saved.value.execution_revision,
            saved.value.control_revision,
            .{ .cancel = .{ .bytes = "stop" } },
        );
    }
    const pool = service.preparations;
    const count: usize = if (whole_task) 1 else 2;
    if (deliver) {
        try std.testing.expectEqual(count, pool.deliveries.items.len);
        try std.testing.expectEqual(count, pool.ready.items.len);
        for (pool.deliveries.items) |delivery| {
            try std.testing.expect(contracts.eql(delivery.subject, kept) or
                (!whole_task and contracts.eql(delivery.subject, root)));
        }
        for (pool.ready.items) |item| try std.testing.expectEqual(1, item.held);
    } else {
        try std.testing.expectEqual(count, pool.queued.items.len);
        try std.testing.expectEqual(!whole_task, pool.blocks(root));
        try std.testing.expect(!pool.blocks(child) and pool.blocks(kept));
    }
}

test "cancel shutdown settles paced transient refusal and clears task preparation waits" {
    try settlePacedRoot();
    for ([_]bool{ false, true }) |deliver| {
        try cancelSharedPreparation(deliver, false);
        try cancelSharedPreparation(deliver, true);
    }
    for ([_]bool{ false, true }) |deliver| {
        var fixture: FairSchedulingFixture = .{};
        defer fixture.deinit();
        try fairRealizationOwner(&fixture, .direct);
        const a = fixture.frame;
        const service = &fixture.service;
        const pool = service.preparations;
        const task = (try service.submit(a, "waiting-root", 4)).receipt.task;
        const work = try workspace_test_support.startYieldingWork(service, a, task);
        const other = (try service.submit(a, "waiting-peer", 4)).receipt.task;
        const root: native.workspace.Subject = .{ .task = task };
        const child: native.workspace.Subject = .{ .task = task, .work = work };
        const peer: native.workspace.Subject = .{ .task = other };
        const kept = try queueShutdownPreparations(&fixture, .{ root, child, peer }, deliver);
        _ = try service.requestCancel(a, "stop-root", task, "stop");
        try std.testing.expect(!pool.blocks(root) and !pool.blocks(child));
        try std.testing.expectEqual(kept, pool.budget.?.used.load(.monotonic));
        try std.testing.expectEqual(null, (try service.task(a, other)).value.cancellation);
        const shared: [32]u8 = @splat(2);
        if (deliver) {
            try std.testing.expectEqual(1, pool.deliveries.items.len);
            try std.testing.expectEqualDeep(peer, pool.deliveries.items[0].subject);
            try std.testing.expectEqual(shared, pool.deliveries.items[0].key);
            try std.testing.expectEqual(1, pool.ready.items.len);
            try std.testing.expectEqual(1, pool.ready.items[0].held);
            try std.testing.expectEqual(kept, pool.bytes);
        } else {
            try std.testing.expect(pool.blocks(peer));
            try std.testing.expectEqual(1, pool.waiting.items.len);
            try std.testing.expectEqual(1, pool.queued.items.len);
            try std.testing.expectEqual(shared, pool.queued.items[0].key);
        }
        try service.cancelOwned(a, "remaining", "host cancel");
        try std.testing.expectEqual(0, pool.waiting.items.len);
        try std.testing.expectEqual(0, pool.queued.items.len);
        try std.testing.expectEqual(0, pool.deliveries.items.len);
        try std.testing.expectEqual(0, pool.ready.items.len);
        try std.testing.expectEqual(0, pool.bytes);
        try std.testing.expectEqual(0, pool.budget.?.used.load(.monotonic));
        for (0..16) |_| {
            const step = try service.pump(a);
            try std.testing.expect(step != .work);
            if (step == .idle) break;
        } else return error.ShutdownNotSettled;
        try std.testing.expect(!service.shutdownWaiting());
        try std.testing.expect(!try service.shutdownIncomplete(a));
        try sessionPublicationReopen(&fixture);
        for ([_][16]u8{ task, other }) |id|
            try std.testing.expectEqual(.cancelled, (try service.task(a, id)).value.outcome_kind);
        const stopped = (try service.workspaceWork(a, task, work)).value;
        try std.testing.expectEqual(.cancelled, stopped.outcome_kind);
        try std.testing.expectEqualStrings("stop", stopped.cancellation.?.bytes);
    }
}

test "T-m6 stampAdmitted rejects null at, abandon preserves floor, reopening preserves cancel" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const lives = try s6bLives(&fixture);
    const walk: S6bWalk = try .of(&fixture, lives.id);
    const parent = (try fixture.service.task(fixture.frame, lives.id)).value;
    var row = try rootRow(&fixture.namespace, fixture.frame, lives.id);
    row.pending = .{
        .capsule = lives.before[1],
        .dependencies = .{ .items = &.{} },
        .control = lives.before[1],
        .guest_quantum = 1,
    };
    try std.testing.expectError(error.InvalidArchive, S6bWalk.Refusals.stampAdmitted(
        walk.service,
        walk.frame,
        parent,
        .{ .root = &row },
        null,
        null,
    ));
    const expected_floor = try S6bWalk.Refusals.abandonFloor(
        walk.service,
        walk.frame,
        .{ .root = &row },
    );
    try std.testing.expect(expected_floor != null and expected_floor.? > 0);
    var abandoned_task = parent;
    try S6bWalk.turns.abandon(&abandoned_task, .{ .root = &row }, expected_floor);
    try std.testing.expectEqual(expected_floor, row.floor);
    const scoped: S6bWalk.turns.Scoped = .{
        .record = .{ .premises = @splat(1), .reopens = 1, .cancel = false },
        .stored = null,
        .facts = .{ .cancelling = true, .cancel = true, .in_flight = true },
        .can_cancel = true,
    };
    const next: native.testing.state.CutRecord = .{
        .premises = @splat(1),
        .reopens = 2,
        .cancel = false,
    };
    try std.testing.expectEqual(
        S6bWalk.turns.Verdict.runs,
        S6bWalk.turns.Verdict.reopening(scoped, next),
    );
}

test "T-m6 reaped endActive outside refuseCut fences namespace storage" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    _ = try fixture.service.submit(fixture.frame, "e4-reap-fence", 10);
    _ = try fixture.service.pump(fixture.frame);
    try std.testing.expect(fixture.service.residents.active != null);
    evaluator.teardown_faults = .{ .times = 1 };
    defer evaluator.teardown_faults = .{};
    const ended = fixture.service.park(fixture.frame);
    try std.testing.expect(std.meta.isError(ended));
    try std.testing.expect(fixture.namespace.store.fenced);
    const reaper = fixture.service.roots.reaper();
    try std.testing.expect(!reaper.empty());
    try reaper.drain();
    try std.testing.expect(reaper.empty());
}

const RootRelease = struct {
    placement: bool = false,
    progress: bool = false,
    oom: bool = false,
    inspect: bool = false,
};

fn releaseResidentRoot(plan: RootRelease) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    service.roots.pace(1);
    fixture.submitted = try service.submit(frame, "resident-root", 10);
    const id = fixture.submitted.receipt.task;
    try handRoot(&fixture, id);
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    for (0..cut_refusals_limit - 1) |n| {
        const revision = (try service.task(frame, id)).value.revision;
        const operation = try std.fmt.allocPrint(frame, "resident-{d}", .{n});
        _ = try service.resumeTask(frame, operation, id, revision);
    }
    if (plan.progress) {
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        try std.testing.expect(service.residents.active.?.advanced);
    } else {
        const revision = (try service.task(frame, id)).value.revision;
        try std.testing.expectError(
            error.PublicationRefused,
            service.resumeTask(frame, "resident-limit", id, revision),
        );
    }
    const task = (try service.task(frame, id)).value;
    const before = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expect(before.pending.?.attempt != null);
    try std.testing.expectEqual(0, before.cut.?.refusals);
    if (plan.inspect) try service.validateWorkspace(frame, id);
    const fault: kosmos.Error = if (plan.oom) error.OutOfMemory else error.Busy;
    const times: u32 = if (plan.oom) 2 else 1;
    evaluator.kosmos_refusals = .{ .err = fault, .site = .retain, .times = times };
    if (plan.placement) {
        _ = try service.placementCut(frame, .{ .task = id });
    } else try service.park(frame);
    const fired = evaluator.kosmos_refusals.fired;
    clearInjections();
    try std.testing.expect(!fixture.namespace.store.fenced);
    const after = try rootRow(&fixture.namespace, frame, id);
    if (plan.progress) {
        try std.testing.expectEqual(times, fired);
        try std.testing.expectEqual(1, after.cut.?.refusals);
        try std.testing.expectEqual(.transient, after.cut.?.class.?);
        try std.testing.expectEqualStrings(@errorName(fault), try after.cut.?.@"error".text());
        try std.testing.expect(contracts.eql(before.pending, after.pending));
    } else {
        try std.testing.expectEqual(.publication_refused, task.blocker.?);
        try std.testing.expectEqual(.unclassified, before.cut.?.class.?);
        try std.testing.expectEqualStrings("ReopenLimit", try before.cut.?.@"error".text());
        try std.testing.expectEqual(cut_refusals_limit, before.cut.?.reopens);
        try std.testing.expect(contracts.eql(before, after));
        try std.testing.expect(contracts.eql(task, (try service.task(frame, id)).value));
    }
    try service.validateWorkspace(frame, id);
}

test "root cut refusal: releasing a resident after the eighth resume preserves the turn" {
    try releaseResidentRoot(.{});
    try releaseResidentRoot(.{ .progress = true, .placement = true, .oom = true });
}

const BatchConnection = native.testing.Connection(FairTypes);

fn expectStorageFailure(response: native.json.Value) !void {
    const json = native.json;
    const failure = json.get(response, "error") orelse return error.MissingFailure;
    const details = json.get(failure, "data") orelse return error.MissingDetails;
    const kind = try json.text(json.get(details, "kind").?);
    try std.testing.expectEqualStrings("StorageUnavailable", kind);
}

fn failedBatchSubmit(fixture: *FairSchedulingFixture, connection: *BatchConnection) !void {
    const a = fixture.frame;
    const json = native.json;
    var input = json.object();
    try json.put(a, &input, "schema_id", json.string(FairTypes.input_schema_id));
    try json.put(a, &input, "value", try json.number(a, 1));
    var params = json.object();
    try json.put(a, &params, "client_operation_id", json.string("batch-fault"));
    try json.put(a, &params, "application_id", json.string(FairTypes.application_id));
    try json.put(a, &params, "profile_id", json.string(fixture.service.profile.id));
    try json.put(a, &params, "input", input);
    const durability = native.testing.durability;
    var trace: durability.Testing = .{ .refuse = .initMany(&.{ .seal, .witness }) };
    durability.Testing.active = &trace;
    defer durability.Testing.active = null;
    try expectStorageFailure(try connection.call(a, .{
        .id = .{ .integer = 1 },
        .method = .@"task.submit",
        .params = params,
    }));
    try std.testing.expect(fixture.namespace.store.fenced);
}

fn initBatchDiscovery(application: *native.discovery.Application) !void {
    const a = application.arena.allocator();
    const json = native.json;
    var metadata = json.object();
    try json.put(a, &metadata, "application_id", json.string(FairTypes.application_id));
    try json.put(a, &metadata, "application_version", json.string("1"));
    try json.put(a, &metadata, "client_mapping", json.string("agent-client-values/1.1"));
    application.metadata = metadata;
    application.public_metadata = metadata;
    application.protocol_schema = json.object();
    const Content = @FieldType(native.discovery.Application, "image");
    const schemas = [_]json.Value{ metadata, application.protocol_schema };
    for (schemas, &application.schema_artifacts, 0..) |schema, *artifact, index| {
        const content = Content.of(try json.canonical(a, schema));
        artifact.* = .{
            .bytes = content.bytes,
            .sha256 = content.reference.digest,
            .schema_id = if (index == 0) "application" else "protocol",
        };
    }
}

fn checkBatchReads(a: std.mem.Allocator, connection: *BatchConnection, reverse: bool) !void {
    const json = native.json;
    var params = json.object();
    try json.put(a, &params, "task_id", json.string("00000000000000000000000000000000"));
    try expectStorageFailure(try connection.call(a, .{
        .id = .{ .integer = 2 },
        .method = .@"task.status",
        .params = params,
    }));
    const methods = [_]native.protocol.Method{ .ping, .describe };
    for (0..2) |index| {
        const method = methods[if (reverse) 1 - index else index];
        const response = try connection.call(a, .{
            .id = .{ .integer = @intCast(index + 3) },
            .method = method,
            .params = json.object(),
        });
        const result = json.get(response, "result") orelse return error.MissingControlReply;
        if (method == .describe) {
            const app = json.get(result, "application") orelse return error.MissingApplication;
            const id = try json.text(json.get(app, "application_id").?);
            try std.testing.expectEqualStrings(FairTypes.application_id, id);
            try std.testing.expect(json.get(result, "protocol_schema") != null);
            continue;
        }
        const instance = try json.text(json.get(result, "server_instance_id").?);
        try std.testing.expectEqualStrings(connection.instance, instance);
        try std.testing.expect(json.get(result, "realization_fallbacks") != null);
        try std.testing.expect(json.get(result, "scheduling") == null);
        try std.testing.expect(json.get(result, "certification") == null);
    }
}

fn fencedBatch(cancel: bool, reads_first: bool, reverse: bool, queued: bool) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try initBatchDiscovery(&fixture.application);
    try fixture.initHandlers();
    try fixture.initOwner();
    const a = fixture.frame;
    var session = try native.Session(FairTypes).init(&fixture.service);
    defer expectCleanup(session.deinit());
    var client: native.client.Client(FairTypes) = .{ .service = &fixture.service, .batch = true };
    var connection: BatchConnection = .{
        .application = &fixture.application,
        .artifact_identity = fixture.application.image_identity,
        .instance = "batch-shutdown",
        .client = &client,
        .initialized = true,
    };
    try failedBatchSubmit(&fixture, &connection);
    if (reads_first) try checkBatchReads(a, &connection, reverse);
    const json = native.json;
    var params = json.object();
    const mode = if (cancel) "cancel" else "park";
    try json.put(a, &params, "mode", json.string(mode));
    const response = try connection.call(a, .{
        .id = .{ .integer = 5 },
        .method = .shutdown,
        .params = params,
    });
    const result = json.get(response, "result") orelse return error.MissingShutdownReply;
    try std.testing.expect(json.get(result, "accepted").?.bool);
    try std.testing.expectEqualStrings(mode, @tagName(connection.shutdown.?));
    if (!reads_first) try checkBatchReads(a, &connection, reverse);
    var transport = try native.testing.Transport.init(fixture.a, fixture.io, connection.limits);
    defer transport.deinit();
    const now = transport.now();
    var loop: native.testing.HostLoop(FairTypes) = .{
        .transport = &transport,
        .connection = &connection,
        .worker = &session,
        .shutdown_at = now,
    };
    if (queued) try transport.enqueue(try json.frame(a, response), &.{}, true);
    try loop.progress(a, now, connection.shutdown.?);
    try std.testing.expect(loop.parked and !loop.cancelled_owned and !session.busy());
    try std.testing.expectEqual(74, loop.code);
    const exit = try loop.shutdown(a, now, connection.shutdown.?);
    try std.testing.expectEqual(@as(?u8, if (queued) null else 74), exit);
    try std.testing.expect(!loop.closed_notice);
}

test "public session keeps connection controls after a failed batch admission" {
    try fencedBatch(false, true, false, true);
    try fencedBatch(true, true, true, false);
}

test "public session shutdown after a failed admission preserves the storage failure" {
    try fencedBatch(true, false, true, false);
    try fencedBatch(false, false, false, true);
}

const SparseHistory = enum { preserved, stale, overlap, reopened };

fn sparseHistory(change: SparseHistory, resumes: u32, steps: usize) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try s6bOwner(&fixture);
    const id = try legacyPark(&fixture);
    for (0..resumes) |i| {
        if (i != 0) try fixture.service.park(fixture.frame);
        try s6bResume(&fixture, id);
    }
    const before = (try rootRow(&fixture.namespace, fixture.frame, id)).cut.?;
    try std.testing.expectEqual(resumes, before.reopens);
    try s6bPumps(&fixture, steps);
    try fixture.service.park(fixture.frame);
    var walk: S6bWalk = try .of(&fixture, id);
    const moved = walk.row.cut.?;
    const current = walk.row.pending.?;
    try std.testing.expectEqual(0, moved.reopens);
    try std.testing.expectEqual(before.at.?.origin, current.origin);
    try std.testing.expectEqual(before.at.?.revision + steps, moved.at.?.revision);
    try std.testing.expectEqualDeep(current.capsule, moved.at.?.capsule.?);
    try fixture.service.validateWorkspace(fixture.frame, id);
    switch (change) {
        .stale, .overlap => {
            walk.row.cut = before;
            if (change == .overlap) walk.row.pending.?.origin = before.at.?.revision;
            try s6bForgeRootCut(&fixture, id, walk.row);
        },
        .preserved, .reopened => {
            try s6bResume(&fixture, id);
            var next = (try rootRow(&fixture.namespace, fixture.frame, id)).cut.?;
            try std.testing.expectEqual(1, next.reopens);
            try std.testing.expectEqual(.reopen, (try walk.admitted(before, next, false)).?);
            try fixture.service.validateWorkspace(fixture.frame, id);
            if (change == .preserved) return;
            next.reopens += resumes;
            try std.testing.expectError(error.InvalidArchive, walk.admitted(before, next, false));
        },
    }
}

test "T-m6 root a later suspension retires the last published reopen count" {
    try sparseHistory(.stale, 1, 1);
}

test "T-m6 root a suspension cannot start inside the last published turn" {
    try sparseHistory(.overlap, 1, 1);
}

test "T-m6 root the first reopen after hidden progress starts counting again" {
    try sparseHistory(.reopened, 1, 1);
}

test "T-m6 only a bare stamp can name the exact start" {
    var at: S6bWalk.At = .{ .revision = 7, .origin = 7 };
    try at.validate();
    at.capsule = .{ .digest = @splat(1), .bytes = 1 };
    try std.testing.expectError(error.InvalidArchive, at.validate());
}

test "T-m6 retaining a begun root before the first pump does not settle reopen debt" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try s6bOwner(&fixture);
    const frame = fixture.frame;
    const id = (try fixture.service.submit(frame, "unstepped", 10)).receipt.task;
    try s6bBeginSlices(&fixture, id);
    try fixture.service.park(frame);
    var walk: S6bWalk = try .of(&fixture, id);
    const pending = walk.row.pending.?;
    var prior = try walk.refused(pending.capsule, 1);
    const at = prior.at.?;
    try std.testing.expectEqual(pending.origin + 1, at.revision);
    prior.at = .{ .revision = pending.origin, .origin = pending.origin };
    try walk.carried(prior, prior);
    var reset = prior;
    reset.at = at;
    reset.reopens = 0;
    try std.testing.expectError(error.InvalidArchive, walk.carried(prior, reset));
}

test "worker start rejects stale dispatch after a peer's earlier resume" {
    try BlockedDispatch.run(.{});
}

test "worker start rejects stale entries and honors an explicit resume" {
    try BlockedDispatch.run(.{ .paired = false });
    try BlockedDispatch.run(.{ .reverse = true, .probe = false });
}

const BlockedDispatch = struct {
    const Service = native.tasks.Service(T);
    threadlocal var preparations: usize = 0;

    paired: bool = true,
    reverse: bool = false,
    probe: bool = true,
    resume_first: bool = false,

    fn prepare(ctx: native.registry.ProjectionContext, payload: []const u8) ![]u8 {
        preparations += 1;
        if (preparations == 1) return error.Capacity;
        return CapturingIncrement.prepare(ctx, payload);
    }

    fn run(options: BlockedDispatch) !void {
        const a = std.testing.allocator;
        var compiled = try protean.compile(a, protean.system(.{
            .InitialArgs = T.Input,
            .Result = T.Output,
            .Failure = T.Failure,
            .application = Application,
        }));
        defer compiled.deinit();
        const image = try a.alloc(u8, try horos.data.program_image.encodedLength(compiled.image()));
        defer a.free(image);
        _ = try horos.data.program_image.encode(a, compiled.image(), image);
        var f: OwnerRecoveryFixture = .{ .captured = true, .image = image };
        defer f.deinit();
        try f.initAssets();
        try f.initHandlers();
        var entries = f.handlers.entries[0..f.grants.len].*;
        const leaf = &entries[0].declaration;
        try std.testing.expectEqualStrings("task-owner.increment.v1", leaf.identity);
        try std.testing.expect(!leaf.inference);
        preparations = 0;
        leaf.capture.?.prepare = prepare;
        f.handlers.entries = &entries;
        try f.initProfile();
        try f.initOwner();
        var peer = if (options.paired) try Service.init(
            a,
            f.io,
            &f.namespace,
            f.assets,
            &f.application,
            f.handlers,
            f.profile,
        ) else null;
        defer if (peer) |*service| expectCleanup(service.close(f.frame));
        const other = if (peer) |*service| service else &f.service;
        const first = if (options.reverse) other else &f.service;
        const second = if (options.reverse) &f.service else other;
        try options.exercise(&f, first, second);
    }

    fn withoutWork(service: *Service, frame: std.mem.Allocator) !native.tasks.Step {
        const step = try service.pump(frame);
        if (step != .work) return step;
        try service.notSent(frame, step.work);
        return error.DispatchWithoutFreshResume;
    }

    fn exercise(
        options: BlockedDispatch,
        f: *OwnerRecoveryFixture,
        first: *Service,
        second: *Service,
    ) !void {
        const frame = f.frame;
        const id = (try first.submit(frame, "submit", 20)).receipt.task;
        const ready = for (0..32) |_| {
            const task = (try first.task(frame, id)).value;
            if (task.current_occurrence != null) break task;
            _ = try withoutWork(first, frame);
        } else return error.MissingOccurrence;
        const occurrence = ready.current_occurrence.?;
        try std.testing.expect((try f.occurrenceRecord(id, occurrence)).state == .ready);
        if (options.paired) _ = try second.resumeTask(frame, "early", id, ready.revision);
        try std.testing.expectEqual(.waiting, try withoutWork(first, frame));
        const blocked = (try second.task(frame, id)).value;
        try std.testing.expect(blocked.schedule == .parked and blocked.blocker == .capacity);
        try std.testing.expectEqual(.blocked, try first.status(frame, blocked));
        try std.testing.expectEqual(.blocked, try second.status(frame, blocked));
        if (options.probe) {
            _ = try withoutWork(second, frame);
            const after = (try second.task(frame, id)).value;
            try std.testing.expectEqualDeep(blocked, after);
            try std.testing.expectEqual(.blocked, try second.status(frame, after));
        }
        try std.testing.expectEqual(1, preparations);
        try std.testing.expect((try f.occurrenceRecord(id, occurrence)).state == .ready);
        const retry = if (options.resume_first) first else second;
        _ = try retry.resumeTask(frame, "fresh", id, blocked.revision);
        const step = try retry.pump(frame);
        try std.testing.expect(step == .work);
        defer expectCleanup(retry.notSent(frame, step.work));
        try std.testing.expectEqualDeep(occurrence, step.work.occurrence);
        try std.testing.expectEqualStrings("increment:20", step.work.prepared.?);
        try std.testing.expectEqual(2, preparations);
    }
};

const ControllerBoundary = enum { checkpoint, placement, retained, stale };

fn controllerBoundary(
    boundary: ControllerBoundary,
    through_peer: bool,
    pace: u64,
    steps: usize,
) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = boundary != .checkpoint };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    var peer = try peerService(&fixture);
    var peer_live = true;
    defer if (peer_live) expectCleanup(peer.close(frame));
    fixture.submitted = try service.submit(frame, "controller-boundary", 10);
    const id = fixture.submitted.receipt.task;
    try handRoot(&fixture, id);
    const initial = (try service.task(frame, id)).value;
    _ = try peer.resumeTask(frame, "take-root", id, initial.revision);
    if (fixture.moving) {
        try fixture.configurePlacement();
        service.profile.placement = &fixture.source_config;
        peer.profile.placement = &fixture.source_config;
    }
    const subject: native.placement.Subject = .{ .task = id };
    const prior = if (boundary == .stale) try service.placementCut(frame, subject) else null;
    var walk = try S6bWalk.of(&fixture, id);
    const pending = walk.row.pending orelse return error.MissingPriorRoot;
    const before = try walk.at(pending.capsule);
    const owner = if (through_peer) &peer else service;
    errdefer if (peer_live and fixture.service_live and owner.residents.active != null) {
        const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
        expectCleanup(Lifecycle.endActive(owner, .discard));
    };
    owner.roots.pace(pace);
    for (0..steps) |_| try std.testing.expectEqual(.progressed, try owner.pump(frame));
    const live = owner.residents.active orelse return error.MissingLiveRoot;
    try std.testing.expect(live.advanced);
    const position = try live.driver.root.outerRevision();
    try std.testing.expect(position > before.revision);
    if (boundary == .checkpoint) {
        _ = try service.exportCheckpoint(frame, id, fixture.bundle);
        return expectControllerArchive(&fixture, position);
    }
    if (prior) |stale| try std.testing.expectError(
        error.StaleRevision,
        service.placementFreeze(frame, subject, "destination", stale, @splat(33)),
    );
    const reader = if (boundary == .retained) owner else service;
    const cut = try reader.placementCut(frame, subject);
    try expectControllerCut(&fixture, cut, position);
    const intent = try service.placementFreeze(frame, subject, "destination", cut, @splat(34));
    try std.testing.expectEqualDeep(cut, intent.cut);
    if (owner.residents.active != null) return error.FrozenControllerStillLive;
    const frozen = try rootRow(&fixture.namespace, frame, id);
    const held = frozen.pending orelse return error.MissingFrozenRoot;
    const retained = native.placement.ObjectIdentity.optional(held.capsule);
    try std.testing.expectEqualDeep(cut.outer, retained);
    try owner.close(frame);
    if (through_peer) peer_live = false else fixture.service_live = false;
    const closed = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expect(contracts.eql(frozen, closed));
    try std.testing.expect(!fixture.namespace.store.fenced);
}

fn expectControllerCut(
    fixture: *ControllerMicroprogressFixture,
    cut: native.placement.Cut,
    position: u64,
) !void {
    const frame = fixture.frame;
    const row = try rootRow(&fixture.namespace, frame, fixture.subject.task);
    const saved = row.pending orelse return error.MissingControllerCut;
    const outer = cut.outer orelse return error.MissingControllerCapsule;
    try std.testing.expectEqualDeep(native.placement.ObjectIdentity.from(saved.capsule), outer);
    const bytes = try fixture.namespace.store.object(frame, saved.capsule, null);
    const capsule = try kosmos.Capsule.read(frame, bytes);
    if (capsule.record.outer_revision != position) return error.StaleControllerCut;
}

fn expectControllerArchive(fixture: *ControllerMicroprogressFixture, position: u64) !void {
    const frame = fixture.frame;
    const archive = native.testing.archive;
    var reader = try archive.Reader.open(frame, fixture.bundle);
    defer reader.deinit();
    const id = fixture.submitted.receipt.task;
    const identity = native.testing.state.controllerExecutionIdentity(id);
    const ref = archive.record(reader.manifest.value, .root_operation, identity) orelse
        return error.MissingArchivedRoot;
    const bytes = try reader.object(frame, ref, null);
    const saved = try contracts.decodeOwned(native.testing.state.RootOperation, frame, bytes);
    const pending = saved.value.pending orelse return error.MissingArchivedCapsule;
    const capsule = try kosmos.Capsule.read(frame, try reader.object(frame, pending.capsule, null));
    if (capsule.record.outer_revision != position) return error.StaleControllerArchive;
}

test "controller microprogress exports a peer's latest capsule without a placement cut" {
    try controllerBoundary(.checkpoint, true, 1, 1);
}

test "controller microprogress freezes the latest peer capsule through close" {
    try controllerBoundary(.placement, true, 1, 1);
}

test "controller microprogress retires a peer that already retained its live capsule" {
    try controllerBoundary(.retained, true, 1, 1);
}

test "controller microprogress rejects a cut preceding a peer's physical progress" {
    try controllerBoundary(.stale, true, 1, 1);
}

test "controller microprogress exports and freezes fresh progress on the same service" {
    try controllerBoundary(.checkpoint, false, 1, 1);
    try controllerBoundary(.placement, false, 1, 1);
}

test "pure recovery interrupts queued work when its issuer closes before a peer pumps" {
    try queuedRecoveryRetirement(.{});
}

test "pure recovery interrupts queued work when its issuer parks" {
    try queuedRecoveryRetirement(.{ .park = true });
}

test "pure recovery survives close of the peer that requested prior cancellation" {
    try queuedRecoveryRetirement(.{ .retire_peer = true });
}

test "pure recovery survives park of the peer that requested prior cancellation" {
    try queuedRecoveryRetirement(.{ .retire_peer = true, .park = true });
}

test "pure recovery survives peer close with an equal owner epoch" {
    try queuedRecoveryRetirement(.{ .same_epoch = true, .retire_peer = true });
}

test "pure recovery survives peer park with an equal owner epoch" {
    try queuedRecoveryRetirement(.{ .same_epoch = true, .retire_peer = true, .park = true });
}

test "pure recovery dispatch stays with the issuer despite an equal peer epoch" {
    try queuedRecoveryRetirement(.{
        .same_epoch = true,
        .retire_peer = true,
        .pump_first = true,
    });
}

test "pure recovery interrupts on issuer retirement despite an equal peer epoch" {
    try queuedRecoveryRetirement(.{ .same_epoch = true, .replay_first = true });
}

const RecoveryEpoch = struct {
    table: std.Io.VTable = undefined,

    threadlocal var next: ?[32]u8 = null;

    fn draw(userdata: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
        if (next) |id| {
            if (bytes.len == id.len) {
                @memcpy(bytes, &id);
                next = null;
                return;
            }
        }
        return std.testing.io.vtable.randomSecure(userdata, bytes);
    }

    fn open(
        self: *RecoveryEpoch,
        fixture: *PureRecoveryFixture,
        epoch: [32]u8,
        profile: native.tasks.Profile,
    ) !native.tasks.Service(FairTypes) {
        var io = fixture.io;
        self.table = io.vtable.*;
        io.vtable = &self.table;
        self.table.randomSecure = draw;
        defer self.table.randomSecure = fixture.io.vtable.randomSecure;
        next = epoch;
        defer next = null;
        var service = try native.tasks.Service(FairTypes).init(
            fixture.a,
            io,
            &fixture.namespace,
            fixture.assets,
            &fixture.application,
            fixture.handlers,
            profile,
        );
        errdefer expectCleanup(service.close(fixture.frame));
        try std.testing.expect(next == null);
        return service;
    }
};

fn queuedRecoveryRetirement(options: struct {
    same_epoch: bool = false,
    retire_peer: bool = false,
    park: bool = false,
    pump_first: bool = false,
    replay_first: bool = false,
}) !void {
    var fixture: PureRecoveryFixture = .{ .scenario = .prior_cancel };
    defer fixture.deinit();
    try fixture.prepare();
    var epoch: RecoveryEpoch = .{};
    var peer = if (options.same_epoch)
        try epoch.open(&fixture, fixture.service.owner_epoch, fixture.profile)
    else
        try fixture.openService(false);
    var peer_live = true;
    defer if (peer_live) expectCleanup(peer.close(fixture.frame));
    const cancellation = try peer.requestCancel(
        fixture.frame,
        "prior-cancel",
        fixture.original.task,
        "settle then cancel",
    );
    try std.testing.expect(!cancellation.replayed);
    try fixture.admit();
    try std.testing.expectEqual(cancellation.receipt.revision, fixture.expected_revision);
    if (options.pump_first) try pumpRecoveryPeer(&peer, fixture.frame);
    if (options.replay_first) try replayQueuedRecovery(&fixture, &peer);
    const retiring = if (options.retire_peer) &peer else &fixture.service;
    if (options.park) {
        try retiring.park(fixture.frame);
    } else {
        try retiring.close(fixture.frame);
        if (options.retire_peer) peer_live = false else fixture.service_live = false;
    }
    if (options.retire_peer) return finishQueuedRecovery(&fixture);
    try pumpRecoveryPeer(&peer, fixture.frame);
    var stopped = try peer.reconciliation(
        fixture.frame,
        fixture.original.task,
        fixture.admitted.receipt.reconciliation.?,
    );
    defer stopped.deinit();
    try std.testing.expectEqual(.unresolved, std.meta.activeTag(stopped.value.outcome));
    try std.testing.expectEqual(.interrupted, stopped.value.outcome.unresolved);
    try std.testing.expectEqual(.none, stopped.value.provenance);
    var task = try peer.task(fixture.frame, fixture.original.task);
    defer task.deinit();
    try std.testing.expectEqual(.unknown, try peer.status(fixture.frame, task.value));
    try std.testing.expect(task.value.cancellation != null and !task.value.cancellation_applied);
    try replayQueuedRecovery(&fixture, &peer);
    try pumpRecoveryPeer(&peer, fixture.frame);
    try std.testing.expectEqual(0, PureRecoveryFixture.Pure.derivations.load(.acquire));
    _ = try fixture.namespace.store.auditRetention(
        fixture.handlers,
        fixture.application.image_identity,
    );
}

fn pumpRecoveryPeer(peer: *native.tasks.Service(FairTypes), frame: std.mem.Allocator) !void {
    for (0..8) |_| switch (try peer.pump(frame)) {
        .idle => return,
        .work => |work| {
            try peer.notSent(frame, work);
            return error.UnexpectedPeerDispatch;
        },
        .progressed, .waiting => {},
    };
    return error.RecoveryPeerDidNotQuiesce;
}

fn replayQueuedRecovery(
    fixture: *PureRecoveryFixture,
    peer: *native.tasks.Service(FairTypes),
) !void {
    const replay = try peer.reconcile(
        fixture.frame,
        "pure-recover",
        fixture.original.task,
        fixture.expected_revision,
        fixture.original.occurrence,
        fixture.original.attempt,
        .rederive,
    );
    try std.testing.expect(replay.replayed);
    try std.testing.expectEqualDeep(fixture.admitted.receipt, replay.receipt);
}

fn finishQueuedRecovery(fixture: *PureRecoveryFixture) !void {
    for (0..8) |_| {
        const step = try fixture.service.pump(fixture.frame);
        if (step != .work) continue;
        fixture.work = step.work;
        errdefer if ((!fixture.worker_started or fixture.worker_releasable) and
            fixture.service.holdsAttempt(fixture.work))
            expectCleanup(fixture.service.notSent(fixture.frame, fixture.work));
        try std.testing.expect(fixture.work.recovery != null);
        try std.testing.expectEqualDeep(
            fixture.admitted.receipt.reconciliation.?,
            fixture.work.recovery.?.id,
        );
        try std.testing.expect(!try fixture.service.shouldCancelWork(fixture.work));
        fixture.worker = try native.testing.Worker.init(fixture.a, fixture.io);
        fixture.worker_live = true;
        try fixture.worker.start(fixture.work, &fixture.service, null);
        fixture.worker_started = true;
        try fixture.joinWorker();
        try std.testing.expect(!try fixture.settle());
        try fixture.success();
        try std.testing.expectEqual(1, PureRecoveryFixture.Pure.derivations.load(.acquire));
        return;
    }
    return error.MissingQueuedRecovery;
}

test "round robin progresses the queued yielder before a peer's answered question" {
    try QuestionOrder.run(.{});
}

test "round robin progresses a yielder queued before a peer presents a question" {
    try QuestionOrder.run(.{ .early = true, .replay = true });
}

test "round robin progresses after local presentation or an intervening scan" {
    try QuestionOrder.run(.{ .local = true, .replay = true });
    try QuestionOrder.run(.{ .scan = true });
}

const QuestionOrder = struct {
    local: bool = false,
    scan: bool = false,
    early: bool = false,
    replay: bool = false,

    fn run(options: QuestionOrder) !void {
        var fixture: FairSchedulingFixture = .{};
        defer fixture.deinit();
        try fixture.initAssets();
        try fixture.initHandlers();
        try fixture.initOwner();
        const frame = fixture.frame;
        const service = &fixture.service;
        const id = (try service.submit(frame, "question", 2)).receipt.task;
        var peer = if (options.local) null else try peerService(&fixture);
        defer if (peer) |*other| expectCleanup(other.close(frame));
        const presenter = if (peer) |*other| other else service;
        if (peer != null) {
            var current = try presenter.task(frame, id);
            defer current.deinit();
            _ = try presenter.resumeTask(frame, "present", id, current.value.revision);
        }
        const early = if (options.early) try service.submit(frame, "yielder", 0) else null;
        for (0..8) |_| switch (try presenter.pump(frame)) {
            .progressed => continue,
            .waiting => break,
            else => return error.MissingQuestion,
        } else return error.MissingQuestion;
        var pending = try service.pendingQuestion(frame, id) orelse return error.MissingQuestion;
        defer pending.deinit();
        if (options.scan) try std.testing.expect(try service.pump(frame) != .work);
        const yielder = early orelse try service.submit(frame, "yielder", 0);
        const y = yielder.receipt.task;
        var waiting = try service.task(frame, id);
        defer waiting.deinit();
        try std.testing.expectEqual(.waiting_input, try service.status(frame, waiting.value));
        const before = try execution(&fixture, y);
        const admission = try answer(&fixture, pending.value);
        try std.testing.expect(!admission.replayed);
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        try std.testing.expectEqual(before + 1, try execution(&fixture, y));
        try std.testing.expectEqual(waiting.value.execution_revision, try execution(&fixture, id));
        if (options.replay) {
            const repeated = try answer(&fixture, pending.value);
            try std.testing.expect(repeated.replayed);
            try std.testing.expect(contracts.eql(admission.receipt, repeated.receipt));
        }
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        try std.testing.expectEqual(before + 1, try execution(&fixture, y));
        var answered = try service.task(frame, id);
        defer answered.deinit();
        const expected = waiting.value.execution_revision + 1;
        try std.testing.expectEqual(expected, answered.value.execution_revision);
        try std.testing.expectEqual(.completed, answered.value.outcome_kind);
    }

    fn execution(fixture: *FairSchedulingFixture, id: [16]u8) !u64 {
        var task = try fixture.service.task(fixture.frame, id);
        defer task.deinit();
        return task.value.execution_revision;
    }

    fn answer(
        fixture: *FairSchedulingFixture,
        question: native.testing.state.Question,
    ) !native.tasks.Admission {
        return fixture.service.respond(
            fixture.frame,
            "answer",
            question.task,
            question.id,
            question.revision,
            question.request_digest,
            "fair.answer.v1",
            .{ .number_string = "73" },
        );
    }
};

test "round robin progresses the yielder before cancellation after a held worker scan" {
    try HeldWorkerOrder.run(.{ .cancel = true, .scan = true });
}

test "round robin progresses the yielder before a capture from a retired peer" {
    try HeldWorkerOrder.run(.{ .peer = true });
}

test "round robin progresses the yielder before an explicitly resumed capture" {
    try HeldWorkerOrder.run(.{ .peer = true, .readmit = true });
}

test "round robin progresses held workers in settlement order" {
    try HeldWorkerOrder.run(.{ .cancel = true });
    try HeldWorkerOrder.run(.{});
    try HeldWorkerOrder.run(.{ .peer = true, .late = true });
}

const HeldWorkerOrder = struct {
    peer: bool = false,
    cancel: bool = false,
    scan: bool = false,
    late: bool = false,
    readmit: bool = false,

    fn run(options: HeldWorkerOrder) !void {
        var fixture: FairSchedulingFixture = .{};
        defer fixture.deinit();
        try fixture.initAssets();
        try fixture.initHandlers();
        try fixture.initOwner();
        const frame = fixture.frame;
        const service = &fixture.service;
        const id = (try service.submit(frame, "leaf", 1)).receipt.task;
        const early = try options.settle(&fixture, id);
        if (options.readmit) {
            var current = try service.task(frame, id);
            defer current.deinit();
            _ = try service.resumeTask(frame, "resume", id, current.value.revision);
        }
        const admission = early orelse try service.submit(frame, "yielder", 0);
        const y = admission.receipt.task;
        const pending = try fairOccurrence(&fixture, id);
        try std.testing.expect(if (options.cancel)
            pending.state == .not_sent
        else
            pending.state == .captured);
        const first: u64 = @intFromBool(!options.late);
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        try std.testing.expectEqual(first, try QuestionOrder.execution(&fixture, y));
        if (!options.late) {
            const same = try fairOccurrenceRecord(&fixture, id, pending.id);
            try std.testing.expectEqualDeep(pending, same);
        }
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        try std.testing.expectEqual(1, try QuestionOrder.execution(&fixture, y));
        const next = try fairOccurrenceRecord(&fixture, id, pending.id);
        if (options.cancel) {
            try std.testing.expect(next.state == .admitted and next.state.admitted == .cancelled);
        } else {
            try std.testing.expect(next.state == .settled_reply);
            for (0..2) |_| {
                if ((try fairOccurrenceRecord(&fixture, id, pending.id)).state == .admitted) break;
                try std.testing.expectEqual(.progressed, try service.pump(frame));
            }
            try expectConsumedReply(&fixture, id, next);
        }
        var done = try service.task(frame, id);
        defer done.deinit();
        try std.testing.expect(if (options.cancel)
            done.value.outcome_kind == .cancelled
        else
            done.value.outcome_kind == .completed);
    }

    fn settle(
        options: HeldWorkerOrder,
        fixture: *FairSchedulingFixture,
        id: [16]u8,
    ) !?native.tasks.Admission {
        const frame = fixture.frame;
        const service = &fixture.service;
        var other = if (options.peer) try peerService(fixture) else null;
        defer if (other) |*owner| expectCleanup(owner.close(frame));
        const issuer = if (other) |*owner| owner else service;
        if (options.peer) {
            var current = try issuer.task(frame, id);
            defer current.deinit();
            _ = try issuer.resumeTask(frame, "peer", id, current.value.revision);
        }
        try std.testing.expectEqual(.progressed, try issuer.pump(frame));
        const work = switch (try issuer.pump(frame)) {
            .work => |held| held,
            else => return error.DispatchNotReached,
        };
        errdefer if (issuer.holdsAttempt(work)) expectCleanup(issuer.notSent(frame, work));
        try std.testing.expectEqual(id, work.task);
        if (options.cancel) _ = try service.requestCancel(frame, "cancel", id, "stop");
        if (options.scan) try std.testing.expectEqual(.idle, try service.pump(frame));
        try std.testing.expectEqual(options.cancel, try issuer.shouldCancelWork(work));
        const early = if (options.late) null else try service.submit(frame, "yielder", 0);
        if (options.cancel) {
            try issuer.notSent(frame, work);
        } else {
            const raw = try protean.contracts.encodeOwned(u32, frame, 99);
            try issuer.acquire(frame, work, raw);
        }
        return early;
    }
};

test "pure recovery rejoins behind work admitted before the reply" {
    try recoveredTurnOrder(.{});
    try recoveredTurnOrder(.{ .cancel = true, .scan = true, .replay = true });
}

test "pure recovery precedes work admitted after the reply" {
    try recoveredTurnOrder(.{ .late = true });
}

fn recoveredTurnOrder(options: struct {
    cancel: bool = false,
    scan: bool = false,
    late: bool = false,
    replay: bool = false,
}) !void {
    var fixture: PureRecoveryFixture = .{
        .scenario = if (options.cancel) .prior_cancel else .valid,
    };
    defer fixture.deinit();
    try fixture.prepare();
    try fixture.admit();
    try fixture.startWorker();
    try fixture.joinWorker();
    const service = &fixture.service;
    const a = fixture.frame;
    if (options.scan) try std.testing.expectEqual(.idle, try service.pump(a));
    if (options.late) try std.testing.expect(!try fixture.settle());
    const id = (try service.submit(a, "recovery-yielder", 0)).receipt.task;
    var before = try service.task(a, id);
    defer before.deinit();
    if (!options.late) try std.testing.expect(!try fixture.settle());
    if (options.replay) try replayQueuedRecovery(&fixture, service);
    try std.testing.expectEqual(.progressed, try service.pump(a));
    var after = try service.task(a, id);
    defer after.deinit();
    const expected = before.value.execution_revision + @as(u64, @intFromBool(!options.late));
    try std.testing.expectEqual(expected, after.value.execution_revision);
    try fixture.success();
}

test "pure recovery interrupts orphaned work despite reuse of its issuer epoch" {
    try restartRecovery(.{ .repeat = true });
}

test "pure recovery permits a new attempt after the first opener leaves or differs" {
    try restartRecovery(.{ .repeat = true, .close = true });
    try restartRecovery(.{ .dispatch = true, .tenant = true });
}

fn restartRecovery(options: struct {
    repeat: bool = false,
    close: bool = false,
    tenant: bool = false,
    dispatch: bool = false,
}) !void {
    var replacement: RecoveryEpoch = .{};
    var fixture: PureRecoveryFixture = .{ .scenario = .valid };
    defer fixture.deinit();
    try fixture.prepare();
    try fixture.admit();
    const a = fixture.frame;
    const task = fixture.original.task;
    const issuer = fixture.service.owner_epoch;
    if (options.dispatch) {
        const work = (try fixture.service.pump(a)).work;
        try std.testing.expectError(
            error.StorageUnavailable,
            fixture.service.completeWork(a, work, .{ .failure = error.StorageUnavailable }),
        );
    } else fixture.namespace.fence();
    try fixture.closeOwner();
    fixture.namespace = try native.Namespace.open(fixture.a, fixture.io, fixture.path);
    fixture.namespace_live = true;
    var profile = fixture.profile;
    if (options.tenant) {
        profile.authority.tenant = "other";
    } else profile.authority.principal = "other";
    var epoch = issuer;
    if (!options.repeat) epoch[0] ^= 1;
    var first: RecoveryEpoch = .{};
    var peer = try first.open(&fixture, epoch, profile);
    var live = true;
    defer if (live) expectCleanup(peer.close(a));
    try std.testing.expectError(error.Denied, peer.task(a, task));
    if (options.close) {
        try peer.close(a);
        live = false;
    }
    epoch[0] ^= 2;
    fixture.service = try replacement.open(&fixture, epoch, fixture.profile);
    fixture.service_live = true;
    try fixture.expectInterrupted();
    var current = try fixture.service.task(a, task);
    defer current.deinit();
    fixture.admitted = try fixture.service.reconcile(
        a,
        "renew-recovery",
        task,
        current.value.revision,
        fixture.original.occurrence,
        fixture.original.attempt,
        .rederive,
    );
    try std.testing.expect(!fixture.admitted.replayed);
    try finishQueuedRecovery(&fixture);
}

const ScheduleHistory = @import("lifecycle_history.zig");

const SchedulingModel = struct {
    const Service = native.tasks.Service(FairTypes);
    const Owners = [2]*Service;
    const Root = struct {
        id: [16]u8,
        kind: enum { yielding, waiting, answered, completed },
        cuts: u64 = 0,
        claimed: [2]bool = @splat(false),
        ticket: [2]u16 = @splat(0),
    };
    const Action = struct {
        actor: usize,
        op: enum { pump, park, submit, resume_task, answer, message },
        index: usize = 0,
    };

    roots: [4]Root = undefined,
    count: usize = 0,
    clock: u16 = 0,
    parked: bool = false,

    fn head(self: *SchedulingModel, actor: usize) ?*Root {
        var first: ?*Root = null;
        for (self.roots[0..self.count]) |*root| {
            const stamp = root.ticket[actor];
            if (stamp != 0 and (first == null or stamp < first.?.ticket[actor])) first = root;
        }
        return first;
    }

    fn choose(self: *SchedulingModel, tape: *ScheduleHistory.Tape) !Action {
        var options: [2 * (self.roots.len + 4)]Action = undefined;
        var n: usize = 0;
        for (0..2) |actor| {
            if (self.head(actor) != null) {
                options[n] = .{ .op = .pump, .actor = actor };
                n += 1;
                if (actor == 0 and !self.parked) {
                    options[n] = .{ .op = .park, .actor = actor };
                    n += 1;
                }
            }
            if (self.count < self.roots.len) {
                options[n] = .{ .op = .submit, .actor = actor };
                n += 1;
            }
            for (self.roots[0..self.count], 0..) |root, index| {
                switch (root.kind) {
                    .completed => continue,
                    .waiting => {
                        options[n] = .{ .op = .message, .actor = actor, .index = index };
                        n += 1;
                        options[n] = .{ .op = .answer, .actor = actor, .index = index };
                    },
                    .yielding, .answered => {
                        if (root.ticket[actor] != 0) continue;
                        if (root.kind == .answered and root.ticket[1 - actor] != 0) continue;
                        options[n] = .{ .op = .resume_task, .actor = actor, .index = index };
                    },
                }
                n += 1;
            }
        }
        return options[try tape.choose(n)];
    }

    fn run(self: *SchedulingModel, a: std.mem.Allocator, owners: Owners, action: Action) !void {
        const actor = action.actor;
        const service = owners[actor];
        self.clock += 1;
        const operation = try std.fmt.allocPrint(a, "turn-{d}", .{self.clock});
        switch (action.op) {
            .submit => {
                const admitted = try service.submit(a, operation, 0);
                const root = &self.roots[self.count];
                root.* = .{ .id = admitted.receipt.task, .kind = .yielding };
                root.claimed[actor] = true;
                root.ticket[actor] = self.clock;
                self.count += 1;
            },
            .resume_task => {
                const root = &self.roots[action.index];
                var row = try service.task(a, root.id);
                defer row.deinit();
                _ = try service.resumeTask(a, operation, root.id, row.value.revision);
                root.claimed[actor] = true;
                root.ticket[actor] = self.clock;
            },
            .message => {
                _ = try service.message(a, operation, self.roots[action.index].id, self.clock);
            },
            .answer => {
                const root = &self.roots[action.index];
                var q = (try service.pendingQuestion(a, root.id)) orelse return error.LostQuestion;
                defer q.deinit();
                _ = try service.respond(
                    a,
                    operation,
                    root.id,
                    q.value.id,
                    q.value.revision,
                    q.value.request_digest,
                    "fair.answer.v1",
                    .{ .number_string = "73" },
                );
                root.kind = .answered;
                root.claimed[actor] = true;
                root.ticket[actor] = self.clock;
            },
            .park => {
                try service.park(a);
                self.parked = true;
                for (self.roots[0..self.count]) |*root| {
                    if (root.claimed[actor]) root.ticket = @splat(0);
                }
            },
            .pump => {
                if (self.head(actor)) |root| {
                    try std.testing.expectEqual(.progressed, try service.pump(a));
                    root.cuts += 1;
                    if (root.kind == .answered) root.kind = .completed;
                    root.ticket[actor] = if (root.kind == .completed) 0 else self.clock;
                } else try std.testing.expectEqual(.idle, try service.pump(a));
            },
        }
        try self.observe(a, owners);
    }

    fn observe(self: *SchedulingModel, a: std.mem.Allocator, owners: Owners) !void {
        for (self.roots[0..self.count]) |root| {
            var task = try owners[0].task(a, root.id);
            defer task.deinit();
            try std.testing.expectEqual(root.cuts, task.value.execution_revision);
            const kind = task.value.outcome_kind;
            switch (root.kind) {
                .yielding => {
                    const expected: @TypeOf(kind) = if (root.cuts == 0) .progressed else .yielded;
                    try std.testing.expectEqual(expected, kind);
                },
                .waiting, .answered => try std.testing.expectEqual(.requested, kind),
                .completed => try std.testing.expectEqual(.completed, kind),
            }
            for (owners, 0..) |service, actor| {
                const status = try service.status(a, task.value);
                switch (root.kind) {
                    .waiting => try std.testing.expectEqual(.waiting_input, status),
                    .completed => try std.testing.expectEqual(.completed, status),
                    else => if (root.ticket[actor] == 0)
                        try std.testing.expectEqual(.parked, status)
                    else
                        try std.testing.expect(status == .queued or status == .running),
                }
            }
        }
    }

    fn progress(self: *SchedulingModel, a: std.mem.Allocator, owners: Owners) !void {
        for (self.roots[0..self.count], 0..) |root, i| {
            if (root.kind == .completed or root.ticket[0] != 0 or root.ticket[1] != 0) continue;
            try self.run(a, owners, .{
                .op = if (root.kind == .waiting) .answer else .resume_task,
                .index = i,
                .actor = i % 2,
            });
        }
        for (owners, 0..) |_, actor| {
            var turns: usize = 0;
            for (self.roots[0..self.count]) |root| turns += @intFromBool(root.ticket[actor] != 0);
            for (0..@max(turns, 1)) |_| try self.run(a, owners, .{ .op = .pump, .actor = actor });
        }
        try std.testing.expectEqual(.completed, self.roots[0].kind);
    }
};

fn queueHistory(tape: *ScheduleHistory.Tape, steps: u8) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const a = fixture.frame;
    var model: SchedulingModel = .{};
    for (0..2) |round| {
        if (round == 1) {
            try sessionPublicationReopen(&fixture);
            for (model.roots[0..model.count]) |*root| {
                root.ticket = @splat(0);
                root.claimed = @splat(false);
            }
            model.parked = false;
        }
        var peer = try peerService(&fixture);
        defer expectCleanup(peer.close(a));
        const owners: SchedulingModel.Owners = .{ &fixture.service, &peer };
        if (round == 0) {
            const sender = owners[try tape.choose(2)];
            const admission = try sender.submit(a, "question", 2);
            if (sender != &peer) {
                const id = admission.receipt.task;
                var row = try peer.task(a, id);
                defer row.deinit();
                _ = try peer.resumeTask(a, "present", id, row.value.revision);
            }
            try std.testing.expectEqual(.progressed, try peer.pump(a));
            try std.testing.expectEqual(.waiting, try peer.pump(a));
            model.roots[0] = .{ .id = admission.receipt.task, .kind = .waiting, .cuts = 1 };
            model.roots[0].claimed = .{ sender != &peer, true };
            model.count = 1;
            try model.run(a, owners, .{ .op = .submit, .actor = 0 });
            try model.run(a, owners, .{ .op = .submit, .actor = 1 });
            try model.run(a, owners, .{ .op = .resume_task, .actor = 1, .index = 1 });
        } else {
            const replay = try peer.submit(a, "question", 2);
            try std.testing.expect(replay.replayed);
            try std.testing.expectEqual(model.roots[0].id, replay.receipt.task);
            for (0..2) |actor| try model.run(a, owners, .{ .op = .pump, .actor = actor });
        }
        const count = if (round == 0) steps / 2 else steps - steps / 2;
        for (0..count) |_| try model.run(a, owners, try model.choose(tape));
        if (round == 0) {
            if (!model.parked) try model.run(a, owners, .{ .op = .park, .actor = 0 });
            try model.run(a, owners, .{ .op = .pump, .actor = 1 });
        } else try model.progress(a, owners);
    }
}

test "round robin progresses shared yields and answered questions across restart" {
    try ScheduleHistory.check(queueHistory, .queue, 18, &.{ 810024, 810031, 41 });
}

test "T-m6 E6 F13 F15 F16 archive rejects equal floor, guest_cut, and unbound stamp" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const lives = try s6bLives(&fixture);
    var walk: S6bWalk = try .of(&fixture, lives.id);
    const prior = try walk.at(lives.before[2]);
    var equal_floor = try walk.at(lives.after.capsule);
    equal_floor.origin = prior.revision;
    const after_rec = try walk.record(lives.after.capsule);
    try std.testing.expect(!try S6bWalk.Refusals.later(
        walk.service,
        walk.frame,
        equal_floor,
        after_rec,
        prior,
    ));
    const store = &fixture.namespace.store;
    const bytes = try store.object(walk.frame, lives.before[2], null);
    var env = try contracts.decodeOwned(kosmos.Capsule.Envelope, walk.frame, bytes);
    defer env.deinit();
    env.value.record.kind = .guest_cut;
    const guest_bytes = try contracts.encodeOwned(kosmos.Capsule.Envelope, walk.frame, env.value);
    try store.begin();
    defer store.rollback();
    const guest_ref = try store.putObject(guest_bytes);
    try fixture.namespace.commit("test.e6-f15-guest-cut");
    var guest_at = prior;
    guest_at.capsule = guest_ref;
    var row = walk.row;
    row.pending = null;
    try std.testing.expectError(error.InvalidArchive, S6bWalk.Refusals.stampAdmitted(
        walk.service,
        walk.frame,
        walk.parent,
        .{ .root = &row },
        null,
        guest_at,
    ));
    var pending_row = walk.row;
    pending_row.pending = lives.after;
    try std.testing.expectError(error.InvalidArchive, S6bWalk.Refusals.stampAdmitted(
        walk.service,
        walk.frame,
        walk.parent,
        .{ .root = &pending_row },
        null,
        prior,
    ));
}

test "T-m6 E6 F19 rootCut rejects forged bare cut.cancel=false on awaiting occurrence" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const a = fixture.frame;
    const service = &fixture.service;
    const id = (try service.submit(a, "e6-f19-root", 2)).receipt.task;
    try std.testing.expectEqual(.progressed, try service.pump(a));
    try std.testing.expectEqual(.waiting, try service.pump(a));
    try std.testing.expect((try service.task(a, id)).value.current_occurrence != null);
    _ = try service.requestCancel(a, "e6-f19-cancel", id, "stop");
    evaluator.refusals = .{ .cause = .producer, .times = 1 };
    defer evaluator.refusals = .{};
    for (0..4) |_| {
        _ = try service.pump(a);
        if (evaluator.refusals.fired != 0) break;
    }
    try std.testing.expectEqual(@as(u32, 1), evaluator.refusals.fired);
    const store = &fixture.namespace.store;
    const RootOp = native.testing.state.RootOperation;
    var root = try rootRow(&fixture.namespace, a, id);
    try std.testing.expect(root.pending == null and root.cut != null and root.cut.?.cancel);
    root.cut.?.cancel = false;
    try store.begin();
    defer store.rollback();
    try store.putTurnRecord(RootOp, "root_operation", root.id, id, root);
    var q = try store.database.prepare(
        "SELECT e.seq, o.body FROM events e JOIN objects o ON o.digest = e.body " ++
            "WHERE e.task=? ORDER BY e.seq DESC LIMIT 1",
        &.{.{ .blob = &id }},
    );
    defer q.deinit();
    try std.testing.expectEqual(.row, try q.step());
    const seq = try q.integer(0);
    var ev = try contracts.decodeOwned(native.testing.state.Event, a, try q.bytes(1));
    defer ev.deinit();
    const pubs = try a.dupe(
        native.testing.state.SubjectPublication,
        ev.value.subject_publications.items,
    );
    for (pubs) |*item| {
        if (item.* == .root) item.root.observation = try store.putObject(
            try contracts.encodeOwned(RootOp, a, root),
        );
    }
    ev.value.subject_publications = .{ .items = pubs };
    const new_ev_ref = try store.putObject(
        try contracts.encodeOwned(native.testing.state.Event, a, ev.value),
    );
    var upd = try store.database.prepare(
        "UPDATE events SET body=? WHERE task=? AND seq=?",
        &.{ .{ .blob = &new_ev_ref.digest }, .{ .blob = &id }, .{ .integer = seq } },
    );
    defer upd.deinit();
    _ = try upd.step();
    try fixture.namespace.commit("test.e6-f19-tamper");
    try std.testing.expectError(error.InvalidArchive, service.validateWorkspace(a, id));
}

test "T-m6 E7 F12 validateAbandonedRoot rejects non-zero reply quantum with null cut" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const lives = try s6bLives(&fixture);
    const a = fixture.frame;
    const service = &fixture.service;
    const store = &fixture.namespace.store;
    const id = lives.id;
    const State = native.testing.state;
    const Occ = native.testing.occurrence.Occurrence;
    const Control = @import("horos_data").invocation.Control;
    var parent = (try service.task(a, id)).value;
    var root = try rootRow(&fixture.namespace, a, id);
    const occ_id: [32]u8 = @splat(0x7c);
    const ctl_bytes = try contracts.encodeOwned(Control, a, .resume_yield);
    {
        try store.begin();
        defer store.rollback();
        const stored = try store.putObject("reply");
        const occ_bytes = try contracts.encodeOwned(Occ, a, .{
            .id = occ_id,
            .task = id,
            .request = @splat(1),
            .request_object = stored,
            .state = .{ .settled_reply = .{ .attempt = @splat(2), .reply = stored.digest } },
        });
        const occ_ref = try store.putObject(occ_bytes);
        try store.database.run("INSERT INTO records VALUES('occurrence',?,?,?)", &.{
            .{ .blob = &occ_id }, .{ .blob = &id }, .{ .blob = &occ_ref.digest },
        });
        parent.revision += 1;
        parent.current_occurrence = occ_id;
        parent.cancellation = .{ .bytes = "stop" };
        parent.cancellation_applied = false;
        try store.putTask(parent, parent.revision - 1);
        root.cut = null;
        root.pending = lives.after;
        root.pending.?.guest_quantum = 1;
        root.pending.?.control = try store.putObject(ctl_bytes);
        try store.putTurnRecord(State.RootOperation, "root_operation", root.id, id, root);
        try fixture.namespace.commit("test.e7-f12-seed");
    }
    const Controller = native.testing.controller_state.Operations(
        FairTypes,
        native.tasks.Service(FairTypes),
    );
    try std.testing.expectError(
        error.InvalidArchive,
        Controller.validateAbandonedRoot(service, a, parent),
    );
    {
        try store.begin();
        defer store.rollback();
        root.cut = .{ .premises = @splat(5), .class = null };
        try store.putTurnRecord(State.RootOperation, "root_operation", root.id, id, root);
        try fixture.namespace.commit("test.e7-f12-null-class");
    }
    try std.testing.expectError(
        error.InvalidArchive,
        Controller.validateAbandonedRoot(service, a, parent),
    );
}

test "T-m6 E7 F14 rootCut rejects forged bare cut.cancel=true on settled reply" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    try fixture.initAssets();
    try fixture.initHandlers();
    try fixture.initOwner();
    const a = fixture.frame;
    const service = &fixture.service;
    const id = (try service.submit(a, "e7-f14-root", 2)).receipt.task;
    try std.testing.expectEqual(.progressed, try service.pump(a));
    try std.testing.expectEqual(.waiting, try service.pump(a));
    var pending = (try service.pendingQuestion(a, id)).?;
    defer pending.deinit();
    _ = try service.respond(
        a,
        "e7-f14-ans",
        id,
        pending.value.id,
        pending.value.revision,
        pending.value.request_digest,
        "fair.answer.v1",
        .{ .number_string = "42" },
    );
    _ = try service.requestCancel(a, "e7-f14-cancel", id, "stop");
    evaluator.refusals = .{ .cause = .producer, .times = 1 };
    defer evaluator.refusals = .{};
    for (0..4) |_| {
        _ = try service.pump(a);
        if (evaluator.refusals.fired != 0) break;
    }
    try std.testing.expectEqual(@as(u32, 1), evaluator.refusals.fired);
    try service.validateWorkspace(a, id);
    const store = &fixture.namespace.store;
    const RootOp = native.testing.state.RootOperation;
    var root = try rootRow(&fixture.namespace, a, id);
    try std.testing.expect(root.pending == null and root.cut != null and !root.cut.?.cancel);
    root.cut.?.cancel = true;
    try store.begin();
    defer store.rollback();
    try store.putTurnRecord(RootOp, "root_operation", root.id, id, root);
    var q = try store.database.prepare(
        "SELECT e.seq, o.body FROM events e JOIN objects o ON o.digest = e.body " ++
            "WHERE e.task=? ORDER BY e.seq DESC LIMIT 1",
        &.{.{ .blob = &id }},
    );
    defer q.deinit();
    try std.testing.expectEqual(.row, try q.step());
    const seq = try q.integer(0);
    var ev = try contracts.decodeOwned(native.testing.state.Event, a, try q.bytes(1));
    defer ev.deinit();
    const pubs = try a.dupe(
        native.testing.state.SubjectPublication,
        ev.value.subject_publications.items,
    );
    for (pubs) |*item| {
        if (item.* == .root) item.root.observation = try store.putObject(
            try contracts.encodeOwned(RootOp, a, root),
        );
    }
    ev.value.subject_publications = .{ .items = pubs };
    const new_ev_ref = try store.putObject(
        try contracts.encodeOwned(native.testing.state.Event, a, ev.value),
    );
    try store.database.run("UPDATE events SET body=? WHERE task=? AND seq=?", &.{
        .{ .blob = &new_ev_ref.digest }, .{ .blob = &id }, .{ .integer = seq },
    });
    try fixture.namespace.commit("test.e7-f14-tamper");
    try std.testing.expectError(error.InvalidArchive, service.validateWorkspace(a, id));
}

fn e16RewriteAttempt(
    a: std.mem.Allocator,
    store: anytype,
    attempt: *native.testing.state.OpenAttempt,
    compiler: [32]u8,
) !native.certification.Pair {
    const raw = try store.object(a, attempt.record, null);
    defer a.free(raw);
    const copy = try a.dupe(u8, raw);
    defer a.free(copy);
    var reader: horos.data.wire.Reader = .{ .input = copy };
    const len = try reader.natural();
    _ = try reader.take(len);
    _ = try reader.fixed(u64);
    _ = try reader.fixed(u64);
    _ = try reader.take(32);
    try std.testing.expectEqual(@as(u64, 1), try reader.natural());
    _ = try reader.take(32);
    const off = reader.position;
    try std.testing.expectEqualSlices(u8, &attempt.compiler, copy[off..][0..32]);
    @memcpy(copy[off..][0..32], &compiler);
    attempt.compiler = compiler;
    const pair: native.certification.Pair = .{
        .artifact = attempt.artifact,
        .compiler = attempt.compiler,
        .code = attempt.code,
    };
    try std.testing.expect(evaluator.matchAttemptRecord(copy, attempt.key, pair));
    attempt.record = try store.putObject(copy);
    return pair;
}

test "root cut refusal: E16 F10 unpaired cut refusal clears prior transient pair" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    fixture.submitted = try service.submit(frame, "e16-f10", 10);
    const id = fixture.submitted.receipt.task;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = std.math.maxInt(u32) };
    const first = try settleRefusal(&fixture, id);
    clearInjections();
    try std.testing.expectEqual(.publication_refused, first.blocker.?);
    const row1 = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expectEqual(null, row1.pending);
    try std.testing.expectEqual(.transient, row1.cut.?.class.?);
    const p1 = row1.cut.?.pair orelse return error.MissingCutPair;
    try reopenOnHome(&fixture, .direct);
    _ = try service.resumeTask(frame, "e16-f10-reopen", id, first.revision);
    evaluator.refusals = .{ .cause = .oversize, .times = 1 };
    const second = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(@as(u32, 1), evaluator.refusals.fired);
    clearInjections();
    try std.testing.expectEqual(.publication_refused, second.blocker.?);
    const row2 = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expectEqual(null, row2.pending);
    try std.testing.expectEqual(.deterministic, row2.cut.?.class.?);
    try std.testing.expectEqual(null, row2.cut.?.pair);
    try fencePair(&fixture, .{
        .artifact = p1.artifact,
        .compiler = p1.compiler,
        .code = p1.code,
    });
    try std.testing.expectError(
        error.PublicationRefused,
        service.resumeTask(frame, "e16-f10-no-lift", id, second.revision),
    );
    try service.validateWorkspace(frame, id);
}

fn s6cLiveDropRootRestart(discard: bool) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    var row = try rootRow(&fixture.namespace, frame, id);
    const armed_key = row.pending.?.attempt.?.key;
    try std.testing.expectEqual(null, row.pending.?.omission);
    const pair1 = blk: {
        const store = &fixture.namespace.store;
        try store.begin();
        defer store.rollback();
        const rewritten =
            try e16RewriteAttempt(frame, store, &row.pending.?.attempt.?, @splat(0x5c));
        const RootOp = native.testing.state.RootOperation;
        try store.putTurnRecord(RootOp, "root_operation", row.id, id, row);
        try fixture.namespace.commit("test.e16-f2-root-pair");
        break :blk rewritten;
    };
    try resumeParked(service, frame, id);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 1, .site = .pump };
    try s6cFencePublication(&fixture, id, pair1);
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    clearInjections();
    const kept = try rootRow(&fixture.namespace, frame, id);
    const pending = kept.pending orelse return error.MissingPendingTurn;
    try std.testing.expectEqual(null, pending.attempt);
    const dropped = (pending.omission orelse return error.MissingOmission).dropped orelse
        return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(armed_key, dropped.key);
    try std.testing.expect(dropped.bytes > 0);
    try std.testing.expectEqual(@as(usize, 0), (try s6cOmitted(&fixture, id)).rows);
    if (discard) {
        const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
        try Lifecycle.endActive(service, .discard);
        try restartOwner(&fixture);
        const recovered = try rootRow(&fixture.namespace, frame, id);
        try std.testing.expectEqualDeep(kept, recovered);
        const current = (try service.task(frame, id)).value;
        _ = try service.resumeTask(frame, "e16-f2-recover", id, current.revision);
    }
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(@as(u64, 1), settled.execution_revision);
    try std.testing.expectEqual(null, (try rootRow(&fixture.namespace, frame, id)).pending);
    const reported = try s6cOmitted(&fixture, id);
    try std.testing.expectEqual(@as(usize, 1), reported.rows);
    try std.testing.expectEqual(.publication, reported.outcome.?);
    try std.testing.expectEqualDeep(armed_key, reported.key.?);
    try std.testing.expectEqual(dropped.bytes, reported.bytes);
    try std.testing.expect(!contracts.eql(pair1, reported.pair.?));
    try workspace_test_support.expectKeyLinearity(service, frame);
    try service.validateWorkspace(frame, id);
}

test "root cut refusal: E16 F2 live drop after restore survives gate restart" {
    try s6cLiveDropRootRestart(false);
    try s6cLiveDropRootRestart(true);
}

const E16ResidualSeed = struct {
    task: [16]u8,
    residual: [32]u8,
    key: native.certification.Key,
    pair: native.certification.Pair,
};

const E16Fence = struct {
    var owner: ?*native.certification.Owner = null;
    var pair: ?native.certification.Pair = null;
    var fired = false;

    fn fence() anyerror!void {
        const current = owner orelse return;
        const target = pair orelse return;
        current.namespace.fences.committed.?.commit(target);
        current.probe.releasing = null;
        fired = true;
    }
};

fn e16ResidualRow(
    namespace: *native.Namespace,
    frame: std.mem.Allocator,
    task_id: [16]u8,
    residual_id: [32]u8,
) !native.testing.state.ControllerResidual {
    const Residual = native.testing.state.ControllerResidual;
    const bytes = (try namespace.store.recordBytes(
        frame,
        "controller_residual",
        residual_id,
        task_id,
    )).?;
    return (try protean.contracts.decodeOwned(Residual, frame, bytes)).value;
}

fn e16ResidualOmitted(
    fixture: *ControllerMicroprogressFixture,
    task_id: [16]u8,
    residual_id: [32]u8,
) !S6cOmitted {
    var found: S6cOmitted = .{};
    const kind = @backingInt(native.certification.Kind.overflow);
    for (try fixture.namespace.store.certifications(fixture.frame, kind)) |raw| {
        const row = std.mem.bytesToValue(native.certification.Overflow, raw);
        if (!contracts.eql(row.task, task_id) or row.has_work == 0 or
            !contracts.eql(row.work, residual_id)) continue;
        try std.testing.expect(row.bytes > 0);
        found.rows += 1;
        found.bytes = row.bytes;
        found.outcome = row.outcome;
        found.key = row.key;
        found.pair = row.pair.toPair();
    }
    return found;
}

fn e16CreateResidualRecords(
    fixture: *ControllerMicroprogressFixture,
    task_id: [16]u8,
    residual_id: [32]u8,
) ![32]u8 {
    const frame = fixture.frame;
    const store = &fixture.namespace.store;
    const task = (try fixture.service.task(frame, task_id)).value;
    const desc: native.workspace.ProgramArtifact = .{
        .source = task.image,
        .source_kind = .source_records,
        .construction_contract = .{ .bytes = "test" },
        .authoring_identity = fixture.application.image_identity,
        .image = task.image,
        .input_schema = task.input,
        .result_schema = task.input,
        .failure_schema = task.input,
        .controller = .{
            .contract = .{ .bytes = "test" },
            .private_input = .{ .bytes = "" },
            .carry = .{ .bytes = "" },
            .handoff_payload = .{ .bytes = "" },
            .imports = .{ .items = &.{} },
        },
    };
    const encoded = try contracts.encodeOwned(native.workspace.ProgramArtifact, frame, desc);
    try store.begin();
    defer store.rollback();
    const artifact_ref = try store.putObject(encoded);
    const custody_id = try native.workspace.custodyId(frame, task_id, artifact_ref.digest);
    const program: native.workspace.Program = .{
        .id = custody_id,
        .task = task_id,
        .artifact = artifact_ref,
        .description = desc,
    };
    const Program = native.workspace.Program;
    try store.createRecord(Program, "workspace_program", custody_id, task_id, program);
    const binding_id: [32]u8 = @splat(0x21);
    const Binding = native.testing.state.ControllerBinding;
    const binding: Binding = .{
        .id = binding_id,
        .task = task_id,
        .epoch = 1,
        .program = artifact_ref.digest,
        .image = task.image,
        .program_identity = fixture.application.image_identity,
        .predecessor = @splat(1),
    };
    try store.createRecord(Binding, "controller_binding", binding_id, task_id, binding);
    const Residual = native.testing.state.ControllerResidual;
    const residual: Residual = .{
        .id = residual_id,
        .task = task_id,
        .controller = binding_id,
        .succession = @splat(0x23),
        .initial_checkpoint = task.checkpoint,
        .checkpoint = task.checkpoint,
        .outcome = task.outcome,
        .outcome_kind = task.outcome_kind,
        .current_occurrence = null,
        .execution_revision = 0,
        .schedule = .queued,
    };
    try store.createRecord(Residual, "controller_residual", residual_id, task_id, residual);
    try fixture.namespace.commit("test.e16-residual-seed");
    return artifact_ref.digest;
}

fn e16SeedResidual(fixture: *ControllerMicroprogressFixture) !E16ResidualSeed {
    try legacyOwner(fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    fixture.submitted = try service.submit(frame, "e16-residual", 10);
    const task_id = fixture.submitted.receipt.task;
    try service.park(frame);
    const residual_id: [32]u8 = @splat(0x22);
    const artifact_digest = try e16CreateResidualRecords(fixture, task_id, residual_id);
    try fixture.namespace.store.rememberValidation(
        service.allocator,
        &service.checked_workspace_programs,
        artifact_digest,
    );
    try service.runnable.append(service.allocator, .{
        .subject = .{ .task = task_id, .residual = residual_id },
    });
    service.roots.pace(1);
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
    try Lifecycle.retire(service, frame);
    var row = try e16ResidualRow(&fixture.namespace, frame, task_id, residual_id);
    const armed_key = row.outer_operation.?.attempt.?.key;
    try std.testing.expectEqual(null, row.outer_operation.?.omission);
    const store = &fixture.namespace.store;
    try store.begin();
    defer store.rollback();
    const pair1 = try e16RewriteAttempt(
        frame,
        store,
        &row.outer_operation.?.attempt.?,
        @splat(0x5c),
    );
    const Residual = native.testing.state.ControllerResidual;
    try store.putTurnRecord(Residual, "controller_residual", residual_id, task_id, row);
    try fixture.namespace.commit("test.e16-residual-pair");
    return .{ .task = task_id, .residual = residual_id, .key = armed_key, .pair = pair1 };
}

fn e16FinishResidual(
    fixture: *ControllerMicroprogressFixture,
    seeded: E16ResidualSeed,
    expected_bytes: u64,
) !void {
    const frame = fixture.frame;
    const service = &fixture.service;
    service.roots.pace(microprogress_pace);
    for (0..4096) |_| {
        _ = try service.pump(frame);
        const cur = try e16ResidualRow(&fixture.namespace, frame, seeded.task, seeded.residual);
        if (cur.execution_revision == 1) {
            try std.testing.expectEqual(null, cur.outer_operation);
            break;
        }
    } else return error.TurnNotSettled;
    const reported = try e16ResidualOmitted(fixture, seeded.task, seeded.residual);
    try std.testing.expectEqual(@as(usize, 1), reported.rows);
    try std.testing.expectEqual(.publication, reported.outcome.?);
    try std.testing.expectEqualDeep(seeded.key, reported.key.?);
    try std.testing.expectEqual(expected_bytes, reported.bytes);
    try std.testing.expect(!contracts.eql(seeded.pair, reported.pair.?));
    try workspace_test_support.expectKeyLinearity(service, frame);
}

test "root cut refusal: E16 F2 residual live drop after restore survives gate restart" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const seeded = try e16SeedResidual(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    service.roots.pace(microprogress_pace);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 1, .site = .pump };
    E16Fence.owner = service.certifier.?;
    E16Fence.pair = seeded.pair;
    E16Fence.fired = false;
    service.certifier.?.probe.releasing = E16Fence.fence;
    defer {
        service.certifier.?.probe.releasing = null;
        E16Fence.owner = null;
        E16Fence.pair = null;
    }
    for (0..4096) |_| {
        try std.testing.expectEqual(.progressed, try service.pump(frame));
        if (E16Fence.fired) break;
    } else return error.MissingPublication;
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    clearInjections();
    const kept = try e16ResidualRow(&fixture.namespace, frame, seeded.task, seeded.residual);
    const pending = kept.outer_operation orelse return error.MissingPendingTurn;
    try std.testing.expectEqual(null, pending.attempt);
    const dropped = (pending.omission orelse return error.MissingOmission).dropped orelse
        return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(seeded.key, dropped.key);
    try std.testing.expect(dropped.bytes > 0);
    const pre = try e16ResidualOmitted(&fixture, seeded.task, seeded.residual);
    try std.testing.expectEqual(@as(usize, 0), pre.rows);
    try e16FinishResidual(&fixture, seeded, dropped.bytes);
}

test "root cut refusal: E16 F3 residual live drop on suspend survives fence before next turn" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const seeded = try e16SeedResidual(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    service.roots.pace(1);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 1, .site = .pump };
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    clearInjections();
    const mid = try e16ResidualRow(&fixture.namespace, frame, seeded.task, seeded.residual);
    try std.testing.expectEqual(@as(u64, 0), mid.execution_revision);
    const pending = mid.outer_operation orelse return error.MissingPendingTurn;
    try std.testing.expectEqual(null, pending.attempt);
    const dropped = (pending.omission orelse return error.MissingOmission).dropped orelse
        return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(seeded.key, dropped.key);
    try std.testing.expect(dropped.bytes > 0);
    try fencePair(&fixture, seeded.pair);
    try e16FinishResidual(&fixture, seeded, dropped.bytes);
}

const E17RetryProbe = struct {
    var owner: ?*native.certification.Owner = null;
    var fired = false;

    fn deferOnce() anyerror!void {
        if (owner) |held| held.probe.releasing = null;
        fired = true;
        return error.Busy;
    }
};

fn e17F02RootGateRetry(fence_after_retry: bool) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    const owner = service.certifier.?;
    var row = try rootRow(&fixture.namespace, frame, id);
    const armed_key = row.pending.?.attempt.?.key;
    const pair1: ?native.certification.Pair = if (fence_after_retry) blk: {
        const store = &fixture.namespace.store;
        try store.begin();
        defer store.rollback();
        const rewritten =
            try e16RewriteAttempt(frame, store, &row.pending.?.attempt.?, @splat(0x5c));
        const RootOp = native.testing.state.RootOperation;
        try store.putTurnRecord(RootOp, "root_operation", row.id, id, row);
        try fixture.namespace.commit("test.e17-f02-root-pair");
        break :blk rewritten;
    } else null;
    try resumeParked(service, frame, id);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 1, .site = .pump };
    E17RetryProbe.owner = owner;
    E17RetryProbe.fired = false;
    owner.probe.releasing = E17RetryProbe.deferOnce;
    defer {
        owner.probe.releasing = null;
        E17RetryProbe.owner = null;
    }
    for (0..4096) |_| {
        _ = try service.pump(frame);
        if (E17RetryProbe.fired) break;
    } else return error.MissingPublication;
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    clearInjections();
    const pending_drop = (try owner.pendingDrop(.{ .task = id })) orelse
        return error.MissingPendingDrop;
    const dropped = pending_drop.dropped orelse return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(armed_key, dropped.key);
    try std.testing.expect(dropped.bytes > 0);
    try std.testing.expectEqual(@as(usize, 0), (try s6cOmitted(&fixture, id)).rows);
    if (pair1) |target| try fencePair(&fixture, target);
    for (service.runnable.items(.comparison_after)) |*at| at.* = 0;
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(@as(u64, 1), settled.execution_revision);
    try std.testing.expectEqual(null, try owner.pendingDrop(.{ .task = id }));
    const reported = try s6cOmitted(&fixture, id);
    if (fence_after_retry) {
        try std.testing.expectEqual(@as(usize, 1), reported.rows);
        try std.testing.expectEqual(.publication, reported.outcome.?);
        try std.testing.expectEqualDeep(armed_key, reported.key.?);
        try std.testing.expectEqual(dropped.bytes, reported.bytes);
    } else {
        try std.testing.expectEqual(@as(usize, 0), reported.rows);
    }
    try workspace_test_support.expectKeyLinearity(service, frame);
    try service.validateWorkspace(frame, id);
}

fn e17F02ResidualGateRetry() !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const seeded = try e16SeedResidual(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    const owner = service.certifier.?;
    const publisher = native.certification.request_stage.Publisher.of(
        .{ .task = seeded.task, .work = seeded.residual },
        .residual,
    );
    service.roots.pace(microprogress_pace);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 1, .site = .pump };
    E17RetryProbe.owner = owner;
    E17RetryProbe.fired = false;
    owner.probe.releasing = E17RetryProbe.deferOnce;
    defer {
        owner.probe.releasing = null;
        E17RetryProbe.owner = null;
    }
    for (0..4096) |_| {
        _ = try service.pump(frame);
        if (E17RetryProbe.fired) break;
    } else return error.MissingPublication;
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    clearInjections();
    const pending_drop = (try owner.pendingDrop(publisher)) orelse
        return error.MissingPendingDrop;
    const dropped = pending_drop.dropped orelse return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(seeded.key, dropped.key);
    try std.testing.expect(dropped.bytes > 0);
    const pre = try e16ResidualOmitted(&fixture, seeded.task, seeded.residual);
    try std.testing.expectEqual(@as(usize, 0), pre.rows);
    try fencePair(&fixture, seeded.pair);
    for (0..4096) |_| {
        for (service.runnable.items(.comparison_after)) |*at| at.* = 0;
        _ = try service.pump(frame);
        const cur = try e16ResidualRow(&fixture.namespace, frame, seeded.task, seeded.residual);
        if (cur.execution_revision == 1) break;
    } else return error.TurnNotSettled;
    try std.testing.expectEqual(null, try owner.pendingDrop(publisher));
    const reported = try e16ResidualOmitted(&fixture, seeded.task, seeded.residual);
    try std.testing.expectEqual(@as(usize, 1), reported.rows);
    try std.testing.expectEqual(.publication, reported.outcome.?);
    try std.testing.expectEqualDeep(seeded.key, reported.key.?);
    try std.testing.expectEqual(dropped.bytes, reported.bytes);
    try workspace_test_support.expectKeyLinearity(service, frame);
}

fn e17F02RecaptureClearsDrop() !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const id = try legacyPark(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    const owner = service.certifier.?;
    try resumeParked(service, frame, id);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 1, .site = .pump };
    E17RetryProbe.owner = owner;
    E17RetryProbe.fired = false;
    owner.probe.releasing = E17RetryProbe.deferOnce;
    defer {
        owner.probe.releasing = null;
        E17RetryProbe.owner = null;
    }
    for (0..4096) |_| {
        _ = try service.pump(frame);
        if (E17RetryProbe.fired) break;
    } else return error.MissingPublication;
    clearInjections();
    try std.testing.expect(try owner.pendingDrop(.{ .task = id }) != null);
    service.roots.pace(1);
    for (service.runnable.items(.comparison_after)) |*at| at.* = 0;
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    try service.park(frame);
    try std.testing.expectEqual(null, try owner.pendingDrop(.{ .task = id }));
    var row = try rootRow(&fixture.namespace, frame, id);
    const pair1 = blk: {
        const store = &fixture.namespace.store;
        try store.begin();
        defer store.rollback();
        const rewritten =
            try e16RewriteAttempt(frame, store, &row.pending.?.attempt.?, @splat(0x5c));
        const RootOp = native.testing.state.RootOperation;
        try store.putTurnRecord(RootOp, "root_operation", row.id, id, row);
        try fixture.namespace.commit("test.e17-f02-recapture-pair");
        break :blk rewritten;
    };
    try fencePair(&fixture, pair1);
    service.roots.pace(microprogress_pace);
    const cur = (try service.task(frame, id)).value;
    _ = try service.resumeTask(frame, "e17-f02-recapture-resume", id, cur.revision);
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(@as(u64, 1), settled.execution_revision);
    try std.testing.expectEqual(@as(usize, 0), (try s6cOmitted(&fixture, id)).rows);
    try workspace_test_support.expectKeyLinearity(service, frame);
    try service.validateWorkspace(frame, id);
}

test "root cut refusal: E17 F02 gate retry preserves live drop across root and residual" {
    try e17F02RootGateRetry(true);
    try e17F02RootGateRetry(false);
    try e17F02RecaptureClearsDrop();
    try e17F02ResidualGateRetry();
}

fn e17F03SeedFreshRestart(
    fixture: *ControllerMicroprogressFixture,
) !struct { id: [16]u8, key: native.certification.Key, bytes: u64 } {
    try legacyOwner(fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    const owner = service.certifier.?;
    const Cert = native.kosmos.Diagnostics.Certification;
    const planned = try Cert.planned(owner.host, service.roots.source().prepared) orelse
        return error.PairNotPlanned;
    service.roots.pace(1);
    fixture.submitted = try service.submit(frame, "e17-f03-fresh", 10);
    const id = fixture.submitted.receipt.task;
    try handRoot(fixture, id);
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    try std.testing.expect(!try rootPending(&fixture.namespace, frame, id));
    const armed_key = service.residents.active.?.driver.custodyKey() orelse
        return error.MissingKey;
    service.roots.pace(microprogress_pace);
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 1, .site = .pump };
    E16Fence.owner = owner;
    E16Fence.pair = planned;
    E16Fence.fired = false;
    owner.probe.releasing = E16Fence.fence;
    defer {
        owner.probe.releasing = null;
        E16Fence.owner = null;
        E16Fence.pair = null;
    }
    for (0..4096) |_| {
        _ = try service.pump(frame);
        if (E16Fence.fired) break;
    } else return error.MissingPublication;
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    clearInjections();
    try std.testing.expect(!try rootPending(&fixture.namespace, frame, id));
    const dropped = ((try owner.pendingDrop(.{ .task = id })) orelse
        return error.MissingPendingDrop).dropped orelse return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(armed_key, dropped.key);
    try std.testing.expect(dropped.bytes > 0);
    return .{ .id = id, .key = armed_key, .bytes = dropped.bytes };
}

test "root cut refusal: E17 F03 fresh turn restart drop survives transient refusal and restart" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const seeded = try e17F03SeedFreshRestart(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1, .site = .publish };
    for (0..64) |_| {
        _ = try service.pump(frame);
        if (evaluator.kosmos_refusals.fired != 0) break;
    } else return error.RefusalNotFired;
    clearInjections();
    const kept = ((try service.certifier.?.pendingDrop(.{ .task = seeded.id })) orelse
        return error.MissingPendingDrop).dropped orelse return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(seeded.key, kept.key);
    try std.testing.expectEqual(seeded.bytes, kept.bytes);
    try fixture.service.close(frame);
    fixture.service_live = false;
    fixture.launch.close();
    try fixture.launch.roots(fixture.a, fixture.application.image, &fixture.profile);
    try fixture.namespace.close();
    fixture.namespace_live = false;
    fixture.namespace = try native.Namespace.open(fixture.a, fixture.io, fixture.path);
    fixture.namespace_live = true;
    fixture.service = try native.tasks.Service(FairTypes).init(
        fixture.a,
        fixture.io,
        &fixture.namespace,
        fixture.assets,
        &fixture.application,
        fixture.handlers,
        fixture.profile,
    );
    fixture.service_live = true;
    const after_restart = ((try fixture.service.certifier.?.pendingDrop(.{
        .task = seeded.id,
    })) orelse return error.MissingPendingDrop).dropped orelse return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(seeded.key, after_restart.key);
    try std.testing.expectEqual(seeded.bytes, after_restart.bytes);
    const cur = (try fixture.service.task(frame, seeded.id)).value;
    _ = try fixture.service.resumeTask(frame, "e17-f03-resume", seeded.id, cur.revision);
    const settled = try settleRefusal(&fixture, seeded.id);
    try std.testing.expectEqual(@as(u64, 1), settled.execution_revision);
    try std.testing.expectEqual(
        null,
        try fixture.service.certifier.?.pendingDrop(.{ .task = seeded.id }),
    );
    const reported = try s6cOmitted(&fixture, seeded.id);
    try std.testing.expectEqual(@as(usize, 1), reported.rows);
    try std.testing.expectEqual(.publication, reported.outcome.?);
    try std.testing.expectEqualDeep(seeded.key, reported.key.?);
    try std.testing.expectEqual(seeded.bytes, reported.bytes);
    try workspace_test_support.expectKeyLinearity(&fixture.service, frame);
    try fixture.service.validateWorkspace(frame, seeded.id);
}

const RootPublishFailures = struct {
    service: *native.tasks.Service(FairTypes),
    backing: std.mem.Allocator,
    key: ?native.certification.Key = null,
    failures: usize = 0,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = release,
        } };
    }

    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.service.residents.active) |active| {
            if (self.failures == 0 and active.driver.root.attemptOpen())
                self.key = active.driver.custodyKey();
            if (self.key != null and self.failures < 2) {
                self.failures += 1;
                return null;
            }
        }
        return self.backing.rawAlloc(len, alignment, ra);
    }

    fn release(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ra);
    }
};

fn submitDroppedRoot(fixture: *ControllerMicroprogressFixture, input: u32) !evaluator.Omission {
    try legacyOwner(fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    fixture.submitted = try service.submit(frame, "root-drop", input);
    const task = fixture.submitted.receipt.task;
    var failures: RootPublishFailures = .{ .service = service, .backing = frame };
    _ = try service.pump(failures.allocator());
    try std.testing.expectEqual(2, failures.failures);
    const row = try rootRow(&fixture.namespace, frame, task);
    try std.testing.expectEqual(null, row.pending);
    try std.testing.expectEqual(.transient, row.cut.?.class.?);
    const saved = try service.certifier.?.pendingDrop(.{ .task = task }) orelse
        return error.MissingDrop;
    const report = saved.dropped orelse return error.CaptureNotStarted;
    try std.testing.expectEqualDeep(failures.key.?, report.key);
    try std.testing.expect(report.bytes > 0);
    try std.testing.expectEqual(0, (try s6cOmitted(fixture, task)).rows);
    return saved;
}

test "root cut refusal: failed drop lookup cannot publish a reusable resident" {
    try retryDroppedRoot(10, 1);
}

fn retryDroppedRoot(input: u32, failures: u8) !void {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    const saved = try submitDroppedRoot(&fixture, input);
    const task = fixture.submitted.receipt.task;
    const service = &fixture.service;
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
    try Lifecycle.retire(service, fixture.frame);
    const owner = service.certifier.?;
    for (0..failures) |_| {
        const opens = service.scheduling.resident_opens;
        {
            const prior = owner.allocator;
            var failing = std.testing.FailingAllocator.init(prior, .{ .fail_index = 0 });
            owner.allocator = failing.allocator();
            defer owner.allocator = prior;
            try std.testing.expectError(error.OutOfMemory, s6bOpenedRoot(&fixture, task));
            try std.testing.expect(failing.has_induced_failure);
        }
        try std.testing.expectEqual(opens + 1, service.scheduling.resident_opens);
        try std.testing.expect(!fixture.namespace.store.fenced);
        try std.testing.expectEqualDeep(saved, (try owner.pendingDrop(.{ .task = task })).?);
        try std.testing.expect(service.residents.active == null);
    }
    const reopened = try s6bOpenedRoot(&fixture, task);
    const carried = reopened.droppedOmission() orelse return error.MissingDroppedReport;
    try std.testing.expectEqualDeep(saved, carried);
    try workspace_test_support.expectKeyLinearity(service, fixture.frame);
    try service.validateWorkspace(fixture.frame, task);
}

fn reopenRootDestination(fixture: *ControllerMicroprogressFixture) !void {
    try fixture.closeDestination();
    try fixture.destination_launch.select(
        fixture.a,
        fixture.application.image,
        &fixture.destination_profile,
        .core,
    );
    try fixture.openDestination(fixture.copy_path, fixture.destination_profile);
}

const RootTransfer = enum { publication, refusal, base, checkpoint };

fn transferDroppedRoot(mode: RootTransfer, seed: u64) !void {
    var tape = ScheduleHistory.Tape.init(seed);
    errdefer tape.report();
    const input: u32 = @intCast(try tape.choose(255));
    var fixture: ControllerMicroprogressFixture = .{ .moving = mode != .checkpoint };
    defer fixture.deinit();
    defer clearInjections();
    const saved = try submitDroppedRoot(&fixture, input);
    const task = fixture.submitted.receipt.task;
    const frame = fixture.frame;
    if (try tape.choose(2) == 1) try fixture.service.park(frame);
    if (fixture.moving) {
        try fixture.configurePlacement();
        try moveOwner(&fixture, .core, false);
    } else {
        try fixture.exportOwner();
        try fixture.importOwner();
        _ = try fixture.imported.importCheckpoint(frame, "root-drop-copy", fixture.bundle);
    }
    try reopenRootDestination(&fixture);
    const service = &fixture.imported;
    const reopened = try service.certifier.?.pendingDrop(.{ .task = task });
    if (mode == .checkpoint) {
        try std.testing.expectError(
            error.CustodyNotLocal,
            service.requestCancel(frame, "offline-cancel", task, "interrupted"),
        );
    } else {
        if (mode == .base)
            try workspace_test_support.requireUnpairedReference(
                service,
                service.roots.source().prepared,
            );
        try resumeParked(service, frame, task);
        if (mode == .refusal)
            evaluator.kosmos_refusals = .{
                .err = error.InvalidInput,
                .times = 1,
                .site = .publish,
            };
        _ = try service.pump(frame);
        const settled = (try service.task(frame, task)).value;
        if (mode == .refusal) {
            try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
            try std.testing.expectEqual(.publication_refused, settled.blocker.?);
        } else try std.testing.expectEqual(1, settled.execution_revision);
        try reopenRootDestination(&fixture);
        try std.testing.expectEqual(null, try service.certifier.?.pendingDrop(.{ .task = task }));
    }
    const reported = try rootOmissions(&fixture.destination, frame, task);
    if (mode == .refusal or mode == .publication) {
        try std.testing.expectEqual(1, reported.rows);
        try std.testing.expectEqualDeep(saved.dropped.?.key, reported.key.?);
        try std.testing.expectEqual(saved.dropped.?.bytes, reported.bytes);
        try std.testing.expectEqualDeep(saved.pair, reported.pair.?);
        const expected: native.certification.Outcome = if (mode == .refusal)
            .refusal
        else
            .publication;
        try std.testing.expectEqual(expected, reported.outcome.?);
    } else try std.testing.expectEqual(0, reported.rows);
    try std.testing.expectEqualDeep(saved, reopened orelse return error.DropLostOnTransfer);
    try workspace_test_support.expectKeyLinearity(service, frame);
    try service.validateWorkspace(frame, task);
}

test "root cut refusal: E20 transferred drop settles on paired publication" {
    try transferDroppedRoot(.publication, 10);
    try transferDroppedRoot(.publication, std.testing.random_seed);
}

test "root cut refusal: E20 transferred drop settles on paired refusal" {
    try transferDroppedRoot(.refusal, 12);
}

test "root cut refusal: E20 transferred drop settles silently on base" {
    try transferDroppedRoot(.base, 13);
}

test "root cut refusal: E20 transferred drop survives offline checkpoint without custody" {
    try transferDroppedRoot(.checkpoint, 14);
}

test "root cut refusal: E20 mismatch of archived publisher or drop scope rolls back admission" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    const saved = try submitDroppedRoot(&fixture, 17);
    const task = fixture.submitted.receipt.task;
    const frame = fixture.frame;
    try fixture.exportOwner();
    try fixture.importOwner();
    var reader = try native.testing.archive.Reader.open(frame, fixture.bundle);
    defer reader.deinit();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        fixture.io,
        fixture.bundle,
        frame,
        .limited(@intCast(reader.bytes + 1)),
    );
    const start = 32 + std.mem.readInt(u32, bytes[8..12], .little);
    const invalid = try std.fmt.allocPrint(frame, "{s}.invalid", .{fixture.bundle});
    var manifest = reader.manifest.value;
    const drops = manifest.certification.drops.items;
    try std.testing.expectEqual(1, drops.len);
    try std.testing.expectEqualDeep(saved, drops[0].report);
    const service = &fixture.imported;
    for (0..3) |fault| {
        var drop = drops[0];
        switch (fault) {
            0 => drop.scope.cancelled = !drop.scope.cancelled,
            1 => drop.scope.execution_revision += 1,
            2 => drop.child = .{ .work = @splat(1), .role = .work },
            else => unreachable,
        }
        manifest.certification.drops.items = &.{drop};
        const body = bytes[reader.prefix.len..];
        try writeArchive(frame, fixture.io, manifest, bytes, start, body, invalid);
        try std.testing.expectError(
            error.InvalidArchive,
            service.importCheckpoint(frame, "root-drop-admit", invalid),
        );
        try std.testing.expectError(error.UnknownTask, service.task(frame, task));
        try std.testing.expectEqual(null, try service.certifier.?.pendingDrop(.{ .task = task }));
    }
    _ = try service.importCheckpoint(frame, "root-drop-admit", fixture.bundle);
    const restored = try service.certifier.?.pendingDrop(.{ .task = task });
    try std.testing.expectEqualDeep(saved, restored orelse return error.MissingDrop);
}

const E17SlowLeafApp = struct {
    pub fn emit(c: protean.Context) !horos.source.Module {
        const b = c.builder;
        const number = try b.scalar(u32);
        const leaf = try horos_authoring.interop.operationId(
            c.author,
            try c.external("fair.leaf.v1", try c.schema(u32), try c.schema(u32), .read),
        );
        const entry = try b.declare(&.{number}, number, &.{leaf}, &.{});
        var pre = try b.reference(b.parameter(entry, 0));
        for (0..64) |_| pre = try b.primitive(
            number,
            .integer_bit_xor,
            &.{ pre, try b.constant(u32, 1) },
            0,
        );
        const reply = try b.variable(number);
        var post = try b.reference(reply);
        for (0..64) |_| post = try b.primitive(
            number,
            .integer_bit_xor,
            &.{ post, try b.constant(u32, 1) },
            0,
        );
        try b.define(entry, try b.bind(
            reply,
            try b.term(.{ .perform = .{ .effect = leaf, .payload = pre } }),
            try b.pure(post),
        ));
        return b.module(entry, try b.scalar(void));
    }
};

fn e17IncompleteVerdict(verdict: native.certification.Verdict) native.certification.Verdict {
    const key = switch (verdict) {
        .agreement => |v| v.key,
        .mismatch => |v| v.key,
        .incomplete => |v| v.key,
    };
    return .{ .incomplete = .{ .key = key, .reason = .capture } };
}

fn e17HandSettledReply(
    fixture: *FairSchedulingFixture,
    id: [16]u8,
    reply_digest: [32]u8,
) !void {
    const a = fixture.frame;
    const service = &fixture.service;
    var saved = try service.task(a, id);
    defer saved.deinit();
    if (service.residents.active) |previous| {
        try previous.driver.retire();
        try previous.driver.destroy();
        service.residents.active = null;
    }
    const checkpoint = try fixture.namespace.store.object(a, saved.value.checkpoint, null);
    const reply = try fixture.namespace.store.acquiredObject(a, reply_digest, null);
    const control: protocol.Control = .{ .reply = reply };
    const root = try service.roots.start(
        service.allocator,
        id,
        .{ .state = checkpoint },
        service.execution(.{ .task = id }, saved.value.execution_revision + 1),
    );
    const request = native.testing.root_turns.request(control, false);
    try root.begin(request);
    var custody: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&id, &custody, .{});
    const suspension = try (try root.retainTurn(service.allocator, .{
        .execution = native.testing.state.controllerExecutionIdentity(id),
        .custody = custody,
        .publication = .{
            .digest = saved.value.checkpoint.digest,
            .bytes = saved.value.checkpoint.bytes,
        },
    })).value(root);
    defer suspension.deinit(service.allocator);
    service.residents.active = .{
        .task = id,
        .execution_revision = saved.value.execution_revision,
        .realization_revision = saved.value.realization_revision,
        .driver = .{ .root = root },
        .root_control = try contracts.encodeOwned(protocol.Control, service.allocator, control),
        .root_quantum = request.quantum,
    };
}

fn e17F19SeedSuspendedReply(
    fixture: *FairSchedulingFixture,
) !struct { id: [16]u8, pending: native.testing.occurrence.Occurrence, quantum: u64 } {
    try fixture.initAssetsWith(E17SlowLeafApp);
    try fixture.initHandlers();
    fixture.launch = .{ .selection = .core, .pace = microprogress_pace };
    try fixture.initOwner();
    const a = fixture.frame;
    const service = &fixture.service;
    const id = (try service.submit(a, "e17-f19-root", 1)).receipt.task;
    const work = for (0..64) |_| {
        const step = try service.pump(a);
        if (step == .work) break step.work;
    } else return error.DispatchNotReached;
    try service.acquire(a, work, try contracts.encodeOwned(u32, a, 99));
    for (0..16) |_| {
        if ((try fairOccurrence(fixture, id)).state == .settled_reply) break;
        _ = try service.pump(a);
    } else return error.MissingSettledReply;
    const occ = try fairOccurrence(fixture, id);
    service.roots.pace(1);
    try e17HandSettledReply(fixture, id, occ.state.settled_reply.reply);
    try std.testing.expectEqual(.progressed, try service.pump(a));
    try service.park(a);
    const p1 = (try rootRow(&fixture.namespace, a, id)).pending orelse
        return error.MissingPendingTurn;
    try std.testing.expect(p1.guest_quantum > 0);
    try resumeParked(service, a, id);
    evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .pump, .times = 1 };
    for (0..16) |_| {
        _ = try service.pump(a);
        if (evaluator.kosmos_refusals.fired != 0) break;
    } else return error.RefusalNotFired;
    clearInjections();
    return .{ .id = id, .pending = occ, .quantum = p1.guest_quantum };
}

test "root cut refusal: E17 F19 incompatible defer_cancel preserves fence-lifted suspended reply" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    const seeded = try e17F19SeedSuspendedReply(&fixture);
    const a = fixture.frame;
    const service = &fixture.service;
    const id = seeded.id;
    const before_row = try rootRow(&fixture.namespace, a, id);
    try std.testing.expect(before_row.pending != null);
    try std.testing.expectEqual(seeded.quantum, before_row.pending.?.guest_quantum);
    const pair_x = before_row.cut.?.pair orelse return error.MissingCutPair;
    try std.testing.expect(before_row.cut.?.class != null);
    {
        try fixture.namespace.store.begin();
        defer fixture.namespace.store.rollback();
        try service.certifier.?.importFence(.{
            .artifact = pair_x.artifact,
            .compiler = pair_x.compiler,
            .code = pair_x.code,
        }, .{});
        try fixture.namespace.commit("test.e17-f19-fence");
    }
    const before_task = (try service.task(a, id)).value;
    service.profile.runtime_identity[0] ^= 1;
    _ = try service.requestCancel(a, "e17-f19-cancel", id, "stop");
    const parked = (try service.task(a, id)).value;
    try std.testing.expectEqual(.incompatible_profile, parked.blocker.?);
    try std.testing.expectEqual(before_task.execution_revision, parked.execution_revision);
    const after_cancel = try rootRow(&fixture.namespace, a, id);
    try std.testing.expect(after_cancel.pending != null);
    try std.testing.expectEqual(seeded.quantum, after_cancel.pending.?.guest_quantum);
    service.profile.runtime_identity[0] ^= 1;
    _ = try service.resumeTask(a, "e17-f19-resume", id, parked.revision);
    const resumed = try rootRow(&fixture.namespace, a, id);
    try std.testing.expect(resumed.pending != null);
    try std.testing.expectEqual(seeded.quantum, resumed.pending.?.guest_quantum);
    service.roots.pace(microprogress_pace);
    for (0..64) |_| {
        for (service.runnable.items(.until)) |*until| until.* = 0;
        if (try service.pump(a) == .idle) break;
    } else return error.TurnNotSettled;
    try expectConsumedReply(&fixture, id, seeded.pending);
    try service.validateWorkspace(a, id);
}

fn e17F20SeedHeldMarker(fixture: *FairSchedulingFixture) ![16]u8 {
    try fixture.initAssetsWith(E17SlowLeafApp);
    try fixture.initHandlers();
    fixture.launch = .{ .selection = .core, .pace = 1 };
    try fixture.initOwner();
    const a = fixture.frame;
    const service = &fixture.service;
    service.certifier.?.hold = true;
    const id = (try service.submit(a, "e17-f20-root", 1)).receipt.task;
    try handTurn(service, &fixture.namespace, a, id);
    try std.testing.expectEqual(.progressed, try service.pump(a));
    try service.park(a);
    try resumeParked(service, a, id);
    const reopened = try rootRow(&fixture.namespace, a, id);
    try std.testing.expectEqual(@as(?native.testing.state.CutClass, null), reopened.cut.?.class);
    try std.testing.expectEqual(@as(u32, 1), reopened.cut.?.reopens);
    service.certifier.?.probe.verdict = e17IncompleteVerdict;
    defer service.certifier.?.probe.verdict = null;
    service.roots.pace(microprogress_pace);
    for (0..64) |_| {
        _ = try service.pump(a);
        const cur = (try service.task(a, id)).value;
        if (cur.blocker == .denied and cur.schedule == .parked) break;
    } else return error.TurnNotBlocked;
    const held_row = try rootRow(&fixture.namespace, a, id);
    try std.testing.expectEqual(null, held_row.pending);
    try std.testing.expectEqual(@as(?native.testing.state.CutClass, null), held_row.cut.?.class);
    try std.testing.expectEqual(@as(u32, 1), held_row.cut.?.reopens);
    const store = &fixture.namespace.store;
    try store.begin();
    defer store.rollback();
    try store.putCertification(@backingInt(native.certification.Kind.request_stage), &id, &.{1});
    try fixture.namespace.commit("test.e17-f20-marker");
    return id;
}

fn e17F20CancelPreservesMarker(incompatible: bool) !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    const id = try e17F20SeedHeldMarker(&fixture);
    const a = fixture.frame;
    const service = &fixture.service;
    const stages = native.certification.request_stage;
    try std.testing.expectError(
        error.PrivateStageUnavailable,
        stages.load(a, &fixture.namespace.store, .{ .task = id }),
    );
    if (incompatible) service.profile.runtime_identity[0] ^= 1;
    _ = try service.requestCancel(a, "e17-f20-cancel", id, "stop");
    try std.testing.expectError(
        error.PrivateStageUnavailable,
        stages.load(a, &fixture.namespace.store, .{ .task = id }),
    );
    try std.testing.expectError(
        error.UnsettledOccurrence,
        stages.requireParked(a, &fixture.namespace.store, id),
    );
    const archive = try std.fmt.allocPrint(a, "{s}.e17-f20.par", .{fixture.path});
    try std.testing.expectError(
        if (incompatible) error.IncompatibleProfile else error.UnsettledOccurrence,
        service.exportCheckpoint(a, id, archive),
    );
    if (incompatible) {
        service.profile.runtime_identity[0] ^= 1;
        try std.testing.expectError(
            error.UnsettledOccurrence,
            service.exportCheckpoint(a, id, archive),
        );
        const parked = (try service.task(a, id)).value;
        _ = try service.resumeTask(a, "e17-f20-resume", id, parked.revision);
        try std.testing.expectError(
            error.PrivateStageUnavailable,
            stages.load(a, &fixture.namespace.store, .{ .task = id }),
        );
    }
    for (0..64) |_| {
        if (try service.pump(a) == .idle) break;
    } else return error.TurnNotSettled;
    try std.testing.expectEqual(.cancelled, (try service.task(a, id)).value.outcome_kind);
    try std.testing.expectEqual(
        null,
        try stages.load(a, &fixture.namespace.store, .{ .task = id }),
    );
    try stages.requireParked(a, &fixture.namespace.store, id);
    _ = try service.exportCheckpoint(a, id, archive);
    try service.validateWorkspace(a, id);
}

test "root cut refusal: E17 F20 cancel after reopen keeps imported PrivateStageUnavailable marker" {
    try e17F20CancelPreservesMarker(true);
    try e17F20CancelPreservesMarker(false);
}

fn e18Drop(pair: native.certification.Pair, sequence: u64) evaluator.Omission {
    return .{
        .pair = pair,
        .reason = .evidence_unavailable,
        .dropped = .{ .key = .{ .issuer = 1, .sequence = sequence }, .bytes = 64 },
    };
}

test "root cut refusal: E18 F04 F14 fresh cancel drops pending_drop and repeat cancel keeps own" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    const owner = service.certifier.?;
    const Cert = native.kosmos.Diagnostics.Certification;
    const planned = try Cert.planned(owner.host, service.roots.source().prepared) orelse
        return error.PairNotPlanned;
    const id1 = (try service.submit(frame, "e18-f04-fresh", 10)).receipt.task;
    try owner.persistPendingDrop(.{ .task = id1 }, e18Drop(planned, 91));
    try std.testing.expect(try owner.pendingDrop(.{ .task = id1 }) != null);
    _ = try service.requestCancel(frame, "e18-f04-cancel", id1, "stop");
    try std.testing.expectEqual(null, try owner.pendingDrop(.{ .task = id1 }));
    const drop_kind = @backingInt(native.certification.Kind.pending_drop);
    try std.testing.expectEqual(
        null,
        try fixture.namespace.store.certification(frame, drop_kind, &id1),
    );
    service.roots.pace(microprogress_pace);
    for (0..64) |_| {
        if (try service.pump(frame) == .idle) break;
    } else return error.TurnNotSettled;
    const ended1 = (try service.task(frame, id1)).value;
    try std.testing.expectEqual(.cancelled, ended1.outcome_kind);
    try std.testing.expectEqual(null, ended1.blocker);
    try std.testing.expectEqual(@as(usize, 0), (try s6cOmitted(&fixture, id1)).rows);
    try service.validateWorkspace(frame, id1);
    const id2 = (try service.submit(frame, "e18-f14-repeat", 10)).receipt.task;
    _ = try service.requestCancel(frame, "e18-f14-cancel-1", id2, "stop");
    const own_drop = e18Drop(planned, 92);
    try owner.persistPendingDrop(.{ .task = id2 }, own_drop);
    try std.testing.expect(try owner.pendingDrop(.{ .task = id2 }) != null);
    _ = try service.requestCancel(frame, "e18-f14-cancel-2", id2, "stop");
    const kept = (try owner.pendingDrop(.{ .task = id2 })) orelse return error.MissingPendingDrop;
    try std.testing.expect(contracts.eql(own_drop.dropped.?.key, kept.dropped.?.key));
    try std.testing.expectEqual(own_drop.dropped.?.bytes, kept.dropped.?.bytes);
    try service.validateWorkspace(frame, id2);
}

test "root cut refusal: E18 F05 F07 F18 realize_controller succeeds with pending_drop and clears" {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    try fairRealizationOwner(&fixture, .direct);
    const frame = fixture.frame;
    const service = &fixture.service;
    const owner = service.certifier.?;
    const store = &fixture.namespace.store;
    const id = try directYielder(&fixture, "e18-f05-root");
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
    try Lifecycle.retire(service, frame);
    const drop = e18Drop(.{
        .artifact = fixture.application.image_identity,
        .compiler = @splat(0x55),
        .code = @splat(0x66),
    }, 93);
    try owner.persistPendingDrop(.{ .task = id }, drop);
    try std.testing.expect(try owner.pendingDrop(.{ .task = id }) != null);
    const kind = @backingInt(native.certification.Kind.pending_drop);
    const raw = (try store.certification(frame, kind, &id)) orelse return error.MissingPendingDrop;
    var saved = try service.task(frame, id);
    defer saved.deinit();
    _ = try service.workspaceRealizeController(frame, "e18-f05-realize", id, .{
        .expected = .{ .cut = .{
            .epoch = saved.value.controller_epoch,
            .execution_revision = saved.value.execution_revision,
            .realization_revision = saved.value.realization_revision,
        } },
        .runtime = .{ .packaged = .{} },
    });
    try std.testing.expect(service.residents.active.?.driver.root.hasActiveAttempt());
    try std.testing.expect(!service.residents.active.?.driver.root.attemptOpen());
    try std.testing.expectEqual(null, try owner.pendingDrop(.{ .task = id }));
    try std.testing.expectEqual(null, try store.certification(frame, kind, &id));
    {
        try store.begin();
        defer store.rollback();
        try store.putCertification(kind, &id, raw);
        try std.testing.expectEqual(null, try owner.pendingDrop(.{ .task = id }));
    }
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    var advanced = try service.task(frame, id);
    defer advanced.deinit();
    try std.testing.expectEqual(
        saved.value.execution_revision + 1,
        advanced.value.execution_revision,
    );
    try std.testing.expectEqual(
        saved.value.realization_revision + 1,
        advanced.value.realization_revision,
    );
    const overflow_kind = @backingInt(native.certification.Kind.overflow);
    try std.testing.expectEqual(
        @as(usize, 0),
        (try store.certifications(frame, overflow_kind)).len,
    );
    try service.validateWorkspace(frame, id);
}

fn e18RewriteOmissionPair(
    namespace: *native.Namespace,
    a: std.mem.Allocator,
    task: [16]u8,
) !native.certification.Pair {
    var row = try rootRow(namespace, a, task);
    var pair = row.pending.?.omission.?.pair;
    pair.compiler[0] ^= 0x5c;
    row.pending.?.omission.?.pair = pair;
    const store = &namespace.store;
    try store.begin();
    defer store.rollback();
    try store.putTurnRecord(
        native.testing.state.RootOperation,
        "root_operation",
        row.id,
        task,
        row,
    );
    try namespace.commit("test.e18-f17-pair");
    return pair;
}

test "root cut refusal: E18 F17 root fenced restart with drop clears pending and advances floor" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    const owner = service.certifier.?;
    fixture.submitted = try service.submit(frame, "e18-f17", 10);
    const id = fixture.submitted.receipt.task;
    try handRoot(&fixture, id);
    service.roots.pace(1);
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    const armed_key = service.residents.active.?.driver.root.custodyKey() orelse
        return error.MissingAttempt;
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 1, .site = .pump };
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    clearInjections();
    const Lifecycle = native.testing.lifecycle.Operations(FairTypes, @TypeOf(service.*));
    try Lifecycle.release(service, frame, .retire);
    const pair1 = try e18RewriteOmissionPair(&fixture.namespace, frame, id);
    const before = try rootRow(&fixture.namespace, frame, id);
    const pending = before.pending orelse return error.MissingPendingTurn;
    try std.testing.expectEqual(null, pending.attempt);
    const omission = pending.omission orelse return error.MissingOmission;
    const dropped = omission.dropped orelse return error.MissingDroppedReport;
    try std.testing.expect(contracts.eql(armed_key, dropped.key));
    try std.testing.expect(dropped.bytes > 0);
    try std.testing.expectEqual(null, before.floor);
    try std.testing.expectEqual(null, before.cut);
    try fencePair(&fixture, pair1);
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1, .site = .publish };
    for (0..16) |_| {
        _ = try service.pump(frame);
        if (evaluator.kosmos_refusals.fired != 0) break;
    } else return error.RefusalNotFired;
    clearInjections();
    const after = try rootRow(&fixture.namespace, frame, id);
    try std.testing.expectEqual(null, after.pending);
    const floor = after.floor orelse return error.MissingFloor;
    const kept = ((try owner.pendingDrop(.{ .task = id })) orelse
        return error.MissingPendingDrop).dropped orelse return error.MissingDroppedReport;
    try std.testing.expect(contracts.eql(armed_key, kept.key));
    try std.testing.expectEqual(dropped.bytes, kept.bytes);
    const at = (after.cut orelse return error.MissingCut).at orelse return error.MissingCutAt;
    try std.testing.expectEqual(null, at.capsule);
    try std.testing.expect(at.revision >= floor and at.origin >= floor);
    service.roots.pace(microprogress_pace);
    const settled = try settleRefusal(&fixture, id);
    try std.testing.expectEqual(@as(u64, 1), settled.execution_revision);
    try std.testing.expectEqual(null, try owner.pendingDrop(.{ .task = id }));
    const reported = try s6cOmitted(&fixture, id);
    try std.testing.expectEqual(@as(usize, 1), reported.rows);
    try std.testing.expectEqual(.publication, reported.outcome.?);
    try std.testing.expect(contracts.eql(armed_key, reported.key.?));
    try std.testing.expectEqual(dropped.bytes, reported.bytes);
    try workspace_test_support.expectKeyLinearity(service, frame);
    try service.validateWorkspace(frame, id);
}

fn e18F10ResumeThenCancel() !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    const id = try e17F20SeedHeldMarker(&fixture);
    const a = fixture.frame;
    const service = &fixture.service;
    const stages = native.certification.request_stage;
    const denied = (try service.task(a, id)).value;
    try std.testing.expectEqual(.denied, denied.blocker.?);
    _ = try service.resumeTask(a, "e18-f10-resume", id, denied.revision);
    const resumed = (try service.task(a, id)).value;
    try std.testing.expectEqual(null, resumed.blocker);
    _ = try service.requestCancel(a, "e18-f10-cancel", id, "stop");
    try std.testing.expectError(
        error.PrivateStageUnavailable,
        stages.load(a, &fixture.namespace.store, .{ .task = id }),
    );
    try std.testing.expectError(
        error.UnsettledOccurrence,
        stages.requireParked(a, &fixture.namespace.store, id),
    );
    for (0..64) |_| {
        if (try service.pump(a) == .idle) break;
    } else return error.TurnNotSettled;
    try std.testing.expectEqual(.cancelled, (try service.task(a, id)).value.outcome_kind);
    try std.testing.expectEqual(
        null,
        try stages.load(a, &fixture.namespace.store, .{ .task = id }),
    );
    try stages.requireParked(a, &fixture.namespace.store, id);
    try service.validateWorkspace(a, id);
}

fn e18F33PreHoldTransientCancel() !void {
    var fixture: FairSchedulingFixture = .{};
    defer fixture.deinit();
    defer clearInjections();
    try fixture.initAssetsWith(E17SlowLeafApp);
    try fixture.initHandlers();
    fixture.launch = .{ .selection = .core, .pace = 1 };
    try fixture.initOwner();
    const a = fixture.frame;
    const service = &fixture.service;
    service.certifier.?.hold = true;
    const id = (try service.submit(a, "e18-f33-root", 1)).receipt.task;
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1, .site = .publish };
    for (0..16) |_| {
        _ = try service.pump(a);
        if (evaluator.kosmos_refusals.fired != 0) break;
    } else return error.RefusalNotFired;
    clearInjections();
    service.certifier.?.probe.verdict = e17IncompleteVerdict;
    defer service.certifier.?.probe.verdict = null;
    service.roots.pace(microprogress_pace);
    for (0..64) |_| {
        for (service.runnable.items(.until)) |*until| until.* = 0;
        _ = try service.pump(a);
        const cur = (try service.task(a, id)).value;
        if (cur.blocker == .denied and cur.schedule == .parked) break;
    } else return error.TurnNotBlocked;
    const held_row = try rootRow(&fixture.namespace, a, id);
    try std.testing.expectEqual(null, held_row.pending);
    try std.testing.expectEqual(.transient, held_row.cut.?.class.?);
    try std.testing.expectEqual(@as(u32, 1), held_row.cut.?.refusals);
    try std.testing.expect(!held_row.cut.?.cancel);
    const store = &fixture.namespace.store;
    const stage_kind = @backingInt(native.certification.Kind.request_stage);
    {
        try store.begin();
        defer store.rollback();
        try store.putCertification(stage_kind, &id, &.{1});
        try fixture.namespace.commit("test.e18-f33-marker");
    }
    service.profile.runtime_identity[0] ^= 1;
    _ = try service.requestCancel(a, "e18-f33-cancel", id, "stop");
    const parked = (try service.task(a, id)).value;
    try std.testing.expectEqual(.incompatible_profile, parked.blocker.?);
    service.profile.runtime_identity[0] ^= 1;
    _ = try service.resumeTask(a, "e18-f33-resume", id, parked.revision);
    const stages = native.certification.request_stage;
    try std.testing.expectError(
        error.PrivateStageUnavailable,
        stages.load(a, store, .{ .task = id }),
    );
    try std.testing.expectError(
        error.UnsettledOccurrence,
        stages.requireParked(a, store, id),
    );
    for (0..64) |_| {
        if (try service.pump(a) == .idle) break;
    } else return error.TurnNotSettled;
    try std.testing.expectEqual(.cancelled, (try service.task(a, id)).value.outcome_kind);
    try std.testing.expectEqual(null, try stages.load(a, store, .{ .task = id }));
    try stages.requireParked(a, store, id);
    try service.validateWorkspace(a, id);
}

test "root cut refusal: E18 F10 F22 F33 resume and incompatible cancel keep imported marker" {
    try e18F10ResumeThenCancel();
    try e18F33PreHoldTransientCancel();
}

test "root cut refusal: E18 F32 refuseCut failure after discard with live_drop fences namespace" {
    var fixture: ControllerMicroprogressFixture = .{ .moving = false };
    defer fixture.deinit();
    defer clearInjections();
    try legacyOwner(&fixture);
    const frame = fixture.frame;
    const service = &fixture.service;
    service.roots.pace(1);
    fixture.submitted = try service.submit(frame, "e18-f32-root", 10);
    const id = fixture.submitted.receipt.task;
    try handRoot(&fixture, id);
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    try std.testing.expect(!try rootPending(&fixture.namespace, frame, id));
    const armed_key = service.residents.active.?.driver.custodyKey() orelse
        return error.MissingKey;
    evaluator.kosmos_refusals = .{ .err = error.OutOfMemory, .times = 1, .site = .pump };
    try std.testing.expectEqual(.progressed, try service.pump(frame));
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    clearInjections();
    const live_drop = service.residents.active.?.driver.root.droppedOmission() orelse
        return error.MissingDroppedReport;
    try std.testing.expect(contracts.eql(armed_key, live_drop.dropped.?.key));
    try std.testing.expect(live_drop.dropped.?.bytes > 0);
    try std.testing.expectEqual(null, try service.certifier.?.pendingDrop(.{ .task = id }));
    evaluator.kosmos_refusals = .{ .err = error.Busy, .times = 1, .site = .pump };
    refusal_fault = .{ .transition = "controller.cut-refused" };
    defer refusal_fault = .{};
    fixture.namespace.store.observe_transition = failRefusalTransition;
    defer fixture.namespace.store.observe_transition = null;
    try std.testing.expectError(error.InjectedFault, service.pump(frame));
    try std.testing.expectEqual(@as(u32, 1), refusal_fault.fired);
    try std.testing.expectEqual(@as(u32, 1), injectedFired());
    try std.testing.expect(fixture.namespace.store.fenced);
    try std.testing.expect(service.residents.active == null);
    try std.testing.expectEqual(null, try service.certifier.?.pendingDrop(.{ .task = id }));
}
