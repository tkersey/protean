const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const evaluator = @import("driver.zig");
const state = @import("state.zig");
const storage = @import("store.zig");

pub const Form = enum { two_phase, publication };
pub const Policy = enum { other, both };

pub const Turn = struct {
    task: state.TaskId,
    execution_revision: u64,
    input: state.Reference,
    control: data.invocation.Control,
    quantum: u64,
    form: Form,
    checkpoint: state.Digest,
    outcome: state.Digest,
};

pub const Observer = struct {
    context: *anyopaque,
    observe: *const fn (*anyopaque, Turn) anyerror!void,
};

pub const Recorded = struct {
    task: state.TaskId,
    execution_revision: u64,
    input: state.Reference,
    kind: std.meta.Tag(data.invocation.Control),
    control: []const u8,
    quantum: u64,
    form: Form,
    checkpoint: state.Digest,
    outcome: state.Digest,
};

pub const Recorder = struct {
    allocator: std.mem.Allocator,
    turns: std.ArrayList(Recorded) = .empty,

    pub fn observer(self: *Recorder) Observer {
        return .{ .context = self, .observe = observe };
    }

    fn observe(context: *anyopaque, turn: Turn) !void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        try self.turns.ensureUnusedCapacity(self.allocator, 1);
        const control =
            try contracts.encodeOwned(data.invocation.Control, self.allocator, turn.control);
        self.turns.appendAssumeCapacity(.{
            .task = turn.task,
            .execution_revision = turn.execution_revision,
            .input = turn.input,
            .kind = std.meta.activeTag(turn.control),
            .control = control,
            .quantum = turn.quantum,
            .form = turn.form,
            .checkpoint = turn.checkpoint,
            .outcome = turn.outcome,
        });
    }

    pub fn clear(self: *Recorder) void {
        for (self.turns.items) |turn| self.allocator.free(turn.control);
        self.turns.clearRetainingCapacity();
    }

    pub fn deinit(self: *Recorder) void {
        self.clear();
        self.turns.deinit(self.allocator);
    }
};

pub const Cut = struct { checkpoint: state.Digest, outcome: state.Digest };
pub const Divergence = struct { form: Form, replayed: Cut };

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
        const entry = try self.lanes.getOrPut(self.allocator, .{
            .scope = scope,
            .task = turn.task,
        });
        if (!entry.found_existing) entry.value_ptr.* = .{ .{}, .{} };
        for (std.enums.values(Form)) |form| {
            if (policy == .other and form == turn.form) continue;
            const lane = &entry.value_ptr[@backingInt(form)];
            const replayed = try self.drive(lane, form, turn, control.value, store);
            self.replayed[@backingInt(form)] += 1;
            const live: Cut = .{ .checkpoint = turn.checkpoint, .outcome = turn.outcome };
            if (!std.meta.eql(replayed, live)) return .{ .form = form, .replayed = replayed };
        }
        return null;
    }

    fn drive(
        self: *Replay,
        lane: *Lane,
        form: Form,
        turn: Recorded,
        control: data.invocation.Control,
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
            .two_phase => try twoPhase(self.allocator, driver, control, turn.quantum),
            .publication => try driver.drive(self.allocator, control, turn.quantum),
        };
        defer self.allocator.free(publication.outcome);
        lane.last = storage.digest(publication.checkpoint);
        return .{ .checkpoint = lane.last, .outcome = storage.digest(publication.outcome) };
    }
};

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
