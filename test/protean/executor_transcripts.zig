const std = @import("std");
const builtin = @import("builtin");
const kosmos = @import("kosmos");
const horos = @import("horos");
const evaluator = @import("protean_launch");
const law_options = @import("law_options");
const History = @import("lifecycle_history.zig");

const protocol = horos.data.invocation;
const Origin = evaluator.Origin;

const forms = [_]evaluator.Realization{ .core, .direct, .lockstep };
const walk_ops_max = 12;
const finish_steps_max: usize = 1 << 16;
const small_pace: u64 = 512;
const large_pace: u64 = evaluator.root_base_quantum;
const quanta = [_]u64{ 0, 1, 256 };
const fault_indices = 4;
const failures_reported = 16;
const Plan = struct { exhaustive_ops: usize, seeded: u32 };
const backend_plan: Plan = if (builtin.zig_backend == .stage2_llvm)
    .{ .exhaustive_ops = 3, .seeded = 768 }
else
    .{ .exhaustive_ops = 2, .seeded = 64 };

const yielding_image = blk: {
    @setEvalBranchQuota(10_000);
    var image: [52]u8 = undefined;
    _ = std.fmt.hexToBytes(
        &image,
        "41424c5f4250493303000000200000000000000001000001020a00000001000001000100" ++
            "00020000070100000000000000000000",
    ) catch |err| @compileError(@errorName(err));
    break :blk image;
};
const start_args: []const u8 = &.{ 1, 42 };

const ControlKind = enum(u8) { none, resume_yield, reply, cancel };
const Request = struct {
    control: ControlKind,
    quantum: u8,

    fn value(self: Request) evaluator.Request {
        return .{ .control = switch (self.control) {
            .none => .none,
            .resume_yield => .resume_yield,
            .reply => .{ .reply = "x" },
            .cancel => .{ .cancel = .{ .text = "stop" } },
        }, .quantum = quanta[self.quantum] };
    }
};
const Fault = union(enum) { none, output: u8, root: u8 };
const Runtime = enum(u8) { packaged, foreign };
const Decision = enum(u8) { committed, rejected };

const Op = union(enum) {
    start: Origin,
    restore,
    begin: Request,
    step: Fault,
    complete: struct { request: Request, fault: Fault },
    retain,
    runtime,
    realize: struct { runtime: Runtime, decision: Decision },
    awaiting,
    reload,
    close,
    retire,

    fn fault(self: Op) Fault {
        return switch (self) {
            .step => |value| value,
            .complete => |value| value.fault,
            else => .none,
        };
    }
    fn stripped(self: Op) Op {
        return switch (self) {
            .step => .{ .step = .none },
            .complete => |value| .{ .complete = .{ .request = value.request, .fault = .none } },
            else => self,
        };
    }
    fn print(self: Op) void {
        switch (self) {
            .start => |origin| std.debug.print("start({s})", .{@tagName(origin)}),
            .begin => |request| printRequest("begin", request, .none),
            .step => |value| {
                std.debug.print("step(", .{});
                printFault(value);
                std.debug.print(")", .{});
            },
            .complete => |value| printRequest("complete", value.request, value.fault),
            .realize => |value| std.debug.print("realize({s},{s})", .{
                @tagName(value.runtime),
                @tagName(value.decision),
            }),
            else => std.debug.print("{s}", .{@tagName(self)}),
        }
    }
};

fn printRequest(name: []const u8, request: Request, fault: Fault) void {
    std.debug.print("{s}({s},{d}", .{ name, @tagName(request.control), quanta[request.quantum] });
    if (fault != .none) {
        std.debug.print(",", .{});
        printFault(fault);
    }
    std.debug.print(")", .{});
}

fn printFault(fault: Fault) void {
    switch (fault) {
        .none => std.debug.print("none", .{}),
        .output => |index| std.debug.print("out{d}", .{index}),
        .root => |index| std.debug.print("root{d}", .{index}),
    }
}

const alphabet = blk: {
    @setEvalBranchQuota(100_000);
    var ops: []const Op = &.{};
    for ([_]Origin{ .program, .selected }) |origin| ops = ops ++ [_]Op{.{ .start = origin }};
    ops = ops ++ [_]Op{.restore};
    for (representative_requests) |request| ops = ops ++ [_]Op{.{ .begin = request }};
    for (faults) |fault| ops = ops ++ [_]Op{.{ .step = fault }};
    for (representative_requests) |request| {
        ops = ops ++ [_]Op{.{ .complete = .{ .request = request, .fault = .none } }};
    }
    for ([_]Fault{ .{ .output = 0 }, .{ .output = 1 }, .{ .root = 0 }, .{ .root = 1 } }) |fault| {
        const request = representative_requests[2];
        ops = ops ++ [_]Op{.{ .complete = .{ .request = request, .fault = fault } }};
    }
    ops = ops ++ [_]Op{ .retain, .runtime };
    for (std.enums.values(Runtime)) |runtime| for (std.enums.values(Decision)) |decision| {
        ops = ops ++ [_]Op{.{ .realize = .{ .runtime = runtime, .decision = decision } }};
    };
    ops = ops ++ [_]Op{ .awaiting, .reload, .close, .retire };
    break :blk ops[0..ops.len].*;
};

const representative_requests = [_]Request{
    .{ .control = .none, .quantum = 0 },
    .{ .control = .none, .quantum = 1 },
    .{ .control = .none, .quantum = 2 },
    .{ .control = .resume_yield, .quantum = 2 },
    .{ .control = .reply, .quantum = 2 },
    .{ .control = .cancel, .quantum = 0 },
};

const requests = blk: {
    var values: [4 * quanta.len]Request = undefined;
    for (std.enums.values(ControlKind), 0..) |control, c| {
        for (0..quanta.len) |q| values[c * quanta.len + q] = .{
            .control = control,
            .quantum = @intCast(q),
        };
    }
    break :blk values;
};

const faults = blk: {
    var values: [1 + 2 * fault_indices]Fault = undefined;
    values[0] = .none;
    for (0..fault_indices) |index| {
        values[1 + index] = .{ .output = @intCast(index) };
        values[1 + fault_indices + index] = .{ .root = @intCast(index) };
    }
    break :blk values;
};

const pinned = [_][]const Op{
    &.{ .{ .start = .program }, .{ .begin = req(.none, 0) }, .{ .step = .none } },
    &.{ .{ .start = .program }, complete(.cancel, 256, .none), complete(.none, 0, .none) },
    &.{
        .{ .start = .program },
        complete(.none, 256, .none),
        .retain,
        complete(.resume_yield, 1, .{ .root = 3 }),
        complete(.none, 256, .{ .output = 1 }),
    },
    &.{
        .{ .start = .program },
        complete(.none, 256, .{ .output = 0 }),
        .{ .realize = .{ .runtime = .foreign, .decision = .committed } },
        .{ .step = .{ .output = 0 } },
        .awaiting,
    },
    &.{
        .{ .start = .selected },
        .{ .step = .{ .root = 1 } },
        .{ .step = .{ .output = 0 } },
        .{ .begin = req(.none, 0) },
        .{ .realize = .{ .runtime = .foreign, .decision = .rejected } },
        .runtime,
        .{ .realize = .{ .runtime = .foreign, .decision = .committed } },
        .{ .step = .{ .output = 0 } },
        .{ .step = .{ .output = 0 } },
    },
    &.{
        .{ .start = .program },
        .{ .realize = .{ .runtime = .foreign, .decision = .committed } },
        complete(.none, 256, .{ .root = 1 }),
        .runtime,
    },
    &.{ .{ .start = .program }, .{ .begin = req(.none, 0) } },
    &.{ .{ .start = .program }, complete(.none, 0, .none) },
    &.{
        .{ .start = .selected },
        .{ .begin = req(.cancel, 1) },
        .{ .start = .program },
        complete(.none, 1, .none),
        .retain,
        .{ .begin = req(.none, 0) },
        .awaiting,
        .retain,
    },
    &.{
        .{ .start = .selected },
        .{ .realize = .{ .runtime = .foreign, .decision = .committed } },
        .{ .begin = req(.none, 256) },
        .{ .begin = req(.reply, 256) },
        .retain,
        .restore,
    },
    &.{ .{ .start = .selected }, .close },
    &.{
        .{ .start = .program },
        .{ .begin = req(.none, 0) },
        .retain,
        .restore,
        .{ .step = .none },
        .{ .step = .none },
        complete(.none, 256, .none),
        .close,
    },
    &.{
        .{ .start = .selected },
        .{ .realize = .{ .runtime = .packaged, .decision = .committed } },
        complete(.cancel, 256, .none),
        complete(.none, 0, .none),
    },
    &.{
        .{ .start = .selected },
        .{ .realize = .{ .runtime = .packaged, .decision = .committed } },
        .reload,
        complete(.cancel, 256, .none),
        complete(.none, 0, .none),
    },
    &.{
        .{ .start = .selected },
        .{ .realize = .{ .runtime = .packaged, .decision = .committed } },
        complete(.reply, 256, .none),
        complete(.none, 0, .{ .root = 0 }),
        .{ .step = .none },
        .{ .step = .{ .root = 0 } },
        complete(.resume_yield, 0, .none),
        .{ .realize = .{ .runtime = .packaged, .decision = .committed } },
    },
};

fn complete(control: ControlKind, quantum: u64, fault: Fault) Op {
    return .{ .complete = .{ .request = req(control, quantum), .fault = fault } };
}

fn req(control: ControlKind, quantum: u64) Request {
    for (quanta, 0..) |value, index| {
        if (value == quantum) return .{ .control = control, .quantum = @intCast(index) };
    }
    unreachable;
}

const RootHeap = struct {
    parent: std.mem.Allocator,
    fail_at: ?usize = null,
    count: usize = 0,
    watched: ?[*]const u8 = null,
    freed: bool = false,

    fn allocator(self: *RootHeap) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn of(context: *anyopaque) *RootHeap {
        return @ptrCast(@alignCast(context));
    }
    fn arm(self: *RootHeap, index: usize) void {
        self.count = 0;
        self.fail_at = index;
    }
    fn watch(self: *RootHeap, memory: ?[*]const u8) void {
        self.watched = memory;
        self.freed = false;
    }
    fn observe(self: *RootHeap, memory: []u8) void {
        if (self.watched == memory.ptr) self.freed = true;
    }
    fn alloc(
        context: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        const self = of(context);
        if (self.fail_at) |index| {
            if (self.count >= index) return null;
            self.count += 1;
        }
        return self.parent.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        of(context).observe(memory);
        return of(context).parent.rawResize(memory, alignment, new_len, ret_addr);
    }
    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        of(context).observe(memory);
        return of(context).parent.rawRemap(memory, alignment, new_len, ret_addr);
    }
    fn free(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) void {
        of(context).observe(memory);
        of(context).parent.rawFree(memory, alignment, ret_addr);
    }
};

const Entry = struct {
    op: usize,
    digest: [32]u8,
    cut: [32]u8,
    text: [48]u8 = @splat(0),
    len: u8 = 0,

    fn slice(self: *const Entry) []const u8 {
        return self.text[0..self.len];
    }
};

const Transcript = struct {
    entries: std.ArrayList(Entry) = .empty,
    violation: ?Violation = null,

    fn note(
        self: *Transcript,
        a: std.mem.Allocator,
        op: usize,
        label: []const u8,
        value: []const u8,
    ) !void {
        try self.noteCut(a, op, label, value, value);
    }
    fn noteCut(
        self: *Transcript,
        a: std.mem.Allocator,
        op: usize,
        label: []const u8,
        value: []const u8,
        cut: []const u8,
    ) !void {
        var entry: Entry = .{ .op = op, .digest = digest(value), .cut = digest(cut) };
        const len = @min(label.len, entry.text.len);
        @memcpy(entry.text[0..len], label[0..len]);
        entry.len = @intCast(len);
        try self.entries.append(a, entry);
    }
    fn text(self: *Transcript, a: std.mem.Allocator, op: usize, value: []const u8) !void {
        try self.note(a, op, value, value);
    }
};

const Violation = struct { op: usize, law: []const u8 };

const Mode = enum { plain, retry, stripped, finish, kept };

const Capsule = struct {
    bytes: []const u8,
    pending: evaluator.Pending,
    runtime: Runtime,
    terminal: ?Terminal,
};
const TurnState = union(enum) {
    none,
    some: struct { control: ControlKind, quantum: u64 },
    unknown,

    fn requested(request: Request) TurnState {
        return .{ .some = .{ .control = request.control, .quantum = request.value().quantum } };
    }

    fn retained(pending: evaluator.Pending) TurnState {
        return .{ .some = .{
            .control = controlKind(pending.control),
            .quantum = pending.quantum,
        } };
    }

    fn observes(self: TurnState, pumped: bool) bool {
        if (self != .some or self.some.control != .none) return false;
        return !pumped or self.some.quantum == 0;
    }
};
const Terminal = struct { outcome: [32]u8, checkpoint: [32]u8 };

const Lane = struct {
    selection: evaluator.Realization,
    launched: evaluator.Launched,
    packaged: kosmos.RuntimeArtifact,
    foreign: kosmos.RuntimeArtifact,
    heap: RootHeap,

    fn open(
        self: *Lane,
        a: std.mem.Allocator,
        selected: evaluator.Realization,
        foreign: []const u8,
    ) !void {
        self.selection = selected;
        self.launched = try evaluator.launch(a, .of(&yielding_image), selected);
        errdefer self.launched.close() catch |err| {
            std.debug.panic("walk roots close failed: {s}", .{@errorName(err)});
        };
        try self.retain(a, foreign);
    }
    fn retain(self: *Lane, a: std.mem.Allocator, foreign: []const u8) !void {
        const host = self.launched.roots.host();
        self.packaged = try self.launched.roots.retainRuntime();
        errdefer release(host, self.packaged);
        self.foreign = try host.admitRuntime(a, foreign, evaluator.referenceOf(foreign).digest);
    }
    fn drop(self: *Lane) void {
        const host = self.launched.roots.host();
        release(host, self.foreign);
        release(host, self.packaged);
    }
    fn close(self: *Lane) void {
        self.drop();
        self.launched.close() catch |err| {
            std.debug.panic("walk roots close failed: {s}", .{@errorName(err)});
        };
    }
    fn release(host: *kosmos.Host, runtime: kosmos.RuntimeArtifact) void {
        host.releaseRuntime(runtime) catch |err| {
            std.debug.panic("walk runtime release failed: {s}", .{@errorName(err)});
        };
    }
};

const Env = struct {
    a: std.mem.Allocator,
    lanes: [forms.len]Lane,
    foreign: []u8,

    fn init(a: std.mem.Allocator) !Env {
        var env: Env = undefined;
        env.a = a;
        env.foreign = try foreignRuntime(a);
        errdefer a.free(env.foreign);
        var opened: usize = 0;
        errdefer for (env.lanes[0..opened]) |*lane| lane.close();
        for (forms, &env.lanes) |selected, *lane| {
            lane.heap = .{ .parent = a };
            try lane.open(a, selected, env.foreign);
            opened += 1;
        }
        return env;
    }
    fn deinit(self: *Env) void {
        for (&self.lanes) |*lane| lane.close();
        self.a.free(self.foreign);
    }
    fn foreignRuntime(a: std.mem.Allocator) ![]u8 {
        return kosmos.Compiler.compile(a, null, .{
            .hooks = .{ .control = false, .storage = true },
        });
    }
    fn artifact(_: *Env, lane: *Lane, runtime: Runtime) kosmos.RuntimeArtifact {
        return switch (runtime) {
            .packaged => lane.packaged,
            .foreign => lane.foreign,
        };
    }
};

const provenance: kosmos.Capsule.Provenance = .{
    .execution = @splat(1),
    .custody = @splat(2),
    .publication = null,
};

const Publication = struct {
    decision: Decision,
    source: [32]u8 = @splat(0),
    target: [32]u8 = @splat(0),

    fn publish(
        context: *anyopaque,
        source: []const u8,
        target: []const u8,
    ) kosmos.Capsule.SwitchDecision {
        const self: *Publication = @ptrCast(@alignCast(context));
        self.source = digest(source);
        self.target = digest(target);
        return switch (self.decision) {
            .committed => .committed,
            .rejected => .rejected,
        };
    }
};

fn acceptCapsule(
    _: *anyopaque,
    _: kosmos.Capsule.Reference,
    _: kosmos.Capsule.Record,
    _: kosmos.Capsule.Reference,
) kosmos.Capsule.ClaimError!void {}

const Run = struct {
    env: *Env,
    lane: *Lane,
    a: std.mem.Allocator,
    mode: Mode,
    pace: u64,
    transcript: *Transcript,
    heap: *RootHeap,
    root: ?*evaluator.Root = null,
    runtime: Runtime = .packaged,
    held: TurnState = .none,
    handed: bool = false,
    checkpoint: ?[]const u8 = null,
    terminal: ?Terminal = null,
    capsules: std.ArrayList(Capsule) = .empty,

    fn walk(self: *Run, ops: []const Op) !void {
        errdefer self.dispose(ops.len) catch |err| {
            std.debug.panic("walk root disposal failed: {s}", .{@errorName(err)});
        };
        for (ops, 0..) |op, index| {
            try self.apply(index, op);
            if (self.mode != .plain) continue;
            const root = self.root orelse continue;
            var buffer: [48]u8 = undefined;
            const revision = try root.outerRevision();
            const text = try std.fmt.bufPrint(&buffer, "outerRevision={d}", .{revision});
            try self.transcript.text(self.a, index, text);
            const baseline = try std.fmt.bufPrint(&buffer, "baseline={d}", .{root.turnBaseline()});
            try self.transcript.text(self.a, index, baseline);
        }
        try self.dispose(ops.len);
    }

    fn origin(self: *const Run) Origin {
        return if (self.runtime == .packaged) .program else .selected;
    }

    fn finishing(self: *const Run) bool {
        return self.mode == .finish or self.mode == .kept;
    }

    fn apply(self: *Run, index: usize, op: Op) !void {
        switch (op) {
            .start => |created| try self.start(index, created),
            .restore => try self.restore(index),
            .close => try self.close(index),
            .reload => {
                const root = self.root orelse return self.transcript.text(self.a, index, "no root");
                try self.reload(index, root);
            },
            else => {
                const root = self.root orelse return self.transcript.text(self.a, index, "no root");
                try self.rooted(index, op, root);
            },
        }
    }

    fn rooted(self: *Run, index: usize, op: Op, root: *evaluator.Root) !void {
        const t = self.transcript;
        switch (op) {
            .start, .restore, .close, .reload => unreachable,
            .begin => |request| {
                const begun = root.begin(request.value());
                try self.noteDone(index, begun);
                if (begun) |_| self.held = TurnState.requested(request) else |_| {}
                const kept = if (self.heap.freed) "turned released" else "turned kept";
                try t.text(self.a, index, kept);
            },
            .step => |fault| try self.turn(index, root, null, fault),
            .complete => |value| try self.turn(index, root, value.request, value.fault),
            .retain => {
                self.heap.watch(null);
                const retained = retainedTurn(root, self.a, provenance);
                const suspension = retained catch |err|
                    return t.text(self.a, index, @errorName(err));
                defer suspension.deinit(self.a);
                const capsule = try self.suspended(root, suspension);
                try self.capsules.append(self.a, capsule);
                var hash = std.crypto.hash.sha2.Sha256.init(.{});
                hashControl(&hash, suspension.control);
                hash.update(std.mem.asBytes(&suspension.quantum));
                hash.update(&.{@intFromBool(capsule.pending.cut_ready)});
                const cut = hash.finalResult();
                var value: [64]u8 = undefined;
                value[0..32].* = cut;
                value[32..64].* = digest(suspension.capsule);
                try t.noteCut(self.a, index, "retained", &value, &cut);
            },
            .runtime => {
                const outcome = root.runtimeBytes(self.a) catch |err|
                    return t.text(self.a, index, @errorName(err));
                const bytes = outcome.value(root) catch |err|
                    return t.text(self.a, index, @errorName(err));
                try t.note(self.a, index, "runtime", bytes);
            },
            .realize => |value| {
                self.heap.watch(null);
                var publication: Publication = .{ .decision = value.decision };
                const runtime = self.env.artifact(self.lane, value.runtime);
                const decided = root.realize(runtime, provenance, .{
                    .context = &publication,
                    .publish = Publication.publish,
                });
                const decision = decided catch |err|
                    return t.text(self.a, index, @errorName(err));
                if (decision == .committed) self.runtime = value.runtime;
                var bytes: [65]u8 = undefined;
                bytes[0] = @backingInt(decision);
                bytes[1..33].* = publication.source;
                bytes[33..65].* = publication.target;
                try t.noteCut(self.a, index, @tagName(decision), &bytes, bytes[0..1]);
            },
            .awaiting => try t.text(
                self.a,
                index,
                if (root.awaitingPublication()) "awaiting" else "not awaiting",
            ),
            .retire => {
                self.heap.watch(null);
                try self.dispose(index);
            },
        }
    }

    fn turn(
        self: *Run,
        index: usize,
        root: *evaluator.Root,
        request: ?Request,
        fault: Fault,
    ) !void {
        const t = self.transcript;
        self.heap.watch(null);
        const applied: Fault = switch (self.mode) {
            .plain, .retry => switch (fault) {
                .root => if (self.origin() == .selected or self.handed) fault else .none,
                else => fault,
            },
            .stripped, .finish, .kept => .none,
        };
        var output = std.testing.FailingAllocator.init(self.a, .{
            .fail_index = switch (applied) {
                .output => |at| at,
                else => std.math.maxInt(usize),
            },
        });
        switch (applied) {
            .root => |at| self.heap.arm(at),
            else => {},
        }
        const before = self.held;
        if (request) |value| if (before == .none) {
            const payload = value.control == .reply or value.control == .cancel;
            self.held = if (applied == .root and payload) .unknown else TurnState.requested(value);
        };
        const attempt = if (request) |value|
            self.completed(root, output.allocator(), value)
        else
            self.stepped(root, output.allocator());
        self.heap.fail_at = null;
        const value = attempt catch |err| {
            if (self.mode == .retry and err == error.OutOfMemory and applied != .none) {
                self.held = before;
                return self.retried(index, root, request);
            }
            if (applied == .none and self.terminal != null) {
                const driving = if (request != null) before == .none else before == .some;
                if (driving) self.terminalRefusal(index, root, err);
            }
            if (err == error.InvalidState and request == null and before == .none)
                self.held = .none;
            return t.text(self.a, index, @errorName(err));
        };
        return self.result(index, value, applied);
    }

    fn pumped(self: *const Run) bool {
        return self.origin() == .selected or self.handed;
    }

    fn result(self: *Run, index: usize, value: ?evaluator.Turned, applied: Fault) !void {
        const turned = value orelse {
            if (self.terminal != null and applied == .none and
                (!self.pumped() or !self.held.observes(true)))
                self.violate(index, "a terminal root reported an unexpected pending turn");
            return self.transcript.text(self.a, index, "pending");
        };
        try self.published(index, turned, applied);
    }

    fn completed(
        self: *Run,
        root: *evaluator.Root,
        output: std.mem.Allocator,
        request: Request,
    ) anyerror!?evaluator.Turned {
        if (!self.finishing()) return try root.complete(output, request.value());
        try root.begin(request.value());
        return try finished(root, output);
    }

    fn stepped(
        self: *Run,
        root: *evaluator.Root,
        output: std.mem.Allocator,
    ) anyerror!?evaluator.Turned {
        if (!self.finishing()) return root.step(output);
        return try finished(root, output);
    }

    fn retried(self: *Run, index: usize, root: *evaluator.Root, request: ?Request) !void {
        const t = self.transcript;
        if (request) |value| {
            root.begin(value.value()) catch |err| switch (err) {
                error.InvalidState => {},
                else => return t.text(self.a, index, @errorName(err)),
            };
            if (self.held == .none) self.held = TurnState.requested(value);
            self.lane.launched.witness.pace(std.math.maxInt(u64));
            defer self.lane.launched.witness.pace(self.pace);
            const turned = finished(root, self.a) catch |err|
                return t.text(self.a, index, @errorName(err));
            return self.published(index, turned, .none);
        }
        const stepped_once = root.step(self.a) catch |err|
            return t.text(self.a, index, @errorName(err));
        try self.result(index, stepped_once, .none);
    }

    fn published(
        self: *Run,
        index: usize,
        turned: evaluator.Turned,
        applied: Fault,
    ) !void {
        const outcome = digest(turned.outcome);
        const checkpoint = digest(turned.checkpoint);
        if (self.terminal) |terminal| if (applied == .none) {
            if (!self.held.observes(self.pumped()))
                self.violate(index, "a terminal root published a turn its kind refuses");
            if (!std.mem.eql(u8, &terminal.outcome, &outcome) or
                !std.mem.eql(u8, &terminal.checkpoint, &checkpoint))
                self.violate(index, "a terminal root republished another outcome or checkpoint");
        };
        var decoded = try protocol.decode(protocol.Outcome, self.a, turned.outcome);
        defer decoded.deinit();
        const kind = std.meta.activeTag(decoded.value);
        switch (kind) {
            .completed, .failed, .cancelled => if (self.terminal == null) {
                self.terminal = .{ .outcome = outcome, .checkpoint = checkpoint };
            },
            else => {},
        }
        self.held = .none;
        self.handed = false;
        self.checkpoint = try self.a.dupe(u8, turned.checkpoint);
        self.heap.watch(turned.checkpoint.ptr);
        var bytes: [64]u8 = undefined;
        bytes[0..32].* = outcome;
        bytes[32..64].* = checkpoint;
        try self.transcript.note(self.a, index, @tagName(kind), &bytes);
    }

    fn terminalRefusal(
        self: *Run,
        index: usize,
        root: *evaluator.Root,
        err: anyerror,
    ) void {
        if (err != error.InvalidState) {
            self.violate(index, "a terminal root refused a turn with another error");
            return;
        }
        if (self.held.observes(self.pumped()))
            self.violate(index, "a terminal root refused an allowed observation");
        if (root.awaitingPublication())
            self.violate(index, "a refused terminal turn left a cut awaiting publication");
    }

    fn violate(self: *Run, index: usize, law: []const u8) void {
        if (self.transcript.violation == null)
            self.transcript.violation = .{ .op = index, .law = law };
    }

    fn start(self: *Run, index: usize, created: Origin) !void {
        try self.dispose(index);
        const a = self.heap.allocator();
        const roots = self.lane.launched.roots;
        const instance: protocol.Instance = .{ .initial_args = start_args };
        const started = switch (created) {
            .program => roots.start(a, @splat(1), instance, .reference),
            .selected => roots.startSelected(
                a,
                @splat(1),
                .of(&yielding_image),
                instance,
                self.lane.foreign,
                .reference,
            ),
        };
        const root = started catch |err|
            return self.transcript.text(self.a, index, @errorName(err));
        self.adopt(root, if (created == .program) .packaged else .foreign, .none);
        try self.transcript.text(self.a, index, "started");
    }

    fn restore(self: *Run, index: usize) !void {
        if (self.capsules.items.len == 0) return self.transcript.text(self.a, index, "no capsule");
        try self.dispose(index);
        const capsule = self.capsules.items[self.capsules.items.len - 1];
        const root = self.restored(capsule) catch |err|
            return self.transcript.text(self.a, index, @errorName(err));
        self.adopt(root, capsule.runtime, TurnState.retained(capsule.pending));
        self.terminal = capsule.terminal;
        self.handed = true;
        try self.transcript.text(self.a, index, "restored");
    }

    fn restored(self: *Run, capsule: Capsule) !*evaluator.Root {
        return self.lane.launched.roots.restore(
            self.heap.allocator(),
            @splat(2),
            .of(&yielding_image),
            self.env.artifact(self.lane, capsule.runtime),
            capsule.bytes,
            .{ .context = self, .claim = acceptCapsule },
            capsule.pending,
            .reference,
        );
    }

    fn suspended(self: *Run, root: *evaluator.Root, suspension: evaluator.Suspension) !Capsule {
        if (self.held == .some) {
            try std.testing.expectEqual(self.held.some.control, controlKind(suspension.control));
            try std.testing.expectEqual(self.held.some.quantum, suspension.quantum);
        }
        self.handed = true;
        return .{
            .terminal = self.terminal,
            .bytes = try self.a.dupe(u8, suspension.capsule),
            .pending = .{
                .control = try ownedControl(self.a, suspension.control),
                .origin = suspension.origin,
                .quantum = suspension.quantum,
                .cut_ready = root.awaitingPublication(),
            },
            .runtime = self.runtime,
        };
    }

    fn reload(self: *Run, index: usize, root: *evaluator.Root) !void {
        const t = self.transcript;
        self.heap.watch(null);
        var parked: ?Capsule = null;
        if (self.held != .none) {
            const retained = retainedTurn(root, self.a, provenance);
            const suspension = retained catch |err| return t.text(self.a, index, @errorName(err));
            defer suspension.deinit(self.a);
            parked = try self.suspended(root, suspension);
            self.held = TurnState.retained(parked.?.pending);
        }
        if (self.mode == .kept) return t.text(self.a, index, "parked");
        root.retire() catch |err| return t.text(self.a, index, @errorName(err));
        root.destroy() catch |err| std.debug.panic("reload root destroy: {s}", .{@errorName(err)});
        self.root = null;
        const next = if (parked) |capsule| self.restored(capsule) else self.reopened();
        self.root = next catch |err| {
            self.held = .none;
            self.handed = false;
            return t.text(self.a, index, @errorName(err));
        };
        if (parked == null) self.held = .none;
        try t.text(self.a, index, "reloaded");
    }

    fn reopened(self: *Run) !*evaluator.Root {
        const instance: protocol.Instance = if (self.checkpoint) |bytes|
            .{ .state = bytes }
        else
            .{ .initial_args = start_args };
        return self.lane.launched.roots.startSelected(
            self.heap.allocator(),
            @splat(3),
            .of(&yielding_image),
            instance,
            self.env.artifact(self.lane, self.runtime),
            .reference,
        );
    }

    fn close(self: *Run, index: usize) !void {
        const t = self.transcript;
        self.heap.watch(null);
        self.lane.launched.close() catch |err| {
            if (err != error.HandlesOutstanding) return t.text(self.a, index, @errorName(err));
            self.lane.drop();
            self.lane.launched.close() catch |again| {
                try self.lane.retain(self.env.a, self.env.foreign);
                return t.text(self.a, index, @errorName(again));
            };
        };
        if (self.root != null) {
            self.violate(index, "roots closed under a root they started");
            self.root = null;
        }
        self.lane.open(self.env.a, self.lane.selection, self.env.foreign) catch |err| {
            std.debug.panic("walk roots reopen failed: {s}", .{@errorName(err)});
        };
        self.lane.launched.witness.pace(self.pace);
        try t.text(self.a, index, "closed");
    }

    fn adopt(self: *Run, root: *evaluator.Root, runtime: Runtime, held: TurnState) void {
        self.root = root;
        self.runtime = runtime;
        self.held = held;
        self.handed = false;
        self.checkpoint = null;
        self.terminal = null;
    }

    fn dispose(self: *Run, index: usize) !void {
        const root = self.root orelse return;
        self.heap.watch(null);
        const t = self.transcript;
        if (root.retire()) |_| {
            try t.text(self.a, index, "retired");
        } else |err| {
            try t.text(self.a, index, @errorName(err));
            root.end(.discard) catch |discarded| std.debug.panic(
                "walk root neither retires nor discards: {s}",
                .{@errorName(discarded)},
            );
            try t.text(self.a, index, "discarded");
        }
        root.destroy() catch |err| std.debug.panic("walk root destroy: {s}", .{@errorName(err)});
        self.root = null;
        self.held = .none;
        self.handed = false;
        self.checkpoint = null;
        self.terminal = null;
    }

    fn noteDone(self: *Run, index: usize, done: anyerror!void) !void {
        if (done) |_| try self.transcript.text(self.a, index, "ok") else |err| {
            try self.transcript.text(self.a, index, @errorName(err));
        }
    }
};

fn retainedTurn(
    root: *evaluator.Root,
    a: std.mem.Allocator,
    retained: kosmos.Capsule.Provenance,
) anyerror!evaluator.Suspension {
    return (try root.retainTurn(a, retained)).value(root);
}

fn finished(root: *evaluator.Root, output: std.mem.Allocator) anyerror!evaluator.Turned {
    for (0..finish_steps_max) |_| {
        if (try root.step(output)) |turned| return turned;
    }
    return error.UnfinishedWalkTurn;
}

fn controlKind(control: protocol.Control) ControlKind {
    return switch (control) {
        .none => .none,
        .resume_yield => .resume_yield,
        .reply => .reply,
        .cancel => .cancel,
    };
}

fn ownedControl(a: std.mem.Allocator, control: protocol.Control) !protocol.Control {
    return switch (control) {
        .reply => |bytes| .{ .reply = try a.dupe(u8, bytes) },
        .cancel => |reason| .{ .cancel = switch (reason) {
            .text => |text| .{ .text = try a.dupe(u8, text) },
            .bytes => |bytes| .{ .bytes = try a.dupe(u8, bytes) },
        } },
        .none, .resume_yield => control,
    };
}

fn hashControl(hash: *std.crypto.hash.sha2.Sha256, control: protocol.Control) void {
    hash.update(&.{@backingInt(std.meta.activeTag(control))});
    switch (control) {
        .reply => |bytes| hash.update(bytes),
        .cancel => |reason| switch (reason) {
            .text => |text| hash.update(text),
            .bytes => |bytes| hash.update(bytes),
        },
        .none, .resume_yield => {},
    }
}

fn digest(bytes: []const u8) [32]u8 {
    var value: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &value, .{});
    return value;
}

fn transcribe(
    env: *Env,
    arena: std.mem.Allocator,
    form: usize,
    ops: []const Op,
    mode: Mode,
    pace: u64,
) !Transcript {
    const lane = &env.lanes[form];
    lane.launched.witness.pace(pace);
    lane.heap = .{ .parent = env.a };
    var transcript: Transcript = .{};
    var run: Run = .{
        .env = env,
        .lane = lane,
        .a = arena,
        .mode = mode,
        .pace = pace,
        .transcript = &transcript,
        .heap = &lane.heap,
    };
    try run.walk(ops);
    return transcript;
}

const Divergence = struct {
    law: []const u8,
    form: evaluator.Realization,
    op: usize,
    expected: Entry,
    actual: Entry,
    left: []const Entry = &.{},
    right: []const Entry = &.{},
};

const nothing: Entry = .{ .op = 0, .digest = @splat(0), .cut = @splat(0) };

const View = enum { value, cut };

fn compare(
    law: []const u8,
    form: usize,
    view: View,
    expected: Transcript,
    actual: Transcript,
) ?Divergence {
    const left = expected.entries.items;
    const right = actual.entries.items;
    for (0..@max(left.len, right.len)) |index| {
        const want: ?*const Entry = if (index < left.len) &left[index] else null;
        const have: ?*const Entry = if (index < right.len) &right[index] else null;
        if (want != null and have != null and want.?.op == have.?.op and switch (view) {
            .value => std.mem.eql(u8, &want.?.digest, &have.?.digest),
            .cut => std.mem.eql(u8, &want.?.cut, &have.?.cut),
        }) continue;
        return .{
            .law = law,
            .form = forms[form],
            .op = if (want) |entry| entry.op else have.?.op,
            .expected = if (want) |entry| entry.* else nothing,
            .actual = if (have) |entry| entry.* else nothing,
            .left = left,
            .right = right,
        };
    }
    return null;
}

fn violated(form: usize, transcript: Transcript) ?Divergence {
    const violation = transcript.violation orelse return null;
    return .{
        .law = violation.law,
        .form = forms[form],
        .op = violation.op,
        .expected = nothing,
        .actual = nothing,
    };
}

fn check(env: *Env, arena: std.mem.Allocator, ops: []const Op, pace: u64) !?Divergence {
    var plain: [forms.len]Transcript = undefined;
    for (0..forms.len) |form| {
        plain[form] = try transcribe(env, arena, form, ops, .plain, pace);
        if (violated(form, plain[form])) |found| return found;
    }
    for (1..forms.len) |form| {
        if (compare("executor transcripts agree", form, .value, plain[0], plain[form])) |found|
            return found;
    }
    var stripped_ops: [walk_ops_max]Op = undefined;
    for (ops, 0..) |op, index| stripped_ops[index] = op.stripped();
    const walk: Walk = .{ .ops = ops, .stripped = stripped_ops[0..ops.len], .pace = pace };
    for (0..forms.len) |form| {
        if (try checkForm(env, arena, form, walk)) |found| return found;
    }
    return null;
}

const Walk = struct { ops: []const Op, stripped: []const Op, pace: u64 };

fn checkForm(env: *Env, arena: std.mem.Allocator, form: usize, walk: Walk) !?Divergence {
    var faulted = false;
    var stepping = false;
    var reloading = false;
    for (walk.ops) |op| {
        faulted = faulted or op.fault() != .none;
        stepping = stepping or op == .step;
        reloading = reloading or op == .reload;
    }
    if (faulted) {
        const retried = try transcribe(env, arena, form, walk.ops, .retry, walk.pace);
        if (violated(form, retried)) |found| return found;
        const clean = try transcribe(env, arena, form, walk.stripped, .stripped, walk.pace);
        if (violated(form, clean)) |found| return found;
        const law = "a retry reproduces the failure-free transcript";
        if (compare(law, form, .value, clean, retried)) |found| return found;
    }
    if (!stepping and !reloading) return null;
    const large = try transcribe(env, arena, form, walk.stripped, .finish, large_pace);
    if (violated(form, large)) |found| return found;
    if (stepping) {
        const small = try transcribe(env, arena, form, walk.stripped, .finish, small_pace);
        if (violated(form, small)) |found| return found;
        const law = "cuts do not depend on the base quantum";
        if (compare(law, form, .cut, small, large)) |found| return found;
    }
    if (reloading) {
        const kept = try transcribe(env, arena, form, walk.stripped, .kept, large_pace);
        if (violated(form, kept)) |found| return found;
        const law = "a reload leaves the finished transcript unchanged";
        const evicted = try withoutReloads(arena, large, walk.ops);
        const parked = try withoutReloads(arena, kept, walk.ops);
        if (compare(law, form, .cut, evicted, parked)) |found| return found;
    }
    return null;
}

fn withoutReloads(arena: std.mem.Allocator, transcript: Transcript, ops: []const Op) !Transcript {
    var kept: Transcript = .{};
    for (transcript.entries.items) |entry| {
        if (entry.op < ops.len and ops[entry.op] == .reload) continue;
        try kept.entries.append(arena, entry);
    }
    return kept;
}

const Report = struct {
    failures: usize = 0,
    walks: usize = 0,
    kinds: [failures_reported][32]u8 = undefined,
    kinds_len: usize = 0,

    fn found(
        self: *Report,
        env: *Env,
        source: []const u8,
        seed: u64,
        ops: []const Op,
        pace: u64,
    ) !bool {
        self.walks += 1;
        var arena = std.heap.ArenaAllocator.init(env.a);
        defer arena.deinit();
        const first = try check(env, arena.allocator(), ops, pace) orelse return false;
        self.failures += 1;
        if (std.mem.eql(u8, source, "pinned")) std.debug.print(
            "executor walk pinned {d} pace {d} fails {s} on {s} at op {d}\n",
            .{ seed, pace, first.law, @tagName(first.form), first.op },
        );
        if (!self.distinct(first)) return true;
        var len: usize = 1;
        const divergence = while (len <= ops.len) : (len += 1) {
            _ = arena.reset(.retain_capacity);
            if (try check(env, arena.allocator(), ops[0..len], pace)) |divergence| break divergence;
        } else unreachable;
        std.debug.print("executor walk {s} seed {d} pace {d} fails {s} on {s} at op {d}: " ++
            "expected {s}, got {s}\n  shortest failing prefix:", .{
            source,
            seed,
            pace,
            divergence.law,
            @tagName(divergence.form),
            divergence.op,
            divergence.expected.slice(),
            divergence.actual.slice(),
        });
        for (ops[0..len]) |op| {
            std.debug.print(" ", .{});
            op.print();
        }
        printEntries("\n  expected:", divergence.left);
        printEntries("\n  got:", divergence.right);
        std.debug.print("\n", .{});
        return true;
    }

    fn distinct(self: *Report, divergence: Divergence) bool {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(divergence.law);
        hash.update(divergence.expected.slice());
        hash.update(divergence.actual.slice());
        const kind = hash.finalResult();
        for (self.kinds[0..self.kinds_len]) |seen| if (std.mem.eql(u8, &seen, &kind)) return false;
        if (self.kinds_len == self.kinds.len) return false;
        self.kinds[self.kinds_len] = kind;
        self.kinds_len += 1;
        return true;
    }
};

fn printEntries(heading: []const u8, entries: []const Entry) void {
    std.debug.print("{s}", .{heading});
    for (entries) |entry| std.debug.print(" [{d}]{s}", .{ entry.op, entry.slice() });
}

fn randomOp(random: std.Random) Op {
    const weights = [_]u8{ 1, 2, 3, 5, 5, 2, 2, 3, 1, 2, 1, 1 };
    var total: u32 = 0;
    for (weights) |weight| total += weight;
    var pick = random.uintLessThan(u32, total);
    const kind = for (weights, 0..) |weight, index| {
        if (pick < weight) break index;
        pick -= weight;
    } else unreachable;
    const request = requests[random.uintLessThan(usize, requests.len)];
    const fault: Fault = switch (random.uintLessThan(u8, 4)) {
        0, 1 => .none,
        2 => .{ .output = random.uintLessThan(u8, fault_indices) },
        else => .{ .root = random.uintLessThan(u8, fault_indices) },
    };
    return switch (kind) {
        0 => .{ .start = if (random.boolean()) .program else .selected },
        1 => .restore,
        2 => .{ .begin = request },
        3 => .{ .step = fault },
        4 => .{ .complete = .{ .request = request, .fault = fault } },
        5 => .retain,
        6 => .runtime,
        7 => .{ .realize = .{
            .runtime = if (random.boolean()) .packaged else .foreign,
            .decision = if (random.boolean()) .committed else .rejected,
        } },
        8 => .awaiting,
        9 => .reload,
        10 => .close,
        else => .retire,
    };
}

fn seededWalk(seed: u64, ops: *[walk_ops_max]Op) []const Op {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const len = 1 + random.uintLessThan(usize, walk_ops_max);
    ops[0] = .{ .start = if (random.boolean()) .program else .selected };
    for (ops[1..len]) |*op| op.* = randomOp(random);
    return ops[0..len];
}

fn lanePlan(realization: evaluator.Realization) Plan {
    const planned: Plan = switch (realization) {
        .direct => .{ .exhaustive_ops = backend_plan.exhaustive_ops, .seeded = 0 },
        .lockstep, .core => .{ .exhaustive_ops = 0, .seeded = backend_plan.seeded },
    };
    return .{
        .exhaustive_ops = planned.exhaustive_ops,
        .seeded = law_options.executor_walks orelse planned.seeded,
    };
}

fn laneRealization() !evaluator.Realization {
    const launched = try evaluator.launch(std.testing.allocator, .of(&yielding_image), null);
    defer launched.close() catch |err| std.debug.panic("lane roots close: {s}", .{@errorName(err)});
    return launched.witness.realization();
}

pub fn agree(backing: std.mem.Allocator) !void {
    var heap = std.heap.SafeAllocator.init(backing, .{
        .stack_trace_frames = 0,
        .check_write_after_free = false,
    });
    defer if (heap.deinit() != 0) @panic("executor walks leaked");
    var env = try Env.init(heap.allocator());
    defer env.deinit();
    const realization = try laneRealization();
    const plan = lanePlan(realization);
    var report: Report = .{};
    var clock: [4]u64 = undefined;
    var failing: [3]usize = undefined;
    clock[0] = now();
    for (pinned, 0..) |ops, index| for ([_]u64{ small_pace, large_pace }) |pace| {
        _ = try report.found(&env, "pinned", index, ops, pace);
    };
    clock[1] = now();
    failing[0] = report.failures;
    var ops: [walk_ops_max]Op = undefined;
    var enumerated: u64 = 0;
    for (1..plan.exhaustive_ops + 1) |len| for ([_]Origin{ .program, .selected }) |origin| {
        ops[0] = .{ .start = origin };
        try exhaust(&env, &report, &ops, len, &enumerated);
    };
    clock[2] = now();
    failing[1] = report.failures - failing[0];
    const base = @as(u64, @backingInt(realization)) << 32;
    for (0..plan.seeded) |index| {
        const seed = base + index;
        const pace = if (seed % 2 == 0) small_pace else large_pace;
        _ = try report.found(&env, "seeded", seed, seededWalk(seed, &ops), pace);
    }
    clock[3] = now();
    failing[2] = report.failures - failing[0] - failing[1];
    std.debug.print(
        "executor transcripts on the {s} lane: {d} pinned in {d} ms ({d} failing), " ++
            "{d} exhaustive in {d} ms ({d} failing), {d} seeded in {d} ms ({d} failing)\n",
        .{
            @tagName(realization),
            pinned.len,
            (clock[1] - clock[0]) / std.time.ns_per_ms,
            failing[0],
            enumerated,
            (clock[2] - clock[1]) / std.time.ns_per_ms,
            failing[1],
            plan.seeded,
            (clock[3] - clock[2]) / std.time.ns_per_ms,
            failing[2],
        },
    );
    if (report.failures != 0) return error.ExecutorTranscriptsDiverged;
}

fn exhaust(
    env: *Env,
    report: *Report,
    ops: *[walk_ops_max]Op,
    len: usize,
    enumerated: *u64,
) !void {
    var total: usize = 1;
    for (1..len) |_| total *= alphabet.len;
    for (0..total) |walk| {
        var rest = walk;
        var position = len;
        while (position > 1) {
            position -= 1;
            ops[position] = alphabet[rest % alphabet.len];
            rest /= alphabet.len;
        }
        _ = try report.found(env, "exhaustive", enumerated.*, ops[0..len], small_pace);
        enumerated.* += 1;
    }
}

fn now() u64 {
    return @intCast(std.Io.Clock.awake.now(std.testing.io).nanoseconds);
}

test "executor transcripts agree on the restart floor before the first advance" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    for (forms) |form| {
        const launched = try evaluator.launch(a, .of(&yielding_image), form);
        defer launched.close() catch |err| std.debug.panic("floor roots close: {s}", .{
            @errorName(err),
        });
        const args: protocol.Instance = .{ .initial_args = start_args };
        const start = try launched.roots.start(a, @splat(1), args, .reference);
        defer discardFlooredRoot(start);
        const first = try start.complete(scratch, req(.none, 1).value());
        const floor: u64 = 97;
        const root = try launched.roots.startFloored(
            a,
            @splat(1),
            .{ .state = first.checkpoint },
            .reference,
            floor,
        );
        defer discardFlooredRoot(root);
        try std.testing.expectEqual(floor, try root.outerRevision());
        const parked = try root.parkCapsule(scratch, provenance);
        const checkpoint = try kosmos.Capsule.read(scratch, parked);
        try std.testing.expect(checkpoint.record.outer_revision >= floor);
        try std.testing.expectEqual(checkpoint.record.outer_revision, try root.outerRevision());
        evaluator.kosmos_refusals = .{ .err = error.Busy, .site = .publish, .times = 1 };
        defer evaluator.kosmos_refusals = .{};
        try std.testing.expectError(error.Busy, root.complete(scratch, req(.none, 0).value()));
        try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
        try std.testing.expectEqual(floor, try root.outerRevision());
        const pending = try retainedTurn(root, scratch, provenance);
        defer pending.deinit(scratch);
        const advanced = try kosmos.Capsule.read(scratch, pending.capsule);
        try std.testing.expect(advanced.record.outer_revision > checkpoint.record.outer_revision);
        try std.testing.expectEqual(advanced.record.outer_revision, try root.outerRevision());
    }
}

fn discardFlooredRoot(root: *evaluator.Root) void {
    root.end(.discard) catch |err| std.debug.panic("floor root discard: {s}", .{@errorName(err)});
    root.destroy() catch |err| std.debug.panic("floor root destroy: {s}", .{@errorName(err)});
}

test "executor transcripts agree across core direct and lockstep" {
    agree(std.heap.page_allocator) catch |err| {
        std.debug.print("law failed with error.{s}\n", .{@errorName(err)});
        return err;
    };
}

test "executor transcripts agree on terminal requests at zero quantum" {
    var env = try Env.init(std.testing.allocator);
    defer env.deinit();
    const start: Op = .{ .start = .selected };
    const run = complete(.none, 256, .none);
    const finish = complete(.resume_yield, 256, .none);
    const observe = complete(.none, 0, .none);
    const begin: Op = .{ .begin = req(.none, 0) };
    const step: Op = .{ .step = .none };
    const refused = "InvalidState";
    try expectTerminalWalk(
        &env,
        .plain,
        &.{ .{ .start = .program }, run, finish, observe },
        &.{ "started", "yielded", "completed", "completed" },
    );
    try expectTerminalWalk(
        &env,
        .plain,
        &.{ start, run, finish, observe, begin, step, .retain },
        &.{ "started", "yielded", "completed", "completed", "ok", "pending", "retained" },
    );
    try expectTerminalWalk(
        &env,
        .plain,
        &.{ start, run, observe, finish, begin, step, begin },
        &.{ "started", "yielded", "yielded", "completed", "ok", "pending", refused },
    );
    try expectTerminalWalk(
        &env,
        .plain,
        &.{ start, complete(.cancel, 256, .none), .reload, observe },
        &.{ "started", "cancelled", "reloaded", "cancelled" },
    );
    try expectTerminalWalk(
        &env,
        .finish,
        &.{
            start,   run,      .{ .begin = req(.resume_yield, 256) }, .retain,
            .retire, .restore, step,                                  observe,
        },
        &.{
            "started", "yielded",  "ok",        "retained",
            "retired", "restored", "completed", "completed",
        },
    );
    try expectTerminalWalk(
        &env,
        .finish,
        &.{ start, run, finish, begin, .retain, .retire, .restore, step, observe },
        &.{
            "started", "yielded",  "completed", "ok",        "retained",
            "retired", "restored", "completed", "completed",
        },
    );
    try terminalControls(&env);
    for (&env.lanes) |*lane| try terminalObservation(lane);
}

fn terminalControls(env: *Env) !void {
    const run = complete(.none, 256, .none);
    const finish = complete(.resume_yield, 256, .none);
    const step: Op = .{ .step = .none };
    const refused = "InvalidState";
    for ([_]Origin{ .program, .selected }) |origin| {
        const start: Op = .{ .start = origin };
        for (std.enums.values(ControlKind)) |control| {
            for (quanta) |quantum| {
                const turn = complete(control, quantum, .none);
                if (control == .none and (origin == .program or quantum == 0)) {
                    try expectTerminalWalk(
                        env,
                        .plain,
                        &.{ start, run, finish, turn, turn },
                        &.{ "started", "yielded", "completed", "completed", "completed" },
                    );
                    continue;
                }
                try expectTerminalWalk(
                    env,
                    .plain,
                    &.{
                        start,   run,                         finish, turn, .awaiting, step,
                        .retain, .{ .begin = req(.none, 0) },
                    },
                    &.{
                        "started",      "yielded", "completed", refused,
                        "not awaiting", refused,   refused,     refused,
                    },
                );
            }
        }
    }
}

fn terminalObservation(lane: *Lane) !void {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const root = try lane.launched.roots.startSelected(
        a,
        @splat(1),
        .of(&yielding_image),
        .{ .initial_args = start_args },
        lane.foreign,
        .reference,
    );
    defer discardFlooredRoot(root);
    _ = try root.complete(scratch, req(.none, 256).value());
    const done = try root.complete(scratch, req(.resume_yield, 256).value());
    const checkpoint = digest(done.checkpoint);
    const outcome = digest(done.outcome);
    const before = try evaluator.rootDriver(root).runtimeBinding();
    const again = try root.complete(scratch, req(.none, 0).value());
    try std.testing.expectEqual(checkpoint, digest(again.checkpoint));
    try std.testing.expectEqual(outcome, digest(again.outcome));
    const observed = switch (try evaluator.rootDriver(root).runtimeObservation(scratch)) {
        .ok => |value| value,
        .refused => return error.ObservationRefused,
    };
    try std.testing.expectEqual(before.guest_revision, observed.binding.guest_revision);
    try std.testing.expectEqual(0, observed.guest_work);
    try std.testing.expect(observed.binding.generation != before.generation);
}

fn expectTerminalWalk(
    env: *Env,
    mode: Mode,
    ops: []const Op,
    expected: []const []const u8,
) !void {
    try std.testing.expectEqual(ops.len, expected.len);
    for (0..forms.len) |form| {
        var arena = std.heap.ArenaAllocator.init(env.a);
        defer arena.deinit();
        const transcript = try transcribe(env, arena.allocator(), form, ops, mode, small_pace);
        var index: usize = 0;
        for (transcript.entries.items) |*entry| {
            if (index == expected.len) break;
            if (entry.op != index) continue;
            try std.testing.expectEqualStrings(expected[index], entry.slice());
            index += 1;
        }
        try std.testing.expectEqual(expected.len, index);
        try std.testing.expect(transcript.violation == null);
    }
}

const CertifiedCapture = struct {
    next: u64 = 1,

    fn certifier(self: *CertifiedCapture) evaluator.Certifier {
        return .{ .context = self, .select = select };
    }
    fn select(
        context: *anyopaque,
        _: evaluator.Subject,
        _: evaluator.Certification.Pair,
        _: evaluator.Source,
    ) anyerror!evaluator.CaptureSelection {
        const self: *@This() = @ptrCast(@alignCast(context));
        const sequence = self.next;
        self.next += 1;
        return .{ .selected = .{ .issuer = 9, .sequence = sequence } };
    }
};

const CertifiedView = struct {
    outcome1: []u8,
    checkpoint1: []u8,
    owned1: bool,
    certified1: bool,
    attempt1: bool,
    executor1: bool,
    capsule: []u8,
    outcome2: []u8,
    checkpoint2: []u8,
    owned2: bool,
    certified2: bool,
};

fn runCertifiedForm(
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    form: evaluator.Realization,
) !CertifiedView {
    const launched = try evaluator.launch(a, .of(&yielding_image), form);
    defer launched.close() catch |err| std.debug.panic("certified close: {s}", .{@errorName(err)});
    const host = launched.roots.host();
    try kosmos.Diagnostics.Certification.attach(host, 9);
    defer kosmos.Diagnostics.Certification.detach(host) catch |err|
        std.debug.panic("certified detach: {s}", .{@errorName(err)});
    var capture: CertifiedCapture = .{};
    const execution: evaluator.Execution = .{ .certified = .{
        .certifier = capture.certifier(),
        .subject = .{ .task = @splat(7) },
        .revision = 1,
    } };
    const args: protocol.Instance = .{ .initial_args = start_args };
    const root = try launched.roots.start(a, @splat(7), args, execution);
    defer discardFlooredRoot(root);
    const first = try root.complete(scratch, req(.none, 256).value());
    const checkpoint1 = try scratch.dupe(u8, first.checkpoint);
    try root.begin(req(.resume_yield, 256).value());
    const kept = try retainedTurn(root, scratch, provenance);
    defer kept.deinit(scratch);
    const capsule = try scratch.dupe(u8, kept.capsule);
    const Accept = struct {
        fn claim(
            _: *anyopaque,
            _: kosmos.Capsule.Reference,
            _: kosmos.Capsule.Record,
            _: kosmos.Capsule.Reference,
        ) kosmos.Capsule.ClaimError!void {}
    };
    var ctx: u8 = 0;
    const restored = try launched.roots.restore(
        a,
        @splat(7),
        .of(&yielding_image),
        null,
        capsule,
        .{ .context = &ctx, .claim = Accept.claim },
        .{
            .control = kept.control,
            .origin = kept.origin,
            .quantum = kept.quantum,
            .cut_ready = false,
            .attempt = kept.attempt,
            .omission = kept.omission,
        },
        execution,
    );
    defer discardFlooredRoot(restored);
    const second = try finished(restored, scratch);
    return .{
        .outcome1 = first.outcome,
        .checkpoint1 = checkpoint1,
        .owned1 = first.owned,
        .certified1 = first.certified != null,
        .attempt1 = if (first.certified) |c| c.attempt != null else false,
        .executor1 = if (first.certified) |c| c.executor != null else false,
        .capsule = capsule,
        .outcome2 = second.outcome,
        .checkpoint2 = try scratch.dupe(u8, second.checkpoint),
        .owned2 = second.owned,
        .certified2 = second.certified != null,
    };
}

test "executor transcripts agree on certified outcomes across core direct and lockstep" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const core = try runCertifiedForm(a, scratch, .core);
    try std.testing.expect(core.certified1 and core.attempt1 and core.executor1);
    try std.testing.expect(core.certified2);
    for ([_]evaluator.Realization{ .direct, .lockstep }) |form| {
        const view = try runCertifiedForm(a, scratch, form);
        try std.testing.expectEqualSlices(u8, core.outcome1, view.outcome1);
        try std.testing.expectEqualSlices(u8, core.checkpoint1, view.checkpoint1);
        try std.testing.expectEqual(core.owned1, view.owned1);
        try std.testing.expect(!view.certified1);
        try std.testing.expectEqualSlices(u8, core.capsule, view.capsule);
        try std.testing.expectEqualSlices(u8, core.outcome2, view.outcome2);
        try std.testing.expectEqualSlices(u8, core.checkpoint2, view.checkpoint2);
        try std.testing.expectEqual(core.owned2, view.owned2);
        try std.testing.expect(view.certified2);
    }
}

test "executor transcripts agree on selected refusal progress after checkpoint replay" {
    for (0..4) |stop| try selectedRefusal(true, 0, stop);
}

fn selectedRefusal(reuse: bool, floor: u64, stop: usize) !void {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const foreign = try Env.foreignRuntime(scratch);
    var lane: Lane = undefined;
    try lane.open(a, .core, foreign);
    defer lane.close();
    const roots = lane.launched.roots;
    const prior = try roots.startSelected(
        a,
        @splat(1),
        .of(&yielding_image),
        .{ .initial_args = start_args },
        lane.foreign,
        .reference,
    );
    defer discardFlooredRoot(prior);
    const first = try prior.complete(scratch, req(.none, 0).value());
    prior.revise(1);
    const saved = try scratch.dupe(u8, first.checkpoint);
    roots.pace(1);
    const active = if (reuse) prior else try restartSelected(&lane, saved, floor);
    defer if (!reuse) discardFlooredRoot(active);
    const turn = req(.none, 256).value();
    try active.begin(turn);
    const slices = stop -| 1;
    for (0..slices) |_| try std.testing.expect(try active.step(scratch) == null);
    evaluator.kosmos_refusals = .{
        .err = error.Busy,
        .site = if (stop == 0) .advance else .pump,
        .times = 1,
    };
    defer evaluator.kosmos_refusals = .{};
    try std.testing.expectError(error.Busy, active.step(scratch));
    try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
    const stamp = try active.outerRevision();
    const replay = try restartSelected(&lane, saved, floor);
    defer discardFlooredRoot(replay);
    try replay.begin(turn);
    for (1..slices + 2) |index| {
        try std.testing.expect(try replay.step(scratch) == null);
        const held = try retainedTurn(replay, scratch, provenance);
        defer held.deinit(scratch);
        const capsule = try kosmos.Capsule.read(scratch, held.capsule);
        try std.testing.expectEqual(index > slices, capsule.record.outer_revision > stamp);
    }
    try std.testing.expectEqual(@max(1, floor) + stop, stamp);
}

fn restartSelected(lane: *Lane, state: []const u8, floor: u64) !*evaluator.Root {
    return lane.launched.roots.startSelectedFloored(
        std.testing.allocator,
        @splat(1),
        .of(&yielding_image),
        .{ .state = state },
        lane.foreign,
        .reference,
        floor,
    );
}

const InterruptedTurn = struct {
    lane: *Lane,
    root: *evaluator.Root,
    runtime: Runtime,
    baseline: u64 = 1,
    origin: ?u64 = null,
    distance: u64 = 0,
    cut: bool = false,

    const request = req(.none, 256).value();
    const Action = enum { interrupt, restore, restart, slice, reach_cut, commit, reject };
    const waiting = [_]Action{ .interrupt, .restore, .restart };
    const advancing = waiting ++ [_]Action{ .slice, .reach_cut };
    const requested = advancing ++ [_]Action{ .commit, .reject };

    fn checkPosition(self: InterruptedTurn) !void {
        try std.testing.expectEqual(self.baseline, self.root.turnBaseline());
        try std.testing.expectEqual(self.baseline + self.distance, try self.root.outerRevision());
        try std.testing.expectEqual(self.cut, self.root.awaitingPublication());
    }

    fn move(
        self: *InterruptedTurn,
        env: *Env,
        tape: *History.Tape,
        a: std.mem.Allocator,
        checkpoint: []const u8,
    ) !void {
        const choices: []const Action = if (self.cut)
            &waiting
        else if (self.origin != null) &advancing else &requested;
        const action = choices[try tape.choose(choices.len)];
        const root = self.root;
        if (action == .commit or action == .reject) {
            const target: Runtime = if (self.runtime == .foreign) .packaged else .foreign;
            var publication: Publication = .{
                .decision = if (action == .commit) .committed else .rejected,
            };
            const result = try root.realize(env.artifact(self.lane, target), provenance, .{
                .context = &publication,
                .publish = Publication.publish,
            });
            if (action == .commit) {
                try std.testing.expectEqual(.committed, result);
                self.runtime = target;
            } else try std.testing.expectEqual(.rejected, result);
            return;
        }
        const previous = evaluator.kosmos_refusals;
        defer evaluator.kosmos_refusals = previous;
        if (action == .interrupt) {
            evaluator.kosmos_refusals = .{ .times = 1, .site = if (self.cut)
                .publish
            else if (self.origin != null)
                .pump
            else if (self.runtime == .foreign) .advance else .publish };
            try std.testing.expectError(error.Busy, root.step(a));
            return std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
        }
        const held = try retainedTurn(root, a, provenance);
        defer held.deinit(a);
        if (self.origin == null) {
            self.origin = held.origin;
            self.distance = 1;
        }
        try self.checkPosition();
        const record = (try kosmos.Capsule.read(a, held.capsule)).record;
        const host = self.lane.launched.roots.host();
        const identity = try host.artifactIdentity(env.artifact(self.lane, self.runtime));
        try std.testing.expectEqual(identity, record.artifact.digest);
        try std.testing.expect(held.origin >= self.baseline);
        try std.testing.expectEqual(self.origin.?, held.origin);
        try std.testing.expectEqual(held.origin + self.distance, record.outer_revision);
        try std.testing.expectEqual(self.cut, record.operation == null);
        try std.testing.expectEqualDeep(request.control, held.control);
        try std.testing.expectEqual(request.quantum, held.quantum);
        if (action == .restore or action == .restart) {
            const next = &env.lanes[try tape.choose(forms.len)];
            return self.reopen(next, env.artifact(next, self.runtime), held, checkpoint, action);
        }
        self.lane.launched.roots.pace(if (action == .slice) 1 else std.math.maxInt(u64));
        evaluator.kosmos_refusals = .{ .times = 1, .site = .publish };
        if (root.step(a)) |value| {
            try std.testing.expect(value == null and action == .slice);
        } else |err| {
            if (err != error.Busy) return err;
            try std.testing.expectEqual(1, evaluator.kosmos_refusals.fired);
            self.cut = true;
        }
        self.distance += 1;
    }

    fn reopen(
        self: *InterruptedTurn,
        lane: *Lane,
        runtime: kosmos.RuntimeArtifact,
        held: evaluator.Suspension,
        checkpoint: []const u8,
        action: Action,
    ) !void {
        const roots = lane.launched.roots;
        const prior = self.root;
        if (action == .restore) {
            self.root = try roots.restore(
                std.testing.allocator,
                @splat(1),
                .of(&yielding_image),
                runtime,
                held.capsule,
                .{ .context = self, .claim = acceptCapsule },
                .{
                    .origin = held.origin,
                    .control = held.control,
                    .quantum = held.quantum,
                    .cut_ready = self.cut,
                },
                .reference,
            );
            self.baseline = held.origin;
        } else {
            self.baseline = held.origin + self.distance + 1;
            self.root = try roots.startSelectedFloored(
                std.testing.allocator,
                @splat(1),
                .of(&yielding_image),
                .{ .state = checkpoint },
                runtime,
                .reference,
                self.baseline,
            );
            self.origin = null;
            self.distance = 0;
            self.cut = false;
        }
        discardFlooredRoot(prior);
        self.lane = lane;
        if (action == .restart) try self.root.begin(request);
    }
};

fn realizationHistory(tape: *History.Tape, steps: u8) !void {
    const a = std.testing.allocator;
    var env = try Env.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const lane = &env.lanes[try tape.choose(forms.len)];
    const runtime: Runtime = if (try tape.choose(2) == 0) .foreign else .packaged;
    const first = try lane.launched.roots.startSelected(
        a,
        @splat(1),
        .of(&yielding_image),
        .{ .initial_args = start_args },
        env.artifact(lane, runtime),
        .reference,
    );
    var turn: InterruptedTurn = .{ .root = first, .lane = lane, .runtime = runtime };
    defer discardFlooredRoot(turn.root);
    const admitted = try first.complete(scratch, req(.none, 0).value());
    first.revise(1);
    const checkpoint = try scratch.dupe(u8, admitted.checkpoint);
    const reference = try env.lanes[0].launched.roots.start(
        a,
        @splat(1),
        .{ .state = checkpoint },
        .reference,
    );
    defer discardFlooredRoot(reference);
    try first.begin(InterruptedTurn.request);
    try turn.checkPosition();
    for (0..steps) |_| {
        var frame = std.heap.ArenaAllocator.init(a);
        defer frame.deinit();
        try turn.move(&env, tape, frame.allocator(), checkpoint);
        try turn.checkPosition();
    }
    turn.lane.launched.roots.pace(large_pace);
    const turns = [_]evaluator.Request{ InterruptedTurn.request, req(.resume_yield, 256).value() };
    for (turns) |turn_req| {
        const want = try reference.complete(scratch, turn_req);
        if (turn_req.control == .resume_yield) try turn.root.begin(turn_req);
        const have = try finished(turn.root, scratch);
        try std.testing.expectEqualSlices(u8, want.outcome, have.outcome);
        try std.testing.expectEqualSlices(u8, want.checkpoint, have.checkpoint);
        try std.testing.expectEqual(want.owned, have.owned);
    }
}

test "executor transcripts agree through interrupted turns across launches" {
    try History.check(realizationHistory, .realization, 16, &.{2055});
}

const MaxFloorOutcome = struct {
    outcome: []u8,
    checkpoint: []u8,
    revision: u64,
};

fn yieldedCheckpoint(a: std.mem.Allocator, scratch: std.mem.Allocator) ![]const u8 {
    const launched = try evaluator.launch(a, .of(&yielding_image), .core);
    defer launched.close() catch |err| @panic(@errorName(err));
    const args: protocol.Instance = .{ .initial_args = start_args };
    const start = try launched.roots.start(a, @splat(1), args, .reference);
    defer discardFlooredRoot(start);
    const first = try start.complete(scratch, req(.none, 256).value());
    return scratch.dupe(u8, first.checkpoint);
}

fn expectSameMaxFloor(want: MaxFloorOutcome, have: MaxFloorOutcome) !void {
    try std.testing.expectEqualSlices(u8, want.outcome, have.outcome);
    try std.testing.expectEqualSlices(u8, want.checkpoint, have.checkpoint);
    try std.testing.expectEqual(want.revision, have.revision);
}

fn runMaxFloorResume(
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    form: evaluator.Realization,
    checkpoint: []const u8,
    floor: u64,
    via_selected: bool,
) !MaxFloorOutcome {
    const launched = try evaluator.launch(a, .of(&yielding_image), form);
    defer launched.close() catch |err| @panic(@errorName(err));
    const root = if (via_selected) blk: {
        const runtime = try launched.roots.retainRuntime();
        defer launched.roots.host().releaseRuntime(runtime) catch |err| @panic(@errorName(err));
        break :blk try launched.roots.startSelectedFloored(
            a,
            @splat(1),
            .of(&yielding_image),
            .{ .state = checkpoint },
            runtime,
            .reference,
            floor,
        );
    } else try launched.roots.startFloored(
        a,
        @splat(1),
        .{ .state = checkpoint },
        .reference,
        floor,
    );
    defer discardFlooredRoot(root);
    try std.testing.expectEqual(floor, try root.outerRevision());
    const published = try root.complete(scratch, req(.resume_yield, 256).value());
    return .{
        .outcome = try scratch.dupe(u8, published.outcome),
        .checkpoint = try scratch.dupe(u8, published.checkpoint),
        .revision = try root.outerRevision(),
    };
}

test "executor transcripts agree across maximal revision floors" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const checkpoint = try yieldedCheckpoint(a, scratch);
    for ([_]bool{ false, true }) |via_selected| {
        for (0..9) |gap| {
            const floor: u64 = std.math.maxInt(u64) - gap;
            const want = try runMaxFloorResume(
                a,
                scratch,
                forms[0],
                checkpoint,
                floor,
                via_selected,
            );
            for (forms[1..]) |form| {
                const have = try runMaxFloorResume(
                    a,
                    scratch,
                    form,
                    checkpoint,
                    floor,
                    via_selected,
                );
                try expectSameMaxFloor(want, have);
            }
        }
    }
}

const MaxFloorEpisode = enum { parked, failed_retain, handed_complete, restored };

fn maxFloorOutcome(
    scratch: std.mem.Allocator,
    root: *evaluator.Root,
    turned: evaluator.Turned,
) !MaxFloorOutcome {
    return .{
        .outcome = try scratch.dupe(u8, turned.outcome),
        .checkpoint = try scratch.dupe(u8, turned.checkpoint),
        .revision = try root.outerRevision(),
    };
}

fn acceptMaxFloorCapsule(
    _: *anyopaque,
    _: kosmos.Capsule.Reference,
    _: kosmos.Capsule.Record,
    _: kosmos.Capsule.Reference,
) kosmos.Capsule.ClaimError!void {}

fn runMaxFloorRestored(
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    launched: evaluator.Launched,
    root: *evaluator.Root,
) !MaxFloorOutcome {
    try root.begin(req(.resume_yield, 256).value());
    var held = try retainedTurn(root, scratch, provenance);
    defer held.deinit(scratch);
    var ctx: u8 = 0;
    const restored = try launched.roots.restore(
        a,
        @splat(2),
        .of(&yielding_image),
        null,
        held.capsule,
        .{ .context = &ctx, .claim = acceptMaxFloorCapsule },
        .{
            .control = held.control,
            .origin = held.origin,
            .quantum = held.quantum,
            .cut_ready = false,
        },
        .reference,
    );
    defer discardFlooredRoot(restored);
    _ = try finished(restored, scratch);
    const next = try restored.complete(scratch, req(.none, 0).value());
    return maxFloorOutcome(scratch, restored, next);
}

fn runMaxFloorEpisode(
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    form: evaluator.Realization,
    checkpoint: []const u8,
    episode: MaxFloorEpisode,
) !MaxFloorOutcome {
    const launched = try evaluator.launch(a, .of(&yielding_image), form);
    defer launched.close() catch |err| @panic(@errorName(err));
    const max = std.math.maxInt(u64);
    const floor: u64 = if (episode == .handed_complete or episode == .restored) max - 8 else max;
    const root = try launched.roots.startFloored(
        a,
        @splat(1),
        .{ .state = checkpoint },
        .reference,
        floor,
    );
    defer discardFlooredRoot(root);
    switch (episode) {
        .parked => {
            _ = try root.parkCapsule(scratch, provenance);
            return maxFloorOutcome(
                scratch,
                root,
                try root.complete(scratch, req(.resume_yield, 256).value()),
            );
        },
        .failed_retain => {
            try root.begin(req(.resume_yield, 256).value());
            try std.testing.expectError(error.Limit, retainedTurn(root, scratch, provenance));
            return maxFloorOutcome(scratch, root, try finished(root, scratch));
        },
        .handed_complete => {
            try root.begin(req(.resume_yield, 256).value());
            var held = try retainedTurn(root, scratch, provenance);
            defer held.deinit(scratch);
            _ = try finished(root, scratch);
            return maxFloorOutcome(
                scratch,
                root,
                try root.complete(scratch, req(.none, 0).value()),
            );
        },
        .restored => return runMaxFloorRestored(a, scratch, launched, root),
    }
}

test "executor transcripts agree after core episodes at maximal floors" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const checkpoint = try yieldedCheckpoint(a, scratch);
    const episodes = [_]MaxFloorEpisode{ .parked, .failed_retain, .handed_complete, .restored };
    for (episodes) |episode| {
        const want = try runMaxFloorEpisode(a, scratch, forms[0], checkpoint, episode);
        for (forms[1..]) |form| {
            const have = try runMaxFloorEpisode(a, scratch, form, checkpoint, episode);
            try expectSameMaxFloor(want, have);
        }
    }
}

const MaxFloorCertifier = struct {
    fn certifier(self: *MaxFloorCertifier) evaluator.Certifier {
        return .{ .context = self, .select = select };
    }
    fn select(
        _: *anyopaque,
        _: evaluator.Subject,
        _: evaluator.Certification.Pair,
        _: evaluator.Source,
    ) anyerror!evaluator.CaptureSelection {
        return .skipped;
    }
};

fn runMaxFloorCarryDropped(
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    form: evaluator.Realization,
    checkpoint: []const u8,
    park_first: bool,
) !MaxFloorOutcome {
    const launched = try evaluator.launch(a, .of(&yielding_image), form);
    defer launched.close() catch |err| @panic(@errorName(err));
    var cert: MaxFloorCertifier = .{};
    const execution: evaluator.Execution = .{ .certified = .{
        .certifier = cert.certifier(),
        .subject = .{ .task = @splat(3) },
        .revision = 1,
    } };
    const root = try launched.roots.startFloored(
        a,
        @splat(3),
        .{ .state = checkpoint },
        execution,
        std.math.maxInt(u64),
    );
    defer discardFlooredRoot(root);
    if (park_first) _ = try root.parkCapsule(scratch, provenance);
    try root.carryDropped(.{
        .pair = .{ .artifact = @splat(1), .compiler = @splat(2), .code = @splat(3) },
        .reason = .evidence_unavailable,
        .dropped = .{ .key = .{ .issuer = 9, .sequence = 7 }, .bytes = 32 },
    });
    const done = try root.complete(scratch, req(.resume_yield, 256).value());
    return .{
        .outcome = try scratch.dupe(u8, done.outcome),
        .checkpoint = try scratch.dupe(u8, done.checkpoint),
        .revision = try root.outerRevision(),
    };
}

test "executor transcripts agree on carried drops at maximal floors" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const checkpoint = try yieldedCheckpoint(a, scratch);
    for ([_]bool{ false, true }) |park_first| {
        const want = try runMaxFloorCarryDropped(a, scratch, forms[0], checkpoint, park_first);
        for (forms[1..]) |form| {
            const have = try runMaxFloorCarryDropped(a, scratch, form, checkpoint, park_first);
            try expectSameMaxFloor(want, have);
        }
    }
}

const CountedMaxFloorCertifier = struct {
    next: u64 = 1,
    surrendered: u32 = 0,
    released: u32 = 0,

    fn certifier(self: *CountedMaxFloorCertifier) evaluator.Certifier {
        return .{
            .context = self,
            .select = select,
            .surrender = surrender,
            .release = releaseKey,
        };
    }
    fn of(context: *anyopaque) *CountedMaxFloorCertifier {
        return @ptrCast(@alignCast(context));
    }
    fn select(
        context: *anyopaque,
        _: evaluator.Subject,
        _: evaluator.Certification.Pair,
        _: evaluator.Source,
    ) anyerror!evaluator.CaptureSelection {
        const self = of(context);
        const seq = self.next;
        self.next += 1;
        return .{ .selected = .{ .issuer = 9, .sequence = seq } };
    }
    fn surrender(context: *anyopaque, _: evaluator.Subject, _: evaluator.AttemptKey) anyerror!void {
        of(context).surrendered += 1;
    }
    fn releaseKey(context: *anyopaque, _: evaluator.AttemptKey) void {
        of(context).released += 1;
    }
};

fn runMaxFloorCarryPark(
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    form: evaluator.Realization,
    checkpoint: []const u8,
    use_step: bool,
) !MaxFloorOutcome {
    const launched = try evaluator.launch(a, .of(&yielding_image), form);
    defer launched.close() catch |err| @panic(@errorName(err));
    const host = launched.roots.host();
    try kosmos.Diagnostics.Certification.attach(host, 9);
    defer kosmos.Diagnostics.Certification.detach(host) catch |err| @panic(@errorName(err));
    var cert: CountedMaxFloorCertifier = .{};
    const execution: evaluator.Execution = .{ .certified = .{
        .certifier = cert.certifier(),
        .subject = .{ .task = @splat(16) },
        .revision = 1,
    } };
    const root = try launched.roots.startFloored(
        a,
        @splat(16),
        .{ .state = checkpoint },
        execution,
        std.math.maxInt(u64),
    );
    defer discardFlooredRoot(root);
    const saved: evaluator.Omission = .{
        .pair = .{ .artifact = @splat(1), .compiler = @splat(2), .code = @splat(3) },
        .reason = .evidence_unavailable,
        .dropped = .{ .key = .{ .issuer = 9, .sequence = 7 }, .bytes = 32 },
    };
    try root.carryDropped(saved);
    _ = try root.parkCapsule(scratch, provenance);
    const done = if (use_step) blk: {
        try root.begin(req(.resume_yield, 256).value());
        break :blk try finished(root, scratch);
    } else try root.complete(scratch, req(.resume_yield, 256).value());
    const certified = done.certified orelse return error.MissingCertification;
    try std.testing.expectEqual(saved.dropped, certified.dropped);
    try std.testing.expectEqual(null, certified.attempt);
    const outcome = try maxFloorOutcome(scratch, root, done);
    const next = try root.complete(scratch, req(.none, 0).value());
    if (next.certified) |again| try std.testing.expectEqual(null, again.dropped);
    try std.testing.expectEqual(form, try launched.witness.rootRealization(root));
    try std.testing.expect(!launched.witness.coreEpisode(root));
    return outcome;
}

test "executor transcripts agree on E16 F6 carried drops across parkCapsule at maximal floors" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const checkpoint = try yieldedCheckpoint(a, scratch);
    for ([_]bool{ false, true }) |use_step| {
        const want = try runMaxFloorCarryPark(a, scratch, forms[0], checkpoint, use_step);
        for (forms[1..]) |form| {
            const have = try runMaxFloorCarryPark(a, scratch, form, checkpoint, use_step);
            try expectSameMaxFloor(want, have);
        }
    }
}

const RetainFailKind = enum { advance_busy, limit_take_busy };

fn runMaxFloorFailedRetain(
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    form: evaluator.Realization,
    checkpoint: []const u8,
    kind: RetainFailKind,
) !MaxFloorOutcome {
    const launched = try evaluator.launch(a, .of(&yielding_image), form);
    defer launched.close() catch |err| @panic(@errorName(err));
    const host = launched.roots.host();
    try kosmos.Diagnostics.Certification.attach(host, 9);
    defer kosmos.Diagnostics.Certification.detach(host) catch |err| @panic(@errorName(err));
    var cert: CountedMaxFloorCertifier = .{};
    const execution: evaluator.Execution = .{ .certified = .{
        .certifier = cert.certifier(),
        .subject = .{ .task = @splat(17) },
        .revision = 1,
    } };
    const root = try launched.roots.startFloored(
        a,
        @splat(17),
        .{ .state = checkpoint },
        execution,
        std.math.maxInt(u64),
    );
    defer discardFlooredRoot(root);
    try root.begin(req(.resume_yield, 256).value());
    evaluator.kosmos_refusals = .{
        .err = error.Busy,
        .site = switch (kind) {
            .advance_busy => .advance,
            .limit_take_busy => .take,
        },
        .times = 1,
    };
    defer evaluator.kosmos_refusals = .{};
    try std.testing.expectError(error.Busy, retainedTurn(root, scratch, provenance));
    try std.testing.expectEqual(@as(u32, 1), evaluator.kosmos_refusals.fired);
    try std.testing.expect(root.attemptOpen());
    evaluator.kosmos_refusals = .{};
    const done = try finished(root, scratch);
    try std.testing.expectEqual(form, try launched.witness.rootRealization(root));
    try std.testing.expect(!launched.witness.coreEpisode(root));
    if (form != .core) {
        try std.testing.expectEqual(@as(u32, 1), cert.surrendered);
        try std.testing.expectEqual(@as(u32, 1), cert.released);
        try std.testing.expectEqual(null, done.certified);
    } else {
        const certified = done.certified orelse return error.MissingCertification;
        try std.testing.expect(certified.attempt != null);
        const expected_surrenders: u32 = if (kind == .limit_take_busy) 1 else 0;
        try std.testing.expectEqual(expected_surrenders, cert.surrendered);
    }
    return maxFloorOutcome(scratch, root, done);
}

test "executor transcripts agree on E16 F9 home recovery after failed retainTurn at max floors" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const checkpoint = try yieldedCheckpoint(a, scratch);
    for (std.enums.values(RetainFailKind)) |kind| {
        const want = try runMaxFloorFailedRetain(a, scratch, forms[0], checkpoint, kind);
        for (forms[1..]) |form| {
            const have = try runMaxFloorFailedRetain(a, scratch, form, checkpoint, kind);
            try expectSameMaxFloor(want, have);
        }
    }
}
