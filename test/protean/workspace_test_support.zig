//! Shared fixtures for workspace execution and runtime ownership checks.
const std = @import("std");
const horos = @import("horos");
const data = @import("horos_data");
const kosmos = @import("kosmos");
const native = @import("protean_native");
const contracts = @import("protean_contracts");
const source = horos.source;
const Id = source.Id;

pub fn expectCleanup(result: anyerror!void) void {
    result catch |err| std.debug.panic("test fixture cleanup failed: {s}", .{@errorName(err)});
}

pub fn expectCleanupValue(result: anytype) @typeInfo(@TypeOf(result)).error_union.payload {
    return result catch |err|
        std.debug.panic("test fixture restoration failed: {s}", .{@errorName(err)});
}

pub fn packagedRoot(roots: *native.evaluator.Roots) ![32]u8 {
    const host = roots.host();
    const runtime = try roots.retainRuntime();
    defer expectCleanup(host.releaseRuntime(runtime));
    return host.approvedRootIdentity(runtime);
}

pub fn packagedRuntime(roots: *native.evaluator.Roots, a: std.mem.Allocator) ![]u8 {
    const host = roots.host();
    const runtime = try roots.retainRuntime();
    defer expectCleanup(host.releaseRuntime(runtime));
    return host.encodeRuntime(runtime, a);
}

pub fn workspaceRef(
    a: std.mem.Allocator,
    kind: @FieldType(contracts.workspace.Ref, "kind"),
    id: [32]u8,
) !contracts.workspace.Ref {
    return .{ .kind = kind, .id = .{ .bytes = try a.dupe(u8, &std.fmt.bytesToHex(id, .lower)) } };
}

pub const PoisonFreedAllocator = struct {
    backing: std.mem.Allocator,
    pub fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.backing.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(_: *anyopaque, bytes: []u8, _: std.mem.Alignment, _: usize) void {
        @memset(bytes, 'X');
    }
};

pub const AfterCommitAllocator = struct {
    backing: std.mem.Allocator,
    namespace: *native.Namespace,
    generation: u64,
    rejected: usize = 0,

    pub fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn blocked(self: *@This()) bool {
        if (self.namespace.store.head.generation == self.generation) return false;
        self.rejected += 1;
        return true;
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.blocked()) return null;
        return self.backing.rawAlloc(len, alignment, ra);
    }
    fn resize(
        ctx: *anyopaque,
        bytes: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (len > bytes.len and self.blocked()) return false;
        return self.backing.rawResize(bytes, alignment, len, ra);
    }
    fn remap(
        ctx: *anyopaque,
        bytes: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (len > bytes.len and self.blocked()) return null;
        return self.backing.rawRemap(bytes, alignment, len, ra);
    }
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(bytes, alignment, ra);
    }
};

pub fn compile(
    a: std.mem.Allocator,
    b: *source.Builder,
    module: source.Module,
) !native.program_construction.Built {
    _ = b;
    const text = try native.source_records.encode(a, module);
    defer a.free(text);
    var diagnostic: native.program_construction.Diagnostic = .{};
    return native.program_construction.build(a, text, null, &diagnostic);
}

pub const OwnerTypes = struct {
    pub const application_id = "workspace-owner-test";
    pub const input_schema_id = "workspace-owner.input/1";
    pub const output_schema_id = "workspace-owner.output/1";
    pub const failure_schema_id = "workspace-owner.failure/1";
    pub const message_schema_id = "workspace-owner.message/1";
    pub const Input = struct { u64, u64 };
    pub const Output = u64;
    pub const Failure = void;
    pub const Message = void;
};

pub fn expectContextOutputBound(
    service: anytype,
    a: std.mem.Allocator,
    task: native.testing.state.TaskId,
    operation_id: []const u8,
    replacement: contracts.workspace.Ref,
    replacement_reply: ?contracts.workspace.Reply,
) !void {
    const store = &service.namespace.store;
    var manifest_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(service.assets.manifest, &manifest_digest, .{});
    const index = try store.archiveIndex(a, task, .{
        .digest = manifest_digest,
        .bytes = service.assets.manifest.len,
    });
    var compiler_facts = try service.prepareWorkspaceValidation(task);
    defer compiler_facts.deinit();
    try store.begin();
    defer store.rollback();
    const revision = try replaceContextReceipt(store, a, task, operation_id, replacement);
    if (replacement_reply) |reply| {
        var id: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&id, operation_id);
        var pending = (try contracts.decodeOwned(
            native.testing.occurrence.Occurrence,
            a,
            (try store.recordBytes(a, "occurrence", id, task)).?,
        )).value;
        var projected = reply;
        var observation = (try native.json.parse(a, reply.observation_json.bytes, .{})).value;
        try native.json.put(
            a,
            &observation,
            "receipt_revision",
            try native.json.number(a, revision),
        );
        projected.observation_json.bytes = try native.json.canonical(a, observation);
        const payload = try contracts.encodeOwned(contracts.workspace.Reply, a, projected);
        const bound = try data.invocation.encodeOwned(data.invocation.Result, a, .{
            .request_identity = pending.request,
            .value = payload,
        });
        pending.state.settled_reply.reply = (try store.putObject(bound)).digest;
        try store.testPutOccurrence(id, task, pending);
    }
    // All substituted objects remain legitimate task-owned artifacts; receipt,
    // event and optional acquired reply have coherent content hashes.
    try std.testing.expectError(
        error.InvalidArchive,
        service.validateWorkspaceRecordsPrepared(a, task, index.records.items, &compiler_facts),
    );
}

fn replaceContextReceipt(
    store: anytype,
    a: std.mem.Allocator,
    task: native.testing.state.TaskId,
    operation_id: []const u8,
    replacement: contracts.workspace.Ref,
) !u64 {
    var operations = try store.database.prepare(
        "SELECT p.id,o.body FROM operations p JOIN objects o ON o.digest=p.receipt WHERE p.task=?",
        &.{.{ .blob = &task }},
    );
    defer operations.deinit();
    var changed = false;
    var revision: u64 = 0;
    while (try operations.step() == .row) {
        var receipt = (try contracts.decodeOwned(
            native.testing.state.Receipt,
            a,
            try operations.bytes(1),
        )).value;
        if (!std.mem.eql(u8, receipt.client_operation_id.bytes, operation_id)) continue;
        try std.testing.expectEqual(replacement.kind, receipt.workspace_kind.?);
        receipt.workspace = try nativeIdentity(replacement);
        receipt.workspace_observation = try store.objectReference(receipt.workspace.?, null);
        const rewritten = try store.putObject(
            try contracts.encodeOwned(native.testing.state.Receipt, a, receipt),
        );
        try store.database.run("UPDATE operations SET receipt=? WHERE id=?", &.{ .{
            .blob = &rewritten.digest,
        }, .{ .text = try operations.bytes(0) } });
        var events = try store.database.prepare(
            "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body " ++
                "WHERE e.task=? AND e.revision=?",
            &.{ .{ .blob = &task }, .{ .integer = @intCast(receipt.revision) } },
        );
        defer events.deinit();
        try std.testing.expect(try events.step() == .row);
        var event_value = (try contracts.decodeOwned(
            native.testing.state.Event,
            a,
            try events.bytes(0),
        )).value;
        event_value.data.bytes = try std.fmt.allocPrint(a, "{{\"workspace_id\":\"{s}\"}}", .{
            replacement.id.bytes,
        });
        const event_ref = try store.putObject(
            try contracts.encodeOwned(native.testing.state.Event, a, event_value),
        );
        try store.database.run("UPDATE events SET body=? WHERE task=? AND seq=?", &.{ .{
            .blob = &event_ref.digest,
        }, .{ .blob = &task }, .{ .integer = @intCast(event_value.seq) } });
        revision = receipt.revision;
        changed = true;
        break;
    }
    try std.testing.expect(changed);
    return revision;
}

pub fn nativeIdentity(ref: contracts.workspace.Ref) ![32]u8 {
    var result: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&result, ref.id.bytes);
    return result;
}

pub fn fixtureManifest(
    a: std.mem.Allocator,
    image: []const u8,
    identity: [32]u8,
    application_bytes: []const u8,
) ![]u8 {
    var image_digest: [32]u8 = undefined;
    var assets_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(image, &image_digest, .{});
    std.crypto.hash.sha2.Sha256.hash(application_bytes, &assets_digest, .{});
    const image_hex = std.fmt.bytesToHex(image_digest, .lower);
    const identity_hex = std.fmt.bytesToHex(identity, .lower);
    const assets_hex = std.fmt.bytesToHex(assets_digest, .lower);
    return std.json.Stringify.valueAlloc(a, .{
        .native_host_contract = "unit-native-contract",
        .protocol = "agent-host/2.2",
        .client_mapping = "agent-client-values/1.1",
        .state_format = "agent-native-state/40",
        .optimize = "debug",
        .program_sha256 = @as([]const u8, &image_hex),
        .program_identity = @as([]const u8, &identity_hex),
        .application_assets_sha256 = @as([]const u8, &assets_hex),
        .dependencies = .{ .world = "unit-kosmos", .boundary = "unit-horos" },
        .compiler = .{ .version = "0.17.1" },
    }, .{});
}

pub fn requireUnpairedReference(service: anytype, prepared: native.kosmos.Prepared) !void {
    const owner = service.certifier.?;
    const Cert = native.kosmos.Diagnostics.Certification;
    var pair = try Cert.planned(owner.host, prepared) orelse return error.PairNotPlanned;
    for (0..2) |_| {
        try service.namespace.store.begin();
        errdefer service.namespace.store.rollback();
        try owner.importFence(pair, .{});
        try service.namespace.commit("certification.test-unpaired-reference");
        try std.testing.expect(try owner.fenced(pair));
        pair = try Cert.planned(owner.host, prepared) orelse return;
        try std.testing.expect(!try owner.fenced(pair));
    }
    return error.ReferenceNotSelected;
}

pub fn expectKeyLinearity(service: anytype, a: std.mem.Allocator) !void {
    const slots = try committedSlotKeys(service, a);
    defer a.free(slots);
    var keys = service.namespace.custody.keyIterator();
    while (keys.next()) |held| {
        const key = held.*;
        const count = keyHolders(service, slots, key);
        if (!count.mapped) return error.UnheldCustody;
        if (count.holders != 1) return error.CustodyHolders;
    }
    for (slots) |key|
        if (keyHolders(service, slots, key).holders != 1) return error.CustodyHolders;
    for (service.namespace.refusals.entries.items) |pending|
        if (keyHolders(service, slots, pending.key).holders != 1) return error.CustodyHolders;
}

fn keyHolders(
    service: anytype,
    slots: []const native.certification.Key,
    key: native.certification.Key,
) KeyHolders {
    var count: KeyHolders = .{};
    if (service.residents.active) |active| count.live(active.driver, key);
    const residents = service.residents;
    for (residents.entries[0..residents.count]) |parked|
        count.live(parked.active.driver, key);
    if (service.roots.reaper().holdsKey(key)) count.add(true);
    for (service.namespace.refusals.entries.items) |pending|
        count.add(contracts.eql(pending.key, key));
    for (slots) |slot| count.holders += @intFromBool(contracts.eql(slot, key));
    return count;
}

const KeyHolders = struct {
    holders: usize = 0,
    mapped: bool = false,

    fn add(self: *KeyHolders, held: bool) void {
        self.holders += @intFromBool(held);
        self.mapped = self.mapped or held;
    }

    fn live(
        self: *KeyHolders,
        driver: anytype,
        key: native.certification.Key,
    ) void {
        const custody = driver.custodyKey();
        self.add(custody != null and contracts.eql(custody.?, key));
        const slot = driver.slotKey();
        self.mapped = self.mapped or (slot != null and contracts.eql(slot.?, key));
    }
};

pub fn committedSlotKeys(service: anytype, a: std.mem.Allocator) ![]native.certification.Key {
    var keys: std.ArrayList(native.certification.Key) = .empty;
    errdefer keys.deinit(a);
    const state = native.testing.state;
    try slotKeysOf(service, a, &keys, state.RootOperation, "root_operation");
    try slotKeysOf(service, a, &keys, native.workspace.Work, "workspace_work");
    try slotKeysOf(service, a, &keys, state.ControllerResidual, "controller_residual");
    return keys.toOwnedSlice(a);
}

fn slotKeysOf(
    service: anytype,
    a: std.mem.Allocator,
    keys: *std.ArrayList(native.certification.Key),
    comptime Row: type,
    comptime kind: []const u8,
) !void {
    const store = &service.namespace.store;
    var query = try store.database.prepare(
        "SELECT id, task FROM records WHERE kind=?",
        &.{.{ .text = kind }},
    );
    defer query.deinit();
    while (try query.step() == .row) {
        const id = std.mem.bytesToValue([32]u8, try query.bytes(0));
        const task = std.mem.bytesToValue([16]u8, try query.bytes(1));
        const bytes = try store.recordBytes(a, kind, id, task) orelse return error.CorruptState;
        defer a.free(bytes);
        var row = try contracts.decodeOwned(Row, a, bytes);
        defer row.deinit();
        const outer = if (Row == native.testing.state.RootOperation)
            row.value.pending
        else
            row.value.outer_operation;
        const attempt = (outer orelse continue).attempt orelse continue;
        try keys.append(a, attempt.key);
    }
}

pub fn startYieldingWork(service: anytype, a: std.mem.Allocator, task: [16]u8) ![32]u8 {
    var b = horos.source.Builder.init(a);
    defer b.deinit();
    const unit = try b.scalar(void);
    const entry = try b.declare(&.{unit}, unit, &.{}, &.{});
    const repeat = try b.term(.{ .call = .{
        .function = entry,
        .arguments = &.{try b.constant(void, {})},
    } });
    try b.define(entry, try b.term(.{ .yield_then = repeat }));
    const document = try native.source_records.encode(a, b.module(entry, unit));
    var diagnostic: native.program_construction.Diagnostic = .{};
    const built = try service.workspaceBuild(a, "build", task, document, &diagnostic);
    const program = built.receipt.workspace.?;
    const started = try service.workspaceStart(a, "start", task, program, &.{}, .{
        .continuation = .owner_scheduled,
        .stop = .terminal,
    });
    return started.receipt.workspace.?;
}

pub fn buildSourceModule(
    service: anytype,
    a: std.mem.Allocator,
    task: [16]u8,
    op: []const u8,
    module: source.Module,
) ![32]u8 {
    const document = try native.source_records.encode(a, module);
    var diagnostic: native.program_construction.Diagnostic = .{};
    const built = try service.workspaceBuild(a, op, task, document, &diagnostic);
    return built.receipt.workspace.?;
}

pub fn observeSourceWork(
    service: anytype,
    a: std.mem.Allocator,
    op: []const u8,
    work: native.workspace.Work,
    observer_program: [32]u8,
    accumulator: contracts.workspace.Ref,
    level: @FieldType(contracts.workspace.GuestViewSelection, "level"),
    policy: contracts.workspace.ObserverPolicy,
) ![32]u8 {
    const observed = try service.workspaceObserve(a, op, work.task, .{
        .program = try workspaceRef(a, .program, observer_program),
        .source = .{
            .expected = .{
                .work = try workspaceRef(a, .work, work.id),
                .execution_revision = work.execution_revision,
                .control_revision = work.control_revision,
            },
            .realization_revision = work.realization_revision,
            .nodes = .{ .all = .{} },
            .level = level,
        },
        .accumulator = accumulator,
        .policy = policy,
    });
    return observed.receipt.workspace.?;
}

fn wrongAnswerSource(a: std.mem.Allocator, module: source.Module) !source.Module {
    const control = for (module.effects) |effect| {
        if (std.mem.startsWith(u8, effect.identity, "kosmos.semantic-service/")) {
            const advance = module.schemas[@intCast(effect.result)].sum[0];
            break module.schemas[@intCast(advance)].product[0];
        }
    } else return error.MissingServiceBridge;
    const bytes = module.schemas[@intCast(control)].sum[1];
    try std.testing.expect(module.schemas[@intCast(bytes)] == .bytes);
    const constants = try a.alloc(data.program.Literal, module.constants.len + 1);
    @memcpy(constants[0..module.constants.len], module.constants);
    constants[module.constants.len] = .{ .schema = bytes, .bytes = &.{ 1, 0 } };
    const values = try a.alloc(source.ast.Value, module.values.len + 1);
    @memcpy(values[0..module.values.len], module.values);
    values[module.values.len] = .{ .schema = bytes, .expression = .{
        .literal = module.constants.len,
    } };
    const terms = try a.dupe(source.ast.Term, module.terms);
    var changed: usize = 0;
    for (module.terms) |term| {
        if (term != .match_sum or module.values[
            @intCast(term.match_sum.value)
        ].schema != control) continue;
        try std.testing.expectEqual(@as(usize, 4), term.match_sum.cases.len);
        const body = term.match_sum.cases[1].body;
        const call = terms[@intCast(body)].call;
        try std.testing.expectEqual(@as(usize, 2), call.arguments.len);
        const arguments = try a.dupe(Id, call.arguments);
        arguments[1] = module.values.len;
        terms[@intCast(body)] = .{ .call = .{ .function = call.function, .arguments = arguments } };
        changed += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), changed);
    var result = module;
    result.values = values;
    result.constants = constants;
    result.terms = terms;
    return result;
}

pub fn guardReplyCandidate(
    a: std.mem.Allocator,
    service: anytype,
    work: native.workspace.Work,
    bytes: []const u8,
) !contracts.workspace.Ref {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const exported = (try kosmos.Compiler.exportSource(
        arena.allocator(),
        bytes,
        native.evaluator.referenceOf(bytes).digest,
        .{},
    )).source.lowering;
    const proposal = try native.source_records.encodeRecord(
        native.program_construction.CandidateDocument,
        a,
        .{
            .version = 1,
            .proposal = .{ .selected = try wrongAnswerSource(
                a,
                exported.selected.module,
            ), .steps = &.{} },
        },
    );
    const response = try service.workspaceCommand(a, "guard-reply-derive", work.task, .{
        .program = .{ .derive = .{
            .ancestor = .{ .work = .{
                .expected = .{
                    .work = try workspaceRef(a, .work, work.id),
                    .execution_revision = work.execution_revision,
                    .control_revision = work.control_revision,
                },
                .realization_revision = work.realization_revision,
            } },
            .program = try workspaceRef(a, .program, work.program),
            .proposal = .{ .json_text = .{ .bytes = proposal } },
        } },
    });
    return semanticReference(a, response, "candidate");
}

pub fn guardReplyCount(service: anytype, task: native.testing.state.TaskId) !i64 {
    var query = try service.namespace.store.database.prepare(
        "SELECT count(*) FROM records WHERE task=? AND kind='workspace_port_reply'",
        &.{.{ .blob = &task }},
    );
    defer query.deinit();
    try std.testing.expectEqual(.row, try query.step());
    return query.integer(0);
}

pub fn guardReplyOccurrence(
    a: std.mem.Allocator,
    service: anytype,
    work: native.workspace.Work,
) !contracts.Decoded(native.testing.occurrence.Occurrence) {
    const bytes = (try service.namespace.store.recordBytes(
        a,
        "occurrence",
        work.current_occurrence.?,
        work.task,
    )).?;
    defer a.free(bytes);
    return contracts.decodeOwned(native.testing.occurrence.Occurrence, a, bytes);
}

pub fn acquireGuardReply(
    a: std.mem.Allocator,
    service: anytype,
    work: native.workspace.Work,
) !@FieldType(contracts.workspace.Work, "interact") {
    const bytes = try service.namespace.store.object(a, work.current_port.?, null);
    defer a.free(bytes);
    var port = try contracts.decodeOwned(native.workspace.Port, a, bytes);
    defer port.deinit();
    const interaction: @FieldType(contracts.workspace.Work, "interact") = .{
        .expected = .{
            .work = try workspaceRef(a, .work, work.id),
            .execution_revision = work.execution_revision,
            .control_revision = work.control_revision,
        },
        .port = try workspaceRef(a, .port, port.value.id),
        .generation = port.value.generation,
        .command = .{ .resume_value = .{ .inline_json = .{
            .schema = try workspaceRef(a, .schema, port.value.interface.argument.digest),
            .json_text = .{ .bytes = "true" },
        } } },
    };
    _ = try service.workspaceInteract(a, "guard-reply-capture", work.task, interaction);
    return interaction;
}

pub fn assertWrongReplyState(
    a: std.mem.Allocator,
    service: anytype,
    initial: native.workspace.Work,
    reply: native.testing.state.Digest,
) !void {
    var work = try service.workspaceWork(a, initial.task, initial.id);
    defer work.deinit();
    try std.testing.expect(work.value.guard.?.initialized);
    const segment = work.value.guard.?.candidate_segment.?;
    try std.testing.expect(segment.guest_work > 0);
    const candidate_state = try service.namespace.store.object(a, segment.checkpoint, null);
    const candidate_observation = try service.namespace.store.object(a, segment.observation, null);
    var program = try service.workspaceProgram(a, initial.task, initial.program);
    defer program.deinit();
    const image = try service.namespace.store.object(a, program.value.description.image, null);
    const checkpoint = try service.namespace.store.object(a, initial.checkpoint, null);
    const acquired = try service.namespace.store.acquiredObject(a, reply, null);
    var bound = try data.invocation.decode(data.invocation.Result, a, acquired);
    defer bound.deinit();
    try std.testing.expectEqualSlices(u8, &.{1}, bound.value.value);
    const host = service.roots.host();
    const prepared = try host.prepare(service.allocator, image, .core);
    defer host.releasePrepared(prepared) catch |err| {
        std.debug.panic("reference preparation release failed: {s}", .{@errorName(err)});
    };
    const reference = try host.restore(
        prepared,
        service.allocator,
        checkpoint,
        kosmos.packaged_root,
    );
    defer expectCleanup(host.discardResident(reference));
    const publication = try host.publish(
        reference,
        .{ .encoded = a },
        .{ .reply = acquired },
        .{ .quantum = 256, .checkpoint = .receipt },
    );
    defer a.free(publication.outcome.encoded);
    defer service.allocator.free(publication.checkpoint.?.state);
    const observation = try host.runtimeObservation(reference, a);
    defer a.free(observation.observation);
    try std.testing.expectEqualSlices(u8, candidate_observation, observation.observation);
    try std.testing.expectEqual(publication.guest_work, segment.guest_work);
    try std.testing.expect(!std.mem.eql(u8, publication.checkpoint.?.state, candidate_state));
    var canonical = try data.state_image.decodeGraphBorrowed(a, candidate_state, .{});
    defer canonical.deinit();
    const guest = try data.program_image.Admitted.decode(a, image);
    defer guest.deinit();
    try data.state_admission.validateAdmitted(a, guest, canonical.state);
    try std.testing.expectEqual(.yielded, canonical.state.status);
}

pub fn semanticReference(
    a: std.mem.Allocator,
    response: contracts.workspace.Reply,
    field: []const u8,
) !contracts.workspace.Ref {
    if (response.disposition == .rejected)
        std.debug.print("semantic {s}: {s}\n", .{ field, response.observation_json.bytes });
    try std.testing.expectEqual(.observed, response.disposition);
    var parsed = try native.json.parseAsset(
        a,
        response.observation_json.bytes,
        response.observation_json.bytes.len,
    );
    defer parsed.deinit();
    const value = parsed.value.object.get(field) orelse {
        std.debug.print("missing semantic {s}: {s}\n", .{ field, response.observation_json.bytes });
        return error.MissingSemanticReference;
    };
    var reference = try native.values.fromJson(contracts.workspace.Ref, a, value);
    reference.id.bytes = try a.dupe(u8, reference.id.bytes);
    return reference;
}

pub fn semanticGuestProgram(
    a: std.mem.Allocator,
    service: anytype,
    task: native.testing.state.TaskId,
    label: []const u8,
) !native.testing.state.Digest {
    var builder = source.Builder.init(a);
    defer builder.deinit();
    const document = try native.source_records.encode(
        a,
        try @import("workspace_sources.zig").semanticGuest(&builder),
    );
    defer a.free(document);
    const built = try service.workspaceCommand(a, label, task, .{ .program = .{ .build = .{
        .source = .{ .json_text = .{ .bytes = document } },
        .source_kind = .source_records,
        .exposures = .{ .items = &.{
            .{ .effect = 0, .class = .input },
            .{ .effect = 1, .class = .observation },
            .{ .effect = 2, .class = .alternative },
        } },
    } } });
    return nativeIdentity(built.program.?);
}
