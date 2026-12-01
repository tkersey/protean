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

    const Replay = struct {
        job: cert.Job,
        slice: cert.Slice,
        evidence: ?state.Reference,
        cursor: ?state.Reference,
        origin: ?cert.Origin,
    };
    pub const Settled = struct {
        transfer: state.Digest,
        ledger: cert.Ledger,
        selected: ?Replay,
    };

    pub fn encode(self: Grant, a: std.mem.Allocator) ![]u8 {
        if (self.pending != null) return contracts.encodeOwned(Grant, a, self);
        return contracts.encodeOwned(Settled, a, .{
            .transfer = self.transfer,
            .ledger = self.ledger,
            .selected = self.selected,
        });
    }

    pub fn decode(a: std.mem.Allocator, wire: []const u8) !Grant {
        var consumed: usize = undefined;
        var base = try contracts.decodePrefixOwned(Settled, a, wire, &consumed);
        defer base.deinit();
        var grant: Grant = .{
            .transfer = base.value.transfer,
            .ledger = base.value.ledger,
            .selected = base.value.selected,
        };
        if (consumed != wire.len) {
            var suffix = try contracts.decodeOwned(?cert.Selection, a, wire[consumed..]);
            defer suffix.deinit();
            grant.pending = suffix.value orelse return error.InvalidTransfer;
        }
        try grant.validate();
        return grant;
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
        for (list) |item| if (std.meta.eql(item.digest, ref.digest)) {
            if (item.bytes != ref.bytes) return error.InvalidTransfer;
            return true;
        };
        return false;
    }

    pub fn validate(self: Grant) !void {
        const ledger = self.ledger;
        if (ledger.spent > ledger.earned or ledger.reserved > ledger.earned - ledger.spent or
            ledger.lost > ledger.spent or
            ledger.eligible > 1 or ledger.closed > 1) return error.InvalidTransfer;
        if (self.pending) |choice| {
            if (self.selected != null or choice.key.empty() or choice.key.issuer == 0 or
                ledger.eligible == 0 or ledger.selections == 0 or choice.has_work > 1 or
                (choice.has_work == 0 and !std.mem.allEqual(u8, &choice.work, 0)) or
                !std.meta.eql(choice.key, ledger.outstanding)) return error.InvalidTransfer;
            return;
        }
        const selected = self.selected orelse {
            if (!ledger.outstanding.empty() or ledger.reserved != 0) return error.InvalidTransfer;
            return;
        };
        const job = selected.job;
        const slice = selected.slice;
        if (ledger.outstanding.empty() or !std.meta.eql(job.key, ledger.outstanding) or
            !std.meta.eql(job.task, ledger.task) or job.obligation != .adaptive or
            job.phase != .pending or job.charged != 0 or !std.meta.eql(slice.task, job.task) or
            !std.meta.eql(slice.key, job.key) or job.runs != slice.number or slice.fuel != 1 or
            slice.nanoseconds < @import("certification_runner.zig").minimum_charge or
            slice.nanoseconds % std.time.ns_per_s != 0 or job.has_work > 1 or
            job.spent > ledger.consumed() or job.lost > job.spent) return error.InvalidTransfer;
        if (selected.evidence) |ref| if (ref.bytes != job.bytes) return error.InvalidTransfer;
        if (selected.cursor) |ref| {
            if (!std.meta.eql(ref.digest, slice.authorized_cursor) or
                ref.bytes != slice.cursor_bytes) return error.InvalidTransfer;
        } else if (slice.cursor_bytes != 0) return error.InvalidTransfer;
        if (selected.origin) |o| if (!std.meta.eql(o.artifact, job.pair.artifact) or
            !std.meta.eql(o.image, job.image)) return error.InvalidTransfer;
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

pub fn freeze(owner: *cert.Owner, intent: placement.Intent) !void {
    if (intent.subject.work != null) return;
    const task = intent.subject.task;
    if (!(try owner.budgetAuthority(task)).local()) return;
    const a = owner.allocator;
    const store = &owner.namespace.store;
    var grant: Grant = .{ .transfer = intent.transfer, .ledger = try owner.freezeBalance(task) };
    grant.pending = try owner.selection(task);
    if (grant.pending != null) {
        try store.deleteCertification(@backingInt(cert.Kind.adaptive_selection), &task);
    } else if (!grant.ledger.outstanding.empty()) {
        const id = std.mem.asBytes(&grant.ledger.outstanding);
        var job = try fixed(cert.Job, a, store, .job, id) orelse return error.CorruptState;
        if (owner.namespace.replay_active.load(.acquire) == job.key.sequence) return error.Busy;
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
        for ([_]cert.Kind{ .job, .adaptive_slice, .adaptive_cursor, .evidence }) |k|
            try store.deleteCertification(@backingInt(k), id);
    }
    try grant.validate();
    const wire = try grant.encode(a);
    defer a.free(wire);
    _ = try store.putObject(wire);
    try store.putCertification(@backingInt(cert.Kind.adaptive_transfer), &intent.transfer, wire);
    try store.deleteCertification(@backingInt(cert.Kind.ledger), &task);
    try owner.setBudgetAuthority(task, intent.transfer, false);
}

pub fn read(a: std.mem.Allocator, store: *storage.Store, transfer: state.Digest) !?Grant {
    const data = try bytes(a, store, .adaptive_transfer, &transfer) orelse return null;
    defer a.free(data);
    return try Grant.decode(a, data);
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
        try store.putCertification(@backingInt(cert.Kind.job), id, std.mem.asBytes(&selected.job));
        try store.putCertification(
            @backingInt(cert.Kind.adaptive_slice),
            id,
            std.mem.asBytes(&selected.slice),
        );
        try restoreBytes(a, store, .evidence, id, selected.evidence);
        try restoreBytes(a, store, .adaptive_cursor, id, selected.cursor);
        owner.queued +|= 1;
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
            if (transfer.subject.work != null or !std.meta.eql(transfer.transfer, value.transfer) or
                !std.meta.eql(value.ledger.task, task)) return error.InvalidTransfer;
            try value.validate();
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
    if (disposition == .restore) if (try read(owner.allocator, store, intent.transfer)) |grant|
        try restore(owner, grant);
    try store.deleteCertification(@backingInt(cert.Kind.adaptive_transfer), &intent.transfer);
}
