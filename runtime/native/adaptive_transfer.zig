const std = @import("std");
const contracts = @import("protean_contracts");
const cert = @import("certification.zig");
const state = @import("state.zig");
const storage = @import("store.zig");
const placement = @import("placement.zig");

pub const Grant = struct {
    transfer: state.Digest,
    ledger: cert.Ledger,
    selected: ?Replay = null,
    pending: ?cert.Selection = null,
    version: u32 = state.Archive.wire_version,

    const Replay = struct {
        job: cert.Job,
        slice: cert.Slice,
        evidence: ?state.Reference,
        cursor: ?state.Reference,
        origin: ?cert.Origin,
    };

    pub fn encode(self: Grant, a: std.mem.Allocator) ![]u8 {
        try self.validate();
        return contracts.encodeOwned(Grant, a, self);
    }

    pub fn decode(a: std.mem.Allocator, wire: []const u8) !Grant {
        var decoded = contracts.decodeOwned(Grant, a, wire) catch |err|
            return if (err == error.OutOfMemory) err else error.InvalidTransfer;
        defer decoded.deinit();
        try decoded.value.validate();
        return decoded.value;
    }

    pub fn references(
        self: Grant,
        present: []const state.Reference,
        out: *[4]state.Reference,
    ) ![]const state.Reference {
        const selected = self.selected orelse return &.{};
        const origin = selected.origin;
        const candidates = [_]?state.Reference{
            selected.evidence,
            selected.cursor,
            if (origin) |o| .{ .digest = o.image, .bytes = o.image_bytes } else null,
            if (origin) |o| .{ .digest = o.runtime, .bytes = o.runtime_bytes } else null,
        };
        var count: usize = 0;
        for (candidates) |candidate| {
            const ref = candidate orelse continue;
            if (try contains(present, ref) or try contains(out[0..count], ref)) continue;
            out[count] = ref;
            count += 1;
        }
        return out[0..count];
    }

    fn contains(list: []const state.Reference, ref: state.Reference) !bool {
        for (list) |item| if (contracts.eql(item.digest, ref.digest)) {
            if (item.bytes != ref.bytes) return error.InvalidTransfer;
            return true;
        };
        return false;
    }

    pub fn publication(self: Grant) ?cert.Job {
        const job = (self.selected orelse return null).job;
        return if (job.outcome == .publication) job else null;
    }

    pub fn validate(self: Grant) !void {
        if (self.version != state.Archive.wire_version) return error.InvalidTransfer;
        const ledger = self.ledger;
        if (ledger.spent > ledger.earned or ledger.reserved > ledger.unspent() or
            ledger.lost > ledger.spent or ledger.outstanding.empty() !=
            (ledger.outstanding.issuer == 0) or
            ledger.eligible > 1 or ledger.closed > 1) return error.InvalidTransfer;
        if (self.pending) |choice| {
            if (self.selected != null or choice.key.empty() or
                ledger.eligible == 0 or ledger.selections == 0 or choice.has_work > 1 or
                (choice.has_work == 0 and !std.mem.allEqual(u8, &choice.work, 0)) or
                !contracts.eql(choice.key, ledger.outstanding)) return error.InvalidTransfer;
            return;
        }
        const selected = self.selected orelse {
            if (!ledger.outstanding.empty() or ledger.reserved != 0) return error.InvalidTransfer;
            return;
        };
        const job = selected.job;
        const slice = selected.slice;
        if (ledger.outstanding.empty() or !contracts.eql(job.key, ledger.outstanding) or
            !contracts.eql(job.task, ledger.task) or job.obligation != .adaptive or
            job.phase != .pending or job.charged != 0 or !contracts.eql(slice.task, job.task) or
            !contracts.eql(slice.key, job.key) or job.runs != slice.number or slice.fuel != 1 or
            !@import("certification_runner.zig").validCharge(slice.nanoseconds) or
            job.has_work > 1 or (job.has_work == 0 and !std.mem.allEqual(u8, &job.work, 0)) or
            job.spent > ledger.consumed() or job.lost > job.spent) return error.InvalidTransfer;
        if (selected.evidence) |ref| if (ref.bytes != job.bytes) return error.InvalidTransfer;
        if (selected.cursor) |ref| {
            if (!contracts.eql(ref.digest, slice.authorized_cursor) or
                ref.bytes != slice.cursor_bytes) return error.InvalidTransfer;
        } else if (slice.cursor_bytes != 0) return error.InvalidTransfer;
        if (selected.origin) |o| if (!contracts.eql(o.runtime, o.artifact) or
            !contracts.eql(o.artifact, job.pair.artifact) or
            !contracts.eql(o.image, job.image)) return error.InvalidTransfer;
    }
};

fn bytes(
    a: std.mem.Allocator,
    store: *storage.Store,
    kind: cert.Kind,
    key: []const u8,
) !?[]u8 {
    return store.certification(a, @backingInt(kind), key);
}

fn fixed(
    comptime T: type,
    a: std.mem.Allocator,
    store: *storage.Store,
    kind: cert.Kind,
    key: []const u8,
) !?T {
    const data = try bytes(a, store, kind, key) orelse return null;
    defer a.free(data);
    if (data.len != @sizeOf(T)) return error.CorruptState;
    return std.mem.bytesToValue(T, data);
}

fn capture(
    a: std.mem.Allocator,
    store: *storage.Store,
    kind: cert.Kind,
    id: []const u8,
) !?state.Reference {
    const value = try bytes(a, store, kind, id) orelse return null;
    defer a.free(value);
    return try store.putObject(value);
}

fn transferableOrigin(
    a: std.mem.Allocator,
    store: *storage.Store,
    key: []const u8,
) !?cert.Origin {
    const origin = try fixed(cert.Origin, a, store, .origin, key) orelse return null;
    for ([_]state.Reference{
        .{ .digest = origin.image, .bytes = origin.image_bytes },
        .{ .digest = origin.runtime, .bytes = origin.runtime_bytes },
    }) |ref| {
        const actual = store.objectReference(ref.digest, null) catch |err|
            return if (err == error.MissingArtifact) null else err;
        if (actual.bytes != ref.bytes) return error.CorruptState;
    }
    return origin;
}

pub fn freeze(owner: *cert.Owner, intent: placement.Intent) !?cert.Job {
    if (intent.subject.work != null) return null;
    const task = intent.subject.task;
    if (!(try owner.budgetAuthority(task)).local()) return null;
    try owner.namespace.refusals.flush(owner.namespace);
    try owner.pruneSelection(task);
    const a = owner.allocator;
    const store = &owner.namespace.store;
    var grant: Grant = .{ .transfer = intent.transfer, .ledger = try owner.freezeBalance(task) };
    grant.pending = try owner.selection(task);
    if (grant.pending != null) {
        try store.deleteCertification(@backingInt(cert.Kind.adaptive_selection), &task);
    } else if (!grant.ledger.outstanding.empty()) {
        const id = std.mem.asBytes(&grant.ledger.outstanding);
        var job = try fixed(cert.Job, a, store, .job, id) orelse return error.CorruptState;
        if (owner.namespace.replay_active.holds(job.key)) return error.Busy;
        const slice = try owner.slice(job);
        cert.Owner.interruptCharge(&job, &grant.ledger);
        const origin_key = job.pair.artifact ++ job.image;
        grant.selected = .{
            .job = job,
            .slice = slice,
            .origin = try transferableOrigin(a, store, &origin_key),
            .cursor = try capture(a, store, .adaptive_cursor, id),
            .evidence = try capture(a, store, .evidence, id),
        };
        try owner.relinquish(job, .moved);
    }
    const wire = try grant.encode(a);
    defer a.free(wire);
    _ = try store.putObject(wire);
    try store.putCertification(@backingInt(cert.Kind.adaptive_transfer), &intent.transfer, wire);
    try store.deleteCertification(@backingInt(cert.Kind.ledger), &task);
    try owner.stageBudgetAuthority(task, intent.transfer, false);
    return grant.publication();
}

pub fn read(a: std.mem.Allocator, store: *storage.Store, transfer: state.Digest) !?Grant {
    const data = try bytes(a, store, .adaptive_transfer, &transfer) orelse return null;
    defer a.free(data);
    const grant = try Grant.decode(a, data);
    if (!contracts.eql(grant.transfer, transfer)) return error.CorruptState;
    return grant;
}

fn restore(owner: *cert.Owner, grant: Grant) !void {
    const a = owner.allocator;
    const store = &owner.namespace.store;
    const task = grant.ledger.task;
    if (!(try owner.ledger(task)).outstanding.empty()) return error.InvalidTransfer;
    if (grant.pending) |choice| {
        try store.putCertification(
            @backingInt(cert.Kind.adaptive_selection),
            &task,
            std.mem.asBytes(&choice),
        );
    }
    if (grant.selected) |selected| {
        const id = std.mem.asBytes(&selected.job.key);
        if (try bytes(a, store, .job, id)) |already| {
            a.free(already);
            return error.InvalidTransfer;
        }
        if (selected.origin) |origin| {
            const key = origin.artifact ++ origin.image;
            try store.putCertification(
                @backingInt(cert.Kind.origin),
                &key,
                std.mem.asBytes(&origin),
            );
        }
        try owner.adopt(selected.job);
        try store.putCertification(
            @backingInt(cert.Kind.adaptive_slice),
            id,
            std.mem.asBytes(&selected.slice),
        );
        try restoreBytes(a, store, .evidence, id, selected.evidence);
        try restoreBytes(a, store, .adaptive_cursor, id, selected.cursor);
    }
    try store.putCertification(
        @backingInt(cert.Kind.ledger),
        &task,
        std.mem.asBytes(&grant.ledger),
    );
    try owner.setBudgetAuthority(task, grant.transfer, true);
}

fn restoreBytes(
    a: std.mem.Allocator,
    store: *storage.Store,
    kind: cert.Kind,
    id: []const u8,
    reference: ?state.Reference,
) !void {
    const ref = reference orelse return;
    const value = try store.object(a, ref, null);
    defer a.free(value);
    try store.putCertification(@backingInt(kind), id, value);
}

pub fn accepted(
    owner: *cert.Owner,
    task: state.TaskId,
    intent: ?placement.Intent,
    grant: ?Grant,
) !void {
    if (intent) |transfer| {
        if (grant) |value| {
            if (transfer.subject.work != null or
                !contracts.eql(transfer.transfer, value.transfer) or
                !contracts.eql(value.ledger.task, task)) return error.InvalidTransfer;
            try value.validate();
            if (value.pending) |choice| try owner.namespace.store.putCertification(
                @backingInt(cert.Kind.adaptive_arrival),
                &task,
                std.mem.asBytes(&choice.key),
            );
            return restore(owner, value);
        }
        if (transfer.subject.work == null) {
            try owner.setBudgetAuthority(task, transfer.transfer, false);
            return;
        }
    }
    const authority = try owner.budgetAuthority(task);
    if (authority.explicit == 0 and !try owner.namespace.store.locallyAdmitted(task))
        try owner.setBudgetAuthority(task, @splat(0), false);
}

pub fn closeEscrow(
    owner: *cert.Owner,
    intent: placement.Intent,
    disposition: enum { restore, surrender },
) !void {
    if (intent.subject.work != null) return;
    const store = &owner.namespace.store;
    if (try read(owner.allocator, store, intent.transfer)) |grant| {
        if (!contracts.eql(grant.ledger.task, intent.subject.task)) return error.CorruptState;
        switch (disposition) {
            .restore => try restore(owner, grant),
            .surrender => {
                if (grant.selected) |replay| try owner.releaseExposure(replay.job, false);
                if (grant.pending != null) try store.deleteCertification(
                    @backingInt(cert.Kind.adaptive_arrival),
                    &grant.ledger.task,
                );
            },
        }
    }
    try store.deleteCertification(@backingInt(cert.Kind.adaptive_transfer), &intent.transfer);
}

test "transfer preserves selected publication identity and rejects incomplete grants" {
    const key: cert.Id = .{ .issuer = 3, .sequence = 4 };
    const task: state.TaskId = @splat(2);
    var grant: Grant = .{
        .transfer = @splat(1),
        .ledger = .{ .task = task, .outstanding = key, .eligible = 1, .selections = 1 },
        .selected = .{
            .job = .{
                .key = key,
                .task = task,
                .pair = std.mem.zeroes(cert.Code),
                .has_work = 1,
                .work = @splat(0),
                .image = @splat(2),
                .ordinal = 1,
                .revision = 1,
                .obligation = .adaptive,
                .outcome = .publication,
                .estimate = 1,
                .bytes = 0,
            },
            .slice = .{ .task = task, .key = key },
            .evidence = null,
            .cursor = null,
            .origin = null,
        },
    };
    try expectCompleteGrant(grant);
    grant.selected.?.job.has_work = 0;
    try expectCompleteGrant(grant);
    grant.selected.?.job.work = @splat(1);
    try std.testing.expectError(error.InvalidTransfer, grant.validate());
    grant.selected = null;
    grant.pending = .{ .key = key, .has_work = 1, .work = @splat(0) };
    try expectCompleteGrant(grant);
    grant.pending.?.key.issuer = 0;
    grant.ledger.outstanding.issuer = 0;
    try std.testing.expectError(error.InvalidTransfer, grant.validate());
}

fn expectCompleteGrant(grant: Grant) !void {
    const a = std.testing.allocator;
    const wire = try grant.encode(a);
    defer a.free(wire);
    try std.testing.expectEqualDeep(grant, try Grant.decode(a, wire));
    for (0..wire.len) |length|
        try std.testing.expectError(error.InvalidTransfer, Grant.decode(a, wire[0..length]));
}

test "E8 F9 Grant.validate accounts for ledger overrun in reserved budget" {
    const key: cert.Key = .{ .origin = @splat(9), .issuer = 1, .sequence = 9 };
    const task: state.TaskId = @splat(9);
    var grant: Grant = .{
        .transfer = @splat(8),
        .ledger = .{
            .task = task,
            .earned = 100,
            .spent = 60,
            .overrun = 30,
            .reserved = 20,
            .outstanding = key,
            .eligible = 1,
            .selections = 1,
        },
        .pending = .{ .key = key, .has_work = 0, .work = @splat(0) },
    };
    try std.testing.expectError(error.InvalidTransfer, grant.validate());
    grant.ledger.reserved = 10;
    try grant.validate();
}
