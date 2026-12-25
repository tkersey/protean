const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const evaluator = @import("protean_evaluator");
const kosmos = @import("kosmos");
const state = @import("state.zig");
const occurrence = @import("occurrence.zig");
const storage = @import("store.zig");

pub const Form = enum { two_phase, publication };
pub const Policy = enum { other, both };
pub const Kind = std.meta.Tag(data.invocation.Control);

pub const guest_quantum: u64 = 256;

pub const Request = evaluator.Request;

pub const admission: Request = .{ .control = .none, .quantum = 0 };

pub fn request(control: data.invocation.Control, cancelling: bool) Request {
    return .{ .control = control, .quantum = guestQuantum(control, cancelling) };
}

fn guestQuantum(kind: Kind, cancelling: bool) u64 {
    return if (kind == .reply and cancelling) 0 else guest_quantum;
}

pub const Input = union(enum) { checkpoint: state.Reference, initial: []const u8 };

pub const Derived = struct {
    task: state.TaskId,
    execution_revision: u64,
    input: Input,
    kind: Kind,
    control: []const u8,
    cancelling: bool,
    admitted: bool,
    handed: []const u8,
    handed_quantum: u64,

    fn deinit(self: Derived, a: std.mem.Allocator) void {
        a.free(self.control);
        a.free(self.handed);
        switch (self.input) {
            .initial => |bytes| a.free(bytes),
            .checkpoint => {},
        }
    }

    pub fn expected(self: Derived, control: data.invocation.Control) Request {
        return if (self.admitted) admission else request(control, self.cancelling);
    }
};

pub const Recorded = struct {
    derived: Derived,
    form: Form,
    checkpoint: state.Digest,
    outcome: state.Digest,

    pub fn quantum(self: Recorded) u64 {
        if (self.derived.admitted) return admission.quantum;
        return guestQuantum(self.derived.kind, self.derived.cancelling);
    }

    pub fn handedAsDerived(self: Recorded) bool {
        return std.mem.eql(u8, self.derived.handed, self.derived.control) and
            self.derived.handed_quantum == self.quantum();
    }
};

pub const Omission = enum { unobserved_advance, uncommitted_input, no_turn_due };
pub const Underived = struct { task: state.TaskId, form: Form, omission: Omission };

pub const Recorder = struct {
    allocator: std.mem.Allocator,
    store: *storage.Store,
    turns: std.ArrayList(Recorded) = .empty,
    underived: std.ArrayList(Underived) = .empty,
    open: std.AutoArrayHashMapUnmanaged(state.TaskId, Derived) = .empty,
    started: std.AutoArrayHashMapUnmanaged(state.TaskId, []u8) = .empty,
    failure: ?anyerror = null,

    pub fn observer(self: *Recorder) evaluator.Observer {
        return .{ .context = self, .handoff = handoff };
    }

    fn handoff(context: *anyopaque, task: [16]u8, event: evaluator.Handoff) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.observe(task, event) catch |err| {
            if (self.failure == null) self.failure = err;
        };
    }

    fn observe(self: *Recorder, task: state.TaskId, event: evaluator.Handoff) !void {
        switch (event) {
            .start => |args| {
                try self.started.ensureUnusedCapacity(self.allocator, 1);
                const owned = try self.allocator.dupe(u8, args);
                const entry = self.started.getOrPutAssumeCapacity(task);
                if (entry.found_existing) self.allocator.free(entry.value_ptr.*);
                entry.value_ptr.* = owned;
            },
            .advance => |handed| {
                try self.open.ensureUnusedCapacity(self.allocator, 1);
                const derived = try self.derive(task, handed, .two_phase) orelse return;
                const entry = self.open.getOrPutAssumeCapacity(task);
                if (entry.found_existing) entry.value_ptr.deinit(self.allocator);
                entry.value_ptr.* = derived;
            },
            .publish => |published| {
                const handed = published.handed;
                if (published.closes) {
                    const found = self.open.fetchSwapRemove(task) orelse
                        return self.omit(task, .two_phase, .unobserved_advance);
                    return self.record(found.value, .two_phase, published);
                }
                if (self.open.fetchSwapRemove(task)) |stale| stale.value.deinit(self.allocator);
                const derived = try self.derive(task, handed, .publication) orelse return;
                return self.record(derived, .publication, published);
            },
        }
    }

    fn record(
        self: *Recorder,
        derived: Derived,
        form: Form,
        published: @FieldType(evaluator.Handoff, "publish"),
    ) !void {
        errdefer derived.deinit(self.allocator);
        try self.turns.append(self.allocator, .{
            .derived = derived,
            .form = form,
            .checkpoint = storage.digest(published.checkpoint),
            .outcome = storage.digest(published.outcome),
        });
    }

    fn omit(self: *Recorder, task: state.TaskId, form: Form, omission: Omission) !void {
        try self.underived.append(self.allocator, .{
            .task = task,
            .form = form,
            .omission = omission,
        });
    }

    fn derive(
        self: *Recorder,
        task: state.TaskId,
        handed: evaluator.Handed,
        form: Form,
    ) !?Derived {
        if (self.store.transaction) {
            try self.omit(task, form, .uncommitted_input);
            return null;
        }
        const a = self.allocator;
        if (self.started.fetchSwapRemove(task)) |started| {
            errdefer a.free(started.value);
            const control =
                try contracts.encodeOwned(data.invocation.Control, a, admission.control);
            errdefer a.free(control);
            return .{
                .task = task,
                .execution_revision = 0,
                .input = .{ .initial = started.value },
                .kind = std.meta.activeTag(admission.control),
                .control = control,
                .cancelling = false,
                .admitted = true,
                .handed = try contracts.encodeOwned(data.invocation.Control, a, handed.control),
                .handed_quantum = handed.quantum,
            };
        }
        var saved = try self.store.decodedTask(a, task);
        defer saved.deinit();
        const value = saved.value;
        const control = try dueControl(a, self.store, value) orelse {
            try self.omit(task, form, .no_turn_due);
            return null;
        };
        defer if (std.meta.activeTag(control) == .reply) a.free(control.reply);
        const encoded = try contracts.encodeOwned(data.invocation.Control, a, control);
        errdefer a.free(encoded);
        return .{
            .task = task,
            .execution_revision = value.execution_revision,
            .input = .{ .checkpoint = value.checkpoint },
            .kind = std.meta.activeTag(control),
            .control = encoded,
            .cancelling = value.cancellation != null and !value.cancellation_applied,
            .admitted = false,
            .handed = try contracts.encodeOwned(data.invocation.Control, a, handed.control),
            .handed_quantum = handed.quantum,
        };
    }

    pub fn clear(self: *Recorder) void {
        for (self.turns.items) |turn| turn.derived.deinit(self.allocator);
        self.turns.clearRetainingCapacity();
        self.underived.clearRetainingCapacity();
    }

    pub fn deinit(self: *Recorder) void {
        self.clear();
        self.turns.deinit(self.allocator);
        self.underived.deinit(self.allocator);
        for (self.open.values()) |derived| derived.deinit(self.allocator);
        self.open.deinit(self.allocator);
        for (self.started.values()) |args| self.allocator.free(args);
        self.started.deinit(self.allocator);
    }
};

fn dueControl(
    a: std.mem.Allocator,
    store: *storage.Store,
    value: state.Task,
) !?data.invocation.Control {
    if (value.terminal()) return null;
    const cancelling = value.cancellation != null and !value.cancellation_applied;
    const cancel: data.invocation.Control =
        if (cancelling) .{ .cancel = .{ .text = value.cancellation.?.bytes } } else .none;
    const current = value.current_occurrence orelse {
        if (cancelling) return cancel;
        return if (value.outcome_kind == .yielded) .resume_yield else .none;
    };
    const bytes = try store.recordBytes(a, "occurrence", current, value.id) orelse
        return error.MissingOccurrence;
    defer a.free(bytes);
    var pending = try contracts.decodeOwned(occurrence.Occurrence, a, bytes);
    defer pending.deinit();
    return switch (pending.value.state) {
        .settled_reply => |acquired| .{
            .reply = try store.acquiredObject(a, acquired.reply, null),
        },
        .ready, .awaiting, .not_sent => if (cancelling) cancel else null,
        .refused => {
            if (!cancelling) return null;
            const image = try store.object(a, value.checkpoint, null);
            defer a.free(image);
            var checkpoint = try data.state_image.decodeGraphBorrowed(a, image, .{});
            defer checkpoint.deinit();
            if (checkpoint.state.roots.exit != null) return null;
            return cancel;
        },
        .captured, .dispatching, .unknown, .admitted => null,
    };
}

pub const Cut = struct { checkpoint: state.Digest, outcome: state.Digest };
pub const Divergence = union(enum) {
    handed: Form,
    replayed: struct { form: Form, cut: Cut },
};

pub const Quanta = struct {
    turns: u64 = 0,
    full: u64 = 0,
    full_sensitive: u64 = 0,
    zero: u64 = 0,
    zero_sensitive: u64 = 0,

    pub fn add(self: *Quanta, other: Quanta) void {
        self.turns += other.turns;
        self.full += other.full;
        self.full_sensitive += other.full_sensitive;
        self.zero += other.zero;
        self.zero_sensitive += other.zero_sensitive;
    }
};

const Lane = struct { driver: ?*evaluator.Driver = null, last: state.Digest = @splat(0) };
const Key = struct { scope: u8, task: state.TaskId };

const replay_pumps_max: usize = 1 << 20;

pub const Replay = struct {
    allocator: std.mem.Allocator,
    host: *kosmos.Host,
    image: []const u8,
    core: *evaluator.Program,
    direct: *evaluator.Program,
    lanes: std.AutoArrayHashMapUnmanaged(Key, [2]Lane) = .empty,
    replayed: [2]u64 = .{ 0, 0 },
    restored: u64 = 0,
    quanta: Quanta = .{},

    pub fn init(a: std.mem.Allocator, image: storage.Content) !Replay {
        const owned: storage.Content = .{
            .bytes = try a.dupe(u8, image.bytes),
            .reference = image.reference,
        };
        errdefer a.free(owned.bytes);
        const host = try kosmos.Host.create(a, evaluator.host_capacities);
        errdefer destroyHost(host);
        const core = try evaluator.Program.open(a, host.package(), owned, .core);
        errdefer closeProgram(core);
        return .{
            .allocator = a,
            .host = host,
            .image = owned.bytes,
            .core = core,
            .direct = try evaluator.Program.open(a, host.package(), owned, .direct),
        };
    }

    pub fn deinit(self: *Replay) void {
        for (self.lanes.values()) |*lanes| for (lanes) |*lane| stop(lane);
        self.lanes.deinit(self.allocator);
        closeProgram(self.core);
        closeProgram(self.direct);
        destroyHost(self.host);
        self.allocator.free(self.image);
    }

    pub fn check(
        self: *Replay,
        scope: u8,
        turn: Recorded,
        store: *storage.Store,
        policy: Policy,
    ) !?Divergence {
        if (!turn.handedAsDerived()) return .{ .handed = turn.form };
        var control = try contracts.decodeOwned(
            data.invocation.Control,
            self.allocator,
            turn.derived.control,
        );
        defer control.deinit();
        const applied = turn.derived.expected(control.value);
        const entry = try self.lanes.getOrPut(self.allocator, .{
            .scope = scope,
            .task = turn.derived.task,
        });
        if (!entry.found_existing) entry.value_ptr.* = .{ .{}, .{} };
        for (std.enums.values(Form)) |form| {
            if (policy == .other and form == turn.form) continue;
            const lane = &entry.value_ptr[@backingInt(form)];
            const replayed = try self.drive(lane, form, turn, applied, store);
            self.replayed[@backingInt(form)] += 1;
            if (!contracts.eql(replayed, live(turn)))
                return .{ .replayed = .{ .form = form, .cut = replayed } };
        }
        return null;
    }

    pub fn measure(self: *Replay, turn: Recorded, store: *storage.Store) !void {
        var control = try contracts.decodeOwned(
            data.invocation.Control,
            self.allocator,
            turn.derived.control,
        );
        defer control.deinit();
        const applied = turn.derived.expected(control.value);
        const probe: Request = .{
            .control = applied.control,
            .quantum = if (applied.quantum == 0) guest_quantum else applied.quantum / 2,
        };
        var lane: Lane = .{};
        defer stop(&lane);
        const probed = try self.drive(&lane, .publication, turn, probe, store);
        const sensitive: u64 = @intFromBool(!contracts.eql(probed, live(turn)));
        self.quanta.turns += 1;
        if (applied.quantum == 0) {
            self.quanta.zero += 1;
            self.quanta.zero_sensitive += sensitive;
        } else {
            self.quanta.full += 1;
            self.quanta.full_sensitive += sensitive;
        }
    }

    fn drive(
        self: *Replay,
        lane: *Lane,
        form: Form,
        turn: Recorded,
        applied: Request,
        store: *storage.Store,
    ) !Cut {
        const recorded = turn.derived.input;
        const origin = switch (recorded) {
            .checkpoint => |reference| reference.digest,
            .initial => |args| storage.digest(args),
        };
        if (lane.driver == null or !contracts.eql(lane.last, origin)) {
            stop(lane);
            self.restored += 1;
            const program = switch (form) {
                .two_phase => self.core,
                .publication => self.direct,
            };
            lane.driver = self.open(program, recorded, store) catch |err| full: {
                if (kosmos.Scope.code(err) != error.RegistryFull) return err;
                for (self.lanes.values()) |*lanes| for (lanes) |*other| stop(other);
                break :full try self.open(program, recorded, store);
            };
        }
        const driver = lane.driver.?;
        lane.last = @splat(0);
        const publication = switch (form) {
            .two_phase => try twoPhase(self.allocator, driver, applied.control, applied.quantum),
            .publication => try driver.drive(self.allocator, applied.control, applied.quantum),
        };
        defer self.allocator.free(publication.outcome);
        lane.last = storage.digest(publication.checkpoint);
        return .{ .checkpoint = lane.last, .outcome = storage.digest(publication.outcome) };
    }
    fn open(
        self: *Replay,
        program: *evaluator.Program,
        recorded: Input,
        store: *storage.Store,
    ) !*evaluator.Driver {
        const input = switch (recorded) {
            .checkpoint => |reference| try store.object(self.allocator, reference, null),
            .initial => |args| return evaluator.Driver.start(
                self.allocator,
                program,
                .{ .initial_args = args },
                .reference,
            ),
        };
        defer self.allocator.free(input);
        return evaluator.Driver.start(self.allocator, program, .{ .state = input }, .reference);
    }
};

fn live(turn: Recorded) Cut {
    return .{ .checkpoint = turn.checkpoint, .outcome = turn.outcome };
}

fn stop(lane: *Lane) void {
    const driver = lane.driver orelse return;
    driver.discard() catch |err| {
        std.debug.panic("replay driver discard: {s}", .{@errorName(err)});
    };
    driver.destroy() catch |err| std.debug.panic("replay driver: {s}", .{@errorName(err)});
    lane.driver = null;
}

pub fn twoPhase(
    a: std.mem.Allocator,
    driver: *evaluator.Driver,
    control: data.invocation.Control,
    quantum: u64,
) !evaluator.Driver.Publication {
    switch (try driver.beginAdvance(control, quantum)) {
        .ok => {},
        .refused => |refused| return driver.failed(refused),
    }
    for (0..replay_pumps_max) |_| {
        switch (try driver.pumpCut(evaluator.root_base_quantum)) {
            .ok => |done| if (done) return driver.drive(a, .none, 0),
            .refused => |refused| return driver.failed(refused),
        }
    }
    return error.UnfinishedTurn;
}

fn destroyHost(host: *kosmos.Host) void {
    host.destroy() catch |err| std.debug.panic("replay host destroy: {s}", .{@errorName(err)});
}

fn closeProgram(program: *evaluator.Program) void {
    program.close() catch |err| std.debug.panic("replay program close: {s}", .{@errorName(err)});
}
