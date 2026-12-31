const std = @import("std");

pub const Tape = struct {
    seed: u64,
    random: std.Random.SplitMix64,
    choices: [512]u8 = undefined,
    widths: [512]u8 = undefined,
    used: usize = 0,
    fixed: usize = 0,
    exhaustive: bool = false,

    pub fn init(seed: u64) Tape {
        return .{ .seed = seed, .random = .init(seed) };
    }

    pub fn replay(prefix: []const u8) Tape {
        var tape = init(0);
        @memcpy(tape.choices[0..prefix.len], prefix);
        tape.fixed = prefix.len;
        tape.exhaustive = true;
        return tape;
    }

    pub fn choose(self: *Tape, alternatives: usize) !usize {
        std.debug.assert(alternatives > 0 and alternatives <= 255);
        const i = self.used;
        if (i >= self.choices.len) return error.TapeFull;
        self.used += 1;
        self.widths[i] = @intCast(alternatives);
        if (i >= self.fixed) {
            const draw = if (self.exhaustive) 0 else self.random.next();
            self.choices[i] = @intCast(draw % alternatives);
        }
        if (self.choices[i] >= alternatives) return error.InvalidChoice;
        return self.choices[i];
    }

    pub fn next(self: *Tape) bool {
        std.debug.assert(self.exhaustive);
        var i = self.used;
        while (i > 0) {
            i -= 1;
            if (self.choices[i] + 1 < self.widths[i]) {
                self.choices[i] += 1;
                self.fixed = i + 1;
                self.used = 0;
                return true;
            }
        }
        return false;
    }

    pub fn report(self: *const Tape) void {
        std.debug.print("lifecycle seed={d} choices={x} widths={x}\n", .{
            self.seed, self.choices[0..self.used], self.widths[0..self.used],
        });
    }
};

pub const Family = enum {
    owner,
    placement,
    workspace,
    queue,
    realization,
    joint,
    accounting,
    root_cancel,
    held_cancel,
    restart_cancel,
    shutdown_cancel,
    guest,
    preview,
    cuts,
    ordinary,
    resumption,
    ping,
    membership,
    conversion,
};

pub const Guest = enum {
    waiting,
    granted,
    resumed,
    unsent,
    uncertain,
    refusing,
    captured,
    disposed,
    delivered,

    pub const Action = enum {
        grant,
        advance,
        cancel,
        park,
        reopen,
        replay,
        unsent,
        unknown,
        refuse,
        answer,
        confirm_unsent,
        recover,
        dispose,
        deliver,
    };

    const Edge = struct {
        action: Guest.Action,
        next: Guest,
        acknowledges_cancel: bool = false,
    };
    const grant = Edge{ .action = .grant, .next = .granted };
    const advance = Edge{ .action = .advance, .next = .waiting };
    const cancel = Edge{ .action = .cancel, .next = .waiting };
    const deliver = Edge{ .action = .deliver, .next = .delivered };

    fn edges(self: Guest) []const Edge {
        return switch (self) {
            .waiting => &.{
                grant, advance, cancel, .{ .action = .park, .next = .waiting },
            },
            .unsent => &.{ grant, advance, cancel, .{ .action = .park, .next = .unsent } },
            .granted, .resumed => &.{
                .{ .action = .answer, .next = .captured },
                .{ .action = .unsent, .next = .unsent },
                .{ .action = .unknown, .next = .uncertain },
                .{ .action = .refuse, .next = .refusing },
                advance,
                cancel,
                .{ .action = .park, .next = .waiting },
            },
            .uncertain => &.{
                .{ .action = .recover, .next = .captured },
                .{ .action = .confirm_unsent, .next = .unsent },
            },
            .refusing => &.{.{ .action = .dispose, .next = .disposed }},
            .captured, .disposed => &.{deliver},
            .delivered => &.{},
        };
    }

    pub fn step(self: Guest, tape: ?*Tape, has_receipt: bool) !Edge {
        const choices = self.edges();
        if (choices.len == 0) return error.AlreadyDelivered;
        const input = tape orelse return choices[0];
        const i = try input.choose(choices.len + 1 + @as(usize, @intFromBool(has_receipt)));
        if (i < choices.len) {
            const edge = choices[i];
            if (self == .resumed and (edge.action == .advance or edge.action == .unsent))
                return .{ .action = edge.action, .next = .waiting, .acknowledges_cancel = true };
            return edge;
        }
        if (i == choices.len) return .{
            .action = .reopen,
            .next = if (self == .granted) .resumed else self,
        };
        return .{ .action = .replay, .next = self };
    }

    comptime {
        for (std.enums.values(Guest)) |start| {
            var state = start;
            for (std.enums.values(Guest)) |_| {
                if (state == .delivered) break;
                state = state.edges()[0].next;
            } else @compileError("guest cannot finish under continued service");
        }
    }
};

pub fn reopen(service: anytype, a: std.mem.Allocator, task: [16]u8, count: usize) !void {
    for (0..count) |_| {
        const parent = (try service.task(a, task)).value;
        const op = try std.fmt.allocPrint(a, "reopen-{d}", .{parent.revision});
        _ = try service.resumeTask(a, op, task, parent.revision);
    }
}

pub fn cancelRecordedWork(
    service: anytype,
    a: std.mem.Allocator,
    before: anytype,
    probe: anytype,
) !void {
    try std.testing.expect(before.cut.?.class == null and before.cut.?.reopens != 0);
    try std.testing.expect(before.outer_operation == null);
    _ = try service.workspaceControl(
        a,
        "cancel-recorded",
        before.task,
        before.id,
        before.execution_revision,
        before.control_revision,
        .{ .cancel = .{ .bytes = "stop" } },
    );
    const queued = (try service.workspaceWork(a, before.task, before.id)).value;
    try std.testing.expect(queued.cancellation != null and !queued.cancellation_applied);
    try std.testing.expect(queued.cut == null and queued.guard == null);
    try std.testing.expectEqual(before.execution_revision + 1, queued.execution_revision);
    try std.testing.expectEqual(before.control_revision + 1, queued.control_revision);
    try std.testing.expectEqualDeep(before.checkpoint, queued.checkpoint);
    try std.testing.expect(queued.floor.? >= (before.floor orelse 0));
    try retryCancelledWork(service, a, queued, before.guard != null, false, probe);
}

pub fn retryCancelledWork(
    service: anytype,
    a: std.mem.Allocator,
    queued: anytype,
    guarded: bool,
    repeat: bool,
    probe: anytype,
) !void {
    defer probe.* = .{};
    try service.validateWorkspace(a, queued.task);
    probe.* = .{
        .err = error.Busy,
        .site = if (!guarded) .publish else .advance,
        .times = 1,
    };
    _ = try service.workspaceControl(
        a,
        "advance-cancel",
        queued.task,
        queued.id,
        queued.execution_revision,
        queued.control_revision,
        if (repeat) .{ .cancel = .{ .bytes = "stop" } } else .advance,
    );
    try std.testing.expectEqual(1, probe.fired);
    probe.* = .{};
    const refused = (try service.workspaceWork(a, queued.task, queued.id)).value;
    const cut = refused.cut orelse return error.MissingRefusal;
    try std.testing.expect(cut.cancel and cut.reopens == 0);
    try reopen(service, a, queued.task, 1);
    const resumed = (try service.workspaceWork(a, queued.task, queued.id)).value;
    try std.testing.expectEqual(1, resumed.cut.?.reopens);
    try std.testing.expect(resumed.blocker != .publication_refused);
    try service.validateWorkspace(a, queued.task);
}

fn exercise(
    comptime walk: anytype,
    family: Family,
    steps: u8,
    tape: *Tape,
    trace: bool,
) !void {
    errdefer {
        std.debug.print("history {s} depth={d} ", .{ @tagName(family), steps });
        tape.report();
    }
    try walk(tape, steps);
    if (tape.used < tape.fixed) return error.UnusedChoices;
    if (trace) tape.report();
}

pub fn check(
    comptime walk: anytype,
    family: Family,
    steps: u8,
    seeds: []const u64,
) !void {
    for (seeds) |seed| {
        var tape = Tape.init(seed);
        try exercise(walk, family, steps, &tape, false);
    }
    const setting = std.c.getenv("PROTEAN_HISTORY") orelse return;
    var parts = std.mem.splitScalar(u8, std.mem.span(setting), ',');
    const target = std.meta.stringToEnum(Family, parts.first()) orelse return error.UnknownFamily;
    const depth = try std.fmt.parseInt(u8, parts.next() orelse return error.MissingSteps, 10);
    const plan = parts.next() orelse return error.MissingPlan;
    if (parts.next() != null) return error.ExtraArguments;
    if (target != family) return;
    if (std.mem.eql(u8, plan, "cover")) {
        if (family != .owner) return error.UnknownPlan;
        return OwnerCover.run(walk, depth);
    }
    if (std.mem.eql(u8, plan, "all")) {
        if (depth > 2) return error.ExhaustiveDepth;
        var tape = Tape.replay(&.{});
        var more = true;
        while (more) {
            try exercise(walk, family, depth, &tape, true);
            more = tape.next();
        }
    } else if (std.mem.startsWith(u8, plan, "x")) {
        var bytes: [512]u8 = undefined;
        const prefix = try std.fmt.hexToBytes(&bytes, plan[1..]);
        var tape = Tape.replay(prefix);
        try exercise(walk, family, depth, &tape, true);
    } else {
        var tape = Tape.init(try std.fmt.parseInt(u64, plan, 10));
        try exercise(walk, family, depth, &tape, true);
    }
}

pub const Action = enum {
    reopen,
    submit,
    refuse_task,
    exhaust_task,
    fail_commit,
    start,
    refuse_work,
    exhaust_work,
    defer_start,
    advance,
    defer_turn,
    cancel,
    defer_cancel,
    conflict,
};

pub const Model = struct {
    task: bool = false,
    work: enum { absent, initial, yielded, asked, cancelling, cancelled } = .absent,
    deferred: bool = false,
    revision: u64 = 0,

    pub fn select(self: Model, tape: *Tape) !Action {
        const fixed = [_]Action{ .reopen, .submit, .start };
        const root = if (self.task)
            &[_]Action{.conflict}
        else
            &[_]Action{ .refuse_task, .exhaust_task, .fail_commit };
        const child: []const Action = switch (self.work) {
            .absent => &.{ .refuse_work, .exhaust_work, .defer_start },
            .initial, .yielded => &.{ .advance, .defer_turn },
            .asked => &.{ .cancel, .defer_cancel },
            .cancelling => &.{.advance},
            .cancelled => &.{},
        };
        const index = try tape.choose(fixed.len + root.len + child.len);
        if (index < fixed.len) return fixed[index];
        const offset = index - fixed.len;
        if (offset < root.len) return root[offset];
        return child[offset - root.len];
    }

    pub fn completed(self: *Model, action: Action) void {
        switch (action) {
            .submit => self.task = true,
            .start, .defer_start => if (self.work == .absent) {
                self.deferred = action == .defer_start;
                self.work = if (self.deferred) .initial else .yielded;
                self.revision = 1;
            },
            .defer_turn => self.deferred = true,
            .defer_cancel => {
                self.work = .cancelling;
                self.deferred = true;
            },
            .advance, .cancel => {
                self.work = switch (self.work) {
                    .initial => .yielded,
                    .yielded => .asked,
                    .asked, .cancelling => .cancelled,
                    .absent, .cancelled => unreachable,
                };
                self.revision += 1;
                self.deferred = false;
            },
            .conflict, .reopen, .refuse_task, .exhaust_task, .fail_commit => {},
            .refuse_work, .exhaust_work => {},
        }
    }
};

const OwnerCover = struct {
    const Edge = struct { before: Model, action: Action };
    const Path = struct {
        choices: [255]u8 = undefined,
        len: u8 = 0,
    };
    const Walk = struct { path: Path = .{}, model: Model = .{} };

    covered: std.AutoHashMapUnmanaged(Edge, void) = .empty,

    fn extend(self: *OwnerCover, start: Walk, limit: u8) !?Walk {
        const a = std.testing.allocator;
        var queue: std.AutoArrayHashMapUnmanaged(Model, Path) = .empty;
        defer queue.deinit(a);
        try queue.put(a, start.model, start.path);
        var i: usize = 0;
        while (i < queue.count()) : (i += 1) {
            const before = queue.keys()[i];
            const prefix = queue.values()[i];
            if (prefix.len == limit) continue;
            var tape = Tape.replay(&.{});
            var more = true;
            var candidate: ?Walk = null;
            var edge: Edge = undefined;
            while (more) {
                const action = try before.select(&tape);
                try std.testing.expectEqual(1, tape.used);
                var walk: Walk = .{ .path = prefix, .model = before };
                walk.path.choices[prefix.len] = tape.choices[0];
                walk.path.len += 1;
                walk.model.completed(action);
                const key: Edge = .{ .before = before, .action = action };
                if (!self.covered.contains(key)) {
                    edge = key;
                    candidate = walk;
                    if (queue.getIndex(walk.model) == i) break;
                } else _ = try queue.getOrPutValue(a, walk.model, walk.path);
                more = tape.next();
            }
            if (candidate) |walk| {
                try self.covered.putNoClobber(a, edge, {});
                return walk;
            }
        }
        return null;
    }

    fn run(comptime walk: anytype, limit: u8) !void {
        if (limit == 0) return error.MissingSteps;
        var suite: OwnerCover = .{};
        defer suite.covered.deinit(std.testing.allocator);
        var next = try suite.extend(.{}, limit);
        while (next) |start| {
            var route = start;
            while (try suite.extend(route, limit)) |longer| route = longer;
            var tape = Tape.replay(route.path.choices[0..route.path.len]);
            try exercise(walk, .owner, route.path.len, &tape, true);
            next = try suite.extend(.{}, limit);
        }
        std.debug.print("owner transitions={d}\n", .{suite.covered.count()});
    }
};
