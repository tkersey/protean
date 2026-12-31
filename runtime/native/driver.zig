//! Stable-address evaluator storage, reachable only by the native task owner.
//! Environmental callbacks receive values/authority, never this handle.
const std = @import("std");
const contracts = @import("protean_contracts");
const builtin = @import("builtin");
const kosmos = @import("kosmos");
const data = @import("horos_data");
const Content = @import("protean_content").Content;
const Sha256 = @import("protean_content").Sha256;
const selections = @import("evaluator_options");

pub const Realization = if (watching) kosmos.Diagnostics.Realization else kosmos.Realization;
pub const root_base_quantum: u64 = 65536;
pub const turn_slice: u64 = 65536;

const watching = builtin.is_test;

const product_selection = optionRealization(kosmos.Realization, selections.product_realization);
const test_selection = optionRealization(Realization, selections.test_realization);

fn optionRealization(comptime Selection: type, comptime tag: []const u8) Selection {
    return std.meta.stringToEnum(Selection, tag) orelse
        @compileError("unknown Kosmos realization: " ++ tag);
}

pub const product_realization: kosmos.Realization = if (builtin.is_test)
    @compileError("test builds expose no default realization")
else
    product_selection;

pub fn referenceOf(bytes: []const u8) kosmos.Capsule.Reference {
    return capsuleReference(.of(bytes));
}

pub fn recordDigest(comptime T: type, value: T) [32]u8 {
    var digest: Sha256 = .init(.{});
    Record(T).hash(&digest, value);
    return digest.finalResult();
}

fn Record(comptime T: type) type {
    return struct {
        fn hash(digest: *Sha256, value: T) void {
            switch (@typeInfo(T)) {
                .void => {},
                .bool => digest.update(&.{@intFromBool(value)}),
                .int => |info| {
                    if (info.signedness != .unsigned or info.bits > 64)
                        @compileError("not a natural record field: " ++ @typeName(T));
                    natural(digest, value);
                },
                .@"enum" => |info| Record(info.tag_type).hash(digest, @backingInt(value)),
                .pointer => |info| {
                    if (info.size != .slice or info.child != u8)
                        @compileError("not a byte record field: " ++ @typeName(T));
                    natural(digest, value.len);
                    digest.update(value);
                },
                .array => |info| {
                    if (info.child != u8)
                        @compileError("not a byte record field: " ++ @typeName(T));
                    digest.update(&value);
                },
                .@"struct" => |info| inline for (info.field_names, info.field_types) |field, Field|
                    Record(Field).hash(digest, @field(value, field)),
                .@"union" => {
                    const tag = std.meta.activeTag(value);
                    Record(@TypeOf(tag)).hash(digest, tag);
                    switch (value) {
                        inline else => |field| Record(@TypeOf(field)).hash(digest, field),
                    }
                },
                else => @compileError("not a digested record: " ++ @typeName(T)),
            }
        }
    };
}

fn natural(digest: *Sha256, value: u64) void {
    var encoded: [10]u8 = undefined;
    const length = data.wire.naturalLength(value);
    var remaining = value;
    for (encoded[0..length], 1..) |*byte, position| {
        const continued: u8 = if (position < length) 0x80 else 0;
        byte.* = @as(u8, @as(u7, @truncate(remaining))) | continued;
        remaining >>= 7;
    }
    digest.update(encoded[0..length]);
}

fn capsuleReference(content: Content) kosmos.Capsule.Reference {
    return .{ .digest = content.reference.digest, .bytes = content.reference.bytes };
}

fn prepareOn(
    host: *kosmos.Host,
    a: std.mem.Allocator,
    image: []const u8,
    selected: Realization,
) !kosmos.Prepared {
    if (comptime watching) return kosmos.Diagnostics.prepare(host, a, image, selected);
    return host.prepare(a, image, selected);
}

fn formOf(host: *kosmos.Host, resident: kosmos.Resident) !Realization {
    if (comptime !watching) return host.residentRealization(resident);
    return kosmos.Diagnostics.realization(host, resident);
}

fn ownProducer(
    producer: kosmos.ProducingRoot,
    expected: kosmos.ProducingRoot,
) error{UnsupportedProducer}!void {
    if (!contracts.eql(producer, expected)) return error.UnsupportedProducer;
}

pub const Request = struct { control: data.invocation.Control, quantum: u64 };

pub const Handed = struct { control: data.invocation.Control, quantum: u64 };
pub const Handoff = union(enum) {
    start: []const u8,
    advance: Handed,
    publish: struct {
        handed: Handed,
        closes: bool,
        checkpoint: []const u8,
        outcome: []const u8,
    },
};
pub const Observer = struct {
    context: *anyopaque,
    handoff: *const fn (*anyopaque, [16]u8, Handoff) void,
};
const Watch = if (watching) ?struct { roots: *RootsStorage, subject: [16]u8 } else void;
const unwatched: Watch = if (watching) null else {};
const Observation = if (watching) ?Observer else void;
const unobserved: Observation = if (watching) null else {};
const Counted = if (watching) bool else void;
const uncounted: Counted = if (watching) false else {};
const Retired = if (watching) ?kosmos.Diagnostics.Statistics else void;
pub const Cut = enum { producer, undecodable, capacity, oversize };
pub threadlocal var refusals: if (watching) struct {
    cause: Cut = .producer,
    times: u32 = 0,
    fired: u32 = 0,
} else void = if (watching) .{} else {};
pub const RefusalSite = enum {
    publish,
    pump,
    advance,
    retain,
    copy,
    adopt,
    snapshot,
    runtime,
    observe,
    capsule,
    take,
    executing_pair,
};
pub threadlocal var kosmos_refusals: if (watching) struct {
    err: kosmos.Error = error.Busy,
    site: RefusalSite = .publish,
    times: u32 = 0,
    fired: u32 = 0,
} else void = if (watching) .{} else {};
pub threadlocal var owner_faults: if (watching) struct {
    times: u32 = 0,
    fired: u32 = 0,
} else void = if (watching) .{} else {};
pub threadlocal var outcomes: if (watching) struct {
    kind: enum { needs_capacity, undecodable } = .needs_capacity,
    times: u32 = 0,
    fired: u32 = 0,
} else void = if (watching) .{} else {};
const unretired: Retired = if (watching) null else {};

pub fn slicedRoot(producer: kosmos.ProducingRoot) bool {
    return producer == .authored;
}

pub const Certification = kosmos.Diagnostics.Certification;

pub const AttemptKey = extern struct {
    issuer: u64 = 0,
    sequence: u64 = 0,
    origin: [32]u8 = @splat(0),

    pub fn raw(self: AttemptKey) Certification.Key {
        return .{ .issuer = self.issuer, .sequence = self.sequence };
    }

    pub fn empty(self: AttemptKey) bool {
        return self.sequence == 0;
    }
};
pub const Subject = struct { task: [16]u8, work: ?[32]u8 = null };
pub fn matchAttemptRecord(
    record: []const u8,
    key: AttemptKey,
    pair: Certification.Pair,
) bool {
    return recordBinding(record, key, pair) == .matched;
}

const RecordBinding = union(enum) { invalid, base, matched, other: Certification.Pair };

fn recordBinding(
    record: []const u8,
    key: AttemptKey,
    pair: Certification.Pair,
) RecordBinding {
    var reader: data.wire.Reader = .{ .input = record };
    const contract_len = reader.natural() catch return .invalid;
    const contract = reader.take(contract_len) catch return .invalid;
    if (!std.mem.eql(u8, contract, "kosmos.certification/5")) return .invalid;
    const issuer = reader.fixed(u64) catch return .invalid;
    const sequence = reader.fixed(u64) catch return .invalid;
    if (issuer != key.issuer or sequence != key.sequence) return .invalid;
    const artifact = reader.take(32) catch return .invalid;
    if (!std.mem.eql(u8, artifact, &pair.artifact)) return .invalid;
    const has_pair = reader.natural() catch return .invalid;
    if (has_pair == 0) return .base;
    if (has_pair != 1) return .invalid;
    const pair_artifact = reader.take(32) catch return .invalid;
    const pair_compiler = reader.take(32) catch return .invalid;
    const pair_code = reader.take(32) catch return .invalid;
    if (!std.mem.eql(u8, pair_artifact, &pair.artifact)) return .invalid;
    if (std.mem.eql(u8, pair_compiler, &pair.compiler) and
        std.mem.eql(u8, pair_code, &pair.code)) return .matched;
    return .{ .other = .{
        .artifact = pair_artifact[0..32].*,
        .compiler = pair_compiler[0..32].*,
        .code = pair_code[0..32].*,
    } };
}

pub const Attempt = struct {
    key: AttemptKey,
    pair: Certification.Pair,
    record: []u8,
    slot: bool = false,
};
pub const Source = struct { prepared: kosmos.Prepared, image: kosmos.Capsule.Reference };
pub const MissingCapture = enum {
    no_program_slot,
    key_lease_unavailable,
    evidence_unavailable,
    unpaired_drop,
};
pub const Dropped = struct { key: AttemptKey, bytes: u64 };
pub const Omission = struct {
    pair: Certification.Pair,
    reason: MissingCapture,
    dropped: ?Dropped = null,

    pub fn carried(self: Omission) ?Omission {
        return if (self.dropped != null) self else null;
    }
};
pub const KeyEvent = enum { arm, hand, drop, settle, surrender };
const KeyObserver = *const fn (AttemptKey, KeyEvent) void;
pub threadlocal var key_observer: if (watching) ?KeyObserver else void =
    if (watching) null else {};

pub fn observeKey(key: AttemptKey, event: KeyEvent) void {
    if (comptime watching) if (key_observer) |observe| observe(key, event);
}

pub const CaptureSelection = union(enum) {
    skipped,
    omitted: MissingCapture,
    selected: AttemptKey,
    contingent: AttemptKey,
};
const Capture = union(enum) { captured: Attempt, missing: Omission };
pub const Refusal = Capture;
pub const Certifier = struct {
    context: *anyopaque,
    select: *const fn (
        *anyopaque,
        Subject,
        Certification.Pair,
        Source,
    ) anyerror!CaptureSelection,
    surrender: ?*const fn (*anyopaque, Subject, AttemptKey) anyerror!void = null,
    release: ?*const fn (*anyopaque, AttemptKey) void = null,
    hold: ?*const fn (*anyopaque, Subject) anyerror!bool = null,
};
pub const Certified = struct {
    pair: Certification.Pair,
    attempt: ?Attempt,
    executor: ?Certification.Executor = null,
    missing: MissingCapture = .evidence_unavailable,
    dropped: ?Dropped = null,
    contingent: ?Attempt = null,

    pub fn evidence(self: Certified) ?Attempt {
        std.debug.assert(self.attempt == null or self.contingent == null);
        return self.attempt orelse self.contingent;
    }

    pub fn droppedOmission(self: Certified) ?Omission {
        const lost = self.dropped orelse return null;
        return .{ .pair = self.pair, .reason = self.missing, .dropped = lost };
    }

    fn refusal(self: Certified) Refusal {
        if (self.evidence()) |attempt| return .{ .captured = attempt };
        return .{ .missing = .{
            .pair = self.pair,
            .reason = self.missing,
            .dropped = self.dropped,
        } };
    }
};

pub const Failure = enum {
    busy,
    registry,
    memory,
    capacity,
    semantic,

    pub fn of(err: anyerror) Failure {
        return switch (kosmos.Scope.code(err)) {
            error.Busy => .busy,
            error.RegistryFull => .registry,
            error.OutOfMemory => .memory,
            error.Capacity => .capacity,
            else => .semantic,
        };
    }
    pub fn drops(self: Failure) bool {
        return switch (self) {
            .memory, .capacity => true,
            .busy, .registry, .semantic => false,
        };
    }
    pub fn transient(self: Failure) bool {
        return switch (self) {
            .busy, .registry, .memory => true,
            .capacity, .semantic => false,
        };
    }
    pub fn settles(self: Failure) bool {
        return !self.transient();
    }
    pub fn retryable(self: Failure) bool {
        return switch (self) {
            .registry, .memory, .capacity => true,
            .busy, .semantic => false,
        };
    }
    pub fn deferrable(self: Failure) bool {
        return self != .semantic;
    }
};
pub fn transient(err: anyerror) bool {
    return Failure.of(err).transient();
}
pub const Owned = struct { certifier: Certifier, subject: Subject, revision: u64 };
pub const Settling = struct {
    subject: Subject,
    revision: u64,
    image: [32]u8,
    allocator: std.mem.Allocator,

    pub fn free(self: Settling, settlement: Settlement) void {
        if (settlement == .captured) self.allocator.free(settlement.captured.record);
    }
};
pub const Execution = union(enum) {
    certified: Owned,
    reference,
    parked,

    fn owned(self: Execution) ?Owned {
        return switch (self) {
            .certified => |value| value,
            .reference, .parked => null,
        };
    }
};
const Armed = struct {
    key: AttemptKey,
    pair: Certification.Pair,
    slot: bool = false,
    contingent: bool = false,
    settled: bool = false,

    fn capture(
        self: Armed,
        a: std.mem.Allocator,
        record: []u8,
        downgrade: ?Certification.Pair,
    ) !?Attempt {
        switch (recordBinding(record, self.key, self.pair)) {
            .matched => return .{ .key = self.key, .pair = self.pair, .record = record },
            .base => {
                a.free(record);
                return null;
            },
            .other => |actual| {
                a.free(record);
                if (downgrade) |expected| if (contracts.eql(actual, expected)) return null;
                return error.InvalidState;
            },
            .invalid => {
                a.free(record);
                return error.InvalidState;
            },
        }
    }
};
pub const Unselected = struct { pair: Certification.Pair, reason: MissingCapture };
pub const DropReport = struct {
    pair: Certification.Pair,
    key: AttemptKey,
    started: bool,
    bytes: ?u64,
    held: bool = false,
};
const HandedKey = struct { key: AttemptKey, slot: bool = false };
const Carried = union(enum) {
    none,
    armed: Armed,
    handed: HandedKey,
    unselected: Unselected,
    dropped: DropReport,

    fn omission(self: Carried) ?Omission {
        return switch (self) {
            .unselected => |held| .{ .pair = held.pair, .reason = held.reason },
            .dropped => |held| .{
                .pair = held.pair,
                .reason = .evidence_unavailable,
                .dropped = if (held.started)
                    .{ .key = held.key, .bytes = held.bytes orelse 0 }
                else
                    null,
            },
            .none, .armed, .handed => null,
        };
    }
    fn of(saved: Omission) Carried {
        const dropped = saved.dropped orelse
            return .{ .unselected = .{ .pair = saved.pair, .reason = saved.reason } };
        return .{ .dropped = .{
            .pair = saved.pair,
            .key = dropped.key,
            .started = true,
            .bytes = dropped.bytes,
        } };
    }
};
pub const Teardown = enum { retire, discard, close, fenced_retire };
const Ending = struct {
    teardown: Teardown,
    key: ?AttemptKey,
    resident: bool = true,
    program: bool,
};
const Life = union(enum) { live, ending: Ending, ended };
pub const EndEffect = enum { teardown, release, private };
pub threadlocal var teardown_faults: if (watching) struct {
    err: anyerror = error.Busy,
    effect: EndEffect = .teardown,
    requested_teardown: ?Teardown = null,
    after: ?*const u32 = null,
    times: u32 = 0,
    fired: u32 = 0,
} else void = if (watching) .{} else {};
fn endFault(effect: EndEffect) !void {
    if (comptime watching) if (teardown_faults.times != 0 and teardown_faults.effect == effect) {
        if (teardown_faults.after) |counter| if (counter.* == 0) return;
        teardown_faults.times -= 1;
        teardown_faults.fired += 1;
        return teardown_faults.err;
    };
}
pub const Private = struct {
    host: ?*kosmos.Host = null,
    runtimes: [2]?kosmos.RuntimeArtifact = .{ null, null },

    pub fn release(self: *Private) !void {
        const host = self.host orelse return;
        try endFault(.private);
        for (&self.runtimes) |*slot| if (slot.*) |runtime| {
            try host.releaseRuntime(runtime);
            slot.* = null;
        };
        try host.destroy();
        self.host = null;
    }
};
pub threadlocal var kosmos_calls: if (watching) struct {
    begin_advance: u32 = 0,
    retain_capsule: u32 = 0,
    copy_record: u32 = 0,
    adopt: u32 = 0,
} else void = if (watching) .{} else {};
fn kosmosCall(comptime site: []const u8) void {
    if (comptime watching) @field(kosmos_calls, site) += 1;
}
pub const Settlement = Refusal;
pub fn Outcome(comptime T: type) type {
    return union(enum) {
        ok: T,
        refused: Driver.Refused,

        pub fn value(self: @This(), owner: anytype) !T {
            return switch (self) {
                .ok => |held| held,
                .refused => |refused| owner.failed(refused),
            };
        }
    };
}

pub const Reaper = struct {
    head: ?*anyopaque = null,

    fn asDriver(ptr: *anyopaque) *Driver {
        return @ptrCast(@alignCast(ptr));
    }
    pub fn push(self: *Reaper, driver: *Driver) void {
        std.debug.assert(driver.storage().life == .ending);
        if (self.holds(driver)) return;
        driver.storage().reap_next = if (self.head) |ptr| asDriver(ptr) else null;
        self.head = driver;
    }
    pub fn empty(self: *const Reaper) bool {
        return self.head == null;
    }
    pub fn holds(self: *const Reaper, driver: *Driver) bool {
        var next = if (self.head) |ptr| asDriver(ptr) else null;
        while (next) |held| : (next = held.storage().reap_next) if (held == driver) return true;
        return false;
    }
    pub fn holdsKey(self: *const Reaper, key: AttemptKey) bool {
        var next = if (self.head) |ptr| asDriver(ptr) else null;
        while (next) |held| : (next = held.storage().reap_next) {
            const custody = held.custodyKey() orelse continue;
            if (contracts.eql(custody, key)) return true;
        }
        return false;
    }
    pub fn reapOne(self: *Reaper) !bool {
        const ptr = self.head orelse return false;
        const driver = asDriver(ptr);
        try driver.end(.discard);
        self.head = driver.storage().reap_next;
        try driver.destroy();
        return true;
    }
    pub fn drain(self: *Reaper) !void {
        while (try self.reapOne()) {}
    }
    pub fn adopt(self: *Reaper, other: *Reaper) void {
        while (other.head) |ptr| {
            const driver = asDriver(ptr);
            other.head = driver.storage().reap_next;
            self.push(driver);
        }
    }
};

pub fn endOrReap(driver: *Driver, teardown: Teardown, reaper: *Reaper) !void {
    if (reaper.holds(driver)) return;
    if (!driver.live() and !driver.ending()) {
        driver.freeEnded();
        return;
    }
    driver.end(teardown) catch |err| {
        if (!driver.live()) driver.reapInto(reaper);
        return err;
    };
    driver.freeEnded();
}

pub fn discardOrReap(driver: *Driver, reaper: *Reaper) void {
    endOrReap(driver, .discard, reaper) catch {
        std.debug.assert(reaper.holds(driver));
        if (driver.storage().life.ending.resident) driver.fenceResident();
    };
}

const SegmentOrigin = struct {
    input: kosmos.Capsule.Reference,
    image: kosmos.Capsule.Reference,
    runtime: kosmos.Digest,
    initial: bool,
    begun: ?struct { control: [32]u8, quantum: u64 } = null,
};

const DeferredAdopt = struct {
    resolved: ?kosmos.Resolved,
    pair: Certification.Pair,
    key: AttemptKey,
    bytes: u64,
    record: ?[]u8 = null,
};

const TurnStart = struct {
    origin: u64,
    baseline: u64,
    prior: ?Certification.Pair = null,
    before_publish: ?u64 = null,

    fn position(self: *const TurnStart, revision: u64) !u64 {
        const closing = try std.math.sub(u64, revision, self.before_publish orelse revision);
        const adoption = closing % 2;
        return std.math.sub(u64, revision - adoption, self.origin - self.baseline);
    }
};

const Storage = struct {
    parent: std.mem.Allocator,
    program: *Program,
    resident: kosmos.Resident,
    checkpoint: ?kosmos.Checkpoint,
    capsule: ?kosmos.CapsuleReceipt,
    capsule_provenance: ?kosmos.Capsule.Provenance,
    segment_origin: ?SegmentOrigin,
    origin_checkpoint: ?kosmos.Capsule.Reference = null,
    handed_control: ?[32]u8 = null,
    continuation_only: bool = false,
    parked: bool = false,
    floored_resident: bool = false,
    advance: union(enum) {
        ready: u64,
        advancing: TurnStart,
        published: u64,
        published_advance: TurnStart,
    } = .{ .ready = 0 },
    producer: kosmos.ProducingRoot,
    owned: ?Owned = null,
    attempt: Carried = .none,
    evidence: ?[]u8 = null,
    life: Life = .live,
    fence: ?ResidentFence = null,
    deferred: ?DeferredAdopt = null,
    private: Private = .{},
    reap_next: ?*Driver = null,
    watch: Watch = unwatched,
    counted: Counted = uncounted,

    fn host(self: *const Storage) *kosmos.Host {
        return self.program.storage().host;
    }
};

const ProgramStorage = struct {
    parent: std.mem.Allocator,
    host: *kosmos.Host,
    prepared: kosmos.Prepared,
    core_reference: ?kosmos.Prepared = null,
    baseline: ?kosmos.Prepared = null,
    image_bytes: []u8,
    image: kosmos.Capsule.Reference,
    realization: Realization,
    artifact: kosmos.RuntimeArtifact,
    runtime: kosmos.Digest,
    approval: kosmos.Approval,
    residents: usize = 0,
    refs: usize = 0,
    driver_owned: bool = false,
    prepared_held: bool = true,
    artifact_held: bool = true,
};

pub const host_capacities: kosmos.Host.Capacities = .{
    .prepared = 256,
    .resident = 256,
    .runtime = 256,
    .experiment = 16,
};

pub const check_capacities: kosmos.Checks.Capacities = .{ .plans = host_capacities.prepared };

pub const Program = opaque {
    fn storage(self: *Program) *ProgramStorage {
        return @ptrCast(@alignCast(self));
    }
    pub fn open(
        a: std.mem.Allocator,
        host: *kosmos.PackageHost,
        image: Content,
        selected: Realization,
    ) !*Program {
        return openSelected(a, host, image, null, selected);
    }
    /// Runtime selection is made by the task owner after artifact approval.
    pub fn openSelected(
        a: std.mem.Allocator,
        package: *kosmos.PackageHost,
        image: Content,
        runtime: ?kosmos.RuntimeArtifact,
        selected: Realization,
    ) !*Program {
        return openWithHost(
            a,
            kosmos.recordingHost(package),
            image.bytes,
            capsuleReference(image),
            runtime,
            selected,
        );
    }
    fn openWithHost(
        a: std.mem.Allocator,
        host: *kosmos.Host,
        image_bytes: []const u8,
        image_ref: kosmos.Capsule.Reference,
        runtime: ?kosmos.RuntimeArtifact,
        selected: Realization,
    ) !*Program {
        if (runtime != null and selected != .core) return error.InvalidInput;
        const owner = try a.create(ProgramStorage);
        errdefer a.destroy(owner);
        const copied_image = try a.dupe(u8, image_bytes);
        errdefer a.free(copied_image);
        const approval: kosmos.Approval = if (runtime) |artifact|
            try host.approval(artifact, a)
        else
            .{};
        const prepared = if (runtime) |artifact|
            try host.prepareWithRuntime(a, copied_image, artifact, approval.policy())
        else
            try prepareOn(host, a, copied_image, selected);
        errdefer unwound(release(host, prepared));
        const artifact = try host.retainRuntime(prepared);
        errdefer unwound(releaseRuntime(host, artifact));
        owner.* = .{
            .parent = a,
            .host = host,
            .prepared = prepared,
            .image_bytes = copied_image,
            .image = image_ref,
            .realization = selected,
            .artifact = artifact,
            .runtime = try host.artifactIdentity(artifact),
            .approval = approval,
        };
        if (selected != .core) owner.core_reference = try host.derive(prepared, .core);
        return @ptrCast(owner);
    }
    fn retarget(
        self: *Program,
        a: std.mem.Allocator,
        selected: kosmos.RuntimeArtifact,
    ) !?*Program {
        const owner = self.storage();
        const identity = try owner.host.artifactIdentity(selected);
        if (std.mem.eql(u8, &identity, &owner.runtime)) return null;
        return openWithHost(a, owner.host, owner.image_bytes, owner.image, selected, .core);
    }
    fn realization(self: *Program) Realization {
        return self.storage().realization;
    }
    fn census(self: *Program) kosmos.Diagnostics.Census {
        const owner = self.storage();
        return .{
            .prepared = @as(usize, @intFromBool(owner.prepared_held)) +
                @intFromBool(owner.core_reference != null) +
                @intFromBool(owner.baseline != null),
            .resident = owner.residents,
            .runtime = @intFromBool(owner.artifact_held),
            .experiment = 0,
        };
    }
    fn packages(self: *Program, image: kosmos.Capsule.Reference, runtime: kosmos.Digest) bool {
        const owner = self.storage();
        return contracts.eql(image, owner.image) and std.mem.eql(u8, &runtime, &owner.runtime);
    }
    fn packaged(self: *Program) kosmos.Digest {
        return self.storage().runtime;
    }
    fn reference(self: *Program) kosmos.Prepared {
        const owner = self.storage();
        std.debug.assert(owner.core_reference != null or owner.realization == .core);
        return owner.core_reference orelse owner.prepared;
    }
    fn base(self: *Program) !kosmos.Prepared {
        const owner = self.storage();
        if (owner.baseline) |prepared| return prepared;
        const prepared = try kosmos.Diagnostics.deriveBase(owner.host, self.reference());
        owner.baseline = prepared;
        return prepared;
    }
    fn executable(self: *Program, execution: Execution) !kosmos.Prepared {
        const owner = self.storage();
        if (execution != .reference or owner.realization != .core) return owner.prepared;
        return self.base();
    }
    fn source(self: *Program) Source {
        return .{ .prepared = self.reference(), .image = self.storage().image };
    }
    pub fn close(self: *Program) !void {
        const owner = self.storage();
        if (owner.residents != 0 or owner.refs != 0) return error.UnfinishedSession;
        try self.releaseHandles();
        self.freeStorage();
    }
    fn releaseHandles(self: *Program) !void {
        const owner = self.storage();
        if (owner.baseline) |prepared| {
            try release(owner.host, prepared);
            owner.baseline = null;
        }
        if (owner.core_reference) |core| {
            try release(owner.host, core);
            owner.core_reference = null;
        }
        if (owner.prepared_held) {
            try release(owner.host, owner.prepared);
            owner.prepared_held = false;
        }
        if (owner.artifact_held) {
            try releaseRuntime(owner.host, owner.artifact);
            owner.artifact_held = false;
        }
    }
    fn freeStorage(self: *Program) void {
        const owner = self.storage();
        owner.parent.free(owner.image_bytes);
        owner.parent.destroy(owner);
    }
    fn destroyUnreferenced(self: *Program) void {
        unwound(self.close());
    }
    /// Independent guest admission under this owner's already admitted runtime.
    pub fn prepare(self: *Program, a: std.mem.Allocator, image: []const u8) !kosmos.Prepared {
        const owner = self.storage();
        return owner.host.prepareWithRuntime(a, image, owner.artifact, owner.approval.policy());
    }
    pub fn retainRuntime(self: *Program) !kosmos.RuntimeArtifact {
        const owner = self.storage();
        return owner.host.copyRuntime(owner.artifact);
    }
};

fn capsuleProvenance(a: std.mem.Allocator, bytes: []const u8) !kosmos.Capsule.Provenance {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    return (try kosmos.Capsule.read(arena.allocator(), bytes)).record.provenance;
}

fn release(host: *kosmos.Host, prepared: kosmos.Prepared) !void {
    try host.releasePrepared(prepared);
}

fn releaseRuntime(host: *kosmos.Host, runtime: kosmos.RuntimeArtifact) !void {
    try host.releaseRuntime(runtime);
}

fn releaseForTest(host: *kosmos.Host, runtime: kosmos.RuntimeArtifact) void {
    releaseRuntime(host, runtime) catch |err|
        std.debug.panic("runtime release failed: {s}", .{@errorName(err)});
}

fn unwound(result: anyerror!void) void {
    result catch |err| std.log.warn("an unwinding release failed: {s}", .{@errorName(err)});
}

const Custody = struct {
    capsule: ?kosmos.CapsuleReceipt = null,
    checkpoint: ?kosmos.Checkpoint = null,
    provenance: ?kosmos.Capsule.Provenance = null,
};

const Retirement = enum { transferred, released, projected };

fn retireResident(
    host: *kosmos.Host,
    resident: kosmos.Resident,
    a: std.mem.Allocator,
    custody: Custody,
) !Retirement {
    const issued = if (custody.capsule) |receipt|
        receipt.ticket.outer_revision
    else if (custody.checkpoint) |receipt|
        receipt.ticket.outer_revision
    else
        null;
    if (issued) |revision| {
        const current = try host.residentRevision(resident);
        if (revision < current) return projectResident(host, resident, a, custody.provenance);
    }
    if (custody.capsule) |receipt| {
        try host.transferCapsule(resident, receipt, .outer_execution);
        return .transferred;
    }
    if (custody.checkpoint) |receipt| {
        try host.transferCheckpoint(resident, receipt);
        return .transferred;
    }
    host.releaseResident(resident) catch |err| switch (kosmos.Scope.code(err)) {
        error.InvalidState => return projectResident(host, resident, a, custody.provenance),
        else => return err,
    };
    return .released;
}

fn projectResident(
    host: *kosmos.Host,
    resident: kosmos.Resident,
    a: std.mem.Allocator,
    provenance: ?kosmos.Capsule.Provenance,
) !Retirement {
    const state = host.takeCheckpoint(resident, a) catch |err| {
        if (kosmos.Scope.code(err) != error.GuestCutUnavailable) return err;
        const receipt = try host.publishCapsule(
            resident,
            a,
            .outer_execution,
            provenance orelse return err,
        );
        defer a.free(receipt.capsule);
        try host.transferCapsule(resident, receipt, .outer_execution);
        return .projected;
    };
    a.free(state.state);
    return .projected;
}

pub const Driver = opaque {
    fn storage(self: *Driver) *Storage {
        return @ptrCast(@alignCast(self));
    }

    pub fn open(
        a: std.mem.Allocator,
        host: *kosmos.PackageHost,
        image: Content,
        instance: data.invocation.Instance,
        execution: Execution,
    ) !*Driver {
        return openSelected(a, host, image, instance, null, execution);
    }
    pub fn openSelected(
        a: std.mem.Allocator,
        host: *kosmos.PackageHost,
        image: Content,
        instance: data.invocation.Instance,
        runtime: ?kosmos.RuntimeArtifact,
        execution: Execution,
    ) !*Driver {
        return openFloored(a, host, image, instance, runtime, execution, 0);
    }
    pub fn openFloored(
        a: std.mem.Allocator,
        host: *kosmos.PackageHost,
        image: Content,
        instance: data.invocation.Instance,
        runtime: ?kosmos.RuntimeArtifact,
        execution: Execution,
        floor: u64,
    ) !*Driver {
        const program = try Program.openSelected(a, host, image, runtime, .core);
        errdefer program.destroyUnreferenced();
        const driver = try startFloored(a, program, instance, execution, floor);
        program.storage().driver_owned = true;
        return driver;
    }
    /// The owning task supplies the authenticated capsule verifier. Content
    /// admission alone never installs a resident in the active owner.
    pub fn openCapsule(
        a: std.mem.Allocator,
        host: *kosmos.PackageHost,
        image: Content,
        runtime: ?kosmos.RuntimeArtifact,
        bytes: []const u8,
        verifier: kosmos.Capsule.Verifier,
        origin: ?u64,
        attempt: ?Attempt,
        omitted: ?Omission,
        execution: Execution,
    ) !*Driver {
        if ((origin == null) != (execution == .parked)) return error.InvalidArchive;
        if (attempt != null and (omitted != null or execution.owned() == null))
            return error.InvalidArchive;
        if (attempt) |held| if (!matchAttemptRecord(held.record, held.key, held.pair))
            return error.InvalidArchive;
        const prior: ?Certification.Pair = if (attempt) |held|
            held.pair
        else if (omitted) |missing|
            if (missing.reason == .unpaired_drop) null else missing.pair
        else
            null;
        const driver = try restoreCapsule(
            a,
            host,
            image,
            runtime,
            bytes,
            verifier,
            execution,
            prior,
        );
        const owner = driver.storage();
        if (origin) |at| owner.advance = .{ .advancing = .{
            .origin = at,
            .baseline = at,
            .prior = if (execution.owned() != null) prior else null,
        } };
        if (execution.owned() != null) {
            if (omitted) |saved| owner.attempt = .of(saved);
        }
        if (attempt) |held| driver.adoptSlot(held);
        return driver;
    }
    fn restoreCapsule(
        a: std.mem.Allocator,
        host: *kosmos.PackageHost,
        image: Content,
        runtime: ?kosmos.RuntimeArtifact,
        bytes: []const u8,
        verifier: kosmos.Capsule.Verifier,
        execution: Execution,
        prior: ?Certification.Pair,
    ) !*Driver {
        const provenance = try capsuleProvenance(a, bytes);
        const program = try Program.openSelected(a, host, image, runtime, .core);
        errdefer program.destroyUnreferenced();
        const owner = try a.create(Storage);
        errdefer a.destroy(owner);
        const selected = try program.executable(execution);
        const confined = execution.owned() != null and (prior == null or
            !contracts.eql(try Certification.planned(program.storage().host, selected), prior));
        const prepared = if (confined) try program.base() else selected;
        const approval = program.storage().approval;
        const resident = kosmos.recordingHost(host).restoreCapsule(
            prepared,
            a,
            bytes,
            verifier,
            null,
            approval.policy(),
        ) catch |err|
            return if (kosmos.Scope.code(err) == error.UnauthorizedCapsule)
                error.InvalidArchive
            else
                err;
        owner.* = .{
            .parent = a,
            .program = program,
            .resident = resident,
            .continuation_only = confined,
            .parked = execution == .parked,
            .checkpoint = null,
            .capsule = null,
            .capsule_provenance = provenance,
            .segment_origin = null,
            .producer = approval.producer,
            .owned = execution.owned(),
        };
        program.storage().driver_owned = true;
        program.storage().residents += 1;
        program.storage().refs += 1;
        return @ptrCast(owner);
    }

    pub fn bindFence(self: *Driver, context: *anyopaque, fence: *const fn (*anyopaque) void) void {
        const owner = self.storage();
        std.debug.assert(owner.fence == null);
        owner.fence = .{ .context = context, .fence = fence };
    }
    fn fenceResident(self: *Driver) void {
        const fence = self.storage().fence orelse return;
        kosmos.Scope.unrecorded(ResidentFence.apply, .{fence});
    }
    fn watch(self: *Driver, roots: *RootsStorage, subject: [16]u8) void {
        if (comptime !watching) return;
        self.storage().watch = .{ .roots = roots, .subject = subject };
    }
    fn handoff(self: *Driver, event: Handoff) void {
        if (comptime !watching) return;
        const watched = self.storage().watch orelse return;
        const observer = watched.roots.observer orelse return;
        observer.handoff(observer.context, watched.subject, event);
    }

    fn realization(self: *Driver) !Realization {
        const owner = self.storage();
        if (owner.life != .live) return error.InvalidState;
        return formOf(owner.host(), owner.resident);
    }
    fn requireCore(self: *Driver) !void {
        if (try self.realization() != .core) return error.InvalidState;
    }
    pub fn outerRevision(self: *Driver) !u64 {
        const owner = self.storage();
        if (owner.life != .live) return error.InvalidState;
        return owner.host().residentRevision(owner.resident);
    }
    pub fn turnRevision(self: *Driver) !u64 {
        const revision = try self.outerRevision();
        return switch (self.storage().advance) {
            .ready, .published => |floor| @max(1, floor),
            .advancing, .published_advance => |*begun| begun.position(revision),
        };
    }
    pub fn readyAt(self: *Driver, floor: ?u64) bool {
        return self.storage().advance == .ready and self.turnBaseline() == @max(1, floor orelse 0);
    }
    pub fn turnBaseline(self: *Driver) u64 {
        return switch (self.storage().advance) {
            .ready, .published => |floor| @max(1, floor),
            .advancing, .published_advance => |begun| begun.baseline,
        };
    }
    fn turnOrigin(self: *Driver) !u64 {
        return switch (self.storage().advance) {
            .advancing => |begun| begun.origin,
            .ready, .published, .published_advance => error.InvalidState,
        };
    }
    fn checkpointFloor(self: *Driver) !u64 {
        return switch (self.storage().advance) {
            .ready => |floor| floor,
            .advancing => self.outerRevision(),
            .published, .published_advance => 0,
        };
    }
    fn acceptPublication(self: *Driver) void {
        const owner = self.storage();
        switch (owner.advance) {
            .published, .published_advance => owner.advance = .{ .ready = 0 },
            .ready, .advancing => {},
        }
    }
    fn snapshot(self: *Driver, a: std.mem.Allocator) !Outcome([]u8) {
        const owner = self.storage();
        if (owner.life != .live) return error.InvalidState;
        const rooted = switch (try self.call(snapshotCall, .{a})) {
            .ok => |value| value,
            .refused => |refused| return .{ .refused = refused },
        };
        errdefer a.free(rooted.state);
        try ownProducer(rooted.producer, owner.producer);
        return .{ .ok = rooted.state };
    }
    fn snapshotCall(self: *Driver, a: std.mem.Allocator) kosmos.Failure!kosmos.RootedCheckpoint {
        try injected(.snapshot);
        const owner = self.storage();
        return owner.host().checkpoint(owner.resident, a);
    }
    pub fn observeStatistics(self: *Driver) !void {
        const owner = self.storage();
        if (owner.life != .live) return error.InvalidState;
        try kosmos.Diagnostics.observeStatistics(owner.host(), owner.resident);
        owner.counted = true;
    }
    fn retiring(self: *Driver) Retired {
        if (comptime !watching) return unretired;
        const owner = self.storage();
        if (owner.watch == null or !owner.counted) return null;
        return kosmos.Diagnostics.statistics(owner.host(), owner.resident) catch null;
    }
    fn keepStatistics(self: *Driver, before: Retired, retirement: Retirement) void {
        if (comptime !watching) return;
        const owner = self.storage();
        const watched = owner.watch orelse return;
        if (!owner.counted) return;
        watched.roots.retired = if (retirement == .projected) null else before;
    }
    pub fn statistics(self: *Driver) !kosmos.Diagnostics.Statistics {
        const owner = self.storage();
        if (owner.life != .live) return error.InvalidState;
        return kosmos.Diagnostics.statistics(owner.host(), owner.resident);
    }
    pub fn runtimeBinding(self: *Driver) !kosmos.Capsule.Binding {
        try self.requireCore();
        const owner = self.storage();
        return owner.host().runtimeBinding(owner.resident);
    }
    pub fn runtimeBytes(self: *Driver, a: std.mem.Allocator) !Outcome([]u8) {
        if (self.storage().life != .live) return error.InvalidState;
        return self.call(runtimeCall, .{a});
    }
    fn runtimeCall(self: *Driver, a: std.mem.Allocator) kosmos.Failure![]u8 {
        try injected(.runtime);
        const owner = self.storage();
        const host = owner.host();
        const runtime = try host.residentRuntime(owner.resident);
        const bytes = host.encodeRuntime(runtime, a) catch |err| {
            const resolved = kosmos.resolve(err);
            unwound(kosmos.Scope.unrecorded(releaseRuntime, .{ host, runtime }));
            return kosmos.Scope.reraise(resolved.failure, resolved.reason);
        };
        errdefer a.free(bytes);
        try host.releaseRuntime(runtime);
        return bytes;
    }
    pub fn runtimeObservation(
        self: *Driver,
        a: std.mem.Allocator,
    ) !Outcome(kosmos.RuntimeObservation) {
        try self.requireCore();
        return self.call(observeCall, .{a});
    }
    fn observeCall(self: *Driver, a: std.mem.Allocator) kosmos.Failure!kosmos.RuntimeObservation {
        try injected(.observe);
        const owner = self.storage();
        return owner.host().runtimeObservation(owner.resident, a);
    }
    pub fn publishCapsule(
        self: *Driver,
        a: std.mem.Allocator,
        kind: kosmos.Capsule.Kind,
        provenance: kosmos.Capsule.Provenance,
    ) !Outcome(kosmos.CapsuleReceipt) {
        try self.requireCore();
        return self.call(capsuleCall, .{ a, kind, provenance });
    }
    fn capsuleCall(
        self: *Driver,
        a: std.mem.Allocator,
        kind: kosmos.Capsule.Kind,
        provenance: kosmos.Capsule.Provenance,
    ) kosmos.Failure!kosmos.CapsuleReceipt {
        try injected(.capsule);
        const owner = self.storage();
        kosmosCall("retain_capsule");
        return owner.host().publishCapsule(owner.resident, a, kind, provenance);
    }
    pub fn realize(
        self: *Driver,
        selected: kosmos.RuntimeArtifact,
        provenance: kosmos.Capsule.Provenance,
        publisher: kosmos.Capsule.SwitchOwner,
    ) !kosmos.Capsule.SwitchDecision {
        try self.requireCore();
        const owner = self.storage();
        if (self.advancing() or self.hasActiveAttempt()) return error.GuestCutUnavailable;
        var next_program = try owner.program.retarget(owner.parent, selected);
        defer if (next_program) |prog| prog.destroyUnreferenced();
        try self.clearBeforeRealize();
        const args = .{ selected, provenance, publisher };
        const switched = switch (try self.call(realizeCall, args)) {
            .ok => |value| value,
            .refused => |refused| return self.raised(refused),
        };
        switch (switched.decision) {
            .committed => {
                self.freeReceipt();
                self.clearDeferred();
                owner.producer = switched.producer;
                owner.segment_origin = null;
                if (next_program) |prog| {
                    const previous = owner.program;
                    const prev_storage = previous.storage();
                    prev_storage.residents -= 1;
                    prev_storage.refs -= 1;
                    prog.storage().driver_owned = true;
                    prog.storage().residents += 1;
                    prog.storage().refs += 1;
                    owner.program = prog;
                    next_program = null;
                    if (prev_storage.driver_owned) {
                        if (prev_storage.refs == 0) {
                            previous.destroyUnreferenced();
                        } else if (prev_storage.residents == 0) {
                            unwound(previous.releaseHandles());
                        }
                    }
                }
                self.acceptPublication();
                owner.attempt = .none;
            },
            .rejected => {},
            .uncertain => {
                if (next_program) |prog| {
                    next_program = null;
                    prog.destroyUnreferenced();
                }
                try self.discard();
            },
        }
        return switched.decision;
    }
    fn clearBeforeRealize(self: *Driver) !void {
        const owner = self.storage();
        switch (owner.attempt) {
            .none, .unselected => {},
            .handed => try self.releaseHanded(),
            .dropped => |*held| {
                std.debug.assert(!held.started);
                if (held.held) {
                    try self.giveBack(held.key);
                    held.held = false;
                }
                owner.attempt = .none;
            },
            .armed => return error.GuestCutUnavailable,
        }
    }
    const Switched = struct {
        decision: kosmos.Capsule.SwitchDecision,
        producer: kosmos.ProducingRoot,
    };
    fn realizeCall(
        self: *Driver,
        selected: kosmos.RuntimeArtifact,
        provenance: kosmos.Capsule.Provenance,
        publisher: kosmos.Capsule.SwitchOwner,
    ) kosmos.Failure!Switched {
        const owner = self.storage();
        const expected = try owner.host().runtimeBinding(owner.resident);
        const approval = try owner.host().approval(selected, owner.parent);
        const policy = approval.policy();
        return .{
            .decision = try owner.host().realize(
                owner.resident,
                expected,
                selected,
                provenance,
                publisher,
                policy,
            ),
            .producer = approval.producer,
        };
    }
    fn raised(self: *Driver, refused: Refused) anyerror {
        return self.failed(refused);
    }
    const RetiredReceipt = struct {
        evidence: ?[]u8 = null,
        checkpoint: ?kosmos.Checkpoint = null,
        capsule: ?kosmos.CapsuleReceipt = null,

        fn free(self: RetiredReceipt, a: std.mem.Allocator) void {
            if (self.evidence) |record| a.free(record);
            if (self.checkpoint) |previous| a.free(previous.state);
            if (self.capsule) |previous| a.free(previous.capsule);
        }
    };
    fn takeReceipt(self: *Driver) RetiredReceipt {
        const owner = self.storage();
        const prior: RetiredReceipt = .{
            .evidence = owner.evidence,
            .checkpoint = owner.checkpoint,
            .capsule = owner.capsule,
        };
        owner.evidence = null;
        owner.checkpoint = null;
        owner.capsule = null;
        owner.capsule_provenance = null;
        return prior;
    }
    fn detachReceipt(self: *Driver) !RetiredReceipt {
        if (self.storage().attempt == .handed) try self.releaseHanded();
        return self.takeReceipt();
    }
    fn clearReceipt(self: *Driver) !void {
        const prior = try self.detachReceipt();
        prior.free(self.storage().parent);
    }
    fn freeReceipt(self: *Driver) void {
        self.takeReceipt().free(self.storage().parent);
    }
    pub fn bindSegmentOrigin(
        self: *Driver,
        input: kosmos.Capsule.Reference,
        control: data.invocation.Control,
        guest_quantum: u64,
    ) void {
        const owner = self.storage();
        const control_digest = recordDigest(data.invocation.Control, control);
        owner.origin_checkpoint = input;
        owner.handed_control = control_digest;
        owner.segment_origin = .{
            .input = input,
            .image = owner.program.storage().image,
            .runtime = owner.program.storage().runtime,
            .initial = false,
            .begun = .{
                .control = control_digest,
                .quantum = guest_quantum,
            },
        };
    }

    pub fn beginAdvance(
        self: *Driver,
        control: data.invocation.Control,
        guest_quantum: u64,
    ) !Outcome(void) {
        const owner = self.storage();
        if (owner.life != .live or owner.parked or self.advancing()) return error.InvalidState;
        try self.requireCore();
        const baseline = @max(1, try self.checkpointFloor());
        if (try self.arm()) |refused| return .{ .refused = refused };
        switch (try self.call(advanceCall, .{ control, guest_quantum })) {
            .ok => {},
            .refused => |refused| return .{ .refused = refused },
        }
        errdefer self.fenceResident();
        self.finishAdvance(control, guest_quantum, baseline) catch |err| {
            try kosmos.Scope.unrecorded(Driver.lose, .{self});
            return err;
        };
        return .{ .ok = {} };
    }
    fn finishAdvance(
        self: *Driver,
        control: data.invocation.Control,
        guest_quantum: u64,
        baseline: u64,
    ) !void {
        const owner = self.storage();
        const executed = if (owner.owned != null) try self.readExecutingPair() else null;
        const origin_revision = try std.math.sub(u64, try self.outerRevision(), 1);
        if (origin_revision < baseline) return error.Overflow;
        const prior = try self.detachReceipt();
        defer prior.free(owner.parent);
        owner.advance = .{ .advancing = .{
            .origin = origin_revision,
            .baseline = baseline,
            .prior = executed,
        } };
        const control_digest = recordDigest(data.invocation.Control, control);
        owner.handed_control = control_digest;
        if (owner.segment_origin) |*origin| origin.begun = .{
            .control = control_digest,
            .quantum = guest_quantum,
        };
        self.handoff(.{ .advance = .{ .control = control, .quantum = guest_quantum } });
    }

    pub fn pump(self: *Driver, base_quantum: u64) !Outcome(kosmos.Pump) {
        const owner = self.storage();
        if (owner.life != .live or owner.parked) return error.InvalidState;
        try self.requireCore();
        if (!self.advancing()) return error.InvalidState;
        const result = switch (try self.call(pumpCall, .{base_quantum})) {
            .ok => |value| value,
            .refused => |refused| return .{ .refused = refused },
        };
        if (owner.advance == .advancing) owner.advance.advancing.before_publish = null;
        try self.clearReceipt();
        return .{ .ok = result };
    }
    fn pumpCall(self: *Driver, base_quantum: u64) kosmos.Failure!kosmos.Pump {
        try injected(.pump);
        const owner = self.storage();
        return owner.host().pump(owner.resident, base_quantum);
    }
    fn injected(site: RefusalSite) kosmos.Failure!void {
        if (comptime watching) if (kosmos_refusals.times != 0 and kosmos_refusals.site == site) {
            kosmos_refusals.times -= 1;
            kosmos_refusals.fired += 1;
            if (kosmos.Capsule.read(std.testing.allocator, "")) |_| {
                return error.InvalidInput;
            } else |_| {}
            return kosmos.Scope.reraise(kosmos_refusals.err, kosmos.Diagnostics.refusal());
        };
    }

    pub fn pumpCut(self: *Driver, base_quantum: u64) !Outcome(bool) {
        return switch (try self.pump(base_quantum)) {
            .refused => |refused| .{ .refused = refused },
            .ok => |pumped| switch (pumped) {
                .suspended => .{ .ok = false },
                .cut => .{ .ok = true },
                .observation, .projection, .closed => error.InvalidRuntimeProgress,
            },
        };
    }

    /// Retain an owner receipt through durable publication and later eviction.
    /// Its bytes remain valid until the next successful mutation or retirement.
    pub fn retainCapsule(
        self: *Driver,
        provenance: kosmos.Capsule.Provenance,
    ) !Outcome([]const u8) {
        try self.requireCore();
        const owner = self.storage();
        const receipt = switch (try self.call(retainCall, .{provenance})) {
            .ok => |value| value,
            .refused => |refused| return .{ .refused = refused },
        };
        if (owner.capsule) |previous| owner.parent.free(previous.capsule);
        owner.capsule = receipt;
        owner.capsule_provenance = provenance;
        return .{ .ok = receipt.capsule };
    }
    fn retainCall(
        self: *Driver,
        provenance: kosmos.Capsule.Provenance,
    ) kosmos.Failure!kosmos.CapsuleReceipt {
        const owner = self.storage();
        try injected(.retain);
        kosmosCall("retain_capsule");
        return owner.host().publishCapsule(
            owner.resident,
            owner.parent,
            .outer_execution,
            provenance,
        );
    }
    fn copyCall(self: *Driver, output: std.mem.Allocator) kosmos.Failure!?Taken {
        const owner = self.storage();
        const armed = switch (owner.attempt) {
            .armed => |value| value,
            else => return null,
        };
        if (armed.settled) return error.InvalidState;
        try injected(.copy);
        kosmosCall("copy_record");
        const host = owner.host();
        const record = (try Certification.copyRecord(
            host,
            owner.resident,
            output,
            armed.key.raw(),
        )) orelse return null;
        errdefer output.free(record);
        const executing = try Certification.executing(host, owner.resident);
        const current = self.priorPair() orelse executing;
        const downgrade: ?Certification.Pair = if (current != null and
            !contracts.eql(current.?, armed.pair) and
            try Certification.fenced(host, armed.pair))
            current
        else
            null;
        return .{ .record = record, .downgrade = downgrade };
    }
    pub fn copyAttempt(self: *Driver, output: std.mem.Allocator) !Outcome(?Attempt) {
        const owner = self.storage();
        if (owner.life != .live) return error.InvalidState;
        const taken = switch (try self.call(copyCall, .{output})) {
            .ok => |value| value orelse return .{ .ok = null },
            .refused => |refused| return .{ .refused = refused },
        };
        const armed = owner.attempt.armed;
        return .{ .ok = try armed.capture(output, taken.record, taken.downgrade) };
    }
    pub const Retained = struct {
        capsule: []const u8,
        origin: u64,
        code: []u8,
        evidence: ?Capture,

        pub fn attempt(self: Retained) ?Attempt {
            const held = self.evidence orelse return null;
            return if (held == .captured) held.captured else null;
        }
        pub fn omission(self: Retained) ?Omission {
            const held = self.evidence orelse return null;
            return if (held == .missing) held.missing else null;
        }
        pub fn deinit(self: Retained, a: std.mem.Allocator) void {
            if (self.attempt()) |held| a.free(held.record);
            a.free(self.code);
        }
        pub fn fromRoot(
            root: *Root,
            a: std.mem.Allocator,
            provenance: kosmos.Capsule.Provenance,
        ) !Outcome(Retained) {
            if (try root.prepareRetention()) |why| return .{ .refused = why };
            return root.storage().driver.retainOperation(a, provenance);
        }
    };

    pub fn retainOperation(
        self: *Driver,
        a: std.mem.Allocator,
        provenance: kosmos.Capsule.Provenance,
    ) !Outcome(Retained) {
        const started = try self.turnOrigin();
        const capsule = switch (try self.retainCapsule(provenance)) {
            .ok => |bytes| bytes,
            .refused => |why| return .{ .refused = why },
        };
        const code = switch (try self.runtimeBytes(a)) {
            .ok => |bytes| bytes,
            .refused => |why| return .{ .refused = why },
        };
        errdefer a.free(code);
        const copied = switch (try self.copyAttempt(a)) {
            .ok => |attempt| attempt,
            .refused => |why| {
                a.free(code);
                return .{ .refused = why };
            },
        };
        const evidence: ?Capture = if (copied) |held|
            .{ .captured = held }
        else switch (try self.call(retentionOmissionCall, .{})) {
            .ok => |missing| if (missing) |value| .{ .missing = value } else null,
            .refused => |why| {
                a.free(code);
                return .{ .refused = why };
            },
        };
        return .{ .ok = .{
            .capsule = capsule,
            .origin = started,
            .code = code,
            .evidence = evidence,
        } };
    }

    pub fn slotCommitted(self: *Driver, named: bool) void {
        if (!named) return;
        switch (self.storage().attempt) {
            .armed => |*held| held.slot = true,
            else => {},
        }
    }

    pub fn start(
        a: std.mem.Allocator,
        program: *Program,
        instance: data.invocation.Instance,
        execution: Execution,
    ) !*Driver {
        return startFloored(a, program, instance, execution, 0);
    }
    pub fn startFloored(
        a: std.mem.Allocator,
        program: *Program,
        instance: data.invocation.Instance,
        execution: Execution,
        floor: u64,
    ) !*Driver {
        if (execution == .parked) return error.InvalidInput;
        const prepared = try program.executable(execution);
        return startPrepared(a, program, prepared, instance, execution.owned(), floor, true);
    }
    fn startProgramFloored(
        a: std.mem.Allocator,
        program: *Program,
        instance: data.invocation.Instance,
        execution: Execution,
        floor: u64,
    ) !*Driver {
        if (execution == .parked) return error.InvalidInput;
        const prepared = try program.executable(execution);
        return startPrepared(a, program, prepared, instance, execution.owned(), floor, false);
    }
    fn startReference(
        a: std.mem.Allocator,
        program: *Program,
        instance: data.invocation.Instance,
        execution: Execution,
    ) !*Driver {
        return startReferenceFloored(a, program, instance, execution, 0);
    }
    fn startReferenceFloored(
        a: std.mem.Allocator,
        program: *Program,
        instance: data.invocation.Instance,
        execution: Execution,
        floor: u64,
    ) !*Driver {
        return startReferenceWith(a, program, instance, execution, floor, true);
    }
    fn startReferenceWith(
        a: std.mem.Allocator,
        program: *Program,
        instance: data.invocation.Instance,
        execution: Execution,
        floor: u64,
        floor_resident: bool,
    ) !*Driver {
        if (execution == .parked) return error.InvalidInput;
        const prepared = switch (execution) {
            .certified => program.reference(),
            .reference => try program.base(),
            .parked => unreachable,
        };
        return startPrepared(
            a,
            program,
            prepared,
            instance,
            execution.owned(),
            floor,
            floor_resident,
        );
    }
    fn startPrepared(
        a: std.mem.Allocator,
        program: *Program,
        prepared: kosmos.Prepared,
        instance: data.invocation.Instance,
        owned: ?Owned,
        floor: u64,
        floor_resident: bool,
    ) !*Driver {
        const owner = try a.create(Storage);
        errdefer a.destroy(owner);
        const input = referenceOf(switch (instance) {
            .initial_args => |args| args,
            .state => |state| state,
        });
        const host = program.storage().host;
        const producer = program.storage().approval.producer;
        const resident_floor = if (floor_resident) floor else 0;
        owner.* = .{
            .parent = a,
            .program = program,
            .resident = switch (instance) {
                .initial_args => |args| try host.start(prepared, a, args),
                .state => |state| try host.restoreFloored(
                    prepared,
                    a,
                    state,
                    producer,
                    resident_floor,
                ),
            },
            .floored_resident = instance == .state and floor_resident and floor != 0,
            .advance = .{ .ready = if (instance == .state) floor else 0 },
            .checkpoint = null,
            .capsule = null,
            .capsule_provenance = null,
            .segment_origin = .{
                .input = input,
                .image = program.storage().image,
                .runtime = program.storage().runtime,
                .initial = instance == .initial_args,
            },
            .origin_checkpoint = if (instance == .state) input else null,
            .producer = producer,
            .owned = owned,
        };
        program.storage().residents += 1;
        program.storage().refs += 1;
        return @ptrCast(owner);
    }

    pub const Segment = struct {
        input: kosmos.Capsule.Reference,
        image: kosmos.Capsule.Reference,
        runtime: kosmos.Digest,
        initial: bool,
        control: [32]u8,
        quantum: u64,
    };

    /// The outcome belongs to output. The checkpoint remains owned here until
    /// the next successful drive or retirement, including after storage fails.
    pub const Publication = struct {
        outcome: []u8,
        checkpoint: []const u8,
        trace: ?kosmos.Instrumentation.Output = null,
        guest_work: u64 = 0,
        segment: ?Segment = null,
        origin_checkpoint: ?kosmos.Capsule.Reference = null,
        applied_control: ?[32]u8 = null,
        certified: ?Certified = null,
        owned: bool = true,
    };

    pub const Refused = struct {
        origin: union(enum) {
            kosmos: struct { err: kosmos.Error, reason: []const u8 },
            cut: struct { cause: Cut, name: []const u8, settles: bool },
        },
        pair: ?Certification.Pair = null,
        settlement: ?Settlement = null,

        pub fn cause(self: Refused) anyerror {
            return switch (self.origin) {
                .kosmos => |held| held.err,
                .cut => |held| failure(held.cause),
            };
        }
        pub fn settles(self: Refused) bool {
            return switch (self.origin) {
                .kosmos => |held| Failure.of(held.err).settles(),
                .cut => |held| held.settles,
            };
        }
    };
    pub fn rejectionSettles(published: ?Certified) bool {
        return published != null;
    }
    pub const Published = union(enum) { published: Publication, refused: Refused };

    pub fn cutOf(owned: bool) ?Cut {
        if (comptime watching) if (refusals.times != 0) {
            refusals.times -= 1;
            refusals.fired += 1;
            return refusals.cause;
        };
        return if (owned) null else .producer;
    }
    pub fn failure(cause: Cut) anyerror {
        return switch (cause) {
            .producer => error.UnsupportedProducer,
            .undecodable => error.InvalidEncoding,
            .capacity, .oversize => error.Capacity,
        };
    }
    pub fn drive(
        self: *Driver,
        output: std.mem.Allocator,
        control: data.invocation.Control,
        quantum: u64,
    ) !Publication {
        return switch (try self.publish(output, control, quantum)) {
            .published => |publication| publication,
            .refused => |refused| self.failed(refused),
        };
    }
    pub fn publish(
        self: *Driver,
        output: std.mem.Allocator,
        control: data.invocation.Control,
        quantum: u64,
    ) !Published {
        const owner = self.storage();
        if (owner.life != .live or owner.parked) return error.InvalidState;
        if (self.advancing() and (control != .none or quantum != 0)) return error.InvalidState;
        const segment = self.nextSegment(control, quantum);
        if (try self.arm()) |refused| return .{ .refused = refused };
        var published = switch (try self.call(publishCall, .{ output, control, quantum })) {
            .ok => |value| value,
            .refused => |refused| return .{ .refused = refused },
        };
        errdefer self.fenceResident();
        const checkpoint = published.checkpoint.?;
        const prior = self.detachReceipt() catch |err| {
            output.free(published.outcome.encoded);
            if (published.checkpoint) |held| owner.parent.free(held.state);
            if (published.evidence) |held| owner.parent.free(held.record);
            return err;
        };
        defer prior.free(owner.parent);
        owner.checkpoint = checkpoint;
        errdefer output.free(published.outcome.encoded);
        if (comptime watching) try rewriteOutcome(output, &published);
        const settled = self.certified(published.evidence) catch |err| {
            try self.lose();
            return err;
        };
        const published_ref = referenceOf(checkpoint.state);
        if (owner.segment_origin) |*origin| {
            origin.input = published_ref;
            origin.initial = false;
            origin.begun = null;
        }
        const origin_checkpoint = owner.origin_checkpoint;
        const applied_control = self.takeAppliedControl(control);
        const closes = self.advancing();
        owner.origin_checkpoint = published_ref;
        owner.advance = switch (owner.advance) {
            .ready => |floor| .{ .published = floor },
            .advancing => |begun| .{ .published_advance = begun },
            .published, .published_advance => .{ .published = 0 },
        };
        self.handoff(.{ .publish = .{
            .handed = .{ .control = control, .quantum = quantum },
            .closes = closes,
            .checkpoint = checkpoint.state,
            .outcome = published.outcome.encoded,
        } });
        return .{ .published = .{
            .outcome = published.outcome.encoded,
            .checkpoint = checkpoint.state,
            .trace = published.trace,
            .guest_work = published.guest_work,
            .segment = segment,
            .origin_checkpoint = origin_checkpoint,
            .applied_control = applied_control,
            .certified = settled,
            .owned = contracts.eql(published.producer, owner.producer),
        } };
    }
    fn nextSegment(self: *Driver, control: data.invocation.Control, quantum: u64) ?Segment {
        const origin = self.storage().segment_origin orelse return null;
        return .{
            .input = origin.input,
            .image = origin.image,
            .runtime = origin.runtime,
            .initial = origin.initial,
            .control = if (origin.begun) |turn|
                turn.control
            else
                recordDigest(data.invocation.Control, control),
            .quantum = if (origin.begun) |turn| turn.quantum else quantum,
        };
    }
    fn takeAppliedControl(self: *Driver, control: data.invocation.Control) ?[32]u8 {
        const owner = self.storage();
        const applied = if (owner.advance == .advancing)
            owner.handed_control
        else
            recordDigest(data.invocation.Control, control);
        owner.handed_control = null;
        return applied;
    }
    fn Called(comptime f: anytype) type {
        return @typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.payload;
    }
    fn call(self: *Driver, comptime f: anytype, args: anytype) !Outcome(Called(f)) {
        var scope: kosmos.Scope = .{ .capture_allocation = true };
        const prior = kosmos.Scope.exchange(&scope);
        defer _ = kosmos.Scope.exchange(prior);
        return self.callScoped(f, args) catch |err| {
            if (err == error.CapturedWorkspaceRefusal) {
                if (prior) |outer| {
                    outer.failure = scope.failure;
                    outer.reason = scope.reason;
                    return error.CapturedWorkspaceRefusal;
                }
                return scope.failure.?;
            }
            return err;
        };
    }
    fn clearDeferred(self: *Driver) void {
        const owner = self.storage();
        if (owner.deferred) |held| {
            if (held.record) |bytes| owner.parent.free(bytes);
            owner.deferred = null;
        }
    }
    fn drainDeferred(self: *Driver) !?Refused {
        const owner = self.storage();
        const held = &(owner.deferred orelse return null);
        const first_resolved = held.resolved;
        const resolved = if (first_resolved) |first| blk: {
            held.resolved = null;
            break :blk first;
        } else blk: {
            const record = held.record orelse return error.InvalidState;
            adoptCall(self, record) catch |caught| break :blk kosmos.resolve(caught);
            const armed: Armed = .{ .key = held.key, .pair = held.pair, .slot = true };
            self.clearDeferred();
            owner.attempt = .{ .armed = armed };
            return null;
        };
        const kind = Failure.of(resolved.failure);
        const saved_attempt = owner.attempt;
        if ((kind.settles() or kind.drops()) and held.bytes != 0) {
            owner.attempt = .{ .dropped = .{
                .pair = held.pair,
                .key = held.key,
                .started = true,
                .bytes = held.bytes,
                .held = false,
            } };
        }
        var refused = self.refusal(resolved) catch |err| {
            owner.attempt = saved_attempt;
            held.resolved = first_resolved;
            return err;
        };
        const pair = held.pair;
        const result = Failure.of(refused.cause());
        if (result.settles() or (kind == .memory and result == .memory)) {
            self.releaseSlot(held.key);
            self.clearDeferred();
        } else {
            owner.attempt = saved_attempt;
            if (held.record == null) held.resolved = resolved;
        }
        if (!refused.settles() and refused.pair == null)
            refused.pair = pair;
        return refused;
    }
    fn callScoped(self: *Driver, comptime f: anytype, args: anytype) !Outcome(Called(f)) {
        if (try self.drainDeferred()) |refused| return .{ .refused = refused };
        if (self.storage().attempt == .armed and self.storage().attempt.armed.settled) {
            if (try self.clearSettled(self.storage().attempt.armed)) |refused|
                return .{ .refused = refused };
        }
        if (@call(.auto, f, .{self} ++ args)) |value| return .{ .ok = value } else |caught| {
            const first = kosmos.resolve(caught);
            const armed = switch (self.storage().attempt) {
                .armed => |held| held,
                else => return .{ .refused = try self.refusal(first) },
            };
            if (armed.settled or !Failure.of(first.failure).drops())
                return .{ .refused = try self.refusal(first) };
            switch (try self.dropArmed(armed)) {
                .dropped => {},
                .settled => {
                    if (!Failure.of(first.failure).settles())
                        self.storage().attempt.armed.settled = true;
                    return .{ .refused = try self.refusal(first) };
                },
                .busy => |busy| return .{ .refused = try self.refusal(busy) },
            }
            if (@call(.auto, f, .{self} ++ args)) |value| return .{ .ok = value } else |again| {
                return .{ .refused = try self.refusal(kosmos.resolve(again)) };
            }
        }
    }
    const DropResult = union(enum) { dropped, settled, busy: kosmos.Resolved };
    fn hostFault(err: kosmos.Error) !void {
        const fault: anyerror = err;
        if (fault == error.InvalidHandle or fault == error.InvalidState or
            fault == error.PublicationUncertain) return err;
    }
    fn dropArmed(self: *Driver, armed: Armed) !DropResult {
        const outcome = self.drop(armed) catch |err| {
            const busy = kosmos.resolve(err);
            try hostFault(busy.failure);
            return .{ .busy = busy };
        };
        if (outcome == .settled) return .settled;
        try self.releaseDropped(armed);
        return .dropped;
    }
    fn releaseDropped(self: *Driver, armed: Armed) !void {
        if (armed.slot) self.releaseSlot(armed.key) else {
            try self.giveBack(armed.key);
            self.storage().attempt.dropped.held = false;
        }
    }
    fn drop(self: *Driver, armed: Armed) kosmos.Failure!enum { dropped, settled } {
        const owner = self.storage();
        const actual = if (self.advancing())
            self.priorPair()
        else
            try Certification.executing(owner.host(), owner.resident);
        const matched = contracts.eql(actual, @as(?Certification.Pair, armed.pair));
        const dropped = try Certification.drop(owner.host(), owner.resident, armed.key.raw());
        const bytes: ?u64 = switch (dropped) {
            .dropped => |measured| measured,
            .unstarted => null,
            .settled => return .settled,
            .key_mismatch => return error.InvalidState,
        };
        self.recordDrop(armed, if (matched) bytes else null);
        return .dropped;
    }
    fn recordDrop(self: *Driver, armed: Armed, bytes: ?u64) void {
        self.storage().attempt = .{ .dropped = .{
            .pair = armed.pair,
            .key = armed.key,
            .started = bytes != null,
            .bytes = bytes,
            .held = !armed.slot,
        } };
        observeKey(armed.key, .drop);
    }
    fn armedPair(self: *Driver, origin: *kosmos.Resolved) !?Certification.Pair {
        if (self.advancing()) return self.priorPair();
        return self.executingPair(origin);
    }
    fn refusal(self: *Driver, resolved: kosmos.Resolved) !Refused {
        const owner = self.storage();
        var origin = resolved;
        var pair: ?Certification.Pair = null;
        const settlement = if (owner.attempt == .armed and Failure.of(origin.failure).settles())
            try self.settle(&pair, &origin)
        else blk: {
            pair = if (owner.attempt == .armed)
                try self.armedPair(&origin)
            else
                self.priorPair() orelse try self.executingPair(&origin);
            break :blk if (Failure.of(origin.failure).settles())
                try self.settle(&pair, &origin)
            else
                null;
        };
        return .{
            .origin = .{ .kosmos = .{ .err = origin.failure, .reason = origin.reason } },
            .pair = pair,
            .settlement = settlement,
        };
    }
    fn executingPair(self: *Driver, origin: *kosmos.Resolved) !?Certification.Pair {
        const owner = self.storage();
        if (owner.owned == null) return null;
        return self.readExecutingPair() catch |err| {
            const lookup = kosmos.resolve(err);
            try hostFault(lookup.failure);
            if (Failure.of(lookup.failure).transient()) origin.* = lookup;
            return null;
        };
    }
    fn readExecutingPair(self: *Driver) kosmos.Failure!?Certification.Pair {
        try injected(.executing_pair);
        const owner = self.storage();
        return Certification.executing(owner.host(), owner.resident);
    }
    fn settle(self: *Driver, pair: *?Certification.Pair, origin: *kosmos.Resolved) !?Settlement {
        const owner = self.storage();
        if (owner.owned == null) return null;
        switch (owner.attempt) {
            .none => {
                const held = pair.* orelse return null;
                return .{ .missing = .{ .pair = held, .reason = .evidence_unavailable } };
            },
            .handed => return null,
            .unselected, .dropped => {
                if (owner.attempt == .dropped and owner.attempt.dropped.held) {
                    try self.giveBack(owner.attempt.dropped.key);
                    owner.attempt.dropped.held = false;
                }
                var omitted = owner.attempt.omission().?;
                owner.attempt = .none;
                omitted.pair = pair.* orelse return null;
                return .{ .missing = omitted };
            },
            .armed => |armed| {
                if (armed.settled) return error.InvalidState;
                const record = self.take(armed) catch |err| {
                    const untaken = kosmos.resolve(err);
                    try hostFault(untaken.failure);
                    if (untaken.failure != error.OutOfMemory) {
                        if (Failure.of(untaken.failure).transient()) {
                            owner.attempt.armed.settled = true;
                            origin.* = untaken;
                            pair.* = try self.armedPair(origin);
                            return null;
                        }
                        return err;
                    }
                    origin.* = switch (try self.dropArmed(armed)) {
                        .dropped => untaken,
                        .settled => blk: {
                            owner.attempt.armed.settled = true;
                            break :blk untaken;
                        },
                        .busy => |busy| blk: {
                            owner.attempt.armed.settled = true;
                            break :blk busy;
                        },
                    };
                    pair.* = try self.armedPair(origin);
                    return null;
                };
                const taken = record orelse {
                    try self.releaseUncaptured(armed);
                    pair.* = self.priorPair() orelse try self.executingPair(origin);
                    const executed = pair.* orelse return null;
                    return .{ .missing = .{ .pair = executed, .reason = .evidence_unavailable } };
                };
                var held = try armed.capture(owner.parent, taken.record, taken.downgrade) orelse {
                    try self.releaseUncaptured(armed);
                    pair.* = taken.downgrade;
                    const executed = pair.* orelse return null;
                    return .{ .missing = .{ .pair = executed, .reason = .evidence_unavailable } };
                };
                owner.attempt = .none;
                held.slot = armed.slot;
                pair.* = held.pair;
                return .{ .captured = held };
            },
        }
    }
    const Taken = struct { record: []u8, downgrade: ?Certification.Pair };
    fn take(self: *Driver, armed: Armed) kosmos.Failure!?Taken {
        try injected(.take);
        const owner = self.storage();
        const host = owner.host();
        const executing = try Certification.executing(host, owner.resident);
        const current = self.priorPair() orelse executing;
        const downgrade: ?Certification.Pair = if (current != null and
            !contracts.eql(current.?, armed.pair) and
            try Certification.fenced(host, armed.pair))
            current
        else
            null;
        const record = (try Certification.takeRecord(
            host,
            owner.resident,
            owner.parent,
            armed.key.raw(),
        )) orelse return null;
        return .{ .record = record, .downgrade = downgrade };
    }
    fn rewriteOutcome(output: std.mem.Allocator, published: *kosmos.Publication) !void {
        if (outcomes.times == 0) return;
        outcomes.times -= 1;
        outcomes.fired += 1;
        const replaced = switch (outcomes.kind) {
            .needs_capacity => try data.invocation.encodeOwned(
                data.invocation.Outcome,
                output,
                .{ .needs_capacity = .{ .arena = .output } },
            ),
            .undecodable => try output.dupe(u8, &.{ 0xff, 0xff, 0xff }),
        };
        output.free(published.outcome.encoded);
        published.outcome.encoded = replaced;
    }
    pub fn lose(self: *Driver) !void {
        const owner = self.storage();
        switch (owner.life) {
            .ended => return error.InvalidState,
            .live => self.mark(.discard),
            .ending => |*held| if (held.resident) {
                held.teardown = .discard;
            },
        }
        const ending_value = &owner.life.ending;
        if (ending_value.key) |key| {
            try self.giveBack(key);
            ending_value.key = null;
        }
    }
    pub fn live(self: *Driver) bool {
        return self.storage().life == .live;
    }
    pub fn ending(self: *Driver) bool {
        return self.storage().life == .ending;
    }
    pub fn advancing(self: *Driver) bool {
        return self.storage().advance == .advancing;
    }
    fn priorPair(self: *Driver) ?Certification.Pair {
        return switch (self.storage().advance) {
            .advancing, .published_advance => |turn| turn.prior,
            .ready, .published => null,
        };
    }
    pub fn needsReopen(self: *Driver) bool {
        const owner = self.storage();
        return owner.continuation_only and !self.advancing();
    }
    pub fn progressPair(self: *Driver) !?Certification.Pair {
        const owner = self.storage();
        if (owner.life != .live or owner.owned == null or !self.advancing()) return null;
        if (owner.deferred) |held| return held.pair;
        if (self.priorPair()) |prior| return prior;
        return self.readExecutingPair();
    }
    pub fn sliced(self: *Driver) bool {
        return slicedRoot(self.storage().producer);
    }

    fn publishCall(
        self: *Driver,
        output: std.mem.Allocator,
        control: data.invocation.Control,
        quantum: u64,
    ) kosmos.Failure!kosmos.Publication {
        try injected(.publish);
        const owner = self.storage();
        const rev = try owner.host().residentRevision(owner.resident);
        const latched = owner.advance == .advancing and
            owner.advance.advancing.before_publish == null;
        if (latched) owner.advance.advancing.before_publish = rev;
        return owner.host().publish(
            owner.resident,
            .{ .encoded = output },
            control,
            .{
                .quantum = quantum,
                .checkpoint = .receipt,
            },
        ) catch |err| {
            if (latched and kosmos.Scope.code(err) == error.GuestCutUnavailable)
                owner.advance.advancing.before_publish = null;
            return err;
        };
    }
    fn advanceCall(
        self: *Driver,
        control: data.invocation.Control,
        guest_quantum: u64,
    ) kosmos.Failure!void {
        try injected(.advance);
        const owner = self.storage();
        kosmosCall("begin_advance");
        return owner.host().beginAdvance(
            owner.resident,
            control,
            guest_quantum,
        );
    }
    pub fn rewritten(self: *Driver) !bool {
        const owner = self.storage();
        if (owner.life != .live) return error.InvalidState;
        return (try Certification.executing(owner.host(), owner.resident)) != null;
    }
    pub fn source(self: *Driver) !Source {
        const owner = self.storage();
        if (owner.life != .live) return error.InvalidState;
        return owner.program.source();
    }
    pub fn failed(self: *Driver, value: Refused) anyerror {
        const owner = self.storage();
        if (value.settlement) |held| switch (held) {
            .captured => |captured| {
                owner.parent.free(captured.record);
                if (captured.slot)
                    self.releaseSlot(captured.key)
                else
                    self.settleSurrender(captured.pair, captured.key) catch |err| return err;
            },
            .missing => |omitted| if (omitted.dropped != null and owner.life == .live and
                owner.attempt == .none)
            {
                owner.attempt = .of(omitted);
            },
        };
        return switch (value.origin) {
            .kosmos => |origin| kosmos.Scope.reraise(origin.err, origin.reason),
            .cut => value.cause(),
        };
    }
    fn settleSurrender(self: *Driver, pair: Certification.Pair, key: AttemptKey) !void {
        const owner = self.storage();
        switch (owner.life) {
            .live => return self.surrenderHeld(pair, key),
            .ending => |*held| {
                std.debug.assert(held.key == null);
                held.key = key;
                try self.giveBack(key);
                held.key = null;
            },
            .ended => {
                owner.life = .{ .ending = .{
                    .teardown = .discard,
                    .key = key,
                    .program = false,
                    .resident = false,
                } };
                try self.giveBack(key);
                owner.life = .ended;
            },
        }
    }
    pub fn settling(self: *Driver) ?Settling {
        const owner = self.storage();
        if (owner.life != .live) return null;
        const owned = owner.owned orelse return null;
        return .{
            .subject = owned.subject,
            .revision = owned.revision,
            .image = owner.program.storage().image.digest,
            .allocator = owner.parent,
        };
    }
    fn pairOf(self: *Driver) !?Certification.Pair {
        const owner = self.storage();
        const host = owner.host();
        if (try formOf(host, owner.resident) != .core) return null;
        const described = try Certification.describeResident(host, owner.resident);
        if (described.executor == .direct) return null;
        if (described.pair) |pair| if (!described.fenced) return pair;
        return Certification.planned(host, (try self.source()).prepared);
    }
    fn takeSettled(self: *Driver, armed: Armed) !Outcome(?Taken) {
        var scope: kosmos.Scope = .{ .capture_allocation = true };
        const prior = kosmos.Scope.exchange(&scope);
        defer _ = kosmos.Scope.exchange(prior);
        const taken = self.take(armed) catch |err| {
            var origin = kosmos.resolve(err);
            try hostFault(origin.failure);
            const pair = try self.armedPair(&origin);
            return .{ .refused = .{
                .origin = .{ .kosmos = .{ .err = origin.failure, .reason = origin.reason } },
                .pair = pair,
                .settlement = null,
            } };
        };
        return .{ .ok = taken };
    }
    fn clearSettled(self: *Driver, armed: Armed) !?Refused {
        const taken = switch (try self.takeSettled(armed)) {
            .ok => |value| value,
            .refused => |refused| return refused,
        };
        if (taken) |held| {
            defer self.storage().parent.free(held.record);
            if (held.record.len != 0) switch (recordBinding(held.record, armed.key, armed.pair)) {
                .matched => if (self.advancing()) {
                    self.recordDrop(armed, held.record.len);
                    try self.releaseDropped(armed);
                    return null;
                },
                .base => {},
                .other => |actual| {
                    const expected = held.downgrade orelse return error.InvalidState;
                    if (!contracts.eql(actual, expected)) return error.InvalidState;
                },
                .invalid => return error.InvalidState,
            };
        }
        self.storage().attempt = .none;
        if (armed.slot)
            self.releaseSlot(armed.key)
        else
            try self.surrenderHeld(armed.pair, armed.key);
        return null;
    }
    const StaleArmed = union(enum) { cleared, kept, refused: Refused };
    const SelectedKey = struct { key: AttemptKey, contingent: bool };
    fn dropStaleArmed(
        self: *Driver,
        armed: Armed,
        target: ?Certification.Pair,
    ) !StaleArmed {
        switch (try self.dropArmed(armed)) {
            .dropped => {
                if (self.storage().attempt.dropped.started) return .kept;
                self.storage().attempt = .none;
                return .cleared;
            },
            .settled => {
                self.storage().attempt.armed.settled = true;
                if (try self.clearSettled(self.storage().attempt.armed)) |refused| {
                    var stamped = refused;
                    stamped.pair = target;
                    return .{ .refused = stamped };
                }
                return .cleared;
            },
            .busy => |busy| {
                var refused = try self.refusal(busy);
                if (refused.settlement == null) refused.pair = target;
                return .{ .refused = refused };
            },
        }
    }
    fn selectAttempt(self: *Driver, owned: Owned, pair: Certification.Pair) !?SelectedKey {
        const owner = self.storage();
        const certifier = owned.certifier;
        const choice =
            try certifier.select(certifier.context, owned.subject, pair, try self.source());
        return switch (choice) {
            .skipped => {
                owner.attempt = .{
                    .unselected = .{ .pair = pair, .reason = .evidence_unavailable },
                };
                return null;
            },
            .omitted => |reason| {
                owner.attempt = .{ .unselected = .{ .pair = pair, .reason = reason } };
                return null;
            },
            .selected => |key| .{ .key = key, .contingent = false },
            .contingent => |key| .{ .key = key, .contingent = true },
        };
    }
    fn holdRequested(owned: ?Owned) !bool {
        const held = owned orelse return false;
        const hold = held.certifier.hold orelse return false;
        return hold(held.certifier.context, held.subject);
    }
    fn arm(self: *Driver) !?Refused {
        const owner = self.storage();
        self.acceptPublication();
        if (owner.attempt == .armed and owner.attempt.armed.settled) {
            if (try self.clearSettled(owner.attempt.armed)) |refused| return refused;
        }
        if (self.advancing() or owner.deferred != null) return null;
        const host = owner.host();
        const attached = Certification.attached(host);
        const target = if (attached) try self.pairOf() else null;
        switch (owner.attempt) {
            .armed => |armed| {
                const stale = !attached or
                    try Certification.fenced(host, armed.pair) or
                    !contracts.eql(target, @as(?Certification.Pair, armed.pair));
                if (!stale) return null;
                switch (try self.dropStaleArmed(armed, target)) {
                    .cleared => {},
                    .kept => return null,
                    .refused => |refused| return refused,
                }
            },
            .dropped => |*held| {
                if (held.held) {
                    try self.giveBack(held.key);
                    held.held = false;
                }
                const rearm = held.started and attached and target != null and
                    !try Certification.fenced(host, target.?) and
                    (try Certification.fenced(host, held.pair) or
                        !contracts.eql(target.?, held.pair)) and
                    try holdRequested(owner.owned);
                if (held.started and !rearm) return null;
                owner.attempt = .none;
            },
            .handed => try self.releaseHanded(),
            .none, .unselected => owner.attempt = .none,
        }
        const owned = owner.owned orelse return null;
        const pair = target orelse return null;
        if (try Certification.fenced(host, pair)) return null;
        const picked = (try self.selectAttempt(owned, pair)) orelse return null;
        Certification.arm(host, owner.resident, picked.key.raw()) catch |caught| {
            const resolved = kosmos.resolve(caught);
            try self.surrenderHeld(pair, picked.key);
            try hostFault(resolved.failure);
            var refused = try self.refusal(resolved);
            if (refused.pair == null) refused.pair = pair;
            return refused;
        };
        owner.attempt = .{ .armed = .{
            .key = picked.key,
            .pair = pair,
            .contingent = picked.contingent,
        } };
        observeKey(picked.key, .arm);
        return null;
    }
    fn giveBack(self: *Driver, key: AttemptKey) !void {
        const owned = self.storage().owned orelse return;
        const certifier = owned.certifier;
        if (certifier.surrender) |give_back| try give_back(certifier.context, owned.subject, key);
        if (certifier.release) |give| give(certifier.context, key);
    }
    fn surrenderHeld(self: *Driver, pair: Certification.Pair, key: AttemptKey) !void {
        const owner = self.storage();
        owner.attempt = .{ .dropped = .{
            .pair = pair,
            .key = key,
            .started = false,
            .bytes = null,
            .held = true,
        } };
        try self.giveBack(key);
        owner.attempt = .none;
    }
    fn releaseSlot(self: *Driver, key: AttemptKey) void {
        const owned = self.storage().owned orelse return;
        const certifier = owned.certifier;
        if (certifier.release) |give| give(certifier.context, key);
    }
    fn releaseHanded(self: *Driver) !void {
        const owner = self.storage();
        const held = owner.attempt.handed;
        if (held.slot) self.releaseSlot(held.key) else try self.giveBack(held.key);
        owner.attempt = .none;
    }
    pub fn hasActiveAttempt(self: *Driver) bool {
        if (self.storage().deferred != null) return true;
        return switch (self.storage().attempt) {
            .armed => true,
            .dropped => |held| held.started,
            .none, .handed, .unselected => false,
        };
    }
    fn clearStaleForHome(self: *Driver) !void {
        const owner = self.storage();
        switch (owner.attempt) {
            .unselected => owner.attempt = .none,
            .dropped => |*held| {
                if (held.held) {
                    try self.giveBack(held.key);
                    held.held = false;
                }
                if (!held.started) owner.attempt = .none;
            },
            .none, .handed, .armed => {},
        }
    }
    const MoveOutcome = enum { done, drop_stale };
    fn moveAttempt(self: *Driver, next: *Driver) !?Refused {
        const owner = self.storage();
        const successor = next.storage();
        std.debug.assert(successor.attempt == .none);
        if (owner.attempt == .armed and owner.attempt.armed.settled) {
            if (try self.clearSettled(owner.attempt.armed)) |refused| return refused;
        }
        switch (try self.call(moveCall, .{next})) {
            .ok => |outcome| if (outcome == .drop_stale) {
                switch (try self.dropStaleArmed(owner.attempt.armed, null)) {
                    .cleared, .kept => {},
                    .refused => |refused| return refused,
                }
            },
            .refused => |refused| return refused,
        }
        if (owner.attempt == .handed) {
            std.debug.assert(successor.evidence == null);
            successor.evidence = owner.evidence.?;
            owner.evidence = null;
        }
        successor.attempt = owner.attempt;
        owner.attempt = .none;
        return null;
    }
    fn moveCall(self: *Driver, next: *Driver) kosmos.Failure!MoveOutcome {
        const owner = self.storage();
        const held = switch (owner.attempt) {
            .armed => |value| value,
            .none, .unselected, .dropped, .handed => return .done,
        };
        if (held.settled) return error.InvalidState;
        const host = owner.host();
        if (!Certification.attached(host) or try Certification.fenced(host, held.pair))
            return .drop_stale;
        try injected(.copy);
        kosmosCall("copy_record");
        const record = try Certification.copyRecord(
            host,
            owner.resident,
            owner.parent,
            held.key.raw(),
        );
        defer if (record) |bytes| owner.parent.free(bytes);
        if (record) |bytes| {
            try adoptCall(next, bytes);
            return .done;
        }
        const successor = next.storage();
        Certification.arm(successor.host(), successor.resident, held.key.raw()) catch |caught| {
            if (kosmos.resolve(caught).failure == error.InvalidState) return .drop_stale;
            return caught;
        };
        return .done;
    }
    fn releaseUncaptured(self: *Driver, armed: Armed) !void {
        self.storage().attempt = .none;
        if (armed.slot)
            self.releaseSlot(armed.key)
        else
            try self.surrenderHeld(armed.pair, armed.key);
    }
    fn handed(
        self: *Driver,
        handover: ?kosmos.Evidence,
        downgrade: ?Certification.Pair,
    ) !?Attempt {
        const owner = self.storage();
        const armed = switch (owner.attempt) {
            .armed => |held| held,
            else => {
                std.debug.assert(handover == null);
                return null;
            },
        };
        const attempt = if (handover) |record| blk: {
            std.debug.assert(contracts.eql(record.key, armed.key.raw()));
            break :blk try armed.capture(owner.parent, record.record, downgrade);
        } else null;
        if (attempt == null) {
            try self.releaseUncaptured(armed);
            return null;
        }
        owner.attempt = .{ .handed = .{ .key = armed.key, .slot = armed.slot } };
        observeKey(armed.key, .hand);
        return attempt;
    }
    fn certified(self: *Driver, handover: ?kosmos.Evidence) !?Certified {
        const owner = self.storage();
        if (owner.owned == null) {
            std.debug.assert(handover == null);
            return null;
        }
        var unhanded = handover;
        errdefer if (unhanded) |record| owner.parent.free(record.record);
        std.debug.assert(owner.evidence == null);
        if (owner.attempt == .dropped and owner.attempt.dropped.held) {
            try self.giveBack(owner.attempt.dropped.key);
            owner.attempt.dropped.held = false;
        }
        const report = owner.attempt.omission();
        const contingent = owner.attempt == .armed and owner.attempt.armed.contingent;
        const executing = try Certification.executing(owner.host(), owner.resident);
        const current = self.priorPair() orelse executing;
        const downgrade: ?Certification.Pair = if (owner.attempt == .armed and
            current != null and
            !contracts.eql(current.?, owner.attempt.armed.pair) and
            try Certification.fenced(owner.host(), owner.attempt.armed.pair))
            current
        else
            null;
        const passed = unhanded;
        unhanded = null;
        const attempt = try self.handed(passed, downgrade);
        if (attempt) |value| owner.evidence = value.record;
        if (report != null) owner.attempt = .none;
        if (comptime watching) if (owner_faults.times != 0) {
            owner_faults.times -= 1;
            owner_faults.fired += 1;
            return error.OutOfMemory;
        };
        if (attempt == null and try formOf(owner.host(), owner.resident) != .core) return null;
        const pair = if (attempt) |value|
            value.pair
        else
            self.priorPair() orelse executing orelse return null;
        const missing = if (report) |omitted| omitted.reason else .evidence_unavailable;
        const dropped = if (report) |omitted| omitted.dropped else null;
        const described = try Certification.describeResident(owner.host(), owner.resident);
        const executor = if (contracts.eql(described.pair, @as(?Certification.Pair, pair)))
            described.executor
        else
            null;
        return .{
            .pair = pair,
            .attempt = if (contingent) null else attempt,
            .contingent = if (contingent) attempt else null,
            .executor = executor,
            .missing = missing,
            .dropped = if (attempt == null) dropped else null,
        };
    }
    pub fn rejected(self: *Driver, published: ?Certified) ?Settlement {
        const owner = self.storage();
        const value = published orelse return null;
        var settlement = value.refusal();
        if (settlement == .captured) {
            std.debug.assert(owner.evidence.?.ptr == settlement.captured.record.ptr);
            owner.evidence = null;
            if (owner.attempt == .handed) {
                settlement.captured.slot = owner.attempt.handed.slot;
                owner.attempt = .none;
            }
        }
        return settlement;
    }
    pub fn omission(self: *Driver) ?Omission {
        return self.storage().attempt.omission();
    }
    pub fn droppedOmission(self: *Driver) ?Omission {
        const held = self.omission() orelse return null;
        return held.carried();
    }
    fn retentionOmissionCall(self: *Driver) kosmos.Failure!?Omission {
        if (self.storage().attempt == .none) {
            const pair = try self.progressPair() orelse return null;
            return .{ .pair = pair, .reason = .evidence_unavailable };
        }
        if (self.storage().attempt == .armed) {
            if (self.priorPair()) |prior| {
                if (!contracts.eql(prior, self.storage().attempt.armed.pair))
                    return .{ .pair = prior, .reason = .evidence_unavailable };
            }
            return null;
        }
        var missing = self.omission() orelse return null;
        if (self.priorPair()) |prior| {
            missing.pair = prior;
            return missing;
        }
        const described = try self.description();
        if (described.pair) |pair| {
            missing.pair = pair;
        } else if (missing.dropped == null or
            !contracts.eql(described.artifact, missing.pair.artifact))
        {
            return null;
        } else missing.reason = .unpaired_drop;
        return missing;
    }
    pub fn carryDropped(self: *Driver, saved: Omission) !void {
        const owner = self.storage();
        if (owner.life != .live or owner.parked or self.advancing() or
            owner.deferred != null or owner.attempt != .none)
            return error.InvalidState;
        if (saved.dropped == null or owner.owned == null) return;
        owner.attempt = .of(saved);
    }
    pub fn revise(self: *Driver, revision: u64) void {
        self.acceptPublication();
        if (self.storage().owned) |*owned| owned.revision = revision;
    }
    pub fn attemptOpen(self: *Driver) bool {
        return self.storage().attempt == .armed or self.storage().deferred != null;
    }
    pub fn slotKey(self: *Driver) ?AttemptKey {
        if (self.storage().deferred) |held| return held.key;
        return switch (self.storage().attempt) {
            .armed => |held| if (held.slot) held.key else null,
            .handed => |held| if (held.slot) held.key else null,
            else => null,
        };
    }
    pub fn description(self: *Driver) !Certification.Description {
        const owner = self.storage();
        if (owner.life != .live) return error.InvalidState;
        return Certification.describeResident(owner.host(), owner.resident);
    }
    fn adoptSlot(self: *Driver, attempt: Attempt) void {
        const owner = self.storage();
        std.debug.assert(owner.attempt == .none);
        adoptCall(self, attempt.record) catch |caught| {
            const resolved = kosmos.resolve(caught);
            const kind = Failure.of(resolved.failure);
            var initial = resolved;
            var record: ?[]u8 = null;
            if (!kind.settles() and kind != .memory) {
                record = owner.parent.dupe(u8, attempt.record) catch blk: {
                    initial = .{ .failure = error.OutOfMemory, .reason = "" };
                    break :blk null;
                };
            }
            owner.deferred = .{
                .resolved = initial,
                .pair = attempt.pair,
                .key = attempt.key,
                .bytes = attempt.record.len,
                .record = record,
            };
            return;
        };
        owner.attempt = .{ .armed = .{ .key = attempt.key, .pair = attempt.pair, .slot = true } };
    }
    fn adoptCall(self: *Driver, record: []const u8) kosmos.Failure!void {
        const owner = self.storage();
        try injected(.adopt);
        kosmosCall("adopt");
        return Certification.adopt(owner.host(), owner.resident, record);
    }
    pub fn close(self: *Driver) !void {
        return self.end(.close);
    }
    pub fn discard(self: *Driver) !void {
        return self.end(.discard);
    }
    pub fn retire(self: *Driver) !void {
        return self.end(.retire);
    }
    pub fn end(self: *Driver, requested: Teardown) !void {
        const teardown: Teardown = if (requested == .fenced_retire) .discard else requested;
        const owner = self.storage();
        if (teardown == .retire and owner.life == .live and self.advancing() and
            owner.capsule == null and owner.checkpoint == null and
            owner.capsule_provenance == null) return error.GuestCutUnavailable;
        switch (owner.life) {
            .ended => return error.InvalidState,
            .live => self.mark(teardown),
            .ending => |*held| if (held.resident and teardown == .discard) {
                held.teardown = .discard;
            },
        }
        const ending_value = &owner.life.ending;
        if (ending_value.key) |key| {
            try self.giveBack(key);
            ending_value.key = null;
        }
        if (ending_value.program and
            owner.program.storage().residents <= @intFromBool(ending_value.resident))
        {
            try endFault(.release);
            try owner.program.releaseHandles();
            ending_value.program = false;
        }
        if (ending_value.resident) {
            try self.tearDown(ending_value.teardown);
            ending_value.resident = false;
        }
        try owner.private.release();
        owner.life = .ended;
    }
    pub fn own(self: *Driver, private: Private) void {
        std.debug.assert(self.storage().private.host == null);
        self.storage().private = private;
    }
    pub fn custodyKey(self: *Driver) ?AttemptKey {
        const owner = self.storage();
        return switch (owner.life) {
            .ending => |held| held.key,
            .ended => null,
            .live => switch (owner.attempt) {
                .armed => |held| if (held.slot) null else held.key,
                .handed => |held| if (held.slot) null else held.key,
                .dropped => |held| if (held.held) held.key else null,
                .none, .unselected => null,
            },
        };
    }
    fn mark(self: *Driver, teardown: Teardown) void {
        const owner = self.storage();
        const key = self.custodyKey();
        switch (owner.attempt) {
            .armed => |held| if (held.slot) self.releaseSlot(held.key),
            .handed => |held| if (held.slot) self.releaseSlot(held.key),
            else => {},
        }
        if (owner.deferred) |held| {
            self.releaseSlot(held.key);
            self.clearDeferred();
        }
        owner.attempt = .none;
        owner.life = .{ .ending = .{
            .teardown = teardown,
            .key = key,
            .program = owner.program.storage().driver_owned,
        } };
    }
    fn tearDown(self: *Driver, teardown: Teardown) !void {
        const owner = self.storage();
        if (comptime watching) teardown_faults.requested_teardown = teardown;
        try endFault(.teardown);
        switch (teardown) {
            .fenced_retire => unreachable,
            .close => {
                const before = self.retiring();
                try owner.host().close(owner.resident);
                self.keepStatistics(before, .released);
            },
            .discard => {
                try owner.host().discardResident(owner.resident);
                self.keepStatistics(unretired, .released);
            },
            .retire => {
                const before = self.retiring();
                const retired = try retireResident(owner.host(), owner.resident, owner.parent, .{
                    .capsule = owner.capsule,
                    .checkpoint = owner.checkpoint,
                    .provenance = owner.capsule_provenance,
                });
                self.keepStatistics(before, retired);
            },
        }
        self.freeReceipt();
        owner.program.storage().residents -= 1;
    }
    /// Retired handles remain allocated until the enclosing owner drops them,
    /// allowing all ordinary operations after close to reject before access.
    pub fn destroy(self: *Driver) !void {
        const owner = self.storage();
        switch (owner.life) {
            .live => return error.UnfinishedSession,
            .ending => |held| try self.end(held.teardown),
            .ended => {},
        }
        self.freeEnded();
    }
    fn freeEnded(self: *Driver) void {
        const owner = self.storage();
        std.debug.assert(owner.life == .ended);
        const program = owner.program;
        const held = program.storage();
        held.refs -= 1;
        if (held.driver_owned and held.refs == 0) {
            std.debug.assert(held.residents == 0);
            program.freeStorage();
        }
        owner.parent.destroy(owner);
    }
    pub fn reapInto(self: *Driver, reaper: *Reaper) void {
        switch (self.storage().life) {
            .live => std.debug.assert(false),
            .ending => reaper.push(self),
            .ended => self.freeEnded(),
        }
    }
};

const RootsStorage = struct {
    parent: std.mem.Allocator,
    checks: *kosmos.Checks,
    host: *kosmos.Host,
    program: *Program,
    rooted: usize = 0,
    strict: bool = builtin.is_test,
    fallbacks: u64 = 0,
    observer: Observation = unobserved,
    pace: Pace = default_pace,
    retired: Retired = unretired,
    reaper: Reaper = .{},
};

const Pace = if (watching) u64 else void;
const default_pace: Pace = if (watching) root_base_quantum else {};

fn defaultSelection() Realization {
    if (!builtin.is_test) return product_selection;
    if (std.c.getenv("PROTEAN_REQUIRE_EXPLICIT_ROOTS") != null)
        @panic("fixed-core qualification requested the build-selected realization");
    return test_selection;
}

pub const Launched = struct {
    roots: *Roots,
    witness: *Witness,

    pub fn close(self: Launched) !void {
        try self.roots.close();
        const owner = self.witness.storage();
        owner.allocator.destroy(owner);
    }
};

pub fn launch(
    a: std.mem.Allocator,
    image: Content,
    selection: ?Realization,
) !Launched {
    const roots = try Roots.open(a, image, selection orelse defaultSelection());
    errdefer roots.close() catch |err| {
        std.debug.panic("unwitnessed roots close failed: {s}", .{@errorName(err)});
    };
    const witness = try a.create(WitnessStorage);
    witness.* = .{ .allocator = a, .roots = roots.storage() };
    return .{ .roots = roots, .witness = @ptrCast(witness) };
}

pub const Origin = enum { program, selected };
pub const Pending = struct {
    control: data.invocation.Control,
    origin: u64 = 1,
    origin_checkpoint: ?kosmos.Capsule.Reference = null,
    quantum: u64,
    cut_ready: bool,
    attempt: ?Attempt = null,
    omission: ?Omission = null,
};
pub const Turned = struct {
    outcome: []u8,
    checkpoint: []const u8,
    origin_checkpoint: ?kosmos.Capsule.Reference = null,
    applied_control: ?[32]u8 = null,
    certified: ?Certified = null,
    owned: bool = true,
};
pub const Suspension = struct {
    capsule: []const u8,
    origin: u64,
    control: data.invocation.Control,
    quantum: u64,
    attempt: ?Attempt = null,
    omission: ?Omission = null,

    pub fn deinit(self: Suspension, a: std.mem.Allocator) void {
        if (self.attempt) |held| a.free(held.record);
    }
};
pub const Publisher = struct {
    context: *anyopaque,
    publish: *const fn (*anyopaque, []const u8, []const u8) kosmos.Capsule.SwitchDecision,
};
pub const Status = struct { realization: Realization, fallbacks: *const u64 };

pub const Roots = opaque {
    fn storage(self: *Roots) *RootsStorage {
        return @ptrCast(@alignCast(self));
    }

    fn open(a: std.mem.Allocator, image: Content, selected: Realization) !*Roots {
        const owner = try a.create(RootsStorage);
        errdefer a.destroy(owner);
        const shared = try kosmos.Checks.create(check_capacities);
        errdefer shared.release();
        const issued = try kosmos.Host.createWithChecks(a, host_capacities, shared);
        errdefer issued.destroy() catch |err| {
            std.debug.panic("roots host destruction failed: {s}", .{@errorName(err)});
        };
        owner.* = .{
            .parent = a,
            .checks = shared,
            .host = issued,
            .program = try Program.open(a, issued.package(), image, selected),
        };
        return @ptrCast(owner);
    }
    pub fn openDefault(a: std.mem.Allocator, image: Content) !*Roots {
        return open(a, image, defaultSelection());
    }
    pub fn close(self: *Roots) !void {
        const owner = self.storage();
        try owner.reaper.drain();
        if (owner.rooted != 0) return error.UnfinishedSession;
        if (comptime watching) if (!contracts.eql(
            try kosmos.Diagnostics.census(owner.host),
            owner.program.census(),
        )) return error.HandlesOutstanding;
        const program = owner.program.storage();
        if (program.residents != 0 or program.refs != 0) return error.UnfinishedSession;
        try owner.program.releaseHandles();
        try owner.host.destroy();
        owner.program.freeStorage();
        owner.checks.release();
        owner.parent.destroy(owner);
    }
    pub fn host(self: *Roots) *kosmos.PackageHost {
        return self.storage().host.package();
    }
    pub fn reaper(self: *Roots) *Reaper {
        return &self.storage().reaper;
    }
    pub fn checks(self: *Roots) *kosmos.Checks {
        return self.storage().checks;
    }
    pub fn baseQuantum(self: *Roots) u64 {
        return paceOf(self.storage());
    }
    pub fn pace(self: *Roots, base_quantum: u64) void {
        if (comptime watching) self.storage().pace = base_quantum;
    }
    pub fn origin(
        self: *Roots,
        image: kosmos.Capsule.Reference,
        runtime: ?kosmos.Digest,
    ) Origin {
        const program = self.storage().program;
        return originOf(program, image, runtime orelse program.packaged());
    }
    pub fn prepare(self: *Roots, a: std.mem.Allocator, image: []const u8) !kosmos.Prepared {
        return self.storage().program.prepare(a, image);
    }
    pub fn deriveProgram(self: *Roots) !kosmos.Prepared {
        const owner = self.storage();
        return owner.host.derive(owner.program.reference(), .core);
    }
    pub fn producer(self: *Roots) kosmos.ProducingRoot {
        return self.storage().program.storage().approval.producer;
    }
    pub fn retainRuntime(self: *Roots) !kosmos.RuntimeArtifact {
        return self.storage().program.retainRuntime();
    }
    pub fn source(self: *Roots) Source {
        return self.storage().program.source();
    }
    pub fn reference(
        self: *Roots,
        a: std.mem.Allocator,
        instance: data.invocation.Instance,
    ) !*Driver {
        return Driver.startReference(a, self.storage().program, instance, .reference);
    }
    pub fn start(
        self: *Roots,
        a: std.mem.Allocator,
        subject: [16]u8,
        instance: data.invocation.Instance,
        execution: Execution,
    ) !*Root {
        return self.startFloored(a, subject, instance, execution, 0);
    }
    pub fn startFloored(
        self: *Roots,
        a: std.mem.Allocator,
        subject: [16]u8,
        instance: data.invocation.Instance,
        execution: Execution,
        floor: u64,
    ) !*Root {
        const owner = try a.create(RootStorage);
        errdefer a.destroy(owner);
        const program = self.storage().program;
        const driver = try Driver.startProgramFloored(a, program, instance, execution, floor);
        return self.adopt(a, owner, driver, subject, originOf(
            program,
            program.storage().image,
            program.packaged(),
        ), instance, execution);
    }
    pub fn startSelected(
        self: *Roots,
        a: std.mem.Allocator,
        subject: [16]u8,
        image: Content,
        instance: data.invocation.Instance,
        runtime: kosmos.RuntimeArtifact,
        execution: Execution,
    ) !*Root {
        return self.startSelectedFloored(a, subject, image, instance, runtime, execution, 0);
    }
    pub fn startSelectedFloored(
        self: *Roots,
        a: std.mem.Allocator,
        subject: [16]u8,
        image: Content,
        instance: data.invocation.Instance,
        runtime: kosmos.RuntimeArtifact,
        execution: Execution,
        floor: u64,
    ) !*Root {
        const owner = try a.create(RootStorage);
        errdefer a.destroy(owner);
        const program = self.storage().program;
        const identity = try self.storage().host.artifactIdentity(runtime);
        const derived = originOf(program, capsuleReference(image), identity);
        const driver = switch (derived) {
            .program => try Driver.startProgramFloored(a, program, instance, execution, floor),
            .selected => try Driver.openFloored(
                a,
                self.host(),
                image,
                instance,
                runtime,
                execution,
                floor,
            ),
        };
        return self.adopt(a, owner, driver, subject, derived, instance, execution);
    }
    pub fn restore(
        self: *Roots,
        a: std.mem.Allocator,
        subject: [16]u8,
        image: Content,
        runtime: ?kosmos.RuntimeArtifact,
        bytes: []const u8,
        verifier: kosmos.Capsule.Verifier,
        pending: Pending,
        execution: Execution,
    ) !*Root {
        const derived = self.origin(
            capsuleReference(image),
            if (runtime) |selected| try self.storage().host.artifactIdentity(selected) else null,
        );
        const owner = try a.create(RootStorage);
        errdefer a.destroy(owner);
        const owned = try a.dupe(u8, payload(pending.control));
        errdefer a.free(owned);
        const driver = try Driver.openCapsule(
            a,
            self.host(),
            image,
            runtime,
            bytes,
            verifier,
            pending.origin,
            pending.attempt,
            pending.omission,
            execution,
        );
        driver.storage().origin_checkpoint = pending.origin_checkpoint;
        driver.storage().handed_control = recordDigest(data.invocation.Control, pending.control);
        const root = self.adopt(a, owner, driver, subject, derived, null, execution);
        owner.core_episode = true;
        owner.turn = .{
            .control = withPayload(pending.control, owned),
            .quantum = pending.quantum,
            .owned = owned,
            .phase = if (pending.cut_ready) .cut else .advancing,
        };
        return root;
    }
    fn adopt(
        self: *Roots,
        a: std.mem.Allocator,
        owner: *RootStorage,
        driver: *Driver,
        subject: [16]u8,
        derived: Origin,
        instance: ?data.invocation.Instance,
        execution: Execution,
    ) *Root {
        owner.* = .{
            .allocator = a,
            .roots = self.storage(),
            .driver = driver,
            .origin = derived,
            .owned = execution.owned(),
        };
        self.storage().rooted += 1;
        driver.watch(self.storage(), subject);
        if (instance) |started| switch (started) {
            .initial_args => |args| driver.handoff(.{ .start = args }),
            .state => {},
        };
        return @ptrCast(owner);
    }
};

const Phase = enum { requested, advancing, cut };
const Turn = struct {
    control: data.invocation.Control,
    quantum: u64,
    owned: []u8,
    phase: Phase,
};

const ResidentFence = struct {
    context: *anyopaque,
    fence: *const fn (*anyopaque) void,

    fn apply(self: ResidentFence) void {
        self.fence(self.context);
    }
};

const RootStorage = struct {
    allocator: std.mem.Allocator,
    roots: *RootsStorage,
    driver: *Driver,
    origin: Origin,
    core_episode: bool = false,
    fallback_observed: bool = false,
    turn: ?Turn = null,
    owned: ?Owned = null,
};

pub const Root = opaque {
    fn storage(self: *Root) *RootStorage {
        return @ptrCast(@alignCast(self));
    }

    pub fn bindFence(self: *Root, context: *anyopaque, fence: *const fn (*anyopaque) void) void {
        self.storage().driver.bindFence(context, fence);
    }
    pub fn begin(self: *Root, turn: Request) !void {
        const owner = self.storage();
        if (!owner.driver.live() or owner.turn != null) return error.InvalidState;
        const owned = try owner.allocator.dupe(u8, payload(turn.control));
        owner.driver.acceptPublication();
        owner.turn = .{
            .control = withPayload(turn.control, owned),
            .quantum = turn.quantum,
            .owned = owned,
            .phase = .requested,
        };
    }
    pub const Stepped = union(enum) { turned: Turned, refused: Driver.Refused };
    pub fn step(self: *Root, output: std.mem.Allocator) !?Turned {
        return try self.turnedOrFailed(try self.stepped(output) orelse return null);
    }
    pub fn stepped(self: *Root, output: std.mem.Allocator) !?Stepped {
        return self.drive(output, paceOf(self.storage().roots));
    }
    pub fn complete(self: *Root, output: std.mem.Allocator, turn: Request) !Turned {
        return self.turnedOrFailed(try self.completed(output, turn));
    }
    pub fn completed(self: *Root, output: std.mem.Allocator, turn: Request) !Stepped {
        try self.begin(turn);
        return try self.drive(output, std.math.maxInt(u64)) orelse error.UnfinishedTurn;
    }
    fn turnedOrFailed(self: *Root, stepped_value: Stepped) !Turned {
        return switch (stepped_value) {
            .turned => |value| value,
            .refused => |refused| self.storage().driver.failed(refused),
        };
    }
    pub fn lose(self: *Root) !void {
        return self.storage().driver.lose();
    }
    pub fn rejected(self: *Root, certified: ?Certified) ?Settlement {
        return self.storage().driver.rejected(certified);
    }
    pub fn settling(self: *Root) ?Settling {
        return self.storage().driver.settling();
    }
    pub fn outerRevision(self: *Root) !u64 {
        return self.storage().driver.turnRevision();
    }
    pub fn turnBaseline(self: *Root) u64 {
        return self.storage().driver.turnBaseline();
    }
    pub fn needsReopen(self: *Root) bool {
        return self.storage().driver.needsReopen();
    }
    pub fn progressPair(self: *Root) !?Certification.Pair {
        return self.storage().driver.progressPair();
    }
    pub fn failed(self: *Root, value: Driver.Refused) anyerror {
        return self.storage().driver.failed(value);
    }
    pub fn droppedOmission(self: *Root) ?Omission {
        return self.storage().driver.droppedOmission();
    }
    pub fn carryDropped(self: *Root, saved: Omission) !void {
        const owner = self.storage();
        const current = owner.driver.storage();
        if (!owner.driver.live() or owner.turn != null or owner.driver.advancing() or
            current.deferred != null or current.attempt != .none)
            return error.InvalidState;
        if (saved.dropped != null and current.owned != null) {
            const rebase_program = owner.origin == .program and
                (owner.driver.needsReopen() or owner.core_episode);
            if (try owner.driver.realization() != .core or rebase_program) {
                try self.prepareCoreRequestWith(false);
            } else if (owner.driver.needsReopen()) {
                if (try self.rehome()) |refused| return owner.driver.raised(refused);
            }
        }
        return owner.driver.carryDropped(saved);
    }
    pub fn custodyKey(self: *Root) ?AttemptKey {
        return self.storage().driver.custodyKey();
    }
    pub fn slotKey(self: *Root) ?AttemptKey {
        return self.storage().driver.slotKey();
    }
    fn drive(self: *Root, output: std.mem.Allocator, base_quantum: u64) !?Stepped {
        const owner = self.storage();
        const current = owner.turn orelse return error.InvalidState;
        switch (current.phase) {
            .requested => if (owner.origin == .program) {
                if (try self.settle()) |refused| return .{ .refused = refused };
                return self.ended(
                    try owner.driver.publish(output, current.control, current.quantum),
                );
            } else {
                if (try self.settle()) |refused| return .{ .refused = refused };
                if (try self.hand()) |refused| return .{ .refused = refused };
                return self.advance(output, base_quantum);
            },
            .advancing => return self.advance(output, base_quantum),
            .cut => return try self.publishCut(output),
        }
    }
    fn hand(self: *Root) !?Driver.Refused {
        const owner = self.storage();
        const current = &owner.turn.?;
        switch (try owner.driver.beginAdvance(current.control, current.quantum)) {
            .ok => {},
            .refused => |refused| return refused,
        }
        current.phase = .advancing;
        return null;
    }
    fn advance(self: *Root, output: std.mem.Allocator, base_quantum: u64) !?Stepped {
        const owner = self.storage();
        switch (try owner.driver.pumpCut(base_quantum)) {
            .refused => |refused| return .{ .refused = refused },
            .ok => |cut| if (!cut) return null,
        }
        owner.turn.?.phase = .cut;
        return try self.publishCut(output);
    }
    fn publishCut(self: *Root, output: std.mem.Allocator) !Stepped {
        return self.ended(try self.storage().driver.publish(output, .none, 0));
    }
    fn ended(self: *Root, published: Driver.Published) Stepped {
        const publication = switch (published) {
            .published => |value| value,
            .refused => |refused| return .{ .refused = refused },
        };
        self.endTurn();
        return .{ .turned = turned(publication) };
    }
    fn turned(publication: Driver.Publication) Turned {
        return .{
            .outcome = publication.outcome,
            .checkpoint = publication.checkpoint,
            .origin_checkpoint = publication.origin_checkpoint,
            .applied_control = publication.applied_control,
            .certified = publication.certified,
            .owned = publication.owned,
        };
    }
    pub fn source(self: *Root) !Source {
        return self.storage().driver.source();
    }
    fn inherit(self: *Root, next: *Driver) void {
        const owner = self.storage();
        next.storage().watch = owner.driver.storage().watch;
    }
    fn execution(self: *Root) Execution {
        const owned = self.storage().owned orelse return .reference;
        return .{ .certified = owned };
    }
    fn endTurn(self: *Root) void {
        const owner = self.storage();
        const current = owner.turn orelse return;
        owner.allocator.free(current.owned);
        owner.turn = null;
    }
    pub fn awaitingPublication(self: *Root) bool {
        const current = self.storage().turn orelse return false;
        return current.phase == .cut;
    }
    fn prepareRetention(self: *Root) !?Driver.Refused {
        const owner = self.storage();
        const current = owner.turn orelse return error.InvalidState;
        if (current.phase != .requested) return null;
        try self.observeHome();
        if (owner.origin == .program) {
            if (try self.rebase(true)) |refused| return refused;
        } else if (owner.driver.needsReopen()) {
            if (try self.rehome()) |refused| return refused;
        }
        owner.core_episode = true;
        return self.hand();
    }
    pub fn retainTurn(
        self: *Root,
        a: std.mem.Allocator,
        provenance: kosmos.Capsule.Provenance,
    ) !Outcome(Suspension) {
        if (try self.prepareRetention()) |refused| return .{ .refused = refused };
        const owner = self.storage();
        const current = owner.turn.?;
        const started = try owner.driver.turnOrigin();
        const capsule = switch (try owner.driver.retainCapsule(provenance)) {
            .ok => |bytes| bytes,
            .refused => |refused| return .{ .refused = refused },
        };
        const attempt = switch (try owner.driver.copyAttempt(a)) {
            .ok => |copied| copied,
            .refused => |refused| return .{ .refused = refused },
        };
        const missing = switch (try owner.driver.call(Driver.retentionOmissionCall, .{})) {
            .ok => |value| value,
            .refused => |refused| {
                if (attempt) |held| a.free(held.record);
                return .{ .refused = refused };
            },
        };
        return .{ .ok = .{
            .capsule = capsule,
            .origin = started,
            .control = current.control,
            .quantum = current.quantum,
            .attempt = attempt,
            .omission = missing,
        } };
    }
    pub fn slotCommitted(self: *Root, named: bool) void {
        self.storage().driver.slotCommitted(named);
    }
    pub fn runtimeBytes(self: *Root, a: std.mem.Allocator) !Outcome([]u8) {
        return self.storage().driver.runtimeBytes(a);
    }
    pub fn revise(self: *Root, revision: u64) void {
        const owner = self.storage();
        if (owner.owned) |*owned| owned.revision = revision;
        owner.driver.revise(revision);
    }
    pub fn attemptOpen(self: *Root) bool {
        return self.storage().driver.attemptOpen();
    }
    pub fn hasActiveAttempt(self: *Root) bool {
        return self.storage().driver.hasActiveAttempt();
    }
    pub fn live(self: *Root) bool {
        return self.storage().driver.live();
    }
    pub fn parkCapsule(
        self: *Root,
        a: std.mem.Allocator,
        provenance: kosmos.Capsule.Provenance,
    ) ![]u8 {
        const owner = self.storage();
        if (!owner.driver.live() or owner.turn != null) return error.InvalidState;
        try self.prepareCoreRequest();
        const receipt = switch (try owner.driver.publishCapsule(a, .outer_execution, provenance)) {
            .ok => |value| value,
            .refused => |refused| return owner.driver.raised(refused),
        };
        return receipt.capsule;
    }
    pub fn realize(
        self: *Root,
        selected: kosmos.RuntimeArtifact,
        provenance: kosmos.Capsule.Provenance,
        publisher: Publisher,
    ) !kosmos.Capsule.SwitchDecision {
        const owner = self.storage();
        if (!owner.driver.live()) return error.InvalidState;
        if (owner.turn) |turn| if (turn.phase != .requested) return error.GuestCutUnavailable;
        if (owner.driver.hasActiveAttempt()) return error.GuestCutUnavailable;
        const identity = try owner.roots.host.artifactIdentity(selected);
        try self.prepareCoreRequest();
        var relay: Relay = .{ .publisher = publisher };
        const decision = try owner.driver.realize(selected, provenance, relay.owner());
        if (decision != .committed) return decision;
        const image = owner.driver.storage().program.storage().image;
        owner.origin = originOf(owner.roots.program, image, identity);
        return decision;
    }
    fn prepareCoreRequest(self: *Root) !void {
        return self.prepareCoreRequestWith(true);
    }
    fn prepareCoreRequestWith(self: *Root, floor_resident: bool) !void {
        try self.observeHome();
        const owner = self.storage();
        if (owner.origin == .program) {
            if (try self.rebase(floor_resident)) |refused| return owner.driver.raised(refused);
        }
        owner.core_episode = true;
    }
    fn rebase(self: *Root, floor_resident: bool) !?Driver.Refused {
        const owner = self.storage();
        const state = switch (try owner.driver.snapshot(owner.allocator)) {
            .ok => |value| value,
            .refused => |refused| return refused,
        };
        defer owner.allocator.free(state);
        const next = try Driver.startReferenceWith(
            owner.allocator,
            owner.roots.program,
            .{ .state = state },
            self.execution(),
            try owner.driver.checkpointFloor(),
            floor_resident,
        );
        return self.swap(next, true);
    }
    fn swap(self: *Root, next: *Driver, core_episode: bool) !?Driver.Refused {
        const owner = self.storage();
        self.inherit(next);
        if (owner.driver.advancing()) {
            self.discardSwap(next);
            return error.InvalidState;
        }
        const moved = owner.driver.moveAttempt(next) catch |err| {
            self.discardSwap(next);
            return err;
        };
        if (moved) |refused| {
            self.discardSwap(next);
            return refused;
        }
        const previous = owner.driver;
        next.storage().fence = previous.storage().fence;
        const prev = previous.storage();
        next.storage().origin_checkpoint = prev.origin_checkpoint;
        if (prev.handed_control) |c| next.storage().handed_control = c;
        owner.driver = next;
        owner.core_episode = core_episode;
        if (!core_episode) owner.fallback_observed = false;
        self.endSwap(previous, .retire) catch |err| {
            if (previous.live()) self.discardSwap(previous);
            return err;
        };
        return null;
    }
    fn discardSwap(self: *Root, next: *Driver) void {
        kosmos.Scope.unrecorded(endSwap, .{ self, next, .discard }) catch
            std.debug.assert(self.storage().roots.reaper.holds(next));
    }
    fn endSwap(self: *Root, driver: *Driver, teardown: Teardown) !void {
        const owner = self.storage();
        endOrReap(driver, teardown, &owner.roots.reaper) catch |err| {
            if (driver.ending() and driver.storage().life.ending.resident)
                owner.driver.fenceResident();
            return err;
        };
    }
    fn settle(self: *Root) !?Driver.Refused {
        const owner = self.storage();
        const at_home = try owner.driver.realization() == homeOf(owner) and
            !owner.driver.needsReopen() and
            !(owner.origin == .program and owner.core_episode);
        if (at_home) {
            owner.core_episode = false;
            owner.fallback_observed = false;
            return null;
        }
        try self.observeHome();
        const driver = owner.driver;
        if (driver.storage().attempt == .armed and driver.storage().attempt.armed.settled) {
            if (try driver.clearSettled(driver.storage().attempt.armed)) |refused| return refused;
        }
        if (driver.hasActiveAttempt()) {
            if (homeOf(owner) == .core) return self.rehome();
            if (driver.storage().attempt == .armed) {
                switch (try driver.dropStaleArmed(driver.storage().attempt.armed, null)) {
                    .cleared => return self.rehome(),
                    .kept => {},
                    .refused => |refused| return refused,
                }
            }
            if (owner.origin == .program and
                (driver.storage().floored_resident or driver.needsReopen()))
                return self.rebase(false);
            return null;
        }
        return self.rehome();
    }
    fn rehome(self: *Root) !?Driver.Refused {
        const owner = self.storage();
        try owner.driver.clearStaleForHome();
        const state = switch (try owner.driver.snapshot(owner.allocator)) {
            .ok => |value| value,
            .refused => |refused| return refused,
        };
        defer owner.allocator.free(state);
        const floor = try owner.driver.checkpointFloor();
        const next = if (owner.origin == .program)
            try Driver.startProgramFloored(
                owner.allocator,
                owner.roots.program,
                .{ .state = state },
                self.execution(),
                floor,
            )
        else
            try Driver.startFloored(
                owner.allocator,
                owner.driver.storage().program,
                .{ .state = state },
                self.execution(),
                floor,
            );
        return self.swap(next, false);
    }
    fn observeHome(self: *Root) !void {
        const owner = self.storage();
        if (homeOf(owner) == .core or owner.core_episode or owner.fallback_observed or
            !owner.driver.live()) return;
        if (try owner.driver.realization() != .core) return;
        if (owner.roots.strict) return error.UndeclaredRealizationFallback;
        owner.roots.fallbacks += 1;
        owner.fallback_observed = true;
    }
    pub fn retire(self: *Root) !void {
        try self.observeHome();
        try self.storage().driver.retire();
        self.endTurn();
    }
    pub fn end(self: *Root, teardown: Teardown) !void {
        if (teardown != .discard) try self.observeHome();
        try self.storage().driver.end(teardown);
        self.endTurn();
    }
    pub fn close(self: *Root) !void {
        try self.observeHome();
        try self.storage().driver.close();
        self.endTurn();
    }
    pub fn destroy(self: *Root) !void {
        const owner = self.storage();
        try owner.driver.destroy();
        self.endTurn();
        owner.roots.rooted -= 1;
        owner.allocator.destroy(owner);
    }
    pub fn reap(self: *Root) void {
        const owner = self.storage();
        const reaper = &owner.roots.reaper;
        owner.driver.reapInto(reaper);
        self.endTurn();
        owner.roots.rooted -= 1;
        owner.allocator.destroy(owner);
    }
};

pub fn rootDriver(root: *Root) *Driver {
    if (comptime !watching) @compileError("rootDriver is test-only");
    return root.storage().driver;
}

fn originOf(program: *Program, image: kosmos.Capsule.Reference, runtime: kosmos.Digest) Origin {
    return if (program.packages(image, runtime)) .program else .selected;
}

fn homeOf(owner: *const RootStorage) Realization {
    return switch (owner.origin) {
        .program => owner.roots.program.realization(),
        .selected => .core,
    };
}

fn paceOf(roots: *const RootsStorage) u64 {
    return if (comptime watching) roots.pace else root_base_quantum;
}

const Relay = struct {
    publisher: Publisher,

    fn owner(self: *Relay) kosmos.Capsule.SwitchOwner {
        return .{ .context = self, .publish = publish };
    }
    fn publish(
        context: *anyopaque,
        _: kosmos.Capsule.Binding,
        source: []const u8,
        target: []const u8,
    ) kosmos.Capsule.SwitchDecision {
        const self: *Relay = @ptrCast(@alignCast(context));
        return self.publisher.publish(self.publisher.context, source, target);
    }
};

fn payload(control: data.invocation.Control) []const u8 {
    return switch (control) {
        .reply => |bytes| bytes,
        .cancel => |reason| switch (reason) {
            .text => |text| text,
            .bytes => |bytes| bytes,
        },
        .none, .resume_yield => &.{},
    };
}

fn withPayload(control: data.invocation.Control, owned: []const u8) data.invocation.Control {
    return switch (control) {
        .reply => .{ .reply = owned },
        .cancel => |reason| .{ .cancel = switch (reason) {
            .text => .{ .text = owned },
            .bytes => .{ .bytes = owned },
        } },
        .none, .resume_yield => control,
    };
}

const WitnessStorage = struct { allocator: std.mem.Allocator, roots: *RootsStorage };

const cut_pumps_max: usize = 1 << 20;

pub const Witness = opaque {
    fn storage(self: *Witness) *WitnessStorage {
        return @ptrCast(@alignCast(self));
    }
    fn roots(self: *Witness) *RootsStorage {
        return self.storage().roots;
    }

    pub fn realization(self: *Witness) Realization {
        return self.roots().program.realization();
    }
    pub fn fallbacks(self: *Witness) u64 {
        return self.roots().fallbacks;
    }
    pub fn status(self: *Witness) Status {
        return .{ .realization = self.realization(), .fallbacks = &self.roots().fallbacks };
    }
    pub fn strict(self: *Witness) bool {
        return self.roots().strict;
    }
    pub fn require(self: *Witness, strict_home: bool) void {
        self.roots().strict = strict_home;
    }
    pub fn observe(self: *Witness, recorder: ?Observer) void {
        if (comptime watching) self.roots().observer = recorder;
    }
    pub fn pace(self: *Witness, base_quantum: u64) void {
        if (comptime watching) self.roots().pace = base_quantum;
    }
    pub fn observer(self: *Witness) ?Observer {
        if (comptime !watching) return null;
        return self.roots().observer;
    }
    pub fn rootRealization(_: *Witness, root: *Root) !Realization {
        return root.storage().driver.realization();
    }
    pub fn driverRealization(_: *Witness, driver: *Driver) !Realization {
        return driver.realization();
    }
    pub fn home(_: *Witness, root: *Root) Realization {
        return homeOf(root.storage());
    }
    pub fn coreEpisode(_: *Witness, root: *Root) bool {
        return root.storage().core_episode;
    }
    pub fn observeStatistics(_: *Witness, root: *Root) !void {
        try root.storage().driver.observeStatistics();
    }
    pub fn statistics(_: *Witness, root: *Root) !kosmos.Diagnostics.Statistics {
        return root.storage().driver.statistics();
    }
    pub fn retiredStatistics(self: *Witness) ?kosmos.Diagnostics.Statistics {
        if (comptime !watching) return null;
        return self.roots().retired;
    }
    pub fn convertUndeclared(_: *Witness, root: *Root) !void {
        const owner = root.storage().driver.storage();
        if (owner.life != .live) return error.InvalidState;
        _ = try owner.host().runtimeBinding(owner.resident);
    }
    pub fn failPublication(_: *Witness) void {
        if (comptime watching) refusals = .{ .times = 1 };
    }
    pub fn finishCut(_: *Witness, root: *Root) !void {
        const owner = root.storage();
        if (owner.turn == null or owner.turn.?.phase != .advancing) return error.InvalidState;
        for (0..cut_pumps_max) |_| {
            switch (try owner.driver.pumpCut(root_base_quantum)) {
                .ok => |cut| if (cut) {
                    owner.turn.?.phase = .cut;
                    return;
                },
                .refused => |refused| return owner.driver.failed(refused),
            }
        }
        return error.UnfinishedTurn;
    }
};

fn testHost(a: std.mem.Allocator) !*kosmos.Host {
    return kosmos.Host.create(a, host_capacities);
}

fn destroyHost(host: *kosmos.Host) void {
    host.destroy() catch |err| {
        std.debug.panic("test host destruction failed: {s}", .{@errorName(err)});
    };
}

test "turn progress keeps observations and excludes late plan adoption" {
    const max = std.math.maxInt(u64);
    for ([_]u64{ 1, 9, max - 7 }) |origin| {
        var turn: TurnStart = .{ .origin = origin, .baseline = 1 };
        try std.testing.expectEqual(2, try turn.position(origin + 1));
        try std.testing.expectEqual(4, try turn.position(origin + 3));
        turn.before_publish = origin + 3;
        try std.testing.expectError(error.Overflow, turn.position(origin + 2));
        for (0..4) |delta| {
            const expected: u64 = if (delta < 2) 4 else 6;
            try std.testing.expectEqual(expected, try turn.position(origin + 3 + delta));
        }
    }
}

const BorrowedControlObserver = struct {
    digest: ?[32]u8 = null,
    seen: usize = 0,

    fn observer(self: *BorrowedControlObserver) Observer {
        return .{ .context = self, .handoff = record };
    }
    fn record(context: *anyopaque, _: [16]u8, event: Handoff) void {
        const self: *BorrowedControlObserver = @ptrCast(@alignCast(context));
        const handed = switch (event) {
            .advance => |value| value,
            .publish => |published| if (published.closes) return else published.handed,
            .start => return,
        };
        self.digest = recordDigest(data.invocation.Control, handed.control);
        self.seen += 1;
    }
};

const BorrowedSource = enum { checkpoint, capsule, evidence };

fn borrowedReceiptSlice(
    driver: *Driver,
    first: Driver.Publication,
    source: BorrowedSource,
) ![]const u8 {
    return switch (source) {
        .checkpoint => first.checkpoint[1..9],
        .capsule => (try (try driver.retainCapsule(.{
            .execution = @splat(1),
            .custody = @splat(2),
            .publication = null,
        })).value(driver))[1..9],
        .evidence => (first.certified orelse return error.CaptureNotHanded)
            .attempt.?.record[1..9],
    };
}

fn checkBorrowedControl(
    a: std.mem.Allocator,
    image: []const u8,
    source: BorrowedSource,
    split: bool,
    refuse_first: bool,
) !void {
    const launched = try launch(a, .of(image), .core);
    defer launched.close() catch |err| @panic(@errorName(err));
    const roots = launched.roots.storage();
    const host = roots.program.storage().host;
    if (source == .evidence) try Certification.attach(host, 9);
    defer if (source == .evidence) Certification.detach(host) catch |err| @panic(@errorName(err));
    var capture: CountedCapture = .{};
    const execution: Execution = if (source == .evidence) .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(5) },
        .revision = 1,
    } } else .reference;
    const driver = try Driver.startReference(
        a,
        roots.program,
        .{ .initial_args = &.{ 1, 42 } },
        execution,
    );
    defer driver.destroy() catch |err| @panic(@errorName(err));
    defer driver.discard() catch |err| @panic(@errorName(err));
    driver.watch(roots, @splat(5));
    const first = try driver.drive(a, .none, 256);
    defer a.free(first.outcome);
    const control: data.invocation.Control = .{
        .cancel = .{ .bytes = try borrowedReceiptSlice(driver, first, source) },
    };
    const expected = recordDigest(data.invocation.Control, control);
    var obs: BorrowedControlObserver = .{};
    launched.witness.observe(obs.observer());
    defer launched.witness.observe(null);
    if (refuse_first) {
        const site: RefusalSite = if (split) .advance else .publish;
        kosmos_refusals = .{ .err = error.Busy, .site = site, .times = 1 };
        defer kosmos_refusals = .{};
        if (split) {
            const res = try driver.beginAdvance(control, 256);
            try std.testing.expect(res == .refused);
        } else {
            try std.testing.expectError(error.Busy, driver.drive(a, control, 256));
        }
        try std.testing.expectEqual(@as(usize, 0), obs.seen);
    }
    if (split) {
        _ = try (try driver.beginAdvance(control, 256)).value(driver);
        try std.testing.expect(try (try driver.pumpCut(std.math.maxInt(u64))).value(driver));
    }
    const next = if (split)
        try driver.drive(a, .none, 0)
    else
        try driver.drive(a, control, 256);
    defer a.free(next.outcome);
    try std.testing.expectEqual(expected, next.applied_control.?);
    try std.testing.expectEqual(expected, next.segment.?.control);
    try std.testing.expectEqual(expected, obs.digest.?);
    try std.testing.expectEqual(@as(usize, 1), obs.seen);
    try std.testing.expectEqual(@as(u64, 256), next.segment.?.quantum);
}

test "a drive finishes reading controls borrowed from prior receipts" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    for ([_]BorrowedSource{ .checkpoint, .capsule, .evidence }) |source| {
        for ([_]bool{ false, true }) |split| {
            for ([_]bool{ false, true }) |refuse_first| {
                try checkBorrowedControl(a, &image, source, split, refuse_first);
            }
        }
    }
}

test "borrowed control digest keeps zero extra driver allocations" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    defer driver.destroy() catch |err| @panic(@errorName(err));
    defer driver.discard() catch |err| @panic(@errorName(err));
    const first = try driver.drive(a, .none, 256);
    defer a.free(first.outcome);
    const control: data.invocation.Control = .{ .cancel = .{ .bytes = first.checkpoint[1..9] } };
    const expected = recordDigest(data.invocation.Control, control);
    var exhausted = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const parent = driver.storage().parent;
    driver.storage().parent = exhausted.allocator();
    defer driver.storage().parent = parent;
    const next = try driver.drive(a, control, 256);
    defer a.free(next.outcome);
    try std.testing.expect(!exhausted.has_induced_failure);
    try std.testing.expectEqual(expected, next.applied_control.?);
    try std.testing.expectEqual(expected, next.segment.?.control);
}

test "a drive's segment digests allocate nothing from the driver" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const driver = try Driver.open(a, host.package(), .of(&image), instance, .reference);
    defer driver.destroy() catch |err| {
        std.debug.panic("test driver destruction failed: {s}", .{@errorName(err)});
    };
    defer driver.close() catch |err| {
        std.debug.panic("test driver close failed: {s}", .{@errorName(err)});
    };
    var exhausted = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const parent = driver.storage().parent;
    driver.storage().parent = exhausted.allocator();
    defer driver.storage().parent = parent;
    for ([_]data.invocation.Control{ .none, .resume_yield }) |control| {
        const published = try driver.drive(a, control, 256);
        defer a.free(published.outcome);
        const segment = published.segment orelse return error.MissingSegment;
        const expected = recordDigest(data.invocation.Control, control);
        try std.testing.expectEqual(expected, segment.control);
    }
    try std.testing.expect(!exhausted.has_induced_failure);
}

test "driver retires the current cut after refusal with a prior outer revision" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    for ([_]bool{ false, true }) |capsule| {
        const driver = try Driver.open(
            a,
            host.package(),
            .of(&image),
            .{ .initial_args = &.{ 1, 42 } },
            .reference,
        );
        defer driver.destroy() catch |err| @panic(@errorName(err));
        errdefer driver.discard() catch |err| @panic(@errorName(err));
        const initial = try driver.drive(a, .none, 256);
        defer a.free(initial.outcome);
        const expected = referenceOf(initial.checkpoint);
        const held = driver.storage();
        if (capsule) _ = try (try driver.retainCapsule(.{
            .execution = @splat(1),
            .custody = @splat(2),
            .publication = null,
        })).value(driver);
        const ticket = if (capsule) &held.capsule.?.ticket else &held.checkpoint.?.ticket;
        const revision = try driver.outerRevision();
        try std.testing.expectEqual(revision, ticket.outer_revision.?);
        ticket.outer_revision = revision - 1;
        var failed = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        try std.testing.expectError(
            error.OutOfMemory,
            driver.drive(failed.allocator(), .resume_yield, 256),
        );
        try std.testing.expectEqual(revision, try driver.outerRevision());
        const current = try (try driver.snapshot(a)).value(driver);
        defer a.free(current);
        try std.testing.expectEqualDeep(expected, referenceOf(current));
        try std.testing.expectEqualDeep(expected, referenceOf(held.checkpoint.?.state));
        try driver.retire();
    }
}

test "driver retains publication across failed drive and transfers without allocation" {
    const a = std.testing.allocator;
    // Historical yielding bytes identity, also exercised by Kosmos's public
    // large-state restoration tests. The original image is not recompiled.
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    var failing = std.testing.FailingAllocator.init(a, .{});
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const driver = try Driver.open(
        failing.allocator(),
        host.package(),
        .of(&image),
        instance,
        .reference,
    );
    defer driver.destroy() catch |err| {
        std.debug.panic("retired test driver destruction failed: {s}", .{@errorName(err)});
    };
    try driver.observeStatistics();
    const checkpoint = try expectInitialPublication(a, driver, &image);
    defer a.free(checkpoint);
    try std.testing.expectEqual(1, (try driver.statistics()).state_projections);
    const receipt = driver.storage().checkpoint.?;
    try std.testing.expectEqualSlices(u8, checkpoint, receipt.state);
    var no_output = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const origin = driver.storage().segment_origin.?;
    try std.testing.expectError(
        error.OutOfMemory,
        driver.drive(no_output.allocator(), .resume_yield, 256),
    );
    try std.testing.expectEqualDeep(origin, driver.storage().segment_origin.?);
    try std.testing.expectEqual(receipt, driver.storage().checkpoint.?);
    try std.testing.expectEqualSlices(u8, checkpoint, receipt.state);
    const continued = try driver.drive(a, .none, 0);
    defer a.free(continued.outcome);
    try std.testing.expectEqualDeep(
        referenceOf(checkpoint),
        continued.segment.?.input,
    );
    try std.testing.expect(!continued.segment.?.initial);
    try std.testing.expectEqual(@as(u64, 0), continued.segment.?.quantum);
    try std.testing.expectEqualDeep(
        referenceOf(continued.checkpoint),
        driver.storage().segment_origin.?.input,
    );
    const before = try driver.statistics();
    try std.testing.expectEqual(3, before.state_projections);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    const resident = driver.storage().resident;
    try driver.retire();
    try std.testing.expectError(error.InvalidHandle, kosmos.Diagnostics.statistics(host, resident));
    try std.testing.expectError(error.InvalidState, driver.drive(a, .none, 0));
    try expectRestoredPublication(a, host, &image, checkpoint);
}

fn expectInitialPublication(a: std.mem.Allocator, driver: *Driver, image: []const u8) ![]u8 {
    var frame = std.heap.ArenaAllocator.init(a);
    defer frame.deinit();
    const published = try driver.drive(frame.allocator(), .none, 256);
    const segment = published.segment.?;
    try std.testing.expectEqualDeep(
        referenceOf(&.{ 1, 42 }),
        segment.input,
    );
    try std.testing.expectEqualDeep(referenceOf(image), segment.image);
    const program = driver.storage().program.storage();
    const runtime = try program.host.retainRuntime(program.prepared);
    defer releaseForTest(program.host, runtime);
    try std.testing.expectEqual(try program.host.artifactIdentity(runtime), segment.runtime);
    try std.testing.expect(segment.initial);
    try std.testing.expectEqual(@as(u64, 256), segment.quantum);
    const encoded_control = try @import("protean_contracts").encodeOwned(
        data.invocation.Control,
        frame.allocator(),
        .none,
    );
    try std.testing.expectEqual(
        referenceOf(encoded_control).digest,
        segment.control,
    );
    var outcome = try data.invocation.decode(data.invocation.Outcome, a, published.outcome);
    defer outcome.deinit();
    try std.testing.expect(outcome.value == .yielded);
    return a.dupe(u8, published.checkpoint);
}

fn expectRestoredPublication(
    a: std.mem.Allocator,
    host: *kosmos.Host,
    image: []const u8,
    checkpoint: []const u8,
) !void {
    const restored = try Driver.open(
        a,
        host.package(),
        .of(image),
        .{ .state = checkpoint },
        .reference,
    );
    defer restored.destroy() catch |err| {
        std.debug.panic("closed test driver destruction failed: {s}", .{@errorName(err)});
    };
    const complete = try restored.drive(a, .resume_yield, 256);
    defer a.free(complete.outcome);
    try std.testing.expectEqualDeep(
        referenceOf(checkpoint),
        complete.segment.?.input,
    );
    try std.testing.expect(!complete.segment.?.initial);
    const encoded_control = try @import("protean_contracts").encodeOwned(
        data.invocation.Control,
        a,
        .resume_yield,
    );
    defer a.free(encoded_control);
    try std.testing.expectEqual(
        referenceOf(encoded_control).digest,
        complete.segment.?.control,
    );
    var outcome = try data.invocation.decode(data.invocation.Outcome, a, complete.outcome);
    defer outcome.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 1, 42 }, outcome.value.completed);
    try restored.close();
}

fn yieldingImage() ![52]u8 {
    var image: [52]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &image,
        "41424c5f4250493303000000200000000000000001000001020a00000001000001000100" ++
            "00020000070100000000000000000000",
    );
    return image;
}

fn expectStartedRealization(
    a: std.mem.Allocator,
    program: *Program,
    expected: Realization,
) !void {
    const driver = try Driver.start(a, program, .{ .initial_args = &.{ 1, 42 } }, .reference);
    defer driver.destroy() catch |err| {
        std.debug.panic("realization test driver destruction failed: {s}", .{@errorName(err)});
    };
    defer driver.retire() catch |err| {
        std.debug.panic("realization test driver retirement failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectEqual(expected, try driver.realization());
}

test "builtin program residents start on the selected realization" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    for ([_]Realization{ .core, .direct, .lockstep }) |selected| {
        const program = try Program.open(a, host.package(), .of(&image), selected);
        defer program.close() catch |err| {
            std.debug.panic("realization test program close failed: {s}", .{@errorName(err)});
        };
        try std.testing.expectEqual(selected, program.realization());
        try expectStartedRealization(a, program, selected);
    }
}

test "a full runtime table refuses with RegistryFull and admits again after a release" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const program = try Program.open(a, host.package(), .of(&image), .core);
    defer program.close() catch |err| {
        std.debug.panic("capacity test program close failed: {s}", .{@errorName(err)});
    };
    var copies: [host_capacities.runtime - 1]kosmos.RuntimeArtifact = undefined;
    for (&copies) |*copy| copy.* = try program.retainRuntime();
    defer for (copies) |copy| releaseForTest(host, copy);
    try std.testing.expectError(error.RegistryFull, program.retainRuntime());
    releaseForTest(host, copies[0]);
    copies[0] = try program.retainRuntime();
}

test "runtime-selected programs and drivers stay on the semantic core" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const packaged = try Program.open(a, host.package(), .of(&image), .direct);
    defer packaged.close() catch |err| {
        std.debug.panic("builtin test program close failed: {s}", .{@errorName(err)});
    };
    const runtime = try packaged.retainRuntime();
    defer releaseForTest(host, runtime);
    const selected = try Program.openSelected(a, host.package(), .of(&image), runtime, .core);
    defer selected.close() catch |err| {
        std.debug.panic("selected test program close failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectEqual(.core, selected.realization());
    try expectStartedRealization(a, selected, .core);
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const driver = try Driver.openSelected(
        a,
        host.package(),
        .of(&image),
        instance,
        runtime,
        .reference,
    );
    defer driver.destroy() catch |err| {
        std.debug.panic("selected test driver destruction failed: {s}", .{@errorName(err)});
    };
    defer driver.retire() catch |err| {
        std.debug.panic("selected test driver retirement failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectEqual(.core, try driver.realization());
}

const HandoffLog = struct {
    advances: usize = 0,
    closes: usize = 0,
    publications: usize = 0,
    started: usize = 0,
    quanta: [4]u64 = @splat(0),

    fn observer(self: *HandoffLog) Observer {
        return .{ .context = self, .handoff = record };
    }
    fn record(context: *anyopaque, _: [16]u8, event: Handoff) void {
        const self: *HandoffLog = @ptrCast(@alignCast(context));
        switch (event) {
            .start => self.started += 1,
            .advance => |handed| {
                self.quanta[self.advances + self.publications] = handed.quantum;
                self.advances += 1;
            },
            .publish => |published| {
                if (published.closes) {
                    self.closes += 1;
                } else {
                    self.quanta[self.advances + self.publications] = published.handed.quantum;
                    self.publications += 1;
                }
            },
        }
    }
};

test "roots launch the test selection unless the launcher chooses one" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), null);
    defer launched.close() catch |err| {
        std.debug.panic("default roots close failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectEqual(test_selection, launched.witness.realization());
    for ([_]Realization{ .core, .direct, .lockstep }) |selected| {
        const chosen = try launch(a, .of(&image), selected);
        defer chosen.close() catch |err| {
            std.debug.panic("chosen roots close failed: {s}", .{@errorName(err)});
        };
        try std.testing.expectEqual(selected, chosen.witness.realization());
    }
}

test "a root hands each request to the form its origin drives on every realization" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    var cuts: [6][2][32]u8 = undefined;
    for ([_]Realization{ .core, .direct, .lockstep }, 0..) |selected, form| {
        const launched = try launch(a, .of(&image), selected);
        defer launched.close() catch |err| {
            std.debug.panic("form roots close failed: {s}", .{@errorName(err)});
        };
        const host = kosmos.recordingHost(launched.roots.host());
        const runtime = try foreignRuntime(a, host);
        defer releaseForTest(host, runtime);
        for ([_]Origin{ .program, .selected }, 0..) |origin, kind| {
            var log: HandoffLog = .{};
            launched.witness.observe(log.observer());
            const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
            const root = switch (origin) {
                .program => try launched.roots.start(a, @splat(7), instance, .reference),
                .selected => try launched.roots.startSelected(
                    a,
                    @splat(7),
                    .of(&image),
                    instance,
                    runtime,
                    .reference,
                ),
            };
            defer root.destroy() catch |err| {
                std.debug.panic("form root destruction failed: {s}", .{@errorName(err)});
            };
            defer root.retire() catch |err| {
                std.debug.panic("form root retirement failed: {s}", .{@errorName(err)});
            };
            const admitted = try root.complete(a, .{ .control = .none, .quantum = 0 });
            a.free(admitted.outcome);
            const turned = try root.complete(a, .{ .control = .none, .quantum = 256 });
            defer a.free(turned.outcome);
            const cut = &cuts[form * 2 + kind];
            std.crypto.hash.sha2.Sha256.hash(turned.checkpoint, &cut[0], .{});
            std.crypto.hash.sha2.Sha256.hash(turned.outcome, &cut[1], .{});
            try std.testing.expectEqual(1, log.started);
            try std.testing.expectEqualSlices(u64, &.{ 0, 256 }, log.quanta[0..2]);
            const pumped: usize = @intFromBool(origin == .selected);
            try std.testing.expectEqual(2 * pumped, log.advances);
            try std.testing.expectEqual(2 * pumped, log.closes);
            try std.testing.expectEqual(2 - 2 * pumped, log.publications);
        }
    }
    for (cuts[1..]) |cut| try std.testing.expectEqualDeep(cuts[0], cut);
}

fn foreignRuntime(a: std.mem.Allocator, host: *kosmos.Host) !kosmos.RuntimeArtifact {
    const compiled = try kosmos.Compiler.compile(a, null, .{
        .hooks = .{ .control = false, .storage = true },
    });
    defer a.free(compiled);
    return host.admitRuntime(a, compiled, referenceOf(compiled).digest);
}

test "park and realization return a program root's snapshot refusal to the requester" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| {
        std.debug.panic("refusal fixture close failed: {s}", .{@errorName(err)});
    };
    const roots = launched.roots;
    const runtime = try roots.retainRuntime();
    defer releaseForTest(kosmos.recordingHost(roots.host()), runtime);
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const root = try roots.start(a, @splat(7), instance, .reference);
    defer root.destroy() catch |err| {
        std.debug.panic("refused root destruction failed: {s}", .{@errorName(err)});
    };
    defer root.retire() catch |err| {
        std.debug.panic("refused root retirement failed: {s}", .{@errorName(err)});
    };
    const provenance: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    var publisher: Recorded = .{};
    defer kosmos_refusals = .{};
    try std.testing.expectError(error.InvalidInput, kosmos.Capsule.read(a, ""));
    const reason = kosmos.Diagnostics.refusal();
    try std.testing.expect(reason.len != 0);
    kosmos_refusals = .{ .err = error.Busy, .site = .snapshot, .times = 2 };
    var scope: kosmos.Scope = .{};
    try std.testing.expectError(error.Busy, scope.run(Root.parkCapsule, .{ root, a, provenance }));
    try std.testing.expectEqualStrings(
        reason,
        scope.reason orelse return error.RefusalReasonMissing,
    );
    const args = .{ root, runtime, provenance, publisher.publisher() };
    try std.testing.expectError(error.Busy, scope.run(Root.realize, args));
    try std.testing.expectEqualStrings(
        reason,
        scope.reason orelse return error.RefusalReasonMissing,
    );
    try std.testing.expectEqual(2, kosmos_refusals.fired);
    try std.testing.expectEqual(0, publisher.decisions);
}

test "a root's origin follows its image and runtime wherever it is started restored or realized" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    for ([_]Realization{ .core, .direct, .lockstep }) |selected| {
        const launched = try launch(a, .of(&image), selected);
        defer launched.close() catch |err| {
            std.debug.panic("origin roots close failed: {s}", .{@errorName(err)});
        };
        const host = kosmos.recordingHost(launched.roots.host());
        const packaged = try launched.roots.retainRuntime();
        defer releaseForTest(host, packaged);
        const foreign = try foreignRuntime(a, host);
        defer releaseForTest(host, foreign);
        const packaged_identity = try host.artifactIdentity(packaged);
        const reference = referenceOf(&image);
        try std.testing.expectEqual(.program, launched.roots.origin(reference, null));
        try std.testing.expectEqual(.program, launched.roots.origin(reference, packaged_identity));
        const foreign_origin = launched.roots.origin(reference, try host.artifactIdentity(foreign));
        try std.testing.expectEqual(.selected, foreign_origin);
        const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
        const root = try launched.roots.startSelected(
            a,
            @splat(7),
            .of(&image),
            instance,
            foreign,
            .reference,
        );
        try std.testing.expectEqual(.selected, root.storage().origin);
        try std.testing.expectError(error.UnfinishedSession, launched.roots.close());
        var relay: Recorded = .{};
        const decision = try root.realize(packaged, .{
            .execution = @splat(1),
            .custody = @splat(2),
            .publication = null,
        }, relay.publisher());
        try std.testing.expectEqual(.committed, decision);
        try std.testing.expectEqual(1, relay.decisions);
        try std.testing.expectEqual(.program, root.storage().origin);
        try root.retire();
        try std.testing.expectError(error.UnfinishedSession, launched.roots.close());
        try root.destroy();
        const started = try launched.roots.startSelected(
            a,
            @splat(8),
            .of(&image),
            instance,
            packaged,
            .reference,
        );
        try std.testing.expectEqual(.program, started.storage().origin);
        try std.testing.expectEqual(selected, try started.storage().driver.realization());
        try started.retire();
        try started.destroy();
    }
}

const Recorded = struct {
    decisions: u32 = 0,

    fn publisher(self: *Recorded) Publisher {
        return .{ .context = self, .publish = publish };
    }
    fn publish(
        context: *anyopaque,
        _: []const u8,
        _: []const u8,
    ) kosmos.Capsule.SwitchDecision {
        const self: *Recorded = @ptrCast(@alignCast(context));
        self.decisions += 1;
        return .committed;
    }
};

const SkippedCapture = struct {
    fn select(
        _: *anyopaque,
        _: Subject,
        _: Certification.Pair,
        _: Source,
    ) anyerror!CaptureSelection {
        return .skipped;
    }
};

test "a core turn of a direct program plans its capture on the core reference" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| {
        std.debug.panic("planned roots close failed: {s}", .{@errorName(err)});
    };
    const program = launched.roots.storage().program;
    var context: u8 = 0;
    const owned: Owned = .{ .certifier = .{
        .context = &context,
        .select = SkippedCapture.select,
    }, .subject = .{ .task = @splat(3) }, .revision = 1 };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const driver = try Driver.startReference(a, program, instance, .{ .certified = owned });
    defer driver.destroy() catch |err| {
        std.debug.panic("planned driver destruction failed: {s}", .{@errorName(err)});
    };
    defer driver.discard() catch |err| {
        std.debug.panic("planned driver discard failed: {s}", .{@errorName(err)});
    };
    const host = program.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| {
        std.debug.panic("planned certifier detach failed: {s}", .{@errorName(err)});
    };
    const planned = try Certification.planned(host, program.reference());
    try std.testing.expect(planned != null);
    try std.testing.expectEqual(planned, try driver.pairOf());
}

const CountedCapture = struct {
    surrendered: u32 = 0,
    released: u32 = 0,
    released_key: ?AttemptKey = null,
    refusal: ?anyerror = null,

    fn certifier(self: *CountedCapture) Certifier {
        return .{
            .context = self,
            .select = select,
            .surrender = surrender,
            .release = releaseKey,
        };
    }
    fn counted(context: *anyopaque) *CountedCapture {
        return @ptrCast(@alignCast(context));
    }
    fn select(
        _: *anyopaque,
        _: Subject,
        _: Certification.Pair,
        _: Source,
    ) anyerror!CaptureSelection {
        return .{ .selected = .{ .issuer = 9, .sequence = 1 } };
    }
    fn surrender(context: *anyopaque, _: Subject, _: AttemptKey) anyerror!void {
        counted(context).surrendered += 1;
        if (counted(context).refusal) |err| return err;
    }
    fn releaseKey(context: *anyopaque, key: AttemptKey) void {
        counted(context).released_key = key;
        counted(context).released += 1;
    }
};

const FailingSite = struct {
    err: kosmos.Error,
    runs: *u32,

    fn run(_: *Driver, site: FailingSite) kosmos.Failure!void {
        site.runs.* += 1;
        return site.err;
    }
};

fn armDriver(driver: *Driver) !void {
    if (try driver.arm()) |refused| return driver.failed(refused);
}

test "a physical failure drops an armed capture once and retries the call without it" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| {
        std.debug.panic("dropped roots close failed: {s}", .{@errorName(err)});
    };
    const program = launched.roots.storage().program;
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(4) },
        .revision = 1,
    };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const driver = try Driver.startReference(a, program, instance, .{ .certified = owned });
    defer driver.destroy() catch |err| {
        std.debug.panic("dropped driver destruction failed: {s}", .{@errorName(err)});
    };
    defer driver.discard() catch |err| {
        std.debug.panic("dropped driver discard failed: {s}", .{@errorName(err)});
    };
    const host = program.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| {
        std.debug.panic("dropped certifier detach failed: {s}", .{@errorName(err)});
    };
    try armDriver(driver);
    const armed = switch (driver.storage().attempt) {
        .armed => |held| held,
        else => return error.CaptureNotArmed,
    };
    var runs: u32 = 0;
    const site: FailingSite = .{ .err = error.OutOfMemory, .runs = &runs };
    const outcome = try driver.call(FailingSite.run, .{site});
    try std.testing.expectEqual(2, runs);
    try std.testing.expect(outcome == .refused);
    try std.testing.expectEqual(null, outcome.refused.settlement);
    const omission = driver.omission() orelse return error.OmissionNotRecorded;
    try std.testing.expectEqual(armed.pair, omission.pair);
    try std.testing.expectEqual(.evidence_unavailable, omission.reason);
    try std.testing.expectEqual(1, capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
}

test "a read while armed drops the capture once and refuses as a value" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| {
        std.debug.panic("read roots close failed: {s}", .{@errorName(err)});
    };
    const program = launched.roots.storage().program;
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(4) },
        .revision = 1,
    };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const host = program.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| {
        std.debug.panic("read certifier detach failed: {s}", .{@errorName(err)});
    };
    defer kosmos_refusals = .{};
    const provenance: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    for ([_]RefusalSite{ .snapshot, .runtime, .observe, .capsule }) |site| {
        for ([_]u32{ 1, 2 }) |times| {
            const driver = try Driver.startReference(a, program, instance, .{ .certified = owned });
            defer driver.destroy() catch |err| {
                std.debug.panic("read driver destruction failed: {s}", .{@errorName(err)});
            };
            defer driver.discard() catch |err| {
                std.debug.panic("read driver discard failed: {s}", .{@errorName(err)});
            };
            try armDriver(driver);
            try std.testing.expect(driver.attemptOpen());
            kosmos_refusals = .{ .err = error.OutOfMemory, .site = site, .times = times };
            const refused = switch (site) {
                .snapshot => try readRefused(a, try driver.snapshot(a)),
                .runtime => try readRefused(a, try driver.runtimeBytes(a)),
                .observe => observed: {
                    const outcome = try driver.runtimeObservation(a);
                    if (outcome == .ok) a.free(outcome.ok.observation);
                    break :observed outcome == .refused;
                },
                .capsule => captured: {
                    const outcome = try driver.publishCapsule(a, .outer_execution, provenance);
                    if (outcome == .ok) a.free(outcome.ok.capsule);
                    break :captured outcome == .refused;
                },
                else => unreachable,
            };
            try std.testing.expectEqual(times, kosmos_refusals.fired);
            try std.testing.expectEqual(times == 2, refused);
            try std.testing.expect(!driver.attemptOpen());
            try std.testing.expect(driver.omission() != null);
        }
    }
}

fn readRefused(a: std.mem.Allocator, outcome: Outcome([]u8)) !bool {
    switch (outcome) {
        .ok => |bytes| {
            a.free(bytes);
            return false;
        },
        .refused => |refused| {
            try std.testing.expectEqual(null, refused.settlement);
            return true;
        },
    }
}

test "T-B13 a finish whose program release fails returns the error and resumes" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const driver = try Driver.open(a, host.package(), .of(&image), instance, .reference);
    defer driver.destroy() catch |err| {
        std.debug.panic("finished driver destruction failed: {s}", .{@errorName(err)});
    };
    const program = driver.storage().program;
    const stale = try program.prepare(a, &image);
    try host.releasePrepared(stale);
    const prepared = program.storage().prepared;
    program.storage().prepared = stale;
    try std.testing.expectError(error.InvalidHandle, driver.discard());
    try std.testing.expect(!driver.live());
    try std.testing.expect(driver.ending());
    try std.testing.expectEqual(1, program.storage().residents);
    try std.testing.expectEqual(1, (try kosmos.Diagnostics.census(host)).resident);
    try std.testing.expectError(error.InvalidState, driver.description());
    try std.testing.expectError(error.InvalidState, driver.source());
    program.storage().prepared = prepared;
    try driver.discard();
    try std.testing.expect(!driver.live() and !driver.ending());
    try std.testing.expectEqual(0, program.storage().residents);
    const after = try kosmos.Diagnostics.census(host);
    try std.testing.expectEqual(0, after.resident);
    try std.testing.expectEqual(0, after.prepared);
    try std.testing.expectEqual(0, after.runtime);
    try std.testing.expectError(error.InvalidState, driver.description());
    try std.testing.expectError(error.InvalidState, driver.source());
    try std.testing.expectEqual(null, driver.settling());
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("tb13 roots close: {s}", .{@errorName(err)});
    const root = try launched.roots.start(a, @splat(1), instance, .reference);
    defer root.destroy() catch |err| std.debug.panic("tb13 root destroy: {s}", .{@errorName(err)});
    try root.end(.discard);
    try std.testing.expectError(
        error.InvalidState,
        root.begin(.{ .control = .none, .quantum = 1 }),
    );
    try std.testing.expectError(error.InvalidState, root.source());
}

fn expectBusyPairRead(
    a: std.mem.Allocator,
    program: *Program,
    instance: data.invocation.Instance,
    owned: Owned,
    omission: Omission,
) !void {
    const carried = try Driver.startReference(a, program, instance, .{ .certified = owned });
    defer carried.destroy() catch |err| {
        std.debug.panic("carried driver destruction failed: {s}", .{@errorName(err)});
    };
    defer carried.discard() catch |err| {
        std.debug.panic("carried driver discard failed: {s}", .{@errorName(err)});
    };
    try carried.carryDropped(omission);
    const prior = kosmos_refusals;
    defer kosmos_refusals = prior;
    kosmos_refusals = .{ .err = error.Busy, .site = .executing_pair, .times = 1 };
    var runs: u32 = 0;
    const site: FailingSite = .{ .err = error.Capacity, .runs = &runs };
    const outcome = try carried.call(FailingSite.run, .{site});
    try std.testing.expect(outcome == .refused);
    const refused = outcome.refused;
    try std.testing.expectEqual(1, runs);
    try std.testing.expectEqual(1, kosmos_refusals.fired);
    try std.testing.expectEqual(error.Busy, refused.cause());
    try std.testing.expect(!refused.settles());
    try std.testing.expectEqual(null, refused.settlement);
    try std.testing.expectEqual(omission, carried.omission().?);
}

test "a take that runs out of memory drops the capture and its omission settles once on the retry" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| {
        std.debug.panic("taken roots close failed: {s}", .{@errorName(err)});
    };
    const roots = launched.roots.storage();
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(4) },
        .revision = 1,
    };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const host = roots.program.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| {
        std.debug.panic("taken certifier detach failed: {s}", .{@errorName(err)});
    };
    const driver = try Driver.startReference(a, roots.program, instance, .{ .certified = owned });
    defer driver.destroy() catch |err| {
        std.debug.panic("taken driver destruction failed: {s}", .{@errorName(err)});
    };
    defer driver.discard() catch |err| {
        std.debug.panic("taken driver discard failed: {s}", .{@errorName(err)});
    };
    driver.watch(roots, @splat(4));
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    const armed = switch (driver.storage().attempt) {
        .armed => |held| held,
        else => return error.CaptureNotArmed,
    };
    defer kosmos_refusals = .{};
    kosmos_refusals = .{ .err = error.OutOfMemory, .site = .take, .times = 1 };
    var runs: u32 = 0;
    const semantic: FailingSite = .{ .err = error.InvalidInput, .runs = &runs };
    const first = try driver.call(FailingSite.run, .{semantic});
    try std.testing.expectEqual(1, runs);
    try std.testing.expectEqual(1, kosmos_refusals.fired);
    try std.testing.expect(first == .refused);
    try std.testing.expectEqual(error.OutOfMemory, first.refused.cause());
    try std.testing.expect(!first.refused.settles());
    try std.testing.expectEqual(null, first.refused.settlement);
    try std.testing.expect(!driver.attemptOpen());
    try std.testing.expectEqual(1, capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
    const omission = driver.omission() orelse return error.OmissionNotRecorded;
    try std.testing.expectEqual(armed.pair, omission.pair);
    const dropped = omission.dropped orelse return error.DropNotReported;
    try std.testing.expectEqual(armed.key, dropped.key);
    try std.testing.expect(dropped.bytes != 0);
    try armDriver(driver);
    try std.testing.expectEqual(omission, driver.omission().?);
    try expectBusyPairRead(a, roots.program, instance, owned, omission);
    const retried = try driver.call(FailingSite.run, .{semantic});
    try std.testing.expectEqual(2, runs);
    try std.testing.expectEqual(1, kosmos_refusals.fired);
    try std.testing.expect(retried == .refused);
    try std.testing.expectEqual(error.InvalidInput, retried.refused.cause());
    try std.testing.expect(retried.refused.settles());
    const settlement = retried.refused.settlement orelse return error.SettlementMissing;
    try std.testing.expectEqual(Settlement{ .missing = omission }, settlement);
    try std.testing.expectEqual(null, driver.omission());
    const later = try driver.call(FailingSite.run, .{semantic});
    try std.testing.expect(later == .refused);
    if (later.refused.settlement) |again| try std.testing.expectEqual(null, again.missing.dropped);
    try std.testing.expectEqual(1, capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
}

test "a read that fails after a publication leaves the handed key with that publication" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| {
        std.debug.panic("handed roots close failed: {s}", .{@errorName(err)});
    };
    const roots = launched.roots.storage();
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(4) },
        .revision = 1,
    };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const host = roots.program.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| {
        std.debug.panic("handed certifier detach failed: {s}", .{@errorName(err)});
    };
    const driver = try Driver.startReference(a, roots.program, instance, .{ .certified = owned });
    defer driver.destroy() catch |err| {
        std.debug.panic("handed driver destruction failed: {s}", .{@errorName(err)});
    };
    errdefer if (driver.live()) driver.discard() catch |err| {
        std.debug.panic("handed driver discard failed: {s}", .{@errorName(err)});
    };
    driver.watch(roots, @splat(4));
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    const published = try driver.drive(a, .none, 0);
    defer a.free(published.outcome);
    const certified = published.certified orelse return error.CaptureNotHanded;
    const attempt = certified.attempt orelse return error.CaptureNotHanded;
    try std.testing.expectEqual(attempt.key, driver.storage().attempt.handed.key);
    defer kosmos_refusals = .{};
    for ([_]RefusalSite{ .snapshot, .runtime, .observe, .capsule }) |site| {
        for ([_]kosmos.Error{ error.OutOfMemory, error.InvalidInput }) |err| {
            kosmos_refusals = .{ .err = err, .site = site, .times = 1 };
            try std.testing.expect(try handedReadRefused(a, driver, site));
            try std.testing.expectEqual(1, kosmos_refusals.fired);
            try std.testing.expectEqual(attempt.key, driver.storage().attempt.handed.key);
            try std.testing.expectEqual(attempt.record.ptr, driver.storage().evidence.?.ptr);
            try std.testing.expectEqual(null, driver.omission());
            try std.testing.expectEqual(0, capture.surrendered);
            try std.testing.expectEqual(0, capture.released);
        }
    }
    try driver.discard();
    try std.testing.expectEqual(null, driver.custodyKey());
    try std.testing.expectEqual(1, capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
}

test "T-B23 a first publish OutOfMemory never reaches the verdict under an exhausted allocator" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| {
        std.debug.panic("exhausted roots close failed: {s}", .{@errorName(err)});
    };
    const roots = launched.roots.storage();
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(4) },
        .revision = 1,
    };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const host = roots.program.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| {
        std.debug.panic("exhausted certifier detach failed: {s}", .{@errorName(err)});
    };
    const driver = try Driver.startReference(a, roots.program, instance, .{ .certified = owned });
    defer driver.destroy() catch |err| {
        std.debug.panic("exhausted driver destruction failed: {s}", .{@errorName(err)});
    };
    defer driver.discard() catch |err| {
        std.debug.panic("exhausted driver discard failed: {s}", .{@errorName(err)});
    };
    driver.watch(roots, @splat(4));
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    try std.testing.expect(driver.attemptOpen());
    var frame = std.heap.ArenaAllocator.init(a);
    defer frame.deinit();
    var exhausted = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const parent = driver.storage().parent;
    driver.storage().parent = exhausted.allocator();
    defer kosmos_refusals = .{};
    kosmos_refusals = .{ .err = error.OutOfMemory, .site = .publish, .times = 1 };
    const published = driver.publish(frame.allocator(), .none, 0);
    driver.storage().parent = parent;
    const value = try published;
    try std.testing.expect(value == .published);
    try std.testing.expectEqual(1, kosmos_refusals.fired);
    try std.testing.expect(!exhausted.has_induced_failure);
    try std.testing.expectEqual(1, capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
    const certified = value.published.certified orelse return error.ReportMissing;
    try std.testing.expectEqual(null, certified.attempt);
    try std.testing.expect(certified.dropped != null);
}

fn handedReadRefused(a: std.mem.Allocator, driver: *Driver, site: RefusalSite) !bool {
    const provenance: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    switch (site) {
        .snapshot => return readRefused(a, try driver.snapshot(a)),
        .runtime => return readRefused(a, try driver.runtimeBytes(a)),
        .observe => {
            const outcome = try driver.runtimeObservation(a);
            if (outcome == .ok) a.free(outcome.ok.observation);
            if (outcome == .refused) try std.testing.expectEqual(null, outcome.refused.settlement);
            return outcome == .refused;
        },
        .capsule => {
            const outcome = try driver.publishCapsule(a, .outer_execution, provenance);
            if (outcome == .ok) a.free(outcome.ok.capsule);
            if (outcome == .refused) try std.testing.expectEqual(null, outcome.refused.settlement);
            return outcome == .refused;
        },
        else => unreachable,
    }
}

const Constructed = enum { open, selected, started, reference, capsule };
const Rooted = enum { started, selected, restored };

test "L5 a driver whose first step fails is still owned" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| {
        std.debug.panic("owned roots close failed: {s}", .{@errorName(err)});
    };
    const roots = launched.roots;
    const program = roots.storage().program;
    const host = program.storage().host;
    const runtime = try foreignRuntime(a, host);
    defer releaseForTest(host, runtime);
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const capsule = try parkedCapsule(a, roots);
    defer a.free(capsule);
    var accepting: u8 = 0;
    const verifier: kosmos.Capsule.Verifier = .{ .context = &accepting, .claim = acceptClaim };
    defer kosmos_refusals = .{};
    defer teardown_faults = .{};
    var reaper: Reaper = .{};
    for (std.enums.values(Constructed)) |constructed| {
        const image_content: Content = .of(&image);
        const driver =
            try constructedDriver(a, roots, image_content, runtime, capsule, verifier, constructed);
        try failFirstStep(driver, constructed == .capsule);
        teardown_faults = .{ .times = 1 };
        try std.testing.expectError(error.Busy, endOrReap(driver, .discard, &reaper));
        try std.testing.expect(reaper.holds(driver));
    }
    try reaper.drain();
    try std.testing.expect(reaper.empty());
    for (std.enums.values(Rooted)) |rooted| {
        const root = switch (rooted) {
            .started => try roots.start(a, @splat(9), instance, .reference),
            .selected => try roots.startSelected(
                a,
                @splat(9),
                .of(&image),
                instance,
                runtime,
                .reference,
            ),
            .restored => try roots.restore(a, @splat(9), .of(&image), null, capsule, verifier, .{
                .control = .none,
                .quantum = 256,
                .cut_ready = false,
            }, .reference),
        };
        const driver = root.storage().driver;
        try failFirstStep(driver, rooted == .restored);
        teardown_faults = .{ .times = 1 };
        try std.testing.expectError(error.Busy, root.end(.discard));
        root.reap();
        try std.testing.expect(roots.reaper().holds(driver));
    }
    try roots.reaper().drain();
    try std.testing.expect(roots.reaper().empty());
}

fn constructedDriver(
    a: std.mem.Allocator,
    roots: anytype,
    image: Content,
    runtime: anytype,
    capsule: []const u8,
    verifier: kosmos.Capsule.Verifier,
    constructed: Constructed,
) !*Driver {
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const program = roots.storage().program;
    return switch (constructed) {
        .open => Driver.open(a, roots.host(), image, instance, .reference),
        .selected => Driver.openSelected(a, roots.host(), image, instance, runtime, .reference),
        .started => Driver.start(a, program, instance, .reference),
        .reference => roots.reference(a, instance),
        .capsule => Driver.openCapsule(
            a,
            roots.host(),
            image,
            null,
            capsule,
            verifier,
            1,
            null,
            null,
            .reference,
        ),
    };
}

fn failFirstStep(driver: *Driver, restored: bool) !void {
    const direct = !restored and try driver.realization() != .core;
    const site: RefusalSite = if (restored) .pump else if (direct) .publish else .advance;
    kosmos_refusals = .{ .err = error.Busy, .site = site, .times = 1 };
    const refused = if (restored)
        (try driver.pump(root_base_quantum)) == .refused
    else if (direct) blk: {
        const out = try driver.publish(std.testing.allocator, .none, 256);
        if (out == .published) std.testing.allocator.free(out.published.outcome);
        break :blk out == .refused;
    } else (try driver.beginAdvance(.none, 256)) == .refused;
    try std.testing.expect(refused);
    try std.testing.expectEqual(1, kosmos_refusals.fired);
}

fn parkedCapsule(a: std.mem.Allocator, roots: *Roots) ![]u8 {
    const driver = try roots.reference(a, .{ .initial_args = &.{ 1, 42 } });
    defer driver.destroy() catch |err| {
        std.debug.panic("parked driver destruction failed: {s}", .{@errorName(err)});
    };
    defer driver.discard() catch |err| {
        std.debug.panic("parked driver discard failed: {s}", .{@errorName(err)});
    };
    driver.watch(roots.storage(), @splat(9));
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    const provenance: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    const receipt = try (try driver.publishCapsule(a, .outer_execution, provenance)).value(driver);
    return receipt.capsule;
}

fn acceptClaim(
    _: *anyopaque,
    _: kosmos.Capsule.Reference,
    _: kosmos.Capsule.Record,
    _: kosmos.Capsule.Reference,
) kosmos.Capsule.ClaimError!void {}

test "a transient failure keeps an armed capture until a retired driver surrenders it" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| {
        std.debug.panic("forfeited roots close failed: {s}", .{@errorName(err)});
    };
    const program = launched.roots.storage().program;
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(4) },
        .revision = 1,
    };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const driver = try Driver.startReference(a, program, instance, .{ .certified = owned });
    defer driver.destroy() catch |err| {
        std.debug.panic("forfeited driver destruction failed: {s}", .{@errorName(err)});
    };
    const host = program.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| {
        std.debug.panic("forfeited certifier detach failed: {s}", .{@errorName(err)});
    };
    try armDriver(driver);
    const armed = switch (driver.storage().attempt) {
        .armed => |held| held,
        else => return error.CaptureNotArmed,
    };
    for ([_]kosmos.Error{ error.Busy, error.RegistryFull }) |err| {
        var runs: u32 = 0;
        const site: FailingSite = .{ .err = err, .runs = &runs };
        const outcome = try driver.call(FailingSite.run, .{site});
        try std.testing.expectEqual(1, runs);
        try std.testing.expect(outcome == .refused);
        try std.testing.expectEqual(null, outcome.refused.settlement);
        try std.testing.expectEqual(armed, driver.storage().attempt.armed);
    }
    try std.testing.expectEqual(0, capture.surrendered);
    try std.testing.expectEqual(0, capture.released);
    try driver.retire();
    try std.testing.expectEqual(.none, std.meta.activeTag(driver.storage().attempt));
    try std.testing.expectEqual(1, capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
}

test "a driver whose surrender fails is lost and owning until its end surrenders again" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| {
        std.debug.panic("ending roots close failed: {s}", .{@errorName(err)});
    };
    const program = launched.roots.storage().program;
    const host = program.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| {
        std.debug.panic("ending certifier detach failed: {s}", .{@errorName(err)});
    };
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(4) },
        .revision = 1,
    };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    for ([_]bool{ false, true }) |discarding| {
        capture = .{ .refusal = error.OutOfMemory };
        const driver = try Driver.startReference(a, program, instance, .{ .certified = owned });
        defer driver.destroy() catch |err| {
            std.debug.panic("ending driver destruction failed: {s}", .{@errorName(err)});
        };
        try armDriver(driver);
        try std.testing.expect(driver.attemptOpen());
        const failed = if (discarding) driver.discard() else driver.retire();
        try std.testing.expectError(error.OutOfMemory, failed);
        try std.testing.expect(driver.ending());
        try std.testing.expectError(error.InvalidState, driver.pump(1));
        try std.testing.expectEqual(1, capture.surrendered);
        try std.testing.expectEqual(0, capture.released);
        capture.refusal = null;
        if (discarding) try driver.discard() else try driver.retire();
        try std.testing.expect(!driver.live() and !driver.ending());
        try std.testing.expectEqual(2, capture.surrendered);
        try std.testing.expectEqual(1, capture.released);
    }
    capture = .{ .refusal = error.OutOfMemory };
    const lost = try Driver.startReference(a, program, instance, .{ .certified = owned });
    defer lost.destroy() catch |err| {
        std.debug.panic("lost driver destruction failed: {s}", .{@errorName(err)});
    };
    try armDriver(lost);
    const key = lost.storage().attempt.armed.key;
    try std.testing.expectError(error.OutOfMemory, lost.lose());
    try std.testing.expect(!lost.live());
    try std.testing.expectEqual(key, lost.storage().life.ending.key.?);
    try std.testing.expectEqual(1, capture.surrendered);
    try std.testing.expectError(error.InvalidState, lost.pump(1));
    try std.testing.expectError(error.OutOfMemory, lost.destroy());
    try std.testing.expectEqual(key, lost.storage().life.ending.key.?);
    try std.testing.expectEqual(2, capture.surrendered);
    capture.refusal = null;
    try lost.retire();
    try std.testing.expect(lost.storage().life == .ended);
    try std.testing.expectEqual(3, capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
}

test "post-publication failures" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| {
        std.debug.panic("lost roots close failed: {s}", .{@errorName(err)});
    };
    const host = kosmos.recordingHost(launched.roots.host());
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| {
        std.debug.panic("lost certifier detach failed: {s}", .{@errorName(err)});
    };
    const runtime = try foreignRuntime(a, host);
    defer releaseForTest(host, runtime);
    for ([_]Origin{ .program, .selected }) |origin| {
        try expectLostRoot(a, launched, &image, runtime, origin);
    }
    try expectLostDriver(a, launched);
}

fn loseAttempt(a: std.mem.Allocator, driver: *Driver) !void {
    const owner = driver.storage();
    try armDriver(driver);
    const armed = switch (owner.attempt) {
        .armed => |held| held,
        else => return error.CaptureNotArmed,
    };
    const taken = try Certification.takeRecord(owner.host(), owner.resident, a, armed.key.raw());
    if (taken) |record| a.free(record);
}

fn expectLostCapture(capture: CountedCapture) !void {
    try std.testing.expectEqual(3, capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
}

fn expectLostRoot(
    a: std.mem.Allocator,
    launched: Launched,
    image: []const u8,
    runtime: kosmos.RuntimeArtifact,
    origin: Origin,
) !void {
    var capture: CountedCapture = .{ .refusal = error.OutOfMemory };
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(5) },
        .revision = 1,
    };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const root = switch (origin) {
        .program => try launched.roots.start(a, @splat(5), instance, .{ .certified = owned }),
        .selected => try launched.roots.startSelected(
            a,
            @splat(5),
            .of(image),
            instance,
            runtime,
            .{ .certified = owned },
        ),
    };
    defer root.destroy() catch |err| {
        std.debug.panic("lost root destruction failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectEqual(origin, root.storage().origin);
    try root.begin(.{ .control = .none, .quantum = 256 });
    if (origin == .selected) {
        if (try root.hand()) |_| return error.HandRefused;
        try launched.witness.finishCut(root);
    }
    try loseAttempt(a, root.storage().driver);
    try std.testing.expectError(error.OutOfMemory, root.step(a));
    try std.testing.expectError(error.InvalidState, root.step(a));
    try std.testing.expectError(error.InvalidState, root.retainTurn(a, .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    }));
    try std.testing.expect(root.storage().driver.storage().life.ending.key != null);
    capture.refusal = null;
    try root.retire();
    try expectLostCapture(capture);
}

fn expectLostDriver(a: std.mem.Allocator, launched: Launched) !void {
    var capture: CountedCapture = .{ .refusal = error.OutOfMemory };
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(6) },
        .revision = 1,
    };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const roots = launched.roots.storage();
    const driver = try Driver.startReference(a, roots.program, instance, .{ .certified = owned });
    defer driver.destroy() catch |err| {
        std.debug.panic("lost driver destruction failed: {s}", .{@errorName(err)});
    };
    driver.watch(roots, @splat(6));
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    try loseAttempt(a, driver);
    try std.testing.expectError(error.OutOfMemory, driver.drive(a, .none, 0));
    try std.testing.expectError(error.InvalidState, driver.drive(a, .none, 0));
    try std.testing.expectError(error.InvalidState, driver.retainCapsule(.{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    }));
    try std.testing.expect(driver.storage().life.ending.key != null);
    capture.refusal = null;
    try driver.retire();
    try expectLostCapture(capture);
}

test "R13.3 settled attempt survives take OOM without InvalidState" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("r13.3 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("r13.3 detach: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(11) },
        .revision = 1,
    };
    const driver = try Driver.startReference(
        a,
        launched.roots.storage().program,
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer driver.destroy() catch |err| std.debug.panic("r13.3 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("r13.3 discard: {s}", .{@errorName(err)});
    kosmos_refusals = .{ .err = error.OutOfMemory, .site = .take, .times = 1 };
    defer kosmos_refusals = .{};
    const outcome = try driver.publish(a, .{ .reply = "unexpected" }, 256);
    try std.testing.expect(outcome == .refused);
    try std.testing.expectEqual(error.OutOfMemory, outcome.refused.cause());
    try std.testing.expect(!outcome.refused.settles());
    try std.testing.expectEqual(null, outcome.refused.settlement);
    try std.testing.expectEqual(1, kosmos_refusals.fired);
    try std.testing.expect(driver.attemptOpen());
    const key = driver.storage().attempt.armed.key;
    const record = (try Certification.takeRecord(
        host,
        driver.storage().resident,
        a,
        key.raw(),
    )) orelse return error.MissingEvidence;
    defer a.free(record);
    try std.testing.expect(matchAttemptRecord(record, key, driver.storage().attempt.armed.pair));
}

fn heldDropDriver(
    a: std.mem.Allocator,
    program: *Program,
    capture: *CountedCapture,
    started: bool,
) !*Driver {
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(12) },
        .revision = 1,
    };
    const driver = try Driver.startReference(
        a,
        program,
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    errdefer {
        driver.discard() catch |err| std.debug.panic("r13.4 err discard: {s}", .{@errorName(err)});
        driver.destroy() catch |err| std.debug.panic("r13.4 err destroy: {s}", .{@errorName(err)});
    }
    if (started) {
        _ = try (try driver.beginAdvance(.none, 256)).value(driver);
        for (0..cut_pumps_max) |_| {
            if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
        } else return error.UnfinishedTurn;
    }
    capture.refusal = error.OutOfMemory;
    kosmos_refusals = .{ .err = error.OutOfMemory, .site = .publish, .times = 1 };
    defer kosmos_refusals = .{};
    const quantum: u64 = if (started) 0 else 256;
    try std.testing.expectError(error.OutOfMemory, driver.publish(a, .none, quantum));
    try std.testing.expect(driver.storage().attempt == .dropped);
    try std.testing.expect(driver.storage().attempt.dropped.held);
    try std.testing.expectEqual(started, driver.storage().attempt.dropped.started);
    capture.refusal = null;
    return driver;
}

test "R13.4 and R15.5 held drop retries surrender on arm, settle, and certified" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("r13.4 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("r13.4 detach: {s}", .{@errorName(err)});
    const program = launched.roots.storage().program;
    for ([_]enum { rearm, settle, certified }{ .rearm, .settle, .certified }) |mode| {
        var capture: CountedCapture = .{};
        const driver = try heldDropDriver(a, program, &capture, mode != .rearm);
        defer driver.destroy() catch |err|
            std.debug.panic("r13.4 destroy: {s}", .{@errorName(err)});
        defer driver.discard() catch |err|
            std.debug.panic("r13.4 discard: {s}", .{@errorName(err)});
        switch (mode) {
            .rearm => {
                const outcome = try driver.publish(a, .none, 256);
                try std.testing.expect(outcome == .published);
                a.free(outcome.published.outcome);
                try std.testing.expect(outcome.published.certified.?.attempt != null);
            },
            .settle => {
                var runs: u32 = 0;
                const site: FailingSite = .{ .err = error.InvalidInput, .runs = &runs };
                const outcome = try driver.call(FailingSite.run, .{site});
                try std.testing.expect(outcome == .refused);
                try std.testing.expect(outcome.refused.settlement.?.missing.dropped != null);
            },
            .certified => {
                const outcome = try driver.publish(a, .none, 0);
                try std.testing.expect(outcome == .published);
                a.free(outcome.published.outcome);
                try std.testing.expect(outcome.published.certified.?.dropped != null);
            },
        }
        try std.testing.expectEqual(2, capture.surrendered);
        try std.testing.expectEqual(1, capture.released);
        try std.testing.expectEqual(mode == .rearm, driver.custodyKey() != null);
    }
}

fn openCapsuleFixture(a: std.mem.Allocator, host: *kosmos.Host, image: []const u8) !struct {
    capsule: []u8,
    attempt: Attempt,
} {
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(13) },
        .revision = 1,
    };
    const driver = try Driver.open(
        a,
        host.package(),
        .of(image),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer driver.destroy() catch |err| std.debug.panic("fix destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("fix discard: {s}", .{@errorName(err)});
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    const bytes = try (try driver.retainCapsule(prov)).value(driver);
    const copied = (try (try driver.copyAttempt(a)).value(driver)) orelse
        return error.MissingAttempt;
    errdefer a.free(copied.record);
    return .{ .capsule = try a.dupe(u8, bytes), .attempt = copied };
}

test "R13.6 R14.5 R15.7 openCapsule rejects ownerless and mismatched attempt records" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("r13.6 detach: {s}", .{@errorName(err)});
    const saved = try openCapsuleFixture(a, host, &image);
    defer a.free(saved.capsule);
    defer a.free(saved.attempt.record);
    const Noop = struct {
        fn claim(
            _: *anyopaque,
            _: kosmos.Capsule.Reference,
            _: kosmos.Capsule.Record,
            _: kosmos.Capsule.Reference,
        ) kosmos.Capsule.ClaimError!void {}
    };
    var ctx: u8 = 0;
    const verifier: kosmos.Capsule.Verifier = .{ .context = &ctx, .claim = Noop.claim };
    var capture: CountedCapture = .{};
    const owned: Execution = .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(13) },
        .revision = 1,
    } };
    try std.testing.expectError(error.InvalidArchive, Driver.openCapsule(
        a,
        host.package(),
        .of(&image),
        null,
        saved.capsule,
        verifier,
        1,
        saved.attempt,
        null,
        .reference,
    ));
    var bad_key = saved.attempt;
    bad_key.key.sequence += 1;
    try std.testing.expectError(error.InvalidArchive, Driver.openCapsule(
        a,
        host.package(),
        .of(&image),
        null,
        saved.capsule,
        verifier,
        1,
        bad_key,
        null,
        owned,
    ));
    var bad_pair = saved.attempt;
    bad_pair.pair.code[0] ^= 1;
    try std.testing.expectError(error.InvalidArchive, Driver.openCapsule(
        a,
        host.package(),
        .of(&image),
        null,
        saved.capsule,
        verifier,
        1,
        bad_pair,
        null,
        owned,
    ));
}

test "R13.5 openCapsule preserves adopt refusal key, bytes, and transient pair" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("r13.5 detach: {s}", .{@errorName(err)});
    const saved = try openCapsuleFixture(a, host, &image);
    defer a.free(saved.capsule);
    defer a.free(saved.attempt.record);
    const Noop = struct {
        fn claim(
            _: *anyopaque,
            _: kosmos.Capsule.Reference,
            _: kosmos.Capsule.Record,
            _: kosmos.Capsule.Reference,
        ) kosmos.Capsule.ClaimError!void {}
    };
    var ctx: u8 = 0;
    const verifier: kosmos.Capsule.Verifier = .{ .context = &ctx, .claim = Noop.claim };
    var capture: CountedCapture = .{};
    const owned: Execution = .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(13) },
        .revision = 1,
    } };
    for ([_]kosmos.Error{ error.Capacity, error.Busy }) |err| {
        kosmos_refusals = .{ .err = err, .site = .adopt, .times = 1 };
        defer kosmos_refusals = .{};
        const reopened = try Driver.openCapsule(
            a,
            host.package(),
            .of(&image),
            null,
            saved.capsule,
            verifier,
            1,
            saved.attempt,
            null,
            owned,
        );
        defer reopened.destroy() catch |e| std.debug.panic("r13.5 destroy: {s}", .{@errorName(e)});
        defer reopened.discard() catch |e| std.debug.panic("r13.5 discard: {s}", .{@errorName(e)});
        const outcome = try reopened.publish(a, .none, 0);
        try std.testing.expect(outcome == .refused);
        if (err == error.Capacity) {
            const dropped = outcome.refused.settlement.?.missing.dropped.?;
            try std.testing.expect(contracts.eql(saved.attempt.key, dropped.key));
            try std.testing.expectEqual(@as(u64, saved.attempt.record.len), dropped.bytes);
        } else {
            try std.testing.expectEqual(null, outcome.refused.settlement);
            try std.testing.expect(contracts.eql(saved.attempt.pair, outcome.refused.pair.?));
        }
    }
}

test "R14.3 and R16.4 arm OOM returns refusal after surrender and failed discharges custody" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("r14.3 detach: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(14) },
        .revision = 1,
    };
    var failing = std.testing.FailingAllocator.init(a, .{});
    const driver = try Driver.open(
        failing.allocator(),
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer driver.destroy() catch |err| std.debug.panic("r14.3 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("r14.3 discard: {s}", .{@errorName(err)});
    failing.fail_index = failing.alloc_index;
    const arm_refused = try driver.publish(a, .none, 256);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(arm_refused == .refused);
    try std.testing.expectEqual(error.OutOfMemory, arm_refused.refused.cause());
    try std.testing.expectEqual(1, capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
    capture.refusal = error.OutOfMemory;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, driver.publish(a, .none, 256));
    failing.fail_index = std.math.maxInt(usize);
    capture.refusal = null;
    try std.testing.expectError(error.InvalidState, driver.drive(a, .{ .reply = "bad" }, 256));
    try std.testing.expectEqual(4, capture.surrendered);
    try std.testing.expectEqual(3, capture.released);
    try std.testing.expectEqual(null, driver.custodyKey());
}

test "R14.4 and R16.6 certified realize updates source and discharges handed key before commit" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("r14.4 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("r14.4 detach: {s}", .{@errorName(err)});
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    const foreign_id = try host.artifactIdentity(foreign);
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(15) },
        .revision = 1,
    };
    const root = try launched.roots.start(
        a,
        @splat(15),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer root.destroy() catch |err| std.debug.panic("r14.4 destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("r14.4 discard: {s}", .{@errorName(err)});
    const first = try root.complete(a, .{ .control = .none, .quantum = 256 });
    defer a.free(first.outcome);
    try std.testing.expect(first.certified.?.attempt != null);
    const initial_source = try root.source();
    const Counter = struct {
        calls: u32 = 0,
        fn publish(ctx: *anyopaque, _: []const u8, _: []const u8) kosmos.Capsule.SwitchDecision {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return .committed;
        }
    };
    var counter: Counter = .{};
    const publisher: Publisher = .{ .context = &counter, .publish = Counter.publish };
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    capture.refusal = error.OutOfMemory;
    try std.testing.expectError(error.OutOfMemory, root.realize(foreign, prov, publisher));
    try std.testing.expectEqual(0, counter.calls);
    try std.testing.expectEqual(initial_source.prepared, (try root.source()).prepared);
    capture.refusal = null;
    try std.testing.expectEqual(.committed, try root.realize(foreign, prov, publisher));
    try std.testing.expectEqual(1, counter.calls);
    try std.testing.expectEqual(2, capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
    try std.testing.expect((try root.source()).prepared != initial_source.prepared);
    try std.testing.expectEqualSlices(
        u8,
        &foreign_id,
        &root.storage().driver.storage().program.storage().runtime,
    );
    const second = try root.complete(a, .{ .control = .resume_yield, .quantum = 256 });
    defer a.free(second.outcome);
    const attempt = second.certified.?.attempt orelse return error.MissingCertification;
    try std.testing.expectEqualSlices(u8, &foreign_id, &attempt.pair.artifact);
}

test "R14.7 runtimeBytes preserves Kosmos refusal reason across runtime release OOM" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    defer driver.destroy() catch |err| std.debug.panic("r14.7 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("r14.7 discard: {s}", .{@errorName(err)});
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const outcome = try driver.runtimeBytes(failing.allocator());
    try std.testing.expect(outcome == .refused);
    try std.testing.expectEqual(error.OutOfMemory, outcome.refused.cause());
    try std.testing.expectEqualStrings("OutOfMemory", outcome.refused.origin.kosmos.reason);
}

test "R16.7 realize uncertain destroys next_program and clears handed key before commit" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("r16.7 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("r16.7 detach: {s}", .{@errorName(err)});
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(16) },
        .revision = 1,
    };
    const root = try launched.roots.start(
        a,
        @splat(16),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer root.destroy() catch |err| std.debug.panic("r16.7 destroy: {s}", .{@errorName(err)});
    errdefer root.end(.discard) catch |err|
        std.debug.panic("r16.7 discard: {s}", .{@errorName(err)});
    const first = try root.complete(a, .{ .control = .none, .quantum = 256 });
    defer a.free(first.outcome);
    const Uncertain = struct {
        fn publish(_: *anyopaque, _: []const u8, _: []const u8) kosmos.Capsule.SwitchDecision {
            return .uncertain;
        }
    };
    var dummy: u8 = 0;
    const publisher: Publisher = .{ .context = &dummy, .publish = Uncertain.publish };
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    try std.testing.expectEqual(.uncertain, try root.realize(foreign, prov, publisher));
    try std.testing.expect(capture.surrendered >= 1);
    try std.testing.expectEqual(null, root.storage().driver.custodyKey());
}

test "R16.8 handed slot custody persists and ending driver hides settling handle" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("r16.8 detach: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const driver = try Driver.open(a, host.package(), .of(&image), .{
        .initial_args = &.{ 1, 42 },
    }, .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(17) },
        .revision = 2,
    } });
    defer driver.destroy() catch |err| std.debug.panic("r16.8 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("r16.8 discard: {s}", .{@errorName(err)});
    const owner = driver.storage();
    const key: AttemptKey = .{ .issuer = 9, .sequence = 77 };
    owner.attempt = .{ .handed = .{ .key = key, .slot = true } };
    try std.testing.expectEqual(key, driver.slotKey().?);
    try std.testing.expect(driver.settling() != null);
    owner.life = .{ .ending = .{ .teardown = .discard, .key = key, .program = true } };
    try std.testing.expectEqual(null, driver.settling());
    owner.attempt = .none;
    owner.life = .live;
}

test "E2-15-F3 E2-13-F2 realize rejects armed capture and failed releases slot key" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("e2-15 detach: {s}", .{@errorName(err)});
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    var capture: CountedCapture = .{};
    const driver = try Driver.open(a, host.package(), .of(&image), .{
        .initial_args = &.{ 1, 42 },
    }, .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(18) },
        .revision = 1,
    } });
    defer driver.destroy() catch |err| std.debug.panic("e2-15 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("e2-15 discard: {s}", .{@errorName(err)});
    const owner = driver.storage();
    const key: AttemptKey = .{ .issuer = 9, .sequence = 88 };
    const pair: Certification.Pair = .{
        .artifact = @splat(1),
        .compiler = @splat(2),
        .code = @splat(3),
    };
    owner.attempt = .{ .armed = .{ .key = key, .pair = pair, .slot = true } };
    const Reject = struct {
        fn publish(
            _: *anyopaque,
            _: kosmos.Capsule.Binding,
            _: []const u8,
            _: []const u8,
        ) kosmos.Capsule.SwitchDecision {
            return .committed;
        }
    };
    var dummy: u8 = 0;
    const publisher: kosmos.Capsule.SwitchOwner = .{ .context = &dummy, .publish = Reject.publish };
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    try std.testing.expectError(
        error.GuestCutUnavailable,
        driver.realize(foreign, prov, publisher),
    );
    try std.testing.expectEqual(key, driver.slotKey().?);
    owner.attempt = .none;
    const record = try a.dupe(u8, "slot");
    const err = driver.failed(.{
        .origin = .{ .kosmos = .{ .err = error.OutOfMemory, .reason = "out of memory" } },
        .pair = pair,
        .settlement = .{ .captured = .{
            .key = key,
            .pair = pair,
            .record = record,
            .slot = true,
        } },
    });
    try std.testing.expectEqual(error.OutOfMemory, err);
    try std.testing.expectEqual(@as(usize, 0), capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
    try std.testing.expectEqual(key, capture.released_key.?);
    try std.testing.expect(owner.program.census().prepared == 1);
}

test "E4 driver openCapsule reference ignores omission and end preserves discard" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("e4.1 close: {s}", .{@errorName(err)});
    const capsule = try parkedCapsule(a, launched.roots);
    defer a.free(capsule);
    var accepting: u8 = 0;
    const verifier: kosmos.Capsule.Verifier = .{ .context = &accepting, .claim = acceptClaim };
    const omitted: Omission = .{
        .pair = .{ .artifact = @splat(1), .compiler = @splat(2), .code = @splat(3) },
        .reason = .evidence_unavailable,
        .dropped = .{ .key = .{ .issuer = 9, .sequence = 1 }, .bytes = 64 },
    };
    const driver = try Driver.openCapsule(
        a,
        launched.roots.host(),
        .of(&image),
        null,
        capsule,
        verifier,
        1,
        null,
        omitted,
        .reference,
    );
    defer driver.destroy() catch |err| std.debug.panic("e4.1 destroy: {s}", .{@errorName(err)});
    try std.testing.expect(!driver.hasActiveAttempt());
    try std.testing.expectEqual(null, driver.omission());
    teardown_faults = .{ .times = 1 };
    defer teardown_faults = .{};
    try std.testing.expectError(error.Busy, driver.discard());
    try std.testing.expectEqual(.discard, driver.storage().life.ending.teardown);
    try driver.retire();
    try std.testing.expectEqual(.discard, teardown_faults.requested_teardown.?);
}

test "E4 driver settled attempt drains through callScoped and arm while advancing" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("e4.2 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("e4.2 detach: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(21) },
        .revision = 1,
    };
    const driver = try Driver.startReference(
        a,
        launched.roots.storage().program,
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer driver.destroy() catch |err| std.debug.panic("e4.2 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("e4.2 discard: {s}", .{@errorName(err)});
    defer kosmos_refusals = .{};
    kosmos_refusals = .{ .err = error.Busy, .site = .take, .times = 1 };
    const refused = try driver.publish(a, .{ .reply = "unexpected" }, 256);
    try std.testing.expect(refused == .refused);
    try std.testing.expectEqual(error.Busy, refused.refused.cause());
    try std.testing.expect(driver.storage().attempt == .armed);
    try std.testing.expect(driver.storage().attempt.armed.settled);
    kosmos_refusals = .{ .err = error.Busy, .site = .take, .times = 1 };
    const blocked = try driver.copyAttempt(a);
    try std.testing.expect(blocked == .refused);
    try std.testing.expectEqual(error.Busy, blocked.refused.cause());
    try std.testing.expect(driver.storage().attempt.armed.settled);
    const cleared = try driver.copyAttempt(a);
    try std.testing.expect(cleared == .ok and cleared.ok == null);
    try std.testing.expect(driver.storage().attempt == .none);
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    try std.testing.expect(driver.advancing());
    const armed = driver.storage().attempt.armed;
    var runs: u32 = 0;
    const semantic: FailingSite = .{ .err = error.InvalidInput, .runs = &runs };
    kosmos_refusals = .{ .err = error.Busy, .site = .take, .times = 2 };
    const advancing = try driver.call(FailingSite.run, .{semantic});
    try std.testing.expectEqual(1, runs);
    try std.testing.expect(advancing == .refused);
    try std.testing.expectEqual(error.Busy, advancing.refused.cause());
    try std.testing.expect(driver.storage().attempt.armed.settled);
    const retry = try driver.arm() orelse return error.MissedSettledAttempt;
    try std.testing.expectEqual(error.Busy, retry.cause());
    try std.testing.expectEqual(2, kosmos_refusals.fired);
    try std.testing.expect(driver.advancing());
    try std.testing.expect(driver.storage().attempt.armed.settled);
    try armDriver(driver);
    const dropped = (driver.omission() orelse return error.NoOmission).dropped orelse
        return error.NoDroppedAttempt;
    try std.testing.expectEqual(armed.key, dropped.key);
    try std.testing.expect(dropped.bytes != 0);
    try std.testing.expect(!driver.attemptOpen());
}

test "E4 driver deferred adopt reports open slot and root realize rejects armed before rebase" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("e4.3 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("e4.3 detach: {s}", .{@errorName(err)});
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    var capture: CountedCapture = .{};
    const root = try launched.roots.start(a, @splat(22), .{ .initial_args = &.{ 1, 42 } }, .{
        .certified = .{
            .certifier = capture.certifier(),
            .subject = .{ .task = @splat(22) },
            .revision = 1,
        },
    });
    defer root.destroy() catch |err| std.debug.panic("e4.3 destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("e4.3 discard: {s}", .{@errorName(err)});
    const key: AttemptKey = .{ .issuer = 9, .sequence = 91 };
    const pair: Certification.Pair = .{
        .artifact = @splat(1),
        .compiler = @splat(2),
        .code = @splat(3),
    };
    const d_owner = root.storage().driver.storage();
    d_owner.deferred = .{
        .resolved = .{ .failure = error.Busy, .reason = "busy" },
        .pair = pair,
        .key = key,
        .bytes = 128,
    };
    d_owner.advance = .{ .advancing = .{ .origin = 1, .baseline = 1 } };
    try std.testing.expect(root.storage().driver.attemptOpen());
    try std.testing.expect(root.storage().driver.hasActiveAttempt());
    try std.testing.expectEqual(key, root.storage().driver.slotKey().?);
    try std.testing.expectEqual(pair, (try root.storage().driver.progressPair()).?);
    const Reject = struct {
        fn publish(_: *anyopaque, _: []const u8, _: []const u8) kosmos.Capsule.SwitchDecision {
            return .committed;
        }
    };
    var dummy: u8 = 0;
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    try std.testing.expectError(error.GuestCutUnavailable, root.realize(foreign, prov, .{
        .context = &dummy,
        .publish = Reject.publish,
    }));
    try std.testing.expectEqual(.program, root.storage().origin);
}

fn beginAfterSelection(driver: *Driver, host: *kosmos.Host) !void {
    const origin = try driver.outerRevision();
    const baseline = @max(1, try driver.checkpointFloor());
    try Certification.detach(host);
    try armDriver(driver);
    try std.testing.expect(driver.storage().attempt == .none);
    try Certification.attach(host, 9);
    const control: data.invocation.Control = .none;
    const quantum: u64 = 256;
    _ = try (try driver.call(Driver.advanceCall, .{ control, quantum })).value(driver);
    driver.storage().advance = .{ .advancing = .{ .origin = origin, .baseline = baseline } };
    driver.storage().segment_origin.?.begun = .{
        .control = recordDigest(data.invocation.Control, control),
        .quantum = quantum,
    };
}

test "an unplanned pair survives suspension and refusal after a base publication" {
    const a = std.testing.allocator;
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| std.debug.panic("detach {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const execution: Execution = .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(3) },
        .revision = 1,
    } };
    const image = try yieldingImage();
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        execution,
    );
    defer driver.destroy() catch |err| std.debug.panic("destroy {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("discard {s}", .{@errorName(err)});
    try beginAfterSelection(driver, host);
    try std.testing.expect(!try (try driver.pumpCut(1)).value(driver));
    const pair = (try driver.description()).pair orelse return error.MissingPair;
    try std.testing.expectEqual(pair, try driver.progressPair());
    const saved = try (try driver.retainOperation(a, .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    })).value(driver);
    defer saved.deinit(a);
    const missing = saved.omission() orelse return error.MissingOmission;
    try std.testing.expectEqual(pair, missing.pair);
    try std.testing.expectEqual(.evidence_unavailable, missing.reason);
    try std.testing.expectEqual(null, missing.dropped);
    try Certification.detach(host);
    var context: u8 = 0;
    const resumed = try Driver.openCapsule(
        a,
        host.package(),
        .of(&image),
        null,
        saved.capsule,
        .{ .context = &context, .claim = acceptClaim },
        saved.origin,
        null,
        missing,
        execution,
    );
    defer resumed.destroy() catch |err| std.debug.panic("destroy {s}", .{@errorName(err)});
    defer resumed.discard() catch |err| std.debug.panic("discard {s}", .{@errorName(err)});
    try Certification.attach(host, 9);
    try std.testing.expect(!try resumed.rewritten());
    for (0..cut_pumps_max) |_| {
        if (try (try resumed.pumpCut(root_base_quantum)).value(resumed)) break;
    } else return error.UnfinishedTurn;
    const result = try resumed.drive(a, .none, 0);
    defer a.free(result.outcome);
    try std.testing.expectEqual(pair, result.certified.?.pair);
    defer kosmos_refusals = .{};
    kosmos_refusals = .{ .err = error.Limit, .site = .runtime, .times = 1 };
    const refusal = (try resumed.runtimeBytes(a)).refused;
    try std.testing.expectEqual(error.Limit, refusal.cause());
    try std.testing.expectEqual(pair, refusal.pair);
    try std.testing.expectEqual(missing, resumed.rejected(result.certified).?.missing);
}

test "a reference started before attachment never retains a plan as executed evidence" {
    for ([_]BaseSelection{ .selected, .skipped, .omitted }) |selection| {
        try baseCapture(selection, .retain);
    }
}

test "publishing the base reference never hands a planned pair to the certifier" {
    for ([_]BaseSelection{ .selected, .skipped, .omitted }) |selection| {
        try baseCapture(selection, .publish);
    }
}

test "refusing the base reference never settles a planned pair" {
    for ([_]BaseSelection{ .selected, .skipped, .omitted }) |selection| {
        try baseCapture(selection, .refuse);
    }
}

test "refusals before the first gate cannot settle a forecast for base execution" {
    try baseCapture(.selected, .drop);
    try baseCapture(.selected, .empty);
}

const BaseSelection = enum {
    selected,
    skipped,
    omitted,

    fn omit(_: *anyopaque, _: Subject, _: Certification.Pair, _: Source) anyerror!CaptureSelection {
        return .{ .omitted = .no_program_slot };
    }
};
const BaseAction = enum { retain, publish, refuse, drop, empty };

fn baseCapture(selection: BaseSelection, action: BaseAction) !void {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err|
        std.debug.panic("base close: {s}", .{@errorName(err)});
    const program = launched.roots.storage().program;
    const host = program.storage().host;
    var capture: CountedCapture = .{};
    var certifier = capture.certifier();
    switch (selection) {
        .selected => {},
        .skipped => certifier.select = SkippedCapture.select,
        .omitted => certifier.select = BaseSelection.omit,
    }
    const owned: Owned = .{
        .certifier = certifier,
        .subject = .{ .task = @splat(3) },
        .revision = 1,
    };
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    const driver = try Driver.startReference(a, program, instance, .{ .certified = owned });
    defer driver.destroy() catch |err|
        std.debug.panic("base destroy: {s}", .{@errorName(err)});
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("base detach: {s}", .{@errorName(err)});
    defer driver.discard() catch |err|
        std.debug.panic("base discard: {s}", .{@errorName(err)});
    try std.testing.expect(try driver.pairOf() != null);
    if (action == .refuse or action == .drop or action == .empty) {
        defer kosmos_refusals = .{};
        if (action == .drop) kosmos_refusals = .{ .err = error.Capacity, .times = 2 };
        if (action == .empty) kosmos_refusals = .{ .err = error.InvalidInput, .times = 1 };
        const outcome = try driver.publish(a, .{ .reply = "unexpected" }, 256);
        try std.testing.expect(outcome == .refused);
        try std.testing.expect(outcome.refused.settles());
        defer if (outcome.refused.settlement) |held| {
            if (held == .captured) a.free(held.captured.record);
        };
        try std.testing.expectEqual(0, kosmos_refusals.times);
        try std.testing.expectEqual(null, outcome.refused.settlement);
        try std.testing.expectEqual(null, outcome.refused.pair);
    } else if (action == .publish) {
        const published = try driver.drive(a, .none, 256);
        defer a.free(published.outcome);
        try std.testing.expectEqual(null, published.certified);
    } else {
        _ = try (try driver.beginAdvance(.none, 256)).value(driver);
        try std.testing.expect(!try driver.rewritten());
        const saved = try (try driver.retainOperation(a, .{
            .execution = @splat(1),
            .custody = @splat(2),
            .publication = null,
        })).value(driver);
        defer saved.deinit(a);
        if (saved.attempt()) |copy| {
            try std.testing.expect(matchAttemptRecord(copy.record, copy.key, copy.pair));
        }
        try std.testing.expectEqual(null, saved.evidence);
        return;
    }
    const keys: u32 = @intFromBool(selection == .selected);
    try std.testing.expectEqual(keys, capture.surrendered);
    try std.testing.expectEqual(keys, capture.released);
}

test "E4 F5 Driver.realize committed resets published advance state" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f5 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    const driver = try Driver.open(
        a,
        launched.roots.host(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    defer driver.destroy() catch |err| std.debug.panic("f5 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f5 discard: {s}", .{@errorName(err)});
    const first = try driver.drive(a, .none, 256);
    defer a.free(first.outcome);
    try std.testing.expect(driver.storage().advance == .published);
    const Commit = struct {
        fn publish(
            _: *anyopaque,
            _: kosmos.Capsule.Binding,
            _: []const u8,
            _: []const u8,
        ) kosmos.Capsule.SwitchDecision {
            return .committed;
        }
    };
    var dummy: u8 = 0;
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    try std.testing.expectEqual(.committed, try driver.realize(foreign, prov, .{
        .context = &dummy,
        .publish = Commit.publish,
    }));
    try std.testing.expect(driver.storage().advance == .ready);
}

test "E4 F6 Root.swap preserves null origin_checkpoint and reference carryDropped skips rebase" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    for ([_]Realization{ .core, .direct, .lockstep }) |mode| {
        const launched = try launch(a, .of(&image), mode);
        defer launched.close() catch |err| std.debug.panic("f6 close: {s}", .{@errorName(err)});
        const root = try launched.roots.start(
            a,
            @splat(21),
            .{ .initial_args = &.{ 1, 42 } },
            .reference,
        );
        defer root.destroy() catch |err| std.debug.panic("f6 destroy: {s}", .{@errorName(err)});
        defer root.end(.discard) catch |err|
            std.debug.panic("f6 discard: {s}", .{@errorName(err)});
        const prov: kosmos.Capsule.Provenance = .{
            .execution = @splat(1),
            .custody = @splat(2),
            .publication = null,
        };
        const capsule = try root.parkCapsule(a, prov);
        defer a.free(capsule);
        try std.testing.expectEqual(null, root.storage().driver.storage().origin_checkpoint);
        const turn = try root.complete(a, .{ .control = .none, .quantum = 256 });
        defer a.free(turn.outcome);
        try std.testing.expectEqual(null, turn.origin_checkpoint);
    }
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| std.debug.panic("f6b close: {s}", .{@errorName(err)});
    const root = try launched.roots.start(
        a,
        @splat(22),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    defer root.destroy() catch |err| std.debug.panic("f6b destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("f6b discard: {s}", .{@errorName(err)});
    try root.carryDropped(.{
        .pair = .{ .artifact = @splat(1), .compiler = @splat(2), .code = @splat(3) },
        .reason = .evidence_unavailable,
        .dropped = .{ .key = .{ .issuer = 9, .sequence = 7 }, .bytes = 32 },
    });
    try std.testing.expect(!root.storage().core_episode);
    try std.testing.expectEqual(.direct, try root.storage().driver.realization());
}

test "E4 F7 realize rejects started dropped attempt" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f7 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(23) },
        .revision = 1,
    };
    const root = try launched.roots.start(
        a,
        @splat(23),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer root.destroy() catch |err| std.debug.panic("f7 destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("f7 discard: {s}", .{@errorName(err)});
    const pair: Certification.Pair = .{
        .artifact = @splat(1),
        .compiler = @splat(2),
        .code = @splat(3),
    };
    const key: AttemptKey = .{ .issuer = 9, .sequence = 91 };
    root.storage().driver.storage().attempt = .{ .dropped = .{
        .pair = pair,
        .key = key,
        .started = true,
        .bytes = 64,
        .held = false,
    } };
    const Reject = struct {
        fn publish(_: *anyopaque, _: []const u8, _: []const u8) kosmos.Capsule.SwitchDecision {
            return .committed;
        }
        fn driverPublish(
            _: *anyopaque,
            _: kosmos.Capsule.Binding,
            _: []const u8,
            _: []const u8,
        ) kosmos.Capsule.SwitchDecision {
            return .committed;
        }
    };
    var dummy: u8 = 0;
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    try std.testing.expectError(error.GuestCutUnavailable, root.realize(foreign, prov, .{
        .context = &dummy,
        .publish = Reject.publish,
    }));
    try std.testing.expectError(
        error.GuestCutUnavailable,
        root.storage().driver.realize(foreign, prov, .{
            .context = &dummy,
            .publish = Reject.driverPublish,
        }),
    );
}

test "E4 F8 needsReopen and core settle rehome confined continuation" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f8 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f8 detach: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(24) },
        .revision = 1,
    };
    const capsule = try parkedCapsule(a, launched.roots);
    defer a.free(capsule);
    var accepting: u8 = 0;
    const root = try launched.roots.restore(
        a,
        @splat(24),
        .of(&image),
        null,
        capsule,
        .{ .context = &accepting, .claim = acceptClaim },
        .{ .origin = 1, .control = .none, .quantum = 256, .cut_ready = true },
        .{ .certified = owned },
    );
    defer root.destroy() catch |err| std.debug.panic("f8 destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("f8 discard: {s}", .{@errorName(err)});
    try std.testing.expect(root.storage().driver.storage().continuation_only);
    try std.testing.expect(!root.needsReopen());
    for (0..cut_pumps_max) |_| {
        if (try root.step(a)) |first| {
            defer a.free(first.outcome);
            break;
        }
    } else return error.UnfinishedTurn;
    try std.testing.expect(root.needsReopen());
    const second = try root.complete(a, .{ .control = .resume_yield, .quantum = 256 });
    defer a.free(second.outcome);
    try std.testing.expect(!root.storage().driver.storage().continuation_only);
    try std.testing.expect(second.certified != null and second.certified.?.attempt != null);
}

test "E4 F9 retire in advancing without receipt preserves live driver" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f9 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f9 detach: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const driver = try Driver.open(
        a,
        launched.roots.host(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = .{
            .certifier = capture.certifier(),
            .subject = .{ .task = @splat(25) },
            .revision = 1,
        } },
    );
    defer driver.destroy() catch |err| std.debug.panic("f9 destroy: {s}", .{@errorName(err)});
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    const key = driver.custodyKey() orelse return error.MissingKey;
    try std.testing.expectError(error.GuestCutUnavailable, driver.retire());
    try std.testing.expect(driver.live());
    try std.testing.expectEqual(key, driver.custodyKey().?);
    try std.testing.expectEqual(@as(usize, 0), capture.surrendered);
    try driver.discard();
    try std.testing.expectEqual(@as(usize, 1), capture.surrendered);
}

test "E4 F10 clearSettled ignores base record and rejects invalid record" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f10 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(26) },
        .revision = 1,
    };
    const driver = try Driver.startReference(
        a,
        launched.roots.storage().program,
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer driver.destroy() catch |err| std.debug.panic("f10 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f10 discard: {s}", .{@errorName(err)});
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f10 detach: {s}", .{@errorName(err)});
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    try std.testing.expect(!try (try driver.pumpCut(1)).value(driver));
    try std.testing.expect(driver.storage().attempt == .armed);
    var armed = driver.storage().attempt.armed;
    armed.settled = true;
    driver.storage().attempt = .{ .armed = armed };
    try std.testing.expectEqual(null, try driver.clearSettled(armed));
    try std.testing.expect(driver.storage().attempt == .none);
    try std.testing.expectEqual(@as(usize, 1), capture.surrendered);
}

test "E4 F11 premature publish keeps turnRevision exact after pump" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f11 close: {s}", .{@errorName(err)});
    const driver = try Driver.open(
        a,
        launched.roots.host(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    defer driver.destroy() catch |err| std.debug.panic("f11 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f11 discard: {s}", .{@errorName(err)});
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    const premature = try driver.publish(a, .none, 0);
    try std.testing.expect(premature == .refused);
    try std.testing.expectEqual(error.GuestCutUnavailable, premature.refused.cause());
    try std.testing.expectEqual(null, driver.storage().advance.advancing.before_publish);
    _ = try (try driver.pumpCut(1)).value(driver);
    try std.testing.expectEqual(null, driver.storage().advance.advancing.before_publish);
    const rev = try driver.outerRevision();
    const expected = rev - (driver.storage().advance.advancing.origin - 1);
    try std.testing.expectEqual(expected, try driver.turnRevision());
}

test "E5 C11 endOrReap preserves live advancing driver on GuestCutUnavailable" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("c11 close: {s}", .{@errorName(err)});
    const driver = try Driver.open(
        a,
        launched.roots.host(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    defer driver.destroy() catch |err| std.debug.panic("c11 destroy: {s}", .{@errorName(err)});
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    var reaper: Reaper = .{};
    try std.testing.expectError(error.GuestCutUnavailable, endOrReap(driver, .retire, &reaper));
    try std.testing.expect(driver.live());
    try std.testing.expect(reaper.empty());
    try driver.discard();
}

fn selectedCapsule(
    a: std.mem.Allocator,
    host: *kosmos.Host,
    image: []const u8,
    runtime: kosmos.RuntimeArtifact,
) ![]u8 {
    const driver = try Driver.openSelected(
        a,
        host.package(),
        .of(image),
        .{ .initial_args = &.{ 1, 42 } },
        runtime,
        .reference,
    );
    defer driver.destroy() catch |err| std.debug.panic("sel destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("sel discard: {s}", .{@errorName(err)});
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    const bytes = try (try driver.retainCapsule(.{
        .execution = @splat(27),
        .custody = @splat(27),
        .publication = null,
    })).value(driver);
    return a.dupe(u8, bytes);
}

test "E5 C12 selected restored root rehomes out of base confinement on turn 2" {
    try expectRestoredTurn(null);
}

test "a switch after a confined turn preserves reopening on the selected and packaged runtime" {
    for (std.enums.values(Origin)) |target| try expectRestoredTurn(target);
}

fn expectRestoredTurn(target: ?Origin) !void {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("c12 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("c12 detach: {s}", .{@errorName(err)});
    const saved = try selectedCapsule(a, host, &image, foreign);
    defer a.free(saved);
    var ctx: u8 = 0;
    const verifier: kosmos.Capsule.Verifier = .{ .context = &ctx, .claim = acceptClaim };
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(27) },
        .revision = 1,
    };
    const root = try launched.roots.restore(
        a,
        @splat(27),
        .of(&image),
        foreign,
        saved,
        verifier,
        .{ .origin = 1, .control = .none, .quantum = 256, .cut_ready = true },
        .{ .certified = owned },
    );
    defer root.destroy() catch |err| std.debug.panic("c12 destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("c12 discard: {s}", .{@errorName(err)});
    try std.testing.expectEqual(.selected, root.storage().origin);
    try std.testing.expect(root.storage().driver.storage().continuation_only);
    for (0..cut_pumps_max) |_| {
        if (try root.step(a)) |first| {
            defer a.free(first.outcome);
            break;
        }
    } else return error.UnfinishedTurn;
    try std.testing.expect(root.needsReopen());
    if (target) |origin| {
        const runtime = switch (origin) {
            .selected => foreign,
            .program => try launched.roots.retainRuntime(),
        };
        defer if (origin == .program) releaseForTest(host, runtime);
        var recorded: Recorded = .{};
        const decision = try root.realize(runtime, .{
            .execution = @splat(27),
            .custody = @splat(27),
            .publication = null,
        }, recorded.publisher());
        try std.testing.expectEqual(.committed, decision);
        try std.testing.expectEqual(origin, root.storage().origin);
        try std.testing.expect(!try root.storage().driver.rewritten());
    }
    const reopen = root.needsReopen();
    const second = try root.complete(a, .{ .control = .resume_yield, .quantum = 256 });
    defer a.free(second.outcome);
    try std.testing.expect(try root.storage().driver.rewritten());
    try std.testing.expect(reopen);
    try std.testing.expect(!root.storage().driver.storage().continuation_only);
    try std.testing.expect(second.certified != null and second.certified.?.attempt != null);
    const executed = (try root.storage().driver.description()).pair orelse return error.NoPair;
    try std.testing.expectEqual(executed, second.certified.?.attempt.?.pair);
}

test "E5 C13 retainOperation and retainTurn return Outcome.refused on executing_pair Busy" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("c13 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(28) },
        .revision = 1,
    };
    const root = try launched.roots.start(
        a,
        @splat(28),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer root.destroy() catch |err| std.debug.panic("c13 destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("c13 discard: {s}", .{@errorName(err)});
    try root.begin(.{ .control = .none, .quantum = 256 });
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(28),
        .custody = @splat(28),
        .publication = null,
    };
    _ = try (try root.storage().driver.beginAdvance(.none, 256)).value(root.storage().driver);
    root.storage().turn.?.phase = .advancing;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("c13 detach: {s}", .{@errorName(err)});
    kosmos_refusals = .{ .err = error.Busy, .site = .executing_pair, .times = 1 };
    defer kosmos_refusals = .{};
    const op = try root.storage().driver.retainOperation(a, prov);
    try std.testing.expect(op == .refused);
    try std.testing.expectEqual(error.Busy, op.refused.cause());
    kosmos_refusals = .{ .err = error.Busy, .site = .executing_pair, .times = 1 };
    const turned = try root.retainTurn(a, prov);
    try std.testing.expect(turned == .refused);
    try std.testing.expectEqual(error.Busy, turned.refused.cause());
}

test "E5 C14 openCapsule recovers on retry after transient adopt Busy" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("c14 detach: {s}", .{@errorName(err)});
    const saved = try openCapsuleFixture(a, host, &image);
    defer a.free(saved.capsule);
    defer a.free(saved.attempt.record);
    const Noop = struct {
        fn claim(
            _: *anyopaque,
            _: kosmos.Capsule.Reference,
            _: kosmos.Capsule.Record,
            _: kosmos.Capsule.Reference,
        ) kosmos.Capsule.ClaimError!void {}
    };
    var ctx: u8 = 0;
    const verifier: kosmos.Capsule.Verifier = .{ .context = &ctx, .claim = Noop.claim };
    var capture: CountedCapture = .{};
    const owned: Execution = .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(29) },
        .revision = 1,
    } };
    kosmos_refusals = .{ .err = error.Busy, .site = .adopt, .times = 1 };
    defer kosmos_refusals = .{};
    const reopened = try Driver.openCapsule(
        a,
        host.package(),
        .of(&image),
        null,
        saved.capsule,
        verifier,
        1,
        saved.attempt,
        null,
        owned,
    );
    defer reopened.destroy() catch |e| std.debug.panic("c14 destroy: {s}", .{@errorName(e)});
    defer reopened.discard() catch |e| std.debug.panic("c14 discard: {s}", .{@errorName(e)});
    const first = try reopened.pumpCut(root_base_quantum);
    try std.testing.expect(first == .refused);
    try std.testing.expectEqual(error.Busy, first.refused.cause());
    for (0..cut_pumps_max) |_| {
        if (try (try reopened.pumpCut(root_base_quantum)).value(reopened)) break;
    } else return error.UnfinishedTurn;
    const second = try reopened.publish(a, .none, 0);
    try std.testing.expect(second == .published);
    defer a.free(second.published.outcome);
    const cert = second.published.certified orelse return error.MissingCertification;
    try std.testing.expect(contracts.eql(saved.attempt.key, cert.attempt.?.key));
}

test "E5 C15 Root.observeHome counts one undeclared fallback once across retries" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .direct);
    defer launched.close() catch |err| std.debug.panic("c15 close: {s}", .{@errorName(err)});
    launched.witness.require(false);
    const root = try launched.roots.start(
        a,
        @splat(30),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    defer root.destroy() catch |err| std.debug.panic("c15 destroy: {s}", .{@errorName(err)});
    defer if (root.live()) root.end(.discard) catch |err|
        std.debug.panic("c15 discard: {s}", .{@errorName(err)});
    try launched.witness.convertUndeclared(root);
    try root.begin(.{ .control = .none, .quantum = 256 });
    kosmos_refusals = .{ .err = error.Busy, .site = .snapshot, .times = 1 };
    defer kosmos_refusals = .{};
    const first = try root.stepped(a);
    try std.testing.expect(first != null and first.? == .refused);
    try std.testing.expectEqual(@as(u64, 1), launched.witness.fallbacks());
    const second = try root.step(a);
    try std.testing.expect(second != null);
    a.free(second.?.outcome);
    try std.testing.expectEqual(@as(u64, 1), launched.witness.fallbacks());
    try root.retire();
    try std.testing.expectEqual(@as(u64, 1), launched.witness.fallbacks());
}

fn reapedSelectedRoot(
    a: std.mem.Allocator,
    launched: Launched,
    image: []const u8,
    foreign: kosmos.RuntimeArtifact,
    capture: *CountedCapture,
) !*Root {
    const host = launched.roots.storage().host;
    const saved = try selectedCapsule(a, host, image, foreign);
    defer a.free(saved);
    const Noop = struct {
        fn claim(
            _: *anyopaque,
            _: kosmos.Capsule.Reference,
            _: kosmos.Capsule.Record,
            _: kosmos.Capsule.Reference,
        ) kosmos.Capsule.ClaimError!void {}
    };
    var ctx: u8 = 0;
    const verifier: kosmos.Capsule.Verifier = .{ .context = &ctx, .claim = Noop.claim };
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(31) },
        .revision = 1,
    };
    const root = try launched.roots.restore(
        a,
        @splat(31),
        .of(image),
        foreign,
        saved,
        verifier,
        .{ .origin = 1, .control = .none, .quantum = 256, .cut_ready = true },
        .{ .certified = owned },
    );
    errdefer root.destroy() catch |err| std.debug.panic("f1 err destroy: {s}", .{@errorName(err)});
    errdefer root.end(.discard) catch |err| std.debug.panic("f1 err end: {s}", .{@errorName(err)});
    for (0..cut_pumps_max) |_| {
        if (try root.step(a)) |first| {
            defer a.free(first.outcome);
            break;
        }
    } else return error.UnfinishedTurn;
    teardown_faults = .{ .err = error.Busy, .effect = .teardown, .times = 1 };
    defer teardown_faults = .{};
    try std.testing.expectError(
        error.Busy,
        root.complete(a, .{ .control = .resume_yield, .quantum = 256 }),
    );
    return root;
}

test "E6 F1a selected rehome swap reaped sibling survives root destroy before reaper drain" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f1a close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f1a detach: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const root = try reapedSelectedRoot(a, launched, &image, foreign, &capture);
    try root.end(.discard);
    try root.destroy();
    try launched.roots.reaper().drain();
}

test "E6 F1b selected rehome swap reaped sibling releases handles after root realize" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f1b close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    const packaged = try launched.roots.retainRuntime();
    defer releaseForTest(host, packaged);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f1b detach: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const root = try reapedSelectedRoot(a, launched, &image, foreign, &capture);
    defer root.destroy() catch |err| std.debug.panic("f1b destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("f1b end: {s}", .{@errorName(err)});
    const NoPub = struct {
        fn publish(_: *anyopaque, _: []const u8, _: []const u8) kosmos.Capsule.SwitchDecision {
            return .committed;
        }
    };
    var ctx: u8 = 0;
    const decision = try root.realize(packaged, .{
        .execution = @splat(31),
        .custody = @splat(31),
        .publication = null,
    }, .{ .context = &ctx, .publish = NoPub.publish });
    try std.testing.expectEqual(.committed, decision);
    try launched.roots.reaper().drain();
}

test "E6 F2 Driver.settle clears dropped attempt on base settling refusal" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f2 detach: {s}", .{@errorName(err)});
    const saved = try openCapsuleFixture(a, host, &image);
    defer a.free(saved.capsule);
    defer a.free(saved.attempt.record);
    const Noop = struct {
        fn claim(
            _: *anyopaque,
            _: kosmos.Capsule.Reference,
            _: kosmos.Capsule.Record,
            _: kosmos.Capsule.Reference,
        ) kosmos.Capsule.ClaimError!void {}
    };
    var ctx: u8 = 0;
    const verifier: kosmos.Capsule.Verifier = .{ .context = &ctx, .claim = Noop.claim };
    var capture: CountedCapture = .{};
    const owned: Execution = .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(32) },
        .revision = 1,
    } };
    const drop: Omission = .{
        .pair = saved.attempt.pair,
        .reason = .unpaired_drop,
        .dropped = .{ .key = saved.attempt.key, .bytes = 1 },
    };
    const driver = try Driver.openCapsule(
        a,
        host.package(),
        .of(&image),
        null,
        saved.capsule,
        verifier,
        1,
        null,
        drop,
        owned,
    );
    defer driver.destroy() catch |err| std.debug.panic("f2 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f2 discard: {s}", .{@errorName(err)});
    try std.testing.expect(driver.hasActiveAttempt());
    kosmos_refusals = .{ .err = error.Capacity, .site = .pump, .times = 1 };
    defer kosmos_refusals = .{};
    const out = try driver.pumpCut(root_base_quantum);
    try std.testing.expect(out == .refused);
    try std.testing.expect(!driver.hasActiveAttempt());
    try std.testing.expectEqual(null, driver.omission());
}

test "E6 F3 Driver.lose downgrades already-ending teardown to discard" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    teardown_faults = .{ .err = error.Busy, .effect = .teardown, .times = 1 };
    defer teardown_faults = .{};
    try std.testing.expectError(error.Busy, driver.retire());
    try std.testing.expect(driver.ending());
    teardown_faults = .{};
    try driver.lose();
    try driver.destroy();
    try std.testing.expectEqual(.discard, teardown_faults.requested_teardown.?);
}

test "E7 F1 Program.close and Roots.close reject ended drivers awaiting destroy" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const program = try Program.open(a, host.package(), .of(&image), .core);
    const driver = try Driver.start(a, program, .{ .initial_args = &.{ 1, 42 } }, .reference);
    try driver.discard();
    try std.testing.expectError(error.UnfinishedSession, program.close());
    try driver.destroy();
    try program.close();
    const launched = try launch(a, .of(&image), .core);
    const root = try launched.roots.start(
        a,
        @splat(0x71),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    try root.end(.discard);
    try std.testing.expectError(error.UnfinishedSession, launched.close());
    try root.destroy();
    try launched.close();
}

test "E9 F1 Root.complete preserves requested turn on refusal for retainTurn and step" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("e9f1 close: {s}", .{@errorName(err)});
    const root = try launched.roots.start(
        a,
        @splat(0x81),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    defer root.destroy() catch |err| std.debug.panic("e9f1 destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("e9f1 end: {s}", .{@errorName(err)});
    kosmos_refusals = .{ .err = error.Busy, .site = .publish, .times = 1 };
    defer kosmos_refusals = .{};
    try std.testing.expectError(
        error.Busy,
        root.complete(a, .{ .control = .none, .quantum = 256 }),
    );
    try std.testing.expect(root.live());
    try std.testing.expectError(
        error.InvalidState,
        root.begin(.{ .control = .none, .quantum = 1 }),
    );
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(0x81),
        .custody = @splat(0x82),
        .publication = null,
    };
    const retained = try (try root.retainTurn(a, prov)).value(root);
    defer retained.deinit(a);
    try std.testing.expectEqual(256, retained.quantum);
    const stepped = (try root.step(a)) orelse return error.UnfinishedTurn;
    a.free(stepped.outcome);
    const next = try root.complete(a, .{ .control = .resume_yield, .quantum = 256 });
    a.free(next.outcome);
}

test "E8 F14b Outcome.value settles certified settling refusal cleanly" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f14b detach: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(0x82) },
        .revision = 1,
    };
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer driver.destroy() catch |err| std.debug.panic("f14b destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f14b discard: {s}", .{@errorName(err)});
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    kosmos_refusals = .{ .err = error.InvalidInput, .site = .pump, .times = 1 };
    defer kosmos_refusals = .{};
    try std.testing.expectError(
        error.InvalidInput,
        (try driver.pumpCut(root_base_quantum)).value(driver),
    );
    try std.testing.expectEqual(@as(u32, 1), capture.surrendered);
}

test "E9 F2 Driver.failed retains key custody on surrender failure after discard" {
    try settleAfterDiscard(false);
    try settleAfterDiscard(true);
}

fn settleAfterDiscard(interrupted: bool) !void {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("e9f2 detach: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const owned: Owned = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(0x83) },
        .revision = 1,
    };
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = owned },
    );
    defer driver.destroy() catch |err| std.debug.panic("e9f2 destroy: {s}", .{@errorName(err)});
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    kosmos_refusals = .{ .err = error.InvalidInput, .site = .pump, .times = 1 };
    defer kosmos_refusals = .{};
    const refused = (try driver.pumpCut(root_base_quantum)).refused;
    const key = refused.settlement.?.captured.key;
    defer teardown_faults = .{};
    if (interrupted) {
        teardown_faults = .{ .times = 1 };
        try std.testing.expectError(error.Busy, driver.discard());
    } else try driver.discard();
    capture.refusal = error.OutOfMemory;
    try std.testing.expectEqual(error.OutOfMemory, driver.failed(refused));
    try std.testing.expectEqual(key, driver.custodyKey().?);
    try std.testing.expectEqual(0, capture.released);
    capture.refusal = null;
    try driver.discard();
    try std.testing.expectEqual(null, driver.custodyKey());
    try std.testing.expectEqual(@as(u32, 2), capture.surrendered);
    try std.testing.expectEqual(1, capture.released);
    try std.testing.expectEqual(key, capture.released_key.?);
}

test "E9 F3 Driver.retainOperation rejects ready and published_advance without mutation" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    defer driver.destroy() catch |err| std.debug.panic("e9f3 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("e9f3 discard: {s}", .{@errorName(err)});
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(0x84),
        .custody = @splat(0x85),
        .publication = null,
    };
    try std.testing.expectError(error.InvalidState, driver.retainOperation(a, prov));
    try std.testing.expectEqual(null, driver.storage().capsule);
    _ = try (try driver.beginAdvance(.none, 256)).value(driver);
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    const published = try driver.drive(a, .none, 0);
    a.free(published.outcome);
    try std.testing.expectError(error.InvalidState, driver.retainOperation(a, prov));
    try std.testing.expectEqual(null, driver.storage().capsule);
}

test "a duplicate begin preserves the original capture through publication" {
    try expectUninterruptedTurn(.begin);
}

test "a runtime switch cannot replace a pending turn or its omission before publication" {
    try expectUninterruptedTurn(.realize);
}

test "a handed turn rejects a second control and allowance at publication" {
    try expectUninterruptedTurn(.{ .publish = .{ .control = .resume_yield, .quantum = 256 } });
}

test "a handed turn rejects extra work alone and control alone" {
    try expectUninterruptedTurn(.{ .publish = .{ .control = .none, .quantum = 1 } });
    try expectUninterruptedTurn(.{ .publish = .{ .control = .resume_yield, .quantum = 0 } });
}

const Overlap = union(enum) { begin, realize, publish: Request };

fn expectUninterruptedTurn(action: Overlap) !void {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err| std.debug.panic("detach {s}", .{@errorName(err)});
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    var capture: CountedCapture = .{};
    var certifier = capture.certifier();
    if (action == .realize) certifier.select = BaseSelection.omit;
    const driver = try Driver.open(a, host.package(), .of(&image), .{
        .initial_args = &.{ 1, 42 },
    }, .{ .certified = .{
        .certifier = certifier,
        .subject = .{ .task = @splat(32) },
        .revision = 1,
    } });
    defer driver.destroy() catch |err| std.debug.panic("destroy {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("discard {s}", .{@errorName(err)});
    var recorded: Recorded = .{};
    var relay: Relay = .{ .publisher = recorded.publisher() };
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(32),
        .custody = @splat(32),
        .publication = null,
    };
    try (try driver.beginAdvance(.none, 256)).value(driver);
    const key = driver.custodyKey();
    const missing = driver.omission();
    for ([_]bool{ false, true }) |at_cut| {
        if (at_cut) for (0..cut_pumps_max) |_| {
            if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
        } else return error.UnfinishedTurn;
        const revision = try driver.outerRevision();
        switch (action) {
            .begin => if (driver.beginAdvance(.none, 1)) |overlap| {
                try overlap.value(driver);
                return error.OverlappingAdvance;
            } else |err| try std.testing.expectEqual(error.InvalidState, err),
            .realize => try std.testing.expectError(
                error.GuestCutUnavailable,
                driver.realize(foreign, prov, relay.owner()),
            ),
            .publish => |extra| if (at_cut) try rejectSecondPublication(driver, a, extra),
        }
        try std.testing.expect(driver.advancing());
        try std.testing.expectEqual(revision, try driver.outerRevision());
        try std.testing.expectEqual(key, driver.custodyKey());
        try std.testing.expectEqual(missing, driver.omission());
    }
    try std.testing.expectEqual(0, recorded.decisions);
    try std.testing.expectEqual(0, capture.surrendered);
    const result = try driver.drive(a, .none, 0);
    defer a.free(result.outcome);
    const proof = result.certified orelse return error.MissingCertification;
    switch (action) {
        .begin, .publish => {
            const armed = key orelse return error.CaptureNotArmed;
            const held = proof.attempt orelse return error.MissingCertification;
            try std.testing.expectEqual(armed, held.key);
        },
        .realize => {
            try std.testing.expectEqual(null, proof.attempt);
            try std.testing.expectEqual(.no_program_slot, proof.missing);
        },
    }
    if (action == .publish) try expectNextTurn(driver, result);
}

fn rejectSecondPublication(driver: *Driver, a: std.mem.Allocator, extra: Request) !void {
    if (driver.publish(a, extra.control, extra.quantum)) |result| {
        if (result == .published) a.free(result.published.outcome);
        return error.OverlappingPublication;
    } else |err| try std.testing.expectEqual(error.InvalidState, err);
}

fn expectNextTurn(driver: *Driver, result: Driver.Publication) !void {
    const a = std.testing.allocator;
    var yielded = try data.invocation.decode(data.invocation.Outcome, a, result.outcome);
    defer yielded.deinit();
    try std.testing.expect(yielded.value == .yielded);
    const next = try driver.drive(a, .resume_yield, 256);
    defer a.free(next.outcome);
    var end = try data.invocation.decode(data.invocation.Outcome, a, next.outcome);
    defer end.deinit();
    try std.testing.expect(end.value == .completed);
    try std.testing.expectEqualSlices(u8, &.{ 1, 42 }, end.value.completed);
}

test "E8 F14c endOrReap and Reaper.push guard duplicate teardown on ending driver" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    var reaper: Reaper = .{};
    teardown_faults = .{ .err = error.Busy, .effect = .teardown, .times = 1 };
    defer teardown_faults = .{};
    try std.testing.expectError(error.Busy, endOrReap(driver, .retire, &reaper));
    try std.testing.expect(reaper.holds(driver));
    reaper.push(driver);
    try endOrReap(driver, .discard, &reaper);
    try std.testing.expect(reaper.holds(driver));
    teardown_faults = .{};
    try reaper.drain();
    try std.testing.expect(reaper.empty());
}

test "E8 F14d Program.openSelected rejects non-core realization with explicit runtime" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    try std.testing.expectError(
        error.InvalidInput,
        Program.openSelected(a, host.package(), .of(&image), foreign, .direct),
    );
}

const SequencedCapture = struct {
    next: u64 = 1,
    surrendered: u32 = 0,
    released: u32 = 0,

    fn certifier(self: *SequencedCapture) Certifier {
        return .{
            .context = self,
            .select = select,
            .surrender = surrender,
            .release = releaseKey,
        };
    }
    fn of(context: *anyopaque) *SequencedCapture {
        return @ptrCast(@alignCast(context));
    }
    fn select(
        context: *anyopaque,
        _: Subject,
        _: Certification.Pair,
        _: Source,
    ) anyerror!CaptureSelection {
        const self = of(context);
        const seq = self.next;
        self.next += 1;
        return .{ .selected = .{ .issuer = 9, .sequence = seq } };
    }
    fn surrender(context: *anyopaque, _: Subject, _: AttemptKey) anyerror!void {
        of(context).surrendered += 1;
    }
    fn releaseKey(context: *anyopaque, _: AttemptKey) void {
        of(context).released += 1;
    }
};

fn fencedAheadPair(pair: Certification.Pair) Certification.Pair {
    var ahead = pair;
    ahead.compiler[0] ^= 1;
    ahead.code[0] ^= 1;
    return ahead;
}

fn expectStaleArmedRetry(advance: bool) !void {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f5 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f5 detach: {s}", .{@errorName(err)});
    var capture: SequencedCapture = .{};
    const owned: Execution = .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(0x51) },
        .revision = 1,
    } };
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        owned,
    );
    defer driver.destroy() catch |err| std.debug.panic("f5 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f5 discard: {s}", .{@errorName(err)});
    kosmos_refusals = .{
        .err = error.Busy,
        .site = if (advance) .advance else .publish,
        .times = 1,
    };
    defer kosmos_refusals = .{};
    if (advance) {
        const refused = (try driver.beginAdvance(.none, 256)).refused;
        try std.testing.expectEqual(error.Busy, refused.cause());
    } else {
        const refused = (try driver.publish(a, .none, 256)).refused;
        try std.testing.expectEqual(error.Busy, refused.cause());
    }
    try std.testing.expectEqual(@as(u32, 1), kosmos_refusals.fired);
    try std.testing.expect(driver.attemptOpen());
    const first = driver.storage().attempt.armed;
    const real_pair = first.pair;
    const ahead_pair = fencedAheadPair(real_pair);
    driver.storage().attempt.armed.pair = ahead_pair;
    try Certification.importFence(host, ahead_pair);
    const done = if (advance) blk: {
        try (try driver.beginAdvance(.none, 256)).value(driver);
        for (0..cut_pumps_max) |_| {
            if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
        } else return error.UnfinishedTurn;
        break :blk try driver.drive(a, .none, 0);
    } else try driver.drive(a, .none, 256);
    defer a.free(done.outcome);
    const cert = done.certified orelse return error.MissingCertification;
    try std.testing.expectEqual(real_pair, cert.pair);
    const held = cert.attempt orelse return error.MissingCertification;
    try std.testing.expectEqual(real_pair, held.pair);
    try std.testing.expectEqual(@as(u64, 2), held.key.sequence);
    try std.testing.expectEqual(@as(u32, 1), capture.surrendered);
    try std.testing.expectEqual(@as(u32, 1), capture.released);
    try std.testing.expect(driver.live());
}

test "E16 F5 stale unstarted armed drops and rearms after ahead-only fence on Busy retry" {
    try expectStaleArmedRetry(false);
    try expectStaleArmedRetry(true);
}

fn expectConcurrentDowngrade(fenced: bool) !void {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f5b close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f5b detach: {s}", .{@errorName(err)});
    var capture: SequencedCapture = .{};
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = .{
            .certifier = capture.certifier(),
            .subject = .{ .task = @splat(0x52) },
            .revision = 1,
        } },
    );
    defer driver.destroy() catch |err| std.debug.panic("f5b destroy: {s}", .{@errorName(err)});
    defer if (driver.live() or driver.ending())
        driver.discard() catch |err| std.debug.panic("f5b discard: {s}", .{@errorName(err)});
    try (try driver.beginAdvance(.none, 256)).value(driver);
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    const real_pair = driver.storage().attempt.armed.pair;
    const ahead_pair = fencedAheadPair(real_pair);
    driver.storage().attempt.armed.pair = ahead_pair;
    if (fenced) {
        try Certification.importFence(host, ahead_pair);
        const done = try driver.drive(a, .none, 0);
        defer a.free(done.outcome);
        const cert = done.certified orelse return error.MissingCertification;
        try std.testing.expectEqual(real_pair, cert.pair);
        try std.testing.expectEqual(null, cert.attempt);
        try std.testing.expectEqual(.evidence_unavailable, cert.missing);
        try std.testing.expectEqual(@as(u32, 1), capture.surrendered);
        try std.testing.expectEqual(@as(u32, 1), capture.released);
        try std.testing.expect(driver.live());
    } else {
        try std.testing.expectError(error.InvalidState, driver.drive(a, .none, 0));
    }
}

test "E16 F5 concurrent downgrade race degrades to omission while unfenced mismatch rejects" {
    try expectConcurrentDowngrade(true);
    try expectConcurrentDowngrade(false);
}

test "E16 F7 Execution.parked is rejected by start constructors and advance pump publish" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f7p close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    const program = launched.roots.storage().program;
    const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
    try std.testing.expectError(
        error.InvalidInput,
        Driver.open(a, host.package(), .of(&image), instance, .parked),
    );
    try std.testing.expectError(
        error.InvalidInput,
        Driver.startFloored(a, program, instance, .parked, 0),
    );
    try std.testing.expectError(
        error.InvalidInput,
        Driver.startReference(a, program, instance, .parked),
    );
    try std.testing.expectError(
        error.InvalidInput,
        launched.roots.start(a, @splat(0x70), instance, .parked),
    );
    const root = try launched.roots.start(a, @splat(0x70), instance, .reference);
    defer root.destroy() catch |err| std.debug.panic("f7p root destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err|
        std.debug.panic("f7p root discard: {s}", .{@errorName(err)});
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(0x70),
        .custody = @splat(0x71),
        .publication = null,
    };
    const capsule = try root.parkCapsule(a, prov);
    defer a.free(capsule);
    var ctx: u8 = 0;
    const parked = try Driver.openCapsule(
        a,
        host.package(),
        .of(&image),
        null,
        capsule,
        .{ .context = &ctx, .claim = acceptClaim },
        null,
        null,
        null,
        .parked,
    );
    defer parked.destroy() catch |err| std.debug.panic("f7p destroy: {s}", .{@errorName(err)});
    defer parked.discard() catch |err| std.debug.panic("f7p discard: {s}", .{@errorName(err)});
    try std.testing.expectError(error.InvalidState, parked.beginAdvance(.none, 256));
    try std.testing.expectError(error.InvalidState, parked.pump(root_base_quantum));
    try std.testing.expectError(error.InvalidState, parked.publish(a, .none, 256));
    _ = try parked.description();
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    var recorded: Recorded = .{};
    var relay: Relay = .{ .publisher = recorded.publisher() };
    try std.testing.expectEqual(
        .committed,
        try parked.realize(foreign, prov, relay.owner()),
    );
    try std.testing.expectError(error.InvalidState, parked.publish(a, .none, 256));
}

const MidTurnFenceMode = enum { none, unselected, dropped };

fn prepareMidTurnMode(driver: *Driver, mode: MidTurnFenceMode) !void {
    switch (mode) {
        .unselected => {
            try std.testing.expect(driver.storage().attempt == .unselected);
            try std.testing.expectEqual(null, driver.droppedOmission());
        },
        .none => {
            kosmos_refusals = .{ .err = error.InvalidInput, .site = .pump, .times = 1 };
            defer kosmos_refusals = .{};
            const refused = (try driver.pumpCut(1)).refused;
            try std.testing.expectEqual(error.InvalidInput, refused.cause());
            try std.testing.expect(driver.storage().attempt == .none);
        },
        .dropped => {
            kosmos_refusals = .{ .err = error.OutOfMemory, .site = .pump, .times = 1 };
            defer kosmos_refusals = .{};
            try std.testing.expect(!try (try driver.pumpCut(1)).value(driver));
            try std.testing.expect(driver.storage().attempt == .dropped);
            try std.testing.expect(driver.droppedOmission() != null);
        },
    }
}

fn expectMidTurnFencePrior(mode: MidTurnFenceMode) !void {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f8 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f8 detach: {s}", .{@errorName(err)});
    var capture: SequencedCapture = .{};
    var certifier = capture.certifier();
    if (mode != .dropped) certifier.select = BaseSelection.omit;
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = .{
            .certifier = certifier,
            .subject = .{ .task = @splat(0x88) },
            .revision = 1,
        } },
    );
    defer driver.destroy() catch |err| std.debug.panic("f8 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f8 discard: {s}", .{@errorName(err)});
    const planned = (try Certification.planned(host, (try driver.source()).prepared)) orelse
        return error.MissingPair;
    try (try driver.beginAdvance(.none, 256)).value(driver);
    try prepareMidTurnMode(driver, mode);
    try Certification.importFence(host, planned);
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    try std.testing.expect(!contracts.eql(
        try Certification.executing(host, driver.storage().resident),
        @as(?Certification.Pair, planned),
    ));
    try std.testing.expectEqual(@as(?Certification.Pair, planned), try driver.progressPair());
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(0x88),
        .custody = @splat(0x89),
        .publication = null,
    };
    const retained = try (try driver.retainOperation(a, prov)).value(driver);
    defer retained.deinit(a);
    const missing = retained.omission() orelse return error.MissingOmission;
    try std.testing.expectEqual(planned, missing.pair);
    try std.testing.expect(missing.reason != .unpaired_drop);
    try std.testing.expectEqual(mode == .dropped, missing.carried() != null);
    const done = try driver.drive(a, .none, 0);
    defer a.free(done.outcome);
    const cert = done.certified orelse return error.MissingCertification;
    try std.testing.expectEqual(planned, cert.pair);
    if (mode == .dropped) {
        const lost = cert.droppedOmission() orelse return error.DropNotReported;
        try std.testing.expectEqual(planned, lost.pair);
        try std.testing.expectEqual(cert.dropped, lost.dropped);
    } else {
        try std.testing.expectEqual(null, cert.droppedOmission());
    }
}

test "E16 F8 sliced beginAdvance preserves TurnStart.prior across mid-turn fence" {
    for (std.enums.values(MidTurnFenceMode)) |mode| try expectMidTurnFencePrior(mode);
}

fn expectDowngradedRefusalPairs(a: std.mem.Allocator, image: []const u8) !void {
    const launched = try launch(a, .of(image), .core);
    defer launched.close() catch |err| std.debug.panic("f15a close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f15a detach: {s}", .{@errorName(err)});
    var capture: SequencedCapture = .{};
    const driver = try Driver.open(a, host.package(), .of(image), .{
        .initial_args = &.{ 1, 42 },
    }, .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(0x15) },
        .revision = 1,
    } });
    defer driver.destroy() catch |err| std.debug.panic("f15a destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f15a discard: {s}", .{@errorName(err)});
    try (try driver.beginAdvance(.none, 256)).value(driver);
    const real_pair = driver.storage().attempt.armed.pair;
    const ahead_pair = fencedAheadPair(real_pair);
    driver.storage().attempt.armed.pair = ahead_pair;
    try Certification.importFence(host, ahead_pair);
    defer kosmos_refusals = .{};
    kosmos_refusals = .{ .err = error.Busy, .site = .pump, .times = 1 };
    const pump_refused = (try driver.pumpCut(1)).refused;
    try std.testing.expectEqual(error.Busy, pump_refused.cause());
    try std.testing.expectEqual(@as(?Certification.Pair, real_pair), pump_refused.pair);
    var runs: u32 = 0;
    const semantic: FailingSite = .{ .err = error.InvalidInput, .runs = &runs };
    kosmos_refusals = .{ .err = error.Busy, .site = .take, .times = 1 };
    const settle_refused = (try driver.call(FailingSite.run, .{semantic})).refused;
    try std.testing.expectEqual(error.Busy, settle_refused.cause());
    try std.testing.expectEqual(@as(?Certification.Pair, real_pair), settle_refused.pair);
    try std.testing.expect(driver.storage().attempt.armed.settled);
    kosmos_refusals = .{ .err = error.Busy, .site = .take, .times = 1 };
    const settled_refused = (try driver.pumpCut(1)).refused;
    try std.testing.expectEqual(error.Busy, settled_refused.cause());
    try std.testing.expectEqual(@as(?Certification.Pair, real_pair), settled_refused.pair);
}

fn expectBaseTakeSettledPair(a: std.mem.Allocator, image: []const u8) !void {
    const launched = try launch(a, .of(image), .direct);
    defer launched.close() catch |err| std.debug.panic("f15b close: {s}", .{@errorName(err)});
    const program = launched.roots.storage().program;
    const host = program.storage().host;
    var capture: SequencedCapture = .{};
    const driver = try Driver.startReference(a, program, .{
        .initial_args = &.{ 1, 42 },
    }, .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(0x16) },
        .revision = 1,
    } });
    defer driver.destroy() catch |err| std.debug.panic("f15b destroy: {s}", .{@errorName(err)});
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f15b detach: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f15b discard: {s}", .{@errorName(err)});
    try (try driver.beginAdvance(.none, 256)).value(driver);
    try std.testing.expectEqual(null, driver.priorPair());
    defer kosmos_refusals = .{};
    kosmos_refusals = .{ .err = error.Busy, .site = .pump, .times = 1 };
    try std.testing.expectEqual(null, (try driver.pumpCut(1)).refused.pair);
    var runs: u32 = 0;
    const semantic: FailingSite = .{ .err = error.InvalidInput, .runs = &runs };
    kosmos_refusals = .{ .err = error.Busy, .site = .take, .times = 1 };
    try std.testing.expectEqual(null, (try driver.call(FailingSite.run, .{semantic})).refused.pair);
    try std.testing.expect(driver.storage().attempt.armed.settled);
    kosmos_refusals = .{ .err = error.Busy, .site = .take, .times = 1 };
    const settled_refused = (try driver.arm()) orelse return error.MissedSettledAttempt;
    try std.testing.expectEqual(error.Busy, settled_refused.cause());
    try std.testing.expectEqual(null, settled_refused.pair);
}

fn expectDropStaleArmedTargetPair(a: std.mem.Allocator, image: []const u8) !void {
    const launched = try launch(a, .of(image), .core);
    defer launched.close() catch |err| std.debug.panic("f15c close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f15c detach: {s}", .{@errorName(err)});
    var capture: SequencedCapture = .{};
    const driver = try Driver.open(a, host.package(), .of(image), .{
        .initial_args = &.{ 1, 42 },
    }, .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(0x17) },
        .revision = 1,
    } });
    defer driver.destroy() catch |err| std.debug.panic("f15c destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f15c discard: {s}", .{@errorName(err)});
    defer kosmos_refusals = .{};
    kosmos_refusals = .{ .err = error.OutOfMemory, .site = .take, .times = 1 };
    const init = (try driver.publish(a, .{ .reply = "unexpected" }, 256)).refused;
    try std.testing.expectEqual(error.OutOfMemory, init.cause());
    try std.testing.expect(driver.storage().attempt.armed.settled);
    const real_pair = driver.storage().attempt.armed.pair;
    const ahead_pair = fencedAheadPair(real_pair);
    driver.storage().attempt.armed.pair = ahead_pair;
    driver.storage().attempt.armed.settled = false;
    try Certification.importFence(host, ahead_pair);
    kosmos_refusals = .{ .err = error.Busy, .site = .take, .times = 1 };
    const ahead_refused = (try driver.arm()) orelse return error.MissedSettledAttempt;
    try std.testing.expectEqual(error.Busy, ahead_refused.cause());
    try std.testing.expectEqual(@as(?Certification.Pair, real_pair), ahead_refused.pair);
    driver.storage().attempt.armed.settled = false;
    try Certification.importFence(host, real_pair);
    kosmos_refusals = .{ .err = error.Busy, .site = .take, .times = 1 };
    const both_refused = (try driver.arm()) orelse return error.MissedSettledAttempt;
    try std.testing.expectEqual(error.Busy, both_refused.cause());
    try std.testing.expectEqual(null, both_refused.pair);
}

test "E17 F15 refusal takeSettled and dropStaleArmed use executed or target pair" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    try expectDowngradedRefusalPairs(a, &image);
    try expectBaseTakeSettledPair(a, &image);
    try expectDropStaleArmedTargetPair(a, &image);
}

fn expectBaseDropNoFabrication(a: std.mem.Allocator, image: []const u8) !void {
    const launched = try launch(a, .of(image), .direct);
    defer launched.close() catch |err| std.debug.panic("f16a close: {s}", .{@errorName(err)});
    const program = launched.roots.storage().program;
    const host = program.storage().host;
    var capture: SequencedCapture = .{};
    const driver = try Driver.startReference(a, program, .{
        .initial_args = &.{ 1, 42 },
    }, .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(0x18) },
        .revision = 1,
    } });
    defer driver.destroy() catch |err| std.debug.panic("f16a destroy: {s}", .{@errorName(err)});
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f16a detach: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f16a discard: {s}", .{@errorName(err)});
    try (try driver.beginAdvance(.none, 256)).value(driver);
    try std.testing.expect(!try driver.rewritten());
    defer kosmos_refusals = .{};
    kosmos_refusals = .{ .err = error.OutOfMemory, .site = .pump, .times = 1 };
    try std.testing.expect(!try (try driver.pumpCut(1)).value(driver));
    try std.testing.expectEqual(@as(u32, 1), kosmos_refusals.fired);
    try std.testing.expectEqual(@as(u32, 1), capture.surrendered);
    try std.testing.expectEqual(@as(u32, 1), capture.released);
    try std.testing.expect(!driver.hasActiveAttempt());
    try std.testing.expectEqual(null, driver.droppedOmission());
    const saved = try (try driver.retainOperation(a, .{
        .execution = @splat(0x18),
        .custody = @splat(0x19),
        .publication = null,
    })).value(driver);
    defer saved.deinit(a);
    try std.testing.expectEqual(null, saved.evidence);
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    const done = try driver.drive(a, .none, 0);
    defer a.free(done.outcome);
    try std.testing.expectEqual(null, done.certified);
}

fn expectDowngradeDropNoCrossAttribution(a: std.mem.Allocator, image: []const u8) !void {
    const launched = try launch(a, .of(image), .core);
    defer launched.close() catch |err| std.debug.panic("f16b close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f16b detach: {s}", .{@errorName(err)});
    var capture: SequencedCapture = .{};
    const driver = try Driver.open(a, host.package(), .of(image), .{
        .initial_args = &.{ 1, 42 },
    }, .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(0x1a) },
        .revision = 1,
    } });
    defer driver.destroy() catch |err| std.debug.panic("f16b destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f16b discard: {s}", .{@errorName(err)});
    try (try driver.beginAdvance(.none, 256)).value(driver);
    const real_pair = driver.storage().attempt.armed.pair;
    const ahead_pair = fencedAheadPair(real_pair);
    driver.storage().attempt.armed.pair = ahead_pair;
    try Certification.importFence(host, ahead_pair);
    defer kosmos_refusals = .{};
    kosmos_refusals = .{ .err = error.OutOfMemory, .site = .pump, .times = 1 };
    try std.testing.expect(!try (try driver.pumpCut(1)).value(driver));
    try std.testing.expectEqual(@as(u32, 1), kosmos_refusals.fired);
    try std.testing.expectEqual(@as(u32, 1), capture.surrendered);
    try std.testing.expectEqual(@as(u32, 1), capture.released);
    try std.testing.expect(!driver.hasActiveAttempt());
    try std.testing.expectEqual(null, driver.droppedOmission());
    const saved = try (try driver.retainOperation(a, .{
        .execution = @splat(0x1a),
        .custody = @splat(0x1b),
        .publication = null,
    })).value(driver);
    defer saved.deinit(a);
    const missing = saved.omission() orelse return error.MissingOmission;
    try std.testing.expectEqual(real_pair, missing.pair);
    try std.testing.expectEqual(.evidence_unavailable, missing.reason);
    try std.testing.expectEqual(null, missing.dropped);
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    const done = try driver.drive(a, .none, 0);
    defer a.free(done.outcome);
    const cert = done.certified orelse return error.MissingCertification;
    try std.testing.expectEqual(real_pair, cert.pair);
    try std.testing.expectEqual(null, cert.attempt);
    try std.testing.expectEqual(.evidence_unavailable, cert.missing);
    try std.testing.expectEqual(null, cert.dropped);
}

test "E17 F16 drop on base or downgraded execution does not fabricate started drop" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    try expectBaseDropNoFabrication(a, &image);
    try expectDowngradeDropNoCrossAttribution(a, &image);
}

fn expectNonCoreRejectsStaging(
    a: std.mem.Allocator,
    image: []const u8,
    mode: Realization,
    certified: bool,
) !void {
    const host = try testHost(a);
    defer destroyHost(host);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f14 detach: {s}", .{@errorName(err)});
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    const program = try Program.open(a, host.package(), .of(image), mode);
    defer program.close() catch |err| std.debug.panic("f14 prog close: {s}", .{@errorName(err)});
    var capture: CountedCapture = .{};
    const exec: Execution = if (certified) .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(0x14) },
        .revision = 1,
    } } else .reference;
    const driver = try Driver.start(a, program, .{ .initial_args = &.{ 1, 42 } }, exec);
    defer driver.destroy() catch |err| std.debug.panic("f14 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f14 discard: {s}", .{@errorName(err)});
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(0x14),
        .custody = @splat(0x15),
        .publication = null,
    };
    var recorded: Recorded = .{};
    var relay: Relay = .{ .publisher = recorded.publisher() };
    try std.testing.expectEqual(mode, try driver.realization());
    try std.testing.expectError(error.InvalidState, driver.beginAdvance(.none, 256));
    try std.testing.expectError(error.InvalidState, driver.retainCapsule(prov));
    try std.testing.expectError(
        error.InvalidState,
        driver.publishCapsule(a, .outer_execution, prov),
    );
    try std.testing.expectError(error.InvalidState, driver.runtimeBinding());
    try std.testing.expectError(error.InvalidState, driver.runtimeObservation(a));
    try std.testing.expectError(
        error.InvalidState,
        driver.realize(foreign, prov, relay.owner()),
    );
    try std.testing.expectEqual(mode, try driver.realization());
    try std.testing.expect(!try driver.rewritten());
    try std.testing.expectEqual(@as(u32, 0), recorded.decisions);
    try std.testing.expectEqual(@as(u32, 0), capture.surrendered);
    try std.testing.expectEqual(null, driver.custodyKey());
}

test "E17 F14 non-core Program Drivers reject core-staging methods" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    for ([_]Realization{ .direct, .lockstep }) |mode| {
        for ([_]bool{ false, true }) |certified| {
            try expectNonCoreRejectsStaging(a, &image, mode, certified);
        }
    }
}

fn expectRootCarryDroppedGuards(a: std.mem.Allocator, image: []const u8, saved: Omission) !void {
    const launched = try launch(a, .of(image), .direct);
    errdefer launched.close() catch |err| std.debug.panic("f17r close: {s}", .{@errorName(err)});
    {
        const host = launched.roots.storage().host;
        try Certification.attach(host, 9);
        defer Certification.detach(host) catch |err|
            std.debug.panic("f17r detach: {s}", .{@errorName(err)});
        var capture: SequencedCapture = .{};
        const root = try launched.roots.start(a, @splat(0x17), .{ .initial_args = &.{ 1, 42 } }, .{
            .certified = .{
                .certifier = capture.certifier(),
                .subject = .{ .task = @splat(0x17) },
                .revision = 1,
            },
        });
        defer root.destroy() catch |err| std.debug.panic("f17r destroy: {s}", .{@errorName(err)});
        defer root.end(.discard) catch |err| std.debug.panic("f17r end: {s}", .{@errorName(err)});
        try root.begin(.{ .control = .none, .quantum = 256 });
        try std.testing.expectError(error.InvalidState, root.carryDropped(saved));
        try std.testing.expectEqual(null, try root.prepareRetention());
        try std.testing.expect(root.storage().driver.advancing());
        try std.testing.expectError(error.InvalidState, root.carryDropped(saved));
        try launched.witness.finishCut(root);
        try std.testing.expect(root.awaitingPublication());
        try std.testing.expectError(error.InvalidState, root.carryDropped(saved));
        try std.testing.expectError(error.InvalidState, root.rebase(false));
        const turned = (try root.step(a)) orelse return error.UnfinishedTurn;
        a.free(turned.outcome);
        try std.testing.expect(root.storage().driver.storage().attempt == .handed);
        try std.testing.expectError(error.InvalidState, root.carryDropped(saved));
    }
    try launched.close();
}

fn expectDriverCarryDroppedGuards(a: std.mem.Allocator, image: []const u8, saved: Omission) !void {
    const launched = try launch(a, .of(image), .core);
    defer launched.close() catch |err| std.debug.panic("f17d close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f17d detach: {s}", .{@errorName(err)});
    var capture: SequencedCapture = .{};
    const driver = try Driver.open(a, host.package(), .of(image), .{
        .initial_args = &.{ 1, 42 },
    }, .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(0x18) },
        .revision = 1,
    } });
    defer driver.destroy() catch |err| std.debug.panic("f17d destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f17d discard: {s}", .{@errorName(err)});
    try (try driver.beginAdvance(.none, 256)).value(driver);
    try std.testing.expectError(error.InvalidState, driver.carryDropped(saved));
    for (0..cut_pumps_max) |_| {
        if (try (try driver.pumpCut(root_base_quantum)).value(driver)) break;
    } else return error.UnfinishedTurn;
    const done = try driver.drive(a, .none, 0);
    a.free(done.outcome);
    try std.testing.expect(driver.storage().attempt == .handed);
    try std.testing.expectError(error.InvalidState, driver.carryDropped(saved));
    const capsule = try parkedCapsule(a, launched.roots);
    defer a.free(capsule);
    var ctx: u8 = 0;
    const parked = try Driver.openCapsule(
        a,
        host.package(),
        .of(image),
        null,
        capsule,
        .{ .context = &ctx, .claim = acceptClaim },
        null,
        null,
        null,
        .parked,
    );
    defer parked.destroy() catch |err| std.debug.panic("f17p destroy: {s}", .{@errorName(err)});
    defer parked.discard() catch |err| std.debug.panic("f17p discard: {s}", .{@errorName(err)});
    try std.testing.expectError(error.InvalidState, parked.carryDropped(saved));
}

test "E17 F17 carryDropped rejects active turns and handed attempts without leaking" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const saved: Omission = .{
        .pair = .{ .artifact = @splat(1), .compiler = @splat(2), .code = @splat(3) },
        .reason = .evidence_unavailable,
        .dropped = .{ .key = .{ .issuer = 9, .sequence = 77 }, .bytes = 32 },
    };
    try expectRootCarryDroppedGuards(a, &image, saved);
    try expectDriverCarryDroppedGuards(a, &image, saved);
}

const IssuerCapture = struct {
    issuer: u64 = 9,
    next: u64 = 1,
    surrendered: u32 = 0,
    released: u32 = 0,
    use_hold: bool = false,
    hold_result: bool = false,
    hold_calls: u32 = 0,

    fn certifier(self: *IssuerCapture) Certifier {
        return .{
            .context = self,
            .select = select,
            .surrender = surrender,
            .release = releaseKey,
            .hold = if (self.use_hold) hold else null,
        };
    }
    fn of(context: *anyopaque) *IssuerCapture {
        return @ptrCast(@alignCast(context));
    }
    fn select(
        context: *anyopaque,
        _: Subject,
        _: Certification.Pair,
        _: Source,
    ) anyerror!CaptureSelection {
        const self = of(context);
        const seq = self.next;
        self.next += 1;
        return .{ .selected = .{ .issuer = self.issuer, .sequence = seq } };
    }
    fn surrender(context: *anyopaque, _: Subject, _: AttemptKey) anyerror!void {
        of(context).surrendered += 1;
    }
    fn releaseKey(context: *anyopaque, _: AttemptKey) void {
        of(context).released += 1;
    }
    fn hold(context: *anyopaque, _: Subject) anyerror!bool {
        const self = of(context);
        self.hold_calls += 1;
        return self.hold_result;
    }
};

const FenceProbe = struct {
    driver: *Driver,
    calls: u32 = 0,
    lost_before_fence: bool = false,

    fn apply(context: *anyopaque) void {
        const self: *FenceProbe = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.lost_before_fence = !self.driver.live() and self.driver.ending();
    }
};

fn expectConfinedProgramRebase(
    a: std.mem.Allocator,
    image: []const u8,
    mode: Realization,
    saved: Omission,
) !void {
    const launched = try launch(a, .of(image), mode);
    defer launched.close() catch |err| std.debug.panic("f24 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f24 detach: {s}", .{@errorName(err)});
    var capture: SequencedCapture = .{};
    const capsule = try parkedCapsule(a, launched.roots);
    defer a.free(capsule);
    var accepting: u8 = 0;
    const root = try launched.roots.restore(
        a,
        @splat(0x24),
        .of(image),
        null,
        capsule,
        .{ .context = &accepting, .claim = acceptClaim },
        .{ .origin = 1, .control = .none, .quantum = 256, .cut_ready = true },
        .{ .certified = .{
            .certifier = capture.certifier(),
            .subject = .{ .task = @splat(0x24) },
            .revision = 1,
        } },
    );
    defer root.destroy() catch |err| std.debug.panic("f24 destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("f24 discard: {s}", .{@errorName(err)});
    for (0..cut_pumps_max) |_| {
        if (try root.step(a)) |first| {
            defer a.free(first.outcome);
            break;
        }
    } else return error.UnfinishedTurn;
    try std.testing.expect(root.needsReopen());
    try std.testing.expect(!root.storage().driver.storage().floored_resident);
    try root.storage().driver.carryDropped(saved);
    try std.testing.expect(root.hasActiveAttempt());
    const second = try root.complete(a, .{ .control = .resume_yield, .quantum = 256 });
    defer a.free(second.outcome);
    try std.testing.expect(!root.needsReopen());
    try std.testing.expect(!root.storage().driver.storage().continuation_only);
    try std.testing.expect(try root.storage().driver.rewritten());
    const cert = second.certified orelse return error.MissingCertification;
    try std.testing.expect(cert.droppedOmission() != null);
    try std.testing.expectEqual(@as(u64, 0), launched.witness.fallbacks());
}

test "E18 F24 confined direct and lockstep program roots with active attempt rebase" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const saved: Omission = .{
        .pair = .{ .artifact = @splat(1), .compiler = @splat(2), .code = @splat(3) },
        .reason = .evidence_unavailable,
        .dropped = .{ .key = .{ .issuer = 9, .sequence = 24 }, .bytes = 32 },
    };
    for ([_]Realization{ .direct, .lockstep }) |mode| {
        try expectConfinedProgramRebase(a, &image, mode, saved);
    }
}

test "E18 F25 confined selected root with active attempt rehomes in prepareRetention" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f25 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    const foreign = try foreignRuntime(a, host);
    defer releaseForTest(host, foreign);
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f25 detach: {s}", .{@errorName(err)});
    const capsule = try selectedCapsule(a, host, &image, foreign);
    defer a.free(capsule);
    var ctx: u8 = 0;
    var capture: SequencedCapture = .{};
    const root = try launched.roots.restore(
        a,
        @splat(0x25),
        .of(&image),
        foreign,
        capsule,
        .{ .context = &ctx, .claim = acceptClaim },
        .{ .origin = 1, .control = .none, .quantum = 256, .cut_ready = true },
        .{ .certified = .{
            .certifier = capture.certifier(),
            .subject = .{ .task = @splat(0x25) },
            .revision = 1,
        } },
    );
    defer root.destroy() catch |err| std.debug.panic("f25 destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("f25 discard: {s}", .{@errorName(err)});
    for (0..cut_pumps_max) |_| {
        if (try root.step(a)) |first| {
            defer a.free(first.outcome);
            break;
        }
    } else return error.UnfinishedTurn;
    try std.testing.expect(root.needsReopen());
    const saved: Omission = .{
        .pair = .{ .artifact = @splat(4), .compiler = @splat(5), .code = @splat(6) },
        .reason = .evidence_unavailable,
        .dropped = .{ .key = .{ .issuer = 9, .sequence = 25 }, .bytes = 32 },
    };
    try root.storage().driver.carryDropped(saved);
    try root.begin(.{ .control = .resume_yield, .quantum = 256 });
    const prov: kosmos.Capsule.Provenance = .{
        .execution = @splat(0x25),
        .custody = @splat(0x26),
        .publication = null,
    };
    const retained = try (try root.retainTurn(a, prov)).value(root);
    defer retained.deinit(a);
    try std.testing.expect(!root.storage().driver.storage().continuation_only);
    try std.testing.expect(try root.storage().driver.rewritten());
    try std.testing.expect(retained.omission != null and retained.omission.?.carried() != null);
    try launched.witness.finishCut(root);
    const second = (try root.step(a)) orelse return error.UnfinishedTurn;
    defer a.free(second.outcome);
    const cert = second.certified orelse return error.MissingCertification;
    try std.testing.expect(cert.droppedOmission() != null);
}

fn expectMoveArmedTransition(
    a: std.mem.Allocator,
    image: []const u8,
    mode: Realization,
    reattach: bool,
    via_step: bool,
) !void {
    const launched = try launch(a, .of(image), mode);
    defer launched.close() catch |err| std.debug.panic("f28 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer if (Certification.attached(host)) Certification.detach(host) catch |err|
        std.debug.panic("f28 detach: {s}", .{@errorName(err)});
    var capture: IssuerCapture = .{ .issuer = 9 };
    const root = try launched.roots.start(a, @splat(0x28), .{ .initial_args = &.{ 1, 42 } }, .{
        .certified = .{
            .certifier = capture.certifier(),
            .subject = .{ .task = @splat(0x28) },
            .revision = 1,
        },
    });
    defer root.destroy() catch |err| std.debug.panic("f28 destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("f28 discard: {s}", .{@errorName(err)});
    try root.begin(.{ .control = .none, .quantum = 256 });
    kosmos_refusals = .{ .err = error.Busy, .site = .advance, .times = 1 };
    defer kosmos_refusals = .{};
    const busy = (try root.prepareRetention()) orelse return error.MissingRefusal;
    try std.testing.expectEqual(error.Busy, busy.cause());
    try std.testing.expect(root.attemptOpen());
    try Certification.detach(host);
    if (reattach) {
        try Certification.attach(host, 10);
        capture.issuer = 10;
    }
    if (via_step) {
        const turned = (try root.step(a)) orelse return error.UnfinishedTurn;
        defer a.free(turned.outcome);
        try std.testing.expectEqual(@as(u32, 1), capture.surrendered);
        try std.testing.expectEqual(@as(u32, 1), capture.released);
        if (mode == .core and reattach) {
            const cert = turned.certified orelse return error.MissingCertification;
            try std.testing.expectEqual(@as(u64, 10), cert.attempt.?.key.issuer);
            try std.testing.expectEqual(null, cert.dropped);
        } else if (mode != .core) {
            try std.testing.expectEqual(mode, try launched.witness.rootRealization(root));
        }
        return;
    }
    try std.testing.expectEqual(null, try root.prepareRetention());
    try std.testing.expectEqual(@as(u32, 1), capture.surrendered);
    try std.testing.expectEqual(@as(u32, 1), capture.released);
    if (reattach) {
        try std.testing.expectEqual(@as(u64, 10), root.custodyKey().?.issuer);
    } else {
        try std.testing.expect(!root.attemptOpen());
    }
    try launched.witness.finishCut(root);
    const turned = (try root.step(a)) orelse return error.UnfinishedTurn;
    defer a.free(turned.outcome);
    if (reattach) {
        const cert = turned.certified orelse return error.MissingCertification;
        try std.testing.expectEqual(@as(u64, 10), cert.attempt.?.key.issuer);
        try std.testing.expectEqual(null, cert.dropped);
    }
}

test "E18 F28 F30 moveAttempt handles detach and issuer reattach across realizations" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    for ([_]Realization{ .core, .direct, .lockstep }) |mode| {
        for ([_]bool{ false, true }) |reattach| {
            for ([_]bool{ false, true }) |via_step| {
                try expectMoveArmedTransition(a, &image, mode, reattach, via_step);
            }
        }
    }
}

fn expectMoveArmedCleared(a: std.mem.Allocator, image: []const u8, settled: bool) !void {
    const launched = try launch(a, .of(image), .core);
    defer launched.close() catch |err| std.debug.panic("f28c close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f28c detach: {s}", .{@errorName(err)});
    var capture: SequencedCapture = .{};
    const root = try launched.roots.start(a, @splat(0x29), .{ .initial_args = &.{ 1, 42 } }, .{
        .certified = .{
            .certifier = capture.certifier(),
            .subject = .{ .task = @splat(0x29) },
            .revision = 1,
        },
    });
    defer root.destroy() catch |err| std.debug.panic("f28c destroy: {s}", .{@errorName(err)});
    defer root.end(.discard) catch |err| std.debug.panic("f28c discard: {s}", .{@errorName(err)});
    try root.begin(.{ .control = .none, .quantum = 256 });
    kosmos_refusals = .{ .err = error.Busy, .site = .advance, .times = 1 };
    defer kosmos_refusals = .{};
    const busy = (try root.prepareRetention()) orelse return error.MissingRefusal;
    try std.testing.expectEqual(error.Busy, busy.cause());
    const armed = &root.storage().driver.storage().attempt.armed;
    if (settled) {
        armed.settled = true;
    } else {
        try Certification.importFence(host, armed.pair);
    }
    try std.testing.expectEqual(null, try root.prepareRetention());
    try std.testing.expectEqual(@as(u32, 1), capture.surrendered);
    try std.testing.expectEqual(@as(u32, 1), capture.released);
    if (settled) {
        try std.testing.expectEqual(@as(u64, 2), root.custodyKey().?.sequence);
    } else {
        try std.testing.expect(!root.attemptOpen());
    }
    try launched.witness.finishCut(root);
    const turned = (try root.step(a)) orelse return error.UnfinishedTurn;
    defer a.free(turned.outcome);
}

test "E18 F28 moveAttempt clears fenced and settled armed keys before rearm" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    try expectMoveArmedCleared(a, &image, false);
    try expectMoveArmedCleared(a, &image, true);
}

test "E18 F29 pump and pumpCut reject non-core and non-advancing drivers" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const host = try testHost(a);
    defer destroyHost(host);
    defer kosmos_refusals = .{};
    for ([_]Realization{ .direct, .lockstep }) |mode| {
        const program = try Program.open(a, host.package(), .of(&image), mode);
        defer program.close() catch |err| std.debug.panic("f29 prog: {s}", .{@errorName(err)});
        const driver = try Driver.start(
            a,
            program,
            .{ .initial_args = &.{ 1, 42 } },
            .reference,
        );
        defer driver.destroy() catch |err| std.debug.panic("f29 d: {s}", .{@errorName(err)});
        defer driver.discard() catch |err| std.debug.panic("f29 disc: {s}", .{@errorName(err)});
        kosmos_refusals = .{ .err = error.Busy, .site = .pump, .times = 2 };
        try std.testing.expectError(error.InvalidState, driver.pump(1));
        try std.testing.expectError(error.InvalidState, driver.pumpCut(1));
        try std.testing.expectEqual(@as(u32, 0), kosmos_refusals.fired);
    }
    const core = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .reference,
    );
    defer core.destroy() catch |err| std.debug.panic("f29 core d: {s}", .{@errorName(err)});
    defer core.discard() catch |err| std.debug.panic("f29 core disc: {s}", .{@errorName(err)});
    kosmos_refusals = .{ .err = error.Busy, .site = .pump, .times = 6 };
    try std.testing.expectError(error.InvalidState, core.pump(1));
    try std.testing.expectError(error.InvalidState, core.pumpCut(1));
    const pub1 = try core.drive(a, .none, 256);
    a.free(pub1.outcome);
    try std.testing.expectError(error.InvalidState, core.pump(1));
    try std.testing.expectError(error.InvalidState, core.pumpCut(1));
    try std.testing.expectEqual(@as(u32, 0), kosmos_refusals.fired);
    kosmos_refusals = .{};
    try (try core.beginAdvance(.resume_yield, 256)).value(core);
    for (0..cut_pumps_max) |_| {
        if (try (try core.pumpCut(root_base_quantum)).value(core)) break;
    } else return error.UnfinishedTurn;
    const pub2 = try core.drive(a, .none, 0);
    a.free(pub2.outcome);
    kosmos_refusals = .{ .err = error.Busy, .site = .pump, .times = 2 };
    try std.testing.expectError(error.InvalidState, core.pump(1));
    try std.testing.expectError(error.InvalidState, core.pumpCut(1));
    try std.testing.expectEqual(@as(u32, 0), kosmos_refusals.fired);
}

test "E18 F27-P2 beginAdvance executing_pair failure loses driver before fencing" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const launched = try launch(a, .of(&image), .core);
    defer launched.close() catch |err| std.debug.panic("f27 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f27 detach: {s}", .{@errorName(err)});
    var capture: SequencedCapture = .{};
    const driver = try Driver.open(
        a,
        host.package(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = .{
            .certifier = capture.certifier(),
            .subject = .{ .task = @splat(0x27) },
            .revision = 1,
        } },
    );
    defer driver.destroy() catch |err| std.debug.panic("f27 destroy: {s}", .{@errorName(err)});
    defer if (driver.live()) driver.discard() catch |err|
        std.debug.panic("f27 discard: {s}", .{@errorName(err)});
    var probe: FenceProbe = .{ .driver = driver };
    driver.bindFence(&probe, FenceProbe.apply);
    kosmos_refusals = .{ .err = error.Busy, .site = .executing_pair, .times = 1 };
    defer kosmos_refusals = .{};
    try std.testing.expectError(error.Busy, driver.beginAdvance(.none, 256));
    try std.testing.expectEqual(@as(u32, 1), kosmos_refusals.fired);
    try std.testing.expect(!driver.live());
    try std.testing.expect(driver.ending());
    try std.testing.expectEqual(@as(u32, 1), probe.calls);
    try std.testing.expect(probe.lost_before_fence);
    try std.testing.expectEqual(null, driver.custodyKey());
    try std.testing.expectEqual(@as(u32, 1), capture.surrendered);
    try std.testing.expectEqual(@as(u32, 1), capture.released);
}

fn expectRearmDropped(
    a: std.mem.Allocator,
    image: []const u8,
    hold_result: bool,
    same_unfenced: bool,
) !void {
    const launched = try launch(a, .of(image), .core);
    defer launched.close() catch |err| std.debug.panic("f08 close: {s}", .{@errorName(err)});
    const host = launched.roots.storage().host;
    try Certification.attach(host, 9);
    defer Certification.detach(host) catch |err|
        std.debug.panic("f08 detach: {s}", .{@errorName(err)});
    var capture: IssuerCapture = .{ .use_hold = true, .hold_result = hold_result };
    const driver = try Driver.open(
        a,
        host.package(),
        .of(image),
        .{ .initial_args = &.{ 1, 42 } },
        .{ .certified = .{
            .certifier = capture.certifier(),
            .subject = .{ .task = @splat(0x08) },
            .revision = 1,
        } },
    );
    defer driver.destroy() catch |err| std.debug.panic("f08 destroy: {s}", .{@errorName(err)});
    defer driver.discard() catch |err| std.debug.panic("f08 discard: {s}", .{@errorName(err)});
    const real_pair = (try driver.pairOf()) orelse return error.MissingPair;
    const dropped_pair = if (same_unfenced) real_pair else fencedAheadPair(real_pair);
    if (!same_unfenced) try Certification.importFence(host, dropped_pair);
    try driver.carryDropped(.{
        .pair = dropped_pair,
        .reason = .evidence_unavailable,
        .dropped = .{ .key = .{ .issuer = 9, .sequence = 77 }, .bytes = 32 },
    });
    const done = try driver.drive(a, .none, 256);
    defer a.free(done.outcome);
    const cert = done.certified orelse return error.MissingCertification;
    if (same_unfenced) {
        try std.testing.expectEqual(@as(u32, 0), capture.hold_calls);
        try std.testing.expectEqual(null, cert.attempt);
        try std.testing.expectEqual(@as(u64, 77), cert.dropped.?.key.sequence);
    } else if (hold_result) {
        try std.testing.expectEqual(@as(u32, 1), capture.hold_calls);
        try std.testing.expectEqual(real_pair, cert.pair);
        const held = cert.attempt orelse return error.MissingCertification;
        try std.testing.expectEqual(real_pair, held.pair);
        try std.testing.expectEqual(@as(u64, 1), held.key.sequence);
        try std.testing.expectEqual(null, cert.dropped);
    } else {
        try std.testing.expectEqual(@as(u32, 1), capture.hold_calls);
        try std.testing.expectEqual(null, cert.attempt);
        try std.testing.expectEqual(@as(u64, 77), cert.dropped.?.key.sequence);
    }
}

test "E18 F08 F11 F19 rearmDropped rearms fallback only when held and stale" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    try expectRearmDropped(a, &image, true, false);
    try expectRearmDropped(a, &image, false, false);
    try expectRearmDropped(a, &image, true, true);
}
