const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const evaluator = @import("driver.zig");
const state = @import("state.zig");
const storage = @import("store.zig");

pub const Form = enum { two_phase, publication };
pub const Policy = enum { other, both };
pub const Kind = std.meta.Tag(data.invocation.Control);

pub const guest_quantum: u64 = 256;

pub const Request = struct { control: data.invocation.Control, quantum: u64 };

pub fn request(control: data.invocation.Control, cancelling: bool) Request {
    return .{ .control = control, .quantum = guestQuantum(control, cancelling) };
}

fn guestQuantum(kind: Kind, cancelling: bool) u64 {
    return if (kind == .reply and cancelling) 0 else guest_quantum;
}

fn carriedCancelling(kind: Kind, carried: u64) ?bool {
    for ([_]bool{ false, true }) |cancelling| {
        if (guestQuantum(kind, cancelling) == carried) return cancelling;
    }
    return null;
}

pub const Source = union(enum) { cancelling: bool, carried: u64 };

pub const Begun = struct {
    task: state.TaskId,
    execution_revision: u64,
    input: state.Reference,
    control: data.invocation.Control,
    source: Source,
};

pub const Published = struct {
    task: state.TaskId,
    execution_revision: u64,
    form: Form,
    checkpoint: state.Digest,
    outcome: state.Digest,
};

pub const Observer = struct {
    context: *anyopaque,
    begin: *const fn (*anyopaque, Begun) anyerror!void,
    publish: *const fn (*anyopaque, Published) anyerror!void,
};

pub const Recorded = struct {
    task: state.TaskId,
    execution_revision: u64,
    input: state.Reference,
    kind: Kind,
    control: []const u8,
    cancelling: bool,
    form: Form,
    checkpoint: state.Digest,
    outcome: state.Digest,

    pub fn quantum(self: Recorded) u64 {
        return guestQuantum(self.kind, self.cancelling);
    }
};

const Pending = struct {
    execution_revision: u64,
    input: state.Reference,
    kind: Kind,
    control: []const u8,
    cancelling: ?bool,
    carried: bool,
};

pub const Recorder = struct {
    allocator: std.mem.Allocator,
    turns: std.ArrayList(Recorded) = .empty,
    underived: std.ArrayList(Published) = .empty,
    pending: std.AutoArrayHashMapUnmanaged(state.TaskId, Pending) = .empty,

    pub fn observer(self: *Recorder) Observer {
        return .{ .context = self, .begin = begin, .publish = publish };
    }

    fn begin(context: *anyopaque, turn: Begun) !void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        const kind = std.meta.activeTag(turn.control);
        if (self.pending.get(turn.task)) |prior| {
            if (turn.source == .carried and !prior.carried and
                prior.execution_revision == turn.execution_revision) return;
        }
        const control =
            try contracts.encodeOwned(data.invocation.Control, self.allocator, turn.control);
        errdefer self.allocator.free(control);
        const entry = try self.pending.getOrPut(self.allocator, turn.task);
        if (entry.found_existing) self.allocator.free(entry.value_ptr.control);
        entry.value_ptr.* = .{
            .execution_revision = turn.execution_revision,
            .input = turn.input,
            .kind = kind,
            .control = control,
            .cancelling = switch (turn.source) {
                .cancelling => |cancelling| cancelling,
                .carried => |carried| carriedCancelling(kind, carried),
            },
            .carried = turn.source == .carried,
        };
    }

    fn publish(context: *anyopaque, turn: Published) !void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        try self.turns.ensureUnusedCapacity(self.allocator, 1);
        try self.underived.ensureUnusedCapacity(self.allocator, 1);
        const found = self.pending.fetchSwapRemove(turn.task) orelse
            return self.underived.appendAssumeCapacity(turn);
        const begun = found.value;
        if (begun.execution_revision != turn.execution_revision or begun.cancelling == null) {
            self.allocator.free(begun.control);
            return self.underived.appendAssumeCapacity(turn);
        }
        self.turns.appendAssumeCapacity(.{
            .task = turn.task,
            .execution_revision = turn.execution_revision,
            .input = begun.input,
            .kind = begun.kind,
            .control = begun.control,
            .cancelling = begun.cancelling.?,
            .form = turn.form,
            .checkpoint = turn.checkpoint,
            .outcome = turn.outcome,
        });
    }

    pub fn clear(self: *Recorder) void {
        for (self.turns.items) |turn| self.allocator.free(turn.control);
        self.turns.clearRetainingCapacity();
        self.underived.clearRetainingCapacity();
    }

    pub fn deinit(self: *Recorder) void {
        self.clear();
        self.turns.deinit(self.allocator);
        self.underived.deinit(self.allocator);
        for (self.pending.values()) |pending| self.allocator.free(pending.control);
        self.pending.deinit(self.allocator);
    }
};

pub const Cut = struct { checkpoint: state.Digest, outcome: state.Digest };
pub const Divergence = struct { form: Form, replayed: Cut };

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

pub const turn_pumps_max: usize = 1 << 20;

pub const Replay = struct {
    allocator: std.mem.Allocator,
    image: []const u8,
    core: *evaluator.Program,
    direct: *evaluator.Program,
    lanes: std.AutoArrayHashMapUnmanaged(Key, [2]Lane) = .empty,
    replayed: [2]u64 = .{ 0, 0 },
    restored: u64 = 0,
    quanta: Quanta = .{},

    pub fn init(a: std.mem.Allocator, image: []const u8) !Replay {
        const owned = try a.dupe(u8, image);
        errdefer a.free(owned);
        const core = try evaluator.Program.open(a, owned, .core);
        errdefer closeProgram(core);
        return .{
            .allocator = a,
            .image = owned,
            .core = core,
            .direct = try evaluator.Program.open(a, owned, .direct),
        };
    }

    pub fn deinit(self: *Replay) void {
        for (self.lanes.values()) |*lanes| for (lanes) |*lane| stop(lane);
        self.lanes.deinit(self.allocator);
        closeProgram(self.core);
        closeProgram(self.direct);
        self.allocator.free(self.image);
    }

    pub fn check(
        self: *Replay,
        scope: u8,
        turn: Recorded,
        store: *storage.Store,
        policy: Policy,
    ) !?Divergence {
        var control =
            try contracts.decodeOwned(data.invocation.Control, self.allocator, turn.control);
        defer control.deinit();
        const applied = request(control.value, turn.cancelling);
        const entry = try self.lanes.getOrPut(self.allocator, .{
            .scope = scope,
            .task = turn.task,
        });
        if (!entry.found_existing) entry.value_ptr.* = .{ .{}, .{} };
        for (std.enums.values(Form)) |form| {
            if (policy == .other and form == turn.form) continue;
            const lane = &entry.value_ptr[@backingInt(form)];
            const replayed = try self.drive(lane, form, turn, applied, store);
            self.replayed[@backingInt(form)] += 1;
            if (!std.meta.eql(replayed, live(turn))) return .{ .form = form, .replayed = replayed };
        }
        return null;
    }

    pub fn measure(self: *Replay, turn: Recorded, store: *storage.Store) !void {
        var control =
            try contracts.decodeOwned(data.invocation.Control, self.allocator, turn.control);
        defer control.deinit();
        const applied = request(control.value, turn.cancelling);
        const probe: Request = .{
            .control = applied.control,
            .quantum = if (applied.quantum == 0) guest_quantum else applied.quantum / 2,
        };
        var lane: Lane = .{};
        defer stop(&lane);
        const probed = try self.drive(&lane, .publication, turn, probe, store);
        const sensitive: u64 = @intFromBool(!std.meta.eql(probed, live(turn)));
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
        if (lane.driver == null or !std.meta.eql(lane.last, turn.input.digest)) {
            stop(lane);
            self.restored += 1;
            const input = try store.object(self.allocator, turn.input, null);
            defer self.allocator.free(input);
            const program = switch (form) {
                .two_phase => self.core,
                .publication => self.direct,
            };
            lane.driver = try evaluator.Driver.start(self.allocator, program, .{ .state = input });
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
};

fn live(turn: Recorded) Cut {
    return .{ .checkpoint = turn.checkpoint, .outcome = turn.outcome };
}

fn stop(lane: *Lane) void {
    const driver = lane.driver orelse return;
    lane.driver = null;
    driver.retire() catch |retired| {
        driver.close() catch |closed| std.debug.panic(
            "replay driver retire: {s}, close: {s}",
            .{ @errorName(retired), @errorName(closed) },
        );
    };
    driver.destroy() catch |err| std.debug.panic("replay driver: {s}", .{@errorName(err)});
}

pub fn twoPhase(
    a: std.mem.Allocator,
    driver: *evaluator.Driver,
    control: data.invocation.Control,
    quantum: u64,
) !evaluator.Driver.Publication {
    try driver.beginAdvance(control, quantum);
    for (0..turn_pumps_max) |_| {
        if (try driver.pumpCut(evaluator.root_base_quantum)) return driver.drive(a, .none, 0);
    }
    return error.UnfinishedTurn;
}

fn closeProgram(program: *evaluator.Program) void {
    program.close() catch |err| std.debug.panic("replay program close: {s}", .{@errorName(err)});
}
