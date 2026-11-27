//! Stable-address evaluator storage, reachable only by the native task owner.
//! Environmental callbacks receive values/authority, never this handle.
const std = @import("std");
const builtin = @import("builtin");
const kosmos = @import("kosmos");
const data = @import("horos_data");
const selections = @import("evaluator_options");

pub const Realization = kosmos.Realization;
pub const root_base_quantum: u64 = 65536;

const watching = builtin.is_test;

const product_selection = optionRealization(selections.product_realization);
const test_selection = optionRealization(selections.test_realization);

comptime {
    if (product_selection == .lockstep) @compileError("product builds never select lockstep");
}

fn optionRealization(comptime tag: []const u8) kosmos.Realization {
    return std.meta.stringToEnum(kosmos.Realization, tag) orelse
        @compileError("unknown Kosmos realization: " ++ tag);
}

pub const product_realization: kosmos.Realization = if (builtin.is_test)
    @compileError("test builds expose no default realization")
else
    product_selection;

pub fn admit(
    selected: kosmos.Realization,
    test_build: bool,
) error{UnsupportedRealization}!kosmos.Realization {
    if (selected == .lockstep and !test_build) return error.UnsupportedRealization;
    return selected;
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

const SegmentOrigin = struct {
    input: kosmos.RuntimeCapsule.Reference,
    image: kosmos.RuntimeCapsule.Reference,
    runtime: [32]u8,
    initial: bool,
};

const Storage = struct {
    parent: std.mem.Allocator,
    program: *Program,
    own_program: bool,
    resident: kosmos.Resident,
    live: bool,
    checkpoint: ?*kosmos.Checkpoint,
    capsule: ?*kosmos.CapsuleReceipt,
    capsule_provenance: ?kosmos.RuntimeCapsule.Provenance,
    segment_origin: ?SegmentOrigin,
    advancing: bool = false,
    watch: Watch = unwatched,
};

const ProgramStorage = struct {
    parent: std.mem.Allocator,
    prepared: kosmos.Prepared,
    core_reference: ?kosmos.Prepared = null,
    image: kosmos.RuntimeCapsule.Reference,
    residents: usize = 0,
};

/// Shared prepared image, owned by the single task service. Its address remains
/// stable until all residents have retired; no adapter receives this handle.
pub const Program = opaque {
    fn storage(self: *Program) *ProgramStorage {
        return @ptrCast(@alignCast(self));
    }
    pub fn open(a: std.mem.Allocator, image: []const u8, selected: kosmos.Realization) !*Program {
        return openSelected(a, image, null, selected);
    }
    /// Runtime selection is made by the task owner after artifact approval.
    pub fn openSelected(
        a: std.mem.Allocator,
        image: Content,
        runtime: ?*const kosmos.RuntimeArtifact,
        selected: kosmos.Realization,
    ) !*Program {
        std.debug.assert(runtime == null or selected == .core);
        const owner = try a.create(ProgramStorage);
        errdefer a.destroy(owner);
        owner.* = .{
            .parent = a,
            .prepared = undefined,
            .image = capsuleReference(image),
        };
        owner.prepared = if (runtime) |artifact| try kosmos.Prepared.initWithRuntime(
            a,
            image,
            artifact,
        ) else try kosmos.Prepared.initRealization(a, image, selected);
        errdefer owner.prepared.deinit();
        select(&owner.prepared);
        std.debug.assert(runtime == null or owner.prepared.realization == .core);
        if (owner.prepared.realization != .core) {
            owner.core_reference = try owner.prepared.clone();
            owner.core_reference.?.realization = .core;
        }
        return @ptrCast(owner);
    }
    fn realization(self: *Program) kosmos.Realization {
        return self.storage().prepared.realization;
    }
    fn packages(self: *Program, image: kosmos.RuntimeCapsule.Reference, runtime: [32]u8) bool {
        const owner = self.storage();
        return std.meta.eql(image, owner.image) and
            std.mem.eql(u8, &runtime, &owner.prepared.runtime.identity);
    }
    fn packaged(self: *Program) [32]u8 {
        return self.storage().prepared.runtime.identity;
    }
    fn reference(self: *Program) *const kosmos.Prepared {
        const owner = self.storage();
        const selected = if (owner.core_reference) |*core| core else &owner.prepared;
        std.debug.assert(selected.realization == .core);
        return selected;
    }
    pub fn close(self: *Program) !void {
        const owner = self.storage();
        if (owner.residents != 0) return error.UnfinishedSession;
        self.destroyUnreferenced();
    }
    fn destroyUnreferenced(self: *Program) void {
        const owner = self.storage();
        std.debug.assert(owner.residents == 0);
        if (owner.core_reference) |*core| core.deinit();
        owner.prepared.deinit();
        owner.parent.destroy(owner);
    }
    /// Independent guest admission under this owner's already admitted runtime.
    /// The returned preparation holds its own strong lease; no guest state or
    /// environmental authority is shared.
    pub fn prepare(self: *Program, a: std.mem.Allocator, image: []const u8) !kosmos.Prepared {
        return kosmos.Prepared.initWithRuntime(a, image, &self.storage().prepared.runtime);
    }
    pub fn retainRuntime(self: *Program) !kosmos.RuntimeArtifact {
        return self.storage().prepared.runtime.clone();
    }
};

fn select(prepared: *kosmos.Prepared) void {
    if (prepared.realization != .core and prepared.runtime.content.value.hooks.enabled())
        prepared.realization = .core;
    std.debug.assert(
        prepared.realization == .core or !prepared.runtime.content.value.hooks.enabled(),
    );
}

pub const Driver = opaque {
    fn storage(self: *Driver) *Storage {
        return @ptrCast(@alignCast(self));
    }

    pub fn open(
        a: std.mem.Allocator,
        image: Content,
        instance: data.invocation.Instance,
    ) !*Driver {
        return openSelected(a, image, instance, null);
    }
    pub fn openSelected(
        a: std.mem.Allocator,
        image: Content,
        instance: data.invocation.Instance,
        runtime: ?*const kosmos.RuntimeArtifact,
    ) !*Driver {
        const program = try Program.openSelected(a, image, runtime, .core);
        errdefer program.destroyUnreferenced();
        const driver = try start(a, program, instance);
        driver.storage().own_program = true;
        return driver;
    }

    /// The owning task supplies the authenticated capsule verifier. Content
    /// admission alone never installs a resident in the active owner.
    pub fn openCapsule(
        a: std.mem.Allocator,
        image: Content,
        runtime: ?*const kosmos.RuntimeArtifact,
        bytes: []const u8,
        verifier: kosmos.RuntimeCapsule.Verifier,
    ) !*Driver {
        var envelope = try kosmos.RuntimeCapsule.read(a, bytes);
        defer envelope.deinit();
        const program = try Program.openSelected(a, image, runtime, .core);
        errdefer program.destroyUnreferenced();
        const owner = try a.create(Storage);
        errdefer a.destroy(owner);
        owner.* = .{
            .parent = a,
            .program = program,
            .own_program = true,
            .resident = try kosmos.Resident.restoreCapsule(
                a,
                &program.storage().prepared,
                bytes,
                verifier,
            ),
            .live = true,
            .checkpoint = null,
            .capsule = null,
            .capsule_provenance = envelope.value.record.provenance,
            .segment_origin = null,
        };
        program.storage().residents += 1;
        return @ptrCast(owner);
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

    fn realization(self: *Driver) !kosmos.Realization {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        return owner.resident.realization();
    }
    fn snapshot(self: *Driver, a: std.mem.Allocator) ![]u8 {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        return owner.resident.checkpoint(a);
    }
    pub fn setStatistics(self: *Driver, statistics: ?*kosmos.Statistics) !void {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        try owner.resident.setStatistics(statistics);
    }
    pub fn runtimeBinding(self: *Driver) !kosmos.RuntimeCapsule.Binding {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        return owner.resident.runtimeBinding();
    }
    pub fn runtimeBytes(self: *Driver, a: std.mem.Allocator) ![]u8 {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        return owner.resident.runtimeBytes(a);
    }
    pub fn runtimeObservation(self: *Driver, a: std.mem.Allocator) !kosmos.RuntimeObservation {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        return owner.resident.runtimeObservation(a);
    }
    pub fn publishCapsule(
        self: *Driver,
        a: std.mem.Allocator,
        kind: kosmos.RuntimeCapsule.Kind,
        provenance: kosmos.RuntimeCapsule.Provenance,
    ) !*kosmos.CapsuleReceipt {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        return owner.resident.publishCapsule(a, kind, provenance);
    }
    pub fn realize(
        self: *Driver,
        expected: kosmos.RuntimeCapsule.Binding,
        selected: *const kosmos.RuntimeArtifact,
        provenance: kosmos.RuntimeCapsule.Provenance,
        publisher: kosmos.RuntimeCapsule.SwitchOwner,
    ) !kosmos.RuntimeCapsule.SwitchDecision {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        owner.segment_origin = null;
        const decision = try owner.resident.realize(expected, selected, provenance, publisher);
        if (decision == .committed) self.clearReceipt();
        return decision;
    }
    pub fn resolveRealization(
        self: *Driver,
        publisher: kosmos.RuntimeCapsule.SwitchOwner,
    ) !kosmos.RuntimeCapsule.SwitchDecision {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        owner.segment_origin = null;
        const decision = try owner.resident.resolveRealization(publisher);
        if (decision == .committed) self.clearReceipt();
        return decision;
    }
    fn clearReceipt(self: *Driver) void {
        const owner = self.storage();
        if (owner.checkpoint) |previous| previous.deinit();
        owner.checkpoint = null;
        if (owner.capsule) |previous| previous.deinit();
        owner.capsule = null;
        owner.capsule_provenance = null;
    }
    fn abandon(self: *Driver) !void {
        try self.retire();
        try self.destroy();
    }

    pub fn beginAdvance(self: *Driver, control: data.invocation.Control, guest_quantum: u64) !void {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        owner.segment_origin = null;
        try owner.resident.beginAdvance(control, guest_quantum);
        self.clearReceipt();
        owner.advancing = true;
        self.handoff(.{ .advance = .{ .control = control, .quantum = guest_quantum } });
    }

    pub fn pump(self: *Driver, base_quantum: u64) !kosmos.Session.Pump {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        owner.segment_origin = null;
        const result = try owner.resident.pump(base_quantum);
        self.clearReceipt();
        return result;
    }

    pub fn pumpCut(self: *Driver, base_quantum: u64) !bool {
        var progress = try self.pump(base_quantum);
        defer progress.deinit();
        if (progress == .suspended) return false;
        if (progress != .event or progress.event.value != .cut) return error.InvalidRuntimeProgress;
        return true;
    }

    /// Retain an owner receipt through durable publication and later eviction.
    /// Its bytes remain valid until the next successful mutation or retirement.
    pub fn retainCapsule(self: *Driver, provenance: kosmos.RuntimeCapsule.Provenance) ![]const u8 {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        const receipt = try owner.resident.publishCapsule(
            owner.parent,
            .outer_execution,
            provenance,
        );
        if (owner.capsule) |previous| previous.deinit();
        owner.capsule = receipt;
        owner.capsule_provenance = provenance;
        return receipt.bytes();
    }

    pub fn start(
        a: std.mem.Allocator,
        program: *Program,
        instance: data.invocation.Instance,
    ) !*Driver {
        return startPrepared(a, program, &program.storage().prepared, instance);
    }
    fn startReference(
        a: std.mem.Allocator,
        program: *Program,
        instance: data.invocation.Instance,
    ) !*Driver {
        return startPrepared(a, program, program.reference(), instance);
    }
    fn startPrepared(
        a: std.mem.Allocator,
        program: *Program,
        prepared: *const kosmos.Prepared,
        instance: data.invocation.Instance,
    ) !*Driver {
        const owner = try a.create(Storage);
        errdefer a.destroy(owner);
        owner.parent = a;
        owner.program = program;
        owner.own_program = false;
        const input = switch (instance) {
            .initial_args => |args| args,
            .state => |state| state,
        };
        owner.resident = switch (instance) {
            .initial_args => |args| try kosmos.Resident.start(a, prepared, args),
            .state => |state| try kosmos.Resident.restore(a, prepared, state),
        };
        program.storage().residents += 1;
        owner.live = true;
        owner.checkpoint = null;
        owner.capsule = null;
        owner.capsule_provenance = null;
        owner.advancing = false;
        owner.watch = unwatched;
        owner.segment_origin = .{
            .input = kosmos.RuntimeCapsule.reference(input),
            .image = program.storage().image,
            .runtime = prepared.runtime.identity,
            .initial = instance == .initial_args,
        };
        return @ptrCast(owner);
    }

    pub const Segment = struct {
        input: kosmos.RuntimeCapsule.Reference,
        image: kosmos.RuntimeCapsule.Reference,
        runtime: [32]u8,
        initial: bool,
        control: [32]u8,
        quantum: u64,
    };

    /// The outcome belongs to output. The checkpoint remains owned here until
    /// the next successful drive or retirement, including after storage fails.
    pub const Publication = struct {
        outcome: []u8,
        checkpoint: []const u8,
        trace: ?kosmos.RuntimeInstrumentation.Output = null,
        guest_work: u64 = 0,
        segment: ?Segment = null,
    };

    pub fn drive(
        self: *Driver,
        output: std.mem.Allocator,
        control: data.invocation.Control,
        quantum: u64,
    ) !Publication {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        const segment: ?Segment = if (owner.segment_origin) |origin| .{
            .input = origin.input,
            .image = origin.image,
            .runtime = origin.runtime,
            .initial = origin.initial,
            .control = recordDigest(data.invocation.Control, control),
            .quantum = quantum,
        } else null;
        var published = try owner.resident.publish(
            .{ .encoded = output },
            control,
            .{ .quantum = quantum, .checkpoint = .receipt },
        );
        const checkpoint = published.takeCheckpoint().?;
        self.clearReceipt();
        owner.checkpoint = checkpoint;
        if (owner.segment_origin) |*origin| {
            origin.input = capsuleReference(.of(checkpoint.bytes()));
            origin.initial = false;
        }
        const closes = owner.advancing;
        owner.advancing = false;
        self.handoff(.{ .publish = .{
            .handed = .{ .control = control, .quantum = quantum },
            .closes = closes,
            .checkpoint = checkpoint.bytes(),
            .outcome = published.outcome.encoded,
        } });
        return .{
            .outcome = published.outcome.encoded,
            .checkpoint = checkpoint.bytes(),
            .trace = published.trace,
            .guest_work = published.guest_work,
            .segment = segment,
        };
    }
    pub fn close(self: *Driver) !void {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        try owner.resident.close();
        self.clearReceipt();
        owner.live = false;
        owner.program.storage().residents -= 1;
        if (owner.own_program) try owner.program.close();
    }
    /// The task owner may call this only after publishing a checkpoint, or for
    /// an explicitly nondurable demo. A failure leaves the resident owned/live.
    pub fn retire(self: *Driver) !void {
        const owner = self.storage();
        if (!owner.live) return error.InvalidState;
        // A freshly restored outer operation has a durable source capsule but
        // no local receipt yet. Allocation failure leaves it live and retryable.
        if (owner.capsule == null and owner.capsule_provenance != null) _ = try self.retainCapsule(
            owner.capsule_provenance.?,
        );
        if (owner.capsule) |capsule| {
            try owner.resident.transferCapsule(capsule, .outer_execution);
            self.clearReceipt();
        } else if (owner.checkpoint) |checkpoint| {
            try owner.resident.transferCheckpoint(checkpoint);
            checkpoint.deinit();
            owner.checkpoint = null;
        } else {
            // A newly restored resident may be retired before its first drive.
            const state = try owner.resident.takeCheckpoint(owner.parent);
            owner.parent.free(state);
        }
        self.clearReceipt();
        owner.live = false;
        owner.program.storage().residents -= 1;
        if (owner.own_program) try owner.program.close();
    }
    /// Retired handles remain allocated until the enclosing owner drops them,
    /// allowing all ordinary operations after close to reject before access.
    pub fn destroy(self: *Driver) !void {
        const owner = self.storage();
        if (owner.live) return error.UnfinishedSession;
        owner.parent.destroy(owner);
    }
};

const RootsStorage = struct {
    parent: std.mem.Allocator,
    program: *Program,
    rooted: usize = 0,
    strict: bool = builtin.is_test,
    fallbacks: u64 = 0,
    observer: Observation = unobserved,
    pace: Pace = default_pace,
};

const Pace = if (watching) u64 else void;
const default_pace: Pace = if (watching) root_base_quantum else {};

const default_selection = if (builtin.is_test) test_selection else product_selection;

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
    image: []const u8,
    selection: ?kosmos.Realization,
) !Launched {
    const roots = try Roots.open(a, image, selection orelse default_selection);
    errdefer roots.close() catch |err| {
        std.debug.panic("unwitnessed roots close failed: {s}", .{@errorName(err)});
    };
    const witness = try a.create(WitnessStorage);
    witness.* = .{ .allocator = a, .roots = roots.storage() };
    return .{ .roots = roots, .witness = @ptrCast(witness) };
}

pub const Origin = enum { program, selected };
pub const Pending = struct { control: data.invocation.Control, quantum: u64, cut_ready: bool };
pub const Turned = struct { outcome: []u8, checkpoint: []const u8 };
pub const Suspension = struct {
    capsule: []const u8,
    control: data.invocation.Control,
    quantum: u64,
};
pub const Publisher = struct {
    context: *anyopaque,
    publish: *const fn (*anyopaque, []const u8, []const u8) kosmos.RuntimeCapsule.SwitchDecision,
};
pub const Status = struct { realization: kosmos.Realization, fallbacks: *const u64 };

pub const Roots = opaque {
    fn storage(self: *Roots) *RootsStorage {
        return @ptrCast(@alignCast(self));
    }

    fn open(a: std.mem.Allocator, image: []const u8, selection: kosmos.Realization) !*Roots {
        const selected = try admit(selection, builtin.is_test);
        const owner = try a.create(RootsStorage);
        errdefer a.destroy(owner);
        owner.* = .{ .parent = a, .program = try Program.open(a, image, selected) };
        return @ptrCast(owner);
    }
    pub fn openDefault(a: std.mem.Allocator, image: []const u8) !*Roots {
        return open(a, image, default_selection);
    }
    pub fn close(self: *Roots) !void {
        const owner = self.storage();
        if (owner.rooted != 0) return error.UnfinishedSession;
        try owner.program.close();
        owner.parent.destroy(owner);
    }
    pub fn origin(
        self: *Roots,
        image: kosmos.RuntimeCapsule.Reference,
        runtime: ?[32]u8,
    ) Origin {
        const program = self.storage().program;
        return originOf(program, image, runtime orelse program.packaged());
    }
    pub fn prepare(self: *Roots, a: std.mem.Allocator, image: []const u8) !kosmos.Prepared {
        return self.storage().program.prepare(a, image);
    }
    pub fn retainRuntime(self: *Roots) !kosmos.RuntimeArtifact {
        return self.storage().program.retainRuntime();
    }
    pub fn reference(
        self: *Roots,
        a: std.mem.Allocator,
        instance: data.invocation.Instance,
    ) !*Driver {
        return Driver.startReference(a, self.storage().program, instance);
    }
    pub fn start(
        self: *Roots,
        a: std.mem.Allocator,
        subject: [16]u8,
        instance: data.invocation.Instance,
    ) !*Root {
        const owner = try a.create(RootStorage);
        errdefer a.destroy(owner);
        const program = self.storage().program;
        const driver = try Driver.start(a, program, instance);
        return self.adopt(a, owner, driver, subject, originOf(
            program,
            program.storage().image,
            program.packaged(),
        ), instance);
    }
    pub fn startSelected(
        self: *Roots,
        a: std.mem.Allocator,
        subject: [16]u8,
        image: []const u8,
        instance: data.invocation.Instance,
        runtime: *const kosmos.RuntimeArtifact,
    ) !*Root {
        const owner = try a.create(RootStorage);
        errdefer a.destroy(owner);
        const program = self.storage().program;
        const derived =
            originOf(program, kosmos.RuntimeCapsule.reference(image), runtime.identity);
        const driver = switch (derived) {
            .program => try Driver.start(a, program, instance),
            .selected => try Driver.openSelected(a, image, instance, runtime),
        };
        return self.adopt(a, owner, driver, subject, derived, instance);
    }
    pub fn restore(
        self: *Roots,
        a: std.mem.Allocator,
        subject: [16]u8,
        image: []const u8,
        runtime: ?*const kosmos.RuntimeArtifact,
        bytes: []const u8,
        verifier: kosmos.RuntimeCapsule.Verifier,
        pending: Pending,
    ) !*Root {
        const derived = self.origin(
            kosmos.RuntimeCapsule.reference(image),
            if (runtime) |selected| selected.identity else null,
        );
        const owner = try a.create(RootStorage);
        errdefer a.destroy(owner);
        const owned = try a.dupe(u8, payload(pending.control));
        errdefer a.free(owned);
        const driver = try Driver.openCapsule(a, image, runtime, bytes, verifier);
        driver.storage().advancing = true;
        const root = self.adopt(a, owner, driver, subject, derived, null);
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
    ) *Root {
        owner.* = .{ .allocator = a, .roots = self.storage(), .driver = driver, .origin = derived };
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

const RootStorage = struct {
    allocator: std.mem.Allocator,
    roots: *RootsStorage,
    driver: *Driver,
    origin: Origin,
    core_episode: bool = false,
    turn: ?Turn = null,
};

pub const Root = opaque {
    fn storage(self: *Root) *RootStorage {
        return @ptrCast(@alignCast(self));
    }

    pub fn begin(self: *Root, turn: Request) !void {
        const owner = self.storage();
        if (owner.turn != null) return error.InvalidState;
        const owned = try owner.allocator.dupe(u8, payload(turn.control));
        owner.turn = .{
            .control = withPayload(turn.control, owned),
            .quantum = turn.quantum,
            .owned = owned,
            .phase = .requested,
        };
    }
    pub fn step(self: *Root, output: std.mem.Allocator) !?Turned {
        return self.drive(output, paceOf(self.storage().roots));
    }
    pub fn complete(self: *Root, output: std.mem.Allocator, turn: Request) !Turned {
        try self.begin(turn);
        const result = try self.drive(output, std.math.maxInt(u64)) orelse
            return error.UnfinishedTurn;
        return result;
    }
    fn drive(self: *Root, output: std.mem.Allocator, base_quantum: u64) !?Turned {
        const owner = self.storage();
        const current = owner.turn orelse return error.InvalidState;
        switch (current.phase) {
            .requested => if (owner.origin == .program) {
                try self.settle();
                const publication =
                    try owner.driver.drive(output, current.control, current.quantum);
                self.endTurn();
                return turned(publication);
            } else {
                try self.hand();
                return self.advance(output, base_quantum);
            },
            .advancing => return self.advance(output, base_quantum),
            .cut => return try self.publishCut(output),
        }
    }
    fn hand(self: *Root) !void {
        const owner = self.storage();
        const current = &owner.turn.?;
        try owner.driver.beginAdvance(current.control, current.quantum);
        current.phase = .advancing;
    }
    fn advance(self: *Root, output: std.mem.Allocator, base_quantum: u64) !?Turned {
        const owner = self.storage();
        if (!try owner.driver.pumpCut(base_quantum)) return null;
        owner.turn.?.phase = .cut;
        return try self.publishCut(output);
    }
    fn publishCut(self: *Root, output: std.mem.Allocator) !Turned {
        const owner = self.storage();
        const publication = try owner.driver.drive(output, .none, 0);
        self.endTurn();
        return turned(publication);
    }
    fn turned(publication: Driver.Publication) Turned {
        return .{ .outcome = publication.outcome, .checkpoint = publication.checkpoint };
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
    pub fn retainTurn(
        self: *Root,
        provenance: kosmos.RuntimeCapsule.Provenance,
    ) !Suspension {
        const owner = self.storage();
        const current = owner.turn orelse return error.InvalidState;
        if (current.phase == .requested) {
            try self.observeHome();
            owner.core_episode = true;
            if (owner.origin == .program) try self.rebase();
            try self.hand();
        }
        return .{
            .capsule = try owner.driver.retainCapsule(provenance),
            .control = current.control,
            .quantum = current.quantum,
        };
    }
    pub fn runtimeBytes(self: *Root, a: std.mem.Allocator) ![]u8 {
        const owner = self.storage();
        owner.core_episode = true;
        return owner.driver.runtimeBytes(a);
    }
    pub fn realize(
        self: *Root,
        selected: *const kosmos.RuntimeArtifact,
        provenance: kosmos.RuntimeCapsule.Provenance,
        publisher: Publisher,
    ) !kosmos.RuntimeCapsule.SwitchDecision {
        const owner = self.storage();
        owner.core_episode = true;
        if (owner.origin == .program) try self.rebase();
        var relay: Relay = .{ .publisher = publisher };
        const decision = try owner.driver.realize(
            try owner.driver.runtimeBinding(),
            selected,
            provenance,
            relay.owner(),
        );
        if (decision != .committed) return decision;
        const image = owner.driver.storage().program.storage().image;
        owner.origin = originOf(owner.roots.program, image, selected.identity);
        return decision;
    }
    fn rebase(self: *Root) !void {
        const owner = self.storage();
        const state = try owner.driver.snapshot(owner.allocator);
        defer owner.allocator.free(state);
        const program = owner.roots.program;
        const next = try Driver.startReference(owner.allocator, program, .{ .state = state });
        errdefer discard(next);
        next.storage().watch = owner.driver.storage().watch;
        try owner.driver.abandon();
        owner.driver = next;
    }
    fn settle(self: *Root) !void {
        const owner = self.storage();
        if (try owner.driver.realization() == homeOf(owner)) {
            owner.core_episode = false;
            return;
        }
        try self.observeHome();
        try self.rehome();
    }
    fn rehome(self: *Root) !void {
        const owner = self.storage();
        const state = try owner.driver.snapshot(owner.allocator);
        defer owner.allocator.free(state);
        const next = try Driver.start(owner.allocator, owner.roots.program, .{ .state = state });
        errdefer discard(next);
        next.storage().watch = owner.driver.storage().watch;
        try owner.driver.retire();
        try owner.driver.destroy();
        owner.driver = next;
        owner.core_episode = false;
    }
    fn observeHome(self: *Root) !void {
        const owner = self.storage();
        if (homeOf(owner) == .core or owner.core_episode) return;
        if (try owner.driver.realization() != .core) return;
        if (owner.roots.strict) return error.UndeclaredRealizationFallback;
        owner.roots.fallbacks += 1;
    }
    pub fn retire(self: *Root) !void {
        try self.observeHome();
        try self.storage().driver.retire();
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
};

fn originOf(program: *Program, image: kosmos.RuntimeCapsule.Reference, runtime: [32]u8) Origin {
    return if (program.packages(image, runtime)) .program else .selected;
}

fn homeOf(owner: *const RootStorage) kosmos.Realization {
    return switch (owner.origin) {
        .program => owner.roots.program.realization(),
        .selected => .core,
    };
}

fn paceOf(roots: *const RootsStorage) u64 {
    return if (comptime watching) roots.pace else root_base_quantum;
}

fn discard(driver: *Driver) void {
    driver.retire() catch |err| {
        std.debug.panic("unhomed driver retirement failed: {s}", .{@errorName(err)});
    };
    driver.destroy() catch |err| {
        std.debug.panic("unhomed driver destruction failed: {s}", .{@errorName(err)});
    };
}

const Relay = struct {
    publisher: Publisher,

    fn owner(self: *Relay) kosmos.RuntimeCapsule.SwitchOwner {
        return .{ .context = self, .publish = publish };
    }
    fn publish(
        context: *anyopaque,
        _: kosmos.RuntimeCapsule.Binding,
        source: []const u8,
        target: []const u8,
    ) kosmos.RuntimeCapsule.SwitchDecision {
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

    pub fn realization(self: *Witness) kosmos.Realization {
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
    pub fn rootRealization(_: *Witness, root: *Root) !kosmos.Realization {
        return root.storage().driver.realization();
    }
    pub fn driverRealization(_: *Witness, driver: *Driver) !kosmos.Realization {
        return driver.realization();
    }
    pub fn home(_: *Witness, root: *Root) kosmos.Realization {
        return homeOf(root.storage());
    }
    pub fn coreEpisode(_: *Witness, root: *Root) bool {
        return root.storage().core_episode;
    }
    pub fn setStatistics(_: *Witness, root: *Root, statistics: ?*kosmos.Statistics) !void {
        try root.storage().driver.setStatistics(statistics);
    }
    pub fn convertUndeclared(_: *Witness, root: *Root) !void {
        _ = try root.storage().driver.runtimeBinding();
    }
    pub fn finishCut(_: *Witness, root: *Root) !void {
        const owner = root.storage();
        if (owner.turn == null or owner.turn.?.phase != .advancing) return error.InvalidState;
        for (0..cut_pumps_max) |_| {
            if (try owner.driver.pumpCut(root_base_quantum)) {
                owner.turn.?.phase = .cut;
                return;
            }
        }
        return error.UnfinishedTurn;
    }
};

test "driver retains publication across failed drive and transfers without allocation" {
    const a = std.testing.allocator;
    // Historical yielding bytes identity, also exercised by Kosmos's public
    // large-state restoration tests. The original image is not recompiled.
    var image: [52]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &image,
        "41424c5f4250493303000000200000000000000001000001020a00000001000001000100" ++
            "00020000070100000000000000000000",
    );
    return image;
}

test "a drive's segment digests allocate nothing from the driver" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const driver = try Driver.open(a, .of(&image), .{ .initial_args = &.{ 1, 42 } });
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

test "driver retains publication across failed drive and transfers without allocation" {
    const a = std.testing.allocator;
    // Historical yielding bytes identity, also exercised by Kosmos's public
    // large-state restoration tests. The original image is not recompiled.
    const image = try yieldingImage();
    var failing = std.testing.FailingAllocator.init(a, .{});
    const driver = try Driver.open(
        failing.allocator(),
        .of(&image),
        .{ .initial_args = &.{ 1, 42 } },
    );
    defer driver.destroy() catch |err| {
        std.debug.panic("retired test driver destruction failed: {s}", .{@errorName(err)});
    };
    var statistics: kosmos.Statistics = .{};
    try driver.storage().resident.setStatistics(&statistics);
    const checkpoint = try expectInitialPublication(a, driver, &image);
    defer a.free(checkpoint);
    try std.testing.expectEqual(1, statistics.state_projections);
    const receipt = driver.storage().checkpoint.?;
    try std.testing.expectEqualSlices(u8, checkpoint, receipt.bytes());
    var no_output = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const origin = driver.storage().segment_origin.?;
    try std.testing.expectError(
        error.OutOfMemory,
        driver.drive(no_output.allocator(), .resume_yield, 256),
    );
    try std.testing.expectEqualDeep(origin, driver.storage().segment_origin.?);
    try std.testing.expectEqual(receipt, driver.storage().checkpoint.?);
    try std.testing.expectEqualSlices(u8, checkpoint, receipt.bytes());
    const continued = try driver.drive(a, .none, 0);
    defer a.free(continued.outcome);
    try std.testing.expectEqualDeep(
        kosmos.RuntimeCapsule.reference(checkpoint),
        continued.segment.?.input,
    );
    try std.testing.expect(!continued.segment.?.initial);
    try std.testing.expectEqual(@as(u64, 0), continued.segment.?.quantum);
    try std.testing.expectEqualDeep(
        kosmos.RuntimeCapsule.reference(continued.checkpoint),
        driver.storage().segment_origin.?.input,
    );
    const before = statistics.state_projections;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try driver.retire();
    try std.testing.expectEqual(before, statistics.state_projections);
    try std.testing.expectError(error.InvalidState, driver.drive(a, .none, 0));
    try expectRestoredPublication(a, &image, checkpoint);
}

fn expectInitialPublication(a: std.mem.Allocator, driver: *Driver, image: []const u8) ![]u8 {
    var frame = std.heap.ArenaAllocator.init(a);
    defer frame.deinit();
    const published = try driver.drive(frame.allocator(), .none, 256);
    const segment = published.segment.?;
    try std.testing.expectEqualDeep(
        kosmos.RuntimeCapsule.reference(&.{ 1, 42 }),
        segment.input,
    );
    try std.testing.expectEqualDeep(kosmos.RuntimeCapsule.reference(image), segment.image);
    try std.testing.expectEqual(
        driver.storage().program.storage().prepared.runtime.identity,
        segment.runtime,
    );
    try std.testing.expect(segment.initial);
    try std.testing.expectEqual(@as(u64, 256), segment.quantum);
    const encoded_control = try @import("protean_contracts").encodeOwned(
        data.invocation.Control,
        frame.allocator(),
        .none,
    );
    try std.testing.expectEqual(
        kosmos.RuntimeCapsule.reference(encoded_control).digest,
        segment.control,
    );
    var outcome = try data.invocation.decode(data.invocation.Outcome, a, published.outcome);
    defer outcome.deinit();
    try std.testing.expect(outcome.value == .yielded);
    return a.dupe(u8, published.checkpoint);
}

fn expectRestoredPublication(
    a: std.mem.Allocator,
    image: []const u8,
    checkpoint: []const u8,
) !void {
    const restored = try Driver.open(a, .of(image), .{ .state = checkpoint });
    defer restored.destroy() catch |err| {
        std.debug.panic("closed test driver destruction failed: {s}", .{@errorName(err)});
    };
    const complete = try restored.drive(a, .resume_yield, 256);
    defer a.free(complete.outcome);
    try std.testing.expectEqualDeep(
        kosmos.RuntimeCapsule.reference(checkpoint),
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
        kosmos.RuntimeCapsule.reference(encoded_control).digest,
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
    expected: kosmos.Realization,
) !void {
    const driver = try Driver.start(a, program, .{ .initial_args = &.{ 1, 42 } });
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
    for ([_]kosmos.Realization{ .core, .direct, .lockstep }) |selected| {
        const program = try Program.open(a, &image, selected);
        defer program.close() catch |err| {
            std.debug.panic("realization test program close failed: {s}", .{@errorName(err)});
        };
        try std.testing.expectEqual(selected, program.realization());
        try expectStartedRealization(a, program, selected);
    }
}

test "runtime-selected programs and drivers stay on the semantic core" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    const packaged = try Program.open(a, &image, .direct);
    defer packaged.close() catch |err| {
        std.debug.panic("builtin test program close failed: {s}", .{@errorName(err)});
    };
    var runtime = try packaged.retainRuntime();
    defer runtime.deinit();
    const selected = try Program.openSelected(a, &image, &runtime, .core);
    defer selected.close() catch |err| {
        std.debug.panic("selected test program close failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectEqual(.core, selected.realization());
    try expectStartedRealization(a, selected, .core);
    const driver = try Driver.openSelected(a, &image, .{ .initial_args = &.{ 1, 42 } }, &runtime);
    defer driver.destroy() catch |err| {
        std.debug.panic("selected test driver destruction failed: {s}", .{@errorName(err)});
    };
    defer driver.retire() catch |err| {
        std.debug.panic("selected test driver retirement failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectEqual(.core, try driver.realization());
}

test "hook-enabled runtimes keep builtin selections on the semantic core" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    for ([_]kosmos.Realization{ .direct, .lockstep }) |selected| {
        var prepared = try kosmos.Prepared.initRealization(a, &image, selected);
        defer prepared.deinit();
        select(&prepared);
        try std.testing.expectEqual(selected, prepared.realization);
        prepared.runtime.content.value.hooks = .{ .storage = true };
        select(&prepared);
        try std.testing.expectEqual(.core, prepared.realization);
        var owner: ProgramStorage = .{
            .parent = a,
            .prepared = prepared,
            .image = kosmos.RuntimeCapsule.reference(&image),
        };
        try expectStartedRealization(a, @ptrCast(&owner), .core);
        try std.testing.expectEqual(0, owner.residents);
    }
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
    const launched = try launch(a, &image, null);
    defer launched.close() catch |err| {
        std.debug.panic("default roots close failed: {s}", .{@errorName(err)});
    };
    try std.testing.expectEqual(test_selection, launched.witness.realization());
    for ([_]kosmos.Realization{ .core, .direct, .lockstep }) |selected| {
        const chosen = try launch(a, &image, selected);
        defer chosen.close() catch |err| {
            std.debug.panic("chosen roots close failed: {s}", .{@errorName(err)});
        };
        try std.testing.expectEqual(selected, chosen.witness.realization());
    }
    try std.testing.expectError(error.UnsupportedRealization, admit(.lockstep, false));
}

test "a root hands each request to the form its origin drives on every realization" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    var cuts: [6][2][32]u8 = undefined;
    for ([_]kosmos.Realization{ .core, .direct, .lockstep }, 0..) |selected, form| {
        const launched = try launch(a, &image, selected);
        defer launched.close() catch |err| {
            std.debug.panic("form roots close failed: {s}", .{@errorName(err)});
        };
        var packaged = try launched.roots.retainRuntime();
        defer packaged.deinit();
        var runtime = try foreignRuntime(a, &packaged);
        defer runtime.deinit();
        for ([_]Origin{ .program, .selected }, 0..) |origin, kind| {
            var log: HandoffLog = .{};
            launched.witness.observe(log.observer());
            const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
            const root = switch (origin) {
                .program => try launched.roots.start(a, @splat(7), instance),
                .selected => try launched.roots.startSelected(
                    a,
                    @splat(7),
                    &image,
                    instance,
                    &runtime,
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
            cuts[form * 2 + kind] = .{ digestBytes(turned.checkpoint), digestBytes(turned.outcome) };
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

fn foreignRuntime(
    a: std.mem.Allocator,
    packaged: *const kosmos.RuntimeArtifact,
) !kosmos.RuntimeArtifact {
    const compiled = try kosmos.RuntimeCompiler.compile(a, .{
        .horos_package = packaged.content.value.manifest.compiler.horos_package,
        .hooks = .{ .control = false, .storage = true },
    });
    defer a.free(compiled);
    const identity = kosmos.RuntimeCapsule.reference(compiled).digest;
    return kosmos.RuntimeArtifact.init(a, compiled, identity);
}

test "a root's origin follows its image and runtime wherever it is started restored or realized" {
    const a = std.testing.allocator;
    const image = try yieldingImage();
    for ([_]kosmos.Realization{ .core, .direct, .lockstep }) |selected| {
        const launched = try launch(a, &image, selected);
        defer launched.close() catch |err| {
            std.debug.panic("origin roots close failed: {s}", .{@errorName(err)});
        };
        var packaged = try launched.roots.retainRuntime();
        defer packaged.deinit();
        var foreign = try foreignRuntime(a, &packaged);
        defer foreign.deinit();
        const reference = kosmos.RuntimeCapsule.reference(&image);
        try std.testing.expectEqual(.program, launched.roots.origin(reference, null));
        try std.testing.expectEqual(.program, launched.roots.origin(reference, packaged.identity));
        const foreign_origin = launched.roots.origin(reference, foreign.identity);
        try std.testing.expectEqual(.selected, foreign_origin);
        const instance: data.invocation.Instance = .{ .initial_args = &.{ 1, 42 } };
        const root = try launched.roots.startSelected(a, @splat(7), &image, instance, &foreign);
        try std.testing.expectEqual(.selected, root.storage().origin);
        try std.testing.expectError(error.UnfinishedSession, launched.roots.close());
        var relay: Recorded = .{};
        const decision = try root.realize(&packaged, .{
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
        const started = try launched.roots.startSelected(a, @splat(8), &image, instance, &packaged);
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
    ) kosmos.RuntimeCapsule.SwitchDecision {
        const self: *Recorded = @ptrCast(@alignCast(context));
        self.decisions += 1;
        return .committed;
    }
};

fn digestBytes(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}
